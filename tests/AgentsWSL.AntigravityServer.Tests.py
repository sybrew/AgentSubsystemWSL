"""Offline tests for the pinned native IDE remote installer, run with Linux Python 3."""

import base64
import hashlib
import io
from pathlib import Path
import sys
import tarfile
import tempfile
import types
import unittest
from unittest.mock import patch


installer = types.ModuleType('installer')

if len(sys.argv) > 2 and sys.argv[1] == '--source-b64':
    source = base64.b64decode(sys.argv[2])
    del sys.argv[1:3]
else:
    source = (
        Path(__file__).resolve().parents[1] / 'guest' / 'install-native-antigravity-server.py'
    ).read_bytes()
exec(compile(source, 'install-native-antigravity-server.py', 'exec'), installer.__dict__)


def members(*extra):
    base = [
        tarfile.TarInfo(p) for p in (installer.ENTRY, 'product.json', 'out/server-main.js', 'node')
    ]

    return base + list(extra)


class ArchiveTests(unittest.TestCase):
    def test_required_server_files(self):
        complete = members()
        self.assertEqual(len(installer.checked_members(complete)), 4)

        with self.assertRaises(ValueError):
            installer.checked_members(complete[:-1])

    def test_directory_entry(self):
        entry = tarfile.TarInfo('./bin')
        entry.type = tarfile.DIRTYPE
        self.assertEqual(len(installer.checked_members(members(entry))), 5)

    def test_reject_ambiguous_names(self):
        for path in [
            '/var/escape',
            '../escape',
            './out/../escape',
            installer.ENTRY,
            'sub\\dir',
            installer.RECEIPT,
        ]:
            with self.subTest(path=path), self.assertRaises(ValueError):
                installer.checked_members(members(tarfile.TarInfo(path)))

    def test_reject_links_and_devices(self):
        for kind in (tarfile.SYMTYPE, tarfile.LNKTYPE, tarfile.CHRTYPE, tarfile.FIFOTYPE):
            entry = tarfile.TarInfo('extra')
            entry.type = kind

            with self.subTest(kind=kind), self.assertRaises(ValueError):
                installer.checked_members(members(entry))

    def test_reject_overlapping_file(self):
        with self.assertRaises(ValueError):
            installer.checked_members(members(tarfile.TarInfo('out')))

    def test_reject_expansion(self):
        entry = tarfile.TarInfo('large')
        entry.size = 1024**3 + 1

        with self.assertRaises(ValueError):
            installer.checked_members(members(entry))

    def test_refuse_redirect(self):
        with self.assertRaises(ValueError):
            installer.NoRedirect().redirect_request(None, None, 302, '', {}, 'https://example.com')

    def test_authenticate_before_unpack(self):
        approved = b'reviewed artifact'

        for data, valid in [
            (approved, True),
            (b'x' * len(approved), False),
            (approved[:-1], False),
            (approved + b'x', False),
        ]:
            response = io.BytesIO(data)
            response.status = 200
            response.geturl = lambda: installer.URL

            with (
                self.subTest(data=data),
                tempfile.TemporaryDirectory() as tmp,
                patch.object(installer, 'SHA256', hashlib.sha256(approved).hexdigest()),
                patch.object(installer, 'ARCHIVE_SIZE', len(approved)),
                patch.object(installer.urllib.request, 'build_opener') as opener,
            ):
                opener.return_value.open.return_value = response
                dest = Path(tmp) / 'download'

                if valid:
                    installer.fetch(dest)
                    self.assertEqual(dest.read_bytes(), data)
                else:
                    with self.assertRaises(ValueError):
                        installer.fetch(dest)


if __name__ == '__main__':
    unittest.main()
