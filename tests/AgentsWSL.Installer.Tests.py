"""Exercise the shipped setup library with no system package changes or network."""

import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
INSTALLER = (ROOT / 'guest/install-software.sh').read_text(encoding='utf-8')
FIXTURES = r"""
dpkg() {
	case "$1" in
		--print-architecture) echo amd64 ;;
		--compare-versions) /usr/bin/dpkg "$@" ;;
		--audit)
			if [ ! -f repaired ]; then
				case "$scenario" in
					audit) echo 'Unconfigured package' ;;
					audit-error) return 1 ;;
				esac
			fi ;;
		*) return 1 ;;
	esac
}

dpkg-query() {

	local name=${!#}
	echo "query $name" >> events

	if [[ "$name" == patched ]]; then
		echo "$patch_status $patch_version"
		return
	fi

	if [ ! -f repaired ] || [ "$scenario" = failed-repair ]; then
		case "$scenario:$name" in
			missing:gcc) return 1 ;;
			wrong:example|failed-repair:example|timeout:example) echo 'install ok installed 1.0'; return ;;
			partial:example) echo 'install ok unpacked 2:1.0-1'; return ;;
			removed:example) echo 'deinstall ok config-files 2:1.0-1'; return ;;
			broken:example) echo 'install reinstreq installed 2:1.0-1'; return ;;
		esac
	fi
	echo 'hold ok installed 2:1.0-1'
}

apt-get() {

	local target=base
	[[ "${!#}" != *.deb ]] || target=deb
	echo "apt $target $*" >> events

	if [[ " $* " == *' --simulate '* ]]; then
		case "$scenario:$target" in
			solver:base|transitive:deb|both:*) return 100 ;;
		esac
	elif [[ " $* " == *' update '* ]]; then
		cat "$temp/ubuntu.sources" > sources
		[ "$scenario" != timeout ] || return 100
	elif [[ " $* " == *' install '* ]]; then
		[ "$scenario" != local-failure ] || return 100
		touch repaired
	else
		return 1
	fi
}

curl() {

	echo download >> events
	printf '%s' "$download" > "$temp/download"
}
"""


