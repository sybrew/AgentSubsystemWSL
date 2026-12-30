# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Test-UiServiceWorkspace ( [string] $Name ) {

	if ( -not $Name.Trim() -or $Name.Length -gt 80 ) { return $false }

	# Match the guest's printable labels. Ordinary spaces are valid.
	return $Name.Replace( ' ', '' ) -notmatch '[\p{Cc}\p{Cf}\p{Co}\p{Cn}\p{Z}]'
}

function Get-UiServiceEnvironmentName {

	# One environment can have several rows. Names are labels, not identifiers.
	$names = [Collections.Generic.HashSet[string]]::new( [StringComparer]::OrdinalIgnoreCase )

	if ( $script:servicesView -and $script:servicesView.List ) {
		foreach ( $item in $script:servicesView.List.Rows ) {
			[void] $names.Add( ( [string] $item.Tag.Workspace ).Trim() )
		}
	}

	$number = 1

	while ( $names.Contains( "Environment $number" ) ) {
		++$number
	}

	return "Environment $number"
}

function Complete-UiServiceDialog ( $Dialog, $Layout, $State, $Button, [switch] $DefaultCancel, [string] $Dismiss = 'Cancel' ) {

	$actions = New-UiHomeDialogActions
	$cancel  = New-UiButton $Dismiss 'CancelSession'
	Set-UiHomeDialogActionStyle $cancel -Trailing
	$cancel.DialogResult = 'Cancel'
	$actions.Controls.Add( $cancel )

	if ( $Button ) {
		Set-UiHomeDialogActionStyle $Button
		$Button.DialogResult = 'OK'
		$actions.Controls.Add( $Button )
	}
	Add-UiLine $Layout $actions

	$Dialog.Tag          = $State
	$Dialog.AcceptButton = if ( $DefaultCancel -or -not $Button ) { $cancel } else { $Button }
	$Dialog.CancelButton = $cancel
	Register-UiSettingsLayout $Dialog
	Set-UiDialogTheme $Dialog ( ( Get-UiThemeMode ) -eq 'Dark' )
	$Dialog.ResumeLayout( $true )
}

function Add-UiServiceField ( $List, $Control, [string] $Label, [string] $Description ) {

	$caption        = New-UiLabel $Label
	$top            = if ( $List.Controls.Count ) { 12 } else { 0 }
	$caption.Margin = [Windows.Forms.Padding]::new( 0, $top, 0, 6 )
	Add-UiLine $List $caption

	$Control.AccessibleName        = $Label
	$Control.AccessibleDescription = $Description
	$Control.Dock                  = 'Top'
	$Control.Margin                = [Windows.Forms.Padding]::Empty
	if ( $Control -is [Windows.Forms.TextBox] ) {
		Add-UiLine $List ( [AgentsWSL.TextEditorFrame]::new( $Control, 1 ) )
	} else {
		Add-UiLine $List $Control
	}

	$hint        = New-UiLabel $Description
	$hint.Dock   = 'Top'
	$hint.Margin = [Windows.Forms.Padding]::new( 0, 4, 0, 0 )
	Add-UiLine $List $hint

	return $hint
}

$script:storageLabels = @{
	Temporary  = 'Temporary'
	FastTests  = 'Temporary (fast tests)'
	Persistent = 'Persistent'
}

function New-UiServiceStorage {

	$storage                = [AgentsWSL.ThemeChoiceBox]::new()
	$storage.Name           = 'EnvironmentStorage'
	$storage.AccessibleName = 'Storage'
	$storage.DropDownStyle  = 'DropDownList'
	[void] $storage.Items.Add( $script:storageLabels.Temporary )
	[void] $storage.Items.Add( $script:storageLabels.Persistent )

	return $storage
}

function Initialize-UiServiceHint ( $Label, $Messages ) {

	# Reserve the tallest explanation at this width, including wrapped lines.
	$Label.Tag = $Messages
	$fit = {
		param( $sender )
		$width = $sender.ClientSize.Width

		# Setting MinimumSize during initial autoscaling can scale the same
		# margin repeatedly. Wait for a real width before measuring wraps.
		if ( -not $sender.IsHandleCreated -or $width -le 1 ) { return }
		$space = [Drawing.Size]::new( $width, 0 )
		$probe = New-UiLabel ''

		try {
			$probe.Font = $sender.Font
			$height = 0

			foreach ( $text in $sender.Tag.Values ) {
				$probe.Text = $text
				$height = [Math]::Max( $height, $probe.GetPreferredSize( $space ).Height )
			}
		} finally {
			$probe.Dispose()
		}
		$sender.MinimumSize = [Drawing.Size]::new( 0, $height )
	}
	$Label.Add_HandleCreated( $fit )
	$Label.Add_SizeChanged( $fit )
	$Label.Add_FontChanged( $fit )
}

function Update-UiServiceChoices ( $Dialog ) {

	$state   = $Dialog.Tag
	$storage = $state.Storage
	$fast    = $script:storageLabels.FastTests
	$mysql   = $state['Mysql'] -and $state.Mysql.Checked

	# Keep the selected retention policy when adding or removing the MySQL option.
	if ( $mysql -ne $storage.Items.Contains( $fast ) ) {
		$selected = $storage.SelectedItem
		if ( $mysql ) {
			$storage.Items.Insert( 1, $fast )
		} else {
			$storage.Items.Remove( $fast )
			if ( $selected -ceq $fast ) { $selected = $script:storageLabels.Temporary }
		}
		$storage.SelectedItem = $selected
	}

	$Dialog.AcceptButton.Enabled = $null -ne ( Get-UiServiceOptions $state )
}

