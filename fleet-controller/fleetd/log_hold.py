"""
The hold for a ticket whose log fleetd cannot read (control-trust-audit).

fleetd decides on a ticket's pipeline log and outbox. When one of them is a
symbolic link, a FIFO, a device, a directory, a file fleetd may not open, or
a file over the read limit (`FLEET_LOG_READ_LIMIT_MB`), every reader of
`worker_file` returns its "cannot read" value. That value alone must never
drive a decision: "no outcome line" would read as "run it again" and "no
loop line" as "the cap is not reached". So the supervisor asks this module
before it dispatches, advances or reconciles a ticket, and a ticket with an
unreadable log is left where it is for that cycle.

    code     LOG_UNREADABLE
    reason   link | not-regular | oversize | error | not-directory; in a
             two-user deployment also root-replaced (the zone root's name
             leads to another folder) and hard-link (a log control owns has
             a second link, so fleetd's own lines in it are refused)
    scope    the one ticket; every other ticket goes on in the same cycle
    told     one line in fleetd's own log and one notice per (ticket,
             reason); nothing is written to the worker's log, which is the
             file that cannot be read
    shown    `GET /health` (`log_unreadable`) and
             `<state_dir>/fleetd-log-unreadable.json`, which the dashboard
             and the report print as "Log unreadable" lines
    cleared  by itself, at the first cycle the file can be read again

A missing file is not a hold: it keeps the meaning it had (a ticket that
has not started).

The state lives in memory and in the state file; the file is what keeps a
restarted fleetd from sending the notice again. All of it is bookkeeping:
no function here raises, and a failure here never stops a cycle.

**Not a protection.** fleetd and its workers are one Linux user. A worker
that wants its ticket held can plant a link; one that wants it released can
remove it. What this removes is fleetd following the link, blocking on the
FIFO, reading an endless file, or taking "cannot read" for "nothing there".

Stdlib only.
"""

import glob
import json
import os
import re
import sys
import time

try:
    from fleetd import control_state, worker_file
except ImportError:  # pragma: no cover - run as a script from fleetd/
    import control_state
    import worker_file

CODE = 'LOG_UNREADABLE'
STATE_FILE = 'fleetd-log-unreadable.json'
#: A second notice for the same (ticket, reason) is sent only this long
#: after the first, so a file that flips back and forth costs one message.
NOTICE_AGAIN_SECS = 24 * 3600
_NOTICED_MAX = 512
#: The state file is read through the hardened reader with this limit.
STATE_LIMIT = 256 * 1024
#: A ticket id longer than this is not one.
TID_MAX = 64
_REASONS = ('link', 'not-regular', 'oversize', 'error', 'not-directory',
            'root-replaced', 'hard-link')
_TID_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9_-]*$')

#: File names fleetd reads per ticket in the log directory. The longest
#: suffix is first, so `<tid>-pipeline.log.verify-ctl` is not read as a log.
SUFFIXES = ('-pipeline.log.verify-ctl', '-pipeline.log', '-outbox.jsonl',
            '-activity.log', '-heartbeat.log')


def probe_paths(pipeline_log, log_dir, tid):
    """The files probed for a ticket: its pipeline log, then its outbox."""
    return [pipeline_log, os.path.join(os.fspath(log_dir), tid + SUFFIXES[2])]


#: What a hold put off, kept across a fleetd restart: without it a worker
#: that exited under a hold would get no terminal check, no reconcile and
#: no notice when fleetd was restarted before the file was fixed.
DEFERRED_FILE = 'fleetd-log-hold-deferred.json'
#: At most this many notices per cycle; the rest wait for a later cycle.
NOTICES_PER_CYCLE = 5
#: A job whose action raised is tried again on later passes, this often.
REDRIVE_TRIES = 3
# After those tries the job is kept and tried again at this interval, and
# the ticket is listed with this reason until a try succeeds.
REPLAY_FAILED = 'replay-failed'
REPLAY_RETRY_SECS = 600
# At most this many tickets are tried again that way (memory is bounded);
# one more is given up as before, until a fleetd restart.
REPLAY_FAILED_MAX = 512
#: Exit-record actions that say the reap was already taken up.
_TAKEN_UP = ('terminal', 'reconcile-attempted')


