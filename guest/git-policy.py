# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Manage the optional command wrapper without replacing the package manager's originals."""

import base64
import filecmp
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path


STORE = Path('/usr/lib/agentswsl')
GATE = Path('/usr/local/sbin/agentswsl-git-gate')
APT_ARCHIVES = Path('/var/cache/apt/archives')
GATE_GROUP = 'agentswsl-git'
PATHS = {
    Path('/usr/bin/git'): 'git-real',
    Path('/usr/lib/git-core/git'): 'core-original',
    Path('/usr/lib/git-core/git-receive-pack'): 'receive-original',
    Path('/usr/lib/git-core/git-send-pack'): 'send-original',
}
GIT_INSTRUCTION = (
    'The operator has restricted Git history changes and publishing. Leave these operations '
    'to the operator. If a command is refused, stop and report it. Do not retry it through '
    'a script, alias, alternate command, or another tool.'
)
BEGIN = '<!-- AgentSubSystem instructions begin -->'
END = '<!-- AgentSubSystem instructions end -->'


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def exists(path):
    return os.path.lexists(path)


def matches(first, second):
    return first.is_file() and second.is_file() and filecmp.cmp(first, second, shallow=False)


def active():
    return matches(next(iter(PATHS)), GATE)


def publish(source, destination, mode=None, gid=None):
    """Atomically publish a package file, including its original symlink target."""
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        staged = Path(temp) / 'new'
        shutil.copy2(source, staged, follow_symlinks=False)

        if gid is not None:
            os.chown(staged, 0, gid)
        if mode is not None:
            staged.chmod(mode)
        os.replace(staged, destination)


def gate_group():
    """Reserve a group exclusively for the wrapper. Keep its GID stable between toggles."""
    import grp
    import pwd

    marker = STORE / 'git-gate-group'

    try:
        group = grp.getgrnam(GATE_GROUP)
    except KeyError:
        group = None

    if not marker.exists():
        if group is not None:
            raise RuntimeError(f'The group {GATE_GROUP} already exists outside AgentSubSystem.')
        # A root-group marker allows a retry if setup stops during group creation.
        marker.touch(mode=0o600, exist_ok=False)
    saved_gid = marker.stat().st_gid

    if group is None:
        if saved_gid != 0:
            raise RuntimeError(f'The managed group {GATE_GROUP} is missing.')
        run('groupadd', '--system', GATE_GROUP)
        group = grp.getgrnam(GATE_GROUP)
    gid = group.gr_gid

    if (gid == 0 or saved_gid not in (0, gid) or group.gr_mem
        or any(user.pw_gid == gid for user in pwd.getpwall())
        or any(other.gr_gid == gid and other.gr_name != GATE_GROUP for other in grp.getgrall())):
        raise RuntimeError(f'The group {GATE_GROUP} must belong exclusively to the command wrapper.')

    if saved_gid == 0:
        os.chown(marker, 0, gid)
    return gid


def set_store_access(gid=None):
    """Allow only the wrapper to traverse the originals. Root retains sole write access."""
    if gid is None:
        STORE.chmod(0o700)
        os.chown(STORE, 0, 0)
    else:
        os.chown(STORE, 0, gid)
        STORE.chmod(0o710)


def diversion(path):
    owner = run('dpkg-divert', '--listpackage', str(path), capture_output=True, text=True).stdout.strip()

    if not owner:
        return False
    target = run('dpkg-divert', '--truename', str(path), capture_output=True, text=True).stdout.strip()

    if owner != 'LOCAL' or target != str(STORE / PATHS[path]):
        raise RuntimeError(f'A different package diversion already manages {path}.')
    return True


def divert(path, enable):
    run('dpkg-divert', '--quiet', '--local', '--divert', str(STORE / PATHS[path]),
        '--no-rename', '--add' if enable else '--remove', str(path))


def diversions():
    """Recognize the two normal states in one query. Check unfamiliar records individually."""
    records = run('dpkg-divert', '--list', '*/git*', capture_output=True, text=True,
                  env={**os.environ, 'LC_ALL': 'C'}).stdout.splitlines()

    if not records:
        return dict.fromkeys(PATHS, False)
    expected = {f'local diversion of {path} to {STORE / name}' for path, name in PATHS.items()}

    if expected.issubset(records):
        return dict.fromkeys(PATHS, True)
    return {path: diversion(path) for path in PATHS}


class PreparationError(RuntimeError):
    """The live commands, parked originals and diversions have not been touched."""


