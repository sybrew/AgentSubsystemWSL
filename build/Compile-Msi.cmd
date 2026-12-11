@echo off
rem SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
rem SPDX-License-Identifier: MIT

setlocal
call "%ASS_VCVARS64%" >nul

if errorlevel 1 exit /b %errorlevel%

cl.exe /nologo /std:c++17 /EHsc /O2 /MT /W4 /WX /utf-8 /guard:cf /DUNICODE /D_UNICODE /LD "%ASS_BUILD%\MsiRuntimeCheck.cpp" /link /INCREMENTAL:NO /GUARD:CF /OUT:MsiRuntimeCheck.dll /EXPORT:CheckRuntimeFiles msi.lib
exit /b %errorlevel%
