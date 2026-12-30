"""Opt in with python3 -IB tests/Test-WordPressPreview.py /path/to/unpacked/wordpress.

Run as agent with managed nginx, PHP and MySQL installed. Use a clean WordPress
release with built assets. No existing environment or WordPress install is used.
"""

import argparse
from html.parser import HTMLParser
from http.client import HTTPConnection
import json
from pathlib import Path
import secrets
import shutil
import sys
import tempfile
from urllib.parse import parse_qs, urlencode, urljoin, urlsplit
from urllib.request import build_opener, HTTPCookieProcessor, HTTPHandler, ProxyHandler, Request

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'guest'))
import ass_runtime as runtime


CONFIG = """<?php
$db = json_decode( file_get_contents( getenv( 'AGENTS_CONNECTION' ) ) );
define( 'DB_NAME', $db->database );
define( 'DB_USER', $db->user );
define( 'DB_PASSWORD', $db->password );
define( 'DB_HOST', 'localhost:' . $db->socket );
define( 'DISABLE_WP_CRON', true );
define( 'WP_HTTP_BLOCK_EXTERNAL', true );
function wp_mail() { return true; }
$table_prefix = 'wp_';
"""


class Preview(HTTPHandler):
    """Keep the browser URL, Host and cookies intact across the simulated tunnel."""

    def __init__(self, origin, backend_port):
        super().__init__()
        self.host = urlsplit(origin).netloc
        self.port = backend_port

    def default_open(self, request):
        if request.type != 'http' or request.host != self.host:
            raise AssertionError(f'Preview left {self.host} for {request.host}.')

    def http_open(self, request):
        return self.do_open(lambda host, **kw: HTTPConnection('127.0.0.1', self.port, **kw), request)


def request_status(port, host, path='/', **headers):
    client = HTTPConnection('127.0.0.1', port, timeout=5)

    try:
        client.request('GET', path, headers={'Host': host, **headers})
        response = client.getresponse()
        return response.status, response.read()
    finally:
        client.close()


def check_hosts(site, port, forwarded):
    # Check the effective PHP variables before WordPress is copied into the site.
    probe = site / 'origin.php'
    probe.write_text("""<?php
echo json_encode( [
    $_SERVER['HTTP_HOST'], $_SERVER['SERVER_NAME'], $_SERVER['SERVER_PORT'],
    $_SERVER['AGENTS_PREVIEW_ORIGIN'], isset( $_SERVER['HTTP_X_FORWARDED_HOST'] ),
    isset( $_SERVER['HTTP_FORWARDED'] ), isset( $GLOBALS['wp_filter'] ),
] );
""")
    headers = {'Forwarded': 'host=other.invalid', 'X-Forwarded-Host': 'other.invalid',
               'X-Forwarded-Port': '443', 'X-Forwarded-Proto': 'https'}

    for name, number in [('127.0.0.1', port), ('localhost', port), ('localhost', forwarded)]:
        host = f'{name}:{number}'
        status, body = request_status(port, host, '/origin.php', **headers)
        expected = [host, name, str(number), 'http://' + host, False, False, False]

        if status != 200 or json.loads(body) != expected:
            raise AssertionError(f'Unexpected FastCGI authority for {host}.')

    for host in (f'127.0.0.1:{forwarded}', f'localhost.example:{port}', 'localhost', 'localhost:0',
                 'localhost:80', 'localhost:65536', 'localhost:3123.extra', 'example.invalid:8000'):
        status, _ = request_status(port, host, '/origin.php', **{'X-Forwarded-Host': f'localhost:{port}'})

        if status not in (400, 403):
            raise AssertionError(f'Unexpected HTTP {status} for unapproved Host {host}.')

    probe.unlink()
    print('PASS  Preview Host checks and FastCGI variables.')


def check_inspector(session):
    if 'phpmyadmin' not in runtime.installed_tools():
        return
    inspector = urlsplit(runtime.inspect_db(session, 1)['url'])

    for host, headers in [(f'localhost:{inspector.port}', {}),
                          (inspector.netloc, {'Origin': 'http://localhost:5000'}),
                          (inspector.netloc, {'Sec-Fetch-Site': 'cross-site'})]:
        if request_status(inspector.port, host, **headers)[0] != 403:
            raise AssertionError('The database inspector must reject forwarded or foreign requests.')

    runtime.close_inspectors(session)
    print('PASS  Database inspector still requires its assigned numeric address and local origin.')


class Page(HTMLParser):
    def __init__(self, body):
        super().__init__()
        self.login = None
        self.assets = []
        self.feed(body.decode())

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)

        if tag == 'form' and attrs.get('id') == 'loginform':
            self.login = attrs['action']

        if tag == 'link' and attrs.get('rel') == 'stylesheet':
            self.assets.append(attrs['href'])

        if tag == 'script' and attrs.get('src'):
            self.assets.append(attrs['src'])


