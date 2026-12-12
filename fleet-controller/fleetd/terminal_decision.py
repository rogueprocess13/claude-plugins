"""A person's decision, recorded from the person's own terminal.

Programme Phase 9 of the trusted control plane (control-recorded-facts,
design D5 and D8). The ledger's rule layer (`decisions.py`) records a
decision only when an `authorise` function says yes. This module is the
one such function that exists: a person at an interactive terminal,
outside an agent session and outside a fleetd worker. It is the Python
twin of `ticket-auto-pipeline/lib/human-terminal.sh` and refuses on the
same three names and on the same missing terminal.

    terminal_check(environ, tty)    None, or why this is not a person
    confirm(expected, lines)        the typed confirmation: 0, 4 or 6
    decide(ledger, ...)             request and decision under one lock

Command line (`approve.sh` calls it from slice 3 of the change, only when
`control-facts.on` names a live flag-on fleetd):

    python3 fleetd/terminal_decision.py plan-approval --ticket T \\
        [--root LEDGER_DIR | --repos-root DIR] \\
        [--ticket-dir DIR --plan simple-fix|openspec [--change-dir DIR]]

    Without `--root` the ledger directory is found the way fleetd finds
    it (`ledger_root`: `control_state.path('ledger', state_dir)` with the
    state directory of `state_dir`), from the environment and
    `--repos-root`. Without `--ticket-dir` the plan is found the way
    fleetd's facts find it (`facts.plan_sources`), so both compute the
    same `plan-v1` id.

    `--expect-content-id ID` binds the decision to the plan the person was
    shown: when the plan's `plan-v1` id now differs, nothing is recorded
    and the code is `PLAN_CHANGED`.

    Exit 0: recorded, or the ledger directory does not exist (the flag
    off: nothing done, nothing printed, checked before anything else). 4:
    not a person at a terminal. 1: not recorded (one
    `TERMINAL_DECISION=failed` line with the code; a root that is a link
    or not a directory is `LEDGER_ROOT_REFUSED`, no plan `NO_PLAN`, a plan
    other than the one expected `PLAN_CHANGED`). 2: usage.

    python3 fleetd/terminal_decision.py plan-id --ticket T \\
        [--repos-root DIR] [--ticket-dir DIR --plan P [--change-dir DIR]]

    The plan's `plan-v1` id now (`CONTENT_ID=<id>`, exit 0), computed as
    `plan-approval` computes it; no ledger, no terminal. 1 with
    `TERMINAL_DECISION=failed` and a `CODE` when there is no readable
    plan.

How a person's shell finds the ledger (`state_dir`): `FLEET_CONTROL_STATE_DIR`
when absolute, else `FLEET_STATE_DIR`, else `FLEETD_WORKSPACE`, else the
person's `REPOS_ROOT` (fleetd started from the tickets root uses `.`). A
host whose fleetd sets these in a service unit needs the same values in the
person's shell; `fleet-env-check.sh` reports a host where the two differ
(`CONTROL_FACTS_LEDGER_PATH`). The bash twin is
`ticket-auto-pipeline/lib/control-facts.sh` `control_facts_control_root`;
`fleetd/tests/test_terminal_decision.py` holds the three together.

**It is not a security boundary.** fleetd, its workers and the person
are one Linux user. A process that unsets the three names and runs this
inside its own pseudo-terminal passes the check, and any process can
write the ledger files by hand. The check makes a bypass a deliberate
act; it guards against accidents.
"""
import argparse
import os
import sys
from pathlib import Path

try:
    from . import content_id as cid
    from . import control_facts_flag as _cff
    from . import control_state as cs
    from . import decisions as dc
    from . import ledger as lg
except ImportError:  # run as a plain script
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fleetd import content_id as cid
    from fleetd import control_facts_flag as _cff
    from fleetd import control_state as cs
    from fleetd import decisions as dc
    from fleetd import ledger as lg

#: The names whose presence means an agent session or a fleetd worker
#: (`human-terminal.sh`, `human_terminal_agent_context`).
AGENT_NAMES = ('CLAUDE_CODE_SESSION_ID', 'FLEET_WORKER_PID',
               'FLEET_GENERATION')
TTY = '/dev/tty'
#: The operator of every terminal decision. The approver's name is
#: never copied into the ledger.
OPERATOR = {'id': 'terminal', 'team': 'local'}
CHANNEL = dc.TERMINAL_CHANNEL
PLAN_QUESTION = 'approve-plan'
PLAN_OPTIONS = ['approve', 'reject']

