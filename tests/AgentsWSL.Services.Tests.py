"""Exercise the allocator with an inert Linux runtime and private temporary sites."""

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
from threading import Event
import unittest
from unittest.mock import patch


def load_monitor():
    spec = importlib.util.spec_from_file_location(
        'monitor', Path(__file__).resolve().parents[1] / 'guest/service-monitor.py')
    monitor = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(monitor)
    return monitor


class MonitorTests(unittest.TestCase):
    def test_initial_and_changed_rows_only_with_heartbeat_and_eof(self):
        monitor = load_monitor()
        empty = dict(Rows=[], Tools=['php'], ServersEnabled=True, Unreadable=0)
        active = dict(empty, Rows=[dict(Workspace='Sample \u03a9')])
        samples = [empty, empty.copy(), active, active, None, None, None, None, active, empty]
        waits = [([], [], [])] * (len(samples) - 1) + [([0], [], [])]

        with patch.object(monitor, 'snapshot', side_effect=samples), \
                patch.object(monitor.time, 'monotonic', side_effect=range(len(samples) + 1)), \
                patch.object(monitor.select, 'select', side_effect=waits) as wait, \
                patch('sys.stdout', new_callable=io.StringIO) as output:
            monitor.stream(None)

        lines = output.getvalue().splitlines()
        self.assertEqual([json.loads(line) if line else None for line in lines], [empty, active, None, empty])
        self.assertEqual(wait.call_count, len(samples))
        wait.assert_called_with([0], [], [], 1)


