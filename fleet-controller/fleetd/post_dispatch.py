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

The record is a file beside fleetd's exit records and not a table in
`fleet-state.db`: a new table needs a schema version, and a fleetd rolled
back to the version before it refuses a store with a newer one.

Which items: `kind` `bash` and `flow_trigger` only (`LOCAL_KINDS`). They are
local scripts, run under the supervisor's lock with a short timeout
(`TIMEOUT_BASH`, `TIMEOUT_FLOW`; `FLEET_ROUTER_STEP_TIMEOUT` overrides both).
`auto_merge` talks to the network and is run off the lock by a later slice.
Which steps: `STEPS`.

Order: the table's. Items listed after the step's `inspector` item run after
the inspector (`after_inspector`), as the manual router does.

No function here raises into the supervisor's cycle.
"""

import json
import os
import sys
import time
from pathlib import Path

from fleetd import orchestration

try:
    from fleetd import router_step as _router_step_mod
except ImportError:  # pragma: no cover - router_step unavailable
    _router_step_mod = None

# Steps whose `run` post-dispatch items fleetd executes on the reap path.
STEPS = frozenset({'STEP_4', 'STEP_4_5'})

# Item kinds run here, under the lock.
LOCAL_KINDS = frozenset({'bash', 'flow_trigger'})

TIMEOUT_BASH = 30
TIMEOUT_FLOW = 60

STAGE_BEFORE_INSPECTOR = 'before-inspector'
STAGE_ALL = 'all'

_SUFFIX = '-post-dispatch.json'


def _timeout(default):
    if _router_step_mod is not None:
        return _router_step_mod._timeout(default)
    return default


def record_path(state_dir, tid):
    return Path(state_dir) / f'{tid}{_SUFFIX}'


def _item_name(item):
    return str(item.get('script') or item.get('trigger') or '')


def plan_items(table, step_id):
    """The record's item list for `step_id`: every `run` item of a local
    kind, in table order, with whether it sits after the inspector item."""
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
                or kind not in LOCAL_KINDS):
            continue
        planned.append({
            'key': f'{index}:{kind}:{_item_name(item)}',
            'index': index,
            'kind': kind,
            'name': _item_name(item),
            'after_inspector': after_inspector,
            'done': False,
            'status': '',
        })
    return planned


def has_items(table, step_id):
    return step_id in STEPS and bool(plan_items(table, step_id))


def _write(state_dir, tid, record):
    """Write the record atomically. Returns True on success."""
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
        print(f'post_dispatch: cannot write {path}: {exc}', file=sys.stderr)
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False


def open_record(state_dir, tid, step_id, generation, next_step, table,
                log_file='', hb_log_file='', env_file='', reason=''):
    """Open the pending record for one finished phase. Returns the record,
    or None when the step has no item or the record cannot be written."""
    items = plan_items(table, step_id) if step_id in STEPS else []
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
    return record if _write(state_dir, tid, record) else None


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


def pending(record, stage=STAGE_ALL):
    out = []
    for entry in record.get('items', []):
        if entry.get('done'):
            continue
        if stage == STAGE_BEFORE_INSPECTOR and entry.get('after_inspector'):
            continue
        out.append(entry)
    return out


def _bounded_runners():
    def _bash(item, ctx, lib_dir=None):
        return orchestration.run_bash_item(
            item, ctx, lib_dir=lib_dir, timeout=_timeout(TIMEOUT_BASH))

    def _flow(item, ctx, lib_dir=None):
        return orchestration.run_flow_trigger(
            item, ctx, lib_dir=lib_dir, timeout=_timeout(TIMEOUT_FLOW))

    return {'bash': _bash, 'flow_trigger': _flow}


def _log(log_file, status, text):
    # `info` and `warn` only: a META line with `done` or `fail` in the status
    # field could be read as a phase terminal by a log reader.
    text = str(text).replace('|', '/').replace('\n', ' ')
    orchestration._append(log_file, f'|META|post-dispatch|{status}|{text}')


def run_pending(state_dir, record, table, ctx, stage=STAGE_ALL, lib_dir=None,
                runners=None):
    """Run the record's items that are not done, in order, marking each.

    Returns the `StepResult` list of what ran. Stops at an item whose script
    entry is not there (`UNAVAILABLE`) and at a blocking failure; the items
    after it stay unmarked for the caller to drop (`close`). A failed item
    that does not block is logged and the sequence goes on. The record is
    closed here when no item is left.
    """
    tid = record.get('tid', '')
    step_id = record.get('step', '')
    runners = _bounded_runners() if runners is None else runners
    table_items = orchestration.orchestration_items(table, step_id,
                                                    'post_dispatch')
    results = []
    stopped = False
    for entry in pending(record, stage):
        index = entry.get('index')
        item = (table_items[index]
                if isinstance(index, int) and 0 <= index < len(table_items)
                else None)
        if (item is None or item.get('kind') != entry.get('kind')
                or _item_name(item) != entry.get('name')):
            # The table changed under an open record (fleetd was updated
            # between the two runs). Nothing to run for this entry.
            _log(ctx.get('LOG_FILE'), 'warn',
                 f'{step_id} {entry.get("name")}: not in the dispatch table '
                 f'any more, skipped')
            mark(state_dir, tid, record, entry['key'], orchestration.SKIPPED)
            continue
        ran = orchestration._run_items([item], ctx, lib_dir=lib_dir,
                                       runners=runners)
        result = ran[0] if ran else orchestration.StepResult(
            item.get('kind'), orchestration.FAILED, 'did not run',
            orchestration._is_blocking(item), None)
        results.append(result)
        if result.status == orchestration.UNAVAILABLE:
            stopped = True
            break
        mark(state_dir, tid, record, entry['key'], result.status)
        if result.status == orchestration.FAILED:
            _log(ctx.get('LOG_FILE'), 'warn',
                 f'{step_id} {entry.get("name")} failed'
                 + (' (blocking)' if result.blocking else ' (continuing)')
                 + f': {result.detail}')
            if result.blocking:
                stopped = True
                break
    if stopped:
        close(state_dir, tid)
    elif not pending(record, STAGE_ALL):
        _log(ctx.get('LOG_FILE'), 'info',
             f'done {step_id} gen={record.get("generation", 0)}')
        close(state_dir, tid)
    return results


def blocking_failure(results):
    for result in results or []:
        if result.status == orchestration.FAILED and result.blocking:
            return result
    return None
