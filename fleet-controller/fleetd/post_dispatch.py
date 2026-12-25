"""Crash-safe execution of a finished phase's `post_dispatch` items
(phase-dispatch-complete, design D3 and D12).

After a phase worker is reaped, fleetd runs the step's `post_dispatch` items
that the dispatch table marks `"fleetd": "run"`. `flow.sh` gives a new event
on every call, so a repeat after a crash is not harmless. This module keeps a
**pending record** per ticket, written by fleetd alone:

    <state_dir>/<tid>-post-dispatch.json

    {tid, step, generation, next_step, log_file, hb_log_file, env_file,
     reason, opened_at, items: [{key, kind, name, after_inspector, done,
     status}]}

- The record is opened before the first item runs and names the step that
  comes next. While it is open, a fleetd that starts again finishes the
  remaining items and dispatches `next_step`; it never spawns the finished
  phase again.
- An item's `done` mark is written after the item ran (ok, failed or
  skipped). A crash between an item and its mark runs that one item once
  more; that window is one file write wide.
- The record is removed when the last item is marked.
- The record stays open, and the item that stopped the sequence stays
  unmarked, when a script entry is not there (`UNAVAILABLE`) or a blocking
  item failed. The step ends in a stop a person sees; when the ticket is
  dispatched again the stopping item runs again and the remaining items
  (`implement-complete` among them) run after it.
- A record is **stale** (`stale_reason`) when the fence has superseded its
  generation, when the ticket's stored position is no longer the step the
  record names, or when it is older than `MAX_AGE_S`. A stale record is
  closed with one `META|post-dispatch|warn` line that names its unrun items
  (`drop_stale`). Those items belong to a superseded attempt and are not
  run: a trigger is never fired with a generation the fence refuses, nor on
  a ticket that has moved on.

The record is a file beside fleetd's exit records and not a table in
`fleet-state.db`: a new table needs a schema version, and a fleetd rolled
back to the version before it refuses a store with a newer one.

Which items (`RUN_KINDS`), and where they run (design D12):

- `bash` (`LOCAL_KINDS`) runs under the supervisor's lock with a short
  timeout (`TIMEOUT_BASH`; `FLEET_ROUTER_STEP_TIMEOUT` overrides it), in its
  own process group, which is killed whole on a timeout.
- `flow_trigger`, `auto_merge` and the feedback check (`OFF_LOCK_KINDS`)
  talk to the network (`flow.sh` drains the ticket's outbox to the tracker
  at its exit; the other two call `gh`). They never run under the lock: a
  call with `locked=True` stops in front of the first of them, the
  supervisor parks the record's ticket, runs the rest after it has released
  the lock (`Supervisor._drain_offlock`), and applies the result under the
  lock again. The open record is what marks the ticket busy meanwhile, and
  what a fleetd that starts again resumes from. (`Supervisor._stage_follows`
  fires its trigger under the lock: with `no_drain` and the short timeout.)

The feedback check (`router-step.sh pr-feedback-check`, design D10) is not a
table item: `plan_items` adds it as the last entry of `FEEDBACK_STEPS`. Its
answer is kept in the record (`feedback`) so a restart after the check does
not lose the route.

Which steps: `STEPS`. STEP_4_6 only after a passed review (`ONLY_WHEN_NEXT`).

Order: the table's. Items listed after the step's `inspector` item run after
the inspector (`after_inspector`), as the manual router does.

No function here raises into the supervisor's cycle.
"""

import calendar
import json
import os
import sys
import time
from pathlib import Path

from fleetd import orchestration
from fleetd import worker_file

try:
    from fleetd import router_step as _router_step_mod
except ImportError:  # pragma: no cover - router_step unavailable
    _router_step_mod = None

# Steps whose `run` post-dispatch items fleetd executes on the reap path.
STEPS = frozenset({'STEP_4', 'STEP_4_5', 'STEP_4_6'})

