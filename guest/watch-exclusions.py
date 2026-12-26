# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Apply Windows exclusion candidates and track notification coverage for this WSL boot."""

import contextlib
import ctypes
import errno
import fcntl
import hashlib
import json
import os
import re
import secrets
import select
import socket
import stat
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor, wait
from itertools import islice
from pathlib import Path


RUN = Path('/run')
WATCH = RUN / 'agentswsl-watch.json'
RECEIPT = RUN / 'agentswsl-mask-ready'
ROOTS = Path('/etc/agentswsl-hide-roots')
GLOBS = Path('/etc/agentswsl-hidden-globs')
MOUNTINFO = Path('/proc/self/mountinfo')
SCANNER = '/usr/local/sbin/agentswsl-hide-secrets'
STATE = Path('/var/lib/agentswsl')
LEASE = 150  # Allow two 70-second heartbeats, including scheduling jitter.
AUDIT = 6 * 3600  # Bound silent losses even when Windows reports no overflow.
CONNECT_TIMEOUT = 5
SCAN_TIMEOUT = 15 * 60
MAX_REQUEST = 256 * 1024
MAX_RESPONSE = 16 * 1024 * 1024
MAX_PROGRESS = 64 * 1024 * 1024  # One byte per entry in the existing staging pipe.
LIBC = ctypes.CDLL(None, use_errno=True)
FNM_CASEFOLD = 16  # GNU find -iname uses glibc fnmatch with this flag.
MASK_WORKERS = 4
MASK_BATCH = 64
AT_EMPTY_PATH = 0x1000
OPEN_TREE_CLONE = 1
MOVE_MOUNT_F_EMPTY_PATH = 0x04
MOVE_MOUNT_T_EMPTY_PATH = 0x40
MASK_FLAGS = os.ST_RDONLY | os.ST_NOSUID | os.ST_NODEV | os.ST_NOEXEC
DETACHED_MOUNTS = all(hasattr(LIBC, name) for name in ('open_tree', 'mount_setattr', 'move_mount'))


class MaskError(Exception):
    """A failed mask must not be retried through a less strict discovery path."""


@contextlib.contextmanager
def lock(name, mode=fcntl.LOCK_EX):
    with (RUN / name).open('a') as handle:
        fcntl.flock(handle, mode)
        yield


def current(now):
    try:
        state = json.loads(WATCH.read_bytes())

        if not 0 < state['expires'] - now <= LEASE:
            return {}

        if not all(re.fullmatch('[a-f0-9]{32}', state[key]) for key in ('session', 'epoch')):
            return {}

        if not isinstance(state['roots'], list) or not isinstance(state['signature'], str):
            return {}

        if 'checked' in state:
            if not isinstance(state['checked'], (float, int)) or not isinstance(state['active'], list):
                return {}

        return state
    except (OSError, ValueError, TypeError, KeyError):
        return {}


def save(state):
    with tempfile.NamedTemporaryFile(dir=RUN, delete=False) as out:
        out.write(json.dumps(state).encode())
    os.replace(out.name, WATCH)


def last_audit():
    """Keep the audit deadline independent of the current listener and policy."""
    try:
        return float((RUN / 'agentswsl-watch-covered').read_bytes())
    except FileNotFoundError:
        return None
    except ValueError:
        # Older helpers wrote an empty marker. Require one full audit.
        return float('-inf')


def audit_current(now, audited, margin=0):
    return audited is not None and 0 <= audited <= now and now - audited < AUDIT - margin


