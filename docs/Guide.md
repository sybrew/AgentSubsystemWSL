# AgentSubSystem user guide

## Setup and repair

Run setup while signed in to the Windows account that will use the workspace. The setup EXE and MSI install per user. Their default installation folder is `%LOCALAPPDATA%\Programs\AgentsWSL`.

**From source**, run `.\Setup.cmd` in the checkout to build and install for the current Windows user, then provision the workspace. You need Python 3.11 or later on PATH, Visual Studio Build Tools with Desktop development with C++, and the Windows SDK. The launcher, shortcuts and SSH connections use the installed copy. You can keep the checkout inside a shared folder.

To update the Windows app from source while keeping a provisioned distro running, close the tray app and run `.\Setup.cmd -Repair` from the checkout. If **Stop agents on exit** is enabled, turn it off before exiting to keep sessions open. Use full setup when a change requires guest provisioning.

**Portable upgrades** run in place. Quit the tray app and extract the ZIP over the existing installation. Keep the installation separate from shared folders and the inbox. Run the following commands in PowerShell from the installation folder.

| Task | Action |
| --- | --- |
| Enable missing WSL components | Run `.\Setup.cmd -InstallPrerequisites` and approve the Windows prompt. Restart if requested. Setup resumes after you sign back in to the same account. If a restart is unnecessary, run `.\Setup.cmd` again. |
| Move the portable copy | Quit AgentSubSystem from the tray, move the entire folder, then run `.\Setup.cmd -Repair` from its new location. |
| Remove the app | For the setup EXE or MSI, use **Settings → Apps → Installed apps**. For a portable copy, run `.\Setup.cmd -Uninstall` to remove its Windows registration. Both keep your settings and WSL virtual disk. |
| Find an error | Look for the dialog’s reference in `%LOCALAPPDATA%\AgentsWSL\diagnostics.jsonl` or its rotated copy, `diagnostics.1.jsonl`. The adjacent `apply.log` records setup stages and error codes. Check older entries for private details before sharing them. |

**Upgrading a legacy installation.** Quit its tray launcher. On first setup you can import its configuration when offered, or specify the old file with `.\Setup.cmd -LegacyConfig "path\to\sandbox.psd1"`. If setup recognizes a legacy distro and asks you to claim it, run `.\Setup.cmd -AdoptExisting`, then `.\Setup.cmd`. Provisioning can restart that distro. Check the imported permissions. Setup retires the app’s old sign-in task and preserves its enabled or disabled state.

**Moving to another PC.** Set up a fresh guest on the new machine. Export reusable preferences from the old installation and copy the exported file privately. The export includes Linux mount names and permissions, default folder access, filename exclusions, inbox lookback, and WSL CPU, memory, swap and automatic reclaim limits. Windows folder paths, Git identity, SSH keys and provider sessions stay local.

```powershell
# On the original PC
.\Setup.ps1 -ExportSettings "$env:USERPROFILE\Documents\AgentsWSL-settings.json"

# On the new PC, substitute the exported Linux path and the new Windows folder.
.\Setup.ps1 -ImportSettings ".\AgentsWSL-settings.json" -FolderMap @{ '/work/project' = 'D:\Projects\Example' }
```

Omit `-FolderMap` to import preferences without granting folder access. If the imported grants changed, open **Folder access**, review them and choose **Verify changes**.

## Connect a Windows editor

All five editors require the **OpenSSH Client** optional feature in Windows. Install it if it’s missing, then install your editor and complete workspace setup.

Once **Folder access** shows verified permissions, open PowerShell in the installation folder and follow the steps for your editor.

