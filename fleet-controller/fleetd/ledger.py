"""The decision ledger: an append-only, hash-chained file of records.

Programme Phase 8 of the trusted control plane (decision-ledger). This
module appends records, decides the state of a ledger at open, reads it
without a lock, and carries two read-only commands (`verify` also checks
the stored copies under `blobs/`, which `content_id.py` writes):

    python3 -m fleetd.ledger verify --root DIR
    python3 -m fleetd.ledger show --root DIR --ticket T --type TYPE \\
        --scheme S --content-id ID

**Nothing in production imports it with `FLEET_CONTROL_FACTS` off.**
The modules that may import it are listed in
`tests/test_ledger_tools.py` (`NothingImportsTheLedger`).

**It is not a security boundary.** fleetd and its workers are one Linux
user, so any process of that user can rewrite the ledger, the head file
and recompute the chain. Every record says so (`assurance:
cooperative`). The chain guards against accidents and careless edits.

Layout. The caller names a directory, `root`, whose parent exists:

    <root>/decisions-000001.jsonl   one canonical JSON record per line
    <root>/.lock                    the writer's lock
    <root>/blobs/<sha256>           stored copies of approved bytes
    <root>.head.json                beside the directory: the id, the
                                    last seq and the last hash

The record format is `ledger_format.py`, frozen at version 1.

Writing. One writer at a time: a thread lock, then a non-blocking file
lock tried for at most `lock_timeout` seconds (LEDGER_BUSY after that,
which is not a fault). One `write` call per record, a sync of the file,
then the head through a synced temporary file and a rename, then a sync
of the head's directory. A failure before the rename takes the record
out again. After the rename the record stands: a failed directory sync
is LEDGER_WRITTEN_UNSYNCED, with the record. A result with no record
means the ledger has none, with one exception: LEDGER_OUTCOME_UNKNOWN
(the head could not be written and the record could not be taken out
again). After that code the caller reads the ledger again before it
retries; the next open adopts the record.

Reading. A reader takes no lock. It reads the head first and the files
after it, so appends in between never look like a ledger behind its
head. The files are read in pieces, never whole.

Faults. A ledger whose files disagree (see `examine`) is faulted: every
append is refused with LEDGER_UNAVAILABLE and nothing here repairs it.
Two states are healed by the writer, under its lock:

- records after the head whose chain verifies mean the head write was
  lost, so the head is advanced;
- exactly one whole, valid genesis record in the first file and no head
  file at all mean the writer died between the first record and the
  first head write (the Phase 8 crash gap), so the head is written for
  the genesis. It gives nothing that deleting both files would not.

A reader (`open_reader`, `verify`) still reports both as they are on
disk; it writes nothing.

Re-open. A fault stays on the `Ledger` object, but a fault that can be
passing (the directory or the lock file could not be used, a file could
not be read: `REOPEN_FAULTS`) may be tried again with `reopen()`, no
sooner than `REOPEN_FIRST_SECS` after the fault and then at doubling
intervals up to `REOPEN_MAX_SECS`. A chain fault is never re-opened: a
person runs `verify`, repairs the ledger or moves it aside, and restarts
fleetd.
"""
import argparse
import errno
import fcntl
import hashlib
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
# The record is in the ledger and the head names it, but the sync of the
# head's directory failed: a power cut now could lose it.
LEDGER_WRITTEN_UNSYNCED = 'LEDGER_WRITTEN_UNSYNCED'
# The head could not be written AND the record could not be taken out
# again. The record is in the file with no head for it, and the next
# open will adopt it (move the head forward). The caller must read the
# ledger again before it tries again: this is not "no record".
LEDGER_OUTCOME_UNKNOWN = 'LEDGER_OUTCOME_UNKNOWN'
# A caller gave an `ext` key that starts with `_`. Those are the
# writer's own.
EXT_KEY_RESERVED = 'EXT_KEY_RESERVED'
CLOCK_BACK = '_clock_back'
# States and chain errors. Each one is a fault.
NO_LEDGER = 'NO_LEDGER'
LEDGER_BEHIND_HEAD = 'LEDGER_BEHIND_HEAD'
HEAD_MISMATCH = 'HEAD_MISMATCH'
HEAD_MISSING = 'HEAD_MISSING'
HEAD_INVALID = 'HEAD_INVALID'
HEAD_UNKNOWN_VERSION = 'HEAD_UNKNOWN_VERSION'
LEDGER_ID_MISMATCH = 'LEDGER_ID_MISMATCH'
TORN_TAIL = 'TORN_TAIL'
SEQ_GAP = 'SEQ_GAP'
PREV_MISMATCH = 'PREV_MISMATCH'
SEGMENT_INVALID = 'SEGMENT_INVALID'
LEDGER_UNREADABLE = 'LEDGER_UNREADABLE'
LEDGER_ROOT_REFUSED = 'LEDGER_ROOT_REFUSED'
LEDGER_LOCK_UNUSABLE = 'LEDGER_LOCK_UNUSABLE'
# `verify` only: a stored copy a record names is not there, or does not
# hash to its name.
BLOB_MISSING = 'BLOB_MISSING'
BLOB_MISMATCH = 'BLOB_MISMATCH'
# `reopen` only: the next try is not due yet.
LEDGER_REOPEN_WAIT = 'LEDGER_REOPEN_WAIT'
# Faults `reopen` tries again; every other fault stays until a person
# repairs the ledger and fleetd starts again.
REOPEN_FAULTS = ('LEDGER_ROOT_REFUSED', 'LEDGER_LOCK_UNUSABLE',
                 'LEDGER_UNREADABLE')
