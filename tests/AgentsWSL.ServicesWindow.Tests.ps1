# Child controls only. Never open a browser, clipboard, WSL, modal or desktop window.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::SetUnhandledExceptionMode( 'ThrowException' )
[Windows.Forms.Application]::EnableVisualStyles()
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs', 'AgentsWSL.StatusRow.cs' ) {
	Join-Path $windows $file
})
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestMonitor.cs'
$sources += Join-Path $PSScriptRoot 'AgentsWSL.TestForm.cs'
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')

# Use a synthetic working area even on a small build runner.
$script:layout = ${function:Set-UiSettingsLayout}
function Set-UiSettingsLayout ( $Dialog, $WorkingArea ) {

	& $script:layout $Dialog ( [Drawing.Rectangle]::new( 0, 0, 3200, 2400 ) )
}

function Get-UiThemeMode { 'Dark' }
function Set-AgentClipboard ( $Path ) { $script:copied = $Path }
function Show-UiError ( $Message ) { throw $Message }
function Show-UiServerToolsDialog ( $Installed, $Update, $Repair ) {
	$script:observedUpdate = $Update
	$script:observedRepair = $Repair
	if ( $script:confirm ) { return @{ Tools = @( 'php' ) } }
}
function Show-UiServiceDialog { return $script:choice }
function Show-UiServiceGuide { $script:guideOpened = $true }
function Start-UiServiceAction ( $Action, $Options ) {
	$script:requests += @{ Action = $Action; Options = $Options }
}
function Start-UiBackgroundProcess { throw 'The off-screen server fixture cannot start processes.' }
function Confirm-UiAction ( $Message, $Title ) {
	$script:question = $Message
	return $script:confirm
}
function Confirm-UiServicePurge ( [string[]] $Lines ) {
	$script:question = $Lines -join [Environment]::NewLine
	return $script:confirm
}

function New-ServiceSample ( $Session, $Worker, $State, [switch] $Keep ) {
	return @{
		Session   = $Session
		Workspace = 'Example site'
		Worker    = $Worker
		State     = $State
		Database  = "example_$($Session)_$Worker"
		Tables    = 16
		Bytes     = 2MB
		Site      = "/srv/sites/$Session/$Worker"
		Mysql     = $true
		Php       = $true
		Redis     = $true
		Http      = $true
		Url       = if ( $State -eq 'Running' ) { "http://127.0.0.1:$( 40000 + $Worker )/" } else { '' }
		Keep      = $Keep.IsPresent
	}
}

function Assert-DisabledStorage ( $Box, [string] $Stage ) {

	if ( $Box.Enabled -or $Box.Focused ) { throw "Storage should be inactive during $Stage." }
	if ( $Box.FlatStyle -ne 'Flat' ) { return }

	# The native dark dropdown can leave a light rectangle inside our border.
	# Check the inset itself, away from the value and the arrow.
	$pixels = [Drawing.Bitmap]::new( $Box.Width, $Box.Height )
	try {
		$Box.DrawToBitmap( $pixels, $Box.ClientRectangle )
		$x = [int] ( $Box.Width / 2 )
		$y = [int] ( $Box.Height / 2 )
		if ( $pixels.GetPixel( $x, 0 ).ToArgb() -ne [AgentsWSL.AppTheme]::Border.ToArgb() -or
			$pixels.GetPixel( $x, 1 ).GetBrightness() -gt 0.4 -or $pixels.GetPixel( 1, $y ).GetBrightness() -gt 0.4 -or
			$pixels.GetPixel( $x, $Box.Height - 2 ).GetBrightness() -gt 0.4 ) {
			throw "Disabled Storage has a false focus outline during $Stage."
		}
	} finally {
		$pixels.Dispose()
	}
}

function Assert-ServiceLayout ( $View, [hashtable] $Bounds, [string] $Stage ) {

	# Record the first layout at this size. Check the actual controls, including
	# nested buttons, after WinForms finishes any deferred layout work.
	[Windows.Forms.Application]::DoEvents()
	$actions = 'Copy', 'CopyUrl', 'Inspect', 'Export', 'Start', 'Stop', 'Delete', 'Keep'
	$controls = 'Toolbar', 'Create', 'Install', 'Refresh', 'Guide', 'Availability', 'Header', 'Status', 'PolicyHint', 'List', 'Details'

	foreach ( $key in $controls + $actions ) {
		$control = $View[$key]
		if ( -not $control.Visible -or $control.Width -le 0 -or $control.Height -le 0 ) {
			throw "$key was hidden during $Stage."
		}
		$area = $View.Page.RectangleToClient( $control.Parent.RectangleToScreen( $control.Bounds ) )
		if ( $Bounds.ContainsKey( $key ) -and $Bounds[$key] -ne $area ) {
			throw "$key moved during $Stage from $($Bounds[$key]) to $area."
		}
		$Bounds[$key] = $area
	}

	# Text and actions in each row share a vertical center, with the
	# storage selector aligned to the paired actions above it.
	$grid    = $View.Details
	$heights = $grid.GetRowHeights()

	foreach ( $row in 0..3 ) {
		$caption = $grid.GetControlFromPosition( 0, $row )
		$value   = $grid.GetControlFromPosition( 1, $row )
		$action  = $grid.GetControlFromPosition( 3, $row )

		if ( [Math]::Abs( $heights[$row] - $heights[0] ) -gt 1 ) {
			throw "Uneven detail row spacing during $Stage. Heights $heights."
		}

		if ( $caption.TextAlign -ne 'MiddleLeft' -or $value.TextAlign -ne 'MiddleLeft' -or
			$caption.Left -ne $grid.GetControlFromPosition( 0, 0 ).Left -or $value.Left -ne $View.Path.Left -or
			$caption.Top -ne $value.Top -or $caption.Height -ne $value.Height -or
			[Math]::Abs( ( $value.Top + $value.Bottom ) - ( $action.Top + $action.Bottom ) ) -gt 2 ) {
			throw "Misaligned details at row $row during $Stage. $($caption.Bounds) $($value.Bounds) $($action.Bounds)"
		}
		if ( $action.Left -ne $View.Keep.Left -or $grid.GetControlFromPosition( 4, $row ).Right -ne $View.Keep.Right ) {
			throw "Action columns diverged at row $row during $Stage."
		}
	}

	if ( $View.Busy -or -not $View.List.Rows.Count ) {
		Assert-DisabledStorage $View.Keep $Stage
		if ( -not $View.List.Rows.Count -and $View.Keep.SelectedIndex -ne -1 ) {
			throw "Storage retained a selection during $Stage."
		}
		foreach ( $key in $actions + @( 'Purge', 'PurgeInactive' ) ) {
			if ( $View[$key].Enabled ) { throw "$key was enabled during $Stage." }
		}
	}
}

$script:statusRow = $null
$script:config   = @{ ActiveWorkspace = 'Example site' }
$script:requests = @()
$script:confirm  = $false
$script:uiFont   = [Drawing.SystemFonts]::MessageBoxFont

# The first DPI pass happens when the complete control tree inherits the
# window font. Moving an already visible test window skips that path.
foreach ( $scale in 1.25, 1.5, 2.0 ) {
	$form = [AgentsTestForm]::new()
	$font = [Drawing.Font]::new( 'Segoe UI', 9 )

	try {
		$form.TopLevel        = $false
		$form.FormBorderStyle = 'None'
		$form.SuspendLayout()
		$form.AutoScaleMode = 'Dpi'
		$base = $form.CurrentAutoScaleDimensions.Width / $scale
		$form.AutoScaleDimensions = [Drawing.SizeF]::new( $base, $base )
		$form.Font = $font
		$form.ClientSize = [Drawing.Size]::new( 840, 555 )
		$script:tabs = [AgentsWSL.ThemeTabControl]::new()
		$script:tabs.Dock = 'Fill'
		$main = [AgentsWSL.MainWindowLayout]::new( $script:tabs, $form )
		$main.Dock = 'Fill'
		Add-UiLine $main $script:tabs -Fill
		[void] ( New-UiPage 'Home' )
		New-UiServicesPage ( New-UiPage 'Servers' )
		$form.Controls.Add( $main )
		$form.ResumeLayout( $true )
		$form.Visible = $true
		$script:tabs.SelectTab( 'Servers' )
		[Windows.Forms.Application]::DoEvents()
		$view = $script:servicesView

		foreach ( $field in 'Database', 'Detail', 'Storage' ) {
			if ( $view[$field].Left -ne $view.Path.Left -or $view[$field].Width -le 0 ) {
				throw "$field started at $($view[$field].Left) instead of $($view.Path.Left) at startup scale $scale."
			}
		}
	} finally {
		$form.Dispose()
		$font.Dispose()
	}
}

