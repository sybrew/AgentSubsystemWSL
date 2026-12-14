"""Drive the release CLI and HTTP adapter with an offline GitHub API."""

import hashlib
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.parse import parse_qs, urlsplit
from urllib.request import HTTPRedirectHandler

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'build'))
import draft as release_draft


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        root = Path(fixture.name)
        (root / 'windows').mkdir()
        (root / 'windows/Launcher.cs').write_text(
            '[assembly: AssemblyInformationalVersion( "1.2.3" )]\n', encoding='utf-8',
        )
        self.enterContext(patch.object(release_draft, 'ROOT', root))
        self.http = self.enterContext(patch.object(release_draft, 'urlopen', side_effect=self.respond))
        self.directory = root / 'tested packages'
        self.directory.mkdir()
        self.files = {}
        self.draft = None
        self.uploads = {}
        self.downloads = []
        self.tag_commit = 'a' * 40
        self.tag_object = None
        self.env = {
            'GITHUB_EVENT_NAME': 'push', 'GITHUB_REF': 'refs/tags/v1.2.3',
            'GITHUB_REPOSITORY': 'example/fixture', 'GH_TOKEN': 'test-token',
            'TESTED_COMMIT': self.tag_commit, 'SIGNED_MENU': 'true',
        }

        for suffix in ('-setup.exe', '.msi', '-portable.zip'):
            name = 'AgentSubSystem-1.2.3-windows-x64' + suffix
            self.files[name] = b'\x00\xff' + name.encode('ascii')
        checksums = ''.join(f'{hashlib.sha256(data).hexdigest()}  {name}\n' for name, data in self.files.items())
        self.files['SHA256SUMS.txt'] = checksums.encode('ascii')

        for name, data in self.files.items():
            (self.directory / name).write_bytes(data)

    def invoke(self, *args):
        output = io.StringIO()

        with patch.dict(os.environ, self.env, clear=True), patch.object(sys, 'argv', ['draft.py', *args]):
            with redirect_stdout(output):
                release_draft.main()
        return output.getvalue().strip()

    def respond(self, request, timeout):
        url = urlsplit(request.full_url)
        method = request.get_method()
        route = url.path.removeprefix('/repos/example/fixture/')
        query = parse_qs(url.query)
        self.assertEqual(url.scheme, 'https')
        self.assertTrue(url.path.startswith('/repos/example/fixture/'))
        self.assertEqual(request.get_header('Authorization'), 'Bearer test-token')
        self.assertGreater(timeout, 0)

        if url.hostname == 'uploads.github.com':
            self.assertEqual((method, route), ('POST', 'releases/42/assets'))
            self.assertEqual(request.get_header('Content-type'), 'application/octet-stream')
            name, = query['name']
            self.assertNotIn(name, self.uploads)
            self.assertEqual(request.data, self.files[name])
            self.uploads[name] = request.data
            asset = {
                'id': len(self.uploads), 'name': name, 'size': len(request.data), 'state': 'uploaded',
                'digest': f'sha256:{hashlib.sha256(request.data).hexdigest()}',
            }
            self.draft['assets'].append(asset)
            return io.BytesIO(json.dumps(asset).encode())

        self.assertEqual(url.hostname, 'api.github.com')

        if method == 'GET' and route == 'releases':
            self.assertEqual(query['per_page'], ['100'])
            self.assertIn(query['page'], (['1'], ['2']))
            result = [self.draft] if self.draft else []

            if query['page'] == ['1']:
                result = [{'tag_name': f'v0.0.{index}'} for index in range(100)]
        elif method == 'GET' and route == 'commits/refs/tags/v1.2.3':
            # The fully qualified ref resolves both kinds of tag to the commit.
            result = {'sha': self.tag_commit}
        elif method == 'GET' and route == 'commits/tags/v1.2.3' and self.tag_object:
            body = json.dumps({'message': 'No commit found for SHA: tags/v1.2.3'}).encode()
            raise HTTPError(request.full_url, 422, 'Unprocessable Entity', {}, io.BytesIO(body))
        elif method == 'GET' and route.startswith('releases/assets/'):
            self.assertEqual(request.get_header('Accept'), 'application/octet-stream')
            asset, = [a for a in self.draft['assets'] if a['name'] == 'SHA256SUMS.txt']
            self.assertEqual(route, f"releases/assets/{asset['id']}")
            redirected = HTTPRedirectHandler().redirect_request(
                request, None, 302, 'Found', {}, 'https://storage.example.invalid/download',
            )
            self.assertFalse(redirected.has_header('Authorization'))
            self.downloads.append(asset['name'])
            return io.BytesIO(self.uploads[asset['name']])
        elif method == 'POST' and route == 'releases/generate-notes':
            self.assertEqual(json.loads(request.data), {'tag_name': 'v1.2.3'})
            result = {'body': 'Changes from the previous release'}
        elif method == 'POST' and route == 'releases':
            self.assertIsNone(self.draft)
            self.assertEqual(request.get_header('Content-type'), 'application/json')
            data = json.loads(request.data)
            self.assertIs(data['draft'], True)
            self.assertIs(data['prerelease'], False)
            self.assertEqual(data['tag_name'], 'v1.2.3')
            self.assertIn('1.2.3', data['name'])
            self.assertIn('Changes from the previous release', data['body'])
            self.assertIn('EXE or MSI, open **Set up AgentSubSystem** from Start', data['body'])
            self.assertIn(r'`.\Setup.cmd -Repair`', data['body'])
            self.draft = dict(data, id=42, assets=[], html_url='https://github.com/example/fixture/releases/42')
            result = self.draft
        else:
            self.fail(f'Unexpected request: {method} {route}')
        return io.BytesIO(json.dumps(result).encode())

    def test_lightweight_tag_creates_draft_and_reads_back_manifest(self):
        self.assertEqual(self.invoke('--check-version'), 'v1.2.3')
        self.http.assert_not_called()
        self.invoke(str(self.directory))
        self.assertTrue(self.draft['draft'])
        self.assertFalse(self.draft['prerelease'])
        self.assertEqual(self.uploads, self.files)
        self.assertEqual(self.downloads, ['SHA256SUMS.txt'])

    def test_annotated_tag_requires_the_commit_not_the_tag_object(self):
        self.tag_object = 'c' * 40
        self.env['TESTED_COMMIT'] = self.tag_object

        with self.assertRaisesRegex(RuntimeError, 'tested commit'):
            self.invoke(str(self.directory))
        self.assertIsNone(self.draft)
        self.assertFalse(self.uploads)
        self.assertTrue(all(call.args[0].get_method() == 'GET' for call in self.http.call_args_list))

        self.env['TESTED_COMMIT'] = self.tag_commit
        self.invoke(str(self.directory))
        self.assertEqual(self.uploads, self.files)
        self.assertEqual(self.downloads, ['SHA256SUMS.txt'])

    def test_sha256_push_creates_draft_and_reads_back_manifest(self):
        self.tag_commit = 'b' * 64
        self.env['TESTED_COMMIT'] = self.tag_commit
        self.invoke(str(self.directory))
        self.assertTrue(self.draft['draft'])
        self.assertEqual(self.uploads, self.files)
        self.assertEqual(self.downloads, ['SHA256SUMS.txt'])

    def test_tag_requires_a_nonempty_exact_match_before_creating_a_draft(self):
        for size in (40, 64):
            self.tag_commit = 'a' * size

            for tested in ('', 'a' * (size - 1), 'a' * (size - 1) + 'b', 'a' * (size + 1)):
                self.env['TESTED_COMMIT'] = tested

                with self.subTest(size=size, tested=tested), self.assertRaises(RuntimeError):
                    self.invoke(str(self.directory))
                self.assertIsNone(self.draft)
                self.assertFalse(self.uploads)

    def test_missing_ids_cannot_match(self):
        self.tag_commit = ''
        self.env['TESTED_COMMIT'] = ''

        with self.assertRaises(RuntimeError):
            self.invoke(str(self.directory))
        self.assertIsNone(self.draft)

    def test_unsigned_push_creates_regular_draft_with_extension_disclosure(self):
        self.env['SIGNED_MENU'] = 'false'
        self.invoke(str(self.directory))
        self.assertTrue(self.draft['draft'])
        self.assertFalse(self.draft['prerelease'])
        self.assertIn('unsigned', self.draft['body'])
        self.assertNotIn('preview', self.draft['body'].lower())
        self.assertEqual(self.downloads, ['SHA256SUMS.txt'])

    def test_unsigned_push_uses_maintainer_draft_on_second_page(self):
        self.tag_commit = 'c' * 64
        self.env['TESTED_COMMIT'] = self.tag_commit
        self.env['SIGNED_MENU'] = 'false'
        self.draft = {
            'id': 42, 'tag_name': 'v1.2.3', 'body': 'My release', 'draft': True,
            'prerelease': False, 'assets': [], 'html_url': 'https://github.com/example/fixture/releases/42',
        }
        self.invoke(str(self.directory))
        self.assertTrue(self.draft['draft'])
        self.assertFalse(self.draft['prerelease'])
        self.assertEqual(self.draft['body'], 'My release')
        self.assertEqual(self.uploads, self.files)
        self.invoke(str(self.directory))
        self.assertEqual(self.downloads, ['SHA256SUMS.txt', 'SHA256SUMS.txt'])

    def test_manual_build_only_resolves_the_source_version(self):
        self.env = {'GITHUB_EVENT_NAME': 'workflow_dispatch', 'GITHUB_REF': 'refs/heads/main'}
        self.assertEqual(self.invoke('--check-version'), 'v1.2.3')

        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as failure:
            self.invoke(str(self.directory))
        self.assertNotEqual(failure.exception.code, 0)
        self.http.assert_not_called()

    def test_wrong_ref_rejected_before_github_access(self):
        for ref in ('refs/tags/v1.2.4', 'refs/tags/1.2.3', 'refs/heads/v1.2.3'):
            self.env['GITHUB_REF'] = ref

            with self.subTest(ref=ref), self.assertRaises(ValueError):
                self.invoke(str(self.directory))
        self.http.assert_not_called()

    def test_lookup_failure_cannot_create_another_draft(self):
        error = HTTPError('https://api.github.com/', 403, 'Forbidden', {}, None)
        self.addCleanup(error.close)
        self.http.side_effect = error

        with self.assertRaisesRegex(RuntimeError, 'GET /repos/example/fixture/releases .*403'):
            self.invoke(str(self.directory))
        self.http.assert_called_once()
        self.assertEqual(self.http.call_args.args[0].get_method(), 'GET')

    def test_failed_tag_lookup_reports_github_message_and_stops_before_writes(self):
        def missing_tag(request, timeout):
            if '/commits/' in request.full_url:
                body = io.BytesIO(b'{"message":"No commit found for SHA: refs/tags/v1.2.3"}')
                raise HTTPError(request.full_url, 422, 'Unprocessable Entity', {}, body)
            return self.respond(request, timeout)

        self.http.side_effect = missing_tag
        with self.assertRaises(RuntimeError) as failure:
            self.invoke(str(self.directory))
        message = str(failure.exception)
        self.assertIn('GET /repos/example/fixture/commits/refs/tags/v1.2.3', message)
        self.assertIn('HTTP 422', message)
        self.assertIn('No commit found for SHA: refs/tags/v1.2.3', message)
        self.assertTrue(all(call.args[0].get_method() == 'GET' for call in self.http.call_args_list))

    def test_duplicate_upload_identifies_the_validation_error_without_the_query(self):
        client = release_draft.GitHub('example/fixture', 'test-token')
        body = io.BytesIO(json.dumps({
            'message': 'Validation Failed',
            'errors': [{'resource': 'ReleaseAsset', 'field': 'name', 'code': 'already_exists'}],
        }).encode())

        def duplicate(request, timeout):
            raise HTTPError(request.full_url, 422, 'Unprocessable Entity', {}, body)

        self.http.side_effect = duplicate
        with self.assertRaises(RuntimeError) as failure:
            client.upload(42, self.directory / 'SHA256SUMS.txt')
        message = str(failure.exception)
        self.assertIn('POST /repos/example/fixture/releases/42/assets', message)
        self.assertIn('HTTP 422', message)
        self.assertIn('Validation Failed', message)
        self.assertIn('ReleaseAsset.name already_exists', message)
        self.assertNotIn('?name=', message)
        self.assertTrue(body.closed)

    def test_failed_redirect_does_not_log_the_signed_location_or_response(self):
        client = release_draft.GitHub('example/fixture', 'test-token')
        body = io.BytesIO(b'{"message":"private response"}')
        url = 'https://storage.example.invalid/download?sig=private'
        self.http.side_effect = HTTPError(url, 403, 'private reason', {}, body)
        with self.assertRaises(RuntimeError) as failure:
            client.download(42, {'id': 12})
        message = str(failure.exception)
        self.assertIn('GET /repos/example/fixture/releases/assets/12', message)
        self.assertIn('HTTP 403', message)
        self.assertNotIn('private', message)
        self.assertNotIn('storage.example.invalid', message)
        self.assertTrue(body.closed)

    def test_malformed_or_sensitive_error_bodies_keep_only_safe_context(self):
        client = release_draft.GitHub('example/fixture', 'test-token')
        url = 'https://api.github.com/repos/example/fixture/releases/generate-notes'
        expected = 'GitHub POST /repos/example/fixture/releases/generate-notes returned HTTP 502.'

        for data in (b'<html>private</html>', b'[]', b'{"message":42,"errors":null}',
                     b'{"message":"test-token"}', b'{"message":"https://storage.invalid/?sig=private"}',
                     b'{"message":"Bearer private","errors":[null,{"message":"private"}]}',
                     b'{"message":"private\\n::warning::unsafe"}', b'{"message":"' + b'x' * 9000 + b'"}'):
            self.http.side_effect = HTTPError(url, 502, 'private reason', {}, io.BytesIO(data))
            with self.subTest(data=data[:32]), self.assertRaises(RuntimeError) as failure:
                client.notes('v1.2.3')
            self.assertEqual(str(failure.exception), expected)

    def test_actions_error_stays_in_one_annotation_and_keeps_the_artifact_link(self):
        output = io.StringIO()
        with patch.dict(os.environ, {'ARTIFACT_URL': 'https://github.com/example/fixture/artifacts/1'}):
            with redirect_stdout(output):
                release_draft.report_error(RuntimeError('bad%0A\r\n::warning::extra'))
        self.assertEqual(output.getvalue().splitlines(), [
            '::error::bad%250A%0D%0A::warning::extra Tested packages: https://github.com/example/fixture/artifacts/1',
        ])


if __name__ == '__main__':
    unittest.main()
