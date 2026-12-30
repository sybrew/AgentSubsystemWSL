# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Apply client preferences and prepare links to verified workspace folders."""

import base64
import contextlib
import errno
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
import tomllib
import zlib
from pathlib import Path, PurePosixPath


MARKER = 'user.agentsubsystem.folders'
OWNED = 'user.agentsubsystem.permissions'
CODEX = '.codex/config.toml'
CLIENT_FILE = {
    'codex': CODEX,
    'grok-build': '.cursor/sandbox.json',
    'grok': '.grok/sandbox.toml',
    'claude': '.claude/settings.local.json',
}
CLIENT_FILES = tuple(CLIENT_FILE.values())
RESERVED = {filename.split('/')[0] for filename in CLIENT_FILES}
CONFLICT = 'The generated workspace has changed. Check its files in ~/Workspaces before trying again.'
PROFILE_START = b'# AgentSubSystem Codex permissions '
PROFILE_END = b'# End AgentSubSystem Codex permissions\n'
PROFILE_CONFLICT = 'The workspace has custom Codex permissions. Review its .codex/config.toml before syncing.'


def mounted_roots(declared, mountinfo, writable_only=False):
    # A missing drive can leave a reserved directory. Only accept the actual
    # Windows mount, including a read-only one. Ignore unrelated private scans.
    available = set()
    seen = set()

    for line in mountinfo:
        before, after = line.split(' - ', 1)
        fields = before.split()
        root = fields[4]
        if root not in declared:
            continue
        kind, _, options = after.split()[:3]
        windows = kind == 'drvfs' or (kind == '9p' and re.search(r'(?:^|,)aname=drvfs(?:[;,]|$)', options))
        writable = fields[5].split(',', 1)[0] == options.split(',', 1)[0] == 'rw'
        if root in seen or fields[3] != '/' or not windows or (writable_only and not writable):
            available.discard(root)
        else:
            available.add(root)
        seen.add(root)

    return available


def check_directory(path):
    # The workspace is reopened by path. Redirected components could otherwise
    # lead outside the selected share or make the editor follow a different root.
    target = Path(path)
    if not target.is_dir() or not os.access(target, os.R_OK | os.X_OK):
        raise ValueError(f'Cannot open {path}. Check Folder access and the folder location.')
    if target.resolve(strict=True) != target:
        raise ValueError(f'{path} is redirected. Select the original folder instead.')


def workspace(request, available):
    key = request.get('key') if isinstance(request, dict) else None
    if not isinstance(key, str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,48}-[a-f0-9]{16}', key):
        raise ValueError('Invalid workspace identifier.')
    if 'original' in request and (not isinstance(request['original'], str)
                                  or not re.fullmatch('[a-f0-9]{64}', request['original'])):
        raise ValueError('Invalid workspace folder fingerprint.')
    members = request.get('folders')
    if not isinstance(members, list) or not members:
        raise ValueError('Add at least one folder to the workspace.')

    names, paths = set(), set()
    folders = []

    for member in members:
        if not isinstance(member, dict):
            raise ValueError('Invalid workspace folder.')
        root, path, name = (member.get(field) for field in ('root', 'path', 'name'))
        if not all(isinstance(item, str) and item and not re.search(r'[\\\x00-\x1f\x7f]', item)
                   for item in (root, path, name)):
            raise ValueError('Invalid workspace folder or name.')
        if '/' in name or name in ('.', '..') or len(name.encode('utf-8')) > 255:
            raise ValueError('Choose a shorter folder name without path separators.')
        if name.casefold() in RESERVED:
            raise ValueError('This folder name is reserved for workspace settings.')
        if name.casefold() in names or path in paths:
            raise ValueError('Workspace folders and their names must be unique.')
        location = PurePosixPath(path)
        if (not root.startswith('/work/') or root != str(PurePosixPath(root))
                or path != str(location) or '..' in location.parts or not location.is_relative_to(root)):
            raise ValueError('Each workspace folder must be inside its assigned share.')
        if root not in available:
            raise ValueError(f'{root} is unavailable. Check Folder access and try again.')
        check_directory(path)
        names.add(name.casefold())
        paths.add(path)
        folders.append({'name': name, 'path': path})

    return key, folders