def archive_digest(options, spec, version, architecture):
    """Read the exact package record from the configured Ubuntu snapshot indexes."""
    try:
        records = run('apt-cache', *options, 'show', spec, text=True, capture_output=True,
                      timeout=10).stdout
    except subprocess.CalledProcessError:
        return None

    for stanza in records.split('\n\n'):
        fields = dict(line.split(': ', 1) for line in stanza.splitlines()
                      if line and not line.startswith((' ', '\t')) and ': ' in line)
        digest = fields.get('SHA256', '')

        if (fields.get('Package') == 'git' and fields.get('Version') == version and
                fields.get('Architecture') == architecture and re.fullmatch('[a-f0-9]{64}', digest)):
            return digest
    return None


def cached_archive(digest, temp):
    if not digest:
        return None

    # A concurrent package cleanup or replacement must not change the bytes
    # passed to dpkg-deb after their checksum has been verified.
    staged = temp / 'cached-package'

    for archive in APT_ARCHIVES.glob('git_*.deb'):
        shutil.copyfile(archive, staged)

        with staged.open('rb') as stream:
            if hashlib.file_digest(stream, 'sha256').hexdigest() == digest:
                return staged
    return None


def ubuntu_cached_archive(temp, options, spec, version, architecture):
    """Setup and upgrades can leave indexes for the ordinary Ubuntu mirrors."""
    if not any(APT_ARCHIVES.glob('git_*.deb')):
        return None
    sources = temp / 'mirrors.sources'
    sources.write_text(
        'Types: deb\nURIs: https://archive.ubuntu.com/ubuntu/\n'
        'Suites: noble noble-updates\nComponents: main\n'
        'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n\n'
        'Types: deb\nURIs: https://security.ubuntu.com/ubuntu/\n'
        'Suites: noble-security\nComponents: main\n'
        'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n'
    )
    options = [*options, '-o', f'Dir::Etc::sourcelist={sources}']
    return cached_archive(archive_digest(options, spec, version, architecture), temp)


def legacy_originals(temp, snapshot):
    """The old installer discarded helper symlinks. Recover their exact package contents."""
    if not re.fullmatch(r'[0-9]{8}T[0-9]{6}Z', snapshot):
        raise ValueError('Invalid Ubuntu package snapshot.')
    version, architecture = run('dpkg-query', '-W', '-f=${Version} ${Architecture}', 'git',
                                capture_output=True, text=True).stdout.split()
    spec = f'git:{architecture}={version}'
    sources = temp / 'ubuntu.sources'
    sources.write_text(
        'Types: deb\nURIs: https://snapshot.ubuntu.com/ubuntu/' + snapshot + '/\n'
        'Suites: noble noble-updates noble-security\nComponents: main\n'
        'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\nCheck-Valid-Until: no\n'
    )
    options = ['-o', f'Dir::Etc::sourcelist={sources}', '-o', 'Dir::Etc::sourceparts=-',
               '-o', 'Dir::Cache::pkgcache=', '-o', 'Dir::Cache::srcpkgcache=',
               '-o', 'Acquire::AllowInsecureRepositories=false', '-o', 'APT::Get::AllowUnauthenticated=false',
               '-o', 'Acquire::Languages=none', '-o', 'Acquire::Retries=0',
               '-o', 'Acquire::https::Timeout=10']
    try:
        digest = archive_digest(options, spec, version, architecture)
        archive = cached_archive(digest, temp)

        if not digest:
            archive = ubuntu_cached_archive(temp, options, spec, version, architecture)

        if not archive and not digest:
            lists = temp / 'lists'
            (lists / 'partial').mkdir(parents=True)
            options.extend(['-o', f'Dir::State::lists={lists}'])
            run('apt-get', *options, 'update', '--error-on=any', timeout=45)
            digest = archive_digest(options, spec, version, architecture)
            archive = cached_archive(digest, temp)

        if not archive:
            if not digest:
                raise RuntimeError('The Ubuntu snapshot does not contain the installed package version.')
            run('apt-get', *options, 'download', spec, cwd=temp, timeout=35)
            archive, = temp.glob('*.deb')

            with archive.open('rb') as stream:
                if hashlib.file_digest(stream, 'sha256').hexdigest() != digest:
                    raise RuntimeError('The Ubuntu package checksum did not match.')
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        raise RuntimeError('Could not recover the installed package from the Ubuntu snapshot. '
                           'Check the connection and retry.') from error
    tree = temp / 'originals'
    run('dpkg-deb', '--extract', str(archive), str(tree))
    return tree


def compiled_gate(temp, source):
    if source is None:
        source = (STORE / 'git-gate.c').read_bytes()
    digest = hashlib.sha256(source).hexdigest()
    cached = STORE / ('git-wrapper-' + digest)

    if not cached.is_file():
        gate = temp / 'wrapper'
        run('gcc', '-O2', '-Wall', '-o', str(gate), '-x', 'c', '-', input=source)
        publish(gate, cached, 0o600)

        # Keep only the build for the current source in the root-only store.
        for older in STORE.glob('git-wrapper-' + '[a-f0-9]' * 64):
            if older != cached:
                older.unlink()
    return cached


