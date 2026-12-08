"""The decision ledger: an append-only, hash-chained file of records.

Programme Phase 8 of the trusted control plane (decision-ledger). This
module appends records, decides the state of a ledger at open, reads it
without a lock, and carries two read-only commands:

    python3 -m fleetd.ledger verify --root DIR
    python3 -m fleetd.ledger show --root DIR --ticket T --type TYPE \\
        --scheme S --content-id ID

**Nothing in production imports this module yet.** No fleetd code path
creates, writes or reads a ledger; the first writer is a later phase.

**It is not a security boundary.** fleetd and its workers are one Linux
user, so any process of that user can rewrite the ledger, the head file
and recompute the chain. Every record says so (`assurance:
cooperative`). The chain guards against accidents and careless edits.

Layout. The caller names a directory, `root`:

    <root>/decisions-000001.jsonl   one canonical JSON record per line
    <root>/.lock                    the writer's lock
    <root>.head.json                beside the directory: the id, the
                                    last seq and the last hash

The record format is `ledger_format.py`, frozen at version 1.

Writing. One writer at a time: a thread lock, then a non-blocking file
lock tried for at most `lock_timeout` seconds (LEDGER_BUSY after that,
which is not a fault). One `write` call per record, a sync of the file,
then the head through a synced temporary file and a rename. `append`
returns after that; a caller with no successful result has no record.

Faults. A ledger whose files disagree (see `examine`) is faulted: every
append is refused with LEDGER_UNAVAILABLE and nothing here repairs it.
One state is healed: records after the head whose chain verifies mean
the head write was lost, so the head is advanced.
"""
import argparse
import errno
import fcntl
import json
import os
import re
import secrets
import stat
import sys
import threading
import time
from pathlib import Path

try:
    from . import ledger_format as lf
except ImportError:  # run as a plain script
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fleetd import ledger_format as lf

OK = 'OK'
# Results of an append that are not faults.
LEDGER_BUSY = 'LEDGER_BUSY'
LEDGER_WRITE_FAILED = 'LEDGER_WRITE_FAILED'
LEDGER_UNAVAILABLE = 'LEDGER_UNAVAILABLE'
# States and chain errors. Each one is a fault.
NO_LEDGER = 'NO_LEDGER'
LEDGER_BEHIND_HEAD = 'LEDGER_BEHIND_HEAD'
HEAD_MISMATCH = 'HEAD_MISMATCH'
HEAD_MISSING = 'HEAD_MISSING'
HEAD_INVALID = 'HEAD_INVALID'
LEDGER_ID_MISMATCH = 'LEDGER_ID_MISMATCH'
TORN_TAIL = 'TORN_TAIL'
SEQ_GAP = 'SEQ_GAP'
PREV_MISMATCH = 'PREV_MISMATCH'
LEDGER_UNREADABLE = 'LEDGER_UNREADABLE'

FIRST_FILE = 'decisions-000001.jsonl'
LOCK_NAME = '.lock'
HEAD_SUFFIX = '.head.json'
HEAD_LIMIT = 4096
LOCK_TIMEOUT_SECS = 0.5
COOPERATIVE_WARNING = ('cooperative ledger: any process of this user can '
                       'rewrite it. It guards against accidents only.')

_FILE = re.compile(r'decisions-[0-9]{6}\.jsonl\Z')
_READ = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC

# Test seam: a child process sets this to die at a named point.
_CRASH_POINT = None


def _crash(point):
    if _CRASH_POINT == point:
        os._exit(1)


def assurance_level():
    """The level every record written now carries. The one place.

    `enforced` needs workers that cannot write the ledger and a passed
    self-check; neither exists yet.
    """
    return 'cooperative'


def head_path(root):
    return os.path.abspath(root) + HEAD_SUFFIX


def _stderr(message):
    print(f'fleetd ledger: {message}', file=sys.stderr)


def _own_version():
    try:
        manifest = (Path(__file__).resolve().parent.parent
                    / '.claude-plugin' / 'plugin.json')
        version = json.loads(manifest.read_text()).get('version')
        if isinstance(version, str) and version:
            return version
    except (OSError, ValueError):
        pass
    return 'unknown'


class Result:
    """What an append gives back. `ok` is True only with a record."""

    def __init__(self, code, record=None, detail=''):
        self.code = code
        self.record = record
        self.detail = detail
        self.ok = code == OK and record is not None

    def __repr__(self):
        return f'Result({self.code!r}, detail={self.detail!r})'