REOPEN_FIRST_SECS = 30
REOPEN_MAX_SECS = 900

FIRST_FILE = 'decisions-000001.jsonl'
LOCK_NAME = '.lock'
HEAD_SUFFIX = '.head.json'
BLOBS_DIR = 'blobs'
# A `request` or `policy` record names its stored copies in `ext` under
# this key: a list of sha256 names. The rule layer writes it.
BLOBS_KEY = 'blobs'
UNUSED_BLOB_LINES = 20
HEAD_LIMIT = 4096
LOCK_TIMEOUT_SECS = 0.5
READ_CHUNK = 256 * 1024
# A reader that finds records and no head file looks again this often
# before it says HEAD_MISSING: the first record of a new ledger is
# written a moment before its head.
HEAD_SETTLE_TRIES = 10
HEAD_SETTLE_SECS = 0.02
COOPERATIVE_WARNING = ('cooperative ledger: any process of this user can '
                       'rewrite it. It guards against accidents only.')

KEEP_ALL, KEEP_TO_HEAD, KEEP_NONE = 'all', 'to-head', 'none'

_FILE = re.compile(r'decisions-[0-9]{6}\.jsonl\Z')
_HEX64 = re.compile(lf.PATTERNS['hex64'])
_PLAIN_NAME = re.compile(r'[A-Za-z0-9._-]{1,128}\Z')
_READ = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
_DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
_LOCK = os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK

# Test seam: a child process sets this to die at a named point.
_CRASH_POINT = None


def _close(fd):
    """Close a descriptor and never raise.

    By the time a descriptor is closed its bytes are synced or read.
    An error from `close` then says nothing about the record, and it
    must not turn a written record into "no record".
    """
    try:
        os.close(fd)
    except OSError:
        pass


def _file_name(number):
    return f'decisions-{number:06d}.jsonl'


def _crash(point):
    if _CRASH_POINT == point:
        os._exit(1)


def assurance_level():
    """The level of a record when the caller of `Ledger` gives no function
    of its own. fleetd's recorder does: `enforce.record_level` says
    `enforced` for a managed deployment.
    """
    return 'cooperative'


def resolve_root(root):
    """The ledger directory's path: links in its parents resolved, the
    last name left as given (it is never followed)."""
    root = os.path.abspath(root)
    parent, name = os.path.split(root)
    if not name:
        return root
    return os.path.join(os.path.realpath(parent), name)


def head_path(root):
    return resolve_root(root) + HEAD_SUFFIX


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
    """What an append gives back.

    `ok`: the record is written and synced. `written`: the record is in
    the ledger (`ok`, or LEDGER_WRITTEN_UNSYNCED). With neither there is
    no record, except after LEDGER_OUTCOME_UNKNOWN: then the record may
    be adopted at the next open, and the caller must read the ledger
    again before it retries.
    """

    def __init__(self, code, record=None, detail=''):
        self.code = code
        self.record = record
        self.detail = detail
        self.ok = code == OK and record is not None
        self.written = record is not None and code in (
            OK, LEDGER_WRITTEN_UNSYNCED)

    def __repr__(self):
        return f'Result({self.code!r}, detail={self.detail!r})'


# ── Reading the files ───────────────────────────────────────────────────────