def verified_write_roots(request, writable):
    # Workspace members choose which projects to open. Only Folder access
    # chooses write roots, including projects outside the current workspace.
    requested = request.get('writeRoots')
    if not isinstance(requested, list):
        raise ValueError('Expected a list of writable shares.')
    seen = set()
    for root in requested:
        if (not isinstance(root, str) or not re.fullmatch(r'/work/(?:[A-Za-z0-9._-]+/)*[A-Za-z0-9._-]+', root)
                or any(part in ('.', '..') for part in root.split('/')) or root in seen):
            raise ValueError('Invalid writable share.')
        seen.add(root)
    return [root for root in requested if root in writable]


def workspace_grants(request, writable):
    """Use only the intersection of requested access and live writable mounts."""
    clients = request.get('permissions', {})
    if not isinstance(clients, dict):
        raise ValueError('Invalid agent permissions.')
    for app, settings in clients.items():
        fields = {'network', 'preset', 'reviewer'} if app == 'codex' else {'network'}
        if (app not in ('codex', 'grok', 'grok-build') or not isinstance(settings, dict)
                or settings.keys() - fields
                or ('network' in settings and not isinstance(settings['network'], bool))):
            raise ValueError('Invalid agent permissions.')

    verified = verified_write_roots(request, writable)
    grants = {}
    launcher = request.get('launcher', 'sync')
    if launcher == 'codex-desktop':
        launcher = 'codex'

    for app in ('codex', 'grok', 'grok-build', 'claude', 'agy'):
        if launcher not in (app, 'sync'):
            continue
        settings = clients.get(app, {})
        network = settings.get('network')
        paths = verified
        options = {}
        if app == 'codex':
            if 'preset' in settings:
                preset = settings['preset']
                if preset not in (':workspace', ':read-only') or network is not None:
                    raise ValueError('Invalid built-in permission mode.')
                # The named profile extends :workspace. An explicitly
                # read-only client can still impose a stricter policy.
                if preset == ':read-only':
                    paths = []
                if not paths:
                    options['preset'] = preset
            if 'reviewer' in settings:
                if settings['reviewer'] not in ('user', 'auto_review'):
                    raise ValueError('Invalid approval reviewer.')
                options['reviewer'] = settings['reviewer']
        if paths or network is not None or options:
            grants[app] = {'network': network, 'paths': paths, **options}
    return grants


def codex_settings(network, paths, preset=None, reviewer=None, name='agentsubsystem'):
    lines = ['default_permissions = ' + json.dumps(preset or name)]
    if reviewer:
        lines.extend(['approval_policy = "on-request"', 'approvals_reviewer = ' + json.dumps(reviewer)])
    if not preset:
        lines.append(f'permissions.{name}.extends = ":workspace"')
    if network is not None:
        lines.append(f'permissions.{name}.network.enabled = ' + json.dumps(network))
    for path in paths:
        target = json.dumps(path, ensure_ascii=False)
        lines.append(f'permissions.{name}.workspace_roots.{target} = true')
    return lines


def codex_profile(network, paths, preset=None, reviewer=None):
    lines = codex_settings(network, paths, preset, reviewer)
    body = ('\n'.join(lines) + '\n').encode()
    return PROFILE_START + hashlib.sha256(body).hexdigest().encode() + b'\n' + body + PROFILE_END


def permission_files(grants):
    """Only materialize client files under the generated Linux workspace."""
    files = {}
    if 'codex' in grants:
        files[CODEX] = codex_profile(**grants['codex'])
    if 'grok-build' in grants:
        rules = grants['grok-build']
        settings = {}
        if rules['paths']:
            settings['additionalReadwritePaths'] = rules['paths']
        if rules['network'] is not None:
            settings['networkPolicy'] = {'default': 'allow' if rules['network'] else 'deny'}
        files[CLIENT_FILE['grok-build']] = (json.dumps(settings, indent=2) + '\n').encode()
    if 'claude' in grants:
        settings = {'permissions': {'additionalDirectories': grants['claude']['paths']}}
        files[CLIENT_FILE['claude']] = (json.dumps(settings, indent=2) + '\n').encode()
    if 'grok' in grants and grants['grok']['network'] is not None:
        # Grok's workspace base enables networking. For paths alone keep
        # the user's sandbox selection and pass only --add-dir at launch.
        paths = json.dumps(grants['grok']['paths'], ensure_ascii=False)
        restricted = json.dumps(not grants['grok']['network'])
        files[CLIENT_FILE['grok']] = (
            '[profiles.agentsubsystem]\nextends = "workspace"\n'
            f'restrict_network = {restricted}\nread_write = {paths}\n'
        ).encode()
    return files


