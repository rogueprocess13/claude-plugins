"""Content ids for the decision ledger: what a decision is bound to.

Programme Phase 8 of the trusted control plane (decision-ledger, slice
3). A decision in the ledger names a content id. This module computes
that id from the files a worker wrote, or from facts the control side
fetches, and keeps a copy of every byte the id covers.

**Nothing in production imports it with `FLEET_CONTROL_FACTS` off.**
The modules that may import it are listed in
`tests/test_ledger_tools.py` (`NothingImportsTheLedger`); with the flag
off none of them loads it.

**It is not a security boundary.** fleetd and its workers are one Linux
user. A worker can change its files between this read and its own use
of them, and can rewrite the stored copies. What this module gives
today is one exact, repeatable id and a copy of the bytes it stands
for.

One read, one truth
    Every file is opened once, without following a link, through the
    hardened reader of `worker_file`. The bytes of that one read are
    the only bytes used: for the hash in the content record, for the
    stored copy and for the text an operator is shown, so the id, the
    copy and the display always agree with each other. A symbolic
    link, a FIFO and a file over the limit are `CONTENT_UNREADABLE`,
    never a skip. A change during the read is found on a best-effort
    basis only: by the file's size or its modification time, before
    and after. A writer that keeps both is not seen, and the id is
    then the id of the bytes that were read.

    A file with a second hard link is read, with the one warning line
    of `worker_file`. A directory with no file in it is not part of
    any id.

Result
    `compute(ticket, type, scheme, sources, fetch, display=True)`
    returns a `Computed`. With `ok` it holds the content id, the content
    record, the stored copies (`blobs`: sha256 to bytes), the display
    text and its `snapshot` (`{sha256, size}`). Without, `code` is
    `CONTENT_UNREADABLE` or `CONTENT_TOO_LARGE_TO_SHOW` and `detail`
    says why. It never raises.

    `display=False` is for a record no person is shown (a policy
    record): no display text is built, so `display` and `snapshot` are
    None, the display is not among the stored copies, and the display
    limit does not apply. The content id is the same either way.

Schemes read from files: `plan-v1`, `risk-v1`, `question-v1`, `adr-v1`.
Schemes whose content is a fact from outside (`merge-v1`, `epic-v1`,
`directive-v1`, `position-v1`) are a table of names and fields. They
need a `fetch` function of the control side and fail closed without
one. No parameter of this module takes those facts from a caller.

`plan-v1` and `risk-v1` are their own rules on bytes. They are not the
bash plan binding (`ticket-auto-pipeline/lib/plan-binding.sh`) or the
bash risk fingerprint (`lib/regression-risk.sh`) and do not claim to
equal them; `docs/decision-ledger.md` lists the differences.
"""
import hashlib
import os
import re
import secrets
import stat
import sys
from collections import namedtuple
from pathlib import Path

try:
    from . import ledger_format as lf
    from . import worker_file as wf
except ImportError:  # run as a plain script
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fleetd import ledger_format as lf
    from fleetd import worker_file as wf

OK = 'OK'
CONTENT_UNREADABLE = 'CONTENT_UNREADABLE'
CONTENT_TOO_LARGE_TO_SHOW = 'CONTENT_TOO_LARGE_TO_SHOW'
BLOB_WRITE_FAILED = 'BLOB_WRITE_FAILED'
BLOB_MISMATCH = 'BLOB_MISMATCH'

# One file of a plan, notes.md, or an ADR is never read past this.
FILE_LIMIT = 1024 * 1024
# The text an operator is shown. A request never carries a cut-off text.
DISPLAY_LIMIT = 256 * 1024
# The most bytes an openspec plan may hold when no display is built
# (`display=False`, a policy record): a bound on memory, not on what a
# person can read (control-recorded-facts F9).
PLAN_READ_LIMIT = 16 * 1024 * 1024
MAX_FILES = 512
MAX_DEPTH = 8
BLOBS_DIR = 'blobs'
BLOB_MODE = 0o440

# The scheme of each decision type. One type, one scheme.
TYPE_SCHEMES = {
    'plan-approval': 'plan-v1',
    'regression-risk-ack': 'risk-v1',
    'open-question-answer': 'question-v1',
    'adr-acceptance': 'adr-v1',
    'merge': 'merge-v1',
    'epic-acceptance-start': 'epic-v1',
    'epic-acceptance-pass': 'epic-v1',
    'directive-change': 'directive-v1',
    'reject': 'position-v1',
    'cancel': 'position-v1',
    # A policy record only (no person decides a spawn): fleetd's record
    # of one phase spawn it made (control-recorded-facts D4).
    'phase-spawn': 'position-v1',
}