# A step whose items run only when the phase's own decision is this step:
# the merge and the feedback check follow a passed review, never a WARN.
ONLY_WHEN_NEXT = {'STEP_4_6': 'STEP_5'}

# Steps followed by the feedback check, and its kind in a record.
FEEDBACK_STEPS = frozenset({'STEP_4_6'})
FEEDBACK_KIND = 'pr_feedback_check'
# The record's field for the feedback check's notice of a person's comment.
COMMENT_NOTICE = 'comment_notice'
FEEDBACK_NAME = 'pr-feedback-check'

# Item kinds run under the lock, and the ones that never are.
LOCAL_KINDS = frozenset({'bash'})
OFF_LOCK_KINDS = frozenset({'flow_trigger', 'auto_merge', FEEDBACK_KIND})
RUN_KINDS = LOCAL_KINDS | OFF_LOCK_KINDS

TIMEOUT_BASH = 30
TIMEOUT_FLOW = 60

# An open record older than this is never resumed (`stale_reason`).
MAX_AGE_S = 7 * 24 * 3600

STAGE_BEFORE_INSPECTOR = 'before-inspector'
STAGE_ALL = 'all'

_SUFFIX = '-post-dispatch.json'


def _timeout(default):
    if _router_step_mod is not None:
        return _router_step_mod._timeout(default)
    return default


def short_limit():
    """Seconds for a script that runs under the supervisor's lock."""
    return _timeout(TIMEOUT_BASH)


def record_path(state_dir, tid):
    return Path(state_dir) / f'{tid}{_SUFFIX}'


def _item_name(item):
    return str(item.get('script') or item.get('trigger') or (
        'auto-merge' if item.get('kind') == 'auto_merge' else ''))


def is_off_lock(entry):
    """Whether a record entry must run outside the supervisor's lock. A
    record written before the field existed is judged by its kind."""
    if 'off_lock' in entry:
        return bool(entry.get('off_lock'))
    return entry.get('kind') in OFF_LOCK_KINDS


def plan_items(table, step_id):
    """The record's item list for `step_id`: every `run` item of a kind
    in `RUN_KINDS`, in table order, with whether it sits after the inspector
    item and whether it runs off the lock; then the feedback check for a
    step in `FEEDBACK_STEPS`."""
    planned = []
    after_inspector = False
    for index, item in enumerate(
            orchestration.orchestration_items(table, step_id,
                                              'post_dispatch')):
        kind = item.get('kind')
        if kind == 'inspector':
            after_inspector = True
            continue
        if (orchestration.item_executor(item) != orchestration.EXEC_RUN
                or kind not in RUN_KINDS):
            continue
        planned.append({
            'key': f'{index}:{kind}:{_item_name(item)}',
            'index': index,
            'kind': kind,
            'name': _item_name(item),
            'after_inspector': after_inspector,
            'off_lock': kind in OFF_LOCK_KINDS,
            'done': False,
            'status': '',
        })
    if step_id in FEEDBACK_STEPS:
        planned.append({
            'key': f'x:{FEEDBACK_KIND}:{FEEDBACK_NAME}',
            'index': None,
            'kind': FEEDBACK_KIND,
            'name': FEEDBACK_NAME,
            'after_inspector': True,
            'off_lock': True,
            'done': False,
            'status': '',
        })
    return planned


def applies(step_id, next_step=''):
    """Whether `step_id`'s items run when its decision is `next_step`."""
    if step_id not in STEPS:
        return False
    only = ONLY_WHEN_NEXT.get(step_id)
    return only is None or next_step == only


def has_items(table, step_id, next_step=None):
    """`next_step=None` asks about the step alone."""
    if step_id not in STEPS:
        return False
    if next_step is not None and not applies(step_id, next_step):
        return False
    return bool(plan_items(table, step_id))


