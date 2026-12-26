# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Apply verified folder changes to a running WSL distro."""

import base64
import contextlib
import ctypes
import hashlib
import json
import os
import queue
import re
import runpy
import secrets
import select
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path


STATE = Path('/var/lib/agentswsl/mount-transaction')
PLAN = STATE / 'live-add.json'
# Keep the original marker name so interrupted removals also recover after an update.
LIVE_CHANGE = STATE / 'live-remove-boot'
FSTAB = Path('/etc/fstab')
ROOTS = Path('/etc/agentswsl-hide-roots')
GLOBS = Path('/etc/agentswsl-hidden-globs')
SCANNER = Path('/usr/local/sbin/agentswsl-hide-secrets')
VERIFIER = Path('/usr/local/sbin/agentswsl-check-folders')
RECEIPT = Path('/run/agentswsl-mask-ready')
PENDING = Path('/run/agentswsl-pending-folders')
RETRY_STAGE = Path('/run/agentswsl-folders-stage')
RETRY_TIMER = 'agentswsl-folders-retry.timer'
BOOT_PROGRESS = Path('/run/agentswsl-boot-progress')
BOOT_CONTROL = Path('/run/agentswsl-boot-control')
DEFERRED = Path('/run/agentswsl-boot-deferred')
MOUNT_TIMEOUT = 4  # Bound a Windows drive lookup without serializing other drives.
BOOT_TOKEN = Path('/run/agentswsl-add-boot')
VERIFIER_LOCK = threading.Lock()
PROGRESS_LOCK = threading.Lock()
# This earlier scanner holds the publication lock for the entire scan. Its
# signature and masks use the same format as the scoped scanner.
PREVIOUS_SCANNER = '19beb1678ba07ffbaa1c69bb6b1474d274ff7b1a9fc25982a9a106cb0899b26a'
ADD_ONLY_SCANNER = '20fa4b975aa8a17710cd4a45673edcf5c1a997db3b226ad95e2c3c88c872cd2c'
# The 1.0.1 scanner already uses the same scoped locks, without progress output.
SCOPED_SCANNER = '83863d154d44835308f37bc16b5217cc3720ee2f5813710ea41a04bb9b269ad8'
# The previous progress scanner uses the same receipts and per-root locks.
PROGRESS_SCANNER = 'f5f98c40b8ea004d74c7be826003e3f6ce82248e6275254043b3d1791095e918'
PARTITION_SCANNER = '89487360e01a05326b95aedca5ae1b1eba2a220babea8dc96ecc20966ea5823e'
TIMER_SCANNER = '70ab68e920da08d9b497b4442aed62191ad472c8b85f92071d4dd1fea24d5633'
WATCH_SCANNER = '1b2e26754b745ce7491ebd5c4d6fe50e233c0ca262b7cc423d046e5e4569dbcb'
INDEX_SCANNER = 'f47f09568a50459704b5a261ce202f7c87554ec4d0618a557b17cc9b3827ab79'
BATCH_SCANNER = '44cf6d1c7dd0db82b619eb598e461fa2fc2017d1565a00af8b354fee3ba3b176'


class RestartRequired(Exception):
    pass


class HelperUpdateRequired(Exception):
    pass


class LiveChangeNeedsRestart(Exception):
    pass


class NewerRequestWaiting(Exception):
    pass


def yield_if_requested():
    if (STATE / 'yield-add').exists():
        raise NewerRequestWaiting()


