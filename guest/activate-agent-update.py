# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Verify an approved release and switch its command atomically on Ubuntu."""

import base64
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile


ROOT = Path('/opt/agentswsl-tools/updates')
BIN = Path('/usr/local/bin')
STABLE = r'(?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2}'
BYTES_LIMIT = 1024**3
ENTRY = {
    'codex': 'app/bin/codex.js',
    'agy': 'app/antigravity',
    'grok': 'app/grok',
    'grok-build': 'app/usr/share/cursor/bin/grok-build',
    'antigravity': 'app/bin/antigravity-ide',
}
DESKTOP = ('grok-build', 'antigravity')
PUBLISHER_TRUST = ('grok', 'antigravity')


def sources(request):
    tool, version = request['Id'], request['Version']

    if tool not in ENTRY or not re.fullmatch(STABLE, version):
        raise ValueError('Unsupported application or version')
    artifacts = request['Artifacts']

    if tool == 'codex':
        base = f'https://github.com/openai/codex/releases/download/rust-v{version}/'
        expected = [base + f'codex-npm-{version}.tgz', base + f'codex-npm-linux-x64-{version}.tgz']

        if [a['Url'] for a in artifacts] != expected:
            raise ValueError('Unexpected Codex asset set')
    elif tool == 'agy':
        pattern = (
            r'https://storage\.googleapis\.com/antigravity-public/antigravity-cli/'
            + re.escape(version)
            + r'-[0-9]+/linux-x64/cli_linux_x64\.tar\.gz'
        )

        if len(artifacts) != 1 or not re.fullmatch(pattern, artifacts[0]['Url']):
            raise ValueError('Unexpected Antigravity CLI asset')
    else:
        v = re.escape(version)
        patterns = {
            'grok': rf'https://storage\.googleapis\.com/grok-build-public-artifacts/cli/grok-{v}-linux-x86_64\.gz\?generation=[1-9][0-9]{{0,20}}',
            'grok-build': rf'https://downloads\.cursor\.com/aptrepo/pool/stable/c/cu/cursor_{v}_amd64\.deb',
            'antigravity': rf'https://dl\.google\.com/release2/j0qc3/antigravity/stable/{v}-[1-9][0-9]{{0,20}}/linux-x64/Antigravity%20IDE\.tar\.gz',
        }

        if len(artifacts) != 1 or not re.fullmatch(patterns[tool], artifacts[0]['Url']):
            raise ValueError('Unexpected Linux release asset')
    length = 128 if tool == 'agy' else 64

    if any(not re.fullmatch(r'[a-f0-9]{%d}' % length, a['Hash']) for a in artifacts):
        raise ValueError('Missing or invalid approved checksum')

    return tool, version, artifacts


def download(artifact, target, progress=None):
    command = [
        '/usr/bin/curl', '--disable', '--fail', '--silent', '--show-error',
        '--proto', '=https', '--proto-redir', '=https', '--location',
        '--retry', '1', '--connect-timeout', '10', '--max-time', '480',
        '--max-filesize', str(BYTES_LIMIT), '--output', str(target), '--', artifact['Url'],
    ]

    if progress is None:
        subprocess.run(command, check=True)
    else:
        with subprocess.Popen(command) as transfer:
            while True:
                try:
                    code = transfer.wait(timeout=0.5)
                except subprocess.TimeoutExpired:
                    if target.is_file():
                        progress(target.stat().st_size)
                    continue
                if code:
                    raise subprocess.CalledProcessError(code, command)
                break
        progress(target.stat().st_size)

    if target.stat().st_size > BYTES_LIMIT:
        raise ValueError('Archive exceeds the download limit')
    expected = artifact['Hash']

    with target.open('rb') as stream:
        actual = hashlib.file_digest(
            stream, 'sha256' if len(expected) == 64 else 'sha512'
        ).hexdigest()

    if actual != expected:
        raise ValueError('Downloaded archive does not match the approved checksum')


def unpack(archive, target, npm):
    target.mkdir(mode=0o755)
    total = 0

    with tarfile.open(archive, 'r|gz') as package:
        for index, member in enumerate(package):
            if index >= 12000:
                raise ValueError('Too many archive entries')
            path = PurePosixPath(member.name)

            if path.is_absolute() or '..' in path.parts or '\\' in member.name:
                raise ValueError('Invalid archive path')

            if npm:
                if path.parts[:1] != ('package',):
                    raise ValueError('Unexpected npm archive layout')
                path = PurePosixPath(*path.parts[1:])
            elif path.parts != ('antigravity',):
                # Only this single file is installed from the CLI tarball.
                continue
            dest = target / path

            if member.isdir():
                dest.mkdir(parents=True, mode=0o755, exist_ok=True)
                continue

            if not member.isfile() or not path.parts:
                raise ValueError('Unexpected archive member type')
            total += member.size

            if member.size < 0 or total > BYTES_LIMIT:
                raise ValueError('Archive exceeds the extraction limit')
            dest.parent.mkdir(parents=True, mode=0o755, exist_ok=True)

            with package.extractfile(member) as source, dest.open('xb') as out:
                shutil.copyfileobj(source, out, length=1024 * 1024)
            dest.chmod(0o755 if member.mode & 0o111 else 0o644)