# Exit codes and results of `confirm`, as `human_terminal_confirm`.
CONFIRMED = 0
NO_TERMINAL = 4
NOT_CONFIRMED = 6


def state_dir(environ=None, repos_root=None):
    """fleetd's state directory as a person's shell finds it, or None
    (`control_facts_flag.person_state_dir`)."""
    return _cff.person_state_dir(environ, repos_root)


def control_path(kind, environ=None, repos_root=None):
    """`control_state.path(kind, state_dir)` for a person's shell, or
    None when no state directory can be found."""
    base = state_dir(environ, repos_root)
    if base is None:
        return None
    try:
        return cs.path(kind, str(base), environ)
    except (cs.ControlStateError, KeyError):
        return None


def ledger_root(environ=None, repos_root=None):
    """The ledger directory fleetd uses, as a person's shell finds it."""
    return control_path('ledger', environ, repos_root)


def agent_context(environ=None):
    """The first of `AGENT_NAMES` that is set and not empty, or None."""
    env = os.environ if environ is None else environ
    for name in AGENT_NAMES:
        if env.get(name):
            return name
    return None


def _open_tty():
    return os.open(TTY, os.O_RDWR | os.O_NOCTTY | os.O_CLOEXEC)


def terminal_present(opener=None):
    """True when the controlling terminal opens for reading and writing
    and is a terminal."""
    try:
        fd = (opener or _open_tty)()
    except OSError:
        return False
    try:
        return os.isatty(fd)
    finally:
        os.close(fd)


def terminal_check(environ=None, opener=None):
    """None when a person drives this; else one line that says why not.
    The line names the variable and never its value."""
    name = agent_context(environ)
    if name is not None:
        return (f'refusing in an agent or fleetd-worker context ({name} '
                f'is set). This is a person\'s decision; run it in your '
                f'own terminal.')
    if not terminal_present(opener):
        return ('no terminal. A person must decide from an interactive '
                'terminal.')
    return None


def authorise(environ=None, opener=None):
    """An `authorise` function for `decisions`: yes only for the terminal
    operator on the terminal channel, and only when `terminal_check`
    finds a person. The check runs at the moment of the decision."""
    def check(operator, channel, type_, ticket):
        return (operator == OPERATOR and channel == CHANNEL
                and terminal_check(environ, opener) is None)
    return check


def confirm(expected, lines, opener=None):
    """Show `lines` on the terminal, then ask for `expected` and read one
    line from the terminal (never stdin). `CONFIRMED` only when the
    answer, with white space removed, equals `expected`; `NO_TERMINAL`
    without a terminal; `NOT_CONFIRMED` on any other answer."""
    if not isinstance(expected, str) or not expected:
        return NOT_CONFIRMED
    try:
        fd = (opener or _open_tty)()
    except OSError:
        return NO_TERMINAL
    try:
        if not os.isatty(fd):
            return NO_TERMINAL
        text = '\n' + ''.join(f'{line}\n' for line in lines)
        text += f'Type {expected} to confirm (anything else aborts): '
        os.write(fd, text.encode('utf-8', 'replace'))
        answer = b''
        while not answer.endswith(b'\n') and len(answer) < 4096:
            chunk = os.read(fd, 1)
            if not chunk:
                break
            answer += chunk
    except OSError:
        return NO_TERMINAL
    finally:
        os.close(fd)
    typed = ''.join(answer.decode('utf-8', 'replace').split())
    return CONFIRMED if typed == expected else NOT_CONFIRMED


def decide(ledger, ticket, type_, compute, question, options, answer,
           environ=None, opener=None, generation=None, plan_id=None,
           position=None, ext=None):
    """Create the request and record the person's decision under one
    hold of the ledger's lock (`decisions.request_and_decide`), on the
    terminal channel. `ext.request_by` is always `terminal`. Returns the
    `decisions.Outcome`."""
    extra = dict(ext or {})
    extra['request_by'] = 'terminal'
    return dc.request_and_decide(
        ledger, ticket, type_, compute, question, options, answer,
        OPERATOR, CHANNEL, authorise(environ, opener),
        generation=generation, plan_id=plan_id, position=position,
        ext=extra)


def _plan_sources(args, out):
    """The plan's sources from the arguments (`--ticket-dir`/`--plan`/
    `--change-dir`, else the way fleetd's facts find it), or None after
    writing the failure lines."""
    if args.ticket_dir:
        if not args.plan:
            out.write('TERMINAL_DECISION=failed\nCODE=NO_PLAN\n')
            return None
        return cid.PlanSources(args.ticket_dir, args.plan, args.change_dir)
    try:
        from . import facts as _facts
    except ImportError:  # run as a plain script
        from fleetd import facts as _facts
    sources = _facts.plan_sources(args.ticket, args.repos_root or '')
    if sources is None:
        out.write('TERMINAL_DECISION=failed\nCODE=NO_PLAN\n')
    return sources


