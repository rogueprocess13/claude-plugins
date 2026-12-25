"""Tickets whose worker the spawner does not start (two-user-split P2).

With the spawner backend a start can be refused. Some refusals go away by
themselves (`spawner_client.TEMPORARY`). The others say that the request,
the spawner's lists or the image is wrong, and trying again changes nothing
until a person has put it right. This module keeps, per ticket:

- the code, since when, and how often it came;
- when the next try is (`RETRY_SECS`, permanent codes only);
- which codes a person was told about: once per ticket and code, also
  across a restart, and for a temporary code only after `LONG_SECS`.

The wait codes of a managed deployment (`enforce.WAIT_CODES`) are kept here
too: fleetd itself does not start the step yet.

The tickets whose queue entry was dropped (`enforce.start_rule`, managed) are
kept here as well: they wait for a person, not for a try, so they have a list
of their own (`dropped`). A ticket leaves it at its next start record. And
the codes of a ticket that waits for another one (`blockers.PERSON_TEXT`) a
person was told of, as long as it is queued (`blocked_told`). And, per ticket
held for a decision, the request a person was told of (`asked_told`). What a
person must hear of a run that is over is a notice and no state: it has a list
of its own (`over`) and stays there until it was told.

A row goes away when a start succeeds or the ticket no longer waits in the
queue. fleetd writes the rows to `<control root>/fleetd-spawn-hold.json`
(kind `spawn-hold`), which the dashboard and the monitor read. The file is
read back at start only when it is in the control directory: anywhere else a
worker could write it to keep a notice quiet.

Stdlib, `worker_file`, `spawner_client`, `enforce`, `redact` and one name
of `control_state` only. Not
thread-safe: the supervisor calls it under its lock.
"""

import json
import os
import re
import sys
import time

from fleetd import control_state, enforce, spawner_client, worker_file
from fleetd.redact import redact

#: Seconds before the second, the third and every later try.
RETRY_SECS = (60, 300, 900)
#: Codes that go away without a person: tried again every cycle.
TEMPORARY = spawner_client.TEMPORARY | frozenset(enforce.BRIEF_CODES)
#: A ticket that waits this long on temporary codes is told to a person.
LONG_SECS = 1800
#: A cap on the notices of one cycle; the others go out in the next ones.
NOTICES_PER_CYCLE = 3

#: The most tickets in `dropped`; the oldest one a person was told of goes.
DROPPED_LIMIT = 200

#: The most notices in `over`; past it the oldest one goes, with a log line.
OVER_LIMIT = 100

#: Managed: a started ticket whose spawn queue entry fleetd could not remove
#: yet (`taken`). Shown on `GET /health` once a removal failed.
QUEUE_ENTRY_NOT_REMOVED = 'QUEUE_ENTRY_NOT_REMOVED'
#: The most tickets in `taken`.
TAKEN_LIMIT = 200
_ISO = re.compile(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\Z')

#: Holds both full lists, also when each character is written as an escape.
_FILE_LIMIT = 1048576
_TID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')
_CODE = re.compile(r'[A-Z][A-Z0-9_]{0,63}\Z')
_DETAIL = re.compile(r'[A-Za-z0-9_.-]{1,64}\Z')
#: The characters of a worker's question a message shows, and what would be
#: a mark in Slack or in the tracker.
SHOWN_LIMIT = 200
MORE_LIMIT = 600
_NO_MARKS = str.maketrans({'`': "'", '<': '(', '>': ')'})
_REQUEST = re.compile(r'[0-9a-f]{32}\Z')


def _iso(when):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(when))


def _check(row, now):
    """`row` from the file as a row, or None."""
    if not isinstance(row, dict) or not _TID.match(str(row.get('tid'))):
        return None
    tries, since, again = (row.get(k) for k in ('tries', 'since', 'again'))
    told = row.get('told')
    if (not _CODE.match(str(row.get('code'))) or not isinstance(told, list)
            or not all(isinstance(c, str) and _CODE.match(c) for c in told)
            or any(isinstance(v, bool) or not isinstance(v, int)
                   for v in (tries, since, again))
            or not 0 <= since <= now + 60 or tries < 0):
        return None
    detail = row.get('detail')
    return {'code': row['code'], 'tries': tries, 'since': since,
            'detail': detail if _DETAIL.match(str(detail)) else '',
            'again': min(again, now + RETRY_SECS[-1]), 'told': list(told)}


