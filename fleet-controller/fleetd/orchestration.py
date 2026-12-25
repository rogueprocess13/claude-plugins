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

import json
import os
import re
import sys
import subprocess
import time
from collections import namedtuple
from pathlib import Path

from fleetd import control_lines as _control_lines
from fleetd import env_branches as _env_branches
from fleetd import helper as _helper
from fleetd import phase_dispatch
from fleetd import router_step as _router_step
from fleetd import worker_file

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
# The ticket was restarted or stopped while its items ran off the lock: the
# item did not make its call, and nothing after it may run.
SUPERSEDED = 'superseded'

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


StepResult = namedtuple('StepResult',
                        'kind status detail blocking exit_code code',
                        defaults=('',))
StepResult.__doc__ = """The outcome of one declared orchestration item.

blocking — whether a `failed` status should stop the pipeline. Read from the
           table's own `on_failure`/`blocking`/`enforcement` fields rather
           than decided here, so the escalation policy lives beside the step
           it governs.
code     — an `auto_merge` skip's decision code (`NOT_ELIGIBLE`,
           `PR_UNVERIFIED`, ...), '' otherwise. The detail of a
           NOT_ELIGIBLE or MERGE_AUTHORIZATION skip has no code prefix, so a
           reader that needs the code reads it here (control-recorded-facts
           slice 5 review round 6, R6-2).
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

# Managed deployment: a phase worker ended and the ledger has no record of
# its start from before the fork. Its result is not used; a person starts
# the ticket again and that step runs again.
GATE_STOP_SPAWN_RECORD_MISSING = 'SPAWN_RECORD_MISSING'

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
    # Also passed by the FLEET_ prefix below. Named, because an item's
    # script finds the pipeline's files in the script root through it.
    'FLEET_SCRIPT_ROOT',
)
# Credentials, by group. No item gets one unless its kind is listed in
# `ITEM_SECRETS` (or the item names the group in `"secrets"`): a script that
# only reads the ticket's files runs with no tracker and no GitHub token.
_ENV_SECRETS = {
    'tracker': ('LINEAR_API_KEY', 'LINEAR_TEAM_ID'),
    'github': ('GITHUB_PERSONAL_ACCESS_TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN',
               'GH_ENTERPRISE_TOKEN', 'GH_HOST', 'GH_CONFIG_DIR',
               # Not credentials, but what `gh` needs to reach GitHub from
               # a host with a proxy, its own CA or a moved config dir.
               # Given with the group, so only a `gh` item has them.
               'XDG_CONFIG_HOME', 'HTTPS_PROXY', 'HTTP_PROXY', 'NO_PROXY',
               'SSL_CERT_FILE', 'SSL_CERT_DIR'),
}
# `flow.sh` drains the ticket's outbox to the tracker at its exit; the merge
# and the feedback check call `gh`.
ITEM_SECRETS = {
    'flow_trigger': ('tracker',),
    'auto_merge': ('github',),
    'pr_feedback_check': ('github',),
}
_ENV_PASS_PREFIXES = ('FLEET_', 'TICKET_')
_ENV_NEVER = frozenset({'FLEET_GENERATION', 'FLEET_WORKER_PID',
                        'FLEET_WORKER_START_TICKS'})
_ENV_CTX_KEYS = ('LOG_FILE', 'HB_LOG_FILE', 'CLAUDE_LOG_FILE', 'TICKET_DIR',
                 'REPOS_ROOT', 'FLEET_STATE_DIR', 'FLEET_PIPELINE_LOG_DIR')


def build_item_env(ctx, environ=None):
    """The explicit environment of one between-phase script (design D2).

    Named variables only, never the whole of fleetd's environment: the
    allow-list above, every `FLEET_`/`TICKET_` setting, then the ticket's
    own values from `ctx`, which win. No credential is in it: `secret_env`
    holds those, and `_item_env` adds a group only for an item that needs it. `ctx['generation']` becomes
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


def secret_env(environ=None):
    """fleetd's credentials by group (`_ENV_SECRETS`), for `ctx['secret_env']`."""
    source = os.environ if environ is None else environ
    return {group: {key: source[key] for key in names if source.get(key)}
            for group, names in _ENV_SECRETS.items()}


def item_secret_groups(item):
    """The credential groups one item is given: its kind's, plus any the
    table names for it (`"secrets": ["tracker"]`)."""
    item = item or {}
    groups = list(ITEM_SECRETS.get(item.get('kind'), ()))
    for group in item.get('secrets') or []:
        if group in _ENV_SECRETS and group not in groups:
            groups.append(group)
    return tuple(groups)


def _item_env(ctx, item=None):
    """`ctx['env']` when the caller built one (`build_item_env`), plus the
    credential groups `item` needs from `ctx['secret_env']`; else the
    environment the pre-dispatch path has always used."""
    if isinstance(ctx.get('env'), dict):
        env = dict(ctx['env'])
        secrets = ctx.get('secret_env') or {}
        for group in item_secret_groups(item):
            env.update(secrets.get(group) or {})
        return env
    env = _helper.environ_with()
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
        proc = _run_script(args, timeout, _item_env(ctx, item),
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

    `no_drain` in the item: flow.sh writes the manifest and the outbox and
    calls no board, for a trigger fired under the supervisor's lock; the
    pusher pass projects the event.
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
    if item.get('provenance'):
        args += ['--provenance', str(item['provenance'])]
    if ctx.get('FLEET_STATE_DIR'):
        # The fence marker's directory, named and not left to a fallback.
        args += ['--state-dir', str(ctx['FLEET_STATE_DIR'])]
    if item.get('no_drain'):
        args.append('--no-drain')
    # flow.sh reads trigger data only from `--data key=value`; a bare
    # `key=value` positional used to be ignored, and is now a usage error.
    for key, value in (item.get('data') or {}).items():
        args.extend(['--data', f'{key}={value}'])
    env = _item_env(ctx, item or {'kind': 'flow_trigger'})
    env.update((ctx.get('secret_env') or {}).get('tracker') or {})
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
    if not log_file:
        return ''
    read = worker_file.log_lines_path(log_file)
    if not read.ok:
        return ''
    for line in reversed(read.data):
        if needle in line:
            parts = line.split('|')
            return '|'.join(parts[4:]).strip() if len(parts) > 4 else ''
    return ''


def _last_outcome_label(log_file):
    """The latest `META|outcome-label|info|` message as `auto-merge.sh`
    reads it (`_am_last_msg`): a line ends at a newline and nowhere else,
    and the message is not trimmed. `Smooth` with a blank, a tab or a CR
    around it is not `Smooth` there, so it is not `Smooth` here.

    A log with a NUL byte, or with bytes that are not UTF-8, has no label
    here: `grep` there prints no line of a file it takes for binary, and
    "no label" is the answer that merges nothing.
    """
    if not log_file:
        return ''
    read = worker_file.log_text_path(log_file, newline='', errors='strict')
    if not read.ok or '\x00' in read.data:
        return ''
    for line in reversed(read.data.split('\n')):
        if '|META|outcome-label|info|' in line:
            return '|'.join(line.split('|')[4:])
    return ''


def _autonomy_rank(mode):
    return _AUTONOMY_RANK.get(mode, 2)


def _log_text(log_file):
    """The pipeline log's text, or None when it cannot be read."""
    if not log_file:
        return None
    # newline='' keeps a CR: bash reads `Smooth\r` as not Smooth.
    # Strict decoding: a log with bytes that are not UTF-8 is "no readable
    # log" here, as it was before the hardened reader, so every merge rule
    # that needs this text stays at its blocked answer for such a log.
    read = worker_file.log_text_path(log_file, newline='', errors='strict')
    return read.data if read.ok else None


def effective_autonomy(log_file, lib_dir=None, timeout=15, env=None):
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
        proc = _helper.run_helper(
            'autonomy', ['bash', str(script), 'effective', str(log_file)],
            capture_output=True, text=True, timeout=timeout,
            env=_helper.environ_with() if env is None else env)
    except (subprocess.TimeoutExpired, OSError):
        return 'manual'
    mode = (proc.stdout or '').strip()
    if proc.returncode != 0 or mode not in ('auto', 'semi-auto', 'manual'):
        return 'manual'
    return mode


def merge_autonomy_mode(autonomy, log_file, lib_dir=None, env=None):
    """The mode the merge rules judge (`merge_autonomy_mode`, branch-resolve.sh).

    `autonomy` is the preamble's `AUTONOMY` field: the mode this run asked
    for, not the effective one. When it is set and the log records a mode,
    the stricter of the two is returned. With no readable log or no recorded
    mode it is returned as given.
    """
    text = _log_text(log_file)
    if not autonomy or text is None or not _AUTONOMY_LINE_RE.search(text):
        return autonomy
    effective = effective_autonomy(log_file, lib_dir, env=env)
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


def merge_complex_allowed(autonomy, log_file, lib_dir=None, env=None):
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
    if effective_autonomy(log_file, lib_dir, env=env) != 'auto':
        return False
    return merge_outcome_all_smooth(log_file)


MergeInputs = namedtuple(
    'MergeInputs',
    'tid log_file requested mode merge_policy integration_branch complexity '
    'complex_allowed outcome review_terminal route_verdict route_source '
    'pr_raw ticket_branch repo live sources control epic reviewed assumed '
    'env',
    defaults=(None, None, None, (), ''))
MergeInputs.__doc__ = """Everything the merge rule reads, gathered once.

`sources` names where each value came from (`ctx`, `env-file`, `notes`,
`log`, `script`, or `missing`). `live` is None until the pull request was
read from GitHub, then `{'head': ..., 'state': ...}` (empty strings when the
read failed; with `control` set also `base`, `cross` and `merged_at`).
`decide_merge` reads this record and nothing else.

`control` is None with `FLEET_CONTROL_FACTS` off. With it on (slice 5,
design D9) it is fleetd's own record for the ticket: `{'loaded', 'branch',
'integration', 'base', 'epoch_since'}`. The mode, the class and the outcome above are then already
the stricter of control and today's source, `ticket_branch` is the control
`branch` record's (never `META|branch-context`), and the merge needs the
pull request in the control set (`control_pr_check`).

`assumed` (agent-assumed-questions D7, option A) is the acceptance
criteria an assumption changed, as `assumed_ac_changed` read them: a tuple
of criterion numbers as text (`?` for one that could not be read), `()`
for none, None when the outbox or the ticket's notes could not be read. Anything but
`()` is a person's merge (`ASSUMED_CHANGED_AC_PREFIX`).

`env` (environment-branches, owner decision Q2) is the ticket's environment
(`_recorded_env`: the env file's TICKET_ENV, the manifest's `env` /
`env_carry`, the log's `env=`), '' for a ticket with none, None when the
manifest or the log is there and cannot be read. Not '' is a person's
merge, in every mode (`ENV_TICKET_REASON`).

`epic` (auto-mode-epic-child-merge, design D5) is None for a ticket the
epic-child rule cannot apply to. Else `{'branch', 'unavailable', 'class',
'outcome'}` from `epic_child_inputs`: `branch` is the epic branch E when every
local part of the rule holds (the live read then decides), '' when it does not;
`unavailable` names why a read failed (the warn line), else ''.
"""

MergeDecision = namedtuple('MergeDecision', 'action code reason')
MERGE = 'merge'
MERGE_SKIP = 'skip'
MERGE_OBSERVED = 'observed'
MERGE_LIVE = 'live'

# Skip codes this rule adds to the ones `auto-merge.sh` writes.
MERGE_INPUT_MISSING = 'MERGE_INPUT_MISSING'
# agent-assumed-questions D7 (option A): the reason's first word, as
# merge_assumption_reason (lib/branch-resolve.sh) writes it.
ASSUMED_CHANGED_AC_PREFIX = 'assumption-changed-ac:'
# environment-branches (owner decision Q2): the reason text of
# merge_env_ticket_reason (lib/branch-resolve.sh), word for word.
ENV_TICKET_REASON = 'environment ticket (env={env}) requires human merge'
MERGE_NOT_ELIGIBLE = 'NOT_ELIGIBLE'
PR_REVIEW_NOT_OK = 'PR_REVIEW_NOT_OK'

# What fleetd's control check of a pull request answers (slice 5; the words
# of `facts.verify_for_use`, kept here so that this module imports no
# ledger code). Every answer but `verified` means no merge call.
PR_VERIFIED = 'verified'
PR_UNVERIFIED = 'PR_UNVERIFIED'
PR_UNKNOWN = 'PR_UNKNOWN'
# `facts.PR_DROPPED`: read, nothing recorded; read here as PR_UNVERIFIED.
PR_DROPPED = 'dropped'
# Control-only skips of the live read (slice 5 review, S1 and S2).
PR_BASE_MISMATCH = 'PR_BASE_MISMATCH'
PR_MERGED_EARLIER = 'PR_MERGED_EARLIER'
# The epic's Branch Directive changed to a looser one and waits for a
# person (slice 6b-B2): fleetd merges none of its children. A deferral,
# like PR_UNVERIFIED: the supervisor tries the merge again once the hold
# ends.
DIRECTIVE_CHANGED = 'DIRECTIVE_CHANGED'
# A ticket with pull requests in several repositories (#1075) of which at
# least one could not be merged now. A deferral with FLEET_CONTROL_FACTS on
# and off; detect-resume.sh matches the `MERGE_SET_` start of the code.
MERGE_SET_OPEN = 'MERGE_SET_OPEN'
# Managed deployment only (`enforce.merge_code`): fleetd may merge nothing
# now, a question of the ticket is open, or the mode wants a person's merge.
# The first two are deferrals that never age; the third is final.
NOT_READY = 'NOT_READY'
QUESTION_OPEN = 'QUESTION_OPEN'
PERSON_MERGES = 'PERSON_MERGES'
ENFORCE_REASONS = {
    NOT_READY: 'fleetd may not merge now (self-check or ledger); the merge '
               'waits and needs no person',
    QUESTION_OPEN: 'a question of the ticket is open; the merge waits for '
                   'the answer',
    PERSON_MERGES: 'the ticket is not in mode auto, so a person merges it',
}
# The skips a retry of a deferred merge writes no second line for.
MERGE_DEFER_CODES = (PR_UNVERIFIED, DIRECTIVE_CHANGED, NOT_READY,
                     QUESTION_OPEN, MERGE_SET_OPEN)
PR_CONTROL_REASONS = {
    PR_UNVERIFIED: 'is not in fleetd\'s verified set (not read yet, or the '
                   'read failed); the merge waits',
    PR_UNKNOWN: 'has a head or base that is not the ticket\'s branch '
                'record; no merge',
    'PR_BRANCH_CHANGED': 'matches an earlier branch record of this epoch '
                         'only; the merge waits',
    'PR_INTEGRATION': 'is the epic\'s integration pull request',
    'PR_NOT_OPEN': 'is closed, or merged outside this epoch\'s brackets',
    'PR_NUMBER_INVALID': 'is not a plain number (no leading zero); no merge',
    'PR_CLOSED': 'is closed (fleetd\'s own read); no merge',
}

_REVIEW_TERMINAL_RE = re.compile(
    r'^[^|]*\|PR-REVIEW\|pr-review\|(done|fail)\|')
_PR_NUMBER_RE = re.compile(r'[0-9]+')
# The control path's pull request number (slice 5 review, B-N2): the bash
# control set refuses a leading zero, and so does this.
_CONTROL_PR_NUMBER_RE = re.compile(r'[1-9][0-9]*')
_UTC_TS_RE = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:'
                        r'[0-9]{2}Z')


