$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$app = Join-Path $PSScriptRoot '..\app'
. ( Join-Path $app 'AgentsWSL.Portable.ps1' )
. ( Join-Path $app 'AgentsWSL.SshKeys.ps1' )
. ( Join-Path $app 'AgentsWSL.SshEditors.ps1' )
. ( Join-Path $app 'AgentsWSL.EditorTarget.ps1' )

function Assert-EditorTarget ( [bool] $Result, [string] $Reason ) {
	if ( -not $Result ) { throw $Reason }
}

function Get-TestTarget ( $Payload ) {

	$request = $Payload | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json

	return New-AgentsCodexEditorStartInfo -Request $request @fixture
}

function Assert-EditorRefused ( $Payload, [string] $Reason ) {

	try {
		[void] ( Get-TestTarget $Payload )
	} catch {
		return
	}
	throw $Reason
}

$base = ( & "$PSScriptRoot\Get-FixtureRoot.ps1" ).TrimEnd( '\' )
$dir  = Join-Path $base ( 'agentswsl-editor-target-' + [guid]::NewGuid().ToString( 'N' ) )
$fixture = @{
	ExecutablePath   = Join-Path $dir 'Code.exe'
	ProfileDirectory = Join-Path $dir 'Isolated profile'
	VendorExtensions = Join-Path $dir 'Vendor extensions'
}

function Get-AgentsConfigPath { return Join-Path $dir 'sandbox.psd1' }

$appDataOverride = $env:VSCODE_APPDATA

try {
	$env:VSCODE_APPDATA = 'fixture-override'
	$source = Join-Path $fixture.VendorExtensions 'ms-vscode-remote.remote-ssh-1.0.0'
	[void] [IO.Directory]::CreateDirectory( $source )
	[IO.File]::WriteAllText( ( Join-Path $source 'package.json' ), '{"publisher":"ms-vscode-remote","name":"remote-ssh","version":"1.0.0"}' )
	[IO.File]::WriteAllText( $fixture.ExecutablePath, 'Inert test fixture' )
	$config = Get-AgentsSshConfigPath 'vscode'
	$ssh    = [IO.Directory]::CreateDirectory( ( Join-Path $dir 'ssh-vscode' ) ).FullName

	foreach ( $fileName in 'config', 'known_hosts', 'id_ed25519' ) {
		[IO.File]::WriteAllText( ( Join-Path $ssh $fileName ), 'Inert test fixture' )
	}

	$line = @{ line = 73; column = 2 }
	$path = Join-Path $dir ( 'File #1 & ' + [char] 0x03B1 + '.php' )
	$local = @{
		hostConfig          = @{ kind = 'local' }
		path                = $path
		remotePath          = $null
		remoteWorkspaceRoot = $null
		location            = $line
	}
	$info = Get-TestTarget $local
	Assert-EditorTarget ( $info.EnvironmentVariables['VSCODE_APPDATA'] -ceq 'fixture-override' ) 'A Windows link lost its ordinary editor profile.'
	Assert-EditorTarget ( $info.FileName -ceq $fixture.ExecutablePath -and -not $info.UseShellExecute ) 'Wrong editor process.'
	Assert-EditorTarget ( $info.Arguments -ceq ( '--goto "{0}:73:2"' -f $path ) ) 'Local source location changed.'
	$local.hostConfig = $null
	$local.location   = $null
	$local.path       = $dir + '\'
	$info = Get-TestTarget $local
	Assert-EditorTarget ( $info.Arguments -ceq ( '"{0}"' -f $dir ) ) 'Local directory opened with remote settings.'
	Assert-EditorTarget ( -not [IO.Directory]::Exists( $fixture.ProfileDirectory ) ) 'A Windows link initialized the SSH profile.'

	foreach ( $bad in '/tmp/file', 'relative.txt', 'C:\file" --new-window', "C:\file`n.txt", '\\server\share' ) {
		$local.path = $bad
		Assert-EditorRefused $local 'An unsafe or non-local path was opened on Windows.'
	}
	$local.path       = $path
	$local.hostConfig = @{ kind = $true }
	Assert-EditorRefused $local 'Invalid host kind was treated as a local request.'
	$local.hostConfig = $null
	$local.remotePath = '/tmp/other'
	Assert-EditorRefused $local 'A remote file was treated as a Windows file.'

	$connection = @{ kind = 'ssh'; terminal_command = @( 'ssh', 'agentswsl-codex' ) }
	$root       = '/home/agent/Workspaces/Example-0123456789abcdef'
	$file       = '/tmp/One two/A #1% ' + [char] 0x03B1 + '.php'
	$remote     = @{
		hostConfig          = $connection
		path                = $path
		remotePath          = $file
		remoteWorkspaceRoot = $root
		location            = $line
	}

	Assert-EditorRefused $remote 'The remote target needs the current policy.'
	$fixture.Config = @{}
	# A standalone URI before the other options makes Code.exe exit before it even contacts SSH.
	$authority = 'ssh-remote+agentswsl-vscode'
	$profile   = $fixture.ProfileDirectory
	$prefix    = '--user-data-dir "{0}\Data" --extensions-dir "{0}\Extensions"' -f $profile
	$folder    = ' --folder-uri=vscode-remote://' + $authority + $root
	$fileUri   = ' --file-uri=vscode-remote://' + $authority + '/tmp/One%20two/A%20%231%25%20%CE%B1.php'
	$go        = ' --remote {0} --goto "{1}:73:2"' -f $authority, $file
	Assert-EditorRefused $remote 'An unenrolled SSH profile was used.'
	[IO.File]::WriteAllText( ( Join-Path $ssh '.ready' ), 'fixture' )
	$info = Get-TestTarget $remote
	Assert-EditorTarget ( -not $info.EnvironmentVariables.ContainsKey( 'VSCODE_APPDATA' ) ) 'A remote file inherited the ordinary Windows profile.'
	Assert-EditorTarget ( $info.Arguments -ceq ( $prefix + $folder + $go ) ) 'Remote source link lost its arguments.'
	Assert-EditorTarget ( $info.WorkingDirectory -ceq $profile -and -not $info.UseShellExecute ) 'Wrong editor isolation.'
	$settings = [IO.File]::ReadAllText( ( Join-Path $profile 'Data\User\settings.json' ) ) | ConvertFrom-Json
	Assert-EditorTarget ( $settings.'remote.SSH.configFile' -ceq $config ) 'Wrong SSH profile.'
	Assert-EditorTarget ( $settings.'remote.SSH.remotePlatform'.'agentswsl-vscode' -ceq 'linux' ) 'Wrong remote platform.'
	$settingsFile = Join-Path $profile 'Data\User\settings.json'
	$originalText = [IO.File]::ReadAllText( $settingsFile )
	Assert-EditorTarget ( -not $settings.PSObject.Properties['chat.sessionSync.enabled'] ) 'The editor handoff opted in by default.'
	$fixture.Config.RestrictVSCodeHistory = $true
	[void] ( Get-TestTarget $remote )
	$secured = ConvertFrom-AgentsEditorSettings ( [IO.File]::ReadAllText( $settingsFile ) )
	Assert-EditorTarget ( $false -eq $secured.'chat.sessionSync.enabled' -and
		$false -eq $secured.'github.copilot.chat.localIndex.enabled' -and
		$false -eq $secured.'chat.mcp.discovery.enabled'.copilot ) 'Editor handoff ignored VS Code restrictions.'
	$fixture.Config.Remove( 'RestrictVSCodeHistory' )
	[void] ( Get-TestTarget $remote )
	Assert-EditorTarget ( [IO.File]::ReadAllText( $settingsFile ) -ceq $originalText ) 'Editor handoff left restrictions after opting out.'

	$remote.location = $null
	$info = Get-TestTarget $remote
	Assert-EditorTarget ( $info.Arguments -ceq ( $prefix + $folder + $fileUri ) ) 'File URI was split or incorrectly escaped.'
	$remote.remoteWorkspaceRoot = $null
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments -ceq ( $prefix + $fileUri ) ) 'File-only request failed.'
	$remote.remotePath = $null
	Assert-EditorRefused $remote 'Empty remote request was accepted.'
	$remote.remoteWorkspaceRoot = '/work/Test #1'
	$expected = $prefix + ' --folder-uri=vscode-remote://' + $authority + '/work/Test%20%231'
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments -ceq $expected ) 'Workspace-only request failed.'

	$remote.location = $line

	foreach ( $bad in $null, '', 'relative', '//server', '/work/../file', '/file" --option', '/tmp\file', "/tmp/file`n.txt" ) {
		$remote.remotePath = $bad
		Assert-EditorRefused $remote 'Invalid Linux path was accepted.'
	}
	$remote.remotePath = $file

	foreach ( $bad in 0, -1, 1.5, '2', $true, '1 --other', 2147483648 ) {
		$remote.location = @{ line = 3; column = $bad }
		Assert-EditorRefused $remote 'Invalid source position was accepted.'
	}
	$remote.location = $line

	foreach ( $bad in $null, @{ kind = 'local' }, @{ kind = 'wsl' }, @{ kind = 'ssh'; terminal_command = @( 'ssh', 'other' ) } ) {
		$remote.hostConfig = $bad
		Assert-EditorRefused $remote 'The editor routed a different host to agents.'
	}
	$remote.hostConfig = $connection

	# Test the whole routing decision with a fake distro and a real local project.
	# Redirect neither a live SSH profile nor the Windows WSL network provider.
	$project = [IO.Directory]::CreateDirectory( ( Join-Path $dir 'Example' ) ).FullName
	$name = 'A #1% ' + [char] 0x03B1 + '.php'
	$original = Join-Path $project $name
	[IO.File]::WriteAllText( $original, 'Original' )
	$share = @{ Windows = $project; Mount = '/work/Project'; Access = 'read-only' }
	$fixture.Config = @{
		Folders = @($share); InboxWindows = $dir; InboxMount = '/inbox'
		VhdxDirectory = ( Join-Path $dir 'Distro' ); HiddenGlobs = @()
	}
	$ownerId = [guid]::NewGuid()
	$verified = [pscustomobject]@{
		OwnerId = $ownerId; Status = 'Verified'; Folders = @($share)
		PolicyHash = Get-AgentsPolicyHash $fixture.Config
	}
	$resolved = @{ Mount = $share.Mount; File = $share.Mount + '/' + $name }
	$script:probes = 0
	function Get-AgentsEditorOwner { return [pscustomobject]@{ Id = $ownerId } }
	function Get-AgentsMountState { return $verified }
	function Get-AgentsEditorFileLocation ( $Registration, $File ) {
		++$script:probes
		if ( $Registration -ne $ownerId -or $File -cne $remote.remotePath ) { throw 'Incorrect guest probe.' }
		return $resolved
	}

	$remote.remoteWorkspaceRoot = $root
	$remote.remotePath = $root + '/Example-2/' + $name
	foreach ( $disabled in $false, 'false', 'true', $null ) {
		$fixture.Config.OpenCodexFilesLocally = $disabled
		Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'The local preference must be opt-in.'
	}
	Assert-EditorTarget ( $script:probes -eq 0 ) 'An inactive option invoked the guest.'

	$fixture.Config.OpenCodexFilesLocally = $true
	$info = Get-TestTarget $remote
	Assert-EditorTarget ( $info.Arguments -ceq ( '--goto "{0}:73:2"' -f $original ) ) 'The changed-line action lost the original file or position.'
	Assert-EditorTarget ( $info.WorkingDirectory -eq $dir -and $share.Access -eq 'read-only' ) 'A local link changed the profile or access.'
	$remote.location = $null
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments -ceq ( '"{0}"' -f $original ) ) 'File browser did not open the Windows original.'
	$remote.remotePath = $null
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments -ceq ( $prefix + $folder ) ) 'A workspace switched to Windows.'
	Assert-EditorTarget ( $script:probes -eq 2 ) 'The workspace request started a file probe.'
	$remote.remotePath = $file
	$remote.location = $line
	$linux = ConvertTo-AgentsEditorFile @{ Mount = '/'; File = $file } $fixture.Config $verified
	Assert-EditorTarget ( $linux -ceq ( '\\wsl.localhost\agents' + $file.Replace( '/', '\' ) ) ) 'Wrong distro or temporary path.'

	foreach ( $bad in '/tmp/item:secret', '/tmp/CON.php', '/tmp/item.', '/tmp/unsafe.code-workspace', '/tmp/add.vsix', '/tmp/item.lnk' ) {
		Assert-EditorTarget ( -not ( ConvertTo-AgentsEditorFile @{ Mount = '/'; File = $bad } $fixture.Config $verified ) ) 'An ambiguous Linux file became a local path.'
	}
	$verified.OwnerId = [guid]::NewGuid()
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments -ceq ( $prefix + $folder + $go ) ) 'A foreign owner was trusted.'
	$verified.OwnerId = $ownerId
	$verified.Status = 'Pending'
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'An unverified mapping was trusted.'
	$verified.Status = 'Verified'
	Assert-EditorTarget ( $script:probes -eq 2 ) 'A stale mount receipt invoked a guest probe.'
	$verified.Folders = @()
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'An inactive share was routed locally.'
	$verified.Folders = @($share)
	$resolved.File = '/work/Project-other/' + $name
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'A sibling escaped the share boundary.'
	$resolved.File = '/work/Project/../' + $name
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'A traversal path reached Windows.'
	$resolved.File = $share.Mount + '/' + $name
	$share.VolumeRoot = 'unbound'
	$verified.PolicyHash = Get-AgentsPolicyHash $fixture.Config
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'A replacement drive was used.'
	$resolved = $null
	Assert-EditorTarget ( ( Get-TestTarget $remote ).Arguments.StartsWith( $prefix ) ) 'An unavailable file did not fall back to SSH.'
	$fixture.Config = @{}
	'PASS Optional local file links, verified mappings, guest-only files and SSH fallback.'

	[IO.File]::Delete( ( Join-Path $ssh '.ready' ) )
	Assert-EditorRefused $remote 'A stale editor profile bypassed the SSH ready check.'
	$fixture.SshConfigPath = $fixture.ExecutablePath
	Assert-EditorRefused $remote 'An already initialized profile silently changed SSH config.'
	'PASS Codex editor handoff for local paths, SSH files, workspaces, source locations and invalid requests.'
} finally {
	$env:VSCODE_APPDATA = $appDataOverride
	if ( [IO.Path]::GetDirectoryName( [IO.Path]::GetFullPath( $dir ) ) -eq $base -and
		[IO.Path]::GetFileName( $dir ) -cmatch '^agentswsl-editor-target-[a-f0-9]{32}$' -and [IO.Directory]::Exists( $dir ) ) {
		[IO.Directory]::Delete( $dir, $true )
	}
}
