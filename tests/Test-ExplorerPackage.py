"""Verify the independently deployable Explorer extension without registering it."""

import argparse
import struct
from xml.etree import ElementTree as ET
from pathlib import Path
from zipfile import ZipFile


NAMESPACES = {
    'app': 'http://schemas.microsoft.com/appx/manifest/foundation/windows10',
    'com': 'http://schemas.microsoft.com/appx/manifest/com/windows10',
    'menu': 'http://schemas.microsoft.com/appx/manifest/desktop/windows10/4',
    'verb': 'http://schemas.microsoft.com/appx/manifest/desktop/windows10/5',
    'uap': 'http://schemas.microsoft.com/appx/manifest/uap/windows10',
}
VERBS = ('GrokBuildSsh', 'AntigravitySsh', 'VsCodeSsh', 'CodexSsh', 'ClaudeSsh',
         'Grok', 'Codex', 'Antigravity', 'Claude', 'Terminal', 'OpenCode')


def verify(path, version):
    with ZipFile(path) as archive:
        manifest = ET.fromstring(archive.read('AppxManifest.xml'))
        identity = manifest.find('app:Identity', NAMESPACES)
        assert identity.get('Name') == 'Sybrew.AgentsSubsystem.Explorer'
        assert identity.get('ProcessorArchitecture') == 'x64'
        assert identity.get('Version') == version + '.0'
        assert manifest.findtext('app:Properties/app:DisplayName', namespaces=NAMESPACES) == 'AgentSubSystem folder commands'
        members = {'AppxManifest.xml', '[Content_Types].xml', 'AppxBlockMap.xml', 'ExplorerCommand.dll',
                   'ExplorerHost.exe', 'LICENSE.txt', 'Logo44.png', 'Logo50.png', 'Logo150.png'}
        assert archive.read('LICENSE.txt') == (Path(__file__).resolve().parents[1] / 'LICENSE').read_bytes()
        publisher = identity.get('Publisher')

        if 'OID.2.25.311729368913984317654407730594956997722' in publisher:
            assert publisher == 'CN=Agents SubSystem Development, OID.2.25.311729368913984317654407730594956997722=1'
        else:
            members.add('AppxSignature.p7x')
        assert sorted(archive.namelist()) == sorted(members)
        assert archive.testzip() is None

        for size in (44, 50, 150):
            png = archive.read(f'Logo{size}.png')
            assert png.startswith(b'\x89PNG\r\n\x1a\n') and struct.unpack_from('>2I', png, 16) == (size, size)

        for binary, is_dll in (('ExplorerCommand.dll', True), ('ExplorerHost.exe', False)):
            pe = archive.read(binary)
            offset = struct.unpack_from('<I', pe, 60)[0]
            assert pe.startswith(b'MZ') and pe[offset:offset + 6] == b'PE\x00\x00\x64\x86'
            flags = struct.unpack_from('<H', pe, offset + 22)[0]
            assert bool(flags & 0x2000) == is_dll

        commands = manifest.findall('.//menu:FileExplorerContextMenus/verb:ItemType', NAMESPACES)
        assert [node.get('Type') for node in commands] == ['Directory', r'Directory\Background']
        expected_classes = set()

        for node, group, suffix in zip(commands, ('81', '82'), ('', 'Background')):
            expected = {name + suffix: f'bf9c9c4b-cdd1-42ac-8b1b-3920b2c7{group}{n:02x}'
                        for n, name in enumerate(VERBS, 1)}
            verbs = node.findall('verb:Verb', NAMESPACES)
            assert len(verbs) == len(expected) and {v.get('Id'): v.get('Clsid').lower() for v in verbs} == expected
            expected_classes.update(expected.values())
        classes = manifest.findall('.//com:SurrogateServer/com:Class', NAMESPACES)
        assert len(classes) == len(expected_classes) and {c.get('Id').lower() for c in classes} == expected_classes
        assert all(c.get('Path') == 'ExplorerCommand.dll' and c.get('ThreadingModel') == 'STA' for c in classes)
        app = manifest.find('app:Applications/app:Application', NAMESPACES)
        assert app.get('Executable') == 'ExplorerHost.exe'
        visual = app.find('uap:VisualElements', NAMESPACES)
        assert visual.get('AppListEntry') == 'none' and visual.get('DisplayName') == 'AgentSubSystem'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('package')
    parser.add_argument('version')
    args = parser.parse_args()
    verify(args.package, args.version)
    print(f'PASS  Explorer package identity, payload, architecture and {len(VERBS)} commands on both folder surfaces.')
