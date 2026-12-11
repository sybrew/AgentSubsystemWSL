// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

#include <windows.h>
#include <msiquery.h>
#include <string>
#include "MsiSshAdapter.h"

namespace {
	bool IsInUse( const std::wstring &path ) {

		// Request only the right to write existing data. The probe never writes, creates or truncates.
		HANDLE file = CreateFileW( path.c_str(), FILE_WRITE_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
			nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr );

		if ( file != INVALID_HANDLE_VALUE ) {
			CloseHandle( file );

			return false;
		}
		DWORD error = GetLastError();

		// Let Windows Installer handle missing files, genuine permission errors and other I/O failures.
		return error == ERROR_SHARING_VIOLATION || error == ERROR_LOCK_VIOLATION || error == ERROR_USER_MAPPED_FILE;
	}

	UINT CheckFiles( MSIHANDLE install ) {

		WCHAR empty[] = L"";
		DWORD length = 0;
		UINT result = MsiGetTargetPathW( install, L"INSTALLDIR", empty, &length );
		if ( result != ERROR_MORE_DATA || !length ) return ERROR_INSTALL_FAILURE;

		std::wstring directory( ++length, L'\0' );
		result = MsiGetTargetPathW( install, L"INSTALLDIR", &directory[0], &length );
		if ( result != ERROR_SUCCESS ) return ERROR_INSTALL_FAILURE;
		directory.resize( length );
		if ( directory.back() != L'\\' ) directory += L'\\';
		const auto launcher = directory + L"AgentsWSL.exe";
		const auto adapter  = directory + L"AgentsWSL-OpenSSH.exe";

		for ( ;; ) {
			const bool ssh = !PrepareSshAdapter( adapter, IsInUse( adapter ) );
			// Leave the tray available if the SSH adapter cannot yet be replaced.
			if ( !ssh && IsInUse( launcher ) && MsiDoActionW( install, L"CloseRunningTray" ) != ERROR_SUCCESS ) return ERROR_INSTALL_FAILURE;
			const bool app = !ssh && IsInUse( launcher );
			if ( !app && !ssh ) return ERROR_SUCCESS;

			std::wstring notice;
			if ( app ) {
				notice = L"AgentSubSystem is busy. Finish the current operation or close any open dialogs, then try again.";
			}
			if ( ssh ) {
				if ( app ) notice += L"\r\n\r\n";
				notice += L"Setup could not replace the SSH adapter while keeping existing sessions connected.";
			}

			PMSIHANDLE message = MsiCreateRecord( 0 );
			if ( !message || MsiRecordSetStringW( message, 0, notice.c_str() ) != ERROR_SUCCESS ) return ERROR_INSTALL_FAILURE;

			WCHAR level[12] = {};
			DWORD size = ARRAYSIZE( level );
			if ( MsiGetPropertyW( install, L"UILevel", level, &size ) != ERROR_SUCCESS ) return ERROR_INSTALL_FAILURE;
			if ( wcstoul( level, nullptr, 10 ) <= INSTALLUILEVEL_NONE ) {
				// Quiet deployment logs may collect only errors. Keep the remedy visible there too.
				MsiProcessMessage( install, INSTALLMESSAGE_ERROR, message );

				return ERROR_INSTALL_FAILURE;
			}

			notice += L"\r\n\r\nChoose Retry when you're ready to continue.";
			if ( MsiRecordSetStringW( message, 0, notice.c_str() ) != ERROR_SUCCESS ) return ERROR_INSTALL_FAILURE;

			auto kind = static_cast<INSTALLMESSAGE>( INSTALLMESSAGE_USER | MB_RETRYCANCEL | MB_ICONWARNING );
			int answer = MsiProcessMessage( install, kind, message );
			if ( answer == IDCANCEL ) return ERROR_INSTALL_USEREXIT;
			if ( answer != IDRETRY ) return ERROR_INSTALL_FAILURE;
		}
	}
}

extern "C" UINT WINAPI CheckRuntimeFiles( MSIHANDLE install ) {

	try {
		return CheckFiles( install );
	} catch ( ... ) {
		return ERROR_INSTALL_FAILURE;
	}
}