# ── Reading the files ───────────────────────────────────────────────────────

class Index:
    """What the records say, by the keys a caller asks with."""

    def __init__(self):
        self.requests = {}
        self.voids = {}
        self.superseded = {}
        self.decision_of = {}
        self.open_by_pair = {}
        self.decisions = {}
        self.revoked = set()

    def add(self, record):
        kind = record['kind']
        if kind == 'request':
            rid = record['request']
            pair = (record['ticket'], record['type'])
            before = self.open_by_pair.get(pair)
            if before is not None and before != rid:
                self.superseded[before] = rid
            self.requests.setdefault(rid, record)
            self.open_by_pair[pair] = rid
        elif kind == 'void':
            rid = record['request']
            self.voids.setdefault(rid, record)
            self._close(rid)
        elif kind == 'decision':
            self.decision_of.setdefault(record['request'], record)
            self._file(record)
            self._close(record['request'])
        elif kind == 'policy':
            self._file(record)
        elif kind == 'revoke':
            self.revoked.add(record['decision_seq'])

    def _file(self, record):
        key = (record['ticket'], record['type'], record['scheme'],
               record['content_id'])
        self.decisions.setdefault(key, []).append(record)

    def _close(self, rid):
        request = self.requests.get(rid)
        if request is None:
            return
        pair = (request['ticket'], request['type'])
        if self.open_by_pair.get(pair) == rid:
            del self.open_by_pair[pair]

    def open_request(self, ticket, type_):
        """The request of this pair with no decision, void or successor."""
        rid = self.open_by_pair.get((ticket, type_))
        return self.requests.get(rid) if rid is not None else None

    def latest_decision(self, ticket, type_, scheme, content_id):
        """The latest decision or policy record for exactly these four.

        A decision a `revoke` record names is passed over.
        """
        found = self.decisions.get((ticket, type_, scheme, content_id), ())
        for record in reversed(found):
            if record['seq'] not in self.revoked:
                return record
        return None


class Scan:
    """Every whole, chained record of a ledger directory, up to the first
    error."""

    def __init__(self):
        self.exists = False
        self.files = []
        self.records = []
        self.places = []     # (file, line number) of each record
        self.error = None    # {'code', 'file', 'line', 'seq', 'detail'}
        self.torn = None     # {'file', 'line', 'bytes'}: the last file's end
        self.last_file = None
        self.last_size = 0
        self.last_line = b''


def _scan_error(scan, code, name, line, seq, detail=''):
    scan.error = {'code': code, 'file': name, 'line': line, 'seq': seq,
                  'detail': detail}
    return scan


def scan(root):
    """Read the ledger files of `root` without a lock. Never raises."""
    result = Scan()
    root = os.path.abspath(root)
    try:
        dirfd = os.open(root, _DIR)
    except FileNotFoundError:
        return result
    except OSError as exc:
        result.exists = True
        return _scan_error(result, LEDGER_UNREADABLE, '.', 0, None,
                           f'directory: {exc.strerror}')
    result.exists = True
    try:
        names = sorted(n for n in os.listdir(dirfd) if _FILE.match(n))
        result.files = names
        expected, ledger_id, prev = 0, None, lf.ZERO_HASH
        for number, name in enumerate(names):
            last_file = number == len(names) - 1
            try:
                fd = os.open(name, _READ, dir_fd=dirfd)
            except OSError as exc:
                return _scan_error(result, LEDGER_UNREADABLE, name, 0,
                                   expected, exc.strerror or 'not readable')
            with os.fdopen(fd, 'rb') as handle:
                if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                    return _scan_error(result, LEDGER_UNREADABLE, name, 0,
                                       expected, 'not a regular file')
                data = handle.read()
            pieces = data.split(b'\n')
            tail = pieces.pop()
            if last_file:
                result.last_file, result.last_size = name, len(data)
                result.last_line = b''
            for number_in_file, line in enumerate(pieces, start=1):
                last_line = (last_file and not tail
                             and number_in_file == len(pieces))
                try:
                    record = lf.parse_canonical(line)
                except lf.FormatError as exc:
                    if exc.unparseable and last_line:
                        result.torn = {'file': name, 'line': number_in_file,
                                       'bytes': len(line) + 1}
                        return result
                    return _scan_error(result, exc.code, name,
                                       number_in_file, expected, exc.detail)
                seq = record.get('seq')
                seq = seq if isinstance(seq, int) else expected
                try:
                    lf.check_hash(lf.validate_record(record))
                except lf.FormatError as exc:
                    return _scan_error(result, exc.code, name,
                                       number_in_file, seq, exc.detail)
                if ledger_id is None:
                    ledger_id = record['ledger']
                if record['ledger'] != ledger_id:
                    return _scan_error(result, LEDGER_ID_MISMATCH, name,
                                       number_in_file, seq,
                                       'another ledger id inside the chain')
                if record['seq'] != expected:
                    return _scan_error(result, SEQ_GAP, name, number_in_file,
                                       seq, f'expected seq {expected}')
                if record['prev'] != prev:
                    return _scan_error(result, PREV_MISMATCH, name,
                                       number_in_file, seq,
                                       'prev is not the hash of the record '
                                       'before')
                result.records.append(record)
                result.places.append((name, number_in_file))
                result.last_line = line + b'\n'
                expected, prev = expected + 1, record['hash']
            if tail:
                if last_file:
                    result.torn = {'file': name, 'line': len(pieces) + 1,
                                   'bytes': len(tail)}
                else:
                    return _scan_error(result, TORN_TAIL, name,
                                       len(pieces) + 1, expected,
                                       'a file that is not the last ends '
                                       'without a newline')
        return result
    except OSError as exc:
        return _scan_error(result, LEDGER_UNREADABLE, '.', 0, None,
                           exc.strerror or 'not readable')
    finally:
        os.close(dirfd)