def check_site(origin, backend_port, password, install=False):
    browser = build_opener(ProxyHandler({}), Preview(origin, backend_port), HTTPCookieProcessor())

    def visit(path, form=None):
        request = Request(urljoin(origin, path))

        if form:
            request.data = urlencode(form).encode()
            request.add_header('Origin', origin.rstrip('/'))

        with browser.open(request, timeout=30) as response:
            return response.url, response.headers.get_content_type(), response.read()

    if install:
        _, _, body = visit('wp-admin/install.php?step=2', {
            'weblog_title': 'Preview', 'user_name': 'fixture', 'admin_email': 'fixture@example.invalid',
            'admin_password': password, 'admin_password2': password, 'blog_public': '0',
        })

        if b'install-success' not in body:
            raise AssertionError('The temporary WordPress installation failed.')

    home, mime, body = visit('/')

    if home != origin or mime != 'text/html' or b'</html>' not in body:
        raise AssertionError(f'Could not load the WordPress home page on {origin}.')

    # Exercise both nginx's trailing slash redirect and WordPress's login redirect.
    login, _, body = visit('wp-admin')
    destination = parse_qs(urlsplit(login).query).get('redirect_to')
    action = Page(body).login

    if destination != [origin + 'wp-admin/'] or action != origin + 'wp-login.php':
        raise AssertionError(f'Incorrect login destination or form action for {origin}.')

    dashboard, _, body = visit(action, {
        'log': 'fixture', 'pwd': password, 'testcookie': '1', 'redirect_to': destination[0],
    })

    if dashboard != origin + 'wp-admin/' or b'id="adminmenu"' not in body:
        raise AssertionError(f'Login did not reach the dashboard on {origin}.')
    assets = {}
    bundled = {'load-styles.php': '.css', 'load-scripts.php': '.js'}

    for url in Page(body).assets:
        absolute = urljoin(dashboard, url)

        if not absolute.startswith(origin):
            raise AssertionError(f'Admin asset left {origin} for {urlsplit(absolute).netloc}.')
        path = urlsplit(absolute).path

        if path.startswith('/wp-admin/'):
            file = Path(path)
            assets.setdefault(bundled.get(file.name, file.suffix), absolute)

    for extension, types in [('.css', ('text/css',)), ('.js', ('text/javascript', 'application/javascript'))]:
        if extension not in assets:
            raise AssertionError(f'Missing admin {extension} on {origin}.')
        _, mime, body = visit(assets[extension])

        if mime not in types or not body:
            raise AssertionError(f'Invalid admin {extension} response on {origin}.')
    print(f'PASS  {origin} home page, redirects, login cookies, dashboard, CSS and JavaScript.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wordpress', type=Path)
    parser.add_argument('--fixed-url', action='store_true', help='Pin WP_HOME and WP_SITEURL to the numeric URL.')
    args = parser.parse_args()

    if not (args.wordpress / 'wp-settings.php').is_file() or (args.wordpress / 'wp-config.php').exists():
        parser.error('Supply a clean, unpacked WordPress release without wp-config.php.')

    if (runtime.ROOT.parent / '.disabled').exists():
        parser.error('The operator has disabled development servers.')

    with tempfile.TemporaryDirectory(dir='/tmp', prefix='wp-preview-') as tmp:
        session = Path(tmp) / secrets.token_hex(8)

        try:
            worker = runtime.start(session, preview=True)['workers'][0]
            site = Path(worker['site'])
            origin = worker['preview']
            port = urlsplit(origin).port
            forwarded = runtime._port()
            check_hosts(site, port, forwarded)
            check_inspector(session)
            ignore = shutil.ignore_patterns('.*', 'wp-config.php')
            shutil.copytree(args.wordpress, site, dirs_exist_ok=True, ignore=ignore)
            config = CONFIG

            if args.fixed_url:
                config += f"define( 'WP_HOME', '{origin.rstrip('/')}' );\ndefine( 'WP_SITEURL', WP_HOME );\n"
                config += "define( 'CONCATENATE_SCRIPTS', false );\n"

            (site / 'wp-config.php').write_text(config + "require_once __DIR__ . '/wp-settings.php';\n")
            password = secrets.token_hex(20)
            check_site(origin, port, password, install=True)
            check_site(f'http://localhost:{forwarded}/', port, password)

            # A visit via the tunnel must not change the direct site's canonical URL.
            sql = (f"SELECT option_value FROM {worker['database']}.wp_options "
                   "WHERE option_name IN ('home', 'siteurl');")

            if runtime._sql(session, sql) != [origin.rstrip('/')] * 2:
                raise AssertionError('The preview changed the stored WordPress URLs.')

            check_site(origin, port, password)
        finally:
            runtime.stop(session)


if __name__ == '__main__':
    main()
