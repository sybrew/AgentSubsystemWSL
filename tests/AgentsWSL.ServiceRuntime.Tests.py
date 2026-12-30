"""Private service runtime contracts. No installed services are required."""

import importlib.util
from itertools import product
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


MODULE = Path(__file__).resolve().parents[1] / 'guest/ass_runtime.py'
SPEC = importlib.util.spec_from_file_location('ass_runtime', MODULE)
runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime)


class ServiceRuntimeTests(unittest.TestCase):
    def test_inventory_intersects_manifest_with_usable_launchers(self):
        with tempfile.TemporaryDirectory() as root, patch.object(runtime, 'ROOT', Path(root)):
            binaries = runtime.ROOT / 'bin'
            binaries.mkdir()
            for name in ('mysql', 'mysqld', 'mysqldump', 'php', 'php-fpm', 'nginx'):
                (binaries / name).touch(mode=0o755)
            admin = runtime.ROOT / 'usr/share/phpmyadmin'
            admin.mkdir(parents=True)
            (admin / 'index.php').touch()
            self.assertEqual(runtime.installed_tools(), ['mysql', 'php', 'nginx', 'phpmyadmin'])
            manifest = runtime.ROOT / '.tools'
            manifest.write_text('\n')
            self.assertEqual(runtime.installed_tools(), [])
            manifest.write_text('nginx,redis,unknown\n')
            self.assertEqual(runtime.installed_tools(), ['nginx'])
            manifest.write_text('mysql,php,nginx,phpmyadmin\n')
            (binaries / 'php-fpm').unlink()
            self.assertEqual(runtime.installed_tools(), ['mysql', 'nginx'])

    def test_static_preview_never_serves_php_source(self):
        site = runtime._site(11111, '/worker', '/worker/site', False, 'health', php=False)
        self.assertIn('index index.html;', site)
        self.assertIn(r'location ~* \.(?:php|phtml|phar) { return 404; }', site)
        self.assertIn('try_files $uri $uri/ =404;', site)
        self.assertNotIn('fastcgi_pass', site)
        admin = runtime._site(11111, '/worker', '/worker/admin', True, 'health', php=False)
        self.assertIn('fastcgi_pass unix:/worker/fpm.sock;', admin)

    def test_mysql_verifies_per_environment_durability_before_startup(self):
        with tempfile.TemporaryDirectory() as root, patch.object(runtime, '_directory', side_effect=lambda p: p), \
                patch.object(runtime, '_launch') as launch, patch.object(runtime, '_sql') as sql:
            path = Path(root)
            for profile, expected in (({}, 1), ({'fast_tests': True}, 2), ({'fast_tests': False}, 1)):
                sql.return_value = [f'{expected}\t1']
                runtime._mysql(path, profile, False)
                args = launch.call_args.args[3]
                self.assertIn(f'--innodb-flush-log-at-trx-commit={expected}', args)
                self.assertIn('--innodb-flush-log-at-timeout=1', args)
                self.assertIn('--innodb-buffer-pool-size=64M', args)
                self.assertEqual(sql.call_args.args[0], path)
                self.assertIn('@@GLOBAL.innodb_flush_log_at_trx_commit', sql.call_args.args[1])
                self.assertIn('@@GLOBAL.innodb_flush_log_at_timeout', sql.call_args.args[1])
                self.assertEqual(profile['innodb_flush_log_at_trx_commit'], expected)

            for actual in ([], ['1\t1'], ['2\t2'], ['unexpected']):
                sql.return_value = actual
                with self.assertRaisesRegex(RuntimeError, 'durability'):
                    runtime._mysql(path, {'fast_tests': True}, False)

    def test_worker_names_cannot_expand_mysql_grants(self):
        names = {runtime._db(Path(sid), i) for sid in ('a' * 16, 'b' * 16) for i in range(1, 9)}
        self.assertEqual(len(names), 16)

        for name in names:
            self.assertRegex(name, r'^agents[a-f0-9]{16}w[1-8]$')

        for index in (True, False, 0, '1', 3):
            with self.assertRaises(ValueError):
                runtime._worker({'count': 2}, index)

    def test_loopback_only_and_no_config_served(self):
        for inspector in (True, False):
            config = runtime._site(11111, '/worker', '/worker/site', inspector, 'health')
            self.assertIn('listen 127.0.0.1:11111;', config)
            self.assertIn('root /worker/site;', config)
            self.assertIn('fastcgi_pass unix:/worker/fpm.sock;', config)
            self.assertIn('try_files $uri =404;', config)
            self.assertEqual('$http_sec_fetch_site' in config, inspector)
            self.assertEqual('$http_origin' in config, inspector)
            self.assertNotIn('connection.json', config)

    def test_inspector_keeps_exact_host_origin_and_fetch_checks(self):
        config = runtime._site(11111, '/worker', '/worker/admin', True, 'health')
        self.assertIn('if ($http_host != "127.0.0.1:11111") { return 403; }', config)
        self.assertIn('if ($http_origin !~ ^(http://127[.]0[.]0[.]1:11111)?$) { return 403; }', config)
        self.assertIn('if ($http_sec_fetch_site = cross-site) { return 403; }', config)
        self.assertNotIn('localhost', config)
        self.assertNotIn('preview', config)
        self.assertNotIn('PHP_VALUE', config)

    def test_preview_hosts_use_strict_ports_and_relative_redirects(self):
        for php in (False, True):
            config = runtime._site(11111, '/worker', '/worker/site', False, 'health', php=php)
            self.assertIn('absolute_redirect off;', config)
            self.assertIn('set $preview_name 127.0.0.1;', config)
            self.assertIn('set $preview_port $server_port;', config)
            self.assertIn('if ($http_host != "$preview_name:$preview_port") { return 403; }', config)
            pattern = re.search(r'if \(\$http_host ~ "([^"]+)"\)', config)[1]
            self.assertEqual('preview-wordpress.php' in config, php)

            for host in ('localhost:1024', 'localhost:3000', 'localhost:11111', 'localhost:65535'):
                self.assertEqual(re.match(pattern, host)[1], host.partition(':')[2])

            for host in ('localhost', 'localhost:0', 'localhost:1023', 'localhost:08080', 'localhost:65536',
                         'localhost:90000', 'localhost:1234:5678', 'localhost.example:5555', 'localhost:5678.bad',
                         'other.localhost:1234', '127.0.0.1:11112', '[::1]:11111'):
                self.assertIsNone(re.match(pattern, host), host)

    def test_preview_php_receives_the_validated_browser_origin(self):
        config = runtime._site(11111, '/worker', '/worker/site', False, 'health')
        self.assertIn('fastcgi_param HTTP_HOST $http_host;', config)
        self.assertIn('fastcgi_param SERVER_NAME $preview_name;', config)
        self.assertIn('fastcgi_param SERVER_PORT $preview_port;', config)
        self.assertIn('fastcgi_param AGENTS_PREVIEW_ORIGIN http://$http_host;', config)
        self.assertIn('if (-f /worker/site/wp-settings.php)', config)
        self.assertIn('auto_prepend_file=/worker/preview-wordpress.php', config)
        self.assertIn('fastcgi_param PHP_VALUE $preview_php if_not_empty;', config)

        for header in ('FORWARDED', 'X_FORWARDED_HOST', 'X_FORWARDED_PORT', 'X_FORWARDED_PROTO'):
            self.assertIn(f'fastcgi_param HTTP_{header} "";', config)

    def test_redis_is_an_evicting_bounded_cache(self):
        with patch.object(runtime, '_launch') as launch, patch.object(Path, 'unlink'):
            runtime._redis(Path('/example'), {}, 2)
        args = launch.call_args.args[3]
        self.assertEqual(args[args.index('--maxmemory') + 1], '64mb')
        self.assertEqual(args[args.index('--maxmemory-policy') + 1], 'allkeys-lru')

    def test_phpmyadmin_gets_no_worker_config(self):
        pool = runtime._pool('/worker', 1)
        admin = runtime._pool('/worker/inspect', 1, inspect=True)
        self.assertIn('env[AGENTS_CONNECTION] = /worker/connection.json', pool)
        self.assertNotIn('AGENTS_CONNECTION', admin)
        self.assertIn('env[AGENTS_PMA_CONFIG] = /worker/inspect', admin)
        self.assertNotIn('AGENTS_PMA_CONFIG', pool)
        self.assertIn('env[ASS_CONNECTION] = /worker/connection.json', pool)
        self.assertNotIn('ASS_CONNECTION', admin)
        self.assertIn('env[ASS_PMA_CONFIG] = /worker/inspect', admin)

        for config in (pool, admin):
            self.assertIn('clear_env = yes', config)
            self.assertIn('listen.mode = 0600', config)
            self.assertIn('pm = ondemand', config)

    def test_old_boot_and_reused_pid_never_signalled(self):
        record = {'pid': 7654, 'tick': 123, 'boot': 'old'}
        state = {'processes': {'mysql': record, 'http': record}}

        with patch.object(runtime, '_boot', return_value='new'), patch.object(runtime, '_identity') as identity, \
                patch.object(os, 'pidfd_open', create=True) as acquire:
            runtime._end(Path('/example'), state, 'mysql')
            identity.assert_not_called()
            record['boot'] = 'new'
            identity.return_value = 456
            runtime._end(Path('/example'), state, 'http')
            acquire.assert_not_called()
            self.assertEqual(state['processes'], {})

    def test_unavailable_daemon_is_not_running(self):
        state = {'count': 1, 'ready': True, 'preview': True, 'redis': True,
                 'processes': {'mysql': True, 'http': True, 'redis1': True, 'php-fpm': True}}

        with patch.object(Path, 'is_socket', return_value=True), \
                patch.object(runtime, '_alive', side_effect=lambda path, record: bool(record)):
            self.assertTrue(runtime._running(Path('/fixture'), state))

            for name in state['processes']:
                state['processes'][name] = False
                self.assertFalse(runtime._running(Path('/fixture'), state))
                state['processes'][name] = True


