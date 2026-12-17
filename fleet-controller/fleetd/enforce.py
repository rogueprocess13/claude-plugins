"""The rule of control enforcement: may this step start a worker?

Programme Phase 10 of the trusted control plane (control-enforcement,
slice E1). Pure functions: values in, one answer out. Nothing here reads a
file, a clock, the ledger or the store, and nothing raises; the callers
gather the values (`facts.Recorder.judge_inputs`, `decisions.standing`).

**In force only in a managed deployment** (`assurance.load`: a trusted file
with `managed` true). A deployment file that is there and cannot be trusted
counts as managed for every refusal (`strict`). With no file, or a two-user
file that is not managed, fleetd asks nothing here.

The guard in the supervisor's `spawn_phase` and `spawn_router_aux` asks
`judge` and `judge_aux` before every fork and accepts `SPAWN` only. fleetd's
merge asks `merge_code`, and everything asks `ready` (slice E2a). The
supervisor asks `judge` before that too (`_judge_locked`, slice E2c), and
there it writes the policy decision, holds or goes a step back.

The whole table is a fixture, `tests/fixtures/enforce-table.tsv`; a row
changes there and here together.

In mode `auto` no answer depends on the class: the mode never waits for a
person because of a class, a score, an outcome or a risk. Only an open
question or a person's "no" stops it.
"""

from collections import namedtuple

from fleetd import assurance

#: False until every reader and writer of the rule is in place (slice E4).
#: While it is False a managed deployment fails its self-check
#: (`ENFORCEMENT_INCOMPLETE`), so a half-built version starts nothing.
COMPLETE = False

# ── Words ───────────────────────────────────────────────────────────────────

SPAWN, POLICY, HOLD, BACK, WAIT = 'spawn', 'policy', 'hold', 'back', 'wait'
STOP = 'stop'
PERSON = 'person'
#: `arg`: '' for SPAWN and POLICY, a hold reason, a step id, a wait code or
#: the code of the stop.
Answer = namedtuple('Answer', 'kind arg')

HOLD_REASONS = ('question-open', 'approval-missing', 'approval-stale',
                'approval-rejected', 'approval-unclear')
#: The code of the one `STOP`, and how many reconcile workers may fail to
#: work through the same decisions of persons before it.
RECONCILE_NOT_FINISHED = 'RECONCILE_NOT_FINISHED'
RECONCILE_TRIES = 2
# From `FACTS_PENDING` on they are given by the callers, not by `judge`.
WAIT_CODES = ('NOTES_UNREADABLE', 'PLAN_UNREADABLE', 'PLAN_NOT_SHOWABLE',
              'NO_START_RECORD', 'JUDGE_INPUT',
              'FACTS_PENDING', 'SPAWN_NOT_RECORDED', 'DECISION_NOT_RECORDED',
              'HOLD_STATE_UNKNOWN', 'FILES_NOT_PLACED',
              'NOT_READY',     # `ready` said no between the pass and the fork
              'STEP_NOT_STORED',  # where it goes on is in memory only
              'JUDGE_AGAIN')   # the guard got another answer than `SPAWN`
#: A detail of `PLAN_UNREADABLE` that starts with this names two openspec
#: changes of a ticket that must have one.
SEVERAL_CHANGES = 'changes.'
#: The wait codes that go away without a person: tried again every cycle.
BRIEF_CODES = ('FACTS_PENDING', 'HOLD_STATE_UNKNOWN', 'NOT_READY',
               'STEP_NOT_STORED', 'JUDGE_AGAIN')
#: Why fleetd's merge waits. Neither ages: the merge happens when the cause
#: is gone, however long that takes.
MERGE_WAITS = ('NOT_READY', 'QUESTION_OPEN')

#: The steps that write the plan and the questions: nothing to ask yet.
PLAN_STEPS = ('STEP_1', 'STEP_1_5', 'STEP_2', 'STEP_2_2')
#: The steps after the implement step.
FREE_STEPS = ('STEP_4_5', 'STEP_4_6', 'PR_ITERATE', 'STEP_5', 'STEP_5_5',
              'STEP_6')
#: Every step that starts a worker.
WORKER_STEPS = PLAN_STEPS + ('STEP_3_5', 'STEP_4') + FREE_STEPS

