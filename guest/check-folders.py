# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Verify the guest's Windows mount sources, permissions and top-level accessibility."""

import os
import re
import stat
import sys
from pathlib import Path


def unescape(value):
    return re.sub(r'\\([0-7]{3})', lambda match: chr(int(match[1], 8)), value)


def reserved_directory(target):
    """A missing share must deny the agent access, including through its parents."""
    path = Path(target)
    if not path.is_absolute() or '..' in path.parts or path == Path('/'):
        return False
    for parent in (*reversed(path.parents), path):
        info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            return False
    return stat.S_IMODE(info.st_mode) == 0


def verify(fstab, mountinfo, access=os.access, reserved=None):
    expected = {}

    for line in fstab.splitlines():
        fields = line.split()

        if not fields or fields[0].startswith('#') or len(fields) < 4 or fields[2] != 'drvfs':
            continue
        source, target = map(unescape, fields[:2])
        options = set(fields[3].split(','))

        if target in expected or len(options & {'ro', 'rw'}) != 1:
            raise ValueError('Invalid declared Windows folder mount.')
        expected[target] = source, options
    available = set()
    mounted = set()

    for line in mountinfo.splitlines():
        fields = line.split()
        mount_type, source, options = fields[fields.index('-') + 1 :][:3]
        target = unescape(fields[4])
        mounted.add(target)

        if mount_type != 'drvfs' and not (mount_type == '9p' and 'aname=drvfs' in options):
            if target in expected:
                raise ValueError('The declared folder has an unexpected filesystem.')
            continue

        if target not in expected or target in available:
            raise ValueError('The guest has an unexpected Windows folder mount.')
        requested_source, requested = expected[target]

        if fields[3] != '/' or unescape(source).casefold() != requested_source.casefold():
            raise ValueError('The mounted Windows folder differs from the declared source.')
        active = set(fields[5].split(','))

        if not requested.intersection({'ro', 'rw', 'nodev', 'nosuid'}).issubset(active):
            raise ValueError('The mount options differ from the requested permissions.')

        if not access(target, os.R_OK | os.X_OK) or access(target, os.W_OK) != ('rw' in requested):
            raise ValueError("The agent's access differs from the requested permissions.")
        available.add(target)

    if not expected:
        raise ValueError('A declared Windows folder is missing.')
    pending = []
    for target, (_, options) in expected.items():
        if target in available:
            continue
        if ('noauto' not in options or reserved is None
                or any(m == target or m.startswith(target + '/') for m in mounted)
                or not reserved(target)):
            raise ValueError('A declared Windows folder is missing.')
        pending.append(target)
    return pending


if __name__ == '__main__':
    import pwd

    try:
        uid = os.geteuid()

        if uid == 0 or pwd.getpwuid(uid).pw_name != 'agent':
            raise ValueError('Mount checks require the unprivileged agent.')
        pending = verify(Path('/etc/fstab').read_text(), Path('/proc/self/mountinfo').read_text(),
                         reserved=reserved_directory)
        if sys.argv[1:] == ['--pending']:
            for target in pending:
                print(target)
        elif sys.argv[1:]:
            raise ValueError('Unexpected folder verification option.')
    except (OSError, ValueError, KeyError) as error:
        sys.exit(str(error))