#: The file is read through the hardened reader with this limit.
DEFERRED_LIMIT = 64 * 1024
#: More jobs than this in one file is not a file fleetd wrote.
DEFERRED_MAX_JOBS = 512
_EXIT_TYPES = ('exit', 'signal', 'unknown')
_REAP_KEYS = frozenset(('how', 'generation', 'exit_code', 'exit_type'))
_RECONCILE_KEYS = frozenset(('how',))


def deferred_path(state_dir):
    """Where the file is: the control directory (the state directory as
    given when the layout is not split)."""
    return os.path.join(
        os.fspath(control_state.control_root(state_dir)), DEFERRED_FILE)


def _int(value, low, high):
    return (isinstance(value, int) and not isinstance(value, bool)
            and low <= value <= high)


def encode_jobs(jobs):
    """The file form of `jobs` (see `save_deferred`): a dict of ticket id
    to `{how, ...}`. Of a reap only the generation, the exit code and the
    exit type are kept. Shared with `control_hold`."""
    out = {}
    for tid, job in jobs.items():
        if job and job[0] in ('reap', 'replay') and len(job) == 4:
            generation = (job[1].get('generation', 0)
                          if job[0] == 'reap' else job[1])
            out[str(tid)] = {'how': 'reap', 'generation': generation,
                             'exit_code': job[2], 'exit_type': job[3]}
        else:
            out[str(tid)] = {'how': 'reconcile'}
    return out


def check_jobs(raw, known=None, exit_record=None):
    """The jobs of a file's `jobs` dict that pass the rules of
    `load_deferred`, as `(jobs, dropped)`. Shared with `control_hold`.
    May raise on input of a shape no rule expected; the callers catch."""
    jobs, dropped = {}, []
    for tid, job in raw.items():
        if not isinstance(tid, str) or not _TID_RE.match(tid):
            dropped.append('ticket-id')
            continue
        if not isinstance(job, dict):
            dropped.append('wrong-shape')
            continue
        if known is None or not known(tid):
            dropped.append('unknown-ticket')
            continue
        how = job.get('how')
        if how == 'reconcile':
            if set(job) != _RECONCILE_KEYS:
                dropped.append('keys')
                continue
            jobs[tid] = ('reconcile',)
            continue
        if how != 'reap':
            dropped.append('how')
            continue
        if set(job) != _REAP_KEYS:
            dropped.append('keys')
            continue
        generation, code, etype = (
            job['generation'], job['exit_code'], job['exit_type'])
        if (not _int(generation, 1, 10 ** 9)
                or not _int(code, -255, 255)
                or etype not in _EXIT_TYPES):
            dropped.append('types')
            continue
        record = exit_record(tid, generation) if exit_record else None
        if (not isinstance(record, dict)
                or record.get('tid') != tid
                or record.get('generation') != generation
                or record.get('exit_code') != code
                or record.get('exit_type') != etype):
            dropped.append('generation')
            continue
        action = record.get('action')
        if action in _TAKEN_UP or (
                isinstance(action, str) and action.startswith('skipped')):
            # fleetd's own record says this reap was already taken up
            # (a job kept for another try, then a restart).
            dropped.append('done')
            continue
        jobs[tid] = ('replay', generation, code, etype)
    return jobs, dropped


def save_deferred(state_dir, jobs):
    """Write the jobs a hold put off. A job is `('reap', entry, exit_code,
    exit_type)` (put off in this process), `('replay', generation,
    exit_code, exit_type)` (read back after a restart) or `('reconcile',)`.
    Of a reap only the generation, the exit code and the exit type are
    written: never a path, never the worker entry. An empty set removes the
    file. Written through the hardened writer (no link followed, mode
    0600). True when the file is current; never raises."""
    try:
        path = deferred_path(state_dir)
        if not jobs:
            result = worker_file.remove_path(path)
            return bool(result.ok or result.reason == worker_file.ABSENT)
        data = (json.dumps({'jobs': encode_jobs(jobs)}, sort_keys=True)
                + '\n').encode()
        return bool(worker_file.write_atomic_path(path, data, 0o600).ok)
    except Exception:  # noqa: BLE001 - bookkeeping never raises
        return False


