"""Exercise the private service installer with inert files and no downloads."""

import contextlib
import hashlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[1] / 'guest/install-services.sh'
SOURCE = SCRIPT.read_text(encoding='utf-8').split("<<'AGENTS_SERVICES'\n", 1)[1].split('\nAGENTS_SERVICES')[0]


class ServiceInstallerTests(unittest.TestCase):
    def setUp(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        self.root = Path(area.name)
        self.installer = {'__name__': 'fixture'}
        exec(compile(SOURCE, str(SCRIPT), 'exec'), self.installer)
        self.payload = b'inert package'
        self.checksum = hashlib.sha256(self.payload).hexdigest()
        self.urls = ('https://snapshot.example.invalid/package', 'https://mirror.example.invalid/package')

    def fetch(self, download):
        with patch.dict(self.installer, download=download):
            return self.installer['fetch'](self.root, self.checksum, self.urls)

    def test_pins_cover_the_stack_and_mirrors_use_the_same_artifact(self):
        sources = list(self.installer['sources'](self.installer['TOOLS']))
        self.assertEqual(len(sources), len({checksum for checksum, _ in sources}))
        names = set()
        for checksum, urls in sources:
            self.assertRegex(checksum, r'^[0-9a-f]{64}$')
            self.assertTrue(all(url.startswith('https://') for url in urls))
            if checksum == self.installer['PMA_DIGEST']:
                self.assertEqual(urls, (self.installer['PMA_URL'],))
                continue
            self.assertEqual(len(urls), 2)
            path = urls[0].removeprefix(self.installer['SNAPSHOT'])
            self.assertRegex(path, r'^pool/(main|universe)/.+_(amd64|all)\.deb$')
            self.assertEqual(urls[1], self.installer['MIRROR'] + path)
            names.add(Path(path).name.split('_')[0])

        self.assertTrue({
            'nginx', 'php8.3-cli', 'php8.3-fpm', 'php8.3-opcache', 'php8.3-mysql',
            'php8.3-redis', 'mysql-server-core-8.0', 'mysql-client-8.0', 'mysql-client-core-8.0',
            'redis-server', 'redis-tools',
        }.issubset(names))
        self.assertEqual(sources[-1][0], self.installer['PMA_DIGEST'])
        self.assertEqual(len(sources), len(self.installer['PACKAGES'].strip().splitlines()) + 1)

    def test_require_an_explicit_first_choice_and_reject_unknown_tools(self):
        parse = self.installer['parse_tools']
        for value in ('', ' ', 'php,other', 'Redis', 'mysql,', 'mysql;php', 'all'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                parse(value)
        self.assertEqual(parse('redis,nginx,redis'), ('nginx', 'redis'))
        self.assertEqual(parse('', ('redis',)), ('redis',))
        self.assertEqual(parse('phpmyadmin'), ('mysql', 'php', 'nginx', 'phpmyadmin'))
        self.assertEqual(parse('phpmyadmin', ('redis',)), self.installer['TOOLS'])

    def test_component_downloads_and_startup_checks_are_independent(self):
        expected = {
            'nginx': ({'nginx', 'nginx-common'}, {'nginx'}),
            'redis': ({'redis-server', 'redis-tools', 'liblzf1', 'libjemalloc2', 'libatomic1'},
                      {'redis-server', 'redis-cli'}),
            'php': ({'php8.3-cli', 'php8.3-fpm', 'libgd3', 'libicu74'}, {'php', 'php-fpm'}),
            'mysql': ({'mysql-client-8.0', 'mysql-server-core-8.0', 'libicu74', 'libnuma1'},
                      {'mysql', 'mysqld', 'mysqldump'}),
        }
        for name, (packages, probes) in expected.items():
            with self.subTest(tool=name):
                selected = self.installer['parse_tools'](name)
                urls = [urls[0] for _, urls in self.installer['sources'](selected)]
                self.assertNotIn(self.installer['PMA_URL'], urls)
                names = {Path(url).name.split('_')[0] for url in urls}
                self.assertTrue(packages.issubset(names))
                for other, (dependencies, _) in expected.items():
                    if other != name:
                        self.assertTrue(names.isdisjoint(dependencies - {'libicu74'}))
                self.assertEqual({entry[0] for entry in self.installer['programs'](selected)}, probes)
        with patch.dict(self.installer, fetch=lambda cache, checksum, urls: urls[0]), \
                patch.object(subprocess, 'run') as run:
            self.installer['unpack'](self.root, self.root, ('nginx',))
        self.assertEqual(run.call_count, 2)
        self.assertTrue(all(call.args[0][:2] == ['dpkg-deb', '--extract'] for call in run.call_args_list))

    def test_verified_cache_reused_and_corruption_repaired(self):
        attempts = []

        def download(url, output):
            attempts.append(url)
            output.write_bytes(self.payload)

        path = self.fetch(download)
        self.assertEqual(path, self.fetch(self.fail))
        path.write_bytes(b'changed')
        self.assertEqual(self.fetch(download).read_bytes(), self.payload)
        self.assertEqual(attempts, [self.urls[0]] * 2)

    def test_unavailable_snapshot_retries_cleanly_and_still_verifies_mirror(self):
        def interrupted(url, output):
            if url == self.urls[0]:
                output.write_bytes(b'partial')
                raise subprocess.CalledProcessError(28, 'fixture')
            self.assertFalse(output.exists())
            output.write_bytes(b'wrong')

        with self.assertRaisesRegex(ValueError, 'Checksum mismatch'):
            self.fetch(interrupted)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_bad_primary_digest_fails_closed(self):
        def changed(url, output):
            self.assertEqual(url, self.urls[0])
            output.write_bytes(b'not the pinned package')

        with self.assertRaisesRegex(ValueError, 'Checksum mismatch'):
            self.fetch(changed)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_missing_php_modules_block_activation_even_on_zero_exit(self):
        result = subprocess.CompletedProcess('fixture', 0, stdout='not loaded\n')
        with patch.object(os, 'geteuid', return_value=0, create=True), \
                patch.object(subprocess, 'run', return_value=result) as run:
            with self.assertRaisesRegex(RuntimeError, 'module check failed'):
                self.installer['verify'](self.root, ('php',))
        self.assertEqual(run.call_args.args[0][:4], ['/usr/sbin/runuser', '-u', 'agent', '--'])

    def test_php_cli_requires_each_database_and_xml_module(self):
        modules = {'mysqli', 'pdo_mysql', 'dom', 'xml', 'redis', 'mbstring', 'zip', 'Zend OPcache'}
        result = subprocess.CompletedProcess('fixture', 0, stdout='\n'.join(modules))
        with patch.object(os, 'geteuid', return_value=1000, create=True), \
                patch.object(subprocess, 'run', return_value=result):
            self.installer['verify'](self.root, ('php',))
            for name in ('mysqli', 'pdo_mysql', 'dom', 'xml'):
                result.stdout = '\n'.join(modules - {name})
                with self.subTest(missing=name), self.assertRaisesRegex(RuntimeError, 'module check failed'):
                    self.installer['verify'](self.root, ('php',))

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux executable modes and symlinks.')
    def test_agent_owned_bin_uses_trusted_parent_without_changing_permissions(self):
        import pwd
        from types import SimpleNamespace
        directory = self.root / 'bin'
        directory.mkdir(mode=0o755)
        command = directory / 'agents-php'
        before = directory.stat()
        real_stat = Path.lstat
        agent = before.st_uid + 1

        def ownership(path):
            if path == directory:
                return SimpleNamespace(st_uid=agent, st_mode=before.st_mode)
            return real_stat(path)

        with patch.object(Path, 'lstat', ownership), patch.object(pwd, 'getpwnam') as lookup:
            lookup.return_value.pw_uid = agent
            self.assertEqual(self.installer['launcher_stage'](directory), self.root)
            self.installer['install_php'](self.root / 'php', command)
            self.installer['install_php'](self.root / 'php', command)
            lookup.return_value.pw_uid = agent + 1
            with self.assertRaises(ValueError):
                self.installer['launcher_stage'](directory)
            lookup.return_value.pw_uid = agent
            self.root.chmod(0o777)
            with self.assertRaises(ValueError):
                self.installer['launcher_stage'](directory)
        self.assertTrue(command.is_file())
        self.assertEqual(before.st_mode, directory.stat().st_mode)
        self.assertEqual(before.st_uid, directory.stat().st_uid)

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux executable modes and symlinks.')
    def test_php_command_passes_arguments_and_follows_active_runtime(self):
        command = self.root / 'bin/agents-php'
        current = self.root / "agent's tools"
        publish = self.installer['install_php']
        for generation in ('first', 'second'):
            directory = self.root / generation
            directory.mkdir()
            php = directory / 'php'
            php.write_text('#!/bin/sh\npwd\nprintf "%s\\n" ' + generation + ' "$@"\ncat\nexit 12\n')
            php.chmod(0o755)
            current.unlink(missing_ok=True)
            current.symlink_to(directory)
            if generation == 'first':
                publish(current / 'php', command)
                command.chmod(0o644)
                publish(current / 'php', command)
                publish(current / 'php', command)
            args = ['-r', 'echo $argv[1];', '--', 'sample file.php', '*', '']
            result = subprocess.run([command, *args], input='stdin\n', text=True, cwd=self.root,
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 12)
            self.assertEqual(result.stderr, '')
            self.assertEqual(result.stdout.splitlines(), [str(self.root.resolve()), generation, *args, 'stdin'])

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux ownership and symlinks.')
    def test_php_command_never_overwrites_an_unrelated_file_or_link(self):
        command = self.root / 'agents-php'
        target = self.root / 'php'
        target.write_text('existing command')
        command.write_text('unrelated')
        with self.assertRaises(FileExistsError):
            self.installer['install_php'](target, command)
        self.assertEqual(command.read_text(), 'unrelated')
        command.unlink()
        command.symlink_to(target)
        with self.assertRaises(FileExistsError):
            self.installer['install_php'](target, command)
        self.assertTrue(command.is_symlink())
        self.assertEqual(target.read_text(), 'existing command')

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux symlinks, modes and flock.')
    def test_atomic_activation_repair_and_failure_preserve_previous_generation(self):
        base = self.root / 'base'
        cache = self.root / 'cache'
        current = base / 'current'
        installs = []
        checks = []

        def unpack(target_cache, directory, tools):
            self.assertEqual(target_cache, cache)
            installs.append(tools)
            (directory / 'fixture').write_bytes(self.payload)

        def verify(directory, tools):
            checks.append(directory.resolve())
            self.assertEqual((directory / 'fixture').read_bytes(), self.payload)
            self.assertEqual((directory / '.tools').read_text(), ','.join(tools) + '\n')

        command = self.root / 'bin/agents-php'
        with patch.dict(self.installer, unpack=unpack, prepare=lambda path, tools: None, verify=verify), \
                contextlib.redirect_stdout(io.StringIO()):
            install = self.installer['install']
            with self.assertRaises(ValueError):
                install(base, cache, '', command)
            self.assertFalse(installs)
            install(base, cache, 'nginx', command)
            initial = current.resolve()
            install(base, cache, '', command)
            self.assertEqual(installs, [('nginx',)])
            self.assertFalse(command.exists())
            self.assertEqual(len(checks), 2)
            self.assertEqual(checks[-1], initial)

            (initial / 'fixture').write_bytes(b'damaged')
            install(base, cache, '', command)
            self.assertNotEqual(initial, current.resolve())
            self.assertEqual((current / 'fixture').read_bytes(), self.payload)
            self.assertTrue(initial.is_dir())

            install(base, cache, 'php', command)
            self.assertEqual(installs[-1], ('php', 'nginx'))
            self.assertTrue(command.is_file())
            command.unlink()
            install(base, cache, '', command)
            self.assertTrue(command.is_file())
            self.assertEqual(len(installs), 3)
            (current / '.tools').unlink()
            install(base, cache, '', command)
            self.assertEqual((current / '.tools').read_text(), 'php,nginx\n')

            previous = current.resolve()
            self.installer['verify'] = lambda path, tools: self.fail('simulated startup failure')
            with self.assertRaisesRegex(AssertionError, 'simulated startup failure'):
                install(base, cache, 'redis', command)
            self.assertEqual(previous, current.resolve())
            self.assertEqual((current / 'fixture').read_bytes(), self.payload)
            self.assertEqual((current / '.tools').read_text(), 'php,nginx\n')

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux symlinks, modes and flock.')
    def test_upgrade_an_unmarked_bundle_without_losing_tools(self):
        base = self.root / 'base'
        previous = base / 'runtime-0123456789abcdef-12345678'
        previous.mkdir(parents=True)
        current = base / 'current'
        current.symlink_to(previous.name)
        command = self.root / 'bin/agents-php'
        with patch.dict(self.installer, unpack=lambda *args: None, prepare=lambda *args: None,
                        verify=lambda *args: None), contextlib.redirect_stdout(io.StringIO()):
            updated = self.installer['install'](base, self.root / 'cache', '', command)
        self.assertTrue(previous.is_dir())
        self.assertTrue(command.is_file())
        self.assertEqual(updated, self.installer['TOOLS'])
        self.assertEqual((current / '.tools').read_text(), 'mysql,php,nginx,redis,phpmyadmin\n')
        current.unlink()
        current.symlink_to('../' + previous.name)
        with self.assertRaises(ValueError):
            self.installer['installed_tools'](current)

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux ownership, symlinks and directory locks.')
    def test_selective_removal_stages_then_rechecks_and_supports_empty_selection(self):
        import fcntl
        base = self.root / 'base'
        cache = self.root / 'cache'
        php = self.root / 'bin/agents-php'
        current = base / 'current'
        sequence = []
        confirmed = 'abc0123456789def'

        def preflight(stage, removed, approvals):
            # The installer must keep new sessions out between preflight and publication.
            fd = os.open(base, os.O_DIRECTORY)
            try:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
            finally:
                os.close(fd)
            self.assertEqual(stage, self.root)
            self.assertTrue(current.is_symlink())
            sequence.append((removed, approvals))
            if approvals != confirmed:
                raise RuntimeError('Refresh and confirm the current users.')

        with patch.dict(self.installer, prepare=lambda *args: None, unpack=lambda *args: None,
                        stop_dependents=preflight, verify=lambda path, tools: sequence.append(tools)), \
                contextlib.redirect_stdout(io.StringIO()):
            install = self.installer['install']
            install(base, cache, 'php,redis', php)
            self.assertTrue(php.is_file())
            old = current.resolve()
            legacy = php.with_name('ass-php')
            legacy.write_text('other software')
            sequence.clear()
            with self.assertRaisesRegex(RuntimeError, 'Refresh'):
                install(base, cache, 'redis', php, remove='php', stage=self.root)
            self.assertEqual(sequence, [('redis',), ('php', '-')])
            self.assertEqual(current.resolve(), old)
            self.assertTrue(php.is_file())
            self.assertEqual(install(base, cache, 'redis', php, remove='php', confirmed=confirmed,
                                     stage=self.root), ('redis',))
            self.assertFalse(php.exists())
            self.assertEqual(legacy.read_text(), 'other software')
            self.assertEqual(self.installer['installed_tools'](current), ('redis',))
            self.assertEqual(install(base, cache, '', php, remove='redis', confirmed=confirmed,
                                     stage=self.root), ())
            self.assertEqual(self.installer['installed_tools'](current), ())
            self.assertEqual((current / '.tools').read_text().strip(), '')
            self.assertEqual(install(base, cache, '', php), ())
            self.assertEqual(install(base, cache, 'php', php), ('php',))
            self.assertTrue(php.is_file())

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux symlinks.')
    def test_uninstall_rejects_stale_requests_and_unselected_dependency_changes(self):
        link = self.root / 'current'
        link.symlink_to('runtime-0123456789abcdef-mysql,php,nginx,phpmyadmin-01234567')
        change = self.installer['change_selection']
        for target, removed in [('php,nginx,phpmyadmin', 'mysql'), ('php,nginx', 'redis'),
                                ('mysql,php', 'phpmyadmin'), ('mysql,php,nginx', 'php')]:
            with self.subTest(target=target), self.assertRaises(ValueError):
                change(link, target, removed)
        self.assertEqual(change(link, 'mysql,redis', 'php,nginx,phpmyadmin'), ('mysql', 'redis'))

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux directories.')
    def test_only_agent_receives_stop_request(self):
        with patch.object(subprocess, 'run') as command:
            stop = self.installer['stop_dependents']
            with self.assertRaises(ValueError):
                stop(self.root, 'mysql', 'unconfirmed')
            command.assert_not_called()
            stop(self.root, 'mysql', '-')
            args, kwargs = command.call_args
            self.assertEqual(args[0][:6], ['/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/python3', '-IB'])
            self.assertEqual(args[0][-3:], ['_remove_tools', 'mysql', '-'])
            self.assertTrue(kwargs['check'])
            self.assertEqual(kwargs['stdin'], subprocess.DEVNULL)

    @unittest.skipUnless(os.name == 'posix', 'Needs Linux ownership and permissions.')
    def test_rejects_writable_or_redirected_installation_directories(self):
        folder = self.root / 'folder'
        folder.mkdir()
        link = self.root / 'link'
        link.symlink_to(folder)
        with self.assertRaises(ValueError):
            self.installer['private_directory'](link)
        folder.chmod(0o777)
        with self.assertRaises(ValueError):
            self.installer['private_directory'](folder)


if __name__ == '__main__':
    unittest.main()
