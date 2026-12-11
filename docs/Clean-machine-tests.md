# Windows 11 x64 clean-machine acceptance

Run these checks in a disposable Windows 11 x64 VM with nested virtualization, a new standard local account, an administrator credential for Windows features, and a second virtual disk mounted as `D:`. Save a clean snapshot before starting. Use the same release ZIP on both snapshots. Record the ZIP's SHA-256, Windows build, WSL version and pass/fail results. The steps exercise a real reboot, guest provisioning and current-user Windows registration.

## Install and resume after reboot

1. Extract the ZIP to `D:\Windows tools\AgentSubSystem` as the standard user. Start Windows PowerShell there. With WSL prerequisites absent, run `.\Setup.cmd`. Expect a prerequisite message, no managed guest and no new Startup shortcut.
2. Run `.\Setup.cmd -InstallPrerequisites` and cancel UAC once. The command should fail and leave neither `AgentsWSLSetupResume` under `HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce` nor `ResumeScript` under `HKCU:\Software\AgentsWSL`. Run it again, accept UAC and check that the latter value points to the extracted `Setup.ps1`. Restart Windows from Start, then sign back into the same standard account.
3. Allow the resumed installation to finish. Expect the provisioner to verify the guest and register the app. Both continuation values should disappear. Open **AgentSubSystem** in Start. Expect **Home** first, an empty list in **Folder access**, and an inbox that belongs to the current account. The guest account should answer `agent` to `wsl.exe -d agents -- id -un`.
4. Enable **WSL resources → Start AgentSubSystem when I sign in**. Run the following in Windows PowerShell. Expect `Verified`, zero folders and no legacy scheduled task. Both shortcuts should target the same executable. Only the Startup shortcut should pass `--startup`. Expect one WSL 2 registration named `agents` and all unrelated distributions intact.

```powershell
$stateDir = Join-Path $env:LOCALAPPDATA 'AgentsWSL'
$state = Get-Content -Raw -LiteralPath (Join-Path $stateDir 'mount-state.json') | ConvertFrom-Json
$state.Status
$state.Folders.Count
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
Get-ScheduledTask -TaskPath '\' -TaskName ("AgentsWSL-" + $sid) -ErrorAction SilentlyContinue
$shell = New-Object -ComObject WScript.Shell

foreach ( $folder in 'Programs', 'Startup' ) {
    $link = Join-Path ([Environment]::GetFolderPath($folder)) 'AgentSubSystem.lnk'
    $shell.CreateShortcut((Get-Item -LiteralPath $link).FullName) | Select-Object TargetPath, Arguments
}
wsl.exe --list --verbose
```

## Sign-in preferences

1. Sign out and back in. Expect one tray icon and no main window. Open AgentSubSystem from Start and check that the existing instance opens. Changing the sign-in option must leave **Start the agents distro in the background** unchanged.
2. Disable AgentSubSystem in **Settings → Apps → Startup**. Repair the installation and sign back in. Expect no automatic launch. Re-enable the entry in Windows, then turn off sign-in from **WSL resources**. Check that the Startup shortcut disappears and the Start menu shortcut still works. Repeat repair and relocation with sign-in off, then enable it again.
3. On separate upgrade snapshots, start with the previous version’s scheduled task enabled and disabled. Run setup in each case. Expect the task to be retired and the Startup shortcut to exist only in the enabled case. Confirm that unrelated tasks and shortcuts are untouched.

## Repeated install, relocation and uninstall

1. Add an empty test project on `D:` with read-only access. Wait for verification. Record the host settings file hash, the number of verified folder entries, and the `Id` property from the local `distro-owner.json`. Read only that property. Keep the ownership token private.
2. Quit the tray application, then run `.\Setup.cmd` again. Expect the same distro ID, one Start menu shortcut, one Startup shortcut, the same settings hash and the same verified folder count. The project should remain read-only when you reopen the app.
3. Quit the tray application and move the extracted program folder to another directory on the second disk, such as `D:\QA programs\Agents Ω`. Leave local app data and the guest in place. Run `.\Setup.cmd -Repair` from the new folder. Both shortcuts should now point to the moved executable. Launch from Start, quit, sign out, then sign in again. Expect one tray instance, the original project rule and the same distro ID.
4. Quit the tray application and run `.\Setup.cmd -Uninstall`. Expect both shortcuts to be gone, while the settings, inbox and distro registration still exist. Review the project and inbox markers you created to confirm their contents were preserved. Restore the VM snapshot when finished.