def _check_taken(raw, now):
    """A `taken` row from the file, or None."""
    if not isinstance(raw, dict) or not _TID.match(str(raw.get('tid'))):
        return None
    entry, at = raw.get('entry'), raw.get('at')
    fails, since = raw.get('fails'), raw.get('since')
    if (not isinstance(entry, dict) or entry.get('tid') != raw['tid']
            or not isinstance(at, str) or not _ISO.match(at)
            or any(isinstance(v, bool) or not isinstance(v, int)
                   for v in (fails, since))
            or fails < 0 or not 0 <= since <= now + 60):
        return None
    return {'entry': entry, 'at': at, 'fails': fails, 'since': since}


#: Codes of fleetd itself, not of the spawner (two-user-split P4): a name
#: in a shared folder that a worker took first and control could not take
#: back. The detail is the file's name.
EXCHANGE_NAME_TAKEN = 'EXCHANGE_NAME_TAKEN'
SCRATCH_NAME_TAKEN = 'SCRATCH_NAME_TAKEN'
NAME_TAKEN = (EXCHANGE_NAME_TAKEN, SCRATCH_NAME_TAKEN)
#: How the detail of `EXCHANGE_NAME_TAKEN` ends when the name is not in the
#: exchange folder but fleetd's own copy of a hook record in its control
#: directory, which `exchange.prepare` could not remove (the name
#: `control_state` gives the kind `hook-accepted`).
ACCEPTED_COPY_END = control_state.ACCEPTED_COPY_END
#: The ticket's exchange folder could not be made or does not have its
#: owner, group and mode. The detail is `worker_file`'s reason.
EXCHANGE_NOT_READY = 'EXCHANGE_NOT_READY'


#: What fleetd waits for, per code of a managed deployment.
_ENFORCE_TEXT = {
    'NOTES_UNREADABLE': 'its notes cannot be read, so fleetd cannot see '
                        'whether a question is open',
    'PLAN_UNREADABLE': 'its plan cannot be read',
    'PLAN_NOT_SHOWABLE': 'its plan is too large to show to the person who '
                         'must decide on it. Make it shorter',
    'NO_START_RECORD': 'the ledger has no record that a person started it. '
                       'Start it again',
    'JUDGE_INPUT': 'the facts fleetd decides by have a value it does not '
                   'know',
    'FACTS_PENDING': 'the decision ledger is busy',
    'SPAWN_NOT_RECORDED': 'the start could not be written to the decision '
                          'ledger. Check its disk and its lock',
    'DECISION_NOT_RECORDED': 'a decision could not be written to the '
                             'decision ledger. Check its disk and its lock',
    'HOLD_STATE_UNKNOWN': 'fleetd\'s store does not say whether it is held. '
                          'Check the store file in the state directory',
    'FILES_NOT_PLACED': 'fleetd could not place its files in the exchange '
                        'folder',
    'NOT_READY': 'fleetd may start nothing now. See the self-check on the '
                 'dashboard',
    'STEP_NOT_STORED': 'fleetd could not write down where it goes on, or could '
                       'not finish the step before, and keeps that in '
                       'memory. Check the disk, the store file of the state '
                       'directory and fleetd\'s log, and do not restart '
                       'fleetd before that',
    'JUDGE_AGAIN': 'the plan or a decision changed just before the start, or '
                   'the step needs a decision',
}


def _enforce_text(row):
    code, detail = row['code'], row['detail']
    if code == 'PLAN_UNREADABLE' and detail.startswith(
            enforce.SEVERAL_CHANGES):
        return ('it has no `simple-fix.md` and more than one openspec change, '
                'so fleetd cannot tell which one is its plan. Remove or '
                'rename the wrong one')
    if code == 'PLAN_UNREADABLE' and detail == enforce.CRLF_NOTES:
        return ('its notes file has CRLF line endings, so fleetd cannot '
                'tell its sections. Save the file with LF line endings')
    return _ENFORCE_TEXT[code]


