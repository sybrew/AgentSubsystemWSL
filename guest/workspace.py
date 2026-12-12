# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Prepare a named workspace from folders already accessible to the Linux agent."""

import contextlib
import errno
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
from pathlib import Path, PurePosixPath


MARKER = 'user.agentsubsystem.folders'
CONFLICT = 'The generated workspace has changed. Check its files in ~/Workspaces before trying again.'


def mounted_roots(declared, mountinfo):
    # A missing drive can leave a reserved directory. Only accept the actual
    # Windows mount, including a read-only one. Ignore unrelated private scans.
    available = set()
    seen = set()

    for line in mountinfo:
        before, after = line.split(' - ', 1)
        fields = before.split()
        root = fields[4]
        if root not in declared:
            continue
        kind, _, options = after.split()[:3]
        windows = kind == 'drvfs' or (kind == '9p' and 'aname=drvfs' in options)
        if root in seen or fields[3] != '/' or not windows:
            available.discard(root)
        else:
            available.add(root)
        seen.add(root)

    return available


def check_directory(path):
    # The workspace is reopened by path. Redirected components could otherwise
    # lead outside the selected share or make the editor follow a different root.
    target = Path(path)
    if not target.is_dir() or not os.access(target, os.R_OK | os.X_OK):
        raise ValueError(f'Cannot open {path}. Check Folder access and the folder location.')
    if target.resolve(strict=True) != target:
        raise ValueError(f'{path} is redirected. Select the original folder instead.')


def workspace(request, available):
    key = request.get('key') if isinstance(request, dict) else None
    if not isinstance(key, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,48}-[a-f0-9]{16}', key):
        raise ValueError('Invalid workspace identifier.')
    if 'original' in request and (not isinstance(request['original'], str)
                                  or not re.fullmatch('[a-f0-9]{64}', request['original'])):
        raise ValueError('Invalid workspace folder fingerprint.')
    members = request.get('folders')
    if not isinstance(members, list) or not members:
        raise ValueError('Add at least one folder to the workspace.')

    names, paths = set(), set()
    folders = []

    for member in members:
        if not isinstance(member, dict):
            raise ValueError('Invalid workspace folder.')
        root, path, name = (member.get(field) for field in ('root', 'path', 'name'))
        if not all(isinstance(item, str) and item and not re.search(r'[\\\x00-\x1f\x7f]', item)
                   for item in (root, path, name)):
            raise ValueError('Invalid workspace folder or name.')
        if '/' in name or name in ('.', '..') or len(name.encode('utf-8')) > 255:
            raise ValueError('Choose a shorter folder name without path separators.')
        if name.casefold() in names or path in paths:
            raise ValueError('Workspace folders and their names must be unique.')
        location = PurePosixPath(path)
        if (not root.startswith('/work/') or root != str(PurePosixPath(root))
                or path != str(location) or '..' in location.parts or not location.is_relative_to(root)):
            raise ValueError('Each workspace folder must be inside its assigned share.')
        if root not in available:
            raise ValueError(f'{root} is unavailable. Check Folder access and try again.')
        check_directory(path)
        names.add(name.casefold())
        paths.add(path)
        folders.append({'name': name, 'path': path})

    return key, folders


def fingerprint(folders):
    # The editor document is user-editable. Validate even previously generated
    # entries before using a name as a path or a field in the host digest.
    if not isinstance(folders, list) or not folders:
        raise ValueError(CONFLICT)
    digest = hashlib.sha256()
    for item in folders:
        if not isinstance(item, dict) or set(item) != {'name', 'path'}:
            raise ValueError(CONFLICT)
        name, path = item['name'], item['path']
        if (not isinstance(name, str) or not name or '/' in name or name in ('.', '..')
                or not isinstance(path, str) or not path.startswith('/') or '..' in PurePosixPath(path).parts
                or re.search(r'[\\\x00-\x1f\x7f]', name + path)):
            raise ValueError(CONFLICT)
        digest.update(f'{name}\t{path}\n'.encode('utf-8'))
    return digest.hexdigest()


def read_document(document):
    if document.is_symlink() or (document.exists() and not document.is_file()):
        raise ValueError(CONFLICT)
    if not document.exists():
        return {}, None
    content = document.read_bytes()
    try:
        data = json.loads(content.decode('utf-8-sig'))
    except ValueError:
        raise ValueError(CONFLICT) from None
    if not isinstance(data, dict) or 'folders' not in data:
        raise ValueError(CONFLICT)
    return data, content


