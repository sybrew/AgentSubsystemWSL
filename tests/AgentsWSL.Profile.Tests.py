"""Linux guest fixtures. Run as root to exercise the real ownership and mount syscalls."""

import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


if sys.platform != 'linux' or os.geteuid() != 0:
    if __name__ == '__main__':
        print('SKIP  Editor profile ownership fixtures require Linux root.')
        sys.exit(0)
    raise unittest.SkipTest('Requires Linux root.')

spec = importlib.util.spec_from_file_location(
    'repair_profile', Path(__file__).resolve().parents[1] / 'guest' / 'repair-agent-profile.py'
)
profile = importlib.util.module_from_spec(spec)
spec.loader.exec_module(profile)


class ProfileRepair(unittest.TestCase):
    uid, gid = 12345, 12346

    def setUp(self):
        area = tempfile.TemporaryDirectory(prefix='agentswsl-profile-')
        self.addCleanup(area.cleanup)
        self.root = Path(area.name)
        self.home = self.root / 'home' / 'agent'
        self.home.mkdir(parents=True)
        self.home.parent.chmod(0o755)
        os.chown(self.home, self.uid, self.gid)
        self.config = self.home / '.config'
        self.cursor = self.config / 'Cursor'
        self.user = self.cursor / 'User'
        self.fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.fd)

    def repair(self):
        return profile.repair(self.fd, self.uid, self.gid)

    def test_exact_directories_only_and_second_run(self):
        self.user.mkdir(parents=True)
        chain = (self.config, self.cursor, self.user)
        modes = (0o755, 0o750, 0o700)

        for path, mode in zip(chain, modes):
            path.chmod(mode)
        untouched = self.config / 'different-app'
        untouched.mkdir()
        settings = self.user / 'settings.json'
        settings.write_bytes(b'fixture settings')
        os.chown(settings, self.uid, 65534)
        settings.chmod(0o640)
        self.assertEqual(self.repair(), 3)
        self.assertEqual(self.repair(), 0)

        for path, mode in zip(chain, modes):
            entry = path.stat()
            self.assertEqual(
                (entry.st_uid, entry.st_gid, entry.st_mode & 0o7777), (self.uid, self.gid, mode)
            )
        self.assertEqual(untouched.stat().st_uid, 0)
        self.assertEqual(settings.read_bytes(), b'fixture settings')
        self.assertEqual((settings.stat().st_gid, settings.stat().st_mode & 0o7777), (65534, 0o640))

    def test_missing_and_agent_owned_entries(self):
        self.assertEqual(self.repair(), 0)
        self.assertFalse(self.config.exists())
        self.cursor.mkdir(parents=True)
        os.chown(self.cursor, self.uid, 65534)
        self.assertEqual(self.repair(), 1)
        self.assertEqual(self.cursor.stat().st_gid, 65534)
        self.assertFalse(self.user.exists())

    def test_symlink_refused_before_any_change(self):
        self.cursor.mkdir(parents=True)
        destination = self.root / 'unrelated'
        destination.mkdir()
        self.user.symlink_to(destination, target_is_directory=True)

        with self.assertRaises(OSError):
            self.repair()

        for path in (self.config, self.cursor, destination):
            self.assertEqual(path.stat().st_uid, 0)

    def test_third_party_or_special_permissions_refused(self):
        self.user.mkdir(parents=True)

        for uid, gid, mode in ((65534, 65534, 0o755), (0, 65534, 0o755), (0, 0, 0o2755)):
            with self.subTest(uid=uid, gid=gid, mode=mode):
                os.chown(self.user, uid, gid)
                self.user.chmod(mode)

                with self.assertRaisesRegex(
                    ValueError, 'unexpected ownership or special permissions'
                ):
                    self.repair()
                self.assertEqual(self.config.stat().st_uid, 0)
                self.assertEqual(self.cursor.stat().st_uid, 0)
                self.assertEqual(self.user.stat().st_uid, uid)

    def test_same_filesystem_bind_refused(self):
        if '--private-bind-fixture' not in sys.orig_argv:
            result = subprocess.run(
                [
                    '/usr/bin/unshare',
                    '--mount',
                    '--propagation',
                    'private',
                    '--',
                    sys.executable,
                    '-I',
                    '-B',
                    __file__,
                    '--private-bind-fixture',
                ],
                text=True,
                capture_output=True,
                timeout=15,
            )

            if result.returncode and 'unshare failed: Operation not permitted' in result.stderr:
                self.skipTest('An isolated mount namespace is unavailable.')
            self.assertEqual(result.returncode, 0, result.stderr)

            return
        self.user.mkdir(parents=True)
        target = self.root / 'mounted-app'
        target.mkdir()
        subprocess.run(['/usr/bin/mount', '--bind', target, self.user], check=True)

        try:
            self.assertEqual(target.stat().st_dev, self.home.stat().st_dev)

            with self.assertRaisesRegex(ValueError, 'crosses a mount'):
                self.repair()
            self.assertEqual(self.cursor.stat().st_uid, 0)
            self.assertEqual(target.stat().st_uid, 0)
        finally:
            subprocess.run(['/usr/bin/umount', self.user], check=True)


if __name__ == '__main__':
    if sys.argv[1:] == ['--private-bind-fixture']:
        sys.argv[1:] = ['ProfileRepair.test_same_filesystem_bind_refused']
    unittest.main()
