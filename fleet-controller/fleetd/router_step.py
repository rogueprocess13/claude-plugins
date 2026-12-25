"""Router-step caller for fleetd (fleetd-shared-router-steps).

The manual router (`skills/ticket-auto/SKILL.md`) runs four deterministic
tails around its agent spawns through two scripts:
`ticket-auto-pipeline/lib/router-step.sh` (`post-spawn`, `inspector`,
`inspector-done`, `retro-check`) and `ticket-auto-pipeline/lib/prescan-run.sh`
(`gate`, `done`). This module lets fleetd call the same scripts instead of
keeping a Python port, for the reason `preamble.py` gave: a second
implementation would drift silently because both would look correct in
isolation. What lives here is the call, the result parse, and the
fail-closed/advisory mapping. No decision logic.

Gated by `FLEET_ROUTER_STEP_SHELL` (default `false`), read on every call so
unsetting it is a complete rollback (`enabled()`).

**Failure mapping (design.md decision 4).** A missing script, `OSError`, a
timeout, a non-zero exit or stdout without the step's result keys all come
back as a result with `ok=False` and a `detail`; nothing here raises to the
supervisor. Each caller turns `ok=False` into the value the replaced path
would have produced: retro-check reads as not needed, post-spawn leaves
`classify_phase` to its exit-code rung, inspector and prescan are skipped.
None of them synthesizes a pass.

**Timeouts (decision 5).** 30s for post-spawn, retro-check and
inspector-done, 60s for the inspector prelude, 180s for the prescan gate
(it runs `prescan-check.sh` per repo). `FLEET_ROUTER_STEP_TIMEOUT` (seconds)
overrides all of them. The child runs in its own session and a timeout
kills its whole process group, so a hung `git` under `prescan-check.sh`
cannot outlive the call.

**Working directory.** Both scripts write `./logs/<TID>-<phase>-agent.log`
captures relative to the current directory, exactly as `spawn_capture`
does on the manual path. The call runs from the directory that holds the
pipeline log's `logs/` directory, so the capture lands next to the log
`phase-result-parse.sh` and the inspector expect.

Stdlib only.
"""

import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
from collections import namedtuple
from pathlib import Path

from fleetd import helper as _helper
from fleetd import log_dir as _log_dir_mod
from fleetd import phase_dispatch
from fleetd import spawn_backend
from fleetd import worker_file

FLAG = 'FLEET_ROUTER_STEP_SHELL'
TIMEOUT_ENV = 'FLEET_ROUTER_STEP_TIMEOUT'

TIMEOUT_POST_SPAWN = 30
TIMEOUT_RETRO_CHECK = 30
TIMEOUT_INSPECTOR = 60
TIMEOUT_INSPECTOR_DONE = 30
TIMEOUT_PRESCAN_GATE = 180
TIMEOUT_PRESCAN_DONE = 30
# Four `gh` calls over the network; run outside the supervisor's lock.
TIMEOUT_PR_FEEDBACK = 90

# The three phases the router runs post-spawn and the inspector after.
INSPECTED_PHASES = frozenset({'IMPLEMENT', 'VERIFY', 'PR-REVIEW'})

INSPECTOR_SKIP = 'skip'


def enabled():
    """`FLEET_ROUTER_STEP_SHELL=true`, read per call (spec: rollback by unset)."""
    return os.environ.get('FLEET_ROUTER_STEP_SHELL', 'false') == 'true'


class RouterStepError(RuntimeError):
    """The script could not be run to completion (missing, OSError, timeout)."""


StepRun = namedtuple('StepRun', 'returncode stdout stderr')

RetroCheck = namedtuple('RetroCheck', 'needed reasons drift_detected ok detail')
RetroCheck.__doc__ = """`router-step.sh retro-check`'s answer.

Same first three fields as `phase_dispatch.RetroDecision`, so a caller reads
either one the same way. `ok=False` means the script failed; `needed` is then
False (retro is advisory, decision 4).
"""

PostSpawn = namedtuple('PostSpawn', 'ok completeness_status detail')
PostSpawn.__doc__ = """`router-step.sh post-spawn`'s answer.

completeness_status — `RETURN_COMPLETENESS_STATUS` for IMPLEMENT, '' for the
                      other phases (the script prints it only for IMPLEMENT).
"""

Inspector = namedtuple('Inspector', 'ok ready instructions_file detail')
Inspector.__doc__ = """`router-step.sh inspector`'s answer.

ready — `skip` (no verifier results: the script already wrote its own
        `META|phase-inspector` skip line) or the phase name, in which case
        `instructions_file` holds the guidance-extractor agent's
        instructions and the caller spawns it.
"""

PrescanGate = namedtuple('PrescanGate', 'ok repo slug status detail')
PrescanGate.__doc__ = """`prescan-run.sh gate`'s answer. `repo` empty: nothing to
spawn, go on to dispatch."""


