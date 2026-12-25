"""
fleetd entry point — invoke as `python -m fleetd`.

Usage:
    python -m fleet-controller.fleetd                        # defaults
    python -m fleet-controller.fleetd --port 21002           # custom health port
    python -m fleet-controller.fleetd --state-dir /path      # custom state dir
    python -m fleet-controller.fleetd --pidfile /tmp/f.pid   # custom pidfile
    python -m fleet-controller.fleetd --help                 # usage

Also `--bind ADDRESS` and `--listen VALUE` (as FLEETD_BIND, FLEETD_LISTEN).
A value is the next argument, never `--name=value`. A command line that
cannot be read (an option with no value, an unknown argument) is refused:
one stderr line, exit 1.

With `FLEET_CONTROL_FACTS=true` start it through `bin/fleetd-start.sh` (or as
`python3 <folder>/fleetd/__main__.py`): the `-m` form is refused then
(`control_facts_gate`).

Environment variables (all optional):
    FLEET_STATE_DIR    — durable state directory (fallback: FLEETD_WORKSPACE or .)
    FLEET_INSTANCE_ID  — instance namespace (default: "default")
    FLEETD_PORT        — health endpoint port (default: 21001)
    FLEETD_BIND        — health endpoint bind address (default: 127.0.0.1)
    FLEETD_LISTEN      — unset or "tcp": TCP on FLEETD_BIND:FLEETD_PORT.
                         "unix:<absolute path>": a Unix socket and no TCP
                         port; only fleetd's own user may connect
                         (see listen.py). Any other value: no start.
    FLEETD_PIDFILE     — single-instance lock file (default: <ticket_tmp_dir>/fleetd.pid,
                         i.e. /tmp/ticket-auto-<euid>/fleetd.pid)
    FLEETD_WORKSPACE   — fallback workspace when FLEET_STATE_DIR is unset
    CLAUDE_BIN         — worker binary name (default: "claude")
    CLAUDE_CMD         — full worker command line, overrides CLAUDE_BIN,
                          e.g. "claude-deepseek 2 --bypass"
    FLEET_STARTUP_ENV_CHECK — set "false" to skip the startup env-check gate
                              (default: enabled — see _run_startup_env_check)
    FLEETD_VERSION_CHECK — auto (default), warn, exit or off: what fleetd does
                           when the installed fleet-controller is another
                           version than the one it runs (see version_drift.py)

Installed from the plugin cache, start it with `bin/fleetd-start.sh`, which
runs `python3 <installed root>/fleetd/__main__.py`: the `-m` form cannot
resolve from a folder named by version.

fleetd refuses to start with FLEET_PHASE_DISPATCH_ENABLE=true unless
FLEET_ROUTER_STEP_SHELL=true too (see phase_dispatch_refusal).
"""

import os
import subprocess
import sys
from pathlib import Path

# Allow running by file path, from any folder:
#   python3 <fleet-controller>/fleetd/__main__.py
# The plugin folder goes first on sys.path so `fleetd` is importable as a
# package. Run this way Python has put fleetd/ itself there, which is no
# reason to skip it (the test this replaced did, so the file-path form
# failed with "No module named 'fleetd'").
_fleetd_dir = Path(__file__).resolve().parent
if str(_fleetd_dir.parent) not in sys.path:
    sys.path.insert(0, str(_fleetd_dir.parent))

from fleetd.supervisor import (  # noqa: E402
    Supervisor, _DEFAULT_FLEET_LIB, _notify_gate_stop, _resolve_state_dir,
    fleetd_own_log_dir, two_user_tickets_root,
)

from fleetd import control_state as _control_state  # noqa: E402
from fleetd import helper as _helper  # noqa: E402
from fleetd import worker_dirs as _worker_dirs  # noqa: E402
from fleetd import script_root as _script_root  # noqa: E402
from fleetd import control_facts_flag as _control_facts_flag  # noqa: E402
from fleetd import two_user_pipeline as _two_user_pipeline  # noqa: E402
from fleetd import assurance as _assurance  # noqa: E402
from fleetd import listen as _listen  # noqa: E402

_ENV_CHECK_SCRIPT = _fleetd_dir.parent / 'lib' / 'fleet-env-check.sh'