Inputs = namedtuple('Inputs', [
    'step',          # step id of the dispatch table, no sub-step
    'mode',          # 'auto' | 'semi-auto' | 'manual' | ''
    'cls',           # 'simple' | 'complex' | ''
    'open',          # 'none' | 'some' | 'unknown'
    'person',        # 'none' | 'yes' | 'no' | 'untied'
                     # the latest person's decision on the plan
    'person_run',    # 'this' | 'earlier' | ''   '' when `person` is 'none'
    'person_plan',   # 'same' | 'changed' | ''
    'policy',        # 'none' | 'same' | 'changed'
                     # the latest policy approval of this run
    'plan',          # 'ok' | 'unreadable' | 'too-large'   now, on disk
    'step4',         # a STEP_4 spawn record in this run
    'no_after',      # the latest person decision is a "no" and later than
                     # the latest STEP_4 record of this run
    'reconciled',    # a STEP_3_5 worker of this run was given the
                     # latest person decision
    'unread',        # 'none' | 'again' | 'over'   a STEP_3_5 worker of this
                     # run was started for a decision that no worker which
                     # fleetd saw finish has worked through, or before the
                     # first STEP_4 there is such an answer; 'over': as many
                     # as may try did
])

#: Every value an input may have. `step` is checked by the rule itself.
VALUES = {
    'mode': ('auto', 'semi-auto', 'manual', ''),
    'cls': ('simple', 'complex', ''),
    'open': ('none', 'some', 'unknown'),
    'person': ('none', 'yes', 'no', 'untied'),
    'person_run': ('this', 'earlier', ''),
    'person_plan': ('same', 'changed', ''),
    'policy': ('none', 'same', 'changed'),
    'plan': ('ok', 'unreadable', 'too-large'),
    'step4': (True, False),
    'no_after': (True, False),
    'reconciled': (True, False),
    'unread': ('none', 'again', 'over'),
}


def _wait(code):
    return Answer(WAIT, code)


# ── The rule ────────────────────────────────────────────────────────────────

def need(mode, cls, person):
    """Whose decision the plan needs, `POLICY` or `PERSON`. Asked only
    when no question is open."""
    if person in ('no', 'untied'):
        return PERSON
    if mode == 'auto':
        return POLICY
    if mode == 'semi-auto' and cls == 'simple':
        return POLICY
    return PERSON


def judge(i):
    """May the step `i.step` start its worker now? An `Answer`.

    `SPAWN`; `POLICY`: write a policy approval, then ask again; `HOLD`: ask
    a person; `BACK`: run that step instead; `WAIT`: nothing to ask, try
    again later; `STOP`: end the run, and a person starts it again."""
    if any(not any(value is known or (isinstance(value, str)
                                      and value == known)
                   for known in VALUES[name])
           for name, value in zip(i._fields, i) if name != 'step'):
        return _wait('JUDGE_INPUT')
    if i.step not in WORKER_STEPS:
        return _wait('JUDGE_INPUT')
    if i.step in PLAN_STEPS:
        return Answer(SPAWN, '')
    if i.open == 'some':
        return Answer(HOLD, 'question-open')
    if i.open != 'none':
        return _wait('NOTES_UNREADABLE')
    # Before every step that builds on the plan, and in every mode: what a
    # person said is worked through, or nothing is built.
    if i.unread == 'over':
        return Answer(STOP, RECONCILE_NOT_FINISHED)
    if i.step == 'STEP_3_5':
        return Answer(SPAWN, '')
    if i.unread == 'again':
        return Answer(BACK, 'STEP_3_5')
    if i.step == 'STEP_4':
        answer = _judge_implement(i)
        if answer.kind == HOLD and i.plan == 'too-large':
            # A person cannot be asked about a text that is not shown whole.
            return _wait('PLAN_NOT_SHOWABLE')
        return answer
    if not i.step4:
        return Answer(BACK, 'STEP_3')
    if i.no_after:
        return Answer(BACK, 'STEP_3_5')
    return Answer(SPAWN, '')


def _judge_implement(i):
    """`STEP_4`, the one step that turns a plan into code."""
    if i.plan == 'unreadable':
        return _wait('PLAN_UNREADABLE')
    if i.person == 'no':
        if i.person_run == 'this' and not i.reconciled:
            return Answer(BACK, 'STEP_3_5')
        return Answer(HOLD, 'approval-rejected')
    if i.person == 'untied':
        return Answer(HOLD, 'approval-unclear')
    yes_now = i.person == 'yes' and i.person_run == 'this'
    if yes_now and i.person_plan == 'same':
        return Answer(SPAWN, '')
    if need(i.mode, i.cls, i.person) == POLICY:
        return Answer(SPAWN if i.policy == 'same' else POLICY, '')
    return Answer(HOLD, 'approval-stale' if yes_now else 'approval-missing')


