# Off-screen desktop rendering fixture, with deterministic clock and sample values.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
$windows = Join-Path $PSScriptRoot '..\windows'
$sources = @(foreach ( $file in 'AgentsWSL.ResourceCharts.cs', 'AgentsWSL.FolderGrid.cs', 'AgentsWSL.Theme.cs' ) { Join-Path $windows $file })
Add-Type -Path $sources -ReferencedAssemblies 'System.Windows.Forms.dll','System.Drawing.dll','System.dll','Accessibility.dll'
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.Window.ps1')
. (Join-Path $PSScriptRoot '..\app\AgentsWSL.ResourceWindow.ps1')

function Assert-Chart ($Condition, [string]$Message) { if ( -not $Condition ) { throw $Message } }

function Get-UiProcessorCount { return $script:testProcessorCount }

function Get-UiHostMemoryBytes { return $script:testMemoryBytes }

$script:startupFixture = @{ Enabled = $true; Blocked = $false; Task = $null }
$script:startupWrites  = 0

function Get-AgentsSignInState { return $script:startupFixture }

function Set-AgentsSignInState ( $State, $Enabled ) {

	$script:startupWrites++
	$State.Enabled = $Enabled
}

function Assert-ResourceSettingsLayout ($Tab) {

	$limits = $script:processors.Parent
	$title  = $limits.Controls['ResourceLimitsTitle']
	$cpuTip = $limits.GetControlFromPosition(0, ($limits.GetRow($script:processors) + 1))
	$label  = $limits.GetControlFromPosition(0, ($limits.GetRow($script:memory) - 1))
	$note   = $script:headlessControl.Parent.Controls['HeadlessHint']
	Assert-Chart ($note -and $note.Visible -and $note.Text -like '*can keep Windows and your monitor awake*OLED burn-in*') 'The energy and OLED advice must be visible below the checkbox.'
	Assert-Chart ($script:headlessControl.AccessibleDescription.Contains($note.Text)) 'The checkbox must expose the same advice to assistive technology.'
	Assert-Chart ($limits.Padding.Left -ge 16 -and $label.Top - $cpuTip.Bottom -ge 14) 'The limits card needs an inset and a distinct gap between its CPU and memory fields.'
	Assert-Chart ($title.Left -eq $script:processors.Left -and $script:processors.Left -eq $script:shutdown.Left) 'Labels, dropdowns and Apply must share one left edge.'

	$Tab.ScrollControlIntoView($note)
	[Windows.Forms.Application]::DoEvents()
	$bounds = $Tab.RectangleToClient($note.RectangleToScreen($note.ClientRectangle))
	$height = $note.GetPreferredSize([Drawing.Size]::new($note.Width, 0)).Height
	Assert-Chart ($height -le $note.Height -and $Tab.ClientRectangle.Contains($bounds) -and -not $Tab.HorizontalScroll.Visible) "The headless hint should wrap and scroll into view. Note $bounds, viewport $($Tab.ClientRectangle), required height $height."
}

function Set-UiResourceStatus ([string]$State, [string]$Text, [string]$Detail) {
	$script:lastStatus = @{ State = $State; Text = $Text; Detail = $Detail }
}

