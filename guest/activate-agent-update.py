# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Verify an approved release and switch its command atomically on Ubuntu."""

import base64
from concurrent.futures import ThreadPoolExecutor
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
    'node': 'app/bin/node',
    'bun': 'app/bin/bun',
    'opencode': 'app/bin/opencode',
    'lighthouse': 'app/bin/lighthouse',
}
DESKTOP = ('grok-build', 'antigravity')
PUBLISHER_TRUST = ('grok', 'antigravity')
RUNTIMES = ('node', 'bun', 'lighthouse')
ALIASES = {'node': ('npm', 'npx'), 'bun': ('bunx',)}
BUN_PACKAGE = '@oven/bun-linux-x64-baseline'
OPENCODE_PACKAGE = '@opencode/cli-linux-x64-baseline'
REGISTRY = 'https://registry.npmjs.org/'
PACKAGE_NAME = r'(?:@[a-zA-Z0-9_-][a-zA-Z0-9._-]*/)?[a-zA-Z0-9_-][a-zA-Z0-9._-]*'


def sources(request):
    tool, version = request['Id'], request['Version']

    if tool not in ENTRY or not re.fullmatch(STABLE, version):
        raise ValueError('Unsupported application or version')
    artifacts = request['Artifacts']

    if tool == 'opencode':
        url = f'{REGISTRY}{OPENCODE_PACKAGE}/-/cli-linux-x64-baseline-{version}.tgz'
        if not version.startswith('2.') or len(artifacts) != 1 or artifacts[0]['Url'] != url:
            raise ValueError('Unexpected OpenCode v2 Linux release asset')
    elif tool in RUNTIMES:
        expected = {
            'node': f'https://nodejs.org/dist/v{version}/node-v{version}-linux-x64.tar.xz',
            'bun': f'{REGISTRY}{BUN_PACKAGE}/-/bun-linux-x64-baseline-{version}.tgz',
            'lighthouse': f'{REGISTRY}lighthouse/-/lighthouse-{version}.tgz',
        }

        if len(artifacts) != 1 or artifacts[0]['Url'] != expected[tool]:
            raise ValueError('Unexpected runtime release asset')
    elif tool == 'codex':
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
    length = 128 if tool in ('agy', 'bun', 'lighthouse', 'opencode') else 64

    if any(not re.fullmatch(r'[a-f0-9]{%d}' % length, a['Hash']) for a in artifacts):
        raise ValueError('Missing or invalid approved checksum')

    return tool, version, artifacts