def judge_aux(kind, started, spawned):
    """An aux worker: the inspector follows a phase, so it needs a spawn
    record of the run; the prescan may run before the first phase, so it
    needs the start record only."""
    if (kind == 'inspector' and spawned is True) or (
            kind == 'prescan' and started is True):
        return Answer(SPAWN, '')
    return _wait('NO_START_RECORD')


def merge_code(ready_ok, mode, open_):
    """Why fleetd must not merge now, or ''."""
    if ready_ok is not True:
        return 'NOT_READY'
    if open_ != 'none':
        return 'QUESTION_OPEN'
    if mode != 'auto':
        return 'PERSON_MERGES'
    return ''


# ── Who begins a run ────────────────────────────────────────────────────────

#: kind: 'go' (go on), 'record' (write a start record for run `epoch`, then
#: go on) or 'drop' (the entry starts nothing).
Start = namedtuple('Start', 'kind epoch')

_TS_FORM = 'dddd-dd-ddTdd:dd:ddZ'


def timestamp_ok(text):
    """`YYYY-MM-DDTHH:MM:SSZ`, so that two of them compare as text."""
    return (isinstance(text, str) and len(text) == len(_TS_FORM)
            and all(char in '0123456789' if form == 'd' else char == form
                    for char, form in zip(text, _TS_FORM)))


#: Reasons of fleetd's own entries that only finish what the run began: a
#: merge that waits, the rest of a reap. They may come after the run's
#: `done` and are never dropped for want of a person.
CONTINUE_REASONS = ('merge-waits', 'reap-resume')


def start_rule(by, entry_ts, start, epoch, done, ledger_ts, done_ts=''):
    """What a queue entry may do: only a person begins a run or goes on
    with one again, and one entry does it once.

    'record': write a start record first. 'go': go on with the run. 'drop':
    nobody started it. 'refuse': a person's entry that is not the one of the
    latest start record and cannot be a start either: the person is told.

    `by`: the entry's value ('person' or ''). `entry_ts`: its timestamp.
    `start`: the ticket's latest start record (`{'epoch', 'entry'}`) or
    None. `epoch`: the facts' run number. `done`: that run is done.
    `ledger_ts`: the time of the ledger's first record: an older entry is
    a click made for another ledger. `done_ts`: when the run was done, or
    '': an older entry was meant for that run, not for a new one."""
    fresh = (by == PERSON and timestamp_ok(entry_ts)
             and timestamp_ok(ledger_ts) and entry_ts >= ledger_ts
             and not (start and entry_ts <= start.get('entry', ''))
             and not (done and timestamp_ok(done_ts) and entry_ts < done_ts))
    if fresh:
        return Start('record', epoch if start and not done else epoch + 1)
    if by == PERSON and (not timestamp_ok(entry_ts)
                         or start and entry_ts != start.get('entry')):
        return Start('refuse', epoch)
    if start and not done:
        return Start('go', epoch)
    return Start('drop', epoch)


# ── Ready, and the level of a record ────────────────────────────────────────

Ready = namedtuple('Ready', 'ok code')


def strict(deployment):
    """Managed, or a deployment file that is there and cannot be trusted:
    its mark cannot be read, so the strict side is taken."""
    return bool(deployment.managed) or deployment.state == assurance.BAD


def ready(deployment, self_check, recorder):
    """May fleetd write a decision, start a worker, merge or close now?
    Always yes when not `strict`."""
    if not strict(deployment):
        return Ready(True, '')
    if deployment.state == assurance.BAD:
        return Ready(False, 'DEPLOYMENT_NOT_TRUSTED')
    if self_check is None or not self_check.passed:
        return Ready(False, 'SELF_CHECK_FAILED')
    if recorder is None:
        return Ready(False, 'RECORDER_MISSING')
    if not recorder.usable():
        return Ready(False, 'LEDGER_NOT_USABLE')
    return Ready(True, '')


def record_level(deployment):
    """The ledger's `assurance` function for this deployment. From the file
    alone, never from the self-check: a failed check makes fleetd refuse,
    it never makes it write at a lower level."""
    level = ('enforced' if deployment.state == assurance.TRUSTED
             and deployment.managed else 'cooperative')
    return lambda: level


def not_enforced(records):
    """Whether a ledger's records cannot be the base of enforced ones: the
    first record, or any decision or policy record, is below `enforced`.
    Other records are not looked at."""
    return any((number == 0 or record.get('kind') in ('decision', 'policy'))
               and record.get('assurance') != 'enforced'
               for number, record in enumerate(records))