def load_deferred(state_dir, known=None, exit_record=None):
    """The jobs `save_deferred` wrote, as `(jobs, dropped)`.

    **The file is untrusted input.** In the layout that is not split it is
    in a directory a worker can write. So: it is read through the hardened
    reader (no link followed, a regular file, at most `DEFERRED_LIMIT`
    bytes); a job is kept only when its ticket id has the id form and
    `known(tid)` is true (fleetd's own store row, queue entry or exit
    record); only the listed keys with the listed types are accepted, and
    any other key drops the job; a reap is kept only when
    `exit_record(tid, generation)` returns fleetd's own exit record of that
    generation with the same exit code and type. No path is ever taken
    from the file. With no `known` nothing is kept.

    A reap comes back as `('replay', generation, exit_code, exit_type)`,
    which the supervisor may answer with the notice and the scoped
    reconcile only, never with a phase advance. `dropped` is a list of
    reason codes, one per job (or one for the whole file); it holds no
    text from the file. Never raises."""
    jobs, dropped = {}, []
    try:
        result = worker_file.read_json_path(
            deferred_path(state_dir), DEFERRED_LIMIT)
        if not result.ok:
            if result.reason != worker_file.ABSENT:
                dropped.append(f'file:{result.reason}')
            return jobs, dropped
        data = result.data
        raw = data.get('jobs')
        if set(data) != {'jobs'} or not isinstance(raw, dict):
            return {}, ['file:wrong-shape']
        if len(raw) > DEFERRED_MAX_JOBS:
            return {}, ['file:too-many-jobs']
        jobs, dropped = check_jobs(raw, known, exit_record)
    except Exception:  # noqa: BLE001 - bookkeeping never raises
        return {}, ['file:error']
    return jobs, dropped


_EXIT_GLOB = '-gen*-exit.json'


def exit_records(state_dir, tid):
    """`{generation: path}` of the exit records fleetd keeps for a ticket.
    Names only; nothing is read. Never raises."""
    found = {}
    try:
        if not _TID_RE.match(tid):
            return found
        head, tail = _EXIT_GLOB.split('*')
        base = os.fspath(state_dir)
        for path in glob.glob(os.path.join(
                glob.escape(base), tid + _EXIT_GLOB)):
            number = os.path.basename(path)[len(tid) + len(head):-len(tail)]
            if number.isascii() and number.isdigit():
                found[int(number)] = path
    except Exception:  # noqa: BLE001
        return {}
    return found


def latest_exit_record(state_dir, tid, generation):
    """fleetd's exit record of `generation`, read through the hardened
    reader, when that is the ticket's latest one; else None."""
    try:
        records = exit_records(state_dir, tid)
        if not records or max(records) != generation:
            return None
        result = worker_file.read_json_path(records[generation])
        return result.data if result.ok else None
    except Exception:  # noqa: BLE001
        return None


def known_on_disk(state_dir, repos_root, tid):
    """True when fleetd's own files or the planner's name this ticket: a
    run record, a last-generation or fence marker, a post-dispatch record,
    an exit record, or a manifest under `repos_root`. Names only; nothing
    is read. Never raises."""
    try:
        if not _TID_RE.match(tid):
            return False
        base = os.fspath(state_dir)
        for suffix in ('-run.json', '-last-generation', '-fence',
                       '-post-dispatch.json'):
            if os.path.isfile(os.path.join(base, tid + suffix)):
                return True
        if exit_records(state_dir, tid):
            return True
        if repos_root and glob.glob(os.path.join(
                glob.escape(os.fspath(repos_root)), '.ticket-auto',
                'initiatives', '*', 'tickets', tid, 'planner',
                'manifest.json')):
            return True
    except Exception:  # noqa: BLE001
        return False
    return False


def tid_of(path, log_dir):
    """The ticket a log file belongs to, or '' when `path` is not one of a
    ticket's files directly in `log_dir`."""
    try:
        directory, name = os.path.split(os.fspath(path))
        if os.path.normpath(directory) != os.path.normpath(
                os.fspath(log_dir)):
            return ''
    except (TypeError, ValueError):
        return ''
    for suffix in SUFFIXES:
        if name.endswith(suffix) and len(name) > len(suffix):
            return name[:-len(suffix)]
    return ''


