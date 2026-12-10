# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Install Anthropic's signed stable Linux x64 CLI for the current agent user."""

import hashlib
import json
import os
from pathlib import Path
import platform
import pwd
import re
import shutil
import subprocess
import sys
import tempfile


RELEASES = 'https://downloads.claude.ai/claude-code-releases'
SIGNING_KEY = 'https://downloads.claude.ai/keys/claude-code.asc'
FINGERPRINT = '31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE'


def fetch(url, destination, maximum):
    subprocess.run(
        [
            '/usr/bin/curl',
            '--disable',
            '--fail',
            '--silent',
            '--show-error',
            '--location',
            '--proto',
            '=https',
            '--proto-redir',
            '=https',
            '--connect-timeout',
            '15',
            '--max-time',
            '600',
            '--max-filesize',
            str(maximum),
            '--output',
            str(destination),
            url,
        ],
        check=True,
    )


def verify_manifest(directory):
    keyring = directory / 'keyring'
    keyring.mkdir(mode=0o700)
    gpg = ['/usr/bin/gpg', '--no-options', '--batch', '--no-autostart', '--homedir', str(keyring)]
    subprocess.run(
        [*gpg, '--import', str(directory / 'release.asc')],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    result = subprocess.run(
        [
            *gpg,
            '--status-fd',
            '1',
            '--verify',
            str(directory / 'manifest.sig'),
            str(directory / 'manifest.json'),
        ],
        check=True,
        capture_output=True,
        text=True,
    )

    for line in result.stdout.splitlines():
        fields = line.split()

        if fields[:2] == ['[GNUPG:]', 'VALIDSIG'] and fields[-1] == FINGERPRINT:
            return
    raise ValueError("The manifest signer did not match Anthropic's release key.")


def checksum(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def install(home, download=fetch, verify=verify_manifest):
    link = home / '.local/bin/claude'

    if shutil.which('claude', path=str(link.parent) + os.pathsep + os.environ.get('PATH', '')):
        return

    if os.path.lexists(link):
        raise ValueError(
            'An existing file at ~/.local/bin/claude needs attention before installation.'
        )
    versions = home / '.local/share/claude/versions'
    versions.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix='.install-', dir=versions) as name:
        stage = Path(name)
        download(f'{RELEASES}/stable', stage / 'stable', 1024)
        version = (stage / 'stable').read_text(encoding='ascii').strip()

        if not re.fullmatch(r'[0-9]{1,6}(?:\.[0-9]{1,6}){2}', version):
            raise ValueError('Invalid stable version in the Claude release channel.')
        download(SIGNING_KEY, stage / 'release.asc', 1024 * 1024)
        download(f'{RELEASES}/{version}/manifest.json', stage / 'manifest.json', 4 * 1024 * 1024)
        download(f'{RELEASES}/{version}/manifest.json.sig', stage / 'manifest.sig', 1024 * 1024)
        verify(stage)
        manifest = json.loads((stage / 'manifest.json').read_bytes())
        digest = manifest['platforms']['linux-x64']['checksum']

        if manifest.get('version') != version or not re.fullmatch(r'[a-f0-9]{64}', digest):
            raise ValueError('Invalid version or checksum in the signed Claude manifest.')
        binary = stage / 'claude'
        download(f'{RELEASES}/{version}/linux-x64/claude', binary, 1024**3)

        if checksum(binary) != digest:
            raise ValueError('The Claude download did not match the signed checksum.')
        binary.chmod(0o755)
        target = versions / version

        try:
            os.link(binary, target)
        except FileExistsError:
            if (
                target.is_symlink()
                or not target.is_file()
                or checksum(target) != digest
                or not os.access(target, os.X_OK)
            ):
                raise ValueError(
                    'The installed Claude version conflicts with the verified download.'
                )
        link.parent.mkdir(parents=True, exist_ok=True)

        try:
            link.symlink_to(target)
        except FileExistsError:
            if not link.is_symlink() or link.resolve() != target:
                raise ValueError('Another process changed the Claude launcher during installation.')


if __name__ == '__main__':
    try:
        if (
            pwd.getpwuid(os.getuid()).pw_name != 'agent'
            or Path.home() != Path('/home/agent')
            or platform.machine() != 'x86_64'
        ):
            raise ValueError('The Claude Code installation requires the x64 Linux agent account.')
        install(Path.home())
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'Claude Code installation failed. {error}')