def _plan_id(args, out):
    """`plan-id`: the plan's `plan-v1` content id now, as `plan-approval`
    would compute it (approve.sh takes it before the plan is shown, and
    passes it back as `--expect-content-id`). Reads no ledger and needs no
    terminal. Exit 0 with `CONTENT_ID=<id>`, else 1 with
    `TERMINAL_DECISION=failed` and a `CODE`."""
    sources = _plan_sources(args, out)
    if sources is None:
        return 1
    try:
        computed = cid.compute(args.ticket, 'plan-approval', 'plan-v1',
                               sources)
    except Exception:  # noqa: BLE001 - a failed compute is a refusal
        computed = None
    if computed is None or not getattr(computed, 'ok', False):
        out.write('TERMINAL_DECISION=failed\nCODE=CONTENT_UNREADABLE\n')
        return 1
    out.write(f'CONTENT_ID={computed.content_id}\n')
    return 0


def _plan_approval(args, out):
    if args.root:
        root = Path(args.root)
    else:
        found = ledger_root(repos_root=args.repos_root)
        if found is None:
            return 0
        root = Path(found)
    # No ledger directory (the flag off): nothing to record, nothing said,
    # whoever runs it (design D5). Checked first, so it is always silent.
    if not os.path.lexists(root):
        return 0
    # A root that is there and cannot be used is a failure, never silence.
    if root.is_symlink() or not root.is_dir():
        out.write('TERMINAL_DECISION=failed\nCODE=LEDGER_ROOT_REFUSED\n')
        return 1
    problem = terminal_check()
    if problem is not None:
        print(f'terminal_decision: {problem}', file=sys.stderr)
        return NO_TERMINAL
    sources = _plan_sources(args, out)
    if sources is None:
        return 1
    expect = args.expect_content_id
    changed = []

    def compute():
        # Computed once, before the ledger's lock (decisions.
        # request_and_decide). With `--expect-content-id` the decision is
        # bound to the plan the person was shown: a plan that differs now
        # is refused and nothing is recorded.
        computed = cid.compute(args.ticket, 'plan-approval', 'plan-v1',
                               sources)
        if (expect and getattr(computed, 'ok', False)
                and computed.content_id != expect):
            changed.append(computed.content_id)
            raise _PlanChanged()
        return computed

    ledger = lg.Ledger(str(root), log=lambda line: None)
    outcome = decide(
        ledger, args.ticket, 'plan-approval', compute,
        PLAN_QUESTION, PLAN_OPTIONS, 'approve')
    if changed:
        out.write('TERMINAL_DECISION=failed\nCODE=PLAN_CHANGED\n')
        return 1
    if not outcome.ok:
        out.write(f'TERMINAL_DECISION=failed\nCODE={outcome.code}\n')
        return 1
    out.write(f"TERMINAL_DECISION=recorded\n"
              f"CONTENT_ID={outcome.record['content_id']}\n")
    return 0


class _PlanChanged(Exception):
    """The plan's content id differs from `--expect-content-id`."""


def main(argv=None, out=None):
    out = out or sys.stdout
    parser = argparse.ArgumentParser(prog='terminal_decision.py')
    sub = parser.add_subparsers(dest='command', required=True)
    plan = sub.add_parser('plan-approval')
    plan.add_argument('--ticket', required=True)
    plan.add_argument('--root')
    plan.add_argument('--repos-root')
    plan.add_argument('--ticket-dir')
    plan.add_argument('--plan',
                      choices=(cid.PLAN_SIMPLE, cid.PLAN_OPENSPEC))
    plan.add_argument('--change-dir')
    plan.add_argument('--expect-content-id')
    ident = sub.add_parser('plan-id')
    ident.add_argument('--ticket', required=True)
    ident.add_argument('--repos-root')
    ident.add_argument('--ticket-dir')
    ident.add_argument('--plan',
                       choices=(cid.PLAN_SIMPLE, cid.PLAN_OPENSPEC))
    ident.add_argument('--change-dir')
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 2 if exc.code else 0
    if args.command == 'plan-id':
        return _plan_id(args, out)
    if not args.root and not args.repos_root and not state_dir():
        # Nowhere to look: the same silence as an absent ledger.
        return 0
    return _plan_approval(args, out)


if __name__ == '__main__':
    sys.exit(main())
