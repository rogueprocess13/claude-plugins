"""The helper starts of `gate_hold.py` and `pusher.py` after their move to
`fleetd/helper.py`.

1. A test that replaces `subprocess.run` still stops the real process of
   every start in the two modules, in each of the three forms existing
   tests use, and the modules keep `subprocess` and its exception names.
2. The three `bash -c` texts that were built from values are constants now.
   Old text and new text are run for real, against a file that prints what
   it is given, with awkward values. Where they differ is stated here.
3. A tracker function name that is not a plain name starts no process.
"""
import os
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import gate_hold, helper, pusher  # noqa: E402

MODULES = {'gate_hold': gate_hold, 'pusher': pusher}


class _Seen(Exception):
    """Raised by the replacement: the call reached it."""


def _raise_seen(*_args, **_kwargs):
    raise _Seen()


class _Tmp(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='hold-pusher-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        self.lib = self.tmp / 'plugin' / 'lib'
        (self.lib / 'board-drivers').mkdir(parents=True)
        for name in ('gate-check.sh', 'manifest-read.sh', 'linear-api.sh',
                     'events.sh', 'hold-question.sh', 'board-cursor.sh',
                     'board-drivers/linear.sh', 'fleet-notify.sh'):
            (self.lib / name).write_text('exit 0\n')
        flow = self.tmp / 'plugin' / 'skills' / 'ticket-flow' / 'flow.sh'
        flow.parent.mkdir(parents=True)
        flow.write_text('exit 0\n')
        self.log = self.tmp / 'TST-1-pipeline.log'
        self.log.write_text('')
        strict = mock.patch.dict(os.environ, {helper.STRICT_NAME: '1'})
        strict.start()
        self.addCleanup(strict.stop)

    def sites(self):
        """One call per function that starts a process. Each starts bash
        when the replacement does not reach it."""
        lib = str(self.lib)
        env = dict(os.environ)
        return {
            'gate_hold.run_entry_gate': lambda: gate_hold.run_entry_gate(
                'TST-1', lib_dir=lib, timeout=20),
            'gate_hold._read_ticket_manifest': lambda:
                gate_hold._read_ticket_manifest('TST-1', lib_dir=lib),
            'gate_hold.probe_human_answer': lambda:
                gate_hold.probe_human_answer('TST-1', 'h', 't', lib_dir=lib),
            'gate_hold._emit_human_hold_released': lambda:
                gate_hold._emit_human_hold_released('TST-1', lib_dir=lib),
            'gate_hold.post_human_hold_comment': lambda:
                gate_hold.post_human_hold_comment(
                    'TST-1', 'h', 'x', [], lib_dir=lib),
            'gate_hold.hold_question': lambda: gate_hold.hold_question(
                'TST-1', 'complex-ticket', str(self.log), lib_dir=lib),
            'gate_hold.post_gate_hold_comment': lambda:
                gate_hold.post_gate_hold_comment(
                    'TST-1', 'h', 'complex-ticket', lib_dir=lib),
            'gate_hold.clear_needs_info_on_release': lambda:
                gate_hold.clear_needs_info_on_release('TST-1', lib_dir=lib),
            'pusher._notify_stalled': lambda: pusher._notify_stalled(
                lib, str(self.tmp), 'TST-1', 'linear', 1, 5),
            'pusher._cursor_get': lambda: pusher._cursor_get(
                env, lib, 'TST-1', 'linear'),
            'pusher._cursor_adopt': lambda: pusher._cursor_adopt(
                env, lib, 'TST-1', 'linear'),
            'pusher._cursor_get_attempts': lambda:
                pusher._cursor_get_attempts(env, lib, 'TST-1', 'linear'),
            'pusher._driver_apply': lambda: pusher._driver_apply(
                env, str(self.lib / 'board-drivers' / 'linear.sh'),
                'TST-1', 'gate-held', 1, {}),
        }


class Canary(_Tmp):
    def test_every_site_starts_a_real_process_when_nothing_is_replaced(
            self):
        real = subprocess.run
        for name, call in self.sites().items():
            with self.subTest(site=name):
                with mock.patch('subprocess.run', wraps=real) as run:
                    call()
                self.assertGreaterEqual(run.call_count, 1)

    def _reached(self, patcher):
        # The sites catch `subprocess` errors and `OSError` only, so the
        # replacement's own exception leaves every one of them.
        for name, call in self.sites().items():
            with self.subTest(site=name):
                with patcher():
                    with self.assertRaises(_Seen):
                        call()

    def test_global_patch_of_run(self):
        self._reached(lambda: mock.patch('subprocess.run', _raise_seen))

    def test_module_attribute_patch_of_run(self):
        for mod in MODULES.values():
            self._reached(lambda mod=mod: mock.patch.object(
                mod.subprocess, 'run', _raise_seen))

    def test_string_path_patch_of_run(self):
        for name in MODULES:
            self._reached(lambda name=name: mock.patch(
                f'fleetd.{name}.subprocess.run', _raise_seen))

    def test_modules_keep_subprocess_and_its_exception_names(self):
        for name, mod in MODULES.items():
            with self.subTest(module=name):
                self.assertIs(mod.subprocess, subprocess)
                self.assertIs(mod.subprocess.TimeoutExpired,
                              subprocess.TimeoutExpired)
                self.assertIs(mod.subprocess.SubprocessError,
                              subprocess.SubprocessError)
                self.assertIs(mod.subprocess.DEVNULL, subprocess.DEVNULL)

    def test_an_exception_from_the_start_is_caught_by_every_site(self):
        expected = {
            'gate_hold.run_entry_gate': (None, []),
            'gate_hold._read_ticket_manifest': None,
            'gate_hold._emit_human_hold_released': False,
            'gate_hold.post_human_hold_comment': (False, False),
            'gate_hold.hold_question': '',
            'gate_hold.post_gate_hold_comment': False,
            'gate_hold.clear_needs_info_on_release': 'failed',
            'pusher._notify_stalled': None,
            'pusher._cursor_get': None,
            'pusher._cursor_adopt': False,
            'pusher._cursor_get_attempts': 0,
        }
        for boom in (subprocess.TimeoutExpired(['bash'], 1), OSError('x')):
            for name, call in self.sites().items():
                with self.subTest(site=name, error=type(boom).__name__):
                    if (name == 'gate_hold.run_entry_gate'
                            and isinstance(boom, OSError)):
                        # The gate probe catches a timeout only, as before.
                        with mock.patch('subprocess.run', side_effect=boom):
                            with self.assertRaises(OSError):
                                call()
                        continue
                    with mock.patch('subprocess.run', side_effect=boom):
                        result = call()
                    if name == 'gate_hold.probe_human_answer':
                        self.assertEqual(result[0], gate_hold.UNAVAILABLE)
                    elif name == 'pusher._driver_apply':
                        self.assertFalse(result)
                    else:
                        self.assertEqual(result, expected[name])

    def test_a_replaced_start_is_what_a_site_gets(self):
        done = subprocess.CompletedProcess([], 0, stdout='7\n', stderr='')
        with mock.patch.object(pusher.subprocess, 'run',
                               return_value=done) as run:
            seq = pusher._cursor_get(None, str(self.lib), 'TST-1', 'linear')
        self.assertEqual(run.call_count, 1)
        self.assertEqual(seq, 7)
        # No environment given: none is handed on (the child inherits).
        self.assertIsNone(run.call_args.kwargs['env'])

    def test_every_id_of_the_two_modules_has_a_row(self):
        seen = []
        real = helper.run_helper

        def note(helper_id, argv, **options):
            seen.append(helper_id)
            return real(helper_id, argv, **options)

        with mock.patch.object(helper, 'run_helper', note):
            for call in self.sites().values():
                call()
        self.assertEqual(sorted(set(seen)), [
            'board-cursor', 'board-driver', 'fleet-notify',
            'flow-needs-info', 'gate-check', 'hold-question',
            'hold-released-emit', 'manifest-path', 'needs-info-clear',
            'tracker-comment', 'tracker-read'])
        for helper_id in set(seen):
            self.assertIsNotNone(helper.row(helper_id), helper_id)


class FunctionName(_Tmp):
    def test_a_name_that_is_not_a_plain_name_starts_nothing(self):
        refused = ('--self-test', 'get_me --x', 'a;b', '$(x)', 'a b', '-x',
                   '1abc', 'name\n', 'a/b', '')
        for name in refused:
            with self.subTest(name=name):
                self.assertIsNone(gate_hold._FUNCTION_NAME_RE.match(name))
        for name in ('get_me', 'get_comments', '_private', 'name2'):
            self.assertIsNotNone(gate_hold._FUNCTION_NAME_RE.match(name))

    def test_the_probe_names_two_plain_functions(self):
        seen = []

        def fake(argv, **_kwargs):
            seen.append(argv)
            out = '{"id": "bot"}' if argv[-1] == 'get_me' else '[]'
            return subprocess.CompletedProcess(argv, 0, stdout=out,
                                               stderr='')

        with mock.patch('subprocess.run', fake):
            action, _ = gate_hold.probe_human_answer(
                'TST-1', 'h', '2026-01-01T00:00:00Z', lib_dir=str(self.lib))
        self.assertEqual(action, gate_hold.NOT_ANSWERED)
        self.assertEqual([a[5] for a in seen], ['get_me', 'get_comments'])
        for argv in seen:
            self.assertEqual(argv[:4], ['bash', '-c',
                                        gate_hold._TRACKER_READ_TEXT, 'bash'])
            self.assertIsNotNone(gate_hold._FUNCTION_NAME_RE.match(argv[5]))


# What the sourced file prints: how many arguments it sees itself, then each
# function its name, argument count and arguments.
_PRINTER = r'''
printf 'top=%s\n' "$#"
_show() { printf '%s:%s' "$1" "$(($# - 1))"; shift; printf '<%s>' "$@"; echo; }
get_me() { _show get_me "$@"; }
get_comments() { _show get_comments "$@"; }
emit_event() { _show emit_event "$@"; }
fleet_slack_post() { _show fleet_slack_post "$@"; }
'''

VALUES = ['TST-1', 'a b', '  lead and trail  ', "it's", 'a"b', '$HOME',
          '${HOME}', '`echo x`', '$(echo x)', '*', '?', '[a-z]', '', '-n',
          '--help', 'a\nb', 'a;b', 'a&&b', 'a|b', 'a\\b', '~', '#x', '!x',
          'a\tb', "'; echo injected; '"]
FOLDERS = ['plain', 'with space', 'dollar$HOME', 'back`tick', 'dq"uote',
           'star*', '-dash', "single'quote", 'semi;colon', 'new\nline']


def _run(argv):
    done = subprocess.run(argv, capture_output=True, text=True, timeout=20)
    return done.returncode, done.stdout


def _old_read(path, tid):
    return [['bash', '-c', f"source '{path}'; get_me"],
            ['bash', '-c', f"source '{path}'; get_comments '{tid}'"]]


def _new_read(path, tid):
    text = gate_hold._TRACKER_READ_TEXT
    return [['bash', '-c', text, 'bash', path, 'get_me'],
            ['bash', '-c', text, 'bash', path, 'get_comments', tid]]


def _old_emit(path, tid):
    return [['bash', '-c', f"source '{path}'; emit_event '{tid}' "
             f"human-hold-released '{{}}'"]]


def _new_emit(path, tid):
    # With no key and the old data: the text `main` built (#948 added both).
    return [['bash', '-c', gate_hold._EMIT_RELEASED_TEXT, 'bash', path, tid,
             '', '{}']]


def _old_notify(path, tid):
    return [['bash', '-c', f'source {shlex.quote(path)} && '
             f'fleet_slack_post {shlex.quote(tid)} '
             f'{shlex.quote(tid)} {shlex.quote(tid)}']]


def _new_notify(path, tid):
    return [['bash', '-c', pusher._NOTIFY_TEXT, 'bash', path, tid, tid, tid]]


def _functions_only(out):
    return ''.join(line for line in out.splitlines(True)
                   if not line.startswith('top='))


class OldTextAndNewText(unittest.TestCase):
    """Real runs of the text `main` built and of the constant text."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='hold-pusher-text-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()

    def _file(self, folder):
        path = self.tmp / folder / 'printer.sh'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_PRINTER)
        return str(path)

    def _compare(self, old, new, quoted_by_hand):
        differ = set()
        for folder in FOLDERS:
            path = self._file(folder)
            for value in VALUES:
                was = [_run(argv) for argv in old(path, value)]
                now = [_run(argv) for argv in new(path, value)]
                same = [(rc, _functions_only(out)) for rc, out in was] == \
                    [(rc, _functions_only(out)) for rc, out in now]
                with self.subTest(folder=folder, value=value):
                    # The constant text always hands the value on whole.
                    self.assertEqual([rc for rc, _ in now], [0] * len(now))
                    self.assertIn(f'<{value}>', now[-1][1])
                    if not same:
                        differ.add((folder, value))
                    # The sourced file now sees arguments of its own.
                    self.assertTrue(all(o.startswith('top=') for _, o in now))
                    self.assertTrue(all(not o.startswith('top=0\n')
                                        for _, o in now))
                    if "'" not in folder + value or not quoted_by_hand:
                        self.assertTrue(all(o.startswith('top=0\n')
                                            for _, o in was))
        return differ

    def test_tracker_reads_differ_only_where_the_old_text_broke(self):
        differ = self._compare(_old_read, _new_read, quoted_by_hand=True)
        # The old text wrote the value between single quotes, so a single
        # quote in the file's folder or in the ticket ended the quoting.
        self.assertTrue(differ)
        self.assertTrue(all("'" in folder + value
                            for folder, value in differ), differ)
        self.assertEqual({f for f, _ in differ if "'" in f},
                         {"single'quote"})

    def test_the_released_event_differs_only_where_the_old_text_broke(self):
        differ = self._compare(_old_emit, _new_emit, quoted_by_hand=True)
        self.assertTrue(differ)
        self.assertTrue(all("'" in folder + value
                            for folder, value in differ), differ)

    def test_the_notice_never_differs(self):
        # The old text quoted each value with `shlex.quote`.
        self.assertEqual(
            self._compare(_old_notify, _new_notify, quoted_by_hand=False),
            set())

    def test_an_injecting_value_ran_as_code_before_and_is_a_value_now(self):
        path = self._file('plain')
        value = "'; echo injected; '"
        _, was = _run(_old_read(path, value)[1])
        _, now = _run(_new_read(path, value)[1])
        self.assertIn('\ninjected\n', was)
        self.assertEqual(_functions_only(now),
                         f'get_comments:1<{value}>\n')

    def test_a_failed_source_goes_on_after_a_semicolon_and_stops_after_and(
            self):
        # `;` stayed `;` and `&&` stayed `&&`.
        missing = str(self.tmp / 'none.sh')
        for old, new in ((_old_read, _new_read), (_old_emit, _new_emit)):
            for was, now in zip(old(missing, 'T'), new(missing, 'T')):
                self.assertEqual(_run(was)[0], 127)
                self.assertEqual(_run(now)[0], 127)
        self.assertEqual(_run(_old_notify(missing, 'T')[0])[0], 1)
        self.assertEqual(_run(_new_notify(missing, 'T')[0])[0], 1)


if __name__ == '__main__':
    unittest.main()