# Pseudo-tid for `_notify_gate_stop`'s Slack sidecar/thread bookkeeping — a
# startup failure precedes any ticket, so there's no real tid to key it
# under (issue #341 finding 3). Not a ticket id, never confused for one:
# `-` is outside the ticket-id alphabet fleet-store.sh/flow.sh validate
# against elsewhere, so it can never collide with a real Linear identifier.
_STARTUP_PSEUDO_TID = 'fleetd-startup'


def _usage():
    print(__doc__)
    sys.exit(0)


def _run_startup_env_check(state_dir=None):
    """Hard-gate fleetd startup on fleet-env-check.sh.

    ticket-auto-pipeline gates every /ticket-auto run on validate-env.sh via
    a Step-0 prose guard the LLM router executes before any pipeline phase.
    fleetd has no such turn to run a guard in — it is the process doing the
    work — so the equivalent gate has to live here, at process start,
    running the same deterministic pipe-delimited check and refusing to
    boot on a nonzero exit rather than spawning workers into a misconfigured
    environment.

    Opt out with FLEET_STARTUP_ENV_CHECK=false — used by fleetd's own
    subprocess-spawning tests, which exercise supervisor mechanics
    (health endpoint, single-instance lock, registry, reap/advance wiring)
    and have no reason to depend on a real LINEAR_API_KEY or CLAUDE_CMD.

    A failure here previously reached only stderr (issue #341 finding 3) —
    silent for an unattended cron/systemd restart, where nothing reads
    fleetd's own stderr. Notifies via `_notify_gate_stop` under a fixed
    pseudo-tid (there is no real ticket yet) before exiting, using the same
    fail-soft Slack transport every other gate-stop does — degrading to
    log-only when unconfigured, never blocking or delaying the exit either
    way.
    """
    if os.environ.get('FLEET_STARTUP_ENV_CHECK', 'true') == 'false':
        return
    if not _ENV_CHECK_SCRIPT.is_file():
        print(
            f'fleetd: env-check script not found at {_ENV_CHECK_SCRIPT} — skipping startup check',
            file=sys.stderr,
        )
        return
    # fleetd's own log dir (state-root-anchor D3/D4): the env check compares
    # it with `$REPOS_ROOT/.ticket-auto/log-dir` and fails the boot on a
    # mismatch (`log-dir-anchor-mismatch`), the two-roots bug itself.
    # Two-user deployment: the folder that holds CLAUDE.md is named, because
    # fleetd may run in a folder of control's own (two-user-split D5).
    root = two_user_tickets_root(state_dir)
    folder = [root] if root else []
    result = _helper.run_helper(
        'fleet-env-check', ['bash', str(_ENV_CHECK_SCRIPT), *folder],
        capture_output=True,
        text=True,
        env=_helper.environ_with(
            {'FLEET_ENV_CHECK_LOG_DIR': fleetd_own_log_dir(state_dir)}),
    )
    if result.returncode != 0:
        print('fleetd: startup env check failed — refusing to start.', file=sys.stderr)
        show = ' '.join(['bash', str(_ENV_CHECK_SCRIPT), *folder, '--show'])
        print(f'Run `{show}` for details.', file=sys.stderr)
        if result.stdout:
            print(result.stdout, file=sys.stderr)
        if result.stderr:
            print(result.stderr, file=sys.stderr)
        resolved_state_dir = Path(state_dir) if state_dir else _resolve_state_dir()
        _notify_gate_stop(
            _DEFAULT_FLEET_LIB, resolved_state_dir, _STARTUP_PSEUDO_TID,
            'FLEETD_STARTUP_ENV_CHECK_FAILED',
            f'Run `{show}` on the host for details.')
        sys.exit(1)


