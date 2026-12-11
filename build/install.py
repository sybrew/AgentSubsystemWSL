# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Install a fresh build of the checkout using the per-user release installer."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from zipfile import ZipFile

from release import ROOT, build_release, release_version


def source_version():
    launcher = (ROOT / 'windows/Launcher.cs').read_text(encoding='utf-8')
    versions = re.findall(r'^\[assembly:\s*AssemblyInformationalVersion\(\s*"([^"]+)"\s*\)\]', launcher, re.M)

    if len(versions) != 1:
        raise ValueError('Expected one release version in windows/Launcher.cs.')

    return release_version('v' + versions[0])


def install_source():
    if sys.version_info < (3, 11):
        raise RuntimeError('Building from source requires Python 3.11 or later.')
    version = source_version()
    target = Path(os.environ['LOCALAPPDATA']) / 'Programs' / 'AgentsWSL'
    stem = f'AgentSubSystem-{version}-windows-x64'
    print(f'Building AgentSubSystem {version} for {target}', flush=True)

    with tempfile.TemporaryDirectory(prefix='agentswsl-install-') as work:
        downloads = build_release('v' + version, Path(work) / 'release')
        # The release launcher retains its MSI in the repair cache before installing.
        result = subprocess.run([downloads / f'{stem}-setup.exe', '--defer-open'])

        if result.returncode:
            return result.returncode

        # Do not hand off to a stale or partially replaced setup script.
        with ZipFile(downloads / f'{stem}-portable.zip') as archive:
            for name in archive.namelist():
                if (target / name).read_bytes() != archive.read(name):
                    raise RuntimeError(f'Installed file differs from the release package: {name}')

    return 0


if __name__ == '__main__':
    sys.exit(install_source())
