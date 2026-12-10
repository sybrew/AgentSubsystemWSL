"""Fixture-only tests for installing provider releases. No distro or network required."""

import hashlib
import gzip
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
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


def archive(path, entries):
    with tarfile.open(path, 'w:gz') as tgz:
        for name, kind, body in entries:
            info = tarfile.TarInfo(name)
            info.type, info.mode = kind, 0o755
            info.size = len(body) if kind == tarfile.REGTYPE else 0
            tgz.addfile(info, io.BytesIO(body))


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
