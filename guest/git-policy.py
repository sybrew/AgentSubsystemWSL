# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Manage the optional command wrapper without replacing the package manager's originals."""

import base64
import filecmp
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


STORE = Path('/usr/lib/agentswsl')
GATE = Path('/usr/local/sbin/agentswsl-git-gate')
APT_ARCHIVES = Path('/var/cache/apt/archives')
PATHS = {
    Path('/usr/bin/git'): 'git-real',
    Path('/usr/lib/git-core/git'): 'core-original',
    Path('/usr/lib/git-core/git-receive-pack'): 'receive-original',
    Path('/usr/lib/git-core/git-send-pack'): 'send-original',
}
MESSAGE = 'Selected Git history and publishing commands are restricted for the agent account.'
LEGACY_MESSAGE = 'Repository publishing and history changes are restricted by the sandbox policy.'


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def exists(path):
    return os.path.lexists(path)


def matches(first, second):
    return first.is_file() and second.is_file() and filecmp.cmp(first, second, shallow=False)


def active():
    return matches(next(iter(PATHS)), GATE)


def publish(source, destination, mode=None):
    """Atomically publish a package file, including its original symlink target."""
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        staged = Path(temp) / 'new'
        shutil.copy2(source, staged, follow_symlinks=False)

        if mode is not None:
            staged.chmod(mode)
        os.replace(staged, destination)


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
                refusal.write_text('#!/bin/sh\necho "Network repository writes are refused." >&2\nexit 1\n')

            for path in paths:
                if existing[path]:
                    original = STORE / PATHS[path]
                elif originals is not None:
                    original = originals / path.relative_to(path.anchor)
                else:
                    original = path

                if (existing[path] or enable or legacy) and not exists(original):
                    raise RuntimeError(f'Missing original package file for {path}.')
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
            for path in paths:
                if not existing[path]:
                    divert(path, True)
                wrapper = gate if path.name == 'git' else refusal
                publish(wrapper, path, 0o4755 if wrapper == gate else 0o755)
            publish(gate, GATE, 0o4755)
        else:
            for path in paths:
                saved = STORE / PATHS[path]

                if existing[path] or legacy:
                    publish(saved, path)
                if existing[path]:
                    divert(path, False)
            GATE.unlink(missing_ok=True)

            for name in PATHS.values():
                (STORE / name).unlink(missing_ok=True)


def sync_rules(home, enabled):
    """Edit only managed rule text, as the unprivileged agent."""
    for relative in ('.cursor/rules/agentswsl.mdc', '.codex/AGENTS.md', '.gemini/GEMINI.md'):
        path = home / relative

        if not path.is_file():
            continue
        before = path.read_text()
        lines = before.splitlines(keepends=True)
        managed = relative.endswith('.mdc')
        after = []

        for line in lines:
            value = line.rstrip('\r\n')

            if value == '<!-- AgentsWSL begin -->':
                managed = True
            elif value == '<!-- AgentsWSL end -->':
                if enabled and managed:
                    after.append(MESSAGE + '\n')
                managed = False

            if not managed or value not in (MESSAGE, LEGACY_MESSAGE):
                after.append(line)

        if enabled and relative.endswith('.mdc'):
            if after and not after[-1].endswith('\n'):
                after[-1] += '\n'
            after.append(MESSAGE + '\n')
        text = ''.join(after)

        if text != before:
            with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as handle:
                handle.write(text)
            os.replace(handle.name, path)


def main(args):
    action, = args[:1]

    if action == 'rules':
        sync_rules(Path.home(), args[1] == 'on')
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
