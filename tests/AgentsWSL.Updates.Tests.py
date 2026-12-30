"""Fixture-only tests for installing provider releases. No distro or network required."""

import base64
import hashlib
import gzip
import importlib.util
import io
import json
import os
from pathlib import Path
import runpy
import subprocess
import tarfile
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    'agent_update', Path(__file__).resolve().parents[1] / 'guest' / 'activate-agent-update.py'
)
update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(update)


def request():
    return {
        'Id': 'agy',
        'Version': '1.5.26',
        'Artifacts': [
            {
                'Url': 'https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.26-123/linux-x64/cli_linux_x64.tar.gz',
                'Hash': '1' * 128,
            }
        ],
    }


def archive(path, entries, mode='w:gz'):
    with tarfile.open(path, mode) as tgz:
        for name, kind, body in entries:
            info = tarfile.TarInfo(name)
            info.type, info.mode = kind, 0o755
            info.size = len(body) if kind == tarfile.REGTYPE else 0
            tgz.addfile(info, io.BytesIO(body))


class RuntimeTests(unittest.TestCase):
    SOURCES = {
        'node': 'https://nodejs.org/dist/v22.24.0/node-v22.24.0-linux-x64.tar.xz',
        'bun': 'https://registry.npmjs.org/@oven/bun-linux-x64-baseline/-/bun-linux-x64-baseline-1.5.0.tgz',
        'opencode': 'https://registry.npmjs.org/@opencode/cli-linux-x64-baseline/-/cli-linux-x64-baseline-2.1.0.tgz',
        'lighthouse': 'https://registry.npmjs.org/lighthouse/-/lighthouse-13.9.1.tgz',
    }

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.enterContext(patch.object(update, 'ROOT', self.root / 'updates'))
        self.enterContext(patch.object(update, 'BIN', self.bin))
        self.dependencies = {'sample': '^1.0.0'}
        self.package = {
            'resolved': 'https://registry.npmjs.org/sample/-/sample-1.0.0.tgz',
            'integrity': 'sha512-' + base64.b64encode(b'a' * 64).decode(),
        }
        self.lock = {
            'lockfileVersion': 3,
            'packages': {'': {'dependencies': self.dependencies}, 'node_modules/sample': self.package},
        }

    def trial(self, name, payload=b'fixture'):
        version = {'node': '22.24.0', 'bun': '1.5.0', 'opencode': '2.1.0', 'lighthouse': '13.9.1'}[name]
        digest = hashlib.new('sha256' if name == 'node' else 'sha512', payload).hexdigest()

        return {'Id': name, 'Version': version, 'Artifacts': [{'Url': self.SOURCES[name], 'Hash': digest}]}

    def test_exact_publisher_urls_versions_and_digest_lengths(self):
        for name in self.SOURCES:
            trial = self.trial(name)
            self.assertEqual(update.sources(trial)[:2], (name, trial['Version']))
            asset = trial['Artifacts'][0]

            for other in (
                {'Version': '0.1.1'}, {'Artifacts': [asset, asset]},
                {'Artifacts': [{**asset, 'Url': asset['Url'] + '?host=other'}]},
                {'Artifacts': [{**asset, 'Hash': '0' * (128 if name == 'node' else 64)}]},
            ):
                with self.subTest(name=name, other=other), self.assertRaises(ValueError):
                    update.sources({**trial, **other})

    def test_opencode_version_banner_matches_only_the_requested_release(self):
        executable = self.bin / 'opencode'
        with patch.object(update.subprocess, 'run') as run:
            for output in ('opencode v2.6.7\n', '2.6.7\n'):
                run.return_value.stdout = output
                update.check_cli('2.6.7', executable)
                self.assertEqual(run.call_args.args[0][-2:], [str(executable), '--version'])
            for output in ('opencode v2.6.70', 'opencode v2.6.7-beta', 'other v2.6.7', 'opencode v2.6.6'):
                run.return_value.stdout = output
                with self.subTest(output=output), self.assertRaisesRegex(ValueError, 'expected release'):
                    update.check_cli('2.6.7', executable)

    def test_opencode_requires_pinned_linux_v2_and_matching_manifest(self):
        trial = self.trial('opencode')
        for version in ('1.0.0', '3.0.0'):
            asset = trial['Artifacts'][0]
            with self.assertRaisesRegex(ValueError, 'v2 Linux'):
                update.sources({
                    **trial, 'Version': version,
                    'Artifacts': [{**asset, 'Url': asset['Url'].replace('2.1.0', version)}],
                })
        payload = self.root / 'archive'
        for index, name in enumerate(('opencode-ai', update.OPENCODE_PACKAGE)):
            archive(payload, [
                ('package/package.json', tarfile.REGTYPE, json.dumps({'name': name, 'version': '2.1.0'}).encode()),
                ('package/bin/opencode', tarfile.REGTYPE, b'fixture'),
            ])
            bundle = self.root / str(index)
            if not index:
                with self.assertRaisesRegex(ValueError, 'npm package'):
                    update.stage_runtime('opencode', '2.1.0', payload, bundle)
                continue
            entry = update.stage_runtime('opencode', '2.1.0', payload, bundle)
            self.assertEqual((bundle / entry).read_bytes(), b'fixture')
            self.assertEqual(entry.as_posix(), 'app/bin/opencode')
            with self.assertRaisesRegex(ValueError, 'bootstrap'):
                update.activate(trial, cached=payload)

    def test_opencode_will_not_adopt_or_migrate_an_external_install(self):
        for relative in ('bin/opencode', 'system/opencode', '.opencode/bin/opencode', '.local/bin/opencode',
                         '.local/share/opencode/opencode.db'):
            path = self.root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'old')
            for first_install in (False, True):
                with self.subTest(path=relative, first=first_install), self.assertRaisesRegex(ValueError, 'OpenCode'):
                    update.check_opencode_target(first_install, self.root, self.root / 'system')
            self.assertEqual(path.read_bytes(), b'old')
            path.unlink()
        update.check_opencode_target(True, self.root, self.root / 'system')

    @unittest.skipUnless(os.name == 'posix', 'Linux executable search path')
    def test_inventory_recognizes_only_the_managed_opencode_v2_launcher(self):
        inventory = runpy.run_path(str(Path(update.__file__).with_name('app-inventory.py')))['inventory']
        self.enterContext(patch.dict(inventory.__globals__, {'needs_git_gate_upgrade': lambda: False}))
        self.enterContext(patch.dict(os.environ, {'PATH': str(self.bin)}))
        external = self.root / '.opencode/bin/opencode'
        external.parent.mkdir(parents=True)
        external.touch(mode=0o700)
        report = inventory(['opencode'], self.root)
        self.assertEqual(report['available'], ['opencode'])
        self.assertFalse(report['managedOpenCode'])

        with patch('shutil.which', return_value='/usr/local/bin/opencode'), patch('os.readlink') as read:
            for version, managed in (('1.0.0', False), ('2.1.0', True)):
                read.return_value = f'/opt/agentswsl-tools/updates/opencode-{version}-{"a" * 64}/app/bin/opencode'
                self.assertEqual(inventory(['opencode'], self.root)['managedOpenCode'], managed)
            read.side_effect = OSError('regular executable')
            self.assertFalse(inventory(['opencode'], self.root)['managedOpenCode'])

    @unittest.skipUnless(os.name == 'posix', 'Linux launcher links')
    def test_opencode_first_install_and_managed_update(self):
        check = update.check_opencode_target

        def verify(first):
            check(first, self.root, self.root / 'system')

        def download(artifact, target):
            version = artifact['Url'].split('baseline-')[-1][:-4]
            manifest = {'name': update.OPENCODE_PACKAGE, 'version': version}
            archive(target, [
                ('package/package.json', tarfile.REGTYPE, json.dumps(manifest).encode()),
                ('package/bin/opencode', tarfile.REGTYPE, version.encode()),
            ])

        trial = self.trial('opencode')
        launcher = self.bin / 'opencode'
        with (
            patch.object(update, 'check_opencode_target', side_effect=verify),
            patch.object(update, 'check_cli') as smoke,
            patch.object(update, 'download', side_effect=download),
        ):
            update.activate({**trial, 'FirstInstall': True})
            self.assertEqual(launcher.read_bytes(), b'2.1.0')
            with self.assertRaisesRegex(ValueError, 'Existing OpenCode'):
                update.activate({**trial, 'FirstInstall': True})
            trial['Version'] = '2.1.1'
            trial['Artifacts'][0]['Url'] = self.SOURCES['opencode'].replace('2.1.0', '2.1.1')
            update.activate(trial)
            self.assertEqual(launcher.read_bytes(), b'2.1.1')
            self.assertEqual(smoke.call_count, 2)

    def test_lighthouse_repairs_the_linux_launcher_without_changing_vendor_files(self):
        app = self.root / 'app'
        (app / 'cli').mkdir(parents=True)
        vendor = app / 'cli/index.js'
        vendor.write_text('fixture')
        update.install_lighthouse_launcher(app)
        cli = app / 'bin/lighthouse'
        expected = cli.read_bytes()
        self.assertIn(b'/usr/bin/google-chrome', expected)
        self.assertIn(b'/node_modules/chrome-launcher/', expected)
        self.assertNotIn(b'--no-sandbox', expected)
        cli.write_text('outdated')
        update.install_lighthouse_launcher(app)
        self.assertEqual(cli.read_bytes(), expected)
        self.assertEqual(vendor.read_text(), 'fixture')

    def test_dependency_lock_accepts_only_registry_digests_and_safe_paths(self):
        assets = update.lighthouse_assets(self.dependencies, self.lock)
        self.assertEqual(assets['node_modules/sample']['Hash'], (b'a' * 64).hex())

        for other in (
            {'integrity': 'sha1-invalid'}, {'resolved': 'https://example.invalid/fixture.tgz'},
            {'link': True}, {'resolved': 'file:/tmp/helper.tgz'}, {'resolved': 'git+https://example.invalid/x'},
        ):
            with patch.dict(self.package, other), self.assertRaises(ValueError):
                update.lighthouse_assets(self.dependencies, self.lock)

        for path in ('/absolute', 'node_modules/../outside', 'node_modules/pkg/other', 'node_modules/.bin'):
            with patch.dict(self.lock['packages'], {path: self.package}), self.assertRaises(ValueError):
                update.lighthouse_assets(self.dependencies, self.lock)

    def test_incomplete_or_wrong_release_stops_before_publish(self):
        payload = self.root / 'archive'
        archive(payload, [('package/package.json', tarfile.REGTYPE, b'{"name":"other","version":"1.5.0"}')])

        with self.assertRaisesRegex(ValueError, 'checksum'):
            update.activate(self.trial('bun'), cached=payload)

        with self.assertRaisesRegex(ValueError, 'npm package'):
            update.activate(self.trial('bun', payload.read_bytes()), cached=payload)
        self.assertFalse(any(self.bin.iterdir()))

    def test_scoped_types_archive_has_a_single_checked_prefix(self):
        payload = self.root / 'archive'
        declaration = ('node/index.d.ts', tarfile.REGTYPE, b'fixture')
        archive(payload, [declaration])
        update.unpack(payload, self.root / 'valid', npm=True, types_name='node')
        self.assertEqual((self.root / 'valid/index.d.ts').read_bytes(), b'fixture')

        with self.assertRaisesRegex(ValueError, 'npm archive layout'):
            update.unpack(payload, self.root / 'unscoped', npm=True)
        archive(payload, [declaration, ('package/helper', tarfile.REGTYPE, b'unexpected')])

        with self.assertRaisesRegex(ValueError, 'npm archive layout'):
            update.unpack(payload, self.root / 'mixed', npm=True, types_name='node')

    @unittest.skipUnless(os.name == 'posix', 'Linux dependency resolver')
    def test_unprivileged_dependency_resolution_uses_no_install_scripts_or_vcs(self):
        deps = {'devtools-protocol': '0.0.1774225', '@fixture/test': '~2.0.0'}

        with (
            patch('pwd.getpwnam') as account, patch.object(os, 'chown'),
            patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run,
            patch.object(subprocess, 'check_output', return_value=json.dumps(self.lock).encode()) as read,
        ):
            account.return_value.pw_uid = 1000

            for value in ('file:local', 'https://example.invalid/fixture', 'git+https://example.invalid/repo'):
                with self.assertRaises(ValueError):
                    update.resolve_lighthouse({'dependencies': {'sample': value}})
            run.assert_not_called()
            self.assertEqual(update.resolve_lighthouse({'dependencies': deps}), self.lock)
            for call in (run, read):
                self.assertEqual(call.call_args.args[0][:6], ['/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/env', '-i'])

            for flag in ('--ignore-scripts', '--package-lock-only', '--git=/usr/bin/false', '--global=false'):
                self.assertIn(flag, run.call_args.args[0])

    @unittest.skipUnless(os.name == 'posix', 'Linux launcher links')
    def test_lighthouse_requires_all_dependencies_before_publishing(self):
        old = self.root / 'previous'
        old.touch(mode=0o755)
        (self.bin / 'lighthouse').symlink_to(old)
        manifest = {
            'name': 'lighthouse', 'version': '13.9.1', 'dependencies': self.dependencies,
            'bin': {'lighthouse': 'cli/index.js'},
        }
        payload = self.root / 'archive'
        archive(payload, [
            ('package/package.json', tarfile.REGTYPE, json.dumps(manifest).encode()),
            ('package/cli/index.js', tarfile.REGTYPE, b'fixture'),
        ])
        req = self.trial('lighthouse', payload.read_bytes())

        with (
            patch.object(update, 'resolve_lighthouse', return_value=self.lock),
            patch.object(update, 'download', side_effect=ValueError('bad dependency checksum')),
            patch.object(update, 'check_cli') as check,
            self.assertRaisesRegex(ValueError, 'dependency checksum'),
        ):
            update.activate(req, cached=payload)
        self.assertEqual((self.bin / 'lighthouse').resolve(), old)
        check.assert_not_called()
        self.assertFalse(any(update.ROOT.iterdir()))

    @unittest.skipUnless(os.name == 'posix', 'Linux launcher links')
    def test_bun_and_bunx_use_the_same_verified_executable(self):
        payload = self.root / 'archive'
        archive(payload, [
            ('package/package.json', tarfile.REGTYPE, json.dumps({'name': update.BUN_PACKAGE, 'version': '1.5.0'}).encode()),
            ('package/bin/bun', tarfile.REGTYPE, b'fixture'),
        ])

        with patch.object(update, 'check_cli') as check:
            update.activate(self.trial('bun', payload.read_bytes()), cached=payload)
        check.assert_called_once()
        self.assertEqual((self.bin / 'bun').resolve(), (self.bin / 'bunx').resolve())

    def test_node_archive_requires_expected_top_directory_and_rejects_escaping_links(self):
        payload = self.root / 'archive'

        for index, (entry, kind) in enumerate((
            ('node-v22.24.1-linux-x64/bin/node', tarfile.REGTYPE),
            ('node-v22.24.0-linux-x64/bin/node', tarfile.SYMTYPE),
        )):
            archive(payload, [(entry, kind, b'')], mode='w:xz')

            with self.assertRaises(ValueError):
                update.unpack(payload, self.root / str(index), npm=False, node_version='22.24.0')

    @unittest.skipUnless(os.name == 'posix', 'Linux launcher links')
    def test_bootstrap_smoke_and_verified_reuse(self):
        prefix = 'node-v22.24.0-linux-x64/'
        payload = self.root / 'archive'
        files = ['bin/node', 'lib/node_modules/npm/bin/npm-cli.js', 'lib/node_modules/npm/bin/npx-cli.js']
        archive(payload, [(prefix + name, tarfile.REGTYPE, b'fixture') for name in files], mode='w:xz')
        req = self.trial('node', payload.read_bytes())

        with patch.object(update, 'download') as transfer, patch.object(update.subprocess, 'run') as check:
            check.return_value = subprocess.CompletedProcess([], 0, stdout='v22.24.0\n')
            update.activate(req, cached=payload)
            update.activate(req)
            transfer.assert_not_called()
            self.assertEqual(check.call_count, 2)

            for name in ('node', 'npm', 'npx'):
                self.assertEqual((self.bin / name).read_bytes(), b'fixture')

    @unittest.skipUnless(os.name == 'posix', 'Linux launcher links')
    def test_rollback_restores_both_node_companion_links(self):
        old = self.root / 'old'
        target = self.root / 'new'
        target.mkdir()
        old.touch(mode=0o755)
        replace = Path.replace

        for name in ('node', 'npm', 'npx'):
            (self.bin / name).symlink_to(old)
            (target / name).touch(mode=0o755)

        def faulty(path, destination):
            if destination == self.bin / 'node':
                raise OSError('fixture')

            return replace(path, destination)

        with patch.object(Path, 'replace', faulty), self.assertRaisesRegex(OSError, 'fixture'):
            update.publish('node', target / 'node')

        for name in ('node', 'npm', 'npx'):
            self.assertEqual((self.bin / name).resolve(), old)


