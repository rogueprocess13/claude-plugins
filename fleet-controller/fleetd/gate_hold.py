"""Gate-hold reconciliation for fleetd (design.md D14, task 4.14).

A ticket that fails its approval gate is **parked as a row**, not as a
process. `tickets.held` is set, dispatch stops, and nothing stays alive.
That is what makes an indefinite wait for a human survivable across a fleetd
restart — and it is the property that ruled out execution engines which cannot
pause. D1 rejects native dynamic workflows on exactly this ground, so the pause
has to actually be a row for the rejection to be consistent.

Three things here are decisions rather than mechanics:

* **`gate-check.sh` stays the only authority on "is this approved".**
  This module re-runs `--mode entry`, the same check that set the hold, and
  reads its exit code. It never inspects a label itself. A second evaluator is
  a second thing that can disagree about whether a ticket is approved, and the
  disagreement would be invisible — both would look right in isolation.

* **`--mode entry`, not `--mode reapprove`.** They sound interchangeable and
  are not. `reapprove` writes `META|gate-stop|fail|APPROVAL_REVOKED` on any
  non-pass (`gate-check.sh:641`), so polling a held ticket with it would
  gate-stop a ticket whose human simply has not looked at it yet. `entry`
  returns 1 for "still held" — a non-event — and is also the check that knows
  how a hold is legitimately cleared: an approval fact in the local manifest,
  written by /ticket-approve on a complex ticket (`gate-check.sh` Checks
  2.8b/2.8c/4).

  The one exception is a hold the reapprove gate itself set
  (`REAPPROVE_HOLD_REASONS`, GitHub #820): its release rule is the
  reapprove gate's, so its probe runs `--mode reapprove`
  (`run_reapprove_gate`). That is safe there because such a hold exists
  only after the manifest recorded an approval at Ready, so
  `APPROVAL_REVOKED` fires only when the approval was really withdrawn
  (reject or re-claim), never for a person who has not looked yet. `entry`
  would judge the wrong thing for it: the entry gate re-runs Checks 1-5
  over the whole ticket instead of asking "has a person approved the
  amended plan".

* **A poll that changes nothing writes nothing.** `entry` logs a
  `GATE|gate|fail|held: …` line every time it holds. Run on its own cadence
  against a ticket waiting over a weekend, that is a few hundred identical
  lines in the pipeline log — and the pipeline log is what `detect-resume.sh`,
  the detectors and the OTel exporter all read. So the check runs against a
  scratch log, and its lines are appended to the real one only when the answer
  changed: released, or gate-stopped. The scratch log starts as a copy of the
  real one (#529): the gate reads the ticket's own artifact, autonomy and
  complexity lines from the log it is handed, and an empty scratch made it
  default every artifact to `simple-fix` and gate-stop every held complex
  ticket on COMPLEXITY_ARTIFACT_MISMATCH. Only the lines the probe added
  beyond that copy are returned.

* **A gate-stop is recorded once per hold.** A `GATE_STOP` leaves the row
  held — the ticket is waiting on a human either way — so without a guard
  every later pass re-probed and re-appended the same gate-stop pair (#529:
  ~350 times for one ticket). The supervisor's gate-stop marker names the
  hold's `hold_id` (`gate_stop_marker_msg`), and `reconcile_hold` skips the
  probe entirely while a marker for this hold, written at or after its
  `held_at`, is in the log.

* **A gate that could not run is not a gate that held.** `UNAVAILABLE` is a
  fourth result alongside `release`/`hold`/`gate-stop`, returned for a probe
  timeout, an undocumented exit code, or a `hold_kind` with no registered
  predicate. It leaves the row untouched and is never collapsed into `hold`:
  a genuine hold is evidence a human has not acted and may legitimately feed
  an escalation clock, while `UNAVAILABLE` is evidence of nothing — an hour
  of API downtime must not look like an hour of human silence. It is also
  never a `release` (resuming on a premise nothing evaluated) or a
  `gate-stop` (killing a ticket over a missing feature rather than an unmet
  condition).

The release predicate is selected by the row's `hold_kind` (design.md D6).
`'gate'` maps to `run_entry_gate` below, unchanged; `'human'`
(human-hold-protocol) maps to `_reconcile_human_hold`, which reads Linear
comments instead of re-running a bash gate. Any other kind resolves to
`UNAVAILABLE` — reserved for a future kind (`external`/`deploy`) with no
predicate registered yet.

Stdlib only.
"""

import json
import os
import re
import subprocess
import sys
import tempfile
import time
from collections import namedtuple
from datetime import datetime, timezone
from pathlib import Path

from fleetd import control_lines as _control_lines
from fleetd import helper as _helper
from fleetd import phase_dispatch
from fleetd import worker_file

# Exit codes of `gate-check.sh --mode entry`, per the dispatch table's
# `STEP_2_5.bash.exit_codes`.
GATE_ENTRY_PASS = 0
GATE_ENTRY_HELD = 1
GATE_ENTRY_STOP = 2

# The step a released hold dispatches: gate reconcile, which is also where the
# `RECONCILE_CYCLE` cap lives.
GATE_RECONCILE_STEP = 'STEP_3_5'

# `gate-held` reasons `gate-check.sh --mode reapprove` emits (GitHub #820):
# the amended plan needs a person's approval, or a person's approval is of
# a plan that changed since. A row carrying one of these as `hold_reason`
# is probed with `--mode reapprove`, which returns the same 0/1/2 exit
# codes as the entry gate (released / still held / APPROVAL_REVOKED).
REAPPROVE_HOLD_REASONS = frozenset(
    {'reapprove-needs-human', 'reapprove-plan-changed'})

RELEASE = 'release'
HOLD = 'hold'
GATE_STOP = 'gate-stop'
UNAVAILABLE = 'unavailable'

# The 'human' predicate's own two extra results, folded into the four above
# by _reconcile_human_hold: ANSWERED -> RELEASE, NOT_ANSWERED -> HOLD,
# UNAVAILABLE is shared.
ANSWERED = 'answered'
NOT_ANSWERED = 'not_answered'

DEFAULT_RECONCILE_INTERVAL_SECS = 300
DEFAULT_HOLD_MAX_ATTEMPTS = 3

GateHoldDecision = namedtuple(
    'GateHoldDecision',
    'action tid cycle exit_code gate_stop_code position detail '
    'hold_id hold_generation',
    defaults=('', 0),
)
GateHoldDecision.__doc__ = """What to do with one held ticket, right now.

action   — 'release' (the hold is over; the caller clears the row, see
           below for what starts the ticket), 'hold' (nothing changed,
           evidence a human has
           not yet acted), 'gate-stop', or 'unavailable' (the release
           predicate could not run or did not answer — evidence of nothing,
           and never collapsed into 'hold': see the module docstring on
           UNAVAILABLE).
cycle    — the reconcile cycle this decision belongs to.
position — where dispatch had reached when the hold was set; what a release
           resumes from. fleetd recorded it as dispatch happened, so it is
           known rather than reconstructed (design.md D7).
hold_id / hold_generation — carried from the row so the caller can release
           with store.release_hold's compare-and-swap guard.

What follows a release is the caller's (`Supervisor._hold_reconcile_pass`),
and it differs by kind. Nothing here starts a worker.
  managed, every kind — the ticket is queued at `position` before the row
           is cleared.
  not managed, 'gate' — when the entry gate or the reapprove gate passed in
           this probe (`exit_code` is the gate's pass), one start is queued
           and the queue pass goes on at the stored position, but only when
           the manifest then records a person's approval, or a policy
           approval on a ticket in effective mode `auto`, no question to a
           person is open in the log, and fleetd started the ticket before
           (`Supervisor._gate_start_refusal`). Any other pass is released
           and not started: one notice tells the person to resume. A
           release with no probe (`exit_code` None: the ticket's own run
           already passed the gate, a person resumed it by hand) queues
           nothing and sends no notice.
  not managed, 'human' — a tracker comment released it. Nothing is queued:
           one notice tells the person to resume the ticket
           (`fleet-dispatch.sh <EPIC> --resume`).
"""


def reconcile_interval_secs():
    """Seconds between gate-hold reconciliation passes.

    Deliberately its own cadence rather than a step of the detection sweep.
    Detection reads local logs and runs often; a held-ticket re-check is a
    Linear round trip per held ticket (gate-check.sh's own state fetch, not an
    approval read — approval is a local manifest fact since
    tracker-approval-by-script). Tying them together would scale API traffic
    with the detection interval to no purpose — a human running
    /ticket-approve is not a sub-minute-latency event.
    """
    raw = os.environ.get('FLEET_GATE_RECONCILE_INTERVAL',
                         str(DEFAULT_RECONCILE_INTERVAL_SECS))
    try:
        value = int(raw)
    except (TypeError, ValueError):
        return DEFAULT_RECONCILE_INTERVAL_SECS
    return value if value > 0 else DEFAULT_RECONCILE_INTERVAL_SECS


