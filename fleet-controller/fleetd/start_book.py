"""Where a person last started a ticket, when fleetd is not managed
(dispatch-faults-everywhere, slice R1).

A managed fleetd keeps its start records in the ledger (`facts.Recorder`).
Every other fleetd keeps them here, in one file only fleetd reads and
writes, `fleetd-starts.json` (`control_state.path('start-book', ...)`): the
control directory with the two-user split (`trusted`), the state directory
otherwise. With one user a worker can write that file, so the file only
names candidates: a row counts only when the ticket's log agrees with it
(`row_ok`, the rule `ticket-auto-pipeline/lib/start-point.sh` applies to
`FLEET_START_POINT`; both run over `lib/tests/fixtures/start-point/rows.tsv`).

fleetd writes a row only in its queue pass, for a queue entry with
`by: person` that `enforce.start_rule` answers with `record`, and right
after it appends the audit line `META|ticket-start|info|by=person
epoch=<n> from-line=<l>` to the ticket's log. The loop counters then count
from line `<l>` (`phase_dispatch.resolve_loop_counters(start_point=...)`),
and each worker fleetd starts for the ticket gets
`FLEET_START_POINT=<tid>:<generation>:<l>:<epoch>`.

`since` is when fleetd first started with this version: an entry older
than it was queued for an older fleetd and is no start, and the first
person's entry after it always records (M1 of the design). It is held in
memory from the start and written, with no rows, the first time the
queue holds a person's entry (`keep_since`, called at the top of every
queue pass, before the returns for spawn off, a version drain, a busy
enforce pass and full slots), or with the first record. So a fleetd that
never meets one writes no file, and an entry queued during a drain still
records after the restart the drain ends in. The one gap: an entry written
and a restart of fleetd within one cycle, before any pass ran: the restart
moves `since` past it, and it resets nothing (toward the count of
before).

The row rule (`row_ok`), the same as rules 7 to 10 of start-point.sh. Lines
are whole lines (the text before a newline; blank lines count, a torn last
line is not read), one trailing CR is removed before a line is split on
`|`, and line numbers count from 1:

  - the row has exactly `START_KEYS` and passes `start_ext_ok`;
  - `log_lines` and `epoch` are 1 to 999999999;
  - `log_lines` is not more than the log's whole lines;
  - `epoch` is not more than the cap (`cap`, `VERIFY_RESET_MAX`);
  - the first `META|ticket-start` line after `log_lines` has status `info`
    and its message words include `from-line=<log_lines>` and
    `epoch=<epoch>`;
  - the whole lines up to `log_lines` hold fewer `META|ticket-start` lines
    than the cap.

The cap is for the ticket's life: a start is not recorded (`CAP_REACHED`)
when the log's `META|ticket-start` lines and the `reset|` lines of
`<log>.verify-ctl` already number the cap (`budget_used`).

Stdlib and `worker_file` only: nothing of the ledger is loaded.
"""

import json
import os
import re
import sys
import time

try:
    from . import worker_file
except ImportError:  # run as a plain script
    sys.path.insert(0, os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))
    from fleetd import worker_file

#: The keys of a row: `facts.START_KEYS` (a test holds the two equal).
START_KEYS = ('ticket', 'epoch', 'generation', 'by', 'entry', 'log_lines')
PERSON = 'person'
CAP_REACHED = 'CAP_REACHED'
NOT_WRITTEN = 'START_NOT_WRITTEN'
BAD_ARGUMENT = 'BAD_ARGUMENT'
#: The largest line or epoch start-point.sh takes (9 digits).
NUMBER_MAX = 999999999
_FILE_LIMIT = 4 * 1024 * 1024
_TICKET = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z')
_TS_FORM = 'dddd-dd-ddTdd:dd:ddZ'
_RESET_POINT = re.compile(r'^(0|[1-9][0-9]*)$')
_WORD_SPLIT = re.compile(r'[ \t\n]+')


def timestamp_ok(text):
    """`YYYY-MM-DDTHH:MM:SSZ` (`enforce.timestamp_ok`)."""
    return (isinstance(text, str) and len(text) == len(_TS_FORM)
            and all(char in '0123456789' if form == 'd' else char == form
                    for char, form in zip(text, _TS_FORM)))


def _int_ok(value, allow_none=False):
    if value is None:
        return allow_none
    return (isinstance(value, int) and not isinstance(value, bool)
            and 0 <= value <= 2 ** 53)


def start_ext_ok(row):
    """`facts.start_ext_ok`: exactly `START_KEYS`, a person's start of run
    `epoch` (1 or more), the entry's timestamp and the log's whole lines."""
    return (isinstance(row, dict) and set(row) == set(START_KEYS)
            and isinstance(row['ticket'], str)
            and _TICKET.match(row['ticket']) is not None
            and _int_ok(row['epoch']) and row['epoch'] >= 1
            and _int_ok(row['generation'], True)
            and row['by'] == PERSON and timestamp_ok(row['entry'])
            and _int_ok(row['log_lines']))