function Initialize-UiServiceDialog ( $dialog ) {

	$dialog.SuspendLayout()
	Initialize-UiHomeDialog $dialog 'Create environment'
	$layout = New-UiHomeDialogLayout
	$dialog.Controls.Add( $layout )
	$list      = New-UiSettingsList $layout
	$list.Name = 'ServiceSettings'

	$name           = [Windows.Forms.TextBox]::new()
	$name.MaxLength = 80
	$name.Text      = Get-UiServiceEnvironmentName
	$nameHint       = Add-UiServiceField $list $name 'Environment name' 'Sites in this environment start and stop together.'

	$workers               = [AgentsWSL.ThemeChoiceBox]::new()
	$workers.DropDownStyle = 'DropDownList'
	$workers.Items.AddRange( [object[]] ( 1..8 ) )
	$workers.SelectedIndex = 0
	$countHint = Add-UiServiceField $list $workers 'Number of sites' (
		'Each site starts with an empty folder. No project files are copied.'
	)

	$state = @{
		List             = $list
		Resized          = $false
		Fitting          = $false
		Name             = $name
		Workers          = $workers
		SingleLineFields = @( $name.Parent, $workers )
		Descriptions     = @( $nameHint, $countHint )
	}
	$options = [ordered] @{
		Mysql = @( 'mysql', 'MySQL database', 'Create a separate database and user for each site.' )
		Php   = @( 'php', 'PHP-FPM', 'Run PHP scripts. Add nginx for browser previews.' )
		Http  = @( 'nginx', 'nginx web server', 'Preview sites in your browser. Select PHP-FPM to serve PHP pages.' )
		Redis = @( 'redis', 'Redis object cache', 'Start a temporary cache for each site. Your app must connect to it.' )
	}
	$available = @( foreach ( $key in $options.Keys ) {
		if ( $options[$key][0] -in $script:servicesView.Tools ) { $key }
	} )
	$title        = [AgentsWSL.SectionHeading]::new()
	$title.Text   = 'Services (choose at least one)'
	$title.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 8 )
	Add-UiLine $list $title

	foreach ( $key in $available ) {
		$check                       = [AgentsWSL.ThemeCheckBox]::new()
		$check.Text                  = $options[$key][1]
		$check.AccessibleName        = $check.Text
		$check.AccessibleDescription = $options[$key][2]
		$check.Checked               = $key -ne 'Redis' -or $available.Count -eq 1
		$check.AutoSize              = $true
		$check.Margin                = [Windows.Forms.Padding]::Empty
		Add-UiLine $list $check
		$state[$key] = $check
		$hint        = New-UiLabel $check.AccessibleDescription
		$hint.Dock   = 'Top'
		$gap         = if ( $key -eq $available[-1] ) { 0 } else { 12 }
		$hint.Margin = [Windows.Forms.Padding]::new( 16, 3, 0, $gap )
		Add-UiLine $list $hint
		$state.Descriptions += $hint
	}

	$title        = [AgentsWSL.SectionHeading]::new()
	$title.Text   = 'Storage'
	$title.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 8 )
	Add-UiLine $list $title
	$storage        = New-UiServiceStorage
	$state.Storage  = $storage
	$storage.Dock   = 'Top'
	$storage.Margin = [Windows.Forms.Padding]::Empty
	Add-UiLine $list $storage
	$state.SingleLineFields += $storage

	$hint        = New-UiLabel ''
	$hint.Dock   = 'Top'
	$hint.Margin = [Windows.Forms.Padding]::new( 0, 4, 0, 0 )
	Initialize-UiServiceHint $hint @{
		($script:storageLabels.Temporary)  = 'Stop saves site files and databases. They are deleted when the agent finishes or after 30 minutes of inactivity.'
		($script:storageLabels.FastTests)  = 'A crash can lose recent MySQL writes. Stop saves site files and databases. They are deleted on finish or after 30 minutes idle.'
		($script:storageLabels.Persistent) = 'Site files and databases stay available until you delete the environment.'
	}
	Add-UiLine $list $hint
	$state.Descriptions += $hint
	$storage.Tag = $hint
	$storage.Add_SelectedIndexChanged({
		param( $sender )
		if ( $sender.SelectedIndex -lt 0 ) { return }
		$hint = $sender.Tag
		$sender.AccessibleDescription = $hint.Text = $hint.Tag[$sender.SelectedItem]
	})
	$storage.SelectedIndex = 0

	Complete-UiServiceDialog $dialog $layout $state ( New-UiButton 'Create' 'StartSession' )
	$update = {
		param( $sender, $eventArgs )
		Update-UiServiceChoices $sender.FindForm()
	}
	$name.Add_TextChanged( $update )
	foreach ( $key in $available ) {
		$state[$key].Add_CheckedChanged( $update )
	}
	Update-UiServiceChoices $dialog
}

function New-UiServicePurgeDialog ( [string[]] $Lines ) {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()
	$dialog.SuspendLayout()

	try {
		Initialize-UiHomeDialog $dialog 'Delete inactive environments'
		$layout = New-UiHomeDialogLayout
		$dialog.Controls.Add( $layout )
		$list      = New-UiSettingsList $layout
		$list.Name = 'InactiveSessions'
		$purpose   = New-UiLabel 'Permanently delete all site data in these stopped environments? Persistent environments are excluded.'
		$purpose.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 12 )
		Add-UiLine $list $purpose

		# Keep confirmation buttons reachable even with many environments.
		$targets                = [Windows.Forms.TextBox]::new()
		$targets.AccessibleName = 'Environments to delete'
		$targets.Multiline      = $true
		$targets.ReadOnly       = $true
		$targets.ScrollBars     = 'Vertical'
		$targets.Dock           = 'Top'
		$targets.Lines          = $Lines
		$targets.Margin         = [Windows.Forms.Padding]::Empty
		Add-UiLine $list ( [AgentsWSL.TextEditorFrame]::new( $targets, 10 ) )

		$state = @{
			List    = $list
			Targets = $targets
			Resized = $false
			Fitting = $false
		}
		$purge = New-UiButton "Delete ($($Lines.Count))" 'PurgeSessions'
		Complete-UiServiceDialog $dialog $layout $state $purge -DefaultCancel

		return $dialog
	} catch {
		$dialog.Dispose()
		throw
	}
}

function Confirm-UiServicePurge ( [string[]] $Lines ) {

	$dialog = New-UiServicePurgeDialog $Lines

	try {
		return $dialog.ShowDialog( $script:form ) -eq 'OK'
	} finally {
		$dialog.Dispose()
	}
}

function Get-UiServiceOptions ( $State ) {

	if ( -not ( Test-UiServiceWorkspace $State.Name.Text ) ) { return }

	$options = @{
		Workspace = $State.Name.Text.Trim()
		Workers   = [int] $State.Workers.SelectedItem
		Keep      = $State.Storage.SelectedItem -ceq $script:storageLabels.Persistent
		FastTests = $State.Storage.SelectedItem -ceq $script:storageLabels.FastTests
	}
	foreach ( $key in 'Http', 'Php', 'Mysql', 'Redis' ) {
		$options[$key] = $State[$key] -and $State[$key].Checked
	}
	if ( -not ( $options.Http -or $options.Php -or $options.Mysql -or $options.Redis ) ) { return }
	if ( $options.FastTests -and -not $options.Mysql ) { return }

	return $options
}

function Show-UiServiceDialog {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		Initialize-UiServiceDialog $dialog
		if ( $dialog.ShowDialog( $script:form ) -eq 'OK' ) {
			return Get-UiServiceOptions $dialog.Tag
		}
	} finally {
		$dialog.Dispose()
	}
}

function Get-UiServiceSite ( $Row ) {

	if ( $script:servicesView.ServersEnabled -and $Row -and $Row.State -ceq 'Running' -and $Row.Http -and ( Test-UiServiceUrl $Row.Url ) ) {
		return $Row.Url
	}
}

