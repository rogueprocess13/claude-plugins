"""Non-agent orchestration steps for fleetd (design.md D20, task 4.11).

Between two agent spawns the router runs a dozen things that are not agents:
`return-completeness-check.sh`, `outcome-label-check.sh`,
`planned-feedback-write.sh`, three advisory inspector spawns, a `flow.sh`
trigger, the auto-merge check, worktree release and the exit finalizer. Every
one of them has an effect something downstream depends on — a Linear state, a
label the auto-merge check reads, a `META` line a detector greps — and none of
them had an owner on the automated path.

**They are declared in `dispatch-table.json`, not enumerated here.** Each step
already carries `pre_dispatch` and `post_dispatch` arrays naming its
orchestration by `kind`. This module is the executor for those arrays, and
deliberately holds no list of its own: a second list would be the dual
authority D3 removed from the dispatch table itself, and the drift would be
invisible — the table would say a step runs `outcome-label-check.sh` while the
supervisor quietly did not.

So adding an orchestration step is a table edit, and a `kind` this module does
not implement is a loud `unsupported` result rather than a silent skip.

**What is deliberately not here.** Task 4.11 listed five `flow.sh` triggers;
only two are the router's. `implement-complete` is fired by the router
(`SKILL.md` STEP_4, via `flow-run.sh`) and `appraise-start` before the first
spawn. The other
three — `human-approve`, `pr-review-pass-done`/`-uat`, `uat-pass` — are fired
by the phase skill that earns them (`gate-check.sh`, `ticket-pr-review`,
`ticket-verify`), as is `ensure_worktree` (`ticket-implement`). Those travel
inside the phase subprocess and need no owner in the dispatch layer; giving
them one would mean two parties triggering one transition.

**Advisory failures are recorded, never fatal.** The inspectors, the
phase-result parse and the planner-feedback writer are observations. A failed
observation that halted a ticket would make the pipeline less reliable for
having been instrumented.

Stdlib only.
"""

import os
import re
import sys
import subprocess
import time
from collections import namedtuple
from pathlib import Path

from fleetd import phase_dispatch
from fleetd import router_step as _router_step

# What an item's failure means. `blocking` is the table's own word for it.
FAIL_STOP = 'gate_stop'
FAIL_CONTINUE = 'log_and_continue'
FAIL_WARN = 'warn-only'

# Result statuses.
OK = 'ok'
FAILED = 'failed'
SKIPPED = 'skipped'
UNSUPPORTED = 'unsupported'
# The script entry is not there (older synced scripts). Always stops the
# step; see GATE_STOP_ROUTER_STEP_UNAVAILABLE.
UNAVAILABLE = 'unavailable'

# Who executes a declared item under phase dispatch: the item's `fleetd`
# field in dispatch-table.json (phase-dispatch-complete, design D1).
#   run          fleetd executes it through this module.
#   post-spawn   the router-step tail does (`router-step.sh post-spawn` and
#                `inspector`), called by the supervisor's reap path.
#   in-phase     the phase skill does it inside the worker.
#   spawn        fleetd's spawn construction does it (`build_phase_spawn`).
#   router-only  only the manual router does it; needs `fleetd_reason` and
#                `fleetd_takeover` (the later slice or phase that takes it).
EXEC_RUN = 'run'
EXEC_POST_SPAWN = 'post-spawn'
EXEC_IN_PHASE = 'in-phase'
EXEC_SPAWN = 'spawn'
EXEC_ROUTER_ONLY = 'router-only'
FLEETD_EXECUTORS = frozenset({EXEC_RUN, EXEC_POST_SPAWN, EXEC_IN_PHASE,
                              EXEC_SPAWN, EXEC_ROUTER_ONLY})


def item_executor(item):
    """The item's declared executor, or '' when the table names none."""
    return str(item.get('fleetd') or '')


StepResult = namedtuple('StepResult', 'kind status detail blocking exit_code')
StepResult.__doc__ = """The outcome of one declared orchestration item.

blocking — whether a `failed` status should stop the pipeline. Read from the
           table's own `on_failure`/`blocking`/`enforcement` fields rather
           than decided here, so the escalation policy lives beside the step
           it governs.
"""


def _is_blocking(item):
    """Whether a failure of this item stops the pipeline.

    Three different table fields express the same idea, because they were
    added at different times for different steps. Reading all three here
    keeps that history out of every call site.
    """
    if item.get('blocking') is False:
        return False
    if item.get('enforcement') in (FAIL_WARN, 'warn-only'):
        return False
    on_failure = item.get('on_failure')
    if on_failure in (FAIL_CONTINUE, 'warn-continue'):
        return False
    if on_failure == FAIL_STOP:
        return True
    # Unstated. A bash check between phases exists to gate something; the
    # advisory ones say so explicitly, so silence means blocking.
    return item.get('kind') == 'bash'


def orchestration_items(table, step_id, when):
    """The declared items for one step, in table order.

    `when` is 'pre_dispatch' or 'post_dispatch'. Order is significant and is
    the table's: `outcome-label-check.sh` must run before the auto-merge check
    that reads the label it writes, and before `implement-complete`.
    """
    try:
        step = table.get(step_id)
    except phase_dispatch.DispatchTableError:
        return []
    return list(step.get(when) or [])


# A script entry fleetd called is not there: the synced router scripts are
# older than this fleetd (phase-dispatch-complete, design D14). Never read as
# a route; the step ends in this gate-stop.
GATE_STOP_ROUTER_STEP_UNAVAILABLE = 'ROUTER_STEP_UNAVAILABLE'

