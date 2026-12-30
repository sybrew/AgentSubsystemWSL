"""Check release inputs and archive boundaries without invoking an installer."""

import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from uuid import uuid4
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'build'))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import package
import install
import offline
from release import release_version


class OfflineTests(unittest.TestCase):
    def test_only_skipped_tests_cross_into_the_verified_distro(self):
        registration = uuid4()
        skipped = []

        for name in (
            'Updates.RuntimeTests.test_links',
            'GitPolicy.PolicyTests.test_compiler',
            'GitPolicy.GateCredentialTests.test_identity',
            'FolderMounts.FolderMountTests.test_setup_reserves_only_empty_protected_linux_directories',
        ):
            case = Mock()
            case.id.return_value = name
            skipped.append((case, 'Linux'))

        with (
            patch.dict(os.environ, SystemRoot='Windows', WSLENV='EXAMPLE'),
            patch.object(subprocess, 'run') as launch,
            patch('sys.stdout', new_callable=io.StringIO) as output,
        ):
            offline.retry_skipped(skipped, registration)
            self.assertEqual(os.environ['WSLENV'], 'EXAMPLE')
            self.assertIn('PASS  All 4', output.getvalue())

        self.assertEqual(launch.call_count, 2)

        for call, user, cases in zip(launch.call_args_list, ('agent', 'root'), (skipped[:2], skipped[2:])):
            command = call.args[0]
            self.assertEqual(command[1:5], ['--distribution-id', f'{{{registration}}}', '--user', user])
            self.assertNotIn('WSLENV', call.kwargs['env'])
            self.assertTrue(call.kwargs['check'])

            with ZipFile(io.BytesIO(call.kwargs['input'])) as archive:
                selection = json.loads(archive.read('selection.json'))
                names = [f'{name}.{method}' for name, methods in selection.items() for method in methods]
                self.assertEqual(names, [case.id() for case, _ in cases])
                self.assertIn('tests/offline.py', archive.namelist())
                self.assertNotIn('config/sandbox.psd1', archive.namelist())
                self.assertEqual('guest/activate-agent-update.py' in archive.namelist(), user == 'agent')

    def test_unavailable_wsl_and_empty_selection_do_not_launch_a_distro(self):
        with patch.object(subprocess, 'run') as launch, patch('sys.stdout', new_callable=io.StringIO) as output:
            offline.retry_skipped([(Mock(), 'Linux')], None)
            offline.retry_skipped([], uuid4())
            launch.assert_not_called()
            self.assertIn('PENDING  1', output.getvalue())
            self.assertNotIn('PASS', output.getvalue())

    def test_guest_rejects_the_wrong_account_and_skips(self):
        selection = {'Workspaces': ['LinuxWorkspaceTests.test_workspace']}

        with patch.object(os, 'geteuid', return_value=0, create=True), patch.object(offline, 'run_tests') as run:
            with self.assertRaisesRegex(SystemExit, 'Incorrect Linux user'):
                offline.guest_run(selection)
            run.assert_not_called()

        with (
            patch.object(os, 'geteuid', return_value=1000, create=True),
            patch.object(offline, 'run_tests', return_value=Mock(testsRun=1, skipped=[(Mock(), 'missing')])),
            patch('sys.stdout', new_callable=io.StringIO),
            self.assertRaisesRegex(SystemExit, 'did not complete'),
        ):
            offline.guest_run(selection)


