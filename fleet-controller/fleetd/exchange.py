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
  file. The copy is always written, `{}` when there was no record or
  nothing to keep: it is the mark that the ingest happened.
- First wins: with the copy there, a record found in the exchange directory
  later is removed unread and the copy is returned.
- A record that is a link, is too large or does not parse is removed, one
  line is printed, and `{}` is stored.
- Every open is relative to a directory descriptor (`worker_file.open_root`,
  `open_child`): a ticket directory that was replaced by a link is refused,
  and nothing is read, written or removed through it.

Two-user deployment (a deployment file that says so; two-user-split, slice
P4). The folders have one owner, one group and one mode each, and every
open checks all three:

- the exchange root belongs to control, has the workspace group of the
  deployment file and mode 0711: a worker can enter it and can neither list
  it nor make a name in it. fleetd does not make it and does not change it;
- a ticket's folder belongs to control, has the workspace group and mode
  3770: the worker writes its own files there and cannot remove or rename
  control's (the sticky bit). fleetd makes it before the worker starts.
  A folder that control owns with another group or mode gets them again at
  that point; a folder of another owner is refused and never changed;
- a deployment file with no `workspace_gid` names no group, so nothing is
  opened (`no-workspace-gid`) and the self-check item `worker-dirs` fails;
- before a worker starts fleetd also removes the stop files of the ticket:
  the worker cannot remove control's files itself.

**Limits.** Workers are one Linux user, so one worker can write another
ticket's exchange files; and a worker can write its own record as often as
it likes before it exits. The record's text is untrusted: it feeds the exit
record, a diagnostic tail in the pipeline log and notice text, and no
decision.