def _write(state_dir, tid, record, quiet=False):
    """Write the record atomically. Returns True on success. `quiet`: a
    try that is made again each cycle says nothing when it fails."""
    path = record_path(state_dir, tid)
    tmp = path.with_name(f'.{path.name}.{os.getpid()}.tmp')
    try:
        with open(tmp, 'w') as fh:
            json.dump(record, fh)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
        return True
    except OSError as exc:
        if not quiet:
            print(f'post_dispatch: cannot write {path}: {exc}',
                  file=sys.stderr)
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False


def open_record(state_dir, tid, step_id, generation, next_step, table,
                log_file='', hb_log_file='', env_file='', reason='',
                log_line_offset=None, quiet=False):
    """Open the pending record for one finished phase. Returns the record,
    or None when the step has no item or the record cannot be written.

    `log_line_offset` is the log's line count when fleetd spawned the
    finished worker (its own position, not a line the worker wrote): kept
    as `log_line_offset` when it is a whole number, so a reader of the
    worker's own lines (the merge's deferral check, control-recorded-facts
    slice 5 review round 6, R6-3) has them after a restart too."""
    items = plan_items(table, step_id) if applies(step_id, next_step) else []
    if not items:
        return None
    record = {
        'tid': tid,
        'step': step_id,
        'generation': int(generation or 0),
        'next_step': next_step or '',
        'log_file': log_file or '',
        'hb_log_file': hb_log_file or '',
        'env_file': env_file or '',
        'reason': reason or '',
        'opened_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
        'items': items,
    }
    if (isinstance(log_line_offset, int)
            and not isinstance(log_line_offset, bool)
            and log_line_offset >= 0):
        record['log_line_offset'] = log_line_offset
    return record if _write(state_dir, tid, record, quiet) else None


def open_for(state_dir, tid):
    """The open record of `tid`, or None. A file that is not a record of
    this ticket is ignored (and reported), never trusted."""
    path = record_path(state_dir, tid)
    try:
        if path.is_symlink() or not path.is_file():
            return None
        record = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        print(f'post_dispatch: unreadable {path}: {exc}', file=sys.stderr)
        return None
    if (not isinstance(record, dict) or record.get('tid') != tid
            or not isinstance(record.get('items'), list)
            or not all(isinstance(i, dict) for i in record['items'])):
        print(f'post_dispatch: {path} is not a record of {tid}; ignored',
              file=sys.stderr)
        return None
    return record


def mark(state_dir, tid, record, key, status):
    """Mark one item done in `record` and on disk."""
    for entry in record.get('items', []):
        if entry.get('key') == key:
            entry['done'] = True
            entry['status'] = status
    return _write(state_dir, tid, record)


def close(state_dir, tid):
    try:
        record_path(state_dir, tid).unlink()
    except FileNotFoundError:
        pass
    except OSError as exc:
        print(f'post_dispatch: cannot remove record of {tid}: {exc}',
              file=sys.stderr)


def set_next_step(state_dir, tid, record, next_step):
    record['next_step'] = next_step or ''
    return _write(state_dir, tid, record)


def merge_waits(state_dir, tid, record, since=None):
    """Keep in the record since when its merge waits because fleetd may not
    merge (managed only): such a record never gets too old. `since`: the
    time of a mark that could not be written before. False when it was not
    written."""
    if record.get('merge_waits'):
        return True
    record['merge_waits'] = time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                          time.gmtime(since))
    return _write(state_dir, tid, record, quiet=since is not None)


def waiting_merges(state_dir):
    """[(tid, since)] of the open records whose merge is still to be made
    and waits, `since` in epoch seconds."""
    out = []
    for path in sorted(Path(state_dir).glob(f'*{_SUFFIX}')):
        record = open_for(state_dir, path.name[:-len(_SUFFIX)])
        if (record is None or not record.get('merge_waits')
                or not any(e.get('kind') == 'auto_merge'
                           for e in pending(record))):
            continue
        try:
            out.append((record['tid'], calendar.timegm(time.strptime(
                str(record['merge_waits']), '%Y-%m-%dT%H:%M:%SZ'))))
        except (ValueError, OverflowError):
            continue
    return out


