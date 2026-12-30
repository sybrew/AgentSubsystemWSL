"""Verify the shipped Explorer COM classes without registering a shell extension."""

import ctypes as ct
from contextlib import contextmanager, ExitStack
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid
import winreg
from xml.etree import ElementTree
from zipfile import ZipFile


APPS = (
    ('GrokBuildSsh', 'ssh.grok-build', 'Grok Build'), ('AntigravitySsh', 'ssh.antigravity', 'Antigravity'),
    ('VsCodeSsh', 'ssh.vscode', 'VS Code'), ('CodexSsh', 'ssh.codex', 'Codex desktop'),
    ('ClaudeSsh', 'ssh.claude', 'Claude desktop'), ('Grok', 'grok', 'Grok'),
    ('Codex', 'codex', 'Codex'), ('Antigravity', 'agy', 'Antigravity CLI'),
    ('Claude', 'claude', 'Claude Code'), ('Terminal', 'bash', 'Shell'),
    ('OpenCode', 'opencode', 'OpenCode'),
)
FACTORY = uuid.UUID('00000001-0000-0000-c000-000000000046')
COMMAND = uuid.UUID('a08ce4d0-fa25-44ab-b57c-c7b1c323e0b9')
S_OK, S_FALSE, HIDDEN = 0, 1, 2
E_INVALIDARG = ct.c_int32(0x80070057).value
CLASS_UNAVAILABLE = ct.c_int32(0x80040111).value
PTR = ct.c_void_p
GUID = ct.c_ubyte * 16


def class_id(index, background=False):
    group = '82' if background else '81'
    return uuid.UUID(f'bf9c9c4b-cdd1-42ac-8b1b-3920b2c7{group}{index:02x}')


def guid(text):
    return GUID.from_buffer_copy(uuid.UUID(text).bytes_le)


def check(actual, expected, description):
    if actual != expected:
        raise AssertionError(f'{description}: expected {expected!r}, received {actual!r}')


def export(library, name, result, *parameters):
    function = getattr(library, name)
    function.restype = result
    function.argtypes = parameters
    return function


def method(interface, slot, *parameters):
    """Bind the Windows SDK vtable slot, including the inherited IUnknown methods."""
    address = ct.cast(interface, ct.POINTER(ct.POINTER(PTR))).contents[slot]
    return ct.WINFUNCTYPE(ct.c_int32, PTR, *parameters)(address)


def release(interface):
    return method(interface, 2)(interface)


@contextmanager
def temporary_user_registry():
    advapi = ct.WinDLL('advapi32')
    override = export(advapi, 'RegOverridePredefKey', ct.c_long, PTR, PTR)
    delete_tree = export(advapi, 'RegDeleteTreeW', ct.c_long, PTR, ct.c_wchar_p)
    user = PTR(ct.c_int32(winreg.HKEY_CURRENT_USER).value)
    name = rf'Software\AgentsSubsystem-ExplorerTest-{uuid.uuid4().hex}'

    with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, name, access=winreg.KEY_ALL_ACCESS) as fixture:
        try:
            check(override(user, int(fixture)), 0, 'redirect HKCU for this test process')
            yield
        finally:
            check(override(user, None), 0, 'restore HKCU')
            check(delete_tree(int(fixture), None), 0, 'clear the registry fixture')
            winreg.DeleteKey(winreg.HKEY_CURRENT_USER, name)


@contextmanager
def shell_selection(paths, shell, free):
    parse = export(shell, 'SHParseDisplayName', ct.c_int32, ct.c_wchar_p, PTR, ct.POINTER(PTR), ct.c_uint, PTR)
    create = export(shell, 'SHCreateShellItemArrayFromIDLists', ct.c_int32, ct.c_uint, ct.POINTER(PTR), ct.POINTER(PTR))

    with ExitStack() as cleanup:
        pidls = []

        for path in paths:
            item = PTR()
            check(parse(str(path), None, ct.byref(item), 0, None), S_OK, 'parse shell item')
            cleanup.callback(free, item)
            pidls.append(item)
        items = PTR()
        check(create(len(pidls), (PTR * len(pidls))(*pidls), ct.byref(items)), S_OK, 'create selection')
        cleanup.callback(release, items)
        yield items