class ActivationTests(unittest.TestCase):
    def test_new_direct_sources_and_grok_decompression(self):
        trial = {
            'Id': 'grok',
            'Version': '1.2.3',
            'Artifacts': [
                {
                    'Url': 'https://storage.googleapis.com/grok-build-public-artifacts/cli/grok-1.2.3-linux-x86_64.gz?generation=123',
                    'Hash': '1' * 64,
                }
            ],
        }
        tool, version, assets = update.sources(trial)

        with self.assertRaises(ValueError):
            update.sources({**trial, 'Id': 'antigravity'})

        with self.assertRaises(ValueError):
            update.sources(
                {**trial, 'Artifacts': [{'Url': assets[0]['Url'].split('?')[0], 'Hash': '1' * 64}]}
            )
        body = b'fixture grok executable'

        def download(asset, target):
            target.write_bytes(gzip.compress(body))

        with tempfile.TemporaryDirectory() as temp, patch.object(update, 'download', download):
            root = Path(temp)
            stage = root / 'valid'
            stage.mkdir()
            entry = update.layout(tool, version, assets, stage)
            self.assertEqual(entry, Path('app/grok'))
            self.assertEqual((stage / 'release' / entry).read_bytes(), body)
            stage = root / 'oversized'
            stage.mkdir()

            with (
                patch.object(update, 'BYTES_LIMIT', len(body) - 1),
                self.assertRaisesRegex(ValueError, 'size limit'),
            ):
                update.layout(tool, version, assets, stage)

    def test_exact_publisher_urls_and_hash(self):
        trial = request()
        self.assertEqual(update.sources(trial)[:2], ('agy', '1.5.26'))

        with self.assertRaises(ValueError):
            update.sources({**trial, 'Version': '1.5.25'})
        trial['Artifacts'][0]['Url'] += '?mirror=true'

        with self.assertRaises(ValueError):
            update.sources(trial)
        trial = request()
        trial['Artifacts'][0]['Hash'] = '1' * 64

        with self.assertRaises(ValueError):
            update.sources(trial)

    def test_download_digest(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / 'download'
            body = b'fixture'
            path.write_bytes(body)
            artifact = request()['Artifacts'][0]

            with patch.object(update.subprocess, 'run') as run:
                with self.assertRaisesRegex(ValueError, 'checksum'):
                    update.download(artifact, path)
                artifact['Hash'] = hashlib.sha512(body).hexdigest()
                update.download(artifact, path)
                self.assertIn('--max-time', run.call_args.args[0])

    def test_streamed_download_reports_real_bytes_and_keeps_checksum_check(self):
        body = b'fixture archive'
        asset = request()['Artifacts'][0]
        asset['Hash'] = hashlib.sha512(body).hexdigest()

        with tempfile.TemporaryDirectory() as temp, patch.object(update.subprocess, 'Popen') as launch:
            path = Path(temp) / 'archive'
            process = launch.return_value.__enter__.return_value

            def wait(timeout):
                if not path.exists():
                    path.write_bytes(body[:3])
                    raise subprocess.TimeoutExpired('fixture', timeout)
                path.write_bytes(body)
                return 0

            process.wait.side_effect = wait
            seen = []
            update.download(asset, path, seen.append)
            self.assertEqual(seen, [3, len(body)])
            self.assertIn('--max-filesize', launch.call_args.args[0])
            asset['Hash'] = '0' * 128

            with self.assertRaisesRegex(ValueError, 'checksum'):
                update.download(asset, path, seen.append)

            process.wait.side_effect = None
            process.wait.return_value = 22

            with self.assertRaises(subprocess.CalledProcessError):
                update.download(asset, path, seen.append)

    def test_totals_include_previous_archives_and_windows_verification(self):
        for tool, sizes, initial, expected in (
            ('codex', (7, 11), 0, 18),
            ('codex', (7, None), 0, 0),
            ('antigravity', (7,), 7, 14),
        ):
            assets = [{'Size': size} for size in sizes]

            def receive(asset, path, progress):
                length = 11 if asset is assets[-1] and len(assets) == 2 else 7
                path.write_bytes(b'x' * length)
                progress(length)

            result = io.StringIO()
            with (
                self.subTest(tool=tool, sizes=sizes), tempfile.TemporaryDirectory() as temp,
                patch.object(update, 'download', receive), patch.object(update, 'unpack'),
                patch.object(update, 'stage_desktop', create=True, return_value=Path('bin/antigravity-ide')),
                redirect_stdout(result),
            ):
                if tool == 'codex':
                    # The empty fixture archives have no package manifest.
                    with self.assertRaises(FileNotFoundError):
                        update.layout(tool, '1.0.1', assets, Path(temp), report=True)
                else:
                    update.layout(tool, '1.0.1', assets, Path(temp), report=True)

                counts = [initial, initial + 7]
                if len(assets) == 2:
                    counts.append(18)
                lines = [f'download {n} {expected}' for n in counts]
                if expected == 0:
                    lines.append('download 18 18')
                self.assertEqual(result.getvalue().splitlines(), lines)

    def test_existing_guest_release_only_counts_windows_transfer(self):
        trial = {
            'Id': 'grok', 'Version': '1.2.3', 'ReportProgress': True,
            'Artifacts': [{
                'Url': 'https://storage.googleapis.com/grok-build-public-artifacts/cli/grok-1.2.3-linux-x86_64.gz?generation=123',
                'Hash': '1' * 64, 'Size': 51,
            }],
        }
        key = hashlib.sha256(('1' * 64).encode()).hexdigest()

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / f'grok-1.2.3-{key}').mkdir()
            result = io.StringIO()
            with (
                patch.object(update, 'ROOT', root), patch.object(update, 'require_installed'),
                patch.object(update, 'layout') as transfer,
                patch.object(update, 'check_cli', side_effect=ValueError('fixture check')),
                redirect_stdout(result), self.assertRaisesRegex(ValueError, 'fixture check'),
            ):
                update.activate(trial)
            transfer.assert_not_called()
            self.assertEqual(result.getvalue(), 'download 51 51\n')

    def test_archive_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / 'package.tgz'
            archive(path, [('package/bin/codex.js', tarfile.REGTYPE, b'fixture')])
            update.unpack(path, root / 'good', npm=True)
            self.assertEqual((root / 'good/bin/codex.js').read_bytes(), b'fixture')

            for index, (entry, kind) in enumerate(
                [
                    ('../outside', tarfile.REGTYPE),
                    ('pkg/name', tarfile.REGTYPE),
                    ('package/link', tarfile.SYMTYPE),
                    ('package/linked', tarfile.LNKTYPE),
                    ('package/fifo', tarfile.FIFOTYPE),
                ]
            ):
                archive(path, [(entry, kind, b'')])

                with self.subTest(entry=entry), self.assertRaises(ValueError):
                    update.unpack(path, root / f'bad{index}', npm=True)
            self.assertFalse((root / 'outside').exists())

    def test_codex_platform_pair(self):
        trial = {
            'Id': 'codex',
            'Version': '0.174.0',
            'Artifacts': [
                {
                    'Url': 'https://github.com/openai/codex/releases/download/rust-v0.174.0/'
                    + name,
                    'Hash': '1' * 64,
                }
                for name in ('codex-npm-0.174.0.tgz', 'codex-npm-linux-x64-0.174.0.tgz')
            ],
        }
        tool, version, assets = update.sources(trial)
        main = {
            'name': '@openai/codex',
            'version': version,
            'optionalDependencies': {
                '@openai/codex-linux-x64': 'npm:@openai/codex@0.174.0-linux-x64'
            },
        }
        native = {'name': '@openai/codex', 'version': version + '-linux-x64'}

        def download(asset, target):
            manifest = native if asset is assets[1] else main
            entries = [('package/package.json', tarfile.REGTYPE, json.dumps(manifest).encode())]

            if manifest is main:
                entries.append(('package/bin/codex.js', tarfile.REGTYPE, b'fixture'))
            archive(target, entries)

        with tempfile.TemporaryDirectory() as temp, patch.object(update, 'download', download):
            root = Path(temp)
            valid, incompatible = root / 'valid', root / 'incompatible'
            valid.mkdir()
            incompatible.mkdir()

            with patch.object(Path, 'symlink_to', autospec=True) as link:
                entry = update.layout(tool, version, assets, valid)
                self.assertEqual((valid / 'release' / entry).read_bytes(), b'fixture')
                location, target = link.call_args.args
                self.assertEqual(
                    (location.parent / target).resolve(), (valid / 'release/platform').resolve()
                )
                main['dependencies'] = {'new-runtime': '1.0'}

                with self.assertRaisesRegex(ValueError, 'different installer'):
                    update.layout(tool, version, assets, incompatible)
                self.assertEqual(link.call_count, 1)

    def test_activation_retry(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            updates, launchers = root / 'updates', root / 'bin'
            launchers.mkdir()
            app = launchers / 'agy'
            app.write_text('previous')
            app.chmod(0o755)

            def download(artifact, target):
                archive(target, [('antigravity', tarfile.REGTYPE, b'release')])

            trial = request()

            with (
                patch.object(update, 'ROOT', updates),
                patch.object(update, 'BIN', launchers),
                patch.object(update, 'download', download),
                patch.object(update.subprocess, 'run') as smoke,
            ):
                smoke.return_value = subprocess.CompletedProcess([], 0, stdout='unexpected')

                with self.assertRaisesRegex(ValueError, 'expected release'):
                    update.activate(trial)
                self.assertEqual(app.read_text(), 'previous')
                self.assertEqual(list(updates.iterdir()), [])
                self.assertEqual(
                    smoke.call_args.args[0][:4], ['/usr/sbin/runuser', '-u', 'agent', '--']
                )
                smoke.return_value = subprocess.CompletedProcess([], 0, stdout='agy 1.5.26\n')

                try:
                    update.activate(trial)
                except OSError as exc:
                    if getattr(exc, 'winerror', None) == 1314:
                        self.skipTest(
                            'Windows test account cannot create symlinks. Smoke and rollback were checked.'
                        )
                    raise
                self.assertTrue(app.is_symlink())
                self.assertEqual(app.read_bytes(), b'release')
                update.activate(trial)
                self.assertEqual(app.read_bytes(), b'release')

    def test_removed_tool_cannot_be_reinstalled_by_an_old_offer(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            launchers = root / 'bin'
            launchers.mkdir()
            app = launchers / 'agy'
            updates = root / 'updates'

            with patch.object(update, 'ROOT', updates), patch.object(update, 'BIN', launchers):
                with (
                    patch.object(update, 'download') as download,
                    self.assertRaisesRegex(ValueError, 'no longer installed'),
                ):
                    update.activate(request())
                download.assert_not_called()
                self.assertFalse(updates.exists())
                app.write_text('previous')
                app.chmod(0o755)

                def download_bundle(artifact, target):
                    archive(target, [('antigravity', tarfile.REGTYPE, b'release')])

                with (
                    patch.object(update, 'download', download_bundle),
                    patch.object(update, 'check_cli', side_effect=lambda *args: app.unlink()),
                ):
                    with self.assertRaisesRegex(ValueError, 'no longer installed'):
                        update.activate(request())
                self.assertFalse(app.exists())
                self.assertEqual(list(updates.iterdir()), [])


if __name__ == '__main__':
    unittest.main()
