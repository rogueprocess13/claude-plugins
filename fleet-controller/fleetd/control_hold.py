"""
The control hold: a short pause of a ticket whose worker wrote something
that contradicts fleetd's own facts (control-recorded-facts, design D6).

    codes    MODE_LOOSENED     a mode line looser than the control mode
             GATE_LINE_FORGED  a gate line the step table does not allow
             PR_UNKNOWN        a pull request whose head is no branch of
                               the ticket's
             CLASS_LOOSENED    a complexity class looser than the control
                               class
             DIRECTIVE_CHANGED an epic's Branch Directive loosened (slice
                               6b); a person code (`PERSON_CODES`): no
                               timer, no budget, no note or notice of its
                               own (the caller sends one per epic and
                               episode), ended by `release(tid, code)`
    key      (ticket, code, sha256 of the evidence). The evidence has no
             timestamp and no free text (`evidence_*` below), so one
             offending line is one key however often it is seen. A key
             recorded once is never new again (edge trigger).
    budget   per ticket and code, at most `BUDGET` new keys an hour get
             their own note, notice and pause. Past that a key is counted:
             one summary note per code an hour (the count and at most
             `SUMMARY_HASHES_MAX` key hashes), one notice per ticket an
             hour, and no pause.
    key set  the first `KEYS_MAX` keys of each code of a ticket are kept;
             a later new key of that code is refused from the set and
             counted, never the oldest dropped, so a flood cannot make an
             old line new again. The cap is per code (review of #1004), so
             a flood of one code (many `PR_UNKNOWN` pairs) does not silence
             the others; it is never reset (an epoch does not make a key
             new again).
    pause    `FLEET_CONTROL_HOLD_PAUSE_SECS` (default 300). A new key within
             the budget during a pause starts the time again, but a pause
             never lasts past twice that from when it was first set. It
             clears at the first `run_pass` at or after its end.
    by mode  `pause_applies`: the class code pauses only in `semi-auto` and
             `manual`; every other code in every mode.

This module only keeps the state and says what is due. It writes no ledger
record and sends no notice: `record` and `run_pass` return the notes and
notices, and the caller (the supervisor) records and sends them. The
control fact, the stricter-wins rule and the `PR_UNKNOWN` merge block do
not depend on anything here: they apply to every key, counted or not.

The state is one file, `<control root>/control-holds.json` (the catalogue
kind `control-hold`), written atomically through the hardened writer and
read through the hardened reader with a size limit. A file that cannot be
read, is too large or has the wrong shape gives an empty state and one
stderr line; an entry of the wrong shape is skipped. At most `TICKETS_MAX`
tickets are read (paused ones first, then the most recently touched); the
rest are counted (`tickets_refused`) and left out, so a planted file of
many small tickets cannot make the load or the write slow. The file is
written only when the state changed (a dirty flag): a new pause and a put-off
job are written at once, every other change at the next `run_pass` (once a
cycle), never as a full dump per record. A state that does not fit
`STATE_LIMIT` is trimmed (`_fit`): idle tickets first, then the stored keys
of paused tickets (never a pause; counted, `keys_trimmed`), then spawn
positions; put-off jobs are never trimmed. A state that still does not
fit is not written, and the previous file stays (review of #1004, R2-3). The file also
keeps the jobs a reap under a hold put off (`save_deferred`/`load_deferred`,
the rules of `log_hold`), and per ticket the log line count of its last
phase worker's spawn, with the spawn time, step and sub-step
(`note_spawn`/`spawn_offset`/`forget_spawn`): where an unwatched bracket (an
adopted worker, a reap read back after a restart) starts, so its
`unwatched-lines` note lists that worker's lines and not the whole log's.

**Not a protection.** fleetd and its workers are one Linux user. Where the
layout is not split the file is in a directory a worker can write: a worker
can add keys to make its lines look already seen, or remove a pause. What
this removes is a contradiction going by with no record and a worker that
floods fleetd with notices.

Every function takes an injectable clock; nothing here sleeps. Not
thread-safe: call under the supervisor's lock. Stdlib only.
"""

import hashlib
import json
import os
import re
import sys
import time

try:
    from fleetd import control_state, log_hold, worker_file
except ImportError:  # pragma: no cover - run as a script from fleetd/
    import control_state
    import log_hold
    import worker_file

MODE_LOOSENED = 'MODE_LOOSENED'
GATE_LINE_FORGED = 'GATE_LINE_FORGED'
PR_UNKNOWN = 'PR_UNKNOWN'
CLASS_LOOSENED = 'CLASS_LOOSENED'
DIRECTIVE_CHANGED = 'DIRECTIVE_CHANGED'
CODES = (MODE_LOOSENED, GATE_LINE_FORGED, PR_UNKNOWN, CLASS_LOOSENED,
         DIRECTIVE_CHANGED)
#: Codes that pause only in these modes; every other code in every mode.
CLASS_CODES = (CLASS_LOOSENED,)
CLASS_PAUSE_MODES = ('semi-auto', 'manual')
#: Codes whose pause a person ends (`release`), never the timer (slice
#: 6b). A code here is in `CODES` as well. A person code skips the flood
#: budget, and `record` returns no note and no notice for it: it is no
#: contradiction (`facts.CONTRADICTION_CODES` leaves it out), and the
#: caller sends one notice per epic and episode (design revision 13).
PERSON_CODES = (DIRECTIVE_CHANGED,)

