# <img src="assets/AgentsWSL.png" width="40" height="40" alt="" align="left"> AgentSubSystem

Run coding agents in a dedicated Ubuntu workspace on Windows 11 x64. Choose which Windows folders they can read or edit. Work in a Linux terminal or connect a Windows editor to the same files over SSH.

## Install on Windows

You’ll need Windows 11 x64 with virtualization enabled, an internet connection and several GB of disk space. Setup uses Windows Subsystem for Linux (WSL 2) to create the `agents` workspace.

1. Open [GitHub Releases](https://github.com/sybrew/AgentSubsystemWSL/releases) and choose a Windows x64 download.
2. Set up your workspace using the download you chose.
   - **Setup EXE or MSI** — Run the installer. AgentSubSystem opens when it finishes. On a new installation, choose **Set up workspace**. Use the EXE for a typical installation or the MSI for scripted deployment.
   - **Portable ZIP** — Extract the entire ZIP into a permanent local folder and run `Setup.cmd` there.
   - **Source checkout** — Run `.\Setup.cmd` to build and install in `%LOCALAPPDATA%\Programs\AgentsWSL`. See the [build requirements and upgrade instructions](docs/Guide.md#setup-and-repair).
3. When your workspace is ready, choose **Shell** on **Home** and run `whoami`. You should see `agent`.

If setup reports that WSL components are missing, open PowerShell in the installation folder and run `.\Setup.cmd -InstallPrerequisites`. Sign back in after any required Windows restart so setup can resume. [Installation and repair guide](docs/Guide.md#setup-and-repair)

**Prefer a guided installation?** Give your coding agent this prompt.

> Use the README and releases at https://github.com/sybrew/AgentSubsystemWSL to help me install AgentSubSystem on this Windows PC. Check the prerequisites, ask which folders I want to share, and verify that the shell opens as `agent` with the access I chose.

## Open an editor or terminal

**Home** groups Windows clients, Linux editors and command-line tools. Grok Build, VS Code, Codex desktop, Antigravity, Claude desktop and T3 Code each get their own SSH key. The window runs on Windows, while the remote workspace and terminal run in Linux. The power menu controls just `agents`. [Connect a Windows editor](docs/Guide.md#connect-a-windows-editor)

**Prefer the terminal?** Open **Home → CLI** to launch a tool in the selected workspace. Turn on **Show missing apps** to install [OpenCode](docs/Guide.md#use-opencode) or Claude Code.

**Working across projects?** Choose **Home → Workspaces**, name a group and add folders you already share. Select it on Home to open those projects together in an editor or terminal. [Create a workspace](docs/Guide.md#group-projects-in-a-workspace)

![Home with a two-folder workspace selected above the SSH editor and Linux terminal launchers](.github/assets/home.png)

## Share a project

On **Folder access**, select **+ Add folder** and choose one or more projects. New folders are read-only. Choose **Read-write** under **Requested access** to let tools save changes. **Verified access** shows the permission that took effect.

**Who can access a shared folder?** Every remote editor session and CLI runs as the same Linux user, `agent`. They can all read the folders you share. Read-only access prevents changes through that share. Tools with network access can still send what they read to a provider. The Windows editor and extensions running locally keep your usual Windows permissions.

**Desktop tools and chat history.** In [Home → Restrictions](docs/Guide.md#limit-windows-client-access), choose which Windows clients can connect. You can also limit Grok Build automation or VS Code history and tool discovery. Both restrictions start off. AgentSubSystem blocks [Codex chat reads by ID](docs/Guide.md#codex-chat-access) by default, with no one-time approval. Enabling reads includes Windows chats. For sensitive work, use a Linux CLI.

![Folder access shows a read-only reference folder and a read-write website, each with a Linux path](.github/assets/folder-access.png)

If a drive comes online late, its folders keep their WSL paths and reconnect automatically. You can already work in the other verified folders.

To open a project from File Explorer, enable an installed app in **Home → Folder menu**. Right-click a folder and choose the matching command, such as **Open with AgentSubSystem - VS Code**. If the folder is new, choose its access and select **Share and open**.

## Hand a file to an agent

Drop files or paste a screenshot on **Inbox**. Select **Copy today’s path** and give that Linux path to the agent. Windows can add or remove items. Agents can read them.

![Inbox shows the drop area, paste button and controls to copy the date-specific Linux path](.github/assets/inbox.png)

## Run a development site

Use **Servers** to run [local test sites](docs/Guide.md#development-servers) in WSL. You or your agent can create an environment on demand with up to eight sites. Each starts with an empty folder.

Open **Tools** to [choose which services to install](docs/Guide.md#change-installed-tools). Try nginx alone for a static site, or add PHP and MySQL for WordPress. Redis and phpMyAdmin are optional.

Select **?** at the top of **Servers** for an example prompt, or choose **+ Create environment** yourself. For example, compare two versions of a WordPress site. Each gets its own database and [local preview link](docs/Guide.md#preview-addresses).

![Servers shows two running WordPress sites with separate preview links and controls to inspect or export the selected database](.github/assets/servers.png)

With nginx enabled, open a **Preview** link in Windows. With phpMyAdmin installed, choose **Inspect** to browse a running MySQL database.

Choose **Stop** to keep an environment's site files and databases for later. Turn off **Enable servers** to stop all managed environments and prevent new starts across workspaces.

The default **Temporary** storage deletes site files and databases when the agent finishes the run or after 30 minutes of inactivity. Choose **Persistent** to keep them. Use **Temporary (fast tests)** only for MySQL data you can recreate. A crash can lose recent database writes.

In WSL, use `agents-php` for the bundled PHP CLI and `agents-services memory` to [check available memory](docs/Guide.md#server-memory) before running tests in parallel.

## Monitor and update

Open **WSL resources** to monitor CPU usage, memory pressure, and disk and network activity. The charts show the last 60 seconds while the tab is open.

![Two graphs show a burst of CPU and disk activity above the virtual CPU and memory limit controls](.github/assets/wsl-resources.png)

- **WSL resources** lets you enable Linux GUI apps for this workspace, which runs headless by default. CPU and memory limits apply to all WSL 2 distributions. Applying those limits shuts down all distros for your Windows account.
- **Software** lists installed packages, versions and sources, including [Node.js, Bun and Lighthouse](docs/Guide.md#javascript-tools-and-lighthouse). AgentSubSystem checks supported tools for updates at launch and every 24 hours while running. Choose **Check for updates** to refresh sooner, or select packages and choose **Install selected updates**.
- **Home → Restrictions** lets you [set agent permissions for all workspaces](docs/Guide.md#choose-agent-permissions) and block selected Git commands to help prevent accidental commits and pushes. **Folder access** applies across workspaces. Other tools can still change a writable project and its history.
- **Home → Instructions** lets you [customize guidance for new chats](docs/Guide.md#agent-instructions), including when to ask about keeping Linux dependencies separate from a Windows project.

## License and support

AgentSubSystem is free to use. Sybre Waaijer develops it under the [MIT License](LICENSE). The bundled GitHub icons have their own [Octicons notice](assets/Octicons-LICENSE.txt).

Donations are optional. [Sponsor development](https://github.com/sponsors/sybrew)

[User guide](docs/Guide.md) · [Report a problem](https://github.com/sybrew/AgentSubsystemWSL/issues) · [Project homepage](https://agentsubsystem.com/)