#: Why a ticket was dropped, and what its person reads.
DROPPED_CODE = 'NO_START_RECORD'
NOT_ACCEPTED = 'START_NOT_ACCEPTED'
CANCELLED = 'TICKET_CANCELLED'
LEFT_ALONE = 'RUN_LEFT_ALONE'
#: Not dropped but over: the codes of the list `over`.
QUESTION_LEFT = 'QUESTION_LEFT_OPEN'
RUN_STOPPED = 'RUN_STOPPED'
_OVER = (QUESTION_LEFT, RUN_STOPPED)
#: What a later code makes untrue or of no use. An untold code that still
#: holds is told together with the later one.
_ENDED_BY = {
    DROPPED_CODE: (LEFT_ALONE, CANCELLED),
    NOT_ACCEPTED: (CANCELLED,),
    CANCELLED: (NOT_ACCEPTED, LEFT_ALONE),
    LEFT_ALONE: (DROPPED_CODE, CANCELLED),
}
_DROPPED_TEXT = {
    DROPPED_CODE: '{} was started under another ledger. Start it again.',
    NOT_ACCEPTED: '{} was not started: the time of the click is not later '
                  'than its last start or than the end of its last run, or '
                  'fleetd cannot read it. If it must still run, start it '
                  'again. If that does not help, check the clock of the '
                  'dashboard\'s host.',
    CANCELLED: '{} is cancelled, so nothing more runs for it. If that is '
               'wrong, put its stage right and start it again.',
    LEFT_ALONE: '{} stands still: fleetd\'s ledger does not say that its '
                'run is finished, and nothing works on it. No worker runs, '
                'it is not in the queue and it is not held. fleetd does not '
                'go on with it by itself. Start it again, also when its work '
                'is done, or cancel it.',
    QUESTION_LEFT: 'the pull request of {} is merged, so its run ends and '
                   'nothing waits for an answer, but {}. Look whether the '
                   'merged work is right without it.',
    RUN_STOPPED: '{} is stopped and needs a person. {}. Start it again when '
                 'it can go on.',
}


#: Why a person is asked about a plan, per `enforce.HOLD_REASONS`.
_ASK_TEXT = {
    'approval-missing': 'its plan needs a person\'s approval',
    'approval-stale': 'its plan changed after a person approved it, so that '
                      'approval does not count any more',
    'approval-rejected': 'a person rejected its plan, and it needs a new '
                         'decision',
    'approval-unclear': 'the last decision on its plan does not fit its '
                        'request, so it does not count',
}


def quoted(text):
    """A worker's words for a message: one bounded line of printable
    characters as a code span, so that nothing in it is a mention, a link or
    a mark. Secrets are taken out."""
    text = ' '.join(redact(text).translate(_NO_MARKS).split())
    return f'`{text[:SHOWN_LIMIT - 3]}...`' if len(
        text) > SHOWN_LIMIT else f'`{text or "?"}`'


def left_text(texts):
    """What stays open when the run of a merged ticket ends. `texts`: the
    questions fleetd knows of; none when the notes cannot be read."""
    if not texts:
        return ('its notes cannot be read, so fleetd cannot see whether a '
                'question is open')
    if len(texts) == 1:
        return (f'a question is still open. The worker asked: '
                f'{quoted(texts[0])}')
    return (f'{len(texts)} questions are still open; they are in its notes '
            f'or in its log. The first: {quoted(texts[0])}')


#: Why a run ended before anything was built on a person's decision.
UNREAD_TEXT = (
    'a person\'s answer or rejection was not worked into the plan: fleetd '
    'did not see a reconcile worker finish, twice. Nothing was built after it. '
    'The decision is kept. Look at the end of the ticket\'s log, then start '
    'the ticket again in the dashboard: the decision is given to a new '
    'worker')


def too_often_text(text):
    """Why a run ended whose worker asked once too often."""
    return (f'a worker stopped to ask more often than '
            f'FLEET_HOLD_MAX_ATTEMPTS allows. Its last question is asked '
            f'when you start the ticket again: {quoted(text)}')


