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
    same `plan-v1` id: under the tickets root first (`--tickets-root`,
    else the working directory when it holds `.ticket-auto` or is the
    folder fleetd runs workers in (`FLEETD_WORKSPACE`, else the folder of
    the pipeline log directory `logs`), as where `approve.sh` runs; else
    that folder), then under `--repos-root`. The same holds for notes.md in
    every command.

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

    python3 fleetd/terminal_decision.py questions --ticket T \\
        [--repos-root DIR] [--facts-dir DIR] [--root LEDGER_DIR]

    Slice 4b (design D3): what `approve.sh` shows before a person releases
    questions. Every open control key (`CONTROL_OPEN_KEYS` of the ticket's
    facts file) with the bullet that matches it, else an answered bullet,
    else its stored text from the ledger (read without a lock, only when
    the ledger directory exists), else its prefix alone; then every open
    bullet of notes.md that no key took. Output: `QUESTIONS=<n>`,
    `KEYS=<comma-separated prefixes>`, then one line per question,
    `Q<TAB><prefix><TAB><mark><TAB><text>` (`facts.list_questions`; the
    text is worker text, printable characters only). No terminal needed,
    nothing written. Exit 0, or 1 with `TERMINAL_DECISION=failed`.

    `plan-approval` also takes `--questions P1,P2` (the prefixes shown,
    recorded as `ext.questions`), `--expect-keys P1,P2` (the list must
    still be the one shown, else `CODE=QUESTIONS_CHANGED` and nothing is
    recorded) and `--release` (the already-approved path: `ext.via` is
    `question-release`; the decision is a plan-approval of the plan as it
    stands, the one the person was shown).

    python3 fleetd/terminal_decision.py plan-rejection --ticket T \\
        [--root LEDGER_DIR | --repos-root DIR] \\
        [--ticket-dir DIR --plan simple-fix|openspec [--change-dir DIR]] \\
        [--stage STAGE]

    Slice 4b (design D5): `reject.sh`'s entry. The same resolver, terminal
    check and silence as `plan-approval`; records a `plan-approval`
    decision with answer `reject` for the rejected plan. fleetd resets the
    ticket's class from it (D3a). `--stage` is the manifest stage reject.sh
    read before the reject; it goes into the decision's `ext.stage` (one
    word of letters, else left out), and fleetd resets the class only when
    it is at or before the gate or fleetd's position is. `TERMINAL_DECISION=
    recorded`, else `failed` with a `CODE`.

    python3 fleetd/terminal_decision.py directive-change --epic E \\
        [--reject] [--root LEDGER_DIR | --repos-root DIR]

    Slice 6b-C (plan-6b 3.5): a person confirms (or, with `--reject`,
    rejects) the change episode of epic E's Branch Directive that holds
    its children. `bin/fleet-directive-confirm.sh` runs it. In order:
    the terminal check (any of `AGENT_NAMES`, or no terminal: exit 4,
    nothing read); the ledger directory (none: exit 1 `CODE=NO_LEDGER`;
    a link or a file: `LEDGER_ROOT_REFUSED`; faulted:
    `LEDGER_UNAVAILABLE`); the epic's directive notes read without the
    lock by fleetd's own rule (`facts.directive_entry_from_records`). No
    change episode: exit 3, unless fleetd holds a child for the epic (its
    hold file) and the note that opened the episode is not in the ledger
    yet: exit 1 `CODE=EPISODE_NOT_RECORDED`. Then what changes is shown
    (no tracker read), and the person types the first 12 characters of
    the new record's sha256 (the same token for `--reject`, so a reject is
    bound to what was shown): exit 6 on another answer. The request and
    the decision (type `directive-change`, content `directive-v1` of the
    pending record, `ext`: `episode`, `from`, `to`, `request_by:
    terminal`) are written under one hold of the lock; a pending record
    or episode that changed since it was shown records nothing (exit 1
    `CODE=DIRECTIVE_CHANGED_AGAIN`). Exit 0 `TERMINAL_DECISION=recorded`;
    fleetd takes it up at its next control-hold pass. Exit 2: usage.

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
import json
import os
import re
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
# One stage name, as reject.sh passes it with `--stage` (facts._STAGE).
_STAGE_WORD = re.compile(r'[A-Za-z]{1,32}\Z')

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
    sources = _facts.plan_sources(args.ticket, args.repos_root or '',
                                  _tickets_root(args))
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
        # No display: the id is the same, and a plan over the display limit
        # still has one (fleetd's policy record computes it so too; the
        # implement gate compares the two, review of #1002 M2).
        computed = cid.compute(args.ticket, 'plan-approval', 'plan-v1',
                               sources, display=False)
    except Exception:  # noqa: BLE001 - a failed compute is a refusal
        computed = None
    if computed is None or not getattr(computed, 'ok', False):
        out.write('TERMINAL_DECISION=failed\nCODE=CONTENT_UNREADABLE\n')
        return 1
    out.write(f'CONTENT_ID={computed.content_id}\n')
    return 0


def _ledger_dir(args):
    """(Path, None), or (None, exit code) when there is nothing to do (no
    ledger directory: silent) or the root cannot be used."""
    if args.root:
        root = Path(args.root)
    else:
        found = ledger_root(repos_root=args.repos_root)
        if found is None:
            return None, 0
        root = Path(found)
    if not os.path.lexists(root):
        return None, 0
    return root, None


def _shown_keys(args):
    """The prefixes `questions` lists now for this ticket (the list a
    person is shown), or None when it cannot be read."""
    try:
        facts_dir = getattr(args, 'facts_dir', None) or control_path(
            'facts', repos_root=args.repos_root)
        prefixes = _open_keys(args.ticket, facts_dir)
        notes = _notes(args.ticket, args.repos_root,
                       getattr(args, 'ticket_dir', None), _tickets_root(args))
        bullets = _facts_module().read_questions(notes) if notes else []
        stored = _stored_texts(args.ticket, getattr(args, 'root', None),
                               args.repos_root)
        return [p for p, _m, _t in _facts_module().list_questions(
            prefixes, bullets, stored)]
    except Exception:  # noqa: BLE001 - read as "cannot tell"
        return None


def _plan_approval(args, out, answer='approve'):
    root, done = _ledger_dir(args)
    # No ledger directory (the flag off): nothing to record, nothing said,
    # whoever runs it (design D5). Checked first, so it is always silent.
    if root is None:
        return done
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
    expect = getattr(args, 'expect_content_id', None)
    questions = _facts_module().parse_prefixes(
        getattr(args, 'questions', None) or '')
    ext = {}
    if answer == 'approve' and (questions or getattr(args, 'release',
                                                     False)):
        ext['questions'] = questions
    if getattr(args, 'release', False):
        ext['via'] = 'question-release'
    # A rejection carries the stage reject.sh read before `flow.sh
    # human-reject` moved the ticket to Todo (round 2 of the slice 4b
    # review, R2-1): fleetd judges whether the reset is plausible on it.
    # A word that is not one stage name is left out, never refused.
    stage = getattr(args, 'stage', None)
    if (answer == 'reject' and isinstance(stage, str)
            and _STAGE_WORD.match(stage)):
        ext['stage'] = stage
    expect_keys = getattr(args, 'expect_keys', None)
    if expect_keys is not None:
        now = _shown_keys(args)
        if now is None or sorted(now) != sorted(
                _facts_module().parse_prefixes(expect_keys)):
            out.write('TERMINAL_DECISION=failed\nCODE=QUESTIONS_CHANGED\n')
            return 1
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
        PLAN_QUESTION, PLAN_OPTIONS, answer, ext=ext or None)
    if changed:
        out.write('TERMINAL_DECISION=failed\nCODE=PLAN_CHANGED\n')
        return 1
    if not outcome.ok:
        out.write(f'TERMINAL_DECISION=failed\nCODE={outcome.code}\n')
        return 1
    out.write(f"TERMINAL_DECISION=recorded\n"
              f"CONTENT_ID={outcome.record['content_id']}\n")
    return 0


