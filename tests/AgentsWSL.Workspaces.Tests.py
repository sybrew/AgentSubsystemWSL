"""Named workspaces use ordinary links and a multi-root file without touching the shares."""

import base64
import hashlib
import io
import json
import os
import runpy
import sys
import tempfile
import tomllib
import unittest
import zlib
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
        payload = json.dumps({'key': KEY, 'folders': [MEMBER], 'original': 'b' * 64, 'writeRoots': []}).encode()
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
                                            'b' * 64, {}, launcher='sync')

    def test_direct_terminals_use_only_verified_shares_and_preserve_network_preferences(self):
        terminal = GUEST['terminal_arguments']
        request = {'permissions': {}, 'writeRoots': ['/work/web', '/work/docs', '/work/late', '/work/other']}
        mounts = {'/work/web', '/work/other', '/work/unrequested'}
        extra = ['--add-dir', '/work/web', '--add-dir', '/work/other']
        for client in ('codex', 'grok', 'agy', 'claude'):
            plan = request | {'client': client}
            self.assertEqual(terminal(self.home, plan, set()), [client])
            args = terminal(self.home, plan, mounts)
            if client == 'claude':
                self.assertEqual(args[:2], ['claude', '--settings'])
                self.assertEqual(json.loads(args[2]), {'permissions': {'additionalDirectories': extra[1::2]}})
            else:
                self.assertEqual(args, [client, *extra])

        for enabled, profile in ((True, 'workspace'), (False, 'strict')):
            plan = request | {'client': 'grok', 'permissions': {'grok': {'network': enabled}}}
            self.assertEqual(terminal(self.home, plan, mounts), ['grok', '--sandbox', profile, *extra])
            plan = request | {'client': 'codex', 'permissions': {'codex': {'network': enabled, 'reviewer': 'auto_review'}}}
            args = terminal(self.home, plan, mounts)
            self.assertEqual(args[0], 'codex')
            self.assertEqual(args[-4:], extra)
            self.assertEqual(args[1:-4:2], ['-c'] * 5)
            settings = tomllib.loads('\n'.join(args[2:-4:2]))
            self.assertEqual(settings['approvals_reviewer'], 'auto_review')
            self.assertEqual(settings['approval_policy'], 'on-request')
            self.assertEqual(settings['permissions'][settings['default_permissions']],
                             {'extends': ':workspace', 'network': {'enabled': enabled}})
        plan = request | {'client': 'codex', 'permissions': {'codex': {'preset': ':read-only'}}}
        self.assertEqual(terminal(self.home, plan, mounts), ['codex', '-c', 'default_permissions = ":read-only"'])
        self.assertFalse(any(self.home.iterdir()))
        for invalid in ({}, {'bash': {}}, plan | {'client': 'bash'}, plan | {'permissions': {'grok': {}}},
                        plan | {'permissions': {'codex': {'paths': ['/']}}}, plan | {'path': '/tmp'},
                        plan | {'permissions': {'codex': {'reviewer': 'never'}}}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                terminal(self.home, invalid, mounts)

    def test_default_editor_rejects_foreign_paths_and_client_preferences(self):
        request = {'defaultEditor': True, 'launcher': 'codex-desktop', 'permissions': {}, 'writeRoots': ['/work/web']}
        prepare = GUEST['prepare_default_editor']
        for extra in ({'defaultEditor': 1}, {'launcher': 'shell'}, {'launcher': 'codex'}, {'folders': [MEMBER]},
                      {'key': KEY}, {'original': 'b' * 64}, {'path': '/tmp'}, {'permissions': None},
                      {'permissions': {'codex': {'paths': [MEMBER['path']]}}},
                      {'permissions': {'grok-build': {'network': True}}}):
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                prepare(self.home, request | extra, {'/work/web'})
        self.assertFalse((self.home / 'Workspace').exists())

    def test_default_editor_and_terminal_require_receipt_and_exclude_pending_roots(self):
        receipt = self.home / 'marker'
        roots, pending, mounts = (self.home / name for name in ('roots', 'pending', 'mountinfo'))
        paths = {
            '/home/agent': self.home, '/run/agentswsl-mask-ready': receipt,
            '/etc/agentswsl-hide-roots': roots, '/run/agentswsl-pending-folders': pending,
            '/proc/self/mountinfo': mounts,
        }
        request = {'defaultEditor': True, 'launcher': 'grok-build', 'permissions': {}, 'writeRoots': ['/work/web']}
        stream = io.BytesIO(json.dumps(request).encode())
        launch = GUEST['main']
        prepare = Mock()
        account = SimpleNamespace(pw_name='agent')
        roots.write_text('/work/web\n')
        pending.write_text('/work/web\n')
        mounts.write_text('\n'.join(TABLE))
        plan = {'client': 'codex', 'permissions': {}, 'writeRoots': ['/work/web']}
        argv = ['fixture', '--terminal', base64.b64encode(json.dumps(plan).encode()).decode()]
        with (patch.dict(launch.__globals__, Path=paths.__getitem__, prepare_default_editor=prepare),
              patch.dict(sys.modules, pwd=SimpleNamespace(getpwuid=lambda _: account)),
              patch.object(sys, 'stdin', SimpleNamespace(buffer=stream)),
              patch.object(os, 'execvp') as execute,
              patch.object(os, 'geteuid', create=True, return_value=1000)):
            with self.assertRaisesRegex(ValueError, 'protection check'):
                launch()
            with patch.object(sys, 'argv', argv), self.assertRaisesRegex(ValueError, 'protection check'):
                launch()
            prepare.assert_not_called()
            execute.assert_not_called()
            receipt.write_text('fixture')
            launch()
            prepare.assert_called_once_with(self.home, request, set())
            with patch.object(sys, 'argv', argv), patch.dict(launch.__globals__, codex_home_settings=Mock(return_value=(None, None, {}))):
                launch()
                execute.assert_called_once_with('codex', ['codex'])
                pending.unlink()
                launch()
                execute.assert_called_with('codex', ['codex', '--add-dir', '/work/web'])
                roots.write_text('/work/other\n')
                launch()
                execute.assert_called_with('codex', ['codex'])
                argv[-1] = 'A' * 16001
                with self.assertRaisesRegex(ValueError, 'Invalid terminal preferences'):
                    launch()

    def test_reject_invalid_or_duplicate_write_roots(self):
        grants = GUEST['workspace_grants']
        for invalid in (None, '', '/work/web', {}, [None], [1], ['/'], ['/work'], ['/dump'], ['/tmp/a'],
                        ['/work/web', '/work/web'], ['/work/./web'], ['/work/..'], ['/work/../web'],
                        ['/work/web/'], ['/work//web'], ['/work/web\n'], ['/work/w é'], ['/work/web\\a']):
            with self.subTest(roots=invalid), self.assertRaises(ValueError):
                grants({'writeRoots': invalid}, {'/work/web'})
        with self.assertRaises(ValueError):
            grants({'folders': [MEMBER | {'writable': True}]}, {'/work/web'})
        valid = ['/work/team/project-1.0', '/work/A___', '/work/Z']
        self.assertEqual(grants({'writeRoots': valid}, set(valid))['codex']['paths'], valid)

    def test_codex_roots_require_requested_and_mounted_write_access(self):
        request = {'key': KEY, 'folders': [MEMBER], 'writeRoots': ['/work/web', '/work/docs']}
        roots = GUEST['mounted_roots']({'/work/web', '/work/docs'}, TABLE, writable_only=True)
        self.assertEqual(roots, {'/work/web'})
        grants = GUEST['workspace_grants']
        files = GUEST['permission_files']
        data = tomllib.loads(files(grants(request, roots))[GUEST['CODEX']].decode())
        self.assertEqual(data['default_permissions'], 'agentsubsystem')
        self.assertEqual(data['permissions']['agentsubsystem'],
                         {'extends': ':workspace', 'workspace_roots': {'/work/web': True}})
        self.assertNotIn('approval_policy', data)
        for row in (TABLE[0].replace('rw,aname', 'ro,aname'), TABLE[0].replace('rw,nosuid', 'ro,nosuid'),
                    TABLE[0].replace('drvfs', 'drvfs-extra'), TABLE[0].replace(' / /work', ' /sub /work')):
            self.assertFalse(GUEST['mounted_roots'](roots, [row], writable_only=True))
        self.assertFalse(GUEST['mounted_roots'](roots, TABLE + [TABLE[0]], writable_only=True))
        self.assertEqual(grants(request, set()), {})
        self.assertEqual(grants(request | {'writeRoots': []}, roots), {})

    def test_client_permissions_are_independent_and_require_explicit_booleans(self):
        grants = GUEST['workspace_grants']
        request = {'folders': [MEMBER | {'writable': False}], 'writeRoots': []}
        self.assertEqual(grants(request, {'/work/web'}), {})
        request['permissions'] = {'codex': {'network': True}}
        files = GUEST['permission_files'](grants(request, {'/work/web'}))
        self.assertEqual(list(files), [GUEST['CODEX']])
        network = files[GUEST['CODEX']]
        self.assertEqual(tomllib.loads(network.decode())['permissions']['agentsubsystem'],
                         {'extends': ':workspace', 'network': {'enabled': True}})
        for value in (1, 'false', [], None):
            with self.subTest(value=value), self.assertRaises(ValueError):
                grants(request | {'permissions': {'codex': {'network': value}}}, set())
        for value in ([], {'unknown': {}}, {'codex': {'paths': ['/work/web']}}, {'agy': {'paths': '/work/web'}}):
            with self.subTest(value=value), self.assertRaises(ValueError):
                grants(request | {'permissions': value}, set())

    def test_built_in_modes_remain_distinct_from_extra_grants(self):
        grants = GUEST['workspace_grants']
        for mode in (':read-only', ':workspace'):
            for reviewer in ('user', 'auto_review'):
                prefs = {'preset': mode, 'reviewer': reviewer}
                selected = grants({'writeRoots': [], 'permissions': {'codex': prefs}}, set())
                block = GUEST['permission_files'](selected)[GUEST['CODEX']]
                expected = {'default_permissions': mode, 'approval_policy': 'on-request', 'approvals_reviewer': reviewer}
                self.assertEqual(tomllib.loads(block.decode()), expected)
                self.assertEqual(GUEST['edit_profile'](None, block), block)
                self.assertIsNone(GUEST['edit_profile'](block, b''))
        for prefs in ({'preset': ':danger-full-access'}, {'reviewer': 'never'},
                      {'preset': ':read-only', 'paths': ['/work/other']}, {'preset': ':read-only', 'network': True}):
            with self.assertRaises(ValueError):
                grants({'writeRoots': [], 'permissions': {'codex': prefs}}, set())

    def test_client_adapters_preserve_network_scope_and_exact_share_paths(self):
        path = '/work/web'
        folders = [MEMBER | {'path': '/work/web/Client "A" & Ω', 'writable': True}]
        for network in (True, False, None):
            policy = {}
            if network is not None:
                policy['network'] = network
            clients = dict.fromkeys(('codex', 'grok', 'grok-build'), policy)
            request = {'folders': folders, 'permissions': clients, 'writeRoots': [path, '/work/docs']}
            grants = GUEST['workspace_grants'](request, {path})
            files = GUEST['permission_files'](grants)
            for app in grants:
                self.assertEqual(grants[app]['paths'], [path])
            self.assertIsNone(grants['agy']['network'])
            self.assertIsNone(grants['claude']['network'])
            self.assertEqual(json.loads(files['.claude/settings.local.json']),
                             {'permissions': {'additionalDirectories': [path]}})
            codex = tomllib.loads(files[GUEST['CODEX']].decode())['permissions']['agentsubsystem']
            self.assertIs(codex.get('network', {}).get('enabled'), network)
            hint = GUEST['launch_hint']
            self.assertEqual(hint('shell', grants), '')
            arg = hint('agy', grants)
            self.assertEqual(json.loads(zlib.decompress(base64.b64decode(arg))), [path])
            self.assertEqual(hint('grok-build', grants), 'folder')
            build = json.loads(files['.cursor/sandbox.json'])
            self.assertEqual(build['additionalReadwritePaths'], [path])
            if network is None:
                self.assertEqual(hint('grok', grants), arg)
                self.assertNotIn('.grok/sandbox.toml', files)
                self.assertNotIn('networkPolicy', build)
            else:
                self.assertEqual(build['networkPolicy']['default'], 'allow' if network else 'deny')
                self.assertEqual(hint('grok', grants), 'profile')
                grok = tomllib.loads(files['.grok/sandbox.toml'].decode())['profiles']['agentsubsystem']
                self.assertEqual(grok, {'extends': 'workspace', 'restrict_network': not network, 'read_write': [path]})

    def test_write_access_follows_verified_shares_across_global_modes(self):
        grants = GUEST['workspace_grants']
        request = {'folders': [MEMBER], 'launcher': 'codex-desktop', 'writeRoots': ['/work/web']}
        for preferences in ({}, {'preset': ':workspace', 'reviewer': 'user'}, {'network': True}, {'network': False}):
            request['permissions'] = {'codex': preferences}
            current = grants(request, {'/work/web'})
            self.assertEqual(current['codex']['paths'], ['/work/web'])
            content = GUEST['permission_files'](current)[GUEST['CODEX']]
            profile = tomllib.loads(content.decode())
            self.assertEqual(profile['default_permissions'], 'agentsubsystem')
            self.assertEqual(profile['permissions']['agentsubsystem']['workspace_roots'], {'/work/web': True})
            for revoked in (grants(request, set()), grants(request | {'writeRoots': []}, {'/work/web'})):
                self.assertFalse(revoked.get('codex', {}).get('paths'))
        request['permissions'] = {'codex': {'preset': ':read-only'}}
        self.assertFalse(grants(request, {'/work/web'})['codex']['paths'])

    def test_workspace_membership_does_not_change_permissions(self):
        grants = GUEST['workspace_grants']
        paths = ['/work/web', '/work/other']
        for folders in ([], [MEMBER], [MEMBER | {'path': '/work/web/B', 'writable': False}]):
            request = {'folders': folders, 'writeRoots': paths}
            for app in ('codex', 'claude', 'grok', 'grok-build', 'agy'):
                prefs = grants(request | {'launcher': app}, set(paths))
                self.assertEqual(prefs, {app: {'paths': paths, 'network': None}})
            self.assertEqual(grants(request | {'launcher': 'shell'}, set(paths)), {})

    def test_custom_read_only_profile_precedes_workspace_and_terminal_grants(self):
        current = {'default_permissions': 'restricted', 'permissions': {'restricted': {'extends': ':read-only'}}}
        request = {'client': 'codex', 'permissions': {'codex': {'network': True}}, 'writeRoots': ['/work/web']}
        args = GUEST['terminal_arguments']
        profile = GUEST['codex_profile'](True, ['/work/web'])
        with patch.dict(args.__globals__, codex_home_settings=Mock(return_value=(None, None, current))):
            self.assertEqual(args(self.home, request, {'/work/web'}), ['codex'])
            self.assertEqual(GUEST['check_codex_profile'](self.home, profile, True, None, None), b'')
        current['default_permissions'] = ':workspace'
        self.assertFalse(GUEST['codex_read_only'](current))

    def test_project_profile_preserves_unrelated_preferences_and_rejects_conflicts(self):
        profile = GUEST['codex_profile'](True, [])
        edit = GUEST['edit_profile']
        custom = b'# my settings\r\napproval_policy = "on-request"\r\n[tools]\r\nview_image = true\r\n'
        merged = edit(custom, profile)
        self.assertEqual(edit(merged, profile), merged)
        self.assertEqual(edit(merged, b''), custom)
        self.assertEqual(edit(custom, b''), custom)
        for existing in (b'default_permissions = ":read-only"\n', b'sandbox_mode = "workspace-write"\n',
                         b'[sandbox_workspace_write]\nnetwork_access = false\n', b'not valid toml',
                         b'[permissions.agentsubsystem]\nextends = ":read-only"\n',
                         merged.replace(b'enabled = true', b'enabled = false')):
            with self.subTest(existing=existing), self.assertRaisesRegex(ValueError, 'custom Codex'):
                edit(existing, profile)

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
            {'name': '.Cursor'}, {'name': '.codex'}, {'name': '.claude'}, {'name': '.grok'},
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


@unittest.skipUnless(os.name == 'posix', 'uses the Linux VS Code server and file attributes')
class RemoteSettingsTests(unittest.TestCase):
    def setUp(self):
        area = tempfile.TemporaryDirectory()
        self.addCleanup(area.cleanup)
        self.home = Path(area.name)
        self.server = self.home / '.vscode-server'
        self.settings = self.server / 'data/Machine/settings.json'
        self.sync = GUEST['sync_vscode']

    def test_only_manage_the_remote_sandbox_paths(self):
        paths = ['/work/tools', '/work/shared']
        self.sync(self.home, paths)
        self.assertFalse(self.server.exists())
        self.sync(self.home, paths, launching=True)
        key = 'chat.agent.sandbox.fileSystem.userConfiguredPaths'
        self.assertEqual(json.loads(self.settings.read_bytes()), {key: {'readwritePaths': paths}})
        self.sync(self.home, paths[:1])
        self.assertEqual(json.loads(self.settings.read_bytes())[key]['readwritePaths'], paths[:1])
        self.sync(self.home, [])
        self.assertFalse(self.settings.exists())

    def test_existing_settings_and_later_edits_survive(self):
        self.settings.parent.mkdir(parents=True)
        custom = b'{ /* user settings */ "chat.agent.sandbox.enabled": "on" }'
        self.settings.write_bytes(custom)
        self.sync(self.home, ['/work/web'], launching=True)
        self.assertEqual(self.settings.read_bytes(), custom)
        self.settings.unlink()
        self.sync(self.home, ['/work/web'])
        self.settings.write_bytes(custom)
        self.sync(self.home, [])
        self.assertEqual(self.settings.read_bytes(), custom)

    def test_never_follow_a_redirected_server_directory(self):
        other = self.home / 'elsewhere'
        other.mkdir()
        self.server.symlink_to(other)
        with self.assertRaises(OSError):
            self.sync(self.home, ['/work/web'], launching=True)
        self.assertEqual(list(other.iterdir()), [])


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

    def configure(self, folders, network=True, write=True):
        paths = [row['path'] for row in folders] if write else []
        profiles = {GUEST['CODEX']: GUEST['codex_profile'](network or None, paths)} if network or paths else {}
        GUEST['prepare'](self.home, KEY, folders, profiles=profiles)

    def test_default_refresh_grants_and_revokes_writes_without_changing_client_preferences(self):
        prepare = GUEST['prepare_default_editor']
        landing = self.home / 'Workspace'
        request = {'defaultEditor': True, 'launcher': 'sync', 'permissions': {'codex': {'network': True}},
                   'writeRoots': ['/work/web', '/work/docs']}
        prepare(self.home, request, {'/work/web'})
        self.assertFalse(landing.exists())
        landing.mkdir(mode=0o700)
        config = landing / GUEST['CODEX']
        config.parent.mkdir(mode=0o700)
        custom = b'# my preference\nmodel = "sample"\n'
        config.write_bytes(custom)
        grok = landing / '.cursor/sandbox.json'
        claude = landing / '.claude/settings.local.json'
        for writable in (set(), {'/work/web'}, {'/work/docs', '/work/web'}, set()):
            prepare(self.home, request, writable)
            settings = tomllib.loads(config.read_text())
            self.assertEqual(settings['model'], 'sample')
            profile = settings['permissions']['agentsubsystem']
            self.assertTrue(profile['network']['enabled'])
            self.assertEqual(profile.get('workspace_roots', {}), dict.fromkeys(writable, True))
            if writable:
                self.assertEqual(set(json.loads(grok.read_text())['additionalReadwritePaths']), writable)
                self.assertEqual(set(json.loads(claude.read_text())['permissions']['additionalDirectories']), writable)
            else:
                self.assertFalse(grok.exists())
                self.assertFalse(claude.exists())
        prepare(self.home, request | {'permissions': {}, 'writeRoots': []}, {'/work/web'})
        self.assertEqual(config.read_bytes(), custom)
        self.assertFalse(self.store.exists())

    def test_custom_default_editor_file_does_not_block_independent_profiles(self):
        prepare = GUEST['prepare_default_editor']
        landing = self.home / 'Workspace'
        landing.mkdir(mode=0o700)
        request = {'defaultEditor': True, 'launcher': 'sync', 'permissions': {}, 'writeRoots': ['/work/web']}
        grok = landing / '.cursor/sandbox.json'
        grok.parent.mkdir(mode=0o700)
        grok.write_text('{"custom":true}')
        remote = self.home / '.vscode-server/data/Machine/settings.json'
        remote.parent.mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, 'custom settings'):
            prepare(self.home, request, {'/work/web'})
        self.assertTrue((landing / GUEST['CODEX']).is_file())
        self.assertTrue((landing / '.claude/settings.local.json').is_file())
        key = 'chat.agent.sandbox.fileSystem.userConfiguredPaths'
        self.assertEqual(json.loads(remote.read_bytes())[key]['readwritePaths'], ['/work/web'])
        prepare(self.home, request, set())
        self.assertFalse(remote.exists())
        self.assertFalse((landing / GUEST['CODEX']).exists())
        self.assertFalse((landing / '.claude/settings.local.json').exists())
        self.assertEqual(grok.read_text(), '{"custom":true}')

    def test_default_editor_applies_and_removes_only_the_selected_app_settings(self):
        def prepare(home, request):
            GUEST['prepare_default_editor'](home, request | {'writeRoots': []}, set())

        desktop = {'defaultEditor': True, 'launcher': 'codex-desktop', 'permissions': {'codex': {'network': True}}}
        editor = {'defaultEditor': True, 'launcher': 'grok-build', 'permissions': {'grok-build': {'network': False}}}
        directory = self.home / 'Workspace'
        with self.assertRaises(FileNotFoundError):
            prepare(self.home, desktop)
        directory.mkdir(mode=0o700)
        codex = directory / '.codex/config.toml'
        grok = directory / '.cursor/sandbox.json'
        codex.parent.mkdir(mode=0o700)
        before = b'# user preference\nmodel = "sample"\n'
        codex.write_bytes(before)
        prepare(self.home, desktop)
        profile = tomllib.loads(codex.read_text())['permissions']['agentsubsystem']
        self.assertEqual(profile, {'extends': ':workspace', 'network': {'enabled': True}})
        self.assertFalse(grok.exists())
        prepare(self.home, editor)
        self.assertEqual(json.loads(grok.read_text()), {'networkPolicy': {'default': 'deny'}})
        prepare(self.home, desktop | {'permissions': {}})
        self.assertEqual(codex.read_bytes(), before)
        self.assertTrue(grok.is_file())
        prepare(self.home, editor | {'permissions': {}})
        self.assertFalse(grok.exists())
        self.assertFalse(self.store.exists())
        self.assertFalse((self.home / '.codex').exists())

        home_config = self.home / '.codex/config.toml'
        home_config.parent.mkdir(mode=0o700)
        preset = desktop | {'permissions': {'codex': {'preset': ':workspace'}}}
        for restrictive in (b'default_permissions = ":read-only"\n', b'sandbox_mode = "read-only"\n'):
            home_config.write_bytes(b'')
            prepare(self.home, desktop)
            self.assertNotEqual(codex.read_bytes(), before)
            home_config.write_bytes(restrictive)
            direct = {'client': 'codex', 'permissions': {'codex': {'network': True}}, 'writeRoots': ['/work/web']}
            self.assertEqual(GUEST['terminal_arguments'](self.home, direct, {'/work/web'}), ['codex'])
            inode = home_config.stat().st_ino
            for request in (desktop, preset):
                prepare(self.home, request)
                self.assertEqual(codex.read_bytes(), before)
                self.assertEqual(home_config.read_bytes(), restrictive)
                self.assertEqual(home_config.stat().st_ino, inode)

    def test_default_editor_rejects_redirects_and_preserves_manual_settings(self):
        def prepare(home, request):
            GUEST['prepare_default_editor'](home, request | {'writeRoots': []}, set())

        desktop = {'defaultEditor': True, 'launcher': 'codex-desktop', 'permissions': {'codex': {'network': True}}}
        directory = self.home / 'Workspace'
        project = Path(self.folders[0]['path'])
        directory.symlink_to(project, target_is_directory=True)
        with self.assertRaises(OSError):
            prepare(self.home, desktop)
        directory.unlink()
        directory.mkdir()
        directory.chmod(0o777)
        with self.assertRaisesRegex(ValueError, 'ownership'):
            prepare(self.home, desktop)
        directory.chmod(0o700)
        home_config = self.home / '.codex/config.toml'
        home_config.parent.mkdir(mode=0o700)
        before = b'default_permissions = ":workspace"\n'
        home_config.write_bytes(before)
        (directory / '.codex').symlink_to(project, target_is_directory=True)
        with self.assertRaises(OSError):
            prepare(self.home, desktop)
        self.assertEqual(home_config.read_bytes(), before)
        self.assertEqual(list(project.iterdir()), [])
        grok = directory / '.cursor/sandbox.json'
        grok.parent.mkdir(mode=0o700)
        grok.write_text('{"custom": true}')
        editor = {'defaultEditor': True, 'launcher': 'grok-build', 'permissions': {'grok-build': {'network': True}}}
        with self.assertRaisesRegex(ValueError, 'custom settings'):
            prepare(self.home, editor)
        prepare(self.home, editor | {'permissions': {}})
        self.assertEqual(grok.read_text(), '{"custom": true}')

    def test_codex_permissions_follow_edits_and_turn_off_without_touching_projects(self):
        self.launch()
        config = self.links / '.codex/config.toml'
        self.assertFalse(config.parent.exists())
        self.configure(self.folders)
        self.assertEqual(config.stat().st_mode & 0o777, 0o600)
        inode = config.stat().st_ino
        self.configure(self.folders)
        self.assertEqual(inode, config.stat().st_ino)
        self.configure(self.folders[1:], network=False)
        profile = tomllib.loads(config.read_text())['permissions']['agentsubsystem']
        self.assertEqual(profile['workspace_roots'], {row['path']: True for row in self.folders[1:]})
        self.assertNotIn('network', profile)
        self.configure(self.folders[1:], network=False, write=False)
        self.assertFalse(config.exists())
        for row in self.folders:
            self.assertFalse((Path(row['path']) / '.codex').exists())
        self.assertFalse((self.home / '.codex').exists())

    def test_redirected_codex_settings_cannot_receive_permissions(self):
        self.launch()
        folder = self.links / '.codex'
        folder.symlink_to(self.home, target_is_directory=True)
        with self.assertRaises(OSError):
            self.configure(self.folders)
        self.assertFalse((self.home / 'config.toml').exists())
        folder.unlink()
        folder.mkdir()
        foreign = self.home / 'unrelated'
        foreign.write_text('# custom')
        (folder / 'config.toml').symlink_to(foreign)
        with self.assertRaises(OSError):
            self.configure(self.folders)
        self.assertEqual(foreign.read_text(), '# custom')

    def test_desktop_registration_is_neutral_scoped_and_reversible_on_failure(self):
        config = self.home / '.codex/config.toml'
        config.parent.mkdir()
        before = b'default_permissions = ":workspace"\n[tools]\nview_image = true\n'
        config.write_bytes(before)
        profiles = {GUEST['CODEX']: GUEST['codex_profile'](True, [self.folders[0]['path']])}
        prepare = GUEST['prepare']
        with patch.dict(prepare.__globals__, write_document=Mock(side_effect=OSError('fixture'))):
            with self.assertRaisesRegex(OSError, 'fixture'):
                prepare(self.home, KEY, self.folders, profiles=profiles, launcher='codex-desktop')
        self.assertEqual(config.read_bytes(), before)
        prepare(self.home, KEY, self.folders, profiles=profiles)
        self.assertEqual(config.read_bytes(), before)
        prepare(self.home, KEY, self.folders, profiles=profiles, launcher='codex-desktop')
        expected = tomllib.loads(before.decode()) | {'permissions': {'agentsubsystem': {'extends': ':workspace'}}}
        self.assertEqual(tomllib.loads(config.read_text()), expected)
        inode = config.stat().st_ino
        prepare(self.home, KEY, self.folders, profiles=profiles, launcher='codex-desktop')
        self.assertEqual(config.stat().st_ino, inode)
        project = self.links / GUEST['CODEX']
        preset = {GUEST['CODEX']: GUEST['codex_profile'](None, [], preset=':workspace')}
        for restrictive in (b'default_permissions = ":read-only"\n', b'sandbox_mode = "read-only"\n'):
            config.write_bytes(before)
            prepare(self.home, KEY, self.folders, profiles=profiles, launcher='codex')
            self.assertTrue(project.is_file())
            config.write_bytes(restrictive)
            inode = config.stat().st_ino
            for launcher in ('codex-desktop', 'codex', 'sync'):
                for overrides in (profiles, preset):
                    prepare(self.home, KEY, self.folders, profiles=overrides, launcher=launcher)
                    self.assertFalse(project.exists())
                    self.assertEqual(config.read_bytes(), restrictive)
                    self.assertEqual(config.stat().st_ino, inode)
        conflict = before + b'[permissions.agentsubsystem]\nnetwork.enabled = true\n'
        config.write_bytes(conflict)
        for launcher in ('codex', 'codex-desktop', 'sync'):
            with self.assertRaisesRegex(ValueError, 'already in use'):
                prepare(self.home, KEY, self.folders, profiles=profiles, launcher=launcher)
        prepare(self.home, KEY, self.folders, profiles=profiles, launcher='shell')
        self.assertEqual(config.read_bytes(), conflict)

    def test_independent_launch_does_not_read_or_revoke_another_clients_preferences(self):
        policy = {'network': True, 'paths': [self.folders[0]['path']]}
        profiles = GUEST['permission_files'](dict.fromkeys(('codex', 'claude', 'grok', 'grok-build'), policy))
        prepare = GUEST['prepare']
        prepare(self.home, KEY, self.folders, profiles=profiles, launcher='grok-build')
        grok = self.links / '.cursor/sandbox.json'
        self.assertTrue(grok.is_file())
        self.assertFalse((self.links / '.codex').exists())
        grok.write_text('{"custom":true}')
        prepare(self.home, KEY, self.folders, profiles=profiles, launcher='codex')
        self.assertTrue((self.links / '.codex/config.toml').is_file())
        self.assertFalse((self.links / '.claude').exists())
        self.assertEqual(grok.read_text(), '{"custom":true}')

    def test_multi_client_settings_are_private_and_return_to_application_defaults(self):
        policy = {'network': True, 'paths': [self.folders[0]['path']]}
        profiles = GUEST['permission_files'](dict.fromkeys(('codex', 'claude', 'grok', 'grok-build'), policy))
        prepare = GUEST['prepare']
        prepare(self.home, KEY, self.folders, profiles=profiles)
        self.assertEqual(len(profiles), 4)
        for filename, contents in profiles.items():
            path = self.links / filename
            self.assertEqual(path.read_bytes(), contents)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertFalse((Path(self.folders[0]['path']) / filename).exists())
        self.launch()
        self.assertFalse(any((self.links / filename).exists() for filename in profiles))

    def test_custom_settings_and_redirects_are_preserved_on_a_partial_sync_failure(self):
        self.launch()
        user = self.links / '.claude/settings.local.json'
        user.parent.mkdir()
        user.write_text('{"custom":true}')
        self.launch()
        policy = {'network': True, 'paths': [self.folders[0]['path']]}
        profiles = GUEST['permission_files'](dict.fromkeys(('codex', 'claude', 'grok', 'grok-build'), policy))
        with self.assertRaisesRegex(ValueError, 'custom settings'):
            GUEST['prepare'](self.home, KEY, self.folders[1:], profiles=profiles)
        self.assertEqual(user.read_text(), '{"custom":true}')
        self.assertTrue((self.links / 'Client A').is_symlink())
        self.assertFalse((self.links / '.cursor').exists())
        self.assertFalse((self.links / '.codex').exists())
        user.unlink()
        user.parent.rmdir()
        user.parent.symlink_to(self.home, target_is_directory=True)
        with self.assertRaises(OSError):
            GUEST['prepare'](self.home, KEY, self.folders, profiles=profiles)
        self.assertFalse((self.home / user.name).exists())
        user.parent.unlink()
        GUEST['prepare'](self.home, KEY, self.folders, profiles=profiles)
        user.write_text('{"custom":true}')
        with self.assertRaisesRegex(ValueError, 'custom settings'):
            self.launch()
        self.assertEqual(user.read_text(), '{"custom":true}')
        # A refresh without member edits must still revoke old grants for
        # every other client, even though the custom Claude file was kept.
        for filename in profiles:
            if filename != '.claude/settings.local.json':
                self.assertFalse((self.links / filename).exists())

    def test_named_refresh_keeps_custom_codex_configuration_and_updates_remaining_clients(self):
        self.launch()
        document = self.doc.stat().st_ino
        user = self.links / GUEST['CODEX']
        user.parent.mkdir()
        user.write_text('default_permissions = ":read-only"\n')
        shares = ['/work/unrelated']
        grants = GUEST['workspace_grants']({'writeRoots': shares}, set(shares))
        prepare = GUEST['prepare']
        with self.assertRaisesRegex(ValueError, 'custom Codex'):
            prepare(self.home, KEY, self.folders, profiles=GUEST['permission_files'](grants))
        self.assertEqual(user.read_text(), 'default_permissions = ":read-only"\n')
        self.assertEqual(self.doc.stat().st_ino, document)
        self.assertEqual(json.loads((self.links / '.cursor/sandbox.json').read_text()),
                         {'additionalReadwritePaths': shares})
        self.assertEqual(json.loads((self.links / '.claude/settings.local.json').read_text()),
                         {'permissions': {'additionalDirectories': shares}})
        self.assertFalse((self.links / 'unrelated').exists())

    def test_failed_workspace_edit_restores_codex_permissions(self):
        self.configure(self.folders)
        config = self.links / '.codex/config.toml'
        before = config.read_bytes()
        with patch.dict(GUEST['prepare'].__globals__, write_document=Mock(side_effect=OSError('fixture'))):
            with self.assertRaisesRegex(OSError, 'fixture'):
                self.configure(self.folders[1:], network=False)
        self.assertEqual(config.read_bytes(), before)
        self.assertTrue((self.links / 'Client A').is_symlink())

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
