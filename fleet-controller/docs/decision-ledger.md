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
| `<root>.head.json` | Beside the directory: the ledger id, the last `seq`, the last hash |

A reader lists `decisions-NNNNNN.jsonl` in name order and reads them as
one chain. Only file 1 is written today.

## Record format, version 1 (frozen)

The format is fixed for every record kind, also the kinds no code writes
yet. `fleetd/tests/fixtures/ledger/v1-examples.jsonl` holds one record of
each kind, and a test fails when the module's output for it changes by
one byte. A change to the format is a new version, never an edit.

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

**Kinds.** Every field in a kind's list is required; "or null" fields
may hold null but may not be left out.

| Kind | Fields | Written |
|---|---|---|
| `genesis` | `format`, `created_by` (`{component, version}`) | now |
| `request` | `request`, `ticket`, `type`, `scheme`, `content_id`, `content`, `question`, `options`, `snapshot` (`{sha256, size}`), `expires`, `generation` or null, `plan_id` or null, `position` or null, `supersedes` or null | now (by tests; the rules are the next change) |
| `decision` | `request`, `ticket`, `type`, `scheme`, `content_id`, `answer`, `operator` (`{id, team}`), `channel`, `client_ref` or null, `snapshot_sha256` | as above |
| `void` | `request`, `reason` | as above |
| `policy` | `ticket`, `type`, `scheme`, `content_id`, `content`, `answer`, `rule`, `generation` or null, `position` or null | later |
| `revoke` | `decision_seq`, `reason`, `operator`, `channel` | later |
| `repair` | `fault`, `action`, `torn_sha256` or null, `torn_size` or null, `operator` or null | later |
| `segment` | `file`, `prev_file` | with roll-over |
| `seal` | `reason`, `anchor` (`{seq, hash}`), `next_assurance` | later |
| `assurance-change` | `from`, `to`, `reason` | later |
| `audit-digest` | `count`, `last_hash`, `codes` | later |

**Rules that keep version 1 open for later phases.**

- A top-level field outside the kind's list is refused (`UNKNOWN_FIELD`).
  A later phase that needs more data puts it in `ext`.
- An unknown `kind` is `UNKNOWN_KIND`. A missing field or a wrong value
  is `BAD_FIELD`.
- An unknown `v` is `UNKNOWN_VERSION`: the ledger is a fault and is never
  written by this code.

**Fixed word lists.**

- `type`: `plan-approval`, `regression-risk-ack`, `open-question-answer`,
  `adr-acceptance`, `merge`, `epic-acceptance-start`,
  `epic-acceptance-pass`, `directive-change`, `reject`, `cancel`.
- `channel`: `slack`, `dashboard`, `terminal`, `policy`.
- `void` reasons: `superseded`, `expired`, `cancelled`,
  `generation-superseded`, `restored`.
- An answer is lower-case letters, digits and `-`, at most 32 characters.
- An operator id and team are opaque ASCII strings of at most 64
  characters. Never a display name or an email address.

**Head file.** The canonical bytes of `{"ledger", "seq", "hash"}` and
nothing else, not even a newline.

## Writing

- One writer at a time: a lock inside the process, then a non-blocking
  file lock on `.lock`, tried for at most 500 ms. After that the append
  answers `LEDGER_BUSY`. That is not a fault; the caller tries later. An
  append never waits without a bound.
- One `write` call for the record, a sync of the file, and a sync of the
  directory when the file is new.
- Then the head: a temporary file, a sync, a rename, a sync of the
  directory.
- The append returns after that. A caller with no successful result has
  no record.
- A write that fails in the process (no space, a short write, a failed
  sync) is cut back to the size before, and the append answers
  `LEDGER_WRITE_FAILED`. The next append can succeed, so a disk with
  space again needs no person. When the head cannot be written, the
  record is taken out again too.
- A record written while the clock is behind the last record's time gets
  `ext.clock_back: true`; `verify` prints a warning for it.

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
| A record with an unknown `v` | Fault `UNKNOWN_VERSION` |

Moving the head forward is safe: more records cannot hide a change. The
head exists to show a cut-off tail, and that stays a fault.

A faulted ledger refuses every append with `LEDGER_UNAVAILABLE` and the
fault's code. **Nothing repairs a fault yet.** Nothing depends on the
ledger either, so a fault stops no ticket.

## Commands

Run from the `fleet-controller` directory. Both open files read-only,
take no lock and write nothing, not even the head.

```
python3 -m fleetd.ledger verify --root DIR
python3 -m fleetd.ledger show --root DIR --ticket T --type TYPE --scheme S --content-id ID
```

- `verify` checks every record's form, fields, hash, `prev`, `seq` and
  ledger id, and the head. Exit 0: clean; it prints `OK ledger=…
  records=… head_seq=…`, a `NOTE ahead-of-head` line when whole records
  follow the head, and a `WARN clock-back` line per marked record. Exit
  3: one line, `FAULT <code> file=… line=… seq=… <detail>`. Exit 2:
  usage.
- `show` prints the latest decision for exactly that ticket, type, scheme
  and content id as one JSON line, exit 0. Exit 1: none. Exit 3: the
  ledger does not verify up to its head; the fault goes to stderr and no
  decision is printed. `show` uses the records up to the head and
  ignores what follows.
- Both print one stderr line for a cooperative ledger: "cooperative
  ledger: any process of this user can rewrite it. It guards against
  accidents only."

`verify` codes: `NOT_CANONICAL`, `RECORD_TOO_LARGE`, `UNKNOWN_VERSION`,
`UNKNOWN_KIND`, `UNKNOWN_FIELD`, `BAD_FIELD`, `HASH_MISMATCH`,
`LEDGER_ID_MISMATCH`, `SEQ_GAP`, `PREV_MISMATCH`, `LEDGER_UNREADABLE`
(a ledger file or directory that is a link or not a regular file),
`NO_LEDGER`, and the states above.

A `verify` that runs in the same moment as an append can report
`TORN_TAIL` for a record that is half written. Run it again.

## What a crash or a power cut can do

| Event | Result at the next open |
|---|---|
| The writer dies after the record is synced and before the head is replaced | The head is moved forward. Tested with a child process that exits at that point |
| The writer dies in the middle of the record's write | `TORN_TAIL`. Tested with a child process that writes half a record and exits |
| The writer dies after the very first record and before the first head | `HEAD_MISSING`. Remove the directory and open again; nothing was acknowledged |
| A power cut loses a synced rename, or leaves an empty head file | `HEAD_MISSING`, `HEAD_INVALID`, or a head that is behind and is moved forward. **Not tested here**: a test cannot cut the power. The code does the syncs, and the open rules decide the result |

## What this does not protect against

| Gap | Closed by |
|---|---|
| A process of the same user rewrites the ledger and the head and computes the chain again | Workers as a second Linux user (later phases) |
| Nothing enforces the ledger | Later phases |
| The ledger and its head are restored together from one backup | A copy of the head outside the machine (required before any enforcement) |
| A person with the control user's rights rewrites history | Not closed. The chain plus an outside copy shows it |

## Tests

`fleetd/tests/test_ledger_format.py` (every kind, the frozen fixture,
every other byte form), `test_ledger_chain.py` (appends, tampering,
states at open, failed writes, crashes, the lock, the reader) and
`test_ledger_tools.py` (the commands, and that nothing imports the
ledger). All ids in them are made up.
