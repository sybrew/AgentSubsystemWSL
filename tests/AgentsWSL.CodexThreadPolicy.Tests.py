"""Fixture-only tests for the managed Linux Codex Desktop tool policy."""

from importlib.util import module_from_spec, spec_from_file_location
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import tomllib
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
spec = spec_from_file_location("codex_policy", ROOT / "guest/codex-thread-policy.py")
policy = module_from_spec(spec)
spec.loader.exec_module(policy)
requirements = tomllib.loads(policy.render_policy(policy.DIRECTORY, 0).decode("ascii"))
THREAD = "00000000-0000-7000-8000-000000000001"


class CodexPolicyTests(unittest.TestCase):
    def test_managed_pre_tool_use(self):
        self.assertEqual(set(requirements), {"features", "hooks"})
        self.assertEqual(requirements["features"], {"hooks": True})
        self.assertEqual(set(requirements["hooks"]), {"PreToolUse"})
        event, = requirements["hooks"]["PreToolUse"]
        hook, = event["hooks"]
        self.assertEqual(hook["type"], "command")
        self.assertFalse(hook.get("async", False))
        self.assertEqual(hook["timeout"], 5)
        self.assertIn("/usr/bin/python3 -I -B -S -c", hook["command"])
        self.assertIn("/etc/codex/agentswsl-allow-thread-reads", hook["command"])

    def test_dynamic_and_mcp_tool_names(self):
        matcher = re.compile(requirements["hooks"]["PreToolUse"][0]["matcher"])
        tools = (
            "read_thread", "read_thread_terminal", "send_message_to_thread", "set_thread_title",
            "list_threads", "list_archived_threads", "share_thread", "create_thread", "fork_thread",
            "wait_threads", "handoff_thread", "create_side_chat", "get_handoff_status", "list_projects",
            "capture_screen_context", "read_page_reference",
        )

        for prefix in ("codex_app", "codex_app.", "codex_app__", "mcp__codex_app__"):
            for name in tools:
                self.assertIsNotNone(matcher.search(prefix + name), prefix + name)

        for name in (
            "codex_appother", "codex_appget_local_time", "mcp__codex_app__open_file", "read_thread",
            "mcp__other__read_thread", "mcp__codex_apps__list_threads", "shell", "apply_patch",
        ):
            self.assertIsNone(matcher.search(name), name)

    def test_owned_guest_only_on_setup_and_repair(self):
        apply = (ROOT / "app/AgentsWSL.Apply.ps1").read_text(encoding="utf-8-sig")
        setup = (ROOT / "Setup.ps1").read_text(encoding="utf-8-sig")
        guest = (ROOT / "guest/provision-guest.sh").read_text(encoding="utf-8")
        self.assertIn("Install-AgentsCodexThreadPolicy $owner", setup)
        self.assertIn("Install-AgentsCodexThreadPolicy $owner", apply)
        self.assertIn("Invoke-AgentsGuest codex-thread-policy @($Owner.Token) -RegistrationId", apply)
        self.assertIn("Invoke-AgentsGuest codex-thread-policy @($Owner.Token, $Change) -RegistrationId", apply)
        self.assertIn("guest\\codex-thread-policy.py", apply)
        action = guest.split("codex-thread-policy|repair-profile)", 1)[1].split(";;", 1)[0].strip()
        self.assertTrue(action.startswith('validate_owner "$@"'))
        self.assertIn("/usr/bin/python3 -I -B -", action)
        self.assertIn('$3 == allow || $3 == block', action)

    def test_invalid_change_never_installs(self):
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp) / "policy"

            with self.assertRaises(ValueError):
                policy.install(target, 0, "toggle")

            self.assertFalse(target.exists())