def write_document(document, data, before):
    # Publish a complete file. If the editor saved changes during preparation,
    # keep its version and let the next launch retry with the new settings.
    staged = tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=document.parent, delete=False)
    temp = Path(staged.name)
    try:
        with staged:
            json.dump(data, staged, ensure_ascii=False, indent=2)
            staged.write('\n')
        if before is None:
            os.link(temp, document)
        else:
            if document.is_symlink() or not document.is_file() or document.read_bytes() != before:
                raise ValueError(CONFLICT)
            os.replace(temp, document)
    finally:
        temp.unlink(missing_ok=True)


def check_link(link, target):
    if not link.is_symlink() or os.readlink(link) != target:
        raise ValueError(CONFLICT)


def remove_link(link, target):
    check_link(link, target)
    link.unlink()


def reconcile(descriptor, key, folders, original, saved, before, document, created):
    links = Path('/proc/self/fd') / str(descriptor)
    prior = saved['folders'] if before is not None else folders
    previous = fingerprint(prior)
    current = fingerprint(folders)

    # Keep the last applied fingerprint on the directory. Editor saves can
    # replace the document inode. Older directories use the original host hash.
    try:
        marker = os.getxattr(descriptor, MARKER)
    except OSError as error:
        if error.errno != errno.ENODATA:
            raise
        marker = None
    if marker is not None:
        if marker != f'{key}:{previous}'.encode('ascii'):
            raise ValueError(CONFLICT)
    elif previous != current and previous != original:
        raise ValueError(CONFLICT)

    old = {} if created else {entry['name']: entry['path'] for entry in prior}
    new = {entry['name']: entry['path'] for entry in folders}
    for name, target in old.items():
        check_link(links / name, target)
    for name in new.keys() - old.keys():
        if os.path.lexists(links / name):
            raise ValueError(CONFLICT)

    # Keep the directory and untouched links in place for open terminals.
    # Roll back in reverse order, without overwriting a competing user file.
    with contextlib.ExitStack() as undo:
        for name, target in old.items():
            if new.get(name) != target:
                link = links / name
                remove_link(link, target)
                undo.callback(link.symlink_to, target, target_is_directory=True)
        for name, target in new.items():
            if old.get(name) != target:
                link = links / name
                link.symlink_to(target, target_is_directory=True)
                undo.callback(remove_link, link, target)

        updated = f'{key}:{current}'.encode('ascii')
        if marker != updated:
            os.setxattr(descriptor, MARKER, updated)
            if marker is None:
                undo.callback(os.removexattr, descriptor, MARKER)
            else:
                undo.callback(os.setxattr, descriptor, MARKER, marker)
        if before is None or prior != folders:
            saved['folders'] = folders
            write_document(document, saved, before)
        undo.pop_all()


def publish(directory, key, folders, original=None):
    links = directory / key
    document = directory / (key + '.code-workspace')
    saved, before = read_document(document)
    if links.is_symlink() or (links.exists() and not links.is_dir()):
        raise ValueError(CONFLICT)
    created = not links.exists()
    if not created and before is None:
        # Never populate an unrelated pre-existing directory.
        for folder in folders:
            check_link(links / folder['name'], folder['path'])
    if created:
        links.mkdir(mode=0o700)
    try:
        descriptor = os.open(links, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            reconcile(descriptor, key, folders, original, saved, before, document, created)
        finally:
            os.close(descriptor)
    except BaseException:
        if created:
            with contextlib.suppress(OSError):
                links.rmdir()
        raise


def prepare(home, key, folders, original=None):
    import fcntl

    directory = home / 'Workspaces'
    directory.mkdir(mode=0o700, exist_ok=True)
    descriptor = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(descriptor)
        if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o022:
            raise ValueError('The Linux Workspaces directory must be writable only by agent.')
        # Concurrent IDE and terminal launches can request the same definition.
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        publish(Path('/proc/self/fd') / str(descriptor), key, folders, original)
    finally:
        os.close(descriptor)


def main():
    import pwd

    home = Path('/home/agent')
    if os.geteuid() == 0 or pwd.getpwuid(os.geteuid()).pw_name != 'agent' or home.resolve(strict=True) != home:
        raise ValueError('Open this workspace using the Linux agent account.')
    receipt = Path('/run/agentswsl-mask-ready')
    if not receipt.is_file() or not receipt.stat().st_size:
        raise ValueError('Wait for the folder protection check to finish.')
    declared = set(Path('/etc/agentswsl-hide-roots').read_text(encoding='utf-8').splitlines())
    pending = Path('/run/agentswsl-pending-folders')
    if pending.is_file():
        declared.difference_update(pending.read_text(encoding='utf-8').splitlines())
    with Path('/proc/self/mountinfo').open(encoding='utf-8', errors='replace') as mounts:
        available = mounted_roots(declared, mounts)
    request = json.load(sys.stdin.buffer)
    key, folders = workspace(request, available)
    prepare(home, key, folders, request.get('original'))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        sys.exit(f'Cannot prepare workspace. {error}')