class ReleaseTests(unittest.TestCase):
    @unittest.skipUnless(os.name == 'nt', 'Windows test driver')
    def test_desktop_checks_require_local_opt_in_and_run_in_release_job(self):
        driver = package.ROOT / 'tests/AgentsWSL.Tests.ps1'

        def suites(*flags):
            output = subprocess.check_output(
                ['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass',
                 '-File', str(driver), '-ListOnly', *flags], text=True, timeout=20,
            )
            names = output.splitlines()
            self.assertEqual(len(names), len(set(names)))

            return set(names)

        desktop = {r'..\AgentsWSL.ps1'} | {
            f'AgentsWSL.{name}.Tests.ps1' for name in (
                'TabNavigation', 'Scrollbars', 'ValidationDialogs', 'FolderDialog',
                'WindowPlacement', 'StatusRow', 'WorkspaceDialog', 'HomePowerMenu',
                'ExplorerMenu', 'ExplorerShareDialog',
            )
        }
        background = suites()
        complete = suites('-IncludeDesktop')
        self.assertEqual(background, suites('-SkipWsl'))
        self.assertIn('AgentsWSL.Updates.Tests.ps1', background)
        self.assertIn('AgentsWSL.ResourceCharts.Tests.ps1', background)
        for layout in ('InstructionsWindow', 'HomeLayout', 'AboutLayout', 'ExclusionsWindow'):
            self.assertIn(f'AgentsWSL.{layout}.Tests.ps1', background)
        self.assertTrue(background.isdisjoint(desktop))
        self.assertEqual(background | desktop, complete)
        sources = set(package.package_members(source_only=True))
        for suite in complete:
            path = (driver.parent / suite).resolve().relative_to(package.ROOT).as_posix()
            self.assertIn(path, sources)
        workflow = (package.ROOT / '.github/workflows/release.yml').read_text('utf-8')
        self.assertIn("& (Join-Path $fixture 'tests/AgentsWSL.Tests.ps1') -IncludeDesktop", workflow)

    @unittest.skipUnless(os.name == 'nt', 'Windows batch launcher')
    def test_setup_cmd_uses_windows_powershell_modules(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'Setup.cmd').write_bytes((package.ROOT / 'Setup.cmd').read_bytes())
            (root / 'Setup.ps1').write_text(
                "param([switch]$Repair)\n"
                "if (!$Repair -or $env:PSModulePath -like '*foreign-modules*') { exit 1 }\n"
                "Get-Command Import-PowerShellDataFile -ErrorAction Stop | Out-Null\n"
                "exit 27\n"
            )
            result = subprocess.run(
                [os.environ['ComSpec'], '/d', '/c', 'Setup.cmd', '-Repair'], cwd=root,
                env=dict(os.environ, PSModulePath=str(root / 'foreign-modules')), timeout=20,
            )
            self.assertEqual(result.returncode, 27)

    @unittest.skipUnless(os.name == 'nt', 'Windows PowerShell setup routing')
    def test_setup_delegates_to_installed_copy_only_in_source_tree(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            source = root / 'source with spaces'
            target = root / 'Programs' / 'AgentsWSL'
            target.mkdir(parents=True)
            (source / 'build').mkdir(parents=True)
            (source / 'app').mkdir()
            (source / 'Setup.ps1').write_bytes((package.ROOT / 'Setup.ps1').read_bytes())
            (source / 'app/AgentsWSL.Portable.ps1').write_text("throw 'In-place setup reached'")
            (target / 'Setup.ps1').write_text(
                "param([switch]$Repair, [string]$LegacyConfig)\n"
                "Write-Output ('Installed setup ' + $Repair.IsPresent + ' ' + $LegacyConfig)"
            )
            helper = source / 'build/install.py'
            helper.write_text('import sys\nsys.exit(0)\n')
            command = [Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe',
                       '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', source / 'Setup.ps1']
            env = dict(os.environ, LOCALAPPDATA=str(root), PATH=str(Path(sys.executable).parent) + ';' + os.environ['PATH'])

            def invoke(*args):
                return subprocess.run([*command, *args], env=env, text=True, capture_output=True, timeout=30)

            for args, message in (([], 'False'), (['-Repair'], 'True'), (['-LegacyConfig', 'two words'], 'False two words')):
                result = invoke(*args)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('Installed setup ' + message, result.stdout)
            helper.write_text('import sys\nsys.exit(1)\n')
            failed = invoke('-Repair')
            self.assertNotEqual(failed.returncode, 0)
            self.assertNotIn('Installed setup', failed.stdout)
            helper.unlink()
            self.assertIn('In-place setup reached', invoke().stderr)

    def test_source_install_builds_and_verifies_the_installed_copy(self):
        version = install.source_version()
        stem = f'AgentSubSystem-{version}-windows-x64'

        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {'LOCALAPPDATA': temp}):
            root = Path(temp)
            target = root / 'Programs' / 'AgentsWSL'
            target.mkdir(parents=True)
            (target / 'Setup.ps1').write_bytes(b'current')

            with ZipFile(root / f'{stem}-portable.zip', 'w') as archive:
                archive.writestr('Setup.ps1', b'current')

            with patch.object(install, 'build_release', return_value=root) as build, \
                    patch.object(install.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0)) as run:
                self.assertEqual(install.install_source(), 0)
                self.assertEqual(build.call_args.args[0], 'v' + version)
                run.assert_called_once_with([root / f'{stem}-setup.exe', '--defer-open'])
                (target / 'Setup.ps1').write_bytes(b'old')

                with self.assertRaisesRegex(RuntimeError, 'Setup.ps1'):
                    install.install_source()

    def test_source_install_preserves_failure_and_restart_codes(self):
        with patch.dict(os.environ, {'LOCALAPPDATA': 'unused'}), \
                patch.object(install, 'build_release', return_value=Path('fixture')), \
                patch.object(install.subprocess, 'run') as run:
            for code in (1603, 1641, 3010):
                run.return_value = subprocess.CompletedProcess([], code)
                self.assertEqual(install.install_source(), code)

    def test_tag_matches_installer_version_range(self):
        for tag in ('v0.1.11', 'v1.0.0', 'v255.255.65535'):
            self.assertEqual(release_version(tag), tag[1:])

        for tag in ('1.2.3', 'v01.2.3', 'v1.02.3', 'v1.2.03', 'v1.2.3-rc1',
                    'v256.0.0', 'v0.256.0', 'v0.0.65536', 'v1.2.3\n', 'v١.٢.٣', 'v1.2.3/extra'):
            with self.subTest(tag=tag), self.assertRaises(ValueError):
                release_version(tag)

    def test_public_archives(self):
        with tempfile.TemporaryDirectory() as temp:
            fixture = Path(temp)

            for name in package.BUILD_PRODUCTS:
                (fixture / name).write_bytes(b'test binary')
            (fixture / 'auth.json').write_text('private fixture', encoding='utf-8')
            runtime = fixture / 'app.zip'
            source = fixture / 'source.zip'
            package.build(runtime, binaries=fixture)
            package.build(source, source_only=True)

            with ZipFile(runtime) as binary_zip, ZipFile(source) as source_zip:
                files = set(binary_zip.namelist())
                sources = set(source_zip.namelist())
                for archive in (binary_zip, source_zip):
                    for notice in ('LICENSE', 'assets/Octicons-LICENSE.txt'):
                        with self.subTest(archive=archive.filename, notice=notice):
                            self.assertEqual(archive.read(notice), (package.ROOT / notice).read_bytes())
                self.assertEqual(files - sources, package.BUILD_PRODUCTS | set(package.README_IMAGES.values()))
                self.assertFalse(any(name.startswith(('tests/', 'build/', '.')) for name in files))
                self.assertEqual(
                    {name for name in files if name.startswith('docs/')},
                    {
                        'docs/home.png', 'docs/folder-access.png', 'docs/inbox.png',
                        'docs/servers.png', 'docs/wsl-resources.png', 'docs/Guide.md',
                    },
                )
                layouts = ((source_zip, package.README_IMAGES.keys()), (binary_zip, package.README_IMAGES.values()))

                for archive, images in layouts:
                    readme = archive.read('README.md').decode('utf-8')
                    self.assertEqual(set(re.findall(r'!\[[^\]]+\]\(([^)]+)\)', readme)), set(images))

                    links = re.findall(r'\]\(([^)]+)\)', readme) + re.findall(r'<img src="([^"]+)"', readme)

                    for target in links:
                        link = target.split('#', 1)[0]
                        if link and not link.startswith('https://'):
                            self.assertIn(link, archive.namelist())
                self.assertTrue({'Setup.cmd', 'AgentsWSL.exe', 'windows/Shortcut.cs', 'guest/git-gate.c'} <= files)
                self.assertTrue({'tests/Test-Release.py', 'tests/offline.py', '.github/workflows/release.yml'} <= sources)
                for fixture in (
                    'TestForm.cs', 'TestMonitor.cs', 'InstructionsWindow.Tests.ps1',
                    'HomeLayout.Tests.ps1', 'AboutLayout.Tests.ps1',
                ):
                    self.assertIn(f'tests/AgentsWSL.{fixture}', sources)
                    self.assertNotIn(f'tests/AgentsWSL.{fixture}', files)
                self.assertIn('build/install.py', sources)
                self.assertNotIn('build/install.py', files)
                self.assertIn('.github/FUNDING.yml', sources)
                self.assertNotIn('.github/FUNDING.yml', files)
                contributor_docs = {'CONTRIBUTING.md', 'docs/Coding-style.md', 'docs/Verification.md'}
                self.assertTrue(contributor_docs <= sources)
                self.assertTrue(contributor_docs.isdisjoint(files))
                self.assertNotIn('auth.json', files | sources)

    def test_project_source_notices(self):
        source_types = {'.ps1', '.psd1', '.py', '.sh', '.cmd', '.c', '.cpp', '.cs', '.yml', '.xml'}
        for name in package.package_members(source_only=True):
            path = package.ROOT / name
            # Funding metadata has no executable workflow or project source.
            if name == '.github/FUNDING.yml' or name.startswith('tests/') or path.suffix not in source_types:
                continue
            with self.subTest(name=name):
                header = path.read_text('utf-8-sig').splitlines()[:5]
                self.assertTrue(any('SPDX-License-Identifier: MIT' in line for line in header))
                self.assertTrue(any('SPDX-FileCopyrightText:' in line for line in header))

    def test_reject_unsafe_manifest_even_when_entry_would_be_omitted(self):
        for entries in ('../outside.txt', 'app/../outside.ps1', '.private/file', 'A.ps1\na.ps1', 'A\\B'):
            with self.subTest(entries=entries), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                (root / 'build').mkdir()
                (root / 'build/package-files.txt').write_text(entries, encoding='utf-8')

                with patch.object(package, 'ROOT', root), self.assertRaises(ValueError):
                    package.package_members()


if __name__ == '__main__':
    unittest.main()
