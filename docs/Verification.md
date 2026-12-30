# Verifying a release

Run the test commands from the source distribution. The release builder verifies its installers against the portable payload. In release notes, record the package hash, tool versions, pass/fail results and any skipped checks. Keep logs, account names, folder names, diagnostic references and session data in a private location.

## Offline checks

Refresh the README screenshots after changing Home, Folder access, Inbox, Servers, WSL resources or their shared controls. From the source root on Windows 11, run:

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\build\Export-ReadmeImages.ps1
```

The capture uses example folders, a fixed app list, two fictional WordPress sites and a minute of sample resource readings. Home gets its icons from locally installed apps and uses its standard symbols when an icon is unavailable. Review all five PNGs in `.github/assets/` with the UI change. Check that the Servers tab shows only the example sites. Run `python -B build/readme-images.py` to check the captured inputs and images. The release workflow runs the same check.

Run the test driver in Windows PowerShell 5.1. It runs up to eight independent suites at a time in separate processes, leaving two logical processors available where possible. The log groups output and timing by suite. Install Python 3.11 or later to include the Python checks.

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\AgentsWSL.Tests.ps1
```

The default run leaves tests that can take keyboard focus **pending**. Append `-ListOnly` to preview the selection, `-MaxParallel 2` to leave more resources available, or `-MaxParallel 1` to troubleshoot sequentially.

The Home fixture counts layout passes when switching tabs, showing missing apps and repainting. Check that repeated toggles reuse unchanged tiles and icons, and that narrow windows still scroll.

The Windows client fixtures use temporary settings, fake editor paths and an off-screen panel. Check that disabling a connection stops a queued launch, Explorer sharing, remote editor handoff and a reconnect during verification. Ordinary Windows links and the Linux CLI should still work. Editor tests check profile settings and launch arguments without opening signed-in clients. Verify that both editor restrictions start off, work independently and preserve user preferences when turned off again.

Test Codex tool coverage with an isolated home, a disposable guest policy and a local mock server. Use invented thread IDs and a stub desktop tool that records dispatch. Exercise direct and Code Mode calls. A blocked request must never reach the stub, while an unrelated tool must still work. Turn on chat reads and request `includeOutputs=true`. The stub must receive `false`. Check that listing and changes remain blocked and that turning off reads works on the next call. Do not query personal chat history. Repeat this check when updating the client or its remote server.

With Python 3.11 or later on Windows, the driver retries skipped Python checks in the verified `agents` distribution. This can start WSL. Use `-SkipWsl` to keep the run on Windows. If the managed distribution is absent, Linux checks stay pending. A failed ownership check, a failed Linux test or another skip in WSL fails the run.

The driver streams only the required test files and dependencies into temporary Linux directories. Ordinary tests run as `agent`. Only the credential and mountpoint ownership fixtures run as Linux root, in a separate copy. They use inert executables and temporary directories. The driver never selects another distribution or installs dependencies.

For new layout tests, host native controls in a child form where possible. The [resource charts fixture](../tests/AgentsWSL.ResourceCharts.Tests.ps1) checks that the controls have handles and the form stays inactive. A transparent top-level form can still take focus. Keep tests that need real keyboard focus, modal dialogs or window activation in the desktop group.

**Before release**, ask “May I take focus to run the desktop tests?” Wait for a yes before running the full suite locally with `-IncludeDesktop`. The desktop tests run one at a time. Without approval, report the pending tests and leave them for later. The release workflow includes them on its own runner.

These tests exercise keyboard controls, settings, folder-edit races, policy recovery, update integrity and package relocation. The Windows tests use fixtures for actions that could affect running sessions or clipboard contents. They also check that managed launches drop `WSLENV` only in the child process, that the provisioning log omits raw errors, and that mount junctions cannot redirect a saved grant to a replacement drive.

When a test needs an ordinary Windows project or profile, create it under the directory returned by [Get-FixtureRoot.ps1](../tests/Get-FixtureRoot.ps1). The helper resolves junctions in the runner’s temporary directory. Pass any links created inside the fixture to the app unchanged so the tests still exercise the folder policy.

To check the classic menu on an installed copy, enable an app in **Home → Folder menu**. From the source directory, run `powershell.exe -STA -NoProfile -File .\tests\AgentsWSL.ExplorerShell.Tests.ps1 -VerifyInstalled`. It asks Windows for the commands on a folder, the empty space inside it and a file, and compares them with the current selections.