def lib_dir_path(lib_dir=None):
    return Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()


def _timeout(default):
    raw = os.environ.get(TIMEOUT_ENV, '')
    try:
        value = int(raw)
    except ValueError:
        return default
    return value if value > 0 else default


_LOGS_MISMATCH_NOTED = set()


def _note_logs_mismatch(logs_dir):
    """Log once per pair when `logs_dir` is not the resolved log dir.

    state-root-anchor D6: the scripts write `./logs/<tid>-<phase>-agent.log`
    cwd-relative, so `project_dir_for`'s `logs` must be the anchored dir. On
    a host that passed fleetd's boot gate they agree; a difference is logged
    on stderr, never raised, so dispatch carries on as it did before.
    """
    try:
        resolved = _log_dir_mod.resolve_log_dir()
        if resolved is None or _log_dir_mod.same_dir(resolved, logs_dir):
            return
        key = (str(logs_dir), resolved)
        if key in _LOGS_MISMATCH_NOTED:
            return
        _LOGS_MISMATCH_NOTED.add(key)
        print(f'router_step: {logs_dir} differs from the resolved log dir '
              f'{resolved}; scripts run with cwd {Path(logs_dir).parent}',
              file=sys.stderr)
    except Exception:  # advisory only
        return


def project_dir_for(log_file):
    """The directory whose `./logs` holds `log_file`, else None (inherit cwd)."""
    if not log_file:
        return None
    parent = Path(log_file).parent
    if parent.name == 'logs':
        _note_logs_mismatch(parent)
        return str(parent.parent)
    return None


def run_group(argv, timeout, cwd=None, env=None):
    """Run `argv` in its own session and return a `StepRun`.

    `start_new_session=True` puts the child in its own process group; a
    timeout SIGKILLs that whole group and reaps the child, so nothing the
    script started is left behind. Raises `subprocess.TimeoutExpired` after
    that kill, and `OSError` when the child cannot be started. The one
    runner for every between-phase script fleetd calls (`_run` below,
    `orchestration.run_bash_item`, `orchestration.run_flow_trigger`).
    """
    proc = _helper.run_helper_group(
        _helper.id_for_argv(argv),
        lambda child_env: subprocess.Popen(
            argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            cwd=cwd, env=child_env, start_new_session=True),
        env)
    try:
        out, err = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        spawn_backend.kill_group(proc.pid, signal.SIGKILL)
        try:
            proc.communicate(timeout=5)
        except (subprocess.TimeoutExpired, OSError):
            pass
        raise
    return StepRun(proc.returncode, out or '', err or '')


def _run(argv, timeout, cwd=None, lib_dir=None):
    """Run one script call. Raises RouterStepError on anything but an exit.

    The child runs through `run_group`: its own process group, killed whole
    on a timeout.
    """
    env = _helper.environ_with({
        'CLAUDE_SKILLS_LIB': os.environ.get('CLAUDE_SKILLS_LIB',
                                            str(lib_dir_path(lib_dir))),
        'TICKET_RUN_TRIGGER': 'fleetd',
    })
    try:
        return run_group(argv, timeout, cwd=cwd, env=env)
    except OSError as exc:
        raise RouterStepError(f'could not run {argv[1]}: {exc}') from exc
    except subprocess.TimeoutExpired as exc:
        raise RouterStepError(
            f'{Path(argv[1]).name} {argv[2]} timed out after {timeout}s'
        ) from exc


def parse_assignments(text):
    """Parse the scripts' eval-safe `KEY=value` lines (`%q`-quoted values).

    The last assignment of a key wins, as it would under `eval`. A line whose
    value does not shell-split to one word is skipped.
    """
    fields = {}
    for line in (text or '').splitlines():
        key, sep, value = line.partition('=')
        if not sep or not key or not key.replace('_', '').isalnum():
            continue
        try:
            words = shlex.split(value)
        except ValueError:
            continue
        if len(words) > 1:
            continue
        fields[key] = words[0] if words else ''
    return fields


def _warn(detail):
    print(f'fleetd[{os.getpid()}]: router-step: {detail}', file=sys.stderr)


def _call(script_name, args, timeout, required_keys, cwd=None, lib_dir=None):
    """Run a script and return `(fields, None)` or `(None, failure detail)`."""
    script = lib_dir_path(lib_dir) / script_name
    if not script.is_file():
        return None, f'{script_name} not found at {script}'
    try:
        run = _run(['bash', str(script), *args], timeout, cwd=cwd,
                   lib_dir=lib_dir)
    except RouterStepError as exc:
        return None, str(exc)
    if run.returncode != 0:
        tail = (run.stderr.strip().splitlines() or [''])[-1]
        return None, (f'{script_name} {args[0]} exited {run.returncode}'
                      + (f': {tail}' if tail else ''))
    fields = parse_assignments(run.stdout)
    missing = [k for k in required_keys if k not in fields]
    if missing:
        return None, (f'{script_name} {args[0]} printed no '
                      f'{", ".join(missing)} (unparseable output)')
    return fields, None