Stdlib only.
"""

import json
import os
import stat
from pathlib import Path

from fleetd import control_state
from fleetd import worker_file

STOP_TYPES = ('pinger', 'watchdog')
#: Modes of a two-user deployment (design K3 of the change two-user-split).
ROOT_MODE = worker_file.EXCHANGE_ROOT_MODE
TICKET_MODE = worker_file.TICKET_DIR_MODE
NO_GROUP = worker_file.NO_GROUP


def shapes():
    """(root shape, ticket folder shape) in a two-user deployment, None
    with no deployment file, or the reason (a str) when the deployment
    file names no workspace group."""
    return worker_file.ticket_folder_shapes()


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
    # The one function that makes or opens a ticket's folder; a control-run
    # script's `wz_mkdir` reaches the same one (`make_shared_dir_path`).
    return worker_file.open_ticket_folder(root_path, tid, create)


def _clean(record):
    """What fleetd keeps of a hook record: the last message, as text."""
    message = record.get(_FIELD)
    if not isinstance(message, str) or not message:
        return {}
    return {_FIELD: message[:MESSAGE_LIMIT]}


class NotReady(OSError):
    """A two-user deployment's exchange folder is not ready for a worker:
    `name` is the folder or the file in it that control could not take, or
    the name of control's own copy of a hook record that it could not
    remove (`accepted_path`)."""

    def __init__(self, name, reason, folder=False):
        super().__init__(f'exchange folder not ready: {name} ({reason})')
        self.name = name
        self.reason = reason
        self.folder = folder    # the folder itself, not a name in it


def prepare(state_dir, tid, generation, environ=None, strict=False):
    """Before a worker of `generation` starts: make the ticket's exchange
    directory and remove a hook record already there for that generation.

    Split layout only; today's layout needs nothing and gets nothing.
    Returns True when the directory is ready (or the layout is not split).
    Never raises: a directory that cannot be made or opened is one stderr
    line, and the worker starts without it. With `strict`, and only in a
    two-user deployment, it raises `NotReady` instead: there the worker has
    no other place for its hook record and ledger, and a name control could
    not take must hold the ticket, not pass for done. fleetd's own copy of
    an earlier record for this generation, in the control directory, is
    such a name too: left there, it would be read as this worker's record.
    """
    try:
        return _prepare(state_dir, tid, generation, environ, strict)
    except NotReady:
        raise
    except Exception as exc:  # noqa: BLE001 - never into spawn_worker
        worker_file.report('exchange directory', repr(tid),
                           type(exc).__name__)
        return False


def _prepare(state_dir, tid, generation, environ, strict=False):
    if not control_state.split(environ):
        return True
    strict = strict and worker_file.zones_active()
    opened = _ticket_dir(state_dir, tid, True, environ)
    if not opened.ok:
        worker_file.report('exchange directory', repr(tid), opened.reason)
        if strict:
            raise NotReady(opened.reason, opened.reason, folder=True)
        return False
    refused = None
    try:
        name = control_state.path(
            'hook-record', state_dir, environ, tid=tid,
            generation=generation).name
        names = [name]
        if worker_file.zones_active():
            # Two-user deployment: a stop file is control's, and the sticky
            # bit keeps the worker from removing it as it does today when
            # it starts its helpers. A stop is for the worker before this
            # one.
            names += [f'{stop_type}-stop' for stop_type in STOP_TYPES]
            # What an earlier pass moved out of the way of these names.
            worker_file.sweep_aside(opened.data)
        for each in names:
            # A folder a worker made at one of these names is moved aside
            # by `remove` in a two-user deployment. A name that is still
            # taken is never counted as removed.
            gone = worker_file.remove(opened.data, each)
            if not gone.ok and worker_file.zones_active():
                worker_file.report('exchange file', f'{tid}/{each}',
                                   gone.reason)
                refused = refused or (each, gone.reason)
        # fleetd's copy from an earlier worker of the same generation number
        # (a state directory that lost its generation count) is not this
        # worker's either. A copy that stays is given to this worker's
        # ingest as its own record, so it is never left without a line,
        # and with `strict` it is a name control could not take, like the
        # ones above: the ticket is held and the start is tried again.
        target = accepted_path(state_dir, tid, generation, environ)
        gone = worker_file.remove_path(target)
        if not gone.ok and gone.reason != worker_file.ABSENT:
            worker_file.report('hook record copy', target, gone.reason)
            refused = refused or (Path(target).name, gone.reason)
    except (control_state.ControlStateError, KeyError, OSError) as exc:
        worker_file.report('exchange directory', repr(tid),
                           type(exc).__name__)
    finally:
        _close(opened.data)
    if refused and strict:
        raise NotReady(*refused)
    return True


#: In the folder of the approved plan: who approved it, and the earlier
#: versions of its regression risk that a person saw (`regression-risk.sh`).
APPROVED_RISKS = 'approved-risks'


def plan_copy_name(tid):
    return f'{tid}.plan'


def place(state_dir, tid, facts, answers, plan=None, environ=None):
    """Managed deployment, before the fork: put what control tells the worker
    into the ticket's folder, or raise `NotReady`. The worker cannot change
    any of it: control owns each entry and the folder has the sticky bit.

    `<tid>.facts`  control's facts as they are now
    `answers.json` what persons answered, always there
    `<tid>.plan/`  the approved plan ({path: bytes}), for the step that
                   implements. Any other step (`plan` None) starts without
                   one: a copy says that the work may start.

    The old copy goes first, so a stop at any point, or a full disk, leaves
    no plan of an earlier approval. All is written anew for each worker."""
    if not control_state.split(environ):
        raise NotReady(control_state.CONTROL_SETTING, 'not-set', folder=True)
    opened = _ticket_dir(state_dir, tid, True, environ)
    if not opened.ok:
        raise NotReady(opened.reason, opened.reason, folder=True)
    texts = {f'{tid}.facts': facts, 'answers.json': answers}
    copy = plan_copy_name(tid)
    try:
        worker_file.sweep_aside(opened.data)
        _sweep_unfinished(opened.data, texts)
        steps = [(copy, lambda: worker_file.remove_tree(opened.data, copy))]
        steps += [(name, lambda name=name, text=text: worker_file.write_atomic(
            opened.data, name, text, 0o640, where=f'{tid}/{name}'))
            for name, text in texts.items()]
        if plan is not None:
            steps.append((copy, lambda: worker_file.place_tree(
                opened.data, copy, plan)))
        for name, step in steps:
            done = step()
            if not done.ok:
                raise NotReady(name, done.reason)
    finally:
        _close(opened.data)


def _sweep_unfinished(dirfd, names):
    """Remove what a stopped fleetd left of a write of these names."""
    starts = tuple(f'.{name}.tmp.' for name in names)
    try:
        left = [n for n in os.listdir(dirfd) if n.startswith(starts)]
    except OSError:
        return
    for name in left:
        worker_file.remove(dirfd, name)


def _controls_file(dirfd, name):
    """Whether `name` is a regular file of this process's user."""
    try:
        st = os.lstat(name, dir_fd=dirfd)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid()