# Schemes whose content is a fact from outside: the fields, in the
# order the display shows them. `position-v1` is final since
# control-recorded-facts (fleet-controller 0.104.0): `position` is the
# step as fleetd's store records it (`phase_dispatch.sequence_position` for a sequence
# sub-step) and `plan_id` the plan's `plan-v1` content id or null.
OUTSIDE_SCHEMES = {
    'merge-v1': ('repo', 'number', 'base_ref', 'head_sha'),
    'epic-v1': ('epic', 'branch', 'head_sha'),
    'directive-v1': ('epic', 'directive_sha256'),
    'position-v1': ('ticket', 'position', 'plan_id'),
}

# plan-v1: the sections of notes.md that are NOT covered, by heading
# text. Every other section, and the text before the first heading, is.
# These two are rewritten by phases after an approval (evidence table in
# docs/decision-ledger.md).
NOTES_EXCLUDED = ('Session Log', 'Review Notes')

PLAN_SIMPLE = 'simple-fix'
PLAN_OPENSPEC = 'openspec'
SIMPLE_FIX_FILE = 'simple-fix.md'
TASKS_FILE = 'tasks.md'
NOTES_FILE = 'notes.md'
CHECKLIST_HEADING = 'Completion Checklist'
QUESTIONS_HEADING = 'Open Questions'
QUESTION_PREFIX = b'- [needs-human]'

#: Where the plan of one ticket is. `plan` is `simple-fix` (the file
#: `simple-fix.md` in `ticket_dir`) or `openspec` (every file under
#: `change_dir`). `notes.md` is read from `ticket_dir`. The control side
#: resolves both paths; `owner_uid` names the files' owner when it is
#: not the caller's own user.
PlanSources = namedtuple('PlanSources',
                         'ticket_dir plan change_dir owner_uid',
                         defaults=(None, None))
#: `notes.md` of one ticket, for `risk-v1`.
NotesSource = namedtuple('NotesSource', 'ticket_dir owner_uid',
                         defaults=(None,))
#: One open question: `question` is the sha256 of its bullet line, as
#: `open_questions` gives it. `text` and `section` (bytes, both or
#: neither): control's own copy of the line and of its section, for a
#: question that is not a `- [needs-human]` bullet of notes.md. No file is
#: read then, so a later compute cannot find that a file changed.
QuestionSource = namedtuple('QuestionSource',
                            'ticket_dir question owner_uid text section',
                            defaults=(None, None, None))
#: One ADR file: `directory` holds it, `name` is the file, `adr` the
#: record id its front matter must carry.
AdrSource = namedtuple('AdrSource', 'directory name adr owner_uid',
                       defaults=(None,))

Computed = namedtuple(
    'Computed', 'ok code detail ticket type scheme content_id content '
    'blobs display snapshot')
Stored = namedtuple('Stored', 'ok code detail')
Sections = namedtuple('Sections', 'ok error preamble sections')

_HEX64 = re.compile(r'[0-9a-f]{64}\Z')
_HEX_SHA = re.compile(r'(?:[0-9a-f]{40}|[0-9a-f]{64})\Z')
_TEXT = re.compile(r'[\x20-\x7e]{1,255}\Z')
_ADR_ID = re.compile(r'ADR-[0-9]{4,8}\Z')
_FENCE = re.compile(rb' {0,3}(`{3,}|~{3,})(.*)\Z', re.DOTALL)
# A task-list item whose box is ticked: optional indent, a bullet or a
# number, at least one space or tab, then `[x]` or `[X]`. Space and tab
# only: no other byte counts as white space here.
_TICKED = re.compile(rb'\A([ \t]*(?:[-*+]|[0-9]+[.)])[ \t]+\[)[xX](\])')


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _refuse(code, detail, ticket=None, type_=None, scheme=None):
    return Computed(False, code, detail, ticket, type_, scheme, None, None,
                    None, None, None)


class _Refused(Exception):
    """Carries a refusal out of a scheme function. Never leaves this
    module."""

    def __init__(self, detail, code=CONTENT_UNREADABLE):
        super().__init__(detail)
        self.code = code
        self.detail = detail


# ── Bytes rules ─────────────────────────────────────────────────────────────