def _with_return_file(tid, text, fn):
    """Write `text` to a private temp file, call `fn(path)`, then delete it."""
    with tempfile.NamedTemporaryFile('w', prefix=f'fleetd-return-{tid}-',
                                     suffix='.txt', delete=False) as fh:
        fh.write(text or '')
        path = fh.name
    try:
        return fn(path)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


# ── retro-check ─────────────────────────────────────────────────────────────

def retro_check(log_file, hb_log_file='', lib_dir=None, timeout=None):
    """STEP_6's five-condition retro trigger, from `router-step.sh retro-check`.

    Passes `--no-drift-log`: the `META|drift|warn` write stays with the
    caller (the supervisor's evaluator/actor split), as it did for
    `phase_dispatch.needs_retro`.
    """
    args = ['retro-check', '--log-file', str(log_file or ''), '--no-drift-log']
    if hb_log_file:
        args += ['--hb-log-file', str(hb_log_file)]
    fields, failure = _call(
        'router-step.sh', args,
        timeout or _timeout(TIMEOUT_RETRO_CHECK),
        ('NEEDS_RETRO', 'DRIFT', 'RETRO_REASONS'), lib_dir=lib_dir)
    if failure:
        _warn(f'retro-check failed, treating retro as not needed: {failure}')
        return RetroCheck(False, (), False, False, failure)
    reasons = tuple(r for r in fields['RETRO_REASONS'].split(',') if r)
    return RetroCheck(fields['NEEDS_RETRO'] == 'true', reasons,
                      fields['DRIFT'] == 'true', True, '')


# ── pr-feedback-check ───────────────────────────────────────────────────────

PR_FEEDBACK_ROUTES = ('STEP_5', 'STEP_6')
# The answer of a pipeline from before a person's comment became a notice
# only: read as `STEP_5` with a notice that names no pull request. It is
# never a route, so no version of the script makes fleetd start an agent
# because a person commented.
PR_FEEDBACK_LEGACY_COMMENT = 'STEP_5_5'
# What a notice names when the script named no pull request.
PR_COMMENT_UNNAMED = 'unnamed'
_NOTICE_WHERE_RE = re.compile(
    r'^(?:[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*)?#[0-9]+$')

PrFeedback = namedtuple('PrFeedback', 'ok next detail notice',
                        defaults=('',))
PrFeedback.__doc__ = """`router-step.sh pr-feedback-check`'s answer.

next   — `STEP_6` (the pull request is closed without a merge) or `STEP_5`.
         `ok=False` means the script gave no answer (not there, an older
         script with no such subcommand, a timeout): `next` is then '' and
         is never a route.
notice — '' or the pull requests a person commented on after the review
         passed, as the script's `NOTICE=` line names them (`owner/repo#n`
         or `#n`, comma-separated; `unnamed` when it named none). Only on
         the call that wrote the script's notice line. A notice is told to a
         person and changes nothing: the route is `next`, as with no comment.
"""


def pr_comment_notice(fields):
    """The `notice` of an answer: the well-formed names of the script's
    `NOTICE=` value, `unnamed` when it has a value and none is well formed,
    or when an older script answered `NEXT=STEP_5_5`; else ''. Pure."""
    raw = str(fields.get('NOTICE', '') or '')
    names = [n for n in (part.strip() for part in raw.split(','))
             if _NOTICE_WHERE_RE.match(n)]
    if names:
        return ','.join(names[:8])
    if raw.strip() or fields.get('NEXT', '') == PR_FEEDBACK_LEGACY_COMMENT:
        return PR_COMMENT_UNNAMED
    return ''


