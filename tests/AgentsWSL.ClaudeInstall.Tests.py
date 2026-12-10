"""Verify first-time CLI installation using inert, test-owned release files."""

import hashlib
import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


installer = runpy.run_path(
    str(Path(__file__).resolve().parents[1] / 'guest' / 'install-claude-code.py')
)


class FirstInstallTests(unittest.TestCase):
    def setUp(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        self.home = Path(area.name)
        self.link = self.home / '.local/bin/claude'
        self.artifact = b'inert fixture'
        self.manifest = {
            'version': '2.1.123',
            'platforms': {'linux-x64': {'checksum': hashlib.sha256(self.artifact).hexdigest()}},
        }
        self.urls = []
        env = patch.dict(os.environ, {'PATH': str(self.home / 'empty-path')})
        env.start()
        self.addCleanup(env.stop)

    def download(self, url, path, limit):
        self.urls.append(url)
        payload = {
            'stable': b'2.1.123',
            'manifest.json': json.dumps(self.manifest).encode(),
            'claude': self.artifact,
        }.get(path.name, b'key or signature fixture')
        path.write_bytes(payload)

    def run_install(self, verify=lambda unused: None):
        installer['install'](self.home, self.download, verify)

    def test_success_and_retry(self):
        self.run_install()
        self.assertEqual(self.link.read_bytes(), self.artifact)
        self.assertTrue(os.access(self.link, os.X_OK))
        self.assertEqual(self.link.resolve().parent, self.home / '.local/share/claude/versions')
        self.urls.clear()
        self.run_install()
        self.assertEqual(self.urls, [])

    def test_signature_failure_prevents_binary_download(self):
        def refuse(_):
            raise ValueError('untrusted signature')

        with self.assertRaisesRegex(ValueError, 'signature'):
            self.run_install(refuse)
        self.assertFalse(any(url.endswith('/linux-x64/claude') for url in self.urls))
        self.assertFalse(self.link.exists())

    def test_checksum_failure_can_retry_cleanly(self):
        self.artifact += b'modified bytes'

        with self.assertRaisesRegex(ValueError, 'signed checksum'):
            self.run_install()
        self.assertFalse(self.link.exists())
        self.assertEqual(list((self.home / '.local/share/claude/versions').iterdir()), [])
        self.artifact = b'inert fixture'
        self.run_install()
        self.assertTrue(self.link.exists())

    def test_preserve_conflicting_existing_file(self):
        self.link.parent.mkdir(parents=True)
        self.link.write_text('custom file')

        with self.assertRaisesRegex(ValueError, 'existing file'):
            self.run_install()
        self.assertEqual(self.link.read_text(), 'custom file')


if __name__ == '__main__':
    unittest.main()