def _facts_module():
    try:
        from . import facts as _facts
    except ImportError:  # run as a plain script
        from fleetd import facts as _facts
    return _facts


def _open_keys(tid, facts_dir):
    """`CONTROL_OPEN_KEYS` of the ticket's facts file, as prefixes; [] when
    there is no readable file. The file is fleetd's, read as text through
    the hardened reader (a worker can write it: a planted prefix only adds
    a line to what the person is shown, F11m2)."""
    if not facts_dir or not _facts_module()._TICKET.match(tid or ''):
        return []
    try:
        from . import worker_file as _wf
    except ImportError:  # run as a plain script
        from fleetd import worker_file as _wf
    try:
        read = _wf.read_one_shot_path(
            os.path.join(str(facts_dir), f'{tid}.facts'), limit=64 * 1024)
    except Exception:  # noqa: BLE001
        return []
    if not read.ok:
        return []
    for line in read.data.decode('utf-8', 'replace').splitlines():
        if line.startswith('CONTROL_OPEN_KEYS='):
            return _facts_module().parse_prefixes(line.split('=', 1)[1])
    return []


def _known_tickets_root(repos_root):
    """The folder a worker runs in, as fleetd finds it
    (`supervisor._tickets_root`): `FLEETD_WORKSPACE` when absolute, else the
    folder that holds the pipeline log directory `logs`, by the rule of
    `control_state.resolved_log_dir`: an absolute `FLEET_PIPELINE_LOG_DIR`,
    else, only when `FLEET_CONTROL_STATE_DIR` is not set, the anchor under
    REPOS_ROOT (a file a worker can write, which control does not read in
    that layout). ''."""
    workspace = os.environ.get('FLEETD_WORKSPACE') or ''
    if os.path.isabs(workspace):
        return os.path.normpath(workspace)
    setting = os.environ.get('FLEET_PIPELINE_LOG_DIR') or ''
    if cs.split():
        logs = Path(setting if setting.startswith('/') else '')
    else:
        try:
            from . import log_dir as _log_dir
        except ImportError:  # run as a plain script
            from fleetd import log_dir as _log_dir
        # The two names the resolver reads, no more.
        logs = Path(_log_dir.resolve_log_dir(env={
            'FLEET_PIPELINE_LOG_DIR': setting,
            'REPOS_ROOT': repos_root or os.environ.get('REPOS_ROOT') or '',
        }) or '')
    if logs.is_absolute() and logs.name == 'logs':
        return str(logs.parent)
    return ''


