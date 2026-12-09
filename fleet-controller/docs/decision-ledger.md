# Decision ledger

An append-only file of approval requests and decisions. Each record
carries the hash of the record before it, so a changed, removed,
reordered or cut-off record is found and named.

## What it is today, and what it is not

- **A library and two read-only commands.** `fleetd/ledger_format.py`
  (the record format) and `fleetd/ledger.py` (append, open, read,
  `verify`, `show`).
- **Nothing in production writes or reads a ledger.** No fleetd code path,
  gate, router step, merge rule or dispatch decision imports these
  modules, and there is no setting. A test fails when another module
  imports them. The first writer is a later phase.
- **Not a security boundary.** fleetd and its workers are one Linux user.
  Any process of that user can rewrite the ledger and its head file and
  compute the chain again. Every record says so: `assurance:
  cooperative`. Today the chain guards against accidents and careless
  edits, nothing more.
- **Not yet built:** content ids of plans, the request and decision
  rules, stored copies of approved bytes (the next change); a decision
  interface, operator identity, an outside anchor, repair of a fault,
  roll-over to a second file (later phases).

## Files

The caller names a directory, the root. No code chooses that path yet.

| Path | Content |
|---|---|
| `<root>/decisions-000001.jsonl` | One record per line |
| `<root>/.lock` | The writer's lock |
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
  logs `ledger-outcome-unknown seq=…`. For the very first record the
  result is the fault `HEAD_MISSING`, because no head was ever written.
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
| Records, and no head file | Fault `HEAD_MISSING` |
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
head exists to show a cut-off tail, and that stays a fault.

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
- `show` prints the latest decision for exactly that ticket, type, scheme
  and content id as one JSON line, exit 0. Exit 1: none. Exit 3: the
  ledger does not verify up to its head; the fault goes to stderr and no
  decision is printed. `show` uses the records up to the head and
  ignores what follows. So damage after the head's record (a torn
  tail, a broken record) does not change `show`'s exit code: it answers
  0 or 1 as usual, while `verify` exits 3 for the same ledger.
- **Exit 1 means "no decision" and nothing else.** An error nobody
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
`LEDGER_LOCK_UNUSABLE`, `NO_LEDGER`, and the states above.

**During appends.** `verify` reads to the end of the file, so in the same
moment as an append it can report `TORN_TAIL` for a record that is half
written. Run it again. It never reports `LEDGER_BEHIND_HEAD` for a
healthy ledger. `show` and `open_reader` stop at the head and report no
fault during appends.

## What a crash or a power cut can do

| Event | Result at the next open |
|---|---|
| The writer dies after the record is synced and before the head is replaced | The head is moved forward. Tested with a child process that exits at that point |
| The writer dies in the middle of the record's write | `TORN_TAIL`. Tested with a child process that writes half a record and exits |
| A sync or the rename fails and the writer lives | No record, or (after the rename) the record with `LEDGER_WRITTEN_UNSYNCED`. The next append and `verify` are healthy. Tested with an I/O error at each sync point, for the first record too |
| The writer dies after the very first record and before the first head | `HEAD_MISSING`. Remove the directory and open again; nothing was acknowledged. A later phase repairs this |
| A cut-back fails after a failed record write | `TORN_TAIL`, or for the first record `HEAD_MISSING`. Two failures in a row; a person's case |
| The head write fails and the cut-back fails too | The append answers `LEDGER_OUTCOME_UNKNOWN`. The next use moves the head forward and the record is adopted. For the first record: `HEAD_MISSING` |
| `close` fails after a sync | Nothing: the record stands |
| A power cut loses a synced rename, or leaves an empty head file | `HEAD_MISSING`, `HEAD_INVALID`, or a head that is behind and is moved forward. **Not tested here**: a test cannot cut the power. The code does the syncs, and the open rules decide the result |

## What this does not protect against

| Gap | Closed by |
|---|---|
| A process of the same user rewrites the ledger and the head and computes the chain again | Workers as a second Linux user (later phases) |
| Nothing enforces the ledger | Later phases |
| The ledger and its head are restored together from one backup | A copy of the head outside the machine (required before any enforcement) |
| A person with the control user's rights rewrites history | Not closed. The chain plus an outside copy shows it |
| A parent directory of the root is replaced by a link after the writer opened | Not closed with one user. Only the last name of each path is guarded |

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
  file, and that nothing imports the ledger.

All ids in them are made up.