function Get-UiInactiveSessions {

	# A mixed or unknown state must never enter a batch purge.
	$stopped = [ordered] @{}
	$exclude = @{}

	foreach ( $item in $script:servicesView.List.Rows ) {
		$row = $item.Tag

		if ( $row.State -eq 'Stopped' -and -not $row.Keep ) {
			$stopped[$row.Session] = $row.Workspace
		} else {
			$exclude[$row.Session] = $true
		}
	}

	foreach ( $session in $exclude.Keys ) {
		$stopped.Remove( $session )
	}

	return $stopped
}

function Get-UiSelectedWorker {

	$list = $script:servicesView.List
	if ( $list.SelectedRows.Count ) { return $list.SelectedRows[0].Tag }
}

$script:serverToolNames = [ordered] @{
	mysql      = 'MySQL'
	php        = 'PHP'
	nginx      = 'nginx'
	redis      = 'Redis'
	phpmyadmin = 'phpMyAdmin'
}

function Get-UiServiceField ( $Row, [string] $Name ) {

	# Optional inventory fields can be absent until the guest is updated.
	if ( $Row -is [Collections.IDictionary] ) { return $Row[$Name] }
	if ( $Row -and $Row.PSObject.Properties[$Name] ) { return $Row.$Name }
}

function Test-UiServiceFastTests ( $Row ) {

	return [bool] ( Get-UiServiceField $Row 'FastTests' )
}

function Get-UiMissingToolsHint ( $Row ) {

	if ( -not $Row -or $Row.State -ne 'Stopped' ) { return }
	$missing = Get-UiServiceField $Row 'MissingTools'
	if ( $missing ) {
		$names = foreach ( $key in $missing ) { $script:serverToolNames[$key] }
		return "Install $( $names -join ', ' ) from Tools to start."
	}
}

function Update-UiServiceSelection {

	$view = $script:servicesView
	if ( $view.Updating ) { return }

	$row     = Get-UiSelectedWorker
	$ready   = $null -ne $row -and -not $view.Busy -and $row.State -ne 'Pending'
	$running = $ready -and $row.State -eq 'Running'
	$stopped = $ready -and $row.State -eq 'Stopped'
	$failed  = $ready -and $row.State -eq 'Failed'
	$fast    = Test-UiServiceFastTests $row
	$missing = Get-UiMissingToolsHint $row

	$view.Inspect.Enabled = $view.ServersEnabled -and $running -and $row.Mysql -and 'phpmyadmin' -in $view.Tools
	$view.Export.Enabled  = $running -and $row.Mysql
	$view.CopyUrl.Enabled = $running -and ( Get-UiServiceSite $row )
	$view.Copy.Enabled    = $ready -and $row.Site
	$view.Start.Enabled   = $view.ServersEnabled -and $stopped -and -not $missing
	$view.Stop.Enabled    = $running -or $failed
	$view.Keep.Enabled    = ( $running -or $stopped ) -and -not $fast

	$view.Purge.Enabled         = $stopped
	$view.PurgeInactive.Enabled = -not $view.Busy -and $view.Inactive.Count -gt 0
	$view.Delete.Enabled        = $stopped -or $view.PurgeInactive.Enabled

	# The database profile is fixed at creation. Only regular environments
	# allow a retention change. Never offer a fast profile as a conversion.
	if ( $fast -and $view.Keep.Items.Count -ne 1 ) {
		$view.Keep.Items.Clear()
		[void] $view.Keep.Items.Add( $script:storageLabels.FastTests )
	} elseif ( -not $fast -and $view.Keep.Items.Count -ne 2 ) {
		$view.Keep.Items.Clear()
		$view.Keep.Items.AddRange( [object[]] @( $script:storageLabels.Temporary, $script:storageLabels.Persistent ) )
	}
	$view.Keep.SelectedIndex = if ( -not $row ) { -1 } elseif ( $fast -or -not $row.Keep ) { 0 } else { 1 }

	$view.Path.Text     = if ( $row ) { $row.Site } else { '' }
	$view.Database.Text = if ( -not $row ) { '' } elseif ( $row.Mysql ) { $row.Database } else { 'None' }
	$view.Detail.Text   = if ( $row -and $row.State -eq 'Pending' ) {
		'Waiting for the environment change to finish.'
	} elseif ( $row -and $row.State -eq 'Failed' ) {
		'Stop before restarting or deleting.'
	} elseif ( $missing ) {
		$missing
	} elseif ( $row ) {
		$services = @(
			if ( $row.Mysql ) { 'MySQL' }
			if ( $row.Php )   { 'PHP' }
			if ( $row.Http )  { 'nginx' }
			if ( $row.Redis ) { 'Redis' }
		)
		"$( $services -join ', ' )   /   $($row.Session)"
	} else { '' }

	$view.Storage.Text = if ( -not $row ) {
		''
	} elseif ( $fast ) {
		$view.Storage.Tag.FastTests
	} elseif ( $row.Keep ) {
		$view.Storage.Tag.Persistent
	} elseif ( $row.State -eq 'Stopped' ) {
		$view.Storage.Tag.Stopped
	} else {
		$view.Storage.Tag.Temporary
	}
	$view.Keep.AccessibleDescription = $view.Storage.Text

	foreach ( $label in $view.Path, $view.Database, $view.Detail, $view.Storage ) {
		$label.AccessibleName = $label.Text
	}
}

