"""Exercise top-level mount verification with synthetic kernel and WSL tables."""

import base64
import contextlib
import os
import runpy
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
VERIFY = runpy.run_path(str(ROOT / 'guest' / 'check-folders.py'))['verify']
ADDITIONS = runpy.run_path(str(ROOT / 'guest' / 'live-folders.py'))['additions']
RECONCILE = ADDITIONS.__globals__['reconcile']
FSTAB = r"""D:\134Fixture\134Inbox /dump drvfs ro,nosuid,nodev 0 0
D:\134Fixture\134Project\040Files /work/project drvfs rw,nosuid,nodev 0 0"""
MOUNTS = r"""18 1 8:32 / / rw - ext4 /dev/example rw
20 18 0:42 / /dump ro,nosuid,nodev - 9p D:\134Fixture\134Inbox rw,aname=drvfs
21 18 0:43 / /work/project rw,nosuid,nodev - 9p D:\134Fixture\134Project\040Files rw,aname=drvfs"""


def access(path, flags):
    if path not in {'/dump', '/work/project'}:
        raise AssertionError('The verifier examined a child of a shared folder.')

    return flags != os.W_OK or path == '/work/project'


class FolderMountTests(unittest.TestCase):
    def test_only_new_shares_can_be_added_live(self):
        options = 'ro,nosuid,nodev,noatime,metadata,uid=1000,gid=1000,umask=022,fmask=011,case=off'
        old = rf'D:\134Fixture\134Inbox /dump drvfs {options} 0 0'
        new = rf'D:\134Fixture\134Sample\040Folder /work/sample drvfs {options} 0 0'
        both = old + '\n' + new

        self.assertEqual(
            ADDITIONS(old, both, '/dump', '/dump\n/work/sample'),
            {'/work/sample': (r'D:\Fixture\Sample Folder', options)},
        )
        for table, roots in (
            (old, '/dump'),
            (new, '/work/sample'),
            (both.replace('/dump drvfs ro', '/dump drvfs rw'), '/dump\n/work/sample'),
            (both.replace('Inbox', 'Moved'), '/dump\n/work/sample'),
            (both, '/dump'),
            (both.replace('/work/sample', '/work/../sample'), '/dump\n/work/../sample'),
            (both.replace('case=off', 'case=on'), '/dump\n/work/sample'),
            (both + '\n' + new.replace('/work/sample', '/work/sample/child'), '/dump\n/work/sample\n/work/sample/child'),
        ):
            with self.subTest(table=table, roots=roots), self.assertRaises(ValueError):
                ADDITIONS(old, table, '/dump', roots)

    def test_only_declared_roots_are_checked(self):
        accesses = []

        def record(path, flags):
            accesses.append((path, flags))

            return access(path, flags)

        VERIFY(FSTAB, MOUNTS, record)
        self.assertEqual(
            accesses,
            [
                (root, mode)
                for root in ('/dump', '/work/project')
                for mode in (os.R_OK | os.X_OK, os.W_OK)
            ],
        )

    def test_wrong_mount_or_permissions_fail(self):
        for mount_table in (
            MOUNTS.replace('Fixture', 'Elsewhere'),
            MOUNTS.replace('ro,nosuid', 'rw,nosuid'),
            MOUNTS.replace('rw,nosuid,nodev', 'rw,nosuid'),
            MOUNTS.replace(' / /dump', ' /inner /dump'),
            MOUNTS + '\n' + MOUNTS.splitlines()[-1].replace('/work/project', '/extra'),
            MOUNTS + '\n' + MOUNTS.splitlines()[-1],
            MOUNTS.splitlines()[1],
        ):
            with self.subTest(mount_table=mount_table), self.assertRaises(ValueError):
                VERIFY(FSTAB, mount_table, access)

        with self.assertRaises(ValueError):
            VERIFY(FSTAB, MOUNTS, lambda path, flags: True)

        with self.assertRaises(ValueError):
            VERIFY(FSTAB, MOUNTS, lambda path, flags: False)

    def test_strict_recovery_and_noauto_check_the_same_kernel_mount_identity(self):
        # WSL 2 identifies its 9p attachment in the superblock options after
        # the separator, not in the per-mount flags before it.
        rows = MOUNTS.replace(' - 9p', ' shared:7 - 9p').replace('rw,aname=drvfs', 'rw,trans=fd,aname=drvfs;uid=1000')
        last = rows.splitlines()[-1]
        for policy in (FSTAB, FSTAB.replace('nodev 0 0', 'nodev,noauto 0 0')):
            with self.subTest(policy=policy):
                self.assertEqual(VERIFY(policy, rows, access), [])
                for bad in (rows.replace('Project\\040Files', 'Other'), rows.replace(' /work/project rw', ' /work/project ro'),
                            rows + '\n' + last.replace('/work/project', '/unexpected')):
                    with self.subTest(table=bad), self.assertRaises(ValueError):
                        VERIFY(policy, bad, access)

    def test_failed_release_check_revokes_readiness_in_both_guest_branches(self):
        bash = Path(os.environ.get('ProgramFiles', 'C:/Program Files')) / 'Git/bin/bash.exe' if os.name == 'nt' else Path('/bin/bash')
        if not bash.is_file():
            self.skipTest('requires Bash, without WSL')
        source = (ROOT / 'guest/provision-guest.sh').read_text()
        effective = source.split('\neffective)\n', 1)[1].split('\n\t;;\n', 1)[0]
        # Run the real dispatch branch with only private files and stubbed OS services.
        for absolute, fixture in {
            '/etc/fstab': 'fstab', '/etc/agentswsl-hidden-globs': 'globs', '/etc/agentswsl-hide-roots': 'roots',
            '/usr/local/sbin/agentswsl-hide-secrets': 'true', '/run/agentswsl-mask-ready': 'ready',
        }.items():
            effective = effective.replace(absolute, fixture)
        harness = r'''
set -euo pipefail
export PATH=/usr/bin:/bin
validate_owner() { :; }
systemctl() { :; }
id() { echo 1000; }
python3() { :; }
fail() { echo "$1" >&2; exit 1; }
runuser() {
    case "$*" in
        '-u agent -- test -x /mnt/c/Windows/System32/cmd.exe') return 1 ;;
        '-u agent -- /usr/bin/python3 -IB -')
            cmp -s - verifier && echo checked > called
            return 1 ;;
    esac
    return 99
}
'''
        def encoded(data):
            return base64.b64encode(data).decode('ascii')

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            checker = (ROOT / 'guest/check-folders.py').read_bytes()
            (root / 'verifier').write_bytes(checker)
            (root / 'globs').touch()
            (root / 'roots').write_bytes(b'/dump\n/work/project\n')
            for table in (FSTAB, FSTAB.replace('nodev 0 0', 'nodev,noauto 0 0')):
                with self.subTest(policy=table):
                    (root / 'ready').touch()
                    (root / 'fstab').write_bytes(table.encode())
                    result = subprocess.run(
                        [str(bash), '--noprofile', '--norc', '-s', '--', 'effective', 'owner', encoded(table.encode()),
                         '', encoded((root / 'roots').read_bytes()), encoded(checker)],
                        input=harness + effective, cwd=root, env=dict(os.environ, BASH_ENV=''),
                        capture_output=True, text=True, timeout=10,
                    )
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertIn('active folder mounts did not pass verification', result.stderr)
                    self.assertFalse((root / 'ready').exists())
                    self.assertEqual((root / 'called').read_text().strip(), 'checked')
                    (root / 'called').unlink()

    def test_only_secure_unmounted_noauto_targets_can_wait(self):
        desired = FSTAB.replace('nodev 0 0', 'nodev,noauto 0 0')
        inbox_only = '\n'.join(MOUNTS.splitlines()[:2])
        project = '/work/project'
        self.assertEqual(VERIFY(desired, inbox_only, access, lambda path: path == project), [project])
        self.assertEqual(VERIFY(desired, MOUNTS, access, lambda _: False), [])
        for bad in [
            inbox_only + '\n25 18 0:11 / /work/project/sub rw - tmpfs tmpfs rw',
            inbox_only + '\n25 18 0:11 / /work/project rw - tmpfs tmpfs rw',
            MOUNTS.replace('Fixture', 'AnotherDrive'),
            MOUNTS.replace('rw,nosuid,nodev', 'ro,nosuid,nodev'),
        ]:
            with self.subTest(table=bad), self.assertRaises(ValueError):
                VERIFY(desired, bad, access, lambda _: True)
        with self.assertRaises(ValueError):
            VERIFY(desired, inbox_only, access, lambda _: False)
        with self.assertRaises(ValueError):
            VERIFY(FSTAB, inbox_only, access, lambda _: True)

    @unittest.skipUnless(os.name == 'posix' and os.geteuid() == 0, 'requires Linux directory ownership and modes')
    def test_setup_reserves_only_empty_protected_linux_directories(self):
        reserve = RECONCILE.__globals__['reserve_unmounted']
        with tempfile.TemporaryDirectory(dir='/run') as temp:
            root = Path(temp)
            legacy, mounted, occupied, child_mount = (root / name for name in ('legacy', 'mounted', 'occupied', 'nested'))
            for path in (legacy, mounted, occupied, child_mount):
                path.mkdir()
                path.chmod(0o755)
            (occupied / 'existing').write_text('preserve')
            linked = root / 'link'
            linked.symlink_to(legacy)
            unsafe = root / 'unsafe'
            unsafe.mkdir()
            unsafe.chmod(0o777)
            foreign = root / 'foreign'
            foreign.mkdir()
            foreign.chmod(0o700)
            os.chown(foreign, 12345, -1)
            table = {'/', str(mounted), str(child_mount / 'other-volume')}
            with patch.dict(reserve.__globals__, mounts=lambda: table):
                reserve([str(legacy), str(mounted)])
                self.assertEqual(stat.S_IMODE(legacy.stat().st_mode), 0)
                self.assertEqual(stat.S_IMODE(mounted.stat().st_mode), 0o755)
                for bad in (occupied, child_mount, mounted / 'would-touch-windows', linked, unsafe / 'new', foreign):
                    with self.subTest(path=bad), self.assertRaises(ValueError):
                        reserve([str(bad)])
                self.assertEqual((occupied / 'existing').read_text(), 'preserve')
                self.assertEqual(stat.S_IMODE(occupied.stat().st_mode), 0o755)
                self.assertEqual(stat.S_IMODE(child_mount.stat().st_mode), 0o755)
                self.assertEqual(stat.S_IMODE(unsafe.stat().st_mode), 0o777)
                self.assertEqual(stat.S_IMODE(foreign.stat().st_mode), 0o700)
                self.assertTrue(linked.is_symlink())
                self.assertFalse((unsafe / 'new').exists())
                self.assertFalse((mounted / 'would-touch-windows').exists())

    def test_boot_normalizes_legacy_modes_before_the_first_verification(self):
        desired = FSTAB.replace('nodev 0 0', 'nodev,noauto 0 0')
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            table, roots, globs, scanner, verifier = (root / name for name in ('fstab', 'roots', 'globs', 'scan', 'check'))
            table.write_text(desired)
            roots.write_text('/dump\n/work/project\n')
            state = root / 'transaction'
            state.mkdir()
            (state / 'began-boot').write_text('previous')
            (state / 'configured-policy').write_bytes(b'ready')
            events = []
            def reserve(policy):
                self.assertEqual(list(policy), ['/dump', '/work/project'])
                events.append('reserve')

            def verify():
                events.append('verify')
                return []

            fixtures = dict(FSTAB=table, ROOTS=roots, GLOBS=globs, SCANNER=scanner, VERIFIER=verifier, STATE=state,
                            RECEIPT=root/'ready', RETRY_STAGE=root/'stage', PENDING=root/'pending',
                            boot_id=lambda: 'current', reserve_unmounted=reserve, pending_folders=verify,
                            record_pending=lambda rows: self.assertEqual(rows, []))
            with patch.dict(RECONCILE.__globals__, fixtures), patch.object(subprocess, 'check_output', return_value=b'ready'):
                RECONCILE(True, scanner_locked=True)
                self.assertEqual(events, [])
                RECONCILE(False, scanner_locked=True)
                self.assertEqual(events, ['reserve', 'verify'])

    def test_boot_and_retry_publish_only_verified_folders(self):
        desired = FSTAB.replace('nodev 0 0', 'nodev,noauto 0 0').replace(
            r'D:\134Fixture\134Project', r'E:\134Fixture\134Project')
        names = ['/dump', '/work/project']
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            table, roots, globs = (root / name for name in ('fstab', 'roots', 'globs'))
            table.write_text(desired)
            roots.write_text('\n'.join(names))
            globs.write_text('*.private\n')
            available = {names[0]}
            published = set()
            masked = set()
            validated = set()
            attempts = []
            reported = []

            def prepare(stage, index, name, source, options):
                attempts.append(name)
                return name if name in available else None

            def run(*args):
                if args[1] == '--stage':
                    masked.add(args[2])
                elif args[1] == '--rbind':
                    self.assertIn(args[2], validated)
                    self.assertIn(args[2], masked)
                    published.add(args[3])
                else:
                    self.fail(args)

            def status(rows):
                reported.append(rows)
                (root / 'pending').write_text('\n'.join(rows))

            def check_stage(stage):
                journal = root / 'stage'
                self.assertEqual(journal.read_text(), str(stage))
                if os.name == 'posix':
                    self.assertEqual(stat.S_IMODE(journal.stat().st_mode), 0o600)

            # Windows Python before 3.13 lacks fchmod. Keep the real atomic write and rename.
            if os.name == 'nt' and not hasattr(os, 'fchmod'):
                def check_mode(fd, mode):
                    self.assertTrue(stat.S_ISREG(os.fstat(fd).st_mode))
                    self.assertEqual(mode, 0o600)

                self.enterContext(patch.object(os, 'fchmod', check_mode, create=True))

            fixtures = dict(FSTAB=table, ROOTS=roots, GLOBS=globs, STATE=root/'transaction',
                            RECEIPT=root/'ready', PENDING=root/'pending', RETRY_STAGE=root/'stage',
                            publication_lock=contextlib.nullcontext, run=run, clear_stage=check_stage,
                            prepare_returning_mount=prepare, check_private_access=lambda path, _: validated.add(path),
                            pending_folders=lambda: [n for n in names if n not in published], record_pending=status)
            with patch.dict(RECONCILE.__globals__, fixtures), patch.object(tempfile, 'mkdtemp', return_value=tmp):
                RECONCILE(False)
                self.assertEqual(published, {names[0]})
                self.assertEqual(reported, [[names[1]]])
                available.add(names[1])
                (root / 'ready').touch()
                (root / 'transaction').mkdir()
                RECONCILE(True)
                self.assertEqual(published, {names[0]})
                (root / 'transaction').rmdir()
                refused = Mock(side_effect=ValueError('The fixture has incorrect permissions.'))
                with patch.dict(RECONCILE.__globals__, check_private_access=refused):
                    RECONCILE(True)
                    self.assertEqual(published, {names[0]})
                RECONCILE(True)
                self.assertEqual(published, set(names))
                self.assertEqual(reported, [[names[1]], [names[1]], []])
                self.assertEqual(attempts.count(names[0]), 1)
                self.assertFalse((root / 'stage').exists())

    def test_empty_exclusions_return_before_scanning(self):
        script = (ROOT / 'guest' / 'hide-secrets.sh').read_text()
        quick = script.index('if [[ ! -s /etc/agentswsl-hidden-globs ]]')
        exit_quick = script.index('exit 0', quick)
        self.assertLess(script.index('runuser -u agent'), quick)
        self.assertIn('mv -fT -- "$scratch/receipt" "$ready"', script[quick:exit_quick])
        self.assertNotIn('find ', script[:exit_quick])
        self.assertLess(exit_quick, script.index('collect_matches()'))
        unit = (ROOT / 'guest' / 'provision-guest.sh').read_text()
        self.assertIn('ConditionFileNotEmpty=/etc/agentswsl-hidden-globs', unit)
        self.assertIn('systemctl stop agentswsl-hide.timer', unit)

    @unittest.skipUnless(os.name == 'posix', 'uses Linux shell utilities')
    def test_scanner_switch_and_failure_in_isolated_fixture(self):
        source = (ROOT / 'guest' / 'hide-secrets.sh').read_text()

        with tempfile.TemporaryDirectory() as temporary:
            fixture = Path(temporary)

            for name in ('etc', 'run', 'bin', 'state', 'guest', 'share'):
                (fixture / name).mkdir()

            # Only synthetic paths enter the real scanner. Its privileged commands
            # are substituted before the script runs as an ordinary Linux user.
            for actual, replacement in (
                ('/etc/', 'etc/'),
                ('/run/', 'run/'),
                ('/var/lib/agentswsl', 'state'),
                ('/usr/local/sbin/', 'guest/'),
            ):
                source = source.replace(actual, str(fixture) + '/' + replacement)
            script = fixture / 'guest/agentswsl-hide-secrets'
            script.write_text(source)
            (fixture / 'guest/agentswsl-check-folders').touch()
            (fixture / 'etc/fstab').touch()
            (fixture / 'etc/agentswsl-hide-roots').write_text(str(fixture / 'share') + '\n')
            patterns = fixture / 'etc/agentswsl-hidden-globs'
            patterns.touch()
            (fixture / 'share/example.private').touch()
            receipt = fixture / 'run/agentswsl-mask-ready'
            trace = fixture / 'events'
            trace.touch()
            commands = {
                'runuser': 'echo check >>"$TRACE"; test "$CHECK" = pass',
                'find': 'echo scan >>"$TRACE"; exec /usr/bin/find "$@"',
                'mountpoint': 'test "$3" = "$SHARE"',
                'mount': 'echo cover >>"$TRACE"',
            }

            for name, body in commands.items():
                tool = fixture / 'bin' / name
                tool.write_text('#!/bin/sh\n' + body + '\n')
                tool.chmod(0o700)
            env = dict(
                os.environ,
                PATH=str(fixture / 'bin') + ':/usr/bin:/bin',
                TRACE=str(trace),
                CHECK='pass',
                SHARE=str(fixture / 'share'),
            )

            def invoke(*args, expect=0):
                result = subprocess.run(
                    ['/bin/bash', str(script), *args],
                    env=env,
                    cwd=fixture,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                self.assertEqual(result.returncode, expect, result.stderr)

            invoke()
            invoke('--check-ready')
            self.assertEqual(trace.read_text().splitlines(), ['check'])
            patterns.write_text('*.private\n')
            invoke('--check-ready', expect=1)
            invoke()
            invoke('--check-ready')
            events = trace.read_text().splitlines()
            self.assertIn('scan', events)
            self.assertEqual(events.count('cover'), 2)

            # A background refresh of the verified tree must neither block a
            # publication nor overwrite the new receipt when the refresh ends.
            gate = fixture / 'continue'
            waiting = fixture / 'waiting'
            find = fixture / 'bin/find'
            find.write_text(
                '#!/bin/sh\n'
                'touch "$WAITING"\n'
                'while [ ! -f "$GATE" ]; do sleep .02; done\n'
                'exec /usr/bin/find "$@"\n'
            )
            env.update(GATE=str(gate), WAITING=str(waiting))
            refresh = subprocess.Popen(['/bin/bash', str(script)], env=env, cwd=fixture)
            try:
                deadline = time.monotonic() + 5
                while not waiting.exists() and time.monotonic() < deadline:
                    time.sleep(.02)
                self.assertTrue(waiting.exists(), 'The refresh did not start.')
                subprocess.run(
                    ['flock', '-w', '2', str(fixture / 'run/agentswsl-mask.lock'), '/bin/true'],
                    check=True, timeout=5,
                )
                (fixture / 'etc/fstab').write_text('# added folder\n')
                receipt.write_text('replacement receipt\n')
            finally:
                gate.touch()
                refresh.wait(timeout=10)
            self.assertEqual(refresh.returncode, 0)
            self.assertEqual(receipt.read_text(), 'replacement receipt\n')

            env['CHECK'] = 'fail'
            invoke(expect=1)
            self.assertFalse(receipt.exists())


if __name__ == '__main__':
    unittest.main()
