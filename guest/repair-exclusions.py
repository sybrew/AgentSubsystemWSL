# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Replace one compatible pair of exclusion helpers without changing mounts."""

import base64
import contextlib
import fcntl
import hashlib
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path


RUN = Path('/run')
TRANSACTION = Path('/var/lib/agentswsl/mount-transaction')
WATCHER = Path('/usr/local/sbin/agentswsl-watch-exclusions')
SCANNER = Path('/usr/local/sbin/agentswsl-hide-secrets')
POLICY = (Path('/etc/fstab'), Path('/etc/agentswsl-hide-roots'), Path('/etc/agentswsl-hidden-globs'),
          Path('/usr/local/sbin/agentswsl-check-folders'))
PREVIOUS = {
    ('a13dce4721247b2ab1816913e610412f15426b2165366df82e9f4f5e9795227a',
     '1b2e26754b745ce7491ebd5c4d6fe50e233c0ca262b7cc423d046e5e4569dbcb'),
    ('2128692a6c63da7399a1dd85cc5ad7a52cd7a4bada03bf4ae2fe8a493c135cbc',
     'f47f09568a50459704b5a261ce202f7c87554ec4d0618a557b17cc9b3827ab79'),
    ('c8ec43262e73d22e41101850f0826a3ceb8eedcaac9214facab3b5fdfbc6bdfe',
     'f47f09568a50459704b5a261ce202f7c87554ec4d0618a557b17cc9b3827ab79'),
    ('153ee06921e5abeea7454266a68749391c8fe7c9fdc160234e56ec196f6fa7c5',
     '44cf6d1c7dd0db82b619eb598e461fa2fc2017d1565a00af8b354fee3ba3b176'),
}
LOCKS = ('refresh', 'scoped-refresh', 'mask', 'watch')
OWNER = 0
BUSY = 75
UNSUPPORTED = 76


def trusted(path):
    info = path.lstat()

    if not stat.S_ISREG(info.st_mode) or info.st_uid != OWNER or info.st_mode & 0o022:
        raise ValueError('Unexpected helper or receipt ownership.')

    return path.read_bytes()


def replace(path, data, mode):
    out = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)

    try:
        with out:
            out.write(data)
            out.flush()
            os.fchmod(out.fileno(), mode)
            os.fsync(out.fileno())
        os.replace(out.name, path)
    finally:
        Path(out.name).unlink(missing_ok=True)


def check(option):
    return subprocess.check_output([SCANNER, option], stdin=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, timeout=5)


def upgrade(watcher, scanner):
    if TRANSACTION.exists() or TRANSACTION.is_symlink():
        return BUSY

    old_watch = trusted(WATCHER)
    old_scan = trusted(SCANNER)

    if (old_watch, old_scan) == (watcher, scanner):
        return 0

    if tuple(hashlib.sha256(script).hexdigest() for script in (old_watch, old_scan)) not in PREVIOUS:
        return UNSUPPORTED

    receipt = RUN / 'agentswsl-mask-ready'
    policy = tuple(path.read_bytes() for path in POLICY)
    previous = trusted(receipt)
    check('--check-ready')

    # A launcher may check only for a nonempty receipt. Temporarily close
    # that gate until both scripts are installed and all other inputs agree.
    receipt.unlink()

    try:
        replace(WATCHER, watcher, 0o700)
        replace(SCANNER, scanner, 0o755)
        signature = check('--signature')

        if (not re.fullmatch(rb'[a-f0-9]{64}\n', signature) or signature == previous
                or tuple(path.read_bytes() for path in POLICY) != policy):
            raise ValueError('The protection policy changed during repair.')

        # The old masks remain installed. Only a fresh reconciliation may
        # certify that notification coverage spans the new scanner.
        (RUN / 'agentswsl-watch.json').unlink(missing_ok=True)
        replace(receipt, signature, 0o600)
        check('--check-ready')
    except BaseException:
        receipt.unlink(missing_ok=True)
        replace(SCANNER, old_scan, 0o755)
        replace(WATCHER, old_watch, 0o700)

        if check('--signature') == previous:
            replace(receipt, previous, 0o600)
        raise

    return 0


def main(args):
    if os.geteuid() != OWNER or len(args) != 2:
        return UNSUPPORTED

    try:
        scripts = [base64.b64decode(value, validate=True) for value in args]

        if any(not script or b'\r' in script or b'\0' in script for script in scripts):
            return UNSUPPORTED

        compile(scripts[0], str(WATCHER), 'exec')
        subprocess.run(['/bin/bash', '-n'], input=scripts[1], check=True, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, timeout=5)

        for attempt in range(5):
            if attempt:
                time.sleep(0.1)

            with contextlib.ExitStack() as locks:
                try:
                    for name in LOCKS:
                        handle = locks.enter_context((RUN / f'agentswsl-{name}.lock').open('a'))
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    continue

                return upgrade(*scripts)

        return BUSY
    except (OSError, ValueError, SyntaxError, subprocess.SubprocessError):
        return UNSUPPORTED


if __name__ == '__main__':
    os.umask(0o077)
    sys.exit(main(sys.argv[1:]))