function Assert-SamplingTransitions ($Samples) {

	$charts         = $script:resourceCharts
	$limits         = $script:processors.Parent
	$expectedCharts = $charts.Bounds
	$expectedLimits = $limits.Bounds
	$expectedApply  = $script:shutdown.RectangleToScreen($script:shutdown.ClientRectangle)

	foreach ( $phase in @(
		@{ State = 'Starting'; Text = 'Starting resource monitor'; Message = 'Checking whether agents is running...' },
		@{ State = 'Starting'; Text = 'Starting resource monitor'; Message = 'Reading Linux counters...' },
		@{ State = 'Running'; Text = 'Monitoring resources'; Message = '' },
		@{ State = 'Unavailable'; Text = 'Retrying resource monitor'; Message = 'Linux performance counters are unavailable. Retrying...' },
		@{ State = 'Stopped'; Text = 'Distro stopped'; Message = 'The agents distro is stopped.' },
		@{ State = 'Paused'; Text = 'Resource monitoring paused'; Message = 'Monitoring resumes after the sandbox update.' },
		@{ State = 'Starting'; Text = 'Starting resource monitor'; Message = 'Reading Linux counters...' },
		@{ State = 'Running'; Text = 'Monitoring resources'; Message = '' },
		@{ State = 'Stopping'; Text = 'WSL shutdown pending'; Message = 'Waiting for WSL shutdown.' }
	) ) {
		$history = @()

		if ( $phase.State -eq 'Running' ) {
			$history = $Samples
		}
		Update-UiResourceCharts @{ Now = 60.4; State = $phase.State; Samples = $history; Message = $phase.Message }
		[Windows.Forms.Application]::DoEvents()
		Assert-Chart ($charts.Bounds -eq $expectedCharts -and $limits.Bounds -eq $expectedLimits -and
					  $script:shutdown.RectangleToScreen($script:shutdown.ClientRectangle) -eq $expectedApply) "Sampling state $($phase.State) moved the Resources layout."
		Assert-Chart ($script:lastStatus.State -ceq $phase.State -and $script:lastStatus.Text -ceq $phase.Text -and
					  $script:lastStatus.Detail) "The footer lost the state or explanation for $($phase.State)."

		if ( $phase.State -eq 'Starting' ) {
			Assert-Chart ($script:lastStatus.Detail -ceq $phase.Message -and $charts.Memory.AccessibleDescription -match 'Waiting for samples') 'The footer should explain which startup step is running.'
		} elseif ( $phase.State -eq 'Running' ) {
			Assert-Chart ($charts.Memory.AccessibleDescription -match 'CPU  +18%') 'Resource readings did not return after reconnecting.'
		} else {
			Assert-Chart ($charts.Memory.AccessibleDescription -match 'No samples' -and
						  $charts.Memory.AccessibleDescription -notmatch 'CPU  +18%') 'An inactive monitor displayed a stale value.'
		}
	}
}

function Get-GridStart ($Chart) {

	# Locate the painted top rule away from the border and axis labels.
	$grid = if ( [Windows.Forms.SystemInformation]::HighContrast ) { [Drawing.SystemColors]::GrayText } else { [Drawing.Color]::FromArgb(64, 64, 64) }
	$image = [Drawing.Bitmap]::new($Chart.Width, $Chart.Height)

	try {
		$Chart.DrawToBitmap($image, $Chart.ClientRectangle)
		$mid = [int]($Chart.Width / 2)

		for ( $y = 2*$Chart.Font.Height; $y -lt 4*$Chart.Font.Height; $y++ ) {
			if ( $image.GetPixel($mid, $y).ToArgb() -ne $grid.ToArgb() ) {
				continue
			}

			$x = $mid

			while ( $x -gt 0 -and $image.GetPixel($x-1, $y).ToArgb() -eq $grid.ToArgb() ) {
				$x--
			}

			if ( $mid - $x -gt $Chart.Font.Height ) {
				return [Drawing.Point]::new($x, $y)
			}
		}
		throw 'Chart grid was not rendered.'
	} finally {
		$image.Dispose()
	}
}

function New-UiButton ($Text, $Name) {

	$b          = New-Object Windows.Forms.Button
	$b.AutoSize = $true
	$b.Text     = $Text
	$b.Name     = $Name

	return $b
}
# A transparent top-level form still activates. A child form keeps the native
# controls and layout events without participating in desktop activation.
$script:form = [Windows.Forms.Form]::new()

