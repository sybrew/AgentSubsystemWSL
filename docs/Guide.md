# AgentSubSystem user guide

## Setup and repair

Run setup while signed in to the Windows account that will use the workspace. The setup EXE and MSI install per user. Their default installation folder is `%LOCALAPPDATA%\Programs\AgentsWSL`.

Setup opens AgentSubSystem on the signed-in user's desktop after installation. An unattended install can finish without a desktop. If the app didn't open, start **AgentSubSystem** from Start. On a new PC, choose **Set up workspace** to provision Linux.

During an update, setup closes the tray app. WSL and active SSH connections keep running, even with **Stop agents on exit** enabled. If setup is waiting for an operation or an open dialog, finish it and choose **Retry**.

**Updating an existing workspace?** After installing the Windows update, run `.\Setup.cmd -Repair` in the installation folder to add Node.js, Bun and Lighthouse without restarting WSL. The first download needs internet access.

**From source**, run `.\Setup.cmd` in the checkout to build and install for the current Windows user, then provision the workspace. You need Python 3.11 or later on PATH, Visual Studio Build Tools with Desktop development with C++, and the Windows SDK. The launcher, shortcuts and SSH connections use the installed copy. You can keep the checkout inside a shared folder.

To update the Windows app from source while keeping a provisioned distro running, run `.\Setup.cmd -Repair` from the checkout. Use full setup when a change requires guest provisioning.

**Portable upgrades** run in place. Quit the tray app and extract the ZIP over the existing installation. Keep the installation separate from shared folders and the inbox. Run the following commands in PowerShell from the installation folder.

| Task | Action |
| --- | --- |
| Enable missing WSL components | Run `.\Setup.cmd -InstallPrerequisites` and approve the Windows prompt. Restart if requested. Setup resumes after you sign back in to the same account. If a restart is unnecessary, run `.\Setup.cmd` again. |
| Move the portable copy | Quit AgentSubSystem from the tray, move the entire folder, then run `.\Setup.cmd -Repair` from its new location. |
| Remove the app | For the setup EXE or MSI, use **Settings → Apps → Installed apps**. For a portable copy, run `.\Setup.cmd -Uninstall` to remove its Windows registration. Both keep your settings and WSL virtual disk. |
| Find an error | Look for the dialog’s reference in `%LOCALAPPDATA%\AgentsWSL\diagnostics.jsonl` or its rotated copy, `diagnostics.1.jsonl`. If the tray disappears, reopen the app and look for **Previous session interrupted**. It means the app missed its normal exit, which can also happen during a forced shutdown. The adjacent `apply.log` records setup stages and error codes. Check older entries for private details before sharing them. |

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

The Windows editors require the **OpenSSH Client** optional feature. Install it if it’s missing, then install your editor and complete workspace setup.

Once **Folder access** shows verified permissions, open PowerShell in the installation folder and follow the steps for your editor.