class Index:
    """What the records say, by the keys a caller asks with.

    Records are told apart by `kind` alone. A kind or a note topic this
    class does not know is passed over.
    """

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
    """The whole, chained records of a ledger directory, up to the first
    error. The files are read in pieces; `records` holds what the caller
    asked to keep and nothing else."""

    def __init__(self):
        self.exists = False
        self.files = []
        self.count = 0         # whole, chained records read
        self.ledger_id = None  # of the first record
        self.prev = lf.ZERO_HASH
        self.last = None       # the last record
        self.at_head = None    # the record at the head's seq
        self.at_head_place = None  # its (file, line number)
        self.records = []
        self.cooperative = False
        self.clock_back = []   # seqs of records marked `clock_back`
        self.blob_refs = {}    # sha256 of a stored copy -> first seq naming it
        self.blob_refs_bad = []  # seqs whose list of copies is not one
        self.error = None      # {'code', 'file', 'line', 'seq', 'detail'}
        self.torn = None       # {'file', 'line', 'bytes'}: the last file's end
        self.last_file = None
        self.last_size = 0
        self.last_line = b''


def _scan_error(scan_, code, name, line, seq, detail=''):
    scan_.error = {'code': code, 'file': name, 'line': line, 'seq': seq,
                   'detail': detail}
    return False


def _lines(fd):
    """The lines of a file, read in pieces: (bytes, whole).

    `whole` is True for a line that ended with a newline, False for the
    bytes after the last newline (given last, when there are any), and
    None for bytes that reached the size limit of one record with no
    newline (given last; the rest of the file is not read).
    """
    rest = b''
    while True:
        chunk = os.read(fd, READ_CHUNK)
        if not chunk:
            break
        parts = (rest + chunk).split(b'\n')
        rest = parts.pop()
        for part in parts:
            yield part, True
        if len(rest) >= lf.MAX_RECORD_BYTES:
            yield rest, None
            return
    if rest:
        yield rest, False


def _take(result, name, number, line_no, line, final, head_seq, keep):
    """Check one line against the chain so far. False stops the scan."""
    expected = result.count
    try:
        record = lf.parse_canonical(line)
    except lf.FormatError as exc:
        if exc.unparseable and final:
            result.torn = {'file': name, 'line': line_no,
                           'bytes': len(line) + 1}
            return False
        return _scan_error(result, exc.code, name, line_no, expected,
                           exc.detail)
    seq = record.get('seq')
    seq = seq if isinstance(seq, int) else expected
    try:
        lf.check_hash(lf.validate_record(record))
    except lf.FormatError as exc:
        return _scan_error(result, exc.code, name, line_no, seq, exc.detail)
    if result.ledger_id is None:
        result.ledger_id = record['ledger']
    if record['ledger'] != result.ledger_id:
        return _scan_error(result, LEDGER_ID_MISMATCH, name, line_no, seq,
                           'another ledger id inside the chain')
    if record['seq'] != expected:
        return _scan_error(result, SEQ_GAP, name, line_no, seq,
                           f'expected seq {expected}')
    if record['prev'] != result.prev:
        return _scan_error(result, PREV_MISMATCH, name, line_no, seq,
                           'prev is not the hash of the record before')
    starts_file = number > 0 and line_no == 1
    if (record['kind'] == 'segment') != starts_file:
        return _scan_error(result, SEGMENT_INVALID, name, line_no, seq,
                           'a file after the first starts with a segment '
                           'record, and no other record is one')
    if starts_file and (record['file'] != name
                        or record['prev_file'] != result.files[number - 1]):
        return _scan_error(result, SEGMENT_INVALID, name, line_no, seq,
                           'the segment record does not name this file '
                           'and the file before it')
    result.count += 1
    result.prev = record['hash']
    result.last = record
    if record['assurance'] == 'cooperative':
        result.cooperative = True
    ext = record.get('ext')
    if ext is not None and ext.get(CLOCK_BACK) is True:
        result.clock_back.append(record['seq'])
    if record['kind'] in ('request', 'policy') and ext is not None:
        _note_blobs(result, record['seq'], ext.get(BLOBS_KEY))
    if head_seq is not None and record['seq'] == head_seq:
        result.at_head = record
        result.at_head_place = (name, line_no)
    if keep == KEEP_ALL or (keep == KEEP_TO_HEAD and head_seq is not None
                            and record['seq'] <= head_seq):
        result.records.append(record)
    return True


def _note_blobs(result, seq, names):
    """Remember the stored copies one record names. `ext` is not
    validated by the format, so a value that is not a list of sha256
    names is remembered as such and reported by `verify` as a warning."""
    if names is None:
        return
    if not isinstance(names, list) or not all(
            isinstance(name, str) and _HEX64.match(name)
            for name in names):
        result.blob_refs_bad.append(seq)
        return
    for name in names:
        result.blob_refs.setdefault(name, seq)


