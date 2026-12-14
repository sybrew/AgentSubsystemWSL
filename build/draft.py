# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Prepare and verify a draft for manual publication."""

import argparse
import hashlib
import json
import os
import re
from http.client import HTTPException
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import quote
from urllib.request import Request, urlopen

from release import ROOT, release_version


MANIFEST = 'SHA256SUMS.txt'


def workflow_tag(event, ref):
    """Use the launcher's source version for both rehearsals and tag builds."""
    source = (ROOT / 'windows/Launcher.cs').read_text(encoding='utf-8')
    version, = re.findall(r'AssemblyInformationalVersion\(\s*"([^"]+)"\s*\)', source)
    tag = 'v' + version
    release_version(tag)

    if event == 'workflow_dispatch' or (event == 'push' and ref == 'refs/tags/' + tag):
        return tag
    raise ValueError(f'The pushed tag must match the launcher version {tag}.')


def github_error(request, error, token):
    """Keep the original API operation visible even if a signed download failed."""
    path = request.selector.partition('?')[0]
    summary = f'GitHub {request.get_method()} {path} returned HTTP {error.code}.'
    if error.geturl() != request.full_url:
        return summary + ' The redirected request failed.'

    try:
        data = json.loads(error.read(8192))
    except (ValueError, RecursionError, OSError, HTTPException):
        return summary

    if not isinstance(data, dict):
        return summary

    # Never echo arbitrary response bodies, URLs, credentials or validation values.
    message = data.get('message')
    if (isinstance(message, str) and re.fullmatch(r"[\w .,'()/:+-]{1,240}", message, re.ASCII)
            and '//' not in message and token not in message
            and not re.search(r'\b(?:authorization|bearer|basic|token|password|signature)\b', message, re.I)):
        summary += ' ' + message

    errors = data.get('errors')
    if isinstance(errors, list):
        for item in errors[:3]:
            if not isinstance(item, dict):
                continue
            values = [item.get(key) for key in ('resource', 'field', 'code')]
            if all(isinstance(v, str) and re.fullmatch(r'[A-Za-z0-9_]{1,48}', v) and token not in v for v in values):
                resource, field, code = values
                summary += f' ({resource}.{field} {code})'
    return summary


class GitHub:
    def __init__(self, repo, token):
        if not re.fullmatch(r'[\w.-]+/[\w.-]+', repo) or not token:
            raise ValueError('A GitHub repository and release token are required.')
        self.repo = repo
        self.token = token

    def request(self, route, *, method='GET', data=None, upload=None, download=False):
        host = 'api.github.com'
        headers = {'Accept': 'application/vnd.github+json', 'User-Agent': 'AgentSubSystem-release'}
        body = None

        if upload:
            host = 'uploads.github.com'
            headers['Content-Type'] = 'application/octet-stream'
            body = upload.read_bytes()
        elif download:
            headers['Accept'] = 'application/octet-stream'
        elif data is not None:
            headers['Content-Type'] = 'application/json'
            body = json.dumps(data).encode()

        request = Request(f'https://{host}/repos/{self.repo}/{route}', body, headers, method=method)
        # Release downloads may redirect to a signed storage URL.
        request.add_unredirected_header('Authorization', 'Bearer ' + self.token)

        try:
            with urlopen(request, timeout=90) as response:
                return response.read() if download else json.load(response)
        except HTTPError as error:
            with error:
                raise RuntimeError(github_error(request, error, self.token)) from None

    def releases(self):
        page = 1

        while True:
            batch = self.request(f'releases?per_page=100&page={page}')
            yield from batch

            if len(batch) < 100:
                return
            page += 1

    def tag_commit(self, tag):
        # The full ref resolves annotated and lightweight tags to the commit.
        return self.request(f'commits/refs/tags/{tag}')['sha']

    def notes(self, tag):
        result = self.request('releases/generate-notes', method='POST', data={'tag_name': tag})
        return result['body']

    def create(self, tag, title, notes):
        return self.request('releases', method='POST', data={
            'tag_name': tag, 'name': title, 'body': notes, 'draft': True, 'prerelease': False,
        })

    def upload(self, release_id, path):
        route = f'releases/{release_id}/assets?name={quote(path.name)}'
        self.request(route, method='POST', upload=path)

    def download(self, release_id, asset):
        return self.request(f"releases/assets/{asset['id']}", download=True)


def release_notes(client, tag, signed):
    notes = """## Choose a download for Windows 11 x64

You’ll find all three downloads under **Assets** below.

- **Setup EXE** — Recommended for most users.
- **MSI** — Use Windows Installer for scripted deployment.
- **Portable ZIP** — Extract it to a folder you choose and run `Setup.cmd`. After moving the folder, run `.\\Setup.cmd -Repair` in PowerShell from the new location.

After installing the EXE or MSI, open **Set up AgentSubSystem** from Start to create the workspace.

All three use a local WSL distribution. Moving the portable folder to another PC requires setting up the guest there."""

    if not signed:
        notes += ('\n\nThe optional extension for the main Windows 11 Explorer menu is unsigned in this build. '
                  'Enabling it requires administrator consent. The classic folder menu works per user.')

    return (notes + '\n\n' + client.notes(tag)).strip()


def checksum_file(digests):
    return ''.join(f'{digest}  {name}\n' for name, digest in digests.items()).encode('ascii')