def is_due(last_run_epoch, now=None, interval=None):
    """Whether a reconciliation pass is due. `None` means never run."""
    if last_run_epoch is None:
        return True
    now = time.time() if now is None else now
    interval = reconcile_interval_secs() if interval is None else interval
    return (now - last_run_epoch) >= interval


def run_entry_gate(tid, hb_log_file='', lib_dir=None, timeout=120,
                   log_file=''):
    """Run `gate-check.sh --mode entry` against a scratch log.

    See `_run_gate_probe` for the contract.
    """
    return _run_gate_probe(tid, 'entry', hb_log_file=hb_log_file,
                           lib_dir=lib_dir, timeout=timeout,
                           log_file=log_file)


def run_reapprove_gate(tid, hb_log_file='', lib_dir=None, timeout=120,
                       log_file=''):
    """Run `gate-check.sh --mode reapprove` against a scratch log.

    The probe for a hold the reapprove gate set (`REAPPROVE_HOLD_REASONS`).
    The approval rule stays in bash (`_gate_reapprove`): this only reads
    the exit code, the same way `run_entry_gate` does.
    """
    return _run_gate_probe(tid, 'reapprove', hb_log_file=hb_log_file,
                           lib_dir=lib_dir, timeout=timeout,
                           log_file=log_file)