def _tickets_root(args):
    """`--tickets-root`; else the working directory when it is a tickets
    root: it holds a `.ticket-auto` folder, or it is the folder fleetd
    finds (`_known_tickets_root`). approve.sh, and gate-check under fleetd,
    run there. Else that known folder, and '' when there is none: then
    REPOS_ROOT alone is searched. A person who runs this from another
    folder never has that folder searched first: a workspace of the same
    name there would give another plan, so another `plan-v1` id."""
    given = getattr(args, 'tickets_root', None)
    if given:
        return given
    known = _known_tickets_root(getattr(args, 'repos_root', None) or '')
    try:
        here = os.getcwd()
    except OSError:
        return known
    marker = os.path.join(here, '.ticket-auto')
    if os.path.isdir(marker) and not os.path.islink(marker):
        return here
    try:
        if known and os.path.samefile(here, known):
            return here
    except OSError:
        pass
    return known


def _notes(tid, repos_root, ticket_dir=None, tickets_root=''):
    """notes.md through the hardened reader: of `ticket_dir` when given,
    else of the ticket's directory under the tickets root, then under
    REPOS_ROOT."""
    if ticket_dir:
        try:
            from . import worker_file as _wf
        except ImportError:  # run as a plain script
            from fleetd import worker_file as _wf
        read = _wf.read_one_shot_path(os.path.join(ticket_dir,
                                                   cid.NOTES_FILE))
        return read.data if read.ok else None
    return _facts_module().read_notes(tid, repos_root or '', tickets_root)


def _stored_texts(tid, root, repos_root):
    """{key: stored text} from the ledger, read without a lock, or {}
    when the person's side does not reach it."""
    if root:
        found = Path(root)
    else:
        path = ledger_root(repos_root=repos_root)
        if path is None:
            return {}
        found = Path(path)
    if not found.is_dir() or found.is_symlink():
        return {}
    scan = lg.scan(str(found), keep=lg.KEEP_ALL)
    return _facts_module().stored_question_texts(scan.records, tid)


