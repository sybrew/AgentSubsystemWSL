# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

@{
	InboxWindows        = ''
	InboxMount          = '/dump'
	BrowseStart         = ''
	DefaultAccess       = 'read-only'
	DumpRecentDays      = 2
	VhdxDirectory       = ''
	Processors          = 0
	Memory              = ''
	Swap                = ''
	AutoMemoryReclaim   = ''
	GitName             = ''
	GitEmail            = ''
	RestrictGitCommands = $false
	AgentPermissionMode = 'Inherit'
	AgentNetwork        = $false
	PlaywrightConfig    = ''
	KeepWarm            = $false
	StopAgentsOnExit    = $false
	Headless            = $true
	ShowMissingApps     = $true
	HiddenGlobs         = @()
	ExtraRuleFiles      = @()
	Folders             = @()
	EditorWorkspaces    = @{}
	Software            = @(
		@{ Name = 'git'; Version = '2.43.0'; Path = '/usr/bin/git'; Method = 'apt'; Package = 'git'; AptVersion = '1:2.43.0-1ubuntu7.5' }
		@{ Name = 'curl'; Version = '8.5.0'; Path = '/usr/bin/curl'; Method = 'apt'; Package = 'curl'; AptVersion = '8.5.0-2ubuntu10.16' }
		@{ Name = 'ca-certificates'; Version = '20261130ubuntu0.24.04.1'; Path = '/usr/sbin/update-ca-certificates'; Method = 'apt'; Package = 'ca-certificates'; AptVersion = '20261130ubuntu0.24.04.1' }
		@{ Name = 'bubblewrap'; Version = '0.9.0'; Path = '/usr/bin/bwrap'; Method = 'apt'; Package = 'bubblewrap'; AptVersion = '0.9.0-1ubuntu0.3' }
		@{ Name = 'php'; Version = '8.3.6'; Path = '/usr/bin/php'; Method = 'apt'; Package = 'php8.3-cli'; AptVersion = '8.3.6-0ubuntu0.24.04.14' }
		@{ Name = 'composer'; Version = '2.7.1'; Path = '/usr/bin/composer'; Method = 'apt'; Package = 'composer'; AptVersion = '2.7.1-2' }
		@{ Name = 'imagemagick'; Version = '6.9.12'; Path = '/usr/bin/convert'; Method = 'apt'; Package = 'imagemagick'; AptVersion = '8:6.9.12.98+dfsg1-5.2build2' }
		@{ Name = 'wl-clipboard'; Version = '2.2.1'; Path = '/usr/bin/wl-copy'; Method = 'apt'; Package = 'wl-clipboard'; AptVersion = '2.2.1-1build1' }
		@{ Name = 'node'; Version = '22.24.0'; Path = '/usr/local/bin/node'; Method = 'verified' }
		@{ Name = 'bun'; Version = '1.5.0'; Path = '/usr/local/bin/bun'; Method = 'verified' }
		@{ Name = 'lighthouse'; Version = '13.9.1'; Path = '/usr/local/bin/lighthouse'; Method = 'verified' }
		@{ Name = 'powershell'; Version = '7.5.13'; Path = '/usr/bin/pwsh'; Method = 'verified' }
		@{ Name = 'powershell-command'; Version = '7.5.13'; Path = '/usr/local/bin/powershell'; Method = 'link' }
		@{ Name = 'codex'; Version = '0.173.0'; Path = '/usr/local/bin/codex'; Method = 'verified' }
		@{ Name = 'chromium'; Version = '158.0.8127.107'; Path = '/usr/bin/google-chrome'; Method = 'verified' }
		@{ Name = 'grok'; Version = '1.0.98'; Path = '/usr/local/bin/grok'; Method = 'verified' }
		@{ Name = 'agy'; Version = '1.5.25'; Path = '/usr/local/bin/agy'; Method = 'verified' }
		@{ Name = 'grok-build'; Version = '3.32.25'; Path = '/usr/bin/grok-build'; Method = 'verified' }
		@{ Name = 'antigravity'; Version = '1.107.0'; Path = '/usr/local/bin/antigravity'; Method = 'verified' }
	)
}
