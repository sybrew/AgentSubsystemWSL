@echo off
rem SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
rem SPDX-License-Identifier: MIT

setlocal
rem Let Windows PowerShell load its own modules when started from PowerShell 7.
set "PSModulePath="
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup.ps1" %*
set "setupresult=%errorlevel%"

if "%~1"=="" pause
exit /b %setupresult%