@contextmanager
def folder_view_site(path, shell):
    """Create the real Shell folder view for a fixture without opening an Explorer window."""
    create = export(shell, 'SHCreateItemFromParsingName', ct.c_int32, ct.c_wchar_p, PTR, ct.POINTER(GUID), ct.POINTER(PTR))
    item, folder, view = PTR(), PTR(), PTR()

    with ExitStack() as cleanup:
        check(create(str(path), None, guid('43826d1e-e718-42ee-bc55-a1e261c37bfe'), ct.byref(item)), S_OK, 'create folder item')
        cleanup.callback(release, item)
        bind = method(item, 3, PTR, ct.POINTER(GUID), ct.POINTER(GUID), ct.POINTER(PTR))
        shell_folder = guid('000214e6-0000-0000-c000-000000000046')
        shell_view = guid('000214e3-0000-0000-c000-000000000046')
        check(bind(item, None, guid('3981e224-f559-11d3-8e3a-00c04f6837d5'), shell_folder, ct.byref(folder)), S_OK, 'bind IShellFolder')
        cleanup.callback(release, folder)
        create_view = method(folder, 8, PTR, ct.POINTER(GUID), ct.POINTER(PTR))
        check(create_view(folder, None, shell_view, ct.byref(view)), S_OK, 'create IShellView')
        cleanup.callback(release, view)
        yield view


@contextmanager
def command_site(command, view):
    site = PTR()
    query = method(command, 0, ct.POINTER(GUID), ct.POINTER(PTR))
    check(query(command, guid('fc4801a3-2ba9-11cf-a229-00aa003d7352'), ct.byref(site)), S_OK, 'query IObjectWithSite')
    set_site = method(site, 3, PTR)

    try:
        check(set_site(site, view), S_OK, 'connect command to the fixture view')
        yield
    finally:
        check(set_site(site, None), S_OK, 'disconnect command from Explorer')
        release(site)


def build_recorder(directory):
    directory.mkdir()
    source = directory / 'Recorder.cs'
    source.write_text(r'''
using System;
using System.Diagnostics;
using System.IO;

internal static class Recorder {
    private static void Main( string[] args ) {

        string pending = Path.Combine( AppDomain.CurrentDomain.BaseDirectory, "pending.txt" );
        string result  = Path.Combine( AppDomain.CurrentDomain.BaseDirectory, "observed.txt" );
        File.WriteAllLines( pending, args );
        File.AppendAllText( pending, Process.GetCurrentProcess().Id + Environment.NewLine );
        File.Move( pending, result );
    }
}
''', encoding='utf-8')
    launcher = directory / 'AgentsWSL.exe'
    compiler = Path(os.environ['SystemRoot']) / 'Microsoft.NET/Framework64/v4.0.30319/csc.exe'
    subprocess.run([compiler, '/nologo', '/target:winexe', '/platform:x64', f'/out:{launcher}', source], check=True)
    return launcher


def check_recording(launcher, app, selected):
    receipt = launcher.parent / 'observed.txt'
    deadline = time.monotonic() + 10

    # Windows can expose the renamed receipt before it releases the handle.
    while True:
        try:
            *arguments, pid = receipt.read_text(encoding='utf-8-sig').splitlines()
            receipt.unlink()
            break
        except (FileNotFoundError, PermissionError) as error:
            if time.monotonic() >= deadline:
                raise TimeoutError('The test launcher receipt was unavailable.') from error
            time.sleep(0.02)
    check(arguments, ['--explorer', app, str(selected)], 'recorded native command line')
    kernel = ct.WinDLL('kernel32', use_last_error=True)
    open_process = export(kernel, 'OpenProcess', PTR, ct.c_uint, ct.c_int, ct.c_uint)
    process = open_process(0x100000, 0, int(pid))  # SYNCHRONIZE

    if process:
        try:
            wait = export(kernel, 'WaitForSingleObject', ct.c_uint, PTR, ct.c_uint)
            check(wait(process, 10000), 0, 'test launcher exit')
        finally:
            export(kernel, 'CloseHandle', ct.c_int, PTR)(process)
    elif ct.get_last_error() != 87:  # ERROR_INVALID_PARAMETER: the process has already exited.
        raise ct.WinError(ct.get_last_error())


