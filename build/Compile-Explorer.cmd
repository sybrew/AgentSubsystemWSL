@echo off
rem SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
rem SPDX-License-Identifier: MIT

setlocal
call "%ASS_VCVARS64%" >nul

if errorlevel 1 exit /b %errorlevel%

cl.exe /nologo /std:c++17 /EHsc /O2 /MT /W4 /WX /utf-8 /guard:cf /DUNICODE /D_UNICODE /LD "%ASS_BUILD%\..\windows\ExplorerCommand.cpp" /link /INCREMENTAL:NO /GUARD:CF /OUT:payload\ExplorerCommand.dll /IMPLIB:ExplorerCommand.lib /EXPORT:DllCanUnloadNow /EXPORT:DllGetClassObject ole32.lib shell32.lib shlwapi.lib advapi32.lib user32.lib uuid.lib runtimeobject.lib

if errorlevel 1 exit /b %errorlevel%

cl.exe /nologo /O2 /MT /W4 /WX /utf-8 /guard:cf /DUNICODE /D_UNICODE "%ASS_BUILD%\ExplorerHost.cpp" /link /SUBSYSTEM:WINDOWS /INCREMENTAL:NO /GUARD:CF /OUT:payload\ExplorerHost.exe
exit /b %errorlevel%
