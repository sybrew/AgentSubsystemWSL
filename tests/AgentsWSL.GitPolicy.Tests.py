"""Use ordinary files as package and wrapper fixtures. No Git executable is run."""

import base64
import hashlib
import importlib.util
import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('git_policy', ROOT / 'guest' / 'git-policy.py')
policy = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(policy)
DEFAULTS = json.loads((ROOT / 'config/instructions.json').read_text(encoding='utf-8'))
GIT_INSTRUCTION = DEFAULTS['Git']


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
            '/usr/lib/git-core/git': str(self.root / 'core-entry'),
            '/usr/bin/git': str(self.root / 'entry'), '== 0:': '== ' + uid + ':',
            '!= 0:': '!= ' + uid + ':', '=~ ^0:': '=~ ^' + uid + ':',
            '$(stat -c %u "$gate") == 0': '$(stat -c %u "$gate") == ' + uid,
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
                               '20000101T000000Z', 'Yw==', '', self.helper], input=self.script,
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

    def test_instruction_dispatch_uses_effective_gate_and_agent_home(self):
        helper = base64.b64encode((ROOT / 'guest/git-policy.py').read_bytes()).decode('ascii')
        home = self.root / 'agent home'
        home.mkdir()
        def apply(text, token):
            document = {'custom': text, 'git': GIT_INSTRUCTION, 'dependency': DEFAULTS['Dependency']}
            payload = base64.b64encode(json.dumps(document).encode()).decode('ascii')
            return subprocess.run(['bash', '-s', '--', 'agent-rules', token, payload, helper],
                                  input=self.script, text=True, capture_output=True, timeout=5,
                                  env={**os.environ, 'HOME': str(home)})
        custom = "Keep $notes and `code` intact.\n\u2605"
        self.assertNotEqual(apply(custom, 'c' * 32).returncode, 0)
        path = home / '.grok/AGENTS.md'
        self.assertFalse(path.exists())
        result = apply(custom, self.token)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(GIT_INSTRUCTION, path.read_text())
        self.assertIn(custom, path.read_text())
        (self.root / 'gate').unlink()
        result = apply(custom, self.token)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(GIT_INSTRUCTION, path.read_text())
        self.assertIn(custom, path.read_text())

    def detect_gate(self, token=None, owner='LOCAL', target=None):
        # Isolate all package metadata. Never inspect the system's diversion table.
        fixture = '''
dpkg-divert() {
    case "$1" in
        --listpackage) echo "$FIXTURE_OWNER" ;;
        --truename)
            if [[ "$2" == "$FIXTURE_ROOT/core-entry" ]]; then echo "$FIXTURE_ROOT/store/core-original"
            else echo "$FIXTURE_DIVERSION"; fi ;;
        *) return 1 ;;
    esac
}
'''
        environment = dict(os.environ, FIXTURE_ROOT=str(self.root), FIXTURE_OWNER=owner,
                           FIXTURE_DIVERSION=str(target or self.root / 'store/git-real'))
        return subprocess.run(['bash', '-s', '--', 'git-gate-version', token or self.token],
                              input=fixture + self.script, text=True, capture_output=True,
                              timeout=5, env=environment)

    def test_setup_detects_each_legacy_gate_before_repairing(self):
        entries = [self.root / name for name in ('gate', 'entry', 'core-entry')]
        entries[-1].write_text('wrapper')
        revision = self.root / 'gate.revision'

        for path in entries:
            path.chmod(0o755)
        self.assertEqual(self.detect_gate().returncode, 76, 'Missing revision')
        revision.write_text('2\n')
        self.assertEqual(self.detect_gate().returncode, 76, 'Previous revision')
        revision.write_text('3\n')
        self.assertEqual(self.detect_gate().returncode, 76, 'Missing user namespace support')
        revision.write_text('4\n')
        current = self.detect_gate()
        self.assertEqual(current.returncode, 0, current.stderr)

        for path in entries:
            for mode in (0o4755, 0o2755):
                with self.subTest(path=path, mode=oct(mode)):
                    path.chmod(mode)
                    self.assertEqual(self.detect_gate().returncode, 76, 'Stale current revision')
                    path.chmod(0o755)
        entries[0].unlink()
        revision.write_text('2\n')
        self.assertEqual(self.detect_gate().returncode, 0, 'Disabled policy with a stale revision')
        entries[0].symlink_to(entries[1])
        self.assertNotIn(self.detect_gate().returncode, (0, 76))
        refused = self.detect_gate(token='c' * 32)
        self.assertNotIn(refused.returncode, (0, 76))
        self.assertIn('identity does not match', refused.stderr)

    def test_interrupted_upgrade_recognizes_only_the_managed_package_diversion(self):
        entry = self.root / 'entry'
        original = self.root / 'store/git-real'
        (self.root / 'gate').unlink()
        for mode in (0o4755, 0o2755):
            with self.subTest(mode=oct(mode)):
                entry.chmod(mode)
                original.write_text('fixture package original')
                self.assertEqual(self.detect_gate().returncode, 76)
                self.assertNotIn(self.detect_gate(owner='foreign').returncode, (0, 76))
                self.assertNotIn(self.detect_gate(target=self.root / 'foreign').returncode, (0, 76))
                original.unlink()
                self.assertNotIn(self.detect_gate().returncode, (0, 76))

    def test_interrupted_replacement_needs_proof_for_each_mismatched_entry(self):
        gate = self.root / 'gate'
        core = self.root / 'core-entry'
        core.write_text('wrapper')
        gate.chmod(0o2755)
        (self.root / 'gate.revision').write_text('2\n')
        (self.root / 'store/git-real').write_text('main package original')
        (self.root / 'entry').write_text('replacement')
        (self.root / 'entry').chmod(0o755)
        self.assertEqual(self.detect_gate().returncode, 76)
        self.assertNotIn(self.detect_gate(owner='foreign').returncode, (0, 76))
        core.write_text('replacement')
        core.chmod(0o755)
        self.assertNotIn(self.detect_gate().returncode, (0, 76))
        (self.root / 'store/core-original').write_text('core package original')
        self.assertEqual(self.detect_gate().returncode, 76)
        gate.chmod(0o4755)
        self.assertEqual(self.detect_gate().returncode, 76)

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
                           'agent_group': lambda: 44001, 'set_store_access': lambda gid=None: None,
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
        with patch.object(policy, 'publish', side_effect=AssertionError), \
                patch.object(policy, 'agent_group', side_effect=AssertionError):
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

    @unittest.skipUnless(os.name == 'posix', 'The transport refusal runs in Linux.')
    def test_transport_refusals_explain_the_operator_rule(self):
        policy.configure(True, 'unused')
        for path, saved in self.paths.items():
            if saved in ('receive-original', 'send-original'):
                result = subprocess.run(['/bin/sh', str(path)], capture_output=True, text=True)
                self.assertEqual(result.returncode, 1)
                self.assertIn('operator enabled Restrict Git commands', result.stderr)
                self.assertIn('Do not retry through a script or another tool', result.stderr)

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

    def test_missing_agent_account_leaves_package_and_diversions_intact(self):
        with patch.object(policy, 'agent_group', side_effect=RuntimeError('Missing agent account')):
            with self.assertRaisesRegex(policy.PreparationError, 'Missing agent account'):
                policy.configure(True, 'unused')
        self.assertEqual({path: path.read_bytes() for path in self.paths}, self.originals)
        self.assertEqual(self.diverted, set())
        self.assertFalse(self.gate.exists())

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
        with patch.multiple(real, PATHS=self.paths, GATE=self.gate, STORE=self.store,
                            agent_group=lambda: 44001, set_store_access=lambda gid=None: None,
                            run=guarded_run):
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
            'int main(int argc, char **argv) { return is_blocked(subcommand(argc, argv)); }\n'
        )
        subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-I', str(ROOT / 'guest'),
                        str(source), '-o', str(binary)], check=True)
        for verb in ('commit', 'push', 'merge', 'rebase', 'revert', 'cherry-pick', 'am'):
            for options in ([], ['-C', 'folder with spaces', '--'], ['-c', 'fixture.value=test'],
                            ['--attr-source', 'HEAD'], ['--shallow-file', 'fixture-shallow-file']):
                with self.subTest(verb=verb, options=options):
                    self.assertEqual(subprocess.run([binary, *options, verb]).returncode, 1)

        for args in ([], ['--'], ['log'], ['-C', 'commit', 'fetch'], ['--no-pager', 'status', 'push'],
                     ['-C', 'sample project', 'rev-parse', 'HEAD'],
                     ['-C', 'sample project', 'status', '--porcelain', '--untracked-files=no', '--', '.',
                      ':!.local', ':!**/*.min.css', ':!**/*.min.js']):
            with self.subTest(args=args):
                self.assertEqual(subprocess.run([binary, *args]).returncode, 0)

    @unittest.skipUnless(os.name == 'nt', 'Windows directory junction')
    def test_instruction_file_under_a_directory_junction_is_written_in_place(self):
        real = self.root / 'real-home'
        link = self.root / 'linked-home'
        real.mkdir()
        subprocess.run(['cmd', '/c', 'mklink', '/J', str(link), str(real)], check=True, stdout=subprocess.DEVNULL)
        policy.sync_rules(link, False, 'guidance')
        written = real / '.codex/AGENTS.md'
        self.assertTrue(written.is_file())
        self.assertIn('guidance', written.read_text(encoding='utf-8'))
        profile = real / '.codex'
        elsewhere = real / 'elsewhere'
        elsewhere.mkdir()
        profile_link = real / 'junction-profile'
        subprocess.run(['cmd', '/c', 'mklink', '/J', str(profile_link), str(elsewhere)], check=True, stdout=subprocess.DEVNULL)
        os.replace(profile, profile.with_name('kept-profile'))
        os.replace(profile_link, profile)
        with self.assertRaisesRegex(ValueError, 'regular file'):
            policy.sync_rules(link, False, 'elsewhere')
        self.assertEqual(list(elsewhere.iterdir()), [])

    def test_git_guidance_limits_a_refusal_to_the_blocked_operation(self):
        policy.sync_rules(self.root, True, git=GIT_INSTRUCTION)
        rule = (self.root / '.codex/AGENTS.md').read_text(encoding='utf-8')
        self.assertIn('permits read-only Git checks', rule)
        self.assertIn('git status', rule)
        self.assertIn('git rev-parse HEAD', rule)
        self.assertIn('AgentSubSystem explicitly refuses a Git operation', rule)
        self.assertIn('stop only that operation and report it', rule)
        self.assertIn('Do not retry', rule)
        self.assertIn('Continue independent authorized work unless', rule)
        self.assertNotIn('If a command is refused, stop', rule)

    def test_service_guidance_is_independent_of_version_control(self):
        for enabled in (False, True):
            policy.sync_rules(self.root, enabled, 'other guidance', services=DEFAULTS['Services'])
            for name in ('.codex/AGENTS.md', '.grok/AGENTS.md', '.config/opencode/AGENTS.md',
                         '.claude/CLAUDE.md', '.gemini/GEMINI.md', '.copilot/copilot-instructions.md'):
                text = (self.root / name).read_text()
                self.assertIn('Servers > Tools', text)
                self.assertIn('install only the missing tools', text)
                self.assertIn('Leave existing tools selected', text)
                self.assertIn('agents-php', text)
                self.assertIn('agents-services memory', text)
                self.assertIn('remaining server budget', text)
                self.assertIn('Reduce concurrency', text)
                self.assertIn('agents-services tools', text)
                self.assertIn('If `ServersEnabled` is false', text)
                self.assertIn('Do not start a replacement server', text)
                self.assertIn('Servers > Enable servers', text)
                self.assertIn('agents-services create --workspace "<environment name>" --tools mysql,php,nginx', text)
                self.assertIn('--tools nginx for static previews', text)
                self.assertIn('--tools mysql for database-only tests', text)
                self.assertIn('--fast-tests only for reproducible tests with disposable data', text)
                self.assertIn('Never combine fast tests with --keep', text)
                self.assertIn('returned Session ID', text)
                self.assertIn('share the assigned numeric URL', text)
                self.assertIn('AGENTS_PREVIEW_ORIGIN', text)
                self.assertIn('Never save a forwarded port', text)
                self.assertIn('agents-services finish', text)
                self.assertIn('other guidance', text)
            policy.sync_rules(self.root, enabled, 'other guidance', services='')
            text = (self.root / '.codex/AGENTS.md').read_text()
            self.assertNotIn('agents-services', text)
            self.assertNotIn('ServersEnabled', text)
            self.assertNotIn('agents-php', text)
            self.assertNotIn('--fast-tests', text)

    def test_independent_instruction_choices_and_effective_restriction(self):
        path = self.root / '.codex/AGENTS.md'
        self.assertIn('at most once per session', DEFAULTS['Dependency'])

        for restricted in (True, False):
            for dependency in ('', 'isolation guidance'):
                for git in ('', 'custom rule'):
                    policy.sync_rules(self.root, restricted, 'operator text', dependency=dependency, git=git)
                    text = path.read_text()
                    self.assertEqual('isolation guidance' in text, bool(dependency))
                    self.assertEqual('custom rule' in text, restricted and bool(git))
                    self.assertIn('operator text', text)
                    self.assertNotIn(GIT_INSTRUCTION, text)

        policy.sync_rules(self.root, True, dependency='x' * 8192, git='y' * 8192, custom='z' * 8192)
        before = path.read_bytes()

        for invalid in (policy.BEGIN, policy.END, 'x' * 8193, False):
            with self.assertRaises(ValueError):
                policy.sync_rules(self.root, True, git=invalid)
            with self.assertRaises(ValueError):
                policy.sync_rules(self.root, False, dependency=invalid)
            self.assertEqual(path.read_bytes(), before)

    def test_rule_changes_are_idempotent_and_preserve_user_text(self):
        directory = self.root / '.codex'
        directory.mkdir()
        file = directory / 'AGENTS.md'
        outside = 'operator guidance\n<!-- AgentsWSL begin -->\nfolder notes\n<!-- AgentsWSL end -->\n'
        file.write_text(outside + policy.BEGIN + '\noutdated fixture text\n' + policy.END + '\n')
        policy.sync_rules(self.root, True, git=GIT_INSTRUCTION)
        first = file.stat()
        policy.sync_rules(self.root, True, git=GIT_INSTRUCTION)
        self.assertEqual(file.stat().st_mtime_ns, first.st_mtime_ns)
        self.assertEqual(file.read_text().count(GIT_INSTRUCTION), 1)
        self.assertTrue(file.read_text().endswith(outside))
        self.assertNotIn('outdated fixture text', file.read_text())
        policy.sync_rules(self.root, False)
        self.assertEqual(file.read_text(), outside)

    def test_guest_profiles_receive_custom_text_and_the_current_switch(self):
        cursor = self.root / '.cursor/rules/agentswsl.mdc'
        cursor.parent.mkdir(parents=True)
        header = b'---\r\nalwaysApply: true\r\n---\r\n'
        cursor.write_bytes(header + b'workspace guidance')
        override = self.root / '.codex/AGENTS.override.md'
        override.parent.mkdir()
        override.write_bytes(b'\xef\xbb\xbfkeep this override')
        custom = "Keep the operator's `$notes` in order.\n\n\u8c22\u8c22."
        paths = [cursor, override, *(self.root / path for path in
                 ('.codex/AGENTS.md', '.grok/AGENTS.md', '.claude/CLAUDE.md', '.config/opencode/AGENTS.md',
                  '.gemini/GEMINI.md', '.copilot/copilot-instructions.md'))]
        for enabled in (True, False, True):
            policy.sync_rules(self.root, enabled, custom, git=GIT_INSTRUCTION)
            for path in paths:
                body = path.read_text(encoding='utf-8')
                self.assertEqual(body.count(custom), 1, path)
                self.assertEqual(body.count(GIT_INSTRUCTION), int(enabled), path)
            self.assertTrue(cursor.read_bytes().startswith(header))
        policy.sync_rules(self.root, True, '', git=GIT_INSTRUCTION)
        for path in paths:
            self.assertNotIn(custom, path.read_text(encoding='utf-8'))
            self.assertIn(GIT_INSTRUCTION, path.read_text(encoding='utf-8'))
        policy.sync_rules(self.root, False, '')
        self.assertEqual(cursor.read_bytes(), header + b'workspace guidance')
        self.assertEqual(override.read_bytes(), b'\xef\xbb\xbfkeep this override')

    def test_blank_override_stays_blank_and_manually_written_rule_is_preserved(self):
        folder = self.root / '.codex'
        folder.mkdir()
        override = folder / 'AGENTS.override.md'
        override.write_text('\n')
        normal = folder / 'AGENTS.md'
        normal.write_bytes(b'user instructions without a final newline')
        policy.sync_rules(self.root, False, 'new guidance')
        self.assertEqual(override.read_text(), '\n')
        policy.sync_rules(self.root, False, '')
        self.assertEqual(normal.read_bytes(), b'user instructions without a final newline')

    def test_workspace_repair_refreshes_marked_notes_and_preserves_operator_guidance(self):
        cursor = self.root / '.cursor/rules/agentswsl.mdc'
        cursor.parent.mkdir(parents=True)
        summary = '<!-- AgentsWSL begin -->\n/old  read-only\n<!-- AgentsWSL end -->\n'
        cursor.write_text('---\nalwaysApply: true\n---\n' + summary + 'manual Cursor guidance\n')
        for _ in range(2):
            policy.sync_rules(self.root, True, 'my instructions', 'Current inbox and shares', git=GIT_INSTRUCTION)
        content = cursor.read_text()
        self.assertIn('manual Cursor guidance', content)
        self.assertTrue(content.startswith('---\nalwaysApply: true\n---\n'))
        self.assertNotIn('/old', content)
        self.assertEqual(content.count('Current inbox and shares'), 1)
        self.assertEqual(content.count('my instructions'), 1)
        normal = self.root / '.codex/AGENTS.md'
        self.assertEqual(normal.read_text().count('Current inbox and shares'), 1)
        policy.sync_rules(self.root, False, 'my instructions')
        self.assertNotIn(GIT_INSTRUCTION, cursor.read_text())
        self.assertIn('Current inbox and shares', normal.read_text())

    def test_malformed_markers_or_invalid_input_never_publish_partial_rules(self):
        path = self.root / '.gemini/GEMINI.md'
        path.parent.mkdir()
        path.write_text(policy.BEGIN + '\nprivate instructions without end')
        for text in ('normal text', policy.END, 'x\0y', 'x' * 8193, '\U0001f600' * 4097):
            with self.subTest(length=len(text)), self.assertRaises(ValueError):
                policy.sync_rules(self.root, False, text)
            self.assertFalse((self.root / '.codex/AGENTS.md').exists())
            self.assertFalse(any((self.root / '.codex').glob('tmp*')))
        self.assertTrue(path.read_text().endswith('without end'))

    @unittest.skipUnless(os.name == 'posix', 'Linux profile permissions')
    def test_redirected_profile_is_not_followed_and_modes_are_preserved(self):
        elsewhere = self.root / 'elsewhere'
        elsewhere.mkdir()
        redirected = self.root / '.claude'
        redirected.symlink_to(elsewhere, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, 'regular file'):
            policy.sync_rules(self.root, False, 'example')
        self.assertEqual(list(elsewhere.iterdir()), [])
        redirected.unlink()
        path = self.root / '.codex/AGENTS.md'
        path.write_text('my local instructions')
        path.chmod(0o640)
        policy.sync_rules(self.root, True, 'new instructions')
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o640)

    def test_mid_publish_failure_restores_earlier_targets(self):
        codex = self.root / '.codex/AGENTS.md'
        codex.parent.mkdir()
        codex.write_bytes(b'original')
        replace = os.replace
        grok = (self.root / '.grok/AGENTS.md').resolve()
        def fail_second(source, target):
            # The home may be opened through a directory junction. Compare the resolved file.
            if Path(target).resolve() == grok:
                raise OSError('fixture write failed')
            replace(source, target)
        with patch.object(policy.os, 'replace', fail_second), self.assertRaisesRegex(OSError, 'fixture write'):
            policy.sync_rules(self.root, True, git=GIT_INSTRUCTION)
        self.assertEqual(codex.read_bytes(), b'original')
        self.assertFalse((self.root / '.grok/AGENTS.md').exists())