def read_head(root):
    """(head, code): the head file's content, or why there is none.

    (None, None) means the file is absent.
    """
    try:
        fd = os.open(head_path(root), _READ)
    except FileNotFoundError:
        return None, None
    except OSError:
        return None, HEAD_INVALID
    try:
        with os.fdopen(fd, 'rb') as handle:
            if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                return None, HEAD_INVALID
            data = handle.read(HEAD_LIMIT + 1)
    except OSError:
        return None, HEAD_INVALID
    if len(data) > HEAD_LIMIT:
        return None, HEAD_INVALID
    try:
        return lf.parse_head(data), None
    except lf.FormatError:
        return None, HEAD_INVALID


class Inspection:
    """The state of a ledger against its head.

    `state` is None for a ledger that can be used, else a fault code.
    `fresh`: nothing was ever written. `ahead`: whole, chained records
    after the head's. `beyond_head`: the fault lies only in what follows
    the head's record, which a reader ignores.
    """

    def __init__(self, scan_, head, state=None, detail='', where=None,
                 fresh=False, ahead=0, beyond_head=False):
        self.scan = scan_
        self.head = head
        self.state = state
        self.detail = detail
        self.where = where
        self.fresh = fresh
        self.ahead = ahead
        self.beyond_head = beyond_head


def _where(error):
    return {'file': error['file'], 'line': error['line'],
            'seq': error['seq']}


def examine(root):
    """Decide the state of the ledger at `root`. Reads only."""
    found = scan(root)
    head, head_code = read_head(root)
    records, error = found.records, found.error
    if head is None and head_code is None:
        if error:
            return Inspection(found, None, error['code'], error['detail'],
                              _where(error))
        if not records and not found.torn:
            return Inspection(found, None, fresh=True)
        return Inspection(found, None, HEAD_MISSING,
                          'the ledger has records and the head file is gone')
    if head is None:
        return Inspection(found, None, head_code,
                          'the head file is not in its one form')
    if error and len(records) <= head['seq']:
        return Inspection(found, head, error['code'], error['detail'],
                          _where(error))
    if records and records[0]['ledger'] != head['ledger']:
        return Inspection(found, head, LEDGER_ID_MISMATCH,
                          'the head names another ledger')
    if len(records) <= head['seq']:
        return Inspection(found, head, LEDGER_BEHIND_HEAD,
                          f'the last record is seq {len(records) - 1} and '
                          f"the head says {head['seq']}")
    if records[head['seq']]['hash'] != head['hash']:
        name, line = found.places[head['seq']]
        return Inspection(found, head, HEAD_MISMATCH,
                          "the record at the head's seq has another hash",
                          {'file': name, 'line': line, 'seq': head['seq']})
    if error:
        return Inspection(found, head, error['code'], error['detail'],
                          _where(error), beyond_head=True)
    if found.torn:
        torn = found.torn
        return Inspection(found, head, TORN_TAIL,
                          f"{torn['bytes']} bytes of a record that is not "
                          'whole',
                          {'file': torn['file'], 'line': torn['line'],
                           'seq': len(records)}, beyond_head=True)
    return Inspection(found, head, ahead=len(records) - 1 - head['seq'])