def pr_feedback_check(tid, log_file, env, cwd=None, lib_dir=None,
                      timeout=None):
    """Ask `router-step.sh pr-feedback-check <tid> --log-file F` where a
    passed PR review goes (phase-dispatch-complete, design D10).

    `env` is the caller's explicit environment (`orchestration._item_env`):
    this call is given the GitHub credentials and nothing of fleetd's own
    environment beyond what that names. The script owns the check and its
    fallback: a failed `gh` call is `NEXT=STEP_5` plus its own warn line.
    """
    script = lib_dir_path(lib_dir) / 'router-step.sh'
    if not script.is_file():
        return PrFeedback(False, '', f'router-step.sh not found at {script}')
    env = dict(env or {})
    env.setdefault('CLAUDE_SKILLS_LIB', str(lib_dir_path(lib_dir)))
    env['TICKET_RUN_TRIGGER'] = 'fleetd'
    bound = timeout or _timeout(TIMEOUT_PR_FEEDBACK)
    try:
        run = run_group(['bash', str(script), 'pr-feedback-check', str(tid),
                         '--log-file', str(log_file or '')], bound, cwd=cwd,
                        env=env)
    except OSError as exc:
        return PrFeedback(False, '', f'could not run router-step.sh: {exc}')
    except subprocess.TimeoutExpired:
        return PrFeedback(
            False, '', f'router-step.sh pr-feedback-check timed out after '
                       f'{bound}s')
    fields = parse_assignments(run.stdout)
    nxt = fields.get('NEXT', '')
    notice = pr_comment_notice(fields) if run.returncode == 0 else ''
    if nxt == PR_FEEDBACK_LEGACY_COMMENT:
        nxt = 'STEP_5'
    if run.returncode == 0 and nxt == 'UNAVAILABLE':
        # FLEET_CONTROL_FACTS on (control-recorded-facts slice 5): the pull
        # request is not in fleetd's verified set, so it was not read. Never
        # a route; the caller falls back as for a check that timed out.
        return PrFeedback(False, '', 'PR_UNVERIFIED: '
                          + (fields.get('REASON', '') or 'not verified'))
    if run.returncode == 0 and nxt == 'REFUSED':
        # Two Linux users: whether a person commented is not known, so
        # this is no route: the ticket stops with the item open, and it runs
        # again at the next dispatch (two-user-split P3c).
        return PrFeedback(False, '', 'the pipeline log is not a file control '
                          'reads')
    if run.returncode != 0 or nxt not in PR_FEEDBACK_ROUTES:
        tail = (run.stderr.strip().splitlines() or [''])[-1]
        return PrFeedback(
            False, '', f'router-step.sh pr-feedback-check exited '
                       f'{run.returncode} with no NEXT'
                       + (f': {tail}' if tail else ''))
    return PrFeedback(True, nxt, '', notice)


# ── plan review (STEP_2_2) ──────────────────────────────────────────────────
#
# The router's independent plan review (GitHub #667), run through the script
# the manual router runs: `plan-review.sh prepare|done|revise`
# (phase-dispatch-complete, design D8). No decision is made here: each
# wrapper runs one subcommand with the caller's explicit environment and
# reads the script's own `KEY=value` output. `ok=False` means the script gave
# no answer; a caller must never read that as a passed review.

TIMEOUT_PLAN_REVIEW = 60

PLAN_REVIEW_SCRIPT = 'plan-review.sh'
PLAN_REVIEW_SPAWN = 'spawn'
PLAN_REVIEW_SKIP = 'skip'
PLAN_REVIEW_DECISIONS = ('advance', 'retry', 'exhausted', 'invalid')
PLAN_REVIEW_STATES = ('off', 'review', 'revise', 'resolved', 'stopped')

PlanReviewPrepare = namedtuple(
    'PlanReviewPrepare',
    'ok ready round instructions_file result_file detail unavailable')
PlanReviewPrepare.__doc__ = """`plan-review.sh prepare`'s answer.

ready — `spawn` (run the reviewer with the contents of `instructions_file`)
        or `skip` (a simple ticket, no plan, or already reviewed: the script
        wrote its own skip line and the gate comes next).
unavailable — the script is not there (older synced scripts).
"""

PlanReviewDone = namedtuple(
    'PlanReviewDone',
    'ok verdict decision round blockers findings detail unavailable')
PlanReviewDone.__doc__ = """`plan-review.sh done`'s answer.

decision — `advance`, `retry`, `exhausted` or `invalid`, the script's
           `PLAN_REVIEW_DECISION`; '' when `ok=False`. The script wrote the
           verdict records, any gate-stop and the bracket's terminal line.
"""

PlanReviewRevise = namedtuple(
    'PlanReviewRevise', 'ok instructions_file round detail unavailable')
PlanReviewRevise.__doc__ = """`plan-review.sh revise`'s answer: the file whose
contents are the instructions of the EXEC re-run."""


def plan_review_out_path(tid, log_file, name):
    """`<log dir>/<tid>-<name>`: where the manual router's cwd-relative
    `./logs/<tid>-<name>` default lands, given as an absolute path."""
    return str(Path(log_file).parent / f'{tid}-{name}')