def notice_text(tid, reason, name):
    """The operator notice: fixed sentences, the ticket, the reason code
    and the file's name. No file content and no path."""
    what = {
        worker_file.LINK: 'is a symbolic link',
        worker_file.NOT_REGULAR: 'is not a regular file',
        worker_file.OVERSIZE: (
            f'is larger than the read limit '
            f'({worker_file.LOG_READ_SETTING})'),
        worker_file.NOT_DIRECTORY: 'is below a name that is not a folder',
        worker_file.ROOT_REPLACED: (
            'is in a folder that was replaced since fleetd started'),
        worker_file.HARD_LINK: (
            'has, or had, a second hard link, and fleetd does not add its '
            'own lines to such a file'),
    }.get(reason, 'cannot be opened')
    fix = {
        worker_file.OVERSIZE: 'Raise the limit or archive the file',
        worker_file.NOT_DIRECTORY: 'Put the folder back',
        worker_file.ROOT_REPLACED: (
            'Put the old folder back at its name, or restart fleetd'),
        worker_file.HARD_LINK: (
            'Find out who made the second link and remove it'),
    }.get(reason, 'Put a regular file back at that name')
    return (f'{CODE}: {tid} is held. {name} {what}, so fleetd does not '
            f'dispatch or advance this ticket. {fix}; the hold clears by '
            f'itself at the next cycle.')


def replay_notice_text(tid, error):
    """The operator notice for work a cleared hold put off and fleetd could
    not do: fixed sentences, the ticket and the name of the error type."""
    minutes = REPLAY_RETRY_SECS // 60
    return (f'{CODE}: the log of {tid} can be read again, but what the hold '
            f'put off failed {REDRIVE_TRIES} times ({error}). The ticket is '
            f'not queued and not reconciled. fleetd tries again every '
            f'{minutes} minutes; a fleetd restart reconciles the ticket.')