def inspect_command(command, key, label, clsid, folder, unsupported, launcher, app, selected, free):
    get_title = method(command, 3, PTR, ct.POINTER(PTR))
    get_id = method(command, 6, ct.POINTER(GUID))
    get_state = method(command, 7, PTR, ct.c_int, ct.POINTER(ct.c_uint))
    invoke = method(command, 8, PTR, PTR)

    def state(selection):
        result = ct.c_uint()
        check(get_state(command, selection, 0, ct.byref(result)), S_OK, 'GetState')
        return result.value

    canonical = GUID()
    check(get_id(command, ct.byref(canonical)), S_OK, 'GetCanonicalName')
    check(uuid.UUID(bytes_le=bytes(canonical)), clsid, 'canonical CLSID')
    check(state(folder), HIDDEN, 'command before registration')

    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key) as settings:
        winreg.SetValueEx(settings, '', 0, winreg.REG_SZ, label)
        winreg.SetValueEx(settings, 'Owner', 0, winreg.REG_SZ, 'other')
        check(state(folder), HIDDEN, 'foreign verb')
        check(invoke(command, folder, None), E_INVALIDARG, 'foreign verb invocation')
        winreg.SetValueEx(settings, 'Owner', 0, winreg.REG_SZ, 'AgentsSubsystemWSL')
        check(invoke(command, folder, None), E_INVALIDARG, 'missing launcher')
        winreg.SetValueEx(settings, 'Launcher', 0, winreg.REG_SZ, launcher.name)
        check(invoke(command, folder, None), E_INVALIDARG, 'relative launcher')
        winreg.SetValueEx(settings, 'Launcher', 0, winreg.REG_SZ, str(launcher.with_name('Other.exe')))
        check(invoke(command, folder, None), E_INVALIDARG, 'unrecognized executable')
        winreg.SetValueEx(settings, 'Launcher', 0, winreg.REG_SZ, str(launcher))
        check(state(folder), S_OK, 'one selected directory')
        title = PTR()
        check(get_title(command, folder, ct.byref(title)), S_OK, 'GetTitle')

        try:
            check(ct.wstring_at(title), label, 'menu label')
        finally:
            free(title)

        for selection in unsupported:
            check(state(selection), HIDDEN, 'unsupported selection')
            check(invoke(command, selection, None), E_INVALIDARG, 'unsupported invocation')
        check(invoke(command, folder, None), S_OK, 'invoke selected folder')
        check_recording(launcher, app, selected)
        winreg.SetValueEx(settings, 'LegacyDisable', 0, winreg.REG_SZ, '')
        check(state(folder), HIDDEN, 'disabled command')
        check(invoke(command, folder, None), E_INVALIDARG, 'disabled invocation')