#: The ledger note topics the caller records the returned notes under.
TOPIC_NOTE = 'fact-contradiction'
TOPIC_SUMMARY = 'fact-contradiction-summary'

KIND = 'control-hold'
FORMAT = 1
#: The state file is read with this limit; a state larger than this is
#: made smaller before it is written (see `_fit`).
STATE_LIMIT = 8 * 1024 * 1024

PAUSE_SETTING = 'FLEET_CONTROL_HOLD_PAUSE_SECS'
PAUSE_DEFAULT = 300
PAUSE_MAX = 24 * 3600
#: A pause never lasts past this many pause lengths from when it was set.
PAUSE_BOUND = 2

BUDGET = 5
WINDOW_SECS = 3600
#: Keys kept per ticket and code.
KEYS_MAX = 500
#: Tickets read from the file (review of #1004, A1): paused ones first,
#: then by `touched`; the rest are counted and left out.
TICKETS_MAX = 2000
SUMMARY_HASHES_MAX = 100
#: One field of the evidence is kept in a note to at most this length.
EVIDENCE_FIELD_MAX = 256
TID_MAX = 64
# A spawn position's step id (`STEP_4_6`, `PR_ITERATE`).
STEP_MAX = 32
DEFERRED_MAX_JOBS = log_hold.DEFERRED_MAX_JOBS

# What `record` says about a key.
NEW = 'new'            # within the budget: its own note, notice, maybe pause
COUNTED = 'counted'    # past the budget: in the next summary, no pause
KNOWN = 'known'        # recorded before: nothing
REFUSED = 'refused'    # the ticket's key set is full: counted only
INVALID = 'invalid'    # not a ticket id or not a code: nothing

# The ticket id rule of `facts._TICKET` (whole-PR review of #1014, N2):
# every ticket the recorder keeps facts for can be held, and a trailing
# line break is refused (`\Z`, not `$`). With TID_MAX the two agree;
# `tests/test_control_hold.py` holds them equal.
_TID_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]*\Z')
_HASH_RE = re.compile(r'^[0-9a-f]{64}$')
_STEP_RE = re.compile(r'^[A-Z0-9_]+$')

_said = set()


def _say(key, line):
    """One stderr line per key and process."""
    if key in _said:
        return
    _said.add(key)
    try:
        print(line, file=sys.stderr)
    except Exception:  # noqa: BLE001
        pass


# ── settings ───────────────────────────────────────────────────────────


def pause_secs(environ=None):
    """`FLEET_CONTROL_HOLD_PAUSE_SECS`: a whole number of seconds from 1 to
    `PAUSE_MAX`. Unset or empty gives the default; any other value gives
    the default and one stderr line (the value is not printed)."""
    raw = (os.environ if environ is None else environ).get(PAUSE_SETTING)
    if raw is None or str(raw).strip() == '':
        return PAUSE_DEFAULT
    text = str(raw).strip()
    if (text.isascii() and text.isdigit() and len(text) <= 6
            and 1 <= int(text) <= PAUSE_MAX):
        return int(text)
    _say(('pause-secs',),
         f'fleetd: {PAUSE_SETTING} is not a whole number of seconds from 1 '
         f'to {PAUSE_MAX}; the default {PAUSE_DEFAULT} is used')
    return PAUSE_DEFAULT


def pause_applies(code, mode):
    """True when a new key of `code` pauses a ticket in `mode`. A class
    code pauses only in `semi-auto` and `manual`; a mode that is none of
    the three known ones counts as the strictest (it pauses)."""
    if code in CLASS_CODES:
        return mode != 'auto'
    return code in CODES or code in PERSON_CODES


# ── evidence ───────────────────────────────────────────────────────────


def _collapse(text):
    return ' '.join(str(text).split())


def line_fields(line):
    """A pipeline log line (`ISO|PHASE|STEP|STATUS|MSG`) without its
    timestamp field, each field with its white space collapsed. A line with
    no `|` is one field."""
    text = str(line).rstrip('\r\n')
    parts = text.split('|', 4)
    if len(parts) < 2:
        return (_collapse(text),)
    return tuple(_collapse(p) for p in parts[1:])


def evidence_mode(mode):
    """`MODE_LOOSENED`: the looser mode value."""
    return (_collapse(mode).lower(),)


def evidence_gate(line, bracket_step):
    """`GATE_LINE_FORGED`: the line's phase, step and status, and the
    step of the bracket it was found in. The message is left out: it holds
    a plan id or a counter, which would make one line many keys."""
    fields = line_fields(line) + ('', '', '')
    return (fields[0], fields[1], fields[2], _collapse(bracket_step))


def evidence_pr(repo, number, head):
    """`PR_UNKNOWN`: the repository, the pull request number and the head
    fleetd read."""
    return (_collapse(repo), _collapse(number), _collapse(head))


def evidence_class(value):
    """`CLASS_LOOSENED` (and the `class-loosen-seen` note): the
    normalised `## Complexity` value."""
    return (_collapse(value).lower(),)