On a disposable installation, enable **Shell** and an enrolled SSH editor. Right-click a new test folder, choose the Shell command, and cancel. Check that the folder list is unchanged. Repeat and accept **Read-only**. In the shell, check the working directory with `pwd` and confirm that `touch example.txt` reports a read-only file system. For a second test folder, choose the SSH editor and **Read-write**, then save a new file and check that it appears in Explorer. Reopen either folder from its context menu and confirm it opens directly with the same access.

The offline driver includes the Linux installer fixtures. To run them separately on Linux, use `python3 -IB tests/AgentsWSL.Installer.Tests.py`. They exercise cached setup, newer Ubuntu patches, package repair and download failures with temporary files and stand-ins for the package manager and network.

Run `python3 -IB tests/AgentsWSL.GitPolicy.Tests.py` as an ordinary Linux user, then run `sudo python3 -IB tests/AgentsWSL.GitPolicy.Tests.py GateCredentialTests`. The latter uses a temporary directory on a Linux filesystem with set-ID support. An inert executable reports the credentials it receives when the restriction is enabled and after a simulated package upgrade. Neither test runs Git or changes the system installation.

## WordPress previews

Run the optional integration test as the Linux agent with Servers enabled, managed MySQL, PHP and nginx installed, and a clean, unpacked WordPress release with built assets. From the project root run both variants.

```sh
python3 -IB tests/Test-WordPressPreview.py /path/to/wordpress
python3 -IB tests/Test-WordPressPreview.py /path/to/wordpress --fixed-url
```

Each run copies WordPress to a disposable environment. It checks the numeric URL, simulates a forwarded browser address with a different port, then returns to the numeric URL. Check that the home page, redirects, login cookies, dashboard, styles and scripts pass on both hosts. The second run pins `WP_HOME` and `WP_SITEURL` to the numeric URL. Both runs check the host filter and, if installed, phpMyAdmin's separate access controls.

## Interface checks