def _review_terminal(log_file, tid=''):
    """Fields 4+ of the last PR-REVIEW terminal line (`done|OK ...`), or ''.

    FLEET_CONTROL_FACTS (slice 7): the last review terminal fleetd itself
    wrote and recorded; none is '' (PR_REVIEW_NOT_OK, the merge waits for a
    person). Stricter only: a recorded `done|OK` counts only when the log's
    last review terminal is `done|OK` too, so a newer review the notes do
    not hold (the manual router, a fleetd with the flag off) still stops
    the merge."""
    if not tid and _control_lines.installed():
        return ''
    noted = _control_lines.lines(tid, _control_lines.STEP_RESULT)
    if noted is None:
        return _review_terminal_of_log(log_file)
    recorded = ''
    for entry in reversed(noted):
        line = _control_lines.as_log_line(entry)
        if _REVIEW_TERMINAL_RE.match(line):
            recorded = '|'.join(line.split('|')[3:])
            break
    if recorded.startswith('done|OK'):
        logged = _review_terminal_of_log(log_file)
        if not logged.startswith('done|OK'):
            return logged
    return recorded


def _review_terminal_of_log(log_file):
    """Fields 4+ of the log's last PR-REVIEW terminal line, or ''."""
    text = _log_text(log_file)
    if text is None:
        return ''
    for line in reversed(text.split('\n')):
        if _REVIEW_TERMINAL_RE.match(line):
            return '|'.join(line.rstrip('\r').split('|')[3:])
    return ''


def _lib_script(args, env, timeout=30, helper_id='lib-script'):
    """Run one read-only lib script; its stdout, or '' on any failure.
    `helper_id` names the script's row in `helpers.tsv`."""
    try:
        proc = _helper.run_helper(helper_id, args, capture_output=True,
                                  text=True, timeout=timeout, env=env)
    except (subprocess.TimeoutExpired, OSError):
        return ''
    return proc.stdout or ''


def _review_route(log_file, lib, env):
    """`phase-route.sh PR-REVIEW <log>`: `(ROUTE_VERDICT, ROUTE_SOURCE)`.

    The route is derived again here and not trusted from the terminal line
    (`auto-merge.sh` step 3b). A missing script reads as no verdict.
    """
    script = lib / 'phase-route.sh'
    if not script.is_file() or not log_file:
        return '', ''
    out = _lib_script(['bash', str(script), 'PR-REVIEW', str(log_file)], env,
                      helper_id='phase-route')
    found = dict(re.findall(r'^(ROUTE_[A-Z]+)=(.*)$', out, re.M))
    return found.get('ROUTE_VERDICT', ''), found.get('ROUTE_SOURCE', '')


def _pr_repo(log_file, pr, lib, env):
    """`ticket_pipeline_pr_repo <log> <pr>` (manifest-read.sh): `(status,
    repo)`. `one` names the repository the log records for the pull request,
    `none` is a log with at most one repository and no record of this
    number, `ambiguous` is a log that names more than one repository and
    does not say which holds it. A script that cannot answer is `none`."""
    script = lib / 'manifest-read.sh'
    if not script.is_file() or not log_file or not _PR_NUMBER_RE.fullmatch(
            pr or ''):
        return 'none', ''
    env = dict(env, MR_LIB=str(script), MR_LOG=str(log_file), MR_PR=pr)
    out = _lib_script(
        ['bash', '-c', 'source "$MR_LIB" >/dev/null 2>&1 && '
         'ticket_pipeline_pr_repo "$MR_LOG" "$MR_PR"'], env,
        helper_id='pr-repo')
    status, _, repo = out.strip('\n').partition('\t')
    if status == 'one' and repo.strip():
        return 'one', repo.strip()
    return ('ambiguous', '') if status == 'ambiguous' else ('none', '')


def pr_refs(log_file, lib, env):
    """`ticket_pipeline_pr_refs <log>` (manifest-read.sh): the pull requests
    of a ticket that changed several repositories, `[(repo, number), ...]`
    in the order recorded (the number as text); [] for any other ticket and
    for a pipeline without the function; None when the script did not
    answer or the log cannot be read."""
    script = lib / 'manifest-read.sh'
    if not script.is_file() or not log_file:
        return []
    out = _lib_script(
        ['bash', '-c', 'source "$MR_LIB" >/dev/null 2>&1 || exit 1; '
         'declare -f ticket_pipeline_pr_refs >/dev/null || '
         '{ echo end; exit 0; }; '
         'ticket_pipeline_pr_refs "$MR_LOG" && echo end'],
        dict(env, MR_LIB=str(script), MR_LOG=str(log_file)),
        helper_id='pr-refs')
    lines = out.splitlines()
    if not lines or lines.pop() != 'end':
        return None
    found = []
    for line in filter(None, lines):
        parts = line.split('\t')
        if len(parts) != 3 or not parts[0].isdigit():
            return None
        found.append((int(parts[0]), parts[2], parts[1]))
    return [(repo, number) for _line, repo, number in sorted(found)]


def log_pr_pair(log_file, env, lib_dir=None):
    """`(repo, number)` of the pull request the ticket log names, read as
    the merge reads it (`gather_merge_inputs`): the last
    `PR-REVIEW|checkout-pr|done|` number and `_pr_repo`'s repository for
    it. None when the log names no number or no single repository. The
    pair a give-up freezes (control-recorded-facts slice 5 review round 4,
    R4-3). Never raises."""
    try:
        lib = (Path(lib_dir) if lib_dir
               else phase_dispatch.ticket_auto_lib_dir())
        pr = _last_log_msg(log_file, '|PR-REVIEW|checkout-pr|done|')
        pr = (pr or '').strip()
        if not _PR_NUMBER_RE.fullmatch(pr) or pr.startswith('0'):
            return None
        status, repo = _pr_repo(log_file, pr, lib, env)
        if status != 'one' or not repo:
            return None
        return repo, int(pr)
    except Exception:  # noqa: BLE001 - no pair known
        return None


_ASSUMED_LINE_RE = re.compile(r'ASSUMED_AC_CHANGED=((?:[0-9?]+(?:,[0-9?]+)*)?)')
_ASSUMED_TID_RE = re.compile(r'[A-Za-z0-9][-A-Za-z0-9_]*')


def assumed_ac_changed(tid, log_file, workspace, lib, env, cwd=None,
                       timeout=30):
    """`assumed-question.sh merge-check` (agent-assumed-questions D7,
    option A): the acceptance criteria an assumption changed, read from the
    outbox beside the log and from the ticket's notes, as the bash merge
    rule reads them (`merge_assumption_reason`). A tuple of criterion
    numbers as text, `?` for one that could not be read; `()` for none;
    None when the script is missing, fails (exit 2: the outbox or the notes
    could not be read) or answers anything but its one line. Never
    raises."""
    if not tid or not _ASSUMED_TID_RE.fullmatch(tid):
        return None
    script = Path(lib) / 'assumed-question.sh'
    if not script.is_file():
        return None
    args = ['bash', str(script), 'merge-check']
    if log_file:
        args += ['--log-file', str(log_file)]
    if workspace:
        args += ['--ticket-dir', str(workspace)]
    args.append(tid)
    options = {'capture_output': True, 'text': True, 'timeout': timeout,
               'env': env}
    if cwd and Path(cwd).is_dir():
        options['cwd'] = str(cwd)
    try:
        proc = _helper.run_helper('assumed-merge', args, **options)
    except (subprocess.SubprocessError, OSError):
        return None
    lines = [line for line in (proc.stdout or '').splitlines() if line]
    if proc.returncode != 0 or len(lines) != 1:
        return None
    match = _ASSUMED_LINE_RE.fullmatch(lines[0])
    if match is None:
        return None
    return tuple(match.group(1).split(',')) if match.group(1) else ()


def assumed_workspace(tid, roots):
    """(folder, refused) for `assumed_ac_changed`, by the rule of bash
    `_aq_merge_ticket_dir`: every name `{tid}--*` (any case) that is a
    folder or a link, one or two levels under each root (links never
    entered; one path found from two roots counts once). None: (None,
    False). Exactly one real folder named `{tid}--[a-z0-9-]+`: (it, False).
    Anything else (several names, a link, another slug, a configured root
    that is missing, not a folder or cannot be read, a bad id): (None,
    True). Only an empty root ('') is skipped."""
    if not tid or not _ASSUMED_TID_RE.fullmatch(tid):
        return None, True
    prefix = f'{tid.lower()}--'  # the id is ASCII (_ASSUMED_TID_RE)
    found = []

    def scan(folder, depth):
        with os.scandir(folder) as it:
            entries = sorted(it, key=lambda e: e.name)
        for entry in entries:
            link = entry.is_symlink()
            real_dir = not link and entry.is_dir(follow_symlinks=False)
            # Matched broadly (any case folding); the answer must be ASCII.
            if (link or real_dir) and \
                    entry.name.casefold().startswith(prefix):
                if entry.path not in found:
                    found.append(entry.path)
            if real_dir and depth < 2:
                scan(entry.path, depth + 1)

    try:
        for root in roots:
            # Only an empty (unconfigured) root is skipped: a configured one
            # that is missing, not a folder or cannot be read is refused.
            if not root:
                continue
            if not os.path.isdir(root) or not os.access(root, os.X_OK):
                return None, True
            scan(os.path.realpath(root), 1)
    except OSError:
        return None, True
    if not found:
        return None, False
    if len(found) != 1:
        return None, True
    path = found[0]
    name = os.path.basename(path)
    if os.path.islink(path) or not os.path.isdir(path) or \
            not name.isascii() or not name.lower().startswith(prefix) or \
            not re.fullmatch(r'[A-Za-z0-9-]+', name[len(prefix):]):
        return None, True
    return path, False


def assumed_reason(assumed):
    """The reason text of the block, word for word the bash rule's."""
    if assumed is None:
        return (f'{ASSUMED_CHANGED_AC_PREFIX} the assumptions could not be '
                f'read requires human merge')
    return (f'{ASSUMED_CHANGED_AC_PREFIX} acceptance criteria '
            f'{",".join(assumed)} changed by an assumption (not approved by '
            f'a person) requires human merge')


