"""Isolated guest transport checks. Run with Python 3 on Linux as an unprivileged user."""

import os
from pathlib import Path
import pwd
import shlex
import subprocess
import sys
import tempfile
import unittest


if len(sys.argv) > 1 and sys.argv[1] == '--stdin-source':
    sys.argv.pop(1)
    SOURCE = sys.stdin.read()
else:
    SOURCE = (Path(__file__).resolve().parents[1] / 'guest' / 'native-ssh-guest.sh').read_text(
        encoding='utf-8'
    )
FUNCTIONS = SOURCE.split('\ncase ${1:-} in\n', 1)[0]


def bash(script, *arguments):
    return subprocess.run(
        ['/bin/bash', '-s', '--', *arguments],
        input=script,
        text=True,
        capture_output=True,
        timeout=5,
    )


class NativeSshGuestTests(unittest.TestCase):
    def setUp(self):
        # When available keep all test fixtures on a temporary filesystem.
        self.temporary = tempfile.TemporaryDirectory(
            dir='/dev/shm' if os.path.isdir('/dev/shm') else None
        )
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)

    def test_syntax_and_command_envelope(self):
        syntax = subprocess.run(['/bin/bash', '-n'], input=SOURCE, text=True, capture_output=True)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)
        self.assertNotIn('antigravity-server.py', SOURCE, 'SSH must survive removal of older editor releases.')
        self.assertIn('wait_for_access\n\texec "$server"', SOURCE)

        for args in [
            (),
            ('install',),
            ('serve', 'extra'),
            ('host-key', 'extra'),
            ('not-an-action',),
        ]:
            with self.subTest(args=args):
                result = bash(SOURCE, *args)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(result.stdout)

    def test_effective_config_source(self):
        result = bash(FUNCTIONS + '\nwrite_config /dev/stdout\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        config = dict(line.split(' ', 1) for line in result.stdout.splitlines())
        expected = {
            'AllowUsers': 'agent',
            'AuthenticationMethods': 'publickey',
            'PasswordAuthentication': 'no',
            'KbdInteractiveAuthentication': 'no',
            'PermitRootLogin': 'no',
            'UsePAM': 'yes',
            'AuthorizedKeysFile': '/etc/agentswsl-native-ssh/authorized_keys',
            'StrictModes': 'yes',
            'AllowAgentForwarding': 'no',
            'AllowStreamLocalForwarding': 'no',
            'X11Forwarding': 'no',
            'PermitTunnel': 'no',
            'PermitUserRC': 'no',
            'AllowTcpForwarding': 'local',
            'PermitOpen': 'localhost:* 127.0.0.1:* [::1]:*',
            'PermitListen': 'none',
            'GatewayPorts': 'no',
            'Subsystem': 'sftp internal-sftp',
        }

        for directive, value in expected.items():
            self.assertEqual(config.get(directive), value, directive)

    def test_scoped_key_files_and_legacy_route(self):
        for app in ('antigravity', 'grok-build', 'codex', 'vscode', 'claude', 't3'):
            result = bash(
                FUNCTIONS
                + '\nselect_client "$1"; write_config /dev/stdout; echo "$config $workspace"\n',
                app,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            config = result.stdout.splitlines()
            suffix = '' if app == 'antigravity' else '.' + app
            self.assertIn(
                'AuthorizedKeysFile /etc/agentswsl-native-ssh/authorized_keys' + suffix, config
            )
            self.assertEqual(sum(row.startswith('AuthorizedKeysFile ') for row in config), 1)
            self.assertEqual(
                config[-1],
                '/var/lib/agentswsl/native-ssh/sshd_config'
                + suffix
                + (' Antigravity' if app == 'antigravity' else ' Workspace'),
            )
            self.assertIn('PermitOpen localhost:* 127.0.0.1:* [::1]:*', config)
            environment = [row for row in config if row.startswith('SetEnv ')]

            if app == 't3':
                self.assertEqual(len(environment), 1)
                self.assertEqual(set(environment[0].split()[1:]), {
                    'T3CODE_TELEMETRY_ENABLED=false',
                    'T3CODE_OTEL_SDK_DISABLED=1',
                    'DO_NOT_TRACK=1',
                    'OTEL_SDK_DISABLED=true',
                })
            else:
                self.assertEqual(environment, [])
        self.assertNotEqual(bash(FUNCTIONS + '\nselect_client "$1"\n', 'bad-host').returncode, 0)

    def gate(
        self,
        receipt,
        *,
        transaction=False,
        scanner_valid=True,
        failed=False,
        writable=False,
        link=False,
    ):
        # Substitute only kernel/service inputs. The production gate and its control flow are exercised.
        marker = self.directory / 'receipt'
        fixture = self.directory / 'file'

        if receipt is not None:
            fixture.write_text(receipt)
            fixture.chmod(0o666 if writable else 0o600)

            if link:
                marker.symlink_to(fixture)
            else:
                fixture.rename(marker)

        if transaction:
            (self.directory / 'mount-transaction').mkdir()
        # /dev/shm can be noexec. Use a stock root-owned file for scanner metadata and
        # stub its result separately, while exercising the actual receipt checks.
        program = FUNCTIONS.replace(
            'receipt=/run/agentswsl-mask-ready', 'receipt=' + shlex.quote(str(marker))
        )
        program = program.replace('"$scanner" --check-ready', 'check_fixture --check-ready')
        program += f"""
state={shlex.quote(str(self.directory))}
scanner=/usr/bin/bash
stat() {{
    if [[ $2 == %u && $3 == "$state/receipt" ]]; then echo 0; else command stat "$@"; fi
}}
systemctl() {{ [[ $1 == is-failed && {int(failed)} == 1 ]]; }}
sleep() {{ SECONDS=$((SECONDS + 86400)); }}
check_fixture() {{ [[ $1 == --check-ready && {int(scanner_valid)} == 1 ]]; }}
wait_for_access
"""

        return bash(program)

    def test_ready_receipt(self):
        self.assertEqual(self.gate('signature').returncode, 0)

    def test_missing_receipt(self):
        self.assertNotEqual(self.gate(None).returncode, 0)

    def test_empty_receipt(self):
        self.assertNotEqual(self.gate('').returncode, 0)

    def test_changed_policy(self):
        self.assertNotEqual(self.gate('old-signature', scanner_valid=False).returncode, 0)

    def test_failed_service(self):
        self.assertNotEqual(self.gate('signature', failed=True).returncode, 0)

    def test_incomplete_mount_transaction(self):
        self.assertNotEqual(self.gate('signature', transaction=True).returncode, 0)

    def test_untrusted_receipt_mode(self):
        self.assertNotEqual(self.gate('signature', writable=True).returncode, 0)

    def test_receipt_symlink(self):
        self.assertNotEqual(self.gate('signature', link=True).returncode, 0)

    @unittest.skipIf(os.getuid() == 0, 'Workspace checks should be run as an unprivileged account')
    def test_workspace_creation_reuse_and_symlink(self):
        home = pwd.getpwuid(os.getuid()).pw_dir
        program = FUNCTIONS.replace('pw_dir != "/home/agent"', f'pw_dir != {home!r}').replace(
            'os.open("/home/agent", flags)', f'os.open({str(self.directory)!r}, flags)'
        )
        program += '\nrunuser() { [[ $1 == -u && $2 == agent && $3 == -- ]]; shift 3; "$@"; }\n'

        for app, folder in (('antigravity', 'Antigravity'), ('vscode', 'Workspace')):
            for mode in ('create', 'create', 'check'):
                result = bash(program + f'select_client {app}; check_agent_workspace {mode}\n')
                self.assertEqual(result.returncode, 0, result.stderr)
            workspace = self.directory / folder
            self.assertEqual(workspace.stat().st_mode & 0o777, 0o700)
            workspace.rmdir()
            workspace.symlink_to(self.directory)
            self.assertNotEqual(
                bash(program + f'select_client {app}; check_agent_workspace create\n').returncode, 0
            )


if __name__ == '__main__':
    unittest.main()
