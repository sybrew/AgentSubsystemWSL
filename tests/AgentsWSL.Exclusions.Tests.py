"""Verify event coverage, scope and recovery without mounting real folders."""

import base64
import errno
import io
import json
import os
import runpy
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from pathlib import Path
from unittest.mock import Mock, call, patch


ROOT = Path(__file__).resolve().parents[1]
GUEST = ROOT / 'guest'
LINUX = sys.platform == 'linux'


class ProvisionTests(unittest.TestCase):
    def test_scanner_falls_back_without_helper_and_never_skips_staging(self):
        source = (GUEST / 'hide-secrets.sh').read_text()
        start = source.index('epoch=$(')
        self.assertIn('-f "$watch"', source[:start])
        self.assertLess(start, source.index('boot-attach-locked'))
        self.assertLess(source.index('runuser -u agent'), source.index('== current'))
        self.assertIn('if [[ -s "$ready" ]]', source[:source.index('== current')])
        self.assertIn('if [[ -n "$ready" ]]', source[:start])

    @unittest.skipUnless(LINUX, 'requires Linux guest shell')
    def test_owner_and_exact_policy_are_checked_before_delivery(self):
        with tempfile.TemporaryDirectory() as home:
            folder = Path(home)
            helper = folder / 'agentswsl-watch-exclusions'
            helper.write_text('import sys\nprint(len(sys.stdin.buffer.read()))\n')
            source = (GUEST / 'provision-guest.sh').read_text()
            source = source.replace('/usr/local/sbin/', home + '/').replace('/etc/', home + '/')
            source = source.replace('/var/lib/agentswsl', home).replace('== 0:700', f'== {os.geteuid()}:700')
            source = source.replace('== 0:600', f'== {os.geteuid()}:600')
            token = 'a' * 32
            (folder / 'owner').write_text(token)
            (folder / 'owner').chmod(0o600)
            values = ['example table\n', '*.private', '/work/shared', 'x' * 262144]

            for path, content in zip(('fstab', 'agentswsl-hidden-globs', 'agentswsl-hide-roots'), values):
                (folder / path).write_text(content)

            def send(owner, payload):
                data = ' '.join(base64.b64encode(text.encode()).decode() for text in payload)

                return subprocess.run(['bash', '-s'], input=f'set -- watch {owner} {data}; ' + source,
                                      text=True, capture_output=True, timeout=10)

            delivered = send(token, values)
            self.assertEqual(delivered.returncode, 0, delivered.stderr)
            self.assertEqual(delivered.stdout.strip(), str(len(values[-1])))
            self.assertNotEqual(send('b' * 32, values).returncode, 0)

            for index in range(3):
                other = values.copy()
                other[index] += 'changed'
                self.assertNotEqual(send(token, other).returncode, 0)
            helper.unlink()
            self.assertEqual(send(token, values).returncode, 76)


