"""Use ordinary files as package and wrapper fixtures. No Git executable is run."""

import base64
import hashlib
import importlib.util
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('git_policy', ROOT / 'guest' / 'git-policy.py')
policy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(policy)


@unittest.skipUnless(os.name == 'posix' and Path('/proc').is_dir(), 'Linux guest dispatch')
class DispatchTests(unittest.TestCase):
    """Run the shipped dispatcher against disposable paths and an inert policy helper."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        store = self.root / 'store'
        state = self.root / 'state'
        store.mkdir(mode=0o700)
        state.mkdir(mode=0o700)
        self.token = 'b' * 32
        (state / 'owner').write_text(self.token)
        (state / 'owner').chmod(0o600)
        (self.root / 'entry').write_text('wrapper')
        (self.root / 'entry').chmod(0o700)
        (self.root / 'gate').write_text('wrapper')
        # Substitute the test user for root in metadata checks, keeping their modes intact.
        uid = str(os.getuid())
        self.script = (ROOT / 'guest/provision-guest.sh').read_text()
        for path, replacement in {
            '/var/lib/agentswsl': str(state), '/usr/lib/agentswsl': str(store),
            '/usr/local/sbin/agentswsl-git-gate': str(self.root / 'gate'),
            '/usr/bin/git': str(self.root / 'entry'), '== 0:': '== ' + uid + ':',
            '!= 0:': '!= ' + uid + ':', '=~ ^0:': '=~ ^' + uid + ':',
        }.items():
            self.script = self.script.replace(path, replacement)
        self.script = (
            'runuser() { [[ $1 == -u && $2 == agent && $3 == -- ]] || return 1; '
            'shift 3; FIXTURE_USER=agent "$@"; }\n' + self.script
        )
        self.helper = base64.b64encode(b'''
import os
import sys
from pathlib import Path
root = Path(os.environ["FIXTURE_ROOT"])
action = sys.argv[1]
fault = os.environ["FIXTURE_FAULT"]
if action == "rules":
    assert os.environ["FIXTURE_USER"] == "agent"
    action += " " + sys.argv[2]
with (root / "events").open("a") as out:
    print(action, file=out)
if action == "off" and fault == "prepare":
    sys.exit(75)
if action == "off" and fault != "verify":
    (root / "entry").write_text("package")
    (root / "gate").unlink(missing_ok=True)
if action == "on":
    assert sys.argv[3] == "Yw=="
    (root / "entry").write_text("wrapper")
    (root / "gate").write_text("wrapper")
if (action, fault) in (("rules off", "rules"), ("off", "apply")):
    sys.exit(1)
''').decode('ascii')

    def dispatch(self, mode='off', fault='', token=None):
        return subprocess.run(['bash', '-s', '--', 'git-policy', token or self.token, mode,
                               '20000101T000000Z', 'Yw==', self.helper], input=self.script,
                              text=True, capture_output=True, timeout=10,
                              env={**os.environ, 'FIXTURE_ROOT': str(self.root), 'FIXTURE_FAULT': fault})

    def test_receipt_requires_verified_mode_and_agent_rules(self):
        off = self.dispatch()
        self.assertEqual((off.returncode, off.stdout), (0, 'git-policy on off\n'), off.stderr)
        helper = self.root / 'store/git-policy.py'
        first_inode = helper.stat().st_ino
        on = self.dispatch('on')
        self.assertEqual((on.returncode, on.stdout), (0, 'git-policy off on\n'), on.stderr)
        self.assertEqual((self.root / 'events').read_text().splitlines(), ['off', 'rules off', 'on', 'rules on'])
        self.assertEqual(first_inode, helper.stat().st_ino, 'An unchanged helper was unnecessarily replaced.')

    def test_bad_owner_rejected_before_staging(self):
        result = self.dispatch(token='c' * 32)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('identity does not match', result.stderr)
        self.assertEqual(list((self.root / 'store').iterdir()), [])
        self.assertFalse((self.root / 'events').exists())

    def test_preparation_failure_never_retries_recovery(self):
        result = self.dispatch(fault='prepare')
        self.assertEqual((result.returncode, result.stdout), (75, ''), result.stderr)
        self.assertEqual((self.root / 'events').read_text().splitlines(), ['off'])
        self.assertEqual((self.root / 'entry').read_text(), 'wrapper')

    def test_late_errors_restore_policy_and_rules_without_success_receipt(self):
        for fault in ('apply', 'verify', 'rules'):
            with self.subTest(fault=fault):
                result = self.dispatch(fault=fault)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, '')
                self.assertIn('previous Git restriction was restored', result.stderr)
                events = (self.root / 'events').read_text().splitlines()
                self.assertEqual(events, ['off'] + (['rules off'] if fault == 'rules' else []) + ['on', 'rules on'])
                self.assertEqual((self.root / 'entry').read_text(), 'wrapper')
                (self.root / 'events').unlink()


class PolicyTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.store = self.root / 'private'
        self.store.mkdir()
        self.paths = {
            self.root / 'bin/git': 'git-real',
            self.root / 'core/git': 'core-original',
            self.root / 'core/git-receive-pack': 'receive-original',
            self.root / 'core/git-send-pack': 'send-original',
        }
        self.originals = {}
        self.diverted = set()
        self.gate = self.root / 'gate'
        (self.store / 'git-gate.c').write_bytes(b'inert source fixture')

        for path, name in self.paths.items():
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(b'package:' + name.encode())
            self.originals[path] = path.read_bytes()

        for key, value in {'STORE': self.store, 'PATHS': self.paths, 'GATE': self.gate,
                           'diversions': lambda: {path: path in self.diverted for path in self.paths},
                           'divert': self.divert,
                           'run': self.fake_compile}.items():
            self.enterContext(patch.object(policy, key, value))

    def divert(self, path, enable):
        if enable:
            self.diverted.add(path)
        else:
            self.diverted.remove(path)

    def fake_compile(self, command, *args, **kwargs):
        self.assertEqual(command, 'gcc')
        Path(args[args.index('-o') + 1]).write_bytes(b'non-executable wrapper fixture')

    def test_off_does_not_change_fresh_package(self):
        with patch.object(policy, 'publish', side_effect=AssertionError):
            policy.main(['preserve', 'unused'])
            policy.configure(False, 'unused')
        self.assertFalse(policy.active())

    def test_upgraded_originals_survive_failed_package_transaction(self):
        policy.configure(True, 'unused')
        self.assertTrue(policy.active())
        self.assertEqual(self.diverted, self.paths.keys())

        # A package update changes a diverted original, then stops before the others.
        first = next(iter(self.paths))
        newer = b'updated package fixture'
        (self.store / self.paths[first]).write_bytes(newer)
        self.assertEqual(first.read_bytes(), self.gate.read_bytes())
        policy.configure(True, 'unused')
        policy.configure(False, 'unused')
        self.assertEqual(first.read_bytes(), newer)

        for path in list(self.paths)[1:]:
            self.assertEqual(path.read_bytes(), self.originals[path])
        self.assertFalse(self.diverted)
        self.assertFalse(self.gate.exists())
        policy.configure(False, 'unused')

    def test_wrapper_is_compiled_once_per_source_even_after_disable(self):
        source = b'inert replacement source'
        with patch.object(policy, 'run', side_effect=self.fake_compile) as compile_gate:
            policy.configure(True, 'unused')
            policy.configure(False, 'unused')
            policy.configure(True, 'unused')
            self.assertEqual(compile_gate.call_count, 1)
            policy.main(['on', 'unused', base64.b64encode(source).decode('ascii')])
            self.assertEqual(compile_gate.call_count, 2)
            self.assertEqual(compile_gate.call_args.kwargs['input'], source)
            self.assertEqual(len(list(self.store.glob('git-wrapper-*'))), 1)

    def test_legacy_recovery_finishes_before_mutation(self):
        self.gate.write_bytes(b'legacy wrapper')
        first = next(iter(self.paths))
        (self.store / 'git-real').write_bytes(first.read_bytes())
        first.write_bytes(self.gate.read_bytes())

        with patch.object(policy, 'legacy_originals', side_effect=RuntimeError('offline')):
            with self.assertRaisesRegex(policy.PreparationError, 'offline'):
                policy.configure(False, 'unused')
        self.assertTrue(policy.active())
        self.assertFalse(self.diverted)
        archive = self.root / 'extracted'

        for path, data in self.originals.items():
            extracted = archive / path.relative_to(path.anchor)
            extracted.parent.mkdir(parents=True, exist_ok=True)
            extracted.write_bytes(data)

        with patch.object(policy, 'legacy_originals', return_value=archive):
            policy.main(['preserve', 'unused'])
        self.assertTrue(policy.active())
        policy.configure(False, 'unused')
        self.assertEqual({path: path.read_bytes() for path in self.paths}, self.originals)

    def test_incomplete_legacy_archive_leaves_live_and_parked_originals_intact(self):
        first = next(iter(self.paths))
        saved = self.store / 'git-real'
        self.gate.write_bytes(b'legacy wrapper')
        saved.write_bytes(b'original still used by legacy gate')
        archive = self.root / 'partial-archive'
        entry = archive / first.relative_to(first.anchor)
        entry.parent.mkdir(parents=True)
        entry.write_bytes(b'recovered first entry')

        with patch.object(policy, 'legacy_originals', return_value=archive):
            with self.assertRaisesRegex(policy.PreparationError, 'Missing original'):
                policy.configure(False, 'unused')
        self.assertEqual(saved.read_bytes(), b'original still used by legacy gate')
        self.assertEqual({path: path.read_bytes() for path in self.paths}, self.originals)
        self.assertFalse(self.diverted)

    @unittest.skipUnless(os.name == 'posix', 'Unix package symlinks')
    def test_package_links_are_restored_as_links(self):
        link = list(self.paths)[1]
        link.unlink()
        link.symlink_to('../bin/git')
        policy.configure(True, 'unused')
        policy.configure(False, 'unused')
        self.assertTrue(link.is_symlink())
        self.assertEqual(os.readlink(link), '../bin/git')

    @unittest.skipUnless(shutil.which('dpkg-divert') and os.name == 'posix', 'Debian package tooling')
    def test_real_diversion_database_in_disposable_directory(self):
        database = self.root / 'database'
        database.mkdir()
        original_run = subprocess.run
        # dpkg-divert expects an existing but potentially empty dpkg status file.
        (database / 'status').touch()

        def guarded_run(command, *args, **kwargs):
            if command == 'gcc':
                return self.fake_compile(command, *args, **kwargs)
            self.assertEqual(command, 'dpkg-divert')
            if '--list' not in args:
                self.assertTrue(str(args[-1]).startswith(str(self.root)))
            return original_run([command, '--admindir=' + str(database), *args], check=True, **kwargs)

        real = importlib.util.module_from_spec(SPEC)
        SPEC.loader.exec_module(real)
        with patch.multiple(real, PATHS=self.paths, GATE=self.gate, STORE=self.store, run=guarded_run):
            real.configure(True, 'unused')
            self.assertTrue(all(real.diversion(path) for path in self.paths))
            real.configure(False, 'unused')
            self.assertFalse(any(real.diversion(path) for path in self.paths))

    @unittest.skipUnless(os.name == 'posix' and shutil.which('cc'), 'Linux C toolchain')
    def test_selected_command_classifier_without_executing_git(self):
        source = self.root / 'classify.c'
        binary = self.root / 'classification-fixture'
        # The fixture calls the wrapper's pure classifier, never its entry point.
        source.write_text(
            '#define main unused_wrapper_main\n#include "git-gate.c"\n#undef main\n'
            'int main(void) {\n'
            '  char *args[] = {"fixture", "-C", "folder", "--", "commit", NULL};\n'
            '  return !is_blocked(subcommand(5, args)) || !is_blocked("push")\n'
            '      || is_blocked("log") || is_blocked("fetch") || is_blocked(NULL);\n}\n'
        )
        subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-I', str(ROOT / 'guest'),
                        str(source), '-o', str(binary)], check=True)
        subprocess.run([binary], check=True)

    def test_rule_changes_are_idempotent_and_preserve_user_text(self):
        directory = self.root / '.codex'
        directory.mkdir()
        file = directory / 'AGENTS.md'
        prefix = policy.LEGACY_MESSAGE + '\noperator guidance\n'
        owned = '<!-- AgentsWSL begin -->\nfolder notes\n'
        end = '<!-- AgentsWSL end -->\n'
        file.write_text(prefix + owned + policy.LEGACY_MESSAGE + '\n' + end)
        policy.sync_rules(self.root, True)
        policy.sync_rules(self.root, True)
        self.assertEqual(file.read_text(), prefix + owned + policy.MESSAGE + '\n' + end)
        policy.sync_rules(self.root, False)
        self.assertEqual(file.read_text(), prefix + owned + end)


class LegacyArchiveTests(unittest.TestCase):
    version = '1:2.43.0-1ubuntu7.5'
    snapshot = '20250101T000000Z'
    artifact = b'inert archive fixture'
    digest = hashlib.sha256(artifact).hexdigest()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)
        self.archives = self.temp / 'cache'
        self.archives.mkdir()
        self.cached = self.archives / 'git_1%3a2.43.0-1ubuntu7.5_amd64.deb'
        self.cached.write_bytes(self.artifact)
        self.enterContext(patch.object(policy, 'APT_ARCHIVES', self.archives))
        self.stanza = (f'Package: git\nVersion: {self.version}\nArchitecture: amd64\n'
                       f'SHA256: {self.digest}\n')
        self.index = self.stanza
        self.mirror_index = ''
        self.apt_calls = []
        self.download = self.artifact
        self.extracted = None
        self.enterContext(patch.object(policy, 'run', self.command))

    def command(self, name, *args, **kwargs):
        output = ''

        if name == 'dpkg-query':
            output = self.version + ' amd64'
        elif name == 'apt-cache':
            self.assertEqual(args[-2:], ('show', 'git:amd64=' + self.version))
            self.assertIn('Dir::Cache::pkgcache=', args)
            self.assertIn('Dir::Etc::sourceparts=-', args)
            if any(option.endswith('mirrors.sources') for option in args):
                settings = (self.temp / 'mirrors.sources').read_text()
                self.assertIn('https://archive.ubuntu.com/ubuntu/', settings)
                self.assertIn('https://security.ubuntu.com/ubuntu/', settings)
                self.assertEqual(settings.count('Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg'), 2)
                output = self.mirror_index
            else:
                output = self.index
        elif name == 'apt-get':
            self.apt_calls.append(args)
            self.assertIn('timeout', kwargs)

            if 'update' in args:
                self.assertIn('Dir::State::lists=' + str(self.temp / 'lists'), args)
                self.assertTrue((self.temp / 'lists/partial').is_dir())
                self.index = self.stanza
            else:
                self.assertEqual(args[-2:], ('download', 'git:amd64=' + self.version))
                (kwargs['cwd'] / 'downloaded.deb').write_bytes(self.download)
        elif name == 'dpkg-deb':
            self.extracted = Path(args[1])
        else:
            self.fail(f'Unexpected command {name}')
        return subprocess.CompletedProcess(args, 0, stdout=output)

    def test_authenticated_cache_works_offline(self):
        policy.legacy_originals(self.temp, self.snapshot)
        self.assertEqual(self.apt_calls, [])
        self.cached.write_bytes(b'concurrent cache replacement')
        self.assertEqual(self.extracted.read_bytes(), self.artifact)

    def test_signed_ubuntu_mirror_cache_works_without_snapshot_indexes(self):
        self.index = ''
        self.mirror_index = self.stanza
        policy.legacy_originals(self.temp, self.snapshot)
        self.assertEqual(self.apt_calls, [])
        self.assertEqual(self.extracted.read_bytes(), self.artifact)

    def test_bad_cache_triggers_only_an_exact_download(self):
        self.cached.write_bytes(b'incorrect content')
        policy.legacy_originals(self.temp, self.snapshot)
        self.assertEqual(len(self.apt_calls), 1)
        self.assertEqual(self.extracted, self.temp / 'downloaded.deb')

    def test_wrong_version_or_architecture_refreshes_only_private_lists(self):
        self.index = (self.stanza.replace('amd64', 'arm64') + '\n' +
                      self.stanza.replace(self.version, '0.1'))
        policy.legacy_originals(self.temp, self.snapshot)
        self.assertEqual(len(self.apt_calls), 1)
        self.assertEqual(self.extracted.read_bytes(), self.artifact)

    def test_wrong_digest_on_download_blocks_extraction(self):
        self.cached.unlink()
        self.download = b'wrong payload'

        with self.assertRaisesRegex(RuntimeError, 'checksum'):
            policy.legacy_originals(self.temp, self.snapshot)
        self.assertIsNone(self.extracted)


class DiversionTests(unittest.TestCase):
    def test_one_query_for_empty_or_fully_owned_records(self):
        owned = {f'local diversion of {path} to {policy.STORE / name}' for path, name in policy.PATHS.items()}

        for enabled, records in ((False, ''), (True, '\n'.join(owned))):
            with self.subTest(enabled=enabled):
                completed = subprocess.CompletedProcess([], 0, stdout=records)
                with patch.object(policy, 'run', return_value=completed) as command:
                    self.assertEqual(policy.diversions(), dict.fromkeys(policy.PATHS, enabled))
                self.assertEqual(command.call_count, 1)

    def test_unrecognized_records_require_individual_ownership_checks(self):
        output = subprocess.CompletedProcess([], 0, stdout='diversion of /usr/bin/git to /different by foreign\n')
        with patch.object(policy, 'run', return_value=output):
            with patch.object(policy, 'diversion', side_effect=RuntimeError('conflict')):
                with self.assertRaisesRegex(RuntimeError, 'conflict'):
                    policy.diversions()


if __name__ == '__main__':
    unittest.main()