$script:tabs     = [AgentsWSL.ThemeTabControl]::new()
$script:tabs.Dock = 'Fill'
$form = [AgentsTestForm]::new()

try {
	$form.TopLevel        = $false
	$form.FormBorderStyle = 'None'
	$form.Font            = $script:uiFont
	$form.ClientSize      = [Drawing.Size]::new( 840, 560 )
	$main             = [AgentsWSL.MainWindowLayout]::new( $script:tabs, $form )
	$main.Dock        = 'Fill'
	$main.Padding     = [Windows.Forms.Padding]::new( 8 )
	$main.ColumnCount = 1
	[void] $main.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
	Add-UiLine $main $script:tabs -Fill
	$footer = $script:statusRow = [AgentsWSL.StatusRow]::new()
	$footer.Dock = 'Fill'
	Add-UiLine $main $footer
	$form.Controls.Add( $main )

	foreach ( $caption in 'Home', 'Folder access', 'Inbox', 'WSL resources' ) { [void] ( New-UiPage $caption ) }
	New-UiServicesPage ( New-UiPage 'Servers' )
	[void] ( New-UiPage 'Software' )
	[void] ( New-UiPage 'About' )
	$script:tabs.SelectTab( 'Servers' )
	$form.Visible = $true
	[Windows.Forms.Application]::DoEvents()
	$view = $script:servicesView

	if ( $form.TopLevel -or $view.Create.Enabled -or $view.Availability.Enabled -or $requests.Count ) { throw 'Opening the page started a service.' }
	$initial = @{}
	Assert-ServiceLayout $view $initial 'initial display'
	Set-UiServicesView -Busy -Message 'Checking environments...'
	Assert-ServiceLayout $view $initial 'first check'
	Set-UiServicesView -NeedsInstall -Message 'Optional tools'
	Assert-ServiceLayout $view $initial 'missing tools'
	if ( $view.Create.Enabled -or -not $view.Install.Enabled ) { throw 'Incorrect installation state.' }
	if ( $view.List.Rows.Count -or $view.List.Columns['Site'].HeaderText -cne 'Preview' -or
		$view.List.Columns['Worker'].HeaderText -cne 'Site' -or $view.List.Columns['Workspace'].HeaderText -cne 'Environment' ) {
		throw 'The site table should use the same terms as the creation dialog.'
	}
	$view.Install.PerformClick()
	if ( $requests.Count -or $observedUpdate -or $view.Install.Text -cne 'Tools...' -or $view.Status.Text -cne 'No tools installed' ) {
		throw 'Offer installation through Tools without installing anything automatically.'
	}
	Set-UiServicesView -NeedsInstall -NeedsRepair -Tools @( 'php' )
	Assert-ServiceLayout $view $initial 'tools need repair'
	$view.Install.PerformClick()
	if ( $requests.Count -or -not $observedRepair -or $view.Install.Text -cne 'Tools...' -or $view.Status.Text -notmatch 'repair' ) {
		throw 'A damaged installation needs a repair prompt.'
	}
	Set-UiServicesView -NeedsInstall -NeedsUpdate -Tools @( 'php' )
	Assert-ServiceLayout $view $initial 'tool update available'
	$view.Install.PerformClick()
	if ( $view.Availability.Enabled -or $requests.Count -or -not $observedUpdate -or $view.Install.Text -cne 'Tools...' -or $view.Status.Text -notmatch 'update' ) {
		throw 'An existing installation needs an update prompt, not a new install.'
	}
	$script:confirm = $true
	$view.Install.PerformClick()
	$script:confirm = $false
	if ( $requests[-1].Action -ne 'Install' -or ( $requests[-1].Options.Tools -join ',' ) -cne 'php' ) {
		throw 'Install only confirmed tools.'
	}
	Set-UiServicesView -Busy -Message 'Installing'
	Assert-ServiceLayout $view $initial 'installation'
	if ( $footer.ActionText -ne 'Installing' ) { throw 'Progress must use the status row.' }
	if ( $view.Availability.Enabled -or $view.Install.Enabled -or $view.Refresh.Enabled ) { throw 'Concurrent install enabled.' }
	$allTools = @( 'mysql', 'php', 'nginx', 'redis', 'phpmyadmin' )
	Set-UiServicesView -Rows @() -Tools $allTools
	Assert-ServiceLayout $view $initial 'empty inventory'
	if ( $footer.ActionText ) { throw 'Loading a list should leave no success message behind.' }
	if ( $view.Status.Text -cne 'No environments' -or $view.Create.Text -cne '+ Create environment' ) { throw 'Unclear empty state.' }
	if ( -not $view.Create.Enabled -or $view.Install.Text -ne 'Tools...' ) { throw 'Invalid empty inventory.' }
	if ( $view.Toolbar.GetRow( $view.Actions ) -ne 0 -or
		$view.Guide.AccessibleName -ne 'How to use with agents' -or -not $view.Guide.TabStop ) {
		throw 'Keep creation and agent help accessible on an empty page.'
	}

	$script:guideOpened = $false
	$view.Guide.PerformClick()
	if ( -not $script:guideOpened -or $view.Refresh.AccessibleName -cne 'Refresh environments' -or
		$view.Refresh -isnot [AgentsWSL.ToolbarButton] -or $view.Guide -isnot [AgentsWSL.ToolbarButton] ) {
		throw 'The toolbar should expose refresh and help as named keyboard buttons.'
	}
	$view.Refresh.PerformClick()
	if ( $requests[-1].Action -ne 'Refresh' ) { throw 'The refresh icon must request a fresh inventory.' }

	$before = $requests.Count
	foreach ( $kind in 'Empty', 'Update', 'Repair', 'Change' ) {
		$tools = [AgentsTestForm]::new()
		try {
			$tools.TopLevel = $false
			$installed = @( if ( $kind -ne 'Empty' ) { 'redis' } )
			Initialize-UiServerToolsDialog $tools $installed ( $kind -eq 'Update' ) ( $kind -eq 'Repair' )
			$tools.FormBorderStyle = 'None'
			$tools.Visible = $true
			$state = $tools.Tag
			$choices = $state.Choices
			if ( $tools.AcceptButton -ne $tools.CancelButton -or $choices.Count -ne 5 -or $requests.Count -ne $before ) {
				throw 'Installing must require confirmation and list every tool.'
			}
			if ( $kind -eq 'Empty' ) {
				if ( $state.Apply.Enabled -or $state.Selected.Count ) { throw 'A fresh install must start with no tools selected.' }
			} elseif ( -not $choices.redis.Checked -or $choices.redis.Text -notmatch 'installed' ) {
				throw 'Installed tools must be identified.'
			} elseif ( $kind -eq 'Change' ) {
				if ( -not $choices.redis.Enabled -or $state.Apply.Enabled -or $state.Apply.Text -ne 'Apply' -or
					( Get-UiServerToolOptions $state ) ) { throw 'Tools without changes must not offer a repair or apply action.' }
				$choices.redis.Checked = $false
				$remove = Get-UiServerToolOptions $state
				if ( $remove.Tools -isnot [string[]] -or $remove.Tools.Count -or $remove.Remove.Count -ne 1 -or
					$remove.Remove[0] -ne 'redis' -or $remove.Affected.Count ) { throw 'Cannot remove the last unused tool.' }
				$choices.redis.Checked = $true
			} else {
				$plan = Get-UiServerToolOptions $state
				if ( $choices.redis.Enabled -or -not $plan.Maintenance -or $plan.Remove.Count -or $state.Apply.Text -ne $kind ) {
					throw 'Maintenance must lock installed tools until their status can be checked.'
				}
			}
			$choices.php.Checked = $true
			$choices.phpmyadmin.Checked = $true
			$expected = if ( $kind -eq 'Empty' ) { 'Install' } elseif ( $kind -eq 'Change' ) { 'Apply' } else { $kind }
			if ( -not $choices.mysql.Checked -or -not $choices.nginx.Checked -or -not $choices.php.Enabled -or
				$choices.redis.Checked -ne ( $kind -ne 'Empty' ) -or $state.Apply.Text -ne $expected ) {
				throw 'phpMyAdmin must identify and include its dependencies only.'
			}
			$choices.phpmyadmin.Checked = $false
			if ( $choices.mysql.Checked -or $choices.nginx.Checked -or -not $choices.php.Checked -or -not $choices.php.Enabled ) {
				throw 'Undoing phpMyAdmin must preserve manual choices.'
			}
			$choices.phpmyadmin.Checked = $true
			$choices.nginx.Checked = $false
			if ( $choices.phpmyadmin.Checked -or $choices.mysql.Checked -or $choices.nginx.Checked -or
				-not $choices.php.Checked -or $state.Remove.Count ) {
				throw 'Declining an automatic dependency must cancel only the inspector and its automatic additions.'
			}
			foreach ( $dpi in 96, 120, 144, 192, 96 ) {
				[AgentsTestMonitor]::MoveDialog( $tools, $tools.MonitorDpi, $dpi )
				[Windows.Forms.Application]::DoEvents()
				if ( $state.List.Parent.HorizontalScroll.Visible -or $state.List.Parent.VerticalScroll.Visible -or
					$state.Apply.Right -gt $state.Apply.Parent.ClientSize.Width ) { throw "Server tool choices clipped at $dpi DPI. $kind $($state.List.Size) viewport $($state.List.Parent.ClientSize) button $($state.Apply.Bounds) bar $($state.Apply.Parent.Size) bars $($state.List.Parent.HorizontalScroll.Visible) $($state.List.Parent.VerticalScroll.Visible)" }
			}
		} finally {
			$tools.Dispose()
		}
	}

	# Individual removals can also affect an installed inspector, even with no sites running.
	$tools = [AgentsTestForm]::new()
	try {
		$tools.TopLevel = $false
		Initialize-UiServerToolsDialog $tools $allTools $false
		$tools.FormBorderStyle = 'None'
		$tools.Visible = $true
		$state = $tools.Tag
		$choices = $state.Choices
		foreach ( $key in 'mysql', 'php', 'nginx' ) {
			if ( -not $choices[$key].Enabled ) { throw "Cannot remove $key directly." }
			$choices[$key].Checked = $false
			$script:confirm = $false
			$script:question = ''
			$name = $script:serverToolNames[$key]
			if ( $choices.phpmyadmin.Checked -or $state.Apply.Text -ne 'Apply...' -or ( Get-UiServerToolOptions $state ) -or
				-not $question.StartsWith( "Remove $name, phpMyAdmin?" ) -or $question -notmatch 'phpMyAdmin needs' -or
				$question -match 'Stop all sites|Close only' ) {
				throw "The extra removal of phpMyAdmin with $key must be explained and cancellable."
			}
			$script:confirm = $true
			$plan = Get-UiServerToolOptions $state
			$kept = $allTools | Where-Object { $_ -notin $key, 'phpmyadmin' }
			if ( ( $plan.Remove -join ',' ) -ne "$key,phpmyadmin" -or $plan.Affected.Count -or
				( $plan.Tools -join ',' ) -ne ( $kept -join ',' ) ) {
				throw "Removing $key must preserve every unrelated tool."
			}
			$choices[$key].Checked = $true
			if ( -not $choices.phpmyadmin.Checked -or $state.Apply.Enabled ) {
				throw "Rechecking $key should undo the implicit removal."
			}
		}
		$choices.php.Checked = $false
		$choices.mysql.Checked = $false
		$choices.php.Checked = $true
		if ( $choices.phpmyadmin.Checked -or $choices.mysql.Checked ) { throw 'Undo must respect other pending removals.' }
		$choices.mysql.Checked = $true
		if ( $state.Apply.Enabled ) { throw 'Restoring the last requirement should restore the inspector.' }
		$choices.phpmyadmin.Checked = $false
		$choices.php.Checked = $false
		$choices.php.Checked = $true
		if ( $choices.phpmyadmin.Checked -or ( $state.Remove -join ',' ) -ne 'phpmyadmin' ) {
			throw 'Rechecking a dependency must respect an explicit inspector removal.'
		}
	} finally {
		$tools.Dispose()
		$script:confirm = $false
	}

	# An empty runtime still has a controller that can require an update.
	$tools = [AgentsTestForm]::new()
	try {
		$tools.TopLevel = $false
		Initialize-UiServerToolsDialog $tools @() $true
		$plan = Get-UiServerToolOptions $tools.Tag
		if ( -not $plan.Maintenance -or $plan.Tools.Count -or $plan.Remove.Count -or $plan.Affected.Count ) {
			throw 'A controller update should work without requiring a tool to be installed.'
		}
	} finally {
		$tools.Dispose()
	}

	$guide = [AgentsTestForm]::new()
	try {
		$guide.TopLevel = $false
		$script:copied = $null
		Initialize-UiServiceGuide $guide
		$guide.FormBorderStyle = 'None'
		$guide.Visible = $true
		$example = $guide.Tag.Example
		$body = $guide.Tag.List
		if ( $body.Controls[0].Text -ne 'Run local development servers' -or
			$example -isnot [Windows.Forms.TextBox] -or -not $example.Multiline -or -not $example.ReadOnly -or
			-not $example.Enabled -or -not $example.TabStop -or -not $example.WordWrap -or -not $example.ShortcutsEnabled -or
			$example.AccessibleName -ne 'Example prompt' -or $example.Parent -isnot [AgentsWSL.TextEditorFrame] -or
			$example.Text -notmatch 'two local WordPress sites' -or $example.Text -notmatch 'preview URLs' ) {
			throw 'Help should explain environments and offer a selectable, read-only example.'
		}
		if ( $guide.CancelButton.Text -ne 'Close' -or $guide.AcceptButton -ne $guide.CancelButton -or
			$guide.CancelButton.Parent.Controls.Count -ne 1 ) {
			throw 'The guide should have just one Close action.'
		}

		foreach ( $dpi in 96, 120, 144, 192, 96 ) {
			[AgentsTestMonitor]::MoveDialog( $guide, $guide.MonitorDpi, $dpi )
			Set-UiDialogTheme $guide ( $dpi -eq 144 )
			[Windows.Forms.Application]::DoEvents()
			if ( $body.Parent.HorizontalScroll.Visible -or $body.Parent.VerticalScroll.Visible -or
				-not $body.Parent.ClientRectangle.Contains( $body.Bounds ) ) {
				throw "Guide needs scrolling at its default size at $dpi DPI. Body $($body.Bounds) in $($body.Parent.ClientSize)."
			}

			# Keep all wrapped lines selectable even after a manual resize.
			$original = $guide.Size
			foreach ( $width in $original.Width, $guide.MinimumSize.Width ) {
				$guide.Width = $width
				[Windows.Forms.Application]::DoEvents()
				$size = $example.GetPreferredSize( [Drawing.Size]::new( $example.ClientSize.Width, 0 ) )
				if ( $example.ScrollBars -ne 'None' -or $size.Height -gt $example.ClientSize.Height ) {
					throw "Example requires $size in $($example.ClientSize) at $width, $dpi DPI."
				}
			}
			$guide.Size = $original
		}
		$example.SelectAll()
		if ( $example.SelectedText -cne $example.Text ) { throw 'The full example must be selectable.' }
		$guide.CancelButton.PerformClick()
		if ( $guide.DialogResult -ne 'Cancel' -or $null -ne $copied -or $requests.Count -ne $before ) {
			throw 'Viewing the guide must leave the clipboard and servers unchanged.'
		}
	} finally {
		$guide.Dispose()
	}

	$dialog = [AgentsTestForm]::new()
	try {
		$dialog.TopLevel = $false
		Initialize-UiServiceDialog $dialog
		$dialog.FormBorderStyle = 'None'
		$dialog.Visible = $true
		[Windows.Forms.Application]::DoEvents()
		$state = $dialog.Tag
		if ( $state.Http.AccessibleDescription -notmatch 'browser' -or
			$state.Storage.AccessibleDescription -notmatch 'deleted' -or $dialog.Text -cne 'Create environment' ) {
			throw 'Site creation and retention choices need accessible explanations.'
		}
		if ( $state.Name.Text -cne 'Environment 1' -or $state.Name.ReadOnly -or $state.Workers.Items.Count -ne 8 ) {
			throw 'Prefill an editable environment name independent of the selected workspace.'
		}
		if ( $state.Workers.SelectedItem -ne 1 -or -not $state.Http.Checked -or $state.Redis.Checked -or $state.Storage.Text -cne 'Temporary' ) {
			throw 'Unexpected site defaults.'
		}

		if ( $state.Name.AccessibleName -cne 'Environment name' -or $state.Name.AccessibleDescription -notmatch 'start and stop' -or
			$state.Workers.AccessibleName -cne 'Number of sites' -or $state.Workers.AccessibleDescription -notmatch 'empty folder.*No project files' -or
			$state.Http.Text -cne 'nginx web server' -or $state.Redis.Text -cne 'Redis object cache' -or
			$state.Mysql.Text -cne 'MySQL database' -or $state.Php.Text -cne 'PHP-FPM' -or
			$state.Storage.AccessibleName -cne 'Storage' -or $state.Storage.DropDownStyle -ne 'DropDownList' -or
			$state.Storage.AccessibleDescription -notmatch '30 minutes' -or $state.Storage.AccessibleDescription -notmatch 'Stop' -or
			$state.Storage.AccessibleDescription -notmatch 'files and databases' -or $state.Storage.AccessibleDescription -match 'Stop keeps it' ) {
			throw 'Environment defaults, site count and retention must be clear without a tooltip.'
		}
		$default = Get-UiServiceOptions $state
		if ( $default.Workspace -cne 'Environment 1' -or -not ( $default.Http -and $default.Mysql -and $default.Php ) -or
			$default.Redis -or $default.Keep -or $default.FastTests ) {
			throw 'Creating without typing should submit the suggested environment name and default options.'
		}
		$state.Storage.SelectedItem = 'Temporary (fast tests)'
		$fast = Get-UiServiceOptions $state
		if ( $state.Storage.Items.Count -ne 3 -or -not $fast.FastTests -or $fast.Keep -or
			$state.Storage.AccessibleDescription -notmatch 'crash' -or $state.Storage.AccessibleDescription -notmatch '30 minutes' -or
			$state.Storage.AccessibleDescription -notmatch 'files and databases' -or $state.Storage.AccessibleDescription -notmatch 'Stop saves site files and databases' ) {
			throw 'Fast tests must be disposable and explain the durability trade-off.'
		}
		$state.Http.Checked = $false
		$state.Php.Checked  = $false
		$database = Get-UiServiceOptions $state
		if ( $database.Http -or $database.Php -or $database.Redis -or -not ( $database.Mysql -and $database.FastTests ) ) {
			throw 'A database-only environment must be possible.'
		}
		$state.Mysql.Checked = $false
		$state.Name.Text = 'Example site'
		if ( $dialog.AcceptButton.Enabled -or ( Get-UiServiceOptions $state ) -or $state.Storage.SelectedItem -cne 'Temporary' -or
			$state.Storage.Items.Contains( 'Temporary (fast tests)' ) ) {
			throw 'An environment must have a service. Disabling MySQL should reset fast tests to temporary.'
		}
		$state.Storage.SelectedItem = 'Persistent'
		$state.Php.Checked   = $true
		$state.Mysql.Checked = $true
		$state.Mysql.Checked = $false
		if ( -not $dialog.AcceptButton.Enabled -or $state.Storage.SelectedItem -cne 'Persistent' -or
			-not ( Get-UiServiceOptions $state ).Keep ) { throw 'Changing services reset the retention policy.' }
		$state.Mysql.Checked = $true

		foreach ( $bad in '  ', ( 'x' * 81 ), ( 'x' + [char]1 ) ) {
			$state.Name.Text = $bad
			if ( $dialog.AcceptButton.Enabled -or ( Get-UiServiceOptions $state ) ) { throw 'Invalid environment name accepted.' }
		}
		$state.Name.Text             = '  Example site  '
		$state.Workers.SelectedIndex = 7
		$state.Http.Checked          = $true
		$state.Redis.Checked         = $true
		$state.Storage.SelectedItem  = 'Persistent'
		$script:choice               = Get-UiServiceOptions $state
		if ( -not $dialog.AcceptButton.Enabled -or $choice.Workspace -ne 'Example site' -or $choice.Workers -ne 8 ) {
			throw 'Invalid new environment request.'
		}
		if ( -not ( $choice.Http -and $choice.Redis -and $choice.Keep ) -or $choice.FastTests ) { throw 'Lost optional environment features.' }

		$fields   = $state.List
		$viewport = $fields.Parent

		foreach ( $dpi in 96, 120, 144, 192, 96 ) {
			[AgentsTestMonitor]::MoveDialog( $dialog, $dialog.MonitorDpi, $dpi )
			Set-UiDialogTheme $dialog ( $dpi -in 120, 192 )
			[Windows.Forms.Application]::DoEvents()

			if ( $viewport.VerticalScroll.Visible -or $viewport.HorizontalScroll.Visible -or
				$state.Workers.Text -ne '8' -or $state.Name.Parent.Width -ne $state.Workers.Width -or
				$state.Name.Width -ne $state.Name.Parent.DisplayRectangle.Width -or $state.Name.Height -lt $state.Name.Font.Height ) {
				throw "Environment fields clipped or changed at $dpi DPI. $($state.Name.Bounds), $($state.Workers.Bounds), selection $($state.Workers.Text), content $($fields.Size), viewport $($viewport.ClientSize)."
			}

			foreach ( $group in @{ Field = $state.Mysql; Title = 'Services (choose at least one)' }, @{ Field = $state.Storage; Title = 'Storage' } ) {
				$title = $fields.GetControlFromPosition( 0, $fields.GetRow( $group.Field ) - 1 )

				if ( $title -isnot [AgentsWSL.SectionHeading] -or $title.Text -cne $group.Title -or $title.Bottom -ge $group.Field.Top ) {
					throw "Misaligned or missing $($group.Title) group at $dpi DPI."
				}
			}

			$bounds = $state.Storage.Bounds
			$size   = $dialog.Size
			$hint   = $fields.GetControlFromPosition( 0, $fields.GetRow( $state.Storage ) + 1 )

			foreach ( $mode in 'Temporary', 'Temporary (fast tests)', 'Persistent' ) {
				$state.Storage.SelectedItem = $mode
				[Windows.Forms.Application]::DoEvents()
				if ( $state.Storage.Text -cne $mode -or $state.Storage.Bounds -ne $bounds -or $dialog.Size -ne $size -or
					$hint.Text -cne $state.Storage.AccessibleDescription -or $hint.Bottom -gt $fields.Height -or
					$viewport.HorizontalScroll.Visible -or $viewport.VerticalScroll.Visible ) {
					throw "Selecting $mode changed layout or clipped its explanation at $dpi DPI."
				}
			}

			foreach ( $field in $state.Name, $state.Workers, $state.Http, $state.Php, $state.Mysql, $state.Redis, $state.Storage ) {
				$slot = if ( $field -eq $state.Name ) { $field.Parent } else { $field }
				$row  = $fields.GetRow( $slot )
				$hint = $fields.GetControlFromPosition( 0, $row + 1 )
				$gap  = $hint.Top - $slot.Bottom

				if ( $slot.Left -ne 0 -or $hint.Text -cne $field.AccessibleDescription -or
					$gap -lt 0 -or $gap -gt ( 5 * $dpi / 96 + 1 ) -or $hint.Bottom -gt $fields.Height ) {
					throw "Misaligned $($field.AccessibleName) at $dpi DPI. Gap $gap."
				}

				if ( $field -is [Windows.Forms.CheckBox] ) {
					if ( $hint.Left -ne $fields.GetControlFromPosition( 0, $fields.GetRow( $state.Http ) + 1 ).Left -or $hint.Left -lt 12 ) {
						throw "Checkbox explanations lost their caption alignment at $dpi DPI."
					}
				} else {
					$caption = $fields.GetControlFromPosition( 0, $row - 1 )
					if ( $caption.Left -or $hint.Left -or $caption.Bottom -ge $slot.Top -or $caption.Text -cne $field.AccessibleName ) {
						throw "Field captions are out of line at $dpi DPI."
					}
				}
			}
		}

		$state.Resized = $true
		$dialog.Size = $dialog.MinimumSize
		[Windows.Forms.Application]::DoEvents()
		$viewport.ScrollControlIntoView( $state.Storage )
		if ( -not $viewport.VerticalScroll.Visible -or $viewport.HorizontalScroll.Visible -or
			$dialog.AcceptButton.Parent.Bottom -gt $dialog.ClientSize.Height -or $state.Name.Text -ne '  Example site  ' ) {
			throw 'A short window must scroll vertically and keep environment actions visible.'
		}
	} finally {
		$dialog.Dispose()
	}

	$allTools = $view.Tools
	$toolMap  = @{ Http = 'nginx'; Mysql = 'mysql'; Php = 'php'; Redis = 'redis' }
	foreach ( $only in $toolMap.Keys ) {
		$view.Tools = @( $toolMap[$only] )
		$dialog = [AgentsTestForm]::new()
		try {
			$dialog.TopLevel = $false
			Initialize-UiServiceDialog $dialog
			$dialog.Visible = $true
			[Windows.Forms.Application]::DoEvents()
			$settings = Get-UiServiceOptions $dialog.Tag
			foreach ( $key in $toolMap.Keys ) {
				if ( $dialog.Tag.ContainsKey( $key ) -ne ( $only -eq $key ) -or $settings[$key] -ne ( $only -eq $key ) ) {
					throw "An installation with only $only must offer and start only that service."
				}
			}
			if ( -not $dialog.AcceptButton.Enabled -or $dialog.Tag.Storage.Items.Contains( 'Temporary (fast tests)' ) -ne ( $only -eq 'Mysql' ) ) {
				throw "Incorrect create action or storage choices for $only."
			}
		} finally {
			$dialog.Dispose()
			$view.Tools = $allTools
		}
	}

	$script:config.ActiveWorkspace = ''
	$existing = @(
		New-ServiceSample 'first' 1 'Running'
		New-ServiceSample 'first' 2 'Running'
		New-ServiceSample 'saved' 1 'Stopped' -Keep
		New-ServiceSample 'agent' 1 'Running'
	)
	$existing[0].Workspace = $existing[1].Workspace = 'Environment 1'
	$existing[2].Workspace = 'environment 2'
	$existing[3].Workspace = 'Environment 4'
	Set-UiServicesView -Rows $existing
	Assert-ServiceLayout $view $initial 'first environments'
	$dialog = [AgentsTestForm]::new()
	try {
		$dialog.TopLevel = $false
		Initialize-UiServiceDialog $dialog
		if ( $dialog.Tag.Name.Text -cne 'Environment 3' -or $dialog.Tag.Name.AccessibleDescription -match 'Home' ) {
			throw 'Use the first available number across running, stopped and multi-site environments.'
		}
	} finally {
		$dialog.Dispose()
	}
	Set-UiServicesView -Rows @()
	Assert-ServiceLayout $view $initial 'last environment removed'
	if ( ( Get-UiServiceEnvironmentName ) -cne 'Environment 1' ) { throw 'Removed environments left stale name reservations.' }

	$view.Create.PerformClick()
	if ( $requests[-1].Action -ne 'Create' -or $requests[-1].Options.Workers -ne 8 ) { throw 'Session not dispatched.' }

	$live = New-ServiceSample '1111111111111111' 1 'Running'
	$live.Workspace = 'Preview'
	$live.Inspector = $true
	$live.Redis = $false
	$second = $live.Clone()
	$second.Worker = 2
	$inspector = New-ServiceSample '2222222222222222' 1 'Running'
	$inspector.Workspace = 'Database only'
	$inspector.Php = $inspector.Http = $inspector.Redis = $false
	$inspector.Inspector = $true
	$other = New-ServiceSample '3333333333333333' 1 'Running'
	$other.Workspace = 'Cache only'
	$other.Php = $other.Http = $other.Mysql = $false
	$stopped = New-ServiceSample '4444444444444444' 1 'Stopped'
	$stopped.Workspace = 'Inactive site'
	Set-UiServicesView -Rows @( $live; $second; [pscustomobject] $inspector; $other; $stopped ) -Tools $allTools
	$tools = [AgentsTestForm]::new()
	try {
		$tools.TopLevel = $false
		Initialize-UiServerToolsDialog $tools $allTools $false
		$tools.FormBorderStyle = 'None'
		$tools.Visible = $true
		$state = $tools.Tag
		$choices = $state.Choices
		if ( -not $choices.mysql.Enabled -or -not $choices.php.Enabled -or -not $choices.nginx.Enabled -or
			$choices.phpmyadmin.AccessibleDescription -notmatch 'also removes phpMyAdmin' -or
			$choices.phpmyadmin.Text -notmatch 'in use' -or $choices.phpmyadmin.AccessibleDescription -notmatch 'Database only' -or
			$choices.php.Text -notmatch 'in use' -or $choices.php.AccessibleDescription -notmatch 'Preview' -or
			$choices.php.AccessibleDescription -match 'Inactive site' -or $state.Usage.php.Count -ne 1 ) {
			throw 'Installed tools must explain dependencies and list only the running environments using them.'
		}
		$choices.php.Checked = $false
		if ( $choices.phpmyadmin.Checked -or $state.Stop.Count -ne 1 -or $state.Close.Count -ne 1 -or
			( Get-UiServerToolOptions $state ) -or $question -notmatch 'Remove PHP, phpMyAdmin' -or
			$question -notmatch 'Preview' -or $question -notmatch 'Database only' -or $question -match 'Cache only|Inactive site' ) {
			throw 'Removing PHP directly must stop only PHP environments and close other database inspectors.'
		}
		$choices.php.Checked = $true
		if ( $state.Apply.Enabled -or -not $choices.phpmyadmin.Checked ) { throw 'Undo should clear all pending stops.' }
		$choices.phpmyadmin.Checked = $false
		if ( -not $choices.mysql.Enabled -or -not $choices.php.Enabled -or -not $choices.nginx.Enabled -or
			-not $choices.mysql.Checked -or -not $choices.php.Checked -or -not $choices.nginx.Checked -or
			$state.Apply.Text -ne 'Close and remove...' -or ( Get-UiServerToolOptions $state ) -or
			$question -notmatch 'only the database inspectors' -or $question -match 'Stop all sites' ) {
			throw 'Removing phpMyAdmin alone should close the listed inspectors with confirmation and keep sites running.'
		}
		$choices.php.Checked = $false
		if ( $state.Apply.Text -ne 'Stop and remove...' -or ( Get-UiServerToolOptions $state ) -or
			$question -notmatch 'Stop all sites' -or $question -notmatch 'files and databases' -or
			$question -notmatch 'Preview \(1111111111111111\)' -or $question -notmatch 'Database only \(2222222222222222\)' -or
			$question -match 'Cache only|Inactive site' -or [regex]::Matches( $question, '1111111111111111' ).Count -ne 1 ) {
			throw 'In-use removal must disclose all and only affected environments once and support cancellation.'
		}
		$script:confirm = $true
		$plan = Get-UiServerToolOptions $state
		if ( ( $plan.Tools -join ',' ) -ne 'mysql,nginx,redis' -or ( $plan.Remove -join ',' ) -ne 'php,phpmyadmin' -or
			( $plan.Affected -join ',' ) -ne '1111111111111111,2222222222222222' ) {
			throw 'The confirmed list of tools and affected environments changed.'
		}
		$choices.phpmyadmin.Checked = $true
		if ( $state.Apply.Enabled -or -not $choices.php.Checked ) { throw 'Restoring the original selection should clear the removal request.' }
	} finally {
		$tools.Dispose()
		$script:confirm = $false
	}

	$stopped.MissingTools = @( 'mysql', 'php', 'nginx', 'redis' )
	Set-UiServicesView -Rows @( [pscustomobject] $stopped ) -SelectSession $stopped.Session -Tools @()
	if ( $view.Install.Text -cne 'Tools...' -or $view.Create.Enabled -or $view.Start.Enabled -or
		-not $view.List.Visible -or $view.List.Rows.Count -ne 1 -or $view.Detail.Text -notmatch 'MySQL, PHP, nginx, Redis.*Tools' ) {
		throw 'Missing tools must be identified without hiding existing stopped environments.'
	}
	$stopped.MissingTools = @()
	Set-UiServicesView -Rows @( $stopped ) -Tools $allTools
	if ( -not $view.Start.Enabled -or $view.List.Rows[0].Cells['State'].ToolTipText ) {
		throw 'Restoring all tools must re-enable Start and clear the missing tools hint.'
	}
	Set-UiServicesView -Rows @()

	$rows = @(
		New-ServiceSample 'first' 1 'Running'
		New-ServiceSample 'first' 2 'Running'
		New-ServiceSample 'saved' 1 'Stopped' -Keep
		New-ServiceSample 'old' 1 'Stopped'
		New-ServiceSample 'old' 2 'Stopped'
		New-ServiceSample 'partial' 1 'Stopped'
		New-ServiceSample 'partial' 2 'Failed'
		New-ServiceSample 'older' 1 'Stopped'
	)
	Set-UiServicesView -Rows $rows
	if ( $view.Status.Text -cne '5 environments, 8 sites' ) { throw 'Count environments separately from sites.' }
	if ( -not $view.List.Visible -or -not $view.Guide.Visible -or
		$view.Toolbar.GetRow( $view.Actions ) -ne 0 -or $view.Details.GetRow( $view.Delete ) -ne $view.Details.GetRow( $view.Stop ) ) {
		throw 'Keep the site list, creation, deletion and agent help available with existing sites.'
	}
	$toggle = $view.Availability
	if ( -not $toggle.Checked -or -not $toggle.Enabled -or $toggle.Padding -ne [Windows.Forms.Padding]::Empty -or -not $toggle.TabStop -or
		$toggle.AccessibleName -ne 'Enable servers' -or $view.PolicyHint.Text -notmatch 'Agents.*on demand' ) {
		throw 'The global server switch and agent guidance must be visible with existing sites.'
	}

	$before = $requests.Count
	$script:confirm = $false
	[AgentsTestMonitor]::PressKey( $toggle.Handle, 32 )
	if ( $requests.Count -ne $before -or -not $toggle.Checked -or $question -notmatch 'all running.*every workspace' ) {
		throw "Canceling a global stop must leave the switch and servers on. Checked $($toggle.Checked), requests $before to $($requests.Count), prompt $question."
	}
	$script:confirm = $true
	[AgentsTestMonitor]::PressKey( $toggle.Handle, 32 )
	$script:confirm = $false
	if ( $requests.Count -ne $before + 1 -or $requests[-1].Action -ne 'Disable' -or -not $toggle.Checked ) {
		throw 'Only change the switch after confirmation from the guest.'
	}
	Set-UiServicesView -Busy
	if ( $toggle.Enabled ) { throw 'A second switch request was possible during shutdown.' }
	Set-UiServicesView -Rows @( $rows[2] ) -SelectSession 'saved' -ServersEnabled $false
	if ( $toggle.Checked -or -not $toggle.Enabled -or $view.Create.Enabled -or $view.Start.Enabled -or
		-not $view.Copy.Enabled -or -not $view.Install.Enabled -or $view.PolicyHint.Text -notmatch 'off for all workspaces' ) {
		throw 'Disabling servers must retain access to stopped environments and tool management.'
	}
	$view.Create.PerformClick()
	$view.Start.PerformClick()
	[AgentsTestMonitor]::PressKey( $toggle.Handle, 32 )
	if ( $requests.Count -ne $before + 2 -or $requests[-1].Action -ne 'Enable' -or $toggle.Checked ) {
		throw 'Re-enabling servers must never start or create an environment.'
	}
	Set-UiServicesView -Rows $rows -SelectSession 'first' -ServersEnabled $true
	if ( -not $toggle.Checked -or -not $view.Create.Enabled ) { throw 'Failed to restore server controls.' }
	$position = $view.List.Bounds
	Set-UiServicesView -Busy -Message 'Checking the site address...'
	if ( $view.List.Bounds -ne $position ) { throw 'Loading a site moved the worker list.' }
	$script:tabs.SelectTab( 'Inbox' )
	Update-UiHomeStatus
	if ( $footer.ActionText ) { throw 'Services status leaked onto another tab.' }
	$script:tabs.SelectTab( 'Servers' )
	Set-UiServicesView -Rows $rows
	$list = $view.List
	if ( $list.Rows.Count -ne 8 -or $list.Rows[0].Cells['Size'].Value -ne '2 MiB' ) { throw 'Incorrect list contents.' }
	$list.CurrentCell = $list.Rows[1].Cells[0]
	if ( $view.Start.Enabled -or $view.Purge.Enabled -or -not $view.Stop.Enabled ) { throw 'Unsafe running session actions.' }

	# Cancel the native popup before it can appear on the desktop.
	$menu = $view.Delete.ContextMenuStrip
	if ( $menu.Items.Count -ne 2 -or $menu.Items[0] -ne $view.Purge -or $menu.Items[1] -ne $view.PurgeInactive -or
		$view.Purge.Text -notmatch 'selected environment' -or $view.PurgeInactive.Text -notmatch 'inactive environments' -or
		-not $view.Delete.Enabled -or -not $view.PurgeInactive.Enabled -or $view.Delete.AccessibleRole -ne 'ButtonMenu' ) {
		throw 'A running site can only offer cleanup of other inactive environments.'
	}
	$script:opened = 0
	$cancelMenu = [ComponentModel.CancelEventHandler] {
		param( $sender, $eventArgs )
		++$script:opened
		$eventArgs.Cancel = $true
	}
	$menu.Add_Opening( $cancelMenu )
	try {
		$prior = $requests.Count
		$view.Delete.PerformClick()
		[AgentsTestMonitor]::PressKey( $view.Delete.Handle, 40 )
		if ( $opened -ne 2 -or $requests.Count -ne $prior ) { throw 'Click and Down should open the menu without deleting.' }
	} finally {
		$menu.Remove_Opening( $cancelMenu )
	}

	$link = $list.Rows[1].Cells['Site']
	if ( $link -isnot [Windows.Forms.DataGridViewLinkCell] -or $link.Value -cne $rows[1].Url ) { throw 'No site link.' }
	if ( $list.Rows[2].Cells['Site'] -is [Windows.Forms.DataGridViewLinkCell] ) { throw 'Stopped site is clickable.' }
	$view.CopyUrl.PerformClick()
	if ( $copied -cne $rows[1].Url ) { throw 'Wrong URL copied.' }
	$before = $requests.Count
	$list.CurrentCell = $list.Rows[0].Cells['Workspace']
	$cell = $list.GetCellDisplayRectangle( $link.ColumnIndex, 1, $false )
	[AgentsTestMonitor]::Click( $list.Handle, $cell.Left + 12, $cell.Top + $cell.Height / 2 )
	if ( $requests.Count -ne $before + 1 -or $requests[-1].Action -ne 'Preview' -or $requests[-1].Options.Worker -ne 2 ) {
		throw 'Opening an unselected site did not target that worker exactly once.'
	}
	$list.CurrentCell = $list.Rows[1].Cells['Workspace']
	$command = $list.GetType().GetMethod( 'ProcessCmdKey', [Reflection.BindingFlags] 'Instance, NonPublic' )
	$keyArgs = [object[]] @( [Windows.Forms.Message]::new(), [Windows.Forms.Keys]::Enter )
	if ( -not $command.Invoke( $list, $keyArgs ) -or $requests.Count -ne $before + 2 -or
		$requests[-1].Action -ne 'Preview' -or $requests[-1].Options.Worker -ne 2 ) {
		throw 'Enter did not open the selected site.'
	}
	if ( $view.Path.Text -cne $rows[1].Site -or $view.Database.Text -cne $rows[1].Database ) {
		throw 'Worker details do not match the selected site.'
	}

	foreach ( $key in 'Inspect', 'Export' ) {
		$view[$key].PerformClick()
		if ( $requests[-1].Action -ne $key -or $requests[-1].Options.Worker -ne 2 ) { throw "Wrong worker for $key." }
	}
	$view.Copy.PerformClick()
	if ( $copied -ne $rows[1].Site ) { throw 'Wrong site path copied.' }
	$before = $requests.Count
	$view.Tools = @( 'mysql' )
	Update-UiServiceSelection
	Invoke-UiServiceAction 'Inspect'
	if ( $view.Inspect.Enabled -or -not $view.Export.Enabled -or $requests.Count -ne $before ) {
		throw 'A database without phpMyAdmin should allow export only.'
	}
	$view.Tools = $allTools
	$static = New-ServiceSample 'static' 1 'Running'
	$static.Php = $static.Mysql = $static.Redis = $false
	$static.Database = ''
	Set-UiServicesView -Rows @( [pscustomobject] $static ) -SelectSession 'static'
	Invoke-UiServiceAction 'Inspect'
	Invoke-UiServiceAction 'Export'
	if ( $view.Database.Text -cne 'None' -or $view.Detail.Text -notmatch '^nginx +' -or $view.Detail.Text -match 'Redis|PHP|MySQL' -or
		$list.Rows[0].Cells['Size'].Value -cne '-' -or $list.Rows[0].Cells['Tables'].Value -cne '-' -or
		$view.Export.Enabled -or $view.Inspect.Enabled -or -not $view.CopyUrl.Enabled -or $requests.Count -ne $before ) {
		throw 'A static site must expose its preview and omit database actions and statistics.'
	}
	$pending = New-ServiceSample 'starting' 1 'Running'
	$pending.State = 'Pending'
	Set-UiServicesView -Rows @( $pending; $rows[0] ) -SelectSession 'starting'
	if ( $view.Keep.Enabled -or $view.Copy.Enabled -or $view.CopyUrl.Enabled -or $view.Start.Enabled -or
		$view.Stop.Enabled -or $view.Inspect.Enabled -or $view.Export.Enabled -or $view.Purge.Enabled -or
		$list.Rows[0].Cells['Site'] -is [Windows.Forms.DataGridViewLinkCell] -or
		$list.Rows[1].Cells['Site'] -isnot [Windows.Forms.DataGridViewLinkCell] ) {
		throw 'A pending site must not expose actions or hide a running neighbor.'
	}
	Set-UiServicesView -Rows $rows -SelectSession 'first'
	$list.CurrentCell = $list.Rows[1].Cells[0]
	$commit = $view.Keep.GetType().GetMethod( 'OnSelectionChangeCommitted', [Reflection.BindingFlags] 'Instance, NonPublic' )
	$view.Keep.SelectedItem = 'Persistent'
	if ( $requests.Count -ne $before ) { throw 'Refreshing the storage selection wrote a change.' }
	$commit.Invoke( $view.Keep, @( [EventArgs]::Empty ) )
	if ( $requests.Count -ne $before + 1 -or $requests[-1].Action -ne 'Keep' -or -not $requests[-1].Options.Keep -or
		$view.Keep.Text -cne 'Temporary' ) { throw 'Keep changed without confirmation from Linux.' }

	$before = $requests.Count
	if ( $view.Storage.Text -notmatch 'Temporary' -or $view.Keep.AccessibleName -cne 'Storage' ) {
		throw 'A temporary environment must explain storage before stopping.'
	}
	$view.Stop.PerformClick()
	if ( $requests.Count -ne $before -or $question -notmatch 'first' -or $question -notmatch 'files and databases will be saved' ) { throw 'Stop bypassed cancellation.' }
	Set-UiServicesView -Busy -Message 'Updating...'
	Invoke-UiServiceAction 'Inspect'
	[void] $command.Invoke( $list, $keyArgs )
	if ( $view.Keep.Enabled -or $view.Inspect.Enabled -or $requests.Count -ne $before ) { throw 'Action during a pending job.' }
	$rows[1].Keep = $true
	$rows[1].Url  = ''
	$rows[0].Http = $false
	Set-UiServicesView -Rows @( $rows[1]; $rows[0]; $rows[2..7] ) -Message 'Ready'
	if ( $list.SelectedRows[0].Tag.Worker -ne 2 -or $view.Keep.Text -cne 'Persistent' -or $view.CopyUrl.Enabled ) {
		throw 'Refresh lost the selected worker or exposed a missing preview.'
	}
	if ( $list.Rows[1].Cells['Site'].Value -cne 'Off' -or
		$list.Rows[0].Cells['Site'] -is [Windows.Forms.DataGridViewLinkCell] ) { throw 'A stale URL survived a refresh.' }
	[void] $command.Invoke( $list, $keyArgs )
	if ( $requests.Count -ne $before ) { throw 'Enter opened a missing site.' }
	$list.CurrentCell = $list.Rows[2].Cells[0]
	if ( -not $view.Start.Enabled -or -not $view.Purge.Enabled -or $view.Inspect.Enabled -or $view.Export.Enabled ) {
		throw 'Wrong actions for stopped sessions.'
	}
	if ( $view.Storage.Text -notmatch 'Retained' -or -not $view.Delete.Enabled ) { throw 'Retention status is missing.' }
	$view.Purge.PerformClick()
	if ( $requests.Count -ne $before -or $question -notmatch 'saved' -or $question -notmatch 'Permanently delete' ) { throw 'Purge bypassed cancellation.' }
	$view.PurgeInactive.PerformClick()
	if ( $requests.Count -ne $before -or $question -match 'first|saved|partial' -or $question -notmatch 'older' ) {
		throw 'Wrong sessions in bulk purge confirmation.'
	}
	$script:confirm = $true
	$view.PurgeInactive.PerformClick()
	if ( ( $requests[-1].Options.SessionIds -join ',' ) -ne 'old,older' ) { throw 'Bulk purge targets changed.' }

	$list.CurrentCell = $list.Rows[6].Cells[0]
	if ( $view.Purge.Enabled -or $view.Start.Enabled -or -not $view.Stop.Enabled ) {
		throw 'Failed sessions must be stopped before resuming or purging.'
	}
	$view.Stop.PerformClick()
	if ( $requests[-1].Action -ne 'Stop' -or $requests[-1].Options.Session -ne 'partial' ) {
		throw 'Failed recovery targeted the wrong session.'
	}
	$rows[6].State = 'Stopped'
	Set-UiServicesView -Rows $rows -Message 'Stopped'
	if ( -not $view.Start.Enabled -or -not $view.Purge.Enabled ) { throw 'Recovered session cannot restart or purge.' }

	$fast = New-ServiceSample 'fast' 1 'Running'
	$fast.FastTests = $true
	$before = $requests.Count
	foreach ( $state in 'Running', 'Stopped' ) {
		$fast.State = $state
		Set-UiServicesView -Rows @( [pscustomobject] $fast; [pscustomobject] $rows[2] ) -SelectSession 'fast'
		if ( $view.Keep.Enabled -or $view.Keep.Text -cne 'Temporary (fast tests)' -or $view.Keep.Items.Count -ne 1 -or
			$view.Storage.Text -notmatch 'crash' -or $view.Storage.Text -notmatch 'persistent' ) {
			throw 'A fast environment must show its fixed profile and durability warning.'
		}
		$commit.Invoke( $view.Keep, @( [EventArgs]::Empty ) )
		$list.CurrentCell = $list.Rows[1].Cells[0]
		if ( -not $view.Keep.Enabled -or $view.Keep.Text -cne 'Persistent' -or $view.Keep.Items.Count -ne 2 -or
			$view.Keep.Items.Contains( 'Temporary (fast tests)' ) ) {
			throw 'Existing environments can change retention only.'
		}
		$commit.Invoke( $view.Keep, @( [EventArgs]::Empty ) )
	}
	if ( $requests.Count -ne $before ) { throw 'A refresh, unchanged selection or fast test wrote to the guest.' }
	$view.Keep.SelectedItem = 'Temporary'
	$commit.Invoke( $view.Keep, @( [EventArgs]::Empty ) )
	if ( $requests.Count -ne $before + 1 -or $requests[-1].Options.Keep -or $requests[-1].Options.Session -ne 'saved' ) {
		throw 'Changing a stopped environment back to temporary targeted the wrong environment.'
	}

	$many = @(foreach ( $i in 1..50 ) { New-ServiceSample "session-$i" 1 'Running' })
	$many[0].FastTests = $true
	$many[1].Keep      = $true
	Set-UiServicesView -Rows $many -Message 'Ready'
	if ( $view.Purge.Enabled -or $view.Inspect.Enabled -or $view.PurgeInactive.Enabled -or $view.Delete.Enabled ) { throw 'A vanished selection moved to another session.' }
	Set-UiServicesView -Rows $many -Message 'Ready' -SelectSession 'session-50'
	if ( $list.SelectedRows[0].Tag.Session -ne 'session-50' ) { throw 'New session not selected.' }
	$top = $list.FirstDisplayedScrollingRowIndex
	Set-UiServicesView -Rows $many -Message 'Refreshed'
	if ( $list.FirstDisplayedScrollingRowIndex -ne $top ) { throw 'Background update moved the selected worker.' }

	# Revisit the real tab with a warm inventory. Even a momentary Busy
	# transition disables the controls and moves keyboard focus.
	$script:quitting = $false
	$script:vmObserved = 'Online'
	$script:buttonChanges = 0
	$view.Refresh.Add_EnabledChanged({ ++$script:buttonChanges })
	$bounds = $list.Bounds
	$sync = [EventHandler] { Sync-UiServicePage }
	$script:tabs.Add_SelectedIndexChanged( $sync )
	try {
		foreach ( $visit in 1..5 ) {
			$script:tabs.SelectTab( 'Software' )
			$script:tabs.SelectTab( 'Servers' )
			[Windows.Forms.Application]::DoEvents()
		}
		if ( -not $script:servicePageActive -or $script:buttonChanges -or $list.Bounds -ne $bounds -or
			$list.FirstDisplayedScrollingRowIndex -ne $top -or $list.SelectedRows[0].Tag.Session -ne 'session-50' -or
			$footer.ActionText -ne 'Refreshed' ) {
			throw 'A cached Servers tab visit disturbed the table, status or buttons.'
		}
	} finally {
		$script:tabs.Remove_SelectedIndexChanged( $sync )
	}

	$dialog = New-UiServicePurgeDialog $many.Session

	try {
		$dialog.TopLevel = $false
		$dialog.Visible  = $true
		[Windows.Forms.Application]::DoEvents()
		$targets = $dialog.Tag.Targets

		if ( $dialog.AcceptButton -ne $dialog.CancelButton -or $targets.Lines.Count -ne 50 -or -not $targets.ReadOnly ) {
			throw 'Bulk purge must show every ID and default to Cancel.'
		}
	} finally {
		$dialog.Dispose()
	}

	foreach ( $width in 796, 624 ) {
		$height = if ( $width -eq 796 ) { 520 } else { 310 }
		$form.ClientSize = [Drawing.Size]::new( $width, $height )

		foreach ( $dpi in 96, 120, 144, 192, 96 ) {
			$scale = $dpi / 96.0
			[AgentsTestMonitor]::Change( $form.Handle, $dpi, 0, 0, ( $width * $scale ), ( $height * $scale ) )
			[AgentsWSL.AppTheme]::Apply( $form, ( $dpi -in 120, 192 ) )
			$list.SetDarkMode( ( $dpi -in 120, 192 ) )
			[Windows.Forms.Application]::DoEvents()
			$siteCell = $list.Rows[0].Cells['Site']
			if ( $siteCell.PreferredSize.Width -gt $list.Columns['Site'].Width -or
				$siteCell.LinkBehavior -ne 'AlwaysUnderline' -or
				$siteCell.LinkColor -eq $list.DefaultCellStyle.BackColor ) {
				throw "Site link was clipped or lacked a visible affordance at $dpi DPI."
			}
			$tab = $view.Page.Parent

			if ( @( $list.Controls | Where-Object { $_ -is [Windows.Forms.HScrollBar] -and $_.Visible } ).Count -or $tab.HorizontalScroll.Visible ) {
				throw "Unexpected horizontal scrolling at $dpi DPI."
			}

			if ( $width -eq 796 -and ( $tabs.RowCount -gt 1 -or $tab.VerticalScroll.Visible ) ) {
				throw "Unnecessary header wrap or page scrolling at $dpi DPI."
			}

			if ( $list.Height -lt 3 * $list.Font.Height -or $view.Details.Top -lt $list.Bottom ) {
				throw "Worker rows collapsed under their actions at $dpi DPI."
			}

			$bounds = $list.Bounds
			$picker = $view.Keep.Bounds

			foreach ( $index in 0, 1, 2 ) {
				$list.CurrentCell = $list.Rows[$index].Cells[0]
				[Windows.Forms.Application]::DoEvents()
				$hint   = $view.Storage
				$needed = [Windows.Forms.TextRenderer]::MeasureText(
					$hint.Text, $hint.Font, [Drawing.Size]::new( $hint.Width, 0 ), 'WordBreak, NoPrefix'
				)

				if ( $needed.Height -gt $hint.Height -or $hint.Text -cne $view.Keep.AccessibleDescription ) {
					throw "Storage help clipped or lost its accessible description at width $width, $dpi DPI."
				}
				$text = [Windows.Forms.TextRenderer]::MeasureText( $view.Keep.Text, $view.Keep.Font )
				if ( $list.Bounds -ne $bounds -or $view.Keep.Bounds -ne $picker -or
					$text.Width + [Windows.Forms.SystemInformation]::VerticalScrollBarWidth -gt $view.Keep.Width ) {
					throw "Storage selection moved the table or clipped $($view.Keep.Text) at width $width, $dpi DPI. List $bounds to $($list.Bounds), field $picker to $($view.Keep.Bounds), text $text."
				}
			}

			if ( $view.Status.Right -gt $view.PolicyHint.Left -or $view.PolicyHint.Right -gt $view.Header.ClientSize.Width -or
				$view.Toolbar.Bottom -gt $view.Header.Top -or $view.Availability.Right -lt $view.Toolbar.ClientSize.Width - 2 -or
				$view.PolicyHint.GetPreferredSize( [Drawing.Size]::new( $view.PolicyHint.Width, 0 ) ).Height -gt $view.PolicyHint.Height ) {
				throw "Server switch or guidance clipped at $width, $dpi DPI."
			}

			$previous = 0
			foreach ( $control in $view.Create, $view.Install, $view.Refresh, $view.Guide, $view.Availability ) {
				$left = $view.Toolbar.PointToClient( $control.PointToScreen( [Drawing.Point]::Empty ) ).X
				if ( $left -lt $previous -or ( $control -eq $view.Create -and $left -gt 8 * $scale ) ) {
					throw "Unexpected toolbar order at $width, $dpi DPI for $($control.Name)."
				}
				$previous = $left + $control.Width
			}
			if ( $view.Refresh.Size -ne $view.Guide.Size -or $view.Refresh.Width -ne $view.Create.Height -or
				$view.Refresh.Height -ne $view.Create.Height ) { throw "Inconsistent toolbar sizes at $dpi DPI." }

			foreach ( $button in $view.Availability, $view.Guide, $view.Create, $view.Install, $view.Refresh, $view.Delete, $view.Keep, $view.Start, $view.Stop ) {
				$area = $view.Page.RectangleToScreen( $view.Page.ClientRectangle )
				if ( -not $area.Contains( $button.Parent.RectangleToScreen( $button.Bounds ) ) -or
					-not $button.Parent.ClientRectangle.Contains( $button.Bounds ) ) {
					throw "Clipped $($button.Text) at width $width, $dpi DPI. $($button.Bounds) in $($button.Parent.Size), $area."
				}
			}

			foreach ( $control in $view.Status, $view.Details, $list ) {
				if ( $control.Height -lt $control.Font.Height -or $control.Bottom -gt $view.Page.ClientSize.Height ) {
					throw "Clipped control at $dpi DPI. $($control.Name) $($control.Bounds)"
				}
			}

			$geometry = @{}
			$size = "$width at $dpi DPI"
			Assert-ServiceLayout $view $geometry "populated list, $size"
			Set-UiServicesView -Busy
			Assert-ServiceLayout $view $geometry "refresh, $size"
			if ( $view.Keep.Text -ne 'Temporary' ) { throw "Refresh lost the storage choice at $size." }
			Set-UiServicesView -Rows @()
			Assert-ServiceLayout $view $geometry "empty list, $size"
			Set-UiServicesView -NeedsInstall -Tools @()
			Assert-ServiceLayout $view $geometry "missing tools, $size"
			Set-UiServicesView -Rows $many -Tools $allTools
			Assert-ServiceLayout $view $geometry "restored list, $size"
		}
	}
	$many[0].Url = 'http://127.0.0.1:1234@elsewhere/'
	Set-UiServicesView -Rows $many -SelectSession $many[0].Session
	if ( $view.CopyUrl.Enabled -or $list.Rows[0].Cells['Site'] -is [Windows.Forms.DataGridViewLinkCell] ) {
		throw 'An invalid guest URL became a link.'
	}
	Set-UiServicesView -Unavailable -Message 'Refresh to reconnect.'
	Assert-ServiceLayout $view $geometry 'offline'
	if ( $list.Rows.Count -or $view.CopyUrl.Enabled -or $view.Create.Enabled -or -not $view.Refresh.Enabled -or
		$view.Availability.Enabled -or $view.Install.Enabled ) {
		throw 'Offline view retained active workers or did not allow refresh.'
	}
	Write-Host 'PASS  Servers overview, example prompt, environment names, site actions, storage, deletion and mixed-DPI layout.'
} finally {
	$form.Dispose()
}