For changes to the [Windows interface](Coding-style.md#windows-interface), run the WinForms fixture from the source root.

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\AgentsWSL.ps1 -SelfTest
```

In [the UI tests](../tests/AgentsWSL.UiTests.ps1), call `Assert-UiDialogLayout $dialog $viewport $dpi` on a visible dialog. For a single-column settings page, pass the section labels with `-Headings`. See the Restrictions and publisher confirmation fixtures. Exercise real controls with sample data and replace operations that would change the user's environment.

- Check the default and minimum sizes. Move between 100%, 125%, 150% and 200% scaling and back. Verify the last field is reachable, text wraps, and the footer stays visible. Check repeated transitions for accumulated growth.
- With a workspace selected, check that the Home dropdown shows its entire border and both launcher headings scale with their labels. Open Folder menu, Restrictions and Workspaces before and after each move. On WSL resources, verify that each dropdown has the same gap to its label and hint, and the settings groups stack with the charts at narrow widths.
- Try light, dark and Windows contrast themes. Use Tab, arrow keys, Space and Escape. Check accessible names and descriptions with Narrator.
- Exercise loading, long messages, success, failure and retry. Confirm that focus, drafts, scroll position and control alignment survive. Opening the dialog or reselecting a saved option should cause no writes.

Review the changed screen visually as well. If it appears in the README, follow the [screenshot refresh steps](#offline-checks).

## Live folder changes

The background tests cover native filename discovery, NTFS journal replay, offline and replaced folders, corrupt indexes, the Windows request checks, and guest upgrade rollback. Journal replay uses synthetic records even on drives without an accessible journal.

To test filename notifications, run `.\tests\Test-ExclusionEvents.ps1` with the managed distro already running. The test uses a temporary Windows directory and a private Linux mount namespace. It checks Windows and Linux creates and renames, moved directories, read-only shares and recovery after missed notifications. The fixture substitutes the top-level mount inventory and counts actual tree walks. Five healthy timer checks should call `find` zero times. Add `-MeasureIdle` to include one 70-second interval and measure the listener process alone.

The same test replays a batch of file and directory exclusions. It checks that Linux keeps one read-only mask per target, the agent can still use ordinary files, and Windows retains the original contents. On kernels with detached mount support, applying the batch should start no external mount commands.

The fixture then adds a directory while the listener is disconnected. On reconnect, Windows can use the NTFS journal to discover the new name. The guest must cover it before returning to idle. The test advances the audit deadline in its private namespace and checks that Windows performs a full scan even with a valid index.

The same fixture mounts the test folder three times in private staging. It verifies the masks as `agent` after the initial scan, after an unchanged remount and after a file is created in Linux. Each pass checks a Windows junction and a WSL symbolic link without following either target. On NTFS with a readable change journal, expect `scan`, `cache` and `journal` in order. A fresh scan is valid when the journal cannot establish continuity.

On Windows, run `.\tests\Test-DisposableDistro.ps1 -FixtureParent <local-NTFS-folder> -LateDrive` using a folder on the Windows system drive. The test assigns a free drive letter to two temporary directories in turn. It verifies that the replacement cannot inherit either share or the inbox and that the original folders return in the same Linux session. It also checks a normal WSL launch before and after a managed launch using a harmless test variable. A second boot checks saved paths with the other folder offline. The test removes its drive mapping and disposable distro. To reuse a downloaded Ubuntu image, pass `-CachedRootfs <archive>`. Setup checks the image against the release's pinned digest.

Use a disposable WSL 2 distro whose name starts with `agentswsl-test-` and two empty Windows test directories named `old` and `new` under one parent. Copy `guest/` and `tests/` into the distro, preserving their relative paths. As root, run `bash tests/Test-LiveFolderAddition.sh 'C:\Example\Fixture'` with the actual Windows parent path. The test keeps a Linux process open and checks when it can read the new share, whether exclusions and read-only access hold, which folders were scanned, and how an interrupted update recovers.

Run the same script with `--remove` or `--remove-service` before the path to test removal of an idle share while another share is being checked. Use `--remove-busy`, `--remove-copy` and `--remove-masked` to verify the restart fallback for a held folder, a busy mount in a separate namespace and a share containing mounted exclusions.

Use `--access` to check both permission changes with a running agent process and an excluded file. Use `--access-busy` to check the restart fallback while a writer holds a file open. In the Windows app, **Verified access** should update only after the guest check succeeds.

## Home and tray

On a configured test installation, run both commands. The tests exercise each surface's launch controls, including setup actions for missing optional apps. They check SSH routes for enrolled Windows clients and use temporary guest profiles for Linux apps. Read the output for skipped routes.

```powershell
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Test-LiveHome.ps1
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\tests\Test-LiveTray.ps1
```

For each supported SSH client, also test the Windows client itself on a disposable installation.

1. Approve a disposable Windows folder as read-only and wait for verification. Close guest sessions before restarting the test distro.
2. Launch from a cold start, then disconnect and reconnect. Verify that both connections require this boot’s mount check. Repeat with a filename exclusion enabled and verify that the first connection waits for the excluded fixture to be masked.
3. In the remote terminal, run `id -un` and expect `agent`. Inspect the fixture with `findmnt --target <mount>`. Attempt to create a uniquely named file inside the fixture and expect a read-only filesystem error.
4. If testing an authenticated provider operation, record it separately from the SSH connection and terminal results.

For Grok Build, leave a disposable workspace open across a managed restart. Attempt to reconnect during the folder check and verify that the new SSH session starts only after verification. If the editor reports that it cannot restore the old session, use **Developer: Reload Window** and open an existing fixture file. Check that the same host pin and per-app key still work.

## Disposable WSL checks

Use a Windows host with an existing default WSL distro, network access and enough local NTFS storage for a separate installation. Supply an existing test directory. Both commands use uniquely named fixtures and remove the test distro after verifying its identity.

```powershell
$fixtureParent = Read-Host 'Existing local NTFS directory for test fixtures'
.\tests\Test-DisposableDistro.ps1 -FixtureParent $fixtureParent
.\tests\Test-DisposableDistro.ps1 -FixtureParent $fixtureParent -CollisionOnly
```

Check the output for read-only and writable folder access, inbox integrity, failed policy updates and repeated provisioning. The collision check should preserve an unrelated WSL registration that occupies the name expected by the fixture.

To test an upgrade, supply the 0.1.25 portable ZIP. The fixture starts with the older Linux mountpoints, upgrades the guest and checks folder order and effective access after one restart.

```powershell
$previous = Read-Host 'Path to the 0.1.25 portable ZIP'
.\tests\Test-DisposableDistro.ps1 -FixtureParent $fixtureParent -LegacyUpgradePackage $previous
```

## Clean Windows and accessibility

Use the [clean-machine checklist](Clean-machine-tests.md) for first install, a real reboot, relocation, sign-in registration and uninstall under a different Windows account. Check contrast themes, spoken Narrator output, keyboard-only operation and movement between physical monitors with different scaling. Record any checks that still require suitable hardware or an authenticated provider session.

## Build and publish

1. Set the version in `windows/Launcher.cs`. For example, use `1.2.3` for `AssemblyInformationalVersion` and `1.2.3.0` for `AssemblyVersion`.
2. In **Actions → Windows release → Run workflow**, select the release branch. The manual run tests Linux and Windows, builds the Windows downloads twice and saves the first set as a workflow artifact. Check that both jobs passed.
3. Push one matching tag, such as `v1.2.3`, on that commit. The tag starts a fresh build. Wait for the **draft** job to finish before publishing. Creating a tag through **Publish release** can lock an empty release before the build finishes.
4. Open the draft. Check the notes, setup EXE, standalone MSI, portable ZIP and `SHA256SUMS.txt`. For a stable release, leave **Set as a pre-release** unchecked. Select **Publish release** when ready. [Immutable releases](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases) lock the tag and assets at publication.

New drafts default to a stable release and include a download guide and changelog. For an existing draft with the same tag, the workflow preserves your title, notes and pre-release choice. Saving a draft alone does not trigger a build.

### Recover an interrupted upload

Use **Re-run failed jobs** to retry the draft job with the original successful build. The job checks the tag against the tested commit, then fills missing files only when every existing asset matches that build. It checks all four uploaded SHA-256 digests and reads back the checksum file.

Each rebuild has new installer identities. If a partial draft belongs to an earlier run, use the artifact from that run to finish it. A complete set is verified against its own checksum file. Conflicting tags, unexpected files, invalid checksums and incomplete published releases stop the job. A published immutable release with missing downloads needs a new version.

### Local verification

Run the packaging checks and the offline GitHub simulations from the source root.

```powershell
python -B tests/Test-Release.py
python -B tests/Test-ReleaseDraft.py
python -B tests/Test-ReleaseWorkflow.py
```

To produce the same downloads locally, run this from the source root on Windows x64 with Python 3.11 or newer. Choose a new output directory.

```powershell
py -3 build\release.py v1.2.3 dist
```

The build requires the Windows .NET Framework compiler, cabinet tool, Windows Installer, Visual Studio C++ x64 build tools and the Windows SDK. The setup EXE caches the standalone MSI under its original filename for repairs. Compare a download's SHA-256 with the published checksum using `Get-FileHash`.

To exercise the installer lifecycle locally, build the same version into a second directory and run the test in Windows PowerShell. It uses temporary product identities for install, repair, rollback, same-version replacement, downgrade rejection and removal.

```powershell
py -3 build\release.py v1.2.3 rebuild
Expand-Archive dist\*-portable.zip -DestinationPath verification
$checks = @{
    MsiPath            = (Get-Item dist\*.msi).FullName
    SameVersionMsiPath = (Get-Item rebuild\*.msi).FullName
    SetupPath          = (Get-Item dist\*-setup.exe).FullName
    PayloadDirectory   = 'verification'
    Version            = '1.2.3'
    Lifecycle          = $true
}
.\tests\AgentsWSL.ReleaseMsi.Tests.ps1 @checks
```

To sign the optional Explorer extension, configure the GitHub Actions secrets `EXPLORER_SIGNING_PFX` (base64-encoded publisher PFX) and `EXPLORER_SIGNING_PASSWORD`. Set the repository variable `EXPLORER_TIMESTAMP_URL` to the certificate provider's RFC 3161 timestamp service. The workflow verifies the extension signature before packaging. The outer EXE and MSI have separate checksums. If the extension is unsigned, generated notes explain that enabling it requires administrator consent. Include this detail when writing your own notes.

To export the project sources, including the release workflow and tests, run `py -3 build\package.py --source ..\AgentSubSystem-source.zip`. Both archives use the explicit file list in `build/package-files.txt`.
