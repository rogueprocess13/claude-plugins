"""Control-recorded facts: what fleetd itself saw, kept in the ledger.

Programme Phase 9 of the trusted control plane (control-recorded-facts,
slice 2: "fleetd records, nothing reads"). Loaded only with
`FLEET_CONTROL_FACTS=true`: the supervisor imports this module on a flag-on
path, so a fleetd with the flag off loads no ledger module.

What it keeps, per ticket (design D3): the effective `mode`, the `class`,
the `[needs-human]` question keys, every `outcome` label, the set of
`pull-requests`. Each change is one `note` record, topic `ticket-fact`, in
the decision ledger (D2); the ledger format is not changed. It also writes
a `policy` record of type `phase-spawn` after every step spawn and of type
`plan-approval` when fleetd's own rule gives `policy` at a gate (D4), a
`ticket-terminal` note at every terminal fleetd records (D3a, epochs), and
one facts file per active ticket (D7) that slice 3's consumers read.

The rules only ever tighten: the strictest mode, `complex` over `simple`, a
question key once seen stays, every label and every pull request stays. A
fact becomes looser only in a new epoch, which only fleetd's own terminal
record and a later dispatch start (D3a).

Nothing waits on the ledger (D4). The supervisor hands this module intents
(`Recorder.first_dispatch`, `spawned`, `reaped`, `gate`, `terminal`,
`start_tickets`) and returns at once; one background thread opens the
ledger, applies the intents to the in-memory facts, writes the facts files
and appends the records. A busy or faulted ledger keeps the records in
memory and in the pending file (`<control root>/ledger-pending.jsonl`)
and never stops a spawn, a reap or a terminal. After a restart only
`phase-spawn` intents are read back from the pending file, and only when
fleetd's store holds a worker of that ticket and generation at that
position; every other intent is re-derived from the files at the next
boundary (the start baseline, the next gate, the next spawn).

Slice 3 adds the readers: the bash consumers read the facts file
(`ticket-auto-pipeline/lib/control-facts.sh`), and fleetd reads this
module's answers synchronously where a decision is taken at once
(`Recorder.gate` gives fleetd's own approval rule before the next spawn,
`Recorder.last_spawn_step` lowers an adopted position). Slice 4 adds the
question release and the contradictions.

**It is not a security boundary.** fleetd and its workers are one Linux
user. A worker can write the ledger, the pending file and the facts files.
The facts are fleetd's own record of what it saw, which makes a later change
visible; the first sight of a class or a question is the worker's claim
(trust on first use).
"""

import collections
import hashlib
import json
import os
import re
import secrets
import subprocess
import sys
import threading
import time
from pathlib import Path

try:
    from . import content_id as cid
    from . import control_lines as cl
    from . import decisions as dc
    from . import enforce
    from . import env_branches as eb
    from . import ledger as lg
    from . import risk_versions as rv
    from . import ticket_workspace as tw
    from . import worker_file as wf
    from .redact import redact
except ImportError:  # run as a plain script
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fleetd import content_id as cid
    from fleetd import control_lines as cl
    from fleetd import decisions as dc
    from fleetd import enforce
    from fleetd import env_branches as eb
    from fleetd import ledger as lg
    from fleetd import risk_versions as rv
    from fleetd import ticket_workspace as tw
    from fleetd import worker_file as wf
    from fleetd.redact import redact

# ── Words ───────────────────────────────────────────────────────────────────

TOPIC = 'ticket-fact'
TOPIC_TERMINAL = 'ticket-terminal'
TOPIC_RULE_MISMATCH = 'rule-mismatch'
TOPIC_PLAN_UNREADABLE = 'plan-unreadable'
TOPIC_GAP = 'gap'
TOPIC_FILE_MISSING = 'facts-file-missing'
TOPIC_APPROVAL_OBSERVED = 'approval-observed'
TOPIC_APPROVAL_BASELINE = 'approval-baseline'
TOPIC_APPROVAL_CLEARED = 'approval-cleared'
TOPIC_BRANCH_CHANGED = 'branch-changed'    # slice 4a: a later branch record
TOPIC_PR_CHECK = 'pr-check'                # slice 4a: a read that settled
TOPIC_DIRECTIVE = 'epic-directive'         # slice 6a: an epic's directive
# Slice 6b (design revision 13): the epic's effective record, one hold note
# per epic and change episode, a malformed directive after a good one, and a
# ticket whose parent epic changed or was lost (recorded, not followed).
TOPIC_DIRECTIVE_EFFECTIVE = 'directive-effective'
TOPIC_DIRECTIVE_HOLD = 'directive-hold'
TOPIC_DIRECTIVE_MALFORMED = 'directive-malformed'
TOPIC_DIRECTIVE_PARENT = 'directive-parent-changed'
# Slice 6b review of the follow-up (FU-N1): the start or "still held"
# notice of an epic's hold episode was queued, so a restart does not send
# it again.
TOPIC_DIRECTIVE_HOLD_TOLD = 'directive-hold-told'
# Slice 4b (design D3 "Release", D3a): a person's release of question keys,
# a person's rejection that resets the class, the ledger seq fleetd stored at
# a reap, and an approval made while a worker of the ticket ran.
TOPIC_QUESTION_RELEASE = 'question-release'
TOPIC_CLASS_RESET = 'class-reset'
TOPIC_REAP_MARK = 'reap-mark'
TOPIC_APPROVAL_DURING_RUN = 'approval-during-run'
TOPIC_APPROVAL_IGNORED = 'approval-not-watched'
TOPIC_REJECT_IGNORED = 'reject-not-counted'
TOPIC_LINE = cl.TOPIC              # slice 7: fleetd's own deciding lines
TOPIC_LINES_START = 'fleetd-lines-start'   # slice 7: from when it records
# Slice 4c (design D6): a contradiction found at a watched bracket and the
# hourly summary of the ones past the budget (`control_hold`), a bracket
# whose log was rewritten before its offset, the gate and mode lines of an
# unwatched bracket, and a looser class seen where it is no contradiction.
TOPIC_CONTRADICTION = 'fact-contradiction'
TOPIC_CONTRADICTION_SUMMARY = 'fact-contradiction-summary'
TOPIC_LOG_REWRITTEN = 'log-rewritten'
TOPIC_UNWATCHED_LINES = 'unwatched-lines'
TOPIC_CLASS_LOOSEN_SEEN = 'class-loosen-seen'
# F18e (0.115.5): fleetd saw the ticket's entry gate, or a boundary past it,
# and that observation wrote no `class` fact (the class did not read, or a
# class reset left it to the gate). A rebuild sets both first-gate marks
# from it, as from a `class` fact (TicketFacts.questions_gate_seen).
TOPIC_GATE_SEEN = 'gate-seen'
# control-enforcement E1: a person began or went on with a run of the ticket
# (managed deployments only; `Recorder.record_start` is the one writer).
TOPIC_START = 'ticket-start'
# control-enforcement E3: fleetd saw a reconcile worker finish. `seen` is the
# highest decision that worker was given (`Recorder.reconcile_finished`).
TOPIC_RECONCILED = 'reconcile-finished'
# control-enforcement E4: a person lifted the stop of an epic on the
# dashboard (`POST /resume`). Nothing is rebuilt from it; it says who and when.
TOPIC_RESUMED = 'epic-resumed'
NOTE_TOPICS = (TOPIC, TOPIC_TERMINAL, TOPIC_RULE_MISMATCH,
               TOPIC_PLAN_UNREADABLE, TOPIC_GAP, TOPIC_FILE_MISSING,
               TOPIC_LINE, TOPIC_LINES_START, TOPIC_APPROVAL_OBSERVED,
               TOPIC_APPROVAL_BASELINE, TOPIC_APPROVAL_CLEARED,
               TOPIC_BRANCH_CHANGED, TOPIC_PR_CHECK, TOPIC_QUESTION_RELEASE,
               TOPIC_CLASS_RESET, TOPIC_REAP_MARK, TOPIC_APPROVAL_DURING_RUN,
               TOPIC_APPROVAL_IGNORED, TOPIC_REJECT_IGNORED,
               TOPIC_CONTRADICTION, TOPIC_CONTRADICTION_SUMMARY,
               TOPIC_LOG_REWRITTEN, TOPIC_UNWATCHED_LINES,
               TOPIC_CLASS_LOOSEN_SEEN, TOPIC_DIRECTIVE,
               TOPIC_DIRECTIVE_EFFECTIVE, TOPIC_DIRECTIVE_HOLD,
               TOPIC_DIRECTIVE_MALFORMED, TOPIC_DIRECTIVE_PARENT,
               TOPIC_DIRECTIVE_HOLD_TOLD, TOPIC_GATE_SEEN, TOPIC_START,
               TOPIC_RECONCILED, TOPIC_RESUMED)
# The timed codes of `control_hold.CODES`, that is `CODES` minus
# `PERSON_CODES` (a test holds the two equal; this module does not import
# control_hold). `DIRECTIVE_CHANGED` (slice 6b) is a person code and no
# contradiction: a `fact-contradiction` note never carries it.
CONTRADICTION_CODES = ('MODE_LOOSENED', 'GATE_LINE_FORGED', 'PR_UNKNOWN',
                       'CLASS_LOOSENED')
# Why a bracket was unwatched (`unwatched-lines`).
UNWATCHED_WHY = ('adopted', 'not-spawned-here', 'no-offset',
                 'log-rewritten')
# Why a bracket's log no longer matched its spawn (`log-rewritten`).
REWRITTEN_WHY = ('mismatch', 'shorter', 'refused')
# Where a looser class was seen (`class-loosen-seen`).
# `spawn-unknown` (review of #1004): a watched reap whose class at the
# spawn could not be read, so "first seen at this bracket" cannot be told.
LOOSEN_WHERE = ('spawn', 'appraise-reap', 'unwatched-reap', 'spawn-looser',
                'spawn-unknown')
EVIDENCE_FIELDS_MAX = 8           # fields of one evidence tuple
EVIDENCE_FIELD_LIMIT = 256        # characters of one evidence field
NOTE_KEYS_MAX = 100               # keys listed in one note
PR_CONTRADICTIONS_MAX = 256       # PR_UNKNOWN finds waiting (slice 4c-C)
# How a release or a class reset was made: a person's terminal decision in
# the ledger, or a change of a person-written manifest field seen between
# brackets (design D3 "Manifest path").
VIA_LEDGER = 'ledger'
VIA_MANIFEST = 'manifest'
VIAS = (VIA_LEDGER, VIA_MANIFEST)
# The decision a person's terminal entry records (terminal_decision.py):
# type `plan-approval`, answer `approve` (approve.sh; its `ext.questions`
# lists the key prefixes shown, `ext.via` is `question-release` on the
# already-approved path) or `reject` (the ticket-reject script).
DECISION_TYPE = 'plan-approval'
ANSWER_APPROVE = 'approve'
ANSWER_REJECT = 'reject'
# The manifest-path group each answer disables (revision 11): approve and
# question-release write `questions_ack` and `last_approval`; reject writes
# `last_reject`.
FIELD_APPROVE = 'approve'
FIELD_REJECT = 'reject'
# The manifest stages at or before the entry gate (workflow.json). A
# rejection's decision may carry, in `ext.stage`, the stage reject.sh read
# before `flow.sh human-reject` moved the ticket to Todo (review of #1002,
# round 2, R2-1); a decision without it is judged as before.
STAGES_BEFORE_GATE = ('Backlog', 'Todo', 'Approve')
_STAGE = re.compile(r'[A-Za-z]{1,32}\Z')
# Why the approval in the facts went to `none` (an `approval-cleared` note).
CLEAR_MISMATCH = 'mismatch'
CLEAR_MANIFEST = 'manifest-cleared'
CLEAR_REASONS = (CLEAR_MISMATCH, CLEAR_MANIFEST)
# Policy records whose rule is a passing gate: on replay, one that comes
# after an `approval-cleared` note sets the approval again, as the gate did.
GATE_RULES = ('entry-gate', 'reapprove-gate')

FACT_MODE = 'mode'
FACT_CLASS = 'class'
FACT_QUESTIONS = 'questions'
FACT_OUTCOME = 'outcome'
FACT_PRS = 'pull-requests'
FACT_BRANCH = 'branch'
# Slice 6a: the epic a child's directive fetch named (`{'epic': id}`). The
# epic's own fields are in `epic-directive` notes, one record per epic.
FACT_DIRECTIVE = 'directive'
# merge-at-reviewed-commit (D7): fleetd's own read of one pull request's head
# commit and base at the PR-REVIEW boundary, against the log's
# `META|pr-reviewed` record of that review. `{repo, number, commit, base,
# state, review}`: `commit` and `base` are the record's as the review's reap
# found it; `review` is the generation of that review's worker (None when
# fleetd did not know it). `state` is `unread` (stored at the reap, not read
# yet), `match` (fleetd's read equalled the record) or `stale` (it did not).
# Only a later review generation's reap replaces the fact; a read only fills
# in an `unread` one, and a log record that differs from it is never taken.
FACT_REVIEWED = 'reviewed'
REVIEWED_MATCH = 'match'
REVIEWED_STALE = 'stale'
REVIEWED_UNREAD = 'unread'
REVIEWED_STATES = (REVIEWED_MATCH, REVIEWED_STALE, REVIEWED_UNREAD)
# The step whose reap is the review's end (the ticket-pr-review phase).
REVIEW_STEP = 'STEP_4_6'
FACTS = (FACT_MODE, FACT_CLASS, FACT_QUESTIONS, FACT_OUTCOME, FACT_PRS,
         FACT_BRANCH, FACT_DIRECTIVE, FACT_REVIEWED)

# `verified` (slice 4a, revision 10): a pull request fleetd's own GitHub
# read matched to the `branch` fact. Only a `pull-requests` note may carry
# it; every other source rebuilds a pull request as *seen*.
SOURCE_VERIFIED = 'verified'
# `confirmed` (slice 6b-C, plan-6b 3.8): a `branch` record fleetd replaced
# after a person confirmed an epic's Branch Directive change whose Branch
# changed. Only a `branch` note may carry it (with an optional
# `decision_seq`).
SOURCE_CONFIRMED = 'confirmed'
SOURCES = ('first-sight', 'boundary', 'baseline', SOURCE_VERIFIED,
           SOURCE_CONFIRMED)

MODES = ('auto', 'semi-auto', 'manual')
CLASSES = ('simple', 'complex')
OPEN = 'open'
ANSWERED = 'answered'
NONE = 'none'
RELEASED = 'released'
QUESTION_STATES = (OPEN, RELEASED)

POLICY = 'policy'
HUMAN = 'human'
HUMAN_OBSERVED = 'human-observed'
# CONTROL_APPROVAL values (design D5, D7): `policy` (fleetd's own rule gave
# policy at a gate), `human` (a person's terminal decision in the ledger for
# the plan the gate passed on), `human-observed` (the gate accepted a
# person's manifest approval and the ledger holds no decision for it: counts
# exactly as today's manifest check), `none` (fleetd holds no approval it
# saw: a gate it held as a mismatch, or a manifest approval that has been
# cleared since).
APPROVALS = (POLICY, HUMAN, HUMAN_OBSERVED, NONE)
# Manifest stages at which an approval stands (D3a "at Ready"; the stages
# after it keep `approved` only until implement-complete clears it).
APPROVAL_STAGES = ('Ready', 'Review', 'UAT')

# Steps whose bracket adds pull requests to the seen set (D3).
PR_STEPS = ('STEP_4_5', 'PR_ITERATE')
# Steps at whose reap fleetd reads the seen pull requests on GitHub (slice
# 4a, D3 "When"); start and every dispatch read them too.
VERIFY_STEPS = ('STEP_4_5', 'PR_ITERATE', 'STEP_4_6')

# What fleetd's read of one candidate pull request found (`verify_pr`).
PR_VERIFIED = 'verified'
# The read failed (gh, no `branch` fact, an unreadable repository): the
# pair stays seen and is read again after a back-off. Also the merge-rule
# skip code of slice 5 for a pair that is not verified.
PR_UNVERIFIED = 'PR_UNVERIFIED'
# The head or the base is another branch: never verified in this epoch.
# A note in slice 4a; the hold and pause come in slice 4c (D6).
PR_UNKNOWN = 'PR_UNKNOWN'
# Head and base match one record kept in a `branch-changed` note, as a pair
# (revision 11): stays seen, no pause, no contradiction.
PR_BRANCH_CHANGED = 'PR_BRANCH_CHANGED'
# The head is the epic's integration branch: the epic's pull request, not
# the ticket's. Stays out, no pause, no contradiction.
PR_INTEGRATION = 'PR_INTEGRATION'
# Head and base match, but the pull request is closed, or merged and not
# recorded in a STEP_4_5/PR_ITERATE bracket of this epoch, or of unreadable
# state: it may be an earlier epoch's pull request of the same branch name.
# Settled until a bracket of this epoch records the pair.
PR_NOT_OPEN = 'PR_NOT_OPEN'
PR_SETTLED_CODES = (PR_UNKNOWN, PR_BRANCH_CHANGED, PR_INTEGRATION,
                    PR_NOT_OPEN)
# `verify_for_use` read the pair, but the ticket went inactive or its epoch
# changed during the read, so nothing was recorded (slice 5 review, S8).
# Never a verdict: a merge entry point treats it as PR_UNVERIFIED.
PR_DROPPED = 'dropped'
# What `_settle_pr` returns for such a result.
SETTLE_DROPPED = 'dropped'
PR_READS_PER_CYCLE = 4            # reads per ticket per drain pass
PR_BACKOFF_FIRST = 60.0           # seconds after a failed read
PR_BACKOFF_MAX = 900.0            # the back-off doubles up to this
PR_READ_TIMEOUT = 30              # seconds of one `gh pr view`
PR_SEEN_LIMIT = 64                # seen pairs kept per epoch (more counted)
# Room past PR_SEEN_LIMIT kept for pairs a bracket of this epoch records, so
# a flood of whole-log candidates cannot crowd out the ticket's own.
PR_BRACKET_RESERVE = 16
BRANCH_CHANGED_LIMIT = 8          # branch-changed records kept per epoch
# Confirms whose `confirmed` branch notes wait for their effective note
# (FactsIndex.branch_waiting, round R N2); the oldest go first.
BRANCH_WAITING_LIMIT = 256
# fleetd's own merge-attempt lines that say the pull request merged
# (orchestration.run_auto_merge), as recorded (no timestamp).
MERGED_LINES = ('META|pr-auto-merge|done|',
                'META|auto-merge|info|observed:')
# The line of a merge fleetd read on GitHub itself right at the merge
# (managed): the pull request as `<owner>/<repo>#<number>`.
MERGE_SEEN = re.compile(r'META\|auto-merge\|info\|observed: merged by '
                        r'(?:fleetd|worker) '
                        r'([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)#([0-9]{1,9})\Z')
# The helper row (`fleetd/helpers.tsv`) of the read.
PR_VERIFY_HELPER = 'pr-verify'
PR_JSON_FIELDS = ('headRefName,baseRefName,state,isCrossRepository,'
                  'headRefOid')
PR_READS_PER_HOUR = 16            # reads per ticket in any rolling hour
PR_BACKOFF_PAIRS = 8              # pairs per ticket kept in back-off
PR_PASS_BUDGET_SECS = 30.0        # time for all reads of one drain pass
# A person decision whose judging raises this many times is not judged
# again: one notice, one log line (round 2 of the slice 4b review).
JUDGE_TRIES = 5
# At a worker's reap a head read that failed is made again, this many
# reads in all, REAP_HEAD_WAIT_SECS apart (the main thread waits at most
# (REAP_HEAD_TRIES - 1) * REAP_HEAD_WAIT_SECS, and only after a failure).
REAP_HEAD_TRIES = 3
REAP_HEAD_WAIT_SECS = 0.05
# Steps at or before the entry gate: a spawn there checks no plan approval.
BEFORE_GATE = ('STEP_1', 'STEP_1_5', 'STEP_2', 'STEP_2_2', 'STEP_2_5',
               'STEP_3', 'STEP_3_5')
# Steps before the first entry gate: class and questions are not recorded
# from their boundaries (D3: both start at the first entry gate). What the
# appraisal writes and changes before the gate is its draft.
PRE_GATE = ('STEP_1', 'STEP_1_5', 'STEP_2', 'STEP_2_2')
# Terminal outcomes: only `done` ends an epoch (D3a). `stopped` (a
# failure, a gate-stop) is recorded and changes no epoch.
OUTCOME_DONE = 'done'
OUTCOME_STOPPED = 'stopped'

# The step table's order (`dispatch-table.json`, terminal and error rows
# left out): an adopted position is lowered to the earlier of itself and
# the last spawn, by this order (D7). `test_facts_consumers` holds it equal
# to the table.
STEP_ORDER = ('STEP_1', 'STEP_1_5', 'STEP_2', 'STEP_2_2', 'STEP_2_5',
              'STEP_3', 'STEP_3_5', 'STEP_4', 'STEP_4_5', 'STEP_4_6',
              'PR_ITERATE', 'STEP_5', 'STEP_5_5', 'STEP_6')
# Where an adopted ticket goes when fleetd holds no spawn record of it past
# the gate in the current epoch: the entry gate (D7).
ADOPT_FLOOR = 'STEP_3'


def _parse_position(position):
    try:
        from . import phase_dispatch as _pd
    except ImportError:  # loaded as a plain module
        from fleetd import phase_dispatch as _pd
    return _pd.parse_position(position)


def position_rank(position):
    """(table index, sub-step) of a stored position, or None for a step
    the table does not hold."""
    if not isinstance(position, str):
        return None
    step, index = _parse_position(position)
    if step not in STEP_ORDER:
        return None
    return (STEP_ORDER.index(step), index)


def lower_adopted(adopted, last_spawn):
    """Design D7 (A-N1): where an adopted position past the entry gate
    resumes. The earlier, in step-table order, of the adopted position and
    the position of the ticket's last `phase-spawn` record of the current
    epoch; `ADOPT_FLOOR` when there is no such record or the result is at
    or before the gate (a pre-gate step would run the appraisal again, the
    gate is where it is checked). Never later than `adopted`. A position
    not past the gate is returned as it is."""
    if not past_gate(adopted):
        return adopted
    rank_adopted = position_rank(adopted)
    rank_last = position_rank(last_spawn)
    if rank_last is None:
        return ADOPT_FLOOR
    result = (last_spawn if rank_adopted is None or rank_last < rank_adopted
              else adopted)
    return result if past_gate(result) else ADOPT_FLOOR


def past_gate(position):
    """Whether a position (the store's form, with a sub-step index for a
    sequence step; `phase_dispatch.parse_position`) is past the entry gate: STEP_4*, STEP_5*, STEP_6,
    PR_ITERATE. The twin of `control_facts_past_gate` in
    ticket-auto-pipeline/lib/control-facts.sh."""
    if not isinstance(position, str):
        return False
    step, _index = _parse_position(position)
    return (step in ('STEP_4', 'STEP_5', 'STEP_6', 'PR_ITERATE')
            or step.startswith('STEP_4_') or step.startswith('STEP_5_'))


# A ledger busy (its lock held by another process) for this long before
# fleetd's first read of it counts as faulted: today's inputs (D4), one
# log line and one notice. A later drain still reads it when it frees.
OPEN_BUSY_FAULT_SECS = 60.0
LEDGER_BUSY = 'LEDGER_BUSY'
LEDGER_NOT_ENFORCED = 'LEDGER_NOT_ENFORCED'
# The other way round: this fleetd would write below the ledger's level.
LEDGER_IS_ENFORCED = 'LEDGER_IS_ENFORCED'
WRITE_RETRY_SECS = 0.25
DEPLOYMENT_NOT_TRUSTED = 'DEPLOYMENT_NOT_TRUSTED'

VALUE_LIMIT = 16 * 1024           # bytes of one fact's `value` (D2)
FILE_VALUE_LIMIT = 512            # characters of one facts-file value
QUESTION_TEXT_LIMIT = 1024        # characters of one stored question
# A worker's answer to its own question that the ledger can hold, and how
# many of them are offered beside `answered`.
_OPTION = re.compile(r'[a-z0-9-]{1,32}\Z')
OPTION_LIMIT = 15
QUESTION_MIN = 12                 # a prefix match needs this many characters
OUTCOME_LIMIT = 64                # distinct outcome labels kept
LABEL_LIMIT = 64                  # characters of one outcome label
PENDING_CAP = 10000               # records kept while the ledger is down
# Bytes of plan copies held in queued policy jobs. Past it a job keeps no
# copy and reads the plan when it is appended (as a late job does).
PLAN_MEMORY_CAP = 64 * 1024 * 1024
PENDING_READ_LIMIT = 16 * 1024 * 1024
LINES_KEPT = 2000                 # fleetd-line notes kept per ticket
FACTS_SUFFIX = '.facts'
FACTS_VERSION = '1'
STATE_OK = 'ok'
STATE_UNAVAILABLE = 'unavailable'

_TICKET = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z')
_POSITION = re.compile(r'[A-Za-z0-9_#]{1,64}\Z')
_STEP_OF = re.compile(r'[A-Za-z0-9_]*')
_HEX64 = re.compile(r'[0-9a-f]{64}\Z')
_HEX32 = re.compile(r'[0-9a-f]{32}\Z')
_REPO = re.compile(r'[A-Za-z0-9._-]{1,100}/[A-Za-z0-9._-]{1,100}\Z')
_LABEL = re.compile(r'[A-Za-z0-9 ._-]{1,64}\Z')
# A branch name as fleetd keeps it: a plain git ref word. Anything else is
# no record (the stricter side: nothing verifies against it).
_BRANCH = re.compile(r'[A-Za-z0-9._/+@-]{1,255}\Z')
# merge-at-reviewed-commit: the shapes of a `META|pr-reviewed` record, the
# same as orchestration's (`_REVIEWED_*_RE`, `_SHA_RE`) and branch-resolve.sh.
# A pull request named in a record: `<owner/repo>` and the number, split at
# the one `\x23` (a hash sign; the literal is phase_dispatch's own).
_PR_REF = re.compile(r'([^\x23\s]+)\x23([^\x23\s]+)')
_SHA40 = re.compile(r'[0-9a-f]{40}\Z')
_REVIEWED_REPO = re.compile(
    r'[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*\Z')
_REVIEWED_NUMBER = re.compile(r'[1-9][0-9]{0,8}\Z')
_REVIEWED_BASE = re.compile(r'[A-Za-z0-9][A-Za-z0-9._/-]*\Z')
_PR_NUMBER = re.compile(r'#?([0-9]{1,9})\Z')


def _group_alive(pgid):
    """Whether a process of the process group `pgid` lives: the spawn
    backend answers, the one place that signals workers. It starts each
    worker in its own group, whose id is the worker's pid (design D3,
    "Manifest path"). Under the spawner backend the group is the worker's
    session, which fleetd may not signal (two-user-split P2)."""
    if not _int_ok(pgid) or pgid <= 1:
        return False
    try:
        from . import spawn_backend as _sb
    except ImportError:  # run as a plain script
        from fleetd import spawn_backend as _sb
    return _sb.get().group_alive(pgid)


def _log_default(line):
    print(f'fleetd[{os.getpid()}]: control-facts {line}', file=sys.stderr)


# ── Mode and class ──────────────────────────────────────────────────────────

def mode_rank(mode):
    """`auto` 0, `semi-auto` 1, anything else (`manual`, unknown) 2: the
    rank of `lib/autonomy.sh`."""
    return {'auto': 0, 'semi-auto': 1}.get(mode, 2)


def stricter_mode(a, b):
    """The stricter of two modes; an empty or None value is no input."""
    if not a:
        return b or ''
    if not b:
        return a
    return a if mode_rank(a) >= mode_rank(b) else b


def _as_mode(value):
    return MODES[mode_rank(value)]


def mode_from_lines(lines):
    """The strictest `META|autonomy|info|` value of a log, as
    `autonomy_effective` reads it (an unknown value reads as `manual`), or
    '' when no such line exists. Unlike the bash reader, no line is not
    `manual` here: no line is no fact."""
    worst = None
    for line in lines:
        parts = line.split('|')
        if len(parts) < 5 or parts[1:4] != ['META', 'autonomy', 'info']:
            continue
        value = '|'.join(parts[4:]).rstrip(' \t\r')
        rank = mode_rank(value) if value in MODES else 2
        worst = rank if worst is None else max(worst, rank)
    return '' if worst is None else MODES[worst]


def stricter_class(a, b):
    """`complex` when either says so; else `simple` when either says so."""
    if a == 'complex' or b == 'complex':
        return 'complex'
    if a == 'simple' or b == 'simple':
        return 'simple'
    return ''


def class_from_notes(data):
    """The class `get_complexity` (`notes-parse.sh`) reads from notes.md:
    the second word of each `**Score:` line among a `## Complexity` line and
    the three after it. `complex` when any is `complex`, `simple` when every
    one is `simple`, else '' (no fact: an unreadable class keeps today's
    `COMPLEXITY_MISSING` stop, design D3)."""
    if isinstance(data, str):
        data = data.encode('utf-8', 'replace')
    lines = data.split(b'\n')
    values = []
    taken = set()
    for number, line in enumerate(lines):
        if b'## Complexity' not in line:
            continue
        for at in range(number, min(number + 4, len(lines))):
            if at in taken:
                continue
            taken.add(at)
            if lines[at].startswith(b'**Score:'):
                words = lines[at].split()
                if len(words) > 1:
                    values.append(words[1].replace(b'\r', b''))
    if not values:
        return ''
    if b'complex' in values:
        return 'complex'
    if all(value == b'simple' for value in values):
        return 'simple'
    return ''


def outcome_labels(lines):
    """Every `META|outcome-label|info|` message, in order of first sight,
    without repeats. A label that is not a short plain word is kept as
    `other`, so it still stops an "every label Smooth" rule."""
    found = []
    for line in lines:
        parts = line.split('|')
        if len(parts) < 5 or parts[1:4] != ['META', 'outcome-label', 'info']:
            continue
        label = '|'.join(parts[4:]).strip()
        if not _LABEL.match(label):
            label = 'other'
        if label not in found:
            found.append(label)
    return found


def pr_pairs(lines):
    """`(repo, number)` of every `META|pr-created|info|{json}` line."""
    found = []
    for line in lines:
        parts = line.split('|', 4)
        if len(parts) < 5 or parts[1:4] != ['META', 'pr-created', 'info']:
            continue
        try:
            payload = wf.parse_json(parts[4])
        except (ValueError, RecursionError):
            continue
        if not isinstance(payload, dict):
            continue
        repo, number = payload.get('repo'), payload.get('pr')
        if isinstance(number, str) and number.isdigit():
            number = int(number)
        if (isinstance(repo, str) and _REPO.match(repo)
                and isinstance(number, int) and not isinstance(number, bool)
                and 0 < number < 10 ** 9):
            pair = (repo, number)
            if pair not in found:
                found.append(pair)
    return found


def pr_candidates(lines):
    """Every pull request of the whole log that fleetd reads on GitHub
    (slice 4a, D3 "Candidates"): each `pr-created` pair (backfill records
    included), and the `PR-REVIEW|checkout-pr|done|<N>` number paired with
    the repository of the `pr-created` lines when they name exactly one
    repository. A worker's claim like any other: only `verify_pr` makes
    one count."""
    found = pr_pairs(lines)
    repos = {repo for repo, _number in found}
    if len(repos) != 1:
        return found
    repo = next(iter(repos))
    for line in lines:
        parts = line.split('|', 4)
        if len(parts) < 5 or parts[1:4] != ['PR-REVIEW', 'checkout-pr',
                                             'done']:
            continue
        match = _PR_NUMBER.match(parts[4].strip())
        if match:
            pair = (repo, int(match.group(1)))
            if pair[1] > 0 and pair not in found:
                found.append(pair)
    return found


def reviewed_from_lines(lines):
    """The `META|pr-reviewed` records of the latest review run, as `(repo,
    number, commit, base)` with `number` an int, in log order
    (merge-at-reviewed-commit, D3). The run starts at the latest
    `PR-REVIEW|find-pr|start` line and ends at the first
    `PR-REVIEW|pr-review|done|` or `fail|` after it; a record has exactly
    five `|` fields and the message `<owner/repo>#<n> <commit> <base>`.
    The twin of orchestration's `reviewed_records` (a parity test holds them
    together); a worker's claim, which only fleetd's own read makes a
    fact."""
    records, running, ended = [], False, False
    for line in lines:
        parts = line.split('|')
        if len(parts) >= 4 and parts[1] == 'PR-REVIEW':
            if parts[2] == 'find-pr' and parts[3] == 'start':
                records, running, ended = [], True, False
                continue
            if parts[2] == 'pr-review' and parts[3] in ('done', 'fail'):
                ended = ended or running
                continue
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
        if (_REVIEWED_REPO.match(repo) and _REVIEWED_NUMBER.match(number)
                and _SHA40.match(commit) and _REVIEWED_BASE.match(base)):
            records.append((repo, int(number), commit, base))
    return records


def branch_record(ticket, base, integration):
    """One branch record `{ticket, base, integration}`, or None when the
    ticket branch is missing, when both the base and the integration branch
    are empty (nothing a pull request could be verified against: every
    honest one would read `PR_UNKNOWN`), or when a field is not a plain
    branch word."""
    record = {'ticket': ticket or '', 'base': base or '',
              'integration': integration or ''}
    if not isinstance(record['ticket'], str) or not record['ticket']:
        return None
    if not record['base'] and not record['integration']:
        return None
    for value in record.values():
        if not isinstance(value, str) or (value and not _BRANCH.match(value)):
            return None
    return record


def _branch_line(line):
    parts = line.split('|', 4)
    if len(parts) < 5 or parts[1:4] != ['META', 'branch-context', 'info']:
        return None
    fields = {}
    for item in parts[4].strip().split(';'):
        key, sep, value = item.partition('=')
        if sep and key not in fields:
            fields[key] = value.strip()
    return branch_record(fields.get('ticket'), fields.get('base'),
                         fields.get('integration'))


def branch_ext(source, env):
    """The branch record's `ext` (environment-branches): `{'env',
    'source'}`, or None when a value is not a plain branch word."""
    ext = {'env': env or '', 'source': source or ''}
    for value in ext.values():
        if not isinstance(value, str) or (value and not _BRANCH.match(value)):
            return None
    return ext


def _branch_ext_ok(value):
    if not isinstance(value, dict) or set(value) != {'env', 'source'}:
        return None
    return branch_ext(value['source'], value['env'])


def _branch_line_ext(line):
    """The `ext` of one `META|branch-context` line: None for a line that
    has no `env=` (an older log: its environment and source are unknown)."""
    parts = line.split('|', 4)
    if len(parts) < 5 or parts[1:4] != ['META', 'branch-context', 'info']:
        return None
    fields = {}
    for item in parts[4].strip().split(';'):
        key, sep, value = item.partition('=')
        if sep and key not in fields:
            fields[key] = value.strip()
    if 'env' not in fields:
        return None
    return branch_ext(fields.get('source'), fields.get('env'))


def branch_lines_ext(lines):
    """The `ext` of the first and the last `META|branch-context` line, as
    `branch_lines` reads them."""
    first = last = None
    seen = False
    for line in lines:
        if '|META|branch-context|' not in line:
            continue
        ext = _branch_line_ext(line)
        if not seen:
            first, seen = ext, True
        last = ext
    return first, last


def env_table():
    """`REPO_ENV_BRANCHES` of fleetd's own environment, parsed."""
    return eb.parse(os.environ.get('REPO_ENV_BRANCHES', ''))[0]


def pr_bases(repo, record, ext=None, table=None):
    """The bases a pull request of the ticket in `repo` may have, for one
    branch record: `env_branches.allowed_bases`. With an empty
    REPO_ENV_BRANCHES that is today's `base` or `integration`. A record
    with no `ext` (an older log) also allows `base` in an environment
    repo."""
    ext = _branch_ext_ok(ext)
    if table is None:
        table = env_table()
    return eb.allowed_bases(repo or '', record.get('base') or '',
                            record.get('integration') or '',
                            ext['source'] if ext else None,
                            ext['env'] if ext else None, table)


def branch_lines(lines):
    """The records of the first and the last `META|branch-context` line of
    the log (`None` for a missing or unusable line)."""
    first = last = None
    seen = False
    for line in lines:
        if '|META|branch-context|' not in line:
            continue
        record = _branch_line(line)
        if not seen:
            first, seen = record, True
        last = record
    return first, last


def _branch_ok(value):
    if not isinstance(value, dict) or set(value) != {'ticket', 'base',
                                                     'integration'}:
        return None
    return branch_record(value['ticket'], value['base'], value['integration'])


def _ref_word(value):
    """A branch name read from GitHub, kept to one plain word for a note
    (`?` for anything else)."""
    text = value if isinstance(value, str) else ''
    return text if _BRANCH.match(text) else '?'


VerifyResult = collections.namedtuple('VerifyResult',
                                      'code head base state',
                                      defaults=('',))
PR_STATES = ('OPEN', 'MERGED', 'CLOSED')


def read_pr_gh(repo, number, timeout=PR_READ_TIMEOUT):
    """fleetd's own read of one pull request: `gh pr view <n> --repo=<r>
    --json headRefName,baseRefName,state,isCrossRepository,headRefOid`
    through the `pr-verify` helper row (`fleetd/helper.py`; an argument
    list, no shell). Returns `{'head', 'base', 'cross', 'state', 'oid'}`
    (`oid` '' unless 40 lowercase hex: merge-at-reviewed-commit), or None on
    any
    failure (a timeout, a non-zero exit, unreadable output, no head, no
    `isCrossRepository`). `gh` never prompts and never
    starts a pager; its settings folder and host are the operator's
    (docs/control-trust-debt.md, section 3)."""
    if not (isinstance(repo, str) and _REPO.match(repo)
            and _int_ok(number) and number > 0):
        return None
    try:
        from . import helper as _helper
    except ImportError:  # run as a plain script
        from fleetd import helper as _helper
    env = _helper.environ_with({'GH_PROMPT_DISABLED': '1', 'GH_PAGER': 'cat'})
    try:
        proc = _helper.run_helper(
            'pr-verify',  # == PR_VERIFY_HELPER; a literal for the table test
            ['gh', 'pr', 'view', str(number), f'--repo={repo}', '--json',
             PR_JSON_FIELDS],
            capture_output=True, text=True, timeout=timeout, env=env)
    except (subprocess.TimeoutExpired, OSError):
        return None
    if proc.returncode != 0:
        return None
    try:
        data = json.loads(proc.stdout or '')
    except ValueError:
        return None
    if not isinstance(data, dict):
        return None
    head, base = data.get('headRefName'), data.get('baseRefName')
    cross = data.get('isCrossRepository')
    if not (isinstance(head, str) and head and isinstance(base, str)
            and isinstance(cross, bool)):
        return None
    oid = data.get('headRefOid')
    return {'head': head, 'base': base, 'cross': cross,
            'state': str(data.get('state') or ''),
            'oid': oid if isinstance(oid, str) and _SHA40.match(oid) else ''}


def verify_pr(repo, number, branch, changed=(), read=None,
              timeout=PR_READ_TIMEOUT, in_bracket=False, ext=None):
    """Judge one candidate pull request by fleetd's own GitHub read (slice
    4a, D3 "Verification"). `branch` is the epoch's `branch` record,
    `changed` the records kept in its `branch-changed` notes, `read` the
    reader (default `read_pr_gh`). Returns a `VerifyResult`:

    - `PR_UNVERIFIED`: no `branch` record, or the read failed. The pair
      stays seen; the caller reads it again after a back-off.
    - `verified`: the head is the record's `ticket`, the base is its
      `base` or `integration` (in an environment repo, the repo's own
      branch for the ticket: `pr_bases`, with the record's `ext`), the
      pull request is from the same
      repository (not a fork), and it is `OPEN`, or `MERGED` with
      `in_bracket` (the pair was recorded in a STEP_4_5/PR_ITERATE bracket
      of this epoch).
    - `PR_NOT_OPEN`: head and base match, but the pull request is `CLOSED`,
      or `MERGED` without `in_bracket`, or its state is unreadable. It may
      be an earlier epoch's pull request of the same branch name (fleetd
      does not know where the epoch starts in the log, nor when a pull
      request was created), so it stays out until a bracket of this epoch
      records it.
    - `PR_UNKNOWN` also for a cross-repository (fork) pull request, whose
      bare head name proves nothing.
    - `PR_INTEGRATION`: the head is the record's own integration branch
      (never a kept changed record's, which a worker line supplies). Stays
      out.
    - `PR_BRANCH_CHANGED`: head and base match one kept changed record as a
      pair, the same test as for `branch` (revision 11). Stays seen.
    - `PR_UNKNOWN`: any other head or base. Never verified in this epoch.

    Never raises."""
    record = _branch_ok(branch)
    if record is None:
        return VerifyResult(PR_UNVERIFIED, '', '')
    try:
        found = (read or read_pr_gh)(repo, number, timeout)
    except Exception:  # noqa: BLE001 - a read never stops a boundary
        found = None
    if not isinstance(found, dict):
        return VerifyResult(PR_UNVERIFIED, '', '')
    head, base = found.get('head'), found.get('base')
    cross = found.get('cross')
    state = found.get('state') if found.get('state') in PR_STATES else ''
    if not (isinstance(head, str) and head and isinstance(base, str)
            and isinstance(cross, bool)):
        return VerifyResult(PR_UNVERIFIED, '', '')
    if cross:
        return VerifyResult(PR_UNKNOWN, head, base, state)

    table = env_table()

    def matches(rec, rec_ext=None):
        return head == rec['ticket'] and base in pr_bases(repo, rec, rec_ext,
                                                          table)

    kept = [r for r in (_branch_ok(c) for c in changed) if r is not None]
    if matches(record, ext):
        if not (state == 'OPEN' or (state == 'MERGED' and in_bracket)):
            return VerifyResult(PR_NOT_OPEN, head, base, state)
        return VerifyResult(PR_VERIFIED, head, base, state)
    if record['integration'] and head == record['integration']:
        return VerifyResult(PR_INTEGRATION, head, base, state)
    if any(matches(rec) for rec in kept):
        return VerifyResult(PR_BRANCH_CHANGED, head, base, state)
    return VerifyResult(PR_UNKNOWN, head, base, state)


# ── The directive (slice 6a, design D8) ─────────────────────────────────────

# What `directive-fetch.sh` says it found.
FETCH_OK = 'ok'
FETCH_ABSENT = 'absent'
FETCH_NO_PARENT = 'no-parent'
FETCH_MALFORMED = 'malformed'
FETCH_FAILED = 'failed'
FETCH_STATES = (FETCH_OK, FETCH_ABSENT, FETCH_NO_PARENT, FETCH_MALFORMED,
                FETCH_FAILED)
# CONTROL_DIRECTIVE_STATE. `verified`: fleetd holds an effective record of
# the epic's directive (slice 6b: the first good fetch compared with the
# epic manifest, design revision 13). It does not mean a person confirmed
# it: CONTROL_DIRECTIVE_CONFIRMED says that. `unverified`: the ticket's
# epic has no effective record (a 6a-era first sight not yet compared with
# the manifest, an epic past the memory limit), or the first fetch failed
# or was malformed. `none`: no fetch yet, or the ticket has no parent.
DIRECTIVE_VERIFIED = 'verified'
DIRECTIVE_UNVERIFIED = 'unverified'
DIRECTIVE_NONE = 'none'
DIRECTIVE_HELPER = 'directive-fetch'
DIRECTIVE_SCRIPT = 'directive-fetch.sh'
DIRECTIVE_TIMEOUT = 30            # seconds of one fetch
DIRECTIVE_CHECK_SECS = 300        # FLEET_DIRECTIVE_CHECK_SECS default
DIRECTIVE_CHECK_MIN = 30          # a smaller setting reads as this
DIRECTIVE_EPICS_LIMIT = 1024      # epics kept in memory (more counted)
# Review of 6b-B1 (B1-M4, SEC-1): the entries of epics dropped from memory
# (pruned, or evicted while rebuilding) are kept as tombstones, so an epic
# seen again is judged against its last effective record, never against
# its manifest. Past this many the oldest tombstone goes (that epic is
# compared with its manifest again, as a new one).
DIRECTIVE_TOMBS_MAX = 4096
# Review of 6b-B1 (nit): `directive-malformed` notes per epic in a day.
DIRECTIVE_MALFORMED_PER_DAY = 6
# Review of 6b-B1 (B1-S3): the longest a queued ticket waits for its
# dispatch fetch before it is dispatched with its recorded epic.
DIRECTIVE_WAIT_BOUND_SECS = 2 * DIRECTIVE_TIMEOUT
# The note sources of an `epic-directive` note: the epic's first record,
# or a later fetch whose fields differ from the epic's latest record.
DIRECTIVE_FIRST = 'first-sight'
DIRECTIVE_CHANGED = 'changed'
DIRECTIVE_SOURCES = (DIRECTIVE_FIRST, DIRECTIVE_CHANGED)
MERGE_POLICIES = ('manual', 'on-all-children-done')
UAT_POLICIES = ('per-ticket', 'epic')
UAT_POLICY_DEFAULT = 'per-ticket'
SYNC_POLICIES = ('rebase-on-base-change', 'none')
# The three hashed fields (AC 9.4) and the three kept but not hashed.
DIRECTIVE_FIELDS = ('branch', 'merge_policy', 'uat_policy')
DIRECTIVE_EXTRA = ('base', 'sync_policy', 'schema_version')
# The directive's own branch rule (branch-directive-check.sh,
# BRANCH_NAME_RE, no `..`, no trailing `/`).
_DIRECTIVE_BRANCH = re.compile(r'[a-z0-9][a-z0-9._/-]{0,98}\Z')
_SCHEMA_VERSION = re.compile(r'[0-9]{1,9}\Z')
_FETCH_LINE = re.compile(r'(DIRECTIVE_[A-Z0-9_]+)=([\x21-\x7e]{0,255})\Z')
_FETCH_KEYS = {
    'DIRECTIVE_FETCH': 'state', 'DIRECTIVE_EPIC': 'epic',
    'DIRECTIVE_BRANCH': 'branch', 'DIRECTIVE_MERGE_POLICY': 'merge_policy',
    'DIRECTIVE_UAT_POLICY': 'uat_policy', 'DIRECTIVE_BASE': 'base',
    'DIRECTIVE_SYNC_POLICY': 'sync_policy',
    'DIRECTIVE_SCHEMA_VERSION': 'schema_version',
    # Slice 6b: sha256 of a malformed block's text (`fetch_hash` of the
    # `directive-malformed` note); empty for every other state.
    'DIRECTIVE_BLOCK_SHA256': 'block_sha256'}


def directive_check_secs(environ=None):
    """FLEET_DIRECTIVE_CHECK_SECS: how old an epic's last check may be
    before a boundary fetches again (default 300, at least 30)."""
    env = os.environ if environ is None else environ
    raw = str(env.get('FLEET_DIRECTIVE_CHECK_SECS', '') or '').strip()
    # ASCII digits only: `str.isdigit` is true for `²`, which `int` refuses,
    # and a bad value must never stop the Recorder (review 6A-2).
    if not (raw.isascii() and raw.isdigit()):
        return DIRECTIVE_CHECK_SECS
    try:
        return max(DIRECTIVE_CHECK_MIN, min(int(raw), 86400))
    except ValueError:
        return DIRECTIVE_CHECK_SECS


def _directive_branch_ok(value):
    return (isinstance(value, str) and _DIRECTIVE_BRANCH.match(value)
            is not None and '..' not in value and not value.endswith('/'))


def directive_fields_ok(present, fields):
    """The three hashed fields as fleetd keeps them. A present directive
    has a valid branch and both policies; an absent one (the parent carries
    no block) has an empty branch and merge policy and the default UAT
    policy (an absent field equals its default)."""
    if not (isinstance(fields, dict) and set(fields) == set(DIRECTIVE_FIELDS)
            and isinstance(present, bool)):
        return False
    if not present:
        return fields == {'branch': '', 'merge_policy': '',
                          'uat_policy': UAT_POLICY_DEFAULT}
    return (_directive_branch_ok(fields['branch'])
            and fields['merge_policy'] in MERGE_POLICIES
            and fields['uat_policy'] in UAT_POLICIES)


def directive_extra_ok(extra):
    if not (isinstance(extra, dict) and set(extra) <= set(DIRECTIVE_EXTRA)):
        return False
    return all(isinstance(v, str) and (
        v == '' or (k == 'base' and _directive_branch_ok(v))
        or (k == 'sync_policy' and v in SYNC_POLICIES)
        or (k == 'schema_version' and _SCHEMA_VERSION.match(v)))
        for k, v in extra.items())


def directive_hash(present, fields):
    """sha256 (hex) of the hashed fields: `present` and the three of AC
    9.4, as canonical JSON. `Base`, `Sync Policy` and `Schema-Version` are
    not in it (design D8)."""
    text = json.dumps({'present': bool(present),
                       **{k: fields.get(k, '') for k in DIRECTIVE_FIELDS}},
                      sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


def parse_directive(text):
    """`directive-fetch.sh`'s output read as data: `NAME=value` lines, only
    the known names, each value one printable word. Returns a dict with
    `state` (one of FETCH_STATES), `epic` ('' when none), and for `ok` and
    `absent` also `present`, `fields`, `extra` and `sha256`. Anything that
    does not read cleanly is `failed`; a field that fails its rule makes an
    `ok` answer `malformed`. Never raises."""
    failed = {'state': FETCH_FAILED, 'epic': ''}
    if not isinstance(text, str) or len(text) > 8192:
        return failed
    found = {}
    # '\n' only: `splitlines` would also split on characters the script
    # never prints (a form feed, U+2028), and such a line is no line.
    for line in text.split('\n'):
        m = _FETCH_LINE.match(line)
        if m is None or m.group(1) not in _FETCH_KEYS:
            continue
        found.setdefault(_FETCH_KEYS[m.group(1)], m.group(2))
    state = found.get('state')
    if state not in FETCH_STATES:
        return failed
    epic = found.get('epic', '')
    if epic and not _TICKET.match(epic):
        return failed
    if state in (FETCH_OK, FETCH_ABSENT, FETCH_MALFORMED) and not epic:
        return failed
    out = {'state': state, 'epic': epic if state in (
        FETCH_OK, FETCH_ABSENT, FETCH_MALFORMED) else ''}
    if state == FETCH_MALFORMED:
        # One `directive-malformed` note per fetched version (decision
        # 3.3): the block's hash, '' from a script that prints none.
        block = found.get('block_sha256', '')
        out['fetch_hash'] = block if _HEX64.match(block) else ''
    if state == FETCH_ABSENT:
        fields = {'branch': '', 'merge_policy': '',
                  'uat_policy': UAT_POLICY_DEFAULT}
        out.update(present=False, fields=fields, extra={},
                   sha256=directive_hash(False, fields))
    elif state == FETCH_OK:
        fields = {k: found.get(k, '') for k in DIRECTIVE_FIELDS}
        extra = {k: found.get(k, '') for k in DIRECTIVE_EXTRA}
        if not (directive_fields_ok(True, fields)
                and directive_extra_ok(extra)):
            return {'state': FETCH_MALFORMED, 'epic': epic,
                    'fetch_hash': ''}
        out.update(present=True, fields=fields, extra=extra,
                   sha256=directive_hash(True, fields))
    return out


def read_directive(tid, timeout=DIRECTIVE_TIMEOUT):
    """fleetd's fetch of `tid`'s parent epic and its Branch Directive:
    ticket-auto-pipeline's `lib/directive-fetch.sh <tid>` through the
    `directive-fetch` helper row (tracker group; an argument list, no
    shell), its output read by `parse_directive`, never sourced. Returns
    the parsed dict, or None when the script is missing, times out or
    exits non-zero. Never raises."""
    if not (isinstance(tid, str) and _TICKET.match(tid)):
        return None
    try:
        from . import helper as _helper
    except ImportError:  # run as a plain script
        from fleetd import helper as _helper
    try:
        script = Path(_helper.script_lib_dir()) / DIRECTIVE_SCRIPT
        if not script.is_file():
            return None
        proc = _helper.run_helper(
            'directive-fetch',  # == DIRECTIVE_HELPER; for the table test
            ['bash', str(script), tid], stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=timeout)
    except (subprocess.TimeoutExpired, OSError, ValueError, TypeError):
        return None
    if proc.returncode != 0:
        return None
    return parse_directive(proc.stdout or '')


def directive_ext_ok(ext):
    """An `epic-directive` note (slice 6a): one epic's directive as a
    fetch for `ticket` found it, at the epic's first sight or when it
    differs from the epic's latest record (`previous`, that record's
    hash)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('epic', 'ticket', 'generation', 'present',
                                   'fields', 'extra', 'sha256', 'source'),
                             ('previous', 'compared', 'manifest'))
            # Slice 6b: a first sight compared with the epic manifest says
            # how (`directive_change_kind(manifest, fetch)`); a 6a-era first
            # sight has no `compared` and is never taken as effective.
            and ('compared' not in ext or (
                ext['source'] == DIRECTIVE_FIRST
                and ext['compared'] in DIRECTIVE_KINDS))
            # Review of 6b-D (D-S2): a compare made while fleetd could not
            # read the epic manifest names why (`MANIFEST_*` other than
            # ok); its record is then `unverified` until a person confirms.
            and ('manifest' not in ext or (
                'compared' in ext
                and ext['manifest'] in MANIFEST_NOT_READ))
            and isinstance(ext['epic'], str)
            and _TICKET.match(ext['epic']) is not None
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and _int_ok(ext['generation'], True)
            and directive_fields_ok(ext['present'], ext['fields'])
            and directive_extra_ok(ext['extra'])
            and isinstance(ext['sha256'], str)
            and ext['sha256'] == directive_hash(ext['present'],
                                                ext['fields'])
            and ext['source'] in DIRECTIVE_SOURCES
            and (ext['source'] == DIRECTIVE_CHANGED) == ('previous' in ext)
            and ('previous' not in ext or (
                isinstance(ext['previous'], str)
                and _HEX64.match(ext['previous']) is not None)))


# ── The directive model (slice 6b, design revision 13) ──────────────────────

# `directive_change_kind`: how a directive compares with the epic's
# effective record (plan-6b 3.1).
KIND_SAME = 'same'
KIND_TIGHTEN = 'tighten'
KIND_LOOSEN = 'loosen'
DIRECTIVE_KINDS = (KIND_SAME, KIND_TIGHTEN, KIND_LOOSEN)
# Strictness, higher is stricter. Any non-empty Merge Policy blocks a
# child's pipeline merge (`merge_blocked_reason`), so empty is the loosest;
# `manual` is stricter than `on-all-children-done` (D8). An absent UAT
# Policy is the default `per-ticket`, stricter than `epic`.
_MERGE_RANK = {'': 0, 'on-all-children-done': 1, 'manual': 2}
_UAT_RANK = {'epic': 0, UAT_POLICY_DEFAULT: 1}
# How a `directive-effective` note made its record the effective one: the
# epic manifest at first sight (the fetch was looser), a tightening fetch,
# or a person's confirm of a change episode.
HOW_MANIFEST = 'manifest'
HOW_TIGHTENED = 'tightened'
HOW_CONFIRMED = 'confirmed'
DIRECTIVE_HOWS = (HOW_MANIFEST, HOW_TIGHTENED, HOW_CONFIRMED)
# Children listed in one `directive-hold` note (the count says the rest).
DIRECTIVE_HOLD_TICKETS_MAX = 50
# Change episodes per epic whose `directive-hold` note is remembered.
DIRECTIVE_HELD_KEPT = 8
# The control-side read of an epic manifest (decision 3.2).
EPIC_MANIFEST_LIMIT = 64 * 1024
MANIFEST_OK = 'ok'
MANIFEST_MISSING = 'missing'
MANIFEST_UNREADABLE = 'unreadable'
MANIFEST_INVALID = 'invalid'
MANIFEST_NOT_READ = (MANIFEST_MISSING, MANIFEST_UNREADABLE, MANIFEST_INVALID)
# manifest-read.sh's `_MANIFEST_ID_RE`: the epic's folder name.
_MANIFEST_ID = re.compile(r'_?[A-Za-z0-9][-A-Za-z0-9]{0,63}\Z')
# Slice 6b-B1: the change episode's request (decision 3.9), the hold's
# episode before its note has a seq (a faulted ledger, P5), and the
# per-epic notices (decision 3.6).
DIRECTIVE_REQUEST_TYPE = 'directive-change'
DIRECTIVE_REQUEST_SCHEME = 'directive-v1'
DIRECTIVE_REQUEST_QUESTION = 'confirm-directive'
DIRECTIVE_REQUEST_OPTIONS = ('confirm', 'reject')
DIRECTIVE_REQUEST_TTL = 30 * 86400
DIRECTIVE_EPISODE_UNRECORDED = 'unrecorded'
DIRECTIVE_NOTICES_PER_HOUR = 6
DIRECTIVE_REMIND_SECS = 86400
DIRECTIVE_REMINDERS = 7
DIRECTIVE_NOTICE_TICKETS = 10
# Epics listed by `GET /health` `control_facts.directive` (slice 6b-B2);
# the rest are counted.
DIRECTIVE_HEALTH_MAX = 20


def absent_directive():
    """The record of an epic with no Branch Directive (every field its
    default)."""
    fields = {'branch': '', 'merge_policy': '',
              'uat_policy': UAT_POLICY_DEFAULT}
    return {'present': False, 'fields': fields, 'extra': {},
            'sha256': directive_hash(False, fields)}


def _directive_view(record):
    """(present, branch, merge policy, UAT policy) of a record, an absent
    UAT policy read as its default; None for a record of the wrong shape."""
    if not isinstance(record, dict):
        return None
    fields = record.get('fields')
    present = record.get('present')
    if not (isinstance(fields, dict) and isinstance(present, bool)):
        return None
    values = [fields.get(k, '') for k in DIRECTIVE_FIELDS]
    if not all(isinstance(v, str) for v in values):
        return None
    branch, merge, uat = values
    return (present, branch, merge, uat or UAT_POLICY_DEFAULT)


def directive_change_kind(old, new):
    """How directive record `new` compares with `old` (plan-6b 3.1):
    `same` (equal fields), `tighten` (stricter, nothing looser) or
    `loosen`. A change whose fields include one loosening is a loosening;
    any change of Branch (empty included, so a directive added or removed)
    is a loosening; a Merge Policy to empty is a loosening and from empty a
    tightening; `manual` to `on-all-children-done` loosens, the reverse
    tightens; UAT Policy `per-ticket` to `epic` loosens, the reverse
    tightens. An absent field equals its default; a value outside the
    table, or a record of the wrong shape, makes the change a loosening."""
    a, b = _directive_view(old), _directive_view(new)
    if a is None or b is None:
        return KIND_LOOSEN
    if a == b:
        return KIND_SAME
    if a[0] != b[0] or a[1] != b[1]:
        return KIND_LOOSEN
    tighter = False
    for x, y, rank in ((a[2], b[2], _MERGE_RANK), (a[3], b[3], _UAT_RANK)):
        if x == y:
            continue
        if x not in rank or y not in rank or rank[y] < rank[x]:
            return KIND_LOOSEN
        tighter = True
    return KIND_TIGHTEN if tighter else KIND_SAME


def epic_manifest_path(repos_root, epic):
    """`$REPOS_ROOT/.ticket-auto/initiatives/<epic>/epic/manifest.json`
    (manifest-read.sh), or None for an id that cannot name that folder."""
    if not (isinstance(repos_root, str) and repos_root
            and isinstance(epic, str) and _TICKET.match(epic)
            and _MANIFEST_ID.match(epic)):
        return None
    return (Path(repos_root) / '.ticket-auto' / 'initiatives' / epic / 'epic'
            / 'manifest.json')


def read_epic_manifest(repos_root, epic):
    """The epic manifest's directive, read on the control side (decision
    3.2): `(record, status)`. The fields `branch`, `merge_policy` and
    `uat_policy` (empty UAT policy: the default) through the hardened
    reader (regular file, no link at the name, `EPIC_MANIFEST_LIMIT`),
    checked with `directive_fields_ok`. A missing, unreadable or invalid
    manifest reads as no directive (`absent_directive()`), which is what
    the flag-off path falls back to; `status` (MANIFEST_*) says which.
    Never raises.

    Worker-writable content: a worker that edits the manifest before
    fleetd's first fetch makes the compare accept a looser tracker value,
    never looser than the flag-off path, which reads the same file."""
    absent = absent_directive()
    path = epic_manifest_path(repos_root, epic)
    if path is None:
        return absent, MANIFEST_MISSING
    try:
        res = wf.read_json_path(str(path), limit=EPIC_MANIFEST_LIMIT)
    except Exception:  # noqa: BLE001
        return absent, MANIFEST_UNREADABLE
    if not res.ok:
        return absent, (MANIFEST_MISSING if res.reason == wf.ABSENT
                        else MANIFEST_UNREADABLE)
    data = res.data
    values = {}
    for key in DIRECTIVE_FIELDS:
        value = data.get(key)
        if value is None:
            value = ''
        if not isinstance(value, str):
            return absent, MANIFEST_INVALID
        values[key] = value
    if not values['uat_policy']:
        values['uat_policy'] = UAT_POLICY_DEFAULT
    if not values['branch'] and not values['merge_policy'] and (
            values['uat_policy'] == UAT_POLICY_DEFAULT):
        return absent, MANIFEST_OK
    if not directive_fields_ok(True, values):
        return absent, MANIFEST_INVALID
    return ({'present': True, 'fields': values, 'extra': {},
             'sha256': directive_hash(True, values)}, MANIFEST_OK)


def _directive_words(record):
    """`Branch b, Merge Policy m, UAT Policy u` of a checked record: the
    validated words only ('none' for an empty field)."""
    view = _directive_view(record)
    if view is None:
        return 'unknown'
    _present, branch, merge, uat = view
    return (f'Branch {branch or "none"}, Merge Policy {merge or "none"}, '
            f'UAT Policy {uat}')


def directive_decide(epic, managed):
    """How a person decides on a directive change, as the rest of a
    sentence that starts with "A person"."""
    if managed:
        return (f'decides in the dashboard: open {epic} there, then '
                f'Decisions')
    return (f'confirms in their own terminal: bash '
            f'<fleet-controller>/bin/fleet-directive-confirm.sh {epic}')


def _directive_hold_text(epic, old, new, tids, managed=False):
    """The notice of a hold (decision 3.6): one per epic and episode."""
    shown = ', '.join(tids[:DIRECTIVE_NOTICE_TICKETS])
    more = len(tids) - DIRECTIVE_NOTICE_TICKETS
    if more > 0:
        shown += f' and {more} more'
    added = ''
    if isinstance(old, dict) and isinstance(new, dict) and (
            not old.get('present') and new.get('present')):
        added = (' A directive added to an epic after its children were '
                 'seen holds them too.')
    return (f'DIRECTIVE_CHANGED: epic {epic}\'s Branch Directive changed '
            f'({_directive_words(old)} to {_directive_words(new)}), which '
            f'loosens it. {len(tids)} child tickets are held: {shown}. A '
            f'person {directive_decide(epic, managed)}. Or '
            f'put the directive back in the tracker.{added}')


def _record_of(ext):
    return {'present': ext['present'], 'fields': dict(ext['fields']),
            'extra': dict(ext['extra']), 'sha256': ext['sha256']}


def directive_effective_ext_ok(ext):
    """A `directive-effective` note (slice 6b): the epic's effective
    record from now on, and how (`DIRECTIVE_HOWS`). `confirmed` carries
    the change episode it confirms and the person's decision seq; the other
    two carry neither. `previous`: the earlier effective record's hash."""
    if not (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('epic', 'present', 'fields', 'extra',
                                   'sha256', 'how'),
                             ('ticket', 'generation', 'episode',
                              'decision_seq', 'previous'))):
        return False
    confirmed = ext['how'] == HOW_CONFIRMED
    return (isinstance(ext['epic'], str)
            and _TICKET.match(ext['epic']) is not None
            and directive_fields_ok(ext['present'], ext['fields'])
            and directive_extra_ok(ext['extra'])
            and isinstance(ext['sha256'], str)
            and ext['sha256'] == directive_hash(ext['present'],
                                                ext['fields'])
            and ext['how'] in DIRECTIVE_HOWS
            and ('episode' in ext) == confirmed
            and ('decision_seq' in ext) == confirmed
            and (not confirmed or (_int_ok(ext['episode'])
                                   and _int_ok(ext['decision_seq'])))
            and ('ticket' not in ext or (
                isinstance(ext['ticket'], str)
                and _TICKET.match(ext['ticket']) is not None))
            and ('generation' not in ext
                 or _int_ok(ext['generation'], True))
            and ('previous' not in ext or (
                isinstance(ext['previous'], str)
                and _HEX64.match(ext['previous']) is not None)))


def directive_hold_ext_ok(ext):
    """A `directive-hold` note (slice 6b): one per epic and change episode
    (not per child). `to`: the pending record's hash; `tickets`: at most
    `DIRECTIVE_HOLD_TICKETS_MAX` held children; `count`: all of them."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('epic', 'episode', 'to', 'tickets',
                                   'count'))
            and isinstance(ext['epic'], str)
            and _TICKET.match(ext['epic']) is not None
            and _int_ok(ext['episode'])
            and isinstance(ext['to'], str)
            and _HEX64.match(ext['to']) is not None
            and isinstance(ext['tickets'], list)
            and len(ext['tickets']) <= DIRECTIVE_HOLD_TICKETS_MAX
            and all(isinstance(t, str) and _TICKET.match(t) is not None
                    for t in ext['tickets'])
            and len(set(ext['tickets'])) == len(ext['tickets'])
            and _int_ok(ext['count'])
            and ext['count'] >= len(ext['tickets']))


# `_parent_changed`'s `running` for a ticket that is not active but whose
# run has not ended (review of follow-up FU-N3).
RUN_UNFINISHED = 'unfinished'


def _precheck_running(facts):
    """`_parent_changed`'s `running` for a precheck's fetch: False when the
    ticket has no unfinished run (no facts, or its epoch's `done` is
    recorded), else RUN_UNFINISHED (a held ticket, say)."""
    if facts is None or facts.terminal_gen is not None:
        return False
    return RUN_UNFINISHED


def directive_hold_told_ext_ok(ext):
    """A `directive-hold-told` note (slice 6b follow-up review, FU-N1):
    the start or "still held" notice of the epic's change episode was
    queued. A restart that finds it sends no "still held" notice."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('epic', 'episode'))
            and isinstance(ext['epic'], str)
            and _TICKET.match(ext['epic']) is not None
            and _int_ok(ext['episode']))


def directive_malformed_ext_ok(ext):
    """A `directive-malformed` note (slice 6b, owner decision 2): the
    epic's directive did not read after a good one; the last good fields
    stand. `fetch_hash`: sha256 of the raw block lines the fetch printed,
    '' when it printed none."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('epic', 'ticket', 'fetch_hash',
                                   'generation'))
            and isinstance(ext['epic'], str)
            and _TICKET.match(ext['epic']) is not None
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and isinstance(ext['fetch_hash'], str)
            and (ext['fetch_hash'] == ''
                 or _HEX64.match(ext['fetch_hash']) is not None)
            and _int_ok(ext['generation'], True))


def directive_parent_ext_ok(ext):
    """A `directive-parent-changed` note (slice 6b, owner decision 3): the
    ticket's fetch named another epic (`to_epic`) or none ('': the parent
    was lost). Recorded only: the ticket keeps its old epic's link and
    values. `to_epic` equal to `from_epic` (round R3, R3-M1): the fetch
    names the link's epic again, so no move stands."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'from_epic', 'to_epic',
                                   'generation'))
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and isinstance(ext['from_epic'], str)
            and _TICKET.match(ext['from_epic']) is not None
            and isinstance(ext['to_epic'], str)
            and (ext['to_epic'] == ''
                 or _TICKET.match(ext['to_epic']) is not None)
            and _int_ok(ext['generation'], True))


def directive_parent_of(facts):
    """The ticket's parent as fleetd knows it (round R, R-S1): the epic its
    latest fetch named when that is not the link's ('' for no parent),
    else the link's epic ('' with no link)."""
    if facts is None:
        return ''
    if isinstance(facts.directive_parent, str):
        return facts.directive_parent
    link = facts.directive
    epic = link.get('epic') if isinstance(link, dict) else ''
    return epic if isinstance(epic, str) else ''


def directive_parent_ok(facts):
    """Whether a confirm of the ticket's linked epic counts for it (round
    R, R-S1): its parent is that epic, or it has none (lost). The bash
    twin is `_branch_cf_confirmed` (branch-resolve.sh), fleetd's merge
    twin `orchestration._control_directive_merge`."""
    link = facts.directive if facts is not None else None
    epic = link.get('epic') if isinstance(link, dict) else None
    parent = directive_parent_of(facts)
    return parent == '' or (isinstance(epic, str) and parent == epic)


def new_directive_entry(record, seq=None):
    """One epic's directive state (slice 6b):

        first      the first record seen (slice 6a)
        latest     the last fetched record, `latest_seq` the seq of its note
        effective  the record that decides, or None (a 6a-era first sight
                   not yet compared with the manifest, or a looser first
                   sight whose manifest note is not in yet)
        how        what made it effective: `first-sight`, or `DIRECTIVE_HOWS`
        confirmed  True when a person's confirm made it effective, kept
                   across a later tightening (review of 6b-D, D-S3: a
                   tightening is never looser than what was confirmed)
        manifest_unread  True when the first-sight compare was made with
                   no readable epic manifest (review of 6b-D, D-S2): the
                   effective record is then `unverified` until a confirm
        pending    {'record', 'episode_seq'} while `latest` is looser than
                   `effective` (a change episode, opened by the note at
                   `episode_seq`), else None
        held       the episodes with a `directive-hold` note (last few)
        told       the episodes with a `directive-hold-told` note (last
                   few): their start or "still held" notice was queued
        malformed  the `fetch_hash` of the last `directive-malformed` note
        seen_seq   the seq of the epic's last directive note
    """
    return {'first': record, 'latest': record,
            'latest_seq': seq if _int_ok(seq) else None,
            'effective': None, 'how': None, 'confirmed': False,
            'manifest_unread': False,
            'pending': None, 'held': [], 'told': [], 'malformed': None,
            'seen_seq': seq if _int_ok(seq) else -1}


def _directive_fill(entry):
    """An entry made by slice 6a's recorder (`first`, `latest` only) with
    every slice 6b key."""
    for key, value in new_directive_entry(entry.get('latest')).items():
        if key not in entry:
            entry[key] = value if not isinstance(value, list) else []
    return entry


def directive_recompute(entry):
    """`pending` from `effective` and `latest`: the latest record while it
    is looser than the effective one. A pending record that is still the
    same keeps its episode; another one opens a new episode at the seq of
    the note that set `latest` (decision 3.9: it supersedes the old one).
    Equal or stricter: no pending (a put-back ends the episode)."""
    eff, latest = entry.get('effective'), entry.get('latest')
    if (eff is None or latest is None
            or directive_change_kind(eff, latest) != KIND_LOOSEN):
        entry['pending'] = None
        return
    pending = entry.get('pending')
    if pending is not None and (pending['record']['sha256']
                                == latest['sha256']):
        return
    entry['pending'] = {'record': latest,
                        'episode_seq': entry.get('latest_seq')}


def directive_tomb(tombs, epic, entry):
    """Keep a dropped epic's entry as a tombstone (review of 6b-B1,
    B1-M4), at most DIRECTIVE_TOMBS_MAX, the oldest dropped first. Only an
    entry with an effective record is kept: one without was never judged."""
    if tombs is None or entry is None or entry.get('effective') is None:
        return
    tombs.pop(epic, None)
    tombs[epic] = entry
    while len(tombs) > DIRECTIVE_TOMBS_MAX:
        tombs.pop(next(iter(tombs)))


def _directive_evict(entries, limit, tombs=None):
    """Make room for one more epic while rebuilding: drop the epic with
    no pending episode whose last note is oldest (kept as a tombstone in
    `tombs`). False when every epic kept has a pending episode (nothing can
    be dropped)."""
    if len(entries) < limit:
        return True
    idle = [(e.get('seen_seq', -1), epic) for epic, e in entries.items()
            if e.get('pending') is None]
    if not idle:
        return False
    epic = min(idle)[1]
    directive_tomb(tombs, epic, entries.pop(epic))
    return True


def directive_apply(entries, topic, ext, seq=None, limit=None, tombs=None):
    """Apply one checked directive note to `entries` (epic -> entry,
    `new_directive_entry`), the one rule for `FactsIndex` and the confirm
    command. Returns 'applied', 'ignored' or 'over' (a new epic past
    `limit` with nothing to drop).

    - `epic-directive` `first-sight`: a new epic's first record. With
      `compared` other than `loosen` it is the effective record; with
      `loosen` the `directive-effective` (`manifest`) note that follows
      makes the manifest effective, and the fetch is pending. Without
      `compared` (a 6a-era note, never compared with the manifest) no
      record is effective (`unverified`). On an epic that has no effective
      record yet, a compared first sight is the comparison 6b makes later.
    - `epic-directive` `changed`: moves `latest`; ignored for an epic
      with no first record (review 6A-1).
    - `directive-effective`: the effective record; `confirmed` for `how:
      confirmed`.
    - `directive-hold`, `directive-hold-told`, `directive-malformed`:
      remembered for one note per episode and per fetched version.
    Each recomputes `pending`. `limit`: DIRECTIVE_EPICS_LIMIT when None.

    Review of 6b-B1: an epic dropped from `entries` whose tombstone is in
    `tombs` (epic -> entry) comes back from it before the note applies, so
    it is never judged as new (B1-M4); a `directive-effective` `manifest`
    note on an entry that has an effective record already is ignored (a
    manifest is only ever the first record, B1-M3)."""
    if limit is None:
        limit = DIRECTIVE_EPICS_LIMIT
    epic = ext.get('epic') if isinstance(ext, dict) else None
    if not isinstance(epic, str):
        return 'ignored'
    entry = entries.get(epic)
    if entry is None and tombs and epic in tombs:
        if not _directive_evict(entries, limit, tombs):
            return 'over'
        entry = entries[epic] = tombs.pop(epic)
    if entry is not None:
        _directive_fill(entry)
    if topic == TOPIC_DIRECTIVE:
        record = _record_of(ext)
        compared = ext.get('compared')
        if entry is None and ext['source'] != DIRECTIVE_FIRST:
            # A `changed` note with no first record is no first record
            # (review 6A-1).
            return 'ignored'
        if entry is None:
            if not _directive_evict(entries, limit, tombs):
                return 'over'
            entry = entries[epic] = new_directive_entry(record, seq)
            if compared is not None:
                entry['manifest_unread'] = 'manifest' in ext
            if compared in (KIND_SAME, KIND_TIGHTEN):
                entry.update(effective=record, how=DIRECTIVE_FIRST,
                             confirmed=False)
        elif ext['source'] == DIRECTIVE_CHANGED:
            entry['latest'] = record
            entry['latest_seq'] = seq if _int_ok(seq) else None
        elif compared is not None and entry['effective'] is None:
            entry['latest'] = record
            entry['latest_seq'] = seq if _int_ok(seq) else None
            entry['manifest_unread'] = 'manifest' in ext
            if compared in (KIND_SAME, KIND_TIGHTEN):
                entry.update(effective=record, how=DIRECTIVE_FIRST,
                             confirmed=False)
        else:
            return 'ignored'
    elif topic == TOPIC_DIRECTIVE_EFFECTIVE:
        record = _record_of(ext)
        if (ext['how'] == HOW_MANIFEST and entry is not None
                and entry.get('effective') is not None):
            # A manifest note is the first record only: one written from a
            # comparison made before the ledger was read (review of 6b-B1,
            # B1-M3) never replaces a real effective record.
            return 'ignored'
        if entry is None:
            if not _directive_evict(entries, limit, tombs):
                return 'over'
            entry = entries[epic] = new_directive_entry(record, seq)
        confirmed = ext['how'] == HOW_CONFIRMED
        if (ext['how'] == HOW_TIGHTENED and entry.get('confirmed')
                and entry.get('effective') is not None
                and directive_change_kind(entry['effective'], record)
                != KIND_LOOSEN):
            # Review of 6b-D (D-S3): a tightening of a confirmed record
            # stays confirmed. It is no looser than what the person
            # confirmed in any field, so a confirmed UAT `epic` is not
            # undone by a stricter Merge Policy.
            confirmed = True
        entry.update(effective=record, how=ext['how'], confirmed=confirmed)
        if ext['how'] == HOW_CONFIRMED:
            entry['manifest_unread'] = False
    elif topic == TOPIC_DIRECTIVE_HOLD:
        if entry is None:
            return 'ignored'
        if ext['episode'] not in entry['held']:
            entry['held'] = (entry['held']
                             + [ext['episode']])[-DIRECTIVE_HELD_KEPT:]
        return 'applied'
    elif topic == TOPIC_DIRECTIVE_HOLD_TOLD:
        # The rebuild relies on the hold note preceding this one in the
        # ledger: `directive_held` reads `told` only for an episode `held`.
        if entry is None:
            return 'ignored'
        if ext['episode'] not in entry['told']:
            entry['told'] = (entry['told']
                             + [ext['episode']])[-DIRECTIVE_HELD_KEPT:]
        return 'applied'
    elif topic == TOPIC_DIRECTIVE_MALFORMED:
        if entry is None:
            return 'ignored'
        entry['malformed'] = ext['fetch_hash']
        return 'applied'
    else:
        return 'ignored'
    if _int_ok(seq):
        entry['seen_seq'] = max(entry.get('seen_seq', -1), seq)
    directive_recompute(entry)
    return 'applied'


def directive_entry_from_records(records, epic):
    """One epic's directive entry rebuilt from ledger records by the rule
    `FactsIndex` uses (`directive_apply`), or None when no note names the
    epic. Slice 6b-C: what the confirm command reads (plan-6b 3.5 step 3).
    Only notes of `epic` that pass their ext check are applied, in seq
    order. Also returns nothing for a bad epic id."""
    if not isinstance(epic, str) or not _TICKET.match(epic):
        return None
    entries = {}
    for record in records:
        if not isinstance(record, dict) or record.get('kind') != 'note':
            continue
        topic = record.get('topic')
        ext = record.get('ext')
        if (topic not in DIRECTIVE_TOPICS or not isinstance(ext, dict)
                or ext.get('epic') != epic):
            continue
        check = (directive_ext_ok if topic == TOPIC_DIRECTIVE
                 else NOTE_CHECKS.get(topic))
        if check is None or not check(ext):
            continue
        directive_apply(entries, topic, ext, record.get('seq'))
    entry = entries.get(epic)
    return _directive_fill(entry) if entry is not None else None


def directive_field_marks(old, new):
    """{field: kind} of each hashed field of `new` against `old` with
    only that field changed (`directive_change_kind`): what the confirm
    command marks as `loosens` (plan-6b 3.5 step 4)."""
    marks = {}
    old_view, new_view = _directive_view(old), _directive_view(new)
    if old_view is None or new_view is None:
        return {name: KIND_LOOSEN for name in DIRECTIVE_FIELDS}
    for name in DIRECTIVE_FIELDS:
        mixed = {'present': old['present'], 'fields': dict(old['fields'])}
        mixed['fields'][name] = new['fields'].get(name, '')
        if name == 'branch':
            mixed['present'] = new['present']
        marks[name] = directive_change_kind(old, mixed)
    return marks


# ── Whose approval a ticket needs ───────────────────────────────────────────

def open_human_for_need(complexity, autonomy, count):
    """The count to hand to `approval_need`, as `_gate_open_human_for_need`
    gives it: an unreadable count (None) is `unreadable` (a person) for a
    complex ticket in auto mode, else 0."""
    if isinstance(count, int) and not isinstance(count, bool) and count >= 0:
        return count
    return 'unreadable' if (complexity == 'complex'
                            and autonomy == 'auto') else 0


def approval_need(complexity, autonomy, open_human=0):
    """`policy` or `human`: the port of `_gate_approval_need`
    (`ticket-auto-pipeline/lib/gate-check.sh`), held equal by the case
    table `fleetd/tests/fixtures/approval-need.tsv`, which a test runs
    against both. A count that is not a plain integer reads as 1."""
    if open_human is None or open_human == '':
        count = 0  # bash: `${3:-0}`
    elif isinstance(open_human, bool):
        count = 1
    elif isinstance(open_human, int):
        count = open_human if open_human >= 0 else 1
    else:
        text = str(open_human)
        count = int(text) if re.fullmatch(r'[0-9]+', text) else 1
    if count != 0:
        return HUMAN
    if autonomy == 'auto' and complexity in CLASSES:
        return POLICY
    if autonomy == 'semi-auto' and complexity == 'simple':
        return POLICY
    return HUMAN


# ── Questions ───────────────────────────────────────────────────────────────
#
# `get_open_needs_human_count` (notes-parse.sh) in Python, plus the two
# answered shapes and the normalised text (design D3, "Reading bullets").
# An `[agent-assumed]` item is a question like a `[needs-human]` one
# (agent-assumed-questions D8): control never leaves out an assumption the
# agent wrote, so with control facts on it holds until a person releases it.

_FENCE = re.compile(rb'[ ]*(```|~~~)')
_HEADING = re.compile(rb'##[ \t]')
_HEADING_TEXT = re.compile(rb'open questions([^a-z].*)?\Z', re.DOTALL)
_OPEN_LINE = re.compile(
    rb'[ \t]*([-*+]|[0-9]+[.)])[ \t]+(\[[ \t]\][ \t]+)?'
    rb'(\*\*[^*]*\*\*[ \t]*)?(\*\*)?\[(?:needs-human|agent-assumed)\]')
_BULLET = re.compile(rb'([ \t]*(?:[-*+]|[0-9]+[.)])[ \t]+)(.*)\Z', re.DOTALL)
_BOX = re.compile(rb'(\[[ \t]\][ \t]+)?(.*)\Z', re.DOTALL)
_MARKER_TEXT = re.compile(r'^[ \t]*(?:[-*+]|[0-9]+[.)])[ \t]+')
_BOX_TEXT = re.compile(r'^\[[ \txX]\][ \t]*')
_TAG_TEXT = re.compile(r'\[(?:needs-human|agent-assumed)\]', re.IGNORECASE)


def question_lines(data):
    """The lines of every `## Open Questions` section, as bytes, by the
    counter's own section and fence rules."""
    if isinstance(data, str):
        data = data.encode('utf-8', 'replace')
    fence = inside = False
    found = []
    for line in data.split(b'\n'):
        if _FENCE.match(line):
            fence = not fence
            continue
        if fence:
            continue
        if _HEADING.match(line):
            heading = re.sub(rb'^##[ \t]+', b'', line.lower())
            heading = re.sub(rb'[ \t:]+\Z', b'', heading)
            inside = bool(_HEADING_TEXT.match(heading))
            continue
        if inside:
            found.append(line)
    return found


def question_state(line):
    """`open`, `answered` or `none` for one line of the section."""
    low = line.lower()
    if _OPEN_LINE.match(low):
        return OPEN
    bullet = _BULLET.match(low)
    if not bullet:
        return NONE
    head, rest = bullet.groups()
    rest = re.sub(rb'\A\[x\]', b'[ ]', rest)
    box, tail = _BOX.match(rest).groups()
    if tail.startswith(b'~~'):
        tail = tail[2:]
    if _OPEN_LINE.match(head + (box or b'') + tail):
        return ANSWERED
    return NONE


def normalise_question(line):
    """The text a question key is made of: no list marker, checkbox,
    strike or bold marks and no tag; white space collapsed; case kept."""
    return _question_text(line)[:QUESTION_TEXT_LIMIT]


def _question_text(line):
    if isinstance(line, bytes):
        line = line.decode('utf-8', 'replace')
    text = _MARKER_TEXT.sub('', line)
    text = text.replace('~~', '').replace('**', '').lstrip(' \t')
    text = _BOX_TEXT.sub('', text)
    text = _TAG_TEXT.sub('', text)
    return ' '.join(text.split())


def exact_question(line, place):
    """`normalise_question` for a managed deployment, where an answer holds
    for exactly one question. What the text alone does not tell apart gets a
    short hash: of the whole text when it is cut, and of `place` (bytes that
    say where it stands) when there is none."""
    text = _question_text(line).encode('utf-8', 'replace').decode('utf-8')
    if text and len(text) <= QUESTION_TEXT_LIMIT:
        return text
    mark = hashlib.sha256(text.encode('utf-8', 'replace') if text
                          else place).hexdigest()[:KEY_PREFIX]
    return (f'{text[:QUESTION_TEXT_LIMIT - 20]}... ({mark})' if text
            else f'{EMPTY_QUESTION} ({mark})')


def read_questions(data, exact=False):
    """`[(state, normalised text)]` of every open or answered
    `[needs-human]` or `[agent-assumed]` bullet of notes.md, in file order.
    `exact`: the texts of `exact_question`."""
    found, before = [], []
    for line in question_lines(data):
        state = question_state(line)
        if state != NONE:
            found.append((state, exact_question(line, b'\n'.join(before))
                          if exact else normalise_question(line)))
        before.append(line)
    return found


def block_questions(record):
    """`[(text, options)]` of a worker's hold block, the parsed
    `META|human-hold` record: the exact text of each question, and the
    answers its worker offers that the ledger can hold, without a secret and
    without the two that would look like a decision on a plan. A block that
    names no question still asks one."""
    asked = record.get('questions')
    asked = [q for q in (asked if isinstance(asked, list) else [])
             if isinstance(q, dict)] or [{'text': record.get('reason')}]
    found = []
    for item in asked:
        text, options = item.get('text'), item.get('options')
        kept = []
        for option in options if isinstance(options, list) else []:
            if (isinstance(option, str) and _OPTION.match(option)
                    and redact(option) == option
                    and option not in (ANSWERED, ANSWER_APPROVE,
                                       ANSWER_REJECT, *kept)):
                kept.append(option)
        place = json.dumps(item, sort_keys=True).encode('utf-8', 'replace')
        found.append((exact_question(text if isinstance(text, str) else '',
                                     place), kept[:OPTION_LIMIT]))
    return found


def asked_again(text, block):
    """The text of a question that a worker stops with again after its
    answer: another question, the same one for each read of the same hold
    block."""
    mark = hashlib.sha256(f'{block}\n{text}'.encode()).hexdigest()
    return (f'{text[:QUESTION_TEXT_LIMIT - 40]} '
            f'(asked again, {mark[:KEY_PREFIX]})')


def open_count(data):
    """The count `get_open_needs_human_count` prints for this notes.md."""
    return sum(1 for state, _ in read_questions(data) if state == OPEN)


def question_key(text):
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


def _boundary(shorter, longer):
    """Whether `shorter` ends at a word boundary of `longer`."""
    if len(longer) == len(shorter):
        return True
    return not (shorter[-1:].isalnum() and longer[len(shorter)].isalnum())


def _prefix_len(stored, bullet):
    """The shared prefix length when one is a prefix of the other at a word
    boundary and both have at least `QUESTION_MIN` characters, else 0."""
    shorter, longer = sorted((stored, bullet), key=len)
    if len(shorter) < QUESTION_MIN or not longer.startswith(shorter):
        return 0
    return len(shorter) if _boundary(shorter, longer) else 0


def match_questions(keys, bullets, exact=False):
    """Match the bullets of notes.md to the stored keys (design D3,
    "Identity and matching").

    `keys`: {key: {'text', 'state'}}. `bullets`: `read_questions` output.
    Returns `(changes, present)`: `changes` is a list of `(key, text,
    state, new)` to record (a new open key, or an open key whose stored text
    an open bullet extended or shortened), `present` the set of keys some
    bullet matched. Only `open` keys match by prefix; a `released` key
    matches only its exact text. A key takes at most one bullet: open
    bullets first, then answered ones, each in file order. An open bullet
    that matches nothing is a new key; an answered one is nothing.

    A bullet with no text is passed over. With `exact` (a managed
    deployment) a changed text is another question: the key a person is
    asked about keeps the text the person reads."""
    taken = set()
    changes = []
    texts = {key: entry['text'] for key, entry in keys.items()}
    order = ([b for b in bullets if b[0] == OPEN]
             + [b for b in bullets if b[0] != OPEN])
    for state, text in order:
        if not text:
            continue
        same = [key for key, stored in texts.items()
                if stored == text and key not in taken]
        if same:
            taken.add(same[0])
            continue
        best, best_len, tie = None, 0, False
        for key, stored in texts.items():
            if exact or key in taken or keys[key]['state'] != OPEN:
                continue
            length = _prefix_len(stored, text)
            if length > best_len:
                best, best_len, tie = key, length, False
            elif length and length == best_len:
                tie = True
        if best is not None and not tie:
            taken.add(best)
            if state == OPEN and texts[best] != text:
                texts[best] = text
                changes.append((best, text, OPEN, False))
            continue
        if state == OPEN:
            key = question_key(text)
            if key in texts:
                # The same text as a key already taken by another bullet.
                continue
            texts[key] = text
            taken.add(key)
            changes.append((key, text, OPEN, True))
    return changes, taken


# ── What a person is shown and releases (slice 4b, design D3) ──────────────

KEY_PREFIX = 12                   # characters of a key a person sees
_PREFIX = re.compile(r'[0-9a-f]{12}\Z')
# What an open bullet with no text reads as (`exact_question`).
EMPTY_QUESTION = 'The worker left a question without a text'
SHOWN_LIMIT = 200                 # characters of one displayed question
# Marks of a listed question (`list_questions`): the open bullet that
# matches the key; an answered bullet of the key; the key's stored text from
# the ledger; the key's prefix alone; an open bullet that matches no key.
SHOWN_OPEN, SHOWN_ANSWERED, SHOWN_STORED, SHOWN_PREFIX, SHOWN_NEW = (
    'open', 'answered', 'stored', 'prefix', 'new')


def key_prefix(key):
    return key[:KEY_PREFIX]


def parse_prefixes(value):
    """The 12-character key prefixes of a comma-separated list (the facts
    file's `CONTROL_OPEN_KEYS`, a `--keys` argument, a manifest
    `questions_ack.keys` list joined): distinct, in order; anything that is
    not one is dropped."""
    if isinstance(value, (list, tuple)):
        items = value
    elif isinstance(value, str):
        items = value.split(',')
    else:
        return []
    out = []
    for item in items:
        item = item.strip() if isinstance(item, str) else ''
        if _PREFIX.match(item) and item not in out:
            out.append(item)
    return out


def shown_text(text):
    """A question's text as a terminal may show it: printable characters
    only (no control, no format or bidi characters), at most SHOWN_LIMIT.
    The text is worker text, shown as data."""
    if not isinstance(text, str):
        return ''
    clean = ''.join(ch for ch in text if ch.isprintable() and ch != '\t')
    if len(clean) > SHOWN_LIMIT:
        clean = clean[:SHOWN_LIMIT - 3] + '...'
    return clean


def list_questions(prefixes, bullets, stored=None):
    """What `approve.sh` shows (design D3, "What `terminal_decision.py
    questions` lists"): `[(prefix, mark, text)]`.

    `prefixes`: the open control keys (`CONTROL_OPEN_KEYS`). `bullets`:
    `read_questions` of notes.md. `stored`: {full key: stored text} from
    the ledger, or None when the person's side does not reach it. Each key
    is shown by the open bullet that matches it (its own text's key, or the
    stored text by the matching rule), else an answered bullet of the key
    (its text's key, or one that starts with the stored text), else the
    stored text, else the prefix alone. Every open bullet no key took is
    listed after them as `new`, under its own text's prefix."""
    stored = stored or {}
    by_prefix = {}
    for key, text in stored.items():
        if isinstance(key, str) and isinstance(text, str):
            by_prefix.setdefault(key_prefix(key), text)
    opens = [t for s, t in bullets if s == OPEN and t]
    answered = [t for s, t in bullets if s == ANSWERED and t]
    used = set()
    out = []
    for prefix in parse_prefixes(prefixes):
        text = by_prefix.get(prefix)
        found = None
        for index, bullet in enumerate(opens):
            if index in used:
                continue
            if key_prefix(question_key(bullet)) == prefix or (
                    text is not None and (bullet == text
                                          or _prefix_len(text, bullet))):
                found = index
                break
        if found is not None:
            used.add(found)
            out.append((prefix, SHOWN_OPEN, shown_text(opens[found])))
            continue
        hit = next((b for b in answered
                    if key_prefix(question_key(b)) == prefix
                    or (text is not None and len(text) >= QUESTION_MIN
                        and b.startswith(text))), None)
        if hit is not None:
            out.append((prefix, SHOWN_ANSWERED, shown_text(hit)))
        elif text is not None:
            out.append((prefix, SHOWN_STORED, shown_text(text)))
        else:
            out.append((prefix, SHOWN_PREFIX, ''))
    for index, bullet in enumerate(opens):
        if index not in used:
            prefix = key_prefix(question_key(bullet))
            if all(prefix != p for p, _m, _t in out):
                out.append((prefix, SHOWN_NEW, shown_text(bullet)))
    return out


def stored_question_texts(records, tid):
    """{full key: latest stored text} of `tid`'s question keys, from the
    ledger's `ticket-fact` notes (the person's side reads the ledger
    without a lock; a note that fails `fact_ext_ok` is passed over)."""
    texts = {}
    for record in records:
        if record.get('kind') != 'note' or record.get('topic') != TOPIC:
            continue
        ext = record.get('ext')
        if (fact_ext_ok(ext) and ext['ticket'] == tid
                and ext['fact'] == FACT_QUESTIONS):
            texts[ext['value']['key']] = ext['value']['text']
    return texts


# ── The note's `ext` ────────────────────────────────────────────────────────

def _int_ok(value, allow_none=False):
    if value is None:
        return allow_none
    return (isinstance(value, int) and not isinstance(value, bool)
            and 0 <= value <= 2 ** 53)


def _value_ok(fact, value):
    if fact == FACT_MODE:
        return value in MODES
    if fact == FACT_CLASS:
        return value in CLASSES
    if fact == FACT_QUESTIONS:
        return (isinstance(value, dict)
                and set(value) == {'key', 'text', 'state'}
                and isinstance(value['key'], str)
                and bool(_HEX64.match(value['key']))
                and isinstance(value['text'], str)
                and 0 < len(value['text']) <= QUESTION_TEXT_LIMIT
                and value['state'] in QUESTION_STATES)
    if fact == FACT_OUTCOME:
        return (isinstance(value, list) and 0 < len(value) <= OUTCOME_LIMIT
                and all(isinstance(v, str) and _LABEL.match(v)
                        for v in value))
    if fact == FACT_PRS:
        return (isinstance(value, dict) and set(value) == {'repo', 'number'}
                and isinstance(value['repo'], str)
                and bool(_REPO.match(value['repo']))
                and _int_ok(value['number']) and value['number'] > 0)
    if fact == FACT_BRANCH:
        return _branch_ok(value) == value
    if fact == FACT_REVIEWED:
        return (isinstance(value, dict)
                and set(value) == {'repo', 'number', 'commit', 'base',
                                   'state', 'review'}
                and (value['review'] is None
                     or (_int_ok(value['review']) and value['review'] > 0))
                and isinstance(value['repo'], str)
                and bool(_REVIEWED_REPO.match(value['repo']))
                and _int_ok(value['number']) and 0 < value['number'] < 10 ** 9
                and isinstance(value['commit'], str)
                and bool(_SHA40.match(value['commit']))
                and isinstance(value['base'], str)
                and bool(_REVIEWED_BASE.match(value['base']))
                and value['state'] in REVIEWED_STATES)
    if fact == FACT_DIRECTIVE:
        return (isinstance(value, dict) and set(value) == {'epic'}
                and isinstance(value['epic'], str)
                and _TICKET.match(value['epic']) is not None)
    return False


def fact_ext_ok(ext):
    """Whether a `ticket-fact` note's `ext` is one fleetd writes: the
    allowed words, the type of each value, at most `VALUE_LIMIT` bytes of
    value. A note that fails is skipped and counted, never trusted."""
    if not isinstance(ext, dict):
        return False
    need = {'ticket', 'fact', 'value', 'from', 'source', 'generation',
            'position', 'epoch', 'intent'}
    # Slice 4a: a pull-request note may say it came from a bracket and, when
    # verified, the state read.
    optional = ({'bracket', 'pr_state'} if ext.get('fact') == FACT_PRS
                else set())
    # Slice 6b-C: a confirmed branch record may name the person's decision.
    if ext.get('source') == SOURCE_CONFIRMED:
        optional = {'decision_seq'}
    # environment-branches: a branch record may carry the ticket's
    # environment and branch source (`branch_ext`).
    if ext.get('fact') == FACT_BRANCH:
        optional = optional | {'branch_ext'}
        if 'branch_ext' in ext and _branch_ext_ok(ext['branch_ext']) != ext[
                'branch_ext']:
            return False
    # Keys that start with `_` are the ledger writer's own (`_clock_back`).
    if not need <= set(ext) or any(not key.startswith('_')
                                   for key in set(ext) - need - optional):
        return False
    if 'bracket' in ext and ext['bracket'] is not True:
        return False
    if 'pr_state' in ext and ext['pr_state'] not in PR_STATES + ('',):
        return False
    if not (isinstance(ext['ticket'], str) and _TICKET.match(ext['ticket'])):
        return False
    if ext['fact'] not in FACTS or ext['source'] not in SOURCES:
        return False
    if ext['source'] == SOURCE_VERIFIED and ext['fact'] != FACT_PRS:
        return False
    if ext['source'] == SOURCE_CONFIRMED and (
            ext['fact'] != FACT_BRANCH
            or ('decision_seq' in ext and not _int_ok(ext['decision_seq']))):
        return False
    # A ticket's directive link is written once per epoch, at its first
    # sight (review 6A-1: a fetch that names another epic records nothing).
    if ext['fact'] == FACT_DIRECTIVE and ext['source'] != 'first-sight':
        return False
    if not _int_ok(ext['epoch']) or not _int_ok(ext['generation'], True):
        return False
    position = ext['position']
    if position is not None and not (isinstance(position, str)
                                     and _POSITION.match(position)):
        return False
    if not (isinstance(ext['intent'], str) and _HEX32.match(ext['intent'])):
        return False
    try:
        size = len(json.dumps(ext['value']).encode('utf-8'))
    except (TypeError, ValueError):
        return False
    if size > VALUE_LIMIT:
        return False
    if not _value_ok(ext['fact'], ext['value']):
        return False
    before = ext['from']
    return before is None or _value_ok(ext['fact'], before)


_ISO = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\Z')
_LINE_REPO = re.compile(r'[A-Za-z0-9._-]{1,100}/[A-Za-z0-9._-]{1,100}\Z')
_LINE_CODE = re.compile(r'[A-Z][A-Z_]{0,39}\Z')
_LINE_EXTRA = {'hold_id': lambda v: isinstance(v, str) and 0 < len(v) <= 128
               and '\n' not in v,
               'generation': lambda v: _int_ok(v),
               # The pull request a give-up froze (slice 5 review round 4,
               # R4-3): fleetd's own reading of the ticket log at the
               # give-up, so a restart rebuilds the mark with it.
               'pr_repo': lambda v: isinstance(v, str)
               and bool(_LINE_REPO.match(v)),
               'pr_number': lambda v: _int_ok(v) and v > 0,
               # The merge answer's code a give-up carries (slice 5 review
               # round 6, R6-6): a restart that finds the give-up untold
               # sends its notice with it. Upper-case words only.
               'code': lambda v: isinstance(v, str)
               and bool(_LINE_CODE.match(v))}


def line_ext_ok(ext):
    """A `fleetd-line` note's `ext` (slice 7): the ticket, the kind, the
    line without its timestamp, fleetd's ISO time and the optional extra
    fields. Anything else is skipped and counted, never trusted."""
    if not isinstance(ext, dict):
        return False
    if not (isinstance(ext.get('ticket'), str)
            and _TICKET.match(ext['ticket'])):
        return False
    if ext.get('kind') not in cl.KINDS:
        return False
    line = ext.get('line')
    if (not isinstance(line, str) or not line or len(line) > cl.LINE_LIMIT
            or '\n' in line or '\r' in line):
        return False
    if not (isinstance(ext.get('at'), str) and _ISO.match(ext['at'])):
        return False
    for key, check in _LINE_EXTRA.items():
        if key in ext and not check(ext[key]):
            return False
    return True


def _line_entry(ext):
    entry = {'kind': ext['kind'], 'line': ext['line'], 'at': ext['at']}
    for key in _LINE_EXTRA:
        if key in ext:
            entry[key] = ext[key]
    return entry


def _ext_keys_ok(ext, need, optional=()):
    """`need` present, nothing else but `optional`, `intent` and the
    ledger writer's own `_` keys."""
    extra = set(ext) - set(need) - set(optional) - {'intent'}
    return set(need) <= set(ext) and all(k.startswith('_') for k in extra)


def branch_changed_ext_ok(ext):
    """A `branch-changed` note (slice 4a): the ticket, its epoch and the
    later branch record that differs from the `branch` fact; at an epoch
    roll, `previous` is the earlier epoch's `branch` fact and `record` the
    new epoch's."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation',
                                   'record'), ('position', 'previous'))
            and ('previous' not in ext
                 or _branch_ok(ext['previous']) == ext['previous'])
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and _int_ok(ext['epoch']) and _int_ok(ext['generation'], True)
            and _branch_ok(ext['record']) == ext['record'])


def pr_check_ext_ok(ext):
    """A `pr-check` note (slice 4a): a read of one pull request that
    settled it as one of PR_SETTLED_CODES, with
    the head and base read (one word each)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'repo',
                                   'number', 'code', 'head', 'base'))
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and _int_ok(ext['epoch']) and _int_ok(ext['generation'], True)
            and _value_ok(FACT_PRS, {'repo': ext['repo'],
                                     'number': ext['number']})
            and ext['code'] in PR_SETTLED_CODES
            and all(isinstance(ext[k], str) and (ext[k] == '?' or
                                                 _BRANCH.match(ext[k]))
                    for k in ('head', 'base')))


def terminal_ext_ok(ext):
    return (isinstance(ext, dict)
            and isinstance(ext.get('ticket'), str)
            and bool(_TICKET.match(ext['ticket']))
            and _int_ok(ext.get('generation'))
            and _int_ok(ext.get('epoch'))
            and ext.get('outcome') in ('done', 'stopped'))


# ── Plan sources ────────────────────────────────────────────────────────────

def approval_baseline_ext_ok(ext):
    """The `ext` of an `approval-baseline` note (D3a)."""
    if not isinstance(ext, dict):
        return False
    plan_id = ext.get('plan_id')
    return (isinstance(ext.get('ticket'), str)
            and _TICKET.match(ext['ticket']) is not None
            and ext.get('provenance') in (POLICY, HUMAN)
            and (plan_id is None or (isinstance(plan_id, str)
                                     and len(plan_id) <= 128))
            and _int_ok(ext.get('epoch'))
            and _int_ok(ext.get('generation'), True))


def approval_cleared_ext_ok(ext):
    """The `ext` of an `approval-cleared` note (S3)."""
    return (isinstance(ext, dict)
            and isinstance(ext.get('ticket'), str)
            and _TICKET.match(ext['ticket']) is not None
            and ext.get('reason') in CLEAR_REASONS
            and _int_ok(ext.get('epoch'))
            and _int_ok(ext.get('generation'), True))


def _ticket_epoch_ok(ext):
    return (isinstance(ext.get('ticket'), str)
            and _TICKET.match(ext['ticket']) is not None
            and _int_ok(ext.get('epoch'))
            and _int_ok(ext.get('generation'), True))


def question_release_ext_ok(ext):
    """A `question-release` note (slice 4b): the full keys released, how
    (`ledger` or `manifest`) and the decision's seq it acted on (None for
    the manifest path)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'keys',
                                   'via', 'decision_seq'))
            and _ticket_epoch_ok(ext)
            and isinstance(ext['keys'], list) and len(ext['keys']) <= 500
            and all(isinstance(k, str) and _HEX64.match(k)
                    for k in ext['keys'])
            and ext['via'] in VIAS
            and _int_ok(ext['decision_seq'], True))


def class_reset_ext_ok(ext):
    """A `class-reset` note (slice 4b, D3a)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'via',
                                   'decision_seq'))
            and _ticket_epoch_ok(ext) and ext['via'] in VIAS
            and _int_ok(ext['decision_seq'], True))


def gate_seen_ext_ok(ext):
    """A `gate-seen` note (F18e): the boundary's step ('' when unknown)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation',
                                   'position'))
            and _ticket_epoch_ok(ext) and _step_ok(ext['position']))


START_KEYS = ('ticket', 'epoch', 'generation', 'by', 'entry', 'log_lines')


def start_ext_ok(ext):
    """A `ticket-start` note (control-enforcement E1): the run `epoch` a
    person began or went on with, the queue entry's own timestamp, and the
    complete lines of the ticket's log at that moment. Exactly these keys
    (and the ledger writer's own `_` ones)."""
    return (isinstance(ext, dict)
            and {k for k in ext if not str(k).startswith('_')}
            == set(START_KEYS)
            and _ticket_epoch_ok(ext) and ext['epoch'] >= 1
            and ext['by'] == enforce.PERSON
            and enforce.timestamp_ok(ext['entry'])
            and _int_ok(ext['log_lines']))


def reconciled_ext_ok(ext):
    """A `reconcile-finished` note (managed only)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'seen'))
            and _ticket_epoch_ok(ext) and _int_ok(ext['seen']))


def resumed_ext_ok(ext):
    """An `epic-resumed` note: the epic as `ticket`, who, and the tickets
    its stop held (None: they could not be read)."""
    tickets = ext.get('tickets') if isinstance(ext, dict) else None
    return (isinstance(ext, dict) and _ext_keys_ok(ext, ('ticket', 'by',
                                                         'tickets'))
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and ext['by'] == 'dashboard'
            and (tickets is None or isinstance(tickets, list) and all(
                isinstance(t, str) and _TICKET.match(t) for t in tickets)))


def reap_mark_ext_ok(ext):
    """A `reap-mark` note (slice 4b, revision 10): the ledger seq fleetd
    had read when it reaped a worker of the ticket."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation',
                                   'reap_seq'))
            and _ticket_epoch_ok(ext) and _int_ok(ext['reap_seq']))


def decision_seq_ext_ok(ext):
    """An `approval-during-run` or `approval-not-watched` note."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation',
                                   'decision_seq'))
            and _ticket_epoch_ok(ext) and _int_ok(ext['decision_seq']))


def _step_ok(value):
    """A bracket's step (a step id, '' when unknown)."""
    return isinstance(value, str) and (value == '' or bool(
        _POSITION.match(value)))


def _keys_list_ok(value, limit=NOTE_KEYS_MAX):
    return (isinstance(value, list) and len(value) <= limit
            and all(isinstance(k, str) and _HEX64.match(k) for k in value))


def contradiction_ext_ok(ext):
    """A `fact-contradiction` note (slice 4c, D6): `control_hold.record`'s
    note value (ticket, code, key, evidence, paused, mode) with the epoch,
    the worker's generation and the bracket's step."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'step',
                                   'code', 'key', 'evidence', 'paused',
                                   'mode'))
            and _ticket_epoch_ok(ext) and _step_ok(ext['step'])
            and ext['code'] in CONTRADICTION_CODES
            and isinstance(ext['key'], str)
            and _HEX64.match(ext['key']) is not None
            and isinstance(ext['evidence'], list)
            and 0 < len(ext['evidence']) <= EVIDENCE_FIELDS_MAX
            and all(isinstance(f, str) and len(f) <= EVIDENCE_FIELD_LIMIT
                    for f in ext['evidence'])
            and isinstance(ext['paused'], bool)
            and (ext['mode'] is None or isinstance(ext['mode'], str)
                 and len(ext['mode']) <= 32))


def _class_contradiction(ext):
    """A well-formed `fact-contradiction` note of code `CLASS_LOOSENED`."""
    return contradiction_ext_ok(ext) and ext['code'] == 'CLASS_LOOSENED'


def contradiction_summary_ext_ok(ext):
    """A `fact-contradiction-summary` note (slice 4c): the keys of one code
    past the hourly budget, counted (`control_hold.run_pass`)."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'code', 'count', 'keys',
                                   'window_secs'), ('epoch', 'generation'))
            and isinstance(ext['ticket'], str)
            and _TICKET.match(ext['ticket']) is not None
            and _int_ok(ext.get('epoch'), True)
            and _int_ok(ext.get('generation'), True)
            and ext['code'] in CONTRADICTION_CODES
            and _int_ok(ext['count']) and _int_ok(ext['window_secs'])
            and _keys_list_ok(ext['keys']))


def log_rewritten_ext_ok(ext):
    """A `log-rewritten` note (slice 4c, revision 9 S2): the first `offset`
    lines of the log no longer hash as at the spawn, or the log is now
    shorter; the bracket is unwatched."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'step',
                                   'offset', 'why'))
            and _ticket_epoch_ok(ext) and _step_ok(ext['step'])
            and _int_ok(ext['offset']) and ext['why'] in REWRITTEN_WHY)


def unwatched_lines_ext_ok(ext):
    """An `unwatched-lines` note (slice 4c, D6): the evidence keys of the
    gate and mode lines of one unwatched bracket that a watched bracket
    would have reported; `count` is every one, `keys` at most
    NOTE_KEYS_MAX of them as `{code, key}`."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'step',
                                   'why', 'count', 'keys'))
            and _ticket_epoch_ok(ext) and _step_ok(ext['step'])
            and ext['why'] in UNWATCHED_WHY and _int_ok(ext['count'])
            and isinstance(ext['keys'], list)
            and len(ext['keys']) <= NOTE_KEYS_MAX
            and all(isinstance(k, dict) and set(k) == {'code', 'key'}
                    and k['code'] in CONTRADICTION_CODES
                    and isinstance(k['key'], str)
                    and _HEX64.match(k['key']) is not None
                    for k in ext['keys']))


def class_loosen_seen_ext_ok(ext):
    """A `class-loosen-seen` note (slice 4c, D6): a `## Complexity` value
    looser than the control class, seen where it is no contradiction. The
    class fact does not change."""
    return (isinstance(ext, dict)
            and _ext_keys_ok(ext, ('ticket', 'epoch', 'generation', 'step',
                                   'value', 'class', 'key', 'where'))
            and _ticket_epoch_ok(ext) and _step_ok(ext['step'])
            and ext['value'] in CLASSES and ext['class'] in CLASSES
            and isinstance(ext['key'], str)
            and _HEX64.match(ext['key']) is not None
            and ext['where'] in LOOSEN_WHERE)


# The ext check of every topic a caller may record through
# `Recorder.note` (slice 4c).
NOTE_CHECKS = {
    TOPIC_CONTRADICTION: contradiction_ext_ok,
    TOPIC_CONTRADICTION_SUMMARY: contradiction_summary_ext_ok,
    TOPIC_LOG_REWRITTEN: log_rewritten_ext_ok,
    TOPIC_UNWATCHED_LINES: unwatched_lines_ext_ok,
    TOPIC_CLASS_LOOSEN_SEEN: class_loosen_seen_ext_ok,
    # Slice 6b: the directive notes. `directive-effective` and
    # `directive-hold` name an epic, not one ticket: the recorder queues
    # them as jobs of its own (`Recorder.note` needs `ext.ticket`).
    TOPIC_DIRECTIVE_EFFECTIVE: directive_effective_ext_ok,
    TOPIC_DIRECTIVE_HOLD: directive_hold_ext_ok,
    TOPIC_DIRECTIVE_HOLD_TOLD: directive_hold_told_ext_ok,
    TOPIC_DIRECTIVE_MALFORMED: directive_malformed_ext_ok,
    TOPIC_DIRECTIVE_PARENT: directive_parent_ext_ok,
    # Written by `Recorder.record_start` only, never queued.
    TOPIC_START: start_ext_ok,
    TOPIC_RECONCILED: reconciled_ext_ok,
    TOPIC_RESUMED: resumed_ext_ok,
}
# The steps whose latest spawn record `FactsIndex.step_seq` keeps.
START_STEPS = ('STEP_3_5', 'STEP_4')
# The directive topics `directive_apply` rebuilds from.
DIRECTIVE_TOPICS = (TOPIC_DIRECTIVE, TOPIC_DIRECTIVE_EFFECTIVE,
                    TOPIC_DIRECTIVE_HOLD, TOPIC_DIRECTIVE_MALFORMED,
                    TOPIC_DIRECTIVE_HOLD_TOLD)


#: The `question` of a request for a decision on a plan, and for the answer
#: to an open question. That one's last option stands for the free text in
#: the decision's `ext.text`.
QUESTION_PLAN = 'approve-plan'
#: What a request for a plan shows besides the plan: another value makes
#: another request.
SHOWN_EXT = ('other_plan', 'risks', 'risk_aside')
QUESTION_OPEN = 'answer-question'
QUESTION_TYPE = 'open-question-answer'
#: `code`: why there is no request that stands, '' when there is one or an
#: `answer`; `detail`: the ledger's code. `request`: the open request.
Question = collections.namedtuple('Question',
                                  'code detail answer request')


def person_channel(managed):
    """The one channel a person decides on: the dashboard in a managed
    deployment, where every command refuses, else the terminal. By the
    deployment, never by what a record says of itself."""
    return dc.DASHBOARD_CHANNEL if managed else dc.TERMINAL_CHANNEL


def person_decision(record, managed=False):
    """`(tid, answer, prefixes, stage)` of a person's decision that the
    release rules read (type `plan-approval`, the channel of
    `person_channel`, answer `approve` or `reject`), else None. `prefixes` is the decision's
    `ext.questions` (a decision without it, such as one slice 3's
    approve.sh wrote, releases no key). `stage` is a rejection's
    `ext.stage` (the stage reject.sh read before the reject), else None."""
    if (not isinstance(record, dict) or record.get('kind') != 'decision'
            or record.get('type') != DECISION_TYPE
            or record.get('channel') != person_channel(managed)
            or record.get('answer') not in (ANSWER_APPROVE, ANSWER_REJECT)
            or not _int_ok(record.get('seq'))):
        return None
    tid = record.get('ticket')
    if not isinstance(tid, str) or not _TICKET.match(tid):
        return None
    ext = record.get('ext') if isinstance(record.get('ext'), dict) else {}
    stage = ext.get('stage')
    if (record['answer'] != ANSWER_REJECT or not isinstance(stage, str)
            or not _STAGE.match(stage)):
        stage = None
    return (tid, record['answer'], parse_prefixes(ext.get('questions') or []),
            stage)


def ticket_dir(tid, repos_root, tickets_root=''):
    """The ticket's workspace, by `ticket_workspace`'s rule (the one
    phase dispatch uses): under `tickets_root` first (a worker runs there
    and ticket-setup makes the folder in its working directory), then under
    `repos_root`. None for none, several, or a link; several or a link under
    the tickets root end the search. With no tickets root, or the same
    folder, the answer is the REPOS_ROOT one."""
    return tw.resolve(tid, tickets_root, repos_root)


def plan_sources(tid, repos_root, tickets_root=''):
    """The `content_id.PlanSources` of the ticket's plan, as
    `resolve_plan_artifact` finds it without the log's own record:
    `simple-fix.md` in the ticket directory, else the one openspec change
    directory named for the ticket, in the root that holds the ticket
    directory (bash resolves both under "."). None when there is no
    plan."""
    tdir, root = tw.locate(tid, tickets_root, repos_root)
    if tdir is None:
        return None
    if os.path.isfile(os.path.join(tdir, cid.SIMPLE_FIX_FILE)):
        return cid.PlanSources(tdir, cid.PLAN_SIMPLE)
    found = openspec_changes(tid, root)
    if len(found) != 1:
        return None
    return cid.PlanSources(tdir, cid.PLAN_OPENSPEC, str(found[0]))


def openspec_changes(tid, repos_root):
    """The openspec change directories named for the ticket."""
    changes = Path(repos_root) / 'openspec' / 'changes'
    low = tid.lower()
    try:
        return [d for d in changes.iterdir()
                if d.is_dir() and (d.name.lower() == low
                                   or d.name.lower().startswith(low + '-'))]
    except OSError:
        return []


def several_changes(tid, repos_root, tickets_root=''):
    """A detail for a plan that cannot be told: the first two openspec
    changes of a ticket that has more than one and no `simple-fix.md`."""
    tdir, root = tw.locate(tid, tickets_root, repos_root)
    if tdir is None or os.path.isfile(os.path.join(tdir,
                                                   cid.SIMPLE_FIX_FILE)):
        return ''
    names = sorted(d.name for d in openspec_changes(tid, root))
    return (enforce.SEVERAL_CHANGES + '.'.join(
        re.sub(r'[^A-Za-z0-9_-]', '_', redact(name))[:27]
        for name in names[:2])
        if len(names) > 1 else '')


def notes_line_endings(notes):
    """A detail for a plan that cannot be read: `enforce.CRLF_NOTES` when
    the sections of this notes.md cannot be told because its lines end
    in CRLF, else ''."""
    if notes is None:
        return ''
    found = cid.split_sections(notes)
    return enforce.CRLF_NOTES if found.error == cid.CRLF_ENDINGS else ''


def other_plan(tid, repos_root, tickets_root=''):
    """What else looks like a plan of a ticket whose plan is
    `simple-fix.md`: the first openspec change named for it, as a cleaned
    path, or ''. A person who is asked about one of two must know it."""
    sources = plan_sources(tid, repos_root, tickets_root)
    if sources is None or sources.plan != cid.PLAN_SIMPLE:
        return ''
    root = tw.locate(tid, tickets_root, repos_root)[1]
    names = sorted(d.name for d in openspec_changes(tid, root))
    return ('openspec/changes/' + re.sub(
        r'[^A-Za-z0-9_.-]', '_', redact(names[0]))[:100] if names else '')


def started_in_ledger(root):
    """The tickets the ledger at `root` has a start record of, as fleetd's
    index reads them (`FactsIndex.starts`, what `Recorder.start_of`
    answers): a set, empty for no ledger or a fresh one. None when the
    ledger cannot be read, so nobody can tell. Reads only, with no lock,
    for a person's command run while fleetd is stopped
    (`fleetd.clear_holds`)."""
    try:
        found = lg.examine(str(root), keep=lg.KEEP_TO_HEAD)
        if found.state is not None and not found.beyond_head:
            return None
        index = FactsIndex(True)
        for record in found.scan.records:
            index.add(record)
        return set(index.starts)
    except Exception:  # noqa: BLE001 - not known is None
        return None


def read_notes(tid, repos_root, tickets_root=''):
    """notes.md of the ticket as bytes, through the hardened reader, or
    None (no ticket directory, no file, a refused file)."""
    tdir = ticket_dir(tid, repos_root, tickets_root)
    if tdir is None:
        return None
    try:
        read = wf.read_one_shot_path(os.path.join(tdir, cid.NOTES_FILE))
    except Exception:  # noqa: BLE001 - a read never stops a boundary
        return None
    return read.data if read.ok else None


def notes_headings_due(notes):
    """What to append to notes.md so that it has both sections a person does
    not approve (`content_id.NOTES_EXCLUDED`): a heading that is first
    written after the approval would change the approved content. b'' when
    there is nothing to add, or the file's sections cannot be told."""
    if notes is None:
        return b''
    found = cid.split_sections(notes)
    if not found.ok or cid.fence_open(notes):
        return b''
    have = {name for name, _ in found.sections}
    due = b''.join(f'\n## {name}\n'.encode() for name in
                   reversed(cid.NOTES_EXCLUDED) if name not in have)
    return (b'\n' if due and notes and not notes.endswith(b'\n')
            else b'') + due


def add_notes_headings(tid, repos_root, tickets_root=''):
    """Append them. Never raises; a ticket without them is asked about once
    more, nothing worse."""
    due = notes_headings_due(read_notes(tid, repos_root, tickets_root))
    tdir = ticket_dir(tid, repos_root, tickets_root) if due else None
    if tdir is not None:
        wf.append_line_path(os.path.join(tdir, cid.NOTES_FILE), due.decode())


def gather(log_lines=None, notes=None, step='', bracket=None, explicit='',
           preamble_mode='', whole=False, preamble_branch=None,
           exact=False, review_lines=None, preamble_branch_ext=None):
    """What one boundary saw, as an observation dict (only the keys it
    could read). `log_lines` is the whole log, `bracket` the lines of the
    reaped worker's bracket, `notes` notes.md as bytes. `whole` also reads
    the pull requests of the whole log, as `prs_baseline`, which the
    recorder takes only for a ticket with no facts in its epoch.

    Slice 4a: `pr_candidates` (the whole log's pull requests, which the
    recorder takes into the seen set only where it reads them on GitHub),
    `branch_first` and `branch_last` (the first and last
    `META|branch-context` records) and `branch_preamble` (the preamble's
    `TICKET_BRANCH`, `BASE_BRANCH`, `INTEGRATION_BRANCH`, given as a dict
    with the keys `ticket`, `base`, `integration`).

    environment-branches: `branch_first_ext`, `branch_last_ext` and
    `branch_preamble_ext` (`{'env', 'source'}`) go with them when known
    (`preamble_branch_ext`: the preamble's `TICKET_ENV` and
    `BRANCH_SOURCE`; a line with no `env=` gives none)."""
    obs = {}
    mode = ''
    if preamble_branch is not None:
        record = _branch_ok(preamble_branch)
        if record is not None:
            obs['branch_preamble'] = record
            pext = _branch_ext_ok(preamble_branch_ext)
            if pext is not None:
                obs['branch_preamble_ext'] = pext
    if log_lines is not None:
        mode = mode_from_lines(log_lines)
        labels = outcome_labels(log_lines)
        if labels:
            obs['outcomes'] = labels
        candidates = pr_candidates(log_lines)
        if candidates:
            obs['pr_candidates'] = [list(pair) for pair in candidates]
        first, last = branch_lines(log_lines)
        first_ext, last_ext = branch_lines_ext(log_lines)
        if first is not None:
            obs['branch_first'] = first
            if first_ext is not None:
                obs['branch_first_ext'] = first_ext
        if last is not None:
            obs['branch_last'] = last
            if last_ext is not None:
                obs['branch_last_ext'] = last_ext
        if whole:
            # Taken only as a true baseline (no facts in the epoch yet);
            # the recorder drops it otherwise (D3a).
            whole_prs = pr_pairs(log_lines)
            if whole_prs:
                obs['prs_baseline'] = [list(pair) for pair in whole_prs]
        if bracket is not None and step in PR_STEPS:
            prs = pr_pairs(bracket)
            if prs:
                obs['prs'] = [list(pair) for pair in prs]
        if step == REVIEW_STEP:
            # merge-at-reviewed-commit (D7): the reaped review worker's own
            # records, from its own bracket only (`review_lines`: the lines
            # after the spawn's offset, given only when the log before them
            # still has the hash fleetd took at the spawn). An adopted
            # worker or a log rewritten before the offset gives None, so no
            # record: always a list, so the recorder knows this review
            # recorded nothing.
            found = (reviewed_from_lines(review_lines)
                     if review_lines is not None else [])
            obs['reviewed'] = [list(r) for r in found]
    for value in (explicit, preamble_mode):
        if value:
            mode = stricter_mode(mode, _as_mode(value))
    if mode:
        obs['mode'] = mode
    if notes is not None:
        value = class_from_notes(notes)
        if value:
            obs['class'] = value
        obs['questions'] = [list(q) for q in read_questions(notes, exact)]
        obs['open_count'] = sum(1 for s, _ in obs['questions'] if s == OPEN)
    return obs


# ── The facts of one ticket ─────────────────────────────────────────────────

class TicketFacts:
    """The current epoch's facts of one ticket, and fleetd's own spawn
    and approval bookkeeping."""

    def __init__(self, epoch=0, floor_gen=None):
        self.epoch = epoch
        # The generation of the `done` that ended the epoch before this
        # one: a spawn at or below it belongs to an earlier epoch (D7's
        # adoption lowering counts only this epoch's spawns).
        self.floor_gen = floor_gen
        # The `branch` record of the run before, kept for the notice at this
        # run's first dispatch (managed: a start record began the run).
        self.branch_before = None
        self.mode = ''
        self.cls = ''
        self.questions = {}        # key -> {'text', 'state'}
        self.outcomes = []
        # Pull requests (revision 10): *seen* is every candidate fleetd
        # recorded, *verified* the ones its GitHub read matched to the
        # `branch` fact. Only the verified ones are `CONTROL_PRS`.
        self.prs_seen = []         # [(repo, number)]
        self.prs_verified = []     # [(repo, number)]
        # A read that settled a pair for the epoch: (repo, number) -> one of
        # PR_SETTLED_CODES. Such a pair is not read again in the epoch.
        self.pr_settled = {}
        # The epoch's first branch record (`ticket`, `base`, `integration`)
        # and the later ones kept from `branch-changed` notes (at most
        # BRANCH_CHANGED_LIMIT; more are counted).
        self.branch = None
        # environment-branches: the `ext` of the `branch` record
        # (`{'env', 'source'}`), None when its log line had no `env=`.
        self.branch_ext = None
        self.branch_changed = []
        self.branch_changed_over = 0
        self.branch_over_keys = set()
        # Slice 6a: the epic this ticket's directive fetch named
        # (`{'epic': id}`, from a `directive` fact), and whether the first
        # fetch failed with nothing recorded (CONTROL_DIRECTIVE_STATE
        # `unverified`; in memory only, the next good fetch is first sight).
        self.directive = None
        self.directive_failed = False
        # Slice 6b review round R (R-S1): the parent the latest fetch named
        # when it is not the link's epic ('' for no parent), None while the
        # fetches name the link's epic. From the `directive-parent-changed`
        # notes at a rebuild (a move back to the link's epic is a note with
        # `to_epic` equal to `from_epic` since round R3, so the rebuild
        # ends on the live parent).
        self.directive_parent = None
        self.prs_seen_over = 0         # distinct pairs past the limit
        self.prs_over_keys = set()     # those pairs (at most 100 kept)
        self.prs_over_told = False     # the one notice of this epoch
        # Pairs a STEP_4_5/PR_ITERATE bracket of this epoch recorded (the
        # seen note's `bracket`): only such a pair may verify when merged.
        self.prs_bracket = set()
        # merge-at-reviewed-commit (D7): (repo, number) -> {'commit',
        # 'base', 'state'}, the latest read per pull request (a later
        # review's replaces it), in the order last recorded.
        self.reviewed = {}
        self.policy_plan = None    # content id of the latest policy approval
        self.terminal_gen = None   # generation of the epoch's `done`
        self.done_at = ''          # when that was, '' when not known
        # Generation of the epoch's latest `stopped` terminal (review of
        # 6b-B2, B2-S3: a stopped held ticket out of scope is released).
        self.stopped_gen = None
        self.recorded = False      # any fact in this epoch
        # When the epoch began (ISO-8601 UTC, `YYYY-MM-DDTHH:MM:SSZ`), ''
        # when unknown: the dispatch or start that opened it in this
        # process, else the ledger time of the epoch's first record (slice
        # 5 review, S2: a merge observed before it is not this epoch's).
        self.since = ''
        # Class and questions are recorded from the first entry gate on
        # (slice 2's one `gate_seen`, split in slice 4b): a person's
        # rejection clears the class's mark only, so the next first entry
        # gate records the class again as first sight (D3a).
        self.class_gate_seen = False
        self.questions_gate_seen = False
        # After a `class-reset`: the next class recorded is set as it is,
        # even when looser than the class before the reset.
        self.cls_reset = False
        # Open keys no bullet of notes.md matched at the last boundary
        # (`GET /health` `question_unmatched`; no note, no notice).
        self.question_unmatched = 0
        # Keys a `question-release` note named before their fact note was
        # read (a rebuild only).
        self.released_early = set()
        # Slice 4c: the evidence keys of the `class-loosen-seen` notes of
        # this epoch (one note and one notice per key).
        self.loosen_seen = set()
        # The approval the last passing gate rested on, as fleetd saw it:
        # (`policy`|`human`|`human-observed`|`none`, content id or None).
        # None until a gate passed under this fleetd or a baseline found
        # one (then `policy_plan`, from the ledger, says `policy`). `none`:
        # a gate fleetd held as a mismatch, or a manifest approval fleetd
        # saw cleared since (implement-complete, re-claim, reject).
        self.approval = None

    def has_facts(self):
        return self.recorded

    def spawn_floor(self):
        """Spawns at or below this generation are not of this epoch:
        this epoch's own `done` when it has ended, else the end of the
        one before."""
        if self.terminal_gen is not None:
            return self.terminal_gen
        return self.floor_gen

    def next_epoch(self):
        """The facts of the epoch after this one."""
        return TicketFacts(self.epoch + 1, self.spawn_floor())

    def open_unreleased(self):
        return sum(1 for entry in self.questions.values()
                   if entry['state'] == OPEN)


def branch_confirmed(facts, record):
    """Slice 6b-C (plan-6b 3.8, design D3 revision 10, F24b): a person
    confirmed an epic's Branch Directive change whose Branch changed, so
    the epoch's `branch` record is replaced by `record`. The old record
    joins the kept changed records (`keep_branch_changed`, cap
    BRANCH_CHANGED_LIMIT, F24e), so a pull request on the old base reads
    `PR_BRANCH_CHANGED`; a record kept there before stays (F24c). The
    pairs settled as `PR_BRANCH_CHANGED` or `PR_UNKNOWN` are dropped from
    `pr_settled`, so they are read again against the new record (within
    slice 4a's read budgets). True when the record changed."""
    record = dict(record)
    old = facts.branch
    if old == record:
        return False
    facts.branch = record
    if old is not None:
        keep_branch_changed(facts, old)
    for pair in [p for p, code in facts.pr_settled.items()
                 if code in (PR_BRANCH_CHANGED, PR_UNKNOWN)]:
        del facts.pr_settled[pair]
    return True


def keep_branch_changed(facts, record):
    """Keep one later branch record in `facts` (revision 11): False when it
    is the `branch` fact or already kept, or when the epoch's
    BRANCH_CHANGED_LIMIT is reached (then counted)."""
    record = dict(record)
    if record == facts.branch or record in facts.branch_changed:
        return False
    if len(facts.branch_changed) >= BRANCH_CHANGED_LIMIT:
        key = json.dumps(record, sort_keys=True)
        if (key not in facts.branch_over_keys
                and len(facts.branch_over_keys) < 100):
            facts.branch_over_keys.add(key)
            facts.branch_changed_over += 1
        return False
    facts.branch_changed.append(record)
    return True


class FactsIndex:
    """Latest value per ticket and fact, built by one scan of the ledger
    and kept up to date by the writer. Notes whose `ext` fails
    `fact_ext_ok` are skipped and counted (D2)."""

    def __init__(self, managed=False):
        self.managed = managed
        self.tickets = {}
        self.spawns = {}           # tid -> {(position, generation): plan_id}
        # control-enforcement E1. tid -> its latest start record (the note's
        # keys plus `seq` and `ts`); (tid, step) -> (seq, generation, seen)
        # of the latest spawn record of STEP_4 and STEP_3_5; `seen` is the
        # highest decision its worker was given, None when it does not say.
        self.starts = {}
        self.step_seq = {}
        # tid -> the highest decision that a reconcile worker was given
        # which fleetd saw finish. A later one is new for the next.
        self.reconciled = {}
        # tid -> {generation: (seq, known, reconciled then)} of its spawn
        # records of STEP_3_5. `known`: the highest decision there was when
        # the worker was started, also one that did not fit.
        self.reconciles = {}
        self.late = {}             # tid -> {(position, generation)} written
                                   # after the fact
        self.last_spawn_gen = {}   # tid -> generation
        self.intents = set()       # intent ids seen in the ledger
        self.lines = {}            # tid -> [fleetd-line entry], oldest first
        self.lines_since = None    # ISO time of the latest lines-start note
        # Tickets that have a `branch-changed` note (one notice per ticket).
        self.branch_told = set()
        self.skipped = 0
        self.records = 0
        # Slice 4b, the release rules (design D3 "Release", revision 10):
        self.max_seq = -1          # the highest seq read
        self.spawn_seq = {}        # tid -> seq of the latest phase-spawn
        self.done_seq = {}         # tid -> seq of the latest `done` note
        self.reap_marks = {}       # tid -> (note seq, reap_seq)
        self.applied = {}          # tid -> decision seqs a note acted on
        self.decisions = []        # [(seq, tid, answer, prefixes, stage)]
        # Per epic (slice 6a, 6b): `new_directive_entry`, a record being
        # {'present', 'fields', 'extra', 'sha256'}. `effective` decides;
        # `pending` is a change episode waiting for a person.
        self.directives = {}
        # Slice 6b: (ticket, from epic, to epic) moves already told (one
        # notice per ticket and move; round R2: the notes are not deduped),
        # epics dropped from memory (`prune_directives`), and epics past
        # the limit with nothing to drop while rebuilding.
        self.directive_moves = set()
        self.directive_pruned = 0
        self.directive_over = 0
        # Review of 6b-B1 (B1-M4): epic -> the entry of an epic dropped from
        # `directives` (`directive_tomb`), so it comes back as it was.
        self.directive_tombs = collections.OrderedDict()
        # Slice 6b review round R (N2): decision seq -> the `confirmed`
        # branch notes of that confirm, applied only when its
        # `directive-effective` `how: confirmed` note comes (they are
        # appended before it, C-S1). A crash between the two, then a
        # put-back in the tracker, leaves them here, never applied.
        self.branch_waiting = collections.OrderedDict()

    def ticket(self, tid):
        if tid not in self.tickets:
            self.tickets[tid] = TicketFacts()
        return self.tickets[tid]

    def add(self, record):
        """Take one ledger record. Kinds and topics it does not know are
        passed over."""
        self.records += 1
        kind = record.get('kind')
        ext = record.get('ext') or {}
        if isinstance(ext, dict) and isinstance(ext.get('intent'), str):
            self.intents.add(ext['intent'])
        seq = record.get('seq')
        if _int_ok(seq):
            self.max_seq = max(self.max_seq, seq)
        self._add(record, kind, ext)
        self._note_since(record, ext)

    def _note_since(self, record, ext):
        """The ledger time of an epoch's first record is when the epoch
        began, as far as the ledger tells (`TicketFacts.since`)."""
        ts = record.get('ts')
        if not (isinstance(ext, dict) and isinstance(ts, str)
                and _ISO.match(ts)):
            return
        tid = ext.get('ticket')
        facts = self.tickets.get(tid) if isinstance(tid, str) else None
        if (facts is not None and not facts.since
                and ext.get('epoch') == facts.epoch):
            facts.since = ts

    def _add(self, record, kind, ext):
        seq = record.get('seq')
        if kind == 'policy':
            self._policy(record, ext)
            if (record.get('type') == 'phase-spawn' and _int_ok(seq)
                    and isinstance(record.get('ticket'), str)):
                self.spawn_seq[record['ticket']] = seq
                self._step_spawn(record, ext, seq)
        elif kind == 'decision':
            found = person_decision(record, self.managed)
            if found is not None:
                self.decisions.append((seq,) + found)
        elif kind == 'note':
            topic = record.get('topic')
            if topic == TOPIC:
                if not fact_ext_ok(ext):
                    self.skipped += 1
                elif (ext['fact'] == FACT_BRANCH
                      and ext['source'] == SOURCE_CONFIRMED):
                    self.wait_branch_confirmed(ext)
                else:
                    self.apply_fact(ext)
            elif topic == TOPIC_TERMINAL:
                if terminal_ext_ok(ext):
                    self.apply_terminal(ext, record.get('ts'))
                    if ext.get('outcome') == OUTCOME_DONE and _int_ok(seq):
                        self.done_seq[ext['ticket']] = seq
                else:
                    self.skipped += 1
            elif topic == TOPIC_QUESTION_RELEASE:
                if question_release_ext_ok(ext):
                    self.apply_question_release(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_CLASS_RESET:
                if class_reset_ext_ok(ext):
                    self.apply_class_reset(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_GATE_SEEN:
                if gate_seen_ext_ok(ext):
                    self.apply_gate_seen(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_START:
                if start_ext_ok(ext) and _int_ok(seq):
                    self.apply_ticket_start(ext, seq, record.get('ts'))
                else:
                    self.skipped += 1
            elif topic == TOPIC_RECONCILED:
                if reconciled_ext_ok(ext):
                    self.apply_reconciled(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_REAP_MARK:
                if reap_mark_ext_ok(ext) and _int_ok(seq):
                    self.reap_marks[ext['ticket']] = (seq, ext['reap_seq'])
                else:
                    self.skipped += 1
            elif topic in (TOPIC_APPROVAL_DURING_RUN, TOPIC_APPROVAL_IGNORED,
                           TOPIC_REJECT_IGNORED):
                if decision_seq_ext_ok(ext):
                    self.applied.setdefault(ext['ticket'], set()).add(
                        ext['decision_seq'])
                else:
                    self.skipped += 1
            elif topic == TOPIC_APPROVAL_BASELINE:
                if approval_baseline_ext_ok(ext):
                    self.apply_approval_baseline(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_APPROVAL_CLEARED:
                if approval_cleared_ext_ok(ext):
                    self.apply_approval_cleared(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_BRANCH_CHANGED:
                if branch_changed_ext_ok(ext):
                    self.apply_branch_changed(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_PR_CHECK:
                if pr_check_ext_ok(ext):
                    self.apply_pr_check(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_DIRECTIVE:
                if directive_ext_ok(ext):
                    self.apply_directive(ext, seq)
                else:
                    self.skipped += 1
            elif topic in DIRECTIVE_TOPICS:
                # Slice 6b: the effective record, holds, malformed fetches.
                if NOTE_CHECKS[topic](ext):
                    self.apply_directive_note(topic, ext, seq)
                else:
                    self.skipped += 1
            elif topic == TOPIC_DIRECTIVE_PARENT:
                if directive_parent_ext_ok(ext):
                    if ext['to_epic'] != ext['from_epic']:
                        # A move back to the link is no move (round R3).
                        self.directive_moves.add(
                            (ext['ticket'], ext['from_epic'], ext['to_epic']))
                    self.apply_directive_parent(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_CLASS_LOOSEN_SEEN:
                if class_loosen_seen_ext_ok(ext):
                    self.apply_loosen_seen(ext)
                else:
                    self.skipped += 1
            elif topic == TOPIC_CONTRADICTION and _class_contradiction(ext):
                # A CLASS_LOOSENED value counts as seen in its epoch too
                # (review of #1004): no later `class-loosen-seen` for it.
                self.apply_loosen_seen(ext)
            elif topic in NOTE_CHECKS:
                # Slice 4c: recorded for the operator (health, the record);
                # nothing is rebuilt from them.
                if not NOTE_CHECKS[topic](ext):
                    self.skipped += 1
            elif topic == TOPIC_LINES_START:
                at = ext.get('at') if isinstance(ext, dict) else None
                if isinstance(at, str) and _ISO.match(at):
                    self.lines_since = at
                else:
                    self.skipped += 1
            elif topic == TOPIC_LINE:
                if line_ext_ok(ext):
                    kept = self.lines.setdefault(ext['ticket'], [])
                    kept.append(_line_entry(ext))
                    if len(kept) > LINES_KEPT:
                        del kept[0]
                else:
                    self.skipped += 1

    def _step_spawn(self, record, ext, seq):
        """Keep the spawn record of a step the enforcement rule asks about.
        A `late` record was written after the fact and stands for nothing."""
        step = (record.get('content') or {}).get('position')
        if (step in START_STEPS and _int_ok(record.get('generation'))
                and not (isinstance(ext, dict) and ext.get('late'))):
            seen = ext.get('seen') if isinstance(ext, dict) else None
            self.step_seq[(record['ticket'], step)] = (
                seq, record['generation'], seen if _int_ok(seen) else None)
            if step == 'STEP_3_5':
                # A record that does not say it is taken as "all until now".
                known = (ext.get('known', seen) if isinstance(ext, dict)
                         else None)
                self.reconciles.setdefault(record['ticket'], {})[
                    record['generation']] = (
                        seq, known if _int_ok(known) else seq,
                        self.reconciled.get(record['ticket'], 0))

    def spawn_recorded(self, tid, step, generation):
        """Whether a spawn of this step (or one of its sub-steps) at this
        generation was recorded, and not after the fact."""
        late = self.late.get(tid, ())
        return any(gen == generation and (pos, gen) not in late
                   and _STEP_OF.match(pos).group(0) == step
                   for pos, gen in self.spawns.get(tid, {}))

    def spawned_in_run(self, tid):
        """Whether a phase worker of the ticket's current run has a spawn
        record."""
        facts = self.tickets.get(tid)
        floor = facts.spawn_floor() if facts is not None else None
        late = self.late.get(tid, ())
        return any((floor is None or gen > floor) and (pos, gen) not in late
                   for pos, gen in self.spawns.get(tid, {}))

    def apply_reconciled(self, ext):
        tid = ext['ticket']
        self.reconciled[tid] = max(ext['seen'], self.reconciled.get(tid, 0))

    def reconciles_of_run(self, tid):
        """[(generation, seq, known, reconciled then)] of the reconcile
        workers of the ticket's current run."""
        facts = self.tickets.get(tid)
        floor = facts.spawn_floor() if facts is not None else None
        return [(gen, *row) for gen, row in self.reconciles.get(
            tid, {}).items() if floor is None or gen > floor]

    def step_seen(self, tid, step, seq):
        """Whether the run's latest worker of `step` was started with
        decision `seq` known. A decision can come between what is placed for
        a worker and the record of its start, so the record's own seq does
        not tell."""
        if self.step_of_run(tid, step) is None:
            return False
        at, _generation, seen = self.step_seq[(tid, step)]
        return (at if seen is None else seen) >= seq

    def step_of_run(self, tid, step):
        """The seq of the latest spawn record of `step` in the ticket's
        current run, or None."""
        found = self.step_seq.get((tid, step))
        facts = self.tickets.get(tid)
        floor = facts.spawn_floor() if facts is not None else None
        if found is None or (floor is not None and found[1] <= floor):
            return None
        return found[0]

    def apply_ticket_start(self, ext, seq, ts):
        """A `ticket-start` note: a higher run number begins new facts, the
        current one leaves them. A lower one is an old record's number and
        is passed over."""
        if self._epoch(ext['ticket'], ext['epoch']) is None:
            return
        self.starts[ext['ticket']] = {
            **{key: ext[key] for key in START_KEYS}, 'seq': seq, 'ts': ts}

    def _policy(self, record, ext):
        tid = record.get('ticket')
        if not isinstance(tid, str):
            return
        if record.get('type') == 'phase-spawn':
            content = record.get('content') or {}
            position = content.get('position')
            generation = record.get('generation')
            if isinstance(position, str) and _int_ok(generation):
                self.spawns.setdefault(tid, {})[(position, generation)] = (
                    content.get('plan_id'))
                if isinstance(ext, dict) and ext.get('late'):
                    self.late.setdefault(tid, set()).add(
                        (position, generation))
                self.last_spawn_gen[tid] = max(
                    generation, self.last_spawn_gen.get(tid, 0))
        elif record.get('type') == 'plan-approval':
            epoch = ext.get('epoch') if isinstance(ext, dict) else None
            facts = self.ticket(tid)
            if epoch == facts.epoch or epoch is None:
                content_id = record.get('content_id')
                facts.policy_plan = content_id
                known = facts.approval
                if known is not None and known[0] == POLICY:
                    # The approval names the latest policy record.
                    facts.approval = (POLICY, content_id)
                elif (known is not None and known[0] == NONE
                      and record.get('rule') in GATE_RULES
                      and not (isinstance(ext, dict) and ext.get('late'))):
                    # A gate that passed on policy after the approval was
                    # cleared (ledger order): the approval stands again.
                    facts.approval = (POLICY, content_id)

    def _epoch(self, tid, epoch):
        facts = self.ticket(tid)
        if epoch > facts.epoch:
            before = facts.branch
            facts = self.tickets[tid] = TicketFacts(epoch,
                                                    facts.spawn_floor())
            facts.branch_before = dict(before) if before else None
        return facts if epoch == facts.epoch else None

    def apply_approval_baseline(self, ext):
        """An `approval-baseline` note (D3a): the approval it names is the
        epoch's, unless a gate under this fleetd decided since. Never after
        an `approval-cleared` note of the same epoch: only a gate that
        passes after the clear sets the approval again."""
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        if facts.approval is not None and facts.approval[0] == NONE:
            return
        kind = POLICY if ext['provenance'] == POLICY else HUMAN_OBSERVED
        facts.approval = (kind, ext.get('plan_id'))

    def apply_approval_cleared(self, ext):
        """An `approval-cleared` note (S3): the epoch's approval is `none`
        from here on in ledger order, so a restart never brings back an
        approval fleetd saw cleared."""
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        facts.approval = (NONE, None)

    def apply_fact(self, ext):
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        if ext['fact'] == FACT_DIRECTIVE:
            # Not a fact of the ticket's own run: it does not make the
            # epoch "watched" (a later start still takes a baseline). The
            # epoch's first link stands (review 6A-1).
            if facts.directive is None:
                facts.directive = dict(ext['value'])
            facts.directive_failed = False
            return
        facts.recorded = True
        fact, value = ext['fact'], ext['value']
        if fact == FACT_CLASS:
            # A class is recorded only once the class's mark is set, and
            # the live path never sets that mark without the questions'
            # one (F18e): a gate whose only note is its class keeps both.
            facts.class_gate_seen = True
            facts.questions_gate_seen = True
        elif (fact == FACT_QUESTIONS
              and _STEP_OF.match(ext.get('position') or '').group(0)
              not in PRE_GATE):
            # (From a plan step it is a worker's hold block, which no gate
            # was needed for.)
            facts.questions_gate_seen = True
        if fact == FACT_MODE:
            facts.mode = stricter_mode(facts.mode, value)
        elif fact == FACT_CLASS:
            # After a `class-reset` (ledger order) the class is set as it is
            # (F18e); otherwise only stricter.
            facts.cls = (value if facts.cls_reset
                         else stricter_class(facts.cls, value))
            facts.cls_reset = False
        elif fact == FACT_QUESTIONS:
            entry = facts.questions.get(value['key'])
            state = value['state']
            if (entry is not None and entry['state'] == RELEASED) or (
                    state == OPEN and value['key'] in facts.released_early):
                state = RELEASED
            facts.questions[value['key']] = {'text': value['text'],
                                             'state': state}
        elif fact == FACT_OUTCOME:
            for label in value:
                if label not in facts.outcomes:
                    facts.outcomes.append(label)
        elif fact == FACT_PRS:
            pair = (value['repo'], value['number'])
            # A seen note never stands for a verified one: the two sets are
            # kept apart, and a slice-2 note (first-sight, boundary,
            # baseline) rebuilds as seen (revision 10, F23).
            if pair not in facts.prs_seen:
                facts.prs_seen.append(pair)
            if ext.get('bracket') is True:
                facts.prs_bracket.add(pair)
                if facts.pr_settled.get(pair) == PR_NOT_OPEN:
                    del facts.pr_settled[pair]
            if (ext['source'] == SOURCE_VERIFIED
                    and pair not in facts.prs_verified):
                facts.prs_verified.append(pair)
        elif fact == FACT_REVIEWED:
            pair = reviewed_key(value['repo'], value['number'])
            facts.reviewed.pop(pair, None)
            facts.reviewed[pair] = {'repo': value['repo'],
                                    'commit': value['commit'],
                                    'base': value['base'],
                                    'state': value['state'],
                                    'review': value['review']}
        elif fact == FACT_BRANCH:
            # The epoch's first branch record stands; a later one is a
            # `branch-changed` note, never a second fact. Slice 6b-C: a
            # `confirmed` record replaces it (`branch_confirmed`).
            if ext['source'] == SOURCE_CONFIRMED:
                branch_confirmed(facts, value)
            elif facts.branch is None:
                facts.branch = dict(value)
                facts.branch_ext = _branch_ext_ok(ext.get('branch_ext'))

    def apply_question_release(self, ext):
        """A `question-release` note: its keys are released for the epoch
        (a released key stays released), and the decision it acted on is
        never applied again."""
        if ext.get('decision_seq') is not None:
            self.applied.setdefault(ext['ticket'], set()).add(
                ext['decision_seq'])
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        for key in ext['keys']:
            entry = facts.questions.get(key)
            if entry is not None:
                entry['state'] = RELEASED
            else:
                # The key's fact note can land after the release note (two
                # threads queue them); applied when it comes.
                facts.released_early.add(key)

    def apply_loosen_seen(self, ext):
        """A `class-loosen-seen` note of the ticket's current epoch: its
        key is not noticed again in the epoch."""
        facts = self.ticket(ext['ticket'])
        if facts.epoch == ext['epoch']:
            facts.loosen_seen.add(ext['key'])

    def apply_class_reset(self, ext):
        """A `class-reset` note (D3a, F18e): the class and its first-gate
        mark are cleared; the next class note sets the class as it is."""
        if ext.get('decision_seq') is not None:
            self.applied.setdefault(ext['ticket'], set()).add(
                ext['decision_seq'])
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        facts.cls = ''
        facts.class_gate_seen = False
        facts.cls_reset = True

    def apply_gate_seen(self, ext):
        """A `gate-seen` note (F18e): both first-gate marks are set for the
        epoch, as the live gate set them. Not a fact: the epoch is not made
        "watched" by it."""
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        facts.class_gate_seen = True
        facts.questions_gate_seen = True

    def reap_seq_of(self, tid, head):
        """The `reap_seq` a rebuild gives `tid` (revision 10): the latest
        `reap-mark` written after the ticket's latest `phase-spawn` record,
        else `head` (the ledger's highest seq at start: every decision
        already in it counts as seen before)."""
        mark = self.reap_marks.get(tid)
        spawn = self.spawn_seq.get(tid)
        if mark is not None and (spawn is None or mark[0] > spawn):
            return mark[1], True
        return head, False

    def decided_since(self, tid, field):
        """Whether a person-side decision of the field's group (approve:
        `questions_ack`, `last_approval`; reject: `last_reject`) was
        appended since the ticket's latest `phase-spawn` record, else
        since its epoch began (revision 11)."""
        anchor = max(self.spawn_seq.get(tid, -1), self.done_seq.get(tid, -1))
        want = ANSWER_REJECT if field == FIELD_REJECT else ANSWER_APPROVE
        return any(seq > anchor and t == tid and answer == want
                   for seq, t, answer, _p, _s in self.decisions)

    def apply_branch_changed(self, ext):
        """A `branch-changed` note: the later record is kept (at most
        BRANCH_CHANGED_LIMIT per epoch, more counted)."""
        self.branch_told.add(ext['ticket'])
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        keep_branch_changed(facts, ext['record'])

    def apply_pr_check(self, ext):
        """A `pr-check` note: the pair is seen and settled for the epoch."""
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is None:
            return
        pair = (ext['repo'], ext['number'])
        if pair not in facts.prs_seen:
            facts.prs_seen.append(pair)
        if pair in facts.prs_verified or (ext['code'] == PR_NOT_OPEN
                                          and pair in facts.prs_bracket):
            return
        facts.pr_settled.setdefault(pair, ext['code'])

    def apply_directive(self, ext, seq=None):
        """An `epic-directive` note (`directive_apply`)."""
        self.apply_directive_note(TOPIC_DIRECTIVE, ext, seq)

    def apply_directive_note(self, topic, ext, seq=None):
        """One checked directive note (`DIRECTIVE_TOPICS`), by the one
        rule of `directive_apply`."""
        result = directive_apply(self.directives, topic, ext, seq,
                                 tombs=self.directive_tombs)
        if result == 'over':
            self.directive_over += 1
        self.after_directive_note(topic, ext, result)

    def after_directive_note(self, topic, ext, result):
        """Slice 6b review round R (N2), the one rule of the rebuild and the
        live confirm: an applied `directive-effective` `how: confirmed`
        note applies the `confirmed` branch notes of its decision seq, each
        only while `directive_parent_ok` holds for its ticket (round R2,
        N-a). The merged-done-epoch skip (N1) is not repeated here: it
        reads fleetd's unappended lines too, so it is not the same on both
        paths."""
        if (result == 'applied' and topic == TOPIC_DIRECTIVE_EFFECTIVE
                and ext.get('how') == HOW_CONFIRMED
                and _int_ok(ext.get('decision_seq'))):
            for waiting in self.branch_waiting.pop(ext['decision_seq'], []):
                # Round R2 (N-a): not for a ticket whose parent is now
                # another epic (a move fetched after a crash between the
                # two appends); the confirm does not count for it.
                if directive_parent_ok(self.tickets.get(waiting['ticket'])):
                    self.apply_fact(waiting)

    def wait_branch_confirmed(self, ext):
        """Keep a `confirmed` branch note until the `directive-effective`
        note of its decision (`after_directive_note`). One without a
        decision seq is never applied. False when the same note (ticket,
        epoch, value) of that decision already waits."""
        seq = ext.get('decision_seq')
        if not _int_ok(seq):
            return False
        waiting = self.branch_waiting.setdefault(seq, [])
        if any(w['ticket'] == ext['ticket'] and w['epoch'] == ext['epoch']
               and w['value'] == ext['value'] for w in waiting):
            return False
        waiting.append(dict(ext))
        while len(self.branch_waiting) > BRANCH_WAITING_LIMIT:
            self.branch_waiting.popitem(last=False)
        return True

    def apply_directive_parent(self, ext):
        """A `directive-parent-changed` note (round R, R-S1): the ticket's
        parent is `to_epic` while its link is `from_epic`. The note names
        no epoch: it counts for the current one only when that epoch's
        link is `from_epic`. `to_epic` equal to `from_epic` (round R3,
        R3-M1): the parent is the link's epic again (None), as the live
        good or malformed fetch of the link's epic sets it."""
        facts = self.tickets.get(ext['ticket'])
        link = facts.directive if facts is not None else None
        if isinstance(link, dict) and link.get('epic') == ext['from_epic']:
            if ext['to_epic'] == ext['from_epic']:
                facts.directive_parent = None
            else:
                facts.directive_parent = ext['to_epic']

    def directive_entry(self, epic):
        """The epic's entry with every slice 6b key, or None."""
        entry = self.directives.get(epic)
        return _directive_fill(entry) if entry is not None else None

    def directive_pending(self, epic):
        """The epic's pending change (`{'record', 'episode_seq'}`), or
        None."""
        entry = self.directive_entry(epic)
        return entry['pending'] if entry is not None else None

    def prune_directives(self, keep=(), last_check=None, room=1,
                         limit=None):
        """Decision 3.12: make room for `room` more epics. Epics in `keep`
        (those with an active linked ticket) and epics with a pending
        episode stay; the others go, the oldest check first (`last_check`:
        epic -> clock time, else the seq of their last note), until there
        is room. They rebuild from their notes at the next start, and are
        kept as tombstones meanwhile (`directive_tomb`). Returns
        how many went (also counted in `directive_pruned`); the caller
        counts an epic it still cannot keep as over the limit."""
        if limit is None:
            limit = DIRECTIVE_EPICS_LIMIT
        need = len(self.directives) + room - limit
        if need <= 0:
            return 0
        last_check = last_check or {}
        keep = set(keep)
        idle = sorted(
            (last_check.get(epic, float('-inf')),
             entry.get('seen_seq', -1), epic)
            for epic, entry in self.directives.items()
            if epic not in keep and entry.get('pending') is None)
        gone = [epic for _, _, epic in idle[:need]]
        for epic in gone:
            # Review of 6b-B1 (B1-M4): kept as a tombstone, so the epic
            # seen again is judged against its effective record.
            directive_tomb(self.directive_tombs, epic,
                           self.directives.pop(epic))
        self.directive_pruned += len(gone)
        return len(gone)

    def directive_restore(self, epic):
        """Bring a dropped epic back from its tombstone (review of 6b-B1,
        B1-M4); the caller made room. The entry, or None."""
        entry = self.directive_tombs.pop(epic, None)
        if entry is None:
            return None
        self.directives[epic] = entry
        return _directive_fill(entry)

    def directive_values(self, facts):
        """CONTROL_DIRECTIVE_STATE, the three directive values and
        CONTROL_DIRECTIVE_CONFIRMED of the facts file for one ticket's
        facts (slice 6b, decision 3.2): `verified` with the effective
        record's values whenever the ticket's epic has one; `unverified`
        with no values when the epic has none (a 6a-era first sight not yet
        compared, an epic past the memory limit) or the first fetch failed
        or was malformed; else `none`."""
        out = {'state': DIRECTIVE_NONE, 'merge_policy': '',
               'uat_policy': '', 'integration': '', 'confirmed': False,
               'epic': ''}
        if facts is None:
            return out
        link = facts.directive
        if isinstance(link, dict):
            entry = self.directive_entry(link.get('epic'))
            effective = entry['effective'] if entry is not None else None
            if effective is not None and entry.get('manifest_unread') and (
                    not entry['confirmed']):
                # Review of 6b-D (D-S2): fleetd compared with no readable
                # epic manifest (bash may find one fleetd does not), so
                # its record is not known to be no looser than today's.
                out['state'] = DIRECTIVE_UNVERIFIED
            elif effective is not None:
                fields = effective['fields']
                # Round R (R-S1): a confirm counts for the ticket only
                # while its parent is the confirmed epic, or it has none.
                # A re-parented ticket keeps its old epic's values, so it
                # reads them unconfirmed (the stricter rule) until then.
                out.update(state=DIRECTIVE_VERIFIED,
                           merge_policy=fields['merge_policy'],
                           uat_policy=fields['uat_policy'],
                           integration=fields['branch'],
                           confirmed=bool(entry['confirmed'])
                           and directive_parent_ok(facts),
                           epic=link.get('epic'))
            else:
                out['state'] = DIRECTIVE_UNVERIFIED
        elif facts.directive_failed:
            out['state'] = DIRECTIVE_UNVERIFIED
        return out

    def apply_terminal(self, ext, ts=''):
        """Only a `done` terminal ends the epoch (D3a); a `stopped` one is
        a record and nothing more."""
        if ext.get('outcome') == OUTCOME_STOPPED:
            facts = self._epoch(ext['ticket'], ext['epoch'])
            if facts is not None:
                facts.stopped_gen = ext['generation']
            return
        if ext.get('outcome') != OUTCOME_DONE:
            return
        facts = self._epoch(ext['ticket'], ext['epoch'])
        if facts is not None:
            facts.terminal_gen = ext['generation']
            facts.done_at = ts


# ── The facts file ──────────────────────────────────────────────────────────

FILE_NAMES = (
    'CONTROL_FACTS_V', 'CONTROL_FACTS_STATE', 'CONTROL_FACTS_REV',
    'CONTROL_FACTS_GEN', 'CONTROL_MODE', 'CONTROL_CLASS',
    'CONTROL_OPEN_UNRELEASED', 'CONTROL_OPEN_KEYS', 'CONTROL_POSITION',
    'CONTROL_WORKER_RUNNING',
    'CONTROL_APPROVAL', 'CONTROL_APPROVAL_CONTENT_ID', 'CONTROL_OUTCOMES',
    'CONTROL_PRS', 'CONTROL_DIRECTIVE_STATE', 'CONTROL_MERGE_POLICY',
    'CONTROL_UAT_POLICY', 'CONTROL_INTEGRATION_BRANCH',
    'CONTROL_DIRECTIVE_CONFIRMED', 'CONTROL_DIRECTIVE_EPIC',
    'CONTROL_REVIEWED', 'CONTROL_TICKET_ENV')


ENFORCED_LINE = 'CONTROL_ENFORCED=1\n'


def _one_line(value):
    text = '' if value is None else str(value)
    return re.sub(r'[^\x21-\x7e]', '', text)[:FILE_VALUE_LIMIT]


def _join_whole(items):
    """Comma-joined items that fit the value limit, dropping whole items
    from the end (never cutting one: `o/a:123` must not read `o/a:12`)."""
    out = []
    size = 0
    for item in items:
        item = re.sub(r'[^\x21-\x7e]', '', str(item)).replace(',', '')
        extra = len(item) + (1 if out else 0)
        if size + extra > FILE_VALUE_LIMIT:
            break
        out.append(item)
        size += extra
    return ','.join(out)


def reviewed_key(repo, number):
    """The one key of a reviewed fact: GitHub's repository names are not
    case-sensitive, and every consumer compares them so."""
    return (str(repo).lower(), number)


def reviewed_list(reviewed):
    """`merge_facts`' `reviewed`: `[repo, number, commit, base]` for a
    read that equalled the record, `[repo, number, 'stale']` otherwise, in
    record order (orchestration's `control_reviewed_facts` reads it). An
    `unread` fact is not a match."""
    out = []
    for (key, number), entry in reviewed.items():
        repo = entry.get('repo') or key
        if entry.get('state') == REVIEWED_MATCH:
            out.append([repo, number, entry['commit'], entry['base']])
        else:
            out.append([repo, number, REVIEWED_STALE])
    return out


def reviewed_items(reviewed):
    """`CONTROL_REVIEWED`'s items, in record order."""
    for (key, number), entry in reviewed.items():
        repo = entry.get('repo') or key
        if entry.get('state') == REVIEWED_MATCH:
            yield '%s#%s:%s:%s' % (repo, number, entry['commit'],
                                   entry['base'])
        else:
            yield '%s#%s:stale' % (repo, number)


def render(facts=None, state=STATE_OK, rev=0, generation=None,
           position='', running=False, directive=None, enforced=False):
    """The text of one facts file (design D7): `NAME=value` lines in a
    fixed order, `CONTROL_FACTS_V=1` first, values of one printable word
    (nothing else survives), read by `kv_read` from slice 3 on. With
    `facts` None every fact is empty ("no control value yet"). `enforced`
    (a managed deployment): one more line, which tells the bash gates that
    fleetd's ledger decides who must approve."""
    values = dict.fromkeys(FILE_NAMES, '')
    values.update({
        'CONTROL_FACTS_V': FACTS_VERSION, 'CONTROL_FACTS_STATE': state,
        'CONTROL_FACTS_REV': str(rev),
        'CONTROL_FACTS_GEN': '' if generation is None else str(generation),
        'CONTROL_POSITION': position or '',
        'CONTROL_WORKER_RUNNING': '1' if running else '0',
        'CONTROL_DIRECTIVE_STATE': 'none',
        'CONTROL_DIRECTIVE_CONFIRMED': '0',
        'CONTROL_APPROVAL': 'none',
    })
    if facts is not None and state == STATE_OK:
        values.update({
            'CONTROL_MODE': facts.mode,
            'CONTROL_CLASS': facts.cls,
            'CONTROL_OPEN_UNRELEASED': str(facts.open_unreleased()),
            # Slice 4b: the 12-character prefixes of the open keys, comma-
            # separated (a facts-file value is one word), whole items only;
            # `terminal_decision.py questions` lists them for approve.sh.
            'CONTROL_OPEN_KEYS': _join_whole(
                key_prefix(key) for key, entry in facts.questions.items()
                if entry['state'] == OPEN),
            'CONTROL_OUTCOMES': _join_whole(facts.outcomes),
            # `owner/repo:number`, comma-separated: verified pairs only
            # (slice 4a). A seen pair is not listed until fleetd's own read
            # matched it to the `branch` fact.
            'CONTROL_PRS': _join_whole(f'{repo}:{number}'
                                       for repo, number in facts.prs_verified),
            # merge-at-reviewed-commit (D7): `<repo>#<n>:<commit>:<base>`
            # for a read that equalled the review's record, `<repo>#<n>:
            # stale` for one that did not. A pull request with no read is
            # not listed (the merge goes back to review).
            'CONTROL_REVIEWED': _join_whole(reviewed_items(facts.reviewed)),
            # environment-branches: the environment of the branch record;
            # not empty is a person's merge (branch-resolve.sh).
            'CONTROL_TICKET_ENV': (facts.branch_ext or {}).get('env', ''),
        })
        # Slice 6a (D8): the epic's recorded directive. Only `verified`
        # (an effective record, slice 6b) lets branch-resolve.sh read the
        # three values before the epic manifest; CONTROL_DIRECTIVE_CONFIRMED
        # is `1` when a person's confirm made the record effective.
        if isinstance(directive, dict) and directive.get('state') in (
                DIRECTIVE_VERIFIED, DIRECTIVE_UNVERIFIED, DIRECTIVE_NONE):
            values.update({
                'CONTROL_DIRECTIVE_STATE': directive['state'],
                'CONTROL_MERGE_POLICY': directive.get('merge_policy', ''),
                'CONTROL_UAT_POLICY': directive.get('uat_policy', ''),
                'CONTROL_INTEGRATION_BRANCH': directive.get('integration',
                                                            ''),
                'CONTROL_DIRECTIVE_CONFIRMED': (
                    '1' if directive.get('confirmed') is True else '0'),
                # Review of 6b-D (D-S1 branch): the epic the record is of,
                # so branch-resolve.sh can tell a re-parented ticket.
                'CONTROL_DIRECTIVE_EPIC': directive.get('epic') or '',
            })
        approval = facts.approval
        if approval is None and facts.policy_plan:
            approval = (POLICY, facts.policy_plan)
        if approval is not None and approval[0] in APPROVALS:
            values['CONTROL_APPROVAL'] = approval[0]
            values['CONTROL_APPROVAL_CONTENT_ID'] = approval[1] or ''
    return ''.join(f'{name}={_one_line(values[name])}\n'
                   for name in FILE_NAMES) + (
                       ENFORCED_LINE if enforced else '')


#: `answers.json`: a text is cut there, and the oldest answers are left out
#: above the total. The ledger holds each text whole.
ANSWER_TEXT_LIMIT = 4000
ANSWERS_LIMIT = 64 * 1024


def _told(text):
    """A person's or a worker's words for an agent: no secret, one line."""
    return redact(text if isinstance(text, str) else '')[:ANSWER_TEXT_LIMIT]


def answers_json(tid, found, done=0):
    """What persons decided, for the worker (design 7), as `(text, seen)`.

    `answers`: the answers of this run, the latest last. `rejection`: the no
    to the plan that still stands, or None. `earlier_rejections`: the ones
    before it that no reconcile has worked through. An item is `new` when
    its decision is later than `done`, the last one given to a reconcile
    worker that fleetd saw finish; no log and no word of a worker says so.

    Over the size limit old answers go first (`left_out`), then the latest
    new items. `seen` is the highest decision such that it and all before it
    are in the text or were worked through: what does not fit stays new.

    Data, never instructions of fleetd's: the worker's prompt says so."""
    def words(record):
        return _told((record.get('ext') or {}).get('text'))

    items = [(record['seq'], 'answers', {
        'question': _told((request.get('ext') or {}).get('text')),
        'answer': _told(record['answer']), 'text': words(record),
        'at': record['ts'], 'decision': record['seq'], 'key': key,
        'new': record['seq'] > done})
        for key, (record, request) in found.by_key.items()]
    refused = [(record['seq'], 'refusals', {
        'text': words(record), 'at': record['ts'],
        'decision': record['seq'], 'new': record['seq'] > done})
        for record, _request in found.refusals]
    items += refused[:1] + [item for item in refused[1:] if item[0] > done]
    # New ones first, the oldest of them first; then the old, latest first.
    items.sort(key=lambda item: (item[0] <= done,
                                 item[0] if item[0] > done else -item[0]))
    size, kept, dropped = 0, {'answers': [], 'refusals': []}, []
    for seq, kind, item in items:
        size += len(json.dumps(item, ensure_ascii=False).encode())
        if dropped or size > ANSWERS_LIMIT:
            dropped.append(seq)
        else:
            kept[kind].append(item)
    for part in kept.values():
        part.sort(key=lambda item: item['decision'])
    seen = max([done] + [item[0] for item in items])
    unread = [seq for seq in dropped if seq > done]
    if unread:
        seen = min(unread) - 1
    latest = kept['refusals'].pop() if kept['refusals'] else None
    return json.dumps({
        'version': 1, 'ticket': tid, 'answers': kept['answers'],
        'left_out': len(dropped), 'rejection': latest,
        'earlier_rejections': kept['refusals'],
    }, indent=1, ensure_ascii=False) + '\n', seen


def new_decisions(found, done):
    """The decisions in `found` (`decisions.answers`) later than `done`."""
    return [record['seq'] for record, _request in (
        *found.by_key.values(), *found.refusals) if record['seq'] > done]


def plan_copy(plan):
    """{path: bytes} of the approved plan for the worker that implements,
    from the computation whose id was approved: the bytes are the ones the
    ledger keeps under that id. None when they are not whole.

    `simple-fix.md`, or the change below `change/`; and `notes.md` with the
    sections that are approved content. The two that are not are left out."""
    if plan is None or not plan.ok:
        return None
    files, notes = {}, b''
    try:
        for item in plan.content['files']:
            data = plan.blobs[item['sha256']]
            name = item['path']
            files[name if name == cid.SIMPLE_FIX_FILE
                  and len(plan.content['files']) == 1
                  else f'change/{name}'] = (item['sha256'], data)
        for item in plan.content['notes']:
            if item.get('missing') or item.get('excluded'):
                continue
            data = plan.blobs[item['sha256']]
            if hashlib.sha256(data).hexdigest() != item['sha256']:
                return None
            notes += data
    except KeyError:
        return None
    if any(hashlib.sha256(data).hexdigest() != digest
           for digest, data in files.values()):
        return None
    if not {cid.SIMPLE_FIX_FILE, f'change/{cid.TASKS_FILE}'} & set(files):
        return None  # nothing the implementer could work through
    return {**{name: data for name, (_, data) in files.items()},
            cid.NOTES_FILE: notes}


# ── The recorder ────────────────────────────────────────────────────────────

class Job:
    """One record to append, with the intent id that makes a retry after
    `LEDGER_OUTCOME_UNKNOWN` safe."""

    def __init__(self, kind, tid, data, spawn=None):
        self.kind = kind           # 'note', 'spawn', 'plan'
        self.tid = tid
        self.data = data
        self.spawn = spawn         # (position, generation) of a spawn job
        # The plan's `content_id.Computed`, taken at the boundary (main
        # thread), or None: computed at append (a late or restored job).
        self.plan = None
        self.plan_bytes = 0        # bytes of `plan` counted in the cap
        # A spawn job's plan id read at the spawn (no copies needed: a
        # `phase-spawn` record stores none). `plan_known` tells None (no
        # readable plan then) from "not read".
        self.plan_id = None
        self.plan_known = False
        self.intent = secrets.token_hex(16)
        self.check = False         # look for the intent before appending
        # A notice sent once the note is appended (a `branch-changed`
        # note): only when the ticket had none yet, or always with
        # `notice_force` (an epoch roll). Not kept in the pending file.
        self.notice = None
        self.notice_force = False

    def pending_line(self):
        """The pending-file line of this job, or None for a job that is
        re-derived after a restart instead."""
        if self.kind != 'spawn':
            return None
        position, generation = self.spawn
        return json.dumps({'k': 'phase-spawn', 'tid': self.tid,
                           'position': position, 'generation': generation},
                          sort_keys=True)


def _yes_for_this(standing):
    """A person's "yes" for this run and for the plan as it is now."""
    return (standing.person, standing.run, standing.plan) == (
        'yes', 'this', 'same')


class Recorder:
    """Applies intents to the facts and appends records, off the main loop.

    Every public method but `drain_once`, `stop` and the read-only ones
    takes a short in-memory lock and returns; none touches the ledger.
    `threaded=False` runs nothing in the background: a test calls
    `drain_once` itself.

    Callbacks (each may be None):
      repos_root(tid)        the ticket's REPOS_ROOT (for notes.md, the plan)
      tickets_root(tid)      the tickets root the workers run in, looked at
                             first for notes.md and the plan; '' unknown
      manifest(tid)          the ticket's local manifest as a dict, or None
      worker_seen(tid, gen)  whether fleetd's store holds a worker of that
                             ticket and generation (pending-file check)
      latest_generation(tid) the newest worker generation fleetd's store
                             holds for the ticket (pending-file check)
      position_of(tid)       the position fleetd's store records now
      notify(tid, text)      one notice (a fault, a rule mismatch)
      pr_read(repo, n, t)    fleetd's GitHub read of one pull request
                             (`read_pr_gh`), or None: no pull request is
                             read, so none becomes verified (slice 4a)
      worker_running(tid)    whether fleetd's child table holds a worker of
                             the ticket now (slice 4b: a person's act counts
                             only when first seen while none runs); None:
                             no release is ever made
      group_alive(pgid)      whether a process of that process group lives
                             (default: signal 0 to the group)
      directive_read(tid, t) fleetd's fetch of the ticket's parent epic and
                             its Branch Directive (`read_directive`), or
                             None: no directive is fetched (slice 6a)

    Managed deployments (control-enforcement E1): `assurance` gives the
    level of every record, `managed` turns on the strict reading,
    `untrusted` says that the deployment file cannot be trusted. The calls
    of that deployment (`settle`, `record_start`, `record_spawn_now`,
    `judge_inputs`, `open_of`) do wait for the ledger, with a limit, on the
    main thread; none raises.
    """

    def __init__(self, root, pending_path, facts_dir, repos_root=None,
                 manifest=None, worker_seen=None, position_of=None,
                 notify=None, log=None, clock=None, threaded=True,
                 interval=1.0, latest_generation=None, pr_read=None,
                 worker_running=None, group_alive=None,
                 directive_read=None, assurance=None, managed=False,
                 untrusted=False, tickets_root=None):
        self.root = str(root)
        self._assurance = assurance
        self._managed = managed is True
        # The deployment file is there and cannot be trusted.
        self._untrusted = untrusted is True
        # Why nothing is appended to this ledger, '' when it may be: the
        # levels `enforced` and `cooperative` never mix (`_level_problem`).
        self._refused = ''
        self._retry_code = ''      # why the last append is to be tried again
        self._ledger_since = ''
        # Tickets whose start record may or may not have been written.
        self._start_unsure = set()
        self.pending_path = str(pending_path)
        self.facts_dir = str(facts_dir)
        self._repos_root = repos_root or (lambda tid: None)
        # The folder the ticket's workers run in, looked at before
        # REPOS_ROOT for notes.md and the plan; '' for unknown.
        self._tickets_root = tickets_root or (lambda tid: '')
        self._manifest = manifest or (lambda tid: None)
        self._worker_seen = worker_seen
        self._position_of = position_of
        self._latest_generation = latest_generation
        self._notify = notify or (lambda tid, text: None)
        # Notices about one ticket (a rule mismatch): posted by the main
        # thread (`take_notices`), never from the drain thread, so they do
        # not race fleetd's own notices on the ticket's Slack thread file.
        self._notices = collections.deque()
        self._noticed = set()
        # Slice 4c-C: pull requests fleetd's own read found to be another
        # branch's (`PR_UNKNOWN`), for the main thread's control hold pass
        # (`take_pr_contradictions`). Capped; more are counted.
        self._pr_contradictions = collections.deque()
        # ensure_file bumps a ticket's number; a `forget` queued before the
        # latest ensure_file does nothing (the file must exist before the
        # next preamble, D7).
        self._ensure_seq = collections.Counter()
        self._plan_held = 0
        self._log = log or _log_default
        self._clock = clock or time.time
        self._threaded = threaded
        self._interval = interval
        self._lock = threading.Lock()
        self._file_lock = threading.Lock()
        self._drain_lock = threading.Lock()
        self._wake = threading.Event()
        self._stop = threading.Event()
        self._thread = None
        self._intents = collections.deque()
        self._jobs = collections.deque()
        self.index = FactsIndex(self._managed)
        self.ledger = None
        self.state = 'closed'
        self._loaded_once = False
        self._answers = {}   # tid -> dc.Answers, by `see_questions`
        self._again = {}     # key of a question asked again -> its first key
        # When the first open found the ledger busy (OPEN_BUSY_FAULT_SECS).
        self._busy_since = None
        # Dispatches applied before the first read that the blank index
        # took for the run it knew: tid -> [(generation, jobs queued before
        # it)], generations rising. Judged again at the first read
        # (`_rejudge_locked`).
        self._blind = {}
        self._pending_read = False
        self._fault_told = None
        self._running = {}         # tid -> bool
        self._position = {}        # tid -> position
        self._generation = {}      # tid -> generation
        self._rev = {}
        self._active = set()       # tickets with a facts file
        self._lines = {}           # tid -> fleetd-line entries of this run
        self._lines_since = None   # see lines_since
        self._file_problem = None
        self._file_unwritten = set()  # tickets whose facts file is stale
        self.counts = collections.Counter()
        # Pull-request reads (slice 4a): the reader, the back-off of a pair
        # whose read failed ((tid, epoch, pair) -> (next read at, delay)),
        # the pairs left over by the per-pass cap, and the reads of this
        # drain pass per ticket. In memory only: a restart reads again.
        self._pr_read = pr_read
        self._backoff = {}
        self._deferred = set()
        self._reads = collections.Counter()
        # The reads planned in this pass (run after its appends, outside
        # the drain lock), their keys, each ticket's read times of the
        # last hour, and the tickets whose hourly budget is spent.
        self._read_tasks = []
        self._planned = set()
        self._read_times = {}
        self._budget_told = set()
        self._fresh = {}           # tid -> pairs new at this boundary
        self._read_lock = threading.Lock()
        self._monotonic = time.monotonic
        # The release rules (slice 4b, design D3 "Release", D3a). All of it
        # runs on the main thread in `release`, `reaped` and `spawned`.
        self._worker_running = worker_running
        self._group_alive = group_alive or _group_alive
        self._known_seq = -1       # every record up to here was read
        self._release_lock = threading.Lock()
        self._reap_seq = {}        # tid -> ledger seq read at the last reap
        self._reap_pending = set()  # reaped while the head could not be read
        # tid -> the `reap_seq` set at the first good read after such a
        # reap: whether a decision at or below it was made while the worker
        # ran is not known (it is not counted, and the notice says why).
        self._reap_late = {}
        self._unclassified = []    # decisions not yet judged (after a start)
        self._decided = {}         # tid -> {field: True} since the spawn
        # tid -> (decided, between) as they were before the last
        # `bracket_open`, kept until the spawn or reap so a failed fork
        # can put them back (`spawn_failed`).
        self._opened = {}
        self._during = {}          # tid -> decision seqs seen during a run
        self._judge_failed = {}    # decision seq -> times its judging raised
        self._snap = {}            # tid -> the last manifest snapshot
        self._pgid = {}            # tid -> process group of the last worker
        self._start_head = None    # the ledger's highest seq at the first read
        self._own_seqs = set()     # seqs this process appended, not yet read
        # The directive (slice 6a, D8): the fetcher, the fetches planned in
        # this pass (run with the pull-request reads, outside the drain
        # lock), the tickets with one planned, and when each epic (and each
        # ticket whose epic is not known yet) was last checked. In memory
        # only: after a restart every first boundary fetches.
        self._directive_read = directive_read
        self._directive_tasks = []
        self._directive_planned = set()
        self._directive_last = {}
        self._directive_told = set()   # (tid, epoch): parent change logged
        self._directive_secs = directive_check_secs()
        # Slice 6b-B1: queued tickets whose first fetch of this process
        # returned (`directive_precheck`): tid -> {'epic', 'at'}; the
        # per-epic notice state of the change episode (`directive_held`):
        # epic -> {'sha', 'episode', 'count', 'last'}; directive notices
        # per epic in the last hour; when each epic's directive became
        # unreadable (for B2's health line).
        self._directive_prechecked = {}
        self._directive_notice_state = {}
        self._directive_notice_times = {}
        self._directive_malformed_since = {}
        self._directive_over_told = False
        # Slice 6b-B2: when this process first saw each epic's change
        # episode (epic -> (episode, sha, clock time)), for the age on
        # `GET /health`. In memory only: after a restart the age counts
        # from the first health read.
        self._directive_pending_since = {}
        # Review of 6b-B1: when each epic was last fetched well in this
        # process (B1-S2: no `DIRECTIVE_CHANGED` release before one); when
        # the hold's periodic fetch of each epic was last planned (B1-M1);
        # the epic each held ticket's pause is for (tid -> epic, from the
        # hold store, given by the supervisor's step; B1-M2); the epics the
        # last hold view linked (queued and waiting tickets too: kept at a
        # prune, B1-M4); when a queued ticket began to wait for its dispatch
        # fetch (B1-S3); the `directive-malformed` notes per epic in the last
        # day (nit).
        self._directive_good = {}
        self._directive_refetch_at = {}
        self._directive_hold_epic = {}
        self._directive_view_epics = set()
        self._directive_wait_since = {}
        self._directive_malformed_times = {}
        # Whole-PR review of #1014 (PR-S1): when a fetch of each ticket was
        # last handled (any task: boundary, dispatch fetch, the hold's
        # refetch; any result), so the hold's periodic fetch goes round
        # every ticket of an epic instead of picking the same one.
        self._directive_tid_fetched = {}
        self._directive_view_tids = set()   # the last hold view's tickets
        # Slice 6b-C: the person's confirm or reject of a change episode
        # (`directive_decisions`). The ledger head and the pending episodes
        # the last complete look was for (no second look while neither
        # moved but for this process's own appends); the seqs this process
        # appended since; the rejects already told (epic, episode, seq).
        self._dc_looked = None
        self._dc_own = set()
        self._dc_rejects_told = set()
        # Slice 4c: whether the last release step read the ledger to its
        # head (design D3a "Order": the class comparison waits for a pass
        # whose read was good).
        self.release_read_ok = False

    # ── lifecycle ──

    def start(self):
        """Start the background thread (threaded mode). Never raises."""
        if not self._threaded or self._thread is not None:
            return
        self._thread = threading.Thread(target=self._run, daemon=True,
                                        name='fleetd-control-facts')
        self._thread.start()

    def stop(self, timeout=2.0):
        """Stop the thread; the jobs not appended stay in the pending
        file."""
        self._stop.set()
        self._wake.set()
        if self._thread is not None:
            self._thread.join(timeout)
        try:
            self._write_pending()
        except Exception:  # noqa: BLE001
            pass

    def _run(self):
        while not self._stop.is_set():
            try:
                self.drain_once()
            except Exception as exc:  # noqa: BLE001 - the thread never dies
                self.counts['drain_errors'] += 1
                self._log(f'drain failed ({type(exc).__name__}: {exc})')
            self._wake.wait(self._interval)
            self._wake.clear()

    # ── intents (main thread) ──

    def _submit(self, intent):
        with self._lock:
            if len(self._intents) >= PENDING_CAP:
                # The ledger has not opened for a long time: what is not
                # kept is re-derived at a later boundary.
                self.counts['dropped_intents'] += 1
                return
            self._intents.append(intent)
        self._wake.set()

    def _plan_snapshot(self, tid):
        """The plan's `plan-v1` computation now, at the boundary (S4), or
        None when there is no readable plan. Never raises."""
        try:
            sources = plan_sources(tid, self._repos_root(tid),
                                   self._tickets_root(tid))
            if sources is None:
                return None
            return cid.compute(tid, 'plan-approval', 'plan-v1', sources,
                               display=False)
        except Exception:  # noqa: BLE001
            return None

    def note(self, tid, topic, ext):
        """Record one note of a slice 4c topic (`NOTE_CHECKS`) for `tid`,
        in order after the boundaries submitted before it. False (nothing
        queued) for an unknown topic or an `ext` that fails its check.
        Main thread; never raises."""
        try:
            check = NOTE_CHECKS.get(topic)
            if (check is None or not isinstance(ext, dict)
                    or ext.get('ticket') != tid or not check(ext)):
                self.counts['notes_refused'] += 1
                return False
            self._submit({'k': 'note', 'tid': tid, 'topic': topic,
                          'ext': dict(ext)})
            return True
        except Exception as exc:  # noqa: BLE001
            self._log(f'{topic} note for {tid} not queued '
                      f'({type(exc).__name__}: {exc})')
            return False

    def notice(self, tid, text):
        """One ticket notice for the main thread to post
        (`take_notices`)."""
        with self._lock:
            self._notices.append((tid, text))

    def epoch_of(self, tid):
        """The ticket's current epoch (0 for a ticket with no facts)."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            return facts.epoch if facts is not None else 0

    def loosen_seen_mark(self, tid, epoch, key):
        """True the first time `key` is marked for the ticket's epoch
        `epoch` (a `class-loosen-seen` note is then due); False when it was
        seen before or the epoch moved on."""
        with self._lock:
            facts = self.index.ticket(tid)
            if facts.epoch != epoch or key in facts.loosen_seen:
                return False
            facts.loosen_seen.add(key)
            return True

    def take_notices(self):
        """The ticket notices waiting, for the main thread to post, as
        `(thread, text)` pairs (a directive hold's tell mark dropped)."""
        return [(n[0], n[1]) for n in self.take_notices_told()]

    def take_notices_told(self):
        """The ticket notices waiting, as `(thread, text, tell)`: `tell` is
        `(epic, episode, sha)` for a directive hold's start or "still held"
        notice, whose `directive-hold-told` note is written only once the
        main thread sent it (`directive_told`), else None."""
        with self._lock:
            out = [(n[0], n[1], n[2] if len(n) > 2 else None)
                   for n in self._notices]
            self._notices.clear()
        return out

    def pr_contradiction(self, tid, repo, number, head, epoch=None,
                         generation=None, step='', detail=''):
        """Slice 4c-C: one pull request whose control-side read shows a
        head (or base) that is not the ticket's: `PR_UNKNOWN` for the
        control hold. Queued for the main thread
        (`take_pr_contradictions`); the hold module is not thread-safe and
        is used there only. `epoch` None: the ticket's current epoch. At
        most PR_CONTRADICTIONS_MAX wait; more are counted and dropped (the
        merge block does not depend on them: the pair is settled or the
        live read refuses it). `detail` 'base': the base, not the head, is
        not the ticket's (the notice says so)."""
        with self._lock:
            if epoch is None:
                facts = self.index.tickets.get(tid)
                epoch = facts.epoch if facts is not None else 0
            if len(self._pr_contradictions) >= PR_CONTRADICTIONS_MAX:
                self.counts['pr_contradictions_over'] += 1
                return
            self._pr_contradictions.append({
                'tid': tid, 'repo': str(repo), 'number': number,
                'head': str(head or ''), 'epoch': epoch,
                'generation': generation if _int_ok(generation) else None,
                'step': step if isinstance(step, str)
                and _POSITION.match(step) else '',
                'detail': 'base' if detail == 'base' else ''})

    def take_pr_contradictions(self):
        """The `PR_UNKNOWN` pull requests waiting for the control hold."""
        with self._lock:
            out = list(self._pr_contradictions)
            self._pr_contradictions.clear()
        return out

    def first_dispatch(self, tid, generation, obs):
        """A ticket dispatched from the queue (its preamble passed)."""
        self._submit({'k': 'dispatch', 'tid': tid, 'gen': generation,
                      'obs': obs})

    def prepare_spawn(self, tid, position, generation):
        """Before the fork of a step worker (review of #1002, S3): the
        bracket opens, the plan is read, and (task 4.4b) when the step is
        past the gate, the facts hold a policy approval and fleetd's rule
        still gives policy, a plan that moved since that approval moves the
        approval with it; the facts file is written before this returns, so
        the worker's `gate-check.sh --mode implement` reads the id fleetd
        compares with. Returns the plan snapshot for `spawned`. Never
        raises."""
        snap = None
        try:
            snap = self._plan_snapshot(tid)
            self._prepare_now(tid, position, generation, snap)
        except Exception as exc:  # noqa: BLE001 - a spawn never waits
            self._log(f'spawn preparation for {tid} not done '
                      f'({type(exc).__name__}: {exc})')
        return snap

    def spawned(self, tid, position, generation, snap=None):
        """A step worker started; the store already holds its position.
        The plan is read at the spawn (`prepare_spawn`'s snapshot when
        given), not when the record is appended. Slice 4b: from here on a
        person's act is judged against this spawn. The facts file (worker
        running) is written before this returns."""
        prepared = snap is not None
        if snap is None:
            snap = self._plan_snapshot(tid)
        self._submit({'k': 'spawn', 'tid': tid, 'pos': position,
                      'gen': generation, 'plan': snap})
        try:
            if not prepared:
                self._prepare_now(tid, position, generation, snap)
            self._spawned_now(tid, position, generation)
        except Exception as exc:  # noqa: BLE001 - a spawn never waits
            self._log(f'spawn bookkeeping for {tid} not done '
                      f'({type(exc).__name__}: {exc})')

    def bracket_open(self, tid):
        """A worker of `tid` started (a phase worker, or an aux worker such
        as the inspector or a prescan, which fleetd spawns with the same
        environment): from here on a person's act is judged against this
        bracket. Main thread; never raises."""
        with self._release_lock:
            decided = self._decided.pop(tid, None)
            snapshot = self._snap.get(tid)
            self._opened[tid] = (decided, None if snapshot is None
                                 else snapshot.get('between'))
            if snapshot is not None:
                snapshot['between'] = False

    def spawn_failed(self, tid):
        """The fork after `prepare_spawn` raised: no worker started
        (round 2 of the slice 4b review). The bracket `prepare_spawn`
        opened closes again: the person-decision marks and the snapshot's
        `between` from before it come back. Main thread; never raises."""
        try:
            with self._release_lock:
                saved = self._opened.pop(tid, None)
                if saved is None:
                    return
                decided, between = saved
                if decided:
                    self._decided.setdefault(tid, {}).update(decided)
                snapshot = self._snap.get(tid)
                if snapshot is not None and between is not None:
                    snapshot['between'] = between
        except Exception as exc:  # noqa: BLE001
            self._log(f'spawn failure bookkeeping for {tid} not done '
                      f'({type(exc).__name__}: {exc})')

    def bracket_closed(self, tid, generation, pgid=None):
        """An aux worker of `tid` was reaped: the same `reap_seq`, process
        group and snapshot bookkeeping as a phase worker's reap (`reaped`),
        without its facts. Never raises."""
        try:
            self._reaped_now(tid, generation, pgid)
        except Exception as exc:  # noqa: BLE001
            self._log(f'aux reap bookkeeping for {tid} not done '
                      f'({type(exc).__name__}: {exc})')

    def _prepare_now(self, tid, position, generation, snap):
        self.bracket_open(tid)
        if not (isinstance(position, str) and _POSITION.match(position)
                and _int_ok(generation)):
            return
        content = (snap.content_id if snap is not None
                   and getattr(snap, 'ok', False) else None)
        # The rule as the drain's `plan-changed` check reads it (the open
        # bullet count from notes.md), so the file and the record agree.
        try:
            notes = read_notes(tid, self._repos_root(tid),
                               self._tickets_root(tid))
            count = open_count(notes) if notes is not None else None
        except Exception:  # noqa: BLE001
            count = None
        with self._lock:
            facts = self.index.tickets.get(tid)
            if (facts is not None and self._loaded_once and content
                    and _STEP_OF.match(position).group(0) not in BEFORE_GATE
                    and facts.approval is not None
                    and facts.approval[0] == POLICY
                    and facts.approval[1] != content
                    and facts.open_unreleased() == 0
                    and approval_need(facts.cls, facts.mode,
                                      open_human_for_need(
                                          facts.cls, facts.mode, count))
                    == POLICY):
                facts.approval = (POLICY, content)
        self._write_file(tid)

    def _spawned_now(self, tid, position, generation):
        if not (isinstance(position, str) and _POSITION.match(position)
                and _int_ok(generation)):
            return
        with self._release_lock:
            self._opened.pop(tid, None)
        with self._lock:
            self._running[tid] = True
            self._position[tid] = position
            self._generation[tid] = generation
            self._active.add(tid)
        self._write_file(tid)

    def reaped(self, tid, position, generation, obs, pgid=None):
        """A worker of the ticket was reaped. Slice 4b: `reap_seq` is the
        ledger's head seq now (a decision at or below it was appended
        before this reap, so during the bracket or earlier, and never
        counts as a person's act between brackets); a `reap-mark` note
        keeps it for a restart; `pgid` is the worker's process group for
        the manifest path's probe; a decision seen while the worker ran
        gets its `approval-during-run` note and notice now."""
        self._submit({'k': 'reap', 'tid': tid, 'pos': position,
                      'gen': generation, 'obs': obs})
        try:
            self._reaped_now(tid, generation, pgid)
        except Exception as exc:  # noqa: BLE001 - a reap never waits
            self._log(f'reap bookkeeping for {tid} not done '
                      f'({type(exc).__name__}: {exc})')

    def _reaped_now(self, tid, generation, pgid):
        if not _TICKET.match(tid or ''):
            return
        head = self._head_seq(REAP_HEAD_TRIES)
        with self._release_lock:
            self._opened.pop(tid, None)
            if _int_ok(pgid):
                self._pgid[tid] = pgid
            if head is None:
                # Set at the first good read after this reap (`release`).
                self._reap_pending.add(tid)
            else:
                self._reap_seq[tid] = head
                self._reap_pending.discard(tid)
                self._reap_late.pop(tid, None)
            during = self._during.pop(tid, [])
        # A change first seen at a reap happened inside the bracket: taken
        # in as the new snapshot, never counted.
        self._take_snapshot(tid, between=True)
        with self._lock:
            epoch = self.index.ticket(tid).epoch
        gen = generation if _int_ok(generation) else None
        if head is not None:
            # Through the intent queue: the spawn's own record (queued by
            # the drain from the spawn intent) lands before this mark, so a
            # rebuild reads the mark as after the latest spawn.
            self._submit({'k': 'reap-mark', 'tid': tid, 'ext': {
                'ticket': tid, 'epoch': epoch, 'generation': gen,
                'reap_seq': head}})
        for seq in during:
            self._during_note(tid, seq, epoch, gen)

    def gate(self, tid, rule, exit_code, generation, position, obs):
        """The entry (`entry-gate`) or reapprove (`reapprove-gate`) gate
        ran; `exit_code` is gate-check.sh's.

        Returns fleetd's own answer for a passing gate, taken now (slice 3),
        before the caller spawns the next step: `policy` (fleetd's rule over
        its facts gives policy: the facts file says `CONTROL_APPROVAL=policy`
        before this returns), `human` (a person's approval is needed and
        the manifest holds one), `mismatch` (a person's approval is needed
        and the manifest holds no person's approval: a policy one, none,
        or a manifest that cannot be read; the caller holds the ticket for
        a person, D4 "the stricter wins"), `hold` (the ledger has not been
        read yet, so fleetd has no facts to judge the pass by: the caller
        leaves the ticket at its step, with no hold row and nothing said
        to a person, and runs the gate again on a later cycle), or None
        (the gate did not pass, or the ledger is faulted: today's inputs,
        D4). Managed: always None, the judge of the next step decides who
        must approve (control-enforcement). Never raises."""
        plan = self._plan_snapshot(tid) if exit_code == 0 else None
        self._submit({'k': 'gate', 'tid': tid, 'rule': rule,
                      'exit': exit_code, 'gen': generation,
                      'pos': position, 'obs': obs, 'plan': plan})
        if (exit_code != 0 or self._managed
                or rule not in ('entry-gate', 'reapprove-gate')):
            return None
        try:
            return self._gate_now(tid, obs or {}, plan, generation)
        except Exception as exc:  # noqa: BLE001
            self._log(f'gate decision for {tid} not taken '
                      f'({type(exc).__name__}: {exc})')
            return None

    def _clear_approval_locked(self, tid, facts, reason, generation):
        """Set the epoch's approval to `none` (caller holds the lock) and
        return the `approval-cleared` note job to queue, or None when it
        already was `none` (one note per clear). The note makes the clear
        survive a restart (S3)."""
        if facts.approval is not None and facts.approval[0] == NONE:
            return None
        facts.approval = (NONE, None)
        return Job('note', tid, {
            'topic': TOPIC_APPROVAL_CLEARED,
            'ext': {'ticket': tid, 'reason': reason, 'epoch': facts.epoch,
                    'generation': generation if _int_ok(generation)
                    else None}})

    def faulted_unread(self):
        """True when the ledger faulted before this process read it once:
        fleetd holds no facts, and the merge entry points decide on today's
        inputs (D4, as `_gate_now` and LEDGER_BUSY do; the one notice per
        fault is `_fault`'s). False before the first read with no fault (the
        merge waits: a deferral) and after a read (a later fault keeps the
        facts already read). Never True when managed or with a deployment
        file that cannot be trusted: the strict side is taken, and the merge
        waits."""
        return (not self._loaded_once and self.state == 'fault'
                and not self._untrusted and not self._managed)

    def loading(self):
        """True before the first ledger read of this process, unless the
        ledger is faulted (then today's inputs, D4). Managed, a faulted
        ledger nobody read stays `True`: what waits for the read waits on,
        and nothing is judged on an empty index."""
        return not self._loaded_once and (
            self.state != 'fault' or self._managed)

    def _need_of(self, facts, obs):
        """fleetd's approval rule over its facts and the boundary's
        observation, each rule only stricter (D3)."""
        mode = stricter_mode(facts.mode, obs.get('mode')
                             if obs.get('mode') in MODES else '')
        cls = facts.cls
        if obs.get('class') in CLASSES:
            cls = stricter_class(cls, obs['class'])
        return mode, cls, approval_need(cls, mode, open_human_for_need(
            cls, mode, obs.get('open_count')))

    def _gate_now(self, tid, obs, plan, generation=None):
        if not self._loaded_once:
            # The window after a start before the ledger is read. The pass
            # must not rest on worker inputs alone: `hold`, which the
            # supervisor takes as "run this gate again on a later cycle"
            # (no hold row, nothing said to a person). No wait here: the
            # caller holds the supervisor lock. A faulted ledger is today's
            # inputs (D4): a fault never stops the fleet.
            if self.faulted_unread():
                return None
            with self._lock:
                self.counts['gate_unloaded_hold'] += 1
            return 'hold'
        manifest = None
        try:
            manifest = self._manifest(tid)
        except Exception:  # noqa: BLE001
            manifest = None
        prov = (manifest.get('approval_provenance')
                if isinstance(manifest, dict)
                and manifest.get('approved') is True else None)
        content = getattr(plan, 'content_id', None) if getattr(
            plan, 'ok', False) else None
        with self._lock:
            facts = self.index.ticket(tid)
            _mode, _cls, need = self._need_of(facts, obs)
            if facts.open_unreleased() > 0:
                # Slice 4b (design D3): an open control key no person has
                # released holds the ticket in every mode, whatever the
                # manifest shows; only the release step releases it.
                cleared = self._clear_approval_locked(
                    tid, facts, CLEAR_MISMATCH, generation)
                self.counts['gate_unreleased_hold'] += 1
                answer = 'mismatch'
            elif need == POLICY:
                facts.approval = (POLICY, content)
                answer = POLICY
            elif prov == HUMAN:
                # Counted as today's manifest check until the drain finds
                # the person's terminal decision for this plan (`human`).
                facts.approval = (HUMAN_OBSERVED, content)
                answer = HUMAN
            else:
                # fleetd's rule needs a person and the manifest shows no
                # person's approval (a policy one, none, or no readable
                # manifest): the stricter wins, the ticket is held (D4).
                # No approval stands in the facts while it is held, also
                # after a restart (an `approval-cleared` note).
                cleared = self._clear_approval_locked(
                    tid, facts, CLEAR_MISMATCH, generation)
                answer = 'mismatch'
        if answer == 'mismatch' and cleared is not None:
            # Through the intent queue, not straight to the jobs: an
            # earlier gate's policy record becomes a job only when its
            # intent drains, and the note must land after it (on replay a
            # later policy record would set the approval again).
            self._submit({'k': 'approval-cleared', 'tid': tid,
                          'ext': cleared.data['ext']})
        self._write_file(tid)
        return answer

    # ── the release step (slice 4b, design D3 "Release", D3a) ──

    def _head_seq(self, tries=1):
        """The ledger head's seq now, or None (no head, unreadable). With
        `tries` above 1 a read that failed is made again after
        REAP_HEAD_WAIT_SECS; an absent head is not (nothing to wait for)."""
        for attempt in range(tries):
            if attempt:
                time.sleep(REAP_HEAD_WAIT_SECS)
            try:
                head, code = lg.read_head(self.root)
            except Exception:  # noqa: BLE001
                continue
            if head is None and code is None:
                return None
            if code is not None or not isinstance(head, dict):
                continue
            seq = head.get('seq')
            if _int_ok(seq):
                return seq
        return None

    def release(self, tid=None):
        """The release step: first at every boundary and in every hold
        pass, before any probe or bash gate reads the facts file (design
        D3 "Where the release runs"). Main thread only; reads the ledger
        only when its head moved past what fleetd has read. Never raises.

        1. New person decisions in the ledger are judged now, once: a
           decision counts as a person's act between brackets only when
           no worker of its ticket is in fleetd's child table now and its
           seq is above the ticket's latest `reap_seq`. A counted approval
           releases the open keys it names (`ext.questions`) that fleetd
           had recorded; a counted rejection resets the class. One that
           does not count is an `approval-during-run` (note and notice at
           the reap, or now when no worker runs).
        2. With `tid`: the manifest path for that ticket (person-written
           fields seen to change between brackets).
        Every ticket whose facts changed gets its facts file rewritten.
        Returns the tickets whose facts changed."""
        self.release_read_ok = False
        if self._worker_running is None or not self._loaded_once \
                or self.state == 'fault':
            return set()
        changed = set()
        try:
            changed |= self._release_ledger()
        except Exception as exc:  # noqa: BLE001 - one pass, never a crash
            self.release_read_ok = False
            self.counts['release_errors'] += 1
            self._log(f'release read failed ({type(exc).__name__}: {exc})')
        if tid is not None and _TICKET.match(tid or ''):
            try:
                if self._release_manifest(tid):
                    changed.add(tid)
            except Exception as exc:  # noqa: BLE001
                self.counts['release_errors'] += 1
                self._log(f'manifest release for {tid} failed '
                          f'({type(exc).__name__}: {exc})')
        for item in sorted(changed):
            self._write_file(item)
        return changed

    def _group_running(self, tid):
        """A process of the ticket's last worker's process group lives (it
        may write as the worker): counted as a running worker."""
        with self._release_lock:
            pgid = self._pgid.get(tid)
        if pgid is None:
            return False
        try:
            return bool(self._group_alive(pgid))
        except Exception:  # noqa: BLE001 - unknown: the stricter answer
            return True

    def _running_now(self, tid):
        try:
            return bool(self._worker_running(tid))
        except Exception:  # noqa: BLE001 - unknown: the stricter answer
            return True

    def _release_ledger(self):
        head = self._head_seq()
        with self._release_lock:
            pending = list(self._unclassified)
            self._unclassified = []
            if head is not None:
                for tid in list(self._reap_pending):
                    self._reap_seq[tid] = head
                    self._reap_late[tid] = head
                    self._reap_pending.discard(tid)
            known = self._known_seq
            # Records only this process appended since the last read: no
            # person decision among them, no scan needed.
            while head is not None and known < head \
                    and known + 1 in self._own_seqs:
                known += 1
            self._own_seqs = {q for q in self._own_seqs if q > known}
            self._known_seq = known
        found = list(pending)
        read_ok = head is not None
        if head is not None and head > known:
            scan = lg.scan(self.root, head_seq=head, keep=lg.KEEP_TO_HEAD)
            last = known
            for record in scan.records:
                seq = record.get('seq')
                if not _int_ok(seq) or seq <= known:
                    continue
                last = max(last, seq)
                decision = person_decision(record, self._managed)
                if decision is not None:
                    found.append((seq,) + decision)
            if scan.error is None:
                last = max(last, head)
            else:
                read_ok = False
            with self._release_lock:
                self._known_seq = max(self._known_seq, last)
        self.release_read_ok = read_ok
        changed = set()
        for item in found:
            try:
                if self._judge(*item):
                    changed.add(item[1])
            except Exception as exc:  # noqa: BLE001 - kept, judged again
                self.counts['release_errors'] += 1
                seq, tid = item[0], item[1]
                with self._release_lock:
                    tries = self._judge_failed.get(seq, 0) + 1
                    self._judge_failed[seq] = tries
                    if tries < JUDGE_TRIES:
                        self._unclassified.append(item)
                if tries < JUDGE_TRIES:
                    self._log(f'decision {seq} of {tid} not judged '
                              f'({type(exc).__name__}: {exc}); kept')
                    continue
                # Given up: never judged again by this process, so it
                # releases nothing and resets nothing (the stricter way).
                with self._release_lock:
                    self._judge_failed.pop(seq, None)
                with self._lock:
                    self.index.applied.setdefault(tid, set()).add(seq)
                    self.counts['release_given_up'] += 1
                    self._notices.append((tid, (
                        f'control facts: a decision about {tid} could not be '
                        f'judged after {JUDGE_TRIES} tries and is not '
                        'counted; run the approve or reject script again.')))
                self._log(f'decision {seq} of {tid} not judged after '
                          f'{JUDGE_TRIES} tries ({type(exc).__name__}: '
                          f'{exc}); not judged again')
        return changed

    def _judge(self, seq, tid, answer, prefixes, stage=None):
        """One person decision, first seen now. Returns whether the
        ticket's facts changed."""
        with self._release_lock:
            field = FIELD_REJECT if answer == ANSWER_REJECT else FIELD_APPROVE
            # Made since the latest spawn: the manifest path is off for
            # its field until the next spawn (revision 11), counted or not.
            self._decided.setdefault(tid, {})[field] = True
            # A ticket with no reap by this fleetd and none in the ledger:
            # the ledger's highest seq at the first read (revision 10).
            reap_seq = self._reap_seq.get(tid, self._start_head)
            # The head could not be read at the last reap, and this
            # decision is not above the first head read after it.
            unread = (reap_seq is not None and seq <= reap_seq
                      and self._reap_late.get(tid) == reap_seq)
        with self._lock:
            if seq in self.index.applied.get(tid, set()):
                return False
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            gen = self._generation.get(tid)
            if self._managed:
                # A "no" itself holds the ticket, at any time and for any
                # content (`decisions.standing`). It resets no class: that
                # would let the ticket classify itself again. A "yes" to a
                # plan answers no question (`see_questions`).
                self.index.applied.setdefault(tid, set()).add(seq)
                return False
        in_table = self._running_now(tid)
        running = in_table or self._group_running(tid)
        counted = (not running and reap_seq is not None and seq > reap_seq)
        gen = gen if _int_ok(gen) else None
        if not counted:
            if answer != ANSWER_APPROVE:
                with self._lock:
                    self.index.applied.setdefault(tid, set()).add(seq)
                self.counts['reject_not_counted'] += 1
                self._log(f'{tid}: a rejection made while a worker ran '
                          '(or before the last reap) resets no class')
                # One notice (review of #1002, S4).
                self._notices.append((tid, (
                    f'control facts: fleetd could not read the ledger when '
                    f'the last worker of {tid} ended, so it cannot tell '
                    f'whether a rejection of {tid} was made while that '
                    'worker ran. It is not counted; the complexity class '
                    'was not reset. Run the ticket-reject script again if '
                    'it still applies.') if unread and not running else (
                    f'control facts: a rejection of {tid} made while a '
                    'worker of it ran is not counted; the complexity class '
                    'was not reset. Run the ticket-reject script again '
                    'after the worker finishes if it still applies.')))
                return False
            if in_table:
                with self._release_lock:
                    kept = self._during.setdefault(tid, [])
                    if seq not in kept:
                        kept.append(seq)
            else:
                self._during_note(tid, seq, epoch, gen,
                                  unread=unread and not running)
            return False
        if answer == ANSWER_REJECT:
            return self._reset_class(tid, VIA_LEDGER, seq, epoch, gen,
                                     stage=stage)
        return self._release_keys(tid, prefixes, VIA_LEDGER, seq, epoch,
                                  gen)

    def _during_note(self, tid, seq, epoch, gen, unread=False):
        """The note and the one notice of an approval that is not counted.
        `unread`: not known to be made while a worker ran; the head could
        not be read at the last reap (the same note, a notice of its
        own)."""
        with self._lock:
            applied = self.index.applied.setdefault(tid, set())
            if seq in applied:
                return
            applied.add(seq)
            self.counts['approval_during_run'] += 1
            if unread:
                self._notices.append((tid, (
                    f'control facts: fleetd could not read the ledger when '
                    f'the last worker of {tid} ended, so it cannot tell '
                    f'whether an approval of {tid} was made while that '
                    'worker ran. The approval releases no question; '
                    + (f'approve {tid} in the dashboard again.'
                       if self._managed else
                       f'run approve.sh {tid} again.'))))
            else:
                self._notices.append((tid, (
                    f'control facts: an approval of {tid} made while a '
                    'worker of it ran does not release a question; '
                    + (f'approve {tid} in the dashboard again after the '
                       'worker finishes.' if self._managed else
                       f'run approve.sh {tid} again after the worker '
                       'finishes.'))))
        self._queue_job(Job('note', tid, {
            'topic': TOPIC_APPROVAL_DURING_RUN,
            'ext': {'ticket': tid, 'epoch': epoch, 'generation': gen,
                    'decision_seq': seq}}))

    def _release_keys(self, tid, prefixes, via, seq, epoch, gen,
                      only=None):
        """Release the open keys of `tid` whose prefix is in `prefixes`
        (all open keys with `prefixes` None), limited to `only` (the keys
        recorded at the previous snapshot) when given. Keys fleetd had not
        recorded release nothing (F11m).

        The ledger path passes no `only`: "keys recorded before the
        decision" holds there by order, since the drain applies every fact
        note it has read before it judges a decision read after them, and a
        key first recorded later is not open in the index yet. A prefix two
        open keys share (a 12-hex collision) releases neither of them: the
        person saw one row for two questions (review of #1002)."""
        wanted = None if prefixes is None else set(prefixes)
        with self._lock:
            facts = self.index.ticket(tid)
            if facts.epoch != epoch:
                return False
            opened = [key for key, entry in facts.questions.items()
                      if entry['state'] == OPEN]
            shared = set()
            if wanted is not None:
                seen = set()
                for key in opened:
                    prefix = key_prefix(key)
                    (shared if prefix in seen else seen).add(prefix)
                if wanted & shared:
                    self.counts['release_prefix_shared'] += 1
                    self._log(f'{tid}: a released prefix names more than '
                              'one open question; those are not released')
            keys = [key for key in opened
                    if (wanted is None or (key_prefix(key) in wanted
                                           and key_prefix(key) not in shared))
                    and (only is None or key in only)]
            for key in keys:
                facts.questions[key]['state'] = RELEASED
            if seq is not None:
                self.index.applied.setdefault(tid, set()).add(seq)
            self.counts['released_' + via] += len(keys)
        if not keys and seq is None:
            return False
        self._queue_job(Job('note', tid, {
            'topic': TOPIC_QUESTION_RELEASE,
            'ext': {'ticket': tid, 'epoch': epoch, 'generation': gen,
                    'keys': keys, 'via': via, 'decision_seq': seq}}))
        return bool(keys)

    def _reject_plausible(self, tid, stage=None):
        """A rejection resets the class only where `reject.sh` could have
        made it honestly (review of #1002, S1): the stage before the reject
        is at or before the gate, or fleetd's last position for the ticket
        is before the gate.

        `stage` is the stage a ledger decision carries (`ext.stage`, the
        stage reject.sh read before `flow.sh human-reject`; round 2, R2-1).
        Without it (the manifest path, or a decision an older pipeline
        wrote) the manifest's stage now must be `Todo`. reject.sh moves
        every ticket to Todo first (the from-check only warns), so for a
        ledger decision without `stage` this test restricts almost
        nothing; only the position test does."""
        if stage is not None:
            if stage in STAGES_BEFORE_GATE:
                return True
        else:
            try:
                manifest = self._manifest(tid)
            except Exception:  # noqa: BLE001
                manifest = None
            if (isinstance(manifest, dict)
                    and manifest.get('stage') == 'Todo'):
                return True
        with self._lock:
            position = self._position.get(tid)
        return (isinstance(position, str) and bool(_POSITION.match(position))
                and _STEP_OF.match(position).group(0) in BEFORE_GATE)

    def _reset_class(self, tid, via, seq, epoch, gen, stage=None):
        if not self._reject_plausible(tid, stage):
            with self._lock:
                if seq is not None:
                    self.index.applied.setdefault(tid, set()).add(seq)
                self.counts['reject_not_counted'] += 1
                self._notices.append((tid, (
                    f'control facts: a rejection of {tid} was recorded while '
                    'the ticket was past its entry gate; the complexity '
                    'class was not reset.')))
            if seq is not None:
                self._queue_job(Job('note', tid, {
                    'topic': TOPIC_REJECT_IGNORED,
                    'ext': {'ticket': tid, 'epoch': epoch,
                            'generation': gen, 'decision_seq': seq}}))
            return False
        with self._lock:
            facts = self.index.ticket(tid)
            if facts.epoch != epoch:
                return False
            facts.cls = ''
            facts.class_gate_seen = False
            facts.cls_reset = True
            if seq is not None:
                self.index.applied.setdefault(tid, set()).add(seq)
            self.counts['class_reset'] += 1
        self._queue_job(Job('note', tid, {
            'topic': TOPIC_CLASS_RESET,
            'ext': {'ticket': tid, 'epoch': epoch, 'generation': gen,
                    'via': via, 'decision_seq': seq}}))
        return True

    @staticmethod
    def _person_fields(manifest):
        """The fields only a person writes (design D3 "Manifest path"): a
        `human` `last_approval`, `questions_ack`, `last_reject`. `rev`,
        `questions_unreleased`, `pending_event` and a policy approval are
        never compared."""
        if not isinstance(manifest, dict):
            return None, None, None
        last = manifest.get('last_approval')
        approval = None
        if isinstance(last, dict) and last.get('provenance') == HUMAN:
            approval = json.dumps({k: last.get(k) for k in ('at', 'by',
                                                            'plan')},
                                  sort_keys=True)
        ack = manifest.get('questions_ack')
        ack_value = None
        if isinstance(ack, dict):
            ack_value = (str(ack.get('at')),
                         tuple(parse_prefixes(ack.get('keys') or [])))
        reject = manifest.get('last_reject')
        reject_value = (str(reject.get('at')) if isinstance(reject, dict)
                        else None)
        return approval, ack_value, reject_value

    def _take_snapshot(self, tid, between):
        try:
            manifest = self._manifest(tid)
        except Exception:  # noqa: BLE001
            manifest = None
        approval, ack, reject = self._person_fields(manifest)
        with self._lock:
            facts = self.index.tickets.get(tid)
            keys = ({k for k, e in facts.questions.items()
                     if e['state'] == OPEN} if facts is not None else set())
        snapshot = {'approval': approval, 'ack': ack, 'reject': reject,
                    'keys': keys, 'between': between}
        with self._release_lock:
            previous = self._snap.get(tid)
            self._snap[tid] = snapshot
        return previous, snapshot

    def _release_manifest(self, tid):
        """The manifest path for one ticket (design D3, D3a; revisions 9 to
        11). A change of a person-written field first seen now counts only
        when the previous snapshot was taken while no worker ran, no
        worker runs now, no process of the last worker's group lives, and
        no person-side decision of that field's group was seen since the
        latest spawn. Managed: never, only a decision in the ledger counts
        (the snapshot is not even taken)."""
        if self._managed:
            return False
        running = self._running_now(tid) or self._group_running(tid)
        with self._release_lock:
            decided = dict(self._decided.get(tid, {}))
        # A snapshot taken while the worker's group lives is not between
        # brackets: a later change is never compared with it.
        previous, now = self._take_snapshot(tid, between=not running)
        if previous is None or not previous['between'] or running:
            return False
        with self._lock:
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            gen = self._generation.get(tid)
        gen = gen if _int_ok(gen) else None
        changed = False
        if not decided.get(FIELD_APPROVE):
            if now['ack'] is not None and now['ack'] != previous['ack']:
                changed |= self._release_keys(
                    tid, now['ack'][1], VIA_MANIFEST, None, epoch, gen,
                    only=previous['keys'])
            elif (now['approval'] is not None
                  and now['approval'] != previous['approval']):
                changed |= self._release_keys(
                    tid, None, VIA_MANIFEST, None, epoch, gen,
                    only=previous['keys'])
        if (not decided.get(FIELD_REJECT) and now['reject'] is not None
                and now['reject'] != previous['reject']):
            changed |= self._reset_class(tid, VIA_MANIFEST, None, epoch, gen)
        if changed:
            # What a person reads on GET /health: released by manifest only.
            self.counts['manifest_releases'] += 1
            # The snapshot's keys follow the facts after the release.
            self._take_snapshot(tid, between=True)
        return changed

    def terminal(self, tid, generation, outcome):
        """fleetd recorded the ticket's terminal (`done` or `stopped`)."""
        self._submit({'k': 'terminal', 'tid': tid, 'gen': generation,
                      'outcome': outcome})

    def line_written(self, tid, kind, line, extra=None):
        """fleetd wrote one of its deciding lines to `tid`'s log (slice 7,
        `fleetd/control_lines.py`). Kept in memory at once, so the next
        read sees it; the note is appended off the main loop. Never
        raises; a line that does not pass `line_ext_ok` is dropped."""
        try:
            at = time.strftime('%Y-%m-%dT%H:%M:%SZ',
                               time.gmtime(self._clock()))
            ext = {'ticket': tid, 'kind': kind, 'line': line, 'at': at}
            for key, value in (extra or {}).items():
                if key in _LINE_EXTRA and value is not None:
                    ext[key] = value
            if not line_ext_ok(ext):
                self.counts['line_refused'] += 1
                return False
            with self._lock:
                kept = self._lines.setdefault(tid, [])
                kept.append(_line_entry(ext))
                if len(kept) > LINES_KEPT:
                    del kept[0]
            self._queue_job(Job('note', tid, {'topic': TOPIC_LINE,
                                              'ext': ext}))
            self._wake.set()
            return True
        except Exception:  # noqa: BLE001
            return False

    def line_notes(self, tid, kind):
        """fleetd's recorded lines of `kind` for `tid`, oldest first: the
        ledger's (read once at the first open) and this run's. None until
        the ledger was read once: the caller then reads the log."""
        with self._lock:
            if not self._loaded_once:
                return None
            entries = (self.index.lines.get(tid, [])
                       + self._lines.get(tid, []))
            return [dict(e) for e in entries if e['kind'] == kind]

    def line_tickets(self, kind):
        """The tickets with recorded lines of `kind`, sorted; None until
        the ledger was read once (slice 5 review, M3: the deferred merges
        a restarted fleetd takes up again)."""
        with self._lock:
            if not self._loaded_once:
                return None
            tids = set(self._lines) | set(self.index.lines)
            return sorted(
                tid for tid in tids
                if any(e['kind'] == kind for e in
                       self.index.lines.get(tid, []) + self._lines.get(tid, [])))

    def epoch_floor(self, tid):
        """The generation of the `done` that ended the epoch before the
        ticket's current one, or None (no earlier epoch, not known, or the
        ledger not read yet). A merge-attempt note at or below it is an
        earlier epoch's."""
        with self._lock:
            if not self._loaded_once:
                return None
            facts = self.index.tickets.get(tid)
            floor = facts.floor_gen if facts is not None else None
            return floor if _int_ok(floor) else None

    def spawn_positions(self, tid):
        """The ticket's `phase-spawn` records in the ledger as read, as
        `(position, generation)` sorted by generation; None when the ledger
        is not read yet. A give-up mark ends only at a spawn of a new run
        (slice 5 review round 4, R4-1)."""
        with self._lock:
            if not self._loaded_once:
                return None
            return sorted(
                ((position, generation) for position, generation in
                 self.index.spawns.get(tid, {})
                 if isinstance(position, str) and _int_ok(generation)),
                key=lambda item: (item[1], item[0]))

    def lines_since(self):
        """The ISO time from which fleetd records its lines: this start's
        (one `fleetd-lines-start` note per start). None until the ledger
        was read once."""
        with self._lock:
            return self._lines_since if self._loaded_once else None

    def start_tickets(self, tickets):
        """At fleetd's start: `[(tid, store generation, obs)]` or
        `[(tid, store generation, obs, store position)]` of every active
        ticket (D3a)."""
        for item in tickets:
            tid, generation, obs = item[:3]
            position = item[3] if len(item) > 3 else None
            self._submit({'k': 'start', 'tid': tid, 'gen': generation,
                          'obs': obs, 'pos': position})

    def forget(self, tid):
        """The ticket left the queue without a spawn (a deferral, a
        preamble failure): its facts file goes, unless a worker runs."""
        with self._lock:
            seq = self._ensure_seq[tid]
        self._submit({'k': 'forget', 'tid': tid, 'seq': seq})

    def ensure_file(self, tid):
        """Write an empty facts file for `tid` when it has none, before the
        first preamble (D7). Synchronous: a small file, never the ledger.
        Never raises."""
        try:
            if not _TICKET.match(tid or ''):
                return False
            with self._lock:
                self._ensure_seq[tid] += 1
            path = self._facts_path(tid)
            if os.path.lexists(path):
                return True
            with self._file_lock:
                if not self._facts_dir_ok():
                    return False
                if os.path.lexists(path):
                    return True
                result = wf.write_atomic_path(
                    path, render(None, STATE_OK if self._loaded_once
                                 else STATE_UNAVAILABLE, rev=0,
                                 enforced=self._managed),
                    mode=0o644)
                ok = bool(getattr(result, 'ok', False))
                if ok:
                    with self._lock:
                        self._active.add(tid)
                return ok
        except Exception:  # noqa: BLE001
            return False

    # ── read-only ──

    def health(self):
        refused = self._refused
        with self._lock:
            pending = len(self._jobs) + len(self._intents)
            return {
                # A ledger this fleetd may not append to is a fault to a
                # person: `pending` grows and is lost at the next restart.
                'state': 'fault' if refused else self.state,
                'fault': refused or (
                    self.ledger.fault if self.ledger is not None else None),
                'pending': pending,
                'appended': self.counts['appended'],
                'gap': self.counts['gap'],
                'dropped_intents': self.counts['dropped_intents'],
                'skipped_notes': self.index.skipped,
                'tickets': len(self._active),
                'rule_mismatch': self.counts['rule_mismatch'],
                # Slice 4a: pull-request reads and branch records.
                'pr_reads': self.counts['pr_reads'],
                'pr_unverified': self.counts['pr_unverified'],
                'pr_unknown': self.counts['pr_unknown'],
                'pr_branch_changed': self.counts['pr_branch_changed'],
                'pr_integration': self.counts['pr_integration'],
                'pr_not_open': self.counts['pr_not_open'],
                'pr_budget_spent': self.counts['pr_budget_spent'],
                'pr_backoff_over': self.counts['pr_backoff_over'],
                'pr_reads_deferred': self.counts['pr_reads_deferred'],
                'pr_seen_over': sum(f.prs_seen_over for f in
                                    self.index.tickets.values()),
                'branch_changed_over': sum(
                    f.branch_changed_over
                    for f in self.index.tickets.values()),
                # Slice 4b: questions and the class reset.
                'question_unmatched': sum(
                    f.question_unmatched
                    for f in self.index.tickets.values()),
                'questions_open': sum(f.open_unreleased() for f in
                                      self.index.tickets.values()),
                'released_ledger': self.counts['released_ledger'],
                'released_manifest': self.counts['released_manifest'],
                'manifest_releases': self.counts['manifest_releases'],
                'class_reset': self.counts['class_reset'],
                'approval_during_run': self.counts['approval_during_run'],
                'reject_not_counted': self.counts['reject_not_counted'],
                'gate_unreleased_hold': self.counts['gate_unreleased_hold'],
                'release_errors': self.counts['release_errors'],
                'release_given_up': self.counts['release_given_up'],
                'release_prefix_shared':
                    self.counts['release_prefix_shared'],
                # Slice 6a: the directive fetches.
                'directive_fetches': self.counts['directive_fetches'],
                'directive_failed': self.counts['directive_failed'],
                'directive_malformed': self.counts['directive_malformed'],
                'directive_no_parent': self.counts['directive_no_parent'],
                'directive_changed': self.counts['directive_changed'],
                'directive_parent_changed':
                    self.counts['directive_parent_changed'],
                'directive_epics': len(self.index.directives),
                'directive_epics_over': self.counts['directive_epics_over'],
                'directive_fetches_dropped':
                    self.counts['directive_fetches_dropped'],
                # Slice 6b-B1: first sights, changes, holds and notices.
                'directive_fetches_put_back':
                    self.counts['directive_fetches_put_back'],
                'directive_prechecks': self.counts['directive_prechecks'],
                'directive_first_sight':
                    self.counts['directive_first_sight'],
                'directive_first_looser':
                    self.counts['directive_first_looser'],
                'directive_tightened': self.counts['directive_tightened'],
                'directive_loosened': self.counts['directive_loosened'],
                'directive_put_back': self.counts['directive_put_back'],
                'directive_requests': self.counts['directive_requests'],
                'directive_holds': self.counts['directive_holds'],
                'directive_pending': sum(
                    1 for e in self.index.directives.values()
                    if e.get('pending') is not None),
                'directive_malformed_noted':
                    self.counts['directive_malformed_noted'],
                'directive_unreadable': len(self._directive_malformed_since),
                'directive_notices': self.counts['directive_notices'],
                'directive_notices_over':
                    self.counts['directive_notices_over'],
                'directive_pruned': self.index.directive_pruned,
                # Review of 6b-B1.
                'directive_refetches': self.counts['directive_refetches'],
                'directive_wait_bounded':
                    self.counts['directive_wait_bounded'],
                'directive_wait_unread':
                    self.counts['directive_wait_unread'],
                'directive_malformed_over':
                    self.counts['directive_malformed_over'],
                'directive_tombs': len(self.index.directive_tombs),
            }

    def last_spawn_step(self, tid):
        """The position of the ticket's latest `phase-spawn` record of the
        current epoch (the highest generation above the epoch's floor,
        appended or queued), or None (D7: an adopted position past the
        gate is lowered to the earlier of itself and this one,
        `lower_adopted`). A spawn of an epoch that ended with `done` is
        never counted: a ticket run again while fleetd was down would
        otherwise resume past steps it never ran in this epoch."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            floor = facts.spawn_floor() if facts is not None else None

            def counts(generation):
                return (isinstance(generation, int)
                        and (floor is None or generation > floor))

            best = None
            for (position, generation) in self.index.spawns.get(tid, {}):
                if counts(generation) and (best is None
                                           or generation > best[1]):
                    best = (position, generation)
            for job in self._jobs:
                if job.kind == 'spawn' and job.tid == tid and counts(
                        job.spawn[1]) and (best is None
                                           or job.spawn[1] > best[1]):
                    best = job.spawn
            # A spawn the drain has not turned into a job yet.
            for intent in self._intents:
                if (intent.get('k') == 'spawn' and intent.get('tid') == tid
                        and counts(intent.get('gen'))
                        and (best is None or intent['gen'] > best[1])):
                    best = (intent.get('pos'), intent['gen'])
            return best[0] if best else None

    def lowered_position(self, tid, adopted):
        """`lower_adopted` over this ticket's last spawn of the epoch."""
        return lower_adopted(adopted, self.last_spawn_step(tid))

    def facts_of(self, tid):
        """A copy of the current facts of `tid` (tests, health)."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            if facts is None:
                return None
            return {'epoch': facts.epoch, 'mode': facts.mode,
                    'class': facts.cls,
                    'questions': {k: dict(v)
                                  for k, v in facts.questions.items()},
                    'outcomes': list(facts.outcomes),
                    'prs_seen': list(facts.prs_seen),
                    'prs_verified': list(facts.prs_verified),
                    'pr_settled': dict(facts.pr_settled),
                    'reviewed': {k: dict(v)
                                 for k, v in facts.reviewed.items()},
                    'branch': (dict(facts.branch) if facts.branch
                               else None),
                    'branch_changed': [dict(r)
                                       for r in facts.branch_changed],
                    'branch_changed_over': facts.branch_changed_over,
                    'policy_plan': facts.policy_plan,
                    'approval': facts.approval,
                    'terminal_gen': facts.terminal_gen,
                    'directive': (dict(facts.directive) if facts.directive
                                  else None),
                    'directive_failed': facts.directive_failed,
                    'directive_state': self.index.directive_values(
                        facts)['state']}

    # ── enforcement (managed deployments, main thread) ──

    def usable(self):
        """The ledger was read, has no fault and can take an enforced
        record."""
        return (self._loaded_once and self.state == 'ok'
                and not self._refused and not self._see_fault())

    def _see_fault(self):
        """The ledger's fault, or None. One met on this thread is made the
        recorder's state, as the drain does with its own: only a drain that
        finds the state `fault` opens the ledger again. That drain also
        sends the notice, which can take 30 seconds: not on this thread."""
        fault = self.ledger.fault
        if fault and self.state == 'ok':
            self.state = 'fault'
            self._wake.set()
        return fault

    def ledger_problem(self):
        """'' (also before the first read), the fault's code, or why this
        fleetd may not append to the ledger (`_level_problem`)."""
        if self._refused:
            return self._refused
        ledger = self.ledger
        if ledger is not None and ledger.fault:
            return ledger.fault
        if self.state == 'fault':
            return self._fault_told or lg.LEDGER_UNAVAILABLE
        return ''

    def ledger_since(self):
        """The time of the ledger's first record, '' before the first
        read."""
        return self._ledger_since

    def settle(self, tid, timeout=2.0):
        """Apply and append what waits, now and on this thread, so the facts
        of `tid` hold every boundary submitted so far. Starts no read of a
        pull request or a directive and waits for none: the drain runs those
        outside its lock. False when something of `tid` still waits, also
        for the ledger, or when something was lost in this call.

        Everything is worked through in its order. The time is looked at
        between two pieces, so the call ends at most one piece late; the
        rest stays for the drain or the next call."""
        deadline = self._monotonic() + timeout
        if not self._drain_lock.acquire(timeout=timeout):
            return False
        try:
            return self._settle_locked(deadline) and not self._waits(tid)
        except Exception as exc:  # noqa: BLE001 - the caller waits
            self._log(f'settle for {tid} failed '
                      f'({type(exc).__name__}: {exc})')
            return False
        finally:
            self._drain_lock.release()

    def _settle_locked(self, deadline):
        """False when an intent or a record was dropped by an error."""
        def lost():
            return self.counts['apply_errors'] + self.counts['append_errors']

        before = lost()
        if self.state in ('ok', 'fault'):
            self._apply_all(deadline)
        if self.state == 'ok':
            self._append_all(deadline)
        self._write_pending()
        return lost() == before

    def _waits(self, tid):
        """Whether an intent or a record of `tid` is not yet written."""
        with self._lock:
            return (any(intent.get('tid') == tid for intent in self._intents)
                    or any(tid in (job.tid,
                                   (job.data.get('ext') or {}).get('ticket'))
                           for job in self._jobs))

    def start_of(self, tid):
        """The ticket's latest start record as a dict, or None."""
        with self._lock:
            found = self.index.starts.get(tid)
            return dict(found) if found is not None else None

    def started(self):
        """The tickets this ledger has a start record of."""
        with self._lock:
            return set(self.index.starts)

    def run_done(self, tid):
        """Whether the ticket's current run ended with `done`."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            return facts is not None and facts.terminal_gen is not None

    def done_at(self, tid):
        """When the ticket's current run ended with `done`, or ''."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            return facts.done_at if facts is not None else ''

    def last_generation(self, tid):
        """The highest generation the ledger has a worker or the end of a
        run for, 0 for none. A later worker must be above it: one at or
        below the end of the last run would not count as this run's."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            return max(self.index.last_spawn_gen.get(tid, 0),
                       (facts.spawn_floor() or 0) if facts else 0)

    def done_of(self, tid, observations):
        """Whether a blocker is done, by fleetd's own records (design 3.5):
        'done', 'not-done', 'closed', or 'no-record' for a ticket this
        ledger has no start of. Done: the current run ended with fleetd's
        `done`, and it has no pull request or its verified ones were merged
        in this run. A closed one does not count when another was merged;
        'closed': each of them is closed. One that was seen and that fleetd
        could not verify is not merged. `observations`: the rows of the
        merge poll's control file, the oldest first."""
        with self._lock:
            if tid not in self.index.starts:
                return 'no-record'
            facts = self.index.tickets[tid]
            if facts.terminal_gen is None:
                return 'not-done'
            seen = facts.prs_seen or facts.prs_seen_over
            wanted, since = set(facts.prs_verified), facts.since
        if not seen and not wanted:
            return 'done'
        states = self._pr_states(tid, wanted, since, observations)
        if not wanted or not states <= {'merged', 'closed'}:
            return 'not-done'
        return 'done' if 'merged' in states else 'closed'

    @staticmethod
    def _pr_states(tid, wanted, since, observations):
        """The last observed state in this run of each pair of `wanted`, as
        a set; None in it for one that was not observed."""
        seen_as = {}  # pair -> its last state; a merge is the last one
        for row in observations:
            pair = (row.get('repo'), row.get('pr'))
            if (row.get('kind') == 'merge' and row.get('tid') == tid
                    and since and str(row.get('observed_at')) >= since
                    and pair in wanted and seen_as.get(pair) != 'merged'):
                seen_as[pair] = row.get('state')
        return {seen_as.get(pair) for pair in wanted}

    def merged(self, tid, observations):
        """Whether control itself saw the pull requests of the ticket's
        current run merged: it verified every one that was seen, and each is
        merged, or closed next to a merged one. From the merge poll's rows
        and from fleetd's own recorded reads right at the merge
        (`MERGE_SEEN`), since the poll comes after the run. Never from a
        worker's line or the manifest."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            if facts is None or facts.prs_seen_over:
                return False
            wanted, since = set(facts.prs_verified), facts.since
            floor = facts.spawn_floor()
            rows = []
            for entry in self.index.lines.get(tid, []) + self._lines.get(
                    tid, []):
                found = MERGE_SEEN.match(entry.get('line') or '')
                gen = entry.get('generation')
                if (found and entry.get('kind') == cl.MERGE_ATTEMPT
                        and _int_ok(gen) and (floor is None or gen > floor)):
                    rows.append({'kind': 'merge', 'tid': tid,
                                 'repo': found.group(1),
                                 'pr': int(found.group(2)),
                                 'state': 'merged',
                                 'observed_at': entry.get('at')})
            if not set(facts.prs_seen) <= wanted:
                return False
        states = self._pr_states(tid, wanted, since,
                                 list(observations) + rows)
        return 'merged' in states and states <= {'merged', 'closed'}

    def unverified_pairs(self, tid):
        """The pull requests that were seen and neither verified nor
        judged."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            return [pair for pair in (facts.prs_seen if facts else ())
                    if pair not in facts.prs_verified
                    and pair not in facts.pr_settled]

    def spawn_recorded(self, tid, step, generation):
        """`FactsIndex.spawn_recorded`: is there a record from before the
        fork for this worker?"""
        with self._lock:
            return self.index.spawn_recorded(tid, step, generation)

    def spawned_in_run(self, tid):
        with self._lock:
            return self.index.spawned_in_run(tid)

    def _spawns_of_run(self, tid):
        """[(generation, position)] of the workers of the current run
        (caller holds the lock)."""
        facts = self.index.tickets.get(tid)
        floor = facts.spawn_floor() if facts is not None else None
        late = self.index.late.get(tid, ())
        return [(gen, pos) for pos, gen in self.index.spawns.get(tid, {})
                if (floor is None or gen > floor) and (pos, gen) not in late]

    def ran_in_run(self, tid, position):
        with self._lock:
            return any(pos == position
                       for _gen, pos in self._spawns_of_run(tid))

    def open_of(self, tid):
        """'none', 'some' or 'unknown': is a question of the ticket open?
        Reads notes.md now and records nothing. `unknown` when the file or
        the ledger cannot be read."""
        try:
            if not self._loaded_once:
                return 'unknown'
            if self.open_keys(tid):
                return 'some'
            notes = read_notes(tid, self._repos_root(tid),
                               self._tickets_root(tid))
            if notes is None:
                return 'unknown'
            with self._lock:
                facts = self.index.tickets.get(tid)
                released = set(facts.questions) if facts is not None else ()
            return ('some' if any(question_key(text) not in released
                                  for state, text in read_questions(
                                      notes, exact=True)
                                  if state == OPEN) else 'none')
        except Exception as exc:  # noqa: BLE001 - unknown starts nothing
            self._log(f'questions of {tid} not read '
                      f'({type(exc).__name__}: {exc})')
            return 'unknown'

    def open_keys(self, tid, state=OPEN):
        """The open question keys of the run, in the order of the record;
        with RELEASED the answered ones."""
        with self._lock:
            facts = self.index.tickets.get(tid)
            return [key for key, entry in (facts.questions.items()
                                           if facts is not None else ())
                    if entry['state'] == state]

    def open_texts(self, tid, asked=()):
        """The texts of the open questions: those on record, then the open
        bullets of notes.md and `asked` that are not on record yet."""
        notes = read_notes(tid, self._repos_root(tid),
                           self._tickets_root(tid))
        with self._lock:
            facts = self.index.tickets.get(tid)
            known = dict(facts.questions) if facts is not None else {}
        found = {key: entry['text'] for key, entry in known.items()
                 if entry['state'] == OPEN}
        for text in [text for state, text in read_questions(
                notes or b'', exact=True) if state == OPEN] + list(asked):
            if question_key(text) not in known:
                found[question_key(text)] = text
        return list(found.values())

    def _answers_of(self, tid):
        """What `see_questions` last read of the answers."""
        return self._answers.get(tid) or dc.Answers('', {}, {})

    def block_text(self, tid, block, text):
        """The text a question of the worker's hold block `block` is on
        record with. A block is a new act of the worker: with a question
        that is answered already, it is asked again, except by the block
        that the answer was for. (A bullet stays in the file after its
        answer, so it is never asked again.)"""
        key = question_key(text)
        if key not in self.open_keys(tid, RELEASED):
            return text
        _record, request = self._answers_of(tid).by_key.get(key, (None, {}))
        if ((request or {}).get('ext') or {}).get('block') == block:
            return text
        again = asked_again(text, block)
        self._again[question_key(again)] = key
        return again

    def blocks_asked(self, tid, besides):
        """How many hold blocks a person was asked about since the ticket's
        latest start (a run can have several), the one named `besides` not
        counted."""
        since = (self.start_of(tid) or {}).get('seq', 0)
        return sum(seq > since and block != besides for block, seq in
                   self._answers_of(tid).blocks.items())

    def see_questions(self, tid, asked, position, generation, block=''):
        """Take in what persons answered and what is asked now: the open
        bullets of notes.md and `asked`, the texts of the worker's hold
        block `block`. '' or a wait code. Managed, main thread; call `settle`
        after it: what it records is in memory first, and both the answers
        and the questions are still there after a kill.

        An answer releases the key its request names, and nothing else does.
        It is looked up by the run and not by a hold, so none is lost with
        the store."""
        try:
            if not self.usable():
                return 'FACTS_PENDING'
            epoch = self.epoch_of(tid)
            found = dc.answers(self.ledger, tid, epoch)
            self._see_fault()
            if found.code != dc.OK:
                return 'FACTS_PENDING'
            self._answers[tid] = found
            opened = self.open_keys(tid)
            for key, (record, _request) in found.by_key.items():
                if key in opened and self._release_keys(
                        tid, None, VIA_LEDGER, record['seq'], epoch,
                        generation, only={key}):
                    self._write_file(tid)
            notes = read_notes(tid, self._repos_root(tid),
                               self._tickets_root(tid))
            obs = {'asked': [[OPEN, self.block_text(tid, block, text)]
                             for text in asked]}
            if notes is not None:
                obs['questions'] = [list(q) for q in read_questions(
                    notes, exact=True)]
            with self._lock:
                facts = self.index.ticket(tid)
                known = set(facts.questions) | facts.released_early
            if any(state == OPEN and question_key(text) not in known
                   for state, text in obs.get('questions', [])
                   + obs['asked']):
                self._submit({'k': 'questions', 'tid': tid, 'pos': position,
                              'gen': generation, 'obs': obs})
            return ''
        except Exception as exc:  # noqa: BLE001 - the step waits
            self._log(f'questions of {tid} not taken in '
                      f'({type(exc).__name__}: {exc})')
            return 'FACTS_PENDING'

    def asked_at(self, tid, step):
        """Where a question that stops `step` came from: the position of the
        run's latest worker, once the implement step ran or while the plan
        is still written, else ''."""
        with self._lock:
            if (step not in PRE_GATE
                    and self.index.step_of_run(tid, 'STEP_4') is None):
                return ''
            found = self._spawns_of_run(tid)
            return max(found)[1] if found else ''

    def answered_place(self, tid, position):
        """Where the ticket goes on after its last answer (design 5.3):
        `position`, the step that asked, when the question was asked after
        the implement step and the plan is the request's, or when there is
        no plan yet; else the reconcile step. '' when the ledger does not
        say it now."""
        if _STEP_OF.match(position or '').group(0) in PRE_GATE:
            return position
        found = dc.answers(self.ledger, tid, self.epoch_of(tid))
        if found.code != dc.OK:
            return ''
        _record, request = max(found.by_key.values(), default=(None, None),
                               key=lambda pair: pair[0]['seq'])
        plan = self.plan_now(tid)
        with self._lock:
            step4 = self.index.step_of_run(tid, 'STEP_4')
        if (position and request and step4 is not None
                and request['seq'] > step4 and plan is not None and plan.ok
                and plan.content_id == request['plan_id']):
            return position
        return 'STEP_3_5'

    def ask_question(self, tid, hold, generation, position, offered=None,
                     may_ask=True, timeout=5.0, block=''):
        """The open request for one open question of the ticket, made when
        there is none (design 7). `offered`: {key: answers} of the worker's
        hold block `block`. Call `see_questions` and `settle` first.

        The first open bullet of notes.md comes first, then what else is
        open. The person reads control's own copy of the question and of the
        section it stands in, so a changed file changes nothing. One request
        per run and question, however often the section or the hold
        changes."""
        offered = offered or {}
        try:
            opened = self.open_keys(tid)
            found = dc.asked(self.ledger, tid, hold, QUESTION_TYPE)
            self._see_fault()
            if found.code != dc.OK:
                return Question('FACTS_PENDING', '', '', None)
            old = found.request
            epoch = self.epoch_of(tid)
            had = (old or {}).get('ext') or {}
            if had.get('epoch') == epoch and had.get('key') in opened:
                return Question('', '', '', old)
            notes = read_notes(tid, self._repos_root(tid),
                               self._tickets_root(tid))
            if not opened:
                return Question('NOTES_UNREADABLE' if notes is None
                                else 'FACTS_PENDING', '', '', None)
            if not may_ask:
                return Question('', '', '', None)
            order = [question_key(text) for state, text in read_questions(
                notes or b'', exact=True) if state == OPEN]
            key = next((k for k in order if k in opened), opened[0])
            with self._lock:
                text = self.index.tickets[tid].questions[key]['text']
            plan = self.plan_now(tid)
            data = text.encode('utf-8', 'replace')

            def compute(section=b'\n'.join(question_lines(notes or b''))):
                source = cid.QuestionSource(
                    None, hashlib.sha256(data).hexdigest(), text=data,
                    section=section)
                return cid.compute(tid, QUESTION_TYPE, 'question-v1', source)

            content = compute()
            if not content.ok:  # too long to show, or no text at all
                content = compute(data)
            ext = {'hold': hold, 'epoch': epoch, 'reason': 'question-open',
                   'key': key, 'text': shown_text(redact(text)),
                   'block': block if key in offered else ''}
            first = self._again.get(key)
            if key in offered and first:
                # Which question it is, and what the last answer to it was.
                ext['again_of'] = first
                _seq, ext['answered_before'] = max((
                    (r['seq'], shown_text(redact(
                        (r.get('ext') or {}).get('text') or r['answer'])))
                    for k, (r, made) in self._answers_of(tid).by_key.items()
                    if first in (k, made['ext'].get('again_of'))),
                    default=(0, '?'))
            if offered.get(key):
                ext['options_by'] = 'worker'
            got = []

            def write():
                got.append(dc.create_request(
                    self.ledger, tid, QUESTION_TYPE, lambda: content,
                    QUESTION_OPEN, [*offered.get(key, ()), ANSWERED],
                    generation=generation,
                    plan_id=(plan.content_id if plan is not None and plan.ok
                             else None),
                    position=position, ext=ext,
                    repeat_ext=('epoch', 'key')))
                return got[-1]

            code = self._write_now(tid, timeout, write)
            if code:
                return Question('DECISION_NOT_RECORDED', code, '', old)
            return Question('', '', '', got[-1].record)
        except Exception as exc:  # noqa: BLE001 - the hold stays
            self._log(f'question of {tid} not asked '
                      f'({type(exc).__name__}: {exc})')
            return Question('FACTS_PENDING', '', '', None)

    def drop_question(self, tid, request, timeout=5.0):
        """Nobody needs the answer any more. A request that could not be
        voided expires; its answer would change nothing."""
        self._write_now(tid, timeout, lambda: dc.void(
            self.ledger, request['request'], 'cancelled'))

    def decide(self, tid, write, timeout=5.0):
        """Append a person's decision with `write()`, from the thread of the
        decision interface: '' or a code, as `_write_now`. The record is not
        taken in here. The main thread finds it in the ledger, as one that
        another process wrote."""
        return self._write_now(tid, timeout, write, own=False)

    def _write_now(self, tid, timeout, write, own=True):
        """Append one record of `tid` on this thread. '' when it is written,
        else the ledger's code. The drain lock keeps the background writer
        out. The record never goes before one of the ticket that waits: the
        `done` of a run behind the start of the next would be passed over
        by a rebuild."""
        deadline = self._monotonic() + timeout
        if not self._drain_lock.acquire(timeout=timeout):
            return LEDGER_BUSY
        try:
            while True:
                self._retry_code = ''
                whole = self._settle_locked(deadline)
                if not self.usable():
                    return self.ledger_problem() or LEDGER_BUSY
                if not whole:
                    return LEDGER_BUSY
                if not self._waits(tid):
                    got = write()
                    self._see_fault()
                    if got.code != LEDGER_BUSY:
                        break
                left = deadline - self._monotonic()
                if left <= 0 or self._stop.is_set():
                    return LEDGER_BUSY
                # A lock is soon free again; a full disk is not.
                time.sleep(min(left, WRITE_RETRY_SECS if self._retry_code
                               not in ('', LEDGER_BUSY) else 0.02))
            record = got.record
            if record is None:
                return got.code
            if not own:
                return ''
            with self._release_lock:
                # This process's own: no reason to read the ledger again.
                self._own_seqs.add(record['seq'])
                self._dc_own.add(record['seq'])
            with self._lock:
                self.index.add(record)
            return ''
        except Exception as exc:  # noqa: BLE001 - never "written"
            self._log(f'record not written ({type(exc).__name__}: {exc})')
            return lg.LEDGER_WRITE_FAILED
        finally:
            self._drain_lock.release()

    def record_start(self, tid, epoch, entry, generation, log_lines,
                     timeout=5.0):
        """Write the start record of run `epoch`, made by a person's queue
        entry with the timestamp `entry`. '' when it is written. One entry
        never makes two records. Call `settle` before the run number is
        chosen: the end of the last run may still wait."""
        ext = {'ticket': tid, 'epoch': epoch, 'generation': generation,
               'by': enforce.PERSON, 'entry': entry, 'log_lines': log_lines}

        def append():
            if tid in self._start_unsure:
                # The last try may have been written after all.
                found = lg.scan(self.ledger.root, head_seq=self.ledger.seq,
                                keep=lg.KEEP_TO_HEAD)
                if found.error:
                    return lg.Result(lg.LEDGER_OUTCOME_UNKNOWN)
                for record in reversed(found.records):
                    old = record.get('ext') or {}
                    if (record.get('topic') == TOPIC_START
                            and start_ext_ok(old)
                            and all(old[k] == ext[k]
                                    for k in ('ticket', 'epoch', 'entry'))):
                        return lg.Result(lg.OK, record)
            return self.ledger.append_locked('note', {'topic': TOPIC_START},
                                             ext)

        def write():
            if epoch < self.epoch_of(tid):
                return lg.Result(dc.BAD_ARGUMENT)
            return self.ledger.run_locked(append)

        if not start_ext_ok(ext):
            return dc.BAD_ARGUMENT
        known = self.start_of(tid)
        if known and (known['epoch'], known['entry']) == (epoch, entry):
            return ''
        code = self._write_now(tid, timeout, write)
        if code == lg.LEDGER_OUTCOME_UNKNOWN:
            self._start_unsure.add(tid)
        elif not code:
            self._start_unsure.discard(tid)
        return code

    def record_spawn_now(self, tid, position, generation, plan_id,
                         seen=None, known=None, timeout=5.0):
        """Write the `phase-spawn` record before the fork. '' when it is
        written or was there already. The same content as `_append_spawn`,
        whose later try then finds a duplicate and skips. `seen`: the
        highest decision in what was placed for this worker; `known`: the
        highest there is, recorded when not all of them fitted."""
        ext = {'epoch': self.epoch_of(tid)}
        if seen is not None:
            ext['seen'] = seen
            if known is not None and known != seen:
                ext['known'] = known
        fetched = {'ticket': tid, 'position': position, 'plan_id': plan_id}
        return self._write_now(tid, timeout, lambda: dc.record_policy(
            self.ledger, tid, 'phase-spawn',
            lambda: cid.compute(tid, 'phase-spawn', 'position-v1',
                                fetch=lambda *_: dict(fetched),
                                display=False),
            'phase-dispatch', generation=generation, position=position,
            ext=ext))

    def reconcile_finished(self, tid, generation):
        """fleetd itself saw the reconcile worker of `generation` finish:
        what it was given is not new any more. Not recorded (a kill, a full
        disk): the next one is given it as new once more."""
        with self._lock:
            found = self.index.step_seq.get((tid, 'STEP_3_5'))
        if found is None or found[1] != generation or found[2] is None:
            return
        ext = {'ticket': tid, 'epoch': self.epoch_of(tid),
               'generation': generation, 'seen': found[2]}
        if self.note(tid, TOPIC_RECONCILED, ext):
            with self._lock:
                self.index.apply_reconciled(ext)

    def resumed(self, epic, tickets):
        """One note that a person lifted the stop of `epic`, queued after
        the stop file is gone. Not recorded: logged, the resume stands."""
        if not self.note(epic, TOPIC_RESUMED, {
                'ticket': epic, 'by': 'dashboard', 'tickets': tickets}):
            self._log(f'the resume of {epic} is not in the ledger')

    def _unread(self, tid, epoch, generation):
        """`enforce.Inputs.unread`, or None when the ledger cannot be read
        now. All from the ledger: fleetd's own records of the starts, of the
        ends it saw, and of what persons decided.

        A try is a reconcile worker started with the latest of the new
        decisions, since the last one that got any further and since a
        person started the ticket: a later decision, some progress and a new
        start each give all tries again. `generation` is the one a worker
        would get now: a record that has it already was never forked.

        Until the run's first STEP_4 a new answer counts also when no
        reconcile was started for it: the ticket's place, which sends it
        there, can be lost. (A "no" needs that not: it is a hold.) Later on an
        answer may belong to the step that asked (design 5.3), and only a
        started reconcile tells."""
        with self._lock:
            done = self.index.reconciled.get(tid, 0)
            begun = self.index.starts.get(tid, {}).get('seq', 0)
            given = self.index.reconciles_of_run(tid)
            built = self.index.step_of_run(tid, 'STEP_4') is not None
        known = max((row[2] for row in given), default=0)
        if built and known <= done:
            return 'none'
        found = dc.answers(self.ledger, tid, epoch)
        if found.code != dc.OK:
            return None
        new = new_decisions(found, done)
        if not any(seq <= known for seq in new) and (
                built or not any(answer['seq'] > done
                                 for answer, _ in found.by_key.values())):
            return 'none'
        tries = sum(gen < generation and seq > begun and then == done
                    and had >= max(new) for gen, seq, had, then in given)
        return 'over' if tries >= enforce.RECONCILE_TRIES else 'again'

    def judge_inputs(self, tid, step, plan, generation):
        """The `enforce.Inputs` of the ticket's `step`, or a wait code. Call
        `settle` first. `generation` is the one the worker would get. `plan`
        is the plan's `content_id.Computed` now, taken with `display=False`
        (a plan too large to show still has its id), or None."""
        try:
            if not self.usable():
                return 'FACTS_PENDING'
            readable = plan is not None and plan.ok
            with self._lock:
                facts = self.index.tickets.get(tid) or TicketFacts()
                epoch, mode, cls = facts.epoch, facts.mode, facts.cls
                step4 = self.index.step_of_run(tid, 'STEP_4')
            found = dc.standing(self.ledger, tid, epoch,
                                plan.content_id if readable else None)
            self._see_fault()
            if found.code != dc.OK:
                return 'FACTS_PENDING'
            unread = self._unread(tid, epoch, generation)
            if unread is None:
                return 'FACTS_PENDING'
            person_plan = found.plan
            if step.startswith('STEP_4') and _yes_for_this(found):
                # A person has to see each version of a risk.
                shown = self._risks_shown(tid, found.record)
                if shown is None and enforce.need(
                        mode, cls, found.person) != enforce.POLICY:
                    return 'FACTS_PENDING'
                person_plan = 'same' if shown else 'changed'
            size = cid.plan_display_size(plan) if readable else None
            decided = found.record['seq'] if found.record else None
            with self._lock:
                reconciled, built = (
                    decided is not None
                    and self.index.step_seen(tid, name, decided)
                    for name in ('STEP_3_5', 'STEP_4'))
            return enforce.Inputs(
                step=_STEP_OF.match(step).group(0), mode=mode, cls=cls,
                open=self.open_of(tid), person=found.person,
                person_run=found.run, person_plan=person_plan,
                policy=found.policy,
                plan=('unreadable' if size is None else
                      'too-large' if size > cid.DISPLAY_LIMIT else 'ok'),
                step4=step4 is not None,
                no_after=(found.person == 'no' and step4 is not None
                          and not built),
                reconciled=reconciled, unread=unread)
        except Exception as exc:  # noqa: BLE001 - the step waits
            self._log(f'judge inputs of {tid} not read '
                      f'({type(exc).__name__}: {exc})')
            return 'FACTS_PENDING'

    def for_worker(self, tid):
        """What a worker of the ticket is given before it starts, as
        `(facts file text, answers.json text, the highest decision in it,
        the highest there is)`, or None when the ledger cannot be read
        now."""
        found = dc.answers(self.ledger, tid, self.epoch_of(tid))
        self._see_fault()
        if found.code != dc.OK:
            return None
        with self._lock:
            text = self._render_locked(tid)
            done = self.index.reconciled.get(tid, 0)
        answers, seen = answers_json(tid, found, done)
        return text, answers, seen, max(new_decisions(found, done),
                                        default=seen)

    def _risks(self, tid):
        """The `risk_versions.Risks` of the ticket now."""
        return rv.of(self._manifest(tid),
                     read_notes(tid, self._repos_root(tid),
                                self._tickets_root(tid)))

    def _risks_shown(self, tid, decision):
        """Whether the request of a person's yes showed every version of the
        ticket's regression risk that there is now; None when that cannot be
        told."""
        return rv.carried(self._request_ext(decision), self._risks(tid))

    def _request_ext(self, decision):
        code, found = dc.view(self.ledger, decision['request'])
        if code != dc.OK:
            raise ValueError(code)
        return found.request.get('ext') or {}

    def risks_approved(self, tid):
        """What control tells the worker that implements about the risk:
        `by=person` and the hash of each earlier version that person saw
        with the plan, or `by=policy`. None when the ledger cannot be read
        now."""
        plan = self.plan_now(tid)
        try:
            found = dc.standing(
                self.ledger, tid, self.epoch_of(tid),
                plan.content_id if plan is not None and plan.ok else None)
            if found.code != dc.OK:
                return None
            if _yes_for_this(found) and self._risks_shown(tid, found.record):
                rows = self._request_ext(found.record).get('risks') or ()
                return 'by=person\n' + ''.join(
                    row['risk'] + '\n' for row in rows)
        except Exception as exc:  # noqa: BLE001 - the worker waits
            self._log(f'regression risks of {tid} not read '
                      f'({type(exc).__name__}: {exc})')
            return None
        with self._lock:
            facts = self.index.tickets.get(tid) or TicketFacts()
            need = enforce.need(facts.mode, facts.cls, found.person)
        # Not the person's approval, so it must be the pipeline's own.
        return 'by=policy\n' if need == enforce.POLICY else None

    def approved_by_person(self, tid):
        """Whether a person's yes is what lets the ticket's plan be built;
        None when the ledger cannot be read now."""
        plan = self.plan_now(tid)
        found = dc.standing(
            self.ledger, tid, self.epoch_of(tid),
            plan.content_id if plan is not None and plan.ok else None)
        if found.code != dc.OK:
            return None
        return (found.person, found.run, found.plan) == ('yes', 'this',
                                                         'same')

    def plan_now(self, tid):
        """The plan as `judge_inputs` takes it."""
        return self._plan_snapshot(tid)

    def plan_detail(self, tid):
        """Why its plan cannot be read, when that is known, else ''."""
        try:
            root, tickets = self._repos_root(tid), self._tickets_root(tid)
            return (several_changes(tid, root, tickets)
                    or notes_line_endings(read_notes(tid, root, tickets)))
        except Exception:  # noqa: BLE001 - only a word for the notice
            return ''

    def record_policy_now(self, tid, plan, generation, position,
                          timeout=5.0):
        """Write the policy approval of `plan` for the current run. '' when
        this run has one for this content that counts."""
        return self._write_now(tid, timeout, lambda: dc.record_policy(
            self.ledger, tid, DECISION_TYPE, lambda: plan, 'enforce',
            generation=generation, position=position,
            ext={'epoch': self.epoch_of(tid)}, repeat_ext=('epoch',)))

    def next_hold_number(self):
        """A number for the id of a new hold. No two holds of one ticket
        get the same: the first is answered by a record in between."""
        return self.ledger.seq or 0

    def question(self, tid, hold, reason, generation, position,
                 may_ask=True, may_replace=True, timeout=5.0):
        """What became of the question hold `hold` asks, and the request
        for it when there must be one (design 5.2). Call `settle` first.

        With no answer there is one open request that names this hold, this
        run and the plan on disk: an expired one, one of another hold (the
        store was lost) and one of an earlier plan get a successor.
        `may_replace` False leaves one of an earlier plan for now; nobody
        can approve by it. `may_ask` False: only look for the answer."""
        try:
            found = dc.asked(self.ledger, tid, hold)
            self._see_fault()
            if found.code != dc.OK:
                return Question('FACTS_PENDING', '', '', None)
            if found.answer or not may_ask:
                return Question('', '', found.answer, found.request)
            root = self._repos_root(tid)
            tickets = self._tickets_root(tid)
            sources = plan_sources(tid, root, tickets)
            plan = (cid.compute(tid, DECISION_TYPE, 'plan-v1', sources)
                    if sources is not None else None)
            if plan is None or not plan.ok:
                large = (plan is not None
                         and plan.code == cid.CONTENT_TOO_LARGE_TO_SHOW)
                return Question('PLAN_NOT_SHOWABLE' if large
                                else 'PLAN_UNREADABLE',
                                '' if large else self.plan_detail(tid), '',
                                found.request)
            risks = self._risks(tid)
            if risks.too_many:
                return Question('PLAN_NOT_SHOWABLE', 'regression_risks', '',
                                found.request)
            texts = {name: text for name, text in risks.versions
                     if text is not None}
            plan = plan._replace(blobs={**plan.blobs, **texts})
            with self._lock:
                facts = self.index.tickets.get(tid) or TicketFacts()
                ext = {'hold': hold, 'epoch': facts.epoch, 'reason': reason,
                       'mode': facts.mode, 'class': facts.cls,
                       'other_plan': other_plan(tid, root, tickets),
                       **rv.ext(risks),
                       # A decision ends the open request, so this stays
                       # right for as long as one is open.
                       'same_as_rejected':
                           plan.content_id in found.rejected}
            old = found.request
            if old is not None:
                had = old.get('ext') or {}
                same = all(had.get(k) == ext[k] for k in ('hold', 'epoch'))
                if same and (not may_replace or (
                        old['content_id'] == plan.content_id
                        and all(had.get(k) == ext[k] for k in SHOWN_EXT))):
                    return Question('', '', '', old)
            got = []

            def write():
                got.append(dc.create_request(
                    self.ledger, tid, DECISION_TYPE, lambda: plan,
                    QUESTION_PLAN, [ANSWER_APPROVE, ANSWER_REJECT],
                    generation=generation, plan_id=plan.content_id,
                    position=position, ext=ext,
                    repeat_ext=('hold', 'epoch', *SHOWN_EXT)))
                return got[-1]

            code = self._write_now(tid, timeout, write)
            if code:
                return Question('DECISION_NOT_RECORDED', code, '', old)
            return Question('', '', '', got[-1].record)
        except Exception as exc:  # noqa: BLE001 - the hold stays
            self._log(f'question of {tid} not asked '
                      f'({type(exc).__name__}: {exc})')
            return Question('FACTS_PENDING', '', '', None)

    # ── the drain (background thread) ──

    def drain_once(self):
        """Open the ledger if it is not open, apply every waiting intent,
        write the facts files that changed and append what can be
        appended. Returns the number of records appended."""
        with self._drain_lock:
            self._reads.clear()
            self._planned.clear()
            if not self._pending_read:
                self._read_pending()
            self._open()
            # Busy at the first open: the intents wait. Faulted: memory
            # keeps working (the files say `unavailable` when the ledger
            # was never read).
            if self.state in ('ok', 'fault'):
                self._apply_all()
                self._verify_due()
            appended = self._append_all() if self.state == 'ok' else 0
            self._write_pending()
            with self._lock:
                self._prune_directive()
            tasks, self._read_tasks = self._read_tasks, []
            if self._loaded_once:
                fetches, self._directive_tasks = self._directive_tasks, []
            else:
                # Review of 6b-B1 (B1-M3): no directive fetch is judged
                # before the ledger's first read (it would be compared with
                # the epic manifest, not the effective record the ledger
                # holds); the tasks wait for that read.
                fetches = []
        if not tasks and not fetches:
            return appended
        # The pull-request reads (slice 4a) and the directive fetches
        # (slice 6a) run after this pass's appends and outside the drain
        # lock, so a slow `gh` or tracker delays no append that was
        # waiting; intents submitted meanwhile wait for the next pass.
        # One PR_PASS_BUDGET_SECS for the reads and the fetches together, so
        # `_read_lock` is held at most that long (review 6A-6). The fetches
        # go first (review 6A-7): a slow pull-request read must not crowd
        # out a first-sight fetch, which a hold may wait on; a read left
        # over is read at the next pass.
        applied = False
        try:
            with self._read_lock:
                deadline = self._monotonic() + PR_PASS_BUDGET_SECS
                fetched = (self._do_fetches(fetches, deadline)
                           if fetches else [])
                results = self._do_reads(tasks, deadline) if tasks else []
            with self._drain_lock:
                self._apply_reads(results)
                self._apply_fetches(fetched)
                applied = True
                if self.state == 'ok':
                    appended += self._append_all()
                self._write_pending()
        finally:
            # A pass that raised before its fetches were applied leaves no
            # ticket planned forever (`_apply_fetches` discards its own).
            if fetches and not applied:
                with self._lock:
                    for task in fetches:
                        self._directive_planned.discard(task['tid'])
        return appended

    def _level_problem(self, records):
        """Why this fleetd may not append to the ledger, or ''. A managed
        one needs every decision at `enforced`; any other one leaves a
        ledger alone that began as `enforced`, because one lower decision
        or policy record in it would spoil it for good."""
        if self._managed:
            return (LEDGER_NOT_ENFORCED if enforce.not_enforced(records)
                    else '')
        level = self._assurance() if self._assurance else 'cooperative'
        if (records and records[0].get('assurance') == 'enforced'
                and level != 'enforced'):
            return (DEPLOYMENT_NOT_TRUSTED if self._untrusted
                    else LEDGER_IS_ENFORCED)
        return ''

    def _refuse(self, code):
        """Append nothing to the ledger from now on for the reason `code`,
        or '' to go on. A new reason is told once, on the drain's thread.
        When managed the self-check item `ledger` tells it."""
        told, self._refused = self._refused, code
        if not code or code == told:
            return
        self._log(f'nothing is appended to the ledger: {code}')
        if self._managed:
            return
        if code == DEPLOYMENT_NOT_TRUSTED:
            fix = ('Repair the deployment file and restart fleetd; leave '
                   'the ledger where it is.')
        else:
            fix = ('The ledger was begun while the deployment file said '
                   '`managed`. Say it again, or set the ledger and its head '
                   'file aside, and restart fleetd.')
        try:
            self._notify('fleetd-control-facts',
                         f'control facts: nothing is recorded in the ledger '
                         f'at {self.root} ({code}). What fleetd notes now is '
                         f'kept in memory and lost at its next restart. '
                         f'{fix}')
        except Exception:  # noqa: BLE001
            pass

    def _open(self):
        if self.state == 'ok':
            return
        try:
            if self.ledger is None:
                if self._untrusted and not os.path.lexists(
                        os.path.join(self.root, lg.FIRST_FILE)):
                    # No new ledger under a file that says nothing sure: its
                    # first record would fix the level.
                    self.state = 'fault'
                    self._refuse(DEPLOYMENT_NOT_TRUSTED)
                    return
                self.state = 'opening'
                self.ledger = lg.Ledger(self.root, log=self._ledger_log,
                                        assurance=self._assurance)
            elif self.ledger.fault:
                if self.ledger.reopen().code != lg.OK:
                    self._fault(self.ledger.fault)
                    return
            if self.ledger.fault:
                self._fault(self.ledger.fault)
                return
            ledger = self.ledger
            found = ledger.run_locked(
                lambda: lg.scan(ledger.root, head_seq=ledger.seq,
                                keep=lg.KEEP_TO_HEAD))
        except Exception as exc:  # noqa: BLE001 - an open never raises out
            self._fault(f'{type(exc).__name__}')
            return
        if isinstance(found, lg.Result):
            if self.ledger.fault:
                self._fault(self.ledger.fault)
                return
            # Busy: try again at the next drain. Before the first read a
            # busy that lasts counts as a fault (today's inputs, D4), so
            # fleetd never waits on another process's lock without end.
            if not self._loaded_once and self.state != 'fault':
                now = self._clock()
                if self._busy_since is None:
                    self._busy_since = now
                elif now - self._busy_since >= OPEN_BUSY_FAULT_SECS:
                    self._fault(LEDGER_BUSY)
            return
        self._busy_since = None
        if found.error:
            self._fault(found.error.get('code', 'LEDGER_UNREADABLE'))
            return
        if found.records:
            self._ledger_since = found.records[0]['ts']
        self._refuse(self._level_problem(found.records))
        if self._loaded_once:
            # Re-opened after a fault: memory is ahead of the ledger and
            # stays; the records still waiting are appended next.
            self.state = 'ok'
            self._log('ledger usable again; appending what waited')
            if self.counts['gap_unwritten']:
                self._jobs.append(Job('note', '', {
                    'topic': TOPIC_GAP,
                    'ext': {'count': self.counts['gap_unwritten']}}))
                self.counts['gap_unwritten'] = 0
            return
        index = FactsIndex(self._managed)
        for record in found.records:
            index.add(record)
        with self._lock:
            # Facts taken in memory while the ledger could not be read
            # (a fault before the first read) are laid over what it holds.
            # Each queued job is given the seq it will have when appended
            # (after everything read, in queue order), so a queued
            # `reap-mark` is judged against the queued spawns as a rebuild
            # would (round 2 of the slice 4b review).
            begins = self._rejudge_locked(index)
            virtual = index.max_seq
            for at, job in enumerate(self._jobs):
                for begun in begins.pop(at, ()):
                    index._epoch(*begun)
                virtual += 1
                ext = job.data.get('ext') if job.kind == 'note' else None
                if job.kind == 'spawn' and _TICKET.match(job.tid or ''):
                    index.spawn_seq[job.tid] = virtual
                elif (job.data.get('topic') == TOPIC_RECONCILED
                      and reconciled_ext_ok(ext)):
                    index.apply_reconciled(ext)
                elif (job.data.get('topic') == TOPIC_REAP_MARK
                      and reap_mark_ext_ok(ext)):
                    index.reap_marks[ext['ticket']] = (virtual,
                                                       ext['reap_seq'])
                elif (job.data.get('topic') in (TOPIC_APPROVAL_DURING_RUN,
                                                TOPIC_APPROVAL_IGNORED,
                                                TOPIC_REJECT_IGNORED)
                      and decision_seq_ext_ok(ext)):
                    index.applied.setdefault(ext['ticket'], set()).add(
                        ext['decision_seq'])
                elif job.data.get('topic') == TOPIC and isinstance(ext,
                                                                   dict):
                    index.apply_fact(ext)
                elif job.data.get('topic') == TOPIC_TERMINAL:
                    index.apply_terminal(ext)
                elif (job.data.get('topic') == TOPIC_CLASS_LOOSEN_SEEN
                      and class_loosen_seen_ext_ok(ext)):
                    index.apply_loosen_seen(ext)
                elif (job.data.get('topic') == TOPIC_CONTRADICTION
                      and _class_contradiction(ext)):
                    index.apply_loosen_seen(ext)
                elif (job.data.get('topic') == TOPIC_APPROVAL_BASELINE
                      and approval_baseline_ext_ok(ext)):
                    index.apply_approval_baseline(ext)
                elif (job.data.get('topic') == TOPIC_APPROVAL_CLEARED
                      and approval_cleared_ext_ok(ext)):
                    index.apply_approval_cleared(ext)
                elif (job.data.get('topic') == TOPIC_BRANCH_CHANGED
                      and branch_changed_ext_ok(ext)):
                    index.apply_branch_changed(ext)
                elif (job.data.get('topic') == TOPIC_PR_CHECK
                      and pr_check_ext_ok(ext)):
                    index.apply_pr_check(ext)
                elif (job.data.get('topic') == TOPIC_QUESTION_RELEASE
                      and question_release_ext_ok(ext)):
                    index.apply_question_release(ext)
                elif (job.data.get('topic') == TOPIC_CLASS_RESET
                      and class_reset_ext_ok(ext)):
                    index.apply_class_reset(ext)
                elif (job.data.get('topic') == TOPIC_GATE_SEEN
                      and gate_seen_ext_ok(ext)):
                    index.apply_gate_seen(ext)
                elif (job.data.get('topic') == TOPIC_DIRECTIVE
                      and directive_ext_ok(ext)):
                    # Slice 6b-B1: a directive seen while the ledger could
                    # not be read; its seq is learned at its append.
                    index.apply_directive(ext, None)
                elif (job.data.get('topic') in DIRECTIVE_TOPICS
                      and NOTE_CHECKS[job.data['topic']](ext)):
                    index.apply_directive_note(job.data['topic'], ext, None)
                # No TOPIC_DIRECTIVE_PARENT branch: that note is queued only
                # by `_record_directive`, which returns before anything is
                # queued until the ledger's first read (B1-M3), so none can
                # wait here (slice 6b review round R3, N2).
            for at in sorted(begins):
                # A dispatch with nothing queued after it.
                for begun in begins[at]:
                    index._epoch(*begun)
            for tid, old in self.index.tickets.items():
                # An epoch start taken in memory before the read, for an
                # epoch the ledger holds no record of yet.
                new = index.tickets.get(tid)
                if new is not None and not new.since and old.since:
                    new.since = old.since
            self.index = index
            self._release_state(index)
            # Every start begins a new recording period: fleetd may have
            # run with the flag off since the last one, writing lines with
            # no note. Something older than this start is read from the
            # log (`control_lines.since`).
            self._lines_since = time.strftime(
                '%Y-%m-%dT%H:%M:%SZ', time.gmtime(self._clock()))
            self._jobs.append(Job('note', '', {
                'topic': TOPIC_LINES_START,
                'ext': {'at': self._lines_since}}))
        self._loaded_once = True
        self.state = 'ok'
        self._fault_told = None

    def _rejudge_locked(self, index):
        """At the first read after a fault before it (caller holds `_lock`,
        `index` holds the ledger's records and nothing else yet): the
        epochs counted on the blank index are counted from the ledger's.

        Until the read every ticket began at epoch 0 in memory. Every
        epoch a queued job, a waiting intent or a waiting directive fetch
        of a ticket carries gets the ledger's epoch of that ticket added,
        so the replay lays it over the right run and its record is
        appended with that run's number. Not managed: a dispatch the blank
        index took for the run it knew, with a generation above the `done`
        that ended the ledger's latest run, begins a new epoch (the rule
        of `_apply_dispatch`): one more for everything queued from that
        dispatch on. Managed, only a start record begins a run, and none
        is written before the read.

        Returns {position in `_jobs`: [(tid, epoch)]}: the epochs the
        replay begins at those positions, also when no queued note names
        them. Not judged again: the choice of the branch line at such a
        dispatch (the first epoch's rule was used, see `_observe_branch`),
        and a pull-request back-off (read again)."""
        blind, self._blind = self._blind, {}
        tids = {job.tid for job in self._jobs}
        tids.update(intent.get('tid') for intent in self._intents)
        tids.update(task.get('tid') for task in self._directive_tasks)
        tids.update(blind)
        shift = {}
        for tid in tids:
            known = index.tickets.get(tid) if isinstance(tid, str) else None
            if known is None:
                continue
            at = None
            if known.terminal_gen is not None:
                at = next((position for generation, position
                           in blind.get(tid, ())
                           if generation > known.terminal_gen), None)
            if known.epoch or at is not None:
                shift[tid] = (known.epoch, at)

        def move(tid, holder, position):
            if (tid in shift and isinstance(holder, dict)
                    and _int_ok(holder.get('epoch'))
                    and holder.get('ticket', tid) == tid):
                base, at = shift[tid]
                holder['epoch'] += base + (
                    1 if at is not None and position >= at else 0)

        end = len(self._jobs)
        for position, job in enumerate(self._jobs):
            move(job.tid, job.data, position)
            move(job.tid, job.data.get('ext'), position)
        for intent in self._intents:
            # Submitted after the last blind pass applied everything.
            move(intent.get('tid'), intent.get('ext'), end)
        for task in self._directive_tasks:
            move(task.get('tid'), task, end)
        begins = {}
        for tid, (base, at) in sorted(shift.items()):
            if at is not None:
                begins.setdefault(at, []).append((tid, base + 1))
        return begins

    def _release_state(self, index):
        """At the first read of the ledger (caller holds `_lock`): what the
        release rules take from it (revision 10). Each ticket's `reap_seq`
        is its latest `reap-mark` after its latest spawn, else the ledger's
        highest seq now; a person decision above it that no note names is
        judged at the first release step (whether a worker runs is known
        then). A decision made since the latest spawn of a ticket with no
        such `reap-mark` is not counted: one note and one notice ask the
        person to run the script again."""
        head = index.max_seq
        tids = (set(index.tickets) | set(index.spawn_seq)
                | set(index.reap_marks)
                | {t for _s, t, _a, _p, _st in index.decisions})
        ignored = []
        with self._release_lock:
            self._known_seq = max(self._known_seq, head)
            self._start_head = head
            marked = {}
            for tid in tids:
                reap_seq, has_mark = index.reap_seq_of(tid, head)
                self._reap_seq.setdefault(tid, reap_seq)
                marked[tid] = has_mark
                decided = {field: True for field in (FIELD_APPROVE,
                                                     FIELD_REJECT)
                           if index.decided_since(tid, field)}
                if decided:
                    self._decided.setdefault(tid, {}).update(decided)
            for seq, tid, answer, prefixes, stage in index.decisions:
                if (seq in index.applied.get(tid, set())
                        or self._managed and answer == ANSWER_REJECT):
                    continue
                if seq > self._reap_seq.get(tid, head):
                    self._unclassified.append((seq, tid, answer, prefixes,
                                               stage))
                elif not marked.get(tid) and seq > max(
                        index.spawn_seq.get(tid, -1),
                        index.done_seq.get(tid, -1)):
                    ignored.append((seq, tid, answer))
        told = set()
        for seq, tid, answer in ignored:
            index.applied.setdefault(tid, set()).add(seq)
            facts = index.tickets.get(tid)
            self._jobs.append(Job('note', tid, {
                'topic': TOPIC_APPROVAL_IGNORED,
                'ext': {'ticket': tid,
                        'epoch': facts.epoch if facts is not None else 0,
                        'generation': None, 'decision_seq': seq}}))
            if tid not in told:
                told.add(tid)
                script = ('the ticket-reject script' if answer
                          == ANSWER_REJECT else 'the ticket-approve script')
                self._notices.append((tid, (
                    f'control facts: a decision on {tid} recorded while '
                    'fleetd could not tell whether a worker of it ran is '
                    'not counted; ' + (
                        f'decide on {tid} in the dashboard again'
                        if self._managed else f'run {script} {tid} again')
                    + ' if it still applies.')))

    def _ledger_log(self, line):
        self._log(f'ledger: {line}')

    def _fault(self, code):
        self.state = 'fault'
        if self._fault_told != code:
            self._fault_told = code
            if code == LEDGER_BUSY:
                text = (f'control facts: the ledger at {self.root} has been '
                        f'locked by another process for '
                        f'{int(OPEN_BUSY_FAULT_SECS)} seconds before fleetd '
                        'could read it. fleetd '
                        + ('waits' if self._untrusted or self._managed else
                           'goes on with today\'s inputs')
                        + ' and reads the ledger when the lock is released; '
                        'find the process that holds it (a long '
                        '`python3 -m fleetd.ledger verify`?).')
            else:
                waits = ('No worker starts until it is. Run'
                         if self._managed or self._untrusted else
                         'Nothing waits on it: records are kept in the '
                         'pending file. Run')
                text = (f'control facts: the ledger is not usable ({code}). '
                        f'{waits} `python3 -m fleetd.ledger verify '
                        f'--root {self.root}`, repair or move the ledger '
                        'aside and restart fleetd.')
            if self.faulted_unread():
                # D4 before the first read (slice 5 review, R3-2).
                text += (' Until fleetd has read the ledger, merges and '
                         'the merge-poll close of merged tickets follow '
                         'today\'s rule, with no check of '
                         'fleetd\'s pull-request set.')
            self._log(f'ledger fault {code}')
            try:
                self._notify('fleetd-control-facts', text)
            except Exception:  # noqa: BLE001
                pass

    # ── the pending file ──

    def _read_pending(self):
        """After a restart: take back the `phase-spawn` intents the store
        confirms; drop every other line (counted)."""
        self._pending_read = True
        if not os.path.lexists(self.pending_path):
            return
        try:
            read = wf.read_text_path(self.pending_path,
                                     limit=PENDING_READ_LIMIT)
        except Exception:  # noqa: BLE001
            read = None
        if read is None or not read.ok:
            self.counts['dropped_intents'] += 1
            return
        kept = []
        for line in read.data.splitlines():
            if not line.strip():
                continue
            job = self._pending_job(line)
            if job is None:
                self.counts['dropped_intents'] += 1
            else:
                kept.append(job)
        with self._lock:
            self._jobs.extendleft(reversed(kept))
            for job in kept:
                self._generation.setdefault(job.tid, job.spawn[1])

    def _pending_job(self, line):
        if self._managed:
            # The record is written before the fork. Writing it now would
            # heal a missing one (`SPAWN_RECORD_MISSING`).
            return None
        try:
            item = json.loads(line)
        except (ValueError, RecursionError):
            return None
        if not isinstance(item, dict) or item.get('k') != 'phase-spawn':
            return None
        tid, position = item.get('tid'), item.get('position')
        generation = item.get('generation')
        if not (isinstance(tid, str) and _TICKET.match(tid)
                and isinstance(position, str) and _POSITION.match(position)
                and _int_ok(generation) and generation > 0):
            return None
        try:
            if self._worker_seen is None or not self._worker_seen(
                    tid, generation):
                return None
            if self._position_of is None or (
                    self._position_of(tid) != position):
                return None
            # An older generation at the current position is a planted or
            # stale line: only the newest worker's spawn is taken back.
            if self._latest_generation is None or (
                    self._latest_generation(tid) != generation):
                return None
        except Exception:  # noqa: BLE001
            return None
        # Written after a restart, so after the fact: always late. Nothing
        # of the line but its ticket, position and generation is used.
        return Job('spawn', tid, {'late': True},
                   spawn=(position, generation))

    def _write_pending(self):
        with self._lock:
            lines = [job.pending_line() for job in self._jobs]
        lines = [line for line in lines if line]
        try:
            if not lines:
                if os.path.lexists(self.pending_path):
                    wf.remove_path(self.pending_path)
                return
            wf.write_atomic_path(self.pending_path,
                                 ''.join(f'{line}\n' for line in lines),
                                 mode=0o640)
        except Exception:  # noqa: BLE001 - the in-memory queue is the copy
            self.counts['pending_write_failed'] += 1

    # ── applying intents ──

    def _late(self, deadline):
        return deadline is not None and self._monotonic() >= deadline

    def _apply_all(self, deadline=None):
        """`deadline` (also in `_append_all`): stop between two pieces when
        it has passed. The drain gives none."""
        changed = set()
        while not self._late(deadline):
            with self._lock:
                if not self._intents:
                    break
                intent = self._intents.popleft()
            try:
                tid = self._apply(intent)
            except Exception as exc:  # noqa: BLE001
                self.counts['apply_errors'] += 1
                self._log(f"intent {intent.get('k')} for "
                          f"{intent.get('tid')} failed "
                          f'({type(exc).__name__}: {exc})')
                tid = intent.get('tid')
            if tid:
                changed.add(tid)
        for tid in sorted(changed):
            self._write_file(tid)

    def _queue_job(self, job):
        with self._lock:
            if len(self._jobs) >= PENDING_CAP:
                self.counts['gap'] += 1
                self.counts['gap_unwritten'] += 1
                return
            self._jobs.append(job)

    def _apply(self, intent):
        kind, tid = intent.get('k'), intent.get('tid')
        if not isinstance(tid, str) or not _TICKET.match(tid):
            return None
        handler = {'dispatch': self._apply_dispatch,
                   'spawn': self._apply_spawn,
                   'reap': self._apply_reap,
                   'questions': self._apply_questions,
                   'gate': self._apply_gate,
                   'terminal': self._apply_terminal,
                   'start': self._apply_start,
                   'forget': self._apply_forget,
                   'approval-cleared': self._apply_cleared,
                   'reap-mark': self._apply_reap_mark,
                   'note': self._apply_note}.get(kind)
        if handler is None:
            return None
        handler(tid, intent)
        # A note changes no fact: no facts-file rewrite (no rev bump).
        return None if kind == 'note' else tid

    def _facts(self, tid):
        with self._lock:
            return self.index.ticket(tid)

    def _apply_reap_mark(self, tid, intent):
        ext = intent.get('ext')
        if reap_mark_ext_ok(ext) and ext['ticket'] == tid:
            self._queue_job(Job('note', tid, {'topic': TOPIC_REAP_MARK,
                                              'ext': dict(ext)}))

    def _apply_questions(self, tid, intent):
        self._observe(tid, intent.get('obs') or {}, 'boundary',
                      intent.get('gen'), intent.get('pos'))

    def _apply_note(self, tid, intent):
        """A slice 4c note (`note`), checked again here."""
        topic, ext = intent.get('topic'), intent.get('ext')
        check = NOTE_CHECKS.get(topic)
        if (check is not None and isinstance(ext, dict)
                and ext.get('ticket') == tid and check(ext)):
            self._queue_job(Job('note', tid, {'topic': topic,
                                              'ext': dict(ext)}))

    def _apply_cleared(self, tid, intent):
        """A clear `_gate_now` took on the main thread, in intent order:
        the approval is `none` again (an earlier gate's intent drained
        before it may have set it) and the note is queued after that
        gate's policy record."""
        ext = intent.get('ext')
        if not approval_cleared_ext_ok(ext) or ext['ticket'] != tid:
            return
        with self._lock:
            facts = self.index.ticket(tid)
            if facts.epoch != ext['epoch']:
                return
            facts.approval = (NONE, None)
        self._queue_job(Job('note', tid, {'topic': TOPIC_APPROVAL_CLEARED,
                                          'ext': dict(ext)}))

    def _mark_since(self, facts):
        """An epoch fleetd watches from a dispatch or a start of this
        process, and whose start the ledger does not tell, began now
        (caller holds the lock). A later time than the true one only ever
        makes a merge observation stricter (S2)."""
        if not facts.since:
            facts.since = time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                        time.gmtime(self._clock()))

    def _apply_dispatch(self, tid, intent):
        generation = intent.get('gen')
        previous = None
        with self._lock:
            facts = self.index.ticket(tid)
            if self._managed:
                # Only a person's start record begins a run (`record_start`).
                previous = facts.branch_before
            elif (facts.terminal_gen is not None and _int_ok(generation)
                    and generation > facts.terminal_gen):
                # A dispatch after fleetd's own `done` record: a new
                # epoch. A worker writes neither the store row nor the
                # terminal record, so it cannot start one (D3a).
                previous = dict(facts.branch) if facts.branch else None
                facts = self.index.tickets[tid] = facts.next_epoch()
            elif (not self._loaded_once and facts.epoch == 0
                    and facts.terminal_gen is None and _int_ok(generation)):
                # A fault before the first read: the ledger may hold a
                # `done` below this generation that the blank index does
                # not know. Judged again at that read.
                seen = self._blind.setdefault(tid, [])
                if not seen or generation > seen[-1][0]:
                    seen.append((generation, len(self._jobs)))
            self._mark_since(facts)
            self._generation[tid] = generation
            self._active.add(tid)
            baseline = not facts.has_facts()
        source = 'boundary' if not baseline else 'baseline'
        obs = self._baseline_obs(intent, baseline)
        self._observe(tid, obs, source, generation, None,
                      first_mode=not facts.mode, candidates=True)
        self._observe_branch(tid, obs, generation, None, source,
                             previous=previous)
        self._approval_check(tid, obs, generation, baseline)
        self._verify_prs(tid, generation, None)
        # D8: the first dispatch of each child always fetches.
        self._plan_directive(tid, generation, force=True)

    @staticmethod
    def _baseline_obs(intent, baseline):
        """The observation with the whole-log pull requests only for a
        true baseline (no facts in the epoch yet); a re-dispatch takes pull
        requests from their brackets only (M1)."""
        obs = dict(intent.get('obs') or {})
        whole = obs.pop('prs_baseline', None)
        if baseline and whole:
            obs['prs'] = whole
        return obs

    def _hold_plan(self, job, computed):
        """Keep the plan copy taken at the boundary in `job`, within
        PLAN_MEMORY_CAP; past it the job reads the plan at append."""
        if computed is None:
            return
        size = sum(len(b) for b in (getattr(computed, 'blobs', None)
                                    or {}).values())
        with self._lock:
            if self._plan_held + size > PLAN_MEMORY_CAP:
                self.counts['plan_copies_not_kept'] += 1
                return
            self._plan_held += size
        job.plan, job.plan_bytes = computed, size

    def _release_plan(self, job):
        with self._lock:
            self._plan_held -= job.plan_bytes
        job.plan, job.plan_bytes = None, 0

    def _apply_forget(self, tid, intent):
        with self._lock:
            if self._running.get(tid) or tid not in self._active:
                return
            if intent.get('seq') != self._ensure_seq[tid]:
                # A later dispatch wrote (or found) the file again.
                return
            self._active.discard(tid)
            self._rev.pop(tid, None)
        self._remove_file(tid)

    def _apply_start(self, tid, intent):
        generation = intent.get('gen')
        with self._lock:
            facts = self.index.ticket(tid)
            self._mark_since(facts)
            last = self.index.last_spawn_gen.get(tid)
            for job in self._jobs:
                if job.kind == 'spawn' and job.tid == tid:
                    last = max(last or 0, job.spawn[1])
            self._active.add(tid)
            if _int_ok(generation):
                self._generation.setdefault(tid, generation)
            position = intent.get('pos')
            if (isinstance(position, str) and _POSITION.match(position)
                    and tid not in self._position):
                # The store's position at start: CONTROL_POSITION before
                # the next spawn.
                self._position[tid] = position
        gap = (_int_ok(generation) and last is not None
               and generation > last + 1)
        baseline = not facts.has_facts()
        if baseline or gap:
            # Control did not watch this ticket, or not the whole time
            # (the flag was off for a while): what it reads now is a
            # baseline, taken only where it is stricter. Whole-log pull
            # requests only when it has no facts at all.
            position = intent.get('pos')
            obs = self._baseline_obs(intent, baseline)
            position = position if isinstance(position, str) else None
            self._observe(tid, obs, 'baseline', generation, position,
                          candidates=True)
            self._observe_branch(tid, obs, generation, position, 'baseline')
            self._approval_check(tid, obs, generation, True)
        else:
            position = intent.get('pos')
            position = position if isinstance(position, str) else None
            # A watched ticket: only the pull requests and the branch
            # records are taken at this start (slice 4a); every other fact
            # keeps what fleetd recorded while it watched (D3a).
            whole = intent.get('obs') or {}
            obs = {key: whole[key] for key in ('pr_candidates', 'branch_first',
                                               'branch_last') if key in whole}
            self._observe(tid, obs, 'boundary', generation, position,
                          candidates=True)
            self._observe_branch(tid, obs, generation, position, 'boundary')
            self._approval_check(tid, intent.get('obs') or {}, generation,
                                 False)
        self._verify_prs(tid, generation, position)
        self._plan_directive(tid, generation)

    def _apply_spawn(self, tid, intent):
        position, generation = intent.get('pos'), intent.get('gen')
        if not (isinstance(position, str) and _POSITION.match(position)
                and _int_ok(generation)):
            return
        with self._lock:
            self._running[tid] = True
            self._position[tid] = position
            self._generation[tid] = generation
            self._active.add(tid)
        snap = intent.get('plan')
        if not self._managed:  # managed: written before the fork
            job = Job('spawn', tid, {'late': False},
                      spawn=(position, generation))
            job.plan_known = True
            job.plan_id = (snap.content_id if snap is not None
                           and getattr(snap, 'ok', False) else None)
            self._queue_job(job)
        # The step of a sequence sub-step's position, without parsing the
        # format (phase_dispatch.parse_position is its one parser).
        if _STEP_OF.match(position).group(0) not in BEFORE_GATE:
            plan = Job('plan', tid, {
                'rule': 'plan-changed', 'gen': generation,
                'pos': position, 'check_only': True})
            self._hold_plan(plan, snap)
            self._queue_job(plan)

    def _apply_reap(self, tid, intent):
        position, generation = intent.get('pos'), intent.get('gen')
        with self._lock:
            self._running[tid] = False
            known = self.index.spawns.get(tid, {})
            queued = any(job.kind == 'spawn' and job.tid == tid
                         and job.spawn == (position, generation)
                         for job in self._jobs)
        if (isinstance(position, str) and _POSITION.match(position)
                and _int_ok(generation) and generation > 0
                and (position, generation) not in known and not queued
                and not self._managed):
            # The spawn's own record never got written (a crash between
            # the spawn and the append): written now, marked late (D4).
            # Managed: never, the ticket stops (`spawn_recorded`).
            self._queue_job(Job('spawn', tid, {'late': True},
                                spawn=(position, generation)))
        obs = intent.get('obs') or {}
        verify = (isinstance(position, str) and _POSITION.match(position)
                  and _STEP_OF.match(position).group(0) in VERIFY_STEPS)
        self._observe(tid, obs, 'boundary', generation, position,
                      candidates=verify, bracket=True)
        self._observe_branch(tid, obs, generation, position, 'boundary')
        self._approval_check(tid, intent.get('obs') or {}, generation, False)
        if verify:
            self._verify_prs(tid, generation, position)
        if (isinstance(position, str) and _POSITION.match(position)
                and _STEP_OF.match(position).group(0) == REVIEW_STEP):
            self._plan_reviewed(tid, generation, position,
                                obs.get('reviewed'))
        self._plan_directive(tid, generation)

    def _plan_reviewed(self, tid, generation, position, records):
        """merge-at-reviewed-commit (D7, design E): at the review's reap
        (after the review worker exited) store each record of that worker's
        own bracket as an `unread` fact of its review generation, then plan
        fleetd's read of it. The rule fails closed:

        - Only a later review generation replaces a fact. A reap of the same
          generation keeps what is stored, so a `stale` holds for it.
        - A review whose generation fleetd does not know stores its records
          as `stale`: no provenance, no match.
        - A fact a new review generation has no record of (none of its own,
          an adopted worker, a rewritten log) becomes `stale`.

        Keys are `(repo.lower(), number)`; the name as written is kept. The
        read is counted in the ticket's hourly budget and the per-pass cap;
        for a read the limits leave out, the merge's own live read fills
        the fact in (`reviewed_seen`), never a different record."""
        if not isinstance(records, list):
            return
        review = generation if _int_ok(generation) and generation > 0 \
            else None
        now = self._clock()
        jobs = []
        with self._lock:
            if tid not in self._active:
                return
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            seen = set()
            for item in records:
                if not (isinstance(item, (list, tuple)) and len(item) == 4):
                    continue
                repo, number, commit, base = item
                if not (isinstance(repo, str) and _REVIEWED_REPO.match(repo)
                        and _int_ok(number) and 0 < number < 10 ** 9
                        and isinstance(commit, str) and _SHA40.match(commit)
                        and isinstance(base, str)
                        and _REVIEWED_BASE.match(base)):
                    continue
                pair = reviewed_key(repo, number)
                seen.add(pair)
                entry = facts.reviewed.get(pair)
                if (entry is not None and review is not None
                        and entry.get('review') == review):
                    continue
                state = REVIEWED_UNREAD if review is not None \
                    else REVIEWED_STALE
                stored = {'repo': repo, 'commit': commit, 'base': base,
                          'state': state, 'review': review}
                if entry == stored:
                    continue
                jobs.append(self._store_reviewed_locked(
                    tid, facts, epoch, pair, stored, generation, position))
                if state != REVIEWED_UNREAD or self._pr_read is None:
                    continue
                key = (tid, epoch, ('reviewed',) + pair)
                if key in self._planned:
                    continue
                if self._reads[tid] >= PR_READS_PER_CYCLE:
                    continue
                window = self._read_times.setdefault(tid,
                                                     collections.deque())
                while window and window[0] <= now - 3600:
                    window.popleft()
                if len(window) >= PR_READS_PER_HOUR:
                    continue
                window.append(now)
                self._reads[tid] += 1
                self._planned.add(key)
                self._read_tasks.append({
                    'kind': FACT_REVIEWED, 'tid': tid, 'epoch': epoch,
                    'pair': pair, 'repo': repo, 'commit': commit,
                    'base': base, 'review': review,
                    'generation': generation, 'position': position})
            for pair, entry in list(facts.reviewed.items()):
                # A fact this review has no record of: not this review's.
                if pair in seen or entry.get('state') == REVIEWED_STALE:
                    continue
                if review is not None and entry.get('review') == review:
                    continue
                jobs.append(self._store_reviewed_locked(
                    tid, facts, epoch, pair,
                    dict(entry, state=REVIEWED_STALE, review=review),
                    generation, position))
        for job in jobs:
            self._queue_job(job)
        if jobs:
            self._write_file(tid)

    def _store_reviewed_locked(self, tid, facts, epoch, pair, stored,
                               generation, position):
        """Store one reviewed fact (lock held); its note job."""
        entry = facts.reviewed.get(pair)
        before = ({'number': pair[1], **entry} if entry else None)
        if before is not None:
            before.setdefault('repo', pair[0])
        facts.reviewed.pop(pair, None)
        facts.reviewed[pair] = dict(stored)
        facts.recorded = True
        self.counts['reviewed_' + stored['state']] += 1
        return self._reviewed_job(tid, epoch, pair, stored, before,
                                  generation, position)

    @staticmethod
    def _reviewed_job(tid, epoch, pair, stored, before, generation,
                      position):
        value = {'repo': stored.get('repo') or pair[0], 'number': pair[1],
                 'commit': stored['commit'], 'base': stored['base'],
                 'state': stored['state'], 'review': stored.get('review')}
        gen = generation if _int_ok(generation) else None
        return Job('note', tid, {'topic': TOPIC, 'ext': {
            'ticket': tid, 'fact': FACT_REVIEWED, 'value': value,
            'from': before, 'source': 'boundary', 'generation': gen,
            'position': position if isinstance(position, str)
            and _POSITION.match(position) else None,
            'epoch': epoch}})

    def _approval_check(self, tid, obs, generation, baseline):
        """The approval in the facts, kept in step with the manifest at a
        boundary (D3a, D7):

        - `baseline` (fleetd's first record of the ticket in this epoch, or
          a start after a period it did not watch) and no approval known:
          when the manifest holds an approval at Ready or later that
          today's check accepts (provenance `policy` where fleetd's rule
          over its facts gives `policy`, or `human`), one
          `approval-baseline` note, and the facts carry it
          (`CONTROL_APPROVAL` `policy` or `human-observed`, with the plan's
          `plan-v1` id). It counts as today's manifest check, no more;
          `gate-check.sh --mode implement` still checks a person's plan
          binding itself.
        - an approval that the manifest no longer holds (implement-complete,
          re-claim and reject clear it; an unreadable manifest counts as
          cleared): the facts say `none`, so a policy approval later
          written into the manifest alone is refused at implement (T52).

        Managed: nothing. The manifest approves nothing there.
        """
        if self._managed:
            return
        try:
            manifest = self._manifest(tid)
        except Exception:  # noqa: BLE001
            manifest = None
        standing = (isinstance(manifest, dict)
                    and manifest.get('approved') is True
                    and manifest.get('stage') in APPROVAL_STAGES)
        prov = manifest.get('approval_provenance') if standing else None
        with self._lock:
            facts = self.index.ticket(tid)
            known = facts.approval
            shown = (known is not None and known[0] != NONE) or (
                known is None and facts.policy_plan is not None)
            cleared = None
            if not standing and shown:
                cleared = self._clear_approval_locked(
                    tid, facts, CLEAR_MANIFEST, generation)
        if not standing:
            if cleared is not None:
                self._queue_job(cleared)
            return
        with self._lock:
            facts = self.index.ticket(tid)
            known = facts.approval
            if not baseline or known is not None or prov not in (POLICY,
                                                                 HUMAN):
                return
            if prov == POLICY:
                _mode, _cls, need = self._need_of(facts, obs)
                if need != POLICY:
                    return
            epoch = facts.epoch
        plan = self._plan_snapshot(tid)
        content = getattr(plan, 'content_id', None) if getattr(
            plan, 'ok', False) else None
        with self._lock:
            facts = self.index.ticket(tid)
            if facts.epoch != epoch or facts.approval is not None:
                return
            facts.approval = (POLICY if prov == POLICY else HUMAN_OBSERVED,
                              content)
        self._queue_job(Job('note', tid, {
            'topic': TOPIC_APPROVAL_BASELINE,
            'ext': {'ticket': tid, 'provenance': prov, 'plan_id': content,
                    'generation': generation if _int_ok(generation)
                    else None, 'epoch': epoch}}))

    def _apply_gate(self, tid, intent):
        generation, position = intent.get('gen'), intent.get('pos')
        obs = intent.get('obs') or {}
        with self._lock:
            # Class and questions are recorded from the first entry gate on
            # (after a class reset, the class again as first sight).
            facts = self.index.ticket(tid)
            marked = not (facts.class_gate_seen and facts.questions_gate_seen)
            facts.class_gate_seen = True
            facts.questions_gate_seen = True
            # As `_gate_now` judged this gate, before its own observation.
            unreleased = facts.open_unreleased() > 0
        self._observe(tid, obs, 'boundary', generation, position,
                      at_gate=True, marked=marked)
        if intent.get('exit') != 0 or self._managed:
            return  # managed: the judge decides and records
        rule = intent.get('rule')
        if rule not in ('entry-gate', 'reapprove-gate'):
            return
        with self._lock:
            facts = self.index.ticket(tid)
            mode, cls = facts.mode, facts.cls
        # The open count is today's (the tolerant count of notes.md): the
        # release of a question key lands in slice 4, and until then a key
        # never leaves `open`.
        need = approval_need(cls, mode, open_human_for_need(
            cls, mode, obs.get('open_count')))
        plan = intent.get('plan')
        content = getattr(plan, 'content_id', None) if getattr(
            plan, 'ok', False) else None
        if need == POLICY:
            if unreleased:
                # `_gate_now` answered `mismatch` (an open key no person
                # released holds in every mode): no policy approval here
                # either, in the facts or in the ledger.
                return
            with self._lock:
                facts.approval = (POLICY, content)
            job = Job('plan', tid, {
                'rule': rule, 'gen': generation, 'pos': position,
                'check_only': False})
            self._hold_plan(job, plan)
            self._queue_job(job)
            return
        manifest = None
        try:
            manifest = self._manifest(tid)
        except Exception:  # noqa: BLE001
            manifest = None
        if (isinstance(manifest, dict) and not unreleased
                and manifest.get('approval_provenance') == HUMAN
                and manifest.get('approved') is True):
            # Never for a gate `_gate_now` answered `mismatch` for an open
            # key: a manifest approval does not pass it, so none is
            # observed. Otherwise:
            # The gate accepted a person's manifest approval (D5): `human`
            # when the ledger holds the person's terminal decision for this
            # plan, else an `approval-observed` note and `human-observed`.
            with self._lock:
                facts = self.index.ticket(tid)
                if facts.approval is None or facts.approval[0] != HUMAN:
                    facts.approval = (HUMAN_OBSERVED, content)
            job = Job('human', tid, {'rule': rule, 'gen': generation,
                                     'epoch': facts.epoch})
            self._hold_plan(job, plan)
            self._queue_job(job)
            return
        if (isinstance(manifest, dict)
                and manifest.get('approval_provenance') == POLICY
                and manifest.get('approved') is True):
            # The bash gate passed on a policy approval where fleetd's own
            # rule over its facts needs a person. The note records it; the
            # supervisor holds the ticket through the gate hold (slice 3,
            # from `gate`'s synchronous answer `mismatch`).
            with self._lock:
                cleared = self._clear_approval_locked(
                    tid, self.index.ticket(tid), CLEAR_MISMATCH, generation)
            if cleared is not None:
                self._queue_job(cleared)
            self.counts['rule_mismatch'] += 1
            self._queue_job(Job('note', tid, {
                'topic': TOPIC_RULE_MISMATCH,
                'ext': {'ticket': tid, 'rule': rule, 'bash': POLICY,
                        'fleetd': HUMAN, 'mode': mode or None,
                        'class': cls or None, 'generation': generation}}))
            plan = intent.get('plan')
            told = (tid, rule, getattr(plan, 'content_id', None))
            with self._lock:
                if told not in self._noticed:
                    self._noticed.add(told)
                    self._notices.append((tid, (
                        f'control facts: rule mismatch at the {rule} for '
                        f'{tid}: the gate passed on a policy approval, '
                        f'fleetd\'s rule over its own facts (mode '
                        f'{mode or "-"}, class {cls or "-"}) needs a '
                        'person. The ticket is held for a person: '
                        + (f'open {tid} in the dashboard, then Decisions.'
                           if self._managed else
                           f'run approve.sh {tid} in your own terminal.'))))

    def _apply_terminal(self, tid, intent):
        generation = intent.get('gen')
        outcome = intent.get('outcome')
        if not _int_ok(generation) or outcome not in ('done', 'stopped'):
            return
        with self._lock:
            facts = self.index.ticket(tid)
            if outcome == OUTCOME_DONE:
                # Only `done` ends the epoch (D3a). A failure or a
                # gate-stop keeps the facts as strict as they are.
                facts.terminal_gen = generation
                facts.done_at = time.strftime(
                    '%Y-%m-%dT%H:%M:%SZ', time.gmtime(self._clock()))
            else:
                facts.stopped_gen = generation
            epoch = facts.epoch
            self._running[tid] = False
            self._active.discard(tid)
            self._rev.pop(tid, None)
        self._queue_job(Job('note', tid, {
            'topic': TOPIC_TERMINAL,
            'ext': {'ticket': tid, 'generation': generation,
                    'epoch': epoch, 'outcome': outcome}}))
        self._remove_file(tid)

    def _observe(self, tid, obs, source, generation, position,
                 first_mode=False, candidates=False, bracket=False,
                 at_gate=False, marked=False):
        """Apply one observation: every rule only tightens. Queues one
        note per changed fact.

        Pull requests (slice 4a): `obs['prs']` first, marked `bracket` when
        they came from the reaped worker's own STEP_4_5/PR_ITERATE bracket
        (`bracket`), then, with `candidates` (a point where fleetd reads
        pull requests on GitHub: start, dispatch, the reap of a
        VERIFY_STEPS bracket), the whole log's `pr_candidates`. Seen is not
        trusted: only a verified pair is `CONTROL_PRS`. Past PR_SEEN_LIMIT
        pairs a candidate is counted, never read; a bracket pair has
        PR_BRACKET_RESERVE more room. The first time the limit is reached in
        an epoch, one log line and one notice."""
        over_new = False
        fresh = set()
        with self._lock:
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            notes = []
            if (isinstance(position, str) and _POSITION.match(position)
                    and _STEP_OF.match(position).group(0) not in PRE_GATE):
                # A boundary past the entry gate (an adopted ticket fleetd
                # never saw at its gate).
                marked = marked or not (facts.class_gate_seen
                                        and facts.questions_gate_seen)
                facts.class_gate_seen = True
                facts.questions_gate_seen = True
            gated = facts.class_gate_seen
            gated_q = facts.questions_gate_seen
            mode = obs.get('mode')
            if mode in MODES:
                new = stricter_mode(facts.mode, mode)
                if new != facts.mode:
                    src = ('first-sight' if first_mode and not facts.mode
                           else source)
                    notes.append((FACT_MODE, new, facts.mode or None, src))
                    facts.mode = new
            cls = obs.get('class') if gated else None
            if facts.cls_reset and not at_gate:
                # After a class reset the class is taken at the next entry
                # gate only (D3a; review of #1002, S1), never at another
                # boundary past it.
                cls = None
            if cls in CLASSES:
                # After a class reset the next class is set as it is (D3a,
                # F18e); otherwise only stricter.
                new = (cls if facts.cls_reset
                       else stricter_class(facts.cls, cls))
                facts.cls_reset = False
                if new != facts.cls:
                    src = ('first-sight' if not facts.cls
                           and source == 'boundary' else source)
                    notes.append((FACT_CLASS, new, facts.cls or None, src))
                    facts.cls = new
            bullets = obs.get('questions') if gated_q else None
            if obs.get('asked'):
                # A worker's hold block (managed) asks at any step.
                bullets = (bullets or []) + obs['asked']
            if isinstance(bullets, list):
                clean = [(s, t) for s, t in (tuple(b) for b in bullets
                                             if isinstance(b, (list, tuple))
                                             and len(b) == 2)
                         if s in (OPEN, ANSWERED) and isinstance(t, str)]
                changes, present = match_questions(
                    facts.questions, clean, exact=self._managed)
                # Open keys no bullet matched (the bullet was deleted or
                # reworded past matching): still open, counted on health.
                facts.question_unmatched = sum(
                    1 for key, entry in facts.questions.items()
                    if entry['state'] == OPEN and key not in present
                    and all(c[0] != key for c in changes))
                for key, text, state, new_key in changes:
                    before = facts.questions.get(key)
                    facts.questions[key] = {'text': text, 'state': state}
                    notes.append((FACT_QUESTIONS,
                                  {'key': key, 'text': text, 'state': state},
                                  None if new_key or before is None else
                                  {'key': key, 'text': before['text'],
                                   'state': before['state']},
                                  'first-sight' if new_key
                                  and source == 'boundary' else source))
            labels = obs.get('outcomes')
            if isinstance(labels, list):
                added = [label for label in labels
                         if isinstance(label, str) and _LABEL.match(label)
                         and label not in facts.outcomes]
                if added and len(facts.outcomes) < OUTCOME_LIMIT:
                    before = list(facts.outcomes) or None
                    facts.outcomes.extend(
                        added[:OUTCOME_LIMIT - len(facts.outcomes)])
                    notes.append((FACT_OUTCOME, list(facts.outcomes), before,
                                  source))
            groups = []
            if isinstance(obs.get('prs'), list):
                groups.append((obs['prs'], bracket))
            if candidates and isinstance(obs.get('pr_candidates'), list):
                groups.append((obs['pr_candidates'], False))
            for group, in_bracket in groups:
                limit = PR_SEEN_LIMIT + (PR_BRACKET_RESERVE if in_bracket
                                         else 0)
                for pair in group:
                    if not (isinstance(pair, (list, tuple))
                            and len(pair) == 2):
                        continue
                    repo, number = pair
                    value = {'repo': repo, 'number': number}
                    if not _value_ok(FACT_PRS, value):
                        continue
                    key = (repo, number)
                    if key in facts.prs_seen:
                        if in_bracket and key not in facts.prs_bracket:
                            # Seen as a candidate, now in a bracket of
                            # this epoch: it may verify when merged.
                            facts.prs_bracket.add(key)
                            fresh.add(key)
                            if facts.pr_settled.get(key) == PR_NOT_OPEN:
                                del facts.pr_settled[key]
                            notes.append((FACT_PRS, value, None, source,
                                          True))
                        continue
                    if len(facts.prs_seen) >= limit:
                        # A flood of planted lines: counted once per
                        # distinct pair, never read.
                        if (key not in facts.prs_over_keys
                                and len(facts.prs_over_keys) < 100):
                            facts.prs_over_keys.add(key)
                            facts.prs_seen_over += 1
                        if not facts.prs_over_told:
                            facts.prs_over_told = True
                            over_new = True
                        continue
                    facts.prs_seen.append(key)
                    fresh.add(key)
                    if in_bracket:
                        facts.prs_bracket.add(key)
                    notes.append((FACT_PRS, value, None, source,
                                  in_bracket))
            if notes:
                facts.recorded = True
            # The pairs new to the seen or the bracket set at this
            # boundary: the only reads the hourly budget does not count
            # (`_verify_prs`).
            self._fresh[tid] = fresh
        if marked and not any(note[0] == FACT_CLASS for note in notes):
            # A first-gate mark was set here and no `class` fact records it
            # (F18e): the `gate-seen` note keeps it across a restart.
            self._queue_job(Job('note', tid, {
                'topic': TOPIC_GATE_SEEN,
                'ext': {'ticket': tid, 'epoch': epoch,
                        'generation': generation if _int_ok(generation)
                        else None,
                        'position': position if isinstance(position, str)
                        and _POSITION.match(position) else ''}}))
        for note in notes:
            fact, value, before, src = note[:4]
            ext = {'ticket': tid, 'fact': fact, 'value': value,
                   'from': before, 'source': src,
                   'generation': generation if _int_ok(generation)
                   else None,
                   'position': position if isinstance(position, str)
                   and _POSITION.match(position) else None,
                   'epoch': epoch}
            if len(note) > 4 and note[4]:
                ext['bracket'] = True
            self._queue_job(Job('note', tid, {'topic': TOPIC, 'ext': ext}))
        if over_new:
            text = (f'control facts: {tid} has more than {PR_SEEN_LIMIT} '
                    'pull-request candidates in this run; the rest are '
                    'counted, never read on GitHub. Nothing is held.')
            self._log(text)
            with self._lock:
                self._notices.append((tid, text))

    def _observe_branch(self, tid, obs, generation, position, source,
                        previous=None):
        """The `branch` fact and the `branch-changed` notes (slice 4a, D3).

        The epoch's first branch record stands: for the first epoch (and a
        baseline of it) the first `META|branch-context` line; for a later
        epoch the preamble's output at its first dispatch (else the last
        line). "The preamble's output" is what `ticket-preamble.sh`
        rehydrates: the log's last `META|branch-context` line, read at the
        dispatch. A later record that differs (the last line, the
        preamble's output) is kept in a `branch-changed` note (at most
        BRANCH_CHANGED_LIMIT per epoch) and changes nothing else. The first
        such note of a ticket sends one notice, once it is appended.

        At an epoch roll (`previous`, the earlier epoch's `branch` fact): a
        new epoch's record that differs from it is a `branch-changed` note
        with both records, and a notice even when the ticket had one
        already."""
        first = _branch_ok(obs.get('branch_first'))
        last = _branch_ok(obs.get('branch_last'))
        pre = _branch_ok(obs.get('branch_preamble'))
        jobs = []
        with self._lock:
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            ext_common = {'ticket': tid, 'epoch': epoch,
                          'generation': generation if _int_ok(generation)
                          else None}
            where = (position if isinstance(position, str)
                     and _POSITION.match(position) else None)
            if facts.branch is None:
                pick = (pre or last) if epoch > 0 else (first or pre)
                if pick is not None:
                    # environment-branches: the `ext` of the line picked.
                    if pick is pre:
                        pick_ext = _branch_ext_ok(
                            obs.get('branch_preamble_ext'))
                    elif pick is last:
                        pick_ext = _branch_ext_ok(obs.get('branch_last_ext'))
                    else:
                        pick_ext = _branch_ext_ok(
                            obs.get('branch_first_ext'))
                    facts.branch = dict(pick)
                    facts.branch_ext = pick_ext
                    facts.recorded = True
                    note = {
                        **ext_common, 'fact': FACT_BRANCH,
                        'value': dict(pick), 'from': None,
                        'source': ('baseline' if source == 'baseline'
                                   else 'first-sight'),
                        'position': where}
                    if pick_ext is not None:
                        note['branch_ext'] = dict(pick_ext)
                    jobs.append(Job('note', tid, {'topic': TOPIC,
                                                  'ext': note}))
                    rolled = _branch_ok(previous)
                    if rolled is not None and rolled != facts.branch:
                        job = Job('note', tid, {
                            'topic': TOPIC_BRANCH_CHANGED,
                            'ext': {**ext_common, 'record': dict(pick),
                                    'previous': rolled}})
                        job.notice = (
                            f'control facts: {tid} runs again on another '
                            f'branch ({rolled["ticket"]} into '
                            f'{rolled["base"] or "-"} last run, now '
                            f'{pick["ticket"]} into {pick["base"] or "-"}).'
                            ' The new branch stands for this run. Nothing '
                            'is held.')
                        job.notice_force = True
                        jobs.append(job)
            if facts.branch is not None:
                for later in (last, pre):
                    if later is None or not keep_branch_changed(facts, later):
                        continue
                    ext = {**ext_common, 'record': dict(later)}
                    if where is not None:
                        ext['position'] = where
                    job = Job('note', tid, {
                        'topic': TOPIC_BRANCH_CHANGED, 'ext': ext})
                    jobs.append(job)
                    if tid not in self.index.branch_told:
                        # Sent when the note is appended (`_append_note`).
                        job.notice = (
                            f'control facts: the branch of {tid} changed '
                            f'within this run (first {facts.branch["ticket"]}'
                            f' into {facts.branch["base"] or "-"}, now '
                            f'{later["ticket"]} into '
                            f'{later["base"] or "-"}). fleetd keeps the first '
                            'branch for the run, so a pull request of the '
                            'new branch is not verified against it; once '
                            'merges read the verified set, its merge waits '
                            'for a person. Nothing is held.')
        for job in jobs:
            self._queue_job(job)

    def _verify_prs(self, tid, generation, position, retry_only=False):
        """Plan the reads of the ticket's seen, unsettled pull requests on
        GitHub (slice 4a, D3 "Verification"). Nothing is read here: the
        reads are collected and run by `drain_once` after the pass's
        appends, outside the drain lock (`_do_reads`). Limits per ticket:
        PR_READS_PER_CYCLE reads per drain pass (a pair left over is read
        at the next pass; this epoch's bracket pairs go first) and
        PR_READS_PER_HOUR in any rolling hour. The one exemption: a pair
        new to the seen set or the bracket set at this boundary (the
        `_observe` just before) is read at that boundary even when the
        budget is spent (still within the per-pass cap). Each pair is new
        at most twice per epoch (seen, then bracket) and the seen set is
        capped, so the exempt reads have a fixed ceiling; every other read,
        a dispatch's or a reap's included, counts. A
        failed read backs off PR_BACKOFF_FIRST seconds, doubling up to
        PR_BACKOFF_MAX. `retry_only` plans only pairs that are due again (a
        back-off ended, or a limit left them over). Never raises."""
        if self._pr_read is None:
            return
        now = self._clock()
        with self._lock:
            if tid not in self._active:
                return
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            branch = dict(facts.branch) if facts.branch else None
            bext = dict(facts.branch_ext) if facts.branch_ext else None
            changed = [dict(r) for r in facts.branch_changed]
            bracket = set(facts.prs_bracket)
            fresh = (set() if retry_only
                     else set(self._fresh.pop(tid, set())))
            todo = [pair for pair in facts.prs_seen
                    if pair not in facts.prs_verified
                    and pair not in facts.pr_settled]
        # This epoch's bracket pairs first, so whole-log candidates never
        # crowd them out of a pass.
        todo.sort(key=lambda pair: pair not in bracket)
        for pair in todo:
            key = (tid, epoch, pair)
            if key in self._planned:
                continue
            due = self._backoff.get(key)
            if retry_only and due is None and key not in self._deferred:
                continue
            if due is not None and due[0] > now:
                continue
            if branch is None:
                # Nothing to verify against: stays seen, read again at the
                # next boundary that brings a branch record.
                if not retry_only:
                    self.counts['pr_unverified'] += 1
                self._backoff.pop(key, None)
                self._deferred.discard(key)
                continue
            if self._reads[tid] >= PR_READS_PER_CYCLE:
                self._deferred.add(key)
                self.counts['pr_reads_deferred'] += 1
                continue
            window = self._read_times.setdefault(tid, collections.deque())
            while window and window[0] <= now - 3600:
                window.popleft()
            if pair not in fresh and len(window) >= PR_READS_PER_HOUR:
                # The hourly budget is spent: left over for a later pass,
                # counted once until the ticket reads again.
                self._deferred.add(key)
                if tid not in self._budget_told:
                    self._budget_told.add(tid)
                    self.counts['pr_budget_spent'] += 1
                continue
            self._budget_told.discard(tid)
            window.append(now)
            self._reads[tid] += 1
            self._deferred.discard(key)
            self._planned.add(key)
            self._read_tasks.append({
                'tid': tid, 'epoch': epoch, 'pair': pair, 'due': due,
                'branch': branch, 'changed': changed, 'branch_ext': bext,
                'bracket': pair in bracket, 'generation': generation,
                'position': position})

    def _do_reads(self, tasks, deadline=None):
        """Run the planned reads, with no lock held, within
        PR_PASS_BUDGET_SECS for the whole pass, the directive fetches
        included (`deadline`, shared with `_do_fetches`; each read's
        timeout is the smaller of PR_READ_TIMEOUT and the time left). A
        read that does not fit, or that `stop` overtakes, is left for the
        next pass (None). Returns [(task, VerifyResult or None)]."""
        if deadline is None:
            deadline = self._monotonic() + PR_PASS_BUDGET_SECS
        results = []
        for task in tasks:
            left = deadline - self._monotonic()
            if self._stop.is_set() or left < 1:
                results.append((task, None))
                continue
            repo, number = task['pair']
            if task.get('kind') == FACT_REVIEWED:
                try:
                    found = self._pr_read(repo, number, max(1, min(
                        PR_READ_TIMEOUT, int(left))))
                except Exception:  # noqa: BLE001 - a read never stops it
                    found = None
                results.append((task, ('read', found)))
                continue
            try:
                result = verify_pr(repo, number, task['branch'],
                                   task['changed'], read=self._pr_read,
                                   timeout=max(1, min(PR_READ_TIMEOUT,
                                                      int(left))),
                                   in_bracket=task['bracket'],
                                   ext=task.get('branch_ext'))
            except Exception:  # noqa: BLE001 - verify_pr never raises
                result = VerifyResult(PR_UNVERIFIED, '', '')
            results.append((task, result))
        return results

    def _apply_reads(self, results):
        """Record what the reads found (drain lock held): a back-off for a
        failed read (at most PR_BACKOFF_PAIRS pairs per ticket; more are
        counted and read again at the next boundary), a settled pair
        otherwise. A read left over goes to the next pass."""
        now = self._clock()
        for task, result in results:
            tid = task['tid']
            if task.get('kind') == FACT_REVIEWED:
                # merge-at-reviewed-commit (D7). A read left over or failed
                # is the merge's own live read (`reviewed_seen`).
                self._planned.discard((tid, task['epoch'],
                                       ('reviewed',) + task['pair']))
                if result is not None:
                    self.counts['pr_reads'] += 1
                    self._settle_reviewed(
                        tid, task['epoch'], task['pair'], task['commit'],
                        task['base'], result[1], task['generation'],
                        task['position'], review=task.get('review'))
                continue
            key = (tid, task['epoch'], task['pair'])
            self._planned.discard(key)
            if result is None:
                self._deferred.add(key)
                self.counts['pr_reads_deferred'] += 1
                continue
            self.counts['pr_reads'] += 1
            if result.code == PR_UNVERIFIED:
                self.counts['pr_unverified'] += 1
                due = task['due']
                if due is None and key not in self._backoff and sum(
                        1 for k in self._backoff
                        if k[0] == tid) >= PR_BACKOFF_PAIRS:
                    self.counts['pr_backoff_over'] += 1
                    continue
                delay = (PR_BACKOFF_FIRST if due is None
                         else min(due[1] * 2, PR_BACKOFF_MAX))
                self._backoff[key] = (now + delay, delay)
                continue
            self._backoff.pop(key, None)
            if not self._settle_pr(tid, task['epoch'], task['pair'], result,
                                   task['generation'], task['position']):
                # Dropped (the pair became a bracket pair after the read was
                # planned): read again at the next pass.
                self._deferred.add(key)

    def _settle_pr(self, tid, epoch, pair, result, generation, position,
                   inactive_ok=False):
        """Record what a read found: a `verified` pull-request note, or a
        `pr-check` note for a pair that stays out for the epoch. Returns
        False only for a `PR_NOT_OPEN` result dropped because the pair is a
        bracket pair by now (a read planned before a bracket of the same
        pass recorded it): the pair stays unsettled, as `apply_pr_check`
        would rebuild it, and a later read decides. `inactive_ok` (slice 5,
        the merge-poll sweep) records for a ticket that has no facts file
        any more, and writes none. Returns SETTLE_DROPPED, recording
        nothing, when the ticket is not active (without `inactive_ok`) or
        its epoch changed during the read: the result is of no use then
        (S8)."""
        with self._lock:
            active = tid in self._active
            if not active and not inactive_ok:
                return SETTLE_DROPPED
            facts = self.index.ticket(tid)
            if facts.epoch != epoch:
                return SETTLE_DROPPED
            if result.code == PR_NOT_OPEN and pair in facts.prs_bracket:
                return False
            gen = generation if _int_ok(generation) else None
            if result.code == PR_VERIFIED:
                if pair in facts.prs_verified:
                    return True
                if pair not in facts.prs_seen:
                    # A pair first named at a merge entry point (slice 5):
                    # the rebuild of its verified note adds it to both.
                    facts.prs_seen.append(pair)
                facts.prs_verified.append(pair)
                facts.recorded = True
                job = Job('note', tid, {'topic': TOPIC, 'ext': {
                    'ticket': tid, 'fact': FACT_PRS,
                    'value': {'repo': pair[0], 'number': pair[1]},
                    'from': None, 'source': SOURCE_VERIFIED,
                    'generation': gen,
                    'position': position if isinstance(position, str)
                    and _POSITION.match(position) else None,
                    'epoch': epoch, 'pr_state': result.state}})
            else:
                if pair in facts.pr_settled:
                    return True
                facts.pr_settled[pair] = result.code
                if result.code == PR_UNKNOWN:
                    # Slice 4c-C: the control hold's pause and notice.
                    self._pr_contradictions_add(
                        tid, pair, result.head, epoch, gen, position)
                self.counts[{PR_UNKNOWN: 'pr_unknown',
                             PR_BRANCH_CHANGED: 'pr_branch_changed',
                             PR_INTEGRATION: 'pr_integration',
                             PR_NOT_OPEN: 'pr_not_open'}[
                                 result.code]] += 1
                job = Job('note', tid, {'topic': TOPIC_PR_CHECK, 'ext': {
                    'ticket': tid, 'epoch': epoch, 'generation': gen,
                    'repo': pair[0], 'number': pair[1],
                    'code': result.code, 'head': _ref_word(result.head),
                    'base': _ref_word(result.base)}})
        self._queue_job(job)
        if active:
            self._write_file(tid)
        return True

    def _pr_contradictions_add(self, tid, pair, head, epoch, generation,
                               position):
        """`pr_contradiction` with the lock held (`_settle_pr`)."""
        if len(self._pr_contradictions) >= PR_CONTRADICTIONS_MAX:
            self.counts['pr_contradictions_over'] += 1
            return
        self._pr_contradictions.append({
            'tid': tid, 'repo': pair[0], 'number': pair[1],
            'head': str(head or ''), 'epoch': epoch,
            'generation': generation,
            'step': position if isinstance(position, str)
            and _POSITION.match(position) else ''})

    def _verify_due(self):
        """Each drain pass: read again the pairs whose back-off ended or
        that the per-pass cap left over, for active tickets. Entries of a
        ticket that is no longer active are dropped."""
        if self._pr_read is None:
            return
        with self._lock:
            active = set(self._active)
            epochs = {tid: facts.epoch
                      for tid, facts in self.index.tickets.items()}
        keys = set(self._backoff) | self._deferred
        for key in [k for k in keys if k[0] not in active
                    or epochs.get(k[0]) != k[1]]:
            self._backoff.pop(key, None)
            self._deferred.discard(key)
        for tid in sorted({k[0] for k in set(self._backoff)
                           | self._deferred}):
            try:
                self._verify_prs(tid, self._generation.get(tid), None,
                                 retry_only=True)
            except Exception as exc:  # noqa: BLE001
                self._log(f'pull-request read for {tid} failed '
                          f'({type(exc).__name__}: {exc})')

    # ── slice 6a: the directive (D8) ──

    def _directive_key(self, tid, facts):
        link = facts.directive if facts is not None else None
        return ('epic', link['epic']) if isinstance(link, dict) else (
            'ticket', tid)

    def _plan_directive(self, tid, generation, force=False):
        """Plan a fetch of the ticket's parent epic and its directive
        (run by `drain_once` after the pass's appends, outside the drain
        lock): always with `force` (a first dispatch), otherwise only when
        the last check of the ticket's epic and of the ticket itself are
        both older than FLEET_DIRECTIVE_CHECK_SECS (a re-parented ticket
        stamps only its own key, review 6a round 2). One fetch per ticket
        per pass. A forced fetch the pass's budget drops is put back with
        `force` kept (review 6A-7). Never raises."""
        if self._directive_read is None:
            return
        now = self._clock()
        with self._lock:
            if tid not in self._active or tid in self._directive_planned:
                return
            facts = self.index.ticket(tid)
            epoch = facts.epoch
            last = [self._directive_last.get(key) for key in {
                ('ticket', tid), self._directive_key(tid, facts)}]
            last = max((t for t in last if t is not None), default=None)
            if (not force and last is not None
                    and now - last < self._directive_secs):
                return
            self._directive_planned.add(tid)
        self._directive_tasks.append({'tid': tid, 'epoch': epoch,
                                      'generation': generation,
                                      'force': bool(force)})

    def _do_fetches(self, tasks, deadline=None):
        """Run the planned directive fetches, no lock held, within what is
        left of the pass's PR_PASS_BUDGET_SECS after the pull-request reads
        (`deadline`, shared with `_do_reads`). A fetch that does not fit, or
        that `stop` overtakes, is dropped (None): the next boundary plans it
        again, since nothing was recorded as checked."""
        if deadline is None:
            deadline = self._monotonic() + PR_PASS_BUDGET_SECS
        out = []
        for task in tasks:
            left = deadline - self._monotonic()
            if self._stop.is_set() or left < 1:
                out.append((task, None))
                continue
            try:
                parsed = self._directive_read(
                    task['tid'], max(1, min(DIRECTIVE_TIMEOUT, int(left))))
            except Exception:  # noqa: BLE001 - a fetch never stops a pass
                parsed = {'state': FETCH_FAILED, 'epic': ''}
            out.append((task, parsed if parsed is not None
                        else {'state': FETCH_FAILED, 'epic': ''}))
        return out

    def _apply_fetches(self, fetched):
        for task, parsed in fetched:
            with self._lock:
                self._directive_planned.discard(task['tid'])
            if parsed is None:
                with self._lock:
                    self.counts['directive_fetches_dropped'] += 1
                    if task.get('refetch'):
                        # The hold's periodic fetch is planned again at the
                        # next view, not after a whole interval.
                        self._directive_refetch_at.pop(task['refetch'], None)
                    if (task.get('force') or task.get('precheck')) and (
                            not self._stop.is_set()):
                        # Review 6A-7: a dropped first-sight (forced) or
                        # dispatch fetch is put back as it was, so its
                        # window does not wait for the next boundary.
                        self._directive_planned.add(task['tid'])
                        self._directive_tasks.append(task)
                        self.counts['directive_fetches_put_back'] += 1
                continue
            try:
                self._record_directive(task, parsed)
            except Exception as exc:  # noqa: BLE001
                self._log(f"directive of {task['tid']} not recorded "
                          f'({type(exc).__name__}: {exc})')

    def _record_directive(self, task, parsed):
        """Record what one fetch found (slice 6a, slice 6b-B1):

        - `failed`: nothing recorded; with no epic known yet the ticket's
          CONTROL_DIRECTIVE_STATE is `unverified` (today's values are used).
        - `malformed`: no stop, no hold (owner decision 2, plan-6b 3.3);
          the recorded fields stand. After a recorded directive, one
          `directive-malformed` note and one notice per epic and fetched
          version (`fetch_hash`); with none recorded, `unverified` as for
          `failed`.
        - `no-parent`: nothing recorded; a linked ticket that lost its
          parent is a parent change (below, `to_epic` '').
        - `ok` / `absent`: the epic's first good fetch is compared with
          the epic manifest on the control side (decision 3.2): equal or
          stricter is effective at once; looser makes the manifest
          effective (`directive-effective`, `how: manifest`) and the fetch
          pending (a change episode). A 6a-era epic (no effective record)
          is compared the same way at its next good fetch. A later fetch
          whose hashed fields differ from the epic's latest record is a
          `changed` note and is classified against the effective record
          (decision 3.1): a tightening is effective at once
          (`directive-effective`, `how: tightened`), a put-back ends the
          episode, a loosening opens one (and queues its
          `directive-change` request, decision 3.9); the hold itself is the
          supervisor's level-triggered step. The ticket's own `directive`
          fact names its epic, once per epoch.
        - a fetch that names another epic than the ticket's link (the
          ticket was re-parented), or none: nothing recorded for the new
          epic (no `epic-directive` note, no link, no facts-file change);
          the ticket keeps its old epic's link and values (design revision
          13, owner decision 3). A `directive-parent-changed` note each
          time the parent fleetd knows changes (round R2), one notice per
          ticket and move; logged once per ticket and epoch; the old
          epic's check time is not stamped.

        A task with `precheck` (a queued ticket not active yet,
        `directive_precheck`) records what it learns of the epic and keeps
        the answer for the queue pass; it links nothing. When the ticket's
        facts hold a link (a held ticket waiting on a put-off job), it
        writes the parent notes a boundary's fetch would (whole-PR review
        of #1014, N1). Every handled task stamps `_directive_tid_fetched`
        (PR-S1).

        Returns the ticket's CONTROL_DIRECTIVE_STATE after it, or None
        when the result was of no use (ticket inactive, epoch changed, a
        precheck)."""
        tid, epoch = task['tid'], task['epoch']
        precheck = bool(task.get('precheck'))
        if not self._loaded_once:
            # B1-M3: never judged before the ledger's first read.
            return None
        gen = task['generation'] if _int_ok(task['generation']) else None
        state = parsed.get('state') if isinstance(parsed, dict) else None
        if state not in FETCH_STATES:
            parsed, state = {'state': FETCH_FAILED, 'epic': ''}, FETCH_FAILED
        now = self._clock()
        jobs = []
        with self._lock:
            self.counts['directive_fetches'] += 1
            # PR-S1: every handled fetch of the ticket, whatever it found.
            self._directive_tid_fetched[tid] = now
            # N1 (whole-PR review of #1014): a precheck (a dispatch fetch,
            # or the hold's refetch of a ticket that is not active) of a
            # ticket whose facts hold a link records a parent change as a
            # boundary's fetch does, so the live parent and the rebuild's
            # (`apply_directive_parent`) agree. It links nothing.
            pfacts = None
            if precheck:
                facts = None
                known = self.index.tickets.get(tid)
                if known is not None and isinstance(known.directive, dict):
                    pfacts = known
            else:
                if tid not in self._active:
                    return None
                facts = self.index.ticket(tid)
                if facts.epoch != epoch:
                    return None
            fetched_epic = parsed.get('epic') or ''
            link = facts.directive if facts is not None else None
            link_epic = link.get('epic') if isinstance(link, dict) else None
            before = self._directive_values_of_locked(
                {fetched_epic, link_epic}, tid if facts is not None else None)
            if state == FETCH_FAILED:
                self.counts['directive_failed'] += 1
                if facts is not None:
                    if facts.directive is None:
                        facts.directive_failed = True
                    # A failed fetch is tried again after the same interval.
                    self._directive_last[('ticket', tid)] = now
                    self._directive_last[self._directive_key(tid, facts)] = now
            elif state == FETCH_NO_PARENT:
                self.counts['directive_no_parent'] += 1
                if facts is not None:
                    facts.directive_failed = False
                    self._directive_last[('ticket', tid)] = now
                    if link_epic is not None:
                        self._parent_changed(tid, facts, '', gen, jobs, now)
                elif pfacts is not None:
                    self._parent_changed(tid, pfacts, '', gen, jobs, now,
                                         running=_precheck_running(pfacts))
            elif link_epic is not None and link_epic != fetched_epic:
                # Re-parented (review 6A-1): the epoch's link stands and the
                # new epic gets no record from this ticket's fetch.
                self._directive_last[('ticket', tid)] = now
                self._parent_changed(tid, facts, fetched_epic, gen, jobs, now)
            elif state == FETCH_MALFORMED:
                # The recorded fields stand; with none, today's values (which
                # gate-stop on it as today: BRANCH_DIRECTIVE_INVALID) and
                # `unverified`, as for a failed fetch.
                self.counts['directive_malformed'] += 1
                if facts is not None:
                    if facts.directive is None:
                        facts.directive_failed = True
                    # The fetch names the link's epic again (round R; a
                    # note when a move stood, round R3).
                    self._parent_back_locked(tid, facts, gen, jobs)
                    self._directive_last[('ticket', tid)] = now
                elif pfacts is not None:
                    self._precheck_parent_locked(tid, pfacts, fetched_epic,
                                                 gen, jobs, now)
                self._directive_last[('epic', fetched_epic)] = now
                self._directive_malformed_locked(
                    tid, gen, fetched_epic, parsed.get('fetch_hash') or '',
                    jobs, now)
            else:
                epic = fetched_epic
                if facts is not None:
                    # The fetch names the link's epic (or the first link
                    # follows): no move stands (round R, R-S1; a note when
                    # one stood, round R3).
                    self._parent_back_locked(tid, facts, gen, jobs)
                elif pfacts is not None:
                    self._precheck_parent_locked(tid, pfacts, epic, gen,
                                                 jobs, now)
                self._directive_last[('epic', epic)] = now
                record = {'present': parsed['present'],
                          'fields': dict(parsed['fields']),
                          'extra': dict(parsed['extra']),
                          'sha256': parsed['sha256']}
                kept = self._directive_epic_locked(tid, gen, epic, record,
                                                   jobs, now)
                if facts is not None:
                    facts.directive_failed = False
                    self._directive_last[('ticket', tid)] = now
                    if not kept:
                        # Past DIRECTIVE_EPICS_LIMIT: not recorded, as a
                        # failed fetch.
                        facts.directive_failed = facts.directive is None
                    elif facts.directive is None:
                        link = {'epic': epic}
                        facts.directive = link
                        jobs.append(Job('note', tid, {'topic': TOPIC, 'ext': {
                            'ticket': tid, 'fact': FACT_DIRECTIVE,
                            'value': link, 'from': None,
                            'source': 'first-sight',
                            'generation': gen, 'position': None,
                            'epoch': epoch}}))
                if precheck and not kept:
                    fetched_epic = ''
            if precheck:
                # The queue pass's answer: the epic named (a malformed
                # block still names its parent), '' for none.
                answer = fetched_epic if state in (
                    FETCH_OK, FETCH_ABSENT, FETCH_MALFORMED) else ''
                prev = self._directive_prechecked.get(tid)
                for held in (self._directive_hold_epic.get(tid),
                             prev['epic'] if prev else ''):
                    # Review of 6b-B1 (B1-M2, SEC-2): while the epic the
                    # ticket was held for (or last named) has a change
                    # waiting, a failed, no-parent, not-kept or other-epic
                    # answer never moves the ticket off it: the tracker's
                    # text cannot end a hold by naming another parent.
                    if (held and held != answer
                            and self.index.directive_pending(held)
                            is not None):
                        answer = held
                        break
                self._directive_prechecked[tid] = {'epic': answer,
                                                   'at': now}
            after = self._directive_values_of_locked(
                {fetched_epic, link_epic}, tid if facts is not None else None)
            result = after[tid]['state'] if tid in after else None
        for job in jobs:
            self._queue_job(job)
        for other in sorted(after):
            if after[other] != before.get(other):
                # D7: the facts file is written after a change only; a
                # tightening or a manifest-effective record changes every
                # active child of the epic.
                self._write_file(other)
        return result

    def _directive_values_of_locked(self, epics, tid=None):
        """The facts-file directive values of `tid` and of every active
        ticket linked to one of `epics` (lock held)."""
        epics = {e for e in epics if e}
        out = {}
        for other in self._active:
            facts = self.index.tickets.get(other)
            if facts is None:
                continue
            link = facts.directive
            if other == tid or (isinstance(link, dict)
                                and link.get('epic') in epics):
                out[other] = self.index.directive_values(facts)
        if tid is not None and tid not in out:
            out[tid] = self.index.directive_values(self.index.ticket(tid))
        return out

    def _directive_note_locked(self, tid, topic, ext, jobs):
        """Apply one directive note to memory by the shared rule
        (`directive_apply`, the rule of the rebuild too) and queue it as a
        job of its own (slice 6b-A: `Recorder.note` needs `ext.ticket`).
        The note's seq is learned at its append (`_directive_seq`)."""
        result = directive_apply(self.index.directives, topic, ext, None,
                                 tombs=self.index.directive_tombs)
        # Round R (N2): the confirm's branch notes apply here, by the
        # rebuild's rule.
        self.index.after_directive_note(topic, ext, result)
        jobs.append(Job('note', tid, {'topic': topic, 'ext': ext}))

    def _directive_epic_locked(self, tid, gen, epic, record, jobs, now):
        """One good fetch of `epic` (lock held). False when the epic is not
        recorded (past DIRECTIVE_EPICS_LIMIT with nothing to drop)."""
        entry = self.index.directive_entry(epic)
        base = {'epic': epic, 'ticket': tid, 'generation': gen,
                'present': record['present'],
                'fields': dict(record['fields']),
                'extra': dict(record['extra']), 'sha256': record['sha256']}
        if entry is not None:
            # A good fetch ends an unreadable spell: a later one is told
            # again (6b-A handoff; the rebuild keeps the last hash).
            entry['malformed'] = None
        self._directive_malformed_since.pop(epic, None)
        if entry is None and len(self.index.directives) >= (
                DIRECTIVE_EPICS_LIMIT):
            # Decision 3.12: make room by dropping idle epics. Kept: the
            # epics of active tickets, and (review of 6b-B1, B1-M4) of
            # queued, waiting and held ones.
            keep = {self.index.tickets[t].directive.get('epic')
                    for t in self._active
                    if t in self.index.tickets and isinstance(
                        self.index.tickets[t].directive, dict)}
            keep |= self._directive_view_epics
            keep |= set(self._directive_hold_epic.values())
            self.index.prune_directives(
                keep=keep, last_check={
                    key[1]: when for key, when in self._directive_last.items()
                    if key[0] == 'epic'})
            if len(self.index.directives) >= DIRECTIVE_EPICS_LIMIT:
                self.counts['directive_epics_over'] += 1
                if not self._directive_over_told:
                    self._directive_over_told = True
                    self._notices.append((epic, (
                        f'control facts: fleetd keeps the directives of '
                        f'{DIRECTIVE_EPICS_LIMIT} epics, each with a change '
                        f'waiting for a person or an active child; epic '
                        f'{epic} is not recorded, and its children run with '
                        f'today\'s values (unverified). GET /health counts '
                        f'them.')))
                return False
        if entry is None:
            # Review of 6b-B1 (B1-M4, SEC-1): an epic dropped from memory
            # comes back from its tombstone and is judged against its
            # effective record, never against the manifest.
            entry = self.index.directive_restore(epic)
            if entry is not None:
                entry['malformed'] = None
        self._directive_good[epic] = now
        if entry is None or entry['effective'] is None:
            manifest, status = read_epic_manifest(self._repos_root(tid), epic)
            kind = directive_change_kind(manifest, record)
            self.counts['directive_first_sight'] += 1
            first = dict(base, source=DIRECTIVE_FIRST, compared=kind)
            if status != MANIFEST_OK:
                # Review of 6b-D (D-S2): fleetd looks only under the epic
                # id, bash also by parent UUID, initiative and children[];
                # a compare with no manifest read is never `verified`.
                first['manifest'] = status
            self._directive_note_locked(tid, TOPIC_DIRECTIVE, first, jobs)
            if kind == KIND_LOOSEN:
                self.counts['directive_first_looser'] += 1
                self._directive_note_locked(tid, TOPIC_DIRECTIVE_EFFECTIVE, {
                    'epic': epic, 'ticket': tid, 'generation': gen,
                    'present': manifest['present'],
                    'fields': dict(manifest['fields']),
                    'extra': dict(manifest['extra']),
                    'sha256': manifest['sha256'],
                    'how': HOW_MANIFEST}, jobs)
                self._log(f'directive of epic {epic} first seen for {tid} '
                          f'looser than its epic manifest ({status}); the '
                          'manifest\'s values stand and its children wait '
                          'for a person')
                self._directive_request_locked(epic, record['sha256'], jobs)
            return True
        latest = entry['latest']
        if record['sha256'] == latest['sha256']:
            return True
        effective = entry['effective']
        kind = directive_change_kind(effective, record)
        had_pending = entry['pending'] is not None
        self.counts['directive_changed'] += 1
        self._directive_note_locked(
            tid, TOPIC_DIRECTIVE,
            dict(base, source=DIRECTIVE_CHANGED,
                 previous=latest['sha256']), jobs)
        if kind == KIND_TIGHTEN:
            self.counts['directive_tightened'] += 1
            self._directive_note_locked(tid, TOPIC_DIRECTIVE_EFFECTIVE, dict(
                base, how=HOW_TIGHTENED, previous=effective['sha256']), jobs)
            self._log(f'directive of epic {epic} tightened (seen for '
                      f'{tid}); the new values are used at once')
            self._directive_notice_locked(epic, (
                f'epic {epic}: its Branch Directive is stricter now '
                f'({_directive_words(effective)} to '
                f'{_directive_words(record)}). fleetd uses the new values '
                'at once; nothing is held.'), now)
        elif kind == KIND_SAME:
            self._log(f'directive of epic {epic} is back to its effective '
                      f'values (seen for {tid})')
            if had_pending:
                self.counts['directive_put_back'] += 1
                self._directive_notice_locked(epic, (
                    f'epic {epic}: its Branch Directive is back to the '
                    f'values fleetd uses ({_directive_words(record)}). The '
                    'change is over and its held children go on.'), now)
        else:
            self.counts['directive_loosened'] += 1
            self._log(f'directive of epic {epic} loosened ('
                      f'{latest["sha256"][:12]} to {record["sha256"][:12]}, '
                      f'seen for {tid}); its children wait for a person')
            self._directive_request_locked(epic, record['sha256'], jobs)
        return True

    def _directive_request_locked(self, epic, sha, jobs):
        """Queue the change episode's `directive-change` request (decision
        3.9). Appended only while the epic still has that pending record
        (`_append_request`)."""
        jobs.append(Job('request', '', {'epic': epic, 'sha': sha}))

    def _directive_malformed_locked(self, tid, gen, epic, fetch_hash, jobs,
                                    now):
        """A malformed fetch of a recorded epic (decision 3.3): one note and
        one notice per fetched version; nothing held, the last good fields
        stand (lock held)."""
        entry = self.index.directive_entry(epic) if epic else None
        if entry is None:
            return
        self._directive_malformed_since.setdefault(epic, now)
        if entry['malformed'] == fetch_hash:
            return
        # Review of 6b-B1 (nit): at most DIRECTIVE_MALFORMED_PER_DAY notes
        # (and their notices) per epic in a day; more are counted.
        times = self._directive_malformed_times.setdefault(
            epic, collections.deque())
        while times and times[0] <= now - 86400:
            times.popleft()
        if len(times) >= DIRECTIVE_MALFORMED_PER_DAY:
            self.counts['directive_malformed_over'] += 1
            return
        times.append(now)
        self.counts['directive_malformed_noted'] += 1
        self._directive_note_locked(tid, TOPIC_DIRECTIVE_MALFORMED, {
            'epic': epic, 'ticket': tid, 'fetch_hash': fetch_hash,
            'generation': gen}, jobs)
        self._log(f'directive of epic {epic} does not read (seen for {tid});'
                  ' the last good fields stand')
        self._directive_notice_locked(epic, (
            f'epic {epic}: its Branch Directive does not read (seen for '
            f'{tid}). fleetd keeps the last good values and holds nothing; '
            'fix the block in the tracker.'), now)

    def _parent_back_locked(self, tid, facts, gen, jobs):
        """A fetch that names the link's epic again, lock held (round R3,
        R3-M1). When a move stood (`directive_parent` not None), a
        `directive-parent-changed` note with `to_epic` equal to
        `from_epic` ("back to the link"), so the rebuild's last note is the
        live parent and a waiting confirmed branch note is applied on both
        paths. No notice: the ticket is under its own epic again, and the
        move's notice said the link was kept. With no link the parent is
        None already."""
        if facts.directive_parent is None:
            return
        facts.directive_parent = None
        link = facts.directive
        epic = link.get('epic') if isinstance(link, dict) else None
        if not isinstance(epic, str) or not epic:
            return
        # Not counted in `directive_parent_changed` (fetches that found
        # another parent than the link's).
        jobs.append(Job('note', tid, {
            'topic': TOPIC_DIRECTIVE_PARENT,
            'ext': {'ticket': tid, 'from_epic': epic, 'to_epic': epic,
                    'generation': gen}}))

    def _precheck_parent_locked(self, tid, facts, found, gen, jobs, now):
        """N1 (whole-PR review of #1014): a precheck's fetch named `found`
        for a ticket whose facts hold a link (lock held): another epic is
        a parent change, the link's epic a move back, as at a boundary."""
        if facts.directive.get('epic') == found:
            self._parent_back_locked(tid, facts, gen, jobs)
        else:
            self._parent_changed(tid, facts, found, gen, jobs, now,
                                 running=_precheck_running(facts))

    def _parent_changed(self, tid, facts, found, gen, jobs, now,
                        running=True):
        """A fetch that names another parent than the ticket's link, or
        none (`found` ''), lock held. Slice 6b-B1 (decision 3.10): the
        ticket keeps its old epic's link and values, and no hold starts.
        A `directive-parent-changed` note each time the parent fleetd
        knows changes (round R2, R2-M1: the rebuild's last note must be
        the live parent, so a move back to an epic seen before is a note
        too); one notice per ticket and move (`directive_moves`). Logged
        once per ticket and epoch. The notes are bounded by the fetches
        (one per ticket per FLEET_DIRECTIVE_CHECK_SECS, plus a forced one
        at an epoch's first dispatch), and each needs a tracker change;
        no cap, since a dropped note would make the rebuild looser.
        `running` (follow-up FU-N3 and its review): True for an active
        ticket. A precheck's fetch (the ticket is not active) passes
        `_precheck_running`: RUN_UNFINISHED for a ticket whose run has not
        ended (held, say), whose notice says fleetd keeps the old epic's
        values for that run and a new run is judged by the parent the
        tracker names then; False for a ticket with no unfinished run,
        whose notice says the directive is fetched again when a run starts
        (D8)."""
        self.counts['directive_parent_changed'] += 1
        from_epic = facts.directive.get('epic')
        if facts.directive_parent != found:
            # Round R (R-S1): what the ticket's parent is now, so a confirm
            # of its old epic does not count for it (`directive_parent_ok`).
            facts.directive_parent = found
            jobs.append(Job('note', tid, {
                'topic': TOPIC_DIRECTIVE_PARENT,
                'ext': {'ticket': tid, 'from_epic': from_epic,
                        'to_epic': found, 'generation': gen}}))
        move = (tid, from_epic, found)
        if move not in self.index.directive_moves:
            self.index.directive_moves.add(move)
            where = f'epic {found}' if found else 'no parent'
            head = f'{tid}: its parent is now {where} (it was epic ' \
                f'{from_epic}). '
            if running == RUN_UNFINISHED:
                text = (f'{head}fleetd keeps epic {from_epic}\'s directive '
                        f'values for the unfinished run of {tid} and holds '
                        f'nothing for the move. A new run of {tid} is '
                        f'judged by the parent the tracker names then.')
            elif running:
                text = (f'{head}fleetd keeps epic {from_epic}\'s directive '
                        f'values for {tid} and holds nothing for the move.')
            else:
                text = (f'{head}{tid} has no run now: fleetd records the '
                        f'move and holds nothing for it. When a run of '
                        f'{tid} starts, fleetd fetches its directive again.')
            self._directive_notice_locked(from_epic, text, now, thread=tid)
        key = (tid, facts.epoch)
        if key in self._directive_told:
            return
        self._directive_told.add(key)
        self._log(f"directive fetch of {tid} found "
                  f"{('epic ' + found) if found else 'no parent'}, not its "
                  f"recorded epic {from_epic}; recorded the move only (the "
                  'ticket keeps its epic)')

    def _directive_told_locked(self, epic, episode, entry, jobs):
        """One `directive-hold-told` note per epic and episode (lock
        held), once the hold note is in memory and the episode's seq is
        known (review of the follow-up, FU-N1)."""
        if (_int_ok(episode) and episode in entry['held']
                and episode not in entry.get('told', ())):
            self._directive_note_locked('', TOPIC_DIRECTIVE_HOLD_TOLD, {
                'epic': epic, 'episode': episode}, jobs)

    def _directive_notice_locked(self, epic, text, now, thread=None,
                                 tell=None):
        """One directive notice (lock held), at most
        DIRECTIVE_NOTICES_PER_HOUR per epic in an hour across episodes;
        more are counted (`directive_notices_over`). True when queued.
        `tell` (`(epic, episode, sha)`) rides with a hold's start or "still
        held" notice to the main thread (`take_notices_told`)."""
        times = self._directive_notice_times.setdefault(
            epic, collections.deque())
        while times and times[0] <= now - 3600:
            times.popleft()
        if len(times) >= DIRECTIVE_NOTICES_PER_HOUR:
            self.counts['directive_notices_over'] += 1
            return False
        times.append(now)
        if tell is None:
            self._notices.append((thread or epic, text))
        else:
            self._notices.append((thread or epic, text, tell))
        self.counts['directive_notices'] += 1
        return True

    def _directive_tell_state_locked(self, epic, episode, sha):
        """The epic's notice state when it is still the one a tell mark
        names (same change, same or not yet known episode), else None."""
        state = self._directive_notice_state.get(epic)
        if state is None or state.get('sha') != sha:
            return None
        if _int_ok(episode) and state.get('episode') != episode:
            return None
        return state

    def directive_tell_due(self, epic, episode, sha):
        """True while the hold a tell mark names still waits (a retry of
        its notice is still worth sending). Never raises."""
        try:
            with self._lock:
                entry = self.index.directive_entry(epic)
                pending = entry['pending'] if entry is not None else None
                return (pending is not None
                        and pending['record']['sha256'] == sha
                        and self._directive_tell_state_locked(
                            epic, episode, sha) is not None)
        except Exception:  # noqa: BLE001
            return False

    def directive_told(self, epic, episode, sha):
        """The main thread sent a hold's start or "still held" notice
        (review M1 of #1015: `_notify_control` returned True, which means
        the notifier started, not that Slack took it). Marks it sent and
        queues the `directive-hold-told` note once the episode's seq is
        known; a notice queued before the seq was known is recorded by
        `directive_held` when it is. Never raises."""
        try:
            jobs = []
            with self._lock:
                state = self._directive_tell_state_locked(epic, episode, sha)
                if state is None:
                    return
                state['sent'] = True
                entry = self.index.directive_entry(epic)
                if entry is not None:
                    self._directive_told_locked(
                        epic, state.get('episode'), entry, jobs)
            for job in jobs:
                self._queue_job(job)
            if jobs:
                self._wake.set()
        except Exception as exc:  # noqa: BLE001
            self._log(f'directive told note failed ({type(exc).__name__}: '
                      f'{exc})')

    def _directive_seq(self, ext, seq):
        """An `epic-directive` note was appended at `seq`: the in-memory
        entry learns the seq of its latest record and of the change episode
        that note opened (the episode id, 6b-A handoff). Until then the
        hold's key names the episode `unrecorded`."""
        if not _int_ok(seq) or not isinstance(ext, dict):
            return
        with self._lock:
            entry = self.index.directive_entry(ext.get('epic'))
            if entry is None:
                return
            sha = ext.get('sha256')
            latest = entry.get('latest')
            if (latest is not None and latest.get('sha256') == sha
                    and entry.get('latest_seq') is None):
                entry['latest_seq'] = seq
            pending = entry.get('pending')
            if (pending is not None and pending['record']['sha256'] == sha
                    and pending.get('episode_seq') is None):
                pending['episode_seq'] = seq
            entry['seen_seq'] = max(entry.get('seen_seq', -1), seq)

    def _prune_directive(self):
        """Drop the check times of tickets that are no longer active and of
        epics no active ticket links, the logged parent changes of an epoch
        that is over (by epoch, review 6A-8: a stop and a re-dispatch of the
        same epoch is not logged again), and the notice state of epics with
        no change waiting (lock held), so none grows without bound."""
        epics = set()
        for tid in self._active:
            link = self.index.ticket(tid).directive
            if isinstance(link, dict):
                epics.add(link.get('epic'))
        for key in list(self._directive_last):
            kind, name = key
            if (kind == 'ticket' and name not in self._active
                    and name not in self._directive_prechecked) or (
                    kind == 'epic' and name not in epics):
                del self._directive_last[key]
        self._directive_told = {
            k for k in self._directive_told
            if k[0] in self.index.tickets
            and self.index.tickets[k[0]].epoch == k[1]}
        for epic in list(self._directive_notice_state):
            if self.index.directive_pending(epic) is None:
                del self._directive_notice_state[epic]
        for epic in list(self._directive_notice_times):
            times = self._directive_notice_times[epic]
            while times and times[0] <= self._clock() - 3600:
                times.popleft()
            if not times:
                del self._directive_notice_times[epic]
        for epic in list(self._directive_malformed_since):
            if epic not in self.index.directives:
                del self._directive_malformed_since[epic]
        # Review of 6b-B1: bounded by the epics kept in memory or held for.
        known = (set(self.index.directives) | set(self.index.directive_tombs)
                 | set(self._directive_hold_epic.values()))
        for epic in list(self._directive_good):
            if epic not in known:
                del self._directive_good[epic]
        keep = (set(self._active) | set(self._directive_prechecked)
                | set(self._directive_hold_epic) | self._directive_view_tids)
        for tid in list(self._directive_tid_fetched):
            if tid not in keep:
                del self._directive_tid_fetched[tid]
        for epic in list(self._directive_refetch_at):
            if (self.index.directive_pending(epic) is None
                    and epic not in self._directive_hold_epic.values()):
                del self._directive_refetch_at[epic]
        for epic in list(self._directive_malformed_times):
            times = self._directive_malformed_times[epic]
            while times and times[0] <= self._clock() - 86400:
                times.popleft()
            if not times:
                del self._directive_malformed_times[epic]

    # ── slice 6b-B1: the dispatch wait and the level-triggered hold ──

    def directive_precheck(self, tid):
        """The queue pass's question for a ticket about to be dispatched
        (plan-6b 6b-B1, P1): `(ready, epic)`. `ready` is False while the
        ticket's first directive fetch of this process is out (the entry
        waits one fetch: one drain pass, at most the 30 s budget); then
        `epic` is the parent the fetch named, '' for none, a failed fetch
        or an epic not recorded. A failed fetch never waits longer (F6).
        An answer older than FLEET_DIRECTIVE_CHECK_SECS is fetched again in
        the background while the old one is used. A ticket already active
        and fetched in this process is ready with its link. No fetcher:
        ready, ''. Never raises.

        Review of 6b-B1: before the ledger's first read no answer is given
        from memory (B1-M3: the fetch waits for that read); a fault before
        that read dispatches at once with today's inputs (D4). The wait is
        bounded (B1-S3): after DIRECTIVE_WAIT_BOUND_SECS with no answer (a
        drain thread that is wedged, a ledger that is never read) the
        ticket is ready with its recorded link, one log line and
        `directive_wait_bounded` counted. When the bound passes before the
        ledger's first read (review of 6b-B2, nit) the line says the ledger
        was not read and `directive_wait_unread` is counted instead: the
        dispatch is then unchecked, as with the flag off."""
        try:
            if self._directive_read is None:
                return True, ''
            now = self._clock()
            with self._lock:
                facts = self.index.tickets.get(tid)
                link = facts.directive if facts is not None else None
                link_epic = (link.get('epic') if isinstance(link, dict)
                             else '')
                loaded = self._loaded_once
                if not loaded and self.state == 'fault':
                    # A fault before the first read: today's inputs (D4),
                    # no wait; nothing is fetched until the read.
                    self._directive_wait_since.pop(tid, None)
                    return True, link_epic
                if loaded and tid in self._active and ('ticket', tid) in (
                        self._directive_last):
                    self._directive_wait_since.pop(tid, None)
                    return True, link_epic
                got = self._directive_prechecked.get(tid) if loaded else None
                if got is not None:
                    self._directive_wait_since.pop(tid, None)
                    if (now - got['at'] >= self._directive_secs
                            and tid not in self._directive_planned):
                        self._directive_planned.add(tid)
                        self._directive_tasks.append({
                            'tid': tid, 'epoch': None, 'generation': None,
                            'precheck': True})
                    return True, self._directive_precheck_epic_locked(
                        facts, link_epic, got['epic'])
                since = self._directive_wait_since.setdefault(tid, now)
                if now - since >= DIRECTIVE_WAIT_BOUND_SECS:
                    del self._directive_wait_since[tid]
                    self.counts['directive_wait_unread' if not loaded
                                else 'directive_wait_bounded'] += 1
                    bounded = True
                else:
                    bounded = False
                    if tid not in self._directive_planned:
                        self._directive_planned.add(tid)
                        self._directive_tasks.append({
                            'tid': tid, 'epoch': None, 'generation': None,
                            'precheck': True})
                        self.counts['directive_prechecks'] += 1
            if bounded and not loaded:
                self._log(f'directive check before the dispatch of {tid} '
                          f'had no answer in {DIRECTIVE_WAIT_BOUND_SECS}s: '
                          'ledger not read yet; dispatched with its '
                          f"recorded epic ({link_epic or 'none'}) unchecked")
                return True, link_epic
            if bounded:
                self._log(f'directive check before the dispatch of {tid} '
                          f'had no answer in {DIRECTIVE_WAIT_BOUND_SECS}s; '
                          'dispatched with its recorded epic '
                          f"({link_epic or 'none'})")
                return True, link_epic
            self._wake.set()
            return False, ''
        except Exception as exc:  # noqa: BLE001 - never blocks a dispatch
            self._log(f'directive check before the dispatch of {tid} failed '
                      f'({type(exc).__name__}: {exc})')
            return True, ''

    def _directive_precheck_epic_locked(self, facts, link_epic, fetched):
        """The epic a dispatch is judged by (review of 6b-B2, B2-M2 and
        SEC-3; lock held). Either epic with a change episode holds: the
        fetched one first, then the recorded link. Else a link of a finished
        run (`terminal_gen` set) is that run's and never outranks the
        parent the tracker names now (a re-parented ticket is judged by its
        new epic); any other link comes first, as before."""
        for epic in (fetched, link_epic):
            if epic and self.index.directive_pending(epic) is not None:
                return epic
        if facts is not None and facts.terminal_gen is not None:
            return fetched or ''
        return link_epic or fetched or ''

    def directive_pending_of(self, epic):
        """`(episode, to_sha)` of the epic's change episode, or None. The
        episode is the ledger seq of the note that opened it, `unrecorded`
        until that note is appended (a faulted ledger holds anyway, P5)."""
        with self._lock:
            pending = self.index.directive_pending(epic) if epic else None
            if pending is None:
                return None
            seq = pending.get('episode_seq')
            return (seq if _int_ok(seq) else DIRECTIVE_EPISODE_UNRECORDED,
                    pending['record']['sha256'])

    def directive_hold_view(self, queued=(), waiting=(), held=None,
                            ended=()):
        """What the supervisor's level-triggered step needs (slice 6b-B1,
        P17), or None before the facts are usable. `held`: tid -> the epic
        of every ticket with a `DIRECTIVE_CHANGED` pause (the hold store's
        `pause_ref`, '' when it names none). A dict:

            links        tid -> epic for every active ticket with a link,
                         and every queued ticket or ticket with a job a
                         control hold put off (`waiting`; after a restart
                         such a ticket is not active) by its recorded
                         link, else the epic its dispatch fetch named
            pending      epic -> {'episode', 'to'} of the linked epics with
                         a change episode
            release      the held tickets whose pause may end now
            release_ok   True only when the ledger was read and is usable
                         now: nothing is released otherwise (P5)

        `ended`: held tickets the supervisor found stopped (a stop pin) or
        cancelled (manifest stage `Canceled`).

        Review of 6b-B1. A held ticket's pause ends only when the epic it
        is for (the pause's own epic, else its link) has no change episode
        and was fetched well in this process (B1-M2, B1-S2), or its run is
        done; never because it has no link this pass. A held ticket with no
        known epic that is neither active, queued nor waiting ends too
        (nothing could end it otherwise). For every epic with a change
        episode, and every epic a pause is for that was not fetched well
        yet, one fetch per FLEET_DIRECTIVE_CHECK_SECS is planned through
        one of its tickets, the one checked longest ago (B1-M1): an active
        ticket's fetch as at a boundary, any other one's as a dispatch
        fetch. So a put-back, a tightening or a re-parent is seen with no
        boundary.

        Drops the dispatch answers of tickets neither queued nor active,
        and fetches a queued ticket's answer again once it is older than
        FLEET_DIRECTIVE_CHECK_SECS. Never raises."""
        try:
            queued = set(queued)
            waiting = set(waiting)
            held = {t: (e if isinstance(e, str) else '')
                    for t, e in (held or {}).items()}
            planned = False
            with self._lock:
                for tid in list(self._directive_prechecked):
                    if tid not in queued and tid not in self._active:
                        del self._directive_prechecked[tid]
                for tid in list(self._directive_wait_since):
                    if tid not in queued:
                        del self._directive_wait_since[tid]
                links = {}
                for tid in self._active:
                    facts = self.index.tickets.get(tid)
                    link = facts.directive if facts is not None else None
                    if isinstance(link, dict) and link.get('epic'):
                        links[tid] = link['epic']
                now = self._clock()
                for tid in sorted(queued | waiting):
                    if tid in links:
                        continue
                    facts = self.index.tickets.get(tid)
                    link = facts.directive if facts is not None else None
                    if isinstance(link, dict) and link.get('epic'):
                        links[tid] = link['epic']
                    got = self._directive_prechecked.get(tid)
                    if tid not in queued or not got:
                        continue
                    if got['epic'] and tid in links:
                        # B2-M2: the dispatch is judged by this epic.
                        links[tid] = self._directive_precheck_epic_locked(
                            facts, links[tid], got['epic']) or links[tid]
                    elif got['epic']:
                        links[tid] = got['epic']
                    if (self._loaded_once
                            and now - got['at'] >= self._directive_secs
                            and tid not in self._directive_planned
                            and self._directive_read is not None):
                        # A queued ticket fetches nothing at a boundary:
                        # its answer is fetched again here, so a put-back
                        # also releases a child that never ran.
                        self._directive_planned.add(tid)
                        self._directive_tasks.append({
                            'tid': tid, 'epoch': None, 'generation': None,
                            'precheck': True})
                        planned = True
                hold_epic = {t: (e or links.get(t, '')) for t, e in
                             held.items()}
                self._directive_hold_epic = {t: e for t, e in
                                             hold_epic.items() if e}
                self._directive_view_epics = set(links.values())
                self._directive_view_tids = set(links) | set(hold_epic)
                pending = {}
                for epic in set(links.values()) | set(
                        self._directive_hold_epic.values()):
                    found = self.index.directive_pending(epic)
                    if found is None:
                        continue
                    seq = found.get('episode_seq')
                    pending[epic] = {
                        'episode': (seq if _int_ok(seq)
                                    else DIRECTIVE_EPISODE_UNRECORDED),
                        'to': found['record']['sha256']}
                release = []
                scope = self._active | queued | waiting
                ended = set(ended or ())
                for tid in sorted(held):
                    epic = hold_epic[tid]
                    if links.get(tid) in pending:
                        continue    # held (again) for the linked epic
                    facts = self.index.tickets.get(tid)
                    out = tid not in scope
                    done = facts is not None and facts.terminal_gen is not None
                    stopped = facts is not None and _int_ok(
                        facts.stopped_gen) and not (
                        done and facts.terminal_gen >= facts.stopped_gen)
                    if out and (tid in ended or stopped):
                        # Review of 6b-B2 (B2-S3): a stopped or cancelled
                        # ticket out of scope runs nothing; a re-queue
                        # holds it again at the dispatch wait.
                        release.append(tid)
                    elif out and done and epic not in pending:
                        # Its run is done (SEC-3: only out of scope, and
                        # never while the pause's own epic waits).
                        release.append(tid)
                    elif not epic:
                        if tid not in scope:
                            release.append(tid)
                    elif (epic not in pending
                          and epic in self._directive_good):
                        release.append(tid)
                if self._loaded_once and self._directive_read is not None:
                    planned |= self._directive_refetch_locked(
                        links, hold_epic, pending, now)
                out = {'links': links, 'pending': pending,
                       'release': release,
                       'release_ok': bool(self._loaded_once
                                          and self.state == 'ok')}
            if planned:
                self._wake.set()
            return out
        except Exception as exc:  # noqa: BLE001
            self._log(f'directive hold view failed ({type(exc).__name__}: '
                      f'{exc})')
            return None

    def _directive_refetch_locked(self, links, hold_epic, pending, now):
        """The hold's periodic fetch (review of 6b-B1, B1-M1; lock held):
        for each epic with a change episode, and each epic a pause is for
        that has had no good fetch in this process (B1-S2), one fetch per
        FLEET_DIRECTIVE_CHECK_SECS through the ticket of that epic whose
        fetch was handled longest ago (`_directive_tid_fetched`, stamped by
        every handled fetch: boundary, dispatch fetch or this refetch, any
        result; whole-PR review of #1014, PR-S1), so the fetches go round
        the epic's tickets: one whose fetch names another parent (it was
        re-parented) or fails is passed over at the next interval while
        another one is there. An active
        ticket's fetch is a boundary's (its epoch); any other one's is a
        dispatch fetch (no epoch, links nothing). True when one was
        planned. Known limit: an epic none of whose tickets still names it
        in the tracker is not fetched; its hold ends with a person's
        confirm (slice 6b-C) or with the tickets' runs."""
        targets = set(pending) | {
            e for e in hold_epic.values()
            if e and e not in self._directive_good}
        planned = False
        for epic in sorted(targets):
            last = max(self._directive_good.get(epic, float('-inf')),
                       self._directive_refetch_at.get(epic, float('-inf')))
            if now - last < self._directive_secs:
                continue
            tids = ({t for t, e in links.items() if e == epic}
                    | {t for t, e in hold_epic.items() if e == epic})
            tids = sorted(
                (t for t in tids if t not in self._directive_planned),
                key=lambda t: (self._directive_tid_fetched.get(
                    t, float('-inf')), t))
            if not tids:
                continue
            tid = tids[0]
            self._directive_refetch_at[epic] = now
            self._directive_planned.add(tid)
            if tid in self._active:
                facts = self.index.ticket(tid)
                gen = self._generation.get(tid)
                task = {'tid': tid, 'epoch': facts.epoch,
                        'generation': gen if _int_ok(gen) else None,
                        'force': False, 'refetch': epic}
            else:
                task = {'tid': tid, 'epoch': None, 'generation': None,
                        'precheck': True, 'refetch': epic}
            self._directive_tasks.append(task)
            self.counts['directive_refetches'] += 1
            planned = True
        return planned

    def directive_held(self, held):
        """After the level-triggered step held `held` (epic -> [tid]):
        one `directive-hold` note per epic and episode once its seq is
        known (not per child, P22), and the per-epic notices (decision
        3.6): one when the hold starts, a reminder every
        DIRECTIVE_REMIND_SECS, at most DIRECTIVE_REMINDERS. An episode
        whose hold note is in the ledger already (told before a restart)
        gets one "still held" notice instead of a start notice (follow-up
        FU-N1: the start notice may have waited for the budget when fleetd
        stopped). Once the start or "still held" notice is sent (the main
        thread's `_notify_control` returned True, `directive_told`), a
        `directive-hold-told` note records it; a restart that finds that
        note sends neither (review of the follow-up: a crash loop sent one
        per restart). A notice not sent, or a crash between the send and
        the note's append, is told again after a restart. Never raises."""
        try:
            now = self._clock()
            jobs = []
            with self._lock:
                for epic in sorted(held):
                    tids = sorted(set(held[epic]))
                    entry = self.index.directive_entry(epic)
                    pending = entry['pending'] if entry is not None else None
                    if pending is None or not tids:
                        continue
                    episode = pending.get('episode_seq')
                    sha = pending['record']['sha256']
                    told_before = _int_ok(episode) and (
                        episode in entry['held'])
                    noticed = told_before and episode in entry.get(
                        'told', ())
                    if _int_ok(episode) and not told_before:
                        self._directive_note_locked('', TOPIC_DIRECTIVE_HOLD, {
                            'epic': epic, 'episode': episode, 'to': sha,
                            'tickets': tids[:DIRECTIVE_HOLD_TICKETS_MAX],
                            'count': len(tids)}, jobs)
                    state = self._directive_notice_state.get(epic)
                    same = state is not None and state['sha'] == sha and (
                        state['episode'] == episode
                        or state['episode'] is None)
                    if same:
                        state['episode'] = episode
                    elif noticed:
                        # Review of the follow-up (FU-N1): the start or
                        # "still held" notice of this episode went out
                        # before a restart: none again; reminders count
                        # from now.
                        self._directive_notice_state[epic] = {
                            'sha': sha, 'episode': episode, 'count': 0,
                            'last': now, 'started': True}
                    elif told_before:
                        # Follow-up FU-N1: the hold note is in the ledger,
                        # but whether its start notice went out (or still
                        # waited for the hourly budget) is not: this
                        # process says once that the epic is still held.
                        self._directive_notice_state[epic] = {
                            'sha': sha, 'episode': episode, 'count': 0,
                            'last': now, 'started': False, 'still': True}
                    else:
                        self._directive_notice_state[epic] = {
                            'sha': sha, 'episode': episode, 'count': 0,
                            'last': now, 'started': False}
                        self.counts['directive_holds'] += 1
                    state = self._directive_notice_state[epic]
                    if not state.get('started', True):
                        # Whole-PR review of #1014 (PR-S2): a start notice
                        # the hourly budget refused (spent, say, on parent
                        # moves) is not marked sent: each later pass tries
                        # again until the budget allows, within the hour.
                        # The hold note above does not count as told.
                        text = _directive_hold_text(
                            epic, entry['effective'], pending['record'],
                            tids, self._managed)
                        if state.get('still'):
                            text = 'Still held after a fleetd restart: ' + text
                        # Review M1 of #1015: the told note waits for the
                        # send (`directive_told`), never for the queue.
                        if self._directive_notice_locked(
                                epic, text, now, tell=(epic, episode, sha)):
                            state['started'] = True
                            state['last'] = now
                        continue
                    # A start notice sent before the episode's seq was
                    # known is recorded once the seq is.
                    if state.get('sent'):
                        self._directive_told_locked(epic, episode, entry,
                                                    jobs)
                    if (now - state['last'] >= DIRECTIVE_REMIND_SECS
                            and state['count'] < DIRECTIVE_REMINDERS):
                        state['count'] += 1
                        state['last'] = now
                        self._directive_notice_locked(
                            epic, 'Reminder: ' + _directive_hold_text(
                                epic, entry['effective'], pending['record'],
                                tids, self._managed), now)
            for job in jobs:
                self._queue_job(job)
            if jobs:
                self._wake.set()
        except Exception as exc:  # noqa: BLE001
            self._log(f'directive hold notes failed ({type(exc).__name__}: '
                      f'{exc})')

    def directive_before_merge(self, tid, timeout=DIRECTIVE_TIMEOUT,
                               force=False):
        """Fetch the ticket's directive right before fleetd's merge step
        (D8: "always before the merge step") and record it as a boundary's
        fetch would. Slice 6a records only: the caller decides nothing on
        it. Without `force`, a ticket or epic checked within
        FLEET_DIRECTIVE_CHECK_SECS (a failed check included) is not fetched
        again (review 6A-3): the fetch runs on fleetd's main loop, so the
        worst case is one fetch of up to 30 s per ticket per check
        interval at merge. Slice 6b passes `force` for a fresh fetch.
        Returns the ticket's CONTROL_DIRECTIVE_STATE after the fetch (as
        recorded when skipped), or None when nothing was fetched (the
        ledger not read yet, no fetcher, the ticket not active). Never
        raises."""
        try:
            if not self._loaded_once or self._directive_read is None:
                return None
            with self._lock:
                if tid not in self._active:
                    return None
                facts = self.index.ticket(tid)
                epoch = facts.epoch
                generation = self._generation.get(tid)
                if not force:
                    now = self._clock()
                    for key in {('ticket', tid),
                                self._directive_key(tid, facts)}:
                        last = self._directive_last.get(key)
                        if (last is not None
                                and now - last < self._directive_secs):
                            return self.index.directive_values(
                                facts)['state']
            try:
                parsed = self._directive_read(tid, timeout)
            except Exception:  # noqa: BLE001
                parsed = None
            if parsed is None:
                parsed = {'state': FETCH_FAILED, 'epic': ''}
            return self._record_directive(
                {'tid': tid, 'epoch': epoch, 'generation': generation},
                parsed)
        except Exception as exc:  # noqa: BLE001
            self._log(f'directive fetch before merge of {tid} failed '
                      f'({type(exc).__name__}: {exc})')
            return None

    def directive_of(self, epic):
        """A copy of the epic's recorded directive (`first`, `latest`),
        or None (tests, health)."""
        with self._lock:
            entry = self.index.directives.get(epic)
            return json.loads(json.dumps(entry)) if entry else None

    # ── slice 6b-B2: the merge skip and health ──

    def directive_merge_pending(self, tid):
        """`(epic, episode, to_sha)` when the ticket's recorded epic link
        names an epic with a change episode, else None (plan-6b 6b-B2):
        fleetd's merge step then skips with `DIRECTIVE_CHANGED`. The link
        is read whether or not the ticket is active, so a deferred merge
        retried after the ticket's run ended is judged too. None before
        the first ledger read (the merge waits for that read anyway). The
        episode is `unrecorded` until its note is appended. Never raises."""
        try:
            if not self._loaded_once:
                return None
            with self._lock:
                facts = self.index.tickets.get(tid)
                link = facts.directive if facts is not None else None
                epic = link.get('epic') if isinstance(link, dict) else ''
                # Review of 6b-B1 (item 7): the epic the ticket's pause is
                # for comes first, so a ticket held for epic A whose link
                # (or tracker parent) moved is still judged by A.
                pending = None
                for name in (self._directive_hold_epic.get(tid), epic):
                    if not isinstance(name, str) or not _TICKET.match(name):
                        continue
                    pending = self.index.directive_pending(name)
                    if pending is not None:
                        epic = name
                        break
                if pending is None:
                    return None
                seq = pending.get('episode_seq')
                return (epic, seq if _int_ok(seq)
                        else DIRECTIVE_EPISODE_UNRECORDED,
                        pending['record']['sha256'])
        except Exception as exc:  # noqa: BLE001 - not known: no skip
            self._log(f'directive merge check of {tid} failed '
                      f'({type(exc).__name__}: {exc})')
            return None

    def directive_epic_of(self, tid):
        """The epic the ticket's recorded link names, '' for none (the
        dashboard's person-pause line). Only a checked id. Never raises."""
        try:
            with self._lock:
                facts = self.index.tickets.get(tid)
                link = facts.directive if facts is not None else None
            epic = link.get('epic') if isinstance(link, dict) else ''
            return epic if isinstance(epic, str) and _TICKET.match(
                epic) else ''
        except Exception:  # noqa: BLE001
            return ''

    def directive_health(self, held=0):
        """`GET /health` `control_facts.directive` (plan-6b 6b-B2): the
        epics with a change episode (at most DIRECTIVE_HEALTH_MAX, with the
        episode and the seconds since this process first saw it), the
        number of tickets `held` (the supervisor counts its person pauses),
        the requests appended, the epics whose directive does not read now
        and for how long (one line each, "epic E: directive unreadable for
        N hours"), the epics over the memory limit and those pruned. Only
        checked ids, numbers and fixed words. None on any failure."""
        try:
            now = self._clock()
            with self._lock:
                pending = []
                seen = {}
                for epic in sorted(self.index.directives):
                    found = self.index.directive_pending(epic)
                    if found is None or not _TICKET.match(epic):
                        continue
                    seq = found.get('episode_seq')
                    episode = (seq if _int_ok(seq)
                               else DIRECTIVE_EPISODE_UNRECORDED)
                    sha = found['record']['sha256']
                    old = self._directive_pending_since.get(epic)
                    since = (old[2] if old is not None and old[1] == sha
                             and (old[0] == episode or old[0]
                                  == DIRECTIVE_EPISODE_UNRECORDED)
                             else now)
                    seen[epic] = (episode, sha, since)
                    pending.append({'epic': epic, 'episode': episode,
                                    'age_secs': max(0, int(now - since))})
                self._directive_pending_since = seen
                malformed = []
                for epic in sorted(self._directive_malformed_since):
                    if not _TICKET.match(epic):
                        continue
                    secs = max(0, int(now - self._directive_malformed_since[
                        epic]))
                    malformed.append({
                        'epic': epic, 'secs': secs,
                        'line': f'epic {epic}: directive unreadable for '
                                f'{secs // 3600} hours'})
                return {
                    'pending': pending[:DIRECTIVE_HEALTH_MAX],
                    'pending_total': len(pending),
                    'held': held if _int_ok(held) else 0,
                    'requests': self.counts['directive_requests'],
                    'malformed': malformed[:DIRECTIVE_HEALTH_MAX],
                    'malformed_total': len(malformed),
                    'epics_over': (self.counts['directive_epics_over']
                                   + self.index.directive_over),
                    'pruned': self.index.directive_pruned,
                    'notices_over': self.counts['directive_notices_over'],
                    # Review of 6b-B1: the hold's own fetches (B1-M1) and
                    # the dispatch waits that ran out (B1-S3).
                    'refetches': self.counts['directive_refetches'],
                    'wait_bounded': self.counts['directive_wait_bounded'],
                    'wait_unread': self.counts['directive_wait_unread'],
                    # Slice 6b-C: a person's confirms and rejects fleetd
                    # took up, and the branch records a confirm replaced.
                    'confirmed': self.counts['directive_confirmed'],
                    'rejected': self.counts['directive_rejected'],
                    'branch_replaced':
                        self.counts['directive_branch_replaced'],
                    # Round R: records a confirm left alone (another
                    # parent, another branch, a merged done epoch).
                    'branch_skipped':
                        self.counts['directive_branch_skipped'],
                }
        except Exception as exc:  # noqa: BLE001 - a health row only
            self._log(f'directive health failed ({type(exc).__name__}: '
                      f'{exc})')
            return None

    # ── slice 6b-C: a person's confirm or reject of a change episode ──

    def _dc_wanted_locked(self):
        """(epic, episode, to_sha) of every epic whose change episode has a
        recorded seq (lock held). An `unrecorded` episode is never looked
        up: nothing can be bound to it (plan-6b 3.5, EPISODE_NOT_RECORDED)."""
        wanted = []
        for epic, entry in self.index.directives.items():
            pending = entry.get('pending') if isinstance(entry, dict) else None
            if pending is None or not _TICKET.match(epic or ''):
                continue
            episode = pending.get('episode_seq')
            if _int_ok(episode):
                wanted.append((epic, episode, pending['record']['sha256']))
        return tuple(sorted(wanted))

    def _dc_head_moved(self, head, wanted):
        """Whether a new look is needed: the pending episodes changed, or
        the ledger head moved past records this process did not append."""
        looked = self._dc_looked
        if looked is None or looked[1] != wanted:
            return True
        known = looked[0]
        with self._release_lock:
            while known < head and known + 1 in self._dc_own:
                known += 1
            self._dc_own = {q for q in self._dc_own if q > known}
        if known >= head:
            self._dc_looked = (known, wanted)
            return False
        return True

    def _dc_counts(self, record, episode):
        """A decision counts for its episode only (plan-6b 3.7, P18): a
        person's decision, on the channel of `person_channel`, whose seq is
        above the episode's and whose `ext.episode` is the episode."""
        ext = record.get('ext') if isinstance(record.get('ext'), dict) else {}
        seq = record.get('seq')
        return (record.get('kind') == 'decision'
                and record.get('channel') == person_channel(self._managed)
                and _int_ok(seq) and seq > episode
                and ext.get('episode') == episode
                and not isinstance(ext.get('episode'), bool))

    def directive_decisions(self):
        """Take up a person's confirm or reject of each epic's change
        episode (slice 6b-C, plan-6b 3.5 to 3.8). Called by the
        supervisor's control-hold pass before the level-triggered step, only
        while an epic has a recorded change episode and the ledger is read
        and usable; one ledger reader per pass, opened only when the head
        moved past this process's own appends or the episodes changed.

        For each epic: `find_decision` of the `directive-change` type and
        `directive-v1` content of the pending record (epic, sha), answer
        `confirm`; it counts only when its seq is above the episode's and
        its `ext.episode` is the episode (a past confirm of the same fields
        in an earlier episode does not count, P18). Then one
        `directive-effective` note (`how: confirmed`, `episode`,
        `decision_seq`, `previous`): the epic's pending episode ends and the
        level step releases its children. fleetd never derives the
        effective record from decisions again (a later reject would undo a
        confirm that took effect, `find_decision` rule 2). A confirmed
        change whose new directive is present and whose Branch changed
        replaces the `branch` record of each child the index holds, done
        epochs included (3.8; review of 6b-C, C-M1).

        A reject of the episode, first seen in this process: one notice;
        the hold stays (the put-back in the tracker is the person's fix).

        Returns {'confirmed': [epic], 'rejected': [epic]}, or None when
        nothing was looked at. Never raises."""
        try:
            if not self._loaded_once or self.state != 'ok' or (
                    self.ledger is None):
                return None
            with self._lock:
                wanted = self._dc_wanted_locked()
            if not wanted:
                self._dc_looked = None
                with self._release_lock:
                    self._dc_own.clear()
                return None
            head = self._head_seq()
            if head is None:
                return None
            if not self._dc_head_moved(head, wanted):
                self._dc_keep_asked(wanted)
                return None
            reader = lg.open_reader(self.root)
            if reader.fault:
                return None
            got = {'confirmed': [], 'rejected': []}
            complete = True
            for epic, episode, sha in wanted:
                done = self._dc_one(reader, epic, episode, sha, got)
                complete = complete and done
            if complete:
                read_head = reader.head.get('seq') if isinstance(
                    reader.head, dict) else None
                if _int_ok(read_head):
                    with self._lock:
                        after = self._dc_wanted_locked()
                    self._dc_looked = (read_head, after if got['confirmed']
                                       else wanted)
                    with self._release_lock:
                        self._dc_own = {q for q in self._dc_own
                                        if q > read_head}
            return got
        except Exception as exc:  # noqa: BLE001 - one pass, never a crash
            self._log(f'directive decision read failed ({type(exc).__name__}'
                      f': {exc})')
            return None

    def _dc_keep_asked(self, wanted):
        """Managed: every change episode keeps one open request, also after a
        person's "no" used the last one up or its time ended. There is no
        command that would make its own."""
        if not self._managed:
            return
        for epic, _episode, sha in wanted:
            found = dc.asked(self.ledger, epic, '', DIRECTIVE_REQUEST_TYPE)
            if found.code != dc.OK or (
                    found.request is not None
                    and found.request['content'].get('directive_sha256')
                    == sha):
                continue
            with self._lock:
                waits = any(job.kind == 'request'
                            and job.data.get('epic') == epic
                            for job in self._jobs)
            if not waits:
                jobs = []
                self._directive_request_locked(epic, sha, jobs)
                for job in jobs:
                    self._queue_job(job)
                self._wake.set()

    def directive_change(self, epic):
        """What a person is asked about an epic's change episode (managed):
        `episode`, the record `old` that fleetd uses and the record `new`
        that the tracker has, and `marks` (the fields that loosen). None when
        there is no change, or it is not in the ledger yet."""
        with self._lock:
            entry = self.index.directive_entry(epic)
            pending = entry.get('pending') if entry is not None else None
            if pending is None or not _int_ok(pending.get('episode_seq')):
                return None
            old = entry.get('effective') or absent_directive()
            new = pending['record']
            return json.loads(json.dumps({
                'episode': pending['episode_seq'], 'old': old, 'new': new,
                'marks': directive_field_marks(old, new)}))

    def _dc_one(self, reader, epic, episode, sha, got):
        """One epic's look (`directive_decisions`). False when the ledger
        answered with something else than a decision or none (read again
        at the next pass)."""
        computed = cid.compute(
            epic, DIRECTIVE_REQUEST_TYPE, DIRECTIVE_REQUEST_SCHEME,
            fetch=lambda *_: {'epic': epic, 'directive_sha256': sha},
            display=False)
        if not getattr(computed, 'ok', False):
            return False
        content = computed.content_id
        for answer in DIRECTIVE_REQUEST_OPTIONS:
            outcome = dc.find_decision(reader, epic, DIRECTIVE_REQUEST_TYPE,
                                       DIRECTIVE_REQUEST_SCHEME, content,
                                       answer, minimum=(
                                           'enforced' if self._managed
                                           else 'cooperative'))
            if not getattr(outcome, 'ok', False):
                if outcome.code != dc.NO_DECISION:
                    return False
                continue
            record = outcome.record
            # A known limit (review of 6b-C, for 6b-F): `find_decision`
            # gives the latest decision only. When it does not count for
            # this episode (two terminal runs while fleetd was down, the
            # later one shown an older episode), an earlier one that would
            # count is not searched for; the person runs the command again.
            if not self._dc_counts(record, episode):
                continue
            if answer == 'confirm':
                if self._dc_confirm(epic, episode, sha, record['seq']):
                    got['confirmed'].append(epic)
            else:
                self._dc_reject(epic, episode, record['seq'])
                got['rejected'].append(epic)
            return True
        return True

    def _dc_confirm(self, epic, episode, sha, decision_seq):
        """The confirm of `epic`'s episode: one `directive-effective` note
        (`how: confirmed`), applied in memory by the shared rule, the
        branch records of 3.8, the facts files of the epic's active
        children, one log line and one notice. False when the epic's
        pending episode is not that one any more."""
        jobs = []
        now = self._clock()
        with self._lock:
            entry = self.index.directive_entry(epic)
            pending = entry.get('pending') if entry is not None else None
            if (pending is None or pending.get('episode_seq') != episode
                    or pending['record']['sha256'] != sha):
                return False
            record = pending['record']
            old = entry['effective']
            ext = {'epic': epic, 'present': record['present'],
                   'fields': dict(record['fields']),
                   'extra': dict(record['extra']),
                   'sha256': record['sha256'], 'how': HOW_CONFIRMED,
                   'episode': episode, 'decision_seq': decision_seq}
            if isinstance(old, dict) and isinstance(old.get('sha256'), str):
                ext['previous'] = old['sha256']
            # Review of 6b-C (C-S1): the branch notes are queued before the
            # effective note. A crash between the two appends then leaves
            # the episode pending: the confirm is taken up again at the next
            # pass and the replacement, already in the ledger, is not
            # repeated (`value == facts.branch`). The other order lost the
            # replacement for good (the episode had ended).
            replaced = self._dc_branch_locked(epic, old, record,
                                              decision_seq, jobs)
            self._directive_note_locked('', TOPIC_DIRECTIVE_EFFECTIVE, ext,
                                        jobs)
            # The person's answer stands for a good fetch of the epic in
            # this process (B1-S2): the record confirmed is the one fleetd
            # fetched. So a hold whose epic no ticket names any more in the
            # tracker ends too (the 6b-B1 known limit).
            self._directive_good[epic] = now
            self.counts['directive_confirmed'] += 1
            after = self._directive_values_of_locked({epic})
        for job in jobs:
            self._queue_job(job)
        for tid in sorted(after):
            self._write_file(tid)
        self._log(f'directive of epic {epic}: a person confirmed the change '
                  f'of episode {episode} (decision {decision_seq}); its '
                  f'held children go on'
                  + (f'; branch record replaced for {len(replaced)} '
                     f'ticket(s)' if replaced else ''))
        with self._lock:
            self._directive_notice_locked(epic, (
                f'epic {epic}: a person confirmed its Branch Directive '
                f'change ({_directive_words(old)} to '
                f'{_directive_words(record)}). fleetd uses the new values '
                'now and its held children go on.'), now)
        self._wake.set()
        return True

    def _dc_branch_locked(self, epic, old, record, decision_seq, jobs):
        """Plan-6b 3.8: for a confirmed change whose new directive is
        present and whose Branch changed, each ticket of the index whose
        directive link names the epic and whose current epoch has a
        `branch` record gets a `confirmed` one (review of 6b-C, C-M1: not
        only the active ones; a done epoch's record is what a deferred
        merge reads, and a held child is not active after a restart): its
        own ticket branch, the new Branch as base and integration branch
        (as `resolve_branch_context` sets them from a directive). A
        directive removed replaces nothing (a stated limit).

        Round R: a ticket whose parent is now another epic is left alone
        (R-S1: the confirm does not count for it); so is one whose record's
        integration branch is not the old Branch (N1: a `--branch` run, or
        a record of another directive) and one whose epoch is done with its
        merge recorded by fleetd (N1). The notes wait in the index for the
        `directive-effective` note that applies them (N2,
        `FactsIndex.after_directive_note`); one already waiting from before
        a crash is not queued again. Lock held. Returns the tickets whose
        record is replaced."""
        new_view, old_view = _directive_view(record), _directive_view(old)
        if (new_view is None or not new_view[0] or not new_view[1]
                or (old_view is not None and old_view[1] == new_view[1])):
            return []
        branch = new_view[1]
        old_branch = old_view[1] if old_view is not None and (
            old_view[0]) else ''
        replaced = []
        for tid in sorted(self.index.tickets):
            facts = self.index.tickets[tid]
            link = facts.directive if facts is not None else None
            if not (isinstance(link, dict) and link.get('epic') == epic
                    and isinstance(facts.branch, dict)):
                continue
            if not directive_parent_ok(facts):
                self.counts['directive_branch_skipped'] += 1
                continue
            if (facts.branch.get('integration') or '') != old_branch or (
                    facts.terminal_gen is not None
                    and self._dc_merged_locked(tid, facts)):
                self.counts['directive_branch_skipped'] += 1
                continue
            value = branch_record(facts.branch.get('ticket'), branch, branch)
            if value is None or value == facts.branch:
                continue
            gen = self._generation.get(tid)
            ext = {'ticket': tid, 'fact': FACT_BRANCH, 'value': value,
                   'from': dict(facts.branch), 'source': SOURCE_CONFIRMED,
                   'generation': gen if _int_ok(gen) else None,
                   'position': None, 'epoch': facts.epoch,
                   'decision_seq': decision_seq}
            if self.index.wait_branch_confirmed(ext):
                jobs.append(Job('note', tid, {'topic': TOPIC, 'ext': ext}))
            self.counts['directive_branch_replaced'] += 1
            replaced.append(tid)
        return replaced

    def _dc_merged_locked(self, tid, facts):
        """Whether fleetd recorded a merge of `tid`'s pull request in the
        epoch of `facts` (round R, N1): a `merge-attempt` line of its own
        that says merged, of a generation past the epoch's floor. A person's
        merge fleetd did not make or observe is not known here (the record
        is then replaced, as before). Lock held."""
        floor = facts.floor_gen if _int_ok(facts.floor_gen) else -1
        for entry in (self.index.lines.get(tid, [])
                      + self._lines.get(tid, [])):
            line = entry.get('line') or ''
            gen = entry.get('generation')
            if (entry.get('kind') == cl.MERGE_ATTEMPT
                    and line.startswith(MERGED_LINES)
                    and _int_ok(gen) and gen > floor):
                return True
        return False

    def _dc_reject(self, epic, episode, decision_seq):
        """A reject of the episode, first seen in this process: one notice
        and one log line; the hold stays (plan-6b 6b-C)."""
        key = (epic, episode, decision_seq)
        with self._lock:
            if key in self._dc_rejects_told:
                return
            self._dc_rejects_told.add(key)
            self.counts['directive_rejected'] += 1
            self._directive_notice_locked(epic, (
                f'epic {epic}: a person rejected its Branch Directive change '
                f'(episode {episode}). Its children stay held until the '
                'directive is put back in the tracker, or a person confirms '
                'it after all.'), self._clock())
        self._log(f'directive of epic {epic}: a person rejected the change '
                  f'of episode {episode} (decision {decision_seq}); its '
                  'children stay held')

    # ── slice 5: the merge rule and the merge observation (D9, D12) ──

    def merge_facts(self, tid):
        """The control inputs of the merge rule for `tid` (slice 5, D9): a
        dict with `mode`, `class`, `outcomes`, `branch`, `prs_verified`,
        `pr_settled`, `directive` (slice 6b-D: `directive_values`, the
        same values the facts file carries) and `epoch_since` (when the
        current epoch began,
        ISO-8601 UTC `YYYY-MM-DDTHH:MM:SSZ`, '' when unknown: a pull
        request merged before it is not this epoch's), or None before the
        first ledger read of this
        process (nothing is known yet: a merge entry point then finds no
        pull request in the control set, and the merge waits). A ticket the
        index does not hold gives empty values. Never raises."""
        try:
            if not self._loaded_once:
                return None
            with self._lock:
                facts = self.index.tickets.get(tid)
                directive = self.index.directive_values(facts)
                # Round R (R-S1): the parent fleetd knows of, for the
                # merge's own check (`_control_directive_parent_ok`);
                # `confirmed` is gated by it already.
                directive['parent'] = directive_parent_of(facts)
                if facts is None:
                    return {'mode': '', 'class': '', 'outcomes': [],
                            'branch': None, 'branch_ext': None,
                            'prs_verified': [],
                            'pr_settled': {}, 'epoch_since': '',
                            'directive': directive, 'reviewed': []}
                return {'mode': facts.mode or '', 'class': facts.cls or '',
                        'directive': directive,
                        'outcomes': list(facts.outcomes),
                        'branch': (dict(facts.branch) if facts.branch
                                   else None),
                        'branch_ext': (dict(facts.branch_ext)
                                       if facts.branch_ext else None),
                        'prs_verified': list(facts.prs_verified),
                        'pr_settled': dict(facts.pr_settled),
                        'reviewed': reviewed_list(facts.reviewed),
                        'epoch_since': (facts.since if isinstance(
                            facts.since, str) and _ISO.match(facts.since)
                            else '')}
        except Exception as exc:  # noqa: BLE001
            self._log(f'merge facts of {tid} not read '
                      f'({type(exc).__name__}: {exc})')
            return None

    def reviewed_seen(self, tid, repo, number, commit, base, oid,
                      live_base, inactive_ok=False):
        """merge-at-reviewed-commit (D7, design E): fleetd's merge read the
        pull request's head commit `oid` and base `live_base` itself. When
        the stored `reviewed` fact is `unread` and of the same record
        `(commit, base)` the log names now, that read fills it in, as the
        reap's planned read would: `match` or `stale`. Nothing else is
        written: a fact already read stands, and a log record that differs
        from the stored one (a line rewritten after the review) is never
        taken; the merge then finds no match. `inactive_ok`: a retry of a
        deferred merge after the ticket's run ended (as `verify_for_use`).
        Returns the stored state when the fact is of this record, else ''.
        No read, so no budget. Never raises."""
        try:
            if not (self._loaded_once and isinstance(repo, str)
                    and _REVIEWED_REPO.match(repo) and _int_ok(number)
                    and 0 < number < 10 ** 9 and isinstance(commit, str)
                    and _SHA40.match(commit) and isinstance(base, str)
                    and _REVIEWED_BASE.match(base)):
                return ''
            with self._lock:
                facts = self.index.tickets.get(tid)
                if facts is None or (tid not in self._active
                                     and not inactive_ok):
                    return ''
                entry = facts.reviewed.get(reviewed_key(repo, number))
                if entry is None or (entry['commit'], entry['base']) != (
                        commit, base):
                    return ''
                if entry['state'] != REVIEWED_UNREAD:
                    return entry['state']
                epoch = facts.epoch
                review = entry.get('review')
                generation = self._generation.get(tid)
            return self._settle_reviewed(
                tid, epoch, reviewed_key(repo, number), commit, base,
                {'oid': oid, 'base': live_base}, generation, None,
                review=review, inactive_ok=inactive_ok)
        except Exception as exc:  # noqa: BLE001
            self._log(f'reviewed-commit fact for {tid} not recorded '
                      f'({type(exc).__name__}: {exc})')
            return ''

    def _settle_reviewed(self, tid, epoch, pair, commit, base, found,
                         generation, position, review=None,
                         inactive_ok=False):
        """Fill in one `unread` reviewed-commit fact from a read (D7):
        `match` when the read's head commit and base equal the stored
        record's, `stale` when they do not. Only the stored fact of the same
        record and review generation is filled in; a fact already read, or
        replaced by a later review, stands. A failed read (`found` not a
        dict) records nothing and returns ''. Nothing is recorded for a
        ticket that is not active or whose epoch changed during the read."""
        if not isinstance(found, dict):
            return ''
        state = (REVIEWED_MATCH if found.get('oid') == commit
                 and found.get('base') == base else REVIEWED_STALE)
        with self._lock:
            active = tid in self._active
            if not active and not inactive_ok:
                return ''
            facts = self.index.ticket(tid)
            if facts.epoch != epoch:
                return ''
            pair = reviewed_key(*pair)
            entry = facts.reviewed.get(pair)
            if entry is None or (entry['commit'], entry['base'],
                                 entry.get('review')) != (commit, base,
                                                          review):
                return ''
            if entry['state'] != REVIEWED_UNREAD:
                # The first read of a record stands: a `stale` is never
                # made `match` by a later read.
                return entry['state']
            job = self._store_reviewed_locked(
                tid, facts, epoch, pair, dict(entry, state=state),
                generation, position)
        self._queue_job(job)
        if active:
            self._write_file(tid)
        return state

    def verify_for_use(self, tid, repo, number, timeout=PR_READ_TIMEOUT,
                       inactive_ok=False):
        """Judge one pull request right before a merge entry point uses it
        (slice 5, D9 and D12): the merge, the feedback check, the
        merge-poll sweep. Returns `(code, found)`:

        - `(verified, None)`: the pair is in the control set already. No
          read is made; "verified" is not "merged": the caller reads the
          state and the head itself.
        - `(<settled code>, None)`: the pair stays out for the epoch
          (`PR_UNKNOWN`, `PR_BRANCH_CHANGED`, `PR_INTEGRATION`,
          `PR_NOT_OPEN`). No read.
        - `(<code>, found)`: fleetd read it now through the `pr-verify`
          helper (`found` is the read: head, base, cross, state, or None
          when it failed) and recorded what it found as `verify_pr` and
          `_settle_pr` do. A merge may use `found` as its live read.
        - `(PR_DROPPED, found)`: read, but the ticket went inactive or its
          epoch changed during the read, so nothing was recorded. Not a
          verdict: a merge entry point treats it as `PR_UNVERIFIED`.
        - `(PR_UNVERIFIED, None)`: nothing to judge by: the ledger is not
          read yet, no `branch` record, the pair is backing off after a
          failed read, the ticket's hourly read budget is spent, or no
          reader. The merge waits (no pause, no hold).

        The read counts in the ticket's PR_READS_PER_HOUR window like any
        other; a failed read starts the same back-off. `inactive_ok` lets
        the merge-poll sweep judge a ticket whose run has ended (no facts
        file is written for it). Never raises."""
        try:
            return self._verify_for_use(tid, repo, number, timeout,
                                        inactive_ok)
        except Exception as exc:  # noqa: BLE001
            self._log(f'pull-request check for {tid} failed '
                      f'({type(exc).__name__}: {exc})')
            return PR_UNVERIFIED, None

    def _verify_for_use(self, tid, repo, number, timeout, inactive_ok):
        if not self._loaded_once or self._pr_read is None:
            return PR_UNVERIFIED, None
        if not (isinstance(repo, str) and _REPO.match(repo)
                and _int_ok(number) and number > 0):
            return PR_UNVERIFIED, None
        pair = (repo, number)
        now = self._clock()
        with self._lock:
            if tid not in self._active and not inactive_ok:
                return PR_UNVERIFIED, None
            facts = self.index.tickets.get(tid)
            if facts is None:
                return PR_UNVERIFIED, None
            if pair in facts.prs_verified:
                return PR_VERIFIED, None
            if pair in facts.pr_settled:
                return facts.pr_settled[pair], None
            if not facts.branch:
                self.counts['pr_unverified'] += 1
                return PR_UNVERIFIED, None
            epoch = facts.epoch
            branch = dict(facts.branch)
            changed = [dict(r) for r in facts.branch_changed]
            in_bracket = pair in facts.prs_bracket
            key = (tid, epoch, pair)
            due = self._backoff.get(key)
            if due is not None and due[0] > now:
                return PR_UNVERIFIED, None
            window = self._read_times.setdefault(tid, collections.deque())
            while window and window[0] <= now - 3600:
                window.popleft()
            if len(window) >= PR_READS_PER_HOUR:
                if tid not in self._budget_told:
                    self._budget_told.add(tid)
                    self.counts['pr_budget_spent'] += 1
                return PR_UNVERIFIED, None
            window.append(now)
        captured = {}

        def reader(r, n, t):
            captured['found'] = self._pr_read(r, n, t)
            return captured['found']

        result = verify_pr(repo, number, branch, changed, read=reader,
                           timeout=timeout, in_bracket=in_bracket)
        found = captured.get('found')
        found = found if isinstance(found, dict) else None
        with self._lock:
            self.counts['pr_reads'] += 1
            if result.code == PR_UNVERIFIED:
                self.counts['pr_unverified'] += 1
                if due is None and key not in self._backoff and sum(
                        1 for k in self._backoff
                        if k[0] == tid) >= PR_BACKOFF_PAIRS:
                    self.counts['pr_backoff_over'] += 1
                else:
                    delay = (PR_BACKOFF_FIRST if due is None
                             else min(due[1] * 2, PR_BACKOFF_MAX))
                    self._backoff[key] = (now + delay, delay)
                return PR_UNVERIFIED, found
            self._backoff.pop(key, None)
            generation = self._generation.get(tid)
        settled = self._settle_pr(tid, epoch, pair, result, generation, None,
                                  inactive_ok=inactive_ok)
        if settled is False:
            return PR_UNVERIFIED, found
        if settled == SETTLE_DROPPED:
            # Not recorded: the ticket went inactive or its epoch changed
            # during the read. Never the read's own code (S8).
            return PR_DROPPED, found
        return result.code, found


    # ── appending ──

    def _append_all(self, deadline=None):
        appended = 0
        if self._refused:
            return 0
        while (self.state == 'ok' and not self._stop.is_set()
               and not self._late(deadline)):
            with self._lock:
                if not self._jobs:
                    break
                job = self._jobs[0]
            code = self._append(job)
            if code in ('done', 'skip'):
                with self._lock:
                    if self._jobs and self._jobs[0] is job:
                        self._jobs.popleft()
                self._release_plan(job)
                if code == 'done':
                    appended += 1
                    self.counts['appended'] += 1
                    seq = getattr(self.ledger, 'seq', None)
                    if _int_ok(seq):
                        with self._release_lock:
                            self._own_seqs.add(seq)
                            self._dc_own.add(seq)
                continue
            if code == 'unknown':
                job.check = True
            break
        return appended

    def _outcome(self, outcome_or_result):
        """'done', 'skip', 'retry', 'unknown' or 'fault' for an append."""
        code = outcome_or_result.code
        if getattr(outcome_or_result, 'duplicate', False):
            return 'skip'
        if getattr(outcome_or_result, 'ok', False) or (
                getattr(outcome_or_result, 'written', False)):
            return 'done'
        if code == lg.LEDGER_OUTCOME_UNKNOWN:
            return 'unknown'
        if code in (lg.LEDGER_BUSY, lg.LEDGER_WRITE_FAILED):
            self._retry_code = code
            return 'retry'
        if code == lg.LEDGER_UNAVAILABLE or (self.ledger is not None
                                             and self.ledger.fault):
            self._fault(self.ledger.fault or code)
            return 'fault'
        self.counts['refused'] += 1
        self._log(f'record refused ({code})')
        return 'skip'

    def _seen(self, job):
        """After LEDGER_OUTCOME_UNKNOWN: whether the record is in the
        ledger after all (read again, by its intent id)."""
        ledger = self.ledger
        found = ledger.run_locked(
            lambda: lg.scan(ledger.root, head_seq=ledger.seq,
                            keep=lg.KEEP_TO_HEAD))
        if isinstance(found, lg.Result) or found.error:
            return None
        for record in found.records:
            ext = record.get('ext') or {}
            if isinstance(ext, dict) and ext.get('intent') == job.intent:
                return True
        return False

    def _append(self, job):
        if job.check:
            seen = self._seen(job)
            if seen is None:
                return 'retry'
            job.check = False
            if seen:
                return 'skip'
        try:
            if job.kind == 'note':
                return self._append_note(job)
            if job.kind == 'spawn':
                return self._append_spawn(job)
            if job.kind == 'plan':
                return self._append_plan(job)
            if job.kind == 'human':
                return self._append_human(job)
            if job.kind == 'request':
                return self._append_request(job)
        except Exception as exc:  # noqa: BLE001 - a job never stops the drain
            self.counts['append_errors'] += 1
            self._log(f'{job.kind} record for {job.tid} failed '
                      f'({type(exc).__name__}: {exc})')
        return 'skip'

    def _append_note(self, job):
        ext = dict(job.data['ext'])
        ext['intent'] = job.intent
        result = self.ledger.append('note', {'topic': job.data['topic']}, ext)
        code = self._outcome(result)
        if code == 'done' and job.data['topic'] == TOPIC_DIRECTIVE:
            # Slice 6b-B1: the episode id is this note's seq.
            self._directive_seq(job.data['ext'],
                                getattr(self.ledger, 'seq', None))
        if code == 'done':
            with self._lock:
                self.index.intents.add(job.intent)
                if job.notice and (job.notice_force or job.tid
                                   not in self.index.branch_told):
                    self.index.branch_told.add(job.tid)
                    self._notices.append((job.tid, job.notice))
        return code

    def _append_request(self, job):
        """The change episode's `directive-change` request (decision 3.9),
        for the epic as its ticket, content `directive-v1` (the epic and
        the pending record's hash) through a control-side `fetch` that
        returns that record. Skipped once the epic no longer has that
        pending record (a put-back, a tightening or a newer episode, which
        queues its own). `create_request` supersedes the epic's open
        request, and repeats nothing for the same content."""
        epic, sha = job.data.get('epic'), job.data.get('sha')
        with self._lock:
            pending = self.index.directive_pending(epic)
            if pending is None or pending['record']['sha256'] != sha:
                return 'skip'

        def fetch(_ticket, _type, _scheme):
            return {'epic': epic, 'directive_sha256': sha}

        def compute():
            return cid.compute(epic, DIRECTIVE_REQUEST_TYPE,
                               DIRECTIVE_REQUEST_SCHEME, fetch=fetch,
                               display=False)

        outcome = dc.create_request(
            self.ledger, epic, DIRECTIVE_REQUEST_TYPE, compute,
            DIRECTIVE_REQUEST_QUESTION, list(DIRECTIVE_REQUEST_OPTIONS),
            ttl=DIRECTIVE_REQUEST_TTL)
        code = self._outcome(outcome)
        if code == 'done' and not getattr(outcome, 'duplicate', False):
            with self._lock:
                self.counts['directive_requests'] += 1
        return code

    def _plan_of(self, job):
        """The job's plan computation: the one taken at its boundary, else
        (a late or restored job) the plan now. None without a plan."""
        computed = job.plan if job.plan is not None else (
            self._plan_snapshot(job.tid))
        if computed is None or not getattr(computed, 'ok', False):
            return computed, None
        return computed, computed.content_id

    def _append_spawn(self, job):
        position, generation = job.spawn
        if job.plan_known:
            plan_id = job.plan_id
        else:
            _computed, plan_id = self._plan_of(job)
        fetched = {'ticket': job.tid, 'position': position,
                   'plan_id': plan_id}
        ext = {'intent': job.intent}
        if job.data.get('late'):
            ext['late'] = True
        outcome = dc.record_policy(
            self.ledger, job.tid, 'phase-spawn',
            lambda: cid.compute(job.tid, 'phase-spawn', 'position-v1',
                                fetch=lambda *_: dict(fetched),
                                display=False),
            'phase-dispatch', generation=generation, position=position,
            ext=ext)
        code = self._outcome(outcome)
        if code == 'done':
            with self._lock:
                self.index.spawns.setdefault(job.tid, {})[
                    (position, generation)] = plan_id
                self.index.last_spawn_gen[job.tid] = max(
                    generation, self.index.last_spawn_gen.get(job.tid, 0))
                self.index.intents.add(job.intent)
        return code

    @staticmethod
    def _note_of(job, data):
        """The note a job is recorded as, under the job's own intent:
        `_seen` looks for that one after `LEDGER_OUTCOME_UNKNOWN`."""
        note = Job('note', job.tid, data)
        note.intent = job.intent
        return note

    def _append_human(self, job):
        """A person's manifest approval the gate accepted: look for the
        person's terminal decision for this plan (`find_decision` never
        returns a note). Found: `CONTROL_APPROVAL=human`. Not found: one
        `approval-observed` note, and `human-observed` stays (D5)."""
        tid = job.tid
        _computed, plan_id = self._plan_of(job)
        found = None
        if plan_id is not None:
            outcome = dc.find_decision(self.ledger, tid, 'plan-approval',
                                       'plan-v1', plan_id, 'approve')
            if getattr(outcome, 'ok', False):
                found = outcome.record
            elif outcome.code != dc.NO_DECISION:
                return self._outcome(outcome)
        if found is not None:
            with self._lock:
                facts = self.index.ticket(tid)
                if facts.epoch == job.data.get('epoch'):
                    facts.approval = (HUMAN, plan_id)
            self._write_file(tid)
            return 'skip'
        return self._append_note(self._note_of(job, {
            'topic': TOPIC_APPROVAL_OBSERVED,
            'ext': {'ticket': tid, 'rule': job.data.get('rule'),
                    'plan_id': plan_id,
                    'generation': job.data.get('gen')}}))

    def _append_plan(self, job):
        tid = job.tid
        computed, plan_id = self._plan_of(job)
        with self._lock:
            facts = self.index.ticket(tid)
            latest, epoch = facts.policy_plan, facts.epoch
            mode, cls = facts.mode, facts.cls
            unreleased = facts.open_unreleased()
        rule = job.data['rule']
        if job.data.get('check_only'):
            # At a spawn past the gate (D4, T92): only when the plan moved
            # since the latest policy approval, and only when fleetd's rule
            # still gives `policy` (else a person's approval stands, and
            # Phase 10 judges its drift). Re-derives a gate record a crash
            # lost when there is none yet. An unreleased key keeps it from
            # moving, as in `_prepare_now` (round 2 of the slice 4b
            # review): a rebuild never adopts a plan the file did not.
            if unreleased:
                return 'skip'
            notes = read_notes(tid, self._repos_root(tid),
                               self._tickets_root(tid))
            count = open_count(notes) if notes is not None else None
            if approval_need(cls, mode, open_human_for_need(
                    cls, mode, count)) != POLICY:
                return 'skip'
            if plan_id is None or plan_id == latest:
                return 'skip'
            if latest is None:
                rule = 'entry-gate'
        if plan_id is None:
            if job.data.get('check_only'):
                return 'skip'
            return self._append_note(self._note_of(job, {
                'topic': TOPIC_PLAN_UNREADABLE,
                'ext': {'ticket': tid, 'rule': rule,
                        'generation': job.data.get('gen')}}))
        ext = {'intent': job.intent, 'epoch': epoch}
        if job.data.get('check_only') and rule == 'entry-gate':
            ext['late'] = True
        outcome = dc.record_policy(
            self.ledger, tid, 'plan-approval', lambda: computed,
            rule, generation=job.data.get('gen'),
            position=job.data.get('pos'), ext=ext,
            repeat_by=('scheme', 'content_id', 'answer', 'generation'))
        code = self._outcome(outcome)
        record = getattr(outcome, 'record', None)
        if code in ('done', 'skip') and isinstance(record, dict) and (
                record.get('content_id')):
            # A duplicate (the same plan approved at this generation
            # already) still is this epoch's policy approval (S2).
            with self._lock:
                facts = self.index.ticket(tid)
                if facts.epoch == epoch:
                    facts.policy_plan = record['content_id']
                    if (facts.approval is not None
                            and facts.approval[0] == POLICY):
                        # The approval names the latest policy record for
                        # the plan as it is now (a plan A, then B, then A
                        # again names A's latest record, never a stale id).
                        facts.approval = (POLICY, record['content_id'])
                if code == 'done':
                    self.index.intents.add(job.intent)
            self._write_file(tid)
        return code

    # ── facts files ──

    def _facts_path(self, tid):
        return os.path.join(self.facts_dir, f'{tid}{FACTS_SUFFIX}')

    def _facts_dir_ok(self):
        """Make the facts directory when absent; refuse a link or a
        non-directory at its name (one line)."""
        try:
            if os.path.islink(self.facts_dir):
                raise OSError('a link')
            if not os.path.isdir(self.facts_dir):
                os.makedirs(self.facts_dir, mode=0o755, exist_ok=True)
            self._file_problem = None
            return True
        except OSError as exc:
            problem = str(exc)
            if problem != self._file_problem:
                self._file_problem = problem
                self._log(f'facts directory not usable ({problem})')
            return False

    def _render_locked(self, tid):
        facts = self.index.tickets.get(tid)
        return render(
            facts, STATE_OK if self._loaded_once else STATE_UNAVAILABLE,
            rev=self._rev.get(tid, 0), generation=self._generation.get(tid),
            position=self._position.get(tid, ''),
            running=self._running.get(tid, False),
            directive=self.index.directive_values(facts),
            enforced=self._managed)

    def _write_file(self, tid):
        """Rewrite the facts file of an active ticket. A file that was
        missing although the ticket is active is noted once (F1)."""
        with self._lock:
            if tid not in self._active:
                return
            self._rev[tid] = self._rev.get(tid, 0) + 1
            text = self._render_locked(tid)
        path = self._facts_path(tid)
        with self._file_lock:
            if not self._facts_dir_ok():
                return
            missing = (self._rev[tid] > 1 and not os.path.lexists(path))
            # The writer answers with a result; it does not raise.
            try:
                problem = None
                result = wf.write_atomic_path(path, text, mode=0o644)
                if not result.ok:
                    problem = str(result.reason)
            except Exception as exc:  # noqa: BLE001
                problem = type(exc).__name__
            if problem is not None:
                self.counts['file_write_failed'] += 1
                if tid not in self._file_unwritten:
                    self._file_unwritten.add(tid)
                    self._log(f'facts file {path} not written ({problem}); '
                              'the older file stays')
                return
            self._file_unwritten.discard(tid)
        if missing:
            self._queue_job(Job('note', tid, {
                'topic': TOPIC_FILE_MISSING,
                'ext': {'ticket': tid}}))

    def _remove_file(self, tid):
        with self._file_lock:
            self._file_unwritten.discard(tid)
            path = self._facts_path(tid)
            # The remover answers with a result too.
            try:
                problem = None
                if os.path.lexists(path):
                    result = wf.remove_path(path)
                    if not result.ok:
                        problem = str(result.reason)
            except Exception as exc:  # noqa: BLE001
                problem = type(exc).__name__
            if problem is not None:
                self.counts['file_remove_failed'] += 1
                self._log(f'facts file {path} not removed ({problem}); '
                          'the file stays')
