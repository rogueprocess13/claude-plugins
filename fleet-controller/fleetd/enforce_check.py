"""Is every part of the enforcement in place in this process? The item
`enforcement` of a managed deployment's self-check (control-enforcement,
slice E4, task 5.7). Until it passes nothing starts.

It looks at what runs, not at a constant: each part is asked a question with
a known answer, on the running supervisor and on the running server's own
handler, and the code of the functions that start a worker is read for the
name of the guard and of the judge. No question writes a record, starts a
worker or sends anything. A part that cannot be asked is missing.

Limit: the read of the code finds a name the function uses, not a call
before the start. A function that names the guard or the judge in a branch
that never runs, after the start, or without calling it, passes. The check
finds a part that was removed or replaced; the order of the calls is held
by the tests of the functions themselves.
"""

import email.message
import io
import sys

try:
    from . import assurance
    from . import decision_http
    from . import enforce
    from . import spawn_backend
except ImportError:  # run as a plain script
    from fleetd import assurance
    from fleetd import decision_http
    from fleetd import enforce
    from fleetd import spawn_backend

INCOMPLETE = 'ENFORCEMENT_INCOMPLETE'
#: No ticket can have this id (`facts._TICKET`).
NOBODY = '-'

_START = enforce.Inputs(
    step='STEP_4', mode='semi-auto', cls='complex', open='none',
    person='none', person_run='', person_plan='', policy='none', plan='ok',
    step4=False, no_after=False, reconciled=False, unread='none')
_YES = {'person': 'yes', 'person_run': 'this', 'person_plan': 'same'}
#: What differs from `_START`, and the rule's answer.
_RULE = (
    ({}, enforce.HOLD),
    ({'mode': 'manual', 'cls': 'simple', 'policy': 'same'}, enforce.HOLD),
    ({'mode': ''}, enforce.HOLD),
    (_YES, enforce.SPAWN),
    ({**_YES, 'person_plan': 'changed'}, enforce.HOLD),
    ({**_YES, 'person_run': 'earlier'}, enforce.HOLD),
    ({**_YES, 'open': 'some'}, enforce.HOLD),
    ({**_YES, 'open': 'unknown'}, enforce.WAIT),
    ({**_YES, 'unread': 'again'}, enforce.BACK),
    ({**_YES, 'plan': 'unreadable'}, enforce.WAIT),
    ({'mode': 'auto'}, enforce.POLICY),
    ({'mode': 'auto', 'policy': 'same'}, enforce.SPAWN),
    ({'mode': 'auto', 'policy': 'changed'}, enforce.POLICY),
    ({'mode': 'auto', 'policy': 'same', 'person': 'no', 'person_run': 'this',
      'person_plan': 'same'}, enforce.BACK),
    ({**_YES, 'step': 'STEP_4_5'}, enforce.BACK),
    ({**_YES, 'step': 'STEP_99'}, enforce.WAIT),
)
#: The functions that bring a phase's worker to its start, and what each
#: one has to call before.
_CALLS = {
    'GUARD': (('spawn_phase', '_enforce_guard'),
              ('spawn_router_aux', '_enforce_guard_aux')),
    'JUDGE': (('_dispatch_step_locked', '_judged_locked'),
              ('_dispatch_sequence_locked', '_judged_locked'),
              ('_spawn_retry_locked', '_judged_locked'),
              ('_judged_locked', '_judge_locked')),
}


def missing(supervisor, spawner=''):
    """The parts that are not in place, '' when all are, as one code:
    `ENFORCEMENT_INCOMPLETE_<PART>...`. `spawner`: the code of the item of
    that name."""
    parts = []
    for name, check in (
            ('RULE', lambda: _rule(supervisor)),
            ('GUARD', lambda: _guard(supervisor)),
            ('JUDGE', lambda: _judge(supervisor)),
            ('ROUTES', lambda: _routes(supervisor)),
            ('SPAWNER', lambda: not spawner
             and spawn_backend.get().remote_workers is True)):
        try:
            there = check()
        except Exception as exc:  # noqa: BLE001 - cannot tell is missing
            print(f'fleetd: enforcement check {name}: '
                  f'{type(exc).__name__}: {exc}', file=sys.stderr)
            there = False
        if there is not True:
            parts.append(name)
    return '_'.join([INCOMPLETE, *parts]) if parts else ''


def _rule(_supervisor):
    managed = assurance.Deployment(assurance.TRUSTED, True, True, {}, '')
    bad = assurance.Deployment(assurance.BAD, True, False, {}, '')
    return (all(enforce.judge(_START._replace(**change)).kind == kind
                for change, kind in _RULE)
            and not enforce.ready(managed, None, None).ok
            and not enforce.ready(bad, None, None).ok
            and enforce.merge_code(False, 'auto', 'none') == 'NOT_READY'
            and enforce.merge_code(True, 'semi-auto', 'none') != ''
            and enforce.merge_code(True, 'auto', 'some') != '')


def _names(code):
    """Every name a function's code uses, with the functions inside it."""
    found = set(code.co_names)
    for value in code.co_consts:
        if hasattr(value, 'co_names'):
            found |= _names(value)
    return found


def _called(supervisor, part):
    return all(
        wanted in _names(getattr(supervisor, name).__func__.__code__)
        for name, wanted in _CALLS[part])


def _guard(supervisor):
    """A ticket that nobody started is refused by both guards."""
    for ask in (lambda: supervisor._enforce_guard(NOBODY, 'STEP_4', 'STEP_4',
                                                  0, None),
                lambda: supervisor._enforce_guard_aux(
                    NOBODY, {'kind': 'inspector'})):
        try:
            ask()
            return False
        except Exception as exc:  # noqa: BLE001 - which one is looked at
            if type(exc).__name__ != 'EnforceRefused':
                raise
    return _called(supervisor, 'GUARD')


def _judge(supervisor):
    with supervisor._state_lock:
        kind = supervisor._judge_locked(NOBODY, 'STEP_4')[0]
    return kind == enforce.WAIT and _called(supervisor, 'JUDGE')


def _routes(supervisor):
    """The running server's own handler, asked for each route without the
    token: each one is there and refuses. (On a TCP port the code is another
    one: no decision is taken there.)"""
    server = supervisor._health_server
    httpd, thread = server._httpd, server._thread
    if httpd is None or not thread.is_alive():
        return False
    kind = httpd.RequestHandlerClass
    if kind.supervisor is not supervisor or not kind.control_token:
        return False
    for route in decision_http.ROUTES:
        method, path = route.replace('<request>', '0' * 32).split()
        got = []
        handler = kind.__new__(kind)
        handler.server, handler.path = httpd, path
        handler.headers = email.message.Message()
        handler.rfile, handler.wfile = io.BytesIO(), io.BytesIO()
        handler.asked_by_check = True
        handler._send_json = lambda *answer, into=got: into.append(answer)
        handler.send_error = lambda status, *_, into=got: into.append(
            (status, {}))
        getattr(handler, f'do_{method}')()
        if [(status, body.get('code')) for status, body in got] != [
                (401, 'TOKEN_INVALID')]:
            return False
    return True
