"""Opt-in check of installed Codex and Grok rule readers in an offline Linux namespace."""

import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import tempfile


def codex_executable():
    launcher = Path('/usr/local/bin/codex').resolve(strict=True)
    if launcher.suffix != '.js':
        return launcher

    vendor = launcher.parents[1] / 'node_modules/@openai/codex-linux-x64/vendor'
    for path in ('*/bin/codex', '*/codex/codex'):
        candidates = list(vendor.glob(path))
        if len(candidates) == 1:
            return candidates[0]
    raise RuntimeError('Cannot locate the Linux executable shipped with the installed Codex CLI.')


def offline_command(home, executable, *args):
    wrapper = shutil.which('bwrap')
    if not wrapper:
        raise RuntimeError('Install bubblewrap in the disposable test distro first.')

    # Give the reader an empty project and only its fixture home, loader, libraries and executable.
    passwd = home.parent / 'passwd'
    passwd.write_text(f'probe:x:{os.getuid()}:{os.getgid()}::/home/probe:/bin/sh\n')
    command = [
        wrapper, '--unshare-all', '--die-with-parent', '--clearenv',
        '--hostname', 'instruction-probe', '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/tmp',
        '--dir', '/workspace', '--chdir', '/workspace', '--bind', str(home), '/home/probe',
        '--setenv', 'HOME', '/home/probe', '--setenv', 'PATH', '/bin', '--setenv', 'USER', 'probe',
        '--ro-bind', str(passwd), '/etc/passwd',
        '--ro-bind', '/usr/lib/x86_64-linux-gnu', '/lib/x86_64-linux-gnu',
        '--ro-bind', '/lib64/ld-linux-x86-64.so.2', '/lib64/ld-linux-x86-64.so.2',
        '--ro-bind', str(executable), '/bin/reader', '--', '/bin/reader', *args,
    ]
    result = subprocess.run(command, check=True, capture_output=True, text=True, timeout=30)
    return json.loads(result.stdout)


def main():
    policy_path = Path(__file__).resolve().parents[1] / 'guest/git-policy.py'
    sync_rules = runpy.run_path(str(policy_path))['sync_rules']
    codex = codex_executable()
    grok = Path('/usr/local/bin/grok').resolve(strict=True)
    desktop = Path.home() / '.codex/packages/app-server-daemon/current/bin/codex'

    with tempfile.TemporaryDirectory(prefix='agentswsl-instruction-check-') as folder:
        home = Path(folder) / 'home'
        home.mkdir()
        marker = 'AgentSubSystem instruction probe ' + secrets.token_hex(16)
        sync_rules(home, True, marker)

        for label, executable in [('Codex CLI', codex), ('Codex desktop SSH backend', desktop)]:
            if label == 'Codex desktop SSH backend' and not executable.is_file():
                print('SKIP Codex desktop SSH backend has not been installed.')
                continue
            prompt = offline_command(home, executable, 'debug', 'prompt-input', 'Hello')
            if marker not in json.dumps(prompt):
                raise RuntimeError(f'{label} omitted the generated instructions from its prompt.')
            print(f'PASS {label} included the marker in its model-visible prompt.')

        rules = offline_command(home, grok, 'inspect', '--json')['projectInstructions']
        size = (home / '.grok/AGENTS.md').stat().st_size
        if not any(rule['scope'] == 'global' and rule['path'] == '/home/probe/.grok/AGENTS.md'
                   and rule['sizeBytes'] == size for rule in rules):
            raise RuntimeError('Grok did not discover the generated global instructions.')
        print('PASS Grok CLI discovered the generated file as a global rule.')


if __name__ == '__main__':
    main()
