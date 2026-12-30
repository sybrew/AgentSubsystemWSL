# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Verify that the README images were captured from the current example UI."""

import argparse
import hashlib
import re
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
RECEIPT = ROOT / 'docs/readme-images.sha256'
IMAGES = (
    '.github/assets/home.png',
    '.github/assets/folder-access.png',
    '.github/assets/inbox.png',
    '.github/assets/servers.png',
    '.github/assets/wsl-resources.png',
)
INPUTS = (
    'build/Export-ReadmeImages.ps1',
    'app/AgentsWSL.Apps.ps1',
    'app/AgentsWSL.AppLauncher.ps1',
    'app/AgentsWSL.HomeWindow.ps1',
    'app/AgentsWSL.Services.ps1',
    'app/AgentsWSL.ServicesWindow.ps1',
    'app/AgentsWSL.WorkspaceDialog.ps1',
    'app/AgentsWSL.Workspaces.ps1',
    'app/AgentsWSL.NativeIDE.ps1',
    'app/AgentsWSL.ResourceWindow.ps1',
    'app/AgentsWSL.SshEditors.ps1',
    'app/AgentsWSL.T3.ps1',
    'app/AgentsWSL.ExplorerMenu.ps1',
    'app/AgentsWSL.Status.ps1',
    'app/AgentsWSL.UiControls.ps1',
    'app/AgentsWSL.Window.ps1',
    'config/sandbox.psd1',
    'windows/AgentsWSL.FolderGrid.cs',
    'windows/AgentsWSL.ExplorerMenus.cs',
    'windows/AgentsWSL.ResourceCharts.cs',
    'windows/AgentsWSL.StatusRow.cs',
    'windows/AgentsWSL.Theme.cs',
    'windows/AgentsWSL.WindowPlacement.cs',
)


def verify(record):
    images = re.findall(r'!\[[^\]\n]+\]\(([^)\n]+\.png)\)', (ROOT / 'README.md').read_text('utf-8'))

    if sorted(images) != sorted(IMAGES):
        raise SystemExit('README.md must embed the Home, Folder access, Inbox, Servers and WSL resources example images.')

    rows = []

    for name in (*INPUTS, *IMAGES):
        path = ROOT / name

        if path.suffix == '.png':
            data = path.read_bytes()

            if not data.startswith(b'\x89PNG\r\n\x1a\n'):
                raise SystemExit(f'Expected a PNG image at {name}')
        else:
            data = path.read_text(encoding='utf-8-sig').encode('utf-8')
        rows.append(f'{hashlib.sha256(data).hexdigest()}  {name}\n')

    receipt = ''.join(rows)

    if record:
        RECEIPT.write_text(receipt, encoding='ascii', newline='\n')
    elif not RECEIPT.exists() or RECEIPT.read_text('ascii') != receipt:
        raise SystemExit('Refresh the README images with build/Export-ReadmeImages.ps1.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--record', action='store_true', help='Record the inputs after a successful capture')
    verify(parser.parse_args().record)