# A blocking post-dispatch item failed where no phase result is at hand to
# turn into a step failure (after the inspector, or when fleetd starts
# again). The pending record stays open; the item runs again when the
# ticket is next dispatched.
GATE_STOP_POST_DISPATCH_BLOCKED = 'POST_DISPATCH_BLOCKED'

_PLACEHOLDER_RE = re.compile(r'\{([A-Za-z_][A-Za-z0-9_]*)\}')
_USAGE_RE = re.compile(
    r'^\s*(usage:|.*\bunknown (sub)?command\b|.*\bunknown (argument|option)\b)',
    re.I | re.M)

# What a between-phase script may read from fleetd's own environment, by
# name. Everything else comes from `ctx`. `FLEET_GENERATION` and
# `FLEET_WORKER_PID` are never passed on: fleetd is not a worker, and the
# generation a script is fenced on is the reaped worker's, from `ctx`.
_ENV_PASS = (
    'PATH', 'HOME', 'USER', 'LOGNAME', 'SHELL', 'LANG', 'LC_ALL', 'TZ',
    'TMPDIR', 'XDG_RUNTIME_DIR',
    'CLAUDE_SKILLS_LIB', 'REPOS_ROOT', 'STATE_ROOT_STRICT',
    'LINEAR_API_KEY', 'LINEAR_TEAM_ID',
    'GITHUB_PERSONAL_ACCESS_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN',
)
_ENV_PASS_PREFIXES = ('FLEET_', 'TICKET_')
_ENV_NEVER = frozenset({'FLEET_GENERATION', 'FLEET_WORKER_PID',
                        'FLEET_WORKER_START_TICKS'})
_ENV_CTX_KEYS = ('LOG_FILE', 'HB_LOG_FILE', 'CLAUDE_LOG_FILE', 'TICKET_DIR',
                 'REPOS_ROOT', 'FLEET_STATE_DIR', 'FLEET_PIPELINE_LOG_DIR')


def build_item_env(ctx, environ=None):
    """The explicit environment of one between-phase script (design D2).

    Named variables only, never the whole of fleetd's environment: the
    allow-list above, every `FLEET_`/`TICKET_` setting, then the ticket's
    own values from `ctx`, which win. `ctx['generation']` becomes
    `FLEET_GENERATION`, so `flow.sh` and `emit_event` fence on the reaped
    worker's generation. `REPOS_ROOT` is left out when nothing names it;
    `flow.sh` then refuses with exit 13, which is a visible failed item.
    `FLEET_STATE_DIR` and `FLEET_PIPELINE_LOG_DIR` come from `ctx` as
    `spawn_worker` sets them for a worker: fleetd's own process may have
    resolved its state dir without either variable set, and the fence check
    would then read the wrong directory and find no fence.
    """
    source = os.environ if environ is None else environ
    env = {}
    for key in _ENV_PASS:
        if source.get(key):
            env[key] = source[key]
    for key, value in source.items():
        if key.startswith(_ENV_PASS_PREFIXES) and key not in _ENV_NEVER:
            env[key] = value
    if not env.get('PATH'):
        env['PATH'] = os.defpath
    for key in _ENV_CTX_KEYS:
        if key in ctx:
            if ctx[key]:
                env[key] = str(ctx[key])
            else:
                env.pop(key, None)
    if ctx.get('generation'):
        env['FLEET_GENERATION'] = str(ctx['generation'])
    return env


def _item_env(ctx):
    """`ctx['env']` when the caller built one (`build_item_env`), else the
    environment the pre-dispatch path has always used."""
    if isinstance(ctx.get('env'), dict):
        return dict(ctx['env'])
    env = {**os.environ}
    for key in ('LOG_FILE', 'HB_LOG_FILE', 'CLAUDE_LOG_FILE', 'TICKET_DIR'):
        if ctx.get(key):
            env[key] = str(ctx[key])
    return env


class PlaceholderError(ValueError):
    """An item argument names a placeholder `ctx` cannot fill."""


def substitute_args(args, ctx):
    """Fill `{TICKET_ID}` and `{LOG_FILE}` in an item's arguments.

    A placeholder with no value, or one this runner does not know, raises:
    the item fails, and the literal text never reaches a script.
    """
    values = {'TICKET_ID': ctx.get('tid'), 'LOG_FILE': ctx.get('LOG_FILE')}

    def _fill(match):
        value = values.get(match.group(1))
        if not value:
            raise PlaceholderError(match.group(0))
        return str(value)

    return [_PLACEHOLDER_RE.sub(_fill, str(arg)) for arg in (args or [])]


def _unavailable_reason(item, returncode, stdout, stderr):
    """Why a script's answer means "this entry does not exist", or ''."""
    # stderr only: a script's stdout carries its results, and a result may
    # quote ticket text ("... unknown option ...") that says nothing about
    # the script's own interface.
    if returncode != 0 and _USAGE_RE.search(stderr or ''):
        return 'answered with usage'
    expects = [str(k) for k in (item.get('expects') or [])]
    if expects and returncode == 0 and not any(
            re.search(rf'^{re.escape(key)}=', stdout or '', re.M)
            for key in expects):
        return f'printed none of {", ".join(expects)}'
    return ''