def _plan_review_call(sub, tid, log_file, env, extra, required, lib_dir,
                      timeout):
    """Run `plan-review.sh <sub>` with the explicit `env`. Returns
    `(fields, failure, unavailable)`."""
    script = lib_dir_path(lib_dir) / PLAN_REVIEW_SCRIPT
    if not script.is_file():
        return None, f'{PLAN_REVIEW_SCRIPT} not found at {script}', True
    env = dict(env or {})
    env.setdefault('CLAUDE_SKILLS_LIB', str(lib_dir_path(lib_dir)))
    env['TICKET_RUN_TRIGGER'] = 'fleetd'
    bound = timeout or _timeout(TIMEOUT_PLAN_REVIEW)
    argv = ['bash', str(script), sub, str(tid), '--log-file',
            str(log_file or ''), *extra]
    try:
        run = run_group(argv, bound, cwd=project_dir_for(log_file), env=env)
    except OSError as exc:
        return None, f'could not run {PLAN_REVIEW_SCRIPT}: {exc}', False
    except subprocess.TimeoutExpired:
        return None, f'{PLAN_REVIEW_SCRIPT} {sub} timed out after {bound}s', \
            False
    if run.returncode != 0:
        tail = (run.stderr.strip().splitlines() or [''])[-1]
        return None, (f'{PLAN_REVIEW_SCRIPT} {sub} exited {run.returncode}'
                      + (f': {tail}' if tail else '')), False
    fields = parse_assignments(run.stdout)
    missing = [k for k in required if not fields.get(k)]
    if missing:
        return None, (f'{PLAN_REVIEW_SCRIPT} {sub} printed no '
                      f'{", ".join(missing)}'), False
    return fields, None, False


def _plan_review_dirs(ticket_dir, repos_root):
    extra = []
    if ticket_dir:
        extra += ['--ticket-dir', str(ticket_dir)]
    if repos_root:
        extra += ['--repos-root', str(repos_root)]
    return extra


def plan_review_prepare(tid, log_file, env, ticket_dir='', repos_root='',
                        lib_dir=None, timeout=None):
    """`plan-review.sh prepare`: whether the reviewer runs, and on what."""
    extra = _plan_review_dirs(ticket_dir, repos_root) + [
        '--out', plan_review_out_path(tid, log_file,
                                      'plan-review-instructions.txt')]
    fields, failure, unavailable = _plan_review_call(
        'prepare', tid, log_file, env, extra, ('PLAN_REVIEW_READY',),
        lib_dir, timeout)
    if failure:
        return PlanReviewPrepare(False, '', 0, '', '', failure, unavailable)
    ready = fields['PLAN_REVIEW_READY']
    if ready == PLAN_REVIEW_SKIP:
        return PlanReviewPrepare(True, PLAN_REVIEW_SKIP, 0, '', '', '', False)
    instructions = fields.get('PLAN_REVIEW_INSTRUCTIONS_FILE', '')
    if ready != PLAN_REVIEW_SPAWN or not instructions:
        return PlanReviewPrepare(
            False, '', 0, '', '',
            f'{PLAN_REVIEW_SCRIPT} prepare: PLAN_REVIEW_READY={ready!r} '
            f'with no usable instructions file', False)
    return PlanReviewPrepare(
        True, PLAN_REVIEW_SPAWN, _int(fields.get('PLAN_REVIEW_ROUND')),
        instructions, fields.get('PLAN_REVIEW_RESULT_FILE', ''), '', False)


def plan_review_done(tid, log_file, return_text, env, ticket_dir='',
                     lib_dir=None, timeout=None):
    """`plan-review.sh done --return-file F`: capture the reviewer's return,
    judge `plan-review.md`, write the verdict records and close the bracket.
    Runs before any classification of the reviewer's exit."""

    def _go(return_file):
        extra = _plan_review_dirs(ticket_dir, '') + [
            '--return-file', return_file]
        return _plan_review_call(
            'done', tid, log_file, env, extra, ('PLAN_REVIEW_DECISION',),
            lib_dir, timeout)

    fields, failure, unavailable = _with_return_file(tid, return_text, _go)
    if not failure and fields['PLAN_REVIEW_DECISION'] not in \
            PLAN_REVIEW_DECISIONS:
        failure = (f'{PLAN_REVIEW_SCRIPT} done: unknown decision '
                   f'{fields["PLAN_REVIEW_DECISION"]!r}')
    if failure:
        return PlanReviewDone(False, '', '', 0, 0, 0, failure, unavailable)
    return PlanReviewDone(
        True, fields.get('PLAN_REVIEW_VERDICT', ''),
        fields['PLAN_REVIEW_DECISION'],
        _int(fields.get('PLAN_REVIEW_ROUND')),
        _int(fields.get('PLAN_REVIEW_BLOCKERS')),
        _int(fields.get('PLAN_REVIEW_FINDINGS')), '', False)


def plan_review_revise(tid, log_file, env, ticket_dir='', lib_dir=None,
                       timeout=None):
    """`plan-review.sh revise`: the instructions of the EXEC re-run that
    answers a BLOCKED review."""
    extra = _plan_review_dirs(ticket_dir, '') + [
        '--out', plan_review_out_path(tid, log_file,
                                      'plan-revise-instructions.txt')]
    fields, failure, unavailable = _plan_review_call(
        'revise', tid, log_file, env, extra,
        ('PLAN_REVISE_INSTRUCTIONS_FILE',), lib_dir, timeout)
    if failure:
        return PlanReviewRevise(False, '', 0, failure, unavailable)
    return PlanReviewRevise(
        True, fields['PLAN_REVISE_INSTRUCTIONS_FILE'],
        _int(fields.get('PLAN_REVISE_ROUND')), '', False)


