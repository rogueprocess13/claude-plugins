"""
The files a worker and fleetd hand to each other (control-state-split,
design D5): the Stop hook's record, the cooperative-stop files, and the
worker's ledger of background processes.

With `FLEET_CONTROL_STATE_DIR` unset they are where they always were, in the
state directory under their long names, and this module reads and writes
them there.

With it set (the split layout) each ticket has its own directory,
`<exchange root>/<tid>/`, and the names are short: `gen<N>-hook.json`,
`pinger-stop`, `watchdog-stop`, `bgpids.txt`. Then:

- fleetd makes the ticket's directory before it starts a worker, and removes
  a hook record that is already there for the generation about to start: a
  record that exists before its worker does was not written by that worker.
- When fleetd records a worker's exit it ingests the hook record of that
  ticket and that generation, and no other: it reads the file through the
  hardened reader, keeps `last_assistant_message` (text, cut to 4000
  characters), writes that as its own copy in the control root under
  another name (`<tid>-gen<N>-hook.accepted.json`), and removes the exchange
  file. A second ingest finds no exchange file and returns the copy.
- A record that is a link, is too large or does not parse is removed, one
  line is printed, and nothing is stored.
- Every open is relative to a directory descriptor (`worker_file.open_root`,
  `open_child`): a ticket directory that was replaced by a link is refused,
  and nothing is read, written or removed through it.

**Limits.** Workers are one Linux user, so one worker can write another
ticket's exchange files; and a worker can write its own record as often as
it likes before it exits. The record's text is untrusted: it feeds the exit
record, a diagnostic tail in the pipeline log and notice text, and no
decision.

Stdlib only.
"""

import json
import os
from pathlib import Path

from fleetd import control_state
from fleetd import worker_file

STOP_TYPES = ('pinger', 'watchdog')
MESSAGE_LIMIT = 4000
_FIELD = 'last_assistant_message'


def _close(fd):
    try:
        os.close(fd)
    except OSError:
        pass


def _ticket_dir(state_dir, tid, create, environ=None):
    """Result whose data is a descriptor of `<exchange root>/<tid>` (split
    layout only). The caller closes it."""
    try:
        root_path = control_state.exchange_root(state_dir, environ)
    except control_state.ControlStateError:
        return worker_file.Result(False, None, 'setting')
    root = worker_file.open_root(root_path)
    if not root.ok:
        return root
    try:
        return worker_file.open_child(root.data, tid, create=create)
    finally:
        _close(root.data)


def _clean(record):
    """What fleetd keeps of a hook record: the last message, as text."""
    message = record.get(_FIELD)
    if not isinstance(message, str) or not message:
        return {}
    return {_FIELD: message[:MESSAGE_LIMIT]}


def prepare(state_dir, tid, generation, environ=None):
    """Before a worker of `generation` starts: make the ticket's exchange
    directory and remove a hook record already there for that generation.

    Split layout only; today's layout needs nothing and gets nothing.
    Returns True when the directory is ready (or the layout is not split).
    Never raises: a directory that cannot be made or opened is one stderr
    line, and the worker starts without it.
    """
    if not control_state.split(environ):
        return True
    opened = _ticket_dir(state_dir, tid, True, environ)
    if not opened.ok:
        worker_file.report('exchange directory', tid, opened.reason)
        return False
    try:
        name = control_state.path(
            'hook-record', state_dir, environ, tid=tid,
            generation=generation).name
        worker_file.remove(opened.data, name)
    except (control_state.ControlStateError, KeyError, OSError):
        pass
    finally:
        _close(opened.data)
    return True


def write_stop_files(state_dir, tid, environ=None):
    """Create the cooperative-stop files the worker's pinger and watchdog
    watch. Idempotent. Through the hardened writer in both layouts: a link
    at a stop file's name is never followed. Never raises."""
    if not control_state.split(environ):
        for stop_type in STOP_TYPES:
            worker_file.append_line_path(control_state.path(
                'stop-file', state_dir, environ, tid=tid,
                stop_type=stop_type), '')
        return
    opened = _ticket_dir(state_dir, tid, True, environ)
    if not opened.ok:
        worker_file.report('exchange directory', tid, opened.reason)
        return
    try:
        for stop_type in STOP_TYPES:
            worker_file.append_line(opened.data, f'{stop_type}-stop', '',
                                    where=f'{tid}/{stop_type}-stop')
    finally:
        _close(opened.data)


def accepted_path(state_dir, tid, generation, environ=None):
    """fleetd's own copy of an accepted hook record (split layout)."""
    return control_state.path('hook-accepted', state_dir, environ, tid=tid,
                              generation=generation)


def _read_accepted(state_dir, tid, generation, environ):
    try:
        with open(accepted_path(state_dir, tid, generation, environ)) as fh:
            data = json.load(fh)
    except (OSError, ValueError, control_state.ControlStateError):
        return {}
    return data if isinstance(data, dict) else {}


def ingest_hook_record(state_dir, tid, generation, environ=None):
    """The Stop hook's record for this ticket and generation, as a dict
    (`{}` when there is none). Called when fleetd records that worker's
    exit, with the generation from fleetd's own record.

    Today's layout: the record is read where the hook wrote it, through the
    hardened reader, and left there.

    Split layout: read once from the ticket's exchange directory, stored as
    fleetd's own copy in the control root, and the exchange file removed. A
    refused record is removed and reported in one stderr line. Never raises.
    """
    try:
        if not control_state.split(environ):
            record = worker_file.read_json_path(control_state.path(
                'hook-record', state_dir, environ, tid=tid,
                generation=generation))
            return record.data if record.ok else {}
        return _ingest_split(state_dir, tid, generation, environ)
    except Exception:  # noqa: BLE001 - the reap path must go on
        return {}


def _ingest_split(state_dir, tid, generation, environ):
    opened = _ticket_dir(state_dir, tid, False, environ)
    if not opened.ok:
        if opened.reason != worker_file.ABSENT:
            worker_file.report('hook record', f'{tid} gen{generation}',
                               f'exchange directory: {opened.reason}')
        return _read_accepted(state_dir, tid, generation, environ)
    try:
        name = control_state.path(
            'hook-record', state_dir, environ, tid=tid,
            generation=int(generation)).name
        record = worker_file.read_json(opened.data, name)
        if not record.ok:
            if record.reason == worker_file.ABSENT:
                return _read_accepted(state_dir, tid, generation, environ)
            worker_file.remove(opened.data, name)
            worker_file.report('hook record', f'{tid} gen{generation}',
                               record.reason)
            return {}
        kept = _clean(record.data)
        if kept:
            target = accepted_path(state_dir, tid, generation, environ)
            worker_file.write_atomic_path(target, json.dumps(kept), 0o600)
        worker_file.remove(opened.data, name)
        return kept
    finally:
        _close(opened.data)


def exchange_dir_path(state_dir, tid, environ=None):
    """The ticket's exchange directory as a path, for messages and tests."""
    return Path(control_state.exchange_dir(state_dir, tid, environ))