def _run_script(args, timeout, env, cwd=None):
    """Run one between-phase script through `router_step.run_group`: its
    own session, the whole process group killed on a timeout, so a script's
    children (`flow.sh` under `flow-run.sh`) never outlive the item."""
    return _router_step.run_group(args, timeout, cwd=cwd, env=env)


def run_bash_item(item, ctx, lib_dir=None, timeout=600):
    """Run a `kind: bash` item — one of the deterministic between-phase gates.

    The script name comes from the table and is resolved against the lib
    directory; it is never interpolated into a shell string, and its arguments
    are passed as a list. `ctx['cwd']`, when set, is the working directory:
    a script that resolves the ticket's files from the tickets root
    (`plan-commit.sh`) needs it, and fleetd's own cwd is not that root.

    The ticket id is the first argument unless the item says
    `"tid_first": false`; `{TICKET_ID}` and `{LOG_FILE}` in `args` are filled
    from `ctx`. An item may list `expects`, result keys of which the script
    prints at least one (`KEY=value`) on success.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    script = lib / str(item.get('script') or '')
    blocking = _is_blocking(item)
    if not item.get('script') or not script.is_file():
        return StepResult('bash', FAILED, f'script not found: {script}',
                          blocking, None)

    try:
        extra = substitute_args(item.get('args'), ctx)
    except PlaceholderError as exc:
        return StepResult('bash', FAILED,
                          f'{script.name}: no value for placeholder {exc}',
                          blocking, None)
    args = ['bash', str(script)]
    if item.get('tid_first', True):
        args.append(ctx['tid'])
    args += extra
    try:
        proc = _run_script(args, timeout, _item_env(ctx),
                           cwd=ctx.get('cwd') or None)
    except subprocess.TimeoutExpired:
        return StepResult(
            'bash', FAILED,
            f'{script.name}: timed out after {timeout}s, process group '
            f'killed', blocking, None)
    except OSError as exc:
        return StepResult('bash', FAILED, f'{script.name}: {exc}', blocking,
                          None)
    reason = _unavailable_reason(item, proc.returncode, proc.stdout,
                                 proc.stderr)
    if reason:
        return StepResult('bash', UNAVAILABLE, f'{script.name}: {reason}',
                          True, proc.returncode)
    status = OK if proc.returncode == 0 else FAILED
    detail = (proc.stderr or proc.stdout or '').strip().splitlines()[-1:]
    return StepResult('bash', status, detail[0] if detail else script.name,
                      blocking, proc.returncode)


# flow-run.sh exit codes that mean the trigger or flow.sh itself is not
# there, as opposed to a transition that was refused.
_FLOW_UNAVAILABLE_CODES = {3: 'unknown trigger', 127: 'flow.sh not found'}


def run_flow_trigger(item, ctx, lib_dir=None, timeout=180):
    """Fire one `flow.sh` trigger, through `flow-run.sh` (design D4).

    `flow.sh` is the only party that mutates the ticket's local manifest and
    emits its outbox event (the repository's determinism boundary), so this
    shells out rather than reimplementing the transition. `flow-run.sh` is
    the one entry point every other caller uses: it records a failure in the
    pipeline log itself and passes `flow.sh`'s exit code through. The call
    carries `--log-file` and, when `ctx` names one, `--generation`, so a late
    reap of a superseded generation is fenced (exit 10) like any caller. An
    unset `REPOS_ROOT` is exit 13: a failed item, never a silent one.
    """
    flow = _flow_script(lib_dir)
    trigger = str(item.get('trigger') or '')
    blocking = _is_blocking(item)
    if not trigger:
        return StepResult('flow_trigger', FAILED, 'no trigger named', blocking,
                          None)
    if flow is None:
        return StepResult('flow_trigger', FAILED, 'flow.sh not found',
                          blocking, None)
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    flow_run = lib / 'flow-run.sh'
    if not flow_run.is_file():
        return StepResult('flow_trigger', UNAVAILABLE,
                          f'flow-run.sh not found in {lib}', True, None)

    args = ['bash', str(flow_run)]
    if ctx.get('LOG_FILE'):
        args += ['--log-file', str(ctx['LOG_FILE'])]
    args += [ctx['tid'], trigger]
    if ctx.get('generation'):
        args += ['--generation', str(ctx['generation'])]
    if ctx.get('FLEET_STATE_DIR'):
        # The fence marker's directory, named and not left to a fallback.
        args += ['--state-dir', str(ctx['FLEET_STATE_DIR'])]
    # flow.sh reads trigger data only from `--data key=value`; a bare
    # `key=value` positional used to be ignored, and is now a usage error.
    for key, value in (item.get('data') or {}).items():
        args.extend(['--data', f'{key}={value}'])
    env = _item_env(ctx)
    env['FLOW_RUN_FLOW_SH'] = str(flow)
    try:
        proc = _run_script(args, timeout, env, cwd=ctx.get('cwd') or None)
    except subprocess.TimeoutExpired:
        return StepResult(
            'flow_trigger', FAILED,
            f'{trigger}: timed out after {timeout}s, process group killed',
            blocking, None)
    except OSError as exc:
        return StepResult('flow_trigger', FAILED, f'{trigger}: {exc}',
                          blocking, None)
    if proc.returncode in _FLOW_UNAVAILABLE_CODES:
        return StepResult(
            'flow_trigger', UNAVAILABLE,
            f'{trigger}: {_FLOW_UNAVAILABLE_CODES[proc.returncode]}', True,
            proc.returncode)
    if not re.search(r'^FLOW_RC=', proc.stdout or '', re.M):
        return StepResult('flow_trigger', UNAVAILABLE,
                          f'{trigger}: flow-run.sh printed no FLOW_RC', True,
                          proc.returncode)
    status = OK if proc.returncode == 0 else FAILED
    detail = trigger if status == OK else f'{trigger}: exit {proc.returncode}'
    return StepResult('flow_trigger', status, detail, blocking,
                      proc.returncode)


def unavailable_result(results):
    """The first result that says a script entry is not there, or None."""
    for result in results or []:
        if result.status == UNAVAILABLE:
            return result
    return None


AUTO_MERGE_MODES = ('auto', 'semi-auto')
SMOOTH = 'Smooth'

# Strictness order of the autonomy modes (lib/autonomy.sh `autonomy_rank`):
# anything that is not one of the first two words ranks as `manual`.
_AUTONOMY_RANK = {'auto': 0, 'semi-auto': 1}
_AUTONOMY_LINE_RE = re.compile(r'^[^|]*\|META\|autonomy\|info\|', re.M)
_OUTCOME_LINE_RE = re.compile(r'^[^|]*\|META\|outcome-label\|info\|')


def _last_log_msg(log_file, needle):
    """Field 5+ of the last line containing `needle`, or ''.

    Joined rather than `cut -f5`: a message containing a pipe would otherwise
    be silently truncated, which is the pipeline log's oldest sharp edge.
    """
    try:
        lines = Path(log_file).read_text().splitlines()
    except (OSError, TypeError):
        return ''
    for line in reversed(lines):
        if needle in line:
            parts = line.split('|')
            return '|'.join(parts[4:]).strip() if len(parts) > 4 else ''
    return ''


def _autonomy_rank(mode):
    return _AUTONOMY_RANK.get(mode, 2)


def _log_text(log_file):
    """The pipeline log's text, or None when it cannot be read."""
    try:
        path = Path(log_file)
        if not log_file or not path.is_file():
            return None
        # newline='' keeps a CR: bash reads `Smooth\r` as not Smooth.
        with open(path, newline='') as fh:
            return fh.read()
    except (OSError, TypeError, ValueError):
        return None


def effective_autonomy(log_file, lib_dir=None, timeout=15):
    """The log's effective autonomy mode: `autonomy.sh effective <log>`.

    The strictest `META|autonomy|info|<mode>` line wins there, so a line
    appended later can tighten a ticket and never loosen it. The script is
    the one reader (auto-mode-no-complexity-hold, design D1); this only calls
    it. Fail closed: no log, a missing script, a timeout, a non-zero exit or
    any output that is not one of the three words reads as `manual`.
    """
    if _log_text(log_file) is None:
        return 'manual'
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    script = lib / 'autonomy.sh'
    if not script.is_file():
        return 'manual'
    try:
        proc = subprocess.run(['bash', str(script), 'effective',
                               str(log_file)], capture_output=True, text=True,
                              timeout=timeout, env={**os.environ})
    except (subprocess.TimeoutExpired, OSError):
        return 'manual'
    mode = (proc.stdout or '').strip()
    if proc.returncode != 0 or mode not in ('auto', 'semi-auto', 'manual'):
        return 'manual'
    return mode


def merge_autonomy_mode(autonomy, log_file, lib_dir=None):
    """The mode the merge rules judge (`merge_autonomy_mode`, branch-resolve.sh).

    `autonomy` is the preamble's `AUTONOMY` field: the mode this run asked
    for, not the effective one. When it is set and the log records a mode,
    the stricter of the two is returned. With no readable log or no recorded
    mode it is returned as given.
    """
    text = _log_text(log_file)
    if not autonomy or text is None or not _AUTONOMY_LINE_RE.search(text):
        return autonomy
    effective = effective_autonomy(log_file, lib_dir)
    if _autonomy_rank(effective) > _autonomy_rank(autonomy):
        return effective
    return autonomy


def merge_outcome_label(log_file):
    """The latest `META|outcome-label|info|` message, exactly as written.

    Not stripped: bash's `merge_outcome_label` compares the raw message with
    `Smooth`, and the complex-ticket rule must give one answer in both.
    """
    text = _log_text(log_file)
    if text is None:
        return ''
    for line in reversed(text.split('\n')):
        if _OUTCOME_LINE_RE.match(line):
            return '|'.join(line.split('|')[4:])
    return ''


def merge_outcome_all_smooth(log_file):
    """Whether the log has an outcome label and every one is exactly `Smooth`.

    `merge_outcome_all_smooth` (lib/branch-resolve.sh). The worst label and
    not the latest: agents can append to the log, so a trailing `Smooth`
    after a real Rough or Hard must not allow a complex merge.
    """
    text = _log_text(log_file)
    if text is None:
        return False
    labels = ['|'.join(line.split('|')[4:]) for line in text.split('\n')
              if _OUTCOME_LINE_RE.match(line)]
    return bool(labels) and all(label == SMOOTH for label in labels)


def merge_complex_allowed(autonomy, log_file, lib_dir=None):
    """Whether the pipeline may merge a COMPLEX ticket's pull request.

    The Python copy of `merge_complex_allowed` (lib/branch-resolve.sh;
    auto-mode-no-complexity-hold, design D6). True only when the requested
    mode is exactly `auto`, the log is readable and its effective mode is
    exactly `auto`, and at least one outcome label is recorded and every
    one is exactly `Smooth` (`merge_outcome_all_smooth`).
    Everything else (semi-auto, manual, an empty or unknown mode, no log,
    Rough, Hard, no label, a failed `autonomy.sh` call) is False: the
    complexity rule stands. `test_orchestration.TestMergeRuleParity` asks
    this copy and the two bash ones the same table of questions.
    """
    if autonomy != 'auto':
        return False
    if effective_autonomy(log_file, lib_dir) != 'auto':
        return False
    return merge_outcome_all_smooth(log_file)


def run_auto_merge(item, ctx, lib_dir=None, timeout=120):
    """Merge a passing PR, when every declared condition holds.

    Five conditions, all from the table: autonomy is `auto` or `semi-auto`
    (`manual` never merges), the epic declares no Merge Policy, complexity is
    simple (or complex in mode exactly `auto` with outcome `Smooth`), the
    confirmed outcome label is `Smooth`, and the PR is not an epic
    integration PR.

    Mirrors `ticket-auto-pipeline/lib/auto-merge.sh` (the router's copy of
    this decision) rule for rule. The Merge Policy rule is
    `merge_blocked_reason`'s (lib/branch-resolve.sh): ANY non-empty
    `MERGE_POLICY` (`manual`, `on-all-children-done`) means a human merges.
    Both copies used to ignore it (review finding DET-RV-4).
    `ctx['merge_policy']` is the preamble's `MERGE_POLICY` field.

    The mode (auto-mode-no-complexity-hold, design D6): `ctx['autonomy']` is
    the mode the run asked for. A log that records a stricter mode wins
    (`merge_autonomy_mode`), so a ticket started in `manual` and restarted
    in `auto` is not merged. A complex ticket is merged only when
    `merge_complex_allowed` agrees; a class that is neither word never is.
    `lib_dir` (else `phase_dispatch.ticket_auto_lib_dir()`) is where
    `autonomy.sh` is found.

    Two orderings are load-bearing and both were wrong somewhere before:

    * **The PR number is resolved before the integration guard, not after.**
      In `SKILL.md` the guard read `$_pr_num` above the line that assigned it,
      so it ran `gh pr view ""`, got an empty head ref, never matched, and
      guarded nothing — an integration PR could be auto-merged by the code
      written to prevent exactly that. Fixed there too.
    * **The outcome is read from `META|outcome-label|info|`, never from the
      IMPLEMENT terminal line**, which does not carry Smooth/Rough/Hard at
      all. That is why `outcome-label-check.sh` is ordered before this item in
      the table: it writes the label this reads.

    An integration PR is one whose *head* is the epic branch. A ticket PR
    merely targets it as a base, which is the ordinary case and must still
    merge.

    The PR number is agent-written, so it is checked before any merge
    (Track 0.1, fail closed): it must be a bare number, and the PR's live
    `headRefName` must equal the ticket's recorded branch (`ticket=` in the
    last `META|branch-context`). A malformed number, no recorded branch, an
    unreadable head or a different head each skip the merge with a
    `META|pr-auto-merge|skip|<CODE>` line (`PR_NUMBER_INVALID`,
    `PR_BRANCH_UNRECORDED`, `PR_HEAD_UNREADABLE`, `PR_HEAD_MISMATCH`). This is
    stricter than `auto-merge.sh`, which still takes the first digits it finds.
    """
    log_file = ctx.get('LOG_FILE') or ''
    autonomy = (ctx.get('autonomy') or '').strip()
    complexity = (ctx.get('complexity') or '').strip()
    integration = (ctx.get('integration_branch') or '').strip()
    merge_policy = (ctx.get('merge_policy') or '').strip()

    requested = autonomy
    autonomy = merge_autonomy_mode(requested, log_file, lib_dir)
    if autonomy not in AUTO_MERGE_MODES:
        return StepResult('auto_merge', SKIPPED,
                          f'autonomy={autonomy or "unset"}', False, None)
    if merge_policy:
        reason = (f'epic Branch Directive Merge Policy: {merge_policy} '
                  f'requires human merge')
        _append(log_file, f'|META|pr-auto-merge|skip|MERGE_AUTHORIZATION: '
                          f'{reason}')
        return StepResult('auto_merge', SKIPPED, reason, False, None)
    if complexity != 'simple' and not (
            complexity == 'complex'
            and merge_complex_allowed(requested, log_file, lib_dir)):
        return StepResult('auto_merge', SKIPPED,
                          f'complexity={complexity or "unset"}', False, None)

    outcome = _last_log_msg(log_file, '|META|outcome-label|info|')
    if outcome != SMOOTH:
        return StepResult('auto_merge', SKIPPED,
                          f'outcome={outcome or "unrecorded"}', False, None)

    pr_num = _last_log_msg(log_file, '|PR-REVIEW|checkout-pr|done|')
    if not pr_num:
        return StepResult('auto_merge', SKIPPED, 'no PR number recorded',
                          False, None)
    # Track 0.1: the number is agent-written text (`plog ... checkout-pr done
    # "{number}"`). Only a bare number is a PR number; anything else is
    # refused before `gh` sees it, never mined for digits.
    if not _PR_NUMBER_RE.fullmatch(pr_num):
        return _refuse_merge(log_file, 'PR_NUMBER_INVALID',
                             f'recorded PR number {pr_num!r} is not numeric')

    # Track 0.1: a valid number from another ticket (a stale context, a copied
    # line) would merge that ticket's PR. The PR's head must be this ticket's
    # own branch as the preamble recorded it, read live, before any merge.
    ticket_branch = _recorded_ticket_branch(log_file)
    if not ticket_branch:
        return _refuse_merge(log_file, 'PR_BRANCH_UNRECORDED',
                             f'no ticket branch in META|branch-context to '
                             f'check PR {pr_num} against')
    head = _gh(['pr', 'view', pr_num, '--json', 'headRefName', '--jq',
                '.headRefName'], timeout)
    if not head:
        # Cannot establish whose PR this is, nor that it is not an
        # integration PR. Refusing is the only safe reading: a merge is not
        # undoable by the pipeline.
        return _refuse_merge(log_file, 'PR_HEAD_UNREADABLE',
                             f'could not read PR {pr_num} head ref')
    if integration and head == integration:
        _append(log_file, f'|META|pr-auto-merge|skip|INTEGRATION_PR_GUARD: '
                          f'{pr_num} is an integration PR, not '
                          f'auto-merging')
        return StepResult('auto_merge', SKIPPED,
                          f'{pr_num} is an integration PR', False, None)
    if head != ticket_branch:
        return _refuse_merge(log_file, 'PR_HEAD_MISMATCH',
                             f'PR {pr_num} head {head!r} is not this '
                             f'ticket\'s branch {ticket_branch!r}')

    merged = _gh(['pr', 'merge', pr_num, '--squash', '--auto'], timeout)
    if merged is None:
        # Fail-soft, matching the router's `|| true`: an unmergeable PR is a
        # human's to look at, not a reason to fail a finished ticket.
        return StepResult('auto_merge', FAILED, f'gh pr merge {pr_num} failed',
                          False, None)
    return StepResult('auto_merge', OK, f'merged {pr_num}', False, 0)


_PR_NUMBER_RE = re.compile(r'[0-9]+')


def _recorded_ticket_branch(log_file):
    """The `ticket=` field of the last `META|branch-context` line, or ''.

    The preamble writes that line once and rehydrates it on every resume, so
    it is the ticket's branch of record (ticket-preamble.sh).
    """
    ctx_line = _last_log_msg(log_file, '|META|branch-context|info|')
    for field in ctx_line.split(';'):
        key, sep, value = field.partition('=')
        if sep and key.strip() == 'ticket':
            return value.strip()
    return ''


def _refuse_merge(log_file, code, reason):
    """Skip the merge, and say why in the pipeline log and on stderr."""
    _append(log_file, f'|META|pr-auto-merge|skip|{code}: {reason}, '
                      f'not auto-merging')
    print(f'fleetd: auto-merge refused ({code}): {reason}', file=sys.stderr)
    return StepResult('auto_merge', SKIPPED, f'{code}: {reason}', False, None)


def _gh(args, timeout):
    """Run `gh` and return its trimmed stdout, or None on any failure."""
    try:
        proc = subprocess.run(['gh'] + args, capture_output=True, text=True,
                              timeout=timeout, env={**os.environ})
    except (subprocess.TimeoutExpired, OSError):
        return None
    if proc.returncode != 0:
        return None
    return (proc.stdout or '').strip()


def _append(log_file, suffix):
    """Append one pipeline-log line, timestamped. Fail-soft."""
    if not log_file:
        return
    from datetime import datetime, timezone
    iso = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    try:
        with open(log_file, 'a') as fh:
            fh.write(f'{iso}{suffix}\n')
    except OSError:
        pass


def run_worktree(item, ctx, lib_dir=None, timeout=120):
    """Release the ticket's git worktree.

    Non-fatal by design and by the table: a worktree that will not remove is
    disk to reclaim later, never a reason to fail a ticket whose work is done.
    Ordered after STEP_5 so the document agents still had it for `git diff`.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    helper = lib / 'worktree.sh'
    function = str(item.get('function') or 'release_worktree')
    if not helper.is_file():
        return StepResult('worktree', SKIPPED, 'worktree.sh not present',
                          False, None)
    bash_cmd = f'source "$WT_HELPER" && {function} "$WT_TID"'
    env = {**os.environ, 'WT_HELPER': str(helper), 'WT_TID': ctx['tid']}
    try:
        proc = subprocess.run(['bash', '-c', bash_cmd], capture_output=True,
                              text=True, timeout=timeout, env=env)
    except (subprocess.TimeoutExpired, OSError) as exc:
        return StepResult('worktree', FAILED, f'{function}: {exc}', False,
                          None)
    if proc.returncode != 0:
        _append(ctx.get('LOG_FILE'),
                f'|META|worktree-release|warn|{function} failed for '
                f'{ctx["tid"]}')
        return StepResult('worktree', FAILED, f'{function} exited '
                          f'{proc.returncode}', False, proc.returncode)
    return StepResult('worktree', OK, function, False, 0)


def run_finalize(item, ctx, lib_dir=None, timeout=120):
    """Run `pipeline-finalize.sh` — post-mortem plus the `META|outcome` write.

    Called at every exit path, not only a successful one, which is why it is
    safe to call here unconditionally: the script's own tail-check guard makes
    a repeat a no-op unless the outcome is not already the last line.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    script = lib / str(item.get('script') or 'pipeline-finalize.sh')
    if not script.is_file():
        return StepResult('finalize', FAILED, f'not found: {script}', False,
                          None)
    args = ['bash', str(script), ctx['tid'], str(ctx.get('exit_code', 0)),
            str(ctx.get('LOG_FILE') or '')]
    try:
        proc = subprocess.run(args, capture_output=True, text=True,
                              timeout=timeout, env={**os.environ})
    except (subprocess.TimeoutExpired, OSError) as exc:
        return StepResult('finalize', FAILED, f'pipeline-finalize: {exc}',
                          False, None)
    status = OK if proc.returncode == 0 else FAILED
    return StepResult('finalize', status, script.name, False, proc.returncode)


def run_env(item, ctx, lib_dir=None, timeout=None):
    """Apply a `kind: env` item — a variable the next spawn must carry.

    The table's one use is `CLAUDE_LOG_FILE` given a per-attempt path, so a
    verify retry does not overwrite the previous attempt's transcript. The
    value is written into `ctx`, which `build_phase_spawn` reads, rather than
    into this process's environment: fleetd supervises many tickets at once,
    and a per-ticket value in the daemon's own env would leak across them.
    """
    name = str(item.get('export') or '')
    if not name:
        return StepResult('env', FAILED, 'no variable named', False, None)
    value = str(item.get('value') or '')
    # The table writes shell idioms for the router to expand. fleetd resolves
    # the two it uses rather than invoking a shell for a filename.
    value = value.replace('{TICKET-ID}', ctx['tid'])
    value = value.replace('{TICKET_ID}', ctx['tid'])
    if '$(date +%s)' in value:
        value = value.replace('$(date +%s)', str(int(time.time())))
    ctx.setdefault('env', {})[name] = value
    return StepResult('env', OK, f'{name}={value}', False, 0)


def _flow_script(lib_dir=None):
    """Locate `flow.sh` (see `phase_dispatch.ticket_flow_script`)."""
    return phase_dispatch.ticket_flow_script(lib_dir)


CoverageProblem = namedtuple('CoverageProblem', 'code step_id detail')

# Table rows that are exits, not steps fleetd dispatches.
_EXIT_ACTIONS = frozenset({'terminal', 'error'})


def coverage_problems(table):
    """Every place the table declares work phase dispatch has no owner for.

    The acceptance check of phase-dispatch-complete (design D15), kept here
    so a test, and later a boot check, ask one function. Codes:

    - `action`: the step's `action` has no supervisor branch.
    - `unrouted`: `next_step` has no case for the step.
    - `manual-pickup`: the table says fleetd does not dispatch the step.
    - `executor`: an item has no valid `fleetd` value.
    - `router-only`: a `router-only` item lacks its reason or its takeover.
    """
    problems = []
    for step in table.steps:
        step_id = step.get('step_id', '')
        action = step.get('action')
        if action not in phase_dispatch.HANDLED_ACTIONS:
            problems.append(CoverageProblem(
                'action', step_id, f'no supervisor branch for {action!r}'))
        if action not in _EXIT_ACTIONS and action != 'alias':
            if step_id not in phase_dispatch.ROUTED_STEPS:
                problems.append(CoverageProblem(
                    'unrouted', step_id, 'next_step has no case'))
            if step.get('phase_dispatch') == 'manual-pickup':
                problems.append(CoverageProblem(
                    'manual-pickup', step_id, 'not dispatched by fleetd'))
        for when in ('pre_dispatch', 'post_dispatch'):
            for index, item in enumerate(step.get(when) or []):
                where = f'{when}[{index}] {item.get("kind")}'
                executor = item_executor(item)
                if executor not in FLEETD_EXECUTORS:
                    problems.append(CoverageProblem(
                        'executor', step_id,
                        f'{where}: fleetd={executor!r}'))
                elif executor == EXEC_ROUTER_ONLY and not (
                        item.get('fleetd_reason')
                        and item.get('fleetd_takeover')):
                    problems.append(CoverageProblem(
                        'router-only', step_id,
                        f'{where}: needs fleetd_reason and fleetd_takeover'))
    return problems


def plan_step(table, step_id, when, ctx):
    """Classify a step's declared items without running any of them.

    Returns `(runnable, unsupported)`. Separating planning from execution is
    what makes the coverage test in Group 5 possible: it can assert that every
    item every step declares is one this module implements, without spawning a
    single subprocess or touching Linear.
    """
    runnable, unsupported = [], []
    for item in orchestration_items(table, step_id, when):
        if item.get('kind') in IMPLEMENTED_KINDS:
            runnable.append(item)
        else:
            unsupported.append(item)
    return runnable, unsupported


def _run_items(items, ctx, lib_dir=None, runners=None):
    """Run a literal list of orchestration items, in order.

    Stops at the first blocking failure and returns what ran; an advisory
    failure is recorded and the sequence continues. `runners` is injected so a
    test can drive the ordering and the stop-on-blocking rule without a Linear
    account or a shell. Factored out of `run_step_orchestration` so
    `finalize_terminal` can run a synthetic one-item list (a bare `finalize`,
    no `worktree`) through the same loop instead of a second copy of it.
    """
    runners = _RUNNERS if runners is None else runners
    results = []
    for item in items:
        kind = item.get('kind')
        runner = runners.get(kind)
        if runner is None:
            # Loud, not silent. An unimplemented kind means the table declares
            # an effect nothing produces, and a downstream consumer is reading
            # a label or a state that will never be written.
            results.append(StepResult(kind, UNSUPPORTED,
                                      f'no runner for kind {kind!r}',
                                      _is_blocking(item), None))
            continue
        result = runner(item, ctx, lib_dir=lib_dir)
        results.append(result)
        if result.status == UNAVAILABLE:
            # Mixed versions (design D14): say so in the ticket's log and run
            # nothing after it. The caller ends the step in the gate-stop.
            _append(ctx.get('LOG_FILE'),
                    f'|META|router-step|fail|{GATE_STOP_ROUTER_STEP_UNAVAILABLE}'
                    f' — {result.detail}')
            break
        if result.status == FAILED and result.blocking:
            break
    return results


def run_step_orchestration(table, step_id, when, ctx, lib_dir=None,
                           runners=None):
    """Run every declared item for one step, in table order."""
    items = orchestration_items(table, step_id, when)
    return _run_items(items, ctx, lib_dir=lib_dir, runners=runners)


def finalize_terminal(table, tid, exit_code, gate_stop_code, log_file,
                      lib_dir=None, runners=None, already_logged=False):
    """Run the finalize path a `phase_dispatch.next_step` `Terminal` result
    requires (task 10.1.5, design.md D22).

    Mirrors the manual router's own exit points (SKILL.md), not just
    `pipeline-finalize.sh` in isolation: every gate-stop/exhaustion exit first
    writes `META|gate-stop|fail|<CODE>` — the line `pipeline-finalize.sh`'s own
    outcome derivation greps for — then calls it alone, with NO worktree
    release (SKILL.md's gate-stop/exhaustion exit points never release the
    worktree; a ticket stopped for cause usually still needs a human looking
    at it). Worktree release only happens on a clean STEP_6 completion
    (SKILL.md STEP_6 worktree release), and reuses STEP_6's own declared `post_dispatch`
    pair (`worktree` then `finalize`, in that table order) via
    `run_step_orchestration` rather than duplicating it — `next_step` only
    ever returns `exit_code=0` for STEP_6's own terminal, so branching on that
    is equivalent to branching on "did STEP_6 finish" without threading a
    second flag through.

    `already_logged=True` (issue #341 finding 2) skips the write below even
    when `gate_stop_code` is non-empty — set by `next_step`'s top-of-function
    gate-stop guard, whose `gate_stop_code` is the agent's own already-logged
    line re-surfaced for the caller's benefit (`_notify_gate_stop`, which has
    no line to avoid duplicating), not a fresh code this function should
    record a second time. Mirrors the older convention at the preamble-level
    call site in `supervisor.py`, which achieves the same thing by passing
    `gate_stop_code=''` outright because it has no other use for the value.
    """
    if gate_stop_code and not already_logged:
        _append(log_file, f'|META|gate-stop|fail|{gate_stop_code}')
    ctx = {'tid': tid, 'exit_code': exit_code, 'LOG_FILE': log_file}
    if exit_code == 0:
        return run_step_orchestration(table, 'STEP_6', 'post_dispatch', ctx,
                                      lib_dir=lib_dir, runners=runners)
    finalize_item = {'kind': 'finalize', 'script': 'pipeline-finalize.sh'}
    return _run_items([finalize_item], ctx, lib_dir=lib_dir, runners=runners)


def _unsupported_runner(kind):
    def _runner(item, ctx, lib_dir=None):
        return StepResult(kind, UNSUPPORTED, f'kind {kind!r} not implemented',
                          _is_blocking(item), None)
    return _runner


# Kinds this module executes. The advisory ones — `inspector`, `preflight`,
# `env`, `auto_merge`, `worktree`, `finalize` — are registered as explicitly
# unsupported rather than omitted, so `plan_step` reports them as known-absent
# instead of the coverage test reading their absence as an unknown kind. They
# are the next tranche of work, and naming them here is what keeps that
# visible.
_RUNNERS = {
    'bash': run_bash_item,
    'flow_trigger': run_flow_trigger,
    'env': run_env,
    'auto_merge': run_auto_merge,
    'worktree': run_worktree,
    'finalize': run_finalize,
    # The two that are genuinely not the dispatch layer's, each for its own
    # reason rather than as a backlog entry:
    #
    # `inspector` is a `guidance-extractor` agent spawn. It is a spawn, so it
    # belongs to the dispatch loop that owns spawning (task 4.1), not to a
    # between-phase executor — routing it here would give fleetd two places
    # that fork phase workers. With FLEET_ROUTER_STEP_SHELL=true the
    # supervisor's reap path runs it (`router-step.sh inspector`, then an
    # auxiliary worker; fleetd-shared-router-steps), so this entry stays a
    # known-absent placeholder for this executor only.
    #
    # `preflight` (verify-preflight.sh) checks only that a `playwright` MCP
    # server is configured. Reachability is a property of the *agent's*
    # session, not of fleetd's process: fleetd answering it would answer a
    # different question and the answer would be worth nothing. The table's own `on_failure`
    # already says "log and proceed — the failure still counts as an attempt",
    # so it stays inside the phase.
    'inspector': _unsupported_runner('inspector'),
    'preflight': _unsupported_runner('preflight'),
}

# Every kind the shipped table uses today. The Group 5 coverage test asserts
# the table declares nothing outside this set — a new kind added to the table
# without a runner would otherwise reach production as a silent no-op.
KNOWN_KINDS = frozenset(_RUNNERS)

# The subset this module actually performs. Kept distinct from KNOWN_KINDS on
# purpose: "the table uses a kind we have heard of" and "the table uses a kind
# we execute" are different facts, and conflating them is how a registered
# placeholder starts reading as coverage.
IMPLEMENTED_KINDS = frozenset({
    'bash', 'flow_trigger', 'env', 'auto_merge', 'worktree', 'finalize',
})