def scan_reader_limit():
    """Reserve two logical CPUs from the set available to this WSL process."""
    available = len(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else os.cpu_count()
    return max(1, min(16, (available or 1) - 2))


def scan_unpublished(scanner, target, cancelled, index, readers, *, boot=None):
    # Only the private scanner and its children may be interrupted. The caller
    # still owns the staging mounts and the publication lock during cleanup.
    env = dict(os.environ, AGENTSWSL_SCAN_PROGRESS='1')
    env['AGENTSWSL_BOOT_READERS' if boot else 'AGENTSWSL_SCAN_READERS'] = str(readers)
    with subprocess.Popen([scanner, '--stage', target], start_new_session=True,
                          stdout=subprocess.PIPE, env=env) as process:
        count = reported = 0
        deadline = time.monotonic() + 1
        try:
            while True:
                if cancelled.is_set():
                    return
                if boot:
                    boot.poll()
                else:
                    yield_if_requested()
                if not select.select([process.stdout], [], [], 0.25)[0]:
                    continue
                block = os.read(process.stdout.fileno(), 65536)
                if not block:
                    break
                count += len(block)
                if time.monotonic() >= deadline:
                    if boot:
                        boot.report(index, count)
                    else:
                        report_folder(index, 'Scanning', count)
                    reported = count
                    deadline = time.monotonic() + 1
            status = process.wait()
            if status:
                raise subprocess.CalledProcessError(status, process.args)
            if boot:
                boot.report(index, count)
            elif count > reported:
                report_folder(index, 'Scanning', count)
        finally:
            if process.poll() is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(process.pid, signal.SIGKILL)
                    process.wait()


def unescape(value):
    return re.sub(r'\\([0-7]{3})', lambda m: chr(int(m[1], 8)), value)


def mounts():
    return {unescape(line.split()[4]) for line in mountinfo()}


def mountinfo():
    return Path('/proc/self/mountinfo').read_text().splitlines()


def verify_staged_mount(source, target, options):
    def escape(value):
        return value.replace('\\', r'\134').replace(' ', r'\040')

    table = f'{escape(source)} {target} drvfs {options} 0 0'
    records = [line for line in mountinfo() if unescape(line.split()[4]) == str(target)]
    # The staging directory is deliberately inaccessible to agent. Check the
    # kernel records here and test actual agent access on the published path.
    # run_path temporarily changes sys.argv and sys.modules across all threads.
    with VERIFIER_LOCK:
        verify = runpy.run_path(str(VERIFIER))['verify']
    verify(table, '\n'.join(records), lambda _, mode: mode != os.W_OK or options.startswith('rw,'))
    return records[0].split()[2]  # kernel device number is preserved across recursive bind


def folder_table(text, roots):
    rows = {}

    for line in text.splitlines():
        if not line or line.startswith('#'):
            continue
        fields = line.split()

        if len(fields) != 6 or fields[2] != 'drvfs' or fields[4:] != ['0', '0']:
            raise ValueError('Unexpected filesystem entry in the folder policy.')
        source, target = map(unescape, fields[:2])

        if target in rows:
            raise ValueError('Duplicate folder mount.')
        rows[target] = source, fields[3]

    if list(rows) != roots.splitlines():
        raise ValueError('The declared folder list differs from the mount table.')
    return rows


def additions(old_table, new_table, old_roots, new_roots):
    prior = folder_table(old_table, old_roots)
    desired = folder_table(new_table, new_roots)

    if not prior or any(desired.get(path) != row for path, row in prior.items()):
        raise ValueError('An existing share changed; this is not an add-only update.')
    result = {path: row for path, row in desired.items() if path not in prior}

    if not result:
        raise ValueError('No new folder mounts were requested.')

    for path, (source, options) in result.items():
        validate_project(path, source, options, desired)
    return result


def validate_project(path, source, options, folders):
    if (not re.fullmatch(r'/work/(?:[A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+', path)
            or any(part in ('.', '..') for part in path.split('/'))
            or not re.fullmatch(r'[A-Za-z]:\\[^\x00-\x1f]*', source)
            or not re.fullmatch(r'(?:ro|rw),nosuid,nodev,noatime,metadata,uid=[0-9]+,gid=[0-9]+,umask=022,fmask=011,case=off(?:,noauto)?', options)):
        raise ValueError('Unexpected project mount path or options.')

    if any(other.startswith(path + '/') or path.startswith(other + '/') for other in folders if other != path):
        raise ValueError('The project mount overlaps another mount.')


def access_changes(old_table, new_table, old_roots, new_roots):
    prior = folder_table(old_table, old_roots)
    desired = folder_table(new_table, new_roots)

    if not prior or old_roots != new_roots:
        raise ValueError('An access change must keep the same folder mappings.')
    changed = {}

    for path, (source, options) in desired.items():
        old_source, old_options = prior[path]
        if (source, options) == (old_source, old_options):
            continue
        if path == next(iter(prior)) or source != old_source or options[2:] != old_options[2:]:
            raise ValueError('Only the access mode of a project folder can change live.')
        validate_project(path, source, options, desired)
        validate_project(path, old_source, old_options, prior)
        changed[path] = source, options
    if not changed:
        raise ValueError('No folder access change was requested.')
    return changed


def atomic_write(path, data, mode):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        temporary = Path(out.name)

        try:
            out.write(data)
            out.flush()
            os.fchmod(out.fileno(), mode)
            os.fsync(out.fileno())
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise

    try:
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def prepare_target(path, mounted=None):
    # No component may be replaceable by the agent between validation and mount.
    if not path.is_absolute() or path == Path('/') or '..' in path.parts:
        raise ValueError('Invalid Linux mount path.')
    if mounted is None:
        mounted = mounts()
    parents = {str(parent) for parent in path.parents if parent != Path('/')}
    if parents.intersection(mounted) or str(path) in mounted or any(name.startswith(str(path) + '/') for name in mounted):
        raise ValueError('The Linux mount path overlaps another mount.')

    for component in (*reversed(path.parents), path):
        if not component.exists():
            mode = 0o755 if component != path else 0o000
            component.mkdir(mode=mode)
            component.chmod(mode)
        info = component.lstat()

        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError('The Linux mount path must have root-owned, protected directories.')

    if any(path.iterdir()):
        raise ValueError('The new Linux mount path is already in use.')
    if stat.S_IMODE(info.st_mode):
        path.chmod(0)


def reserve_unmounted(policy):
    mounted = mounts()
    for name in policy:
        if name not in mounted:
            prepare_target(Path(name), mounted)


def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL)


def pending_folders():
    command = ['/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/python3', '-IB', VERIFIER, '--pending']
    try:
        return subprocess.check_output(command, text=True).splitlines()
    except subprocess.CalledProcessError:
        # A bad public mount is different from a rejected private candidate.
        # The previous receipt cannot attest to the public view any longer.
        if RECEIPT.exists() and RECEIPT.stat().st_size:
            RECEIPT.unlink()
        raise


def write_pending(pending):
    # This file reports the effective mounts. It never grants permission to skip
    # verification. Readiness relies on the kernel table and protected placeholders.
    atomic_write(PENDING, ''.join(name + '\n' for name in pending).encode(), 0o644)


def record_pending(pending):
    write_pending(pending)
    run('/usr/bin/systemctl', '--no-block', 'start' if pending else 'stop', RETRY_TIMER)


def verify_current():
    if ',noauto 0 0' in FSTAB.read_text():
        record_pending(pending_folders())
    else:
        run('/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/python3', '-I', '-B', VERIFIER)


def try_mount(source, target, options):
    # noauto controls WSL/systemd boot ordering; it is not a DrvFS option.
    flags = options.removesuffix(',noauto')
    command = ['/usr/bin/mount', '-t', 'drvfs', '-o', flags, '--', source, target]
    with subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          start_new_session=True) as process:
        try:
            return process.wait(timeout=MOUNT_TIMEOUT) == 0
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            return False