def _scan_file(result, fd, name, number, head_seq, keep):
    last_file = number == len(result.files) - 1
    size, line_no = 0, 0
    last_line, pending, tail = b'', None, None
    for data, whole in _lines(fd):
        if pending is not None:
            line_no += 1
            if not _take(result, name, number, line_no, pending, False,
                         head_seq, keep):
                return False
            last_line, pending = pending + b'\n', None
        if whole is None:
            return _scan_error(result, lf.RECORD_TOO_LARGE, name,
                               line_no + 1, result.count,
                               'a line over the size limit of one record')
        if whole:
            pending = data
            size += len(data) + 1
        else:
            tail = data
            size += len(data)
    if pending is not None:
        line_no += 1
        if not _take(result, name, number, line_no, pending,
                     last_file and tail is None, head_seq, keep):
            return False
        last_line = pending + b'\n'
    if number > 0 and line_no == 0:
        return _scan_error(result, SEGMENT_INVALID, name, 1, result.count,
                           'a file after the first has no segment record')
    if tail is not None and not last_file:
        return _scan_error(result, TORN_TAIL, name, line_no + 1,
                           result.count, 'a file that is not the last ends '
                           'without a newline')
    if last_file:
        result.last_file, result.last_size = name, size
        result.last_line = last_line
    if tail is not None:
        result.torn = {'file': name, 'line': line_no + 1, 'bytes': len(tail)}
    return True


def scan(root, head_seq=None, keep=KEEP_ALL):
    """Read the ledger files of `root` without a lock. Never raises.

    Memory is one piece of a file and one record, plus the records
    `keep` asks for: all, those up to `head_seq`, or none.
    """
    result = Scan()
    root = resolve_root(root)
    try:
        dirfd = os.open(root, _DIR)
    except FileNotFoundError:
        return result
    except OSError as exc:
        result.exists = True
        _scan_error(result, LEDGER_UNREADABLE, '.', 0, None,
                    f'directory: {exc.strerror}')
        return result
    result.exists = True
    try:
        result.files = sorted(n for n in os.listdir(dirfd) if _FILE.match(n))
        for number, name in enumerate(result.files):
            if name != _file_name(number + 1):
                _scan_error(result, SEGMENT_INVALID, name, 0, result.count,
                            'the files are not numbered from 000001 '
                            'with no gap')
                return result
            try:
                fd = os.open(name, _READ, dir_fd=dirfd)
            except OSError as exc:
                _scan_error(result, LEDGER_UNREADABLE, name, 0, result.count,
                            exc.strerror or 'not readable')
                return result
            try:
                if not stat.S_ISREG(os.fstat(fd).st_mode):
                    _scan_error(result, LEDGER_UNREADABLE, name, 0,
                                result.count, 'not a regular file')
                    return result
                if not _scan_file(result, fd, name, number, head_seq, keep):
                    return result
            finally:
                _close(fd)
        return result
    except OSError as exc:
        _scan_error(result, LEDGER_UNREADABLE, '.', 0, None,
                    exc.strerror or 'not readable')
        return result
    finally:
        _close(dirfd)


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
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None, HEAD_INVALID
        data = b''
        while len(data) <= HEAD_LIMIT:
            piece = os.read(fd, HEAD_LIMIT + 1 - len(data))
            if not piece:
                break
            data += piece
    except OSError:
        return None, HEAD_INVALID
    finally:
        _close(fd)
    if len(data) > HEAD_LIMIT:
        return None, HEAD_INVALID
    try:
        return lf.parse_head(data), None
    except lf.FormatError as exc:
        if exc.code == lf.UNKNOWN_VERSION:
            return None, HEAD_UNKNOWN_VERSION
        return None, HEAD_INVALID


def lock_problem(root):
    """Why a writer could not use the lock file of `root`, or None.

    Reads only: an absent lock file is no problem (a writer makes it).
    """
    try:
        fd = os.open(os.path.join(resolve_root(root), LOCK_NAME), _LOCK)
    except FileNotFoundError:
        return None
    except OSError as exc:
        return exc.strerror or 'cannot be opened'
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return 'not a regular file'
    except OSError as exc:
        return exc.strerror or 'cannot be read'
    finally:
        _close(fd)
    return None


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


def examine(root, keep=KEEP_ALL, settle=True):
    """Decide the state of the ledger at `root`. Reads only.

    The head is read **first** and the files after it. A ledger only
    grows, so a reader with no lock then finds at least the records the
    head names, whatever a writer appends in between; the other order
    reports a ledger "behind its head" that is not.

    `settle`: a reader with no lock that finds records and no head file
    looks again for a short time (the first record of a new ledger is
    written a moment before its head). The writer, which holds the
    lock, does not wait.
    """
    tries = HEAD_SETTLE_TRIES if settle else 1
    for attempt in range(tries):
        head, head_code = read_head(root)
        found = scan(root, head['seq'] if head else None, keep)
        if (head is None and head_code is None and attempt + 1 < tries
                and not found.error and (found.count or found.torn)):
            time.sleep(HEAD_SETTLE_SECS)
            continue
        break
    return _judge(found, head, head_code)


