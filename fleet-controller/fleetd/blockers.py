"""Whether a queued ticket still waits for another ticket (control-enforcement,
design 3.5, slice E2b; every deployment since dispatch-faults-everywhere B1).
Only for an entry that says `wait_for_blockers: true`: one dispatch of an
initiative then covers all of its tickets, and each starts when the ones
before it are done.

Managed, whether a blocker is done is fleetd's own record of it when there
is one (`facts.Recorder.done_of`), never a file its worker can write. A
blocker that ran under another ledger, or outside fleetd, is asked about
with the rule of the dispatch script (`gate_hold.read_merge_state`), at most
once in `ASK_SECS`. Not managed there is no ledger: the supervisor passes
`NO_LEDGER`, so every blocker is asked about with that script rule, the one
`fleet_dispatch_initiative` uses. That rule reads the blocker's log, which a
worker can write; it is no weaker than the dispatch script's own check.

`blocked_by` itself is in the manifest, so a worker can take an edge away:
its ticket then starts early and still passes every other rule.

Some codes never end without a person (`PERSON_TEXT`): the supervisor sends
one notice per ticket and code.

Not thread-safe: the supervisor asks under its lock, in the queue pass. So a
pass spends at most `PASS_SECS` here (`UNMANAGED_PASS_SECS` not managed, the
constructor's `pass_secs`); the tickets after that are shown as
`NOT_LOOKED_AT` and wait for the next pass. The lock is held for that time,
so while waiting entries exist `GET /health` and the API can wait up to
`pass_secs` once a cycle; with no waiting entry nothing is asked.
"""

import os
import re
import time

ASK_SECS = 60
PASS_SECS = 10
#: Not managed: the pass holds the supervisor's lock for less.
UNMANAGED_PASS_SECS = 5
#: Less time than this is too little for the script: the next pass asks.
CALL_SECS = 3

#: The one `code` of a ticket with no readable list of blockers.
UNREADABLE = 'BLOCKERS_UNREADABLE'
NOT_LOOKED_AT = 'NOT_LOOKED_AT'
#: A cancelled ticket is never done. The way on is a person's: start the
#: waiting ticket itself, cancel it, or plan again.
CANCELLED = 'CANCELLED'
NOT_DONE = 'NOT_DONE'
#: Its run is over; fleetd has not seen the merge.
NOT_MERGED = 'NOT_MERGED'
NOT_KNOWN = 'NOT_KNOWN'
PR_CLOSED = 'PR_CLOSED'
PR_OTHER_BASE = 'PR_OTHER_BASE'
#: Not a ticket but the epic is in the way: it is stopped.
EPIC_STOPPED = 'EPIC_STOPPED'
#: The tickets wait for each other, or one for itself.
CIRCLE = 'WAIT_CIRCLE'
#: Not managed: a ticket that has waited longer than `long_wait_secs()`.
LONG_WAIT = 'LONG_WAIT'
#: The words of `ticket_pipeline_merge_state` for a ticket that is not done.
_WORDS = {'cancelled': CANCELLED, 'not-complete': NOT_DONE,
          'open': NOT_MERGED, 'closed': PR_CLOSED,
          'merged-other-base': PR_OTHER_BASE}

_ANYWAY = ('start {tid} itself without waiting '
           '(`bash fleet-controller/bin/fleet-start.sh {tid}`)')
#: The waits that end only when a person does something, and what.
PERSON_TEXT = {
    CANCELLED: 'it waits for {names}, which is cancelled and so never done. '
               'Cancel {tid} too, or ' + _ANYWAY,
    PR_CLOSED: 'it waits for {names}, whose pull request was closed and not '
               'merged. Start {names} again, or ' + _ANYWAY,
    PR_OTHER_BASE: 'it waits for {names}, whose pull request was merged into '
                   'another branch than planned. Bring the change to the '
                   'right branch and ' + _ANYWAY,
    UNREADABLE: 'the list of tickets it waits for (`blocked_by` in its '
                'manifest) cannot be read. Put the manifest right, or '
                + _ANYWAY,
    EPIC_STOPPED: 'its epic {names} is stopped. It starts when the stop is '
                  'lifted',
    CIRCLE: 'the list of tickets to wait for goes in a circle ({names}), so '
            'none of them can start. Start one of them itself without '
            'waiting, or put `blocked_by` in the manifests right',
}


def person_notices(tid, found):
    """[(code, text)] of what in `found` ([(blocker, code)]) needs a
    person."""
    out = []
    for code, text in PERSON_TEXT.items():
        names = [blocker for blocker, why in found if why == code]
        if names:
            out.append((code, f':warning: {tid} waits: ' + text.format(
                tid=tid, names=', '.join(names[:5])) + f'. Code: {code}.'))
    return out