def gather_merge_inputs(ctx, lib_dir=None):
    """Read every input of the merge rule (design D6). The only function of
    the merge that reads the pipeline log, the worker's env file and notes.

    A key present in `ctx` (`autonomy`, `complexity`, `merge_policy`,
    `integration_branch`) wins; else the mode, the Merge Policy and the
    integration branch come from the env file the preamble wrote
    (`ctx['ENV_FILE']`), and the class from the ticket's `notes.md`. The
    outcome label, the review terminal, the pull request number and the
    ticket branch come from the log; the review route and the pull request's
    repository from the scripts that own them.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    log_file = ctx.get('LOG_FILE') or ''
    tid = ctx.get('tid') or ''
    env = _item_env(ctx)
    file_env = phase_dispatch._parse_env_file(ctx.get('ENV_FILE') or '')
    sources = {}

    def _named(name, ctx_key, env_key):
        if ctx_key in ctx:
            sources[name] = 'ctx'
            return str(ctx.get(ctx_key) or '').strip()
        if env_key in file_env:
            sources[name] = 'env-file'
            return str(file_env[env_key]).strip()
        sources[name] = 'missing'
        return ''

    requested = _named('autonomy', 'autonomy', 'AUTONOMY')
    merge_policy = _named('merge_policy', 'merge_policy', 'MERGE_POLICY')
    integration = _named('integration_branch', 'integration_branch',
                         'INTEGRATION_BRANCH')
    if 'complexity' in ctx:
        complexity = str(ctx.get('complexity') or '').strip()
        sources['complexity'] = 'ctx'
    else:
        complexity = phase_dispatch.resolve_ticket_complexity(
            tid, ctx.get('REPOS_ROOT') or '', lib_dir=str(lib),
            tickets_root=ctx.get('tickets_root') or '')
        sources['complexity'] = 'notes'
    if not complexity:
        sources['complexity'] = 'missing'

    mode = merge_autonomy_mode(requested, log_file, lib, env=env)
    complex_allowed = (complexity == 'complex' and merge_complex_allowed(
        requested, log_file, lib, env=env))
    outcome = _last_outcome_label(log_file)
    sources['outcome'] = 'log' if outcome else 'missing'
    pr_raw = _last_log_msg(log_file, '|PR-REVIEW|checkout-pr|done|')
    sources['pr_number'] = 'log' if pr_raw else 'missing'
    ticket_branch = _recorded_ticket_branch(log_file)
    sources['ticket_branch'] = 'log' if ticket_branch else 'missing'
    control = None
    recorder = control_recorder(ctx)
    if recorder is not None:
        # FLEET_CONTROL_FACTS on (slice 5, D9): each input is the stricter
        # of fleetd's own record and today's source, and the branch the
        # live head must equal is the control record's.
        mode, complexity, complex_allowed, outcome, ticket_branch, control \
            = _control_merge_inputs(
                recorder, tid, requested, mode, complexity, complex_allowed,
                outcome, sources,
                lambda: merge_complex_allowed(requested, log_file, lib,
                                              env=env))
        # Slice 6b-D (decision 3.11, D9; review of 6b-D, D-S1): with the
        # epic's directive `verified`, fleetd's Merge Policy once a person
        # confirmed it (empty included), else the stricter of fleetd's and
        # today's (the env file's). The bash copies read the same values
        # from the facts file (branch-resolve.sh `_branch_cf_merge`).
        if control.get('directive_verified'):
            chosen = control_merge_policy(
                merge_policy, control['merge_policy'],
                control.get('directive_confirmed') is True)
            if chosen != merge_policy:
                merge_policy = chosen
                sources['merge_policy'] = 'control'
    verdict, route_source = _review_route(log_file, lib, env)
    sources['review_route'] = 'script'
    repo_status, repo = _pr_repo(log_file, pr_raw, lib, env)
    sources['repo'] = {'one': 'log', 'ambiguous': 'ambiguous'}.get(
        repo_status, 'missing')
    reviewed = reviewed_records(log_file)
    repos_root = ctx.get('REPOS_ROOT') or env.get('REPOS_ROOT') or ''
    workspace, refused = assumed_workspace(
        tid, (ctx.get('tickets_root') or '', repos_root))
    # An ambiguous or refused folder is never "no folder": blocked.
    assumed = None if refused else assumed_ac_changed(
        tid, log_file, workspace, lib, env, cwd=repos_root or None)
    sources['assumed'] = 'script' if assumed is not None else 'unreadable'
    epic = epic_child_inputs(
        tid, log_file, requested, mode, complexity, ticket_branch, control,
        ctx.get('REPOS_ROOT') or env.get('REPOS_ROOT') or '', lib, env)
    if epic is not None:
        sources['epic'] = 'manifest' if epic.get('branch') else (
            epic.get('unavailable') or 'off')
    return MergeInputs(
        tid=tid, log_file=log_file, requested=requested, mode=mode,
        merge_policy=merge_policy, integration_branch=integration,
        complexity=complexity, complex_allowed=complex_allowed,
        outcome=outcome, review_terminal=_review_terminal(log_file, tid),
        route_verdict=verdict, route_source=route_source, pr_raw=pr_raw,
        ticket_branch=ticket_branch, repo=repo, live=None, sources=sources,
        control=control, epic=epic, reviewed=reviewed, assumed=assumed,
        env=_recorded_env(log_file, ctx.get('REPOS_ROOT') or '', tid,
                          str(file_env.get('TICKET_ENV') or '').strip()))


# ── The epic-child rule (auto-mode-epic-child-merge, design D1 and D5) ──────
# The Python copy of `merge_epic_child_allowed` (lib/branch-resolve.sh). In
# `auto` mode a child's pull request into its epic branch E merges after
# review and CI whatever the epic's Merge Policy and the ticket's class or
# outcome. Local parts here (`epic_child_inputs`, read once in
# `gather_merge_inputs`); the GitHub parts in `_epic_child_judge` on the live
# read. Every input that cannot be read turns the rule off: the old rule
# decides, which never merges more. Not a security boundary: a worker that
# edits the epic manifest can name another `epic/` branch (one Linux user);
# with FLEET_CONTROL_FACTS on fleetd's verified directive closes that.
EPIC_BRANCH_RE = re.compile(r'epic/[A-Za-z0-9][A-Za-z0-9._/-]*\Z')
EPIC_PROTECTED = ('main', 'master', 'develop')
_EPIC_ID_RE = re.compile(r'_?[A-Za-z0-9][-A-Za-z0-9]*\Z')
_EPIC_MANIFEST_LIMIT = 1024 * 1024
_SHA_RE = re.compile(r'[0-9a-f]{40}\Z')
_BASE_BRANCH_RE = re.compile(
    r'^`?BASE_BRANCH`?[^\S\n]*[=:][^\S\n]*`?([^`\n]+)', re.M)
# The fixed reason words of `META|merge-rule|warn|epic-child-unavailable:`.
EPIC_BASE_UNREADABLE = 'base-unreadable'
EPIC_DEFAULT_UNREADABLE = 'default-branch-unreadable'
EPIC_MANIFEST_UNREADABLE = 'epic-manifest-unreadable'
EPIC_DIRECTIVE_NOT_VERIFIED = 'control-directive-not-verified'
# Checks of the epic child's head commit that keep the merge waiting
# (a deferral the supervisor retries) or stop it.
EPIC_CHECKS_FAILED = 'EPIC_CHECKS_FAILED'
# The same for a pull request that is not an epic child
# (merge-at-reviewed-commit, D5: CI is read for every pull request).
CHECKS_FAILING = 'CHECKS_FAILING'
EPIC_MERGE_BLOCKED = 'EPIC_MERGE_BLOCKED'


def _epic_manifest_file(repos_root, epic):
    """`$REPOS_ROOT/.ticket-auto/initiatives/<epic>/epic/manifest.json`
    (manifest-read.sh `get_epic_manifest_path`)."""
    return (Path(repos_root) / '.ticket-auto' / 'initiatives' / epic / 'epic'
            / 'manifest.json')


def epic_branch_name_ok(name):
    """D1.3: an `epic/` branch name with no `..`, `//`, trailing `/` or
    `.lock`, and none of the protected names."""
    if not isinstance(name, str) or not EPIC_BRANCH_RE.match(name):
        return False
    if '..' in name or '//' in name or name.endswith(('/', '.lock')):
        return False
    return name not in EPIC_PROTECTED


def ticket_epic(repos_root, tid):
    """`(status, epic)`: the epic whose manifest lists `tid` in `children`,
    read through the hardened reader. `status` is `one`, `none` (no epic
    lists it) or `unreadable` (a manifest or the folder could not be read,
    so the answer is not known). Step 3 of `resolve_ticket_epic`
    (manifest-read.sh), the first in name order; steps 1 and 2 (candidate
    ids, the ticket manifest's `initiative`) are not asked, so fleetd can
    only miss an epic bash finds, and then the old rule decides."""
    if not repos_root or not isinstance(tid, str) or not _EPIC_ID_RE.match(
            tid):
        return 'unreadable', ''
    base = Path(repos_root) / '.ticket-auto' / 'initiatives'
    try:
        if base.is_symlink():
            return 'unreadable', ''
        names = sorted(e.name for e in os.scandir(base)
                       if e.is_dir(follow_symlinks=False))
    except FileNotFoundError:
        return 'none', ''
    except OSError:
        return 'unreadable', ''
    unread = False
    for name in names:
        if name.startswith('_') or not _EPIC_ID_RE.match(name):
            continue
        manifest = _epic_manifest_file(repos_root, name)
        if manifest.parent.is_symlink():
            continue
        try:
            res = worker_file.read_json_path(
                str(manifest), limit=_EPIC_MANIFEST_LIMIT)
        except Exception:  # noqa: BLE001 - not known
            unread = True
            continue
        if not res.ok:
            # No manifest (or no epic folder) is not an epic; anything else
            # the reader refused is not known.
            if res.reason != worker_file.ABSENT:
                unread = True
            continue
        children = res.data.get('children')
        if isinstance(children, list) and tid in children:
            return 'one', name
    return ('unreadable' if unread else 'none'), ''


def epic_manifest_branch(repos_root, epic):
    """The epic manifest's `branch` (a string, maybe ''), or None when the
    manifest cannot be read or `branch` is not a string."""
    path = _epic_manifest_file(repos_root, epic)
    try:
        res = worker_file.read_json_path(str(path),
                                         limit=_EPIC_MANIFEST_LIMIT)
    except Exception:  # noqa: BLE001
        return None
    if not res.ok:
        return None
    value = res.data.get('branch')
    if value is None:
        return ''
    return value if isinstance(value, str) else None


def project_base_branch(repos_root):
    """`BASE_BRANCH` of the tickets root `CLAUDE.md` (`claude_md_field`'s
    grammar, first match), or ''. Never the environment: for a child the
    env file's BASE_BRANCH is the epic branch itself. Only ever stricter."""
    if not repos_root:
        return ''
    path = Path(repos_root) / 'CLAUDE.md'
    try:
        res = worker_file.read_text_path(str(path))
    except Exception:  # noqa: BLE001
        return ''
    if not res.ok:
        return ''
    text = res.data if isinstance(res.data, str) else ''
    found = _BASE_BRANCH_RE.search(text)
    return found.group(1).rstrip() if found else ''


def _log_branch_context(log_file):
    """`(integration, ticket)` of the last `META|branch-context` line."""
    fields = {}
    for field in _last_log_msg(log_file, '|META|branch-context|info|').split(
            ';'):
        key, sep, value = field.partition('=')
        if sep and key.strip() not in fields:
            fields[key.strip()] = value.strip()
    return fields.get('integration', ''), fields.get('ticket', '')


def worst_outcome(log_file):
    """`Hard`, `Rough`, `Smooth` (every label exactly Smooth) or `unknown`
    (no label, or one that is none of the three): `_mec_worst_outcome`."""
    text = _log_text(log_file)
    if text is None:
        return 'unknown'
    seen = set()
    for line in text.split('\n'):
        parts = line.split('|')
        if len(parts) >= 5 and parts[1:4] == ['META', 'outcome-label',
                                              'info']:
            label = '|'.join(parts[4:])
            seen.add(label if label in ('Hard', 'Rough', SMOOTH)
                     else 'other')
    if 'Hard' in seen:
        return 'Hard'
    if 'Rough' in seen:
        return 'Rough'
    if 'other' in seen or SMOOTH not in seen:
        return 'unknown'
    return SMOOTH


def epic_child_inputs(tid, log_file, requested, mode, complexity,
                      ticket_branch, control, repos_root, lib=None,
                      env=None):
    """The local half of the epic-child rule, in bash's order (D1.1 to
    D1.5 without the GitHub reads). None when the rule does not apply (the
    mode, not an epic child, a protected or wrong branch, no ticket
    branch); `{'branch': '', 'unavailable': <reason>}` when it is off
    because a read failed; else `{'branch': E, 'unavailable': '', 'class',
    'outcome'}`. Never raises."""
    try:
        return _epic_child_inputs(tid, log_file, requested, mode, complexity,
                                  ticket_branch, control, repos_root, lib,
                                  env)
    except Exception:  # noqa: BLE001 - fail closed: the old rule decides
        return None


def _epic_child_inputs(tid, log_file, requested, mode, complexity,
                       ticket_branch, control, repos_root, lib, env):
    # 1. Mode: requested, effective and fleetd's (folded into `mode`).
    if requested != 'auto' or mode != 'auto':
        return None
    if _log_text(log_file) is None:
        return None
    if effective_autonomy(log_file, lib, env=env) != 'auto':
        return None
    integration, _ticket = _log_branch_context(log_file)

    def off(reason):
        return {'branch': '', 'unavailable': reason}

    # 2. The epic branch, from the epic manifest.
    status, epic = ticket_epic(repos_root, tid)
    if status != 'one':
        return off(EPIC_MANIFEST_UNREADABLE) if (
            status == 'unreadable' and integration) else None
    branch = epic_manifest_branch(repos_root, epic)
    if not branch:
        return off(EPIC_MANIFEST_UNREADABLE) if integration else None
    if integration and integration != branch:
        return None
    # 3. An epic branch, never a protected one.
    if not epic_branch_name_ok(branch):
        return None
    if project_base_branch(repos_root) == branch:
        return None
    # 4. Control facts: fleetd's verified directive, for this branch.
    if control is not None and not (
            control.get('loaded') and control.get('directive_verified')
            and control.get('directive_integration') == branch):
        return off(EPIC_DIRECTIVE_NOT_VERIFIED)
    # 5. The ticket branch (with control facts on, fleetd's record).
    if not ticket_branch or ticket_branch == branch:
        return None
    return {'branch': branch, 'unavailable': '',
            'class': complexity if complexity in ('simple', 'complex')
            else 'unknown',
            'outcome': worst_outcome(log_file)}


def epic_candidate(inputs):
    """Whether the rule's local half holds, so the live read decides."""
    return bool((inputs.epic or {}).get('branch'))


def _epic_child_judge(inputs):
    """`(allowed, unavailable reason)` on the live read (D1.5, D1.3, and
    the security review of slice 1): every part below must hold, read from
    GitHub by fleetd, never from a caller. Pure."""
    epic = inputs.epic or {}
    branch = epic.get('branch') or ''
    if not branch:
        return False, epic.get('unavailable') or ''
    live = inputs.live
    if live is None:
        return False, ''
    base, head = live.get('base') or '', live.get('head') or ''
    if not base or not head:
        return False, EPIC_BASE_UNREADABLE
    if base != branch or head == branch or head != inputs.ticket_branch:
        return False, ''
    # A fork's pull request whose head has the same name is never ours:
    # isCrossRepository must be exactly false.
    if live.get('cross') is not False:
        return False, ''
    # The merge is bound to the commit judged here (--match-head-commit).
    if not _SHA_RE.match(live.get('oid') or ''):
        return False, ''
    default = live.get('default')
    if not default:
        return False, EPIC_DEFAULT_UNREADABLE
    if default == branch:
        return False, ''
    return True, ''


def epic_child_allowed(inputs):
    """The epic-child rule (D5): True only when the local half held and
    the live read shows a pull request of this repository from the ticket
    branch into E, at a known commit, with E not the default branch."""
    return _epic_child_judge(inputs)[0]


def _control_merge_inputs(recorder, tid, requested, mode, complexity,
                          complex_allowed, outcome, sources, allowed=None):
    """The merge inputs with fleetd's control facts folded in (slice 5,
    D9). Only ever stricter: a control mode stricter than today's wins; a
    control class `complex` wins over `simple`; a control outcome that is not
    `Smooth` is the outcome (every label control recorded, so a label a
    worker deleted from the log still counts, F5); a complex ticket merges
    by policy only when the control mode, if any, is `auto` and every
    control outcome is `Smooth`. The ticket branch is the control `branch`
    record's `ticket`, '' when fleetd holds none. Facts not read yet change
    none of the first four and leave the branch empty. `allowed` asks
    today's complex rule (`merge_complex_allowed`) for a class control
    raised to `complex`, as the bash copies do."""
    facts = None
    try:
        facts = recorder.merge_facts(tid)
    except Exception:  # noqa: BLE001 - not read: the merge waits
        facts = None
    if not isinstance(facts, dict):
        sources['ticket_branch'] = 'control-missing'
        return (mode, complexity, complex_allowed, outcome, '',
                {'loaded': False, 'branch': '', 'integration': '',
                 'base': '', 'epoch_since': '',
                 'directive_verified': False, 'merge_policy': '',
                 'directive_confirmed': False})
    cmode = facts.get('mode') if facts.get('mode') in AUTO_MERGE_MODES + (
        'manual',) else ''
    if cmode and requested and _autonomy_rank(cmode) > _autonomy_rank(mode):
        mode = cmode
        sources['mode'] = 'control'
    if facts.get('class') == 'complex' and complexity != 'complex':
        complexity = 'complex'
        sources['complexity'] = 'control'
        try:
            complex_allowed = bool(allowed()) if allowed else False
        except Exception:  # noqa: BLE001 - the complex rule stands
            complex_allowed = False
    outcomes = [str(o) for o in facts.get('outcomes') or []]
    bad = [o for o in outcomes if o != SMOOTH]
    if bad and outcome in ('', SMOOTH):
        outcome = bad[0]
        sources['outcome'] = 'control'
    if complex_allowed and ((cmode and cmode != 'auto') or bad):
        complex_allowed = False
    branch = facts.get('branch') if isinstance(facts.get('branch'),
                                               dict) else {}
    ticket_branch = str(branch.get('ticket') or '')
    sources['ticket_branch'] = 'control' if ticket_branch else (
        'control-missing')
    since = facts.get('epoch_since')
    verified, merge_policy, confirmed = _control_directive_merge(
        facts.get('directive'))
    # The epic-child rule (auto-mode-epic-child-merge, D1.4) needs the
    # integration branch of the verified directive itself.
    dintegration = ''
    if verified:
        value = facts['directive'].get('integration')
        dintegration = value if isinstance(value, str) else ''
    bext = facts.get('branch_ext')
    return (mode, complexity, complex_allowed, outcome, ticket_branch,
            {'loaded': True, 'branch': ticket_branch,
             'integration': str(branch.get('integration') or ''),
             'base': str(branch.get('base') or ''),
             # environment-branches: `{'env', 'source'}` or None (an older
             # log: both unknown).
             'branch_ext': (dict(bext) if isinstance(bext, dict)
                            and set(bext) == {'env', 'source'} else None),
             'epoch_since': since if isinstance(since, str) else '',
             'directive_verified': verified, 'merge_policy': merge_policy,
             'directive_confirmed': confirmed,
             'directive_integration': dintegration,
             'reviewed': control_reviewed_facts(facts.get('reviewed'))})


def control_reviewed_seen(ctx, inputs):
    """merge-at-reviewed-commit (D7), flag on: the pull request's reviewed
    fact once `inputs.live` holds fleetd's own read of its head commit and
    base. When the fact is not of the review's record yet (the read the
    review's reap planned has not landed, or the limits left it out),
    fleetd's live read is that read: the recorder's `reviewed_seen` records
    `match` or `stale` for the record, and `inputs.control['reviewed']` is
    taken again. A fact already of the record stands (a first `stale` is
    never made `match`). A recorder without the hook (an older one, a test
    stub) changes nothing. Never raises."""
    if inputs.control is None or not isinstance(inputs.reviewed, dict):
        return inputs
    recorder = ctx.get('control_facts')
    seen = getattr(recorder, 'reviewed_seen', None)
    live = inputs.live or {}
    record = None
    if _REVIEWED_NUMBER_RE.fullmatch(str(inputs.pr_raw or '')):
        record = _reviewed_pick(inputs.reviewed, inputs.repo, inputs.pr_raw)
    if (seen is None or record is None or not inputs.repo
            or not _SHA_RE.fullmatch(str(live.get('oid') or ''))
            or not _REVIEWED_NUMBER_RE_STRICT.fullmatch(str(inputs.pr_raw))):
        return inputs
    if control_reviewed(inputs.control, inputs.repo, inputs.pr_raw) == record:
        return inputs
    try:
        seen(inputs.tid, inputs.repo, int(inputs.pr_raw), record[0],
             record[1], str(live.get('oid')), str(live.get('base') or ''),
             inactive_ok=bool(ctx.get('merge_retry')))
        facts = recorder.merge_facts(inputs.tid)
    except Exception:  # noqa: BLE001 - no fact: back to review
        return inputs
    if not isinstance(facts, dict):
        return inputs
    control = dict(inputs.control)
    control['reviewed'] = control_reviewed_facts(facts.get('reviewed'))
    return inputs._replace(control=control)


def control_reviewed_facts(value):
    """`merge_facts`' `reviewed` (merge-at-reviewed-commit, D7: fleetd's
    own read of each pull request's head commit and base at the PR-REVIEW
    boundary) as `control['reviewed']`: a list of `(repo, number, (commit,
    base))` or `(repo, number, 'stale')`, in record order. An entry of
    another shape is left out, so it never counts as a match."""
    out = []
    for item in value if isinstance(value, (list, tuple)) else ():
        if not isinstance(item, (list, tuple)) or len(item) not in (3, 4):
            continue
        repo, number = item[0], item[1]
        if not (isinstance(repo, str) and _REVIEWED_REPO_RE.fullmatch(repo)
                and _REVIEWED_NUMBER_RE.fullmatch(str(number))):
            continue
        if len(item) == 3:
            if item[2] == 'stale':
                out.append((repo, str(number), 'stale'))
            continue
        commit, base = item[2], item[3]
        if (isinstance(commit, str) and _SHA_RE.fullmatch(commit)
                and isinstance(base, str)
                and _REVIEWED_BASE_RE.fullmatch(base)):
            out.append((repo, str(number), (commit, base)))
    return out


# The Merge Policy values fleetd's facts may carry (facts.MERGE_POLICIES
# plus empty: no directive).
_CONTROL_MERGE_POLICIES = ('', 'manual', 'on-all-children-done')


def _control_directive_merge(directive):
    """`(verified, merge_policy, confirmed)` from `merge_facts`'
    `directive` (slice 6b-D, decision 3.11): `(True, value, confirmed)`
    only for the state `verified` with a known Merge Policy, else
    `(False, '', False)` and today's value stands. `confirmed` is True only
    for `confirmed is True`. The bash twin is `_control_facts_directive_check`
    plus `_branch_cf_take` (control-facts.sh, branch-resolve.sh);
    `table-control.tsv` holds them together."""
    if not isinstance(directive, dict) or directive.get('state') != 'verified':
        return False, '', False
    value = directive.get('merge_policy')
    value = '' if value is None else value
    if not isinstance(value, str) or value not in _CONTROL_MERGE_POLICIES:
        return False, '', False
    return True, value, (directive.get('confirmed') is True
                         and _control_directive_parent_ok(directive))


def _control_directive_parent_ok(directive):
    """Round R (R-S1): a confirm counts for the ticket only while its
    parent as fleetd knows it (`parent`: '' none, the link's epic, or the
    epic a later fetch named) is empty or the confirmed epic (`epic`).
    `merge_facts` gives both (`facts.directive_parent_ok` gates
    `confirmed` there already); a dict without `parent` is the link's own.
    The bash twin is `_branch_cf_confirmed` (branch-resolve.sh)."""
    parent = directive.get('parent', directive.get('epic'))
    if parent is None or parent == '':
        return True
    return isinstance(parent, str) and parent == directive.get('epic')


def _merge_policy_rank(value):
    """Strictness of a Merge Policy: '' < on-all-children-done < manual; a
    value outside the table (today's only: fleetd's are checked) is the
    strictest, so it is never replaced before a confirm."""
    return {'': 0, 'on-all-children-done': 1, 'manual': 2}.get(value, 3)


def control_merge_policy(today, control, confirmed):
    """The Merge Policy the merge rule uses with a verified directive
    (review of 6b-D, D-S1; D9): fleetd's once a person confirmed it, else
    the stricter of fleetd's and today's, today's on a tie. The bash twin
    is `_branch_cf_merge` (branch-resolve.sh)."""
    if confirmed:
        return control
    if _merge_policy_rank(control) > _merge_policy_rank(today):
        return control
    return today


def control_recorder(ctx):
    """The recorder a merge entry point judges by, or None for today's
    inputs: None with the flag off, and None when the ledger faulted before
    fleetd read it once (D4; slice 5 review R2-3). A recorder that cannot
    answer the question is kept (the stricter reading)."""
    recorder = (ctx or {}).get('control_facts')
    if recorder is None:
        return None
    try:
        if recorder.faulted_unread() is True:
            return None
    except Exception:  # noqa: BLE001 - unknown: keep the control facts
        pass
    return recorder


def directive_before_merge(ctx, timeout=120, force=False):
    """FLEET_CONTROL_FACTS on (slice 6a, design D8 "always before the merge
    step"): fetch the ticket's parent epic and its Branch Directive and
    record it, through `Recorder.directive_before_merge`; a ticket or epic
    checked within FLEET_DIRECTIVE_CHECK_SECS is not fetched again unless
    `force` (slice 6b's hook for a fresh fetch). The answer is returned
    for the caller's log and tests; the merge decides on the recorded
    change episode instead (`directive_merge_skip`, slice 6b-B2), which
    this fetch brings up to date (a running child fleetd never fetched
    gets its first fetch here). None with the flag off, a recorder
    without the call, or any failure. Never raises."""
    recorder = control_recorder(ctx)
    tid = (ctx or {}).get('tid')
    fetch = getattr(recorder, 'directive_before_merge', None)
    if fetch is None or not isinstance(tid, str) or not tid:
        return None
    try:
        timeout = max(1, min(int(timeout), 30))
        if force:
            return fetch(tid, timeout=timeout, force=True)
        return fetch(tid, timeout=timeout)
    except Exception:  # noqa: BLE001 - a fetch never stops a merge
        return None


def directive_merge_skip(ctx):
    """FLEET_CONTROL_FACTS on (slice 6b-B2): the reason fleetd must not
    merge the ticket's pull request because its epic's Branch Directive
    changed to a looser one that waits for a person
    (`Recorder.directive_merge_pending`), else ''. Read from the recorder
    by the ticket's recorded epic link, active or not, so a retried
    deferred merge is judged too. '' with the flag off, a recorder without
    the call, or any failure (the hold itself still stands). Only the
    checked epic id and the episode reach the reason."""
    recorder = control_recorder(ctx)
    tid = (ctx or {}).get('tid')
    ask = getattr(recorder, 'directive_merge_pending', None)
    if ask is None or not isinstance(tid, str) or not tid:
        return ''
    try:
        found = ask(tid)
    except Exception:  # noqa: BLE001 - not known: the hold decides
        return ''
    if not found:
        return ''
    epic, episode = found[0], found[1]
    return (f"epic {epic}'s Branch Directive changed (episode {episode}) "
            f"and waits for a person to confirm it; fleetd merges none of "
            f"its children until then")


def _note_generation(ctx):
    """`{'generation': n}` for a merge-attempt note, or {} when the ctx
    holds no plain generation."""
    value = (ctx or {}).get('generation')
    if isinstance(value, str) and value.isdigit():
        value = int(value)
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        return {'generation': value}
    return {}


def control_pr_check(recorder, inputs, timeout=120, inactive_ok=False):
    """Whether the merge may use its pull request (slice 5, D9): `(code,
    found)` from `recorder.verify_for_use`. A pull request whose repository
    the log does not name cannot be paired, so it is never in the control
    set (`PR_UNVERIFIED`). A number with a leading zero is
    `PR_NUMBER_INVALID`, as the bash control set reads it. A read whose
    result fleetd dropped (`PR_DROPPED`: the ticket went inactive or its
    epoch changed during the read) is `PR_UNVERIFIED`, never the read's
    code."""
    if _PR_NUMBER_RE.fullmatch(inputs.pr_raw or '') and not (
            _CONTROL_PR_NUMBER_RE.fullmatch(inputs.pr_raw)):
        return 'PR_NUMBER_INVALID', None
    if not inputs.repo or not _PR_NUMBER_RE.fullmatch(inputs.pr_raw or ''):
        return PR_UNVERIFIED, None
    try:
        code, found = recorder.verify_for_use(
            inputs.tid, inputs.repo, int(inputs.pr_raw),
            timeout=min(timeout, 30), inactive_ok=inactive_ok)
    except Exception:  # noqa: BLE001 - not judged: the merge waits
        return PR_UNVERIFIED, None
    if not isinstance(code, str) or code == PR_DROPPED:
        return PR_UNVERIFIED, None
    return code, found if isinstance(found, dict) else None


def _skip(code, reason):
    return MergeDecision(MERGE_SKIP, code, reason)


def decide_merge(inputs):
    """The merge rule (design D6). Pure: reads `inputs` and nothing else.

    Returns `MergeDecision(action, code, reason)`: `merge`, `skip`,
    `observed` (the pull request is merged already) or `live` (every local
    rule holds and the pull request must be read from GitHub first; call
    again with `inputs.live` filled). Rule for rule `auto-merge.sh`, in its
    order; every miss skips, never merges. A value that could not be read is
    `MERGE_INPUT_MISSING` and names the input.

    The mode: `inputs.requested` is the mode the run asked for and
    `inputs.mode` the stricter of it and the log's (`merge_autonomy_mode`),
    so a ticket started in `manual` and restarted in `auto` is not merged.
    A complex ticket merges only with `inputs.complex_allowed`
    (`merge_complex_allowed`). ANY Merge Policy means a person merges.

    The pull request number is agent-written: it must be a bare number, and
    the live head must equal the ticket's recorded branch (Track 0.1). An
    integration pull request is one whose head is the epic branch; a ticket
    pull request that only targets it merges as usual.

    An acceptance criterion an assumption changed (`inputs.assumed`, D7 of
    agent-assumed-questions) is a person's merge, right after the mode and
    before the epic-child rule.

    An epic child in `auto` mode (auto-mode-epic-child-merge, D5): while
    `inputs.live` is None the Merge Policy, class and outcome skips wait;
    with the live read `epic_child_allowed` says whether they apply at all.

    Last, an open pull request merges only at the commit its passing review
    recorded (merge-at-reviewed-commit, `reviewed_check`): a re-review code
    (`REVIEWED_REREVIEW_CODES`) or REVIEWED_HEAD_UNREADABLE is a skip.
    """
    if not inputs.requested:
        return _skip(MERGE_INPUT_MISSING, 'autonomy')
    if inputs.mode not in AUTO_MERGE_MODES:
        return _skip(MERGE_NOT_ELIGIBLE, f'autonomy={inputs.mode or "unset"}')
    # agent-assumed-questions D7 (option A), before the epic-child rule as
    # in `merge_blocked_reason`: a criterion an assumption changed, or one
    # that could not be read, is a person's merge.
    if inputs.assumed is None or inputs.assumed:
        return _skip('MERGE_AUTHORIZATION', assumed_reason(inputs.assumed))
    # environment-branches (owner decision Q2), right after it as in
    # `merge_blocked_reason`: an environment ticket waits for a person in
    # every mode, and no epic rule or Merge Policy loosens it.
    if inputs.env is None or inputs.env:
        return _skip('MERGE_AUTHORIZATION', ENV_TICKET_REASON.format(
            env='unreadable' if inputs.env is None else inputs.env))
    deferred = epic_candidate(inputs) and (
        inputs.live is None or epic_child_allowed(inputs))
    if not deferred:
        skipped = _policy_class_outcome_skip(inputs)
        if skipped is not None:
            return skipped
    if not inputs.review_terminal.startswith('done|OK'):
        return _skip(PR_REVIEW_NOT_OK,
                     'latest PR review terminal is not done|OK')
    if (inputs.route_verdict != 'OK'
            or inputs.route_source != 'phase-result'):
        return _skip(PR_REVIEW_NOT_OK,
                     f'PR review route is not OK from a parsed PHASE_RESULT '
                     f'({inputs.route_source or "no route"})')
    if not inputs.pr_raw:
        return _skip(MERGE_INPUT_MISSING, 'PR number')
    if not _PR_NUMBER_RE.fullmatch(inputs.pr_raw):
        return _skip('PR_NUMBER_INVALID',
                     f'recorded PR number {inputs.pr_raw!r} is not numeric')
    if inputs.control is not None and not inputs.control.get('loaded'):
        return _skip(PR_UNVERIFIED,
                     f'PR {inputs.pr_raw}: fleetd\'s facts are not read yet; '
                     f'the merge waits')
    if not inputs.ticket_branch:
        if inputs.control is not None:
            return _skip('PR_BRANCH_UNRECORDED',
                         f'no control branch record to check PR '
                         f'{inputs.pr_raw} against')
        return _skip('PR_BRANCH_UNRECORDED',
                     f'no ticket branch in META|branch-context to check PR '
                     f'{inputs.pr_raw} against')
    if (inputs.sources or {}).get('repo') == 'ambiguous':
        # More than one repository in the log and none of them recorded for
        # this pull request: with no --repo, gh would pick the repository
        # the process stands in.
        return _skip(MERGE_INPUT_MISSING, 'repo')
    if inputs.live is None:
        return MergeDecision(MERGE_LIVE, '', '')
    head = inputs.live.get('head') or ''
    if not head:
        # Cannot establish whose pull request this is. A merge is not
        # undoable by the pipeline, so refusing is the only safe reading.
        return _skip('PR_HEAD_UNREADABLE',
                     f'could not read PR {inputs.pr_raw} head ref')
    integration = [b for b in (inputs.integration_branch, (
        inputs.control or {}).get('integration')) if b]
    if head in integration:
        return _skip('INTEGRATION_PR_GUARD',
                     f'{inputs.pr_raw} is an integration PR')
    if head != inputs.ticket_branch:
        return _skip('PR_HEAD_MISMATCH',
                     f'PR {inputs.pr_raw} head {head!r} is not this '
                     f'ticket\'s branch {inputs.ticket_branch!r}')
    if inputs.control is not None:
        control = _control_live_skip(inputs)
        if control is not None:
            return control
    state = (inputs.live.get('state') or '').upper()
    if state == 'MERGED':
        if inputs.control is not None:
            earlier = _control_merged_skip(inputs)
            if earlier is not None:
                return earlier
        return MergeDecision(MERGE_OBSERVED, '', f'PR {inputs.pr_raw}')
    if state == 'CLOSED':
        return _skip('PR_CLOSED', f'PR {inputs.pr_raw} is closed')
    # merge-at-reviewed-commit (D4): only the commit the passing review
    # recorded, on the base it recorded. A re-review code is a skip the
    # route sends back to the PR review (REVIEWED_REREVIEW_CODES).
    reviewed = reviewed_check(inputs)
    if reviewed == REVIEWED_HEAD_UNREADABLE:
        return _skip(reviewed, f'could not read PR {inputs.pr_raw} head '
                               f'commit')
    if reviewed in REVIEWED_REREVIEW_CODES:
        return _skip(reviewed, _reviewed_reason(inputs, reviewed))
    return MergeDecision(MERGE, '', f'PR {inputs.pr_raw}')


def _reviewed_reason(inputs, code):
    """What differs, as `auto-merge.sh` step 5a words it (fixed text, a
    commit and branch names that passed their checks): `PR <n> head <12>
    is not the reviewed commit <12> on <base>`, `PR <n> base <b> is not
    the reviewed base <b>`, `PR <n> head <12> is not the commit fleetd
    read after the review` (the record is the live pair, fleetd's own
    fact differs) or `PR <n>: no commit recorded by the latest review`."""
    live = inputs.live or {}
    record = _reviewed_pick(inputs.reviewed, inputs.repo, inputs.pr_raw)
    if code == REVIEWED_COMMIT_UNRECORDED or record is None:
        return (f'PR {inputs.pr_raw}: no commit recorded by the latest '
                f'review')
    head = _sha_text(live.get('oid') or '')
    if code == REVIEWED_BASE_MOVED:
        return (f'PR {inputs.pr_raw} base {_ref_text(live.get("base"))} is '
                f'not the reviewed base {_ref_text(record[1])}')
    if record == (live.get('oid'), live.get('base')):
        return (f'PR {inputs.pr_raw} head {head} is not the commit fleetd '
                f'read after the review')
    return (f'PR {inputs.pr_raw} head {head} is not the reviewed commit '
            f'{record[0][:12]} on {_ref_text(record[1])}')


def _policy_class_outcome_skip(inputs):
    """The Merge Policy, class and outcome rules, in `auto-merge.sh`'s
    order: the skip, or None when all three hold."""
    if inputs.merge_policy:
        return _skip('MERGE_AUTHORIZATION',
                     f'epic Branch Directive Merge Policy: '
                     f'{inputs.merge_policy} requires human merge')
    if not inputs.complexity:
        return _skip(MERGE_INPUT_MISSING, 'complexity')
    if inputs.complexity != 'simple' and not (
            inputs.complexity == 'complex' and inputs.complex_allowed):
        return _skip(MERGE_NOT_ELIGIBLE, f'complexity={inputs.complexity}')
    if not inputs.outcome:
        return _skip(MERGE_INPUT_MISSING, 'outcome label')
    if inputs.outcome != SMOOTH:
        return _skip(MERGE_NOT_ELIGIBLE, f'outcome={inputs.outcome}')
    return None


def env_table():
    """`REPO_ENV_BRANCHES` of fleetd's own environment, parsed
    (environment-branches)."""
    return _env_branches.parse(os.environ.get('REPO_ENV_BRANCHES', ''))[0]


def control_bases(repo, control, table=None):
    """The bases a pull request of the ticket in `repo` may have, by the
    control branch record (environment-branches): today's base or
    integration branch, or, in an environment repo, the repo's own branch
    for the ticket. Sorted."""
    control = control or {}
    ext = control.get('branch_ext')
    if not (isinstance(ext, dict) and set(ext) == {'env', 'source'}):
        ext = None
    return sorted(_env_branches.allowed_bases(
        repo or '', str(control.get('base') or ''),
        str(control.get('integration') or ''),
        ext['source'] if ext else None, ext['env'] if ext else None,
        env_table() if table is None else table))


def _control_live_skip(inputs):
    """FLEET_CONTROL_FACTS on (slice 5 review, S1): the live read must
    show a pull request from the ticket's own repository whose base is the
    control branch record's base or integration branch (in an environment
    repo: `control_bases`). A value the read did not give is a skip, never
    a merge."""
    if inputs.live.get('cross') is not False:
        return _skip(PR_UNKNOWN,
                     f'PR {inputs.pr_raw} is from another repository, or '
                     f'that could not be read')
    control = inputs.control or {}
    bases = control_bases(inputs.repo, control)
    base = inputs.live.get('base') or ''
    if not bases or base not in bases:
        return _skip(PR_BASE_MISMATCH,
                     f'PR {inputs.pr_raw} base {base or "(unread)"!r} is '
                     f'not the control branch record\'s '
                     f'({", ".join(bases) or "none recorded"})')
    return None


def _control_merged_skip(inputs):
    """FLEET_CONTROL_FACTS on (slice 5 review, S2): a merged pull request
    counts as this ticket's merge only when it was merged at or after the
    current epoch began. Merged earlier, or either time unknown, is a skip,
    never "already merged"."""
    merged_at = inputs.live.get('merged_at') or ''
    since = (inputs.control or {}).get('epoch_since') or ''
    if not (_UTC_TS_RE.fullmatch(merged_at) and _UTC_TS_RE.fullmatch(since)):
        return _skip(MERGE_INPUT_MISSING,
                     f'mergedAt of PR {inputs.pr_raw} or the epoch start '
                     f'(merged {merged_at or "unread"}, epoch since '
                     f'{since or "unknown"})')
    if merged_at < since:
        return _skip(PR_MERGED_EARLIER,
                     f'PR {inputs.pr_raw} was merged at {merged_at}, before '
                     f'this epoch began ({since})')
    return None


def _repo_args(inputs):
    return ['--repo', inputs.repo] if inputs.repo else []


def _pr_name(inputs):
    """As `facts.MERGE_SEEN` reads it."""
    return '%s#%s' % (inputs.repo, inputs.pr_raw)


# The fields the live read always asks for (auto-mode-epic-child-merge, D5:
# the base too; merge-at-reviewed-commit: the head commit too), and the
# extra ones with FLEET_CONTROL_FACTS on.
_LIVE_FIELDS = 'headRefName,state,baseRefName,headRefOid'
_CONTROL_LIVE_FIELDS = 'isCrossRepository,mergedAt'


def read_pr_live(inputs, ctx, timeout=120):
    """The pull request's head ref, state, base and head commit (`head`,
    `state`, `base`, `oid`; `oid` '' when it is not a string), read from
    GitHub now. With FLEET_CONTROL_FACTS on (`inputs.control` set) also
    whether it is from another repository and when it was merged: `cross`
    (None when not a boolean) and `merged_at`. For an epic child
    (`epic_candidate`) also `cross` and, once base and head fit the rule,
    the repository's default branch (`default`, '' when it could not be
    read)."""
    fields = _LIVE_FIELDS
    if inputs.control is not None:
        fields += ',' + _CONTROL_LIVE_FIELDS
    epic = epic_candidate(inputs)
    if epic and 'isCrossRepository' not in fields:
        fields += ',isCrossRepository'
    env = _item_env(ctx, {'kind': 'auto_merge'})
    out = _gh(['pr', 'view', inputs.pr_raw] + _repo_args(inputs)
              + ['--json', fields], timeout, env)
    try:
        data = json.loads(out) if out else {}
    except ValueError:
        data = {}
    if not isinstance(data, dict):
        data = {}
    live = {'head': str(data.get('headRefName') or ''),
            'state': str(data.get('state') or ''),
            'base': str(data.get('baseRefName') or '')}
    oid = data.get('headRefOid')
    live['oid'] = oid if isinstance(oid, str) else ''
    if inputs.control is not None or epic:
        cross = data.get('isCrossRepository')
        live['cross'] = cross if isinstance(cross, bool) else None
    if inputs.control is not None:
        live['merged_at'] = str(data.get('mergedAt') or '')
    if epic:
        branch = inputs.epic['branch']
        live['default'] = ''
        if (live['base'] == branch and live['head']
                and live['head'] != branch):
            live['default'] = read_default_branch(inputs.repo, env,
                                                  min(timeout, 30))
    return live


def read_default_branch(repo, env, timeout=30):
    """The repository's default branch (`gh repo view --json
    defaultBranchRef`; no repository: gh's current one), or '' when it could
    not be read or is not one plain word."""
    out = _gh(['repo', 'view'] + ([repo] if repo else [])
              + ['--json', 'defaultBranchRef'], timeout, env)
    try:
        data = json.loads(out) if out else {}
    except ValueError:
        return ''
    ref = data.get('defaultBranchRef') if isinstance(data, dict) else None
    name = ref.get('name') if isinstance(ref, dict) else None
    if not isinstance(name, str) or not re.fullmatch(r'\S+', name):
        return ''
    return name


def epic_merge_decision_blocked(log_file):
    """True when the review's latest `PR-REVIEW|merge-decision` line is
    `done|blocked:…` or the log cannot be read: an epic child is then not
    merged, as `auto-merge.sh` `_am_epic_gate` decides. No such line is not
    blocked."""
    text = _log_text(log_file)
    if text is None:
        return True
    last = ''
    for line in text.split('\n'):
        parts = line.split('|', 4)
        if len(parts) >= 4 and parts[1] == 'PR-REVIEW' \
                and parts[2] == 'merge-decision':
            last = parts[3] + '|' + (parts[4] if len(parts) > 4 else '')
    return last.startswith('done|blocked:')


def epic_checks(inputs, ctx, timeout=120):
    """CI of an epic child's pull request before fleetd merges it (the
    security review of slice 1): `gh pr checks --json name,state,bucket`,
    judged as `pr-merge-gate.sh` step 2 and `pr-set-merge.sh` judge it.
    `(code, why)`: `('', '')` every check passed or was skipped, or the
    pull request has none (gh's own `no checks reported` message);
    MERGE_SET_OPEN while checks run or cannot be read (a deferral the
    supervisor retries); EPIC_CHECKS_FAILED when one did not pass."""
    args = ['gh', 'pr', 'checks', inputs.pr_raw] + _repo_args(inputs) + [
        '--json', 'name,state,bucket']
    env = dict(_item_env(ctx, {'kind': 'auto_merge'}))
    env['GH_PROMPT_DISABLED'] = '1'
    env['GH_PAGER'] = 'cat'
    try:
        proc = _helper.run_helper('gh', args, capture_output=True, text=True,
                                  timeout=min(timeout, 60), env=env)
    except (subprocess.TimeoutExpired, OSError):
        return MERGE_SET_OPEN, 'its checks could not be read; the merge waits'
    out = (proc.stdout or '').strip()
    if not out and re.fullmatch(r"no checks reported on the '[^']*' branch",
                                (proc.stderr or '').strip()):
        return '', ''
    try:
        data = json.loads(out)
    except ValueError:
        data = None
    if not isinstance(data, list):
        return MERGE_SET_OPEN, 'its checks could not be read; the merge waits'
    buckets = [(c.get('bucket') if isinstance(c, dict) else None) or ''
               for c in data]
    bad = [b for b in buckets if b not in ('pass', 'skipping')]
    if not bad:
        return '', ''
    if all(b == 'pending' for b in bad):
        return MERGE_SET_OPEN, 'its checks are still running; the merge waits'
    return EPIC_CHECKS_FAILED, 'its checks did not pass; no merge'


# ── The reviewed commit (merge-at-reviewed-commit, design D3, D4) ──────────
# The Python twin of `reviewed_commit` and `merge_reviewed_check`
# (lib/branch-resolve.sh); `tests/test_reviewed_commit_parity.py` runs both
# readers on `lib/tests/fixtures/reviewed-commit/`. Every pipeline merge is of
# the commit the passing review recorded as `META|pr-reviewed|info|<owner/
# repo>#<n> <commit> <base>` (written by `pr-set.sh diff --record`).
REVIEWED_OK = 'ok'
REVIEWED_WARN_MERGE = 'warn-merge'
REVIEWED_HEAD_MOVED = 'REVIEWED_HEAD_MOVED'
REVIEWED_BASE_MOVED = 'REVIEWED_BASE_MOVED'
REVIEWED_COMMIT_UNRECORDED = 'REVIEWED_COMMIT_UNRECORDED'
REVIEWED_HEAD_UNREADABLE = 'REVIEWED_HEAD_UNREADABLE'
#: The codes that send the ticket back to a new PR review (design D6),
#: never to a person.
REVIEWED_REREVIEW_CODES = (REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED,
                           REVIEWED_COMMIT_UNRECORDED)
#: What no record means (design D1, decided 2026-12-24: option A).
#: `warn-merge` for this one release: a log with no `META|pr-reviewed` line
#: at all merges at the live head with `REVIEWED_WARN_LINE`. The follow-up
#: release sets `rereview`. Only a review run that an older pipeline made
#: (`reviewed_records`' `old`) gets it; a new run with no record is
#: REVIEWED_COMMIT_UNRECORDED. The bash twin is `_MERGE_REVIEWED_UNRECORDED`.
REVIEWED_UNRECORDED_ACTION = REVIEWED_WARN_MERGE
REVIEWED_WARN_LINE = ('|META|merge-rule|warn|reviewed-commit-unrecorded: '
                      'merged at the live head')
_REVIEWED_REPO_RE = re.compile(
    r'[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*\Z')
# A pull request named in a record: `<owner/repo>` and the number, split at
# the one `\x23` (a hash sign; the literal is phase_dispatch's own).
_PR_REF = re.compile(r'([^\x23\s]+)\x23([^\x23\s]+)')
_REVIEWED_NUMBER_RE = re.compile(r'[0-9]+\Z')
# A number fleetd's recorder keeps (no leading zero: `012` is not PR 12).
_REVIEWED_NUMBER_RE_STRICT = re.compile(r'[1-9][0-9]{0,8}\Z')
_REVIEWED_BASE_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9._/-]*\Z')


