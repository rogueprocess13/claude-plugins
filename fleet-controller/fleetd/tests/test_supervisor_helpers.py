"""The helper starts of `supervisor.py` after their move to
`fleetd/helper.py`.

1. A test that replaces `subprocess.run` still stops the real process of
   every helper start in the module, in each of the three forms existing
   tests use, and the module keeps `subprocess` and its exception names.
2. Seven `bash -c` texts that were built from values are constants now.
   Old text and new text are run for real, against a file that prints what
   it is given, with awkward values. Where they differ is stated here:
     - the four that quoted each value (`shlex.quote`): no difference;
     - the three that wrote a path between double quotes (detection scan,
       epic dispatch, epic stop): a path that holds `"`, `$` or a backtick,
       or ends in a backslash, broke the old text or ran as shell text.
       The new text hands every such path on unchanged.
3. The dry-run switch of an epic dispatch is still set for the one call
   only: not while the library is sourced, and not in fleetd's process.
4. The real libraries are sourced with the arguments the new texts carry:
   what the shell holds afterwards is what it held with none.
"""
import json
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

from fleetd import helper  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import helper_parity_sites as sites  # noqa: E402

_REPO = _PLUGIN_ROOT.parent

# One value of each awkward kind.
AWKWARD = {
    'plain': 'TST-1',
    'space': 'a b',
    'single quote': "it's",
    'double quote': 'say "x"',
    'dollar': 'cost $HOME $(echo run)',
    'backtick': 'a `echo run` b',
    'semicolon': 'a; echo run',
    'glob': '* ?',
    'empty': '',
    'leading dash': '-n',
    'newline': 'line 1\nline 2',
    'non-ASCII': 'café ✓',
    'backslash': 'a\\b\\',
    'none': None,
}
# In a path: the kinds that end or change a text between double quotes. A
# backslash does so only as the last character before the closing quote
# (the workspace of the detection scan here; a script path goes on with
# `/<name>.sh`).
BREAKS_DOUBLE_QUOTES = ('double quote', 'dollar', 'backtick')
BREAKS_AT_THE_END = BREAKS_DOUBLE_QUOTES + ('backslash',)

# A file that defines every function the texts call. Each prints its name,
# `$0`, the number of arguments and each argument, NUL-separated, and the
# dry-run switch as the function sees it.
_PRINTER = r'''
printf 'sourced:%s:%s\0' "$0" "${FLEET_DRY_RUN-unset}"
_show() { printf '%s\0' "$@"; }
fleet_detect_all() { _show detect "$0" "$#" "$@"; }
fleet_notify_worker_event() { _show event "$0" "$#" "$@"; }
fleet_notify_gate_stop() { _show stop "$0" "$#" "$@"; }
fleet_notify_hold() { _show hold "$0" "$#" "$@"; }
emit_event() { _show emit "$0" "$#" "$@"; }
fleet_dispatch_initiative() {
  _show dispatch "$0" "$#" "$@" "dry=${FLEET_DRY_RUN-unset}"
  bash -c 'printf "child:%s\0" "${FLEET_DRY_RUN-unset}"'
}
fleet_stop_initiative() { _show stop-epic "$0" "$#" "$@"; }
'''


class _Seen(Exception):
    """Raised by the replacement: the call reached it."""


def _raise_seen(*_args, **_kwargs):
    raise _Seen()