def tested_digests(directory, files):
    paths = list(directory.iterdir())

    if {path.name for path in paths} != {*files, MANIFEST} or any(
        path.is_symlink() or not path.is_file() or not path.stat().st_size for path in paths
    ):
        raise ValueError('Expected exactly the three Windows downloads and SHA256SUMS.txt.')

    digests = {}

    for name in files:
        with (directory / name).open('rb') as stream:
            digests[name] = hashlib.file_digest(stream, 'sha256').hexdigest()
    checksums = checksum_file(digests)

    if (directory / MANIFEST).read_bytes() != checksums:
        raise ValueError('The tested packages differ from SHA256SUMS.txt.')
    digests[MANIFEST] = hashlib.sha256(checksums).hexdigest()
    return digests


def find_release(client, tag):
    matches = [r for r in client.releases() if r['tag_name'] in (tag, tag[1:])]

    if len(matches) > 1 or (matches and matches[0]['tag_name'] != tag):
        raise RuntimeError('Conflicting drafts or releases. Check both spellings of the version tag.')
    return matches[0] if matches else None


def asset_digests(release, expected):
    digests = {}

    for asset in release['assets']:
        name = asset['name']
        digest = asset.get('digest') or ''

        if name not in expected or name in digests:
            raise RuntimeError('Unexpected or duplicate release asset. Review the release before continuing.')

        if asset['state'] != 'uploaded' or asset['size'] <= 0 or not re.fullmatch(r'sha256:[a-f0-9]{64}', digest):
            raise RuntimeError(f'{name} has no verified upload. Check the original workflow artifact.')
        digests[name] = digest.removeprefix('sha256:')

    return digests


def verify_complete(client, release, files, digests):
    # A rebuild has a new MSI identity. Verify the original set against its own
    # manifest and GitHub's digests, including the digest of the manifest itself.
    expected = checksum_file({name: digests[name] for name in files})
    manifest = next(asset for asset in release['assets'] if asset['name'] == MANIFEST)

    if (manifest['size'] != len(expected) or hashlib.sha256(expected).hexdigest() != digests[MANIFEST]
            or client.download(release['id'], manifest) != expected):
        raise RuntimeError('The release checksums disagree with the uploaded packages. Review the original artifact.')


def check_tag(client, tag, commit):
    if not commit or client.tag_commit(tag) != commit:
        raise RuntimeError('The tag no longer points to the tested commit.')


def prepare(client, directory, tag, commit, signed):
    version = release_version(tag)
    stem = f'AgentSubSystem-{version}-windows-x64'
    files = [f'{stem}-setup.exe', f'{stem}.msi', f'{stem}-portable.zip']
    tested = tested_digests(directory, files)
    release = find_release(client, tag)
    check_tag(client, tag, commit)

    if release is None:
        notes = release_notes(client, tag, signed)
        check_tag(client, tag, commit)
        release = client.create(tag, f'AgentSubSystem {version}', notes)

    existing = asset_digests(release, tested)

    if existing.keys() == tested.keys():
        verify_complete(client, release, files, existing)

        print(f"Verified the existing four downloads for {tag} against their own manifest. {release['html_url']}")
        return

    if not release['draft'] or release['tag_name'] != tag:
        raise RuntimeError('Published release is incomplete. Recover the tested artifact and use a new version.')

    if any(tested[name] != digest for name, digest in existing.items()):
        raise RuntimeError('This partial draft belongs to another build. Finish it with its original artifact.')

    # Upload only missing assets and put the manifest last. GitHub rejects
    # duplicate names, so a concurrent upload can never replace an existing file.
    for name in tested:
        if name not in existing:
            client.upload(release['id'], directory / name)

    draft = find_release(client, tag)
    check_tag(client, tag, commit)

    if not draft:
        raise RuntimeError('GitHub did not return the draft after upload. Check the release before retrying.')

    if draft['id'] != release['id']:
        raise RuntimeError('The release was replaced during upload. Check the original workflow artifact.')

    if not draft['draft']:
        raise RuntimeError('The release was published during upload. Check the original workflow artifact.')
    uploaded = asset_digests(draft, tested)

    if uploaded != tested:
        raise RuntimeError('The draft is missing tested files or contains different checksums. Stop before publishing.')
    verify_complete(client, draft, files, uploaded)
    print(f"Verified all four downloads. Review the draft at {draft['html_url']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check-version', action='store_true')
    parser.add_argument('directory', nargs='?', type=Path)
    args = parser.parse_args()
    tag = workflow_tag(os.environ['GITHUB_EVENT_NAME'], os.environ['GITHUB_REF'])

    if args.check_version:
        print(tag)
        return

    if os.environ['GITHUB_EVENT_NAME'] != 'push' or args.directory is None:
        parser.error('Only a version tag push can prepare a draft.')
    client = GitHub(os.environ['GITHUB_REPOSITORY'], os.environ['GH_TOKEN'])
    prepare(client, args.directory, tag, os.environ['TESTED_COMMIT'], os.environ['SIGNED_MENU'] == 'true')


def report_error(error):
    message = f"{error} Tested packages: {os.environ.get('ARTIFACT_URL', '')}"
    escaped = message.replace('%', '%25').replace('\r', '%0D').replace('\n', '%0A')
    print(f'::error::{escaped}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, RuntimeError, KeyError) as error:
        report_error(error)
        raise SystemExit(1)