def circles(blocked):
    """`blocked` (tid -> [(blocker, code)]) with `CIRCLE` for a `NOT_DONE`
    that can never end, and what a person is told: tid -> [(code, text)],
    once per circle, with its first ticket."""
    def reach(tid):
        seen, todo = set(), [tid]
        while todo:
            for blocker, code in blocked.get(todo.pop(), ()):
                if code == NOT_DONE and blocker not in seen:
                    seen.add(blocker)
                    todo.append(blocker)
        return seen

    reached = {tid: reach(tid) for tid in blocked}
    shown, notices = {}, {}
    for tid, found in blocked.items():
        ring = sorted(other for other in reached[tid]
                      if tid in reached.get(other, ()))
        shown[tid] = [(blocker, CIRCLE if code == NOT_DONE and blocker in ring
                       else code) for blocker, code in found]
        notices[tid] = person_notices(tid, [
            row for row in shown[tid] if row[1] != CIRCLE])
        if ring and tid == ring[0]:
            notices[tid] += person_notices(tid, [(t, CIRCLE) for t in ring])
    return shown, notices


def long_wait_secs(environ=None):
    """24 times `FLEET_ABANDON_WARN_HOURS` (default 1), in seconds: a wait
    longer than this is told to a person once."""
    raw = (os.environ if environ is None else environ).get(
        'FLEET_ABANDON_WARN_HOURS', '')
    hours = int(raw) if raw.isdigit() and int(raw) > 0 else 1
    return 24 * hours * 3600


def long_wait_notice(tid, found, hours):
    """The one notice of a ticket that has waited `hours` hours for
    `found` ([(blocker, code)])."""
    names = ', '.join(list(dict.fromkeys(b for b, _code in found if b))[:5])
    return (f':warning: {tid} has waited more than {hours} hours for '
            f'{names or "the tickets in its list"}. If it should not wait, '
            + _ANYWAY.format(tid=tid) + f', or cancel it. Code: {LONG_WAIT}.')


class _NoLedger:
    """The recorder of a deployment that is not managed: it has no record of
    any ticket, so each blocker goes to the script rule."""

    @staticmethod
    def done_of(_tid, _observations):
        return 'no-record'

    @staticmethod
    def run_done(_tid):
        return False


NO_LEDGER = _NoLedger()

_TID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')


class Blockers:
    def __init__(self, manifest, merge_state, now=time.monotonic,
                 pass_secs=PASS_SECS):
        """`manifest(tid)`: a dict or None. `merge_state(tid, timeout)`:
        the word and whether it counts as done. `pass_secs`: the most one
        pass spends here."""
        self._manifest = manifest
        self._merge_state = merge_state
        self._now = now
        self._pass_secs = pass_secs
        self._asked = {}   # blocker -> (when, code or '')
        self._until = 0.0

    def begin_pass(self):
        now = self._now()
        self._until = now + self._pass_secs
        self._asked = {tid: row for tid, row in self._asked.items()
                       if now - row[0] < ASK_SECS}

    def open_of(self, tid, recorder, observations, waiting=()):
        """[(blocker, code)] of what `tid` still waits for; [] when it may
        start. The blocker is '' when the ticket's own list is at fault.
        `observations()`: the rows of the merge poll's control file.
        `waiting`: the tickets fleetd itself knows have not started."""
        if self._now() >= self._until:
            return [('', NOT_LOOKED_AT)]
        manifest = self._manifest(tid)
        listed = (manifest.get('blocked_by', [])
                  if isinstance(manifest, dict) else None)
        if listed is None and isinstance(manifest, dict):
            listed = []  # `null`, as the dispatch script reads it
        if (not isinstance(listed, list)
                or not all(isinstance(b, str) and _TID.match(b)
                           for b in listed)):
            return [('', UNREADABLE)]
        found = []
        for blocker in dict.fromkeys(listed):
            if self._now() >= self._until:
                return found or [(blocker, NOT_LOOKED_AT)]
            code = self._open(blocker, recorder, observations, waiting)
            if code:
                found.append((blocker, code))
        return found

    def _open(self, blocker, recorder, observations, waiting):
        """Why `blocker` is not done, or ''."""
        done = recorder.done_of(blocker, observations())
        if done == 'no-record' and blocker not in waiting:
            if self._until - self._now() < CALL_SECS and (
                    blocker, '_by_script') not in self._asked:
                return NOT_LOOKED_AT
            return self._once(blocker, self._by_script)
        cancelled = self.cancelled(blocker)
        if cancelled:
            return CANCELLED
        if cancelled is None:
            return NOT_LOOKED_AT
        if done == 'done':
            return ''
        if done == 'closed':
            return PR_CLOSED
        return NOT_MERGED if recorder.run_done(blocker) else NOT_DONE

    def cancelled(self, tid, fresh=False):
        """Whether the ticket's manifest says so, asked once a minute or,
        `fresh`, now. None: the pass has no time left to ask."""
        if fresh:
            self._asked.pop((tid, '_cancelled'), None)
        if (self._now() >= self._until
                and (tid, '_cancelled') not in self._asked):
            return None
        return bool(self._once(tid, self._cancelled))

    def _once(self, blocker, ask):
        """`ask(blocker)`, or its answer of the last `ASK_SECS`."""
        key = (blocker, ask.__name__)
        if key not in self._asked:
            self._asked[key] = (self._now(), ask(blocker))
        return self._asked[key][1]

    def _by_script(self, blocker):
        word, done = self._merge_state(blocker,
                                       max(1, self._until - self._now()))
        return '' if done else _WORDS.get(word, NOT_KNOWN)

    def _cancelled(self, blocker):
        stage = (self._manifest(blocker) or {}).get('stage')
        return CANCELLED if stage == 'Canceled' else ''