def _questions(args, out):
    if not _facts_module()._TICKET.match(args.ticket or ''):
        out.write('TERMINAL_DECISION=failed\nCODE=BAD_TICKET\n')
        return 1
    facts_dir = args.facts_dir or control_path('facts',
                                               repos_root=args.repos_root)
    try:
        prefixes = _open_keys(args.ticket, facts_dir)
        notes = _notes(args.ticket, args.repos_root, args.ticket_dir,
                       _tickets_root(args))
        facts = _facts_module()
        bullets = facts.read_questions(notes) if notes else []
        stored = _stored_texts(args.ticket, args.root, args.repos_root)
        listed = facts.list_questions(prefixes, bullets, stored)
    except Exception:  # noqa: BLE001 - a listing never raises out
        out.write('TERMINAL_DECISION=failed\nCODE=QUESTIONS_UNREADABLE\n')
        return 1
    out.write(f'QUESTIONS={len(listed)}\n')
    out.write('KEYS=' + ','.join(p for p, _m, _t in listed) + '\n')
    for prefix, mark, text in listed:
        out.write(f'Q\t{prefix}\t{mark}\t{text}\n')
    return 0


class _PlanChanged(Exception):
    """The plan's content id differs from `--expect-content-id`."""


# ── slice 6b-C: the directive change (plan-6b 3.5) ──────────────────────────

# Exit 3: no change episode to decide.
NOTHING_PENDING = 3
DIRECTIVE_ANSWERS = {False: 'confirm', True: 'reject'}
_SHOWN_HELD = 20


class _DirectiveChangedAgain(Exception):
    """The epic's pending record or episode moved since it was shown."""


def _directive_pending(root, epic):
    """(reader, entry, pending) from the ledger at `root`, read without the
    lock. `pending` is None when the epic has no change episode."""
    reader = lg.open_reader(str(root))
    if reader.fault:
        return reader, None, None
    entry = _facts_module().directive_entry_from_records(reader.records,
                                                         epic)
    pending = entry.get('pending') if entry is not None else None
    return reader, entry, pending


def _held_children(epic, repos_root):
    """The tickets fleetd's hold file shows paused as `DIRECTIVE_CHANGED`
    for `epic` (read only, best effort: [] on any failure)."""
    try:
        try:
            from . import worker_file as _wf
        except ImportError:  # run as a plain script
            from fleetd import worker_file as _wf
        path = control_path('control-hold', repos_root=repos_root)
        if path is None:
            return []
        read = _wf.read_one_shot_path(str(path), limit=8 * 1024 * 1024)
        if not read.ok:
            return []
        data = json.loads(read.data.decode('utf-8', 'replace'))
        tickets = data.get('tickets') if isinstance(data, dict) else None
        if not isinstance(tickets, dict):
            return []
        ticket_re = _facts_module()._TICKET
        out = []
        for tid, row in tickets.items():
            pause = row.get('pause') if isinstance(row, dict) else None
            if (isinstance(tid, str) and ticket_re.match(tid)
                    and isinstance(pause, dict)
                    and pause.get('code') == 'DIRECTIVE_CHANGED'
                    and pause.get('ref') == epic):
                out.append(tid)
        return sorted(out)
    except Exception:  # noqa: BLE001 - a display aid only
        return []


