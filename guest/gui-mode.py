# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Change only the managed distribution's WSLg preference."""

import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile


def update_text(text, enabled):
    newline = "\r\n" if "\r\n" in text else "\n"
    setting = f"guiApplications={'true' if enabled else 'false'}"
    lines = text.splitlines(keepends=True)
    general = False
    header = None
    found = False
    result = []

    for line in lines:
        section = re.match(r"^\s*\[([^\]]+)\]", line)
        if section:
            general = section[1].casefold() == "general"
            if general:
                header = len(result) + 1
        elif general:
            match = re.match(r"^(\s*guiApplications\s*=\s*)([^#;\s]*)(.*)$",
                             line.rstrip("\r\n"), re.I)
            if match:
                found = True
                ending = line[len(line.rstrip("\r\n")):]
                value = "true" if enabled else "false"
                line = match[1] + value + match[3] + ending
        result.append(line)

    if not found:
        if header is None:
            if result and not result[-1].endswith("\n"):
                result.append(newline)
            result.extend(("[general]" + newline, setting + newline))
        else:
            if not result[header - 1].endswith("\n"):
                result[header - 1] += newline
            result.insert(header, setting + newline)
    return "".join(result)


def replace_contents(path, output, mode):
    fd, name = tempfile.mkstemp(dir=path.parent)
    temp = Path(name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(output)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(temp, mode)
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def set_mode(path, enabled, unit=None, systemctl=subprocess.run):
    previous = path.read_bytes() if path.exists() else None
    data = previous or b""
    output = update_text(data.decode("utf-8"), enabled).encode("utf-8")
    mode = stat.S_IMODE(path.stat().st_mode) if previous is not None else 0o644
    has_unit = unit is not None and unit.is_file()
    if has_unit:
        def service(*args, check=True):
            return systemctl(["systemctl", *args, unit.name], check=check).returncode == 0

        was_enabled = service("is-enabled", "--quiet", check=False)
        was_active = service("is-active", "--quiet", check=False)
    if output != data:
        replace_contents(path, output, mode)
    if not has_unit:
        return
    try:
        if enabled and all(shutil.which(name) for name in ("wl-paste", "wl-copy", "convert")):
            service("enable")
            if Path("/mnt/wslg/runtime-dir/wayland-0").is_socket():
                service("start")
        else:
            service("disable", "--now")
    except Exception:
        if output != data:
            if previous is None:
                path.unlink()
            else:
                replace_contents(path, previous, mode)
        service("enable" if was_enabled else "disable")
        service("start" if was_active else "stop")
        raise


if __name__ == "__main__":
    if sys.argv[1:] not in (["true"], ["false"]):
        sys.exit("Expected true or false for Linux GUI applications.")
    set_mode(Path("/etc/wsl.conf"), sys.argv[1] == "true",
             Path("/etc/systemd/system/agentswsl-clipboard.service"))
