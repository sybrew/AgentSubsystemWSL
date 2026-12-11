// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

#pragma once
#include <windows.h>
#include <objbase.h>
#include <string>
#pragma comment( lib, "ole32.lib" )

namespace {
	// Windows keeps an executing image mapped until its last process exits. Only reap
	// backup images named by setup. A still-mapped image will reject DeleteFile.
	void CleanSshBackups( const std::wstring &directory ) {

		WIN32_FIND_DATAW entry = {};
		HANDLE search = FindFirstFileW( ( directory + L"\\*.previous" ).c_str(), &entry );
		if ( search == INVALID_HANDLE_VALUE ) return;

		do {
			std::wstring name = entry.cFileName;
			GUID id = {};
			if ( !( entry.dwFileAttributes & ( FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT ) ) &&
				name.size() == 47 && name.substr( 38 ) == L".previous" &&
				SUCCEEDED( CLSIDFromString( name.substr( 0, 38 ).c_str(), &id ) ) ) {
				DeleteFileW( ( directory + L"\\" + name ).c_str() );
			}
		} while ( FindNextFileW( search, &entry ) );
		FindClose( search );
	}

	bool PrepareSshAdapter( const std::wstring &adapter, bool inUse ) {

		const auto directory = adapter.substr( 0, adapter.find_last_of( L"\\" ) ) + L"\\.agentswsl-ssh-update";
		if ( inUse && !CreateDirectoryW( directory.c_str(), nullptr ) && GetLastError() != ERROR_ALREADY_EXISTS )
			return false;

		DWORD attributes = GetFileAttributesW( directory.c_str() );
		if ( attributes == INVALID_FILE_ATTRIBUTES || !( attributes & FILE_ATTRIBUTE_DIRECTORY ) ||
			( attributes & FILE_ATTRIBUTE_REPARSE_POINT ) ) return !inUse;

		attributes = GetFileAttributesW( adapter.c_str() );
		if ( attributes == INVALID_FILE_ATTRIBUTES || ( attributes & ( FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT ) ) )
			return !inUse;

		CleanSshBackups( directory );
		if ( !inUse ) {
			RemoveDirectoryW( directory.c_str() );
			return true;
		}

		GUID id = {};
		wchar_t name[39] = {};
		if ( FAILED( CoCreateGuid( &id ) ) || !StringFromGUID2( id, name, ARRAYSIZE( name ) ) ) return false;
		const auto stem = directory + L"\\" + name;
		const auto copy = stem + L".tmp";
		const auto backup = stem + L".previous";
		if ( !CopyFileW( adapter.c_str(), copy.c_str(), TRUE ) ) return false;

		// Put the same bytes back at the installed path, preserving its ACL. Windows
		// keeps existing SSH streams attached to the original image. MSI can now
		// update or roll back the file using its normal component rules.
		if ( ReplaceFileW( adapter.c_str(), copy.c_str(), backup.c_str(), 0, nullptr, nullptr ) ) {
			DeleteFileW( backup.c_str() );
			RemoveDirectoryW( directory.c_str() );
			return true;
		}

		if ( GetLastError() == ERROR_UNABLE_TO_MOVE_REPLACEMENT_2 )
			MoveFileW( backup.c_str(), adapter.c_str() );
		DeleteFileW( copy.c_str() );
		RemoveDirectoryW( directory.c_str() );
		return false;
	}
}