def launch_hint(app, grants):
    """Return one bounded instruction to the launcher. No shell fragments."""
    if app not in grants:
        return ''
    rules = grants[app]
    if app == 'grok-build':
        return 'folder'
    if app == 'grok' and rules['network'] is not None:
        return 'profile'
    if app in ('agy', 'grok') and rules['paths']:
        payload = json.dumps(rules['paths'], ensure_ascii=False).encode()
        return base64.b64encode(zlib.compress(payload)).decode('ascii')
    return ''


def edit_profile(before, profile):
    """Own only a checked prefix. Keep unrelated project settings byte for byte."""
    rest = before or b''
    if rest.startswith(PROFILE_START):
        header, _, content = rest.partition(b'\n')
        body, end, rest = content.partition(PROFILE_END)
        if not end or header != PROFILE_START + hashlib.sha256(body).hexdigest().encode():
            raise ValueError(PROFILE_CONFLICT)
    elif not profile:
        return before
    if not profile:
        return rest or None
    try:
        original = tomllib.loads(rest.decode())
        merged = tomllib.loads((profile + rest).decode())
    except ValueError:
        raise ValueError(PROFILE_CONFLICT) from None
    if (not isinstance(original.get('permissions', {}), dict)
            or any(key in original for key in ('default_permissions', 'sandbox_mode', 'sandbox_workspace_write'))
            or 'agentsubsystem' in original.get('permissions', {})):
        raise ValueError(PROFILE_CONFLICT)
    block = tomllib.loads(profile.decode())
    if 'permissions' in block:
        original.setdefault('permissions', {}).update(block.pop('permissions'))
    original.update(block)
    if merged != original:
        raise ValueError(PROFILE_CONFLICT)
    return profile + rest


def read_profile(path):
    if not os.path.lexists(path):
        return None
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as current:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_nlink != 1 or info.st_size > 4 * 1024 * 1024):
            raise ValueError(PROFILE_CONFLICT)
        return current.read()


def write_profile(path, before, after, mark=False):
    if after is None:
        if read_profile(path) != before:
            raise ValueError(CONFLICT)
        path.unlink()
        return
    staged = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    temp = Path(staged.name)
    try:
        with staged:
            staged.write(after)
            if mark:
                os.setxattr(staged.fileno(), OWNED, hashlib.sha256(after).digest())
        if before is None:
            os.link(temp, path)
        else:
            if read_profile(path) != before:
                raise ValueError(CONFLICT)
            os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def codex_home_settings(home, handles):
    directory = home / '.codex'
    if not os.path.lexists(directory):
        return None, None, {}
    descriptor = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    handles.callback(os.close, descriptor)
    info = os.fstat(descriptor)
    if info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise ValueError('Check ownership and permissions on ~/.codex.')
    path = Path('/proc/self/fd') / str(descriptor) / 'config.toml'
    before = read_profile(path)
    if not before:
        return path, before, {}
    try:
        return path, before, tomllib.loads(before.decode())
    except ValueError:
        raise ValueError('Check the format of ~/.codex/config.toml.') from None


def codex_read_only(current):
    name = current.get('default_permissions')
    if name == ':read-only' or current.get('sandbox_mode') == 'read-only':
        return True
    profiles = current.get('permissions')
    if isinstance(name, str) and isinstance(profiles, dict):
        profile = profiles.get(name)
        return isinstance(profile, dict) and profile.get('extends') == ':read-only'
    return False