def download(artifact, target, progress=None):
    redirects = [] if artifact['Url'].startswith(REGISTRY) else ['--location']
    command = [
        '/usr/bin/curl', '--disable', '--fail', '--silent', '--show-error',
        '--proto', '=https', '--proto-redir', '=https', *redirects,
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

    verify_archive(artifact, target)


def verify_archive(artifact, target):
    if target.stat().st_size > BYTES_LIMIT:
        raise ValueError('Archive exceeds the download limit')
    expected = artifact['Hash']

    with target.open('rb') as stream:
        actual = hashlib.file_digest(
            stream, 'sha256' if len(expected) == 64 else 'sha512'
        ).hexdigest()

    if actual != expected:
        raise ValueError('Downloaded archive does not match the approved checksum')


def unpack(archive, target, npm, node_version=None, limit=None, types_name=None):
    target.mkdir(mode=0o755, parents=True)

    if limit is None:
        limit = BYTES_LIMIT
    total = 0
    prefix = None

    with tarfile.open(archive, 'r|xz' if node_version else 'r|gz') as package:
        for index, member in enumerate(package):
            if index >= 12000:
                raise ValueError('Too many archive entries')
            path = PurePosixPath(member.name)

            if path.is_absolute() or '..' in path.parts or '\\' in member.name:
                raise ValueError('Invalid archive path')

            if node_version:
                if path.parts[:1] != (f'node-v{node_version}-linux-x64',):
                    raise ValueError('Unexpected Node.js release archive')
                path = PurePosixPath(*path.parts[1:])

                # Create the launcher links ourselves. Never extract archive links.
                if str(path) not in ('bin/node', 'LICENSE') and path.parts[:3] != ('lib', 'node_modules', 'npm'):
                    continue
            elif npm:
                # DefinitelyTyped archives can use the declaration name
                # (for example node/) instead of npm's normal package/.
                if prefix is None and path.parts and path.parts[0] in ('package', types_name):
                    prefix = path.parts[0]

                if path.parts[:1] != (prefix,):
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

            if member.size < 0 or total > limit:
                raise ValueError('Archive exceeds the extraction limit')
            dest.parent.mkdir(parents=True, mode=0o755, exist_ok=True)

            with package.extractfile(member) as source, dest.open('xb') as out:
                shutil.copyfileobj(source, out, length=1024 * 1024)
            dest.chmod(0o755 if member.mode & 0o111 else 0o644)

    return total


def resolve_lighthouse(manifest):
    """Resolve registry dependencies with the guest's npm and no project/user config."""
    import pwd

    account = pwd.getpwnam('agent')
    dependencies = manifest.get('dependencies')

    if not account.pw_uid or not isinstance(dependencies, dict) or not dependencies:
        raise ValueError('Expected Lighthouse dependencies and an unprivileged agent')

    for name, spec in dependencies.items():
        # devtools-protocol uses a seven-digit Chromium revision as its patch.
        if not re.fullmatch(PACKAGE_NAME, name) or not re.fullmatch(r'[~^]?[0-9]{1,12}(?:\.[0-9]{1,12}){2}', spec):
            raise ValueError('Unexpected Lighthouse dependency specification')

    with tempfile.TemporaryDirectory() as temp:
        parent = Path(temp)
        work = parent / 'resolve'
        work.mkdir(mode=0o700)
        (work / 'package.json').write_text(json.dumps({'private': True, 'dependencies': dependencies}))
        os.chown(work, account.pw_uid, account.pw_gid)
        parent.chmod(0o711)
        # npm only produces a dependency manifest. Never import executables or
        # filesystem entries from the agent's writable directory as root.
        run = [
            '/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/env', '-i',
            f'HOME={work}', f'PATH={BIN}:/usr/bin:/bin',
        ]
        result = subprocess.run(
            [*run, str(BIN / 'npm'), 'install', '--package-lock-only', '--ignore-scripts',
             '--engine-strict', '--global=false', '--no-audit', '--no-fund', '--no-update-notifier',
             '--git=/usr/bin/false', '--userconfig=/dev/null', '--registry=' + REGISTRY,
             '--fetch-retries=1', '--fetch-timeout=30000'],
            cwd=work, stdin=subprocess.DEVNULL, capture_output=True, timeout=240,
        )

        if result.returncode:
            raise RuntimeError('Could not resolve Lighthouse dependencies. Check Node.js and access to npm.')
        raw = subprocess.check_output(
            [*run, '/usr/bin/head', '-c', '4194305', 'package-lock.json'],
            cwd=work, stdin=subprocess.DEVNULL, timeout=10,
        )

        if len(raw) > 4 * 1024**2:
            raise ValueError('Lighthouse dependency manifest exceeds the size limit')

        return json.loads(raw)


def lighthouse_assets(dependencies, lock):
    packages = lock['packages']

    if (lock.get('lockfileVersion') != 3 or not 1 < len(packages) <= 512
            or packages[''].get('dependencies') != dependencies
            or any('node_modules/' + name not in packages for name in dependencies)):
        raise ValueError('Invalid Lighthouse dependency manifest')
    assets = {}

    for path, data in packages.items():
        if not path:
            continue
        url = data.get('resolved', '')
        digest = data.get('integrity', '')

        if (not re.fullmatch(r'(?:node_modules/' + PACKAGE_NAME + r'/){0,12}node_modules/' + PACKAGE_NAME, path)
                or not re.fullmatch(re.escape(REGISTRY) + PACKAGE_NAME + r'/-/[a-zA-Z0-9._+-]+\.tgz', url)
                or not re.fullmatch(r'sha512-[A-Za-z0-9+/]{86}==', digest)
                or data.get('link')):
            raise ValueError('Lighthouse requires a dependency outside the verified npm registry set')
        assets[path] = {'Url': url, 'Hash': base64.b64decode(digest[7:], validate=True).hex()}

    return assets


def install_lighthouse_dependencies(app, stage, manifest):
    lock = resolve_lighthouse(manifest)
    assets = lighthouse_assets(manifest['dependencies'], lock)
    total = 0

    # Keep extraction serial and parent-first. Download only a bounded batch
    # at a time, checking every digest before publishing the installation.
    def receive(index, path):
        target = stage / f'dependency-{index}.tgz'
        download(assets[path], target)

        return target

    paths = sorted(assets, key=lambda path: path.count('/'))

    with ThreadPoolExecutor(max_workers=8) as pool:
        for offset in range(0, len(paths), 8):
            group = paths[offset:offset + 8]
            files = {path: pool.submit(receive, index, path) for index, path in enumerate(group)}

            for path, future in files.items():
                archive = future.result()
                target = app / path
                types_name = target.name if target.parent.name == '@types' else None
                total += unpack(archive, target, npm=True, limit=BYTES_LIMIT - total, types_name=types_name)
                archive.unlink()
    (app / 'package-lock.json').write_text(json.dumps(lock, separators=(',', ':')))


def install_lighthouse_launcher(app):
    # chrome-launcher assumes WSL can start a Windows browser and translate
    # its profile path. Select its Linux code path only inside this CLI.
    launcher = """#!/usr/bin/env node
// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT
import { registerHooks } from 'node:module';

process.env.CHROME_PATH ||= '/usr/bin/google-chrome';
process.env.HEADLESS = '1';
registerHooks( {
	resolve( name, context, next ) {
		if ( name === 'is-wsl' && context.parentURL?.includes( '/node_modules/chrome-launcher/' ) ) {
			return { url: 'data:text/javascript,export default false', shortCircuit: true };
		}
		return next( name, context );
	},
} );
await import( '../cli/index.js' );
"""
    directory = app / 'bin'
    directory.mkdir(exist_ok=True)

    with tempfile.TemporaryDirectory(dir=directory) as temp:
        command = Path(temp) / 'lighthouse'
        command.write_text(launcher, encoding='utf-8')
        command.chmod(0o755)
        command.replace(directory / 'lighthouse')


def stage_runtime(tool, version, archive, bundle):
    app = bundle / 'app'

    if tool == 'node':
        unpack(archive, app, npm=False, node_version=version)

        for name in ALIASES[tool]:
            launcher = app / 'lib/node_modules/npm/bin' / f'{name}-cli.js'

            if not launcher.is_file() or not os.access(launcher, os.X_OK):
                raise ValueError(f'Node.js is missing the {name} launcher')
            (app / 'bin' / name).symlink_to('../lib/node_modules/npm/bin/' + launcher.name)
    else:
        unpack(archive, app, npm=True)
        manifest = json.loads((app / 'package.json').read_text())
        name = {'bun': BUN_PACKAGE, 'opencode': OPENCODE_PACKAGE, 'lighthouse': 'lighthouse'}[tool]

        if (manifest.get('name'), manifest.get('version')) != (name, version):
            raise ValueError('Unexpected npm package name or version')

        if tool == 'opencode':
            # The platform package contains the native executable. Do not
            # run the installer or any npm lifecycle scripts as root.
            (app / 'bin/opencode').chmod(0o755)
        elif tool == 'bun':
            (app / 'bin/bun').chmod(0o755)
            (app / 'bin/bunx').symlink_to('bun')
        else:
            if manifest.get('bin', {}).get('lighthouse') != 'cli/index.js':
                raise ValueError('Unexpected Lighthouse CLI entry point')
            (app / 'cli/index.js').chmod(0o755)
            install_lighthouse_dependencies(app, bundle.parent, manifest)
            install_lighthouse_launcher(app)

    return Path(ENTRY[tool])


def layout(tool, version, assets, stage, report=False, cached=None):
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
        if cached is not None:
            verify_archive(asset, cached)
            archive = cached
        elif report:
            report_bytes(0)
            download(asset, archive, report_bytes)
            completed += archive.stat().st_size
            if index == len(assets) - 1 and completed != expected:
                # All files are on disk. A missing or inaccurate estimate can now be replaced.
                print(f'download {completed} {completed}', flush=True)
        else:
            download(asset, archive)

        if tool in RUNTIMES or tool == 'opencode':
            return stage_runtime(tool, version, archive, bundle)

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


def check_opencode_target(first_install, home=Path('/home/agent'), system=Path('/usr/bin')):
    command = BIN / 'opencode'
    if first_install:
        # v2 migrates the shared v1 database on first use. Neither a
        # missing launcher nor a stale receipt proves it is a fresh profile.
        for path in (command, system / 'opencode', home / '.opencode/bin/opencode',
                     home / '.local/bin/opencode', home / '.local/share/opencode/opencode.db'):
            if os.path.lexists(path):
                raise ValueError('Existing OpenCode installation or database found. Review the OpenCode v2 migration guide first.')
        return
    if not command.is_symlink() or not re.fullmatch(
        re.escape(str(ROOT)) + r'/opencode-2\.[0-9]+\.[0-9]+-[0-9a-f]{64}/app/bin/opencode',
        os.readlink(command),
    ):
        raise ValueError('Only AgentSubSystem installations of OpenCode v2 can be updated here.')
    require_installed('opencode')


def require_installed(tool):
    launchers = [BIN / tool]

    if tool == 'grok-build':
        launchers.append(Path('/usr/bin/grok-build'))

    if not any(path.is_file() and os.access(path, os.X_OK) for path in launchers):
        raise ValueError(f'{tool} is no longer installed. Check for updates again.')


def publish(tool, command):
    # Stage all links on their destination filesystem. The primary link is
    # also the Windows receipt, so publish it last and roll back companion
    # commands if any replacement fails.
    with tempfile.TemporaryDirectory(dir=BIN) as temp:
        links = Path(temp)
        previous = {}
        switched = []

        for name in (*ALIASES.get(tool, ()), tool):
            current = BIN / name
            target = command if name == tool else command.with_name(name)

            if not target.is_file() or not os.access(target, os.X_OK):
                raise ValueError(f'The release is missing {name}')

            if tool in RUNTIMES and current.exists() and not current.is_symlink():
                raise ValueError(f'Cannot replace an unmanaged {name} executable')

            if current.is_symlink() and name != tool:
                previous[name] = links / ('previous-' + name)
                previous[name].symlink_to(os.readlink(current))
            (links / name).symlink_to(target)

        try:
            for name in (*ALIASES.get(tool, ()), tool):
                (links / name).replace(BIN / name)
                switched.append(name)
        except OSError:
            for name in reversed(switched):
                if name in previous:
                    previous[name].replace(BIN / name)
                else:
                    (BIN / name).unlink(missing_ok=True)
            raise


def activate(request, cached=None):
    tool, version, assets = sources(request)

    first_install = request.get('FirstInstall') is True
    if first_install and tool != 'opencode':
        raise ValueError('Only OpenCode supports optional installation.')
    if tool == 'opencode' and cached is None:
        check_opencode_target(first_install)
    elif cached is None:
        require_installed(tool)
    elif tool not in RUNTIMES:
        raise ValueError('Setup can bootstrap only managed runtimes')
    key = hashlib.sha256(' '.join(a['Hash'] for a in assets).encode('ascii')).hexdigest()
    ROOT.mkdir(mode=0o755, parents=True, exist_ok=True)
    release = ROOT / f'{tool}-{version}-{key}'
    entry = Path(ENTRY[tool])

    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        stage = Path(temp)
        new_release = not release.exists()

        report = request.get('ReportProgress') is True
        if new_release:
            entry = layout(tool, version, assets, stage, report=report, cached=cached)

            if not os.access(stage / 'release' / entry, os.X_OK):
                raise ValueError('Release is missing its expected executable')
            (stage / 'release').rename(release)
        elif report and tool in PUBLISHER_TRUST:
            # Windows downloaded and hashed this file. The matching guest release is already staged.
            size = assets[0].get('Size')
            if type(size) is int and 0 < size <= BYTES_LIMIT:
                print(f'download {size} {size}', flush=True)
        command = release / entry

        if tool == 'lighthouse' and not new_release and cached is not None:
            # Repair the local launcher independently of the cached npm packages.
            install_lighthouse_launcher(release / 'app')

        # Local code runs only as the sandbox user. Verify the tool before
        # replacing the existing launcher, including on an interrupted retry.
        try:
            if tool in DESKTOP:
                check_desktop(tool, version, command)
            else:
                check_cli(version, command)

            if tool == 'opencode':
                check_opencode_target(first_install)
            elif cached is None:
                require_installed(tool)
        except Exception:
            if new_release:
                shutil.rmtree(release)
            raise

        publish(tool, command)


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
            f'PATH={BIN}:/usr/bin:/bin',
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

    if command.name == 'opencode':
        # OpenCode 2.x prints "opencode v<version>" on Linux.
        match = re.fullmatch(r'(?:opencode )?v?' + re.escape(version), check.stdout.strip())
    else:
        expected = 'v' + version if command.name == 'node' else version
        match = re.search(r'(?<![\w.])' + re.escape(expected) + r'(?![\w.-])', check.stdout)

    if not match:
        raise ValueError('New CLI did not report the expected release')


if __name__ == '__main__':
    os.umask(0o022)

    try:
        if sys.argv[1] == '--bootstrap':
            tool, version, url, digest, cached = sys.argv[2:]
            activate({
                'Id': tool,
                'Version': version,
                'Artifacts': [{'Url': url, 'Hash': digest}],
            }, cached=Path(cached))
        else:
            activate(json.loads(base64.b64decode(sys.argv[1], validate=True)))
    except Exception as error:
        sys.exit(f'Could not activate update: {error}')