class _Tmp(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='supervisor-helpers-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        strict = mock.patch.dict(os.environ, {helper.STRICT_NAME: '1'})
        strict.start()
        self.addCleanup(strict.stop)

    def starting_sites(self):
        """[(name, call)] for every recorded site that starts a helper
        with no `CLAUDE_SKILLS_LIB` set."""
        skip = {'supervisor._notify_gate_stop.no_code'}
        return [(entry[0], entry[1])
                for entry in sites._sites_supervisor(self.tmp)
                if entry[0] not in skip]


class Canary(_Tmp):
    def _env(self):
        env = dict(sites.BASE_ENV, HOME=str(self.tmp / 'home'),
                   FLEETD_HELPER_STRICT='1')
        return mock.patch.dict(os.environ, env, clear=True)

    def test_global_patch_of_run(self):
        with self._env():
            for name, call in self.starting_sites():
                with self.subTest(site=name):
                    with mock.patch('subprocess.run', _raise_seen):
                        with self.assertRaises(_Seen):
                            call()

    def test_module_attribute_patch_of_run(self):
        with self._env():
            for name, call in self.starting_sites():
                with self.subTest(site=name):
                    with mock.patch.object(sup_mod.subprocess, 'run',
                                           _raise_seen):
                        with self.assertRaises(_Seen):
                            call()

    def test_string_path_patch_of_run(self):
        with self._env():
            for name, call in self.starting_sites():
                with self.subTest(site=name):
                    with mock.patch('fleetd.supervisor.subprocess.run',
                                    _raise_seen):
                        with self.assertRaises(_Seen):
                            call()

    def test_a_real_process_starts_when_nothing_is_replaced(self):
        lib = self.tmp / 'real-lib'
        lib.mkdir()
        mark = self.tmp / 'mark'
        (lib / 'fleet-notify.sh').write_text(
            'fleet_notify_hold() { printf "%s\\n" "$@" > \''
            + str(mark) + "'; }\n")
        sup_mod._notify_hold(str(lib), str(self.tmp), 'TST-1', 'created')
        self.assertEqual(mark.read_text().splitlines(),
                         ['TST-1', str(self.tmp), 'created'])

    def test_the_module_keeps_subprocess_and_its_exception_names(self):
        self.assertIs(sup_mod.subprocess, subprocess)
        self.assertIs(sup_mod.subprocess.TimeoutExpired,
                      subprocess.TimeoutExpired)
        self.assertIs(sup_mod.subprocess.SubprocessError,
                      subprocess.SubprocessError)

    def test_an_exception_from_the_start_is_handled_as_before(self):
        lib = self.tmp / 'lib'
        lib.mkdir()
        for name in ('fleet-notify.sh', 'fleet-feedback.sh',
                     'fleet-detect.sh'):
            (lib / name).write_text('')
        for boom in (subprocess.TimeoutExpired(['bash'], 1), OSError('x')):
            with self.subTest(error=type(boom).__name__):
                with mock.patch('subprocess.run', side_effect=boom):
                    self.assertIsNone(sup_mod._notify_worker_event(
                        str(lib), str(self.tmp), 'TST-1', 'crashed'))
                    self.assertIsNone(sup_mod._read_confidence_predicted(
                        'TST-1', str(lib)))
                    cycle = sup_mod.DetectionCycle(fleet_lib_dir=str(lib))
                    self.assertIsNone(cycle.run(str(self.tmp)))
                    self.assertTrue(cycle.last_error)
                    sup = sup_mod.Supervisor(
                        state_dir=str(self.tmp),
                        pidfile=str(self.tmp / 'p.pid'),
                        fleet_lib_dir=str(lib), spawn_enabled=False)
                    code, out, err = sup._bash_dispatch('true')
                    self.assertEqual((code, out), (-1, ''))
                    self.assertTrue(err)

    def test_a_value_that_is_no_text_fails_before_any_start(self):
        # As on `main`, where the text could not be built from it.
        lib = self.tmp / 'lib'
        lib.mkdir()
        (lib / 'fleet-notify.sh').write_text('')
        with mock.patch('subprocess.run') as run:
            for call in (
                    lambda: sup_mod._notify_worker_event(
                        str(lib), 's', 5, 'crashed'),
                    lambda: sup_mod._notify_gate_stop(
                        str(lib), 's', 'TST-1', 5),
                    lambda: sup_mod._notify_hold(
                        str(lib), 's', 'TST-1', Path('/x'))):
                with self.assertRaises(TypeError):
                    call()
        run.assert_not_called()


def _old_quoted(function, script, *values):
    """The text `main` built for the three notices: every value quoted."""
    return (f'source {shlex.quote(str(script))} && {function} '
            + ' '.join(shlex.quote(v) for v in values))


class OldTextAgainstNew(_Tmp):
    """Both texts run for real; what the function is given is compared."""

    def setUp(self):
        super().setUp()
        self.env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                    'HOME': str(self.tmp), 'LANG': 'C'}

    def printer(self, folder_name='lib', name='fleet-notify.sh'):
        folder = self.tmp / folder_name
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / name
        path.write_text(_PRINTER)
        return path

    def run_text(self, argv, **extra):
        done = subprocess.run(argv, capture_output=True, timeout=30,
                              env=dict(self.env, **extra), cwd=self.tmp)
        return done.returncode, done.stdout.split(b'\0')

    def captured(self, call):
        """The argument list `supervisor.py` gives `subprocess.run`."""
        seen = []

        def fake(argv, **options):
            seen.append(argv)
            raise OSError('captured')

        with mock.patch('subprocess.run', fake):
            call()
        self.assertEqual(len(seen), 1)
        return seen[0]

    def _notice(self, function, new_call, old_values):
        script = self.printer()
        new = self.captured(new_call)
        old = ['bash', '-c', _old_quoted(function, script, *old_values)]
        self.assertEqual(self.run_text(new), self.run_text(old))
        code, out = self.run_text(new)
        self.assertEqual(code, 0)
        # What the function got is each value itself, nothing as none.
        self.assertEqual(
            out[4:-1], [(v or '').encode() for v in old_values])
        self.assertEqual(out[2], b'bash')

    def test_worker_event_notice(self):
        for kind, value in AWKWARD.items():
            with self.subTest(kind=kind):
                script = self.printer()
                self._notice(
                    'fleet_notify_worker_event',
                    lambda: sup_mod._notify_worker_event(
                        script.parent, self.tmp, value, value, value),
                    [value, str(self.tmp), value, value])

    def test_gate_stop_notice(self):
        for kind, value in AWKWARD.items():
            if not value:
                continue  # no code: nothing starts, before and now
            with self.subTest(kind=kind):
                script = self.printer()
                self._notice(
                    'fleet_notify_gate_stop',
                    lambda: sup_mod._notify_gate_stop(
                        script.parent, self.tmp, value, value, value),
                    [value, str(self.tmp), value, value])

    def test_hold_notice(self):
        for kind, value in AWKWARD.items():
            with self.subTest(kind=kind):
                script = self.printer()
                self._notice(
                    'fleet_notify_hold',
                    lambda: sup_mod._notify_hold(
                        script.parent, self.tmp, value, value),
                    [value, str(self.tmp), value])

    def test_the_notices_take_an_awkward_script_folder_too(self):
        for kind, value in AWKWARD.items():
            if not value or '\n' in value:
                continue
            with self.subTest(kind=kind):
                script = self.printer(f'lib {kind}/{value}',
                                      'fleet-notify.sh')
                new = self.captured(lambda: sup_mod._notify_hold(
                    script.parent, self.tmp, 'TST-1', 'created'))
                old = ['bash', '-c', _old_quoted(
                    'fleet_notify_hold', script, 'TST-1', str(self.tmp),
                    'created')]
                self.assertEqual(self.run_text(new), self.run_text(old))
                self.assertEqual(self.run_text(new)[0], 0)

    def test_verify_retry_event(self):
        for kind, value in AWKWARD.items():
            with self.subTest(kind=kind):
                script = self.printer(name='events.sh')
                data = json.dumps({'attempt': value, 'max': 3})
                with mock.patch.object(sup_mod._phase_mod,
                                       'ticket_auto_lib_dir',
                                       return_value=script.parent):
                    new = self.captured(
                        lambda: sup_mod._emit_verify_failed_retrying(
                            value, value, 3))
                old = ['bash', '-c',
                       f'source {shlex.quote(str(script))} && '
                       f'emit_event {shlex.quote(value)} '
                       f'verify-failed-retrying {shlex.quote(data)}']
                self.assertEqual(self.run_text(new), self.run_text(old))
                self.assertEqual(
                    self.run_text(new)[1][4:-1],
                    [(value or '').encode(), b'verify-failed-retrying',
                     data.encode()])

    # ── the three that wrote a path between double quotes ──

    def _folders(self):
        for kind, value in AWKWARD.items():
            if not value or '\n' in value:
                continue
            yield kind, value

    def test_detection_scan(self):
        for kind, value in self._folders():
            with self.subTest(kind=kind):
                script = self.printer(f'det {kind}/{value}',
                                      'fleet-detect.sh')
                ws = self.tmp / f'ws {kind}' / value
                ws.mkdir(parents=True, exist_ok=True)
                new = self.captured(lambda: sup_mod.DetectionCycle(
                    fleet_lib_dir=str(script.parent)).run(ws))
                old = ['bash', '-c',
                       f'source "{script}" && fleet_detect_all "{ws}"']
                code, out = self.run_text(new)
                self.assertEqual(code, 0)
                self.assertEqual(out[1:-1], [b'detect', b'bash', b'1',
                                             str(ws).encode()])
                if kind in BREAKS_AT_THE_END:
                    self.assertNotEqual(self.run_text(old), (code, out))
                else:
                    self.assertEqual(self.run_text(old), (code, out))

    def _supervisor(self, lib):
        return sup_mod.Supervisor(
            state_dir=str(self.tmp / 'state'),
            pidfile=str(self.tmp / 'p.pid'), fleet_lib_dir=str(lib),
            spawn_enabled=False)

    def test_epic_dispatch(self):
        for kind, value in self._folders():
            for dry_run in (False, True):
                for resume in (False, True):
                    with self.subTest(kind=kind, dry_run=dry_run,
                                      resume=resume):
                        self._dispatch(kind, value, dry_run, resume)

    def _dispatch(self, kind, value, dry_run, resume):
        script = self.printer(f'dis {kind}/{value}', 'fleet-dispatch.sh')
        sup = self._supervisor(script.parent)
        new = self.captured(lambda: sup.dispatch_epic(
            value, dry_run=dry_run, resume=resume))
        word = 'true' if dry_run else 'false'
        flags = ' --resume' if resume else ''
        old = ['bash', '-c',
               f'source "{script}" && CLAUDE_CODE_SESSION_ID= '
               f'FLEET_DRY_RUN="{word}" '
               f'fleet_dispatch_initiative "$FLEET_DISPATCH_EPIC" '
               f'"$FLEET_DISPATCH_STATE_DIR" --by-person --queue-waits{flags}']
        names = {'FLEET_DISPATCH_EPIC': value,
                 'FLEET_DISPATCH_STATE_DIR': str(self.tmp / 'state')}
        code, out = self.run_text(new, **names)
        self.assertEqual(code, 0)
        given = [value.encode(), str(self.tmp / 'state').encode(),
                 b'--by-person', b'--queue-waits']
        if resume:
            given.append(b'--resume')
        self.assertEqual(out[:-1], [
            # Not set while the library is sourced ...
            b'sourced:bash:unset',
            b'dispatch', b'bash', str(len(given)).encode(), *given,
            # ... set for the call, and for what the call starts.
            f'dry={word}'.encode(), f'child:{word}'.encode()])
        if kind in BREAKS_DOUBLE_QUOTES:
            self.assertNotEqual(self.run_text(old, **names), (code, out))
        else:
            self.assertEqual(self.run_text(old, **names), (code, out))

    def test_the_dry_run_switch_does_not_outlive_the_call(self):
        script = self.printer(name='fleet-dispatch.sh')
        sup = self._supervisor(script.parent)
        new = self.captured(lambda: sup.dispatch_epic('TST-9',
                                                      dry_run=True))
        self.assertNotIn('true', new[2])
        after = list(new)
        after[2] += '; printf "after:%s\\0" "${FLEET_DRY_RUN-unset}"'
        _code, out = self.run_text(after, FLEET_DISPATCH_EPIC='TST-9',
                                   FLEET_DISPATCH_STATE_DIR='s')
        self.assertIn(b'dry=true', out)
        self.assertEqual(out[-2], b'after:unset')
        # A value fleetd inherited is what the library sees while it is
        # sourced and after the call, as before; the call still gets its
        # own.
        _code, out = self.run_text(after, FLEET_DISPATCH_EPIC='TST-9',
                                   FLEET_DISPATCH_STATE_DIR='s',
                                   FLEET_DRY_RUN='inherited')
        self.assertEqual(out[0], b'sourced:bash:inherited')
        self.assertIn(b'dry=true', out)
        self.assertEqual(out[-2], b'after:inherited')
        # And fleetd's own environment never holds it.
        self.assertNotIn('FLEET_DRY_RUN', os.environ)

    def test_epic_stop(self):
        for kind, value in self._folders():
            with self.subTest(kind=kind):
                script = self.printer(f'stop {kind}/{value}',
                                      'fleet-dispatch.sh')
                sup = self._supervisor(script.parent)
                with mock.patch.object(sup, '_sync_health'):
                    new = self.captured(lambda: sup.stop_epic(value, value))
                old = ['bash', '-c',
                       f'source "{script}" && fleet_stop_initiative '
                       f'"$FLEET_STOP_EPIC" "$FLEET_STOP_REASON" '
                       f'"$FLEET_STOP_STATE_DIR"']
                names = {'FLEET_STOP_EPIC': value,
                         'FLEET_STOP_REASON': value,
                         'FLEET_STOP_STATE_DIR': 's'}
                code, out = self.run_text(new, **names)
                self.assertEqual(code, 0)
                self.assertEqual(out[1:-1], [
                    b'stop-epic', b'bash', b'3', value.encode(),
                    value.encode(), b's'])
                if kind in BREAKS_DOUBLE_QUOTES:
                    self.assertNotEqual(self.run_text(old, **names),
                                        (code, out))
                else:
                    self.assertEqual(self.run_text(old, **names),
                                     (code, out))

    def test_a_failing_source_still_stops_the_call(self):
        # `&&` is kept: when the library cannot be sourced nothing is
        # called, as before.
        gone = self.tmp / 'gone' / 'fleet-notify.sh'
        for text in (
                'source "$1" && fleet_notify_hold "$2" "$3" "$4"',
                'source "$1" && fleet_detect_all "$2"',
                'source "$1" && emit_event "$2" verify-failed-retrying "$3"',
        ):
            with self.subTest(text=text):
                code, out = self.run_text(
                    ['bash', '-c', text + '; echo "rc=$?"', 'bash',
                     str(gone), 'a', 'b', 'c'])
                self.assertEqual(out, [b'rc=1\n'])

    def test_the_runner_takes_a_text_or_a_text_with_arguments(self):
        sup = self._supervisor(self.tmp)
        self.assertEqual(
            self.captured(lambda: sup._bash_dispatch('echo x')),
            ['bash', '-c', 'echo x'])
        self.assertEqual(
            self.captured(lambda: sup._bash_dispatch(['echo "$1"', 'a b'])),
            ['bash', '-c', 'echo "$1"', 'bash', 'a b'])
        code, out, _err = sup._bash_dispatch(
            ['printf "%s|%s|%s" "$0" "$1" "$#"', 'a b'])
        self.assertEqual((code, out), (0, 'bash|a b|1'))