def check_private_access(target, options):
    # runuser inherits the private mount as cwd; agents elsewhere cannot
    # traverse its root-only staging parent while exclusions are applied.
    program = ("import os,sys; sys.exit(not(os.access('.',os.R_OK|os.X_OK) "
               "and os.access('.',os.W_OK)==(sys.argv[1]=='rw')))")
    subprocess.run(['/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/python3', '-IB', '-c',
                    program, options.split(',')[0]], cwd=target, check=True)


def prepare_returning_mount(stage, index, name, source, options):
    prepare_target(Path(name))
    parent = stage / str(index)
    parent.mkdir(mode=0o700)
    target = parent / Path(name).name
    target.mkdir(mode=0o000)
    if not try_mount(source, target, options):
        return None
    run('/usr/bin/mount', '--make-private', target)
    verify_staged_mount(source, target, options)
    return target


class BackgroundCancelled(Exception):
    """Only private mounts may be abandoned. Published mounts stay available."""


class BootScan:
    """Expose verified shares during one clean boot. Never trust a previous boot's file list."""

    def __init__(self, pending, signature):
        self.pending = list(pending)
        self.signature = signature
        self.control = None
        self.background = None
        self.preferred = set()

    def __enter__(self):
        import pwd

        # This socket only accepts scheduling hints. No path, permission, count or
        # verification result provided by a client can authorize a mount.
        BOOT_CONTROL.unlink(missing_ok=True)
        self.control = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)

        try:
            self.control.bind(str(BOOT_CONTROL))
            self.control.setblocking(False)
            os.chown(BOOT_CONTROL, -1, pwd.getpwnam('agent').pw_gid)
            os.chmod(BOOT_CONTROL, 0o620)
            self.report('', 0)
        except BaseException:
            self.close()
            raise

        return self

    def close(self):
        self.control.close()
        BOOT_CONTROL.unlink(missing_ok=True)
        BOOT_PROGRESS.unlink(missing_ok=True)

    def __exit__(self, kind, value, traceback):
        self.close()

        if kind is not None and kind is not BackgroundCancelled:
            RECEIPT.unlink(missing_ok=True)

    def poll(self):
        # Bound each drain so continuous input cannot starve the scanner.
        for _ in range(16):
            try:
                hint = self.control.recv(4096)
            except BlockingIOError:
                break

            if hint == b'active':
                self.background = False
            elif hint == b'background' and self.background is None:
                self.background = True
            elif hint == b'cancel' and self.background:
                raise BackgroundCancelled()
            elif hint.startswith(b'prefer '):
                self.preferred = set(hint[7:].decode('ascii', 'ignore').splitlines()).intersection(self.pending)

    def report(self, name, count):
        # Only approved Linux roots and aggregate counts cross the monitor pipe.
        status = dict(mount=name, items=count, waiting=self.pending)
        atomic_write(BOOT_PROGRESS, json.dumps(status).encode(), 0o644)

    def scan(self, name, target):
        self.poll()
        self.report(name, 0)
        budget = scan_reader_limit()
        # A missing hint is common in the first seconds of sign-in. Start gently.
        readers = budget if self.background is False else max(1, budget - 2)
        scan_unpublished(SCANNER, target, threading.Event(), name, readers, boot=self)

    def publish(self, name, source, options, device):
        if verify_staged_mount(source, Path(name), options) != device:
            raise ValueError('The published share differs from the verified private mount.')
        check_private_access(Path(name), options)
        self.pending.remove(name)
        # A legacy launcher can read the receipt at any time. Publish the
        # conservative pending list first, under the same lock as the mount.
        write_pending(self.pending)

        if not RECEIPT.exists():
            atomic_write(RECEIPT, self.signature, 0o600)
        self.report('', 0)