def checkpoint(action, signature, pending, epoch=None, fresh=False):
    """Only a successful pass covered from start to finish can suspend tree walks."""
    with lock('agentswsl-watch.lock'):
        now = time.clock_gettime(time.CLOCK_BOOTTIME)
        state = current(now)
        active = set(ROOTS.read_text().splitlines()) - set(pending)

        if state.get('signature') != signature or not active.issubset(state['roots']):
            return '-'

        audited = last_audit()
        if action == '--begin':
            checked = state.get('checked')
            if audit_current(now, audited):
                if checked is not None and 0 <= now - checked < AUDIT and state['active'] == sorted(active):
                    return 'current'
                if checked is None or 0 <= now - checked < AUDIT:
                    return 'replay:' + state['epoch']
            elif audited is None and checked is None:
                # First covered pass of this boot can resume a persistent NTFS index.
                return 'replay:' + state['epoch']
            return state['epoch']

        if epoch == state['epoch']:
            state.update(checked=now, active=sorted(active))
            # A catch-up pass must never postpone a scheduled full audit, even
            # when the deadline passed between starting and finishing the scan.
            if audited is None or fresh:
                (RUN / 'agentswsl-watch-covered').write_text(str(now))
            save(state)


def relative_parts(name):
    if not isinstance(name, str):
        raise ValueError('Invalid relative name.')
    parts = name.split('/')

    if '\\' in name or '\0' in name or any(part in ('', '.', '..') for part in parts):
        raise ValueError('Invalid relative name.')

    return parts


def validate(batch):
    roots = batch['roots']

    if (not re.fullmatch('[a-f0-9]{32}', batch['session']) or not isinstance(roots, list)
            or not set(roots).issubset(ROOTS.read_text().splitlines()) or len(batch['changes']) > 4096):
        raise ValueError('Invalid notification sources.')
    grouped = {}

    for root, name in batch['changes']:
        if root not in roots:
            raise ValueError('Invalid notification root.')
        grouped.setdefault(root, []).append(relative_parts(name))

    return grouped


@contextlib.contextmanager
def opened(parent, name, flags=os.O_PATH):
    # Never resolve an intermediate symlink from a Windows event as root.
    descriptor = os.open(name, flags | os.O_NOFOLLOW, dir_fd=parent)

    try:
        yield descriptor
    finally:
        os.close(descriptor)


def checked(result):
    if result < 0:
        number = ctypes.get_errno()
        raise OSError(number, os.strerror(number))
    return result


def attach_mask(source, target):
    """Apply all four restrictions before publishing a detached bind mount."""
    tree = checked(LIBC.open_tree(source, b'', AT_EMPTY_PATH | os.O_CLOEXEC | OPEN_TREE_CLONE))
    try:
        # Linux mount_attr v0. The first four MOUNT_ATTR bits match statvfs.
        attributes = (ctypes.c_uint64 * 4)(MASK_FLAGS, 0, 0, 0)
        checked(LIBC.mount_setattr(tree, b'', AT_EMPTY_PATH, attributes, ctypes.c_size_t(ctypes.sizeof(attributes))))
        checked(LIBC.move_mount(tree, b'', target, b'', MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH))
    finally:
        os.close(tree)


def bind_mask(source, target):
    """Return whether the newly attached cover still needs a remount."""
    if DETACHED_MOUNTS:
        try:
            attach_mask(source, target)
            return False
        except OSError as error:
            if error.errno != errno.ENOSYS:
                raise

    # Older kernels or libc versions still need the two-step bind and remount.
    subprocess.run(['mount', '--no-canonicalize', '--bind', f'/proc/self/fd/{source}', f'/proc/self/fd/{target}'],
                   pass_fds=(source, target), check=True)
    return True


def check_cover(descriptor, remount):
    if remount:
        subprocess.run(['mount', '--no-canonicalize', '-o', 'remount,bind,ro,nosuid,nodev,noexec',
                        f'/proc/self/fd/{descriptor}'], pass_fds=(descriptor,), check=True)
    if os.fstatvfs(descriptor).f_flag & MASK_FLAGS != MASK_FLAGS:
        raise ValueError('Missing exclusion mount restrictions.')