@unittest.skipUnless(sys.platform == "linux", "Requires Linux filesystem permissions and shell")
class CodexInstallTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.folder = self.root / "codex"
        self.target = self.folder / "requirements.toml"
        self.marker = self.folder / policy.FLAG
        self.owner = os.geteuid()
        self.expected = policy.render_policy(self.folder, self.owner)
        self.command = tomllib.loads(self.expected.decode("ascii"))["hooks"]["PreToolUse"][0]["hooks"][0]["command"]

    def install(self, change=None):
        return policy.install(self.folder, self.owner, change)

    def run_hook(self, name="codex_appread_thread", args=None, raw=None):
        event = {
            "hook_event_name": "PreToolUse",
            "tool_name": name,
            "tool_input": {"threadId": THREAD} if args is None else args,
        }
        return subprocess.run(
            ["/bin/sh", "-c", self.command], input=json.dumps(event) if raw is None else raw,
            text=True, capture_output=True, timeout=5,
        )

    def blocked(self, *args, **kwargs):
        result = self.run_hook(*args, **kwargs)
        self.assertEqual(result.returncode, 2)
        self.assertIn("AgentSubSystem blocks", result.stderr)
        self.assertNotIn(THREAD, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_publish_under_setup_umask_and_block(self):
        mask = os.umask(0o077)

        try:
            self.assertEqual(self.install(), "managed")
        finally:
            os.umask(mask)

        self.assertEqual(stat.S_IMODE(self.folder.stat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(self.target.stat().st_mode), 0o644)
        inode = self.target.stat().st_ino
        self.assertEqual(self.install(), "managed")
        self.assertEqual(inode, self.target.stat().st_ino)
        self.assertEqual([self.target], list(self.folder.iterdir()))
        self.assertEqual(self.target.read_bytes(), self.expected)
        self.blocked()

    def test_existing_hook_observes_toggles_and_strips_outputs(self):
        self.assertEqual(self.install(), "managed")
        inode = self.target.stat().st_ino
        self.blocked()
        self.assertEqual(self.install("allow"), "allowed")
        self.assertEqual(self.install(), "allowed")
        self.assertEqual(self.install("allow"), "allowed")
        self.assertEqual(self.marker.read_bytes(), policy.ENABLED)
        self.assertEqual(stat.S_IMODE(self.marker.stat().st_mode), 0o644)
        variants = (
            ("codex_appread_thread", {}),
            ("codex_app.read_thread", {"includeTurns": False, "includeOutputs": False}),
            ("codex_app__read_thread", {"hostId": "fixture", "includeOutputs": True}),
            ("mcp__codex_app__read_thread", {"itemCursor": "next", "itemLimit": 2, "turnLimit": 1}),
        )

        for name, options in variants:
            args = {"threadId": THREAD, **options}
            result = self.run_hook(name, args)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stderr, "")
            self.assertEqual(json.loads(result.stdout), {"hookSpecificOutput": {
                "hookEventName": "PreToolUse", "permissionDecision": "allow",
                "updatedInput": {**args, "includeOutputs": False},
            }})

        self.assertEqual(self.install("block"), "managed")
        self.assertEqual(self.install(), "managed")
        self.assertEqual(self.install("block"), "managed")
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.target.stat().st_ino, inode)
        self.assertEqual(self.target.read_bytes(), self.expected)
        self.blocked()

    def test_opt_in_retains_other_blocks_and_rejects_malformed_requests(self):
        self.assertEqual(self.install("allow"), "allowed")

        for name in (
            "read_thread", "codex_appread_thread_terminal", "codex_applist_threads",
            "codex_appsend_message_to_thread", "codex_appcapture_screen_context", "codex_appread_page_reference",
            "codex_applist_projects", "codex_appshare_thread", "codex_appfork_thread",
        ):
            self.blocked(name)

        for args in (
            {}, {"threadId": "*"}, {"threadId": THREAD + " "}, {"threadId": 2}, {"threadId": THREAD, "extra": 1},
            {"threadId": THREAD, "includeOutputs": "yes"}, {"threadId": THREAD, "itemLimit": True},
        ):
            self.blocked(args=args)

        self.blocked(raw="{")
        self.command = self.command.replace("/usr/bin/python3", "/missing-interpreter")
        self.blocked()

    def test_unsafe_marker_never_grants_reads_or_replaces_admin_content(self):
        self.assertEqual(self.install("allow"), "allowed")
        self.marker.chmod(0o666)
        self.assertEqual(self.install("block"), "preserved")
        self.blocked()
        self.marker.chmod(0o644)
        self.marker.write_bytes(b"administrator")
        self.assertEqual(self.install("allow"), "preserved")
        self.assertEqual(self.marker.read_bytes(), b"administrator")
        self.blocked()
        self.marker.unlink()
        other = self.root / "other"
        other.write_bytes(policy.ENABLED)
        other.chmod(0o644)
        self.marker.symlink_to(other)
        self.assertEqual(self.install("block"), "preserved")
        self.assertTrue(self.marker.is_symlink())
        self.blocked()

    def test_existing_admin_policy_and_edits_survive(self):
        self.folder.mkdir(mode=0o755)
        self.folder.chmod(0o755)

        for content in (b"", b"[invalid", b"[features]\nhooks = false\n", self.expected + b"# edit"):
            self.target.write_bytes(content)
            self.assertEqual(self.install("allow"), "preserved")
            self.assertFalse(self.marker.exists())
            self.assertEqual(self.target.read_bytes(), content)

        self.target.write_bytes(self.expected)
        self.target.chmod(0o666)
        self.assertEqual(self.install(), "preserved")
        self.assertEqual(stat.S_IMODE(self.target.stat().st_mode), 0o666)

    def test_reject_unsafe_paths(self):
        self.folder.symlink_to(self.root)
        self.assertEqual(self.install(), "preserved")
        self.assertFalse(self.target.exists())
        self.folder.unlink()
        self.folder.mkdir()
        self.folder.chmod(0o777)
        self.assertEqual(self.install(), "preserved")
        self.folder.chmod(0o755)
        self.assertEqual(policy.install(self.folder, self.owner + 1), "preserved")
        self.target.symlink_to(self.root / "absent")
        self.assertEqual(self.install(), "preserved")
        self.assertTrue(self.target.is_symlink())
        self.assertFalse(self.target.exists())

    def test_concurrent_admin_publish_wins(self):
        original = os.link

        def publish_admin_policy(source, target):
            target.write_bytes(b"# admin policy")
            return original(source, target)

        with patch.object(os, "link", publish_admin_policy):
            self.assertEqual(self.install("allow"), "preserved")

        self.assertEqual(self.target.read_bytes(), b"# admin policy")
        self.assertEqual([self.target], list(self.folder.iterdir()))


if __name__ == "__main__":
    unittest.main()