def resume_requested():
    """A fresh monitor holds a shared lock while waiting for the next retry."""
    import fcntl

    with DEFERRED.open('rb') as marker:
        try:
            fcntl.flock(marker, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True

    return False


def reconcile(retry, *, scanner_locked=False, signature=None):
    with contextlib.nullcontext() if scanner_locked else publication_lock():
        # A Windows transaction owns the desired policy until commit. During
        # provisioning, its first boot must prepare mounts before effective().
        if retry and (STATE.exists() or not RECEIPT.is_file()):
            return []
        resuming = retry and DEFERRED.exists()

        if resuming:
            if not resume_requested():
                return []
            # A scheduling hint never substitutes for the current boot's verified policy.
            run(SCANNER, '--check-ready')
            signature = RECEIPT.read_bytes()
        elif not retry:
            DEFERRED.unlink(missing_ok=True)
        if STATE.is_dir():
            began = STATE / 'began-boot'
            if began.exists() and began.read_text() == boot_id():
                return []
            # A host process could have died halfway through publishing policy
            # files, before restarting the guest. Only use a complete snapshot.
            files = (FSTAB, ROOTS, GLOBS, SCANNER, VERIFIER)
            if not all((STATE / str(file).lstrip('/')).is_file()
                       and file.read_bytes() == (STATE / str(file).lstrip('/')).read_bytes() for file in files):
                prepared = STATE / 'configured-policy'
                if not prepared.is_file() or prepared.read_bytes() != subprocess.check_output([SCANNER, '--signature']):
                    raise ValueError('The folder transaction has not finished configuring the guest.')
        if RETRY_STAGE.exists():
            # A killed service can leave a private DrvFS mount. Reclaim only
            # this helper's recorded staging tree before checking mountinfo.
            interrupted = RETRY_STAGE.read_text()
            if not re.fullmatch(r'/run/agentswsl-add\.[a-zA-Z0-9_-]+', interrupted):
                raise ValueError('Invalid staging path for deferred folders.')
            clear_stage(Path(interrupted))
            RETRY_STAGE.unlink()
        policy = folder_table(FSTAB.read_text(), ROOTS.read_text())
        if not any(options.endswith(',noauto') for _, options in policy.values()):
            return []
        if STATE.is_dir():
            # The previous mounts concealed their Linux directories during
            # configure. On this first boot they must deny access before the
            # unprivileged verifier can distinguish an offline share.
            reserve_unmounted(policy)
        pending = pending_folders()
        if PENDING.exists():
            # Timed-out paths move behind untried siblings on the same drive.
            previous = PENDING.read_text().splitlines()
            pending = list(dict.fromkeys([name for name in previous if name in pending] + pending))
        if not pending:
            DEFERRED.unlink(missing_ok=True)
            record_pending([])
            return []
        # A partial receipt is safe only when the unprivileged verifier has
        # confirmed *every* share is still an inaccessible reserved directory.
        # Existing mounts, upgrades and recovery take the full verification path.
        early = (signature and scanner_locked and not retry and not STATE.exists()
                 and not RECEIPT.exists() and set(pending) == set(policy)
                 and all(options.endswith(',noauto') for _, options in policy.values())
                 and GLOBS.stat().st_size)
        session = BootScan(pending, signature) if early or resuming else contextlib.nullcontext()
        # Try different drives concurrently. A slow removable drive cannot
        # consume the mount timeout separately for each share on that drive.
        drives = {}
        for index, name in enumerate(pending):
            source, options = policy[name]
            drives.setdefault(source[:2].upper(), []).append((index, name, source, options))

        stage = Path(tempfile.mkdtemp(prefix='agentswsl-add.', dir='/run'))
        atomic_write(RETRY_STAGE, str(stage).encode(), 0o600)
        timed_out = set()
        published = []
        try:
            def mount_drive(entries):
                staged = []
                attempted = []
                deadline = time.monotonic() + MOUNT_TIMEOUT
                for index, name, source, options in entries:
                    attempted.append(name)
                    try:
                        target = prepare_returning_mount(stage, index, name, source, options)
                    except (OSError, ValueError, subprocess.SubprocessError) as error:
                        print(f'Could not verify the private mount for {name}: {error}', file=sys.stderr)
                        continue
                    if target is not None:
                        staged.append((name, target, options))
                    elif time.monotonic() >= deadline:
                        return staged, attempted
                return staged, []

            with session as boot:
                if resuming:
                    DEFERRED.unlink(missing_ok=True)

                # Drive letters bound concurrency to at most 26 mount helpers.
                with ThreadPoolExecutor(max_workers=len(drives)) as workers:
                    groups = list(workers.map(mount_drive, drives.values()))
                waiting = {}

                for staged, slow in groups:
                    timed_out.update(slow)
                    waiting.update({name: (target, options) for name, target, options in staged})

                while waiting:
                    if boot:
                        boot.poll()
                    name = next((key for key in waiting if boot and key in boot.preferred), next(iter(waiting)))
                    target, options = waiting.pop(name)
                    source = policy[name][0]

                    try:
                        if boot:
                            boot.scan(name, target)
                            device = verify_staged_mount(source, target, options)
                        elif GLOBS.stat().st_size:
                            run(SCANNER, '--stage', target)
                        check_private_access(target, options)
                    except (OSError, ValueError, subprocess.SubprocessError) as error:
                        print(f'Could not verify folder access for {name}: {error}', file=sys.stderr)
                        continue
                    run('/usr/bin/mount', '--rbind', target, name)

                    if boot:
                        boot.publish(name, source, options, device)
                    published.append(name)
        except BackgroundCancelled:
            # Keep the regular retry timer from immediately undoing the user's
            # cancellation. A fresh monitor or a new boot releases the pause.
            atomic_write(DEFERRED, b'', 0o644)
        finally:
            clear_stage(stage)
            RETRY_STAGE.unlink()
        remaining = pending_folders()
        kept = list(dict.fromkeys([name for name in pending if name in remaining] + remaining))
        record_pending([name for name in kept if name not in timed_out] + [name for name in kept if name in timed_out])
        return published


def clear_stage(stage):
    # Never recursively delete a staging directory; it may still be a Windows mount.
    if not stage.exists():
        return

    for group in stage.iterdir():
        if not group.name.isdigit() or group.is_symlink() or not group.is_dir():
            raise ValueError('Unexpected directory in staging journal.')

        for target in group.iterdir():
            if str(target) in mounts():
                run('/usr/bin/umount', '--recursive', '--', target)
            target.rmdir()
        group.rmdir()
    stage.rmdir()


@contextlib.contextmanager
def publication_lock(path='/run/agentswsl-mask.lock', *, wait=True):
    import fcntl

    with open(path, 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        yield


def boot_id():
    # A distro restart can reuse the utility VM's Linux kernel boot ID. The
    # per-distro /run tmpfs lasts only for this distro lifecycle.
    if not BOOT_TOKEN.exists():
        atomic_write(BOOT_TOKEN, secrets.token_hex(16).encode(), 0o600)
    return BOOT_TOKEN.read_text()


def block_launches_until_restart():
    # Legacy launchers test only the size of the receipt. Pin an empty file
    # here so even an in-flight older scanner cannot replace it by rename.
    # The kernel removes this bind mount when the distro terminates.
    closed = STATE / 'closed-receipt'
    if not closed.exists():
        atomic_write(closed, b'', 0o600)
    if str(RECEIPT) in mounts():
        if not RECEIPT.samefile(closed):
            raise ValueError('The launch receipt has an unexpected mount.')
        return
    atomic_write(RECEIPT, b'', 0o600)
    run('/usr/bin/mount', '--bind', closed, RECEIPT)
    run('/usr/bin/mount', '-o', 'remount,bind,ro,nosuid,nodev,noexec', '--', RECEIPT)


def decode_policy(encoded):
    import pwd

    old_table, new_table, old_roots, new_roots, globs, scanner, verifier = [
        base64.b64decode(value, validate=True) for value in encoded
    ]
    account = pwd.getpwnam('agent')

    def resolve_ids(value):
        return value.replace(b'@UID@', str(account.pw_uid).encode()).replace(b'@GID@', str(account.pw_gid).encode())

    return resolve_ids(old_table), resolve_ids(new_table), old_roots, new_roots, globs, scanner, verifier


def verify_policy_files(old_table, old_roots, globs):
    if (FSTAB.read_bytes() != old_table
            or ROOTS.read_bytes().rstrip(b'\n') != old_roots or GLOBS.read_bytes().rstrip(b'\n') != globs):
        raise ValueError('The verified folder settings changed. Verify the current folder settings first.')


def verify_previous(old_table, old_roots, globs, scanner, verifier, *, changing=False):
    verify_policy_files(old_table, old_roots, globs)
    # A cold boot requires a full check. Use the requested policy for that boot.
    try:
        subprocess.run(['/bin/bash', '-s', '--', '--check-ready'], input=scanner, check=True)
        subprocess.run(['/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/python3', '-I', '-B', '-'],
                       input=verifier, check=True)
    except subprocess.CalledProcessError:
        if changing:
            raise LiveChangeNeedsRestart('The previous mounts are unavailable or have no current boot receipt.') from None
        raise
    installed = SCANNER.read_bytes()
    compatible = (PREVIOUS_SCANNER, ADD_ONLY_SCANNER, SCOPED_SCANNER, PROGRESS_SCANNER, PARTITION_SCANNER,
                  TIMER_SCANNER, WATCH_SCANNER, INDEX_SCANNER, BATCH_SCANNER)
    if ((installed != scanner and hashlib.sha256(installed).hexdigest() not in compatible)
            or VERIFIER.read_bytes() != verifier):
        raise HelperUpdateRequired()
    return installed


def report_folder(index, phase, count=None):
    # Share only the position in the add-only batch, never a Windows or guest path.
    with PROGRESS_LOCK, contextlib.suppress(BrokenPipeError):
        suffix = '' if count is None else f' {count}'
        print(f'folder {index} {phase}{suffix}', flush=True)


def stage_additions(stage, extra, scanner, globs):
    cancelled = threading.Event()
    # Each folder has its own scanner process. Share one reader budget across
    # the batch, including when a later folder finishes before the first.
    budget = scan_reader_limit() if globs else 2
    concurrent = min(2, budget, len(extra))
    per_folder, remainder = divmod(budget, concurrent)
    allocations = queue.SimpleQueue()

    for slot in range(concurrent):
        allocations.put(per_folder + (slot < remainder))

    def prepare(index, name, source, options):
        if cancelled.is_set():
            return None
        yield_if_requested()
        report_folder(index, 'Mounting')
        # Preserve the leaf name so exclusions also match the root itself.
        private = stage / str(index)
        private.mkdir(mode=0o700)
        target = private / Path(name).name
        target.mkdir(mode=0o000)
        if options.endswith(',noauto'):
            if not try_mount(source, target, options):
                report_folder(index, 'Offline')
                return None
        else:
            run('/usr/bin/mount', '-t', 'drvfs', '-o', options, '--', source, target)
        run('/usr/bin/mount', '--make-private', target)
        device = verify_staged_mount(source, target, options)
        if globs:
            if cancelled.is_set():
                return None
            yield_if_requested()
            report_folder(index, 'Scanning')
            readers = allocations.get_nowait()

            try:
                scan_unpublished(scanner, target, cancelled, index, readers)
            finally:
                allocations.put(readers)

            if cancelled.is_set():
                return None
        report_folder(index, 'Verifying')
        if options.endswith(',noauto'):
            check_private_access(target, options)
        report_folder(index, 'Staged')
        return index, name, target, [source, options, device]

    staged = []
    # Join every worker before the caller can publish or unmount anything.
    with ThreadPoolExecutor(max_workers=concurrent) as workers:
        jobs = [workers.submit(prepare, index, name, *entry) for index, (name, entry) in enumerate(extra.items())]
        try:
            for job in as_completed(jobs):
                result = job.result()
                if result is not None:
                    staged.append(result)
        except BaseException:
            cancelled.set()
            for job in jobs:
                job.cancel()
            raise
    return sorted(staged)


def live_add(encoded):
    old_table, new_table, old_roots, new_roots, globs, scanner, verifier = decode_policy(encoded)
    extra = additions(old_table.decode(), new_table.decode(), old_roots.decode(), new_roots.decode())

    with publication_lock():
        installed = verify_previous(old_table, old_roots, globs, scanner, verifier)

        for path in extra:
            prepare_target(Path(path))
        stage = Path(tempfile.mkdtemp(prefix='agentswsl-add.', dir='/run'))
        plan = {'boot': boot_id(), 'stage': str(stage), 'publishing': False, 'mounts': {}}
        atomic_write(PLAN, json.dumps(plan).encode(), 0o600)
        candidate = STATE / 'stage-scanner'
        atomic_write(candidate, scanner, 0o700)

        try:
            staged = stage_additions(stage, extra, candidate, globs)
            run(SCANNER, '--check-ready')
            yield_if_requested()
            # A crash after this point can leave an agent holding an open file.
            # Recovery requires a fresh boot before attesting the previous policy.
            plan['publishing'] = True
            plan['mounts'] = {name: details for _, name, _, details in staged}
            atomic_write(PLAN, json.dumps(plan).encode(), 0o600)
            RECEIPT.unlink()
            for index, name, target, _ in staged:
                report_folder(index, 'Publishing')
                run('/usr/bin/mount', '--rbind', target, name)
            atomic_write(FSTAB, new_table, 0o644)
            atomic_write(ROOTS, new_roots + b'\n', 0o644)
            if installed != scanner:
                atomic_write(SCANNER, scanner, 0o755)
        finally:
            clear_stage(stage)

        verify_current()
        signature = subprocess.check_output([SCANNER, '--signature'])
        atomic_write(RECEIPT, signature, 0o600)


def rollback():
    if LIVE_CHANGE.exists():
        with publication_lock():
            same_boot = LIVE_CHANGE.read_text() == boot_id()
            if same_boot:
                block_launches_until_restart()
            restore_policy_files()
            if same_boot:
                raise RestartRequired()
            verify_restored_mounts()
        return
    if not PLAN.exists():
        return
    plan = json.loads(PLAN.read_bytes())
    with publication_lock():
        stage = Path(plan['stage'])
        if not re.fullmatch(r'/run/agentswsl-add\.[a-zA-Z0-9_-]+', str(stage)):
            raise ValueError('Invalid staging journal.')
        same_boot = plan['boot'] == boot_id()
        if plan['publishing'] and same_boot:
            block_launches_until_restart()
        restore_policy_files()

        if same_boot:
            clear_stage(stage)
            if plan['publishing']:
                # Detach each positively identified new tree in one operation.
                # An existing process may still hold a descriptor into it.
                for target, (source, options, device) in plan['mounts'].items():
                    try:
                        if target in mounts() and verify_staged_mount(source, target, options) == device:
                            run('/usr/bin/umount', '--lazy', '--', target)
                    except (OSError, ValueError, subprocess.SubprocessError):
                        # The reboot also removes anything that cannot be positively identified.
                        continue
                raise RestartRequired()

        if plan['publishing']:
            # A restart could have mounted the new boot files. Verify the actual
            # old mount table before allowing a fresh scan to issue its receipt.
            verify_restored_mounts()
        # A failed scanner may have invalidated the old receipt in parallel. Do
        # not resurrect it; the ordinary effective check will run when needed.


def restore_policy_files():
    for path in (FSTAB, ROOTS, SCANNER):
        original = STATE / str(path).lstrip('/')
        contents = original.read_bytes()
        if path.read_bytes() != contents:
            atomic_write(path, contents, stat.S_IMODE(original.stat().st_mode))


def verify_restored_mounts():
    try:
        verify_current()
    except subprocess.CalledProcessError:
        block_launches_until_restart()
        raise RestartRequired() from None


def remove_namespace_copies(library, target, source, mounted_root):
    """Revoke exact copies inherited by system services in this distro."""
    import fcntl

    distro_root = os.stat('/')
    pid_namespace = os.stat('/proc/self/ns/pid')
    user_namespace = os.stat('/proc/self/ns/user')
    seen = {os.stat('/proc/self/ns/mnt').st_ino}
    device = f'{os.major(mounted_root.st_dev)}:{os.minor(mounted_root.st_dev)}'

    for process in Path('/proc').iterdir():
        if not process.name.isdigit():
            continue

        try:
            with contextlib.ExitStack() as files:
                # Pin the proc directory, namespace and root so an exiting
                # service or recycled PID cannot redirect the operation.
                proc = os.open(process, os.O_DIRECTORY)
                files.callback(os.close, proc)
                ns = os.open('ns/mnt', os.O_RDONLY, dir_fd=proc)
                files.callback(os.close, ns)
                identity = os.fstat(ns)

                if identity.st_ino in seen or not os.path.samestat(pid_namespace, os.stat('ns/pid', dir_fd=proc)):
                    continue
                root = os.open('root', os.O_PATH | os.O_DIRECTORY, dir_fd=proc)
                files.callback(os.close, root)
                owner = fcntl.ioctl(ns, 0xb701)  # NS_GET_USERNS
                files.callback(os.close, owner)

                if not os.path.samestat(distro_root, os.fstat(root)) or not os.path.samestat(user_namespace, os.fstat(owner)):
                    continue
                with os.fdopen(os.open('mountinfo', os.O_RDONLY, dir_fd=proc)) as table:
                    rows = [line.split() for line in table if unescape(line.split()[4]) == target]

                if not os.path.samestat(identity, os.stat('ns/mnt', dir_fd=proc)):
                    continue
                seen.add(identity.st_ino)

                if len(rows) != 1:
                    continue
                row = rows[0]
                kind, mounted_source, flags = row[row.index('-') + 1:][:3]

                if (row[2] != device or row[3] != '/' or unescape(mounted_source).casefold() != source.casefold()
                        or not (kind == 'drvfs' or (kind == '9p' and 'aname=drvfs' in flags))):
                    continue

                # Use the already-loaded process image and kernel interfaces.
                # Never load an executable or script from a service namespace.
                child = os.fork()
                if child == 0:
                    try:
                        if library.setns(ns, 0x00020000) != 0:  # CLONE_NEWNS
                            os._exit(1)
                        os.fchdir(root)
                        os.chroot('.')
                        os.chdir('/')

                        for parent in Path(target).parents:
                            info = os.lstat(parent)
                            if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
                                os._exit(1)
                        if not os.path.samestat(mounted_root, os.lstat(target)):
                            os._exit(1)
                        os._exit(0 if library.umount2(os.fsencode(target), 8) == 0 else 1)
                    except BaseException:
                        os._exit(1)
                _, result = os.waitpid(child, 0)
                if result != 0:
                    raise LiveChangeNeedsRestart('A service namespace is still using the folder.')
        except (OSError, ValueError):
            # Missing or inaccessible processes cannot establish revocation.
            # The caller still requires the kernel's final unmount event.
            continue


def remove_mount(target, source):
    # An ordinary unmount rejects open files in this mount and leaves all
    # child masks attached. A different namespace may still hold a clone.
    # Only IN_UNMOUNT for this watch proves the filesystem itself shut down.
    library = ctypes.CDLL(None, use_errno=True)
    in_delete_self, in_unmount = 0x0400, 0x2000
    in_onlydir, in_dont_follow = 0x01000000, 0x02000000
    umount_nofollow = 8
    descriptor = library.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
    if descriptor < 0:
        raise LiveChangeNeedsRestart('The kernel could not monitor filesystem teardown.')
    try:
        path = os.fsencode(target)
        mounted_root = os.lstat(target)
        watch = library.inotify_add_watch(descriptor, path, in_delete_self | in_unmount | in_onlydir | in_dont_follow)
        if watch < 0:
            raise LiveChangeNeedsRestart('WSL could not watch the removed filesystem.')
        if library.umount2(path, umount_nofollow) != 0:
            raise LiveChangeNeedsRestart('The folder is in use or contains mounted entries.')
        waiter = select.poll()
        waiter.register(descriptor, select.POLLIN)
        if not waiter.poll(25):
            remove_namespace_copies(library, target, source, mounted_root)
        if not waiter.poll(1000):
            raise LiveChangeNeedsRestart('Another mount or session still holds the filesystem.')
        events = os.read(descriptor, 4096)
        offset = 0
        while offset < len(events):
            number, mask, _, size = struct.unpack_from('=iIII', events, offset)
            if number == watch and mask & in_unmount:
                return
            offset += 16 + size
        raise LiveChangeNeedsRestart('WSL could not confirm filesystem teardown.')
    finally:
        os.close(descriptor)


def project_mount(target, source):
    rows = []
    for line in mountinfo():
        mount, filesystem = line.split(' - ', 1)
        rows.append((mount.split(), filesystem))
    matching = [(row, filesystem) for row, filesystem in rows if unescape(row[4]) == target]
    if len(matching) != 1:
        raise ValueError('The project mount changed during verification.')
    row, filesystem = matching[0]
    # mountinfo octal-escapes the source field. The 9p driver writes the
    # attachment path literally in its options, including spaces and backslashes.
    kind, mounted_source, super_options = filesystem.split(' ', 2)
    attachment = ',aname=drvfs;path=' + source.casefold() + ';'
    if (row[3] != '/' or unescape(mounted_source).casefold() != source.casefold()
            or kind != '9p' or attachment not in (',' + super_options.casefold())):
        raise LiveChangeNeedsRestart('The project does not have a verified WSL 2 DrvFS filesystem.')
    # A filesystem-wide change applies to all of its bind mounts. Service
    # namespaces can inherit the same share, but no other managed folder can
    # use this device in the verified default namespace.
    if any(other[2] == row[2] and other[0] != row[0] for other, _ in rows):
        raise LiveChangeNeedsRestart('Another mount shares the project filesystem.')
    return row[0], row[2], row[5].split(','), super_options.split(',')


def remount_access(target, source, options):
    for parent in Path(target).parents:
        info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            raise ValueError('The Linux mount path has an unprotected parent.')

    descriptor = os.open(target, os.O_DIRECTORY | os.O_PATH | os.O_NOFOLLOW)
    try:
        mount_id, device, active, filesystem = project_mount(target, source)
        pinned = os.fstat(descriptor)
        if device != f'{os.major(pinned.st_dev)}:{os.minor(pinned.st_dev)}':
            raise ValueError('The selected mount changed during verification.')
        desired = options.split(',', 1)[0]
        if (active[0] != ('rw' if desired == 'ro' else 'ro') or filesystem[0] not in ('ro', 'rw')
                or not {'nosuid', 'nodev', 'noatime'}.issubset(active)):
            raise LiveChangeNeedsRestart('The current mount flags differ from the verified project policy.')

        # Linux mount(2) flags. MS_REMOUNT without MS_BIND sets the filesystem's
        # own read-only flag across namespaces. The kernel refuses a downgrade
        # while there are writers; a bind-only remount cannot prove revocation.
        mount_flags = {'nosuid': 2, 'nodev': 4, 'noexec': 8, 'nosymfollow': 256,
                       'noatime': 1024, 'nodiratime': 2048, 'relatime': 1 << 21}
        super_flags = {'sync': 16, 'dirsync': 128, 'mand': 64, 'iversion': 1 << 23, 'lazytime': 1 << 25}
        flags = 32 | int(desired == 'ro')
        for option in active[1:]:
            if option not in mount_flags:
                raise LiveChangeNeedsRestart('WSL reported an unsupported project mount flag.')
            flags |= mount_flags[option]
        for option in filesystem[1:]:
            if '=' in option:
                break  # Filesystem-specific parameters follow the generic superblock flags.
            if option not in super_flags:
                raise LiveChangeNeedsRestart('WSL reported an unsupported filesystem flag.')
            flags |= super_flags[option]
        library = ctypes.CDLL(None, use_errno=True)
        library.mount.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_ulong, ctypes.c_void_p]
        if library.mount(None, os.fsencode(f'/proc/self/fd/{descriptor}'), None, flags, None) != 0:
            reason = os.strerror(ctypes.get_errno())
            raise LiveChangeNeedsRestart(f'WSL could not change the live filesystem permissions: {reason}.')
        updated_id, updated_device, new_active, new_filesystem = project_mount(target, source)
        if (updated_id != mount_id or updated_device != device or new_active != [desired, *active[1:]]
                or new_filesystem != [desired, *filesystem[1:]]):
            raise LiveChangeNeedsRestart('WSL could not verify the new mount and filesystem permissions.')
    finally:
        os.close(descriptor)


def lock_scans(stack, changed, installed, scanner):
    # A previous release may still be scanning its snapshot of the old roots.
    # New scanners take a separate lock for each root, allowing independent
    # folder work without invalidating the scanner's view during enumeration.
    try:
        stack.enter_context(publication_lock('/run/agentswsl-refresh.lock', wait=False))
    except BlockingIOError:
        scoped = (SCOPED_SCANNER, PROGRESS_SCANNER, PARTITION_SCANNER, TIMER_SCANNER, WATCH_SCANNER,
                  INDEX_SCANNER, BATCH_SCANNER)
        if installed != scanner and hashlib.sha256(installed).hexdigest() not in scoped:
            raise LiveChangeNeedsRestart('An earlier exclusion scanner is active.') from None
        try:
            with publication_lock('/run/agentswsl-scoped-refresh.lock', wait=False):
                raise LiveChangeNeedsRestart('An earlier exclusion scanner is active.')
        except BlockingIOError:
            pass
    for path in changed:
        key = hashlib.sha256(path.encode()).hexdigest()
        stack.enter_context(publication_lock(f'/run/agentswsl-scan-{key}.lock', wait=False))


def live_change(encoded, *, access=False):
    old_table, new_table, old_roots, new_roots, globs, scanner, verifier = decode_policy(encoded)
    if access:
        changed = access_changes(old_table.decode(), new_table.decode(), old_roots.decode(), new_roots.decode())
        if not RECEIPT.exists():
            # A stopped distro can have a verified host policy but no receipt
            # for this boot yet. Join the initial check outside its lock.
            verify_policy_files(old_table, old_roots, globs)
            run('/usr/bin/systemctl', 'start', 'agentswsl-hide.service')
    else:
        # Reversing the addition comparison admits a validated strict subset.
        changed = additions(new_table.decode(), old_table.decode(), new_roots.decode(), old_roots.decode())
    with contextlib.ExitStack() as locks:
        try:
            # A mode change preserves every mount. If a scanner is publishing
            # its receipt, let it finish without making contention a reason to reboot.
            locks.enter_context(publication_lock(wait=access))
            installed = verify_previous(old_table, old_roots, globs, scanner, verifier, changing=True)
            if not access:
                lock_scans(locks, changed, installed, scanner)
        except BlockingIOError:
            raise LiveChangeNeedsRestart('A folder check is already committing a mount update.') from None
        atomic_write(LIVE_CHANGE, boot_id().encode(), 0o600)
        block_launches_until_restart()
        if access:
            # Resolve all requested downgrades before granting additional writes.
            for path, (source, options) in sorted(changed.items(), key=lambda item: item[1][1].startswith('rw,')):
                if path in mounts() or not options.endswith(',noauto'):
                    remount_access(path, source, options)
        else:
            for path, (source, options) in changed.items():
                if path in mounts() or not options.endswith(',noauto'):
                    remove_mount(path, source)
        atomic_write(FSTAB, new_table, 0o644)
        atomic_write(ROOTS, new_roots + b'\n', 0o644)
        if installed != scanner:
            atomic_write(SCANNER, scanner, 0o755)
        verify_current()
        signature = subprocess.check_output([SCANNER, '--signature'])
        run('/usr/bin/umount', '--', RECEIPT)
        atomic_write(RECEIPT, signature, 0o600)


if __name__ == '__main__':
    try:
        if not os.path.samefile('/proc/self/ns/mnt', '/proc/1/ns/mnt'):
            raise ValueError('Folder updates must run in the default distro mount namespace.')
        if sys.argv[1:] in (['reserve-mountpoints'], ['boot-attach-locked'], ['retry-folders']):
            owner = STATE.parent / 'owner'
            info = owner.lstat()
            if os.geteuid() != 0 or not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or stat.S_IMODE(info.st_mode) != 0o600:
                raise ValueError('The guest folder service requires its managed owner.')
            if sys.argv[1] == 'reserve-mountpoints':
                with publication_lock():
                    reserve_unmounted(folder_table(FSTAB.read_text(), ROOTS.read_text()))
            else:
                retrying = sys.argv[1] == 'retry-folders'
                signature = os.environ.get('AGENTSWSL_BOOT_SIGNATURE', '')
                receipt = (signature + '\n').encode() if re.fullmatch('[a-f0-9]{64}', signature) else None
                checked = reconcile(retrying, scanner_locked=not retrying, signature=receipt)
                if not retrying:
                    for target in checked:
                        print(target)
        elif not STATE.is_dir() or STATE.is_symlink() or STATE.stat().st_uid != 0 or STATE.stat().st_mode & 0o077:
            raise ValueError('The guest transaction is missing or unsafe.')
        elif sys.argv[1] == 'live-add':
            live_add(sys.argv[2:])
        elif sys.argv[1] in ('live-remove', 'live-access'):
            live_change(sys.argv[2:], access=sys.argv[1] == 'live-access')
        elif sys.argv[1] == 'rollback-live':
            rollback()
        else:
            raise ValueError('Unexpected transaction action.')
    except NewerRequestWaiting:
        print('Paused private staging for a newer folder request.', file=sys.stderr)
        sys.exit(78)
    except RestartRequired:
        print('Restart agents to finish restoring folder access.', file=sys.stderr)
        sys.exit(75)
    except HelperUpdateRequired:
        print('Restart agents to update the guest folder helpers.', file=sys.stderr)
        sys.exit(76)
    except LiveChangeNeedsRestart as error:
        print(str(error), file=sys.stderr)
        sys.exit(77)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