def plan_review_state(log_file, env, lib_dir=None, timeout=None):
    """`plan-review.sh state <log>`: `off`, `review`, `revise`, `resolved`
    or `stopped`; '' when the script gave no answer."""
    script = lib_dir_path(lib_dir) / PLAN_REVIEW_SCRIPT
    if not script.is_file() or not log_file:
        return ''
    env = dict(env or {})
    env.setdefault('CLAUDE_SKILLS_LIB', str(lib_dir_path(lib_dir)))
    try:
        run = run_group(['bash', str(script), 'state', str(log_file)],
                        timeout or _timeout(TIMEOUT_PLAN_REVIEW),
                        cwd=project_dir_for(log_file), env=env)
    except (OSError, subprocess.TimeoutExpired):
        return ''
    word = run.stdout.strip()
    if run.returncode != 0 or word not in PLAN_REVIEW_STATES:
        return ''
    return word


TIMEOUT_GITNEXUS_REFRESH = 60
GITNEXUS_REFRESH_SCRIPT = 'gitnexus-refresh.sh'


def gitnexus_refresh(tid, log_file, env, lib_dir=None, timeout=None):
    """Start the GitNexus refresh the manual router starts after the last
    maintenance sub-step: `gitnexus-refresh.sh <tid> <log>`. Returns
    `(ok, detail)` and never raises. The script reaches the network (`gh`,
    `git fetch`), so the caller holds no lock; `env` is the whole
    environment of the call."""
    script = lib_dir_path(lib_dir) / GITNEXUS_REFRESH_SCRIPT
    if not script.is_file():
        return False, f'{GITNEXUS_REFRESH_SCRIPT} not found'
    env = dict(env or {})
    env.setdefault('CLAUDE_SKILLS_LIB', str(lib_dir_path(lib_dir)))
    try:
        run = run_group(['bash', str(script), str(tid), str(log_file)],
                        timeout or _timeout(TIMEOUT_GITNEXUS_REFRESH),
                        cwd=project_dir_for(log_file), env=env)
    except subprocess.TimeoutExpired:
        return False, 'timed out'
    except OSError as exc:
        return False, type(exc).__name__
    if run.returncode != 0:
        return False, f'exit {run.returncode}'
    return True, ''


def read_instructions(path, cwd=None, limit=16384):
    """The text of an instructions file a script named, or '' when it cannot
    be read. A relative path is read against `cwd`."""
    if not path:
        return ''
    target = Path(path)
    if not target.is_absolute() and cwd:
        target = Path(cwd) / target
    if worker_file.zones_active():
        # The file lies in the log directory, where a worker can put a link
        # at its name; its text goes into a worker's prompt.
        got = worker_file.report_read('instructions read', target,
                                      worker_file.read_text_path(target))
        return (got.data or '')[:limit].strip() if got.ok else ''
    try:
        return target.read_text(errors='replace')[:limit].strip()
    except OSError:
        return ''


def _int(value):
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


# ── post-spawn ──────────────────────────────────────────────────────────────

def post_spawn(phase, tid, log_file, return_text, attempt=None,
               ticket_dir='', repos_root='', lib_dir=None, timeout=None):
    """Capture, phase-result parse, verdict recompute and completeness check.

    The same tail the router runs before `spawn_agent_post`. Every part is
    advisory inside the script; this only reports whether the script ran.
    """
    phase = (phase or '').upper()

    def _go(result_file):
        args = ['post-spawn', phase, str(tid), '--log-file', str(log_file),
                '--result-file', result_file]
        if attempt is not None:
            args += ['--attempt', str(attempt)]
        if ticket_dir:
            args += ['--ticket-dir', str(ticket_dir)]
        if repos_root:
            args += ['--repos-root', str(repos_root)]
        required = ('RETURN_COMPLETENESS_STATUS',) if phase == 'IMPLEMENT' else ()
        return _call('router-step.sh', args,
                     timeout or _timeout(TIMEOUT_POST_SPAWN), required,
                     cwd=project_dir_for(log_file), lib_dir=lib_dir)

    fields, failure = _with_return_file(tid, return_text, _go)
    if failure:
        _warn(f'post-spawn {phase} failed for {tid}: {failure}')
        return PostSpawn(False, '', failure)
    return PostSpawn(True, fields.get('RETURN_COMPLETENESS_STATUS', ''), '')


# ── playwright scrub ────────────────────────────────────────────────────────

TIMEOUT_PLAYWRIGHT_SCRUB = 30

PlaywrightScrub = namedtuple('PlaywrightScrub', 'ok logged detail')
PlaywrightScrub.__doc__ = """`playwright-scrub.sh`'s run, outside post-spawn.

ok     — the script ran to an exit (any exit code, as `|| true` allows).
logged — a `META|playwright-scrub|info|` line was written.
"""


