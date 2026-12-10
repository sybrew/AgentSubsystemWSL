"""Verify editor archive staging without launching a vendor application."""

import io
import os
from pathlib import Path
import runpy
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch


module = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'guest/desktop-update.py'))
extract = module['extract_editor']
check_deb = module['check_cursor_package']


def stream(entries):
    buffer = io.BytesIO()

    with tarfile.open(fileobj=buffer, mode='w') as archive:
        for name, kind, value in entries:
            item = tarfile.TarInfo(name)
            item.type = kind
            item.mode = 0o6777

            if kind == tarfile.REGTYPE:
                item.size = len(value)
                archive.addfile(item, io.BytesIO(value))
            else:
                item.linkname = value
                archive.addfile(item)
    buffer.seek(0)

    return buffer


class DesktopPackageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.app = self.root / 'app'

    def test_only_editor_subtree_is_staged(self):
        members = [
            ('etc/ignored', tarfile.REGTYPE, b'ignored'),
            ('usr/share/cursor/bin/editor', tarfile.REGTYPE, b'editor'),
        ]
        extract(stream(members), self.app, 'grok-build')
        command = self.app / 'usr/share/cursor/bin/editor'
        self.assertEqual(command.read_bytes(), b'editor')
        self.assertFalse((self.app / 'etc').exists())

        if os.name == 'posix':
            self.assertEqual(command.stat().st_mode & 0o7777, 0o755)

    @unittest.skipUnless(os.name == 'posix', 'Linux editor symlink')
    def test_vendor_sibling_link_to_later_regular_file(self):
        members = [
            ('usr/share/cursor/bin/cursor', tarfile.SYMTYPE, 'grokbuild'),
            ('usr/share/cursor/bin/grokbuild', tarfile.REGTYPE, b'editor'),
        ]
        extract(stream(members), self.app, 'grok-build')
        self.assertEqual((self.app / 'usr/share/cursor/bin/cursor').read_bytes(), b'editor')

    def test_rejects_bad_names_links_and_special_entries(self):
        for index, (name, kind, value) in enumerate(
            (
                ('Antigravity IDE/../outside', tarfile.REGTYPE, b'x'),
                ('/outside', tarfile.REGTYPE, b'x'),
                ('another root', tarfile.REGTYPE, b'x'),
                ('Antigravity IDE/link', tarfile.SYMTYPE, '../outside'),
                ('Antigravity IDE/link', tarfile.SYMTYPE, 'missing'),
                ('Antigravity IDE/link', tarfile.LNKTYPE, 'missing'),
                ('Antigravity IDE/fifo', tarfile.FIFOTYPE, ''),
            )
        ):
            with self.subTest(name=name, kind=kind), self.assertRaises(ValueError):
                extract(stream([(name, kind, value)]), self.root / str(index), 'antigravity')
        self.assertFalse((self.root / 'outside').exists())

    def test_duplicate_path_fails(self):
        item = ('Antigravity IDE/bin', tarfile.REGTYPE, b'x')

        with self.assertRaisesRegex(ValueError, 'Duplicate'):
            extract(stream([item, item]), self.app, 'antigravity')

    def test_debian_identity_and_dependency_gate(self):
        archive = self.root / 'download.deb'
        archive.write_bytes(b'fixture')

        with patch.object(subprocess, 'check_output', return_value='other\namd64\n1.2.3-456'):
            with self.assertRaisesRegex(ValueError, 'does not match'):
                check_deb(archive, '1.2.3')

        with patch.object(subprocess, 'check_output', return_value='cursor\namd64\n1.2.3-456'):
            for output, code, error in (
                ('Inst cursor [1.2.2]\nConf cursor\n', 0, None),
                ('Inst cursor\nInst libnew:amd64\n', 0, 'libnew'),
                ('', 100, 'could not verify'),
            ):
                with patch.object(
                    subprocess, 'run', return_value=subprocess.CompletedProcess([], code, output)
                ) as apt:
                    if error:
                        with self.assertRaisesRegex(ValueError, error):
                            check_deb(archive, '1.2.3')
                    else:
                        check_deb(archive, '1.2.3')
                    self.assertIn('--simulate', apt.call_args.args[0])


if __name__ == '__main__':
    unittest.main()