def merge_not_ready(results):
    """Whether the run stopped at a merge fleetd may not make now."""
    return bool(results) and results[-1].code == orchestration.NOT_READY


def pending(record, stage=STAGE_ALL):
    out = []
    for entry in record.get('items', []):
        if entry.get('done'):
            continue
        if stage == STAGE_BEFORE_INSPECTOR and entry.get('after_inspector'):
            continue
        out.append(entry)
    return out


def off_lock_pending(record, stage=STAGE_ALL):
    """Whether an item of `stage` is left that must run off the lock."""
    return any(is_off_lock(entry) for entry in pending(record, stage))


def rereview(record):
    """`(code, detail)` of a merge skip that goes back to review, kept in
    the record (merge-at-reviewed-commit, D6), or None."""
    value = record.get('rereview')
    if not isinstance(value, dict):
        return None
    code = value.get('code')
    if code not in orchestration.REVIEWED_REREVIEW_CODES:
        return None
    return code, str(value.get('detail') or '')


def comment_notice(record):
    """The pull requests a person commented on, kept in the record by the
    feedback check, or ''."""
    return str(record.get(COMMENT_NOTICE) or '')


def feedback(record):
    """The feedback check's answer kept in the record, or ''."""
    value = str(record.get('feedback') or '')
    return value if value in orchestration.phase_dispatch.PR_FEEDBACK_STEPS \
        else ''


def _bounded_runners():
    def _bash(item, ctx, lib_dir=None):
        return orchestration.run_bash_item(
            item, ctx, lib_dir=lib_dir, timeout=short_limit())

    def _flow(item, ctx, lib_dir=None):
        return orchestration.run_flow_trigger(
            item, ctx, lib_dir=lib_dir, timeout=_timeout(TIMEOUT_FLOW))

    def _merge(item, ctx, lib_dir=None):
        return orchestration.run_auto_merge(item, ctx, lib_dir=lib_dir)

    def _feedback(item, ctx, lib_dir=None):
        return orchestration.run_pr_feedback_check(item, ctx, lib_dir=lib_dir)

    return {'bash': _bash, 'flow_trigger': _flow, 'auto_merge': _merge,
            FEEDBACK_KIND: _feedback}


def _opened_epoch(record):
    try:
        return calendar.timegm(time.strptime(
            str(record.get('opened_at') or ''), '%Y-%m-%dT%H:%M:%SZ'))
    except (ValueError, OverflowError):
        return None


def stale_reason(record, fenced_generation=0, position='', now=None):
    """Why an open record must not be resumed, or ''.

    - The fence has superseded the record's generation (`flow.sh` refuses a
      caller whose generation is at or below the fenced one, so the trigger
      would be refused and its item lost without a word).
    - The ticket's stored position is not the step the record names as
      next: something moved the ticket on after the record was opened.
    - The record is older than `MAX_AGE_S`, or its age cannot be read. Not
      one whose merge waits for fleetd itself (`merge_waits`).
    """
    try:
        generation = int(record.get('generation') or 0)
        fenced = int(fenced_generation or 0)
    except (TypeError, ValueError):
        return 'its generation is not a number'
    if generation and fenced and generation <= fenced:
        return (f'generation {generation} is superseded '
                f'(fence at {fenced})')
    next_step = str(record.get('next_step') or '')
    # The record is opened first and the position moved second, so a stop
    # between the two leaves the position at the finished step.
    if (position and next_step
            and position not in (next_step, str(record.get('step') or ''))):
        return (f'the ticket is at {position}, the record names '
                f'{next_step}')
    opened = _opened_epoch(record)
    if opened is None:
        return 'its opening time cannot be read'
    age = (time.time() if now is None else now) - opened
    if age > MAX_AGE_S and not record.get('merge_waits'):
        return f'it was opened {int(age // 3600)}h ago'
    return ''