def check_codex_profile(home, profile, desktop, undo, handles):
    """Respect read-only defaults and register only the neutral Desktop selector."""
    if not profile:
        return profile
    path, before, current = codex_home_settings(home, handles)
    if codex_read_only(current):
        # Reconcile a previously managed project back to client settings.
        return b''
    if b'permissions.agentsubsystem.extends' not in profile:
        return profile
    profiles = current.get('permissions', {})
    if not isinstance(profiles, dict):
        raise ValueError('Check the profiles in ~/.codex/config.toml.')
    # A home profile must never supply extra grants to another workspace.
    neutral = {'extends': ':workspace'}
    if 'agentsubsystem' in profiles:
        if profiles['agentsubsystem'] != neutral:
            raise ValueError('The Codex profile name agentsubsystem is already in use in ~/.codex/config.toml.')
        return profile
    if (not desktop or current.get('default_permissions') != ':workspace'
            or 'sandbox_mode' in current or 'sandbox_workspace_write' in current):
        return profile
    after = before + b'\n# AgentSubSystem workspace selector\n[permissions.agentsubsystem]\nextends = ":workspace"\n'
    current.setdefault('permissions', {})['agentsubsystem'] = neutral
    try:
        if tomllib.loads(after.decode()) != current:
            return profile
    except ValueError:
        return profile
    write_profile(path, before, after)
    undo.callback(write_profile, path, after, before)
    return profile


def sync_profile(links, filename, profile, undo, handles):
    # Pin each directory so a redirected client folder cannot write into a share.
    parent, leaf = filename.split('/')
    directory = links / parent
    if not os.path.lexists(directory):
        if not profile:
            return
        directory.mkdir(mode=0o700)
        undo.callback(directory.rmdir)
    elif not profile:
        if not stat.S_ISDIR(directory.lstat().st_mode):
            return
        existing = directory / leaf
        if not os.path.lexists(existing) or not stat.S_ISREG(existing.lstat().st_mode):
            return
    descriptor = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    handles.callback(os.close, descriptor)
    info = os.fstat(descriptor)
    if info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise ValueError(f'Check ownership and permissions on {parent} in the generated workspace.')
    path = Path('/proc/self/fd') / str(descriptor) / leaf
    before = read_profile(path)
    mark = filename != CODEX
    if not mark:
        after = edit_profile(before, profile)
    else:
        # Client JSON has no comment syntax. Tag the generated inode instead.
        if before is not None:
            try:
                digest = os.getxattr(path, OWNED, follow_symlinks=False)
            except OSError as error:
                if error.errno != errno.ENODATA:
                    raise
                digest = None
            if digest != hashlib.sha256(before).digest():
                if not profile and digest is None:
                    return
                raise ValueError(f'The workspace has custom settings in {filename}. Review them before syncing.')
        after = profile or None
    if before != after:
        write_profile(path, before, after, mark)
        undo.callback(write_profile, path, after, before, mark)


def sync_profiles(home, links, profiles, handles, *, desktop=False, transaction=None):
    """Keep edits atomic, but refresh independent clients even if one has custom settings."""
    errors = []
    for filename, profile in profiles.items():
        try:
            with contextlib.ExitStack() as undo:
                if filename == CODEX:
                    profile = check_codex_profile(home, profile, desktop, undo, handles)
                sync_profile(links, filename, profile, undo, handles)
                rollback = undo.pop_all()
                if transaction is not None:
                    transaction.callback(rollback.close)
        except (OSError, ValueError) as error:
            if transaction is not None:
                raise
            errors.append(error)
    if errors:
        raise errors[0]


def fingerprint(folders):
    # The editor document is user-editable. Validate even previously generated
    # entries before using a name as a path or a field in the host digest.
    if not isinstance(folders, list) or not folders:
        raise ValueError(CONFLICT)
    digest = hashlib.sha256()
    for item in folders:
        if not isinstance(item, dict) or set(item) != {'name', 'path'}:
            raise ValueError(CONFLICT)
        name, path = item['name'], item['path']
        if (not isinstance(name, str) or not name or '/' in name or name in ('.', '..')
                or not isinstance(path, str) or not path.startswith('/') or '..' in PurePosixPath(path).parts
                or re.search(r'[\\\x00-\x1f\x7f]', name + path)):
            raise ValueError(CONFLICT)
        digest.update(f'{name}\t{path}\n'.encode('utf-8'))
    return digest.hexdigest()


def read_document(document):
    if document.is_symlink() or (document.exists() and not document.is_file()):
        raise ValueError(CONFLICT)
    if not document.exists():
        return {}, None
    content = document.read_bytes()
    try:
        data = json.loads(content.decode('utf-8-sig'))
    except ValueError:
        raise ValueError(CONFLICT) from None
    if not isinstance(data, dict) or 'folders' not in data:
        raise ValueError(CONFLICT)
    return data, content