def fence_flags(lines):
    """For each line, True when it is inside a code fence (the fence's
    own two lines included).

    A fence opens at a line of three or more backticks or tildes after
    at most three spaces. It closes at a line of the same character, at
    least as many of them, with only spaces, tabs or a carriage return
    after. A fence that is never closed runs to the end.
    """
    flags = []
    char, length = None, 0
    for line in lines:
        match = _FENCE.match(line)
        if char is None:
            if match:
                char, length = match.group(1)[:1], len(match.group(1))
                flags.append(True)
            else:
                flags.append(False)
            continue
        flags.append(True)
        if (match and match.group(1)[:1] == char
                and len(match.group(1)) >= length
                and not match.group(2).strip(b' \t\r')):
            char, length = None, 0
    return flags


def fence_open(data):
    """Whether a code fence in `data` is never closed: what is appended
    would be inside it."""
    # A line of its own after the text is in the fence only then.
    return fence_flags(data.split(b'\n') + [b''])[-1]


def _untick(line):
    return _TICKED.sub(rb'\1 \2', line, count=1)


def normalise_ticks(data):
    """`data` with the tick byte of every task-list item outside a code
    fence written as a space: `- [x]` and `- [X]` become `- [ ]`.

    The one departure from "exact" in `plan-v1`. It works on bytes,
    lines are split at `\\n` only, and white space is the space and the
    tab. One byte changes per item and no byte is added or removed, so
    the rule cannot carry new text. Applied to an openspec `tasks.md`,
    whole file.
    """
    lines = data.split(b'\n')
    flags = fence_flags(lines)
    return b'\n'.join(line if fenced else _untick(line)
                      for line, fenced in zip(lines, flags))


def simple_fix_checklist_exception(data):
    """(bytes, applied): `simple-fix.md` with the tick byte normalised
    ONLY inside its `## Completion Checklist` section.

    **Pending the owner's confirmation.** The implement phase ticks the
    boxes of that one section of a simple plan, so without this rule
    every approval of a simple plan is stale at the first ticked box.
    Changing or removing the rule means a new scheme name (`plan-v2`),
    which is possible because nothing uses `plan-v1` in production
    before the enforcement phase.

    `applied` is False, and the bytes come back as given, when the file
    has no such section, has it twice, or has a `## ` line inside a code
    fence: then the file is hashed raw.
    """
    found = split_sections(data)
    if not found.ok:
        return data, False
    out, applied = [found.preamble], False
    for name, body in found.sections:
        if name == CHECKLIST_HEADING:
            body, applied = normalise_ticks(body), True
        out.append(body)
    return (b''.join(out), True) if applied else (data, False)


#: Why `split_sections` refuses a file whose heading lines end in CRLF.
CRLF_ENDINGS = 'crlf-line-endings'


def _heading_text(name):
    return bool(name) and not any(ord(ch) < 32 or ord(ch) == 127
                                  for ch in name)


def split_sections(data):
    """The `## ` sections of a markdown file, on bytes.

    A section starts at a line that begins with `## ` outside a code
    fence and runs to the next such line. Its name is the rest of that
    line without trailing spaces and tabs. `preamble` is the bytes
    before the first section; `sections` is a list of (name, bytes) in
    file order, heading line included. The parts joined are the file.

    Refused (`ok` False, `error` says which): a `## ` line inside a code
    fence (`fenced-heading`), the same name twice
    (`duplicate-heading`), a name that is empty, not UTF-8 or holds a
    control character (`heading-not-text`). A name that is text but for
    one carriage return at its end, as in a file with CRLF line endings,
    has a reason of its own (`crlf-line-endings`): it is refused as
    before, and the reason says what to change in the file.
    """
    lines = data.split(b'\n')
    flags = fence_flags(lines)
    parts, names, current = [], [], []
    for index, (line, fenced) in enumerate(zip(lines, flags)):
        whole = line + (b'\n' if index < len(lines) - 1 else b'')
        if line.startswith(b'## '):
            if fenced:
                return Sections(False, 'fenced-heading', None, None)
            try:
                name = line[3:].rstrip(b' \t').decode('utf-8')
            except UnicodeDecodeError:
                return Sections(False, 'heading-not-text', None, None)
            if not _heading_text(name):
                return Sections(
                    False, CRLF_ENDINGS if name.endswith('\r')
                    and _heading_text(name[:-1].rstrip(' \t'))
                    else 'heading-not-text', None, None)
            if name in names:
                return Sections(False, 'duplicate-heading', None, None)
            parts.append(b''.join(current))
            names.append(name)
            current = []
        current.append(whole)
    parts.append(b''.join(current))
    return Sections(True, '', parts[0], list(zip(names, parts[1:])))