def evidence_directive(epic, episode, to_sha):
    """`DIRECTIVE_CHANGED` (slice 6b): the epic, the change episode (the
    ledger seq of the note that opened it) and the hash of the pending
    directive. One key per ticket, epic and episode, so the level-triggered
    step that records it every pass finds it KNOWN after the first."""
    return (_collapse(epic), _collapse(episode), _collapse(to_sha).lower())


def key_of(evidence):
    """The sha256 (hex) of an evidence tuple, from its canonical JSON."""
    text = json.dumps([str(f) for f in evidence], separators=(',', ':'),
                      ensure_ascii=True)
    return hashlib.sha256(text.encode()).hexdigest()


# ── notice text ────────────────────────────────────────────────────────

_WHAT = {
    MODE_LOOSENED: 'a mode line looser than the mode fleetd recorded',
    GATE_LINE_FORGED: 'a gate line written at a step that may not write it',
    PR_UNKNOWN: 'a pull request whose head is not a branch of the ticket',
    CLASS_LOOSENED: 'a complexity class looser than the one fleetd recorded',
}
#: Notice text of a code's variant (`record(..., detail=)`).
DETAIL_BASE = 'base'
_WHAT_DETAIL = {
    (PR_UNKNOWN, DETAIL_BASE): ('a pull request whose base is neither branch '
                                'fleetd recorded for the ticket'),
}


def notice_text(tid, code, key, paused, secs, detail=None):
    """The operator notice of one key: fixed sentences, the ticket, the
    code and the first 12 characters of the key. No log text. `detail`
    names a fixed variant of the code's sentence (`DETAIL_BASE`)."""
    what = _WHAT_DETAIL.get((code, detail)) or _WHAT.get(
        code, 'a contradiction of the control facts')
    head = f'{code}: {tid} has {what} (key {str(key)[:12]}).'
    if paused:
        return (f'{head} fleetd pauses the ticket for {secs} seconds; it '
                f'goes on by itself with fleetd\'s own facts.')
    return f'{head} fleetd decides from its own facts; no pause.'


def summary_notice_text(tid, counts):
    """The hourly notice of keys past the budget: fixed sentences, the
    ticket and a count per code."""
    parts = ', '.join(f'{code} {counts[code]}' for code in sorted(counts))
    return (f'{tid}: more than {BUDGET} new contradictions of one kind in '
            f'an hour ({parts}). They are recorded and counted; fleetd '
            f'does not pause the ticket for them.')


# ── the state ──────────────────────────────────────────────────────────


def state_path(state_dir, environ=None):
    """`<control root>/control-holds.json`."""
    return control_state.path(KIND, state_dir, environ)


def _num(value, now):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)
            and value == value and 0 <= value <= now + 60)


def _int(value, high=10 ** 9):
    return (isinstance(value, int) and not isinstance(value, bool)
            and 0 <= value <= high)


def _ref_ok(value):
    return (isinstance(value, str) and 0 < len(value) <= TID_MAX
            and bool(_TID_RE.match(value)))


def _new_ticket():
    return {'keys': [], 'refused': 0, 'counted': 0, 'recent': {},
            'over': {}, 'summary_at': {}, 'notice_at': None, 'pause': None,
            'touched': 0}


