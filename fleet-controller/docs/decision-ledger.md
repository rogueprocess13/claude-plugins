# Decision ledger

An append-only file of approval requests and decisions. Each record
carries the hash of the record before it, so a changed, removed,
reordered or cut-off record is found and named.

## What it is today, and what it is not

- **A library and two read-only commands.** `fleetd/ledger_format.py`
  (the record format), `fleetd/ledger.py` (append, open, read, `verify`,
  `show`), `fleetd/content_id.py` (what a decision is bound to, and the
  stored copies) and `fleetd/decisions.py` (the request, decision and
  void rules).
- **Nothing in production writes or reads a ledger yet.** No fleetd code
  path, gate, router step, merge rule or dispatch decision calls these
  modules. Since fleet-controller 0.104.0 (control-recorded-facts slice
  1) the setting `FLEET_CONTROL_FACTS` exists (see "The setting
  `FLEET_CONTROL_FACTS`" below), and only four modules may import a
  ledger module: `fleetd/facts.py` and `fleetd/control_hold.py` (later
  slices), `fleetd/terminal_decision.py` and `fleetd/supervisor.py` (on a
  flag-on path only). A test fails when another module imports one, and
  a second test runs fleetd's entry modules with the flag off and fails
  when a ledger module is loaded.
- **Not a security boundary.** fleetd and its workers are one Linux user.
  Any process of that user can rewrite the ledger and its head file and
  compute the chain again. Every record says so: `assurance:
  cooperative`. Today the chain guards against accidents and careless
  edits, nothing more.
- **Two levels** (0.133.0). fleetd writes `enforced` only with a trusted
  deployment file that says `managed` (`enforce.record_level`); every
  other record is `cooperative`. The level comes from the file, not from
  the self-check. Since 0.134.0 a managed fleetd writes the spawn record
  before the fork (`docs/control-recorded-facts.md`, "Enforcement"), and
  since 0.139.0 it starts workers when its self-check passes.
  The two never mix: when a managed fleetd finds a ledger whose genesis,
  or any decision or policy record, is not `enforced`, it appends nothing
  to it (`LEDGER_NOT_ENFORCED`). Any other fleetd's recorder appends
  nothing to a ledger that began as `enforced`: `LEDGER_IS_ENFORCED`, or
  `DEPLOYMENT_NOT_TRUSTED` when the deployment file is there and cannot be
  trusted. With such a file no new ledger is begun either, and merges
  wait instead of following today's inputs. `GET /health` and the
  dashboard show the refusal as a fault, and one notice names it: what
  fleetd notes meanwhile is in memory only and lost at its next restart.
  (`terminal_decision.py` writes `cooperative` records in every deployment
  until it refuses a managed one.)
- **No operator list.** `record_decision` takes the caller's `authorise`
  function. Since 0.139.0 the decision interface of a managed deployment
  (`docs/decision-interface.md`, `fleetd/decision_http.py`) calls it: one
  operator `dashboard` for everybody, channel `dashboard`. A decision of the
  channel `terminal` does not count there.
- **Not yet built:** operator identity, the fetch
  functions for facts from outside (a pull request's head, an epic
  branch), an outside anchor, repair of a fault, roll-over to a second
  file (later phases).

## Files

The caller names a directory, the root. The flag's callers (later
slices) use `control_state.path('ledger', state_dir)`: `<control
root>/control-ledger`, with the head `control-ledger.head.json` beside
it, and the stored copies in `control-ledger/blobs/`. It is in fleetd's
control directory (`FLEET_CONTROL_STATE_DIR`, else the state directory),
so the Phase 8 migration of the state directory moves the ledger with
it; the ledger is not one of the files that show a deployment in use
(`_IN_USE_PATTERNS` is unchanged). The facts directory is
`control_state.path('facts', …)` (`ticket-facts/`).

| Path | Content |
|---|---|
| `<root>/decisions-000001.jsonl` | One record per line |
| `<root>/.lock` | The writer's lock |
| `<root>/blobs/<sha256>` | Stored copies of the bytes a request is about (see "Stored copies") |
| `<root>.head.json` | Beside the directory: the head's version, the ledger id, the last `seq`, the last hash |

- The root's parent directory must exist. The writer makes the root
  (mode 0750) and nothing above it. A root that is a link or not a
  directory is refused (`LEDGER_ROOT_REFUSED`), and a refused writer
  makes nothing: no directory, no lock file, no head.
- Links in the parent path are resolved once. The root itself, the
  ledger files, the lock and the head are never opened through a link.
- A reader lists `decisions-NNNNNN.jsonl` in name order and reads them as
  one chain. Only file 1 is written today.
- **File numbers.** The first file is `000001` and the numbers go up by
  one with no gap. A first file with another number, or a gap, is the
  fault `SEGMENT_INVALID`. A root that holds only a higher-numbered file
  is refused at open: the writer writes no genesis record into it.
- A file that is not the last ends with a newline. Bytes after its last
  newline are the fault `TORN_TAIL`.
- **Segment rule.** Every file after the first starts with a `segment`
  record that names that file and the file before it, and chains from
  the last record of the file before. A second file without it, an empty
  second file, or a `segment` record anywhere else is the fault
  `SEGMENT_INVALID`. The writer writes no `segment` record yet, and it
  appends to no file that fails the rule.

## Record format, version 1 (frozen)

The format is fixed for every record kind, also the kinds no code writes
yet. Two tests hold it:

- `fleetd/tests/fixtures/ledger/v1-examples.jsonl` holds at least one
  record of each kind. A test fails when the module's output for it
  changes by one byte.
- The `Pinned` tests hold every field table, every pattern, every list
  and the hash prefixes as literals. A looser pattern or one more
  allowed value fails there, even when every example still passes.

A change to the format is a new version, never an edit.

**Canonical bytes.** `json.dumps(value, sort_keys=True, separators=(',',
':'), ensure_ascii=True)`, as ASCII. Values are strings, integers within
±2^53, booleans, null, lists and objects. No float. A line is the
canonical bytes of one record plus a newline, at most 1 MiB.

**The reader refuses** (`NOT_CANONICAL`): a duplicate key, a float form,
`NaN` and `Infinity`, an integer outside the range, a string with a lone
surrogate, a byte outside ASCII, and any line whose bytes are not the
canonical bytes of what it parses to (key order, spaces, another escape
of the same character, `-0`).

**Hashes.** SHA-256, 64 lower-case hex, never shortened.

- Record hash: over `ledger-record-v1`, a zero byte, and the canonical
  bytes of the record without its `hash` field.
- Content id: over `content-id-v1`, a zero byte, and the canonical bytes
  of `{ticket, type, scheme, content}`. The ticket and the type are
  inside, so two tickets with the same plan bytes have two ids.

**Envelope**, in every record:

| Field | Meaning |
|---|---|
| `v` | `1` |
| `seq` | From 0, plus one per record, across files |
| `kind` | See below |
| `ts` | `YYYY-MM-DDTHH:MM:SSZ`, UTC |
| `ledger` | 32 hex: the id from the genesis record |
| `assurance` | `cooperative` or `enforced` |
| `prev` | The hash of the record before; 64 zeros in the genesis record |
| `hash` | The record hash |
| `ext` | Optional object. Hashed with the record; its content is not checked |

**`ext` keys of the writer.** Every `ext` key that starts with `_`
belongs to the writer. Today there is one, `_clock_back`. The writer
refuses an append whose `ext` has such a key (`EXT_KEY_RESERVED`, no
record). A reader accepts any `ext`, so a later writer can add a key of
its own without a new version.

**Kinds.** Every field in a kind's list is required; "or null" fields
may hold null but may not be left out.

| Kind | Fields | Written |
|---|---|---|
| `genesis` | `format`, `created_by` (`{component, version}`) | now |
| `request` | `request`, `ticket`, `type`, `scheme`, `content_id`, `content`, `question`, `options`, `snapshot` (`{sha256, size}`) or null, `expires` or null, `generation` or null, `plan_id` or null, `position` or null, `supersedes` or null | now (by tests; the rules are the next change) |
| `decision` | `request`, `ticket`, `type`, `scheme`, `content_id`, `answer`, `operator` (`{id, team or null}`), `channel`, `client_ref` or null, `snapshot_sha256` or null | as above |
| `void` | `request`, `reason` | as above |
| `policy` | `ticket`, `type`, `scheme`, `content_id`, `content`, `answer`, `rule`, `generation` or null, `position` or null | later |
| `revoke` | `decision_seq`, `reason`, `operator` or null, `channel` | later |
| `repair` | `fault`, `action`, `torn_sha256` or null, `torn_size` or null, `operator` or null | later |
| `segment` | `file`, `prev_file` | with roll-over |
| `seal` | `reason`, `anchor` (`{seq, hash}`), `next_assurance` | later |
| `assurance-change` | `from`, `to`, `reason` | later |
| `audit-digest` | `count`, `last_hash`, `codes` | later |
| `note` | `topic` | later |

