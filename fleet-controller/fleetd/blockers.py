"""Whether a queued ticket still waits for another ticket (control-enforcement,
design 3.5, slice E2b). Managed deployments only, and only for an entry that
says `wait_for_blockers: true`: one click of a person on an initiative then
covers all of its tickets, and each starts when the ones before it are done.

Whether a blocker is done is fleetd's own record of it when there is one
(`facts.Recorder.done_of`), never a file its worker can write. A blocker
that ran under another ledger, or outside fleetd, is asked about with the
rule of the dispatch script (`gate_hold.read_merge_state`), at most once in
`ASK_SECS`.

`blocked_by` itself is in the manifest, so a worker can take an edge away:
its ticket then starts early and still passes every other rule.

Not thread-safe: the supervisor asks under its lock, in the queue pass. So a
pass spends at most `PASS_SECS` here; the tickets after that are shown as
`NOT_LOOKED_AT` and wait for the next pass.
"""

import re
import time

ASK_SECS = 60
PASS_SECS = 10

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
#: The words of `ticket_pipeline_merge_state` for a ticket that is not done.
_WORDS = {'cancelled': CANCELLED, 'not-complete': NOT_DONE,
          'open': NOT_MERGED, 'closed': 'PR_CLOSED',
          'merged-other-base': 'PR_OTHER_BASE'}

_TID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')


class Blockers:
    def __init__(self, manifest, merge_state, now=time.monotonic):
        """`manifest(tid)`: a dict or None. `merge_state(tid)`: the word and
        whether it counts as done."""
        self._manifest = manifest
        self._merge_state = merge_state
        self._now = now
        self._asked = {}   # blocker -> (when, code or '')
        self._until = 0.0

    def begin_pass(self):
        now = self._now()
        self._until = now + PASS_SECS
        self._asked = {tid: row for tid, row in self._asked.items()
                       if now - row[0] < ASK_SECS}

    def open_of(self, tid, recorder, observations):
        """[(blocker, code)] of what `tid` still waits for; [] when it may
        start. The blocker is '' when the ticket's own list is at fault.
        `observations()`: the rows of the merge poll's control file."""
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
            code = self._open(blocker, recorder, observations)
            if code:
                found.append((blocker, code))
        return found

    def _open(self, blocker, recorder, observations):
        """Why `blocker` is not done, or ''."""
        done = recorder.done_of(blocker, observations())
        if done == 'no-record':
            return self._once(blocker, self._by_script)
        if self._once(blocker, self._cancelled):
            return CANCELLED
        if done == 'done':
            return ''
        return NOT_MERGED if recorder.run_done(blocker) else NOT_DONE

    def _once(self, blocker, ask):
        """`ask(blocker)`, or its answer of the last `ASK_SECS`."""
        key = (blocker, ask.__name__)
        if key not in self._asked:
            self._asked[key] = (self._now(), ask(blocker))
        return self._asked[key][1]

    def _by_script(self, blocker):
        word, done = self._merge_state(blocker)
        return '' if done else _WORDS.get(word, NOT_KNOWN)

    def _cancelled(self, blocker):
        stage = (self._manifest(blocker) or {}).get('stage')
        return CANCELLED if stage == 'Canceled' else ''
