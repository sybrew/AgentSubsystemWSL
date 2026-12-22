"""Fixture-only checks for the Linux editor-profile preflight. Run as an unprivileged user."""

import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


@unittest.skipUnless(
    os.name == 'posix' and getattr(os, 'getuid', lambda: 0)() != 0,
    'requires an unprivileged Linux user for directory permission checks',
)
class ProfileTests(unittest.TestCase):
    def setUp(self):
        test = Path(__file__).resolve().parents[1] / 'guest' / 'app-inventory.py'
        self.check = runpy.run_path(str(test))['check_editor_profile']
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)

    def test_missing_directories_not_created(self):
        self.check('grok-build', self.home)
        self.assertEqual(list(self.home.iterdir()), [])

    def test_unwritable_parent(self):
        config = self.home / '.config'
        config.mkdir()
        config.chmod(0o555)
        self.addCleanup(config.chmod, 0o700)

        with self.assertRaises(RuntimeError) as failure:
            self.check('grok-build', self.home)
        self.assertIn(str(config), str(failure.exception))
        self.assertIn('Setup.cmd -Repair', str(failure.exception))
        self.assertEqual(list(config.iterdir()), [])

    def test_each_existing_editor_profile_is_checked(self):
        config = self.home / 'custom-xdg'

        for command, app in (('grok-build', 'Cursor'), ('antigravity', 'Antigravity IDE')):
            directory = config / app / 'User'
            directory.mkdir(parents=True)
            settings = directory / 'settings.json'
            settings.write_bytes(b'existing settings\n')
            directory.chmod(0o555)

            try:
                with self.subTest(app=app), self.assertRaises(RuntimeError) as failure:
                    self.check(command, self.home, config)
                self.assertIn(str(directory), str(failure.exception))
            finally:
                directory.chmod(0o700)
            self.check(command, self.home, config)
            self.assertEqual(settings.read_bytes(), b'existing settings\n')
        self.assertFalse((self.home / '.config').exists())

    def test_rejects_an_existing_file_or_redirected_directory(self):
        config = self.home / '.config'
        config.write_bytes(b'fixture')

        with self.assertRaisesRegex(RuntimeError, 'needs a directory'):
            self.check('grok-build', self.home)
        config.unlink()
        config.symlink_to(self.home, target_is_directory=True)

        with self.assertRaisesRegex(RuntimeError, 'redirected editor directory'):
            self.check('grok-build', self.home)


@unittest.skipUnless(os.name == 'posix', 'requires Linux executable permissions')
class ClaudeInventoryTests(unittest.TestCase):
    def setUp(self):
        source = Path(__file__).resolve().parents[1] / 'guest' / 'app-inventory.py'
        self.inventory = runpy.run_path(str(source))['inventory']
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.local_bin = self.home / '.local' / 'bin'
        self.local_bin.mkdir(parents=True)
        self.system_bin = self.home / 'system-bin'
        self.system_bin.mkdir()
        path = patch.dict(os.environ, {'PATH': str(self.system_bin)})
        path.start()
        self.addCleanup(path.stop)

    def test_missing_and_nonexecutable_claude(self):
        self.assertEqual(self.inventory(['claude'], self.home)['available'], [])
        binary = self.local_bin / 'claude'
        binary.write_bytes(b'fixture')
        binary.chmod(0o600)
        self.assertEqual(self.inventory(['claude'], self.home)['available'], [])

    def test_native_install_found_without_changing_other_apps(self):
        for name in ('claude', 'other-app'):
            binary = self.local_bin / name
            binary.touch()
            binary.chmod(0o700)
        self.assertEqual(
            self.inventory(['claude', 'other-app'], self.home)['available'], ['claude']
        )

    def test_claude_on_system_path(self):
        binary = self.system_bin / 'claude'
        binary.touch()
        binary.chmod(0o700)
        self.assertEqual(self.inventory(['claude'], self.home)['available'], ['claude'])

    def test_inventory_recognizes_each_old_helper_without_executing_it(self):
        paths = tuple(self.home / name for name in ('entry', 'core', 'gate'))

        with patch.dict(self.inventory.__globals__, GIT_GATE_PATHS=paths):
            self.assertFalse(self.inventory([], self.home)['legacyGitGate'])
            revision = paths[-1].with_suffix('.revision')
            revision.write_text('2\n')
            self.assertFalse(self.inventory([], self.home)['legacyGitGate'], 'A revision alone is not a gate.')

            for path in paths:
                path.write_bytes(b'disposable fixture')
                path.chmod(0o755)
            self.assertTrue(self.inventory([], self.home)['legacyGitGate'])
            revision.unlink()
            self.assertTrue(self.inventory([], self.home)['legacyGitGate'])
            revision.write_text('3\n')
            self.assertTrue(self.inventory([], self.home)['legacyGitGate'])
            revision.write_text('4\n')
            self.assertFalse(self.inventory([], self.home)['legacyGitGate'])

            for path in paths:
                for mode in (0o4755, 0o2755):
                    with self.subTest(path=path, mode=oct(mode)):
                        path.chmod(mode)
                        self.assertTrue(self.inventory([], self.home)['legacyGitGate'])
                        path.chmod(0o755)
                        self.assertFalse(self.inventory([], self.home)['legacyGitGate'])


@unittest.skipUnless(os.name == 'posix', 'requires the Linux launcher shell')
class ExplorerWorkspaceTests(unittest.TestCase):
    def test_only_the_deferred_workspace_is_blocked(self):
        source = (Path(__file__).resolve().parents[1] / 'guest/provision-guest.sh').read_text()
        launcher = source.split("<<'LAUNCH'\n", 1)[1].split('\nLAUNCH\n', 1)[0]
        with tempfile.TemporaryDirectory() as name:
            root = Path(name)
            script = root / 'launch'
            script.write_text(launcher.replace('/run/agentswsl-', f'{root}/agentswsl-'))
            (root / 'agentswsl-mask-ready').write_text('verified\n')
            identity = root / 'id'
            identity.write_text('#!/bin/sh\necho agent\n')
            identity.chmod(0o700)
            environment = dict(os.environ, PATH=f'{root}:/usr/bin:/bin')
            project = root / 'project'
            child = project / 'child'
            child.mkdir(parents=True)
            other = root / 'project-2'
            other.mkdir()
            pending = root / 'agentswsl-pending-folders'
            pending.write_text(f'{project}\n')

            def open_folder(path):
                return subprocess.run(
                    ['/bin/sh', script, '/usr/bin/env', '--chdir', path, '/usr/bin/pwd'],
                    env=environment, capture_output=True, text=True, timeout=5,
                )

            for path in (project, child):
                result = open_folder(path)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('waiting to mount', result.stderr)
            self.assertEqual(open_folder(other).stdout.strip(), str(other))
            pending.write_text('')
            self.assertEqual(open_folder(child).stdout.strip(), str(child))


if __name__ == '__main__':
    unittest.main()