def asked_before(ext):
    """That a question is one a person answered already, or ''."""
    return ('' if 'answered_before' not in ext else
            f' The same question was answered before in this run, with '
            f'{quoted(ext["answered_before"])}, and the worker stopped with '
            f'it again.')


def ask_text(tid, request):
    """The notice of one request for a decision on a plan, or for the answer
    to an open question."""
    ext = request.get('ext') or {}
    if ext.get('reason') == 'question-open':
        return (f':question: {tid} waits for an answer. The worker asks: '
                f'{quoted(ext.get("text"))}.{asked_before(ext)} '
                f'Answer it on the dashboard; '
                f'nothing runs for the ticket before that. An answer in the '
                f'tracker, the notes or the chat does not count.'
                + (' It replaces an earlier request, which counts no more.'
                   if request.get('supersedes') else ''))
    other = str(ext.get('other_plan') or '')
    return (f':question: {tid} waits for a decision: '
            + _ASK_TEXT.get(ext.get('reason'), 'its plan needs a decision')
            + '. Read the plan on the dashboard and approve or reject it '
              'there. Nothing runs for the ticket before that.'
            + (f' There are two plans: you are asked about `simple-fix.md`, '
               f'and `{other}` is not used.' if other else '')
            + (f' Its regression risk was recorded in {len(risks)} other '
               f'wording{"s" if len(risks) > 1 else ""} before: read that '
               f'too.' if (risks := ext.get('risks')) else '')
            + (' This plan is the same as one that a person rejected: it was '
               'not changed since, or it was changed back.'
               if ext.get('same_as_rejected') else '')
            + (' It replaces an earlier request, which counts no more.'
               if request.get('supersedes') else ''))


def dropped_text(tid, code=DROPPED_CODE, more='', before=()):
    """`before`: the codes of earlier notices that nobody was told."""
    return ':warning: ' + ' '.join(
        _DROPPED_TEXT[c].format(tid, more) for c in (*before, code))


def detail_of(name):
    """`name` as a detail a row may hold: the characters of a file name,
    the others replaced, at most 64."""
    return re.sub(r'[^A-Za-z0-9_.-]', '_', str(name))[-64:] or '_'


def notice_text(tid, row):
    """Fixed sentences, the ticket, the code and a checked detail."""
    code = row['code'] + (f" ({row['detail']})" if row['detail'] else '')
    if row['code'] == EXCHANGE_NOT_READY:
        return (f':warning: {tid} is held: its exchange folder is not '
                f'usable ({row["detail"] or "?"}). In a two-user deployment '
                f'the exchange root must be the control user\'s, in the '
                f'workspace group, mode 0711, and the ticket\'s folder in '
                f'it the control user\'s with mode 3770 (fleet-controller '
                f'docs/control-trust-debt.md, 10 (b)). fleetd tries again '
                f'after 1, 5, then every 15 minutes; the hold clears by '
                f'itself when a worker starts.')
    if (row['code'] == EXCHANGE_NAME_TAKEN
            and row['detail'].endswith(ACCEPTED_COPY_END)):
        return (f':warning: {tid} is held: fleetd cannot use the name '
                f'`{row["detail"]}` in its control directory. Its copy of '
                f'an earlier worker\'s record is at that name and could '
                f'not be removed, and the next worker\'s record would be '
                f'read from it. Remove it there by hand. The step keeps '
                f'its place and fleetd tries again after 1, 5, then every '
                f'15 minutes; the hold clears by itself when a worker '
                f'starts.')
    if row['code'] in NAME_TAKEN:
        folder = ('exchange folder' if row['code'] == EXCHANGE_NAME_TAKEN
                  else 'scratch directory')
        return (f':warning: {tid} is held: fleetd cannot use the name '
                f'`{row["detail"] or "?"}` in the {folder}. Something '
                f'another user made is at that name and could not be moved '
                f'out of the way. Remove it there by hand. The step keeps '
                f'its place and fleetd tries again after 1, 5, then every '
                f'15 minutes; the hold clears by itself when a worker '
                f'starts.')
    if row['code'] in _ENFORCE_TEXT:
        again = ('every cycle' if row['code'] in TEMPORARY
                 else 'after 1, 5, then every 15 minutes')
        return (f':warning: {tid} waits: {_enforce_text(row)}. '
                f'Code: {code}. The step keeps its place and fleetd tries '
                f'again {again} (fleet-controller '
                f'docs/control-recorded-facts.md, "Enforcement").')
    if row['code'] in spawner_client.TEMPORARY:
        return (f':warning: {tid}: no worker started for '
                f'{LONG_SECS // 60} minutes: {code}. fleetd tries again '
                f'every cycle. Check the spawner '
                f'(fleet-controller docs/spawner-protocol.md).')
    if row['code'] == spawner_client.PROGRAM_NOT_FOUND:
        return (f':warning: {tid} is held: the worker program was not found: '
                f'{code}. With two users it is looked for in the folders of '
                f'`control_path` in the deployment file, else on fleetd\'s '
                f'PATH. The step keeps its place and fleetd tries again '
                f'after 1, 5, then every 15 minutes. The hold clears by '
                f'itself when a worker starts.')
    return (f':warning: {tid} is held: the spawner refuses to start its '
            f'worker: {code}. The step keeps its place and fleetd tries '
            f'again after 1, 5, then every 15 minutes, but the refusal '
            f'stays until its cause is put right: the spawner\'s lists, the '
            f'image or fleetd\'s request (fleet-controller '
            f'docs/spawner-protocol.md, "Error codes"). The hold clears by '
            f'itself when a worker starts.')


