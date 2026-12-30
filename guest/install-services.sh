#!/bin/bash
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
cd /

/usr/bin/python3 -IB - <<'AGENTS_SERVICES'
"""Install private, pinned developer services without enabling system daemons."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import stat
import subprocess
import tempfile
import uuid


# SHA256 and Filename from the signed Noble, noble-updates and noble-security
# amd64 main/universe indexes. Recheck the InRelease and Packages.xz signatures
# and hashes when refreshing the Ubuntu snapshot. Retain each package's notices.
SNAPSHOT = 'https://snapshot.ubuntu.com/ubuntu/20261204T000000Z/'
MIRROR = 'https://archive.ubuntu.com/ubuntu/'
PACKAGES = """
dec97687bc3bc4edbd1c26bc9182f7584e3ff1c36a9bb7ce80211951e5a5893d pool/main/a/abseil/libabsl20220623t64_20220623.1-3.1ubuntu3.2_amd64.deb
d1ada7141fc5eb4e3ffdcdd027da2afc1177b41c3acac40eb3a132959241cb1f pool/main/a/aom/libaom3_3.8.2-2ubuntu0.2_amd64.deb
fe49cbbc7be753528380c724a8eef5f1e31dffa9221f692c5069048d81c7449d pool/main/g/gcc-14/libatomic1_14.2.0-4ubuntu2~24.04.1_amd64.deb
1a4465788cd7b4dc9ebb48d1111794c00d3404c3a25c4b899c909258f95e1f8b pool/main/i/icu/libicu74_74.2-1ubuntu3.2_amd64.deb
074a760a86213a1286ad60f56394c90885cf45af070626a88c480d90b78c175a pool/main/j/jbigkit/libjbig0_2.1-6.1ubuntu2_amd64.deb
433212b33e26d424605c01cec1de33b63f2cc12870987b4cb7b3625baba66a19 pool/main/liba/libaio/libaio1t64_0.3.113-6build1.1_amd64.deb
8e7dfa9e63a9b5058071b84da48bb2e30dea07de169e80fbc759fe0e68639269 pool/main/libd/libdeflate/libdeflate0_1.19-1build1.1_amd64.deb
c458de82f1de8b144dec7092fc69a1f37375059319a04b4d1206077e438a9af1 pool/main/libe/libevent/libevent-core-2.1-7t64_2.1.12-stable-9ubuntu2.3_amd64.deb
e2ff981ebd3b177de67119b063621a9b44ec58be7e7da4257994c2b0a1f51056 pool/main/libe/libevent/libevent-pthreads-2.1-7t64_2.1.12-stable-9ubuntu2.3_amd64.deb
dbef5ad99eec399fd6afeb6d0cc92d81a8b3295a7ac80ac71311ea09c49704ae pool/main/libg/libgd2/libgd3_2.3.3-9ubuntu5_amd64.deb
47bd76dc297f71cf09a5505a9b56ed6a1c7420af3fb9e4202165a63945e952d3 pool/main/libh/libheif/libheif1_1.17.6-1ubuntu4.10_amd64.deb
f68b5b23bc8a1688fb787d2aed7e2cdf895a73022f6a5025e183162dac4500b2 pool/main/libj/libjpeg-turbo/libjpeg-turbo8_2.1.5-2ubuntu2_amd64.deb
4d6ed682972bddf62af158a06d68a0dda497e421423b7ca92fb450b3d9ceaac9 pool/main/libj/libjpeg8-empty/libjpeg8_8c-2ubuntu11_amd64.deb
605f42287d2bcb6c84f5a02377c7cd777090c5e857259a4030a571989f19dde2 pool/main/libo/libonig/libonig5_6.9.9-1build1_amd64.deb
4e1763494e5b9d34192313aa88e38201fc67b3f13ea96ca268d26401a3002791 pool/main/libw/libwebp/libsharpyuv0_1.3.2-0.4build3_amd64.deb
c86f6439f0bbc531f7199794654231f3b29327d6585958511b958795d51c2484 pool/main/libw/libwebp/libwebp7_1.3.2-0.4build3_amd64.deb
e14b1581dc675ded6519132f5fccb31b39d534117399d3153082e353b6fe2704 pool/main/libx/libxpm/libxpm4_3.5.17-1ubuntu0.24.04.2_amd64.deb
e716daf96ea2526cab92e5cc4708739d5f2f4b89fb76782dfda7f49283eeeb40 pool/main/libx/libxslt/libxslt1.1_1.1.39-0exp1ubuntu0.24.04.3_amd64.deb
cc91804dc82ac766833a97288384b7b65762aa26212bb915a556e13430c61745 pool/main/m/mecab/libmecab2_0.996-14ubuntu4_amd64.deb
2456df280907ef8ff7bcb331e12e730490dc53f525379c122c5899952620e4af pool/main/m/mysql-8.0/mysql-client-8.0_8.0.46-0ubuntu0.24.04.5_amd64.deb
2169302de2db7d832bad5428d34492af558b806b8d91ffbc4536da62ab714743 pool/main/m/mysql-8.0/mysql-client-core-8.0_8.0.46-0ubuntu0.24.04.5_amd64.deb
dcdaa64514e05f6c1f4e19767d094392c37495f2917d7c3384f21fd90ff7e8dd pool/main/m/mysql-8.0/mysql-server-core-8.0_8.0.46-0ubuntu0.24.04.5_amd64.deb
c125a2ad6bfd25b6fdf92e3534a3facbf35180e05a054dcb84f68b63fc38227e pool/main/n/nginx/nginx_1.24.0-2ubuntu7.21_amd64.deb
4176112bca331776560304ced6f6e6ca36fee2818a834d6ccdf79c6c58ed5e28 pool/main/n/nginx/nginx-common_1.24.0-2ubuntu7.21_all.deb
f333b8edf6f0b705c19f2a67008194df66f7aab0fa2350dc98510569a033ff29 pool/main/n/numactl/libnuma1_2.0.18-1ubuntu0.24.04.1_amd64.deb
096297065021d7bebd5c09d1ae1a16267e7b8ac066b35c41037b92f70a329117 pool/main/p/php8.3/php8.3-cli_8.3.6-0ubuntu0.24.04.14_amd64.deb
a4d49fe8ac833983a199ab93a97b87c392a8372af381465b0dd6b2e9ac0cb0e8 pool/main/p/php8.3/php8.3-common_8.3.6-0ubuntu0.24.04.14_amd64.deb
822e44cc65b24c17c2fe0b44c838fb5fb6180536e36c2e7acf52464db4caccff pool/main/p/php8.3/php8.3-curl_8.3.6-0ubuntu0.24.04.14_amd64.deb
57f6c928eeb70ae9c7ce6a20cbc4312a9ae25eccfd1eedcd37af4a6caad00ef0 pool/main/p/php8.3/php8.3-gd_8.3.6-0ubuntu0.24.04.14_amd64.deb
158264a379635cee7e0709e6c69ddebe8165746341ac21a37e72f166417d17ec pool/main/p/php8.3/php8.3-mbstring_8.3.6-0ubuntu0.24.04.14_amd64.deb
3094a0bd2693abfac429f23d7b72615971ef7691f67f637966a2afaaa53fcfb7 pool/main/p/php8.3/php8.3-mysql_8.3.6-0ubuntu0.24.04.14_amd64.deb
7916377429a3eaca04c5ff9fc81c7beef5c3dd4dac95a82c5c5d9f866f0f9e06 pool/main/p/php8.3/php8.3-opcache_8.3.6-0ubuntu0.24.04.14_amd64.deb
ef3668886482ee6c7cc1fbf49773f0e92888082d57e998ae54f790c41efe0f8f pool/main/p/php8.3/php8.3-readline_8.3.6-0ubuntu0.24.04.14_amd64.deb
85dcce0d8f49593c024cf065af89d153067ad5f8325ff8f5cf83a4638757a807 pool/main/p/php8.3/php8.3-sqlite3_8.3.6-0ubuntu0.24.04.14_amd64.deb
fd335d37aef595919a6d7a781c743a581da66fe7ddb705a3170b32146e558b96 pool/main/p/php8.3/php8.3-xml_8.3.6-0ubuntu0.24.04.14_amd64.deb
231a7b9b99e58c1601cd82286f0ed7eb18eaeca24f71350cf4fb13c9d8031ecf pool/main/p/protobuf/libprotobuf-lite32t64_3.21.12-8.2ubuntu0.4_amd64.deb
dfe7b0f947c08295b57fb8115dac4a322ae738b9680fa522eacb216399ef0ade pool/main/t/tiff/libtiff6_4.5.1+git230720-4ubuntu2.7_amd64.deb
7246303bd3ed4b99a2fb98e6199950ceb2520e7572265aefa0a6e44352adb3f0 pool/universe/d/dav1d/libdav1d7_1.4.1-1build1_amd64.deb
0cccf7701765b5a633b964ed551c2bd1c074cad17daea8fa20a4e9cad0adb5a8 pool/universe/j/jemalloc/libjemalloc2_5.3.0-2build1_amd64.deb
b295a9954a4b756af05ff381d9808f3c0c582a111b7e4c7678cfe13de9ae8818 pool/universe/liba/libavif/libavif16_1.0.4-1ubuntu3_amd64.deb
428f353f449e6b15cdcf5823215416e36adcfba75fe9f0fedc1cd132d68e6b3f pool/universe/libg/libgav1/libgav1-1_0.18.0-1build3_amd64.deb
253182d4718271565d6c24125f27dd93da56fce34b34d8226615cb3553bbe73f pool/universe/libl/liblzf/liblzf1_3.6-4_amd64.deb
88bd472e50a7e45469e31f8e0ba232b4d8ed30322f5badb285c58cc1ba0d2176 pool/universe/liby/libyuv/libyuv0_0.0~git202401110.af6ac82-1_amd64.deb
d7484efd8d9968ecab9e488fde59980fc633e0eb2bbf7f1ea8e33bf71c9ff1fb pool/universe/libz/libzip/libzip4t64_1.7.3-1.1ubuntu2_amd64.deb
de0b950a0d2cf15fcf61f82a7a586909688cf3e9686c56a634351b1219820200 pool/universe/p/php-igbinary/php8.3-igbinary_3.2.13-1ubuntu3_amd64.deb
36235c8f940ec58cfd6955f86ce14d9e5eaa779c315f1567b9ffdb00bca1424e pool/universe/p/php-redis/php8.3-redis_5.3.7+4.3.0-3ubuntu1_amd64.deb
424182fb107309dd2362c0ebc1aa89d6dba10e0b65ba1955b496854d34892b6d pool/universe/p/php8.3/php8.3-bcmath_8.3.6-0ubuntu0.24.04.14_amd64.deb
1986085471cea61b8339bf77071154aa64685ec382521cea4d518b244ae90bc3 pool/universe/p/php8.3/php8.3-fpm_8.3.6-0ubuntu0.24.04.14_amd64.deb
8821a5adafdfbb649b9edebc64bd349d4651ee6b6e4f48e82211b42b3a667a6f pool/universe/p/php8.3/php8.3-intl_8.3.6-0ubuntu0.24.04.14_amd64.deb
12af215653a6a84868619f2b819e1904a834d08917dbec009ad74a039dbc6846 pool/universe/p/php8.3/php8.3-soap_8.3.6-0ubuntu0.24.04.14_amd64.deb
0305ef0e15dc434e3f19245e2de387cd769389c16711f8367462290601d992aa pool/universe/p/php8.3/php8.3-zip_8.3.6-0ubuntu0.24.04.14_amd64.deb
5f41607fb77674078c013b2a6196a748c3a5f6ec4bd3201cd08478dce3e26d05 pool/universe/r/redis/redis-server_7.0.15-1ubuntu0.24.04.5_amd64.deb
6e5c009ce7761d0a956dafcfcf054ddeecc7a51efcc38215f26bb5794a4e93e1 pool/universe/r/redis/redis-tools_7.0.15-1ubuntu0.24.04.5_amd64.deb
be10d7e2dc028d9d7791997a8710b7a9a3147151613750f0f08963fbe9ac993c pool/universe/r/rust-rav1e/librav1e0_0.7.1-2_amd64.deb
bac5f768bff928e85cecb39da8e37276a579639ef884692b089ed2de6c1cd2ad pool/universe/s/svt-av1/libsvtav1enc1d1_1.7.0+dfsg-2build1_amd64.deb
"""

# Published alongside the upstream all-languages archive as .tar.xz.sha256.
PMA_URL = 'https://files.phpmyadmin.net/phpMyAdmin/5.2.3/phpMyAdmin-5.2.3-all-languages.tar.xz'
PMA_DIGEST = '57881348297c4412f86c410547cf76b4d8a236574dd2c6b7d6a2beebe7fc44e3'

# Increment when changing the private layout, launchers or PHP configuration.
LAYOUT = '3'
RELEASE = hashlib.sha256((LAYOUT + PACKAGES + PMA_DIGEST).encode()).hexdigest()[:16]

# Only dependencies outside the managed Ubuntu base are shipped privately.
# The PHP MySQL and Redis extensions are client libraries, not servers.
TOOLS = ('mysql', 'php', 'nginx', 'redis', 'phpmyadmin')
DEPENDENCIES = {
    'mysql': set((
        'mysql-client-8.0 mysql-client-core-8.0 mysql-server-core-8.0 libaio1t64 '
        'libevent-core-2.1-7t64 libevent-pthreads-2.1-7t64 libicu74 libmecab2 libnuma1 libprotobuf-lite32t64'
    ).split()),
    'php': set((
        'php8.3-cli php8.3-fpm php8.3-common php8.3-opcache php8.3-readline php8.3-bcmath php8.3-curl '
        'php8.3-gd php8.3-igbinary php8.3-intl php8.3-mbstring php8.3-mysql php8.3-redis php8.3-soap '
        'php8.3-sqlite3 php8.3-xml php8.3-zip libicu74 libonig5 libxslt1.1 libzip4t64 libgd3 libheif1 '
        'libjbig0 libjpeg-turbo8 libjpeg8 libtiff6 libdeflate0 libwebp7 libsharpyuv0 libxpm4 libavif16 '
        'libaom3 libdav1d7 libgav1-1 libabsl20220623t64 librav1e0 libsvtav1enc1d1 libyuv0'
    ).split()),
    'nginx': {'nginx', 'nginx-common'},
    'redis': {'redis-server', 'redis-tools', 'libatomic1', 'libjemalloc2', 'liblzf1'},
    'phpmyadmin': set(),  # The upstream archive is verified separately.
}


def parse_tools(requested, installed=()):
    """Keep earlier choices. Never infer a full installation from an empty request."""
    tools = set(installed)
    if requested:
        tools.update(requested.split(','))
    if not tools or tools.difference(TOOLS):
        raise ValueError('Choose one or more supported server tools.')
    if 'phpmyadmin' in tools:
        tools.update(('mysql', 'php', 'nginx'))
    return tuple(tool for tool in TOOLS if tool in tools)


def installed_tools(current):
    """Recover the selection from the generation name even if .tools needs repair."""
    if not current.is_symlink() and not current.exists():
        return ()
    if not current.is_symlink():
        raise ValueError('Unexpected server installation path.')
    match = re.fullmatch(r'runtime-[0-9a-f]{16}-(?:([a-z,]+)-)?[0-9a-f]{8}', os.readlink(current))
    if not match:
        raise ValueError('Unrecognized server installation.')
    # Earlier releases installed all five tools in a single unmarked generation.
    if match[1] == 'none':
        return ()
    return parse_tools(match[1]) if match[1] else TOOLS


def digest(path):
    checksum = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            checksum.update(chunk)
    return checksum.hexdigest()


def sources(tools):
    needed = set().union(*(DEPENDENCIES[tool] for tool in tools))
    for line in PACKAGES.strip().splitlines():
        checksum, name = line.split()
        package = Path(name).name.split('_')[0]
        if package in needed:
            needed.remove(package)
            yield checksum, (SNAPSHOT + name, MIRROR + name)
    if needed:
        raise ValueError('Missing server package pins.')
    if 'phpmyadmin' in tools:
        yield PMA_DIGEST, (PMA_URL,)


def download(url, output):
    subprocess.run([
        'curl', '--disable', '--fail', '--location', '--silent', '--show-error',
        '--proto', '=https', '--proto-redir', '=https', '--connect-timeout', '8',
        '--max-time', '60', '--retry', '2', '--max-filesize', '67108864',
        '--output', str(output), '--', url,
    ], check=True, timeout=195)


def fetch(cache, checksum, urls):
    """Reuse only verified bytes, including when falling back to the mirror."""
    artifact = cache / checksum
    if not artifact.is_symlink() and artifact.is_file() and digest(artifact) == checksum:
        return artifact

    with tempfile.TemporaryDirectory(dir=cache) as folder:
        pending = Path(folder) / 'pending'
        for url in urls:
            try:
                download(url, pending)
            except subprocess.SubprocessError:
                if url == urls[-1]:
                    raise
                pending.unlink(missing_ok=True)
                continue

            if digest(pending) != checksum:
                raise ValueError(f'Checksum mismatch for {url.rsplit("/", 1)[-1]}.')
            pending.replace(artifact)
            return artifact


def unpack(cache, directory, tools):
    # Extract the data archives only. No package scripts, apt changes or services.
    with ThreadPoolExecutor(max_workers=6) as pool:
        downloads = [pool.submit(fetch, cache, checksum, urls) for checksum, urls in sources(tools)]
        archive = downloads.pop() if 'phpmyadmin' in tools else None
        for package in downloads:
            subprocess.run(['dpkg-deb', '--extract', package.result(), directory], check=True)

        if not archive:
            return
        pma = directory / 'usr/share/phpmyadmin'
        pma.mkdir(parents=True)
        subprocess.run([
            'tar', '--extract', '--xz', '--file', archive.result(), '--directory', pma,
            '--strip-components=1', '--no-same-owner', '--no-same-permissions',
        ], check=True)
        if not (pma / 'index.php').is_file() or not (pma / 'vendor/autoload.php').is_file():
            raise ValueError('The phpMyAdmin archive is incomplete.')


def prepare_php(directory):
    extensions = (
        'pdo mysqlnd bcmath calendar ctype curl dom exif fileinfo gd gettext iconv igbinary intl '
        'mbstring mysqli pdo_mysql pdo_sqlite phar posix readline redis simplexml soap sockets '
        'sqlite3 tokenizer xml xmlreader xmlwriter xsl zip'
    )
    module_dir = directory / 'usr/lib/php/20230831'
    for name in ['opcache', *extensions.split()]:
        if not (module_dir / (name + '.so')).is_file():
            raise ValueError(f'No managed PHP module for {name}.')

    (directory / 'php.ini').write_text(
        'date.timezone=UTC\n'
        'extension_dir="${AGENTS_SERVICE_HOME}/usr/lib/php/20230831"\n'
        'zend_extension=opcache.so\n'
        'opcache.enable=1\n'
        'opcache.validate_timestamps=1\n'
        'opcache.revalidate_freq=0\n'
        'expose_php=0\n'
        'memory_limit=256M\n'
        'post_max_size=64M\n'
        'upload_max_filesize=64M\n'
        + ''.join('extension=' + name + '.so\n' for name in extensions.split())
    )


def programs(tools):
    """Yield the launchers and startup probes for each selected tool."""
    if 'php' in tools:
        yield 'php', 'usr/bin/php8.3', ' -c "$root/php.ini"', '-m'
        yield 'php-fpm', 'usr/sbin/php-fpm8.3', ' -c "$root/php.ini"', '-v'
    if 'mysql' in tools:
        yield 'mysql', 'usr/bin/mysql', '', '--version'
        yield 'mysqldump', 'usr/bin/mysqldump', '', '--version'
        yield 'mysqld', 'usr/sbin/mysqld', ' --no-defaults --basedir="$root/usr"', '--version'
    if 'nginx' in tools:
        yield 'nginx', 'usr/sbin/nginx', ' -e stderr', '-v'
    if 'redis' in tools:
        yield 'redis-server', 'usr/bin/redis-server', '', '--version'
        yield 'redis-cli', 'usr/bin/redis-cli', '', '--version'


def prepare(directory, tools):
    """Provide private CLI paths without changing the distro's search path."""
    bin_dir = directory / 'bin'
    bin_dir.mkdir()
    if 'php' in tools:
        prepare_php(directory)
    launcher = (
        '#!/bin/sh\n'
        'set -eu\n'
        'root=$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "$0")/.." && pwd)\n'
        'export LD_LIBRARY_PATH="$root/usr/lib/x86_64-linux-gnu"\n'
    )
    for name, entry, args, _ in programs(tools):
        if not os.access(directory / entry, os.X_OK):
            raise ValueError(f'No managed executable for {name}.')
        path = bin_dir / name
        setup = 'export AGENTS_SERVICE_HOME="$root" PHP_INI_SCAN_DIR=""\n' if name in ('php', 'php-fpm') else ''
        path.write_text(launcher + setup + f'exec "$root/{entry}"{args} "$@"\n')
        path.chmod(0o755)
    if 'phpmyadmin' not in tools:
        return
    pma = directory / 'usr/share/phpmyadmin'
    (pma / 'config.inc.php').write_text(
        "<?php\n"
        "$base = getenv('AGENTS_PMA_CONFIG') ?: getenv('ASS_PMA_CONFIG');\n"
        "if (!is_string($base) || !str_starts_with($base, '/')) { throw new RuntimeException('Session unavailable.'); }\n"
        "require $base . '/config.inc.php';\n"
    )


