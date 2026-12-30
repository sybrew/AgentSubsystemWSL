// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

// Windows activates one lightweight command per app through the package's COM surrogate.
#include <windows.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <wrl.h>
#include <cwchar>
#include <memory>
#include <string>

using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Make;
using Microsoft::WRL::RuntimeClass;
using Microsoft::WRL::RuntimeClassFlags;
using Microsoft::WRL::ClassicCom;

namespace {
	constexpr GUID firstCommand = { 0xbf9c9c4b, 0xcdd1, 0x42ac, { 0x8b, 0x1b, 0x39, 0x20, 0xb2, 0xc7, 0x81, 1 } };
	constexpr BYTE backgroundGroup = 0x82;
	// Each index maps to a saved COM class ID. Append new apps to keep existing verbs stable.
	const wchar_t* const apps[] = {
		L"ssh:grok-build", L"ssh:antigravity", L"ssh:vscode", L"ssh:codex", L"ssh:claude",
		L"grok", L"codex", L"agy", L"claude", L"bash", L"opencode"
	};
	LONG references = 0;

	bool ReadCommand( unsigned index, wchar_t (&title)[128], PWSTR launcher = nullptr, DWORD launcherBytes = 0 ) {

		wchar_t path[256];
		swprintf_s( path, L"Software\\Classes\\Directory\\shell\\AgentsSubsystem.%s", apps[index] );

		if ( auto separator = wcschr( path, L':' ) )
			*separator = L'.';
		HKEY key;

		if ( RegOpenKeyExW( HKEY_CURRENT_USER, path, 0, KEY_QUERY_VALUE, &key ) != ERROR_SUCCESS )
			return false;

		wchar_t owner[64] = {};
		DWORD ownerSize = sizeof owner, titleSize = sizeof title;
		bool enabled = RegGetValueW( key, nullptr, L"Owner", RRF_RT_REG_SZ, nullptr, owner, &ownerSize ) == ERROR_SUCCESS
			&& wcscmp( owner, L"AgentsSubsystemWSL" ) == 0
			&& RegQueryValueExW( key, L"LegacyDisable", nullptr, nullptr, nullptr, nullptr ) == ERROR_FILE_NOT_FOUND
			&& RegGetValueW( key, nullptr, nullptr, RRF_RT_REG_SZ, nullptr, title, &titleSize ) == ERROR_SUCCESS
			&& title[0];

		if ( enabled && launcher ) {
			enabled = RegGetValueW( key, nullptr, L"Launcher", RRF_RT_REG_SZ, nullptr, launcher, &launcherBytes ) == ERROR_SUCCESS
				&& launcherBytes == ( wcslen( launcher ) + 1 ) * sizeof( wchar_t );
		}
		RegCloseKey( key );

		return enabled;
	}

	HRESULT LaunchFolder( PCWSTR launcher, PCWSTR app, PCWSTR folder ) {

		// Specify the executable separately. Neither shell associations nor the current
		// directory should determine which program receives the selected folder.
		const bool drive = ( ( launcher[0] >= L'A' && launcher[0] <= L'Z' )
			|| ( launcher[0] >= L'a' && launcher[0] <= L'z' ) )
			&& launcher[1] == L':' && launcher[2] == L'\\';
		const bool unc = wcsncmp( launcher, L"\\\\", 2 ) == 0;

		if ( ( !drive && !unc ) || _wcsicmp( PathFindFileNameW( launcher ), L"AgentsWSL.exe" ) != 0
			|| wcspbrk( launcher, L"\"\r\n" ) || !folder || !*folder || wcspbrk( folder, L"\"\r\n" ) )
			return E_INVALIDARG;

		try {
			std::wstring arguments = L"\"";
			arguments += launcher;
			arguments += L"\" --explorer ";
			arguments += app;
			arguments += L" \"";
			arguments += folder;

			// A backslash before a closing quote must be doubled by the Windows argv rules.
			for ( auto end = folder + wcslen( folder ); end != folder && end[-1] == L'\\'; --end )
				arguments += L'\\';
			arguments += L'"';

			if ( arguments.size() >= 32767 )
				return HRESULT_FROM_WIN32( ERROR_FILENAME_EXCED_RANGE );
			STARTUPINFOW startup = {};
			startup.cb = sizeof startup;
			PROCESS_INFORMATION process = {};

			if ( !CreateProcessW( launcher, arguments.data(), nullptr, nullptr, FALSE, 0,
				nullptr, nullptr, &startup, &process ) )
				return HRESULT_FROM_WIN32( GetLastError() );
			CloseHandle( process.hThread );
			CloseHandle( process.hProcess );
		} catch ( const std::bad_alloc& ) {
			return E_OUTOFMEMORY;
		}

		return S_OK;
	}

