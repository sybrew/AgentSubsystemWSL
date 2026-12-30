# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

function Set-UiWorkspaceFeedback ( $Model, [string] $Message ) {

	$Model.Feedback.Text    = $Message
	$Model.Feedback.Visible = [bool] $Message
	$Model.Hint.Visible     = -not $Message
}

function Resize-UiWorkspaceList ( $List ) {

	$width = [Math]::Max( 0, $List.ViewportWidth - 1 )
	if ( $List.Tag -or -not $width ) { return }

	# Native scrollbars can resize the list again while its columns are changing.
	$List.Tag = $true
	try {
		if ( $List.Columns.Count -eq 1 ) {
			if ( $List.Columns[0].Width -ne $width ) { $List.Columns[0].Width = $width }
		} else {
			$first = [int] ( $width * 0.55 )
			if ( $List.Columns[0].Width -ne $first ) { $List.Columns[0].Width = $first }
			if ( $List.Columns[1].Width -ne $width - $first ) { $List.Columns[1].Width = $width - $first }
		}
	} finally { $List.Tag = $false }
}

function New-UiWorkspaceList ( [string] $Name, [string] $Label, [string[]] $Columns ) {

	$list                   = [AgentsWSL.ThemeListView]::new()
	$list.Name              = $Name
	$list.AccessibleName    = $Label
	$list.Dock              = 'Fill'
	$list.Margin            = [Windows.Forms.Padding]::Empty
	$list.View              = 'Details'
	$list.FullRowSelect     = $true
	$list.HideSelection     = $false
	$list.ShowItemToolTips  = $true
	$list.MultiSelect       = $false
	$list.HeaderStyle       = if ( $Columns.Count -eq 1 ) { 'None' } else { 'Nonclickable' }

	foreach ( $column in $Columns ) {
		[void] $list.Columns.Add( $column )
	}
	$list.Add_Resize({ param( $sender, $eventArgs ) Resize-UiWorkspaceList $sender })

	return $list
}

function Add-UiWorkspaceDraft ( $Model, $Original = $null ) {

	# Keep identity with the row, even when two drafts exchange names.
	$draft = @{ Original = $Original; Name = ''; Folders = @() }
	if ( $Original ) {
		$draft.Name    = $Original.Name
		$draft.Folders = @($Original.Folders)
	}
	$title = if ( $draft.Name ) { $draft.Name } else { 'New workspace' }
	$item  = $Model.Groups.Items.Add( $title )
	$item.ToolTipText = $title
	$item.Tag         = $draft
	return $item
}

function Update-UiWorkspaceActions ( $Model ) {

	$draft = $Model.Current.Tag
	$Model.New.Enabled    = [bool] $draft.Name -and [bool] $draft.Folders
	$Model.Delete.Enabled = $Model.Groups.Items.Count -gt 1 -or $draft.Name -or $draft.Folders
}

function Update-UiWorkspaceMembers ( $Model ) {

	$list = $Model.Members
	$list.BeginUpdate()
	try {
		$list.Items.Clear()
		foreach ( $folder in $Model.Current.Tag.Folders ) {
			$item = $list.Items.Add( $folder.Windows )
			[void] $item.SubItems.Add( $folder.Mount )
			$item.ToolTipText = $folder.Windows + [Environment]::NewLine + $folder.Mount
		}
	} finally {
		$list.EndUpdate()
	}
	Resize-UiWorkspaceList $list
	$Model.Remove.Enabled = $false
	Update-UiWorkspaceActions $Model
}

function Select-UiWorkspaceDraft ( $Model, $Item ) {

	$Model.Current = $Item
	$Item.Selected = $Item.Focused = $true
	$Item.EnsureVisible()
	$Model.Name.Text = $Item.Tag.Name
	Update-UiWorkspaceMembers $Model
	Set-UiWorkspaceFeedback $Model ''
}

