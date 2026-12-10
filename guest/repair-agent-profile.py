# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Repair only the three known root-owned directories used by older GUI profiles."""

from contextlib import ExitStack
import os
import pwd
import stat


def mount_id(fd):
    # st_dev is identical on a same-filesystem bind mount. The open descriptor
    # has its own Linux mount ID even if a pathname is renamed concurrently.
    with open(f'/proc/self/fdinfo/{fd}', encoding='ascii') as info:
        for line in info:
            if line.startswith('mnt_id:'):
                return int(line.split()[1])
    raise RuntimeError('Cannot verify the mount of an editor profile directory.')


def repair(root_fd, uid, gid):
    if uid <= 0 or gid <= 0:
        raise ValueError('The Linux agent needs a non-root identity.')
    base_mount = mount_id(root_fd)
    candidates = []

    with ExitStack() as opened:
        parent = root_fd

        # No directory listing, recursive ownership change, or file access.
        for index, name in enumerate(('home', 'agent', '.config', 'Cursor', 'User')):
            try:
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            except FileNotFoundError:
                if index >= 2:
                    break  # New profiles will be created by the unprivileged app.
                raise
            opened.callback(os.close, fd)

            if mount_id(fd) != base_mount:
                raise ValueError('An editor profile component crosses a mount.')
            entry = os.fstat(fd)

            if index == 0:
                if entry.st_uid != 0 or entry.st_mode & 0o022:
                    raise ValueError('The Linux home parent is not protected.')
            elif index == 1:
                if entry.st_uid != uid:
                    raise ValueError('The Linux agent does not own its home directory.')
            elif entry.st_uid != uid:
                if (
                    entry.st_uid != 0
                    or entry.st_gid != 0
                    or entry.st_mode & (stat.S_ISUID | stat.S_ISGID)
                ):
                    raise ValueError(
                        'An editor profile directory has unexpected ownership or special permissions.'
                    )
                candidates.append(fd)
            parent = fd

        # Validate the entire existing chain before changing any ownership.
        # Work from the deepest entry out to keep the parents protected until last.
        for fd in reversed(candidates):
            os.fchown(fd, uid, gid)

    return len(candidates)


def main():
    agent = pwd.getpwnam('agent')

    if os.geteuid() != 0 or agent.pw_dir != '/home/agent':
        raise RuntimeError('Profile repair requires the managed Linux agent account and root.')
    root = os.open('/', os.O_RDONLY | os.O_DIRECTORY)

    try:
        return repair(root, agent.pw_uid, agent.pw_gid)
    finally:
        os.close(root)


if __name__ == '__main__':
    print(f'Repaired {main()} editor profile directories.')