	HRESULT FolderFromSite( IUnknown* site, IShellItem** folder ) {

		ComPtr<IFolderView> view;

		if ( FAILED( IUnknown_QueryService( site, SID_SFolderView, IID_PPV_ARGS( &view ) ) ) ) {
			ComPtr<IShellBrowser> browser;
			ComPtr<IShellView> active;

			if ( FAILED( IUnknown_QueryService( site, SID_STopLevelBrowser, IID_PPV_ARGS( &browser ) ) )
				|| FAILED( browser->QueryActiveShellView( &active ) ) || FAILED( active.As( &view ) ) )
				return E_NOINTERFACE;
		}

		return view->GetFolder( IID_PPV_ARGS( folder ) );
	}

	HRESULT ResolveFolder( IShellItemArray* items, IUnknown* backgroundSite, IShellItem** folder ) {

		*folder = nullptr;
		DWORD count = 0;
		ComPtr<IShellItem> item;
		SFGAOF attrs = 0;

		if ( items && FAILED( items->GetCount( &count ) ) )
			return E_INVALIDARG;

		if ( count == 0 ) {
			// A folder-background command may arrive with only the site of the view that opened the menu.
			if ( !backgroundSite || FAILED( FolderFromSite( backgroundSite, &item ) ) )
				return E_INVALIDARG;
		} else if ( count != 1 || FAILED( items->GetItemAt( 0, &item ) ) ) {
			return E_INVALIDARG;
		}

		if ( FAILED( item->GetAttributes( SFGAO_FILESYSTEM | SFGAO_FOLDER | SFGAO_STREAM, &attrs ) )
			|| (attrs & (SFGAO_FILESYSTEM | SFGAO_FOLDER | SFGAO_STREAM)) != (SFGAO_FILESYSTEM | SFGAO_FOLDER) )
			return E_INVALIDARG;

		return item.CopyTo( folder );
	}

	class Command final : public RuntimeClass<RuntimeClassFlags<ClassicCom>, IExplorerCommand, IObjectWithSite> {
		unsigned index;
		bool background;
		ComPtr<IUnknown> site;
	public:
		Command( unsigned appIndex, bool isBackground ) : index( appIndex ), background( isBackground ) {
			InterlockedIncrement( &references );
		}
		~Command() { InterlockedDecrement( &references ); }

		IFACEMETHODIMP GetTitle( IShellItemArray*, PWSTR* text ) override {

			if ( !text ) return E_POINTER;
			*text = nullptr;
			wchar_t title[128] = {};

			return ReadCommand( index, title ) ? SHStrDupW( title, text ) : E_FAIL;
		}

		IFACEMETHODIMP GetIcon( IShellItemArray*, PWSTR* icon ) override {
			if ( !icon ) return E_POINTER;
			*icon = nullptr;
			return E_NOTIMPL;
		}

		IFACEMETHODIMP GetToolTip( IShellItemArray*, PWSTR* text ) override {
			if ( !text ) return E_POINTER;
			*text = nullptr;
			return E_NOTIMPL;
		}

		IFACEMETHODIMP GetCanonicalName( GUID* id ) override {
			if ( !id ) return E_POINTER;
			*id = firstCommand;
			if ( background ) id->Data4[6] = backgroundGroup;
			id->Data4[7] = static_cast<BYTE>( index + 1 );
			return S_OK;
		}