@unittest.skipUnless(sys.platform == 'linux', 'Requires Linux and Bash')
class InstallerTests(unittest.TestCase):
    def test_runtime_repair_uses_verified_cache_and_keeps_newer_tool(self):
        digest = hashlib.sha512(b'fixture').hexdigest()

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            cache = root / 'cache'
            cache.mkdir()
            (cache / f'{digest}.archive').write_bytes(b'fixture')
            newer = root / ('tools/updates/bun-1.6.0-' + 'a' * 64) / 'app/bin/bun'
            newer.parent.mkdir(parents=True)
            newer.touch(mode=0o755)
            script = INSTALLER.replace('/opt/agentswsl-tools', '$PWD/tools')
            script = script.replace('/var/cache/agentswsl-artifacts', '$PWD/cache')
            script = script.replace('/usr/bin/python3', 'fixture_activation')
            script += r'''
fixture_activation() {
    [[ "$1" == -IB ]]
    shift
    [[ "$1" == "$temp/activate-agent-update.py" && "$2" == --bootstrap ]]
    [[ "$5" == https://example.invalid/* && "$6" == "$digest" && "$7" == "$cache/$digest.archive" ]]
    printf '%s %s\n' "$3" "$4"
}
curl() { exit 90; }
apt-get() { exit 91; }
readlink() {
    if [[ "$1" == /usr/local/bin/bun ]]; then echo "$newer"; fi
}
initialize_artifact_cache
install_artifact node https://example.invalid/node "$digest" 22.24.0
install_artifact bun https://example.invalid/bun "$digest" 1.5.0
install_artifact lighthouse https://example.invalid/lighthouse "$digest" 13.9.1
'''
            result = subprocess.run(
                ['/bin/bash', '--noprofile', '--norc', '-s'], input=script, text=True,
                env={'PATH': '/usr/bin:/bin', 'digest': digest, 'newer': str(newer)},
                cwd=root, capture_output=True, timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ['node 22.24.0', 'lighthouse 13.9.1'])
            self.assertFalse(list((root / 'tools').glob('.install.*')))

    def run_setup(self, scenario='warm', algorithms=(), cached=b'valid', download='valid', success=True,
                  patch_version='', patch_status='install ok installed'):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        cache = root / 'cache'
        cache.mkdir()
        (root / 'os-release').write_text('ID=ubuntu\nVERSION_ID=24.04\n')
        (root / 'tool').touch(mode=0o755)
        script = INSTALLER.replace('/etc/os-release', './os-release')
        script = script.replace('/opt/agentswsl-tools', '$PWD/tools')
        script = script.replace('/var/cache/agentswsl-artifacts', '$PWD/cache')
        script = script.replace('/usr/bin/grok-build', '$PWD/tool')
        script += FIXTURES + "\ninstall_ubuntu 20260101T000000Z 'example=2:1.0-1'"
        if patch_version:
            script += " 'patched=1:2.0-0ubuntu0.24.04.9'"
        script += "\n"

        for algorithm in algorithms:
            digest = hashlib.new(algorithm, b'valid').hexdigest()

            if cached is not None:
                (cache / f'{digest}.deb').write_bytes(cached)
            script += f"install_artifact grok-build https://example.invalid/tool.deb {digest}\n"

        # Only expose ordinary file utilities. Missing doubles must fail closed.
        tools = root / 'bin'
        tools.mkdir()

        for name in ('cat', 'install', 'mkdir', 'mktemp', 'rm', 'sha256sum', 'sha512sum', 'touch'):
            (tools / name).symlink_to(Path('/usr/bin') / name)
        result = subprocess.run(
            ['/bin/bash', '--noprofile', '--norc', '-s'], input=script, text=True,
            env={'PATH': str(tools), 'scenario': scenario, 'download': download,
                 'patch_version': patch_version, 'patch_status': patch_status},
            cwd=root, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        self.assertFalse(list((root / 'tools').glob('.install.*')))
        self.events = (root / 'events').read_text().splitlines()
        self.apt = [line for line in self.events if line.startswith('apt ')]
        self.updates = [line for line in self.apt if ' update ' in line]
        self.installs = [line for line in self.apt if ' install ' in line and '--simulate' not in line]

        return root

    def test_verified_repair_uses_no_network(self):
        self.run_setup(algorithms=('sha256', 'sha512'))
        self.assertNotIn('download', self.events)
        self.assertEqual(self.updates, [])
        self.assertEqual([line.split()[1] for line in self.installs], ['deb', 'deb'])
        self.assertIn('gcc libc6-dev coreutils systemd util-linux xz-utils example=2:1.0-1', self.apt[0])

        for call in self.apt:
            for option in ('--no-remove', '/empty.list', '/empty ',
                           'Dir::Cache::pkgcache= ', 'Dir::Cache::srcpkgcache= '):
                self.assertIn(option, call)
            for key, leaf in (('Etc::sourceparts', 'empty'), ('Etc::sourcelist', 'empty.list'),
                              ('State::lists', 'empty')):
                self.assertRegex(call, rf'Dir::{key}=/\S+/\.install\.\w+/{leaf} ')

    def test_newer_ubuntu_patch_resolves_offline_and_survives_other_repairs(self):
        version = '1:2.0-0ubuntu0.24.04.10'

        for scenario, status in (('warm', 'hold ok installed'), ('missing', 'install ok installed')):
            with self.subTest(scenario=scenario):
                self.run_setup(scenario, patch_version=version, patch_status=status)
                self.assertEqual(len(self.updates), int(scenario == 'missing'))
                self.assertEqual(len(self.installs), int(scenario == 'missing'))
                self.assertIn('patched=' + version, self.apt[-1].split())
                self.assertEqual(self.events[-1], 'query patched' if self.installs else self.apt[-1])

    def test_only_healthy_later_patches_in_the_pinned_series_are_reused(self):
        for version, status in (
            ('1:2.0-0ubuntu0.24.04.8', 'install ok installed'),
            ('1:2.0-0ubuntu0.24.04.10', 'install ok unpacked'),
            ('1:2.0-0ubuntu0.24.04.10+ppa1', 'install ok installed'),
            ('1:2.0-0ubuntu0.24.10.10', 'install ok installed'),
            ('1:2.1-0ubuntu0.24.04.10', 'install ok installed'),
            ('2:2.0-0ubuntu0.24.04.10', 'install ok installed'),
        ):
            with self.subTest(version=version, status=status):
                self.run_setup(patch_version=version, patch_status=status, success=False)
                self.assertEqual(len(self.installs), 1)
                self.assertIn('patched=1:2.0-0ubuntu0.24.04.9', self.installs[0].split())

    def test_first_local_deb_install_preserves_the_verified_absolute_path(self):
        root = self.run_setup(algorithms=('sha256',), cached=None)
        payload = root / 'cache' / (hashlib.sha256(b'valid').hexdigest() + '.deb')
        self.assertEqual(payload.read_bytes(), b'valid')
        self.assertEqual(len(self.installs), 1)
        self.assertEqual(self.updates, [])
        self.assertEqual(self.installs[0].split()[-1], str(payload))
        # APT can simulate successfully with this option, then fail at the dpkg handoff.
        self.assertNotIn('--no-download', self.installs[0].split())

    def test_unhealthy_or_mismatched_packages_require_repair(self):
        for scenario in ('missing', 'wrong', 'partial', 'removed', 'broken', 'audit', 'audit-error', 'solver'):
            with self.subTest(scenario=scenario):
                self.run_setup(scenario)
                self.assertEqual(len(self.updates), 1)
                self.assertEqual(len(self.installs), 1)
                self.assertIn('example=2:1.0-1', self.installs[0])
                self.assertEqual(self.events[-1], 'query example')

    def test_deb_dependency_refreshes_only_once_even_after_base_hit(self):
        for scenario in ('transitive', 'both'):
            with self.subTest(scenario=scenario):
                root = self.run_setup(scenario, ('sha256', 'sha512'))
                self.assertEqual(len(self.updates), 1)
                self.assertIn('update --error-on=any', self.updates[0])
                self.assertIn('https://snapshot.ubuntu.com/ubuntu/20260101T000000Z/', (root / 'sources').read_text())
                self.assertIn('Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg', (root / 'sources').read_text())
                self.assertEqual(len(self.installs), 2 if scenario == 'transitive' else 3)
                self.assertTrue(all('--no-remove' in call for call in self.installs))

                for call in self.updates + self.installs:
                    self.assertIn('/ubuntu.sources', call)
                    self.assertIn('Acquire::AllowInsecureRepositories=false', call)
                    self.assertIn('APT::Get::AllowUnauthenticated=false', call)

    def test_required_refresh_failure_stops_install(self):
        self.run_setup('timeout', ('sha256',), success=False)
        self.assertEqual(len(self.updates), 1)
        self.assertEqual(self.installs, [])

    def test_failed_pin_repair_stops_before_artifacts(self):
        self.run_setup('failed-repair', ('sha256',), success=False)
        self.assertEqual(len(self.installs), 1)
        self.assertEqual(self.events[-1], 'query example')

    def test_failed_local_install_does_not_retry_after_mutation(self):
        self.run_setup('local-failure', ('sha256',), success=False)
        self.assertEqual(len(self.installs), 1)
        self.assertEqual(self.updates, [])

    def test_corrupt_or_missing_cache_downloads_only_the_artifact(self):
        for cached in (None, b'wrong'):
            with self.subTest(cached=cached):
                root = self.run_setup(algorithms=('sha256',), cached=cached)
                self.assertEqual(self.events.count('download'), 1)
                self.assertEqual(self.updates, [])
                self.assertEqual(next((root / 'cache').glob('*.deb')).read_bytes(), b'valid')

    def test_invalid_replacement_never_installed(self):
        root = self.run_setup(algorithms=('sha512',), cached=b'wrong', download='invalid', success=False)
        self.assertEqual(self.events.count('download'), 1)
        self.assertEqual(self.installs, [])
        self.assertEqual(next((root / 'cache').glob('*.deb')).read_bytes(), b'wrong')


if __name__ == '__main__':
    unittest.main()