class Reader:
    """A ledger as read once, without a lock, up to its head."""

    def __init__(self, root, inspection):
        self.root = os.path.abspath(root)
        self.inspection = inspection
        self.head = inspection.head
        self.fault = None
        self.detail = ''
        self.where = None
        self.records = []
        self.ignored_after_head = 0
        self.index = Index()
        if inspection.fresh:
            self.fault, self.detail = NO_LEDGER, 'no ledger at this path'
        elif inspection.state and not inspection.beyond_head:
            self.fault = inspection.state
            self.detail = inspection.detail
            self.where = inspection.where
        else:
            last = inspection.head['seq']
            self.records = inspection.scan.records[:last + 1]
            self.ignored_after_head = (len(inspection.scan.records)
                                       - len(self.records))
            for record in self.records:
                self.index.add(record)

    @property
    def cooperative(self):
        return any(r['assurance'] == 'cooperative' for r in self.records)


def open_reader(root):
    """Read the ledger at `root` up to its head. No lock, no write.

    Records after the head's are in flight and are not used, whatever
    they hold.
    """
    return Reader(root, examine(root))


# ── Writing ─────────────────────────────────────────────────────────────────

class Ledger:
    """The one writer of a ledger directory.

    `clock` returns seconds since the epoch. `log` gets one text line
    per event worth a line. Opening an empty or absent directory writes
    the genesis record. A fault found at open, or later, stays for the
    life of the object: `fault` holds its code and every append answers
    LEDGER_UNAVAILABLE.
    """

    def __init__(self, root, clock=None, log=None, assurance=None,
                 created_by=None, lock_timeout=LOCK_TIMEOUT_SECS):
        self.root = os.path.abspath(root)
        self.head_file = head_path(self.root)
        self._clock = clock or time.time
        self._log = log or _stderr
        self._assurance = assurance or assurance_level
        self._created_by = created_by or {'component': 'fleet-controller',
                                          'version': _own_version()}
        self._lock_timeout = lock_timeout
        self._thread_lock = threading.Lock()
        self._loaded = False
        self.fault = None
        self.fault_detail = ''
        self.fault_where = None
        self.ledger_id = None
        self.seq = None
        self.head_hash = None
        self.last_ts = None
        self.index = Index()
        self._file = FIRST_FILE
        self._size = 0
        self._last_line = b''
        self.run_locked(lambda: None)

    # ── The lock ──

    def _acquire(self):
        """The lock file's descriptor, or None when the wait ran out."""
        deadline = time.monotonic() + self._lock_timeout
        if not self._thread_lock.acquire(timeout=self._lock_timeout):
            return None
        fd = None
        try:
            os.makedirs(self.root, mode=0o750, exist_ok=True)
            fd = os.open(os.path.join(self.root, LOCK_NAME),
                         os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW
                         | os.O_CLOEXEC, 0o640)
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return fd
                except OSError as exc:
                    if exc.errno not in (errno.EAGAIN, errno.EACCES):
                        raise
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.01)
        except OSError as exc:
            self._log(f'ledger-lock-failed {exc.strerror}')
        if fd is not None:
            os.close(fd)
        self._thread_lock.release()
        return None

    def _release(self, fd):
        try:
            os.close(fd)
        finally:
            self._thread_lock.release()

    def run_locked(self, action):
        """Run `action()` with the writer's lock held and the state fresh.

        Inside it, `append_locked` writes. Gives back the action's own
        result, or a Result with LEDGER_BUSY, LEDGER_UNAVAILABLE or
        LEDGER_WRITE_FAILED when the action was not run.
        """
        if self.fault:
            return Result(LEDGER_UNAVAILABLE, detail=self.fault)
        fd = self._acquire()
        if fd is None:
            return Result(LEDGER_BUSY)
        try:
            refused = self._sync_locked()
            if refused is not None:
                return refused
            return action()
        finally:
            self._release(fd)

    def append(self, kind, fields, ext=None):
        """Append one record. See `Result`."""
        return self.run_locked(lambda: self.append_locked(kind, fields, ext))

    # ── State ──

    def _set_fault(self, code, detail='', where=None):
        self.fault, self.fault_detail, self.fault_where = code, detail, where
        self._log(f'ledger-fault {code} {detail}'.rstrip())

    def _sync_locked(self):
        """Make memory equal the files. None, or the Result that refuses."""
        if self._loaded:
            head, code = read_head(self.root)
            if (code is None and head == {'ledger': self.ledger_id,
                                          'seq': self.seq,
                                          'hash': self.head_hash}
                    and self._tail_is_ours()):
                return None
            self._loaded = False
        return self._load_locked()

    def _tail_is_ours(self):
        """The file ends with the record the head names, and nothing more."""
        try:
            fd = os.open(os.path.join(self.root, self._file), _READ)
        except OSError:
            return False
        try:
            if os.fstat(fd).st_size != self._size:
                return False
            start = self._size - len(self._last_line)
            return os.pread(fd, len(self._last_line), start) == self._last_line
        except OSError:
            return False
        finally:
            os.close(fd)

    def _load_locked(self):
        state = examine(self.root)
        if state.fresh:
            return self._genesis_locked()
        if state.state:
            self._set_fault(state.state, state.detail, state.where)
            return Result(LEDGER_UNAVAILABLE, detail=state.state)
        found = state.scan
        last = found.records[-1]
        if state.ahead:
            try:
                self._write_head(last['ledger'], last['seq'], last['hash'])
            except OSError as exc:
                return Result(LEDGER_WRITE_FAILED,
                              detail=f'head: {exc.strerror}')
            self._log(f'ledger-head-advanced count={state.ahead} '
                      f"from={state.head['seq']} to={last['seq']}")
        self.index = Index()
        for record in found.records:
            self.index.add(record)
        self._remember(last, found.last_file, found.last_size,
                       found.last_line)
        return None

    def _remember(self, record, name, size, line):
        self.ledger_id = record['ledger']
        self.seq = record['seq']
        self.head_hash = record['hash']
        self.last_ts = lf.parse_ts(record['ts'])
        self._file, self._size, self._last_line = name, size, line
        self._loaded = True

    def _genesis_locked(self):
        self.ledger_id = secrets.token_hex(16)
        self.seq, self.head_hash, self.last_ts = -1, lf.ZERO_HASH, None
        self.index = Index()
        self._file, self._size, self._last_line = FIRST_FILE, 0, b''
        result = self._write_locked('genesis', {
            'format': lf.FORMAT_NAME, 'created_by': self._created_by}, None)
        if not result.ok:
            self._loaded = False
            return result
        return None

    # ── One record ──

    def append_locked(self, kind, fields, ext=None):
        """Append inside `run_locked`. Not for any other caller."""
        if self.fault:
            return Result(LEDGER_UNAVAILABLE, detail=self.fault)
        if not self._loaded:
            return Result(LEDGER_WRITE_FAILED, detail='state not loaded')
        return self._write_locked(kind, fields, ext)

    def _write_locked(self, kind, fields, ext):
        now = int(self._clock())
        try:
            if self.last_ts is not None and now < self.last_ts:
                ext = dict(ext or {})
                ext['clock_back'] = True
            record = lf.build_record(kind, self.seq + 1, lf.format_ts(now),
                                     self.ledger_id, self._assurance(),
                                     self.head_hash, fields, ext)
            line = lf.encode_line(record)
        except lf.FormatError as exc:
            return Result(exc.code, detail=exc.detail)
        path = os.path.join(self.root, self._file)
        before = self._size
        try:
            self._write_line(path, line, before)
        except OSError as exc:
            return Result(LEDGER_WRITE_FAILED,
                          detail=f'record: {exc.strerror or exc}')
        _crash('after-record-sync')
        try:
            self._write_head(record['ledger'], record['seq'], record['hash'])
        except OSError as exc:
            # The record is whole and synced but nobody was told. Take it
            # out again, so that "no result" stays "no record".
            if not self._cut_back(path, before):
                self._loaded = False
            return Result(LEDGER_WRITE_FAILED,
                          detail=f'head: {exc.strerror or exc}')
        self.index.add(record)
        self._remember(record, self._file, before + len(line), line)
        return Result(OK, record)

    def _write_line(self, path, line, before):
        """One write and one sync. On failure the file is cut back."""
        new = not os.path.lexists(path)
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT
                     | os.O_NOFOLLOW | os.O_CLOEXEC, 0o640)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_size != before:
                self._loaded = False
                raise OSError(errno.EIO, 'the ledger file changed under '
                              'the lock')
            try:
                written = os.write(fd, line)
                if written != len(line):
                    raise OSError(errno.EIO, 'short write')
                os.fsync(fd)
            except OSError:
                try:
                    os.ftruncate(fd, before)
                    os.fsync(fd)
                except OSError as exc:
                    self._set_fault(TORN_TAIL, 'a failed write could not '
                                    f'be cut back: {exc.strerror}')
                raise
        finally:
            os.close(fd)
        if new:
            self._sync_dir(self.root)

    def _cut_back(self, path, size):
        try:
            fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        except OSError:
            return False
        try:
            os.ftruncate(fd, size)
            os.fsync(fd)
            return True
        except OSError:
            return False
        finally:
            os.close(fd)

    def _write_head(self, ledger_id, seq, hash_):
        data = lf.encode_head(ledger_id, seq, hash_)
        temporary = self.head_file + '.tmp'
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
        fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                     | os.O_NOFOLLOW | os.O_CLOEXEC, 0o640)
        try:
            if os.write(fd, data) != len(data):
                raise OSError(errno.EIO, 'short write')
            os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(temporary, self.head_file)
        self._sync_dir(os.path.dirname(self.head_file))

    @staticmethod
    def _sync_dir(path):
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