		IFACEMETHODIMP GetState( IShellItemArray* items, BOOL, EXPCMDSTATE* state ) override {

			if ( !state ) return E_POINTER;
			ComPtr<IShellItem> folder;
			wchar_t title[128] = {};
			*state = ReadCommand( index, title ) && SUCCEEDED( ResolveFolder( items, background ? site.Get() : nullptr, &folder ) )
				? ECS_ENABLED : ECS_HIDDEN;
			return S_OK;
		}

		IFACEMETHODIMP Invoke( IShellItemArray* items, IBindCtx* ) override {

			ComPtr<IShellItem> folder;
			wchar_t title[128] = {};
			constexpr DWORD capacity = 32768;
			std::unique_ptr<wchar_t[]> launcher( new ( std::nothrow ) wchar_t[capacity] );

			if ( !launcher ) return E_OUTOFMEMORY;

			if ( !ReadCommand( index, title, launcher.get(), capacity * sizeof( wchar_t ) )
				|| FAILED( ResolveFolder( items, background ? site.Get() : nullptr, &folder ) ) )
				return E_INVALIDARG;
			PWSTR path = nullptr;
			HRESULT result = folder->GetDisplayName( SIGDN_FILESYSPATH, &path );

			if ( FAILED( result ) ) return result;

			result = LaunchFolder( launcher.get(), apps[index], path );
			CoTaskMemFree( path );

			return result;
		}

		IFACEMETHODIMP GetFlags( EXPCMDFLAGS* flags ) override {
			if ( !flags ) return E_POINTER;
			*flags = ECF_DEFAULT;
			return S_OK;
		}

		IFACEMETHODIMP EnumSubCommands( IEnumExplorerCommand** commands ) override {
			if ( !commands ) return E_POINTER;
			*commands = nullptr;
			return E_NOTIMPL;
		}

		IFACEMETHODIMP SetSite( IUnknown* source ) override {
			site = source;
			return S_OK;
		}

		IFACEMETHODIMP GetSite( REFIID iid, void** object ) override {
			if ( !object ) return E_POINTER;
			*object = nullptr;
			return site ? site.CopyTo( iid, object ) : E_FAIL;
		}
	};

	class Factory final : public RuntimeClass<RuntimeClassFlags<ClassicCom>, IClassFactory> {
		unsigned index;
		bool background;
	public:
		Factory( unsigned appIndex, bool isBackground ) : index( appIndex ), background( isBackground ) {
			InterlockedIncrement( &references );
		}
		~Factory() { InterlockedDecrement( &references ); }

		IFACEMETHODIMP CreateInstance( IUnknown* outer, REFIID iid, void** object ) override {

			if ( !object ) return E_POINTER;
			*object = nullptr;

			if ( outer ) return CLASS_E_NOAGGREGATION;
			auto command = Make<Command>( index, background );

			return command ? command->QueryInterface( iid, object ) : E_OUTOFMEMORY;
		}

		IFACEMETHODIMP LockServer( BOOL lock ) override {
			if ( lock ) InterlockedIncrement( &references );
			else InterlockedDecrement( &references );
			return S_OK;
		}
	};
}

STDAPI DllCanUnloadNow() {
	return InterlockedCompareExchange( &references, 0, 0 ) == 0 ? S_OK : S_FALSE;
}

STDAPI DllGetClassObject( REFCLSID clsid, REFIID iid, void** object ) {

	if ( !object ) return E_POINTER;
	*object = nullptr;
	unsigned serial = clsid.Data4[7];
	bool background = clsid.Data4[6] == backgroundGroup;
	GUID candidate = clsid;
	candidate.Data4[7] = firstCommand.Data4[7];

	if ( background ) candidate.Data4[6] = firstCommand.Data4[6];

	if ( candidate != firstCommand || serial < 1 || serial > ARRAYSIZE( apps ) )
		return CLASS_E_CLASSNOTAVAILABLE;
	auto factory = Make<Factory>( serial - 1, background );

	return factory ? factory->QueryInterface( iid, object ) : E_OUTOFMEMORY;
}