try {
	$script:form.TopLevel        = $false
	$script:form.FormBorderStyle = 'None'
	$script:form.Font            = [Drawing.SystemFonts]::MessageBoxFont
	$script:uiFont               = $script:form.Font
	$script:tabs                 = New-Object Windows.Forms.TabControl
	$script:tabs.Dock            = 'Fill'
	$script:activated            = $false
	$script:form.Add_Activated({ $script:activated = $true })
	$script:form.Controls.Add($script:tabs)
	$unit                   = $script:uiFont.Height
	$script:form.ClientSize = [Drawing.Size]::new(46 * $unit, 34 * $unit)
	$singleCpu              = New-UiCpuLimitEditor 1 0

	try {
		Assert-Chart (($singleCpu.Items -join '|') -ceq 'Default (1 virtual CPU)|1') 'A single-thread host offers Default and exactly one explicit CPU count.'
	} finally {
		$singleCpu.Dispose()
	}

	foreach ( $case in @(
		@{ Bytes = 0; Saved = ''; Count = 1 },
		@{ Bytes = 1536MB; Saved = ''; Count = 1 },
		@{ Bytes = 2GB; Saved = ''; Count = 2 },
		@{ Bytes = 2GB; Saved = '1536MB'; Count = 3 },
		@{ Bytes = 3GB; Saved = '2304MB'; Count = 5 },
		@{ Bytes = 3GB; Saved = '2305MB'; Count = 5 }
	) ) {
		$memoryChoices = New-UiMemoryLimitEditor $case.Bytes $case.Saved

		try {
			Assert-Chart ($memoryChoices.Items.Count -eq $case.Count) 'Only whole memory steps that fit the host and the saved value should appear.'

			if ( $case.Saved ) {
				Assert-Chart ($memoryChoices.SelectedIndex -eq $case.Count - 1 -and $memoryChoices.Text -ceq ($case.Saved + ' (saved)')) 'An existing below-minimum or off-grid limit must remain selected at its exact setting.'
			} else {
				Assert-Chart ($memoryChoices.SelectedIndex -eq 0) 'A small host keeps the WSL default available.'
			}
		} finally {
			$memoryChoices.Dispose()
		}
	}
	$script:testProcessorCount = 3
	$script:testMemoryBytes    = 4GB + 384MB
	$defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot '..\config\sandbox.psd1')
	Assert-Chart ($true -eq $defaults.Headless) 'A fresh installation should default to headless.'
	$script:config             = @{ Processors = 2; Memory = '4194304KB'; Headless = $false }
	New-UiResourcePage
	Assert-Chart (-not $script:headlessControl.Checked) 'Opening Resources must preserve an explicit choice to enable Linux GUI apps.'
	$oldTab = $script:tabs.TabPages[0]
	$script:tabs.TabPages.Remove($oldTab)
	$oldTab.Dispose()
	$script:config.Remove('Headless')
	New-UiResourcePage
	Assert-Chart (-not $script:form.TopLevel) 'The chart fixture must never open a desktop window.'
	$script:form.Visible = $true
	[Windows.Forms.Application]::DoEvents()
	Assert-Chart $script:tabs.IsHandleCreated 'Chart tests require native controls.'
	Assert-Chart ($script:headlessControl.Checked) 'Headless mode should be selected when the operator has not made a choice.'
	Assert-ResourceSettingsLayout $script:tabs.SelectedTab
	$script:tabs.SelectedTab.AutoScrollPosition = [Drawing.Point]::Empty
	$panels      = $script:resourceCharts
	$memoryChart = $panels.Memory
	$ioChart     = $panels.Throughput
	Assert-Chart ($memoryChart.Top -eq $ioChart.Top -and $memoryChart.Right -lt $ioChart.Left) 'At desktop width, both plots must be side by side.'
	Assert-Chart ($panels.ClientSize.Height -eq $memoryChart.Bottom -and $ioChart.Height -eq $memoryChart.Height) 'The charts should share the available height.'
	Assert-Chart ($script:processors.Text -ceq '2' -and $script:memory.Text -ceq '4 GiB') 'Opening Resources must map existing custom limits to their equivalent choices.'
	$limits     = $script:processors.Parent
	$memoryHint = $limits.GetControlFromPosition(0, ($limits.GetRow($script:memory) + 1))
	Assert-Chart ($memoryHint.Text -like '*6 GiB or more*Playwright*' -and
		$script:memory.AccessibleDescription.Contains($memoryHint.Text)) 'The memory recommendation must be visible and available through keyboard help.'
	$cpuRow   = $limits.GetRow($script:processors)
	$cpuLabel = $limits.GetControlFromPosition(0, ($cpuRow - 1))
	Assert-Chart ($cpuLabel.Text.Replace('&', '') -ceq 'Virtual CPUs' -and $script:processors.AccessibleName -ceq 'Virtual CPUs') 'The visible and accessible names must identify the virtual CPU setting.'

	foreach ( $inputBox in $script:processors, $script:memory ) {
		Assert-Chart ($inputBox -is [Windows.Forms.ComboBox] -and $inputBox.DropDownStyle -eq 'DropDownList' -and $inputBox.SelectedIndex -gt 0) 'A custom limit must be a selected native dropdown item.'
	}
	Assert-Chart (($script:processors.Items -join '|') -ceq 'Default (3 virtual CPUs)|1|2|3' -and
		$script:processors.AccessibleDescription -like '*logical processor*') 'The CPU dropdown must offer every available hardware thread count and explain the default.'
	Assert-Chart ($script:memory.Items[0] -ceq 'Default (2240 MiB)' -and $script:memory.Items.Count -eq 6) 'The exact default and the host-rounded maximum must be independent of the selected limit.'

	for ( $index = 1; $index -lt $script:memory.Items.Count; $index++ ) {
		$expectedGiB = 2 + ($index - 1) / 2
		Assert-Chart ($script:memory.Items[$index] -ceq ('{0:0.#} GiB' -f $expectedGiB)) "Memory choice $index must advance in exact 512 MiB steps."
	}
	$keepWarm = $script:tabs.Controls.Find('KeepWarm', $true)[0]
	$signIn   = $script:tabs.Controls.Find('StartAtSignIn', $true)[0]
	Assert-Chart ($signIn.Checked -and $signIn.Enabled -and $signIn.TabStop -and
		$signIn.Text -ceq 'Start AgentSubSystem when I sign in' -and $script:startupWrites -eq 0) 'Show the sign-in choice without changing it.'
	$click = [Windows.Forms.CheckBox].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
	[void]$click.Invoke($signIn, @([EventArgs]::Empty))
	Assert-Chart (-not $signIn.Checked -and -not $script:startupFixture.Enabled -and -not $keepWarm.Checked) 'Sign-in opt-out changed WSL or did not persist.'
	[void]$click.Invoke($signIn, @([EventArgs]::Empty))
	Assert-Chart ($signIn.Checked -and $script:startupFixture.Enabled -and $script:startupWrites -eq 2) 'Sign-in must be reversible in one session.'
	$script:startupFixture.Blocked = $true
	$script:startupFixture.Enabled = $false
	Update-UiSignIn
	Assert-Chart (-not $signIn.Checked -and $script:signInHint.Text -like '*Disabled by Windows*' -and $script:startupWrites -eq 2) 'External Startup apps changes must be respected.'
	$script:startupFixture.Blocked = $false
	Update-UiSignIn
	Assert-Chart (-not $keepWarm.Checked -and $keepWarm.Text -like '*agents distro*' -and
		$keepWarm.Parent.Controls['KeepWarmHint'].Text -like '*sign-in*Home or the tray menu*' -and
		$keepWarm.AccessibleDescription -like '*first launch*cancel*tray menu*five idle minutes*' -and
		$script:signInHint.Text -notlike '*without starting WSL*') 'Describe sign-in preparation, cancellation and the idle timeout after first use.'
	$help = [Windows.Forms.HelpEventArgs]::new([Drawing.Point]::Empty)
	[void][Windows.Forms.Control].GetMethod('OnHelpRequested', [Reflection.BindingFlags]'NonPublic,Instance').Invoke($keepWarm, @($help))
	Assert-Chart $help.Handled 'The background-start tooltip must also be available through keyboard help.'
	$samples = @(for ( $n = 0; $n -le 60; $n++ ) {
		[pscustomobject]@{ Time = [double]$n; CpuPercent = 18; MemoryUsedPercent = 61; PsiSomePercent = 10; PsiFullPercent = 3;
			NetRx = 2048; NetTx = 0; DiskRead = 4096; DiskWrite = $null; MemoryUsedBytes = 3GB; MemoryTotalBytes = 5GB }
	})
	Assert-SamplingTransitions $samples
	Update-UiResourceCharts @{ Now = 60.4; State = 'Running'; Samples = $samples; Message = '' }
	Assert-Chart ($memoryChart.AccessibleDescription -match 'CPU  +18%' -and $memoryChart.AccessibleDescription -match 'Full stalls  +3%' -and $memoryChart.AccessibleDescription -match '3 GiB / 5 GiB') 'The memory plot lost its live values or units.'
	Assert-Chart ($ioChart.AccessibleDescription -match 'Receive  +2 KiB/s' -and $ioChart.AccessibleDescription -match 'Send  +0 B/s' -and $ioChart.AccessibleDescription -match ('Disk write  +' + [char]0x2014)) 'The throughput readout must distinguish bytes per second, zero and unavailable.'

	foreach ( $chart in $memoryChart, $ioChart ) {
		$chart.BackColor = [Drawing.Color]::FromArgb(32, 32, 32)
		$chart.ForeColor = [Drawing.Color]::White
	}
	$origin = Get-GridStart $memoryChart
	Assert-Chart ((Get-GridStart $ioChart) -eq $origin) 'Both plots must start at the same offset inside each card.'
	$samples[-1].NetRx = 700MB
	Update-UiResourceCharts @{ Now = 60.4; State = 'Running'; Samples = $samples; Message = '' }
	Assert-Chart ((Get-GridStart $ioChart) -eq $origin) 'Changing the throughput unit must not move the time axis.'

	foreach ( $background in [Drawing.Color]::FromArgb(32, 32, 32), [Drawing.Color]::White ) {
		$memoryChart.BackColor = $background
		$memoryChart.ForeColor = if ( $background.R -lt 128 ) { [Drawing.Color]::White } else { [Drawing.Color]::Black }
		$pixels                = [Drawing.Bitmap]::new($memoryChart.Width, $memoryChart.Height)

		try {
			$memoryChart.DrawToBitmap($pixels, $memoryChart.ClientRectangle)

			if ( -not [Windows.Forms.SystemInformation]::HighContrast ) {
				# Count the traces inside the plot, away from labels and legend swatches.
				$colored = 0

				for ( $y = [int]($pixels.Height*0.28); $y -lt [int]($pixels.Height*0.66); $y+=1 ) {
					for ( $x = [int]($pixels.Width*0.25); $x -lt [int]($pixels.Width*0.85); $x+=2 ) {
						$pixel = $pixels.GetPixel($x, $y)

						if ( $pixel.GetSaturation() -gt 0.18 ) {
							$colored++
						}
					}
				}
				Assert-Chart ($colored -gt 30) 'Measured values must paint visible traces in the history area.'
			}
		} finally {
			$pixels.Dispose()
		}
	}
	$script:form.ClientSize = [Drawing.Size]::new(37 * $unit, 31 * $unit)
	[Windows.Forms.Application]::DoEvents()
	Assert-Chart ($ioChart.Top -gt $memoryChart.Bottom -and $ioChart.Left -eq $memoryChart.Left -and $panels.Height -ge $ioChart.Bottom) 'At narrow widths, both charts must be reachable in the stacked page.'
	Assert-SamplingTransitions $samples
	$oldSample    = [AgentsWSL.ResourceSample]@{ Time = 59; CpuPercent = 5 }
	$futureSample = [AgentsWSL.ResourceSample]@{ Time = 64; CpuPercent = 99 }
	$memoryChart.SetHistory(60, @($oldSample, $null, $futureSample), '')
	Assert-Chart ($memoryChart.AccessibleDescription -match 'CPU  +5%') 'The legend must use the latest reading inside the plotted interval.'
	Update-UiResourceCharts @{ Now = 66; State = 'Running'; Samples = $samples; Message = '' }
	Assert-Chart ($memoryChart.AccessibleDescription -match ('CPU  +' + [char]0x2014)) 'Old readings must not be reported as current.'
	Update-UiResourceCharts @{ Now = 70; State = 'Stopped'; Samples = @(); Message = 'agents is stopped.' }
	Assert-Chart ($script:lastStatus.Text -ceq 'Distro stopped' -and $ioChart.AccessibleDescription -match 'No samples') 'Stopped telemetry must clear readings and give its status.'

	foreach ( $scale in 1.0, 1.25, 1.5, 2.0 ) {
		$pair = New-Object AgentsWSL.ResourceChartPair
		$font = [Drawing.Font]::new($script:uiFont.FontFamily, $script:uiFont.Size * $scale)

		try {
			$script:form.Font = $font
			$script:form.ClientSize = [Drawing.Size]::new(37 * $unit, 31 * $unit)
			[Windows.Forms.Application]::DoEvents()
			Assert-ResourceSettingsLayout $script:tabs.SelectedTab
			$pair.Font      = $font
			$pair.BackColor = [Drawing.Color]::FromArgb(32, 32, 32)
			$pair.ForeColor = [Drawing.Color]::White
			$wide           = 46 * $font.Height
			$natural        = $pair.GetPreferredSize([Drawing.Size]::new($wide, 0))
			$pair.Size      = [Drawing.Size]::new($wide, $natural.Height+2*$font.Height)
			$pair.PerformLayout()
			Assert-Chart ($pair.Memory.Height -eq $pair.Height -and $pair.Memory.Top -eq $pair.Throughput.Top) "Extra chart space was lost at scale $scale."
			Assert-Chart ((Get-GridStart $pair.Memory) -eq (Get-GridStart $pair.Throughput)) "Plot axes diverged at scale $scale."
			$narrow    = $pair.GetPreferredSize([Drawing.Size]::new(19*$font.Height, 0))
			$pair.Size = $narrow
			$pair.PerformLayout()
			Assert-Chart ($pair.Memory.Height -gt $natural.Height -and $pair.Throughput.Bottom -eq $narrow.Height) "The stacked legend was not allocated enough space at scale $scale."
		} finally {
			$script:form.Font = $script:uiFont
			$pair.Dispose()
			$font.Dispose()
		}
	}
	Assert-Chart (-not $script:activated) 'The background chart fixture took focus.'
	'PASS  Responsive charts and limits, headless defaults and visible sleep advice, wrapping at 100-200% text size, stationary sampling states, aligned axes, dark/light rendering and stale samples.'
} finally {
	$script:form.Dispose()
}