def open_questions(section):
    """The open questions of an `## Open Questions` section's bytes:
    a list of (sha256, line bytes), one per line that starts with
    `- [needs-human]`, in file order. The line is taken without its
    newline; an edited question is another question."""
    found = []
    for line in section.split(b'\n'):
        if line.startswith(QUESTION_PREFIX):
            found.append((_sha(line), line))
    return found


_RISK_HEADING = re.compile(rb' {0,3}(#{2,})[ \t]')


def risk_text(data):
    """(text, error): the Regression Risk section of a `notes.md`, as
    the exact bytes of the file.

    The section starts at a heading line (two or more `#`, at most
    three spaces before, then a space or a tab) that holds "regression
    risk" in any ASCII case. It ends before the next heading line of
    the same or a higher level, or at the end of the file. The text is
    the heading line and every byte after it up to that end: no
    character is dropped, changed or collapsed, and no line is left
    out. The pipeline writes nothing into this section after it is
    approved, so there is nothing to leave out.

    `error`, with the text None: `nul-byte` for a file with a NUL byte,
    `no-section` when there is no such section, `more-than-one-section`
    when a second heading line holds the words, inside the first
    section or after it.
    """
    if b'\x00' in data:
        return None, 'nul-byte'
    begin = finish = None
    level = offset = 0
    for line in data.split(b'\n'):
        heading = _RISK_HEADING.match(line)
        if heading:
            this = len(heading.group(1))
            if b'regression risk' in line.lower():
                if begin is not None:
                    return None, 'more-than-one-section'
                begin, level = offset, this
            elif begin is not None and finish is None and this <= level:
                finish = offset
        offset += len(line) + 1
    if begin is None:
        return None, 'no-section'
    return data[begin:len(data) if finish is None else finish], ''


# ── The one read ────────────────────────────────────────────────────────────

def _read_once(dirfd, name, limit=FILE_LIMIT, where=None):
    """(bytes, '') from one open of `name`, or (None, reason).

    The hardened open of `worker_file`: no link followed, a regular
    file only, never blocks. The size seen at the open is the number of
    bytes that must come back; a file that is larger or smaller by the
    end of the read, or whose modification time moved, is refused. That
    check is best-effort: a writer that keeps the size and puts the
    time back is not seen.

    A file with a second hard link (it may also be a file outside the
    directory) is read all the same, with the warning line
    `worker_file.read_one_shot` prints for one.
    """
    fd, info = wf._open_regular(dirfd, name)
    if fd is None:
        return None, info.reason
    try:
        if info.st_nlink > 1:
            wf.warn_hard_link('the read', where or name)
        size = info.st_size
        if size > limit:
            return None, wf.OVERSIZE
        data = wf._read_upto(fd, size + 1)
        after = os.fstat(fd)
        if (len(data) != size or after.st_size != size
                or after.st_mtime_ns != info.st_mtime_ns):
            return None, 'changed-during-read'
        return data, ''
    except OSError:
        return None, wf.ERROR
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


class _Dir:
    """A directory descriptor that closes itself."""

    def __init__(self, result, what):
        if not result.ok:
            raise _Refused(f'{what}: {result.reason}')
        self.fd = result.data

    def __enter__(self):
        return self.fd

    def __exit__(self, *exc):
        try:
            os.close(self.fd)
        except OSError:
            pass
        return False


def _root(path, owner_uid, what):
    if not isinstance(path, (str, os.PathLike)) or not os.fspath(path):
        raise _Refused(f'{what}: no path')
    try:
        return _Dir(wf.open_root(path, owner_uid=owner_uid), what)
    except (ValueError, TypeError):
        raise _Refused(f'{what}: bad path')


def _need(dirfd, name, what):
    data, reason = _read_once(dirfd, name, where=what)
    if data is None:
        raise _Refused(f'{what}: {reason}')
    return data


# Characters a plan file's name may not hold, besides the control
# characters `worker_file` refuses: the C1 controls, the soft hyphen,
# and a fixed list of marks that change the direction of text or have
# no width. A name with one can look like another name where it is
# shown. The list is fixed here, so the answer does not move with the
# Unicode tables of the Python that runs it. It holds the combining
# grapheme joiner, the variation selectors and the tag characters; it is
# not every character with no width (a Hangul filler and other
# default-ignorable characters are read: `docs/decision-ledger.md`,
# "Limit of `bad-name`").
_NAME_HIDDEN = re.compile(
    '[\u0080-\u009f\u00ad\u034f\u061c\u180e\u200b-\u200f\u2028-\u202e'
    '\u2060-\u206f\ufe00-\ufe0f\ufeff\ufff9-\ufffb'
    '\U000e0000-\U000e007f\U000e0100-\U000e01ef]')