function Set-UiServiceRows ( [object[]] $Rows, [string] $SelectSession ) {

	$view = $script:servicesView
	$list = $view.List

	# Preserve identity across a reordered inventory. Never transfer a vanished
	# selection to another environment, especially when enabling destructive actions.
	$selected = Get-UiSelectedWorker
	$initial  = $list.Rows.Count -eq 0
	$first    = $list.CaptureScrollPosition()
	$top      = if ( $first -ge 0 -and $first -lt $list.Rows.Count ) { $list.Rows[$first].Tag }
	$column   = if ( $list.CurrentCell ) { $list.CurrentCell.ColumnIndex } else { 0 }
	$target   = $null
	$sessions = @{}
	$index    = 0
	$list.SuspendLayout()

	try {
		foreach ( $row in $Rows ) {
			$sessions[$row.Session] = $true
			if ( $index -ge $list.Rows.Count ) { [void] $list.Rows.Add() }

			$item = $list.Rows[$index]
			$item.Tag = $row
			$item.Cells['Workspace'].Value = $row.Workspace
			$item.Cells['Session'].Value   = $row.Session.Substring( 0, [Math]::Min( 8, $row.Session.Length ) )
			$item.Cells['Session'].ToolTipText = $row.Session
			$item.Cells['Worker'].Value    = $row.Worker
			$item.Cells['Tables'].Value    = if ( $row.Mysql -and $null -ne $row.Tables ) { $row.Tables } else { '-' }
			$item.Cells['Size'].Value      = if ( $row.Mysql -and $null -ne $row.Bytes ) { Format-UiDownloadSize $row.Bytes } else { '-' }
			$item.Cells['State'].Value     = $row.State
			$item.Cells['State'].ToolTipText = Get-UiMissingToolsHint $row
			$url = Get-UiServiceSite $row
			$site = if ( $url ) { $url } elseif ( -not $row.Http ) { 'Off' } elseif ( $row.State -eq 'Pending' ) {
				'Pending'
			} elseif ( $row.State -eq 'Stopped' ) {
				'Stopped'
			} else { 'Unavailable' }
			$list.SetSite( $item, $site, [bool] $url )

			if ( $SelectSession ) {
				if ( $row.Session -ceq $SelectSession -and $row.Worker -eq 1 ) { $target = $item }
			} elseif ( ( $initial -and $index -eq 0 ) -or ( $selected -and
				$row.Session -ceq $selected.Session -and $row.Worker -eq $selected.Worker ) ) {
				$target = $item
			}

			if ( $top -and $row.Session -ceq $top.Session -and $row.Worker -eq $top.Worker ) { $first = $index }
			++$index
		}

		while ( $list.Rows.Count -gt $index ) {
			$list.Rows.RemoveAt( $list.Rows.Count - 1 )
		}

		if ( $target ) {
			if ( $SelectSession -or -not $list.Columns[$column].Visible ) { $column = 0 }
			$list.CurrentCell = $target.Cells[$column]
			$target.Selected = $true
		} else {
			$list.CurrentCell = $null
			$list.ClearSelection()
		}
	} finally {
		$list.ResumeLayout( $true )
	}

	if ( -not $SelectSession ) { $list.RestoreScrollPosition( $first ) }

	$view.Inactive = Get-UiInactiveSessions
	$view.Summary  = if ( $index ) {
		$count = if ( $sessions.Count -eq 1 ) { '1 environment' } else { "$($sessions.Count) environments" }
		$sites = if ( $index -eq 1 ) { '1 site' } else { "$index sites" }
		"$count, $sites"
	} else { 'No environments' }
}

function Get-UiServerToolUsage {

	# Snapshot whole environments, even when several sites use the same tool.
	$usage = @{}
	foreach ( $key in $script:serverToolNames.Keys ) {
		$usage[$key] = [ordered] @{}
	}
	foreach ( $item in $script:servicesView.List.Rows ) {
		$row = $item.Tag
		if ( $row.State -ne 'Running' ) { continue }

		if ( $row.Mysql ) { $usage.mysql[$row.Session] = $row.Workspace }
		if ( $row.Php )   { $usage.php[$row.Session] = $row.Workspace }
		if ( $row.Http )  { $usage.nginx[$row.Session] = $row.Workspace }
		if ( $row.Redis ) { $usage.redis[$row.Session] = $row.Workspace }
		if ( Get-UiServiceField $row 'Inspector' ) { $usage.phpmyadmin[$row.Session] = $row.Workspace }
	}
	return $usage
}

function Update-UiServerTools ( $State, [string] $Changed ) {

	if ( $State.Updating ) { return }
	$State.Updating = $true

	try {
		# Unchecking a dependency removes the inspector too. Undo this only when
		# the inspector was installed and the user didn't remove it explicitly.
		$inspector = $State.Choices.phpmyadmin
		$dependencies = 'mysql', 'php', 'nginx'
		if ( $Changed -eq 'phpmyadmin' ) {
			$State.AutoRemove = $false
		} elseif ( $Changed -in $dependencies ) {
			if ( $inspector.Checked -and -not $State.Choices[$Changed].Checked ) {
				$State.AutoRemove = 'phpmyadmin' -in $State.Installed
				$inspector.Checked = $false
			} elseif ( $State.AutoRemove -and -not ( $dependencies | Where-Object { -not $State.Choices[$_].Checked } ) ) {
				$State.AutoRemove = $false
				$inspector.Checked = $true
			}
		}

		# Undo only the additions made for a new inspector.
		foreach ( $key in $dependencies ) {
			$box = $State.Choices[$key]
			if ( $State.LockInstalled -and $key -in $State.Installed ) { continue }
			if ( $inspector.Checked -and -not $box.Checked ) {
				if ( $key -notin $State.Installed ) { [void] $State.Required.Add( $key ) }
				$box.Checked = $true
			} elseif ( -not $inspector.Checked -and $State.Required.Remove( $key ) ) {
				$box.Checked = $false
			}
		}

		$State.Selected = @()
		$State.Remove   = @()
		$State.Stop     = [ordered] @{}
		$State.Close    = [ordered] @{}
		foreach ( $key in $State.Choices.Keys ) {
			if ( $State.Choices[$key].Checked ) {
				$State.Selected += $key
			} elseif ( $key -in $State.Installed ) {
				$State.Remove += $key
				$targets = if ( $key -eq 'phpmyadmin' ) { $State.Close } else { $State.Stop }
				foreach ( $id in $State.Usage[$key].Keys ) {
					$targets[$id] = $State.Usage[$key][$id]
				}
			}
		}

		# Stopping an environment already closes its database inspectors.
		foreach ( $id in $State.Stop.Keys ) { $State.Close.Remove( $id ) }
		$State.Apply.Enabled = $State.LockInstalled -or $State.Remove.Count -gt 0 -or
			$State.Selected.Count -ne $State.Installed.Count
		$State.Apply.Text = if ( $State.Repair ) {
			'Repair'
		} elseif ( $State.Update ) {
			'Update'
		} elseif ( $State.Stop.Count ) {
			'Stop and remove...'
		} elseif ( $State.Close.Count ) {
			'Close and remove...'
		} elseif ( $State.AutoRemove ) {
			'Apply...'
		} elseif ( $State.Installed.Count ) {
			'Apply'
		} else { 'Install' }
		$State.Apply.AccessibleName = $State.Apply.Text
	} finally {
		$State.Updating = $false
	}
}