class TextsAndIds(unittest.TestCase):
    """Read from the module's source, not from a list kept by hand."""

    @classmethod
    def setUpClass(cls):
        import ast
        cls.ast = ast
        cls.tree = ast.parse(
            (_PLUGIN_ROOT / 'fleetd' / 'supervisor.py').read_text())

    def _built(self, node):
        """Whether an expression builds a text from a value: an f-string,
        `%`, or `.format`."""
        ast = self.ast
        for inner in ast.walk(node):
            if isinstance(inner, ast.JoinedStr):
                return True
            if isinstance(inner, ast.BinOp) and isinstance(inner.op,
                                                           ast.Mod):
                return True
            if (isinstance(inner, ast.Call)
                    and getattr(inner.func, 'attr', '') == 'format'):
                return True
        return False

    def test_no_bash_text_is_built_from_a_value(self):
        ast = self.ast
        texts = 0
        for node in ast.walk(self.tree):
            if isinstance(node, ast.List) and len(node.elts) >= 3 and [
                    getattr(e, 'value', None) for e in node.elts[:2]
            ] == ['bash', '-c']:
                texts += 1
                self.assertFalse(self._built(node.elts[2]),
                                 f'line {node.lineno}')
            if isinstance(node, ast.Assign) and any(
                    getattr(t, 'id', '') == 'bash_cmd'
                    for t in node.targets):
                texts += 1
                self.assertFalse(self._built(node.value),
                                 f'line {node.lineno}')
        # Every start of the module is a `bash -c` call.
        self.assertGreaterEqual(texts, 12)

    def test_every_helper_id_of_the_module_has_a_row(self):
        ast = self.ast
        ids = set()
        for node in ast.walk(self.tree):
            if (isinstance(node, ast.Call)
                    and getattr(node.func, 'attr', '') == 'run_helper'):
                first = node.args[0]
                self.assertIsInstance(first, ast.Constant)
                ids.add(first.value)
        rows = helper.read_table()
        self.assertEqual(ids, {
            'confidence-predicted', 'fleet-detect', 'fleet-notify',
            'verify-retry-emit', 'fleet-reconcile', 'fleet-dispatch',
            'merge-poll', 'run-score-export'})
        for helper_id in ids:
            with self.subTest(id=helper_id):
                self.assertIn(helper_id, rows)
                self.assertEqual(rows[helper_id]['zone'], 'control')

    def test_the_module_does_not_quote_for_a_shell_any_more(self):
        source = (_PLUGIN_ROOT / 'fleetd' / 'supervisor.py').read_text()
        self.assertNotIn('shlex.quote', source)