## Home, folder access and inbox

To check instruction discovery after a client update, open a guest shell in a shared source checkout and run `python3 -B tests/Test-InstalledAgentInstructions.py`. This requires Codex CLI, Grok CLI and bubblewrap. It also checks the Codex desktop SSH backend once installed. The checks use a temporary home and an empty workspace, with external networking disabled.

Use the disposable distro on a working snapshot. Close any running agent sessions before testing permission changes.

1. Open **Home** and check that each configured app appears once in its assigned section. A missing optional app should offer the relevant setup actions. Launch **Shell** and run `id -un`. Expect `agent`. Open each installed command-line app and verify its prompt or sign-in screen appears.

   The default workspace runs headless. [Set up SSH for Grok Build and Antigravity](Guide.md#connect-a-windows-editor), then launch both from **IDE over SSH**. Verify that each Windows editor opens a terminal where `id -un` returns `agent`. To test the Linux editions on a separate snapshot without SSH enrollment, clear **Run agents without Linux GUI apps** under **WSL resources** and restart `agents` before launching them.

   Cold-start with the default empty filename exclusions. Check that the shell opens after mount verification and the periodic scan timer is inactive. Add a test pattern under **Folder access → Filename exclusions** and repeat. Check that the shell waits for the first scan, that the fixture is masked, and that clearing the exclusions restores quick checks.
2. Open **About** and compare the version with the launcher file properties. Check the author profile, project repository and sponsorship links. On **Software**, select an installed tool and check its update route.
3. In **Folder access**, add an empty disposable folder and wait for **Verified access** to show **read-only**. Open its **Requested access** selector with F2 and cancel with Escape. Change it to **read-write** and then back to **read-only** while verification runs. Check that the selector stays usable, the latest requested and verified values end at **read-only**, and Home and tray launches resume. After verification, choosing **read-only** again should leave the running Shell session open.
4. Right-click the tray icon and choose **Open inbox**. Drop a uniquely named fixture file onto **Files and screenshots**. Compare the source and dated copy using **Open today in Explorer**. Hovering over the tray icon should leave the main window as it was. Change Windows app mode and repeat in light, dark and a contrast theme. Check keyboard focus, readable labels and the spoken folder name in Narrator. Tab to both status indicators and press F1 to read their descriptions. At the minimum supported window size, verify that starting resource monitoring leaves the layout in place.

## Collision on a separate snapshot

Use a separate disposable snapshot with working WSL 2 and a fresh user profile. Import an ordinary, unrelated Linux distribution under the exact name `agents`, using a verified local root filesystem archive. Place it in the path that a fresh AgentSubSystem setup would choose, so the test exercises the ownership check even when both the name and storage directory match.

```powershell
$unrelated = Join-Path $env:LOCALAPPDATA 'AgentsWSL\Distro'
$rootfs = Read-Host 'Absolute path to the verified local Linux rootfs tar'
wsl.exe --import agents $unrelated $rootfs --version 2
if ($LASTEXITCODE) { throw 'Fixture distribution import failed.' }
wsl.exe -d agents -u root -- sh -c 'echo unrelated-fixture > /root/agentswsl-qa-marker'
wsl.exe -d agents -u root -- sha256sum /root/agentswsl-qa-marker /etc/passwd
```

Record the checksums and distribution registration ID. Run `.\Setup.cmd` and expect it to stop before writing guest policy or registering the launcher. Run `.\Setup.cmd -AdoptExisting` and expect the ordinary guest to fail the legacy-owner checks. Re-read the same two checksums and registration ID and confirm that all three match. The local profile should have no new `distro-owner.json`, the guest should have no managed policy, and the Startup shortcut should be absent. Restore the snapshot.