def drop_stale(state_dir, record, log_file, reason):
    """Close a stale record, naming what was not run. Its unrun items
    belong to the superseded attempt and are not run by anyone."""
    tid = record.get('tid', '')
    names = [str(e.get('name') or '') for e in pending(record, STAGE_ALL)]
    _log(log_file or record.get('log_file'), 'warn',
         f'stale record of {record.get("step", "")} '
         f'gen={record.get("generation", 0)} closed: {reason}; not run: '
         + (', '.join(names) if names else 'nothing'))
    close(state_dir, tid)
    return names


def _log_once(log_file, status, text):
    """`_log`, unless the log already holds this exact message."""
    text = str(text).replace('|', '/').replace('\n', ' ')
    tail = f'|META|post-dispatch|{status}|{text}'
    try:
        with (worker_file.LogLines(log_file) if worker_file.zones_active()
              else open(log_file, errors='replace')) as fh:
            if any(line.rstrip('\n').endswith(tail) for line in fh):
                return
    except (OSError, TypeError):
        pass
    _log(log_file, status, text)


def _log(log_file, status, text):
    # `info` and `warn` only: a META line with `done` or `fail` in the status
    # field could be read as a phase terminal by a log reader.
    text = str(text).replace('|', '/').replace('\n', ' ')
    orchestration._append(log_file, f'|META|post-dispatch|{status}|{text}')


def _shutting_down(ctx):
    check = (ctx or {}).get('shutdown')
    try:
        return bool(check()) if check is not None else False
    except Exception:  # noqa: BLE001 - a broken check stops nothing
        return False


def superseded_result(results):
    for result in results or []:
        if result.status == orchestration.SUPERSEDED:
            return result
    return None