def phase_dispatch_refusal(environ=None):
    """Why this environment must not run phase dispatch, or ''.

    Track 0.5: `phase_dispatch.classify_phase` fails a loop-bearing phase
    (IMPLEMENT, VERIFY, PR-REVIEW) closed when it exits 0 with no verdict. On
    the phase-dispatch path the verdict record (`META|phase-result`) and the
    independent checks (`META|claim-delta`, `RETURN_INCOMPLETE`) are written
    only by `router-step.sh post-spawn`, which runs only under
    `FLEET_ROUTER_STEP_SHELL=true`. Without it every VERIFY would fail, so the
    combination is refused outright rather than allowed to fail open or to
    exhaust every ticket's verify loop.
    """
    env = os.environ if environ is None else environ
    if env.get('FLEET_PHASE_DISPATCH_ENABLE', 'false') != 'true':
        return ''
    if env.get('FLEET_ROUTER_STEP_SHELL', 'false') == 'true':
        return ''
    return ('FLEET_PHASE_DISPATCH_ENABLE=true needs FLEET_ROUTER_STEP_SHELL='
            'true: without router-step.sh post-spawn no phase verdict is '
            'recorded, and a phase with no verdict fails closed')


def _run_phase_dispatch_gate(state_dir=None):
    """Refuse to start when `phase_dispatch_refusal` names a reason.

    Not covered by `FLEET_STARTUP_ENV_CHECK=false`: that opt-out skips an
    environment probe, while this is a safety coupling between two flags.
    """
    reason = phase_dispatch_refusal()
    if not reason:
        return
    print(f'fleetd: {reason} — refusing to start.', file=sys.stderr)
    resolved_state_dir = Path(state_dir) if state_dir else _resolve_state_dir()
    _notify_gate_stop(
        _DEFAULT_FLEET_LIB, resolved_state_dir, _STARTUP_PSEUDO_TID,
        'FLEETD_PHASE_DISPATCH_NEEDS_ROUTER_STEP', reason)
    sys.exit(1)


def script_root_gate(environ=None):
    """Stop the start when `FLEET_SCRIPT_ROOT` is set and cannot be used.

    Unset: nothing is checked, nothing is printed and nothing changes. Set
    to a path that is not absolute, is reached through a symbolic link, is
    not a folder, or lacks `lib/`, `ticket-flow/` (with the dispatch table)
    or `ticket-detect-resume/`: one stderr line that names the setting and
    never its value, then exit 1. A root that cannot be used would
    otherwise show as "script not found" at every helper, one ticket at a
    time. Not covered by `FLEET_STARTUP_ENV_CHECK=false`.

    Set and usable as a folder, but a pipeline file control looks up by
    name is not in it (`script_root.incomplete_refusal`): one stderr line
    with the missing files, then exit 1. Otherwise each lookup would fail
    by itself later, and the detection scan hides that line.

    Set, usable and complete: the start goes on. When a worker could change
    the folder (`script_root.trust_warning`: owner, mode, a link, a place
    workers write by design) one warning line is printed; with one Linux
    user it never stops the start and has no setting.

    Two-user deployment (`helper.two_user`, set from the deployment file
    before this gate; two-user-split P7): such a folder is a refusal
    (`script_root.trust_refusal`, `SCRIPT_ROOT_NOT_TRUSTED`), one stderr
    line, then exit 1. No warning is printed there.
    """
    refusal = _helper.script_root_refusal(environ)
    if refusal is None and _helper.configured_root(environ) is not None:
        refusal = _script_root.incomplete_refusal(environ)
    if refusal is None and _helper.two_user():
        refusal = _script_root.trust_refusal(environ)
        if refusal is None:
            return
    if refusal is None:
        if _helper.configured_root(environ) is not None:
            warning = _script_root.trust_warning(environ)
            if warning is not None:
                print(f'fleetd: warning: {warning}.', file=sys.stderr)
        return
    code, _setting, message = refusal
    print(f'fleetd: {code}: {message} — refusing to start.', file=sys.stderr)
    sys.exit(1)


def two_user_pipeline_gate(environ=None, requires_path=None, installed=None):
    """Stop the start of a two-user deployment whose pipeline scripts come
    from a folder with no `lib/worker-zone.sh` or from a version below the
    one that uses it for every read (`two_user_pipeline.refusal`). One
    stderr line, exit 1. With one Linux user nothing is read or printed."""
    message = _two_user_pipeline.refusal(environ, requires_path, installed)
    if message is None:
        return
    print(f'fleetd: {message} — refusing to start.', file=sys.stderr)
    sys.exit(1)


