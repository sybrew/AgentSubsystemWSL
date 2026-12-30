"""Run offline Python checks locally and retry only skipped cases in managed WSL."""

import argparse
import importlib.util
import io
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from uuid import UUID
from zipfile import ZIP_DEFLATED, ZipFile


ROOT = Path(__file__).resolve().parents[1]
# Include only fixture inputs. Neither the source tree nor a Windows drive
# needs to be mounted in the guest.
INPUTS = {
    'CodexThreadPolicy': (
        'guest/codex-thread-policy.py', 'guest/provision-guest.sh', 'app/AgentsWSL.Apply.ps1', 'Setup.ps1',
    ),
    'Workspaces': ('guest/workspace.py',),
    'Exclusions': ('guest/watch-exclusions.py', 'guest/hide-secrets.sh', 'guest/provision-guest.sh'),
    'ExclusionRepair': ('guest/repair-exclusions.py', 'guest/hide-secrets.sh', 'guest/watch-exclusions.py'),
    'ServiceInstaller': ('guest/install-services.sh',),
    'ServiceRuntime': ('guest/ass_runtime.py',),
    'Services': ('guest/ass_runtime.py', 'guest/ass_services.py', 'guest/service-monitor.py'),
    'Installer': ('guest/install-software.sh',),
    'GitPolicy': (
        'guest/git-policy.py', 'guest/git-gate.c', 'guest/provision-guest.sh',
        'config/instructions.json', 'tests/policy-recorder.c',
    ),
    'FolderMounts': (
        'guest/check-folders.py', 'guest/live-folders.py', 'guest/provision-guest.sh',
        'guest/hide-secrets.sh', 'app/AgentsWSL.Readiness.ps1',
    ),
    'Providers': ('guest/provider-settings.py',),
    'Updates': ('guest/activate-agent-update.py', 'guest/app-inventory.py'),
    'DesktopUpdate': ('guest/desktop-update.py',),
}


def requires_root(test_id):
    return (
        test_id.startswith('GitPolicy.GateCredentialTests.')
        or test_id == 'FolderMounts.FolderMountTests.test_setup_reserves_only_empty_protected_linux_directories'
    )


def run_tests(selection=None):
    suite = unittest.TestSuite()
    loader = unittest.TestLoader()

    for name in INPUTS:
        if selection is not None and name not in selection:
            continue
        path = ROOT / f'tests/AgentsWSL.{name}.Tests.py'
        spec = importlib.util.spec_from_file_location(name, path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)

        if selection is None:
            suite.addTests(loader.loadTestsFromModule(module))
        else:
            suite.addTests(loader.loadTestsFromNames(selection[name], module))

    result = unittest.TextTestRunner(stream=sys.stdout).run(suite)

    if not result.wasSuccessful() or not result.testsRun:
        raise SystemExit(1)

    return result


def guest_run(selection):
    ids = [f'{name}.{test}' for name, tests in selection.items() for test in tests]

    if any(requires_root(test) != (os.geteuid() == 0) for test in ids):
        raise SystemExit('Incorrect Linux user for the selected tests.')
    result = run_tests(selection)

    for test, reason in result.skipped:
        print(f'PENDING  {test.id()} ({reason})')

    if result.skipped or result.testsRun != len(ids):
        raise SystemExit('WSL did not complete every selected test.')


# Unpack a fresh copy for each user. Root never loads files staged by agent.
BOOTSTRAP = """
import io, json, os, runpy, sys, tempfile, zipfile
with tempfile.TemporaryDirectory(prefix='agents-tests-') as home:
    os.environ['HOME'] = home
    os.chdir(home)
    with zipfile.ZipFile(io.BytesIO(sys.stdin.buffer.read())) as archive:
        archive.extractall()
        selection = json.loads(archive.read('selection.json'))
    runpy.run_path('tests/offline.py')['guest_run'](selection)
"""


def payload(selection):
    buffer = io.BytesIO()
    files = {'tests/offline.py'}

    for name in selection:
        files.add(f'tests/AgentsWSL.{name}.Tests.py')
        files.update(INPUTS[name])

    with ZipFile(buffer, 'w', compression=ZIP_DEFLATED) as archive:
        archive.writestr('selection.json', json.dumps(selection))

        for path in sorted(files):
            archive.writestr(path, (ROOT / path).read_bytes())

    return buffer.getvalue()


def retry_skipped(skipped, distribution):
    if not skipped:
        return

    if distribution is None:
        print(f'PENDING  {len(skipped)} Python checks. Managed WSL is unavailable or disabled.')
        return

    wsl = Path(os.environ['SystemRoot']) / 'System32/wsl.exe'
    env = os.environ.copy()
    env.pop('WSLENV', None)

    for user in ('agent', 'root'):
        selection = {}

        for test, _ in skipped:
            if requires_root(test.id()) == (user == 'root'):
                name, _, method = test.id().partition('.')
                selection.setdefault(name, []).append(method)

        if not selection:
            continue
        count = sum(map(len, selection.values()))
        print(f'Running {count} skipped Python checks in WSL as {user}.', flush=True)
        subprocess.run(
            [wsl, '--distribution-id', f'{{{distribution}}}', '--user', user, '--cd', '/',
             '--exec', '/usr/bin/env', '-i', 'PATH=/usr/bin:/bin', 'LANG=C.UTF-8',
             '/usr/bin/python3', '-IB', '-c', BOOTSTRAP],
            input=payload(selection), env=env, timeout=120, check=True,
        )
    print(f'PASS  All {len(skipped)} skipped Python checks passed in WSL.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--distribution-id', type=UUID)
    options = parser.parse_args()
    retry_skipped(run_tests().skipped, options.distribution_id)