function Select-UiWorkspaceFolders ( $Dialog ) {

	$model = $Dialog.Tag
	if ( -not $model.Config.Folders ) { throw 'Share a folder in Folder access first.' }
	$start = $model.Config.Folders[0].Windows
	$validate = {
		param( $paths )
		# Validate the complete selection inside the picker so a mistake keeps it open.
		try {
			$seen = [Collections.Generic.HashSet[string]]::new( [StringComparer]::OrdinalIgnoreCase )
			foreach ( $entry in $model.Current.Tag.Folders ) { [void] $seen.Add( $entry.Windows ) }
			$batch = foreach ( $path in $paths ) {
				$folder = New-AgentsWorkspaceFolder $model.Config $path
				if ( -not $seen.Add( $folder.Windows ) ) { throw 'This workspace already includes that folder.' }
				$folder
			}
			$model.Selection = @($batch)
			return ''
		} catch { return $_.Exception.Message }
	}
	$chosen = [AgentsFolderDialog]::Pick( $Dialog.Handle, 'Choose folders within shared folders', $start, $validate )
	if ( $chosen ) { return $model.Selection }
}

function Save-UiWorkspaceDrafts ( $Dialog ) {

	$model = $Dialog.Tag
	$names = [Collections.Generic.HashSet[string]]::new( [StringComparer]::OrdinalIgnoreCase )
	$drafts = @()
	$updates = @()
	$active = ''

	foreach ( $item in $model.Groups.Items ) {
		$draft = $item.Tag
		if ( $model.Groups.Items.Count -eq 1 -and $model.DeletedLast -and -not $draft.Name -and -not $draft.Folders ) {
			break
		}

		try {
			$entry = New-AgentsNamedWorkspace $model.Config $draft.Name $draft.Folders -Original $draft.Original
			if ( -not $names.Add( $entry.Name ) ) { throw 'Choose a different name. A workspace already uses this name.' }
			$drafts += $entry
			if ( $item -eq $model.Current ) { $active = $entry.Name }
			if ( $draft.Original ) {
				# Saving the current group again also retries a missed live update.
				$before = New-AgentsNamedWorkspace $model.Config $draft.Original.Name $draft.Original.Folders -Original $draft.Original
				if ( $item -eq $model.Current -or (Get-AgentsWorkspaceRevision $entry) -cne (Get-AgentsWorkspaceRevision $before) ) {
					$updates += $entry
				}
			}
		} catch {
			Select-UiWorkspaceDraft $model $item
			[void] $model.Name.Focus()
			Set-UiWorkspaceFeedback $model $_.Exception.Message
			return
		}
	}

	try {
		# Editor defaults can be changed independently while this dialog is open.
		$config = Read-UiConfig
		foreach ( $key in 'NamedWorkspaces', 'ActiveWorkspace', 'Folders' ) {
			if ( (ConvertTo-AgentsDataLiteral $model.Config[$key]) -cne (ConvertTo-AgentsDataLiteral $config[$key]) ) {
				throw 'Workspaces or shared folders changed. Reopen Workspaces to load the latest settings.'
			}
		}

		$config['NamedWorkspaces'] = $drafts
		$config['ActiveWorkspace'] = $active
		Save-SandboxConfig $config $script:configPath -ExpectedHash $config.AgentsUiRevision
		$model.Updates = $updates
		$Dialog.DialogResult = 'OK'
	} catch {
		Set-UiWorkspaceFeedback $model $_.Exception.Message
		[void] $model.Feedback.Focus()
	}
}