class SpawnHolds:
    def __init__(self, path, trusted, now=None):
        self._path = path
        self._now = now or time.time
        self._rows = {}
        # tid -> {'at', 'told', 'code', 'entry', 'before'}, the oldest first
        self._dropped = {}
        self._over = []          # [tid, code, more], the oldest first
        self._over_fails, self._over_again = 0, 0
        self._blocked_told = {}  # tid -> codes
        self._asked_told = {}    # tid -> request id
        self._clicks = set()     # (tid, code, entry) still in the queue
        self._turns = {}         # kind of notice -> the last one tried
        # tid -> {'entry', 'at', 'fails', 'since'}: the queue entry a ticket
        # was started from (managed), until it is removed from the queue;
        # `at` the start's wall-clock time (ISO), `fails` the removals that
        # failed since, `since` the first of them.
        self._taken = {}
        self._saved = None
        if not trusted:
            return
        try:
            got = worker_file.read_json_path(str(path), _FILE_LIMIT)
            if got.ok and isinstance(got.data, dict):
                now = int(self._now())
                for raw in got.data.get('held') or []:
                    row = _check(raw, now)
                    if row is not None:
                        self._rows[raw['tid']] = row
                for raw in (got.data.get('dropped') or [])[:DROPPED_LIMIT]:
                    at, code = raw['at'], raw.get('code', DROPPED_CODE)
                    if (_TID.match(raw['tid']) and type(at) is int
                            and 0 <= at <= now + 60
                            and code in _ENDED_BY):
                        self._dropped[raw['tid']] = {
                            'at': at, 'told': raw.get('told') is True,
                            'code': code,
                            'entry': str(raw.get('entry', ''))[:40]}
                        before = [c for c in raw.get('before') or ()
                                  if c in _ENDED_BY]
                        if before:
                            self._dropped[raw['tid']]['before'] = before
                for tid, code, more in (
                        got.data.get('over') or [])[:OVER_LIMIT]:
                    if _TID.match(tid) and code in _OVER:
                        self._over.append([tid, code,
                                           str(more)[:MORE_LIMIT]])
                for tid, codes in (got.data.get('blocked_told')
                                   or {}).items():
                    if _TID.match(tid):
                        self._blocked_told[tid] = [
                            c for c in codes if _CODE.match(c)]
                for tid, request in (got.data.get('asked_told')
                                     or {}).items():
                    if _TID.match(tid) and _REQUEST.match(request):
                        self._asked_told[tid] = request
                for raw in (got.data.get('taken') or [])[:TAKEN_LIMIT]:
                    row = _check_taken(raw, now)
                    if row is not None:
                        self._taken[raw['tid']] = row
        except Exception:  # noqa: BLE001 - no marks: a notice may repeat
            self._rows, self._dropped, self._blocked_told = {}, {}, {}
            self._asked_told, self._over, self._taken = {}, [], {}

    def refused(self, tid, code, detail=''):
        """A start for `tid` failed with this code."""
        now = int(self._now())
        code = code if _CODE.match(str(code)) else 'SPAWNER_BAD_REPLY'
        detail = detail if _DETAIL.match(str(detail)) else ''
        row = self._rows.setdefault(
            tid, {'code': code, 'tries': 0, 'since': now, 'told': [],
                  'detail': detail})
        # A code of a managed deployment has another cause with another
        # detail; the spawner's codes count on as they always did.
        same = row['code'] == code and (row['detail'] == detail
                                        or code not in _ENFORCE_TEXT)
        row['tries'] = row['tries'] + 1 if same else 1
        row['code'], row['detail'] = code, detail
        row['again'] = now if code in TEMPORARY else (
            now + RETRY_SECS[min(row['tries'], len(RETRY_SECS)) - 1])

    def waits(self, tid):
        """Whether the ticket's next try is not due yet."""
        row = self._rows.get(tid)
        return row is not None and self._now() < row['again']

    def code(self, tid):
        return (self._rows.get(tid) or {}).get('code', '')

    def waiting(self, code):
        """The tickets that wait with this code."""
        return [tid for tid, row in self._rows.items()
                if row['code'] == code]

    def drop(self, tid, code=DROPPED_CODE, entry=''):
        """The entry of `tid` starts nothing. `entry`: the time of a
        person's click, which is told each time; '' for anything else, told
        once. True when that is new. `save` before the entry or the hold row
        goes, or a restart forgets the ticket."""
        entry = str(entry)[:40]
        row = self._dropped.get(tid)
        click = (tid, code, entry)
        if row and row['code'] == code and (
                not entry or row['entry'] == entry or click in self._clicks):
            return False
        if entry:
            self._clicks.add(click)
        self._dropped.pop(tid, None)
        before = [c for c in (*row.get('before', ()), row['code'])
                  if c != code and code not in _ENDED_BY[c]
                  ] if row and not row['told'] else []
        if len(self._dropped) >= DROPPED_LIMIT:
            old = next((t for t, row in self._dropped.items()
                        if row['told']), next(iter(self._dropped)))
            del self._dropped[old]
        self._dropped[tid] = {'at': int(self._now()), 'told': False,
                              'code': code, 'entry': entry}
        if before:
            self._dropped[tid]['before'] = before
        return True

    def over(self, tid, code, more):
        """The run of `tid` ends, and a person must hear `more`. Returns the
        notice. `save` before the end, or a kill after it loses that. Only
        `over_told` takes it away: no later code and no new start."""
        row = [tid, code, more[:MORE_LIMIT]]
        if row not in self._over:
            if len(self._over) >= OVER_LIMIT:
                old = self._over.pop(0)
                print(f'fleetd[{os.getpid()}]: {old[0]}: its notice '
                      f'{old[1]} was not told: {OVER_LIMIT} others wait',
                      file=sys.stderr)
            self._over.append(row)
        return dropped_text(*row)

    def over_notices(self):
        """[(tid, text)] of `over`, the oldest first, at most
        NOTICES_PER_CYCLE; nothing while the wait after a failure lasts."""
        if self._now() < self._over_again:
            return []
        return self._in_turn('over', [(row[0], dropped_text(*row))
                                      for row in self._over])

    def over_failed(self, tid, text):
        """This one was not sent. The next try waits as a refused start
        does: a chat that takes nothing must not be asked in every cycle. It
        goes on after this one, which may be the only one refused."""
        self._turns['over'] = (tid, text)
        self._over_fails += 1
        self._over_again = self._now() + RETRY_SECS[
            min(self._over_fails, len(RETRY_SECS)) - 1]

    def over_told(self, text):
        self._over_fails = 0
        self._over = [row for row in self._over if dropped_text(*row) != text]

    def removed(self, tid):
        """The ticket's entries are out of the queue: what comes now is
        another click, also one with the same time or with none."""
        self._clicks = {c for c in self._clicks if c[0] != tid}
        if tid in self._dropped:
            self._dropped[tid]['entry'] = ''

    def left_alone(self):
        return {tid for tid, row in self._dropped.items()
                if LEFT_ALONE in (row['code'], *row.get('before', ()))}

    def taken_up(self, tid):
        """The ticket stands still no more."""
        if tid in self.left_alone():
            self._no_more(tid, LEFT_ALONE)

    def _no_more(self, tid, code):
        """`code` is not true of the ticket any more; another one that
        nobody was told of is."""
        row = self._dropped[tid]
        left = [c for c in (*row.pop('before', ()), row['code']) if c != code]
        if not left:
            del self._dropped[tid]
            return
        row['code'] = left.pop()
        if left:
            row['before'] = left

    def room(self):
        """Whether one more drops no row that nobody was told of."""
        return (len(self._dropped) < DROPPED_LIMIT
                or any(row['told'] for row in self._dropped.values()))

    def begun(self, tid):
        """The ticket has its start record now."""
        self._dropped.pop(tid, None)
        self.answered(tid, DROPPED_CODE)
        self.answered(tid, 'SPAWN_NOT_RECORDED')

    def dropped(self):
        return [{'tid': tid, 'code': row['code'], 'since': _iso(row['at'])}
                for tid, row in self._dropped.items()]

    def not_cancelled(self, tid):
        """The ticket's stage was put right."""
        row = self._dropped.get(tid) or {}
        if CANCELLED in (row.get('code'), *row.get('before', ())):
            self._no_more(tid, CANCELLED)

    def _in_turn(self, kind, notices):
        """At most NOTICES_PER_CYCLE of them, going on after the last one
        tried: some that fail each time must not keep the others back."""
        last = self._turns.get(kind)
        at = next((n + 1 for n, notice in enumerate(notices)
                   if notice[:2] == last), 0)
        found = (notices[at:] + notices[:at])[:NOTICES_PER_CYCLE]
        if found:
            self._turns[kind] = found[-1][:2]
        return found

    def dropped_notices(self):
        """[(tid, text)] not told yet, at most NOTICES_PER_CYCLE."""
        return self._in_turn('dropped', [
            (tid, dropped_text(tid, row['code'],
                               before=row.get('before', ())))
            for tid, row in self._dropped.items() if not row['told']])

    def dropped_told(self, tid):
        if tid in self._dropped:
            self._dropped[tid]['told'] = True
            self._dropped[tid].pop('before', None)

    def blocked_notices(self, waits):
        """[(tid, code, text)] not told yet, at most NOTICES_PER_CYCLE.
        `waits`: tid -> [(code, text)] of what needs a person."""
        return self._in_turn('blocked', [
            (tid, code, text) for tid, found in sorted(waits.items())
            for code, text in found
            if code not in self._blocked_told.get(tid, ())])

    def blocked_told(self, tid, code):
        self._blocked_told.setdefault(tid, []).append(code)

    def blocked_keep(self, queued):
        """Drop the marks of the tickets that wait no more."""
        for tid in set(self._blocked_told) - set(queued):
            del self._blocked_told[tid]

    def any_blocked(self):
        return bool(self._blocked_told)

    def asked_notices(self, asks):
        """[(tid, request id, text)] not told yet, at most
        NOTICES_PER_CYCLE. `asks`: tid -> its open request."""
        return self._in_turn('asked', [
            (tid, request['request'], ask_text(tid, request))
            for tid, request in sorted(asks.items())
            if self._asked_told.get(tid) != request['request']])

    def asked_told(self, tid, request):
        self._asked_told[tid] = request

    def asked_keep(self, held):
        """Drop the marks of the tickets that are asked about no more."""
        for tid in set(self._asked_told) - set(held):
            del self._asked_told[tid]

    def any(self):
        return bool(self._rows)

    # ── the queue entries of started tickets (managed) ──

    def take(self, tid, entry, at):
        """`tid` was started from queue `entry` at `at` (ISO); the entry is
        still to be removed. Kept over a restart."""
        if tid in self._taken or len(self._taken) < TAKEN_LIMIT:
            self._taken[tid] = {'entry': dict(entry), 'at': at, 'fails': 0,
                                'since': 0}

    def taken(self):
        """{tid: {'entry', 'at', 'fails', 'since'}} of the entries still to
        be removed."""
        return {tid: dict(row) for tid, row in self._taken.items()}

    def taken_removed(self, tids):
        for tid in tids:
            self._taken.pop(tid, None)

    def taken_failed(self, tids):
        """A removal of these entries failed: shown on `GET /health`."""
        now = int(self._now())
        for tid in tids:
            row = self._taken.get(tid)
            if row is not None:
                row['fails'] += 1
                row['since'] = row['since'] or now

    def started(self, tid):
        self._rows.pop(tid, None)

    def answered(self, tid, code):
        """What `code` waited for is there: its row goes, no other."""
        if (self._rows.get(tid) or {}).get('code') == code:
            del self._rows[tid]

    def written(self, still):
        """Drop the `STEP_NOT_STORED` rows of all tickets but `still`."""
        for tid, row in list(self._rows.items()):
            if row['code'] == 'STEP_NOT_STORED' and tid not in still:
                del self._rows[tid]

    def keep_only(self, tids):
        """Drop the rows of tickets that no longer wait for a worker."""
        for tid in set(self._rows) - set(tids):
            del self._rows[tid]

    def _shown(self, row):
        return (row['code'] not in TEMPORARY
                or self._now() - row['since'] >= LONG_SECS)

    def health(self):
        """[{tid, code, detail, since, next_try}] of the held tickets: all
        but those that wait on a temporary code for a short time."""
        rows = [{'tid': tid, 'code': row['code'], 'detail': row['detail'],
                 'since': _iso(row['since']), 'next_try': _iso(row['again'])}
                for tid, row in sorted(self._rows.items())
                if self._shown(row)]
        now = _iso(self._now())
        rows += [{'tid': tid, 'code': QUEUE_ENTRY_NOT_REMOVED, 'detail': '',
                  'since': _iso(row['since']), 'next_try': now}
                 for tid, row in sorted(self._taken.items())
                 if row['fails']]
        return rows

    def due_notices(self):
        """[(tid, code, text)] not told yet, at most NOTICES_PER_CYCLE."""
        return [(tid, row['code'], notice_text(tid, row))
                for tid, row in sorted(self._rows.items())
                if self._shown(row) and row['code'] not in row['told']
                ][:NOTICES_PER_CYCLE]

    def told(self, tid, code):
        row = self._rows.get(tid)
        if row is not None and code not in row['told']:
            row['told'].append(code)

    def save(self):
        """Write the file when its text changed. No row ever: no file. True
        when the disk has what is in memory (without a path: nothing is
        kept over a restart, and nothing better can be done)."""
        if self._path is None:
            return True
        data = {'pid': os.getpid(),
                'held': [dict(row, tid=tid, shown=self._shown(row))
                         for tid, row in sorted(self._rows.items())]}
        if self._dropped:
            data['dropped'] = [dict(row, tid=tid)
                               for tid, row in self._dropped.items()]
        if self._over:
            data['over'] = self._over
        if self._blocked_told:
            data['blocked_told'] = self._blocked_told
        if self._asked_told:
            data['asked_told'] = self._asked_told
        if self._taken:
            data['taken'] = [dict(row, tid=tid)
                             for tid, row in sorted(self._taken.items())]
        text = json.dumps(data, sort_keys=True) + '\n'
        if text == self._saved or (
                self._saved is None and not self._rows
                and not self._dropped and not self._over
                and not self._blocked_told
                and not self._asked_told and not self._taken
                and not os.path.exists(self._path)):
            return True
        if not worker_file.write_atomic_path(str(self._path), text,
                                             mode=0o644).ok:
            return False
        self._saved = text
        return True