def switch_live(path):
    """True when `control-facts.on` at `path` names a live fleetd (pid and
    start time as /proc shows them): the Python twin of
    `control_facts_switch_live` in `lib/control-facts.sh`."""
    try:
        try:
            from . import worker_file as _wf
        except ImportError:  # run as a plain script
            from fleetd import worker_file as _wf
        read = _wf.read_one_shot_path(str(path), limit=256)
        if not read.ok:
            return False
        values = {}
        for line in read.data.decode('ascii', 'replace').splitlines():
            name, sep, value = line.partition('=')
            if sep and name in ('FLEETD_PID', 'FLEETD_START'):
                values.setdefault(name, value)
        pid, start = values.get('FLEETD_PID', ''), values.get(
            'FLEETD_START', '')
        if not (re.fullmatch(r'[1-9][0-9]{0,9}', pid)
                and re.fullmatch(r'[0-9]{1,20}', start)):
            return False
        with open(f'/proc/{pid}/cmdline', 'rb') as handle:
            cmd = handle.read().replace(b'\0', b' ').decode('utf-8',
                                                              'replace')
        if 'fleetd/__main__.py' not in cmd:
            return False
        with open(f'/proc/{pid}/stat', encoding='ascii',
                  errors='replace') as handle:
            stat = handle.read()
        return stat.rsplit(') ', 1)[1].split()[19] == start
    except Exception:  # noqa: BLE001 - not live
        return False


def _directive_lines(epic, entry, pending, reader, held):
    """What the person is shown before typing the token: validated words,
    ids and numbers only (the fields passed fleetd's checks)."""
    facts = _facts_module()
    old = entry.get('effective') or facts.absent_directive()
    new = pending['record']
    marks = facts.directive_field_marks(old, new)
    names = {'branch': 'Branch', 'merge_policy': 'Merge Policy',
             'uat_policy': 'UAT Policy'}
    episode = pending['episode_seq']
    when = ''
    for record in reader.records:
        if record.get('seq') == episode:
            when = record.get('ts') or ''
            break
    lines = [f'Epic {epic}: its Branch Directive changed and fleetd holds '
             'its children until a person decides.',
             f'Change episode {episode}' + (f', seen by fleetd at {when}'
                                            if when else '') + '.', '']
    for key in facts.DIRECTIVE_FIELDS:
        before = old['fields'].get(key, '') or 'none'
        after = new['fields'].get(key, '') or 'none'
        mark = '  (loosens)' if marks.get(key) == facts.KIND_LOOSEN else ''
        lines.append(f'  {names[key]:<13} {before} -> {after}{mark}')
    for key, label in (('base', 'Base'), ('sync_policy', 'Sync Policy')):
        before = (old.get('extra') or {}).get(key, '') or 'none'
        after = (new.get('extra') or {}).get(key, '') or 'none'
        lines.append(f'  {label:<13} {before} -> {after}  (not compared)')
    lines.append('')
    if held:
        shown = ', '.join(held[:_SHOWN_HELD])
        more = len(held) - _SHOWN_HELD
        lines.append(f'Held children ({len(held)}): {shown}'
                     + (f' and {more} more' if more > 0 else '') + '.')
    else:
        lines.append('Held children: none shown in fleetd\'s hold file.')
    lines.append('fleetd did not read the tracker for this: check the epic '
                 'in the tracker before you decide.')
    return lines