class LogHolds:
    """Which tickets are held for an unreadable log, and what was told.

    `paths_for(tid)` gives the files probed for a ticket (the pipeline log
    first). `log_dir()` gives the log directory, for the files a reader
    refused between two probes. Not thread-safe: call under the
    supervisor's lock.
    """

    def __init__(self, state_dir, paths_for, log_dir, probe=None, now=None):
        self._state_file = os.path.join(os.fspath(state_dir), STATE_FILE)
        try:
            self._trusted = bool(control_state.split())
        except Exception:  # noqa: BLE001
            self._trusted = False
        self._postponed = []    # holds whose notice waits for a later cycle
        self._paths_for = paths_for
        self._log_dir = log_dir
        self._probe = probe
        self._now = now or time.time
        self._holds = {}        # tid -> {reason, file, since}
        self._new = []          # holds not announced yet
        self._cleared = []      # tids whose hold ended since the last take
        self._noticed = {}      # "tid|reason" -> epoch of the last notice
        self._replay_failed = {}    # tid -> since, see `replay_failed`
        self._saved = None
        self.largest = (0, '')  # (bytes, file name) of the largest log seen
        self._load()

    # ── state file ─────────────────────────────────────────────────────

    def _load(self):
        """The notices already sent, from the state file.

        **The file is untrusted input.** It is read through the hardened
        reader (no link followed, a regular file, at most `STATE_LIMIT`
        bytes; a FIFO at the name is refused without a wait). Where the
        layout is not split the file is in a directory a worker can write,
        and fleetd has no record of its own to hold an entry against: an
        entry there could be written to keep a real hold quiet. So the
        entries are used only when the file is in the control directory
        (the split layout). Without them a restarted fleetd sends the
        notice of a standing hold once more: when in doubt, the notice is
        sent. An entry is kept only with a key of the form
        `<ticket id>|<reason code>` and a time that is a number and not in
        the future; a file with more than `_NOTICED_MAX` entries is not
        used. Never raises."""
        self._noticed = {}
        self._state_refused = ''
        try:
            result = worker_file.read_json_path(self._state_file, STATE_LIMIT)
            if not result.ok:
                if result.reason != worker_file.ABSENT:
                    self._state_refused = result.reason
                return
            if not self._trusted:
                return
            noticed = result.data.get('noticed')
            if not isinstance(noticed, dict) or len(noticed) > _NOTICED_MAX:
                return
            now = self._now()
            for key, when in noticed.items():
                if (not isinstance(key, str) or isinstance(when, bool)
                        or not isinstance(when, (int, float))):
                    continue
                tid, sep, reason = key.partition('|')
                if (not sep or len(tid) > TID_MAX
                        or not _TID_RE.fullmatch(tid)
                        or reason not in _REASONS):
                    continue
                when = float(when)
                if when != when or when < 0 or when > now + 60:
                    continue
                self._noticed[key] = when
        except Exception:  # noqa: BLE001 - bookkeeping never raises
            self._noticed = {}

    def save(self):
        """Write the state file when it changed. True when it is current."""
        try:
            payload = {'pid': os.getpid(), 'held': self.snapshot(),
                       'noticed': dict(self._noticed)}
            if self._replay_failed:
                # Its own key, not a `held` row: the readers of `held` tell
                # a person to put a file back, which is not the fix here.
                payload['replay_failed'] = sorted(self._replay_failed)
            text = json.dumps(payload, sort_keys=True)
            if text == self._saved:
                return True
            if (not payload['held'] and not payload['noticed']
                    and not self._replay_failed
                    and self._saved is None
                    and not os.path.exists(self._state_file)):
                # Nothing was ever held: an ordinary deployment gets no file.
                return True
            # The hardened writer: a link or a FIFO at the name is
            # replaced, never followed or written through.
            if not worker_file.write_atomic_path(
                    self._state_file, (text + '\n').encode(), 0o644).ok:
                return False
            self._saved = text
            return True
        except Exception:  # noqa: BLE001 - bookkeeping never raises
            return False

    # ── checks ─────────────────────────────────────────────────────────

    def _noted_paths(self, tid):
        try:
            log_dir = self._log_dir()
            return [p for p in {**worker_file.unreadable(),
                                **worker_file.append_refused()}
                    if tid_of(p, log_dir) == tid]
        except Exception:  # noqa: BLE001
            return []

    def noted_tids(self):
        """Tickets one of whose files a reader refused since its last good
        read, or an append was refused for and nobody was told yet."""
        try:
            log_dir = self._log_dir()
            return {t for t in (tid_of(p, log_dir)
                                for p in {**worker_file.unreadable(),
                                          **worker_file.append_refused()})
                    if t}
        except Exception:  # noqa: BLE001
            return set()

    def check(self, tid):
        """Probe the ticket's files now. The reason code when one cannot be
        read ('' when all can, or are missing). Never raises: a failure of
        the check itself is one stderr line and reads as readable, which is
        what fleetd did before this module."""
        try:
            return self._check(tid)
        except Exception as exc:  # noqa: BLE001
            try:
                print(f'fleetd: log hold check failed for {tid}: '
                      f'{type(exc).__name__}', file=sys.stderr)
            except Exception:  # noqa: BLE001
                pass
            return ''

    def _check(self, tid):
        paths = [os.fspath(p) for p in self._paths_for(tid)]
        primary = paths[0] if paths else ''
        for path in self._noted_paths(tid):
            if path not in paths:
                paths.append(path)
        found = None
        if self._probe is not None:
            results = [self._probe(path) for path in paths]
        else:
            results = worker_file.probe_log_paths(paths)
        held = self._holds.get(tid)
        refused = worker_file.append_refused()
        for path, result in zip(paths, results):
            name = os.path.basename(path)
            if path in refused and (result.ok or result.reason
                                    in (worker_file.HARD_LINK,
                                        worker_file.ABSENT)):
                # A line of fleetd's own was refused since the last check.
                # It holds the ticket until `take_new` has given it out,
                # also when the second link is gone again.
                told = (held is not None and tid not in self._new
                        and (held['reason'], held['file'])
                        == (worker_file.HARD_LINK, name))
                if told:
                    worker_file.forget_append_refused(path)
                elif found is None:
                    found = (refused[path], name)
                    continue
            if result.ok:
                if (path == primary and isinstance(result.data, int)
                        and result.data > self.largest[0]):
                    self.largest = (result.data, name)
            elif result.reason != worker_file.ABSENT and found is None:
                found = (result.reason, name)
        if found is None:
            if held is not None:
                del self._holds[tid]
                self._cleared.append(tid)
            return ''
        if held is None or (held['reason'], held['file']) != found:
            self._holds[tid] = {
                'reason': found[0], 'file': found[1],
                'since': time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                       time.gmtime(self._now()))}
            self._new.append(tid)
        return found[0]

    def reason(self, tid):
        """The reason the ticket is held for, without a new probe."""
        held = self._holds.get(tid)
        return held['reason'] if held else ''

    def held_tids(self):
        return set(self._holds)

    def snapshot(self):
        """[{tid, code, reason, file, since}], sorted by ticket."""
        return [{'tid': tid, 'code': CODE, 'reason': h['reason'],
                 'file': h['file'], 'since': h['since']}
                for tid, h in sorted(self._holds.items())]

    # ── work a cleared hold put off and fleetd could not do ────────────

    def replay_failed(self, tid):
        """List `tid` as `replay-failed`. False when the list is full and
        the ticket is not on it (the caller then gives the job up)."""
        if tid in self._replay_failed:
            return True
        if len(self._replay_failed) >= REPLAY_FAILED_MAX:
            return False
        self._replay_failed[tid] = time.strftime(
            '%Y-%m-%dT%H:%M:%SZ', time.gmtime(self._now()))
        return True

    def replay_done(self, tid):
        """Take `tid` off the list. True when it was on it."""
        return self._replay_failed.pop(tid, None) is not None

    def replay_failed_tids(self):
        return set(self._replay_failed)

    def health(self):
        """`snapshot()` plus one row per `replay-failed` ticket that is
        not held now (no file: every file of the ticket can be read)."""
        rows = self.snapshot()
        rows.extend({'tid': tid, 'code': CODE, 'reason': REPLAY_FAILED,
                     'file': '', 'since': since}
                    for tid, since in self._replay_failed.items()
                    if tid not in self._holds)
        rows.sort(key=lambda row: row['tid'])
        return rows

    # ── what to tell ───────────────────────────────────────────────────

    def _notice_due(self, tid, reason):
        last = self._noticed.get(f'{tid}|{reason}')
        return last is None or self._now() - last >= NOTICE_AGAIN_SECS

    def take_new(self):
        """[(tid, reason, file name, notify)] for each hold that began (or
        changed its reason) since the last call and still stands. `notify`
        is False when a notice for that (ticket, reason) was sent within
        `NOTICE_AGAIN_SECS`. Nothing is marked as told here: the caller
        calls `noticed` for a notice it sent and `postpone` for one it did
        not send."""
        out = []
        try:
            pending, self._new = self._new, []
            seen = set()
            for tid in pending:
                held = self._holds.get(tid)
                if held is None or tid in seen:
                    continue
                seen.add(tid)
                out.append((tid, held['reason'], held['file'],
                            self._notice_due(tid, held['reason'])))
        except Exception:  # noqa: BLE001
            pass
        return out

    def noticed(self, tid, reason):
        """The notice of this (ticket, reason) was sent now."""
        try:
            key = f'{tid}|{reason}'
            if (key not in self._noticed
                    and len(self._noticed) >= _NOTICED_MAX):
                oldest = min(self._noticed, key=self._noticed.get)
                del self._noticed[oldest]
            self._noticed[key] = self._now()
        except Exception:  # noqa: BLE001
            pass

    def postpone(self, tid):
        """The notice of this ticket's hold was not sent: `take_postponed`
        gives it again."""
        if tid not in self._postponed:
            self._postponed.append(tid)

    def take_postponed(self):
        """[(tid, reason, file name)] for each postponed notice whose hold
        still stands and is still due, oldest first."""
        out = []
        try:
            pending, self._postponed = self._postponed, []
            for tid in pending:
                held = self._holds.get(tid)
                if held is not None and self._notice_due(tid, held['reason']):
                    out.append((tid, held['reason'], held['file']))
        except Exception:  # noqa: BLE001
            pass
        return out

    def state_file_refused(self):
        """The reason code when the state file could not be read at start
        ('' when it was read or is absent)."""
        return self._state_refused

    def take_cleared(self):
        """Tickets whose hold ended since the last call."""
        cleared, self._cleared = self._cleared, []
        return [tid for tid in dict.fromkeys(cleared)
                if tid not in self._holds]