def write_document(document, data, before):
    # Publish a complete file. If the editor saved changes during preparation,
    # keep its version and let the next launch retry with the new settings.
    staged = tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=document.parent, delete=False)
    temp = Path(staged.name)
    try:
        with staged:
            json.dump(data, staged, ensure_ascii=False, indent=2)
            staged.write('\n')
        if before is None:
            os.link(temp, document)
        else:
            if document.is_symlink() or not document.is_file() or document.read_bytes() != before:
                raise ValueError(CONFLICT)
            os.replace(temp, document)
    finally:
        temp.unlink(missing_ok=True)


def check_link(link, target):
    if not link.is_symlink() or os.readlink(link) != target:
        raise ValueError(CONFLICT)


def remove_link(link, target):
    check_link(link, target)
    link.unlink()


def reconcile(descriptor, key, folders, original, saved, before, document, created, profiles, home, launcher):
    links = Path('/proc/self/fd') / str(descriptor)
    prior = saved['folders'] if before is not None else folders
    previous = fingerprint(prior)
    current = fingerprint(folders)

    # Keep the last applied fingerprint on the directory. Editor saves can
    # replace the document inode. Older directories use the original host hash.
    try:
        marker = os.getxattr(descriptor, MARKER)
    except OSError as error:
        if error.errno != errno.ENODATA:
            raise
        marker = None
    if marker is not None:
        if marker != f'{key}:{previous}'.encode('ascii'):
            raise ValueError(CONFLICT)
    elif previous != current and previous != original:
        raise ValueError(CONFLICT)

    old = {} if created else {entry['name']: entry['path'] for entry in prior}
    new = {entry['name']: entry['path'] for entry in folders}
    for name, target in old.items():
        check_link(links / name, target)
    for name in new.keys() - old.keys():
        if os.path.lexists(links / name):
            raise ValueError(CONFLICT)

    # Keep the directory and untouched links in place for open terminals.
    # Roll back in reverse order, without overwriting a competing user file.
    with contextlib.ExitStack() as handles, contextlib.ExitStack() as undo:
        for name, target in old.items():
            if new.get(name) != target:
                link = links / name
                remove_link(link, target)
                undo.callback(link.symlink_to, target, target_is_directory=True)
        for name, target in new.items():
            if old.get(name) != target:
                link = links / name
                link.symlink_to(target, target_is_directory=True)
                undo.callback(remove_link, link, target)

        # A permissions refresh must not retain stale grants in other clients
        # when one profile was customized. Changing links remains all or nothing.
        refresh = launcher == 'sync' and not created and before is not None and prior == folders
        sync_profiles(home, links, profiles, handles, desktop=launcher == 'codex-desktop',
                      transaction=None if refresh else undo)
        updated = f'{key}:{current}'.encode('ascii')
        if marker != updated:
            os.setxattr(descriptor, MARKER, updated)
            if marker is None:
                undo.callback(os.removexattr, descriptor, MARKER)
            else:
                undo.callback(os.setxattr, descriptor, MARKER, marker)
        if before is None or prior != folders:
            saved['folders'] = folders
            write_document(document, saved, before)
        undo.pop_all()