def _directive_change(args, out):
    facts = _facts_module()
    epic = args.epic
    if not isinstance(epic, str) or not facts._TICKET.match(epic):
        print('terminal_decision: --epic needs an issue id such as ABC-12',
              file=sys.stderr)
        return 2
    answer = DIRECTIVE_ANSWERS[bool(args.reject)]
    # 1. A person, first: nothing is read before this (F10).
    problem = terminal_check()
    if problem is not None:
        print(f'terminal_decision: {problem}', file=sys.stderr)
        return NO_TERMINAL
    # 2. The ledger directory.
    if args.root:
        root = Path(args.root)
    else:
        found = ledger_root(repos_root=args.repos_root)
        root = Path(found) if found is not None else None
    if root is None or not os.path.lexists(root):
        out.write('TERMINAL_DECISION=failed\nCODE=NO_LEDGER\n')
        print('fleet-directive-confirm: no control-facts ledger here; fleetd '
              'does not run with FLEET_CONTROL_FACTS, so there is nothing to '
              'confirm.', file=sys.stderr)
        return 1
    if root.is_symlink() or not root.is_dir():
        out.write('TERMINAL_DECISION=failed\nCODE=LEDGER_ROOT_REFUSED\n')
        return 1
    # 3. The epic's change episode, by fleetd's own rule.
    reader, entry, pending = _directive_pending(root, epic)
    if reader.fault:
        if reader.fault == lg.NO_LEDGER:
            out.write('TERMINAL_DECISION=failed\nCODE=NO_LEDGER\n')
            return 1
        out.write('TERMINAL_DECISION=failed\nCODE=LEDGER_UNAVAILABLE\n')
        print('fleet-directive-confirm: the ledger cannot be read; repair '
              'the ledger, then run this again.', file=sys.stderr)
        return 1
    held = _held_children(epic, args.repos_root)
    if pending is None:
        if held:
            out.write('TERMINAL_DECISION=failed\n'
                      'CODE=EPISODE_NOT_RECORDED\n')
            print(f'fleet-directive-confirm: fleetd holds children of {epic}'
                  ' but has not written the change to its ledger yet; try '
                  'again in a minute.', file=sys.stderr)
            return 1
        out.write('TERMINAL_DECISION=none\n')
        print(f'fleet-directive-confirm: epic {epic} has no Branch Directive '
              'change waiting for a person; nothing to confirm.',
              file=sys.stderr)
        return NOTHING_PENDING
    episode = pending['episode_seq']
    if not isinstance(episode, int) or isinstance(episode, bool):
        out.write('TERMINAL_DECISION=failed\nCODE=EPISODE_NOT_RECORDED\n')
        return 1
    record = pending['record']
    sha = record['sha256']
    effective = entry.get('effective')
    from_sha = (effective.get('sha256') if isinstance(effective, dict)
                else None)
    # 4. and 5. Show, then the token.
    lines = _directive_lines(epic, entry, pending, reader, held)
    lines.append('')
    lines.append(f'This records: {answer} the change '
                 f'(episode {episode}).')
    token = sha[:12]
    typed = confirm(token, lines)
    if typed != CONFIRMED:
        out.write('TERMINAL_DECISION=failed\nCODE=NOT_CONFIRMED\n'
                  if typed == NOT_CONFIRMED else '')
        return typed
    # 6. The request and the decision, bound to the episode shown.

    moved = []

    def fetch(_ticket, _type, _scheme):
        # Read again just before the lock: the decision is bound to the
        # episode and record shown, or nothing is recorded.
        _r, _e, now = _directive_pending(root, epic)
        if (now is None or now['episode_seq'] != episode
                or now['record']['sha256'] != sha):
            moved.append(True)
            raise _DirectiveChangedAgain()
        return {'epic': epic, 'directive_sha256': sha}

    def compute():
        return cid.compute(epic, facts.DIRECTIVE_REQUEST_TYPE,
                           facts.DIRECTIVE_REQUEST_SCHEME, fetch=fetch,
                           display=False)

    ledger = lg.Ledger(str(root), log=lambda line: None)
    ext = {'episode': episode, 'to': sha}
    if from_sha:
        ext['from'] = from_sha
    outcome = decide(
        ledger, epic, facts.DIRECTIVE_REQUEST_TYPE, compute,
        facts.DIRECTIVE_REQUEST_QUESTION,
        list(facts.DIRECTIVE_REQUEST_OPTIONS), answer, ext=ext)
    if moved:
        out.write('TERMINAL_DECISION=failed\nCODE=DIRECTIVE_CHANGED_AGAIN\n')
        print('fleet-directive-confirm: the change moved since it was shown;'
              ' nothing recorded. Run this again.', file=sys.stderr)
        return 1
    if not outcome.ok:
        out.write(f'TERMINAL_DECISION=failed\nCODE={outcome.code}\n')
        return 1
    out.write(f'TERMINAL_DECISION=recorded\nANSWER={answer}\n'
              f'EPISODE={episode}\n')
    switch = control_path('facts-switch', repos_root=args.repos_root)
    if switch is None or not switch_live(switch):
        print('fleet-directive-confirm: fleetd is not running with control '
              'facts; nothing is released until it runs.', file=sys.stderr)
    elif answer == 'confirm':
        print(f'fleet-directive-confirm: recorded. fleetd releases the '
              f'children of {epic} at its next control-hold pass.',
              file=sys.stderr)
    else:
        print(f'fleet-directive-confirm: recorded. The children of {epic} '
              'stay held until the directive is put back in the tracker.',
              file=sys.stderr)
    return 0