def write_stop_files(state_dir, tid, environ=None):
    """Create the cooperative-stop files the worker's pinger and watchdog
    watch. Idempotent. Through the hardened writer in both layouts: a link
    at a stop file's name is never followed. Never raises. In the split
    layout it makes the ticket's folder when that is absent, and in a
    two-user deployment gives control's own folder its shape again."""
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
            if worker_file.zones_active():
                # Two-user deployment: a file control makes, never one it
                # opens. Control's own file there already is the stop;
                # anything else at the name (a worker's file or folder) is
                # replaced, a folder by moving it aside first.
                name = f'{stop_type}-stop'
                made = worker_file.create_new(opened.data, name, '', 0o640)
                if not made.ok and made.reason == 'exists' \
                        and not _controls_file(opened.data, name):
                    made = worker_file.write_atomic(
                        opened.data, name, '', 0o640,
                        where=f'{tid}/{name}')
                if not made.ok and made.reason != 'exists':
                    worker_file.report('stop file', f'{tid}/{name}',
                                       made.reason)
                continue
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
            where = control_state.path(
                'hook-record', state_dir, environ, tid=tid,
                generation=generation)
            record = worker_file.report_read(
                'hook record read', where, worker_file.read_json_path(where))
            return record.data if record.ok else {}
        return _ingest_split(state_dir, tid, generation, environ)
    except Exception:  # noqa: BLE001 - the reap path must go on
        return {}


def _ingest_split(state_dir, tid, generation, environ):
    """First wins. Once fleetd has its own copy for a ticket and generation
    (written by the first ingest, `{}` when there was nothing to keep), a
    record that appears in the exchange directory later is removed unread
    and the copy is returned."""
    generation = int(generation)
    target = accepted_path(state_dir, tid, generation, environ)
    name = control_state.path('hook-record', state_dir, environ, tid=tid,
                              generation=generation).name
    where = f'{tid} gen{generation}'
    opened = _ticket_dir(state_dir, tid, False, environ)
    try:
        if os.path.lexists(target):
            if opened.ok:
                worker_file.remove(opened.data, name)
            return _read_accepted(state_dir, tid, generation, environ)
        kept = {}
        if not opened.ok:
            if opened.reason != worker_file.ABSENT:
                worker_file.report('hook record', where,
                                   f'exchange directory: {opened.reason}')
        else:
            record = worker_file.read_json(opened.data, name, where=where)
            if record.ok:
                kept = _clean(record.data)
            elif record.reason != worker_file.ABSENT:
                worker_file.report('hook record', where, record.reason)
        # The mark of "ingested", written before the exchange file goes:
        # when it cannot be written the file stays for a later try.
        written = worker_file.write_atomic_path(target, json.dumps(kept),
                                                0o600)
        if not written.ok:
            worker_file.report('hook record copy', target, written.reason)
            return kept
        if opened.ok:
            worker_file.remove(opened.data, name)
        return kept
    finally:
        if opened.ok:
            _close(opened.data)


def exchange_dir_path(state_dir, tid, environ=None):
    """The ticket's exchange directory as a path, for messages and tests."""
    return Path(control_state.exchange_dir(state_dir, tid, environ))