function Initialize-UiServerToolsDialog ( $Dialog, [string[]] $Installed, [bool] $Update, [bool] $Repair = $false ) {

	$Dialog.SuspendLayout()
	Initialize-UiHomeDialog $Dialog 'Server tools'
	$layout = New-UiHomeDialogLayout
	$Dialog.Controls.Add( $layout )
	$list = New-UiSettingsList $layout
	$intro = New-UiLabel $( if ( $Repair ) {
		'Repair the damaged tools first. You can add tools now and remove them after the repair.'
	} elseif ( $Update ) {
		'Update installed tools first. You can add tools now and remove them after the update.'
	} elseif ( $Installed.Count ) {
		'Check tools to install them or uncheck them to remove them. Removing a service stops the environments using it and keeps their files and databases.'
	} else {
		'Choose tools to install in agents. Start services separately.'
	} )
	$intro.Dock   = 'Top'
	$intro.Margin = [Windows.Forms.Padding]::Empty
	Add-UiLine $list $intro

	$hints = @{
		mysql      = 'Give each site a separate database and login.'
		php        = 'Run scripts with agents-php and websites with PHP-FPM.'
		nginx      = 'Preview sites in your browser. Add PHP for dynamic pages.'
		redis      = 'Test object caching with a private cache per site.'
		phpmyadmin = 'Browse databases. Removing MySQL, PHP or nginx also removes phpMyAdmin.'
	}
	$state = @{
		List          = $list
		Installed     = $Installed
		Update        = $Update
		Repair        = $Repair
		LockInstalled = $Update -or $Repair
		AutoRemove    = $false
		Updating      = $false
		Usage         = Get-UiServerToolUsage
		Choices       = [ordered] @{}
		Required      = [Collections.Generic.HashSet[string]]::new()
		Apply         = New-UiButton 'Install' 'ConfirmServerTools'
		Descriptions  = @( $intro )
		Resized       = $false
		Fitting       = $false
	}

	foreach ( $key in $script:serverToolNames.Keys ) {
		$box = [AgentsWSL.ThemeCheckBox]::new()
		$box.Name = "Tool_$key"
		$box.Tag = $key
		$box.Checked = $key -in $Installed
		$box.Enabled = -not ( $state.LockInstalled -and $box.Checked )
		$box.Text = $script:serverToolNames[$key]
		if ( $state.Usage[$key].Count ) {
			$box.Text += ' (in use)'
			$names = $state.Usage[$key].Values -join ', '
			$hints[$key] += if ( $key -eq 'phpmyadmin' ) {
				" Removing it closes only the inspectors for $names."
			} else { " In use by $names." }
		} elseif ( $box.Checked ) {
			$box.Text += ' (installed)'
		}
		$box.AutoSize = $true
		$box.Margin = [Windows.Forms.Padding]::new( 0, 14, 0, 3 )
		$box.AccessibleName = $box.Text
		$box.AccessibleDescription = $hints[$key]
		Add-UiLine $list $box
		$hint = New-UiLabel $box.AccessibleDescription
		$hint.Dock   = 'Top'
		$hint.Margin = [Windows.Forms.Padding]::new( 16, 0, 0, 0 )
		Add-UiLine $list $hint
		$state.Choices[$key] = $box
		$state.Descriptions += $hint
		$box.Add_CheckedChanged({ param( $sender ) Update-UiServerTools $sender.FindForm().Tag $sender.Tag })
	}

	Update-UiServerTools $state
	Complete-UiServiceDialog $Dialog $layout $state $state.Apply -DefaultCancel
}

function Get-UiServerToolOptions ( $State ) {

	if ( -not $State.Apply.Enabled -or ( $State.LockInstalled -and $State.Remove.Count ) ) { return }
	if ( $State.AutoRemove -or $State.Stop.Count -or $State.Close.Count ) {
		$tools = foreach ( $key in $State.Remove ) { $script:serverToolNames[$key] }
		$lines = @( "Remove $( $tools -join ', ' )?" )
		if ( $State.AutoRemove ) {
			$lines += '', 'phpMyAdmin needs MySQL, PHP and nginx.'
		}
		if ( $State.Stop.Count ) {
			$lines += '', 'Stop all sites in these environments and keep their files and databases.'
			foreach ( $id in $State.Stop.Keys ) { $lines += "$($State.Stop[$id]) ($id)" }
		}
		if ( $State.Close.Count ) {
			$lines += '', 'Close only the database inspectors here. These sites keep running.'
			foreach ( $id in $State.Close.Keys ) { $lines += "$($State.Close[$id]) ($id)" }
		}
		if ( -not ( Confirm-UiAction ( $lines -join [Environment]::NewLine ) 'Remove server tools' ) ) { return }
	}
	$options = @{
		Tools    = [string[]] $State.Selected
		Remove   = [string[]] $State.Remove
		Affected = [string[]] ( @( $State.Stop.Keys ) + @( $State.Close.Keys ) )
	}
	if ( $State.LockInstalled ) { $options.Maintenance = $true }
	return $options
}

function Show-UiServerToolsDialog ( [string[]] $Installed, [bool] $Update, [bool] $Repair ) {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()
	try {
		Initialize-UiServerToolsDialog $dialog $Installed $Update $Repair
		if ( $dialog.ShowDialog( $script:form ) -eq 'OK' ) {
			return Get-UiServerToolOptions $dialog.Tag
		}
	} finally {
		$dialog.Dispose()
	}
}

function Set-UiServicesView {
	param(
		[object[]] $Rows, [string] $Message, [switch] $Busy, [switch] $NeedsInstall,
		[string] $SelectSession, [switch] $Unavailable, [switch] $Warning,
		[string[]] $Tools, [switch] $NeedsUpdate, [switch] $NeedsRepair, [bool] $ServersEnabled
	)

	$view = $script:servicesView
	if ( -not $view -or $view.Page.IsDisposed ) { return }
	$view.Busy     = $Busy.IsPresent
	$view.Updating = $true
	$view.Page.SuspendLayout()

	try {
		# A failed or offline refresh cannot leave a previous site's address live.
		if ( $PSBoundParameters.ContainsKey( 'Rows' ) -or $NeedsInstall -or $NeedsUpdate -or $NeedsRepair -or $Unavailable ) {
			if ( $PSBoundParameters.ContainsKey( 'ServersEnabled' ) ) { $view.ServersEnabled = $ServersEnabled }
			$view.Ready        = -not $Unavailable
			$view.NeedsUpdate  = $NeedsUpdate.IsPresent
			$view.NeedsRepair  = $NeedsRepair.IsPresent
			if ( $PSBoundParameters.ContainsKey( 'Tools' ) ) { $view.Tools = $Tools }
			$view.NeedsInstall = $NeedsInstall -or $NeedsUpdate -or $NeedsRepair -or -not $view.Tools
			Set-UiServiceRows $Rows $SelectSession
		}

		$view.Create.Enabled  = $view.ServersEnabled -and $view.Ready -and -not $Busy -and -not $view.NeedsInstall
		$view.Install.Enabled = -not $Busy -and $view.Ready
		$view.Refresh.Enabled = -not $Busy
		$view.Status.Text     = if ( -not $view.Ready ) {
			'Environments'
		} elseif ( $view.NeedsRepair ) {
			'Tools need repair'
		} elseif ( $view.NeedsUpdate ) {
			'Tool update available'
		} elseif ( $view.NeedsInstall -and -not $view.List.Rows.Count ) {
			'No tools installed'
		} else { $view.Summary }
		$view.Status.AccessibleName = $view.Status.Text
		Update-UiServerSwitch
		$script:serviceStatusText = $Message
		$script:serviceStatusKind = if ( $Busy ) { 'Busy' } elseif ( $Warning ) { 'Warning' } else { 'Info' }
	} finally {
		$view.Page.ResumeLayout( $true )
		$view.Updating = $false
	}
	Update-UiServiceSelection
	Update-UiHomeStatus
}

