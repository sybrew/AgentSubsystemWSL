"""Exercise top-level mount verification with synthetic kernel and WSL tables."""

import base64
import contextlib
import hashlib
import io
import json
import os
import runpy
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
VERIFY = runpy.run_path(str(ROOT / 'guest' / 'check-folders.py'))['verify']
ADDITIONS = runpy.run_path(str(ROOT / 'guest' / 'live-folders.py'))['additions']
RECONCILE = ADDITIONS.__globals__['reconcile']
LIVE_ADD = ADDITIONS.__globals__['live_add']
SCAN = ADDITIONS.__globals__['scan_unpublished']
READER_LIMIT = ADDITIONS.__globals__['scan_reader_limit']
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
            '/run/agentswsl-mask.lock': 'lock',
        }.items():
            effective = effective.replace(absolute, fixture)
        harness = r'''
set -euo pipefail
export PATH=/usr/bin:/bin
validate_owner() { :; }
systemctl() { :; }
flock() { test "$*" = '-s 8'; }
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
                            RECEIPT=root/'ready', RETRY_STAGE=root/'stage', PENDING=root/'pending', DEFERRED=root/'deferred',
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
                            RECEIPT=root/'ready', PENDING=root/'pending', RETRY_STAGE=root/'stage', DEFERRED=root/'deferred',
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
            source = source.replace('== 0:700', f'== {os.geteuid()}:700')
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
                return result.stdout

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

            # Private scans count entries once, omit descendants of pruned names
            # and never send filenames through the progress pipe.
            project = fixture / 'run/agentswsl-add.fixture/0/project'
            project.mkdir(parents=True)
            project.parent.chmod(0o700)
            project.parent.parent.chmod(0o700)
            (project / 'one\nline').touch()
            (project / 'two.private').touch()
            (project / 'three.private').mkdir()
            (project / 'three.private/hidden').touch()
            (project / 'four').mkdir()
            (project / 'four/five.private').touch()
            (project / 'four/six').touch()
            (project / 'seven').mkdir()
            with patch.dict(env, SHARE=str(project)):
                self.assertEqual(invoke('--stage', str(project)), '')
                env['AGENTSWSL_SCAN_PROGRESS'] = '1'
                self.assertEqual(invoke('--stage', str(project)), '.' * 7)
            with patch.dict(env, AGENTSWSL_SCAN_PROGRESS='1'):
                self.assertEqual(invoke(), '')

            # A static partition would assign the only large subtree to one
            # reader. All readers must reach its descendants together.
            tree = project.with_name('nested')
            trunk = tree / 'one branch' / 'two\nlines'
            trunk.mkdir(parents=True)

            for index in range(20):
                (tree / f'empty {index}').mkdir()

            for index in range(32):
                folder = trunk / f'branch {index}'
                folder.mkdir()
                (folder / 'skip.PRIVATE').mkdir()
                (folder / 'skip.PRIVATE' / 'invisible').touch()
                (folder / 'one.private').touch()

                for number in range(32):
                    (folder / f'{number} résumé').touch()

            find = fixture / 'bin/find'
            find.write_text(
                '#!/bin/bash\n'
                'goal=${AGENTSWSL_BOOT_READERS:-$AGENTSWSL_SCAN_READERS}\n'
                'if [[ $1 == -files0-from ]] && { [[ $goal == 1 ]] || grep -Fzq "/branch " "$2"; }; then\n'
                '    touch "$BARRIER/${2##*.}"\n'
                '    for ((i=0; i<200; i++)); do\n'
                '        all=("$BARRIER"/*)\n'
                '        if (( ${#all[@]} >= goal )); then break; fi\n'
                '        sleep .01\n'
                '    done\n'
                '    (( i < 200 )) || exit 99\n'
                '    if [[ ${FAIL_READER:-} == 1 && $2 == *.00 ]]; then exit 3; fi\n'
                'fi\n'
                'exec /usr/bin/find "$@"\n'
            )

            entries = 20 + 2 + 32 * 35

            for readers in (1, 2, 14, 16):
                barrier = fixture / f'barrier-{readers}'
                barrier.mkdir()
                trace.write_text('')

                with self.subTest(readers=readers), patch.dict(
                    env, SHARE=str(tree), AGENTSWSL_SCAN_PROGRESS='1',
                    AGENTSWSL_SCAN_READERS=str(readers), BARRIER=str(barrier),
                ):
                    self.assertEqual(invoke('--stage', str(tree)), '.' * entries)
                    self.assertEqual(len(list(barrier.iterdir())), readers)
                    self.assertEqual(trace.read_text().splitlines().count('cover'), 32 * 4)

            for progress in ('0', '1'):
                barrier = fixture / f'boot-{progress}'
                barrier.mkdir()

                with patch.dict(env, SHARE=str(tree), AGENTSWSL_SCAN_PROGRESS=progress,
                                AGENTSWSL_BOOT_READERS='12', BARRIER=str(barrier)):
                    self.assertEqual(invoke('--stage', str(tree)), '.' * entries if progress == '1' else '')
                    self.assertEqual(len(list(barrier.iterdir())), 12)

            for invalid in ('0', '17', '-2', '1+1'):
                with patch.dict(env, SHARE=str(tree), AGENTSWSL_BOOT_READERS=invalid):
                    invoke('--stage', str(tree), expect=1)

            trace.write_text('')

            with patch.dict(env, SHARE=str(tree), AGENTSWSL_SCAN_PROGRESS='1', AGENTSWSL_SCAN_READERS='14',
                            BARRIER=str(barrier), FAIL_READER='1'):
                invoke('--stage', str(tree), expect=1)
                self.assertNotIn('cover', trace.read_text())
                self.assertFalse(any(path.is_dir() for path in (fixture / 'run').glob('agentswsl-mask.*')))

            # The first scan has no receipt. The next is a background refresh.
            # A second, smaller root must never pick up the first root's hits.
            cpu = fixture / 'bin/nproc'
            cpu.write_text('#!/bin/sh\ntest "$1" = --ignore=2 || exit 1\necho 14\n')
            cpu.chmod(0o700)
            roots = fixture / 'etc/agentswsl-hide-roots'
            roots.write_text(f'{tree}\n{fixture / "share"}\n')
            (fixture / 'bin/mountpoint').write_text('#!/bin/sh\ntest "$3" = "$SHARE" || test "$3" = "$TREE"\n')

            for phase, readers in (('initial', 14), ('refresh', 4)):
                barrier = fixture / phase
                barrier.mkdir()
                trace.write_text('')

                with patch.dict(env, TREE=str(tree), BARRIER=str(barrier), AGENTSWSL_SCAN_READERS=str(readers)):
                    self.assertEqual(invoke(), '')
                    self.assertEqual(len(list(barrier.iterdir())), readers)
                    self.assertEqual(trace.read_text().splitlines().count('cover'), 32 * 4 + 2)

            roots.write_text(str(fixture / 'share') + '\n')
            invoke()

            # A background refresh of the verified tree must neither block a
            # publication nor overwrite the new receipt when the refresh ends.
            gate = fixture / 'continue'
            waiting = fixture / 'waiting'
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


class LiveAdditionTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.stage = root / 'stage'
        self.stage.mkdir()
        self.receipt = root / 'ready'
        self.receipt.write_bytes(b'old')
        self.plan = root / 'journal'
        self.output = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.commands = Mock()
        self.policy = [b'old', b'new', b'roots', b'new roots', b'*.key', b'scanner', b'verifier']
        self.extra = {'/work/first': ('host-one', 'ro,noauto'), '/work/second': ('host-two', 'rw,noauto')}
        self.scan = Mock()
        self.check_access = Mock()
        self.verified = Mock()
        self.enterContext(patch.object(tempfile, 'mkdtemp', return_value=str(self.stage)))
        self.enterContext(patch.object(subprocess, 'check_output', return_value=b'new'))
        self.enterContext(patch.dict(
            LIVE_ADD.__globals__, STATE=root, PLAN=self.plan, FSTAB=root/'table', ROOTS=root/'roots',
            SCANNER=root/'scanner', RECEIPT=self.receipt, decode_policy=lambda _: self.policy,
            additions=lambda *_: self.extra, publication_lock=contextlib.nullcontext,
            verify_previous=lambda *_: b'scanner', prepare_target=Mock(), boot_id=lambda: 'fixture',
            atomic_write=lambda path, contents, mode: path.write_bytes(contents),
            try_mount=lambda source, *_: source != 'missing', run=self.commands, mounts=set,
            verify_staged_mount=lambda *_: '0:45', scan_unpublished=self.scan, scan_reader_limit=lambda: 13,
            check_private_access=self.check_access, verify_current=self.verified,
        ))

    def test_scans_overlap_but_publish_in_order_after_all_checks(self):
        first_started = threading.Event()
        second_checked = threading.Event()
        self.extra['/work/third'] = ('missing', 'ro,noauto')

        def scan(scanner, target, cancelled, index, readers):
            self.assertEqual(self.receipt.read_bytes(), b'old')
            self.assertFalse(json.loads(self.plan.read_text())['publishing'])
            if index == 0:
                first_started.set()
                self.assertTrue(second_checked.wait(5))
            else:
                self.assertTrue(first_started.wait(5))

        def check(target, options):
            if target.name == 'second':
                second_checked.set()

        self.scan.side_effect = scan
        self.check_access.side_effect = check
        LIVE_ADD([])
        self.assertEqual(sorted(call.args[-1] for call in self.scan.call_args_list), [6, 7])
        events = self.output.getvalue().splitlines()
        for index in (0, 1):
            self.assertEqual([line for line in events if line.startswith(f'folder {index} ')], [
                f'folder {index} {phase}' for phase in ('Mounting', 'Scanning', 'Verifying', 'Staged', 'Publishing')
            ])
        self.assertEqual(events[-2:], ['folder 0 Publishing', 'folder 1 Publishing'])
        self.assertEqual([line for line in events if line.startswith('folder 2 ')],
                         ['folder 2 Mounting', 'folder 2 Offline'])
        self.assertEqual(len(events), 12)
        published = [call.args[-1] for call in self.commands.call_args_list if call.args[1] == '--rbind']
        self.assertEqual(published, ['/work/first', '/work/second'])
        self.assertEqual(list(json.loads(self.plan.read_text())['mounts']), published)
        self.assertEqual(self.receipt.read_bytes(), b'new')
        self.assertFalse(self.stage.exists())
        self.verified.assert_called_once_with()

    def test_no_exclusions_skip_scans(self):
        self.policy[4] = b''
        LIVE_ADD([])
        self.scan.assert_not_called()
        self.assertNotIn('Scanning', self.output.getvalue())
        self.assertEqual(self.check_access.call_count, 2)

    def test_one_folder_can_use_the_entire_budget(self):
        self.extra.pop('/work/second')
        LIVE_ADD([])
        self.assertEqual(self.scan.call_args.args[-1], 13)

    def test_single_reader_checks_multiple_shares_in_order(self):
        with patch.dict(LIVE_ADD.__globals__, scan_reader_limit=lambda: 1):
            LIVE_ADD([])
        self.assertEqual([call.args[-2:] for call in self.scan.call_args_list], [(0, 1), (1, 1)])

    def test_failure_stops_sibling_before_cleanup_and_never_publishes(self):
        started = threading.Event()
        stopped = threading.Event()

        def scan(scanner, target, cancelled, index, readers):
            if index == 0:
                started.set()
                if cancelled.wait(5) and target.exists():
                    stopped.set()
            else:
                self.assertTrue(started.wait(5))
                raise ValueError('failed scan')

        self.scan.side_effect = scan
        with self.assertRaisesRegex(ValueError, 'failed scan'):
            LIVE_ADD([])
        self.assertTrue(stopped.is_set())
        self.assertFalse(self.stage.exists())
        self.assertFalse(json.loads(self.plan.read_text())['publishing'])
        self.assertEqual(self.receipt.read_bytes(), b'old')
        self.assertNotIn('Publishing', self.output.getvalue())
        self.verified.assert_not_called()

    def test_newer_request_stops_before_mounting(self):
        (self.stage.parent / 'yield-add').touch()
        with self.assertRaises(LIVE_ADD.__globals__['NewerRequestWaiting']):
            LIVE_ADD([])
        self.commands.assert_not_called()
        self.assertFalse(self.stage.exists())
        self.assertEqual(self.receipt.read_bytes(), b'old')


class BootScanTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.receipt = self.root / 'ready'
        self.pending = self.root / 'pending'
        self.progress = self.root / 'progress'
        self.journal = self.root / 'journal'
        self.control = self.root / 'control'
        self.table = self.root / 'fstab'
        self.table.write_text(FSTAB.replace('nodev 0 0', 'nodev,noauto 0 0'))
        self.names = ['/dump', '/work/project']
        self.roots = self.root / 'roots'
        self.roots.write_text('\n'.join(self.names))
        self.globs = self.root / 'globs'
        self.globs.write_text('*.private\n')
        self.signature = b'a' * 64 + b'\n'
        self.published = []
        self.events = []
        self.hints = []
        self.lib = RECONCILE.__globals__
        self.session = self.lib['BootScan']
        self.device = Mock(return_value='0:11')

        if not hasattr(os, 'fchmod'):
            self.enterContext(patch.object(os, 'fchmod', create=True))

        def commands(*args):
            if args[1] == '--rbind':
                self.published.append(args[-1])
            self.events.append(args[1])

        self.enterContext(patch.dict(self.lib, FSTAB=self.table, ROOTS=self.roots, GLOBS=self.globs,
                                     BOOT_PROGRESS=self.progress, BOOT_CONTROL=self.control, RETRY_STAGE=self.journal,
                                     PENDING=self.pending, RECEIPT=self.receipt, STATE=self.root / 'transaction',
                                     DEFERRED=self.root / 'deferred', publication_lock=contextlib.nullcontext,
                                     run=commands, verify_staged_mount=self.device, check_private_access=Mock(),
                                     prepare_returning_mount=lambda stage, i, name, *_: stage / str(i),
                                     pending_folders=lambda: [n for n in self.names if n not in self.published],
                                     clear_stage=Mock(), scan_reader_limit=lambda: 14))
        self.enterContext(patch.object(tempfile, 'mkdtemp', return_value=str(self.root)))

        def enter(boot):
            boot.control = Mock()
            boot.control.recv.side_effect = lambda _: self.receive()
            return boot

        self.enterContext(patch.object(self.session, '__enter__', enter))

    def receive(self):
        if self.hints:
            return self.hints.pop(0)
        raise BlockingIOError()

    def boot(self, scan):
        with patch.dict(self.lib, scan_unpublished=scan):
            return RECONCILE(False, scanner_locked=True, signature=self.signature)

    def test_only_verified_roots_are_available_during_boot(self):
        self.hints.extend([b'background', b'prefer /unexpected\n/work/project'])

        def scan(scanner, target, cancelled, name, readers, *, boot):
            boot.report(name, 54601)
            data = json.loads(self.progress.read_text())
            self.assertEqual(data, dict(mount=name, items=54601, waiting=[n for n in self.names if n not in self.published]))
            self.assertNotIn(str(target), self.progress.read_text())

            if name == '/work/project':
                self.assertEqual(readers, 12)
                self.assertFalse(self.receipt.exists())
                self.hints.append(b'active')
            else:
                self.assertEqual(readers, 14)
                self.assertEqual(self.published, ['/work/project'])
                self.assertEqual(self.receipt.read_bytes(), self.signature)
                self.assertEqual(self.pending.read_text().splitlines(), ['/dump'])

        self.assertEqual(self.boot(scan), ['/work/project', '/dump'])
        self.assertFalse(self.progress.exists())
        self.assertFalse(self.journal.exists())
        self.assertEqual(self.pending.read_bytes(), b'')
        self.assertEqual(self.device.call_count, 4)

    def test_a_failed_scan_never_authorizes_that_share(self):
        def scan(scanner, target, cancelled, name, readers, *, boot):
            if name == '/dump':
                raise subprocess.CalledProcessError(1, 'fixture')
            self.assertFalse(self.receipt.exists())

        self.assertEqual(self.boot(scan), ['/work/project'])
        self.assertEqual(self.pending.read_text().splitlines(), ['/dump'])

    def test_same_device_and_access_are_required_before_early_readiness(self):
        self.device.side_effect = ['0:11', '0:19']
        with self.assertRaises(ValueError):
            self.boot(Mock())
        self.assertFalse(self.receipt.exists())
        self.assertFalse(self.progress.exists())

    def test_cancel_keeps_verified_shares_and_discards_private_work(self):
        self.hints.append(b'background')

        def scan(scanner, target, cancelled, name, readers, *, boot):
            if name == '/work/project':
                self.hints.append(b'cancel')
                boot.poll()

        self.assertEqual(self.boot(scan), ['/dump'])
        self.assertEqual(self.pending.read_text().splitlines(), ['/work/project'])
        self.assertEqual(self.receipt.read_bytes(), self.signature)
        self.assertFalse(self.journal.exists())
        self.assertFalse(self.progress.exists())
        self.assertTrue((self.root / 'deferred').exists())

        with patch.dict(self.lib, resume_requested=lambda: False):
            self.assertEqual(RECONCILE(True), [])
            self.assertEqual(self.published, ['/dump'])

        with patch.dict(self.lib, resume_requested=lambda: True, scan_unpublished=Mock()):
            self.assertEqual(RECONCILE(True), ['/work/project'])
            self.assertIn('--check-ready', self.events)
            self.assertEqual(self.published, self.names)
            self.assertFalse((self.root / 'deferred').exists())

    def test_active_launch_ignores_stale_cancel_and_one_cpu_keeps_a_reader(self):
        self.hints.extend([b'background', b'active', b'background', b'cancel'])
        scan = Mock()
        self.assertEqual(self.boot(scan), self.names)
        self.assertEqual(scan.call_args.args[-1], 14)
        self.published.clear()
        self.receipt.unlink()
        with patch.dict(self.lib, scan_reader_limit=lambda: 1):
            self.assertEqual(self.boot(scan), self.names)
        self.assertEqual(scan.call_args.args[-1], 1)

    def test_existing_mount_never_uses_early_receipt(self):
        self.published.append('/dump')
        self.assertEqual(self.boot(Mock(side_effect=AssertionError('unexpected early scan'))), ['/work/project'])
        self.assertIn('--stage', self.events)
        self.assertFalse(self.receipt.exists())


@unittest.skipUnless(os.name == 'posix', 'uses Linux scheduling socket and advisory locks')
class MonitorIntegrationTests(unittest.TestCase):
    def test_scheduling_hints_and_resume_require_a_live_monitor(self):
        source = (ROOT / 'app' / 'AgentsWSL.Readiness.ps1').read_text(encoding='utf-8-sig')
        program = source.split("$script:protectionProgram        = @'\n", 1)[1].split("\n'@", 1)[0]
        monitor = {'__name__': 'test_monitor'}
        exec(compile(program, 'readiness', 'exec'), monitor)
        helper = RECONCILE.__globals__

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            monitor.update(CONTROL=str(root / 'control'), PROGRESS=str(root / 'progress'), DEFERRED=str(root / 'paused'))
            self.enterContext(patch.dict(helper, BOOT_CONTROL=root / 'control', BOOT_PROGRESS=root / 'progress',
                                        RECEIPT=root / 'ready', DEFERRED=root / 'paused'))
            self.enterContext(patch('pwd.getpwnam', return_value=Mock(pw_gid=os.getgid())))
            self.enterContext(patch.object(os, 'chown'))

            with self.assertRaises(helper['BackgroundCancelled']):
                with helper['BootScan'](['/work/sample'], b'fixture') as boot:
                    monitor['hint'](b'prefer /work/sample\n/work/unknown')
                    monitor['hint'](b'background')
                    boot.poll()
                    self.assertTrue(boot.background)
                    self.assertEqual(boot.preferred, {'/work/sample'})
                    boot.report('/work/sample', 3000)
                    self.assertEqual(json.loads((root / 'progress').read_bytes())['items'], 3000)
                    monitor['hint'](b'cancel')
                    boot.poll()

            self.assertFalse((root / 'control').exists())
            self.assertFalse((root / 'progress').exists())
            (root / 'paused').touch()
            self.assertFalse(helper['resume_requested']())
            with monitor['resume_deferred']():
                self.assertTrue(helper['resume_requested']())
            self.assertFalse(helper['resume_requested']())


class ScannerProgressTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.scanner = self.root / 'scanner'
        self.output = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.enterContext(patch.dict(SCAN.__globals__, STATE=self.root))

    def test_reader_limit_reserves_two_available_cpus_and_caps_at_sixteen(self):
        for cpus, expected in ((1, 1), (2, 1), (3, 1), (4, 2), (8, 6), (16, 14), (18, 16), (64, 16)):
            with self.subTest(cpus=cpus), patch.object(os, 'sched_getaffinity', create=True, return_value=range(cpus)):
                self.assertEqual(READER_LIMIT(), expected)

    def test_scoped_scanner_upgrade_accepts_only_the_expected_binary(self):
        installed = b'previous scoped scanner'
        self.scanner.write_bytes(installed)
        verifier = self.root / 'verifier'
        verifier.write_bytes(b'verifier')
        settings = dict(SCANNER=self.scanner, VERIFIER=verifier, verify_policy_files=Mock(),
                        SCOPED_SCANNER=hashlib.sha256(installed).hexdigest())
        verify_previous = SCAN.__globals__['verify_previous']
        with patch.dict(SCAN.__globals__, settings), patch.object(subprocess, 'run'):
            self.assertEqual(verify_previous(b'', b'', b'', b'new', b'verifier'), installed)
            progress = b'previous progress scanner'
            self.scanner.write_bytes(progress)

            with patch.dict(SCAN.__globals__, PROGRESS_SCANNER=hashlib.sha256(progress).hexdigest()):
                self.assertEqual(verify_previous(b'', b'', b'', b'new', b'verifier'), progress)

            self.scanner.write_bytes(b'unknown')
            with self.assertRaises(SCAN.__globals__['HelperUpdateRequired']):
                verify_previous(b'', b'', b'', b'new', b'verifier')

    @unittest.skipUnless(os.name == 'posix', 'uses a Linux scanner pipe')
    def test_large_scan_stream_throttles_and_flushes_the_final_count(self):
        self.scanner.write_text(
            '#!/bin/sh\n'
            'test "$AGENTSWSL_SCAN_PROGRESS" = 1 || exit 1\n'
            'test "$AGENTSWSL_SCAN_READERS" = 14 || exit 1\n'
            "head -c 200000 /dev/zero | tr '\\0' '.'\n"
        )
        self.scanner.chmod(0o700)
        # All bursts after the first arrive within the same reporting interval.
        times = iter((0, 1))
        clock = Mock()
        clock.monotonic.side_effect = lambda: next(times, 1)
        with patch.dict(SCAN.__globals__, time=clock):
            SCAN(self.scanner, self.root, threading.Event(), 3, 14)
        lines = self.output.getvalue().splitlines()
        self.assertEqual(len(lines), 2)
        self.assertRegex(lines[0], r'^folder 3 Scanning [1-9][0-9]{0,4}$')
        self.assertEqual(lines[1], 'folder 3 Scanning 200000')

    @unittest.skipUnless(os.name == 'posix', 'uses process groups and Linux pipes')
    def test_silent_scan_still_yields_and_reaps_the_scanner(self):
        self.scanner.write_text(
            '#!/bin/sh\n'
            'echo "$$" > "$2/scanner-pid"\n'
            'touch "$2/yield-add"\n'
            'exec sleep 10\n'
        )
        self.scanner.chmod(0o700)
        with self.assertRaises(SCAN.__globals__['NewerRequestWaiting']):
            SCAN(self.scanner, self.root, threading.Event(), 0, 1)
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.root / 'scanner-pid').read_text()), 0)


if __name__ == '__main__':
    unittest.main()