**A reader tells the kinds apart by `kind`, and by nothing else.**

- A decision a person made is the `decision` kind. A decision by policy
  is the `policy` kind. A `decision` record with the channel `policy` is
  refused (`BAD_FIELD`), so no reader has to look at the channel to know
  whether a person decided.
- A `revoke` by a person has an operator. A `revoke` by control or by
  policy has `operator: null` and the channel `policy`. Null with another
  channel, or an operator with the channel `policy`, is refused.
- A request may have no expiry and no snapshot, and a decision no
  snapshot hash. Whether a decision type needs them is a rule of the
  rule layer, not of the format. A decision's `request` is never null.
- A request's and a policy record's `content_id` must be the content id
  of that record's own `ticket`, `type`, `scheme` and `content`. The
  reader computes it again (`CONTENT_ID_MISMATCH`). A `decision` record
  has no `content`; the rule layer of the next change ties it to its
  request.

**The `note` kind.** One generic kind for a fact a later phase wants in
the chain and that needs no kind of its own: a spawn binding, a posted
anchor, a transition. `topic` is a lower-case word; what the note says
is in `ext`. A reader passes over a topic it does not know. So a later
phase adds a fact without a new format version.

**Rules that keep version 1 open for later phases.**

- A top-level field outside the kind's list is refused (`UNKNOWN_FIELD`).
  A later phase that needs more data puts it in `ext`, or writes a
  `note`.
- An unknown `kind` is `UNKNOWN_KIND`. A missing field or a wrong value
  is `BAD_FIELD`.
- An unknown `v` is `UNKNOWN_VERSION`: the ledger is a fault and is never
  written by this code.
- `type`, `channel` and a void's `reason` are checked as lower-case
  words (a letter, then letters, digits and `-`, at most 64), **not
  against a list**. A word a later release adds does not fault a ledger
  that an older reader opens.

**Two layers.** The format layer is `ledger_format.py`: shapes only. The
rule layer (the next change) holds a writer to the known words below and
to the request and decision rules.

Known words today:

- `type`: `plan-approval`, `regression-risk-ack`, `open-question-answer`,
  `adr-acceptance`, `merge`, `epic-acceptance-start`,
  `epic-acceptance-pass`, `directive-change`, `reject`, `cancel`.
- `channel`: `slack`, `dashboard`, `terminal`, `policy`.
- `void` reasons: `superseded`, `expired`, `cancelled`,
  `generation-superseded`, `restored`.

Other value forms:

- An answer is lower-case letters, digits and `-`, at most 32 characters;
  a request has 1 to 16 different answers.
- An operator id and team are opaque ASCII strings (printable, no
  space) of at most 255 characters. The team may be null. "Never a
  display name or an email address" is a convention for writers. **The
  format does not enforce it**: an email address has the allowed form.
- `assurance` is the one closed list: `cooperative`, `enforced`.

**Decisions taken at the freeze.** These are part of version 1; changing
one is a new version.

- `assurance` is a closed list of two values. A reader of version 1
  refuses a record with any other value (it fails closed).
- The content id is always the hash of the content that is in the same
  record. The content is inline and within the size limit of one record;
  there is no id of content kept elsewhere.
- There is no `repair` after a fault in the middle of the chain. The way
  on is a new ledger whose genesis record names the old one in `ext`.
  The `repair` kind is for a torn tail.
- `seal` and `assurance-change` have no operator field. When a person
  made one, the operator goes in `ext`.
- Keys are ordered by code point (what `sort_keys` does), not by any
  locale.

**Head file.** The canonical bytes of `{"v", "ledger", "seq", "hash"}`
and nothing else, not even a newline. `v` is the head's own version, 1.
A head with another version, or with none, is the fault
`HEAD_UNKNOWN_VERSION` and is not written.

## Writing

- One writer at a time: a lock inside the process, then a non-blocking
  file lock on `.lock`, tried for at most 500 ms. After that the append
  answers `LEDGER_BUSY`. That is not a fault; the caller tries later. An
  append never waits without a bound.
- A lock file that cannot be opened (a link, a directory, a FIFO, no
  permission) is the fault `LEDGER_LOCK_UNUSABLE`, never `LEDGER_BUSY`.
- One `write` call for the record, a sync of the file, and a sync of the
  directory for the first record of a file.
- Then the head: a temporary file, a sync, a rename, a sync of the
  directory.
- **Before the rename, a failure leaves no record.** A write that fails
  (no space, a short write, a failed sync, a head that cannot be
  written) is cut back to the size before, and the append answers
  `LEDGER_WRITE_FAILED` with no record. The next append can succeed, so
  a disk with space again needs no person.
- **One failure answer does not mean "no record":
  `LEDGER_OUTCOME_UNKNOWN`.** The head could not be written and the
  record could not be cut back either (two failures in a row). The
  record is in the file and the head does not name it yet. The next use
  of the ledger moves the head forward and so adopts the record. A
  caller that gets this code reads the ledger again before it tries
  again; a blind retry can write the same decision twice. The writer
  logs `ledger-outcome-unknown seq=…`. For the very first record no head
  was ever written; the next open heals it (see "States at open").
- An error from `close` changes nothing. By then the bytes are synced
  (or only read), so the record stands and the writer goes on to the
  head. No `close` error comes out of `Ledger()` or `append()`.
- **After the rename, the record stands.** When only the last directory
  sync fails, the append answers `LEDGER_WRITTEN_UNSYNCED` with the
  record: the file and the head agree, but a power cut in that moment
  could lose the record. It is never cut back. `Result.ok` is true for a
  written and synced record, `Result.written` for a record that is in
  the ledger.
- The first record follows the same two rules. A failure before the
  first head leaves an empty file, which the next open treats as a first
  open. It does not leave a genesis record without a head.
- A record written while the clock is behind the last record's time gets
  `ext._clock_back: true`; `verify` prints a warning for it.
- A caller's `ext` key that starts with `_` is refused
  (`EXT_KEY_RESERVED`), see "`ext` keys of the writer".

## Reading

- A reader takes no lock and writes nothing.
- **It reads the head first and the files after it.** A ledger only
  grows. So the files hold at least the records the head names, whatever
  a writer appends in between, and a reader never reports a healthy
  ledger as behind its head.
- A reader uses the records up to the head and ignores what follows.
- The files are read in pieces of 256 KiB. One line is at most 1 MiB; a
  longer run of bytes with no newline is `RECORD_TOO_LARGE`, and the
  rest of the file is not read. `verify` keeps no record in memory;
  `show` keeps the records up to the head.
- A reader that finds records and no head file looks again for up to 200
  ms before it says `HEAD_MISSING`. The first record of a new ledger is
  in the file a moment before its head.

## States at open

