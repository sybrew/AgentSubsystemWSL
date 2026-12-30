# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

"""Run one private Linux development session. The caller serializes its operations."""

import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import stat
import subprocess
import tempfile
import time


ROOT = Path('/opt/agentswsl-services/current')
INSPECT_SECONDS = 10 * 60
MAX_WORKERS = 32

# SSH clients can pick a different unprivileged port on every connection.
FORWARDED_PORT = (r'102[4-9]|10[3-9][0-9]|1[1-9][0-9]{2}|[2-9][0-9]{3}|'
                  r'[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5]')

# Sites are often installed after nginx starts. Register preinitialized WordPress
# filters for this request only, after core applies WP_HOME and WP_SITEURL.
# Leave other origins, subdirectory paths, wp-config.php and stored options alone.
WORDPRESS_PREVIEW = r"""<?php
if ( ! is_file( $_SERVER['DOCUMENT_ROOT'] . '/wp-includes/plugin.php' ) ) {
    return;
}

( static function ( $origin ) {
    $filter = [
        'accepted_args' => 1,
        'function'      => static function ( $url ) use ( $origin ) {
            if ( ! is_string( $url ) ) {
                return $url;
            }

            return preg_replace( '~^http://(?:127[.]0[.]0[.]1|localhost):[0-9]+(?=/|$)~i', $origin, $url );
        },
    ];
    $GLOBALS['wp_filter']['option_home'][11][]    = $filter;
    $GLOBALS['wp_filter']['option_siteurl'][11][] = $filter;
} )( $_SERVER['AGENTS_PREVIEW_ORIGIN'] );
"""


def installed_tools():
    """Return only selected tools with the files needed to use them."""
    programs = {'mysql': ('mysql', 'mysqld', 'mysqldump'), 'php': ('php', 'php-fpm'),
                'nginx': ('nginx',), 'redis': ('redis-server', 'redis-cli')}
    marker = ROOT / '.tools'
    # The original full installation predates the selection manifest.
    selected = set(marker.read_text().strip().split(',')) if marker.exists() else {*programs, 'phpmyadmin'}
    tools = [name for name, commands in programs.items() if name in selected and
             all(os.access(ROOT / 'bin' / command, os.X_OK) for command in commands)]
    if ('phpmyadmin' in selected and {'mysql', 'php', 'nginx'}.issubset(tools)
            and (ROOT / 'usr/share/phpmyadmin/index.php').is_file()):
        tools.append('phpmyadmin')
    return tools


def _session(path):
    path = Path(path)
    if (not path.is_absolute() or path.resolve() != path or len(str(path)) > 77
            or not re.fullmatch(r'/[A-Za-z0-9_./-]+', str(path))
            or not re.fullmatch(r'[0-9a-f]{16}', path.name)):
        raise ValueError('Use a short, dedicated Linux session directory.')
    _directory(path)
    return path


def _directory(path):
    path.mkdir(mode=0o700, exist_ok=True)
    meta = path.lstat()
    if not stat.S_ISDIR(meta.st_mode) or meta.st_uid != os.getuid() or meta.st_mode & 0o077:
        raise ValueError('Service directories must be private and owned by the Linux user.')
    return path


def _write(path, text):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode='w', encoding='utf-8', delete=False) as output:
        staged = Path(output.name)
        output.write(text)

    try:
        os.replace(staged, path)
    finally:
        staged.unlink(missing_ok=True)


def _save(path, state):
    _write(path / 'runtime.json', json.dumps(state))


def _read(path):
    file = path / 'runtime.json'
    if not file.exists():
        return None
    if not stat.S_ISREG(file.lstat().st_mode):
        raise ValueError('Unsafe runtime state.')
    state = json.loads(file.read_text())
    # Environments created before the rename keep their original grants.
    state.setdefault('db_prefix', 'ass')
    if (state['id'] != path.name or type(state['count']) is not int or not 1 <= state['count'] <= MAX_WORKERS
            or state['db_prefix'] not in ('agents', 'ass')):
        raise ValueError('Invalid service session.')
    return state


def _bin(name):
    return str(ROOT / 'bin' / name)