| Windows client | Enrollment |
| --- | --- |
| Grok Build, VS Code or Codex desktop | Run `.\setup\Enable-AgentsSSH.ps1 -App vscode`, substituting `grok-build` or `codex` as appropriate. To enroll all three, run `.\Setup.cmd -EnableAppSSH`. |
| Antigravity | Run `.\Setup.cmd -EnableAntigravitySSH`. This release pairs Antigravity IDE 2.9.0 (package 1.107.0) on Windows with a matching SSH server. Updating the separate Linux desktop app on **Software** leaves that pair unchanged. |
| Claude desktop | Use Anthropic’s direct-download Windows app and Microsoft OpenSSH 9.4 or newer. Choose **Refresh** on Home, then **Set up SSH** on the Claude desktop button. On first connection Claude asks you to confirm the host and workspace. |

On Home, launch the editor under **IDE over SSH**. Use **Refresh** (the circular arrow beside the power menu) after installing or removing an app outside AgentSubSystem, or to retry a failed check. Refresh can start `agents` to check its installed apps. To select a starting directory for each client, choose **SSH workspaces**. The first launch may install the editor’s remote helper in Linux. Sign in to your provider when its app asks. **Claude Code** under **CLI** has its own **Install** action for the Linux command-line tool.

Each SSH client has its own Windows key and pins the guest host key. It reaches the registered distro through WSL, independently of the guest IP. The remote connection waits for verified folder access. The Windows application and its local extensions have your usual Windows permissions.

**Files missing in Grok Build after a restart?** Restarting the distro ends its editor server and terminal sessions. In the affected editor press **Ctrl+Shift+P** and choose **Developer: Reload Window** to start a fresh workspace session. Your enrolled key survives the restart.

## Control shared folders

Each folder keeps the WSL path assigned when you add it. For example, two Windows folders named `Project` can have the paths `/work/Project` and `/work/Project-2`. Their order and paths survive a reboot.

If a drive is offline when `agents` starts, you can work in the other verified folders. The missing folder's Linux path stays reserved and inaccessible. While the distro is running, AgentSubSystem retries unavailable shares, including the inbox. When a share returns, it checks the source, access and filename exclusions before making it available to existing sessions. A drive returning does not restart WSL.

For shares and inboxes outside the Windows system drive, AgentSubSystem remembers the volume that you selected. A replacement disk with the same drive letter and folder name gets no access. To switch disks, remove and re-add the folder or save the new inbox location. Volume IDs stay on this PC.

**Upgrading an existing guest?** Connect the original drives at their saved letters before running `Setup.cmd`. Older settings contain paths alone, so setup records the volume at each available path on the first upgrade. If a drive is absent, re-add its folders or choose **Save inbox folder** when it returns. Save your work first. Setup can restart `agents` to install the mount helper. It keeps existing folder order and access settings.

New projects start read-only. Adding a folder gives all agents in the distro access to its directory tree. Windows drives are not mounted automatically. To copy a path, right-click its cell and choose **Copy Windows path** or **Copy WSL path**. With the keyboard, focus the cell and press **Ctrl+C**.

You can edit access while verification runs. The latest edit takes priority over queued work. Additions scan the new folder for excluded names. Changing access usually updates the live mount. If a process holds a file open or WSL cannot verify a change, AgentSubSystem may restart `agents` and close its running sessions. If a check fails, choose **Retry folder check**. If the app restored a previous policy, review your edits and choose **Verify changes**.

Use **Filename exclusions** to block matching file and directory names in all shares and the inbox. Patterns such as `*.key` match regardless of case. Names can still appear in listings, and newly created or renamed files can be readable between scans. To share an exact set of files, put only those files in a separate folder. With an empty pattern list the access check verifies mount roots without scanning the directory trees.

The Linux `agent` account has network access and can read anything you grant. Read-only mounts prevent writes. For stronger separation from your Windows account or its network, consider a separate account with its own file permissions or a dedicated VM.

## Use Explorer and the tray

In **Home → Folder menu**, check the installed apps you want. Explorer's classic folder menu also appears under **Show more options** on Windows 11. When the modern menu is active, you can optionally enable its first-level commands. An unsigned development package needs administrator consent for this integration.