def configure(enable, snapshot, source=None):
    paths = list(PATHS)
    try:
        existing = diversions()
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        raise PreparationError(str(error)) from error
    # Also recover a partially upgraded 0.1.27 install where apt replaced the front binary.
    legacy = GATE.is_file() and (STORE / 'git-real').is_file() and not all(existing.values())

    if not enable and not legacy and not any(existing.values()):
        return

    with tempfile.TemporaryDirectory(dir=STORE) as temp_name:
        temp = Path(temp_name)
        try:
            originals = legacy_originals(temp, snapshot) if legacy else None

            if enable:
                gate = compiled_gate(temp, source)
                refusal = temp / 'refuse'
                refusal.write_text(
                    '#!/bin/sh\n'
                    'echo "AgentSubSystem: repository writes are refused because the operator enabled Restrict Git commands." >&2\n'
                    'echo "Leave the work as it is and report what is ready for review. Do not retry through a script or another tool." >&2\n'
                    'exit 1\n'
                )

            for path in paths:
                if existing[path]:
                    original = STORE / PATHS[path]
                elif originals is not None:
                    original = originals / path.relative_to(path.anchor)
                else:
                    original = path

                if (existing[path] or enable or legacy) and not exists(original):
                    raise RuntimeError(f'Missing original package file for {path}.')

            if enable:
                gid = gate_group()
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            raise PreparationError(str(error)) from error

        # Prepare every original before changing the first live entry. With a
        # diversion in place, subsequent dpkg updates only touch the parked file.
        for path in paths:
            saved = STORE / PATHS[path]

            if originals is not None and not existing[path]:
                publish(originals / path.relative_to(path.anchor), saved)
            elif enable and not existing[path]:
                publish(path, saved)

        if enable:
            set_store_access(gid)

            for path in paths:
                if not existing[path]:
                    divert(path, True)

                if path.name == 'git':
                    publish(gate, path, 0o2755, gid)
                else:
                    publish(refusal, path, 0o755)
            publish(gate, GATE, 0o2755, gid)
            revision = temp / 'revision'
            revision.write_text('2\n')
            publish(revision, GATE.with_suffix('.revision'), 0o644)
        else:
            for path in paths:
                saved = STORE / PATHS[path]

                if existing[path] or legacy:
                    publish(saved, path)
                if existing[path]:
                    divert(path, False)
            GATE.unlink(missing_ok=True)
            GATE.with_suffix('.revision').unlink(missing_ok=True)

            for name in PATHS.values():
                (STORE / name).unlink(missing_ok=True)
            set_store_access()


def rule_text(before, body):
    """Replace the managed instructions and keep other text and line endings."""
    lines = []
    managed = False

    for line in before.splitlines(keepends=True):
        value = line.rstrip('\r\n')

        if value == BEGIN:
            if managed:
                raise ValueError('Nested AgentSubSystem instruction markers.')
            managed = True
        elif value == END:
            if not managed:
                raise ValueError('Unexpected AgentSubSystem instruction end marker.')
            managed = False
        elif not managed:
            lines.append(line)
    if managed:
        raise ValueError('Missing AgentSubSystem instruction end marker.')
    if body:
        # Cursor parses its YAML header before interpreting the Markdown.
        index = 0
        if lines and lines[0].rstrip('\r\n') == '---':
            for index, line in enumerate(lines[1:], 1):
                if line.rstrip('\r\n') == '---':
                    index += 1
                    break
            else:
                index = 0
        newline = '\r\n' if lines and lines[0].endswith('\r\n') else '\n'
        block = '\n'.join((BEGIN, body, END, '')).replace('\n', newline)
        if index and not lines[index - 1].endswith('\n'):
            lines[index - 1] += newline
        lines.insert(index, block)
    return ''.join(lines)


def workspace_context(before, description, cursor):
    """Refresh the generated folder summary without replacing operator-authored guidance."""
    begin = '<!-- AgentsWSL begin -->'
    end = '<!-- AgentsWSL end -->'
    lines = before.splitlines(keepends=True)
    if cursor and not lines:
        lines = ['---\n', 'alwaysApply: true\n', '---\n']

    kept = []
    managed = False
    for line in lines:
        value = line.rstrip('\r\n')
        if value == begin and not managed:
            managed = True
        elif value == end and managed:
            managed = False
        elif value in (begin, end):
            raise ValueError('Unexpected AgentSubSystem folder summary marker.')
        elif not managed:
            kept.append(line)
    if managed:
        raise ValueError('Missing AgentSubSystem folder summary end marker.')
    content = ''.join(kept)
    separator = '\n' if content and not content.endswith('\n') else ''
    return content + separator + '\n'.join((begin, description, end, ''))