def playwright_scrub(log_file, lib_dir=None, timeout=None):
    """Step 2b of `router-step.sh post-spawn VERIFY`, on its own (#819).

    For a VERIFY reap whose post-spawn did not run (flag off) or did not
    finish (`ok=False`), so the typed test password in `./.playwright-mcp`
    snapshots is redacted either way. Mirrors the shell step exactly:

    * same cwd (`project_dir_for(log_file)`) and environment, so the
      script's own `./.playwright-mcp` and `$REPOS_ROOT/.playwright-mcp`
      resolve to the same directories;
    * stderr is discarded (`2>/dev/null`) and never echoed;
    * any exit code is accepted (`|| true`): the captured stdout, trailing
      newlines stripped, decides;
    * empty output or output ending in ` redacted=0` logs nothing, anything
      else logs `META|playwright-scrub|info|<output minus PLAYWRIGHT_SCRUB >`
      through the same `plog.sh` call.

    Never raises; a missing script, OSError or timeout returns `ok=False`.
    """
    lib = lib_dir_path(lib_dir)
    script = lib / 'playwright-scrub.sh'
    if not script.is_file():
        return PlaywrightScrub(False, False,
                               f'playwright-scrub.sh not found at {script}')
    cwd = project_dir_for(log_file)
    try:
        run = _run(['bash', str(script)],
                   timeout or _timeout(TIMEOUT_PLAYWRIGHT_SCRUB), cwd=cwd,
                   lib_dir=lib_dir)
    except RouterStepError as exc:
        return PlaywrightScrub(False, False, str(exc))
    out = run.stdout.rstrip('\n')
    if not out or out.endswith(' redacted=0'):
        return PlaywrightScrub(True, False, '')
    msg = out[len('PLAYWRIGHT_SCRUB '):] if out.startswith(
        'PLAYWRIGHT_SCRUB ') else out
    plog = lib / 'plog.sh'
    try:
        _run(['bash', str(plog), '--log-file', str(log_file or ''), 'META',
              'playwright-scrub', 'info', msg],
             timeout or _timeout(TIMEOUT_PLAYWRIGHT_SCRUB), cwd=cwd,
             lib_dir=lib_dir)
    except RouterStepError as exc:
        return PlaywrightScrub(True, False, str(exc))
    return PlaywrightScrub(True, True, '')


# ── inspector ───────────────────────────────────────────────────────────────

def inspector(phase, tid, log_file, hb_log_file='', out=None, lib_dir=None,
              timeout=None):
    """RLVR Phase 1 inspector prelude (`router-step.sh inspector`)."""
    phase = (phase or '').upper()
    args = ['inspector', phase, str(tid), '--log-file', str(log_file)]
    if hb_log_file:
        args += ['--hb-log-file', str(hb_log_file)]
    if out:
        args += ['--out', str(out)]
    fields, failure = _call(
        'router-step.sh', args, timeout or _timeout(TIMEOUT_INSPECTOR),
        ('PHASE_INSPECTOR_READY',), cwd=project_dir_for(log_file),
        lib_dir=lib_dir)
    if failure:
        _warn(f'inspector {phase} failed for {tid} (advisory, skipped): '
              f'{failure}')
        return Inspector(False, INSPECTOR_SKIP, '', failure)
    ready = fields['PHASE_INSPECTOR_READY'] or INSPECTOR_SKIP
    instructions = fields.get('INSPECTOR_INSTRUCTIONS_FILE', '')
    if ready != INSPECTOR_SKIP and instructions:
        cwd = project_dir_for(log_file)
        path = Path(instructions)
        if not path.is_absolute() and cwd:
            path = Path(cwd) / path
        instructions = str(path)
    if ready != INSPECTOR_SKIP and not instructions:
        return Inspector(False, INSPECTOR_SKIP, '',
                         'inspector ready but printed no instructions file')
    return Inspector(True, ready, instructions, '')


def inspector_done(phase, tid, log_file, return_text, lib_dir=None,
                   timeout=None):
    """`router-step.sh inspector-done`: capture the inspector's return and
    close its bracket. Returns True when the script ran."""
    phase = (phase or '').upper()

    def _go(result_file):
        return _call('router-step.sh',
                     ['inspector-done', phase, str(tid),
                      '--result-file', result_file,
                      '--log-file', str(log_file)],
                     timeout or _timeout(TIMEOUT_INSPECTOR_DONE), (),
                     cwd=project_dir_for(log_file), lib_dir=lib_dir)

    _fields, failure = _with_return_file(tid, return_text, _go)
    if failure:
        _warn(f'inspector-done {phase} failed for {tid}: {failure}')
        return False
    return True


# ── prescan ─────────────────────────────────────────────────────────────────

