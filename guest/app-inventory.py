# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Discover launchable executables and check regular editor profiles as the Linux agent."""

import filecmp
import json
import os
from pathlib import Path
import pwd
import shutil
import stat
import sys


EDITOR_FOLDERS = {'grok-build': 'Cursor', 'antigravity': 'Antigravity IDE'}
GIT_GATE_PATHS = ('/usr/bin/git', '/usr/lib/git-core/git', '/usr/local/sbin/agentswsl-git-gate')


def check_editor_profile(command, home, config_root=None):
    base = Path(config_root) if config_root else home / '.config'

    if not base.is_absolute() or '..' in base.parts:
        raise RuntimeError('The editor configuration directory must be an absolute path.')

    def check_directory(target):
        # Walk ancestors without following a redirection to an unrelated profile.
        # If a directory is absent, its nearest existing parent must support mkdir.
        for directory in (*reversed(target.parents), target):
            try:
                mode = directory.lstat().st_mode
            except FileNotFoundError:
                directory = directory.parent
                break
            except PermissionError:
                raise RuntimeError(f'The Linux agent cannot traverse {directory.parent}.') from None

            if stat.S_ISLNK(mode):
                raise RuntimeError(f'Verify the redirected editor directory manually: {directory}')

            if not stat.S_ISDIR(mode):
                raise RuntimeError(f'The editor profile needs a directory at {directory}.')

        if not os.access(directory, os.R_OK | os.W_OK | os.X_OK):
            repair = (
                'Run Setup.cmd -Repair using the updated AgentSubSystem package, then retry.'
                if base == home / '.config'
                else 'Check the configured XDG_CONFIG_HOME permissions.'
            )
            raise RuntimeError(
                f'The Linux agent cannot create editor data in {directory}. {repair}'
            )

    # The pinned products use Cursor and Antigravity IDE for their Linux user data.
    # Each editor writes both per-profile application state and User settings.
    editor_root = base / EDITOR_FOLDERS[command]

    for target in (base, editor_root, editor_root / 'User'):
        check_directory(target)


def needs_git_gate_upgrade():
    for path in GIT_GATE_PATHS:
        try:
            if os.stat(path).st_mode & (stat.S_ISUID | stat.S_ISGID):
                return True
        except FileNotFoundError:
            continue

    # A revision file alone can be left behind when restrictions are turned off.
    gate = Path(GIT_GATE_PATHS[-1])
    if not gate.is_file():
        return False
    revision = gate.with_suffix('.revision')
    try:
        return revision.is_symlink() or not revision.is_file() or revision.read_bytes().rstrip(b'\n') != b'3'
    except OSError:
        return True


def inventory(commands, home, config_root=None):
    # Anthropic's native installer puts its executable in the user's bin
    # directory. WSL launches this inventory without loading a shell profile.
    claude_path = os.pathsep.join(
        (str(home / '.local' / 'bin'), os.environ.get('PATH', os.defpath))
    )
    found = [
        command
        for command in commands
        if shutil.which(command, path=claude_path if command == 'claude' else None)
    ]
    problems = {}

    for command in found:
        if command in EDITOR_FOLDERS:
            try:
                check_editor_profile(command, home, config_root)
            except (OSError, RuntimeError) as error:
                problems[command] = str(error)

    result = {'available': found, 'profileIssues': problems, 'legacyGitGate': needs_git_gate_upgrade()}

    if '/usr/bin/git' in commands:
        gate = '/usr/local/sbin/agentswsl-git-gate'
        result['gitRestricted'] = os.path.isfile('/usr/bin/git') and os.path.isfile(gate) and filecmp.cmp('/usr/bin/git', gate, shallow=False)
    return result


if __name__ == '__main__':
    if (
        os.getuid() == 0
        or pwd.getpwuid(os.getuid()).pw_name != 'agent'
        or Path.home() != Path('/home/agent')
    ):
        sys.exit('Expected the unprivileged Linux agent profile.')
    print(
        json.dumps(inventory(json.load(sys.stdin), Path.home(), os.environ.get('XDG_CONFIG_HOME')))
    )