| The ledger against its head | State |
|---|---|
| Same `seq` and hash | Open |
| The ledger is ahead, and the chain from the head forward verifies | The head write was lost. The writer moves the head forward, logs `ledger-head-advanced`, and opens |
| The ledger is behind the head | Fault `LEDGER_BEHIND_HEAD` (cut off, or an older copy restored) |
| The record at the head's `seq` has another hash | Fault `HEAD_MISMATCH` |
| The head names another ledger id | Fault `LEDGER_ID_MISMATCH` |
| A record that is changed, missing or out of order | Fault with the code `verify` prints |
| Bytes after the last newline, or a last line that is not JSON | Fault `TORN_TAIL` |
| Exactly one whole, valid genesis record in file 1, and no head file (the writer died between the first record and the first head) | Healed by the writer since 0.104.0: it writes the head for that genesis, logs `ledger-head-healed one genesis record and no head`, and opens. A reader still reports `HEAD_MISSING` and writes nothing |
| Any other records, and no head file | Fault `HEAD_MISSING` (two or more records, a torn genesis, bytes after it, a first record that is not a genesis) |
| A head file that is not in its one form, or is not a regular file | Fault `HEAD_INVALID` |
| A head file of another version | Fault `HEAD_UNKNOWN_VERSION` |
| A record with an unknown `v` | Fault `UNKNOWN_VERSION` |
| A file after the first that breaks the segment rule | Fault `SEGMENT_INVALID` |
| File numbers that do not start at `000001` or have a gap; a new root that holds only a higher-numbered file | Fault `SEGMENT_INVALID`; nothing is written |
| A file that is not the last ends without a newline | Fault `TORN_TAIL` |
| A ledger file that is a link, a FIFO or another non-regular file | Fault `LEDGER_UNREADABLE` |
| After `LEDGER_OUTCOME_UNKNOWN`: a whole record after the head | The same as "the ledger is ahead": the head is moved forward and the record is adopted |
| A root that is a link, not a directory, or has no parent | Fault `LEDGER_ROOT_REFUSED` (writer only) |
| A lock file that cannot be opened | Fault `LEDGER_LOCK_UNUSABLE` (writer and `verify`) |

Moving the head forward is safe: more records cannot hide a change. The
head exists to show a cut-off tail, and that stays a fault. Healing a
lone genesis is safe for the same reason: there is no tail to hide, and
no decision was ever acknowledged.

**Re-open of a passing fault** (0.104.0). `LEDGER_ROOT_REFUSED`,
`LEDGER_LOCK_UNUSABLE` and `LEDGER_UNREADABLE` can pass by themselves (a
directory made, a permission put back). The writer sets `reopen_at` when
it records one: 30 seconds after the fault, doubled at each failed try,
at most 900 seconds. `Ledger.reopen()` answers `LEDGER_REOPEN_WAIT`
before that time and tries again after it (`OK` and the log line
`ledger-reopened after <code>` on success, `LEDGER_UNAVAILABLE` and the
next wait on failure). A chain fault (`HEAD_MISSING`, `HEAD_MISMATCH`,
`TORN_TAIL`, ...) is never re-opened: `reopen()` answers
`LEDGER_UNAVAILABLE` and a person decides. The clock is
`Ledger(…, monotonic=)` (default `time.monotonic`).

A faulted ledger refuses every append with `LEDGER_UNAVAILABLE` and the
fault's code. A fault stays for the life of the writer object. **Nothing
repairs a fault yet.** Nothing depends on the ledger either, so a fault
stops no ticket.

## Commands

Run from the `fleet-controller` directory. Both open files read-only,
take no lock and write nothing, not even the head.

```
python3 -m fleetd.ledger verify --root DIR
python3 -m fleetd.ledger show --root DIR --ticket T --type TYPE --scheme S --content-id ID
```

- `verify` checks every record's form, fields, hash, `prev`, `seq` and
  ledger id, the segment rule, the head, and that a writer could open
  the lock file. Exit 0: clean; it prints `OK ledger=… records=…
  head_seq=…`, a `NOTE ahead-of-head` line when whole records follow the
  head, and a `WARN clock-back` line per marked record. Exit 3: one
  line, `FAULT <code> file=… line=… seq=… <detail>`. Exit 2: usage.
- `verify` also checks the stored copies. Every name a `request` or
  `policy` record lists in `ext.blobs` must be a regular file under
  `blobs/` that hashes to its name: `BLOB_MISSING` (absent, a link, not
  a regular file) or `BLOB_MISMATCH`, exit 3, with the `seq` of the first
  record that names the copy. A file under `blobs/` that no record names
  is `WARN blob-unused` (a writer that stopped between the copy and the
  record leaves one); at most 20 are listed. An `ext.blobs` that is not a
  list of sha256 names is `WARN blob-list-malformed`. `show` does not
  read the copies.
- `show` prints the latest `decision` or `policy` record for exactly that
  ticket, type, scheme and content id that no `revoke` record names, as
  one JSON line, exit 0. It does not say that the record stands: the
  rules of `find_decision` (a policy record is not a person's decision, a
  later "no" for any content, a decision that does not agree with its
  request) are not applied. Exit 1: no such record. Exit 3: the
  ledger does not verify up to its head; the fault goes to stderr and no
  decision is printed. `show` uses the records up to the head and
  ignores what follows. So damage after the head's record (a torn
  tail, a broken record) does not change `show`'s exit code: it answers
  0 or 1 as usual, while `verify` exits 3 for the same ledger.
- **Exit 1 means "no such record" and nothing else.** An error nobody
  expected is exit 3 with one stderr line that names the error's type,
  never a traceback and never exit 1.
- Both print one stderr line for a cooperative ledger: "cooperative
  ledger: any process of this user can rewrite it. It guards against
  accidents only."

`verify` codes: `NOT_CANONICAL`, `RECORD_TOO_LARGE`, `UNKNOWN_VERSION`,
`UNKNOWN_KIND`, `UNKNOWN_FIELD`, `BAD_FIELD`, `CONTENT_ID_MISMATCH`,
`HASH_MISMATCH`, `LEDGER_ID_MISMATCH`, `SEQ_GAP`, `PREV_MISMATCH`,
`SEGMENT_INVALID`, `LEDGER_UNREADABLE` (a ledger file or directory that
is a link or not a regular file, or an unexpected error),
`LEDGER_LOCK_UNUSABLE`, `NO_LEDGER`, `BLOB_MISSING`, `BLOB_MISMATCH`,
and the states above.

**During appends.** `verify` reads to the end of the file, so in the same
moment as an append it can report `TORN_TAIL` for a record that is half
written. Run it again. It never reports `LEDGER_BEHIND_HEAD` for a
healthy ledger. `show` and `open_reader` stop at the head and report no
fault during appends.

## Content ids (`fleetd/content_id.py`)

A decision names a content id: `sha256` over the ticket, the type, the
scheme and a content record (`ledger_format.content_id`). This module
builds the content record. `compute(ticket, type, scheme, sources,
fetch)` returns a `Computed` and never raises.

| Type | Scheme | Content record | Read from |
|---|---|---|---|
| `plan-approval` | `plan-v1` | `{files: [{path, size, sha256, normalised}], notes: [{section, sha256}` or `{section, excluded: true, index, heading_sha256}], ticket_body: null}` | the plan files and `notes.md` |
| `regression-risk-ack` | `risk-v1` | `{risk: sha256}` | the exact bytes of the Regression Risk section of `notes.md` |
| `open-question-answer` | `question-v1` | `{question: sha256, section_sha256}` | one bullet of `## Open Questions` in `notes.md` |
| `adr-acceptance` | `adr-v1` | `{adr, sha256}` | one ADR file |
| `merge` | `merge-v1` | `{repo, number, base_ref, head_sha}` | `fetch` |
| `epic-acceptance-start`, `epic-acceptance-pass` | `epic-v1` | `{epic, branch, head_sha}` | `fetch` |
| `directive-change` | `directive-v1` | `{epic, directive_sha256}` | `fetch` |
| `reject`, `cancel` | `position-v1` | `{ticket, position, plan_id}` | `fetch` |
| `phase-spawn` (policy records only) | `position-v1` | `{ticket, position, plan_id}` | `fetch` |

`position-v1` is final since 0.104.0: `position` is the step as the
store records it (`STEP_5#<i>` for a sequence step), `plan_id` the
`plan-v1` content id of the approved plan or `null`. `phase-spawn` is a
type of the rule layer only (`decisions.TYPES`, `POLICY_ONLY_TYPES`); the
frozen format's `TYPES` is unchanged, and no person is ever asked about
it (`create_request` refuses it with `TYPE_UNKNOWN`).

**`display=False`** (0.104.0). `compute(…, display=False)` gives the
same content id and content record and no display text: no snapshot, no
display copy stored, and no `CONTENT_TOO_LARGE_TO_SHOW`. For policy
records, which no person is shown; a plan over 256 KiB still gets an id.

**One read.** Each file is opened once through `worker_file`'s hardened
open (no link followed, a regular file only, never blocks). The bytes of
that one read give the hash in the content record, the stored copy and
the text an operator is shown. No second read happens, so the three
cannot disagree with each other.

A change during the read is found on a best-effort basis: the size and
the modification time are compared before and after. A writer that
keeps both is not seen; the id is then the id of the bytes that were
read, and the copy and the display are those same bytes.