def prescan_gate(log_file, repos_root, branch='', resume_step='', after='',
                 lib_dir=None, timeout=None):
    """`prescan-run.sh gate`: the next stale repo to refresh, if any."""
    args = ['gate', '--log-file', str(log_file),
            '--repos-root', str(repos_root or '')]
    if branch:
        args += ['--branch', str(branch)]
    if resume_step:
        args += ['--resume-step', str(resume_step)]
    if after:
        args += ['--after', str(after)]
    fields, failure = _call(
        'prescan-run.sh', args, timeout or _timeout(TIMEOUT_PRESCAN_GATE),
        ('PRESCAN_REPO', 'PRESCAN_SLUG', 'PRESCAN_STATUS'),
        cwd=project_dir_for(log_file), lib_dir=lib_dir)
    if failure:
        _warn(f'prescan gate failed (advisory, skipped): {failure}')
        return PrescanGate(False, '', '', '', failure)
    return PrescanGate(True, fields['PRESCAN_REPO'], fields['PRESCAN_SLUG'],
                       fields['PRESCAN_STATUS'], '')


def prescan_done(tid, slug, status, log_file, return_text, lib_dir=None,
                 timeout=None):
    """`prescan-run.sh done`: capture the prescan agent's return and write
    its done/fail terminal. Returns True when the script ran."""

    def _go(result_file):
        return _call('prescan-run.sh',
                     ['done', str(tid), '--slug', str(slug),
                      '--status', str(status), '--log-file', str(log_file),
                      '--result-file', result_file],
                     timeout or _timeout(TIMEOUT_PRESCAN_DONE), (),
                     cwd=project_dir_for(log_file), lib_dir=lib_dir)

    _fields, failure = _with_return_file(tid, return_text, _go)
    if failure:
        _warn(f'prescan done failed for {tid}: {failure}')
        return False
    return True


# ── Auxiliary spawns (inspector, prescan) ───────────────────────────────────
#
# The router spawns the guidance-extractor and ticket-prescan agents itself;
# under fleetd the dispatch loop owns spawning, so these build a
# `PhaseSpawn` the supervisor forks exactly like a table row's.

INSPECTOR_STEP_ID = 'INSPECTOR'
PRESCAN_STEP_ID = 'PRESCAN'


def build_inspector_spawn(tid, phase, instructions, log_file, hb_log_file='',
                          env_file=''):
    """The guidance-extractor spawn the router's `### Phase inspector`
    section describes (`--from-auto --mode extract`, instructions verbatim)."""
    phase = (phase or '').upper()
    step = f'phase-inspector-{phase.lower()}'
    skill = '/ticket-auto-pipeline:guidance-extractor'
    env = {
        phase_dispatch.PIPELINE_LOG_ENV: str(log_file or ''),
        'HB_LOG_FILE': str(hb_log_file or ''),
        'HUSKY': '0',
        'FLEET_TICKET_ID': str(tid),
        'FLEET_PHASE': phase,
        'FLEET_STEP': step,
        'FLEET_DISPATCH_STEP_ID': INSPECTOR_STEP_ID,
    }
    if env_file:
        env['FLEET_TICKET_ENV_FILE'] = str(env_file)
    prompt = f'{skill} {tid} --from-auto --mode extract'
    if instructions:
        prompt = f'{prompt}. {instructions}'
    return phase_dispatch.PhaseSpawn(
        step_id=INSPECTOR_STEP_ID, step=step, phase=phase, skill=skill,
        prompt=prompt, env=env, attempt=None, loop_bearing=False,
        next_phase=phase,
        agent='ticket-auto-pipeline:guidance-extractor-agent',
    )


def build_prescan_spawn(tid, repo, slug, status, log_file, hb_log_file='',
                        env_file=''):
    """The ticket-prescan-agent spawn of the router's prescan gate, with the
    same instructions line."""
    skill = '/ticket-auto-pipeline:ticket-prescan'
    env = {
        phase_dispatch.PIPELINE_LOG_ENV: str(log_file or ''),
        'HB_LOG_FILE': str(hb_log_file or ''),
        'HUSKY': '0',
        'FLEET_TICKET_ID': str(tid),
        'FLEET_PHASE': 'MAINTENANCE',
        'FLEET_STEP': 'prescan',
        'FLEET_DISPATCH_STEP_ID': PRESCAN_STEP_ID,
    }
    if env_file:
        env['FLEET_TICKET_ENV_FILE'] = str(env_file)
    prompt = (f'{skill} --from-auto. Run {skill} --from-auto on {repo}. '
              f'Repo slug: {slug}. Cadence: {status}.')
    return phase_dispatch.PhaseSpawn(
        step_id=PRESCAN_STEP_ID, step='prescan', phase='MAINTENANCE',
        skill=skill, prompt=prompt, env=env, attempt=None,
        loop_bearing=False, next_phase='APPRAISE',
        agent='ticket-auto-pipeline:ticket-prescan-agent',
    )