def layout(tool, version, assets, stage, report=False):
    bundle = stage / 'release'
    bundle.mkdir(mode=0o755)
    sizes = [asset.get('Size') for asset in assets]
    known = all(type(size) is int and 0 < size <= BYTES_LIMIT for size in sizes)
    # These two tools have already transferred an identical file for Windows verification.
    completed = sizes[0] if known and tool in PUBLISHER_TRUST else 0
    expected = completed + sum(sizes) if known else 0
    last_received = -1

    def report_bytes(current):
        nonlocal last_received
        received = completed + current

        if received == last_received:
            return
        last_received = received
        total = expected if received <= expected else 0
        print(f'download {received} {total}', flush=True)

    for index, asset in enumerate(assets):
        suffix = '.deb' if tool == 'grok-build' else '.gz' if tool == 'grok' else '.tgz'
        archive = stage / f'asset-{index}{suffix}'
        if report:
            report_bytes(0)
            download(asset, archive, report_bytes)
            completed += archive.stat().st_size
            if index == len(assets) - 1 and completed != expected:
                # All files are on disk. A missing or inaccurate estimate can now be replaced.
                print(f'download {completed} {completed}', flush=True)
        else:
            download(asset, archive)

        if tool in DESKTOP:
            relative = stage_desktop(tool, version, archive, bundle / 'app')

            if Path('app') / relative != Path(ENTRY[tool]):
                raise ValueError('Unexpected desktop launcher')

            return Path(ENTRY[tool])

        if tool == 'grok':
            app = bundle / 'app'
            app.mkdir()
            binary = app / 'grok'

            with gzip.open(archive, 'rb') as source, binary.open('xb') as target:
                total = 0

                while chunk := source.read(1024 * 1024):
                    total += len(chunk)

                    if total > BYTES_LIMIT:
                        raise ValueError('Decompressed Grok CLI exceeds the size limit')
                    target.write(chunk)
            binary.chmod(0o755)

            return Path(ENTRY[tool])
        unpack(archive, bundle / ('app' if index == 0 else 'platform'), npm=(tool == 'codex'))
        archive.unlink()

    if tool == 'agy':
        return Path('app/antigravity')
    app = json.loads((bundle / 'app/package.json').read_text())
    platform = json.loads((bundle / 'platform/package.json').read_text())

    if (
        app.get('name') != '@openai/codex'
        or app.get('version') != version
        or app.get('dependencies')
        or platform.get('dependencies')
        or app.get('optionalDependencies', {}).get('@openai/codex-linux-x64')
        != f'npm:@openai/codex@{version}-linux-x64'
        or platform.get('name') != '@openai/codex'
        or platform.get('version') != version + '-linux-x64'
    ):
        raise ValueError('The Codex packages require a different installer')
    deps = bundle / 'app/node_modules/@openai'
    deps.mkdir(parents=True)
    (deps / 'codex-linux-x64').symlink_to('../../../platform')

    return Path('app/bin/codex.js')


def require_installed(tool):
    launchers = [BIN / tool]

    if tool == 'grok-build':
        launchers.append(Path('/usr/bin/grok-build'))

    if not any(path.is_file() and os.access(path, os.X_OK) for path in launchers):
        raise ValueError(f'{tool} is no longer installed. Check for updates again.')


def activate(request):
    tool, version, assets = sources(request)
    require_installed(tool)
    key = hashlib.sha256(' '.join(a['Hash'] for a in assets).encode('ascii')).hexdigest()
    ROOT.mkdir(mode=0o755, parents=True, exist_ok=True)
    release = ROOT / f'{tool}-{version}-{key}'
    entry = Path(ENTRY[tool])

    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        stage = Path(temp)
        new_release = not release.exists()

        report = request.get('ReportProgress') is True
        if new_release:
            entry = layout(tool, version, assets, stage, report=report)

            if not os.access(stage / 'release' / entry, os.X_OK):
                raise ValueError('Release is missing its expected executable')
            (stage / 'release').rename(release)
        elif report and tool in PUBLISHER_TRUST:
            # Windows downloaded and hashed this file. The matching guest release is already staged.
            size = assets[0].get('Size')
            if type(size) is int and 0 < size <= BYTES_LIMIT:
                print(f'download {size} {size}', flush=True)
        command = release / entry

        # Local code runs only as the sandbox user. Verify the tool before
        # replacing the existing launcher, including on an interrupted retry.
        try:
            if tool in DESKTOP:
                check_desktop(tool, version, command)
            else:
                check_cli(version, command)
            require_installed(tool)
        except Exception:
            if new_release:
                shutil.rmtree(release)
            raise

        # Use the launcher's filesystem for the rename, even when /opt is separate.
        with tempfile.TemporaryDirectory(dir=BIN) as links:
            link = Path(links) / tool
            link.symlink_to(command)
            link.replace(BIN / tool)


def check_cli(version, command):
    check = subprocess.run(
        [
            '/usr/sbin/runuser',
            '-u',
            'agent',
            '--',
            '/usr/bin/env',
            '-i',
            'HOME=/home/agent',
            'PATH=/usr/local/bin:/usr/bin:/bin',
            'NO_COLOR=1',
            str(command),
            '--version',
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=30,
        check=True,
    )

    if not re.search(r'(?<![\w.])' + re.escape(version) + r'(?![\w.-])', check.stdout):
        raise ValueError('New CLI did not report the expected release')


if __name__ == '__main__':
    os.umask(0o022)

    try:
        activate(json.loads(base64.b64decode(sys.argv[1], validate=True)))
    except Exception as error:
        sys.exit(f'Could not activate update: {error}')
