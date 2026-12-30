#!/usr/bin/python3 -IB
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Manage development environments and sites in AgentSubSystem's Servers tab."""

import argparse
from contextlib import contextmanager, nullcontext
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ass_runtime as runtime


BASE = Path.home() / '.local/share/agentswsl/services'
SESSION = re.compile(r'[a-f0-9]{16}')
IDLE = 30 * 60
MIB = 1024 * 1024
SERVER_SLICE = 'agentswslservers.slice'
CGROUPS = Path('/sys/fs/cgroup')
# Estimated startup budget in MiB. PHP pools are on demand and share OPcache.
BASE_MIB = 384
SITE_MIB = 256
REDIS_MIB = 64
LIMIT_ERROR = 'Server memory limits are unavailable. Check the systemd user session in agents.'
SERVICE_OPTIONS = {'mysql': 'Mysql', 'php': 'Php', 'nginx': 'Http', 'redis': 'Redis'}
INSPECTOR_TOOLS = {'mysql', 'php', 'nginx', 'phpmyadmin'}
SERVICE_BASE = runtime.ROOT.parent


class CapacityError(RuntimeError):
    """The guest cannot safely start more managed servers."""


class LowMemoryError(CapacityError):
    """The memory controller works but the new processes would leave too little headroom."""


def server_group():
    uid = os.getuid()
    return CGROUPS / 'user.slice' / f'user-{uid}.slice' / f'user@{uid}.service' / SERVER_SLICE