@unittest.skipUnless(os.name == 'posix' and Path('/proc').is_dir() and os.geteuid() == 0
                     and shutil.which('cc'), 'Linux root and C toolchain for temporary ownership fixtures')
class GateCredentialTests(unittest.TestCase):
    """Run the shipped wrapper and installer against an inert native recorder in /tmp."""

    def setUp(self):
        import grp
        import pwd

        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.root.chmod(0o755)
        self.store = self.root / 'private'
        self.store.mkdir(mode=0o700)
        self.gate = self.root / 'gate'
        self.entry = self.root / 'bin/git'
        self.core = self.root / 'core/git'
        self.entry.parent.mkdir()
        self.core.parent.mkdir()
        self.paths = {
            self.entry: 'git-real', self.core: 'core-original',
            self.core.with_name('git-receive-pack'): 'receive-original',
            self.core.with_name('git-send-pack'): 'send-original',
        }
        account = pwd.getpwnam('nobody')
        self.caller = dict(user=account.pw_uid, group=account.pw_gid, extra_groups=[])
        assigned = {group.gr_gid for group in grp.getgrall()} | {account.pw_gid}
        self.legacy_gid = next(gid for gid in range(50000, 60000) if gid not in assigned)
        self.backend = self.store / 'git-real'
        self.diverted = set()
        source = (ROOT / 'guest/git-gate.c').read_text()
        self.assertEqual(source.count('"/usr/lib/agentswsl/git-real"'), 1)
        self.source = source.replace('"/usr/lib/agentswsl/git-real"', f'"{self.backend}"').encode()
        (self.store / 'git-gate.c').write_bytes(self.source)
        (self.store / 'git-gate.c').chmod(0o600)
        subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-DFIXTURE_CHILD=' + json.dumps(str(self.core)),
                        str(ROOT / 'tests/policy-recorder.c'),
                        '-o', str(self.entry)], check=True)

        for path in list(self.paths)[1:]:
            path.symlink_to('../bin/git')
        self.enterContext(patch.multiple(
            policy, PATHS=self.paths, GATE=self.gate, STORE=self.store, agent_group=lambda: self.caller['group'],
            diversions=lambda: {path: path in self.diverted for path in self.paths}, divert=self.divert,
        ))

    def divert(self, path, enable):
        if enable:
            self.diverted.add(path)
        else:
            self.diverted.remove(path)

    def invoke(self, entry, *args, name='fixture-launcher', env=None):
        # Every executable in this fixture is either the compiled wrapper or the inert recorder.
        return subprocess.run([name, *args], executable=entry, cwd=self.root,
                              env={'PATH': '/dev/null', **(env or {})},
                              text=True, capture_output=True, timeout=5, **self.caller)

    def assert_restricted(self):
        for path in (self.entry, self.core, self.gate):
            with self.subTest(path=path):
                metadata = path.stat()
                self.assertEqual((metadata.st_uid, metadata.st_gid, stat.S_IMODE(metadata.st_mode)),
                                 (0, 0, 0o755))
                allowed = self.invoke(path, 'fixture-command', 'folder with spaces')
                self.assertEqual(allowed.returncode, 0, allowed.stderr)
                identity, name, *arguments = allowed.stdout.splitlines()
                expected_identity = [self.caller['user']] * 3 + [self.caller['group']] * 3 + [0]
                self.assertEqual(list(map(int, identity.split())), expected_identity)
                self.assertEqual([name, *arguments], ['git', 'fixture-command', 'folder with spaces'])
                blocked = self.invoke(path, '-C', 'folder with spaces', 'commit')
                self.assertNotEqual(blocked.returncode, 0)
                self.assertEqual(blocked.stdout, '')
                self.assertIn("'commit' is refused because the operator enabled Restrict Git commands", blocked.stderr)
                self.assertIn('report what is ready for review', blocked.stderr)
                self.assertIn('Do not retry through a script or another tool', blocked.stderr)

        store = self.store.stat()
        self.assertEqual((store.st_uid, store.st_gid, stat.S_IMODE(store.st_mode)),
                         (0, self.caller['group'], 0o710))
        self.assertEqual(self.gate.with_suffix('.revision').read_text(), '4\n')
        for path in (self.store / 'git-gate.c', *self.store.glob('git-wrapper-*')):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

        # The former wrapper group has no access to the package or management files.
        with patch.dict(self.caller, group=self.legacy_gid), self.assertRaises(PermissionError):
            self.invoke(self.backend)

    def test_allowed_command_gets_only_the_callers_credentials(self):
        policy.configure(True, 'unused')
        self.assert_restricted()
        self.backend.unlink()
        unavailable = self.invoke(self.entry, 'fixture-command')
        self.assertNotEqual(unavailable.returncode, 0)
        self.assertEqual(unavailable.stdout, '')
        self.assertIn('cannot open the installed Git package', unavailable.stderr)
        self.assertNotIn('refused', unavailable.stderr)

    def require_no_new_privileges(self):
        import ctypes

        libc = ctypes.CDLL(None, use_errno=True)
        pr_set_no_new_privs = 38

        def sandbox():
            if libc.prctl(pr_set_no_new_privs, 1, 0, 0, 0) != 0:
                os._exit(87)

        self.caller['preexec_fn'] = sandbox

    def test_mapped_system_owner_requires_the_same_protected_package_and_single_user(self):
        # Model the IDs reported by a nested Linux sandbox without depending
        # on unprivileged user namespaces being available on the test runner.
        mapped = 65533
        table = self.root / 'uid_map'
        system = self.root / 'system'
        system.mkdir()
        table.write_text(f"{self.caller['user']} 0 1\n")
        source = self.source.decode().replace('"/proc/self/uid_map"', f'"{table}"')
        source = source.replace('"/usr"', f'"{system}"').replace('"/usr/lib/agentswsl"', f'"{self.store}"')
        policy.configure(True, 'unused', source.encode())

        for file in (system, self.store, self.entry, self.backend):
            os.chown(file, mapped, -1)
        self.assertNotEqual(self.invoke(self.entry, 'status').returncode, 0)
        self.require_no_new_privileges()

        for verb in ('status', 'log', 'diff', 'rev-parse'):
            check = self.invoke(self.entry, verb)
            self.assertEqual(check.returncode, 0, check.stderr)
            self.assertEqual(check.stdout.splitlines()[-1], verb)
        self.assertIn('refused', self.invoke(self.entry, 'push').stderr)

        table.write_text('0 0 4294967295\n')
        self.assertNotEqual(self.invoke(self.entry, 'status').returncode, 0)
        table.write_text(f"{self.caller['user']} 0 1\n1 2 3\n")
        self.assertNotEqual(self.invoke(self.entry, 'status').returncode, 0)
        table.write_text(f"{self.caller['user']} 0 1\n")

        for file in (system, self.store, self.entry, self.backend):
            with self.subTest(file=file):
                os.chown(file, self.caller['user'], -1)
                self.assertNotEqual(self.invoke(self.entry, 'diff').returncode, 0)
                os.chown(file, mapped, -1)
                mode = stat.S_IMODE(file.stat().st_mode)
                file.chmod(mode | stat.S_IWGRP)
                self.assertNotEqual(self.invoke(self.entry, 'status').returncode, 0)
                file.chmod(mode)

    def test_sandboxed_inspection_keeps_credentials_and_rejects_restricted_operations(self):
        policy.configure(True, 'unused')
        self.require_no_new_privileges()
        self.assert_restricted()
        identity = [self.caller['user']] * 3 + [self.caller['group']] * 3 + [0]
        env = {'FIXTURE_REQUIRE_NNP': '1', 'GIT_OPTIONAL_LOCKS': '1'}
        prefix = ['-C', 'sample project']
        status = ['--porcelain', '--untracked-files=no', '--', '.', ':!.local', ':!**/*.min.css', ':!**/*.min.js']

        for name, args, locks in (('git', [*prefix, 'rev-parse', 'HEAD'], '1'),
                                  ('git', [*prefix, 'status', *status], '0'),
                                  ('git-status', status, '0')):
            with self.subTest(name=name, args=args):
                result = self.invoke(self.entry, *args, name=name, env={**env, 'FIXTURE_EXPECT_LOCKS': locks})
                self.assertEqual(result.returncode, 0, result.stderr)
                credentials, *argv = result.stdout.splitlines()
                self.assertEqual(list(map(int, credentials.split())), identity)
                self.assertEqual(argv, [name, *args])

        for verb in ('commit', 'push', 'merge', 'rebase', 'revert', 'cherry-pick', 'am'):
            with self.subTest(verb=verb):
                result = self.invoke(self.entry, *prefix, verb, env=env)
                self.assertEqual(result.returncode, 1)
                self.assertIn('operator enabled Restrict Git commands', result.stderr)
                self.assertEqual(result.stdout, '')

    def test_child_reentering_through_a_second_gate_is_checked_again(self):
        policy.configure(True, 'unused')
        nested = self.invoke(self.entry, 'reenter-fixture', 'fixture-command')
        self.assertEqual(nested.returncode, 0, nested.stderr)
        self.assertEqual(nested.stdout.splitlines()[1:], ['git', 'fixture-command'])

        for verb in ('commit', 'merge', 'rebase'):
            with self.subTest(verb=verb):
                refused = self.invoke(self.entry, 'reenter-fixture', verb)
                self.assertEqual(refused.returncode, 1)
                self.assertIn('refused', refused.stderr)
                self.assertEqual(refused.stdout, '')

    def test_package_applets_receive_the_same_command_policy(self):
        policy.configure(True, 'unused')
        allowed = self.invoke(self.core, 'fixture-command', name='git-upload-pack')
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        self.assertEqual(allowed.stdout.splitlines()[1:], ['git-upload-pack', 'fixture-command'])

        for applet in ('git-commit', 'git-merge', 'git-send-pack', 'git-receive-pack'):
            with self.subTest(applet=applet):
                refused = self.invoke(self.core, 'fixture-command', name=applet)
                self.assertEqual(refused.returncode, 1)
                self.assertIn('refused', refused.stderr)
                self.assertEqual(refused.stdout, '')

    def test_refuses_unsafe_or_replaced_package_binary(self):
        policy.configure(True, 'unused')

        def assert_closed():
            result = self.invoke(self.entry, 'fixture-command')
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, '')

        # A harmless success-only binary makes an accidental execution observable.
        original = self.store / 'original'
        self.backend.rename(original)
        shutil.copyfile('/usr/bin/true', self.backend)

        for mode in (0o4755, 0o2755, 0o775, 0o777):
            with self.subTest(mode=oct(mode)):
                self.backend.chmod(mode)
                assert_closed()
        self.backend.unlink()
        self.backend.symlink_to(original)
        assert_closed()
        self.backend.unlink()
        original.rename(self.backend)
        os.chown(self.backend, self.caller['user'], self.caller['group'])
        assert_closed()

    def test_agent_group_uses_the_existing_unprivileged_account(self):
        import pwd

        real = importlib.util.module_from_spec(SPEC)
        SPEC.loader.exec_module(real)
        with patch.object(pwd, 'getpwnam', side_effect=KeyError), self.assertRaises(RuntimeError):
            real.agent_group()

        for uid, gid in ((0, 1200), (1200, 0), (0, 0)):
            with self.subTest(uid=uid, gid=gid), self.assertRaises(RuntimeError):
                with patch.object(pwd, 'getpwnam', return_value=SimpleNamespace(pw_uid=uid, pw_gid=gid)):
                    real.agent_group()

        account = SimpleNamespace(pw_uid=1200, pw_gid=1201)
        with patch.object(pwd, 'getpwnam', return_value=account) as lookup:
            self.assertEqual(real.agent_group(), 1201)
            lookup.assert_called_once_with('agent')

    def test_upgrade_preserves_enabled_restriction_without_setgid(self):
        for path, parked in self.paths.items():
            path.rename(self.store / parked)
            path.write_bytes(b'old-wrapper fixture')
            self.diverted.add(path)
        self.gate.write_bytes(self.entry.read_bytes())
        for path in (self.entry, self.core, self.gate):
            os.chown(path, 0, self.legacy_gid)
            path.chmod(0o2755)
        os.chown(self.store, 0, self.legacy_gid)
        self.store.chmod(0o710)
        self.gate.with_suffix('.revision').write_text('2\n')
        original = self.backend.read_bytes()
        policy.main(['preserve', 'unused'])
        self.assert_restricted()
        self.assertEqual(self.backend.read_bytes(), original)
        self.assertEqual(self.diverted, self.paths.keys())

    def test_upgrade_replaces_each_root_gate_and_preserves_package_updates(self):
        # Release 1.0.0 leaves these diversion records and three installed setuid gates.
        for path, parked in self.paths.items():
            path.rename(self.store / parked)
            path.write_bytes(b'old-wrapper fixture')
            path.chmod(0o4755 if path.name == 'git' else 0o755)
            self.diverted.add(path)
        self.gate.write_bytes(self.entry.read_bytes())
        self.gate.chmod(0o4755)
        original = self.backend.read_bytes()
        policy.main(['preserve', 'unused'])
        self.assert_restricted()

        # Model dpkg replacing its diverted regular file with a new package version.
        replacement = self.store / 'update'
        replacement.write_bytes(original + b'updated package fixture')
        replacement.chmod(0o755)
        replacement.replace(self.backend)
        self.assert_restricted()
        policy.configure(False, 'unused')
        self.assertEqual(self.entry.read_bytes(), original + b'updated package fixture')
        self.assertEqual(stat.S_IMODE(self.entry.stat().st_mode), 0o755)
        self.assertTrue(self.core.is_symlink())
        self.assertFalse(self.gate.exists())
        self.assertEqual(self.diverted, set())
        stored = self.store.stat()
        self.assertEqual((stored.st_uid, stored.st_gid, stat.S_IMODE(stored.st_mode)), (0, 0, 0o700))
        restored = self.invoke(self.entry, 'fixture-command')
        self.assertEqual(restored.returncode, 0, restored.stderr)
        self.assertEqual(restored.stdout.splitlines()[1], 'fixture-launcher')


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