function Invoke-UiServiceAction ( [string] $Action ) {

	$view = $script:servicesView
	if ( $view.Busy -or ( $Action -ne 'Preview' -and -not $view[$Action].Enabled ) ) { return }
	if ( -not $view.ServersEnabled -and $Action -in 'Create', 'Start', 'Inspect', 'Preview' ) { return }
	$options = @{}

	try {
		switch ( $Action ) {
			'Create' {
				$options = Show-UiServiceDialog
				if ( -not $options ) { return }
			}
			'Availability' {
				if ( $view.ServersEnabled ) {
					$message = 'Stop all running environments in every workspace? Site files and databases will be saved.'
					foreach ( $item in $view.List.Rows ) {
						if ( $item.Tag.State -eq 'Stopped' ) { continue }
						if ( -not ( Confirm-UiAction $message 'Disable servers' ) ) { return }
						break
					}
					$Action = 'Disable'
				} else {
					$Action = 'Enable'
				}
			}
			'Refresh' {}
			'Install' {
				$options = Show-UiServerToolsDialog $view.Tools $view.NeedsUpdate $view.NeedsRepair
				if ( -not $options ) { return }
			}
			'PurgeInactive' {
				$ids = [string[]] $view.Inactive.Keys
				if ( -not $ids.Count ) { return }
				$lines = foreach ( $id in $ids ) {
					"$($view.Inactive[$id])   ($id)"
				}

				if ( -not ( Confirm-UiServicePurge $lines ) ) { return }
				$options.SessionIds = $ids
			}
			default {
				$row = Get-UiSelectedWorker
				if ( -not $row ) { return }
				$options = @{ Session = $row.Session; Worker = $row.Worker }
				$target  = "$($row.Workspace) ($($row.Session))"

				switch ( $Action ) {
					'Preview' {
						if ( -not ( Get-UiServiceSite $row ) ) { return }
					}
					'CopyUrl' {
						$url = Get-UiServiceSite $row
						if ( $url ) {
							Set-AgentClipboard $url
							if ( $script:statusRow ) { $script:statusRow.ShowCopyFeedback( 'Copied the site URL' ) }
						}
						return
					}
					'Stop' {
						$message = "Stop all sites in $($target)? Their files and databases will be saved."
						if ( -not ( Confirm-UiAction $message 'Stop environment' ) ) { return }
					}
					'Purge' {
						$message = "Permanently delete all site data in $($target)?"
						if ( -not ( Confirm-UiAction $message 'Delete environment' ) ) { return }
					}
					'Keep' {
						if ( $view.Updating -or ( Test-UiServiceFastTests $row ) -or $view.Keep.SelectedIndex -lt 0 ) { return }
						$options.Keep = $view.Keep.SelectedItem -ceq $script:storageLabels.Persistent
						if ( $options.Keep -eq $row.Keep ) { return }
						# Leave the confirmed value visible until the guest acknowledges this change.
						$view.Keep.SelectedIndex = [int] $row.Keep
					}
					'Copy' {
						Set-AgentClipboard $row.Site
						if ( $script:statusRow ) { $script:statusRow.ShowCopyFeedback( 'Copied the site path' ) }
						return
					}
				}
			}
		}

		if ( -not $view.Busy ) { Start-UiServiceAction $Action $options }
	} catch {
		Show-UiError $_.Exception.Message -Failure $_ -Operation "Servers $Action"
	}
}

function Register-UiServiceDeleteMenu ( $Button ) {

	$view = $script:servicesView
	$menu = [Windows.Forms.ContextMenuStrip]::new()
	$menu.AccessibleName   = $Button.AccessibleName = 'Delete environments'
	$menu.ShowImageMargin  = $false
	$Button.AccessibleRole = 'ButtonMenu'

	$view.Purge         = $menu.Items.Add( 'Delete &selected environment...' )
	$view.PurgeInactive = $menu.Items.Add( 'Delete &inactive environments...' )
	$view.Purge.Add_Click({ Invoke-UiServiceAction 'Purge' })
	$view.PurgeInactive.Add_Click({ Invoke-UiServiceAction 'PurgeInactive' })
	$menu.Add_Opening({
		param( $sender, $eventArgs )
		[AgentsWSL.AppTheme]::ApplyMenu( $sender, ( ( Get-UiThemeMode ) -eq 'Dark' ) )
	})
	Register-UiButtonMenu $Button $menu
}

function Add-UiServiceButton ( $Bar, [string] $Key, [string] $Caption, [string] $Help, [int] $Column, [int] $Row ) {

	$button = New-UiButton $Caption "Service$Key"
	Set-UiSettingHelp $button $Help
	if ( $Key -eq 'Delete' ) {
		Register-UiServiceDeleteMenu $button
	} else {
		$button.Tag = $Key
		$button.Add_Click({ param( $sender, $eventArgs ) Invoke-UiServiceAction $sender.Tag })
	}

	if ( $Bar -is [Windows.Forms.TableLayoutPanel] ) {
		$button.MinimumSize = [Drawing.Size]::new( 96, 0 )
		$button.Anchor      = 'Left, Right'
		$Bar.Controls.Add( $button, $Column, $Row )
	} else {
		$Bar.Controls.Add( $button )
	}
	$script:servicesView[$Key] = $button
}

function New-UiServiceLine {

	$label              = New-UiLabel ''
	$label.AutoSize     = $false
	$label.AutoEllipsis = $true
	$label.Dock         = 'Fill'
	$label.TextAlign    = 'MiddleLeft'
	$label.Height       = $script:servicesView.Page.Font.Height + 4
	$label.Add_FontChanged({ param( $sender, $eventArgs ) $sender.Height = $sender.Font.Height + 4 })

	return $label
}

function Add-UiServiceDetail ( [string] $Label, [string] $Field, [int] $Row ) {

	$view              = $script:servicesView
	$caption           = New-UiLabel $Label
	$caption.Dock      = 'Fill'
	$caption.TextAlign = 'MiddleLeft'

	# Keep the column gap on the captions. Wrapped and single-line values
	# can be scaled a different number of times during the first layout.
	$caption.Margin = [Windows.Forms.Padding]::new( 3, 0, 6, 0 )
	$value          = if ( $Field -eq 'Storage' ) { New-UiLabel '' } else { New-UiServiceLine }
	$value.Margin   = [Windows.Forms.Padding]::Empty
	$view.Details.Controls.Add( $caption, 0, $Row )
	$view.Details.Controls.Add( $value, 1, $Row )
	if ( $Field -ne 'Detail' ) { $view.Details.SetColumnSpan( $value, 2 ) }
	$view[$Field] = $value
}