@unittest.skipUnless(LINUX, 'requires Linux descriptor and lock semantics')
class CoverageTests(unittest.TestCase):
    def setUp(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.share = base / 'share'
        self.share.mkdir()
        self.other = base / 'other'
        self.other.mkdir()
        self.watch = base / 'state'
        self.roots = base / 'roots'
        self.roots.write_text(f'{self.share}\n{self.other}\n')
        receipt = base / 'ready'
        receipt.write_text('verified\n')
        globs = base / 'globs'
        globs.write_bytes(b'*.private\nsecret?\n')
        self.batch = dict(session='a' * 32, roots=[str(self.share), str(self.other)], changes=[])
        self.receive = runpy.run_path(str(GUEST / 'watch-exclusions.py'))['receive']
        self.code = self.receive.__globals__
        self.enterContext(patch.dict(self.code, RUN=base, ROOTS=self.roots, WATCH=self.watch,
                                     RECEIPT=receipt, GLOBS=globs))
        self.clock = self.enterContext(patch.object(time, 'clock_gettime', return_value=1000))
        self.enterContext(patch.object(subprocess, 'check_output', return_value='verified\n'))
        self.enterContext(patch.object(os.path, 'ismount', return_value=True))

    def status(self, pending=()):
        return self.code['checkpoint']('--begin', 'verified', pending)

    def complete(self, pending=()):
        plan = self.status(pending)
        epoch = plan.removeprefix('replay:')
        self.assertRegex(epoch, '^[a-f0-9]{32}$')
        self.code['checkpoint']('--finish', 'verified', pending, epoch, fresh=plan == epoch)
        self.assertEqual(self.status(pending), 'current')

    def test_listener_recovery_cannot_extend_the_audit_interval(self):
        self.receive(self.batch)
        self.complete()
        start = self.clock.return_value
        due = start + self.code['AUDIT']
        replacement = dict(self.batch, session='b' * 32)
        self.clock.return_value = due - 91
        self.assertTrue(self.receive(replacement))
        self.assertRegex(self.status(), '^replay:')
        self.complete()
        self.assertEqual(self.code['last_audit'](), start)
        self.assertFalse(self.receive(replacement))
        self.clock.return_value = due - 90
        self.assertTrue(self.receive(replacement))
        self.assertEqual(self.status(), 'current')
        self.clock.return_value = due
        self.assertRegex(self.status(), '^[a-f0-9]{32}$')
        self.complete()
        self.assertEqual(self.code['last_audit'](), due)

    def test_catch_up_that_finishes_after_the_deadline_still_needs_an_audit(self):
        self.receive(self.batch)
        self.complete()
        self.clock.return_value += self.code['AUDIT'] - 1
        self.receive(self.batch)
        plan = self.status()
        self.assertRegex(plan, '^replay:')
        self.clock.return_value += 2
        self.code['checkpoint']('--finish', 'verified', [], plan.removeprefix('replay:'))
        self.assertRegex(self.status(), '^[a-f0-9]{32}$')

    def test_unknown_audit_age_requires_a_full_pass(self):
        self.receive(self.batch)
        self.complete()
        marker = self.watch.parent / 'agentswsl-watch-covered'
        for value in ('', 'invalid', 'nan', 'inf', '-200', '1500'):
            with self.subTest(value=value):
                marker.write_text(value)
                self.assertTrue(self.receive(self.batch))
                self.assertRegex(self.status(), '^[a-f0-9]{32}$')
        marker.unlink()
        self.assertRegex(self.status(), '^[a-f0-9]{32}$')

    def test_absence_expiry_or_malformed_lease_requires_recovery(self):
        self.assertEqual(self.status(), '-')
        self.receive(self.batch)
        self.complete()
        self.clock.return_value += self.code['LEASE']
        self.assertEqual(self.status(), '-')
        self.receive(self.batch)
        self.complete()
        state = json.loads(self.watch.read_bytes())
        del state['epoch']
        self.watch.write_text(json.dumps(state))
        self.assertEqual(self.status(), '-')
        self.watch.write_text('{')
        self.assertEqual(self.status(), '-')

    def test_idle_heartbeat_and_silent_loss_backstop(self):
        self.receive(self.batch)
        self.complete()

        with patch.dict(self.code, inspect_entry=Mock(side_effect=AssertionError)):
            for elapsed in range(60, self.code['AUDIT'], 60):
                self.clock.return_value = 1000 + elapsed
                self.receive(self.batch)
                self.assertEqual(self.status(), 'current')

            self.clock.return_value += 60
            self.receive(self.batch)
            self.complete()

    def test_index_hint_only_before_work_is_due(self):
        self.assertTrue(self.receive(self.batch))
        self.complete()
        self.assertFalse(self.receive(self.batch))
        pending = self.watch.parent / 'agentswsl-pending-folders'
        pending.write_text(f'{self.share}\n')
        self.assertTrue(self.receive(self.batch))
        pending.write_text('')
        self.assertFalse(self.receive(self.batch))
        self.clock.return_value += self.code['AUDIT'] - 91
        state = json.loads(self.watch.read_bytes())
        state['expires'] = self.clock.return_value + 30
        self.watch.write_text(json.dumps(state))
        self.assertFalse(self.receive(self.batch))
        self.clock.return_value += 1
        self.assertTrue(self.receive(self.batch))
        self.assertEqual(self.status(), 'current')

    def test_loss_during_scan_cannot_be_acknowledged_by_old_pass(self):
        self.receive(self.batch)
        previous = self.status().removeprefix('replay:')
        self.receive(dict(self.batch, session='b' * 32))
        self.code['checkpoint']('--finish', 'verified', [], previous)
        self.assertIsNone(self.code['last_audit']())
        self.complete()
        self.assertEqual(self.code['checkpoint']('--begin', 'different', []), '-')
        self.watch.unlink()
        self.receive(self.batch)
        self.complete()

    def test_late_mount_cannot_inherit_coverage(self):
        pending = [str(self.other)]
        self.receive(dict(self.batch, roots=[str(self.share)]))
        self.complete(pending)
        self.assertEqual(self.status(), '-')
        self.receive(self.batch)
        self.complete(pending)
        self.assertNotEqual(self.status(), 'current')

    def test_bad_names_or_unknown_roots_never_reach_mounts(self):
        for name in ('', '/etc', '..', '../out', 'folder/../out', 'a//b', './out', 'folder\\out', 'a\0b'):
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.receive(dict(self.batch, changes=[[str(self.share), name]]))

        with self.assertRaises(ValueError):
            self.receive(dict(self.batch, roots=['/unknown']))
        with self.assertRaises(ValueError):
            self.receive(dict(self.batch, roots=[str(self.share)], changes=[[str(self.other), 'file']]))

    def test_failed_delivery_invalidates_old_watch(self):
        self.receive(self.batch)
        self.complete()
        changed = dict(self.batch, changes=[[str(self.share), 'new.private']])

        with patch.dict(self.code, apply_changes=Mock(side_effect=OSError)), self.assertRaises(OSError):
            self.receive(changed)
        self.assertEqual(self.status(), '-')

    def test_subtree_pruning_named_ancestors_and_unrelated_paths(self):
        (self.share / 'other.private').touch()
        (self.other / 'untouched.private').touch()
        (self.share / 'incoming/secret1').mkdir(parents=True)
        (self.share / 'incoming/secret1/inside.private').touch()
        (self.share / 'incoming/a b.PRIVATE').touch()
        (self.share / 'link').symlink_to(self.other)
        (self.share / 'other/secret2').mkdir(parents=True)
        names = ['incoming', 'link/untouched.private', 'other/secret2/child', 'gone.private']
        seen = []

        def mask(parent, name, descriptor, info):
            seen.append(name)

        with patch.dict(self.code, mask=mask):
            self.receive(dict(self.batch, changes=[[str(self.share), name] for name in names]))
        self.assertCountEqual(seen, ['secret1', 'a b.PRIVATE', 'secret2'])

    def test_matching_symlink_never_followed(self):
        (self.share / 'alias.private').symlink_to(self.other)

        with self.assertRaises(ValueError), patch.object(subprocess, 'run', side_effect=AssertionError):
            self.receive(dict(self.batch, changes=[[str(self.share), 'alias.private']]))

    def apply_masks(self, names, mask, workers=1, processors=8):
        globs = self.code['GLOBS'].read_bytes().splitlines()
        affinity = set(range(processors))
        with self.code['opened'](None, self.share, os.O_DIRECTORY | os.O_PATH) as directory:
            with patch.dict(self.code, mask=mask), patch.object(os, 'sched_getaffinity', return_value=affinity):
                self.code['apply_masks'](directory, names, os.fstat(directory).st_dev, globs, workers)

    def test_detached_cover_is_restricted_before_attachment_and_closed(self):
        libc = Mock()
        libc.open_tree.return_value = 17
        libc.mount_setattr.return_value = libc.move_mount.return_value = 0
        with patch.dict(self.code, LIBC=libc, DETACHED_MOUNTS=True), patch.object(os, 'close') as close:
            self.assertFalse(self.code['bind_mask'](11, 12))
        close.assert_called_once_with(17)
        self.assertEqual([item[0] for item in libc.mock_calls], ['open_tree', 'mount_setattr', 'move_mount'])
        libc.open_tree.assert_called_once_with(11, b'', 0x1000 | os.O_CLOEXEC | 1)
        args = libc.mount_setattr.call_args.args
        self.assertEqual(args[:3], (17, b'', 0x1000))
        self.assertEqual(list(args[3]), [15, 0, 0, 0])
        self.assertEqual(args[4].value, 32)
        libc.move_mount.assert_called_once_with(17, b'', 12, b'', 0x44)

    def test_missing_mount_api_uses_pinned_fallback_but_policy_errors_abort(self):
        libc = Mock()
        libc.open_tree.return_value = 17
        libc.mount_setattr.return_value = -1
        with patch.dict(self.code, LIBC=libc, DETACHED_MOUNTS=True), patch.object(os, 'close') as close:
            with patch.object(subprocess, 'run') as mount:
                with patch('ctypes.get_errno', return_value=errno.EPERM), self.assertRaises(PermissionError):
                    self.code['bind_mask'](11, 12)
                mount.assert_not_called()
                with patch('ctypes.get_errno', return_value=errno.ENOSYS):
                    self.assertTrue(self.code['bind_mask'](11, 12))
                mount.assert_called_once_with(['mount', '--no-canonicalize', '--bind', '/proc/self/fd/11',
                                               '/proc/self/fd/12'], pass_fds=(11, 12), check=True)
        libc.move_mount.assert_not_called()
        self.assertEqual(close.call_args_list, [call(17), call(17)])

    def test_replaced_target_or_missing_flags_cannot_pass_verification(self):
        source = Mock(st_mode=0o100000, st_uid=0, st_dev=42, st_ino=10)
        target = Mock(st_mode=0o100644, st_dev=43, st_ino=11)
        bind = Mock(return_value=False)
        stats = [source, target, target, source, target, source]
        with patch.dict(self.code, bind_mask=bind), patch.object(os, 'open', side_effect=[11, 12, 13, 14]):
            with patch.object(os, 'close'), patch.object(os, 'fstat', side_effect=stats):
                with self.assertRaisesRegex(ValueError, 'changed'):
                    self.code['mask'](9, 'example.private', 10, target)
                with patch.object(os, 'fstatvfs', return_value=Mock(f_flag=7)):
                    with self.assertRaisesRegex(ValueError, 'restrictions'):
                        self.code['mask'](9, 'example.private', 10, target)
        self.assertEqual(bind.call_args_list, [call(11, 10), call(13, 10)])

    def test_guest_discovery_preserves_nul_records_and_rejects_other_roots(self):
        mask = Mock()
        name = 'two lines\nλ.private'
        (self.share / name).touch()
        valid = os.fsencode(self.share / name)
        with patch.dict(self.code, mask=mask):
            self.code['mask_list'](str(self.share), 1, io.BytesIO(valid + b'\0'))
            self.assertEqual(mask.call_args.args[1], name)
            for bad in (valid, os.fsencode(self.other / name) + b'\0', os.fsencode(self.share) + b'/../a.private\0'):
                with self.assertRaises(ValueError):
                    self.code['mask_list'](str(self.share), 1, io.BytesIO(bad))
            mask.assert_called_once()

    def test_interrupted_legacy_bind_is_repaired_only_on_the_original_cover(self):
        source = Mock(st_mode=0o100000, st_uid=0, st_dev=42, st_ino=10)
        flags = [Mock(f_flag=value) for value in (0, 15, 15)]
        mask = self.code['mask']
        with patch.object(os, 'open', return_value=11), patch.object(os, 'close'):
            with patch.object(os, 'fstat', return_value=source), patch.object(os, 'fstatvfs', side_effect=flags):
                with patch.object(subprocess, 'run') as mount:
                    mask(9, 'example.private', 10, source)
                    mask(9, 'example.private', 10, source)
                    mount.assert_called_once_with(['mount', '--no-canonicalize', '-o',
                                                   'remount,bind,ro,nosuid,nodev,noexec', '/proc/self/fd/10'],
                                                  pass_fds=(10,), check=True)

    def test_wide_directory_yields_the_cover_lock_between_batches(self):
        names = [f'{index}.private' for index in range(135)]
        for name in names:
            (self.share / name).touch()
        batches = []

        @contextmanager
        def lock(name):
            batches.append([])
            yield

        with patch.dict(self.code, lock=lock):
            self.apply_masks(names, lambda parent, name, target, info: batches[-1].append(name), workers=4)
        self.assertEqual(list(map(len, batches)), [64, 64, 7])
        self.assertCountEqual([name for batch in batches for name in batch], names)

    def test_batch_pins_siblings_once_and_prunes_below_the_first_exclusion(self):
        parent = self.share / 'team'
        (parent / 'SECRET1').mkdir(parents=True)
        (parent / 'SECRET1/inside.private').touch()
        (parent / 'first.private').touch()
        (parent / 'second.PRIVATE').touch()
        names = ['team/SECRET1/inside.private', 'team/first.private', 'team/second.PRIVATE', 'team/first.private']
        seen = []

        def mask(directory, name, descriptor, info):
            self.assertTrue(os.path.samestat(os.fstat(directory), parent.stat()))
            self.assertTrue(os.path.samestat(info, os.fstat(descriptor)))
            self.assertTrue(os.path.samestat(info, (parent / name).stat()))
            seen.append(name)

        with patch.object(os, 'open', wraps=os.open) as opened:
            self.apply_masks(names, mask)
        self.assertCountEqual(seen, ['SECRET1', 'first.private', 'second.PRIVATE'])
        self.assertEqual(sum(call.args[0] == 'team' for call in opened.call_args_list), 1)

    def test_batch_skips_missing_and_symlink_parents_without_following_them(self):
        (self.other / 'outside.private').touch()
        (self.share / 'alias').symlink_to(self.other)
        (self.share / 'ordinary').touch()
        (self.share / 'remaining.private').touch()
        mask = Mock()
        self.apply_masks(['alias/outside.private', 'gone/item.private', 'ordinary/item.private',
                          'removed.private', 'remaining.private'], mask)
        mask.assert_called_once()
        self.assertEqual(mask.call_args.args[1], 'remaining.private')

    def test_batch_bounds_parallelism_by_worker_budget_and_available_processors(self):
        names = [f'folder{i}/{i}.private' for i in range(72)]
        for name in names:
            (self.share / name).parent.mkdir()
            (self.share / name).touch()

        for workers, processors, expected in ((1, 8, 1), (2, 8, 2), (2, 2, 1), (16, 8, 4), (0, 8, 4)):
            with self.subTest(workers=workers, processors=processors):
                guard = threading.Lock()
                first = threading.Barrier(expected, timeout=5)
                threads = set()
                seen = []

                def mask(parent, name, descriptor, info):
                    with guard:
                        threads.add(threading.current_thread())
                        seen.append(name)
                        rendezvous = len(seen) <= expected
                    if rendezvous:
                        first.wait()

                self.apply_masks(names, mask, workers, processors)
                self.assertEqual(len(threads), expected)
                self.assertCountEqual(seen, [Path(name).name for name in names])

    def test_failed_batch_drains_workers_before_releasing_the_cover_lock(self):
        names = ['one/fail.private', 'two/slow.private']
        for name in names:
            (self.share / name).parent.mkdir()
            (self.share / name).touch()
        started = threading.Event()
        failing = threading.Event()
        finished = threading.Event()
        released = threading.Event()

        @contextmanager
        def lock(name):
            self.assertEqual(name, 'agentswsl-cover.lock')
            try:
                yield
            finally:
                released.set()
                self.assertTrue(finished.is_set(), 'Cover lock released while a mask was still running.')

        def mask(parent, name, descriptor, info):
            if name == 'fail.private':
                self.assertTrue(started.wait(5))
                failing.set()
                raise OSError('Failed to apply mask.')
            started.set()
            self.assertTrue(failing.wait(5))
            self.assertFalse(released.wait(0.1))
            finished.set()

        with patch.dict(self.code, lock=lock), self.assertRaisesRegex(OSError, 'Failed to apply mask'):
            self.apply_masks(names, mask, workers=2)
        self.assertTrue(released.is_set())

    def test_index_applies_validated_candidates_only_on_the_original_mount(self):
        source = self.share.parent / 'mountinfo'
        root = str(self.share)
        device = self.share.stat().st_dev
        prefix = f'42 23 {os.major(device)}:{os.minor(device)} / {root} ro - '
        entry = prefix + r'9p R:\134Test\040project ro,aname=drvfs;path=R:\Test project;'
        source.write_text(entry)
        (self.share / 'deep').mkdir()
        (self.share / 'deep/a b.PRIVATE').touch()
        (self.share / 'unused.private').touch()
        (self.share / 'shortcut').symlink_to(self.other)
        (self.other / 'outside.private').touch()
        self.code['GLOBS'].write_bytes(b'*.private\r\nsecret?\r\n')
        host = Mock(return_value=(['deep/a b.PRIVATE', 'shortcut/outside.private'], 3, []))
        mask = Mock()
        self.enterContext(patch.dict(self.code, MOUNTINFO=source, host_matches=host, mask=mask))
        index = self.code['index_mount']
        self.assertTrue(index(root, False))
        request = host.call_args.args[0]
        self.assertEqual(request['source'], r'R:\Test project')
        self.assertEqual(request['globs'], ['*.private', 'secret?'])
        self.assertEqual(request['leaf'], self.share.name)
        self.assertIs(request['probes'], True)
        self.assertFalse(request['force'])
        self.assertRegex(request['id'], '^[a-f0-9]{32}$')
        self.assertEqual([call.args[1] for call in mask.call_args_list], ['a b.PRIVATE'])
        mask.reset_mock()

        def detach(request):
            source.write_text(entry.replace('42 23', '88 23'))
            return ['unused.private'], 1, []

        host.side_effect = detach
        self.assertFalse(index(root, True))
        self.assertTrue(host.call_args.args[0]['force'])
        self.assertNotEqual(request['id'], host.call_args.args[0]['id'])
        mask.assert_not_called()
        host.reset_mock()
        for invalid in ('', entry + '\n' + entry, prefix + 'tmpfs none rw', prefix + '9p X: rw'):
            source.write_text(invalid)
            with self.assertRaises(ValueError):
                index(root, False)
        self.code['GLOBS'].write_text('sh?re\n')
        self.assertFalse(index(root, False))
        host.assert_not_called()

    def test_entire_host_list_is_validated_before_the_first_bind(self):
        device = self.share.stat().st_dev
        mount = ('41', f'{os.major(device)}:{os.minor(device)}', r'R:\example')
        host = Mock()
        apply = Mock(side_effect=AssertionError)
        self.enterContext(patch.dict(self.code, windows_mount=Mock(return_value=mount),
                                     host_matches=host, apply_masks=apply))
        for name in ('', '../a.private', 'a//b.private', '/a.private', 'dir\\x.private', 'a\0.private', 1):
            host.return_value = ['valid.private', name], 2, []
            with self.subTest(name=name), self.assertRaises(ValueError):
                self.code['index_mount'](str(self.share), False)

        for name in ('unrelated', 'C:/absolute.private', 'file:stream.private'):
            host.return_value = ['valid.private', name], 2, []
            self.assertFalse(self.code['index_mount'](str(self.share), False))
        apply.assert_not_called()

    def test_link_probes_are_all_verified_before_any_mask(self):
        device = self.share.stat().st_dev
        mount = ('41', f'{os.major(device)}:{os.minor(device)}', r'R:\example')
        host = Mock()
        apply = Mock()
        self.enterContext(patch.dict(self.code, windows_mount=Mock(return_value=mount),
                                     host_matches=host, apply_masks=apply))
        index = self.code['index_mount']
        (self.share / 'links').mkdir()
        (self.share / 'links/first').symlink_to(self.other)
        (self.share / 'links/second').symlink_to(self.other / 'missing')
        (self.share / 'links/SECRET1').symlink_to(self.other)
        (self.share / 'protected.private').mkdir()
        (self.share / 'protected.private/child').symlink_to(self.other)
        (self.share / 'ordinary').touch()
        (self.other / 'outside').symlink_to(self.share)
        (self.share / 'intermediate').symlink_to(self.other)

        for path in ('', '/bad', 'links/../ordinary', 'links//bad', 'links\\first', 'x\0y', 1):
            host.return_value = ['valid.private'], 3, ['links/first', path]
            with self.subTest(path=path), self.assertRaises(ValueError):
                index(str(self.share), False)

        for path in ('links/SECRET1', 'protected.private/child', 'ordinary', 'links', 'x:stream', 'x\ny'):
            host.return_value = ['valid.private'], 3, ['links/first', path]
            with self.subTest(path=path):
                self.assertFalse(index(str(self.share), False))

        for path in ('intermediate/outside', 'links/gone'):
            host.return_value = ['valid.private'], 3, ['links/first', path]
            with self.subTest(path=path), self.assertRaises(OSError):
                index(str(self.share), False)
        apply.assert_not_called()

        host.return_value = ['valid.private'], 3, ['links/first', 'links/second']
        with patch.object(os, 'readlink', side_effect=AssertionError):
            self.assertTrue(index(str(self.share), False))
        apply.assert_called_once()
        self.assertEqual(apply.call_args.args[1], ['valid.private'])

        # A cached link path that has since become a directory cannot be skipped.
        (self.share / 'links/second').unlink()
        (self.share / 'links/second').mkdir()
        self.assertFalse(index(str(self.share), False))
        apply.assert_called_once()

    def test_numeric_progress_is_bounded_and_a_stalled_pipe_does_not_fail_the_scan(self):
        report = self.code['report_entries']
        stream = Mock()
        stream.fileno.return_value = 47
        self.enterContext(patch.object(sys, 'stdout', stream))
        poll = self.enterContext(patch.object(select, 'select', return_value=([], [], [])))
        write = self.enterContext(patch.object(os, 'write', side_effect=BrokenPipeError))
        for invalid in (None, True, 1.5, '1000', -1, 0, self.code['MAX_PROGRESS'] + 1):
            report(invalid)
        poll.assert_not_called()
        report(20)
        poll.assert_called_once()
        write.assert_not_called()
        poll.return_value = ([], [47], [])
        report(1_000_000)
        write.assert_called_once_with(47, b'.' * select.PIPE_BUF)

    def test_index_rejects_untrusted_directories_and_bounded_reads(self):
        directory = self.share.parent / 'agentswsl-index'
        directory.mkdir(mode=0o755)
        directory.chmod(0o755)
        with self.assertRaises(ValueError):
            self.code['index_socket']()
        directory.rmdir()
        directory.symlink_to(self.other)
        with self.assertRaises(ValueError):
            self.code['index_socket']()

        for content, expected in ((b'{}', TimeoutError), (b'0123456789\n', ValueError), (b'{}\n{}\n', ValueError)):
            reader, writer = socket.socketpair()
            with reader, writer, self.assertRaises(expected):
                writer.sendall(content)
                self.code['read_line'](reader.fileno(), 8, 0.02)


@unittest.skipUnless(LINUX, 'requires Linux descriptor and lock semantics')
class BrokerTests(unittest.TestCase):
    def setUp(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.base = base
        self.stage = base / 'agentswsl-add.fixture/0/project'
        self.stage.mkdir(parents=True)
        self.stage.parent.chmod(0o700)
        self.stage.parent.parent.chmod(0o700)
        self.root = base / 'project'
        self.root.mkdir()
        device = base.stat().st_dev
        mounts = [f'{index} 1 {os.major(device)}:{os.minor(device)} / {path} ro - drvfs '
                  r'R:\134Sample\040project ro' for index, path in enumerate([self.stage, self.root], 2)]
        (base / 'mountinfo').write_text('\n'.join(mounts) + '\n')
        (base / 'agentswsl-hidden-globs').write_text('*.private\n')
        (base / 'agentswsl-hide-roots').write_text(str(self.root) + '\n')
        (base / 'fstab').touch()
        (base / 'agentswsl-check-folders').touch()
        self.helper = base / 'agentswsl-watch-exclusions'
        self.scanner = base / 'agentswsl-hide-secrets'

        # All paths and ownership checks are fixture-local. Both helpers run
        # unprivileged with no actual mounts, guest configuration or services.
        watch = (GUEST / 'watch-exclusions.py').read_text()
        repr_path = f'Path({str(base)!r})'
        watch = watch.replace("Path('/run')", repr_path)
        watch = watch.replace("Path('/proc/self/mountinfo')", repr_path + " / 'mountinfo'")
        watch = watch.replace('info.st_uid != 0', 'info.st_uid != os.geteuid()')
        watch = watch.replace('os.geteuid() == 0', 'True').replace('CONNECT_TIMEOUT = 5', 'CONNECT_TIMEOUT = 0.4')
        scan = (GUEST / 'hide-secrets.sh').read_text().replace('== 0:700', f'== {os.geteuid()}:700')
        for path in ('/run/', '/etc/', '/usr/local/sbin/', '/var/lib/agentswsl/'):
            watch = watch.replace(path, str(base) + '/')
            scan = scan.replace(path, str(base) + '/')
        scan = scan.replace('/var/lib/agentswsl', str(base))
        self.helper.write_text(watch)
        self.scanner.write_text(scan)

        for command, body in (
            ('runuser', 'echo verify >>"$TRACE"'),
            ('mountpoint', 'exit 0'),
            ('mount', 'exit 99'),
            ('find', 'echo walk >>"$TRACE"; exec /usr/bin/find "$@"'),
        ):
            tool = base / command
            tool.write_text('#!/bin/sh\n' + body + '\n')
            tool.chmod(0o700)
        self.trace = base / 'log'
        self.trace.touch()
        self.env = dict(os.environ, PATH=f'{base}:/usr/bin:/bin', TRACE=str(self.trace))
        self.address = base / 'agentswsl-index/broker'
        self.server = self.process([sys.executable, '-IB', self.helper, '--broker'])
        deadline = time.monotonic() + 3
        while not self.address.exists() and self.server.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(self.address.exists())

    def process(self, command):
        process = self.enterContext(subprocess.Popen(command, env=self.env, cwd=self.base, stdin=subprocess.PIPE,
                                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        self.addCleanup(process.kill)
        return process

    def exchange(self, reply, stage=True, force=False, workers=0, dots=0, expected=0):
        args = ['--stage', self.stage] if stage else []
        client = self.process(['/bin/bash', self.scanner, *args])
        self.assertTrue(select.select([self.server.stdout], [], [], 3)[0])
        request = json.loads(self.server.stdout.readline())
        self.assertRegex(request['id'], '^[a-f0-9]{32}$')
        self.assertEqual(request['source'], r'R:\Sample project')
        self.assertEqual(request['leaf'], 'project')
        self.assertEqual(request['globs'], ['*.private'])
        self.assertEqual(request['force'], force)
        self.assertEqual(request['workers'], workers)
        self.assertIs(request['probes'], True)
        response = reply if isinstance(reply, bytes) else json.dumps({'id': request['id'], **reply}).encode()
        self.server.stdin.write(response + b'\r\n')
        self.server.stdin.flush()
        out, err = client.communicate(timeout=5)
        self.assertEqual(client.returncode, expected, err)
        self.assertEqual(out, b'.' * dots)
        return request['id']

    def test_failed_mask_never_retries_by_path_or_reports_progress(self):
        (self.stage / 'link.private').symlink_to(self.root)
        with patch.dict(self.env, AGENTSWSL_SCAN_PROGRESS='1'):
            self.exchange({'matches': ['link.private'], 'entries': 100}, expected=1)
        self.assertNotIn('walk', self.trace.read_text())
        self.assertFalse((self.base / 'agentswsl-mask-ready').exists())
        self.exchange({'fallback': True}, expected=1)
        self.assertIn('walk', self.trace.read_text())

    def test_excluded_root_keeps_the_mountpoint_identity_check(self):
        (self.base / 'agentswsl-hidden-globs').write_text('project\n')
        # A normal directory cannot masquerade as an existing directory mask.
        client = self.process(['/bin/bash', self.scanner, '--stage', self.stage])
        out, err = client.communicate(timeout=5)
        self.assertEqual(client.returncode, 1)
        self.assertEqual(out, b'')
        self.assertIn(b'unexpected mount', err)

    def test_counts_only_after_success_and_only_on_the_staging_progress_pipe(self):
        reply = {'matches': [], 'entries': 200_000}
        self.exchange(reply)
        with patch.dict(self.env, AGENTSWSL_SCAN_PROGRESS='1'):
            self.exchange(reply, stage=False)
            self.exchange(reply, dots=200_000)
            self.assertNotIn('walk', self.trace.read_text())
            (self.stage / 'ordinary.txt').touch()
            self.exchange({'matches': ['../outside.private'], 'entries': 200_000}, dots=1)
            self.assertIn('walk', self.trace.read_text())

    def test_boot_staging_recovery_and_scheduled_audit(self):
        with patch.dict(self.env, AGENTSWSL_BOOT_READERS='3'):
            self.exchange({'matches': []}, workers=3)
        self.exchange({'matches': []}, stage=False)
        self.assertTrue((self.base / 'agentswsl-mask-ready').exists())
        self.exchange({'matches': []}, stage=False, force=True)
        signature = (self.base / 'agentswsl-mask-ready').read_text().strip()
        now = time.clock_gettime(time.CLOCK_BOOTTIME)
        state = dict(session='a' * 32, epoch='b' * 32, roots=[str(self.root)], signature=signature, expires=now + 90)
        watch = self.base / 'agentswsl-watch.json'
        watch.write_text(json.dumps(state))
        self.exchange({'matches': []}, stage=False)
        state = json.loads(watch.read_text())
        self.assertIn('checked', state)
        marker = self.base / 'agentswsl-watch-covered'
        first = marker.read_bytes()
        # A listener replacement needs another covered pass, but Windows
        # should decide which roots still have a continuous journal.
        del state['checked'], state['active']
        state.update(session='c' * 32, epoch='d' * 32)
        watch.write_text(json.dumps(state))
        self.exchange({'matches': []}, stage=False)
        self.assertEqual(first, marker.read_bytes())
        marker.write_text(str(now - 6 * 3600))
        self.exchange({'matches': []}, stage=False, force=True)
        self.assertGreaterEqual(float(marker.read_bytes()), now)
        self.assertEqual(self.trace.read_text().splitlines(), ['verify'] * 5)

    def test_link_probes_skip_only_unexcluded_guest_symlinks(self):
        link = self.stage / 'link'
        link.symlink_to(self.root)
        (self.root / 'outside.private').touch()
        reply = {'matches': [], 'probes': ['link']}
        self.exchange(reply)
        self.exchange({'matches': []})  # An older host sends no probes.
        self.assertNotIn('walk', self.trace.read_text())
        link.unlink()
        link.mkdir()
        self.exchange(reply)
        self.assertIn('walk', self.trace.read_text())

    def test_bad_reply_legacy_fallback_and_clean_shutdown(self):
        previous = self.exchange({'matches': []})
        for reply in (b'{', {'fallback': True}, {'id': previous, 'matches': []},
                      {'matches': '../private'}, {'matches': ['../file.private']},
                      {'matches': [], 'probes': 'bad'}, {'matches': [], 'probes': None},
                      {'matches': [], 'probes': ['../bad']}):
            self.trace.write_text('')
            self.assertNotEqual(previous, self.exchange(reply))
            self.assertIn('walk', self.trace.read_text())

        other = self.process([sys.executable, '-IB', self.helper, '--broker'])
        self.assertNotEqual(other.wait(timeout=3), 0)
        self.assertTrue(self.address.exists())
        self.server.stdin.close()
        self.assertEqual(self.server.wait(timeout=3), 0)
        self.assertFalse(self.address.exists())
        self.trace.write_text('')
        absent = self.process(['/bin/bash', self.scanner, '--stage', self.stage])
        self.assertEqual(absent.wait(timeout=5), 0)
        self.assertIn('walk', self.trace.read_text())
        self.assertTrue(self.address.with_name('absent').exists())

    def test_cancelled_request_does_not_leave_a_stale_endpoint(self):
        with socket.socket(socket.AF_UNIX) as client:
            client.connect(str(self.address))
            client.sendall(b'{}\n')
            self.assertTrue(select.select([self.server.stdout], [], [], 3)[0])
            self.assertEqual(self.server.stdout.readline(), b'{}\n')
        self.assertNotEqual(self.server.wait(timeout=3), 0)
        self.assertFalse(self.address.exists())


if __name__ == '__main__':
    unittest.main()
