# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Package reviewed source files or the Windows runtime."""

import argparse
import os
import re
import tempfile
from pathlib import Path, PurePosixPath
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parents[1]
BUILD_PRODUCTS = {'AgentsWSL.exe', 'AgentsWSL-OpenSSH.exe', 'ExplorerMenu.msix'}
SOURCE_METADATA = {
    '.gitignore', '.editorconfig', '.gitattributes',
    '.github/FUNDING.yml', '.github/workflows/release.yml',
    '.agents/skills/project-licensing/SKILL.md',
}
README_IMAGES = {
    f'.github/assets/{name}.png': f'docs/{name}.png'
    for name in ('home', 'folder-access', 'inbox', 'servers', 'wsl-resources')
}
RUNTIME_FILES = BUILD_PRODUCTS | {
    'AgentsWSL.ps1', 'AgentsWSL.SshProxy.ps1', 'LICENSE', 'README.md', 'Setup.cmd', 'Setup.ps1',
    'docs/Guide.md', *README_IMAGES,
}
RUNTIME_DIRECTORIES = {'app', 'assets', 'config', 'guest', 'setup', 'windows'}
BUILD_ONLY_WINDOWS = {'windows/Launcher.cs', 'windows/AgentsWSL-OpenSSH.cs', 'windows/ExplorerCommand.cpp'}


def package_members(source_only=False):
    """Return canonical relative paths from the public release manifest."""
    manifest = ROOT / 'build/package-files.txt'
    names = manifest.read_text(encoding='utf-8').splitlines()

    if not names or len(names) != len({name.casefold() for name in names}):
        raise ValueError('The package file list is empty or contains duplicates')

    members = []
    public_path = r'[A-Za-z0-9][A-Za-z0-9._-]*(?:/[A-Za-z0-9][A-Za-z0-9._-]*)*'

    for name in names:
        if name not in SOURCE_METADATA and name not in README_IMAGES and not re.fullmatch(public_path, name):
            raise ValueError(f'Invalid package path {name!r}')
        directory = PurePosixPath(name).parts[0]

        if source_only:
            if name not in BUILD_PRODUCTS:
                members.append(name)
        elif name in RUNTIME_FILES or (directory in RUNTIME_DIRECTORIES and name not in BUILD_ONLY_WINDOWS):
            members.append(name)

    return members


def build(destination, *, source_only=False, binaries=None):
    """Write and check the archive before replacing the destination."""
    members = package_members(source_only)
    names = {name: name if source_only else README_IMAGES.get(name, name) for name in members}
    destination = destination.resolve()

    if destination.suffix.lower() != '.zip':
        raise ValueError('Choose a destination ending in .zip')

    destination.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.NamedTemporaryFile(dir=destination.parent, suffix='.tmp', delete=False) as handle:
        temporary = Path(handle.name)

    try:
        with ZipFile(temporary, 'w', ZIP_DEFLATED, compresslevel=9) as archive:
            for name in members:
                source = binaries if binaries is not None and name in BUILD_PRODUCTS else ROOT

                for part in PurePosixPath(name).parts:
                    source = source / part

                    # Cloud placeholders are safe here. Redirecting reparse points change the path.
                    if source.is_symlink() or getattr(source.lstat(), 'st_reparse_tag', 0) & 0x20000000:
                        raise ValueError(f'Package member follows a link: {name}')

                if not source.is_file():
                    raise ValueError(f'Unexpected package source {name}')
                if name == 'README.md' and not source_only:
                    # The installer keeps its offline illustrations alongside the user guide.
                    readme = source.read_text(encoding='utf-8')

                    for image, destination_path in README_IMAGES.items():
                        readme = readme.replace(f']({image})', f']({destination_path})')
                    archive.writestr(name, readme.encode('utf-8'))
                else:
                    archive.write(source, names[name])

        with ZipFile(temporary) as archive:
            if archive.testzip() is not None or archive.namelist() != list(names.values()):
                raise ValueError('Archive verification failed')
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path)
    parser.add_argument(
        '--source', action='store_true',
        help='Include tests and build files, excluding compiled launchers',
    )
    args = parser.parse_args()
    build(args.destination, source_only=args.source)
