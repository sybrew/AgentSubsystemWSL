"""Test the live scanner repair using disposable policy files and real Linux locks."""

import base64
import hashlib
import os
import runpy
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


GUEST = Path(__file__).resolve().parents[1] / 'guest'


@unittest.skipUnless(sys.platform == 'linux', 'requires Linux file locks and scanner signatures')
class RepairTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.main = runpy.run_path(str(GUEST / 'repair-exclusions.py'))['main']
        self.scope = self.main.__globals__
        self.watch = self.home / 'agentswsl-watch-exclusions'
        self.scan = self.home / 'agentswsl-hide-secrets'
        self.ready = self.home / 'agentswsl-mask-ready'
        self.lease = self.home / 'agentswsl-watch.json'
        self.txn = self.home / 'mount-transaction'
        self.policy = tuple(self.home / path.name for path in self.scope['POLICY'])

        for path in self.policy:
            path.write_bytes(b'policy\n')

        # Use the real signature and readiness checks with every path redirected
        # to this fixture. No branch that can mount or enumerate anything runs.
        helper = (GUEST / 'hide-secrets.sh').read_text()

        for prefix in ('/usr/local/sbin/', '/etc/', '/run/'):
            helper = helper.replace(prefix, str(self.home) + '/')

        self.scan.write_bytes(helper.encode())
        self.scan.chmod(0o755)
        self.watch.write_bytes(b'# previous watcher\n')
        self.watch.chmod(0o700)
        self.lease.write_bytes(b'old coverage')
        self.ready.write_bytes(self.signature())
        self.ready.chmod(0o600)
        self.old = (self.watch.read_bytes(), self.scan.read_bytes())
        self.before = self.ready.read_bytes()
        self.new = (b'# replacement watcher\n', self.old[1] + b'\n# replacement scanner\n')
        self.args = list(map(base64.b64encode, self.new))
        self.scope.update(RUN=self.home, TRANSACTION=self.txn, WATCHER=self.watch, SCANNER=self.scan,
                          POLICY=self.policy, OWNER=os.geteuid(),
                          PREVIOUS={tuple(hashlib.sha256(script).hexdigest() for script in self.old)})

    def signature(self):
        return subprocess.check_output([self.scan, '--signature'], timeout=5)

    def test_upgrades_receipt_without_claiming_coverage_and_rerun_is_inert(self):
        self.assertEqual(self.main(self.args), 0)
        self.assertEqual((self.watch.read_bytes(), self.scan.read_bytes()), self.new)
        self.assertNotEqual(self.ready.read_bytes(), self.before)
        self.assertEqual(self.ready.read_bytes(), self.signature())
        self.assertFalse(self.lease.exists())

        for path, mode in ((self.watch, 0o700), (self.scan, 0o755), (self.ready, 0o600)):
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), mode)

        self.lease.write_bytes(b'new coverage')
        self.assertEqual(self.main(self.args), 0)
        self.assertEqual(self.lease.read_bytes(), b'new coverage')

    def test_unsupported_or_partial_upgrades_and_missing_readiness_are_rejected(self):
        for args in ([], [b'?', b'?'], [self.args[0], base64.b64encode(b'if then')]):
            self.assertEqual(self.main(args), 76)

        self.watch.write_bytes(self.new[0])
        self.assertEqual(self.main(self.args), 76)
        self.assertEqual(self.scan.read_bytes(), self.old[1])
        self.watch.write_bytes(self.old[0])
        self.ready.write_bytes(b'stale')
        self.assertEqual(self.main(self.args), 76)
        self.assertEqual(self.ready.read_bytes(), b'stale')
        self.ready.unlink()
        self.assertEqual(self.main(self.args), 76)
        self.assertFalse(self.ready.exists())
        self.assertEqual((self.watch.read_bytes(), self.scan.read_bytes()), self.old)

    def test_refuses_untrusted_files(self):
        self.watch.chmod(0o722)
        self.assertEqual(self.main(self.args), 76)
        original = self.watch.rename(self.home / 'other')
        self.watch.symlink_to(original)
        self.assertEqual(self.main(self.args), 76)
        self.assertEqual(self.ready.read_bytes(), self.before)

    def test_busy_locks_and_transactions_do_not_change_receipt_or_lease(self):
        import fcntl

        self.txn.mkdir()
        self.assertEqual(self.main(self.args), 75)
        self.txn.rmdir()

        with patch('time.sleep'):
            for name in self.scope['LOCKS']:
                with (self.home / f'agentswsl-{name}.lock').open('a') as handle:
                    fcntl.flock(handle, fcntl.LOCK_EX)
                    self.assertEqual(self.main(self.args), 75)

        self.assertEqual(self.lease.read_bytes(), b'old coverage')
        self.assertEqual(self.ready.read_bytes(), self.before)
        self.assertEqual((self.watch.read_bytes(), self.scan.read_bytes()), self.old)

    def test_partial_write_failure_rolls_back_both_files_and_receipt(self):
        replace = self.scope['replace']

        def fail_once(path, data, mode):
            if path == self.scan and data == self.new[1]:
                self.assertFalse(self.ready.exists())
                raise OSError('injected update failure')

            replace(path, data, mode)

        self.scope['replace'] = fail_once
        self.assertEqual(self.main(self.args), 76)
        self.assertEqual((self.watch.read_bytes(), self.scan.read_bytes()), self.old)
        self.assertEqual(self.ready.read_bytes(), self.before)
        self.assertEqual(self.signature(), self.before)

    def test_policy_change_never_gets_a_new_receipt(self):
        check = self.scope['check']

        def change_policy(option):
            if option == '--signature':
                self.policy[0].write_bytes(b'changed policy\n')

            return check(option)

        self.scope['check'] = change_policy
        self.assertEqual(self.main(self.args), 76)
        self.assertEqual((self.watch.read_bytes(), self.scan.read_bytes()), self.old)
        self.assertFalse(self.ready.exists())


if __name__ == '__main__':
    unittest.main()
