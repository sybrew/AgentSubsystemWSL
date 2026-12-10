#!/usr/bin/python3
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Install the exact remote server selected by the Windows Antigravity IDE 2.9.0 connector."""

import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import pwd
import shutil
import stat
import sys
import tarfile
import tempfile
import urllib.request


VERSION = '2.9.0'
COMMIT = '021820754b38bd33967f549fa46e3962c493e320'
BUILD = f'{VERSION}-{COMMIT}'
ARCHIVE_SIZE = 70_641_200
# SHA-256 observed independently from the connector's Google edge endpoint and dl.google.com.
SHA256 = '397a6fe04d12140579dedca98687f4d8bbdc6e0f6c84ed37177f4f2b435908be'
URL = f'https://dl.google.com/release2/j0qc3/antigravity/stable/{BUILD}/linux-x64/Antigravity%20IDE-reh.tar.gz'
PREFIX = Path('/opt/agentswsl-tools')
PAYLOAD = PREFIX / f'antigravity-remote-{BUILD}'
RECEIPT = '.agentswsl-archive-sha256'
ENTRY = 'bin/antigravity-ide-server'


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError('Google changed the pinned server URL; review it before installing.')


def fetch(destination):
    digest = hashlib.sha256()
    total = 0

    with (
        urllib.request.build_opener(NoRedirect).open(URL, timeout=30) as response,
        destination.open('xb') as out,
    ):
        if response.status != 200 or response.geturl() != URL:
            raise ValueError('Unexpected Google server archive response.')

        while chunk := response.read(1024 * 1024):
            total += len(chunk)

            if total > ARCHIVE_SIZE:
                raise ValueError('Google server archive exceeds the pinned size.')
            digest.update(chunk)
            out.write(chunk)

    if total != ARCHIVE_SIZE or digest.hexdigest() != SHA256:
        raise ValueError('Google server archive failed its size or SHA-256 check.')


def checked_members(archive):
    entries = {}
    expanded = 0

    for member in archive:
        path = PurePosixPath(member.name)

        if path == PurePosixPath('.') and member.isdir():
            continue

        if (
            path.is_absolute()
            or '..' in path.parts
            or '\\' in str(path)
            or path in entries
            or str(path) == RECEIPT
            or not (member.isdir() or member.isreg())
        ):
            raise ValueError('Unexpected file type or path in the remote server archive.')
        expanded += member.size

        if len(entries) >= 20_000 or expanded > 1024**3:
            raise ValueError('Remote server archive exceeds extraction limits.')
        entries[path] = member

    for path in entries:
        for parent in path.parents:
            if parent in entries and not entries[parent].isdir():
                raise ValueError('Archive paths overlap a regular file.')

    for path in [ENTRY, 'node', 'out/server-main.js', 'product.json']:
        if PurePosixPath(path) not in entries or not entries[PurePosixPath(path)].isreg():
            raise ValueError(f'Missing remote server file: {path}')

    return entries


def install_program():
    # Staging and publication are root-only. First authenticate the entire archive and
    # preflight every entry. Only create regular files and directories; ignore all archive
    # ownership and strip write, set-ID and special mode bits from the published program.
    with tempfile.TemporaryDirectory(prefix='.antigravity-remote-', dir=PREFIX) as temp:
        stage = Path(temp)
        archive_path = stage / 'server.tgz'
        fetch(archive_path)
        tree = stage / 'payload'
        tree.mkdir(mode=0o700)

        with tarfile.open(archive_path, 'r:gz') as archive:
            entries = checked_members(archive)

            for path, member in entries.items():
                target = tree / path

                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)

                with archive.extractfile(member) as source, target.open('xb') as dest:
                    shutil.copyfileobj(source, dest, length=1024 * 1024)
                target.chmod(0o555 if member.mode & 0o111 else 0o444)
        product = json.loads((tree / 'product.json').read_text())

        if (
            product.get('ideVersion'),
            product.get('commit'),
            product.get('serverApplicationName'),
        ) != (VERSION, COMMIT, 'antigravity-ide-server'):
            raise ValueError("Google's remote product metadata differs from the Windows build.")
        (tree / RECEIPT).write_text(SHA256 + '\n')
        (tree / RECEIPT).chmod(0o444)

        for directory, _, _ in os.walk(tree, topdown=False):
            # The publishing owner needs write permission on the top directory to move it
            # to a different parent. The unprivileged agent can only read and traverse it.
            os.chmod(directory, 0o755 if Path(directory) == tree else 0o555)
        tree.rename(PAYLOAD)


def trusted(path, directory=False):
    metadata = path.lstat()
    check_type = stat.S_ISDIR if directory else stat.S_ISREG

    if metadata.st_uid != 0 or metadata.st_mode & 0o022 or not check_type(metadata.st_mode):
        raise ValueError(f'Untrusted remote server path: {path}')


def check_program():
    for path in [PAYLOAD, PAYLOAD / 'bin', PAYLOAD / 'out']:
        trusted(path, directory=True)

    for path in [ENTRY, 'node', 'out/server-main.js', RECEIPT]:
        trusted(PAYLOAD / path)

    if (PAYLOAD / RECEIPT).read_text() != SHA256 + '\n' or any(
        not (PAYLOAD / path).stat().st_mode & 0o111 for path in [ENTRY, 'node']
    ):
        raise ValueError('Pinned remote server installation is incomplete.')


def user_link(check_only):
    # Drop all privileges before touching agent-controlled paths. Use directory FDs and
    # reject symlinks for both parent directories. The expected version link is published
    # only if absent or if the vendor's failed first-run attempt left an empty directory.
    account = pwd.getpwnam('agent')

    if account.pw_uid == 0 or account.pw_dir != '/home/agent':
        raise ValueError('Unexpected Linux agent account.')
    os.setgroups([])
    os.setgid(account.pw_gid)
    os.setuid(account.pw_uid)
    flags = os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open(account.pw_dir, flags)

    for name in ['.antigravity-ide-server', 'bin']:
        if os.fstat(parent).st_uid != account.pw_uid:
            raise ValueError('Unexpected owner of the remote server directory.')

        if not check_only:
            try:
                os.mkdir(name, 0o700, dir_fd=parent)
            except FileExistsError:
                pass
        child = os.open(name, flags, dir_fd=parent)
        os.close(parent)
        parent = child

    if os.fstat(parent).st_uid != account.pw_uid:
        raise ValueError('Unexpected owner of the remote server bin directory.')

    try:
        info = os.stat(BUILD, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        info = None

    if info is not None:
        if stat.S_ISLNK(info.st_mode) and os.readlink(BUILD, dir_fd=parent) == str(PAYLOAD):
            return

        if check_only or not stat.S_ISDIR(info.st_mode) or info.st_uid != account.pw_uid:
            raise ValueError('An existing Antigravity server path needs review.')
        os.rmdir(BUILD, dir_fd=parent)  # Only an empty directory can be removed.

    if check_only:
        raise ValueError('The pinned Antigravity server link is missing.')
    os.symlink(str(PAYLOAD), BUILD, dir_fd=parent)


def main():
    if os.getuid() != 0 or sys.argv[1:] not in ([], ['--check']):
        raise ValueError('Expected root invocation with optional --check.')
    os.umask(0o077)
    check_only = bool(sys.argv[1:])
    trusted(PREFIX.parent, directory=True)
    trusted(PREFIX, directory=True)

    if not check_only:
        # A directory FD is also a flock target. No permanent lock file or cross-filesystem rename.
        with_lock = os.open(PREFIX, os.O_DIRECTORY | os.O_NOFOLLOW)
        fcntl.flock(with_lock, fcntl.LOCK_EX)

        if not os.path.lexists(PAYLOAD):
            install_program()
    check_program()
    user_link(check_only)


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, tarfile.TarError) as error:
        print(f'AgentSubSystem Antigravity: {error}', file=sys.stderr)
        sys.exit(1)