def redirects(path):
    """A symlink or directory junction can point this profile at another folder."""
    if path.is_symlink():
        return True
    if os.name != 'nt' or not exists(path):
        return False
    return bool(getattr(os.lstat(path), 'st_file_attributes', 0) & 0x400)


def instruction_file(home, relative):
    """Keep an instruction file inside the resolved home.

    A junction above the home is only how that folder was opened. A redirect
    inside the home can replace one profile with another and is refused.
    """
    if Path(relative).is_absolute() or '..' in Path(relative).parts:
        raise ValueError(f'The instruction file must be a regular file in the agent home: {relative}')
    root = home.resolve()
    current = root
    for part in Path(relative).parts:
        current = current / part
        if redirects(current):
            raise ValueError(f'The instruction file must be a regular file in the agent home: {relative}')
    if exists(current) and not current.is_file():
        raise ValueError(f'The instruction file must be a regular file in the agent home: {relative}')
    if not current.resolve().is_relative_to(root):
        raise ValueError(f'The instruction file must be a regular file in the agent home: {relative}')
    return current


def sync_rules(home, enabled, custom='', description=None):
    """Prepare every target before publishing. Only run this in the guest as agent."""
    custom = custom.replace('\r\n', '\n').replace('\r', '\n').strip('\n')
    if len(custom.encode('utf-16-le')) > 16384 or '\0' in custom:
        raise ValueError('Agent instructions must be plain text of at most 8192 characters.')
    if any(line in (BEGIN, END, '<!-- AgentsWSL begin -->', '<!-- AgentsWSL end -->')
           for line in custom.splitlines()):
        raise ValueError('The instruction text contains a reserved AgentSubSystem marker.')
    body = '\n\n'.join(part for part in (custom, GIT_INSTRUCTION if enabled else '') if part)
    targets = ['.codex/AGENTS.md', '.grok/AGENTS.md', '.claude/CLAUDE.md',
               '.gemini/GEMINI.md', '.copilot/copilot-instructions.md']
    # Keep override precedence and retain the existing Cursor home-workspace integration.
    for optional in ('.codex/AGENTS.override.md', '.cursor/rules/agentswsl.mdc'):
        if exists(home / optional) or (description is not None and optional.endswith('.mdc')):
            targets.append(optional)

    with ExitStack() as cleanup:
        changes = []
        for relative in targets:
            path = instruction_file(home, relative)
            existed = path.exists()
            before = path.read_bytes() if existed else b''
            if relative.endswith('AGENTS.override.md') and not before.strip():
                # Codex skips empty overrides and uses the user's normal AGENTS.md.
                continue
            bom = b'\xef\xbb\xbf' if before.startswith(b'\xef\xbb\xbf') else b''
            text = before[len(bom):].decode('utf-8')
            cursor = relative.endswith('.mdc')
            if description is not None and (cursor or relative in ('.codex/AGENTS.md', '.gemini/GEMINI.md')):
                text = workspace_context(text, description, cursor)
            after = rule_text(text, body)
            content = bom + after.encode('utf-8')
            if before == content:
                continue
            path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            # Stage beside the target, so a separate filesystem for a profile works too.
            with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
                staged = Path(out.name)
                cleanup.callback(staged.unlink, missing_ok=True)
                out.write(content)
            staged.chmod(stat.S_IMODE(path.stat().st_mode) if existed else 0o600)
            changes.append((path, staged, before, existed))

        installed = []
        try:
            for path, staged, before, existed in changes:
                if path.exists() != existed or (existed and path.read_bytes() != before):
                    raise RuntimeError(f'The instruction file changed while saving: {path.name}. Try again.')
                os.replace(staged, path)
                installed.append((path, staged, before, existed))
        except BaseException:
            for path, staged, before, existed in reversed(installed):
                if existed:
                    staged.write_bytes(before)
                    staged.chmod(stat.S_IMODE(path.stat().st_mode))
                    os.replace(staged, path)
                else:
                    path.unlink()
            raise


def main(args):
    action, = args[:1]

    if action in ('rules', 'workspace-rules'):
        text = sys.stdin.buffer.read().decode('utf-8')
        description = None
        if action == 'workspace-rules':
            document = json.loads(text)
            text = document['custom']
            description = document['workspace']
        sync_rules(Path.home(), args[1] == 'on', text, description)
        return
    if action not in ('on', 'off', 'preserve'):
        raise ValueError('Unknown Git policy action.')
    source = base64.b64decode(args[2], validate=True) if len(args) == 3 else None
    configure(active() if action == 'preserve' else action == 'on', args[1], source)


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except PreparationError as error:
        print(str(error), file=sys.stderr)
        sys.exit(75)