def _walk(dirfd, prefix, depth, found, total_limit=DISPLAY_LIMIT):
    """Every file under `dirfd`, read once each: (path, bytes) into
    `found`. Anything that is not a directory or a regular file, a name
    that is not plain text, and a tree that is too deep or too large
    are refusals."""
    try:
        names = sorted(os.listdir(dirfd))
    except OSError:
        raise _Refused(f'plan directory {prefix or "."}: not readable')
    for name in names:
        try:
            name.encode('utf-8')
        except UnicodeEncodeError:
            raise _Refused('plan file: name-not-utf8')
        if not wf._name_ok(name) or _NAME_HIDDEN.search(name):
            raise _Refused('plan file: bad-name')
        path = prefix + name
        try:
            info = os.stat(name, dir_fd=dirfd, follow_symlinks=False)
        except OSError:
            raise _Refused(f'plan file {path}: changed-during-read')
        if stat.S_ISDIR(info.st_mode):
            if depth >= MAX_DEPTH:
                raise _Refused(f'plan directory {path}: too-deep')
            with _Dir(wf.open_child(dirfd, name),
                      f'plan directory {path}') as child:
                _walk(child, path + '/', depth + 1, found, total_limit)
        elif stat.S_ISREG(info.st_mode):
            if len(found) >= MAX_FILES:
                raise _Refused('plan: too-many-files')
            found.append((path, _need(dirfd, name, f'plan file {path}')))
            if sum(len(data) for _, data in found) > total_limit:
                raise _Refused('plan', CONTENT_TOO_LARGE_TO_SHOW)
        else:
            raise _Refused(f'plan file {path}: ' + (
                wf.LINK if stat.S_ISLNK(info.st_mode) else wf.NOT_REGULAR))


# ── Display ─────────────────────────────────────────────────────────────────

def _display(parts):
    """The text an operator is shown, from the stored bytes and nothing
    else. `parts` is a list of (label, bytes or None). Each part has a
    header line with its length and hash, so a part cannot pass for the
    start of the next one to a program that reads the lengths."""
    out = []
    for label, data in parts:
        if data is None:
            out.append(f'=== {label}: missing ===\n'.encode('utf-8'))
            continue
        out.append(f'=== {label} bytes={len(data)} sha256={_sha(data)} '
                   f'===\n'.encode('utf-8'))
        out.append(data)
        if not data.endswith(b'\n'):
            out.append(b'\n')
    return b''.join(out)


def plan_display_size(computed):
    """The length of the text a person would be shown for a `plan-v1`
    result taken with `display=False`, or None for any other result. Kept
    equal to `compute(..., display=True).display` by a test."""
    if not computed.ok or computed.scheme != 'plan-v1':
        return None
    parts = [(f"plan file {item['path']!r}", computed.blobs[item['sha256']])
             for item in computed.content['files']]
    for item in computed.content['notes']:
        name = item['section']
        if item.get('missing'):
            parts.append((NOTES_FILE, None))
        elif item.get('excluded'):
            parts.append((f"{NOTES_FILE} section {name!r} at place "
                          f"{item['index']}, text left out, heading line",
                          computed.blobs[item['heading_sha256']]))
        else:
            parts.append((f'{NOTES_FILE} section {name!r}' if name
                          else f'{NOTES_FILE} before the first section',
                          computed.blobs[item['sha256']]))
    return len(_display(parts))


# ── Schemes read from files ─────────────────────────────────────────────────

def _plan_files(sources, show=True):
    """[(path, bytes as hashed, normalised)] of the plan, sorted by the
    UTF-8 bytes of the whole path (`a.md` is before `a/z`). A directory
    with no file in it gives nothing."""
    if sources.plan == PLAN_SIMPLE:
        with _root(sources.ticket_dir, sources.owner_uid,
                   'ticket directory') as dirfd:
            raw = _need(dirfd, SIMPLE_FIX_FILE, f'plan file {SIMPLE_FIX_FILE}')
        data, applied = simple_fix_checklist_exception(raw)
        return [(SIMPLE_FIX_FILE, data, applied)]
    if sources.plan != PLAN_OPENSPEC:
        raise _Refused('plan: unknown kind')
    found = []
    with _root(sources.change_dir, sources.owner_uid,
               'plan directory') as dirfd:
        _walk(dirfd, '', 0, found,
              DISPLAY_LIMIT if show else PLAN_READ_LIMIT)
    if not found:
        raise _Refused('plan: no-files')
    files = []
    for path, raw in sorted(found, key=lambda item: item[0].encode('utf-8')):
        ticks = path == TASKS_FILE
        files.append((path, normalise_ticks(raw) if ticks else raw, ticks))
    return files


