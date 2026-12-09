"""The scratch directory's accept and refuse table, on fleetd's side.

`phase_dispatch.ticket_tmp_dir` and the pipeline's `lib/ticket-tmp.sh` are
one rule in two languages. The shared table
`ticket-auto-pipeline/lib/tests/fixtures/ticket-tmp-cases.tsv` is run here
(the "dir" rows) and by `lib/tests/test-ticket-tmp.sh`, so both give the
same answer for the rule with neither owner setting and for the named owner
and group rule (`TICKET_TMP_OWNER_UID`, `TICKET_TMP_GROUP_GID`;
control-state-split, design D8).

The "file" rows are `ticket_tmp_trusted`, which only bash has: fleetd does
not check a scratch file's owner anywhere. Rows that need a file or a
directory owned by another Linux user cannot be built by one user; they are
skipped with the reason "second user, Phase 6".
"""
import io
import os
import stat
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import phase_dispatch  # noqa: E402

REPO = Path(__file__).resolve().parent.parent.parent.parent
CASES = (REPO / 'ticket-auto-pipeline' / 'lib' / 'tests' / 'fixtures'
         / 'ticket-tmp-cases.tsv')
SETTINGS = ('TICKET_TMP_DIR', 'TICKET_TMP_OWNER_UID', 'TICKET_TMP_GROUP_GID')
BAD_OWNER = 'bad-owner-marker-7f3a91'
SECOND_USER = 'second user, Phase 6'


def load_cases():
    rows = []
    for line in CASES.read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            fields = line.split('\t')
            assert len(fields) == 9, line
            rows.append(fields)
    return rows


class ScratchDirCases(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._cleanup)
        self.root = Path(self._tmp.name).resolve()

    def _cleanup(self):
        for path in self.root.rglob('*'):
            if path.is_dir() and not path.is_symlink():
                os.chmod(path, 0o700)
        self._tmp.cleanup()

    def _env(self, owner, group, explicit, path):
        env = {}
        if owner != '-':
            env['TICKET_TMP_OWNER_UID'] = {
                'me': str(os.geteuid()), 'other': str(os.geteuid() + 1),
                'bad': BAD_OWNER}[owner]
        if group != '-':
            env['TICKET_TMP_GROUP_GID'] = {
                'mine': str(os.getegid()), 'other': str(os.getegid() + 1),
                'bad': 'g'}[group]
        if explicit == 'yes':
            env['TICKET_TMP_DIR'] = str(path)
        return env

    def _make(self, kind, mode, path):
        real = Path(str(path) + '.real') if kind == 'link' else path
        if kind == 'missing':
            return
        if kind == 'file':
            real.write_text('')
        else:
            real.mkdir()
        os.chmod(real, int(mode, 8))
        if kind == 'link':
            path.symlink_to(real)

    def _resolve(self, env):
        clean = {k: v for k, v in os.environ.items() if k not in SETTINGS}
        clean.update(env)
        with mock.patch.dict(os.environ, clean, clear=True):
            return phase_dispatch.ticket_tmp_dir()

    def test_the_table_has_every_group_of_rows(self):
        rows = load_cases()
        self.assertGreaterEqual(len(rows), 30)
        whats = {r[1] for r in rows}
        self.assertEqual(whats, {'dir', 'file'})
        self.assertTrue(all(r[7] in ('accept', 'refuse', 'second-user')
                            for r in rows))
        named = [r for r in rows if r[1] == 'dir' and r[2] != '-']
        self.assertTrue(any(r[7] == 'accept' for r in named))
        self.assertTrue(any(r[7] == 'refuse' for r in named))

    def test_dir_rows(self):
        ran = 0
        for cid, what, owner, group, explicit, kind, mode, want, _n in (
                load_cases()):
            if what != 'dir' or want == 'second-user':
                continue
            ran += 1
            with self.subTest(case=cid):
                (self.root / cid).mkdir()
                path = self.root / cid / 'p'
                self._make(kind, mode, path)
                env = self._env(owner, group, explicit, path)
                if want == 'accept':
                    self.assertEqual(self._resolve(env), path)
                    if kind == 'missing':
                        self.assertEqual(
                            stat.S_IMODE(os.lstat(path).st_mode), 0o700)
                    continue
                with self.assertRaises(OSError) as caught:
                    self._resolve(env)
                if owner != '-' or group != '-':
                    # Not created in this mode, and no value of a setting
                    # in the message.
                    if kind == 'missing':
                        self.assertFalse(os.path.lexists(path))
                    self.assertNotIn(BAD_OWNER, str(caught.exception))
        self.assertGreaterEqual(ran, 20)

    def test_no_explicit_directory_never_touches_the_uid_default(self):
        # With the owner and group named and no TICKET_TMP_DIR, the answer
        # is a refusal before any path is looked at.
        with mock.patch.object(os, 'mkdir') as mkdir, \
                mock.patch.object(os, 'lstat') as lstat:
            with self.assertRaises(OSError):
                self._resolve(self._env('me', 'mine', 'no', None))
        mkdir.assert_not_called()
        lstat.assert_not_called()

    def test_two_user_rows(self):
        rows = [r[0] for r in load_cases() if r[7] == 'second-user']
        self.assertGreaterEqual(len(rows), 4)
        self.skipTest(f'{SECOND_USER}: ' + ', '.join(rows))

    def test_file_rows_are_bash_only(self):
        # fleetd has no ticket_tmp_trusted; the rows are held by
        # lib/tests/test-ticket-tmp.sh. If fleetd ever gets one, run them.
        self.assertFalse(hasattr(phase_dispatch, 'ticket_tmp_trusted'))
        self.assertTrue(any(r[1] == 'file' for r in load_cases()))


class DefaultPidfileInTodaysLayout(unittest.TestCase):
    """A refused scratch directory still stops the default pidfile in
    today's layout (the pidfile lives there)."""

    def test_a_named_owner_refusal_reaches_the_default_pidfile(self):
        from fleetd import supervisor as sup_mod
        env = {k: v for k, v in os.environ.items()
               if k not in SETTINGS + ('FLEET_CONTROL_STATE_DIR',)}
        env['TICKET_TMP_OWNER_UID'] = str(os.geteuid())
        with mock.patch.dict(os.environ, env, clear=True):
            with redirect_stderr(io.StringIO()):
                with self.assertRaises(OSError):
                    sup_mod._default_pidfile()


if __name__ == '__main__':
    unittest.main()