The tray provides the same launchers and **Open inbox**. On Home, **Show missing apps** controls whether to display optional apps awaiting installation. The VM icon in the status row shows whether the guest is online, starting or offline. The eye summarizes the last folder check. Hover over either icon, or focus it and press **F1**, for details.

On **Home**, open the power menu in the upper right to start, shut down or restart `agents`. Shutting it down or restarting closes its running sessions. Other distros keep running. After shutdown, leaving Home or the tray open will not wake the guest again during this launcher session. Choosing Start, launching an app or refreshing the app list can wake it.

## Manage restrictions

AgentSubSystem omits `WSLENV` when it starts a WSL process. Windows variables listed there stay out of those Linux sessions. Ordinary WSL launches and other distributions keep their own settings. Existing shells keep the environment they started with.

Open **Home → Restrictions** to block direct Git commands such as commit, merge, rebase and push for the Linux agent. The switch is off on new installs. Upgrades keep your choice, and changing it leaves running sessions open.

The full list appears below **Restrict Git commands**. You can close the dialog while a change is running. Once confirmed, the change applies to the next command in existing sessions. No WSL restart is required.

On older installs, the first change may need to restore files from the original Ubuntu package. AgentSubSystem uses a verified local copy when available and downloads the matching package only if needed.

Use **Folder access** for read-only shares and filename exclusions. A command restriction alone cannot prevent an agent from editing files in a writable share.

## Monitor WSL resources

The charts show one minute of history while the page is open. CPU usage, RAM use and memory pressure describe the WSL 2 virtual machine. Memory pressure measures time spent waiting for memory. Throughput shows the guest network and the `agents` root disk. Reads and writes through Windows folder mounts follow a different I/O path.

**Virtual CPUs** and **Memory limit** show the WSL defaults for this PC. WSL takes memory on demand up to the selected limit. For Playwright tests with a connected IDE, 6 GiB or more is recommended. Applying new limits shuts down every WSL distro for your Windows account. [Microsoft’s WSL configuration reference](https://learn.microsoft.com/en-us/windows/wsl/wsl-config)

Under **WSL resources**, enable **Start AgentSubSystem when I sign in** to launch quietly in the Windows tray. Keep the installation folder available at sign-in. If Windows has disabled the entry, re-enable it in **Settings → Apps → Startup**. Repairing or moving the app preserves your choice.

Closing the window hides it in the tray. By default, choosing **Exit** leaves your Linux sessions running. Enable **Stop agents on exit** under **WSL resources** to end terminals, SSH connections and jobs in `agents` when you quit from the tray. Other WSL distributions keep running.

The separate **Start the agents distro in the background** option prepares the guest when Home or the tray menu opens. By default, launching an app starts the guest on demand.

**Run agents without Linux GUI apps** is on by default. Linux GUI support can keep Windows and its display awake on some systems. Headless mode avoids that source of power requests for `agents`. Windows editors over SSH, terminals, the Inbox and the Windows clipboard still work. Changes take effect the next time `agents` stops and starts and leave other distros alone.

## Update installed software

On **Software**, select a package to see its source, installed version and update instructions. **Check for updates** compares supported Linux tools with publisher releases. Select the updates you want and choose **Install selected updates**. Open a new tool session afterward.

Setup uses pinned downloads. For direct updates AgentSubSystem checks published package digests where available. If a publisher supplies a download without a digest, **Trust and install** shows the file details for your approval. The suggested 72-hour waiting period is optional. **Install anyway** lets you proceed earlier. Other setup dependencies follow the pins in the AgentSubSystem release. Windows clients use their own update channels.

To see exactly what a fresh install downloads, open the [software lock file](../config/AgentsWSL.Software.lock.psd1). It records the Ubuntu snapshot date, package versions, vendor URLs and expected digests. If the bytes at a pinned URL change, setup stops.

On repair or upgrade, setup checks installed Ubuntu packages and reuses cached downloads that match their checksums. It skips the Ubuntu snapshot refresh when all dependencies resolve locally. Missing packages or damaged downloads may still require an internet connection.