function Set-UiWorkspaceManagerSize ( $Dialog ) {

	$model = $Dialog.Tag
	$area  = [Windows.Forms.Screen]::GetWorkingArea( $Dialog )
	$frame = $Dialog.Size - $Dialog.ClientSize
	$line  = $Dialog.Font.Height
	$left  = [Math]::Max( 10 * $line, $model.LeftActions.GetPreferredSize( [Drawing.Size]::Empty ).Width )
	$right = [Math]::Max( 17 * $line, $model.RightActions.GetPreferredSize( [Drawing.Size]::Empty ).Width )
	$model.Body.ColumnStyles[0].Width = $left + $model.Groups.Parent.Margin.Horizontal

	# Reserve the wrapped hint at the narrowest usable width, even while showing an error.
	$outer = $model.Layout.Padding.Horizontal + $frame.Width
	$inner = [Math]::Max( $model.Footer.PreferredSize.Width, [int] $model.Body.ColumnStyles[0].Width + $right )
	$space = [Drawing.Size]::new( [Math]::Max( 1, [Math]::Min( $inner, $area.Width - $outer ) ), 32767 )
	$flags = [Windows.Forms.TextFormatFlags]'WordBreak,NoPrefix'
	$hint  = [Windows.Forms.TextRenderer]::MeasureText( $model.Hint.Text, $model.Hint.Font, $space, $flags )
	$model.Notice.Height = [Math]::Max( 2 * $line, $hint.Height ) + [int]( 6 * $Dialog.MonitorDpi / 96.0 )
	$width  = $inner + $outer
	$height = 17 * $line + $model.Layout.Padding.Vertical + $frame.Height + $model.Notice.Height
	$Dialog.MinimumSize = [Drawing.Size]::new( [Math]::Min( $area.Width, [int] $width ), [Math]::Min( $area.Height, $height ) )
	$Dialog.Width  = [Math]::Min( $area.Width, $Dialog.Width )
	$Dialog.Height = [Math]::Min( $area.Height, $Dialog.Height )
	$Dialog.Left   = [Math]::Max( $area.Left, [Math]::Min( $Dialog.Left, $area.Right - $Dialog.Width ) )
	$Dialog.Top    = [Math]::Max( $area.Top, [Math]::Min( $Dialog.Top, $area.Bottom - $Dialog.Height ) )
	Resize-UiWorkspaceList $model.Groups
	Resize-UiWorkspaceList $model.Members
}

