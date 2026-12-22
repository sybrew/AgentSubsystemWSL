#!/usr/bin/python3
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Prepare the matching SSH server for the installed Windows Antigravity IDE."""

from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import pwd
import re
import shutil
import stat
import sys
import tarfile
import tempfile
import urllib.request


MAX_DOWNLOAD = 256 * 1024**2
RECEIPT = '.agentswsl-archive-sha256'
ENTRY = 'bin/antigravity-ide-server'


def build_id(version, commit):
    if not re.fullmatch(r'[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}', version) or not re.fullmatch(r'[0-9a-f]{40}', commit):
        raise ValueError('Invalid Antigravity IDE version or commit.')
    return f'{version}-{commit}'


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError('Unexpected redirect from the Google server archive.')


def fetch(destination, build):
    url = f'https://dl.google.com/release2/j0qc3/antigravity/stable/{build}/linux-x64/Antigravity%20IDE-reh.tar.gz'
    digest = hashlib.sha256()
    total = 0

    with (
        urllib.request.build_opener(NoRedirect).open(url, timeout=30) as response,
        destination.open('xb') as out,
    ):
        size = int(response.headers.get('Content-Length', 0))

        if response.status != 200 or response.geturl() != url or not 0 < size <= MAX_DOWNLOAD:
            raise ValueError('Unexpected Google server archive response.')

        while chunk := response.read(1024 * 1024):
            total += len(chunk)

            if total > size:
                raise ValueError('Google server archive exceeds its declared size.')
            digest.update(chunk)
            out.write(chunk)

    if total != size:
        raise ValueError('Google server archive download is incomplete.')

    # Google supplies the build over HTTPS. The digest records which bytes we received.
    return digest.hexdigest()


def checked_members(archive):
    entries = {}
    expanded = 0

    for member in archive:
        path = PurePosixPath(member.name)

        if path == PurePosixPath('.') and member.isdir():
            continue

        if (
            not path.parts
            or path.is_absolute()
            or '..' in path.parts
            or '\\' in str(path)
            or path in entries
            or path.parts[0] == RECEIPT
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


@contextmanager
def owned(path, *, directory=False, create=False):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK

    if directory:
        flags |= os.O_DIRECTORY

        if create:
            try:
                path.mkdir(mode=0o700)
            except FileExistsError:
                pass
    elif create:
        flags |= os.O_CREAT
    fd = os.open(path, flags, 0o600)

    try:
        info = os.fstat(fd)

        if info.st_uid != os.geteuid() or info.st_mode & 0o022:
            raise ValueError('Unsafe Antigravity server ownership or permissions.')

        if not directory and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
            raise ValueError('Unexpected Antigravity server file type.')

        # Anchor subsequent lookups to the opened directory even if the IDE moves it.
        yield Path(f'/proc/self/fd/{fd}') if directory else fd
    finally:
        os.close(fd)


def check_program(tree, version, commit):
    with owned(tree / 'product.json') as metadata:
        size = os.fstat(metadata).st_size

        if size > 4 * 1024**2:
            raise ValueError('Antigravity server metadata is too large.')
        product = json.loads(os.read(metadata, size))

    if not isinstance(product, dict) or (
        product.get('ideVersion'),
        product.get('commit'),
        product.get('serverApplicationName'),
    ) != (version, commit, 'antigravity-ide-server'):
        raise ValueError('Antigravity server metadata differs from the Windows build.')

    with owned(tree / 'bin', directory=True) as binary, owned(tree / 'out', directory=True) as scripts:
        for path in (binary / 'antigravity-ide-server', tree / 'node', scripts / 'server-main.js'):
            with owned(path) as fd:
                info = os.fstat(fd)

                if not info.st_size or (path.suffix != '.js' and not info.st_mode & stat.S_IXUSR):
                    raise ValueError('Incomplete Antigravity server installation.')

    # The IDE can also install a matching server itself. Only our downloads have a receipt.
    if os.path.lexists(tree / RECEIPT):
        with owned(tree / RECEIPT) as receipt:
            if not re.fullmatch(rb'[0-9a-f]{64}\n', os.read(receipt, 66)):
                raise ValueError('Invalid Antigravity download receipt.')


def install_program(directory, version, commit):
    build = build_id(version, commit)
    target = directory / build

    # Concurrent launches of the same editor share a download. Other builds can start independently.
    with owned(directory / f'.{build}.lock', create=True) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)

        if os.path.lexists(target):
            with owned(target, directory=True) as existing:
                if any(existing.iterdir()):
                    check_program(existing, version, commit)
                    return

        with tempfile.TemporaryDirectory(prefix='.download-', dir=directory) as temp:
            stage = Path(temp)
            archive_path = stage / 'server.tgz'
            digest = fetch(archive_path, build)
            tree = stage / 'payload'
            tree.mkdir(mode=0o700)

            with tarfile.open(archive_path, 'r:gz') as archive:
                for path, member in checked_members(archive).items():
                    output = tree / path

                    if member.isdir():
                        output.mkdir(parents=True, exist_ok=True)
                        continue
                    output.parent.mkdir(parents=True, exist_ok=True)

                    with archive.extractfile(member) as source, output.open('xb') as dest:
                        shutil.copyfileobj(source, dest, length=1024 * 1024)
                    output.chmod(0o700 if member.mode & 0o111 else 0o600)

            (tree / RECEIPT).write_text(digest + '\n')
            check_program(tree, version, commit)

            # A failed first run can leave an empty directory. Rename replaces only an empty one.
            tree.rename(target)


def prepare(home, version, commit):
    with (
        owned(home, directory=True) as root,
        owned(root / '.antigravity-ide-server', directory=True, create=True) as data,
        owned(data / 'bin', directory=True, create=True) as directory,
    ):
        install_program(directory, version, commit)


def main():
    account = pwd.getpwnam('agent')

    if (
        len(sys.argv) != 3
        or account.pw_uid == 0
        or account.pw_dir != '/home/agent'
        or os.getuid() != account.pw_uid
        or os.geteuid() != account.pw_uid
    ):
        raise ValueError('Expected an Antigravity version and commit from the Linux agent account.')
    os.umask(0o077)
    prepare(Path(account.pw_dir), *sys.argv[1:])


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, ValueError, tarfile.TarError) as error:
        print(f'AgentSubSystem Antigravity: {error}', file=sys.stderr)
        sys.exit(1)