def control_facts_gate(environ=None, requires_path=None, installed=None,
                       command=None):
    """Stop the start when `FLEET_CONTROL_FACTS=true` cannot record.

    Flag off (the default): nothing is checked, read or printed. Flag on:
    every reason in `control_facts_flag.refusals` (a command line the
    live-fleetd checks do not see, phase dispatch off, a pipeline below the
    flag's own minimum in `requires-flags.tsv` or no such minimum, a stale
    script root) is one stderr line that names the setting and never its
    value, then exit 1. Not covered by `FLEET_STARTUP_ENV_CHECK=false`, as
    the phase-dispatch gate is not. `command`: this process's command line
    or a function that gives it (`main` passes `own_command`); None checks
    none.
    """
    found = _control_facts_flag.refusals(environ, requires_path, installed,
                                         command=command)
    if not found:
        return
    for code, _setting, message in found:
        print(f'fleetd: {code}: {message} — refusing to start.',
              file=sys.stderr)
    sys.exit(1)


def control_state_gate(state_dir=None, environ=None, requires=None):
    """The state directory fleetd runs on, after the control-state checks.

    With `FLEET_CONTROL_STATE_DIR` unset this returns `state_dir` as given
    and checks nothing: today's behaviour exactly.

    With it set (control-state-split) every reason in
    `control_state.refusals` stops the start: one stderr line per reason,
    each naming the setting at fault and never a value, then exit 1. Not
    covered by `FLEET_STARTUP_ENV_CHECK=false`, as the phase-dispatch gate
    is not: a half-set layout would put control files where a worker's
    files go. When nothing is refused, the control root and the exchange
    root are created if absent, `FLEET_STATE_DIR` in fleetd's own
    environment becomes the control root (so every script fleetd runs
    resolves the same directory), and the control root is returned as the
    state directory.
    """
    env = os.environ if environ is None else environ
    if not _control_state.split(env):
        return state_dir
    before = Path(state_dir) if state_dir else Path(
        env.get('FLEET_STATE_DIR') or env.get('FLEETD_WORKSPACE') or '.')
    found = _control_state.refusals(before, env, requires=requires)
    if found:
        for refusal in found:
            print(f'fleetd: {refusal.code}: {refusal.message} — refusing '
                  f'to start.', file=sys.stderr)
        # The notice's "already sent" mark is kept in the state directory
        # used before: the control directory may not exist, or may be the
        # thing refused, and a mark that cannot be written would repeat the
        # notice at every restart of a service manager. So the notifier
        # runs without the control setting.
        notify_env = _helper.environ_with()
        notify_env.pop(_control_state.CONTROL_SETTING, None)
        _notify_gate_stop(
            _DEFAULT_FLEET_LIB, before, _STARTUP_PSEUDO_TID,
            'FLEETD_CONTROL_STATE_REFUSED',
            '; '.join(f'{r.code} ({r.setting})' for r in found),
            env=notify_env)
        sys.exit(1)
    control = _control_state.control_root(before, env)
    exchange = _control_state.exchange_root(before, env)
    for directory in (control, exchange):
        try:
            directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        except OSError as exc:
            print(f'fleetd: cannot create a control-state directory '
                  f'({exc.strerror or exc}) — refusing to start.',
                  file=sys.stderr)
            sys.exit(1)
    # Made or found: it must now be fleetd's own, a real directory, with no
    # write bit for group or other.
    reason = _control_state.check_control_root(control)
    if reason is not None or not control.is_dir():
        print(f'fleetd: CONTROL_DIR_UNSAFE: the directory '
              f'{_control_state.CONTROL_SETTING} names cannot be used '
              f'({reason or "absent"}) — refusing to start.',
              file=sys.stderr)
        sys.exit(1)
    env['FLEET_STATE_DIR'] = str(control)
    return str(control)


def _line_buffer_stdio():
    """Force line-buffered stdout/stderr.

    fleetd is normally started with stdout/stderr redirected to a log file
    (`fleet-start.sh > fleetd.log 2>&1`), and a file-backed stream is
    block-buffered by default — `print()` calls sit in Python's internal
    buffer until it fills, so `fleetd.log` shows nothing but tracebacks
    (which happen to coincide with process exit, flushing everything at
    once) while the daemon is otherwise silently alive in between. `python3
    -u` fixes this from the outside; this makes the daemon correct
    regardless of how it is invoked.
    """
    try:
        sys.stdout.reconfigure(line_buffering=True)
        sys.stderr.reconfigure(line_buffering=True)
    except (AttributeError, ValueError, OSError):
        pass  # e.g. stdout already closed/redirected in a way reconfigure rejects