def _plan_v1(ticket, sources, show=True):
    if not isinstance(sources, PlanSources):
        raise _Refused('plan-v1 needs PlanSources')
    files = _plan_files(sources, show)
    with _root(sources.ticket_dir, sources.owner_uid,
               'ticket directory') as dirfd:
        notes, reason = _read_once(dirfd, NOTES_FILE, where=NOTES_FILE)
    if notes is None and reason != wf.ABSENT:
        raise _Refused(f'{NOTES_FILE}: {reason}')
    blobs, parts, record_files, record_notes = {}, [], [], []
    for path, data, normalised in files:
        digest = _sha(data)
        blobs[digest] = data
        record_files.append({'path': path, 'size': len(data),
                             'sha256': digest, 'normalised': normalised})
        parts.append((f'plan file {path!r}', data))
    if notes is None:
        # The file is not there. That is not an empty file.
        record_notes.append({'section': '', 'missing': True})
        parts.append((NOTES_FILE, None))
    else:
        found = split_sections(notes)
        if not found.ok:
            raise _Refused(f'{NOTES_FILE}: {found.error}')
        for index, (name, data) in enumerate(
                [('', found.preamble)] + found.sections):
            if name in NOTES_EXCLUDED:
                # The text is not approved content. Where the section
                # is and what its heading line is are: `index` counts
                # the `## ` sections from 1.
                heading = data.split(b'\n', 1)[0]
                digest = _sha(heading)
                blobs[digest] = heading
                record_notes.append({'section': name, 'excluded': True,
                                     'index': index,
                                     'heading_sha256': digest})
                parts.append((f'{NOTES_FILE} section {name!r} at place '
                              f'{index}, text left out, heading line',
                              heading))
                continue
            digest = _sha(data)
            blobs[digest] = data
            record_notes.append({'section': name, 'sha256': digest})
            parts.append((f'{NOTES_FILE} section {name!r}' if name
                          else f'{NOTES_FILE} before the first section',
                          data))
    content = {'files': record_files, 'notes': record_notes,
               'ticket_body': None}
    return content, blobs, parts


def _notes_of(sources):
    with _root(sources.ticket_dir, sources.owner_uid,
               'ticket directory') as dirfd:
        return _need(dirfd, NOTES_FILE, NOTES_FILE)


def _risk_v1(ticket, sources):
    if not isinstance(sources, NotesSource):
        raise _Refused('risk-v1 needs NotesSource')
    text, error = risk_text(_notes_of(sources))
    if text is None:
        raise _Refused(f'{NOTES_FILE}: {error}')
    digest = _sha(text)
    return {'risk': digest}, {digest: text}, [('regression risk', text)]


def _question_v1(ticket, sources):
    if not isinstance(sources, QuestionSource):
        raise _Refused('question-v1 needs QuestionSource')
    if not isinstance(sources.question, str) or not _HEX64.match(
            sources.question):
        raise _Refused('question: not a sha256')
    if sources.text is not None or sources.section is not None:
        if not (isinstance(sources.text, bytes)
                and isinstance(sources.section, bytes)):
            raise _Refused('question: text and section go together')
        if _sha(sources.text) != sources.question:
            raise _Refused('question: not the hash of its text')
        return _question_parts(sources.question, sources.text,
                               sources.section)
    found = split_sections(_notes_of(sources))
    if not found.ok:
        raise _Refused(f'{NOTES_FILE}: {found.error}')
    section = dict(found.sections).get(QUESTIONS_HEADING)
    if section is None:
        raise _Refused(f'{NOTES_FILE}: no-section')
    lines = [line for digest, line in open_questions(section)
             if digest == sources.question]
    if len(lines) != 1:
        raise _Refused('question: ' + ('not-found' if not lines
                                       else 'ambiguous'))
    return _question_parts(sources.question, lines[0], section)


def _question_parts(question, text, section):
    digest = _sha(section)
    content = {'question': question, 'section_sha256': digest}
    blobs = {question: text, digest: section}
    return content, blobs, [('question', text),
                            (f'{NOTES_FILE} section {QUESTIONS_HEADING!r}',
                             section)]


