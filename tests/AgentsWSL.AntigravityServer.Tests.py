"""Offline tests for the native IDE remote installer, run with Linux Python 3."""

import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import os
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


VERSION = '2.10.0'
COMMIT = 'a' * 40
BUILD = f'{VERSION}-{COMMIT}'
URL = f'https://dl.google.com/release2/j0qc3/antigravity/stable/{BUILD}/linux-x64/Antigravity%20IDE-reh.tar.gz'


def download(data, size=None, url=URL, status=200):
    response = io.BytesIO(data)
    response.headers = {'Content-Length': str(len(data) if size is None else size)}
    response.geturl = lambda: url
    response.status = status
    return response


def package(version=VERSION, commit=COMMIT, application='antigravity-ide-server', executable=True):
    output = io.BytesIO()
    product = {'ideVersion': version, 'commit': commit, 'serverApplicationName': application}

    with tarfile.open(fileobj=output, mode='w:gz') as archive:
        for member in members():
            content = json.dumps(product).encode() if member.name == 'product.json' else b'fixture'
            member.size = len(content)

            if executable and member.name in ('node', installer.ENTRY):
                member.mode = 0o6777
            archive.addfile(member, io.BytesIO(content))
    return output.getvalue()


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

    def test_reject_incomplete_or_unexpected_responses(self):
        for response in (
            download(b'data', size=3),
            download(b'data', size=5),
            download(b'data', size=installer.MAX_DOWNLOAD + 1),
            download(b'data', url='https://example.com/'),
            download(b'data', status=206),
            download(b''),
        ):
            with (
                self.subTest(headers=response.headers, url=response.geturl(), status=response.status),
                tempfile.TemporaryDirectory() as tmp,
                patch.object(installer.urllib.request, 'build_opener') as opener,
            ):
                opener.return_value.open.return_value = response

                with self.assertRaises(ValueError):
                    installer.fetch(Path(tmp) / 'download', BUILD)


class InstallTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.directory = self.home / '.antigravity-ide-server' / 'bin'
        self.target = self.directory / BUILD
        opener = patch.object(installer.urllib.request, 'build_opener')
        self.addCleanup(opener.stop)
        self.open = opener.start().return_value.open
        self.archive = package()
        self.open.return_value = download(self.archive)

    def test_only_agent_can_install(self):
        account = types.SimpleNamespace(pw_dir='/home/agent', pw_uid=1000)

        for uid, euid in ((0, 0), (0, 1000), (1000, 0), (1001, 1001)):
            with (
                self.subTest(uid=uid, euid=euid),
                patch.object(sys, 'argv', ['-', VERSION, COMMIT]),
                patch.object(installer.pwd, 'getpwnam', return_value=account),
                patch.object(os, 'getuid', return_value=uid),
                patch.object(os, 'geteuid', return_value=euid),
                patch.object(installer, 'prepare') as prepare,
                self.assertRaises(ValueError),
            ):
                installer.main()
            prepare.assert_not_called()

    def test_reject_untrusted_build_identifiers(self):
        for version, commit in (
            ('../bin', COMMIT),
            ('2.10.0-pre', COMMIT),
            ('2.10.0\n', COMMIT),
            ('2.10', COMMIT),
            (VERSION, 'A' * 40),
            (VERSION, 'b' * 39),
            (VERSION, COMMIT + '/..'),
        ):
            with self.subTest(version=version, commit=commit), self.assertRaises(ValueError):
                installer.prepare(self.home, version, commit)
        self.open.assert_not_called()

    def test_download_then_reconnect_offline(self):
        installer.prepare(self.home, VERSION, COMMIT)
        self.assertEqual((self.target / installer.RECEIPT).read_text(), hashlib.sha256(self.archive).hexdigest() + '\n')
        self.assertEqual((self.target / installer.ENTRY).stat().st_mode & 0o7777, 0o700)
        installer.prepare(self.home, VERSION, COMMIT)
        self.open.assert_called_once_with(URL, timeout=30)

    def test_future_build_and_editor_managed_copy(self):
        installer.prepare(self.home, VERSION, COMMIT)
        (self.target / installer.RECEIPT).unlink()
        installer.prepare(self.home, VERSION, COMMIT)
        self.open.assert_called_once()
        version, commit = '3.2.1', 'c' * 40
        url = URL.replace(BUILD, f'{version}-{commit}')
        self.open.return_value = download(package(version, commit), url=url)
        installer.prepare(self.home, version, commit)
        self.assertTrue((self.directory / f'{version}-{commit}' / installer.ENTRY).is_file())
        self.assertTrue((self.target / installer.ENTRY).is_file())
        self.assertEqual(self.open.call_count, 2)

    def test_parallel_launches_share_download(self):
        with ThreadPoolExecutor(max_workers=4) as executor:
            jobs = [executor.submit(installer.prepare, self.home, VERSION, COMMIT) for _ in range(4)]

            for job in jobs:
                job.result(timeout=5)
        self.open.assert_called_once()

    def test_bad_content_is_never_published(self):
        for archive in (
            package(version='1.0.0'),
            package(commit='b' * 40),
            package(application='other'),
            package(executable=False),
            b'incomplete',
        ):
            self.open.return_value = download(archive)

            with self.assertRaises((ValueError, tarfile.TarError)):
                installer.prepare(self.home, VERSION, COMMIT)
            self.assertFalse(self.target.exists())
            self.assertEqual(list(self.directory.glob('.download-*')), [])

    def test_empty_build_directory_is_recoverable(self):
        self.target.mkdir(mode=0o700, parents=True)
        installer.prepare(self.home, VERSION, COMMIT)
        self.assertTrue((self.target / installer.ENTRY).is_file())

    def test_nonempty_unrecognized_build_is_preserved(self):
        self.target.mkdir(mode=0o700, parents=True)
        marker = self.target / 'keep'
        marker.write_bytes(b'keep')

        with self.assertRaises(FileNotFoundError):
            installer.prepare(self.home, VERSION, COMMIT)
        self.assertEqual(marker.read_bytes(), b'keep')
        self.open.assert_not_called()

    def test_unsafe_ancestors_build_and_lock_are_refused(self):
        elsewhere = self.home / 'elsewhere'
        elsewhere.mkdir()

        for path in (self.directory.parent, self.directory, self.directory / f'.{BUILD}.lock', self.target):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.symlink_to(elsewhere)

            with self.subTest(path=path), self.assertRaises((OSError, ValueError)):
                installer.prepare(self.home, VERSION, COMMIT)
            path.unlink()
        self.assertEqual(list(elsewhere.iterdir()), [])
        self.open.assert_not_called()

    def test_reconnect_checks_metadata_permissions_and_receipt(self):
        installer.prepare(self.home, VERSION, COMMIT)
        receipt = self.target / installer.RECEIPT
        receipt.write_bytes(b'corrupt')

        with self.assertRaises(ValueError):
            installer.prepare(self.home, VERSION, COMMIT)
        receipt.unlink()
        (self.target / 'node').chmod(0o777)

        with self.assertRaises(ValueError):
            installer.prepare(self.home, VERSION, COMMIT)
        (self.target / 'node').chmod(0o700)
        (self.target / 'product.json').write_bytes(b'{}')

        with self.assertRaises(ValueError):
            installer.prepare(self.home, VERSION, COMMIT)
        self.open.assert_called_once()


if __name__ == '__main__':
    unittest.main()