A file with a second hard link is read. Its other name may be outside
the plan directory, and nothing here can tell. The behaviour is that of
`worker_file.read_one_shot`: one stderr line per file (`fleetd:
warning: <file> has a second hard link; the read goes on`) and the read
goes on.

**Refusals.** `CONTENT_UNREADABLE`: a symbolic link, a FIFO, a socket, a
file over 1 MiB, a file whose size or modification time changes during
the read, a plan with no file, more than 512 files or 8 directory
levels, a file name that is not UTF-8 or holds a control character
(C0, C1), a soft hyphen, or a bidirectional or zero-width mark of this
fixed list: U+034F, U+061C, U+180E, U+200B to U+200F, U+2028 to U+202E,
U+2060 to U+206F, U+FE00 to U+FE0F, U+FEFF, U+FFF9 to U+FFFB, U+E0000
to U+E007F, U+E0100 to U+E01EF
(`bad-name`; the pipeline creates no such name), a `## ` heading twice,
inside a code fence, or with a name that is empty, not UTF-8 or holds a
control character in `notes.md` (a CRLF line ending too, with the reason
`crlf-line-endings`), more than
one Regression Risk
section, an unknown type or scheme, wrong sources. `CONTENT_TOO_LARGE_TO_SHOW`: the display text
is over 256 KiB; no request is made for content a person cannot be shown
whole. A refusal has no id, no record and no copy.