@unittest.skipUnless(sys.platform.startswith('linux'), 'Private Linux directories and sockets')
class PrivateStorageTests(unittest.TestCase):
    def setUp(self):
        area = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(area.cleanup)
        self.path = runtime._session(Path(area.name) / ('a' * 16))
        self.state = {'id': self.path.name, 'count': 2, 'redis': True, 'processes': {}, 'db_prefix': 'agents',
                      'inspectors': {}, 'counters': None, 'activity': 1.0, 'ready': False}

    def test_private_paths_no_aliases_or_injected_config(self):
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o700)
        alias = self.path.with_name('b' * 16)
        alias.symlink_to(self.path, target_is_directory=True)

        for path in (alias, self.path.with_name('untrusted'), self.path / 'x; y' / ('a' * 16)):
            with self.assertRaises(ValueError):
                runtime._session(path)
        self.path.chmod(0o755)
        with self.assertRaises(ValueError):
            runtime._session(self.path)

    def test_all_selections_start_only_requested_servers_and_report_activity(self):
        def launch(path, state, name, *args):
            state['processes'][name] = {'boot': 'fixture'}

        def sql(path, query, **kwargs):
            if query.startswith('SELECT @@GLOBAL.'):
                return ['1\t1']
            return []

        with patch.object(runtime, '_launch', side_effect=launch), patch.object(Path, 'is_socket', return_value=True), \
                patch.object(runtime, '_alive', side_effect=lambda path, record: bool(record)), \
                patch.object(runtime, '_sql', side_effect=sql) as queries, \
                patch.object(runtime, '_redis_query', return_value=b''), \
                patch.object(runtime, '_port', return_value=8000), \
                patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)):
            for n, (mysql, php, preview, redis) in enumerate(product((False, True), repeat=4)):
                path = self.path.with_name(f'{n:016x}')
                queries.reset_mock()
                if not n:
                    with self.assertRaisesRegex(ValueError, 'at least one'):
                        runtime.start(path, mysql=False, php=False)
                    continue
                result = runtime.start(path, mysql=mysql, php=php, preview=preview, redis=redis)
                self.assertTrue(result['running'])
                self.assertGreater(runtime.activity(path), 0)
                worker = result['workers'][0]
                self.assertEqual(bool(worker['database']), mysql)
                self.assertEqual(bool(worker['preview']), preview)
                connection = json.loads(Path(worker['config']).read_text())
                self.assertEqual('password' in connection, mysql)
                self.assertEqual(bool(connection['php_fpm']), php)
                self.assertEqual(bool(connection['redis']), redis)
                expected = {key for key, enabled in [('mysql', mysql), ('php-fpm', php),
                                                     ('http', preview), ('redis1', redis)] if enabled}
                state = runtime._read(path)
                self.assertEqual(set(state['processes']), expected)
                for name in expected:
                    reduced = dict(state, processes={k: v for k, v in state['processes'].items() if k != name})
                    self.assertFalse(runtime._running(path, reduced))
                if not mysql:
                    with self.assertRaisesRegex(ValueError, 'no database'):
                        runtime.inspect_db(path, 1)
                    with self.assertRaisesRegex(ValueError, 'no database'):
                        runtime.export_db(path, 1, path / 'export.sql')
                    queries.assert_not_called()
                with self.assertRaisesRegex(ValueError, 'different service options|at least one'):
                    runtime.start(path, mysql=not mysql, php=php, preview=preview, redis=redis)

    def test_mysql_and_redis_have_no_tcp_listener(self):
        with patch.object(runtime, '_launch') as launch, patch.object(runtime, '_sql', return_value=['1\t1']):
            runtime._mysql(self.path, self.state, False)
            args = launch.call_args.args[3]
            self.assertIn('--skip-networking', args)
            self.assertIn('--mysqlx=OFF', args)
            self.assertIn('--local-infile=OFF', args)
            self.assertIn('--secure-file-priv=NULL', args)
            runtime._redis(self.path, self.state, 1)
            args = launch.call_args.args[3]
            self.assertEqual(args[args.index('--port') + 1], '0')
            self.assertEqual(args[args.index('--unixsocket') + 1], str(self.path / '1/redis.sock'))

    def test_runtime_cannot_change_storage_on_restart(self):
        self.state.update(preview=True, initialized=True, fast_tests=True)
        runtime._save(self.path, self.state)
        with patch.object(runtime, '_launch') as launch:
            with self.assertRaisesRegex(ValueError, 'different service options'):
                runtime.start(self.path, workers=2, preview=True, redis=True)
            with self.assertRaisesRegex(ValueError, 'Invalid fast test'):
                runtime.start(self.path, workers=2, preview=True, redis=True, fast_tests=1)
            del self.state['fast_tests']
            runtime._save(self.path, self.state)
            with self.assertRaisesRegex(ValueError, 'different service options'):
                runtime.start(self.path, workers=2, preview=True, redis=True, fast_tests=True)
            launch.assert_not_called()

    def test_credentials_and_grants_are_per_worker_and_stable(self):
        configs = []

        with patch.object(runtime, '_sql') as sql:
            for index in (1, 2):
                config = runtime._connection(self.path, index, self.state, True)
                configs.append(config)
                statement = sql.call_args.args[1]
                db = config['database']
                self.assertIn(f"GRANT ALL ON {db}.* TO '{db}'@'localhost'", statement)
                self.assertNotIn('ON *.*', statement)
                target = self.path / str(index) / 'connection.json'
                runtime._write(target, json.dumps(config))
                self.assertEqual(target.stat().st_mode & 0o777, 0o600)
                sql.return_value = [db]
                self.assertEqual(runtime._connection(self.path, index, self.state, False), config)
            self.assertEqual(sql.call_count, 4)

        for key in ('user', 'database', 'password', 'redis', 'php_fpm', 'site'):
            self.assertNotEqual(configs[0][key], configs[1][key])

    def test_resume_validates_the_worker_login_and_database(self):
        with patch.object(runtime, '_sql'):
            config = runtime._connection(self.path, 1, self.state, True)
        runtime._write(self.path / '1/connection.json', json.dumps(config))
        credentials = []

        def mysql(args, **options):
            login = Path(args[1].split('=', 1)[1])
            self.assertEqual(login.stat().st_mode & 0o777, 0o600)
            self.assertNotIn(config['password'], ' '.join(args))
            self.assertIn(f"user={config['user']}\n", login.read_text())
            self.assertIn(f"database={config['database']}\n", login.read_text())
            self.assertEqual(options['input'], 'SELECT DATABASE();')
            credentials.append(login)
            return subprocess.CompletedProcess(args, 0, stdout='wrong_database\n')

        with patch.object(subprocess, 'run', side_effect=mysql), self.assertRaises(RuntimeError):
            runtime._connection(self.path, 1, self.state, False)
        self.assertFalse(credentials[0].exists())

    def test_failed_start_rolls_back_partial_processes(self):
        def mysql(path, state, fresh):
            state['processes']['mysql'] = {'boot': 'prior'}

        with patch.object(runtime, '_mysql', side_effect=mysql), \
                patch.object(runtime, '_connection', side_effect=RuntimeError('simulated failure')):
            with self.assertRaisesRegex(RuntimeError, 'simulated failure'):
                runtime.start(self.path)
        self.assertFalse(runtime.status(self.path)['running'])
        self.assertFalse(runtime._read(self.path)['processes'])

    def test_inspector_is_read_only_scoped_and_expires(self):
        runtime._directory(self.path / '1')
        runtime._save(self.path, self.state)

        with patch.object(runtime, '_running', return_value=True), patch.object(runtime, '_sql') as sql, \
                patch.object(runtime, '_fpm'), patch.object(runtime, '_http', return_value={1: 'http://127.0.0.1:80/'}), \
                patch.object(runtime.time, 'time', return_value=100), patch.object(runtime, '_redis_query', return_value=b''):
            login = runtime.inspect_db(self.path, 1)
            self.assertEqual(login['user'], f'viewagents{self.path.name}w1')
            query = sql.call_args.args[1]
            self.assertIn(f"GRANT SELECT, SHOW VIEW ON {runtime._db(self.path, 1)}.*", query)
            self.assertNotIn('GRANT ALL', query)
            config = (self.path / '1/inspect/config.inc.php').read_text()
            self.assertIn("'AllowRoot' => false", config)
            self.assertIn("'auth_type' => 'http'", config)
            self.assertIn(f"allow {login['user']} from 127.0.0.1", config)
            self.assertNotIn(login['password'], config + login['url'] + (self.path / 'runtime.json').read_text())
            state = runtime._read(self.path)
            self.assertEqual(state['inspectors']['1'], 700)
            state['processes']['mysql'] = True
            runtime._save(self.path, state)

            with patch.object(runtime.time, 'time', return_value=701), \
                    patch.object(runtime, '_alive', side_effect=lambda path, record: bool(record)):
                runtime.activity(self.path)
            sql.assert_any_call(self.path, f"DROP USER IF EXISTS '{login['user']}'@'localhost';")
            self.assertEqual(runtime._read(self.path)['inspectors'], {})

    def test_existing_database_logins_inspection_and_exports_keep_the_original_prefix(self):
        del self.state['db_prefix']
        self.state.update(preview=False, urls={})
        runtime._save(self.path, self.state)
        state = runtime._read(self.path)
        db = f'ass{self.path.name}w2'
        with patch.object(runtime, '_running', return_value=True), patch.object(runtime, '_sql') as sql, \
                patch.object(runtime, '_fpm'), patch.object(runtime, '_http', return_value={2: 'http://127.0.0.1:80/'}):
            root = runtime._directory(self.path / '2')
            target = root / 'connection.json'
            target.write_text(json.dumps({'password': '0' * 48}))
            sql.return_value = [db]
            config = runtime._connection(self.path, 2, state, False)
            self.assertEqual((config['database'], config['user']), (db, db))
            sql.return_value = []
            self.assertEqual(runtime.status(self.path)['workers'][1]['database'], db)
            login = runtime.inspect_db(self.path, 2)
            self.assertEqual(login['user'], 'view' + db)
            self.assertIn(f"ON {db}.* TO 'view{db}'", sql.call_args.args[1])
            with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)) as dump, \
                    self.assertRaises(RuntimeError):
                runtime.export_db(self.path, 2, self.path / 'export.sql')
            self.assertEqual(dump.call_args.args[0][-1], db)

    def test_inspector_usage_and_closure_keep_unrelated_processes(self):
        self.state.update(preview=False, php=False, redis=False, urls={}, ready=True, inspectors={'2': 700},
                          processes={'mysql': True, 'inspect-fpm2': True, 'inspect-http2': True})
        runtime._save(self.path, self.state)
        options = (self.path, 2, True, False, False, False, 'agents')

        def end(path, state, name):
            state['processes'].pop(name)

        with patch.object(runtime, '_alive', side_effect=lambda path, record: bool(record)), \
                patch.object(Path, 'is_socket', return_value=True), patch.object(runtime, '_end', side_effect=end), \
                patch.object(runtime, '_sql', return_value=[]) as sql:
            self.assertEqual(runtime.removal_usage(*options), (True, True))
            self.assertEqual([w['inspector'] for w in runtime.status(self.path)['workers']], [False, True])
            runtime.close_inspectors(self.path)
            sql.assert_any_call(self.path, f"DROP USER IF EXISTS 'viewagents{self.path.name}w2'@'localhost';")
            self.assertEqual(runtime.removal_usage(*options), (True, False))
            self.assertEqual(runtime._read(self.path)['processes'], {'mysql': True})
            self.assertTrue(runtime.status(self.path)['running'])
            with self.assertRaises(ValueError):
                runtime.removal_usage(*options[:-1], 'ass')
            self.state['inspectors']['3'] = 9999
            runtime._save(self.path, self.state)
            with self.assertRaises(ValueError):
                runtime.removal_usage(*options)

    def test_observer_select_does_not_prevent_idle_cleanup(self):
        runtime._save(self.path, self.state)

        with patch.object(runtime, '_running', return_value=True), patch.object(runtime, '_sql') as sql, \
                patch.object(runtime, '_redis_query', return_value=b'') as redis:
            for total in (6, 7, 8):
                sql.return_value = [f'Com_select\t{total}', 'Com_insert\t0', 'Com_select\t1']
                self.assertEqual(runtime.activity(self.path), 1.0)
            sql.return_value = ['Com_select\t10', 'Com_insert\t0', 'Com_select\t1']
            with patch.object(runtime.time, 'time', return_value=10):
                self.assertEqual(runtime.activity(self.path), 10.0)
            sql.return_value = ['Com_select\t11', 'Com_insert\t0', 'Com_select\t1']
            redis.return_value = b'cmdstat_get:calls=1'
            with patch.object(runtime.time, 'time', return_value=20):
                self.assertEqual(runtime.activity(self.path), 20.0)

    def test_export_never_overwrites_or_keeps_partial_dump(self):
        target = self.path / 'export.sql'
        target.write_text('existing')
        with patch.object(runtime, '_require_running', return_value=self.state), \
                patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 1)) as run:
            with self.assertRaises(FileExistsError):
                runtime.export_db(self.path, 1, target)
            run.assert_not_called()
            self.assertEqual(target.read_text(), 'existing')
            target.unlink()

            with self.assertRaises(RuntimeError):
                runtime.export_db(self.path, 1, target)
            self.assertFalse(target.exists())


if __name__ == '__main__':
    unittest.main()