function Initialize-UiServiceGuide ( $Dialog ) {

	$Dialog.SuspendLayout()
	Initialize-UiHomeDialog $Dialog 'How to use with agents'
	$layout = New-UiHomeDialogLayout
	$Dialog.Controls.Add( $layout )
	$list = New-UiSettingsList $layout

	$heading        = [AgentsWSL.SectionHeading]::new()
	$heading.Text   = 'Run local development servers'
	$heading.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 6 )
	Add-UiLine $list $heading
	$intro = New-UiLabel (
		'An environment groups up to eight sites in WSL. They start and stop together. ' +
		'Each site has its own folder and, if you use MySQL, its own database.'
	)
	$intro.Dock   = 'Top'
	$intro.Margin = [Windows.Forms.Padding]::Empty
	Add-UiLine $list $intro

	$tools = New-UiLabel 'In Tools, install nginx for static sites. Add PHP and MySQL for WordPress.'
	$tools.Dock   = 'Top'
	$tools.Margin = [Windows.Forms.Padding]::new( 0, 12, 0, 0 )
	Add-UiLine $list $tools

	$heading        = [AgentsWSL.SectionHeading]::new()
	$heading.Text   = 'Ask your agent'
	$heading.Margin = [Windows.Forms.Padding]::new( 0, 24, 0, 6 )
	Add-UiLine $list $heading
	$how = New-UiLabel 'Choose + Create environment yourself or ask an agent in WSL to set one up for you.'
	$how.Dock   = 'Top'
	$how.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 10 )
	Add-UiLine $list $how

	$example                = [Windows.Forms.TextBox]::new()
	$example.AccessibleName = 'Example prompt'
	$example.Multiline      = $true
	$example.ReadOnly       = $true
	$example.WordWrap       = $true
	$example.Dock           = 'Top'
	$example.Margin         = [Windows.Forms.Padding]::Empty
	$example.Text = (
		'Create two local WordPress sites with AgentSubSystem. Install my current project on one ' +
		'and the previous release on the other. Leave both running and send me the preview URLs.'
	)
	$frame           = [AgentsWSL.TextEditorFrame]::new( $example, 2 )
	$frame.FitToText = $true
	Add-UiLine $list $frame

	$next = New-UiLabel (
		'Back on Servers, refresh the list and open a link under Preview. ' +
		'If you installed phpMyAdmin, select a site and choose Inspect to browse its database.'
	)
	$next.Dock   = 'Top'
	$next.Margin = [Windows.Forms.Padding]::new( 0, 12, 0, 0 )
	Add-UiLine $list $next

	$state = @{ List = $list; Example = $example; Resized = $false; Fitting = $false }
	Complete-UiServiceDialog $Dialog $layout $state -Dismiss 'Close'
}

function Show-UiServiceGuide {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()

	try {
		Initialize-UiServiceGuide $dialog
		[void] $dialog.ShowDialog( $script:form )
	} finally {
		$dialog.Dispose()
	}
}

function New-UiServiceToolbar {

	$view = $script:servicesView
	$bar = $view.Toolbar = New-UiCommandToolbar 'ServerToolbar'
	$bar.SuspendLayout()

	$actions = $view.Actions = New-UiLine
	$actions.Margin = [Windows.Forms.Padding]::Empty
	Add-UiServiceButton $actions 'Create' '+ Create environment' 'Create an environment with up to eight sites.'
	$bar.Controls.Add( $actions, 0, 0 )

	$tools = New-UiLine
	$tools.Margin       = [Windows.Forms.Padding]::Empty
	$tools.WrapContents = $false
	Add-UiServiceButton $tools 'Install' 'Tools...' 'Install, remove, update or repair server tools in WSL.'
	$refresh = $view.Refresh = [AgentsWSL.ToolbarButton]::new( $view.Create, 'Refresh', 'Refresh environments' )
	$refresh.Name = 'ServiceRefresh'
	$refresh.Add_Click({ Invoke-UiServiceAction 'Refresh' })
	$tools.Controls.Add( $refresh )
	$bar.Controls.Add( $tools, 1, 0 )

	$guide = $view.Guide = [AgentsWSL.ToolbarButton]::new( $view.Create, 'Help', 'How to use with agents' )
	$guide.Name = 'ServerAgentGuide'
	$guide.Add_Click({ Show-UiServiceGuide })
	$bar.Controls.Add( $guide, 2, 0 )

	$toggle                = $view.Availability = [AgentsWSL.ThemeToggle]::new()
	$toggle.Name           = 'ServerAvailability'
	$toggle.Text           = 'Enable servers'
	$toggle.AccessibleName = $toggle.Text
	$toggle.AutoCheck      = $false
	$toggle.Anchor         = 'Right'
	$toggle.Margin         = [Windows.Forms.Padding]::new( 14, 3, 0, 3 )
	Set-UiSettingHelp $toggle 'Turning this off stops all managed environments. Files and databases are saved. Other programs can still run their own servers.'
	$toggle.Add_Click({ Invoke-UiServiceAction 'Availability' })
	$bar.Controls.Add( $toggle, 3, 0 )

	$bar.ResumeLayout( $true )
	return $bar
}

function Update-UiServerSwitch {

	$view   = $script:servicesView
	$toggle = $view.Availability
	$hint   = $view.PolicyHint
	# Only display a change after the managed distro confirms it.
	$toggle.Checked = $view.Ready -and $view.ServersEnabled
	$toggle.Enabled = $view.Ready -and -not ( $view.Busy -or $view.NeedsUpdate -or $view.NeedsRepair )
	$hint.Text = if ( -not $view.Ready ) {
		if ( $view.Busy -or $script:servicePageActive -and $script:serviceMonitor -and
			-not $script:serviceMonitor.Channel.Stop.IsCancellationRequested ) { $hint.Tag.Loading } else { $hint.Tag.Offline }
	} elseif ( $view.NeedsUpdate -or $view.NeedsRepair ) {
		$hint.Tag.Update
	} elseif ( -not $view.ServersEnabled ) {
		$hint.Tag.Off
	} elseif ( -not $view.Tools ) {
		$hint.Tag.Empty
	} else {
		$hint.Tag.On
	}
	$hint.AccessibleName = $hint.Text
}

function New-UiServiceHeader {

	$view               = $script:servicesView
	$header             = $view.Header = [Windows.Forms.TableLayoutPanel]::new()
	$header.AutoSize    = $true
	$header.Dock        = 'Fill'
	$header.ColumnCount = 2
	$header.RowCount    = 1
	[void] $header.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
	[void] $header.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	$view.Status           = New-UiLabel 'Environments'
	$view.Status.Dock      = 'Fill'
	$view.Status.TextAlign = 'MiddleLeft'

	# Reserve the count column before the first check so the hint never
	# rewraps when a short status becomes an environment and site count.
	$fitCount = {
		param( $sender )
		$width = [Windows.Forms.TextRenderer]::MeasureText( '888 environments, 888 sites', $sender.Font ).Width
		$sender.MinimumSize = [Drawing.Size]::new( $width, 0 )
	}
	$view.Status.Add_FontChanged( $fitCount )
	& $fitCount $view.Status
	$header.Controls.Add( $view.Status, 0, 0 )

	$hint           = $view.PolicyHint = New-UiLabel ''
	$hint.Dock      = 'Fill'
	$hint.TextAlign = 'MiddleLeft'
	$hint.Margin    = [Windows.Forms.Padding]::new( 16, 3, 8, 3 )
	Initialize-UiServiceHint $hint @{
		Offline = 'Refresh to check server availability.'
		Loading = 'Checking server settings...'
		Update  = 'Open Tools to update or repair your installation.'
		Off     = 'Servers are off for all workspaces. Site data is saved.'
		Empty   = 'Choose Tools to install the services your agent needs.'
		On      = 'Agents can create servers on demand in any workspace.'
	}
	$header.Controls.Add( $hint, 1, 0 )

	return $header
}

