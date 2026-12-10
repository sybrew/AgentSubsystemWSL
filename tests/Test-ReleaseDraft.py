"""Exercise the release decision and integrity checks against an in-memory GitHub fixture."""

import hashlib
import io
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from copy import deepcopy
from itertools import combinations
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'build'))
from draft import prepare


TAG = 'v1.2.3'
COMMIT = 'a' * 40
STEM = 'AgentSubSystem-1.2.3-windows-x64'
EXE, MSI, ZIP = (STEM + suffix for suffix in ('-setup.exe', '.msi', '-portable.zip'))
MANIFEST = 'SHA256SUMS.txt'
FAILURE = (ValueError, RuntimeError)


def packages(build):
    files = {name: f'{build} {name}'.encode('ascii') for name in (EXE, MSI, ZIP)}
    checksums = ''.join(f'{hashlib.sha256(data).hexdigest()}  {name}\n' for name, data in files.items())
    files[MANIFEST] = checksums.encode('ascii')
    return files


class FixtureGitHub:
    repo = 'example/fixture'
    server = 'https://github.com'
    commit = COMMIT

    def __init__(self):
        self.records = []
        self.contents = {}
        self.writes = []

    def releases(self):
        return deepcopy(self.records)

    def tag_commit(self, tag):
        assert tag == TAG
        return self.commit

    def notes(self, tag):
        assert tag == TAG
        return 'Generated changelog'

    def seed(self, files, *, draft=True, tag=TAG):
        release = {
            'id': 42 + len(self.records), 'tag_name': tag, 'draft': draft, 'prerelease': False,
            'body': 'Maintainer notes', 'name': 'Custom title', 'assets': [],
            'html_url': f'{self.server}/{self.repo}/releases/tag/{tag}',
        }
        self.records.append(release)

        for name, data in files.items():
            self.attach(release, name, data)
        return release

    def attach(self, release, name, data):
        asset_id = len(self.contents) + 1
        self.contents[asset_id] = data
        release['assets'].append({
            'id': asset_id, 'name': name, 'size': len(data), 'state': 'uploaded',
            'digest': f'sha256:{hashlib.sha256(data).hexdigest()}',
        })

    def create(self, tag, title, notes):
        self.writes.append('create')
        release = self.seed({}, tag=tag)
        release.update(name=title, body=notes)
        return deepcopy(release)

    def upload(self, release_id, path):
        self.writes.append(path.name)
        release = next(item for item in self.records if item['id'] == release_id)
        assert release['draft']
        assert all(asset['name'] != path.name for asset in release['assets'])
        self.attach(release, path.name, path.read_bytes())

    def download(self, release_id, asset):
        release = next(item for item in self.records if item['id'] == release_id)
        assert asset in release['assets']
        return self.contents[asset['id']]


class DraftTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.directory = Path(folder.name)
        self.build = packages('tested')
        self.client = FixtureGitHub()

        for name, data in self.build.items():
            (self.directory / name).write_bytes(data)

    def prepare(self, *, signed=True, tag=TAG):
        # Keep simulated workflow notices and URLs out of the release job's logs.
        with redirect_stdout(io.StringIO()):
            prepare(self.client, self.directory, tag, COMMIT, signed)

    def assert_rejected_before_write(self):
        with self.assertRaises(FAILURE):
            self.prepare()
        self.assertEqual(self.client.writes, [])

    def test_tag_creates_only_a_verified_draft(self):
        for signed in (True, False):
            with self.subTest(signed=signed):
                self.client = FixtureGitHub()
                self.prepare(signed=signed)
                release, = self.client.records
                self.assertTrue(release['draft'])
                self.assertFalse(release['prerelease'])
                self.assertCountEqual(self.client.writes, ['create', *self.build])
                self.assertEqual(self.client.writes[-1], MANIFEST)
                self.assertIn('Generated changelog', release['body'])

                self.assertIn('**Assets**', release['body'])
                self.assertNotIn('/releases/download/', release['body'])

                for label in ('Setup EXE', 'MSI', 'Portable ZIP'):
                    self.assertIn(f'- **{label}**', release['body'])
                    self.assertNotIn(f'[{label}](', release['body'])

                if not signed:
                    self.assertIn('unsigned', release['body'].lower())

    def test_draft_recovery_preserves_notes_and_matching_assets(self):
        for count in range(len(self.build)):
            for present in combinations(self.build, count):
                with self.subTest(present=present):
                    self.client = FixtureGitHub()
                    release = self.client.seed({name: self.build[name] for name in present})
                    self.prepare()
                    self.assertCountEqual(self.client.writes, self.build.keys() - set(present))
                    self.assertTrue(release['draft'])
                    self.assertEqual(release['name'], 'Custom title')
                    self.assertEqual(release['body'], 'Maintainer notes')

    def test_interrupted_upload_resumes_using_original_files(self):
        upload = self.client.upload

        def interrupt(release_id, path):
            upload(release_id, path)
            raise RuntimeError('Lost connection after upload')

        with patch.object(self.client, 'upload', interrupt), self.assertRaisesRegex(RuntimeError, 'Lost connection'):
            self.prepare()
        self.prepare()
        self.assertCountEqual(self.client.writes, ['create', *self.build])

    def test_existing_draft_preserves_maintainer_release_status(self):
        for prerelease in (False, True):
            with self.subTest(prerelease=prerelease):
                self.client = FixtureGitHub()
                release = self.client.seed({})
                release['prerelease'] = prerelease
                self.prepare(signed=False)
                self.assertTrue(release['draft'])
                self.assertEqual(release['prerelease'], prerelease)
                self.assertEqual(release['body'], 'Maintainer notes')
                self.assertCountEqual(self.client.writes, self.build)

    def test_partial_draft_from_another_build_is_preserved(self):
        self.client.seed({MSI: packages('previous')[MSI]})
        self.assert_rejected_before_write()

    def test_complete_releases_use_their_own_checksums_on_rebuild(self):
        for draft in (True, False):
            with self.subTest(draft=draft):
                self.client = FixtureGitHub()
                self.client.seed(packages('previous'), draft=draft)
                self.prepare()
                self.assertEqual(self.client.writes, [])

    def test_complete_unsigned_draft_can_be_verified_after_clearing_prerelease(self):
        release = self.client.seed(self.build)
        release['prerelease'] = True
        self.prepare(signed=False)
        release['prerelease'] = False
        self.prepare(signed=False)
        self.assertFalse(release['prerelease'])
        release['draft'] = False
        self.prepare(signed=False)
        self.assertEqual(self.client.writes, [])

        self.client = FixtureGitHub()
        self.client.seed(packages('previous'))
        self.prepare(signed=False)
        self.assertEqual(self.client.writes, [])

    def test_complete_release_rejects_mixed_build_even_with_four_valid_asset_digests(self):
        for draft in (True, False):
            for name in self.build:
                with self.subTest(draft=draft, replaced=name):
                    self.client = FixtureGitHub()
                    mixed = {**self.build, name: packages('different')[name]}
                    self.client.seed(mixed, draft=draft)
                    self.assert_rejected_before_write()

    def test_invalid_remote_metadata(self):
        for change in ({'state': 'starter'}, {'size': 0}, {'digest': None}, {'digest': 'sha256:invalid'},
                       {'digest': 'sha256:' + '0' * 64}, {'name': EXE}):
            for name in (MSI, MANIFEST):
                with self.subTest(name=name, change=change):
                    self.client = FixtureGitHub()
                    release = self.client.seed(self.build)
                    asset = next(item for item in release['assets'] if item['name'] == name)
                    asset.update(change)
                    self.assert_rejected_before_write()

    def test_corrupt_manifest_download(self):
        self.client.seed(packages('previous'))

        with patch.object(self.client, 'download', return_value=packages('other')[MANIFEST]):
            self.assert_rejected_before_write()

    def test_self_consistent_manifest_digest_with_invalid_contents(self):
        manifest = self.build[MANIFEST]

        for invalid in (manifest + manifest, manifest.splitlines(True)[0], manifest.replace(b'  ', b'  ../')):
            with self.subTest(contents=invalid):
                self.client = FixtureGitHub()
                self.client.seed({**self.build, MANIFEST: invalid})
                self.assert_rejected_before_write()

    def test_unexpected_release_files(self):
        for draft in (True, False):
            with self.subTest(draft=draft):
                self.client = FixtureGitHub()
                self.client.seed({**self.build, 'unexpected.exe': b'extra'}, draft=draft)
                self.assert_rejected_before_write()

    def test_incomplete_published_release(self):
        for files in ({}, {MANIFEST: self.build[MANIFEST]}):
            with self.subTest(files=list(files)):
                self.client = FixtureGitHub()
                self.client.seed(files, draft=False)
                self.assert_rejected_before_write()

    def test_moved_tag(self):
        self.client.commit = 'b' * 40
        self.assert_rejected_before_write()

    def test_tag_moves_while_generating_notes(self):
        def move_tag(tag):
            self.client.commit = 'b' * 40
            return 'Generated changelog'

        with patch.object(self.client, 'notes', move_tag):
            self.assert_rejected_before_write()

    def test_alias_or_duplicate_release(self):
        for tags in (('1.2.3',), (TAG, '1.2.3'), (TAG, TAG)):
            with self.subTest(tags=tags):
                self.client = FixtureGitHub()

                for tag in tags:
                    self.client.seed({}, tag=tag)
                self.assert_rejected_before_write()

    def test_tag_without_version_prefix(self):
        with self.assertRaises(FAILURE):
            self.prepare(tag='1.2.3')
        self.assertEqual(self.client.writes, [])

    def test_invalid_local_files(self):
        for name, data in self.build.items():
            path = self.directory / name

            with self.subTest(missing=name):
                path.unlink()
                self.assert_rejected_before_write()

            with self.subTest(corrupt=name):
                path.write_bytes(data + b'changed')
                self.assert_rejected_before_write()
            path.write_bytes(data)

    def test_unexpected_local_file(self):
        (self.directory / 'unexpected.exe').write_bytes(b'extra')
        self.assert_rejected_before_write()

    def test_post_upload_verification(self):
        upload = self.client.upload

        def corrupt(release_id, path):
            upload(release_id, path)
            self.client.records[0]['assets'][-1]['digest'] = 'sha256:' + '0' * 64

        with patch.object(self.client, 'upload', corrupt), self.assertRaises(FAILURE):
            self.prepare()
        self.assertTrue(self.client.records[0]['draft'])

    def test_maintainer_can_clear_prerelease_during_upload(self):
        release = self.client.seed({})
        release['prerelease'] = True
        upload = self.client.upload

        def clear_prerelease(release_id, path):
            upload(release_id, path)
            release['prerelease'] = False

        with patch.object(self.client, 'upload', clear_prerelease):
            self.prepare(signed=False)
        self.assertFalse(release['prerelease'])
        self.assertCountEqual(self.client.writes, self.build)

    def test_concurrent_changes_during_upload(self):
        for change in ('publish', 'replace', 'move tag', 'disappear'):
            with self.subTest(change=change):
                self.client = FixtureGitHub()
                upload = self.client.upload

                def race(release_id, path):
                    upload(release_id, path)
                    release = self.client.records[0]

                    if len(release['assets']) < len(self.build):
                        return

                    if change == 'publish':
                        release['draft'] = False
                    elif change == 'replace':
                        release['id'] += 1
                    elif change == 'move tag':
                        self.client.commit = 'b' * 40
                    else:
                        self.client.records.clear()

                with patch.object(self.client, 'upload', race), self.assertRaises(FAILURE):
                    self.prepare(signed=False)


if __name__ == '__main__':
    unittest.main()
