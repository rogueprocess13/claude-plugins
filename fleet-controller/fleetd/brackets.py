"""
Watched brackets (control-recorded-facts, design D6 and revision 9 S2).

A bracket is the part of a ticket's pipeline log that one phase worker
wrote: from the line count fleetd took at the worker's spawn to the end of
the file at its reap. fleetd checks the gate and mode lines of a bracket
only when the bracket is *watched*: this fleetd process spawned the worker
itself (`spawn_phase`, not adopted) and reaps it itself, and the log's
first `offset` lines still hash as they did at the spawn.

    prefix(log)               at a spawn, in one pass: `offset`, the count
                              of lines that end in a newline, and the
                              sha256 of exactly those lines' bytes. A
                              partial last line (still being written) is
                              not counted and not hashed. A refused read,
                              no file or an empty file gives (0, None):
                              offset 0 is never a bracket.
    reap(log, offset, digest) at a reap, in one pass: the same hash of the
                              first `offset` lines, and the lines after
                              them. `OK`, `MISMATCH` (rewritten),
                              `SHORTER` (fewer than `offset` lines) or
                              `REFUSED`. With `digest` None the first lines
                              are not compared (an unwatched bracket read
                              from a known spawn position).
    candidates(lines, ...)    the lines a watched bracket reports: every
                              `META|autonomy` value (compared with the
                              control mode later), and every
                              `GATE|gate|done`, `GATE|reapprove|done` and
                              `GATE|reconcile|done|clean` line the step
                              table does not allow for the bracket's step.

Which gate lines a step may write is read from the dispatch table, not
listed here: a step whose spawn (or sequence sub-step) declares phase
`GATE` may write the done line of its own spawn `step` (today only
`STEP_3_5`, `reconcile`). The entry and reapprove gates are bash that
fleetd runs itself, outside every worker bracket, so no worker step may
write their done lines.

Stdlib, `worker_file` (reads) and `control_hold` (evidence keys) only: no
ledger module. The supervisor imports this module only with the flag on.
"""

import collections
import hashlib

try:
    from fleetd import control_hold, worker_file
except ImportError:  # pragma: no cover - run as a script from fleetd/
    import control_hold
    import worker_file

OK = 'ok'
MISMATCH = 'mismatch'
SHORTER = 'shorter'
REFUSED = 'refused'

MODES = ('auto', 'semi-auto', 'manual')
# `facts.mode_rank` (`lib/autonomy.sh`): anything else ranks as `manual`.
_MODE_RANK = {'auto': 0, 'semi-auto': 1}
# The step whose looser class is never `CLASS_LOOSENED` (design D6: a
# re-appraisal may lower the class honestly).
APPRAISE_STEP = 'STEP_1'
GATE_PHASE = 'GATE'
# The gate done lines a watched bracket checks, by their STEP field.
GATE_STEPS = ('gate', 'reapprove', 'reconcile')
# Of the reconcile done lines only the passing one (`...|done|clean...`).
RECONCILE_STEP = 'reconcile'
RECONCILE_PASS = 'clean'
# Distinct candidates kept per bracket; more are counted, not kept (the
# control hold's own budget limits what each kept one can do).
CANDIDATES_MAX = 100

Scan = collections.namedtuple('Scan', 'state lines')
Scan.__doc__ = """A reap's read of the log.

state  OK, MISMATCH, SHORTER or REFUSED.
lines  the lines after the first `offset` (line ends removed); for
       SHORTER every line of the log; [] when REFUSED.
"""


def mode_rank(mode):
    return _MODE_RANK.get(mode, 2)


def looser_mode(value, control):
    """True when the mode line value `value` is looser than the control
    mode `control`. An unknown value reads as `manual` (never looser); no
    control mode is no comparison."""
    if control not in MODES:
        return False
    rank = mode_rank(value) if value in MODES else 2
    return rank < mode_rank(control)


def looser_class(value, control):
    """True when `value` (from notes.md) is looser than the control class:
    `simple` against `complex`. No control class is no comparison."""
    return control == 'complex' and value == 'simple'


def _open(log_file):
    # '\n' only, untranslated, and the bytes kept exactly (surrogateescape),
    # so the hash is of the bytes on disk.
    return worker_file.LogLines(log_file, newline='\n',
                                errors='surrogateescape')


def _bytes(line):
    return line.encode('utf-8', 'surrogateescape')


def prefix(log_file):
    """`(offset, digest)` at a spawn, or `(0, None)` (no path, no file, a
    refused read, no complete line)."""
    if not log_file:
        return 0, None
    log = _open(log_file)
    digest = hashlib.sha256()
    count = 0
    try:
        for line in log:
            # Only the last line can lack its newline: not counted.
            if line.endswith('\n'):
                digest.update(_bytes(line))
                count += 1
    finally:
        log.close()
    if log.reason or count == 0:
        return 0, None
    return count, digest.hexdigest()