def _judge(found, head, head_code):
    error, count = found.error, found.count
    if head is None and head_code is None:
        if error:
            return Inspection(found, None, error['code'], error['detail'],
                              _where(error))
        if not count and not found.torn:
            return Inspection(found, None, fresh=True)
        return Inspection(found, None, HEAD_MISSING,
                          'the ledger has records and the head file is gone')
    if head is None:
        detail = ('the head file is of a version this reader does not know'
                  if head_code == HEAD_UNKNOWN_VERSION
                  else 'the head file is not in its one form')
        return Inspection(found, None, head_code, detail)
    if error and count <= head['seq']:
        return Inspection(found, head, error['code'], error['detail'],
                          _where(error))
    if found.ledger_id is not None and found.ledger_id != head['ledger']:
        return Inspection(found, head, LEDGER_ID_MISMATCH,
                          'the head names another ledger')
    if count <= head['seq']:
        return Inspection(found, head, LEDGER_BEHIND_HEAD,
                          f'the last record is seq {count - 1} and '
                          f"the head says {head['seq']}")
    if found.at_head['hash'] != head['hash']:
        name, line = found.at_head_place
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
                           'seq': count}, beyond_head=True)
    return Inspection(found, head, ahead=count - 1 - head['seq'])


def _lone_genesis(found):
    """True when the files hold exactly one whole, valid genesis record
    in the first file, and nothing else: no torn bytes, no error."""
    return (found.error is None and found.torn is None and found.count == 1
            and found.files == [FIRST_FILE] and found.last is not None
            and found.last['kind'] == 'genesis' and found.last['seq'] == 0)