function New-UiServicesPage ( $Page ) {

	$view = $script:servicesView = @{
		ServersEnabled = $true
		Page           = $Page
		Ready          = $false
		Busy           = $false
		Updating       = $true
		FitPending     = $false
		NeedsInstall   = $false
		NeedsUpdate    = $false
		NeedsRepair    = $false
		Tools          = @()
		Inactive       = @{}
		Summary        = ''
	}

	Add-UiLine $Page ( New-UiServiceToolbar )
	Add-UiLine $Page ( New-UiServiceHeader )

	$list      = $view.List = [AgentsWSL.ServiceGrid]::new()
	$list.Name = 'ServiceWorkers'
	foreach ( $name in 'Tables', 'Size' ) {
		$list.Columns[$name].ToolTipText = 'Last reported database totals. Choose Refresh to update.'
	}
	$list.Add_SelectionChanged({ Update-UiServiceSelection })
	$list.Add_CellContentClick({
		param( $sender, $eventArgs )
		if ( $eventArgs.RowIndex -lt 0 -or $eventArgs.ColumnIndex -ne $sender.Columns['Site'].Index ) { return }
		$cell = $sender.Rows[$eventArgs.RowIndex].Cells['Site']
		if ( $cell -isnot [Windows.Forms.DataGridViewLinkCell] ) { return }
		$sender.CurrentCell = $cell
		Invoke-UiServiceAction 'Preview'
	})
	Add-UiLine $Page $list -Fill

	$details             = $view.Details = [Windows.Forms.TableLayoutPanel]::new()
	$details.ColumnCount = 5
	$details.RowCount    = 4
	$details.AutoSize    = $true
	$details.Dock        = 'Fill'
	$details.Margin      = [Windows.Forms.Padding]::new( 3, 10, 3, 4 )
	[void] $details.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
	[void] $details.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )

	# Match the spacing of the button rows even when the selector is
	# shorter. AutoSize still accommodates a wrapped storage explanation.
	foreach ( $row in 0..3 ) {
		[void] $details.RowStyles.Add( [Windows.Forms.RowStyle]::new( 'Percent', 25 ) )
	}

	# Share action columns so the buttons line up at every scale. The
	# environment row has a third command to the left of the other pairs.
	foreach ( $column in 2..4 ) {
		[void] $details.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
	}
	Add-UiServiceDetail 'Site' 'Path' 0
	Add-UiServiceButton $details 'Copy' 'Copy path' 'Copy the Linux path to this site folder.' 3 0
	Add-UiServiceButton $details 'CopyUrl' 'Copy URL' 'Copy the local preview URL for this site.' 4 0

	Add-UiServiceDetail 'Database' 'Database' 1
	Add-UiServiceButton $details 'Inspect' 'Inspect...' 'Browse a running MySQL database with read-only access. Requires phpMyAdmin.' 3 1
	Add-UiServiceButton $details 'Export' 'Export...' 'Save this running database to a new SQL file.' 4 1

	Add-UiServiceDetail 'Environment' 'Detail' 2
	Add-UiServiceButton $details 'Start' 'Start' 'Start all sites in this environment.' 2 2
	Add-UiServiceButton $details 'Stop' 'Stop...' 'Stop all sites and keep their files and databases.' 3 2
	Add-UiServiceButton $details 'Delete' ( 'Delete  ' + [char] 0x25BC ) 'Review the selected environment or all inactive temporary environments before deletion.' 4 2

	Add-UiServiceDetail 'Storage' 'Storage' 3
	$view.Storage.Dock      = 'Fill'
	$view.Storage.TextAlign = 'MiddleLeft'
	Initialize-UiServiceHint $view.Storage @{
		Temporary  = 'Temporary data is deleted on finish or after 30 minutes idle.'
		FastTests  = 'Fast tests cannot be persistent. A crash can undo recent writes.'
		Persistent = 'Retained until you delete this environment.'
		Stopped    = 'Data is saved while stopped. Start resumes the idle timer.'
	}
	$view.Keep          = New-UiServiceStorage
	$view.Keep.AutoSize = $true
	$view.Keep.Anchor   = 'Left, Right'
	$view.Keep.Add_SelectionChangeCommitted({ Invoke-UiServiceAction 'Keep' })
	$details.Controls.Add( $view.Keep, 3, 3 )
	$details.SetColumnSpan( $view.Keep, 2 )
	Add-UiLine $Page $details

	# When the tab strip wraps, scroll the page instead of collapsing the
	# site list beneath its actions. Top docking lets the tab scroll.
	$tab             = $Page.Parent
	$Page.Dock       = 'Top'
	$Page.AutoScroll = $false
	$fit = {
		$page = $script:servicesView.Page
		$tab  = $page.Parent

		if ( $tab -and -not $page.IsDisposed ) {
			$height  = $tab.ClientSize.Height - $tab.Padding.Vertical
			$minimum = 5 * $page.Font.Height

			# Include the actual margins after monitor scaling and rounding.
			foreach ( $control in $page.Controls ) {
				if ( $control -ne $script:servicesView.List ) { $minimum += $control.Height }
				$minimum += $control.Margin.Vertical
			}
			$tab.AutoScroll = $height -lt $minimum
			$next           = [Math]::Max( $height, $minimum )

			if ( $page.Height -ne $next ) {
				$page.Height = $next

				# A scrolling table can change height inside its own layout pass.
				# Finish fitting once so the first selection cannot move the rows.
				if ( $height -lt $minimum -and $page.IsHandleCreated -and -not $script:servicesView.FitPending ) {
					$script:servicesView.FitPending = $true
					[void] $page.BeginInvoke( [Action]{
						$script:servicesView.FitPending = $false
						if ( -not $script:servicesView.Page.IsDisposed ) { $script:servicesView.Page.PerformLayout() }
					} )
				}
			}
		}
	}
	$view.Toolbar.Add_SizeChanged( $fit )
	$view.Header.Add_SizeChanged( $fit )
	$tab.Add_ClientSizeChanged( $fit )
	$Page.Add_SizeChanged( $fit )
	$details.Add_SizeChanged( $fit )
	$Page.Add_FontChanged( $fit )
	$Page.Add_VisibleChanged( $fit )
	& $fit

	Set-UiServicesView -Message 'Refresh to check for environments.'
}
