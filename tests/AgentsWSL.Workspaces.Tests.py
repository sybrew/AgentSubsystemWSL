"""Named workspaces use ordinary links and a multi-root file without touching the shares."""

import hashlib
import io
import json
import os
import runpy
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[1]
GUEST = runpy.run_path(str(ROOT / 'guest' / 'workspace.py'))
KEY = 'Website-c0123456789abcde'
MEMBER = {'root': '/work/web', 'path': '/work/web/Client A', 'name': 'Client A'}
TABLE = [
    r'10 1 0:44 / /work/web rw,nosuid,nodev - 9p D:\134Web rw,aname=drvfs',
    r'11 1 0:45 / /work/docs ro,nosuid,nodev - drvfs D:\134Docs ro',
    r'12 1 8:32 / /work/other ro,nosuid,nodev - ext4 /dev/example ro',
    r'13 1 0:46 / /run/stage ro - 9p D:\134Extra ro,aname=drvfs',
]


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.check = Mock()
        self.validate = GUEST['workspace']
        replacement = patch.dict(self.validate.__globals__, check_directory=self.check)
        replacement.start()
        self.addCleanup(replacement.stop)

    def test_only_active_declared_windows_mounts(self):
        declared = {'/work/web', '/work/docs', '/work/other', '/work/late'}
        roots = GUEST['mounted_roots']
        self.assertEqual(roots(declared, TABLE), {'/work/web', '/work/docs'})
        self.assertEqual(roots(declared, TABLE + [TABLE[0]]), {'/work/docs'})

    def test_guest_launch_checks_identity_marker_and_pending_roots_before_publishing(self):
        paths = {
            '/home/agent': self.home,
            '/proc/self/mountinfo': self.home / 'mountinfo',
            '/etc/agentswsl-hide-roots': self.home / 'roots',
            '/run/agentswsl-mask-ready': self.home / 'marker',
            '/run/agentswsl-pending-folders': self.home / 'pending',
        }
        paths['/proc/self/mountinfo'].write_text('\n'.join(TABLE))
        paths['/etc/agentswsl-hide-roots'].write_text('/work/web\n')
        marker, pending = self.home / 'marker', self.home / 'pending'
        payload = json.dumps({'key': KEY, 'folders': [MEMBER], 'original': 'b' * 64}).encode()
        stream = io.BytesIO(payload)
        launch = GUEST['main']
        publish = Mock()
        account = SimpleNamespace(pw_name='agent')
        with (patch.dict(launch.__globals__, Path=paths.__getitem__, prepare=publish),
              patch.dict(sys.modules, pwd=SimpleNamespace(getpwuid=lambda _: account)),
              patch.object(sys, 'stdin', SimpleNamespace(buffer=stream)),
              patch.object(os, 'geteuid', create=True, return_value=0) as uid):
            with self.assertRaisesRegex(ValueError, 'agent account'):
                launch()
            uid.return_value = 1000
            with self.assertRaisesRegex(ValueError, 'protection check'):
                launch()
            marker.write_text('fixture')
            pending.write_text('/work/web\n')
            with self.assertRaisesRegex(ValueError, 'unavailable'):
                launch()
            publish.assert_not_called()
            stream.seek(0)
            pending.write_text('/work/docs\n')
            launch()
            publish.assert_called_once_with(self.home, KEY, [{'name': MEMBER['name'], 'path': MEMBER['path']}],
                                            'b' * 64)

    def test_digest_matches_host_and_disallows_ambiguous_stored_rows(self):
        stored = [{'name': 'Client A', 'path': '/work/web/Client A'},
                  {'name': 'Référence', 'path': '/work/reference'}]
        payload = 'Client A\t/work/web/Client A\nRéférence\t/work/reference\n'
        self.assertEqual(GUEST['fingerprint'](stored), hashlib.sha256(payload.encode('utf-8')).hexdigest())
        self.assertNotEqual(GUEST['fingerprint'](stored), GUEST['fingerprint'](stored[::-1]))
        for invalid in [None, [], {}, ['bad'], [{'name': '../outside', 'path': '/work/example'}],
                        [{'name': 'first\t/work/example\nsecond', 'path': '/work/docs'}],
                        [{'name': 'first', 'path': '/work/example\nsecond\t/work/docs'}]]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                GUEST['fingerprint'](invalid)
        for invalid in [None, 'A' * 64, '0' * 63, '', False]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.validate({'key': KEY, 'folders': [MEMBER], 'original': invalid}, {'/work/web'})

    def test_unicode_names_in_order_with_whole_share_and_subfolder(self):
        second = {'root': '/work/docs', 'path': '/work/docs', 'name': 'Référence & notes'}
        data = {'key': KEY, 'folders': [MEMBER, second]}
        key, rows = self.validate(data, {'/work/web', '/work/docs'})
        self.assertEqual(key, KEY)
        self.assertEqual(rows, [{'name': row['name'], 'path': row['path']} for row in data['folders']])
        self.assertEqual(self.check.call_count, 2)

    def test_reject_invalid_selectors_before_filesystem_access(self):
        for invalid in [None, [], {}, {'key': KEY, 'folders': []},
                        {'key': '../' + KEY, 'folders': [MEMBER]}, {'key': KEY, 'folders': 'folder'}]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.validate(invalid, {'/work/web'})
        for change in (
            {'root': '/work/we'}, {'root': '/work/web/../web'}, {'root': '/home/agent'},
            {'path': '/work/web-old/Client A'}, {'path': '/work/web/../other'},
            {'path': '/work/web//a'}, {'path': '/work/web/./a'}, {'path': 'web/a'},
            {'path': '/work/web/\x00'}, {'path': None}, {'name': ''}, {'name': '..'},
            {'name': 'a/b'}, {'name': 'a\\b'}, {'name': 'a\nb'}, {'name': 'é' * 128},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.validate({'key': KEY, 'folders': [MEMBER | change]}, {'/work/web'})
        self.check.assert_not_called()

    def test_missing_drive_and_duplicate_name_or_path(self):
        with self.assertRaisesRegex(ValueError, 'unavailable'):
            self.validate({'key': KEY, 'folders': [MEMBER]}, set())
        self.check.assert_not_called()
        for second in (MEMBER | {'name': 'Alias'}, MEMBER | {'name': 'CLIENT A', 'path': '/work/web/b'}):
            with self.assertRaisesRegex(ValueError, 'unique'):
                self.validate({'key': KEY, 'folders': [MEMBER, second]}, {'/work/web'})

    def test_unavailable_directory_and_non_directory(self):
        file = self.home / 'file'
        file.write_text('fixture')
        for path in (self.home / 'missing', file):
            with self.assertRaisesRegex(ValueError, 'Cannot open'):
                GUEST['check_directory'](path)
        with patch('os.access', return_value=False), self.assertRaisesRegex(ValueError, 'Cannot open'):
            GUEST['check_directory'](self.home)

    def test_foreign_workspace_and_existing_folder_are_untouched(self):
        doc = self.home / (KEY + '.code-workspace')
        doc.write_text('unrelated')
        with self.assertRaisesRegex(ValueError, 'changed'):
            GUEST['publish'](self.home, KEY, [MEMBER])
        self.assertEqual(doc.read_text(), 'unrelated')
        self.assertFalse((self.home / KEY).exists())
        doc.unlink()
        (self.home / KEY).mkdir()
        with self.assertRaisesRegex(ValueError, 'changed'):
            GUEST['publish'](self.home, KEY, [MEMBER])
        self.assertFalse(doc.exists())
        self.assertEqual(list((self.home / KEY).iterdir()), [])


@unittest.skipUnless(os.name == 'posix', 'uses the Linux workspace filesystem and advisory lock')
class LinuxWorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.store = self.home / 'Workspaces'
        self.links = self.store / KEY
        self.doc = self.store / (KEY + '.code-workspace')
        self.folders = []
        for name in ('Client A', 'Référence', 'sub-2'):
            target = self.home / name
            target.mkdir()
            self.folders.append({'name': name, 'path': str(target)})

    def launch(self):
        GUEST['prepare'](self.home, KEY, self.folders)

    def edit(self, folders):
        GUEST['prepare'](self.home, KEY, folders, GUEST['fingerprint'](self.folders))

    def test_edited_launch_keeps_directory_editor_settings_and_user_files(self):
        self.launch()
        shared = self.links / self.folders[0]['name']
        original_dir = self.links.stat().st_ino
        original_link = shared.lstat().st_ino
        (self.links / 'notes').write_text('private')
        (self.links / 'extra').symlink_to(self.home)
        saved = {'folders': self.folders, 'settings': {'editor.fontSize': 12}, 'extensions': {'recommendations': []}}
        self.doc.write_text(json.dumps(saved))
        revised = [self.folders[2] | {'name': 'New name'}, self.folders[0]]
        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(self.edit, [revised] * 8))
        self.assertEqual(self.links.stat().st_ino, original_dir)
        self.assertEqual(shared.lstat().st_ino, original_link)
        self.assertEqual((self.links / 'notes').read_text(), 'private')
        self.assertEqual(os.readlink(self.links / 'extra'), str(self.home))
        self.assertEqual(os.readlink(self.links / 'New name'), revised[0]['path'])
        self.assertFalse(os.path.lexists(self.links / 'sub-2'))
        self.assertFalse(os.path.lexists(self.links / 'Référence'))
        self.assertEqual(json.loads(self.doc.read_text()), saved | {'folders': revised})

        # A subsequent editor save can change the file inode.
        draft = self.home / 'draft'
        draft.write_text(json.dumps({'folders': revised, 'settings': {'editor.fontSize': 14}}))
        os.replace(draft, self.doc)
        updated = [self.folders[0], self.folders[1] | {'name': 'New name'}]
        self.edit(updated)
        self.assertEqual(os.readlink(self.links / 'New name'), self.folders[1]['path'])
        self.assertEqual(json.loads(self.doc.read_text()), {'folders': updated, 'settings': {'editor.fontSize': 14}})
        self.edit(updated[::-1])
        self.assertEqual(json.loads(self.doc.read_text())['folders'], updated[::-1])
        self.assertEqual(self.links.stat().st_ino, original_dir)

    def test_legacy_workspace_needs_matching_host_digest_before_removing_links(self):
        self.launch()
        os.removexattr(self.links, GUEST['MARKER'])
        revised = self.folders[1:]
        for wrong in [None, '0' * 64]:
            with self.assertRaisesRegex(ValueError, 'changed'):
                GUEST['prepare'](self.home, KEY, revised, wrong)
        self.assertTrue((self.links / 'Client A').is_symlink())
        self.edit(revised)
        self.assertFalse(os.path.lexists(self.links / 'Client A'))
        self.edit(self.folders)
        self.assertEqual(json.loads(self.doc.read_text())['folders'], self.folders)

    def test_document_edit_cannot_adopt_unrelated_link_for_removal(self):
        self.launch()
        alias = self.links / 'other'
        alias.symlink_to(self.home)
        forged = self.folders + [{'name': alias.name, 'path': str(self.home)}]
        self.doc.write_text(json.dumps({'folders': forged}))
        for legacy in (False, True):
            if legacy:
                os.removexattr(self.links, GUEST['MARKER'])
            with self.assertRaisesRegex(ValueError, 'changed'):
                self.edit(self.folders[1:])
            self.assertEqual(os.readlink(alias), str(self.home))
            self.assertEqual(json.loads(self.doc.read_text())['folders'], forged)

    def test_new_name_conflicts_never_replace_existing_entries(self):
        self.launch()
        self.doc.write_text(json.dumps({'folders': self.folders, 'settings': {'save': True}}))
        before = self.doc.read_bytes()
        for name, symlink in [('notes', False), ('extra', True)]:
            entry = self.links / name
            if symlink:
                entry.symlink_to(self.folders[0]['path'])
            else:
                entry.write_text('private')
            with self.assertRaisesRegex(ValueError, 'changed'):
                self.edit([self.folders[0] | {'name': name}])
            self.assertEqual(self.doc.read_bytes(), before)
            self.assertTrue((self.links / 'Client A').is_symlink())
            if symlink:
                self.assertEqual(os.readlink(entry), self.folders[0]['path'])
            else:
                self.assertEqual(entry.read_text(), 'private')

    def test_publication_failure_restores_links_marker_and_document(self):
        self.launch()
        marker = os.getxattr(self.links, GUEST['MARKER'])
        before = self.doc.read_bytes()
        edited = [self.folders[1] | {'name': 'Client A'}, self.folders[0] | {'name': 'Added'}]
        with patch.object(os, 'replace', side_effect=OSError('fixture')), self.assertRaisesRegex(OSError, 'fixture'):
            self.edit(edited)
        self.assertEqual(os.getxattr(self.links, GUEST['MARKER']), marker)
        self.assertEqual(self.doc.read_bytes(), before)
        self.assertEqual(set(self.store.iterdir()), {self.links, self.doc})
        self.assertFalse(os.path.lexists(self.links / 'Added'))
        self.launch()

    def test_editor_save_during_update_survives_and_links_roll_back(self):
        self.launch()
        original = Path.symlink_to
        changed = {'folders': self.folders, 'settings': {'editor.fontSize': 22}}

        def editor_save(link, *args, **kwargs):
            if link.name == 'New':
                self.doc.write_text(json.dumps(changed))
            original(link, *args, **kwargs)

        with patch.object(Path, 'symlink_to', editor_save), self.assertRaisesRegex(ValueError, 'changed'):
            self.edit([self.folders[0] | {'name': 'New'}])
        self.assertFalse(os.path.lexists(self.links / 'New'))
        self.assertEqual(json.loads(self.doc.read_text()), changed)
        self.launch()

    def test_concurrent_launch_reuses_both_formats_and_preserves_settings(self):
        with ThreadPoolExecutor(max_workers=4) as pool:
            list(pool.map(lambda _: self.launch(), range(8)))
        self.assertEqual(set(self.store.iterdir()), {self.links, self.doc})
        self.assertEqual(json.loads(self.doc.read_text()), {'folders': self.folders})
        for folder in self.folders:
            self.assertEqual(os.readlink(self.links / folder['name']), folder['path'])
        extended = {'folders': self.folders, 'settings': {'editor.fontSize': 12}}
        self.doc.write_text(json.dumps(extended))
        (self.links / 'notes').write_text('private')
        self.launch()
        self.assertEqual(json.loads(self.doc.read_text()), extended)
        self.assertEqual((self.links / 'notes').read_text(), 'private')

    def test_reject_redirected_members_and_output_directory(self):
        alias = self.home / 'alias'
        alias.symlink_to(self.home / 'Client A', target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'redirected'):
            GUEST['check_directory'](alias)
        self.store.symlink_to(alias, target_is_directory=True)
        with self.assertRaises(OSError):
            self.launch()
        self.assertFalse(self.links.exists())
        self.assertFalse(self.doc.exists())

    def test_replaced_link_is_never_rewritten(self):
        self.launch()
        link = self.links / 'Client A'
        link.unlink()
        link.symlink_to(self.home)
        with self.assertRaisesRegex(ValueError, 'changed'):
            self.launch()
        self.assertEqual(link.resolve(), self.home)
        with self.assertRaisesRegex(ValueError, 'changed'):
            self.edit(self.folders[1:])
        self.assertEqual(link.resolve(), self.home)
        link.unlink()
        link.write_text('private')
        with self.assertRaisesRegex(ValueError, 'changed'):
            self.edit(self.folders[1:])
        self.assertEqual(link.read_text(), 'private')
        self.assertEqual(json.loads(self.doc.read_text())['folders'], self.folders)

    def test_failed_creation_leaves_no_partial_links(self):
        original = Path.symlink_to

        def fail_second(link, *args, **kwargs):
            if link.name == 'Référence':
                raise OSError('fixture')
            original(link, *args, **kwargs)

        with patch.object(Path, 'symlink_to', fail_second), self.assertRaisesRegex(OSError, 'fixture'):
            self.launch()
        self.assertFalse(self.links.exists() or self.doc.exists())
        self.launch()
        self.assertTrue(self.doc.exists())


if __name__ == '__main__':
    unittest.main()