def cap(environ=None):
    """`VERIFY_RESET_MAX` as start-point.sh reads it: default 2, 2 when it
    is not digits only, 999999999 when it has more than 9 digits."""
    raw = (os.environ if environ is None else environ).get(
        'VERIFY_RESET_MAX', '2')
    if not raw or re.fullmatch(r'[0-9]+', raw) is None:
        return 2
    return NUMBER_MAX if len(raw) > 9 else int(raw)


def physical_lines(text):
    """Every line of `text` as awk and grep read it: split on newlines
    only, a torn last line included, the empty piece after a final newline
    not."""
    if not text:
        return []
    parts = text.split('\n')
    if parts[-1] == '':
        parts.pop()
    return parts


def whole_lines(text):
    """The whole lines of `text` (each ended by a newline), without it."""
    if not text:
        return []
    return text.split('\n')[:-1]


def _fields(line):
    if line.endswith('\r'):
        line = line[:-1]
    return line.split('|')


def is_start_line(line):
    """`$2 == "META" && $3 == "ticket-start"` after one CR is removed."""
    f = _fields(line)
    return len(f) >= 3 and f[1] == 'META' and f[2] == 'ticket-start'


def _names_point(f, line, epoch):
    words = _WORD_SPLIT.split('|'.join(f[4:]).strip(' \t\n'))
    return f'from-line={line}' in words and f'epoch={epoch}' in words


def row_ok(row, whole, limit, tid=None):
    """Whether `row` is a start the log agrees with. `whole`: the log's
    whole lines; `limit`: the cap (`cap()`); `tid`: the ticket counted, when
    given (a row of another ticket is none)."""
    if not start_ext_ok(row) or (tid is not None and row['ticket'] != tid):
        return False
    line, epoch = row['log_lines'], row['epoch']
    if not (1 <= line <= NUMBER_MAX and 1 <= epoch <= NUMBER_MAX):
        return False
    if epoch > limit or line > len(whole):
        return False
    prior = sum(1 for text in whole[:line] if is_start_line(text))
    if prior >= limit:
        return False
    for text in whole[line:]:
        if is_start_line(text):
            f = _fields(text)
            return len(f) >= 4 and f[3] == 'info' and _names_point(
                f, line, epoch)
    return False


def reset_points(ctl_lines):
    """The `reset|<n>` points of `<log>.verify-ctl`, in file order, in the
    shared budget's grammar: `<n>` is `0` or a plain positive integer of at
    most 9 digits, and a line is taken as it is (a CR is part of it)."""
    out = []
    for line in ctl_lines or ():
        f = line.split('|')
        if (len(f) >= 2 and f[0] == 'reset' and len(f[1]) <= 9
                and _RESET_POINT.match(f[1])):
            out.append(int(f[1]))
    return out


def budget_used(whole, ctl_lines):
    """The reset points the ticket used in its life: its log's
    `META|ticket-start` lines and the `reset|` lines of its control file."""
    return (sum(1 for line in whole if is_start_line(line))
            + len(reset_points(ctl_lines)))


def verify_reset(whole, ctl_lines, point, limit):
    """`start_point_verify_reset` of start-point.sh: the VERIFY_ATTEMPTS
    reset line once a start point `point` is honoured, or -1 when no reset
    point counts. The points (each `reset|` line, the start point, every
    other `META|ticket-start` line at its own line number minus 1) are
    taken in order of position, a `reset|` line first on a tie, and only
    the first `limit` count. An audit line only uses up the budget."""
    points = [(pos, 0) for pos in reset_points(ctl_lines)]
    own = False
    for number, line in enumerate(whole, start=1):
        if not is_start_line(line):
            continue
        if number > point and not own:
            own = True
            continue
        points.append((number - 1, 1))
    points.append((point, 2))
    order = sorted(range(len(points)),
                   key=lambda i: (points[i][0], points[i][1] != 0, i))
    best = -1
    for i in order[:max(limit, 0)]:
        pos, kind = points[i]
        if kind != 1 and pos > best:
            best = pos
    return best


def audit_message(epoch, line):
    """The message of fleetd's audit line."""
    return f'by=person epoch={epoch} from-line={line}'


def _now_iso(now):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now))


