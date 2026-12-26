# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Install a managed Codex Desktop tool guard inside the owned distro only."""

import json
import os
from pathlib import Path
import shlex
import stat
import sys
import tempfile


DIRECTORY = Path("/etc/codex")
FLAG = "agentswsl-allow-thread-reads"
ENABLED = b"AgentSubSystem: allow read_thread without tool outputs\n"

# App-server can concatenate a dynamic namespace and tool with no separator.
# Thread IDs do not reliably identify the host. This covers all desktop hosts.
MATCHER = (
    r"^(?:mcp__)?codex_app(?:__|[.])?"
    r"(?:(?:[a-z]+_)*threads?(?:_[a-z]+)*|create_side_chat|get_handoff_status|list_projects"
    r"|capture_screen_context|read_page_reference)$"
)

# Embed the guard in the immutable policy. The only live input outside the
# hook event is the root-owned marker, never a project script or user config.
GUARD = r"""
import json
from pathlib import Path
import re
import stat
import sys

marker = Path(marker)
parent = marker.parent.lstat()

if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != owner or parent.st_mode & 0o022:
    sys.exit(1)

info = marker.lstat()

if (not stat.S_ISREG(info.st_mode) or info.st_uid != owner or stat.S_IMODE(info.st_mode) != 0o644
        or info.st_size != len(enabled) or marker.read_bytes() != enabled):
    sys.exit(1)

event = json.load(sys.stdin.buffer)

if event["hook_event_name"] != "PreToolUse" or event["tool_name"] not in (
    "codex_appread_thread", "codex_app.read_thread", "codex_app__read_thread", "mcp__codex_app__read_thread",
):
    sys.exit(1)

args = event["tool_input"]
fields = {
    "threadId": str, "cursor": str, "hostId": str, "includeTurns": bool, "includeOutputs": bool,
    "itemCursor": str, "itemLimit": int, "maxOutputCharsPerItem": int, "turnLimit": int,
}

if not isinstance(args, dict) or any(type(value) is not fields.get(key) for key, value in args.items()):
    sys.exit(1)

if not re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", args["threadId"], re.ASCII | re.I):
    sys.exit(1)

args["includeOutputs"] = False
print(json.dumps({"hookSpecificOutput": {
    "hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": args,
}}))
"""


def render_policy(directory, owner):
    marker = (directory / FLAG).as_posix()
    code = f"marker = {marker!r}\nowner = {owner!r}\nenabled = {ENABLED!r}\n" + GUARD
    # Codex needs a nonempty stderr message with exit 2. Convert invalid input,
    # missing flags and interpreter failures into that same blocking response.
    command = (
        f"/usr/bin/python3 -I -B -S -c {shlex.quote(code)} 2>/dev/null || "
        '{ echo "AgentSubSystem blocks this desktop tool. Use the context supplied in this chat." >&2; exit 2; }'
    )
    return f"""# AgentSubSystem managed guest policy
[features]
hooks = true

[[hooks.PreToolUse]]
matcher = "{MATCHER}"

[[hooks.PreToolUse.hooks]]
type = "command"
command = {json.dumps(command)}
timeout = 5
""".encode("ascii")


def matches(path, owner, content):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None

    return (
        stat.S_ISREG(info.st_mode)
        and info.st_uid == owner
        and stat.S_IMODE(info.st_mode) == 0o644
        and info.st_size == len(content)
        and path.read_bytes() == content
    )


def publish(path, owner, content):
    # Publish a complete file without replacing a concurrent administrator edit.
    with tempfile.NamedTemporaryFile(dir=path.parent) as staged:
        staged.write(content)
        staged.flush()
        os.fchmod(staged.fileno(), 0o644)
        os.fsync(staged.fileno())

        try:
            os.link(staged.name, path)
        except FileExistsError:
            pass

    return matches(path, owner, content)


def install(directory, owner, change=None):
    if change not in (None, "allow", "block"):
        raise ValueError("Invalid Codex policy change.")

    try:
        directory.mkdir(mode=0o755)
    except FileExistsError:
        pass
    else:
        # Provisioning uses umask 077. Codex runs unprivileged.
        directory.chmod(0o755)

    info = directory.lstat()

    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != owner
            or info.st_mode & 0o022 or not info.st_mode & 0o001):
        return "preserved"

    path = directory / "requirements.toml"
    marker = directory / FLAG
    policy = render_policy(directory, owner)
    current = matches(path, owner, policy)
    allowed = matches(marker, owner, ENABLED)

    if current is False or allowed is False:
        return "preserved"

    if change == "block" and allowed:
        marker.unlink()

    if not current and not publish(path, owner, policy):
        return "preserved"

    if change == "allow" and not allowed and not publish(marker, owner, ENABLED):
        return "preserved"

    enabled = matches(marker, owner, ENABLED)

    if enabled is False or (change and bool(enabled) != (change == "allow")):
        return "preserved"

    return "allowed" if enabled else "managed"


if __name__ == "__main__":
    if os.geteuid() != 0:
        raise SystemExit("Managed Codex policy requires guest root.")

    if len(sys.argv) > 2:
        raise SystemExit("Expected at most one policy change.")

    print(install(DIRECTORY, 0, *sys.argv[1:]))