def verify(directory, tools):
    """Check dynamic dependencies without launching any listeners."""
    env = {'PATH': '/usr/bin:/bin', 'HOME': '/nonexistent', 'LANG': 'C.UTF-8'}
    for name, _, _, argument in programs(tools):
        binary = directory / 'bin' / name
        command = [binary, argument]
        if os.geteuid() == 0:
            command = ['/usr/sbin/runuser', '-u', 'agent', '--', *command]
        result = subprocess.run(
            command, check=False, env=env, text=True, timeout=15,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        if result.returncode:
            raise RuntimeError(f'{name} failed its startup check. {result.stdout.strip()}')
        if name == 'php':
            modules = {'mysqli', 'pdo_mysql', 'dom', 'xml', 'redis', 'mbstring', 'zip', 'Zend OPcache'}
            if 'Warning:' in result.stdout or not modules.issubset(result.stdout.splitlines()):
                raise RuntimeError(f'PHP module check failed. {result.stdout.strip()}')


def tree_digest(directory):
    """Verify installed files at repair time. Running services never rescan them."""
    checksum = hashlib.sha256()
    receipt = directory / '.receipt'
    for path in sorted(directory.rglob('*')):
        if path == receipt:
            continue
        info = path.lstat()
        if path.is_symlink():
            value = os.readlink(path)
        else:
            if info.st_uid != os.geteuid() or info.st_mode & 0o6022:
                raise ValueError('Unsafe ownership or permissions in the service runtime.')
            value = digest(path) if stat.S_ISREG(info.st_mode) else ''

        entry = (str(path.relative_to(directory)), info.st_mode, value)
        checksum.update(repr(entry).encode())
    return checksum.hexdigest()


def ready(link, tools):
    if not link.is_symlink():
        return False

    name = os.readlink(link)
    if '/' in name or not name.startswith('runtime-' + RELEASE + '-' + (','.join(tools) or 'none') + '-'):
        return False

    target = link.parent / name
    receipt = target / '.receipt'
    if target.is_symlink() or receipt.is_symlink() or not receipt.is_file():
        return False
    return receipt.read_text() == tree_digest(target)


def private_directory(path):
    path.mkdir(mode=0o755, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
        raise ValueError('Developer services need a trusted installation directory.')


def launcher_stage(directory):
    """Only the final directory entry may be in an agent-owned command directory."""
    directory.mkdir(mode=0o755, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_mode & 0o022:
        raise ValueError('Unsafe launcher directory.')
    if info.st_uid == os.geteuid():
        return directory

    # Some WSL images give the default account ownership of /usr/local/bin.
    # Preserve it. Stage in the trusted parent so the account cannot move or
    # substitute the staging directory while the installer is writing files.
    import pwd
    if info.st_uid != pwd.getpwnam('agent').pw_uid:
        raise ValueError('Unexpected launcher directory owner.')
    private_directory(directory.parent)
    return directory.parent


def install_php(php, command, *, remove=False):
    """Keep the caller's working directory and follow the current runtime on each invocation."""
    # The private launcher locates its own php.ini relative to $0. A symlink in
    # /usr/local/bin would give it the wrong directory.
    parent = launcher_stage(command.parent)
    script = f'#!/bin/sh\n# AgentSubSystem PHP CLI\nexec {shlex.quote(str(php))} "$@"\n'.encode()
    existing = command.is_symlink() or command.exists()
    if remove and not existing:
        return
    if existing:
        if not stat.S_ISREG(command.lstat().st_mode):
            if remove:
                return
            raise FileExistsError('Refusing to replace an unrelated agents-php command.')
        fd = os.open(command, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'rb') as current:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or info.st_mode & 0o6022 or info.st_size != len(script) or current.read(len(script)) != script):
                if remove:
                    return
                raise FileExistsError('Refusing to replace an unrelated agents-php command.')
            if remove:
                if os.path.samestat(info, command.lstat()):
                    command.unlink()
                return
            if info.st_mode & 0o777 == 0o755:
                return

    with tempfile.TemporaryDirectory(dir=parent) as stage:
        pending = Path(stage) / 'agents-php'
        pending.write_bytes(script)
        pending.chmod(0o755)
        if existing:
            pending.replace(command)
        else:
            # Atomically publish without replacing a concurrently added command.
            os.link(pending, command)


def change_selection(current, requested, remove):
    installed = installed_tools(current)
    if not remove:
        if not requested and not installed and current.is_symlink():
            return ()
        return parse_tools(requested, installed)

    # A removal always describes a complete selection. Never remove an
    # unchecked dependency or reverse a concurrent addition by implication.
    removed = set(remove.split(','))
    selected = set(requested.split(',')) if requested else set()
    if (removed - set(installed) or selected - set(TOOLS) or selected & removed
            or set(installed) - removed - selected):
        raise ValueError('The installed tools changed. Refresh the selection.')
    if 'phpmyadmin' in selected and not {'php', 'mysql', 'nginx'}.issubset(selected):
        raise ValueError('Remove phpMyAdmin before removing its dependencies.')
    return tuple(tool for tool in TOOLS if tool in selected)


def stop_dependents(stage, removed, confirmed):
    """Only the workspace user reads environment records or stops servers."""
    if not stage or not re.fullmatch(r'-|[0-9a-f]{16}(?:,[0-9a-f]{16})*', confirmed):
        raise ValueError('Missing confirmation for the affected environments.')
    private_directory(stage)
    controller = stage / 'ass_services.py'
    subprocess.run([
        '/usr/sbin/runuser', '-u', 'agent', '--', '/usr/bin/python3', '-IB',
        controller, '_remove_tools', removed, confirmed,
    ], check=True, stdin=subprocess.DEVNULL, timeout=600,
        env={'PATH': '/usr/bin:/bin', 'HOME': '/home/agent', 'LANG': 'C.UTF-8'})


def retire_unused(base, active):
    """Only retire intact managed generations without running executables."""
    if not shutil.rmtree.avoids_symlink_attacks:
        return
    try:
        # MySQL and standalone PHP may still load libraries relative to the
        # directory they started from. Keep that generation until a later change.
        busy = set()
        for exe in Path('/proc').glob('[0-9]*/exe'):
            try:
                target = Path(os.readlink(exe))
            except (FileNotFoundError, ProcessLookupError):
                continue
            if target.is_relative_to(base):
                busy.add(target.relative_to(base).parts[0])
    except OSError:
        return

    for directory in base.glob('runtime-*'):
        if (directory.name == active or directory.name in busy or directory.is_symlink()
                or not re.fullmatch(r'runtime-[0-9a-f]{16}-(?:[a-z,]+-)?[0-9a-f]{8}', directory.name)):
            continue
        receipt = directory / '.receipt'
        try:
            if not receipt.is_symlink() and receipt.is_file() and receipt.read_text() == tree_digest(directory):
                shutil.rmtree(directory)
        except (OSError, ValueError):
            # Never turn a successful switch into a failed update over cleanup.
            continue


def install(base, cache, requested, php_command=None, *, remove='', confirmed='-', stage=None):
    import fcntl

    private_directory(base)
    private_directory(cache)
    current = base / 'current'
    with (base / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        tools = change_selection(current, requested, remove)
        if not remove and ready(current, tools):
            verify(current, tools)
            if php_command and 'php' in tools:
                install_php(current / 'bin/php', php_command)
            print('Developer services already verified.')
            return tools

        with tempfile.TemporaryDirectory(dir=base) as area:
            work = Path(area)
            directory = work / 'runtime'
            directory.mkdir()
            unpack(cache, directory, tools)
            prepare(directory, tools)
            (directory / '.tools').write_text(','.join(tools) + '\n')
            work.chmod(0o755)
            verify(directory, tools)
            (directory / '.receipt').write_text(tree_digest(directory))

            name = 'runtime-' + RELEASE + '-' + (','.join(tools) or 'none') + '-' + uuid.uuid4().hex[:8]
            pending = work / 'pending'
            pending.symlink_to(name)
            # Finish downloads and verification before disturbing any sites.
            # Start and inspection take the matching shared lock in the guest.
            fd = os.open(base, os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX)
                if remove:
                    stop_dependents(stage, remove, confirmed)
                if php_command and 'php' in tools:
                    install_php(current / 'bin/php', php_command)
                directory.rename(base / name)
                pending.replace(current)
                if php_command and 'php' in remove.split(','):
                    install_php(current / 'bin/php', php_command, remove=True)
                    # Only clean up a previous managed command with the exact launcher contents.
                    install_php(current / 'bin/php', php_command.with_name('ass-php'), remove=True)
            finally:
                os.close(fd)
            retire_unused(base, name)
            print('Developer services installed and verified.')
            return tools


def main():
    release = platform.freedesktop_os_release()
    if os.geteuid() != 0:
        raise PermissionError('Run developer service setup as root in the managed distro.')
    if (release.get('ID'), release.get('VERSION_ID'), platform.machine()) != ('ubuntu', '24.04', 'x86_64'):
        raise RuntimeError('Developer services require Ubuntu 24.04 on x86-64.')
    base = Path('/opt/agentswsl-services')
    install(base, Path('/var/cache/agentswsl-services'), os.environ.get('AGENTS_SERVER_TOOLS', ''),
            Path('/usr/local/bin/agents-php'), remove=os.environ.get('AGENTS_SERVER_REMOVE', ''),
            confirmed=os.environ.get('AGENTS_SERVER_AFFECTED', '-'),
            stage=Path(os.environ['AGENTS_SERVER_STAGE']) if os.environ.get('AGENTS_SERVER_STAGE') else None)


if __name__ == '__main__':
    main()
AGENTS_SERVICES
