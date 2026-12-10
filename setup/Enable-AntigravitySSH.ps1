# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Preserve the original single-client setup and repair entry point.
[CmdletBinding()]
param([switch] $RepairClient)
& (Join-Path $PSScriptRoot 'Enable-AgentsSSH.ps1') -App antigravity -RepairClient:$RepairClient