def reap(log_file, offset=0, digest=None):
    """The reap's read: see `Scan`. With `offset` 0 (an unwatched bracket
    with no offset) the lines are the whole log and the state is OK. With
    `digest` None the first `offset` lines are skipped and not compared.
    Lines before the offset are not kept (review of #1004); a SHORTER log
    is read a second time for its lines (a rare path)."""
    if not log_file:
        return Scan(REFUSED, [])
    log = _open(log_file)
    hashed = hashlib.sha256()
    count = 0
    lines = []
    try:
        for line in log:
            if count < offset and line.endswith('\n'):
                hashed.update(_bytes(line))
                count += 1
                continue
            lines.append(line.rstrip('\r\n'))
    finally:
        log.close()
    if log.reason:
        return Scan(REFUSED, [])
    if count < offset:
        return Scan(SHORTER, _all_lines(log_file))
    if offset and digest is not None and hashed.hexdigest() != digest:
        return Scan(MISMATCH, lines)
    return Scan(OK, lines)


def _all_lines(log_file):
    log = _open(log_file)
    try:
        out = [line.rstrip('\r\n') for line in log]
    finally:
        log.close()
    return [] if log.reason else out


def allowed_gate_steps(table, step_id, sequence_index=0):
    """The gate STEP fields a worker of `step_id` may write a done line
    for: the spawn `step` of each spawn the step declares under phase
    `GATE`. Empty for an unknown step or a table that cannot answer."""
    try:
        step = table.get(step_id)
    except Exception:  # noqa: BLE001 - an unknown step allows nothing
        return frozenset()
    specs = [step.get('spawn') or {}]
    sequence = step.get('sequence')
    if isinstance(sequence, list) and isinstance(sequence_index, int) \
            and 0 <= sequence_index < len(sequence):
        specs.append(sequence[sequence_index])
    return frozenset(spec['step'] for spec in specs
                     if isinstance(spec, dict)
                     and spec.get('phase') == GATE_PHASE
                     and isinstance(spec.get('step'), str))


def gate_step(line):
    """The STEP field of a gate done line a bracket checks, else None."""
    parts = line.split('|')
    if len(parts) < 4 or parts[1] != GATE_PHASE or parts[3] != 'done':
        return None
    step = parts[2]
    if step == RECONCILE_STEP:
        return step if '|'.join(parts[4:]).startswith(RECONCILE_PASS) \
            else None
    return step if step in GATE_STEPS else None


def mode_value(line):
    """The value of a `META|autonomy|info|` line, else None."""
    parts = line.split('|')
    if len(parts) < 5 or parts[1:4] != ['META', 'autonomy', 'info']:
        return None
    return '|'.join(parts[4:]).rstrip(' \t\r')


def candidates(lines, step_id, allowed):
    """What a bracket holds for the checks: `{'modes': [value, ...],
    'gates': [evidence, ...], 'over': n}`. Mode values are compared with
    the control mode when the check runs; a gate line is a candidate when
    its STEP field is not in `allowed`. Distinct values and evidence keys
    only, in order of first sight, at most CANDIDATES_MAX gate keys.

    Only a known mode value is a mode candidate: an unknown one reads as
    `manual` (`looser_mode`), never looser, so it cannot be a finding, and
    it must not use up the gate budget (security review S-1). Modes and
    gates have their own limits."""
    modes, gates, seen = [], [], set()
    over = 0
    for line in lines:
        value = mode_value(line)
        if value is not None:
            if value in MODES and value not in modes:
                modes.append(value)
            continue
        step = gate_step(line)
        if step is None or step in allowed:
            continue
        evidence = control_hold.evidence_gate(line, step_id)
        key = control_hold.key_of(evidence)
        if key in seen:
            continue
        if len(seen) >= CANDIDATES_MAX:
            over += 1
            continue
        seen.add(key)
        gates.append(evidence)
    return {'modes': modes, 'gates': gates, 'over': over}


def findings(found, control_mode):
    """The `(code, evidence)` pairs of `candidates` output against the
    control mode now: mode values looser than it, and every gate
    candidate. One pair per evidence key."""
    out, keys = [], set()
    for value in found.get('modes', ()):
        if looser_mode(value, control_mode):
            evidence = control_hold.evidence_mode(value)
            key = control_hold.key_of(evidence)
            if key not in keys:
                keys.add(key)
                out.append((control_hold.MODE_LOOSENED, evidence))
    for evidence in found.get('gates', ()):
        evidence = tuple(evidence)
        key = control_hold.key_of(evidence)
        if key not in keys:
            keys.add(key)
            out.append((control_hold.GATE_LINE_FORGED, evidence))
    return out
