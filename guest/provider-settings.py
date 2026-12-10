# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Merge the selected Playwright config into this Linux agent's own application settings."""

import copy
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import tomllib

LAUNCHER = '/usr/local/bin/agentswsl-playwright-mcp'
LEGACY_ARGS = ['-y', '@playwright/mcp@latest', '--config']
SECTION = re.compile(r'(?m)^[ \t]*\[mcp_servers\.playwright\][ \t]*(?:#[^\n]*)?\r?$')
NEXT_TABLE = re.compile(r'(?m)^[ \t]*\[{1,2}')


def managed(entry):
    if not isinstance(entry, dict) or set(entry) != {'command', 'args'}:
        return False
    args = entry['args']

    if not isinstance(args, list):
        return False

    return (entry['command'] == LAUNCHER and len(args) == 2 and args[0] == '--config') or (
        entry['command'] == 'npx' and len(args) == 4 and args[:3] == LEGACY_ARGS
    )


def expected_config(data, group, path):
    result = copy.deepcopy(data)
    servers = result.get(group, {})

    if not isinstance(servers, dict):
        raise ValueError(f'{group} has an unsupported structure.')
    old = servers.get('playwright')

    if old is not None and not managed(old):
        if path:
            raise ValueError('An existing custom Playwright entry needs manual review.')

        return result

    if path:
        result.setdefault(group, {})['playwright'] = {
            'command': LAUNCHER,
            'args': ['--config', path],
        }
    elif old is not None:
        del servers['playwright']

        if not servers:
            del result[group]

    return result


def edit_json(original, path):
    data = json.loads(original) if original.strip() else {}
    expected = expected_config(data, 'mcpServers', path)

    return (
        original if data == expected else json.dumps(expected, ensure_ascii=False, indent=2) + '\n'
    )


def edit_toml(original, path):
    data = tomllib.loads(original)
    expected = expected_config(data, 'mcp_servers', path)

    if data == expected:
        return original
    section = SECTION.search(original)
    text = original

    if section:
        end = NEXT_TABLE.search(original, section.end())
        text = original[: section.start()] + (original[end.start() :] if end else '')

    if path:
        text = text.rstrip() + '\n\n[mcp_servers.playwright]\ncommand = ' + json.dumps(LAUNCHER)
        text += '\nargs = ' + json.dumps(['--config', path]) + '\n'
    check = tomllib.loads(text)

    if check.get('mcp_servers') == {} and 'mcp_servers' not in expected:
        del check['mcp_servers']

    if check != expected:
        raise ValueError('Cannot safely merge the existing TOML formatting.')

    return text


def atomic(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        name = out.name

        try:
            out.write(content.encode('utf-8'))
            out.flush()
            os.fsync(out.fileno())
        except BaseException:
            os.unlink(name)
            raise

    try:
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def update(home, selection):
    updates = []

    for relative, editor in [
        ('.cursor/mcp.json', edit_json),
        ('.codex/config.toml', edit_toml),
        ('.gemini/config/mcp_config.json', edit_json),
    ]:
        path = home / relative

        if path.resolve(strict=False) != path:
            raise ValueError('An agent settings path includes a symbolic link.')

        if path.exists() and path.stat().st_size > 4 * 1024 * 1024:
            raise ValueError('Agent settings exceed the safe merge size.')
        old = path.read_text(encoding='utf-8') if path.exists() else ''
        new = editor(old, selection)

        if old != new:
            updates.append((path, path.exists(), old, new))
    applied = []

    try:
        for path, existed, old, new in updates:
            atomic(path, new)
            applied.append((path, existed, old))
    except BaseException:
        for path, existed, old in reversed(applied):
            if existed:
                atomic(path, old)
            else:
                path.unlink(missing_ok=True)
        raise


if __name__ == '__main__':
    update(Path('/home/agent'), sys.argv[1])