def memory_info(*, verify=False):
    """Budget the VM and the shared server slice separately. Never count swap as RAM."""
    try:
        values = {line.split(':')[0]: int(line.split()[1]) // 1024
                  for line in Path('/proc/meminfo').read_text().splitlines()
                  if line.startswith(('MemTotal:', 'MemAvailable:'))}
        total = values['MemTotal']
        available = values['MemAvailable']
        high, limit = total // 2, total * 3 // 5
        group = server_group()
        used = 0
        if verify or group.exists():
            if verify:
                membership = Path('/proc/self/cgroup').read_text().splitlines()
                prefix = '0::/' + group.relative_to(CGROUPS).as_posix() + '/'
                if not any(line.startswith(prefix) for line in membership):
                    raise CapacityError(LIMIT_ERROR)
                for name, maximum in [('memory.max', limit), ('memory.high', high), ('memory.swap.max', 256)]:
                    if int((group / name).read_text()) > maximum * MIB:
                        raise CapacityError(LIMIT_ERROR)
            used = (int((group / 'memory.current').read_text()) + MIB - 1) // MIB

        # Respect smaller limits imposed higher up the user hierarchy, too.
        free = limit - used
        for parent in group.parents:
            if parent == CGROUPS:
                break
            if (parent / 'memory.max').is_file():
                cap = (parent / 'memory.max').read_text().strip()
                if cap != 'max':
                    free = min(free, (int(cap) - int((parent / 'memory.current').read_text())) // MIB)
        reserve = max(384, min(1024, total // 5))
        headroom = max(0, min(free, available - reserve))
        sites = max(0, headroom - BASE_MIB)
        return {'TotalMiB': total, 'AvailableMiB': available, 'ServerHighMiB': high,
                'ServerLimitMiB': limit, 'ServerUsedMiB': used,
                'HeadroomMiB': headroom, 'EstimatedSites': min(8, sites // SITE_MIB),
                'EstimatedSitesWithRedis': min(8, sites // (SITE_MIB + REDIS_MIB))}
    except (OSError, ValueError, KeyError, IndexError) as error:
        raise CapacityError(LIMIT_ERROR) from error


def check_capacity(data=None):
    # Allow for MySQL startup, OPcache, one busy PHP worker per site and optional
    # caches. This is an admission estimate. The kernel enforces the aggregate cap.
    memory = memory_info(verify=True)
    # Inspection starts a separate PHP pool and nginx. Lighter environments
    # have a smaller overhead and only reserve memory for the selected tools.
    needed = SITE_MIB
    if data is not None:
        overhead = BASE_MIB if data['Mysql'] else 64
        per_site = (SITE_MIB if data['Php'] else 0) + (REDIS_MIB if data['Redis'] else 0)
        needed = overhead + data['Workers'] * per_site
    if needed > memory['HeadroomMiB']:
        raise LowMemoryError(f"Servers need about {needed} MiB, with {memory['HeadroomMiB']} MiB available. "
                             "Stop an unused environment or run fewer sites.")


def run_in_scope(action, options, desktop):
    """Use a transient user scope. The services inherit the slice and the caller's privileges."""
    info = memory_info()
    env = {'PATH': '/usr/bin:/bin', 'LANG': 'C.UTF-8', 'HOME': str(Path.home()),
           'XDG_RUNTIME_DIR': f'/run/user/{os.getuid()}'}
    try:
        # Runtime-only properties vanish with the user manager. No distro-wide limits change.
        subprocess.run(['/usr/bin/systemctl', '--user', 'set-property', '--runtime', SERVER_SLICE,
                        f"MemoryHigh={info['ServerHighMiB']}M", f"MemoryMax={info['ServerLimitMiB']}M",
                        'MemorySwapMax=256M'], check=True, capture_output=True, timeout=10, env=env)
        payload = json.dumps({'Action': action, 'Options': options, 'Desktop': desktop}).encode()
        child = subprocess.run(['/usr/bin/systemd-run', '--user', '--scope', '--collect', '--quiet',
                                '--slice=' + SERVER_SLICE, '--', sys.executable, '-IB',
                                str(Path(__file__).resolve()), '_bounded'], input=payload, env=env)
    except (OSError, subprocess.SubprocessError) as error:
        raise CapacityError(LIMIT_ERROR) from error
    if child.returncode:
        raise SystemExit(child.returncode)


def check_directory(path):
    info = path.lstat()
    if (path.resolve() != path or not stat.S_ISDIR(info.st_mode)
            or info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise ValueError('Unsafe service directory.')


@contextmanager
def shared_tools():
    """Wait for installer publication before taking the environment lock."""
    fd = os.open(SERVICE_BASE, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_SH)
        yield
    finally:
        os.close(fd)


@contextmanager
def locked():
    BASE.mkdir(mode=0o700, parents=True, exist_ok=True)
    check_directory(BASE)
    fd = os.open(BASE, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def save(path, data):
    with tempfile.NamedTemporaryFile(dir=path, delete=False, mode='w') as stream:
        json.dump(data, stream)
    os.replace(stream.name, path / 'session.json')


class FastTestError(ValueError):
    """The requested storage option conflicts with the environment profile."""


class ToolError(ValueError):
    """A selected service is invalid or unavailable."""


def servers_enabled():
    """Only Windows management changes this marker, outside the tool generations."""
    try:
        (SERVICE_BASE / '.disabled').lstat()
    except FileNotFoundError:
        return True
    return False


def require_servers():
    if not servers_enabled():
        raise ToolError('Servers are off. Turn on Servers in AgentSubSystem first.')


def missing_tools(options, installed):
    return [tool for tool, option in SERVICE_OPTIONS.items() if options[option] and tool not in installed]


def require_tools(options):
    missing = missing_tools(options, runtime.installed_tools())
    if missing:
        raise ToolError('Install the following tools in Servers first: ' + ', '.join(missing) + '.')


def validate(options):
    label = options['Workspace']
    if (not isinstance(label, str) or not label.strip() or len(label) > 80
            or not label.isprintable()):
        raise ValueError('Supply an environment name of 1 to 80 printable characters.')
    if type(options['Workers']) is not int or not 1 <= options['Workers'] <= 8:
        raise ValueError('Use one to eight sites.')
    # Existing environments and callers predate selectable MySQL and PHP.
    options.setdefault('Mysql', True)
    options.setdefault('Php', True)
    options.setdefault('FastTests', False)
    for key in (*SERVICE_OPTIONS.values(), 'Keep', 'FastTests'):
        if type(options[key]) is not bool:
            raise ValueError('Invalid environment option.')
    if not any(options[key] for key in SERVICE_OPTIONS.values()):
        raise ToolError('Select at least one service.')
    if options['FastTests'] and not options['Mysql']:
        raise FastTestError('Fast tests require MySQL.')
    if options['FastTests'] and options['Keep']:
        raise FastTestError('Fast test environments cannot be retained.')


def load(session):
    if not isinstance(session, str) or not SESSION.fullmatch(session):
        raise ValueError('Use the environment ID returned by create in the Session field.')
    path = BASE / session
    check_directory(path)
    marker = path / 'session.json'
    if not stat.S_ISREG(marker.lstat().st_mode):
        raise ValueError('Missing environment record.')
    data = json.loads(marker.read_text())
    validate(data)
    data.setdefault('DatabasePrefix', 'ass')
    if data['Session'] != session or data['DatabasePrefix'] not in ('agents', 'ass'):
        raise ValueError('Environment ID mismatch.')
    return path, data


def database_name(data, index):
    return f"{data['DatabasePrefix']}{data['Session']}w{index}" if data['Mysql'] else ''


def inventory(path, data, installed=None):
    info = runtime.status(path)
    if info['running']:
        data['State'] = 'Running'
        data['Stats'] = [[w['tables'], w['bytes']] for w in info['workers']]
        save(path, data)
    elif data['State'] == 'Running':
        # Unexpected shutdown. Keep the data for explicit recovery.
        runtime.stop(path)
        data['State'] = 'Failed'
        save(path, data)

    rows = []
    missing = missing_tools(data, installed if installed is not None else runtime.installed_tools())
    for i in range(1, data['Workers'] + 1):
        site = path / str(i)
        tables, size = data['Stats'][i - 1]
        worker = info['workers'][i - 1] if info['running'] else {}
        rows.append({
            'Session': path.name, 'Workspace': data['Workspace'], 'Worker': i,
            'Database': database_name(data, i), 'Site': str(site / 'site'),
            'Config': str(site / 'connection.json'), 'State': data['State'],
            'Tables': tables, 'Bytes': size, 'Keep': data['Keep'],
            'FastTests': data['FastTests'],
            'InnodbFlushLogAtTrxCommit': data.get('InnodbFlushLogAtTrxCommit'),
            'Mysql': data['Mysql'], 'Php': data['Php'], 'Redis': data['Redis'], 'Http': data['Http'],
            'Url': worker.get('preview', ''), 'Inspector': worker.get('inspector', False),
            'MissingTools': missing,
        })
    return rows


def usage(path, data):
    return runtime.removal_usage(
        path, data['Workers'], data['Mysql'], data['Php'], data['Http'], data['Redis'], data['DatabasePrefix'])


def refresh():
    rows = []
    failed = 0
    installed = runtime.installed_tools()
    enabled = servers_enabled()
    for path in sorted(BASE.iterdir()):
        if SESSION.fullmatch(path.name):
            try:
                data = load(path.name)[1]
                # Retry an interrupted shutdown, including a partially started environment.
                if not enabled and (data['State'] == 'Running'
                                    or (path / 'runtime.json').exists() and usage(path, data)[0]):
                    stop(path, data)
                rows.extend(inventory(path, data, installed))
            except (OSError, ValueError, KeyError, TypeError, IndexError, RuntimeError,
                    subprocess.SubprocessError):
                # Never adopt or delete an unreadable session during recovery.
                failed += 1
    return {'Rows': rows, 'Unreadable': failed, 'Tools': installed, 'ServersEnabled': enabled}


def stop_all():
    # Wait for any in-flight start or inspection. Later requests recheck the
    # Windows marker under this same lock before they can start processes.
    with shared_tools(), locked():
        if servers_enabled():
            raise ToolError('Turn off Servers before stopping all environments.')
        if refresh()['Unreadable']:
            raise ToolError('Could not verify every environment. Refresh Servers to retry.')


def delete(path, data):
    if data['State'] != 'Stopped' or runtime.status(path)['running']:
        raise ValueError('Stop the environment first.')
    if not shutil.rmtree.avoids_symlink_attacks:
        raise RuntimeError('Safe deletion unavailable.')
    # Withdraw the session from discovery before deleting its private tree.
    trash = BASE / ('.purge-' + secrets.token_hex(16))
    path.rename(trash)
    shutil.rmtree(trash)


def stop(path, data, finish=False):
    if data['State'] == 'Running':
        try:
            inventory(path, data)
        except (OSError, RuntimeError, subprocess.SubprocessError):
            # A failed statistics query must not prevent service shutdown.
            if finish:
                raise
    if finish and data['State'] != 'Running':
        raise ValueError('Only a running environment can be finished.')
    runtime.stop(path)
    data['State'] = 'Stopped'
    save(path, data)
    # Turning off Servers takes precedence over an idle timeout in progress.
    if finish and not data['Keep'] and servers_enabled():
        delete(path, data)
        return False
    return True


def remove_tools(selection, confirmations):
    """Installer preflight and shutdown, with the installer holding the exclusive tool lock."""
    tools = selection.split(',')
    confirmed = [] if confirmations == '-' else confirmations.split(',')
    if (len(set(tools)) != len(tools) or not set(tools).issubset({*SERVICE_OPTIONS, 'phpmyadmin'})
            or len(set(confirmed)) != len(confirmed) or not all(SESSION.fullmatch(key) for key in confirmed)):
        raise ToolError('Invalid tool removal selection.')
    pending = []
    with locked():
        # A newly started dependent or an unreadable neighbor must abort the
        # entire request before the first environment or inspector is stopped.
        for path in sorted(BASE.iterdir()):
            if not SESSION.fullmatch(path.name):
                continue
            _, data = load(path.name)
            if (data['State'] not in ('Running', 'Stopped', 'Failed') or len(data['Stats']) != data['Workers']
                    or any(len(pair) != 2 for pair in data['Stats'])):
                raise ValueError('Invalid environment state.')
            active, inspecting = usage(path, data)
            active = active or data['State'] == 'Running'
            dependent = active and any(data[key] for name, key in SERVICE_OPTIONS.items() if name in tools)
            if not dependent and not (inspecting and INSPECTOR_TOOLS.intersection(tools)):
                continue
            if path.name not in confirmed:
                raise ToolError('Tool usage changed. Refresh Servers before removing tools.')
            pending.append((path, data, dependent))
        for path, data, dependent in pending:
            if dependent:
                stop(path, data)
            else:
                runtime.close_inspectors(path)


def supervise(path):
    subprocess.Popen([sys.executable, '-IB', str(Path(__file__).resolve()), '_watch', path.name],
                     cwd='/', stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, close_fds=True, start_new_session=True)


def expire(path, data):
    if data['State'] != 'Running':
        return True
    if not servers_enabled():
        stop(path, data)
        return True
    # A status query would count as SQL activity and renew the lease forever.
    last = runtime.activity(path)
    if not last:
        runtime.stop(path)
        data['State'] = 'Failed'
        save(path, data)
        return True
    last = max(data['Touched'], last)
    if time.time() - last < IDLE:
        return False
    stop(path, data, finish=True)
    return True


def watch(session):
    with locked():
        path, _ = load(session)
        fd = os.open(path / '.watch', os.O_CREAT | os.O_NOFOLLOW | os.O_WRONLY, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            return
    try:
        while True:
            time.sleep(30)
            with locked():
                try:
                    if not path.exists() or expire(*load(session)):
                        return
                except (OSError, RuntimeError, subprocess.SubprocessError):
                    # Preserve data and retry transient failures on the next sweep.
                    continue
    finally:
        os.close(fd)


def start(path, data):
    data['State'] = 'Failed'
    data.pop('InnodbFlushLogAtTrxCommit', None)
    save(path, data)
    try:
        info = runtime.start(path, workers=data['Workers'], preview=data['Http'], redis=data['Redis'],
                             mysql=data['Mysql'], php=data['Php'], fast_tests=data['FastTests'])
        if not info['running'] or len(info['workers']) != data['Workers']:
            raise RuntimeError('Incomplete startup.')
        for i, worker in enumerate(info['workers'], 1):
            if worker['database'] != database_name(data, i):
                raise ValueError('Site ownership mismatch.')
        data.update(State='Running', Touched=time.time(),
                    InnodbFlushLogAtTrxCommit=info['innodb_flush_log_at_trx_commit'])
        save(path, data)
        supervise(path)
    except Exception:
        runtime.stop(path)
        data['State'] = 'Failed'
        save(path, data)
        raise


def export(path, worker):
    with tempfile.TemporaryDirectory(dir=BASE) as folder:
        target = Path(folder) / 'database.sql'
        runtime.export_db(path, worker, target)
        with target.open('rb') as stream:
            shutil.copyfileobj(stream, sys.stdout.buffer)


def request(action, options):
    if action == 'Refresh':
        return refresh()
    if action in ('Create', 'Start', 'Inspect', 'Preview', 'Touch', 'Finish'):
        require_servers()

    if action == 'PurgeInactive':
        ids = options['SessionIds']
        if not isinstance(ids, list) or not ids or len(ids) != len(set(ids)):
            raise ValueError('Select the inactive environments first.')
        selected = [load(key) for key in ids]
        for path, data in selected:
            if data['Keep'] or data['State'] != 'Stopped' or runtime.status(path)['running']:
                raise ValueError('The selection changed. Refresh first.')
        for pair in selected:
            delete(*pair)
        return {'Purged': len(ids)}

    if action == 'Create':
        validate(options)
        require_tools(options)
        check_capacity(options)
        path = BASE / secrets.token_hex(8)
        path.mkdir(mode=0o700)
        data = {k: options[k] for k in ('Workspace', 'Workers', *SERVICE_OPTIONS.values(), 'Keep', 'FastTests')}
        data.update(Session=path.name, DatabasePrefix='agents', Stats=[[0, 0]] * data['Workers'])
        start(path, data)
    else:
        path, data = load(options['Session'])
        worker = options.get('Worker', 1)
        if type(worker) is not int or not 1 <= worker <= data['Workers']:
            raise ValueError('Unknown site.')
        if action == 'Stop':
            stop(path, data)
        elif action == 'Finish':
            kept = stop(path, data, finish=True)
            return {'Session': path.name, 'Kept': kept}
        elif action == 'Purge':
            delete(path, data)
            return {'Purged': 1}
        elif action == 'Keep':
            if data['FastTests']:
                raise FastTestError('Fast test environments cannot be retained.')
            if type(options['Keep']) is not bool:
                raise ValueError('Specify whether to keep site files and databases.')
            data['Keep'] = options['Keep']
            save(path, data)
        elif action == 'Start':
            if data['State'] != 'Stopped' or runtime.status(path)['running']:
                raise ValueError('Stop the environment before restarting.')
            if not stat.S_ISREG((path / 'runtime.json').lstat().st_mode):
                raise ValueError('Missing runtime state. Create a new environment.')
            require_tools(data)
            check_capacity(data)
            start(path, data)
        elif action in ('Preview', 'Inspect', 'Export', 'Touch'):
            if action in ('Inspect', 'Export') and not data['Mysql']:
                raise ToolError('This environment has no database.')
            if action == 'Inspect' and 'phpmyadmin' not in runtime.installed_tools():
                raise ToolError('Install phpMyAdmin in Servers first.')
            if action == 'Preview' and not data['Http']:
                raise ToolError('This environment has no nginx preview.')
            rows = inventory(path, data)
            if data['State'] != 'Running':
                raise ValueError('Start this environment first.')
            data['Touched'] = time.time()
            save(path, data)
            if action == 'Inspect':
                check_capacity()
                return runtime.inspect_db(path, worker)
            if action == 'Preview':
                return {'url': rows[worker - 1]['Url']}
            if action == 'Export':
                return export(path, worker)
        else:
            raise ValueError('Unknown service action.')
    return {'Session': path.name, 'Rows': inventory(path, data)}


def main(argv):
    if os.getuid() == 0:
        raise ValueError('Run as your workspace user.')
    os.umask(0o077)
    if len(argv) == 2 and argv[0] == '_watch':
        return watch(argv[1])
    if len(argv) == 3 and argv[0] == '_remove_tools':
        return remove_tools(argv[1], argv[2])
    if argv == ['_stop_all']:
        return stop_all()
    desktop = argv == ['_request']
    bounded = argv == ['_bounded']
    if desktop or bounded:
        message = json.load(sys.stdin)
        if bounded:
            desktop = message['Desktop']
        action, options = message['Action'], message['Options']
    else:
        parser = argparse.ArgumentParser(prog='agents-services', description=__doc__)
        commands = parser.add_subparsers(dest='action', required=True)
        create = commands.add_parser('create', help='Create an environment with a 30-minute idle timeout.')
        create.add_argument('--workspace', dest='Workspace', required=True, metavar='NAME',
                            help='Name this environment. No project files are copied.')
        create.add_argument('--workers', dest='Workers', type=int, default=1, metavar='N',
                            help='Create 1 to 8 empty sites. Default is 1.')
        create.add_argument('--tools', metavar='LIST',
                            help='Comma-separated services: mysql,php,nginx,redis. Default is mysql,php.')
        create.add_argument('--http', dest='Http', action='store_true', help='Enable local browser previews.')
        create.add_argument('--redis', dest='Redis', action='store_true', help='Start a temporary cache per site.')
        storage = create.add_mutually_exclusive_group()
        storage.add_argument('--keep', dest='Keep', action='store_true',
                             help='Keep site files and databases on finish or timeout.')
        storage.add_argument('--fast-tests', dest='FastTests', action='store_true',
                             help='Speed up disposable MySQL tests. A crash can lose recent writes. '
                                  'These environments cannot be retained.')
        commands.add_parser('memory', help='Show available WSL memory and the shared server budget in MiB.')
        commands.add_parser('tools', help='List installed server tools.')
        commands.add_parser('list', help='Show environment IDs and site paths.')
        for name, help_text in (
            ('start', 'Start a stopped environment.'),
            ('stop', 'Stop an environment and retain its files and databases.'),
            ('touch', 'Renew the idle timeout.'),
            ('finish', 'Stop and delete temporary data unless kept.'),
            ('keep', 'Retain data on finish or timeout. Use --off to undo.'),
            ('export', 'Write an SQL dump to standard output.'),
            ('purge', 'Delete a stopped environment including all its files and databases.'),
        ):
            command = commands.add_parser(name, help=help_text)
            command.add_argument('Session', metavar='ID', help='Use the environment ID in the Session field.')
            if name == 'keep':
                command.add_argument('--off', dest='Keep', action='store_false')
            if name == 'export':
                command.add_argument('--worker', dest='Worker', type=int, default=1, metavar='N',
                                     help='Select a site by number. Default is 1.')
            if name == 'purge':
                command.add_argument('--confirm', action='store_true', required=True)
        options = vars(parser.parse_args(argv))
        action = options.pop('action').title()
        if action == 'Create':
            selection = options.pop('tools')
            if selection is not None:
                tools = selection.split(',')
                if len(set(tools)) != len(tools) or not set(tools).issubset(SERVICE_OPTIONS):
                    parser.error('Choose a comma-separated list of mysql, php, nginx and redis.')
                for tool, key in SERVICE_OPTIONS.items():
                    options[key] = options.get(key, False) or tool in tools
        if action == 'List':
            action = 'Refresh'
    if action == 'Tools':
        print(json.dumps({'Tools': runtime.installed_tools(), 'ServersEnabled': servers_enabled()}))
        return
    if action == 'Memory':
        print(json.dumps(memory_info()))
        return
    needs_tools = action in ('Create', 'Start', 'Inspect')
    if needs_tools and not bounded:
        require_servers()
        return run_in_scope(action, options, desktop)
    with (shared_tools() if needs_tools else nullcontext()), locked():
        result = request(action, options)
        if desktop and result is not None and action != 'Refresh':
            result.update(request('Refresh', {}))
        if result is not None:
            print(json.dumps(result))


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except CapacityError as error:
        print(error, file=sys.stderr)
        sys.exit(76 if isinstance(error, LowMemoryError) else 75)
    except (FastTestError, ToolError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
    except Exception as error:
        print(f'Server operation failed ({type(error).__name__}). Check the environment ID, '
              'site number and status in Servers.', file=sys.stderr)
        sys.exit(1)