#: The first pipeline version that records the reviewed commit. A review
#: run made by an older one is the only kind D1 option A merges with the warn
#: line; the bash twin is `_MERGE_REVIEWED_FIRST_VERSION`.
REVIEWED_FIRST_VERSION = (0, 226, 0)
_VERSION_JSON_RE = re.compile(r'"ticket_auto":"([0-9]+\.[0-9]+\.[0-9]+)"')
_VERSION_CHANGE_RE = re.compile(r'[^ ]+ -> ([0-9]+\.[0-9]+\.[0-9]+)')


def _version_of_line(parts):
    """`(True, 'X.Y.Z' or '')` for a version line, else `(False, '')`."""
    if len(parts) >= 4 and parts[1:4] == ['META', 'version', 'info']:
        found = _VERSION_JSON_RE.search('|'.join(parts[4:]))
        return True, found.group(1) if found else ''
    if len(parts) >= 4 and parts[1:4] == ['META', 'version-change', 'warn']:
        found = (_VERSION_CHANGE_RE.fullmatch(parts[4])
                 if len(parts) == 5 else None)
        return True, found.group(1) if found else ''
    return False, ''


def reviewed_records(log_file):
    """The records of the latest review run, `{'records': [(repo, number,
    commit, base), ...], 'none': <no META|pr-reviewed line at all>, 'old':
    <the run was provably made by a pipeline before REVIEWED_FIRST_VERSION>}`,
    or None when the log cannot be read (through `worker_file`).

    The run's version is that of the last `META|version|info|` line (its
    `"ticket_auto":"X.Y.Z"`) or `META|version-change|warn|<a> -> X.Y.Z` line
    at or before the run's end; no run, no such line or one whose version
    cannot be read is not old (fail closed). The bash twin is
    `_merge_reviewed_old_run`.

    The run starts at the latest `PR-REVIEW|find-pr|start` line and ends at
    the first `PR-REVIEW|pr-review|done|` or `fail|` terminal after it; a
    record counts only inside it. A record has exactly five `|` fields and
    the message `<owner/repo>#<n> <commit> <base>` (single spaces, a plain
    repository, digits, 40 lowercase hex, one plain branch word)."""
    text = _log_text(log_file)
    if text is None:
        return None
    records, running, ended, seen = [], False, False, False
    current, run_version = '', ''
    for line in text.split('\n'):
        parts = line.split('|')
        is_version, version = _version_of_line(parts)
        if is_version:
            current = version
            continue
        if len(parts) >= 4 and parts[1] == 'PR-REVIEW':
            if parts[2] == 'find-pr' and parts[3] == 'start':
                records, running, ended = [], True, False
                continue
            if parts[2] == 'pr-review' and parts[3] in ('done', 'fail'):
                if running and not ended:
                    ended, run_version = True, current
                continue
        if len(parts) >= 3 and parts[1] == 'META' and parts[2] == 'pr-reviewed':
            seen = True
        if not running or ended or len(parts) != 5 or parts[1:4] != [
                'META', 'pr-reviewed', 'info']:
            continue
        fields = parts[4].split(' ')
        # `<owner/repo>#<n>` (a pull request, not a position: `_PR_REF`).
        ref = _PR_REF.fullmatch(fields[0]) if len(fields) == 3 else None
        if ref is None:
            continue
        repo, number = ref.group(1), ref.group(2)
        commit, base = fields[1], fields[2]
        if not (_REVIEWED_REPO_RE.fullmatch(repo)
                and _REVIEWED_NUMBER_RE.fullmatch(number)
                and _SHA_RE.fullmatch(commit)
                and _REVIEWED_BASE_RE.fullmatch(base)):
            continue
        records.append((repo, number, commit, base))
    version = run_version if ended else current
    old = bool(running and version and tuple(
        int(x) for x in version.split('.')) < REVIEWED_FIRST_VERSION)
    return {'records': records, 'none': not seen, 'old': old}


