"""Tests for terminal_decision.py's slice 4b entries (control-recorded-facts,
tasks 4.3c and 4.3d): `questions` (what approve.sh shows), `plan-approval`
with `--questions`, `--expect-keys` and `--release`, and `plan-rejection`
(reject.sh's entry). No network, no model, no host setting read.
"""

import io
import os
import shutil
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests.test_terminal_decision import Pty, no_tty  # noqa: E402

TICKET = 'TST-1'
Q_OPEN = '[needs-human] Which store holds the session tokens?'
NOTES = ('# Notes\n\n## Complexity\n\n**Score:** simple\n\n'
         '## Open Questions\n- ' + Q_OPEN + '\n'
         '- [needs-human] A question fleetd has not recorded yet?\n')


def _key(text):
    return f.question_key(f.normalise_question(text))


class _Base(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='terminal-q-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.ticket_dir = os.path.join(self.tmp, f'{TICKET}--work')
        os.mkdir(self.ticket_dir)
        Path(self.ticket_dir, 'simple-fix.md').write_bytes(b'# Simple fix\n')
        Path(self.ticket_dir, 'notes.md').write_text(NOTES)
        self.facts_dir = os.path.join(self.tmp, 'ticket-facts')
        os.mkdir(self.facts_dir)
        self.root = os.path.join(self.tmp, 'ledger')

    def write_facts(self, keys):
        Path(self.facts_dir, f'{TICKET}.facts').write_text(
            'CONTROL_FACTS_VERSION=1\n'
            f'CONTROL_OPEN_UNRELEASED={len(keys)}\n'
            'CONTROL_OPEN_KEYS=' + ','.join(keys) + '\n')

    def main(self, argv, environ=None, opener=None):
        out, err = io.StringIO(), io.StringIO()
        saved = dict(os.environ)
        real = td._open_tty
        try:
            os.environ.clear()
            os.environ.update(environ or {})
            td._open_tty = opener or Pty(self).opener
            with redirect_stderr(err):
                code = td.main(argv, out)
        finally:
            td._open_tty = real
            os.environ.clear()
            os.environ.update(saved)
        return code, out.getvalue(), err.getvalue()

    def plan_args(self, command='plan-approval', extra=()):
        return [command, '--ticket', TICKET, '--root', self.root,
                '--ticket-dir', self.ticket_dir, '--plan', 'simple-fix',
                *extra]

    def decisions(self):
        return [r for r in lg.scan(self.root).records
                if r['kind'] == 'decision']


class Questions(_Base):

    def listing(self):
        return self.main(['questions', '--ticket', TICKET,
                          '--facts-dir', self.facts_dir,
                          '--ticket-dir', self.ticket_dir])

    def test_lists_open_keys_then_new_bullets(self):
        known = f.key_prefix(_key(Q_OPEN))
        planted = 'f' * 12
        self.write_facts([known, planted])
        code, out, err = self.listing()
        self.assertEqual((code, err), (0, ''))
        lines = out.splitlines()
        self.assertEqual(lines[0], 'QUESTIONS=3')
        self.assertEqual(lines[1].split('=', 1)[1].split(',')[:2],
                         [known, planted])
        rows = [line.split('\t') for line in lines[2:]]
        self.assertEqual([r[0] for r in rows], ['Q', 'Q', 'Q'])
        self.assertEqual((rows[0][1], rows[0][2]), (known, f.SHOWN_OPEN))
        self.assertIn('session tokens', rows[0][3])
        # F11m2: a prefix with no bullet is shown, marked.
        self.assertEqual((rows[1][1], rows[1][2], rows[1][3]),
                         (planted, f.SHOWN_PREFIX, ''))
        self.assertEqual(rows[2][2], f.SHOWN_NEW)

    def test_no_facts_file_lists_the_open_bullets_only(self):
        code, out, _ = self.listing()
        self.assertEqual(code, 0)
        self.assertTrue(out.startswith('QUESTIONS=2\n'))
        self.assertEqual(out.count('\tnew\t'), 2)

    def test_a_bad_ticket_id_fails(self):
        code, out, _ = self.main(['questions', '--ticket', '../x'])
        self.assertEqual(code, 1)
        self.assertIn('CODE=BAD_TICKET', out)

    def test_a_planted_control_character_is_not_shown(self):
        Path(self.ticket_dir, 'notes.md').write_text(
            '## Open Questions\n- [needs-human] Which \x1b[2Jstore is it?\n')
        code, out, _ = self.listing()
        self.assertEqual(code, 0)
        self.assertNotIn('\x1b', out)


class PlanApprovalWithQuestions(_Base):

    def test_questions_are_recorded_in_ext(self):
        os.mkdir(self.root)
        known = f.key_prefix(_key(Q_OPEN))
        self.write_facts([known])
        code, out, _ = self.main(self.plan_args(extra=(
            '--questions', known, '--facts-dir', self.facts_dir)))
        self.assertEqual(code, 0, out)
        ext = self.decisions()[-1]['ext']
        self.assertEqual(ext['questions'], [known])
        self.assertNotIn('via', ext)

    def test_release_marks_via(self):
        os.mkdir(self.root)
        code, out, _ = self.main(self.plan_args(extra=('--release',)))
        self.assertEqual(code, 0, out)
        ext = self.decisions()[-1]['ext']
        self.assertEqual((ext['via'], ext['questions']),
                         ('question-release', []))

    def test_a_second_approval_of_the_same_plan_records_again(self):
        os.mkdir(self.root)
        self.main(self.plan_args())
        code, out, _ = self.main(self.plan_args(extra=('--release',)))
        self.assertEqual(code, 0, out)
        self.assertEqual(len(self.decisions()), 2)

    def test_expect_keys_refuses_a_changed_list(self):
        os.mkdir(self.root)
        known = f.key_prefix(_key(Q_OPEN))
        self.write_facts([known])
        code, out, _ = self.main(self.plan_args(extra=(
            '--questions', known, '--expect-keys', known,
            '--facts-dir', self.facts_dir)))
        # The list also holds the unrecorded bullet: it differs.
        self.assertEqual(code, 1)
        self.assertIn('CODE=QUESTIONS_CHANGED', out)
        self.assertEqual(self.decisions(), [])

    def test_expect_keys_takes_the_list_as_shown(self):
        os.mkdir(self.root)
        known = f.key_prefix(_key(Q_OPEN))
        self.write_facts([known])
        _c, listed, _e = self.main([
            'questions', '--ticket', TICKET, '--facts-dir', self.facts_dir,
            '--ticket-dir', self.ticket_dir])
        keys = listed.splitlines()[1].split('=', 1)[1]
        code, out, _ = self.main(self.plan_args(extra=(
            '--questions', keys, '--expect-keys', keys,
            '--facts-dir', self.facts_dir)))
        self.assertEqual(code, 0, out)

    def test_no_ledger_is_silent_with_the_new_options(self):
        code, out, err = self.main(self.plan_args(extra=(
            '--questions', 'a' * 12, '--expect-keys', 'b' * 12)))
        self.assertEqual((code, out, err), (0, '', ''))


class PlanIdBigPlan(_Base):
    """Review of #1002 M2: a plan over the display limit has a plan-id,
    the same id fleetd's policy record computes (display off)."""

    def test_a_plan_over_256_kib_has_an_id(self):
        Path(self.ticket_dir, 'simple-fix.md').write_bytes(
            b'# Simple fix\n' + b'x' * (300 * 1024) + b'\n')
        code, out, _ = self.main([
            'plan-id', '--ticket', TICKET, '--ticket-dir', self.ticket_dir,
            '--plan', 'simple-fix'])
        self.assertEqual(code, 0, out)
        sources = td.cid.PlanSources(self.ticket_dir, 'simple-fix')
        fleetd = td.cid.compute(TICKET, 'plan-approval', 'plan-v1', sources,
                                display=False)
        self.assertTrue(fleetd.ok)
        self.assertEqual(out.strip(), f'CONTENT_ID={fleetd.content_id}')


class PlanRejection(_Base):

    def test_records_a_reject_decision(self):
        os.mkdir(self.root)
        code, out, _ = self.main(self.plan_args('plan-rejection'))
        self.assertEqual(code, 0, out)
        self.assertTrue(out.startswith('TERMINAL_DECISION=recorded\n'))
        record = self.decisions()[-1]
        self.assertEqual((record['type'], record['answer']),
                         ('plan-approval', 'reject'))
        self.assertEqual(f.person_decision(record)[1], 'reject')
        self.assertIsNone(f.person_decision(record)[3])

    def test_r2_1_the_stage_before_the_reject_goes_into_ext(self):
        # Round 2 of the slice 4b review, R2-1: reject.sh passes the stage
        # it read before `flow.sh human-reject`.
        os.mkdir(self.root)
        code, out, _ = self.main(self.plan_args('plan-rejection')
                                 + ['--stage', 'Review'])
        self.assertEqual(code, 0, out)
        record = self.decisions()[-1]
        self.assertEqual(record['ext']['stage'], 'Review')
        self.assertEqual(f.person_decision(record)[3], 'Review')
        # Not one word: left out, the decision still recorded.
        code, out, _ = self.main(self.plan_args('plan-rejection')
                                 + ['--stage', 'Re view;x'])
        self.assertEqual(code, 0, out)
        self.assertNotIn('stage', self.decisions()[-1]['ext'])

    def test_r2_1_an_approval_takes_no_stage(self):
        record = {'kind': 'decision', 'type': 'plan-approval',
                  'channel': td.CHANNEL, 'answer': 'approve', 'seq': 3,
                  'ticket': TICKET, 'ext': {'stage': 'Review'}}
        self.assertIsNone(f.person_decision(record)[3])

    def test_no_ledger_is_silent_for_anyone(self):
        for environ, opener in (({}, None),
                                ({'FLEET_WORKER_PID': '1'}, no_tty)):
            code, out, err = self.main(self.plan_args('plan-rejection'),
                                       environ, opener)
            self.assertEqual((code, out, err), (0, '', ''))

    def test_an_agent_is_refused(self):
        os.mkdir(self.root)
        code, out, _ = self.main(self.plan_args('plan-rejection'),
                                 {'CLAUDE_CODE_SESSION_ID': 'x'})
        self.assertEqual((code, out), (td.NO_TERMINAL, ''))
        self.assertEqual(self.decisions(), [])


class TwoFolders(_Base):
    """The workspace is in the tickets root (where approve.sh runs) and not
    under REPOS_ROOT. Every command finds it there first, so the person's
    listing and plan-approval's check of it read one notes.md; before, the
    listing read REPOS_ROOT only, and a new bullet made every release
    fail its key check (stuck)."""

    def setUp(self):
        super().setUp()
        self.repos = os.path.join(self.tmp, 'repos')
        os.mkdir(self.repos)
        # Outside the tickets root: a folder there would be a depth-2 name.
        self.away = tempfile.mkdtemp(prefix='terminal-q-away-')
        self.addCleanup(shutil.rmtree, self.away, ignore_errors=True)
        # As the router preamble leaves it: the log directory is `logs` in
        # the tickets root, and the anchor under REPOS_ROOT names it.
        os.mkdir(os.path.join(self.repos, '.ticket-auto'))
        self.anchor = os.path.join(self.repos, '.ticket-auto', 'log-dir')
        Path(self.anchor).write_text(os.path.join(self.tmp, 'logs') + '\n')

    def in_dir(self, folder, argv):
        here = os.getcwd()
        os.chdir(folder)
        try:
            return self.main(argv)
        finally:
            os.chdir(here)

    def keys(self, out):
        return [line for line in out.splitlines() if line.startswith('KEYS=')]

    def listing(self, *extra):
        return ['questions', '--ticket', TICKET, '--repos-root', self.repos,
                '--facts-dir', self.facts_dir, *extra]

    def test_the_listing_reads_the_working_directory(self):
        self.write_facts([f.key_prefix(_key(Q_OPEN))])
        code, out, _ = self.in_dir(self.tmp, self.listing())
        _, checked, _ = self.in_dir(
            self.tmp, self.listing('--ticket-dir', self.ticket_dir))
        self.assertEqual(code, 0)
        self.assertTrue(out.startswith('QUESTIONS=2\n'))
        self.assertEqual(self.keys(out), self.keys(checked))

    def test_the_tickets_root_option(self):
        code, out, _ = self.in_dir(
            self.away, self.listing('--tickets-root', self.tmp))
        self.assertEqual(code, 0)
        self.assertTrue(out.startswith('QUESTIONS=2\n'))

    def test_plan_id_reads_the_working_directory(self):
        code, out, _ = self.in_dir(self.tmp, [
            'plan-id', '--ticket', TICKET, '--repos-root', self.repos])
        _, given, _ = self.in_dir(self.tmp, [
            'plan-id', '--ticket', TICKET, '--ticket-dir', self.ticket_dir,
            '--plan', 'simple-fix'])
        self.assertEqual(code, 0)
        self.assertEqual(out, given)

    def decoy(self, folder):
        """A workspace of the same ticket in another folder."""
        other = os.path.join(folder, f'{TICKET}--decoy')
        os.mkdir(other)
        Path(other, 'simple-fix.md').write_bytes(b'# Another plan\n')
        Path(other, 'notes.md').write_text('# Notes\n')
        return other

    def plan_id(self, folder, *extra):
        return self.in_dir(folder, ['plan-id', '--ticket', TICKET,
                                    '--repos-root', self.repos, *extra])

    def test_another_folder_is_not_searched_first(self):
        # A person in another folder: the tickets root the anchor names is
        # searched, never the working directory (before: the decoy).
        self.decoy(self.away)
        _, given, _ = self.plan_id(self.away, '--ticket-dir',
                                   self.ticket_dir, '--plan', 'simple-fix')
        code, out, _ = self.plan_id(self.away)
        self.assertEqual((code, out), (0, given))
        code, out, _ = self.in_dir(self.away, self.listing())
        self.assertTrue(out.startswith('QUESTIONS=2\n'), out)

    def test_the_anchor_is_not_read_in_the_control_layout(self):
        # With FLEET_CONTROL_STATE_DIR set fleetd does not read the anchor
        # (a file a worker can write), and neither does this: from another
        # folder only REPOS_ROOT is searched, so no workspace is found.
        self.decoy(self.away)
        control = {'FLEET_CONTROL_STATE_DIR': os.path.join(self.tmp, 'c')}
        here = os.getcwd()
        os.chdir(self.away)
        try:
            argv = ['plan-id', '--ticket', TICKET, '--repos-root',
                    self.repos]
            self.assertEqual(self.main(argv, control)[:2],
                             (1, 'TERMINAL_DECISION=failed\nCODE=NO_PLAN\n'))
            # An absolute FLEET_PIPELINE_LOG_DIR names the tickets root.
            code, out, _ = self.main(argv, dict(
                control, FLEET_PIPELINE_LOG_DIR=os.path.join(self.tmp,
                                                             'logs')))
        finally:
            os.chdir(here)
        _, given, _ = self.plan_id(self.away, '--ticket-dir',
                                   self.ticket_dir, '--plan', 'simple-fix')
        self.assertEqual((code, out), (0, given))

    def test_a_folder_with_ticket_auto_is_a_tickets_root(self):
        # A worker's or gate-check's folder, with no anchor to name it.
        os.unlink(self.anchor)
        os.mkdir(os.path.join(self.tmp, '.ticket-auto'))
        _, given, _ = self.plan_id(self.tmp, '--ticket-dir',
                                   self.ticket_dir, '--plan', 'simple-fix')
        code, out, _ = self.plan_id(self.tmp)
        self.assertEqual((code, out), (0, given))

    def test_with_no_tickets_root_repos_root_alone(self):
        # No anchor, no marker: the working directory is not a tickets root
        # and its workspace is not read; REPOS_ROOT's is.
        os.unlink(self.anchor)
        moved = os.path.join(self.repos, f'{TICKET}--work')
        os.rename(self.ticket_dir, moved)
        self.decoy(self.away)
        _, given, _ = self.plan_id(self.away, '--ticket-dir', moved,
                                   '--plan', 'simple-fix')
        code, out, _ = self.plan_id(self.away)
        self.assertEqual((code, out), (0, given))

    def test_a_workspace_under_repos_root_is_unchanged(self):
        # Old call, old layout: found under --repos-root from anywhere.
        moved = os.path.join(self.repos, f'{TICKET}--work')
        os.rename(self.ticket_dir, moved)
        code, out, _ = self.in_dir(self.away, self.listing())
        self.assertEqual(code, 0)
        self.assertTrue(out.startswith('QUESTIONS=2\n'))
        code, out, _ = self.in_dir(self.away, [
            'plan-id', '--ticket', TICKET, '--repos-root', self.repos])
        self.assertEqual(code, 0)
        self.assertIn('CONTENT_ID=', out)


class Docstring(unittest.TestCase):

    def test_the_reject_usage_keeps_its_line_breaks(self):
        # Review of #1004: a single backslash at a line end in the
        # docstring joined two usage lines.
        from fleetd import terminal_decision as td
        self.assertIn('        [--stage STAGE]', td.__doc__.splitlines())


if __name__ == '__main__':
    unittest.main()