class StartBook:
    """The start records of a fleetd that is not managed: one row per
    ticket, the latest. Main thread only (under the supervisor's state
    lock); nothing here raises."""

    def __init__(self, path, trusted, now=None):
        self.path = None if path is None else str(path)
        self.trusted = bool(trusted)
        self._now = now or time.time
        self._since = ''
        self._rows = {}
        self._seen = None   # (mtime_ns, size) of the last read
        self._kept = False  # the file holds `since`
        self._gone = False  # the last stat found no file
        self._load(first=True)

    # ── the file ──────────────────────────────────────────────────────────

    def _stat(self):
        self._gone = False
        try:
            st = os.stat(self.path)
        except FileNotFoundError:
            self._gone = True
            return None
        except (OSError, TypeError, ValueError):
            return None
        return (st.st_mtime_ns, st.st_size)

    def _say(self, text):
        print(f'fleetd[{os.getpid()}]: start records: {text}',
              file=sys.stderr)

    def _load(self, first=False):
        if self.path is None:
            if first:
                self._since = _now_iso(self._now())
            return
        seen = self._stat()
        if not first and seen == self._seen:
            return
        if seen is None:
            if first:
                self._since = _now_iso(self._now())
                self._rows = {}
            else:
                # Not readable now: no row counts until it is. Only a
                # file that is gone holds nothing, so that the next
                # `keep_since` writes `since` again; a stat that failed
                # for another reason says nothing about the file.
                self._rows = {}
                self._seen = None
                if self._gone:
                    self._kept = False
            return
        got = worker_file.read_json_path(self.path, _FILE_LIMIT)
        data = got.data if got.ok else None
        since = data.get('since') if isinstance(data, dict) else None
        if not timestamp_ok(since):
            if not first:
                # Not readable now: no row counts until it is.
                self._rows, self._seen = {}, seen
                return
            self._say(f'{os.path.basename(self.path)} cannot be read; it '
                      f'is written again with no rows')
            self._since = _now_iso(self._now())
            self._rows = {}
            self._save()
            return
        rows = {}
        raw = data.get('rows')
        for tid, row in (raw.items() if isinstance(raw, dict) else ()):
            if start_ext_ok(row) and row['ticket'] == tid:
                rows[tid] = dict(row)
        if first or since == self._since or not self._since:
            self._since = since
        self._rows = rows
        self._seen = seen
        self._kept = True

    def _save(self):
        """True when the disk has what is in memory."""
        if self.path is None:
            return False
        text = json.dumps({'version': 1, 'since': self._since,
                           'rows': self._rows}, sort_keys=True) + '\n'
        try:
            ok = worker_file.write_atomic_path(self.path, text,
                                               mode=0o644).ok
        except Exception:  # noqa: BLE001 - not written
            ok = False
        if ok:
            self._seen = self._stat()
            self._kept = True
        return ok

    @property
    def kept(self):
        """True when the file holds `since`."""
        return self._kept

    def keep_since(self):
        """Write `since` (and the rows) when the file does not hold it yet:
        called when a queue pass meets a person's entry. True when it is
        kept."""
        try:
            return self._kept or self._save()
        except Exception:  # noqa: BLE001 - tried again at the next entry
            return False

    # ── reads ─────────────────────────────────────────────────────────────

    def since(self):
        """When this version of fleetd first started: an older queue entry
        is no start."""
        return self._since

    def row_of(self, tid):
        """The ticket's latest row as written, or None. Not a start by
        itself: `start_of` asks the log."""
        try:
            self._load()
        except Exception:  # noqa: BLE001 - an unreadable file has no rows
            return None
        row = self._rows.get(tid)
        return dict(row) if row is not None else None

    def start_of(self, tid, whole, limit):
        """The ticket's latest row when the log agrees with it (`row_ok`),
        else None."""
        row = self.row_of(tid)
        if row is None or not row_ok(row, whole, limit, tid):
            return None
        return row

    # ── the write ─────────────────────────────────────────────────────────

    def record_start(self, tid, epoch, entry, generation, log_lines,
                     used=0, limit=None):
        """Keep the start record of a person's entry `entry`. '' when it is
        written; `CAP_REACHED` when `used` reset points already number the
        cap `limit`; `BAD_ARGUMENT`; `START_NOT_WRITTEN`."""
        try:
            limit = cap() if limit is None else limit
            if used >= limit:
                return CAP_REACHED
            row = {'ticket': tid, 'epoch': epoch, 'generation': generation,
                   'by': PERSON, 'entry': entry, 'log_lines': log_lines}
            if not start_ext_ok(row) or not (1 <= epoch <= NUMBER_MAX):
                return BAD_ARGUMENT
            self._load()
            before = self._rows.get(tid)
            self._rows[tid] = row
            if self._save():
                return ''
            if before is None:
                self._rows.pop(tid, None)
            else:
                self._rows[tid] = before
            return NOT_WRITTEN
        except Exception as exc:  # noqa: BLE001 - not written
            self._say(f'{tid}: not written ({type(exc).__name__})')
            return NOT_WRITTEN
