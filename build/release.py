# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Build the three Windows release downloads locally from a version tag."""

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from zipfile import ZipFile

from package import ROOT, build


def release_version(tag):
    """Accept three canonical integers representable by MSI ProductVersion."""

    if not re.fullmatch(r'v(?:0|[1-9][0-9]{0,2})\.(?:0|[1-9][0-9]{0,2})\.(?:0|[1-9][0-9]{0,4})', tag):
        raise ValueError('Use a release tag in the form v1.2.3')

    major, minor, patch = (int(field) for field in tag[1:].split('.'))

    if major > 255 or minor > 255 or patch > 65535:
        raise ValueError('Windows Installer versions are limited to 255.255.65535')

    return tag[1:]


def build_release(tag, output, explorer_package=None):
    """Verify in local staging, then export the downloads with their checksum file last."""
    version = release_version(tag)

    if os.name != 'nt':
        raise OSError('Building Windows installers requires Windows x64')

    output = output.resolve()

    if output.exists():
        raise FileExistsError(f'Choose a new release directory: {output}')
    subprocess.run([sys.executable, '-B', ROOT / 'build/readme-images.py'], check=True)
    output.parent.mkdir(parents=True, exist_ok=True)
    system = Path(os.environ['SystemRoot'])
    compiler = system / 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
    powershell = [
        system / 'System32/WindowsPowerShell/v1.0/powershell.exe',
        '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
    ]
    # Windows PowerShell must load its own built-in modules when invoked from PowerShell 7.
    ps_environment = {key: value for key, value in os.environ.items() if key.upper() != 'PSMODULEPATH'}

    with tempfile.TemporaryDirectory(prefix='agentswsl-release-') as temp:
        # Windows Installer can reject an otherwise valid MSI with 1620
        # when its source is reached through a temporary directory junction.
        stage = Path(temp).resolve(strict=True)
        downloads = stage / 'release'
        downloads.mkdir()
        stem = f'AgentSubSystem-{version}-windows-x64'
        portable = downloads / f'{stem}-portable.zip'
        msi = downloads / f'{stem}.msi'
        installer = downloads / f'{stem}-setup.exe'
        metadata = stage / 'ReleaseVersion.cs'
        # AssemblyVersion reserves 65535. File and product versions carry the full MSI version.
        major, minor, _ = version.split('.')
        metadata.write_text(
            'using System.Reflection;\n'
            f'[assembly: AssemblyVersion( "{major}.{minor}.0.0" )]\n'
            f'[assembly: AssemblyFileVersion( "{version}.0" )]\n'
            f'[assembly: AssemblyInformationalVersion( "{version}" )]\n',
            encoding='ascii',
        )
        subprocess.run(
            [*powershell, ROOT / 'build/Build-Launcher.ps1', '-IncludeSshAdapter',
             '-OutputPath', stage / 'AgentsWSL.exe', '-VersionSource', metadata],
            check=True, env=ps_environment,
        )
        menu = stage / 'ExplorerMenu.msix'

        if explorer_package:
            shutil.copyfile(explorer_package, menu)
        else:
            subprocess.run(
                [*powershell, ROOT / 'build/New-ExplorerPackage.ps1', '-OutputPath', menu, '-Version', version],
                check=True, env=ps_environment,
            )
        subprocess.run([sys.executable, '-B', ROOT / 'tests/Test-ExplorerPackage.py', menu, version], check=True)
        subprocess.run([sys.executable, '-B', ROOT / 'tests/Test-ExplorerCommands.py', menu], check=True)
        build(portable, binaries=stage)
        payload = stage / 'payload'

        with ZipFile(portable) as archive:
            archive.extractall(payload)
        subprocess.run(
            [*powershell, ROOT / 'build/New-ReleaseMsi.ps1',
             '-PayloadDirectory', payload, '-Version', version, '-OutputPath', msi],
            check=True, env=ps_environment,
        )
        subprocess.run(
            [compiler, '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/debug-',
             '/reference:System.Windows.Forms.dll', f'/win32icon:{ROOT / "assets/AgentsWSL.ico"}',
             f'/resource:{msi.name},{msi.name}', f'/out:{installer.name}',
             metadata, ROOT / 'build/SetupLauncher.cs'],
            cwd=downloads, check=True,
        )
        subprocess.run(
            [*powershell, ROOT / 'tests/Test-ReleaseDownloads.ps1', '-Directory', downloads,
             '-Version', version, '-PayloadDirectory', payload],
            check=True, env=ps_environment,
        )
        subprocess.run(
            [*powershell, ROOT / 'tests/AgentsWSL.ReleaseMsi.Tests.ps1',
             '-MsiPath', msi, '-PayloadDirectory', payload, '-Version', version],
            check=True, env=ps_environment,
        )
        checksums = []

        for artifact in (installer, msi, portable):
            with artifact.open('rb') as stream:
                digest = hashlib.file_digest(stream, 'sha256').hexdigest()
            checksums.append(f'{digest}  {artifact.name}\n')
        (downloads / 'SHA256SUMS.txt').write_text(''.join(checksums), encoding='ascii', newline='\n')
        # A cloud-synced destination may deny directory moves while it indexes the EXE or MSI.
        # Reserve a fresh directory, copy only verified files, and publish the manifest last.
        output.mkdir()
        written = []

        try:
            for artifact in (installer, msi, portable, downloads / 'SHA256SUMS.txt'):
                target = output / artifact.name

                with artifact.open('rb') as source, target.open('xb') as copy:
                    written.append(target)
                    shutil.copyfileobj(source, copy)
        except OSError:
            for target in written:
                target.unlink(missing_ok=True)

            if not any(output.iterdir()):
                output.rmdir()
            raise

    return output


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tag', help='Release tag, for example v1.2.3')
    parser.add_argument('directory', type=Path, help='New directory for the verified downloads')
    parser.add_argument('--explorer-package', type=Path, help='Prebuilt, publisher-signed Explorer extension for this tag')
    args = parser.parse_args()
    print(build_release(args.tag, args.directory, args.explorer_package))