# ── The two commands ────────────────────────────────────────────────────────

def _fault_line(code, where, detail):
    where = where or {}

    def part(name):
        value = where.get(name)
        return '-' if value is None else value
    text = (f"FAULT {code} file={part('file')} line={part('line')} "
            f"seq={part('seq')}")
    return f'{text} {detail}'.rstrip()


def verify(root):
    """(exit code, stdout lines, cooperative) for `verify`."""
    state = examine(root)
    records = state.scan.records
    cooperative = any(r['assurance'] == 'cooperative' for r in records)
    if state.fresh:
        return 3, [_fault_line(NO_LEDGER, None, 'no ledger at this path')], \
            False
    if state.state:
        return 3, [_fault_line(state.state, state.where, state.detail)], \
            cooperative
    lines = []
    for record in records:
        if record.get('ext', {}).get('clock_back') is True:
            lines.append(f"WARN clock-back seq={record['seq']}")
    if state.ahead:
        lines.append(f'NOTE ahead-of-head count={state.ahead} (in flight, '
                     'or a head write was lost; the next writer advances '
                     'the head)')
    lines.append(f"OK ledger={state.head['ledger']} records={len(records)} "
                 f"head_seq={state.head['seq']}")
    return 0, lines, cooperative


def show(root, ticket, type_, scheme, content_id):
    """(exit code, stdout lines, stderr lines, cooperative) for `show`."""
    reader = open_reader(root)
    if reader.fault:
        return 3, [], [_fault_line(reader.fault, reader.where,
                                   reader.detail)], reader.cooperative
    record = reader.index.latest_decision(ticket, type_, scheme, content_id)
    if record is None:
        return 1, [], [], reader.cooperative
    return 0, [lf.canonical(record).decode('ascii')], [], reader.cooperative


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog='python3 -m fleetd.ledger',
        description='Read-only commands of the decision ledger.')
    commands = parser.add_subparsers(dest='command', required=True)
    for name in ('verify', 'show'):
        command = commands.add_parser(name)
        command.add_argument('--root', required=True)
        if name == 'show':
            command.add_argument('--ticket', required=True)
            command.add_argument('--type', required=True, dest='type_')
            command.add_argument('--scheme', required=True)
            command.add_argument('--content-id', required=True)
    args = parser.parse_args(argv)
    errors = []
    if args.command == 'verify':
        code, lines, cooperative = verify(args.root)
    else:
        code, lines, errors, cooperative = show(
            args.root, args.ticket, args.type_, args.scheme,
            args.content_id)
    if cooperative:
        print(COOPERATIVE_WARNING, file=sys.stderr)
    for line in errors:
        print(line, file=sys.stderr)
    for line in lines:
        print(line)
    return code


if __name__ == '__main__':
    sys.exit(main())