function Show-UiNamedWorkspaces {

	$dialog = [AgentsWSL.MonitorAwareForm]::new()
	$script:namedWorkspacesDialog = $dialog
	try {
		$dialog.SuspendLayout()
		Initialize-UiHomeDialog $dialog 'Workspaces'
		$dialog.ClientSize = [Drawing.Size]::new( 690, 390 )
		$layout = New-UiHomeDialogLayout
		$dialog.Controls.Add( $layout )
		$notice              = [Windows.Forms.Panel]::new()
		$notice.Anchor       = 'Left,Right'
		$notice.Margin       = [Windows.Forms.Padding]::new( 0, 0, 0, 8 )
		$hint                = New-UiLabel 'Open shared folders together in editors and terminals. To change permissions, use Folder access.'
		$hint.AutoSize       = $false
		$hint.Dock           = 'Fill'
		$feedback            = [Windows.Forms.RichTextBox]::new()
		$feedback.Name       = 'WorkspaceError'
		$feedback.AccessibleName = 'Workspace error'
		$feedback.Dock       = 'Fill'
		$feedback.ReadOnly   = $true
		$feedback.DetectUrls = $false
		$feedback.ScrollBars = 'Vertical'
		$feedback.BorderStyle = 'None'
		$feedback.Visible    = $false
		$notice.Controls.AddRange( @($hint, $feedback) )
		Add-UiLine $layout $notice

		$body             = [Windows.Forms.TableLayoutPanel]::new()
		$body.Dock        = 'Fill'
		$body.Margin      = [Windows.Forms.Padding]::Empty
		$body.ColumnCount = 2
		[void] $body.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Absolute', 180 ) )
		[void] $body.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
		[void] $body.RowStyles.Add( [Windows.Forms.RowStyle]::new( 'Percent', 100 ) )
		Add-UiLine $layout $body -Fill

		$left         = New-UiHomeDialogLayout
		$right        = New-UiHomeDialogLayout
		$left.Padding = $right.Padding = $right.Margin = [Windows.Forms.Padding]::Empty
		$left.Margin  = [Windows.Forms.Padding]::new( 0, 0, 18, 0 )
		$body.Controls.Add( $left, 0, 0 )
		$body.Controls.Add( $right, 1, 0 )

		$groups  = New-UiWorkspaceList 'WorkspaceList' 'Workspaces' @('Workspaces')
		$members = New-UiWorkspaceList 'WorkspaceFolders' 'Folders in workspace' @('Windows folder', 'WSL path')
		$title        = New-UiLabel 'Workspaces'
		$title.Margin = [Windows.Forms.Padding]::new( 0, 0, 0, 6 )
		Add-UiLine $left $title
		Add-UiLine $left $groups -Fill
		$label        = New-UiLabel 'Workspace name'
		$label.Margin = $title.Margin
		Add-UiLine $right $label
		$name                = [Windows.Forms.TextBox]::new()
		$name.Name           = 'WorkspaceName'
		$name.AccessibleName = $label.Text
		$name.Dock           = 'Fill'
		$name.Margin         = [Windows.Forms.Padding]::new( 0, 0, 0, 12 )
		Add-UiLine $right ( [AgentsWSL.TextEditorFrame]::new( $name, 1 ) )
		Add-UiLine $right $members -Fill

		$new      = New-UiButton '+ New' 'NewWorkspace'
		$delete   = New-UiButton 'Delete' 'DeleteWorkspace'
		$add      = New-UiButton '+ Add folders' 'AddWorkspaceFolders'
		$remove   = New-UiButton 'Remove' 'RemoveWorkspaceFolder'
		$defaults = New-UiButton 'Editor defaults...' 'EditorDefaults'
		Set-UiSettingHelp $new 'Create a workspace.'
		Set-UiSettingHelp $delete 'Remove this workspace from the list when you save. Files and permissions stay the same.'
		Set-UiSettingHelp $add 'Choose one or more shared folders or their subfolders. Hold Ctrl or Shift to select several.'
		Set-UiSettingHelp $remove 'Remove the selected folder from this workspace. Folder access stays the same.'
		Set-UiSettingHelp $defaults 'Choose a starting folder for each SSH editor when no workspace is selected.'

		$leftActions = New-UiLine
		$rightActions = New-UiLine
		$leftActions.Margin = $rightActions.Margin = [Windows.Forms.Padding]::new( 0, 8, 0, 0 )
		$leftActions.WrapContents = $rightActions.WrapContents = $false
		$new.Margin = $add.Margin = [Windows.Forms.Padding]::new( 0, 0, 8, 0 )
		$delete.Margin = $remove.Margin = [Windows.Forms.Padding]::Empty
		$leftActions.Controls.AddRange( @($new, $delete) )
		$rightActions.Controls.AddRange( @($add, $remove) )
		Add-UiLine $left $leftActions
		Add-UiLine $right $rightActions

		$actions = New-UiHomeDialogActions
		$save    = New-UiButton 'Save' 'SaveNamedWorkspaces'
		$cancel  = New-UiButton 'Cancel' 'CancelNamedWorkspaces'
		$cancel.DialogResult = 'Cancel'
		Set-UiHomeDialogActionStyle $cancel -Trailing
		Set-UiHomeDialogActionStyle $save
		Set-UiHomeDialogActionStyle $defaults
		$footer = [Windows.Forms.TableLayoutPanel]::new()
		$footer.Dock       = 'Fill'
		$footer.AutoSize   = $true
		$footer.Margin     = [Windows.Forms.Padding]::new( 0, 16, 0, 0 )
		$footer.ColumnCount = 2
		[void] $footer.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'AutoSize' ) )
		[void] $footer.ColumnStyles.Add( [Windows.Forms.ColumnStyle]::new( 'Percent', 100 ) )
		$save.TabIndex     = 0
		$cancel.TabIndex   = 1
		$actions.Margin    = [Windows.Forms.Padding]::Empty
		$actions.Controls.AddRange( @($cancel, $save) )
		$footer.Controls.Add( $defaults, 0, 0 )
		$footer.Controls.Add( $actions, 1, 0 )
		Add-UiLine $layout $footer

		$config = Read-UiConfig
		$dialog.Tag = @{
			Config = $config; Name = $name; Groups = $groups; Members = $members; Remove = $remove
			New = $new; Delete = $delete
			Hint = $hint; Feedback = $feedback; Notice = $notice; Layout = $layout; Body = $body; Footer = $footer
			LeftActions = $leftActions; RightActions = $rightActions; Current = $null; DeletedLast = $false
		}
		$groups.Add_ItemSelectionChanged({
			param( $sender, $eventArgs )
			$model = $sender.FindForm().Tag
			if ( $eventArgs.IsSelected -and $model.Current -ne $eventArgs.Item ) {
				Select-UiWorkspaceDraft $model $eventArgs.Item
			}
		})
		$name.Add_TextChanged({
			param( $sender, $eventArgs )
			$model = $sender.FindForm().Tag
			$item = $model.Current
			$item.Tag.Name = $sender.Text
			$item.Text = if ( $sender.Text ) { $sender.Text } else { 'New workspace' }
			$item.ToolTipText = $item.Text
			Update-UiWorkspaceActions $model
			Set-UiWorkspaceFeedback $model ''
		})
		$new.Add_Click({
			param( $sender, $eventArgs )
			$model = $sender.FindForm().Tag
			Select-UiWorkspaceDraft $model (Add-UiWorkspaceDraft $model)
			Resize-UiWorkspaceList $model.Groups
			[void] $model.Name.Focus()
		})
		$delete.Add_Click({
			param( $sender, $eventArgs )
			$model = $sender.FindForm().Tag
			$index = $model.Current.Index
			$model.Current.Remove()
			$remaining = $model.Groups.Items.Count
			if ( $remaining ) {
				Select-UiWorkspaceDraft $model $model.Groups.Items[[Math]::Min( $index, $remaining - 1 )]
			} else {
				$model.DeletedLast = $true
				Select-UiWorkspaceDraft $model (Add-UiWorkspaceDraft $model)
			}
			Resize-UiWorkspaceList $model.Groups
			[void] $model.Name.Focus()
		})
		$members.Add_SelectedIndexChanged({
			param( $sender, $eventArgs )
			$sender.FindForm().Tag.Remove.Enabled = $sender.SelectedIndices.Count -gt 0
		})
		$add.Add_Click({
			param( $sender, $eventArgs )
			$owner = $sender.FindForm()
			$model = $owner.Tag
			try {
				$chosen = @(Select-UiWorkspaceFolders $owner)
				if ( $chosen.Count ) {
					$model.Current.Tag.Folders += $chosen
					Update-UiWorkspaceMembers $model
					Set-UiWorkspaceFeedback $model ''
					$model.Members.Items[$model.Members.Items.Count - 1].EnsureVisible()
				}
			} catch { Set-UiWorkspaceFeedback $model $_.Exception.Message }
		})
		$remove.Add_Click({
			param( $sender, $eventArgs )
			$model = $sender.FindForm().Tag
			if ( -not $model.Members.SelectedIndices.Count ) { return }
			$index = $model.Members.SelectedIndices[0]
			$rows = [Collections.Generic.List[object]]::new()
			$rows.AddRange( $model.Current.Tag.Folders )
			$rows.RemoveAt( $index )
			$model.Current.Tag.Folders = $rows.ToArray()
			Update-UiWorkspaceMembers $model
			if ( $rows.Count ) {
				$model.Members.Items[[Math]::Min( $index, $rows.Count - 1 )].Selected = $true
				[void] $model.Members.Focus()
			}
		})
		$defaults.Add_Click({
			param( $sender, $eventArgs )
			try { Show-UiWorkspaceDialog $sender.FindForm() }
			catch { Set-UiWorkspaceFeedback $sender.FindForm().Tag $_.Exception.Message }
		})
		$save.Add_Click({ param( $sender, $eventArgs ) Save-UiWorkspaceDrafts $sender.FindForm() })
		$dialog.Add_Load({
			param( $owner, $eventArgs )
			$model = $owner.Tag
			$initial = $null
			foreach ( $group in $model.Config['NamedWorkspaces'] ) {
				$row = Add-UiWorkspaceDraft $model $group
				if ( $group.Name -eq $model.Config['ActiveWorkspace'] ) { $initial = $row }
			}
			if ( -not $model.Groups.Items.Count ) { $initial = Add-UiWorkspaceDraft $model }
			if ( -not $initial ) { $initial = $model.Groups.Items[0] }
			Select-UiWorkspaceDraft $model $initial
			Set-UiWorkspaceManagerSize $owner
			$owner.ActiveControl = if ( $initial.Tag.Name ) { $model.Groups } else { $model.Name }
		})
		$dialog.Add_MonitorMetricsChanged({ param( $sender, $eventArgs ) Set-UiWorkspaceManagerSize $sender })
		$dialog.AcceptButton = $save
		$dialog.CancelButton = $cancel
		Set-UiHomeDialogTheme ((Get-UiThemeMode) -eq 'Dark')
		$dialog.ResumeLayout( $true )

		if ( $dialog.ShowDialog( $script:form ) -eq 'OK' ) {
			return $dialog.Tag.Updates
		}
	} finally {
		$script:namedWorkspacesDialog = $null
		$dialog.Dispose()
	}
}