def run_pending(state_dir, record, table, ctx, stage=STAGE_ALL, lib_dir=None,
                runners=None, locked=False, keep_open=False):
    """Run the record's items that are not done, in order, marking each.

    `locked=True` is the call made under the supervisor's lock: it stops,
    with nothing failed, in front of the first item that must run off the
    lock (`is_off_lock`), and the caller parks the rest. `keep_open=True`
    leaves a finished record on disk for the caller to close once it has
    applied the result (the off-lock path: the decision is applied under the
    lock afterwards, and a stop in between must still find the record).

    With `ctx['superseded']` set (the off-lock path), the ticket is asked
    before each off-lock item whether it was restarted or stopped since
    (`orchestration.superseded_reason`). If so, that item and every later
    one do not run, nothing is marked and the record stays open for the
    caller to close as stale; the results end with a `SUPERSEDED` entry
    either way (`superseded_result`). An item that answers `SUPERSEDED`
    itself stops the sequence the same way, and so does a merge that answers
    `NOT_READY` (managed: `merge_not_ready`). With `ctx['shutdown']` set and
    true, the run stops in front of the next off-lock item with nothing
    added: the open record is what the next start finishes.

    Returns the `StepResult` list of what ran. Stops at an item whose script
    entry is not there (`UNAVAILABLE`) and at a blocking failure. The item
    that stopped the sequence is not marked and the record stays open: when
    the ticket is dispatched again, that item runs again and the items after
    it follow. A failed item that does not block is logged and the sequence
    goes on; an item that declares `"fail_log": "info-once"` (a re-check
    whose "not yet" is an answer, not a fault) is logged once per log as
    `info`. The record is closed here when no item is left.
    """
    tid = record.get('tid', '')
    step_id = record.get('step', '')
    runners = _bounded_runners() if runners is None else runners
    table_items = orchestration.orchestration_items(table, step_id,
                                                    'post_dispatch')
    results = []
    stopped = False
    for entry in pending(record, stage):
        if locked and is_off_lock(entry):
            return results
        index = entry.get('index')
        item = (table_items[index]
                if isinstance(index, int) and 0 <= index < len(table_items)
                else None)
        if entry.get('kind') == FEEDBACK_KIND and index is None:
            item = {'kind': FEEDBACK_KIND, 'blocking': False}
        elif (item is None or item.get('kind') != entry.get('kind')
                or _item_name(item) != entry.get('name')):
            # The table changed under an open record (fleetd was updated
            # between the two runs). Nothing to run for this entry.
            _log(ctx.get('LOG_FILE'), 'warn',
                 f'{step_id} {entry.get("name")}: not in the dispatch table '
                 f'any more, skipped')
            mark(state_dir, tid, record, entry['key'], orchestration.SKIPPED)
            continue
        if is_off_lock(entry) and _shutting_down(ctx):
            # fleetd is stopping: the rest waits, in the open record, for
            # the next start.
            stopped = True
            break
        stale = (orchestration.superseded_reason(ctx)
                 if is_off_lock(entry) else '')
        if stale:
            # Restarted, stopped or cancelled since the last item: nothing
            # more of this record runs. The answer is in the results, so
            # the caller cannot take a half-run record for a finished one.
            results.append(orchestration.StepResult(
                entry.get('kind'), orchestration.SUPERSEDED, stale,
                False, None))
            stopped = True
            break
        ran = orchestration._run_items([item], ctx, lib_dir=lib_dir,
                                       runners=runners)
        result = ran[0] if ran else orchestration.StepResult(
            item.get('kind'), orchestration.FAILED, 'did not run',
            orchestration._is_blocking(item), None)
        results.append(result)
        if (result.status == orchestration.SUPERSEDED
                or merge_not_ready(results)):
            stopped = True
            break
        if result.status == orchestration.UNAVAILABLE:
            _log(ctx.get('LOG_FILE'), 'warn',
                 f'{step_id} {entry.get("name")} has no usable entry; the '
                 f'record stays open: {result.detail}')
            stopped = True
            break
        if result.status == orchestration.FAILED and result.blocking:
            _log(ctx.get('LOG_FILE'), 'warn',
                 f'{step_id} {entry.get("name")} failed (blocking); the '
                 f'record stays open: {result.detail}')
            stopped = True
            break
        if (entry.get('kind') == FEEDBACK_KIND
                and result.status == orchestration.OK):
            # Kept with the mark, in one write: the route survives a stop.
            record['feedback'] = result.detail
            if getattr(result, 'code', ''):
                # A person commented on the pull request: a notice the
                # supervisor sends once when it settles the record. Never a
                # route.
                record[COMMENT_NOTICE] = str(result.code)[:512]
        if (entry.get('kind') == 'auto_merge'
                and result.status == orchestration.SKIPPED
                and getattr(result, 'code', '')
                in orchestration.REVIEWED_REREVIEW_CODES):
            # merge-at-reviewed-commit (D6): the pull request is not at the
            # commit the review saw; the ticket goes back to review. Kept
            # with the mark, as the feedback answer is.
            record['rereview'] = {'code': result.code,
                                  'detail': str(result.detail or '')[:512]}
        mark(state_dir, tid, record, entry['key'], result.status)
        if result.status == orchestration.FAILED:
            if item.get('fail_log') == 'info-once':
                _log_once(ctx.get('LOG_FILE'), 'info',
                          f'{step_id} {entry.get("name")}: not ok yet '
                          f'(continuing)')
            else:
                _log(ctx.get('LOG_FILE'), 'warn',
                     f'{step_id} {entry.get("name")} failed (continuing): '
                     f'{result.detail}')
    if stopped:
        return results
    if not pending(record, STAGE_ALL) and not keep_open:
        finish(state_dir, record, ctx.get('LOG_FILE'))
    return results


def finish(state_dir, record, log_file=''):
    """Close a record whose items are all done, with its `done` line."""
    _log(log_file or record.get('log_file'), 'info',
         f'done {record.get("step", "")} gen={record.get("generation", 0)}')
    close(state_dir, record.get('tid', ''))


def blocking_failure(results):
    for result in results or []:
        if result.status == orchestration.FAILED and result.blocking:
            return result
    return None