@unittest.skipUnless(os.name == 'posix', 'Needs Linux ownership and advisory locks')
class SessionTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location(
            'manager', Path(__file__).resolve().parents[1] / 'guest/ass_services.py')
        self.app = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.app)
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        self.app.BASE = Path(area.name) / 'sessions'
        self.app.SERVICE_BASE = Path(area.name)
        self.app.supervise = lambda path: None
        self.memory_info = self.app.memory_info
        self.run_in_scope = self.app.run_in_scope
        self.app.memory_info = unittest.mock.Mock(return_value={'HeadroomMiB': 4096})
        self.app.run_in_scope = self.scoped_request
        self.options = dict(Workspace='Sample site', Workers=2, Http=True, Redis=True, Keep=False)
        self.active = {}
        self.app.runtime = unittest.mock.Mock()
        self.app.runtime.installed_tools.return_value = ['mysql', 'php', 'nginx', 'redis', 'phpmyadmin']
        self.app.runtime.status.side_effect = lambda path: self.active.get(path, {'running': False})
        self.app.runtime.stop.side_effect = lambda path: self.active.pop(path, None)
        self.app.runtime.start.side_effect = self.start
        self.app.runtime.removal_usage.side_effect = self.usage
        self.app.runtime.activity.return_value = 10

    def usage(self, path, *args):
        workers = self.active.get(path, {}).get('workers', [])
        return bool(workers), any(worker.get('inspector') for worker in workers)

    def scoped_request(self, action, options, desktop):
        payload = json.dumps({'Action': action, 'Options': options, 'Desktop': desktop})
        with patch('sys.stdin', io.StringIO(payload)):
            self.app.main(['_bounded'])

    def test_capacity_is_checked_before_creation_resume_and_inspection(self):
        self.app.memory_info.return_value = {'HeadroomMiB': 1}
        with self.assertRaisesRegex(self.app.LowMemoryError, 'run fewer sites'):
            self.create()
        self.assertEqual(list(self.app.BASE.iterdir()), [])
        self.app.runtime.start.assert_not_called()
        self.app.memory_info.return_value = {'HeadroomMiB': 1024}
        key = self.create()
        self.app.memory_info.return_value = {'HeadroomMiB': 128}
        with self.assertRaises(self.app.LowMemoryError):
            self.request('Inspect', Session=key)
        self.app.runtime.inspect_db.assert_not_called()
        self.request('Stop', Session=key)
        with self.assertRaises(self.app.LowMemoryError):
            self.request('Start', Session=key)
        self.assertEqual(self.app.load(key)[1]['State'], 'Stopped')
        self.app.memory_info.side_effect = self.app.CapacityError('No limit')
        with self.assertRaises(self.app.CapacityError):
            self.request('Start', Session=key)
        self.assertEqual(self.request('Refresh')['Rows'][0]['State'], 'Stopped')
        self.request('Purge', Session=key)
        self.app.runtime.start.assert_called_once()

    def test_verify_combined_server_budget_and_low_guest_memory(self):
        root = self.app.BASE.parent / 'cgroup'
        self.app.CGROUPS = root
        group = self.app.server_group()
        group.mkdir(parents=True)
        for field, mib in [('memory.current', 1024), ('memory.max', 2457),
                           ('memory.high', 2048), ('memory.swap.max', 256)]:
            (group / field).write_text(str(mib * self.app.MIB))
        prefix = '0::/' + group.relative_to(root).as_posix()
        real_read = Path.read_text
        files = {
            '/proc/meminfo': 'MemTotal: 4194304 kB\nMemAvailable: 3145728 kB\nSwapFree: 99999999 kB',
            '/proc/self/cgroup': prefix + '/example.scope\n',
        }

        def read(path):
            if str(path) in files:
                return files[str(path)]
            return real_read(path)

        with patch.object(Path, 'read_text', read):
            report = self.memory_info(verify=True)
            self.assertEqual(report['HeadroomMiB'], 2457 - 1024)
            self.assertEqual((report['EstimatedSites'], report['EstimatedSitesWithRedis']), (4, 3))
            (group.parent / 'memory.max').write_text(str(2048 * self.app.MIB))
            (group.parent / 'memory.current').write_text(str(1800 * self.app.MIB))
            self.assertEqual(self.memory_info()['HeadroomMiB'], 248)
            files['/proc/meminfo'] = 'MemTotal: 4194304 kB\nMemAvailable: 524288 kB\n'
            self.assertEqual(self.memory_info()['HeadroomMiB'], 0)
            files['/proc/self/cgroup'] = '0::/non-systemd'
            with self.assertRaises(self.app.CapacityError):
                self.memory_info(verify=True)
            files['/proc/self/cgroup'] = prefix + '/example.scope'
            (group / 'memory.max').write_text('max')
            with self.assertRaises(self.app.CapacityError):
                self.memory_info(verify=True)
            (group / 'memory.max').unlink()
            with self.assertRaises(self.app.CapacityError):
                self.memory_info(verify=True)

    def test_scope_and_memory_cli_have_no_unbounded_fallback(self):
        self.addCleanup(os.umask, os.umask(0o077))
        with patch.object(self.app.os, 'getuid', return_value=1000), patch('sys.stdout', new_callable=io.StringIO) as out:
            self.app.main(['memory'])
            self.assertEqual(json.loads(out.getvalue())['HeadroomMiB'], 4096)
        self.app.memory_info.return_value.update(ServerHighMiB=2048, ServerLimitMiB=2457)
        with patch.object(self.app.subprocess, 'run') as launch:
            launch.return_value.returncode = 0
            self.run_in_scope('Create', self.options, True)
            first, second = launch.call_args_list
            self.assertIn('MemoryMax=2457M', first.args[0])
            self.assertIn('MemoryHigh=2048M', first.args[0])
            self.assertIn('MemorySwapMax=256M', first.args[0])
            self.assertIn('--user', first.args[0])
            self.assertIn('--runtime', first.args[0])
            self.assertIn('--slice=' + self.app.SERVER_SLICE, second.args[0])
            self.assertIn('--scope', second.args[0])
            self.assertIn('--user', second.args[0])
            self.assertNotIn(self.options['Workspace'], second.args[0])
            self.assertEqual(json.loads(second.kwargs['input'])['Options'], self.options)
        with patch.object(self.app.subprocess, 'run', side_effect=OSError()) as launch:
            with self.assertRaises(self.app.CapacityError):
                self.run_in_scope('Create', self.options, False)
            launch.assert_called_once()
        self.app.runtime.start.assert_not_called()

    def start(self, path, workers, preview, redis, fast_tests, mysql, php):
        (path / 'runtime.json').touch()
        prefix = json.loads((path / 'session.json').read_text())['DatabasePrefix']
        rows = [dict(database=f'{prefix}{path.name}w{i}' if mysql else '',
                     preview='http://127.0.0.1:8000/' if preview else '',
                     tables=i if mysql else 0, bytes=123 if mysql else 0, password='PRIVATE')
                for i in range(1, workers + 1)]
        flush = (2 if fast_tests else 1) if mysql else None
        self.active[path] = dict(running=True, workers=rows, innodb_flush_log_at_trx_commit=flush)
        return self.active[path]

    def request(self, action, **options):
        with self.app.locked():
            return self.app.request(action, options)

    def create(self):
        result = self.request('Create', **self.options)
        self.assertNotIn('PRIVATE', json.dumps(result))
        self.assertEqual(len(result['Rows']), 2)
        return result['Session']

    def monitor(self):
        runtime = self.app.runtime

        def read(path):
            workers = self.active.get(path, {}).get('workers', [])
            return dict(count=len(workers), db_prefix='agents', password='PRIVATE',
                        urls={str(i): w['preview'] for i, w in enumerate(workers, 1)})

        def inspecting(path, state, index):
            return self.active[path]['workers'][index - 1].get('inspector', False)

        runtime._read.side_effect = read
        runtime._running.side_effect = lambda path, state: path in self.active
        runtime._inspecting.side_effect = inspecting
        return load_monitor()

    def test_monitor_reports_agent_changes_without_sql_recovery_or_writes(self):
        monitor = self.monitor()
        self.assertEqual(monitor.snapshot(self.app)['Rows'], [])
        self.assertFalse(self.app.BASE.exists())
        key = self.create()
        path = self.app.BASE / key
        self.active[path]['workers'][0]['inspector'] = True
        expected = self.request('Refresh')
        self.app.runtime.status.reset_mock()
        self.active[path]['workers'][0]['tables'] += 1

        with patch.object(self.app, 'save') as save:
            result = monitor.snapshot(self.app)
            self.assertEqual(result, expected)
            self.assertNotIn('PRIVATE', json.dumps(result))
            (self.app.SERVICE_BASE / '.disabled').touch()
            disabled = monitor.snapshot(self.app)
            self.assertFalse(disabled['ServersEnabled'])
            self.assertFalse(any(row['Url'] for row in disabled['Rows']))
            self.active.clear()
            failed = monitor.snapshot(self.app)
            self.assertEqual([row['State'] for row in failed['Rows']], ['Failed', 'Failed'])
            self.assertFalse(any(row['Url'] or row['Inspector'] for row in failed['Rows']))
            self.app.runtime.status.assert_not_called()
            self.app.runtime.activity.assert_not_called()
            self.app.runtime.stop.assert_not_called()
            save.assert_not_called()

        self.assertEqual(self.app.load(key)[1]['State'], 'Running')
        self.request('Stop', Session=key)
        self.assertEqual(monitor.snapshot(self.app), self.request('Refresh'))
        self.request('Purge', Session=key)
        self.assertEqual(monitor.snapshot(self.app)['Rows'], [])

    def test_monitor_keeps_other_sites_visible_during_a_start(self):
        monitor = self.monitor()
        ready, new = self.create(), self.create()
        path, data = self.app.load(new)

        with self.app.locked():
            self.app.save(path, dict(data, State='Failed'))
            report = monitor.snapshot(self.app)
            self.assertEqual(report['Unreadable'], 0)
            self.assertEqual(len(report['Rows']), 4)
            for row in report['Rows']:
                self.assertEqual(row['State'], 'Running' if row['Session'] == ready else 'Pending')
                self.assertEqual(bool(row['Url']), row['Session'] == ready)
            self.app.save(path, data)
            self.assertTrue(all(row['Url'] for row in monitor.snapshot(self.app)['Rows']))

            # A record replaced midway through reading is never combined
            # with a URL from a different generation.
            read = self.app.runtime._read.side_effect

            def update_access_time(directory):
                record = directory / 'session.json'
                os.utime(record, ns=(1, record.stat().st_mtime_ns))
                return read(directory)

            with patch.object(self.app.runtime, '_read', side_effect=update_access_time):
                self.assertEqual(len(monitor.snapshot(self.app)['Rows']), 4)

            def replace_record(directory):
                if directory == path:
                    self.app.save(path, data)
                return read(directory)

            with patch.object(self.app.runtime, '_read', side_effect=replace_record):
                self.assertEqual([row['Session'] for row in monitor.snapshot(self.app)['Rows']], [ready, ready])
        self.assertEqual(monitor.snapshot(self.app), self.request('Refresh'))

    def test_monitor_skips_unpublished_tools_then_recovers(self):
        monitor = self.monitor()
        self.create()
        fd = os.open(self.app.SERVICE_BASE, os.O_DIRECTORY)

        try:
            self.app.fcntl.flock(fd, self.app.fcntl.LOCK_EX | self.app.fcntl.LOCK_NB)
            self.assertIsNone(monitor.snapshot(self.app))
        finally:
            os.close(fd)
        self.assertEqual(monitor.snapshot(self.app), self.request('Refresh'))

    def test_monitor_isolates_damaged_records_and_suppresses_invalid_links(self):
        monitor = self.monitor()
        healthy, damaged = self.create(), self.create()
        worker = self.active[self.app.BASE / damaged]['workers'][1]
        original = worker['preview']

        for value in ('http://127.0.0.1:65536/', 'http://example.invalid/', 'http://127.0.0.1:8000/PRIVATE'):
            worker['preview'] = value
            result = monitor.snapshot(self.app)
            self.assertEqual(result['Unreadable'], 1)
            self.assertEqual([row['Session'] for row in result['Rows']], [healthy, healthy])
            self.assertNotIn('PRIVATE', json.dumps(result))
        worker['preview'] = original
        self.assertEqual(monitor.snapshot(self.app), self.request('Refresh'))
        (self.app.BASE / damaged / 'session.json').write_text('{}')
        self.assertEqual(monitor.snapshot(self.app)['Unreadable'], 1)

    def test_servers_off_retains_all_sites_and_reenabling_requires_explicit_start(self):
        temporary = self.create()
        retained = self.request('Create', **dict(self.options, Keep=True))['Session']
        saved = self.app.BASE / temporary / 'test-site'
        saved.write_text('fixture')
        self.assertTrue(self.request('Refresh')['ServersEnabled'])
        with self.assertRaises(self.app.ToolError):
            self.app.stop_all()
        self.app.runtime.stop.assert_not_called()
        marker = self.app.SERVICE_BASE / '.disabled'
        marker.touch()
        self.app.stop_all()
        self.app.stop_all()
        self.assertEqual(self.app.runtime.stop.call_count, 2)
        self.assertFalse(self.active)
        report = self.request('Refresh')
        self.assertFalse(report['ServersEnabled'])
        self.assertEqual({row['Session']: row['Keep'] for row in report['Rows']},
                         {temporary: False, retained: True})
        self.assertEqual({row['State'] for row in report['Rows']}, {'Stopped'})
        for action in ('Create', 'Start', 'Inspect', 'Preview', 'Touch', 'Finish'):
            with self.assertRaisesRegex(self.app.ToolError, 'Servers are off'):
                self.request(action, Session=temporary)
        self.app.runtime.inspect_db.assert_not_called()
        self.request('Keep', Session=temporary, Keep=True)
        marker.unlink()
        self.assertTrue(self.request('Refresh')['ServersEnabled'])
        self.assertFalse(self.active)
        self.request('Start', Session=temporary)
        self.assertEqual(saved.read_text(), 'fixture')
        self.assertEqual(set(self.active), {saved.parent})

    def test_cli_and_desktop_enforce_servers_off_before_scope_and_after_waiting(self):
        if os.getuid() == 0:
            self.skipTest('CLI requires an unprivileged user')
        self.addCleanup(os.umask, os.umask(0o077))
        marker = self.app.SERVICE_BASE / '.disabled'
        marker.touch()
        self.app.main(['_stop_all'])
        for command in ('list', 'tools'):
            with patch('sys.stdout', new_callable=io.StringIO) as out:
                self.app.main([command])
                self.assertFalse(json.loads(out.getvalue())['ServersEnabled'])
        with patch.object(self.app, 'run_in_scope') as run:
            with self.assertRaisesRegex(self.app.ToolError, 'Servers are off'):
                self.app.main(['create', '--workspace', 'Example'])
            with patch('sys.stdin', io.StringIO(json.dumps({'Action': 'Create', 'Options': self.options}))):
                with self.assertRaisesRegex(self.app.ToolError, 'Servers are off'):
                    self.app.main(['_request'])
            run.assert_not_called()
        with self.assertRaisesRegex(self.app.ToolError, 'Servers are off'):
            self.scoped_request('Create', self.options, True)
        self.app.runtime.start.assert_not_called()
        self.assertEqual(list(self.app.BASE.iterdir()), [])

    def test_disable_waits_for_inflight_start_and_retains_site(self):
        entered, resume = Event(), Event()

        def delayed(*args, **kwargs):
            entered.set()
            self.assertTrue(resume.wait(5))
            return self.start(*args, **kwargs)

        self.app.runtime.start.side_effect = delayed
        with ThreadPoolExecutor(max_workers=2) as pool:
            creating = pool.submit(self.create)
            self.assertTrue(entered.wait(5))
            (self.app.SERVICE_BASE / '.disabled').touch()
            stopping = pool.submit(self.app.stop_all)
            resume.set()
            key = creating.result(timeout=5)
            stopping.result(timeout=5)
        self.assertEqual(self.app.load(key)[1]['State'], 'Stopped')
        self.assertFalse(self.active)

    def test_servers_off_wins_over_idle_expiry_and_retries_failed_stops(self):
        first, second = sorted([self.create(), self.create()])
        marker = self.app.SERVICE_BASE / '.disabled'
        first_path = self.app.BASE / first

        def stop(path):
            if path == first_path:
                raise RuntimeError('Fixture is busy')
            self.active.pop(path, None)

        marker.touch()
        with patch.object(self.app.runtime, 'stop', side_effect=stop):
            with self.assertRaisesRegex(self.app.ToolError, 'Refresh'):
                self.app.stop_all()
        self.assertEqual(self.app.load(second)[1]['State'], 'Stopped')
        self.assertEqual(set(self.active), {first_path})
        self.assertEqual(self.request('Refresh')['Unreadable'], 0)
        self.assertFalse(self.active)
        marker.unlink()
        with patch('time.time', return_value=100):
            self.request('Start', Session=first)
        with patch('time.time', return_value=2000), patch.object(
                self.app.runtime, 'activity', side_effect=lambda path: marker.touch() or 10):
            self.assertTrue(self.app.expire(*self.app.load(first)))
        self.assertEqual(self.app.load(first)[1]['State'], 'Stopped')
        self.assertFalse(self.active)

    def test_agent_help_maps_existing_flags_and_output_to_server_controls(self):
        self.addCleanup(os.umask, os.umask(0o077))
        with patch.object(self.app.os, 'getuid', return_value=1000):
            for args, phrases in (
                ([], ['agents-services', 'Servers', 'environment IDs', 'site paths']),
                (['create'], ['--workspace NAME', 'Name this environment', '--workers N', 'empty sites',
                              '--fast-tests', 'crash can lose recent writes']),
                (['export'], ['environment ID', 'Session field', '--worker N', 'site by number']),
            ):
                with patch('sys.stdout', new_callable=io.StringIO) as output, self.assertRaises(SystemExit) as result:
                    self.app.main([*args, '--help'])
                self.assertEqual(result.exception.code, 0)
                text = ' '.join(output.getvalue().split())
                for phrase in phrases:
                    self.assertIn(phrase, text)
        self.app.runtime.start.assert_not_called()

    def test_agent_cli_and_windows_share_the_same_session(self):
        if os.getuid() == 0:
            with self.assertRaisesRegex(ValueError, 'workspace user'):
                self.app.main(['create', '--workspace', 'Example'])
            return

        self.addCleanup(os.umask, os.umask(0o077))

        def command(*args):
            with patch('sys.stdout', new_callable=io.StringIO) as output:
                self.app.main(list(args))
            return json.loads(output.getvalue())

        created = command('create', '--workspace', 'Example', '--workers', '2', '--http', '--redis')
        rows = self.request('Refresh')['Rows']
        self.assertEqual(rows, created['Rows'])
        self.assertEqual(len(rows), 2)
        self.assertEqual(len({row['Site'] for row in rows}), 2)
        self.assertTrue(all(row['Url'] and row['Redis'] for row in rows))
        self.assertNotIn('PRIVATE', json.dumps(created))
        self.request('Keep', Session=created['Session'], Keep=True)
        self.assertTrue(command('finish', created['Session'])['Kept'])
        self.assertEqual([row['State'] for row in command('list')['Rows']], ['Stopped', 'Stopped'])

    def test_agent_cli_without_http_does_not_request_a_listener(self):
        if os.getuid() == 0:
            with self.assertRaisesRegex(ValueError, 'workspace user'):
                self.app.main(['list'])
            return

        self.addCleanup(os.umask, os.umask(0o077))
        with patch.object(self.app, 'request', return_value=None) as request:
            self.app.main(['create', '--workspace', 'Database'])
        request.assert_called_once_with('Create', dict(
            Workspace='Database', Workers=1, Http=False, Redis=False, Keep=False, FastTests=False))

    def test_select_individual_tools_with_cli_and_reopen_from_windows(self):
        if os.getuid() == 0:
            self.skipTest('CLI requires an unprivileged user')
        self.addCleanup(os.umask, os.umask(0o077))
        flags = {'mysql': 'Mysql', 'php': 'Php', 'nginx': 'Http', 'redis': 'Redis'}
        for selected in ('mysql', 'php', 'nginx', 'redis', 'php,nginx'):
            available = selected.split(',')
            self.app.runtime.installed_tools.return_value = available
            with patch('sys.stdout', new_callable=io.StringIO) as output:
                self.app.main(['tools'])
                self.assertEqual(json.loads(output.getvalue())['Tools'], available)
            with patch('sys.stdout', new_callable=io.StringIO) as output:
                self.app.main(['create', '--workspace', 'Sample', '--tools', selected])
                created = json.loads(output.getvalue())
            session = created['Session']
            self.assertEqual(self.request('Refresh')['Tools'], available)
            self.request('Stop', Session=session)
            resumed = self.request('Start', Session=session)
            self.assertEqual(resumed['Rows'], created['Rows'])
            row = resumed['Rows'][0]
            for name, flag in flags.items():
                self.assertIs(row[flag], name in available)
            self.assertEqual(bool(row['Database']), 'mysql' in available)
            self.assertEqual(bool(row['Url']), 'nginx' in available)
            if not row['Mysql']:
                with self.assertRaises(self.app.ToolError):
                    self.request('Export', Session=session)
            with self.assertRaises(self.app.ToolError):
                self.request('Inspect', Session=session)
            if not row['Http']:
                with self.assertRaises(self.app.ToolError):
                    self.request('Preview', Session=session)
            self.request('Finish', Session=session)
        self.app.runtime.inspect_db.assert_not_called()
        self.app.runtime.export_db.assert_not_called()

    def test_selected_tools_required_before_allocating_or_resuming(self):
        self.app.runtime.installed_tools.return_value = ['nginx']
        with self.assertRaisesRegex(self.app.ToolError, 'mysql, php, redis'):
            self.create()
        static = dict(self.options, Mysql=False, Php=False, Redis=False)
        with self.assertRaises(self.app.ToolError):
            self.request('Create', **dict(static, Http=False))
        with self.assertRaises(self.app.FastTestError):
            self.request('Create', **static, FastTests=True)
        self.assertEqual(list(self.app.BASE.iterdir()), [])
        self.app.runtime.start.assert_not_called()
        self.app.memory_info.return_value = {'HeadroomMiB': 128}
        key = self.request('Create', **static)['Session']
        self.request('Stop', Session=key)
        self.app.runtime.installed_tools.return_value = []
        with self.assertRaisesRegex(self.app.ToolError, 'nginx'):
            self.request('Start', Session=key)
        self.assertEqual(self.app.load(key)[1]['State'], 'Stopped')
        self.app.runtime.start.assert_called_once()

    def test_invalid_cli_selections_cannot_enable_other_tools(self):
        self.addCleanup(os.umask, os.umask(0o077))
        with patch.object(self.app.os, 'getuid', return_value=1000), patch('sys.stderr', new_callable=io.StringIO):
            for tools in ('', 'php,', 'phpmyadmin', 'php,php', 'nginx,other'):
                with self.assertRaises(SystemExit) as result:
                    self.app.main(['create', '--workspace', 'Example', '--tools', tools])
                self.assertEqual(result.exception.code, 2)
        self.app.runtime.start.assert_not_called()

    def test_fast_profile_cli_and_retention_guards(self):
        self.addCleanup(os.umask, os.umask(0o077))
        flags = ['create', '--workspace', 'Example', '--fast-tests', '--http', '--redis']
        with patch.object(self.app.os, 'getuid', return_value=1000), patch('sys.stderr', new_callable=io.StringIO), \
                self.assertRaises(SystemExit) as result:
            self.app.main(flags + ['--keep'])
        self.assertEqual(result.exception.code, 2)

        with self.assertRaises(self.app.FastTestError):
            self.request('Create', **dict(self.options, FastTests=True, Keep=True))
        self.app.runtime.start.assert_not_called()
        self.assertEqual(list(self.app.BASE.iterdir()), [])

        if os.getuid() != 0:
            with patch('sys.stdout', new_callable=io.StringIO) as output:
                self.app.main(flags)
            created = json.loads(output.getvalue())
            self.assertTrue(created['Rows'][0]['FastTests'])
            with self.assertRaises(self.app.FastTestError):
                self.app.main(['keep', created['Session']])
            self.assertFalse(self.request('Finish', Session=created['Session'])['Kept'])
            self.assertEqual(self.request('Refresh')['Rows'], [])

    def test_fast_and_ordinary_profiles_remain_separate_across_restart_and_expiry(self):
        with patch('time.time', return_value=100):
            regular = self.create()
            fast = self.request('Create', **self.options, FastTests=True)['Session']
        for action in ('Refresh', 'Stop', 'Start'):
            if action != 'Refresh':
                with patch('time.time', return_value=100):
                    self.request(action, Session=fast)
            rows = self.request('Refresh')['Rows']
            self.assertEqual(len(rows), 4)
            for row in rows:
                self.assertEqual(row['FastTests'], row['Session'] == fast)
                self.assertEqual(row['InnodbFlushLogAtTrxCommit'], 2 if row['Session'] == fast else 1)
                self.assertFalse(row['Keep'])
            for keep in (True, False):
                with self.assertRaises(self.app.FastTestError):
                    self.request('Keep', Session=fast, Keep=keep)
        self.assertEqual([call.kwargs['fast_tests'] for call in self.app.runtime.start.call_args_list],
                         [False, True, True])
        path, data = self.app.load(fast)
        self.assertTrue(data['FastTests'])
        self.assertEqual(data['InnodbFlushLogAtTrxCommit'], 2)
        with patch('time.time', return_value=2000):
            self.assertTrue(self.app.expire(path, data))
        self.assertFalse(path.exists())
        self.assertNotIn(path, self.active)
        self.assertEqual({row['Session'] for row in self.request('Refresh')['Rows']}, {regular})
        self.assertEqual(self.request('Finish', Session=regular)['Kept'], False)

    def test_legacy_retained_environment_resumes_with_ordinary_durability(self):
        key = self.request('Create', **dict(self.options, Keep=True))['Session']
        self.request('Stop', Session=key)
        path, data = self.app.load(key)
        del data['FastTests'], data['InnodbFlushLogAtTrxCommit'], data['Mysql'], data['Php']
        del data['DatabasePrefix']
        self.app.save(path, data)
        before = self.request('Refresh')['Rows'][0]
        self.assertTrue(before['Keep'])
        self.assertFalse(before['FastTests'])
        self.assertIsNone(before['InnodbFlushLogAtTrxCommit'])
        resumed = self.request('Start', Session=key)['Rows'][0]
        self.assertEqual(before['Database'], f'ass{key}w1')
        self.assertEqual(resumed['Database'], before['Database'])
        self.assertTrue(resumed['Keep'])
        self.assertTrue(resumed['Mysql'] and resumed['Php'])
        self.assertFalse(resumed['FastTests'])
        self.assertEqual(resumed['InnodbFlushLogAtTrxCommit'], 1)
        self.assertTrue(self.request('Finish', Session=key)['Kept'])

    def test_equal_labels_never_reuse_workers(self):
        a, b = self.create(), self.create()
        rows = self.request('Refresh')['Rows']
        self.assertNotEqual(a, b)
        self.assertEqual(len({row['Database'] for row in rows}), 4)
        self.assertTrue(all(row['Database'] == f"agents{row['Session']}w{row['Worker']}" for row in rows))
        self.assertEqual(len({row['Config'] for row in rows}), 4)
        self.assertTrue(all(row['Tables'] == row['Worker'] for row in rows))
        self.request('Finish', Session=a)
        self.assertEqual({row['Session'] for row in self.request('Refresh')['Rows']}, {b})

    def test_tool_removal_stops_only_confirmed_dependents_and_retains_temporary_sites(self):
        key = self.create()
        other = self.request('Create', **dict(self.options, Redis=False))['Session']
        path = self.app.BASE / key
        saved = path / 'test-site'
        saved.write_text('fixture')
        self.app.remove_tools('redis', key)
        self.app.runtime.stop.assert_called_once_with(path)
        self.assertEqual(self.app.load(key)[1]['State'], 'Stopped')
        self.assertEqual(saved.read_text(), 'fixture')
        self.assertIn(self.app.BASE / other, self.active)
        self.app.runtime.installed_tools.return_value.remove('redis')
        for row in self.request('Refresh')['Rows']:
            self.assertEqual(row['MissingTools'], ['redis'] if row['Session'] == key else [])
        with self.assertRaisesRegex(self.app.ToolError, 'Install.*redis'):
            self.request('Start', Session=key)
        self.app.runtime.installed_tools.return_value.append('redis')
        self.request('Start', Session=key)
        self.assertEqual(saved.read_text(), 'fixture')

    def test_removal_validates_every_session_before_first_stop(self):
        first, second = sorted([self.create(), self.create()])
        for tools, ids in [('php', '-'), ('php', first), ('php', first + ',' + first), ('php', '../'),
                           ('php,undefined', first), ('php,php', first), ('', first), ('nginx', '')]:
            with self.assertRaises(self.app.ToolError):
                self.app.remove_tools(tools, ids)
        path = self.app.BASE / second
        (path / 'session.json').write_text('{}')
        with self.assertRaises(KeyError):
            self.app.remove_tools('mysql', first + ',' + second)
        self.app.runtime.stop.assert_not_called()
        self.app.runtime.close_inspectors.assert_not_called()

    def test_inspector_removal_in_parallel_with_site_dependencies(self):
        regular = self.create()
        db = self.request('Create', **dict(self.options, Php=False, Http=False, Redis=False))['Session']
        path = self.app.BASE / db
        self.active[path]['workers'][1]['inspector'] = True
        rows = [row for row in self.request('Refresh')['Rows'] if row['Inspector']]
        self.assertEqual([(r['Session'], r['Worker']) for r in rows], [(db, 2)])
        with self.assertRaises(self.app.ToolError):
            self.app.remove_tools('php,nginx,phpmyadmin', regular)
        self.app.runtime.stop.assert_not_called()
        self.app.runtime.close_inspectors.assert_not_called()
        self.app.remove_tools('php,nginx,phpmyadmin', regular + ',' + db)
        self.app.runtime.stop.assert_called_once_with(self.app.BASE / regular)
        self.app.runtime.close_inspectors.assert_called_once_with(path)
        self.assertEqual(self.app.load(db)[1]['State'], 'Running')

    def test_inspector_removal_never_stops_the_database_or_web_site(self):
        key = self.create()
        path = self.app.BASE / key
        self.active[path]['workers'][0]['inspector'] = True
        self.app.remove_tools('phpmyadmin', key)
        self.app.runtime.close_inspectors.assert_called_once_with(path)
        self.app.runtime.stop.assert_not_called()

    def test_tool_lock_precedes_environment_lock_and_removal_does_not_reacquire_it(self):
        self.addCleanup(os.umask, os.umask(0o077))
        flock = self.app.fcntl
        with patch.object(flock, 'flock', wraps=flock.flock) as calls, \
                patch.object(self.app, 'request'), patch('sys.stdout', new_callable=io.StringIO):
            self.app.request.return_value = None
            for action in ('Create', 'Start', 'Inspect'):
                calls.reset_mock()
                self.scoped_request(action, {}, True)
                self.assertEqual([call.args[1] for call in calls.call_args_list], [flock.LOCK_SH, flock.LOCK_EX])
            calls.reset_mock()
            self.app.main(['_remove_tools', 'mysql', '-'])
            self.assertEqual([call.args[1] for call in calls.call_args_list], [flock.LOCK_EX])

    def test_stop_resume_keeps_directory_and_validates_record(self):
        key = self.create()
        path = self.app.BASE / key
        self.request('Stop', Session=key)
        self.assertEqual(self.request('Start', Session=key)['Session'], key)
        self.request('Stop', Session=key)
        (path / 'runtime.json').unlink()
        with self.assertRaises(FileNotFoundError):
            self.request('Start', Session=key)
        _, meta = self.app.load(key)
        meta['Session'] = '0' * 16
        self.app.save(path, meta)
        with self.assertRaises(ValueError):
            self.request('Purge', Session=key)
        self.assertTrue(path.is_dir())

    def test_purge_batch_rechecks_all_before_deleting(self):
        a, b = self.create(), self.create()
        self.request('Stop', Session=a)
        with self.assertRaises(ValueError):
            self.request('Purge', Session=b)
        with self.assertRaises(ValueError):
            self.request('PurgeInactive', SessionIds=[a, b])
        self.request('Keep', Session=b, Keep=True)
        self.request('Finish', Session=b)
        with self.assertRaises(ValueError):
            self.request('PurgeInactive', SessionIds=[a, b])
        self.request('PurgeInactive', SessionIds=[a])
        self.assertFalse((self.app.BASE / a).exists())
        self.assertTrue((self.app.BASE / b).exists())

    def test_quiet_worker_lease_and_retention(self):
        for keep in (True, False):
            self.options['Keep'] = keep
            with patch('time.time', return_value=100):
                key = self.create()
            path, data = self.app.load(key)
            self.app.runtime.status.reset_mock()
            with patch('time.time', return_value=1899):
                self.assertFalse(self.app.expire(path, data))
                self.app.runtime.status.assert_not_called()
            self.app.runtime.activity.return_value = 1890
            with patch('time.time', return_value=2000):
                self.assertFalse(self.app.expire(path, data))
            with patch('time.time', return_value=3700):
                self.assertTrue(self.app.expire(path, data))
            self.assertEqual(path.exists(), keep)
            self.app.runtime.activity.return_value = 10

    def test_crash_leaves_recoverable_data(self):
        key = self.create()
        path, data = self.app.load(key)
        self.app.runtime.activity.return_value = 0
        self.assertTrue(self.app.expire(path, data))
        self.assertEqual(self.app.load(key)[1]['State'], 'Failed')
        self.app.runtime.stop.assert_called_once_with(path)
        self.request('Stop', Session=key)
        self.assertEqual(self.app.load(key)[1]['State'], 'Stopped')

    def test_finish_never_purges_stopped_or_interrupted_sessions(self):
        key = self.create()
        self.active.clear()
        rows = self.request('Refresh')['Rows']
        self.assertEqual(rows[0]['State'], 'Failed')
        self.app.runtime.stop.assert_called_once()
        with self.assertRaises(ValueError):
            self.request('Finish', Session=key)
        self.request('Stop', Session=key)
        with self.assertRaises(ValueError):
            self.request('Finish', Session=key)
        self.assertTrue((self.app.BASE / key).exists())

    def test_corrupt_neighbor_and_symlinks_are_left_alone(self):
        key = self.create()
        alias = self.app.BASE / ('a' * 16)
        alias.symlink_to(self.app.BASE / key)
        (self.app.BASE / ('b' * 16)).mkdir(mode=0o700)
        result = self.request('Refresh')
        self.assertEqual(len(result['Rows']), 2)
        self.assertEqual(result['Unreadable'], 2)
        with self.assertRaises(ValueError):
            self.request('Stop', Session=alias.name)
        self.assertTrue(alias.exists())

    def test_invalid_requests_never_touch_runtime(self):
        for field, value in (('Workspace', ' '), ('Workspace', 'a\nb'), ('Keep', 1), ('FastTests', 1),
                             ('Mysql', 'yes'), ('Php', 0), ('Workers', True), ('Workers', 9), ('Workers', 0)):
            with self.assertRaises(ValueError):
                self.request('Create', **{**self.options, field: value})
        for key in ('../etc', 'abc', 'a' * 17):
            with self.assertRaises(ValueError):
                self.request('Stop', Session=key)
        self.app.runtime.start.assert_not_called()
        self.app.runtime.stop.assert_not_called()

    def test_only_issued_workers_can_be_inspected(self):
        key = self.create()
        with self.assertRaises(ValueError):
            self.request('Inspect', Session=key, Worker=3)
        self.app.runtime.inspect_db.assert_not_called()
        self.request('Inspect', Session=key, Worker=2)
        self.app.runtime.inspect_db.assert_called_once_with(self.app.BASE / key, 2)

    def test_stop_still_works_on_statistics_failure(self):
        key = self.create()
        self.app.runtime.status.side_effect = [RuntimeError(), {'running': False}]
        self.request('Stop', Session=key)
        self.app.runtime.stop.assert_called_once_with(self.app.BASE / key)


if __name__ == '__main__':
    unittest.main()