_FRONT = re.compile(rb'\A---\n(.*?\n)?---\n', re.DOTALL)
_FRONT_ID = re.compile(rb'^id:[ \t]*(\S+)[ \t]*$', re.MULTILINE)


def _adr_v1(ticket, sources):
    if not isinstance(sources, AdrSource):
        raise _Refused('adr-v1 needs AdrSource')
    if not isinstance(sources.adr, str) or not _ADR_ID.match(sources.adr):
        raise _Refused('adr: not a record id')
    with _root(sources.directory, sources.owner_uid,
               'ADR directory') as dirfd:
        data = _need(dirfd, sources.name, 'ADR file')
    front = _FRONT.match(data)
    ids = _FRONT_ID.findall(front.group(1) or b'') if front else []
    if ids != [sources.adr.encode('ascii')]:
        raise _Refused('adr: the file does not carry this record id')
    digest = _sha(data)
    return ({'adr': sources.adr, 'sha256': digest}, {digest: data},
            [(f'ADR {sources.adr}', data)])


_FILE_SCHEMES = {
    'plan-v1': _plan_v1,
    'risk-v1': _risk_v1,
    'question-v1': _question_v1,
    'adr-v1': _adr_v1,
}


# ── Schemes whose content is a fact from outside ────────────────────────────

def _is_text(value):
    return isinstance(value, str) and bool(_TEXT.match(value))


_FACT_CHECKS = {
    'repo': _is_text,
    'base_ref': _is_text,
    'branch': _is_text,
    'position': _is_text,
    'epic': lambda v: isinstance(v, str) and bool(
        re.match(lf.PATTERNS['ticket'], v)),
    'number': lambda v: (isinstance(v, int) and not isinstance(v, bool)
                         and 0 < v <= lf.INT_LIMIT),
    'head_sha': lambda v: isinstance(v, str) and bool(_HEX_SHA.match(v)),
    'directive_sha256': lambda v: isinstance(v, str) and bool(
        _HEX64.match(v)),
    'plan_id': lambda v: v is None or (
        isinstance(v, str) and bool(re.match(lf.PATTERNS['text'], v))),
}


def _outside(ticket, type_, scheme, sources, fetch):
    fields = OUTSIDE_SCHEMES[scheme]
    if sources is not None:
        # There is no way to hand the facts in. Fail closed.
        raise _Refused(f'{scheme}: facts come from fetch only')
    if not callable(fetch):
        raise _Refused(f'{scheme}: no fetch function')
    try:
        facts = fetch(ticket, type_, scheme)
    except Exception as exc:  # noqa: BLE001 - a failed fetch is a refusal
        raise _Refused(f'{scheme}: fetch failed ({type(exc).__name__})')
    if not isinstance(facts, dict) or set(facts) != set(fields):
        raise _Refused(f'{scheme}: fetch must give exactly '
                       + ', '.join(fields))
    for name in fields:
        check = _FACT_CHECKS.get(name)
        if name == 'ticket':
            good = facts[name] == ticket
        else:
            good = check(facts[name])
        if not good:
            raise _Refused(f'{scheme}: bad value for {name}')
    content = {name: facts[name] for name in fields}
    text = lf.canonical(content) + b'\n'
    return content, {}, [(f'{type_} ({scheme})', text)]


# ── compute ─────────────────────────────────────────────────────────────────

def compute(ticket, type_, scheme, sources=None, fetch=None, display=True):
    """The content id of one decision type for one ticket. See the
    module text. `display=False` builds no display text and skips its
    limit. Never raises."""
    try:
        return _compute(ticket, type_, scheme, sources, fetch,
                        display is not False)
    except _Refused as refusal:
        return _refuse(refusal.code, refusal.detail, ticket, type_, scheme)
    except lf.FormatError as exc:
        return _refuse(CONTENT_UNREADABLE, f'not a content record: '
                       f'{exc.code}', ticket, type_, scheme)
    except Exception as exc:  # noqa: BLE001 - never "no answer"
        return _refuse(CONTENT_UNREADABLE,
                       f'unexpected {type(exc).__name__}', ticket, type_,
                       scheme)