def _reviewed_pick(reviewed, repo, number):
    """`(commit, base)` of the last record for the pair, or None. An empty
    `repo` (the log names none for the pull request) matches any."""
    if not reviewed:
        return None
    want = (repo or '').lower()
    found = None
    for r, n, commit, base in reviewed.get('records') or ():
        if n == str(number) and (not want or r.lower() == want):
            found = (commit, base)
    return found


def reviewed_commit(log_file, repo, number):
    """`(commit, base)` of the record that counts for the pull request, or
    None. The bash twin is `reviewed_commit` (lib/branch-resolve.sh)."""
    if not _REVIEWED_NUMBER_RE.fullmatch(str(number or '')):
        return None
    return _reviewed_pick(reviewed_records(log_file), repo, number)


def reviewed_check(inputs):
    """The code of `merge_reviewed_check` for `inputs` once `inputs.live`
    is filled (its `oid` and `base`): `ok`, `warn-merge` (no record, no
    `META|pr-reviewed` line at all and a latest review run made by a
    pipeline before 0.226.0, D1 option A, flag off only),
    REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED, REVIEWED_COMMIT_UNRECORDED or
    REVIEWED_HEAD_UNREADABLE. With FLEET_CONTROL_FACTS on (`inputs.control`
    set, design D7) fleetd's own `reviewed` fact must equal the live pair
    too; none or `stale` is REVIEWED_HEAD_MOVED. Pure."""
    live = inputs.live or {}
    head = live.get('oid') or ''
    base = live.get('base') or ''
    if not _SHA_RE.fullmatch(head):
        return REVIEWED_HEAD_UNREADABLE
    record = None
    if _REVIEWED_NUMBER_RE.fullmatch(str(inputs.pr_raw or '')):
        record = _reviewed_pick(inputs.reviewed, inputs.repo, inputs.pr_raw)
    if record is None:
        if (REVIEWED_UNRECORDED_ACTION == REVIEWED_WARN_MERGE
                and inputs.control is None and inputs.reviewed is not None
                and inputs.reviewed.get('none')
                and inputs.reviewed.get('old')):
            return REVIEWED_WARN_MERGE
        return REVIEWED_COMMIT_UNRECORDED
    if record[0] != head:
        return REVIEWED_HEAD_MOVED
    if record[1] != base:
        return REVIEWED_BASE_MOVED
    if inputs.control is not None and control_reviewed(
            inputs.control, inputs.repo, inputs.pr_raw) != (head, base):
        return REVIEWED_HEAD_MOVED
    return REVIEWED_OK


