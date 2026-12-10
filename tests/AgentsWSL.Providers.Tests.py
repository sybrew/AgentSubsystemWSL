"""Fixture-only tests for the Linux provider settings merger; run with Python 3.11+."""

from importlib.util import module_from_spec, spec_from_file_location
import json
from pathlib import Path
import tempfile
import tomllib
import unittest

spec = spec_from_file_location(
    'agentswsl_provider_settings',
    Path(__file__).resolve().parents[1] / 'guest' / 'provider-settings.py',
)
settings = module_from_spec(spec)
spec.loader.exec_module(settings)


class ProviderSettingsTests(unittest.TestCase):
    def test_roundtrip(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp).resolve()
            codex = home / '.codex/config.toml'
            codex.parent.mkdir()
            codex.write_text('# custom\nmodel = "local"\n[other]\nvalue = 2\n', encoding='utf-8')
            cursor = home / '.cursor/mcp.json'
            cursor.parent.mkdir()
            cursor.write_text('{"mcpServers":{"other":{"command":"local"}}}', encoding='utf-8')
            path = '/work/Project/mcp.json'
            settings.update(home, path)
            first = codex.read_bytes()
            data = tomllib.loads(first.decode('utf-8'))
            self.assertEqual(data['mcp_servers']['playwright']['args'], ['--config', path])
            self.assertEqual(data['other']['value'], 2)
            self.assertIn(b'# custom', first)
            self.assertEqual(
                json.loads(cursor.read_bytes())['mcpServers']['other']['command'], 'local'
            )
            settings.update(home, path)
            self.assertEqual(first, codex.read_bytes())
            settings.update(home, '')
            self.assertNotIn('mcp_servers', tomllib.loads(codex.read_text(encoding='utf-8')))
            self.assertEqual(
                json.loads(cursor.read_bytes()), {'mcpServers': {'other': {'command': 'local'}}}
            )

    def test_legacy_and_conflict(self):
        old = '[mcp_servers.playwright]\ncommand = "npx"\nargs = ["-y","@playwright/mcp@latest","--config","/dump/config.json"]\n[other]\nx=2\n'
        updated = settings.edit_toml(old, '/dump/config.json')
        self.assertIn(settings.LAUNCHER, updated)
        self.assertNotIn('@latest', updated)
        custom = '[mcp_servers.playwright]\ncommand = "custom"\n'
        self.assertEqual(settings.edit_toml(custom, ''), custom)

        with self.assertRaises(ValueError):
            settings.edit_toml(custom, '/work/project/file')

    def test_malformed_input_preserves_all_files(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp).resolve()
            codex = home / '.codex/config.toml'
            codex.parent.mkdir()
            codex.write_text('invalid=[', encoding='utf-8')

            with self.assertRaises(ValueError):
                settings.update(home, '/dump/config.json')
            self.assertFalse((home / '.cursor/mcp.json').exists())
            self.assertEqual(codex.read_bytes(), b'invalid=[')


if __name__ == '__main__':
    unittest.main()