class RealLibrariesWithArguments(_Tmp):
    """The new texts give the sourced file positional arguments it did not
    have. Each real library is sourced with none and with the new ones;
    the shell must hold the same variables and functions afterwards, and
    the arguments must be untouched."""

    _DUMP = (
        'source "$LIBFILE" >"$OUT.out" 2>"$OUT.err"; '
        'echo "rc=$? argc=$#" >"$OUT.rc"; '
        'set | grep -v -e "^BASH_ARGC=" -e "^BASH_ARGV=" '
        '-e "^BASH_LINENO=" -e "^BASH_SOURCE=" -e "^FUNCNAME=" -e "^_=" '
        '-e "^OUT=" -e "^PPID=" -e "^RANDOM=" -e "^SECONDS=" -e "^EPOCH" '
        '-e "^SRANDOM=" -e "^BASHPID=" -e "^PIPESTATUS=" >"$OUT.set"')

    def _source(self, name, lib, args):
        out = self.tmp / name
        env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
               'HOME': str(self.tmp / 'home'), 'LIBFILE': str(lib),
               'OUT': str(out), 'LANG': 'C'}
        argv = ['bash', '-c', self._DUMP] + (['bash', *args] if args else [])
        subprocess.run(argv, env=env, timeout=60, cwd=self.tmp,
                       capture_output=True)
        return {part: (self.tmp / f'{name}.{part}').read_text(
            errors='replace') for part in ('out', 'err', 'rc', 'set')}

    def test_each_library_is_sourced_the_same(self):
        fleet = _PLUGIN_ROOT / 'lib'
        pipeline = _REPO / 'ticket-auto-pipeline' / 'lib'
        ws = str(self.tmp)
        cases = {
            'detect': (fleet / 'fleet-detect.sh', [ws]),
            'notify': (fleet / 'fleet-notify.sh',
                       ['TST-1', ws, 'crashed', 'exit 3']),
            'notify dashes': (fleet / 'fleet-notify.sh',
                              ['--self-test', ws, '-x', '--help']),
            'notify empty': (fleet / 'fleet-notify.sh', ['', ws, '', '']),
            'events': (pipeline / 'events.sh',
                       ['TST-1', '{"attempt": 1, "max": 3}']),
            'events dashes': (pipeline / 'events.sh',
                              ['--self-test', '--help']),
            'dispatch': (fleet / 'fleet-dispatch.sh', ['true']),
            'stop': (fleet / 'fleet-dispatch.sh', []),
        }
        for name, (lib, values) in cases.items():
            with self.subTest(library=name):
                self.assertTrue(lib.is_file())
                none = self._source(f'{name}-none', lib, [])
                given = self._source(f'{name}-args', lib,
                                     [str(lib), *values])
                self.assertEqual(none['rc'], 'rc=0 argc=0\n')
                self.assertEqual(
                    given['rc'], f'rc=0 argc={len(values) + 1}\n')
                for part in ('out', 'err', 'set'):
                    self.assertEqual(given[part], none[part])
                self.assertGreater(none['set'].count(' ()'), 5)


if __name__ == '__main__':
    unittest.main()