def control_reviewed(control, repo, number):
    """fleetd's `reviewed` fact for the pull request (design D7): `(commit,
    base)`, 'stale', or None. `control['reviewed']` is a list of `(repo,
    number, value)` in record order, the last one for the pair wins; an
    empty `repo` matches any, as `_merge_cf_reviewed` reads it."""
    want = (repo or '').lower()
    found = None
    for r, n, value in (control or {}).get('reviewed') or ():
        if str(n) == str(number) and (not want or str(r).lower() == want):
            found = value
    return found


def superseded_reason(ctx):
    """Why the ticket's open record no longer counts, or ''.

    `ctx['superseded']` is the supervisor's own check (fence generation and
    stored position), callable with no lock held. Items that run off the
    lock ask it just before a call that changes something outside fleetd. A
    check that cannot answer counts as superseded: no call is made.
    """
    check = (ctx or {}).get('superseded')
    if check is None:
        return ''
    try:
        return str(check() or '')
    except Exception as exc:  # noqa: BLE001 - fail closed
        return f'the supersede check failed ({type(exc).__name__})'


def enforced_merge_skip(ctx, mode=None):
    """Managed, or a deployment file that cannot be trusted: the skip of
    `enforce.merge_code`, else None. `mode` None asks only whether fleetd may
    merge at all. The supervisor sets `ctx['enforce_merge']`; without it
    (every other deployment) nothing is asked."""
    ask = (ctx or {}).get('enforce_merge')
    if ask is None:
        return None
    try:
        code = ask(mode)
    except Exception:  # noqa: BLE001 - not known: the merge waits
        code = NOT_READY
    return _skip(code, ENFORCE_REASONS.get(code, code)) if code else None


def _merge_skipped(ctx, decision, log_file, tid):
    """The line and the result of a merge that is not made."""
    if ctx.get('merge_retry') and decision.code in MERGE_DEFER_CODES:
        # fleetd's retry of a deferred merge (slice 5 review, M3): the
        # first skip wrote the line; a retry that still waits adds none.
        return StepResult('auto_merge', SKIPPED,
                          f'{decision.code}: {decision.reason}', False,
                          None, decision.code)
    _append(log_file, f'|META|pr-auto-merge|skip|{decision.code}: '
                      f'{_one_line(decision.reason)}, not auto-merging',
            note=_control_lines.MERGE_ATTEMPT, tid=tid,
            **_note_generation(ctx))
    if decision.code not in (MERGE_NOT_ELIGIBLE, 'MERGE_AUTHORIZATION'):
        print(f'fleetd: auto-merge refused ({decision.code}): '
              f'{decision.reason}', file=sys.stderr)
    detail = (decision.reason if decision.code in (
        MERGE_NOT_ELIGIBLE, 'MERGE_AUTHORIZATION')
        else f'{decision.code}: {decision.reason}')
    return StepResult('auto_merge', SKIPPED, detail, False, None,
                      decision.code)


def _held_before_merge(ctx, inputs):
    """The last questions before a merge call: the skip of a directive
    change that waits, or of the managed merge code, else None."""
    held = directive_merge_skip(ctx)
    if held:
        return _skip(DIRECTIVE_CHANGED, held)
    if (ctx or {}).get('enforce_merge'):
        return enforced_merge_skip(ctx, inputs.mode)
    return None


def _judge_live(ctx, inputs, decision, timeout):
    """Judge one pull request by what GitHub says now: `(decision,
    inputs)`, with `inputs.live` filled when it was read. A `decision` that
    is not `live` comes back as it is."""
    if decision.action == MERGE_LIVE and inputs.control is not None:
        # FLEET_CONTROL_FACTS on (slice 5, D9): the pull request must be in
        # the control set. A pair not judged yet is read now; that read is
        # also the live read. A pair already verified is read live as
        # before: verified is not merged, nor open.
        # A retry of a deferred merge may run after the ticket's run ended
        # (no facts file any more): judged as the merge-poll sweep judges.
        code, found = control_pr_check(ctx.get('control_facts'), inputs,
                                       timeout,
                                       inactive_ok=bool(ctx.get('merge_retry')))
        if code == PR_UNVERIFIED and found is not None and str(
                found.get('state') or '').upper() == 'CLOSED':
            # fleetd's own read found it closed (a bracket pair stays
            # unsettled for a reopen): no merge, and nothing to wait for.
            code = 'PR_CLOSED'
        if code == PR_UNVERIFIED and not inputs.repo:
            decision = _skip(code, f'PR {inputs.pr_raw}: the log names no '
                                   f'repository for it, so fleetd cannot '
                                   f'verify it; the merge waits')
        elif code != PR_VERIFIED:
            decision = _skip(code, f'PR {inputs.pr_raw} '
                                   f'{PR_CONTROL_REASONS.get(code, code)}')
        elif found is not None and str(
                found.get('state') or '').upper() != 'MERGED' and (
                    not epic_candidate(inputs)) and _SHA_RE.fullmatch(
                        str(found.get('oid') or '')):
            # An epic child is read live below: the rule also needs its
            # head commit and the repository's default branch.
            # The read carries head, base, cross and state; a merged pull
            # request is read again below for its merge time (S2). With no
            # head commit in it (merge-at-reviewed-commit) it is read live
            # below as well.
            cross = found.get('cross')
            inputs = inputs._replace(live={
                'head': str(found.get('head') or ''),
                'state': str(found.get('state') or ''),
                'base': str(found.get('base') or ''),
                'oid': str(found.get('oid') or ''),
                'cross': cross if isinstance(cross, bool) else None,
                'merged_at': ''})
            inputs = control_reviewed_seen(ctx, inputs)
            decision = decide_merge(inputs)
    if decision.action == MERGE_LIVE:
        inputs = inputs._replace(live=read_pr_live(inputs, ctx, timeout))
        inputs = control_reviewed_seen(ctx, inputs)
        decision = decide_merge(inputs)
    return decision, inputs


