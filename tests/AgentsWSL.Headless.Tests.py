import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("gui_mode", ROOT / "guest/gui-mode.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class DisplayModeTests(unittest.TestCase):
    def test_only_gui_key_changes(self):
        source = ("# keep\r\n[boot]\r\nsystemd=true\r\n"
                  "[general]\r\nguiApplications = true  # keep\r\n"
                  "[custom]\r\nguiApplications=true\r\n")
        changed = module.update_text(source, False)
        self.assertEqual(changed, source.replace("= true  #", "= false  #"))
        self.assertEqual(module.update_text(changed, False), changed)
        self.assertEqual(module.update_text(changed, True), source)

    def test_legacy_config_and_no_terminal_newline(self):
        for source in ("", "[boot]\nsystemd=true", "[general]", "[general]\nkey=42"):
            result = module.update_text(source, False)
            self.assertEqual(result.count("[general]"), 1)
            self.assertEqual(result.count("guiApplications=false"), 1)
            self.assertEqual(module.update_text(result, False), result)
            if "systemd" in source:
                self.assertIn("systemd=true\n", result)

    def test_disables_service_now_and_on_boot(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "wsl.conf"
            unit = Path(folder) / "agentswsl-clipboard.service"
            unit.touch()
            commands = []

            def systemctl(args, check):
                commands.append(args[1:-1])
                self.assertEqual(args[-1], unit.name)
                return subprocess.CompletedProcess(args, 0)

            module.set_mode(path, False, unit, systemctl)
            self.assertIn(["disable", "--now"], commands)
            self.assertEqual(path.read_text(), "[general]\nguiApplications=false\n")
            commands.clear()
            with patch.object(module.shutil, "which", return_value="/usr/bin/tool"), \
                    patch.object(Path, "is_socket", return_value=False):
                module.set_mode(path, True, unit, systemctl)
            self.assertIn(["enable"], commands)
            self.assertNotIn(["start"], commands)

    def test_failed_migration_restores_guest_exactly(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "wsl.conf"
            prior = b"[boot]\r\nsystemd=true"
            path.write_bytes(prior)
            unit = Path(folder) / "agentswsl-clipboard.service"
            unit.touch()
            calls = []

            def systemctl(args, check):
                calls.append(args[1:-1])
                if "--now" in args:
                    raise subprocess.CalledProcessError(1, args)
                return subprocess.CompletedProcess(args, 0)

            with self.assertRaises(subprocess.CalledProcessError):
                module.set_mode(path, False, unit, systemctl)
            self.assertEqual(path.read_bytes(), prior)
            self.assertEqual(calls[-2:], [["enable"], ["start"]])


if __name__ == "__main__":
    unittest.main()