def mask(parent, name, descriptor, info):
    if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
        raise ValueError('Unsupported excluded entry.')
    cover = STATE / ('empty-dir' if stat.S_ISDIR(info.st_mode) else 'empty')
    with opened(None, cover) as source:
        empty = os.fstat(source)
        if (empty.st_uid != 0 or stat.S_IMODE(empty.st_mode) != 0
                or stat.S_IFMT(empty.st_mode) != stat.S_IFMT(info.st_mode)):
            raise ValueError('Invalid exclusion cover.')

        if os.path.samestat(info, empty):
            # Recover a legacy bind interrupted before the second mount call.
            if os.fstatvfs(descriptor).f_flag & MASK_FLAGS != MASK_FLAGS:
                check_cover(descriptor, remount=True)
            return

        if info.st_dev != os.fstat(parent).st_dev:
            raise ValueError('Unexpected mount at an excluded entry.')
        remount = bind_mask(source, descriptor)
        with opened(parent, name) as mounted:
            if not os.path.samestat(os.fstat(mounted), empty):
                raise ValueError('The excluded entry changed while being covered.')
            check_cover(mounted, remount)


def excluded(name, globs):
    encoded = os.fsencode(name)

    return any(LIBC.fnmatch(pattern, encoded, FNM_CASEFOLD) == 0 for pattern in globs)


def mask_siblings(directory, device, parents, leaves):
    """Resolve each parent once. A renamed or removed candidate may already be gone."""
    with contextlib.ExitStack() as stack:
        parent = directory
        for part in parents:
            try:
                parent = stack.enter_context(opened(parent, part, os.O_DIRECTORY | os.O_PATH))
            except (FileNotFoundError, NotADirectoryError):
                return
            if os.fstat(parent).st_dev != device:
                raise ValueError('Unexpected mount in an exclusion path.')

        for name in leaves:
            with contextlib.ExitStack() as leaf:
                try:
                    target = leaf.enter_context(opened(parent, name))
                except FileNotFoundError:
                    continue
                mask(parent, name, target, os.fstat(target))