def verify_dll(path):
    dll = ct.WinDLL(str(path.resolve()))
    ole = ct.WinDLL('ole32')
    shell = ct.WinDLL('shell32')
    init = export(ole, 'CoInitializeEx', ct.c_int32, PTR, ct.c_uint)
    free = export(ole, 'CoTaskMemFree', None, PTR)
    unload = export(dll, 'DllCanUnloadNow', ct.c_int32)
    factory_for = export(dll, 'DllGetClassObject', ct.c_int32, ct.POINTER(GUID), ct.POINTER(GUID), ct.POINTER(PTR))
    factory_iid = GUID.from_buffer_copy(FACTORY.bytes_le)
    command_iid = GUID.from_buffer_copy(COMMAND.bytes_le)
    check(init(None, 2), S_OK, 'initialize shell apartment')

    try:
        with tempfile.TemporaryDirectory() as temp, ExitStack() as stack:
            # Explorer expands 8.3 aliases in TEMP. Keep the recorded arguments exact.
            directory = Path(temp).resolve(strict=True)
            folder = directory / 'Example project \u03a9 & %TEMP%; [1]'
            folder.mkdir()
            launcher = build_recorder(directory / 'Example installation \u03a9')
            document = folder / 'example.txt'
            document.touch()
            compressed = folder / 'example.zip'

            with ZipFile(compressed, 'w') as archive:
                archive.writestr('example.txt', 'example')
            selected = stack.enter_context(shell_selection([folder], shell, free))
            root = stack.enter_context(shell_selection([directory.anchor], shell, free))
            file = stack.enter_context(shell_selection([document], shell, free))
            zip_file = stack.enter_context(shell_selection([compressed], shell, free))
            multiple = stack.enter_context(shell_selection([folder, document], shell, free))
            view = stack.enter_context(folder_view_site(folder, shell))
            stack.enter_context(temporary_user_registry())
            unknown = GUID.from_buffer_copy(class_id(0).bytes_le)
            factory = PTR()
            check(factory_for(unknown, factory_iid, ct.byref(factory)), CLASS_UNAVAILABLE, 'unknown CLSID')

            for index, (_, suffix, name) in enumerate(APPS, start=1):
                clsid = class_id(index)
                guid = GUID.from_buffer_copy(clsid.bytes_le)
                check(unload(), S_OK, 'DLL initially unloadable')
                check(factory_for(guid, factory_iid, ct.byref(factory)), S_OK, 'get class factory')
                check(unload(), S_FALSE, 'class factory retains DLL')
                create = method(factory, 3, PTR, ct.POINTER(GUID), ct.POINTER(PTR))
                lock = method(factory, 4, ct.c_int)
                command = PTR()
                check(create(factory, None, command_iid, ct.byref(command)), S_OK, 'create IExplorerCommand')
                check(release(factory), 0, 'release class factory')

                try:
                    check(unload(), S_FALSE, 'command retains DLL')
                    key = rf'Software\Classes\Directory\shell\AgentsSubsystem.{suffix}'
                    unsupported = (None, file, multiple, zip_file)
                    app = suffix.replace('.', ':')
                    inspect_command(command, key, 'Open with AgentSubSystem - ' + name, clsid, selected, unsupported, launcher, app, folder, free)

                    if index == 1:
                        # Shell returns a trailing backslash for a volume root.
                        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key, access=winreg.KEY_SET_VALUE) as settings:
                            winreg.DeleteValue(settings, 'LegacyDisable')
                        invoke = method(command, 8, PTR, PTR)
                        check(invoke(command, root, None), S_OK, 'quote trailing backslash')
                        check_recording(launcher, app, directory.anchor)

                        with command_site(command, view):
                            check(invoke(command, None, None), E_INVALIDARG, 'selected-folder verb needs a selection even with a site')
                finally:
                    check(release(command), 0, 'release command')
                check(unload(), S_OK, 'all class references released')

                background_id = class_id(index, background=True)
                background_guid = GUID.from_buffer_copy(background_id.bytes_le)
                check(factory_for(background_guid, factory_iid, ct.byref(factory)), S_OK, 'background command factory')
                create_background = method(factory, 3, PTR, ct.POINTER(GUID), ct.POINTER(PTR))
                check(create_background(factory, None, command_iid, ct.byref(command)), S_OK, 'create background command')
                release(factory)

                try:
                    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key, access=winreg.KEY_ALL_ACCESS) as settings:
                        if index != 1:
                            winreg.DeleteValue(settings, 'LegacyDisable')
                    state = ct.c_uint()
                    state_of = method(command, 7, PTR, ct.c_int, ct.POINTER(ct.c_uint))
                    invoke = method(command, 8, PTR, PTR)
                    check(invoke(command, None, None), E_INVALIDARG, 'no folder and no view')

                    with command_site(command, view):
                        check(state_of(command, None, 0, ct.byref(state)), S_OK, 'background GetState')
                        check(state.value, S_OK, 'background enabled without a selection')
                        check(invoke(command, None, None), S_OK, 'invoke with current folder from site')
                        check_recording(launcher, app, folder)
                        check(invoke(command, root, None), S_OK, 'explicit folder precedes view fallback')
                        check_recording(launcher, app, directory.anchor)

                        for item in (file, multiple, zip_file):
                            check(invoke(command, item, None), E_INVALIDARG, 'never substitute current folder for invalid selection')
                    check(invoke(command, None, None), E_INVALIDARG, 'released site is no longer available')
                finally:
                    release(command)
                check(unload(), S_OK, 'all background command references released')

            check(factory_for(guid, factory_iid, ct.byref(factory)), S_OK, 'get a factory for the server lock')
            check(lock(factory, 1), S_OK, 'lock server')
            check(release(factory), 0, 'release locking factory')
            check(unload(), S_FALSE, 'server lock retains DLL independently')
            check(factory_for(guid, factory_iid, ct.byref(factory)), S_OK, 'reacquire factory')
            check(lock(factory, 0), S_OK, 'unlock server')
            check(release(factory), 0, 'release last factory')
            check(unload(), S_OK, 'server lock released')
    finally:
        ole.CoUninitialize()


def verify_package(path):
    with tempfile.TemporaryDirectory() as temp, ZipFile(path) as archive:
        manifest = ElementTree.fromstring(archive.read('AppxManifest.xml'))
        classes = {uuid.UUID(node.attrib['Id']): node.attrib['Path'] for node in manifest.findall('.//{*}Class')}
        items = manifest.findall('.//{*}FileExplorerContextMenus/{*}ItemType')
        check([node.attrib['Type'] for node in items], ['Directory', r'Directory\Background'], 'folder package registration')
        expected_classes = {}

        for item, background in zip(items, (False, True)):
            verbs = {node.attrib['Id']: uuid.UUID(node.attrib['Clsid']) for node in item.findall('{*}Verb')}
            expected = {name + ('Background' if background else ''): class_id(index, background)
                        for index, (name, _, _) in enumerate(APPS, start=1)}
            check(verbs, expected, 'manifest verb CLSIDs')
            expected_classes.update(dict.fromkeys(expected.values(), 'ExplorerCommand.dll'))
        check(classes, expected_classes, 'manifest COM classes')
        dll = Path(temp) / 'ExplorerCommand.dll'
        dll.write_bytes(archive.read(dll.name))
        # A separate process releases the loaded DLL before temporary-file cleanup.
        subprocess.run([sys.executable, '-IB', __file__, dll], check=True)


if __name__ == '__main__':
    source = Path(sys.argv[1])

    if source.suffix.lower() == '.dll':
        verify_dll(source)
        print(f'PASS  {len(APPS)} Explorer commands on selected folders and folder backgrounds, including real folder-view sites.')
    else:
        verify_package(source)