def _env(path):
    return {'PATH': f'{ROOT}/bin:/usr/bin:/bin', 'HOME': str(path), 'LANG': 'C.UTF-8',
            'TMPDIR': str(path / 'tmp'), 'TZ': 'UTC', 'MYSQL_HISTFILE': '/dev/null'}


def _boot():
    return Path('/proc/sys/kernel/random/boot_id').read_text().strip()


def _identity(pid):
    # Field 22 is the process start tick. The preceding comm field may contain spaces.
    try:
        fields = Path(f'/proc/{pid}/stat').read_bytes().rsplit(b') ', 1)[1].split()
        if fields[0] != b'Z' and int(fields[2]) == pid:
            return int(fields[19])
    except (FileNotFoundError, ProcessLookupError):
        pass
    return None


def _alive(path, record):
    if not record or record['boot'] != _boot():
        return False
    pid = record['pid']
    if type(pid) is not int or pid <= 1 or not record['tick'] or _identity(pid) != record['tick']:
        return False

    try:
        proc = Path(f'/proc/{pid}')
        return proc.stat().st_uid == os.getuid() and os.fsencode(path) + b'/' in (proc / 'cmdline').read_bytes()
    except (FileNotFoundError, ProcessLookupError):
        return False


def _launch(path, state, name, args, ready, timeout=15):
    log = os.open(path / 'services.log', os.O_APPEND | os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
    try:
        child = subprocess.Popen(args, cwd=path, env=_env(path), stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=log, start_new_session=True, umask=0o077)
    finally:
        os.close(log)
    record = {'pid': child.pid, 'tick': _identity(child.pid), 'boot': _boot()}
    state['processes'][name] = record

    try:
        _save(path, state)
        end = time.monotonic() + timeout

        while time.monotonic() < end and child.poll() is None:
            if ready() and _alive(path, record):
                return
            time.sleep(.08)
        raise RuntimeError(f'{name} failed to start. Check the session services log.')
    except BaseException:
        if child.poll() is None:
            child.terminate()
        raise


def _end(path, state, name):
    record = state['processes'].get(name)
    if _alive(path, record):
        try:
            fd = os.pidfd_open(record['pid'])
            try:
                # Check the session again after acquiring a stable process handle.
                if _alive(path, record):
                    signal.pidfd_send_signal(fd, signal.SIGTERM)
            finally:
                os.close(fd)
        except ProcessLookupError:
            pass
        end = time.monotonic() + (30 if name == 'mysql' else 5)

        while _alive(path, record):
            if time.monotonic() >= end:
                raise RuntimeError(f'{name} is still stopping. Try again before deleting its data.')
            time.sleep(.08)
    state['processes'].pop(name, None)


def _sql(path, query, *, checking=False, credentials=None):
    defaults = credentials or path / 'admin.cnf'
    result = subprocess.run(
        [_bin('mysql'), f'--defaults-file={defaults}', '--batch', '--skip-column-names',
         '--connect-timeout=2', '--skip-reconnect', '--skip-auto-rehash'],
        input=query, text=True, env=_env(path), cwd=path, capture_output=True, timeout=8,
    )
    if checking:
        return result.returncode == 0
    if result.returncode:
        # Server diagnostics may contain account passwords or SQL from the client.
        raise RuntimeError('The private MySQL session did not accept the requested operation.')
    return result.stdout.splitlines()


def _db(path, index, state=None):
    # No wildcards. MySQL may treat underscores in database-level grants as wildcards.
    prefix = 'ass' if state and state.get('db_prefix') == 'ass' else 'agents'
    return f'{prefix}{path.name}w{index}'


def _worker(state, index):
    if not state or type(index) is not int or not 1 <= index <= state['count']:
        raise ValueError('Choose an existing session worker.')


def _mysql(path, state, fresh):
    data = _directory(path / 'mysql')
    sock = path / 'mysql.sock'
    flush = 2 if state.get('fast_tests', False) else 1
    args = [_bin('mysqld'), f'--datadir={data}', f'--socket={sock}', f'--tmpdir={path}/tmp',
            f'--pid-file={path}/mysql.pid', '--skip-networking', '--mysqlx=OFF', '--skip-log-bin',
            '--secure-file-priv=NULL', '--local-infile=OFF', '--skip-name-resolve', '--default-time-zone=+00:00',
            f'--innodb-flush-log-at-trx-commit={flush}', '--innodb-flush-log-at-timeout=1',
            '--innodb-buffer-pool-size=64M', '--performance-schema=OFF']
    if fresh:
        if any(data.iterdir()):
            raise RuntimeError('Refusing to initialize an existing database directory.')
        result = subprocess.run(args + ['--initialize-insecure'], cwd=path, env=_env(path),
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=120, umask=0o077)
        if result.returncode:
            raise RuntimeError('Could not initialize the private MySQL data directory.')
        password = secrets.token_hex(24)
        _write(path / 'admin.cnf', f'[client]\nuser=root\npassword={password}\nprotocol=socket\nsocket={sock}\n')
        # Set the password before accepting connections. Never expose it in the command line.
        _write(path / 'init.sql', f"ALTER USER 'root'@'localhost' IDENTIFIED BY '{password}';\n")
        args.append(f'--init-file={path}/init.sql')

    try:
        _launch(path, state, 'mysql', args, lambda: sock.is_socket() and _sql(path, 'SELECT 1;', checking=True), 60)
        # Verify the private server itself before handing out a site or resuming a retained database.
        actual = _sql(path, 'SELECT @@GLOBAL.innodb_flush_log_at_trx_commit, @@GLOBAL.innodb_flush_log_at_timeout;')
        if actual != [f'{flush}\t1']:
            raise RuntimeError('MySQL did not apply the requested durability settings.')
        state['innodb_flush_log_at_trx_commit'] = flush
    finally:
        (path / 'init.sql').unlink(missing_ok=True)


def _connection(path, index, state, fresh):
    db = _db(path, index, state)
    root = _directory(path / str(index))
    site = root / 'site'
    site.mkdir(mode=0o700, exist_ok=True)
    if not stat.S_ISDIR(site.lstat().st_mode):
        raise ValueError('The site directory cannot be redirected.')
    _directory(root / 'tmp')
    config = root / 'connection.json'
    details = {'php_fpm': str(root / 'fpm.sock') if state.get('php', True) else '',
               'redis': str(root / 'redis.sock') if state['redis'] else '',
               'site': str(site), 'preview': ''}
    if not state.get('mysql', True):
        return details

    if fresh:
        password = secrets.token_hex(24)
        _sql(path, f"CREATE DATABASE {db} CHARACTER SET utf8mb4; "
                   f"CREATE USER '{db}'@'localhost' IDENTIFIED BY '{password}'; "
                   f"GRANT ALL ON {db}.* TO '{db}'@'localhost';")
    else:
        password = json.loads(config.read_text())['password']
        if not re.fullmatch('[a-f0-9]{48}', password):
            raise RuntimeError('The worker credentials are incomplete.')
        # A healthy server does not imply the retained worker can still use its
        # database. Check as that user, keeping its password off the command line.
        with tempfile.NamedTemporaryFile(dir=root, mode='w', encoding='ascii') as login:
            login.write(f'[client]\nuser={db}\npassword={password}\nprotocol=socket\n'
                        f'socket={path}/mysql.sock\ndatabase={db}\n')
            login.flush()
            if _sql(path, 'SELECT DATABASE();', credentials=login.name) != [db]:
                raise RuntimeError('The worker could not open its database.')
    return {**details, 'database': db, 'user': db, 'password': password, 'host': 'localhost',
            'socket': str(path / 'mysql.sock')}


def _redis(path, state, index):
    root = path / str(index)
    sock = root / 'redis.sock'
    args = [_bin('redis-server'), '--port', '0', '--unixsocket', str(sock), '--unixsocketperm', '700',
            '--maxmemory', '64mb', '--maxmemory-policy', 'allkeys-lru',
            '--dir', str(root), '--save', '', '--appendonly', 'no', '--daemonize', 'no', '--set-proc-title', 'no']
    _launch(path, state, f'redis{index}', args, lambda: sock.is_socket() and _redis_query(sock, 'PING') == b'+PONG\r\n')


def _redis_query(sock, command):
    try:
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(.5)
            client.connect(str(sock))
            client.sendall(command.encode('ascii') + b'\r\n')
            return client.recv(65536)
    except OSError:
        return b''


def _pool(root, index, inspect=False):
    pool = f"""[worker{index}]
listen = {root}/fpm.sock
listen.mode = 0600
pm = ondemand
pm.max_children = 4
pm.process_idle_timeout = 60s
clear_env = yes
security.limit_extensions = .php
access.log = {root}/activity.log
access.format = "%s"
env[PATH] = {ROOT}/bin:/usr/bin:/bin
env[HOME] = {root}
env[TMPDIR] = {root}/tmp
php_admin_value[date.timezone] = UTC
php_admin_value[session.save_path] = {root}/tmp
php_admin_value[upload_tmp_dir] = {root}/tmp
php_admin_value[sys_temp_dir] = {root}/tmp
php_admin_value[display_errors] = Off
"""
    # Retain the original environment names for existing site scripts.
    if inspect:
        return pool + f'env[AGENTS_PMA_CONFIG] = {root}\nenv[ASS_PMA_CONFIG] = {root}\n'
    return pool + f'env[AGENTS_CONNECTION] = {root}/connection.json\nenv[ASS_CONNECTION] = {root}/connection.json\n'


def _fpm(path, state, root, indexes, inspector=False):
    conf = root / 'php-fpm.conf'
    sockets = []
    pools = []

    for index in indexes:
        worker = root if inspector else root / str(index)
        pools.append(_pool(worker, index, inspector))
        sock = worker / 'fpm.sock'
        sock.unlink(missing_ok=True)
        sockets.append(sock)

    _write(conf, f'[global]\ndaemonize = no\nerror_log = {path}/services.log\n' + ''.join(pools))
    args = [_bin('php-fpm'), '-F', '-y', str(conf), '-d', 'opcache.enable=1',
            '-d', 'opcache.validate_timestamps=1', '-d', 'opcache.revalidate_freq=0']
    name = f'inspect-fpm{indexes[0]}' if inspector else 'php-fpm'
    _launch(path, state, name, args, lambda: all(sock.is_socket() for sock in sockets))


def _port():
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def _site(port, root, public, inspector, marker, php=True):
    # The database inspector is never forwarded. Only site previews
    # accept localhost, and only the assigned port works on the numeric host.
    if inspector:
        authority = f"""
        if ($http_host != "127.0.0.1:{port}") {{ return 403; }}
        if ($http_sec_fetch_site = cross-site) {{ return 403; }}
        if ($http_origin !~ ^(http://127[.]0[.]0[.]1:{port})?$) {{ return 403; }}"""
        server_name, server_port = '$server_name', '$server_port'
        preview = ''
    else:
        # Compare the complete Host header before using it. Keep directory
        # redirects relative so nginx never switches to the tunnel's back end.
        authority = f"""
        absolute_redirect off;
        set $preview_name 127.0.0.1;
        set $preview_port $server_port;
        if ($http_host ~ "^localhost:({FORWARDED_PORT})$") {{
            set $preview_name localhost;
            set $preview_port $1;
        }}
        if ($http_host != "$preview_name:$preview_port") {{ return 403; }}"""
        server_name, server_port = '$preview_name', '$preview_port'
        preview = """
            fastcgi_param HTTP_HOST $http_host;
            fastcgi_param AGENTS_PREVIEW_ORIGIN http://$http_host;
            fastcgi_param HTTP_FORWARDED "";
            fastcgi_param HTTP_X_FORWARDED_HOST "";
            fastcgi_param HTTP_X_FORWARDED_PORT "";
            fastcgi_param HTTP_X_FORWARDED_PROTO "";"""

        if php:
            authority += f"""
        set $preview_php "";
        if (-f {public}/wp-settings.php) {{
            set $preview_php "auto_prepend_file={root}/preview-wordpress.php";
        }}"""
            preview += """
            fastcgi_param PHP_VALUE $preview_php if_not_empty;"""

    common = f"""
    server {{
        listen 127.0.0.1:{port};
        server_name 127.0.0.1;{authority}
        root {public};
        access_log {root}/activity.log activity;
        location = /{marker} {{ return 204; }}
        location ~ /\\. {{ return 404; }}
        location ~* \\.(?:sql|ini|log|cnf|bak|env|inc)$ {{ return 404; }}
"""
    if not php and not inspector:
        # Without a PHP handler nginx would otherwise serve script source.
        return common + """
        index index.html;
        location ~* \\.(?:php|phtml|phar) { return 404; }
        location / { try_files $uri $uri/ =404; }
    }
"""
    return common + f"""
        index index.php index.html;
        location / {{ try_files $uri $uri/ /index.php?$query_string; }}
        location ~* \\.php$ {{
            try_files $uri =404;
            fastcgi_pass unix:{root}/fpm.sock;
            fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
            fastcgi_param SCRIPT_NAME $fastcgi_script_name;
            fastcgi_param REQUEST_METHOD $request_method;
            fastcgi_param REQUEST_URI $request_uri;
            fastcgi_param QUERY_STRING $query_string;
            fastcgi_param CONTENT_TYPE $content_type;
            fastcgi_param CONTENT_LENGTH $content_length;
            fastcgi_param DOCUMENT_URI $document_uri;
            fastcgi_param DOCUMENT_ROOT $document_root;
            fastcgi_param SERVER_PROTOCOL $server_protocol;
            fastcgi_param SERVER_NAME {server_name};
            fastcgi_param SERVER_ADDR $server_addr;
            fastcgi_param SERVER_PORT {server_port};{preview}
            fastcgi_param REMOTE_ADDR $remote_addr;
            fastcgi_param REMOTE_PORT $remote_port;
            fastcgi_param GATEWAY_INTERFACE CGI/1.1;
            fastcgi_param REDIRECT_STATUS 200;
            fastcgi_param HTTP_PROXY "";
            fastcgi_param HTTP_AUTHORIZATION $http_authorization;
        }}
    }}
"""


def _http_ready(port, marker):
    try:
        with socket.create_connection(('127.0.0.1', port), timeout=.5) as client:
            client.sendall(f'GET /{marker} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n'.encode())
            return client.recv(128).startswith(b'HTTP/1.1 204 ')
    except OSError:
        return False


def _http(path, state, root, indexes, inspector=False):
    ports = {}
    sites = []
    marker = secrets.token_hex(16)

    for index in indexes:
        port = _port()
        while port in ports.values():
            port = _port()
        ports[index] = port
        worker = root if inspector else root / str(index)
        public = ROOT / 'usr/share/phpmyadmin' if inspector else worker / 'site'

        if not inspector and state.get('php', True):
            _write(worker / 'preview-wordpress.php', WORDPRESS_PREVIEW)

        sites.append(_site(port, worker, public, inspector, marker, state.get('php', True)))
    conf = root / 'nginx.conf'
    settings = f"""daemon off;
worker_processes 1;
error_log stderr;
pid {root}/http.pid;
events {{ worker_connections 128; }}
http {{
    log_format activity '$status';
    access_log off;
    server_tokens off;
    client_max_body_size 32m;
    client_body_temp_path {root}/tmp/body;
    fastcgi_temp_path {root}/tmp/fcgi;
    proxy_temp_path {root}/tmp/proxy;
    uwsgi_temp_path {root}/tmp/uwsgi;
    scgi_temp_path {root}/tmp/scgi;
    types {{
        text/html html htm;
        text/css css;
        text/javascript js mjs;
        application/json json;
        application/wasm wasm;
        font/woff woff;
        font/woff2 woff2;
        image/svg+xml svg;
        image/png png;
        image/jpeg jpg jpeg;
        image/webp webp;
        image/gif gif;
        image/x-icon ico;
    }}
"""
    _write(conf, settings + ''.join(sites) + '}\n')
    args = [_bin('nginx'), '-p', str(root) + '/', '-c', str(conf)]
    name = f'inspect-http{indexes[0]}' if inspector else 'http'
    _launch(path, state, name, args, lambda: all(_http_ready(port, marker) for port in ports.values()))
    return {i: f'http://127.0.0.1:{port}/' for i, port in ports.items()}


def _running(path, state):
    if not state or not state['ready']:
        return False
    expected = []
    if state.get('mysql', True):
        if not (path / 'mysql.sock').is_socket():
            return False
        expected.append('mysql')
    if state.get('php', True):
        expected.append('php-fpm')
    if state['preview']:
        expected.append('http')

    for i in range(1, state['count'] + 1):
        worker = path / str(i)
        if state.get('php', True) and not (worker / 'fpm.sock').is_socket():
            return False

        if state['redis']:
            expected.append(f'redis{i}')
            if not (worker / 'redis.sock').is_socket():
                return False
    return bool(expected) and all(_alive(path, state['processes'].get(name)) for name in expected)


def _require_running(path, index):
    state = _read(path)
    _worker(state, index)
    if not _running(path, state):
        raise RuntimeError('Start this service session first.')
    if not state.get('mysql', True):
        raise ValueError('This environment has no database.')
    return state


def _close_inspector(path, state, index):
    _worker(state, index)
    _end(path, state, f'inspect-http{index}')
    _end(path, state, f'inspect-fpm{index}')
    if _alive(path, state['processes'].get('mysql')):
        _sql(path, f"DROP USER IF EXISTS 'view{_db(path, index, state)}'@'localhost';")
    state['inspectors'].pop(str(index), None)


def _inspecting(path, state, index):
    # A partially stopped inspector can still have an open listener or PHP pool.
    return str(index) in state['inspectors'] and any(
        _alive(path, state['processes'].get(f'inspect-{kind}{index}')) for kind in ('http', 'fpm')
    )


def removal_usage(path, workers, mysql, php, preview, redis, db_prefix):
    """Read-only preflight. Include surviving processes from interrupted starts."""
    path = _session(path)
    state = _read(path)
    if (not state or state['count'] != workers or state['db_prefix'] != db_prefix
            or state.get('mysql', True) is not mysql or state.get('php', True) is not php
            or state['preview'] is not preview or state['redis'] is not redis
            or type(state['ready']) is not bool or not isinstance(state['urls'], dict)
            or not isinstance(state['inspectors'], dict) or not isinstance(state['processes'], dict)):
        raise ValueError('Environment and runtime disagree.')
    names = {name for name, enabled in [('mysql', mysql), ('php-fpm', php), ('http', preview)] if enabled}
    if redis:
        names.update(f'redis{i}' for i in range(1, workers + 1))
    sites = {str(i) for i in range(1, workers + 1)}
    for key in state['inspectors']:
        if not mysql or key not in sites:
            raise ValueError('Invalid inspector site.')
        names.update((f'inspect-http{key}', f'inspect-fpm{key}'))
    if not names.issuperset(state['processes']):
        raise ValueError('Unexpected server process.')
    active = {name for name, record in state['processes'].items() if _alive(path, record)}
    return bool(active), any(name.startswith('inspect-') for name in active)


def close_inspectors(path):
    """Close the inspection tools and revoke their logins without stopping the site."""
    path = _session(path)
    state = _read(path)
    for key in list(state['inspectors']):
        _close_inspector(path, state, int(key))
        _save(path, state)


def _stop(path, state):
    state['ready'] = False
    _save(path, state)
    failures = []

    for name in reversed(list(state['processes'])):
        try:
            _end(path, state, name)
        except (OSError, RuntimeError) as error:
            failures.append(error)
    # Keep inspector records for reboot recovery. Remove their MySQL accounts
    # before serving a resumed session, even after an interrupted shutdown.
    _save(path, state)
    if failures:
        raise failures[0]


def stop(path):
    """Stop only processes belonging to this session. Keep its databases and sites."""
    path = _session(path)
    state = _read(path)
    if state:
        _stop(path, state)


def status(path):
    path = _session(path)
    state = _read(path)
    if not _running(path, state):
        return {'running': False, 'workers': []}
    indexes = range(1, state['count'] + 1)
    counts = {}
    if state.get('mysql', True):
        names = ','.join(f"'{_db(path, i, state)}'" for i in indexes)
        query = ('SELECT TABLE_SCHEMA,COUNT(*),COALESCE(SUM(DATA_LENGTH+INDEX_LENGTH),0) '
                 f'FROM information_schema.tables WHERE TABLE_SCHEMA IN ({names}) GROUP BY TABLE_SCHEMA;')
        for row in _sql(path, query):
            db, tables, size = row.split('\t')
            counts[db] = int(tables), int(size)
    workers = []

    for index in indexes:
        db = _db(path, index, state) if state.get('mysql', True) else ''
        root = path / str(index)
        tables, size = counts.get(db, (0, 0))
        workers.append({'index': index, 'database': db, 'site': str(root / 'site'),
                        'inspector': _inspecting(path, state, index),
                        'preview': state['urls'].get(str(index), ''), 'tables': tables,
                        'bytes': size, 'config': str(root / 'connection.json')})
    return {'running': True, 'workers': workers,
            'innodb_flush_log_at_trx_commit': state.get('innodb_flush_log_at_trx_commit')}


def start(path, workers=1, preview=False, redis=False, fast_tests=False, mysql=True, php=True):
    """Start a fresh session or resume a stopped session with the same data."""
    path = _session(path)
    if type(workers) is not int or not 1 <= workers <= MAX_WORKERS:
        raise ValueError(f'Choose between 1 and {MAX_WORKERS} workers.')
    if type(fast_tests) is not bool or (fast_tests and not mysql):
        raise ValueError('Invalid fast test option.')
    tools = {'mysql': mysql, 'php': php, 'preview': preview, 'redis': redis}
    if any(type(value) is not bool for value in tools.values()) or not any(tools.values()):
        raise ValueError('Select at least one service.')
    if os.getuid() == 0:
        raise RuntimeError('Run services as the Linux agent account.')
    state = _read(path)
    if state:
        if (state['count'] != workers or state.get('fast_tests', False) is not fast_tests
                or any(state.get(key, True) is not value for key, value in tools.items())):
            raise ValueError('This session uses different service options.')
        if _running(path, state):
            return status(path)
        _stop(path, state)
        if not state['initialized']:
            raise RuntimeError('This session did not finish initialization. Create a fresh session.')
    else:
        state = {'id': path.name, 'count': workers, **tools, 'db_prefix': 'agents', 'processes': {},
                 'inspectors': {}, 'initialized': False, 'ready': False, 'urls': {}}
    state['fast_tests'] = fast_tests
    state.pop('innodb_flush_log_at_trx_commit', None)
    _directory(path / 'tmp')
    indexes = range(1, workers + 1)
    _save(path, state)

    try:
        if mysql:
            _mysql(path, state, not state['initialized'])

        for key in list(state['inspectors']):
            _close_inspector(path, state, int(key))
        settings = {}

        for index in indexes:
            settings[index] = _connection(path, index, state, not state['initialized'])
            if redis:
                _redis(path, state, index)
        if php:
            _fpm(path, state, path, indexes)
        urls = _http(path, state, path, indexes) if preview else {}
        state['urls'] = {str(i): url for i, url in urls.items()}

        for index, config in settings.items():
            config['preview'] = urls.get(index, '')
            _write(path / str(index) / 'connection.json', json.dumps(config, indent=2) + '\n')
        state.update(initialized=True, ready=True, activity=time.time(), counters=None)
        _save(path, state)
        result = status(path)
        if not result['running']:
            raise RuntimeError('A service stopped before the session was ready.')
        activity(path)
        return result
    except BaseException:
        _stop(path, state)
        raise


def inspect_db(path, index):
    """Serve one database on loopback with temporary, read-only browser login."""
    path = _session(path)
    state = _require_running(path, index)
    if str(index) in state['inspectors']:
        _close_inspector(path, state, index)
    root = _directory(path / str(index) / 'inspect')
    _directory(root / 'tmp')
    db = _db(path, index, state)
    user = 'view' + db
    password = secrets.token_hex(18)
    # phpMyAdmin uses its own PHP pool. Enforce the database boundary in MySQL,
    # even if a browser sends a query for another database.
    config = f"""<?php
$cfg['TempDir'] = '{root}/tmp';
$cfg['AllowArbitraryServer'] = false;
$cfg['VersionCheck'] = false;
$cfg['SendErrorReports'] = 'never';
$cfg['Servers'][1] = [
    'host' => 'localhost',
    'socket' => '{path}/mysql.sock',
    'auth_type' => 'http',
    'AllowNoPassword' => false,
    'AllowRoot' => false,
    'AllowDeny' => ['order' => 'explicit', 'rules' => ['allow {user} from 127.0.0.1']],
    'only_db' => ['{db}'],
];
"""
    _write(root / 'config.inc.php', config)
    state['inspectors'][str(index)] = time.time() + INSPECT_SECONDS
    _save(path, state)

    try:
        _sql(path, f"DROP USER IF EXISTS '{user}'@'localhost'; "
                   f"CREATE USER '{user}'@'localhost' IDENTIFIED BY '{password}'; "
                   f"GRANT SELECT, SHOW VIEW ON {db}.* TO '{user}'@'localhost';")
        _fpm(path, state, root, [index], inspector=True)
        url = _http(path, state, root, [index], inspector=True)[index]
        state['activity'] = time.time()
        _save(path, state)
        return {'url': url, 'user': user, 'password': password}
    except BaseException:
        _close_inspector(path, state, index)
        _save(path, state)
        raise


def export_db(path, index, destination):
    """Export a new, private SQL file without overwriting an existing file."""
    path = _session(path)
    state = _require_running(path, index)
    destination = Path(destination)
    fd = os.open(destination, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)

    try:
        with os.fdopen(fd, 'wb') as output:
            result = subprocess.run(
                [_bin('mysqldump'), f'--defaults-file={path}/admin.cnf', '--single-transaction',
                 '--skip-lock-tables', '--set-gtid-purged=OFF', '--no-tablespaces', '--hex-blob',
                 '--tz-utc', _db(path, index, state)],
                env=_env(path), cwd=path, stdin=subprocess.DEVNULL, stdout=output,
                stderr=subprocess.PIPE, timeout=300,
            )
            if result.returncode or output.tell() == 0:
                raise RuntimeError('Could not export this database.')
    except BaseException:
        destination.unlink(missing_ok=True)
        raise
    state['activity'] = time.time()
    _save(path, state)


def activity(path):
    """Housekeeping sweep. Track requests and database work without scanning files."""
    path = _session(path)
    state = _read(path)
    if not _running(path, state):
        return 0.0
    now = time.time()
    changed = False

    for key, expiry in list(state['inspectors'].items()):
        if now >= expiry:
            _close_inspector(path, state, int(key))
            changed = True
    # The mysql client issues a SELECT on connect. Subtract this session's own
    # work before comparing counters, or the idle sweep itself keeps MySQL alive.
    counters = {}
    delta = {}
    rows = []
    if state.get('mysql', True):
        rows = _sql(path, "SHOW GLOBAL STATUS WHERE Variable_name IN "
                    "('Com_insert','Com_select','Com_update','Com_delete','Com_create_table','Com_replace'); "
                    "SHOW SESSION STATUS LIKE 'Com_select';")

    for row in rows:
        key, value = row.split('\t')
        if key in counters:
            delta[key] = int(value)
        else:
            counters[key] = int(value)
    last_request = state['activity']

    for index in range(1, state['count'] + 1):
        root = path / str(index)
        if state['redis']:
            info = _redis_query(root / 'redis.sock', 'INFO commandstats')
            for command, calls in re.findall(rb'cmdstat_(\w+):calls=(\d+)', info):
                if command not in (b'info', b'ping', b'command'):
                    counters[f'{index}:{command.decode("ascii")}'] = int(calls)

        for log in (root / 'activity.log', root / 'inspect/activity.log'):
            try:
                last_request = max(last_request, log.stat().st_mtime)
            except FileNotFoundError:
                pass

    if state['counters'] != counters:
        prior = {key: value - delta.get(key, 0) for key, value in counters.items()}
        if state['counters'] is not None and prior != state['counters']:
            last_request = now
        state['counters'] = counters
        changed = True

    if changed or state['activity'] != last_request:
        state['activity'] = last_request
        _save(path, state)
    return float(last_request)