def publish(directory, key, folders, original=None, profiles=None, *, home=None, launcher='sync'):
    links = directory / key
    document = directory / (key + '.code-workspace')
    saved, before = read_document(document)
    if links.is_symlink() or (links.exists() and not links.is_dir()):
        raise ValueError(CONFLICT)
    created = not links.exists()
    if not created and before is None:
        # Never populate an unrelated pre-existing directory.
        for folder in folders:
            check_link(links / folder['name'], folder['path'])
    if created:
        links.mkdir(mode=0o700)
    try:
        descriptor = os.open(links, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            reconcile(descriptor, key, folders, original, saved, before, document, created, profiles or {}, home, launcher)
        finally:
            os.close(descriptor)
    except BaseException:
        if created:
            with contextlib.suppress(OSError):
                links.rmdir()
        raise


def prepare(home, key, folders, original=None, profiles=None, launcher='sync'):
    import fcntl

    directory = home / 'Workspaces'
    directory.mkdir(mode=0o700, exist_ok=True)
    descriptor = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(descriptor)
        if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o022:
            raise ValueError('The Linux Workspaces directory must be writable only by agent.')
        # Concurrent IDE and terminal launches can request the same definition.
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        # A settings save reconciles every client. Opening one app should
        # never be blocked by another app's private configuration.
        client = 'codex' if launcher == 'codex-desktop' else launcher
        updates = {name: (profiles or {}).get(name, b'') for name in CLIENT_FILES
                   if launcher == 'sync' or CLIENT_FILE.get(client) == name}
        publish(Path('/proc/self/fd') / str(descriptor), key, folders, original, updates,
                home=home, launcher=launcher)
    finally:
        os.close(descriptor)


def prepare_default_editor(home, request, writable):
    """Refresh managed profiles only in the existing SSH landing folder."""
    if (not isinstance(request, dict) or set(request) != {'defaultEditor', 'launcher', 'permissions', 'writeRoots'}
            or request['defaultEditor'] is not True
            or request['launcher'] not in ('codex-desktop', 'grok-build', 'claude', 'sync')):
        raise ValueError('Invalid default editor request.')
    client = 'codex' if request['launcher'] == 'codex-desktop' else request['launcher']
    if (not isinstance(request['permissions'], dict)
            or (client != 'sync' and request['permissions'].keys() - {client})):
        raise ValueError('Invalid default editor permissions.')
    profiles = permission_files(workspace_grants(request, writable))
    clients = ('codex', 'grok-build', 'claude') if client == 'sync' else (client,)

    import fcntl

    # SSH enrollment owns creation. Pin both directories before checking any
    # settings, so even a concurrent rename cannot redirect a write to a share.
    flags = os.O_DIRECTORY | os.O_NOFOLLOW
    with contextlib.ExitStack() as handles:
        # Remote VS Code settings are independent of the landing folder.
        # Refresh them even if a different client owns a custom profile.
        if client == 'sync':
            handles.callback(sync_vscode, home, verified_write_roots(request, writable))
        parent = os.open(home, flags)
        handles.callback(os.close, parent)
        if os.fstat(parent).st_uid != os.geteuid():
            raise ValueError('Check ownership of the Linux home directory.')
        try:
            descriptor = os.open('Workspace', flags, dir_fd=parent)
        except FileNotFoundError:
            if client == 'sync':
                return
            raise
        handles.callback(os.close, descriptor)
        info = os.fstat(descriptor)
        if info.st_uid != os.geteuid() or info.st_mode & 0o022:
            raise ValueError('Check ownership and permissions on ~/Workspace.')
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        directory = Path('/proc/self/fd')
        updates = {CLIENT_FILE[app]: profiles.get(CLIENT_FILE[app], b'') for app in clients}
        sync_profiles(directory / str(parent), directory / str(descriptor), updates, handles,
                      desktop=client == 'codex')


def terminal_arguments(home, request, writable):
    """Pass verified paths as separate arguments without writing into a project."""
    if not isinstance(request, dict) or set(request) != {'client', 'permissions', 'writeRoots'}:
        raise ValueError('Expected settings for one terminal.')
    client = request['client']
    if (client not in ('codex', 'grok', 'agy', 'claude') or not isinstance(request['permissions'], dict)
            or request['permissions'].keys() - {client}):
        raise ValueError('Invalid terminal client.')
    grants = workspace_grants(request | {'launcher': client}, writable)
    if client not in grants:
        return [client]
    rules = grants[client]
    args = [client]
    if client == 'claude':
        # --add-dir can also load skills and plugins from those locations.
        settings = permission_files(grants)[CLIENT_FILE[client]]
        return [client, '--settings', settings.decode()]
    if client == 'grok' and rules['network'] is not None:
        args.extend(['--sandbox', 'workspace' if rules['network'] else 'strict'])
    if client == 'codex':
        with contextlib.ExitStack() as handles:
            _, _, current = codex_home_settings(home, handles)
        if codex_read_only(current):
            return args
        if rules['network'] is not None or 'preset' in rules or 'reviewer' in rules:
            # Use a unique selector for overrides. Directory arguments alone
            # must leave the client's profile and network defaults intact.
            key = 'agentsubsystem_direct_' + os.urandom(8).hex()
            for line in codex_settings(**(rules | {'paths': []}), name=key):
                args.extend(['-c', line])
    for path in rules['paths']:
        args.extend(['--add-dir', path])
    return args


def sync_vscode(home, roots, *, launching=False):
    """Remote VS Code reads guest paths from its own Machine settings."""
    import fcntl

    with contextlib.ExitStack() as handles, contextlib.ExitStack() as undo:
        directory = home
        # Do not follow redirects into a share or create profiles for absent
        # editors during a background refresh.
        for component in ('.vscode-server', 'data', 'Machine'):
            child = directory / component
            if not os.path.lexists(child):
                if not launching or not roots:
                    return
                child.mkdir(mode=0o700)
                undo.callback(child.rmdir)
            descriptor = os.open(child, os.O_DIRECTORY | os.O_NOFOLLOW)
            handles.callback(os.close, descriptor)
            info = os.fstat(descriptor)
            if info.st_uid != os.geteuid() or info.st_mode & 0o022:
                raise ValueError('Check ownership and permissions on the VS Code server settings.')
            directory = Path('/proc/self/fd') / str(descriptor)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        path = directory / 'settings.json'
        before = read_profile(path)
        if before is not None:
            # User settings may contain JSONC and explicit restrictions.
            # Only replace an unedited file generated by AgentSubSystem.
            try:
                digest = os.getxattr(path, OWNED, follow_symlinks=False)
            except OSError as error:
                if error.errno == errno.ENODATA:
                    return
                raise
            if digest != hashlib.sha256(before).digest():
                return
        settings = {'chat.agent.sandbox.fileSystem.userConfiguredPaths': {'readwritePaths': roots}}
        after = (json.dumps(settings, indent=2) + '\n').encode() if roots else None
        if before != after:
            write_profile(path, before, after, mark=True)
        undo.pop_all()


def main():
    import pwd

    home = Path('/home/agent')
    if os.geteuid() == 0 or pwd.getpwuid(os.geteuid()).pw_name != 'agent' or home.resolve(strict=True) != home:
        raise ValueError('Open this workspace using the Linux agent account.')
    receipt = Path('/run/agentswsl-mask-ready')
    if not receipt.is_file() or not receipt.stat().st_size:
        raise ValueError('Wait for the folder protection check to finish.')
    terminal = sys.argv[1:2] == ['--terminal']
    if terminal:
        if len(sys.argv) != 3 or len(sys.argv[2]) > 16000:
            raise ValueError('Invalid terminal preferences.')
        request = json.loads(base64.b64decode(sys.argv[2], validate=True))
    else:
        request = json.load(sys.stdin.buffer)
    declared = set(Path('/etc/agentswsl-hide-roots').read_text(encoding='utf-8').splitlines())
    pending = Path('/run/agentswsl-pending-folders')
    if pending.is_file():
        declared.difference_update(pending.read_text(encoding='utf-8').splitlines())
    with Path('/proc/self/mountinfo').open(encoding='utf-8', errors='replace') as mounts:
        table = mounts.readlines()
    writable = mounted_roots(declared, table, writable_only=True)
    if terminal:
        args = terminal_arguments(home, request, writable)
        os.execvp(args[0], args)
        return
    if isinstance(request, dict) and request.get('defaultEditor') is True and request.get('launcher') == 'vscode':
        if set(request) != {'defaultEditor', 'launcher', 'permissions', 'writeRoots'} or request['permissions'] != {}:
            raise ValueError('Invalid VS Code preferences.')
        sync_vscode(home, verified_write_roots(request, writable), launching=True)
        return
    if isinstance(request, dict) and 'defaultEditor' in request:
        prepare_default_editor(home, request, writable)
        return
    key, folders = workspace(request, mounted_roots(declared, table))
    grants = workspace_grants(request, writable)
    launcher = request.get('launcher', 'sync')
    prepare(home, key, folders, request.get('original'), permission_files(grants), launcher=launcher)
    if launcher == 'vscode':
        sync_vscode(home, verified_write_roots(request, writable), launching=True)
    hint = launch_hint(launcher, grants)
    if hint:
        print(hint)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError) as error:
        sys.exit(f'Cannot prepare workspace. {error}')
