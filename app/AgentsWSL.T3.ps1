# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Get-AgentsT3Executable {
	param([string[]] $Roots = @((Join-Path $env:LOCALAPPDATA 'Programs'), $env:ProgramFiles))

	foreach ( $root in $Roots ) {
		# A Windows upgrade can retain the original installation directory.
		foreach ( $directory in 't3code', 'T3 Code', 'T3 Code (Beta)', 'T3 Code (Alpha)' ) {
			foreach ( $name in 'T3 Code.exe', 'T3 Code (Beta).exe' ) {
				$path = [IO.Path]::Combine($root, $directory, $name)
				if ( [IO.File]::Exists($path) ) { return $path }
			}
		}
	}
	throw 'Install T3 Code for Windows to use its SSH launcher.'
}

function Initialize-AgentsT3Profile ( [string] $ProfileRoot ) {

	$state = Join-Path $ProfileRoot 'userdata'
	$data  = Join-Path $ProfileRoot 'Roaming'
	$file  = Join-Path $state 'desktop-settings.json'

	foreach ( $path in $ProfileRoot, $state, $data ) {
		$directory = [IO.Directory]::CreateDirectory($path)

		if ( $directory.Attributes -band [IO.FileAttributes]::ReparsePoint ) {
			throw 'The T3 Code profile contains a redirected directory.'
		}
	}

	# T3 defaults to a local environment if the setting is absent or invalid.
	# Seed only this profile and never overwrite settings changed in T3.
	if ( -not [IO.File]::Exists($file) ) {
		New-AgentsSshTextFile $file '{"localEnvironmentEnabled":false}'
	}

	if ( [IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint ) {
		throw 'The T3 Code settings file is redirected.'
	}

	try {
		$settings = [IO.File]::ReadAllText($file) | ConvertFrom-Json -ErrorAction Stop
		$local    = $settings.PSObject.Properties['localEnvironmentEnabled']
		if ( $settings -is [pscustomobject] -and $local -and $local.Name -ceq 'localEnvironmentEnabled' -and
			$local.Value -is [bool] -and -not $local.Value ) { return }
	} catch {
		# Avoid disclosing desktop settings in errors.
	}
	throw ('Turn off Local environment in the AgentSubSystem T3 Code profile. ' +
		'If T3 is closed, set "localEnvironmentEnabled" to false in %LOCALAPPDATA%\AgentsWSL\editor-t3\userdata\desktop-settings.json.')
}

function New-AgentsT3StartInfo {
	param([Parameter(Mandatory)][string] $SshConfigPath)

	Assert-AgentsDesktopSshRoute -SshConfigPath $SshConfigPath -App t3
	$exe  = Get-AgentsSshEditorExecutable -App t3
	$root = Join-Path ([IO.Path]::GetDirectoryName((Get-AgentsConfigPath))) 'editor-t3'
	Initialize-AgentsT3Profile $root

	# T3 stores desktop settings under T3CODE_HOME. Its production Windows
	# build uses APPDATA for Electron's user data and single-instance lock.
	$info                  = [Diagnostics.ProcessStartInfo]::new($exe)
	$info.UseShellExecute  = $false
	$info.WorkingDirectory = [IO.Path]::GetDirectoryName($exe)
	$child                 = $info.EnvironmentVariables

	foreach ( $key in @($child.Keys) ) {
		if ( $key -match '^(T3CODE_OTLP_|OTEL_EXPORTER_OTLP_|T3CODE_DESKTOP_HTTPS_ENDPOINTS$|ELECTRON_RUN_AS_NODE$|VITE_DEV_SERVER_URL$)' ) {
			$child.Remove($key)
		}
	}
	# T3 resolves ssh.exe via PATH. Prefer the same client that verified the alias.
	$child['PATH']                     = (Join-Path ([Environment]::SystemDirectory) 'OpenSSH') + ';' + $child['PATH']
	$child['T3CODE_HOME']              = $root
	$child['APPDATA']                  = Join-Path $root 'Roaming'
	$child['T3CODE_TELEMETRY_ENABLED'] = 'false'
	$child['DO_NOT_TRACK']             = '1'
	$child['T3CODE_OTEL_SDK_DISABLED'] = '1'
	$child['OTEL_SDK_DISABLED']        = 'true'

	return $info
}

function Start-AgentsSshT3 ( [string] $SshConfigPath, [string] $RemoteFolder ) {
	$info = New-AgentsT3StartInfo -SshConfigPath $SshConfigPath

	# T3's app command opens local paths. Tell the UI which Linux path to
	# show before T3 inherits stdout. The worker's exit code signals success.
	[Console]::Out.WriteLine('T3Path:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($RemoteFolder)))
	[Console]::Out.Flush()
	$process = [Diagnostics.Process]::Start($info)
	$process.Dispose()
}

function New-UiT3Connection ( [string] $RemoteFolder ) {
	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Connect T3 Code'
		$dialog.FormBorderStyle = 'FixedDialog'
		$dialog.AutoSize        = $true
		$dialog.AutoSizeMode    = 'GrowAndShrink'
		$layout                 = New-UiHomeDialogLayout
		$layout.AutoSize        = $true
		$layout.AutoSizeMode    = 'GrowAndShrink'
		$layout.MinimumSize     = [Drawing.Size]::new(440, 0)
		$dialog.Controls.Add($layout)
		$fields = [ordered]@{
			'SSH host'     = 'agentswsl-t3'
			'Linux folder' = $RemoteFolder
		}
		$hint        = New-UiLabel 'In Settings > Environments, add this SSH host once.'
		$hint.Margin = [Windows.Forms.Padding]::Empty
		Add-UiLine $layout $hint

		foreach ( $field in $fields.GetEnumerator() ) {
			$label        = New-UiLabel $field.Key
			$label.Margin = [Windows.Forms.Padding]::new(0, 12, 0, 4)
			Add-UiLine $layout $label
			$box                = [Windows.Forms.TextBox]::new()
			$box.ReadOnly       = $true
			$box.Dock           = 'Top'
			$box.Text           = $field.Value
			$box.AccessibleName = $field.Key
			$box.Margin         = [Windows.Forms.Padding]::Empty
			$box.Add_Enter({ param($sender, $eventArgs) $sender.SelectAll() })
			Add-UiLine $layout ( [AgentsWSL.TextEditorFrame]::new( $box, 1 ) )
		}
		$hint        = New-UiLabel 'Select that host in T3 Code and open the Linux folder.'
		$hint.Margin = [Windows.Forms.Padding]::new(0, 12, 0, 0)
		Add-UiLine $layout $hint
		$actions            = New-UiHomeDialogActions
		$close              = New-UiButton 'Close' 'CloseT3Connection'
		$close.DialogResult = 'Cancel'
		$copy               = New-UiButton 'Copy path and close' 'CopyT3Path'
		$copy.Tag           = $RemoteFolder
		$copy.Add_Click({
			param($sender, $eventArgs)

			try {
				Set-AgentClipboard $sender.Tag
				$sender.FindForm().DialogResult = 'OK'
			} catch {
				Show-UiError 'The clipboard is busy. Select the folder path and press Ctrl+C to copy it.'
			}
		})
		Set-UiHomeDialogActionStyle $copy
		Set-UiHomeDialogActionStyle $close -Trailing
		$copy.TabIndex  = 0
		$close.TabIndex = 1
		$actions.Controls.AddRange(@($close, $copy))
		Add-UiLine $layout $actions
		$dialog.AcceptButton = $dialog.CancelButton = $close
		$dialog.DarkTitleBar = (Get-UiThemeMode) -eq 'Dark'
		[AgentsWSL.AppTheme]::Apply($dialog, $dialog.DarkTitleBar)
		$dialog.ResumeLayout($true)

		return $dialog
	} catch {
		$dialog.Dispose()
		throw
	}
}

function Show-AgentsT3Connection ( [string] $RemoteFolder ) {
	$dialog = New-UiT3Connection $RemoteFolder

	try {
		[void] $dialog.ShowDialog($script:form)
	} finally {
		$dialog.Dispose()
	}
}