def _compute(ticket, type_, scheme, sources, fetch, show=True):
    if not isinstance(type_, str) or TYPE_SCHEMES.get(type_) != scheme:
        raise _Refused('this type does not have this scheme')
    if scheme in OUTSIDE_SCHEMES:
        content, blobs, parts = _outside(ticket, type_, scheme, sources,
                                         fetch)
    else:
        if fetch is not None:
            raise _Refused(f'{scheme}: takes no fetch function')
        reader = _FILE_SCHEMES[scheme]
        if reader is _plan_v1:
            # Without a display the walk is bound by memory, not by the
            # display limit (control-recorded-facts F9).
            content, blobs, parts = _plan_v1(ticket, sources, show)
        else:
            content, blobs, parts = reader(ticket, sources)
    identity = lf.content_id(ticket, type_, scheme, content)
    if not show:
        return Computed(True, OK, '', ticket, type_, scheme, identity,
                        content, dict(blobs), None, None)
    display = _display(parts)
    if len(display) > DISPLAY_LIMIT:
        raise _Refused(scheme, CONTENT_TOO_LARGE_TO_SHOW)
    snapshot = {'sha256': _sha(display), 'size': len(display)}
    blobs = dict(blobs)
    blobs[snapshot['sha256']] = display
    return Computed(True, OK, '', ticket, type_, scheme, identity, content,
                    blobs, display, snapshot)


# ── Stored copies ───────────────────────────────────────────────────────────

_DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


def _same_blob(dirfd, name, data):
    """True when the file `name` holds exactly `data`; False when it
    holds something else or cannot be read; None when it is absent."""
    found, reason = _read_once(dirfd, name, max(len(data), 1))
    if found is None:
        return None if reason == wf.ABSENT else False
    return found == data


def _write_blob(dirfd, name, data):
    temporary = f'.tmp.{os.getpid()}.{secrets.token_hex(8)}'
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                 | os.O_NOFOLLOW | os.O_CLOEXEC, BLOB_MODE, dir_fd=dirfd)
    try:
        try:
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view):]
            os.fsync(fd)
        finally:
            os.close(fd)
        try:
            os.link(temporary, name, src_dir_fd=dirfd, dst_dir_fd=dirfd,
                    follow_symlinks=False)
        except FileExistsError:
            return _same_blob(dirfd, name, data) is True
        return True
    finally:
        try:
            os.unlink(temporary, dir_fd=dirfd)
        except OSError:
            pass


def store_blobs(root, blobs):
    """Write each stored copy to `<root>/blobs/<sha256>` (mode 0440),
    before the request record that names it. Returns a `Stored`.

    A copy is written once: a file of that name with the same bytes is
    left as it is. A file of that name with other bytes is
    `BLOB_MISMATCH` and nothing replaces it. Any other failure is
    `BLOB_WRITE_FAILED`. The files and the directory are synced. Never
    raises.
    """
    try:
        for digest, data in blobs.items():
            if (not isinstance(digest, str) or not _HEX64.match(digest)
                    or not isinstance(data, bytes) or _sha(data) != digest):
                return Stored(False, BLOB_WRITE_FAILED,
                              'a copy whose name is not its sha256')
        rootfd = os.open(os.fspath(root), _DIR_FLAGS)
    except (OSError, TypeError, ValueError) as exc:
        return Stored(False, BLOB_WRITE_FAILED,
                      f'ledger directory: {type(exc).__name__}')
    try:
        child = wf.open_child(rootfd, BLOBS_DIR, create=True, mode=0o750)
        if not child.ok:
            return Stored(False, BLOB_WRITE_FAILED,
                          f'{BLOBS_DIR}: {child.reason}')
        dirfd = child.data
        try:
            for digest in sorted(blobs):
                same = _same_blob(dirfd, digest, blobs[digest])
                if same is None:
                    same = _write_blob(dirfd, digest, blobs[digest])
                if not same:
                    return Stored(False, BLOB_MISMATCH,
                                  f'{BLOBS_DIR}/{digest} holds other bytes')
            os.fsync(dirfd)
            os.fsync(rootfd)
        finally:
            os.close(dirfd)
    except OSError as exc:
        return Stored(False, BLOB_WRITE_FAILED,
                      exc.strerror or type(exc).__name__)
    finally:
        os.close(rootfd)
    return Stored(True, OK, '')


def read_blob(root, digest):
    """The stored copy named `digest`, hashed again as it is read, or
    None when it is absent, unreadable or does not hash to its name."""
    if not isinstance(digest, str) or not _HEX64.match(digest):
        return None
    try:
        rootfd = os.open(os.fspath(root), _DIR_FLAGS)
    except (OSError, TypeError, ValueError):
        return None
    try:
        child = wf.open_child(rootfd, BLOBS_DIR)
        if not child.ok:
            return None
        try:
            data, _ = _read_once(child.data, digest)
        finally:
            os.close(child.data)
    finally:
        os.close(rootfd)
    return data if data is not None and _sha(data) == digest else None