| Windows client | Enrollment |
| --- | --- |
| Grok Build, VS Code or Codex desktop | Run `.\setup\Enable-AgentsSSH.ps1 -App vscode`, substituting `grok-build` or `codex` as appropriate. To enroll all three, run `.\Setup.cmd -EnableAppSSH`. |
| Antigravity | Install the stable Windows IDE and run `.\Setup.cmd -EnableAntigravitySSH`. On the first launch of each build, AgentSubSystem prepares the matching Linux server over SSH. **Software** updates the separate Linux desktop app. |
| Claude desktop | Use Anthropic’s direct-download Windows app and Microsoft OpenSSH 9.4 or newer. Choose **Refresh** on Home, then **Set up SSH** on the Claude desktop button. On first connection Claude asks you to confirm the host and workspace. |
| T3 Code | Install [T3 Code for Windows](https://t3.codes/download), then choose **Refresh → Set up SSH** on Home. Open T3 Code and follow the [connection steps](#use-t3-code). |

On Home, launch the editor under **IDE over SSH**. Use **Refresh** (the circular arrow beside the power menu) after installing or removing an app outside AgentSubSystem, or to retry a failed check. Refresh can start `agents` to check its installed apps. To select a starting directory for each client, choose **Workspaces → Editor defaults**. The first launch may install the editor’s remote helper in Linux. Sign in to your provider when its app asks. **Claude Code** under **CLI** has its own **Install** action for the Linux command-line tool.

Each SSH client has its own Windows key and pins the guest host key. It reaches the registered distro through WSL, independently of the guest IP. The remote connection waits for verified folder access. The Windows application and its local extensions have your usual Windows permissions.

**After a Windows Antigravity update**, launch it from Home. The Linux account `agent` reuses a matching server or downloads it from Google over HTTPS. AgentSubSystem checks the server’s version and build ID against the Windows IDE. It records a SHA-256 digest locally and relies on HTTPS to authenticate the download source.

**Open in Editor from Codex.** With both SSH clients set up, AgentSubSystem adds **VS Code (AgentSubSystem)** to Codex for Windows. In a project’s **Open** menu, select it once. Codex saves your selection for that project and as the default for projects without a saved choice. You can choose a different editor in any project. If the option is missing after installation, reopen Codex when convenient.

File links normally open over SSH. To use your regular Windows VS Code window, turn on **Home → Workspaces → Editor defaults → Open Codex file links in Windows VS Code**. Shared files open at their original Windows paths with your Windows account’s permissions. Linux-only files open through `\\wsl.localhost\agents`. No copy is made. Some Windows extensions may not support these paths. Workspaces and files that cannot be mapped safely still use SSH.

If a file link still fails, check which editor Codex saved. The built-in **VS Code** command bypasses AgentSubSystem. In a changed file, right-click a line and choose **Open with → VS Code (AgentSubSystem)** to update the choice.

**Preview links open on a different port?** An SSH client such as Codex can open a Windows loopback port and forward requests to the preview in Linux. [Servers](#preview-addresses) accepts the assigned numeric URL and the browser's forwarded `localhost` URL. The tunnel can stay open after the preview stops.

1. Check that the server is still listening on the original port in `agents`. Restart the preview if it stopped.
2. Compare the same page through [WSL’s direct localhost connection](https://learn.microsoft.com/en-us/windows/wsl/networking#accessing-linux-networking-apps-from-windows-localhost) and through the forwarded address. A 404 only on the forwarded address can mean the server rejected the host. A 3xx response with a `Location` header identifies a server redirect.
3. If the client reconnects, reopen the original preview link to get the current forwarded port. For servers you run yourself, configure the application to accept the verified loopback address and generate links for that origin. Keep host checks enabled.

**Files missing in Grok Build after a restart?** Restarting the distro ends its editor server and terminal sessions. In the affected editor press **Ctrl+Shift+P** and choose **Developer: Reload Window** to start a fresh workspace session. Your enrolled key survives the restart.

### Use T3 Code

1. Launch **T3 Code** from Home. AgentSubSystem opens a dedicated Windows profile with **Local environment** off. Leave it off to use this launcher.
2. In T3 Code, open **Settings → Environments → Add environment → SSH** and enter `agentswsl-t3` once. T3 downloads and runs its server inside `agents` and manages the tunnel.
3. Choose that environment and open the **Linux folder** shown by AgentSubSystem. Use **Copy path and close** to paste the selected path into T3. After changing workspaces, select the new folder in T3. The [desktop SSH flow](https://t3.codes/docs/remote-access#desktop-managed-ssh) requires this manual step, so T3 has no Explorer folder command.

AgentSubSystem requests [telemetry opt-out](https://t3.codes/docs/telemetry) for the managed desktop and new T3 SSH sessions. It creates no links to other environments. Linking is a separate choice in **Settings → Environments → Linked environments**. Review existing links before reuse. They can let agents on one host [read or manage threads on another](https://t3.codes/docs/remote-access#link-another-environment). The separate profile does not restrict Windows file access or change your provider’s data retention.

### Use OpenCode

On **Home**, turn on **Show missing apps**, then choose **Install** beside **OpenCode** under **CLI**. Review the Linux package and confirm. Start OpenCode in your selected workspace or enable its Explorer command under **Folder menu**. Choose your provider, sign in and select a model in [OpenCode](https://opencode.ai/docs/cli/).

**Software** updates managed OpenCode 2.x installations. An existing Linux installation can launch from Home, but stays with its original updater. Setup leaves existing installs and databases alone. Review your provider’s retention policy before sharing code.

## Limit Windows client access

**Folder access** controls Windows mounts in Linux. A desktop app can supply additional tools. For example, Codex desktop can read a Windows chat from an SSH session by ID. Each editor controls its own chat history.

In **Home → Restrictions → Windows clients over SSH**, clear any connections you do not need. Connections are allowed by default. Each editor still needs its own SSH setup. Changes apply immediately to new launches and connections through AgentSubSystem, including Explorer commands and SSH proxy reconnects. Close existing windows and sessions separately. The managed Codex → VS Code file handler needs both connections enabled for remote requests, even if you normally open shared files locally.

Each checkbox controls an SSH profile. A program running under your Windows account could use another enabled profile. The checkboxes cannot revoke a running connection, disable a provider account or limit the files a Windows extension can open.

Under **Desktop tools**, the Grok Build and VS Code restrictions start **off**. Each applies independently to new windows opened through AgentSubSystem. Your regular Windows editor profiles stay unchanged.

| Client | What changes for AgentSubSystem | What to check |
|---|---|---|
| Codex desktop | Setup installs a [managed tool hook](https://developers.openai.com/codex/hooks/) in `agents`. Reads of other chats are off by default. | Enable **Allow Codex to read other chats** if you use chat links. The rule covers both Windows and guest chats. |
| Grok Build | **Block Grok Build automation** disables the bundled computer-use and browser automation extensions in new classic editor windows. | [Past chat references](https://docs.grok.com/build/agents-window/learn/working-with-agents) remain available. This option does not isolate chats. |
| Antigravity IDE | The managed launcher uses separate settings and extension directories. | Review [permissions](https://antigravity.google/docs/permissions/?app=antigravity-ide). Consider turning off **Conversation History**, **Agent Non-Workspace File Access** and **Enable Browser Tools**. These preferences can affect other sessions. |
| VS Code | **Limit VS Code history and tools** disables Copilot’s [local session index and sync](https://code.visualstudio.com/docs/agents/run/sessions/session-history) and the editor’s automatic discovery of external MCP servers. | Prior history remains. In the remote Copilot session, use [Chat: Open Customizations → Tools](https://code.visualstudio.com/docs/agents/run/tools) to review extension tools. Other agents can load their own MCP servers. |
| Claude desktop | You can block its managed SSH connection separately from Claude Code. | No desktop history isolation is assumed. |
| T3 Code | You can block its SSH connection. The managed profile starts in remote-only mode. | Review linked environments and provider permissions in T3. |

If your managed VS Code profile already has a conflicting setting, AgentSubSystem stops and identifies it. Turning the option off removes only unchanged settings marked as added by AgentSubSystem on the next launch or repair. Settings you supplied yourself stay in place.

### Codex chat access

**Allow Codex to read other chats** applies to every workspace in `agents`.

- **Off by default.** AgentSubSystem blocks the desktop `read_thread` tool, even if you paste a chat link. There is no one-time approval. To share just an excerpt, paste the text into the current chat.
- **On.** Codex can read Windows and Linux chats by ID. This includes IDs it finds in files. AgentSubSystem does not prompt before each read.

The hook sets `includeOutputs` to `false` to exclude separate command and tool results. The messages themselves can still contain private information, including pasted results. Once the managed policy is installed, changing the setting takes effect on the next tool call. Opening Restrictions reads the last confirmed choice without starting WSL.

The switch only changes reads. The hook still blocks desktop chat listing, changes, sharing, handoffs, side chats, project listing, screen context and page references. Hook errors, new tool names, cloud execution or client paths that skip hooks can leave gaps.

**Upgrading an existing workspace.** Run `.\Setup.cmd -Repair` from the updated installation, reconnect Codex and start a new chat. The policy turns on hook processing for Codex in `agents` even if you previously turned it off. Other trusted hooks can also run. Setup preserves an existing administrator file at `/etc/codex/requirements.toml`. If setup reports a conflict, the new rule is not installed.

**For sensitive work**, close desktop sessions, turn off their connections and choose an app under **Home → CLI**. That avoids the Windows editor and its [local extensions](https://code.visualstudio.com/docs/configure/extensions/extension-runtime-security). The Linux agent still has its shared folders, network access and any tools or accounts you configure there. Agent instructions are guidance only.

## Group projects in a workspace

1. Open **Home → Workspaces**. Name your first workspace or choose **+ New**.
2. Choose **+ Add folders**. Select shared Windows folders or subfolders, such as a website and two libraries. Hold **Ctrl** to select several at once. Choose **Save**.
3. Use the **Workspace** list on Home to switch groups. The selection applies to new Home and tray launches. **App defaults** restores each editor’s starting folder and the usual CLI directory. File Explorer always opens the folder you clicked.

Grok Build, VS Code and Antigravity normally open a multi-root workspace over SSH. Codex desktop, Claude desktop and CLIs use a Linux directory with a symbolic link to each project. Grok Build also opens this directory when it needs a workspace sandbox file. Duplicate folder names get suffixes such as `-2`. The original files stay in place.

**Folder access still controls permissions.** A workspace groups projects without granting or revoking access. Each folder in the selected workspace must be verified before you can open it. If a folder is unavailable, reconnect its drive or choose another workspace.

**Editing an open workspace?** Choose **Save**. While `agents` is running, AgentSubSystem updates the folder links and the `.code-workspace` file under `~/Workspaces` in the background. The status row reports the result. If `agents` is stopped, the next launch applies the changes.

To retry, select the group in **Workspaces** and save again. If an app still shows an old list after the update, reopen the workspace from Home. Codex desktop sees one project containing links to the folders.

Renaming a group keeps its Linux paths and editor settings. Removing a folder from a group leaves the project itself alone. Deleting a group leaves its generated files on disk for existing sessions. A new group with the same name gets its own files. Workspace selections and folder paths stay on this PC.

### Choose agent permissions

Under **Home → Restrictions → Agent permissions**, choose where apps get their settings. Changes save immediately for all workspaces.

**Folder access applies across workspaces.** A workspace selects what opens. Every verified read-write share can be used from the default workspace or any named workspace, even if the share is outside the project list. Read-only, offline and pending folders receive no write permission. Apps can impose stricter limits.

The tray updates managed settings in the running Linux workspace after verification. A workspace with an unavailable project updates when that project returns. If a chat keeps its previous permissions, reselect the managed profile if available or open a new chat. Relaunch command-line tools to receive updated paths.

| Settings source | What happens |
| --- | --- |
| **Inherit Windows settings** (default) | Each launch reads compatible preferences for that app from your Windows user profile. |
| **Use Linux app settings** | Each app controls network access and approvals in Linux. |

**Allow network access** works with either source. Leave it unchecked to follow the selected settings. Check it to request DNS, downloads, uploads and local previews in Codex, Grok CLI and Grok Build. This preserves the Codex reviewer and read-only presets. Apps can still ask for approval.

For private scratch space in Linux, run `mktemp -d /tmp/agent.XXXXXXXX`.

#### Which settings transfer?

| App | How it works |
| --- | --- |
| Codex desktop and CLI | Reads workspace and read-only presets, simple workspace network settings and the on-request reviewer from Windows `.codex/config.toml`. Honors explicit read-only defaults in Linux. |
| Grok Build | Reads the network default in Windows `.cursor/sandbox.json`. |
| Grok CLI | Reads the selected workspace profile’s network setting from Windows `.grok/config.toml` and `.grok/sandbox.toml`. Direct launches use Grok’s [workspace or strict profile](https://docs.grok.com/build/features/sandbox). Strict also limits reads outside the project. |
| Claude | Supplies additional directories through Claude Code settings. The desktop client decides which project settings it uses. |
| Antigravity | Supplies additional directories to the CLI. The IDE manages its own approvals. |
| VS Code | Supplies writable paths to the remote agent terminal sandbox when AgentSubSystem can manage the remote settings file. Existing user settings and other extensions keep their own rules. |
| Shell | Uses the Linux account and shared folder permissions directly. |
| OpenCode and T3 Code | The Linux folder permissions still apply. OpenCode and the provider selected in T3 control their own approvals. |

AgentSubSystem writes editor profiles only in managed Linux workspaces and the default SSH folder. VS Code uses remote machine settings. Opening an individual project directly leaves that project’s settings intact. CLI launches from Home and Explorer pass permissions without creating files in the project.

Unsupported policies, including domain-specific network rules, stay with the app. AgentSubSystem never imports Windows write paths, credentials, chat history, full-access modes or command allowlists.

**Codex still asking for approval?** In the trusted SSH workspace, choose **agentsubsystem** or **Custom (config.toml)** under the chat input if available. **Approve for me** changes who reviews a request. Network access depends on the active profile. For Desktop discovery, AgentSubSystem can register the profile name in Linux `~/.codex/config.toml` when the default is already `:workspace`. Registration leaves the default unchanged and adds no folder or network grants.

## Control shared folders

Each folder keeps the WSL path assigned when you add it. For example, two Windows folders named `Project` can have the paths `/work/Project` and `/work/Project-2`. Their order and paths survive a reboot.

Watch **Verified access** for each folder’s progress. Linux reports entries as it scans. Windows reports the total covered by its index when it finishes. Hover for the count and elapsed time. AgentSubSystem can stage up to two new folders at a time and shares them together when the batch is ready.

When Home says **Verifying folders. New folders appear when ready.**, open apps as usual. You can work in verified folders while new ones are checked. Changes to existing permissions still pause launches.

When WSL starts, each share stays private until its access and exclusions have been checked. A named workspace can open as soon as its own shares are ready. **Folder access → Verified access** shows which shares are queued, how many entries have been scanned, and the access level once verified.

The scanner uses up to 16 readers, leaving two logical CPUs free when possible. Background startup uses two fewer readers, with a minimum of one. Readers share newly discovered subfolders so a large branch can use the whole pool. Periodic checks use at most four readers.

If a drive is offline when `agents` starts, you can work in the other verified folders. The missing folder's Linux path stays reserved and inaccessible. While the distro is running, AgentSubSystem retries unavailable shares, including the inbox. When a share returns, it checks the source, access and filename exclusions before making it available to existing sessions. A drive returning does not restart WSL.

For shares and inboxes outside the Windows system drive, AgentSubSystem remembers the volume that you selected. A replacement disk with the same drive letter and folder name gets no access. To switch disks, remove and re-add the folder or save the new inbox location. Volume IDs stay on this PC.

**Upgrading an existing guest?** Connect the original drives at their saved letters before running `Setup.cmd`. Older settings contain paths alone, so setup records the volume at each available path on the first upgrade. If a drive is absent, re-add its folders or choose **Save inbox folder** when it returns. Save your work first. Setup can restart `agents` to install the mount helper. It keeps existing folder order and access settings.

New projects start read-only. Adding a folder gives all agents in the distro access to its directory tree. Windows drives are not mounted automatically. To copy a path, right-click its cell and choose **Copy Windows path** or **Copy WSL path**. With the keyboard, focus the cell and press **Ctrl+C**.

You can edit access while verification runs. The latest edit takes priority over queued work. Additions scan the new folder for excluded names. Changing access usually updates the live mount. If a process holds a file open or WSL cannot verify a change, AgentSubSystem may restart `agents` and close its running sessions. If a check fails, choose **Retry folder check**. If the app restored a previous policy, review your edits and choose **Verify changes**.

Use **Filename exclusions** to block matching file and directory names in all shares and the inbox. Patterns such as `*.key` match regardless of case. With an empty pattern list, AgentSubSystem checks mount roots without scanning directory trees or starting a file watcher.

With exclusions enabled, Linux covers matching names before publishing a share. For supported patterns and folders, Windows finds the names directly. On NTFS, AgentSubSystem saves directory IDs, directory names, matching paths, link paths and a change journal checkpoint under `%LOCALAPPDATA%\AgentsWSL\ExclusionIndex`. This index stays on the PC. Keep the settings directory private.

After a reboot or a tray reconnect, Windows checks each drive, folder, pattern set and journal history. A valid index lets Windows reread only changed directories and new subtrees. The first check of a new share needs a full scan. A change to the patterns, a damaged index or a gap in the journal also requires a fresh scan of the affected shares.

Linux checks mount permissions and reapplies exclusions on every start. It groups matches by directory and uses up to four workers to apply and verify the masks. No Windows administrator access is required.

Keep AgentSubSystem in the tray to monitor new names, renames and moved folders from Windows and Linux. Routine checks verify mounts without walking every tree. A full audit runs in the background every six hours while the workspace stays up. Reconnecting the tray does not reset that deadline.

Windows recognizes standard cloud placeholders. Your sync provider may need to fetch directory listings. For junctions and symbolic links, Linux checks the links without following them, even on a cache hit.

If a link cannot be verified, a folder contains an unsupported entry, or Windows discovery is unavailable, Linux scans that share itself. This can be slow on large shares, particularly if you exit the tray while leaving `agents` running. Verified shares remain usable during rechecks.

**Exclusions take time to apply.** Names can appear in listings, and a new or renamed file can be readable until it is covered. For sensitive data, share a separate folder containing only the files you intend to expose.

The Linux `agent` account has network access and can read anything you grant. Read-only mounts prevent writes. For stronger separation from your Windows account or its network, consider a separate account with its own file permissions or a dedicated VM.

## Use Explorer and the tray

In **Home → Folder menu**, check the installed apps you want. Right-click a folder or its background and choose a command such as **Open with AgentSubSystem - VS Code**. Explorer's classic folder menu also appears under **Show more options** on Windows 11. When the modern menu is active, you can optionally enable its first-level commands. An unsigned development package needs administrator consent for this integration.

The tray provides the same launchers and **Open inbox**. On Home, **Show missing apps** controls whether to display optional apps awaiting installation. The VM icon in the status row shows whether the guest is online, starting or offline. The eye summarizes the last folder check. Hover over either icon, or focus it and press **F1**, for details.

On **Home**, open the power menu in the upper right to start, shut down or restart `agents`. Shutting it down or restarting closes its running sessions. Other distros keep running. After shutdown, leaving Home or the tray open will not wake the guest again during this launcher session. Choosing Start, launching an app or refreshing the app list can wake it.

## Manage restrictions

AgentSubSystem omits `WSLENV` when it starts a WSL process. Windows variables listed there stay out of those Linux sessions. Ordinary WSL launches and other distributions keep their own settings. Existing shells keep the environment they started with.

Open **Home → Restrictions** to block direct Git commands such as commit, merge, rebase and push for the Linux agent. Read-only checks such as `git status` and `git rev-parse HEAD` remain allowed. The switch is off on new installs. Upgrades keep your choice and update the helper automatically the next time AgentSubSystem connects to the workspace.

The full list appears below **Restrict Git commands**. You can close the dialog while a change is running. Once confirmed, the change applies to the next command in existing sessions. No WSL restart is required.

On older installs, the first change may need to restore files from the original Ubuntu package. AgentSubSystem uses a verified local copy when available and downloads the matching package only if needed.

The switch helps prevent accidental changes through the standard Git commands. The wrapper runs with the agent's own permissions so it works in sandboxed terminals. Calling the underlying executable directly, using a different client or writing files directly can bypass the restriction. Choose **Read-only** under **Folder access** to prevent writes through a share. To control who can publish to a remote repository, set permissions on its host.

## Development servers

Use **Servers** to run local test sites in WSL. You or your agent can create an **environment** on demand. It groups one to eight **sites** that start and stop together. For example, compare two versions of a project side by side. Each site has its own folder. You choose which services run for the group.

**Enable servers** is on by default for all workspaces. Turn it off to stop every managed environment and keep all site files and databases, including temporary ones. AgentSubSystem and `agents-services` then block new environments, starts and database inspections. Turn it back on and choose **Start** for each environment you want to resume.

This switch controls only AgentSubSystem's servers. Other programs can still run their own servers in WSL.

Choose **Servers → Tools** and select what you need. No downloads start until you confirm. AgentSubSystem reuses verified downloads, leaves system packages in place and starts no servers during installation.

| Task | Tools to select |
|---|---|
| Preview a static site | nginx |
| Run a PHP script | PHP, which includes the CLI and PHP-FPM |
| Preview a PHP site | PHP and nginx |
| Test a database on its own | MySQL |
| Run WordPress | MySQL, PHP and nginx |
| Test object caching | Redis, alone or with your site |
| Inspect databases in a browser | phpMyAdmin, which also selects MySQL, PHP and nginx |

### Change installed tools

Open **Servers → Tools**. Select a tool to install it or clear its checkbox to remove it. If an update is required, choose **Update** to refresh your installed tools.

phpMyAdmin needs MySQL, PHP and nginx. If you clear any of those tools, AgentSubSystem also clears phpMyAdmin and asks you to confirm the removals. Removing just phpMyAdmin closes its inspector and leaves the sites running.

If a tool is marked **In use**, AgentSubSystem asks you to confirm before stopping the environments that need it. Other environments keep running.

Both temporary and persistent environments keep their site files and databases. To restart an affected environment, reinstall its missing tools under **Tools**, then choose **Start**.

### Ask an agent

Select **?** at the top of **Servers** for setup tips and a sample prompt. Select the text you want, press **Ctrl+C** and paste it into your WSL chat.

> Create two local WordPress sites with AgentSubSystem. Install my current project on one and the previous release on the other. Leave both running and send me the preview URLs.

While **Servers** is visible, the list checks for changes once a second. You can see existing sites while an agent starts another environment. **Pending** means a change is underway. The preview link appears when the site is ready. Switching tabs or minimizing the window pauses monitoring and keeps the last list in view when you return.

**Tables** and **Size** show the last reported database totals. Choose **Refresh** for current figures. Automatic checks leave MySQL idle so they don’t extend an environment’s lifetime.

Edit the guidance for new chats under **Home → Instructions → Development servers**.

### Create an environment yourself

Choose **+ Create environment**. The name starts at **Environment 1** and skips numbers already in use. You can type a more descriptive name. Creating an environment leaves your Home workspace and folder permissions unchanged.

- **Number of sites** sets how many empty site folders to create. Use **Copy path** to tell your agent where to install the project. AgentSubSystem doesn't copy project files or install WordPress.
- **Services** lists the installed servers. Choose at least one. MySQL creates a separate database and login per site. PHP-FPM provides a private PHP socket for each site.
- **nginx web server** enables browser previews. Once the site files are in place, click the link under **Preview** or select the row and press **Enter**. **Copy URL** copies the address.
- **Redis object cache** starts a temporary cache per site. Connect your application to the assigned Redis socket. Each cache has a 64 MiB limit and evicts less recently used keys when full. Leave it off unless you need to test caching.

### Choose storage

Choose **Stop** to keep all site files and databases for later, even in a temporary environment. Choose **Start** to resume all its sites together. Redis caches are temporary.

If the agent runs `agents-services finish` or the environment is idle for 30 minutes, **Storage** determines what happens to every site in the environment.

| Storage | After finish or timeout | When to use it |
|---|---|---|
| **Temporary** (default) | Deletes files and databases | Everyday tests |
| **Temporary (fast tests)** | Deletes files and databases | Repeatable tests with disposable data |
| **Persistent** | Keeps files and databases | Work you want to resume |

Fast tests are available when you select MySQL. They let MySQL flush its transaction log roughly once a second. **A crash can lose recent transactions.** Other environments flush at each commit. Choose fast tests at creation only. You can switch between ordinary temporary and persistent storage later.

An unexpected shutdown leaves the files in place. Stop a failed environment before trying to start it again.

### Server memory

Run `agents-services memory` in WSL before large or parallel tests. Compare available WSL memory (`AvailableMiB`) with the usable server budget (`HeadroomMiB`). `EstimatedSites` and `EstimatedSitesWithRedis` estimate how many PHP and MySQL sites fit in one new environment. Actual use depends on the workload. If either is low, run fewer sites at once or stop unused environments. Leave room for your editor and browser.

New and restarted environments share one memory budget. Above 50% of WSL RAM, Linux slows managed servers to reclaim memory. At the 60% limit, Linux may terminate a server process. The limit applies to managed servers and database inspectors. It leaves Windows and WSL settings unchanged and does not limit other processes such as an agent's browser or standalone `agents-php` commands. Environments running before the upgrade join the budget when you stop and start them.

If AgentSubSystem cannot apply the limit, it refuses new starts. You can still list environments, export a running database or stop an environment.

### From a Linux terminal

Run `agents-services tools` to list installed tools and check `ServersEnabled`. If it is false, turn on **Servers → Enable servers** before creating or starting an environment.

If you selected PHP, use `agents-php` to run a script with the bundled PHP CLI, including mysqli, PDO MySQL, DOM and XML. It leaves the system `php` command unchanged.

```sh
agents-php -m
agents-services memory
agents-services create --workspace "Example site" --tools mysql,php,nginx --workers 2 --keep
agents-services list
```

Save the returned `Session` ID. It identifies the environment even if two names match. The `--workspace` option names the environment and `--workers` sets the number of sites. Both example sites share a MySQL server but have separate databases and logins. Use the paths in `Rows`.

Use `--tools` with a comma-separated selection of `mysql`, `php`, `nginx` and `redis`. For example, `--tools nginx` starts only a static web server. Omitting `--tools` selects MySQL and PHP for compatibility. `--http` adds nginx and `--redis` adds Redis.

| Field | How to use it |
|---|---|
| `Site` | Put the site's public files here. Keep configuration and dumps outside the web root. |
| `Config` | Read this private JSON file for the selected services. MySQL adds `database`, `user`, `password`, `host` and `socket`. The `php_fpm` and `redis` sockets are empty when disabled. PHP-FPM exposes its path as `AGENTS_CONNECTION`. Keep credentials out of prompts and project files. |
| `Url` | With nginx, open this loopback address in Windows or click the link under **Preview**. A site may get a new port when you restart its environment. |

Replace `SESSION` with that ID. Starting again checks the environment and database credentials before reusing data.

```sh
agents-services touch SESSION
agents-services stop SESSION
agents-services start SESSION
agents-services finish SESSION
```

Use `--keep` at creation or `agents-services keep SESSION` to retain the databases and sites on `finish` or timeout. Run `agents-services touch SESSION` before the 30-minute timeout during long pauses or file-only builds.

For disposable regression tests, use `--fast-tests` instead of `--keep`. Fast environments reject both `--keep` and subsequent `keep` requests. The profile survives a stop and start. Each row reports `FastTests` and the verified MySQL setting `InnodbFlushLogAtTrxCommit` (`2` for fast tests, `1` for standard MySQL, `null` without MySQL).

### Preview addresses

Share the assigned `http://127.0.0.1:PORT/` link. Codex may open it as `http://localhost:FORWARDED_PORT/` in its browser. Both work. Stay on the same address during sign-in because browsers keep separate cookies for the two hosts.

The preview still listens on IPv4 loopback only. It accepts the assigned numeric address or `localhost` with an explicit port from 1024 through 65535. PHP receives the validated browser origin in `$_SERVER['AGENTS_PREVIEW_ORIGIN']`. The database inspector accepts only its assigned numeric address.

For WordPress installed at the site root, the preview adjusts the local HTTP `home` and `siteurl` options for each request. Login redirects and admin assets follow the browser address. This leaves the database, site files, CLI and external URLs unchanged. For custom links, use WordPress URL helpers. Hardcoded links in page content keep their original address.

After updating **Servers → Tools**, use **Stop** and **Start** on an older environment to load the new preview settings. This keeps its files and databases. Reopen the current preview link.

### Inspect, export or delete data

- With phpMyAdmin installed, select a running MySQL site and choose **Inspect**. Use the displayed login to open phpMyAdmin in your Windows browser. The read-only account is specific to that database and expires after ten minutes.
- Choose **Export** to save one running site's database as a new SQL file in Windows. Save any site files you need separately.
- In the **Environment** row, open **Delete**. Choose **Delete selected environment** to remove one stopped environment, including persistent data. Choose **Delete inactive environments** to review all stopped temporary environments. Both actions ask for confirmation.

All agents share one Linux account. Database grants help prevent accidental changes to another site's database. Other code running under that account can still read environment files, including credentials. Local previews are accessible to other programs on the machine. Use test data.

## Agent instructions

Open **Home → Instructions** to set guidance for new chats across all workspaces. Select a heading to view or edit the instruction. Use its switch to turn it off without losing your edits. Clear a predefined instruction and choose **Save instructions** to restore its default.

- **Dependencies** asks the agent to check with you before installing or rebuilding platform-specific dependencies in a shared project. A Linux working copy keeps generated files such as `node_modules` separate. Working directly in the share may require reinstalling dependencies on Windows. The prompt asks agents to remember your choice for that project. AgentSubSystem itself never copies the project or remaps its folders.
- **Git restrictions** explains which operations to leave to you when **Restrict Git commands** is on. Editing or disabling the instruction leaves command enforcement unchanged.
- **Development servers** asks agents to respect **Enable servers**, check memory before parallel tests, choose storage and clean up temporary environments. Changing this instruction leaves the switch on **Servers** unchanged.
- **Custom instructions** lets you add your own guidance. For example, “Run the relevant tests and summarize any failures.” Clear this field and save to remove your text.

Choose **Save instructions** and start a new chat. Each client decides which instruction files it loads.

| Launcher | Where a new chat gets the instructions |
|---|---|
| Codex CLI and Codex desktop over SSH | The Linux Codex backend reads `~/.codex/AGENTS.md`. AgentSubSystem also updates an existing nonempty `AGENTS.override.md`. |
| Grok CLI | Reads `~/.grok/AGENTS.md` across projects. |
| Antigravity CLI and Antigravity IDE over SSH | The CLI reads `~/.gemini/GEMINI.md`. The IDE's Linux backend lists it as a global user rule. [Antigravity rules](https://antigravity.google/docs/rules/) |
| VS Code over SSH | The remote Copilot agent reads `~/.copilot/copilot-instructions.md`. Other extensions use their own instruction settings. [VS Code instruction formats](https://code.visualstudio.com/docs/agents/reference/custom-instructions-reference) |
| Claude Code and Claude desktop over SSH | AgentSubSystem writes the documented `~/.claude/CLAUDE.md` for sessions running in Linux. [Claude Code instructions](https://code.claude.com/docs/en/memory) |
| OpenCode | AgentSubSystem adds the instructions to [`~/.config/opencode/AGENTS.md`](https://opencode.ai/docs/instructions/). When this file exists, OpenCode uses it instead of the global Claude fallback. |
| T3 Code | The underlying provider loads its own instructions. AgentSubSystem does not inject a second prompt into T3. |
| Grok Build | The managed `.cursor/rules/agentswsl.mdc` is a project rule for the Linux home workspace. A shared folder opened as its own project has its own rules. [Grok Build rules](https://docs.grok.com/build/agents-window/rules) |

These files live in the Linux agent's home directory. Saving instructions preserves existing user text and leaves your shared projects untouched.

### Where to find the default prompts

| What you want to see | Where to look |
|---|---|
| The instructions Codex reads in `agents` | Open `\\wsl.localhost\agents\home\agent\.codex\AGENTS.md` in File Explorer. A nonempty `AGENTS.override.md` beside it takes precedence. |
| Predefined instructions | [Dependency isolation and Git restrictions](../config/instructions.json). Unmodified instructions follow future updates. |
| The default workspace prompt | [The workspace description in AgentsWSL.Apply.ps1](../app/AgentsWSL.Apply.ps1#L883) builds the Inbox and folder guidance from your settings. |
| Your own prompt | **Home → Instructions**. Your first save stores your choices and edits in `%LOCALAPPDATA%\AgentsWSL\agent-instructions.json`. The editor imports your previous Markdown instructions automatically. |

## Monitor WSL resources

The charts show one minute of history while the page is open. CPU usage, RAM use and memory pressure describe the WSL 2 virtual machine. Memory pressure measures time spent waiting for memory. Throughput shows the guest network and the `agents` root disk. Reads and writes through Windows folder mounts follow a different I/O path.

**Virtual CPUs** and **Memory limit** show the WSL defaults for this PC. WSL takes memory on demand up to the selected limit. For Playwright tests with a connected IDE, 6 GiB or more is recommended. Applying new limits shuts down every WSL distro for your Windows account. [Microsoft’s WSL configuration reference](https://learn.microsoft.com/en-us/windows/wsl/wsl-config)

Under **WSL resources**, enable **Start AgentSubSystem when I sign in** to launch quietly in the Windows tray. Keep the installation folder available at sign-in. If Windows has disabled the entry, re-enable it in **Settings → Apps → Startup**. Repairing or moving the app preserves your choice.

Closing the window hides it in the tray. By default, choosing **Exit** leaves your Linux sessions running. Enable **Stop agents on exit** under **WSL resources** to end terminals, SSH connections and jobs in `agents` when you quit from the tray. Other WSL distributions keep running.

Enable **Start the agents distro in the background** to prepare WSL when Home or the tray menu opens. With both options enabled, preparation begins at sign-in and the tray app keeps WSL ready until your first launch. By default, WSL starts on demand.

To free resources, choose **Cancel background start** in the tray menu, or **Let agents go idle** once preparation finishes. This leaves running sessions alone. Launching an app resumes preparation. After the first launch, the tray app releases its connection after five idle minutes away from Home and the tray menu.

**Run agents without Linux GUI apps** is on by default. Linux GUI support can keep Windows and its display awake on some systems. Headless mode avoids that source of power requests for `agents`. Windows editors over SSH, terminals, the Inbox and the Windows clipboard still work. Changes take effect the next time `agents` stops and starts and leave other distros alone.

## Update installed software

AgentSubSystem checks for software updates when it opens, including at sign-in, and every 24 hours while it runs. Results stay in memory until the next check or until you quit. When the workspace is stopped, the automatic check uses its last known package list. On a new installation it waits until the workspace starts.

On **Software**, select a package to see its source, installed version and update instructions. Choose **Check for updates** for a fresh comparison at any time. Select the updates you want and choose **Install selected updates**. Open a new tool session afterward.

Setup uses pinned downloads. For direct updates AgentSubSystem checks published package digests where available. If a publisher supplies a download without a digest, **Trust and install** shows the file details for your approval. The suggested 72-hour waiting period is optional. **Install anyway** lets you proceed earlier. Other setup dependencies follow the pins in the AgentSubSystem release. Windows clients use their own update channels.

For the versions and downloads pinned by setup, open the [software lock file](../config/AgentsWSL.Software.lock.psd1). It records the Ubuntu snapshot date, package versions, vendor URLs and expected digests. If the bytes at a pinned URL change, setup stops.

On repair or upgrade, setup keeps newer installed patches in the same Ubuntu revision series and reuses cached downloads that match their checksums. It skips the Ubuntu snapshot refresh when all dependencies resolve locally. Missing packages or damaged downloads may still require an internet connection.

### JavaScript tools and Lighthouse

In **Home → Shell**, use `node`, `npm`, `npx`, `bun` or `bunx`. **Software** offers Node.js updates within the 22.x series and checks Bun and Lighthouse separately. When installing Lighthouse, setup resolves its dependencies from npm without running package scripts, verifies their SHA-512 digests and keeps the resulting lockfile with that version.

Lighthouse uses headless Chrome inside Linux. To audit a local site, run this in the Linux shell and adjust the URL as needed.

```sh
lighthouse http://127.0.0.1:3000 --output=html --output-path=/tmp/site-report.html
```

Open `\\wsl.localhost\agents\tmp\site-report.html` in Windows. Use the findings to guide a review. For example, a decorative image can intentionally have empty alternative text. AgentSubSystem sets no minimum score and never changes your site based on a report.
