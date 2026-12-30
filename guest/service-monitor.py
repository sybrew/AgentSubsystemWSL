# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Stream changes to the Servers page without renewing any site's idle timeout."""

from contextlib import contextmanager
import json
import os
import re
import select
import sys
import time


@contextmanager
def shared(directory, *, optional=False):
    import fcntl

    fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)

    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            if not optional:
                raise
            yield False
        else:
            yield True
    finally:
        os.close(fd)


def site_rows(manager, session, tools, enabled, *, writing=False):
    # The normal inventory also queries MySQL, saves statistics and repairs
    # interrupted sessions. Only explicit requests should do that work.
    path, data = manager.load(session)
    runtime = manager.runtime
    state = runtime._read(path)
    running = runtime._running(path, state)
    status = data['State']
    flush = data.get('InnodbFlushLogAtTrxCommit')

    if status not in ('Running', 'Stopped', 'Failed') or len(data['Stats']) != data['Workers']:
        raise ValueError('Invalid environment state.')

    if flush is not None and (type(flush) is not int or flush not in (1, 2)):
        raise ValueError('Invalid database settings.')

    # start() writes a provisional Failed record before launching any process.
    # The site is ready only when both records and the process checks agree.
    if writing and (status == 'Failed' or running != (status == 'Running')):
        status = 'Pending'
        running = False
    elif running:
        if state['count'] != data['Workers'] or state['db_prefix'] != data['DatabasePrefix']:
            raise ValueError('Unexpected site configuration.')
        status = 'Running'
    elif status == 'Running':
        status = 'Failed'

    missing = manager.missing_tools(data, tools)
    rows = []

    for index, (tables, size) in enumerate(data['Stats'], 1):
        if any(type(value) is not int or value < 0 for value in (tables, size)):
            raise ValueError('Invalid database statistics.')
        site = path / str(index)
        url = ''

        if enabled and running and data['Http']:
            url = state['urls'][str(index)]
            match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{3,4})/', url)

            if not match or not 1024 <= int(match[1]) <= 65535:
                raise ValueError('Invalid preview address.')

        # Never pass through runtime records, connection data or credentials.
        rows.append({
            'Session': session, 'Workspace': data['Workspace'], 'Worker': index,
            'Database': manager.database_name(data, index), 'Site': str(site / 'site'),
            'Config': str(site / 'connection.json'), 'State': status,
            'Tables': tables, 'Bytes': size, 'Keep': data['Keep'], 'FastTests': data['FastTests'],
            'InnodbFlushLogAtTrxCommit': flush,
            'Mysql': data['Mysql'], 'Php': data['Php'], 'Redis': data['Redis'], 'Http': data['Http'],
            'Url': url, 'Inspector': running and runtime._inspecting(path, state, index),
            'MissingTools': missing,
        })

    return rows


def published_rows(manager, path, tools, enabled, locked):
    if locked:
        return site_rows(manager, path.name, tools, enabled)

    # One writer can hold the global lock for the entire database startup.
    # The guest publishes both records by atomic replacement. Recheck their
    # identities around the read so an update can't mix two generations.
    manager.check_directory(path)
    records = (path / 'session.json', path / 'runtime.json')
    before = [record.lstat() for record in records]
    rows = site_rows(manager, path.name, tools, enabled, writing=True)

    # Reading a freshly published file can update its access time. Compare
    # identities only, since the controller always writes a new inode.
    if any(not os.path.samestat(record.lstat(), prior) for record, prior in zip(records, before)):
        return []
    return rows


def snapshot(manager):
    # Always wait for publication of a complete tool generation. Environment
    # changes can be observed independently, without delaying the writer.
    try:
        with shared(manager.SERVICE_BASE):
            tools = manager.runtime.installed_tools()
            enabled = manager.servers_enabled()
            result = {'Rows': [], 'Unreadable': 0, 'Tools': tools, 'ServersEnabled': enabled}

            try:
                manager.check_directory(manager.BASE)
            except FileNotFoundError:
                return result

            with shared(manager.BASE, optional=True) as locked:
                for path in sorted(manager.BASE.iterdir()):
                    if not manager.SESSION.fullmatch(path.name):
                        continue

                    try:
                        result['Rows'].extend(published_rows(manager, path, tools, enabled, locked))
                    except FileNotFoundError:
                        # Creation and removal can straddle directory enumeration.
                        if locked:
                            result['Unreadable'] += 1
                    except (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError, RuntimeError):
                        result['Unreadable'] += 1
            return result
    except BlockingIOError:
        return None


def stream(manager):
    previous = None
    sent = time.monotonic()

    while True:
        current = snapshot(manager)
        now = time.monotonic()

        if current is not None and current != previous:
            print(json.dumps(current, separators=(',', ':'), allow_nan=False), flush=True)
            previous = current
            sent = now
        elif now - sent >= 5:
            print(flush=True)
            sent = now

        # Windows holds stdin open only for the lifetime of the monitor.
        if select.select([0], [], [], 1)[0]:
            return


if __name__ == '__main__':
    import pwd

    if os.getuid() == 0 or pwd.getpwuid(os.getuid()).pw_name != 'agent':
        raise SystemExit('Server monitoring requires the Linux agent account.')
    sys.path.insert(0, '/opt/agentswsl-services')
    import ass_services

    try:
        stream(ass_services)
    except BrokenPipeError:
        pass
