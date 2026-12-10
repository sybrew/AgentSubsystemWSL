"""Guest startup probes in private namespaces after Windows checks the real profile."""

import fcntl
import os
from pathlib import Path
import pty
import pwd
import re
import secrets
import select
import signal
import socket
import struct
import subprocess
import sys
import termios
import time


GUARD = '/usr/local/bin/agentswsl-launch'
HOME = Path('/home/agent')
STARTUP_TEXT = {
    'codex': r'(?i)(sign in|log in|select a theme|choose a theme|trust this|OpenAI Codex)',
    'grok': r'(?i)(sign in|log ?in|authenticat|welcome to Grok|trust this|Grok CLI)',
    'agy': r'(?i)(sign in|log ?in|authenticat|welcome to Antigravity|trust this|choose a theme)',
}
ANSI = re.compile(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))')


def interactive(command, env):
    child, terminal = pty.fork()

    if child == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack('HHHH', 35, 115, 0, 0))
        os.execve(GUARD, [GUARD] + ([] if command == 'shell' else [command]), env)
    transcript = b''

    try:
        if command == 'shell':
            # The success string must be constructed by a real interactive login
            # shell. Echoed keystrokes or a progress message cannot match it.
            os.write(
                terminal,
                b'if shopt -q login_shell && [[ $- == *i* ]]; then printf "\\n%s:%s:%s\\n" SHELL_READY "$(id -un)" "$PWD"; fi\n',
            )
        deadline = time.monotonic() + 30

        while time.monotonic() < deadline:
            if not select.select([terminal], [], [], 0.3)[0]:
                continue

            try:
                data = os.read(terminal, 32768)
            except OSError:
                break

            if not data:
                break
            transcript = (transcript + data)[-180000:]
            text = ANSI.sub('', transcript.decode('utf-8', 'replace')).replace('\r', '')

            if command == 'shell':
                if 'SHELL_READY:agent:/home/agent\n' in text:
                    return 'interactive login shell, agent in /home/agent'
            else:
                # Answer only the standard terminal cursor-position query. Do
                # not select a provider, accept a prompt, or send an agent task.
                if b'\x1b[6n' in data:
                    os.write(terminal, b'\x1b[1;1R')
                match = re.search(STARTUP_TEXT[command], text)

                if match:
                    return 'interactive terminal displayed ' + repr(match.group(0))
        detail = ANSI.sub('', transcript.decode('utf-8', 'replace'))
        detail = ' '.join(detail.split())[-650:]
        raise RuntimeError(f'No interactive {command} startup prompt in 30 seconds. {detail}')
    finally:
        os.close(terminal)

        try:
            os.kill(child, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(child, 0)


def desktop(command, env):
    # The unique title identifies only this test's WSLg window. Existing editor
    # sessions have separate data and IPC directories and are never targeted.
    name = 'agentswsl-home-check-' + secrets.token_hex(8) + '.txt'
    document = HOME / name
    document.write_text('AgentSubSystem startup check\n', encoding='utf-8')
    args = [
        GUARD,
        command,
        '--new-window',
        '--wait',
        '--disable-extensions',
        '--disable-extension',
        'vscode.git',
        '--disable-extension',
        'vscode.git-base',
        '--user-data-dir=/home/agent/test-data',
        '--extensions-dir=/home/agent/extensions',
        '--ozone-platform=x11',
        str(document),
    ]

    with (HOME / 'desktop-output').open('w+b') as output:
        proc = subprocess.Popen(
            args, env=env, stdin=subprocess.DEVNULL, stdout=output, stderr=output
        )

        try:
            deadline = time.monotonic() + 45

            while time.monotonic() < deadline:
                listing = subprocess.run(
                    ['/usr/bin/xwininfo', '-root', '-tree'],
                    env=env,
                    capture_output=True,
                    timeout=4,
                    check=True,
                ).stdout
                wid = next(
                    (
                        line.split()[0].decode('ascii')
                        for line in listing.splitlines()
                        if name.encode() in line and line.lstrip().startswith(b'0x')
                    ),
                    None,
                )

                if wid:
                    window = subprocess.run(
                        ['/usr/bin/xwininfo', '-id', wid],
                        env=env,
                        capture_output=True,
                        timeout=4,
                        check=True,
                    )

                    if b'Map State: IsViewable' in window.stdout:
                        return 'WSLg mapped a visible editor window containing the test document'

                if proc.poll() not in (None, 0):
                    break
                time.sleep(0.35)
            output.seek(0)
            raise RuntimeError(
                'No visible editor window. ' + output.read(3000).decode('utf-8', 'replace').strip()
            )
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)


def main(command, surface):
    if command not in {
        'shell',
        'codex',
        'grok',
        'agy',
        'grok-build',
        'antigravity',
        'claude',
    } or surface not in {'Home', 'Tray'}:
        raise ValueError('Unexpected Home command')

    if (
        pwd.getpwuid(os.getuid()).pw_name != 'agent'
        or Path.cwd() != HOME
        or any(HOME.iterdir())
        or os.getpid() > 5
        or any(name != 'lo' for _, name in socket.if_nameindex())
    ):
        raise RuntimeError('Expected the isolated agent home, PID and network namespaces.')

    if not Path('/run/agentswsl-mask-ready').exists():
        raise RuntimeError('The live guest protection check has not finished.')
    runtime = HOME / 'runtime'
    runtime.mkdir(mode=0o700)
    env = {
        'HOME': str(HOME),
        'USER': 'agent',
        'LOGNAME': 'agent',
        'SHELL': '/bin/bash',
        'TERM': 'xterm-256color',
        'LANG': 'C.UTF-8',
        'PATH': '/usr/local/bin:/usr/bin:/bin',
        'XDG_RUNTIME_DIR': str(runtime),
        'DISPLAY': os.environ.get('DISPLAY', ':0'),
        'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/nonexistent',
    }
    version = ''
    program = [command]

    if command == 'claude':
        native = Path('/tmp/test-claude')

        if native.exists():
            native_bin = HOME / '.local/bin'
            native_bin.mkdir(parents=True)
            (native_bin / 'claude').symlink_to(native)
        program = ['/usr/bin/env', '-S', 'PATH=${HOME}/.local/bin:${PATH} claude']

    if command != 'shell':
        result = subprocess.run(
            [GUARD, *program, '--version'], env=env, capture_output=True, text=True, timeout=35
        )
        match = re.search(r'\b\d+\.\d+\.\d+\b', result.stdout)

        if result.returncode or not match:
            raise RuntimeError(
                f'No release version from {command}. {result.stdout} {result.stderr}'
            )
        version = ' ' + match.group()

        if surface == 'Tray' or command == 'claude':
            print(f'PASS {command}{version}: guarded executable reported its version as agent')

            return
    check = desktop if command in {'antigravity', 'grok-build'} else interactive
    print(f'PASS {command}{version}: {check(command, env)}')


if __name__ == '__main__':
    main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else 'Home')