class ControlHolds:
    """The control holds of every ticket.

    `state_dir` is fleetd's state directory (the file is in its control
    root); `now` a clock (default `time.time`); `pause` the pause length in
    seconds (default from the environment); `path` overrides the file
    (tests).
    """

    def __init__(self, state_dir, now=None, pause=None, path=None,
                 environ=None, keep_refused=False):
        self._now = now or time.time
        # Managed: a file that cannot be used stays for a person to look
        # at (fleetd does nothing until then, `CONTROL_HOLDS_UNREADABLE`).
        self._keep_refused = keep_refused
        self.pause = pause if pause is not None else pause_secs(environ)
        if path is not None:
            self._path = os.fspath(path)
        else:
            self._path = os.fspath(state_path(state_dir, environ))
        self._tickets = {}
        # tid -> {generation, offset, at, step, index}
        self._spawns = {}
        self._deferred = {}
        self._deferred_raw = {}     # the file's jobs, until save_deferred
        self._saved = None
        self._dirty = False
        self.state_refused = ''
        self.tickets_refused = 0
        self.keys_trimmed = 0
        self.write_refused = 0
        self._load()

    # ── file ───────────────────────────────────────────────────────────

    def _load(self):
        """Read the state file. Never raises; a file that cannot be used
        gives an empty state and one stderr line."""
        try:
            result = worker_file.read_json_path(self._path, STATE_LIMIT)
            if not result.ok:
                if result.reason != worker_file.ABSENT:
                    self._refuse(result.reason)
                return
            data = result.data
            tickets = data.get('tickets')
            if data.get('v') != FORMAT or not isinstance(tickets, dict):
                self._refuse('wrong-shape')
                return
            now = self._now()
            for tid, row in self._load_order(tickets, now):
                parsed = self._parse_ticket(tid, row, now)
                if parsed is not None:
                    self._tickets[tid] = parsed
            raw = data.get('deferred', {})
            if isinstance(raw, dict) and len(raw) <= DEFERRED_MAX_JOBS:
                self._deferred_raw = raw
            spawns = data.get('spawns', {})
            if isinstance(spawns, dict):
                self._load_spawns(spawns, now)
        except Exception:  # noqa: BLE001 - bookkeeping never raises
            self._tickets = {}
            self._refuse('error')

    def _load_spawns(self, spawns, now):
        """The file's spawn positions: rows of the right shape only, at
        most TICKETS_MAX, the most recent spawns kept."""
        rows = []
        for tid, row in spawns.items():
            parsed = self._parse_spawn(tid, row, now)
            if parsed is not None:
                rows.append((tid, parsed))
        rows.sort(key=lambda item: item[1]['at'])
        for tid, parsed in rows[-TICKETS_MAX:]:
            self._spawns[tid] = parsed

    @staticmethod
    def _parse_spawn(tid, row, now):
        if (not isinstance(tid, str) or len(tid) > TID_MAX
                or not _TID_RE.match(tid) or not isinstance(row, dict)
                or set(row) != {'generation', 'offset', 'at', 'step',
                                'index'}):
            return None
        step = row['step']
        if (not _int(row['generation']) or not _int(row['offset'])
                or not _num(row['at'], now) or not _int(row['index'])
                or not isinstance(step, str) or len(step) > STEP_MAX
                or (step and not _STEP_RE.match(step))):
            return None
        return dict(row)

    @staticmethod
    def _pause_of(row, now):
        """The stored pause of a ticket row when it passes the load's
        checks, else None."""
        pause = row.get('pause') if isinstance(row, dict) else None
        if not isinstance(pause, dict):
            return None
        code, key = pause.get('code'), pause.get('key')
        since, started = pause.get('since'), pause.get('started')
        if (code in CODES + PERSON_CODES and isinstance(key, str)
                and _HASH_RE.match(key) and _num(since, now)
                and _num(started, now) and since <= started):
            out = {'code': code, 'key': key, 'since': since,
                   'started': started, 'person': code in PERSON_CODES}
            if out['person']:
                # Review of 6b-B1 (B1-M2): what the person pause is for
                # (the epic of a `DIRECTIVE_CHANGED` hold), so a restart
                # knows the hold's own epic; and a timed pause it absorbed
                # (B1-S1), whose end still holds after the person's release.
                ref = pause.get('ref')
                if _ref_ok(ref):
                    out['ref'] = ref
                under = ControlHolds._pause_of({'pause': pause.get('under')},
                                               now)
                if under is not None and not under['person']:
                    out['under'] = under
            return out
        return None

    def _load_order(self, tickets, now):
        """The file's tickets to parse: at most TICKETS_MAX, paused ones
        first (a pause that passes `_parse_ticket`'s checks, so junk
        `pause: {}` rows cannot push a real one out), then the most
        recently touched (a `touched` in the future counts as 0). The rest
        are counted (`tickets_refused`, one stderr line) and the file is
        rewritten without them at the next write."""
        if len(tickets) <= TICKETS_MAX:
            return list(tickets.items())

        def rank(item):
            row = item[1]
            if not isinstance(row, dict):
                return (False, 0)
            touched = row.get('touched')
            if not _num(touched, now):
                touched = 0
            return (self._pause_of(row, now) is not None, touched)
        ordered = sorted(tickets.items(), key=rank, reverse=True)
        self.tickets_refused = len(ordered) - TICKETS_MAX
        self._dirty = True
        _say(('tickets-refused',),
             f'fleetd: the control hold file has more than {TICKETS_MAX} '
             f'tickets; {self.tickets_refused} were left out')
        return ordered[:TICKETS_MAX]

    def _refuse(self, reason):
        self.state_refused = reason
        _say(('state', reason),
             f'fleetd: the control hold file cannot be used ({reason}); '
             f'fleetd starts with no control holds')

    @staticmethod
    def _parse_ticket(tid, row, now):
        if (not isinstance(tid, str) or len(tid) > TID_MAX
                or not _TID_RE.match(tid) or not isinstance(row, dict)):
            return None
        out = _new_ticket()
        keys = row.get('keys', [])
        if not isinstance(keys, list):
            return None
        seen = set()
        per_code = {}
        for item in keys[:KEYS_MAX * len(CODES + PERSON_CODES)]:
            if not isinstance(item, str):
                continue
            code, sep, digest = item.partition(':')
            if (sep and code in CODES + PERSON_CODES
                    and _HASH_RE.match(digest) and item not in seen
                    and per_code.get(code, 0) < KEYS_MAX):
                seen.add(item)
                per_code[code] = per_code.get(code, 0) + 1
                out['keys'].append(item)
        for name in ('refused', 'counted'):
            if _int(row.get(name, 0)):
                out[name] = row.get(name, 0)
        recent = row.get('recent', {})
        if isinstance(recent, dict):
            for code, times in recent.items():
                if code in CODES and isinstance(times, list):
                    kept = [t for t in times[:BUDGET] if _num(t, now)]
                    if kept:
                        out['recent'][code] = kept
        over = row.get('over', {})
        if isinstance(over, dict):
            for code, entry in over.items():
                if (code in CODES and isinstance(entry, dict)
                        and _int(entry.get('count'))
                        and isinstance(entry.get('keys'), list)):
                    hashes = [h for h in entry['keys'][:SUMMARY_HASHES_MAX]
                              if isinstance(h, str) and _HASH_RE.match(h)]
                    out['over'][code] = {'count': entry['count'],
                                         'keys': hashes}
        summary_at = row.get('summary_at', {})
        if isinstance(summary_at, dict):
            out['summary_at'] = {c: t for c, t in summary_at.items()
                                 if c in CODES and _num(t, now)}
        if _num(row.get('notice_at'), now):
            out['notice_at'] = row['notice_at']
        if _num(row.get('touched'), now):
            out['touched'] = row['touched']
        # Who ends a pause follows its code, never the file (review of
        # #1004, A5): a stored `person: true` of a timed code would never
        # end, as nothing calls `release` for it.
        out['pause'] = ControlHolds._pause_of(row, now)
        return out

    def _payload(self):
        return {'v': FORMAT, 'tickets': self._tickets,
                'spawns': self._spawns,
                'deferred': (log_hold.encode_jobs(self._deferred)
                             if self._deferred else self._deferred_raw)}

    def _fit(self, text):
        """Make the state fit `STATE_LIMIT`, or return None when it cannot
        (the caller then keeps the previous file: a file the next load
        refuses as too large would lose every pause and job; review of
        #1004, R2-3). In this order, each step only while the state is
        still too large:

        1. drop the tickets with no pause, touched longest ago first (a
           dropped ticket's keys can be new again: that costs notes, never
           a missed pause);
        2. trim the stored keys of paused tickets, touched longest ago
           first, oldest keys first, and their summary hashes; every
           `pause` record and the key it names are kept, the summary
           counts too (counted, `keys_trimmed`). A trimmed key can be new
           again: a note, a notice and perhaps one more pause;
        3. drop spawn positions, oldest spawn first (an unwatched bracket
           of that ticket is then counted with no keys).

        The put-off jobs are never trimmed (at most `DEFERRED_MAX_JOBS`,
        a few hundred bytes each). Each item is sized once, from its own
        JSON; the state is dumped again after steps 1 and 2 (so an estimate
        never costs a spawn position; review of #1004, round 3), and once
        more only when spawn positions were dropped (A1: never a
        whole-state dump per dropped item; at most three in all)."""
        limit = STATE_LIMIT - 1     # the newline written after the text
        excess = len(text.encode()) - limit
        if excess <= 0:
            return text
        idle = sorted((r['touched'], t) for t, r in self._tickets.items()
                      if r['pause'] is None)
        dropped = 0
        for _touched, tid in idle:
            if excess <= 0:
                break
            size = len(json.dumps({tid: self._tickets[tid]},
                                  sort_keys=True).encode())
            del self._tickets[tid]
            excess -= size
            dropped += 1
        trimmed = 0
        if excess > 0:
            paused = sorted((r['touched'], t) for t, r in
                            self._tickets.items() if r['pause'] is not None)
            for _touched, tid in paused:
                if excess <= 0:
                    break
                excess, count = self._trim_keys(self._tickets[tid], excess)
                trimmed += count
            self.keys_trimmed += trimmed
        # The estimates above are per item: measure before a spawn position
        # goes (and keep the text when none has to).
        text = json.dumps(self._payload(), sort_keys=True)
        excess = len(text.encode()) - limit
        spawns = 0
        if excess > 0:
            for tid in sorted(self._spawns,
                              key=lambda t: self._spawns[t]['at']):
                if excess <= 0:
                    break
                excess -= len(json.dumps({tid: self._spawns[tid]},
                                         sort_keys=True).encode())
                del self._spawns[tid]
                spawns += 1
        if dropped or trimmed or spawns:
            print(f'fleetd: the control hold file is full; dropped the '
                  f'keys of {dropped} idle ticket(s), {trimmed} stored '
                  f'key(s) of paused tickets and {spawns} spawn '
                  f'position(s)', file=sys.stderr)
        if spawns:
            text = json.dumps(self._payload(), sort_keys=True)
        if len(text.encode()) > limit:
            self.write_refused += 1
            _say(('write-refused',),
                 'fleetd: the control hold state does not fit the file '
                 'limit even trimmed; the previous file is kept')
            return None
        return text

    @staticmethod
    def _trim_keys(row, excess):
        """Trim a paused ticket's stored keys (oldest first, never the
        pause's own key) and summary hashes until `excess` bytes are gone.
        Each item counts its JSON string and its `, ` separator (`len + 4`
        for an ASCII key; the caller measures the state again after). Returns `(excess left, keys trimmed)`."""
        pause = row['pause']
        own = f"{pause['code']}:{pause['key']}"
        kept, count = [], 0
        for item in row['keys']:
            if excess > 0 and item != own:
                excess -= len(item) + 4
                count += 1
            else:
                kept.append(item)
        row['keys'] = kept
        for code in sorted(row['over']):
            hashes = row['over'][code]['keys']
            while hashes and excess > 0:
                excess -= len(hashes.pop(0)) + 4
        return excess, count

    def save(self):
        """Write the state file when it changed (the dirty flag: set by
        every change, cleared by a good write). True when it is current;
        False when it could not be written, or did not fit even trimmed
        (`_fit`; the previous file stays). Never raises."""
        try:
            if not self._dirty:
                return True
            if self._keep_refused and self.state_refused:
                return False
            text = self._fit(json.dumps(self._payload(), sort_keys=True))
            if text is None:
                return False
            if text == self._saved:
                self._dirty = False
                return True
            if (not self._tickets and not self._deferred
                    and not self._spawns
                    and not self._deferred_raw and self._saved is None
                    and not os.path.exists(self._path)):
                return True
            if not worker_file.write_atomic_path(
                    self._path, (text + '\n').encode(), 0o600).ok:
                return False
            self._saved = text
            self._dirty = False
            return True
        except Exception:  # noqa: BLE001 - bookkeeping never raises
            return False

    # ── spawn positions ────────────────────────────────────────────────

    def note_spawn(self, tid, generation, offset, step='', index=0,
                   now=None):
        """Keep the log line count at the spawn of the ticket's phase
        worker of `generation`, with the spawn time, the step and the
        sub-step (one per ticket, the latest; at most TICKETS_MAX tickets,
        the oldest spawn dropped). Written at the next `run_pass` (a
        restart before it reads that bracket as of unknown start). Never
        raises."""
        try:
            now = self._now() if now is None else now
            step = step or ''
            index = index or 0
            if (not isinstance(tid, str) or len(tid) > TID_MAX
                    or not _TID_RE.match(tid) or not _int(generation)
                    or not _int(offset) or not _int(index)
                    or not isinstance(step, str) or len(step) > STEP_MAX
                    or (step and not _STEP_RE.match(step))):
                return
            self._spawns[tid] = {'generation': generation, 'offset': offset,
                                 'at': now, 'step': step, 'index': index}
            if len(self._spawns) > TICKETS_MAX:
                ordered = sorted(self._spawns,
                                 key=lambda t: self._spawns[t]['at'])
                for old in ordered[:len(self._spawns) - TICKETS_MAX]:
                    del self._spawns[old]
            self._dirty = True
        except Exception:  # noqa: BLE001
            pass

    def spawn_offset(self, tid, generation, step='', index=0):
        """The offset `note_spawn` kept for this generation, else None.
        With `step` given, the kept row must be of that step and sub-step
        too: every phase worker of one dispatch shares a generation, so an
        earlier worker's row (a crash before the later spawn was kept)
        must not be read as this one's (review of #1004, round 2)."""
        row = self._spawns.get(tid)
        if not row or row['generation'] != generation:
            return None
        if step and (row['step'] != step or row['index'] != (index or 0)):
            return None
        return row['offset']

    def forget_spawn(self, tid):
        """Drop the ticket's spawn position (its terminal reap). Written
        at the next `run_pass`."""
        if self._spawns.pop(tid, None) is not None:
            self._dirty = True

    # ── keys ───────────────────────────────────────────────────────────

    def known(self, tid, code, key):
        row = self._tickets.get(tid)
        return bool(row) and f'{code}:{key}' in row['keys']

    def _code_keys(self, row, code):
        prefix = f'{code}:'
        return sum(1 for item in row['keys'] if item.startswith(prefix))

    def record(self, tid, code, evidence, mode=None, now=None, detail=None):
        """Record one contradiction found now. `evidence` is the tuple of
        the code's `evidence_*` helper. Returns a dict:

            status  NEW, COUNTED, KNOWN, REFUSED or INVALID
            key     the evidence hash ('' when INVALID)
            note    for NEW: the `fact-contradiction` note value to record
            notice  for NEW: the notice text to send
            paused  True when this key paused the ticket (or restarted its
                    pause)

        A COUNTED key goes into the code's next summary, which `run_pass`
        returns. A person code (`PERSON_CODES`) is never COUNTED and has no
        note and no notice: it holds the ticket when NEW, and also when
        KNOWN or REFUSED (level-triggered; `paused` is True). `detail` picks a fixed variant of the notice sentence
        (`DETAIL_BASE`). A key that set or restarted a pause is written
        before this returns; every other change at the next `run_pass`
        (review of #1004, round 2: one write per cycle, not per record)."""
        now = self._now() if now is None else now
        out = {'status': INVALID, 'key': '', 'note': None, 'notice': None,
               'paused': False}
        if (not isinstance(tid, str) or len(tid) > TID_MAX
                or not _TID_RE.match(tid)
                or code not in CODES + PERSON_CODES):
            return out
        evidence = tuple(evidence)
        key = key_of(evidence)
        out['key'] = key
        row = self._tickets.setdefault(tid, _new_ticket())
        row['touched'] = now
        self._dirty = True
        item = f'{code}:{key}'
        person = code in PERSON_CODES
        # A person pause names what it is for: the evidence's first field
        # (the epic of `evidence_directive`), when it has a ticket's shape.
        ref = str(evidence[0]) if person and evidence else None
        ref = ref if _ref_ok(ref) else None
        if item in row['keys']:
            out['status'] = KNOWN
            if person:
                # Level-triggered (slice 6b): a known person key still
                # holds, so a pause a lost or edited file dropped is made
                # again at the next pass.
                out['paused'] = self._person_pause(row, code, key, now, ref)
            return out
        if self._code_keys(row, code) >= KEYS_MAX:
            row['refused'] += 1
            out['status'] = REFUSED
            if person:
                # A full key set never lets a person code go by unheld.
                out['paused'] = self._person_pause(row, code, key, now, ref)
            return out
        row['keys'].append(item)
        if person:
            # No flood budget, no note, no notice of its own (slice 6b).
            self._person_pause(row, code, key, now, ref)
            out.update(status=NEW, paused=True)
            return out
        recent = [t for t in row['recent'].get(code, [])
                  if now - t < WINDOW_SECS]
        if len(recent) >= BUDGET:
            row['recent'][code] = recent
            row['counted'] += 1
            over = row['over'].setdefault(code, {'count': 0, 'keys': []})
            over['count'] += 1
            if len(over['keys']) < SUMMARY_HASHES_MAX:
                over['keys'].append(key)
            out['status'] = COUNTED
            return out
        recent.append(now)
        row['recent'][code] = recent
        paused = pause_applies(code, mode)
        if paused:
            self._pause(row, code, key, now)
        out.update(status=NEW, paused=paused, notice=notice_text(
            tid, code, key, paused, self.pause, detail), note={
                'ticket': tid, 'code': code, 'key': key,
                'evidence': [str(f)[:EVIDENCE_FIELD_MAX] for f in evidence],
                'paused': paused, 'mode': mode if isinstance(mode, str)
                else None})
        if paused:
            self.save()
        return out

    def _pause(self, row, code, key, now, ref=None):
        pause = row['pause']
        person = code in PERSON_CODES
        if pause is None:
            row['pause'] = {'code': code, 'key': key, 'since': now,
                            'started': now, 'person': person}
            if person and ref is not None:
                row['pause']['ref'] = ref
            return
        if pause['person'] and not person:
            # A timed key during a person pause (slice 6b): the person's
            # code and key stay, so `release(tid, code)` still finds them.
            # The timed pause is kept under it (whole-PR review of #1014,
            # PR-S3), as a timed key restarts a timed pause: a new one
            # starts now, one already there restarts (its first start, and
            # so PAUSE_BOUND, stays). `release` falls back to it while its
            # end is still to come.
            # A kept timed pause already past its end is gone: the new key
            # starts a fresh one (follow-up FU-S1), as a timed key after a
            # timed pause ended does, so it is not swallowed by the old
            # pause's PAUSE_BOUND.
            under = pause.get('under')
            if under is not None and now >= min(
                    under['started'] + self.pause,
                    under['since'] + PAUSE_BOUND * self.pause):
                under = None
            if under is None:
                pause['under'] = {'code': code, 'key': key, 'since': now,
                                  'started': now, 'person': False}
            else:
                under['started'] = max(under['started'], now)
                under['code'], under['key'] = code, key
            return
        if person and not pause['person']:
            # Review of 6b-B1 (B1-S1): a person pause over a timed one
            # keeps the timed pause beside it; `release` falls back to it
            # while its end is still to come.
            under = {k: pause[k] for k in ('code', 'key', 'since',
                                           'started')}
            under['person'] = False
            pause['under'] = under
        elif not person and now >= min(
                pause['started'] + self.pause,
                pause['since'] + PAUSE_BOUND * self.pause):
            # A timed pause already past its end that no pass has released
            # yet is gone: the new key starts a fresh one (its PAUSE_BOUND
            # counts from now), as it does after a release.
            pause['since'] = now
        pause['started'] = now
        pause['code'], pause['key'] = code, key
        pause['person'] = pause['person'] or person
        if person:
            if ref is not None:
                pause['ref'] = ref
            else:
                pause.pop('ref', None)

    def _person_pause(self, row, code, key, now, ref=None):
        """Hold the ticket for a person code; written at once when it
        changed. True (the ticket is held for it)."""
        pause = row['pause']
        if pause and pause['person'] and pause['code'] == code \
                and pause['key'] == key and pause.get('ref') == ref:
            return True
        self._pause(row, code, key, now, ref)
        self.save()
        return True

    def pause_end(self, tid):
        """When the ticket's pause ends (epoch seconds), None when it has
        none or a person must end it."""
        row = self._tickets.get(tid)
        pause = row and row['pause']
        if not pause or pause['person']:
            return None
        return min(pause['started'] + self.pause,
                   pause['since'] + PAUSE_BOUND * self.pause)

    def is_held(self, tid):
        """True while the ticket is paused. A pause past its end still
        holds until the next `run_pass` clears it."""
        row = self._tickets.get(tid)
        return bool(row and row['pause'])

    def held_tids(self):
        return {t for t, r in self._tickets.items() if r['pause']}

    def pause_code(self, tid):
        """The code of the key that set or last restarted the ticket's
        pause, '' when it is not held."""
        row = self._tickets.get(tid)
        pause = row and row['pause']
        return pause['code'] if pause else ''

    def pause_ref(self, tid):
        """What the ticket's person pause is for (the epic of a
        `DIRECTIVE_CHANGED` hold), '' when it has none or is not held so."""
        row = self._tickets.get(tid)
        pause = row and row['pause']
        return (pause.get('ref') or '') if pause and pause['person'] else ''

    def release(self, tid, code, now=None):
        """End the ticket's person pause of `code` (a `PERSON_CODES`
        code). True when it was held so; a timed pause, or a person pause
        of another code, is left as it is (False). A timed pause the person
        pause absorbed and whose end is still to come holds on (review of
        6b-B1, B1-S1); one past its end is gone with it."""
        row = self._tickets.get(tid)
        pause = row['pause'] if row else None
        if (code not in PERSON_CODES or not pause or not pause['person']
                or pause['code'] != code):
            return False
        now = self._now() if now is None else now
        under = pause.get('under')
        row['pause'] = None
        if under is not None:
            row['pause'] = dict(under, person=False)
            end = self.pause_end(tid)
            if end is None or now >= end:
                row['pause'] = None
        self._dirty = True
        self.save()
        return True

    # ── the pass ───────────────────────────────────────────────────────

    def run_pass(self, now=None):
        """The per-cycle pass. Clears every timed pause at or past its end
        and returns what is due, as a dict:

            released   tickets whose pause ended now, sorted
            summaries  [(tid, note value)] of the `fact-contradiction-
                       summary` notes due: per ticket and code, at most
                       one an hour, with the count and at most
                       `SUMMARY_HASHES_MAX` key hashes
            notices    [(tid, text)]: at most one summary notice per
                       ticket an hour

        A summary is due when keys were counted since the last one and the
        last one is an hour old (or there was none). The state file is
        written before this returns."""
        now = self._now() if now is None else now
        released, summaries, notices = [], [], []
        for tid in sorted(self._tickets):
            row = self._tickets[tid]
            end = self.pause_end(tid)
            if end is not None and now >= end:
                row['pause'] = None
                released.append(tid)
                self._dirty = True
            due = {}
            for code in sorted(row['over']):
                over = row['over'][code]
                last = row['summary_at'].get(code)
                if over['count'] and (last is None
                                      or now - last >= WINDOW_SECS):
                    due[code] = over
            if not due:
                continue
            self._dirty = True
            for code, over in due.items():
                summaries.append((tid, {
                    'ticket': tid, 'code': code, 'count': over['count'],
                    'keys': list(over['keys']),
                    'window_secs': WINDOW_SECS}))
                row['summary_at'][code] = now
                del row['over'][code]
            last = row['notice_at']
            if last is None or now - last >= WINDOW_SECS:
                notices.append((tid, summary_notice_text(
                    tid, {c: o['count'] for c, o in due.items()})))
                row['notice_at'] = now
        self.save()
        return {'released': released, 'summaries': summaries,
                'notices': notices}

    # ── deferred jobs ──────────────────────────────────────────────────

    def save_deferred(self, jobs):
        """Keep the jobs a reap under a control hold put off, in the state
        file. Same job forms as `log_hold.save_deferred`; of a reap only
        the generation, the exit code and the exit type are kept. True
        when the file is current; never raises."""
        try:
            self._deferred = dict(jobs or {})
            self._deferred_raw = {}
            self._dirty = True
            return self.save()
        except Exception:  # noqa: BLE001
            return False

    def load_deferred(self, known=None, exit_record=None):
        """The jobs kept by `save_deferred` (in this process, or read from
        the file at start), as `(jobs, dropped)`, checked by the rules of
        `log_hold.load_deferred`: a known ticket, fixed keys and types, and
        a reap only with fleetd's own exit record of that generation. A
        reap comes back as `('replay', generation, exit_code, exit_type)`.
        Never raises."""
        try:
            raw = (log_hold.encode_jobs(self._deferred) if self._deferred
                   else self._deferred_raw)
            if not isinstance(raw, dict):
                return {}, ['file:wrong-shape']
            if len(raw) > DEFERRED_MAX_JOBS:
                return {}, ['file:too-many-jobs']
            return log_hold.check_jobs(raw, known, exit_record)
        except Exception:  # noqa: BLE001
            return {}, ['file:error']

    # ── health ─────────────────────────────────────────────────────────

    def health(self, now=None):
        """The `GET /health` `control_facts.holds` payload."""
        now = self._now() if now is None else now
        held = []
        for tid in sorted(self.held_tids()):
            pause = self._tickets[tid]['pause']
            end = self.pause_end(tid)
            held.append({
                'tid': tid, 'code': pause['code'],
                'key': pause['key'][:12], 'person': pause['person'],
                'since': _iso(pause['since']),
                'until': _iso(end) if end is not None else None,
                'remaining_secs': (max(0, int(end - now))
                                   if end is not None else None)})
        rows = self._tickets.values()
        return {'held': held,
                'tickets': len(self._tickets),
                'keys': sum(len(r['keys']) for r in rows),
                'counted': sum(r['counted'] for r in rows),
                'refused': sum(r['refused'] for r in rows),
                'tickets_refused': self.tickets_refused,
                'keys_trimmed': self.keys_trimmed,
                'write_refused': self.write_refused,
                'pause_secs': self.pause,
                'state_file': self.state_refused or 'ok'}


def _iso(epoch):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))
