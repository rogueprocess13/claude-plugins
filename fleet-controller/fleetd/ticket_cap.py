"""How many tickets fleetd works at once, changed while it runs
(plugin-repo-split, `fleetd-runtime-cap`).

Two files in the control directory (the state directory unless
`FLEET_CONTROL_STATE_DIR` is set):

    fleetd-ticket-cap        one whole number from 1 to 99. Written from
                             outside fleetd, by a rename in the same folder.
    fleetd-ticket-cap.last   the last good number fleetd read. Written by
                             fleetd only.

The answer, in this order:

    1. the cap file, when it holds a good number;
    2. the last good number, when the cap file is missing or no good;
    3. the start value (`FLEET_MAX_CONCURRENT`), when there never was one.

So a cap file that is removed or damaged does not give the start value back,
also not after a restart of fleetd. To go back to the start value, remove
both files.

`fleet_ticket_cap` in `lib/fleet-config.sh` gives the same answer to the
fleet scripts; `tests/test_ticket_cap.py` holds the two together.

With one Linux user a worker can write both files: no protection there. In a
two-user deployment the control directory is control's own.
"""

import re

from fleetd import control_state, worker_file

LOWEST, HIGHEST = 1, 99
#: More bytes than this is no cap file.
_LIMIT = 16
_NUMBER = re.compile(rb'([1-9][0-9]?)\n*')

#: Why a file gives no number, beside `worker_file`'s reason codes.
NOT_A_CAP = f'not one whole number from {LOWEST} to {HIGHEST}'


def _read(kind, state_dir):
    """(number, '') or (None, why)."""
    try:
        got = worker_file.read_one_shot_path(
            control_state.path(kind, str(state_dir)), limit=_LIMIT)
    except (OSError, ValueError) as exc:
        return None, type(exc).__name__
    if not got.ok:
        return None, got.reason
    found = _NUMBER.fullmatch(got.data)
    if not found:
        return None, NOT_A_CAP
    return int(found.group(1)), ''


class TicketCap:
    """The live cap of one fleetd. `say` gets one line per thing to log."""

    def __init__(self, state_dir, say):
        self._state_dir = state_dir
        self._say = say
        self._last = None    # the last good number
        self._told = ''      # the reason that was logged
        self._shown = None   # the number in use at the last call

    def now(self, start):
        """The cap in use. `start` is the value fleetd started with. Never
        raises."""
        if self._last is None:
            # Here and not in __init__: a Supervisor is built before fleetd
            # has checked its directories.
            self._last = _read('ticket-cap-last', self._state_dir)[0]
        cap, why = _read('ticket-cap', self._state_dir)
        if cap is not None:
            self._told = ''
            if cap != self._last:
                self._last = cap
                self._keep(cap)
        elif self._last is None and why == worker_file.ABSENT:
            cap = start      # there never was a cap file
        else:
            cap = start if self._last is None else self._last
            if why != self._told:
                self._told = why
                self._say(f'ticket cap file not used ({why}): the cap stays '
                          f'{cap}')
        if cap != self._shown:
            if self._shown is not None:
                self._say(f'ticket cap is now {cap} (was {self._shown})')
            self._shown = cap
        return cap

    def _keep(self, cap):
        try:
            worker_file.write_atomic_path(
                control_state.path('ticket-cap-last', str(self._state_dir)),
                f'{cap}\n', mode=0o644)
        except Exception as exc:  # noqa: BLE001 - it is still kept in memory
            self._say(f'last good ticket cap not written '
                      f'({type(exc).__name__}: {exc})')