**Limit of `bad-name`.** The list is fixed in `content_id._NAME_HIDDEN`
and is not every character with no width: it holds the combining
grapheme joiner, the variation selectors and the tag characters. A mark
with no width that is not on the list and is read: a Hangul filler
U+115F, U+1160, U+3164 or U+FFA0. Other combining and
default-ignorable characters are read too. Such a name is a different
name with its own bytes in the content id, but its label in the shown
text (Python's `repr` of the path) can look the same as another file's,
so a person can read two parts as one file name. The ledger does not
close that; showing such characters visibly is the renderer's rule
(Phases 11 and 12, below).

**Facts from outside fail closed.** The four `fetch` schemes are a table
of names and fields. `compute` has no parameter that takes the facts:
`sources` must be `None`, and without a `fetch` function of the control
side the answer is `CONTENT_UNREADABLE`. `fetch(ticket, type, scheme)`
must return exactly the fields; each value is checked (`head_sha` 40 or
64 hex characters, `number` a positive integer, `directive_sha256` 64
hex characters, `ticket` equal to the ticket asked for). The fetch
functions themselves are later phases.

### `plan-v1`

- **Plan files.** `simple-fix.md` in the ticket directory, or every file
  under the openspec change directory, hidden files included, sorted by
  the UTF-8 bytes of the whole path (`a.md` is before `a/z`). The
  control side names both directories; this module resolves nothing. A
  directory with no file in it is not in the record: adding or removing
  an empty directory does not change the id.
- **`notes.md`: every section, and the text of all but two.** The record
  lists the bytes before the first `## ` heading (section `""`) and then
  every `## ` section in file order, heading line included. So a new
  section, a removed section and a reordered section all change the id.
  A missing `notes.md` is `{section: "", missing: true}`; an empty one
  is the hash of no bytes. The two are different ids.
- **`Session Log` and `Review Notes`: the place and the heading line,
  not the text.** For a section with exactly one of these two names the
  record holds `{section, excluded: true, index, heading_sha256}`:
  `index` is its place among the `## ` sections, counted from 1, and
  `heading_sha256` is the hash of its heading line's bytes. Its text is
  not hashed, not stored and not shown. So adding, removing, moving or
  renaming such a section changes the id (also a space added at the end
  of the heading line), and a change of its text does not. The name
  must be exact: `## session log` and `## Session Log Extra` are
  ordinary sections, text included. A section starts only at a line
  that begins with `## ` (two `#`, then a space). A line with a tab
  after `##` starts none: the line and the text under it belong to the
  section before it. So `##<TAB>Session Log` is not left out, and a
  `##<TAB>` line after `## Session Log` or `## Review Notes` is part of
  that section's text, which is not hashed and not shown, although
  another Markdown reader takes it for a heading. Lines
  inside the two sections that look like headings (`### `, an indented
  `## `, a `##` with a tab, a fence, a `**Key:**` line) are not
  refused: a read of 222
  real `notes.md` files found such lines in all 203 of their two
  sections.
- **Line endings.** Lines are split at `\n` only. In a `notes.md` with
  CRLF line endings every `## ` heading name ends in a carriage return,
  which is a control character: `CONTENT_UNREADABLE`
  (`crlf-line-endings`; `heading-not-text` when the name holds another
  control character as well), for every type that reads `notes.md`
  sections. The notice of a ticket that waits with `PLAN_UNREADABLE` for
  this reason says to save the file with LF line endings.
  In a `simple-fix.md` with CRLF line endings no section has the name
  `Completion Checklist`, so the tick rule below is not applied and the
  file is hashed raw: a box ticked later changes the id. The pipeline
  writes both files with `\n`.
  **What follows from it:** the text of these two sections is never
  approved content. A program that reads `notes.md` by another rule
  than this section finder can take a line there for something else;
  see "Requirements handed to later phases".
- **Exact, with one rule for tick marks.** One appended byte changes the
  id. An `## Amendment #N` block changes it. There is no append
  allowance. The one departure: in a task-list item the tick byte is
  written as a space before hashing (`- [x]` and `- [X]` become `- [ ]`).
  The rule works on bytes, splits lines at `\n` only, counts only space
  and tab as white space, and skips code fences. It replaces one byte
  per item and adds or removes none, so it cannot carry new text. It is
  applied to:
  1. an openspec plan's top-level `tasks.md`, whole file
     (`normalise_ticks`);
  2. the `## Completion Checklist` section of `simple-fix.md`, and no
     other section (`simple_fix_checklist_exception`). **This second
     case is pending the owner's confirmation.** Changing it means a new
     scheme name (`plan-v2`), which is possible because nothing uses
     `plan-v1` in production before the enforcement phase.

  Every other file and every `notes.md` section is hashed raw, also a
  file named `Tasks.md` or a `tasks.md` in a subdirectory. A list item
  with a letter (`a. [x]`) is not a task-list item for this rule. The
  record's `normalised` says whether the rule was applied to a file.
- **A tick is never approved content.** The id is the same with a box
  ticked or not, so no approval says anything about a tick. The display
  shows the boxes the rule covers as not ticked. Nothing may read a
  tick as "done" or "chosen" on the strength of an approval.
- **Not covered:** the ticket body (`ticket_body: null` until `plan-v2`),
  and files outside the plan directory that the plan names.

### `risk-v1`, `question-v1`, `adr-v1`

- `risk-v1` is its own rule, and it is exact. The section starts at a
  heading line (two or more `#`, at most three spaces before, then a
  space or tab) that holds "regression risk" in any ASCII case, and
  ends before the next heading line of the same or a higher level, or
  at the end of the file. The id covers the heading line and every byte
  after it up to that end. Nothing is dropped, collapsed or left out:
  not white space, not a carriage return, not a blank line, not the
  status line. The reason no line is left out: the pipeline writes
  nothing into this section after it is approved
  (`regression-guard.sh write` makes the section before approval;
  `regression-ack.sh` and `approve.sh` never edit `notes.md`; a status
  line changed by hand is a `hand-edit` hold in the bash gate). No
  section, more than one heading line with the words (also one inside
  the section), or a NUL byte: `CONTENT_UNREADABLE`. It is not the text
  `regression_risk_fingerprint` hashes, and the two hashes are never
  equal.
- `question-v1`: the caller names one open question by the sha256 of its
  bullet line (`open_questions` lists them: lines of `## Open Questions`
  that start with `- [needs-human]`). The record also holds the hash of
  the whole section, so an edit to a neighbouring question changes the
  id. A question that is edited, struck out or present twice is not
  found. Since 0.133.0 the caller can give control's own copy of the line
  and the section instead (`QuestionSource` `text` and `section`, both or
  neither): then no file is read, and `CONTENT_CHANGED` cannot find that
  a file changed.
- `adr-v1`: the raw bytes of one ADR file, whose front matter must carry
  exactly one `id:` line equal to the record id asked for.

### What changes these files after an approval (evidence)

Read from the pipeline's skills and scripts before `plan-v1` was fixed.
"Changes the id" is the behaviour of `plan-v1` as built.

| Writer | What it writes | Changes the id |
|---|---|---|
| ticket-implement Step 4 | ticks boxes in `simple-fix.md` `## Completion Checklist` and in openspec `tasks.md` | No (the tick rule) |
| a person, `[human]` tasks | ticks boxes in `tasks.md` | No |
| ticket-verify Step 7c5 (`remediation-append.sh`) | appends `## Verification #N` and a remediation brief to the plan | Yes |
| ticket-implement rework | appends a `## Verification #N` gaps table to the plan | Yes |
| ticket-pr-iterate | appends `## PR Review #N` with new boxes to the plan, and ticks them on the rework | Yes (the append; in `simple-fix.md` also each tick, because these boxes are outside the checklist section) |
| ticket-gate-reconcile Step 6 (`gate-reconcile-finish.sh amend`) | appends `## Amendment #N` to the plan; strikes and appends `## Open Questions` bullets in `notes.md` | Yes |
| ticket-implement, ticket-verify, ticket-pr-iterate, `openspec-tracking-check.sh` | append `### <date>` entries at the end of `notes.md` | Only when the last section is a covered one |
| `append_correction` | appends a `<!-- CORRECTIONS -->` block at the end of `notes.md` | Only when the last section is a covered one |
| `ai-context-finalize.sh` | inserts into `## Session Log`; adds the section at the end when it is missing | No; Yes when it adds the section |
| `review-notes.sh` | replaces the `## Review Notes` section; adds it at the end at the first PR review note | No; Yes when it adds the section |
| before approval: `verify-readiness.sh`, `plan-review.sh`, `regression-guard.sh write` | `## Verification Readiness`, `## Adversarial Review`, the Regression Risk section | part of what is approved |

Three consequences, all handed to the enforcement phase:

- **The first `## Review Notes`.** The section does not exist at
  approval. `review-notes.sh` adds it in the PR review phase, and a
  section added is a changed id. A plan approval therefore does not
  cover the files after the first review note. The enforcement phase
  must create both named sections before the approval request is made,
  or check against a control-made frozen copy.

- **Appends at the end of `notes.md`.** The workspace stub ends with
  `## Session Log`, but the appraisal phases append sections after it.
  A later plain append then lands in a covered section and changes the
  id. With today's writers a `plan-v1` id survives the implement phase
  only when an uncovered section is the last one. The rule is kept exact
  and fails closed; the enforcement phase must route those appends into
  `## Session Log`, or check against a control-made frozen copy.
- **Appends to the plan.** A verification, review or amendment block
  makes the approval stale by design. Whether the pipeline then asks
  again is the enforcement phase's decision.

### Known differences from the bash binding

`plan-v1` is not `ticket-auto-pipeline/lib/plan-binding.sh`, `risk-v1`
is not `regression_risk_fingerprint`, and the ids are never compared.
`fleetd/tests/test_content_id_compare.py` runs the real bash functions
on a corpus and prints each difference. For the tick rule it fails on a
difference whose cause is not in the first column of this table. For
the risk text it only reports.

| Cause | bash | `content_id.py` |
|---|---|---|
| `fence` | ticks are normalised inside code fences too | a fence is left as it is |
| `whitespace` | `[[:space:]]`: a vertical tab, form feed or carriage return also counts before and after the bullet | space and tab only |
| `section` | every box of `simple-fix.md` | only the `## Completion Checklist` section |
| `file-scope` | every file of an openspec plan | only the top-level `tasks.md` |
| `risk-raw` | the risk fingerprint hashes a cleaned text: every matching section, white space collapsed, blank lines, the status line and two instruction lines left out, case folded by the caller's locale | the exact bytes of one section, heading line included; ASCII case only; a second section is a refusal |
| `append` | an `## Amendment #N` block appended after approval is allowed | any appended byte changes the id |
| `notes` | `notes.md` is not part of the plan id | every section but two is |
| `id` | sha256 over sorted `[path, size, sha256]` rows | sha256 over the canonical bytes of ticket, type, scheme and content record |
| `refusals` | a link in the plan directory is not refused | a link, FIFO or oversize file refuses the whole id |

The last four rows are differences of design and have no corpus case.

### Stored copies

`store_blobs(root, blobs)` writes each stored copy to
`<root>/blobs/<sha256>` (mode 0440; the directory 0750), through a
temporary file that is synced and then linked to its name, and syncs
the directory. A copy is written once: a file of that name with the
same bytes is left alone, one with other bytes is `BLOB_MISMATCH` and is
never replaced. `read_blob` hashes a copy again as it reads it.

The copies of one request are: every plan file as hashed (so with the
tick rule applied where it applies), every covered `notes.md` section,
the heading line of each left-out section, and the display text. The
display text is built from the other copies alone: one header line per
part with its name, length and hash, then the bytes. A file path and a
section name are written in the header as a quoted, escaped string
(Python `repr`), so a name cannot end the header early or hide a
character. The request's `snapshot` is the display text's `{sha256, size}`.
For the `fetch` schemes the display is the canonical JSON of the facts.

## Requests, decisions and voids (`fleetd/decisions.py`)

**Added in 0.104.0** (no production caller yet):

- `record_policy(ledger, ticket, type, compute, rule, answer='allow',
  generation, position, ext, repeat_by, repeat_ext)` writes a `policy` record: a
  decision no person made. `compute` should call `content_id.compute(…,
  display=False)`. Idempotent: when the latest policy record of the
  ticket and type has the same values for every name in `repeat_by`
  (default scheme, content id, answer, rule, generation, position),
  nothing is written and that record comes back with `duplicate`. A
  phase spawn is `rule: phase-dispatch`, `answer: allow`, content
  `{ticket, position, plan_id}`; a plan approval by policy passes
  `repeat_by=('scheme', 'content_id', 'answer')`. `find_decision` passes a
  policy record over unless asked with `require_person=False`.
  `repeat_ext` (0.136.0): names in `ext` that must agree as well; with it
  a revoked record is no repeat. A managed fleetd's approval is rule
  `enforce` with `repeat_ext=('epoch',)`, so each run gets its own.
- `asked(ledger, ticket, hold, type_='plan-approval')` (0.136.0): the
  latest decision that names a hold, in its own `ext.hold` or in its
  request's, the open request of the ticket and type, and `rejected`: the
  content ids whose latest decision of a person is a "reject". It finds the
  answer; whether that answer counts is `standing`'s.
- `answers(ledger, ticket, epoch)` (0.137.0): question key -> the latest
  `enforced`, not revoked `open-question-answer` decision whose request
  names that key and that run in its `ext`, with that request. The
  decision's own `ext` is not asked which question it answers. `blocks`:
  each worker's hold block (`ext.block`) a request of the run was made for.
- `request_and_decide(ledger, ticket, type, compute, question, options,
  answer, operator, channel, authorise, …)` writes a request and a
  person's decision on it under one hold of the writer's lock, so
  nothing can supersede or void the request in between. Checks, in
  order: ledger open, `authorise`, type a person decides, `ttl`, answer
  in `options`, content. A refusal writes nothing. An open request of
  the ticket and type is superseded. `outcome.request` is the request.
- `fleetd/terminal_decision.py`: a person's decision typed at a
  terminal, for `approve.sh` (slice 3). Channel `terminal`, operator
  `{id: "terminal", team: "local"}`, decision `ext.request_by:
  "terminal"`. Its `authorise` says yes only when none of
  `CLAUDE_CODE_SESSION_ID`, `FLEET_WORKER_PID`, `FLEET_GENERATION` is set
  and `/dev/tty` opens and is a terminal, checked at the moment of the
  decision (the rule of `lib/human-terminal.sh`). `confirm(expected,
  lines)` reads one line from the terminal, never stdin (0 confirmed, 4
  no terminal, 6 another answer). CLI `terminal_decision.py
  plan-approval --ticket --root --ticket-dir --plan simple-fix|openspec
  [--change-dir]`: exit 0 and no output when `--root` does not exist
  (no ledger, the flag off), checked first; `TERMINAL_DECISION=failed`
  and `CODE=LEDGER_ROOT_REFUSED` (exit 1) for a root that is a link or
  not a directory; exit 4 in an agent context or without a terminal;
  else `TERMINAL_DECISION=recorded` and `CONTENT_ID=…` (exit
  0) or `TERMINAL_DECISION=failed` and `CODE=…` (exit 1). Not a
  protection: a process that opens its own pseudo-terminal passes.
  Since 0.115.0 (control-recorded-facts slice 6b) also `terminal_decision.py
  directive-change --epic E [--reject] [--root DIR | --repos-root DIR]`,
  which `bin/fleet-directive-confirm.sh` runs: a person's `confirm` or
  `reject` of an epic's directive change episode, type `directive-change`,
  content `directive-v1`, `ext` `episode`, `to`, `from`. Unlike
  `plan-approval` it is never silent: no ledger is exit 1
  `CODE=NO_LEDGER`; 3 nothing to confirm. See
  `docs/control-recorded-facts.md`, "The directive hold and the confirm
  (slice 6b)".

Pure functions over a `Ledger`. Each returns an `Outcome`: `ok` (the
call has its record), `code`, `detail`, `record`, `duplicate` (nothing
was written; the record was there) and `durable` (the record is synced;
false after `LEDGER_WRITTEN_UNSYNCED`).

**`create_request(ledger, ticket, type, compute, question, options,
ttl, generation, plan_id, position, ext, repeat_ext)`**

- `compute` is a function of no arguments that returns a `Computed`; the
  caller binds the sources. A refusal from it means no request. The rule
  layer computes the content id again from the content record and checks
  ticket, type and scheme.
- The stored copies are written before the request record, and the
  record names them in `ext.blobs`.
- One request is open per (ticket, type). A new one names the open one
  in `supersedes`. A call with the same ticket, type, scheme, content id
  and generation as the open, unexpired request writes nothing and
  returns it with `duplicate`, also when its `ext` differs.
- `ext` (0.133.0, also on `record_decision`) is the caller's extra data,
  a dict (`BAD_ARGUMENT` otherwise). Keys in use: `epoch`, the run number
  the record belongs to, and on a decision `text`, the person's free text.
- `expires` is the time below plus `ttl` (default 72 hours).
- Codes: `TYPE_UNKNOWN`, `BAD_ARGUMENT`, `CONTENT_UNREADABLE`,
  `CONTENT_TOO_LARGE_TO_SHOW`, `BLOB_WRITE_FAILED`, `BLOB_MISMATCH`, the
  format's own codes, and the ledger's.

**`record_decision(ledger, request, answer, operator, channel,
client_ref, content_id, snapshot_sha256, authorise, compute, ext)`**

The checks run in this order under the writer's lock. The first that
fails names the refusal, and a refused call writes nothing.

| # | Check | Code |
|---|---|---|
| 1 | the ledger is open and not faulted | `LEDGER_UNAVAILABLE` |
| 2 | `authorise(operator, channel, type, ticket)` returns exactly `True` | `NOT_AUTHORISED` |
| 3 | the request id is known | `REQUEST_UNKNOWN` |
| 4 | no void names it and no later request supersedes it | `REQUEST_SUPERSEDED` |
| 5 | it has no decision | `REQUEST_USED` |
| 6 | the time is before `expires` | `REQUEST_EXPIRED` |
| 7 | the answer is one of the request's options | `ANSWER_INVALID` |
| 8 | the caller's `content_id` and `snapshot_sha256` equal the request's | `CLIENT_STALE` |
| 9 | `compute` can compute the content now | `CONTENT_UNREADABLE` |
| 10 | that id equals the request's | `CONTENT_CHANGED` |

- **Check 6 is made again after check 10**, with the clock alone: check 9
  takes time and the record's time is read at the write, so without it a
  decision could get a time after `expires` and stand for nothing.
- **Authorisation is first.** A caller who is not authorised gets
  `NOT_AUTHORISED` with no detail for a request in any state and for one
  that does not exist. For an unknown request `authorise` is asked with
  type and ticket `None`. `authorise` is the caller's function; there is
  no operator list yet. A function that raises, or returns anything but
  `True`, authorises nothing. `operator` must be `{id, team}`; `channel`
  must be a known channel and never `policy`.
- **Repeat rule.** A second call with the same request, operator, answer
  and `ext.text` (none is the same as an empty one) returns the first
  decision with `duplicate` and writes nothing. Any other second call is
  `REQUEST_USED`.
- **`CONTENT_CHANGED` writes nothing.** The request stays open and works
  again when the bytes are as they were.
- The decision's ticket, type, scheme, content id and snapshot hash are
  copied from the request, never taken from the caller.

**`void(ledger, request, reason)`** closes an open request. `reason` is
one of the format's void reasons (`REASON_UNKNOWN` otherwise). A decided
request is `REQUEST_USED`, a superseded one `REQUEST_SUPERSEDED`, a
second void returns the first. Expiry is computed and never written.

**`find_decision(ledger, ticket, type, scheme, content_id, answer,
minimum, require_person)`**

This is the function enforcement will call. It reads a person's
decisions for the ticket and type from the latest to the earliest,
**for every content id**, and stops at the first of these:

| # | The record | Result |
|---|---|---|
| 1 | does not agree with its request | `NO_DECISION` |
| 2 | has another answer than `answer`, for any content, at any assurance level, revoked or not | `NO_DECISION` |
| 3 | has the answer, for other content | passed over |
| 4a | has the answer, for this content, and a `revoke` names it | `NO_DECISION` |
| 4b | has the answer, for this content, below `minimum` | passed over |
| 4c | has the answer, for this content | returned |

- **A later "no" stands against every earlier "yes".** Approve content
  A, reject content B, put the files back to A: `NO_DECISION`. A new
  approval of A after that rejection is returned.
- **A "no" is never passed over.** Not for its assurance level
  (`minimum='enforced'` does not skip a cooperative rejection), and not
  because a `revoke` names it: a `revoke` withdraws an approval and
  brings nothing back.
- **A revoked approval ends the search.** An earlier approval of the
  same content under it is not returned; a new decision is needed.
- **Agreeing with the request** (rule 1): the request exists and is
  earlier in the ledger, this is its first decision, ticket, type,
  scheme, content id and snapshot hash are the request's, the answer
  was an option, no `void` of the request is before the decision, and
  the decision's time is not after the request's `expires`.
- **`require_person`** (default `True`): a `policy` record never
  satisfies the query. With `False`, and only when the rules above ended
  with nothing returned and no stop, the latest `policy` record for the
  four values is read by rules 2 and 4. So a policy record never stands
  against a person's "no", earlier or later, for any content.
- `NO_DECISION` means none. `LEDGER_BUSY` and `LEDGER_UNAVAILABLE` are
  their own codes and never read as "none".
- `ledger` is a `Ledger` (the files are read again first, under the
  lock) or a `Reader`. A `Reader` holds the records of the moment it
  was opened. Open a new one for every query.
- Limit: a record written by hand that does not agree with its request
  (rule 1), or a hand-written `revoke`, can deny a decision until a
  person decides again. It cannot make one.

**`standing(ledger, ticket, epoch, content_id, type)`** (0.133.0)

Every fact the enforcement rule (`fleetd/enforce.py`) asks about one
ticket, in one read. `find_decision` gives `NO_DECISION` for "a person
said no", "nothing there" and "untied" alike. Nothing calls it in a
deployment yet.

| Field | Value |
|---|---|
| `code` | `OK`, `LEDGER_BUSY` or `LEDGER_UNAVAILABLE`. With the last two every other field is empty and the caller waits |
| `person` | from the latest `decision` record: `untied` (does not agree with its request); `no` (a reject, at any level, revoked or not); `yes` (an approve, `enforced`, not revoked). An approve that does not count is passed over: an earlier `no` or `untied` behind it stands, an earlier approve does not come back (`none`) |
| `run` | `this` when the decision's `ext.epoch`, else its request's, is `epoch`; else `earlier` |
| `plan` | `same` when it is for `content_id`, else `changed` |
| `policy` | the latest `policy` record with this `ext.epoch`: `same` or `changed` when it says `allow`, is `enforced` and not revoked; else `none` |
| `record` | the person's decision record, or None |

**The note topic `ticket-start`** (0.133.0, managed deployments only): a
person began a run of the ticket, or went on with it. Written by
`facts.Recorder.record_start`, never from the background queue. `ext` has
exactly `ticket`, `epoch` (1 is the first run), `generation` (or null),
`by` (`person`), `entry` (the queue entry's timestamp,
`YYYY-MM-DDTHH:MM:SSZ`; one entry makes one record) and `log_lines` (the
complete lines of the ticket's pipeline log at that moment).

**The note topic `reconcile-finished`** (0.138.0, managed deployments only):
fleetd saw a reconcile worker finish. `ext` has exactly `ticket`, `epoch`,
`generation` (the worker's) and `seen`, the highest decision `seq` that worker
was given. A `phase-spawn` record carries the same number as `ext.seen`; one
without it (an older record) is compared by its own `seq`. When not every new
decision fitted into what the worker was given, `ext.known` is the highest
there was.

**Time.** Expiry uses the larger of the ledger's clock and the time of
its last record, so a clock set back after a later record does not open
an expired request again; the next record then carries
`ext.clock_back`. One bound: when the last record is more than 24 hours
ahead of the clock, the clock is used and `ledger-clock-ahead` is
logged (one line per writer and last record), so one record written under a wrong forward clock does not
expire every later request. Limits:

- With no record after the expiry, a clock set back makes the request
  open again.
- The bound has a price. A record up to 24 hours ahead is believed. When
  the clock is later set back by less than the bound, nothing notices.
  And when a record is more than 24 hours ahead, the clock is believed
  over it. So a record written ahead in time, plus a clock set back, can
  let an expired request take a decision. This layer cannot close that
  with the host's clock alone. A time floor that only rises and is kept
  outside the worker's reach, or a time source outside the host, is
  handed to Phases 7 and 10.

**What the ledger answers.** `LEDGER_WRITTEN_UNSYNCED` is a record
(`ok`, not `durable`). `LEDGER_OUTCOME_UNKNOWN` is passed up as it is:
call the same function again. The ledger reads its files first, so an
adopted record is found: the first decision with `duplicate`, or the
open request.

## The setting `FLEET_CONTROL_FACTS`

Since fleet-controller 0.104.0 (control-recorded-facts, design D1).
`true` or `false`, default `false`, read once at start
(`fleetd/control_facts_flag.py`). **Observe only** until the
ticket-auto-pipeline version that reads the facts (slice 3): in 0.104.0
it adds only the start checks and a health row, and records nothing.

- **Off:** nothing is read and nothing changes. No file, no health key,
  no ledger module loaded (`FlagOffImportsNoLedger`).
- **Its own minimum.** `fleet-controller/requires-flags.tsv`, lines
  `setting<TAB>plugin<TAB>minimum`, read only with the setting on (by
  fleetd and by `fleet-env-check.sh`). The shared `requires.tsv` line is
  not raised for the setting, because fleetd reads it with every setting
  off (script root, control directory).
- **Start refusals, flag on only.** One stderr line each, exit 1, before
  the control-state gate (not skipped by `FLEET_STARTUP_ENV_CHECK=false`):
  `CONTROL_FACTS_NEEDS_PHASE_DISPATCH` (`FLEET_PHASE_DISPATCH_ENABLE` is
  not `true`), `CONTROL_FACTS_PIPELINE_TOO_OLD` (the installed pipeline
  is below the minimum, is not installed, or `requires-flags.tsv` is
  missing, unreadable, a link, or has no usable line: "no minimum"),
  `CONTROL_FACTS_ROOT_STALE` (`FLEET_SCRIPT_ROOT` is set and the root has
  no regular `lib/control-facts.sh`, or its `pipeline-version` is missing
  or below the minimum), `CONTROL_FACTS_START_NOT_SEEN` (fleetd's own
  command line does not hold `fleetd/__main__.py`, so `approve.sh` would
  not see it: start it through `bin/fleetd-start.sh`; checked by fleetd's
  start only, not by `fleet-env-check.sh`). Until slice 3 ships `lib/control-facts.sh`, the
  flag cannot be on together with a script root.
- **Home copy.** With the flag on, fleetd compares
  `~/.claude/skills/lib/control-facts.sh` with the installed pipeline's
  at each cycle: `GET /health` gets `control_facts.home_lib` (`ok`,
  `missing`, `different`, `not-shipped`, `unknown`), and a change is one
  stderr line (`CONTROL_FACTS_HOME_LIB`). Never a refusal: the
  shared-scripts sync repairs the copy.
- **Env check.** `CONTROL_FACTS` (one `info` row off; `ok` or one `fail`
  row per refusal on) and `CONTROL_FACTS_HOME_LIB` (flag on only;
  `warn`, never an issue).
- **Not a security boundary.** fleetd and its workers are one Linux user.

## Requirements handed to later phases

Kept here so that no phase loses them.

**Phase 7 (assurance)**

- `enforced` records must not chain onto `cooperative` history that
  nobody attested: a new ledger with a new genesis, or a `seal` record
  whose anchor a person records outside the machine.
- An `assurance-change` record after each self-check result, so a reader
  can mark down the records written between a failed check and the next
  pass.
- Time: a floor that only rises (kept where a worker cannot write), or
  a time source outside the host, for expiry. See "Time" above for what
  the 24-hour bound allows without one.

**Phase 9 (first production writer)**

- Control-state kinds, `_IN_USE_PATTERNS` rows (so a later switch to the
  split layout refuses until the ledger is moved) and `state_files.tsv`
  rows, for the ledger files and for `blobs/`.
- Open the ledger lazily, off fleetd's main loop and after the health
  server starts. A long append must never stall the cycle.
- `policy` records, and the fetch function for `position-v1`.

**Cut from Phase 10.** The change `control-enforcement` does not build these
parts of the list below and of the plan:

| Part | Why it is cut |
|---|---|
| An anchor of the ledger outside the machine, checked at start | It protects against control's own user, which is outside the model, and against a restore. For a restore the ledger is set aside, and every approval is asked again |
| An automatic repair of a torn last record, with its tool | A rare fault with a safe way out by hand: stop fleetd, move the ledger and its head aside, start it |
| A floor for the clock | Only root can change the clock |
| `plan-v2` with the ticket body | The plan is what is built. The body can be read beside it |
| A separate request for a risk acknowledgement | The plan approval covers the same bytes |
| A root-owned command for workers to read the ledger | The facts copy in the exchange folder does the same |
| Refusing the policy trigger of a worker | It would break the review iteration and protect nothing |
| Removing fleetd's deciding log lines | At `enforced` nothing in fleetd decides from them; other readers need them |
| One extended hold format | The request is the one format. The worker's block stays a hint |

**Phase 10 (enforcement)**

- No enforcement without an automatic anchor outside the machine and
  `verify --anchor` at start. A restore of the ledger and its head from
  one backup gives no fault, and a decided request in the lost window
  would be open again.
- The automatic `TORN_TAIL` recovery rule, with its `repair` record and
  tool. After a repair the old requests are void (the second half of
  T86).
- A person is asked once: gate reconcile runs before the approval
  request is made, or an amendment makes a fresh request automatically.
  `plan-v1` has no append allowance.
- Appends after an approval (verification, review and amendment blocks
  in the plan; entries at the end of `notes.md`) change the id. Route
  them into `## Session Log`, or check against a frozen copy.
- When a request expires, fleetd makes a new one by itself and sends a
  notice.
- The gap between check and use: the id is verified, then the worker
  reads its files. Enforcement needs a control-made frozen copy for the
  spawn, or a check at each read.
- A plan too large to show, and a symbolic link in a plan directory,
  hold that ticket. Name the hold and its notice.
- `plan-v2` with the control-owned ticket body, and the owner's answer
  on the `simple-fix.md` checklist rule.
- **One section finder.** Every deterministic reader of `notes.md` whose
  result feeds a decision must find sections by the same rule as the
  content id (`split_sections`: a line that starts with `## ` outside a
  code fence, the exact name), or must read control's approved copy
  and not the worker's file. The class of problem: a reader that
  matches a heading or a key line anywhere in the file (not anchored to
  a section, or loose about case and white space) can take text from
  `Session Log` or `Review Notes`, which no approval covers, as if it
  were in an approved section. The same holds for a reader of the
  Regression Risk section that does not use `risk_text`.
- **Ticks.** Tick state is never approved content. Enforcement, and any
  implementer that enforcement starts, must not read a ticked box as
  "done" or "chosen". What is done comes from the pipeline's own
  records; what is chosen comes from a decision record.
- **The first `## Review Notes` and a missing `## Session Log`.** Adding
  either section changes a `plan-v1` id. Create both before the
  approval request, or check against a frozen copy.
- **Time.** The expiry check needs the floor or outside source named
  under Phase 7 before an expired request can be trusted to stay
  expired.
- **`find_decision` per transition.** Call it with a new `Reader` (or
  the `Ledger`) each time, with `minimum='enforced'` and
  `require_person` as the transition's rule says. Never keep a result.

**Phases 11 and 12 (the decision interface and its clients)**. The interface
is there since 0.139.0 (`docs/decision-interface.md`), for a managed
deployment and with one operator. Still open: a credential for each channel,
the operator list, and the log of refused calls with its `audit-digest` (a
line on stderr, at most one a minute, stands for it).

- The interface is a unix socket and checks the peer's user id
  (`SO_PEERCRED`). It is not the loopback HTTP port with the shared
  token.
- Each channel adapter has its own credential. `channel` comes from the
  credential, never from the request body.
- The body carries `content_id` and `snapshot_sha256`, which must equal
  the request's (check 8).
- The operator list file, its owner and mode checks, and `authorise`.
- Refused calls go to a size-capped, rate-limited log with a rolling
  hash, and `audit-digest` records put its state into the chain.
- The renderer rule: the card shows the stored bytes as escaped text.
  Control, bidirectional and zero-width characters are shown visibly, a
  file name that is not in Unicode NFC form is flagged, and the card
  hashes the stored copy again when it is drawn.

**Phases 13 and 14:** the fetch functions for `merge-v1` and `epic-v1`;
the `revoke` writer. (`directive-v1` got its control-side fetch in
control-recorded-facts slice 6b: it returns the pending record from the
ledger.)

## The plan's Phase 8 criteria and tests

| Criterion or test | Where it is met |
|---|---|
| 8.1 known, unexpired, unused, not superseded request; content id recomputed; own code per refusal | `test_decisions.py` (`CheckOrder`, `Decisions`, `Time`). **The "operator on the list" part moved to Phases 11/12**: here `authorise` is the caller's function |
| 8.2 the chain verifies; a changed, removed or reordered record is named | `test_ledger_chain.py` (T49) |
| 8.3 a failed append or a torn record is reported, never repaired silently | `test_ledger_chain.py` (T77, T90). "fleetd holds" is Phase 9 |
| 8.4 a used request stays used when the file is replaced by an older copy | `test_ledger_chain.py` (T86 first half). **The second half and repair moved to Phase 10** |
| 8.5 the read-only command | `test_ledger_tools.py` |
| 8.6 exact content ids, a computation and a test per type | `test_content_id.py` (T59; `Risk`, `Question`, `Adr`, `Outside`) |
| 8.7 the interface refuses a call with no token | `test_decision_http.py` (T19) |
| 8.8 assurance on every record; one type cannot satisfy another | `test_ledger_format.py`; `test_decisions.py` (T12, `minimum='enforced'`) |
| T10, T11, T12 | `test_decisions.py` `Find` (also: a later rejection of other content, a revoked rejection, a cooperative rejection against `enforced`) |
| T13 | `test_decisions.py` `Time` |
| T14 | `test_decisions.py` `Decisions` |
| T59 | `test_content_id.py` `PlanExact`; `test_decisions.py` `Decisions` |
| N1, N2 | `test_decisions.py` `Threads` |
| N3, N8 | `test_ledger_chain.py` |
| N4 | `test_decisions.py` `Time` |
| N5 | `test_content_id.py` `PlanFiles` |
| N6 | `test_ledger_format.py` |
| N7, N9 | `test_decisions.py` `Decisions` |
| N10 | `test_content_id.py` `Outside`; `test_decisions.py` `Requests` |

All of these run as one Linux user. The same attacks made by a worker
user are container tests of Phase 7.

## What a crash or a power cut can do

| Event | Result at the next open |
|---|---|
| The writer dies after the record is synced and before the head is replaced | The head is moved forward. Tested with a child process that exits at that point |
| The writer dies in the middle of the record's write | `TORN_TAIL`. Tested with a child process that writes half a record and exits |
| A sync or the rename fails and the writer lives | No record, or (after the rename) the record with `LEDGER_WRITTEN_UNSYNCED`. The next append and `verify` are healthy. Tested with an I/O error at each sync point, for the first record too |
| The writer dies after the very first record and before the first head | Healed at the next writer open (0.104.0): the head is written for the lone genesis. A reader before that says `HEAD_MISSING`. Tested with a child process that exits at that point |
| A cut-back fails after a failed record write | `TORN_TAIL`, or for the first record `HEAD_MISSING` (a torn genesis is not healed). Two failures in a row; a person's case |
| The head write fails and the cut-back fails too | The append answers `LEDGER_OUTCOME_UNKNOWN`. The next use moves the head forward and the record is adopted. For the first record the head is healed at the next use |
| `close` fails after a sync | Nothing: the record stands |
| A power cut loses a synced rename, or leaves an empty head file | `HEAD_MISSING`, `HEAD_INVALID`, or a head that is behind and is moved forward. **Not tested here**: a test cannot cut the power. The code does the syncs, and the open rules decide the result |

## What this does not protect against

| Gap | Closed by |
|---|---|
| A process of the same user rewrites the ledger and the head and computes the chain again | Workers as a second Linux user (later phases) |
| Nothing enforces the ledger | Later phases |
| The ledger and its head are restored together from one backup | Not closed (cut from Phase 10). After a restore, set the ledger aside |
| A person with the control user's rights rewrites history | Not closed. The chain plus an outside copy shows it |
| A parent directory of the root is replaced by a link after the writer opened | Not closed with one user. Only the last name of each path is guarded |
| A process of the same user rewrites a stored copy and the record that names it | Workers as a second Linux user. `verify` finds a copy that no longer hashes to its name, not one replaced together with its record |
| The worker changes its files after the id was checked | The enforcement phase (a frozen copy for the spawn, or a check at each read) |
| A worker changes a plan file between two files of one read | Not closed here: each file is read once, the set of files is not read at one instant |
| Text a reader cannot see but the hash covers (invisible characters) | The renderer rule of the decision interface |
| Content the plan names but `plan-v1` does not hash (the ticket body, files outside the plan directory) | `plan-v2` |
| A worker that never writes its question into `notes.md` | Accepted by the owner |
| A worker reads other tickets' records and stored plan bytes | Accepted: the ledger is readable inside the deployment |

## Tests

- `fleetd/tests/test_ledger_format.py`: every kind, the frozen fixture,
  the pinned tables and patterns, every other byte form, the rules
  between two fields.
- `test_ledger_chain.py`: appends, tampering, states at open, failed
  writes and failed syncs at every sync point, crashes, the lock, the
  reader, the segment rule, file numbers, the writer's `ext` keys,
  failed closes, the unknown outcome, a refused root, a lock file that
  cannot be used, files read in pieces. Real processes: several append at once
  (every `seq` once, the chain whole) while readers with no lock loop
  (no fault). A recording wrapper of `os` holds the write shape: one
  write per record, each sync, the rename, and no open that follows a
  link.
- `test_ledger_tools.py`: the commands, their exit codes, a 6 GiB sparse
  file, the stored copies under `verify`, and that nothing imports the
  four ledger modules.
- `test_content_id.py`: the tick rule on a corpus of byte forms, the
  `simple-fix.md` rule on its own, sections and fences, `plan-v1`
  (exact, covered sections, missing against empty, links, FIFOs, names,
  limits, one read per file), `risk-v1`, `question-v1`, `adr-v1`, the
  `fetch` schemes, stored copies.
- `test_content_id_compare.py`: the real bash binding and risk
  fingerprint against this module (see "Known differences").
- `test_enforce_guard.py`, `test_enforce_merge.py`: the guard before every
  worker start, the spawn record before the fork, what stops when the ledger
  faults, the merge that waits.
- `test_enforce.py`: the enforcement rule against its whole table
  (`fixtures/enforce-table.tsv`), who begins a run, the two levels.
  `test_enforce_records.py`: the level of every record, `ext`,
  `standing`, the start record, and the recorder calls that write now.
  `fixtures/enforce-unmanaged.json` is what the version before wrote, for
  the test that an unmanaged fleetd writes the same bytes.
- `test_decisions.py`: requests, the ten checks and their order, what a
  caller who is not authorised learns, the repeat rule, `find_decision`,
  time, voids, two threads, and the ledger's own answers.

All ids in them are made up.