def listen_gate(value=None, environ=None):
    """Refuse to start on a `FLEETD_LISTEN` (or `--listen`) value that
    cannot be used (two-user-split P8). Unset: returns at once. fleetd
    never opens a TCP port in place of a socket that was asked for."""
    if value is None:
        value = (os.environ if environ is None else environ).get(
            _listen.SETTING)
    got = _listen.parse(value)
    if got.kind != _listen.BAD:
        return got
    print(f"fleetd: {_listen.SETTING} cannot be used: {got.code}: "
          f"{_listen.message(got.code)}. fleetd does not start.",
          file=sys.stderr)
    sys.exit(1)


# The options that take a value, as the next argument. There are no others
# but -h/--help.
VALUE_OPTIONS = ('--port', '--state-dir', '--pidfile', '--bind', '--listen')


def _refuse_arguments(why):
    print(f'fleetd: {why}. fleetd does not start.', file=sys.stderr)
    sys.exit(1)


def _read_arguments(args):
    """The value of each of `VALUE_OPTIONS` (None when not given). A command
    line this cannot read ends the start with one stderr line and exit 1:
    an option with no value after it, the `--name=value` form, an argument
    that is no option of fleetd, a port that is no whole number. So fleetd
    never starts on another port, folder or socket than the one named."""
    values = dict.fromkeys(VALUE_OPTIONS)
    i = 0
    while i < len(args):
        arg = args[i]
        if arg not in VALUE_OPTIONS:
            name = arg.split('=', 1)[0]
            if name in VALUE_OPTIONS:
                _refuse_arguments(f'{name} takes its value as the next '
                                  f'argument, not as {name}=VALUE')
            _refuse_arguments(f'{arg!r} is not an argument of fleetd')
        if i + 1 >= len(args) or args[i + 1].startswith('--'):
            _refuse_arguments(f'{arg} needs a value')
        value = args[i + 1]
        if arg == '--port':
            try:
                value = int(value)
            except ValueError:
                _refuse_arguments(f'--port needs a whole number, not '
                                  f'{value!r}')
        values[arg] = value
        i += 2
    return values


def main(deployment_file=None):
    """`deployment_file`: the deployment file to read (two-user-split P1);
    None means the fixed path `assurance.DEPLOYMENT_FILE`. Never read from
    the environment or the command line."""
    _line_buffer_stdio()
    args = sys.argv[1:]
    if any(arg in ('-h', '--help') for arg in args):
        _usage()
    values = _read_arguments(args)
    port = values['--port']
    state_dir = values['--state-dir']
    pidfile = values['--pidfile']
    bind = values['--bind']
    listen = values['--listen']

    listen_gate(listen)

    # Before the first helper: a two-user deployment narrows every helper's
    # environment, whatever FLEET_HELPER_ENV_MODE says (two-user-split P5).
    deployment = _assurance.load(deployment_file
                                 or _assurance.DEPLOYMENT_FILE)
    _helper.use_deployment(deployment)
    # And the scratch directory's named owner and group, before anything
    # resolves that directory (two-user-split P4). No file: nothing.
    _worker_dirs.use_deployment(deployment)
    script_root_gate()
    two_user_pipeline_gate()
    control_facts_gate(command=_control_facts_flag.own_command)
    state_dir = control_state_gate(state_dir)
    _run_startup_env_check(state_dir)
    _run_phase_dispatch_gate(state_dir)

    supervisor = Supervisor(
        state_dir=state_dir,
        pidfile=pidfile,
        port=port,
        bind=bind,
        listen=listen,
        deployment_file=deployment_file or _assurance.DEPLOYMENT_FILE,
    )
    supervisor.run_observe()
    # After the run loop's `finally` (lock released, health server down): a
    # supervisor that found itself behind the installed version asks for a
    # distinct exit code, so a service manager restarts it on that version
    # (installed-root-resolution; `version_drift.EXIT_CODE`, 75).
    code = getattr(supervisor, 'exit_code', 0)
    if isinstance(code, int) and not isinstance(code, bool) and code:
        sys.exit(code)


if __name__ == '__main__':
    main()