def _run_gate_probe(tid, mode, hb_log_file='', lib_dir=None, timeout=120,
                    log_file=''):
    """Run `gate-check.sh --mode <mode>` against a scratch log.

    The scratch log is seeded with a copy of `log_file` (the ticket's real
    pipeline log) so the gate evaluates the same facts the in-session gate
    would (#529). Returns `(exit_code, log_lines)` — only the lines the gate
    added beyond that copy. The caller decides whether they reach the real
    pipeline log; see the module docstring on why a no-change poll must stay
    silent.

    An exit code that is not one of the gate's three documented values is
    reported as-is rather than coerced: a gate that could not run at all is a
    different fact from a gate that held, and collapsing them would strand a
    ticket in a hold no re-check could ever clear.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    script = lib / 'gate-check.sh'
    if not script.is_file():
        raise FileNotFoundError(f'gate-check.sh not found at {script}')

    with tempfile.TemporaryDirectory(prefix='fleetd-gate-') as tmp:
        scratch = Path(tmp) / f'{tid}-gate-probe.log'
        seed = ''
        if log_file:
            read = worker_file.log_text_path(log_file)
            seed = read.data if read.ok else ''
        if seed and not seed.endswith('\n'):
            seed += '\n'
        scratch.write_text(seed)
        try:
            proc = _helper.run_helper(
                'gate-check',
                ['bash', str(script), tid, str(scratch), str(hb_log_file),
                 '--mode', mode],
                capture_output=True, text=True, timeout=timeout,
            )
            code = proc.returncode
        except subprocess.TimeoutExpired:
            return None, []
        added = scratch.read_text()[len(seed):]
        lines = [ln for ln in added.splitlines() if ln.strip()]
    return code, lines


_GATE_STOP_CODE_RE = re.compile(r'[A-Z][A-Z0-9_]*\Z')


def _probe_gate_stop_code(lines):
    """The code of the last `META|gate-stop|fail|` line a gate probe added:
    the text before ` — `, when it is a plain code (`[A-Z][A-Z0-9_]*`). ''
    when there is no such line or its text is no code; the supervisor then
    writes its generic code."""
    for line in reversed(lines or []):
        fields = line.split('|', 4)
        if len(fields) == 5 and fields[1:4] == ['META', 'gate-stop', 'fail']:
            code = fields[4].split(' — ', 1)[0].strip()
            return code if _GATE_STOP_CODE_RE.match(code) else ''
    return ''


def gate_stop_marker_msg(code, hold_id):
    """The MSG field of the supervisor's `META|gate-stop|fail|` line for a
    reconcile gate-stop. `CODE — hold <hold_id>`: the code stays the prefix
    (`exit-path.sh` classifies `gate-stop:<CODE>*`), and the hold_id lets
    `_gate_stop_recorded_for_hold` make the stop one-shot per hold (#529).
    """
    msg = f'{code} — hold {hold_id}' if hold_id else str(code)
    return msg.replace('|', '/')


def _gate_stop_recorded_for_hold(log_file, hold_id, held_at, tid=''):
    """Whether the real log already carries this hold's reconcile gate-stop
    marker, written at or after the row's `held_at`. The `held_at` scope
    matters because gate-hold intake mints `hold_id` with attempt 0, so the
    same id can name a later hold on the same generation.
    """
    if not log_file or not hold_id:
        return False
    needle = f' — hold {hold_id}'
    # FLEET_CONTROL_FACTS (slice 7): only a stop fleetd recorded for this
    # hold counts; a marker line a worker wrote does not end the hold. A
    # hold from before fleetd recorded its lines is read from the log.
    noted = _control_lines.lines(tid, _control_lines.GATE_STOP)
    since = _control_lines.since()
    if noted is not None and since and held_at and held_at >= since:
        return any(entry.get('hold_id') == hold_id
                   and entry.get('line', '').endswith(needle)
                   and (not held_at or entry.get('at', '') >= held_at)
                   for entry in noted)
    with worker_file.LogLines(log_file) as log:
        for ln in log:
            parts = ln.rstrip('\n').split('|')
            if (len(parts) >= 5 and parts[1] == 'META'
                    and parts[2] == 'gate-stop' and parts[3] == 'fail'
                    and parts[4].endswith(needle)
                    and (not held_at or parts[0] >= held_at)):
                return True
    return False


def reconcile_hold(table, tid, ticket_row, log_file, hb_log_file='',
                   lib_dir=None, entry_gate=None, answer_probe=None,
                   reapprove_gate=None, facts_on=False, decision_probe=None,
                   fetch_probes=None):
    """Decide the fate of one held ticket, dispatched by its `hold_kind`.

    An unregistered kind resolves to `UNAVAILABLE` rather than a guess —
    never a `release` (a premise nothing evaluated) and never a `gate-stop`
    (killing a ticket over a missing feature). This is what let this
    module and `human-hold-protocol` ship in either review order without a
    window where a `'human'` row was mishandled (design.md D6) — `'human'`
    is registered now, but any future kind gets the same protection.

    `entry_gate` is the probe callable for the `'gate'` predicate;
    `answer_probe` is the probe callable for the `'human'` predicate. Both
    are injected so a test can drive every branch without a live gate or a
    Linear account, and both default to their real implementation
    (`run_entry_gate` / `probe_human_answer`) — every predicate receives
    both kwargs regardless of which one it actually uses.
    `reapprove_gate` is the `'gate'` predicate's probe for a reapprove hold
    (`REAPPROVE_HOLD_REASONS`), defaulting to `run_reapprove_gate`.
    `facts_on` is the caller's own answer to "does fleetd run with control
    facts on" (control-recorded-facts D7): True turns the gate predicate's
    log-plus-manifest shortcut off. It is never read from the environment,
    so a facts directory name inherited by a flag-off fleetd changes
    nothing here.
    `fetch_probes` is the path of fleetd's own count of failed tracker
    reads per gate hold (`note_fetch_probe`); None counts the probe lines
    in the pipeline log, as before.
    `decision_probe` gives the answer a person gave to the question of a
    `'decision'` hold (managed only), '' for none yet. Such a hold is asked
    about before anything else: the log, which a worker can write, has no
    say in it.
    """
    kind = (ticket_row or {}).get('hold_kind') or ''
    hold_id = (ticket_row or {}).get('hold_id') or ''
    hold_generation = int((ticket_row or {}).get('hold_generation') or 0)
    cycle = int((ticket_row or {}).get('reconcile_cycle') or 0)
    position = (ticket_row or {}).get('position') or ''
    held_at = (ticket_row or {}).get('held_at') or ''
    fenced_generation = (ticket_row or {}).get('fenced_generation')
    hold_reason = (ticket_row or {}).get('hold_reason') or ''

    if kind == DECISION_KIND and decision_probe is not None:
        return _reconcile_decision_hold(
            tid, cycle, position, hold_id, hold_generation, decision_probe)

    # One-shot gate-stop (#529): this hold already gate-stopped and is
    # waiting on a human. Neither probe again nor write again.
    if _gate_stop_recorded_for_hold(log_file, hold_id, held_at, tid):
        return GateHoldDecision(
            HOLD, tid, cycle, None, '', position,
            'gate-stop already recorded for this hold; awaiting a human',
            hold_id, hold_generation)

    predicate = _RELEASE_PREDICATES.get(kind)
    if predicate is None:
        return GateHoldDecision(
            UNAVAILABLE, tid, cycle, None, '', position,
            f'no release predicate registered for hold_kind {kind!r}',
            hold_id, hold_generation)

    return predicate(
        table=table, tid=tid, cycle=cycle, position=position,
        hold_id=hold_id, hold_generation=hold_generation,
        log_file=log_file, hb_log_file=hb_log_file, lib_dir=lib_dir,
        entry_gate=entry_gate, held_at=held_at,
        fenced_generation=fenced_generation, answer_probe=answer_probe,
        hold_reason=hold_reason, reapprove_gate=reapprove_gate,
        facts_on=bool(facts_on), fetch_probes=fetch_probes)


#: A hold that asks a person through the decision ledger, and the step each
#: answer on a plan leads to. (An answer to an open question leads to
#: `Recorder.answered_place`.)
DECISION_KIND = 'decision'
DECISION_STEPS = {'approve': 'STEP_4', 'reject': 'STEP_3_5'}


def _reconcile_decision_hold(tid, cycle, position, hold_id, hold_generation,
                             decision_probe):
    """The `'decision'` release rule: a person's decision that names this
    hold, and nothing else. No limit: the person is waited for as long as it
    takes. Whether the decision counts for the next step is not asked here;
    the judge asks it before the worker, and holds again when not."""
    step = DECISION_STEPS.get(decision_probe())
    return GateHoldDecision(
        RELEASE if step else HOLD, tid, cycle, None, '', step or position,
        'decided' if step else 'no decision yet', hold_id, hold_generation)


def _reconcile_gate_hold(table, tid, cycle, position, hold_id,
                         hold_generation, log_file, hb_log_file='',
                         lib_dir=None, entry_gate=None, held_at='',
                         fenced_generation=None, answer_probe=None,
                         hold_reason='', reapprove_gate=None,
                         facts_on=False, fetch_probes=None):
    """The `'gate'` release predicate: today's `run_entry_gate`, unchanged.

    A hold the reapprove gate set (`hold_reason` in
    `REAPPROVE_HOLD_REASONS`, GitHub #820) is probed with
    `run_reapprove_gate` instead, so it releases on the reapprove rule: a
    person's approval of the current plan. Its exit codes mean the same
    things, so everything below is shared.

    `gate-check.sh` remains the only authority on "is this approved" — this
    still runs `--mode entry` (never `--mode reapprove`, which writes
    `APPROVAL_REVOKED` on any non-pass and would gate-stop a ticket whose
    human simply has not looked yet) against a scratch log, appending its
    lines to the real pipeline log only when the answer changed.

    `held_at`/`fenced_generation`/`answer_probe` are accepted but unused —
    signature symmetry with every predicate `reconcile_hold` dispatches to
    (human-hold-protocol added all three for the `'human'` kind). This
    kind's own hold-release integrity is entirely `gate-check.sh`'s; the
    fence guard `fenced_generation` would express is already enforced at
    the `flow.sh` mutation layer.
    """
    # The cap is `STEP_3_5`'s, read from the table, and it is a pre-dispatch
    # cap: it refuses to dispatch reconcile again, rather than interrupting a
    # reconcile already under way.
    loop = phase_dispatch.evaluate_loop(
        table, GATE_RECONCILE_STEP, {'RECONCILE_CYCLE': cycle},
        when='pre_dispatch')
    if loop.action == phase_dispatch.LOOP_GATE_STOP:
        return GateHoldDecision(GATE_STOP, tid, cycle, None,
                                loop.gate_stop_code, position, loop.detail,
                                hold_id, hold_generation)

    reapprove = hold_reason in REAPPROVE_HOLD_REASONS
    if reapprove:
        probe = reapprove_gate or run_reapprove_gate
        gate_name = 'reapprove gate'
    else:
        probe = entry_gate or run_entry_gate
        gate_name = 'entry gate'

    # The ticket's own run already passed this gate after the row was made
    # (a person resumed it by hand): the hold is over and the gate's own
    # line is the record. Not probed, because in `auto` mode a passing
    # entry probe writes a policy approval through `flow.sh human-approve`,
    # and on a ticket that has moved on that write would move its stage
    # back to Ready (auto-mode-no-complexity-hold). Agents can append to the
    # log, so the line alone releases nothing: the manifest must record the
    # approval too (`_manifest_confirms_gate_pass`). Without that the probe
    # decides, which is safe: the entry gate writes no approval past Ready.
    # With control facts on (`facts_on`, the supervisor's own flag) the
    # shortcut is off: a log line and the manifest are both worker-
    # writable, so the hold releases only through the probe
    # (control-recorded-facts D7). Stricter, never looser.
    if (not facts_on
            and _gate_passed_since_hold(log_file, held_at, reapprove)
            and _manifest_confirms_gate_pass(tid, hold_reason, held_at,
                                             log_file, lib_dir)):
        return GateHoldDecision(
            RELEASE, tid, cycle, None, '', position,
            f'the {gate_name} already passed in the pipeline log after '
            f'this hold was created and the manifest records the approval; '
            f'not probed', hold_id, hold_generation)

    exit_code, lines = probe(tid, hb_log_file=hb_log_file, lib_dir=lib_dir,
                             log_file=log_file)

    if exit_code == GATE_ENTRY_PASS:
        _append(log_file, lines)
        return GateHoldDecision(
            RELEASE, tid, cycle + 1, exit_code, '', position,
            f'gate passed on re-check; resuming from '
            f'{position or "the start"}', hold_id, hold_generation)

    if exit_code == GATE_ENTRY_STOP:
        # The gate wrote its own reason; those lines are the record. Its
        # code goes on the decision, so the supervisor's marker and the
        # notice name it and not a generic one.
        _append(log_file, lines)
        return GateHoldDecision(GATE_STOP, tid, cycle, exit_code,
                                _probe_gate_stop_code(lines), position,
                                f'{gate_name} returned a structural failure',
                                hold_id, hold_generation)

    if exit_code == GATE_ENTRY_HELD:
        # A tracker-read-failure-policy hold is the one HELD reason that
        # must not stay silent forever: every other hold reason (complex
        # ticket, manual mode, critique score, ...) is legitimately waiting
        # on a human who has not looked yet, and could take days — the
        # "deliberately silent" design below is correct for those. This one
        # is waiting on the tracker itself, and gate-check.sh's own bash-side
        # retry cap (GATE_FETCH_MAX_ATTEMPTS) does not count separate
        # reconcile probes: each runs against a scratch copy of the real
        # log, and the line the gate adds there is not carried over (see
        # the module docstring's "poll that changes nothing writes
        # nothing"). The copy does hold the `gate-fetch-fail` lines of
        # earlier runs, so with enough of those the gate stops by itself
        # (exit 2, below). Without a cap here, a persistent tracker outage
        # would hold and silently re-probe forever instead of eventually
        # gate-stopping — the same silent-hold failure shape as the CRE-9
        # 160-hour incident, just with a different root cause.
        if not reapprove and _is_gate_fetch_failure_hold(lines):
            # Counted in fleetd's own file, which no worker writes; the
            # log's probe lines only when that file cannot be used.
            attempts = note_fetch_probe(fetch_probes, tid, hold_id)
            if attempts is None:
                attempts = _count_gate_fetch_probe_attempts(
                    log_file, held_at) + 1
            if attempts >= gate_fetch_hold_max_attempts():
                stop_msg = (f'LINEAR_FETCH_FAILED — unreadable tracker '
                            f'persisted across {attempts} reconcile probes; '
                            'retries exhausted')
                stop_lines = [f'{_iso_now()}|META|gate-stop|fail|{stop_msg}']
                if _append(log_file, stop_lines):
                    _control_lines.note(tid, _control_lines.GATE_STOP,
                                        f'META|gate-stop|fail|{stop_msg}')
                return GateHoldDecision(
                    GATE_STOP, tid, cycle, exit_code, 'LINEAR_FETCH_FAILED',
                    position,
                    'gate fetch retries exhausted across reconcile probes',
                    hold_id, hold_generation)
            _append(log_file, [
                f'{_iso_now()}|META|gate-fetch-probe|fail|attempt={attempts}'
                f'/{gate_fetch_hold_max_attempts()}'])
            return GateHoldDecision(
                HOLD, tid, cycle, exit_code, '', position,
                f'still held — tracker unreadable (reconcile attempt '
                f'{attempts})', hold_id, hold_generation)

        # Nothing changed. Deliberately silent — see the module docstring.
        return GateHoldDecision(HOLD, tid, cycle, exit_code, '', position,
                                'still held', hold_id, hold_generation)

    # Timed out (None), or an exit code the gate does not document. Not a
    # hold decision at all — a gate that could not run is a different fact
    # from a gate that held (design.md D7) — so leave the row exactly as it
    # is and try again next pass.
    return GateHoldDecision(
        UNAVAILABLE, tid, cycle, exit_code, '', position,
        f'{gate_name} did not answer (exit {exit_code!r})',
        hold_id, hold_generation)


def _iso_now():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def _gate_passed_since_hold(log_file, held_at, reapprove=False, now=None):
    """Whether the real pipeline log shows the held gate passing after the
    hold row was created: the last `GATE|gate|done|` or `GATE|gate|fail|held:`
    line (`GATE|reapprove|...` for a reapprove hold) is a `done` line stamped
    at or after `held_at`. False with no `held_at`, no log, or a later hold
    line: the probe then decides, as before. A `done` line stamped later
    than `now` is ignored: no gate has passed in the future.

    This is a hint, never a release by itself: the caller also asks
    `_manifest_confirms_gate_pass`, because agents can append to the log.
    """
    if not log_file or not held_at:
        return False
    step = 'reapprove' if reapprove else 'gate'
    now = now or _iso_now()
    last = None
    log = worker_file.LogLines(log_file)
    for ln in log:
        parts = ln.rstrip('\n').split('|')
        if len(parts) < 5 or parts[1] != 'GATE' or parts[2] != step:
            continue
        if parts[3] == 'done':
            if parts[0] > now:
                continue
            last = (True, parts[0])
        elif parts[3] == 'fail' and parts[4].startswith('held:'):
            last = (False, parts[0])
    if log.reason:
        return False
    return bool(last and last[0] and last[1] >= held_at)


# Hold reasons the entry gate releases with a policy approval when the
# ticket's effective mode is `auto` (gate-check.sh `_gate_entry_auto`). Every
# other reason, and these two in any other mode, waits for a person.
POLICY_RELEASED_IN_AUTO = frozenset({
    'complex-ticket', 'plan-changed-since-approval'})
# Stages after Ready that a ticket reaches only through an approved
# implement. `implement-complete` clears `approved`; `last_approval` stays.
_STAGES_PAST_READY = frozenset({'Review', 'UAT', 'Done'})
MANIFEST_READ_TIMEOUT_SECS = 10
# The only variables the manifest path lookup is given (as hold-question).
_MANIFEST_ENV_KEYS = ('PATH', 'HOME', 'REPOS_ROOT', 'LANG', 'LC_ALL',
                      'TMPDIR')


# Why `_read_ticket_manifest_why` has no manifest: there is none to read.
MANIFEST_ABSENT = 'absent'
MANIFEST_NOT_ASKED = 'not asked'
MANIFEST_UNUSABLE = 'unusable'
# Exit codes of the path helper that say "no manifest": 1 no index entry,
# 3 no `REPOS_ROOT` or an id of another shape, 90 the lib did not load.
_MANIFEST_ABSENT_RC = (1, 3, 90)


def _read_ticket_manifest(tid, lib_dir=None,
                          timeout=MANIFEST_READ_TIMEOUT_SECS, repos_root='',
                          _why=None):
    """The ticket's local manifest as a dict, or None. Read-only.

    The path comes from ticket-auto-pipeline's `manifest-read.sh`
    (`get_ticket_manifest_path`, the one resolver; it creates nothing) and
    needs `REPOS_ROOT`: `repos_root` when the caller knows the ticket's
    own, else fleetd's environment. None for a missing lib, no
    `REPOS_ROOT`, no manifest, a timeout or anything that is not a JSON
    object: the caller then lets the probe decide.

    `_why`: a list that gets one word for the answer, see
    `_read_ticket_manifest_why`.
    """
    def _answer(manifest, why):
        if _why is not None:
            _why.append(why)
        return manifest

    try:
        lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
        script = lib / 'manifest-read.sh'
        if not script.is_file():
            return _answer(None, MANIFEST_ABSENT)
        env = {k: os.environ[k] for k in _MANIFEST_ENV_KEYS
               if k in os.environ}
        if repos_root:
            env['REPOS_ROOT'] = str(repos_root)
        env.update({'MANIFEST_READ': str(script), 'TID': tid})
        proc = _helper.run_helper(
            'manifest-path',
            ['bash', '-c', 'source "$MANIFEST_READ" >/dev/null 2>&1 || '
             'exit 90; get_ticket_manifest_path "$TID"'],
            env=env, capture_output=True, text=True, timeout=timeout)
        path = (proc.stdout or '').strip()
        if proc.returncode != 0:
            return _answer(None, (
                MANIFEST_ABSENT if proc.returncode in _MANIFEST_ABSENT_RC
                else f'{MANIFEST_NOT_ASKED}: exit {proc.returncode}'))
        if not path:
            return _answer(None, MANIFEST_ABSENT)
        if '\n' in path:
            return _answer(None, f'{MANIFEST_NOT_ASKED}: helper')
    except subprocess.TimeoutExpired:
        return _answer(None, f'{MANIFEST_NOT_ASKED}: timeout')
    except (OSError, ValueError):
        return _answer(None, f'{MANIFEST_NOT_ASKED}: helper')
    # A worker can write the manifest: no link followed, a regular file
    # only (a FIFO there cannot block the cycle), a size limit, an object.
    manifest = worker_file.report_read(
        'manifest read', path, worker_file.read_json_path(path))
    if manifest.ok:
        return _answer(manifest.data, '')
    return _answer(None, (
        MANIFEST_ABSENT if manifest.reason == worker_file.ABSENT
        else f'{MANIFEST_UNUSABLE}: {manifest.reason}'))


def _read_ticket_manifest_why(tid, lib_dir=None,
                              timeout=MANIFEST_READ_TIMEOUT_SECS,
                              repos_root=''):
    """`(manifest, why)`: `_read_ticket_manifest` with the reason. `why`
    is '' with a manifest, and with none it is one of:

    - `MANIFEST_ABSENT`: there is none to read (a missing lib, no
      `REPOS_ROOT`, no index entry, no file);
    - `MANIFEST_NOT_ASKED` and a word (`timeout`, `helper`, `exit <n>`):
      the path helper gave no answer, so nothing is known;
    - `MANIFEST_UNUSABLE` and the reader's reason: a file is there and was
      refused (a link, not a regular file, over the limit, not a JSON
      object).
    """
    why = []
    manifest = _read_ticket_manifest(tid, lib_dir, timeout, repos_root,
                                     _why=why)
    return manifest, (why[0] if why else MANIFEST_ABSENT)


def read_merge_state(tid, log_dir, lib_dir=None, timeout=30):
    """The word `ticket_pipeline_merge_state` (manifest-read.sh) has for a
    ticket and whether it counts as done: `('merged', True)`, `('open',
    False)`... `('', False)` when the script gives no answer."""
    try:
        lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
        script = lib / 'manifest-read.sh'
        if not script.is_file():
            return '', False
        proc = _helper.run_helper(
            'merge-state',
            ['bash', '-c', 'source "$1" >/dev/null 2>&1 || exit 90; '
             'ticket_pipeline_merge_state "$2" "$3"',
             '_', str(script), tid, str(log_dir)],
            capture_output=True, text=True, timeout=timeout)
    except (subprocess.TimeoutExpired, OSError, ValueError):
        return '', False
    word = (proc.stdout or '').strip()
    return word, proc.returncode == 0 and word in ('merged', 'no-pr')


def _hold_needs_person(hold_reason, log_file, lib_dir=None):
    """Whether only a person's approval ends this hold. False only for a
    reason in `POLICY_RELEASED_IN_AUTO` on a ticket whose log is in
    effective mode `auto` (the strictest mode it records, so an appended
    `auto` line changes nothing; unreadable reads as `manual`)."""
    if hold_reason not in POLICY_RELEASED_IN_AUTO:
        return True
    from fleetd import orchestration
    return orchestration.effective_autonomy(log_file, lib_dir) != 'auto'


def _manifest_confirms_gate_pass(tid, hold_reason, held_at, log_file,
                                 lib_dir=None, now=None, manifest=None):
    """Whether the ticket's local manifest agrees that the held gate passed
    after the hold row was created. All of these must hold:

    - the stage is `Ready` with `approved: true`, or `Review`, `UAT` or
      `Done` (where the approval was cleared and `last_approval` remains);
    - the approval's provenance (`approval_provenance` at Ready, else
      `last_approval.provenance`) is `human` or `policy`, and `human` when
      the hold needs a person (`_hold_needs_person`);
    - `last_approval.at` is at or after `held_at` and not later than now,
      so an approval from before this hold confirms nothing.

    Anything else (no manifest, another stage, an approval with no
    `last_approval`) is False and the probe decides.
    """
    if not held_at:
        return False
    if manifest is None:
        manifest = _read_ticket_manifest(tid, lib_dir)
    if not isinstance(manifest, dict):
        return False
    last = manifest.get('last_approval')
    if not isinstance(last, dict):
        return False
    stage = manifest.get('stage')
    if stage == 'Ready':
        if manifest.get('approved') is not True:
            return False
        provenance = manifest.get('approval_provenance')
        if last.get('provenance') != provenance:
            return False
    elif isinstance(stage, str) and stage in _STAGES_PAST_READY:
        provenance = last.get('provenance')
    else:
        return False
    if provenance not in ('human', 'policy'):
        return False
    at = last.get('at')
    if not isinstance(at, str) or not held_at <= at <= (now or _iso_now()):
        return False
    if provenance != 'human' and _hold_needs_person(hold_reason, log_file,
                                                    lib_dir):
        return False
    return True


def _is_gate_fetch_failure_hold(lines):
    """True when the scratch-log lines a probe just produced are the
    gate-check.sh `held: linear fetch failed` shape (tracker-read-failure-policy
    section 6), rather than a human-approval hold reason. `lines` come from
    the probe's scratch log even though they were not appended to the real
    one for this exit code — see `_reconcile_gate_hold`.
    """
    return any('held: linear fetch failed' in ln for ln in (lines or []))


def gate_fetch_hold_max_attempts():
    """`FLEET_GATE_FETCH_MAX_ATTEMPTS` — cap on the failed probes of one
    hold: how many reconcile probes may find the same
    tracker-read-failure-policy hold still failing before this reconciler
    gate-stops it itself. The count is per hold and is not reset by a probe
    in between that read the tracker (`note_fetch_probe`). Mirrors
    `GATE_FETCH_MAX_ATTEMPTS` (gate-check.sh's own default of 3 for the
    router's direct/resumed dispatch), but is a separate counter enforced
    over a separate mechanism — this one covers the reconcile-probe path.
    gate-check.sh's bash-side counter does not count the probes: a probe
    runs against a scratch copy of the real log, and the `gate-fetch-fail`
    line the gate adds there is not carried over. It does count the
    `gate-fetch-fail` lines earlier runs left in the real log, since the
    copy holds them: with two or more of those (at the default cap of 3)
    the gate itself answers a failed read in a probe with gate-stop
    `LINEAR_FETCH_FAILED` at once, and a person resumes the ticket.
    """
    raw = os.environ.get('FLEET_GATE_FETCH_MAX_ATTEMPTS', '3')
    try:
        value = int(raw)
    except (TypeError, ValueError):
        return 3
    return value if value > 0 else 3


def note_fetch_probe(path, tid, hold_id):
    """One more failed tracker read of the gate hold `hold_id` of `tid`,
    counted in fleetd's own file `path` (kind `gate-fetch-probes`): the
    new count, or None when there is no path or no hold id, or the file
    cannot be read or written (the caller then counts the log's lines).

    The file is `{tid: [hold_id, count]}`: one entry per ticket, so a new
    hold of the ticket begins at 1. A worker does not write it, so it
    cannot lower the count, as it could by editing the pipeline log. A file
    that does not parse, is not an object or is too large is said in one
    line and written fresh, so the log is not counted from then on.
    """
    if not path or not hold_id:
        return None
    got = worker_file.read_json_path(str(path), _FETCH_PROBES_LIMIT)
    if got.ok:
        data = got.data
    elif got.reason == worker_file.ABSENT:
        data = {}
    elif got.reason in _FETCH_PROBES_FRESH:
        print(f'fleetd[{os.getpid()}]: {Path(path).name}: {got.reason}; '
              f'written fresh, the counts in it are lost', file=sys.stderr)
        data = {}
    else:
        return None
    held = data.get(tid)
    count = (held[1] if isinstance(held, list) and len(held) == 2
             and held[0] == hold_id and type(held[1]) is int
             and held[1] >= 0 else 0) + 1
    data[tid] = [hold_id, count]
    text = json.dumps(data, sort_keys=True) + '\n'
    if not worker_file.write_atomic_path(str(path), text, mode=0o644).ok:
        return None
    return count


#: The largest count file read (`note_fetch_probe`): one short entry per
#: ticket.
_FETCH_PROBES_LIMIT = 1 << 20
#: The read refusals after which the count file is written fresh.
_FETCH_PROBES_FRESH = frozenset({worker_file.MALFORMED, worker_file.WRONG_TYPE,
                                 worker_file.OVERSIZE})


def prune_fetch_probes(path, held_tids):
    """Drop the entries of tickets not in `held_tids` (the tickets with a
    hold row; a set, or a callable asked only when the file was read, that
    may give None for "not known") from the count file. Nothing when there
    is no file, nothing to drop, or it cannot be read."""
    if not path:
        return
    got = worker_file.read_json_path(str(path), _FETCH_PROBES_LIMIT)
    if not got.ok or not got.data:
        return
    if callable(held_tids):
        held_tids = held_tids()
        if held_tids is None:
            return
    kept = {tid: v for tid, v in got.data.items() if tid in held_tids}
    if kept != got.data:
        worker_file.write_atomic_path(
            str(path), json.dumps(kept, sort_keys=True) + '\n', mode=0o644)


def _count_gate_fetch_probe_attempts(log_file, held_at='', now=None):
    """Count the `META|gate-fetch-probe|fail|` lines this reconciler wrote
    for the current hold.

    With `held_at` (the store hold row's own time, which fleetd writes) the
    hold starts there: only probe lines stamped at or after `held_at`, and
    not later than now, count. This is what works under phase dispatch,
    where no `META|gate-held` marker is written (only the router's
    SKILL.md writes one), and it does not depend on any line a worker
    writes. Every probe line is written after the row exists, so on the
    router path the count is the same as before; a release and a new hold
    get a new `held_at`, so a prior hold's attempts never carry over.

    Without `held_at` the count starts after the most recent
    `META|gate-held|info|` marker, as before (the same pattern
    `pipeline-finalize.sh`'s `_pf_has_unreleased_gate_hold` uses); no
    marker counts 0.
    """
    if not log_file:
        return 0
    log = worker_file.LogLines(log_file)
    log_lines = list(log)
    if log.reason:
        return 0

    if held_at:
        now = now or _iso_now()
        count = 0
        for ln in log_lines:
            parts = ln.rstrip('\n').split('|')
            if (len(parts) >= 4 and parts[1] == 'META'
                    and parts[2] == 'gate-fetch-probe' and parts[3] == 'fail'
                    and held_at <= parts[0] <= now):
                count += 1
        return count

    last_held_idx = -1
    for idx, ln in enumerate(log_lines):
        parts = ln.rstrip('\n').split('|')
        if len(parts) >= 3 and parts[1] == 'META' and parts[2] == 'gate-held':
            last_held_idx = idx
    if last_held_idx < 0:
        return 0

    count = 0
    for ln in log_lines[last_held_idx + 1:]:
        parts = ln.rstrip('\n').split('|')
        if (len(parts) >= 4 and parts[1] == 'META'
                and parts[2] == 'gate-fetch-probe' and parts[3] == 'fail'):
            count += 1
    return count


def human_hold_max_attempts():
    """`FLEET_HOLD_MAX_ATTEMPTS` — the bound on the ask -> partial-answer ->
    re-ask loop (human-hold-release spec "Repeated asking is bounded").
    Same env-var-with-fallback shape as `reconcile_interval_secs`.
    """
    raw = os.environ.get('FLEET_HOLD_MAX_ATTEMPTS',
                         str(DEFAULT_HOLD_MAX_ATTEMPTS))
    try:
        value = int(raw)
    except (TypeError, ValueError):
        return DEFAULT_HOLD_MAX_ATTEMPTS
    return value if value > 0 else DEFAULT_HOLD_MAX_ATTEMPTS


# Every hold request fleetd posts opens with this text. With
# FLEET_HOLD_ACCEPT_KEY_OWNER on, a comment by the key's owner that opens with
# it is fleetd's own request, which quotes the hold id, and never an answer.
HOLD_REQUEST_PREFIX = '\U0001f512 **Pipeline held'


def hold_accept_key_owner():
    """`FLEET_HOLD_ACCEPT_KEY_OWNER` (default off; only `true` turns it on).

    Off: a comment by the owner of `LINEAR_API_KEY` never releases a
    `'human'` hold. On: it does, when it quotes the hold id and is not
    fleetd's own request. A worker holds the same key, so with the setting
    on a comment that releases a hold is not proof that a person wrote it.
    An opt-in for a deployment where the person answers with the same
    tracker user the key belongs to, and which accepts that limit.
    """
    return os.environ.get('FLEET_HOLD_ACCEPT_KEY_OWNER', '') == 'true'


def human_hold_attempt_exceeds_max(hold_attempts):
    """Whether creating one more human hold (`hold_attempts + 1`) would push
    the ticket past `FLEET_HOLD_MAX_ATTEMPTS`.

    The caller that would create a fresh `hold_kind='human'` row (on a first
    ask, or on a `SUPERSEDES` re-hold after a partial answer) checks this
    before calling `store.set_hold` — a `True` result means writing
    `META|gate-stop|fail|HUMAN_HOLD_EXHAUSTED` instead, matching
    `RECONCILE_EXHAUSTED`'s shape. `hold_attempts` is the row's count
    *before* this attempt — `store.set_hold` itself increments it, and never
    resets it on release (human-hold-store-foundation's open question,
    settled here: "how many times have we asked this person" does not
    become untrue when they answer partially).
    """
    return (int(hold_attempts) + 1) > human_hold_max_attempts()


# The text of each `bash -c` helper below is a constant. A value (a file,
# a ticket) is an argument or an environment name, never written into the
# text; the separators are the ones the built texts had.
# The tracker reads: `$2` is the function, `$3`... its arguments. The
# function is one of two names written in this file, and is still checked
# to be a plain name before a process starts.
_TRACKER_READ_TEXT = 'source "$1"; "$2" "${@:3}"'
_FUNCTION_NAME_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*\Z')
# The released event: `$2` the ticket, `$3` the idempotency key (none when
# empty), `$4` the data.
_EMIT_RELEASED_TEXT = ('source "$1"; if [ -n "$3" ]; then '
                       'emit_event --idem "$3" "$2" human-hold-released "$4"; '
                       'else emit_event "$2" human-hold-released "$4"; fi')


def probe_human_answer(tid, hold_id, held_at, lib_dir=None, timeout=30,
                       accept_key_owner=None):
    """The `'human'` release predicate's probe (design.md D3/D4).

    `ANSWERED` requires all three: a Linear comment created strictly after
    `held_at`, authored by a user that is not the bot identity (`get_me`),
    whose body contains `hold_id`. The non-bot condition is load-bearing —
    without it a predicate of "any comment newer than held_at" would let
    `flow.sh`'s and `ticket-appraise-exec`'s own comments release the hold
    within one poll interval (human-hold-release spec D3).

    Any API error, auth failure, timeout, or unparseable response is
    `UNAVAILABLE` — never `NOT_ANSWERED`. An unreachable Linear is evidence
    of nothing, and treating it as "not yet answered" would eventually
    exhaust attempts and gate-stop a ticket over an outage rather than a
    silence (design.md D4).

    A comment with no author id (no `user`, or a `user` whose `id` is not
    a non-empty string) has no tracker user behind it and never counts,
    with the setting below off or on; the `NOT_ANSWERED` detail says so. A
    `user` that is no object is an unparseable response.

    `accept_key_owner` (default: `hold_accept_key_owner()`, off): a comment
    by the bot identity also counts, unless it opens with
    `HOLD_REQUEST_PREFIX` (fleetd's own request quotes the hold id). The
    detail then says `key owner`, because a worker has the same key and
    the comment is not proof of a person.

    Returns `(action, detail)` where action is one of `ANSWERED`,
    `NOT_ANSWERED`, `UNAVAILABLE`.
    """
    if accept_key_owner is None:
        accept_key_owner = hold_accept_key_owner()
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    linear_api = lib / 'linear-api.sh'
    if not linear_api.is_file():
        return UNAVAILABLE, f'linear-api.sh not found at {linear_api}'

    def _call(function, *args):
        # The file, the function and the ticket are arguments, never part
        # of the text.
        if not _FUNCTION_NAME_RE.match(function):
            return None, 'function name refused: not a plain name'
        try:
            proc = _helper.run_helper(
                'tracker-read',
                ['bash', '-c', _TRACKER_READ_TEXT, 'bash', str(linear_api),
                 function, *args],
                capture_output=True, text=True, timeout=timeout,
            )
        except (subprocess.TimeoutExpired, OSError) as exc:
            return None, str(exc)
        if proc.returncode != 0:
            stderr_tail = (proc.stderr or '').strip()[-200:]
            return None, f'exit {proc.returncode}: {stderr_tail}'
        return proc.stdout, None

    me_out, err = _call('get_me')
    if me_out is None:
        return UNAVAILABLE, f'get_me failed: {err}'
    try:
        me = json.loads(me_out)
    except (ValueError, TypeError):
        return UNAVAILABLE, 'get_me returned unparseable JSON'
    bot_id = me.get('id') if isinstance(me, dict) else None
    if not bot_id:
        return UNAVAILABLE, 'get_me returned no id'

    comments_out, err = _call('get_comments', str(tid))
    if comments_out is None:
        return UNAVAILABLE, f'get_comments failed: {err}'
    try:
        comments = json.loads(comments_out)
    except (ValueError, TypeError):
        return UNAVAILABLE, 'get_comments returned unparseable JSON'
    if not isinstance(comments, list):
        return UNAVAILABLE, 'get_comments did not return an array'

    for c in comments:
        if isinstance(c, dict) and c.get('user') is not None \
                and not isinstance(c.get('user'), dict):
            return UNAVAILABLE, ('get_comments returned a comment whose '
                                 'user is no object')
    no_author = 0
    for c in comments:
        if not isinstance(c, dict):
            continue
        created_at = c.get('createdAt') or ''
        author_id = (c.get('user') or {}).get('id')
        body = c.get('body') or ''
        # ISO-8601 UTC timestamps compare correctly as strings; held_at
        # (fleetd-stamped, no millis) and createdAt (Linear, with millis)
        # share the same zero-padded, 'Z'-suffixed shape.
        if held_at and created_at <= held_at:
            continue
        if not isinstance(author_id, str) or not author_id:
            # No tracker user behind the comment: not a user that is not
            # the bot identity, so it never counts, whatever the setting.
            if isinstance(body, str) and hold_id and hold_id in body:
                no_author += 1
            continue
        by_key_owner = author_id == bot_id
        if by_key_owner and not accept_key_owner:
            continue
        if by_key_owner and (not isinstance(body, str)
                             or body.lstrip().startswith(HOLD_REQUEST_PREFIX)):
            continue
        if not hold_id or hold_id not in body:
            continue
        if by_key_owner:
            return ANSWERED, (f'answered by key owner {author_id!r} at '
                              f'{created_at} (FLEET_HOLD_ACCEPT_KEY_OWNER)')
        return ANSWERED, f'answered by {author_id!r} at {created_at}'
    if no_author:
        return NOT_ANSWERED, (f'no qualifying comment found ({no_author} '
                              f'comment(s) that quote the hold have no '
                              f'author id and never count)')
    return NOT_ANSWERED, 'no qualifying comment found'


def _emit_human_hold_released(tid, hold_id='', lib_dir=None, timeout=15,
                              block=''):
    """Write `human-hold-released` to the ticket's event outbox (#948).

    Called where the release's log marker is written, after the store
    released the hold, so one release has one event and one marker. The
    data carries `hold_id`, to be paired with the hold's request, and the
    key `<tid>:human-hold-released:<hold_id>` makes the same release
    written again a no-op. A worker's hold block answered in the dashboard
    (managed) may have no hold row: its key is then
    `<tid>:human-hold-released:block:<block>`, `block` the name of its log
    line (`Supervisor._hold_block`). With neither: no key. A hold retired
    as exhausted, at the run's end, or as `answered` at STEP_6 (managed,
    nothing left open) has a log marker only.

    Best-effort: True when `emit_event` answered 0. A failure never undoes
    the release; the caller says so in its own log.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    events_sh = lib / 'events.sh'
    if not events_sh.is_file():
        return False
    hold_id = hold_id or ''
    key = (f'{tid}:human-hold-released:{hold_id}' if hold_id
           else f'{tid}:human-hold-released:block:{block}' if block else '')
    try:
        proc = _helper.run_helper(
            'hold-released-emit',
            ['bash', '-c', _EMIT_RELEASED_TEXT, 'bash', str(events_sh),
             str(tid), key, json.dumps({'hold_id': hold_id})],
            capture_output=True, text=True, timeout=timeout,
        )
    except (subprocess.TimeoutExpired, OSError):
        return False
    return proc.returncode == 0


def _reconcile_human_hold(table, tid, cycle, position, hold_id,
                          hold_generation, log_file, hb_log_file='',
                          lib_dir=None, entry_gate=None, held_at='',
                          fenced_generation=None, answer_probe=None,
                          hold_reason='', reapprove_gate=None,
                          facts_on=False, fetch_probes=None):
    """The `'human'` release predicate (human-hold-protocol).

    Mirrors `_reconcile_gate_hold`'s shape for the cap and the resume
    position: the `RECONCILE_CYCLE` cap is checked first and pre-dispatch,
    and a release resumes through the same `STEP_3_5` gate-reconcile step
    regardless of which kind released it (design.md D9) — no bespoke resume
    path. What differs is the probe: `probe_human_answer` reads Linear
    comments rather than re-running a bash gate.

    `entry_gate`, `reapprove_gate` and `hold_reason` are accepted but
    unused — they are only meaningful for the `'gate'` kind's probe;
    `reconcile_hold` passes them to every predicate uniformly. `answer_probe` is this predicate's own injection point for
    tests, defaulting to `probe_human_answer`.
    """
    loop = phase_dispatch.evaluate_loop(
        table, GATE_RECONCILE_STEP, {'RECONCILE_CYCLE': cycle},
        when='pre_dispatch')
    if loop.action == phase_dispatch.LOOP_GATE_STOP:
        return GateHoldDecision(GATE_STOP, tid, cycle, None,
                                loop.gate_stop_code, position, loop.detail,
                                hold_id, hold_generation)

    # A hold created against a since-fenced generation is not released into
    # it (human-hold-release spec, matches flow.sh's own fence guard). The
    # refusal is recorded via HOLD's own detail, not silently dropped.
    if fenced_generation is not None and hold_generation <= int(fenced_generation):
        return GateHoldDecision(
            HOLD, tid, cycle, None, '', position,
            f'release refused: hold_generation {hold_generation} <= '
            f'fenced_generation {fenced_generation}', hold_id, hold_generation)

    probe = answer_probe or probe_human_answer
    action, detail = probe(tid, hold_id, held_at, lib_dir=lib_dir)

    if action == ANSWERED:
        # The event is written with the log marker, after the store release
        # (#948): `_emit_human_hold_released`.
        return GateHoldDecision(
            RELEASE, tid, cycle + 1, None, '', position, detail,
            hold_id, hold_generation)
    if action == NOT_ANSWERED:
        return GateHoldDecision(HOLD, tid, cycle, None, '', position, detail,
                                hold_id, hold_generation)
    # UNAVAILABLE — never collapsed into HOLD (design.md D7): evidence of
    # nothing, not evidence of silence.
    return GateHoldDecision(UNAVAILABLE, tid, cycle, None, '', position,
                            detail, hold_id, hold_generation)


def post_human_hold_comment(tid, hold_id, blocks, questions, lib_dir=None,
                            timeout=30, dashboard=False):
    """Post fleetd's one Linear comment for a newly created human hold
    (human-hold-release spec, design.md D8) and apply `needs-info` through
    its existing `workflow.json` trigger — no new label defined.

    `questions` is an iterable of `(id, text)` pairs, already
    secret-redacted by `human-hold-parse.sh` before the record ever reached
    fleetd. Fail-soft throughout, like every other Linear-adjacent call in
    this module: a comment or label that could not be applied must not stop
    the hold from existing — the row is what actually protects the ticket
    from respawn, and it exists regardless of whether this call succeeds.

    `dashboard` (managed): only an answer in the dashboard counts, and the
    comment says so.

    Returns `(comment_posted, label_applied)`, both bool, so a caller can
    log exactly what happened rather than one collapsed success flag.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    linear_api = lib / 'linear-api.sh'

    lines = [
        f'{HOLD_REQUEST_PREFIX} — waiting on you** · `{hold_id}`',
        '',
        f'**Blocks:** {blocks}',
        '',
    ]
    for qid, text in questions:
        lines.append(f'{qid}. {text}')
    lines += ['', 'Decide in the dashboard. A comment here releases '
                  'nothing.'] if dashboard else [
        '',
        f'Reply in a comment **quoting `{hold_id}`** to release the pipeline.',
        'Answer by number; unanswered questions will be asked again.',
    ]
    body = '\n'.join(lines)

    comment_posted = False
    if not linear_api.is_file():
        print(f'fleetd: post_human_hold_comment: linear-api.sh not found at '
              f'{linear_api}; hold comment for {tid} not posted',
              file=sys.stderr)
    if linear_api.is_file():
        try:
            proc = _helper.run_helper(
                'tracker-comment',
                ['bash', '-c',
                 "source \"$LINEAR_API\"; save_comment \"$TID\" \"$BODY\""],
                env=_helper.environ_with({'LINEAR_API': str(linear_api),
                                          'TID': tid, 'BODY': body}),
                capture_output=True, text=True, timeout=timeout,
            )
            comment_posted = proc.returncode == 0
        except (subprocess.TimeoutExpired, OSError):
            comment_posted = False

    label_applied = False
    flow = phase_dispatch.ticket_flow_script(lib)
    if flow is not None:
        try:
            proc = _helper.run_helper(
                'flow-needs-info',
                ['bash', str(flow), tid, 'needs-info'],
                capture_output=True, text=True, timeout=timeout,
                env=_helper.environ_with(),
            )
            label_applied = proc.returncode == 0
        except (subprocess.TimeoutExpired, OSError):
            label_applied = False

    return comment_posted, label_applied


# One plain sentence per approval-type `gate-held` reason — the same set as
# `supervisor._GATE_HOLD_APPROVAL_REASONS`, the only reasons the gate-hold
# intake pass turns into a row. A reason outside this table gets
# `_GATE_HOLD_REASON_FALLBACK`; the raw reason string is never echoed.
GATE_HOLD_REASON_TEXT = {
    'complex-ticket':
        'This is a complex ticket, so a person must approve the plan '
        'before implementation starts.',
    'manual-mode':
        'The pipeline runs in manual mode, so every ticket waits for a '
        "person's approval.",
    'default-fallback':
        'The gate could not approve this ticket automatically, so it waits '
        "for a person's approval.",
    'plan-changed-since-approval':
        'The plan changed after it was approved, so a person must approve '
        'the current plan.',
    'reapprove-needs-human':
        'The plan was amended after review, and only an automatic approval '
        'covers it. A person must approve the amended plan.',
    'reapprove-plan-changed':
        "The plan changed after a person approved it, so a person must "
        'approve the current plan.',
    # auto-mode-no-complexity-hold D8: in `auto` mode this is the one entry
    # hold a ticket's own content causes, and only a person releases it.
    'open-human-questions':
        'The plan has a question that only a person can answer, so the '
        "ticket waits for a person's approval.",
    # The no-browser switch (VERIFY_NO_BROWSER=true, plugin-repo-split D7):
    # not an approval. The same sentence as verify_no_browser_reason in the
    # pipeline's lib/verify-mode.sh and hold_question_reason.
    'verify-browser-forbidden':
        'This ticket is checked in a browser, and this host forbids the '
        'browser (VERIFY_NO_BROWSER=true). Run the ticket on a host with a '
        'browser, or state another verify mode: put the line Verify mode: '
        'api-only (or build-only, diff-only, live-backend) at the top of '
        "the ticket's plan (simple-fix.md, or notes.md for an openspec "
        'ticket). A ticket that states no mode and that nothing places '
        'counts as browser.',
}
_GATE_HOLD_REASON_FALLBACK = "The ticket is waiting for a person's approval."

#: Entry-gate holds that get a row, a comment and a notice like an approval
#: hold, and that no approval ends: the entry gate, asked again at each
#: reconcile pass, releases them when what it found is put right. Today the
#: no-browser switch's hold only.
NO_APPROVAL_HOLD_REASONS = frozenset({'verify-browser-forbidden'})


def gate_hold_reason_text(reason):
    """The plain sentence for one `gate-held` reason (never the raw value)."""
    return GATE_HOLD_REASON_TEXT.get(reason, _GATE_HOLD_REASON_FALLBACK)


# Managed: what the check before the implementation found, per `gate-held`
# reason, and what ends the hold. Such a hold waits for no decision: the check
# runs again at each reconcile pass and passes once what it found is put
# right. fleetd/tests/test_enforce_worker_side.py does each of these repairs.
_AGAIN = 'run `/ticket-critique {tid} --from-appraise` again'
MANAGED_HOLD_TEXT = {
    'critique-score-below-threshold':
        'The readiness check gave the ticket a score below 40. Put right '
        'what it found (`## Readiness Critique` in the ticket\'s notes), '
        f'then {_AGAIN}.',
    'verification-prerequisites-missing':
        'The plan does not say enough about how the work is checked. '
        'Complete the table of `## Verification Plan` in the ticket\'s '
        'notes; for a ticket that is only built, name the build command '
        'and its expected result in the plan.',
    'critique-cross-validation-failed':
        'The readiness check found a gap that the plan does not close. No '
        'path to the screen or no test user: add it to the table of '
        '`## Verification Plan` in the ticket\'s notes. No steps to '
        f'reproduce: add them to the ticket, then {_AGAIN}.',
    'verify-browser-forbidden':
        GATE_HOLD_REASON_TEXT['verify-browser-forbidden'],
}
#: These two end without a person, when what could not be read can be read.
_MANAGED_HOLD_WAITS = {
    'linear-fetch-failed':
        'The tracker could not be read. If that lasts, check the tracker and '
        'its key.',
    'default-fallback':
        'fleetd\'s facts for this ticket could not be read. The self-check '
        'in the dashboard says what is wrong.',
}
_MANAGED_HOLD_FALLBACK = (
    'A check before the implementation did not pass. The ticket\'s hold '
    'reason in the dashboard says what it found.')


def managed_hold_text(tid, reason):
    """What a person reads about a gate hold of a managed deployment. Only
    fixed sentences: `reason` chooses one and is never shown."""
    text = MANAGED_HOLD_TEXT.get(reason)
    again = 'runs the check again every few minutes and goes on by itself'
    if text:
        return (f'{text.format(tid=tid)} Nothing changes that by itself. '
                f'fleetd {again} when it passes; there is nothing to approve '
                f'in the dashboard.')
    text = _MANAGED_HOLD_WAITS.get(reason, _MANAGED_HOLD_FALLBACK)
    return f'{text} fleetd {again} when it passes.'


def gate_hold_approve_command(tid):
    """The exact command a person runs to release an approval-type hold."""
    return f'bash ~/.claude/skills/ticket-approve/approve.sh {tid}'


# What `hold-question.sh text` may print: fixed sentences, allow-listed axis
# names and integers. Checked again here, so a script that printed anything
# else (a stale or replaced copy) adds nothing to a comment or a message.
_HOLD_QUESTION_RE = re.compile(r'^[A-Za-z0-9 ();:,.-]{1,400}$')
HOLD_QUESTION_TIMEOUT_SECS = 5
# The only variables the script is given. It needs `REPOS_ROOT` to find the
# manifest; it gets no log, heartbeat, generation or worker variable, so
# nothing it sources can be steered into writing.
_HOLD_QUESTION_ENV_KEYS = ('PATH', 'HOME', 'REPOS_ROOT', 'LANG', 'LC_ALL',
                           'TMPDIR')


def hold_question(tid, reason, log_file, lib_dir=None,
                  timeout=HOLD_QUESTION_TIMEOUT_SECS):
    """What the person is being asked, from ticket-auto-pipeline's
    `lib/hold-question.sh text` (one-approval-action D9/D10): for a
    `complex-ticket` hold the complexity axes that fired, and for an entry
    hold with an unacknowledged Regression Risk the sentence that approving
    also acknowledges it. The script leaves that sentence out when the log's
    effective mode is `auto` (auto-mode-no-complexity-hold D5): there a risk
    is recorded and never gated, so nothing is asked for.

    The script is read-only and prints one line of fixed words. Returns ''
    when it is missing, exits non-zero, times out, or prints nothing or
    anything outside `_HOLD_QUESTION_RE`: the announcement is then exactly
    the text it was before the question existed.
    """
    try:
        lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
        script = lib / 'hold-question.sh'
        if not script.is_file():
            return ''
        env = {k: os.environ[k] for k in _HOLD_QUESTION_ENV_KEYS
               if os.environ.get(k)}
        proc = _helper.run_helper(
            'hold-question',
            ['bash', str(script), 'text', str(tid), str(reason or ''),
             str(log_file)],
            env=env, stdin=subprocess.DEVNULL, capture_output=True,
            text=True, timeout=timeout,
        )
    except (subprocess.SubprocessError, OSError, ValueError):
        return ''
    if proc.returncode != 0:
        return ''
    out = proc.stdout.strip()
    if not _HOLD_QUESTION_RE.match(out):
        return ''
    return out


def gate_hold_comment_body(tid, hold_id, reason, question='', managed=False):
    """The tracker comment for a newly created approval-type gate hold.

    Built only from the ticket id, fleetd's own minted `hold_id`, a fixed
    sentence chosen by `reason` and, when given, `question` (the output of
    `hold_question`: fixed sentences, allow-listed axis names and integers)
    — no log text, no environment value, so nothing secret can reach it.
    `managed`: such a hold waits for the gate's next run, not for a person's
    approval (`managed_hold_text`, control-enforcement E3).

    The last line says fleetd sees the approval on its next gate check.
    What follows that check: the supervisor releases the row and, for a
    person's approval of a ticket fleetd started, queues one start, so the
    approver has nothing more to do (a fleetd with spawning off keeps the
    entry until spawning is on). The other cases, and a hold released by a
    tracker comment, are resumed by a person and get a notice that says so
    (see `GateHoldDecision`).
    """
    if managed:
        return '\n'.join([
            f'{HOLD_REQUEST_PREFIX} before the implementation** · `{hold_id}`',
            '', managed_hold_text(tid, reason)])
    if reason in NO_APPROVAL_HOLD_REASONS:
        return '\n'.join([
            f'{HOLD_REQUEST_PREFIX} — waiting for a person** · `{hold_id}`',
            '',
            f'**Why:** {gate_hold_reason_text(reason)}',
            '',
            'There is nothing to approve for this hold. fleetd runs the '
            'check again every few minutes; when it passes, the usual '
            'approval rule of the ticket applies.',
        ])
    lines = [
        f'{HOLD_REQUEST_PREFIX} — waiting for approval** · `{hold_id}`',
        '',
        f'**Why:** {gate_hold_reason_text(reason)}',
        '',
    ]
    if question:
        lines += [question, '']
    lines += [
        'To approve, a person runs this in their own terminal, from the '
        'tickets root:',
        '',
        '```',
        gate_hold_approve_command(tid),
        '```',
        '',
        'fleetd sees the approval on its next gate check.',
    ]
    return '\n'.join(lines)


def post_gate_hold_comment(tid, hold_id, reason, lib_dir=None, timeout=30,
                           question='', managed=False):
    """Post fleetd's one tracker comment for a newly created approval-type
    gate hold. Same transport as `post_human_hold_comment` (`linear-api.sh`
    `save_comment`), but no label: approval is a manifest fact recorded by
    `approve.sh`, never a tracker label, so there is no flag to set.

    Fail-soft like `post_human_hold_comment`: the row exists regardless.
    Returns True when the comment was posted.
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    linear_api = lib / 'linear-api.sh'
    if not linear_api.is_file():
        print(f'fleetd: post_gate_hold_comment: linear-api.sh not found at '
              f'{linear_api}; hold comment for {tid} not posted',
              file=sys.stderr)
        return False
    body = gate_hold_comment_body(tid, hold_id, reason, question=question,
                                  managed=managed)
    try:
        proc = _helper.run_helper(
            'tracker-comment',
            ['bash', '-c',
             "source \"$LINEAR_API\"; save_comment \"$TID\" \"$BODY\""],
            env=_helper.environ_with({'LINEAR_API': str(linear_api),
                                      'TID': tid, 'BODY': body}),
            capture_output=True, text=True, timeout=timeout,
        )
    except (subprocess.TimeoutExpired, OSError):
        return False
    return proc.returncode == 0


def clear_needs_info_on_release(tid, lib_dir=None, timeout=30, env=None):
    """Clear the `needs-info` flag a released human hold left behind.

    `post_human_hold_comment` applies `needs-info` through `flow.sh` when a
    hold is created; this is the release-side mirror, through the existing
    `needs-info-resolved` trigger (workflow.json) — no new vocabulary. The
    manifest's `flags` are authoritative since tracker-flow-projection-
    cutover, so a human answering in Linear never clears the flag by itself;
    without this the answered ticket kept reporting FLAG_NEEDS_INFO, and the
    release's own resume gate-stopped at Check 2.7e (`TICKET_NOT_READY`).

    Same guard as `/ticket-approve`: `flow.sh` only runs when the manifest
    actually carries the flag (`ticket_dispatch_blocked_by_flags`), since
    every `flow.sh` invocation advances `rev` and emits an event.

    Fail-soft: the hold is already released by the time this runs. Returns
    'cleared', 'absent' (no flag, nothing run), 'failed' (`flow.sh` exited
    non-zero or timed out), or 'unavailable' (lib or flow.sh not found).
    """
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    manifest_read = lib / 'manifest-read.sh'
    flow = phase_dispatch.ticket_flow_script(lib)
    if not manifest_read.is_file() or flow is None:
        return 'unavailable'
    script = ('source "$MANIFEST_READ" || exit 90; '
              'ticket_dispatch_blocked_by_flags "$TID" 2>/dev/null || exit 91; '
              'bash "$FLOW" "$TID" needs-info-resolved')
    try:
        proc = _helper.run_helper(
            'needs-info-clear',
            ['bash', '-c', script],
            env={**(env if env is not None else _helper.environ_with()),
                 'MANIFEST_READ': str(manifest_read), 'FLOW': str(flow),
                 'TID': tid},
            capture_output=True, text=True, timeout=timeout,
        )
    except (subprocess.TimeoutExpired, OSError):
        return 'failed'
    if proc.returncode == 0:
        return 'cleared'
    if proc.returncode == 91:
        return 'absent'
    if proc.returncode == 90:
        return 'unavailable'
    return 'failed'


_RELEASE_PREDICATES = {
    'gate': _reconcile_gate_hold,
    'human': _reconcile_human_hold,
}


def _append(log_file, lines):
    """Append the gate's lines to the real pipeline log. Fail-soft."""
    if not log_file or not lines:
        return False
    return bool(getattr(worker_file.append_line_path(
        log_file, '\n'.join(lines) + '\n'), 'ok', False))