#: The commands that record a person's decision.
RECORDING = ('plan-approval', 'plan-rejection', 'directive-change')


def managed_refusal(subject):
    """What a person reads instead, in a managed deployment
    (control-enforcement 8.3; bash twin: `managed_refuse`)."""
    return (f'This Dexter records decisions in its dashboard. Open {subject} '
            f'there, then Decisions. Nothing was recorded.')


def main(argv=None, out=None, deployment=None):
    out = out or sys.stdout
    parser = argparse.ArgumentParser(prog='terminal_decision.py')
    sub = parser.add_subparsers(dest='command', required=True)
    plan = sub.add_parser('plan-approval')
    plan.add_argument('--ticket', required=True)
    plan.add_argument('--root')
    plan.add_argument('--repos-root')
    plan.add_argument('--tickets-root')
    plan.add_argument('--ticket-dir')
    plan.add_argument('--plan',
                      choices=(cid.PLAN_SIMPLE, cid.PLAN_OPENSPEC))
    plan.add_argument('--change-dir')
    plan.add_argument('--expect-content-id')
    plan.add_argument('--questions')
    plan.add_argument('--expect-keys')
    plan.add_argument('--release', action='store_true')
    plan.add_argument('--facts-dir')
    reject = sub.add_parser('plan-rejection')
    reject.add_argument('--ticket', required=True)
    reject.add_argument('--root')
    reject.add_argument('--repos-root')
    reject.add_argument('--tickets-root')
    reject.add_argument('--ticket-dir')
    reject.add_argument('--plan',
                        choices=(cid.PLAN_SIMPLE, cid.PLAN_OPENSPEC))
    reject.add_argument('--change-dir')
    reject.add_argument('--stage')
    listing = sub.add_parser('questions')
    listing.add_argument('--ticket', required=True)
    listing.add_argument('--repos-root')
    listing.add_argument('--tickets-root')
    listing.add_argument('--facts-dir')
    listing.add_argument('--root')
    listing.add_argument('--ticket-dir')
    ident = sub.add_parser('plan-id')
    ident.add_argument('--ticket', required=True)
    ident.add_argument('--repos-root')
    ident.add_argument('--tickets-root')
    ident.add_argument('--ticket-dir')
    ident.add_argument('--plan',
                       choices=(cid.PLAN_SIMPLE, cid.PLAN_OPENSPEC))
    ident.add_argument('--change-dir')
    change = sub.add_parser('directive-change')
    change.add_argument('--epic', required=True)
    change.add_argument('--reject', action='store_true')
    change.add_argument('--root')
    change.add_argument('--repos-root')
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 2 if exc.code else 0
    if args.command in RECORDING and deployment is not None:
        from fleetd import enforce
        if enforce.strict(deployment):
            # The ledger there is fleetd's own: a record of this process
            # would be a `cooperative` one, and fleetd would refuse to run
            # on that ledger.
            print(managed_refusal(getattr(args, 'ticket', None)
                                  or args.epic), file=sys.stderr)
            return NO_TERMINAL
    if args.command == 'directive-change':
        # Never silent: a person ran it on purpose (plan-6b 3.5).
        return _directive_change(args, out)
    if args.command == 'plan-id':
        return _plan_id(args, out)
    if args.command == 'questions':
        return _questions(args, out)
    if not args.root and not args.repos_root and not state_dir():
        # Nowhere to look: the same silence as an absent ledger.
        return 0
    if args.command == 'plan-rejection':
        return _plan_approval(args, out, answer='reject')
    return _plan_approval(args, out)


def _open_zones(deployment_file):
    """The deployment, with what it asks for set up. Two-user deployment:
    the plan, `notes.md` and the manifest are in a worker's folder, so they
    are reached by descriptor with no link followed (two-user-split, slice
    P3). With no deployment file nothing is set up."""
    from fleetd import assurance
    deployment = assurance.load(deployment_file)
    cs.open_worker_zones(deployment, state_dir())
    return deployment


if __name__ == '__main__':
    from fleetd.assurance import DEPLOYMENT_FILE
    sys.exit(main(deployment=_open_zones(DEPLOYMENT_FILE)))
