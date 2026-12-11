"""fleetd's own deciding log lines, as fleetd recorded them.

Programme Phase 9 of the trusted control plane (control-recorded-facts,
slice 7, design D11). fleetd writes some pipeline-log lines itself and later
reads them back to decide: the review terminals of STEP_4_6 and STEP_5_5
(the merge check and the loop caps) and the reconcile gate-stop marker of
a hold (#529). It also writes its merge lines and other gate-stop lines,
which none of its readers reads back yet. A worker can write the same
lines. The `human-hold-released` line is not recorded (design D11:
unchanged). With `FLEET_CONTROL_FACTS=true` fleetd also keeps each line
as a `note` record (topic `fleetd-line`) in the decision ledger, and its own
readers decide from those notes instead of the log. Every line is still
written to the log; removing them is Phase 10.

This module is the seam and holds no ledger code: with the flag off nothing
is installed, `note` does nothing and `lines` returns None, so every reader
keeps reading the log as before. With the flag on the supervisor installs
the recorder (`fleetd/facts.py`), which keeps the lines in memory at once
and appends the notes off the main loop. Nothing waits on the ledger.

`lines` returns None ("use the log") until the recorder has read the ledger
once after start; a reader then decides exactly as before.

**It is not a security boundary.** fleetd and its workers are one Linux
user; a worker can write the ledger too. The notes make a line a worker
forged in the log change none of these decisions of fleetd's; they do not
stop a worker that writes the ledger.
"""


TOPIC = 'fleetd-line'

STEP_RESULT = 'step-result'      # review, reconcile and exec terminals
GATE_STOP = 'gate-stop'          # META|gate-stop|fail lines fleetd writes
MERGE_ATTEMPT = 'merge-attempt'  # META|auto-merge, META|pr-auto-merge
KINDS = (STEP_RESULT, GATE_STOP, MERGE_ATTEMPT)

LINE_LIMIT = 2048                # characters of one recorded line

_sink = None                     # callable(tid, kind, line, extra)
_source = None                   # callable(tid, kind) -> list or None
_since = None                    # callable() -> ISO time or None


def install(sink, source, since=None):
    """Flag on: route `note`, `lines` and `since` to the recorder."""
    global _sink, _source, _since
    _sink, _source, _since = sink, source, since


def uninstall():
    global _sink, _source, _since
    _sink = _source = _since = None


def installed():
    return _source is not None


def clean(line):
    """A line without its timestamp, as `_plog` would write it: no CR or LF,
    at most LINE_LIMIT characters."""
    text = str(line or '').replace('\r', ' ').replace('\n', ' ')
    return text[:LINE_LIMIT]


def note(tid, kind, line, **extra):
    """Record that fleetd wrote `line` (`PHASE|STEP|STATUS|MSG`, no
    timestamp) to `tid`'s log. Flag off: nothing. Never raises."""
    if _sink is None or kind not in KINDS or not tid:
        return
    try:
        _sink(tid, kind, clean(line), extra)
    except Exception:  # noqa: BLE001 - a note never stops a write
        pass


def lines(tid, kind):
    """fleetd's recorded lines of `kind` for `tid`, oldest first, each a
    dict with `line` (no timestamp), `at` (fleetd's ISO time) and the
    extra fields. None when the flag is off or the recorder has not read
    the ledger yet: the caller reads the log as before. Never raises."""
    if _source is None or not tid:
        return None
    try:
        return _source(tid, kind)
    except Exception:  # noqa: BLE001 - unknown means "use the log"
        return None


def since():
    """fleetd's ISO time from which it records its lines without a gap
    (this start of fleetd), or None. Something older than this, such as a
    hold created before, may have no note (fleetd may have run with the
    flag off): a reader then reads the log for it as before. Never
    raises."""
    if _since is None:
        return None
    try:
        return _since()
    except Exception:  # noqa: BLE001
        return None


def as_log_line(entry):
    """A recorded line in the log's shape, with fleetd's time as the
    timestamp field, so a log reader's pattern applies unchanged."""
    return f"{entry.get('at', '')}|{entry.get('line', '')}"


# ── Line shapes fleetd writes ───────────────────────────────────────────────

def _plog_msg(msg):
    """`_plog`'s rule for the MSG field (heartbeat.sh): `|`, CR and LF each
    become a space."""
    return str(msg).replace('|', ' ').replace('\r', ' ').replace('\n', ' ')


def _plog_field(value):
    """`_plog`'s rule for PHASE, STEP and STATUS: `|`, CR, LF become `_`."""
    text = str(value)
    for ch in ('|', '\r', '\n'):
        text = text.replace(ch, '_')
    return text


def terminal_line(phase, step, result, verdict='', detail='',
                  fail_action='stop'):
    """The line `phase_terminal_write` (lib/spawn-helper.sh) writes for an
    outcome, without its timestamp. Held equal to the bash helper by
    `tests/test_control_lines.py`."""
    phase_upper = (str(phase).upper() if phase else '') or 'UNKNOWN'
    step_lower = (str(step).lower() if step else '') or 'unknown'
    if result == 'done':
        msg = detail or 'agent done'
        if verdict:
            msg = f'{verdict} — {msg}'
    else:
        msg = detail or 'Agent failed'
        if verdict:
            msg = f'{verdict} — {msg}'
        if fail_action == 'warn-continue':
            msg += ' — continuing'
    return (f'{_plog_field(phase_upper)}|{_plog_field(step_lower)}|'
            f'{_plog_field(result)}|{_plog_msg(msg)}')

