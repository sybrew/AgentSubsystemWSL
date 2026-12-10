# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Stage Linux editor payloads without installing packages or running maintainer scripts."""

import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile


def extract_editor(stream, destination, tool):
    destination.mkdir(parents=True, exist_ok=False)
    root = destination.resolve()
    prefix = ('usr', 'share', 'cursor') if tool == 'grok-build' else ('Antigravity IDE',)
    links = []
    seen = set()
    total = 0

    with tarfile.open(fileobj=stream, mode='r|*') as archive:
        for index, member in enumerate(archive):
            name = PurePosixPath(member.name)

            if (
                index >= 150000
                or name.is_absolute()
                or '..' in name.parts
                or '\\' in member.name
                or len(member.name) > 4096
            ):
                raise ValueError('Invalid editor archive layout')

            if name.parts[: len(prefix)] != prefix:
                if tool == 'antigravity' and name.parts:
                    raise ValueError('Unrecognized Antigravity archive layout')
                continue
            parts = name.parts if tool == 'grok-build' else name.parts[len(prefix) :]

            if not parts:
                if not member.isdir():
                    raise ValueError('Invalid editor root directory')
                continue
            path = root.joinpath(*parts)

            if path in seen:
                raise ValueError('Duplicate file in editor archive')
            seen.add(path)

            if member.isdir():
                path.mkdir(parents=True, exist_ok=True)
            elif member.issym():
                # Defer relative links until ordinary files are complete. No
                # archive entry can use an earlier link as its write target.
                link = PurePosixPath(member.linkname)

                if link.is_absolute() or '..' in link.parts or '\\' in member.linkname:
                    raise ValueError('An editor link points outside the staged application')
                links.append((path, member.linkname))
            elif member.isreg() and not member.issparse():
                total += member.size

                if member.size < 0 or total > 3 * 1024**3:
                    raise ValueError('Editor payload exceeds the unpacking limit')
                path.parent.mkdir(parents=True, exist_ok=True)

                with path.open('xb') as target, archive.extractfile(member) as source:
                    shutil.copyfileobj(source, target, 1024 * 1024)
                path.chmod(0o755 if member.mode & 0o111 else 0o644)
            else:
                raise ValueError('Unsupported file type in editor archive')

    for path, target in links:
        path.parent.mkdir(parents=True, exist_ok=True)

        if not (path.parent / target).is_file() or path.exists():
            raise ValueError('Unsupported editor link target or conflicting path')

    for path, target in links:
        path.symlink_to(target)


def check_cursor_package(archive, version):
    fields = subprocess.check_output(
        [
            '/usr/bin/dpkg-deb',
            '--show',
            '--showformat=${Package}\n${Architecture}\n${Version}',
            str(archive),
        ],
        text=True,
        timeout=30,
    ).splitlines()

    if (
        len(fields) != 3
        or fields[:2] != ['cursor', 'amd64']
        or not re.fullmatch(re.escape(version) + r'-[0-9]+', fields[2])
    ):
        raise ValueError(
            'The Debian package does not match the selected Grok Build version or architecture'
        )

    # Ask APT to model this precise .deb against the installed package state.
    # Only the program directory will be extracted; dependencies must already fit.
    if archive.suffix != '.deb' or not archive.is_absolute():
        raise ValueError('Expected a local Debian package')
    result = subprocess.run(
        [
            '/usr/bin/apt-get',
            '--simulate',
            '--no-install-recommends',
            '--no-remove',
            '-o',
            'Debug::NoLocking=1',
            'install',
            str(archive),
        ],
        capture_output=True,
        text=True,
        env={'PATH': '/usr/sbin:/usr/bin:/sbin:/bin', 'LC_ALL': 'C'},
        timeout=60,
    )
    changes = re.findall(r'^(?:Inst|Remv|Purg|Conf) ([^\s:]+)', result.stdout, re.M)
    others = sorted(set(changes) - {'cursor'})

    if result.returncode:
        raise ValueError(
            'APT could not verify the installed Linux dependencies for Grok Build. The existing editor stays active.'
        )

    if others:
        raise ValueError(
            'Grok Build needs Linux dependency changes ('
            + ', '.join(others[:8])
            + '). The existing editor stays active.'
        )


def stage_desktop(tool, version, archive, app):
    if tool == 'antigravity':
        with archive.open('rb') as stream:
            extract_editor(stream, app, tool)

        return Path('bin/antigravity-ide')

    if tool != 'grok-build':
        raise ValueError('Unknown desktop tool')
    check_cursor_package(archive, version)

    with subprocess.Popen(
        ['/usr/bin/dpkg-deb', '--fsys-tarfile', str(archive)], stdout=subprocess.PIPE
    ) as deb:
        try:
            with deb.stdout:
                extract_editor(deb.stdout, app, tool)
        except BaseException:
            deb.kill()
            raise

        if deb.wait() != 0:
            raise ValueError('Could not read the Grok Build payload')

    return Path('usr/share/cursor/bin/grok-build')


def check_desktop(tool, version, command):
    import pwd

    base = command.parent.parent
    product = json.loads((base / 'resources/app/product.json').read_text())
    identity = 'cursor' if tool == 'grok-build' else 'antigravity-ide'
    published = product.get('version' if tool == 'grok-build' else 'ideVersion')
    commit = product.get('commit', '')

    if (
        product.get('applicationName') != identity
        or published != version
        or not re.fullmatch('[0-9a-f]{40}', commit)
    ):
        raise ValueError('Editor identity or build version does not match the selected update')
    account = pwd.getpwnam('agent')

    if os.getuid() not in (0, account.pw_uid):
        raise ValueError('The editor version check must run as agent')

    with tempfile.TemporaryDirectory(prefix='agentswsl-editor-check-') as home:
        args = []

        if os.getuid() == 0:
            os.chown(home, account.pw_uid, account.pw_gid)
            args = ['/usr/sbin/runuser', '-u', 'agent', '--']
        args += [
            '/usr/bin/env',
            '-i',
            'HOME=' + home,
            'PATH=/usr/bin:/bin',
            'DONT_PROMPT_WSL_INSTALL=1',
            str(command),
            '--version',
        ]
        probe = subprocess.run(
            args,
            cwd=home,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=40,
            check=True,
        )
    lines = {line.strip() for line in probe.stdout.splitlines()}

    if product['version'] not in lines or commit not in lines:
        raise ValueError('The staged editor did not report its expected version and build as agent')