def mask_batches(grouped):
    """Bound the time under the lock even when every match has the same parent."""
    batch = []
    remaining = MASK_BATCH
    for parents, leaves in grouped.items():
        names = iter(leaves)
        while chunk := list(islice(names, min(remaining, MASK_BATCH // MASK_WORKERS))):
            batch.append((parents, chunk))
            remaining -= len(chunk)
            if remaining == 0:
                yield batch
                batch = []
                remaining = MASK_BATCH
    if batch:
        yield batch


def apply_masks(directory, names, device, globs, workers):
    """Deduplicate siblings, prune excluded parents and bound concurrent DrvFS work."""
    grouped = {}
    for name in names:
        parts = relative_parts(name)
        for index, part in enumerate(parts):
            if excluded(part, globs):
                grouped.setdefault(tuple(parts[:index]), set()).add(part)
                break
        else:
            raise ValueError('Unexpected exclusion candidate.')

    if not grouped:
        return
    limit = min(workers or MASK_WORKERS, MASK_WORKERS, max(1, len(os.sched_getaffinity(0)) - 2))
    with contextlib.ExitStack() as stack:
        pool = None
        for batch in mask_batches(grouped):
            # Yield to other scans and notifications between batches. Drain even
            # a failed batch before releasing the process-wide exclusion lock.
            with lock('agentswsl-cover.lock'):
                if limit == 1 or len(batch) == 1:
                    for parents, leaves in batch:
                        mask_siblings(directory, device, parents, leaves)
                    continue

                if pool is None:
                    pool = stack.enter_context(ThreadPoolExecutor(max_workers=limit))
                running = []
                try:
                    for parents, leaves in batch:
                        running.append(pool.submit(mask_siblings, directory, device, parents, leaves))
                finally:
                    wait(running)
                for task in running:
                    task.result()


def mask_list(root, workers, stream):
    """Consume find's NUL-delimited paths without loading the entire result file."""
    if not 0 <= workers <= 16:
        raise ValueError('Invalid scanner budget.')
    prefix = os.fsencode(root) + b'/'
    globs = [item for item in GLOBS.read_bytes().split(b'\n') if item]
    with opened(None, root, os.O_DIRECTORY | os.O_PATH) as directory:
        device = os.fstat(directory).st_dev
        tail = b''
        while block := stream.read(65536):
            *paths, tail = (tail + block).split(b'\0')
            if len(tail) > 4096 or any(not path.startswith(prefix) for path in paths):
                raise ValueError('Invalid exclusion path list.')
            names = (os.fsdecode(path[len(prefix):]) for path in paths)
            apply_masks(directory, names, device, globs, workers)
        if tail:
            raise ValueError('Truncated exclusion path list.')


def inspect_entry(parent, parts, device, globs):
    name = parts[0]

    try:
        with opened(parent, name) as entry:
            info = os.fstat(entry)

            if info.st_dev != device:
                # An existing mask is on the Linux filesystem. Never descend into it.
                return

            if excluded(name, globs):
                # Serialize only the bind, not a potentially large moved-in tree.
                with lock('agentswsl-cover.lock'), opened(parent, name) as target:
                    latest = os.fstat(target)

                    if latest.st_dev == device:
                        mask(parent, name, target, latest)
            elif stat.S_ISDIR(info.st_mode):
                if len(parts) > 1:
                    inspect_entry(entry, parts[1:], device, globs)
                else:
                    # A directory can arrive with a populated tree in a single rename.
                    with opened(entry, '.', os.O_RDONLY | os.O_DIRECTORY) as directory, os.scandir(directory) as entries:
                        for child in entries:
                            inspect_entry(directory, [child.name], device, globs)
    except FileNotFoundError:
        # Temporary files can already be gone. A rename delivers its destination separately.
        try:
            os.stat(name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            return
        raise


def index_socket():
    # A guest user must never be able to impersonate the host or choose a scan root.
    directory = RUN / 'agentswsl-index'
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.lstat()

    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError('Untrusted index directory.')

    return directory / 'broker'


def read_line(descriptor, limit, timeout, cancelled=None):
    """Bound the whole message, even if a peer stalls mid-line."""
    deadline = time.monotonic() + timeout
    sources = [descriptor] if cancelled is None else [descriptor, cancelled]
    data = bytearray()

    while len(data) < limit:
        ready = select.select(sources, [], [], max(0, deadline - time.monotonic()))[0]
        if not ready or cancelled in ready:
            raise TimeoutError('The index request expired or was cancelled.')
        block = os.read(descriptor, min(65536, limit - len(data)))
        if not block:
            raise ConnectionError('Index connection closed.')
        data.extend(block)
        if b'\n' in block:
            if not data.endswith(b'\n') or data.count(b'\n') != 1:
                raise ValueError('Invalid index frame.')
            return data

    raise ValueError('Index frame too large.')


def broker():
    """Relay one private guest request at a time to the attached Windows process."""
    address = index_socket()
    incoming = sys.stdin.fileno()

    with lock('agentswsl-index/broker.lock', fcntl.LOCK_EX | fcntl.LOCK_NB), socket.socket(socket.AF_UNIX) as server:
        address.unlink(missing_ok=True)
        server.bind(str(address))
        try:
            server.listen()
            while True:
                if incoming in select.select([incoming, server], [], [])[0]:
                    # EOF or unsolicited data. Neither belongs to a pending request.
                    return

                connection, _ = server.accept()
                with connection:
                    connection.settimeout(CONNECT_TIMEOUT)
                    try:
                        request = read_line(connection.fileno(), MAX_REQUEST, CONNECT_TIMEOUT)
                    except (OSError, ValueError):
                        continue
                    sys.stdout.buffer.write(request)
                    sys.stdout.buffer.flush()
                    response = read_line(incoming, MAX_RESPONSE, SCAN_TIMEOUT, connection.fileno())
                    connection.sendall(response)
        finally:
            address.unlink(missing_ok=True)


def host_matches(request):
    address = index_socket()
    missed = address.with_name('absent')
    deadline = time.monotonic() + CONNECT_TIMEOUT
    encoded = json.dumps(request).encode('ascii') + b'\n'
    if len(encoded) > MAX_REQUEST:
        raise ValueError('Index request too large.')

    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(CONNECT_TIMEOUT)
        while True:
            try:
                connection.connect(str(address))
                break
            except (FileNotFoundError, ConnectionRefusedError):
                # Wait once for a late tray at boot, not once per staged mount.
                if missed.exists() and 0 <= time.time() - missed.stat().st_mtime < LEASE:
                    raise
                if time.monotonic() >= deadline:
                    missed.touch()
                    raise
                time.sleep(0.1)

        missed.unlink(missing_ok=True)
        connection.sendall(encoded)
        reply = json.loads(read_line(connection.fileno(), MAX_RESPONSE, SCAN_TIMEOUT))
        if (not isinstance(reply, dict) or reply.get('id') != request['id']
                or 'fallback' in reply or not isinstance(reply.get('matches'), list)
                or not isinstance(reply.get('probes', []), list)):
            raise ValueError('Host discovery unavailable.')
        return reply['matches'], reply.get('entries'), reply.get('probes', [])


def report_entries(count):
    """Keep staging's numeric progress compatible with the guest find scanner."""
    if type(count) is not int or not 0 < count <= MAX_PROGRESS:
        return

    # Never allocate a whole tree's worth of dots. A writable pipe guarantees
    # room for PIPE_BUF bytes. A slow or gone consumer must not trigger a retry.
    block = b'.' * select.PIPE_BUF
    deadline = time.monotonic() + 5
    try:
        output = sys.stdout.fileno()
        while count:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([], [output], [], remaining)[1]:
                return
            count -= os.write(output, block[:count])
    except (OSError, ValueError):
        return


def windows_mount(root):
    """Read the actual mounted source, including escaped spaces and backslashes."""
    def unescape(value):
        return re.sub(r'\\([0-7]{3})', lambda match: chr(int(match[1], 8)), value)

    found = None
    for line in MOUNTINFO.read_text().splitlines():
        mount, filesystem = line.split(' - ', 1)
        fields = mount.split()
        if unescape(fields[4]) != root:
            continue
        kind, source, options = filesystem.split(' ', 2)
        if (found or fields[3] != '/' or not (kind == 'drvfs' or (kind == '9p' and 'aname=drvfs' in options))):
            raise ValueError('Expected a unique Windows folder mount.')
        found = (fields[0], fields[2], unescape(source))

    if not found:
        raise ValueError('Missing Windows folder mount.')
    return found


def verify_links(directory, probes, device, globs):
    """Only skip unexcluded links that Linux find would visit without following."""
    grouped = {}
    for name in probes:
        parts = relative_parts(name)
        if ':' in name or '\r' in name or '\n' in name or any(excluded(part, globs) for part in parts):
            return False
        grouped.setdefault(tuple(parts[:-1]), []).append(parts[-1])

    # Pin each parent once for sibling links. Never pass a multi-component
    # path to lstat: it would still follow links in intermediate components.
    for parents, leaves in grouped.items():
        with contextlib.ExitStack() as stack:
            parent = directory
            for name in parents:
                parent = stack.enter_context(opened(parent, name, os.O_DIRECTORY | os.O_PATH))
                if os.fstat(parent).st_dev != device:
                    return False
            for name in leaves:
                info = os.lstat(name, dir_fd=parent)
                if info.st_dev != device or not stat.S_ISLNK(info.st_mode):
                    return False
    return True


def index_mount(root, force, workers=0, progress=False):
    """Accept only Linux-pattern matches beneath the same pinned DrvFS mount."""
    if not 0 <= workers <= 16:
        raise ValueError('Invalid scanner budget.')
    patterns = [item for item in GLOBS.read_text().split('\n') if item]
    globs = [item.encode() for item in patterns]
    leaf = Path(root).name
    if not globs or excluded(leaf, globs):
        # The shell scanner also supports an exclusion covering the root itself.
        return False

    with opened(None, root, os.O_DIRECTORY | os.O_PATH) as directory:
        device = os.fstat(directory).st_dev
        mount = windows_mount(root)
        if mount[1] != f'{os.major(device)}:{os.minor(device)}':
            return False
        request = dict(id=secrets.token_hex(16), leaf=leaf, source=mount[2], globs=patterns,
                       force=force, workers=workers, probes=True)
        matches, entries, probes = host_matches(request)

        for name in matches:
            parts = relative_parts(name)
            if ':' in name or not excluded(parts[-1], globs):
                return False
        if not verify_links(directory, probes, device, globs) or windows_mount(root) != mount:
            return False

        try:
            apply_masks(directory, matches, device, globs, workers)
        except Exception as error:
            raise MaskError from error

    # A rejected result falls back to find, which supplies its own count.
    if progress:
        report_entries(entries)
    return True


def apply_changes(grouped, signature):
    globs = [item for item in GLOBS.read_bytes().split(b'\n') if item]

    for root, targets in grouped.items():
        key = hashlib.sha256(root.encode()).hexdigest()

        with lock(f'agentswsl-scan-{key}.lock', fcntl.LOCK_SH):
            if (RECEIPT.read_text().strip() != signature or root not in ROOTS.read_text().splitlines()
                    or not os.path.ismount(root)):
                raise ValueError('A changed folder is no longer verified.')

            with opened(None, root, os.O_DIRECTORY | os.O_PATH) as directory:
                device = os.fstat(directory).st_dev

                for parts in targets:
                    inspect_entry(directory, parts, device, globs)


def receive(batch):
    grouped = validate(batch)
    signature = subprocess.check_output([SCANNER, '--signature'], text=True).strip()

    with lock('agentswsl-watch.lock'):
        now = time.clock_gettime(time.CLOCK_BOOTTIME)
        state = current(now)

        if (state.get('session') != batch['session'] or state['signature'] != signature
                or state['roots'] != batch['roots']):
            state = dict(session=batch['session'], roots=batch['roots'], signature=signature, epoch=secrets.token_hex(16))

        # Invalidate first. A failed or killed worker must never acknowledge a lost batch.
        if grouped:
            WATCH.unlink(missing_ok=True)
            apply_changes(grouped, signature)

        state['expires'] = now + LEASE
        save(state)

    # Give the tray a heartbeat of notice to prepare for the next reconciliation.
    # This hint must never waive the scanner's independent coverage check.
    if ('checked' not in state or not 0 <= now - state['checked'] < AUDIT - 90
            or not audit_current(now, last_audit(), margin=90)):
        return True

    try:
        if (RUN / 'agentswsl-pending-folders').stat().st_size:
            return True
    except FileNotFoundError:
        pass
    return state['active'] != sorted(state['roots'])


if __name__ == '__main__':
    os.umask(0o077)

    try:
        if len(sys.argv) == 1:
            if receive(json.load(sys.stdin)):
                print('index')
        elif sys.argv[1] == '--begin':
            print(checkpoint('--begin', sys.argv[2], sys.stdin.read().splitlines()))
        elif sys.argv[1] == '--finish':
            checkpoint('--finish', sys.argv[2], sys.stdin.read().splitlines(), sys.argv[3],
                       fresh=sys.argv[4:] == ['--index-fresh'])
        elif sys.argv[1:] == ['--broker'] and os.geteuid() == 0:
            broker()
        elif len(sys.argv) == 4 and sys.argv[1] == '--mask-list' and os.geteuid() == 0:
            mask_list(sys.argv[2], int(sys.argv[3]), sys.stdin.buffer)
        elif (len(sys.argv) == 4 and sys.argv[1] in ('--index', '--index-fresh', '--index-progress')
              and os.geteuid() == 0):
            if not index_mount(sys.argv[2], sys.argv[1] == '--index-fresh', int(sys.argv[3]),
                               sys.argv[1] == '--index-progress'):
                sys.exit(1)
        else:
            sys.exit(2)
    except MaskError:
        sys.exit(78)
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError, RecursionError):
        sys.exit('Could not confirm filename notification coverage.')