def run_auto_merge(item, ctx, lib_dir=None, timeout=120):
    """Merge a passing pull request when the merge rule says so.

    Three parts (design D6): `gather_merge_inputs` reads, `decide_merge`
    decides, and this runs `gh pr merge <n> --repo <r> --squash
    --match-head-commit <reviewed commit>`, never `--auto`
    (merge-at-reviewed-commit, D5): CI for that commit is read first
    (`epic_checks`, for every pull request: MERGE_SET_OPEN while checks run,
    a deferral the supervisor retries; CHECKS_FAILING, EPIC_CHECKS_FAILED
    for an epic child, when one failed), and the head commit and base are
    read together once more right before the call (`_still_bound`). A
    re-review code (`REVIEWED_REREVIEW_CODES`) is the skip's code, which the
    route sends back to the PR review. `warn-merge` (D1 option A, this
    release only) writes `REVIEWED_WARN_LINE` after the merge.
    Every skip is written to the log as `META|pr-auto-merge|skip|<CODE>:
    <reason>`. A pull request that is merged already is
    `META|auto-merge|info|observed: merged by worker` and counts as done. A
    failed merge call is soft: an unmergeable pull request is a person's to
    look at, not a reason to fail a finished ticket.

    Directly before the merge call the ticket is asked once more whether it
    was superseded (`superseded_reason`): the reads above take seconds, and
    a restart or a stop in that time must not be followed by a merge. The
    answer is `SUPERSEDED` and `META|pr-auto-merge|warn|superseded: <why>,
    not merging <n>`.

    Managed deployment: before everything else, whether fleetd may merge at
    all; then, before the shared rule and once more before the merge call,
    `enforce.merge_code` (`enforced_merge_skip`).
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    refused = enforced_merge_skip(ctx)
    if refused is not None:
        return _merge_skipped(ctx, refused, ctx.get('LOG_FILE') or '',
                              ctx.get('tid') or '')
    directive_before_merge(ctx, timeout)
    inputs = gather_merge_inputs(ctx, lib_dir)
    decision = (enforced_merge_skip(ctx, inputs.mode)
                or decide_merge(inputs))
    # The merge-attempt notes carry the record's generation (flag on only:
    # with it off a note is not kept), so a restarted fleetd can tell which
    # run a deferral belongs to (slice 5 review, M3).
    noted = _note_generation(ctx)
    held = directive_merge_skip(ctx) if decision.action == MERGE_LIVE else ''
    if held:
        # Slice 6b-B2: a held epic's child is never merged by fleetd; no
        # pull request is read for it.
        decision = _skip(DIRECTIVE_CHANGED, held)
    if decision.action == MERGE_LIVE:
        pairs = pr_refs(inputs.log_file, lib, _item_env(ctx))
        if pairs is None:
            decision = _skip(MERGE_INPUT_MISSING,
                             'the list of the ticket\'s pull requests')
        elif pairs:
            return _merge_set(ctx, inputs, pairs, lib, timeout)
    decision, inputs = _judge_live(ctx, inputs, decision, timeout)
    log_file = inputs.log_file
    epic_ok = _epic_warn(ctx, inputs)
    if decision.action == MERGE:
        # Asked again after the reads, which take seconds: a change seen
        # in that time also stops the merge. After the reads the action is
        # `merge` or `skip`, never `live`, so the question is asked on
        # `merge`, managed or not. '' with FLEET_CONTROL_FACTS off. Managed,
        # the merge code is asked again too.
        decision = _held_before_merge(ctx, inputs) or decision
    if decision.action == MERGE and epic_ok \
            and epic_merge_decision_blocked(log_file):
        decision = _skip(EPIC_MERGE_BLOCKED,
                         f'the PR review merge decision for {inputs.pr_raw} '
                         f'is blocked or unreadable')
    if decision.action == MERGE:
        # Only a commit whose CI passed is merged (the epic-child rule's
        # check, now every pull request's: merge-at-reviewed-commit, D5).
        code, why = epic_checks(inputs, ctx, timeout)
        if code == EPIC_CHECKS_FAILED and not epic_ok:
            code = CHECKS_FAILING
        if code:
            decision = _skip(code, f'PR {inputs.pr_raw} {why}')
    if decision.action == MERGE and not _SHA_RE.fullmatch(
            str((inputs.live or {}).get('oid') or '')):
        # Never a merge that is not bound to a commit.
        decision = _skip(REVIEWED_HEAD_UNREADABLE,
                         f'PR {inputs.pr_raw} head commit could not be read')
    if decision.action == MERGE:
        moved = _still_bound(inputs, ctx, timeout)
        if moved is not None:
            decision = moved
    if decision.action == MERGE_SKIP:
        _control_pr_contradiction(ctx, inputs, decision)
        return _merge_skipped(ctx, decision, log_file, inputs.tid)
    if decision.action == MERGE_OBSERVED:
        _append(log_file, '|META|auto-merge|info|observed: merged by worker'
                + (f' {_pr_name(inputs)}'
                   if (ctx or {}).get('enforce_merge') else ''),
                note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid, **noted)
        return StepResult('auto_merge', OK,
                          f'{decision.reason} already merged', False, 0)
    stale = superseded_reason(ctx)
    if stale:
        _append(log_file, f'|META|pr-auto-merge|warn|superseded: '
                          f'{_one_line(stale)}, not merging {inputs.pr_raw}',
                note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid, **noted)
        return StepResult('auto_merge', SUPERSEDED, stale, False, None)
    # The merge is bound to the reviewed commit: GitHub refuses it when the
    # head moved since the read. Never `--auto`: CI was read green for that
    # commit, so the call merges now or fails, and the lines below follow
    # a real merge.
    merged = _gh(['pr', 'merge', inputs.pr_raw] + _repo_args(inputs)
                 + ['--squash', '--match-head-commit', inputs.live['oid']],
                 timeout, _item_env(ctx, {'kind': 'auto_merge'}))
    if merged is None:
        _append(log_file, f'|META|pr-auto-merge|warn|gh pr merge '
                          f'{inputs.pr_raw} failed',
                note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid, **noted)
        return StepResult('auto_merge', FAILED,
                          f'gh pr merge {inputs.pr_raw} failed', False, None)
    if reviewed_check(inputs) == REVIEWED_WARN_MERGE:
        # D1 option A (this release only): a log with no record.
        _append(log_file, REVIEWED_WARN_LINE)
    if epic_ok:
        _epic_info(log_file, inputs)
    _append(log_file, f'|META|pr-auto-merge|done|{inputs.pr_raw}',
            note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid, **noted)
    if (ctx or {}).get('enforce_merge') and inputs.control is not None:
        # GitHub can also have taken the call and merge later. A question
        # that comes now holds the ticket unless it is merged already, so
        # fleetd looks (`facts.MERGE_SEEN`).
        seen = inputs._replace(live=read_pr_live(inputs, ctx, timeout))
        if (seen.live.get('state', '').upper() == 'MERGED'
                and _control_merged_skip(seen) is None):
            _append(log_file, f'|META|auto-merge|info|observed: merged by '
                              f'fleetd {_pr_name(inputs)}',
                    note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid,
                    **noted)
    return StepResult('auto_merge', OK, f'merged {inputs.pr_raw}', False, 0)


def _still_bound(inputs, ctx, timeout):
    """One fresh read of the head commit and the base together, right
    before the merge call (as `auto-merge.sh` `_am_still_bound`): None when
    both are still those `decide_merge` judged, else the skip,
    REVIEWED_HEAD_MOVED or REVIEWED_BASE_MOVED (an unreadable answer is
    REVIEWED_HEAD_MOVED). `--match-head-commit` binds the head only."""
    live = inputs.live or {}
    now = _gh(['pr', 'view', inputs.pr_raw] + _repo_args(inputs)
              + ['--json', 'headRefOid,baseRefName', '--jq',
                 '.headRefOid + " " + .baseRefName'],
              timeout, _item_env(ctx, {'kind': 'auto_merge'})) or ''
    oid, _, base = now.partition(' ')
    if oid != live.get('oid'):
        return _skip(REVIEWED_HEAD_MOVED,
                     f'PR {inputs.pr_raw} head {_sha_text(oid)} is not the '
                     f'reviewed commit {_sha_text(live.get("oid") or "")}')
    if base != live.get('base'):
        return _skip(REVIEWED_BASE_MOVED,
                     f'PR {inputs.pr_raw} base {_ref_text(base)} is not '
                     f'the reviewed base {_ref_text(live.get("base") or "")}')
    return None


def _epic_warn(ctx, inputs):
    """Judge the epic-child rule on the live read; write the one
    `META|merge-rule|warn|epic-child-unavailable: <reason>` line when it is
    off because a read failed (not again on a retry of a deferred merge).
    True when the rule holds."""
    if inputs.epic is None:
        return False
    allowed, reason = _epic_child_judge(inputs)
    if reason and not (ctx or {}).get('merge_retry'):
        _append(inputs.log_file,
                f'|META|merge-rule|warn|epic-child-unavailable: {reason}')
    return allowed


def _epic_info(log_file, inputs):
    """`META|merge-rule|info|epic-child: base=<E> class=<c> outcome=<o>`,
    fixed words only, before the merge line."""
    epic = inputs.epic or {}
    _append(log_file, f'|META|merge-rule|info|epic-child: '
                      f'base={epic.get("branch")} class={epic.get("class")} '
                      f'outcome={epic.get("outcome")}')


# Seconds for `pr-set-merge.sh`: it reads each pull request, its checks and
# its diff, and merges nothing.
MERGE_SET_TIMEOUT = 240


def _merge_set(ctx, inputs, pairs, lib, timeout):
    """Merge every pull request of a ticket that changed several
    repositories (#1075). The ticket's own rules hold already. Each pull
    request is judged by the same rules as a single one (`_judge_live`);
    then `pr-set-merge.sh --control` checks CI, conflicts and the reviewed
    commit of all of them. Only then they are merged, in the order recorded.
    Before each merge call the ticket is asked again whether it is held or
    superseded, as before a single one.

    Whatever keeps one of them open is a `MERGE_SET_OPEN` skip, a deferral:
    the supervisor tries again, and the next try merges the rest. The three
    other deferral codes keep their own meaning."""
    noted = _note_generation(ctx)
    log_file = inputs.log_file

    def left(reason, code=MERGE_SET_OPEN):
        return _merge_skipped(ctx, _skip(code, reason), log_file, inputs.tid)

    names = ['%s#%s' % pair for pair in pairs]
    if _pr_name(inputs).lower() not in [n.lower() for n in names]:
        return left(f'{_pr_name(inputs)} is not one of the ticket\'s '
                    f'recorded pull requests')
    to_merge, bases, epic_votes, warned = [], set(), set(), False
    table = env_table()
    # The head commit and base each pull request was judged at
    # (merge-at-reviewed-commit): the checks' answer must name the same,
    # and the merge is bound to it.
    judged = {}
    for (repo, number), name in zip(pairs, names):
        one = inputs._replace(repo=repo, pr_raw=number, live=None)
        decision, one = _judge_live(ctx, one, decide_merge(one), timeout)
        if one.epic is not None:
            # The epic-child rule holds for every pull request or for none
            # (D1.5); one warn line for the ticket.
            allowed, reason = _epic_child_judge(one)
            if reason and not warned:
                warned = _epic_warn(ctx, one) or True
            if decision.action == MERGE:
                epic_votes.add(allowed)
        if decision.action == MERGE_SKIP:
            _control_pr_contradiction(ctx, one, decision)
            if decision.code in MERGE_DEFER_CODES + REVIEWED_REREVIEW_CODES:
                return left(f'{repo}: {decision.reason}', decision.code)
            return left(f'{repo}: {decision.code}: {decision.reason}')
        if decision.action == MERGE:
            to_merge.append(name)
            # '' with the flag off: the live base is not read there. An
            # environment repo's pull request goes into its own branch
            # (environment-branches), so only the other repos must agree.
            if _env_branches.repo_slug(repo) not in table:
                bases.add((one.live or {}).get('base') or '')
            judged[name.lower()] = (str((one.live or {}).get('oid') or ''),
                                    str((one.live or {}).get('base') or ''))
    if len(bases) > 1:
        return left('its open pull requests have different bases')
    if len(epic_votes) > 1:
        return left('its open pull requests are not all epic children '
                    'into the epic branch')
    if to_merge:
        checked, reason, code = _check_set(ctx, inputs, pairs, lib,
                                           ''.join(bases))
        if not reason and ['%s#%s' % c[:2] for c in checked] != to_merge:
            reason = 'the open pull requests changed during the checks'
        if code:
            # pr-set-merge.sh exit 6: one of them is not at its reviewed
            # commit; the set goes back to review.
            return left(reason, code)
        if reason:
            return left(reason)
        for repo, number, sha, base in checked:
            # Between the judgement and the checks a head or base moved:
            # back to review, never a merge of what was not judged.
            want = judged.get(('%s#%s' % (repo, number)).lower())
            if want is None or not _SHA_RE.fullmatch(want[0]) \
                    or sha != want[0]:
                return left(f'{repo}: PR {number} head {_sha_text(sha)} is '
                            f'not the commit judged '
                            f'{_sha_text(want[0] if want else "")}',
                            REVIEWED_HEAD_MOVED)
            if want[1] and base != want[1]:
                return left(f'{repo}: PR {number} base {_ref_text(base)} is '
                            f'not the base judged {_ref_text(want[1])}',
                            REVIEWED_BASE_MOVED)
        merged = [n for n in names if n not in to_merge]
        for index, (repo, number, sha, base) in enumerate(checked):
            name = to_merge[index]
            rest = ', '.join(to_merge[index:])
            waits = _held_before_merge(ctx, inputs)
            if waits is not None:
                return _merge_skipped(ctx, waits, log_file, inputs.tid)
            stale = superseded_reason(ctx)
            if stale:
                _append(log_file, f'|META|pr-auto-merge|warn|superseded: '
                                  f'{_one_line(stale)}, not merging {rest}',
                        note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid,
                        **noted)
                return StepResult('auto_merge', SUPERSEDED, stale, False,
                                  None)
            # Bound to the commit judged (equal to the checks' answer above).
            why = _merge_checked(ctx, repo, number,
                                 judged[('%s#%s' % (repo, number)).lower()][0], base,
                                 timeout)
            if why:
                return left(f'{why}; merged: {", ".join(merged) or "none"}; '
                            f'not merged: {rest}')
            merged.append(name)
            _append(log_file, f'|META|pr-merged|info|{name}')
        if epic_votes == {True}:
            _epic_info(log_file, inputs)
        _append(log_file, f'|META|pr-auto-merge|done|{inputs.pr_raw}',
                note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid, **noted)
    named = bool((ctx or {}).get('enforce_merge'))
    if named or not to_merge:
        by = 'fleetd' if to_merge else 'worker'
        for name in names if named else ('',):
            _append(log_file, f'|META|auto-merge|info|observed: merged by '
                              f'{by} {name}'.rstrip(),
                    note=_control_lines.MERGE_ATTEMPT, tid=inputs.tid,
                    **noted)
    return StepResult('auto_merge', OK,
                      ('merged ' if to_merge else 'already merged: ')
                      + ', '.join(names), False, 0)


def _check_set(ctx, inputs, pairs, lib, base):
    """Run `pr-set-merge.sh --control`, which merges nothing:
    `([(repo, number, head commit, base), ...], '', '')` for the open pull
    requests when all can be merged, else `([], why, code)` in the script's
    own words (fixed text and `owner/repo#N`). `code` is the re-review code
    of the script's exit 6 (a pull request not at its reviewed commit), with
    `why` the rest of its reason; else ''."""
    script = lib / 'pr-set-merge.sh'
    if not script.is_file():
        return [], 'pr-set-merge.sh is not installed (an older pipeline)', ''
    args = ['bash', str(script), '--log-file', str(inputs.log_file),
            '--pr', f'{inputs.repo}:{inputs.pr_raw}',
            '--head', inputs.ticket_branch,
            '--control', ','.join(f'{r}:{n}' for r, n in pairs)]
    if base:
        args += ['--base', base]
    # environment-branches: the script gives each repo its own expected
    # base from the record's environment and branch source.
    ext = (inputs.control or {}).get('branch_ext')
    if isinstance(ext, dict) and set(ext) == {'env', 'source'}:
        args += ['--env', str(ext['env'] or ''),
                 '--source', str(ext['source'] or '')]
    try:
        proc = _helper.run_helper(
            'pr-set-merge', args + [inputs.tid], capture_output=True,
            text=True, timeout=MERGE_SET_TIMEOUT,
            env=_item_env(ctx, {'kind': 'auto_merge'}))
    except (subprocess.TimeoutExpired, OSError) as exc:
        return [], (f'pr-set-merge.sh did not finish '
                    f'({type(exc).__name__})'), ''
    out = proc.stdout or ''
    found = dict(re.findall(r'^(SET_RE[A-Z]+)=(.*)$', out, re.M))
    if proc.returncode == 0 and found.get('SET_RESULT') in ('merged',
                                                            'already'):
        return re.findall(r'^SET_PR=(\S+) (\d+) ([0-9a-f]{40}) (\S+)$',
                          out, re.M), '', ''
    reason = (found.get('SET_REASON') or
              f'pr-set-merge.sh gave no answer (exit {proc.returncode})')
    code, sep, rest = reason.partition(': ')
    if proc.returncode == 6 and sep and code in REVIEWED_REREVIEW_CODES:
        return [], rest, code
    return [], reason, ''



def _merge_checked(ctx, repo, number, sha, base, timeout):
    """Merge one pull request at the commit that was checked; '' or why
    not. Its commit and base are read once more: the merge call can name the
    commit and not the base."""
    name = '%s#%s' % (repo, number)
    env = _item_env(ctx, {'kind': 'auto_merge'})
    now = _gh(['pr', 'view', number, '--repo', repo, '--json',
               'headRefOid,baseRefName', '--jq',
               '.headRefOid + " " + .baseRefName'], timeout, env)
    if now != f'{sha} {base}':
        return f'{name} changed after the checks'
    if _gh(['api', f'repos/{repo}/pulls/{number}/merge', '-X', 'PUT',
            '-f', 'merge_method=squash', '-f', f'sha={sha}'],
           timeout, env) is None:
        return f'the merge of {name} failed'
    return ''


def _control_pr_contradiction(ctx, inputs, decision):
    """FLEET_CONTROL_FACTS on (slice 4c-C): a skip of the control live
    read that shows the pull request is not the ticket's (`_control_live_
    skip`: a fork, `PR_UNKNOWN`, or a base that is neither recorded branch,
    `PR_BASE_MISMATCH`) goes to the control hold as `PR_UNKNOWN` (design
    D9: "another head or base is PR_UNKNOWN"; one pause, a notice). A value
    the read did not give (cross or base unread) is not a contradiction.
    A pair fleetd's verification settled as `PR_UNKNOWN` was queued by the
    recorder when it settled, so it is not queued again here. The skip
    itself never depends on this. Never raises."""
    recorder = (ctx or {}).get('control_facts')
    live = inputs.live
    if recorder is None or inputs.control is None or not live:
        return
    if decision.code == PR_UNKNOWN:
        if live.get('cross') is not True:
            return
    elif decision.code == PR_BASE_MISMATCH:
        # A base fleetd read against a base it recorded: with no base
        # recorded the skip is an absence, not a contradiction (review of
        # #1004).
        control = inputs.control or {}
        if not live.get('base') or not (control.get('base')
                                        or control.get('integration')):
            return
    else:
        return
    try:
        recorder.pr_contradiction(
            inputs.tid, inputs.repo, int(inputs.pr_raw),
            live.get('head') or '',
            generation=_note_generation(ctx).get('generation'),
            detail='base' if decision.code == PR_BASE_MISMATCH else '')
    except Exception:  # noqa: BLE001 - a record, never the merge
        pass


def _one_line(text):
    return str(text).replace('|', '/').replace('\r', ' ').replace('\n', ' ')


def _ref_text(value):
    """A branch name read from GitHub as a log line shows it: the value
    when it is a plain ref name, `(invalid)` otherwise, `(unread)` when
    empty (as `auto-merge.sh` `_am_ref`)."""
    if not value:
        return '(unread)'
    return value if _REVIEWED_BASE_RE.fullmatch(value) else '(invalid)'


def _sha_text(value):
    """The first 12 characters of a commit read from GitHub, or
    `(invalid)` (as `auto-merge.sh` `_am_sha12`)."""
    return value[:12] if _SHA_RE.fullmatch(value or '') else '(invalid)'


_ENV_CHARS_RE = re.compile(r'[^A-Za-z0-9._/-]')
_TICKET_ID_RE = re.compile(r'^_?[A-Za-z0-9][-A-Za-z0-9]*$')
_ENV_MANIFEST_LIMIT = 4 * 1024 * 1024
_ENV_UNSET = ('', 'null', '""', '{}')


def _manifest_env(repos_root, tid):
    """The ticket manifest's environment for the merge rule: its `env`, else
    'carry' for a non-empty `env_carry`, else ''; None when a manifest that
    is there cannot be read (`get_ticket_manifest_field` exit 2 or 3 with a
    store). No REPOS_ROOT or an id that is not a ticket id: no store, ''.
    No index entry or no manifest: ''. As `merge_env_ticket_reason`."""
    if not repos_root or not isinstance(tid, str) or \
            not _TICKET_ID_RE.match(tid):
        return ''
    base = Path(repos_root) / '.ticket-auto' / 'initiatives'
    try:
        idx = worker_file.read_text_path(
            str(base / '_index' / f'{tid}.initiative'))
    except Exception:  # noqa: BLE001 - not known
        return None
    if not idx.ok:
        return '' if idx.reason == worker_file.ABSENT else None
    lines = (idx.data or '').splitlines()
    init = ''.join(lines[0].split()) if lines else ''
    if not init:
        return ''
    if not _TICKET_ID_RE.match(init):
        return None
    try:
        res = worker_file.read_json_path(
            str(base / init / 'tickets' / tid / 'planner' / 'manifest.json'),
            limit=_ENV_MANIFEST_LIMIT)
    except Exception:  # noqa: BLE001
        return None
    if not res.ok:
        return '' if res.reason == worker_file.ABSENT else None
    for field in ('env', 'env_carry'):
        if field not in res.data:
            continue
        value = res.data[field]
        text = value if isinstance(value, str) else json.dumps(
            value, separators=(',', ':'))
        if text in _ENV_UNSET:
            continue
        return text if field == 'env' else 'carry'
    return ''


def _recorded_env(log_file, repos_root='', tid='', ticket_env=''):
    """The environment of the merge rule's environment-ticket block
    (environment-branches, owner decision Q2), the copy of
    `merge_env_ticket_reason`: TICKET_ENV (the env file), else the ticket
    manifest's `env` / `env_carry`, else the `env=` field of the log's last
    `META|branch-context` line. '' for a ticket with none whose files read
    cleanly (no manifest, no log, no line and no field are all ''). None
    when the manifest or a log that is there cannot be read."""
    env = ticket_env or ''
    if not env:
        env = _manifest_env(repos_root, tid)
        if env is None:
            return None
    if not env and log_file:
        read = worker_file.log_lines_path(log_file)
        if not read.ok:
            if read.reason != worker_file.ABSENT:
                return None
        else:
            ctx_line = ''
            for line in reversed(read.data):
                if '|META|branch-context|info|' in line:
                    parts = line.split('|')
                    ctx_line = '|'.join(parts[4:]).strip() \
                        if len(parts) > 4 else ''
                    break
            for field in ctx_line.split(';'):
                key, sep, value = field.partition('=')
                if sep and key == 'env':
                    env = value
    if not env:
        return ''
    return _ENV_CHARS_RE.sub('', env) or 'invalid'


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


def run_pr_feedback_check(item, ctx, lib_dir=None, timeout=None):
    """`router-step.sh pr-feedback-check` as an item (design D10).

    The route is the result's `detail`: `STEP_6`, `STEP_5_5` or `STEP_5`
    (`router_step.pr_feedback_check`). A timeout keeps today's route
    (`STEP_5`) with a warn line. A script that is not there or has no such
    subcommand is `UNAVAILABLE`, never a route (design D14).
    """
    kind = 'pr_feedback_check'
    recorder = control_recorder(ctx)
    if recorder is not None:
        # FLEET_CONTROL_FACTS on (slice 5, D9): a pull request fleetd has
        # not verified is never read as merged or closed (STEP_6), nor as a
        # person's feedback. The check is not made; the route is today's
        # fallback for a check that could not be made.
        unverified = _feedback_pr_unverified(recorder, ctx, lib_dir)
        if unverified:
            _append(ctx.get('LOG_FILE'),
                    f'|META|pr-feedback-check|warn|{_one_line(unverified)} '
                    f'— falling back to STEP_5')
            return StepResult(kind, OK, 'STEP_5', False, None)
    answer = _router_step.pr_feedback_check(
        ctx['tid'], ctx.get('LOG_FILE') or '', _item_env(ctx, {'kind': kind}),
        cwd=ctx.get('cwd') or None, lib_dir=lib_dir, timeout=timeout)
    if answer.ok:
        return StepResult(kind, OK, answer.next, False, 0)
    if 'timed out' in answer.detail or answer.detail.startswith(
            PR_UNVERIFIED):
        _append(ctx.get('LOG_FILE'),
                f'|META|pr-feedback-check|warn|{_one_line(answer.detail)} '
                f'— falling back to STEP_5')
        return StepResult(kind, OK, 'STEP_5', False, None)
    return StepResult(kind, UNAVAILABLE, answer.detail, True, None)


def _feedback_pr_unverified(recorder, ctx, lib_dir=None):
    """'' when the pull request the feedback check would read is in the
    control set (read now when it was not judged yet), else the reason it
    is not (slice 5). With no recorded number there is nothing to read and
    the script answers STEP_5 itself: ''."""
    log_file = ctx.get('LOG_FILE') or ''
    pr_raw = _last_log_msg(log_file, '|PR-REVIEW|checkout-pr|done|')
    pr = re.sub(r'^\s*#?|\s+$', '', pr_raw or '')
    if not pr:
        return ''
    if not _PR_NUMBER_RE.fullmatch(pr):
        return f'{PR_UNVERIFIED}: recorded PR number is not a number'
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    _status, repo = _pr_repo(log_file, pr, lib, _item_env(ctx))
    inputs = MergeInputs(
        tid=ctx.get('tid') or '', log_file=log_file, requested='', mode='',
        merge_policy='', integration_branch='', complexity='',
        complex_allowed=False, outcome='', review_terminal='',
        route_verdict='', route_source='', pr_raw=pr, ticket_branch='',
        repo=repo, live=None, sources={})
    code, _found = control_pr_check(recorder, inputs)
    if code == PR_VERIFIED:
        return ''
    return f'{code}: PR {pr} {PR_CONTROL_REASONS.get(code, code)}'


def _gh(args, timeout, env):
    """Run `gh` with the environment given, and return its trimmed stdout,
    or None on any failure. Two names are always set (0.99.0): `gh` never
    prompts and never starts a pager. Its settings folder and host are not
    changed here (docs/control-trust-debt.md, section 3)."""
    env = _helper.environ_with() if env is None else dict(env)
    env['GH_PROMPT_DISABLED'] = '1'
    env['GH_PAGER'] = 'cat'
    try:
        proc = _helper.run_helper('gh', ['gh'] + args, capture_output=True,
                                  text=True, timeout=timeout, env=env)
    except (subprocess.TimeoutExpired, OSError):
        return None
    if proc.returncode != 0:
        return None
    return (proc.stdout or '').strip()


def _append(log_file, suffix, note=None, tid='', **extra):
    """Append one pipeline-log line, timestamped. Fail-soft. True when the
    line was written. `note` names its `control_lines` kind: a written
    line is then recorded for `tid` too (FLEET_CONTROL_FACTS; nothing when
    off)."""
    if not log_file:
        return False
    from datetime import datetime, timezone
    iso = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    written = bool(getattr(worker_file.append_line_path(
        log_file, f'{iso}{suffix}\n'), 'ok', False))
    if written and note:
        _control_lines.note(tid, note, suffix.lstrip('|'), **extra)
    return written


_WORKTREE_BASH = 'source "$WT_HELPER" && "$1" "$WT_TID"'
# The table's function name is the first argument of that text, and the
# sourced file can read its arguments. Only a plain function name is run.
_FUNCTION_NAME_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*\Z')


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
    if not _FUNCTION_NAME_RE.match(function):
        # Refused before any process starts.
        return StepResult('worktree', FAILED,
                          'function name refused: not a plain name', False,
                          None)
    # Fixed text: the function name from the table is an argument, never
    # part of the command text.
    env = _helper.environ_with({'WT_HELPER': str(helper),
                                'WT_TID': ctx['tid']})
    try:
        proc = _helper.run_helper(
            'worktree', ['bash', '-c', _WORKTREE_BASH, 'bash', function],
            capture_output=True, text=True, timeout=timeout, env=env)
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
        proc = _helper.run_helper(
            'pipeline-finalize', args, capture_output=True, text=True,
            timeout=timeout, env=_helper.environ_with())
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
    - `manual-pickup`: a step carries a `phase_dispatch` mark, which no
      step may: fleetd dispatches every step.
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
            if step.get('phase_dispatch'):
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
        _append(log_file, f'|META|gate-stop|fail|{gate_stop_code}',
                note=_control_lines.GATE_STOP, tid=tid)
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
    'pr_feedback_check': run_pr_feedback_check,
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
    'pr_feedback_check',
})