class Reader:
    """A ledger as read once, without a lock, up to its head."""

    def __init__(self, root, inspection):
        self.root = resolve_root(root)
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
            self.records = [r for r in inspection.scan.records
                            if r['seq'] <= last]
            self.ignored_after_head = (inspection.scan.count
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
    return Reader(root, examine(root, KEEP_TO_HEAD))


# ── Writing ─────────────────────────────────────────────────────────────────

class Ledger:
    """The one writer of a ledger directory.

    `clock` returns seconds since the epoch. `log` gets one text line
    per event worth a line. Opening an empty or absent directory writes
    the genesis record; the directory's parent must exist. A fault found
    at open, or later, stays for the life of the object: `fault` holds
    its code and every append answers LEDGER_UNAVAILABLE.
    """

    def __init__(self, root, clock=None, log=None, assurance=None,
                 created_by=None, lock_timeout=LOCK_TIMEOUT_SECS,
                 monotonic=None):
        self.root = resolve_root(root)
        self._monotonic = monotonic or time.monotonic
        self._reopen_tries = 0
        self.reopen_at = None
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
        self._files = [FIRST_FILE]
        self._file = FIRST_FILE
        self._size = 0
        self._last_line = b''
        self.run_locked(lambda: None)

    # ── The lock ──

    def _root_problem(self):
        """Why this directory cannot hold a ledger, or None.

        Makes the directory when it is absent and its parent exists.
        Nothing else is made before this check passes: a refused writer
        leaves no directory and no lock file. Parents are never made.
        """
        try:
            info = os.lstat(self.root)
        except FileNotFoundError:
            if not os.path.isdir(os.path.dirname(self.root)):
                return 'the parent directory does not exist'
            try:
                os.mkdir(self.root, 0o750)
            except FileExistsError:
                return self._root_problem()
            except OSError as exc:
                return f'cannot be made: {exc.strerror}'
            return None
        except OSError as exc:
            return exc.strerror or 'cannot be read'
        if stat.S_ISLNK(info.st_mode):
            return 'a link'
        if not stat.S_ISDIR(info.st_mode):
            return 'not a directory'
        return None

    def _acquire(self):
        """(descriptor, None) with the lock held, or (None, code)."""
        deadline = time.monotonic() + self._lock_timeout
        if not self._thread_lock.acquire(timeout=self._lock_timeout):
            return None, LEDGER_BUSY
        fd, code = None, LEDGER_UNAVAILABLE
        try:
            problem = self._root_problem()
            if problem:
                self._set_fault(LEDGER_ROOT_REFUSED, problem)
            else:
                fd, code = self._lock_file(deadline)
        finally:
            if fd is None:
                self._thread_lock.release()
        return fd, code

    def _lock_file(self, deadline):
        try:
            fd = os.open(os.path.join(self.root, LOCK_NAME),
                         _LOCK | os.O_CREAT, 0o640)
        except OSError as exc:
            self._set_fault(LEDGER_LOCK_UNUSABLE,
                            exc.strerror or 'cannot be opened')
            return None, LEDGER_UNAVAILABLE
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError(errno.EINVAL, 'not a regular file')
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return fd, None
                except OSError as exc:
                    if exc.errno not in (errno.EAGAIN, errno.EACCES):
                        raise
                if time.monotonic() >= deadline:
                    _close(fd)
                    return None, LEDGER_BUSY
                time.sleep(0.01)
        except OSError as exc:
            _close(fd)
            self._set_fault(LEDGER_LOCK_UNUSABLE,
                            exc.strerror or 'cannot be locked')
            return None, LEDGER_UNAVAILABLE

    def _release(self, fd):
        try:
            _close(fd)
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
        fd, code = self._acquire()
        if fd is None:
            return Result(code, detail=self.fault or '')
        try:
            refused = self._sync_locked()
            if refused is not None:
                return refused
            return action()
        finally:
            self._release(fd)

    def now(self):
        """The writer's clock, in whole seconds. The rule layer computes
        expiry from this clock and from `last_ts`, never from its own."""
        return int(self._clock())

    def log(self, line):
        """One line to the writer's log."""
        self._log(line)

    def append(self, kind, fields, ext=None):
        """Append one record. See `Result`."""
        return self.run_locked(lambda: self.append_locked(kind, fields, ext))

    # ── State ──

    def _set_fault(self, code, detail='', where=None):
        self.fault, self.fault_detail, self.fault_where = code, detail, where
        self._log(f'ledger-fault {code} {detail}'.rstrip())
        if code in REOPEN_FAULTS:
            wait = min(REOPEN_FIRST_SECS * 2 ** self._reopen_tries,
                       REOPEN_MAX_SECS)
            self.reopen_at = self._monotonic() + wait
        else:
            self.reopen_at = None

    def reopen(self):
        """Try again to open a ledger whose fault may have passed.

        Returns a `Result`: `OK` when the object has no fault (any more);
        `LEDGER_REOPEN_WAIT` before `reopen_at`; `LEDGER_UNAVAILABLE` for
        a fault that is never re-opened (`REOPEN_FAULTS` lists the ones
        that are) and when the new try faults again, which doubles the
        wait up to `REOPEN_MAX_SECS`. A busy lock is not a fault: it is
        given back as `LEDGER_BUSY` and the object stays usable.
        """
        if not self.fault:
            return Result(OK)
        if self.fault not in REOPEN_FAULTS:
            return Result(LEDGER_UNAVAILABLE,
                          detail=f'{self.fault} is not re-opened: verify, '
                          'repair the ledger and restart')
        if self.reopen_at is not None and self._monotonic() < self.reopen_at:
            return Result(LEDGER_REOPEN_WAIT, detail=self.fault)
        before = self.fault
        self._reopen_tries += 1
        self.fault, self.fault_detail, self.fault_where = None, '', None
        self._loaded = False
        refused = self.run_locked(lambda: None)
        if self.fault:
            return Result(LEDGER_UNAVAILABLE, detail=self.fault)
        self._reopen_tries = 0
        self.reopen_at = None
        if isinstance(refused, Result):
            return refused
        self._log(f'ledger-reopened after {before}')
        return Result(OK)

    def _sync_locked(self):
        """Make memory equal the files. None, or the Result that refuses."""
        if self._loaded:
            head, code = read_head(self.root)
            if (code is None
                    and head == lf.head_fields(self.ledger_id, self.seq,
                                               self.head_hash)
                    and self._files_now() == self._files
                    and self._tail_is_ours()):
                return None
            self._loaded = False
        return self._load_locked()

    def _files_now(self):
        try:
            return sorted(n for n in os.listdir(self.root) if _FILE.match(n))
        except OSError:
            return None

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
            _close(fd)

    def _load_locked(self):
        state = examine(self.root, KEEP_ALL, settle=False)
        if state.fresh:
            return self._genesis_locked()
        if state.state == HEAD_MISSING and _lone_genesis(state.scan):
            genesis = state.scan.last
            try:
                self._put_head(genesis['ledger'], genesis['seq'],
                               genesis['hash'])
            except OSError as exc:
                return Result(LEDGER_WRITE_FAILED,
                              detail=f'head: {exc.strerror}')
            self._log('ledger-head-healed one genesis record and no head')
            self._sync_head_dir()
            state = examine(self.root, KEEP_ALL, settle=False)
        if state.state:
            self._set_fault(state.state, state.detail, state.where)
            return Result(LEDGER_UNAVAILABLE, detail=state.state)
        found = state.scan
        last = found.last
        if state.ahead:
            try:
                self._put_head(last['ledger'], last['seq'], last['hash'])
            except OSError as exc:
                return Result(LEDGER_WRITE_FAILED,
                              detail=f'head: {exc.strerror}')
            self._log(f'ledger-head-advanced count={state.ahead} '
                      f"from={state.head['seq']} to={last['seq']}")
            self._sync_head_dir()
        self.index = Index()
        for record in found.records:
            self.index.add(record)
        self._remember(last, found.files, found.last_file, found.last_size,
                       found.last_line)
        return None

    def _remember(self, record, files, name, size, line):
        self.ledger_id = record['ledger']
        self.seq = record['seq']
        self.head_hash = record['hash']
        self.last_ts = lf.parse_ts(record['ts'])
        self._files = list(files)
        self._file, self._size, self._last_line = name, size, line
        self._loaded = True

    def _genesis_locked(self):
        self.ledger_id = secrets.token_hex(16)
        self.seq, self.head_hash, self.last_ts = -1, lf.ZERO_HASH, None
        self.index = Index()
        self._files = [FIRST_FILE]
        self._file, self._size, self._last_line = FIRST_FILE, 0, b''
        result = self._write_locked('genesis', {
            'format': lf.FORMAT_NAME, 'created_by': self._created_by}, None)
        if not result.written:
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
        if isinstance(ext, dict) and any(
                isinstance(key, str) and key.startswith('_')
                for key in ext):
            return Result(EXT_KEY_RESERVED,
                          detail='ext keys that start with _ are the '
                          "writer's")
        return self._write_locked(kind, fields, ext)

    def _write_locked(self, kind, fields, ext):
        if kind == 'segment':
            # A segment record starts a file after the first. Roll-over
            # is not written yet, and anywhere else the record would
            # fault the ledger at its next open.
            return Result(SEGMENT_INVALID,
                          detail='roll-over is not written yet')
        now = int(self._clock())
        try:
            if self.last_ts is not None and now < self.last_ts:
                ext = dict(ext or {})
                ext[CLOCK_BACK] = True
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
            self._put_head(record['ledger'], record['seq'], record['hash'])
        except OSError as exc:
            # The record is whole and synced but nobody was told, and the
            # head still names the record before. Take it out again, so
            # that "no result" stays "no record".
            if not self._cut_back(path, before):
                # Head not written, record not removed: the next open
                # adopts the record. Never answer this as "no record".
                self._loaded = False
                self._log('ledger-outcome-unknown '
                          f"seq={record['seq']} the head write failed "
                          'and the record could not be taken out')
                return Result(LEDGER_OUTCOME_UNKNOWN,
                              detail=f'head: {exc.strerror or exc}; '
                              'the record is still in the file')
            return Result(LEDGER_WRITE_FAILED,
                          detail=f'head: {exc.strerror or exc}')
        # From here the head names the record: it stands, whatever fails.
        self.index.add(record)
        self._remember(record, self._files, self._file, before + len(line),
                       line)
        problem = self._sync_head_dir()
        if problem:
            return Result(LEDGER_WRITTEN_UNSYNCED, record, problem)
        return Result(OK, record)

    def _write_line(self, path, line, before):
        """One write and one sync; the first record of a file also syncs
        the directory. On any failure the file is cut back."""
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
                if before == 0:
                    self._sync_dir(self.root)
            except OSError:
                try:
                    os.ftruncate(fd, before)
                    os.fsync(fd)
                except OSError as exc:
                    self._set_fault(TORN_TAIL, 'a failed write could not '
                                    f'be cut back: {exc.strerror}')
                raise
        finally:
            _close(fd)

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
            _close(fd)

    def _put_head(self, ledger_id, seq, hash_):
        """The head through a synced temporary file and a rename. When it
        raises, the head file is the one from before."""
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
            _close(fd)
        os.rename(temporary, self.head_file)

    def _sync_head_dir(self):
        """Sync the head's directory after the rename. None, or why the
        sync failed (one log line; the head file itself is in place)."""
        try:
            self._sync_dir(os.path.dirname(self.head_file))
        except OSError as exc:
            problem = f'head directory sync: {exc.strerror or exc}'
            self._log(f'ledger-unsynced {problem}')
            return problem
        return None

    @staticmethod
    def _sync_dir(path):
        fd = os.open(path, _DIR)
        try:
            os.fsync(fd)
        finally:
            _close(fd)


# ── The two commands ────────────────────────────────────────────────────────

def _fault_line(code, where, detail):
    where = where or {}

    def part(name):
        value = where.get(name)
        return '-' if value is None else value
    text = (f"FAULT {code} file={part('file')} line={part('line')} "
            f"seq={part('seq')}")
    return f'{text} {detail}'.rstrip()


def _blob_state(dirfd, name):
    """None when `blobs/<name>` hashes to its name, else the code."""
    try:
        fd = os.open(name, _READ, dir_fd=dirfd)
    except OSError:
        return BLOB_MISSING
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return BLOB_MISSING
        digest = hashlib.sha256()
        while True:
            chunk = os.read(fd, READ_CHUNK)
            if not chunk:
                break
            digest.update(chunk)
    except OSError:
        return BLOB_MISMATCH
    finally:
        _close(fd)
    return None if digest.hexdigest() == name else BLOB_MISMATCH


def check_blobs(root, refs):
    """(fault, warning lines) for the stored copies of `root`.

    `refs` maps the sha256 name of each copy a record names to the seq
    of the first record that names it. `fault` is None, or (code, where,
    detail) for the first copy, in seq order, that is absent, is not a
    regular file (`BLOB_MISSING`) or does not hash to its name
    (`BLOB_MISMATCH`). A file under `blobs/` that no record names is a
    warning, never a fault: a writer that died between the copy and the
    record leaves one. Reads only.
    """
    names, dirfd = [], None
    try:
        rootfd = os.open(resolve_root(root), _DIR)
    except OSError:
        rootfd = None
    if rootfd is not None:
        try:
            dirfd = os.open(BLOBS_DIR, _DIR, dir_fd=rootfd)
            names = sorted(os.listdir(dirfd))
        except OSError:
            pass
        finally:
            _close(rootfd)
    try:
        for name, seq in sorted(refs.items(), key=lambda item: item[1:]
                                + item[:1]):
            code = BLOB_MISSING if dirfd is None else _blob_state(dirfd, name)
            if code:
                detail = ('a stored copy a record names is not there'
                          if code == BLOB_MISSING else
                          'a stored copy does not hash to its name')
                return (code, {'file': f'{BLOBS_DIR}/{name}', 'seq': seq},
                        detail), []
    finally:
        if dirfd is not None:
            _close(dirfd)
    unused = [name for name in names if name not in refs]
    lines = ['WARN blob-unused file=' + (
        f'{BLOBS_DIR}/{name}' if _PLAIN_NAME.match(name)
        else '(a name that is not plain text)')
        for name in unused[:UNUSED_BLOB_LINES]]
    if len(unused) > UNUSED_BLOB_LINES:
        lines.append(f'WARN blob-unused {len(unused) - UNUSED_BLOB_LINES} '
                     'more')
    return None, lines


def verify(root):
    """(exit code, stdout lines, cooperative) for `verify`."""
    state = examine(root, KEEP_NONE)
    found = state.scan
    if state.fresh:
        return 3, [_fault_line(NO_LEDGER, None, 'no ledger at this path')], \
            False
    if state.state:
        return 3, [_fault_line(state.state, state.where, state.detail)], \
            found.cooperative
    problem = lock_problem(root)
    if problem:
        return 3, [_fault_line(LEDGER_LOCK_UNUSABLE, {'file': LOCK_NAME},
                               f'the lock file: {problem}')], \
            found.cooperative
    fault, blob_lines = check_blobs(root, found.blob_refs)
    if fault:
        return 3, [_fault_line(*fault)], found.cooperative
    lines = [f'WARN clock-back seq={seq}' for seq in found.clock_back]
    lines += [f'WARN blob-list-malformed seq={seq}'
              for seq in found.blob_refs_bad]
    lines += blob_lines
    if state.ahead:
        lines.append(f'NOTE ahead-of-head count={state.ahead} (in flight, '
                     'or a head write was lost; the next writer advances '
                     'the head)')
    lines.append(f"OK ledger={state.head['ledger']} records={found.count} "
                 f"head_seq={state.head['seq']}")
    return 0, lines, found.cooperative


def show(root, ticket, type_, scheme, content_id):
    """(exit code, stdout lines, stderr lines, cooperative) for `show`.

    The record is `Index.latest_decision`'s: not `decisions.find_decision`,
    so it is not said to stand."""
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
    try:
        if args.command == 'verify':
            code, lines, cooperative = verify(args.root)
        else:
            code, lines, errors, cooperative = show(
                args.root, args.ticket, args.type_, args.scheme,
                args.content_id)
    except Exception as exc:  # a failure is never "no decision" (exit 1)
        print(_fault_line(LEDGER_UNREADABLE, None,
                          f'unexpected {type(exc).__name__}'),
              file=sys.stderr)
        return 3
    if cooperative:
        print(COOPERATIVE_WARNING, file=sys.stderr)
    for line in errors:
        print(line, file=sys.stderr)
    for line in lines:
        print(line)
    return code


if __name__ == '__main__':
    sys.exit(main())
