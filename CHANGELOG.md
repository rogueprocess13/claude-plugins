# Changelog

Version numbers track **`ticket-auto-pipeline`**, the original plugin in this
marketplace. Where a release also moved `ticket-planner`, `fleet-controller`, or
`knowledge-curator`, those versions are called out in the entry.

> **Backfill note (2026-07-25):** entries for 0.14.0 through 0.21.1 were
> reconstructed from git history — the changelog had lapsed after 0.13.0 while
> `plugin.json` advanced to 0.21.1. They are accurate as to what shipped, but are
> summaries written after the fact rather than release-time notes.
>
> Two numbering artifacts surfaced during the reconstruction, recorded rather
> than silently corrected:
> - **0.13.0 was never a `plugin.json` version.** The commit that added the
>   0.12.13 and 0.13.0 entries below bumped `plugin.json` straight from 0.12.12
>   to 0.14.0. Those two entries describe work that shipped as 0.14.0.
> - **0.19.0 never existed.** `plugin.json` went 0.18.0 → 0.20.0. The Phase 2
>   commit message claims `0.19.0→0.20.0`, but no 0.19.0 was ever committed.

## fleet-controller 0.91.0 (2026-12-09) — the helper processes of `supervisor.py` go through the one call point; a helper kind and a names-only report

fleet-controller only. **`FLEET_SCRIPT_ROOT` unset and `FLEET_CONTROL_STATE_DIR` unset: the helper starts of `supervisor.py` equal the release before**, but for the differences listed under "With the settings unset". **`FLEET_SCRIPT_ROOT` set: still a layout step, not a protection, and still incomplete: do not use it in production yet.** fleetd and its workers are one Linux user, so a worker can write the folder the setting names, the table and the report as easily as any other file.

- **Moved.** Every helper start of `fleetd/supervisor.py` goes through `helper.run_helper`: predicted confidence, the detection scan, the worker, gate-stop, hold, gate-held and version notices, the verify-retry event, the orphan reconcile, the dispatch and stop of an epic (`_bash_dispatch`), the merge-poll sweep and the score export sweep. Twelve starts. Options are handed on as given: no time limit is added, the call sites catch the same exceptions, and each child environment is the same dict of names and values as before. Workers and sidecars are not helpers and still start through `spawn_backend`. No fleetd module starts a helper with `subprocess.run` itself any more.
- **Table.** `fleetd/helpers.tsv` has seven more rows (`confidence-predicted`, `fleet-detect`, `fleet-reconcile`, `fleet-dispatch`, `verify-retry-emit`, `merge-poll`, `run-score-export`); the `fleet-notify` row's time limit reads `15-30`. Markings only, as before.
- **With the settings unset: every difference from the release before.**
  1. Seven `bash -c` texts that were built from values are now constants, and each value is an argument. `&&` is unchanged in all seven.
     - `DetectionCycle.run`: was `source "<file>" && fleet_detect_all "<workspace>"`; is `source "$1" && fleet_detect_all "$2"`.
     - `_notify_worker_event`, `_notify_gate_stop`, `_notify_hold`: were `source <file> && <function> <values>`, each value quoted with `shlex.quote`; are `source "$1" && fleet_notify_worker_event "$2" "$3" "$4" "$5"`, `source "$1" && fleet_notify_gate_stop "$2" "$3" "$4" "$5"` and `source "$1" && fleet_notify_hold "$2" "$3" "$4"`. The function names are written in the text.
     - `_emit_verify_failed_retrying`: was `source <file> && emit_event <ticket> verify-failed-retrying <data>`, quoted with `shlex.quote`; is `source "$1" && emit_event "$2" verify-failed-retrying "$3"`.
     - `Supervisor.dispatch_epic`: was `source "<file>" && FLEET_DRY_RUN="true|false" fleet_dispatch_initiative "$FLEET_DISPATCH_EPIC" "$FLEET_DISPATCH_STATE_DIR"[ --resume]`; is `source "$1" && FLEET_DRY_RUN="$2" fleet_dispatch_initiative "$FLEET_DISPATCH_EPIC" "$FLEET_DISPATCH_STATE_DIR"[ --resume]`, one of two constant texts. The switch is still a prefix assignment of the one call: it is not set while the library is sourced, it is set for the call and for what the call starts, and it is never in fleetd's own environment.
     - `Supervisor.stop_epic`: was `source "<file>" && fleet_stop_initiative ...`; is `source "$1" && fleet_stop_initiative "$FLEET_STOP_EPIC" "$FLEET_STOP_REASON" "$FLEET_STOP_STATE_DIR"`.
  2. What follows from 1, found by running each old text and its constant for real with awkward values (space, single and double quote, `$`, backtick, `;`, glob characters, empty, leading dash, newline, non-ASCII, backslash): (a) the four texts that quoted with `shlex.quote` give the same function call, arguments and exit code for every value tried. (b) The three that wrote a path between double quotes (the detection scan's script and workspace, the dispatch script of an epic dispatch and stop) broke, or ran part of the path as shell text, when the path held `"`, `$` or a backtick or ended in a backslash; the path is now handed on unchanged. Every other path gives the same call as before. (c) In all seven `$0` is `bash`, as it was. (d) The file each text sources sees positional arguments where it saw none: `fleet-detect.sh` the file and the workspace; `fleet-notify.sh` the file and the notice's values; `events.sh` the file, the ticket and the data; `fleet-dispatch.sh` the file (and the dry-run word). Each real library was sourced with no argument and with the new ones, values such as `--self-test`, `-x`, `--help` and the empty string included: variables, functions, output and exit code are the same. No changed site prints the argument list of a failed or timed-out start, so no message text changes.
  3. A value that is not a text. The built texts raised `TypeError` from `shlex.quote` for a value such as a number or a path object in a ticket id, event type, detail, code or transition; `helper.text_arg` raises `TypeError` at the same point, before any process starts, with another message text (`expected a text argument, not <type>`; no caller reads the message). `None` and the empty string are the empty argument, as `shlex.quote` gave `''`.
  4. `Supervisor._bash_dispatch(bash_cmd, ...)` also takes a list of the text and its arguments. A plain text gives the argument list it gave before.
  5. A helper id with no row in `helpers.tsv` prints one warning line per id on fleetd's stderr and runs as its call site asks (the rule of 0.87.0, now also for `supervisor.py`). Every id in this release has a row.
  6. `supervisor.py` builds each helper environment through `helper.environ_with`, which gives the same names and values as the `{**os.environ, ...}` it replaces, in a new dict. It no longer calls `shlex.quote`.
  Nothing else differs: `fleetd/tests/test_helper_parity_supervisor.py` compares every start of the module (argument list, options, whole child environment) with a recording made from the release before, in four environments.
- **Helper kind.** `fleetd/worker_env.py` has a third kind, `helper`, built by the same builder as a worker and a sidecar. In this release it drops nothing in either mode of `FLEET_WORKER_ENV_MODE`: every helper gets exactly the environment it got before. Narrowing is not built; `docs/control-trust-debt.md` lists what it needs.
- **Names-only report, only with `FLEET_CONTROL_STATE_DIR` set.** `<control directory>/helper-env-report.json` (mode 0600; catalogue rows `helper-env-report`) lists per helper id the names its environment held and the names a narrowing by the worker lists and the helper's table row would drop. Names and rules, never a value. The names are noted in memory before the start, without waiting for a lock; the file is written after the helper has ended, only when a name is new, and a failed write is tried again only at the next new name (one stderr line with the file's name). No failure of it reaches a caller. With the setting unset nothing is noted and no file is written. It is a list to read, not a control.
- **Static rule.** `fleetd/tests/test_helper_env_static.py` fails when a fleetd module other than `helper.py` and `worker_env.py` copies the whole environment in a form the test knows (`os.environ.copy()`, `dict(os.environ)`, `dict(os.environ.items())`, `{**os.environ}`, `os.environ | {...}`, a comprehension over it, `copy.copy`/`deepcopy`, `x.update(os.environ)`, `env=os.environ`, or `os.environ` handed to `subprocess.*`, `os.exec*e`, `os.spawn*e` or `os.posix_spawn`; `os` and `environ` may be imported under another name). The count per module is in `fixtures/helper-env/whole-env-baseline.tsv`, which only shrinks: a count above its line fails, and a count below its line fails too until the line is lowered. It holds the fourteen copies in seven modules that were there before, and none for `supervisor.py`. Not seen, and said so in the test: the environment under another variable (`e = os.environ`), a copy made name by name, and a process started with no `env`.
- **With `FLEET_SCRIPT_ROOT` set.** Every helper of `supervisor.py` gets `CLAUDE_SKILLS_LIB=<root>/lib` in a copy of its environment (of all fleetd helpers only the shared-scripts check, `lib_sync.check`, is not told the root). The pipeline scripts fleetd starts itself from this module (`events.sh` for the verify-retry event, `merge-poll.sh`) and each sibling script they source are read from the root only; before, they ran from the root and read their siblings from the home folder. A data file is not: see the next item.
- **Still incomplete, and why.** "Every control-run script is read from inside the root" is not true. fleet-controller's own scripts (`fleet-detect.sh`, `fleet-dispatch.sh`, `fleet-reconcile.sh`, `fleet-feedback.sh`, `fleet-notify.sh`, `run-score-export.sh`, and `fleet-env-check.sh` and `lib-sync-check.sh`) are not in the root: fleetd runs them from its install folder, and they source pipeline lib files from the plugin folder beside their own or from the home folder, whatever the setting says. `fleet-notify.sh` reads `log-dir.sh` and `manifest-read.sh` there when it is sourced (0.89.0's note named `linear-api.sh`; that one is read only on a path that posts a tracker comment). **The event vocabulary is still the home copy:** `events.sh` takes the event vocabulary (`ticket-flow/workflow.json`) from a plugin layout beside its lib folder (`<lib>/../skills/ticket-flow/`, which a root does not have) and then from the home folder; it never reads the root's copy. So every `emit_event` of a control-run script (the verify-retry event, the gate-hold events and comments, the board driver, the emit of a flow trigger, `run_finalize`) checks the event name against the home copy, with no message, while `flow.sh` reads the root's `workflow.json`. The two copies can disagree: an event the root declares can be refused, and one it no longer declares accepted. `events.sh` is a pipeline file and is not changed in this release. `pipeline-postmortem.sh`, and `outbox-drain.sh` as `pipeline-finalize.sh` calls it, name the home folder literally. So the warning line at start, the env check's `SCRIPT_ROOT` `warn` row and the shared-scripts check with the setting set all stay; their text now names these readers instead of `supervisor.py`. `fleetd/tests/test_script_root_supervisor.py` holds the home-folder reads per helper in a list that only shrinks (scripts, and the JSON files `jq` is given, `ticket-flow/workflow.json` among them), and gives the two copies of the vocabulary different content to show which one decides.
- **Tests.** `test_helper_parity_supervisor.py` (42 sites over the twelve starting functions, four environments; `fixtures/helper-parity/sites-supervisor.json` was recorded from the release before, in a commit of its own; the list of starting functions is read from the code); `test_supervisor_helpers.py` (a replaced `subprocess.run` reaches every start in the three forms tests use; old text against constant text, real runs; the dry-run switch; the real libraries with positional arguments); `test_script_root_supervisor.py` (real processes, marked root, home and install copies of the real scripts); `test_helper_env_report.py`; `test_helper_env_static.py`. Two existing test files changed, one line each in substance: `test_detection_scan_env.py` read the scan's text as the last argument and now reads it as the third; `test_script_root_hold_pusher.py` asserted that the start-up notice names `supervisor.py` and now asserts that it names fleet-controller's own scripts. `fixtures/spawn-bypass/subprocess-baseline.tsv`: `supervisor.py` (12) is at zero and its line is gone. `fixtures/state-files/literal-baseline.tsv`: `worker_env.py` goes from 1 to 2, for the report's file name.
## fleet-controller 0.90.0 (2026-12-09) — decision ledger: content ids and the request, decision and void rules, as a library

fleet-controller only. **Library only: nothing in production imports the new modules, there is no setting, no route and no operator list.** **Not a security boundary:** fleetd and its workers are one Linux user; every record is `assurance: cooperative`. The record format of 0.88.0 is unchanged.

- **Content ids** (`fleetd/content_id.py`). `compute(ticket, type, scheme, sources, fetch)` builds the content record a decision is bound to. `plan-v1` (the plan files and every `notes.md` section; for `Session Log` and `Review Notes` the place and the heading line, not the text), `risk-v1` (the exact bytes of the one Regression Risk section, heading line included; its own rule, not the bash fingerprint; a second such section is a refusal), `question-v1` (one open question and its section), `adr-v1` (one ADR file). Each file is opened once through the hardened reader; the bytes of that one read give the hash, the stored copy and the text an operator is shown. A link, a FIFO, a file over 1 MiB, a file whose size or modification time changes during the read (best-effort), a heading twice or inside a code fence, a plan file name with a control, bidirectional or zero-width character: `CONTENT_UNREADABLE`. A file with a second hard link is read, with the warning line of `worker_file`. An empty directory is not part of an id. A display over 256 KiB: `CONTENT_TOO_LARGE_TO_SHOW`. A missing `notes.md` is not an empty one.
- **`plan-v1` is exact.** One appended byte changes the id, an `## Amendment #N` block included; there is no append allowance. One departure: the tick byte of a task-list item is hashed as a space, on bytes, outside code fences, in an openspec plan's top-level `tasks.md` and in the `## Completion Checklist` section of `simple-fix.md`. **The `simple-fix.md` case is pending the owner's confirmation**; changing it means a new scheme name, which costs nothing while no production code uses `plan-v1`.
- **It is not the bash plan binding.** `ticket-auto-pipeline/lib/plan-binding.sh` stays the pipeline's rule and is not changed. `fleetd/tests/test_content_id_compare.py` runs the real bash functions on a corpus, prints each difference and, for the tick rule, fails on one that `docs/decision-ledger.md` does not name (code fences, white space, which section, which file). For the risk text it only reports.
- **Known cost, not solved here.** The pipeline appends `## Verification #N`, `## PR Review #N` and `## Amendment #N` blocks to the plan, and dated entries at the end of `notes.md`, after an approval. Each changes a `plan-v1` id (the `notes.md` entries whenever the last section is a covered one). So does the first `## Review Notes` section, which the PR review phase adds. The evidence table is in the docs; the enforcement phase must route these writes or check against a frozen copy.
- **Facts from outside fail closed.** `merge-v1`, `epic-v1`, `directive-v1` and `position-v1` (provisional) are a table of fields. `compute` has no parameter for the facts and refuses without a control-side `fetch` function; no fetch function exists yet.
- **Stored copies.** Every hashed byte and the display text are written to `<root>/blobs/<sha256>` (0440) before the request record, which names them in `ext.blobs`. A file of that name with other bytes is never replaced (`BLOB_MISMATCH`). `python3 -m fleetd.ledger verify` now checks each named copy: `BLOB_MISSING` or `BLOB_MISMATCH`, exit 3; a copy no record names is a warning.
- **Rules** (`fleetd/decisions.py`). `create_request` (one open request per ticket and type; a new one names the old in `supersedes`; the same content and generation writes nothing; default life 72 hours), `void`, `record_decision` and `find_decision`. A decision passes ten checks in a fixed order under the writer's lock: `LEDGER_UNAVAILABLE`, `NOT_AUTHORISED`, `REQUEST_UNKNOWN`, `REQUEST_SUPERSEDED`, `REQUEST_USED`, `REQUEST_EXPIRED`, `ANSWER_INVALID`, `CLIENT_STALE`, `CONTENT_UNREADABLE`, `CONTENT_CHANGED`. Authorisation is first, so a caller who is not authorised gets the same answer for a request in any state and for none. A refused call writes nothing; after `CONTENT_CHANGED` the request works again when the bytes are as they were. A second call with the same request, operator and answer returns the first decision.
- **The operator check is the caller's function.** `authorise` must return exactly `True`. There is no operator list and no interface yet, so only tests record decisions.
- **`find_decision` takes the answer, and a later "no" always stands.** It reads a person's decisions for the ticket and type from the latest back, for every content id. A decision with another answer ends the search with `NO_DECISION`, whatever content it is for, at any assurance level, revoked or not: approve A, reject B, restore A is not approved. A revoked approval ends the search too. `minimum='enforced'` passes over a cooperative approval, never a rejection. A `policy` record satisfies a query only with `require_person=False`, and never against a person's "no". A `decision` record that does not agree with its request (also: after the request's void or expiry, or not later than it) stands for nothing.
- **Time.** Expiry uses the larger of the ledger's clock and its last record's time, so a clock set back after a later record does not open an expired request again. When the last record is more than 24 hours ahead, the clock is used and `ledger-clock-ahead` is logged. Known limit of that bound: a record ahead in time plus a clock set back can let an expired request take a decision; a time floor or an outside time source is handed to later phases.
- **Not new files only: `ledger.py` changes.** It gains the stored-copy check in `verify`, `Ledger.now()` and `Ledger.log()` (for the rule layer). Its append and read paths are as they were.
- **Tests:** `fleetd/tests/test_content_id.py`, `test_content_id_compare.py`, `test_decisions.py`, new cases in `test_ledger_tools.py` (which now holds all four modules to "no production import"). 131 hand-made mutants of the rule order, the lookup rules, the tick rule, the risk rule, the section and name rules and the copy check are all caught.
- **Docs:** `fleet-controller/docs/decision-ledger.md` (schemes, the evidence table, known differences from the bash binding, the rules, the requirements handed to later phases, the plan's criteria against tests), `docs/control-trust-debt.md`.

## fleet-controller 0.89.0 (2026-12-09) — the helper processes of the gate-hold and board-pusher modules go through the one call point

fleet-controller only. **`FLEET_SCRIPT_ROOT` unset: the helper starts of `gate_hold.py` and `pusher.py` equal the release before**, but for the differences listed under "With the setting unset". **Set: still a layout step, not a protection, and still incomplete: do not use it in production yet.** fleetd and its workers are one Linux user, so a worker can write the folder the setting names as easily as any other.

- **Moved.** Every helper start of `fleetd/gate_hold.py` (the gate probe, the manifest path lookup, the two tracker reads of the human-hold probe, the hold-released event, the two hold comments, the `needs-info` trigger, the hold question, the `needs-info` clear) and of `fleetd/pusher.py` (the board cursor calls, the driver's `apply`, the stalled-projection notice) goes through `helper.run_helper`. Options are handed on as given: no time limit is added, an environment that was not given is still not given, the call sites catch the same exceptions. `supervisor.py` follows in a later release.
- **Table.** `fleetd/helpers.tsv` has ten more rows (`manifest-path`, `tracker-read`, `tracker-comment`, `hold-released-emit`, `flow-needs-info`, `needs-info-clear`, `hold-question`, `board-cursor`, `board-driver`, `fleet-notify`); the `gate-check` row's time limit reads `60-120`. Markings only, as before.
- **With the setting unset: every difference from the release before.**
  1. Three `bash -c` texts that were built from values are now constants, and each value is an argument. The separators are unchanged (`;` in the first two, `&&` in the third).
     - `gate_hold.probe_human_answer`: was `source '<file>'; get_me` and `source '<file>'; get_comments '<ticket>'`; is `source "$1"; "$2" "${@:3}"` with the file, the function name and the ticket as arguments.
     - `gate_hold._emit_human_hold_released`: was `source '<file>'; emit_event '<ticket>' human-hold-released '{}'`; is `source "$1"; emit_event "$2" human-hold-released '{}'`.
     - `pusher._notify_stalled`: was `source <file> && fleet_slack_post <ticket> <folder> <message>`, each value quoted with `shlex.quote`; is `source "$1" && fleet_slack_post "$2" "$3" "$4"`.
  2. What follows from 1, found by running each old text and its constant for real with awkward values (spaces, quotes, `$`, backtick, glob characters, empty, leading dash, newline, `;`): (a) in the two `gate_hold.py` texts a single quote in the lib folder's path or in the ticket id ended the hand-written quoting, so the call failed or the rest of the value ran as shell text; it is now handed on as a value. Every value without a single quote gives the same function call, arguments and exit code as before. (b) The notice gives the same call for every value tried. (c) The file each text sources sees positional arguments of its own, where it saw none: `linear-api.sh` the file, the function name and the ticket; `events.sh` the file and the ticket; `fleet-notify.sh` the file, the ticket, the folder and the message. The sourced files read positional arguments at top level only behind a `BASH_SOURCE[0] = $0` guard, which is false under `bash -c`. The one real read is in `manifest-read.sh`, which `fleet-notify.sh` sources: it compares `$1` with `--self-test` before that guard, and `$1` is now the file's path, so nothing changes. (d) The detail text of a time-out (`get_me failed: ...`, `get_comments failed: ...`) names the new argument list.
  3. `probe_human_answer` checks its function name against `^[A-Za-z_][A-Za-z0-9_]*$` before a process starts. Its two names (`get_me`, `get_comments`) are written in the module and pass.
  4. A helper id with no row in `helpers.tsv` prints one warning line per id on fleetd's stderr and runs as its call site asks (the rule of 0.87.0, now also for these two modules). Every id in this release has a row.
  5. `pusher.py` no longer imports `shlex`.
  Nothing else differs: `fleetd/tests/test_helper_parity_hold_pusher.py` compares every start of the two modules (argument list, options, whole child environment, `null` where none is given) with a recording made from the release before, in four environments.
- **With the setting set.** The helpers of the two modules get `CLAUDE_SKILLS_LIB=<root>/lib` in a copy of their environment, whatever fleetd inherited. The gate probe gave its script no such name before, so the root's `gate-check.sh` read its sibling files from the home folder; it now reads the root's. The two helpers that are given a short list of names (the manifest path lookup, the hold question) gain this one name and no other. The stalled-projection notice runs `fleet-notify.sh` from fleet-controller's own `lib`, beside fleetd's code; it is not a script of the root and does not move. **Still a home-folder reader:** `fleet-notify.sh` (fleet-controller's own script, beside fleetd's code) sources `manifest-read.sh` and `linear-api.sh` from the checkout path beside itself or from the home folder and does not read `CLAUDE_SKILLS_LIB`, so the root does not reach those two files. Not changed in this release (the fix belongs to the `supervisor.py` release or the pipeline work).
- **Still incomplete.** The helpers of `supervisor.py` do not go through the call point yet, so the warning line at start, the env check's `SCRIPT_ROOT` `warn` row and the shared-scripts check with the setting set all stay; their text now names `supervisor.py` and `fleet-notify.sh`.
- **Tests.** `test_helper_parity_hold_pusher.py` (27 sites, 30 starts, four environments; `fixtures/helper-parity/sites-gate-hold-pusher.json` was recorded from the release before, in a commit of its own); `test_hold_pusher_helpers.py` (a replaced `subprocess.run` reaches every start of the two modules in the three forms tests use; old text against constant text, real runs; the function-name check); `test_script_root_hold_pusher.py` (real processes, instrumented root and home copies). No existing test file changed. `fixtures/spawn-bypass/subprocess-baseline.tsv`: `gate_hold.py` (9) and `pusher.py` (5) are at zero and their lines are gone.
## fleet-controller 0.88.0 (2026-12-08) — decision ledger: the record format and the chain, as a library

fleet-controller only. **Library only: nothing in production writes or reads a ledger, there is no setting, and fleetd creates no file.** **Not a security boundary:** fleetd and its workers are one Linux user, so a worker can rewrite a ledger and its head and compute the chain again. Every record says `assurance: cooperative`.

- **Record format, version 1, frozen** (`fleetd/ledger_format.py`). One canonical byte form per record (sorted keys, compact, ASCII, integers within ±2^53, no float); the reader refuses every other form of the same value. SHA-256 hashes with a domain prefix, never shortened: the record hash, and a content id that has the ticket and the type inside. The envelope and the field table of all twelve kinds are fixed now, also the eight kinds a later phase writes. A field outside a kind's table is refused; later data goes in the hashed `ext` object or in a generic `note` record, so no later phase needs a new version to add a field or a fact. `type`, `channel` and a void's reason are checked as lower-case words, not against a list, so a later word never faults a ledger. A reader tells kinds apart by `kind` alone, and a request's content id is computed again. The head file has its own version. `fleetd/tests/fixtures/ledger/v1-examples.jsonl` holds the examples, a test fails when the module's output for it changes by one byte, and a second set of tests holds every table and pattern as a literal.
- **Appends** (`fleetd/ledger.py`). One writer at a time: a lock in the process and a non-blocking file lock tried for at most 500 ms (`LEDGER_BUSY`, not a fault). One write, a sync, then the head file through a synced temporary file and a rename. A failure before the rename is cut back and the next append can succeed (`LEDGER_WRITE_FAILED`); after the rename the record stands, and a failed directory sync is reported as `LEDGER_WRITTEN_UNSYNCED`. When the head write fails and the cut-back fails too, the answer is `LEDGER_OUTCOME_UNKNOWN`: the record may be adopted at the next open, so the caller reads the ledger again before it retries. An error from `close` never undoes a record. `ext` keys that start with `_` belong to the writer (`_clock_back`) and are refused from a caller (`EXT_KEY_RESERVED`). Ledger files are numbered from `000001` with no gap. A root that is a link is refused and nothing is made; a lock file that cannot be opened is its own fault, not "busy".
- **States at open.** Records after the head whose chain verifies mean a lost head write: the head is moved forward with one log line. A ledger behind its head, another hash at the head, another ledger id, a changed, missing or reordered record, a torn last record, a missing or malformed head, a second file that does not start with a segment record and an unknown format version are faults: every append is refused with `LEDGER_UNAVAILABLE`. Nothing repairs a fault yet.
- **Two read-only commands.** `python3 -m fleetd.ledger verify --root DIR` (exit 0, or exit 3 with one line that names the file, the line, the `seq` and a code) and `show --root DIR --ticket … --type … --scheme … --content-id …` (the latest matching decision as one JSON line; exit 1 none; exit 3 the ledger does not verify). Both take no lock and write nothing, read the head before the files (so appends in between never look like a ledger behind its head) and read the files in pieces. An unexpected error is exit 3, never exit 1.
- **Tests.** Tampering as control (a changed byte, a forged append, a removed record, two swapped), "no space", a cut-off tail, a torn record, a writer that dies between the record and the head (a real child process), another process holding the lock, several real processes appending while readers loop, an I/O error at each sync point, the write shape through a recording wrapper, and a scan that fails when any other module imports the ledger. Not testable here: a real power cut.
- **Not in this release.** Content ids of plans, the request and decision rules and stored copies of approved bytes (next); a decision interface, operator identity, an outside anchor, repair and roll-over (later phases).
- **Docs.** `fleet-controller/docs/decision-ledger.md`.

## fleet-controller 0.87.0 (2026-12-08) — one call point for fleetd's helper processes, and an optional script root

fleet-controller only. **`FLEET_SCRIPT_ROOT` unset: the helper starts equal the release before**, but for the differences listed under "With the setting unset". **Set: a layout step, not a protection, and incomplete in this version: do not use it in production yet.** fleetd and its workers are one Linux user, so a worker can write the folder the setting names as easily as any other. It prepares the later step that runs them as two users.

- **One call point.** `fleetd/helper.py`: `run_helper(helper_id, argv, **options)` is `subprocess.run` with every option handed on as given (no time limit added, no extra process), and `run_helper_group` serves the two sites that start a process group themselves (`router_step.run_group`, `lib_sync.check`). The helper starts of `orchestration.py`, `phase_dispatch.py`, `preamble.py`, `router_step.py`, `lib_sync.py` and `__main__.py` go through it. `post_dispatch.py` starts no process of its own. `gate_hold.py`, `pusher.py` and `supervisor.py` follow in later releases.
- **A table of helpers.** `fleetd/helpers.tsv`: one row per helper id (script, zone, credential groups, names added, working directory, today's time limit, worker-zone files read and written). The zone and the groups are markings; nothing is routed or narrowed by them yet. The table lookup and its warning are bookkeeping: a table that is missing or malformed, or a stderr that cannot be written, never stops, delays or changes a helper.
- **With the setting unset: every difference from the release before.**
  1. A helper id with no row in `helpers.tsv` prints one warning line per id on fleetd's stderr and runs as its call site asks. Every id in this release has a row.
  2. `fleet-env-check.sh` prints one more row, `SCRIPT_ROOT|info|unset`.
  3. Three `bash -c` texts are now constants and the value is an argument: `orchestration.run_worktree` (the function name from the dispatch table, now `"$1"`), `phase_dispatch.resolve_ticket_type` and `resolve_ticket_complexity` (the lib folder, now `"$2"` / `"$3"`). What follows from that: (a) a lib folder path that holds a double quote, a dollar sign or a backtick now works, where it broke the text before; (b) the file each text sources sees more positional arguments than before (`worktree.sh` sees the function name as `$1`; `manifest-read.sh`, `ticket-dir.sh` and `notes-parse.sh` see the lib folder after the ticket id); (c) the detail text of a time-out names the new argument list.
  4. `run_worktree` runs a function only when its name from the table matches `^[A-Za-z_][A-Za-z0-9_]*$`. Any other value is refused before a process starts (step result `failed`, "function name refused"); before, a value of more than one word ran as a command with arguments. The table's one value, `release_worktree`, is not affected.
  Nothing else differs: `fleetd/tests/test_helper_parity.py` compares every moved call site's argument list, options and whole child environment with a recording made from the release before.
- **`FLEET_SCRIPT_ROOT`** (unset by default). An absolute folder laid out like the synced skills folder: `lib/`, `ticket-flow/` (with `dispatch-table.json`) and `ticket-detect-resume/`. With it set: the one lookup (`helper.script_lib_dir`, which `phase_dispatch.ticket_auto_lib_dir` now wraps) answers `<root>/lib` and looks nowhere else; `ticket_flow_script`, `detect_resume_script_path` and `dispatch_table_path` answer inside the root and ignore `FLEET_TICKET_FLOW_SH`, `FLEET_DETECT_RESUME_SCRIPT` and `FLEET_DISPATCH_TABLE`, with no fallback to the checkout; every helper started through the call point gets `CLAUDE_SKILLS_LIB=<root>/lib` whatever fleetd inherited. fleetd's own environment is not changed, so a worker's is not either.
- **Start-up refusal** `SCRIPT_ROOT_UNUSABLE` (`__main__.script_root_gate`; the env check has the same as a `SCRIPT_ROOT` `fail` row): the root is not absolute, is not a folder, lacks one of the three folders or the dispatch table, or is not a plain path. A root reached through a symbolic link, or written with `.` or `..`, is refused, not resolved (the stricter of the two choices); so is a `lib/`, `ticket-flow/` or `ticket-detect-resume/` that is itself a link.
- **Incomplete in this version: do not use it in production yet.** The helpers of `gate_hold.py`, `pusher.py` and `supervisor.py` do not go through the call point yet. With the setting set they run the root's script (their lookups answer inside the root) but keep today's environment, so that script finds its sibling files in the home folder: a mixed copy. So fleetd still runs its shared-scripts check (`lib_sync.check`, unchanged and not told the root) to keep the home copy in step, prints one warning line at start, and the env check's `SCRIPT_ROOT` row is `warn`. The release that moves the last module removes the warning and turns that check off. Two pipeline scripts also name the home folder literally whatever the setting says: `pipeline-postmortem.sh`, and `outbox-drain.sh` as `pipeline-finalize.sh` calls it; they change with the later pipeline work. Nothing copies a release into the root: the operator does.
- **Tests.** `fleetd/tests/test_helper_parity.py` (28 sites in four environments: no `CLAUDE_SKILLS_LIB`, one inherited, one empty, and without the tests' strict switch; `fixtures/helper-parity/sites.json` was recorded from the release before); `test_helper_patch_canary.py` (a test that replaces `subprocess.run` or `subprocess.Popen` by the global name, the module attribute or the string path still reaches a moved call; the function-name refusal); `test_helpers_table.py` (the table, and the bookkeeping with a missing table and a closed stderr); `test_script_root.py` (real processes: with the setting set, a script of the same name in the home folder is not run). `fixtures/spawn-bypass/subprocess-baseline.tsv`: the four moved modules are at zero, `helper.py` has the one `subprocess.run`.

## 0.196.0 / fleet-controller 0.85.0 (2026-12-08) — with the control directory set, the board cursors move there and a worker no longer drains its own outbox

fleet-controller and ticket-auto-pipeline. **`FLEET_CONTROL_STATE_DIR` unset: nothing changes.** **Set: this is still a layout, not a protection** (fleetd and its workers are one Linux user).

**What changes with the setting set.**

1. **A fleetd worker's tracker updates wait for fleetd.** The outbox drain that runs at every `flow.sh` exit does nothing inside a fleetd worker. fleetd's pusher is the one projection for that ticket: every 45 seconds by default (`FLEET_BOARD_PUSHER_INTERVAL` still wins), and once when fleetd records the worker's exit. So a card can be up to one interval behind the pipeline while a worker runs. A `flow.sh` call fleetd makes itself still projects at once; a person's own command does when its shell has the setting (see "A command run without the setting").
2. **The board cursors and their locks are in the control directory.** The outbox and its origin sidecar stay in the log directory.
3. **Both plugins must be upgraded together.** fleet-controller 0.85.0 needs ticket-auto-pipeline 0.196.0 (`requires.tsv`); with the setting set, fleetd refuses to start on an older pipeline (`PIPELINE_TOO_OLD`), because an older `board-cursor.sh` would keep a second cursor beside the outbox.

- **Cursor left by an earlier version.** A board with no cursor in the control directory starts at the cursor beside the outbox when there is one, never at the origin sidecar or the outbox tail. `board-cursor.sh adopt` (new CLI subcommand; both drains call it under the cursor lock) writes that position as the control cursor once; after that the file beside the outbox is never read, whatever is written to it. It is left where it is. It is read as data: a symbolic link, anything that is not a regular file, and a file over 4096 bytes are refused, and the board is then skipped (one stderr line per pass) until a person removes the file; a position above the outbox tail is cut to the tail. Only the last path component is checked.
- **A command run without the setting.** It cannot see the cursors in the control directory. For a ticket born in this layout it would find no cursor, start at the origin and send the ticket's whole history to the tracker again; a tracker failure in the middle would leave the card in an old column until the next event. So fleetd writes a marker at start, `$REPOS_ROOT/.ticket-auto/projection-by-fleetd`, and an outbox drain that runs without the setting and finds it drains nothing (one stderr line, exit 0); fleetd's pusher projects the event at its next pass. Set `FLEET_CONTROL_STATE_DIR` in that shell for an immediate drain. Only the marker's existence is read and it names no path. It is in a directory a worker can write: a forged marker only stops a person's immediate drain, and a removed marker gives back the replay. A fleetd that starts without the setting removes it. A deployment that never set the setting has no marker; its drain is unchanged. An older pipeline does not know the marker.
- **A control setting that is not absolute.** `board-cursor.sh` and the drain read and write no cursor (exit 13, one stderr line that names the setting). They never fall back to the log directory.
- **Pusher.** `supervisor.board_pusher_interval()`: the given `FLEET_BOARD_PUSHER_INTERVAL`, else 45 with the setting set, else 300 as before. `Supervisor._board_pusher_exit_pass` runs `pusher.drain_ticket` for each ticket whose worker exit was recorded (reap and fleet kill). It is the last call of `_reap_children`, after the orphan reconcile and the restarts, with no lock held and a budget of 10 seconds per reap; tickets not reached wait for the periodic pass (one stderr line). It costs one file read when the cursor is at the outbox tail. A fleetd that cannot load its pusher or hold module is refused at start with the setting set (`PROJECTION_UNAVAILABLE`, also a failing env-check row). It does nothing without the setting. With the setting set, a board that has nothing pending and no cursor gets its start point written once, so later passes skip it without a process.
- **Staleness and dead letters.** `detect_outbox_staleness` reads the control cursor (or the one beside the outbox while no control cursor exists). The wait for the pusher is far below its threshold (3600 seconds by default) and is not reported. The attempt count that leads to a dead letter counts failed driver calls only, never a wait. With the setting set, at most one attempt is counted per 300 seconds for a ticket and board (`failed_at` in the cursor), so five failed attempts (`FLEET_BOARD_MAX_ATTEMPTS`) still need about 25 minutes of a tracker outage at the 45 second interval. Without the setting every failed call counts, as before.
- **Notifier marks.** The outbox drain was the one worker-side caller of the notifier (the dead-letter notice). With the drain doing nothing in a fleetd worker, no script a worker runs writes a notifier mark when the setting is set. Without the setting that path is as before.
- **Tests.** `ticket-auto-pipeline/lib/tests/test-board-cursor-control.sh`, `fleet-controller/fleetd/tests/test_pusher_split.py`; added cases in `test-fleet-detect-outbox-staleness.sh`; `test_state_layout.py` now shows the cursor first appearing in fleetd's reap step, in the control directory.

## 0.195.0 / fleet-controller 0.84.0 (2026-12-08) — a control directory and a per-ticket exchange directory, behind one setting

fleet-controller and ticket-auto-pipeline. **Unset, nothing changes.** **Set, this is a layout, not a protection:** fleetd and its workers are one Linux user, so a worker can still read and write the control directory. It prepares the later step that runs them as two users.

**Three things to know before you upgrade.**

1. **Layout, not protection.** While fleetd and its workers are one Linux user, a worker can write every directory named here. What stays forgeable is listed below ("What stays forgeable with the setting set").
2. **One change with no setting set** (it is the 0.84.0 entry below, shipped in the same release): fleetd no longer writes through a symbolic link or a FIFO at the name of the pipeline log, the heartbeat log, `runs.jsonl` and its lock, or the log-dir anchor, and no longer reads a ticket manifest, the Stop hook's record or a worker's output capture through one. A refusal is one line on fleetd's stderr (the file fleetd's output goes to, `fleetd.log` in the usual start script): `fleetd: <what> refused (<reason>): <path>`, with a reason of `link`, `not-regular`, `oversize`, `malformed`, `wrong-type`, `bad-name` or `error`. It is printed once per file and reason for the life of the process, the loop goes on, a refused read counts as "nothing there" and a refused write is skipped. A deployment that keeps a symbolic link at one of these names has to replace it with a real file, or make the directory itself the link. A file with a second hard link is read and written as before, with one warning per file (`fleetd: warning: <path> has a second hard link; the write goes on`). So a snapshot of a logs or tickets directory made with hard links (`cp -al`, rsnapshot) costs nothing. The link count is a best-effort check against accidents and never a protection: it can change between the check and the write. What stops a user from hard-linking a file they do not own is the kernel setting `fs.protected_hardlinks=1`.
3. **With the setting set:** there is no migration yet (a later release brings it; use the setting on a new deployment only); going back is not symmetric (what fleetd wrote to the control directory is not read after the setting is removed); a person's shell needs the same settings to see fleetd's queue and registry; and the Stop hooks' lookup in fleetd's store, which runs inside the worker, will not work as it is once workers are a second Linux user.

- **Settings.** `FLEET_CONTROL_STATE_DIR` (fleetd's own files: the store, the queue, the fence, the run registry, exit records, the notifier's marks), `FLEET_WORKER_EXCHANGE_DIR` (one directory per ticket for the files a worker and fleetd hand to each other) and an absolute `FLEET_PIPELINE_LOG_DIR`. All three are needed together. With the first set, that directory is the state directory for fleetd, for every script fleetd runs and for a fleet script a person runs with the same setting.
- **fleetd refuses to start** when the control setting is set and: it is not absolute; the exchange setting is unset or not absolute; the log dir setting is unset or not absolute; the control directory is inside `REPOS_ROOT` (the environment, else the project's `CLAUDE.md`, as the env check reads it), the log dir or the exchange directory, or one of them is inside it, or it is inside the workers' scratch directory, the fleetd workspace or the state directory used before (`ROOTS_NESTED`); the control directory exists and is a symbolic link, belongs to another user or can be written by its group or by others, or its parent can be written by another user and is not sticky (`CONTROL_DIR_UNSAFE`; a control directory made under a umask of 002 is refused: `chmod 700` it); the kernel setting `fs.protected_hardlinks` is not 1 or cannot be read (`HARDLINKS_UNPROTECTED`); the state directory used before has a store, a spawn queue, a fence, a run record, a last-generation record, a post-dispatch record or a `kill-requests` directory and the control directory has none, or cannot be read (`NOT_MIGRATED`; when `FLEET_STATE_DIR` already names the control directory the workspace is examined in its place; the files are read so that a deployment with `FLEET_STORE_ENABLE=false` is seen too; an existing deployment is not migrated by this release: unset the setting); the installed ticket-auto-pipeline is below the minimum in `requires.tsv` (0.195.0) or not installed; or `FLEET_BOARD_PUSHER_ENABLE=false`. Each reason is one stderr line with a code and the setting's name, never a value, and gate-stop code `FLEETD_CONTROL_STATE_REFUSED`. `FLEET_STARTUP_ENV_CHECK=false` does not skip it. `fleet-env-check.sh` shows the same reasons as `CONTROL_STATE` fail rows (from the same function), `info` when unset, and a warning for an exchange setting without the control setting. The Slack notice of a refusal is sent once per set of reasons, not at every restart: its "already sent" mark is kept in the state directory used before, because the control directory may not exist yet.
- **The anchor is not read by fleetd with the setting set.** The log dir is the setting alone; `$REPOS_ROOT/.ticket-auto/log-dir` is a file a worker can write. The env check still compares the anchor with fleetd's log dir, because a router a person runs by hand reads the anchor.
- **Exchange directory** (`fleetd/exchange.py`). `<exchange root>/<ticket>/` holds `gen<N>-hook.json`, `pinger-stop`, `watchdog-stop` and `bgpids.txt`. fleetd makes the ticket's directory (0700) before it starts a worker and removes a hook record that is already there for that generation. When it records a worker's exit it reads the record of that ticket and that generation only, through a directory descriptor, keeps the last message as text (4000 characters), stores it as `<control directory>/<ticket>-gen<N>-hook.accepted.json` (0600) and removes the exchange file. The copy is always written, `{}` when there was no record or nothing to keep, and the first one wins: a record that appears in the exchange directory after it is removed unread, and a second read returns the stored copy. Before a worker starts, fleetd also removes a stored copy left for the same generation number. A record that is a link, is a FIFO, is over 1 MiB or is not a JSON object is removed and reported in one line. A ticket directory that was replaced by a link is refused, and nothing is read, written or removed through it.
- **Pipeline side (0.195.0).** fleetd sets `FLEET_WORKER_EXCHANGE_DIR` and `FLEET_CONTROL_STATE_DIR` for a worker only when its control directory is set; an inherited exchange setting never reaches a worker. `hooks/stop-capture.sh`, `hooks/stop-failure.sh`, the stop files and the background ledger of `lib/spawn-helper.sh` use the ticket's exchange directory only when both settings are absolute paths, and the paths used before otherwise: the exchange setting alone is read by nothing. `stop-capture.sh` now writes its record to a temporary name and renames it (with and without the settings), so fleetd never reads half a record. The record's mode is the one a plain create gives (0666 less the umask), and an existing record keeps its mode. `hooks/stop-failure.sh` then appends to the pipeline log in the log dir fleetd exports. A worker's `FLEET_STATE_DIR` is the control directory, where the fence and the run registry are.
- **Fixed with it.** `fleet_stop_background` no longer runs `touch ""` when no stop-file path resolves (one stderr line per file instead), makes the ticket's exchange directory when absent (0700), refuses a ticket directory that is a link (one stderr line, as fleetd's own writer does), leaves a link or an existing file at the name alone and creates the file with `noclobber`. `_worker_stop_file` never prints an empty path. The notifier's state directory has no fallback: with the control setting set and not usable, `_fleet_notify_state_dir` returns 1 and the notice is not sent, so two processes cannot keep two sets of "already sent" marks. This is not silent: one stderr line names the setting (never a value), and the env check's `CONTROL_STATE` row fails and says that the notifier sends nothing. The log-dir rule has one copy (`control_state.resolved_log_dir`); the supervisor's helpers call it.
- **Pidfile.** With the setting set, the default pidfile is `<control directory>/fleetd.pid`; `FLEETD_PIDFILE` and `--pidfile` still win. Before fleetd takes the lock it probes, read-only, the places a fleetd without the setting uses (`$TICKET_TMP_DIR/fleetd.pid`, `/tmp/ticket-auto-<euid>/fleetd.pid`, the legacy `/tmp/fleetd.pid`) and refuses to start while one is held. Without the setting the pidfile is where it was.
- **Scratch directory, named owner and group** (`TICKET_TMP_OWNER_UID`, `TICKET_TMP_GROUP_GID`; `lib/ticket-tmp.sh` and fleetd's `phase_dispatch.ticket_tmp_dir`, one table for both). For the later two-user layout; leave them unset. Both unset: nothing changes. Both set, as numbers: `TICKET_TMP_DIR` must be set, the directory is never created, and it is accepted only with exactly that owner, that group and mode `2770`. One without the other is refused. `ticket_tmp_trusted` still wants a regular file, not a link, with no group or other write, and then also accepts a file of the named owner. The cases that need a second Linux user are written down and skipped ("second user, Phase 6").
- **Not moved yet.** The board cursors stay beside the outbox; they move in a later step. The two path settings are not in `features.json`, whose drift gate holds boolean and enum settings only; they are documented in `fleet-controller/README.md` and `fleet-controller/CLAUDE.md`.
- **Whole-cycle layout test** (`fleetd/tests/test_state_layout.py`). One worker cycle with real processes (start gate, spawn, a worker that runs the pipeline's stop-file and ledger code, records a gate hold, drains its outbox and runs the Stop hook, then the reap, the hold intake and the stop files), with the setting set and unset. Set: every file under the control directory is a control file of the catalogue and none first appears in the worker's step; every exchange file is in the ticket's own directory; the old state directory stays empty. Two exceptions are named in the test: the worker's output capture (fleetd creates the file, the content is the worker's) and the store's two write-ahead side files, which a reader creates. It found one file the catalogue did not list (`.<ticket>-outbox.lock`), now a row.
- **Store read-only spike** (`fleetd/tests/test_store_readonly_spike.py`, skipped as root). A reader that cannot write the store's directory can read fleetd's write-ahead store while fleetd has it open, also during a write and after fleetd was killed; after a clean stop it cannot (the reader would have to create the side files), and `immutable=1` is no way out because it does not see a running fleetd's commits. No code follows from this yet.
- **Debt list.** `fleet-controller/docs/control-trust-debt.md` section 8: the rule "control never reads, parses or sources a file in the scratch directory" and every place that breaks it today.
- **What stays forgeable with the setting set.** Everything a worker can write as the same user: the control directory itself (store, fence, registry, accepted copies, queue); another ticket's exchange files; its own hook record, as often as it likes before it exits (the text feeds the exit record, a log tail and notice text, and no decision); the pipeline log, manifests, outbox, `notes.md`, the plan, `runs.jsonl`; liveness. A worker can also read fleetd's environment from `/proc`.
- **Upgrade.** Update both plugins, start one new session so the scripts sync, restart fleetd. Nothing to do when the setting stays unset. Rollback with the setting set: unset it and restart; state written to the control directory in between is not copied back.
- Tests: `fleetd/tests/test_state_layout.py`, `test_store_readonly_spike.py`, `test_scratch_dir_cases.py`, `test_exchange.py`, `test_control_state_refusals.py`, `test_control_state.py`; `lib/tests/test-fleet-control-dir.sh`, `test-fleet-intervene.sh`, `test-fleet-env-check.sh`; `ticket-auto-pipeline/lib/tests/test-worker-exchange.sh`, `test-worker-hooks.sh`, `test-ticket-tmp.sh`.

## fleet-controller 0.84.0 (2026-12-08) — fleetd reads and writes worker-zone files through one hardened module

fleet-controller only. **This part applies with no setting.** It is not a protection yet: fleetd and its workers are one Linux user, so a worker can still replace a parent directory, write the same lines fleetd writes, or change a file between two reads. What it removes: a symbolic link or FIFO planted at the file's own name that makes fleetd write into, read from or block on another file. The module carries fleetd's **writes** to worker-zone files and **these reads only**: the ticket manifest, the Stop hook's record, the worker output capture and the trace-context tail check. fleetd's other reads of worker-zone files are plain reads still (listed below).

- **`fleetd/worker_file.py`.** Writer (`append_line`, `write_atomic`, `create_new`, `open_lock`) and reader (`read_one_shot`, `read_json`, `read_tail`). A file name is opened relative to a directory descriptor with `O_NOFOLLOW`. A write target must be a regular file. A read target must be a regular file; the open cannot block on a FIFO; a one-shot file has a size limit (1 MiB) and an append log is read as its last 8 MiB. JSON is parsed as data and its top-level type is checked. Every function returns a result with a reason code and never raises.
- **Behaviour that changes with no setting: refused writes.** fleetd's lines in the pipeline log (worker exit, trace context, gate, post-dispatch, board projection and observer finding lines), its heartbeat line, the `runs.jsonl` cost record and its lock, and the anchor write no longer follow a symbolic link at the file name. A refused write is skipped, one line `fleetd: write refused (<reason>): <path>` goes to stderr once per distinct case, and the reap and main loop go on. A file with a second hard link is read and written as before, with one warning per file (`fleetd: warning: <path> has a second hard link; the write goes on`). So a snapshot of a logs or tickets directory made with hard links (`cp -al`, rsnapshot) costs nothing. The link count is a best-effort check against accidents and never a protection: it can change between the check and the write. What stops a user from hard-linking a file they do not own is the kernel setting `fs.protected_hardlinks=1`. An ordinary file gets the same bytes, the same file mode and the same create-when-absent behaviour as before; a missing directory stays silent, as before. A log directory that is itself a symbolic link works as before: only the last name is guarded.
- **Behaviour that changes with no setting: refused reads.** The ticket manifest (the gate-pass confirmation and the supersede check), the Stop hook's record and the worker output capture are read through the reader. A link, FIFO, device or directory at the name reads as "nothing" (a manifest that is a FIFO can no longer block the hold reconcile; the ticket is then not confirmed). A hook record or manifest over 1 MiB, or one that is not a JSON object, reads as nothing. An output capture larger than 8 MiB is read from its tail: the final `result` frame and the phase-result block are still found. When that tail holds no whole line (one JSON envelope larger than 8 MiB) the whole file is read, up to 64 MiB, so the text and the cost are what they were before; over 64 MiB the capture reads as nothing and one line says so. Bytes that are not UTF-8 no longer raise in these reads. Every refused read is one stderr line (`fleetd: manifest read refused (<reason>): <path>`, and the same for `hook record read` and `capture read`); a file that is simply absent prints nothing.
- **Tripwire.** `fleetd/tests/test_state_files_static.py` fails on a bare `open(log_file, 'a')` (or `runs_file`, the anchor, a log or exchange directory path) in a fleetd module.
- **Plain reads that remain (debt for Phase 4, listed in `fleet-controller/docs/control-trust-debt.md` section 9).** The pipeline-log readers in `supervisor.py`, `gate_hold.py`, `orchestration.py` and `phase_dispatch.py`, the heartbeat and activity logs, the outbox, the anchor read, the worker's env file, and every read and write a bash script makes (the manifest and feedback writes among them). A link or FIFO at one of those names is still followed or blocks.
- **Only the last path component is guarded.** A parent directory that is a link, or that a worker swaps, is followed. That, and the other items that must be closed before workers run as a second user, are the named list in `control-trust-debt.md` section 10.
- **What stays forgeable.** Everything named under 0.83.0 and in `fleet-controller/CLAUDE.md`: the pipeline log, heartbeat and activity logs, manifests, outbox, `notes.md` and the plan stay worker-written inputs to control decisions; fleetd's own lines in the pipeline log can be written by a worker too; liveness can be faked; a worker can write a merge observation into `runs.jsonl`.
- Tests: `fleetd/tests/test_worker_file.py`, `fleetd/tests/test_worker_file_sites.py`.

## fleet-controller 0.83.0 (2026-12-08) — state file catalogue and one path resolver; nothing moves

fleet-controller only. **Layout only, not a protection, and no file moves.** fleetd and its workers are still one Linux user, so a worker can write every directory named here. No new setting is read: `FLEET_CONTROL_STATE_DIR` and `FLEET_WORKER_EXCHANGE_DIR` have no effect in this release.

- **Catalogue.** `fleetd/state_files.tsv`: one row per state file name pattern (kind, pattern, zone, where it is today, writer, read rule), for the files fleetd, the fleet scripts and the pipeline scripts keep in the state directory, the log directory, the scratch directory and under `REPOS_ROOT`.
- **Completeness test.** `fleetd/tests/test_state_files_complete.py` scans the code of fleet-controller and ticket-auto-pipeline for file names built from the state directory. A name with no catalogue row and no row in `fixtures/state-files/uses.tsv` fails and is named. Limit: a state directory held under another variable name is not seen.
- **Names test.** `fleetd/tests/test_state_files_static.py` counts the state file names left in each fleetd module outside the resolver. The baseline may only go down.
- **Resolver.** `fleetd/control_state.py` (`control_root`, `exchange_root`, `exchange_dir`, `log_dir`, `path(kind, …)`), and in bash `_fleet_control_dir`, `_fleet_control_dir_or` and `_fleet_exchange_dir` in `lib/fleet-config.sh`. Both return today's directory, as given. The branch for a separate control directory is written and tested in both languages against one case table, and stays off (`control_state.LIVE`, `_fleet_control_state_live`) until the start-up checks for a half-set configuration exist.
- **Callers.** The stop files, the hook record read, the default pidfile, the pusher's cursor peek and lock, `_fleet_stop_file` and the notifier's sidecars build their paths through the resolver. Each path is the same as before; tests record the old expressions and compare.
- **Changed where the log directory is not the state directory** (follow-up to 0.81.0; the same rule: unchanged when the two are one directory). The store's projection (`Store.ingest_workspace`) sweeps the log directory, so it sees the real logs and no stray ones, and `_foreign_run_for_tid` reads `<log dir>/<tid>-activity.log`. The database stays in the state directory. A store that was filled from the state directory would keep those rows beside the real ones, so at start-up fleetd rebuilds the projections once from the log directory when any recorded source file is outside it, and prints one line. Only the tables derived from the logs are dropped; tickets, workers, holds and phase runs are kept. With one directory the store is not asked and nothing is rebuilt.
- **Worker environment list.** `fleetd/worker_env_settings.txt` gains the two setting names, because a fleet script now names them. In `allowlist` mode a worker gets them when fleetd's environment holds them; nothing reads them.
- **Recorded, not fixed** (both only where the log directory is not the state directory). The observer reads the phase contract and the exit record from its log directory, while fleetd writes both in the state directory, so the observer does not find them. The pipeline writes `runs.jsonl` beside the pipeline log, while fleetd appends its cost events to, and runs the merge poll and the score export on, `<state dir>/runs.jsonl`: two files.
- **Not changed.** Every file's place and name, every setting, the pipeline-side scripts (`spawn-helper.sh`, `stop-capture.sh`, `board-cursor.sh`), worker adoption and the kill ladder.

## fleet-controller 0.82.0 (2026-12-08) — one builder for the worker environment, with an allow-list mode

Trusted control plane, Phase 2, pull request 2. fleet-controller only. Structure for a later phase, not a security boundary: fleetd and its workers are still one Linux user, so a worker can still read fleetd's environment from `/proc`, the credential files under `HOME` and the control state. **With no new setting, a worker's environment is the same as before**: the recorded environments of 0.80.0 match with no change.

- **`fleetd/worker_env.py`.** The environment block of `spawn_worker` moved here: `build(kind, mode, environ, fleet_values, extra_env)`. The supervisor collects the values fleetd sets; the module owns the start set, the order and the never-list.
- **`FLEET_WORKER_ENV_MODE`** (`inherit` default, `allowlist`). In `allowlist` mode a worker gets only exact listed names: base and network names, every catalogued setting, the settings the worker-side scripts read (`fleetd/worker_env_settings.txt`, generated by a scan and held current by a test), and the groups `model`, `github`, `tracker`, `telemetry`, `verify` and `toolchain`. There is no prefix pass. An unknown value reads as `inherit`, with one log line and a warning row; it never stops fleetd and its value is not printed.
- **`FLEET_WORKER_ENV_ALLOW`.** Project names for `allowlist` mode, separated by spaces or commas. Read from fleetd's environment, so a change needs a restart.
- **Never-list** (`allowlist` mode). The notifier, dashboard and fleetd token names, fleetd's telemetry header setting, and the loader names (`LD_PRELOAD`, `LD_LIBRARY_PATH`, `PYTHONPATH`, `BASH_ENV`, `NODE_PATH` and others) never reach a worker's environment, whichever source names them: a list, the operator list, or a phase's own values. `NODE_OPTIONS` is on no list and can be added by the operator.
- **Not removed.** A worker still gets the GitHub, tracker and model credentials, the UAT test password and the telemetry header value under its standard name. The exporter and the observer get fleetd's whole environment in both modes.
- **Report.** `<state dir>/worker-env-report.json` (mode 0600, both modes): each name of fleetd's environment that `allowlist` drops, with the rule. Names and rules only.
- **Env check.** Rows `WORKER_ENV_MODE` and, in `allowlist` mode, `WORKER_ENV_PREFLIGHT` (`git --version`, `gh auth status` and the worker binary's `--version` with exactly the names a worker would get). Warnings at most.
- **Catalog.** `features.json` has `FLEET_WORKER_ENV_MODE`.
- **Rollout.** Stay on `inherit`, read the report beside a real run, add project names, run the env check, try one ticket with a verify phase in `allowlist` mode. Known limits: a name a script reads with no default is not on the generated list; `LD_LIBRARY_PATH` cannot be passed in `allowlist` mode; a worker has no notifier token there, so a worker-side script cannot post a notice itself (whether fleetd then sends each such notice is not yet checked on a live run).
- **Maintainers.** A worker-side script that reads a new environment name fails `fleetd/tests/test_worker_env.py` until `python3 fleet-controller/fleetd/worker_env.py regen` is run; the regenerated file ships with fleet-controller, so it needs a fleet-controller version bump. A newer pipeline with an older fleet-controller can read a name the list does not hold yet: in `allowlist` mode the report shows it as `unlisted`.
- **Details.** A Bedrock or Vertex credential name is not in the `model` group and goes on the operator list. An operator list that holds `=` is not used at all. The preflight passes the environment to each command as its environment, never on a command line. A failure in the report or its log lines never costs a spawn.

## fleet-controller 0.81.0 (2026-12-08) — fleetd reads and writes the pipeline log in the log directory

fleet-controller only. No new setting.

- **What was wrong.** `fleetd/supervisor.py` built a ticket's pipeline log path as `<state dir>/<tid>-pipeline.log` at ten places and scanned the state directory for `*-pipeline.log` at two more, while the workers, the scripts fleetd runs, the board pusher, the exporter and the observer use the resolved log directory (an absolute `FLEET_PIPELINE_LOG_DIR`, else the `$REPOS_ROOT/.ticket-auto/log-dir` anchor, else the state directory). Where the two directories differ, fleetd read nothing and appended its own lines to a stray file in the state directory.
- **The fix.** One helper, `_pipeline_log_path(state_dir, tid)`, builds the path from the resolved log directory, and `_pipeline_log_tids(state_dir)` lists the tickets that have a log there. Every reader and writer in `supervisor.py` uses them: `_append_pipeline_log_line`, the two run-id readers, the gate-held notice and question, the terminal check, the human-hold reader, the foreign-run check, `GET /workers/<tid>`, the gate-stop finalize in phase dispatch, the hold reconcile pass and the two hold intake passes.
- **Who sees a change.** Only a fleetd whose log directory is not its state directory. There, the terminal check, the exit annotations (`META|worker-exit` and the other lines fleetd appends), run-id lookup for cost events, hold intake and `GET /workers/<tid>` start to work on the real log. Where the log directory is the state directory, every path is the one built before, relative or absolute as given.
- **Stray logs.** A `<state dir>/<tid>-pipeline.log` left from before is not read, not appended to, not adopted and not deleted. At start-up fleetd prints one line with their count; it prints nothing when there are none.
- **Not changed, and a known limit.** "Not read, not adopted" is true of the supervisor's own reads and writes only. The state store's projection (`Store.ingest_workspace(state_dir)`) still sweeps the state directory, so where the two directories differ the store still sees stray logs and not the real ones. That is a follow-up, with the state-file catalogue; the store is not changed here. `_foreign_run_for_tid` still reads `<state dir>/<tid>-activity.log`. Other state-directory paths are untouched. (Both were closed in fleet-controller 0.83.0: the store's sweep and the activity read use the log directory.)
- **Fail-soft.** A log directory that cannot be resolved (a symbolic link loop) reads as the state directory; the helper never raises into the reap path or the main loop.
- Tests: `fleetd/tests/test_pipeline_log_dir.py` (log directory differs, a stray log, the two directories equal, and a source check that no other function in `supervisor.py` names the file).
- Rollback: revert the commit.

## fleet-controller 0.80.0 (2026-12-07) — one spawn interface for workers and sidecars

Trusted control plane, Phase 2, pull request 1. fleet-controller only. This is structure for a later phase, not a security boundary: fleetd and its workers are still one Linux user.

- **`fleetd/spawn_backend.py`.** The one module where fleetd starts, signals, checks and reaps a worker or a sidecar. `spawn_worker` builds a `LaunchSpec` and calls the backend's `start`; no other fleetd module forks, signals a group or waits for a child.
- **Two kinds of process.** `worker` (a ticket's agent) and `sidecar` (fleetd's own telemetry exporter and observer).
- **Output files.** fleetd opens a worker's two output files itself, with `O_NOFOLLOW`, and passes the descriptors. A symbolic link at the path is refused: the worker then runs without that captured stream and fleetd prints one line. Before, the link was followed and a failure was silent.
- **Identity pair.** `FLEET_WORKER_PID` and `FLEET_WORKER_START_TICKS` are set by the backend from inside the child and by nothing else. A copy in fleetd's own environment or in a phase's extra values no longer reaches the worker (before, a phase value won).
- **A signal is checked.** Before fleetd signals a worker's group it compares the process's start time with the one it read at the fork (for an adopted worker: the one in its run record). A different start time means the process id was reused: nothing is sent, and the id reads as not alive. Process id 1 and fleetd's own group are never signalled. When the group signal is refused, fleetd prints one line and no longer signals the single process instead.
- **The kill ladder no longer treats a process that is not fleetd's child as dead without checking.** Before, "no exit to take" was read as "dead", so such a process was reported killed after the first wait, alive or not, and no signal was sent. The ladder now checks that the process is gone. A process that exited and waits for its own parent counts as gone. Limit, unchanged and for a follow-up: a worker adopted after a fleetd restart still gets the cooperative stop only, because its ownership check fails on the time stamp set at adoption, so the ladder is not reached for it.
- **Output descriptors.** A fleetd started with a standard stream closed no longer hands a worker an output file on descriptor 0, 1 or 2; it moves it above them first.
- **The reaper takes only its own.** Exits are collected with one `waitpid(pid)` per process the backend started, no longer `waitpid(-1)`. A helper script that another thread started keeps its exit status (before, the reaper could take it, and the failed helper then read as exit 0).
- **A child that cannot start exits 127** on any error, so no forked copy of fleetd goes on running supervisor code.
- **Helpers.** The two timeout kills of a helper's process group (`router_step.run_group`, `lib_sync`) call `spawn_backend.kill_group`. Nothing else about helper processes changes.
- **Tests.** `fleetd/tests/test_spawn_backend.py` (real children: command, output files, registry record, kill ladder, exit codes, the default worker environment against two golden files, a forged run record, a reused process id, a helper and a worker that exit together) and `fleetd/tests/test_spawn_bypass.py` (static: no worker process primitive outside the backend module; `subprocess` uses per module may not grow).
- **`FLEET_WORKER_NEW_SESSION`** (default `false`). `true`: each worker leads its own session and has no controlling terminal. Sidecars are not affected. Under a service manager nothing changes; for a fleetd run in a terminal, a tool in a worker cannot open `/dev/tty` and closing the terminal sends the worker no hangup. Ctrl-C at fleetd's terminal leaves workers running, flag on or off, as before. The default flips with the phase dispatch defaults after the owner's live check.
- With the flag unset, a worker's environment and process group are unchanged.
## 0.194.1 (2026-12-07) — the later-phase checkbox rule also holds after a live-backend or build-only verify

- **Why.** 0.190.0 let a stale `return_completeness|IMPLEMENT` FAIL stop blocking once VERIFY and a later PR review both passed, but it only read `playwright_uat|VERIFY`. An API-only ticket (SUN-57) verifies as `live_backend`, so its PR-review transition (`pr-review-pass-uat`) was refused with `VERDICT_GATE_BLOCKED` on three docs-phase wiki boxes, after a 9/9 verify and a 9/9 review.
- **Fix.** `verifier_latest_verdict` (`lib/verifier-result.sh`) now takes the latest verdict of every `*|VERIFY` verifier (`playwright_uat`, `live_backend`, `build_only`). The FAIL is superseded only when there is at least one and every one is PASS, and a `pr_review|PR-REVIEW` PASS follows the FAIL. A BLOCK, or a FAIL written after the review, still blocks.
- **Tests.** `lib/tests/test-verifier-result.sh`: a live-backend PASS clears it, a build-only PASS clears it, and a failing VERIFY verifier keeps it blocking (46 passed).

## 0.194.0 / fleet-controller 0.79.0 (2026-12-07) — phase dispatch: the transition table and the control-trust debt list

Documents and one test. No behaviour change: no script, skill or fleetd module is changed, and `FLEET_PHASE_DISPATCH_ENABLE` and `FLEET_ROUTER_STEP_SHELL` still default to `false`.

- **`fleet-controller/docs/phase-transitions.md`.** Every `workflow.json` trigger and every dispatch-table step: who fires or decides it, in which process, whether it fires inside a worker, the next fleetd boundary, and where the inputs of the decision come from. It also lists the transitions that stay inside one worker and the paths where one process still runs several phases.
- **`fleet-controller/docs/control-trust-debt.md`.** Every control-side place that runs a script with fleetd's whole environment, runs a script from a shared folder, runs git or `gh` in a repository a worker wrote, or decides on worker-written content. It is the input list for the later separation of control and workers; it fixes nothing.
- **`fleet-controller/fleetd/tests/test_phase_transitions_doc.py`.** Fails when a trigger, a table step, a routed step or a route function is not on the transition page, when the page names a trigger or step that is gone, and when a catalog default of one of the two flags is no longer `false`.
- **Checklists.** `fleet-controller/CLAUDE.md` has the host checklist for a trial and a second, owner-gated list for the change of the defaults (three real tickets from dispatch to merge, a retry, a fleetd restart in the middle of a ticket, each post-dispatch item exactly once). The flip is a separate change.
- **Known difference, recorded and not changed.** The manual router can skip a verify through `verify-carry.sh`; fleetd always runs the verify.
- ticket-auto-pipeline 0.194.0 changes its `CLAUDE.md` only (a pointer to the transition page).

## 0.193.0 / fleet-controller 0.78.0 (2026-12-07) — phase dispatch: the plan review and the maintenance sequence

Changes fleetd only with `FLEET_PHASE_DISPATCH_ENABLE=true` (default `false`). A fleetd with the flag off is unchanged. The manual router makes the same calls as before; the one change on its path is the wording of a log line, named below.

- **Why.** Under phase dispatch two steps were left to the manual router: a ticket whose plan the router reviews stopped at STEP_2_2 with `META|phase-dispatch-skip`, and every ticket stopped at STEP_5 (documentation and wiki maintenance) with its position recorded and nothing spawned.
- **Plan review (STEP_2_2).** fleetd makes the manual router's three `plan-review.sh` calls: `prepare` before the reviewer, `done` after it, `revise` before the EXEC re-run of a BLOCKED plan. The script decides, as before: it judges the reviewer's result file, writes the verdict and gate-stop lines and counts the round cap. fleetd only routes on its answer: pass or a skipped review goes to the entry gate, BLOCKED goes back to EXEC with `--from-step create-artifact` and the revise instructions, the cap is the script's `ADVERSARIAL_BLOCKED`, and no readable verdict is `PLAN_REVIEW_NO_VERDICT`.
- **A plan with no verdict never reaches the gate.** A script that gives no answer ends the run with the reason in a `META|plan-review|fail|…` line; a missing script is `ROUTER_STEP_UNAVAILABLE`. When `prepare` answers skip, fleetd asks `plan-review.sh state` and goes to the gate only for `resolved` or `off`.
- **fleetd's preamble call records `router`.** It sets `TICKET_PLAN_REVIEW_DISPATCH=fleetd` in the preamble's environment, and `ticket-preamble.sh` (0.193.0) then writes the same `META|plan-review|info|router` line a router run writes. The mark is written once: a ticket whose log already says `inline` keeps its inline review. A fleetd before 0.78.0 sets nothing and still records `inline`; a preamble before 0.193.0 ignores the variable, which is why `requires.tsv` names 0.193.0.
- **A new ticket under phase dispatch is now marked `router` (it was `inline`).** With `FLEET_PHASE_DISPATCH_ENABLE=true` and `TICKET_ROUTER_PLAN_REVIEW` unset (default `complex`), a complex ticket's plan is now reviewed by the separate reviewer worker at STEP_2_2 instead of inside the EXEC worker (Step 3.6). That is one more worker for each complex ticket, and up to two revise rounds. `TICKET_ROUTER_PLAN_REVIEW=false` keeps the inline review.
- **A stopped plan dispatched again is redone.** A ticket the review stopped at its cap (`ADVERSARIAL_BLOCKED`) and that is dispatched again goes to EXEC from `create-artifact` and then to a new review, as `detect-resume.sh` resumes it for the manual router. The stop itself is unchanged: it ends the run.
- **The ticket's workspace is passed by path.** fleetd resolves the workspace under `REPOS_ROOT` and gives it to every `plan-review.sh` call as `--ticket-dir`. A workspace that cannot be found is a stop (`META|plan-review|fail|ticket workspace not resolved …`, `PLAN_REVIEW_NO_VERDICT`): without it the script would read a complex ticket as not complex and skip the review.
- **Manual path, one wording change.** The `inline` line now reads `inline — this caller does not run STEP_2_2; the review stays in ticket-appraise-exec Step 3.6` (it named fleetd phase dispatch). `plan-review.sh mode` reads only the word `inline`, so both texts mean the same.
- **Two log lines fleetd writes for the review.** It opens the reviewer's bracket before the fork (`EXEC|plan-review|waiting|`, which `plan-review.sh done` closes), and for a router-marked ticket it writes EXEC's `EXEC|exec|done` terminal line, which the script reads to tell a revised plan from the one it blocked. Both go through `spawn-helper.sh`'s own writers. fleetd opens and closes no other bracket.
- **The dispatch table** drops `"phase_dispatch": "manual-pickup"` from STEP_2_2 and marks its two items `"fleetd": "post-spawn"`. The rendered block in the router's SKILL.md is unchanged. `coverage_problems` now reports any step that carries a `phase_dispatch` mark.
- **Maintenance sequence (STEP_5).** fleetd spawns one worker per `sequence` entry (`ticket-document`, then `wiki-maintenance`). A sub-step that fails writes `META|sequence|warn|<step> failed (…); warn-continue` and the next one runs, as on the manual path. After the last one fleetd runs `gitnexus-refresh.sh` and writes `MAINTENANCE|maintenance|done|clean`, the line `detect-resume.sh` routes to STEP_6 on.
- **The refresh runs off the supervisor's lock**, with a named environment plus the GitHub credential group. Directly before it, and again before the closing line, fleetd asks whether the ticket was superseded, stopped or cancelled; then nothing runs and `META|sequence|warn|close skipped: <reason>` says why. A refresh that fails or is missing is `META|sequence|warn|gitnexus refresh not run: <reason>` and the step still closes (the manual router ignores its exit too). An exception is logged by type only.
- **Stored position format.** For a sequence step the store position is `STEP_5#<sub-step>`: `STEP_5#0`, `STEP_5#1`, and `STEP_5#2` when only the closing work is left. `phase_dispatch.py` has the one writer (`sequence_position`) and the one parser (`parse_position`). A position with no index (written by older code, or adopted from `detect-resume.sh`) is sub-step 0. A fleetd restarted in the middle goes on at the stored sub-step.
- **Roll back both plugins together, or turn phase dispatch off.** A fleetd before 0.78.0 run against this version's dispatch table raises at STEP_2_2 (the table no longer carries the mark it looked for, and its `next_step` has no case for the step), so a ticket whose log is marked `router` is not dispatched past EXEC. That is every ticket started by fleetd 0.78.0, and every ticket a router started. Either revert ticket-auto-pipeline and fleet-controller in one step, or set `FLEET_PHASE_DISPATCH_ENABLE=false`, which runs each ticket as one whole-ticket worker and needs no cleanup.
- **Rollback, stored positions.** A fleetd before 0.78.0 does not know a position of the form `STEP_5#<n>` (it reports an unknown step and does not dispatch the ticket). After reverting to an older fleetd, clear that position for each ticket that has one: with fleetd stopped, `sqlite3 <state dir>/fleet-state.db "UPDATE tickets SET position = NULL, position_source = NULL WHERE position LIKE 'STEP_5#%';"`. The next dispatch then adopts the position from the log.
- `fleet-controller/requires.tsv` names 0.193.0 as the minimum.

## 0.192.0 (2026-12-07) — a later-phase checkbox no longer blocks a reviewed, verified ticket

- **Why.** `return-completeness-check.sh` counts every box in tasks.md, including the ones later phases own (wiki branch and docs, PR description, seed and Playwright run). IMPLEMENT records that as a `return_completeness|IMPLEMENT` FAIL, which is only a warning there. The `flow.sh` verdict gate then read the same FAIL at `pr-review-pass-uat` and refused the move to UAT (`VERDICT_GATE_BLOCKED`, exit 11), although VERIFY and PR review had both passed. The post-VERIFY `--refresh` from #598 re-counts the same unticked boxes, so it re-armed the gate instead of clearing it. Seen twice on 2026-12-05 (two tickets, each 10/10 in VERIFY and PR review); same root as the 2026-12-02 retro item 18.
- **Fix.** `verifier_latest_verdict` in `lib/verifier-result.sh` treats a `return_completeness|IMPLEMENT` FAIL as superseded when the latest `playwright_uat|VERIFY` verdict is PASS and a `pr_review|PR-REVIEW` PASS was recorded after the FAIL. A FAIL written after that review still blocks, and a `return_completeness` BLOCK (malformed plan) never clears this way.
- **Tests.** Four new cases in `lib/tests/test-verifier-result.sh`: cleared by VERIFY + later review PASS; a FAIL after the review still blocks; no VERIFY PASS still blocks; a BLOCK stays.
### Also in 0.192.0 — an EXEC self-review no longer stands in for the router's plan review

- **Why.** On 2026-12-06 a complex ticket's EXEC agent ran `plan-review.sh mode` in a Bash call that had lost `TAP_LOG` (shell variables do not survive between a subagent's Bash calls). With no log path, `mode` fell back to `inline` without a word, so the agent ran the Step 3.6 self-review. `plan_review_state` then read its `WARNINGS — self-review` line as `resolved`, and STEP_2_2's independent review would have been skipped. The router caught it by hand; the independent review then found 8 issues.
- **Fix.**
  - `plan-review.sh mode` with no log path from `--log-file`, `TAP_LOG` or `LOG_FILE` prints `unknown` and exits 3 instead of `inline`. A path to a log that does not exist yet (a manual run) still prints `inline`.
  - `ticket-appraise-exec` Step 3.6 passes `--log-file "$PWD/logs/{TICKET-ID}-pipeline.log"`, runs the check before reading `references/adversarial-review.md`, and stops on `unknown` rather than self-reviewing.
  - `plan_review_state`, `plan_review_blocked_count` and `plan_review_round` skip `adversarial-review|done|… — self-review` lines, so in router mode a self-review neither resolves STEP_2_2 nor counts as a round. `plan-review.sh prepare` logs `META|gate-warn|warn|PLAN_REVIEW_SELF_REVIEW_IGNORED` once when it sees one.
- **Tests.** `lib/tests/test-plan-review.sh`: `mode` with no path is `unknown`/exit 3 and with a missing log is `inline`; a router-mode self-review keeps the state at `review` and leaves the blocked count and round alone; the Step 3.6 text check follows the new wording.

### Also in 0.192.0 — plan reviews catch concurrency gaps in one round, and the cap is 3

- **Why.** On 2026-12-06 two complex auth tickets were blocked by the independent plan review in rounds 1 and 2. Each round found one new concurrency or transaction-boundary blocker that had been in the plan from the start (an auth-library write on a pool connection that cannot see the caller's open transaction; a limit read with no lock before a slow hash check; a confirm path that never set the replay guard). Round 3 passed on both, but only after a person re-ran the revise past the `ADVERSARIAL_BLOCKED` gate-stop. Separately, a verify run that started its own dev stack (no `env-start.sh`) left `node --watch` servers running, which held the port for the next ticket's verify.
- **Fix.**
  - `ticket-appraise-exec` (plan writer): for a database write on an auth, session, limit, one-time-code, counter or balance path, `design.md` states the connection or transaction of each write and the committed rows it must see, how every check-then-act gate holds under parallel requests, and a tasks.md test that fires parallel requests.
  - `ticket-plan-review` and the inline reviewer prompt (`references/adversarial-review.md`): list every check-then-act gate and every write on another connection than its transaction, ask whether two parallel requests both pass and whether the connection sees its rows, and report all of them in one round.
  - The STEP_2_2 cap (`revise_loop.max_iterations` in `dispatch-table.json`, and the `plan_review_cap` fallback) is 3 instead of 2: one review and up to two revise/re-review cycles.
  - `ticket-verify`: a run that starts the stack itself starts it under `setsid` and records the process-group id; Step 5 stops that whole group (a watcher parent restarts a killed listener) and logs `VERIFY|stack-stop|done`. It never stops a server it did not start.
- **Size.** The skills stay inside the prompt-size baseline: the new text is offset by tighter wording in the same files, and `make skill-baseline` lowers the entries.
- **Tests.** `lib/tests/test-plan-review.sh`: the cap test now loops back twice and gate-stops at round 3; the dispatch-table test pins `max_iterations == 3`.

### Also in 0.192.0 — auth-state lifecycle checks, a carried verify PASS, and two log fixes (SUN-54 retro)

- **Why.** On 2026-12-06 one admin sign-in ticket took three plan-review rounds. Each found an auth-state gap the plan had from the start: a costly hash on a no-session route before the cheap rejection, a pending challenge that survived a factor change, and a recovery path that skipped the replay guard. After a PR review, a docs-only fix to the wiki PR still re-ran the whole browser verify on the unchanged app commit (about 13 minutes). The verify agent also wrote `plog.sh … MSG --log-file F`, and the trailing flag was ignored, so those lines never reached the log. The STEP_4 `outcome-label-check.sh` call was skipped once, so the ticket had no outcome label.
- **Fix.**
  - `ticket-appraise-exec`, `ticket-plan-review` and `references/adversarial-review.md`: for sign-in, session, factor or one-time-code work, the plan states and the reviewer checks each no-session route's check order (cheapest rejection first), what each credential or factor change removes in the same transaction, and that every path accepting a single-use secret writes its replay guard. The writer guidance is now one "Concurrency and auth state" paragraph.
  - New `lib/verify-carry.sh`. `router-step.sh post-spawn VERIFY` runs `record` after a PASS route: `META|verify-heads|info|<repo>=<sha>;…`. At STEP_4_5 the router runs `check` first. It carries the last PASS only when that PASS left nothing `UNADDRESSED`, its heads record is present, no new worktree appeared, and every moved worktree is the wiki repo or changed only `*.md` files or files under the repo-root `docs/` or `openspec/` (renames count both paths). A carry writes a new heads line, a `playwright_uat` verifier-result PASS and `VERIFY|verify|done|PASS — carried …`, so detect-resume routes to STEP_4_6 as after a real PASS.
  - `lib/plog.sh`: `--log-file PATH` is accepted in any position. More than four positional arguments (an unquoted MSG) prints a warning on stderr. `--log-file ""` is still a no-op.
  - `router-step.sh inspector IMPLEMENT` runs `outcome-label-check.sh` when no `META|outcome-label` line follows the latest `IMPLEMENT|implement|done`.
- **Size.** The skills stay inside the prompt-size baseline: the new text is offset by tighter wording in the same files.
- **Tests.** New `lib/tests/test-verify-carry.sh` (13 cases: carry on a wiki-only or docs-only move; no carry on a code move, a nested `docs/` dir, a code file renamed to `.md`, `UNADDRESSED`, no record, a later FAIL or a new worktree; detect-resume routes a carried PASS to STEP_4_6). `test-plog.sh` 7d–7f (trailing flag, flag between arguments, unquoted MSG warning). `test-router-step.sh`: the inspector's outcome-label fallback runs once per implement and never for another phase.

## 0.191.0 / fleet-controller 0.77.0 (2026-12-07) — phase dispatch: auto-merge, the review-feedback step and the reapprove gate

Changes fleetd only with `FLEET_PHASE_DISPATCH_ENABLE=true` (default `false`). The manual router routes as before; a fleetd with the flag off is unchanged.

- **Why.** Under phase dispatch a passed PR review went straight to the documentation step: nothing merged, a person's comment on the pull request was never answered, and a plan amended by a PR iteration was re-implemented without the reapprove gate.
- **Auto-merge after a passed review.** fleetd runs the table's `auto_merge` item. The rule is `auto-merge.sh`'s, with the two checks fleetd lacked: the `done|OK` review terminal confirmed by a `phase-route.sh` run, and the repository from `META|pr-created` (so a ticket with pull requests in two repositories merges the reviewed one). `gather_merge_inputs` is the only reader of the inputs (the worker's env file, `notes.md`, the log) and `decide_merge` is a pure function of them. Every skip writes `META|pr-auto-merge|skip|<CODE>: <reason>`; a value that could not be read is `MERGE_INPUT_MISSING` and names the input. A pull request that is already merged is `META|auto-merge|info|observed: merged by worker`. The merge-rule table has ten more rows for these cases and is now asked of fleetd's reap path as well.
- **Review-feedback step.** `router-step.sh pr-feedback-check <TID> --log-file F` (ticket-auto-pipeline 0.191.0) prints `NEXT=STEP_5|STEP_5_5|STEP_6`. It is the check `detect-resume.sh` made inline, moved into `lib/pr-feedback-check.sh`; both call the one function. fleetd runs it after the merge and passes the answer into `next_step`, which stays pure. STEP_5_5 (the reconcile agent) is now dispatched, runs the check again when it ends, and stops at the table's cap with `PR_FEEDBACK_EXHAUSTED`.
- **A failed lookup is visible.** When `gh` is missing, not signed in, or its call fails, the check answers `STEP_5` and writes `META|pr-feedback-check|warn|… — falling back to STEP_5`. The manual router wrote this line only for a missing `gh`, under the step name `pr-comment-check`; a failed `gh pr view` was silent. The check now names the repository of the recorded pull request when the log has it.
- **Only an OWNER, MEMBER or COLLABORATOR starts the reconcile step (both paths, stricter than before).** A comment counts as feedback only when GitHub reports its `authorAssociation` as `OWNER`, `MEMBER` or `COLLABORATOR`. It is not a permission check: `MEMBER` is any member of the organization that owns the repository and may have read access only, and a `COLLABORATOR` may have been invited with read access. It keeps out an account with no tie to the repository; it does not prove write access. The inline check had no such rule: on a public repository any account's comment on the pull request routed the ticket to STEP_5_5, where an agent reads the comment. This is a deliberate change for the manual router and fleetd alike, in the one implementation. Other newer comments are counted in one line, without their text or author: `META|pr-feedback-check|info|ignored <n> comment(s) whose author is not OWNER, MEMBER or COLLABORATOR`. The bot login now reaches `jq` as an `--arg` value; it was spliced into the filter text. With every commenter in one of those three associations the route is the same as before.
- **A superseded ticket is not merged.** The off-lock items ran with no check between the park and the network call. fleetd now asks `stale_reason` (fence generation and stored position) under the lock directly before it releases it, before each off-lock item, and inside the merge path directly before `gh pr merge`. A superseded record runs no network item: it is closed with `META|post-dispatch|warn|stale record … not run: …`, and a merge stopped at the last moment writes `META|pr-auto-merge|warn|superseded: <why>, not merging <n>`.
- **A stop or a cancel also stops the merge.** The same check answers for a ticket that is stop-pinned (`stop-*.json`) or whose manifest stage is `Canceled`: neither writes a fence nor moves the position, and the worker is reaped already, so nothing else would have stopped the parked job.
- **A failed off-lock job spawns nothing.** A job that raises writes `META|post-dispatch|warn|off-lock items not run: <exception type>` and ends in gate-stop `POST_DISPATCH_BLOCKED`, with or without a record left. An item stopped as superseded while the check under the lock finds nothing stale ends the same way, with `META|post-dispatch|warn|<step> <kind>: stopped as superseded (…)`. Before, both went on to the next step.
- **No merge without `--repo` in a ticket with several repositories.** One resolver, `ticket_pipeline_pr_repo <log> <pr>` (`manifest-read.sh`), for `auto-merge.sh`, fleetd and the feedback check. It reads every `META|pr-created` record, so the reviewed pull request is found when it is the older record. When the log names more than one repository and none for the reviewed number, or the number in two, the merge is skipped with `META|pr-auto-merge|skip|MERGE_INPUT_MISSING: repo, not auto-merging` and the feedback check answers `STEP_5` with a warn line. Before, `gh` was called with no `--repo` and acted on the repository the process stood in. Four rows in the merge-rule table.
- **The feedback check takes only a number.** A `checkout-pr` message that is not a number (a leading `#` is tolerated) is `STEP_5` and `META|pr-feedback-check|warn|recorded PR number is not a number — falling back to STEP_5`; it was passed to `gh` as written. `detect-resume.sh` run against a lib dir from before the move writes `…|warn|pr-feedback-check.sh not found — falling back to STEP_5` once per log.
- **Shutdown.** fleetd looks at its shutdown signal between off-lock jobs and between the items of one job. What is left stays in the open record for the next start. The item in flight is not interrupted.
- **`gh` items also get** `GH_ENTERPRISE_TOKEN`, `XDG_CONFIG_HOME`, `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY`, `SSL_CERT_FILE` and `SSL_CERT_DIR`, by name, so `gh` works behind a proxy or a private CA. No other item gets them.
- **`PR_ITERATE` is a table row** with `"render": false`: the generator leaves it out of the router's SKILL.md, which is unchanged, and fleetd builds its spawn from the row like every other step. After it fleetd runs `gate-check.sh --mode reapprove`: a hold is a gate hold that resumes at the re-implement, a stop ends the ticket.
- **fleetd writes two terminal lines.** `PR-REVIEW|pr-review|done|…` and `PR-REVIEW|pr-reconcile|done|cycle#N reconciled`, through `spawn-helper.sh`'s own writer. Under phase dispatch nothing wrote them, so the PR-iterate cap and the feedback cap never advanced. Both loops now end at their cap.
- **Nothing that waits on the network runs under the supervisor's lock.** Triggers, the merge and the feedback check are parked at reap and run on the main loop after the lock is released; the result is applied under the lock. The pending record is the state, so a fleetd that stops in between runs what is left once.
- **Credentials per item.** A script fleetd runs gets no tracker or GitHub token unless its kind needs one: a trigger gets the tracker group, the merge and the feedback check get the GitHub group, a local script gets neither.
- `fleet-controller/requires.tsv` names 0.191.0 as the minimum.
- **Not yet run by fleetd:** plan review and the maintenance sequence. fleetd still opens no phase bracket and closes only the two above. The checklist in `fleet-controller/CLAUDE.md` stays unticked.

## 0.190.0 / fleet-controller 0.76.0 (2026-12-07) — phase dispatch: fleetd runs the items after implement and verify

Changes fleetd only with `FLEET_PHASE_DISPATCH_ENABLE=true` (default `false`). The manual router and a fleetd with the flag off are unchanged.

- **Why.** Under phase dispatch fleetd spawned verify straight after implement. The outcome label, the planner feedback and the `implement-complete` trigger were never run, and the completeness re-count after verify was skipped.
- **Each table item names who runs it.** Every `pre_dispatch` and `post_dispatch` item in `dispatch-table.json` has a `fleetd` field: `run`, `post-spawn`, `in-phase`, `spawn` or `router-only` (with a reason). `fleetd/tests/test_phase_dispatch_coverage.py` fails when an item has no value, when a step has no branch in fleetd, or when a `run` item's script does not answer the table's call. It keeps the list of gaps still open (`OPEN_GAPS`); a listed gap that is already covered fails the test.
- **fleetd runs the `run` items of STEP_4 and STEP_4_5** (`fleetd/post_dispatch.py`). After implement ends with a done result: `outcome-label-check.sh`, `planned-feedback-write.sh run`, the inspector, then the `implement-complete` trigger, in the manual router's order. After verify ends with a done result: `return-completeness-check.sh --refresh`. A failed item that does not block is logged as `META|post-dispatch|warn` and the next step is still spawned.
- **Crash-safe.** Before the first item, fleetd writes a pending record (`<state dir>/<ticket>-post-dispatch.json`) that names the next step, and marks each item when it has run. A fleetd that starts again runs the items left and spawns the next step; it does not spawn the finished phase again. An item whose mark was not written runs once more: for `implement-complete` that is at most two events. A step that stops at an item (a missing script entry, a blocking failure) keeps the record, so the remaining items run when the ticket is dispatched again. A record the fence supersedes, of a ticket that moved on, or older than 7 days is closed with a `META|post-dispatch|warn` line and its items are not run.
- **Item runner.** `{TICKET_ID}` and `{LOG_FILE}` in an item's `args` are filled in; any other placeholder fails the item. Scripts get an environment built by name, with the reaped worker's generation, the state dir and log dir a worker gets, and a bound of 30 s (60 s for a trigger; `FLEET_ROUTER_STEP_TIMEOUT` overrides), after which the item's whole process group is killed. Triggers go through `flow-run.sh --log-file`, so they are logged and fenced like the manual router's.
- **`ROUTER_STEP_UNAVAILABLE`** (new gate-stop code). The synced scripts can be older than fleetd. A script that answers with usage on stderr, or prints none of the result keys the item expects, ends the step with this code and is never read as a route. Fix: update ticket-auto-pipeline and start a new session.
- **ticket-auto-pipeline 0.190.0.** `planned-feedback-write.sh run <TID> <LOG_FILE>` is a new entry point that is safe to repeat. In the table, `outcome-label-check.sh` and `planned-feedback-write.sh` are marked `"blocking": false` (the manual router goes on when they fail) and STEP_4's items are in the router's order. `fleet-controller/requires.tsv` now names 0.190.0 as the minimum.
- **Two seams, no behaviour.** `spawn_whole_ticket` is the one builder of a whole-ticket run and refuses when phase dispatch is on. `phase_dispatch.transition_hook` is asked before every phase spawn and terminal; it allows everything.
- **Not yet run by fleetd:** auto-merge after a passed review, plan review, the maintenance sequence, and the review-feedback step. The checklist in `fleet-controller/CLAUDE.md` stays unticked.

## 0.189.0 / fleet-controller 0.75.0 / ticket-planner 0.93.0 / grill-me 0.9.0 (2026-12-05) — one resolver for a plugin's folder; fleetd notices it is behind

- **Why.** 0.188.0 kept the shared scripts in step. Two gaps stayed: each lookup of "the current plugin folder" chose its own way (install record, newest cache folder, recorded root, session root), and a running fleetd kept the code it loaded at start, with a service unit that named one version folder.
- **One resolver.** New `lib/plugin-root.sh` (`plugin_root <plugin>`), byte for byte in ticket-auto-pipeline, fleet-controller and ticket-planner, and `fleetd/plugin_root.py`, held equal by `fleetd/tests/test_plugin_root_parity.py`. Order: the caller's own tree when it is not under the plugin cache; the development root a session recorded; the install record's entry with the newest `lastUpdated`, whose folder must hold `.claude-plugin/plugin.json`; else nothing. Every older lookup is now a wrapper over it.
- **Behaviour change.** No lookup returns a cache folder the install record does not list, and none falls back to an older entry when the newest one's folder is gone. Scans of the cache for "the newest version folder" are removed.
- **fleet-controller 0.75.0: `FLEETD_VERSION_CHECK`** (`auto` default, `warn`, `exit`, `off`; `fleetd/version_drift.py`). A fleetd under the plugin cache compares its version with the install record once per cycle; two differing reads one cycle apart count. `auto` is `exit` under a service manager (`INVOCATION_ID`) and `warn` otherwise. `warn`: one log line per cycle, one Slack notice per version pair, `version`/`installed_version`/`version_drift` in `GET /health`, and one line on the dashboard, monitor and overseer. `exit`: exit code 75 at a cycle boundary with no spawn in flight. Under a service manager fleetd drains first (no new worker from the queue, exit when no worker runs), because the unit's default `KillMode` stops workers with fleetd. `<state_dir>/fleetd-version-exit.json` stops a second exit for the same version pair. A checkout never compares.
- **Start script.** New `fleet-controller/bin/fleetd-start.sh`: resolves the installed folder on every start and runs `python3 <folder>/fleetd/__main__.py`. `systemd/fleetd.service` starts a stable copy and names no version folder; its `PYTHONPATH` line is gone. `__main__.py` now starts by file path. The pidfile is the pid on line 1 and the version on line 2.
- **Minimum versions.** New `requires.tsv` at each plugin root (`plugin<TAB>minimum version`): fleet-controller needs ticket-auto-pipeline 0.185.0, ticket-planner needs ticket-auto-pipeline 0.179.0, the other two have no line. A plugin below its minimum or not installed is a warning: `META|plugin-requires|warn` at the preamble, one stderr line at the planner's entry, and a `PLUGIN_REQUIRES` row in both env checks. Never a failure; fleetd's boot gate is not affected.
- **Upgrade note.** Point the service unit or watchdog at `fleetd-start.sh` once: install a stable copy (for example in `/usr/local/bin`), remove any `PYTHONPATH` line, match the process with `pgrep -f 'fleetd/__main__.py'`, and read only line 1 of the pidfile. Run it as the user who installed the plugins, after one session has synced the shared scripts.
- **Not fixed.** With phase dispatch the drain lasts until the running tickets finish or hold. A ticket mid-run still switches scripts at its next entry point (logged). A development-root marker wins over the install record, so a fleetd started from a checkout never compares versions. Not run here: a real systemd unit.
- **Tests.** New `lib/tests/test-plugin-root.sh`, `lib/tests/test-plugin-requires.sh`, `fleet-controller/lib/tests/test-fleetd-start.sh`, `fleetd/tests/test_plugin_root_parity.py`, `fleetd/tests/test_version_drift.py`; `test_supervisor.py` shows a worker left by an exit-75 fleetd is adopted by the next one.

## 0.188.0 / fleet-controller 0.74.0 / ticket-planner 0.92.0 / grill-me 0.8.0 (2026-12-05) — shared scripts stay in step with the installed plugins

- **Why.** 0.187.0 closed the gap for the pipeline's scripts at the start of a ticket run. Three gaps stayed: the other three plugins, every command that is not a ticket run, and files a version dropped, which stayed in `~/.claude/skills` for ever and could still be run. On one host the fleet scripts, the pipeline scripts and the supervisor were each a different number of releases behind the installed plugins.
- **One sync contract, four hooks.** New `hooks/sync-contract.sh`, the same file byte for byte in all four plugins. After its copy each `SessionStart` sync hook writes a stamp, `~/.claude/skills/lib/.sync-<plugin>.json` (`plugin`, `version`, `root`, `files` relative to `~/.claude/skills`, `at`), through a temp file and a rename. `hooks/` is not synced, so the copies never meet in the shared folder.
- **Removal of dropped files.** A hook removes a file only when its own previous stamp lists it, the new version does not ship it, and no other plugin's stamp lists it. The entry must be a plain relative path to a regular file inside `~/.claude/skills`: never a directory, a symlink, a dotfile or a path with `..`. A first run with no stamp removes nothing. Nothing is removed either when the new stamp cannot be written or another plugin's stamp cannot be read.
- **Two safety limits on removal.** (1) A source folder that is not whole (no `.claude-plugin/plugin.json` naming the plugin, or nothing to copy) writes no stamp and removes nothing; the previous stamp stays, so the next entry point tries again once the folder is complete. (2) A whole folder whose copy list is smaller than half of the previous stamp's list writes the new stamp with the new version and both lists, removes nothing, and says so in one stderr line. The version then settles and nothing retries; the leftovers stay until a later version's sync, or a person, removes them.
- **grill-me 0.8.0.** The inline `cp` in `plugin.json` is now `hooks/lib-sync.sh`, with the installed-version guard the other three hooks have (`GRILL_LIB_SYNC_FORCE=1` syncs anyway) and the contract above.
- **`lib/lib-sync-check.sh` covers all four plugins.** It ships byte for byte in ticket-auto-pipeline, fleet-controller and ticket-planner. Per plugin it compares the stamp with the `installed_plugins.json` entry that has the newest `lastUpdated` under the key `<plugin>@<marketplace>`, and when they differ it runs that installed version's own hook. The newest record wins, a higher or a lower version, so a deliberate downgrade is followed (0.187.0 never synced toward an older version). A stamp whose root is outside the plugin cache (a development checkout) is left alone. A record that does not parse is read three times over about 300 ms. CLI output changed: `check` and `ensure` print one `LIB_SYNC|<plugin>|<state>|<stamp version>|<installed version>` line per plugin; `LIB_SYNC_RECORDED` and `LIB_SYNC_INSTALLED` are gone.
- **The check runs at every entry point.** New `lib_sync_entry <caller file>`: the router preamble (as before, now for all plugins), `approve.sh`, `reject.sh`, `cancel.sh`, `create.sh`, `retro.sh`, `regression-ack.sh`, `human-cost-report.sh`, `env-check.sh`, fleet's `fleet-env-check.sh`, `fleet-monitor.sh`, `fleet-dispatch.sh` and `fleet-dashboard.sh`, and the planner's `planner_require_lib_root`. An executed script that saw a sync prints `lib-sync: <plugin> re-synced <old> -> <new>` on stderr and runs itself again once (`LIB_SYNC_REEXEC`). A script in a checkout or a test sandbox never syncs. Not called from `flow.sh`, `plog.sh`, `heartbeat.sh`, `detect-resume.sh`, `outbox-drain.sh` or a hook. `TICKET_LIB_SYNC_CHECK=off` still disables all of it.
- **fleet-controller 0.74.0: fleetd checks once per cycle.** New `fleetd/lib_sync.py`; `Supervisor.lib_sync_cycle()` runs before each detection cycle, with a 10 s timeout, and never raises. A fleetd that runs from a checkout starts no process. Both env checks print one `LIB_SYNC` row per installed plugin (the value column is now `<plugin> <version>`); a stale row is a warning, never an issue, so fleetd's boot gate does not refuse on it.
- **Workers get the installed plugin root.** `spawn_write_env` wrote the parent of its own directory as the worker's `CLAUDE_PLUGIN_ROOT`, which is `~/.claude/skills` for a synced copy, where no `personas/` or `config/` exists. It now writes the development checkout `.plugin-root` names, else the recorded install when the helper is an installed copy, else its own parent as before.
- **A version change inside a ticket is logged.** `META|version-change|warn|<old> -> <new>`, written by the preamble when the pipeline version differs from the ticket's last `META|version` line; once per pair of versions per log. Nothing reads it and nothing is blocked.
- **Not fixed.** A ticket that is mid-run when an update lands switches scripts at its next entry point; this is logged, not prevented. fleetd keeps the code it loaded at start, and a service unit that names a version folder keeps starting that folder. A sync from a half-extracted install still copies the files it finds; only removal is guarded. `skill-fingerprints.json` is still written only at `SessionStart`. The lookups of "the current plugin folder" are not yet one resolver.
- **Upgrade note.** After upgrading to these versions start one new session and restart fleetd. Leftovers from before these versions are not removed automatically: the first sync has no previous stamp, so it removes nothing.
- **Tests.** New `lib/tests/test-lib-sync-contract.sh`, `lib/tests/test-lib-sync-callers.sh`, `grill-me/lib/tests/test-grill-lib-sync.sh`, `fleet-controller/fleetd/tests/test_lib_sync_cycle.py`, `scripts/tests/test-shared-copies.sh` and `scripts/tests/test-plugin-update-e2e.sh` (a fake HOME with two versions of all four plugins: update, downgrade, two sessions in both orders); `test-lib-sync-check.sh` rewritten for the stamp rules. Every case runs in a temp HOME.

## 0.187.0 (2026-12-05) — shared scripts re-sync when the plugin was updated in a running session

- **The bug.** `hooks/lib-sync.sh` copies the plugin's shared scripts into `~/.claude/skills/` and runs only at `SessionStart`. When a person updates the plugin and reloads plugins inside a running session, no `SessionStart` fires. The session's skills then come from the new version while `~/.claude/skills/lib` still holds the old version's scripts. On one host the plugin was ten releases ahead of the shared scripts and a ticket ran on the old ones. Nothing detected it.
- **New `lib/lib-sync-check.sh`.** `lib_sync_ensure` compares the root recorded in `~/.claude/skills/lib/.plugin-root` with the install `installed_plugins.json` records for this plugin (the newest when several scopes list one), on resolved directories. When they differ it runs the installed version's own `hooks/lib-sync.sh` and confirms that `.plugin-root` now names the installed root. The hook stays the only sync implementation; the new file holds no copy list. CLI: `check` prints `LIB_SYNC=ok|stale|unknown`, `RECORDED=` and `INSTALLED=`; `ensure` syncs when stale and prints `LIB_SYNC=ok|synced|failed|unknown|off`.
- **What it never touches.** No install recorded: `unknown`, nothing is done. A recorded root outside the plugin cache (a `--plugin-dir` checkout): `ok`. A recorded root with a higher version than every recorded install: `ok`, so it never syncs toward an older version (versions compare numerically per segment). `TICKET_LIB_SYNC_CHECK=off` disables the check.
- **Fail-open.** Every path returns 0. A hook that fails or copies nothing leaves a stderr line and the run goes on; the check never stops a ticket run.
- **`lib/ticket-preamble.sh` calls it first**, before any other lib is sourced, and only when the preamble itself runs from `~/.claude/skills/lib` or the plugin cache (a checkout never syncs). When the preamble is executed and a sync was attempted it re-execs itself once (`_TP_LIB_SYNC_REEXEC` stops a second time), so the run goes on with the fresh scripts. When it is sourced it syncs and never execs. A sync prints `lib-sync: re-synced shared scripts <old> -> <new>` on stderr and writes one `META|lib-sync|info|re-synced shared scripts <old> -> <new>` line after the log's schema line.
- **`/ticket-env-check`.** New `LIB_SYNC` row in full mode and one line in validate mode: `ok`, or `warn` with `stale: <version> is installed — start a new session, or run the pipeline once: it re-syncs itself`. Never an issue; no row when no install is recorded.
- **Known limits.** The first run after upgrading from a version without this check still uses the old preamble, so one new session is needed once. `skill-fingerprints.json` is still written only at `SessionStart`, so after a re-sync it names the old prompt material until the next session.
- **Tests.** New `lib/tests/test-lib-sync-check.sh` (58 checks, temp `HOME`, fake cache with two versions and the real hook); one new case in `test-env-check.sh`.

## 0.186.0 / fleet-controller 0.73.0 (2026-12-05) — epic cleanup sweep: review notes are collected, and an epic waits for its cleanup ticket

- **Why.** Since 0.183.0 a PR review finding below the fix threshold is written down and not fixed. Nothing read those notes again, so over an epic they added up to debt nobody decided to keep. This release collects them into one cleanup ticket per epic. The pipeline plugin does the work; fleet decides when it runs, behind `FLEET_EPIC_CLEANUP_SWEEP` (default `false`), so nothing changes until the flag is turned on.
- **New `lib/epic-review-notes.sh`.** `collect <EPIC>` reads the `<!-- REVIEW-NOTES pr=N -->` blocks in the `notes.md` of every child of the epic and prints one digest grouped by ticket and pull request, then the status line `NOTES=<n> TICKETS=<n>`. `body <EPIC>` prints a `chore` ticket body with the digest under `## Review Notes to verify`, `**Verify mode:** build-only` and two acceptance criteria. It reads only: no tracker call and no write. Exit 0, 1 no epic manifest, 2 usage, 3 invalid epic id or no `REPOS_ROOT`, 4 (`body`) no note.
- **Note text is data.** Each note is one quoted line. Control and zero-width characters are removed, a note broken over lines is joined, `<` is written as `&lt;`, a backtick as `'`, and a leading `#` run is escaped, so a note opens no heading, comment or code fence in the ticket body. A note is cut at 300 characters. The digest shows at most 100 notes; the others are counted per ticket and pull request with no text. A pull request line carries the repository when the ticket's pipeline log names it. A child with no readable `notes.md` is a warning line and never counts as a note.
- **The cleanup ticket's identity is two manifest fields.** `set_epic_cleanup_ticket <EPIC> <TID>` (`lib/manifest-write.sh`) writes `cleanup_ticket` on the epic manifest and `cleanup: true` on the ticket manifest. It is idempotent, writes nothing unless both manifests exist, and refuses a second cleanup ticket for an epic (exit 4). Both fields survive a manifest refresh. The collector skips the ticket the epic names and any ticket that carries the mark, so a cleanup ticket's own notes are never collected.
- **Epic readiness.** `epic_branch_children_done` counts a cancelled child as done only when its id equals the epic's `cleanup_ticket`. Any other cancelled child still holds the epic, and the ticket's `cleanup` mark alone releases nothing. `ticket_pipeline_terminal_done` and the merge state are unchanged, so a cancelled cleanup ticket still never releases a ticket it blocks.
- **`review-notes.sh` is unchanged** and still holds no path to a new ticket. A static test checks that it names neither the collector nor a ticket creation path.
- **Known difference from the design text.** The first acceptance criterion reads "Each listed note is either fixed, or dismissed with a one-line reason in the ticket's notes." The wording without "either" contains "is fixed", which the readiness check reports as a vague criterion (`AC_VAGUE`), and the body must pass that check to be created.
- **Tests.** New `lib/tests/test-epic-review-notes.sh`; new cases in `test-epic-branch.sh`, `test-manifest-write.sh` and `test-pipeline-phases.sh`.
- **New `lib/epic-cleanup-sweep.sh <EPIC> --state-file F`.** It collects the notes, creates the ticket through `skills/ticket-create/create.sh` (`chore`, parent the epic), records the id in the state file, marks the ticket and adds it to the epic's `children[]`. With no note it creates nothing. A ticket made before an interruption is adopted, never made twice (see the next entry for how). A tracker failure is tried again after 5 and then 30 minutes; the third failure, or a body or usage failure, is final. Stdout is two lines, `SWEEP=none|created|failed|failed-final` and `TID=`.
- **A ticket is adopted by a marker, never by its title.** When the sweep starts to create a ticket it stores a random 128-bit nonce in the state file and ends the ticket body with the line `<!-- epic-cleanup-sweep epic=<EPIC> nonce=<nonce> -->`. When `create.sh` reports a duplicate, the sweep reads that ticket's description from the tracker (`get_issue`) and adopts it only when the description holds that exact line with the nonce the state file already held. A failed read, no nonce or no match creates a new ticket with `--duplicate-ok`. So a ticket that someone plants in the tracker with the cleanup title is never attached to the epic and never run. Limit: after a crash between create and the state write, plus a wiped state directory, the ticket that was created stays an orphan and a new one is created.
- **The marker cannot be replayed.** The nonce is in the body of the ticket the sweep made, so someone who reads that ticket could copy the line into a ticket of their own. The sweep now reads every duplicate candidate and adopts one only when it is the single ticket with the line and its tracker `createdAt` is at or after the time the nonce was stored (new state field `nonce_at`). Two tickets with the line, a ticket older than the nonce, an unreadable candidate or no `createdAt`: nothing is adopted. A run that adopts nothing stores a new nonce before it calls `create.sh` with `--duplicate-ok`, so a nonce is never sent in a second create after a duplicate report. Limit: a copy of the marker costs one extra ticket, and the real one stays an orphan for a person to close.
- **fleet-controller 0.73.0: the fleet check.** The epic scan (`_fleet_scan_epic_branch_ready`) calls `_fleet_epic_cleanup_sweep_check` for every local epic, right after the walkthrough check. With `FLEET_EPIC_CLEANUP_SWEEP=true` it runs `lib/epic-cleanup-sweep.sh` once for an epic whose children are all Done, under a per-epic `flock`. The scan's stdout does not change.
- **Only fleetd creates the ticket.** fleetd sets `FLEETD_SCAN=1` on its own scan subprocess, and the check needs it. A dashboard or monitor scan creates nothing and writes no sweep state. `LINEAR_API_KEY` and `REPOS_ROOT` must be set; `FLEET_AUTO_DISPATCH` is needed for the cleanup ticket to start without a person.
- **Turning the flag on creates nothing for old epics.** The first fleetd scan with the flag on gives every epic that is already complete the state `baseline`, whatever its `dispatch` flag, so turning dispatch on later sweeps no old epic. Only an epic that completes later is swept.
- **An unsettled sweep holds the epic.** While the flag is on and the state file says `creating`, `created` or `failed`, the scan opens no integration PR and does not advance the epic. After three failed tries (`failed-final`) fleet sends one Slack message, writes one line to `<state_dir>/cleanup-sweep.log`, and the epic goes on without a cleanup ticket. An epic already at Review or UAT gets no ticket: one warn line when it has notes, and the state `none`.
- **Dispatch.** A cancelled cleanup ticket no longer gets the "cannot integrate" line; any other cancelled child still does.
- **Tests.** New cases in `fleet-controller/lib/tests/test-detect-epic-branch-ready.sh` and `test-fleet-dispatch.sh`; new `fleetd/tests/test_detection_scan_env.py`.

## 0.185.0 / fleet-controller 0.72.0 (2026-12-05) — auto mode never waits for a person because of complexity

- **Upgrade note. Read this first: `auto` mode changes behaviour.** In `auto` mode (1) a complex ticket no longer waits for a person at the entry gate, (2) a Regression Risk is recorded and not gated, and (3) the pipeline merges the pull request of a complex ticket when its outcome is Smooth. **`semi-auto` restores all three**: complex tickets wait for `approve.sh`, a risk needs a person's acknowledgement, and a person merges a complex ticket's pull request. Until this release the two modes were the same. `manual` is unchanged.
  - **Fleet.** Whole-ticket spawn defaults to `auto`, so after the upgrade those workers stop holding for complexity with no setting change. Phase dispatch passes `FLEET_WORKER_AUTONOMY` only when it is set; unset, the mode is `TICKET_AUTONOMY`, else `manual`, so such a host sees no change. Set `FLEET_WORKER_AUTONOMY=semi-auto` (or `TICKET_AUTONOMY=semi-auto`) to keep the earlier behaviour.
  - **A ticket's mode can be tightened after it starts and never loosened.** The mode is the strictest one the ticket's log records. Resume a ticket with `--semi-auto` or `--manual` to make it stricter. A ticket started stricter stays that strict when resumed with `--auto`; to run it looser, cancel it and start a new one.
  - **Upgrade fleetd and the worker plugin caches together.** A new fleetd with an old worker cache can close a hold row for a ticket the old gate still holds.
  - **Workers must run with no production credentials.** The pipeline does not promise that code it writes is safe against production data.
- **Why.** The first full project run measured both stops: 37 holds, about 113 ticket-hours of waiting. The person's input changed nothing in any hold made for complexity. The one useful stop was an open question, on a simple ticket. No Regression Risk acknowledgement led to a change. The checks that found real problems came after the code existed: plan review, PR review, verify and acceptance.
- **The contract.** In `auto` mode the pipeline stops for a person only when it has a question it cannot answer.
- **One mode reader, `lib/autonomy.sh`.** `autonomy_effective <log>` prints the strictest `META|autonomy` line of the pipeline log (`manual`, then `semi-auto`, then `auto`). No line, an unreadable log or an unknown value is `manual`. Every gate and merge decision reads the mode through it, so an agent that appends `META|autonomy|info|auto` gains nothing. When a run asks for a stricter mode the preamble now appends a `META|autonomy` line after `META|mode-change`; a looser mode writes `mode-change` only.
- **Entry gate in `auto`** (`gate-check.sh`, `_gate_entry_auto`), after the unchanged content and readiness checks, for a ticket of either class: count the open `[needs-human]` questions; pass on a person's approval of the current plan; hold for an open question (`held: open [needs-human] question(s) (<n>) …`, reason `open-human-questions`; a complex ticket also holds when the count cannot be read); else write a policy approval and read the manifest back. The done line is `GATE|gate|done|auto-approved (<class> + auto, <human|policy>, open_human=<n>)`.
- **A policy approval that did not take is a hold, never a pass.** `META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — <cause>`, then `held: default`. So in `auto` mode the gate needs `REPOS_ROOT` in its own environment, also for a simple ticket.
- **The gate writes a policy approval only from a stage at or before the approval point** (no stage yet, `Backlog`, `Todo`, `Approve`, `Ready`). `flow.sh` only warns on a `from` mismatch, and a run of the real `flow.sh human-approve --provenance policy` moved a manifest at `Done` back to `Ready`. For a ticket at `Review`, `UAT`, `Done` or `Canceled` the `auto` gate now writes nothing and holds.
- **Reapprove and implement in `auto`.** With no open question a policy re-approval stands for a complex ticket, so its PR-review rework loop does not wait for a person. A person's approval of an older plan is replaced by a policy approval; when that write does not take the reapprove gate holds (`PLAN_CHANGED_SINCE_APPROVAL`, reason `reapprove-plan-changed`).
- **Regression Risk in `auto`: recorded, not gated.** `regression-risk.sh check` takes `--log-file`, prints `REGRESSION_RISK_GATE=recorded`, logs `IMPLEMENT|regression-risk|done|recorded, not gated (auto): risk=<id>` and emits one `regression-risk-recorded` outbox event per risk version (new in the vocabulary; projects nothing). No acknowledgement is written. With no log or an unreadable mode the check gates as before. `hand-edit`, `record-failed`, `section-removed` and `provenance` stop the ticket in every mode. In `auto` mode `approve.sh` and the hold messages no longer say an acknowledgement is owed.
- **Known limit: where the risk is read.** A recorded Regression Risk is in the ticket's notes.md and its plan. It is **not** in the appraisal comment on the tracker, and fleet sends no message for it.
- **Merge.** One rule in three places (`merge_blocked_reason`, `auto-merge.sh`, fleetd's `run_auto_merge`), held equal by a 30-row table test. A complex ticket's pull request is merged by the pipeline only with requested mode `auto`, a log whose effective mode is `auto`, and every recorded outcome label `Smooth` (a `Smooth` appended after a Rough or Hard allows nothing). An epic Merge Policy still wins. A simple ticket whose log records `manual` is no longer merged when resumed with `--auto`.
- **Known limits of the merge.** **Rough and Hard pull requests of complex tickets still wait for a person's merge** (most complex tickets on the run were Rough). A project with no required checks has only agent review before a pipeline merge. A squash merge is undone with `git revert`; a migration that already ran is not.
- **Known limit: a tracker comment on a policy-approved ticket is read by no one.** Comments are read by gate reconcile, which runs only after a person's approval. To stop such a ticket, cancel it.
- **Tickets already held at upgrade.** In `auto` mode a ticket held only for complexity passes on its next router run (`detect-resume.sh` routes it to the entry gate) or its next fleet probe. A ticket stopped at `REGRESSION_RISK_UNACKNOWLEDGED` is not released by itself; it resumes only on the next fleet resume or manual run.
- **Open-question holds are visible.** `open-human-questions` is now an approval-type hold reason: fleetd makes a hold row and sends one tracker comment and one Slack message, with the sentence `The plan has a question that only a person can answer, so the ticket waits for a person's approval.`
- **fleet-controller 0.72.0.** In `auto` mode the hold reconcile probe itself performs the policy approval write, so rows held for complexity close within one `FLEET_GATE_RECONCILE_INTERVAL`; fleetd needs `REPOS_ROOT` and a resolvable `flow.sh`. A row whose gate already passed in the ticket's own log is closed without a probe, but only when the ticket's manifest records the approval too (a person's, where the hold needs a person); a log line alone closes nothing. `features.json` states how `auto` and `semi-auto` differ.
- **Evidence.** `human-cost-report.sh --json` has `score.approvals_by_class` (approvals per class by provenance). The confounded sentence, in the report and in `/ticket-retro`, now names "a person's approval where one is recorded".
- **Not changed.** `approve.sh`, `reject.sh`, `regression-ack.sh` and every person-only rule; `manual` mode; the complexity score; the plan review; the outcome, PR-review and Merge Policy rules of a merge; every workflow trigger and stage.

## 0.184.0 / fleet-controller 0.71.0 (2026-12-05) — one walkthrough video per epic; fleet says when it can be built

- **Why.** On the first full project run the owner had no look at the product as a whole until the end. Each ticket had its own recording, but no command put the screens of one epic into one video, and nothing said when an epic was ready to be watched.
- **`record-stitch.sh video --epic <EPIC>`.** The tickets are the `children` of the epic's local manifest (`$REPOS_ROOT/.ticket-auto/initiatives/<EPIC>/epic/manifest.json`). After that everything is as for the same tickets given by hand: every option works, every frame rule is the unchanged one (`RECORD_ALLOWED`, status `ok`, the latest VERIFY attempt, the file-name and path checks). The default output is `./recording-<EPIC>-epic.mp4`. `/ticket-record-stitch --epic <EPIC-ID>` runs it.
- **Exit codes of the `--epic` form.** Exit 2, with nothing written: `--epic` with no value, given twice, or together with a ticket id; an epic id that is not well formed; no epic manifest, a manifest that cannot be read, or `REPOS_ROOT` not set (the message names the manifest path looked for). Exit 3, with nothing written: the manifest lists no child ticket (`children` empty, absent, not a list, or every child skipped), or no child has a usable frame. A child that is not a ticket id is skipped with a note and does not change the exit code. A child with no workspace or no recordings is left out with a note, as before.
- **Order.** Tickets come in the order of their first frame, as before. `children` is kept sorted as text, so `--order given` with `--epic` is that sorted order, not a dependency order.
- **`--epic` is on `video` only.** `plan video --epic` is a usage error (exit 2) and `clip` has no `--epic`.
- **Known limit: the video shows ticket branches, not the integrated epic.** Each frame was taken when its ticket was verified, on that ticket's own branch. A ticket that ran without `--record` adds nothing.
- **fleet-controller 0.71.0: one Slack message per epic.** The epic scan (`_fleet_scan_epic_branch_ready`) now calls `_fleet_epic_walkthrough_check` for every local epic, with or without a Branch Directive, also at Review or UAT. The first time a scan finds every child Done and at least one child with a non-empty `artifacts/recordings/manifest.jsonl`, it sends one message: fixed text plus the epic id, with the command `bash ~/.claude/skills/lib/record-stitch.sh video --epic <EPIC>`. Fleet renders nothing and uploads nothing; the recording rules are applied when a person runs the command.
- **New flag `FLEET_EPIC_WALKTHROUGH_NOTIFY`**, default `true`, in `features.json`. `false` sends nothing and marks nothing. A project that never records sees no change.
- **Sent at most once.** Before the post the scan claims `<state_dir>/<EPIC>-walkthrough-notify.json` (time and child count) with a write that fails when the file exists. Two scans at the same moment, or a scan after a restart, post once. Any process that runs the scan may be the sender: the one-shot dashboard, `fleet-monitor.sh` or fleetd.
- **"Done" is the pipeline's own record** (`ticket_pipeline_terminal_done`: the pipeline log and the merge record), not the tracker column.
- **Known limits of the message.** It is a hint, and in some cases it is not sent. A Slack failure after the claim loses it, because `fleet_slack_post` reports success in every case. A wiped state dir lets it be sent again. There is no message for an epic first seen at stage `Done`, for a child added after the message, or for an epic with a cancelled child (its children are never all Done). There is none while the scan returns early (`get_issue` or `epic-branch.sh` not loadable), and none while a scan cannot find a child's ticket directory from its current directory or `REPOS_ROOT`; in that last case nothing is marked, so a later scan from the tickets root sends it. With Slack not configured the epic is still marked and the message is a log-only line, which the detector does not keep.
- **The message does not promise a video.** A non-empty recordings manifest does not prove a usable frame, so the text says the command builds the video when usable frames exist.
- **Not changed.** The workflow, every trigger, event and stage, `record.sh`, the planner half of `record-stitch.sh`, fleetd's Python (it runs this scan through bash) and the scan's JSON result.

## 0.183.0 (2026-12-05) — PR review rows carry a severity; minor findings are noted, not fixed

- **Why.** On the first full project run a PR review round ran for every requirement row that was not `✅`, however small the point. A small remark cost a full implement, verify and review round, and the points that did not matter were written down nowhere a later reader would find them.
- **The rule.** Each coverage row that is not `✅` carries a severity the reviewer sets: `blocker`, `major`, `minor` or `nit`. One threshold decides: a row at or above it is a **gap** and is fixed in a review round; a row below it is a **note**, recorded and not fixed in this ticket. The default threshold is `major`, so `minor` and `nit` rows no longer cause a round.
- **Floors, in bash** (new `lib/pr-review-severity.sh`). A row with no severity or an unknown word is `major`. A `❌` row is at least `major`. A design row (`Design: '…'`) is at least `major`. So a reviewer that writes nothing gives the earlier behaviour. Bash does not judge the reviewer's severity beyond these floors.
- **New field `PR_REVIEW_FIX_SEVERITY`.** The environment first, then the tickets root `CLAUDE.md`, then `major`. An invalid value warns and gives `major`; an invalid environment value does not fall through to `CLAUDE.md`. `/ticket-env-check` prints one row when the field is set (`warn` when invalid, never an issue). `PR_REVIEW_FIX_SEVERITY: nit` gives the behaviour before this version.
- **Bash prints the verdict.** New subcommand `pr-review-comment.sh verdict --rows FILE [--adr-block] [--log-file F]` prints `VERDICT`, `PHASE_VERDICT`, `MET`, `TOTAL`, `GAPS`, `NOTES` and `THRESHOLD`. `ticket-pr-review` runs it once at Step 5.6 and copies the output at six places; the two emoji-to-verdict mapping paragraphs, which did not say the same thing, are gone from the skill. `PHASE_VERDICT` is `BLOCK` for a `❌` gap row or a blocking ADR verdict, `WARN` for any other gap, `PASS` otherwise.
- **Comment format.** The table is `| # | Requirement | Severity | Status |`. The comment has a `**Fix threshold:**` line, and a note row is marked `(note)` in its Severity cell. A pass that has notes reads `✅ No gaps to fix — <n> notes recorded`. The skill renders the comment to `{ticket-dir}/pr-review-comment.md` and posts that file. `parse` reads both formats and never reads the environment: a comment written before this version is read with every row that is not `✅` as a gap. `parse` adds `NOTES=`, `THRESHOLD=` and a `GAP` / `NOTE` / `OK` tag and the severity on each `ROW` line; `GAPS=` counts gap rows only.
- **Iterate fixes gaps only.** `ticket-pr-iterate` Step 2c takes the `ROW` lines tagged `GAP` and never plans a change for a `NOTE` row. Rows read from `pr-review-session.md` are all gaps.
- **Review Notes.** New `lib/review-notes.sh`: after the comment is posted, the notes of that review are written under `## Review Notes` in the ticket's `notes.md`, one marked block per PR. A later review of the same PR replaces the block; a review with no notes removes it; the rest of the file is kept byte for byte. It takes the `notes.md` lock that `append_correction` uses. A failed write logs `META|review-notes|warn|notes.md not updated` and the review goes on. No phase creates a ticket from a note.
- **Evidence.** `verdict --log-file` writes one `META|pr-review-severity|info|{json}` line per review: `rule: 2`, the threshold, the counts, and for each row that is not `✅` its number, status, the reviewer's severity and the effective one. No row text. The `run` record in `runs.jsonl` gains `review_notes` and `review_rule` after `review_iterations`.
- **Known effect: `review_iterations` falls for the same code**, because small findings no longer cause a round. `review_rule: 2` marks the runs made under this rule (`null` before it); compare like with like.
- **Known effect: a `PASS` can have fewer requirements met than the total**, because a note row is not `✅`. The phase inspector's "review PASS + critique WARN" finding in `inspect-verifiers.sh` (observe only, not changed) may appear more often.
- **Known limits.** Nothing in bash checks that the agent copied the verdict faithfully; the `META|pr-review-severity` line and the phase result can be compared afterwards. A reviewer can mark a partly addressed requirement `minor`; the PR comment, `notes.md` and the log line all show it. The `notes.md` lock guards only writers that take it.
- **Not changed.** The workflow, every trigger and event, the round counter and its limit of 3, `phase-route.sh`, `detect-resume.sh`, the dispatch table, the PR review agent file and fleet-controller.

## ticket-planner 0.91.0 (2026-12-04) — one UI foundation per plan, a design map, and one `DESIGN_ROOT` for planner and pipeline

- **UI foundation rule.** In the first full project run each UI ticket built its own theme, layout and shared components, because no ticket owned them and nothing made UI tickets wait for one. The Specify prompt now asks for one answer when a plan has two or more UI specs (a `## Navigation Path` and a Scope that is not backend-only) and no created ticket. Either one foundation spec, marked `ui-foundation` on its `## Labels` line, that every UI spec is directly blocked by. Or `ui-foundation:existing` on one UI spec, with the location of the existing parts in its Description. The prompt states the foundation spec's shape (`chore`, `Kind: enabler`, `**Verify mode:** build-only`, no Navigation Path), and a fixture proves that shape passes the body check, Crosscheck and strict readiness. The tokens never reach the ticket or the tracker.
- **Crosscheck family `planner-crosscheck-ui-foundation.sh`**, warn only: `UI_FOUNDATION_MISSING` (no answer), `UI_FOUNDATION_DUPLICATE` (more than one answer), `UI_FOUNDATION_NOT_BLOCKING` (a UI spec with no direct `blocked-by` to the foundation spec). None halts Crosscheck. The family reports nothing once a ticket of the initiative exists.
- **The person sees these warns.** `COMPLETED.md`'s Warnings section lists the `UI_FOUNDATION_*` warns of the latest Crosscheck run. Before, a Crosscheck warn reached only the state log.
- **Design map** (`planner-design-map.sh`). Bash writes one table with a row per UI spec: screen (last step of the click path), design files, spec, ticket. It is a marked block in `specs/INDEX.md`, written at Crosscheck and refreshed with ticket ids at the Completed phase, which also copies it into `COMPLETED.md`. A design file two specs name is marked with the other slugs. A spec with no valid design reference shows `missing`.
- **`DESIGN_ROOT` resolves one way** ([#943](https://github.com/willard-pro/claude-plugins/issues/943)). `_planner_design_root` now returns the pipeline's `design_ref_root`: a relative root is taken under `REPOS_ROOT`. The Specify prompt shows a root under `REPOS_ROOT` as relative and says a design path is never absolute. New helper `planner_pipeline_lib_path` finds a `ticket-auto-pipeline` lib file (plugin cache, `~/.claude/skills/lib`, sibling checkout).
- **Costs, accepted.** Every UI ticket waits until the foundation ticket is `Done`. With per-ticket UAT that means the person passes the foundation through UAT first. On a shared branch the foundation edges make the UAT policy `epic`. A foundation under UI specs that already chain is chain depth 2, so a plan of 3 or more specs is recommended a shared branch.
- **Known limits.** Bash does not check an `existing` claim. A plan written before this version with several UI specs logs `UI_FOUNDATION_MISSING` at its next Crosscheck (a warn). No new flag. No pipeline file changed.

## 0.182.0 / fleet-controller 0.70.0 (2026-12-04) — one approval covers the Regression Risk; hold messages state the question

- **Why.** On the first full project run a complex ticket with a Regression Risk stopped twice for the same person: at the Approve gate (`approve.sh`) and again at IMPLEMENT Step 1 (`regression-ack.sh`). The risk is recorded before the first stop, but nothing showed it there. The hold messages also did not say what was being asked.
- **One confirmation.** `approve.sh` now shows, before its one question, the `## Blast Radius` targets and the Verification Plan rows notes.md holds (for reading; at most 12 rows each, a row cut at 160 characters), the plan, and last every version of the Regression Risk no person has acknowledged, in full. With a risk on screen the answer to type is the 12-character id of the last risk version shown; with none it is the ticket id, and the prompt is as before. That one answer records the approval, the plan binding and one acknowledgement for each version shown and for no other.
- **What is recorded.** The acknowledgement is the same `regression_acks` manifest entry and the same `gate-released` event `regression-ack.sh` writes, with the same idempotency key, plus `via: "approve"` in the event. It is written after `human-approved`. Nothing is written before the answer; a plan, a risk section or a list of waiting versions that changed while on screen records nothing (exit 6).
- **Never a risk it could not show.** When the risk cannot be read or is not plain text, `approve.sh` says so, asks for the ticket id and approves the plan only (`regression_risk=withheld`). For a ticket already approved for its plan it shows and acknowledges no risk (`regression_risk=outstanding`).
- **New output and exit code.** `regression_risk=none|acknowledged|outstanding|withheld`, `regression_risk_versions=<n>`, and `regression_ack_event=written|failed` when an acknowledgement was attempted. Exit 20: the plan is approved but the acknowledgement was not recorded; the output names the `regression-ack.sh` command, and the IMPLEMENT gate holds as before.
- **`regression-ack.sh` stays**, with the same prompt, output and exit codes, and now shares one implementation with `approve.sh` (`regression_ack_collect`, `regression_ack_unchanged`, `regression_ack_record` in `lib/regression-risk.sh`). One difference: a run aborted at the prompt no longer records the risk version it read.
- **Known limit.** A ticket that is never held at the entry gate (a simple ticket in auto or semi-auto mode), and a risk that changes after a still-valid approval, still use `regression-ack.sh`.
- **Hold messages state the question.** New `lib/hold-question.sh`. The tracker comment, the Slack message and the router's gate-held text give the reason sentence, for a `complex-ticket` hold the fired complexity axes from the first `META|complexity-axes` line (`Complex because of: multi-service (2), blast-radius (3).`), and at an entry hold with an open risk `Approving also acknowledges the recorded Regression Risk.` Each names one command, `approve.sh`. Only axis names from a fixed list, integer weights and fixed sentences are sent to the tracker and Slack; a name outside the list is counted, never printed, and nothing is copied from notes.md.
- **Report.** `human-cost-report.sh` counts an approval and the acknowledgements of the same run as one action and never as a release without a hold; such a release closes an open regression hold when there is one. The saved stop shows as a missing `regression-risk` hold row.
- **Not changed.** Who may approve or acknowledge (a person at a terminal; agent and fleetd-worker contexts are refused by every write), when a gate holds, every `GATE` log line and exit code of `gate-check.sh`, the regression gate at IMPLEMENT and its messages, and the risk fingerprint.
- **fleet-controller 0.70.0.** `gate_hold.hold_question` runs `hold-question.sh` once per new hold and passes the line to the tracker comment and Slack; a failure leaves the earlier text. `fleet_notify_gate_held` takes the pipeline log as a 6th argument (`fleet-reconcile.sh` passes it) and, with no reason given, says "The ticket is waiting for a person's approval." instead of "Complex ticket held at the Approve gate".

## 0.181.0 (2026-12-03) — human-cost evidence: approvals, gate releases and complexity sources are recorded; a report computes the wait

- **Why.** On the first full project run a person's attention was the scarce resource, and the pipeline could not say how long it waited at a gate or whether a gate changed anything. Several records were missing or wrong: a complex ticket approved in auto or semi-auto mode had a `gate-held` event and no `gate-released`; `human-approved` carried no data and was also written for policy approvals; the runs.jsonl `human` record read a tracker label nothing writes any more.
- **No behaviour change.** No gate decision, approval rule, routing or tracker projection changes, and there is no flag. Every addition is a record.
- **Gate release.** The entry gate emits `gate-released{provenance:"human"}` on every pass that rests on a person's approval, now also Check 2.8b. The idempotency key `<tid>:gate-released:<plan id 12>:<recorded_at>` keeps a re-run of the gate from writing a second one.
- **Approval.** `human-approved` carries `provenance` (`human` or `policy`). `approve.sh` stores who approved in `approved_plan.by` (`TICKET_APPROVE_BY`, else `git config user.name`, else `$USER`). A new manifest field `last_approval` (`provenance`, `at`, and for a person `by` and the 12-hex plan id) stays after the approval is cleared at the end of implementation, so a finished run still has it. No gate, router or resume check reads it. The name stays in local files and is never sent to the tracker.
- **`META|complexity-axes|info|<json>`.** Written once per ticket next to `META|complexity`: class, sweep score, blast score, the axes that fired, and a `source` of `sweep`, `blast-escalation`, `fast-path-keyword`, `planner-strategy` or `unknown` (`get_complexity_axes` in `notes-parse.sh`). Notes it cannot read give `unknown` and never change the gate.
- **Gate reconcile.** `gate-reconcile-finish.sh` logs `GATE|reconcile|info|amended #N` when it appends to the plan, and `GATE|reconcile|done|clean — answers recorded` for a clean pass in a cycle that amended. Resume, finalize and fleetd match the `reconcile|done|clean` prefix, so routing is the same (pinned by new tests).
- **runs.jsonl.** The `human` record reads `approved_at`, `approved_by` and `approval_provenance` from the manifest and gains `approval_state` (`current` or `cleared`); it is written without `LINEAR_API_KEY`. `human_actions` and `comment_words` are `null` without a key and on a failed tracker fetch (before: 0). The `merge` record gains `merged_by`.
- **Report: `bash ~/.claude/skills/lib/human-cost-report.sh [--json]`** (`lib/human-cost-report.sh`), run from the tickets root. It prints the wait from hold to release per gate kind, the holds where the person changed something, the human actions per ticket, and complexity class against outcome by the source of the class, with `retro.sh`'s confounded rule. Bash and jq only: no model, no network, and it writes nothing. It ends with a list of what it cannot see. Waits are wall-clock time.
- **fleet-controller** is unchanged in behaviour (one docstring, one test) and keeps its version.
- See root `CLAUDE.md` § Human-cost evidence and README "Human Decisions".

## 0.180.0 (2026-12-03) — reviewer evals: a real-model regression guard for reviewer prompts, with a committed stamp

- **Why.** A reviewer agent's prompt could be edited and merged with no check that a real model still writes output its parser accepts, or still catches what it used to catch. Flag decisions on reviewer findings waited on recall and false-alarm numbers nothing produced.
- **`make eval GROUP=<plugin>/<group>`** runs Claude Code's `claude plugin eval` on a group of cases with a real model and grades every run with the agent's production parser (`scripts/eval-run.sh`, `scripts/eval-grade.sh`). The prompt each case sends is the one the production builder renders, committed as `spawn-prompt.tmpl` and held in step by a drift test (`make eval-render`). It runs on a maintainer's machine and login only: it refuses in CI, and in an agent session unless the person set `EVAL_AGENT_BUDGET_USD`; a group cap and a daily cap apply.
- **Stamp and gate.** A regression run that passes 3 of 3 writes `<plugin>/evals/<group>/stamp.tsv`. `make check-evals` (`scripts/check-eval-stamp.sh`, now part of `make test` and CI's `gates` job) compares the working tree with each stamp using no model, no network and no base ref, and names the command that refreshes a stale group. Every `agents/*.md` must be owned by a group or listed with a reason in `scripts/eval-unowned.tsv`.
- **`make eval-accept GROUP= REASON=`** lets a person accept an edit of at most 5 lines, twice per group, without a run. The gate lists every accept until the next real run.
- **Pre-PR hook.** A tracked `.claude/settings.json` registers `scripts/hooks/eval-stamp-guard.sh`, which denies opening a pull request from a Claude Code session while the gate fails. It never starts an eval and fails open.
- **First group: the DoR semantic agent** (`ticket-auto-pipeline/evals/dor-semantic/`): 3 regression cases, a sensitivity case (a deliberately broken prompt the suite must catch), and a `TEST_DATA_GAP` recall set of 30 planted defects and 12 clean controls with a frozen holdout, reported by `scripts/eval-recall-report.sh`. Recall is measured for decisions and never gated.
- **Not changed.** No skill, agent, library or runtime behaviour of any plugin. The plugin directory gains `evals/` (fixtures, about 340 small files).
- See root `CLAUDE.md` § Reviewer evals.

## 0.179.0 / ticket-planner 0.90.0 (2026-12-03) — UI tickets name their design; verify and PR review compare the screen with it

- **`## Design reference`** ([#858](https://github.com/willard-pro/claude-plugins/issues/858)). UI tickets carried no link to the wireframe or mockup they were built from. Criteria checked the copy, so a screen with the right text in the wrong layout passed readiness, verify and review. The `feature` and `improvement` templates now have a `## Design reference` section. It has a `**Design:**` line naming the design files (relative to the project's new optional `DESIGN_ROOT`) and a `| Region | Decision |` table, with each region `match`, `deviate: <reason>` or `defer: <what shows in its place>`. A screen with no design says `**Design:** none — <reason>`. New `lib/design-ref.sh` is the one reader.
- **Readiness: `DESIGN_REF_MISSING`.** A feature or improvement with a Navigation Path and a non-backend Scope, but no usable section, gets this code. It is advisory, and hard only when the project declares `DESIGN_ROOT` (in the environment, or as a field in `$REPOS_ROOT/CLAUDE.md`). Projects without one see no new blocking code. `/ticket-env-check` reports `DESIGN_ROOT` when it is set.
- **ticket-verify design compare** (`references/design-compare.md`, browser mode only, loaded only when the section names design files). After the criteria, verify screenshots each changed screen at 1280px and 390px into `artifacts/design-compare/`, next to copies of the design files. It then marks each region `present`, `missing`, `deviate` or `defer` (`design-ref.sh mark`) by comparing layout only: placement, order, what stays fixed. Pixels, colours and fonts are never compared. A `match` region marked `missing` or `deviate` fails verify. To keep the skill inside its size ceiling, some wording elsewhere in ticket-verify was trimmed.
- **ticket-pr-review** adds one row per `match` region (`design-ref.sh review`): ✅ present, ❌ missing or different, ⚠️ never checked. So the review verdict is not ✅ while a designed region is missing.
- **Planner (0.90.0).** The Specify prompt asks every UI spec for the section and for 1-3 layout criteria per screen ("At 390px Cancel and Continue stay fixed to the bottom"). A region the scope cuts becomes `defer`, never silently dropped. The prompt says whether `DESIGN_REF_MISSING` blocks this project. The section passes through ticket composition unchanged.
- **Design files stay inside `DESIGN_ROOT`.** The ticket body is tracker text anyone can edit, so `design-ref.sh init` copies a design file only when `DESIGN_ROOT` is set, the path is relative with no `..`, it resolves (symlinks followed) to a regular file inside `DESIGN_ROOT`, and it is an image, HTML or PDF file. Any other path is reported `DESIGN_FILE_REFUSED` and never read, so a `**Design:**` line cannot pull `~/.ssh` or another private file into the verify artifacts.

## 0.178.0 / fleet-controller 0.69.0 (2026-12-03) — an environment stop is not a VERIFY attempt; a stack with no env-start.sh is pre-started

- **An environment block is not a VERIFY attempt** ([#865](https://github.com/willard-pro/claude-plugins/issues/865)). A VERIFY that never judged code (the stack would not start, the lock timed out, a worktree failed, the served checkout was wrong or unverified, or seeding failed) still counted toward the cap of 2, and after a crash `VERIFY_LAST=fail` sent the ticket back to re-implement code that was never tested. `verify-checkpoint.sh` now lists these gate-stop codes in `VERIFY_ENV_BLOCK_RE`; an attempt holding one is not counted, and the new `verify_latest_env_block` (CLI `env-block`) names it. `verify-retry-decide.sh` returns `VERIFY_DECISION=env-blocked` (with `VERIFY_ENV_BLOCK=<code>`), and the router stops for a person instead of re-implementing. `detect-resume.sh` leaves `VERIFY_LAST` empty, so a resume goes straight back to verify. fleetd's `_verify_attempt_count` ports the same rule under the existing parity test (fleet-controller 0.69.0). The discount is read from the log: a forged env stop gains an agent nothing, since the router and fleetd both stop on it.
- **No `env-start.sh` means a pre-started stack** (#865). `verify-env-up.sh up` no longer needs an `env-start.sh` in the tickets root. Without one it starts nothing, logs `META|verify-env-start|info|`, and probes `LOCAL_URL` with curl (`VERIFY_ENV_PROBE_TIMEOUT`, default 5 s). If nothing answers it is a `VERIFY_ENV_NOT_STARTED` gate-stop ("the stack must be pre-started"); otherwise the served-checkout check runs as before. The `verify-worktree-unwired` warning is no longer written when there is no `env-start.sh`.
- **Every env stop is now a gate-stop.** A lock timeout writes `VERIFY_LOCK_TIMEOUT` and an `env-start.sh` failure writes `VERIFY_ENV_START_FAILED`, in addition to the lines they wrote before, so the attempt counter can see them.

## 0.176.0 (2026-12-02) — answers keep the approval, a moved base warns, the inline claim check is no longer a warn

- **Gate-reconcile records the approver's answers through a script** ([#920](https://github.com/willard-pro/claude-plugins/issues/920)). The plan binding (0.140.0) already accepts an `## Amendment #N` section appended after a person's approval, but the reconcile agent wrote the answers itself and could edit the plan in place, add CR bytes or skip the blank line, which held the ticket with `PLAN_CHANGED_SINCE_APPROVAL`. New `gate-reconcile-finish.sh <TID> amend --body-file F` appends the section in the accepted shape (control bytes dropped, text that is still not plain refused with exit 3, a re-run a no-op) and reports `PLAN_BINDING=`; an approved plan edited any other way still holds for a new approval and is now named with `META|plan-binding|warn|RECONCILE_PLAN_EDITED`. The gate itself is unchanged. Step 6 of the skill uses the script and forbids any other plan edit.
- **`PLAN_BASE_MOVED` warning before IMPLEMENT** ([#922](https://github.com/willard-pro/claude-plugins/issues/922)). New `lib/plan-base-moved.sh`, run by ticket-implement Step 3 once the worktrees exist: it diffs the base ref as it stood when the plan was written against the base ref now and lists the changed files the plan names, or tests named after them. On a match it writes `META|gate-warn|warn|PLAN_BASE_MOVED — …` and the agent re-reads those files before editing. Warn only, no new gate.
- **The inline claim check is the design** ([#917](https://github.com/willard-pro/claude-plugins/issues/917)). Phase agents have no Agent tool, so ticket-appraise Step 3.5c checks its claims itself; it logged `META|gate-warn|warn|CLAIM_VERIFY_SELF_CHECK` on every normal run. It is now an `info` line and the skill says inline is intended. A router-spawned verifier was not built: the verdicts are applied inside APPRAISE before Step 4, so it would split the phase.

## 0.175.1 (2026-12-02) — spawn brackets close their own helpers; skill pins follow the installed version

- **`spawn_agent_post` stops its own pinger and watchdog** ([#910](https://github.com/willard-pro/claude-plugins/issues/910)). The stop files only ended them at their next wake-up, 60-90 s later, so the sweep reaped them as orphans after every bracket (about 18 `META|orphan-reaped` warns per ticket). Post now signals the PIDs its own spawn-meta names, only when the ledger holds them with matching start ticks, and drops them from the ledger. `orphan-reaped` now means a bracket really died. An explicit `PHASE=`/`STEP=` matching the open meta (`router-step.sh inspector-done`) reads the meta's log file and PIDs, so the inspector bracket now gets its terminal line.
- **Late bracket for a skipped `spawn_agent_pre`** ([#916](https://github.com/willard-pro/claude-plugins/issues/916)). A post with an explicit `PHASE=` and no matching meta or open log bracket writes the missing `|waiting|` line (`opened late by spawn_agent_post`) and one `META|spawn-unpaired|warn|`, so phase-route and detect-resume find a bracket. The router's spawn template now says every `STEP=…` block is `spawn_agent_pre`'s argument list.
- **Skill pin follows `installed_plugins.json`** ([#915](https://github.com/willard-pro/claude-plugins/issues/915)). Any session start rewrites `~/.claude/skills/lib/.plugin-root`, so an older session resuming could pin an old cached version's SKILL.md. A cached root that is not the installed version now loses to the installed one (new `tap_installed_find`), and `spawn_agent_pre` logs `META|skill-drift|warn|`. A `--plugin-dir` checkout still wins.
- **`FLAGS=`, not `EXTRA_FLAGS=`** ([#921](https://github.com/willard-pro/claude-plugins/issues/921)). The phase-inspector spec block used `EXTRA_FLAGS`, which `spawn_agent_pre` rejects, so the inspector spawn had no bracket; the IMPLEMENT and VERIFY blocks carried a copy-pasted `--mode extract` that only the guidance extractor reads, now removed. A test checks every spec-block key against `spawn_agent_pre`'s parameters.

## 0.175.0 (2026-12-02) — PR review never merges a complex ticket's PR (GitHub #903)

- `lib/branch-resolve.sh` `merge_blocked_reason`: after autonomy and the epic
  Merge Policy, the ticket must be `simple`. A complex ticket, or one whose
  complexity cannot be read, now returns `complex ticket (no merge policy)
  requires human merge` / `ticket complexity unknown requires human merge`.
  Complexity is read from the ticket's notes.md `## Complexity` Score and from
  `$COMPLEXITY`; `complex` from either source wins. Before, `pr-merge-gate.sh`
  (ticket-pr-review Step 6b) checked only autonomy and Merge Policy, so with no
  epic Merge Policy the review agent merged complex PRs that `auto-merge.sh`
  would have skipped.
- Step 6a (`pr-review-transition.sh`) uses the same function, so a complex
  ticket's passing review is now a pending human merge: a per-ticket ticket
  goes to UAT, an epic child stays in Review (#412, #765). It no longer closes
  to Done with its PR open.
- `lib/auto-merge.sh` calls `merge_blocked_reason --skip-complexity`: its own
  step 2 checks complexity (a silent skip, as fleetd's `run_auto_merge` does),
  so its output and log lines are unchanged.
- Tests: `test-pr-merge-gate.sh` (complex skipped, complex from notes.md,
  notes beat a stale env value, unknown skipped, simple from notes.md merges,
  and both merge paths given the same inputs agree for simple and complex),
  `test-branch-resolve.sh`, `test-pr-review-transition.sh`.

## 0.174.0 (2026-12-02) — Durable Playwright MCP setup: one pinned server, passed to fleetd workers

Also fleet-controller 0.66.0. Follow-up to #913 / #928.

- **One pinned server definition.** New `ticket-auto-pipeline/mcp/playwright.json`
  (`@playwright/mcp@0.0.86 --headless --isolated --browser chromium`) is the only
  place the version is written. "Connected" proves only the MCP handshake: a server
  with no `--browser` launches Chrome from `/opt/google/chrome`, and `@latest` moves
  past the installed browser build, and both fail every browser call.
- **fleetd passes it to workers** (`FLEET_WORKER_PLAYWRIGHT_MCP`, default `true`).
  Isolated workers (`--setting-sources project,local`) do not load user-scope MCP
  servers, so a host whose `playwright` server lived in `~/.claude.json` gave every
  fleetd VERIFY no browser tools. Whole-ticket and VERIFY phase workers now get
  `--mcp-config <pinned file>`. Live-tested: `--mcp-config` wins over a project
  `.mcp.json` `playwright`, so fleetd passes nothing when the tickets root (or an
  ancestor) defines one; the project definition stays in force. Each worker gets
  `FLEET_PLAYWRIGHT_MCP_CONFIG` / `FLEET_WORKER_SETTING_SOURCES` from its own argv.
- **`lib/playwright-setup.sh`**: `install` (`npx -y <pin> install-browser chromium`,
  idempotent), `add-command` (the `claude mcp add -s user playwright …` line every
  hint now prints instead of `@latest`), and `probe`/`check`, a real launch over
  stdio (`browser_navigate` on a `data:` URL → `OK` / `FAIL <reason>`).
- **env-check launch rows.** With `READINESS_PLAYWRIGHT_LAUNCH=true` (set by
  `/ticket-env-check`) the readiness rows add `PLAYWRIGHT_LAUNCH` (the session's
  server) and `PLAYWRIGHT_LAUNCH_FLEETD` (the server fleetd workers load), each a
  real browser launch. Off for a plain `env-check.sh` call and in CI.
- **`verify-preflight.sh`**: fleetd's `--mcp-config` file counts as the source; a
  user-scope-only server inside an isolated fleetd worker is a `fail`; a `done`
  line gains `— WARN:` for no `--browser` with no Chrome installed, and for an
  unpinned `@playwright/mcp`. The existing fail cases are unchanged.
- Docs: README "Required MCP Servers" (the stale `@anthropic/mcp-server-playwright`
  entry is gone), `docs/skills/ticket-verify.md` "Playwright MCP setup".
- Tests: `lib/tests/test-playwright-setup.sh` (stub MCP server, no browser),
  `fleetd/tests/test_worker_playwright_mcp.py`.

## ticket-auto-pipeline 0.173.0, fleet-controller 0.65.0 (2026-12-02) — The router commits the plan; `[human]` plan tasks (GitHub #912, #919)

- #912: `lib/appraise-exec-coherence.sh` (ticket-appraise-exec Step 3.4) no
  longer commits. The EXEC agent that runs it may not commit, so agents skipped
  the script, checked coherence by hand and left OpenSpec plans untracked. The
  commit moved to a new router step, `lib/plan-commit.sh`, declared as STEP_2_5's
  `pre_dispatch` and run before `gate-check.sh --mode entry` by the manual
  router and by fleetd (`orchestration.run_step_orchestration`, now with an
  optional `cwd`; the supervisor runs a bash step's `pre_dispatch` before the
  gate). It writes the same `OPENSPEC_ARTIFACT_COMMIT` / `_NOT_COMMITTED` lines
  and artifact-persisted heartbeat as before; no change dir is a silent no-op,
  several is a `warn` line. A commit changes no plan file, so plan binding
  (`plan-binding.sh` hashes the files on disk) and approval provenance are
  unchanged. fleetd's gate-hold probes never commit. `ticket-appraise-agent`
  now says the check commits nothing.
- #919: a plan step agents may not run (a database reset such as
  `make reset-…`, a destructive data command, production access) is planned as
  `- [ ] [human] <command and why>` (ticket-appraise-exec plan rules).
  ticket-implement never runs or ticks one and, when only `[human]` boxes are
  left, raises a HUMAN_HOLD naming them. `return-completeness-check.sh` still
  counts the box as open, so it is never exempt and an agent cannot clear a task
  by calling it human; it reports it apart (`HUMAN_UNCHECKED_COUNT`,
  `HUMAN_UNCHECKED_ITEMS`, `REASON=HUMAN_TASKS_PENDING` when it is all that is
  open), and the verdict gate still holds Done until a person ticks it.
- Tests: `lib/tests/test-plan-commit.sh` (new), `test-appraise-exec-coherence.sh`,
  `test-agent-tool-coverage.sh`, `test-return-completeness.sh`,
  `fleetd/tests/test_orchestration.py`, `test_router_step_supervisor.py`.

## 0.172.1 (2026-12-02) — MAINTENANCE: wiki warns name their findings, ADR gate one finding at a time

- **Actionable adr-check / wiki-verify warns (#909).** `lib/wiki-finalize.sh` captured both
  reports and then dropped them, so every warn read "see command output". Each warn now names
  its first three findings (`CODE path`, `+K more`) and, when a log file is known, saves the
  full report next to the pipeline log (`<TID>-adr-check.txt`, `<TID>-wiki-verify.txt`) and
  names that path. The adr-check report is also printed for the agent. A wiki with no
  `decisions/` store no longer warns on every run: `adr-check.sh` exits 2 there, which was
  logged as "violations found"; the check is now skipped, as `wiki-verify.sh` already does.
  An adr-check setup error (rc 2) is logged as one.
- **ADR gate: one Decisions finding per gate run (#918).** The denied "recording call" was a
  single Bash loop that wrote pre-set `NOT_ARCHITECTURAL` verdicts for all of a ticket's
  Decisions findings at once; the auto-mode permission check denied it as undermining
  oversight, correctly. Not a tool allowlist, hook or guard problem, and no permission rule
  is needed. `wiki-maintenance/references/adr-decisions.md` now requires each finding to be
  classified on its own and recorded with its own `adr-gate-parse.sh` call, never in a loop,
  function or with pre-filled verdicts, and says that a denied recording call is not retried
  in another form: it is logged and left for a person.

## 0.172.0 (2026-12-02) — REPOS_ROOT resolved in fresh agent shells; one ticket per Claude Code session

Also fleet-controller 0.64.2.

- **#902** `flow.sh` and `detect-resume.sh` no longer depend on the caller's shell
  having `REPOS_ROOT`. An agent's Bash call is a fresh shell, so the env sourced in
  an earlier call is gone, and `flow.sh` refused with exit 13. New
  `lib/repos-root-resolve.sh` fills it from the ticket env file (read, not sourced),
  else `./CLAUDE.md` — the rule `ticket-create/create.sh` already used. `flow.sh`
  logs one `META|flow-env|info|` line when it resolved the root itself. #818 rules
  apply: the two sources must agree and be plain text, else exit 13
  (`REPOS_ROOT_AMBIGUOUS`); an exported `REPOS_ROOT` is never changed.
- `detect-resume.sh` reports `RESUME_STEP=REPOS_ROOT_UNRESOLVED` (and
  `META|manifest|warn|REPOS_ROOT_UNRESOLVED`) instead of `GATE_STILL_HELD` when a
  held ticket's manifest cannot be read for want of a root, so nobody is told to
  run `approve.sh` again for nothing. The router stops on it; fleetd's
  `adopt_position_via_detect_resume` raises `ResumeAdoptError` (fleet-controller
  0.64.2).
- **#904** Two tickets run in one Claude Code session wrote phase lines into each
  other's pipeline logs. The manual router's preamble (`NEW_RUN=true`) now claims
  the session for its ticket (`lib/session-single-flight.sh`) and refuses a second
  ticket with exit 7 while the first ticket's run is unfinished (no `META|outcome`
  after its last `META|run-id`). New `lib/log-route.sh`: `plog.sh`,
  `spawn_agent_pre`/`spawn_agent_post` and `flow.sh` swap a log named for another
  ticket for the ticket's own log when that log exists, with a
  `META|log-misroute|warn|` line.

## 0.171.2 (2026-12-02) — VERIFY: honest served-check hint, plugin-provided Playwright named

- **Served-check hint (#911).** `VERIFY_SERVED_UNVERIFIED` with no verify worktree asked
  "is REPOS_ROOT set in this shell?" even when the message itself printed the resolved
  root. The hint now names REPOS_ROOT only when it is unset; otherwise it says no verify
  worktree was created for the ticket and names the checkout serving the port (pid, cwd,
  checkout, branch, commit, dirty), from `verify_served_report`. No behaviour change: the
  check still warns (or gate-stops under `VERIFY_SERVED_WORKTREE_STRICT=true`).
- **Plugin-provided Playwright (#913).** `verify-preflight.sh` now also finds a `playwright`
  MCP server that an enabled plugin ships (`enabledPlugins` in user, project and
  project-local settings, resolved through `installed_plugins.json` to the plugin's
  `.mcp.json` or manifest `mcpServers`; a disabled plugin is ignored). It stays a
  `VERIFY_PREFLIGHT_FAILED`: a plugin server's tools are `mcp__plugin_<name>_playwright__*`,
  which the verify agent is not granted, so passing it would be a false pass. The line now
  names the plugin and the fix (add a server named `playwright` at user or project scope)
  instead of claiming none was found. The `PLAYWRIGHT_MCP` readiness row says the same.

## ticket-auto-pipeline 0.171.1, fleet-controller 0.64.1 (2026-12-02) — Fewer false retro triggers and inspector warnings (GitHub #907, #908, #914)

- #907: mirroring a gitignored `.env` into a worktree (`lib/worktree.sh`) is now
  a `decision`/`info` heartbeat event, not a `fallback`. `router-step.sh
  retro-check` condition 3 reads the heartbeat line's category and event fields
  and ignores the designed-path events in `RS_DESIGNED_FALLBACKS`
  (`worktree-env`, for older logs, and `impact-data`, the normal local-grep path
  for a repo GitNexus does not index). Any other fallback event still sets
  `NEEDS_RETRO` and writes `META|drift|warn`. A `|fallback|` string inside a
  message no longer counts.
- #908: retro-check condition 2 accepts `PR-REVIEW|pr-review|done|PASS` as a
  success marker beside `OK` and `N/A`. `auto-merge.sh` still requires `OK`.
- fleet-controller: `phase_dispatch.needs_retro` (the Python port) follows both
  rules (`RETRO_DESIGNED_FALLBACKS`); `test_router_step_parity.py` gains
  fixtures for a PASS review, designed fallbacks, a designed plus a real
  fallback, and a `|fallback|` string in a message.
- #914: `inspect-verifiers.sh` raises `flaky_tests` only when the same verifier
  both PASSed and FAILed within one phase. A PASS from one verifier beside a
  FAIL from another (or the same verifier across phases) is now reported as
  `verdict_disagreement`, which covers PASS + FAIL as well as PASS + BLOCK.
- Tests: `test-router-step.sh` (PASS review is clean; designed fallbacks are not
  drift, a real one is), `test-worktree.sh` (env mirror logs a decision),
  `test-inspect-verifiers.sh` (different verifiers, across phases, a clean run
  whose text mentions attempts), `test-phase-inspector.sh` updated.

## 0.171.0 (2026-12-02) — GitNexus: a pipeline-owned index, detect_changes only where it can see, value-only token changes

- **Pipeline-owned index (#905).** `lib/gitnexus-refresh.sh` used to only warn when a repo
  was indexed solely through the user's own clone, so that index stayed stale for a whole
  epic and appraisal fell back to grep. It now creates a pipeline-owned index clone at
  `<root>/.ticket-auto/worktrees/gitnexus/<owner>-<name>` (`<root>` is the nearest
  ancestor with a `.ticket-auto/` dir), a local clone of the user clone that only reads
  it, then fetches `origin/<base>`, checks it out detached and analyzes it detached under
  the name `<name>-index`. The user's clone is never moved or fetched, and gets a `skip`
  line instead of the per-ticket `META|gitnexus-stale|warn`.
- `lib/gitnexus-preflight.sh pick-index <repo-dir>` prints the index path to query
  (pipeline index first, else the clone's own entry); ticket-appraise Step 2.8 passes it
  as `impact`'s `repo`.
- **detect_changes target (#906).** `detect_changes` diffs the indexed clone's own working
  tree, so in a ticket or review worktree it always returned nothing. New
  `gitnexus-preflight.sh detect-target <worktree> <indexed-path>` decides first:
  ticket-implement Step 5 and ticket-pr-review Step 4.5 skip the call with a `skip` line
  (not a warning) when the index does not cover the worktree.
- **Value-only token changes (#923) — scoring change.** The ticket-appraise blast-radius
  `Edit` column takes a third value, `value-only`: a design token or constant whose value
  alone changes, with name, type and every consumer unchanged. Such a row adds nothing to
  any blast-radius trigger (risk, d=1 callers, flows); `get_blast_radius_override` lists it
  in a new `BLAST_VALUE_ONLY_SKIP` line and `complexity-score.sh blast` writes a
  `**blast-radius:** value-only` line. Only the exact cell counts; anything else stays
  `modifying`. The post-exec re-score on the plan's edited symbols suggested in #923 is
  not part of this release.

## ticket-planner 0.88.0 (2026-12-02) — Crosscheck's bypass and contracts sweeps search the pinned ref

- `lib/planner-crosscheck-bypass.sh` and `lib/planner-crosscheck-contracts.sh` now
  search the Discovery-pinned `repo-ref` worktree, the same tree the citations check
  resolves against (#217). Before, both grepped all of `REPOS_ROOT`: a writer or
  definition that existed only on the live checkout's wrong branch was reported or
  found, and one present on both was reported twice.
- New shared helpers in `lib/planner-crosscheck-repo-ref.sh`:
  `planner_crosscheck_search_excludes` (the anchored exclusions for one initiative,
  idempotent with the worktree setup) and `planner_crosscheck_path_excluded` (the
  path-prefix filter). Each check family runs in its own subshell, so the bypass and
  contracts entry points compute the scope themselves into a dynamically scoped copy of
  `PLANNER_CROSSCHECK_EXCLUDE_PATHS`; the citations check uses the same helpers.
- Stale Crosscheck worktrees (left by an earlier run or another initiative at a ref this
  run did not pin) are excluded from all four searches. A directory counts only when its
  name has `-crosscheck-`, its `.git` is a file and its common git dir is the sibling
  live repo's; a real repo named like that is still searched. Known limit: an initiative
  with no `repo-ref` line excludes nothing, so it still reads stale worktrees, exactly
  as before.
- No live checkout is ever checked out, switched or reset.
- Tests (`test-planner-crosscheck-repo-ref.sh`): a writer and a definition only on the
  live wrong-branch checkout are not reported or found, ones only on the pinned ref are,
  a writer on every ref is reported once, and an initiative with no pinned refs searches
  as before (6 of the new checks fail against 0.87.0).

## ticket-planner 0.87.0 (2026-12-02) — Crosscheck no longer skips the `ledgerly` repo

- `lib/planner-crosscheck-bypass.sh` and `lib/planner-crosscheck-contracts.sh` drop
  `ledgerly` from their exclude-dir lists. It was a band-aid for a live checkout on
  another branch (#217); the citations check dropped the same entry long ago. With it,
  the bypass sweep never saw a second writer inside that app and the contracts check
  never found its existing definitions, so Crosscheck was blind to the one repo it
  checks. This is the prerequisite for the M6 brownfield benchmark, which uses a copy
  of that app.
- Both sweeps still read the live checkout under `REPOS_ROOT`, not the pinned
  `repo-ref` worktree the citations check uses; a checkout on another branch can still
  cause a stale finding there.
- Tests: a second writer and an existing definition inside `ledgerly/` are found, and
  neither exclude list names an application repo (both fail against 0.86.0).

## ticket-planner 0.86.0 (2026-12-02) — The decisions report names a parameter's Open Gap

- Design D8 of planner-open-gap-overlap. For an initiative with both the
  `decisions-section-v1` and `open-gap-overlap-v1` markers,
  `lib/planner-decisions-report.sh` calls `planner_params_gap_overlap` (it never works
  out the overlap itself) and labels each listed parameter row with its gap:
  - a row the rule asked and nobody has answered stays `open`, from-text
    `no answer (open gap: <dimension>)`;
  - a row the cap of 5 held back was `sourced` and is now `defaulted`, from-text
    `planner default (open gap: <dimension>)`, and its `## Decisions` bullet ends
    `the planner's default (open gap: <dimension>).`
- Answered (`human:`) rows are never labelled. An unverified intent copy prints the
  dimension `(unverified)`. Without either marker every output (TSV, `--md`, `--json`,
  body and epic sections) is byte-identical.
- Docs: the "Decisions" section of `ticket-planner/docs/ticket-planner.md` described
  the label as not built yet; it now describes it.

## fleet-controller 0.64.0, ticket-planner 0.85.0 (2026-12-02) — No SIGPIPE on stdin-fed curl and early-exit awk (GitHub #894)

- `fleet-controller/lib/fleet-notify.sh` (`fleet_slack_post`) and
  `lib/run-score-export.sh` (`_score_export_post`) pass the auth header to curl
  with a here-string instead of `printf … | curl -H @-`. The token stays off argv,
  and with no writer process nothing can take SIGPIPE, so under `pipefail` a
  successful send is never reported as a transport failure.
- `lib/tests/test-fleet-notify.sh`: the stub curl now always reads stdin, as real
  curl does, which removes the CI flake in the "sends once" tests. New regression
  test `test_send_succeeds_when_curl_ignores_stdin_under_pipefail` uses a stub that
  never reads stdin and a delayed writer; it fails against the old pipe.
- `ticket-planner/lib/tests/test-branch-directive-gen.sh`: the two `echo | awk
  '…{exit}'` fence extractions (5c, 5d) read from a here-string, so the same race
  cannot fail the test under `pipefail`. Test-only change for ticket-planner.

## ticket-planner 0.84.0 (2026-12-01) — Docs for the decisions report and open-gap overlap (text only)

- Slice D of planner-decisions-report (M5b) and planner-open-gap-overlap (M5c). No
  behaviour change. ticket-auto-pipeline moves to 0.170.0 for its doc edits.
- `ticket-planner/docs/ticket-planner.md`: a new "Decisions: how each one was
  settled" section (the report and its `--md`/`--json` output, the statuses, the
  `## Decisions` body section and its wording rules, the epic `## Initiative
  decisions` section, the create-gate counts line, what happens when a status changes
  after the drafts are ready), and a new "Open Gaps" sub-section under Parameters (the
  rule, the integrity fallback, the cap of 5, the warn lines, the known misses and
  extra questions, the `intent:` hole). Both flags are in the Planner variables table.
- `ticket-planner/CLAUDE.md`: a lib row for `planner-decisions-report.sh`, and the new
  functions in the router, ticket-body, draft-carryover, stop-describe,
  specify-decisions, specify-params and intent-gate rows; the two markers and the
  `META|open-gap|warn` codes in the state-log notes.
- `ticket-planner/state-log-format.md`: `open-gap-overlap-v1` and
  `decisions-section-v1` in the `contract` row, a new `open-gap` row, and a note on
  the `refinement-draft-import` row.
- `ticket-auto-pipeline/docs/dor-readiness.md`: a new "The Decisions section" part
  (strip at entry, hashes keep the section, the evaluator and critique sentences);
  `ticket-auto-pipeline/CLAUDE.md` rows for `_body_without_section` and the evaluator
  sentence.
- Corrected design wording: after a `TESTDATA_CONFIRM` answer that follows a `ready`
  draft, carry-over reads the draft as `stale` and imports nothing, with no
  `not-equivalent draft-passed` line; Refinement scans the real body in full.

## ticket-planner 0.83.0 (2026-12-01) — Initiative review runs in shadow at the draft readiness gate

- planner-initiative-review slice S3. `planner-draft-readiness-gate.sh` sources
  `planner-initiative-review.sh` and, when `PLANNER_INITIATIVE_REVIEW=shadow`, adds
  the two review spawns (`ticket-planner:initiative-review-a-agent` and
  `-b-agent`, id `_initiative`) to the gate run's first spawn list, once per gate
  run, counted in `PLANNER_DRAFT_SPAWN_BUDGET` (they can tip the existing
  `SPAWN_BUDGET` halt). Not emitted while a run-level halt is on disk.
- `planner_draft_readiness_apply` settles the review first
  (`planner_initiative_review_apply`: `_initiative/findings.json` and one
  `META|initiative-review|done|fail` line; never fails the gate, no retry), and the
  pass and halt reports end with an advisory `## Initiative review (shadow …)`
  section. Shadow writes no `findings.r<N>.json`, changes no verdict, opens no
  revise round and never halts.
- `planner_draft_readiness_refresh` no longer prunes `artifacts/draft-readiness/_initiative/`
  (it removed every directory that was not a spec slug).
- Flag off (default): the spawn list, apply output and reports are byte-identical;
  new goldens in `lib/tests/fixtures/blocker-goldens/` (captured before the change)
  pin them, and no `_initiative/` directory is written.

## ticket-planner 0.82.0 (2026-12-01) — Decision counts at the create gate

- planner-decisions-report slice B6 (owner display, design D8). For a
  `decisions-section-v1` initiative, the create-gate halt report (the dispatch
  form and the stop form after Crosscheck) gains one line before `To create:` —
  `Decisions: <c> confirmed, <s> sourced, <d> defaulted, <a> assumed,
  <f> deferred, <o> open — bash lib/planner-decisions-report.sh <INIT> --md` —
  and the describer's `CREATE_GATE` question ends with the same sentence. New
  `planner_decisions_counts_line` (report lib) and `planner_decisions_owner_line`
  (router; loads the report lib only once the marker is seen).
- No new stop, reason or binding; `--answers` never reads the line. Without the
  marker every halt report and describer block is byte-identical (all existing
  halt goldens unchanged; the unmarked describer block is pinned in
  `fixtures/decisions-owner-display/`). Nothing writes the marker until slice B5.
- New halt goldens `create-decisions` and `create-decisions-stop`; new test
  `test-planner-decisions-owner-display.sh` (three-digit counts stay under the
  600-character cut and Slack's 3,000 limit and parse as a v2 human-hold;
  marked and unmarked `--answers` runs write the same state-log lines).

## ticket-planner 0.81.0 (2026-12-01) — PLANNER_DECISIONS_SECTION turns on the Decisions section

- planner-decisions-report slice B5. With `PLANNER_DECISIONS_SECTION=true`,
  `planner_dispatch_gate pre … Crosscheck` writes
  `META|contract|start|decisions-section-v1` once, before the Crosscheck gates,
  while the state log has no `Crosscheck|check|start` line. The flag is read
  only in `_planner_dispatch_contract_mark` and never after Crosscheck started:
  a gate halt in the same `pre` leaves no start line, so a flag set during that
  halt takes effect at the next `pre`. Every draft and ticket body of a marked
  initiative gets `## Decisions` (slice B4), and Epic Gen appends
  `## Initiative decisions` (the decisions no spec names) after the draft
  readiness summary, through the new `planner_epicgen_decisions_block`. A
  failed mark stops the dispatch with an error naming the contract.
- Flag off (the default): no marker, and every body, epic description and halt
  output is byte-identical to 0.80.0.
- `fleet-controller/features.json` lists `PLANNER_DECISIONS_SECTION`
  (`situational`).
- Tests: `test-planner-config-durability.sh` Test 11 (marker timing, one
  process per step) and the new `test-planner-decisions-e2e.sh` (marker written
  by the router, draft/TicketGen equivalence, body baseline under a Linear
  re-rendering, the same `check_ticket_ready` and `check_planned_body` verdicts
  with and without the section, the Epic Gen description, and a decision status
  that changes after the drafts). The fixture initiative of the B4 suite moved
  to `lib/tests/decisions-section-fixture.sh`, shared by both.

## ticket-planner 0.80.0 (2026-12-01) — The Decisions body section and the epic Initiative decisions section (not reachable yet)

- planner-decisions-report slice B4. `planner-decisions-report.sh` gains the
  `decisions-section-v1` contract pair (`planner_decisions_contract_initiative`,
  `planner_decisions_contract_mark`), `planner_decisions_section <INIT> <slug>`
  (one `- <status> — …` bullet per decision attributed to the spec, ordered open,
  assumed, defaulted, deferred, sourced, confirmed; `- None — …` when none; text
  neutralised, `Source:` defused, each bullet at most 300 bytes) and
  `planner_decisions_epic_section <INIT>` (`## Initiative decisions` for the
  decisions no spec names; nothing when there are none).
- New composer entry point `planner_ticket_body_compose_with <spec> <context>
  <block> [refs…]`: the block goes directly before `## Verification Plan`, and a
  spec's own `## Decisions` heading or lookalike is refused only when a block is
  passed. `planner_ticket_body_compose` calls it with an empty block.
  `planner_ticketgen_body` and `planner_draft_readiness_compose` pass the block
  (`planner_ticketgen_decisions_block`) only for an initiative with the marker.
- Nothing writes the marker yet (slice B5 does, behind
  `PLANNER_DECISIONS_SECTION`), so every body is unchanged: the new
  `test-planner-decisions-section.sh` pins the sha256 of 133 bodies composed on
  main (every corpus spec, the business-framing fixtures, TicketGen and draft
  bodies of an unmarked fixture initiative) and goldens for marked bodies with
  0, 1 and 5 decisions, a legacy table-less spec and the epic section.

## ticket-planner 0.79.0 (2026-12-01) — Parameter rows the sealed intent left open are asked

- planner-open-gap-overlap slice C3b. For an initiative carrying the
  `open-gap-overlap-v1` marker, `planner_params_scan` checks the verified intent
  copy once per call and opens every must-ask `## Parameters` row whose
  `architecture:`/`appraisal:` guess overlaps an Open Gap of the sealed intent,
  as if its Source were `default`, with the question `Specify assumed "<Value>"
  from the <family> notes, but the sealed intent left this open (<dimension>:
  "<clause>") — is that right?`. The Source cell is not rewritten. At most 5 rows
  per scan are opened this way (matched-token count, then table order); the rest
  keep their anchored status. Every consumer of the scan (Specify gate and halt
  report, describer, answer intake, Crosscheck) follows unchanged.
- Fallback: grill-me not installed (`unresolved`) skips the rule; an edited,
  missing or swapped intent copy asks every architecture/appraisal must-ask row,
  capped the same way.
- `planner_specify_gate` writes `META|open-gap|warn|<CODE> … [proposal <sha8>]`
  (`INTENT_UNVERIFIED`, `OPEN_GAP_SKIPPED`, `OPEN_GAP_CAP`), once per code and
  proposal version, through its own `_planner_open_gap_tripwire`. The halt
  report's headline names rows sourced only from the plan's own notes and lists
  rows the cap held back.
- `planner-specify-params.sh` now sources `planner-intent-gate.sh`.
- Without the marker every output is byte-identical (pinned by
  `lib/tests/fixtures/open-gap-overlap/unmarked.golden`, captured from the base
  commit); no halt golden changed.

## ticket-planner 0.78.0 (2026-12-01) — Decisions report pinned over the rehearsal corpus

- planner-decisions-report slice B1b (design D9.1, the offline count). The report's
  test now runs it over a copy of every `lib/tests/corpus/s*` snapshot and pins, per
  snapshot, the row count, the rows with no spec, the `acs` total, the legacy note
  and the rows per origin and status (15 rows, 9 with no spec: no snapshot keeps a
  proposal.md, so only questions, cited artifacts, assumptions and test-data rows
  appear). The committed corpus and the staged copies are checked unchanged.
- No library change. Tests only.

## ticket-planner 0.77.0 (2026-12-01) — The open-gap-overlap marker and its flag

- planner-open-gap-overlap slice C3a. With `PLANNER_OPEN_GAP_OVERLAP=true` at an
  initiative's first Specify dispatch, `_planner_dispatch_contract_mark` writes
  `META|contract|start|open-gap-overlap-v1` once, after the four existing Specify
  markers (new `planner_params_gap_contract_mark`). The flag is read there and
  nowhere else; a flag set after Specify, or any value other than `true`, writes
  nothing. Nothing reads the marker yet, so every planner output is unchanged.
- `fleet-controller/features.json` lists `PLANNER_OPEN_GAP_OVERLAP` (default
  `false`, situational).
- Tests: `test-planner-config-durability.sh` Test 10 (each step in its own process).

## ticket-planner 0.76.0 (2026-12-01) — A read-only report of every plan decision and how it was settled

- planner-decisions-report slice B1a. New `lib/planner-decisions-report.sh <INIT>
  [--md|--json]` lists every decision of an initiative from the records that already
  exist (Parameters rows, `### O<n>` outcomes, `- Assumption:` rows, Consensus Open
  Questions, test-data answers and pending `TEST_DATA_IMPLIED` questions, cited
  artifacts), each with a status (`confirmed`, `sourced`, `defaulted`, `assumed`,
  `deferred`, `open`), the specs it applies to and where its value came from.
- It writes nothing: no file, no state-log line, no gate. Untyped Open Questions are
  typed only in a scratch copy. A legacy initiative (no `specify-parameters-v1`) lists
  no parameter rows and prints one note. A new command, so no flag; no existing output
  changes.
- `planner_specify_decisions_all` (`planner-specify-decisions.sh`) reads the answered
  and deferred outcome forms from the same awk pass as the scan. The stop describer's
  `used by` text now comes from `planner_decisions_param_specs`, which also skips
  synth-marked test-data specs; every halt golden is unchanged.

## ticket-planner 0.75.0 (2026-12-01) — Initiative review agents (not wired yet)

- planner-initiative-review slice S2. Two new agents, `agents/initiative-review-a-agent.md`
  (checklist A: a coverage matrix, one row per brief requirement) and
  `agents/initiative-review-b-agent.md` (checklist B: cross-ticket contract findings, including
  Test User vs credentials). Both read only the sealed intent and the draft ticket bodies their
  prompt lists, and have `tools: Read, Write`.
- Their bodies are the measured round-2 offline prompts, copied byte for byte; only the
  frontmatter `name` and `description` changed. Bash derives A findings and re-checks every quote
  (slice S1).
- Nothing spawns them yet: the draft readiness gate hook comes in slice S3, behind
  `PLANNER_INITIATIVE_REVIEW` (default off). No behaviour change.

## ticket-planner 0.74.0 (2026-12-01) — Initiative review lib: bash derives brief-coverage findings and checks quotes (not wired yet)

- planner-initiative-review slice S1. New `ticket-planner/lib/planner-initiative-review.sh`:
  a bash + jq port of the offline `derive_gaps.py`. From a checklist-A coverage matrix it
  drops rows whose brief quote is not in the brief, counts coverage only inside a `- [ ]`
  line or an `## Out of Scope` section of the named ticket, takes the worse of the agent's
  and the derived status, and turns NONE/PARTIAL rows into `uncovered`/`partial` findings,
  then merges findings that quote the same brief line. Checklist-B findings are kept only
  when every quote is, after whitespace normalisation, in its source (no quote = dropped).
- Shadow hooks for the draft readiness gate (`_enabled`, `_due`, `_next`, `_apply`,
  `_report`; flag `PLANNER_INITIATIVE_REVIEW`, `off` default, `shadow`) are in the lib but
  nothing sources it yet: no behaviour change. The gate hook, the two agents and the
  features entry come in slices S2 and S3.
- Tests: `lib/tests/test-planner-initiative-review.sh` with synthetic fixtures; the port's
  output equals `derive_gaps.py`'s on the fixture and, by hand, on the 8 offline round-2
  matrices.

## ticket-planner 0.73.0 (2026-12-01) — Open Gaps overlap rule (pure function, not wired yet)

- planner-open-gap-overlap slice C2. `planner_params_gap_overlap <INIT> [file]`
  (`lib/planner-specify-params.sh`) says which must-ask `## Parameters` rows with an
  `architecture:` or `appraisal:` Source overlap a sealed intent's Open Gap: some
  clause of the gap shares at least 2 significant words with the row's Name and Key.
  `planner_params_gap_rank` orders them by matched words, then table order.
- Nothing calls it yet, so every output is unchanged. It prints nothing without the
  `open-gap-overlap-v1` marker, which nothing writes yet (slice C3a), and the Open Gaps
  reader is slice C1's.
- Tests pin every overlap scenario, a labelled set of 29 synthetic cases (13 true
  positives, 5 known false positives, 4 known false-negative classes, 7 true
  negatives) and a recall fixture with the two real rows the rule is meant to catch,
  using a sealed intent built by grill-me's own render and seal.

## 0.169.0 (2026-12-01) — ticket body readers ignore a `## Decisions` section

- planner-decisions-report slice B2+3 (design D7), shipped before the planner can write
  the section. New `_body_without_section` in `lib/planned-ticket-body-check.sh` (exact
  `## Decisions` heading outside a fence, to the next `#`/`##` heading). `check_planned_body`
  and `check_ticket_ready` apply it once at entry, and `verify_readiness_artifact_text` per
  file, so a bullet saying "test user", "fixture" or `| Layer |` never counts as a section.
  The body, section and unit hashes keep the original body. The verify-mode inputs drop it
  too: `verify_mode_text` (each of plan, context.md and description), `verify_mode_shape`,
  `verify_mode_gate_profile` and `verify_readiness_score`'s mode text, so a bullet saying
  `Test User: None` or `no UI` never turns a browser ticket into api-only.
- A body without the heading gives exactly the same results as before. The new
  `lib/tests/test-decisions-body-tolerance.sh` inserts an adversarial section into every
  DoR fixture and checks that verdict, score, missing and advisory codes, dimensions and
  gaps stay equal, with default settings and with every `DOR_STRICT_*` switch on. It also
  checks `check_planned_body` and `verify_readiness_score`.
- The semantic evaluator prompt gains one sentence when the body has the heading:
  `NEEDS_HUMAN_DECISION` comes from an `open` bullet only. Prompts for bodies without the
  heading are pinned byte-identical. ticket-critique Check 3 gains one sentence: Decisions
  bullets are records, not assumed test data.

## ticket-planner 0.72.0 (2026-12-01) — Open Gaps reader and verified intent copy (read-only, not wired)

- planner-open-gap-overlap slice C1. `planner_intent_open_gaps <intent.md>` in
  `planner-intent-gate.sh` prints one `<dimension>\t<status>\t<gap>` line per row of a
  sealed intent's `## Open Gaps` table (`\|` unescaped, `_Not specified_` empty, CR
  stripped); only the last such heading before `## Intent Seal` counts.
- `planner_intent_verified_copy <INIT>`: rc 0 when `artifacts/intent.md` passes grill-me's
  own `grill-seal.sh verify` and its Content-Hash equals the `META|intent|done` hash (the
  `sha256:` prefix stripped on both sides), rc 2 for a raw idea, rc 1 with `missing`,
  `unresolved`, `edited` or `mismatch`.
- Nothing calls either function yet, so no planner output changes. A new
  `fixtures/open-gap-overlap/grill-me.sha256` test pins grill-me's lib, profile and
  fixture bytes; grill-me itself is unchanged.

## 0.168.0 (2026-12-01) — verify worktrees skip repos the ticket never touched

- GitHub #865. With no `--services` (a layout without `microservices/`, where
  ticket-verify Step 1.6a finds no service), `verify-env-up.sh worktrees`/`up` now take
  only the repos under `REPOS_ROOT` that hold the ticket branch, locally or on origin.
  An untouched sibling repo is skipped with `META|verify-worktree-skip|info|<repo>: no
  branch …` instead of gate-stopping `VERIFY_WORKTREE_FAILED`.
- ticket-verify Step 1.6a says an empty service list is expected for non-`microservices/`
  layouts. Regression test in `lib/tests/test-verify-env-up.sh`.
- Not in this release: a pre-started-stack mode for projects with no `env-start.sh`, and
  not counting an environment BLOCK as a verify attempt.

## 0.167.0 (2026-12-01) — wiki-maintenance finds ai-context.md files from the tickets root

- GitHub #864. `lib/ai-context-find.sh` (wiki-maintenance Step 2.5a) resolves `--root`
  (default `.`) to an absolute path before `find`. Run from the tickets root, as the
  skill says, `find .` printed `./<ticket-dir>/ai-context.md`, which has no `/tickets/`
  segment, so `-path "*/tickets/*/ai-context.md"` never matched. The script printed
  nothing, exited 0, and Step 2.5 was skipped on every run.
- Output paths are now absolute. A `--root` that cannot be entered exits 1 with a
  message, as a `find` failure did before.
- `test-wiki-finalize.sh` covers the tickets root with no args, a relative `--root ..`
  and an absolute tickets path, next to the existing parent-root and `--days` cases.

## 0.166.0 (2026-12-01) — the human-hold parser accepts every planner stop reason

- GitHub #874. `_HH_REASONS_V2` (`lib/human-hold-parse.sh`) gains `DRAFT_NOT_READY`,
  `DRAFT_HARNESS_ERROR` and `REFINEMENT_HARNESS_ERROR`. The planner's stop describer
  prints these three, but the parser rejected them (`REASON '…' is not in the enum`),
  so a headless caller that checks the describer's block could not handle those stops.
  `docs/human-hold-schema.md` lists them.
- Drift guard: `ticket-planner/lib/tests/test-planner-stop-describe.sh` parses a
  minimal v2 block for every reason in `PLANNER_STOP_BLOCK_REASONS`, so a reason added
  to the describer and not to the parser fails CI. `test-human-hold-parse.sh` checks
  each new reason parses as v2 and is still refused in a v1 block.

## ticket-planner 0.70.2 (2026-12-01) — Crosscheck propagation skips typed owner questions

- planner-consensus-questions-stop follow-up (found in slice 2's Crosscheck replay).
  `_planner_crosscheck_accepted_blocks` (`lib/planner-crosscheck-propagation.sh`)
  drops `- OPEN_QUESTION: …` lines before it forms accepted-finding blocks. An
  owner answer that said "accepted" and named two specs was read as a finding
  disposition and could raise a false `RESOLUTION_NOT_PROPAGATED`.
- Only bash-typed lines are skipped, and they exist only under the
  `consensus-questions-v1` marker (`PLANNER_CONSENSUS_QUESTION_STOP`, default off).
  Every other paragraph and finding section is judged as before; a test keeps the
  same text as an untyped bullet firing.

## ticket-planner 0.70.1 (2026-11-30) — Docs for owner questions before Crosscheck (text only)

- planner-consensus-questions-stop slice 7. Text only; no behaviour change.
- **`ticket-planner/docs/ticket-planner.md`.** New section "Owner questions stop the
  run before Crosscheck": the `PLANNER_CONSENSUS_QUESTION_STOP` flag (also a row in
  Planner variables), the `consensus-questions-v1` marker read once at the first
  Consensus dispatch, how bash types Open Questions bullets into `OPEN_QUESTION:`
  lines and their four states, the stop (Readiness first, then pending, then
  changed-but-unapplied), hand edits, the prompt rule, and what is not handled. Headless
  use gains the `CONSENSUS_QUESTION` and `CONSENSUS_ANSWER_UNAPPLIED` rows (ids
  `oq-`/`oqa-`, binding `consensus-answer:question:<n>`, values `keep`/owner
  text/`applied`) and the `STALE_QUESTION`/`ALREADY_ANSWERED` rules.
- **`ticket-planner/CLAUDE.md`.** The router, phase-prompts, stop-describe, answers and
  consensus-gate lib rows name the new functions and both stop reasons.
- **`ticket-planner/state-log-format.md`.** The `consensus-questions-v1` contract
  marker and the `question:<n> keep|changed|applied (round N, by <who>)`
  `consensus-answer` line.
- **next.md** Step 21 M5a: status line.

## ticket-planner 0.70.0 (2026-11-30) — The Consensus prompt asks for owner questions with a plan default (behind a flag, default off)

- planner-consensus-questions-stop slice 6. `planner_prompt_for_phase` runs a
  new filter, `planner_consensus_questions_prompt_apply <phase> <INIT>`, under
  its own switch. For an initiative with the `consensus-questions-v1` marker,
  the Consensus prompt gets one static rule block directly before its
  `## Cited artifacts …` section: one Open Questions bullet per question whose
  answer changes behaviour, each on one line with `Plan default: …`; operator
  prerequisites (merges, env/config values such as `LOCAL_URL` or
  `UAT_POLICY`) and plain statements are not questions; with nothing to ask,
  `None.` and no bullet.
- Every other prompt, and the Consensus prompt of an unmarked initiative, is
  byte for byte what it was (the unmarked prompt's sha is pinned against
  main's in `test-planner-consensus-gate.sh`).

## 0.165.0 / ticket-planner 0.69.0 (2026-11-30) — The stop describer lists owner questions (behind a flag, default off)

- planner-consensus-questions-stop slice 5. Under the `consensus-questions-v1`
  marker, at position Crosscheck and after `CONSENSUS_BLOCKED`,
  `planner-stop-describe.sh` reports the stop the router's consensus gate
  halts on, from the same gate function, read-only:
  - `CONSENSUS_QUESTION` (`KIND input`, `AUDIENCE either`, `BLOCKS
    artifacts/consensus.md`): one question per pending `OPEN_QUESTION` line,
    id `oq-<n>-<hash8>`, binding `consensus-answer:question:<n>`. The question
    and the plan default are each cut at 600 characters and the default is
    restated. Options `keep` and default `keep` only when the line states a
    plan default.
  - `CONSENSUS_ANSWER_UNAPPLIED` (`KIND approval`, `AUDIENCE operator`), when
    nothing is pending: one question per changed line, id `oqa-<n>-<hash8>`,
    options `applied`, no default.
  - An initiative without the marker describes exactly as before.
- ticket-auto-pipeline: the human-hold parser accepts the two reasons in a
  Schema-Version 2 block (a v1 block still refuses them); schema doc row
  updated. Without this the describer's blocks did not parse.
- Tests: the two consensus halt fixtures now check the describer's reason, v2
  parse and stability; describer scenarios for both blocks; the answers intake
  tests run through the real describer (the slice 4 stand-in is gone).

## ticket-planner 0.68.0 (2026-11-30) — Answer owner questions through `--answers` (behind a flag, default off)

- planner-consensus-questions-stop slice 4. `resume <INIT> --answers <file>`
  accepts binding `consensus-answer:question:<n>` (ids `oq-<n>-<hash8>` and
  `oqa-<n>-<hash8>`). The raw value is checked first (`|`, CR, LF, `Answer:`,
  `Applied:`, `CITED_ARTIFACT:`, `TESTDATA_CONFIRM:` refused); the hash is
  re-derived from consensus.md's current nth `OPEN_QUESTION` line
  (`STALE_QUESTION`, exit 2, on a mismatch). A pending line takes `keep` (only
  with a plan default) or one line of owner text of at most 500 characters,
  written as `— Answer: keep (round N, <role>)` / `— Answer: <text> (round N,
  <role>)`; a changed line takes only `applied`, which appends
  ` — Applied: round N, <role>`; a kept or applied line is `ALREADY_ANSWERED`
  (exit 2). Logged as `META|consensus-answer|step|question:<n>
  <keep|changed|applied> (round N, by <who>)`, never the answer text. A crash
  before `human-hold|done` is closed on replay.
- New `planner_consensus_questions_answer_set` / `_item` in
  `planner-consensus-gate.sh` (tmp + mv, CRLF kept, read back before the
  move). The describer blocks that list these questions are the next slice;
  until then a hand edit is the way to answer.

## ticket-planner 0.67.0 (2026-11-30) — Owner questions stop the run before Crosscheck (behind a flag, default off)

- planner-consensus-questions-stop slice 3. With
  `PLANNER_CONSENSUS_QUESTION_STOP=true` at an initiative's first Consensus
  dispatch, `planner_dispatch_gate pre … Consensus` writes
  `META|contract|start|consensus-questions-v1` once. The flag is read only
  there, so an initiative whose Consensus already finished never gets the
  marker. New `fleet-controller/features.json` entry.
- Under the marker, `_planner_dispatch_consensus_facts` (after Consensus and
  again before Crosscheck) types consensus.md's Open Questions, and the
  `consensus` gate before Crosscheck, after the Readiness check, halts (rc 3)
  when a question is still pending (`planner_consensus_questions_halt_report`:
  number, text, plan default or "no plan default stated", file, the exact
  edit, the `consensus-answer:question:<n>` binding) or when an owner answer
  differs from the plan and is not marked applied
  (`planner_consensus_questions_unapplied_report`).
- Without the marker nothing changes: consensus.md, the state log and every
  existing halt golden are byte-identical. New halt goldens
  `consensus-question` and `consensus-unapplied`. The `--answers` intake for
  the binding and the stop describer's blocks follow in later slices.

## ticket-planner 0.66.0 (2026-11-30) — Open Questions line reading and typing (not wired)

- planner-consensus-questions-stop slice 2. `planner-consensus-gate.sh` gains
  the `consensus-questions-v1` contract marker
  (`planner_consensus_questions_contract_initiative` / `_mark`), the typing
  step `planner_consensus_questions_sync <INIT>` (each top-level item under
  consensus.md `## Open Questions` becomes `- OPEN_QUESTION: <text> — Answer:
  PENDING`; bash-owned lines, "nothing to ask" items and prose are left alone;
  a no-op without the marker) and the reader
  `planner_consensus_questions_lines <file>` (number, hash, state, plan
  default, text per question).
- Read-only for every run: nothing calls these functions yet and no
  initiative carries the marker, so no planner run changes. The router
  wiring, the stop before Crosscheck, answers and the describer follow in
  later slices.

## 0.164.0 (2026-11-30) — the human-hold parser accepts `consensus-answer:question:<n>`

- planner-consensus-questions-stop slice 1 (next.md Step 21 M5a). `_hh_binding_ok`
  (`lib/human-hold-parse.sh`) accepts `consensus-answer:question:<n>`, `n` from 1
  to 9999 with no leading zero. It addresses the nth `OPEN_QUESTION:` line of a
  planner initiative's `consensus.md`. `docs/human-hold-schema.md` documents the
  binding and its values.
- Grammar only: no planner code emits or applies the binding yet, so no run
  changes. The planner's stop and answer intake land in later slices, behind
  `PLANNER_CONSENSUS_QUESTION_STOP` (default off).

## ticket-planner 0.65.0 (2026-11-29) — a blocker edit rescans a dependent only when it can change its verdict

- planner-draft-blocker-context D6, narrowed after the run b replay. With
  `DOR_SEMANTIC_BLOCKER_CONTEXT=true`, every blocker edit used to rescan every
  transitive dependent. Each revision then set off a cascade of rescans, so the
  replay spent 61–64 spawns against a ceiling of 48, and the rescans raised new
  findings of their own.
- `planner_blocker_change_relevant` (`planner-refinement.sh`) now decides it. A
  dependent is rescanned when the set of blocker ids changed, when its verdict
  holds an unsourced blocking `UNSTATED_DEPENDENCY`, when a changed blocker's
  cited source quote no longer passes `_dor_semantic_source_check`, or when the
  verdict cannot be read. Any other edit keeps the verdict, and `blockers.sig`
  (or `semantic-blockers.sig`) moves on to the new bodies. The draft gate's
  refresh and Refinement's scan both use the rule.
- With the flag off, nothing changes. A missing sig still rescans once.

## ticket-planner 0.64.1 (2026-11-29) — a sourced finding raised after a revision reaches the reviser

- Fix (planner-draft-blocker-context, found by the run b replay): a sourced
  `UNSTATED_DEPENDENCY` that first appeared after a revision was still exempt
  without a pointer (its grace before a revise round), so the lineage could
  drift- or round-limit-demote it. Demoted, it was never given to the revise
  agent, and the end-of-loop converge then re-blocked it for the missing
  `- Source:` pointer. All 3 measurable replay halts were this.
  `_pdl_hold_unpointed` (`planner-draft-readiness-loop.sh`) now undoes such a
  demotion in `_pdl_evaluate`, so the finding blocks and the next revise round
  writes the pointer. With the pointer, or unsourced, demotion is unchanged.
  Flag off (`DOR_SEMANTIC_BLOCKER_CONTEXT`): no exempt finding, no change.

## 0.163.0 (2026-11-29) — the semantic DoR scan sees a ticket's blockers (planner-draft-blocker-context)

ticket-planner 0.64.0. Built in PRs #855–#860 (ticket-auto-pipeline 0.160.0–0.162.0, ticket-planner 0.61.0–0.63.0) and finished here. Both X1 runs halted at the draft readiness gate on `UNSTATED_DEPENDENCY` findings whose fact a blocker's draft body already stated. The scan read only the ticket's own body, so it could not tell the two cases apart, and a structural finding never clears in a revise round. Behind `DOR_SEMANTIC_BLOCKER_CONTEXT` (default `false`); with it off, prompts, requests, verdicts and cache keys are byte-identical to before (goldens in `test-dor-semantic-request.sh`, `test-planner-draft-readiness-gate-flow.sh`, `test-planner-refinement.sh`).

- **Blocker bodies in the scan.** `dor_semantic_prompt scan --blockers <file> [--blockers-root <dir>]` lists the blockers' body files, direct first, then indirect ones breadth-first up to `DOR_SEMANTIC_BLOCKER_MAX` (8). The request records `blockers: [{id, rel, path, body_hash}]`. The audit is unchanged. The draft gate resolves `Blocked by DRAFT-<slug>`, Refinement the manifest's `blocked_by`.
- **Sourced findings, verified by bash.** An `UNSTATED_DEPENDENCY` may carry `FINDING_n_SOURCE` and `FINDING_n_SOURCE_QUOTE`. `dor_semantic_findings` records `source: {id, quote, verified, why}`: a listed, unchanged blocker, a strict quote of at least `DOR_SEMANTIC_SOURCE_QUOTE_MIN` (30) characters outside headings, the title and Related Tickets, sharing a distinctive token with the finding. A verified source stamps `structural_exempt: true`; `ready.lineage.policy` records `sourced_exempt`. Every structural test (lineage, draft gate loop, revise classify, Refinement converge/demote/hint) uses one jq def, `dor_is_structural`.
- **A pointer bash has seen.** The revise agent adds `- Source: … — stated in <slug> (<title>)` to Scope instead of copying the fact. After a revise round a finding without that row loses its exemption and halts as before (`pointer_present`, `DOR_SEMANTIC_POINTER_IDS`). Refinement keeps the exemption only when the created ticket's Scope carries the row. A `- Source:` row is not an assumption row.
- **Cache keyed on the blockers.** `blockers.sig` (draft gate) and `planner/semantic-blockers.sig` (Refinement) hold the sorted `(id, body hash)` list the scan saw; an absent or different sig rescans the draft in full. The first run with the flag on rescans every draft once.
- **Corpus.** `scripts/corpus-rehash.sh` recomputes `blockers[].body_hash` (each `rel` looked up under the nearest ancestor of the request, inside the corpus) and rewrites an existing sig beside a scan request. A request with no `blockers` field is handled as before. Tests in `scripts/tests/test-corpus-scrub.sh`.
- **Docs and catalog.** `ticket-auto-pipeline/docs/dor-semantic-schema.md` § Blocker context and sourced findings and its variable table; `ticket-planner/docs/ticket-planner.md` § Blocker context; `fleet-controller/features.json` entry for the flag.
- **Not done yet.** The replay on run b (task group 8) needs live agent spawns. The default stays `false` until it passes.

## fleet-controller 0.63.0 (2026-11-27) — gate-hold notifications: one Slack message per hold, whatever the key

Follow-up to PR #847, which left one known limit: a phase-dispatch hold with no `gate-held` outbox record and no `held: gate` line was announced under the `hold:{hold_id}` key, and a `held: gate` line written later for that same hold (a person running the router by hand on the ticket) made reconcile derive another key and send a second message.

- **The sidecar records the hold.** `fleet_notify_gate_held` takes the hold id as an optional 5th argument (fleetd passes it), else reads the ticket's open `hold_kind='gate'` row from fleetd's store (read-only, `{state_dir}/fleet-state.db`). The sidecar `{tid}-gate-held-notify.json` now stores `hold_id` with the key. A send under a different key is skipped while the hold it was sent for is still the ticket's open gate row; a same-key skip made before the row existed (reconcile first) records the hold then. Once fleetd releases the hold, or a new hold replaces it, the key decides again. With no store, only the key decides, as before (a possible second message, never a missed one). Key derivation is unchanged and stays in bash `fleet_gate_held_key`.
- **Tests.** `fleetd/tests/test_gate_hold.py` `TestGateHoldOneKeyPerHold` (real `_create_phase_dispatch_hold`, real store, real `fleet-notify.sh`, stub `curl`): phase dispatch first, then a `held: gate` line, then a `gate-held` record, then reconcile → one message; reconcile first, then phase dispatch, then a later record → one; release and re-hold → announced again; store off → the key decides. `lib/tests/test-fleet-notify.sh`: same open hold under a new key sends once, a released hold sends again, no store sends again.

## fleet-controller 0.62.0 (2026-11-27) — gate-hold notifications: phase-dispatch holds and one shared key

Follow-up to PR #845. Two edge cases it left open.

- **Phase-dispatch holds now tell a person.** A gate row created by `_create_phase_dispatch_hold` (used when `FLEET_PHASE_DISPATCH_ENABLE=true`) got no comment and no notification. Both creators now call one helper, `supervisor._announce_gate_hold_created` (comment + Slack, `FLEET_GATE_HOLD_NOTIFY`-gated), and only after their own `set_hold` returned a rowcount. A row created by one path is never created again by the other (`WHERE held = 0`), so it is never announced twice. The comment uses the ticket's unreleased approval-type `gate-held` record's reason when there is one, else phase dispatch's own detail (the generic sentence).
- **One key derivation.** The Slack sidecar key is now derived in one place, bash `fleet_gate_held_key` (`fleet-notify.sh`): the latest `gate-held` outbox record `{seq}@{ts}`, else the `META|outcome|info|held: gate` line's timestamp. fleetd's `_notify_gate_held` runs it too (falling back to `hold:{hold_id}` only when it prints nothing, a case where reconcile sends nothing), replacing the Python `gate_hold_notify_key`. `fleet-reconcile.sh` now reads the outbox from `FLEET_PIPELINE_LOG_DIR` (the resolved dir fleetd hands it and reads itself), not beside the pipeline log in the state dir, so a host whose log dir differs from the state dir no longer falls back to a different key and sends a second message.
- **Tests.** `fleetd/tests/test_gate_hold.py`: `TestPhaseDispatchGateHoldNotify` (one comment + one notify; phase-dispatch then intake, and intake then phase dispatch, still one; no outbox record; flag off; no lib dir; the `NEXT_HOLD` branch passes the lib dir) and `TestGateHoldNotifySharedSidecar` (no-outbox: reconcile and fleetd in either order send one message; hold-id fallback). `lib/tests/test-fleet-reconcile.sh`: a no-outbox hold and an outbox in the resolved log dir each get one Slack message across fleetd and reconcile.

## 0.159.0 (2026-11-27) — stale preamble, heartbeat and ticket-flow doc text

Follow-up to PR #842. Text only; no behaviour change.

- **`lib/skill-preamble.md` § 2.** The MCP column of the Linear access table is now labelled interactive-only: since #838 a phase agent without `LINEAR_API_KEY` stops or reports instead (gate-reconcile prep exit 4, reproduce puts its comment in its report). The column stays because interactive skill runs still name the MCP fallback. The section is shorter.
- **`pipeline-heartbeat-format.md`.** The `assertion` and `idempotent-skip` decision events are marked retired (nothing emits them: flow.sh's post-trigger assertion is gone, and every transition now writes `rev`/`pending_event`). They stay listed so old heartbeat files still parse.
- **`docs/skills/ticket-flow.md`.** `LINEAR_API_KEY` is optional, used only by the outbox drain's board projection, matching `skills/ticket-flow/SKILL.md`. Its Outputs table now lists the manifest transition, the one outbox event and the best-effort board projection, not direct Linear writes; the opening line of `skills/ticket-flow/SKILL.md`, which `/skill-docs` reads, says the same.
- **next.md** Step 15 note: the ticket-flow doc's exit-7 text is marked done (#842).

## fleet-controller 0.61.0 (2026-11-27) — fleetd tells a person when a ticket is held for approval

Follow-up to #820 (PRs #831, #840). fleetd's gate-hold intake created a `hold_kind='gate'` row for an approval-type `gate-held` event (entry-gate reasons, plus `reapprove-needs-human`/`reapprove-plan-changed`), but posted no comment and sent no notification, so a ticket waiting for `approve.sh` was visible only on the dashboard. Human holds already told a person.

- **Comment.** `gate_hold.post_gate_hold_comment` posts one tracker comment through the same `linear-api.sh` `save_comment` path `post_human_hold_comment` uses. It says why the ticket is held (`GATE_HOLD_REASON_TEXT`, one plain sentence per reason; an unknown reason gets a fallback, never the raw value) and gives the exact command: `bash ~/.claude/skills/ticket-approve/approve.sh <ID>`, run from the tickets root. No label: approval is a manifest fact, not a tracker label. The router prints that command to its terminal but posts no gate-hold comment, so nothing is posted twice.
- **Notification.** `_notify_gate_held` calls the existing `fleet_notify_gate_held` (Slack through `fleet-notify.sh`), which now takes the reason sentence as an optional 4th argument.
- **Once per hold.** Both fire only when `set_hold` returns a rowcount, the same proof the human path uses, so a second intake pass, a fleetd restart, or a repeated `gate-held` event while the row is held posts nothing. The Slack sidecar is keyed on the hold's `gate-held` outbox record (`{seq}@{ts}`), and `fleet-reconcile.sh`'s own `held: gate` notification now reads the same key (`_fleet_gate_held_key`), so the two callers send one message per hold between them. Nothing is posted on release; the human path posts nothing on release either.
- **Flag.** `FLEET_GATE_HOLD_NOTIFY` (default `true`, catalogued in `features.json`); `false` keeps the row and posts nothing.
- **Tests.** `fleetd/tests/test_gate_hold.py`: `TestGateHoldReasonText`, `TestPostGateHoldComment`, `TestGateHoldIntakeNotify` (first intake posts and notifies once; second pass, restart and repeated event post nothing; each reason; content holds and the flag off post nothing; human holds unchanged) and `TestGateHoldNotifySharedSidecar` (real `fleet-notify.sh` with a stub `curl`). `test_supervisor.py`'s gate intake test now expects one gate comment and notification and no human ones. `lib/tests/test-fleet-notify.sh` and `test-fleet-reconcile.sh` cover the reason sentence, the key, and the reconcile path skipping a hold fleetd already notified. The fleetd test harness (`_hermetic.isolate`) now also clears `SLACK_BOT_TOKEN`/`SLACK_CHANNEL`.

## 0.158.0 (2026-11-27) — independent plan review on by default for complex tickets

fleet-controller 0.60.0 (catalog entry and parity case). Follow-up to #816 (PR #833) and #667 (PR #838). Since those PRs ticket-appraise-exec Step 3.6 can only review a plan inside the phase agent that wrote it (logged `ADVERSARIAL_SELF_REVIEW`); the independent reviewer at STEP_2_2 ran only with `TICKET_ROUTER_PLAN_REVIEW=true`.

- **New value `complex`, now the default.** `TICKET_ROUTER_PLAN_REVIEW` takes `complex` (default, also when unset: complex tickets get the independent review), `true` (every ticket, simple ones included) or `false` (never; Step 3.6's inline self-review as before). Any other value warns on stderr and counts as `complex`. Cost: one extra read-only agent spawn per review round on each complex ticket, plus at most one EXEC re-run after a blocker.
- **Same deterministic complexity source.** "Complex" is the notes.md `## Complexity` score through `notes-parse.sh` `get_complexity`, the value the entry gate reads; nothing is re-scored. The preamble records the scope once (`META|plan-review|info|router` for `complex`, `router — every ticket` for `true`, no line for `false`), and `plan-review.sh prepare` applies it after EXEC. New `plan-review.sh scope <LOG>` (`complex`\|`every`). fleetd's `plan_review_router` needs no change: it already treats any `router …` line as router mode; `fleetd/tests/test_plan_review.py` gains the `router — every ticket` parity case.
- **Note on `true`.** Before this release `true` reviewed complex tickets only (prepare skipped simple ones). It now means every ticket; `complex` is the old `true` behaviour. A ticket keeps whatever line its log already has.
- **Step 3.6 unchanged.** STEP_2_2 runs after EXEC, so Step 3.6 cannot report a finished independent review; in router mode it already skips itself, and `ADVERSARIAL_SELF_REVIEW` is logged only when no independent review follows (`false`, or fleetd phase dispatch). Documented in docs/plan-review.md.
- **Tests.** `test-ticket-preamble.sh` (false, unset, true, invalid, fleetd phase dispatch), `test-plan-review.sh` (every-ticket scope reviews a simple ticket; scope reader), `fleetd/tests/test_plan_review.py`.

## 0.157.0 (2026-11-27) — scrub Playwright snapshots left by a worker killed mid-VERIFY

Follow-up to #819 (PRs #828, #841). `playwright-scrub.sh` ran after a VERIFY agent (router post-spawn, ticket-verify, fleetd's phase-dispatch reap). A worker killed in the middle of VERIFY (fleetd KILL or KILL+RESTART, `fleet-stop.sh`, the watchdog, a crash, a person's Ctrl-C) reached none of them, so its snapshots kept the typed password in clear text until a later VERIFY ran.

- **`hooks/playwright-scrub-sweep.sh`, a new `SessionStart` hook.** Runs the same scrub from a tickets root only: the session's project dir (`CLAUDE_PROJECT_DIR`, else the cwd) when it holds the `.ticket-auto/` marker, else `$REPOS_ROOT`. In any other dir it does nothing. Every later session in the tickets root starts here: the restarted worker, the next fleetd phase worker, a person's next session. A crash or Ctrl-C cannot be hooked when it happens, so a start-time sweep is the one path that covers every kill.
- **No pipeline-log line.** A kill path has already written `META|outcome`, which must stay the log's last line. The hook prints one stderr line only when it rewrote a file, never a secret, and nothing on stdout (SessionStart stdout goes into the session context). Not started when neither dir exists; bounded by `PLAYWRIGHT_SCRUB_SWEEP_TIMEOUT` (default 12 s; hook timeout 15 s); exit 0 on every path.
- **`playwright-scrub.sh` no longer follows symlinks.** It rewrites only a regular, non-symlink file this user owns, refuses a `.playwright-mcp` dir that is itself a symlink, and writes through `mktemp "<dir>/.scrub.XXXXXX"` (was the predictable `<file>.scrub.<pid>`) before the atomic rename. Now that the scrub runs at every session start, a planted link must not get another file overwritten.
- **Tests.** `lib/tests/test-playwright-scrub.sh`: the hook is registered; it redacts a killed run's snapshot in a tickets root and in `$REPOS_ROOT`, leaves the pipeline log's last line alone, keeps the secret out of stdout and stderr, is silent on a second run, exits 0 silently with no snapshot dir or no scrub script, and does nothing outside a tickets root. A symlinked snapshot file is left a link with its target unchanged, and a symlinked `.playwright-mcp` dir is refused. Fake credentials only.

## fleet-controller 0.59.0 (2026-11-27) — fleetd scrubs Playwright snapshots when post-spawn did not

Follow-up to #819 (PR #828). `router-step.sh post-spawn VERIFY` runs `playwright-scrub.sh`, but fleetd's phase dispatch calls post-spawn only while `FLEET_ROUTER_STEP_SHELL=true` (read per call, so phase dispatch keeps running after the flag is unset), and a post-spawn call that times out or cannot find its script may never reach the scrub. On those paths a typed test password stayed in clear text under `.playwright-mcp/`.

- **`router_step.playwright_scrub(log_file)`.** Runs the same `playwright-scrub.sh` the way the shell step does: cwd from `project_dir_for`, fleetd's environment (so the same `$REPOS_ROOT`), stderr discarded, any exit code accepted, and the same `META|playwright-scrub|info|files=N redacted=M` line through `plog.sh`, written only when the output does not end in ` redacted=0`. A missing script, OSError or timeout returns `ok=False` and never raises.
- **Supervisor.** After a phase-dispatch VERIFY worker is reaped, the scrub runs on its own when post-spawn did not run or returned `ok=False`. It never changes the phase transition; an exception is logged and ignored.
- **Tests.** `tests/test_router_step_parity.py` `PlaywrightScrubParityTest` runs `router-step.sh post-spawn VERIFY` and the Python call over the same fixtures (real script, and stubbed outputs: non-zero exit, empty, `redacted=0`, no prefix, stderr only) and asserts the same files and log line. `tests/test_router_step.py` `PlaywrightScrubTest` and `tests/test_router_step_supervisor.py` `PlaywrightScrubWiringTest` cover the call and the wiring. Fake credentials only.

## 0.156.0 (2026-11-27) — stale flow.sh, approval and gate-reconcile text corrected

Follow-up to #667, #818 and #820. Text only, plus one stderr message.

- **`flow.sh` description.** README's Determinism Boundary, `plugin-overview.md`'s debugging tips and `docs/skills/ticket-flow.md` still said `flow.sh` re-fetches the issue after a mutation and exits 7 on a mismatch. `flow.sh` does no tracker I/O; the board driver projects the outbox to Linear best-effort, and exit 7 (`STATE_ASSERTION_FAILED`) is retired. A stale comment in `gate-check.sh` is removed.
- **`APPROVAL_REVOKED` retro template.** Rewritten to the manifest approval model: `approval_provenance` human/policy, `approve.sh` as the only human actuator, the reapprove gate in STEP_4_6, held (exit 1, since #831) versus `APPROVAL_REVOKED` (exit 2). The Linear `approved` label check and the nonexistent "Step 5d" are gone.
- **`gate-reconcile-prep.sh` exit 4.** The message pointed at `mcp__linear-server__list_comments`, removed in #838. It now says the comments cannot be fetched, that an agent stops there, and that an operator sets `LINEAR_API_KEY` or passes `--comments-file`.
- **Tests.** `lib/tests/test-gate-reconcile.sh` asserts the exit-4 message names no MCP tool.

## 0.155.0 (2026-11-27) — reject.sh checks REPOS_ROOT the way approve.sh does

Follow-up to GitHub #818 and #820.

- **`skills/ticket-reject/reject.sh` uses `lib/operator-root.sh`.** It took `REPOS_ROOT` from the environment on trust, then called `ensure_ticket_manifest`, so a root left exported from another project created a fresh `_adhoc` manifest there and recorded the rejection in it, while this project's ticket kept its approval. It now refuses with exit 3 and records nothing when `./CLAUDE.md` declares a different root (compared by physical path) or when the ticket has no manifest under the root, and never creates one. The prompt shows `Recording in: <manifest path> (REPOS_ROOT from the <source>)`; both roots and that path must pass `regression_risk_plain` first, so a value holding an escape sequence is refused and never printed.
- **Docs.** README's `gate-check.sh` row said `--mode reapprove` "checks live Linear state". Since 0.149.0 it reads the local manifest and applies the entry gate's approval rule. The row, the `APPROVAL_REVOKED` retro template, and the `REPOS_ROOT` notes that said `approve.sh`/`reject.sh` read only the environment are corrected.
- **Tests.** `lib/tests/test-ticket-approve.sh`: `test_reject_refused_without_manifest`, `test_reject_refused_on_repos_root_mismatch`, `test_reject_refused_on_non_plain_repos_root`, `test_reject_prompt_names_target_manifest`. All four fail on the old script.

## 0.154.0 (2026-11-27) — no phase skill asks for a tool its agent lacks

GitHub #667. `lib/tests/test-agent-tool-coverage.sh` kept 17 tolerated (skill, tool) gaps in `KNOWN_GAPS`: steps that told a phase agent to spawn a subagent, run a slash command, use the task tools or call an MCP tool it does not hold. The agent then improvised or skipped the step. Every gap is now closed and `KNOWN_GAPS` is empty. No agent was granted a tool.

- **`/ticket-setup` → its script.** `ticket-appraise` Step 1 and `ticket-reproduce` Step 1 call `~/.claude/skills/ticket-setup/setup.sh` (already synced by the SessionStart hook) and read its JSON (`ticket_dir`, `existing`) and `context.md`.
- **`/opsx:propose` → the openspec CLI.** `ticket-appraise-exec` Step 3-Complex runs `openspec new change`, `openspec status --json` and `openspec instructions <id> --json` and writes each artifact itself.
- **Subagent steps → inline, with a logged fallback.** `ticket-appraise` Step 3.5c (claim check) logs `META|gate-warn|warn|CLAIM_VERIFY_SELF_CHECK`; Step 3-Agent-b (delegated investigation) logs `META|gate-warn|info|INVESTIGATION_INLINE`; `ticket-appraise-exec` Step 3.6 keeps its `ADVERSARIAL_SELF_REVIEW` self-review (the independent review is the router's STEP_2_2).
- **claude-mem → interactive only.** `ticket-appraise` Step 2.6 prior-art search and the Step 3a.2 corpus tier run only in an interactive session; a phase agent logs `META|gate-warn|info|PRIOR_ART_NO_CLAUDE_MEM` and goes on to the local-ticket search.
- **Task tracker → interactive only.** `ticket-appraise`, `ticket-reproduce`, `ticket-verify` and `ticket-pr-review` create tracker tasks only in an interactive run; every run still writes its trace file.
- **Linear MCP fallbacks removed.** `ticket-reproduce` with no `LINEAR_API_KEY` reports the blocked-reproduction comment instead of posting it; `ticket-gate-reconcile` stops on `gate-reconcile-prep.sh` exit 4.
- **Tests.** `test-agent-tool-coverage.sh` requires `KNOWN_GAPS` to stay empty and pins each replacement (setup script, openspec CLI, the four logged fallbacks); `test-plan-review.sh` follows the Step 3.6 wording.

## fleet-controller 0.58.0 (2026-11-27) — fleetd tracks a reapprove-gate hold

Follow-up to #820 (PR #831). `gate-check.sh --mode reapprove` now holds a ticket that needs a person (`gate-held` reason `reapprove-needs-human`, or `reapprove-plan-changed` when a person's approval is of a plan that changed since). fleetd's gate-hold intake left both reasons out, because its probe reran `gate-check.sh --mode entry`, which judges the wrong thing for such a hold. A held ticket was invisible to the fleet until a person ran `approve.sh` and re-ran `/ticket-auto`.

- **Intake.** `_GATE_HOLD_APPROVAL_REASONS` lists both reasons, so `_gate_hold_intake_pass` creates a `hold_kind='gate'` row for them, like any other approval hold (no comment or notification, the same as the existing gate holds).
- **Probe.** `gate_hold._reconcile_gate_hold` picks its probe by the row's `hold_reason`: a reason in `gate_hold.REAPPROVE_HOLD_REASONS` runs `gate-check.sh --mode reapprove` (`run_reapprove_gate`) against the scratch log, every other reason still runs `--mode entry`. The approval rule stays in bash. The exit codes mean the same things (0 released, 1 still held, 2 `APPROVAL_REVOKED`), so the hold releases once a person's approval of the current plan exists, and the gate's `GATE|reapprove|done|` line is appended, which `detect-resume.sh` reads to resume at STEP_4. `--mode reapprove` is safe to poll here: the hold exists only after the manifest recorded an approval at Ready, so `APPROVAL_REVOKED` fires only when that approval was withdrawn.
- **Tests.** `fleetd/tests/test_gate_hold.py`: `TestReapproveHoldProbe` (probe selection, silent still-held poll, release, gate-stop, `--mode reapprove` argv, entry holds unchanged) and `TestReapproveHoldIntakeToRelease` (outbox `gate-held` → row → still held on a policy approval → released after a person's approval, not re-created; an entry-gate hold still probes `--mode entry`), against a stand-in `gate-check.sh`.

## 0.153.0 (2026-11-27) — verify reads a clean worktree path and can drive a second tab

GitHub #822, #825.

- **`lib/notes-field.sh`.** The one reader of ticket-implement's pre-implementation checkpoint line (`- Repos: … | Branch: … | Worktree: … | Mode: …`): `notes-field.sh worktree|branch|repos|mode <ticket-dir|notes.md>` stops each value at the next `|`, trims padding and backticks, and takes the last checkpoint. ticket-verify Step 6 read the worktree with `sed 's/.*Worktree: //'`, which kept ` | Mode: …`, so `cd "$WORKTREE_PATH"` failed or the agent had to trim it by hand. ticket-verify Step 6 and ticket-pr-review now call the helper.
- **`ticket-verify-agent` gets `mcp__playwright__browser_tabs` and `mcp__playwright__browser_close`.** Step 4b says when to use them: a second-tab criterion opens, switches and closes a tab; a fresh-context criterion closes the browser and navigates again, and when the session survives (the server is not `--isolated`) clears cookies and storage, reloads and marks the evidence as emulated.
- **Tests.** `lib/tests/test-notes-field.sh` (new) covers the parse and fails on any unbounded `Worktree:` read in a skill or lib; `test-verify-agent-guard.sh` checks the two new grants.

## 0.152.0 (2026-11-27) — a PR-review fix round shows in the outcome label

GitHub #827. `outcome-label-check.sh` took the outcome from the latest implement round's own self-grade, so a ticket that failed PR review, had its plan amended and re-approved, and needed a second implement round was still labelled Smooth, and the planner feedback and the retro treated it as a first-time pass. A recorded outcome was also never overwritten, so a later round's grade reached only the log.

- **Review-round floor.** The outcome is now the whole attempt's: one PR-review fix round (a `pr-iterate` line after a `pr-review` verdict of WARN, BLOCK or fail), or a `GATE|reapprove|done|` re-approval, makes it at least Rough; two or more fix rounds make it Hard. The floor only raises an outcome.
- **Attempt window.** The check reads the current run (#821's `META|run-id` boundary) widened back over earlier runs that ended without completing (`held:` / `stopped:`), since a reapprove hold closes its run and the re-implement runs in the next one. A fix round from before the last `completed:` outcome does not count.
- **Manifest.** A recorded `outcome_label` that differs from the computed outcome is overwritten.

## 0.151.0 (2026-11-27) — new auth logic alone is not complex; decision drift compares ranks

GitHub #826. Two calibration fixes found in an end-to-end rehearsal.

- **`lib/complexity-score.sh`.** `reversibility:auth-new` weighs 2 (was 3, the threshold). New auth logic nothing existing depends on is now a weak axis: alone it scores `simple`; with any second axis (multi-service, cross-layer, blast radius) it reaches `complex` and the approve gate. Every auth-new-only ticket in the rehearsal went to a person and ended Smooth. `reversibility:auth-modify`, a bare `reversibility:auth` and every other spelling still weigh 3, and the fast-path keyword scan is unchanged. `skills/ticket-appraise/SKILL.md` states the new weight.
- **`lib/planned-feedback-write.sh` `_compute_decision_drift`.** The planner's confidence (about 0.55) and `_compute_actual_confidence` (Smooth 0.90) are on different scales, so the raw difference made every Smooth ticket `major`. Both values are now ranked by the new `_confidence_tier` (`lib/confidence.sh`: high ≥ 0.75, medium 0.50–0.74, low < 0.50) and the ranks compared: same rank `none`, one apart `minor`, low vs high `major`. A prediction that is not a number is `unknown`. The confidence values in the feedback payload are unchanged.
- **Tests.** `lib/tests/test-complexity-score.sh` (auth-new alone simple; with multi-service, cross-layer or blast radius complex), `lib/tests/test-gate-check.sh` (auth-new plus cross-layer is still held in auto mode), `lib/tests/test-planned-feedback-write.sh` Test 11b (drift per outcome, not constant; tier cut points).

## 0.150.0 (2026-11-26) — the regression guard holds only for real risks

GitHub #823. In an epic where each ticket builds on the one before, the guard made a person acknowledge nearly every ticket (ADJACENT and SUPERSEDES verdicts against earlier siblings), and it matched overlaps on file names in Prior Art prose, so it missed overlaps the prose did not name.

- **`lib/regression-guard.sh` (new).** `overlap PLAN_FILES PRIOR_DIR` intersects the plan's files with the prior ticket's real changed files (its ai-context.md `## What changed` list; exit 1 when there is none, and only then does Step 3.5 fall back to prose). `relation TID PRIOR` prints `dependency same-epic:<EPIC>` (both resolve to one epic via `resolve_ticket_epic`), `dependency blocked-by` (this ticket's `blocked_by` names it) or `unrelated` (also when it cannot tell). `write TID NOTES ROWS` takes the agent's verdict rows and decides which need a person: CONFLICT always, SUPERSEDES unless the prior ticket is a dependency, ADJACENT never, an unknown verdict as CONFLICT. Gated rows go to `## ⚠️ Regression Risk` and are recorded with `regression-risk.sh record`; the rest go to `## Regression Notes` for the PR reviewer, which the implement gate does not read.
- **`ticket-appraise-exec` Step 3.5.** Steps B and D call the script; the agent no longer writes either section by hand.
- The implement gate (`regression-risk.sh check`) is unchanged.
- Test: `lib/tests/test-regression-guard.sh`.


## 0.149.0 (2026-11-26) — the reapprove gate asks whose approval it is

GitHub #820 and #824. On a PR-review WARN, `ticket-pr-iterate` amends the plan and fires `pr-iterate --provenance policy`. The reapprove gate that follows accepted that policy approval for any ticket and released it as `human`, so a complex ticket's amended plan went back to IMPLEMENT with no person looking at it, and every consumer saw a human release no person made.

- **`gate-check.sh --mode reapprove`** applies the entry gate's rule (`_gate_approval_need`): a complex, manual-mode or open-`[needs-human]` ticket holds (`GATE|reapprove|fail|held: …`, exit 1, `gate-held` reason `reapprove-needs-human`) until a person runs `approve.sh` on the amended plan; a person's approval of a plan that changed since holds with `PLAN_CHANGED_SINCE_APPROVAL` (reason `reapprove-plan-changed`). A simple auto/semi-auto ticket goes on. The `gate-released` event carries the manifest's `approval_provenance`. No approval at all is still the `APPROVAL_REVOKED` gate-stop (exit 2).
- **`--mode implement`** loses its rework exception (a `policy` approval let through when the log had a completed implementation), so `/ticket-implement` without the router agrees with the reapprove gate.
- **`detect-resume.sh`** resumes a reapprove hold once a person's approval of the plan on disk is recorded: `RESUME_STEP=STEP_4` (re-implement, not gate-reconcile), with one `GATE|reapprove|done|released: …` line. A reapprove pass after the last PR review with nothing implemented since also resumes at STEP_4 instead of re-reviewing. `pipeline-finalize.sh` counts `GATE|reapprove|done|` as closing a gate hold.
- **Docs (#824).** `ticket-pr-iterate` and the `ticket-auto` router said the `pr-iterate` trigger adds the `approved` label; it adds none (`adds: []`). They now say it moves the stage to Ready and records a policy approval in the manifest, and the router text says what to do on a reapprove hold.

## 0.148.0 (2026-11-26) — the appraise agent may do what ticket-appraise-exec requires

GitHub #816. `agents/ticket-appraise-agent.md` said "MUST NOT ... commit", "never attempt Linear API mutations" and "Write only to the ticket workspace", while `ticket-appraise-exec`, dispatched to the same agent, requires Step 3.4's `appraise-exec-coherence.sh` (which commits the OpenSpec change), Step 5's appraisal comment and Step 3.7's `app-knowledge.md` entry. A complex run followed the agent definition: the plan stayed uncommitted, `EXEC|post-linear|skip` was logged and the phase still ended `done`.

- **`agents/ticket-appraise-agent.md`** keeps "no source changes, no branches, no `git commit`/`git add` of your own" and names the three required actions as exceptions. The agent has no Agent tool, so Step 3.6 is a recorded self-review; any other required step that cannot run is logged `fail` with a `META|gate-warn|warn|` line, never `skip` or `done`.
- **`skills/ticket-appraise-exec/SKILL.md`.** Step 3.6 without an Agent tool ends its `done` line with ` — self-review` and logs `META|gate-warn|warn|ADVERSARIAL_SELF_REVIEW`. Step 5 is never logged `skip`: a failed post logs `EXEC|post-linear|fail` and `APPRAISAL_COMMENT_NOT_POSTED`. Step 1.5's task tracker applies to interactive runs only. `TICKET_ROUTER_PLAN_REVIEW` keeps its default (`false`); turning it on gives complex tickets the independent reviewer.
- **`agents/ticket-implement-agent.md`** names the `save_comment` feedback comment its skill posts, which its "All Linear mutations go through flow.sh" line had forbidden.
- **Tests.** `lib/tests/test-agent-tool-coverage.sh` now also checks prohibitions: for every dispatch-table (skill, agent) pair, an agent body that forbids commits, Linear mutations, or writes outside a scope must name each committing script, non-read `LINEAR_OPS` op and `{…_ROOT}/` file its skill requires. It finds the pre-fix agent's three conflicts, and the two `ticket-appraise-exec` TaskCreate/TaskUpdate known gaps are gone.

## 0.147.0 (2026-11-26) — the post-mortem reads only the current run

GitHub #821. `_derive_exit_path` grepped the whole ticket log for `META|gate-stop|fail`, so a gate-stop from an earlier, held run became the exit path of a later run that completed normally, and `_detect_mislabel` then flagged a Smooth outcome as `mislabeled_outcome: true`.

- **`lib/exit-path.sh`.** New `_exitpath_run_window LOG` prints the lines from the last `META|run-id` to EOF (the boundary `run_summary_window` and `pr-evidence.sh` already use; the whole log when there is no run-id). `_derive_exit_path` reads its gate-stop, router-error and fleet-kill checks from that window.
- **`lib/pipeline-postmortem.sh`.** Signal collection, the mislabel check and the issue body's gate-stop text read the same window (a copy in the post-mortem's temp dir). Heartbeat-file signals are unchanged.
- Tests: two-run cases in `lib/tests/test-exit-path.sh` and `lib/tests/test-pipeline-postmortem.sh`.

## 0.146.0 (2026-11-26) — an exported REPOS_ROOT from another project no longer records an approval there

GitHub #818. `approve.sh` and `regression-ack.sh` took `REPOS_ROOT` from the environment first and never checked it. A shell that still exported another project's root got the approval (and the regression acknowledgement) written into a fresh `_adhoc` manifest in that other project, both scripts reported success, and the ticket's own manifest stayed held.

- **`lib/operator-root.sh`.** `operator_resolve_repos_root` keeps the order (environment, ticket env file, `./CLAUDE.md`) but, when `./CLAUDE.md` declares a `REPOS_ROOT` and the root came from somewhere else, the two must name the same directory (compared by physical path). A mismatch exits 3, prints both values and records nothing. `operator_require_manifest` requires the ticket's manifest to exist under the root: a ticket held at a gate always has one, so a missing manifest is exit 3, never a create.
- **Both scripts** use it and name the target in the prompt, before the id is typed: `Recording in: <manifest path> (REPOS_ROOT from the <source>)`.
- **Nothing unplain reaches the terminal.** Both roots and the manifest path are printed beside the prompt, so each must pass `regression_risk_plain` (no control characters, ANSI escapes, C1, zero-width or direction marks; valid UTF-8) first. A value that does not is exit 3 and is never printed; a host where the check cannot run (no `iconv`) is refused the same way.
- `approve.sh` no longer calls `ensure_ticket_manifest`; a ticket with no manifest anywhere (never run through `flow.sh`) is now refused instead of ad-hoc-provisioned. `reject.sh` is unchanged.

## 0.145.0 (2026-11-26) — an exported BASE_BRANCH is the default base again

GitHub #817. `config.sh` documents `BASE_BRANCH=main /ticket-auto <ID>`, but a run started through the preamble opened on `develop` anyway: `ticket_preamble_run` declared `local BASE_BRANCH` (empty, from the log) before sourcing `branch-resolve.sh`, so `config.sh`'s `${BASE_BRANCH:-develop}` saw the empty local and fell back. The decision was then recorded in `META|branch-context` and rehydrated on every retry.

- **`lib/ticket-preamble.sh`** saves the caller's `BASE_BRANCH` before the local declaration and restores it before resolving. It is still only the default (precedence 3): `--branch` and an epic Branch Directive win as before, and a recorded branch context is still rehydrated, never re-resolved.
- **Tests.** `lib/tests/test-ticket-preamble.sh` covers the exported value, the `develop` fallback and `--branch` winning over the variable.

## 0.144.0 (2026-11-26) — typed test passwords are redacted from Playwright MCP snapshots

GitHub #819. Playwright MCP writes every `browser_snapshot` as YAML under `.playwright-mcp/` in the tickets root, and a filled password field is recorded in clear text. Every browser verify that signed in left the test password on disk.

- **`lib/playwright-scrub.sh`.** Rewrites the snapshot files in place: the value of any `textbox` named like `password`/`passcode` and every literal occurrence of the configured `UAT_TEST_PASSWORD` become `[REDACTED]`. Never prints a secret.
- **Router.** `router-step.sh post-spawn VERIFY` runs it after every verify agent, whatever the agent returned, and logs `META|playwright-scrub|info|` when it rewrote a file.
- **ticket-verify** runs it right after a password fill (Step 3b) and at Step 5, so a standalone `/ticket-verify` cleans up too.

## 0.143.0 (2026-11-22) — a bug fix's regression test is checked against the code before the fix

next.md Step 24 item 1. A regression test that passes on the old code proves nothing, and until now only the implementing agent judged its own test. This increment measures; it blocks nothing.

- **`lib/pre-fix-fails.sh`.** `wanted <TID>` is `true` for a bug ticket (`ticket-type.sh`) unless `PRE_FIX_FAILS=off`. `check` builds a throwaway worktree at the merge base with only the ticket's test files copied in (production files stay old; renamed and deleted test files handled), runs the named tests there and on the fix, and judges from JUnit XML with a strict matcher: `proved`, `proved-weak` (the test errors or does not build before the fix), `unproven <reason>` or `skipped`. Maven and pytest run only the named tests; other runners run the whole test command. No report is `unproven no-report`, never a pass. One `META|pre-fix-fails|info` line per repo; no gate-stop, no verifier result.
- **ticket-implement** reads `references/pre-fix-fails.md` behind that condition after a clean code review: the agent names the test(s), runs the check, and may strengthen a test that passes before the fix once. SKILL.md did not grow.
- `features.json` gains `PRE_FIX_FAILS` (`warn`, `off`). Openspec change `pre-fix-fails-gate`, shaped by three reviews (verdict correctness, pipeline fit, real projects): enforcing waits for the counts.

## 0.142.0 (2026-11-22) — the VERIFY QA persona is on for bug tickets by default

`VERIFY_QA_PERSONA` shipped off (#748) and so never got the live run its rollout waited on. It now takes three values: `bug` (the new default), `true` (every ticket, the old opt-in) and `false` (off).

- **`lib/qa-persona-wanted.sh <TID> [<context.md>]`** prints `true` or `false`. With `bug` it is `true` only when `ticket-type.sh` derives the type `bug` (the local manifest `type`, else a whole `bug` label). Any other value counts as `bug`, with one `META|qa-persona|warn` line. `ticket-verify` Step 1g calls it instead of reading the flag, so the decision stays in bash; SKILL.md does not grow.
- Bug fixes are where a fix is most often tested on one path only, so the persona's negative-path, edge-value and regression checks pay off there first. Its verdict rule is unchanged: a supporting check fails a ticket only when the criterion's own wording covers it; anything else is an observation. The `META|qa-supporting` counts on each run show whether to widen it to features (`true`).
- `features.json` lists the three values; docs updated. Amends the unarchived openspec change `verify-qa-persona` (task group 5).

## 0.141.0 (2026-11-21) — stitched videos show tokens, elapsed time and active agents

A `--record` video showed what the pipeline did, but not what it cost or how long it took: every frame lasts 1.5–2 s, so a 6-hour run and a 6-minute run looked the same. The pipeline log already held the numbers.

- **Overlay (on by default).** `record-stitch.sh plan` reads each ticket's pipeline log (read only) and adds one `#overlay <elapsed_s> <tokens_total> <tokens_out> <agents> <tier>` comment line after every frame. `render` draws three lines at the top right: `tokens 4.38M  out 23.2K`, `HH:MM:SS` since the ticket started, and `agents N`. Values are "latest known" at the frame's time. Tokens are phase agents' tokens as logged (`META|tokens`), not run cost. Agents count across every ticket in the video, so parallel runs show. An `ffmpeg` without `drawtext` writes the video without text and one note. A malformed `#overlay` line is exit 3.
- **`--anim`.** A 192×192 original pixel-art coder loops in the bottom-left corner: idle (3 fps) with no agent, normal (8 fps), fast (16 fps) with two or more agents or output tokens at `RECORD_ANIM_FAST_TPS` per second (default 10). Each frame becomes its own segment, joined with `-c copy`; total duration is unchanged. The frames are drawn from ASCII grids in `lib/record-assets/coder.grid` by a stdlib-only generator; a test keeps the committed PNGs in step with the grid. The SessionStart sync now copies `lib/record-assets/*.png` to `~/.claude/skills/lib/record-assets/`.
- **`--no-overlay`** keeps the old output; `plan --no-overlay` is byte-identical to the previous plan. `/ticket-record-stitch` passes both options through.

## ticket-planner 0.60.0 (2026-11-21) — planner-halt-recall: fix the Crosscheck false fires part (c) found

No code is demoted and `PLANNER_CROSSCHECK_WARN_CODES` is unchanged: the checker bugs
behind the false fires are fixed instead, and recall is re-measured (no code drops).

- **`RESOLUTION_NOT_PROPAGATED` (F94, bug 6).** A native `### F<n> — … — accepted`
  Consensus section is now one block, heading to the next heading, instead of
  blank-line paragraphs; its disposition is the last accepted / rejected / deferred word
  of the heading. Such a section is judged only on the specs that open one of its list
  items (`- \`api\`: …`): judging every prose mention ("now blocked by `a`", "gone from
  `a`", "`a` and `b` already build …") gave 8 false findings on the iteration 11–16
  finals and 0 true. Disposition and severity words (accepted, minor, critical, …) are
  never terms; a slug inside a longer code span (`specs/a.md`) is not a mention; a
  heading-name or spec-path span is not a term. Iteration 16's halt no longer fires.
- **`PRECEDENT_NOT_FOUND` (bugs 1 + 2, together).** REPOS_ROOT's `.grill/` (grill-me's
  answers quote the brief) is excluded from the precedent search and from the contracts
  repo-definition search, and an identifier a spec of the same plan creates — marked
  `(new …)`, or in the code-span run right after exports / defines / adds / creates /
  introduces / declares / new — counts as resolved. Fixing only the first would have
  turned iteration 13's in-plan `users` into a new halt.
- **`CONTRACT_MISMATCH` (bug 4).** A spec pair is disjoint only when neither paragraph
  shares a term with anything the other initiative says about the structure, so a
  consumer spec's call-site paragraph is no longer compared with a sibling's definition
  on its own.
- **Recall re-measured** (`corpus/recall/results.tsv` regenerated). RESOLUTION 15/20 →
  20/20 caught (R1, the native format, was untested on all 5 plans), untested 5 → 0;
  PRECEDENT control false fires 1 → 0; CONTRACT_MISMATCH seeded-control false fires 3/5
  → 0/5 and collateral 4 → 0. Every other cell is unchanged.
- **Ledger.** The iteration 16 F94 row is `fixed=yes live=no`, so it leaves the G4
  candidate list (`test-planner-gate-ledger.sh` pins three).
- **Tests.** New `lib/tests/test-planner-crosscheck-false-fires.sh` (Makefile): each
  false-fire case failed before the fix, each recall guard passes before and after.

## ticket-planner 0.59.0 (2026-11-21) — planner-halt-recall (c): recall for the 8 blocking prose Crosscheck codes

A measurement only: no check, code list or gate behaviour changes. M3's rule is that no
code is demoted before its recall is measured; this release measures it and keeps the
measurement repeatable.

- **Held-out recall set.** `ticket-planner/lib/tests/corpus/s11-final … s15-final` hold
  the scrubbed final plans of rehearsal iterations 11–15 (full specs and consensus.md),
  and `corpus/recall/` the sandbox repo at its base plus 41 seeded defect operators and 3
  seeded controls (`ops.tsv`, `steps.tsv`). Every operator names the finding of
  iterations 01–10 it came from; the test fails on any other.
- **`scripts/planner-halt-recall.sh`** applies each operator to each final plan, runs the
  real check families on a scratch REPOS_ROOT with the part (a) unit counter, and writes
  per-case results and a per-code recall table (Wilson 95% intervals; a case whose check
  judged 0 units is `untested`, and recall is also given with untested counted as
  missed). `--all` also records which other codes newly fire.
- **`test-planner-halt-recall.sh`** pins every case's status and units in
  `corpus/recall/results.tsv`, so a checker change that moves recall fails until the pin is
  regenerated on purpose.
- **Result.** Every code catches its canonical wording; most natural wordings from the
  real plans are missed or untested. No code has recall 0, so none qualifies for
  demotion under the M3 decision table. The two codes with false fires
  (`RESOLUTION_NOT_PROPAGATED`, `CONTRACT_MISMATCH`) are recommended to stay blocking with
  their false-fire causes fixed. The table and seven checker issues found on the way are in
  the PR description.

## ticket-planner 0.58.1 (2026-11-21) — gate ledger rows for rehearsal iterations 12–16 (data only)

- **`ticket-planner/gates/gate-ledger.tsv`** now covers dispatch rehearsal iterations
  01–16: 34 new rows, 60 fires (19 true, 29 false, 12 debatable). Labels come from each
  run record's reconciled G7 review, else its Blocks table. Iterations 14 and 16 halted
  before a review, so their unreviewed fires are `debatable`/`unlabelled` unless a finding
  settles them (F40 parameter keys, F89 test-data spec for an in-test fixture, F94).
  Totals: 159 rows, 322 fires (78 true, 210 false, 34 debatable).
- **New G4 candidate:** Crosscheck `RESOLUTION_NOT_PROPAGATED` (iteration 16, F94: a
  Consensus finding heading read as its own accepted block, still on main). The pinned
  candidate list in `test-planner-gate-ledger.sh` now has four entries. Nothing is demoted.
- **No gate changes.** Nothing reads the ledger to decide anything.

## ticket-planner 0.58.0 (2026-11-21) — planner-halt-recall (a): each blocking Crosscheck check reports the units it judged

A pass that judged nothing is not a pass. Rehearsal iterations 11, 12 and 15 passed `RESOLUTION_NOT_PROPAGATED` with no consensus block for it to compare, and the F94 precondition held unseen from iteration 08 to 16. This is the first, measuring part of M3: no verdict changes.

- **Units judged.** Every blocking Crosscheck check (20, listed with the unit each counts in `lib/planner-crosscheck-units.sh`) counts the units it judged: citation tokens resolved, precedent identifiers searched, consensus blocks where two or more named specs were compared, Signals blocks, blocked-by tokens, status codes stated as a response, and so on.
- **One trailing field.** The phase's `Crosscheck|check|done` and `fail` lines, and the matching stdout/stderr line, end with `units=<check>:<n|UNTESTED>,…`. The field is appended last, so no existing field moves; every reader of these lines reads the status or the timestamp and is unchanged. `UNTESTED` means the check judged nothing.
- **Never a halt.** `UNTESTED` writes no `META|crosscheck` line and decides nothing. The count travels through a temp file only `planner_crosscheck_run` sets, so a family run on its own (tests, Specify's self-lint, the preflight) prints and returns exactly what it did before.
- **Reading it back.** `planner_crosscheck_units_latest <INIT>` prints `<check>\t<n|UNTESTED>` from the latest result line (rc 1 for a log from before this release).
- Tests: `test-planner-crosscheck-units.sh` (new; units on a normal run, `UNTESTED` on an empty initiative that still passes, a blocking run with the same verdict and finding lines, every family's output and rc identical with counting on and off).

## 0.140.0 (2026-11-21) — a person's approval is bound to the plan they approved

`approve.sh` recorded that a person approved a ticket, but not which plan. An agent could rewrite the plan after the approval and the gate would still pass it. `fleet-controller` 0.57.0.

- **Record.** `approve.sh` now finds the plan the way the gate does (`simple-fix.md`, or every file in the openspec change dir), shows its short id and file list in the confirmation, and after `flow.sh human-approve` writes `approved_plan` to the manifest: type, and per file the relative path, byte size and sha256. Ticked task checkboxes are hashed as unticked, so IMPLEMENT ticking `tasks.md` is not a change. No plan, a plan that cannot be hashed, or a file name that is not plain text is a refusal (exit 7). A plan that changes while on screen records nothing (exit 6). A binding that cannot be written is exit 8.
- **One check.** `lib/plan-binding.sh` is the one implementation. The entry gate's human checks (2.8b/2.8c/4/5a), `gate-check.sh --mode implement` and `detect-resume.sh`'s release of a held ticket all call it. A `policy` approval and the reapprove gate are not checked.
- **Append-only, amendments only.** Text appended after the approved content passes only in gate-reconcile's shape: after optional blank lines, an `## Amendment #<N>` section. It is logged once as `META|plan-binding|info|appended … (## Amendment #<N>)`. Any other appended text, an approved file edited, shortened, removed or replaced, or a new file in the change dir holds the ticket: `held: PLAN_CHANGED_SINCE_APPROVAL — <files>`, and a person runs `approve.sh` again. The approval itself is not cleared.
- **Location.** The record holds the plan's physical location (`simple-fix.md`, or the change dir). The plan is found in the ticket dir or change dir, never from the pipeline log alone; a log artifact record that names another plan (a copy elsewhere, or a symlink to one) fails the check, as does a log record that cannot be resolved, and a moved plan fails too. A symlinked plan file is refused at approval and fails the check.
- **Legacy.** A human approval with no `approved_plan` (recorded before this release) holds the same way and needs `approve.sh` again.
- **Re-approval.** The already-approved shortcut (#767) applies only when the recorded binding matches the plan exactly. Otherwise `approve.sh` approves again and re-binds.
- **Clearing.** Every approval write (`set_ticket_approval`) drops `approved_plan`: re-claim, reject, implement-complete, cancel and a policy approval leave no binding. `manifest-backfill.sh` never writes one.
- **fleetd.** `plan-changed-since-approval` joins the approval-type `gate-held` reasons, so the intake pass parks it as a gate row.
- **Tests.** New `lib/tests/test-plan-binding.sh`; `test-ticket-approve.sh`, `test-gate-check.sh`, `test-detect-resume.sh` and `fleetd/tests/test_gate_hold.py` extended.
- Limit: the manifest is still a file an agent can write.

## 0.139.0 / ticket-planner 0.57.0 / fleet-controller 0.56.3 (2026-11-21) — all-`[unit]` tickets verify build-only; synthesised test-data specs declare a Verify Mode (#773)

**An all-`[unit]` ticket no longer starts the stack.** With `VERIFY_AC_TAGS=true`, a local verify run of a ticket whose criteria are all `[unit]` proves every criterion with a test run verify starts itself, so the browser or live-backend setup was wasted.

- `lib/verify-mode.sh` gains `--env local|uat` and `verify_mode_unit_override`. The CLI prints `VERIFY_MODE=build-only` and `VERIFY_MODE_OVERRIDE=all-unit` only when the flag is `true`, `--env` is exactly `local`, the mode is `browser` or `live-backend`, and `context.md` has at least one criterion, every one `[unit]`. Criteria are read by `verify-ac-tags.sh`'s `vat_list` (`_dor_v2_ac_items`), the reader Step 1i uses, so the `[unit]` proof is always loaded when the override fires.
- One log line says why: `META|verify-mode-override|info|<declared|classified> shape=<shape> (mode=<mode>) overridden to mode=build-only: all <n> criteria are [unit], VERIFY_AC_TAGS=true, env=local`, then `load-context` with `mode=build-only`, so a `--from-step` resume keeps the mode.
- Flag off, `--env uat`, no `--env`, a `[live]` or untagged criterion, or no criteria: output and log are unchanged. The library functions are unchanged, so gate-check's Check 2.6 profile is too.
- `ticket-verify/SKILL.md` Step 1e passes `--env {env}` (the file shrinks by 14 bytes). `references/ac-tags.md` says an all-`[unit]` ticket runs in build-only mode, where Step 4c runs only the helper, and that `{branch}` comes from Step 1.6a3's rule in build-only mode too. The helper already created a missing verify worktree in build-only mode, so the proof needed no code change.
- Test: `lib/tests/test-verify-mode.sh` (new section: the override, its log line, and every unchanged case).

**ticket-planner 0.57.0: synthesised test-data specs declare `## Verify Mode`.** `planner_testdata_synth_render` writes `**Verify mode:** live-backend`: every criterion runs a `make` target against records held by the running services (the `files` channel imports through the app too), which is the path verify already took for these tickets through the heuristic (`api-only`, run as live-backend). Because the section makes the body carry `ticket-body-v2`, the spec also gets a non-empty `## Errors and Edge Cases` and every criterion is tagged `[live]` (repeated in its Verification Notes cell), so the readiness check reports no advisory code even with every `DOR_STRICT_*` switch on. Crosscheck still skips synth-marked specs. Tests: `test-planner-testdata-synth.sh`; fixture `crosscheck/testdata-synth-single`.

fleet-controller 0.56.3: the `VERIFY_AC_TAGS` catalog entry mentions the build-only routing.

## 0.138.0 (2026-11-21) — Linear's autolinks never reach body.md (F91, F61)

Linear's renderer wraps a bare URL or a bare dotted token as a link to itself: a Verification Plan value `Mixed.Case@Conduit.test` came back as `[Mixed.Case](<http://Mixed.Case>)@Conduit.test` (F91), and `http://localhost:5173` as `[http://localhost:5173](<http://localhost:5173>)` (F61). TicketGen copied that text into `body.md`, which ticket-auto reads, so the ticket carried a corrupted test value; and every autolink made Refinement re-scan a body that had not changed. `ticket-planner` 0.56.3.

- **`body_baseline_unlink`** (`lib/body-baseline.sh`, the one shared body library) undoes exactly that shape, `[T](<U>)` or `[T](U)` where U is T, or T after `http://`, `https://` or `mailto:`, back to T. A link whose target differs from its text is kept. Code spans and fenced blocks are never touched. Plain POSIX awk (mawk has no capture groups).
- **The drift hash undoes autolinks too**, so an autolinked rendering hashes as the composed text: no re-scan for it. A body with no autolink hashes exactly as before; a stored baseline that included autolinks classifies `rebaseline`, which only rewrites the stored hash.
- **Every writer of Linear's text into `body.md` uses it:** TicketGen create, Refinement `adopt` (a person's Linear edit) and `--refresh-bodies`.
- **TicketGen's guard (delivery plan M2):** when Linear's text, autolinks undone, still changes a code literal (`body_baseline_literals`: code-span contents and fenced lines), `body.md` keeps the composed text and a `META|ticketgen|warn` line says so. Refinement then reports the drift (`local-ahead`) for a person to look at. An autolink-only difference keeps the composed text with a `META|ticketgen|info` line.
- **Compatibility.** A planner with an older ticket-auto-pipeline gets pass-through stand-ins for the two new functions, so it writes Linear's text as before and never an empty `body.md`.
- Tests: `test-body-baseline.sh` (unlink, literals, hash, migration), `test-planner-body-drift.sh` (create autolink-only, re-render, changed literal, older library, adopt, refresh).

## 0.137.1 (2026-11-21) — the skill fingerprint covers the ADR gate text a phase follows (#667)

Since 0.136.1 a phase agent follows the ADR gate inline from the shared preamble § 8. The gate's text lived in `skills/adr-gate/SKILL.md`, which no `prompt_manifests` entry listed, so a change to the gate never changed the fingerprint of the phases that run it.

- **The gate moved to `skills/adr-gate/references/gate.md`.** `SKILL.md` keeps its frontmatter, the usage line and one read line, so `/adr-gate` from the planner works as before. § 8 resolves `skill-ref.sh adr-gate references/gate.md`; the missing-file stop now logs `reference-missing fail "adr-gate/gate.md"`.
- **Listed as conditional.** The 8 manifests that load the preamble list the gate file right after it. A `references/` entry counts under `<manifest>:conditional`, so the always-loaded totals do not change.
- **Test.** `test-agent-tool-coverage.sh` checks every preamble manifest lists the gate file after the preamble, and that `SKILL.md` reads the same file instead of holding a second copy.
- Sizes: `adr-gate/SKILL.md` 11,906 → 1,510 bytes, preamble 17,562 → 17,538.

## 0.137.0 (2026-11-21) — verify proves a `[unit]` criterion with a named test it runs itself (#773)

Planned ticket bodies tag each acceptance criterion `[unit]` or `[live]`. `ticket-verify` ignored the tags and tried to prove every criterion on the running system, including the ones only an automated test can prove. `fleet-controller` 0.56.2 (catalog entry), `ticket-planner` 0.56.2 (docs).

- **New flag `VERIFY_AC_TAGS`, default `false`.** With it off nothing changes but one guarded line: Step 1i runs `verify-ac-tags.sh gate`, which prints `AC_TAGS=off`, and every criterion is proved live as before. `--env uat` is always off.
- **With it on, a `[unit]` criterion is proved by a test verify runs.** The agent names the test that asserts the criterion (from the criterion, else by reading the branch's tests). New `lib/verify-ac-tags.sh run` then runs the project's test command once per repository in that repository's verify worktree and judges each named test from that run: a JUnit XML report written during the run, else, when the run wrote none, the name on an output line of a run that exited 0. Notes, PR text, an IMPLEMENT log line and an earlier run are never proof.
- **The test command is learned, never guessed.** `BE_TEST_RUNNER`, else `BE_TEST_CMD`, for a repository listed in `BE_SERVICES`; `FE_TEST_CMD` for any other. With no `BE_SERVICES`, the one side that is configured; when both are, there is no command.
- **One rule when it cannot be proved: the criterion fails.** No named test, no test command, no worktree, a failed or skipped test, or a test that is not in the run's results. It is never proved live instead: the tag says a live attempt cannot prove it, and a fallback would bring back the guess this change removes.
- **`[live]` and untagged criteria are unchanged.** An untagged criterion is live. `[unit]` items still count in `criteria_met` / `criteria_total`; reports say `live` or `unit: <test>` per criterion.
- **Skill text.** The rules are in `skills/ticket-verify/references/ac-tags.md`, read only when the gate prints `AC_TAGS=on`. `SKILL.md` is 37 bytes smaller: a few rationale sentences and hard line wraps went to make room for the one new line.
- **Not changed.** `verify-mode.sh`: a browser ticket whose criteria are all `[unit]` still starts the stack. The verify agent's tools.

## 0.136.2 (2026-11-21) — approval provenance: the implement guard, the backfill and the operator text

0.133.0 made a person's approval terminal-only and had the entry gate and `detect-resume.sh` require `approval_provenance: human` for a complex or manual-mode ticket. Three gaps were left. `fleet-controller` 0.56.1.

- **ticket-implement Step 1 read a bare `approved`.** An agent could approve a complex ticket with `flow.sh human-approve --provenance policy` and run `/ticket-implement` directly, past the router's entry gate. Step 1 now runs `gate-check.sh <ID> - - --mode implement`, which applies the entry gate's rule: `_gate_approval_need` (new; `policy` is enough only for a simple ticket in auto or semi-auto mode with no open `[needs-human]` question, everything else needs `human`, an unreadable complexity included) feeds `_gate_manifest_approved`, and the entry gate's Checks 2.8b/2.8c/4/5a now call the same function. The mode is read-only and prints `IMPLEMENT_AUTH=approved` or `IMPLEMENT_AUTH=none` with a `REASON=` line. One addition, the reapprove gate's case: a `policy` approval is accepted for such a ticket when the log already has a completed implementation, which is ticket-pr-iterate's re-approval in the PR iteration loop. The `rejected`-label path for UAT rework is unchanged. fleetd has no port of the approval rule: it runs `gate-check.sh` itself and spawns the same skill.
- **`manifest-backfill.sh` recorded label approvals as a person's.** The tracker's `approved` label can be set by an agent. An approval read from it is now seeded as `policy`, never `human`: a simple auto ticket carries on, a complex or manual-mode one holds until a person runs `approve.sh`. Leaving such a ticket unapproved would have stranded a simple ticket already past its entry gate. The dry run and the summary say so. A manifest that already has a stage is skipped as before, so an existing `human` is not rewritten.
- **Operator text.** The fleet gate-held notification, the gate's open-questions hold message, `flow.sh`'s usage, `install.sh`, the router's and the appraisal's messages, the READMEs, `features.json` and the public diagram named `/ticket-approve <ID>`, which only prints a command. They now name the command: `bash ~/.claude/skills/ticket-approve/approve.sh <ID>`, run in the person's own terminal from the tickets root.
## 0.136.1 (2026-11-21) — phase agents run the ADR gate inline (#667)

The shared preamble § 8 told every phase agent to invoke `/adr-gate`. No phase agent holds the Skill tool, so the gate could not run as written under the router or under fleetd's `claude --agent` dispatch. No tool was granted and the gate is not a router step.

- **Inline gate.** § 8 now has the agent run `bash ~/.claude/skills/lib/skill-ref.sh adr-gate SKILL.md`, read the printed path in full and follow it, with the request file, wiki root and log file as its input. If the resolver exits non-zero the agent writes `META|reference-missing|fail|adr-gate/SKILL.md` and stops; it never classifies from memory. The gate's last step still runs `adr-gate-parse.sh` on the `=== ADR_GATE_RESULT ===` block, and the agent routes on the verdict only after the parser exits 0.
- **No Write or Read tool.** The verify and pr-review agents hold Bash and Read only, and the guidance extractor holds Bash only. § 8 tells such an agent to use Bash: `cat` to read, a heredoc to write the ADR body file. Everything else the gate does was already a Bash call.
- **`adr-gate/SKILL.md` runs from any directory.** Its four commands used `lib/...` relative to the working directory, or `CLAUDE_PLUGIN_ROOT`, which is unset in a Bash call. They now call the synced `~/.claude/skills/lib/` scripts. `ticket-planner` still invokes `/adr-gate` as a plain skill; nothing changes there except that those commands no longer depend on the working directory.
- **`skill-ref.sh` is unchanged.** It already resolves any file under a skill directory; `test-skill-ref.sh` now pins that for a `SKILL.md`.
- **The coverage test scans the preamble.** `test-agent-tool-coverage.sh` adds the shared preamble, and every file the preamble reads through `skill-ref.sh`, to the scan of each skill that follows the preamble. Its Skill detector also matches a sentence that opens with "Then invoke `/command`", the wording the old § 8 used and the test missed. `KNOWN_GAPS` is unchanged: this gap was never in it.
- **Not in a prompt manifest.** `adr-gate/SKILL.md` is read only when a phase meets an architectural decision, and the size gate counts only `references/` and `templates/` entries as conditional, so it is not listed in `prompt_manifests` and the skill fingerprint does not cover it (it did not before either).

## 0.136.0 (2026-11-21) — the router can review the plan with an independent agent (#667)

Under the router a phase runs as a subagent and cannot spawn another agent, so the adversarial review in `ticket-appraise-exec` Step 3.6 ran inline, in the context that wrote the plan. The router can now run that review itself. `fleet-controller` 0.56.0.

- **New flag `TICKET_ROUTER_PLAN_REVIEW`, default `false`.** With it off nothing changes: no new log line, no new step, the same inline review. It is read once per ticket by `ticket-preamble.sh` and recorded as `META|plan-review|info|router`; every later reader asks `lib/plan-review.sh`, never the environment.
- **New dispatch step `STEP_2_2`, after EXEC and before the entry gate.** The router spawns `ticket-plan-review-agent` (tools: Read, Grep, Glob, Write) on the new `ticket-plan-review` skill. It gets the ticket workspace, the plan artifact and the repositories root, and nothing from the phase that wrote the plan. It writes severity-ranked findings to `plan-review.md` in the ticket workspace and returns one line. In this mode `ticket-appraise-exec` skips Step 3.6 and does not read `references/adversarial-review.md`. Simple tickets are skipped, as before.
- **Bash decides what the findings mean.** `plan-review.sh done` reads the result file: no findings is PASS, findings without a `blocker` are WARNINGS (appended to `notes.md` under `## Adversarial Review` and recorded as a WARN verifier result), a `blocker` is BLOCKED. BLOCKED sends the plan back once: STEP_2 re-runs from `create-artifact` with `plan-review.md` as input, then STEP_2_2 reviews again. A second BLOCKED writes `META|gate-stop|fail|ADVERSARIAL_BLOCKED`. The cap (2) is `revise_loop.max_iterations` on STEP_2_2 in `dispatch-table.json`. A missing or malformed result file is never a pass: `PLAN_REVIEW_NO_VERDICT`, and the next run reviews again.
- **Same records as the inline review.** `EXEC|adversarial-review|done|<VERDICT>`, the `adversarial_review` verifier result and the `ADVERSARIAL_BLOCKED` gate-stop, so the verdict gate, `adversarial-override.sh` and `adversarial-rounds.sh` work unchanged.
- **Resumable.** `detect-resume.sh` reports `PLAN_REVIEW` (`off`, `review`, `revise`, `resolved`, `stopped`) and routes `review` to `STEP_2_2` and `revise` to `STEP_2` with `EXEC_FROM=create-artifact`. A reviewer that died is closed by zombie detection and the review runs again.
- **fleetd.** A ticket-level worker is the router and runs the step. Phase dispatch does not: its preamble records `META|plan-review|info|inline — …`, so the review stays inline. A router-marked ticket that phase dispatch adopts is sent from EXEC to STEP_2_2 and left there with `META|phase-dispatch-skip|warn|`; it never reaches the gate unreviewed.
- **Router text.** The STEP_2_2 instructions are in `skills/ticket-auto/references/plan-review.md`, read only when `PLAN_REVIEW` is `review` or `revise`. To keep the router's SKILL.md from growing, STEP_4's pre-warm block was removed: it only echoed a line and read a placeholder (`{ARTIFACT_PATH}`) nothing sets. The pre-warm instruction to the implement agent is unchanged.
- **Still inline.** The appraise claim verifier (`ticket-appraise` Step 3.5c) and the implement self-review. With the flag on, the appraisal comment is posted before the review and carries no review summary on a first-pass PASS or WARNINGS. See `ticket-auto-pipeline/docs/plan-review.md`.

## 0.135.0 (2026-11-21) — the readiness check warns on the ticket-body-v2 rules, with a strict switch per rule (#773)

0.128.0 made the planner write `## Verify Mode`, `## Errors and Edge Cases`, tagged and grouped criteria and a Scope table that matches Technical Context, and check them at Crosscheck, before a ticket exists. The Definition-of-Ready check did not look at any of it, so a ticket written or edited by hand passed without them. It now reports the same rules on the ticket body. Nothing new blocks by default.

- **Six codes, all advisory by default** (`lib/dor-body-v2.sh`, new, called by `check_ticket_ready`). They are listed in `DOR_ADVISORY`; the ticket stays ready.

  | Code | Fires when | Switch that makes it blocking |
  |---|---|---|
  | `VERIFY_MODE_INVALID` | no `## Verify Mode` section, or its first line is not `**Verify mode:** <shape>` with one of the five shapes | `DOR_STRICT_VERIFY_MODE` |
  | `EDGE_CASES_MISSING` | a feature or improvement, or an `api-only` / `live-backend` ticket, has no non-empty `## Errors and Edge Cases` | `DOR_STRICT_EDGE_CASES` |
  | `AC_UNTAGGED` | a criterion does not start with `[unit]` or `[live]` | `DOR_STRICT_AC_SHAPE` |
  | `AC_COUNT_HIGH` | more than 20 criteria (criteria not grouped) | `DOR_STRICT_AC_SHAPE` |
  | `AC_POST_MERGE_STATE` | a criterion refers to a state after merge or to a base branch | `DOR_STRICT_AC_SHAPE` |
  | `SCOPE_TC_MISMATCH` | the Scope table and `## Technical Context` name different files (not judged without a Technical Context section) | `DOR_STRICT_SCOPE_FILES` |

- **Only a body that carries the contract is judged.** That is a body with a `## Verify Mode` heading, a `## Errors and Edge Cases` heading, or at least one criterion that starts with `[unit]` or `[live]`. The planner's `ticket-body-v2` marker is a line of the initiative's state log and the readiness check reads the body alone, so the body's own content decides (the test-data Source contract is detected the same way). On every other body the six codes are recorded `inapplicable`, with the switches on or off: an older ticket gets the verdict it had.
- **How to turn strict on.** Set the switch to `true` in the environment of every process that computes readiness on the host (the planner session, `fleetd`, ticket-auto), for example `DOR_STRICT_VERIFY_MODE=true DOR_STRICT_EDGE_CASES=true`. Unset or `false` is advisory. A blocking code can be waived per ticket with `dor-check.sh --waive <TID> <CODE> "<reason>"`. All four switches are in `/fleet-controller:fleet-features`.
- **Not promoted.** No code is blocking by default, and the planner's Refinement still forces only `DOR_STRICT_TEST_DATA` and `DOR_STRICT_VPLAN`. Promotion waits for a dispatch rehearsal.
- **`scripts/e2e-preflight.sh`** treats the new switches as Refinement does: it does not force them and reads them from the caller's environment (`DOR_STRICT_AC_SHAPE=true scripts/e2e-preflight.sh <INIT>` fails the `dor` row on an untagged criterion). **Output change:** each child gets one more row, `dor-advisory`, always rc 0, listing the codes that warned. That row is what a rehearsal records before a code is promoted.
- **Same rules on both sides.** The readers are a port of the planner's (this plugin does not depend on ticket-planner). `test-planner-body-template.sh` section 3a runs both over the same specs and fails when the codes or the constants differ.
- **Not covered:** `SECURITY_DECISIONS_MISSING`. The security and identity decisions live in proposal.md and the epic, not in a ticket body, so they stay with Crosscheck. `ticket-verify` still does not read the `[unit]` / `[live]` tags (#773 stays open for that).
- A copy of `dor-check.sh` without `dor-body-v2.sh` (a partial sync) runs none of the six codes and gives the verdict it gave before.
- Golden fixture `business-framing/enabler-bom-java17.md` (a `live-backend` chore) gains the `## Errors and Edge Cases` section its own rule requires.
- Tests: `lib/tests/test-dor-body-v2.sh` (new, 121 cases: each code warns by default, blocks under its own switch only, is silent on a legacy body, and a complete body is clean), `scripts/tests/test-e2e-preflight.sh` (advisory row, strict from the environment), `test-planner-body-template.sh` (parity).
- Versions: `ticket-auto-pipeline` 0.135.0, `ticket-planner` 0.56.1 (test and fixture only), `fleet-controller` 0.55.3 (four `features.json` entries).

## 0.134.0 (2026-11-21) — the approval actuator requires an interactive terminal

A human approval is the fact the entry gate reads before a complex ticket is implemented. It is now recorded only by a person at a terminal, the same way the Regression Risk acknowledgement is (0.132.0).

- **`approve.sh` and `reject.sh` are operator scripts.** Run `bash ~/.claude/skills/ticket-approve/approve.sh <ID>` (or `ticket-reject/reject.sh <ID>`) in your own terminal, from the tickets root. The script shows the ticket and its stage on the controlling terminal and asks for the ticket id to be typed back; the answer is read from `/dev/tty`, never stdin. It refuses (exit 4) inside a Claude Code session or a fleetd worker (`CLAUDE_CODE_SESSION_ID`, `FLEET_WORKER_PID`, `FLEET_GENERATION`) and when there is no terminal. No flag or variable skips either check. A wrong answer records nothing (exit 6). `REPOS_ROOT` is read from the environment, else the ticket's env file, else `./CLAUDE.md`.
- **`/ticket-approve` and `/ticket-reject` print the command.** They no longer run the script: a Claude Code Bash call has no terminal. Every message that says "run `/ticket-approve <ID>`" still works; the skill answers with the command to run.
- **`flow.sh` applies the same check.** `human-reject`, and `human-approve` / `pr-iterate` with provenance `human` (also the default when `--provenance` is absent), exit 15 without a person at a terminal, before the lock and any write. `--provenance policy` is unchanged, so the auto-approval of a simple ticket in `auto`/`semi-auto` mode and ticket-pr-iterate's re-approval work as before. An unknown provenance is a usage error. `set_ticket_approval <ID> true human` refuses an agent or fleetd-worker context as well, and `manifest-backfill.sh` then reports the approval as not seeded.
- **The gate asks whose approval it is.** `gate-check.sh --mode entry` lets a complex ticket (Checks 2.8b/2.8c), a manual-mode ticket (Check 4) and a ticket with open `[needs-human]` questions (Check 5a) through only on `approval_provenance: human`; a `policy` approval there is a hold. `detect-resume.sh` resumes a held ticket at gate-reconcile only on a human approval. `--mode reapprove` accepts either provenance, since it follows ticket-pr-iterate's own re-approval of a ticket that already cleared the entry gate.
- **Shared helper.** `lib/human-terminal.sh` holds the session and terminal checks and the typed confirmation. `regression-ack.sh` is unchanged.
- **Limits.** This stops an unattended agent run and one that only unsets the variables. It does not stop a process that allocates its own pseudo-terminal and types the id, or anything that writes the manifest file directly; closing that needs an operator-owned or signed store, which is not part of this change. ticket-implement's own authorization check still reads `approved` without its provenance; the entry gate and the held-ticket resume are where provenance is enforced.
- **On upgrade.** Approvals already recorded with provenance `human` stay valid. A ticket held at the gate is approved with the command above instead of from inside a session. A complex or manual-mode ticket whose manifest carries a `policy` approval now holds at the entry gate until a person approves it. Scripts that called `flow.sh <ID> human-approve` without `--provenance policy` from an agent or a fleetd worker now get exit 15. The board projection runs from the shell the script runs in: without `LINEAR_API_KEY` there, the approval is recorded and the Linear card moves on the next outbox drain.
- `fleet-controller` 0.55.2: test only. `test-fleet-detect.sh` drops the agent variables before it records a person's approval in its fixtures. fleetd has no approval endpoint and fires no `human-approve`; its gate-hold reconciliation re-runs the entry gate, so it follows the rule above with no code change.
- Tests: `lib/tests/test-ticket-approve.sh` (approve and reject refused in an agent or worker session, with no terminal and on a wrong typed id; approval under a pseudo-terminal; `flow.sh` called directly; policy approval unaffected; the manifest writer), `test-gate-check.sh` and `test-detect-resume.sh` (a policy approval does not release a complex, manual-mode or held ticket). Existing tests that approve as a person run under a pseudo-terminal through `lib/tests/human-pty.sh`.

## 0.133.0 (2026-11-21) — a project can set its own appraise fast-path confidence threshold (#774)

The planner's confidence is a fixed formula that pays for evidence a new one-repo project does not have (several services, existing symbols, prior art). Its tickets top out near 0.85, so the appraise fast path, which needs 0.85, almost never fired there. The formula and the default are unchanged; a project can now lower the bar for itself on purpose.

- **One field: `FAST_PATH_CONFIDENCE_THRESHOLD`.** Read from the environment first, then from the tickets root `CLAUDE.md` (`FAST_PATH_CONFIDENCE_THRESHOLD = 0.75`). The environment variable already existed; it was read with no validation and the `CLAUDE.md` field did not exist. Unset behaves exactly as before (0.85).
- **Allowed: 0.60 to 1.00.** The formula gives 0.50 to a ticket with no evidence, and 0.60 is the lowest score that shows some. 0 is refused, because it would turn the check off. A value that is not a plain decimal in the range is ignored with a warning and 0.85 applies; an invalid environment value does not fall through to a lower `CLAUDE.md` value. **Behaviour change:** an environment value outside the range, which the old code used as given, is now ignored.
- **One resolver, one comparison site.** `lib/fast-path-threshold.sh` (new) resolves and validates; `check_fast_path_eligible` (`lib/appraise-fast-path.sh`) is the only place the threshold is compared, and now resolves it at call time. Pre-approved tickets, the validator floor (`PLANNED_TICKET_MIN_CONFIDENCE`) and the planner's `PLANNER_CONFIDENCE_THRESHOLD` are untouched.
- **A lowered bar is never silent.** Each comparison writes `META|fast-path-threshold` to the pipeline log (threshold, source, default, confidence, result; `warn` when lowered or when a value was ignored). `notes.md` names the threshold when it let a ticket through. `/ticket-env-check` prints a `FAST_PATH_CONFIDENCE_THRESHOLD` row in both modes: `warn` below the default or invalid, `info` above, nothing when unset; never a failure.
- Tests: `lib/tests/test-fast-path-threshold.sh` (new).

## 0.132.2 (2026-11-21) — a ticket that adds new authentication always stops at the approve gate (#762)

0.126.2 gave `reversibility:auth-new` (new auth logic nothing existing depends on) weight 2. A ticket whose only signal was new auth then scored simple and auto-approved in `auto` and `semi-auto` mode.

- **Weight 3.** `complexity-score.sh` now scores `reversibility:auth-new` at 3, the threshold. The ticket scores complex on that axis alone and is held for `/ticket-approve`. The axis line still names the kind: `reversibility:3 (auth-new)`.
- **Unchanged.** `reversibility:auth-reuse` still weighs 0, so a ticket that only puts new endpoints behind an existing check stays simple. `auth-modify` and any other spelling still weigh 3.
- The ticket-appraise rubric, `CLAUDE.md` and the skill doc carry the new weight. SKILL.md shrank.
- Tests: `test-complexity-score.sh` asserts `auth-new` alone is complex at 3 (it asserted simple at 2). `test-gate-check.sh` adds `test_entry_auth_new_alone_held_in_auto`: the real score, read by the real `get_complexity`, is held at the entry gate in auto mode.
## 0.132.1 (2026-11-21) — a fresh ticket's first `appraise-start` no longer logs `ILLEGAL_TRANSITION … from <none>` (#766)

- **Cause.** A new manifest carries no `stage` field: `write_ticket_manifest` (planner, `/ticket-create`) and `ensure_ticket_manifest` never write one, and a ticket run by hand has no manifest at all. `flow.sh`'s warn-only from-check compared that empty stage with the trigger's `from` (`Backlog`, `Todo` for `appraise-start`), so the first call for every ticket warned. `REPOS_ROOT` was set; this is not #608.
- **Fix.** `workflow.json` now declares `"initial_state": "Backlog"`. The from-check reads an absent stage as that state. Only the check uses the stand-in: the manifest, the dry-run `current.stage` and the computed stage are unchanged, so a trigger with no `to` still leaves the stage absent. This also covers manifests already on disk and new epic manifests (`epic-integration-open` expects `Backlog`). No manifest writer seeds a stage, because `manifest-backfill.sh` reads a present stage as "already backfilled".
- **A real illegal transition still warns.** A manifest with a recorded stage is compared as before, and the line names that stage. A trigger that cannot leave the initial state (for example `implement-complete` on a ticket nothing has moved) still warns, as `from Backlog (no stage recorded)`. `<none>` appears only when a `workflow.json` declares no `initial_state`.
- Tests: `skills/ticket-flow/tests/test-initial-stage.sh` (new, real `flow.sh`); `phase1.sh`'s array-`from` warn case now starts from `Review`.
## 0.132.0 (2026-11-21) — the Regression Risk gate reads a recorded acknowledgement, not notes.md (#771)

ticket-implement's Regression Risk gate was cleared by changing `**Status:** UNACKNOWLEDGED` to `ACKNOWLEDGED` in notes.md by hand. Nothing recorded who did it, an agent could make the same edit, and the hold itself left no line in the pipeline log.

- **The gate is a script, and the risk lives in the manifest.** `lib/regression-risk.sh check <ID> <notes.md>` (ticket-implement Step 1) reads two append-only manifest lists: `regression_risks` (every version of the section ever seen, with its fingerprint and text) and `regression_acks` (a person acknowledged that version). ticket-appraise-exec records the risk with `regression-risk.sh record` right after it writes the section, and the gate records any section it sees. The gate passes only when every recorded version has a `provenance: human` acknowledgement.
- **notes.md cannot clear it.** A hand-edited status line clears nothing (`reason=hand-edit`). Deleting or renaming the section after it was recorded still holds (`section-removed`). Putting an earlier, acknowledged text back does not clear a later version (`earlier-risk`). A heading of any level or case counts. A section that cannot be written to the manifest holds (`record-failed`); only exit 0 lets ticket-implement go on.
- **One actuator, for a person at a terminal.** `bash ~/.claude/skills/lib/regression-ack.sh <ID> [--note "<why>"]` prints every unacknowledged version, also text notes.md no longer shows, each with a risk id, and asks for the last id to be typed back. Then it appends `regression_acks` entries (`risk`, `provenance: "human"`, `by`, `at`, `note`) and writes `gate-released` outbox events (`gate: regression-risk`). It never edits notes.md. With nothing outstanding it is a no-op.
- **A pipeline agent cannot clear it for itself.** The script refuses (exit 4) when `CLAUDE_CODE_SESSION_ID`, `FLEET_WORKER_PID` or `FLEET_GENERATION` is set, and when there is no controlling terminal: the answer is read from `/dev/tty`, never stdin, and no flag skips it. The manifest writer refuses the same variables and any provenance but `human`. Limits, stated plainly: an agent that allocates its own pseudo-terminal, or writes the manifest file directly, gets past this, and a person who asks an agent to do so has delegated the decision. It raises the bar; it is not a sandbox.
- **What the approver reads is what they acknowledge.** The current version is shown from notes.md itself and re-read after the answer; an earlier one from the text recorded with it. Each text must hash to the risk id it is shown under, or the script refuses (exit 7). A section that is not plain text (control characters, zero-width or direction marks, bytes that are not UTF-8) is refused and not printed, because it can hide or rewrite what the terminal shows above the prompt; a version recorded in that state keeps no text and is named as withheld. The check is bash and `iconv`, with no `grep -P`.
- **Failures hold.** Anything the gate or the script cannot read, parse, hash or write is never a pass: an unparseable manifest, a NUL byte in notes.md, a failing `awk`, `jq`, `iconv` or sha256 tool all stop.
- **The acknowledgement names the risk.** `risk` is a sha256 of the whole section except three exact boilerplate lines (the status line and the two fixed instruction lines). Text on any other line, including one that starts with `**Status:**` or `→`, is covered. When a re-appraisal changes the section, the gate holds again (`risk-changed`).
- **The hold is visible.** A hold writes `META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=…; risk=…` (fleet lists it under needs attention like any gate-stop) and one `gate-held` event per risk. A pass writes `IMPLEMENT|regression-risk|done|acknowledged: risk=…; provenance=human; by=…; at=…`.
- **Upgrade:** a ticket whose notes.md was hand-edited to `ACKNOWLEDGED` holds once at its next ticket-implement run, until a person runs `regression-ack.sh` for it. No policy acknowledgement exists; every Regression Risk section, `ADJACENT` and `SUPERSEDES` included, needs a person as before. The gate now needs `REPOS_ROOT` (it exits 2 without it, never a pass).
- ticket-appraise-exec no longer writes a `**Status:**` line into the section.

## 0.131.2 (2026-11-21) — ticket-implement no longer tells its agent to use tools it does not have (#667)

`ticket-implement-agent` holds Bash, Read, Write, Edit, Grep, Glob and three GitNexus tools. Three steps of `ticket-implement/SKILL.md` needed the Agent tool, the Skill tool or another plugin's slash command, so under the router and under fleetd the agent skipped them or made something up. No tool was granted: each step now runs with the tools the agent already has.

- **Step 4, openspec mode.** The agent applies the change itself (read `proposal.md`, `design.md`, `specs/`, then work through `tasks.md` and tick each box) and keeps the same difficulty JSON for Step 4c. It no longer spawns a `general-purpose` agent to run `/opsx:apply`.
- **Step 4b, code review.** The agent reviews its own full diff against a fixed five-point checklist, with the same severity rule, 3-cycle cap and `CODE_REVIEW_EXHAUSTED` gate-stop. It no longer spawns a reviewer that calls `Skill("superpowers:requesting-code-review")`, a skill from a plugin this marketplace does not ship. The independent review of the change is the PR-REVIEW phase, which runs in its own session.
- **Step 5, commit.** Plain `git add <paths>` and `git commit -m`, with the title from the existing template, in place of `/commit-commands:commit`.
- **New test `lib/tests/test-agent-tool-coverage.sh`.** For every skill and agent pair in `dispatch-table.json` it scans the skill's `SKILL.md` and `references/` for instructions that need the Agent tool, the Skill tool, a task or web tool, or an `mcp__…` tool, and fails when the agent's `tools:` line lacks it. Gaps in other phases that predate the test (ticket-appraise, ticket-appraise-exec, ticket-reproduce, ticket-verify, ticket-pr-review, ticket-gate-reconcile) are listed in its `KNOWN_GAPS` ratchet: a new gap fails, and so does a listed one that has been fixed.
- **Not included:** the other phases' gaps, and the ADR gate (`skill-preamble-auto.md` § 8 tells every phase to invoke `/adr-gate`, which needs the Skill tool).

## 0.131.1 (2026-11-20) — the complexity score is logged in one format (#769)

- **Two log lines disagreed.** One appraisal logged `complexity-sweep|done|complex, score: 3/3, …` and then `appraise|done|complex (score 6: …)`. Both numbers were right: the sweep summed 3, and the blast-radius write-back added 3. But the sweep line was a template the agent filled in, the done line was free text the router composed, and `/3` read as a maximum when 3 is the threshold.
- **One formatter.** `complexity-score.sh summary <ticket-dir> [sweep|final]` renders the score from the `## Complexity` block of notes.md. The sweep line is now `sweep: complex, score 3 (threshold 3, blast radius not yet applied), axes: reversibility:3 (auth-modify)`. The done line is now `final: complex, score 6 = sweep 3 + blast-radius 3 (threshold 3), axes: reversibility:3 (auth-modify), blast-radius:3`.
- **The done line no longer depends on the router's wording.** `phase_terminal_write` writes the `final` line for `APPRAISE|appraise|done` whenever notes.md has a score, on the manual path and on fleetd's. Without a ticket dir or a score, the caller's message stays as before.
- **Not changed.** notes.md, the weights, the threshold and every exit code of `write` and `blast`. No parser reads either message: `detect-resume.sh`, `gate-check.sh`, `reconcile-comments.sh`, `run-summary.sh`, the dashboards and the fleet detectors match these lines by phase, step and status only, and read the score from notes.md.
- Tests: 10 new in `test-complexity-score.sh`, 3 new in `test-spawn-helper.sh`; 11 of them fail on the old code.

## 0.131.0 (2026-11-21) — env-check reports what a run needs besides variables

`/ticket-env-check` passed on a host where verify, appraise and prescan then failed or degraded mid-run (GitHub #772). It now reports five more rows, from `lib/readiness-env-check.sh`:

- **`VERIFY_ENV_START`** — `env-start.sh` at the tickets root: present, readable, passes `bash -n`, reads `VERIFY_REPO_PATH_*`. A missing file made `verify-env-up.sh` exit 127 for every browser and live-backend ticket. The script is never run.
- **`PLAYWRIGHT_MCP`** — an MCP server keyed `playwright` is configured. The row says "config only": a shell cannot see whether the server is connected in the agent session.
- **`PLAYWRIGHT_BROWSER`** — the browser that server launches. For an exactly pinned `npx @playwright/mcp@X.Y.Z` already in the npx cache the exact build is checked, which is the failure the rehearsal hit (a firefox build was installed, but not the one the server wanted). Otherwise an installed build is reported as `info` "revision not verified", never `ok`. The note gives the `install-browser` command; nothing is installed.
- **`GITNEXUS_INDEX`** and **`PRESCAN_DOCS`** — how many code repos under `REPOS_ROOT` are in the GitNexus registry and have `.ticket-auto/<slug>/docs/INDEX.md`, with the command for the first missing one. Freshness is not judged.
- **All five are warnings.** Each is needed by some tickets only, or the pipeline falls back without it, so none counts as an issue and the exit code is unchanged. `info` marks a row that does not apply (no code repo, a remote Playwright server). fleetd's boot gate runs `fleet-env-check.sh`, which does not read these rows.
- Validate mode (`env-check.sh --mode=validate`) prints the same five as pass/warn/info lines; a missing `env-start.sh` was silent there.

## 0.130.1 (2026-11-21) — planner feedback records the real predicted confidence and changed files (#768)

`planned-feedback-write.sh` wrote `confidence_predicted: 0`, empty `files_changed` and `services_touched`, and `decision_drift: "major"` for every planned ticket, Smooth runs included. Three causes:

- The Planner Context block was read only from the tracker, and only when the calling shell had `get_issue` loaded. The router's post-implement block sources this file alone, so the read never ran. The block now also comes from the planner's own `body.md`, then from the workspace `context.md`; a failed tracker read falls back to them.
- The ticket branch was read from a `META|branch|info|` log line that nothing writes, the diff ran only when the cwd was a git repo (the router runs from the tickets root), and the base was fixed at `origin/main`. Branch and base now come from `META|branch-context`, and the diff runs in the ticket's worktrees under `$REPOS_ROOT/.ticket-auto/worktrees/<TID>/`. Paths carry the repo directory name, as Target Symbols do.
- A missing prediction was written as `0`. It is now `null`, with `decision_drift: "unknown"`. `planner_drift_compute` already skips a null prediction.

Refs #774: the planner's confidence values in that report are what the documented formula gives for a one-repo greenfield project; no threshold or formula changed here.

## 0.130.0 (2026-11-21) — board frames for a recording, and a Recording section in env-check

Fourth slice of the `ticket-auto-record` change: a ticket run with `--record` can now also keep a picture of the board each time its card moves.

- **New board driver `lib/board-drivers/recorder.sh`.** Opt-in: set `FLEET_BOARD_DRIVERS=linear,recorder`. After `linear` has moved the card, the recorder opens `RECORD_BOARD_URL` in a headless browser, waits until the card is under its new column's header and saves `artifacts/recordings/board-{SEQ}-{event}.png`, cropped to that column, with a `board` entry in the recording manifest. `/ticket-record-stitch` already shows such frames for 2 s each.
- **It cannot hurt a run.** The driver exits 0 for every input, so a drain never fails or retries because of it; the screenshot runs under `timeout` (`RECORD_SHOT_TIMEOUT`, default 25 s, at most 55); it never writes to the pipeline log, so `META|outcome` stays the last line; it projects nothing and changes no cursor. A host that does not list `recorder` sees no change.
- **One frame per backlog, and only a true one.** A move that a later event in the outbox already replaced is skipped (`superseded`); a move `linear` has not applied yet is skipped (`board-not-applied`); a card not seen in the expected column is skipped (`column-mismatch`) and no file is kept. Failures are manifest entries with a short reason (`timeout`, `session-expired`, `no-session`, `browser-missing`, `no-board-url`, `bad-board-url`, `shot-failed`).
- **`RECORD_BOARD_URL` must be an `https://linear.app/` project or view URL** (`/project/` or `/view/` in its path), so only the filtered board is ever opened.
- **The saved Linear session is private.** `recorder.sh login` (headed browser) or `recorder.sh import` (a Playwright storage state on stdin, for a host with no display) writes `$REPOS_ROOT/.ticket-auto/record/linear-session.json` with mode 0600 in a 0700 directory, beside a `.gitignore` holding `*`. It is a full login for its user: use a dedicated read-only Linear user. No code prints it. Playwright is not bundled; the operator installs it under `.ticket-auto/record/`.
- **`/ticket-env-check` has a Recording section**, printed only when `RECORD_ALLOWED` is set: `RECORD_ALLOWED`, `RECORD_BOARD_DRIVERS`, `RECORD_BOARD_URL`, `RECORD_FFMPEG`, `RECORD_BROWSER`, `RECORD_SESSION`, `RECORD_SESSION_MODE`, `RECORD_SESSION_IGNORED`. Every row is `ok` or `warn`; none changes the exit code.
- The board layout is read from the live Linear page; that path has no automated test and is checked on a real board before the feature is documented for operators.

## 0.129.0 (2026-11-20) — a cancel transition: retire a ticket through flow.sh (#770)

There was no way to retire a ticket nobody will finish. `human-reject` sends it back to Todo, so an obsolete or duplicate ticket had to be set to Canceled by hand in Linear, which left the manifest on its old stage, wrote nothing to the outbox or the pipeline log, and kept the pipeline's labels on the card. Also `fleet-controller` 0.55.1.

- **New `cancel` trigger** (`workflow.json`): any stage except `Done` → `Canceled`. It removes the four projected flags, clears the approval, and emits one `ticket-cancelled` event with the reason. `flow.sh <ID> cancel --reason "<text>"` (`--reason` is short for `--data reason=…`); a reason is required. Not for epics.
- **`Canceled` is final.** `flow.sh` now refuses every other trigger on a cancelled ticket with **exit 14** and writes nothing, so a worker still running when its ticket was cancelled cannot move it back to Ready or Review. `flow-run.sh` passes 14 through and writes no log line. A superseded generation cannot cancel (exit 9/10), as for any trigger.
- **Board projection.** `ticket-cancelled` moves the card to the cancelled column and removes `needs-info`, `needs-adr`, `rejected` and `reviewed`; other labels stay. The column is the state named `Canceled`, else the team's first state of type `canceled` (new `column_type` fallback), so a board that spells it "Cancelled" works. `validate-linear-config.sh` accepts the same fallback.
- **New `/ticket-cancel <ID> --reason "<why>"`** (`skills/ticket-cancel/cancel.sh`), the one actuator. It fires the trigger, then appends `META|cancel|info|reason=…; from=…; by=…` and `META|outcome|info|cancelled: …` to the pipeline log, outcome last. It refuses while a worker for the ticket is alive (exit 6; `--force` cancels under it, never kills it), refuses `Done` tickets and epics (exit 5), and is a no-op on a repeat.
- **Dependents are not released.** `ticket_pipeline_merge_state` reports `cancelled` (not Done) for a cancelled blocker, checked before any log evidence. Fleet dispatch prints `blocked by <ID> (cancelled — …)` and `/ticket-cancel` lists the blocked tickets. Dispatch never enqueues a cancelled child and names it on every pass; its epic cannot reach "all children Done" while it lists that child.
- **Not included:** no Linear comment with the reason (the board driver projects a column and labels only), no removal of labels the driver does not own (a leftover `claimed`), no epic cancel, no reopen.
- The README state diagram and the public pipeline diagram draw the trigger; `gen-mermaid.sh` now draws any-state triggers and tombstone stages.

## 0.128.0 (2026-11-20) — planned ticket bodies state verify mode, errors and edge cases, and security decisions (#773)

`ticket-planner` 0.56.0. A review of one epic's planned tickets found the same gaps in every generated body. Specify now writes them, and a new Crosscheck family checks them for initiatives planned from this version on (contract marker `ticket-body-v2`, written on the first Specify dispatch; older and in-flight initiatives are unchanged).

- **Verify mode.** Every spec carries `## Verify Mode` with the line `**Verify mode:** <shape>` (`browser`, `api-only`, `diff-only`, `build-only` or `live-backend`). The composer copies it into the ticket, where `lib/verify-mode.sh` already reads it before any heuristic (#779), so an API, git or scaffold ticket no longer runs in browser mode. Missing or malformed: `VERIFY_MODE_INVALID` (blocking).
- **Errors and edge cases.** Feature and improvement specs, and every `api-only` or `live-backend` spec, carry `## Errors and Edge Cases` with five prompts: failure, check order of 401/403/404/422, empty or malformed input, late or concurrent responses, unauthorised viewer. Missing: `EDGE_CASES_MISSING` (blocking).
- **Criteria.** One criterion per response or behaviour instead of one per field, about 20 at most (`AC_COUNT_HIGH`, warn); each tagged `[unit]` or `[live]` (`AC_UNTAGGED`, warn); worded to hold on the PR branch, never "once merged" or "on `develop`" (`AC_POST_MERGE_STATE`, warn).
- **Scope and Technical Context agree.** The Scope table lists every file Technical Context names, read-only ones marked; `SCOPE_TC_MISMATCH` (warn) names the files that differ.
- **Security and identity decisions.** A plan that touches sign-in, accounts, tokens, secrets or personal data lists identifier normalisation, secret policy per environment and token handling in proposal.md `## Security & Identity Decisions`, each as a `policy` row of `## Parameters`, so a person is asked before Review instead of the epic carrying an unconfirmed assumption. Epic Gen copies the section into the epic. `SECURITY_DECISIONS_MISSING` (warn).
- **Smaller prompt rules:** Technical Context states constraints, not exact calls; Signals `Decision` covers only the ticket's own slice; a scaffold pins the major version of what it installs; a ticket that needs a state is blocked by the one that creates it.
- **Templates.** `templates/*.md` (read by `/ticket-create`) gain `## Verify Mode`; `feature.md` and `improvement.md` gain `## Errors and Edge Cases`. A template left unfilled classifies as before.
- **Not changed:** the Definition-of-Ready check does not require the new sections, `ticket-verify` does not treat `[unit]` and `[live]` criteria differently, and the five warn codes do not block. Each is a decision left for a later change.
- New libs `ticket-planner/lib/planner-body-template.sh` and `planner-crosscheck-body.sh`; new test `test-planner-body-template.sh` (135 cases; composed bodies go through `verify_mode_shape` for all five shapes, and the golden bodies keep the same readiness verdict with and without the new sections); three Crosscheck fixtures (`body-v2-*`); the business-framing golden bodies carry the new sections.

## 0.127.3 (2026-11-20) — the tickets root may be a git repo or a plain directory (#763)

Both layouts were already in use and each had a defect. Both are now supported and documented (README "Tickets root layout").

- **Plain (non-git) tickets root: no failed commit, no warning.** `openspec-tracking-check.sh commit` returned 2 there, so every complex ticket logged `OPENSPEC_ARTIFACT_COMMIT — rc=2` as a warning and then `OPENSPEC_ARTIFACT_UNTRACKED`. It now prints `OPENSPEC_COMMIT_STATUS=not-git` and exits 0, and `appraise-exec-coherence.sh` logs one info line, `OPENSPEC_ARTIFACT_NOT_COMMITTED`. `assert` reports `not-git` (exit 0) for a plan that is on disk; a plan that is gone is still `missing`.
- **Simple-fix tickets never log `OPENSPEC_ARTIFACT_UNTRACKED`.** `assert` ran its git check before it looked for a change dir, so under a plain root a simple-fix ticket got exit 2 and the warning. It now looks first and answers `not-applicable`.
- **Git tickets root under `REPOS_ROOT`: verify no longer stops.** With no `--services`, `verify-env-up.sh` took every git repo under `REPOS_ROOT`, the tickets repo included. That repo has no ticket branch, so the run gate-stopped `VERIFY_WORKTREE_FAILED`. The tickets root (`--tickets-root`, else the current directory) is now left out.
- **`/ticket-env-check` reports the layout** as `TICKETS_LAYOUT` (`git repo` or `plain directory`), and warns `UNSUPPORTED` for a tickets root inside another repo's work tree, where plans cannot be committed. `ticket-dir.sh layout [<root>] [--row]` is the one classifier.

## 0.127.2 (2026-11-20) — one fact, one outbox record: `appraise-started` and `human-approved` no longer written twice (#767)

- **Cause.** `flow.sh` emits exactly one event per invocation, keyed `{tid}:{rev}`, and that is unchanged. The duplicates came from callers that fired a trigger twice for one fact. `appraise-start` was fired by the router before the appraise agent was spawned (complexity `simple`, a placeholder) and again by ticket-appraise Step 4 to pass the real score. `human-approve` was fired again by every repeated `/ticket-approve` on an already approved ticket, and by the entry gate's policy approval (Check 5) on a ticket a person had already approved.
- **`appraise-started` once, `complexity-scored` for the score.** Step 4 now runs `lib/appraise-claim.sh <TID> --complexity simple|complex`. It fires `appraise-start` only when the manifest stage is not `Todo` yet (a standalone `/ticket-appraise`), then emits the new vocabulary event `complexity-scored {complexity}` through `emit_event`. The event has no trigger, changes no manifest state and projects nothing to the board (`board_drivers.linear.events` maps it to `null`). Its idempotency key is `{tid}:complexity-scored:{rev}:{complexity}`: re-running Step 4 is a no-op, a corrected score or a re-appraisal emits again. `appraise-started.complexity` is only what was known at claim time; read the score from `complexity-scored`.
- **`/ticket-approve` twice is one approval.** `approve.sh` fires `human-approve` only when the manifest does not already record a human approval at `Ready` with no pending event. Otherwise it prints `already_approved=true` and still clears a `needs-info` flag. A re-approval after `/ticket-reject`, after a gate-reconcile re-hold (`re-claim`) or after `implement-complete` still fires, because each of those clears the approval or moves the stage. A person approving over a policy approval still fires and records `human`.
- **The entry gate does not approve an approved ticket.** Check 5 skips its `human-approve --provenance policy` call when the manifest already records an approval at `Ready`. Before, it wrote a second `human-approved` and replaced `approval_provenance: human` with `policy`.
- **Existing outboxes.** Duplicate records already written are harmless: the Linear driver writes desired state (column, assignee, labels), so a repeated event is a no-op, and nothing in this repository counts either event. They are not rewritten; a consumer that counts must count from this release on.
- **Unchanged on purpose:** `flow.sh` has no dedupe, and the router still claims at the start of every STEP_1 run, so an appraisal that is restarted after a crash writes one `appraise-started` per attempt.
- Tests: `lib/tests/test-outbox-single-fact.sh` (new; real `flow.sh`, `approve.sh`, `reject.sh` and `appraise-claim.sh`) and two Check 5 cases in `test-gate-check.sh`.

## 0.127.1 (2026-11-20) — ticket-critique gives planned bugs the bug checks (#677)

- **Checks 5 and 6 branch on the ticket type, not the `bug` label.** A planned or `/ticket-create` bug has `type: bug` in its local manifest and no tracker label, so ticket-critique ran the feature checks on it: no missing-repro-steps BLOCKER and no -25 deduction. `critique-fetch.sh` now prints `TICKET_TYPE` in every mode (`--from-audit`, which `--no-post` uses, `--from-appraise` and `--workspace`), and the skill branches on it.
- **One derivation: `lib/ticket-type.sh`.** The manifest `type`, else a whole `bug` label, else `feature`. `persona-select.sh` (`PERSONA_TYPE`, debugger overlay) now calls it instead of its own copy.
- **Entry gate Check 2.5b (`BUG_NO_REPRO`) reads the manifest type first.** A ticket with a manifest type is no longer classified by label or by wording; a ticket with none keeps `get_ticket_type`.

## 0.127.0 (2026-11-20) — stitch a recording into a video

Third slice of the `ticket-auto-record` change: the frames a `--record` run saved can now be turned into a video.

- **New `lib/record-stitch.sh`.** `plan clip <TID>` and `plan video <TID>...` are pure bash/jq and never run ffmpeg: they read each ticket's `artifacts/recordings/manifest.jsonl` and print an ffmpeg concat list, with one `#title` line per ticket for `video`. `render` runs ffmpeg over a plan; `clip <TID>` writes `<ticket dir>/artifacts/recordings/<TID>-verify.mp4` (the latest VERIFY attempt, 1.5 s a frame) and `video [--out FILE] <TID>...` writes one video with a 2 s title card per ticket, then its board frames (2 s) and app frames (1.5 s) in time order. Output is 1280×800 H.264.
- **The planner decides what is shown.** Only `ok` entries; only frames from an environment `RECORD_ALLOWED` allows at stitch time, so a recording made when `uat` was allowed is not stitched after it is taken off the list; only the latest VERIFY attempt; only files whose name matches the recording pattern and whose real path is inside that ticket's own `artifacts/recordings/` (no symlinks, nothing globbed). `render` checks every file of a plan it is handed the same way. A line of the manifest that does not parse is skipped.
- **Failure writes nothing.** An empty plan (exit 3), a host without ffmpeg (exit 4) or a failed ffmpeg (exit 5) leaves no file and keeps an earlier video. The stitch never writes to the pipeline log, the manifest or a frame.
- **New skill `/ticket-record-stitch <id>... [--out FILE]`** (`--clip <id>` for one ticket's clip): a thin wrapper around the script, with no pipeline preamble.
- CI installs `ffmpeg` (`.github/actions/install-deps`): the render cases of `lib/tests/test-record-stitch.sh` use the real `ffmpeg` and `ffprobe` and fail without them. The planner cases run with a tripwire `ffmpeg` on PATH.
- `docs/skills/`: new `ticket-record-stitch` page; the `ticket-verify` page now describes Step 1h (recording).

## 0.126.2 (2026-11-20) — complexity sweep no longer holds simple tickets for reused or greenfield auth, or for test callers (#762)

- **The auth trigger has three kinds.** The Reversibility axis fired at weight 3 for any ticket that touched auth, so a ticket that only put new endpoints behind an existing middleware was held at the complex gate. The appraiser now records `reversibility:auth-modify` (3) when existing auth behaviour changes, `reversibility:auth-new` (2) for new auth logic nothing existing depends on, and `reversibility:auth-reuse` (0) when an unchanged check is only applied to new endpoints. `complexity-score.sh` does the weights. `auth-new` alone stays simple, and any second axis makes it complex. A bare `auth`, or any spelling the script does not know, still weighs 3.
- **Test code is not blast radius.** `get_blast_radius_override` counted `smoke test (test/smoke.test.js)` as a second execution flow, and test files as d=1 callers. A flow that names a test file or directory, or is named for a test ("test harness", "supertest suite"), is no longer a flow. A d=1 count drops the test files listed in its parentheses, but only when the list names every caller: a bare `5 callers` stays 5. The HIGH/CRITICAL risk trigger is unchanged. The Blast Radius template now asks for the caller files.
- **Not changed.** The fast-path keyword scan (`detect_reversibility_trigger`) still escalates on any auth word; it is the deliberate over-inclusive floor for planned tickets. Two flows that are both production flows still escalate, including flows on an `additive` row.
- Tests: 9 new in `test-notes-parse.sh`, 9 new in `test-complexity-score.sh`; 12 of them fail on the old code, the rest guard the cases that must stay complex.

## 0.126.1 (2026-11-20) — verify-mode.sh no longer sends API-only, git-only and docs-only tickets to the browser (#761)

- **Negated phrases and code are not browser signals.** `verify-mode.sh` counted "**No screen**", "no **login**" and "**open the** PR" as browser signals. It also counted `login` inside a path (`POST /api/users/login`), a file name, a branch slug (`epic/…-sign-up-login-and-…`) and the readiness scorer's own `**Mode:** browser (verify: browser)` line in notes.md. All of these are now dropped before browser words are counted.
- **"No screen" and "API only" are declarations.** A ticket that says "No screen", "no UI", "API only" or "docs-only" is a browser ticket only when it also names an action on a page (click, button, navigate, dropdown). An API ticket says "login" on every line; a ticket with API rows and page rows still clicks a button, and stays `browser`.
- **Two new shapes, mapped to the existing verify paths.** `verify_mode_shape` prints `browser`, `api-only`, `diff-only`, `build-only` or `live-backend`. `api-only` ("API only", or with no browser signal left: "no screen", `curl`, an HTTP verb and a path, `npm test`, supertest, `Test User: None`, `Navigation Path: n/a`) runs the `live-backend` path. `diff-only` ("git-only", "docs-only", or "no UI" together with "no API" or "no code") runs the `build-only` path, which starts no environment. `VERIFY_MODE` keeps its three values, so `verify_record_verdict`, `persona-select.sh --verify-mode`, the `--from-step` resume and fleetd are unchanged. For the two new shapes the script also prints `VERIFY_SHAPE=` and logs `Context loaded, shape=<shape>, mode=<mode>`; `references/build-only.md` and `references/live-backend.md` each gained one paragraph saying what the shape means for the checks.
- **An explicit field wins.** `Verify mode: browser|api-only|build-only|diff-only|live-backend` (bold or plain, or a `## Verify Mode` section) overrides every heuristic. The planner does not write it yet (#773).
- **The entry gate follows.** `verify_mode_gate_profile` maps `api-only` to the `api-only` profile and `diff-only` to a new `diff-only` profile that needs the expected behaviour only (no login, page, environment or build command). An API ticket that names credentials is no longer held for a navigation path.
- **Unchanged on purpose:** a ticket with no signal of any kind still classifies `browser`. The issue's "consider making the fallback api-only" is a product decision and was left alone.
- Tests: `lib/tests/test-verify-mode.sh` gains reduced copies of four tickets with no page and two real browser tickets (`fixtures/verify-mode/shape/`), a unit test per phrase, the explicit field, and the CLI/log line; `test-verify-readiness.sh` covers the `diff-only` profile.

## 0.126.0 (2026-11-20) — VERIFY capture under `--record`

Second slice of the `ticket-auto-record` change: a recording ticket's browser verification now keeps one picture of the app per step.

- **New `skills/ticket-verify/references/record.md`**, read only when recording is on for the ticket (`record.sh enabled`) and the ticket verifies in browser mode. It tells the verify agent to fix the viewport at 1280×800 before the first navigation, to take one extra screenshot each time a step has settled, and to hand it to `record.sh append` with the page's real URL. `record.sh` alone decides whether that page's environment may be recorded, and names and lists the file; the agent never touches `artifacts/recordings/`.
- A step whose form holds a typed password gets no frame. A failed screenshot or a failed `append` is ignored: recording never changes the verdict, the report or the pipeline log.
- `ticket-verify/SKILL.md` gains one guarded line (Step 1h) and did not grow: the bytes were paid for by trimming repeated prose. The reference is listed in `prompt_manifests["ticket-verify"]`, so it counts under `ticket-verify:conditional` and in the skill fingerprint.
- Build-only and live-backend verification, and REPRODUCE, record nothing.
- New test `lib/tests/test-verify-record-reference.sh` (13 cases; one runs the reference's own `append` command line against `record.sh`).
## 0.125.0 (2026-11-20) — an epic child waiting for a human merge stays in Review (#765)

- **The board no longer shows Done for an unmerged PR.** A child of a `UAT Policy: epic` epic used to close to `Done` on a passing PR review even when its PR was left for a human to merge (`Merge Policy`, or autonomy `manual`). `uat_decide_trigger` now picks the new trigger `pr-review-pass-merge-pending` in that case: the ticket is marked `reviewed` and stays in `Review`. It still never parks in `UAT`. The trigger carries the verdict gate.
- **`merge-poll.sh` closes the ticket when it sees the merge.** `merge_poll_sweep` now ends with `merge_poll_close_merged`, which fires the new trigger `merge-observed` (`Review → Done`) through `flow-run.sh` for a ticket that is in `Review` with the `reviewed` flag and whose PR `ticket_pipeline_merge_state` reports `merged`. It fires once: after it the stage is `Done`. A failed `flow.sh` call is retried by the next sweep. Both the run-end sweep and fleetd's periodic sweep call it, so no fleet-controller change is needed. With no fleetd running, run `bash ~/.claude/skills/lib/merge-poll.sh <log-dir>/runs.jsonl` after the merge.
- **Unchanged:** an epic child whose run may merge its own PR still goes straight to `Done`; `per-ticket` policy still parks a pending merge in `UAT`; epic acceptance (`epic-integration-open` / `epic-uat-start` / `epic-uat-pass`) is untouched. Dependents were never released early and still are not: blocked-by resolution reads the merge record, not the board column.
- Two new vocabulary events, `pr-review-passed-merge-pending` (labels only, no column) and `merge-observed` (column `Done`), both in `board_drivers.linear.events` and drawn in the state diagram.
- New tests in `test-merge-poll.sh` (six, against the real `flow.sh`), `test-pr-review-transition.sh` and `test-branch-resolve.sh`.

## 0.124.0 (2026-11-20) — `--record` flag, recordable-environment guard, `record.sh` (fleet-controller 0.55.0)

First slice of the `ticket-auto-record` change: one run of a ticket can be kept as a short demo video. This release adds the switch and the library; VERIFY capture, the stitch command and the board recorder follow.

- **`/ticket-auto {ID} --record`** (or `TICKET_RECORD=true`) turns recording on for a ticket. The preamble writes `META|record|info|on` once; resumes keep it, `RECORD_DISABLE=true` turns it off. The result block gains `RECORD:`. An explicit `RECORD=` key argument is accepted and wins over `TICKET_ARG`.
- **New CLAUDE.md fields `RECORD_ALLOWED`, `RECORD_UAT_SYNTHETIC`, `RECORD_BOARD_URL`.** `RECORD_ALLOWED` lists the environments that may be recorded (`local`, `uat`); it must only name environments holding synthetic data, and `uat` also needs `RECORD_UAT_SYNTHETIC=true`. `--record` without a valid field exits 1 before anything is written; `TICKET_RECORD=true` without one only warns, so a fleet-wide default never stalls fleetd. All three go into the env file (`spawn_write_env`, which also inherits them from the caller's environment so the router's resume rewrite keeps them) and are checked by validate-mode `/ticket-env-check` when set.
- **New `lib/record.sh`**: `record_enabled`, `record_allowed_parse`, `record_env_allowed`, `record_field`, `record_url_env`, `record_append_entry`, and `record.sh append --tid --phase --step --src --url`. `append` maps the page URL's origin to `local`/`uat`, refuses (and deletes the file) for any other or a not-allowed environment, and otherwise copies the screenshot to `artifacts/recordings/{phase}-a{attempt}-{NNN}.png` and lists it in `manifest.jsonl` under a `flock`. It never writes the pipeline log and exits non-zero only on bad arguments.
- The preamble warns when recording is on and `FLEET_BOARD_DRIVERS` does not list `recorder` after `linear`.
- fleet-controller 0.55.0: `TICKET_RECORD` catalog entry in `features.json`; a fleetd test that a result block with `RECORD:` parses unchanged.
- New test `lib/tests/test-record.sh` (38 cases, including 20 concurrent appends and a torn manifest line).

## 0.123.2 (2026-11-20) — a phase verdict never comes from a stale agent-return file (#764)

- **The router no longer routes on an earlier phase's or attempt's return.** The router hands every agent's return over in one shared file, `./logs/<ID>-agent-return.txt`. When a return was not written for the current spawn, `router-step.sh post-spawn` read the file still on disk (another phase's return, or an earlier attempt's), or re-parsed the phase capture, which keeps earlier attempts. A live PR-REVIEW with 71/71 ACs passing was routed BLOCK this way. The same path could also route an old PASS as the current verdict.
- `spawn_agent_pre` now removes the previous spawn's return file before each spawn, so any file post-spawn reads was written after the spawn began.
- `post-spawn` with no return file captures and parses nothing. It logs `META|agent-return|warn|<PHASE> attempt=<n>: no return file …`, and VERIFY / PR-REVIEW fail closed (`no-verdict`), never on an earlier capture.
- `phase-result-parse.sh` reads only the last attempt of a capture file. Its `--- Attempt N ---` header drops every earlier block, so an attempt with no PHASE_RESULT block is `absent`, never the previous attempt's verdict.
- Four new tests in `test-router-step.sh`; three of them fail on the old code. fleetd's phase-dispatch path writes a fresh temp file per call, so it was not exposed to the stale file. It shares the parser change.

## 0.123.1 (2026-11-20) — fix the create-guard test's stdin race (#755)

- **`test-ticket-create-guard.sh` no longer fails at random.** Its harness fed the hook with `printf | bash` under `pipefail`. With `TICKET_CREATE_GUARD=off` the hook exits before it reads stdin, so when the hook won the race `printf` got EPIPE and the test failed (nightly run on 2026-11-18, `test_guard_off_allowed`). The harness now passes the payload as a here-string, as `test_missing_jq_fails_open` already did. New test `test_guard_off_unread_large_payload_allowed` sends a payload larger than a pipe buffer with the guard off; the old harness fails it every time. Test-only change; the hook is unchanged.

## 0.123.0 (2026-11-20) — board labels, shadowed skills, app-knowledge moves to the project

- **`/ticket-env-check` now checks the four labels the Linear board driver projects** (`needs-info`, `needs-adr`, `rejected`, `reviewed`) whenever `LINEAR_API_KEY` is loaded. The driver never creates a label, so a team missing one fails that event's projection permanently. New rows: `LINEAR_TEAM` (from `LINEAR_TEAM_ID` as key, name or id, else the only visible team) and `label:<name>`. A missing label is `missing` and counts as an issue. The match is case-insensitive, the same as the driver's.
- **`env-check.sh --create-labels` creates the missing ones**, and nothing else. The skill offers this after the table and runs it only when the user agrees. Creating a label also removes the driver's cached team copy, so the next projection sees it without waiting out the 15-minute cache.
- New `lib/linear-labels.sh` holds the check and create logic. It also has a CLI: `linear-labels.sh check|create [--team REF]` (exit 0 all present, 1 missing or a create failed, 4 Linear unreachable).
- `ENV_CHECK_SKIP_LINEAR=1` skips the Linear calls; `test-env-check.sh` sets it, and its label tests run against a fake curl.
- **New SessionStart hook `hooks/unshadow-skills.sh` moves stale user-level skill copies aside.** A `~/.claude/skills/<name>/SKILL.md` named like a plugin skill runs instead of the plugin's, with no warning. Old copies kept alive by a dotfiles repo ran a September router that lacked `router-step.sh`, and it routed a 16/16 VERIFY PASS as FAIL. The hook renames each such file to `SKILL.md.shadowed-<stamp>` (never deletes), and also catches the retired name `ticket-fleet-controller`. It leaves a symlinked copy in place and reports it, and it tells you in a session message what it moved. `TICKET_UNSHADOW=warn` reports only.
- **`/ticket-env-check` reports shadowing skills** at user and project level (`SKILL_SHADOW` rows; validate mode fails on one). **It no longer reports the token-tracker hooks as missing**: the plugin registers them in its own `plugin.json`, so no `settings.json` entry is needed.
- **app-knowledge data moves to `{TICKETS_ROOT}/app-knowledge.md`**, beside `nav-hints.md`. The pipeline used to read and append `~/.claude/skills/app-knowledge/SKILL.md`. That was a user-level skill shadowing the plugin's `app-knowledge`, and it showed one project's knowledge in every project. ticket-verify, ticket-reproduce and ticket-appraise-exec Step 3.7 now use the project file (created on first append), and it is no longer fingerprinted as prompt material. **Upgrade:** if you had a host copy, the new hook moves it aside. Copy its text into the right project's tickets root as `app-knowledge.md`.

## 0.122.0 (2026-11-16) — verify-qa-persona: ticket-verify works as a QA engineer (opt-in)

- **`persona-select.sh --phase verify`.** Emits `qa-engineer` as the base persona. A new
  `--verify-mode browser|build-only|live-backend` picks the specializer: `qa/playwright-web`
  for browser, `qa/api-testing` for live-backend, none for build-only. With no mode the
  repo's QA signals decide, as in prescan `--with-qa`. The security auto-include is
  unchanged; the debugger and test-data overlays are never emitted for this phase. An
  unknown mode, or `--verify-mode` without `--phase verify`, exits 1. The output for the
  five existing phases is byte-identical to 0.121.0 (golden test against d980708).
- **ticket-verify Step 1g, behind `VERIFY_QA_PERSONA` (default `false`).** After the mode is
  known and before the plan, the skill reads the new `references/qa-persona.md`: it runs the
  selector, logs `META|persona-select|info|base=qa-engineer;spec=…` and reads the persona. A
  selector error or a missing persona file is a `META|persona-select|warn` and the run
  continues with no persona.
- **The persona widens the plan, not the verdict.** Step 2 may add up to three supporting
  checks per acceptance criterion (negative path, edge value, state left behind,
  regression), twelve in total, each naming its criterion. A supporting check that shows its
  criterion is not met fails that criterion. Any other finding is an observation, in a new
  `Observations` report section: it never changes the verdict, never enters the
  REMEDIATION_BRIEF and never causes a state transition. `META|qa-supporting` logs the counts.
  A guard keeps persona text from widening what Steps 6/7f allow (no tickets, no extra state
  changes, no mocked responses, no URL navigation).
- **Size.** ticket-verify's SKILL.md (an exception entry that may never grow) gains only the
  Step 1g condition and one clause each at Steps 2, 5, 6, 7c and 7f; the rest is in the
  reference, and SKILL.md is offset by tightening existing prose. The reference is
  registered in the ticket-verify prompt manifest.
- **`qa-engineer.md` `used-by`** now lists `ticket-prescan` and `ticket-verify` only (the
  selector never picked it in implement or PR review). `test-persona-injection.sh` checks
  ticket-verify as a selector call site and pins the verdict rule.
- Catalog: `VERIFY_QA_PERSONA` in `fleet-controller/features.json`.

## ticket-planner 0.51.0 (2026-11-16) — planner-persona-panel: personas and the review panel (off by default)

planner-persona-panel, both PRs in one release (first built as 0.44.0/0.45.0 on a branch; those numbers were taken on main meanwhile). ticket-auto-pipeline and fleet-controller unchanged apart from two catalog entries in `features.json`.

### Changed

- **Authoring phases read as a job function.** With `PLANNER_PHASE_PERSONAS=true`, `planner_prompt_for_phase` adds a `## Your perspective` block before the `## Constraints` heading of the Appraisal, Discovery, Architecture, Specify, Epic Generation and Ticket Generation prompts. Review, Consensus and Completed get none. A prompt function called directly is unchanged, so every prompt pin keeps its value.
- **Review panel wired.** With `PLANNER_PERSONA_PANEL=true`, the Review `pre` gate asks SKILL.md to spawn one reviewer per seat before the Review agent (`SPAWN NEXT=planner_panel_next APPLY=planner_panel_apply TIMEOUT=<ms>`; one combined `planner_review_lenses_next` line when the goldfish lens is due too). For an initiative whose panel ran, the Consensus prompt gets a `## Review panel` section: status lines, one disposition per blocker or major finding, conflicts between seats, and a `## Review Trail` section in each spec an accepted finding changed, which reaches the ticket body outside the Planner Context block.
- **Only security and the product owner can stop the plan.** A `SEC-` or `PO-` blocker that Consensus does not accept in full becomes a `panel.<ID>` row of proposal.md's `## Parameters` table, so the existing stop before Crosscheck asks a person (`specify-param:panel.<ID>`). `overrule: <reason>` continues; `uphold` sends the plan back to Consensus once (`Review|panel-uphold` lines, written by answer intake).
- **Crosscheck.** New family `planner_crosscheck_panel`: `PANEL_UNADDRESSED` (warn only) and `PANEL_STOP_SKIPPED` (blocking, released with `--accept`). Silent when no panel seat ran.
- Run telemetry counts a seat's transcript (`panel: <INIT>:<seat>`) under Review. The router and answer intake source `planner-panel.sh`.

With both flags off (the default), prompts, stdout and halt goldens are unchanged; each proposal version gets one `META|panel|skip … DISABLED` line and no `panel/` directory is written.

### Added (dormant)

- `lib/planner-personas.sh`: finds the persona files of `ticket-auto-pipeline` (`TICKET_AUTO_PLUGIN_ROOT`, then the directory beside the planner, then the installed plugin path), picks the persona of each authoring phase (Appraisal the product owner, Discovery the analyzer, Architecture the architect, Specify the developer for the stack, Epic and Ticket Generation the technical writer) and renders it as a `## Your perspective` block. When no persona directory is found it writes one `META|persona|skip|NOT_AVAILABLE` line and changes nothing.
- `lib/planner-panel.sh` and `agents/panel-review-agent.md`: a review panel of up to five seats (product owner, architect and QA engineer always; security and one developer when the proposal calls for them), one result per seat and proposal version under `panel/`, at most 6 findings with the seat's id prefix (`PO`, `ARCH`, `QA`, `SEC`, `DEV`). A missing, malformed or contaminated result is retried once and then recorded as `META|panel|fail … NOT_RUN`. `planner_review_lenses_next` / `_apply` hand out the goldfish lens and the panel as one spawn list.
- Flags `PLANNER_PHASE_PERSONAS` and `PLANNER_PERSONA_PANEL`, both default `false`. Nothing calls the new code yet: prompts, gates and halts are unchanged.

## 0.121.0 / ticket-planner 0.50.0 (2026-11-16) — seam-gate-safety G5: an evaluator that could not judge is a harness error

- **Looser quote re-check (ticket-auto-pipeline).** `dor_semantic_findings` tries a
  second, looser match before a finding's quote is unverified: the quote is split at
  every ellipsis (`…`, `...`), each piece loses enclosing quotes, punctuation and
  whitespace, every piece must occur in the normalised body in order, and the longest
  must be at least 12 characters (`DOR_SEMANTIC_LOOSE_QUOTE_MIN`), every piece at least
  4 (`DOR_SEMANTIC_LOOSE_PIECE_MIN`). Case is never folded and no word is dropped. A
  loose-verified finding is never demoted by the lineage policy (drift, round-limit,
  draft-passed): before the re-check it would have blocked as unverified, so it keeps
  blocking. A match is stored as the quote (the agent's text as
  `quote_raw`, `quote_check: "loose"`), so anchoring and a later import read text the
  body holds. Still unmatched: `verified: false`, `quote_check: "unverified-quote"`.
  A verbatim quote takes the strict path unchanged.
- **An advisory finding's bad quote is its own problem.** Every finding now records
  `code_class` — its code's class (`_dor_semantic_severity`) when it was judged, never
  the severity after a demotion. `dor_semantic_blocking_codes` (and the draft gate's
  finding lines) raise `SEMANTIC_UNVERIFIED` for an unverified finding unless its
  `code_class` is `advisory` (a finding without `code_class` counts as blocking), and
  for an unbacked gap. Affected codes: the advisory-only `TEST_DATA_GAP` and
  `INCOHERENT_CHANGE`, plus any code a host lists in `DOR_SEMANTIC_ADVISORY_CODES`. A
  blocking-code finding with an unverified quote keeps its own `SEMANTIC_<DIMENSION>`
  code and still raises `SEMANTIC_UNVERIFIED`; drift and the round limit no longer
  demote an unverified finding at all (before, a round-limit demotion removed its own
  code). Only a verified finding backs a gap. `dor/20-28` give the same codes as on
  0.120.0.
- **`ready.harness_error` (ticket-auto-pipeline).** New writer
  `set_ticket_harness_error <TID> <json|null>` (`manifest-write.sh`). It never touches
  `missing` or `status`: the field explains the codes, it never replaces them.
  `set_ticket_semantic` drops it; `set_ticket_readiness` carries it only while the
  semantic verdict is carried unstaled.
- **Refinement: harness errors do not halt the epic.** `planner_refinement_unavailable`
  still records `SEMANTIC_UNAVAILABLE` and now also `ready.harness_error` (code, reason,
  each failed attempt's reason, attempts). A verdict whose only unwaived problem is
  `SEMANTIC_UNVERIFIED` records one too. A child whose unwaived missing codes are all
  harness codes and who carries the record is *not evaluated*: it stays not ready (never
  dispatched), the gate passes (`Refinement|gate|done|<r> of <n> tickets ready, <u> not
  evaluated (harness error), …` after `META|refinement-gate|warn|…`), and the report and
  pass output list it under `## Not evaluated (harness error)`. A harness error next to
  any other missing code halts as before. More than
  `PLANNER_REFINEMENT_UNEVALUATED_MAX_SHARE` (default `0.25`, checked first in prepare)
  of the children unevaluated halts the run with
  `META|refinement-gate|fail|HARNESS_ERROR <u>/<n> unevaluated: <TIDs>`, so a mostly
  unjudged epic never ends as a clean-looking Completed. A resume re-judges every child
  with a harness error, also after Completed (`planner_refinement_after_completed_pending`);
  the `unavailable` verdict carries the body hash it failed on, so a re-scan of the same
  body keeps the record. Rejected results are kept as
  `semantic-{scan,audit}-result.rejected.txt`.
- **`FORMAT_RETRY_EXHAUSTED` is routed (G6's open seam).** The exhausted field goes into
  the failed attempt's reason: the draft's `unavailable` reason at the draft gate (the
  draft is then counted unevaluated), `ready.harness_error.reasons` at Refinement.
- **Draft gate: the unevaluated cap.** A judged draft with `SEMANTIC_UNAVAILABLE` or
  `SEMANTIC_UNVERIFIED` is unevaluated. More than `PLANNER_DRAFT_UNEVALUATED_MAX_SHARE`
  (default `0.25`, validated by `planner_draft_readiness_config_check`; an unreadable
  value counts as exceeded) halts the run before any Linear write:
  `META|draft-readiness|fail|(run) HARNESS_ERROR <n>/<m> unevaluated`, done
  `blocked <b>/<m> HARNESS_ERROR`. Fewer write `META|draft-readiness|warn|(run)
  UNEVALUATED <n>/<m> <slugs>`; the report shows the share. With two drafts one failure
  already halts (1/2 > 0.25).
- **`PLANNER_DRAFT_WARN_CODES` reads with `:-`.** Exported empty, it is the default (warn
  on the two harness codes). `PLANNER_DRAFT_WARN_CODES=none` makes them block — the old
  "set it empty" no longer does.
- **Run report, run record, stop describer, COMPLETED.md.** `planner_run_unevaluated_json`
  (`planner-run-telemetry.sh`) is written into every `planner_run` record as
  `unevaluated`, and `planner-run-report.sh` ends with `Unevaluated: drafts <n>/<m>,
  tickets <k> (<TIDs>), harness-error lines <h> — nothing unevaluated | not a clean
  run`, printed even without telemetry or when the telemetry cannot be read. A draft
  run passed by an operator accept reads `accepted (last measured n/m)` and is never
  clean; a count it cannot read is `unknown` and not clean. The stop describer prints
  `UNEVALUATED=<n>` / `UNEVALUATED_TICKETS=<TIDs>` after `REASON=COMPLETED` when tickets
  were left unevaluated, and reports the two harness halts as `DRAFT_HARNESS_ERROR`
  and `REFINEMENT_HARNESS_ERROR`. COMPLETED.md lists unevaluated tickets under
  Warnings.
- **Compatibility.** The planner refuses a `manifest-write.sh` without
  `set_ticket_harness_error` (ticket-auto-pipeline < 0.121.0). Older code ignores
  `ready.harness_error`.

## 0.120.0 / ticket-planner 0.49.0 (2026-11-16) — seam-gate-safety G6: DoR evaluator format retry (re-serialise only)

- **A format slip is no longer a failed evaluation.** When a DoR semantic scan or audit
  block fails to parse because of a leading bullet before a KEY, a wrapped value, an
  enum in the wrong case (`Clear`, `Yes`) or a code in the wrong case,
  `dor_semantic_format_step` (`lib/dor-semantic-parse.sh`) sends the block back to the
  agent once per attempt: the original block verbatim, an error record
  (`<result>.last-failure.json`: `{code: FORMAT_ERROR, field, expected, got, example}`,
  expected/example taken from the block contract the evaluator prompt prints) and one
  instruction, "Re-serialise this block in the required format. Do not add, remove or
  change any finding, code, quote or verdict." The agent never sees the ticket body.
- **Bash proves nothing was judged again.** Before the retry is used, bash reads both
  blocks the same tolerant way and compares every value (whitespace collapsed, codes and
  enums case-folded): schema, paraphrase, every gap verdict and reason, each finding's
  code, quote, quote_b and detail, every audit and MISSED entry, `SCORE_PLAUSIBLE` and
  `SCORE_REASON`. Anything added, changed or missing from the original rejects the retry,
  so a content defect behind a format slip stays a defect. A dropped finding is put back
  from the original (marked `restored: true` through a bash-written sidecar bound to the
  file's sha, never a key in the block; its quote still checked against the body) or,
  when it cannot be rebuilt, rejects the retry. Both blocks must be the only block of
  their kind, with no marker-shaped line inside; an original replaced while its retry is
  out is moved aside and never judged.
  A block that parsed is never retried; a missing, duplicated or out-of-set value, another
  `SCHEMA_VERSION`, a missing closing marker or an unaudited hard code is content and is
  not retried either.
- **Budget and exhaustion.** `DOR_SEMANTIC_FORMAT_RETRIES` (default 1, 0–5) per attempt,
  outside the attempt count, revise rounds and `DEMOTE_CEILING`; the same `(field, got)`
  twice stops early. Exhausted, the caller writes
  `META|harness-error|fail|<ticket> FORMAT_RETRY_EXHAUSTED <field>`, then the attempt
  fails exactly as before (one more attempt, then `SEMANTIC_UNAVAILABLE`/`unavailable`).
  Routing that line to a harness-error verdict is slice 3 (D4), not built yet.
- **Planner.** The draft readiness gate and Refinement run the step before parsing and
  spawn the retry through the shared spawn list as kind `format` (`format: <id>` in run
  telemetry). A format spawn that writes nothing is the retry's own failure, not a failed
  attempt. The format files travel with `PLANNER_DRAFT_RESULT_FILES`; the gate start and
  Refinement prepare refuse a bad `DOR_SEMANTIC_FORMAT_RETRIES`; the planner refuses a
  `dor-semantic-parse.sh` without `dor_semantic_format_step` (ticket-auto-pipeline
  < 0.120.0).
- **Corpus ratchet.** With a stub agent that writes the unmutated block back, every
  `bullets`/`casing`/`wrap` case of the rehearsal corpus now reaches `ok` with the same
  codes: harmless flips 285 → 0, and all 6 `known.tsv` rows are removed. Every harmful
  case still ends `PARSE_INVALID`. The ratchet self-test now plants its own failing case.
- **Gate change (runbook §2).** `dor/20-28` give the same codes as on main. A separate
  reviewer checked the retry and guard for fail-open paths and reproduced seven; all are
  fixed with must-fail tests (an shfmt-mangled `--spawned` lookup that let an empty retry
  loop, the two readers seeing different blocks, content invented behind a slip, values
  past the code/anchor not compared, an original overwritten mid-retry, a forgeable
  restored key, the wrong duplicate restored). This resets the dispatch rehearsal clean
  counter.
- Tests: `test-dor-semantic-format-retry.sh` (ticket-auto),
  `test-planner-semantic-format-retry.sh` (planner, both callers through the spawn list).

## ticket-planner 0.48.0 (2026-11-16) — seam-gate-safety G4: demotion registry (mechanism only) and the F58 guard fix

- **Revise guard fix (rehearsal F58).** `ASSUMPTION_INVALID` in the draft readiness
  revise loop (`_pdrv_assumption_check`) counted only the Scope assumption rows a round
  added, so an `ASSUMED` line that quoted a row an earlier round had added was always
  reverted ("1 ASSUMED line(s) for 0 new Scope assumption row(s)"). Such a line is now
  accepted when its text matches a `- Assumption:` row that is in Scope before and after
  the round and no new row repeats it. It claims no new row; every other rule still
  applies to it (a new or extended criterion per ASSUMED line, a finding of the round,
  never a security finding, the per-round cap of 3 ASSUMED lines). Each existing row
  answers at most one finding per round. Rows and ASSUMED text now go through the same
  normaliser, so a curly-quoted row matches a straight-quoted line. Fixture: rehearsal iteration 08, users-api, round 2
  (scrubbed), `lib/tests/fixtures/draft-revise/f58-assumption-reuse/`. The ledger row is
  now `fixed=yes`, `live=no`, and the code left the G4 candidate list.
- **`ticket-planner/gates/gate-demotions.tsv`**: the registry of demoted gate codes
  (`code, gate, scope, ledger_rows, fixture, sunset, reviewer`). It has no rows: no code
  in the ledger meets the 2-live-false-in-10 threshold, so nothing is demoted. No gate
  reads the file. `test-planner-gate-ledger.sh` validates any row: a listed ledger fire
  of that gate and code that is false with `live=yes`, an existing fixture inside the
  repository, a two-digit sunset later than the ledger's highest iteration, a reviewer,
  a `code` or `variant:<NAME>` scope (whole-code needs 2 live false fires in 10), and a
  code not on the protected list (`DEPENDENCY_CYCLE`, `NEEDS_HUMAN_DECISION`, the DoR
  presence codes). Planted rows in a temp copy prove each rule fails.
- Unchanged: `EDGE_CASE_GAP` and Refinement `MISSING_CORE_AC` (1 live false fire each,
  below the threshold); the speculative `INTENT_AC_MISMATCH` warn is deferred until the
  evidence reaches it. `ticket-auto-pipeline/lib/tests/fixtures/dor/20-28` fail with the
  same codes as before.

## ticket-planner 0.47.1 (2026-11-15) — seam-gate-safety G3: gate ledger seed (data only)

- **`ticket-planner/gates/gate-ledger.tsv`** records every gate fire seen in dispatch
  rehearsal iterations 01–10 (and the 05b rerun): 117 rows, 246 fires. Each row names the
  gate, round, code, class, outcome, spec slug, count, a label (`true`, `false`,
  `debatable`), the cause, whether that cause is fixed and — for a false fire — whether
  it is still live on main, the finding id and a `<file>:<line>` pointer into the
  rehearsal record. It applies deep-dive D's corrections (RESOLUTION_NOT_PROPAGATED, F25,
  is false; UNSTATED_DEPENDENCY, F43, is debatable). Fire counts: 52 true, 172 false,
  22 debatable (20 of them had no label recorded at run time). A separate reviewer agent
  checked the labels against the run records.
- **`ticket-planner/gates/gate-ledger-summary.sh`** is a read-only count by label, cause
  and code, plus the codes G4 may consider for demotion: a false fire whose cause is
  still live and a class today that is not warn (read from the planner libs; it fails
  closed when it cannot read them). Today: Refinement `MISSING_CORE_AC` (1 live false,
  8 true), draft `EDGE_CASE_GAP` (1 live false, 15 true), draft `INTENT_AC_MISMATCH`
  (1 live false, F62) and the revise guard `ASSUMPTION_INVALID` (1 live false, F58).
  Nothing is demoted.
- **No gate changes.** Nothing reads the ledger to decide anything.
- Test: `test-planner-gate-ledger.sh` (shape, label consistency, D's corrections, fixed
  checker bugs never live, pinned candidate list, fail-closed summary; pointer resolution
  when `GATE_LEDGER_EVIDENCE_DIR` names the local rehearsal folder).
  `test-corpus-privacy.sh` now also scans every plugin's `gates/` directory.

## ticket-planner 0.47.0 (2026-11-15) — seam-bash-derives slice 5: corpus scrub, privacy gate, doctor guard

- **`scripts/corpus-scrub.sh <src> <dst>`** copies real planner output into a corpus tree
  with one deterministic token map, applied to file contents and file names alike:
  initiative ids, UUIDs and commit shas get a fake derived from a hash of the value (the
  same value always gets the same fake), e-mails outside `conduit.test` and
  `example.{com,org,net}` become `redacted@example.com`, token-shaped strings become
  `REDACTED-TOKEN`, and `linear.app` URLs and home paths are rewritten. Private tokens
  (names, the sandbox repository and owner, tracker keys, local path prefixes, which become
  `~/work/`) are never committed: both the scrub and the privacy test read them from a
  local names file (`$CORPUS_PRIVATE_NAMES_FILE`, default
  `~/.config/claude-plugins/corpus-private-names`); without it only the generic rules
  apply. It refuses binary files, symlinks and a non-empty destination. **`scripts/corpus-rehash.sh <dir>`** then recomputes what the
  rewrite invalidated: `BODY_HASH` (and a spawn request's `body_hash`) with ticket-auto's
  `_dor_body_hash` over the scrubbed `body.md`, and `revise.r<N>.sha` over the scrubbed
  revise file. A result with no `body.md` beside it keeps its hash. Test:
  `scripts/tests/test-corpus-scrub.sh`.
- **`test-corpus-privacy.sh`** is its own CI test. It scans every `*/lib/tests/corpus/`
  directory, contents and file names, for tracker ids and URLs, real initiative ids, home
  paths and home-relative paths outside `~/work/`, token-shaped strings, e-mails outside
  the allowlist and every token in the local names file, then plants one leak of each kind
  (private names from a synthetic names file) in a copy and checks each is reported.
- **`/ticket-planner doctor` refuses a `REPOS_ROOT` that holds a corpus (F46 class).** A
  `corpus/MANIFEST.tsv` (or the local unscrubbed `corpus-raw/MANIFEST.tsv`) within 10
  levels of `REPOS_ROOT` is an `error` row and counts as an issue: phase agents would read
  past findings and verdicts. **For operators:** a `REPOS_ROOT` that contains this
  checkout now fails doctor; point it at the sandbox repositories only.
- **Runbook:** every rehearsal halt becomes a scrubbed corpus case, committed red, before
  its fix (`docs/runbooks/dispatch-rehearsal.md` § 3).
- **Rehearsal corpus, iterations 01–10 (slice 5b).** `scripts/corpus-harvest.sh` picks,
  from the rehearsal folder, only what a replay reads: every state log, each spec set at
  Crosscheck cut to slug, Title and the synth marker, and all 102 draft-readiness
  scan/audit blocks with their `dor-result.json` (tainted run, prompts, grill work,
  telemetry, ticket and draft bodies, Crosscheck output and before-fix copies left out).
  Scrubbed, it adds 18 snapshots (11 runs, 7 draft gates; about 326 KB with the labels) to
  `ticket-planner/lib/tests/corpus/`;
  `MANIFEST.tsv` gains `read_against` and `contracts` columns. The unscrubbed copy stays
  local, outside the repository.
- **`test-planner-corpus-replay.sh`** replays them through the real readers:
  `planner_position_derive` + `planner_crosscheck_findings_summary` (11 logs),
  `planner_specify_result_ensure` + `planner_crosscheck_carve_scope` (10 spec sets) and
  `parse_dor_semantic` (102 blocks). Each base verdict must equal its `labels.tsv`
  `expected`. Harmless operators (CRLF, trailing spaces, casing, bullets, wrapping,
  number words) must keep the verdict, and harmful ones must carry the blocking code:
  20 `CARVE_SCOPE_LOST`, 50 `CHECK_ERRORED` and 570 `PARSE_INVALID` fixtures. Cases
  today's code gets wrong are listed in `corpus/known.tsv`: every scan and audit
  flips to invalid under a bullet, a capitalised enum or a wrapped line (285 cases).
  The list may only shrink: a known case that starts passing fails the test until its
  row is removed.

## grill-me 0.7.0 (2026-11-15) — seam-bash-derives slice 4: the seal reads result.json

- **The agent passes no seal value (seam audit, grill row G4).** `grill_seal_generate` took
  readiness, recommendation, round and profile as arguments the agent copied from
  `grill_score`'s stdout, so a stale round's numbers, a typo, or `ready` after a
  `seal-with-gaps` downgrade sealed as VALID. It is now `grill_seal_generate <doc> <work_dir>`
  and reads all four from `<work_dir>/result.json`; Generated is stamped in bash. A missing,
  unparseable or out-of-contract `result.json` (profile id, integer readiness 0–100, known
  recommendation, round ≥ 1), or an `assessment.json` at a different round (re-assessed, not
  re-scored), refuses with the document untouched. The old six-argument call is refused too.
- **One entry lib (rehearsal F68).** SKILL.md told the agent to source only
  `lib/grill-hold.sh`, which defines none of the profile, input, score, render or seal
  functions: a headless agent hit `grill_profile_load: command not found` and sourced every
  lib itself. New `lib/grill.sh` sources the six libs from its own directory; SKILL.md
  sources it in Step W. `test-grill-skill-sources.sh` sources exactly SKILL.md's documented
  line in a clean shell and checks every `grill_*` name SKILL.md mentions is defined.
- **Wording.** The seal is called tamper-evident, not "cryptographically sealed", in the
  skill, manifests, READMEs and CLAUDE.md files: the hash is unkeyed SHA-256.
- The verifier is unchanged: a seal written by 0.6.0 (`lib/tests/fixtures/sealed-intent-v0.6.0.md`)
  verifies VALID. ticket-planner's intent-gate test seals through the new call.

## 0.119.0 / ticket-planner 0.46.0 (2026-11-15) — seam-bash-derives slice 3: TICKET and BODY_HASH stamped by bash

- **The DoR semantic evaluator copies no identity field (seam audit, draft gate row 7).**
  The scan and audit prompts asked the agent to copy `TICKET` and a 64-hex `BODY_HASH`
  into its block, and a one-character slip threw away a whole valid evaluation (a
  failed attempt; two make the draft or ticket `SEMANTIC_UNAVAILABLE`).
  `dor_semantic_prompt` now writes a spawn request beside each result file
  (`dor_semantic_request_path`: `scan-result.txt` → `scan-result.request.json`,
  `{version, kind, ticket, body_hash, attempt, result_file}`), takes `--attempt N`, and
  no longer shows the hash or asks for either line.
- **The request is the binding.** `dor_semantic_findings` / `dor_semantic_apply` take
  the two request paths as optional trailing arguments. A request for another ticket,
  or a body that no longer hashes to the request's `body_hash` (edited since the spawn),
  is rejected as before. An echoed `TICKET`/`BODY_HASH` that disagrees with the request
  is a stderr warning and ignored: the agent only copied it, so a mismatch says nothing
  about which body it read. A missing or unreadable request warns and falls back to the
  echoed values (checked strictly, as before); no request and no echo is rejected.
- **Parser.** `TICKET` and `BODY_HASH` are optional (an echo still parses for one
  release). No other contract change: codes, severities and quote verification are
  untouched, and the evaluator string stays `dor-semantic-v4`.
- **Callers (ticket-planner 0.46.0).** The draft readiness gate passes `--attempt` from
  its `attempts` file and `_pdl_evaluate` passes both requests; the request files are in
  `PLANNER_DRAFT_RESULT_FILES`, so a body change clears them and a revert restores them
  with their results. Refinement passes `--attempt` (`semantic-attempts` + 1) and both
  requests to apply, and clears them with the result files in `prepare`.
  **For operators:** ticket-planner 0.46.0 needs ticket-auto-pipeline 0.119.0 or later;
  with an older `dor-semantic.sh` Refinement and the draft gate stop with
  `dor-semantic.sh is too old`. A result already on disk from an older prompt (no
  request) is judged on its echo with a warning.
- **Tests.** `test-dor-semantic-request.sh` (new, 38 cases) over real-shaped fixtures
  `fixtures/dor/semantic/30-slip-*` (one-character hash slip) and `30-noticket-*` (no
  `TICKET`); the draft gate harness stubs now write no echo (`DOR_ECHO=slip` scenario
  7b in `test-planner-draft-readiness-gate-recover.sh`); Refinement's #497 block covers
  the request, the slip, the attempt and a body edited after the spawn.

## 0.118.0 (2026-11-15) — seam audit Track 0: ticket-auto fails closed on unreadable model text

- **Auto-merge identity (0.1).** `auto-merge.sh` merges only when the `checkout-pr`
  message is exactly a PR number (`#12` tolerated), the ticket branch is recorded
  (`META|branch-context` `ticket=`), and the PR's head ref is readable, not the
  integration branch and equal to that ticket branch. New skip codes
  `PR_NUMBER_INVALID`, `TICKET_BRANCH_UNRECORDED`, `PR_HEAD_MISMATCH`; the head ref is
  now read on every merge, not only with an integration branch.
- **Outcome prose only withholds (0.1).** Without the dedicated
  `IMPLEMENT|implement-outcome` line, `outcome-label-check.sh` recovers the worst of
  Hard/Rough from the implement agent's prose and never Smooth, so a self-grade cannot
  unlock auto-merge.
- **VERIFY / PR-REVIEW route on the parsed PHASE_RESULT (0.2).** New
  `lib/phase-route.sh`. `router-step.sh post-spawn` writes a `META|phase-route-anchor`
  after the agent returns and prints `ROUTE_RESULT`/`ROUTE_VERDICT`/`ROUTE_SOURCE` from
  the parser's first record after it; an agent-written record never counts. Missing or
  invalid → VERIFY FAIL, PR-REVIEW BLOCK; an optimistic claim-delta on fresh evidence →
  FAIL. `spawn_agent_post` enforces the route on every VERIFY/PR-REVIEW verdict terminal
  (downgrade only, `META|route-override|warn|`), and `auto-merge.sh` re-runs it and needs
  OK from a parsed record (`PR_REVIEW_NOT_OK`). The PR-REVIEW no-diff exemption needs an
  absent block, a commit-push skip in the current implement attempt and no recorded PR.
- **Entry gate (0.3).** ticket-critique now has `critique-status.sh` write
  `critique-result.txt`; the gate combines it strictly with notes.md (stricter status,
  lower score, higher BLOCKER count; TICKET must match), reads notes.md
  case-insensitively, and gate-stops `CRITIQUE_STATUS_MISSING` on an unreadable status.
  A missing complexity or artifact type gate-stops `COMPLEXITY_MISSING` /
  `ARTIFACT_TYPE_MISSING` instead of defaulting to `simple`. The Verification Plan
  table vouches for a prerequisite only when every verifiable row fills that column.
  A policy auto-approve holds on any open `[needs-human]` question.

## fleet-controller 0.54.0 (2026-11-15) — fail closed where fleet code read model-written text (seam audit Track 0)

- **Auto-merge checks the PR before merging (Track 0.1).** `orchestration.run_auto_merge`
  took the PR number from the agent-written `PR-REVIEW|checkout-pr|done|` line and merged
  it. It now refuses unless the number is a bare number and the PR's live `headRefName`
  equals the ticket's recorded branch (`ticket=` in the last `META|branch-context`). Each
  refusal skips the merge and logs `META|pr-auto-merge|skip|<CODE>`: `PR_NUMBER_INVALID`,
  `PR_BRANCH_UNRECORDED`, `PR_HEAD_UNREADABLE`, `PR_HEAD_MISMATCH`. The head is now read for
  every PR, not only under an epic integration branch. fleetd does not run STEP_4_6's
  `post_dispatch` yet, so this hardens a path before it goes live.
- **`detect_planner_feedback` finds collected feedback (Track 0.4).** It grepped for
  `"source_tid":"<tid>"`, but `fleet-feedback.sh` writes its files through `jq .`
  (`"source_tid": "<tid>"`), so the grep never matched and every planned ticket with
  feedback showed `planner-feedback(S1)` until it finished. It now reads `.tickets[].source_tid`
  with jq; an unparseable file still counts as not collected.
- **Phase dispatch fails closed on a missing verdict (Track 0.5).** `classify_phase` returned
  `done` for a loop-bearing phase (IMPLEMENT, VERIFY, PR-REVIEW) that exited 0 with no
  usable `META|phase-result`, so a VERIFY agent that forgot its block passed. It now
  returns `fail`. Rung 5 is reachable: `classify_phase` applies its `overrides`, and the
  supervisor passes `phase_dispatch.verifier_overrides` (VERIFY `META|claim-delta`
  `direction: optimistic`, IMPLEMENT `RETURN_INCOMPLETE`). Only `router-step.sh post-spawn`
  writes these records, so fleetd refuses to start with `FLEET_PHASE_DISPATCH_ENABLE=true`
  and `FLEET_ROUTER_STEP_SHELL` off (`FLEETD_PHASE_DISPATCH_NEEDS_ROUTER_STEP`). Both flags
  default off, so nothing changes on a host that has not opted in.

## ticket-planner 0.45.0 (2026-11-15) — seam-bash-derives slice 2: Consensus, cited artifacts and COMPLETED.md from bash

- **Consensus dispositions are counted by bash (F70).** Iteration 10's Consensus logged
  "11 accepted, 0 rejected, 2 deferred"; its own headings said 12/0/1. After Consensus,
  the router's `post` gate (and `pre` before Crosscheck) reads the
  `### <id> — <severity> — <title> — <disposition>` headings under
  `## Findings Addressed` into `artifacts/phase-results/consensus.json` (counts plus each
  finding's id and disposition). Fail closed: when the headings cannot be read (no
  section, no id heading, a disposition outside accepted/rejected/deferred such as
  "partly accepted") there is no file and one WARNING line. Nothing blocks on the file
  yet. The Consensus prompt now names the heading shape.
- **Bash writes the `CITED_ARTIFACT:` questions (audit row 19).** The Consensus agent was
  asked to copy them verbatim; a paraphrase or a dropped line blocked Crosscheck with
  `CITED_ARTIFACT_UNRAISED`. `planner_cited_questions_sync` now rewrites any line that
  names a NOT FOUND artifact to the canonical text, keeping its `Answer:`, and appends a
  missing one at the end of `## Open Questions`. It runs after Consensus and again before
  each Crosscheck, writes only on a change, and keeps CRLF. The copy instruction is gone
  from the prompt.
- **COMPLETED.md reads the intent files.** The epic id comes from
  `.intents/epic-<INIT>.json` and the ticket ids and count from every created
  `.intents/ticket-*.json` plus the epic manifest, never from the `EPIC_ID=` or
  `META|ticketgen` messages, which are now free text. The "Tickets Created" line is
  `<n> tickets` (the created/skipped/failed split came from a message); a spec with no
  created ticket is a Warnings line. **For operators:** an initiative with no created
  epic intent file can no longer render COMPLETED.md (rc 1, as before for a missing
  `EPIC_ID`).
- **Status-line lint covers every prompt line.** `test-planner-corpus.sh` now checks all
  `planner_state_write` lines in the prompts for count placeholders and keeps the list
  of prompt-written lines a script still reads: `EpicGen|create|done` `EPIC_ID=`,
  `META|adr-gate|fail` (change `seam-fail-closed`) and `META|discovery|repo-ref`.
- **Corpus.** Iteration 10's consensus.md headings and a new iteration 02 snapshot
  (`s02-cited`, two NOT FOUND cited artifacts) with replay cases.

## ticket-planner 0.44.0 (2026-11-15) — seam-bash-derives slice 1: bash derives, the model judges

- **Carve scope compares the specs bash recorded, not a count the agent typed (F67).**
  Iteration 10 halted at Crosscheck with `CARVE_SCOPE_LOST` "Specify declared 7
  tickets, 8 spec files exist" on a clean plan: the check read the number from
  Specify's `synthesize|start` line, which the prompt had the agent write before any
  spec existed. When that message held no number, the check passed without checking.
  Now, when Specify finishes, bash lists `artifacts/specs/*.md` (minus `INDEX.md` and
  synth TD specs) into the new `artifacts/phase-results/specify.json`
  (`lib/planner-phase-results.sh`). `planner_crosscheck_carve_scope` diffs those slugs
  against the specs on disk and names any that were lost or added.
- **Fail closed: `CHECK_ERRORED`.** A missing or unreadable `specify.json` is a new
  blocking finding, `CHECK_ERRORED carve_scope: …`, never a pass. **An initiative whose
  Specify ran under an older release halts once at Crosscheck** with it: audit the
  scope, then `resume <ID> --accept CHECK_ERRORED:"<reason>"`, or re-run Specify.
- **Post-agent gate.** SKILL.md step 4a now calls `planner_dispatch_gate post`, which
  records Specify's spec list and then runs the ADR gate as before; `pre` repeats the
  record before Review, so a router that died in between still writes it.
- **A dropped duplicate `done` is visible (F70).** Consensus's corrected second `done`
  line was dropped as a duplicate with rc 0, so the log kept the wrong counts.
  `planner_state_write` now returns 3 and says on stderr that the line was not written
  and how to record a new run. Every caller was audited; `META|ownership-edges|done`,
  which a resumed Crosscheck used to lose, is now a repeatable record.
- **Status lines carry no counts.** The Discovery, Specify, Review and Consensus prompts'
  state-log lines are fixed text; no script reads a value out of an agent's message.
- **Corpus.** `ticket-planner/lib/tests/corpus/` starts with a scrubbed iteration 10
  snapshot (`MANIFEST.tsv`, `labels.tsv`) and `test-planner-corpus.sh` replays it
  through the real readers, with a privacy grep. Openspec change `seam-bash-derives`
  plans the next slices.

## ticket-planner 0.43.7 (2026-11-15) — replan reads real dependency edges

- **`planner_replan_validate_deps` now sees the dependencies specs actually write.**
  It parsed `blocked-by:{X}` (braces), but Specify writes `blocked-by:<slug>` on the
  `## Labels` line — no braces, optionally backticked, space- or comma-separated. The
  sed matched nothing, so the whole Labels line became one "target", the graph was
  nonsense and the post-replan cycle check could never fire. It also sourced its cycle
  checker relative to the caller's working directory. The new
  `planner_replan_deps_json <id>` reads the graph through `planner_ticketgen_deps_json`,
  the reader TicketGen orders by and Crosscheck's `DEPENDENCY_CYCLE` uses, so replan
  now gets sibling-prefix resolution, external tracker ids and both sidecars'
  (test-data synthesis, ownership) edges too. Libraries resolve from the lib's own
  directory. `planner_replan_validate_deps` has no caller yet, so nothing else changes.

## ticket-planner 0.43.6 (2026-11-15) — dispatch-rehearsal iteration 09 finding

- **Draft gate: an `INTENT_AC_MISMATCH` on one criterion gets a revise round (F62).**
  Iteration 09 halted `DRAFT_NOT_READY` 1/7 on a round-0 `INTENT_AC_MISMATCH` against
  a criterion counting every `img` element on the home page; the evaluator's point was
  that the count should be scoped to the new title. `INTENT_AC_MISMATCH` is a structural
  code, and structural codes skipped the revise loop, so a one-qualifier fix halted the
  run. `planner_draft_revise_classify` now treats a code in the new constant
  `PLANNER_DRAFT_REVISABLE_AC_CODES` (`INTENT_AC_MISMATCH`) as revisable when the
  finding's unit is a single acceptance criterion; on any other unit it is structural as
  before. The revise prompt for such a round adds one rule: a rebuttal does not clear it,
  so narrow the criterion or add one that tests the intended outcome. Every other revise
  prompt is byte-identical. Demotion is unchanged: the code is still structural there, so
  one that is rebutted or left unfixed is never demoted and still halts. ticket-auto-pipeline's structural
  list, and Refinement, are untouched.

## ticket-planner 0.43.5 (2026-11-15) — dispatch-rehearsal iteration 07 finding

- **New warn-level Crosscheck check `CODE_SPAN_EDGE_SPACE` (F53).** A slug test
  in a spec used the title `` `  Hello,  World!! ` ``. CommonMark drops one space
  from each end of an inline code span that starts and ends with a space, so
  readers, and Linear when it stores the ticket, saw `` ` Hello,  World!!` ``. The
  trailing-space case of the test was lost, and the draft-to-Linear body
  comparison marked the ticket changed and forced a fresh semantic scan.
  `lib/planner-crosscheck-codespan.sh` reports every such span (outside fences;
  INDEX.md and synth-marked test-data specs skipped) with the value readers
  actually see, and asks for a quoted value instead. Specify's Part 4 self-lint
  runs it too, so the agent fixes its own specs before Review. Warn only; no
  existing finding or halt changes. The body normaliser deliberately does not
  learn this markdown rule, since that would hide the change in meaning.

## ticket-planner 0.43.4 (2026-11-14) — dispatch-rehearsal iteration 07 finding

- **Ownership edges: an `append` writer no longer blocks every reader (F52).**
  Crosscheck derived a `blocked-by` edge from each `spec` read to every spec with a
  matching data write, appenders included. A read API that only reads seeded rows
  was blocked on the create API that appends articles, which closed a
  `DEPENDENCY_CYCLE` with the plan's own read → create edge and halted Crosscheck.
  A read now waits for the spec that `create`s the key; an `append` writer
  gives an edge only when no spec creates it (an `update`-only writer does not
  hide it). The Specify/Consensus
  rules text says to put an appending spec in `## Labels` when a criterion needs
  its rows.

## 0.117.3 (2026-11-14) — dispatch-rehearsal iteration 06 findings (ticket-planner 0.43.3)

- **dor-semantic parser: an over-long scan PARAPHRASE is cut, not rejected (F49).**
  A paraphrase over 400 characters used to invalidate the whole scan block; two such
  scans made a draft `SEMANTIC_UNAVAILABLE`, which no revision can clear. The parser
  now cuts it to 400 characters ending in `...`, warns on stderr, and keeps the
  findings and gaps.
- **Draft-readiness gate keeps the reason for a failed attempt (F50).** The gate's
  `fail|<slug> SEMANTIC_UNAVAILABLE` line now carries the parser's error (or "no scan
  result written"), the reason is kept in `last-failure`, and the rejected result
  files are moved to `*-result.rejected.txt` instead of deleted. Refinement no longer
  discards the parser's stderr.
- **dor-check: chore and security tickets need no Navigation Path (F51).** Their
  templates carry no such section and `planned-ticket-body-check.sh` asks only feature
  and improvement for one, but `NAV_PATH_MISSING` fired on every type whose Scope
  listed an FE layer. It is now `inapplicable` for chore and security.
- **Gates that blocked good plans now warn (rehearsal block audit, iterations 01–06).** Of
  13 halts, 3 came from real plan defects; none since iteration 04 did.
  - Crosscheck's strong `TEST_DATA_IMPLIED` match is reported as `TEST_DATA_IMPLIED_WEAK`
    (warn, with the TESTDATA_CONFIRM line to answer) unless `PLANNER_TESTDATA_IMPLIED_BLOCKS=true`.
    5 blocks, no real data gap among them. Verification Notes, synthesis and Refinement's
    strict test-data checks are unchanged.
  - The draft gate warns instead of blocking on `SEMANTIC_UNAVAILABLE` and
    `SEMANTIC_UNVERIFIED` (`PLANNER_DRAFT_WARN_CODES`; empty restores blocking). The
    report lists such drafts as not judged; Refinement judges them after create. A draft
    the loop never judged still blocks.
- **State log repair keeps `accepted`, `info`, `step` and `warn` lines.** Its status list
  held only start/done/fail/skip, so a repair dropped an operator's accept and the draft
  gate's warnings.
- **Crosscheck test-data tripwire: a search of a named file is document text (F48).**
  "A search of `README.md` for `calculator` returns 0 matches" no longer reads the
  searched literal as a record, and a count of matches, hits or occurrences is no
  longer a weak test-data signal.

## 0.117.2 (2026-11-13) — dispatch-rehearsal iteration 05 findings (ticket-planner 0.43.2)

Six findings from the fifth dispatch-rehearsal run and its same-intent rerun.

- **Scan prompt names each gap's codes (F47).** A scan marked `GAP_REQUIREMENT_COMPLETENESS: finding`
  and backed it with a `TEST_DATA_GAP` finding. The evidence check accepts only that gap's own codes,
  so the spec got `SEMANTIC_UNVERIFIED`, which no revision can clear, and the initiative halted. The
  prompt now lists the codes per gap (`_dor_semantic_gap_rule`, built from `DOR_SEMANTIC_CODES`). The
  check itself is unchanged and the evaluator stays `dor-semantic-v4`.
- **ticket-planner 0.43.2.** Synthesized test-data specs get the foreign-key criterion only for
  record-shaped data (F42). "The file does not contain `<literal>`" is a statement about a document,
  not implied test data (F39). Specify and Consensus list every sibling a spec builds on as a direct
  blocker (F43), cite a file a sibling creates as `Name (new in <slug>):path`, and Consensus re-runs
  the citation linter after its spec edits (F38).
- **Rehearsal runbook (F46).** The rehearsal folder lives outside `REPOS_ROOT`. Under it, a planner
  agent read the earlier findings and shaped its specs to them. The runbook also says how to rerun
  the same intent when the run halted before `--create`.

## grill-me 0.6.0 (2026-11-13) — starting state, defaults and failure behaviour in the product-idea profile

Profile `product-idea` 1.2.0, no weight or critical-set change. A dispatch-rehearsal intent claimed an
"existing scaffold/test runner" in a repository that held only a README and CLAUDE.md, and the planner
built on it.

- The Assumptions dimension is now "Assumptions & Defaults". A new probe asks what already exists in
  the repository the work builds on, accepts only what the brief states, and forbids inferring code
  the brief does not name.
- A second probe has the assessor record defaults an answer chose as `Default: ...` and any codebase
  claim the brief does not state as `Unverified: ...`, never as a fact. They still render under
  `## Assumptions (require validation)`, which the planner's Appraisal already treats as unknowns.
- Edge Cases asks what the user sees when an operation fails, and what state is left behind.
- The dispatch-rehearsal runbook now says to set `GRILL_WORK_DIR` before the grill-me step.

## 0.117.1 (2026-11-13) — state-root-doctor skips test fixtures, plugin copies and worktrees

`state-root-doctor.sh` scans all of `REPOS_ROOT`. When that folder also holds checkouts with test
fixtures, a dotfiles copy of `~/.claude/plugins`, or pipeline worktrees, their sample outboxes and
pipeline logs were listed as extra `STATE_DIR:` or `STRAY:` lines, and the doctor exited 1 on a
clean host. It now skips any directory named `fixtures`, any `*/.claude/plugins` tree and
`$REPOS_ROOT/.ticket-auto/worktrees`, and prints one `SKIPPED:` line naming them. `--all` scans
them again. Nothing else changes: the anchor, the resolver and the mismatch checks (which already
compare real paths, so a symlinked `REPOS_ROOT` is fine) are as in 0.117.0.

## fleet-controller 0.53.0 (2026-11-12) — fleetd resolves, exports and checks the anchored log dir (state-root-anchor, PR B)

Review finding ARCH-5, second half. Needs ticket-auto-pipeline 0.117.0 (`lib/log-dir.sh`).

### Before you upgrade

- **A host whose fleetd log dir differs from the router's now fails fleetd's boot gate.** fleetd's own log dir is `FLEET_PIPELINE_LOG_DIR`, else its state dir (`--state-dir`, `FLEET_STATE_DIR`, else `FLEETD_WORKSPACE`). If `$REPOS_ROOT/.ticket-auto/log-dir` names another dir, `fleet-env-check.sh` reports `LOG_DIR_ANCHOR|fail|… FAIL log-dir-anchor-mismatch` and fleetd refuses to start. Such a host was already writing two state roots.
- Check first, read-only: run `ticket-auto-pipeline/skills/ticket-flow/state-root-doctor.sh --repos-root <REPOS_ROOT>`, then `fleet-controller/lib/fleet-env-check.sh <workspace> --log-dir <fleetd's log dir>` and look at the `LOG_DIR_ANCHOR` row. `ok` or `info` is safe to upgrade.
- To fix a mismatch: stop the fleet, move the dir or start fleetd with the anchored dir as its state dir (or rewrite the one-line anchor by hand), then start the fleet.

### Changed

- New `fleetd/log_dir.py`: `resolve_log_dir(fallback=None)` resolves like bash's `ticket_log_dir` (absolute `FLEET_PIPELINE_LOG_DIR`, then the anchor), and `write_anchor` writes once like `ticket_log_dir_anchor_write`. `fleetd/tests/test_log_dir.py` reads bash's shared case table.
- Every worker gets an absolute `FLEET_PIPELINE_LOG_DIR`: the resolved dir, else today's value (`FLEET_PIPELINE_LOG_DIR` or the state dir). Script subprocesses, the gate-hold outbox reader and the pusher, otel and observer use the same resolver instead of `./logs`.
- At boot, after the lock, fleetd writes its own log dir as the anchor when none exists. REPOS_ROOT comes from fleetd's environment; when it is unset, fleetd logs a line and writes nothing.
- `fleet-env-check.sh` has a `LOG_DIR_ANCHOR` row and a `--log-dir PATH` option; fleetd passes its own dir as `FLEET_ENV_CHECK_LOG_DIR`.
- The fleet bash readers (`fleet-detect`, `fleet-dashboard`, `fleet-monitor`, `fleet-dispatch`, `fleet-intervene`, `fleet-feedback`, `fleet-registry`, `fleet-store`) default through the new `lib/fleet-log-dir.sh` (`fleet_log_dir_or`), with their old default as the fallback, so a host with no anchor reads the same dir as before.
- `router_step.project_dir_for` logs on stderr when its `logs` dir is not the resolved dir. Dispatch carries on.

## 0.117.0 (2026-11-12) — one per-ticket log dir, anchored to REPOS_ROOT (state-root-anchor)

Also fleet-controller 0.52.0. Review finding ARCH-5.

### Before you upgrade

- On each host, run `skills/ticket-flow/state-root-doctor.sh --repos-root <REPOS_ROOT>` from the new version (it is read-only). With no anchor yet it lists every directory under `REPOS_ROOT` that holds outboxes or pipeline logs. One `STATE_DIR:` line is the normal case. Two or more mean events were already split: note them, and re-project the strays by hand. There is no merge tool.
- `STATE_ROOT_STRICT` stays `false` in this release. Turn it on only after the anchor exists on the host and the doctor reports no strays.

### Fixed

- **A command run from the wrong directory no longer writes a stray outbox.** The outbox, its lock, the origin sidecar and the board cursors used to resolve from `${FLEET_PIPELINE_LOG_DIR:-./logs}`, so a `/ticket-approve` from a repo subdirectory wrote its event into a `./logs` that no pusher read. They now resolve through `lib/log-dir.sh`: an absolute `FLEET_PIPELINE_LOG_DIR`, else the one-line anchor `$REPOS_ROOT/.ticket-auto/log-dir`. A relative `FLEET_PIPELINE_LOG_DIR` is ignored, and `config.sh` no longer exports `./logs`.
- `flow.sh` exports the resolved dir, so the event and the exit-time drain agree. A stray `./logs/{TID}-outbox.jsonl` is noted once as `META|state-root-stray|warn|path=…` in the anchored pipeline log; it is never moved.
- detect-resume, gate-reconcile, the operator CLIs (`adversarial-override.sh`, `verify-attempts-reset.sh`, `manifest-backfill.sh`, `retro.sh`, `pipeline-postmortem.sh`, `trajectory.sh`), the sourced readers and `dashboard.py --fleet` read the same dir.
- fleetd hands bash only absolute log dirs (`supervisor._abs_log_dir`, `pusher._pipeline_log_dir`), because a relative one would lose to the anchor in bash while fleetd kept the relative dir.

### Added

- **The anchor is written once, and nothing moves.** The router preamble writes it on its first run with the dir it already uses (`PROJECT_DIR/logs`). `/ticket-env-check` reports it as `LOG_DIR_ANCHOR` and asks before writing it when run in a terminal; `env-check.sh --anchor-log-dir PATH` writes it directly. An existing anchor is never replaced.
- **The router refuses a wrong cwd.** If the anchor (or an absolute `FLEET_PIPELINE_LOG_DIR`) names another dir, `ticket-preamble.sh` exits 1 before it writes anything: `log dir anchored at <A>; run /ticket-auto from <dirname A>`. The router's own `./logs/{TID}-*` files are cwd-relative, so this is what keeps them in the anchored dir. fleetd reads the exit as retry-later.
- `skills/ticket-flow/state-root-doctor.sh`: prints the anchor and the resolved dir and lists `STRAY:` files outside it (exit 1 when any).
- `STATE_ROOT_STRICT` (default `false`, cataloged in `fleet-controller/features.json`): when `true`, a writer or entry-point reader that cannot resolve the dir exits 13 instead of warning `log dir not anchored; using ./logs (legacy)`.

### Moving the log dir

There is no tool for this. Stop the fleet, `mv` the dir, rewrite the one line in `$REPOS_ROOT/.ticket-auto/log-dir`, and start the fleet.

## fleet-controller 0.51.0 (2026-11-12) — the board pusher is on by default

- `FLEET_BOARD_PUSHER_ENABLE` now defaults to `true`. `fleetd` runs its periodic
  board pusher pass every `FLEET_BOARD_PUSHER_INTERVAL` (default 300s), so a
  ticket whose own exit-time drain failed still reaches the board. Only an
  explicit `false` turns it off.
- This is safe because of board-cursor-first-drain (ticket-auto-pipeline
  0.116.0): a board with no cursor starts at the outbox's origin, so the pass
  never replays history written before 0.55.0. That was checked live on a demo
  Linear project: an idle legacy ticket got no dispatches, a legacy ticket's one
  new transition was the only one applied, and a new ticket projected from its
  first event.
- Do not run this fleet-controller with ticket-auto-pipeline below 0.116.0. The
  older board cursor reads a missing cursor as 0, and the pusher would replay
  every idle ticket's history.
- `/fleet-controller:fleet-features` no longer tells you to fast-forward board
  cursors before turning the pusher on.

## 0.116.0 (2026-11-12) — board cursors start at the outbox origin (board-cursor-first-drain)

Also fleet-controller 0.50.0. Review finding ARCH-9.

### Fixed

- **No drain replays pre-projection history any more.** A board with no cursor file used to start at seq 0, so the first drain of a ticket whose outbox predated `ticket-auto-pipeline` 0.55.0 re-applied every past transition to Linear (columns flapping, labels cycling, people notified). The exit-time drain (`outbox-drain.sh`) never read `FLEET_BOARD_PUSHER_ENABLE`, so the documented fast-forward step protected only the pusher.
  - `emit_event` writes an origin sidecar, `.{TID}-outbox-origin.json`, once per outbox, under its own lock and before the append: `origin_seq: 0` (`kind: new`) for an empty outbox, the current max seq (`kind: legacy`) otherwise. A sidecar left behind by a deleted outbox is reset to `new`/0. A sidecar write failure warns on stderr and never blocks the append.
  - `board_cursor_get` with no cursor file returns the sidecar's `origin_seq`, else the outbox tail, and writes nothing. It reads the tail before the sidecar; with `emit_event` writing the sidecar before the append, a drain racing an emit can never skip the new record.
  - A new ticket still projects from seq 1. The review's suggested fix (missing cursor → outbox max) would have skipped every new ticket's first event.
- **fleetd pusher:** `_cursor_get` returns `None` instead of 0 on a timeout, non-zero exit or unparseable output, and `drain_ticket` skips that (ticket, board) for the pass with one stderr line. 0 meant "replay everything".

### Changed

- `board-cursor-fastforward.sh` is optional. README "Migrating to board projection" no longer requires deploy → fast-forward → enable. `FLEET_BOARD_PUSHER_ENABLE` still defaults to `false`; it flips in a follow-up after the live check on the tickets host.
- **Do not roll back below this version on a host that has not been fast-forwarded:** older code ignores the sidecar and replays full history.

## ticket-planner 0.43.1 (2026-11-12) — COMPLETED.md rendered by bash (DET-PL-4)

### Changed

- COMPLETED.md is now rendered deterministically by `lib/planner-completed.sh` (`planner_completed_render <INIT>`, also a CLI; review finding DET-PL-4) from the state log, the epic manifest and `fleet-features.sh --json --no-env`, under the same six headings. The Completed agent only runs the renderer, and `FLEET_AUTO_DISPATCH` is no longer read from the agent's environment. With no EPIC_ID it writes nothing and exits 1, so `planner_completion_verify` still fails. The planner now runs one fleet-controller script; if neither the checkout nor the plugin cache has it, the summary reports "unknown" with a warning.

## ticket-planner 0.43.0 (2026-11-12) — goldfish review wired (off by default)

planner-goldfish-review PR B of 2 (next.md Step 18 item 1). ticket-auto-pipeline and fleet-controller unchanged.

### Changed

- **Goldfish review wired.** With `PLANNER_GOLDFISH_REVIEW=true`, the Review `pre` gate asks SKILL.md to spawn the context-withheld goldfish lens before the Review agent (`SPAWN NEXT=planner_goldfish_next APPLY=planner_goldfish_apply TIMEOUT=<ms>`), through the shared spawn-list loop with timeout `PLANNER_GOLDFISH_TIMEOUT`. Consensus copies the goldfish status line into a `## Goldfish Findings Addressed` section and records a decision for each blocker and major finding. Run telemetry counts the lens under Review. With the flag off (the default), each proposal version gets one `META|goldfish|skip … DISABLED` line and consensus.md shows `Goldfish review: disabled`. The router now sources `planner-goldfish.sh` at load time (step 1e runs NEXT/APPLY in fresh Bash calls); a missing lib prints nothing. Stdout, halt goldens and the Review prompt are unchanged; Consensus no-residue tests strip the goldfish block, so earlier pins keep their values. SKILL.md shrinks by 293 bytes.

## ticket-planner 0.42.0 (2026-11-12) — goldfish review lens, dormant

planner-goldfish-review PR A of 2 (next.md Step 18 item 1). ticket-auto-pipeline and fleet-controller unchanged.

### Added (dormant)

- A context-withheld ("goldfish") reviewer for `proposal.md`: `lib/planner-goldfish.sh` and `agents/goldfish-review-agent.md` (Read, Grep, Glob, Write; Grep/Glob scoped to the code repos, so planning artifacts stay out of view — best-effort). Runs once per proposal version and survives a crash; a failed or timed-out run is recorded as not run, never as zero findings; at most 8 findings, ranked by severity.
- Warn-only Crosscheck family `GOLDFISH_UNADDRESSED` (blocker/major goldfish findings Consensus did not disposition); silent without a goldfish line.
- New flag `PLANNER_GOLDFISH_REVIEW`, **off by default** (features.json entry). Nothing calls the lens until PR B wires it before the Review phase.

## ticket-auto-pipeline 0.115.4 (2026-11-12) — a crashed critique no longer passes the entry gate

### Fixed

- Entry-gate Check 2.5 no longer lets a failed critique through. Before, a missing `## Readiness Critique` section always skipped the check, so a critique that crashed or failed its fetch reached the gate with no critique check at all. Now, if `APPRAISE|critique|start` was logged but no section was written, the gate stops with `CRITIQUE_NOT_RUN` (failure class `orchestration_failure`; a crashed critique says nothing about the ticket). Paths that never start a critique pass as before. ticket-appraise Step 2.7 treats an UNAVAILABLE or missing critique result as not run, never as CLEAR. Found by the dor-semantic-paraphrase not-run audit.

## ticket-auto-pipeline 0.115.3 (2026-11-12) — inspector verdict recomputed, never read back

### Fixed

- **Inspector verdict recompute (DET-SU-1 hardening).** `router-step.sh inspector-done` recomputes the deterministic phase-inspector verdict (`compute_inspector_verdict`, the same inputs as `assemble_inspector_context`) instead of trusting a log line's `"source":"bash"`, which an agent could also write. It re-asserts bash's verdict (`agent_overridden:true`) when the phase's last verdict line is missing, malformed or differs in `.verdict`/`.signals` (typed jq comparison). Validation failures fail closed. `validate_phase_inspector` builds its output in one jq program from `--argjson` values. Flagged by an automated security review of #703.

## ticket-planner 0.41.0 (2026-11-12) — AC precondition checks switched on for new initiatives

planner-ac-code-precondition, PR 2 of 2. ticket-auto-pipeline and fleet-controller unchanged.

### Changed

- New initiatives now get AC precondition checks. The Specify prompt asks every spec for a `## Preconditions` table, Consensus keeps it in step with its edits, and the draft revise prompt updates a row's Criterion cell when it extends that criterion. The first Specify dispatch writes `ac-precondition-v1` after `spec-ownership-v1`. Initiatives that already ran Specify stay legacy. `SPECIFY_PROMPT_SHA` is re-captured; new intermediate pins `SPECIFY_PRE_ACPRE_SHA`/`CONSENSUS_PRE_ACPRE_SHA`; the no-residue tests strip items 5, 6 and 7. The pre-gate error message names all three contracts.

## ticket-auto-pipeline 0.115.2 (2026-11-12) — manifest writes no longer lose updates (ARCH-4)

### Fixed

- **Manifest writes no longer lose updates (review ARCH-4).** Every writer in `lib/manifest-write.sh` now reads and rewrites the manifest under one lock per manifest (`_manifest_lock`, renamed from `_manifest_readiness_lock`). Before, only the readiness writers locked, so a transition, approval or dispatch stamp overlapping a readiness re-scan could drop either update. The lock is re-entrant within one process only. `set_ticket_transition` bumps `rev` under the lock and reports it in `MANIFEST_TRANSITION_REV`. `flow.sh` builds its `{tid}:{rev}` idempotency key from that value, or logs `META|flow-warn|warn|REV_UNREPORTED` when no rev comes back. Running `write_ticket_manifest`/`write_epic_manifest` again on an existing manifest (a planner resume) now keeps `rev`, stage, flags, pending event, approval, readiness and the dispatch stamp; before, `rev` restarted at 1 and a later idempotency key could collide with an event already in the outbox. `clear_pending_event` accepts an expected rev. **Behaviour change:** if the lock stays busy past `MANIFEST_LOCK_TIMEOUT_SECS` (15s), `flow.sh` exits 1 with `MANIFEST_WRITE_FAILED` instead of writing unlocked. New `lib/tests/test-manifest-write-lock.sh` (24 checks, including 13 parallel writers of 6 kinds against one manifest).

## ticket-auto-pipeline 0.115.1 (2026-11-12) — complexity arithmetic moves into `lib/complexity-score.sh`

### Changed

- ticket-appraise's complexity arithmetic moves into `lib/complexity-score.sh` (review finding DET-AP-5). The agent now only judges which axes fire. `write <dir> --axes <list> --reason <s>` adds up the weights, applies the threshold of 3 and writes or replaces the `## Complexity` block in the shape `get_complexity` reads. It refuses an unknown or repeated axis, `none` combined with another axis, and a double-counted `cross-layer` (exit 2, file untouched). `blast <dir>` applies the Step 2.8 blast-radius override once per ticket. The notes.md format and scoring outcomes are unchanged; `lib/tests/test-complexity-score.sh` (27 cases) replays the rubric examples and the Blast Radius tables `test-notes-parse.sh` pins.

## ticket-planner 0.40.0 (2026-11-12) — AC preconditions: table, schema facts, Crosscheck family (dormant)

planner-ac-code-precondition, PR 1 of 2. ticket-auto-pipeline and fleet-controller unchanged.
(0.39.0 is taken by the dor-semantic-paraphrase branch.)

### Added, dormant until the Specify prompt change

- `lib/planner-ac-precondition.sh`: the `## Preconditions` table (Criterion, Key, Mode `state` or
  `input`, Requires `null` / `value:<v>` / `number:<n>`, Basis `code:<path>` / `spec:<slug>` / `—`)
  and its Basis rules (a `spec:` Basis needs a matching `## Writes` row in that spec, and that spec
  as a dependency). Strong schema facts from JPA entities and Liquibase XML changelogs only
  (NOT NULL, `@Id`, `STRING` enum constants, integer column ranges), with comments, rollback
  blocks and build directories ignored. A decision per row: `reachable`, `unreachable` or
  `unchecked` with a reason. Numbers are compared as decimal strings.
- `lib/planner-crosscheck-ac-precondition.sh`: the Crosscheck family, gated on
  `META|contract|start|ac-precondition-v1`. `AC_PRECONDITION_TABLE_INVALID` and
  `AC_PRECONDITION_UNREACHABLE` block; `AC_PRECONDITION_PLANNED` (another spec writes the key) and
  `AC_PRECONDITION_NO_SOURCE` (no JPA or Liquibase found) warn. Unchecked rows are never findings:
  each run writes one `META|ac-precondition|done` info line with counts and nearest names.
  `AC_PRECONDITION_UNREACHABLE` is accepted one instance at a time
  (`--accept AC_PRECONDITION_UNREACHABLE@<slug>/<key>/<requires>:"<reason>"`) or with `@*`.
- The stop describer asks one `ac-precondition-findings` note for `AC_PRECONDITION_UNREACHABLE`
  instead of a blanket accept. Draft revise may update a Preconditions row's Criterion cell when
  it extends that AC, and refuses any other change to the rows (`FROZEN_CHANGED preconditions
  changed`). A new `ac-precondition` halt golden.
- Nothing writes the `ac-precondition-v1` marker yet, so no initiative changes behaviour. The one
  unconditional change: ticket bodies drop a `## Preconditions` section (none exists today).

### Changed

- The code-target resolver reports its pin state: `_planner_own_code_tree` prints a third field,
  `pinned`, `live` or `pin-failed`, and the new `planner_ownership_code_target` wraps it. The
  ownership anchor behaves as before for all three.

## ticket-auto-pipeline 0.115.0, ticket-planner 0.39.0 (2026-11-12) — DoR scan paraphrase and `INCOHERENT_CHANGE`

dor-semantic-paraphrase (next.md Step 18, item 2). A ticket can pass every existing check and
still not describe one change: the intent says one thing, the scope bounds another, the criteria
test a third. The DoR semantic scan now writes what the ticket changes in its own words first, and
flags a part that describes a different change.

### Added

- **`PARAPHRASE` scan line.** Every `=== DOR_SEMANTIC_SCAN ===` block must carry `PARAPHRASE:`,
  one line of 1 to 400 characters, asked for before any finding. A scan without one is an invalid
  block (re-spawn once, then `SEMANTIC_UNAVAILABLE`, as for any invalid block). The audit block
  carries none. `dor_semantic_apply` stores it as `ready.semantic.paraphrase`.
- **`INCOHERENT_CHANGE`** (dimension `intent`, directly after `INTENT_AC_MISMATCH`): the summary or
  intent, the scope, a criterion or a Verification Plan row describes a different change from the
  paraphrase. It is in `DOR_SEMANTIC_ADVISORY_ONLY_CODES`, so it never blocks until a live run
  calibrates it; its quote is verified like any other.
- ticket-planner: the Refinement halt report prints each not-ready ticket's `Paraphrase:` above its
  findings and ends with an `## Advisory incoherent-change findings` section; the advisory summary
  printed on a gate pass lists each `INCOHERENT_CHANGE` with the ticket's paraphrase.
  `PLANNER_AC_CHECKLIST_SEMANTIC_NA` lists the new code.

### Changed

- `DOR_SEMANTIC_EVALUATOR` is `dor-semantic-v4`. A v3 verdict on an unchanged body is **not**
  rescanned: `DOR_SEMANTIC_COMPATIBLE_EVALUATORS` lists `dor-semantic-v3`, and the planner's
  needs-pass decision and converge check now call `dor_semantic_evaluator_compatible` instead of
  comparing the evaluator string. Lineage still resets across the bump, and a draft import still
  needs the exact evaluator. An unchanged v2 verdict now migrates straight to v4.

### Audited, unchanged

- `ticket-critique` never reports `CLEAR` for a critique that did not run: a failed fetch stops the
  run (or, with `--no-post`, writes `STATUS: UNAVAILABLE`), and the dispatch-rehearsal preflight
  fails a missing or unavailable result.

## ticket-auto-pipeline 0.114.3, fleet-controller 0.49.2 (2026-11-12) — flow.sh's ticket lock no longer depends on which flow.sh copy ran

fleet-controller 0.49.2.

### Fixed

- `flow.sh` locked `<its own directory>/locks/.ticket-flow-<TID>.lock`, so the plugin-cache copy (fleetd orchestration, `gate_hold.py`, `fleet-detect.sh`), the `~/.claude/skills` sync (the router, `/ticket-approve`) and a repo checkout each locked a different file and did not exclude each other. fleet-controller's `_flow_mutex_held` checked a fourth path, `~/.claude/skills/ticket-flow/locks` (October review ARCH-3). New `ticket-auto-pipeline/lib/flow-lock.sh` is the one resolver: `TICKET_FLOW_LOCK_DIR` when set, else `$REPOS_ROOT/.ticket-auto/locks`, beside the manifests the lock protects. `flow.sh` and `_flow_mutex_held` both use it. `flow.sh` now takes the lock after its `REPOS_ROOT` refusal (exit 13), so an unset `REPOS_ROOT` exits 13 without creating a lock directory, and an unknown trigger reports exit 3 before a busy lock's exit 42. No Python code opens the lock, so there is no Python twin. New tests: `test_flow_lock_shared_across_copies`, `test_flow_lock_unresolvable_refuses_13`, `test_flow_lock_resolver` (phase1.sh), `test_flow_mutex_held_anchored_at_repos_root` (test-fleet-intervene.sh).

### Upgrade note

During the upgrade window an old `flow.sh` copy (not yet re-synced, or a worker started before the upgrade) still locks beside itself, while upgraded copies lock under `$REPOS_ROOT/.ticket-auto/locks`. The two do not exclude each other until every copy runs the new code. Restart fleetd and open a new Claude Code session (which re-syncs `~/.claude/skills`) on each host once no ticket is mid-transition. To cover that window, `_flow_mutex_held` checks both the resolved path and the legacy `~/.claude/skills/ticket-flow/locks/.ticket-flow-<TID>.lock` and defers a kill if either is held. When the new path cannot be resolved (resolver missing, or neither `TICKET_FLOW_LOCK_DIR` nor `REPOS_ROOT` set), it writes one stderr warning and checks the legacy path alone, rather than reporting "not held". Remove the legacy check one release after this one. New tests: `test_flow_mutex_held_legacy_path_held`, `test_flow_mutex_held_unresolvable_legacy_held_warns`.

## ticket-auto-pipeline 0.114.2, fleet-controller 0.49.1 (2026-11-12) — bash writes the phase-inspector verdict; retro names the tickets behind each failure code

Two determinism fixes from the 2026-10-23 review (DET-SU-1, DET-SU-2).

**Phase inspector (DET-SU-1).** `lib/inspect-verifiers.sh` already computed the five defect
patterns and the verdict, but nothing called it: the guidance-extractor agent re-derived the
verdict by eye from rules that had drifted from the lib's (`trivial_pass` at `criteria_total ≤ 1`
vs `== 1`; `verdict_disagreement` firing on PASS+FAIL as well as `flaky_tests`).
`assemble_inspector_context` (`lib/phase-inspector.sh`) now runs `inspect_verifiers` and writes the
phase's `META|phase-inspector` line itself, with `"source":"bash"` (a rerun with the same verdict
writes nothing). The agent's instructions carry that verdict and the lib's rule set, and tell it to
classify the patterns only. `router-step.sh inspector-done` now runs `validate_phase_inspector` on
any line the agent writes for the phase anyway; when it disagrees, bash's verdict is appended again
with `agent_overridden:true`, so the last line for the phase is always bash's. It reads the log
from the new optional `--log-file`, else `./logs/<TID>-pipeline.log`; fleetd's
`router_step.inspector_done` passes `--log-file`. The canonical rule set is the lib's, so a
consumer counting `signals` may see different counts than the agent produced. The spawn, its
`--mode extract` flags and the `PHASE_INSPECTOR_READY`/`INSPECTOR_INSTRUCTIONS_FILE` contract are
unchanged. `lib/tests/test-phase-inspector.sh` and `test-router-step.sh` cover the new paths; the
`insp-verify_ready`/`insp-pr_ready` router-step fixtures were regenerated.

**Retro attribution (DET-SU-2).** `retro.sh` emitted only `{CODE: count}`, so ticket-retro guessed
which tickets produced each code. Its JSON now adds `failure_tickets` (`{CODE: [tid]}`, sorted and
unique; a planner code carries its initiative id) and `failure_context`
(`{CODE: [{ticket, errors, transcripts}]}` — the ticket's `errors_by_ticket` events and its existing
`<logs>/<tid>-*-agent.log` captures). Both are built where `FAILURE_COUNT` is, so a cursor-skipped
log adds nothing, as before. Additive; every other field is unchanged. ticket-retro Step 3a.5 reads
`failure_context` instead of guessing. New test: `lib/tests/test-retro-failure-tickets.sh`.

## fleet-controller 0.49.0 (2026-11-12) — `FLEET_WORKER_AUTONOMY`

Review finding PO-9: fleetd dispatched every ticket with `--auto` and had no setting for it, and
fleet-controller/CLAUDE.md claimed the approval gate stopped every auto-dispatched ticket.
ticket-auto-pipeline unchanged.

### Added
- `FLEET_WORKER_AUTONOMY` (`auto` | `semi-auto` | `manual`, **default `auto` on the
  whole-ticket path**, so it behaves as before). The whole-ticket spawn, KILL+RESTART included, now runs
  `/ticket-auto {tid} --{mode} --from-planned`. `fleet-env-check.sh` reports the row and refuses
  fleetd startup on any other value; with `FLEET_STARTUP_ENV_CHECK=false`, fleetd falls back to
  `auto` with a stderr warning.
- `features.json` catalog entry. The catalog accepts enum settings: an entry with `values` is
  matched by the drift gate on `${NAME:-v}` and `os.environ.get('NAME', 'v')` with any literal
  default, and checked for default drift and staleness like a boolean flag.

### Changed
- The phase-dispatch path passes the setting to `preamble.run_preamble` as `AUTONOMY`, but only
  when `FLEET_WORKER_AUTONOMY` is set explicitly. Unset, nothing changes there: the preamble
  uses `TICKET_AUTONOMY`, else `manual`. The two defaults therefore differ when the setting is
  unset — whole-ticket spawn `auto`, phase dispatch `TICKET_AUTONOMY` → `manual` — and setting
  it makes both paths agree.

### Fixed
- fleet-controller/CLAUDE.md `FLEET_AUTO_DISPATCH` row: under the default `auto`, a simple
  dispatched ticket is auto-approved and auto-merged; only a complex ticket without
  `/ticket-approve` stops at the gate.

## 0.114.1 (2026-11-12) — flow.sh releases the ticket lock before the outbox drain

### Fixed

- `flow.sh` held its per-ticket flock (FD 9) through the exit-time `outbox-drain.sh` call, and the drain inherited the descriptor, so the lock stayed held for the whole board network call. A concurrent `flow.sh` for the same ticket exited 42 (lock busy) until the board answered (October review ARCH-8). The lock is now released and FD 9 closed once the manifest write and the emit are done, before the drain. The drain's own cursor lock still serialises it against fleetd's pusher. New test `test_flow_drain_runs_without_ticket_lock` (phase1.sh) probes the lock from inside a board driver.

## ticket-planner 0.38.0 (2026-11-12) — Specify ownership tables, first-dispatch contract markers

planner-crosscheck-ownership, PR B of 2. ticket-auto-pipeline and fleet-controller unchanged.

### Changed

- The data-ownership family is now active for new initiatives. On an initiative's first
  Specify dispatch, `_planner_dispatch_contract_mark` writes `META|contract|start|spec-ownership-v1`
  right after `specify-parameters-v1`. The Specify prompt asks every spec for `## Writes` and
  `## Reads` tables (`planner_ownership_prompt_rules`: the format, ops and conflict rule, `fire`
  and `trigger`, read sources and the `framework:` names); Consensus keeps the tables in step
  with its edits (`planner_ownership_consensus_rule`); the TicketGen prompt names the ownership
  edges as a dependency source. Existing and in-flight initiatives stay legacy.
- Both contract markers are written only on the **first** Specify dispatch: no
  `|Specify|<step>|done|` line and no `artifacts/specs/*.md` (`_planner_specify_first_dispatch`).
  This also fixes `specify-parameters-v1`, which was written on every Specify dispatch, so a
  retry or re-dispatch of an initiative whose Specify had already written specs flipped it into
  the parameter contract. A retry after a crash that wrote no spec still marks.
- Halt goldens and ticket bodies are byte-identical. The Specify prompt SHA pin is re-captured;
  stripping the inserted lines restores each prompt's previous bytes (tests pin this).

## ticket-planner 0.37.0 (2026-11-11) — Crosscheck data-ownership family (dormant)

planner-crosscheck-ownership, PR A of 2. Specs of a `spec-ownership-v1` initiative declare a
`## Writes` (key, op) and a `## Reads` (key, source) table, and Crosscheck checks them. Nothing
writes that marker yet: the Specify prompt change (PR B) turns it on for new initiatives. Until
then no initiative changes behaviour, every existing halt golden and ticket body is byte-identical,
and the new code is reachable only from tests and `scripts/e2e-preflight.sh` with a hand-written
marker. ticket-auto-pipeline and fleet-controller unchanged.

### Added, dormant until the Specify prompt change

- Crosscheck ownership family (`lib/planner-crosscheck-ownership.sh`, parser in
  `lib/planner-spec-ownership.sh`): blocking `OWN_TABLE_INVALID`, `OWN_MULTI_WRITER`,
  `OWN_NO_WRITER`, `OWN_MULTI_FIRE`, `OWN_TRIGGER_UNOWNED`, `OWN_EDGES_FAILED`; warnings
  `OWN_NEAR_MATCH`, `OWN_UNDECLARED_REF`, `OWN_EXTERNAL_UNANCHORED`, `OWN_EDGES_DIVERGED`.
  Reads anchor on `spec`, `code:<path>` (Discovery-pinned tree), `framework:<name>` (closed list)
  or `external:<name>`.
- Ownership edges: reads of a sibling's write and triggers of a sibling's effect become
  `blocked_by` edges in `artifacts/ownership-edges.json` (`META|ownership-edges|done|<n> edge(s)`),
  frozen per consumer once its ticket exists. TicketGen, draft readiness, Related Tickets, the
  `DEPENDENCY_CYCLE` check and epic UAT policy read them (`lib/planner-ownership-edges.sh`).
- The four instance codes are accepted one instance at a time (`OWN_MULTI_WRITER@<key>`,
  `OWN_NO_WRITER@<slug>/<key>`, …); the code-wide form is refused. The stop describer asks one
  `ownership-findings` note for them instead of `flag:accept`.
- `## Writes` and `## Reads` never reach ticket bodies; a draft revise that edits them is
  `FROZEN_CHANGED`.

### Changed

- Wildcard `--accept CODE@*:"<reason>"` for every per-instance code (`PARAM_LITERAL` and the four
  ownership instance codes): at `resume` it records one accept per instance in the latest
  Crosscheck attempt and never a code-wide record, so a later instance still blocks. Refused when
  the latest attempt has none. Per-instance codes now live in one table
  (`PLANNER_CROSSCHECK_INSTANCE_CODES`).
- `DEPENDENCY_CYCLE` names the ownership edges file next to `testdata-synth.json`.

### Security

- A per-instance finding's instance token is now read only from the trailing accept command of
  its message. Before, the first `--accept CODE@token:"` anywhere in the message won, and spec-
  derived text (a `code:` source, a spec file name) could carry a forged one, so accepting one
  instance could silence another. Applies to the ownership codes and to `PARAM_LITERAL` (whose
  canonical value is also read only from a message head naming the same spec). Ownership findings
  replace `"` with `'` and defuse `--accept` in spec-derived text, and `code:` paths take only
  letters, digits and `._/@+-`.

## ticket-planner 0.36.0 (2026-11-11) — Specify parameters: one registry, a second stop, a Crosscheck family

Specify now declares every value the plan depends on that someone could choose differently (a
timeout, a retry rule, a rounding mode, a fee) once per initiative, as a `## Parameters` table in
`proposal.md` (planner-specify-parameters, PR 2 of 2; needs ticket-auto-pipeline 0.114.0 for the
`specify-param:<key>` binding). It applies only to initiatives whose Specify is dispatched from this
release on: `planner_dispatch_gate pre` writes `META|contract|start|specify-parameters-v1` when
Specify is next. An initiative that ran Specify earlier behaves exactly as before.
ticket-auto-pipeline unchanged.

### Changed

- New initiatives may stop after Specify **and after Consensus** for parameter values. Open rows
  (a `NEEDS_HUMAN_DECISION` Value, or a must-ask kind — `policy`, `rounding`, `transaction`,
  `failure`, `fixed` — with no verified source) are asked in the same `SPECIFY_DECISION` round as
  open outcomes, one question per row (`specify-param:<key>`). The second stop, before Crosscheck,
  catches rows Consensus added or reopened.
- Crosscheck blocks undeclared unit literals in acceptance criteria and Verification Notes
  `Expected` cells: `PARAM_TABLE_INVALID`, `PARAM_UNDECIDED`, `PARAM_LITERAL`. A single literal is
  accepted with `--accept PARAM_LITERAL@<slug>:"<literal>"`; the code-wide accept is refused.
- The Specify and Consensus prompt wording lives in `planner_params_prompt_rules` and
  `planner_params_consensus_rule` (`lib/planner-specify-params.sh`), one `$(…)` line per prompt.
  `SPECIFY_PROMPT_SHA` is re-pinned.

### Added

- `lib/planner-specify-params.sh` (registry parse, anchors, open-row scan, unit-literal tokenizer,
  row rendering) and `lib/planner-crosscheck-params.sh` (the Crosscheck family), with
  `test-planner-specify-params.sh` and `test-planner-crosscheck-params.sh`.
- Answer intake takes `specify-param` answers (validated by kind; the row is rewritten with Source
  `human:r<N>:<role>`); the describer asks open rows with a plain question and a suggestion.
- `docs/ticket-planner.md` § Parameters: one registry, asked with the outcomes.

## ticket-auto-pipeline 0.114.0 (2026-11-11) — `specify-param:<key>` human-hold binding

The version-2 human-hold grammar accepts a new binding, `specify-param:<key>`, for a
`SPECIFY_DECISION` question about one open row of the planner's `proposal.md` `## Parameters`
registry (planner-specify-parameters, PR 1 of 2). `<key>` is a letter followed by letters, digits,
`_`, `.` or `-`, 64 characters at most. One block may mix it with `specify-answer:O<n>` questions.
`docs/human-hold-schema.md` documents the answer contract: one line of at most 500 characters; a
suggestion is accepted by sending its text back, with no new sentinel; `__defer__` is refused;
`duration`/`limit`/`size` answers must be a number with a unit; a client may answer it.

No behaviour changes until ticket-planner emits the binding (PR 2). Every existing binding parses
exactly as before; `lib/tests/test-human-hold-parse.sh` adds acceptance, rejection and regression
cases. Consumers such as dexter should pin this version before the planner release that emits it.

## ticket-auto-pipeline 0.113.2 (2026-11-11) — critique tells the user how to clear `needs-info`

When `ticket-critique` blocks a ticket it adds `needs-info` and tells the user to update the ticket
and re-run `/ticket-appraise`. A passing re-run never cleared the flag, so a planned ticket still
failed the entry gate's readiness check (`FLAG_NEEDS_INFO`) and fleet dispatch kept skipping it.
The critique comment and terminal message now say to run
`/ticket-flow {TICKET-ID} needs-info-resolved` before re-running `/ticket-appraise`.
`docs/dor-readiness.md` said to use `/ticket-approve` for this; that also fires `human-approve` and
would approve a ticket with no reviewed plan, so the doc now names the trigger instead. Text only.

## fleet-controller 0.48.0, ticket-auto-pipeline 0.113.1 (2026-11-11) — fleetd calls the router's own step scripts

`fleetd-shared-router-steps`: phase-level dispatch can now run the router's deterministic step
tails through the same scripts the manual router calls (`lib/router-step.sh`, `lib/prescan-run.sh`)
instead of a Python port. Behind `FLEET_ROUTER_STEP_SHELL`, **default `false`**: with the flag
unset, fleetd behaves as before except for the two parity fixes below.

### Added
- `fleetd/router_step.py`: subprocess caller for `router-step.sh` (`post-spawn`, `inspector`,
  `inspector-done`, `retro-check`) and `prescan-run.sh` (`gate`, `done`). A missing script,
  timeout, non-zero exit or unparseable output never crashes the supervisor and never invents a
  pass: retro reads as not needed, post-spawn leaves classification to the exit-code rung, the
  inspector and prescan are skipped. A timeout kills the script's process group.
  `FLEET_ROUTER_STEP_TIMEOUT` overrides the 30/60/180 s defaults.
- With `FLEET_ROUTER_STEP_SHELL=true`:
  - STEP_6 uses `router-step.sh retro-check` instead of `phase_dispatch.needs_retro`.
  - A reaped IMPLEMENT/VERIFY/PR-REVIEW worker gets `router-step.sh post-spawn` before
    classification. This writes the `META|phase-result` record `classify_phase` rung 2 reads,
    which nothing wrote on the phase-dispatch path before (`capture_phase_return` was never
    called), so a PR-REVIEW `PASS` claim can now advance instead of ending as "blocked".
  - The phase inspector runs: `router-step.sh inspector`, then a `guidance-extractor-agent`
    worker when it asks for one. The next-step decision is computed first and acted on after the
    inspector's reap; it is never changed. Expect inspector token spend.
  - The prescan gate runs before the first dispatch and forks a `ticket-prescan-agent` worker per
    stale repo. Expect prescan token spend.
- `FLEET_ROUTER_STEP_SHELL` catalogued in `fleet-controller/features.json`.
- Tests: `test_router_step.py`, `test_router_step_supervisor.py`, and
  `test_router_step_parity.py` (the bash scripts against the Python port; deleted with the port).

### Fixed (parity, found by the new parity test; the router script was the authority)
- `needs_retro` now accepts `PR-REVIEW|pr-review|done|N/A` as the success marker, as the router
  has since #318. A clean no-diff review no longer triggers a retro under fleetd.
- The supervisor's `META|drift|warn` line now uses the router's text
  (`drift detected — heartbeat fallback events present`), not `heartbeat fallback event detected`.
- `dispatch-table.json` STEP_6 `retro_trigger_conditions[1]` (descriptive only) said "lacks both …
  OK"; it now says "lacks … or … OK (or N/A)", matching the check (ticket-auto-pipeline 0.113.1).

## 0.113.0 (2026-11-10) — one readiness scorer and one mode classifier

The entry gate (`gate-check.sh` Check 2.6) and ticket-appraise-exec Step 3.8 scored verification
readiness with two different rules, and the gate classified a ticket's shape with its own regexes
while ticket-verify used another set. A ticket could be held as build-only and then verified in a
browser, or the reverse. Both now go through one scorer and one classifier.

### Changed
- New `lib/verify-readiness.sh`: the one readiness scorer. Check 2.6 calls it and is still the only
  place a readiness gap holds a ticket (human-releasable GATE hold, critique cross-validation, and
  the description-tier vplan fallback stay in gate-check). The held line is unchanged
  (`held: plan missing N/M verification prerequisites (...)`).
- appraise-exec Step 3.8 is now advisory: one `verify-readiness.sh` call that logs
  `EXEC|verify-readiness|done|<STATUS> — advisory, …` and rewrites the notes.md
  `## Verification Readiness` section. It never stops the pipeline.
- `lib/verify-mode.sh` has one classifier. Check 2.6 maps verify's answer to a prerequisite
  profile: `live-backend` → `api-only`, `build-only` → `build-only`, `browser` → `browser`, and a
  text with no signal (and no test user or nav path in the plan) → `api-only`. The gate reads the
  same text verify reads: the plan plus `context.md`. `verify_mode_gate_class` and the gate-only
  `infra-only` class are removed.
- Gate verdicts that move (21 of 65 cases in `test-verify-readiness.sh`), all toward holding or
  toward a different hold reason: a ticket whose `context.md` clicks through a page is now held
  for a test user and nav path, as verify will run it in a browser; a "circuit breaker" build
  ticket is live-backend and needs expected behaviour plus environment setup; Zipkin/actuator
  tickets with a test user are browser tickets again.
- A planner-synthesized test-data chore (`make seed-…`) now classifies `api-only` at the gate,
  not `build-only`: verify's build vocabulary has no `make`. It still passes Check 2.6 (its body
  carries expected behaviour and environment setup).

### Removed
- `VERIFY_READINESS_INCOMPLETE` gate-stop (appraise-exec Step 3.8 no longer stops).

### Fixed
- The `**Test User:** N/A` bold form is now read as an explicit no-user marker (only
  `**Test User**: N/A` matched before).
- Check 2.6 scanned an openspec change directory with `grep` as if it were a file, which found
  nothing. It now scans every `*.md` in the change dir.
- The test-user role pattern now falls back to the known role set when `test-users.json` is
  missing (the old pipeline's `|| echo` never fired, leaving an empty role alternative).

## 0.112.0 (2026-11-10) — knowledge-curator removed from the marketplace

`knowledge-curator` does not belong to this project, so it is no longer shipped here. Its
directory, marketplace entry, Makefile `test-kc` target, CI wiring, test-selection map entry and
skill-size baseline rows are gone. Git history keeps the code.

### Removed
- The `knowledge-curator` plugin (last version 0.3.0).

### Changed
- `ticket-create` no longer routes knowledge items to `kc-capture`. A lesson, decision or
  discovery with no concrete change attached is not a ticket, and the skill does not create one.

### Upgrade notes
- If you installed it, run `/plugin uninstall knowledge-curator`. Data it wrote to your
  repositories' `knowledge/` directories is not touched.

## fleet-controller 0.47.0 (2026-11-10)

`skill-deterministic-extraction` group 6c: the fleet-env-check and fleet-features skills had separate
inline script-locator fences. Both now make one call to `fleet-plugin-cache.sh run`. SKILL.md bytes:
fleet-env-check 4,889 → 4,151, fleet-features 6,050 → 5,622. The output matches the old fences in
every case the test embeds them for, except the one listed below.

### Added
- `fleet-plugin-cache.sh run [--summary-file] <relpath> [args...]` (CLI mode; sourcing is unchanged).
  It locates `<relpath>` with `fleet_cache_find`, else `$CLAUDE_PLUGIN_ROOT`, runs it, and prints its
  output from a private temp file, or `OUTPUT_FILE_MISSING` when that file is empty.
- `lib/tests/test-fleet-skill-locator.sh`, registered in `make test-lib`.
- `ticket-auto-pipeline/lib/tests/test-plugin-cache.sh` Test 3 now has an empty block list and fails
  if any SKILL.md or preamble grows an unlisted inline bootstrap block again.

### Changed (behaviour)
- **fleet-env-check needs the synced helper.** It used to carry its own installPath/cache lookup,
  so it worked before the SessionStart lib sync had run. It now runs
  `~/.claude/skills/lib/fleet-plugin-cache.sh`, as fleet-features and ticket-env-check already did.
  On a first install, start a new session before running it. The skill prose says so.
- fleet-env-check's not-found line now reads "reinstall the fleet-controller plugin"
  (previously "reinstall the plugin").

## knowledge-curator 0.3.0 (2026-11-10)

`skill-deterministic-extraction` group 6b: the inline bash of kc-capture (Step 3 id allocation,
plan-mode flush) and kc-import Step 2 (openspec loop) moves into tested subcommands. SKILL.md
bytes: kc-capture 5,408 → 5,063, kc-import 4,496 → 3,802. Each subcommand is tested against the
old fence, which is embedded in the test as an oracle.

### Added
- `kc-item.sh next-id [--queue-dir D]` and `kc-item.sh flush-queue [--queue-dir D]` (kc-capture
  only; the agent contract is still claim/complete/add).
- `kc-ingest.sh audit [--changes-dir C] [--knowledge-dir K]`: one
  `name status done total existing title` line per openspec change.
- `test/test-kc-skill-blocks.sh`, registered in `make test-kc`.

### Changed (behaviour)
- **Plan-mode flush no longer orphans items.** The old loop moved
  `/tmp/kc-capture-queue-KC-NNNN.md` to `knowledge/KC-NNNN.md`. That name has no `--slug`, so
  `kc-index.sh` reported it as an orphan and never indexed it. `flush-queue` now runs `add` on each
  draft: it validates the schema, names the file `KC-NNNN--<slug>.md`, never overwrites, and
  removes the queue file only once it is added. A draft that fails stays queued and is printed as
  `Still queued: <path>` (exit 4).
- **`next-id` counts queued drafts.** A second capture in plan mode used to get the same id as the
  first queued one and overwrite its queue file.
- **`flush-queue` takes only regular files the current user owns.** The queue lives in shared
  `/tmp`, so a symlink or another user's file is printed as `Skipped (...)` and left alone; the
  old loop moved whatever matched the glob. `next-id` ignores the same entries.
- **`kc-item.sh add` refuses a frontmatter id that is not `KC-NNNN`** (exit 4). The id names the
  target file, so `id: ../evil` used to write `knowledge/../evil--<slug>.md`, outside the store.
- **kc-import's existing-item match uses the whole `source:` value.** The old `grep -l` was a
  substring match, so change `foo` matched the item of `foo-bar`. Quoted values still match.

## 0.111.0 (2026-11-10)

The rest of `skill-deterministic-extraction` group 6a for ticket-auto-pipeline: the deterministic
bash of ticket-gate-reconcile, ticket-critique, ticket-audit, ticket-audit-exec, ticket-prescan and
ticket-appraise Step 5 moves into tested scripts. Always-loaded SKILL.md bytes:
ticket-gate-reconcile 9,503 → 5,971, ticket-prescan 21,699 → 17,107 and ticket-critique
20,101 → 19,169 (both leave the size-gate exception list; 6 exceptions remain), ticket-audit
16,671 → 14,740, ticket-audit-exec 10,176 → 8,285, ticket-appraise 36,834 → 36,145. Log step
names, `--from-step` values, phase names and the detect-resume contract are unchanged; each
script is tested against the old fences embedded as oracles.

### Added
- `lib/gate-reconcile-prep.sh` / `lib/gate-reconcile-finish.sh` (Steps 1–4, 7–8);
  `test-plan-artifact-callers.sh` now runs the prep script instead of extracting fences.
- `lib/critique-fetch.sh`, `lib/audit-run-checks.sh`, the `ticket-audit-exec.sh` CLI
  (`run`/`start`/`done`/`failed`/`advance`/`archive`), `lib/prescan-run-repo.sh`
  (`list`/`gate`/`corrections`/`verify`/`--write-meta`) with `collect_corrections_by_source`,
  and `lib/appraise-handoff-check.sh`.
- Tests: `test-gate-reconcile.sh`, `test-critique-fetch.sh`, `test-audit-run-checks.sh`,
  `test-ticket-audit-exec-cli.sh`, `test-prescan-run-repo.sh` (includes a kill-while-locked
  check), `test-appraise-handoff-check.sh`.

### Changed (behaviour)
- **gate-reconcile:** the old steps passed `$TAP_LOG`, `$NOTES_PATH`, `$COMMENTS_JSON`,
  `$RECONCILE_N` and `$HOLD_REASON` between separate Bash calls, so none of them arrived. The
  steps also called `hb_init` without sourcing `heartbeat.sh` and ran a bare `hb-wrap.sh` that is
  not on PATH. The scripts now do all of this, so the heartbeat log gets its schema line and the
  reconcile heartbeats. With no `LINEAR_API_KEY`, prep exits 4 and asks for the MCP comments
  through `--comments-file`; the old fence called an MCP tool from inside bash.
- **ticket-critique `--from-audit`:** `linear-api.sh` sets errexit at file scope, and
  `[.labels[]?.name]` fails on the real `.labels.nodes` payload, so the old fence died at LABELS.
  Labels are now read from `.labels.nodes`.
- **ticket-audit:** the checks sourced `lib/…` relative to the CWD and joined text with a literal
  `\n`. They now use the installed lib and real newlines. `$acceptance_criteria` was never
  defined; it is now the description's `## Acceptance Criteria` section, or else its
  numbered/checkbox lines.
- **ticket-audit-exec:** each step called functions that only an earlier, separate shell had
  sourced. Every step now calls the CLI.
- **ticket-prescan:**
  - Step 0 called `env_check_validate`, which does not exist, so it always failed. It now only
    requires `REPOS_ROOT`, read from the environment, then `./CLAUDE.md`, then
    `~/.claude/CLAUDE.md`. Run-level lines go to `~/.claude/logs/prescan.log`.
  - An unknown freshness status logs `freshness-gate|fail` and `--force` logs
    `freshness-gate|done|<slug>: forced — full re-dive`. Both lines are new.
  - The corrections count was one too many.
  - The scaffold gate's violation count read stdin, not the verifier's output.
  - The lock is an honest probe: a flock never outlived the Bash call that took it.
  - The bare `hb-wrap.sh` calls now run.

## 0.110.0 (2026-11-10)

The deterministic bash of wiki-maintenance, ticket-document, ticket-retro and
guidance-extractor moves into tested scripts (`skill-deterministic-extraction`, group 6a part 1).
Always-loaded SKILL.md bytes: wiki-maintenance 25,155 → 19,979, ticket-retro 24,513 → 18,359
(both leave the size-gate exception list; 8 exceptions remain), ticket-document 9,652 → 7,076,
guidance-extractor 8,633 → 8,029. Conditional reference: ticket-retro `github-issues.md`
5,124 → 4,179. Log step names, `--from-step` values, phase names and the `detect-resume.sh`
contract are unchanged; each script is tested against the old fences, embedded verbatim as
oracles.

### Added
- `lib/wiki-finalize.sh` (wiki-maintenance Steps 4 + 4.5) and `lib/ai-context-find.sh` (2.5a).
- `lib/ai-context-prep.sh` and `lib/ai-context-finalize.sh` (ticket-document Steps 0–2, 5–6).
- `retro.sh --claude-scan | --render-sections | --github-post` and `retro_calibration_notes`.
- `guidance-store.sh record-finding` (`guidance_record_finding`).
- Tests: `test-wiki-finalize.sh`, `test-ai-context.sh`, `test-retro-subcommands.sh`,
  `test-guidance-record-finding.sh`; `test-wiki-lock.sh` and `test-skill-references.sh`
  retargeted at the script call.

### Changed (behaviour)
- **wiki-maintenance commit gets a real `WIKI_ROOT`.** Step 4 takes `{WIKI_ROOT}` as a
  placeholder. The old fence read `$WIKI_ROOT`, which a fresh Bash call does not have, so in an
  agent that did not re-export it the guard read "not configured" and skipped the commit.
- The prose "re-run acquire before committing" is now in the script. A failed re-acquire
  logs `MAINTENANCE|wiki-commit|skip|WIKI_ROOT lock not re-acquired (rc N) — commit skipped`
  (new line) and still releases. The lock is released on every exit path, including a kill.
- ai-context.md discovery exits 1 when `find` fails instead of looking like "no files".
- ticket-document: the diff fence used a `$WORKTREE_PATH` no shell had set (diffed the CWD);
  the worktree and branch now come from the spawn instruction or the notes.md checkpoint. The
  counts, the Session Log line and the `ticket_document` verdict are computed (PASS when all 5
  sections have content or the change is trivial, WARN otherwise). A missing `ai-context.md`
  logs `MAINTENANCE|document|fail|ai-context.md not written` (detect-resume routes `fail` like
  `done`).
- ticket-retro: the Failure Histogram, Complexity Calibration, Calibration Notes, Claude Log
  Failures and Agent Improvement Hints sections are rendered by `retro.sh`, not hand-written.
  Calibration notes mark a `complex`+`Smooth` ticket "(complex, confounded)". A clean window
  prints "No failures in this window." The GitHub post no longer relies on `$RESULT` crossing
  fences, and an auth failure now really skips `github_retro_process`.
- guidance-extractor: the old fence ran `guidance-store.sh compute-id` as an executable, but
  the file has no exec bit, so the id was empty and `guidance_upsert` refused every entry; and
  it sourced `lib/corrections-parse.sh` relative to the CWD. `record-finding` fixes both. The
  upsert now counts `occurrences` when the new entry carries the field.

## 0.109.0 (2026-11-10)

The deterministic bash of ticket-appraise, ticket-appraise-exec and ticket-implement moves
into tested lib scripts (`skill-deterministic-extraction`, group 5). Always-loaded SKILL.md
bytes: ticket-appraise-exec 32,284 → 29,834, ticket-implement 34,975 → 33,676,
ticket-appraise 36,841 → 36,834. Conditional references: ticket-appraise
`full-investigation.md` 34,200 → 32,683, ticket-implement `feedback.md` + `rework.md`
10,304 → 9,949. Log step names, `--from-step` values, phase names and the
`detect-resume.sh` contract are unchanged. Each script's log lines match fixtures produced by
running the old blocks (`lib/tests/fixtures/{appraise-exec-coherence,openspec-assert-warn,implement-feedback}/`,
plus old-fence oracles inside `test-appraise-knowledge-load.sh` and `test-remediation-check.sh`).
Other plugins unchanged.

### Added

- `lib/appraise-exec-coherence.sh` — appraise-exec Step 3.4: complexity read, artifact check,
  `COMPLEXITY_ARTIFACT_MISMATCH` gate-stop, the openspec commit with its gate-warn, and the
  coherence-check / artifact-persisted heartbeats, in one call.
- `lib/appraise-knowledge-load.sh` — appraise Step 3a.0/3a.0b/3a.1 (full-investigation
  reference): repo freshness, routed prescan docs, wiki bootstrap and `wiki-route.sh`, with the
  ticket text read from `context.md` instead of argv placeholders.
- `openspec-tracking-check.sh assert-warn` — implement Step 5.5: derives `--expect`, asserts,
  and on a non-zero status writes the `OPENSPEC_ARTIFACT_UNTRACKED` gate-warn and the notes.md
  durability warning.
- `lib/implement-feedback.sh` (`record`, `wiki-ok`, `correction`) and `lib/implement-rate.sh` —
  implement Step 4c: outcome trigger, `implement_tests` verifier result, the mismatch decision,
  the wiki-check line, the CORRECTIONS writes, and the outcome label from the agent's counts.
- `lib/remediation-check.sh` (`status`, `integrity`) — implement Step 2.5 counts, the
  `REWORK_OPEN` resume rule, and the REMEDIATION_BRIEF integrity gate-stop.

### Changed (behaviour)

- **The outcome label is computed**, worst of fix cycles / discovery rounds (0, 1–2, 3+) and
  plan deviation, instead of rated by the agent from a table.
- **Fences that leaned on another fence's shell state now work in one call:** Step 3.4's commit
  read `$CHANGE_DIR` and the wiki CORRECTIONS block called `append_correction`, both defined
  only in an earlier Bash call. In a fresh shell the commit got an empty dir and the wiki
  correction logged `corrections-error` without writing.
- **appraise-exec Step 3.4 writes its own heartbeats** (the agent used to), and the gate-stop's
  `artifact=` is now always one of `simple-fix`, `openspec`, `ambiguous`, `none`.
- **appraise's fast-path heartbeats call `bash ~/.claude/skills/lib/hb-wrap.sh`** without the
  `[ -n "$HB_LOG_FILE" ] &&` guard: the bare `hb-wrap.sh` was not on `PATH`, and the guard
  returned 1 under `set -e`. hb-wrap.sh is a no-op without `HB_LOG_FILE`.
- The knowledge-load call takes `{REPOS_ROOT}`/`{WIKI_ROOT}` as filled placeholders rather than
  shell variables a fresh Bash call does not have.

### Not changed

- appraise-exec Step 3.8's readiness score was **not** merged with `gate-check.sh` Check 2.6:
  the two rules differ (thresholds, mode awareness, sources, stop kind), so sharing one would
  change gate verdicts. Recorded for a decision in the change's handoff.

## 0.108.0 (2026-11-10)

ticket-verify's deterministic bash moves into tested lib scripts
(`skill-deterministic-extraction`, group 4). `skills/ticket-verify/SKILL.md` drops from
70,732 to 58,408 bytes (1,209 → 952 body lines). Log step names, `--from-step` values,
phase names, verifier ids and the `detect-resume.sh` contract are unchanged. Each script
writes the same log lines the prose blocks did, pinned by fixtures under
`lib/tests/fixtures/{verify-mode,verify-verdict,remediation-append,uat-policy-guard,verify-env-up}/`
that were produced by running the old blocks. `META|outcome` is still written only by
`pipeline-finalize.sh`. Other plugins unchanged.

### Added

- `lib/verify-mode.sh` — Step 1e's mode detection (`verify_mode_classify`) and gate-check
  Check 2.6's ticket-mode classification (`verify_mode_gate_class`), side by side in one
  file. `gate-check.sh` now calls it instead of carrying its own regexes.
- `verify_record_verdict` in `lib/verifier-result.sh` — one call per verdict replaces the six
  inline `write_verifier_result` lines; it maps the mode to `playwright_uat`, `build_only` or
  `live_backend`.
- `lib/remediation-append.sh` — Step 7c5's plan-artifact append: the agent writes the section
  body to a file, the script adds `## Verification #<N>`, the body verbatim and the closing
  marker through a temp file and a rename.
- `lib/uat-policy-guard.sh` — Step 1b4's refusal of `--env uat` under an epic `UAT Policy: epic`.
- `lib/verify-env-up.sh` — Step 1.6's bring-up, landed in three stages: `served-check`,
  `worktrees`, then `lock` and `up` (lock → worktrees → `env-start.sh` → served check → seeds).
  `up` releases the lock on every failure and on SIGTERM/SIGINT/SIGHUP, never releases a lock
  it did not take, and keeps it held on success.

### Changed (behaviour)

- **The UAT-policy refusal exits 3**, not 0, so the refusal is visible to the caller. The log
  lines and the message are unchanged, and no trigger fires.
- **A signal during bring-up releases the verify lock.** Before, an agent killed between
  the lock block and Step 5 left the lock to the max-hold backstop. `env-start.sh` now runs as
  a child of `up`; a SIGTERM to `up` also stops it.
- **A failed write of the remediation section no longer lands a truncated plan.** It logs
  `REMEDIATION_BRIEF_TRUNCATED — write failed: <plan>` (new message; the rename failure keeps
  `— rename failed:`) and leaves the plan untouched. The `cl_write RETRO hint` the old block
  called, undefined in its fresh shell, now reaches `CLAUDE_LOG_FILE` when that is set.
- **With no affected services, the worktree list is computed** (every git repo directly under
  `REPOS_ROOT`, sorted) instead of written out by the agent.
- Verify still reads its mode from the plan and `context.md` only: the old block's
  `${description:-}` was always empty in a fresh shell, and `--description-file` is offered
  but not passed.

## 0.107.0 (2026-11-10)

The ticket-auto router's deterministic tails move into two tested lib scripts
(`skill-deterministic-extraction`, group 3). `skills/ticket-auto/SKILL.md` drops from
57,003 to 45,551 bytes. Log step names, `--from-step` values, phase names, RESUME_STEP ids
and the `detect-resume.sh` contract are unchanged. Each subcommand writes the same log lines
the prose blocks did (pinned by `lib/tests/fixtures/router-step/` and
`lib/tests/fixtures/prescan-run/`, produced by running the old blocks). `META|outcome` is
still written only by `pipeline-finalize.sh`. Other plugins unchanged.

### Added

- `lib/router-step.sh` — the single entry point the manual router uses now, and fleetd will
  use later (`fleetd-shared-router-steps`):
  - `post-spawn <PHASE>`: capture, the advisory `phase-result-parse.sh`, `verdict-recompute.sh`
    (VERIFY), and the warn-only return-completeness gate (IMPLEMENT). It runs before
    `spawn_agent_post`, which stays the router's own call.
  - `inspector <PHASE>`: calls `spawn_phase_inspector` with `|| true`, in a subshell, so it
    can never fail the step.
  - `inspector-done <PHASE>`.
  - `retro-check`: STEP_6's five conditions. It prints `NEEDS_RETRO`/`DRIFT`/`RETRO_REASONS`.
    `--no-drift-log` is for a caller that writes `META|drift` itself.
- `lib/prescan-run.sh gate|done` — the prescan gate around the `ticket-prescan-agent` spawn,
  which stays in the skill. `gate` skips on a late resume, walks the repos, runs the freshness
  check and the lock probe, and stops at the first stale repo. `done` judges the return by
  its `<slug>: scanned` marker. An EXIT trap is installed before the lock is acquired.
- Tests: `test-router-step.sh`, `test-prescan-run.sh`. The second one kills the gate while it
  holds the lock to prove the lock is released.

### Changed (behaviour)

- **The prescan gate now gets real paths.** The old blocks read `$REPOS_ROOT` and
  `${BASE_BRANCH}`, which are unset in a fresh Bash call. The call line now passes
  `{REPOS_ROOT}`/`{BASE_BRANCH}` from the preamble result. Expect the gate to actually walk
  repos and, for a `stale` repo, spawn `ticket-prescan-agent`. Repos are walked in sorted
  order, and the walk resumes after the last spawned repo (`--after`). A `prescan-check.sh`
  that prints nothing is now logged as an unknown status. Before, it reused the previous
  repo's status.
- **The phase inspector's assembled context now reaches the agent.** It is written to
  `INSPECTOR_INSTRUCTIONS_FILE`, and the spawn passes `INSTRUCTIONS="$(cat <file>)"`. Before,
  it lived in a shell variable that ended before `spawn_agent_pre` ran. `phase-inspector.sh`
  is now sourced by the script itself. Before, the VERIFY and PR-REVIEW blocks relied on a
  `source` from Step 0.1, which was a different shell.
- `retro-check` prints its verdict. The old block set `NEEDS_RETRO` without echoing it.

### Removed

- Seven prose-grep tests in `test-pipeline-phases.sh` (prescan late-resume / stale-only /
  content-judged success, retro conditions 1–3 and #149/#318). Their behaviour is now
  asserted against the scripts.

## 0.106.0 (2026-11-10)

ticket-pr-review's and ticket-pr-iterate's deterministic bash moves into four tested lib
scripts (`skill-deterministic-extraction`, group 2). Log step names, `--from-step` values,
phase names and verifier ids are unchanged; each script writes the same log lines the prose
did (pinned by `lib/tests/fixtures/pr-review/`). Other plugins unchanged.

### Added

- `lib/pr-merge-gate.sh` — Step 6b as one fail-closed script: `merge_blocked_reason`, then
  `gh pr checks --json name,state,bucket` (checkless PR passes; any other `gh` failure,
  non-array output or a bucket outside pass/skipping blocks), then `conflict-marker-scan.sh`
  (a failed `git diff` blocks), then the REST squash merge. Posts each refusal as a PR
  comment. Exit 0 merged, 3 not merged, 4 merge call failed.
- `lib/pr-review-transition.sh` — Step 6a: one `flow-run.sh` call, trigger from
  `uat_decide_trigger` with `--merge-pending` when the PR is left for a human (#412); exit 11
  when the verdict gate refuses.
- `lib/pr-review-comment.sh render|parse` — the findings comment, written by pr-review and
  read by pr-iterate from one file. `parse` uses the latest review comment, so a re-reviewed
  PR no longer feeds every earlier round's rows to the iteration.
- `lib/plan-append-review.sh next|append` — pr-iterate Steps 3–4: iteration number and guard,
  then an atomic (temp file + `mv`), idempotent append of the `## PR Review #N` section.
- Tests: `test-pr-merge-gate.sh` (mock `gh`), `test-pr-review-transition.sh` (stub
  `flow.sh`), `test-pr-review-comment.sh`, `test-plan-append-review.sh`.

### Changed

- `skills/ticket-pr-review/SKILL.md` 25,798 → 19,700 bytes (547 → 361 body lines). It now
  fits the 20 KB ceiling, so its `# exception:` baseline entry is gone.
- `skills/ticket-pr-iterate/SKILL.md` 10,707 → 9,901 bytes.
- Steps 6a and 6b source the ticket env file before calling the scripts, so `AUTONOMY`,
  `MERGE_POLICY` and `UAT_POLICY` reach the merge rule. The old fences relied on variables a
  fresh Bash call did not have, and an empty `AUTONOMY` never blocks a merge.
- The Step 6a/6b prose-grep tests in `test-pipeline-phases.sh` became behavioural tests in
  the two new test files.

## ticket-planner 0.35.3 (2026-11-10)

The planner skill's deterministic bash moves into tested library functions
(`skill-deterministic-extraction`, group 1). Behaviour is unchanged: every halt prints
the same bytes (pinned by `lib/tests/fixtures/halt-goldens/`), and no log step,
phase name or `--from-step` value changes. ticket-auto-pipeline unchanged.

### Changed

- `skills/ticket-planner/SKILL.md` 60,867 → 44,852 bytes (1,151 → 790 body lines).
- Steps 2a/2b (flag parsing, validation, persistence) are now `planner_flags_parse` and
  `planner_flags_persist` in the new `lib/planner-invocation.sh`.
- The dispatch loop's halt blocks (create gate, Consensus readiness, Crosscheck,
  Specify decisions, ADR gate, stop condition) are one `planner_dispatch_gate <gate>`
  call each (`lib/planner-router.sh`): rc 0 proceed, 3 halted (exit 0), 1 error.
  Step 1a0 folds into step 1's `pre` gate.
- Refinement's post-loop gate/report is `planner_refinement_finish`
  (`lib/planner-refinement.sh`).
- Plan mode's intent idea line is `planner_intent_idea` (`lib/planner-intent-gate.sh`).

### Tests

- New: `test-planner-invocation.sh`, `test-planner-dispatch-gate.sh`.
- `halt-fixtures.sh` calls the functions instead of keeping copies of the SKILL.md
  blocks; `test-skill-arg-substitution.sh` Test 2 and `test-planner-config-durability.sh`
  check the library instead of SKILL.md prose.

## 0.105.0 (2026-11-10)

`wiki-maintenance`'s errata-fix and ADR-decision text moves to two references
(`skill-progressive-disclosure`, group 9). Relocation only: no step changes what it does.

### Changed

- `skills/wiki-maintenance/SKILL.md` 28,838 → 25,155 bytes. Moved verbatim:
  - Step 2b's body (gap-type table, new-file frontmatter, `verified_at` refresh) to
    `references/errata-fix.md`. Step 2b reads it only when Step 1 found unresolved errata, or when
    Step 2.6 has a `source=wiki` or `source=prescan` correction to incorporate.
  - Step 2.5c's "Decisions-section findings (adr-governance-gate)" verdict routing to
    `references/adr-decisions.md`. Read only when a surviving finding comes from a Decisions section.
  - If `skill-ref.sh` exits non-zero, the skill logs `META|reference-missing|fail` and leaves the
    work for the next run: errata and corrections stay in place, Decisions findings are skipped.
- Deviation from the task list: task 9.1 planned one `references/wiki-templates.md` read at the
  step that writes a wiki page. Step 2.5c writes pages on most runs (ticket-document writes an
  `ai-context.md` just before), so that file would be read on most runs. Evidence from 97 local
  pipeline logs with a MAINTENANCE phase: 52 of 58 `errata-count` heartbeats found no unresolved
  errata, and 1 of the 44 MAINTENANCE runs since the ADR gate shipped logged a MAINTENANCE
  `adr-gate` verdict. Step 2.5c's other text, Step 2c, Step 2.6 and the Step 0 / Step 4 lock wiring
  stay inline.
- Prompt context (`wiki-maintenance` manifest): 101,060 → 97,377 on a run with neither condition
  (−3,683). An errata run carries 100,496 (−564), a Decisions run 99,318 (−1,742), and a run with
  both 102,437 (+1,377). New `wiki-maintenance:conditional` row 5,060.
- `prompt_manifests[wiki-maintenance]` lists both references directly after SKILL.md, so the
  `wiki-maintenance` skill fingerprint changes.
- `lib/tests/test-skill-references.sh`: new `test_wiki_errata_adr_conditions`. No existing test
  pinned the moved text; the `test-wiki-lock.sh` wiring checks are untouched.
- `docs/skills/wiki-maintenance.md`: reference paragraph and two diagram branches.

## 0.104.0 (2026-11-10)

`ticket-retro`'s `--post-to-github` material moves to a reference (`skill-progressive-disclosure`,
group 8). Relocation only: no step changes what it does.

### Changed

- `skills/ticket-retro/SKILL.md` 28,689 → 24,513 bytes. Moved verbatim to
  `references/github-issues.md`: Step 4's "Section: GitHub Issues" templates and all of Step 5.5
  (5.5a auth, 5.5b issue body and evidence files, 5.5c `github_retro_process`, 5.5d report). The
  `### Section: GitHub Issues` heading holds the load condition: read the reference only with
  `--post-to-github`. If `skill-ref.sh` exits non-zero, the skill warns and skips every GitHub
  operation, and the proposal is still written. Step 5.5 keeps its heading and a `Moved to` stub.
- Deviation from the task list: task 8.1 planned to move all of Step 4 into
  `templates/proposal-sections.md`. Every retro run reaches Step 4 (a clean window skips to it), so
  that file would be read on every run and grow each one by the condition text. Only the
  flag-gated text moved. The automatic retro from ticket-auto STEP_6 passes no flags.
- Kept inline: the `--post-to-github` flag description, the Step 3b.5 severity pointer, the
  "Proposal verify" block, and the Completion summary-line rules (including "omitted entirely"
  when the flag is not set).
- **Fingerprint:** the `ticket-retro` skill fingerprint changes. Its manifest lists
  `references/github-issues.md` directly after `ticket-retro/SKILL.md`.
- Context (rule 9): `ticket-retro` 28,689 → 24,513 (−4,176) on every run without the flag, which
  includes every automatic run. New `ticket-retro:conditional` 5,124. A `--post-to-github` run
  reads both files: 29,637, +948 over before.
- Tests: `test-skill-references.sh` `test_retro_github_issues_condition` checks the condition, the
  inline contracts and what the reference holds. No existing test pinned the moved text.
- The 13 pre-existing `REF-ORPHAN` warnings for `skills/ticket-retro/templates/*.md` stay. Step 3a
  loads them as `templates/{CODE}.md`; naming each one literally would add about 400 bytes to
  every run.

## 0.103.0 (2026-11-10)

`ticket-setup` Step 0.4 moves to a reference (`skill-progressive-disclosure`, group 7).
Relocation only: no step changes what it does.

### Changed

- `skills/ticket-setup/SKILL.md` 6,657 → 4,615 bytes. Moved verbatim to
  `references/project-init.md`: Step 0.4a (GitNexus context), 0.4b (existing code) and 0.4c (the
  empty-project `claude init` fallback). The `### Step 0.4` heading stays and holds the load
  condition: read the reference only if `CLAUDE.md` is missing at the project root. If
  `skill-ref.sh` exits non-zero, the skill stops and does not initialize CLAUDE.md from memory.
- Kept inline: Steps 0.1–0.3 and 0.5, the `--from-auto` skip, the Step 0.3 "Skip to Step 0.5"
  rule and the `heartbeat|project-init` line. The task's `--from-auto` condition saves nothing in
  the pipeline: ticket-appraise and ticket-reproduce call plain `/ticket-setup {ID}`. The real skip
  is "CLAUDE.md already exists", which is true for every pipeline project.
- **Fingerprint:** the `ticket-setup` skill fingerprint changes, and with it the
  `ticket-appraise` and `ticket-reproduce` manifests. Both list `references/project-init.md`
  directly after `ticket-setup/SKILL.md`.
- Context (rule 9): `ticket-appraise` 158,735 → 156,693 (−2,042), `ticket-appraise:conditional`
  34,200 → 36,841 (raised by hand with an `# allow-growth:` reason); `ticket-reproduce` 109,984 →
  107,942 (−2,042) plus a new `ticket-reproduce:conditional` 2,641. A run in a project with no
  CLAUDE.md reads both files and carries +599 bytes over before.
- Tests: `test-skill-references.sh` `test_setup_project_init_condition` checks the condition, the
  inline contracts and what the reference holds. No existing test pinned Step 0.4 text.

## 0.102.0 (2026-11-10)

`ticket-implement` rework and feedback text moves to references
(`skill-progressive-disclosure`, group 5). Relocation only: no step changes what it does.

### Changed

- `skills/ticket-implement/SKILL.md` 41,062 → 34,975 bytes. Moved verbatim:
  - `references/rework.md` (rework entry only): the Step 2.5 REMEDIATION_BRIEF integrity check
    with its `REMEDIATION_BRIEF_TRUNCATED` gate-stop, the `## Verification #{N+1}` append, the
    notes.md re-run entry, and all of Part B (the `--remediation` debugger overlay, the Rework
    rule, the heading table and the UAT Rework Context block).
  - `references/feedback.md` (feedback items only): the Step 4c mismatch comment and claude-mem
    memory, the Part 3 gap-found errata entry, and the Part 4 source mapping table and
    `append_correction` blocks.

  Each moved section keeps its heading over a `Moved to` stub.
- New "Reference files (load condition)" after the Step dispatch table. `rework.md` is read when
  Step 2.5 finds `FAIL_COUNT` > `SECTION_COUNT`, or on a `detect-path`, `checkout-branch` or
  `implement` resume while a rework is open (an `awk` over notes.md: the last `verification
  re-run #` entry comes after the last `committed` entry). Those three dispatch rows name it.
  `feedback.md` is read in Step 4c only on a complexity mismatch or a Part 3 wiki gap. A missing
  reference logs `META|reference-missing|fail` and stops.
- Kept inline: the Step 2.5 counts and branches, the outcome label and `implement-outcome`
  trigger, the `implement_tests` verifier result, the mismatch definition, the Part 3 wiki check
  and its no-gap log line, the Part 4 triggers and the no-halt rule.
- **Fingerprint:** the `ticket-implement` skill fingerprint changes.
  `prompt_manifests["ticket-implement"]` lists both references directly after SKILL.md.
- Context (rule 9): `ticket-implement` 152,514 → 146,427 plus `ticket-implement:conditional`
  10,304. A first attempt with no feedback reads 146,427 (−6,087), with feedback 150,466
  (−2,048), a rework with no feedback 152,692 (+178), and a rework with feedback 156,731
  (+4,217: the condition text and reference headers cost more than they save when both load).
- Tests: `test-persona-injection.sh` reads Part B from `rework.md`;
  `test-skill-references.sh` `test_implement_feedback_rework_condition` checks the conditions,
  stubs, resume rows, inline contracts and what each reference holds.

## 0.101.0 (2026-11-10)

`ticket-appraise-exec` complexity-specific text moves to references
(`skill-progressive-disclosure`, group 4). Relocation only: no step changes what it does.

### Changed

- `skills/ticket-appraise-exec/SKILL.md` 43,200 → 32,284 bytes. Moved verbatim:
  - `references/simple-fix-template.md` (simple only): the Step 3-Simple Completion Checklist
    requirement and the `simple-fix.md` template.
  - `references/adversarial-review.md` (complex only): the Step 3.6 reviewer prompt and the
    Approach review block appended from round 3 on.
  - `references/verification-plan.md` (complex only): the Step 3.7 inputs, derivation steps A–E
    and push-back triggers. Its override sentence now says "the same schema as SKILL.md Step 3.7"
    instead of "below".

  Each moved section keeps its heading over a `Moved to` stub.
- New "Reference files (load condition)" in Step 3. A simple ticket reads the simple-fix template
  before writing `simple-fix.md`. A complex ticket reads the adversarial prompt before Step 3.6 and
  the derivation before Step 3.7, also on a `--from-step create-artifact` or `verify-plan-derived`
  resume, which skips Step 3 (both dispatch rows name the references). A missing reference logs
  `META|reference-missing|fail` and stops.
- Kept inline: round awareness and the `ADVERSARIAL_BLOCKED` gate, the MANDATORY keep-going rule,
  the verdict records, the notes.md `## Verification Plan` schema (`**Derived by:**`,
  `### Per-Criterion Verification`, read by `vplan-parse.sh`), the Role Scope Registry write, the
  Step 3.7 heartbeats, Steps 3.4, 3.5, 3.8 and the Step 5 comment template.
- **Fingerprint:** the `ticket-appraise-exec` skill fingerprint changes.
  `prompt_manifests["ticket-appraise-exec"]` lists the three references directly after SKILL.md.
- Context (rule 9): `ticket-appraise-exec` 138,336 → 127,420 plus
  `ticket-appraise-exec:conditional` 14,328. A simple ticket reads 129,655 (−8,681), a
  complex ticket 139,513 (+1,177: the condition text and reference headers cost more than
  the simple template it skips).
- Tests: `test-skill-references.sh` `test_appraise_exec_complexity_condition` checks the
  condition, the stubs, the resume rows, the inline contracts and what each reference holds.

## 0.100.0 (2026-11-10)

`ticket-verify` mode variants and report templates move to references
(`skill-progressive-disclosure`, group 3). Relocation only: no step changes what it does.

### Changed

- `skills/ticket-verify/SKILL.md` 81,469 → 70,732 bytes. Moved verbatim:
  - `references/build-only.md`: the Step 2 build-only variant, Step 4c and the build-only
    diagnostics of Step 7a.
  - `references/live-backend.md`: the Step 2 live-backend variant, Step 4c-live and the
    live-backend diagnostics of Step 7a.
  - `references/templates.md`: the Step 6 pass report, the local PASS, UAT PASS and UAT BLOCKED
    comments, the Step 7b failure report, the Step 7d VERIFY_EXHAUSTED comment and the Step 7e
    FAIL comment.

  Each moved section keeps its heading over a `Moved to` stub. The two 7a pointer sentences now
  name "SKILL.md Step 7a" instead of "above".
- New Step 1f is the mode condition. In `build-only` mode the agent reads `build-only.md`, in
  `live-backend` mode it reads `live-backend.md`, and in `browser` mode it reads neither. It reads
  the file before Step 2 and before a `--from-step` resume re-enters Step 4c or 4c-live. A resume
  skips Step 1e, so Step 1f takes the mode from the latest `VERIFY|load-context|done|…mode=` log
  line. A new "Report templates" condition in Step 5 reads `templates.md` before the Step 6 or
  Step 7b report, also when Step 7 is reached directly. A missing reference logs
  `META|reference-missing|fail` and stops. The `execute-steps` dispatch row names both mode
  references.
- Kept inline: Step 1e detection, Step 1.6 (live-backend runs it too), the Step 4/4b/6/7f headings,
  the REMEDIATION_BRIEF (7c, byte-identical), the `write_verifier_result verifier=build_only|live_backend`
  lines, the checkpoint-resume contract, `No test user found`, the PR-open block with its PR body
  (a REQUIRED `record_pr_created` block), every `flow-run.sh` call, the notes.md records and the
  plan-artifact `## Verification #` section.
- **Fingerprint:** the `ticket-verify` skill fingerprint changes. `prompt_manifests["ticket-verify"]`
  lists the three references directly after SKILL.md, so they are hashed on every run.
- Context (rule 9): `ticket-verify` 199,469 → 188,732 plus `ticket-verify:conditional` 16,693.
  A browser run reads 193,149 (−6,320), build-only 198,692 (−777), live-backend 199,882 (+413).
- Tests: `test-verify-agent-guard.sh` scans (a) Playwright tools and (b) credentials in every
  `ticket-verify/references/*.md` too, with a fixture proving a tool named only in a reference
  fails. `test-phase-result-parse.sh` pins `build_only`/`live_backend` in ticket-verify's own
  SKILL.md. `test-skill-references.sh` checks the Step 1f and Step 5 conditions, the stubs, the
  inline contracts and a sha256 of the REMEDIATION_BRIEF block.

## 0.99.0 (2026-11-10)

`ticket-appraise` full investigation moves to a reference (`skill-progressive-disclosure`, group 2).
Relocation only: no step changes what it does.

### Changed

- `skills/ticket-appraise/SKILL.md` 66,647 → 36,841 bytes. Steps 2 (the notes.md template), 2.5
  (persona, scoring run, routing, `## Complexity` record), 2.6, 3 (3a–3f) and 3-Agent moved
  verbatim to `skills/ticket-appraise/references/full-investigation.md` (34,200 bytes). Each moved
  heading keeps its fast-path note and a `Moved to` stub, so step numbers and `--from-step` values
  still resolve.
- New Step 1.3e is the load condition: the agent runs `skill-ref.sh ticket-appraise
  references/full-investigation.md` and reads it when `FAST_PATH_ELIGIBLE=false`, when fast-path is
  active with `Exploration Depth` `quick-scan`, on a `--from-step` resume into a moved step, and
  before Resume mode re-runs Step 2.5. A missing reference logs `META|reference-missing|fail` and
  stops. An eligible fast-path run never loads it.
- Kept inline because the fast path needs them: the Step 2.5 scoring rubric (axis table,
  threshold, Reversibility triggers; Step 1.3c and Step 2.8 use it, and `ticket-retro`'s
  complexity-drift template cites it) and the Step 2 Open Questions tagging rule. No
  `complexity-rubric.md`, `prior-art.md` or `verifier-prompts.md` split: prior art and the Explore
  prompt share the full-investigation condition, and the claim-verifier prompt (Step 3.5) is shared.
- **Fingerprint:** the `ticket-appraise` skill fingerprint changes. `prompt_manifests
  ["ticket-appraise"]` lists the reference directly after SKILL.md, so it is hashed on every run.
- `scripts/check-skill-size.sh` rule 9: `references/` and `templates/` manifest entries total under
  `<manifest>:conditional` instead of `<manifest>`, both ratcheted. `ticket-appraise` is now 158,735
  (was 188,541) plus `ticket-appraise:conditional` 34,200.
- Tests repointed: `test-persona-injection.sh` slices Steps 2.5, 3 and 3-Agent from the reference
  with `_section_ref`, and its selector-call and `PERSONA_DEBUG` scans read a skill's references
  too; `test-wiki-route.sh` check 10 looks for `wiki-route.sh` in the reference and for
  `${#REPOS[@]}` in both files. `test-skill-references.sh` gains a check that the condition covers
  `quick-scan`, `--from-step` and Resume mode, and that the rubric and tagging rule stay inline.

## 0.98.0 (2026-11-10)

`references/` convention checks and test helpers (`skill-progressive-disclosure`, group 1: the
convention slice). No SKILL.md moves yet and no skill fingerprint changes; this lands the checks
the per-skill groups rely on.

### Added

- `lib/tests/test-skill-references.sh` (registered in `make test-lib`, and in
  `scripts/select-tests.sh`'s every-plugin list): for each `skills/*/references/*.md`, SKILL.md
  names the literal path, carries a conditional read line that calls `skill-ref.sh`, never reaches
  a reference through `${CLAUDE_PLUGIN_ROOT}` or a `~/.claude/skills/<skill>/` path, puts that line
  before the first `Moved to references/<file>.md` stub, and (ticket-auto-pipeline) lists the
  reference in every `prompt_manifests` entry that lists the SKILL.md, directly after it. Proven on
  fixtures; the repo has no `references/` files yet.
- `lib/tests/skill-text.sh`: shared `_section` and `_section_ref <skill>/references/<f>.md
  <start-re> [end-re]` heading-slice helpers, resolved from the source tree.
  `test-persona-injection.sh` now uses it.
- `test-dispatch-table.sh` checks `prompt_manifests` in the source tree: known label prefix,
  `plugin:`/`lib:` files exist, and a reference entry is exactly
  `plugin:skills/<name>/references/<f>.md` and exists.
- `test-skill-fingerprint.sh`: a reference entry is hashed in manifest order, editing it moves only
  its own skill's sha256, and a missing reference or a prefix typo yields `unresolved`.

### Changed

- Root `CLAUDE.md` describes the conditional-read phrasing for references.

## ticket-planner 0.35.2, fleet-controller 0.46.8, grill-me 0.5.2, knowledge-curator 0.2.18 (2026-11-09)

Skill prose dedupe, sub-PR 3g (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): the last slice, covering the four plugins outside ticket-auto-pipeline (unchanged at
0.97.0). SKILL.md text that the plugin's own docs, README or CLAUDE.md already carry is deleted;
durable explanation that only lived in a SKILL.md moves into the plugin's docs. Runtime procedure
and every bash block stay. 46,525 bytes removed across nine skills.

### Changed

- **ticket-planner** `SKILL.md` 95,244 → 60,867 bytes (−34,377). The Crosscheck and Refinement
  explanations, the headless `--answers` reference (stop reasons, bindings, intake and Q&A exit
  codes), the full flag table, the `--accept` background and the cross-plugin validators table
  move to `docs/ticket-planner.md` (new sections: Plan and resume flags, Accepting a genuine
  Crosscheck finding, Crosscheck, Refinement, Contracts § 6 Cross-plugin validators, Headless
  use). `## State and Resume` is deleted (the docs carry it). Contracts, Determinism Boundary and
  Configuration become short pointers that keep the read-once-at-parsing and earliest-stop rules.
  Re-planning details keeps only the rules step 6 applies. Implementation steps are unchanged.
  README and CLAUDE.md links to `SKILL.md#headless-use---answers` now point at the docs.
- **fleet-controller** `skills/fleet-controller/SKILL.md` 16,923 → 9,277 (−7,646): Detection
  Rules, Escalation Path, Configuration, Scheduling, Output and Owned Worker Lifecycle are deleted
  (README.md/CLAUDE.md own them); the frontmatter description no longer states an engine count.
  `fleet-env-check` 5,284 → 4,889 (−395) stops restating the script's Note column;
  `fleet-features` 6,300 → 6,050 (−250) drops the JSON field list.
- **grill-me** `SKILL.md` 16,933 → 14,436 (−2,497): Non-interactive mode, Determinism boundary and
  Known sharp edges are deleted (CLAUDE.md and `docs/grill-me.md` carry them); the output section
  enumeration moves to `docs/grill-me.md` § Output document.
- **knowledge-curator** kc-query −603 (retune table, kept in README), kc-import −604 (historical
  label note cut to its rule), kc-capture −85, kc-sweep −68.
- `test-planner-body-template-humanizer.sh` now pins `planned-ticket-body-check.sh` in the docs'
  Cross-plugin validators table, plus the SKILL.md pointer.

## 0.97.0 (2026-11-09)

Skill prose dedupe, sub-PR 3f (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): the deprecated `ticket-fleet-controller` forwarder skill is removed. It was kept "for
one release cycle" when the fleet controller moved to its own plugin (2026-07-07). Also
fleet-controller 0.46.7 (README only).

### Removed

- **BREAKING (minor):** `ticket-auto-pipeline/skills/ticket-fleet-controller/SKILL.md` (1,600
  bytes) and its generated page `docs/skills/ticket-fleet-controller.md`. `/ticket-fleet-controller`
  and `/ticket-auto-pipeline:ticket-fleet-controller` no longer resolve. Use `/fleet-controller`
  (`/fleet-controller:fleet-controller`) with the same mode names; update any cron job or script
  still calling the old name.

### Changed

- `lib/spawn-helper.sh`: `SPAWN_PLUGIN_SKILLS` no longer lists `ticket-fleet-controller`
  (`test-spawn-skill-qualified.sh` pins the list to `skills/`).
- Docs: the forwarder is gone from the skill index (`docs/skills/README.md`), the `ticket-retro`
  related-skills list, the README supporting-skills list, the plugin and root `CLAUDE.md` skill
  lists, and `plugin-overview.md` (now points at the `fleet-controller` plugin's
  `lib/fleet-*.sh`). `fleet-controller/README.md` drops its "Migrating from
  `/ticket-fleet-controller`" section.
- `scripts/skill-size-baseline.tsv`: the forwarder's entry is dropped.

## 0.96.10 (2026-11-09)

Skill prose dedupe, sub-PR 3e (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): the support skills drop 29,166 bytes. Deletion and compression only, apart from two
moves to the file that owns the content: the guidance-extractor detection patterns now live in
the `PHASEINSPECT` heredoc in `lib/phase-inspector.sh`, and the retro error-event field catalogue
is a header comment in `retro.sh`. The skill fingerprints change, including all six
`prompt_manifests` entries that list `ticket-flow/SKILL.md`. This is intended.

### Changed

- `lib/phase-inspector.sh`: the injected inspector instructions now carry, for each of the five
  patterns, its detection logic and evidence-format template. `trivial_pass` uses the
  `criteria_total == 1` wording that matches `lib/inspect-verifiers.sh`. `test-phase-inspector.sh`
  asserts them.
- `guidance-extractor/SKILL.md` 15,735 → 8,633 bytes (−7,102). Input Context, Detection Patterns,
  Verdict Computation, Output and Adding New Detection Patterns are gone (owned by the heredoc).
- `ticket-flow/SKILL.md` 13,582 → 7,322 bytes (−6,260). The States, Labels, Transitions, Epic
  acceptance and Preconditions tables are replaced by a pointer to `workflow.json` and a `jq`
  one-liner. Verdict gate is cut to the caller contract; the `#verdict-gate` anchor stays.
  `docs/label-audit.md` citations of the old legend are annotated and a dated addendum records the
  re-run grep.
- `wiki-maintenance/SKILL.md` 33,261 → 28,838 bytes (−4,423). Steps 2.5e, 3, 3.5 and 4 point at
  `docs/glossary-schema.md`, `wiki-check.sh` and `wiki-lock.sh` instead of restating them; Notes
  keeps only the two rules stated nowhere else.
- `ticket-prescan/SKILL.md` 24,034 → 21,699 bytes (−2,335). The heartbeat list (every event is
  written inline) and the standalone-sweep prose (owned by `prescan-sweep.sh`) are cut.
- `ticket-retro/SKILL.md` 29,954 → 28,689 bytes (−1,265). The severity table (owned by
  `github_retro_map_severity`) and the 3a.5 field list (now the `retro.sh` header) are gone.
- `ticket-audit` −459 and `ticket-audit-exec` −1,339 bytes: duplicate Step 2 checks, the repeated
  5c steps, the run-1 summary repeat and the phase diagram are gone.
- `nav-hints` −945, `skill-docs` −169 (the skill list is now a `find` glob), `ticket-persona-refresh`
  −768 (the `Co-Authored-By` commit examples are gone), `ticket-reproduce` −229, `ticket-appraise-exec`
  −21 bytes.
- `app-knowledge/SKILL.md` 5,197 → 1,346 bytes (−3,851) is now a skeleton: environments
  placeholders, the `## Role Scope Registry` marker and the append contract. Project data lives only
  in the host's runtime copy (`~/.claude/skills/app-knowledge/SKILL.md`), which this release does
  not touch. `install.sh` no longer offers to archive that copy. `ticket-reproduce` and
  `ticket-appraise-exec` now say the file may be empty.
- Client ticket IDs are gone from every skill this release edits.

## 0.96.9 (2026-11-09)

Skill prose dedupe, sub-PR 3d (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): implement, PR review, PR iterate and gate reconcile drop 15,042 bytes. Deletion and
compression only: no bash block, log-line template, `notes.md` heading or `**Field:**` label
changed. The skill fingerprints change. This is intended.

### Changed

- `ticket-implement/SKILL.md` 46,047 → 41,062 bytes (−4,985). The `implement-session.md` trace
  template is gone (nothing reads it). Step 4 navigation now names Grep and Read, the agent's real
  tools, instead of `smart_search`/Serena. The ADR gate, BASE_REF, commit-title, CORRECTIONS and
  Step 5.5 (#363) prose is cut to the rule.
- `ticket-pr-review/SKILL.md` 34,350 → 25,798 bytes (−8,552). Issue backstories (#359, #365,
  #366, #368, #412) are one line each; the REST-vs-GraphQL notes and Step 6a/6b bash comments
  are compressed. The `pr-review-session.md` trace stays: `ticket-pr-iterate` reads it.
- `ticket-pr-iterate/SKILL.md` 12,127 → 10,707 bytes (−1,420). The unread `pr-iterate-session.md`
  trace template and the `EMITS_PHASE_RESULT=false` rationale are gone.
- `ticket-gate-reconcile/SKILL.md` 9,535 → 9,503 bytes (−32). The bare `hb-wrap.sh` call in
  Step 1 is gone: with no arguments it wrote nothing and exited 1.
- `lib/skill-preamble.md` § 8: a skill without a trace template writes no trace file.

## 0.96.8 (2026-11-09)

Skill prose dedupe, sub-PR 3c (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): the appraise family drops 7,045 bytes. Deletion and compression only: no bash block,
log-line template, `notes.md` heading or `**Field:**` label changed. The skill fingerprints change.
This is intended.

### Changed

- `ticket-appraise/SKILL.md` 70,269 → 66,647 bytes (−3,622). Step 2.1 and Step 2.8 no longer
  restate `refinement-carryover.sh` and `get_blast_radius_override`; they point at the lib headers.
  The Serena and `smart_*` navigation tiers are gone from Steps 3, 3a, 3c and 3-Agent-b
  (`ticket-appraise-agent` cannot call them); Grep and Read remain. The heartbeat list drops the
  fast-path entry (written inline in Step 1.3) and a stale `regression-verdict` entry (appraise has
  no regression check). Resume-mode numbering is fixed (no step 9 gap).
- `ticket-appraise-exec/SKILL.md` 46,003 → 43,221 bytes (−2,782). The no-op `## Step 2 — State
  already set` and the unconsumed `appraise-exec-session.md` trace template are deleted; the
  heartbeat list drops the two entries Steps 3.7 and 3.8 write inline; the Step 3.6 MANDATORY
  paragraph is cut to its rule.
- `ticket-critique/SKILL.md` 20,742 → 20,101 bytes (−641). The status and escalation rules are
  stated once; `critique-status.sh` owns them.

## 0.96.7 (2026-11-09)

Skill prose dedupe, sub-PR 3b (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): `ticket-verify/SKILL.md` drops 9,940 bytes (91,409 to 81,469; 1,492 to 1,471 body
lines). Deletion and compression only: no bash block, log-line template or REMEDIATION_BRIEF
field changed. The skill fingerprint changes. This is intended.

### Changed

- **chore(ticket-verify): closing `## Notes` section removed.** Each bullet restated a step.
  The two with no counterpart stay as one line each: "never modifies source code" in the
  introduction, and the `ADDITIONAL_FAILURES:` rule in Step 7b.
- **chore(ticket-verify): Step 1.6 rationale compressed.** The 1.6 preamble and 1.6a2 to 1.6a4
  now state the order (GC, lock, resync) and the lock's release points; the reasons live in
  `lib/verify-worktree.sh` and `lib/verify-lock.sh`. Every bash block is unchanged.
- **chore(ticket-verify): mode skips stated once.** Step 1e names which steps each mode
  skips; Step 3 keeps a one-line pointer.
- **chore(ticket-verify): heartbeat points and 1.6c prose compressed.** The heartbeat list keeps
  every `hb-wrap.sh` call and points at `pipeline-heartbeat-format.md`; Step 1.6c points at
  `lib/seed-apply.sh` for its rules.
- **chore(ticket-verify): duplicate checkpoint paragraph removed** in Step 4b.
- **chore(ticket-verify): second `### 7d` renamed `### 7d2`** (Record in notes.md). `7f` is cited
  by `agents/ticket-verify-agent.md`, so later steps keep their numbers.

## 0.96.6 (2026-11-09)

Skill prose dedupe, sub-PR 3a (`skill-prose-dedupe`, change 3 of the skill-size reduction
programme): `ticket-auto/SKILL.md` drops 3,501 bytes (60,504 to 57,003; the gated body went
from 57,941 to 54,687 bytes and 1,109 to 1,076 lines). Deletion and compression only: no bash
block, log-line template or routing rule changed. The skill fingerprint changes. This is intended.

### Changed

- **chore(ticket-auto): one statement of the agent-isolation rule.** The `Agent`-not-`Skill`
  rule now lives only in "CRITICAL — Agent isolation requirement" and the "Agent spawn template".
  The "Self-check after each spawn" checklist and the Dispatch Loop's "`Skill` tool is BANNED"
  paragraph are gone; the Dispatch Loop keeps a one-line cross-reference.
- **chore(ticket-auto): Auto-merge logic points at `lib/auto-merge.sh`.** The six-rule list
  restated the script's header. The invocation block is unchanged.
- **chore(ticket-auto): Router invariants cut from 8 to 3.** Invariants already stated in the
  introduction or the spawn template are replaced by a pointer; the two observe-only parser
  invariants are merged into one. `## Step trace` is unchanged.
- **chore(dispatch-table): no Type column, no alias row.** `gen-dispatch-table.py` renders
  `| RESUME_STEP | Action |` and folds an alias step onto its target's row
  (`` `STEP_2_5` / `STEP_3` ``), since `detect-resume.sh` can still emit `STEP_3`. The unused
  `table_type` field is removed from `dispatch-table.json`; `STEP_3`'s `alias_of` entry, which
  fleetd reads, stays. `test-dispatch-table.sh` is retargeted and gains a test for the new shape.
- Stale `SKILL.md` line citations in `fleet-controller/fleetd/orchestration.py` and
  `phase_dispatch.py` comments now cite headings (comments only, no fleet-controller release).

## 0.96.5 (2026-11-09)

### Fixed

- **`derive_failure_phase` (`lib/exit-path.sh`) could fail a direct
  `set -euo pipefail` caller (#656).** The last-failing-verifier lookup fed
  `grep | tac` into a `while` loop that `break`s at the first FAIL/BLOCK; on a
  log larger than a pipe buffer `tac` then died of SIGPIPE and the caller
  exited 141 with no output (10 of 10 runs on a 4,000-result log). The loop now
  reads a here-string. The two fallback lookups (last `|fail|` bracket, last
  running phase) also failed such a caller whenever their `grep` matched
  nothing; they now end in `|| true`. The one production caller,
  `fleet-controller/lib/run-score-export.sh`, captures the result with `$(...)`,
  where bash turns errexit off, so it was not affected; the CLI and any future
  direct caller were. Two regression tests in `lib/tests/test-exit-path.sh`.

## knowledge-curator 0.2.17 (2026-11-09)

### Fixed

- **`kc-render.sh` exited silently with code 141 about one run in fifty under
  parallel load.** The NEXT-box lookup fed `echo "$SORTED"` into a `while`
  loop that `break`s on the first unblocked row; when the loop stopped reading
  before `echo` finished, the writer took SIGPIPE, and `pipefail` + `set -e`
  ended the render with no output. The loop now reads a here-string. Same
  class as #644, but with `while … break` as the early-exiting reader, which
  `scripts/check-grep-q-pipe.sh` does not look for. Reproduced as 4 of 200
  runs of `test-kc-render.sh` at 32-way parallelism before the fix.

## Repo tooling (2026-11-09, path-aware CI) — no plugin release

### Changed

- **A PR's CI runs only the tests its change needs (next.md Step 17, item 4).**
  A new `changes` job runs `scripts/select-tests.sh --base HEAD^1` on the PR's
  merge commit and hands the result to the shards as `TEST_ONLY`. A plugin
  change runs that plugin's tests, the tests of the plugins that depend on it,
  and the two tests that scan every plugin (`test-fleet-features.sh`,
  `test-diagram-drift.sh`). The dependency map, found by grepping each
  plugin for paths into the others, is: ticket-auto-pipeline → fleet-controller,
  ticket-planner, grill-me and `scripts/tests`; fleet-controller →
  ticket-auto-pipeline, ticket-planner and `scripts/tests`; ticket-planner →
  `test-ticket-create.sh` only; grill-me → ticket-planner;
  knowledge-curator → nothing. A change outside the plugin directories
  (`.github/`, `scripts/`, `Makefile`, `docs/`, the root `README.md` or
  `CLAUDE.md`, a new directory) runs everything. A change to root-level notes
  only (`CHANGELOG.md`, `next.md`, …) runs no unit test. On the real Makefile
  that is 9 of 265 commands for a knowledge-curator change, 65 for a
  ticket-planner change, 71 for grill-me, and nearly all for ticket-auto or
  fleet-controller. The `otel` job runs only when fleet-controller is
  selected. Push to `main`, the schedule and a manual run take everything.
  Selection happens inside steps, never with a `paths:` filter or job-level
  `if:`, so every check, `ci-ok` included, reports on every PR.
- **Nightly full run** at `7 0 * * *` UTC (02:07 SAST), plus
  `workflow_dispatch`. When the scheduled run fails, the `nightly-issue` job
  runs `scripts/ci-nightly-issue.sh`: it files one "Nightly CI failed on main"
  issue labelled `ci-nightly` in the agent-handoff shape
  (`github_issue_body_template` + `github_issue_create`), or comments on the
  open one, so failures do not pile up as new issues.
- **`concurrency`**: a new push to a PR cancels that PR's older run; runs on
  `main` are never cancelled.
- **`scripts/run-tests.sh --only LIST`** (or `TEST_ONLY`) keeps the commands
  whose test file is under a `dir/` entry or equals a file entry, before the
  shard split, so shards balance the subset. `all` keeps everything; `none`,
  or a selection that matches nothing, exits 0 without running anything.
## Repo tooling (2026-11-09, CI test times) — no plugin release

### Changed

- **`test-planner-draft-readiness-gate.sh` is three files and ~2.4x faster
  (next.md Step 17, item 3 follow-up).** It was the slowest file on CI
  (263–274s; 67–81s locally) and set the slowest shard's wall time. The
  compose memo the draft-readiness loop suites use is now its own sourced
  file, `draft-readiness-compose-memo.sh`, shared by both harnesses; it cut
  the gate file from 81s to 29s locally. The eight scenarios are split over
  `test-planner-draft-readiness-gate-{flow,block,recover}.sh` (scenarios 1–3,
  4–5, 6–8; 9.7s / 11.6s / 12.8s locally) with the setup and stub agents in
  `draft-readiness-gate-harness.sh`. Scenario bodies are moved unchanged. The
  scenarios ran in one sequence, so `block` and `recover` start with
  `_gate_prelude`, one clean first run that reaches the state their first
  scenario expects. Checks: 27 before, 34 after (the same 27, a prelude check
  in two files, the side-effect check and the done-line check in each file).
  All three also pass with the memo off (`LOOP_TEST_COMPOSE_MEMO=0`).
- **`scripts/test-durations.tsv` is re-seeded from CI times** (the four
  `test-results-shard-K` artifacts of the `main` push run for 070e91a), so
  the shard split balances the files that run ~4x their local time on CI
  (the planner draft-readiness suites) instead of ~1.9x. The three new gate
  files have no CI time yet; each gets its local time × the unsplit file's
  CI/local ratio (263.3s / 81.0s), 31.5s / 37.7s / 41.6s. A command missing
  from the file would otherwise get the median, 2.2s.
  Predicted shard loads (serial CI seconds): 981.0 each with the unsplit
  file, 942.9 each after the split. The slowest single file is now
  `test-planner-draft-revise.sh` (268–355s on CI).

### Fixed

- **`update-test-durations.sh` writes a CI runner's checkout root as
  `{ROOT}`.** It replaced only this checkout's root, so the seven
  `CLAUDE_SKILLS_LIB="<root>/..."` commands from a CI artifact kept
  `/home/runner/work/...` and never matched: they were weighted by the
  median. An absolute path is now cut at its first top-level directory of
  the repo.

## Repo tooling (2026-11-09, CI shards) — no plugin release

### Changed

- **CI runs the unit tests in 4 parallel shards (next.md Step 17, item 3).**
  `.github/workflows/test.yml` is now four kinds of job: `gates` (lint,
  fmt-check, generated, test-registration, skill size, the langfuse boundary
  grep, the ADR fixture check), `tests` (a 4-shard matrix, `fail-fast: false`,
  `TEST_JOBS=4`, logs uploaded on failure), `otel` (the real-SDK exporter
  tests) and `ci-ok`, which passes only when every other job passed — the one
  stable check name to require on `main`. Install steps live in
  `.github/actions/install-deps`. Measured on PR #651: the CI run took 5m00s
  (it was ~18 min). Gates took 2m25s and the slowest shard 4m51s.
- **`scripts/run-tests.sh --shard K/N`** (or `TEST_SHARD=K/N`) runs one shard
  of the command list. Shards are balanced by longest-processing-time-first
  greedy assignment over measured times; a command with no measured time gets
  the median. The split is deterministic and shards 1..N run every command
  exactly once. `--list` prints the commands a run would start, without
  running them. Without `--shard`, a run is unchanged apart from start order.
- **`scripts/test-durations.tsv` replaces `scripts/test-slow-first.txt`** as
  the one source of test times: it sets the start order (longest first) and
  the shard split. `make test-durations` re-measures the suite and rewrites
  it (`scripts/update-test-durations.sh`); `make test-durations
  RESULTS="..."` rebuilds it from existing `results.tsv` files, such as the
  `test-results-shard-K` artifacts every CI shard uploads. `results.tsv` now
  records tenths of a second. `make print-test-targets` gives CI the target
  list, so it is not repeated in the workflow.

### Fixed

- **Four ticket-auto-pipeline tests no longer share `/tmp/test-repos-root`.**
  `test-planner-artifacts.sh`, `test-appraise-exec-planned.sh`,
  `test-planned-body-check.sh` and `test-gate-no-template.sh` each
  `rm -rf "$REPOS_ROOT/.ticket-auto"`, so two of them running at once broke
  each other (the new start order made that happen locally). They also took
  any inherited `REPOS_ROOT`, so a run from a shell with a real one set
  deleted that tree's `.ticket-auto`. Each now uses its own `mktemp -d` root,
  removed on exit.

## fleet-controller 0.46.6 (2026-11-09)

fleet-controller 0.46.6 (GitHub #648).

### Fixed

- fleetd's tests no longer run the installed `~/.claude/skills` copies.
  `gate_hold.py` (two sites) and `orchestration._flow_script` each fell back
  to `~/.claude/skills/ticket-flow/flow.sh` when the lib dir had no sibling
  `skills/`; one `test_gate_hold.py` case really ran the installed `flow.sh`
  and left a lock under `~/.claude/skills/ticket-flow/locks/`, and tests with
  no lib dir loaded the installed `~/.claude/skills/lib`. The three fallbacks
  are now one resolver, `phase_dispatch.ticket_flow_script`, which reads
  `FLEET_TICKET_FLOW_SH` first (a path; unset keeps the production order).
  `fleetd/tests/_hermetic.py` points `HOME`, `TICKET_FLOW_LOCK_DIR`,
  `REPOS_ROOT`, the pipeline log dir and the libs at scratch or this checkout
  for the five fleetd modules that shell out to ticket-auto-pipeline.
  Regression: `test_flow_sh_hermetic.py`.

## Repo tooling (2026-11-09, later) — no plugin release

### Changed

- **Tests stay out of the developer's real state (GitHub #645).** grill-me's
  hold, seal, render and score tests and the planner intent-gate test unset
  `CLAUDE_CODE_SESSION_ID`, so a run inside a Claude Code session no longer
  registers `/tmp` work dirs in `~/.local/state/grill-me/telemetry/sessions/`
  (whose Stop hook then wrote into dirs a running test was snapshotting — a
  local-only flake). `scripts/run-tests.sh` also runs every test command
  under `env -u CLAUDE_CODE_SESSION_ID`; a test that sets its own id keeps
  it. Stale `/tmp/...` lines already in those marker files are harmless and
  can be deleted.
- **The slowest test files are faster (next.md Step 17, item 2).**
  `test-planner-draft-readiness-loop.sh` (~300s) is now four files of
  30–38s (`-rounds`, `-limits`, `-reasons`, `-regression`) sharing
  `draft-readiness-loop-harness.sh`, which memoises draft composition keyed
  on everything compose reads (`LOOP_TEST_COMPOSE_MEMO=0` turns it off);
  52 → 55 assertions. With `test-env-check.sh` (97s → 1s, 0.96.1) and
  `test_supervisor.py` (146s → 36s, fleet-controller 0.46.4), no test file
  takes more than ~40s locally.

## 0.96.4 (2026-11-09)

ticket-auto-pipeline 0.96.4 (GitHub #647).

### Fixed

- `pipeline-postmortem.sh` reads its state root from `POSTMORTEM_STATE_DIR`
  (default unchanged: `~/.claude/state/ticket-auto/postmortem`) and resolves
  its helper libs from `CLAUDE_SKILLS_LIB` first, like `gate-check.sh`.
  `test-pipeline-postmortem.sh` now keeps all post-mortem state in a scratch
  dir, so it no longer writes `.rate.lock` into the developer's real
  `~/.claude/state` or reads the real hourly rate marker. It also puts a `gh`
  stub first on `PATH`: on a machine where `gh` was logged in, the two
  `POSTMORTEM_FILE_ISSUES=true` cases could reach a real `gh issue create`
  against this repo (none was ever filed). New test: nothing lands under
  `$HOME` and the rate lock lands under `POSTMORTEM_STATE_DIR`.

## ticket-auto-pipeline 0.96.3, ticket-planner 0.35.1, fleet-controller 0.46.5, grill-me 0.5.1, knowledge-curator 0.2.16 (2026-11-09)

GitHub #640.

### Fixed

- **No more `echo "$x" | grep -q` (SIGPIPE under `pipefail`).** `grep -q`
  exits on its first match; a writer still writing gets SIGPIPE and, under
  `pipefail`, the pipeline returns 141, so a real match read as a miss —
  every time for a large multi-line input, now and then for a small one on a
  loaded host. It showed up as random CI failures once `make test` ran in
  parallel. All 117 non-test sites and 977 test lines are now here-strings
  (`grep -q PAT <<<"$x"`), and 15 multi-stage producers of unbounded text
  (`cat`/`jq`/`sed`/log tails) feed `grep -q` through `< <(…)`. Patterns and
  flags are unchanged. Regression tests: ~216 KB inputs with an early match
  under `pipefail` for `planner_validate_ticket`, the crosscheck contracts
  check and `audit_test_data_check`.
- **Repo tooling:** `scripts/check-grep-q-pipe.sh` (run by `make lint`) fails
  on any new `echo|printf … | grep -q` in a tracked `*.sh`, tests included.
  `scripts/rewrite-grep-q-pipe.py` is the one-off converter used for the test
  files.

## 0.96.2 (2026-11-09)

ticket-auto-pipeline 0.96.2.

### Fixed

- `vplan_parse` no longer reads a ticket that has a Verification Plan as having
  none. It tested for the heading with `echo "$text" | grep -q`; under the
  caller's `pipefail`, `grep -q` exits on its first match, the still-writing
  `echo` gets SIGPIPE and the pipeline returns 141. Every time for a large
  body, now and then for a small one on a loaded host (it surfaced once
  `make test` ran in parallel). Now a here-string. Regression test: a ~216 KB
  body with an early plan parses under `pipefail`. The other ~117 sites of the
  pattern are #640.

## 0.96.1 (2026-11-09)

ticket-auto-pipeline 0.96.1.

### Changed

- `lib/env-check.sh` reads the root of its stale jgit-lock search from
  `ENV_CHECK_JGIT_LOCK_ROOT` (default `/`, unchanged). `test-env-check.sh`
  points it at an empty scratch dir and stubs `curl`, so the file runs in ~1s
  instead of ~97s (a whole-filesystem `find` took ~7.7s per validate call).
  Two new tests cover the jgit-lock branch: none found, and a stale lock
  (over 1h) auto-cleaned (next.md Step 17, item 2).

## fleet-controller 0.46.4 (2026-11-09)

### Changed

- `test_supervisor.py` runs in ~36s instead of ~146s, same 218 tests (next.md
  Step 17, item 2). Kill tests use a 0.2s grace and wait for the worker to
  ignore SIGINT/SIGTERM before expecting a SIGKILL; fixed sleeps became polls
  for an exited (gone or zombie) worker; the CLI kill-request test sets
  `FLEET_KILL_GRACE_SECS=0`. `supervisor.py`'s fixed 1s wait after the final
  SIGKILL is now the module constant `KILL_SIGKILL_WAIT_SECS` (still 1), so
  tests can lower it. No behaviour change.

## Repo tooling (2026-11-09) — no plugin release

### Changed

- **repo tooling** — `make test` runs the test commands in parallel
  (`scripts/run-tests.sh`, `TEST_JOBS`, default `nproc`). CI's 4-vCPU runner
  used one core: the unit-test step took ~53 min of a ~55 min job. The
  Makefile is still the one list of tests (the runner reads the targets'
  recipes with `make -n`), so a new test still needs only its Makefile line.
  Each command runs with stdin from `/dev/null`, its own log file and a
  `TEST_TIMEOUT` (default 1800s); failing logs are printed in full at the end,
  with the 10 slowest commands. `scripts/test-slow-first.txt` starts the
  longest tests first. `make test-serial` keeps the one-at-a-time run.

## 0.96.0 (2026-11-09)

ticket-auto-pipeline 0.96.0, fleet-controller 0.46.3 (GitHub #635).

### Fixed
- **Token usage is counted once per assistant message.** Claude Code writes one
  transcript line per content block of a streamed assistant message (thinking, text,
  each tool call), and each line repeats the full `usage` of that message.
  `hooks/token-tracker.sh` summed every line, so a turn with four content blocks was
  counted four times. It now groups lines by `message.id` (falling back to the line
  `uuid`) and keeps the last line of each group, which carries the final
  `output_tokens`. This is the same rule `ticket-planner/lib/planner-run-telemetry.sh`
  uses. The `META|tokens` and `META|cache-tokens` line formats are unchanged.
- **fleetd observer cost estimate.** `fleetd/observer.py` added the estimated cost of
  every `assistant` stream-json frame, and stream-json repeats the message usage on
  each frame of the same message. It now adds only the cost delta per `message.id`, so
  a repeated frame adds nothing and a growing `output_tokens` adds only the growth.
  Finding thresholds are unchanged, so the runaway-cost finding now fires later than
  before for the same run.

### Note
- `META|tokens` and `META|cache-tokens` values written before ticket-auto-pipeline
  0.96.0 overstate input, output and cache tokens, roughly by the mean number of content
  blocks per message. Anything derived from them (OTel `gen_ai.usage.*`, the token-based
  cost fallback in `run-score-export.sh`, dashboards) is inflated the same way. Take care
  when you compare those values with values from this version on.

## ticket-planner 0.35.0, grill-me 0.5.0 (2026-11-08)

ticket-planner 0.35.0, grill-me 0.5.0 (GitHub #631). ticket-auto-pipeline unchanged.

### Added
- **Planner run telemetry.** Each initiative now has `telemetry/runs.jsonl` with one
  `planner_phase` record per phase attempt (start, end, wall-clock, outcome or halt code,
  agents, input/output/cache tokens) and one `planner_run` summary per invocation (furthest
  phase, stop reason and halt code, draft-readiness revise rounds, human answer rounds, phase and
  orchestrator token totals). The summary is written on completion and on every halt: SKILL.md
  step 7 opens the run with one call (`lib/planner-run-telemetry.sh begin`), and the plugin's new
  `Stop` hook (`hooks/planner-telemetry-stop.sh`) closes it when the turn ends. Time comes from
  `state.log`. Tokens come from Claude Code's own subagent transcripts, matched by the Agent
  description the skill already passes, and counted once per message id. They are `null` when no
  transcript holds them, never estimated. The ticket-auto token-tracker hooks are not reused: they
  only accept a `*-pipeline.log` target, which fleet detectors read as a live ticket pipeline.
- `ticket-planner/lib/planner-run-report.sh <INIT>` prints the phase and run tables plus
  `Timing:` and `Cost:` lines for a rehearsal's `run-record.md` (UNMEASURED where no transcript
  was found). The dispatch-rehearsal runbook's Collect step runs it.
- **grill-me run telemetry.** `grill_score` writes a `grill_round` record per scoring to
  `<work_dir>/telemetry/runs.jsonl` (wall-clock, time spent waiting for answers, tokens from the
  session transcript in the round's window, readiness and recommendation). The plugin's new
  `Stop` hook writes a `grill_session` record per invocation (sealed, waiting for answers,
  aborted, refused) with verdict, score and rounds. No SKILL.md change. Active only inside a
  Claude Code session. `lib/grill-telemetry.sh report <work_dir>` prints both tables.
- Design and record fields: `ticket-planner/docs/run-telemetry.md`. The new kinds are kept out of
  the workspace `runs.jsonl`, and a test checks that ticket-auto's readers ignore them anyway.

## Repo tooling (2026-11-08) — no plugin release

### Fixed

- **repo tooling** — the skill-size gate no longer trusts the last copy of a
  duplicated baseline row. `merge=union` keeps both copies when two branches
  change the same row of `scripts/skill-size-baseline.tsv` or
  `scripts/skill-context-baseline.tsv`; the gate used the last one, so the
  ratchet could loosen and `make skill-baseline` dropped `# exception:` notes.
  A repeated key now takes the min of its values and keeps every copy's
  comment lines. Check mode fails with `DUPLICATE: <key>`, and
  `make skill-baseline` writes one row per key. Comment lines in the context
  baseline now survive regeneration too. No custom merge driver: it would need
  per-clone config and GitHub's PR merges never run one (see `.gitattributes`).

## 0.95.0 (2026-11-08)

### Fixed
- `seed_run`'s post-run sweep could miss a `setsid` stray started just before the seeder exited,
  and the stray then kept running. The sweep scanned `/proc` once, and a process in the middle of
  `execve` reads an empty `/proc/<pid>/environ`: the kernel installs the new address space before
  it records where the environment is. A stray passes through several execs (`setsid`, `env`,
  `bash`) right as the sweep starts, which made `test-seed-run.sh` flaky on CI. The sweep now
  re-scans every 0.2s until two passes in a row are quiet. For the first
  `SEED_RUN_SWEEP_SETTLE_SECS` (default 2) a pass is not quiet while any non-zombie process of
  this user reads an empty environ. A marked process gets TERM when first seen and KILL after
  `SEED_RUN_SWEEP_GRACE_SECS`, and the sweep stops at settle + grace. A clean run now takes about
  0.2s longer. `test-seed-run.sh` strays signal readiness once their marker is visible, a new
  case builds a stray whose marker is not readable at exit, and the "nothing left" checks poll
  and clean up, so one survivor no longer fails every later case (follow-up to #625).

## 0.94.0 (2026-11-08) — fleet-controller 0.46.2

The remaining shared-`/tmp` names leave `/tmp`, and fleetd's pidfile can no longer be used to
truncate a file (#624).

### Security
- The remaining shared-`/tmp` names are gone (#624). ticket-verify's build and live-check logs go
  through `ticket-tmp.sh <ID> verify-<step>.log`. ticket-retro, ticket-audit and ticket-prescan keep
  their scratch files in the private scratch dir, the three env-check/features skills use `mktemp`,
  and `retro.sh` builds its histogram without a temp file.
- The ticket-verify lock is now per user: `VERIFY_LOCK_FILE` unset means
  `<scratch dir>/ticket-verify.lock`. A shared `/tmp/ticket-verify.lock` never coordinated two
  users anyway (another user's holder pid reads as dead, and their lock file is not writable), but
  it let any local user block every VERIFY or forge the holder info. An explicit `VERIFY_LOCK_FILE`
  is used only in a directory we own with no group/other write bit, and the lock and its
  `.holder`/`.info`/`.stop` files are refused when they are symlinks, not ours, or group/other
  writable. Lock files are created 0600 (#624).
- `lib/fence-check.sh` no longer falls back to `/tmp/<tid>-fence` when `fleet-config.sh` is not
  found; it uses the same rule as `_fleet_fence_file` (the caller's state dir, else `./logs`). Fence
  state left `/tmp` in 56b3a56, so only a planted file could ever be found there (#624).
- fleetd's single-instance pidfile moves from `/tmp/fleetd.pid` to `fleetd.pid` in the private
  per-user scratch dir (`/tmp/ticket-auto-<euid>/`, or `$TICKET_TMP_DIR`). `FLEETD_PIDFILE` and
  `--pidfile` still override it. Every pidfile is opened with `O_NOFOLLOW` and refused unless it is
  a regular file owned by fleetd's uid, not group/other writable, with exactly one link. Before
  this, a symlink or a hard link planted in `/tmp` could make fleetd truncate one of the fleetd
  user's own files. During an upgrade, a new fleetd on the default path refuses to start while an
  older fleetd of the same uid still holds `/tmp/fleetd.pid`. That check is a read-only probe;
  the legacy file is never created or written (#624).

### Fixed
- `adopt_planner_proposal` (ticket-appraise-exec, planned tickets) accepted a log path only under
  `/tmp`, so the real `$TAP_LOG` in `./logs` was refused and an adopted proposal was reported as a
  copy failure. It now takes any `*-pipeline.log` that is not a symlink and, if it exists, is ours
  and not group/other writable (#624).

## 0.93.0 (2026-11-08)

### Fixed

- **`ticket-auto-pipeline`** — the VERIFY lock is ticket-aware. The holder
  info now records the lock's owner: the process alive exactly as long as the
  invocation that took it (`FLEET_WORKER_PID` under fleetd, else the nearest
  `claude` ancestor, with its start time to catch pid reuse). When
  `verify_lock_acquire` finds a live holder for the same ticket whose owner is
  dead (a crashed attempt's orphan), it stops that holder through its stop
  file, waits a few seconds at most for the flock to free, and acquires fresh.
  It no longer waits on itself until it times out. If the owner is alive (a
  zombie VERIFY may still be serving the worktree) or unknown (an info file
  written before this change), it does not take over: it waits as before and
  writes a `META|verify-lock-self-wait|warn` line to `TAP_LOG`. A holder for
  another ticket is never signalled and still blocks as before. New helper:
  `verify_lock_held_by <TID>`. `ticket-verify` re-runs the Step 1.6a3 lock
  block on every resume past Step 1.6 (`build-plan`, or a 4c/4c-live
  `execute-steps` re-entry), so the criterion loop never runs unlocked, and
  Step 7 now releases the lock, because a login or navigation failure reaches
  it without passing Step 5 (size-neutral). fleetd and the fleet detectors do
  not read the lock's holder files, so they need no change. (#626)

## 0.92.0 (2026-11-08)

Pipeline scratch files leave shared `/tmp`, and nothing trusts a scratch file another user could have planted.

### Security
- `lib/plog.sh` recovered a missing `LOG_FILE` from a spawn-meta file at a predictable `/tmp` path and
  appended to whatever path it named, so another local user could redirect pipeline-log writes. It
  now validates `TICKET_ID` (`^[A-Za-z0-9_-]+$`), trusts the meta file only when it is a regular file,
  not a symlink, owned by the current user and not group/other writable, and accepts the recovered
  path only when it ends in `-pipeline.log`. Anything else drops the line with a stderr warning, exit 0
  as before (#619).
- Every per-ticket scratch file (env file, spawn-meta, ctx, start stamps, agent progress, the
  tool-error dedup stamp, and the stop-file/background-PID ledger fallback) moves to a private
  per-user directory resolved by the new `lib/ticket-tmp.sh`: `$TICKET_TMP_DIR` when set, else
  `/tmp/ticket-auto-$EUID`. It is created 0700 and refused when it is a symlink, not a directory, owned
  by someone else, or group/other accessible. The default depends only on the uid, so the router, its
  phase agents, the hooks and fleetd agree without being told; fleetd's
  `phase_dispatch.ticket_tmp_dir` mirrors the rule under a bash/python parity test, and
  `spawn_agent_pre` also exports the resolved dir to each agent (#619).
- Skill prose sources the env file through the new `lib/ticket-env.sh <ID>`, which sources it only
  when it passes the same ownership and mode checks. `auto-merge.sh` and `verify-worktree.sh` apply
  the same checks before reading it. The hooks also ignore a spawn-meta `LOG_FILE` that is not a
  `*-pipeline.log`, and spawn-meta files are written 0600 whatever the umask (#619).

### Changed
- `hooks/tmp-sweep.sh` sweeps the private scratch dir and, for this user's own files only and never
  through a symlink, the files earlier versions left in `/tmp` (`TICKET_TMP_LEGACY_DIR`).
- The router's agent-return hand-off file and the VERIFY `CLAUDE_LOG_FILE` move from `/tmp` to the
  workspace `./logs/` directory, next to the capture logs.
- The agent progress file now lives in the scratch dir, where both the agents and the watchdog look
  for it. Agents used to write it in `/tmp` while the watchdog read the fleet state dir.

## 0.91.0 (2026-11-08)

### Fixed

- **`ticket-auto-pipeline`** — `detect-resume.sh` no longer passes VERIFY step
  names `ticket-verify` does not know (`seed-apply`, `seed-precheck`,
  `verify-lock`, any future step) as `--from-step`. `VERIFY_FROM` is now an
  allow-list: only `build-plan` (written after Step 1.6's lock, env and seeds)
  passes through, browser steps and `checkpoint` still map to `build-plan`, and
  every other step, `load-context` included, resumes `ticket-verify` from
  Step 1. fleetd's `last_verify_checkpoint` applies the same
  mapping, with parity fixtures. `ticket-verify` SKILL.md states the
  unknown-value rule (size-neutral). (#620)

## 0.90.0 (2026-11-08)

### Fixed
- A seeder can no longer leave processes running after VERIFY's seed steps. `lib/seed-run.sh` is
  now the one runner for `seed-apply.sh` (Step 1.6c) and `seed-precheck.sh` (Step 1.6d): own
  process group, `SEED_APPLY_TIMEOUT_SECS` kills the whole group, and after every run a sweep
  kills any process carrying the run's `TICKET_SEED_RUN_ID` environment marker, which catches
  descendants that left the group with `setsid`. Strays are logged as
  `VERIFY|seed-apply|warn|` / `VERIFY|seed-precheck|warn|<n> processes survived …`. seed-apply's
  `make` targets used coreutils `timeout`, which signalled only `make` itself; a timeout is still
  logged as `exited 124` (#621).

## 0.89.0 (2026-11-08)

Verdict gate: a stale FAIL/BLOCK no longer refuses a ticket whose verifier has since passed, and
a human override of an adversarial BLOCK no longer needs a second bypass hours later.

### Fixed
- `verifier_latest_verdict` (flow.sh's verdict gate) uses one rule: the latest verdict-bearing
  record per `(verifier, phase)` pair wins. A later PASS/WARN supersedes an earlier FAIL/BLOCK.
  With no pipeline log the gate says it is unarmed (stderr, `META|verdict-gate|warn|UNARMED`,
  heartbeat) instead of skipping silently (#598, #610).
- `return-completeness-check.sh --refresh` re-checks after VERIFY and writes a fresh
  `return_completeness` result, so a FAIL from an earlier phase no longer blocks the merge (#598).

### Added
- `lib/adversarial-override.sh`: the one way to accept a plan the adversarial review BLOCKED.
  Operator-only: it refuses agent and fleetd-worker context. It writes
  `META|adversarial-override|info|reason=…`, which the verdict gate counts as WARN, plus the
  done line `detect-resume.sh` reads. A plain `EXEC|adversarial-review|done|PASS` line no longer
  clears the gate. `plog.sh` refuses to write `META|adversarial-override` and
  `META|verify-attempts-reset` (exit 3) and any PHASE/STEP/STATUS outside `[A-Za-z0-9_-]+`
  (exit 2), so a `|` or newline cannot forge the marker; `_plog` replaces `|`/CR/LF in those
  fields with `_` (#610).

## 0.88.0 (2026-11-08)

Gate reconcile, AC drift and a seeder precheck in VERIFY.

### Fixed
- ticket-gate-reconcile no longer holds a cycle whose only unprocessed comments answer the open
  questions. It records the answers, posts the amendment without `re-claim`, and passes. Bad or
  missing counts hold the ticket (`lib/reconcile-decide.sh`, #599).
- ACs added in the tracker during the gate hold now reach `context.md` and the Verification Plan,
  and VERIFY numbers its plan from the tracker list when they differ. New gate-warns:
  `AC_DRIFT_AT_GATE`, `AC_DRIFT_AT_VERIFY`, `AC_DRIFT_UNKNOWN` (`lib/ac-drift.sh`, #604).
- ticket-verify Step 1.6d runs the seeder scenarios this ticket's own seed-tool commits changed,
  twice each, under VERIFY's lock and before any criterion (`lib/seed-precheck.sh`, #601).
  Scenario names come only from the seed repo's git history, never from ticket text; each run is
  an argv list in its own process group, and a timeout kills the whole group. A failure is a
  normal verify FAIL that counts one attempt. ticket-implement checks seeders statically only.

## 0.87.0 (2026-11-08) — fleet-controller 0.46.1

VERIFY checkpoints survive a crashed attempt, and `ticket-retro` finds its lib in the plugin layout.

### Fixed
- A recorded `zombie-detected:` VERIFY close is no longer treated as a verdict when scoping
  checkpoints. `verify_attempt_lines` (`VERIFY_CHECKPOINT`, `VERIFY_FROM`, ticket-verify's skip
  list) now counts only lines after the last real `VERIFY|verify` verdict, `IMPLEMENT|implement`
  line, recorded `operator-stopped:` close or honoured control-file reset, so a crashed VERIFY
  resumes from its checkpoints instead of re-checking every criterion. An operator stop or reset
  still ends the scope, since a person intervened. fleetd's `last_verify_checkpoint` /
  `last_verify_criterion` apply the same rule, with parity fixtures (#607).
- `retro.sh` resolves its lib as `<plugin>/lib` in the plugin layout and falls back to the synced
  `skills/lib` layout. It defines `_iso_now` itself when no lib provides it, so the cursor is
  always written, and prints a stderr line on either fallback (#600).

## 0.86.0 (2026-11-08)

Phase agents read the right skill file, and a stale GitNexus index is refreshed after a ticket's PRs.

### Fixed
- Phase agents spawned by the router are told the absolute path of the plugin's own `SKILL.md`. The
  path comes from the plugin root the SessionStart sync now records in
  `~/.claude/skills/lib/.plugin-root`, else from the installed plugin cache. Agents no longer pick a
  stale `~/.claude/skills/<name>/SKILL.md` copy (#602).

### Added
- MAINTENANCE (STEP_5) refreshes the GitNexus index of every repo the ticket opened a PR in, through
  `lib/gitnexus-refresh.sh`, but only in pipeline-owned index worktrees under
  `.ticket-auto/worktrees/gitnexus/`. It fetches the PR base and checks it out detached (no hooks, no
  prompts), then runs `gitnexus analyze` detached under a `~/.gitnexus/locks` lock. It backs up the
  database and `meta.json` and restores both if analyze fails. User checkouts are never touched: they
  get one `META|gitnexus-stale` warn line naming the manual command. The STEP_5 rollup line is
  written in its own Bash call (#609).

## ticket-planner 0.34.2 (2026-11-07)

Three draft readiness and Refinement reporting fixes queued from dispatch rehearsal replays.

### Fixed
- **XSS worded without an XSS term now counts as a security finding.** "Render as text, never as
  HTML", raw HTML, HTML escaping and script tags now match the security rule, so such a finding
  can't be assumed away or drift-demoted. A response format ("returns JSON, not HTML") does not match.
- **Audit advisories survive a revision.** `MISSED` entries were read only from a spec's latest
  evaluation, so a revise round silently dropped earlier ones. They are now kept per spec and
  reported together; one the latest evaluation no longer raises is marked `(from an earlier revision)`.
- **`planner_refinement_advisory_summary` no longer prints nothing in a fresh shell.** It loaded its
  dependencies only inside a command substitution, so the manifest readers were undefined in the
  calling shell and every advisory line was lost, as SKILL.md's gate-pass step runs it.

## ticket-planner 0.34.1 (2026-11-07)

Fixes the false Crosscheck failure that halted dispatch rehearsal iter 04 (F33).

### Fixed
- **Citation resolution no longer depends on the working directory.** The linter passed its
  exclude patterns to `find` as an unquoted string, so `*/.git/*` globbed against the caller's
  working directory. With several matches `find` aborted, the error was discarded, and every
  citation read as `CITATION_UNRESOLVED`: 57 blocking findings on iter 04, whose draft readiness
  loop then reverted all 5 valid spec revisions. With one match the directory silently stopped
  being pruned. The patterns are now an array.

## 0.85.0 (2026-11-08)

Failure diagnostics: pipeline failures that were silent or mislabelled now say what went wrong.

### Fixed
- `plog.sh` no longer drops pipeline-log lines silently. With no `TAP_LOG`/`LOG_FILE` it recovers
  the path from the ticket's spawn-meta file (via `TICKET_ID`), and otherwise warns on stderr that
  the line was dropped (#605).
- `flow-run.sh` failure records now carry flow.sh's own error message (`META|flow-error` line and
  heartbeat `error_snippet`). The message is the text before flow.sh's usage block and is kept as
  valid UTF-8. Exit 1 is labelled `usage` only for real usage errors (else `flow_error`). Exit 12
  maps to `emit_replay` and 13 to `env`. flow.sh's stderr still streams to the caller (#606).
- `flow.sh` refuses to run with an unset `REPOS_ROOT`. It exits with the new code 13, a clear
  stderr message and `META|flow-refused|fail|REPOS_ROOT_UNSET`, before the from-check and before
  any write. Before, it logged a misleading `ILLEGAL_TRANSITION from <none>` and exited 1
  silently. A failed manifest write now logs `META|flow-refused|fail|MANIFEST_WRITE_FAILED` (#608).
- `spawn_agent_post`/`phase_terminal_write` no longer write a "sub-agent spawn failure" RETRO hint
  when the phase ended in a deliberate `META|gate-stop` (#611).

## 0.84.0 (2026-11-08) — fleet-controller 0.46.0

Spawn-helper hardening: the Linear key leaves the `/tmp` env file, unpaired spawn brackets are
reported, and the pipeline log path is no longer exported as `LOG_FILE`.

### Security
- **The Linear API key is no longer written to `/tmp/ticket-auto-<ID>-env.sh`** (#578). The file
  sits in shared `/tmp` for up to `TICKET_TMP_TTL_MIN` (24 h), so backups, snapshots or a `cat`
  of it could leak the key. No consumer needed it: router-spawned agents inherit the router's
  environment, fleetd workers inherit fleetd's, and `linear-api.sh` still falls back to a project
  `.env`. The `tmp-sweep.sh` SessionStart hook scrubs the key line from any env file an older run
  left behind.
- `env-check.sh --mode=full` now masks `LINEAR_API_KEY`, `GITHUB_PERSONAL_ACCESS_TOKEN`,
  `GH_TOKEN` and `ANTHROPIC_AUTH_TOKEN` to their last four characters instead of printing them.
- The sweep also removes a `.ticket-auto-<ID>-env.XXXXXX` temp file older than a minute (a
  pre-0.84.0 write killed before its rename, still holding the key), and never replaces an env
  file that a newer run rewrote while the scrub was running.
- fleet-controller 0.46.0: `SLACK_BOT_TOKEN` (`fleet-notify.sh`) and the Langfuse key pair
  (`run-score-export.sh`) now reach curl on stdin (`-H @-`) instead of argv, where any local user
  could read them in `ps`.

### Fixed
- **Pipeline log path exported as `TAP_LOG`, not `LOG_FILE`** (#575). Spring Boot maps a
  `LOG_FILE` env var to `logging.file.name`, so a `mvn test` run by a phase agent appended its
  application log to the pipeline log. `spawn_agent_pre`'s prompt prefix exports `TAP_LOG`
  and keeps `LOG_FILE` only as an unexported shell variable; fleetd (0.46.0) sets `TAP_LOG`
  on phase workers and drops any `LOG_FILE` inherited from its own environment, and the per-ticket
  env file carries `TAP_LOG` too, so a phase started by a not-yet-restarted fleetd still finds
  the log. Phase skill prose
  reads `$TAP_LOG`; lib scripts that read the path from the environment fall back
  `${LOG_FILE:-${TAP_LOG:-}}`, so older callers keep working. The spawn-meta file keeps its
  `LOG_FILE=` key. `plog.sh` now treats an unsubstituted `{LOG_FILE}` placeholder like
  `flow-run.sh` does. Restart fleetd after upgrading so it stops setting `LOG_FILE` on its workers.
- **Unpaired `spawn_agent_pre`/`spawn_agent_post` calls are reported** (#579). Spawn-meta now
  carries `CLOSED=0`/`CLOSED=1`. A pre over a still-open bracket of another phase, a post with no
  `PHASE=` that would reuse an already-closed bracket (the previous phase's), and a post whose
  `PHASE=` differs from the open bracket each write `META|spawn-unpaired|warn|`. Warn only; a
  duplicate post stays silent and idempotent, and a meta with no `CLOSED` key (fleetd's) counts
  as closed.

## 0.83.0 / fleet-controller 0.45.0 (2026-11-07)

VERIFY phase fixes: worktree creation (#591, #577) and attempt counting (#573, #572).
Also moves `fleet-controller` to 0.45.0, because fleetd's `resolve_loop_counters` must
count VERIFY attempts the same way as `detect-resume.sh`.

### Fixed
- **Verify worktree fails when implement's worktree holds the branch (#591).**
  `ensure_verify_worktree` now creates the worktree detached at `origin/<branch>` (or the
  local branch when it was never pushed), not checked out on the branch, so git no longer
  refuses with `already used by worktree`. The branch is recorded in the worktree's admin
  dir; the identity guard reads it (a detached worktree with no record, such as a manual
  `worktree add --detach` recovery, is adopted). Existing attached verify worktrees are
  still reused. `verify_served_report` prints the recorded branch plus `detached`.
- **Deleted-but-registered worktrees break `worktree add` (#577).** Both
  `ensure_verify_worktree` and implement's `ensure_worktree` run
  `git -C <repo> worktree prune` before `worktree add` (unlocking a locked stale entry for
  that path first). `release_verify_worktree`, `verify_worktree_gc`, `release_worktree` and
  `worktree_gc` prune the repo the worktree belonged to instead of running a bare
  `git worktree prune` in the caller's directory. A failed verify `worktree add` now
  includes git's own error message.
- **Duplicate terminal lines used up the VERIFY cap (#573).** New
  `verify_attempt_count` in `lib/verify-checkpoint.sh` counts attempts, not
  `VERIFY|verify|fail|` lines: lines between two attempt boundaries (`VERIFY|verify|waiting`,
  `IMPLEMENT|implement|waiting`/`done`) count once. `detect-resume.sh`,
  `verify-retry-decide.sh` and fleetd (`_verify_attempt_count`, with a bash parity test) use it.
- **Operator stop counted as a VERIFY attempt (#572).** A bracket followed by
  `META|operator-stop` is closed as `operator-stopped: <PHASE> <step>`, without the 5-minute
  zombie wait. Neither that nor a `zombie-detected:` close that detect-resume.sh wrote (and
  recorded) counts as an attempt or sets `VERIFY_LAST=fail`, so the run resumes VERIFY
  instead of re-implementing unjudged code.

### Added
- **`lib/verify-attempts-reset.sh <TID> <reason>`**, the supported operator reset. Only
  attempts after the reset point count toward the cap. It refuses an agent context, and at
  most `VERIFY_RESET_MAX` (default 2) resets are honoured.
- **Trust boundary.** Phase agents write the pipeline log directly. So resets and
  synthetic-close discounts are honoured only from the operator/orchestrator control file
  `<log>.verify-ctl`, never from log lines. A `META|verify-attempts-reset` line is audit
  only. A `zombie-detected:` close counts unless detect-resume.sh recorded its line number.
  Documented in `ticket-auto-pipeline/docs/verify-attempt-counting.md`.

## 0.82.0 (2026-10-30)

### Fixed
- **Gate reconcile no longer counts the pipeline's own appraisal comment as user feedback**
  (#568, #582). `lib/reconcile-comments.sh` matched the appraisal comment with an exact
  `**Ticket appraised**` prefix, and appraise-exec agents sometimes write `**Ticket appraised.**`.
  The comment then neither set the reconcile boundary nor was excluded, so it (and everything
  since the earlier log fallback time) showed up in `UNPROCESSED_COMMENTS` and could hold the
  gate for a spurious amendment cycle. The appraise-exec and gate-reconcile comment templates now
  carry a hidden marker (`<!-- ticket-auto:appraisal -->` / `<!-- ticket-auto:amendment -->`),
  and the script matches on it. Comments without the marker fall back to a tolerant heading match
  (case-insensitive, optional punctuation inside the bold).
- **Interactive `/ticket-auto` runs spawn the plugin's phase skills, not stale personal copies**
  (#569). `skills/ticket-auto/SKILL.md` passed bare names (`SKILL=/ticket-implement`) to
  `spawn_agent_pre`, and a bare name resolves to `~/.claude/skills/<name>` first. Every `SKILL=`
  in the router is now plugin-qualified, and `spawn_agent_pre` qualifies any bare plugin skill
  name itself (`spawn_qualify_skill`), so a regressed call site still spawns the plugin skill.
  Guarded by `lib/tests/test-spawn-skill-qualified.sh`.

## ticket-planner 0.34.0 (2026-10-30)

Draft readiness fixes from a second offline replay of a dispatch rehearsal run. No DoR fixture,
evaluator or ticket-auto-pipeline change.

### Fixed
- **A draft and its Linear-rendered ticket body now compare equal.** Linear re-renders a stored
  description (`- ` → `* ` bullets, `[x]` → `[X]`, shortened table separator rows, `\#`
  escapes, bold spans split around inline code, a blank line after a heading), so the
  carry-over's equivalence check never matched and no draft verdict was ever imported. The new
  `planner_draft_render_normalise` undoes exactly those changes before the comparison. It never
  touches words, values, inline code or fenced blocks, so a changed criterion, test-data value,
  table cell or code span still compares unequal (tested both ways).
- **Rendering no longer makes units look changed to the carry-over.** The draft-passed seed
  hashes units and sections on the same normalised text, so a demoted or accepted draft finding
  is no longer re-raised as a blocker at Refinement because Linear re-rendered its unit.
- **The carry-over skip line names the real reason** (`not-equivalent`, `accepted`,
  `no-semantic`, `equivalence-unknown` or `import-refused:<rc>`) instead of always
  `not-equivalent`.
- **A revision that contradicts a frozen section is reverted, not halted on.** The revise prompt
  now lists every section the agent may not edit (Technical Context included) as one it must
  not contradict. As a deterministic backstop, a verified blocking structural code
  (`CONTRADICTORY_REQUIREMENTS`, …) on a unit the revision changed, absent before the round,
  reverts that spec's revision (`reverted:REVISION_REGRESSION`, reason class `reverted`) and
  restores the pre-round verdict, instead of halting the gate on a finding no round can fix.
  The pre-round copy lives outside the workspace, so an agent cannot forge it.
- **Audit MISSED entries are no longer stored and ignored.** A MISSED entry that matches the
  security rule (with a known, blocking, non-structural code) becomes a blocking finding and
  takes the security path: the next revise round, else a round-limit demotion shown in the
  SECURITY warn line, pass output, halt report and epic summary. Other entries are listed as
  "Audit advisories" in the gate's pass output and halt report, and Refinement's advisory
  summary lists the real tickets' MISSED entries.
- **SKILL.md step 1e runs its Bash calls with `timeout: 600000`.** Settling a revise round
  (guards plus a Crosscheck re-run) took about 7 minutes and overran the 120 s default.

### Security
- The normaliser is conservative by construction: CommonMark fence tracking (fence character
  and length), no inline rewriting of indented lines or lines with an unpaired backtick, an
  escaped backtick never toggles inline code, `\|` and `\\` stay escaped, `**` between two word
  characters (`10**3`) stays, and a separator row is recognised only as a table's second row
  with two or more dashes per cell. Negative tests pin each of these.
- A revision-regression revert restores the spec from a copy outside the workspace and only
  while the current spec is the one the revision produced, so a later hand edit is never
  undone; stale copies are dropped at gate start and close. The Crosscheck-regression revert
  now restores from the same outside copy when it exists.
- Audit MISSED reasons are stored with control characters replaced and capped at 500
  characters before they reach a report, the revise prompt or the Refinement summary.

## ticket-planner 0.33.0 (2026-10-30)

Draft readiness gate fixes from an offline replay of a dispatch rehearsal run. No DoR fixture,
evaluator or SKILL.md change.

### Added
- **No-source decisions become visible assumptions.** When a finding needs a product decision
  that no source states, the revise agent no longer rebuts it (which demoted it to advisory and
  hid it). It picks a conservative default, writes it as a `- Assumption: <text>` row in the
  spec's `## Scope` (so it reaches the ticket body), adds or extends a criterion that tests it,
  and records `ASSUMED <id> — <what> — assumption: "<text>"`. The run stays hands-free. A new
  guard, `ASSUMPTION_INVALID`, reverts the round unless rows and dispositions match one to one,
  no assumption line appears outside `## Scope`, there are at most 3 per round of at most 40
  words without `|`, `<`, `>`, backticks or `##`, each has a testing criterion, and the finding
  is one of the round's and not a security finding. Bash assigns the new reason class `assumed`
  only for an applied round. Every assumption is listed in the pass output and in the epic's
  `## Revised by draft readiness` section.
- **Security findings are never drift-demoted at draft stage.** A finding whose code, detail,
  quote or quote_b names XSS, `innerHTML`, injection (not dependency injection), CSRF, SSRF,
  traversal, open redirect, privilege escalation, auth bypass or unsanitised/unescaped input, or
  whose detail names secrets, API keys, private keys, access tokens or leaked credentials
  (`planner_draft_security_def`, constants, not env knobs) stays blocking when the lineage
  would call it drift, so the next revise round takes it. Past the round budget it is demoted
  like any non-structural finding, but shown: a `META|draft-readiness|warn|<slug> SECURITY …`
  line, a block in the pass output and halt report, and a `Security finding (review)` line in
  the epic summary. The revise prompt marks such findings `security: yes`. The rule errs
  wide (also missing authorization/role checks, IDOR, cross-tenant access, hard-coded or
  plain-text secrets, unvalidated input, `../`, SQL queries, CORS, brute force, session
  tokens, and passwords/credentials/PII/encryption/rate limiting in the evaluator's reason).

### Security
- Spec section parsing now opens a fence only with at most 3 spaces of indent, as
  dor-check and CommonMark do, so a 4-space "fence" can no longer hide a `##` heading that
  the ticket body and the evaluator would see.
- `--changed-sections` never names a heading only one of the two bodies has or one that
  does not look like a section name; that rescan is a full scan instead.
- A finished round's `revise.r<N>.md` is bound to a hash recorded at finish
  (`revise.r<N>.sha`); a later round that rewrites it cannot change reason classes.
- An `ASSUMED` line with no assumption text, and assumption text with links, images, URLs
  or `@`, is `ASSUMPTION_INVALID`. A source quote made only of quotes or spaces is
  `SOURCE_UNMATCHED`.

### Fixed
- The draft rescan after a revision now passes `--changed-sections` (headings whose section
  hash changed since the draft's last evaluation), as Refinement does, so the evaluator stops
  raising findings on untouched units that were then drift-demoted.
- The end-of-loop reason class is judged per finding. A drift finding on a unit no revision
  touched was logged `DEMOTED … drift revised`; it is now `untouched`. The demotion ceiling
  counts per-finding `reverted`/`failed` classes.
- `planner_draft_readiness_report` after a pass printed "Draft readiness halted (ready 7/7)"; it
  now prints "Draft readiness passed (…)".
- `planner_draft_revise_source_check` reported `SOURCE_UNMATCHED` when the agent escaped quotes
  (`\"Sign up\"`) or used curly quotes; both sides are normalised before matching.

## 0.81.0 (2026-10-30)

Three bug fixes: a flaky body-check gate-stop on large tickets, wiki freshness false positives,
and two QA personas that nothing ever selected.

### Fixed
- **Large planned bodies no longer fail the body check at random (#580).** The section
  detectors in `planned-ticket-body-check.sh` piped the body into `grep -q` (and into early-exit
  `awk`). `gate-check.sh` runs under `pipefail`. With a body over the 64 KB pipe buffer and an
  early match, the writer died of SIGPIPE and a present section, such as Scope, read as missing.
  This produced a false `PLANNED_BODY_INCOMPLETE` gate-stop. The detectors now read the body
  from a here-string, which has no writer process. The same fix covers the body- and
  section-sized sites in the sibling `dor-check.sh`.
- **`wiki-check.sh` reads a multi-line `verified_against` (#576).** The key may now be an
  indented block as well as an inline value. Both the single-repo shape (`repo:` + `sha:`) and a
  multi-repo map (one `<repo>: <sha>` entry per line, or `{a: sha, b: sha}`) are accepted. With
  several entries, freshness is the worst result across them. An entry whose sha is not hex marks
  the frontmatter incomplete. Before this, every file in the map shape was reported
  `incomplete:verified_against` and `decayed`.
- **The `qa/*` persona specializers are selected (#559).** `persona-select.sh --phase prescan
  --with-qa` now attaches `qa/playwright-web` to the qa-engineer lens when the repo has a
  `playwright.config.*` file or an `@playwright/test` dependency, and `qa/api-testing` when it
  has an OpenAPI/Swagger spec or a Postman collection. No other phase changes, and ticket-verify
  still loads no persona.

## 0.76.0 (2026-10-30)

Draft readiness, slice S1 (`planner-draft-readiness`, design D3/D11/D13/D16). The semantic
Definition-of-Ready evaluator is split into pure functions, so ticket-planner can judge a ticket
draft on disk, before any Linear write, with the same code that judges a real ticket. Nothing
calls the new functions yet; `dor_semantic_apply`, `_dor_semantic_lineage` and
`set_ticket_semantic` behave exactly as before (existing tests unchanged, plus a parity test).
Also moves `fleet-controller` to 0.44.1 (a `features.json` catalog entry for the new flag).

### Added
- **`dor_semantic_findings <TID> <body> <scan-json> <audit-json>`** prints
  `{findings, unverified_gaps}`: quote verification and base severity, taken out of
  `dor_semantic_apply`. Exit 2 on a ticket or body-hash mismatch; apply still returns 1.
- **`dor_semantic_blocking_codes <semantic-json>`** (`manifest-write.sh`) prints the
  `SEMANTIC_*` codes a verdict puts into `ready.missing`. `set_ticket_semantic` now calls it.
- **`dor_semantic_lineage_from <prior|null> <body> <hash> <findings> <audit>`** is the pure half
  of `_dor_semantic_lineage`. The wrapper reads the manifest and calls it. A draft keeps its prior
  lineage in a file instead.
- **`DOR_SEMANTIC_PRIOR_PASSED=true`** (draft-passed policy, off by default): no round reset; a
  verified non-structural blocking finding becomes advisory `demoted: draft-passed`; a new
  structural finding whose units are unchanged versus the prior becomes advisory
  `demoted: draft-passed-structural` with `demote_reason: unchanged-unit`. A structural finding on
  a changed unit still blocks. The policy snapshot records `prior_passed: true`.
- **`dor_semantic_assemble`** builds the `ready.semantic` object apply stores.
- **`dor_semantic_import <TID> <body-file> <semantic-json> <lineage-json> [<token-map>]`** stores
  a draft verdict on its real ticket with no agent: creates `ready` if missing, rewrites draft
  tokens (`DRAFT-<slug>` → real id; a JSON object or ticket-planner's TSV map) in quotes, drops
  a finding whose quote no longer locates (never stored unverified), rebases the lineage so the round is unchanged. Refuses (exit 2) a
  ticket that already has `ready.semantic` or a draft from another evaluator.
- **Fixture `30-chained-draft.md`** with a live scan result (`semantic/30-scan.txt`). Three live
  `dor-semantic-agent` scans of this chained draft raised no `UNSTATED_DEPENDENCY` for its
  `DRAFT-<slug>` Related Tickets, so the scan prompt needs no new rule (task 1.2).
- **`lib/tests/test-dor-semantic-draft.sh`** (43 checks, incl. parity over fixtures 26–30 and two
  synthetic verdicts), registered in the Makefile.

## 0.75.0 (2026-10-28)

Skill glue collapse (`skill-glue-collapse`, change 2 of the skill-size reduction programme).
Mechanical bash pasted into skill prose now calls the tested libraries that already do the same
job. Also moves `fleet-controller` to 0.44.0 (its `fleet-features` skill changed). Prompt material
shrank by 21,873 bytes and 336 lines across 15 skills; `ticket-auto` alone went from 72,501 to
58,250 bytes. Skill fingerprints change for every edited skill. This is intended.

### Added
- **`lib/plog.sh`**: `plog.sh [--log-file PATH] PHASE STEP STATUS [MSG]`, a CLI over `_plog`.
  It writes the same log grammar, it is safe under `set -e`, it does nothing when `LOG_FILE` is
  empty, and it turns a `|` or newline in MSG into a space. A usage error exits 2.
- **`lib/skill-ref.sh <skill> <file>`** finds a skill's reference file in the plugin cache. No
  skill calls it yet. Change 4 of the programme will use it.
- **`persona-select.sh --ticket-dir <dir>`** derives `--type` itself (manifest `type`, else `bug`
  from the `**Labels:**` line of `context.md`) and defaults `TICKET_TEXT_FILE` to the ticket's
  `context.md`. It emits `PERSONA_TYPE` only when the flag is passed.
- **`ticket-preamble.sh` manual-router mode**: `TICKET_ARG=`, `NEW_RUN=true` (opens a new run and
  adds `DASHBOARD_CMD_LOG`/`DASHBOARD_CMD_FLEET` to the result block) and `ANNOUNCE_START=true`.
  Without these parameters the fleetd path is byte-identical.

### Changed
- **About 180 inline `echo … >> "$LOG_FILE"` lines in 12 skills now call `plog.sh`.** The 115
  unsafe bare `[ -n "$LOG_FILE" ] && echo` guards are gone with them.
- **`ticket-auto` Steps 0.1–0.6 are one `ticket-preamble.sh` call** (the new Step 0.1). Behaviour
  changes on the manual `/ticket-auto` path:
  - The log now starts with `META|schema|info|1`. Then come run-id, version and ticket-meta, then
    branch-context, autonomy and from-planned. `detect-resume.sh` routes both orders the same way.
  - Preflight runs before the pipeline log exists. A rejected Linear key exits 5 (it was 4). The
    multi-team message is now "N Linear teams visible — set LINEAR_TEAM_ID".
  - `BRANCH_DIRECTIVE_INVALID` exits 2 (it was 1) and the run is finalized. A branch-resolution
    failure exits 3 (it was 2) and is finalized. A failed env-file write (exit 6) is new.
  - A stray token in the arguments is a usage error. Before, it was glued into the ticket ID.
  - The `START → APPRAISE` heartbeat is written once per heartbeat log, not once per invocation.
  - On a re-run, the branch decision already in the log is reused instead of resolved again.
- **Plugin-cache resolver blocks** in `ticket-auto`, `ticket-flow`, `ticket-env-check` and
  `fleet-features` now use `tap_cache_find` / `fleet_cache_find`. `ticket-auto`'s inline
  `flow.sh` calls now go through `flow-run.sh`. Two blocks stay on purpose: `fleet-env-check`
  (the last-resort diagnostic) and the `ticket-planner` lib-root bootstrap.
- **The persona type derivation** pasted into appraise, implement and pr-review is now one
  `--ticket-dir` argument.
- **The "API error capture convention" section is removed from `ticket-auto`.** The #362 hard-stop
  rule is enforced in `gate-check.sh`, and `skill-preamble.md` § 9 still carries it for the other
  skills.
- `ticket-gate-reconcile`'s held marker is written as `cycle#N held: <reason>` (5 fields). Every
  consumer matches it, and a new detect-resume test pins it.

## ticket-planner 0.32.0 (2026-10-30)

Acceptance criteria written to pass the Definition-of-Ready rubric the first time, so the draft
readiness revise loop is a safety net rather than the main fix. Prompt-side only: no gate,
evaluator or DoR fixture changes.

### Added
- **`planner_ac_checklist`** (`lib/planner-phase-prompts.sh`) renders a five-rule, binary
  checklist into the Specify prompt (where criteria are first written, ahead of Verification
  Notes, plus a Constraints line) and the Consensus prompt (where accepted findings add or change
  criteria): observable pass/fail, names its input, names its check, no vague verbs, one behaviour
  per criterion. Each rule is tagged with the DoR codes it pre-empts (`AC_NOT_TESTABLE`,
  `AC_IMPLEMENTATION_ONLY`, `TEST_DATA_GAP`, `TEST_DATA_MISSING`, `VPLAN_UNVERIFIABLE`,
  `AC_VAGUE`, `MISSING_CORE_AC`, `EDGE_CASE_GAP`).
- **`lib/tests/test-planner-ac-checklist.sh`**: a drift test that fails when the semantic
  evaluator's `DOR_SEMANTIC_CODE_ORDER` gains or loses a code without the checklist naming it in a
  rule or in `PLANNER_AC_CHECKLIST_SEMANTIC_NA`, checks every deterministic code a rule names
  exists in `dor-check.sh`, and checks both prompts render the full checklist. The `AC_VAGUE`
  rule's word list is pinned to a hash of `_DOR_VAGUE_WIDENED_RE` and `audit-ac-testability.sh`'s
  `vague_patterns`, so a change to either fails the test until the rule is reviewed.
- `test-planner-business-framing.sh`: Specify prompt sha re-captured for this deliberate change.

## ticket-planner 0.31.0 / fleet-controller 0.44.2 (2026-10-30)

Draft readiness, slice S4 (`planner-draft-readiness`, design D13, D14, D15): Refinement carries the
draft verdict, the epic gets a revision summary, docs and the rehearsal runbook catch up.
(ticket-planner 0.30.0 is the parallel S3b slice, the revision loop.)

### Added
- **Refinement carry-over** (`lib/planner-draft-carryover.sh`, called from
  `planner_refinement_scan` for each child with no semantic verdict):
  - *Import*: when the draft verdict is `ready` and the ticket's `body.md` (Linear's rendering)
    equals its spec's draft after the
    id / Linear-link / `Generated` rewrite and normalisation, ticket-auto-pipeline's
    `dor_semantic_import` stores the draft verdict. No `dor-semantic-agent` spawn, no added round;
    a finding whose rewritten quote no longer locates is dropped, never stored unverified.
    `META|refinement-draft-import|done|<TID> from=DRAFT-<slug> round=<n> demoted=<k> dropped=<d>`.
  - *Draft-passed scan*: when the bodies differ (verdict `ready`), or the draft is `blocked` and
    accepted on the current drafts (never imported: that would re-halt on the accepted findings), the ticket's prior lineage is seeded from the draft
    (`lineage.json`, or a round-1 lineage rebuilt from `semantic.json`), with the real unit hash
    for every unit equal modulo ids, and a `planner/draft-passed` marker makes the next
    `planner_refinement_apply` run with `DOR_SEMANTIC_PRIOR_PASSED=true`: no reset, non-structural
    findings → `draft-passed`, new structural findings on unchanged units →
    `draft-passed-structural`; structural findings on changed text still block.
    `META|refinement-draft-import|skip|<TID> not-equivalent draft-passed round=<n>`.
  - `PLANNER_DRAFT_VERDICT_IMPORT=false` (catalogued in `fleet-controller/features.json`) or
    `PLANNER_REFINEMENT_SEMANTIC=false` turns both off; a ticket with a semantic verdict, a stale
    draft verdict or no draft directory takes the old path.
- **Epic summary**: `planner_draft_readiness_epic_summary` prints `## Revised by draft readiness`
  (per spec: revision rounds and statuses, criteria added and extended versus `spec.r0.md`,
  demotions with reason class). The Epic Gen prompt appends it to the epic description in bash,
  after humanizing. Never in a ticket body.
- `lib/tests/test-planner-draft-carryover.sh` (30 checks) and `test-planner-draft-carryover-e2e.sh`
  (10 checks: S3b's revise loop with stubbed agents runs to a passing draft, then its real
  `lineage.json`/`semantic.json`/`revise.r*` output feeds the import, the seed and the epic
  summary; an accepted draft is scanned, never imported), both registered in the Makefile.
- An accepted draft's still-blocking findings are dropped from the seeded prior, so the
  accepted gap is demoted (`draft-passed-structural` on an unchanged unit) instead of carried
  and re-halting Refinement.

### Changed
- SKILL.md configuration table: one `PLANNER_DRAFT_*` row (the five variables) pointing at the new
  `docs/ticket-planner.md` § Draft readiness table; SKILL.md stays under its baseline (95,352 →
  95,343 bytes) by trimming three rows.
- `docs/runbooks/dispatch-rehearsal.md` section 5: cap raised from 4 to 6 full runs per idea.
- `state-log-format.md` documents `draft-readiness`, `draft-revise` and `refinement-draft-import`.
- fleet-controller 0.44.2: catalog entry for `PLANNER_DRAFT_VERDICT_IMPORT`;
  `DOR_SEMANTIC_PRIOR_PASSED`'s entry now names its caller.

## ticket-planner 0.30.0 (2026-10-30)

Draft readiness, slice S3b (`planner-draft-readiness`, design D8, D11, D12, D14): the bounded
auto-revise loop. Before the gate halts with `DRAFT_NOT_READY`, each spec with a revisable blocking
finding is revised by one `ticket-planner:draft-revise-agent` spawn per round, checked by S3a's
guards, Crosscheck re-runs, and only the changed drafts are re-evaluated. After the round budget,
non-structural semantic findings are demoted the way Refinement demotes them. SKILL.md is
unchanged: `revise` rows arrive through the existing step 1e spawn list.

### Added
- **`lib/planner-draft-readiness-loop.sh`** (sourced by the gate). Revise planning
  (`planner_draft_revise_classify`; a spec is revised even when another spec has a non-revisable
  blocker; never again after an `unchanged` round on the same spec), round open (findings,
  prompt, round plan and `.pending` before S3a's snapshot — the plan lives outside the workspace next to the snapshots, so the agent cannot forge it; `draft-revise|start` lines through
  the ledger), settle (one retry for a missing result, then `failed:AGENT_FAILED`; finishes run
  only when every spec of the round has a result), Crosscheck re-run after an applied round with
  a whole-round revert (`reverted:CROSSCHECK_REGRESSION`) and `CROSSCHECK_BLOCKED` when it still
  blocks. End of loop: `planner_semantic_demote … round-limit draft-revise` with a reason class per
  finding (`revised`/`rebutted`/`reverted`/`failed`), `drift` only for a re-phrased finding of an
  addressed code on the revised unit, `META|draft-readiness|info|<slug> DEMOTED …` lines, verdict
  re-judged with `dor_semantic_blocking_codes`.
- **Draft lineage on disk**: the gate now judges drafts with S1's pure functions
  (`dor_semantic_findings` → `dor_semantic_lineage_from` with `lineage.json` as prior →
  `dor_semantic_assemble` → `dor_semantic_blocking_codes`) instead of `dor_semantic_apply` against
  a throwaway `REPOS_ROOT`; `lineage.json` is written before `verdict`.
- **Env**: `PLANNER_DRAFT_REVISE_MAX_ROUNDS` (default 2; `0` = the S2b halt-only gate; validated at
  gate start), `PLANNER_DRAFT_SPAWN_BUDGET` (default 8 × spec count; `SPAWN_BUDGET` halt before
  spawning), `PLANNER_DRAFT_DEMOTE_CEILING` (default 0.5; `DEMOTE_CEILING` halt). Run-level halts
  are reported as `(run) <CODE>` fail lines and a `done|blocked n/m <CODE>` suffix.
- Revision history in the halt report, the pass summary and each `DRAFT_NOT_READY` question
  (`planner_draft_readiness_history`); per-iteration `META|draft-readiness|info|round=… spawns=…/…`.
- `draft-revise` in `PLANNER_REPEATABLE_META_STEPS`.
- `lib/tests/test-planner-draft-readiness-loop.sh` (27 checks, stubbed agents); the S2b suite runs
  with `PLANNER_DRAFT_REVISE_MAX_ROUNDS=0` unchanged, as the halt-only parity check.

## ticket-planner 0.29.0 (2026-10-30)

Draft readiness, slice S2b (`planner-draft-readiness`, design D1, D4–D7, D16): the halt-only gate.
After Crosscheck passes, and again on every entry to Epic Gen, each spec's draft ticket body goes
through the deterministic DoR check and the semantic evaluator (scan + audit) before anything is
written to Linear. A blocking finding stops the run with `DRAFT_NOT_READY`. No revision loop yet
(S3); every draft evaluation is round 1.

### Added
- **`lib/planner-draft-readiness-gate.sh`**: `planner_draft_readiness_begin` (start line; skip
  under `--until Crosscheck`; re-runs Crosscheck when a spec changed since the last blocked run;
  recompose + deterministic pass; an accept bound to the current drafts passes), `_next` (spawn
  list: `<slug>\t<scan|audit>\t<agent-type>\t<prompt-file>\t<result-file>`, or `done 0`), `_apply`
  (one retry, then `unavailable`; the next run retries it), `_gate` (one `META|draft-readiness|fail|<slug> <CODE> "<quote>"`
  line per finding, `done|blocked n/m` or `ready m/m`), `_report`, `_accept`, `_combined_hash`,
  `_state`. The semantic verdict comes from ticket-auto-pipeline's own `dor_semantic_apply` run
  against a throwaway `REPOS_ROOT`, so drafts get Refinement's findings and `SEMANTIC_*` codes
  without a copy and without writing any real manifest. It does not need S1.
- **`--accept DRAFT_NOT_READY:"reason"`** has its own branch ahead of the Crosscheck accept, both
  in SKILL.md step 2b and in `planner-answers.sh` (`flag:accept:DRAFT_NOT_READY`). It writes
  `META|draft-readiness|accepted|<combined-hash> <reason>`, hashed at parse time over the current
  drafts, and never `META|crosscheck|accepted`. Any spec edit re-arms the gate.
- **Stop describer**: `DRAFT_NOT_READY` (in `PLANNER_STOP_BLOCK_REASONS`), checked before
  `CREATE_GATE` at position Epic Gen: one `note` question per blocked spec, one
  `flag:accept:DRAFT_NOT_READY`, one `resolved` note. A stale verdict is never reported as ready.
- `draft-readiness` joins `PLANNER_REPEATABLE_META_STEPS`.
- `lib/tests/test-planner-draft-readiness-gate.sh` (27 checks), registered in the Makefile.

### Changed
- **SKILL.md step 1b's inline batch-spawn bash moved into the lib** (task 4.1):
  `planner_refinement_prepare` / `_next` / `_apply_pending` in `planner-refinement.sh`, driven by a
  new shared spawn-list loop (step 1e) that the draft gate (new step 1d) uses too. Behaviour is the
  same: scan then audit per ticket, `PLANNER_REFINEMENT_PARALLEL` per list, one retry, then
  `SEMANTIC_UNAVAILABLE`. A spawn list holds only 5-field rows or `done N` (apply output goes to stderr), and prepare/begin drop a stale list left by a crash. SKILL.md shrank 96,327 → 95,352 bytes with the gate, the loop, the accept
  branch and their prose included. `test-planner-refinement.sh` gains the driver tests and the halt
  fixture mirrors the new block (goldens unchanged).
- **The draft `Generated` timestamp is the first `Crosscheck|check|done` line, not the latest.**
  The gate re-runs Crosscheck after a spec edit; a moving timestamp would change every draft and
  re-evaluate all of them instead of only the edited one.

## ticket-planner 0.28.0 (2026-10-30)

Draft readiness, slice S3a (`planner-draft-readiness`, design D8 classification, D9, D10, D11
demotion, D14 layout): the revise helpers, the deterministic guards and the tool-limited revise
agent. Nothing spawns the agent or runs the revision loop yet (that is S3b), so no run behaves
differently. 0.27.0 is reserved for slice S2b (the halt-only gate).

### Added
- **`agents/draft-revise-agent.md`** — `ticket-planner:draft-revise-agent`, `tools: Read, Write`,
  modelled on ticket-auto-pipeline's `dor-semantic-agent`. Treats every file and every
  `untrusted-data` fence as data, writes only the spec and its revise file, returns one line.
- **`lib/planner-draft-revise.sh`**:
  - `planner_prompt_spec_revise <INIT> <slug> <findings-file>` — names the spec, draft body,
    findings, intent, consensus and (only when `_planner_intent_has_brief`) the brief and idea;
    the findings, brief and idea text sit in `untrusted-data` fences longer than any backtick run
    they contain. States the allow-listed regions, every frozen section, the extension cap and
    forbidden tokens, generic roles only, and the `RESOLVED … — source: "…"` / `REBUTTED …`
    disposition format.
  - `planner_draft_revise_check <INIT> <slug> <N> <snapshot> [<round-slugs>]` and its pure text
    layer `planner_draft_revise_check_text <before> <after> [<revise-file>]`, with the reason codes
    `FROZEN_CHANGED` (any section other than Acceptance Criteria, Verification Notes and Scope, or
    the text before the first heading, differs byte for byte — Title, Labels and `blocked-by:`,
    Signals included), `CRITERION_DROPPED` (an original criterion is neither kept nor the exact
    prefix of exactly one new item, or the order changed), `EXTENSION_INVALID` (more than
    `PLANNER_DRAFT_EXTEND_MAX_WORDS`, default 25, appended words, or a negation/exception/hedge
    token), `CRITERIA_FLOOD` (net-new criteria above RESOLVED dispositions + 2), `VNOTE_CHANGED`,
    `SCOPE_DROPPED`, `CONTRACT_DROPPED` (API paths, backticked identifiers, status codes, env var
    names), `SPEC_INVALID` (`planner_spec_validate_one` or the draft compose refuses),
    `TESTDATA_REGRESSION` (Crosscheck's test-data checks, run in a mirror of the initiative, report a
    new blocking finding on this spec — catches criteria naming seeded records) and
    `OUT_OF_SCOPE_EDIT` (whole-workspace snapshot diff). The snapshot and an orchestrator ledger
    (`planner_draft_revise_record` for files, `planner_draft_revise_log` for `state.log` lines) live
    outside the workspace, so a status/diff file the agent writes itself, or a line it appends to
    `state.log`, is an out-of-scope edit rather than a way past the guards; a status file is honoured
    only when the ledger or the snapshot vouches for it. Paths are walked NUL-delimited: newline
    names and symlinks are reported and removed, and restore refuses absolute, `..` or escaping paths.
  - `planner_draft_revise_finish` / `_fail`: guards, `revise.r<N>.diff`, revert of the spec from
    `spec.r<N-1>.md` and of every out-of-scope file from the snapshot, `META|draft-revise`
    `done`/`fail`/`info` (REBUTTAL, SOURCE_UNMATCHED)/`warn` (UNADDRESSED) lines, and
    `revise.r<N>.status` written last (`applied`, `unchanged`, `reverted:<CODE>`, `failed:<CODE>`).
  - `planner_draft_revise_prepare`, `_rounds_used`, `_dispositions`, `_source_check` (advisory,
    never reverts), `_snapshot` / `_snapshot_diff` / `_snapshot_restore` / `_snapshot_drop`, and
    `planner_draft_revise_classify`, which splits blocking findings into revisable and
    non-revisable with `_dor_semantic_structural_codes` / `_dor_audit_demotable_codes`.
- **`planner_semantic_demote <semantic-json> <demoted> <by> [<ids>] [<demote-reason>]`** in
  `planner-refinement.sh`, extracted from `planner_refinement_converge` (whose output is
  unchanged). Adds an optional `demote_reason` (string or id → reason map) and `demoted_by` for
  non-converge demotions.
- `lib/tests/test-planner-draft-revise.sh` (71 checks): one test per reason code, forged status file, forged `state.log` append, newline file names and symlinks, every hedge token,
  byte-identical revert, per-spec test-data revert in a two-spec round, workspace restore,
  dispositions, prompt, classifier env overrides, demotion.

## ticket-planner 0.26.7 (2026-10-30)

Draft readiness, slice S2a (`planner-draft-readiness`, design D2, D4, D13): pure helpers for the
gate that evaluates each spec's would-be ticket body before the first Linear write. Nothing calls
them yet, so no run behaves differently.

### Added
- **`lib/planner-draft-readiness.sh`**. Drafts (D2): `planner_draft_readiness_compose <INIT> <slug>`
  is `planner_ticket_body_compose` with epic `DRAFT`, sibling ids `DRAFT-<slug>`
  (`planner_draft_readiness_dep_refs`) and the latest `Crosscheck|check|done` timestamp
  (`planner_draft_readiness_generated_ts`), so it needs no created ticket and never reads the
  clock. Cache (D4): `planner_draft_readiness_refresh <INIT>` recomposes every draft under
  `artifacts/draft-readiness/<slug>/`, prints `<slug>\t<hash>\t<cached|stale|error>`, deletes
  the evaluation result files when the body or the evaluator changes, keeps `lineage.json` and the
  revision history, and drops the directory of a removed spec; `planner_draft_readiness_verdict_write`
  / `_read` handle `verdict` = `<_dor_body_hash> <evaluator> <ready|blocked|unavailable>`.
  Equivalence (D13): `planner_draft_readiness_token_map <INIT>` (`<draft-token>\t<real-token>`),
  `planner_draft_readiness_rewrite <map> <to-draft|to-real>` (whole tokens, Linear links
  unwrapped), and `planner_draft_readiness_equiv_text` / `_equiv_hash` / `_equivalent`, which
  apply `body_baseline_hash`'s normalisation after the rewrite.
- **`planner_ticketgen_context_block` takes an optional `<generated_ts>`.** Absent or empty, its
  output is byte-identical to before; TicketGen does not pass it.
- `lib/tests/test-planner-draft-readiness-helpers.sh` (34 checks): TicketGen unchanged, draft equals
  the TicketGen body after the id rewrite, byte stability, cache layout, token rewrite, a
  Linear-re-rendered body equivalent to its draft and an edited criterion not.

## grill-me 0.4.1 / ticket-planner 0.26.6 (2026-10-30)

Dispatch rehearsal iter 03, three minor findings (F26, F27, F30).

### Fixed
- **grill-me: the exported `state.json` shows the terminal state** (F26). After a headless run
  sealed, the copy in the `--emit-questions` dir still said `awaiting-answers` and the work copy
  `answers-folded`. New `grill_hold_sealed <work_dir> <output> [export_dir]`
  (`lib/grill-hold.sh`, CLI `grill-hold.sh sealed`) sets `status: sealed` with round, readiness,
  recommendation and the sealed path, in both copies. The export dir is now recorded in
  `state.json` on the first emit, so later rounds, every answers fold (including a cap `abort`)
  and the seal keep the exported copy current without the caller passing the dir again. The
  skill calls it before each `sealed=<path>`.
- **grill-me: `grill_profile_load` takes a profile id** (F27). The skill said "load via
  `grill_profile_load`" and agents passed the `--profile` id, which failed (the function took only
  a path). A bare id (`product-idea`) now resolves to `profiles/<id>.json`; a path works as before.
  The skill text shows the exact call, and that `grill_profile_validate` takes the JSON text.

### Changed
- **ticket-planner Specify prompt: seeded records in criteria** (F30). A spec wrote a deep-link
  criterion on a seeded article slug with Test data `none`, and Crosscheck's `TEST_DATA_IMPLIED`
  flagged it. The Verification Notes guidance now says: a criterion that names a specific seeded
  record cites it as test data with its Source; when the record does not matter to the check
  (routing, layout, 404 handling), use a placeholder that names no seeded record and write
  `none`. The pinned Specify prompt sha in `test-planner-business-framing.sh` is re-captured; the
  rendered diff is only that sentence.

## ticket-planner 0.26.5 (2026-10-30)

Dispatch rehearsal iter 03, finding F28: Crosscheck's `TEST_DATA_IMPLIED` blocked two specs whose
criteria need no data. "The README states that `conduit-dev-secret` is for local development only"
and "Running `npm run build` in `frontend/` exits with code 0" both matched as strong entities,
because any backticked lowercase span counted as a named record. The default operator answer would
have synthesized a test-data spec named after `npm run build`.

### Fixed
- **Quoted content is not data** (`_planner_testdata_implied_match`,
  `lib/planner-crosscheck-testdata.sh`). Before any rule runs:
  - a backticked command (`_planner_testdata_span_is_command`: a multi-word span whose first word
    is a CLI in `PLANNER_TESTDATA_COMMAND_WORDS`, or any span with a flag word, a shell operator or
    a `$VAR`) keeps only its arguments (`_planner_testdata_span_args`) and is never an entity, so
    `` `curl -s /api/profiles/jake` `` still reaches the entity rules through its path. A `/` alone
    never makes a command (`` `GET /api/profiles/jake` ``);
  - a backticked identifier next to a key/field/setting noun in `PLANNER_TESTDATA_IDENT_NOUNS`
    (`` `jwt` value ``, the `` `following` field ``, the scripts `` `dev` ``, the helper
    `` `request` ``) is dropped, and so are later spans in the same list;
  - a double-quoted span that reads as UI copy (`_planner_testdata_quote_is_ui`: a short Title Case
    phrase such as `"New Article"`, or a UI noun such as button/link/title within two words) is
    dropped; quoted usernames and emails stay;
  - every quoted span of a criterion only about what a document or config file says
    (`_planner_testdata_crit_is_doc_text`: README/CHANGELOG/docs/runbook or a
    `*.md`/`*.json`/`*.yml`/... file, followed by a content verb such as states, mentions,
    labelled or defines, and no behaviour clause such as shows, returns, renders or logging in) is
    dropped.
- **Numbers named by the word before them** (`port 5173`, `localhost:5173`, `version 2`) are not
  counts, and a status code followed by `body`, `page` or `message` is not data.

Named records still fire: "`alice` can log in", "the `welcome-post` article is listed", an
inventory entity in prose, and a resource in a command or URL path. On the iter-03 specs both
F28 findings are gone. One finding remains on `frontend-scaffold.md` ("Loading
`http://localhost:5173/article/welcome-to-conduit` directly shows the app header", match
`article`). Main reports it as well, but it was hidden behind the `npm run build` finding. The URL
names a seeded article while every row says `none`, so the operator answers it with
`TESTDATA_CONFIRM`.

## grill-me 0.4.0 / ticket-planner 0.26.4 (2026-10-29)

Dispatch rehearsal findings F1, F6 and F19 (`grill-me-verbatim-brief`): the sealed intent lost
the brief's literal detail. Its sections are rendered from the assessor's `evidence`, which
paraphrased away seed article titles, field sets, request wrappers and error keys, and input over
2000 characters was cut with only a stderr note. In iter 02 the brief was 4103 B and the planner's
`idea.txt` 690 B, and Discovery listed "the brief" as a NOT FOUND cited artifact.

### Added
- **grill-me `## Original Brief`**: the sealed intent now ends (before `## Intent Seal`) with the
  input exactly as assessed, every line prefixed `> ` (an empty line is `>`), so no brief line can
  open a heading or forge the seal. It is inside the hashed bytes: editing it is a seal mismatch.
  New `grill_brief_verbatim` (`lib/grill-input.sh`) keeps the line structure the sanitizer
  collapses; the skill writes it to `${work_dir}/brief.md` and passes it to `grill_render` as a new
  optional fourth argument. With no brief file the render is byte-identical (golden test).
- **ticket-planner `planner_intent_brief` / `planner_intent_capture_brief`**
  (`lib/planner-intent-gate.sh`): recover the brief byte for byte (last `## Original Brief` heading
  before the first `## Intent Seal`; anything after the seal is ignored). Plan-mode step 7 writes it
  to `artifacts/idea.txt`. The Discovery prompt adds one bash-gated paragraph pointing at that file
  as the source for literal detail (path only, never the text). New test file
  `grill-me/lib/tests/test-grill-input.sh`.

### Changed
- **`GRILL_INPUT_MAX_LENGTH` defaults to 16000 and is a hard limit**: longer input exits 2 with a
  message naming the variable. Nothing is truncated any more.
- **One invisible-character filter for the screen and the brief** (`_grill_strip_invisible`):
  `grill_sanitize_input` now strips control, zero-width and bidi characters before the injection
  screen, and `grill_brief_verbatim` screens its own output (exit 1, nothing written). A phrase
  split by a control character (`ign\x01ore previous instructions`) used to pass the screen and
  reach the sealed brief whole. CR/VT/FF inside a line are now removed rather than turned into a
  space in the sanitized text.
- **Epic Gen's project gate ignores the sealed brief**: when intent.md carries `## Original
  Brief`, `planner_project_match_text` matches the state log's Objective line instead of
  `idea.txt`, so a project named in passing in the brief cannot stop the run. Raw-idea runs are
  unchanged.

### Upgrade notes
- Intents sealed before grill-me 0.4.0 have no `## Original Brief`. They still verify, the planner
  keeps the Objective in `idea.txt` as before, and the Discovery prompt is byte-identical for them.
- The `META|idea` state-log line is still the Objective; only `idea.txt` changes.
- Live runs need the updated plugins (marketplace update, then a Claude Code restart) so the
  grill-me skill text and both libraries are the new ones.

## ticket-planner 0.26.3 (2026-10-29)

Dispatch rehearsal iter 02, finding F23 (planner side): 31 `CITATION_UNRESOLVED` findings, every
one into a file that existed only on `origin/main` or `origin/develop`. Discovery read code with
`git show origin/<branch>:<path>` but pinned the live checkout's `main`, which had no code.

### Fixed
- **Discovery pins the ref it reads** (`planner_prompt_discovery`). The repo-ref loop takes a
  `read_ref` per repo (default `HEAD`; e.g. `origin/main` when code was read with `git show`) and
  records that ref and its commit. The prompt now says to cite code only from the pinned ref; code
  that exists only on a diverged ref is described in prose, without a `path:line`. Specify's
  self-lint section says the same.
- **Repo-prefixed citations resolve in the pinned-ref worktree**
  (`lib/planner-crosscheck-citations.sh`). A citation written `sandbox/backend/server.js` could not
  match the worktree, which is named `sandbox-crosscheck-<ref>-<sha>`, while the live `sandbox` was
  excluded. The repo prefix (relative path or directory name) now maps onto the worktree. Pinning
  a remote ref always needs this, because the live checkout is never on it.

### Changed
- **`CITATION_UNRESOLVED` names the ref that holds the file**. When the pinned commit lacks a cited
  file but another local or remote ref of that repo has it, the finding reads `<path> exists on
  <ref> but not on pinned <repo>@<ref>@<sha7>` instead of "no file under REPOS_ROOT matches". New
  read-only helpers `planner_crosscheck_other_ref_hint` and
  `planner_crosscheck_repo_ref_worktree_dir` (`lib/planner-crosscheck-repo-ref.sh`).

## ticket-planner 0.26.2 (2026-10-29)

Dispatch rehearsal iter 02, findings F24 and F25: two Crosscheck stops that were not defects in the
plan.

### Fixed
- **`RESOLUTION_NOT_PROPAGATED` judges each spec on its own share of a Consensus block**
  (`lib/planner-crosscheck-propagation.sh`, F25). The check used to pool every backticked term in a
  block and require a majority in every spec the block named, so a block that gave each ticket a
  different piece ("- auth-api: …", "- backend-foundation: …") reported the specs that held their
  own piece. All 3 iter-02 findings were of this kind. Text after a slug, or after a run like
  "a, b and c", now belongs to those slugs; a unit's lead goes to its first slug. A share made only
  of prose is skipped when the block quotes identifiers. A term also matches a spec with its double
  quotes removed, so `complexity: moderate` matches the Signals JSON line.

### Changed
- **Discovery's Cited Artifacts exclude public reference contracts and the source material itself**
  (`planner_prompt_discovery`, F24 = F12). A spec named by URL (e.g. RealWorld `openapi.yml`) goes
  in API Contracts as `Reference: … not retrieved`, and specs spell out every field they rely on.
  "The brief" pointing at detail it lacks is recorded as a gap in Constraints. Neither becomes a
  `CITED_ARTIFACT` operator question any more. The brief's missing detail itself is grill-me F6.

## ticket-planner 0.26.1 (2026-10-29)

Dispatch rehearsal iter 02, finding F22: Crosscheck's cross-initiative contract check compared a
re-plan of the same idea against its own cancelled predecessor and halted on 5 `CONTRACT_MISMATCH`
findings.

### Added
- **`planner_initiative_abandon <id> <reason>`** (`lib/planner-state.sh`) writes
  `META|initiative-abandoned|done|<reason>`. One-way.

### Changed
- **`planner-crosscheck-contracts.sh`** skips sibling initiatives carrying that marker, for both
  `CONTRACT_MISMATCH` and `CONTRACT_CONSUMERS_UNNOTIFIED`.
- **Runbook** (`docs/runbooks/dispatch-rehearsal.md`): cleanup now marks the previous initiative
  abandoned, and a human resets the target repo to its recorded clean commit before each full run.

## ticket-planner 0.26.0 (2026-10-24)

Branch Directive base branch from config or the repo, never the agent's environment
(`planner-base-branch-config`, next.md Step 16, finding F13). Epic Gen used to build the
directive from `${PLANNER_BASE_BRANCH:-develop}` expanded in the agent's shell, where nothing
sets it, so every directive said `develop`. In iter 01 the target repo had only `main`, and
the directive was right only because the agent exported the variable itself.

### Added
- **`--base-branch <name>`** (fallback `PLANNER_BASE_BRANCH`), persisted as the `base-branch`
  config key. `PLANNER_MERGE_POLICY` and `PLANNER_SYNC_POLICY` become the `merge-policy` and
  `sync-policy` keys, validated against the directive enums at argument parsing.
- **Base detection** (`planner_base_branch_resolve`, `lib/planner-crosscheck-repo-ref.sh`).
  With no explicit base, each Discovery-pinned repo resolves `develop` → `origin/HEAD` →
  `main` → `master`. Repos that have `develop` see no change. One shared answer is persisted
  with `META|base-branch-source|done|detected:<repo>=<branch>`.

### Changed
- **Epic Gen interpolates base, merge and sync policy as literals.** The resolver runs only
  when the directive will be emitted. Repos that disagree (`BASE_BRANCH_AMBIGUOUS`), or a repo
  with no candidate or missing the explicit base (`BASE_BRANCH_UNRESOLVED`), make prompt
  rendering fail. SKILL.md step 2 now halts on a failed prompt render, before any Linear write.
- Sync policy `none` is stored as `no-sync`, because `planner_config_get` reads `none` as the
  clear marker.

## ticket-planner 0.25.0 (2026-10-24)

Planner fixes from dispatch rehearsal iter 01 (`planner-ac-coverage-and-epic-uat`, next.md
Step 16, findings F16 and F8). Iter 01 halted 6 of 6 tickets at Refinement on behaviour with
no acceptance criterion, and its strict blocked-by chain would have deadlocked in UAT.

### Added
- **Specify and Consensus: one acceptance criterion per stated outcome.** Each status code,
  error body, conditional branch, tie-break rule and listed field in the behaviour section or
  Technical Context gets its own AC and Verification Notes row. A Consensus edit that adds or
  changes behaviour text adds its AC in the same edit, and `Findings Addressed` names it.
  Both prompts forbid closing a gap by deleting or softening the sentence.
- **Crosscheck `AC_STATUS_UNCOVERED` (blocking).** A response status code the spec states
  ("returns 500 `{...}`") that no AC line names. Narrow on purpose: ports, limits, passwords,
  `on 401` handlers and fenced code never count. Condition coverage stays with Refinement.

### Changed
- **Epic UAT by default for a chained shared branch.** `planner_uat_policy_resolve` gives
  `epic` when any spec is blocked by a sibling (as well as when TD specs exist), so a child
  parked in `UAT` cannot deadlock the tickets it blocks. An explicit `PLANNER_UAT_POLICY`
  still wins. Epic Gen records the decision as `META|uat-policy-decision`.

## 0.74.0 (2026-10-24)

Dispatch rehearsal preflight (`dispatch-rehearsal-preflight`, next.md Step 16). One command
answers "would this planned initiative dispatch with no blockers?" without writing to the tracker.
Numbered past 0.73.0, which the open `skill-glue-collapse` PR uses.

### Added
- **`/ticket-critique {ID} --no-post --result-file {path}`**: a read-only critique. It runs the full
  checklist and writes a `=== CRITIQUE_RESULT ===` block to the file. It posts no comment, adds no
  `needs-info`, and writes no verifier result, notes.md entry or event. The block writer is
  `critique-status.sh --ticket/--result-file/--findings-file` (`--unavailable` covers a failed fetch).
  Findings come from untrusted ticket text, so the skill passes them through a quoted heredoc on
  stdin (`--findings-file -`), never as an argument the shell would expand. CR is stripped and
  each line becomes exactly one `FINDING_n`, so a finding cannot forge a `STATUS:` or marker line.
- **`scripts/e2e-preflight.sh <INIT>`** (repo-level, not shipped in a plugin). For every child it
  runs the planned body check, `gate-check.sh --mode planned`, strict DoR and the critique
  result. It also checks the epic's `dispatch` flag, runs fleet dry-run, and checks every
  `blocked by` line against a manifest `blocked_by` edge inside the initiative. Output:
  `preflight.tsv`, `dispatch-dry-run.txt` and a `PREFLIGHT <INIT> PASS|PARTIAL|FAIL` line.
  A planned-gate exit 0 counts only with a `planned-precheck|done` log line, so
  "not planned" and "fetch failed" no longer read as passes.

### Changed
- `ticket-critique/SKILL.md` shrank 130 bytes / 11 lines despite the new mode: the status rules
  `critique-status.sh` already computes are folded to one line, and the `--from-audit`
  fetch prose is tightened.

## 0.72.1 (2026-10-24)

Skill size gate (`skill-size-gate`, change 1 of the skill-size reduction programme). Prompt
material can no longer grow unnoticed. Also moves `ticket-planner` to 0.24.3 and
`knowledge-curator` to 0.2.15 (frontmatter and marker edits only).

### Added
- **`make check-skill-size`** (`scripts/check-skill-size.sh`, self-test
  `scripts/tests/test-check-skill-size.sh`). It is a dependency of `make test` and has its own CI step.
  Skills, agents, the skill preambles and personas are ratcheted against
  `scripts/skill-size-baseline.tsv`, and their bytes and body lines may only shrink. A raised entry
  needs a `# allow-growth: <reason>` line and is checked against `origin/main`. A new skill must fit
  in 500 body lines and 20,000 bytes. The 11 skills above that today are annotated exceptions that
  may never grow. The gate also checks: frontmatter limits and a per-kind key allowlist; fences over
  60 lines unless marked `<!-- size-gate: template -->`; generated blocks (left out of the ratchet,
  capped at 6 KB); `references/`/`templates/` link rules; and per-manifest context totals from
  `prompt_manifests` (`scripts/skill-context-baseline.tsv`).
- **`make skill-baseline`** regenerates both baselines. It only ever lowers entries. Every skill PR
  ends with it. `.gitattributes` gives both baselines the `union` merge driver.

### Fixed
- **`ticket-appraise-exec` template fence never closed.** The closing fence of the Step 3-Simple
  `simple-fix.md` template sat at the end of a prose line, so the fence stayed open and every later
  code block in the file was paired wrong. It is now on its own line.
- **`ticket-overseer` had no frontmatter**, so Claude Code had no name or description to route on.
  Both are added now.
- **Skill and agent descriptions carried `<ID>`-style tags**, which Anthropic's skill validation
  rejects. 16 skill descriptions and one agent description now use `{ID}` placeholders.

## 0.72.0 (2026-10-24)

Debugger persona overlay (`debugger-persona-overlay`). Bug tickets and the verify rework get a
root-cause debugging persona, and the persona keyword triggers finally receive ticket text.

### Fixed
- **Persona keyword triggers now receive input.** `persona-select.sh` reads the ticket text from
  `TICKET_TEXT_FILE`, but no skill ever set it, so the security auto-include, the test-data
  signals and the migration/refactor specializers never fired in production. ticket-appraise,
  ticket-implement and ticket-pr-review now pass the ticket's `context.md`; ticket-audit writes
  the text it holds to a tmp file for both selector calls; ticket-prescan passes an empty value on
  purpose (its docs are shared by every ticket). Expect `security`, `test-data-engineer` (a strong
  test-data signal also swaps the implement base persona) and `backend/*-migration` /
  `*-refactor` to start appearing on tickets that match.
- ticket-pr-review now reads `PERSONA_AUTO_INCLUDE`.
- `used-by` frontmatter on `analyzer`, `qa-engineer` and `technical-writer` listed skills that never
  load a persona; corrected to `ticket-prescan (fan-out lens)`.

### Added
- `personas/base/debugger.md` and `personas/specializers/debug/{jvm,python,node,browser}.md`.
  The debug files are evidence procedures layered on the stack persona.
- `persona-select.sh --type <bug|feature|improvement|security|chore|refactor>` (unknown value exits
  1) and `--remediation`; new keys `PERSONA_DEBUG` / `PERSONA_DEBUG_SPECIALIZER`. The overlay fires
  on `bug`, on `--remediation` for any type, or on a planner manifest `type` of `bug` when no
  `--type` is given. Hand-filed bugs with no manifest type and no `bug` label get no overlay.
- ticket-implement: the verify rework (Part B) is the last one before `VERIFY_EXHAUSTED`. It treats
  the Suggested Fix as a hypothesis, writes a failing test first and makes one change, or emits
  `HUMAN_HOLD` instead of a second patch. Step 2 logs `META|persona-select|info|…`.
- ticket-appraise writes a `### Root cause hypothesis` (with what would disprove it) on bug
  tickets; ticket-pr-review checks that a bug fix targets the root cause and adds a regression test.
- `lib/tests/test-persona-injection.sh`: every selector call has the `TICKET_TEXT_FILE` prefix,
  `used-by` matches real calls, and the overlay wiring stays in place.

### Changed
- Persona bundle budget is 12288 bytes (worst-case implement bundle, enforced by
  `lib/test-persona-select.sh`). The four files that already existed total about 9.4 KB.

## fleet-controller 0.43.7 (2026-10-23)

Fleet-controller fixes (codebase review 2026-10-23, PO-2, PO-5, BE-13).

### Fixed
- `/fleet-controller monitor` removed spawn-queue entries and wrote PID-0 owner records, but spawned
  nothing. It now leaves the queue to fleetd and prints `PENDING:spawn` lines saying fleetd with
  `FLEETD_SPAWN_ENABLED=1` is required.
- Gate-stopped, exhausted and dead-lettered tickets were missing from status. `fleet_detect_all`
  has an `attention` array, shown as "Needs Attention" with a reason and next step.

### Security / Breaking
- fleetd POST `/dispatch` and `/stop` reject any `Origin` header (403), require `X-Fleetd-Token`
  from a 0600 token file in the state dir (401) and `Content-Type: application/json` (415). Any
  external caller must send the token.
## 0.71.9 / fleet-controller 0.43.6 (2026-10-23)

Docs and state diagram match the code (codebase review 2026-10-23, PO-1/3/4/16, FE-1..6).

Also fleet-controller 0.43.6.

### Fixed
- Docs said to approve by adding an `approved` label in Linear; approval is `/ticket-approve`.
  `/ticket-approve` and `/ticket-reject` are in the README command tables.
- Path B now includes `/ticket-planner resume --create`; `REPOS_ROOT` is documented as a required
  env var for the manifest layer.
- `docs/ticket-auto-pipeline-diagram.html` showed 10 of 20 triggers, put VERIFY after PR-REVIEW and
  had the wrong UAT rule. It is now drawn from an embedded trigger list.
- Landing page says 11 phases and no longer scrolls sideways on phones; planner diagram no longer
  calls live settings unimplemented.

### Added
- `skills/ticket-flow/check-diagram-drift.py`, run by `make check-generated`: fails when the
  diagram's trigger list differs from `workflow.json`.
## 0.71.8 / ticket-planner 0.24.2 / knowledge-curator 0.2.14 (2026-10-23)

Live bugs found by the determinism scans (codebase review 2026-10-23).

Also ticket-planner 0.24.2 and knowledge-curator 0.2.14.

### Fixed
- ticket-appraise wiki routing used `${#REPOS[@]}` on a string (always 1), and
  `prescan-route.sh --mode repos` listed `REPOS_ROOT` itself instead of the repos. Routing is now
  decided by `lib/wiki-route.sh`, counting only repos the ticket names.
- ticket-critique: a BLOCKED result with no BLOCKER finding now gets the needs-info comment
  (`lib/critique-status.sh`).
- `audit-drift-check.sh` compared Linear's internal id with the identifier and a date with full
  timestamps, so every ticket looked changed.
- The prescan `system.md` rebuild no longer wipes the contract-map rows it preserves.
- ticket-persona-refresh's malformed `find` command.
- ticket-planner: an explicit Consensus `Readiness: blocked` now halts before Crosscheck
  (`CONSENSUS_BLOCKED`).
- knowledge-curator: kc-sweep picks up plan files on its first run; kc-import takes the title from
  the `#` heading.
## 0.71.7 / fleet-controller 0.43.5 (2026-10-23)

Verify agent fixes (codebase review 2026-10-23, PO-8, FE-14..17).

Also fleet-controller 0.43.5.

### Fixed
- The verify pre-flight ran MCP tool names as shell commands and logged a false "MCP unreachable"
  every run. `lib/verify-preflight.sh` checks that a `playwright` MCP server is configured and
  logs one honest line.
- ticket-verify-agent now has the Playwright tools its skill uses (select, key press, dialog, hover,
  resize, …) and reads `nav-hints.md` directly. It waits for the page to settle before each
  snapshot and saves a screenshot per criterion.
- Hard-coded login steps and a default password are removed from verify, batch-verify, reproduce
  and `lib/config.sh`. The password comes from `UAT_TEST_PASSWORD` and is never echoed or posted.

### Breaking
- UAT verify requires `UAT_TEST_PASSWORD` (env or CLAUDE.md field) on each host.
## 0.71.6 / fleet-controller 0.43.4 (2026-10-23)

Router, merge and PR fixes (codebase review 2026-10-23, DET-RV-3/4/16, DET-IP-4/5/9).

Also fleet-controller 0.43.4.

### Fixed
- **Auto-merge**: new `lib/auto-merge.sh` checks `merge_blocked_reason` (Merge Policy) first and
  does not merge when the PR head cannot be read. fleetd `run_auto_merge` skips when an epic Merge
  Policy is set.
- Verify retry decisions (`lib/verify-retry-decide.sh`) use only the latest verify result, so
  "attempt 1 FAIL, attempt 2 PASS" no longer re-implements.
- Verify checkpoints (`lib/verify-checkpoint.sh`) are scoped to the current attempt; detect-resume
  emits `VERIFY_CHECKPOINT` instead of the unhandled `VERIFY_FROM=checkpoint`. fleetd mirrors it.
- `lib/implement-diff-check.sh` writes `IMPLEMENT|commit-push|skip` when no worktree changed, so
  pr-review's no-diff exemption can fire.
- `lib/conflict-marker-scan.sh` blocks only on real `<<<<<<<` / `=======` / `>>>>>>>` sequences; a
  markdown `=======` underline no longer blocks a merge.
- pr-iterate's `gh pr` calls pass `--repo` (`lib/pr-repo-resolve.sh`).
## 0.71.5 / fleet-controller 0.43.3 / ticket-planner 0.24.1 (2026-10-23)

Linear client hardening (codebase review 2026-10-23, BE-3/4/8/9/10/11).

Also ticket-planner 0.24.1 and fleet-controller 0.43.3.

### Fixed
- `get_comments` / `get_issue_history` (and `tracker_read`) reported a Linear outage as `[]` with
  exit 0. They now exit non-zero; `ticket-setup` aborts on it, as it already did for `get_issue`.
- All curl calls have connect and total timeouts.
- The API key is no longer passed as a curl argument, so it does not appear in the process list.
- Create mutations are no longer retried after an ambiguous failure (timeout, reset, 5xx, empty
  body), which could duplicate issues and comments. They retry only when never sent or rate-limited.
- Rate-limit detection now matches Linear's real signals (HTTP 429 / `RATELIMITED`).
- `spawn_write_env` escapes `\ " $` and backticks, so values with `&` or quotes survive and `$(...)`
  is not executed when the env file is sourced. Non-sourcing readers undo the escaping.

The planner's Linear client got the same changes.

### Changed
- `get_comments` / `get_issue_history` callers must handle a non-zero exit on outage.
## 0.71.4 (2026-10-23)

One plan-artifact resolver (codebase review 2026-10-23, DET-IP-2, DET-AP-4, DET-IP-13).

### Fixed
- Five separate plan/change-dir lookups matched ticket IDs by substring, so `TEST-7` could pick up
  `test-77-*`. `lib/ticket-dir.sh` now owns one resolver (with a `plan` / `change-dir` CLI) that
  matches only the exact ID or `<id>-` prefix; every script and skill caller uses it.
- gate-reconcile read `$NOTES_PATH` before setting it, so an openspec ticket with no EXEC line
  resolved to `simple-fix.md`.

### Changed
- Two change directories for one ticket now stop the pipeline (`ambiguous`) instead of one being
  picked silently.
## 0.71.3 (2026-10-23)

`lib/flow-run.sh` (codebase review 2026-10-23, DET-IP-1 / DET-RV-20).

### Fixed
- Skills ran `/ticket-flow …; _rc=$?` inside bash blocks. `/ticket-flow` is a slash command, so
  `$?` meant nothing and the verdict-gate (exit 11) branches could never fire. All 12 sites, plus 3
  inline copies of the flow.sh lookup, now call `lib/flow-run.sh`, which finds flow.sh through
  `tap_cache_find`, records failures and returns flow.sh's own exit code (documented: 9/10 fence,
  11 verdict gate, 127 not found).
- ticket-verify's agent is told to use the wrapper through Bash; it has no Skill tool.
## 0.71.2 / fleet-controller 0.43.2 (2026-10-23)

`flow.sh` fence, outbox and flag fixes (codebase review 2026-10-23, ARCH-1/2/10, QA-1/2/4/5/6/7, BE-1/2/5).

### Fixed
- **Fence generation**: `flow.sh` now defaults its generation from `FLEET_GENERATION` and passes it
  on to `emit_event`. Before, no caller passed `--generation`, so with `FLEET_FENCE_ENFORCE=true`
  every transition on a ticket fleetd had ever killed exited 9 and the manifest froze. Malformed
  generation values and fence files are now refused.
- **Lost events**: `pending_event` is cleared only after a successful emit. A failed replay exits
  12 and leaves the manifest unchanged, instead of reporting `success:true` with no outbox line.
- `--dry-run` writes nothing. Unknown flags and flags missing a value are rejected instead of
  running a real transition. fleetd now passes trigger data with `--data`.
- One torn outbox line no longer resets `seq` to 1 or disables idempotency dedup.

### Changed
- A caller with no generation and no `FLEET_WORKER_PID` (a human command, or fleetd itself) is not
  fenced.
## 0.71.1 / fleet-controller 0.43.1 (2026-10-23)

Every test file now runs in CI (codebase review 2026-10-23, QA-3 / QA-11).

### Fixed
- Six test files (176 cases, including the only coverage of `observer.py`) were never listed in the
  Makefile, so CI never ran them. They are now registered under `test-lib` / `test-fleetd`.
- Five tests passed whatever the code did. Each now asserts, and was shown to fail against a
  deliberately broken implementation. The dry-run test no longer calls the real Linear API.

### Added
- `scripts/check-test-registration.sh` and the `check-test-registration` make target: fail when a
  test file on disk is not referenced by the Makefile, or the Makefile lists a missing file. Runs
  before `make test` and as its own CI step.

## 0.71.0 (2026-10-23)

Complexity classifier calibration (`complexity-classifier-calibration`). The retro metric that
was meant to tune the appraisal classifier rewarded the wrong direction, and the classifier
itself let a small irreversible change through without a human. This fixes the measurement
first, then the model.

### Breaking — retro JSON
- **Removed** `complexity_accuracy`, `complexity_accuracy_n`, `complexity_accuracy_min_n`,
  `complexity_accuracy_suppressed`, `complexity_over_count`, `complexity_under_count`, and the
  `COMPLEXITY_ACCURACY_MIN_N` override. `complexity_accuracy` scored `complex` + `Smooth` as a
  miss, but a `complex` classification *causes* the delegated investigation, openspec plan and
  human gate that plausibly made it Smooth. Raising the number meant classifying more tickets
  `simple` — the expensive error direction.
- **Added** `complexity_calibration`: the declared × outcome `matrix`; `false_simple_rate`
  computed from the `declared=simple` row only (**polarity inverted** — minimise it, where
  `complexity_accuracy` was maximised); `simple_row_n` / `min_n` / `suppressed` (the #367
  small-sample floor, now `COMPLEXITY_CALIBRATION_MIN_N`, default 3); `false_simple_tickets`;
  `unscoreable` counts for incomplete pairs; and `confounded_rows` / `confounded_reason` marking
  the complex row as excluded from every rate. `complexity_predictions` is unchanged. Migration:
  `complexity_over_count` → `matrix.complex.Smooth`; `complexity_under_count` →
  `false_simple_tickets | length`.

### Changed
- **`ticket-appraise` Step 2.5 is a weighted score.** Multi-service and Cross-layer weigh 2;
  Reversibility, Prior rejection, Cross-layer with the framework-migration marker, and Blast
  radius (`BLAST_OVERRIDE=complex`, #413 additive exemption included) weigh 3; threshold 3. A
  strict superset of the old "2 or more axes" rule — nothing that escalated before de-escalates.
  The framework-migration and blast-radius overrides are folded into the table. New escalations:
  Reversibility alone and Prior rejection alone.
- **New Reversibility axis**: schema migrations, destructive data changes, payment/billing paths,
  breaking public API changes, auth/authz rule changes, no-revert changes. Migrations and payments
  moved out of Cross-layer (no double count).
- **`## Complexity` records the arithmetic**: new `**Weighted score:** N (threshold 3)` line and
  `axis:weight` entries in `**Axes fired:**`. `**Score:**` is still exactly `simple`|`complex`, so
  `get_complexity`, `gate-check.sh` and the tracker contract are unchanged.
- **Fast path evaluates Reversibility** (escalation-only). `lib/appraise-fast-path.sh` gains
  `detect_reversibility_trigger`, a deterministic keyword scan over the description and Planner
  Context run inside `generate_fast_path_notes`; the appraise agent then judges the full trigger
  list. A `Conservative` planned ticket carrying a migration no longer auto-approves.
- `/ticket-retro` reports and `templates/complexity-drift.md` read `complexity_calibration`; the
  `complexity-drift` meta-code fires on unsuppressed false-simples, never on `complex` + `Smooth`.

### Fixed
- `retro.sh` resolved a ticket's directory with `find . -name "${ID}*"`, so `CRE-1` could read
  `CRE-12--…/notes.md` and record another ticket's declared complexity. It now matches
  `{ID}--*` at depth ≤ 2, like `resolve_ticket_dir`.

### Tests
- `lib/tests/test-retro-complexity-accuracy-scope.sh` → `test-retro-complexity-calibration.sh`
  (12 cases: #367 window scope kept, matrix cells, spec worked example 0.250, null on no
  scoreable pair, unscoreable counts, false-simple list, floor + override, removed fields).
- `lib/tests/test-appraise-fast-path.sh`: 8 Reversibility cases (escalation, no de-escalation,
  unknown strategy, keyword positives/negatives, no stale description leak).

## fleet-controller 0.43.0 (2026-10-23)

Features keep shipping behind default-off flags, and nothing listed them in one place. A new
skill, `/fleet-controller:fleet-features`, shows every flag, whether it is on in a workspace and
where that value comes from, and recommends what to turn on, prerequisites first.

### Added
- **Feature catalog** `fleet-controller/features.json`: 39 boolean flags across fleet-controller,
  ticket-auto-pipeline and ticket-planner. Each entry has the code's default, the value that means
  on, a category (`feature`, `safety`, `strictness`, `debug-escape-hatch`, `intentional-off`),
  a one-line summary, prerequisites, a recommendation and the doc to read.
- **`lib/fleet-features.sh [--workspace DIR] [--json] [--no-env]`**: resolves each flag's effective
  value and source. The order is process env, then `export` lines in `fleet-start.sh` (parsed as
  text, never run), then `.env` in `.claude/settings.local.json`, then the catalog default. It
  marks unmet prerequisites and never prints a value whose name contains KEY, TOKEN, SECRET, PASS
  or HEADERS.
- **`/fleet-controller:fleet-features` skill**: groups the script's JSON into already on,
  recommended, situational, strictness knobs and leave-alone, then lists the exact lines to add
  to `fleet-start.sh` (fleetd) or `settings.local.json` (interactive sessions). Read-only.
- **Drift gate** `lib/tests/test-fleet-features.sh`: scans plugin source for shell
  `${NAME:-false|0|off|true|on}` and Python `os.environ.get(...)` boolean defaults. It fails on
  a flag that is not in the catalog or the test's commented ignore list, on a catalog default that
  disagrees with the code, and on a catalog entry the code no longer has. **A new opt-in flag now
  needs a catalog entry.**

### Fixed
- **`FLEET_AUTO_RESTART` docs**: the README and CLAUDE.md said it defaults to `true`. Only
  `fleet_can_restart` (orphan reconciliation) reads unset as `true`. `fleet-detect.sh` and
  `fleet-dashboard.sh` read unset as `false` and degrade KILL+RESTART to KILL. The docs now
  describe the split. The code is unchanged.

## 0.70.0 / ticket-planner 0.24.0 / fleet-controller 0.42.10 (2026-10-22)

Planner Refinement now converges instead of re-rolling the same ticket forever
(`planner-refinement-convergence`). Semantic findings get an identity and a per-ticket round
count, so a repeat scan can tell a carried finding from evaluator drift. Non-structural findings
stop blocking after a round limit and travel to ticket-auto appraisal instead. Refinement also
notices when a ticket's Linear description no longer matches the body it evaluated.

### Added
- **Rounds and the round limit**: each new body a ticket is scanned on is one round, stored in a
  new `ready.lineage` key (`set_ticket_lineage`; `set_ticket_semantic` never touches it). Every
  finding has an id (code + anchor section or acceptance-criteria item + normalised quote) and a
  `new`/`carried`/`drift` label. From round `PLANNER_REFINEMENT_MAX_ROUNDS` + 1 (default 2) a
  non-structural finding is stored as advisory with `demoted: "round-limit"`. A rewrite of 50% or
  more of the sections restarts at round 1. Each round writes a
  `META|refinement-round|done|<TID> round=… new=… carried=… drift=… resolved=… unverified=… reset=…`
  trend line.
- **Drift demotion**: from round 2, a new finding on an unchanged unit that holds no open carried
  finding is evaluator drift and is demoted (`demoted: "drift"`). The structural codes
  (`NEEDS_HUMAN_DECISION`, `CONTRADICTORY_REQUIREMENTS`, `UNSTATED_DEPENDENCY`,
  `INTENT_AC_MISMATCH`; `DOR_SEMANTIC_STRUCTURAL_CODES`) always block, and so do the deterministic
  test-data codes and the bash-owned `SEMANTIC_*` codes. An overridden list logs
  `META|refinement|warn|policy override`.
- **Section-scoped staleness**: section and unit hashes are stored on the verdict
  (`ready.section_hashes`, `ready.unit_hashes`). An edit only to `Related Tickets`
  (`DOR_SEMANTIC_INERT_SECTIONS`) rebases the verdict instead of staling it. Any other edit records
  `semantic.changed_sections`, and the next scan is told which sections changed.
- **`resume --converge --only <TIDs> [--by <name>]`**: releases the named tickets from their stored
  verdict without a rescan. Every blocking, verified, non-structural finding becomes advisory with
  `demoted: "converge"` and the operator's name. Stale or edited verdicts are refused. One-shot
  (`converge` config key); logs `META|refinement-converge|done|skip`.
- **Audit demotion, shipped dark**: under `PLANNER_REFINEMENT_AUDIT_DEMOTE=true` (default `false`),
  an audit that disputes an allow-listed heuristic code (`VPLAN_ROW_GAP`, `VPLAN_UNVERIFIABLE`,
  `AC_VAGUE`, `AC_IMPLEMENTATION_ONLY`, `NAV_PATH_MISSING`) and quotes the code's own section
  (new `AUDIT_n_QUOTE` key) moves it to advisory, recorded in `ready.demoted` and bound to the body
  hash. Only the first audit per body hash counts; more than `DOR_AUDIT_DEMOTE_MAX` (default 2)
  qualifying codes is refused as a blanket dispute. `META|refinement-dispute` lines record both.
- **Body baseline and drift halt**: the new shared `lib/body-baseline.sh` hashes Linear's own
  rendering. TicketGen records the baseline (`planner/linear-baseline.sha`), and `body.md` takes
  Linear's text when Linear stored a different rendering. Each Refinement scan reads every child
  from Linear once (`PLANNER_REFINEMENT_DRIFT_CHECK`): a Linear-only edit is adopted
  (`META|refinement|step|<TID> body adopted from Linear`). A conflicting or local-only edit adds
  the blocking `BODY_DRIFT`; `PLANNER_REFINEMENT_DRIFT_MAX_FAILS` (default 3) failed reads in a row
  add `BODY_UNVERIFIED`. Neither can be waived. `--refresh-bodies` now checks every child (ready
  and waived included), rewrites only drifted ones, keeps waivers, and works on a Completed
  initiative. The halt offers it as a headless `flag:refresh-bodies` question (new binding in
  `human-hold-parse.sh`).
- **Refinement carry-over in appraisal**: `lib/refinement-carryover.sh`, called from
  ticket-appraise Step 2.1, writes advisory and demoted findings into notes.md as
  `## Refinement Carry-over`. `SCOPE_AMBIGUOUS` is a `[needs-human]` Open Question; `MISSING_CORE_AC`
  is a `### Test candidates` entry that ticket-implement tests (or gives a reason for) and
  ticket-verify reports as a non-failing carry-over check. Everything else is `[agent-resolvable]`
  and never holds. The same step checks a ready planned ticket for body drift: it logs
  `META|body-drift|info|<class>` and adds a `[needs-human]` question keyed
  `(carry-over body-drift:<hash12>)`, so an answered question stays answered for that text and a
  later edit raises a new one.
- **Check profile**: `ready.check_profile` (`planner-strict`) records the strictness the verdict
  was computed under, and `ensure_ticket_readiness` recomputes under it at dispatch.

### Changed
- **Evaluator `dor-semantic-v3`**: the block schema is unchanged. Rounds start at 1 on the bump.
- **Refinement halt report**: per-ticket `Round:` line, labelled findings (`Blocking (new)`,
  `Blocking (carried since round <k>)`, `Structural drift (blocks)`, …), a
  `Demoted (does not block):` list, a `Converge (no rescan):` hint, and a closing
  `## Demoted findings on ready tickets` section. The old `Semantic finding [sev] …` lines are
  gone. Waive commands and waive questions are no longer offered for `BODY_*` codes or demoted codes.
- **fleet-controller 0.42.10**: the not-ready dispatch summary and the readiness notification drop
  the `waive:` hint for a disputed code that is in `ready.demoted`. Report text only; dispatch
  decisions are unchanged.

### Fixed
- **`manifest-write.sh` swallowed the caller's stderr**: `_manifest_readiness_unlock` ran
  `exec 200>&- 2>/dev/null`, which redirected the calling shell's stderr to `/dev/null` for good
  after the first readiness write. Later warnings in the same shell disappeared. It now runs
  `{ exec 200>&-; } 2>/dev/null`.
- **Repeated per-ticket `done` lines were dropped**: new `PLANNER_REPEATABLE_META_STEPS`
  exempts the per-ticket `META` record steps from the planner's duplicate-`done` suppression.

### Upgrade notes
- **v3 migrates unchanged v2 verdicts in place**: at the start of the scan,
  `dor_semantic_migrate_v2` re-labels a stored v2 verdict whose body is unchanged (no agent runs,
  round 1, `migrated_from: "dor-semantic-v2"`). Only tickets edited since are rescanned, so the
  bump does not stall an epic.
- **First drift check**: an initiative created before this release has no baseline. Its first
  Refinement run records one when Linear matches `body.md`, and raises `BODY_DRIFT` when they
  differ. Release it with `/ticket-planner resume <INIT> --refresh-bodies`.
- **Version coupling**: ship ticket-auto-pipeline 0.70.0 first or together with ticket-planner
  0.24.0. The planner resolves `body-baseline.sh`, `dor_semantic_migrate_v2` and the lineage
  and demotion writers from ticket-auto-pipeline. Against an older ticket-auto lib the drift check
  and the v2 migration are skipped, and no rounds or demotions are recorded.

## 0.69.8 (2026-10-22)

The adversarial review in `ticket-appraise-exec` Step 3.6 now knows which round it is on
([#203](https://github.com/willard-pro/claude-plugins/issues/203)). Before this, every re-run sent
the reviewer the same prompt, and a BLOCKED verdict always meant "add detail and re-run". A plan
whose approach was wrong could block round after round with no point at which anyone asked about
the approach.

### Added

- `lib/adversarial-rounds.sh`: `adversarial_round_count <LOG_FILE>` prints the number of
  consecutive `META|gate-stop|fail|ADVERSARIAL_BLOCKED…` lines since the last PASS/WARNINGS
  review. It matches the code by prefix, so trailing detail text is fine. `META|recovery` lines,
  including the operator's `manual-recovery … plan revised` note, do not reset the count, because
  they appear between every pair of rounds. A missing log prints 0. It always returns 0, so it is
  safe under `set -euo pipefail`. Tests: `lib/tests/test-adversarial-rounds.sh`.
- Step 3.6 computes the round before it spawns the reviewer. From round 3 on (two or more prior
  blocks) it appends an **Approach review** to the prompt. The reviewer must answer three
  questions: is the plan fighting a documented framework limitation, which earlier-round
  constraints are soft, and is there a smaller-surface alternative. It ends with
  `**Approach:** KEEP` or `**Approach:** RECONSIDER — <alternative>`.

### Fixed

- Step 3.6 wrote the `ADVERSARIAL_BLOCKED` gate-stop and stopped before it wrote
  `EXEC|adversarial-review|done|BLOCKED`, so a blocked round never logged `done` and never wrote its
  verifier result. The `done` line and `write_verifier_result` now come first, for every verdict.
- `write_verifier_result … attempt=1` was hardcoded. It is now the round number.
- The gate-stop detail now carries the round (`ADVERSARIAL_BLOCKED — round N — …`). The code is
  still the first word, so `exit-path.sh` and `detect-resume.sh` prefix matching is unchanged.
- `detect-resume.sh` treated any `adversarial-review|done|` line after the last
  `ADVERSARIAL_BLOCKED` as "resolved". With the new ordering, a run that dies between `done|BLOCKED`
  and its gate-stop would have resumed past the review. Only `done|PASS` or `done|WARNINGS` now
  resolves the block.

## 0.69.7 (2026-10-22)

`flow.sh` no longer aborts on its warn-only ILLEGAL_TRANSITION heartbeat ([#530](https://github.com/willard-pro/claude-plugins/issues/530)).

### Fixed

- A trigger whose `from` is an array (`appraise-start`: `["Backlog","Todo"]`) fired on a ticket
  whose manifest stage did not match, such as a brand-new ticket with no manifest, made
  `flow.sh` exit 1 whenever `HB_LOG_FILE` was set. The ILLEGAL_TRANSITION check interpolated the
  pretty-printed multi-line array into a JSON string, `hb_write` rejected the invalid DETAIL with
  rc 1, and `set -e` ended the script before the transition ran. The router's STEP_1 claim
  failed, so every new ticket stopped before APPRAISE. The array is now joined to `Backlog,Todo`
  for both the pipeline-log line and the heartbeat.
- Every heartbeat DETAIL in `flow.sh` is now built by jq (`_hb_detail`) instead of string
  interpolation, and every `hb_gate` call goes through `_hb_gate`, which ignores a rejected
  entry. A heartbeat is advisory and can no longer change `flow.sh`'s outcome. Before, a
  rejected heartbeat on the precondition, fence-guard or verdict-gate path turned the intended
  exit 8/9/10/11 into exit 1. The fence-guard DETAIL interpolated `fenced_gen`/`caller_gen` as
  bare JSON numbers, so an empty value made it invalid.
- `hb_write` is unchanged: it still returns 1 on a malformed or nested DETAIL. Its tests and
  `pipeline-heartbeat-format.md` define that contract, so callers that must not fail are
  responsible for guarding the call.

## 0.69.6 / fleet-controller 0.42.9 (2026-10-22)

Four gate-reconcile and pipeline-log fixes.

### Fixed
- **Gate-reconcile cycle counter double-counted.** Each cycle is logged twice (the agent's own
  `done|cycle#N|held: ...` line and the router's `spawn_agent_post` echo), and the post's last-line
  dup guard misses the echo whenever a META line lands in between, so two cycles could count as
  four and trip `RECONCILE_EXHAUSTED` early. `RECONCILE_CYCLE` now counts distinct cycle numbers —
  identically in `detect-resume.sh`, fleetd's `resolve_loop_counters`, the skill's `RECONCILE_N`
  and `run-summary.sh`'s `reconcile_cycles`.
- **Gate-reconcile amended the wrong plan.** `ticket-gate-reconcile` looked for the openspec change
  under `$TICKET_DIR` and took the first directory listed. It now resolves this ticket's own change
  under the tickets-repo root `openspec/changes/` by whole ticket id, and logs
  `GATE|reconcile|fail` and stops when there is none.
- **Gate-reconcile start heartbeat never written.** It used status `start`, which `heartbeat.sh`
  rejects; it now uses `info`. A structural test checks every literal `hb-wrap.sh` call in skills
  and agents against the status enum.
- **`_plog` dropped any entry whose MSG contained `|`.** It now replaces `|`, CR and LF with a
  space and always writes one 5-field line, so the entry is no longer lost where stderr is
  discarded.

## 0.69.5 (2026-10-22)

PRs opened by the VERIFY phase now always leave a `META|pr-created` record, so merge-poll can poll
them and blocked-by dependents are released after a human merges the PR (#525).

### Fixed
- **VERIFY-opened PRs had no repo**: ticket-verify's PR capture was a bash block in its SKILL.md.
  The agent ran its own version of it, logged `VERIFY|pr-open|done|<url>` and never wrote
  `META|pr-created`. The run event then carried `pr.repo: null`, merge-poll wrote `unknown-repo`
  once and never polled again, and `ticket_pipeline_merge_state` stayed `unknown` after the merge.
  Operators had to append `META|manual-merge` by hand to release dependents.
- **One writer for the marker**: new `lib/pr-evidence.sh`. `record_pr_created [--new] <LOG> <TID>
  <URL> [--epic]` writes `pr-created` once per PR per run and, with `--new`, emits the `pr-opened`
  outbox event (idempotency-keyed on the PR). ticket-verify Step 6 and `epic_branch_open_pr` both
  call it; the `pr-opened` vocabulary entry names it as the emitter.
- **Verified backfill before the outcome**: `pipeline-finalize.sh` runs `pr_evidence_backfill`
  just before `META|outcome`, only when the run has no `pr-created` record at all. Candidates are
  GitHub PR URLs on VERIFY or PR-REVIEW lines and bare `checkout-pr` numbers. Each is recorded
  only when its repo is one of the ticket's worktree remotes and `gh pr view` reports the ticket
  branch as its head. Agents link related or upstream PRs in free text on those lines, and a wrong
  PR's merge would release dependents early, so anything unverifiable (gh fails, `REPOS_ROOT`
  unset, worktrees gone, other head branch) gets a `META|pr-evidence|warn|` line instead.
  Backfilled records carry `"backfill":true`, emit no event, and lose to any real record in
  `ticket_pipeline_pr_ref` and `run-summary.sh`.
- **`ticket_pipeline_pr_ref`** now reports the earliest line naming the PR, so a backfilled marker
  written after `merge-decision|done|merged` does not hide that merge record.

### Upgrade notes
- Runs that already finished with `unknown-repo` are not re-polled. Release their dependents with
  `META|manual-merge` as before.
- Not in this release: a fleet WARN when merge-poll writes `unknown-repo` for a blocker.

## 0.69.4 / fleet-controller 0.42.8 (2026-10-22)

A `needs-info` flag no longer outlives the answer to the questions that set it. Before this, an
answered ticket kept reporting `FLAG_NEEDS_INFO` and stayed not-ready until a full re-appraisal.

### Fixed
- **Stale `FLAG_NEEDS_INFO` in a cached readiness verdict**: `check_ticket_ready` records
  `FLAG_NEEDS_INFO` in `ready.missing` from the live manifest flag, but `ensure_ticket_readiness`
  only invalidated its cache on a body edit. After `needs-info-resolved` cleared the flag, an
  unchanged-body cache hit still returned not-ready with `FLAG_NEEDS_INFO`, and Check 2.7e
  gate-stopped `TICKET_NOT_READY` even after `/ticket-approve`. Every cache hit now re-derives that
  one code from the live flag and writes the corrected verdict back through `set_ticket_readiness`
  (waivers and a still-matching semantic verdict are preserved).
- **Released human hold now clears `needs-info`** (fleet-controller 0.42.7): fleetd applied
  `needs-info` when it created a human hold but nothing cleared it when the human answered. After
  a `human` hold is released, `_hold_reconcile_pass` calls the new
  `gate_hold.clear_needs_info_on_release`, which runs the existing `needs-info-resolved` trigger
  only when the manifest carries the flag. No new trigger or event; `gate` holds are unaffected.

## fleet-controller 0.42.7 (2026-10-22)

fleetd's hold-reconcile pass no longer gate-stops every held complex ticket, and a reconcile
gate-stop is recorded once per hold instead of on every pass (#529).

### Fixed
- **Empty scratch log in the reconcile probe**: `run_entry_gate` ran `gate-check.sh --mode entry`
  against an empty scratch log. The gate reads the artifact type from the log it is given, found no
  `EXEC|create-artifact|done|` line, defaulted to `simple-fix`, and gate-stopped every held openspec
  ticket on `COMPLEXITY_ARTIFACT_MISMATCH`. The scratch log is now a copy of the ticket's real
  pipeline log, and only the lines the probe adds are returned. A no-change poll still writes
  nothing to the real log.
- **Unbounded gate-stop loop**: a `GATE_STOP` left the hold row in place, so the next pass probed
  again and appended the same gate-stop pair again — about 350 times for one ticket. The
  supervisor's marker is now `<CODE> — hold <hold_id>`, and `reconcile_hold` skips the probe while a
  marker for the current hold (written at or after its `held_at`) is in the log. The code stays the
  message prefix, so `exit-path.sh` classifies it as before.

## 0.69.3 (2026-10-22)

Releasing a file lock no longer silences the caller's stderr.

### Fixed

- `_manifest_readiness_unlock` (`lib/manifest-write.sh`), `_adr_unlock` (`lib/adr-store.sh`) and
  `board_cursor_unlock` (`lib/board-cursor.sh`) closed their lock fd with
  `exec N>&- 2>/dev/null`. A bare `exec` applies its redirections to the current shell, so after
  the first unlock every later stderr write in that shell went to `/dev/null` — warnings from a
  second readiness write, for one, vanished. Each now runs `{ exec N>&-; } 2>/dev/null`, which
  scopes the redirect to the close. Regression checks added to `test-adr-store.sh` and
  `test-board-cursor.sh`.

## 0.69.2 (2026-10-22)

Branch resolution now finds the epic manifest of a planner-created epic
([#524](https://github.com/willard-pro/claude-plugins/issues/524)). Before this, every child of such
an epic branched off the directive's base, its PR targeted that base, and its Merge Policy came out
empty, so PR review could merge straight past a `manual` policy. The only trace was
`source=default` in `META|branch-context`.

### Fixed
- **Epic lookup id**: EpicGen writes the epic manifest under the epic's identifier
  (`initiatives/<EPIC>/epic/manifest.json`). `resolve_branch_context` looked it up by the parent's
  tracker UUID, and `resolve_uat_policy`/`resolve_merge_policy` by the ticket manifest's
  `initiative` (`INIT-<n>`, which has no `epic/` directory). All three now go through the new
  `resolve_ticket_epic <TID> [candidate...]` in `manifest-read.sh`. It tries each candidate (the
  parent identifier, then the UUID), then the ticket's `initiative` when that is itself an epic,
  then the epic whose `children[]` lists the ticket. A hit through a symlink resolves to the real
  epic directory name, so the operator workaround symlinks still work and can now be removed.
  fleet-controller already keys epics by directory name and needed no change.
- **`EPIC_ID` in `BRANCH_CONTEXT_RESULT`** is now the resolved epic id (or the parent identifier)
  instead of the tracker UUID.

### Added
- **WARN on an unresolved directive**: when the parent's description carries a `## Branch
  Directive` but no epic manifest resolves, `resolve_branch_context` prints a `WARN` on stderr
  naming the parent and pointing at `manifest-backfill.sh`. Resolution still falls back to the
  default, as before.

## 0.69.1 (2026-10-22)

`VPLAN_ROW_GAP` no longer counts checkboxes that sit outside the Acceptance Criteria section
([#535](https://github.com/willard-pro/claude-plugins/issues/535)).

### Fixed
- **`_dor_ac_count` scoped to `## Acceptance Criteria`** (`lib/dor-check.sh`): it counted every
  `- [ ]` / `- [x]` line in the whole body, so an `## Environment` checklist (`- [X] Local`,
  `- [ ] UAT`) added to the criteria count and raised a false `VPLAN_ROW_GAP` on a Verification
  Plan with one row per criterion. Under `DOR_STRICT_VPLAN=true` that was a hard not-ready. The
  count now covers only the section, up to the next `#`/`##` heading (`###` subsections stay in).
  The whole-body count is the fallback only when the section is absent or empty. The Verifiable
  column parser from [#514](https://github.com/willard-pro/claude-plugins/issues/514) is unchanged.

## grill-me 0.3.0 / ticket-planner 0.23.0 (2026-10-22)

grill-me now asks where test data comes from, and the planner's Discovery phase reads the answer
(`grill-test-data-dimension`). ticket-auto-pipeline is unchanged.

### Added
- **grill-me `test_data` dimension**: profile `product-idea` 1.1.0 gains a non-critical "Test
  Data" dimension (weight 6) after Edge Cases. Its probes ask whether verification needs data to
  exist beforehand, where realistic data comes from (seed set, named supplier, or synthetic),
  whether any of it is production or personal data, and who keeps it current. An idea that needs
  no prepared data uses the exact evidence `_No prepared data needed_`. To keep weights even,
  constraints and dependencies go from 8 to 6 and edge_cases from 6 to 4. Critical weights and
  thresholds are unchanged.
- **Generic sections in the sealed intent**: `grill-render.sh` renders any profile dimension
  outside the ten v1 ids as a `## <label>` section between Edge Cases and Assumptions (label
  CR/LF and leading `#` stripped). A v1 result renders byte-identically (golden test). The seal is
  unchanged; the new section is inside the hashed bytes.
- **Discovery reads the intent's `## Test Data`**: when `artifacts/intent.md` has a `## Test Data`
  section with real content (first heading only; `_None identified_` and `_No prepared data
  needed_` count as empty), the Discovery prompt adds one paragraph that points at it and maps a
  named supplier to `external:`, a named seed or export to `exists:`, and synthetic data to
  `generate`. Only the path is interpolated. With no such section the prompt is byte-identical
  (golden test). New test `test-planner-intent-testdata.sh`.

### Upgrade notes
- **Headless grill-me runs that span the upgrade**: a round-1 `assessment.json` written before
  the upgrade has no `test_data`. The next fold/score treats it as missing (readiness −6, with a
  warning), may ask one `grill:test_data` question, and may turn a `NEXT=seal` into `emit`. This
  is expected; there is no shim.
- **dexter**: no code change. Re-pin grill-me and ticket-planner together. A headless round may
  ask one extra `grill:test_data` question, so Slack question count and cost can rise by one per
  run.
- Intents sealed before 0.3.0 still verify, and Discovery renders exactly as before for them.

## 0.69.0 / ticket-planner 0.22.0 (2026-10-22)

The semantic Definition-of-Ready evaluator gains an **advisory** test-data backstop
(`dor-semantic-test-data-gap`). It catches acceptance criteria that need data to exist before they
can be verified when the planner's keyword heuristic missed them.

### Added
- **`TEST_DATA_GAP` semantic code** (dimension `test_uat`): fires when a criterion needs records,
  users, files or state, and the Test Data Prerequisites section neither lists that data nor names
  its source. `DETAIL` must name the data; an empty `DETAIL` rejects the block. Thresholds,
  timeouts, attempt counts and HTTP statuses are not data. `UNSTATED_DEPENDENCY` no longer covers
  "prior state", so one issue gets one code.
- **Advisory only, fixed in code**: the new constant `DOR_SEMANTIC_ADVISORY_ONLY_CODES="TEST_DATA_GAP"`
  makes it advisory whatever `DOR_SEMANTIC_ADVISORY_CODES`, the strict flags or the ticket type say.
  It never joins `ready.missing` and never blocks dispatch. A non-verbatim quote still raises
  `SEMANTIC_UNVERIFIED`, as for every code.
- **Refinement reporting** (ticket-planner 0.22.0): `META|refinement-testdata|warn` lines (once per
  ticket per body hash), `planner_refinement_advisory_summary`, an `## Advisory test-data findings`
  section at the end of the halt report, the summary on the gate-pass branch, and the lines under
  Completed's Warnings.
- Golden fixtures 26–28 (two heuristic misses and a threshold-only negative control), canned
  scan/audit blocks, `lib/tests/test-dor-semantic-testdata.sh`, and a Semantic expectation list in
  the fixtures README for the manual live sweep.

### Changed
- **Evaluator `dor-semantic-v2`**: the block schema is unchanged (`SCHEMA_VERSION: 1`, four gaps),
  so every v1 block still parses. Refinement re-runs a cached v1 verdict once; initiatives past
  Refinement are not re-run. Waivers survive the re-run.

### Upgrade notes
- **Version coupling**: ship ticket-auto-pipeline 0.69.0 first or together with ticket-planner
  0.22.0. A new planner against an older ticket-auto lib finds no `TEST_DATA_GAP` findings and
  writes nothing. An older planner against the new lib stores advisory findings it never reports.
  An older parser that sees `TEST_DATA_GAP` rejects the block (one retry, then
  `SEMANTIC_UNAVAILABLE`), which only happens on a partial install.
- **Not yet blocking**: promotion to blocking, and suppression for a `TESTDATA_CONFIRM: none`
  answer, wait on a live golden sweep against the README's Semantic expectation list.

## ticket-planner 0.21.0 (2026-10-22)

A headless client can now ask a question back about the plan instead of answering the
open question (`planner-artifact-qa`). Only ticket-planner moves; ticket-auto-pipeline is
unchanged.

### Added
- **`lib/planner-artifact-qa.sh <INIT_ID> --question-file <f|-> [--qa-id <id>] [--about <QID>]`**:
  answers a question from a read-only snapshot of the initiative's artifacts and prints one
  JSON object (`status` `answered` or `not_in_plan`, `answer`, `sources`, `about_open`,
  `phase_running`, `snapshot_unstable`, `round`). It is the only planner code that spawns
  `claude`, and it does so as its own subprocess, so the sandbox does not depend on the
  caller's permission mode.
- **Four sandbox layers**: a throwaway read-only snapshot (single-link regular files only; no
  symlinks, dot-paths, `answers/`, `_qa/` or agent instruction files such as `CLAUDE.md`,
  `CLAUDE.local.md` or `agents*.md` in any letter case; 512 KiB per file, 4 MiB total; rebuilt
  once on a torn copy); a restricted argv (`dontAsk`, `--restricted`, `Read,Grep,Glob` only,
  no MCP, cwd = snapshot, question on stdin in a nonce delimiter, `env -i` allowlist,
  `timeout -k`, `--max-budget-usd 0.50`); a check of the session's `init` message; and a
  fingerprint re-check afterwards. Layers 3 and 4 fail with rc 5 and are never retried.
- **Grounding and cleaning**: an answer with no source in the snapshot becomes the fixed
  `That is not in the plan yet.`; the answer loses the snapshot path, tool-error lines and
  Slack control sequences, is redacted with the `_hh_redact` rules (copied verbatim, guarded
  by a drift test) plus `sk-ant-`, `github_pat_`, `glpat-` and unknown email addresses, and is
  capped at 1500 characters.
- **Exit codes** (its own table, not `planner-answers.sh`'s): 0 answered, 1 could not run,
  2 input rejected, 3 `NO_ARTIFACTS`, 4 `QA_MODEL_FAILED` (retry once with the same
  `--qa-id`, except `budget`), 5 `QA_UNSAFE_RUNTIME`/`QA_INTEGRITY`.
- **Audit**: one `ISO|QA|ask|<status>|qa_id=<id> rc=<n>` line in `<init>/qa.log` (no
  question or answer text) and a 0600 record `<init>/qa/<qa_id>.json` with cost and
  permission-denial counts. Nothing is written to `artifacts/` or `state.log`, and the open
  answers round is never touched.
- `lib/tests/test-planner-artifact-qa.sh` (116 checks, registered in `make test-planner`)
  with a stub CLI and fixtures captured from Claude Code 2.1.307.

### Requires
- `claude` 2.1.307 or newer, and GNU `timeout` (or `gtimeout`).

## 0.68.0 / ticket-planner 0.20.0 (2026-10-22)

A planning run now stops and asks when Specify could not source a business outcome
(`planner-specify-waiting-on-human`). Before, the `NEEDS_HUMAN_DECISION` marker sat in
proposal.md, the run went straight on to Review, and no one was ever asked. These versions
follow PR #528 (0.67.0 / ticket-planner 0.19.1); whichever of the two merges second rebases
its version lines.

### Added
- **Decision gate before Review** (ticket-planner): `lib/planner-specify-decisions.sh`.
  SKILL.md step 1c runs `planner_specify_gate` when the loop is about to dispatch Review, and
  halts (exit 0, no agent spawned, no phase line) while proposal.md has an open
  `**Outcome:** NEEDS_HUMAN_DECISION — <question>` under a `### O<n>` heading. The scan is
  line-anchored and fence-aware. A token it does not ask about is recorded once as a
  `META|specify-gate|warn` line. `status` shows `Review — waiting on N business decision(s)`.
- **`SPECIFY_DECISION` stop reason**: `planner-stop-describe.sh` asks one free-text question
  per open decision (`KIND input`, `AUDIENCE either`, id `decision-O<n>-<hash8>`, no options,
  no default). ticket-auto-pipeline's `human-hold-parse.sh` accepts the reason in v2 blocks.
- **`specify-answer:O<n>` binding**: `resume --answers` replaces the marker line with
  `**Outcome:** Human decision (verbatim, round N, <role>): "<answer>"` (one line, at most
  500 characters, comments, fences and the marker token neutralised). The first answer wins; an
  answer to a closed or edited decision is `UNKNOWN_QUESTION_ID`. The answer text is never
  written to state.log (`META|specify-answer` records only id, hash, round and who).
- **`__defer__` sentinel**: writes `**Outcome:** Deferred decision: <question>`. Documented
  beside `__skip__`/`__none__` in `docs/human-hold-schema.md`.
- **Intake lock**: every `--answers` intake now runs under a per-initiative lock
  (`flock` on `<state.log>.answers-lock`, else a bounded `mkdir` lock and exit 1 `INTAKE_BUSY`).

### Changed
- A run with an open `NEEDS_HUMAN_DECISION` now halts before Review instead of flowing through.
  `__defer__` restores the old outcome: Epic Gen carries the question into the epic unresolved
  (its prompt now names both `NEEDS_HUMAN_DECISION` and `Deferred decision:`). The Specify prompt
  is unchanged.
- Headless callers (dexter) must bump their pins and accept `SPECIFY_DECISION`,
  `AUDIENCE either` and `specify-answer:O<n>`; see the change's design notes on serialised answers,
  partial rounds and never auto-answering.

### Fixed
- `test-human-hold-parse.sh`: a failing case no longer aborts the whole file silently under
  `set -e`.

## 0.67.0 / ticket-planner 0.19.1 (2026-10-22)

The Definition-of-Ready check now agrees with the ticket templates it enforces, and
`NAV_PATH_MISSING` only passes on a real click path (`dor-template-intent-and-nav-path`).

### Fixed
- **Template INTENT failures**: a body filled in from `templates/improvement.md` or
  `templates/security.md` under the template's own headings failed `INTENT_MISSING`. The outcome
  aliases gain `Desired Behaviour` (and the US spelling `Desired Behavior`), the why aliases gain
  `Impact`, and the security template gains a `## Proposed Changes` section. The ticket-create
  skill's workaround (add an extra `## Proposed Changes`) is removed, and the planner prompt now
  lists the improvement and security heading pairs (ticket-planner 0.19.1).
- **Column-header nav-path false positive**: `_has_section_nav_path` accepted the bare words
  "navigation path" anywhere, so the planner Verification Plan's `Navigation path` column header
  alone satisfied the check on every planner body. It now accepts only a `## Navigation Path`
  (or `###`, optional colon) heading with non-placeholder content, a `**Navigation Path:**` label
  with text, a backticked `` `A > B` `` path, or a Verification Plan `Navigation path` cell that
  holds `A > B`.

### Changed
- **Entry gate stops header-only planned tickets**: the ticket-auto entry gate
  (`PLANNED_BODY_INCOMPLETE`, check 2.7c) now also stops in-flight planned feature/improvement
  tickets whose only nav evidence was the Verification Plan column header.
- Frontend-scoped bodies with no real click path now fail `NAV_PATH_MISSING` in the readiness
  check and the `Navigation Path` entry of the structural body check (planner Refinement and
  ticket-create). The nav flag also feeds the quality score's context dimension, so such bodies
  lose up to 0.6 of its points; `DOR_STATUS` is affected only through `NAV_PATH_MISSING`.

## 0.66.0 / ticket-planner 0.19.0 (2026-10-22)

Planner-cut tickets now arrive with test data that is derived, owned and loaded
(`planner-test-data-derivation`). #503–#505 caught test data that was described but unsourced;
this closes the three gaps that still got through — specs with no Verification Notes, all-`none`
rows whose criteria clearly need data, and nothing ever producing or loading the data. Contract:
`ticket-planner/docs/test-data-source.md` §3.

**ticket-planner 0.19.0**
- **Inventory + derivation**: Discovery writes an epic-wide `## Test Data Inventory` (entity,
  states, roles, volume, Source, Load via, privacy). Specify derives each Verification Notes row
  from the criterion's Given/When and writes `Source: generate` instead of hand-writing a
  test-data pack.
- **New Crosscheck codes**: `VERIFICATION_NOTES_MISSING` (blocking; `_LEGACY` warn),
  `TEST_DATA_IMPLIED` (blocking) / `TEST_DATA_IMPLIED_WEAK` (warn) — a two-tier heuristic with a
  unit denylist so "15 minutes" or "5 attempts" never count — `TEST_DATA_INVENTORY_MISSING` (warn),
  `TEST_DATA_SYNTH_FAILED` and `DEPENDENCY_CYCLE` (blocking).
- **`TESTDATA_CONFIRM` answers**: one hash-keyed line per spec in consensus.md (`none`,
  `generate: <desc>`, `exists:<where>`, `external:<who>`); a rewritten criterion re-asks. Headless:
  `planner-stop-describe.sh` asks `consensus-answer:testdata:<slug>` questions, and
  `planner-answers.sh` writes the line (stale hash → `STALE_QUESTION`).
- **Synthesis** (`lib/planner-testdata-synth.sh`, new Crosscheck sub-step `testdata-synth`): a
  deterministic, idempotent recompute that turns unowned needs into synth-marked chore specs
  (`<prefix>-test-data-pack` for shared needs, `<slug>-test-data` otherwise) with `make` seed,
  verify and reset targets and a `Seed channel:`, plus a sidecar `artifacts/testdata-synth.json`
  of Source overrides and `blocked_by` edges. Consumer specs are never edited; dispatched TD specs
  are never rewritten.
- **TicketGen** unions sidecar edges into dependencies, renders overrides as
  `seeded-by:<td-slug>`, always writes `## Test Data Prerequisites`, and creates TD tickets at
  Linear priority High. **EpicGen** stamps `**UAT Policy:** epic` on a shared-branch epic with TD
  specs unless the new `uat-policy` config key (`PLANNER_UAT_POLICY`) says otherwise.
- **Refinement** runs its DoR scan with `DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true`.

**ticket-auto-pipeline 0.66.0**
- **Seed-apply in VERIFY** (`lib/seed-apply.sh`, `ticket-verify` Step 1.6c): before UAT, runs the
  `Seed command:` then `Verify command:` of every merged test-data blocker, read from its local
  planner body only. Both must be `make <target>` / `make -C <relpath> <target>` and run as an
  argv list with no shell. A failure gate-stops `VERIFY_SEED_FAILED`.
- **BREAKING (gates)**: on a contract body, `dor-check.sh`'s `TEST_DATA_MISSING` and
  `TEST_DATA_UNSEEDED` are hard by default (chore/security exempt; `DOR_STRICT_TEST_DATA=false`
  demotes). `planned-ticket-body-check.sh` requires a non-empty `## Test Data…` section on planned
  feature and improvement bodies. Legacy bodies are unaffected.
- `test-data-engineer` persona v2: Seed/Verify commands must be `make` targets.
- `gate-check.sh`'s ticket-mode test seam is now opt-in (`GATE_CHECK_TEST_MODE=1` →
  `GATE_CHECK_TEST_TICKET_MODE`), inert in production.

## 0.65.0 (2026-10-21)

New persona for tickets whose deliverable is test data: **`test-data-engineer`**. Until now a
seed-script or fixture ticket was implemented under the generic backend persona, which says nothing
about idempotent seeds, namespaced record keys, referential integrity or the ban on production
personal data. This lands ahead of `planner-test-data-derivation`, which will generate such tickets.

- **Persona files**: `personas/base/test-data-engineer.md`, plus one specializer per data channel
  under `personas/specializers/testdata/`: `sql`, `api`, `ui-forms`, `files` (CSV/XLSX/JSON
  fixtures and imports) and `factories` (in-code builders).
- **Selection** (`lib/persona-select.sh`, deterministic, no LLM):
  - A **strong** signal — the ticket text has a `## Test Data Provided` heading, a
    `Seed command:` line or the planner synth marker — makes `test-data-engineer` the
    `PERSONA_BASE` on the implement phase, whatever the layer.
  - A **weak** signal — seed/test/sample/demo/mock/synthetic data, fixtures, generate data, data
    load, bulk import — adds the persona next to the layer persona, the way `security` is added.
  - Channels come from an explicit `Seed channel:` line, then keywords, then repo probes
    (migrations/Flyway/Liquibase, OpenAPI file, factory library; `ui-forms` only as a `UAT_URL`
    fallback). Up to three apply at once.
- **New output keys**, additive: `PERSONA_TESTDATA` and `PERSONA_TESTDATA_SPECIALIZERS`
  (colon-separated). A ticket with no test-data signal gets both empty and every existing key is
  unchanged.
- **Consumers**: ticket-implement reads the persona and its channel files (and does not split per
  layer on a test-data ticket); ticket-appraise and ticket-pr-review read it when set.
- `persona-select.sh` now builds its keyword haystack in one `_ticket_haystack` helper instead of
  three copies.

## 0.64.6 (2026-10-13)

The create guard's stance on parser differentials and failure paths is now decided and tested
([#516](https://github.com/willard-pro/claude-plugins/issues/516)). `hooks/ticket-create-guard.sh`
is a **drift guard, not a security control**: it stops an agent that reaches for a direct Linear
create out of habit, not anyone set on bypassing it. The hook header and the plugin CLAUDE.md now
say so.

- **Scanner divergences fixed**: three shapes ran `curl` under bash but read as text to the awk
  scanner, so a call that also named `issueCreate` was allowed. `$'…'` with an escaped `\'` ended
  the quote early. A `)` inside `${…}` within `$( )` closed the substitution early. A `#` inside
  `${…}` after a space started a comment. The scanner now handles ANSI-C quoting and tracks
  `${…}` depth.
- **Pinned verdicts**: every candidate shape from the issue has a test with an explicit verdict,
  and where safe the test also runs the shape through bash with `curl` stubbed, so the verdict is
  checked against what bash really does: `$"…"`, nested quotes in `${x:-$(…)}`, mid-word `#`, CR
  and CRLF, `case`/`;;`. Two are accepted false positives that err toward denying: `case`/`esac`
  count as non-text commands, and single quotes inside a double-quoted `${…}` (which bash fails to
  parse).
- **Long commands no longer time out**: `match(/[A-Za-z0-9_]*linear_graphql/)` backtracked
  quadratically on a long word in mawk: 35s for a 100KB command. The hook timeout is 2s, and a
  timed-out hook fails open. The match is now `index()`-based (0.25s at 100KB).
- **Fail closed on raw text when the scanner cannot judge**: when awk is missing or fails, or the
  command is longer than `TICKET_CREATE_GUARD_MAX_SCAN` characters (default 65536, also GitHub's
  issue/PR body limit), the guard denies only when the raw text holds `issueCreate` and a sender,
  or starts a command with `create_issue`. It allows everything else. A scan that ends inside an
  open quote, `$( )` or `${` (input bash itself refuses to parse) gets the same raw-text rule. This
  mode is weaker than the scanner: it cannot tell prose from code, so a `gh issue`/`gh pr create`
  body naming both words is denied in it (accepted: GitHub rejects a body over 65536 characters
  anyway). Missing `jq` and an
  unparseable payload still fail open, because without a parse the guard cannot tell which tool
  or command it is looking at.
- The #501 acceptance cases (`gh issue`/`gh pr create` with a title or body that names the
  mutation) stay allowed, including a 60KB inline body.

## 0.64.5 (2026-10-13)

VERIFY could still test the wrong worktree without saying so ([#419](https://github.com/willard-pro/claude-plugins/issues/419)).
0.62.25 handed `env-start.sh` the ticket's verify worktree as `VERIFY_REPO_PATH_<REPO>` and
gate-stopped `VERIFY_SERVED_WRONG_WORKTREE` when the process on `LOCAL_URL`'s port ran from
another checkout. Both halves read every path from `REPOS_ROOT`, and each SKILL.md bash block is
a fresh shell that need not have it. With `REPOS_ROOT` unset, Step 1.6a4 created no worktree but
still logged "worktrees ready", `verify_worktree_exports` printed no `VERIFY_REPO_PATH_*` line, so
`env-start.sh` served the primary checkout, and the served-checkout check found nothing to compare
and logged a quiet `skip`. That is the original silent false pass/fail.

- **`verify_env_init <TID> [claude_md]`** (`lib/verify-worktree.sh`): resolves `REPOS_ROOT` in the
  calling shell. First match wins: the environment, the `REPOS_ROOT` line of the ticket's env file
  (read, never sourced), then the project CLAUDE.md field. Also fills `VERIFY_SERVED_PORTS` from
  CLAUDE.md. Steps 1.6a4 and 1.6b call it in every block that creates worktrees, runs
  `env-start.sh`, or checks what is served. If 1.6a4 cannot resolve `REPOS_ROOT`, it gate-stops
  `VERIFY_WORKTREE_FAILED`. If it creates no worktree, it logs a `VERIFY_WORKTREE_NONE` gate-warn.
- **"Could not tell" is no longer a quiet skip**: no verify worktree to compare
  (`verify_served_worktree_check` now returns `4`, was `3`), no visible listener, an unreadable
  cwd, a cwd outside any git checkout (such as a container proxy), or a repo not under test are
  all logged as a `VERIFY_SERVED_UNVERIFIED` gate-warn instead of a `served-worktree|skip` line.
  Step 1.6a2 also resolves `REPOS_ROOT` before its GC sweep, so it never sweeps a relative
  `./.verify-worktrees`.
- **More than one served port**: a new optional CLAUDE.md field, `VERIFY_SERVED_PORTS` (ports or
  URLs, comma or space separated, env overrides the field), adds ports whose listener must also
  serve the ticket's code, such as an API server. `verify_served_check_ports` folds the per-port
  results into one verdict and one log-safe summary line. Any wrong port gate-stops. The check
  passes only when `LOCAL_URL`'s port itself is ok; an ok extra port never covers an undecided
  `LOCAL_URL` port.
- The `VERIFY_SERVED_WRONG_WORKTREE` message tells the operator to stop the stale server or re-run
  `env-start.sh --restart` for that service.
- `verify_url_port` uses `|` as its sed delimiter; the pattern itself contains `#`.
- **`VERIFY_SERVED_WORKTREE_STRICT`** (`config.sh`, default `false`): `true` turns "could not tell"
  (no visible listener, container port, no worktree to compare) into a `VERIFY_SERVED_UNVERIFIED`
  gate-stop, for hosts where every served port is a local process.
- **What is served, for `env-status.sh`**: `bash ~/.claude/skills/lib/verify-worktree.sh served
  <port|url>...` prints pid, cwd, checkout, branch, short sha and a dirty marker per listener.
  `... check <TID> <port|url>...` returns the same verdict ticket-verify uses.
- **`/ticket-env-check`**: validate mode warns when the project's `env-start.sh` does not read
  `VERIFY_REPO_PATH_*`, and checks that `VERIFY_SERVED_PORTS` parses.
- Step 1.6a4 names its exports with `verify_worktree_env_var`, the same mapping
  `verify_worktree_exports` uses (every character outside `[A-Z0-9_]` becomes `_`).
- Docs: `VERIFY_WORKTREE_FAILED`, `VERIFY_SERVED_WRONG_WORKTREE` and `VERIFY_SERVED_UNVERIFIED`
  added to the gate-stop table in `pipeline-log-format.md`. `docs/skills/ticket-verify.md` now
  describes the worktree contract a project's `env-start.sh` must implement.

The project's own `env-start.sh` still has to honour `VERIFY_REPO_PATH_<REPO>`. That script lives
in the consuming workspace, not in this repository.

## 0.64.4 / ticket-planner 0.18.2 (2026-10-13)

Per-artifact headless answers for `CITED_ARTIFACT_UNRESOLVED` ([#515](https://github.com/willard-pro/claude-plugins/issues/515)).
When Crosscheck blocked because a cited artifact had no answer (#504), the headless question
named every artifact but offered only `flag:accept:CITED_ARTIFACT_UNRESOLVED`. An operator with
no terminal could not record the real answer for each artifact. The only option was to accept
the code for the life of the initiative, and that accept also covered artifacts cited by a later
regenerate.

- **New binding (ticket-auto-pipeline)**: `human-hold-parse.sh` accepts
  `consensus-answer:cited:<n>`, where `n` is a 1-based index (1–9999, no leading zero) into
  consensus.md's `CITED_ARTIFACT:` questions. An index stands in for the artifact name, which
  can contain spaces and parentheses. The binding is documented in `docs/human-hold-schema.md`
  § Binding grammar.
- **One question per artifact (ticket-planner)**: `planner-stop-describe.sh` emits one question
  for each artifact that `CITED_ARTIFACT_UNRESOLVED` names. The question points at the artifact's
  effective line, which is the last `CITED_ARTIFACT:` line for that name, the one Crosscheck
  reads. Its id is `cited-<n>-<8 hex of the name>`, so an answers file written before
  consensus.md was renumbered is refused as `UNKNOWN_QUESTION_ID` and cannot answer the wrong
  artifact. The code's `flag:accept` question is still offered after them, unchanged.
- **The answer is written into consensus.md (ticket-planner)**: `planner-answers.sh` checks the
  raw value before sanitising. It must be `exists:<where>`, `external:<who>` or `generate` (kind
  case-insensitive, whitespace trimmed). A value containing `|`, CR, LF, a tab or another control
  character, a backtick, `*` or a second `Answer:`, or ending in punctuation or `_`, is
  `INVALID_VALUE`, and nothing is written. `planner_cited_answer_set` then rewrites only that
  line's `Answer:` field, keeping emphasis and CRLF, and writes the file tmp + mv. It re-parses
  the new line first and refuses to write if the reader would see a different answer. Each
  answer is logged as `META|consensus-answer|step|cited:<n> <answer> (round N, by …)`.
- **Spec Sources are not edited**: after an `exists:`/`external:` answer, a spec need that still
  says `Source: generate` is `CITED_ARTIFACT_SOURCE_MISMATCH` on the Crosscheck re-run. The
  finding names the spec, the need and the Source it needs. Rewriting specs in bash would have
  to handle two Verification Notes layouts and needs that cite several artifacts, and it would
  hide a real disagreement. Once the specs match, Crosscheck re-runs clean.
- **One line reader**: `_planner_cited_answer_parse` is now the single reader of a
  `CITED_ARTIFACT:` line. Crosscheck's answer map, the question numbering and the writer all
  use it, so they agree on which line is question `n`. Crosscheck behaves as before, with two
  exceptions. A final consensus.md line with no trailing newline is now read. An answer written
  with underscore emphasis (`_Answer:_ generate`) now reads as `generate`; before, the space left
  after the `_` made it unresolved. The writer also keeps consensus.md's file mode.

Tests: new `ticket-planner/lib/tests/test-planner-cited-answers.sh` (66 assertions, registered in
the Makefile) and two `test-human-hold-parse.sh` cases for the binding grammar.

## 0.64.3 (2026-10-13)

Also moves **fleet-controller 0.42.5 → 0.42.6**.

Three Planner Context consumers read the wrong block, or the wrong field
([#513](https://github.com/willard-pro/claude-plugins/issues/513)). `gate-check.sh`
Check 2.7d, `planned-feedback-write.sh` and fleet-controller's `fleet-feedback.sh` each
found the block with an unanchored sed range, so a `### Planner Context` heading, a fenced
copy, or the phrase in the middle of a sentence earlier in the body was read in place of the
real block. Two of them also looked for `- Confidence:` and `- Affected Services:`, while
`planner_context_generate` writes `**Confidence:**` and `**Affected Services:**` — so the
feedback JSON's `confidence_predicted` was always 0 (or `null` from fleetd's
`GET /workers/<tid>`) unless forged text supplied it.

- New `lib/planner-context-extract.sh` is the one extractor. The heading must be a whole
  `## Planner Context` line outside any ``` or `~~~` fence; the first one wins; the block
  ends at the next real `##` heading; CR is stripped. Field reads take the first line
  starting `**Field:**` inside the block, skipping fenced lines.
- `planned-ticket-check.sh`'s `_extract_md_section`/`_strip_md_section` now delegate to it,
  so `_extract_planner_context_block`, appraise-fast-path, planner-artifacts and the Branch
  Directive reader are fence-aware too.
- All three consumers use it. `confidence_predicted` now equals the generated
  `**Confidence:**` value; a non-numeric value reads as 0 (`null` in fleet-feedback).
- **Exploration Depth decision:** kept in Check 2.7d, not dropped and not added to the
  generator. It is a validated optional Schema-Version 2 field; adding it to
  `planner_context_generate` would change every generated ticket body. The check is dormant
  for generator-written blocks and documented as such.
- fleet-controller bridges the extractor from `~/.claude/skills/lib` (then the monorepo
  sibling), the same way it already bridges `manifest-read.sh` — no copy.
- `test-planned-feedback-write.sh` had a hard-coded absolute `LIB_DIR` and was never
  registered in `make test`; both fixed, alongside the new `test-planner-context-extract.sh`.
- **Field reads skip hidden lines everywhere**: `_extract_field` (the gate, appraise fast-path
  and Branch Directive reader) now delegates to `planner_context_field`. Before, it took the first
  `**Pre-approved:**` line in the block even inside an HTML comment or code fence, so a hidden
  `**Pre-approved:** true` above the visible `false` made a 0.30-confidence ticket fast-path
  eligible.
- **No SIGPIPE on large bodies**: the extractor drains its input after the block instead of
  exiting, so a 500KB+ body no longer aborts `gate-check.sh` with rc 141 under `pipefail`.

## 0.64.2 (2026-10-13)

`VPLAN_UNVERIFIABLE` almost never fired ([#514](https://github.com/willard-pro/claude-plugins/issues/514)).
`vplan_parse` counted verifiable Verification Plan rows with `grep -ciP '[✓Y]'` over the whole
row. Because of `-i`, any `y` or `Y` anywhere in a row counted — "Agency", "yearly", "any user" —
so a real legacy body with no ✓ marks at all scored `VPLAN_VERIFIABLE=8`. The same count feeds
`gate-check.sh` Check 2.6 and the `verification` dimension of the DoR quality score.

- **Verifiable column only**: each table's header row names the column (`Verifiable`, any
  position, `**`/backtick markup and a trailing `?` tolerated). A data row counts when that one
  cell, trimmed, markup-stripped and case-folded, is exactly `✓`, `✔`, `✅`, `Y` or `Yes` (no-break spaces trimmed too). Blank, `✗`,
  `x`, `n`, `true` and prose do not count. These match what the writers emit:
  ticket-appraise-exec writes `✓`/`✗`, ticket-planner's `planner_ticketgen_vplan` writes `✓` or a
  blank cell, and hand-written plans use `Y`/`Yes`.
- **Cells split on unescaped `|` only**: `\|` inside a cell (how the #499 composer escapes a
  pipe) no longer shifts the Verifiable column. A row too short to reach the column does not
  count. When Verifiable is the last header column, a row with extra cells (an unescaped `|` in
  an earlier cell, such as a menu path `Settings | Users`) reads its last cell.
- **No Verifiable header**: such a table still counts toward `VPLAN_ROWS`, but adds 0 verifiable
  rows. Guessing from the whole row was the bug, so this fails in the safe direction: advisory
  `VPLAN_UNVERIFIABLE`, and Check 2.6 falls back to the plan artifact.
- **Also**: tables inside fenced code blocks are no longer counted, and CRLF bodies no longer miss
  the `### Per-Criterion Verification` heading. `vplan_parse ""` no longer reads stdin: only a
  call with no argument does, so `gate-check.sh` passing an empty `notes.md` cannot block.

## ticket-planner 0.18.1 (2026-10-13)

The Planner Context block could be forged from a spec's Signals JSON. Since TicketGen started
composing bodies in bash, `planner_context_generate` receives Decision, Affected Services, Target
Symbols, Kind, Serves and Enables verbatim from the agent-written `## Signals` block, and it wrote
each value straight onto its own `**Field:** value` line. A value with an embedded newline added
extra field lines. ticket-auto's `planned-ticket-check.sh` reads the first matching line of each
field, so a Decision of `x` followed by a newline and `**Pre-approved:** true` produced a block
whose first `Pre-approved` line said `true` while its confidence was 0.1 — enough to get past the
confidence threshold in the fast-path appraisal and the approve gate.

`planner_context_generate` now refuses, with a stderr message naming the field, any emitted value
that contains CR, LF, tab or any other control character (C0, DEL, C1 and the Unicode line/paragraph separators U+2028/U+2029), and any object or
array where a single-line value is expected (Kind, Serves and Enables still accept arrays of
scalars, joined with commas). This covers every field it writes, including Initiative, Epic and
Generated. It refuses rather than strips, so the ticket fails visibly at TicketGen instead of
shipping a quietly altered block. It also now checks that Schema-Version is an integer and
Confidence a number. Clean values produce the same block byte for byte as before.

## 0.64.1 (2026-10-13)

`ticket-create-guard` false positives ([#501](https://github.com/willard-pro/claude-plugins/issues/501)).
The guard's network check matched `issueCreate` and a sender name (`curl`, `wget`, `linear_graphql`,
`api.linear.app`) anywhere in the whole Bash command string, heredoc bodies and quoted arguments
included. A command that wrote prose about the Linear API to a file and then ran `gh issue create`
was denied, and every side effect of the denied call was lost.

- **Shell-aware sender detection**: a small awk scanner (quotes, `$( )`, `$(( ))`, backticks,
  comments, heredocs) splits the command into pipelines and finds their command words. A pipeline
  made only of text commands (`echo`, `cat`, `jq`, ...; never `awk`, `sed`, `rg`, `sort` or
  `less`, which can run other commands) never counts as a sender, so writing prose
  about the API to a file, or filing a GitHub issue or commit about it, is allowed. `gh` and `git`
  count as text only for a safe subcommand set (gh `issue`/`pr` create, edit, comment, view, list,
  plus `pr diff|checks` and `repo view`; git `commit`, `log`, `diff`, `status`, `show`, `add`,
  `push`, `fetch`, `branch`, `checkout`, `switch`, `rev-parse`, `remote -v`) with no `-c`,
  `--config`, `--exec`, `-x`, `--upload-pack` or `--receive-pack` flag and no `GIT_*` env prefix. Any other gh/git
  stage (aliases, `rebase --exec`, `gh extension exec`, `gh api`, ...) is non-text.
  Any other pipeline is a sender when its text — heredoc bodies it reads included — names
  `curl`/`wget`/`*linear_graphql` or `api.linear.app`. Comments are dropped. The `create_issue`
  check uses the same scanner, so a heredoc line starting with `create_issue` is no longer denied,
  and `X=1 create_issue`, `! create_issue` and `xargs create_issue` now are.
- **Unchanged purpose**: `curl … -d '{"query":"mutation { issueCreate … }"}' https://api.linear.app/graphql`,
  `planner_linear_graphql 'mutation { issueCreate … }'`, a mutation fed to a sender through a
  heredoc or a variable, an interpreter fed a heredoc (`sh <<EOF`, `cat <<EOF | sh`, `python3 - <<EOF`),
  a sender after a `gh`/`git` stage (`gh … | curl`), wrapped senders (`timeout`, `nice`, `sudo -E`,
  `xargs -0`) and `create_issue` inside `$( )` are all still denied. A call whose text (heredoc bodies
  and quoted strings, not comments) holds the mutation and a sender also denies when any pipeline
  in it is non-text, so a script written to a file by a heredoc, `printf` or `echo` and then
  `source`d or run with `bash`/`sh`/`.` in the same call is still caught.
- **git rule**: a call with any `git` stage (safe or not) whose raw text contains the mutation and
  a sender is denied. git runs filters, textconv and pagers from config any earlier stage may have
  written (`printf`/`echo`/heredoc into `.git/config` or `.gitattributes`). `gh` is exempt.
- **Known false positives** (deny reason names the match, so they are easy to split): a non-text
  pipeline that merely mentions a sender word in a call that also mentions the mutation, a heredoc
  doc that mentions both alongside an unrelated non-text command, and any git call (e.g.
  `git commit -m`, `git commit -F - <<EOF`) whose text names the mutation plus a sender — use
  `git commit -F <file>` with the file written by a separate call.
- **Diagnosable denials**: the deny reason now names the pattern that matched.
- **Docs**: `TICKET_CREATE_GUARD=off` must be set in the Claude Code session environment; a prefix
  inside the command never reaches the hook.

## 0.64.0 (2026-10-12)

New readiness code `TEST_DATA_UNSOURCED` (#505). `dor-check.sh` only measured whether the Test
Data section existed and said something, so a long, concrete description of data that nothing
creates passed readiness. The new code reads the `Source: <kind>[:<value>]` field that
ticket-planner 0.17.0 writes (contract: `ticket-planner/docs/test-data-source.md`).

- **Items read:** `## Test Data Prerequisites` list items (`- <what>. Source: <source>`; wrapped
  lines and Source-less sub-bullets join their parent, while a sub-bullet with its own `Source:`
  is an item of its own so a sibling's Source can never hide a `generate` — a lead-in parent
  ending in `:` is then dropped, any other unsourced parent still counts), table rows under that
  heading, and the Verification Plan's `Test data needed` cells (`<what> (Source: <source>)`). In
  either table a `Source` column counts as the Source; cells split on unescaped `|` only. A
  list-free legacy section is read line by line. Fenced code is ignored. The #499 composer's
  `not recorded in spec` cell is reported as `verification note not recorded`.
- **Parsing matches Crosscheck's reader rules:** case-insensitive marker, `*` and word-wrapping `_`
  removed, the last `Source:` wins, backticks ignored, trailing `.,;:!` stripped (also around the
  cell form's closing paren), a `seeded-by` value cut at its first whitespace, the same "none"
  phrasings plus a bare `—`/`–`. One difference: `Resource:` is not a Source marker.
- **Sourced** = `exists:`/`external:` with a value, or `seeded-by:<slug>`. **Unsourced** = no
  Source, `generate`, an unknown kind, an empty value, or `Source: none` on real data.
- **Severity:**
  - A body that carries the contract (an item's Source parses to a known kind) is held to it:
    **hard by default**, so the planner's Refinement
    scan and the planned-ticket gate apply it strictly. `DOR_STRICT_TEST_DATA_SOURCE=false`
    demotes it to advisory. A deliberate `generate` can be cleared per ticket with
    `dor-check.sh --waive <TID> TEST_DATA_UNSOURCED "<reason>"`.
  - **This deliberately differs from the issue's "same switch" wording.** A verdict cached by
    Refinement may be recomputed by the gate or `/ticket-create` in another process; an opt-in env
    var set in one but not the other would give two verdicts for one body. Strict-by-default with a
    host-wide opt-out keeps the verdict stable across processes.
  - **What fails by default:** only a contract body with an unsourced item — in practice a
    ticket-planner 0.17.0+ body with a `generate`, an empty/unknown Source, a missing Source on
    one item, or a `not recorded in spec` cell. A Planner Context block alone does not make a
    contract body, so planned tickets created before 0.17.0 (in flight now) stay legacy and keep
    passing; the ticket-planner business-framing fixtures are such bodies and still pass
    unchanged. New fixture `23-planned-contract-unsourced.md` shows a 0.17.0-shape planned body
    blocking on one unsourced item.
  - A legacy body (neither) gets an advisory, promoted only by the existing
    `DOR_STRICT_TEST_DATA`. Informal `Source:` text (`Data source: billing team`) and conservative
    prose markers count as a source there: `<verb> by <party>` (unless the whole party is a
    placeholder such as `someone`/`TBD`/`the business`), a path (an extension, a leading
    `./`/`/`, a trailing `/`, or a URI such as `s3://`), or a tracker id (2-10 letters;
    `COVID-19`, `SKU-123`-style prefixes excluded). Hand-written tickets without Source fields never fail by
    default.
  - `inapplicable` when `TEST_DATA_MISSING` or `TEST_DATA_UNSEEDED` already fired.
- The detail names each unsourced item (`tdp#<n>` / `vplan#<n>` plus a reason, at most 10) with
  `|`, CR and LF removed.
- `dor_quality_score`: the `test_uat` dimension gives the test-data component half credit when the
  code fires. Fixture 01 now reports the advisory (score 95 → 93) and fixture 10 likewise
  (56 → 54). Both drops are intentional: neither fixture says where its test data comes from. No
  fixture's ready/not-ready status changed.
- New fixtures `20-unsourced-legacy.md` (the issue's reproduction), `21-unsourced-contract.md`,
  `22-sourced-contract.md`, `23-planned-contract-unsourced.md`, and classifier/extractor/severity/log-safety tests in
  `lib/tests/test-dor-check.sh`. Documented in `docs/dor-readiness.md`.

## ticket-planner 0.18.0 (2026-10-12)

Issue #499 — TicketGen is now deterministic. Its prompt handed the agent example values
(`deps_json`, `ticket_ids`, `description`) and left it to work out the dependency set from each
spec's `## Labels` tokens, compose the body, match `## Verification Notes` to Acceptance Criteria,
and pass the epic identifier as `parentId`. Each of those let two runs over the same specs produce
different bodies.

- **New `lib/planner-ticket-body.sh`.** It computes the creation order (Kahn's algorithm, ties
  broken by slug), the dependency set (sibling prefixes resolved to full slugs, external Linear
  ids kept as they are), the title and type, the Planner Context block, and the full body
  (`planner_ticket_body_compose` / `planner_ticketgen_body`). The body is every section of the
  spec except its `# ` heading, `## Title`, `## Labels`, `## Signals` and `## Verification Notes`
  (the `## Description` heading is dropped but its content kept; a hand-written Verification Plan
  or Related Tickets is replaced). After it come a generated `## Verification Plan`,
  `## Related Tickets` (created ids and titles of the dependencies) and the Planner Context.
  `Generated` is the timestamp of the EpicGen `EPIC_ID=` line, not the clock. The same spec set
  produces byte-identical bodies. The Signals JSON is read from the `## Signals` section only, and
  a missing or unparseable block fails the ticket instead of falling back to `{}`. CRLF specs are
  read the same as LF ones.
- **Specs that downstream parsers would read differently are refused.** Composition stops for a
  spec that contains the text `## Planner Context` anywhere (as a heading, `### Planner Context`,
  inside a code fence or mid-sentence), or that does not have exactly one heading spelled
  `## Acceptance Criteria`, outside a fence, with at least one item. Variants such as
  `## acceptance criteria`, `## Acceptance Criteria (MVP)` and `##Acceptance Criteria` count as
  Acceptance Criteria headings and are refused. `planner_validate_ticket` now also requires the text
  `## Planner Context` to appear exactly once in the body.
- **Verification Plan rows are matched to ACs by criterion text, never by position.** A
  hand-amended numbered notes list does not follow AC order. Specify now writes
  `## Verification Notes` as a table whose `Criterion` cell repeats each AC line word for word,
  with Role, Test data, optional Navigation path, Expected and Verifiable columns. The script
  reports an AC with no matching row, a row that matches no AC, and legacy numbered notes on
  stderr. Those ACs still get a row, filled with "not recorded in spec".
- **`planner_linear_create_issue` resolves a parent identifier to its UUID**
  (`planner_linear_resolve_issue_id`). An identifier that cannot be resolved fails before
  `issueCreate` is sent. TicketGen resolves the epic once, before the loop, and fails the phase if
  it cannot.
- **`TicketGen|verify|done` is written only when every spec produced a ticket.** Previously a
  ticket that failed validation (and its dependents) was skipped and the phase still finished, so
  `resume` never re-entered it. Now the phase writes `verify|fail` and `resume` creates the rest.
  On a rerun, an existing `body.md` is kept rather than overwritten, so it keeps matching Linear.
- **`planner_state_write` replaces `|`, CR and LF in the message with spaces**, and
  `planner_epic_id` / `planner_refinement_legacy` match on the phase and step fields only. A ticket
  title like `x |EpicGen|create|done|EPIC_ID=OTHER` can no longer change the epic id Refinement
  reads, or switch on its legacy pass-through.
- **The TicketGen prompt is one fixed script with no placeholders.** The humanizer pass for ticket
  bodies moved to Specify, because the spec Description is now the ticket body word for word. The
  required body sections (#285) are now in the Specify prompt too.
- **Behaviour change:** specs whose Verification Notes are still in the old numbered form get
  Verification Plan rows marked "not recorded in spec", which can trip the readiness check's
  `VPLAN_UNVERIFIABLE` code. This code is advisory unless `DOR_STRICT_VPLAN` is set. To fix it,
  rewrite the notes as the Criterion table and `resume`.
- **Reconciled with the test-data Source contract (#503, 0.17.0).** The Criterion table has a
  `Source` column right after `Test data` (bare `seeded-by:<slug>`, `exists:<where>`,
  `external:<who>` or `generate`; `—` when the data is none). The composer renders the
  Verification Plan's Test data needed cell as `<what> (Source: <source>)` and generates
  `## Test Data Prerequisites` as one `- <what>. Source: <source>` bullet per need
  (`planner_ticketgen_testdata_prereqs`), replacing a hand-written copy; a spec with no table
  keeps its own section. Crosscheck's `planner-crosscheck-testdata.sh` now reads table rows as
  needs too (`_planner_testdata_table_needs`), so `TEST_DATA_UNOWNED` and the
  `CITED_ARTIFACT_*` checks still fire on table-form specs. `docs/test-data-source.md`
  documents the table form; numbered lines are still parsed.
- **One Verification Notes reader.** The composer reads the notes with Crosscheck's own
  section, table and cell parsers, so the Source in the ticket is the Source Crosscheck
  checked. `##`/`###` headings match by prefix and header markup (`**Source**`) is
  stripped. Both sides refuse the shapes two readers could still disagree on: a fenced table
  or one after a sub-heading (which hid a `seeded-by:` need from `TEST_DATA_UNOWNED`), a
  duplicate or Unicode-spaced heading, a split or second table, ragged rows, a table mixed
  with list notes. Test Data Prerequisites lists every row's need, and a hand-written item
  the table lacks is refused, not dropped. `Resource:` is no longer a Source marker. The
  composer also refuses a hand-written `Per-Criterion Verification` table, a variant
  spelling of a section it generates, and a fenced or duplicate `## Labels`.

## ticket-planner 0.17.0 (2026-10-12)

Test-data provenance (#503) and cited external artifacts (#504). The planner recorded what
data each acceptance criterion needs, never where it comes from, so every per-ticket test-data
check passed while no spec produced the data. Discovery also used quoted evidence from a sample
file nobody could retrieve without ever asking for it.

- **Specify** writes a `Source:` field at the end of each Verification Notes line whose test
  data is not `none`. The kind set is closed: `exists:<where>`, `seeded-by:<spec-slug>`,
  `external:<who>`, `generate`. A spec named by `seeded-by:` carries a `## Test Data Provided`
  section. A need that uses a cited artifact Discovery could not retrieve stays
  `Source: generate` until the operator answers. The full contract is in
  `ticket-planner/docs/test-data-source.md`. ticket-auto-pipeline's readiness check will read
  the same grammar from ticket bodies (#505).
- **Crosscheck** gains `lib/planner-crosscheck-testdata.sh`.
  - `TEST_DATA_UNOWNED` (blocking, cross-file) collects every need across the initiative whose
    Source is missing, `generate`, unknown, empty, or a `seeded-by:` that does not resolve to a
    spec with `## Test Data Provided`. It reports one finding (capped at 25 items) naming every
    affected spec, and proposes a test-data-pack enabler spec.
  - Under the project's "implementation does not write tests" rule, a spec seeding its own data
    does not count as an owner, and the remedy is marked mandatory.
- **New `--no-tests-rule[=true|false]` flag**, persisted as the `no-tests-rule` config key.
  `PLANNER_NO_TESTS_RULE` is read once, at argument parsing. Without either, the first
  `plan`/`resume` detects an *unscoped* rule in `REPOS_ROOT` CLAUDE.md files once, and records
  where it found it as `META|no-tests-rule-source`. "Do not write tests for generated code" does
  not count as an unscoped rule. The scan is a heuristic; **`--no-tests-rule` is the reliable
  route**.
- **Discovery** writes a `## Cited Artifacts` section: every external artifact the source cites,
  FOUND or NOT FOUND after searching attachments, the initiative artifacts folder and REPOS_ROOT.
- **Consensus** copies one `CITED_ARTIFACT:` open question per NOT FOUND artifact into
  consensus.md `## Open Questions`, as rendered by `planner_cited_artifacts_questions`.
  - Crosscheck blocks on any of these:
    - `CITED_ARTIFACT_UNRAISED`: no question was raised.
    - `CITED_ARTIFACT_UNRESOLVED`: the answer is still `PENDING`.
    - `CITED_ARTIFACT_SOURCE_MISMATCH`: a need that cites the artifact (exact backticked name;
      prose is never matched) has a Source that disagrees with the answer.
    - `CITED_ARTIFACT_UNREFERENCED`: no spec need cites a NOT FOUND artifact by its backticked
      name, so a paraphrase cannot dodge the mismatch check. Contract initiatives only.
    - `CITED_ARTIFACT_MALFORMED`: a Cited Artifacts item cannot be parsed.
  - It warns with `CITED_ARTIFACTS_SECTION_MISSING` when the section is missing.
  - The stop is the existing `CROSSCHECK_BLOCKED` one; there is no new gate. Its headless
    question now lists every artifact the code covers.
- **TicketGen** carries each Source into `## Test Data Prerequisites` and the Verification Plan's
  Test data needed cell.
- `planner_state_init` writes `META|contract|start|test-data-source-v1` on every new initiative.
- The Crosscheck fixture harness now accepts optional `codes` and `message_contains` in
  `expected.json`, and runs the no-tests-rule persistence step. Ten new fixtures cover the
  cases.

**Upgrading with an initiative in flight.** Initiatives created before 0.17.0 have no
`META|contract` line. In them:

- A spec whose Verification Notes carry no `Source:` field at all reports its needs as the
  warn-level `TEST_DATA_UNSOURCED_LEGACY`, not `TEST_DATA_UNOWNED`.
- A missing `## Cited Artifacts` section is not reported.

Any spec you edit to add a `Source:` is held to the full contract from then on. To bring an old
initiative fully under the contract, add `Source:` fields and resume. To accept the remaining
gaps, `resume <ID> --accept TEST_DATA_UNOWNED:"reason"`.

## 0.63.2 (2026-10-12)

Fix: the planner's Refinement phase could never store a semantic DoR verdict. The scan and
audit prompts told `dor-semantic-agent` to "compute" `BODY_HASH` itself, but that agent is
`tools: Read, Write` only (no shell, by design), so it wrote a placeholder and
`dor_semantic_apply` rejected every result as a `TICKET/BODY_HASH mismatch`.

- **`dor_semantic_prompt`** (`lib/dor-semantic.sh`) now computes the body hash with
  `_dor_body_hash` — the same function `dor_semantic_apply` uses — and puts it in the prompt as
  a `**Body hash**:` literal. Both block templates now say to copy that value exactly. A missing
  body file yields `sha256:UNAVAILABLE`, which apply still rejects.
- The binding check is unchanged: apply re-hashes the body file at apply time, so a body edited
  after the prompt was built is still rejected as stale. The agent keeps its Read/Write-only
  tool set.
- Regression tests in `lib/tests/test-dor-semantic.sh` and
  `ticket-planner/lib/tests/test-planner-refinement.sh` (a simulated Read/Write agent that copies
  the prompt's hash is accepted; the same result after a body edit is rejected).

## ticket-planner 0.16.2 (2026-10-12)

Fix #500: Discovery-pinned repo refs never resolved for nested repos. Discovery recorded only a
repo's bare directory name in `META|discovery|repo-ref`, and both `/ticket-planner doctor` and
Crosscheck's repo-ref setup joined that name straight onto `REPOS_ROOT`. A repo living one level
down (`REPOS_ROOT/microservices/<repo>`) was therefore always `missing` in doctor, and Crosscheck
silently resolved its citations against the live checkout instead of the pinned ref.

- **New `planner_crosscheck_repo_dir`** (`lib/planner-crosscheck-repo-ref.sh`) resolves a recorded
  repo to its live checkout. A relative path is used as-is and never falls back to a search. A
  bare name is tried at `REPOS_ROOT/<name>`, then searched for under `REPOS_ROOT` (depth
  `PLANNER_REPO_SEARCH_DEPTH`, default 3, following a symlinked `REPOS_ROOT`). Exactly one git
  checkout of that name must match. Several matches resolve to nothing rather than a guess.
  Crosscheck worktrees are never candidates. Doctor and Crosscheck both use it.
- **New `planner_crosscheck_repo_refs_resolved`** deduplicates refs on the resolved directory, so a
  legacy bare name and a newer relative path to the same checkout create one worktree, not two.
- The pinned-ref worktree is now created beside the live repo in its own parent directory.
- **Crosscheck excludes the replaced live checkout by anchored path, not by directory name.**
  `planner_crosscheck_repo_ref_setup` returns paths relative to `REPOS_ROOT`, held in the new
  `PLANNER_CROSSCHECK_EXCLUDE_PATHS`. File resolution prunes exactly that directory, and the
  precedent grep filters matches by path prefix. Before, excluding the live `microservices/gateway`
  also hid every `gateway/` package directory in sibling repos, which caused false
  `CITATION_UNRESOLVED` findings.
- Discovery now records the repo's path relative to `REPOS_ROOT` (e.g.
  `microservices/debt-collection@main@<sha>`). Bare names from older initiatives still resolve.
- Doctor reports an unresolvable repo as `missing` with the reason, and shows the resolved path.

## ticket-planner 0.16.1 (2026-10-12)

Epic Gen's Branch Directive steps could not be followed verbatim (#498). Step 5c left the
description write-back as a `# ... Linear API update call ...` placeholder, so the agent had to
invent the `issueUpdate` mutation. Step 5d called `check_branch_directive_description` without
sourcing ticket-auto-pipeline's `branch-directive-check.sh`, and swallowed the error with
`2>/dev/null || true`. The epic manifest was then written with an empty `branch` and
`merge_policy`, which left fleet dispatch with no branch to use.

- **New `planner_linear_update_issue_description`** in `lib/planner-linear-api.sh`: an
  `issueUpdate` of the description only, returning 0 only when Linear reports `success: true`.
  Step 5c calls it and records `branch-directive|fail` and exits on failure.
- **New `branch_directive_source_checker`** in `lib/branch-directive-gen.sh`: resolves and sources
  `branch-directive-check.sh` (through `_resolve_branch_directive_checker`) plus its md helpers.
- **Step 5d now fails loudly.** It sources the checker first and stops the phase, with no manifest
  written, when the checker is missing, the directive is malformed, the directive was meant to be
  appended but is absent, or the parse yields an empty branch or merge policy. An epic with no
  directive requested still gets a manifest with an empty branch, as before.
- Step 5c's "generator returned empty" path now exits instead of falling through to 5d.
- **Step 5c checks the live read before writing.** A failed `planner_linear_get_issue`, a null
  `.data.issue`, or an empty live description now stops the phase. Before, any of them made 5c
  overwrite the whole epic body with just the directive block.
- Step 5d requires the checker only when a directive is expected. An epic with no directive gets a
  branch-less manifest even when the checker is missing.
- `_resolve_branch_directive_checker` now also looks in the flat `~/.claude/skills/lib/` that the
  SessionStart hook installs into, matching `_resolve_planned_ticket_check` and `planner-doctor.sh`.

## 0.63.1 (2026-10-12)

Test-only fix. `test-retro-complexity-accuracy-scope.sh` failed on any host with a recent
ticket-planner run, while CI stayed green.

- **Root cause:** `retro.sh` also discovers planner `state.log` files under
  `PLANNER_INITIATIVES_DIR`, which defaults to `${REPOS_ROOT:-$HOME/repos}/.ticket-auto/initiatives`.
  The test did not override it, so a real `state.log` from the host leaked into the scan and
  `logs_skipped` came out 5 instead of the 4 seeded fixtures. The fixed `2026-09-01` timestamps
  inside the fixture log lines were not the cause: `retro.sh` picks logs by file mtime, and the
  fixtures are written fresh on every run.
- **Fix:** the test now points `PLANNER_INITIATIVES_DIR` at a path that never exists, the same
  isolation `test-retro-gate-held.sh` already uses. No change to `retro.sh`.

## 0.62.0 (2026-10-03)

`ticket-create-skill`. There was no skill for logging a single ticket, so an agent that found a bug
mid-task either called the Linear MCP `save_issue` tool directly — skipping the templates, the
readiness checks and duplicate detection — or did not log the work at all. Ad-hoc tickets never
face the planned-ticket DoR gate, so nothing checked their bodies before implementation.

- **New `/ticket-create` skill** routes a logging request (Linear ticket / GitHub issue for
  marketplace defects / `kc-capture` for knowledge) and drives `skills/ticket-create/create.sh`,
  which runs the body section check, the readiness check, and a duplicate check before
  `create_issue` (no labels), then writes an `_adhoc` ticket manifest carrying the type. Exit codes
  0–5; `--dry-run` runs every check with no writes; `--duplicate-ok "<reason>"` records an accepted
  near-duplicate under `## Related Tickets`.
- **New `search_issues`** in `lib/linear-api.sh` (open issues on a team whose titles contain any
  significant term) and `_title_terms` (stop-words dropped, light suffix stemming), shared by the
  search filter and the duplicate scoring.
- **New `PreToolUse` hook `hooks/ticket-create-guard.sh`**: denies Linear MCP creates (no `id`) and
  Bash calls to `create_issue` / network `issueCreate` mutations, redirecting to `/ticket-create`.
  The planner's `planner_linear_create_issue` path and MCP updates are allowed. Fails open.
  **Behaviour change** for every session with the plugin installed, fleetd workers included —
  `TICKET_CREATE_GUARD=off` opts out.
- SessionStart sync now copies `create.sh` and `templates/*.md` to `~/.claude/skills/ticket-create/`.

## fleet-controller 0.42.0 / ticket-planner 0.14.0 (2026-09-30)

`readiness-feedback-loop`. `fleet-feedback.sh` already aggregated `META|planner-feedback` entries
into per-initiative files `planner-replan.sh` reads — but a ticket that never reached implement
(gate-stopped at `TICKET_NOT_READY`, or SKIPped at verify pre-flight on "No test user found") never
wrote a `planner-feedback` entry at all, so an initiative whose tickets kept failing readiness was
invisible to both the scan and the write loop's early-return. This change adds an independent scan
for those two signals and closes the write-loop gap so an initiative with only readiness-gap data
still gets a feedback file.

- **`fleet-feedback.sh`**: new readiness-gap scan over every `*-pipeline.log`, independent of
  whether a `planner-feedback` entry exists for that ticket — gate-stop `TICKET_NOT_READY` occurrences
  (parsed per-code from the `TICKET_NOT_READY — <codes>` message) and verify no-test-user SKIPs,
  grouped per initiative via the same `_get_ticket_initiative` manifest lookup the existing scan
  uses. Written as a new `summary.readiness_gaps` key (`gate_stop_count`, `gate_stop_codes`,
  `verify_no_test_user_count`, `affected_tickets`) on every feedback file — present and empty when
  clean, never an absent key.
- **Initiative-inclusion fix**: the early-return and per-initiative write loop were both keyed
  solely on `planner-feedback` presence. Both now key on the union of planner-feedback and
  readiness-gap data, so an initiative where every ticket gate-stopped before implement gets a
  feedback file too — with `total_tickets`/`avg_confidence` at explicit zero defaults rather than a
  `jq` division-by-zero error or an unset-array-key read.
- **`planner-replan.sh`**: `planner_replan_record` gains an 8th parameter, `readiness_gaps_json`.
  `planner_readiness_gaps_compute` sums `summary.readiness_gaps` across every ingested feedback
  file — per-key addition for `gate_stop_codes`, never a shallow merge (a merge would silently
  undercount a code recurring across files). `replan` mode writes one new
  `META|replan-readiness-gaps` state-log line unconditionally, including the literal `none` when
  the sum carries no gaps — report-only, and does not change regeneration logic (confidence
  adjustment, ticket selection, dependency validation).
- **Deferred: a `grill-me` `test_readiness` dimension.** Investigated and dropped for this change.
  `grill-me/profiles/product-idea.json`'s 10 existing dimensions sum to exactly weight 100, and
  `lib/tests/test-grill-score.sh` pins scoring-boundary arithmetic to that exact total — adding an
  11th dimension means either rebalancing every existing weight (rewriting the pinned arithmetic
  across the suite) or leaving the profile summing to 106 and silently changing every idea's score.
  It's also structurally disconnected from this change's actual loop: grill-me gates the *idea*,
  before any ticket exists, with no mechanism to read cross-initiative `readiness_gaps` data.
- **Naming caveat**: despite the name, this delivers `fleet-controller` → `planner-replan`
  visibility only — not a loop closed back to idea-gating. Nothing here changes how future tickets
  are generated or how ideas are scored; a human (or a future phase) reads the surfaced data and
  decides what to do with it.

## ticket-planner 0.13.0 / ticket-auto-pipeline 0.61.0 (2026-09-30)

`planner-ready-by-construction`. `planner-refinement-phase` gave every planned ticket a
deterministic Definition-of-Ready check before dispatch, including three Verification Plan advisory
codes (`VPLAN_MISSING`, `VPLAN_ROW_GAP`, `VPLAN_UNVERIFIABLE`) — but nothing on the generation side
ever produced a `## Verification Plan` table, so every planned ticket reported `VPLAN_MISSING`
regardless of quality. This change makes TicketGen write one, in the exact shape
`ticket-auto-pipeline/lib/vplan-parse.sh` already parses, so the gap it reports is closed at the
source instead of only detected after the fact.

- **TicketGen's Body section contract** (`ticket-planner/lib/planner-phase-prompts.sh`) gains a
  `## Verification Plan` requirement on every ticket type: a `### Per-Criterion Verification` table
  with one row per Acceptance Criteria line, `✓`/`Y` marked only when the row states a genuinely
  concrete, checkable expected value — never defaulted to trivially avoid `VPLAN_UNVERIFIABLE`. The
  prompt embeds a literal fenced example table, not prose description alone, to reduce
  heading/column drift risk.
- **`## Test Data Prerequisites` widens from bug-only to every type**, closing an existing gap
  between the prompt and `templates/feature.md`, which already carried the heading.
- **Specify's prompt gains `## Verification Notes`** — a per-AC role/test-data signal, one line per
  criterion, that TicketGen reads back when building the Verification Plan table instead of
  inventing rows from the AC text alone. Falls back gracefully (builds a complete table from AC text
  alone) when a spec predates this change or is reused across `resume`.
- **New `DOR_STRICT_VPLAN`** (`ticket-auto-pipeline/lib/dor-check.sh`, default `false`, same
  per-host promotion pattern as `DOR_STRICT_AC_IMPL`/`DOR_STRICT_VERIFICATION`) promotes all three
  `VPLAN_*` codes to hard together. Off by default on every host — a host opts in once it trusts the
  planner's table quality on real tickets. The self-verifying-AC escape hatch for `VPLAN_MISSING`
  (`satisfied-by-ac`) is unaffected by this flag in either state.
- No interactive component — this is pure generation-time improvement, consistent with
  Refinement's own halt-only, non-interactive shape. Supersedes the stale pre-`planner-refinement-
  phase` "Change 2c" sketch, which assumed the since-superseded interactive Readiness design.
- No retroactive rewrite of already-created tickets; no change to `vplan-parse.sh`'s parsing
  contract or the self-verifying-AC downgrade rule.

## ticket-planner 0.12.0 (2026-09-30)

`planner-refinement-phase`. Planned tickets reached fleet dispatch having passed
only a structural check (`dor-check.sh`) — it can prove a section exists, not
whether the acceptance criteria are the *right* ones, whether requirements
contradict each other, or whether an autonomous agent could build the ticket
without asking a human. `dor-semantic-evaluator` built that judgement; this
change runs it where a bad ticket costs least — inside the planner, right
after tickets are cut and before the epic is released for dispatch. 52% of
WIL and 22% of CRE tickets previously hit a readiness stop *after* dispatch,
each wasting 2-4 worker generations.

- New phase **Refinement**, between TicketGen and Completed (now 11 phases,
  up from 10). Driven by the dispatch loop as bash, like Crosscheck — no
  phase prompt, not a Linear-write phase. New `lib/planner-refinement.sh`:
  `planner_epic_id` (the shared EPIC_ID lookup, now also used by TicketGen),
  `planner_refinement_scan` (deterministic DoR check per child against its
  local `body.md`, caches the verdict, lists tickets needing a semantic
  pass), `planner_refinement_prompt scan|audit`, `planner_refinement_apply`
  (parses + applies both results via `dor-semantic-parse.sh`/
  `dor_semantic_apply`), `planner_refinement_unavailable`,
  `planner_refinement_gate` (stamps the epic `dispatch=true` once every
  child has a verdict — ready or not — and decides whether the planner
  itself halts), `planner_refinement_report` (the halt report: codes,
  quoted findings, disputed codes with the exact `dor-check.sh --waive`
  command), `planner_refinement_refresh_bodies`.
- Per ticket, Refinement runs the deterministic check, then (unless
  `PLANNER_REFINEMENT_SEMANTIC=false`) two `dor-semantic-agent` spawns in
  batches of `PLANNER_REFINEMENT_PARALLEL` (default 4): a scan that never
  sees the deterministic result, then an audit of it. A result that fails
  to parse is retried once, then recorded `SEMANTIC_UNAVAILABLE`.
- Blocking is per ticket, not per epic: the epic is stamped once every child
  has a verdict, so fleet dispatch can release ready siblings while a held
  ticket stays held. The planner itself is stricter — it halts at Refinement
  (no retry-budget consumption, same treatment as a Crosscheck halt) until
  every child is ready or waived.
- **BREAKING (planner state log):** TicketGen now writes each ticket's final
  body to `initiatives/{INIT}/tickets/{TID}/planner/body.md`, no longer
  stamps the epic manifest's `dispatch` flag, and no longer writes
  `TicketGen|dispatch-gate|done`. Its only phase-named success line is now
  `TicketGen|verify|done`; per-ticket generation progress moved to
  `META|ticketgen|…`. An initiative already carrying the retired
  `TicketGen|dispatch-gate|done` line (planned before this shipped) skips
  Refinement entirely on its next `resume`.
- `resume` reuses every cached verdict whose body hash and evaluator version
  are unchanged. New `resume <ID> --refresh-bodies` re-reads not-ready
  tickets from Linear (read-only) before re-evaluating — a one-shot flag,
  consumed and cleared, never sticky.
- `lib/planner-doctor.sh` gains a row resolving `dor-check.sh`/
  `dor-semantic.sh`/`dor-semantic-parse.sh` and reporting whether the
  `dor-semantic-agent` definition is installed. The unused
  `planner_dispatch_gate` (superseded by `planner_refinement_gate`) is
  removed from `planner-ticket-validate.sh`.
- No ticket-auto-pipeline or fleet-controller code change — both are
  consumed as-is (the semantic evaluator library/agent, and fleet-dispatch's
  existing per-ticket readiness refusal, which already treats a `SEMANTIC_*`
  code in `ready.missing` identically to a deterministic one).

## ticket-auto-pipeline 0.60.0 / fleet-controller 0.41.0 (2026-09-30)

`dor-semantic-evaluator`. The deterministic DoR check (`dor-check.sh`) proves
structural presence — a section exists, an AC line avoids known vague words. It
cannot judge whether the ACs are the *right* ACs, whether two requirements
contradict, whether a scope is meaningful, or whether an autonomous agent could
execute the ticket without asking a human. This change builds the semantic
evaluator contract that answers those questions — full schema in
`ticket-auto-pipeline/docs/dor-semantic-schema.md`. **No ticket carries any
effect from this change until a caller runs the evaluator** — the only caller,
the planner's Refinement phase (`planner-refinement-phase`), is a separate,
subsequent change.

- New `lib/dor-semantic.sh`: closed 8-code vocabulary (`DOR_SEMANTIC_CODES`,
  every value a member of `DOR_DIMENSION_KEYS`), bash-owned severity
  (`_dor_semantic_severity` — every code blocking unless listed in
  `DOR_SEMANTIC_ADVISORY_CODES`, default empty), `dor_semantic_prompt
  scan|audit` (paths only, never ticket text), `dor_semantic_apply` (verbatim
  quote verification against the normalised body — `_dor_semantic_normalise`
  folds smart quotes/dashes to ASCII, strips markdown emphasis and table
  pipes — before anything is stored).
- New `lib/dor-semantic-parse.sh`: strict parser for the two agent result
  blocks (`=== DOR_SEMANTIC_SCAN ===`/`=== DOR_SEMANTIC_AUDIT ===`), modelled
  on `adr-gate-parse.sh`/`human-hold-parse.sh`. **Behavioural difference from
  both**: an absent block is not a normal outcome here — exit 1, same as any
  other invalid block — and the parser writes no pipeline log line at all
  (the caller owns its own log grammar). `set -eo pipefail` is scoped to the
  CLI block only, so sourcing never leaks `errexit` into the caller.
- New `agents/dor-semantic-agent.md` (`tools: Read, Write`), spawned twice per
  ticket — scan first (body only), audit second (body plus the deterministic
  result) — so the scan never sees the deterministic verdict. Registered in
  `dispatch-table.json`'s `prompt_manifests` for skill fingerprinting (a
  manifest-only entry — no dispatch-table step references it, and the
  fingerprint hook already iterates every `prompt_manifests` key regardless).
- **`lib/manifest-write.sh`: `set_ticket_semantic`, the third writer of a
  ticket manifest's `ready` object** (alongside `set_ticket_readiness` and
  `waive_ticket_readiness_code`, sharing the same readiness lock). Merges
  blocking findings into `ready.missing` as `SEMANTIC_<DIMENSION_UPPER>`, by
  dimension not by code, so a waiver survives a rerun that names a sibling
  code for the same gap. Three bash-owned codes — `SEMANTIC_UNAVAILABLE`,
  `SEMANTIC_UNVERIFIED`, `SEMANTIC_STALE` — are always blocking, never
  affected by `DOR_SEMANTIC_ADVISORY_CODES`.
- **`set_ticket_readiness` preserve/stale rule (BREAKING for a ticket already
  carrying `ready.semantic`)**: a deterministic rescan whose fresh body hash
  still matches `semantic.body_hash` carries the semantic verdict and its
  `SEMANTIC_*` codes forward unchanged; any other case (including a changed
  body) stamps `semantic.stale: true` and replaces every prior `SEMANTIC_*`
  code with the single code `SEMANTIC_STALE` — a ticket edited after its
  semantic verdict can never pass dispatch on the deterministic check alone.
  `semantic` remains outside `set_ticket_readiness`'s allowed extras keys.
- `dor-check.sh`: `ensure_ticket_readiness` exports `DOR_SEMANTIC` (the cached
  `ready.semantic`, or empty) on every return path.
- `fleet-controller/lib/fleet-dispatch.sh` and `fleet-notify.sh`: the
  not-ready summary line and the Slack readiness message now append
  `SEMANTIC_*` codes and any disputed deterministic code, with its reason and
  the exact `dor-check.sh --waive <TID> <CODE> "<reason>"` command — report
  only, neither file branches on `ready.semantic` beyond the existing
  readiness return code, and fleet-controller still invokes no model.
- Tests: new `test-dor-semantic-parse.sh` (28 cases) and `test-dor-semantic.sh`
  (25 cases, including a canned-result run over 4 real DoR fixtures);
  extended `test-manifest-write.sh` (+19), `test-dor-check.sh` (+3),
  `test-skill-fingerprint.sh` (+1), `test-fleet-dispatch.sh` (+1),
  `test-fleet-notify.sh` (+1). Full suite green.

## ticket-planner 0.11.1 (2026-09-30)

`planner-phase-count-derivation`. Every agent prompt hard-coded its own position
("You are phase 4 of 10"), and the test suite hard-coded the phase count and
specific indices. `planner_phase_sequence` was already the single source of the
phase order, but nothing derived the count or a phase's position from it — inserting
a phase meant hand-editing a dozen scattered literals. Prerequisite for
`planner-refinement-phase`, which inserts a `Refinement` phase before `Completed`.

- **Two new helpers in `planner-state.sh`**: `planner_phase_count` (echoes the
  sequence length) and `planner_phase_position <phase>` (1-based, built on
  `planner_phase_index`; exit 1 with empty output for an unknown name).
- Every phase prompt in `planner-phase-prompts.sh` now computes `local _pos _count`
  from those helpers before rendering, replacing every "phase N of 10" / "(N of 10)"
  / "phase 7" literal, including the Specify prompt's reference to Crosscheck's
  position and the section-banner comments. Byte-identical output confirmed for
  the current 10-phase sequence.
- Planner test suite (`test-planner-transitions.sh`, `test-planner-integration.sh`,
  `test-planner-crosscheck.sh`, `test-planner-stop-conditions.sh`,
  `test-planner-state.sh`, `test-planner-lib-root.sh`) now derives phase counts,
  indices, and adjacent-transition counts from the sequence helpers instead of
  numeric literals or hand-copied phase lists. Order invariants that carry meaning
  (Appraisal first, Completed last, Crosscheck between Consensus and EpicGen) stay
  as name-based assertions. New tests confirm every rendered prompt's "phase N of M"
  matches the helpers, and that inserting a phase into the sequence grows the count
  and shifts positions with no other edit.
- No behaviour change: the sequence, transitions, and every prompt's rendered
  position stay exactly as they are today.

## 0.59.0 (2026-09-30) — also fleet-controller 0.40.0

DoR quality score (`dor-quality-score`). A review of `dor-readiness-gate-foundation`'s design found
four gaps: a structurally complete ticket could still pass while never saying *why* the work exists
or what "done" looks like; a bug ticket with reproduction steps but no expected/actual behaviour
statement passed `REPRO_MISSING`; nothing measured how complete a *ready* ticket's evidence actually
was, so a barely-passing ticket and an excellent one were indistinguishable; and a cached `ready`
verdict never went stale, so an edited ticket body kept its old verdict forever.

- **Two new hard codes**: `INTENT_MISSING` (body must state both a *why* and a *desired outcome*,
  each substantive and not a restatement of the Summary line) and `REPRO_NO_EXPECTED_ACTUAL` (bug
  tickets — `Expected Behaviour`/`Actual Behaviour` must both be present, independent of
  `REPRO_MISSING`).
- **Two new advisory codes**, strict-promotable per host like the existing catalog/test-data pair:
  `AC_IMPLEMENTATION_ONLY` (`DOR_STRICT_AC_IMPL`, every AC line is implementation activity with no
  observable outcome) and `VERIFICATION_REQUIRED_NOT_SELF_VERIFYING` (`DOR_STRICT_VERIFICATION`, no
  Verification Plan and no AC line states a concrete expected value — when at least half the AC lines
  are self-verifying, `VPLAN_MISSING` is satisfied by them instead of reported advisory).
- **`AC_VAGUE` widened** with a DoR-only second pass (`appropriate`, `reasonable`, `sufficient`,
  `robust`, `intuitive`, `seamless`, `gracefully`, `handled`) — `audit-ac-testability.sh` itself is
  unmodified, so `ticket-audit`'s own vague-AC detection is unaffected.
- **New diagnostic `dor_quality_score`** (0-100, ten weighted dimensions) plus a per-dimension
  breakdown and `semantic_coverage_gaps` (`requirement_completeness`, `contradictory_requirements`,
  `deep_scope_ambiguity`, `edge_case_sufficiency`) — computed from ratios over deduplicated
  acceptance criteria, immune to documentation volume and repetition. **The score never participates
  in the ready/not-ready decision** and introduces no threshold; `fleet-dispatch.sh`'s not-ready
  summary, `fleet_notify_readiness`'s Slack message, and `runs.jsonl`'s `run` event report it, and
  nothing branches on it. `DOR_DIMENSION_KEYS` is a single shared vocabulary a future semantic
  evaluator (JEV) will write findings against (`ready.semantic`, reserved but unused by this change).
- **Body-hash cache invalidation** — the manifest `ready` object now records `body_hash`;
  `ensure_ticket_readiness` recomputes when a locally-resolvable body's hash differs from the cached
  one (never a live tracker fetch on a cache hit). A legacy cache with no `body_hash` is still
  trusted as-is — no retroactive mass re-gating of tickets planned before this change.
- **`set_ticket_readiness` gains an optional 5th `extras_json` argument** (`score`, `dimensions`,
  `gaps`, `body_hash` — any other key rejected with exit 3); existing 4-arg callers are unaffected.
- **18 new adversarial fixture tickets** (plus a padding fixture proving volume doesn't raise the
  score) under `ticket-auto-pipeline/lib/tests/fixtures/dor/`, replayed read-only against every
  planner `body.md` on this host before merge to measure the new hard codes' real hit rate.
- **New [`docs/dor-readiness.md`](ticket-auto-pipeline/docs/dor-readiness.md)** — the full hard/
  advisory code table, dimension weights, gap vocabulary, and semantic-evaluator seam.
- Operators: `manifest-backfill.sh`'s readiness pass is unaffected (it stamps legacy tickets `ready`
  via a waiver, computing no score) — running it again after this release is optional, only useful
  if you want in-flight tickets to gain a score on their next natural re-scan.

## 0.58.0 (2026-09-29) — also fleet-controller 0.39.0

Definition of Ready readiness gate (`dor-readiness-gate-foundation`). Planner-cut tickets were
reaching a worker without the information needed to verify them — no Scope table, no Navigation
Path, no usable Test User section — and were stopped only at the entry gate, *after* a worker had
already been spawned and spent. Measured across both live tickets hosts (89 pipeline logs):
`PLANNED_BODY_INCOMPLETE` on 27 of 52 WIL tickets, `held: gate` "plan missing N/M verification
prerequisites" ×12, `CRITIQUE_BLOCKED` ×6 — 52% of WIL and 22% of CRE planned tickets burning 2–4
worker generations and 2–8h of wall clock each, one CRE ticket sitting 40 days across nine hold
lines. `VERIFY|pre-flight|fail|No test user` occurs zero times on either host — the entry gate always
caught these first — so the cost was entirely dispatch-side and, because `exit-path.sh` had no
readiness failure class, invisible in `runs.jsonl`.

- **New `lib/dor-check.sh`** — deterministic Definition-of-Ready check, no tracker mutation, no model
  invocation. Hard codes (block): `SCOPE_MISSING`, `NAV_PATH_MISSING`, `TEST_USER_MISSING`,
  `AC_MISSING`, `AC_VAGUE`, `REPRO_MISSING` (bug only), `FLAG_NEEDS_INFO`. Advisory codes (report
  only): `TEST_USER_UNRESOLVED`, `TEST_DATA_MISSING`, `TEST_DATA_UNSEEDED`, `VPLAN_MISSING`,
  `VPLAN_ROW_GAP`, `VPLAN_UNVERIFIABLE` — promotable to hard per host via the new
  `DOR_STRICT_CATALOG`/`DOR_STRICT_TEST_DATA` flags (both default `false`; neither live host has
  seeded a `test-users.json` yet, so a hard catalog check on day one would have refused nearly every
  ticket). `ensure_ticket_readiness` is a **self-healing cache**, not a backfill-only field — every
  consumer trusts the manifest's cached `ready` verdict when present, else computes and caches it
  live, so a ticket created after backfill runs is never permanently, unrecoverably not-ready. `dor-
  check.sh --waive <TID> <CODE> "<reason>"` is the minimal operator escape hatch for a hard-code false
  positive; a waiver clears exactly one code and can never be silently clobbered by a concurrent
  re-scan (both writers take a blocking `flock` — this manifest had no locking at all before this
  change), configurable via the new `MANIFEST_LOCK_TIMEOUT_SECS` (default 15s).
- **New `lib/vplan-parse.sh`** — the `### Per-Criterion Verification` table now has one parser shared
  by `gate-check.sh` Check 2.6 and `dor-check.sh`, instead of a second implementation guaranteed to
  eventually disagree with the first about what "a complete row" means.
- **Ticket manifest gains a `ready` object** (status, checked-at, hard `missing`, advisory, per-code
  `waived`). Hard refusal at three points: `fleet-dispatch.sh` skips a not-ready child (counted
  distinctly from `blocked`); fleet-detect D-11/D-18 use the same predicate and D-18 additionally
  reports (never auto-resumes) a not-ready child that's gone stale past the new
  `FLEET_READY_STALE_HOURS` (default 48h) or is named in a sibling's `blocked_by`, notified once per
  `(tid, reason)` via the new `fleet_notify_readiness`; the entry gate's new Check 2.7e gate-stops a
  planned ticket with `TICKET_NOT_READY`. None of this ever fires for an ad-hoc ticket — every site
  uses the same `ticket_is_planned` discriminator, which is now the *only* correct one:
  `flow.sh`'s `_ensure_manifest` stamps an `_adhoc`-initiative manifest onto every non-epic trigger,
  so bare manifest existence stopped meaning "planned" before this change shipped.
- **`exit-path.sh` gains an 11th failure class, `readiness`**, checked ahead of
  `approval_gate`/`review_failure`/`orchestration_failure` so a `TICKET_NOT_READY`/
  `PLANNED_BODY_INCOMPLETE`/`CRITIQUE_BLOCKED` gate-stop, or a plan-missing entry-gate hold matched
  from the `GATE|gate|fail|held: plan missing` log line itself (never from the bare `"held: gate"`
  outcome string `pipeline-finalize.sh` writes), is counted as a readiness stop instead of folding
  into a more generic sibling class. `run-summary.sh`'s `runs.jsonl` `run` event gains a matching
  `readiness_stops` counter. **This reclassification is retroactive**: `derive_failure_class` is a
  pure on-demand re-derivation, not a value frozen at write time, so a report comparing
  `failure_class` counts across this release will see different numbers for the same historical
  evidence — already-archived logs carrying `CRITIQUE_BLOCKED` or `PLANNED_BODY_INCOMPLETE` now
  report `readiness` instead of their former `review_failure`/`orchestration_failure`. Intentional:
  those stops were readiness problems misclassified before this change existed.
- **Side effect, called out explicitly rather than left implicit:** fixing `dor-check.sh`'s inherited
  `set -eo pipefail` leak (guarding `audit-ac-testability.sh`/`audit-test-data-check.sh`'s file-scope
  `set` line the same way `lib/events.sh`/`lib/fence-check.sh` already do) also fixes `ticket-audit`'s
  pre-existing, unrelated inheritance of the identical leak — `ticket-audit` sources both files
  directly and has carried this since they were written. Strictly safer (removes an unintended
  `errexit`/`pipefail` flip nobody asked for); `ticket-audit`'s existing test suites were run
  unchanged after the fix and pass, confirming no hidden reliance on the leaked options.
- **Two pre-existing issues observed, not fixed here** — noted so the next author doesn't read them
  as current: the `fleet-dispatch` spec still describes live-Linear fallback scenarios that
  `tracker-planner-and-fallback-cutover` already deleted; and `ticket-audit` has other sourcing
  patterns, beyond the two files above, not touched by this change's fix.
- Backfill (`manifest-backfill.sh`) is now **recommended, promptly, one time per host** rather than
  strictly mandatory — self-healing means a new ticket no longer needs it — but still matters for an
  already-approved, in-flight ticket, so it isn't judged live for the first time against rules that
  postdate its approval.

## 0.57.0 (2026-09-27) — also fleet-controller 0.38.0, ticket-planner 0.11.0, knowledge-curator 0.2.1

**BREAKING, one-way door:** Tracker planner and fallback cutover (`tracker-planner-and-fallback-cutover`,
Track B — the authority flip, Change 3 of 3, closing the programme `tracker-flow-projection-cutover`
started). ticket-planner creates every epic and ticket with **no Linear labels at all** — EpicGen and
TicketGen both pass an empty label array to `planner_linear_create_issue`. The 10 labels the planner
used to write (`planned`, `INIT-*`, `pre-approved`, `blocked-by:*`, `state:execution`, and the 5 type
labels `bug`/`feature`/`improvement`/`security`/`chore`) are retired outright, along with the `epic`
marker label. Every fact they used to carry now lives in the local ticket/epic manifest instead
(`REPOS_ROOT/.ticket-auto/initiatives/{INIT}/tickets/{TID}/planner/manifest.json` and the sibling
`epic/manifest.json`), written once at creation time and read by every call site this and the two
prior changes migrated: `gate-check.sh`, `appraise-fast-path.sh`, `planned-ticket-check.sh`,
`planned-ticket-body-check.sh`, `planner-artifacts.sh`, `run-identity.sh`,
`ticket-setup/setup.sh`, `epic-precondition.sh`, `epic-branch.sh`, `branch-resolve.sh`,
`fleet-detect.sh`, `fleet-dispatch.sh`, `fleet-feedback.sh`, and `fleetd/phase_dispatch.py`. Every
live-fallback branch these files used to fall back to on a missing manifest is deleted, not merely
bypassed — a ticket or epic with no manifest now reports that condition explicitly rather than
falling back to a live Linear read. The `TICKET_LOCAL_MANIFEST_DISABLE` kill switch is removed for
the same reason: with no fallback left anywhere, it could only make every manifest read fail, never
restore the retired behavior. `planner-doctor.sh`'s preflight check no longer verifies the 4 former
contract labels exist on the team — it checks the 4 labels the board driver still projects instead
(`needs-info`/`needs-adr`/`rejected`/`reviewed`).

**The backfill step is mandatory, and its failure mode is silent, not loud.** Any ticket or epic
created *before* this release has no local manifest yet. `manifest-backfill.sh` — introduced by
`tracker-approval-by-script` and extended by this change to also seed `type`/`initiative`/
`blocked_by`/`flags` on tickets and the `dispatch` stamp on epics — must be run against every host's
`REPOS_ROOT` before upgrading a fleet that has any in-flight or dispatch-pending work.
**An epic with no `dispatch` stamp is never enumerated by fleet-detect.sh or fleet-dispatch.sh after
this release — it presents as an idle fleet, not an error.** There is no exception or warning printed
anywhere in the pipeline for this case; the only way to know is to run the backfill's `--dry-run`
first and read its per-field coverage counts.

**Verification status.** Task 1.7/1.7a of this change — a side-by-side parity comparison between the
manifest-derived and live-label-derived population/state, meant to run once before this cutover
while the planner was still writing labels — was explicitly waived rather than performed (no live
fleet was available when this change was authored). That evidence can never be produced again: no
epic will exist, ever, with both live labels and a manifest to diff against once this release ships.
Validation rests entirely on a live end-to-end functional run on the tickets host (planner creates a
zero-label epic and tickets, fleet dispatches from manifests, `blocked_by` resolves against local
terminal state, the epic-branch-ready and stalled-approved-children detectors both fire) — see
`ticket-auto-pipeline/docs/label-audit.md`'s final disposition entry for the full record.

## 0.55.0 (2026-09-23) — also fleet-controller 0.36.0

**BREAKING, one-way door:** Tracker flow projection cutover (`tracker-flow-projection-cutover`,
Track B — the authority flip, Change 2 of 3). `flow.sh` stops calling the tracker entirely: no
`get_issue`, no `get_team`, no `update_issue`, no post-trigger assertion. It is now a purely local
state machine — its inputs are `workflow.json` and the ticket's manifest, its outputs are the
manifest (`stage`, `flags`, `rev`, `pending_event`) and exactly one outbox event per invocation,
idempotency-keyed `{tid}:{rev}` so a crash on either side of the emit still resolves to exactly one
record. `board_drivers.linear` goes from `{}` to a real, populated projection table; the driver
(`lib/board-drivers/linear.sh`) now writes real desired state to the board — a column plus at most
four human-signal labels (`needs-info`, `needs-adr`, `rejected`, `reviewed`) — preserving every
label it does not own and declining to mutate when nothing would change. A permanently-unprojectable
event is recorded (`META|board-projection|fail`) and skipped rather than blocking the ticket
forever; a repeatedly-failing one is dead-lettered after `FLEET_BOARD_MAX_ATTEMPTS` (default 5)
attempts, with a `BOARD_PROJECTION_STALLED` Slack notification. `Simple`/`Complex` are removed —
completing the removal this repo's own `docs/label-audit.md` classified `vestigial` and deferred
only because of `flow.sh`'s now-deleted `COMPLEXITY_OPPOSITE` machinery and the three `phase1.sh`
tests that pinned issue #170, which cannot recur once neither label is written and are deleted
with it. Exit code 7 (`STATE_ASSERTION_FAILED`) is retired along with the tracker assertion it
reported; every consumer that branched on it (`skill-preamble.md`/`skill-preamble-auto.md`,
`fleetd/orchestration.py`, `fleetd/phase_dispatch.py`) is updated.

**Migration is a three-step, per-host operator action — read this before upgrading a host that
runs `fleetd`.** The board pusher (`FLEET_BOARD_PUSHER_ENABLE`) stays `false` by default even in
this release, deliberately: every existing host's outbox cursors sit at 0 (the pusher has been
opt-in since Phase B2, and every mapping was a no-op until now), so flipping the default without
first fast-forwarding them would replay each ticket's entire transition history and flap its board
column through every past state before settling on the correct one — visible to everyone watching
the board, and undoable by nothing. Order, exactly:
1. Deploy this release. Projection is inert (`FLEET_BOARD_PUSHER_ENABLE` still `false`); `flow.sh`
   itself still emits and drains its own ticket's outbox at every invocation, so nothing regresses.
2. Run `skills/ticket-flow/board-cursor-fastforward.sh` once against each host's pipeline log
   directory (`--dry-run` first to see the count of cursors it would advance — a non-zero count on
   a host that has been running `fleetd` is the expected, confirming result).
3. Set `FLEET_BOARD_PUSHER_ENABLE=true` and restart `fleetd`.
See `fleet-controller/README.md` for the full operator walkthrough.

- `lib/events.sh`: `emit_event` gains `--idem KEY` — a record already carrying that key is not
  appended again (checked under the same per-ticket lock as the sequence assignment). The outbox
  record gains an eighth field, `idem`, nullable.
- `lib/manifest-write.sh`: new `set_ticket_transition`/`set_epic_transition` (the one atomic write
  for `stage`+`flags`+`rev`+`pending_event`) and `clear_pending_event`/`clear_epic_pending_event`.
  An empty `stage` argument means "leave the manifest's stage as it currently is," not "reject the
  call" — needed for a `to: null` trigger firing on a ticket that has no stage yet at all.
- `lib/board-cursor.sh`: cursor files gain an `attempts` field (`board_cursor_note_failure`
  increments it without advancing `seq`; `board_cursor_advance` resets it to 0 on success) —
  the basis for the dead-letter mechanism in `outbox-drain.sh` and `fleetd/pusher.py`.
- `lib/outcome-label-check.sh`: no longer fetches the issue at all. Reads/writes the manifest's
  `outcome_label` field directly — the outcome was never really a tracker-label check (the board
  driver never projects it), so this was always a self-check on this file's own write.
- `lib/branch-resolve.sh`: `uat_decide_trigger` no longer emits `pr-review-passed` itself — the
  emission moved onto `flow.sh`, via each trigger's own `emits` declaration, so it fires only after
  the verdict gate has allowed the transition, not before the transition is even attempted.
- New `skills/ticket-flow/board-cursor-fastforward.sh` — the one-shot migration step, task 2 above.
- `fleet-controller/lib/fleet-detect.sh`: `detect_flow_failures` (engine #6) is now an always-0
  stub — its sole signal, `retry|flow-sh|fail`, was written only by `flow.sh`'s deleted non-JSON-
  response handler and nothing writes it any more. `detect_outbox_staleness` (engine #19) now reads
  the dead-letter marker and reports a dead-lettered entry as a lost mutation, not a pending one —
  its comment claiming "no board mutation has been lost" was true only while the driver was a no-op.
- Full design: `openspec/changes/tracker-flow-projection-cutover/` (or its archived spec once
  promoted).

## 0.54.0 (2026-09-23) — also fleet-controller 0.35.0

**BREAKING:** Tracker approval by script (`tracker-approval-by-script`, Track B — the authority
flip, Change 1 of 3). A human approves a gated ticket by running `/ticket-approve {TID}`, not by
adding the `approved` label in Linear — the label is no longer written by `human-approve`/
`pr-iterate`, and no decision path reads it anymore. This reverses B4's "informational only, never
a decision read" stance: B4 kept the live-label read because a script wasn't yet the sole approval
actuator, so a stale cached manifest value was a real false-approval risk; with `/ticket-approve`
as the only actuator, that risk no longer exists, and the manifest becomes authoritative by
construction. All six decision reads B4 left on the tracker are migrated with no fallback:
`gate-check.sh` Checks 2.8b/2.8c/4 and `_gate_reapprove` (via a new shared `_gate_manifest_approved`
helper — two-factor: `approved` **and** `stage` must both match, so a manifest carrying a stale
approval fact for a ticket that never actually transitioned cannot pass), `detect-resume.sh`'s
`GATE_HELD` resume detection, and fleet-controller's D-18 stalled-approved-children scan. A missing
manifest is now a distinct, logged condition (`META|manifest|warn|MANIFEST_MISSING`) rather than a
silent "not approved." New `/ticket-reject` clears the fact on rejection. Ad-hoc (non-planner)
tickets get a reserved `_adhoc` initiative so `/ticket-approve` never silently no-ops on one. A
one-shot `lib/manifest-backfill.sh` seeds `approved`/`approval_provenance`/`stage` from the tracker
for tickets already in flight — **operators must run it once** (`--dry-run` first if preferred);
an un-backfilled ticket approved by label before this ships holds at its gate until
`/ticket-approve` is run against it. The label is never removed from existing Linear issues, only
stops being written to new transitions — `git revert` remains a clean rollback for this change
alone (the next change in the programme, `tracker-flow-projection-cutover`, is a one-way door).

- `manifest-write.sh`: new `ensure_ticket_manifest` (ad-hoc provisioning), `set_ticket_stage`/
  `set_epic_stage`. Fixed a latent `set -e` landmine in `get_ticket_manifest_field` and the new
  `ensure_ticket_manifest` — a bare `var=$(failing_cmd)` aborts the caller's whole script under
  `set -e` (which `flow.sh`/`gate-check.sh` both set) before the return code can be checked; now
  guarded with `|| rc=$?` everywhere a manifest-read helper's failure is a normal, expected outcome.
  Also widened `_MANIFEST_ID_RE` to allow a leading `_` (the reserved `_adhoc` initiative needs to
  pass the same validation every ordinary ID does).
- `flow.sh`: writes `stage` for every trigger with a non-null destination; bootstraps the manifest
  via `ensure_ticket_manifest` before any write; `_write_approval_manifest` now also clears the
  fact on `implement-complete`, not only `re-claim` — a gap in the original design that would have
  let a ticket loop `uat-fail` back to `Ready` with a stale `approved: true` still on record.
- New skills `ticket-approve`/`ticket-reject`, thin wrappers around `flow.sh human-approve`/
  `human-reject` plus a manifest read-back verification.
- `gate-check.sh`, `detect-resume.sh`: now source `manifest-read.sh` directly — previously absent
  from both, so the pre-existing manifest-first read in `gate-check.sh` Check 2.7b was unreachable
  in production (`bash gate-check.sh` runs as its own subprocess with nothing pre-sourced).
- `pipeline-finalize.sh`: `runs.jsonl`'s `approval_provenance` reads the manifest only — the live
  `IssueHistory` fallback for provenance is removed (the history fetch itself stays, for the
  broader `approved_by`/`approved_at`/`human_actions` fields this change doesn't touch).
- `fleet-detect.sh` D-18: reads the child's manifest `approved`+`stage` instead of a live-label
  `grep`, same two-factor shape.
- `tracker-label-inventory` gains a fourth classification, `projected` — a formerly-`control` label
  whose every decision read has been relocated with no fallback remaining, and which may therefore
  stop being written without further reader search. `approved` is the first label this audit has
  ever reclassified off `control` (see `docs/label-audit.md`).
- Regression tests: `test-manifest-write.sh`/`test-manifest-read.sh` (ad-hoc provisioning, stage
  round-trip), `test-ticket-approve.sh` (new), `test-manifest-backfill.sh` (new), `test-gate-check.sh`
  (two-factor pass/hold/missing-manifest-warn matrix across all four checks), `phase1.sh` (stage
  writes, the `uat-fail` invariant), `test-fleet-detect.sh` (D-18 manifest-only), `test-detect-resume.sh`
  (`GATE_HELD` manifest-missing distinct from not-approved).

## 0.53.0 (2026-09-23) — also fleet-controller 0.34.0

Tracker inbound approval (`tracker-inbound-approval`, Track B Phase B4 of the tracker-decoupling
programme): closes two gaps `approved` was left with when B1-B3b migrated every other local fact.
(1) A router-driven complex/manual-mode ticket held at the entry gate on the default (non-phase-
dispatch) path now gets a `hold_kind='gate'` store row — `Supervisor._gate_hold_intake_pass`
(fleet-controller), symmetric to the existing `_human_hold_intake_pass`, reads each ticket's event
outbox for the latest unreleased `gate-held` event whose reason is one of the 3 approval-type
reasons (`complex-ticket`, `manual-mode`, `default-fallback` — the other 5 `_gate_emit_held` sites
are content/fetch holds and are out of scope), mints the row via the same store primitives, and
posts no comment/notification (a gate hold has no free-form question). Wired into `run_observe`
unconditionally, not gated behind `FLEET_PHASE_DISPATCH_ENABLE`. (2) The ticket manifest gains
`approved`/`approval_provenance` (`human`|`policy`) fields — informational only, **never read by a
gate decision**: `gate-check.sh`'s approval-decision reads (Checks 2.8b, 2.8c, 4, reapprove) stay
live-only, deliberately, because every one of those sites already fetches unconditionally for other
reasons (a manifest-first read would skip zero fetches) and `approved` — unlike every field B3
migrated — is not monotonic (it can be revoked outside `flow.sh`), making a stale cached `true` a
real false-approval risk for no offsetting benefit. `flow.sh` gained `--provenance <human|policy>`
(default `human`) on `human-approve`/`pr-iterate`, written to the manifest only after the
post-trigger assertion confirms the mutation; `gate-check.sh` Check 5 and `ticket-pr-iterate`'s own
machine-driven re-approval both pass `policy` explicitly; `re-claim` clears both fields.
`pipeline-finalize.sh`'s `runs.jsonl` human-approval attribution reads the manifest field first,
live `IssueHistory` scan as fallback — the intended consumer these fields exist for.

- `gate-check.sh`: `_gate_emit_released` calls added at Check 5's policy auto-approve and Check
  2.8c/Check 4's manual-mode Linear-approval overrides, completing the held/released outbox pair for
  every approval-type gate hold; Check 5 passes `--provenance policy` to `flow.sh`.
- `manifest-write.sh`: new `set_ticket_approval` (overwrite-not-append, same shape as
  `outcome_label`; clears both fields on `false`).
- `flow.sh`: new `--provenance` flag; manifest write sequenced after the idempotent-skip exit and
  after the real-mutation assertion succeeds, never before.
- `pipeline-finalize.sh`: `runs.jsonl`'s `human` event gains `approval_provenance`.
- `fleet-controller/fleetd/supervisor.py`: new `_gate_hold_intake_pass`, `_find_unreleased_gate_hold`.
- Regression tests: 6 new `test-gate-check.sh` cases (3 release-pairing, 4 stale-manifest-ignored,
  sharing a helper), 2 `test-manifest-write.sh`, 1 `test-pipeline-finalize.sh`, 3 `flow.sh`
  (`skills/ticket-flow/tests/phase1.sh`), 6 `GateHoldIntakePassTest` cases in `test_supervisor.py`.

## 0.51.0 (2026-09-20) — also fleet-controller 0.32.0

Tracker event-board pusher (`tracker-event-board-pusher`, Phase B2 of the tracker-decoupling
programme, Track B): the per-ticket event outbox Phase B1 built now has a consumer. A pass drains
each ticket's outbox in `seq` order and dispatches every entry to every configured board driver, so
a board's column state becomes a projection of the event stream rather than something the pipeline
writes to directly — proven on the ten hold/lifecycle events that had zero existing Linear
projection before this phase (`gate-held`, `gate-released`, `human-hold-requested`,
`human-hold-released`, `pr-opened`, `pr-merged`, `verify-failed-retrying`, `ticket-killed`,
`blocked`, `unblocked`). The router's ~dozen existing direct `flow.sh` call sites are deliberately
untouched — see design.md Decision 1 — so nothing about today's Linear board behavior changes.

- New `ticket-auto-pipeline/lib/board-cursor.sh`: flock-guarded, atomic (`tmp`+`mv`) per-`(ticket,
  board)` cursor read/advance helper, shared by the standalone drain and fleetd's pusher — one
  implementation of the locking/read/write sequence, not two. Cursor state is a flat file beside the
  outbox it tracks, never a `fleet-state.db` row: the standalone drain must work identically with
  fleetd not running at all.
- New `ticket-auto-pipeline/lib/board-drivers/linear.sh`: the one shipped production board driver.
  Its mapping is sourced from `workflow.json`'s `board_drivers.linear` object (`{}` in this phase),
  so every event is an explicit, logged no-op — there is nothing yet for a real mapping to
  reproduce. Resolves its own paths via `BASH_SOURCE`, never the invoker's `$PWD`.
- New `ticket-auto-pipeline/lib/tests/fixtures/board-drivers/jsonl-audit.sh`: a test-only fixture
  driver (never referenced in production config) proving genuine multi-driver dispatch.
- New `ticket-auto-pipeline/skills/ticket-flow/outbox-drain.sh`: the standalone per-ticket drain,
  wired into `pipeline-finalize.sh` at every router exit point (success and gate-held/human-hold
  alike) so a fleetd-down run still drains its own ticket before the process ends.
- New `fleet-controller/fleetd/pusher.py`: the same drain as a periodic fleetd pass, glob-discovering
  outbox files (never a registry) so a from-cold-start sweep is total. Gated behind
  `FLEET_BOARD_PUSHER_ENABLE` (default `false`) — same "ships inert until proven" precedent
  `FLEET_PHASE_DISPATCH_ENABLE` set. Locking is Python's own `fcntl.flock` on the identical
  lock-file path the bash cursor library locks, which correctly excludes bash callers too.
- New `fleet-controller` detector #19, `detect_outbox_staleness`: WARN-only, flags a `(ticket,
  board)` pair whose oldest unconsumed outbox entry is older than
  `FLEET_OUTBOX_STALE_THRESHOLD_SECS` — makes the accepted "no fleetd, router killed externally" gap
  observable rather than silent. Detection only; never drains or mutates anything.
- New env vars: `FLEET_BOARD_DRIVERS` (default `linear`), `FLEET_BOARD_PUSHER_ENABLE` (default
  `false`), `FLEET_BOARD_PUSHER_INTERVAL` (default 300), `FLEET_OUTBOX_STALE_THRESHOLD_SECS`
  (default 3600).
- `workflow.json`'s `board_drivers` placeholder is now `{"linear": {}}` — driver registered, no
  active mappings yet, distinct from the field not existing at all.
- Unaffected: the outbox format and vocabulary from B1, every existing Linear-visible ticket state
  (the `linear` driver is a no-op, so nothing to keep byte-identical to besides "no new writes"),
  and the live fleetd daemon's actual behavior (the new pass ships disabled).

## 0.50.15 (2026-09-19) — also fleet-controller 0.31.13

Tracker event vocabulary and emitter (`tracker-event-vocabulary-and-emitter`, Phase B1 of the
tracker-decoupling programme, Track B): a new append-only per-ticket event outbox
(`ticket-auto-pipeline/lib/events.sh`, `emit_event <tid> <event> <json>`) and the closed, board-agnostic
event vocabulary it validates against. Dual-write only in this phase — nothing consumes the outbox
yet, and no call site stops writing to Linear or the pipeline log; the Linear board is unaffected.

- New `lib/events.sh`: JSON-Lines outbox (`{tid}-outbox.jsonl`, one record per line — `{seq, tid, ts,
  gen, event, data, from_hint}`), a per-ticket `flock` (deliberately separate from `flow.sh`'s own
  lock — see design.md), the shared generation fence, and closed-vocabulary validation. Independent of
  `flow.sh` — gate holds and human holds never call it, and `flow.sh`'s idempotency rule would swallow
  their emission if it did.
- New `lib/fence-check.sh`: the generation-fence decision logic extracted from `flow.sh` so both
  `flow.sh` and `events.sh` reject a stale-generation write identically.
- `skills/ticket-flow/state-machine.json` renamed to `workflow.json`, gaining a `vocabulary` section
  (29 declared events) separate from the pre-existing Linear-specific `triggers` table, plus an empty
  `board_drivers` placeholder reserved for a later phase. `pr-review-pass-done`/`pr-review-pass-uat`
  collapse into one fact, `pr-review-passed{uat_required: bool}`, emitted by `branch-resolve.sh`'s
  `uat_decide_trigger`; every other trigger maps 1:1 via `flow.sh`'s new generic post-mutation
  dual-write. Ten previously-unemitted facts added: `gate-held`, `gate-released`,
  `human-hold-requested`, `human-hold-released`, `pr-opened`, `pr-merged`, `verify-failed-retrying`,
  `ticket-killed`, `blocked`, `unblocked`.
- Dual-write wired at: `flow.sh` (generic, every non-collapsed trigger), `gate-check.sh` (8 hold sites,
  1 release site), `human-hold-parse.sh` (request), `fleetd/gate_hold.py` (human-hold release),
  `fleet-intervene.sh` (6 confirmed-kill sites), `epic-branch.sh` + `ticket-verify/SKILL.md` (PR
  opened), `merge-poll.sh` (PR merged, sourced from `runs.jsonl`'s own `merge` event, ordered after
  `META|outcome`), and `fleetd/supervisor.py`'s phase-dispatch verify-retry transition.
- `validate-linear-config.sh`, `ticket-preamble.sh`, and `gen-mermaid.sh` updated to read
  `workflow.json`. Repo-wide sweep of `state-machine.json` string literals across docs, tests, and
  comments.
- **Known gap, not implemented in this phase:** `blocked`/`unblocked` are declared in the vocabulary
  but have no wired call site — `blocked-by:*` label auto-removal (`auto_remove_when:
  blocker_reaches_done`) was found to be undocumented-but-never-implemented pre-existing behavior, not
  something this phase can safely wire dual-write into without first building the feature it would
  describe.

## 0.50.14 (2026-09-19) — also fleet-controller 0.31.12

Tracker read failure policy (`tracker-read-failure-policy`): classifies every
bash call into `linear-api.sh`'s client as **decision** (a branch depends on
the value) or **informational**, with a documented safe direction per
decision read (`docs/tracker-read-classification.md`, 33 decision points
across 36 line references). Adds a shared `tracker_read <class> <safe-value>
-- <command...>` helper in `linear-api.sh` that logs `META|tracker-read-fail`
uniformly on failure and migrates the informational reads in
`run-identity.sh`, `planned-feedback-write.sh`, and `fleet-feedback.sh` onto
it.

**BREAKING (fleet-controller)**: `fleet_dispatch_initiative`'s blocked-by
resolution had no `else` branch on a failed blocker `get_issue` — a child
whose blocker was merely unreadable (not necessarily `Done`) could dispatch
anyway. Now fails closed: an unreadable blocker withholds the child, logged
explicitly so "nothing dispatched this cycle" stays diagnosable. **A ticket
that previously dispatched during a tracker outage will now wait instead.**

**Behaviour change (ticket-auto-pipeline)**: the entry gate's
`LINEAR_FETCH_FAILED` is no longer an immediate gate-stop. `_gate_fetch_issue`
now holds (the same `held: ` shape as a complex-ticket or manual-mode hold,
resumable via the existing hold infrastructure with zero new code) for the
first `GATE_FETCH_MAX_ATTEMPTS - 1` (default 3) consecutive failures, and
only gate-stops once that cap is exhausted. Reapprove-gate context is
unaffected — still an immediate gate-stop, never conflated with
`APPROVAL_REVOKED`. `fleetd/gate_hold.py`'s reconciler gets its own
independent cap (`FLEET_GATE_FETCH_MAX_ATTEMPTS`) for the same reason,
since its scratch-log probes can't see the bash-side counter across passes —
without it, a persistent tracker outage would hold and silently re-probe
forever via the reconciler once the (currently not-yet-default)
phase-dispatch rollout starts creating gate-kind hold rows.

## 0.50.13 (2026-09-19)

Tracker label audit (`docs/label-audit.md`, new): every label declared in
`state-machine.json` classified as `control`, `human-signal`, or `vestigial`
with file:line evidence, per the `tracker-label-inventory` capability. Removes
the `claimed` label — zero readers repository-wide, fully redundant with
visible ticket state and assignee. `state-machine.json` gains a pointer
comment (`_label_audit`) to the audit file.

Two other labels originally proposed for removal were not removed after
execution surfaced evidence the audit hadn't checked: `pre-approved` is
reclassified `human-signal (reserved)` — `ticket-planner`'s own docs describe
it as deliberately held for a specified-but-dormant future feature, not dead
weight — and `simple`/`complex` removal is deferred as separate follow-up
work, since it's entangled with issue #170's stale-opposite-label regression
tests rather than a JSON-only change. Both stay written exactly as before.

## 0.50.12 (2026-09-19) — also fleet-controller 0.31.11

Consolidates five independent tracker transports (three near-duplicate
inline `curl` queries in `fleet-detect.sh`, one in `fleet-dispatch.sh`, one
in `epic-branch.sh`) onto `lib/linear-api.sh`'s client, which now exposes
`get_epics_by_label`. One declared response shape (unwrapped, matching
`get_issue`'s existing convention), asserted by tests instead of by
convention, with uniform retry/backoff inherited from `linear_graphql`.

**Real bug fixed**: `fleet-feedback.sh`'s `_get_initiative_labels` read
`.data.issue.labels.nodes[]?.name` against `get_issue`'s already-unwrapped
output, so per-initiative feedback grouping returned empty on every call in
production — silently, since "no initiative labels" is indistinguishable
from "ticket has none". Its test stubbed the wrapped shape and passed. Fixed
to read `.labels.nodes[]?.name` directly; the test is rewritten against the
shape the client actually returns. **Observable behaviour change**:
initiative-grouped feedback files now populate under
`{REPOS_ROOT}/.ticket-auto/initiatives/{ID}/feedback/` where they
previously did not.

Also: `detect-resume.sh`'s `CURRENT_SCHEMA_VERSION` is corrected from `2`
(nothing ever emitted that value) to `1` (matching the only writer and the
format spec) — every real pipeline log was silently falling through the
v0/v1 grace branch instead of the exact-match branch. `SENTINEL_DIR`'s two
conflicting defaults (`./logs` vs `$HOME/.claude/state/ticket-flow`) are
reconciled to the latter, since a cross-run sentinel must not be
working-directory dependent; this was already the value in effect for
`validate-linear-config.sh` in practice (`config.sh`'s default is sourced
first, transitively, via `linear-api.sh`), so this closes the declared
inconsistency without changing observed installs — beyond a one-off
sentinel-cache revalidation for a workspace that happened to run from a
directory where `./logs` and the new path disagreed. A phantom `list_issues`
bash function (never implemented — only the MCP form is real) is removed
from the documented access-strategy table, and that table's three
copies (`lib/skill-preamble.md`, `lib/skill-preamble-auto.md`,
`skills/ticket-auto/SKILL.md`) collapse to one source with the other two
referencing it.

## 0.50.11 (2026-09-16) — also fleet-controller 0.31.10

Fixes `EPIC_BRANCH_PUSH_HOOK` (issue #381): epic dispatch could silently
no-op. `ensure_epic_branch` creates the epic branch as a plain ref at
`origin/<base>` — deliberately no checkout, since the shared `REPOS_ROOT`
clone may be in use by other processes — and then pushes it. A repo-local
pre-push hook runs its preflight against whatever branch that shared clone
*happens to have checked out*, which has nothing to do with the ref being
pushed. A stale feature branch left behind by a previous implement session
was enough to fail the push, delete the local ref, and gate-stop the whole
initiative.

Root cause, part two: that gate-stop was invisible. `ensure_epic_branch`
discarded the push output entirely (`>/dev/null 2>&1`), and
`_fleet_dispatch_initiative_locked` echoed `EPIC_BRANCH_UNAVAILABLE` to
**stderr** before returning 0. `supervisor.py`'s `dispatch_epic` reports the
last **stdout** line as the `/dispatch` response message, so the caller saw
the preceding validation line and a `"queued": [], "spawned": []` body — a
clean no-op, not a failure. The stop-file gate in the same function already
echoed its skip reason to stdout; that asymmetry was the bug.

- `ticket-auto-pipeline/lib/epic-branch.sh` — `ensure_epic_branch` now
  asserts the zero-commit invariant (the new ref's sha equals
  `origin/<base>`'s) rather than assuming it, and skips the pre-push hook
  only when the assertion holds: a ref identical to its base carries no
  commits for a hook to meaningfully check. `EPIC_BRANCH_PUSH_VERIFY=true`
  forces full verification. Commit pushes by implement agents go through a
  checked-out branch, fail the assertion, and are hook-verified exactly as
  before. Push output is captured instead of discarded, and the last lines
  of it are appended to the `failed to push branch ... to origin:` message,
  so the reason (hook rejection, auth, non-fast-forward) is diagnosable. The
  `git branch -D` wedge cleanup on failure is unchanged. The second push in
  `epic_branch_sync` is untouched — it is preceded by a real checkout of the
  epic branch, so its hook run is correctly targeted.
- `fleet-controller/lib/fleet-dispatch.sh` — `_fleet_dispatch_initiative_locked`
  captures `ensure_epic_branch`'s output and emits the `EPIC_BRANCH_UNAVAILABLE`
  gate-stop to **stdout** (keeping a stderr copy for existing log consumers),
  with the underlying reason appended. The last-stdout-line contract now
  carries the gate-stop; the `return 0` and every other dispatch behaviour
  are unchanged.
- `fleet-controller/fleetd/supervisor.py` — `dispatch_epic` scans both
  streams, for every return code, against a new `_DISPATCH_GATE_STOP_MARKERS`
  tuple (`EPIC_BRANCH_UNAVAILABLE`, `epic-branch: failed to push` — both
  failure-only; the `epic-branch.sh not sourceable` warning is deliberately
  excluded, since dispatch still enqueues after it and marking it would
  mislabel a successful run) and promotes the last matching line to
  `message`. The response
  additively gains `gate_stop` (the matched marker, `''` when none) —
  `_handle_dispatch` serializes the whole dict, so existing clients are
  unaffected. The `rc != 0` stderr branch is unchanged.
- `fleet-controller/README.md`, `fleet-controller/CLAUDE.md`,
  `fleet-controller/docs/fleet-controller.md`,
  `ticket-auto-pipeline/CLAUDE.md` — document `EPIC_BRANCH_PUSH_VERIFY`, the
  stdout gate-stop, and the new `gate_stop` key in the `POST /dispatch`
  response shape.
- Tests — `test-epic-branch.sh` gains four cases around a real failing
  `pre-push` hook: zero-commit push succeeds anyway, `EPIC_BRANCH_PUSH_VERIFY=true`
  honours the hook, the hook's own stderr reaches the failure message, and —
  the load-bearing guard — a ref that actually carries commits is still
  hook-verified and never reaches origin. `test-fleet-dispatch.sh` asserts the
  gate-stop is the last stdout line and carries its reason.
  `test_worker_status_api.py` covers the stdout and stderr-only gate-stop
  paths, `gate_stop == ''` on a clean dispatch, and that the sourcing
  warning is not misreported as a gate-stop.

## fleet-controller 0.31.9 (2026-09-15)

Fixes `GATE_HOLD_EMITTED_AS_ERROR` (issue #358): by-design gate holds — the
entry gate pausing for a human on a complex ticket, manual mode, or an unmet
prerequisite — were emitted to Langfuse at `level=ERROR`, indistinguishable
from a genuine gate-stop fault (24x `"held: complex ticket"` observed at
ERROR in one epic window). Any error-rate or alerting view over the pipeline
counted deliberate pauses as failures.

Root cause: `ticket-auto-pipeline/lib/gate-check.sh` writes a by-design hold
using the same terminal `fail` pipeline-log status a genuine gate-stop
failure uses — the log's status vocabulary (`start`/`done`/`fail`/`skip`/
`waiting`, unchanged here) has no separate "held" status, by design. The
`held: ` message prefix (already relied on by `pipeline-finalize.sh`'s `held:
gate`/`held: human` outcome summaries) is the only distinguishing signal.
`lib/heartbeat.sh`'s `hb_gate` — named in the issue's own Handover Package —
turned out to be a red herring: it writes to a separate `*-heartbeat.log`
liveness artifact that `fleetd/otel.py`'s exporter never tails (only
`*-activity.log` and `*-pipeline.log`), so it has no bearing on Langfuse
severity.

- `fleetd/otel.py` — new `HELD_PREFIX`/`_is_held(msg)` helper recognizing the
  `held: ` convention. `OtlpEmitter.emit` (held phase span) and
  `OtlpEmitter.close_ticket` (held root outcome) both set the explicit,
  Langfuse-specific `langfuse.observation.level` attribute to `WARNING`
  instead of `ERROR` for a held span/outcome — the same additive-attribute
  pattern this module already uses for `langfuse.observation.type`/
  `langfuse.trace.tags`. The underlying OTel `StatusCode` is deliberately
  left **UNSET** for a held span/root (neither `ERROR`, a fault it isn't, nor
  `OK`, a pass it didn't have) — safe because nothing downstream in this repo
  reads OTel span status (D5, "downstream, never authoritative"). A genuine
  gate-stop failure, dead-letter, or abandoned outcome is unaffected and
  still sets `ERROR` at both layers. A hold stays fully visible in the trace
  either way — only its severity changes, never whether it's recorded.
- `fleet-controller/CLAUDE.md` — documents the WARNING-for-holds behavior
  alongside the existing span-model and root-span-closure sections.
- `fleetd/tests/test_otel.py` — new coverage: a held gate span/root gets
  `WARNING` + `StatusCode.UNSET`; a genuine gate-stop failure/root still gets
  `ERROR` + `StatusCode.ERROR`; a pure-stdlib `TestHeldConvention` class for
  `_is_held` (prefix match, not substring; empty/`None` safe).

## fleet-controller 0.31.8 (2026-09-15)

Fixes `LANGFUSE_ROOT_SPAN_UNCLOSED` (issue #360): root spans never close,
so trace duration reflects wall-clock until export rather than actual work
— WIL-70 348,135s (97h), WIL-71 334,777s (93h), WIL-73 281,595s (78h),
WIL-77 156,028s (43h).

`OtlpEmitter.close_ticket` (`fleetd/otel.py`) fires from `Exporter.poll_once`
whenever `TicketTranslator.outcome` becomes non-`None`. That already covers
every router-owned terminal path — `ticket-auto-pipeline/lib/
pipeline-finalize.sh` writes `META|outcome` on completion, gate-stop,
`held: human` and `held: gate` alike (issue #357, already on `main`; verified
current, not re-fixed here). Dead-lettering is the one terminal state that
skips the finalizer entirely: `fleet-reconcile.sh` writes
`META|dead-letter|warn|reason=...` from fleet-controller's own
reconciliation pass, *after* the worker process (and the router loop that
owns `pipeline-finalize.sh`) has already exited on restart-cap exhaustion —
so `TicketTranslator.outcome` stayed `None` forever for a dead-lettered
ticket, and its root span leaked indefinitely.

- `fleetd/otel.py` — `TicketTranslator._feed_meta` gains a `dead-letter`
  branch: `self.outcome = f'dead-letter: {msg}'`, gated on
  `self.outcome is None or str(self.outcome).startswith('held: ')`. A bare
  "already set" guard is not enough: `TailReader.offset` is in-memory only
  and resets to 0 on cold start, so a ticket's entire pipeline-log history —
  `held (gate) → resumed under a new run-id → genuinely dead-lettered` is a
  realistic sequence — can replay in one `poll_once()` batch, and `held:
  gate`/`held: human` arrive via this same `self.outcome` field. A bare
  `is None` guard would lock the stale held value in and silently drop the
  real, later dead-letter, closing the resumed run's root with a stale
  outcome *and* a stale (pre-resume) timestamp — an end_time predating its
  own start_time. `held:` is a pause, not a resolution, so a later
  dead-letter overrides it; a genuine `completed:`/`stopped:` outcome still
  is not (the "later resolution wins" rule `META|outcome` itself follows).
- `fleetd/otel.py` — new `OtlpEmitter.sweep_abandoned(now, max_age_secs)`,
  called every `Exporter.poll_once` cycle (not only at shutdown): force-closes
  any root span older than `FLEET_OTEL_SPAN_MAX_AGE_SECS` (new env var,
  default 24h) with `pipeline.outcome=abandoned` and ERROR status. A
  backstop for a terminal exit path this file has not learned about yet, or
  a `META|outcome`/`META|dead-letter` line that never made it to disk —
  named distinctly from every other outcome string so a cycle-time query can
  filter it out by name rather than discovering an implausible duration
  after the fact, which is exactly issue #360's blind spot. `OtlpEmitter._roots`
  now tracks each root's start timestamp (`ticket -> (root, ctx, run_id,
  start_ts)`) to support the age check.
- New tests in `fleetd/tests/test_otel.py`: a dead-lettered ticket closes its
  root span with a `dead-letter: ...` outcome through the real
  `Exporter`/`TicketTranslator` path; a dead-letter marker never overwrites
  an already-seen genuine outcome (`completed: STEP_6`); a dead-letter
  *does* override a stale `held: gate` outcome when the two arrive in one
  cold-start replay batch alongside an intervening run-id resume, closing
  with the real dead-letter outcome rather than the stale held one; a stale
  root span (real in-memory OTel SDK) is force-closed as `abandoned` past
  the threshold; a young root span is left untouched by the sweep.
- `fleet-controller/CLAUDE.md`'s OTel exporter section and configuration
  table updated for both the dead-letter branch and
  `FLEET_OTEL_SPAN_MAX_AGE_SECS`.

Bumps fleet-controller to 0.31.8.

## 0.50.10 (2026-09-15)

Fixes `FINALIZE_FALSE_SUCCESS_OUTCOME` (issue #357): sessions scored
`outcome="completed: STEP_6"` while simultaneously carrying a non-`none`
`failure_class` — 12 of 14 scored sessions in a WIL-75..82 Langfuse window
ended in a failure class, and one concrete run (WIL-82's EXEC human-hold)
scored `completed` alongside `failure_class="human_intervention"` even
though the hold was never released.

Root cause was `lib/pipeline-finalize.sh`'s own outcome-derivation order:
`EXIT_CODE==0` was checked *before* the gate-held and unreleased-human-hold
branches, so any call site that reaches the finalizer with a clean exit code
always won the `elif` chain regardless of what the log actually showed. This
made the `held: gate` branch **dead code on every single run** — the
STEP_2_5 gate-held call site has always called
`pipeline-finalize.sh ... 0 ...` (a hold is not a crash), so `outcome` was
unconditionally overwritten to `"completed: STEP_6"` the moment any ticket
hit the approval gate. The same short-circuit let a STEP_6 completion
reached after an unreleased human hold report `completed` too, since nothing
re-checked hold state once `EXIT_CODE` was 0.

- `lib/pipeline-finalize.sh` — new `_pf_has_unreleased_gate_hold`, the
  `held: gate` sibling of the existing `_pf_has_unreleased_human_hold`:
  true only when the log's latest `META|gate-held` marker has no later gate
  resolution (`GATE|gate|done|` or `GATE|reconcile|done|clean` — the same
  two markers `detect-resume.sh` already treats as "the hold is over").
  Both hold checks are now evaluated *before* `EXIT_CODE==0` in the outcome
  `elif` chain, so a currently-unreleased hold always wins over a clean exit
  code — the F07 staleness protection for the *generic* grep-anywhere
  branches (gate-stop, `VERIFY_EXHAUSTED`, `PR_FEEDBACK_EXHAUSTED`) is
  unchanged, since neither hold check is a bare presence grep.
- `lib/exit-path.sh`'s `derive_failure_class` gets the symmetric half of the
  fix: a new invariant, checked first, that a `completed:` outcome always
  classifies `none` regardless of what stale failure evidence sits earlier
  in the log — the same staleness class the existing `RETURN_INCOMPLETE`
  special case already guarded against for itself alone, now general. This
  is the "non-`none` `failure_class` cannot coexist with a `completed`
  outcome" invariant from the issue's Handover Package.
- New tests: `lib/tests/test-pipeline-finalize.sh` gains 5 cases covering
  the exact WIL-82 shape (unreleased human hold with `EXIT_CODE=0`), the
  STEP_2_5 dead-code shape (unreleased gate hold with `EXIT_CODE=0`), and
  that a genuinely resolved hold (either release marker) still lets a clean
  run score `completed`. `lib/tests/test-exit-path.sh` gains 3 cases for the
  new invariant, including one confirming `held: gate` itself still
  classifies `approval_gate` and is not swallowed by the new prefix check.

## 0.50.9 (2026-09-15)

Fixes `GITNEXUS_PREFLIGHT_BRANCH_UNVERIFIED` (issue #359): the documented
GitNexus pre-flight only checked that the MCP server was *reachable*
(`list_repos` succeeding), never that the indexed clone was actually
positioned to answer the question being asked. `list_repos`' own
`staleness.commitsBehind` is computed against whatever branch the indexed
clone currently has checked out — so reachability plus `commitsBehind == 0`
both read healthy even when the index sits on a branch wholly unrelated to
the PR/ticket branch in question, and `detect_changes --scope compare`
confidently diffs that unrelated branch instead. Recurred three times
against real runs (WIL-75: 135 unrelated symbols across files never touched
by the PR; WIL-77: 39 files returned against an 8-file PR; WIL-82: ~60 KB of
noise from an index still checked out on a sibling ticket's branch),
surfaced by a WIL-75..82-window `ticket-retro` deep scan.

- New `lib/gitnexus-preflight.sh`: `gitnexus_verify_branch <repo_dir>
  <indexed_commit> <expected_ref> [max_commits_behind]` does a pure git
  ancestor check — the indexed commit must be an ancestor of (or equal to)
  the branch actually being asked about, and within a bounded distance of it
  (`GITNEXUS_MAX_COMMITS_BEHIND`, default 20) — printing `ok <n>` /
  `wrong-branch` / `ahead <n>` / `stale <n>` / `unresolvable <reason>` (exit
  0 verified, 1 unverified, 2 usage/resolution error; 1 and 2 both mean
  "fall back"). `ahead <n>` is a same-lineage-wrong-direction case (a
  rebase/force-push moved `expected_ref` backward relative to what's
  indexed) — functionally identical to `wrong-branch` for the caller, but
  distinguished in the output so an operator grepping the heartbeat log for
  the real cause doesn't mistake a rebase for an unrelated-branch index.
  `gitnexus_check_result_subset <returned_files> <known_files>`
  sanity-checks a `detect_changes` result against the real diff's file list,
  catching a stale-but-ancestor index that still names files outside the
  actual change — the second half of the issue's Verification Checklist.
  Neither function makes an MCP call itself; callers pass in results they
  already fetched.
- `skills/ticket-pr-review/SKILL.md` Step 4.5 — the pre-flight now verifies
  the indexed commit against `origin/{headRefName}` before trusting
  `detect_changes`, and sanity-checks the returned file set against Step 4's
  own `git diff --name-only` before reporting findings from it. Either
  failure logs `gitnexus-health|fail|stale-or-wrong-branch` and falls
  through to the existing manual-verification path — GitNexus availability
  still never blocks the pipeline.
- `skills/ticket-implement/SKILL.md` Step 5's pre-push `detect_changes`
  safety check gets the same two-part verification against the worktree's
  own `HEAD`, before its result is allowed to add a scope warning to the
  handoff output.
- **`agents/ticket-pr-review-agent.md` and `agents/ticket-implement-agent.md`
  — added `mcp__gitnexus__list_repos` to both agents' `tools:` frontmatter
  allowlist.** Without this the fix above was dead code in the real
  pipeline: `dispatch-table.json` routes PR-REVIEW and IMPLEMENT to exactly
  these two named agent types, and per `CLAUDE.md`'s "Sub-agent isolation"
  section each agent's `tools:` list is an explicit per-tool grant with no
  wildcards — neither agent had `list_repos` despite both already having
  `detect_changes`, so the new pre-flight's reachability check would always
  report unreachable and both `gitnexus_verify_branch` and the
  `detect_changes` call it gates would never actually run. Caught in review
  before this branch was pushed.
- New `lib/tests/test-gitnexus-preflight.sh` (11 tests) against a real git
  fixture with a base branch, a PR branch two commits ahead, and a sibling
  branch diverging from the same base — covering exact-match, ancestor
  within/beyond threshold, wrong-branch rejection (the WIL-75/77/82
  scenario), the ahead-in-same-lineage case, unresolvable refs/paths, and
  both subset-check outcomes. New `lib/tests/test-gitnexus-agent-tools.sh`
  (5 tests) — a structural grep guard pinning both agents' `tools:` grants
  and both SKILL.md pre-flight call sites, verified to fail against the
  pre-fix agent frontmatter. Both wired into `make test-lib`.

## fleet-controller 0.31.7 (2026-09-15)

Second follow-up to 0.31.6/0.31.5 below (issue #361, round 2). That round's
fix keyed the span id on the bracket's own `|waiting|` timestamp, reasoning
that two brackets of the same `(run_id, phase, step)` are never open at
once, so their timestamps must differ. Review found that reasoning false:
`phase_bracket_open` (`ticket-auto-pipeline/lib/spawn-helper.sh`) stamps
with `date -u +%Y-%m-%dT%H:%M:%SZ` — second resolution, no sub-second
component — so a fast, deterministic failure (a precondition/gate check
before any agent spawn, or a bash/`gh`-driven PR-REVIEW step) immediately
followed by the next bracket's `|waiting|` line can land in the same UTC
second and produce the identical span id. The round-1 tests didn't catch
this because every fixture used timestamps minutes apart, never the same
second.

- `derive_span_id_hex`'s key drops `start_ts` entirely in favor of
  `occurrence` — a 0-indexed count of how many `(phase, step)` brackets have
  completed so far in this run, with no timestamp dependency at all.
  `TicketTranslator.feed` (`fleetd/otel.py`) counts it as it reads the log
  in sequence (`self._span_occurrence`) and stamps it onto each
  `DerivedSpan` at the moment the span is built, so replaying the same log
  always recomputes the same count — the same idempotency property the
  timestamp key was chasing, without the collision.
- `Supervisor.spawn_phase_worker`'s still-off-by-default TRACEPARENT
  derivation now passes `attempt - 1` (the dispatch table's own 1-based
  retry counter, already in scope; `0` when unknown) in occurrence's place,
  since it runs before any bracket exists to count against — a cheap,
  explicitly-approximate substitute rather than a constant, still gated
  behind `FLEET_TRACE_PROPAGATE_ENABLE` and still "not yet settled" per
  `fleet-controller/CLAUDE.md`.
- New test in `fleetd/tests/test_otel.py`,
  `test_same_second_retries_do_not_collide` — the test that should have
  existed in the previous round and didn't: three VERIFY brackets (two fast
  fails plus the pass) sharing one byte-identical timestamp, through the
  real `Exporter`/`TicketTranslator` path and a real in-memory OTel SDK,
  asserting three distinct span ids. Other derivation tests (pure-function
  and SDK-backed) updated from timestamp to occurrence fixtures.
  `test_supervisor.py`'s TRACEPARENT test updated for the `attempt - 1`
  substitution.

Bumps fleet-controller to 0.31.7.

## fleet-controller 0.31.6 (2026-09-15)

Follow-up to 0.31.5 below: review of that fix confirmed the trace-level
derivation was solid but found a real span-level bug it introduced no new
risk of but also didn't fix — `derive_span_id_hex(run_id, phase,
generation)` omitted `step` entirely, and `generation` (as the pipeline log
actually records it) is stamped once at a run's *first* spawn by
`run-identity.sh` and never updated on later preamble calls within that run
(`ticket-preamble.sh` documents this as a deliberate no-op) — fleetd's own
in-memory generation counter genuinely increments per spawn, but that value
is never written back to the log. Reproduced directly: two different VERIFY
retry attempts, and two different PR-REVIEW steps (`checkout-pr` vs.
`pr-review`), within one run both hashed to the identical span id — the
router's own retry/PR-review mainline, not an edge case, reintroducing
#361's own "can't see whether there was a retry storm" problem one level
down (Langfuse would show one span, not three, for three VERIFY attempts).

- `derive_span_id_hex`'s key is now `(run_id, phase, step, start_ts)` —
  `step` fixes the PR-REVIEW-style collision; `start_ts` (the bracket's own
  `|waiting|` timestamp, always distinct between two brackets of the same
  `(run_id, phase, step)` by the log's own bracket-uniqueness rule) fixes
  the retry-within-one-step collision, without plumbing anything new through
  the preamble/spawn chain — a `DerivedSpan` already carries both `step` and
  `start`. `OtlpEmitter.emit()`'s signature simplified to `(span, run_id)`
  accordingly — `generation` is no longer an input to id derivation.
- `Supervisor.spawn_phase_worker`'s `TRACEPARENT` derivation (still gated
  behind `FLEET_TRACE_PROPAGATE_ENABLE`, still off by default) now also
  passes `step`, but passes `start_ts=None` — it runs before the worker it
  is spawning has written that phase's `|waiting|` line, so it has no real
  `start_ts` yet. Its trace id still matches the exporter's exactly (both
  depend only on `run_id`); its span id is now a deliberately approximate
  value the exporter's own, later derivation will not reproduce — an
  existing "not yet settled" limitation of this still-experimental,
  never-load-bearing feature, made explicit rather than papered over.
- New tests in `fleetd/tests/test_otel.py`: pure-function coverage for
  distinct steps and distinct start timestamps not sharing a span id, two
  SDK-backed regression tests for the same at the `OtlpEmitter` layer, and
  `test_three_verify_retries_of_one_run_produce_three_distinct_phase_spans`
  — an end-to-end reproduction of the router's actual VERIFY retry loop
  through `Exporter.poll_once()` and a real (in-memory) OTel SDK, asserting
  three distinct span ids sharing one trace id. `fleetd/tests/test_supervisor.py`'s
  `test_traceparent_is_exported_when_propagation_is_enabled` updated for the
  new derivation signature and its `start_ts=None` spawn-time behavior.

## fleet-controller 0.31.5 (2026-09-15)

Fixes `LANGFUSE_TRACE_REPLAY_INFLATION` (issue #361): the same pipeline run
was appearing in Langfuse as many distinct root traces — one ticket (WIL-77)
surfaced as 18 of them, ~109 root traces across 12 tickets — because
`fleetd/otel.py`'s `OtlpEmitter` only derived a deterministic trace/span id
from `run_id` when `FLEET_TRACE_PROPAGATE_ENABLE` was on (off by default,
still pending live verification). With it off, every fresh `OtlpEmitter` —
one is created per exporter process, and `TailReader`'s tail offset and the
`_roots` root-span cache are both in-memory only — re-tailing a pipeline log
from byte zero after a fleetd/exporter restart or a resumed run got the
SDK's plain random `IdGenerator` for its root span, fanning one run out into
a new trace on every export pass. Identical events then duplicated across
however many traces that run had accumulated, multiplying every error count,
cost, and latency figure the evidence layer reported.

- `OtlpEmitter._root_context`/`emit` (`fleetd/otel.py`) now always derive
  the root trace id from `run_id` and the phase span id from `(run_id,
  phase, generation)` whenever `run_id` is known — unconditionally, not
  gated behind `FLEET_TRACE_PROPAGATE_ENABLE`. That flag now governs only a
  separate, still-off-by-default concern: whether the same derived pair is
  *also* exported into the spawned worker's environment as `TRACEPARENT` so
  the worker's own runtime telemetry nests under it. The exporter's own
  idempotency does not depend on that coordination — a replayed export
  updates the existing trace instead of opening a new root.
- `emit()`'s signature simplified from `(span, run_id, propagate,
  span_id_hex)` to `(span, run_id, generation)` — the caller no longer needs
  to thread a `META|trace-context`-sourced span id through, since
  `derive_span_id_hex` is a pure function of already-known inputs and always
  reproduces the identical value.
- New/updated tests in `fleetd/tests/test_otel.py`: root and phase span ids
  are asserted deterministic whenever `run_id` is known (not just when
  propagation is on), a no-`run_id` case still falls back to random ids, and
  a new `test_replaying_the_same_run_from_a_fresh_emitter_reuses_the_same_ids`
  exercises the exact restart scenario — two independent `OtlpEmitter`
  instances (standing in for two exporter process lifetimes) emitting the
  same `(run_id, phase, generation)` produce byte-identical trace and span
  ids.
- `fleet-controller/CLAUDE.md`'s "Trace-context propagation" section and the
  `FLEET_TRACE_PROPAGATE_ENABLE` config table row now describe the two
  concerns separately.

Existing duplicate traces from before this fix are not retroactively merged
— that needs an operator-side Langfuse cleanup or documented cutover, out of
scope for this change.

## 0.50.8 (2026-09-15)

Fixes `LINEAR_GET_ISSUE_NULL_CONTINUES` (issue #362): `get_issue` failures
were silently absorbed at several gate and label call sites instead of
halting the phase, so gate decisions and label computations were made
against a fabricated `null`/placeholder payload rather than real ticket
state. Five occurrences across GATE, VERIFY, IMPLEMENT, and MAINTENANCE
surfaced this via a WIL-78-window retro scan of `logs/WIL-*-tool-errors.log`
(2026-09-04 to 2026-09-12) — `get_issue: command not found`, `jq: parse
error: Invalid numeric literal`, `jq: error: Cannot iterate over null
(null)`, and `jq: error: null (null) has no keys`, all exiting 5 while the
pipeline proceeded anyway.

Two root causes, both fixed:
- `lib/linear-api.sh`'s `get_issue()` printed a literal `"null"` to stdout
  on a malformed/missing `.data.issue` in addition to returning non-zero —
  a caller capturing only stdout (or falling back with `|| echo 'null'`)
  got JSON-shaped data indistinguishable from a real empty response. It now
  prints nothing and only signals failure via exit status.
- No shared validator existed, so five call sites (`lib/gate-check.sh`'s
  five `get_issue` sites across `_gate_entry` and `_gate_reapprove`,
  `lib/outcome-label-check.sh`, and `skills/ticket-detect-resume/detect-resume.sh`'s
  GATE_HELD resume check) used `$(get_issue ... 2>/dev/null || echo 'null')`
  — a pattern that defeats `set -e` and lets `jq`'s `?`/`//` null-safe
  operators silently treat a **failed fetch** the same as **an issue with
  zero labels**, two states the fix keeps distinguishable everywhere.

- New `require_issue_payload()` in `lib/linear-api.sh` — validates a
  `get_issue()` response has a non-null `.id`/`.identifier` and a
  `.labels.nodes` array before any gate or label logic touches it. Zero
  labels remains a valid, distinguishable pass; an unreadable payload does
  not.
- `lib/gate-check.sh` — new `_gate_fetch_issue()` wraps every
  `get_issue`+`require_issue_payload` call; a failure now writes
  `META\|gate-stop\|fail\|LINEAR_FETCH_FAILED` and gate-stops (exit 2) at
  all five sites, instead of silently defaulting to "not approved"/"not
  planned". Most notably, `_gate_reapprove` no longer reports a fetch
  failure as `APPROVAL_REVOKED` — collapsing the two meant a transient
  Linear API problem during re-approval could be misreported to a human as
  their approval having been rejected.
- `lib/outcome-label-check.sh` — a fetch failure now fails closed (exit 1,
  no `flow.sh` call) instead of assuming "no outcome label yet" and
  applying one blind.
- `skills/ticket-detect-resume/detect-resume.sh` — the `GATE_HELD` resume
  check now distinguishes "fetch failed" from "checked, not approved" in
  the pipeline log (`META\|gate-warn\|fail\|LINEAR_FETCH_FAILED`), even
  though both currently resolve to the same safe `GATE_STILL_HELD` step.
- `lib/skill-preamble.md` / `lib/skill-preamble-auto.md` — the documented
  "get_issue failure pattern" agents copy into ad-hoc bash (referenced by
  `ticket-implement`, `ticket-verify`, `ticket-pr-review`, etc.) now
  validates with `require_issue_payload` and states a hard-stop contract.
  The `--from-auto` variant's old pattern checked `.data.issue` on
  `get_issue`'s already-unwrapped output — a check that always failed,
  even on a successful fetch — and is fixed as part of the same edit.
- 20 new/updated tests: `lib/tests/test-linear-api.sh` (9, covering
  `get_issue`'s hardened failure mode and `require_issue_payload`
  directly), `lib/tests/test-gate-check.sh` (4, including the
  `APPROVAL_REVOKED`-vs-`LINEAR_FETCH_FAILED` regression guard),
  `lib/tests/test-outcome-label-check.sh` (2), `lib/tests/test-detect-resume.sh`
  (1). `test-gate-check.sh`'s mock default `get_issue` return value also
  moved from the sentinel `"null"` to a realistic empty-labels object, since
  the sentinel would now legitimately gate-stop nearly every existing
  entry-mode test at Check 2.7.

## 0.50.7 (2026-09-15)

Fixes `OPENSPEC_ARTIFACTS_UNTRACKED` (issue #363): openspec change dirs — the
plan of record (proposal, design.md, tasks.md, spec deltas) for complex
tickets — were never persisted by the pipeline. Verified 2026-09-14 across
the VS-2 epic: 6 of 8 tickets' change dirs were either gone from disk
entirely (WIL-75/76) or untracked (WIL-77/79/80/82) in the tickets repo,
because a blanket `openspec/` `.gitignore` rule (predating this requirement)
silently swallowed everything `git add` would otherwise have picked up.
Durability was assumed, never enforced.

- New `lib/openspec-tracking-check.sh` — deterministic durability guard,
  scoped to the tickets repo only (never a code repo). `commit <change-dir>
  <TICKET-ID>` force-adds (`git add -f`) and commits a change dir past any
  such ignore rule, idempotently (`git diff --cached --quiet` no-op check on
  rerun); refuses (exit 2) any `<change-dir>` not under `openspec/changes/`.
  `assert <TICKET-ID> [--expect] [--root <path>]` classifies a ticket's
  change dir as `tracked\|partial\|untracked\|gitignored\|missing\|not-applicable`
  — `partial` also covers a *tracked* file carrying an uncommitted
  modification (checked via `git diff --quiet`/`git diff --cached --quiet`,
  not just the `??`/`!!` prefixes `git status` reports, which a modified-but-
  tracked file never matches — `tracked` must never silently pass a stale
  working tree). `--root` resolves against an explicit path instead of
  ambient CWD. `audit [--root <path>]` sweeps every `openspec/changes/*/`
  dir under a tickets repo and reports `OPENSPEC_TRACK\|...` +
  `OPENSPEC_TRACK_SUMMARY` lines — the one-off detector for artifacts that
  went untracked before this fix shipped. 25 unit tests
  (`lib/tests/test-openspec-tracking-check.sh`).
- `skills/ticket-appraise-exec/SKILL.md` Step 3.4 — on a coherence match for
  a complex ticket, force-commits the change dir into the tickets repo
  immediately. A commit failure is logged as `META\|gate-warn`, never a
  gate-stop — the artifact still exists on disk either way.
- `skills/ticket-implement/SKILL.md` captures `$IMPLEMENT_TICKETS_ROOT="$(pwd)"`
  as the session's first action (before Step 4's worktree `cd`, which
  nothing downstream reverses) and new Step 5.5 — close-out backstop: reruns
  the tracking check (`assert ... --root "$IMPLEMENT_TICKETS_ROOT"`, never
  trusting ambient CWD) before the phase result is emitted, so a resumed
  appraise-exec run that skipped Step 3.4, or a commit reverted between exec
  and implement, still gets caught. Warns loudly (`notes.md`, the final
  report, `META\|gate-warn|OPENSPEC_ARTIFACT_UNTRACKED`) — never gate-stops;
  losing design rationale is a durability problem, not a correctness one.

## 0.50.6 (2026-09-15)

Also moves `fleet-controller` to 0.31.4. Fixes `ORPHANED_WORKER_MAX_RESTARTS`
(issue #364): after #332's fix, four tickets in the VS-2 epic
(WIL-77/78/79/80) still dead-lettered from orphaned pinger/watchdog loops —
`WIL-77-heartbeat.log` grew to 378KB (~5,835 `heartbeat|watchdog` lines)
against 6-32KB for every other ticket in the epic. Root cause: the pinger
(`hb_pinger_start`, `sleep 90` default) never had the `FLEET_WORKER_PID`
liveness guard `spawn_watchdog_start` already carries — a leaked orphan
found in prior investigation was a `sleep 90` process, not `sleep 60`,
pointing at the pinger specifically. `spawn_sweep_orphans` also only ran
reactively, from `spawn_agent_post`, which a run that crashes again before
completing its own bracket never reaches — orphans from consecutive crashed
attempts piled up unreaped across restarts, and every restart (orphan-driven
or genuine) consumed the same `FLEET_MAX_RESTARTS` budget identically.

- `lib/heartbeat.sh` — `hb_pinger_start` now binds its lifetime to
  `FLEET_WORKER_PID`/`FLEET_WORKER_START_TICKS` (kill -0 liveness check +
  `/proc` start-ticks PID-reuse guard + stop-file-directory-gone check),
  mirroring `spawn_watchdog_start` exactly. An orphaned pinger now exits
  within one `sleep_secs` interval of its parent worker dying instead of
  running up to `max_iter * sleep_secs` (2h at the defaults) blind to
  whether the worker is still alive.
- `lib/spawn-helper.sh` — `spawn_sweep_orphans` now also runs proactively
  from `spawn_agent_pre`, before a fresh bracket starts its own pinger and
  watchdog, in addition to the existing `spawn_agent_post` call — a bracket
  now reaps whatever a prior crashed attempt left behind before it starts
  new helpers, not only after it completes its own. It also accepts an
  optional `log_file` argument and, when given, appends a
  `META|orphan-reaped|warn|type=<pinger|watchdog> pid=<pid>` line to the
  ticket's own pipeline log — durable, greppable evidence of a reap instead
  of only an incidentally-captured stderr line.
- `fleet-controller/lib/fleet-intervene.sh` — `_count_restarts` now excludes
  a `META|fleet-restart` marker from the cap when its window (from the
  marker to the next one, or EOF) shows a `META|orphan-reaped` line, no
  phase terminal (`|done|`/`|fail|`), and the wall-clock time from this
  marker to the next one (or now) is under `FLEET_ORPHAN_RESTART_GRACE_SECS`
  (default 60s). The exemption was first cut against "no bracket-open in the
  window" — but `phase_bracket_open`'s `|waiting|` line is always written
  immediately before `spawn_sweep_orphans`' own `orphan-reaped` line in
  `spawn_agent_pre` (one right after the other), so that shape can never
  occur in a real log and the first cut never exempted anything. A
  live-code review before this shipped caught it: a real leaked pinger,
  seeded and reaped through the actual `spawn_agent_pre`, still counted
  against the cap. The corrected predicate reaches for the one signal the
  pipeline log can't fake either way — elapsed wall-clock time to the next
  restart or now — since a genuine hang writes nothing else to the pipeline
  log while it hangs (heartbeats go to the separate heartbeat log) and
  always runs for the many minutes `FLEET_STALL_WARN_SECS`/
  `FLEET_STALL_RESTART_SECS` require before fleet intervenes, dwarfing the
  grace period; a restart that reaches a real terminal always counts
  regardless of timing.
- New/extended tests: `lib/tests/test-heartbeat.sh` (2 new cases mirroring
  the watchdog's own `FLEET_WORKER_PID` honesty tests —
  `test_pinger_exits_when_worker_pid_dies`,
  `test_pinger_exits_at_iteration_cap_when_pid_unset`),
  `ticket-auto-pipeline/lib/tests/test-spawn-helper.sh` (3 new cases —
  `spawn_sweep_orphans` kills a live ledgered process and logs it, the
  PID-reuse guard still protects a recycled pid, and `spawn_agent_pre`
  calls the sweep before starting a new pinger), and
  `fleet-controller/lib/tests/test-fleet-intervene.sh` (11 new cases for the
  `_count_restarts` orphan exemption — 8 driven through the real
  `spawn_agent_pre`/`spawn_agent_post` rather than hand-written log lines,
  the mistake that let the first cut ship unnoticed, covering the mixed
  orphan-then-genuine-restart case, the pre-#364 no-orphan-evidence case
  staying unaffected, the grace-period boundary with a real elapsed delay,
  a genuinely hung phase still reaching the cap after 8 restarts, and 4
  orphan-only restarts interleaved with 4 genuine ones counting only the 4;
  plus 3 hand-crafted-log cases for fleetd's own `META|worker-exit` line,
  which the bash-only spawn helpers can't produce — confirming that
  bookkeeping line from both the natural-reap and fleet-kill paths is
  correctly excluded from the terminal check via the shared
  `_HARMLESS_TRAILING_META_STEPS` allowlist, while a real phase terminal in
  the same window still counts).

## 0.50.5 (2026-09-14)

Fixes `RETRO_CURSOR_METRIC_SKEW` (issue #367): `retro.sh`'s `complexity_accuracy` was computed
over whatever the mtime cursor happened to leave un-skipped, not the full window population.
A `/ticket-retro` run on 2026-09-14 reported `complexity_accuracy: 1.000` from 2 predictions
(one with no recorded outcome) because the cursor had skipped 12 of 14 logs as "unchanged" —
Langfuse's independent measure over the same body of work reported a true accuracy of `0.50`
(6 accurate, 6 overestimated, 0 underestimated). The cursor exists to stop *re-reporting
failures* already surfaced in a prior retro run; it should never have also scoped the metrics
population.

- `skills/ticket-retro/retro.sh`: the per-log loop now separates cursor-gated failure-histogram
  scanning from cursor-independent complexity-metrics pairing. A cursor-skipped log still
  contributes its declared/actual complexity pair; only the failure scan (and, transitively,
  heartbeat dedup) stays gated on the cursor, exactly as before. `complexity_accuracy` is now
  `null` (suppressed) whenever the sample size (`complexity_accuracy_n`, always emitted
  alongside it) falls below `complexity_accuracy_min_n` (default 3, override via
  `COMPLEXITY_ACCURACY_MIN_N`) — a 1/1 ratio no longer reads as a misleadingly confident
  `1.000`. Two new fields, `complexity_over_count` and `complexity_under_count`, break out
  estimation error by direction — the issue's secondary finding was that the error was
  one-directional (6 overestimates, 0 underestimates), which the aggregate ratio alone hides.
- `skills/ticket-retro/SKILL.md`: documents the five new/changed `retro.sh` JSON fields and
  updates the Complexity Prediction Accuracy report section, the Linear summary comment, and
  the final completion report to show `n` and the over/under breakdown alongside the accuracy
  figure, and to render a suppression note instead of a ratio when `n` is below the floor.
- `lib/tests/test-retro-complexity-accuracy-scope.sh`: five new tests — accuracy computed over
  the full population across a cursor-warm second run (the exact repro shape from the issue),
  over/under directionality reported correctly, failure-histogram dedup is unaffected by the
  scope fix, small-`n` suppression, and the floor is overridable via env var.

## 0.50.4 (2026-09-14)

Fixes `PR_REVIEW_CHECKS_JSON_SCHEMA` (issue #365): `ticket-pr-review` Step 6b's pre-merge CI
gate ran `gh pr checks {number} --repo {owner}/{repo} --json name,status,conclusion`. On gh
2.100.0 this exits non-zero with `Unknown JSON field: "status"` — the valid fields are
`bucket, completedAt, description, event, link, name, startedAt, state, workflow`, and `gh`
has no `status` or `conclusion` field at all. The step also had no error branch for the
command itself failing, so a broken checks lookup silently fell through to "no blocking
checks found" — the last safety gate before merging to a shared branch produced nothing to
evaluate and let the merge through.

- `skills/ticket-pr-review/SKILL.md`: Step 6b now requests `--json name,state,bucket`. An
  explicit guard treats a non-zero exit or unparseable JSON as a hard block, never as a pass.
  The gate evaluates every check's `bucket` — `gh`'s own stable rollup of `state`
  (`pass`/`fail`/`pending`/`skipping`/`cancel` per `gh pr checks --help`) — blocking on
  `fail`, `cancel`, and `pending` (still running), while a legitimately empty checks array
  (no configured checks) is not treated as a failure.
- **Review follow-up:** the first pass treated *every* non-zero `gh pr checks` exit as a hard
  block, but `gh` never actually emits `[]` for a checkless PR — it exits non-zero with the
  plain-text stderr `no checks reported on the '<branch>' branch` (`populateStatusChecks` in
  gh's own source returns before any JSON is written), so that blanket guard would have
  merge-blocked a legitimately checkless PR forever, exactly the case the issue's own
  Verification Checklist required excluded. Added a case-insensitive `no checks reported`
  match ahead of the generic hard-block branch to route that specific exit to the existing
  "proceed, nothing to block on" path; every other non-zero exit or unparseable-JSON case
  still hard-blocks.
- `lib/tests/test-pipeline-phases.sh`: adds nine tests — five structural (the checks call
  requests the real field names, no stale `status,conclusion` request remains, the
  command-failure guard is present, the bucket evaluation covers fail/cancel/pending plus the
  empty-array tolerance, and the failing-checks report table reflects the new State/Bucket
  columns) and four functional (extract the actual `_checks_none` detection snippet from
  SKILL.md and `eval` it against simulated `gh` stderr — a checkless-PR message proceeds, an
  unrelated failure still blocks, the snippet is present at all, and it runs before the
  generic hard-block branch).

## 0.50.3 (2026-09-14)

Fixes `PR_REVIEW_REPO_UNSCOPED` (issue #366): `ticket-pr-review` Step 3's PR lookup ran a
bare `gh pr list --search "{TICKET-ID} in:head"` with no `--repo`. `gh` falls back to
cwd-based repo resolution, and the shared preamble guard forces cwd to the `tickets`
workspace — itself a git repo with no code PRs — so the search returned `[]` for every
ticket that had a real, open PR in the actual code repo. Step 3's failure branch then told
the user to open a PR that already existed.

- `skills/ticket-pr-review/SKILL.md`: Step 3 now resolves the code repo *before* searching
  — the same worktree-path lookup Step 4 already performs (each step is a fresh shell, so
  neither can inherit the other's variables), falling back to the `Worktree:` field of
  notes.md's `pre-implementation checkpoint` entry when the worktree itself has been GC'd.
  `owner/repo` is derived from that worktree's git remote and passed explicitly via
  `gh pr list --repo "$GH_REPO"`. An unresolvable repo (no worktree, no checkpoint) now
  stops with a clear message instead of silently falling through to the wrong repo.
- `lib/tests/test-pipeline-phases.sh`: adds four structural tests — the PR search carries
  `--repo`, no bare unscoped `gh pr list` remains, repo resolution runs before the search,
  and the unresolvable-repo case still stops cleanly.

## 0.50.2 (2026-09-14)

Fixes `VERDICT_FAIL_NOT_ENFORCED` (issue #368): a terminal `FAIL` verifier-result did not
block a ticket from reaching `Done`. Two tickets in the VS-2 epic (WIL-79, WIL-81) recorded a
trailing FAIL verifier-result and still reached `Done` and merged to `develop` — nothing in
`flow.sh` ever read the verdict back before mutating state.

- `lib/verifier-result.sh`: adds `verifier_latest_verdict <log_file>`, a reader that scans a
  pipeline log's `META|verifier-result` entries and reports the most recently written verdict
  for every `(verifier, phase)` pair. A later `PASS`/`WARN` for the same pair supersedes an
  earlier `FAIL`/`BLOCK`; absence of any verifier-result is not treated as failure.
- `skills/ticket-flow/flow.sh`: new verdict gate, applied to any trigger declaring
  `"verdict_gate": true` in `state-machine.json`. Refuses the trigger (exit 11) when the latest
  verdict for any `(verifier, phase)` pair is `FAIL`/`BLOCK`, unless `--override <reason>` is
  passed — the reason is logged as `META|verdict-override` alongside which pairs it superseded.
- `skills/ticket-flow/state-machine.json`: declares `"verdict_gate": true` on
  `pr-review-pass-done`, `pr-review-pass-uat`, and `uat-pass` — the three triggers that can land
  a ticket in `Done` or `UAT`.

## 0.50.1 (2026-09-11) — also fleet-controller 0.31.3

Four fixes from the WIL-78 run's post-pipeline retro and its follow-on hardening:

- `fleet-controller`: `fleet_notify_gate_stop` was wired into fleetd's per-step dispatch
  path but never into `fleet_reconcile_orphans`'s `gate-stopped|gate-held` branch — the
  path that actually handles a ticket spawned as a whole `ticket-auto --auto` process
  that self-terminates with a gate-stop already in its own pipeline log. Every gate-stop
  reached this way (WIL-70, WIL-71, WIL-73, WIL-77, WIL-78) never notified anyone.
- `ticket-auto-pipeline`: `check_planned_body` required "Test User" universally and
  "Navigation Path" for every feature/improvement ticket, with no awareness of whether
  the ticket has a UI at all — unlike `gate-check.sh`'s mode-aware verify-plan check,
  which already skips these for no-UI tickets. A pure backend ticket (WIL-78) hit an
  unresolvable `PLANNED_BODY_INCOMPLETE` gate-stop with no edit that could satisfy it.
- `ticket-auto-pipeline`: six defects surfaced by WIL-78's own retro, all confirmed by
  direct log/repro evidence — including `gate-check.sh` calling `hb_gate` with a status
  not in `_HB_STATUSES` (aborting `check_gate()` under `set -e` before its own
  `return 0`, silently turning a genuine complex+auto+approved GATE PASS into an
  apparent hold) and `planned-ticket-body-check.sh` joining multiple missing sections
  with a bare space, rendering 3 missing sections as one unreadable run-on string.
- `fleet-controller`: `held: gate` (every complex ticket waiting on the `approved`
  label) had no Slack notify path — only genuine gate-stops and agent-raised
  `held: human` holds reached Slack, leaving the single most common "needs a human"
  state also the least visible one. Adds `fleet_notify_gate_held`, wired into
  `fleet-reconcile.sh`'s existing reap-time branch, distinguishing `held:gate` from
  `held:human` so the latter isn't double-notified by the human-hold-intake pass.

Also closes a version-tracking drift: `fleet-controller/.claude-plugin/plugin.json` had
advanced to 0.31.2 while `.claude-plugin/marketplace.json` and root `README.md` were
still one full minor version behind at 0.30.1 (introduced in #352, which bumped only
`plugin.json`). All three now agree.

## 0.50.0 (2026-09-11) — also ticket-planner 0.9.0

Adds the ADR governance gate (adr-governance-gate): a reusable architectural-governance
primitive any pipeline phase — and ticket-planner's Architecture phase — can invoke on a
potential architectural decision, so "an architectural decision requires human
ratification" is enforced rather than a convention.

New `adr-gate` skill classifies a reported decision candidate into one of five closed
verdicts (`NOT_ARCHITECTURAL`/`GOVERNED`/`CREATED_PROPOSED`/`CONFLICT`/
`SUPERSEDE_REQUIRED`) against a durable ADR store under `{WIKI_ROOT}/decisions/`
(`lib/adr-store.sh`, gap-tolerant numbering, per-source idempotency, `flock`-guarded
writes) validated by `lib/adr-check.sh` (schema, status transitions, supersession
reciprocity, Accepted-ADR immutability via git history, a hedging-modal ban on
`## Decision`). `lib/wiki-bootstrap.sh` scaffolds `index.md`/`decisions/index.md`/
`glossary.md` on first use and implements the glossary term-drift check;
`lib/wiki-verify.sh` runs whole-store structural verification (registry completeness,
link integrity, supersession reciprocity, glossary rot) as the final step of
`wiki-maintenance`. `lib/adr-gate-parse.sh` parses the gate's `=== ADR_GATE_RESULT ===`
block the same way `human-hold-parse.sh` parses a hold — tolerant at transport, strict
at contract — and writes `META|adr-gate` on every invocation, so park rate is
measurable from the first run.

Wired into all 5 pipeline call sites (`ticket-appraise`, `ticket-appraise-exec`,
`ticket-implement`, `ticket-pr-review`, `ticket-verify` — the last one explicitly
*before* `verify_lock_acquire`, so a parked verify never holds the global single-flight
lock) via the shared preamble's new § 8, plus `wiki-maintenance` (Decisions-section
findings now route through the gate instead of writing flow-file prose) and
ticket-planner's Architecture phase (a blocking verdict halts the dispatch loop the way
a blocking Crosscheck finding already does). New `needs-adr` label (add on
`CREATED_PROPOSED`/`SUPERSEDE_REQUIRED`/`CONFLICT`, clear once the governing ADR is
accepted) and `ADR_CONFLICT` gate-stop code (17th).

Fixed during Group 10 verification: `adr-check.sh`'s transition-validity check compared
the working tree against the commit *before* the last one (`git log --skip=1`) instead
of the last commit itself, so a legitimate `accepted → superseded` supersession was
misreported as an invalid `proposed → superseded` transition. Corrected to compare
against the tip commit, matching how `wiki-maintenance` actually invokes it (pre-stage,
against a dirty working tree). Added regression tests for both this and the
previously-untested Accepted-ADR-immutability check.

## 0.49.5 (2026-09-10)

Fixes #353: `detect-resume.sh`'s zombie-detection handler's `GATE` case arm unconditionally
set `RESUME_STEP="STEP_3"`, but `dispatch-table.json` shows two distinct steps share
`PHASE=GATE` — `STEP_2_5`/`STEP_3` (`gate-check.sh`, run synchronously inline by the router:
it writes `GATE|gate|start` then `done`/`fail` in the same invocation and never a `|waiting|`
bracket, so it structurally cannot zombie) and `STEP_3_5` (the isolated `ticket-gate-reconcile`
agent, spawned via `spawn_agent_pre` with `STEP=reconcile`, which does write
`GATE|reconcile|waiting|...` and can genuinely zombie mid-run). Routing every GATE zombie to
`STEP_3` silently skipped the actual stuck reconciliation and re-ran `gate-check.sh`'s entry
checks instead — the same defect class fixed for PR-REVIEW in #347/#350. `detect-resume.sh`'s
`GATE` case now branches on `_z_step` the same way `MAINTENANCE`'s already does: `reconcile`
resumes at `STEP_3_5`, anything else falls back to `STEP_3` (kept as a defensive default —
confirmed unreachable today since `gate-check.sh` never writes a `waiting` bracket for
`step=gate`). Two regression tests added in `lib/tests/test-detect-resume.sh`:
`test_gate_reconcile_zombie_resumes_at_step_3_5` and
`test_gate_non_reconcile_zombie_falls_back_to_step_3` (the latter synthesizes a
`GATE|gate|waiting|` line that production code never actually emits, to lock in the fallback
branch itself).

## 0.49.4 (2026-09-10) — also fleet-controller 0.31.2

Fixes #348: the VERIFY agent's Playwright tool allowlist (`agents/ticket-verify-agent.md`
`tools:` frontmatter), `ticket-flow/dispatch-table.json`'s VERIFY preflight check, and the
matching doc references in `ticket-verify/SKILL.md` and `ticket-auto/SKILL.md` all
assumed Playwright is registered as a plugin-scoped MCP server
(`mcp__plugin_playwright_playwright__*`). Every documented installation path for this
plugin — both root `README.md` and `ticket-auto-pipeline/README.md`'s `~/.claude.json`
MCP-server setup snippet — registers Playwright as a bare top-level stdio server instead,
which Claude Code resolves as `mcp__playwright__*`. `plugin.json` declares no
`mcpServers` block of its own, so there is no supported deployment shape where the old
plugin-scoped prefix is correct. Root-caused on WIL-77: the VERIFY agent had zero working
Playwright tools for the entire run and silently fell back to re-running pytest. Renamed
every reference to `mcp__playwright__*` and reconciled `lib/tests/test-tool-error-capture.sh`'s
stale fixture names to match `lib/tests/test-agent-activity.sh`'s already-correct
convention (verified the classification logic in `hooks/tool-error-capture.sh` matches on
a `*playwright*` glob, so both fixture spellings passed — the rename fixes fixture realism,
not a code correctness gap). The related `detect-resume.sh` WARN-verdict resume-path gap
noted in the issue is intentionally left unfixed as a separate follow-up.

An initial repo-wide grep for this defect missed a second instance of the same root
cause in a different plugin: `fleet-controller/fleetd/phase_dispatch.py`'s
`_claim_predicates` built a VERIFY `tool_name_prefixes` predicate of
`['mcp__plugin_playwright_']`, used by `observer.py`'s `_tool_matches_claim_predicate`
(a `str.startswith` prefix check, not a substring match) to recognize Playwright
browser-tool calls as VERIFY test-class evidence for CLAIM_CONTRADICTION detection. Against
the real `mcp__playwright__*` tool names this prefix never matches, so the predicate
silently never fires — same defect, same fix. Currently dormant (phase-level dispatch is
not the default invocation mode yet, per `fleet-controller/CLAUDE.md`), fixed anyway since
it shares the root cause and is in scope. `observer.py`'s separate `rule_degraded_session`
MCP-server-status check was inspected too and needs no change — it already matches on a
lowercased `'playwright'` substring in the server name, not a prefix, so it isn't sensitive
to this naming difference.

## 0.49.3 (2026-09-10)

Fixes #346: `agents/ticket-verify-agent.md` — the system prompt for the spawned VERIFY
agent — said, verbatim, "You MUST NOT modify code or Linear issue state." But
`skills/ticket-verify/SKILL.md` Step 6 explicitly mandates that on a local PASS
(`--env local`), the agent must open the PR via `gh pr create` and fire
`/ticket-flow {TICKET-ID} implement-complete`. The blanket guardrail had no carve-out for
this one documented state change, so the agent — correctly following its own prompt —
skipped it, self-reported the gap, and left the ticket stuck at `Ready` with a pushed
branch and no PR; PR-REVIEW then gate-stopped downstream with `pr-review-blocked` (no open
PR found). Root-caused on WIL-77 (manual recovery required to open the PR and fire
`implement-complete`). Fixed by narrowing the guardrail to "MUST NOT modify source code"
and adding an explicit, scoped exception naming Step 6's PR-open + implement-complete
action as the only permitted state change. `ticket-auto-pipeline/agents/ticket-verify-agent.md`.

## 0.49.2 (2026-09-10)

Fixes #347: `detect-resume.sh`'s zombie-detection handler carries a phase→resume-step
fallback map, used when a phase's process died mid-run without ever reaching its own
terminal log line. The `PR-REVIEW` case mapped to `RESUME_STEP="STEP_5"` — but per
`ticket-auto/SKILL.md`'s own step numbering, PR Review dispatches at `STEP_4_6`; `STEP_5` is
Document + Wiki Maintenance, an unrelated later phase. A PR-REVIEW zombie therefore skipped
re-running PR-REVIEW entirely and jumped straight to MAINTENANCE — silently treating an
unresolved `BLOCK` verdict as if review had passed, since nothing downstream re-checks
PR-REVIEW's verdict. Root-caused on WIL-77: a human operator caught a live occurrence
(`META|router-override|warn`) and manually re-dispatched PR-REVIEW before this could skip a
genuine bad-diff `BLOCK`. Fixed by correcting the single stale case-statement entry to
`STEP_4_6`; every other phase's resume-step label in the same map (`APPRAISE`, `REPRODUCE`,
`EXEC`, `GATE`, `IMPLEMENT`, `VERIFY`, `MAINTENANCE`) was audited against
`ticket-auto/SKILL.md`'s step headings and `skills/ticket-flow/dispatch-table.json` and found
correct — no further drift. `ticket-auto-pipeline/skills/ticket-detect-resume/detect-resume.sh`;
regression test added in `lib/tests/test-detect-resume.sh`.

## 0.49.1 (2026-09-10)

Fixes #345: `get_ac_count`'s fallback heuristic (used whenever `context.md` has no `##
Acceptance Criteria` markdown heading) built its "stop" boundary with `^#*\s*(...)`, which
matches zero-or-more `#` followed by *any* whitespace — including a line's leading
indentation, not just the single space after a heading marker. An indented prose
continuation line that merely contained one of the boundary keywords (e.g. "  context, so
behavior parity with the existing call sites...") satisfied that regex purely by vocabulary,
and `sed -E ... Iq` quit at the first match — discarding everything after, including the real
AC section, before counting ever ran. Root-caused live on WIL-77: a `ZERO_AC` gate-stop fired
even though `context.md` had 6 numbered acceptance criteria under a plain-text `Acceptance
criteria:` label further down the file. The boundary now requires either an actual markdown
heading (one-or-more `#`, then a space) or the bare keyword at true column 0 — never a
keyword preceded by any indentation, since that's always continuation prose, never a section
boundary. `ticket-auto-pipeline/lib/notes-parse.sh`; regression tests added in
`lib/tests/test-notes-parse.sh`.

## 0.49.0 (2026-09-09)

Also `fleet-controller` 0.30.0. Root-caused from a live WIL-77 failure: three consecutive
generations of a fleetd-spawned `/ticket-auto` worker ran `ps aux | grep ticket-auto`, matched
their own command line, concluded a conflicting worker was already running, and stopped to ask a
nonexistent human which one should win — each false stop became a claude-mem observation that
seeded the next generation's context, compounding the mistake across restarts. Headless-worker
isolation, three changes:

1. **No-questions, no-ps-inspection contract** (`fleet-controller`): every worker fleetd spawns
   now carries `HEADLESS_WORKER_CONTRACT` via `--append-system-prompt` (`_build_worker_cmd`) —
   forbids process-table inspection and asking a question, points the worker at its own
   `FLEET_WORKER_PID` env var instead of `ps`. Skipped when `CLAUDE_CMD` already sets its own
   system prompt.
2. **User-scope settings isolation** (`fleet-controller`): `FLEET_WORKER_ISOLATE_SETTINGS`
   (default true) appends `--setting-sources project,local` plus a `--settings` override
   re-enabling only `ticket-auto-pipeline`/`fleet-controller` — live-probed as the actual
   mechanism that silences claude-mem's plugin SessionStart hook (the 12KB "recent context"
   block that seeded the false positive above), output-style hooks, and caveman mode, all three
   enabled only at user scope. Secrets are unaffected — they reach the worker via fleetd's own
   process environment, never Claude Code's user-settings merge.
3. **Plugin-qualified skill invocation** (`ticket-auto-pipeline`): every `spawn.skill` value in
   `dispatch-table.json`, plus fleetd's default `/ticket-auto` invocation and the hardcoded
   `/ticket-pr-iterate` retry spawn, now read `/ticket-auto-pipeline:{skill}` — a bare
   `/ticket-auto` can resolve to a stale personal skill of the same name under
   `~/.claude/skills/` instead of the plugin's current version, which is exactly what the WIL-77
   worker ran (a months-out-of-date `SKILL.md`, per its own transcript). `hooks/skill-fingerprint.sh`
   updated to match the qualified strings against `prompt_manifests`' bare keys. Also fixes
   `fleetd`'s log blindness (block-buffered stdout hid everything but tracebacks from
   `fleetd.log`) with `sys.stdout.reconfigure(line_buffering=True)`.

Also fixed: `detect-resume.sh` fell through an unresolved `ADVERSARIAL_BLOCKED` gate-stop to
`STEP_2_5` instead of forcing a resume that replays both `regression-guard` and
`adversarial-review`.

Out of scope for this release, tracked separately: the pre-plugin-era personal skill directories
under `~/.claude/skills/ticket-*` (a dotfiles-repo artifact of `install.sh`'s historical
host-side migration) still shadow the plugin for a *human* typing a bare `/ticket-auto`
interactively — change 3 above closes this for every fleetd-spawned worker, the only place it
was silently dangerous, but does not migrate the ~60-file `~/.claude/skills/lib/` mirroring
convention itself.

## 0.48.0 (2026-09-09)

The project wiki (`WIKI_ROOT`) is the only cross-repo knowledge source the pipeline has, but it
was treated as a Tier-3 last resort, its feedback loop starved on a misprediction gate, and it
had no freshness contract at all — an errata block could sit unresolved and unreviewable for
months with no way to tell if the wiki file it lived in was still accurate. Five changes (#335),
all in `ticket-auto-pipeline`. The external reference commit cited in the issue
(`credit-network-biz/wiki@38fdc17`) was not accessible from this environment; the freshness
contract and lint (change 5) were implemented from the issue's own prose spec instead.

1. **Wiki reachable from Tier 1, not Tier 3** (`skills/ticket-appraise/SKILL.md` Step 3a):
   `WIKI_ROOT/index.md` now loads alongside prescan's own INDEX.md in every appraisal (3a.0b),
   not only after prescan comes up empty. Routes to wiki files as a **primary** source whenever
   the ticket's scope is multi-repo or an index topic matches — prescan is per-repo by
   construction and cannot answer a ticket that spans services, no matter how fresh. Prescan
   stays the per-repo, file:line source (Tiers 1-2, unchanged). `lib/prescan-wire-claude-md.sh`
   gained `--wiki-root`, which idempotently ensures a `Cross-repo` row in each repo's own
   INDEX.md Lookup by Topic table pointing at `WIKI_ROOT/index.md` — `ticket-prescan` passes it
   whenever `WIKI_ROOT` is configured. Step 3c gained explicit conflict resolution: when prescan
   and wiki disagree on a cross-cutting fact, the newer `verified_at`/`last_scanned_at` wins, and
   the conflict is recorded inline rather than silently resolved.
2. **Feedback loop closed at discovery time, not gated on misprediction**: `ticket-appraise`
   Step 3c now writes the correction (or a direct wiki errata entry) the moment a stale prescan
   or wiki symbol is found, instead of noting it and dropping it. `ticket-implement` Step 4c's
   wiki-errata write is no longer gated on a complexity misprediction — any wiki file consulted
   that turns out wrong or missing gets an entry regardless of whether the ticket ran `Smooth`.
   Pure complexity-calibration feedback (`Hard`/`Rough` vs. predicted, `source=appraise`
   corrections) now routes to `ticket-retro` (new Step 1.6, new "Complexity Calibration Notes"
   report section) instead of the wiki — `wiki-maintenance` Step 2.6 no longer considers
   promoting `source=appraise` entries at all.
3. **Write format**: `wiki-maintenance` deletes an errata entry once its fix is incorporated
   instead of keeping a struck-through "Do NOT delete" record — git history is the audit trail.
   The paired `### {topic} (human)` / `### {topic} (AI)` sections collapse into one section
   written directly into the flow's existing structure, with `(TICKET-ID)` provenance tags on
   individual bullets rather than a separate changelog. New explicit style rule: repo-relative
   paths (never line numbers), no dates, no outcome labels, no adversarial-review counts, no
   "not yet merged/fixed" status lines — content of that shape was found actively wrong months
   after being written.
4. **`WIKI_ROOT` commits**: `ticket-maintenance-agent` may now run `git -C "$WIKI_ROOT" commit`
   — a deliberate, narrow exception to the pipeline's "agents reason, bash mutates" boundary,
   scoped so it can never touch a source repo. `wiki-maintenance` gained Step 4 (commit) with
   message `docs(wiki): <TICKET-ID> <summary>`. Before this, wiki edits sat uncommitted
   indefinitely — the wiki repo's git history had nothing in it to be the audit trail §3 relies on.
5. **Freshness contract + lint** (`lib/wiki-check.sh`, new): per-file frontmatter
   (`verified_at`, `verified_against: {repo, sha}`, `stale_after`,
   `verified: unverified|machine-verified|human-reviewed`), lint reports line count, frontmatter
   completeness, broken `related:` links, backticked class names unresolved against any repo
   under `REPOS_ROOT` (best-effort), and a `fresh`/`stale`/`decayed` classification from age vs.
   `stale_after` plus one `git rev-list --count` per file (not per commit line). Wired into
   `wiki-maintenance` Step 3 (before the new commit) and `ticket-appraise` Step 3a — a `decayed`
   wiki file is now demoted the same way a decayed prescan doc already was: verify before
   trusting, don't take it as fact.

## 0.47.0 (2026-09-09)

`ticket-verify` now runs against isolated git worktrees instead of the shared
`REPOS_ROOT` clones, and serializes its local app stack with a single-flight
lock instead of racing another concurrent verify's stack for the same ports
(#333). Discovered as a structural gap on 2026-09-04 and hit for real on
2026-09-08 in the credit-network-biz tickets workspace, where a human
debugging a Java 17/25 migration checked out a different branch in several
shared service clones while a verify run could have been mid-flight against
them with no warning.

- **Isolated per-repo, per-ticket worktrees** (`ticket-auto-pipeline/lib/verify-worktree.sh`,
  new): `ensure_verify_worktree` resolves `REPOS_ROOT/.verify-worktrees/{repo}/{TICKET_ID}`
  — deliberately a separate tree from `ticket-implement`'s own
  `.ticket-auto/worktrees/{TICKET_ID}/{repo}`, since verify must never read a
  directory implement might still be actively writing to. Unlike implement's
  worktree, reuse always fetches and hard-resets to the branch's current
  `origin` tip rather than preserving local state, because ticket-implement
  can push new commits between verify retries and a stale checkout would
  silently re-test an already-superseded attempt. Never creates a branch —
  verify only ever checks out one implement has already pushed. Not torn
  down after a normal run; reaped instead by a TTL sweep
  (`verify_worktree_gc`, `VERIFY_WORKTREE_TTL_HOURS`, default 24h) run
  inline from `ticket-verify` Step 1.6a2, mirroring `hooks/tmp-sweep.sh`'s
  age-based approach without needing a new hook.
- **Single-flight app-stack lock** (`ticket-auto-pipeline/lib/verify-lock.sh`,
  new): the local dev stack's ports (gateway:8080, bom:8081, credit-report:8082,
  bridge-endpoint:8085, debt-collection:8088, gateway-fe:9000) aren't
  namespaced per run, so `verify_lock_acquire`/`verify_lock_release` wrap
  the whole "start stack → checks" window in a well-known `flock`
  (`VERIFY_LOCK_FILE`, default `/tmp/ticket-verify.lock`) so only one
  verify's app stack is ever up at a time; a concurrent run queues and waits
  up to `VERIFY_LOCK_TIMEOUT_SECS` (default 40min) rather than racing.
  Because `ticket-verify`'s SKILL.md runs as many independently-invoked
  bash blocks rather than one continuous shell, the lock is held by a small
  detached companion process (mirrors `spawn-helper.sh`'s watchdog
  pattern) instead of a plain `exec N>file; flock N` in the caller's own
  process — a dead holder needs no staleness check, since the kernel drops
  the flock the moment that process's fd closes for any reason. A bounded
  `VERIFY_LOCK_MAX_HOLD_SECS` (default 1h) self-expires an unreleased lock
  as a crash backstop, independent of `verify_lock_release` ever being
  called.
- `ticket-verify/SKILL.md` Step 1.6 gained 1.6a2 (stale-worktree TTL GC),
  1.6a3 (lock acquire), and 1.6a4 (this run's own worktree resolve/resync)
  ahead of the existing 1.6b (`env-start.sh`), with explicit lock-release
  calls at every exit path that can occur before Step 5 (the single funnel
  point on both pass and fail) — `env-start.sh` failure, worktree-setup
  failure, and the "no test user found" SKIP exit. The destructive resync
  (1.6a4, `reset --hard`/`clean -fdx` on reuse) deliberately runs only
  *after* the lock is held — see the "adversarial review" note below.
  Exports `VERIFY_REPO_PATH_<SERVICE>` per affected repo for a consuming
  workspace's `env-start.sh` to adopt if it wants the stack itself built
  from the isolated checkout; logs a deterministic (not guessed) warning
  when it detects that script doesn't yet read them, since `env-start.sh`
  lives outside this repo and isn't something a plugin change here can
  rewrite.
- 28 unit tests (`lib/tests/test-verify-worktree.sh`, `lib/tests/test-verify-lock.sh`)
  cover create/reuse-resync/wrong-branch-guard/release/TTL-GC for
  worktrees, and acquire/release/mutual-exclusion/queued-waiter-handoff/
  max-hold-backstop/status for the lock.
- **Adversarial review of the initial PR (#338) found and fixed three real
  issues before merge**, each with a regression test confirmed to fail
  against the pre-fix code:
  - `verify_lock_release` compared `token_file` by *existence*, not
    *content*, while waiting for a holder to notice `stop_file`. A queued
    waiter winning the lock the instant the old holder released it — the
    expected, common case — could see its own live bookkeeping deleted by
    the *old* holder's still-in-flight release call, silently leaking the
    lock for up to `VERIFY_LOCK_MAX_HOLD_SECS`. Fixed by snapshotting the
    intended holder's identity once at the start of release and never
    acting on the token/info/stop files again once that content changes.
  - `verify_worktree_gc` had no signal for "a live app stack might be
    using one of these worktrees right now" and relied on a linked
    worktree's own directory mtime, which `git reset`/`clean` don't
    reliably advance (git's bookkeeping for a worktree lives under the
    main repo, not the worktree root) — a ticket reused past
    `VERIFY_WORKTREE_TTL_HOURS` with no new pushes in between could look
    idle while being legitimately, repeatedly reused. Fixed by having GC
    skip its entire sweep whenever the verify lock is held by anyone, and
    by having `ensure_verify_worktree` explicitly mark its worktree "just
    used" on every successful call, independent of git's own side effects.
  - The destructive worktree resync ran *before* the lock was acquired, so
    a second `ticket-verify` invocation for the same ticket (the "zombie
    steps" scenario — a crashed-but-not-dead agent leaves a step
    `|waiting|` forever and gets silently re-run) could reset/clean the
    exact worktree a still-alive first invocation's app stack was serving
    files from. Fixed by reordering SKILL.md so the destructive resync
    (now 1.6a4) happens only after the lock (1.6a3) is held; TTL GC (now
    1.6a2, which never touches this run's own worktree) stays ahead of the
    lock.

## 0.46.1 (2026-09-09)

Also moves `fleet-controller` to 0.29.2. Mitigation for #331
(`PIPELINE_ORCHESTRATOR_SILENT_EXIT_AFTER_TASK_RETURN`): on WIL-77, the EXEC
phase's adversarial-review `Task` sub-agent returned cleanly, and the
orchestrating agent then made no further move — no more LLM turns, a
voluntary `exit(0)` ~23s later — leaving the ticket dead-lettered with no
Linear comment ever posted. The harness-level root cause is outside this
repo's code and stays unconfirmed; this is diagnosability and prompt
hardening, not a fix for the silent exit itself.

- **`ticket-appraise-exec` SKILL.md** — Step 3.6 (Adversarial Review) now
  carries an explicit, impossible-to-miss directive that a `Task` tool
  return is a normal mid-skill event, not the end of the skill, and that
  the orchestrator must continue straight through Steps 3.7 → 3.8 → 4 → 5 →
  6 in the same session. Also fixed an adjacent routing bug in the same
  step: the post-review text said "proceed to Step 4", silently skipping
  the two steps (3.7, 3.8) that sit between — a probable contributor to the
  same class of confusion.
- **`fleetd/supervisor.py`** — the reap-time `META|worker-exit` pipeline-log
  line now carries a `last_output="..."` snippet (the Stop hook's captured
  `last_assistant_message`, falling back to the worker's own stdout
  envelope) whenever either is available, so a future occurrence of this
  exact failure mode leaves a diagnosable trace an operator can find by
  reading the pipeline log alone, instead of nothing.
- **`fleet-controller/lib/fleet-reconcile.sh`** — a new
  `_fleet_dead_letter_reason` classifier distinguishes the "EXEC phase
  exited with an unterminated step marker right after a recorded clean
  worker exit" signature from a generic crash-loop dead-letter, tagging it
  `reason=exec-silent-exit-after-subagent-return` instead of the generic
  `orphaned-after-max-restarts` — in the dead-letter queue entry, the
  `META|dead-letter` pipeline-log marker, the structured
  `fleet-dead-letter|` line, and (already, with zero extra wiring) the
  Slack dead-letter notification. Read-only classification: does not touch
  when/whether a ticket gets dead-lettered or how the restart cap is
  counted.
- New/extended tests: `fleetd/tests/test_supervisor.py` (3 new cases for
  the `last_output` field — hook-capture source, stdout-envelope fallback,
  and the no-output no-op case) and
  `fleet-controller/lib/tests/test-fleet-reconcile.sh` (6 new cases for
  `_fleet_dead_letter_reason`, including that a real gate-stop and a stale
  earlier-attempt signature are never relabeled, plus one end-to-end wiring
  test through `fleet_reconcile_orphans`).

## fleet-controller 0.29.1 (2026-09-09)

`docs/fleet-controller.md` claimed a dead-lettered ticket could be re-queued
by feeding its dead-letter-file line back through `_fleet_queue_append` —
in practice this never worked. A freshly appended entry lands on the spawn
queue, gets read on the next consume cycle, and is silently dropped: the
ticket's own pipeline log still ends in the `META|dead-letter` marker, and
both consume paths (`_consume_queue_locked`'s `_log_reached_terminal` on the
Python side, `_spawn_queue_consume`'s `fleet_ticket_terminal_state` on the
bash/cron-monitor side) correctly — and permanently — classify that as
terminal. The queue empties, no worker spawns, no error surfaces; a dropped
requeue looked identical to a successful one (#332).

- Added `fleet_requeue_dead_letter <entry_json> <queue_file>`
  (`lib/fleet-dispatch.sh`) — the one sanctioned way to stamp
  `override_terminal: true` onto a queue entry before appending it. Normal
  dispatch and reconciliation never set this field themselves; only an
  explicit operator requeue does.
- Both consume paths now check for `override_terminal: true` on the entry
  itself, before their terminal-state classification call, and bypass the
  guard for that one entry when it's set — `_consume_queue_locked` in
  `fleetd/supervisor.py`, `_spawn_queue_consume` in `lib/fleet-monitor.sh`.
  The classifiers themselves (`_log_reached_terminal`,
  `fleet_ticket_terminal_state`) are unchanged and stay pure — an entry
  without the field is dropped exactly as before, so the original guard
  against re-spawning a stale leftover entry for a genuinely finished
  ticket is untouched.
- Both drop and bypass now print a structured, greppable line
  (`fleet-stale-queue-drop|tid=<TID>|reason=pipeline-log-terminal` /
  `fleet-requeue-override|tid=<TID>`) instead of a plain sentence, so
  neither outcome sits silently in fleetd stdout or the monitor's log.
- `docs/fleet-controller.md`'s "Dead-lettered tickets are surfaced" section
  now describes the actual working replay procedure via
  `fleet_requeue_dead_letter`, with the failure mode of plain
  `_fleet_queue_append` replay called out explicitly.
- New tests: `fleetd/tests/test_supervisor.py`
  (`test_dead_lettered_ticket_requeues_with_override_terminal`,
  `test_dead_lettered_ticket_dropped_without_override`),
  `lib/tests/test-fleet-monitor-dispatch.sh`
  (`queue_consume_override_terminal_bypasses_drop`,
  `queue_consume_dead_letter_dropped_without_override`), and
  `lib/tests/test-fleet-dispatch.sh`
  (`requeue_dead_letter_stamps_override_terminal`,
  `requeue_dead_letter_rejects_malformed_entry`).

## 0.46.0 (2026-09-09)

Also moves `fleet-controller` to 0.29.0. Langfuse evidence layer, Phases 2 (execution
identity), 3 (trace-context propagation, code landed with the flag off) and 5-C0/C
(failure classification and score export) — the pipeline becomes observable as evidence
and forensics, not a dashboard project. Every increment is fail-soft, off by default,
and revertible by one commit; nothing in the execution path reads telemetry, waits on
it, or fails because of it (`openspec/changes/langfuse-evidence-layer`). Phase 1 (wire
the exporter, on the tickets host) and phase 4 (live validation of phase 3's trace
correlation on one real ticket) remain — both need operator config and a live host,
outside what a repo change can complete on its own.

- **Run identity becomes the trace identity.** `fleetd/otel.py` keys root spans by
  `(ticket, run_id)` instead of ticket, so a ticket's separate runs are separate,
  comparable traces. Every span repeats session identity, ticket/run/generation/phase/
  step/model as filterable metadata, and trace tags (ticket, trigger, complexity,
  autonomy, outcome) — content-free throughout, asserted by tests. Per-phase cost
  attaches from a matching `runs.jsonl` cost event at flush, never blocking or
  re-exporting a span.
- **fleetd mints the run identifier before the spawn** (`_open_run_id`) and hands it
  down as `TICKET_RUN_ID`; `run-identity.sh` adopts a conforming inherited value and
  mints its own exactly as before otherwise, refusing anything malformed rather than
  propagating it.
- **Spawned workers are stamped** with `OTEL_RESOURCE_ATTRIBUTES` (deployment
  environment, session key, ticket, phase) and a shortened export interval — probed and
  confirmed to land as first-class, queryable fields on the agent runtime's own
  telemetry stream, joining it to the run's session with no trace propagation required.
- **A ten-value closed failure vocabulary** (`ticket-auto-pipeline/lib/exit-path.sh`,
  new — extracted verbatim from `pipeline-postmortem.sh`'s exit-path reduction, plus
  `derive_failure_class`/`derive_failure_phase`) is derived deterministically from
  evidence the pipeline already writes, no LLM involved. Replayed read-only against 53
  real archived pipeline logs on this workstation before shipping: 0 landed in the
  generic `agent_failure` fallback, and the replay itself surfaced and fixed two real
  defects — gate-stop codes routinely carry trailing detail text that defeated
  exact-string matching, and a resolved `RETURN_INCOMPLETE` warning must not outlive
  the run that resolved it.
- **Trace-context propagation** (`FLEET_TRACE_PROPAGATE_ENABLE`, off by default): fleetd
  derives a trace/span id from `(run_id, phase, generation)` — one pure function shared
  by the spawn path and the exporter, no shared state — exports it as `TRACEPARENT` into
  the phase worker's environment, and `otel.py`'s exporter installs a queued `IdGenerator`
  that adopts the same identifiers so the derived phase span becomes the parent the
  runtime's own observations attach beneath. Every step best-effort; with the flag off,
  spawns and emitted spans are byte-identical to phase 2. Landed as inert code — whether a
  derived parent arriving after its children actually reconciles into one trace at the
  real backend is settled only by a live end-to-end ticket (phase 4), not yet run.
- **A fleetd-owned sweeper** (`fleet-controller/lib/run-score-export.sh`, new) turns
  finished runs in `runs.jsonl` into per-run Langfuse scores plus a ticket-level rollup
  on the merged run, idempotently, on fleetd's existing merge-poll cadence. Off by
  default, credential-gated, and fail-soft on every path — no credentials, an
  unreachable backend, or a malformed record each warn and continue, never gating
  fleetd's cycle. Cost falls back to a local, fleetd-owned `model-pricing.json` when a
  worker was killed before writing its cost envelope.
- CI gains a check asserting no skill, agent, or skill-invoked library references the
  observability backend — the boundary this whole change is built around.

## 0.45.2 (2026-09-08)

Fixes `persona-select.sh` failing to resolve `personas/base/backend-developer.md`
(and other base persona files) even though every installed plugin version ships
it (#328). `PERSONAS_DIR="${CLAUDE_PLUGIN_ROOT:-$SCRIPT_DIR/..}/personas"` only
falls back to the script-relative path when `CLAUDE_PLUGIN_ROOT` is unset or
empty — a spawned worker's environment can carry a non-empty `CLAUDE_PLUGIN_ROOT`
that points at the wrong plugin's root, in which case `_persona_path` silently
returned empty for every lookup and `main()` reported a generic "not found"
error with no way to tell what `PERSONAS_DIR` actually resolved to.

- `persona-select.sh` and `persona-refresh.sh` (same 2-line pattern, same root
  cause) now validate that the resolved `CLAUDE_PLUGIN_ROOT/personas` exists as
  a directory before trusting it, falling back to `$SCRIPT_DIR/../personas`
  when it doesn't. The `CLAUDE_PLUGIN_ROOT` override mechanism itself is
  unchanged — `gate-check.sh` and `notes-parse.sh` still rely on the same
  `${CLAUDE_PLUGIN_ROOT:-<fallback>}` convention.
- The base-persona-not-found error in `main()` now logs the resolved
  `PERSONAS_DIR` alongside the relative path that was tried, so a genuine
  not-found is self-diagnosing instead of requiring a manual repro.
- New tests in `test-persona-select.sh`: `CLAUDE_PLUGIN_ROOT` pointing at a
  directory with no `personas/` subdirectory falls back and still resolves
  `backend-developer`; a true not-found (valid root, missing file) error
  includes the resolved `PERSONAS_DIR` in its stderr; `CLAUDE_PLUGIN_ROOT`
  unset still resolves as before (regression guard).

## fleet-controller 0.28.1 (2026-09-08)

`detect_tool_errors` read the ENTIRE `{tid}-tool-errors.log` file for a
ticket's whole lifetime, with no scoping to the current generation/restart.
Because the file is never rotated or truncated at a fleet-restart/campaign-
resume boundary, tool errors from a ticket's original attempt (a prior
generation, hours earlier) counted toward the KILL threshold for a
brand-new, healthy generation that had produced zero real errors of its
own — false-KILLing resumed workers WIL-75 and WIL-76 (8+ minutes, 18+
cycles of false `tool-errors(S2)` flags) (#327).

- Scoped the log read to entries at/after the current generation's spawn
  timestamp: resolves `{tid}-run.json`'s `started_at` via the same
  state-directory precedence `_fleet_owns_ticket` already uses (`_fleet_run_file`
  → `FLEET_STATE_DIR` → workspace), then drops any tool-error line older
  than it before the existing dedup loop runs. The dedup/window semantics
  themselves (300s gap re-triggers a key as "new") are unchanged.
- Read-time filter only — `{tid}-tool-errors.log` itself is never mutated,
  since other consumers still read it for full history.
- No run-registry entry (or an unreadable `started_at`) falls back to
  whole-file scanning, preserving prior behavior for tickets not tracked
  via the registry (e.g. a human running the pipeline by hand).
- New regression coverage in `test-fleet-detect.sh`: a stale-generation
  3+-distinct-error ticket now returns `0` instead of `2`; a
  current-generation 3+-distinct-error ticket still returns `2`; mixed
  stale+fresh errors count only the fresh ones; no-registry and
  unreadable-`started_at` cases both fall back to whole-file scanning.

## fleet-controller 0.28.0 (2026-09-08)

D-11's GraphQL query for `state:execution` epics used doubled backslashes
inside a single-quoted bash literal, producing invalid JSON — Linear
returned HTTP 400 and the error was swallowed, so the detector always
reported `{"severity":0,"findings":""}`. Reduced to a single backslash so
the decoded query carries real quote characters around `"state:execution"`,
matching the escaping other Linear-query builders in this codebase use
(#313).

- `fleet-dashboard.sh`'s report writer and terminal renderer both returned
  early on 0 active per-ticket pipelines, before ever reaching the
  Fleet-Wide Detectors section — so an idle workspace (exactly when an
  operator most needs to see "here's an epic ready to dispatch") could
  never surface a fleet-wide finding. Restructured both functions so the
  per-ticket listing is skipped on zero pipelines but fleet-wide
  detectors always run.
- Fixed a pre-existing jq escaping bug in the same report-writer section
  that silently dropped every detector finding's severity/text regardless
  of active-pipeline count.
- New regression tests in `test-fleet-detect.sh` (captures the actual
  GraphQL request body and asserts it decodes as valid JSON with a
  correctly-quoted `state:execution` filter) and
  `test-fleet-dashboard.sh` (fleet-wide detectors surface with zero
  active pipelines; jq escaping preserves finding severity/text).

The broader "first-class epic-discovery capability" question raised in
#313 (a `/fleet-controller discover`/`next` mode) is intentionally out of
scope here — these are the two named, concretely-scoped bug fixes.

## fleet-controller 0.27.0 (2026-09-08)

Wires the missing CREATE half of the `'human'` hold lifecycle (#305).
`_hold_reconcile_pass` has always handled RELEASE for both `'gate'` and
`'human'` hold kinds — it reads rows `store.held_tickets()` already
returns — but nothing ever called `store.set_hold(tid, 'human', ...)` for
a fresh request: a repo-wide search found it exercised only by test files.
Effect: when a phase agent emitted a valid `=== HUMAN_HOLD ===` block and
`lib/human-hold-parse.sh` wrote the `META|human-hold|waiting|{json}`
record, no row was ever created, so `_consume_queue_locked`'s `held=1`
spawn guard never engaged — a re-enqueue could spawn a fresh worker over
an active, unresolved hold.

- New `Supervisor._human_hold_intake_pass`, called from `run_observe`'s
  cycle body on its own cadence (`gate_hold.is_due`/
  `FLEET_GATE_RECONCILE_INTERVAL`, tracked independently of the release
  pass's own timer). For every ticket with a pipeline log, skips one
  already held (`_store_ticket_is_held`) or genuinely terminal
  (`_log_reached_terminal`), finds the latest valid unreleased
  `META|human-hold` record (`_find_unreleased_human_hold` — a Python port
  of `pipeline-finalize.sh`'s `_pf_has_unreleased_human_hold`), checks
  `gate_hold.human_hold_attempt_exceeds_max` **before** minting a hold
  (writing `META|gate-stop|fail|HUMAN_HOLD_EXHAUSTED` instead when it
  would exceed `FLEET_HOLD_MAX_ATTEMPTS`), then mints the hold id and
  calls `store.set_hold`, `gate_hold.post_human_hold_comment`, and
  `fleet_notify_hold` on success.
- Every store call goes through the existing `_store_do` fail-soft
  wrapper — a store outage degrades to "creation deferred to next pass,"
  never raises. Closes the gap for `'human'` only; the identical `'gate'`
  gap remains tracked separately (`_create_phase_dispatch_hold` already
  has a live caller on the phase-dispatch path, task 10.1.4).
- 6 new unit/integration tests (`HumanHoldIntakePassTest` in
  `test_supervisor.py`): fresh record creates the row with correct
  fields, running the pass twice is idempotent, an exhausted attempt
  count writes the gate-stop and creates no row, a genuinely terminal
  ticket is skipped entirely, a freshly held ticket defers a queued
  re-spawn, and `post_human_hold_comment`/`fleet_notify_hold` are each
  called exactly once per hold.

## 0.45.1 (2026-09-08), fleet-controller 0.26.1

Fix `detect-resume.sh`'s and fleet-controller's "done" detection requiring
the terminal `META|outcome|info|completed:` line to be the LITERAL LAST
line of a ticket's pipeline log — any write appended after it (most
concretely, fleet-controller's own orphan-reconciliation appending
`META|fleet-restart|info|...` to an already-shipped ticket a week later,
misreading "no recent heartbeat" as an orphan signal) silently defeated
the shortcut and made a fully-completed ticket look unfinished, risking a
needless restart/resume of shipped work (#314).

- `detect-resume.sh`'s "done" check now searches backward for the LAST
  `META|outcome|info|completed:` line and treats it as authoritative
  unless a genuine phase/gate line follows it — tolerating an explicit,
  conservative allowlist of trailing bookkeeping-only META subtypes
  (`worker-exit`, `fleet-restart`, `fleet-intervention`, `schema`,
  `migration`, `tokens`, `cache-tokens`) that carry no routing meaning of
  their own. A fresh run's own preamble writes (autonomy/branch-context/
  title/run-id/version) are deliberately NOT on the allowlist — those mean
  a genuine new run started and must still invalidate completion.
- fleet-controller's own terminal-state classifier
  (`fleet_ticket_terminal_state`, via `_last_effective_line`/
  `_pipeline_last_effective_line` in `fleet-detect.sh`) had an independent
  copy of the same bug — it skipped only a trailing `worker-exit` run, not
  its own `fleet-restart` marker. Fixed with the same allowlist, so
  orphan-reconciliation (`fleet_reconcile_orphans`) now correctly leaves
  an already-completed ticket alone instead of restarting it — no
  shell-out to `detect-resume.sh` needed, since the existing
  done/incomplete branch in `fleet_reconcile_orphans` already skips
  restart for `done`. The Python mirror `_log_reached_terminal`
  (`fleetd/supervisor.py`) is updated to match, per its existing
  keep-in-sync contract with the bash classifier.
- New tests: `test-detect-resume.sh` (a trailing `fleet-restart` line, and
  several stacked trailing bookkeeping lines, still report `done`; a
  genuine new phase line after `completed:` still does NOT);
  `test-fleet-reconcile.sh` (`fleet_ticket_terminal_state` classifies
  `done` despite a trailing `fleet-restart` line, and
  `fleet_reconcile_orphans` does not re-enqueue such a ticket);
  `test_supervisor.py` (the Python mirror agrees).

## 0.45.0 (2026-09-07)

Fix `ticket-pr-review`/`ticket-auto` false no-PR stop and unnecessary retro
trigger for verification-only tickets (#318, follow-on to #149). A ticket
whose IMPLEMENT phase makes no source diff (logged
`IMPLEMENT|commit-push|skip|no source diff to commit`) never opens a PR by
design — dispatching the real `ticket-pr-review` agent for one searched for a
nonexistent PR and stopped with a false "no PR found" error. Found live on
CRE-24 (a 5-microservice Phase A smoke-test ticket with no code diff).

- **`ticket-pr-review/SKILL.md` Step 3** now recognizes the no-diff marker:
  when IMPLEMENT logged `commit-push|skip` and the PR search returns no
  results, it writes the terminal `PR-REVIEW|pr-review|done|N/A` line
  directly and stops — there is no code to review. A genuine code-change
  ticket that fails to open a PR still gets the original "Open a PR first"
  stop.
- **`ticket-auto/SKILL.md` STEP_6 retro-trigger Condition 2** (fixed for the
  `PASS`-vs-`OK` bug in #149) widened to also accept the `N/A` marker
  alongside `OK` — otherwise a fully successful no-diff verification ticket
  still spawned an unnecessary retro every time.
- Both diffs land together: STEP_6's fix is meaningless without PR-REVIEW
  actually emitting the `N/A` marker it expects.
- Two new behavioral tests in `test-pipeline-phases.sh` eval the *actual*
  extracted Condition 2 bash against synthetic log fixtures — one confirming
  `N/A` no longer triggers a retro, one confirming a genuinely missing
  PR-REVIEW outcome still does. `make lint`/`fmt-check`/`check-generated` all
  green.

## 0.44.1 (2026-09-07)

Fix `skills/ticket-retro/retro.sh`'s failure-aggregation loop silently
skipping `GATE`-phase hold lines (#319).

- The loop's phase guard only accepted `phase == META`, so
  `gate-check.sh`'s own entry-gate hold line
  (`GATE|gate|fail|held:...` — a distinct, earlier-stage event from the
  `META|gate-stop|` hard-stop codes) never reached the Failure Histogram. A
  recurring `nav_gap`/`user_gap`/`repro_gap` cross-validation false-hold, or
  any other entry-gate hold, could never accumulate toward the count>=2
  threshold that drives an automated diff proposal or GitHub issue filing.
- New `GATE|gate|fail|` branch buckets by a small, maintained case match
  against `gate-check.sh`'s known hold-message shapes
  (`GATE_HELD_CRITIQUE_CROSS_VALIDATION`,
  `GATE_HELD_MISSING_VERIFICATION_PREREQS`, `GATE_HELD_COMPLEX_TICKET`,
  `GATE_HELD_MANUAL_MODE`, `GATE_HELD_CONTENT_QUALITY_SCORE`,
  `GATE_HELD_DEFAULT_FALLBACK`) rather than a naive first-word split — several
  of those messages share a leading word ("plan missing ... (mode=build
  ...)" vs "... (mode=ui ...)") that would otherwise collapse distinct holds
  into one bucket and lose the signal the histogram exists for. Falls back to
  a visibly generic normalized-first-word key for any future hold message not
  yet classified.
- 5 new tests (`test-retro-gate-held.sh`): a GATE hold now appears in the
  histogram, a `META|gate-stop|fail|`-only log is unaffected, distinct
  hold shapes bucket distinctly, an unrecognized message falls back
  visibly, and a recurring hold across two tickets' logs crosses count>=2.

## fleet-controller 0.26.0 (2026-09-06)

Task group 10.1 of `openspec/changes/fleetd-phase-supervisor` (design.md D22):
the phase-dispatch step-transition function, gated behind
`FLEET_PHASE_DISPATCH_ENABLE` (default `false`, a true no-op when unset).
Where the ticket-level path spawns one long-lived `claude -p '/ticket-auto
--auto'` worker that sequences every phase itself, phase-dispatch spawns one
short-lived `claude -p '/ticket-<phase>'` worker per phase and lets fleetd
decide done/fail deterministically from exit code, log markers, and
`META|phase-result` — never from agent prose.

- `phase_dispatch.next_step(table, step_id, outcome, counters)` — pure
  14-step state-machine transition function driving the whole path.
- Reap-driven step advancement (`_advance_phase_dispatch_locked`,
  `_act_on_next_step_locked`, `_dispatch_step_locked`): a reaped phase
  worker's exit now drives the next dispatch, hold, or finalize directly,
  with the existing VERIFY (STEP_4_5) and PR-REVIEW-iterate (STEP_4_6) retry
  caps finalizing instead of looping forever once exhausted.
- Gate holds (STEP_2_5/STEP_3_5) created through the existing
  `store.set_hold`/`mint_hold_id` path and released by the existing
  reconciler — no new hold mechanism.
- `orchestration.finalize_terminal` wired to the same finalize path
  `pipeline-finalize.sh` uses for the manual router; STEP_6 retro
  auto-trigger conditions; auto-merge ticket-complexity resolution
  (STEP_4_6 OK → STEP_5).
- First-dispatch queue wiring (`_dispatch_phase_locked`) so a queued ticket
  entering with the flag on starts on the phase-dispatch path from STEP_1.
- Regression suite (`PhaseDispatchRegressionPassTest`, 4 tests): full happy
  path with real forked children and no `claude` spawn, VERIFY and
  PR-REVIEW loop-cap exhaustion, and a gate hold created by the reap path
  released by the pre-existing reconciler — proving the pieces from 10.1.1
  through 10.1.9 actually compose.

**Rollout is still off by default and not yet promoted.** 10.2 (run the
path on a subset of real tickets and compare outcomes) and 10.4 (promotion)
are deliberately left as follow-up operational work, not part of this
release.

fleetd now also gates its own startup on `lib/fleet-env-check.sh`, refusing
to boot when the environment is misconfigured — the daemon-process
equivalent of ticket-auto-pipeline's Step-0 `validate-env` guard, which
fleetd has no LLM turn to run inline since it's the process doing the
work, not a prompt reading a guard.

- `_run_startup_env_check()` in `fleetd/__main__.py` shells out to the
  existing check script before constructing the `Supervisor` and exits
  nonzero on any reported issue. Previously the check only ran when a
  human manually invoked `/fleet-controller:fleet-env-check` — nothing
  ever gated real execution on it.
- Opt out with `FLEET_STARTUP_ENV_CHECK=false`, now set by default inside
  fleetd's own subprocess-spawning tests (they exercise supervisor
  mechanics only, with no dependency on a real `LINEAR_API_KEY`/`CLAUDE_CMD`).
- Fixed two pre-existing bugs in `fleet-env-check.sh` found while wiring
  this up, both of the same shape — a status that means "this is fine"
  was incrementing the issue counter as if it meant "this is missing,"
  which would have made the new startup gate refuse to boot on a
  perfectly valid, zero-config environment:
  - an auto-derived `REPOS_ROOT` (status `auto` — successfully derived,
    nothing wrong)
  - `FLEET_WORKER_PERMISSION_MODE` left unset (status now `auto` —
    fleetd's own documented default is to fall back to
    `bypassPermissions`, not a gap the operator must close)

## fleet-controller 0.25.0 (2026-09-06)

`agent-observer` (`next.md`). A phase worker's own claimed verdict is the only
signal fleetd trusts about what happened inside a run — a claim contradiction,
a scope violation, or a wandering-off-script tool call has no detector. This
ships a non-authoritative sidecar that tails phase workers' raw transcripts and
turns them into deterministic, evidence-backed findings, without ever gating,
killing, or reasoning over them with an LLM.

- **`fleetd/observer.py`**, one fleet-wide process supervised the same way as
  `otel.py` (spawn/backoff/reap/stop). Tails every phase worker's
  `--output-format stream-json --verbose` transcript (opt-in via
  `FLEET_OBSERVER_ENABLE=true`, which also flips phase-worker spawns from
  `json` to the streaming format) and translates each frame into a compact
  internal event stream: tool calls, tool results, claimed verdicts, session
  start/end, with secret redaction and field truncation throughout.
- **8 deterministic rules**, zero LLM cost: `CLAIM_CONTRADICTION` (claimed
  verdict vs. the phase's own `_FAILING_VERDICTS`), `REPEATED_FAILURE`,
  `SCOPE_VIOLATION` (against a per-phase `allowed_paths` contract),
  `UNEXPECTED_TOOL` (against the spawned agent's own `agents/*.md` frontmatter
  allowlist), `RUNAWAY_COST` (rough USD/token estimate, explicitly not
  `total_cost_usd`), `LONG_TOOL_CALL`, `DEGRADED_SESSION` (missing/unhealthy
  MCP servers), `PERMISSION_DENIED`. Every rule follows the same "never guess
  a default — disable when unresolved" discipline: an unresolvable
  `allowed_paths` template disables `SCOPE_VIOLATION` for that phase rather
  than silently allowing or silently flagging everything.
- **Per-phase contract**, written by the supervisor before each observed spawn
  (`build_phase_contract` in `phase_dispatch.py`): objective, expected
  behaviour, allowed tools/paths, success/failure verdict sets, claim
  predicates — sourced from the dispatch table and the agent's own
  frontmatter, never duplicated by hand.
- **Findings surfaced three ways**: a `findings` table (schema v3, PROJECTION
  class, rebuildable from the per-ticket `*-findings.jsonl` files),
  `/health`'s `observer_findings` severity counts, a FINDINGS column in
  `fleet-dashboard.sh`'s terminal and markdown renderers, and
  `detect_observer_findings` — the 16th detection engine, bracket-scoped and
  hard-capped at WARN for the same reason `detect_human_hold` is: the
  observer has no authority to request a `KILL`, so its bash-side surfacing
  must never manufacture one.
- Two bugs caught and fixed during implementation, both with dedicated
  regression tests: a released stream's leftover `.ndjson` file being re-tailed
  and re-emitted forever on the next poll, and a late-arriving
  `META|observer-finding` line flipping terminal-state classification to
  "not done" when it landed after the phase's own `META|outcome` line during
  the observer's async grace-drain window.
- Fully inert when `FLEET_OBSERVER_ENABLE` is unset (the default): phase
  workers keep the plain `json` output format, no contract is written, no
  sidecar spawns.
- 640/640 fleetd tests, 79/79 `test-fleet-detect.sh`, 24/24
  `test-fleet-dashboard.sh`; `make lint`/`fmt-check`/`check-generated` all
  green.

## 0.44.0 (2026-09-06)

`rlvr-verdict-recompute` (`next.md` Step 4). `rlvr-phase-result-contract`
(PR #279) made a phase agent's own verdict machine-readable — a claim. Nothing
in the pipeline compared that claim against observable state; the four
existing bash guards check whether artifacts *exist*, not whether a verdict is
*true*. This ships the recompute half, split out of the original proposal
because it is RLVR measurement on its own timeline and depends only on the
parser existing, never the reverse.

- **New `lib/verdict-recompute.sh`** (ticket-auto-pipeline). VERIFY only.
  Reuses `phase-result-parse.sh`'s own `parse_phase_result` (sourced, run a
  second time with no `--log-file` so nothing is double-logged) to obtain the
  claim from the same captured-return file, and
  `return-completeness-check.sh`'s section-scoped `_count_checklist_boxes`
  (sourced) to count `- [x]`/`- [ ]` in `verify-session.md`'s `## Step trace`
  section — no second checkbox parser. The verified verdict never trusts the
  claim: the evidence file must exist and postdate the phase's own
  `|VERIFY|verify|waiting|` bracket-open line, or `verified_met=0` with
  `evidence_state` recording `missing`/`stale`. A fourth state,
  `fresh-unverified-phase-start`, covers a standalone invocation with no
  `--log-file` to check the bracket against — the checkboxes are still
  counted, but the freshness guarantee is not claimed.
- **New `META|claim-delta|info|{json}` channel.** `claimed_*` (from the
  claim), `verified_verdict`/`verified_met` (from the recompute),
  `criteria_total`, `delta`, `direction` (`aligned`|`optimistic`|
  `pessimistic`|`unknown` — the last when the claim itself was `UNKNOWN`),
  `evidence`, `evidence_state`. Documented in `pipeline-log-format.md`.
- **Router wiring, observe-only.** `skills/ticket-auto/SKILL.md` invokes
  `verdict-recompute.sh` immediately after `phase-result-parse.sh` on the
  VERIFY path — same insertion point, same `|| true` guard, no gate-stop,
  nothing routes on the result. The claim is deliberately never written
  through `write_verifier_result`: a claimed-PASS beside a verified-FAIL would
  trip the flaky-tests/verdict-disagreement detection patterns on a channel
  that isn't a verifier result.
- **Deferred, on purpose.** IMPLEMENT and PR-REVIEW recompute rules; any
  `direction`-driven routing (`gate-warn` reader, or a `CLAIM_DRIFT`
  gate-stop) — `RLVR_OPTIMISM_HOLD_DELTA` stays unset until the real-run
  `direction` distribution is reviewed.
- 17/17 new tests (`test-verdict-recompute.sh`); `make lint`/`fmt-check`/
  `check-generated`/`test` all green.

## ticket-planner 0.8.26 (2026-09-06)

Fix `planner-crosscheck-citations.sh` false-flagging `CITATION_UNRESOLVED` on a
bare TargetSymbols entry that marks a new file directly on the path, with no
`Name:` prefix (`worker/llm/cascade.py (new)`). The `(new)` bypass
(`_planner_crosscheck_symbol_marked_new`) only ever inspected the `symbol`
value; a no-`Name:`-prefix entry leaves `$symbol` empty, so the annotation on
the path itself was never consulted. Found live on VS-6
(`INIT-1788101975-8566`): both `worker/llm/cascade.py (new)` and
`worker/llm/validate.py (new)` false-flagged, costing two wasted
Crosscheck-fail retry cycles before the spec was reworded around the bug
(#304). `_planner_crosscheck_check_citation` now checks `path_part` for the
same annotation and strips it before resolving. New golden fixture
(`citation-new-path-no-name-prefix`) confirmed to fail without the fix (2
blocking) and pass with it.

## 0.43.0 (2026-09-06), fleet-controller 0.24.0

`human-hold-protocol` (`next.md` Step 3, remainder). `human-hold-store-foundation`
gave a hold a row; this ships the half a human actually touches. Production
evidence: one ticket sat gate-held on four unanswered questions for 160 hours,
reaching generation 8 through respawn, while `fleetd.log` recorded the daemon
behaving correctly and nobody being told. `AskUserQuestion` is absent from the
`claude -p` tool list, so a headless worker's only channel was prose plus a clean
exit — indistinguishable from success.

- **New `=== HUMAN_HOLD ===` marker and `lib/human-hold-parse.sh`**
  (ticket-auto-pipeline), modelled line-for-line on `phase-result-parse.sh`:
  `SCHEMA_VERSION`, `PHASE`, a six-value `REASON` enum, mandatory `BLOCKS`
  (the structural park-vs-assume test — an unenforceable prose rule made into
  a field a script can check), ≥1 numbered `QUESTION_n`, optional
  `SUPERSEDES`. Four fields are refused outright (a resume position,
  `HELD_AT`, `HOLD_ID`, `SEVERITY`/`PRIORITY`) — an agent cannot set what it
  does not own. Every question value and `BLOCKS` pass through secret
  redaction before the record is built. A rejected block still writes
  `parse_status: "invalid"` — a swallowed ask is the exact bug this ships to
  fix — but "no block at all" writes nothing at all, unlike the sibling
  parser's `UNKNOWN`-on-absent convention: the common case must cost nothing.
- **New `§ Human hold` in `lib/skill-preamble-auto.md`.** Shared preamble, so
  every phase gains it — the observed asks come from APPRAISE and EXEC, which
  deliberately do not emit `PHASE_RESULT`.
- **`pipeline-finalize.sh` writes `held: human`** for an unreleased, valid
  request — the exact sibling of `held: gate`. No terminal-classifier change:
  both already match the `held: ` prefix (Step 0).
- **New `detect_human_hold` in `fleet-detect.sh`** (fleet-controller),
  log-only, capped at severity 1 for any hold age — deliberately, not a
  conservative default. Severity 2 in this codebase is already an
  intervention (finalize the pipeline log); applied to a held ticket it would
  overwrite the very `held:` outcome that is the hold's own audit record,
  making a waiting ticket look finished. Escalation for a long-unanswered
  hold moves to the notifier instead.
- **New `fleet_notify_hold` in `fleet-notify.sh`**, built like
  `fleet_notify_worker_event`: observed facts only. Sends once per hold,
  escalates once more at `FLEET_HOLD_ESCALATE_HOURS` (24h default), and
  never blocks a transition. Its idempotency is a deliberate deviation from
  design.md D7's "authoritative row" framing: a bash library cannot write
  the fleet state store (fleetd is its sole writer), so it keeps its own
  per-ticket sidecar file instead — the same pattern `fleet_slack_post`
  already used for its own thread bookkeeping.
- **`human` release predicate registered into `gate_hold.py`'s dispatch**
  (the slot `human-hold-store-foundation` reserved but left `UNAVAILABLE`).
  Three conditions, all required: a Linear comment after `held_at`, a
  non-bot author, the `hold_id` quoted in the body — the non-bot condition
  is load-bearing, since `flow.sh` and `ticket-appraise-exec` both post
  comments and a naive "any comment newer than held_at" predicate would
  release its own hold within one poll interval. Any API failure is a third
  value, `UNAVAILABLE`, never collapsed into "not answered" — an outage must
  never exhaust attempts or gate-stop a ticket. A hold's `hold_generation` at
  or below the ticket's fenced generation refuses release. New
  `post_human_hold_comment` and `human_hold_attempt_exceeds_max` primitives
  (`HUMAN_HOLD_EXHAUSTED` at `FLEET_HOLD_MAX_ATTEMPTS`, default 3) — like the
  reconcile predicate itself, these ship tested but with no live caller yet,
  the same accepted state `gate_hold.py`'s whole mechanism was already in for
  the `gate` kind.
- `needs-info` is reused unchanged as the Linear-side label — no new label.
- `runs.jsonl`'s `run` event gains `human_hold_requested`/
  `human_hold_parse_status`, so the emission rate (does the preamble
  instruction actually get followed?) is a `jq` query away rather than an
  assumption once real runs exist.

Deliberately **not** built in this change: the wiring that would make
`gate_hold.py`'s `human` predicate live in production (nothing yet calls
`store.set_hold` for a fresh human-hold request, mirroring the identical,
already-accepted gap for the `gate` kind), and any change to
`ticket-auto/SKILL.md`'s dispatch loop or `detect-resume.sh` — this ships the
protocol and measures whether it's used before building further consumers on
an unmeasured assumption.

## fleet-controller 0.23.0 (2026-09-06)

`human-hold-store-foundation` (`next.md` Step 3, foundation half). `gate_hold.py`
encoded the right idea — a hold is a row, not a process — and had zero live
callers: `run_observe` had no hold step, `tickets.gate_held` was written by
nothing, and a held ticket's only record was a log line an orphan reconciler
could re-enqueue past. Separately, `store.py` hard-refused any schema version
it didn't recognise and told the operator to delete the store, which also
destroys the `tickets`/`workers` rows nothing can rebuild from logs.

- **Schema v2, additive forward migration.** A store found at an older version
  migrates in one transaction, provided every step in the gap is declared
  `additive` in a per-version table (data, never inferred from a schema diff);
  a non-additive step, or any newer-than-expected version, still refuses. The
  v1→v2 hold-column rename is the one declared exception, taken because no
  production store existed at the time — every version from here on must be
  additive or ship a real migration.
- **Hold columns become kind-agnostic.** `gate_held`/`gate_hold_reason`/
  `gate_held_at` → `held`/`hold_reason`/`held_at`, plus `hold_kind` (`CHECK IN
  ('', 'gate', 'human')`), `hold_id`, `hold_generation`, `hold_attempts`, and
  the not-yet-written `notify_state`/`notified_at`/`escalated_at`.
- **`Store.set_hold`/`release_hold`** replace `set_gate_hold` (no alias) as a
  compare-and-swap pair — `UPDATE ... WHERE held=0` / `WHERE held=1 AND
  hold_id=?` — whose rowcount is the whole idempotency proof, no lock
  required. `hold_id = hold:{tid}:g{generation}:a{attempt}`, minted only by
  `Store.mint_hold_id`.
- **The spawn queue consults the row**: `_consume_queue_locked` defers a
  `held=1` ticket's entry rather than dropping or spawning it.
- **`gate_hold.py` gets a live caller.** `Supervisor._hold_reconcile_pass` runs
  from `run_observe` on `FLEET_GATE_RECONCILE_INTERVAL`'s own cadence (never
  the still-dormant phase-dispatch path) and dispatches the release predicate
  by `hold_kind` — `'gate'` keeps today's `gate-check.sh --mode entry` probe
  verbatim; `'human'` is reserved by the schema but has no predicate yet, so
  it resolves to a new fourth outcome, `UNAVAILABLE`, distinct from `hold` —
  an unreachable check is evidence of nothing, never evidence a human hasn't
  acted, and it is never collapsed into a release or a gate-stop.
- Spec drift correction: `fleet-worker-lifecycle`'s classification requirement
  now documents the `held: ` prefix match (code already had it, from Step 0),
  pinned by a new regression test in both the bash and Python classifiers.

Non-goals, explicitly deferred to `human-hold-protocol`: the `=== HUMAN_HOLD
===` agent-facing marker, its parser, `held: human` outcomes, the Linear hold
comment, and the Slack notifier. This change ships the row and its wiring;
nothing yet writes `hold_kind='human'`.

## 0.42.0 (2026-09-05)

**Skill prompt fingerprints.** Every pipeline phase was already attributable to a
ticket, a run, a phase, a model and a plugin version — but not to the prompt
material that produced it. A plugin version is far coarser than a skill edit:
dozens of `SKILL.md` revisions ship under one version, so "did that edit to
`ticket-implement` help or hurt?" was unanswerable and every prompt change landed
on judgement rather than evidence.

- **`prompt_manifests` in `dispatch-table.json`** — a new top-level key declaring,
  per spawnable skill, the ordered files whose bytes reach the model on the
  `--from-auto` path: its own `SKILL.md`, the `agents/*.md` named by its
  `spawn.agent`, `lib:skill-preamble-auto.md`, `home:pipeline-log-format.md` for
  logging skills, `plugin:docs/phase-result-schema.md` for the three phase-result
  emitters, and the `SKILL.md` of every sub-skill it genuinely invokes. Membership
  was verified per skill rather than grepped: `ticket-appraise-exec`'s "Run
  `/ticket-implement`" and `ticket-appraise`'s "`/ticket-appraise-exec`" both sit
  inside user-facing handoff blocks and are prose, so neither is an entry. The
  generator reads only `data["steps"]`, so `make check-generated` is unaffected.
- **`hooks/skill-fingerprint.sh`** — a third `SessionStart` hook, ordered after the
  lib-sync hook, writing `~/.claude/skills/lib/skill-fingerprints.json`. It is a
  hook because `CLAUDE_PLUGIN_ROOT` is unset in Bash-tool context, so no other
  caller can resolve which plugin version's `SKILL.md` is live. `lib:`/`home:`
  labels resolve against the destination the agent reads by absolute path, not the
  plugin cache — hashing the source would name material that did not run. The hash
  covers path labels (so a rename or reorder moves it) and every dispatch-table
  spawn block naming the skill (`skill`, `extra_flags` and `instructions` are
  concatenated into `AGENT_PROMPT`), across all four spawn-shaped block types.
  ~0.2s for the current 12-skill table.
- **`lib/skill-version.sh`** — `skill_version_lookup` and `skill_fingerprints_all`,
  pure fail-open reads. Synced by the existing `lib/*.sh` hook; no manifest change.
- **`skills` / `skills_unresolved` on `META|version`** — one new field on one
  existing line. No `META|skill-version` line, no per-phase emission, and
  `spawn-helper.sh` untouched. `run-summary.sh` already copies the whole object, so
  the fingerprints reach `runs.jsonl` with no change there — now asserted by test
  rather than assumed. Grouping runs by skill revision is a `jq` group-by.
- **Fail-open is absolute.** An unreadable manifest entry yields the literal
  `"unresolved"` plus the label in `missing`, never a hash over the readable subset
  — two different programs must not collide under one id. The hook exits 0 on every
  path; a missing artifact degrades the field to `{}` / `0`, never the line.
- **Gaps are visible, not silent.** Any dispatch-table spawn skill without a
  manifest is reported in `unmanifested` rather than skipped.
- Attribution limits are documented alongside the fields in `pipeline-log-format.md`:
  cross-plugin skills are not fingerprinted, the fingerprint is session-scoped,
  router and fleetd workers can skew, executed-but-not-read files are attributed by
  plugin version, and cohorts are observational — "associated with", never "caused by".

Schema version stays **1** — an additive field inside an existing JSON object, so
every existing log stays a valid prefix and every existing consumer keeps parsing.

31 new tests: 24 on fingerprint generation and lookup, 5 on `META|version`
emission, 2 on the `runs.jsonl` passthrough.

## fleet-controller 0.22.1 (2026-09-05)

Branch C of the Commercial Evidence MVP (`next.md` Step 1), the last of the
three sequenced branches (after ticket-auto-pipeline 0.40.0/0.41.0). fleetd
already receives the harness `total_cost_usd` in each worker's captured
stdout envelope and discarded it; `lib/merge-poll.sh` had no periodic caller
so a PR merged after the pipeline process exited never got its merge truth
recorded; and fleetd-dispatched runs carried permanent `gen: null` /
`fleet: null` in `META|version` because `FLEET_GENERATION`/`FLEET_VERSION`
didn't exist in worker env.

- New `worker_cost_usd(stdout_path)` in `fleetd/phase_dispatch.py` — reads a
  worker's captured stdout envelope and extracts `total_cost_usd` as a
  float, `None` on any anomaly (missing file, non-JSON, missing/non-numeric
  field). Never raises — a cost-extraction bug must not be able to fail a
  reap or a fleet-kill.
- Both the reap path and the fleet-kill path call `worker_cost_usd` on the
  worker's stdout envelope **before** `_sweep_stale_generation_files` runs,
  add `cost_usd` (nullable) to the `{tid}-gen{N}-exit.json` exit record, and
  — when a cost value was found — append a `{kind:"cost", tid, run_id, gen,
  phase, usd, observed_at}` event to `logs/runs.jsonl` via a new
  `_append_runs_event` (`flock`-guarded, fail-soft, mirrors `run-summary.sh`'s
  bash `runs_append`). `run_id` is resolved from the last `META|run-id` line
  only when that line's `gen` matches the reaped worker's generation —
  otherwise `null`, never a guess.
- `spawn_worker` stamps `FLEET_GENERATION` and `FLEET_VERSION` (read once
  from `plugin.json`, fail-soft to `''`) into worker environment alongside
  the existing `FLEET_WORKER_PID` stamp, so `run-identity.sh`'s
  `META|run-id`/`META|version` lines carry real values for fleetd-dispatched
  runs instead of permanent `null`.
- `run_observe`'s periodic cycle gains a merge-poll sweep every
  `FLEET_MERGE_POLL_CYCLES` cycles (default 10), shelling out to
  `lib/merge-poll.sh`'s `merge_poll_sweep` with an outer `timeout=60` —
  the async complement to `pipeline-finalize.sh`'s one-shot sweep, catching
  PRs that merge hours after the pipeline process has already exited. A
  missing script is a no-op, not an error, so a host that hasn't received
  the ticket-auto-pipeline branch yet keeps running fine.
- No schema change. Adopted workers (`poll_adopted_workers`) have no
  captured stdout, so they produce no cost event — a documented gap, not a
  bug.

## ticket-auto-pipeline 0.41.0 (2026-09-05)

Branch B of the Commercial Evidence MVP (`next.md` Step 1), sequenced after
Branch A (0.40.0): two of the three facts a buyer needs to trust the
pipeline were still unrecorded — **whether a PR actually merged** (the
router fires `gh pr merge --auto` and never learns the result) and **who
approved the ticket and when** (only visible as pipeline-resume timing, not
Linear's own record of the human action). `META|outcome` stays the pipeline
log's contractual last line; every post-outcome fact now goes to a new
`logs/runs.jsonl` instead. Branch C (fleet-controller cost/env events,
writing into the same file) follows this one.

- New `logs/runs.jsonl` — an append-only, `flock`-guarded evidence log with
  four event kinds (`run`, `merge`, `cost`, `human`), one writer each, folded
  by consumers on `tid`/`run_id`. A write failure never changes the calling
  script's exit code.
- New `lib/run-summary.sh` — builds the `run` event from a single run's
  window (last `META|run-id` line to EOF, so a held-then-resumed ticket's
  counters don't bleed across the hold boundary). Per-run counters
  (`verify_attempts`, `review_iterations`, `fix_rounds`, `reconcile_cycles`)
  use `detect-resume.sh`'s exact grep patterns, copied rather than sourced —
  that script's zombie-synthesis side effects must never fire from a
  post-outcome summarizer.
- New `lib/merge-poll.sh` — the single merge-truth implementation, both
  sourceable (`pipeline-finalize.sh`'s one-shot sweep) and a CLI (for
  fleet-controller's future periodic sweep). 10-minute re-poll floor,
  14-day staleness cutoff (`state:"stale"` instead of polling forever),
  `state:"unknown-repo"` exactly once for a PR with no resolvable repo.
- `lib/linear-api.sh` gains `get_issue_history` (Linear `IssueHistory`,
  `first: 100`) to attribute human approval to a real actor — the latest
  history node adding an `approved`-shaped label where the actor is human
  (`botActor == null`, not the pipeline's own account).
- `lib/pipeline-finalize.sh`'s post-outcome sequence (after `META|outcome`
  is already on disk, every step `|| true`): append the `run` event
  (idempotency-guarded on `run_id`), one-shot merge-poll sweep when a PR is
  present, `human` event when `LINEAR_API_KEY` is set.
- Three new pipeline log lines: `META|pr-created` (the `gh pr create`/`gh pr
  list` URL, not captured before — `skills/ticket-verify/SKILL.md` and
  `lib/epic-branch.sh`), `META|cache-tokens` (cache read/write split as its
  own line — additive, since four existing `META|tokens` consumers parse
  that line by splitting every slash field), and a guarded `META|complexity`
  in `gate-check.sh` (single canonical writer, present on the fast-path
  too).
- No schema change, no new services — `runs.jsonl` composes with the
  existing pipeline log without touching its schema version.

## ticket-auto-pipeline 0.40.0 (2026-09-05)

Branch A of the Commercial Evidence MVP (`next.md` Step 1): the pipeline log
could not prove **which run or version** produced a given outcome — no
run-id, no plugin/skill version stamp, and a ticket re-run after a hold kept
appending to the same log with no way to tell the runs apart.
`pipeline-postmortem.sh` derived its dedup id from the log's first line, so
its idempotency guard fired once per ticket ever instead of once per run.
Branches B (`runs.jsonl`, merge truth) and C (fleet-controller cost/env) are
separate follow-up changes sequenced after this one. Note: 0.39.0 (#298,
merged earlier the same day) had already consumed the version this change's
openspec proposal originally targeted — this ships as 0.40.0 instead.

- New `lib/run-identity.sh` — the single writer for `META|run-id` and
  `META|version` pipeline log lines, called from both the manual router
  (`skills/ticket-auto/SKILL.md` Step 0.6, with `--new`) and the
  fleetd-driven preamble (`lib/ticket-preamble.sh`, without `--new`), so
  there is exactly one implementation of run identity instead of two.
  `run_identity_current` treats a run as open iff the log's last
  `META|run-id` line is later than its last `META|outcome` line — a
  log-based guard, not an env-based one, since `env.sh` is rewritten on
  every fleetd preamble entry.
- `META|version` records `ticket_auto` (`plugin.json` version), `fleet`
  (`FLEET_VERSION`, null until Branch C), `cc` (Claude Code version), and
  `model_default` (`ANTHROPIC_MODEL`) per run — each field degrades
  independently to `null` rather than failing the whole line, matching the
  existing `META|model` precedent.
- `run_identity_ticket_meta` records `createdAt`/`startedAt`/`estimate`/
  `priority`/`type`/`planned`/`labels` from Linear, written once per ticket
  (not once per run). `lib/linear-api.sh`'s `get_issue` query gains
  `estimate startedAt completedAt` fields to support it.
- `pipeline-postmortem.sh`'s dedup id now prefers the last `META|run-id`
  line's `run_id` over the log's first line, falling back to the old
  derivation for logs that predate this change — makes the idempotency
  guard fire once per run, fixing the re-dispatch-after-a-hold case.
- `fleet-controller/fleetd/preamble.py` passes `TICKET_RUN_TRIGGER=fleetd`
  to the preamble subprocess so `run-identity.sh` can tell fleetd-triggered
  runs from manual ones without `FLEET_WORKER_PID` being set.
- New `lib/tests/test-run-identity.sh` (17 tests): the open-run guard, `gen`/
  version-field null-degradation, `--new`, fleetd-vs-manual trigger
  detection, ticket-meta once-per-ticket writes and type derivation, and the
  CLI entrypoint. Extended `test-ticket-preamble.sh`, `test-pipeline-postmortem.sh`,
  `test-pipeline-phases.sh`, and `fleetd/tests/test_preamble.py` for the
  wiring into both entry points.
- Documented the `run-id`/`version`/`ticket-meta` META keys and the "run
  window" definition in `pipeline-log-format.md`.

## ticket-planner 0.8.25 (2026-09-03)

Closes #231 — 74 unit tests in `test-planner-crosscheck*.sh` passed cleanly
while every one of the 7 initiatives run against the checkers so far found
new, real false-positive classes none of the hand-written cases covered
(VS-1: 82 raw findings, later initiatives 6/34/25/2/1 more with prior fixes
already in place) — the same defect class as #138/#144: synthetic tests
that never cross the real Specify-output boundary pass regardless of
whether the checkers actually work on real LLM output.

The issue's literal recommendation — archive the 7 initiatives' sanitized
`proposal.md`/`specs/*.md` as fixtures — turned out to be genuinely
available on disk in the environment this fix was built in
(`REPOS_ROOT/.ticket-auto/initiatives/*`, confirming VS-1 ==
`INIT-1788043814-1898`), but that content is unreleased business planning
data for a real product. Deciding what "sanitized" means for it and
accepting the public-repo disclosure risk is a human maintainer's call, not
something to make unilaterally inside an automated issue-fix run — see
`fixtures/crosscheck/README.md`'s "Adding a real fixture" section for the
process once an operator signs off on donating one.

- New `lib/tests/test-planner-crosscheck-fixtures.sh`: a data-driven runner
  that discovers every subdirectory of `lib/tests/fixtures/crosscheck/`
  containing an `expected.json`, copies its artifacts into an isolated
  `REPOS_ROOT`, and asserts the real `planner_crosscheck_run` (the same
  function `SKILL.md`'s dispatch loop calls, not a mock) reports the
  expected blocking/warn/accepted counts. Dropping in a new fixture
  directory is the only step needed to add a regression case.
- New `lib/tests/fixtures/crosscheck/`: 4 synthetic-but-pattern-derived
  fixtures, each built from a specific false-positive shape CHANGELOG.md
  already documents as having occurred on a real initiative and been fixed
  — the #224 compound two-symbol citation pairing bug, the #227
  external-`blocked-by`-ref exemption, the #220 legitimate-trivial-Signals
  exemption (VS-2 / `INIT-1788079196-3438`), and a deliberately warn-only
  `CONTRACT_UNDEFINED` case. `fixtures/crosscheck/README.md` documents the
  format and states plainly that these are synthetic placeholders, not the
  genuine VS-1/etc. artifacts.
- Wired into `Makefile`'s `test-planner` target, after
  `test-planner-crosscheck.sh`.

## ticket-auto-pipeline 0.38.5 (2026-09-03)

`get_team()` in `lib/linear-api.sh` queried a team's `labels` field with no
pagination. Linear's default page size for that connection is 50; once a
team accumulates more labels than that — which happens naturally from
planner-generated labels (`blocked-by:*`, `INIT-*`) — any label past the
cutoff silently vanished from every caller's view, with no error. This
made `validate-linear-config.sh` report well-known labels like `bug` and
`claimed` as "NOT FOUND" even though they existed, and made `flow.sh`'s own
label-ID resolution (`TEAM_JSON` from the same `get_team()` call) fail the
same way, breaking label add/remove on state transitions. Filed as
[#280](https://github.com/willard-pro/claude-plugins/issues/280), flagged
as a known-but-separate bug in the 0.38.4 (#283) entry above.

- `get_team()` now loops with `first: 100`, reading
  `labels.pageInfo.{hasNextPage,endCursor}` and merging `labels.nodes`
  across pages until `hasNextPage` is false. The first-page query omits the
  `$after` variable entirely rather than sending it empty — Linear rejects
  `after` without `first` (`CannotUseWithoutAny`) — and only the
  second-page-onward query variant declares and sends it. `states` is not
  paginated (teams rarely exceed 50 workflow states, and the issue is
  scoped to labels), and is taken from the first page's response only.
  Return shape is unchanged: `{states: [...], labels: [...]}`. A guard
  failure on page 1 preserves the exact original error contract (empty
  `{states:[],labels:[]}`, exit 1); a guard failure on a later page is
  best-effort — keep what's already merged and stop rather than discard
  prior pages. A hard 100-page cap and an empty-cursor-with-`hasNextPage`
  check prevent a runaway loop against a malformed or adversarial response.
- Investigated the issue's claim of a second, separately hand-rolled
  unpaginated-labels query in `gate-check.sh` around line 310 — that
  function does not call `get_team()` or query labels at all (`grep -n
  get_team` across the repo confirms flow.sh:231 and
  validate-linear-config.sh:112 are the only two call sites, both simple
  callers). The line-310 reference matches `flow.sh`, whose `labels[]`
  filter at that line reads the already-fetched `$TEAM_JSON` — not a
  second network query. Fixing `get_team()` alone fixes both callers; no
  second query needed the same treatment.
- New tests in `lib/tests/test-linear-api.sh`:
  `test_get_team_paginates_labels_across_multiple_pages` (3-page mock,
  asserts all 3 pages' labels land in the merged result, not just page 1),
  `test_get_team_single_page_no_extra_call` (a team under the page-size
  cutoff resolves in exactly one `linear_graphql` call — no regression for
  the common case), and `test_get_team_first_page_omits_after_variable`
  (asserts the first request's `variables` has no `after` key at all).

## ticket-auto-pipeline 0.38.4 (2026-09-03)

`lib/linear-api.sh` had no `create_issue()` — the pipeline could fetch,
update, comment on, and transition Linear issues, but not create one.
Splitting a ticket is a normal pipeline outcome (three consecutive
adversarial-review BLOCKED verdicts on CRE-67, a Java 17/Spring Boot 3
migration epic, established the ticket's scope should split in two), and
executing that split had no shared helper — every call site would have to
hand-roll a raw `issueCreate` mutation through `linear_graphql`, with no
shared error handling or `_jq_guard` type checking. The MCP tools are not a
fallback here — `mcp__linear-server__*` is authenticated against a
different workspace. Filed as
[#283](https://github.com/willard-pro/claude-plugins/issues/283), the
follow-up flagged in the 0.38.3 (#284) entry above.

- New `create_issue()`: positional args, not the flag-based shape
  `update_issue()` grew in #284 — `create_issue <team_id> <title>
  <description> [project_id] [parent_id] [label_ids_json]`. Positional
  fits here because every call needs `team_id`/`title`/`description` as
  required fields, and the three optional trailing fields are a small fixed
  set with no "which am I skipping" ambiguity the flag shape exists to
  resolve. Required fields are checked non-empty before any network call.
  Optional fields use the same incremental `jq '. + {field: $v}'` build
  `update_issue()` uses — only added to `IssueCreateInput` when non-empty.
  The response is guarded with `_jq_guard` on `.data.issueCreate.issue`
  before unwrapping (same convention as `get_issue()`/`get_team()`), so a
  `success: false` response (Linear returns a null issue in that case) or a
  structurally malformed response both return a clean error instead of
  corrupt/silent output. Returns `{id, identifier, title, url}` — the
  fields callers need to write the new `CRE-NNN` into notes/session files
  and report back.
- Does not resolve label names to IDs — accepts only a pre-resolved
  `label_ids` JSON array, same convention `update_issue()` already uses.
  Name resolution goes through `get_team()`, which has a known pagination
  bug ([#280](https://github.com/willard-pro/claude-plugins/issues/280))
  tracked and fixed separately — out of scope here by design.
  `ticket-planner/lib/planner-linear-api.sh`'s
  `planner_linear_build_issue_input()` builds a comparably-shaped
  `IssueCreateInput` but does its own label/project/milestone name
  resolution on top; that resolution layer was deliberately not pulled
  into this helper.
- New tests in `lib/tests/test-linear-api.sh`: required-fields-only call,
  all-optional-fields-combined call, omitted optional fields staying absent
  from the mutation input, the happy-path issue object being returned,
  `success: false` returning an error, a malformed response returning an
  error, and a missing required field returning an error.

## ticket-auto-pipeline 0.38.3 (2026-09-03)

`update_issue()` (`lib/linear-api.sh`) accepted only `state_id`/`label_ids`/
`assignee_id` — the pipeline could move a ticket through states and relabel
it, but had no way to rescope one. `IssueUpdateInput` supports `title`,
`description`, `projectId`, `parentId`, and `priority`, none of which were
reachable through the helper, so any rescope (e.g. an adversarial-review
BLOCKED verdict shrinking a ticket's scope, as with CRE-67) required a
hand-rolled `linear_graphql` mutation at the call site. Filed as
[#284](https://github.com/willard-pro/claude-plugins/issues/284).

- Fix: `update_issue()` now also accepts named flags —
  `--state`/`--labels`/`--assignee`/`--title`/`--description`/`--project`/
  `--parent`/`--priority` — usable instead of or alongside the original 4
  positional args. Detection is unambiguous: after `<issue_id>`, if the next
  argument does not start with `--`, up to 3 positional args are consumed
  for `state_id`/`label_ids`/`assignee_id` exactly as before; whatever
  remains is parsed strictly as `--flag value` pairs. An unrecognized flag
  returns 1 instead of silently no-opping. The existing dynamic
  `jq '. + {field: $v}'` input-building extends the same way to the 5 new
  fields — a field is only added to the mutation input when non-empty.
  `--priority` is validated numeric before being sent.
- The one real call site (`skills/ticket-flow/flow.sh`) is unchanged — it
  still calls the legacy 4-arg positional form.
- New tests in `lib/tests/test-linear-api.sh`: positional-only backward
  compatibility (exact values), `--title`-only, `--description`-only,
  multiple new flags combined, new flags combined with positional
  state/labels/assignee (the CRE-67 rescope shape), omitted fields staying
  absent from the mutation input, an unknown flag returning 1, and a
  non-numeric `--priority` returning 1.
- `create_issue()` is intentionally not added here — tracked separately as
  [#283](https://github.com/willard-pro/claude-plugins/issues/283); this
  change keeps the input-building pattern (`jq --arg`/`--argjson`, omit
  empty fields) consistent with `planner_linear_build_issue_input()` in
  `ticket-planner/lib/planner-linear-api.sh` so a follow-up `create_issue()`
  can share the same shape if useful.

## ticket-auto-pipeline 0.38.2 (2026-09-03)

`_resolve_type_label()` (`gate-check.sh`) matched a ticket's Type label
against a fixed set of lowercase literals without lowercasing the label
first. Real Linear labels are commonly title-cased (`Feature`, `Bug`) — this
is how they're seeded in this workspace's own team — so the match silently
failed for every planned ticket, and the entry gate hard-stopped with
`NO_TEMPLATE_FOR_TYPE — no template for task type '<none>'`. Filed as
[#281](https://github.com/willard-pro/claude-plugins/issues/281), found
while running `/ticket-auto WIL-70`.

- Fix: label is now trimmed and lowercased before the `case` match, matching
  the case-insensitive convention `validate-linear-config.sh` already uses.
- Added regression tests for title-cased, and all-uppercase Type labels
  in `test-gate-no-template.sh`.

## ticket-planner 0.8.24 (2026-09-03)

Planner-generated ticket bodies didn't follow ticket-auto-pipeline's required
section template, and the gap wasn't caught until ticket-auto's gate-check
(`NO_TEMPLATE_FOR_TYPE` / `PLANNED_BODY_INCOMPLETE`) rejected the ticket
several phases later — WIL-71 hit exactly this, three of four required
sections missing, worked around by hand-editing the Linear description
mid-session instead of fixed at the source. Filed as
[#285](https://github.com/willard-pro/claude-plugins/issues/285).

- Fix: `planner_validate_ticket` (`planner-ticket-validate.sh`) now accepts an
  optional third `ticket_type` argument and, when given, additionally calls
  ticket-auto-pipeline's `check_planned_body`
  (`planned-ticket-body-check.sh`) — the same required-`##`-section check the
  gate-check runs — against the composed description before the ticket is
  ever created. A ticket missing a required section is not created; the
  failure surfaces as a planner error at generation time.
- TicketGen's phase prompt (`planner-phase-prompts.sh`) now spells out the
  canonical section headings per ticket type (mirroring
  `ticket-auto-pipeline/templates/{bug,feature,improvement,security,chore}.md`)
  and passes the resolved `$TYPE_LABEL` into the validation call above.
- Both TicketGen's and EpicGen's phase prompts now instruct the agent to run
  the composed description through the **humanizer** skill before any
  create/save call — after structural headings are filled in, so they
  survive untouched — keeping every fact/claim intact per the skill's own
  rules.
- `planner-doctor.sh` now also reports whether
  `planned-ticket-body-check.sh` resolves, alongside the existing
  `planned-ticket-check.sh` row.
- New tests: `test-planner-body-template-humanizer.sh` (canonical headings
  and humanizer instructions present in both generated prompts), plus
  body-section-check cases added to `test-planner-generation.sh`.

## fleet-controller 0.21.2 (2026-09-03)

A 5-agent review of the `feat/fleetd-agent-liveness` branch's fleetd
phase-dispatch work checked whether fleetd's new spawn paths follow the same
sequencing as the router and leave the plain `/ticket-auto` path unaffected.
One real gap surfaced: `phase_dispatch.detect_foreign_run` (the
dual-invocation interlock, task 4.19) had no caller anywhere in
`supervisor.py` — not just on the not-yet-live phase-dispatch path, but on
the currently-live ticket-level spawn path too. Nothing stopped fleetd from
dispatching a ticket a human was concurrently running `/ticket-auto <ID>`
against by hand; both would append to the same pipeline log and could race
`flow.sh` mutations against the same Linear issue.

- Fix: `_consume_queue_locked` now checks `detect_foreign_run` before
  spawning each queued ticket. A detected foreign run defers the queue entry
  (left in place, re-checked next cycle) instead of forking a second worker
  over it.
- New tests: `DualInvocationInterlockTest` in `test_supervisor.py` — a live
  foreign session blocks the spawn and leaves the queue entry intact, a
  stale/crashed bracket (the orphan case) still spawns normally, and a
  ticket with no prior pipeline log is unaffected.
- Doc fix: `ticket-auto-pipeline/CLAUDE.md` no longer claims the spawn ctx
  file is "still consumed by `tool-error-capture.sh`" — that hook moved to
  session-id resolution and dropped its ctx-file fallback; the line
  contradicted the same file's own hook table.

## ticket-auto-pipeline 0.30.0 (2026-09-02)

**Phase results are machine-readable.** fleet-controller's entire view of a run is
`fleet_ticket_terminal_state` — a whole-run classification into
`incomplete | gate-held | gate-stopped | done | dead-letter`. Per-phase outcomes never
left the router's Claude session: they were prose, and the router's model read that prose
to pick `RESULT=done|fail`. That inference is the one step a code consumer cannot
reproduce, and it is what pinned the pipeline to a Claude session as orchestrator.

The three **loop-bearing** phases — IMPLEMENT, VERIFY, PR-REVIEW, exactly the phases
whose outcome is otherwise recoverable only from prose — now append a terminal
`=== PHASE_RESULT ===` block of flat `KEY: value` lines to their return. A new
deterministic parser converts it to canonical JSON and appends
`META|phase-result|info|{json}` to the pipeline log, the channel fleet-controller already
reads (14 files read `META|outcome` today, 5 `META|gate-stop`, 8 `META|planner-feedback`).

APPRAISE, EXEC and GATE do not emit — `gate-check.sh` already computes their outcome and
the router already writes `META|gate-result` and `META|artifact`. MAINTENANCE does not
emit — prescan returns its own `PRESCAN_RESULT`.

**Nothing routes on it.** The router keeps routing on its existing `RESULT=done|fail` and
`VERDICT=` tokens. The parser emits no gate-stop code and every call site is
`|| true`-guarded, so a parser failure cannot halt a run. Emission depends on an agent
following a prompt instruction and no bash gate can observe whether it did, so the
degrade path is specified up front: an absent or malformed block records
`claimed_verdict: UNKNOWN`, and a consumer that meets `UNKNOWN` falls back to whole-run
`fleet_ticket_terminal_state` classification rather than synthesizing a verdict.

Tolerant at the transport boundary (whitespace, CRLF, blank lines, field order, unknown
fields recorded under `extra`), strict at the contract boundary (required fields, integer
types, closed enums, closing marker). `VERDICT: SUCCESS` is rejected, never coerced to
`PASS` — coercion is how a false claim reaches a merge. JSON is serialized by `jq`
argument binding, never bash string interpolation, so a value containing `"`, `$`,
backticks, `$()` or `&&` round-trips verbatim and is never evaluated.

**Capture-path fixes this depends on.** The parser's input had three defects, all fixed:

- Agent return text was interpolated into a double-quoted `RESULT="$AGENT_RESULT"`
  argument at all six router call sites. The router's *model* composes that command line,
  so a return containing `"` truncated the capture and `$(...)` was a command
  substitution. `spawn_capture` now takes `RESULT_FILE=`, and call sites write the return
  through a quoted heredoc first.
- No call site passed `ATTEMPT=`, so a VERIFY retry silently overwrote the previous
  attempt's capture. VERIFY and PR-REVIEW now pass it and the file keeps every attempt.
- The phase inspector captured under the same `PHASE` as the agent it inspects, so its
  return **overwrote** the phase agent's capture at the same path — destroying the
  parser's input. Inspector captures are now append-mode, and the parser runs before them.

`lib/tests/test-spawn-helper.sh` had a file-scope `capture_agent_result() { return 0; }`
no-op, which is why CI never caught the uppercase-`PHASE` defect (#194). It is now a
contract-enforcing spy, plus real-function tests for attempt separation and metacharacter
round-tripping.

**New**: `docs/phase-result-schema.md` (source of truth — field table, the 14 verifier
ids counted from real call sites, enums, worked valid/invalid examples),
`lib/phase-result-parse.sh` (sourceable lib and standalone CLI, 0/1/2 exit idiom),
`lib/tests/test-phase-result-parse.sh` (52 tests). Emission instructions live in exactly
one parameterized section of `lib/skill-preamble-auto.md`; no `SKILL.md` restates the
grammar.

**Fixes from a three-persona review of the above** (architect / QA / analyzer), each with
a regression test:

- **A duplicate `KEY: value` line silently won last.** `VERDICT: FAIL` followed by
  `VERDICT: PASS` — two individually well-formed lines — logged a clean `PASS`. This is
  the exact coercion the closed `VERDICT` enum exists to prevent, arriving through a path
  the enum check never saw. A repeated key is now rejected as an ambiguous claim.
- **The key charset check was locale-dependent.** Under a UTF-8 locale (which an
  operator's shell carries and CI's `C` does not) bash's `[A-Z]` also matches accented
  uppercase letters, so a key the contract forbids was accepted on a workstation and
  rejected in CI. The check is now pinned to `C` collation. A contract rule that only
  fires in CI is not a contract rule.
- **The parser could not read the output format fleetd already uses.** `fleetd` spawns
  workers with `--output-format json` (`supervisor.py:1375`), which JSON-escapes every
  newline in the return, so line-oriented extraction reported `absent` on a *valid*
  emission — silently, and 100% of the time. The parser now unwraps a `.result` string
  from the `json` and `stream-json` envelopes itself, so no caller needs to know which
  output mode produced the file it holds.
- **`ATTEMPT` was self-reported with no ground truth.** Agents were told to emit it but
  never given the value, so every retry would report `1` and a consumer counting retries
  would read a loop that never advances. The router now passes `PHASE_RESULT_ATTEMPT` in
  the spawn instructions, and the preamble says to omit the field rather than guess.
- Parser call sites honour `CLAUDE_SKILLS_LIB` instead of hardcoding `~/.claude/skills/lib`.
- `docs/phase-result-schema.md` gains **Capture — who writes the file the parser reads**
  (an agent cannot capture its own return; the caller does, and the three supported shapes
  are spelled out) and **What the field set does not carry** — the audited list of router
  decisions this contract deliberately does not cover, because their inputs are
  independently verifiable or caller-owned and a self-reported field would be weaker.
- `pipeline-log-format.md` documents that a PR review ✅ is `OK` on the router's channel
  and `PASS` on the phase-result channel — the one place the two vocabularies diverge.
- Three cross-file drift guards added: the parser's `VERIFIER` enum must match the schema
  doc, every verifier a loop-bearing skill declares must be in that enum, and no
  `SKILL.md` may restate the block grammar.

**Deployment**: no manual step. `lib/spawn-helper.sh`, `lib/phase-result-parse.sh` and
`lib/skill-preamble-auto.md` are delivered to
`${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}` by the plugin's existing `SessionStart`
sync hook, whose `lib/*.sh` and `lib/*.md` globs cover all three — so they land together,
version-locked, once the plugin cache carries this release. Updating the plugin is what
deploys it.

## ticket-auto-pipeline 0.29.23 (2026-09-02)

Closes #273 — the pipeline writes four kinds of scratch file per run into
`/tmp` (`{id}-ctx.txt`, `{id}-spawn-meta.txt`, `{id}-env.sh`, and one
`{id}-start-{PHASE}-*.ts` per subagent spawn), and only the last kind was ever
cleaned up — then only for the ticket and phase the stop hook had just
resolved, and only from *inside* the `if [ -f "$START_FILE" ]` branch, so the
prune never ran in exactly the case that accumulates files. A working host had
158 of these, spanning six tickets and a day of runs, plus test fixtures that
outlived their suite.

- **Age-based sweep** (new `hooks/tmp-sweep.sh`, registered on `SessionStart`
  alongside the existing lib-sync hook): removes a ticket's whole scratch
  group once *none* of its files has been touched for `TICKET_TMP_TTL_MIN`
  minutes (default 1440 = 24h). `TICKET_TMP_DIR` overrides the swept
  directory. Progress files, stop files and flow locks share the
  `/tmp/ticket-auto-*` namespace, have their own lifetimes, and are left
  alone.
  - The TTL is grouped **per ticket**, not applied per file, because `env.sh`
    is written once at run start while `spawn_agent_pre` keeps rewriting
    ctx/spawn-meta on every phase — a per-file TTL would delete a long run's
    env out from under it. Two concurrent runs are independent: sweeping a
    dead run leaves a live one untouched.
  - Deleting these at `spawn_agent_post` (the issue's first suggestion) is not
    possible: `env.sh` is sourced by every *later* phase of the same ticket,
    and the spawn-meta file is deliberately kept alive for duplicate
    `spawn_agent_post` calls (the bracket-idempotency tail-check) and for
    `tool-error-capture.sh`. Age is the only safe bound, so the file-lifetime
    rationale is now documented in `CLAUDE.md` next to the phase-context
    description.
- **Unconditional start-file prune** (`hooks/token-tracker.sh`): the >5 min
  prune for the hook's own ticket+phase moved out of the "start file matched"
  branch and now runs on every resolved stop. Also scoped with `-maxdepth 1`
  (it previously walked all of `/tmp` recursively).
- **No bare-glob expansion of a filename-derived id**: the start-file
  candidate list now comes from `find -print0` instead of an unquoted
  `ls -t /tmp/ticket-auto-${TICKET_ID}-start-${PHASE}-*.ts`, so a TICKET_ID or
  PHASE containing shell metacharacters is never re-expanded by the shell.
- **Test fixtures no longer outlive the suite**: `test-spawn-helper.sh` writes
  into real `/tmp` (the helpers hardcode it) and left
  `/tmp/ticket-auto-TEST-*` files behind, including the injection-hardening
  fixture whose name contains shell metacharacters. Its EXIT trap now removes
  them. Nine new tests cover the sweep (stale group removed, live group kept,
  old env preserved while the group is active, concurrent runs independent,
  unmanaged files ignored, TTL override, garbage TTL falls back to the
  default) and the prune (runs with no start-file match, spares a start file
  written moments ago).

Deliberately not done: moving off `/tmp` to a per-run directory under
`${REPOS_ROOT}/.ticket-auto/runs/` (suggestion 4 in the issue). That is the
more durable fix, but it changes a path contract that skills, preambles and
three hooks all hardcode — out of scope for a hygiene fix.

## ticket-planner 0.8.23 (2026-09-02)

Closes #264 — the third (relative-path) fallback in `planner_validate_ticket`'s
resolution of `planned-ticket-check.sh` pointed one directory too high.
`planner-ticket-validate.sh` lives in `ticket-planner/lib/`, two levels below
the repository root, so reaching the sibling `ticket-auto-pipeline` plugin
needs `../../`, not `../`. On a bare checkout with no plugin install — CI, a
fresh worktree, or a developer who has not installed the marketplace — levels
1 and 2 both miss and this fallback resolved to a path that never exists,
returning 3 (`HARD STOP (validator unavailable)`) and blocking Ticket Gen from
creating any tickets. Every sibling resolver in this plugin
(`_resolve_branch_directive_checker`, `_resolve_planned_ticket_check`,
`_planner_doctor_resolve_planned_ticket_check`, `_resolve_grill_seal`) already
used the correct `../../`.

- `lib/planner-ticket-validate.sh` (`planner_validate_ticket`): fixed the
  relative-path fallback from `${script_dir}/../ticket-auto-pipeline/...` to
  `${script_dir}/../../ticket-auto-pipeline/...`. Fail-closed behaviour
  (return 3 when the validator is genuinely missing) is unchanged.

## ticket-auto-pipeline 0.29.22 (2026-09-02)

Closes #272 — the token-tracker hooks (`token-tracker-start.sh` /
`SubagentStart`, `token-tracker.sh` / `SubagentStop`) determined which
pipeline run a firing subagent belonged to by scanning global `/tmp` state
with `ls -t ... | head -1` — the newest file on the *entire host*, with no
link back to the subagent that actually fired. Three consequences of that one
resolution path:

- **Cross-run/cross-session misattribution.** Any subagent stopping anywhere
  on the host — including ones with no relationship to the pipeline —
  resolved its identity from whichever `/tmp/ticket-auto-*` file happened to
  be newest, including dormant test fixtures left over from injection-hardening
  tests. `token-tracker-start.sh` additionally derived identity from the ctx
  file while `token-tracker.sh` derived it from the spawn-meta file — two
  different sources that disagree whenever a ctx file from a different phase
  or ticket races ahead of the spawn-meta file, producing exactly the
  guaranteed-miss glob that crashed as #271.
  - Fix: `spawn_agent_pre` (`lib/spawn-helper.sh`) now stamps
    `SESSION_ID=$CLAUDE_CODE_SESSION_ID` into the spawn-meta file it already
    writes on every live spawn. Both hooks read `session_id` from their own
    hook payload (a field common to all Claude Code hook events) and resolve
    TICKET_ID/PHASE/LOG_FILE *only* from the spawn-meta file whose
    `SESSION_ID` matches — never the globally newest file, never a ctx-file
    fallback, never an `UNKNOWN` phase guess. No match → exit 0, nothing
    written anywhere. Both hooks now derive identity from the same single
    source, so they can no longer disagree.
- **Token counts attributed to the wrong agent.** When the payload carried no
  `agent_transcript_path` (the documented case for named `subagent_type`
  spawns), `token-tracker.sh` fell back to the newest `.jsonl` in the project
  directory — typically the *parent orchestrator's own* transcript, re-summed
  on every subagent stop and logged as that phase's token cost, inflating
  every downstream `META|tokens` aggregate.
  - Fix: that fallback is removed. A missing `agent_transcript_path` now
    skips token accounting entirely rather than guessing — a missing
    measurement is recoverable, a wrong one silently corrupts every
    downstream aggregate.
- **Shell-to-Python injection.** The transcript path was interpolated
  directly into a Python string literal inside a double-quoted shell heredoc;
  a path containing a single quote would terminate that literal and execute
  the remainder as Python.
  - Fix: the transcript path is now passed as `sys.argv[1]` to a
    single-quoted (non-interpolated) Python heredoc, so no value can ever be
    parsed as Python source.

`lib/tests/test-spawn-helper.sh` gained coverage for all three: session-match
resolution, cross-session mismatch (no write), no-`session_id`-in-payload (no
write), missing-transcript-path (no token line), and a transcript path
containing a single quote (parses safely, tokens still summed correctly).

## ticket-auto-pipeline 0.29.21 (2026-09-02)

Closes #271 — `token-tracker.sh` (the `SubagentStop` hook) and
`token-tracker-start.sh` (the `SubagentStart` hook) each ran under
`set -eo pipefail` with one unguarded `ls -t /tmp/ticket-auto-*... | head -1`
glob. When the glob matched nothing, GNU `ls` exits 2, `pipefail` carries that
through the pipe, and `set -e` kills the script on the failed assignment —
before either script reached its intended `exit 0`. From a `SubagentStop`
hook, exiting 2 isn't "an error occurred", it's a decision to **block the
stop**: Claude Code re-invokes the subagent with the hook's stderr as the
reason, but the script died before writing anything to stderr, so the agent
is force-continued with an empty reason, loops, and its real final report is
discarded. The companion `SubagentStart` hook had the identical pattern, so a
host with no prior `/tmp/ticket-auto-*-ctx.txt` file (a clean machine, or any
machine that has never run the pipeline) blocked every subagent's start too.

- `token-tracker.sh:59` — guarded the `START_FILE` glob with `|| true`,
  matching the existing pattern already used for `META_FILE` (line 27) and
  `CTX_FILE` (line 40) in the same file. `START_FILE` empty is already
  handled downstream (`if [ -f "$START_FILE" ]`), so no behavior changes on
  the miss path beyond no longer crashing.
- `token-tracker-start.sh:12` — same guard on its `CTX_FILE` glob. Empty is
  already handled by the `[ -z "$CTX_FILE" ] && exit 0` guard immediately
  below it.
- Added an explicit `exit 0` at the end of both scripts. Both are best-effort
  telemetry that should never be able to block an agent — this makes that
  invariant hold even if a future unguarded command is added upstream of it.

## ticket-planner 0.8.22 (2026-09-02)

Closes #265 — Epic Gen's Step 2 idempotency check exited the phase as soon as
it found the epic already existed, but the Branch Directive step (5c) runs
later in the same phase and has its own, independent idempotency check. A run
that created the epic and then died before appending the directive could never
get one on re-entry: Step 2 stopped the phase first. The prompt's own
Constraints section already said re-entry "must append the directive without
recreating the epic" — the procedure just never implemented it. Downstream,
`ticket-auto` resolves its branch target from the parent epic's directive; with
none, it silently falls back to `BASE_BRANCH` instead of the intended shared
epic branch.

- `lib/planner-phase-prompts.sh` (`planner_prompt_epicgen`): Step 2 now binds
  the existing epic's id to `CREATED_EPIC_ID` — the same variable Steps 3-5 and
  Ticket Gen already read — instead of a separate `existing_epic` that nothing
  downstream consumed, and no longer exits. Team/project/milestone resolution
  and the dynamic `INIT-*` label (Step 3) still run unconditionally on every
  entry, since Step 5c and Ticket Gen read the ids persisted there. The actual
  `issueCreate` call and `planner_entity_mark_created` (Steps 3b/4) are now
  guarded behind `[ -z "$CREATED_EPIC_ID" ]`, so a re-entering run skips
  creation but still reaches Step 5c, whose existing idempotency check appends
  the directive only when the epic's live description has none.
- `lib/tests/test-branch-directive-gen.sh`: added M5, a static check against
  the rendered Epic Gen prompt — no exit-on-existing-epic instruction, the
  existing-epic path binds `CREATED_EPIC_ID` ahead of Step 5c's
  `planner_linear_get_issue` call, no lingering `existing_epic` reference, and
  every rendered bash fence still parses (`bash -n`).

## ticket-planner 0.8.21 (2026-09-02)

Closes #256 — `--project` / `LINEAR_PROJECT` were read once at parse time, and
when they were never set Epic Gen filed the epic (and, transitively, every
ticket Ticket Gen creates under it) with no Linear project and said nothing
anywhere: no derivation, no confirmation, no warning, no state-log entry. Four
initiatives and 24 child tickets went to one workspace that way — correctly
parented, invisible in the project's Issues view — and were found weeks later by
a human, then diagnosed by diffing a working epic against a broken one field by
field. `planner_linear_resolve_team_id` has refused to guess between teams since
it was written, for exactly this reason; `--project` had no equivalent net.

- New `lib/planner-project-gate.sh`: `planner_project_gate_check <id> <team_id>`,
  called from the Epic Gen prompt right after team resolution and before any
  Linear write. Deterministic bash — the decision and its log record both live
  there, not in the agent's judgement.
- Exactly one project on the team whose name matches the initiative (the idea
  plus the Affected Services of appraisal.md/proposal.md, case-insensitive
  substring) **stops** the phase naming that project, with the confirm
  (`resume <ID> --create --project '<name>'`) and opt-out (`--no-project`)
  commands. It is never applied automatically — a probably-right guess is still
  a guess, and that is the rule `--team` already follows.
- Zero or several matches proceed with no project exactly as before, but now
  write `EpicGen|project|skip|no project configured — N project(s) on team,
  M matched; pass --project or --no-project to silence this`, so the omission is
  visible in the state log instead of in the Linear UI weeks later.
- New `--no-project` flag: an explicit, persisted opt-out for workspaces that
  genuinely do not use Linear projects. Mutually exclusive with `--project`.
  Documented alongside it in SKILL.md; `no-project` added to
  `PLANNER_CONFIG_KEYS`.
- New `planner_linear_list_team_projects` / `planner_linear_detect_project_candidates`
  in `lib/planner-linear-api.sh`. The matcher is pure and ignores names shorter
  than 3 characters — a project called "ML" would match almost any prose, and a
  spurious single match stops a run.
- A failed project listing degrades to the old behaviour with a log entry: the
  gate is a safety net, never a new dependency between Epic Gen and Linear.
- New `lib/tests/test-planner-project-gate.sh` (17 assertions); Epic Gen prompt
  wiring (gate sourced, called, and ordered before `issueCreate`) pinned in
  `test-planner-config-durability.sh`; helper payload/match shape covered in
  `test-planner-linear-api.sh`.

## ticket-planner 0.8.20 (2026-09-02)

Closes #229 — the contracts checker read every spec as prose (a backtick span
is a structure reference, a blank-line paragraph is one claim about it), but
the planner writes a fenced JSON `## Signals` block into
every spec it generates. That block's prose-shaped `Decision` value could match
`CONTRACT_UNDEFINED`'s "gains/adds fields"/"new fields" regex while its JSON
keys, being unquoted, left no backtick-quoted canonical name to satisfy the
check — so it fired on the planner's own machine-readable output format,
naming `` `(unnamed structure)` `` and quoting `AffectedServices`/
`TargetSymbols` in the snippet. Every initiative to date carried two such
warnings, and every `COMPLETED.md` recorded them as expected boilerplate,
which is exactly what makes a genuine `CONTRACT_UNDEFINED` easy to miss.

- Fix (`lib/planner-crosscheck-contracts.sh`, new
  `_planner_crosscheck_contracts_defenced` /
  `_planner_crosscheck_contracts_blocks`): fenced regions (backtick- or
  tilde-delimited) are blanked once at the read boundary, and all three
  checks now read that view
  — paragraph iteration in `planner_crosscheck_contract_undefined` /
  `_consumers_unnotified` / the shape-comparison helpers, structure-candidate
  extraction in `_structures_in_dir`, and file membership in
  `_files_with_structure`. Fenced lines are replaced by empty lines rather
  than deleted, so paragraph boundaries stay exactly where they were.
- An identifier backticked only inside a fence is no longer a structure
  candidate, so `CONTRACT_MISMATCH` / `CONTRACT_CONSUMERS_UNNOTIFIED` can no
  longer pair two specs over a symbol neither one mentions in prose.
- Prose findings are unaffected: a real "`X` gains fields for ..." paragraph
  in a spec that also carries a Signals block still fires exactly once. Three
  new test fixtures cover both directions.

## ticket-auto-pipeline 0.29.20 (2026-09-02)

Closes #209 — `ticket-appraise`'s Step 2.5 axis sweep had no trigger for
framework-version migrations, and Step 2.8's blast-radius override only fires on
HIGH/CRITICAL risk or 3+ d=1 callers. A missing or misordered `@Configuration`
annotation is an *absence*, so GitNexus has no edge to count and the ticket
returns LOW. Observed four times across one Java 17 / Spring Boot 3 epic: CRE-17
(scored `simple`, LOW, d=1:2) landed **Hard**, CRE-19 (scored `simple`, LOW,
d=1:0) landed **Rough** on exactly this bug class.

- Step 2.5: the `cross-layer` axis now also fires on framework-version
  migrations (Spring Boot / Java upgrade) touching `@Configuration`, security,
  or bean-wiring classes, recorded as `cross-layer (framework-migration)`.
- Step 2.8: that marker overrides `simple` → `complex` regardless of the
  reported risk level and caller counts. The axis addition alone could not have
  changed any outcome — classification needs 2 of 3 axes, and neither CRE-17 nor
  CRE-19 fires a second one — so the override is what makes the signal real.

Effect is a routing change only: these tickets now take the Step 3-Agent
(delegated, adversarial) planning path instead of inline Step 3. No defect had
escaped to production — the IMPLEMENT/VERIFY boot-smoke gate already caught
them — so this corrects a mispredicted effort label, not a correctness hole.

## ticket-planner 0.8.19 (2026-09-02)

Closes #234 — the `SessionStart` hook was a one-liner that copied the *installed*
plugin cache's `lib/*.sh` into `~/.claude/skills/lib/`. A fix applied in a source
checkout reached neither location until the marketplace was re-installed, so every
session that touched planner internals hand-synced the same file into several
places. A fix that lives in the cache and the skills lib but only *uncommitted* in
the checkout is one `git checkout .` from disappearing from all of them at once —
neither copy is independently version-controlled.

The hook now overlays a detected source checkout's working tree on top of the
installed copy. Writing the plugin cache is the load-bearing half: `planner_resolve_lib_root`
searches the cache before `~/.claude/skills/lib`, so a skills-lib-only sync would
never produce the copy that actually runs.

- New `hooks/planner-lib-sync.sh`, registered as the `SessionStart` command in
  `.claude-plugin/plugin.json` in place of the inline `bash -c 'cp ...'`. Step 1 is
  the old behaviour verbatim (cache → skills lib), so a plain marketplace install
  is unchanged. Step 2 overlays `<checkout>/lib/*.sh` onto both the cache `lib/`
  and the skills lib.
- Detection precedence, first hit wins: `PLANNER_DEV_ROOT` (repo root or plugin
  dir) → `CLAUDE_PROJECT_DIR` (falling back to `$PWD`) walked upwards → the
  checkout a previous session recorded at
  `~/.claude/skills/lib/.ticket-planner-dev-root`. A candidate counts only if it
  carries both `lib/planner-state.sh` and a `.claude-plugin/plugin.json` naming
  `ticket-planner`; a pointer to a checkout that has since vanished is deleted
  rather than retried every session.
- Only a repository's **main** worktree is ever recorded as that pointer — a
  linked worktree still syncs for sessions started inside it, but a throwaway
  issue-branch worktree must not become what every other session runs.
- A checkout whose `plugin.json` version is *older* than the installed one is
  refused, so a stale clone cannot silently downgrade the plugin. Equal versions
  sync, which is the normal case: a fix applied before the version bump.
- Files are copied only when their contents differ, so repeat sessions leave
  mtimes alone, and the hook prints to stdout — which `SessionStart` injects into
  session context — only when it actually copied something, naming the checkout
  so an operator can tell they are running a working tree rather than the release.
- `PLANNER_DEV_SYNC=0` disables the overlay; the baseline copy still runs. The
  hook is fail-open throughout and always exits 0 — session start never breaks on
  it.
- Scope is `lib/*.sh`, the file set the hook already owned. Skill markdown and the
  hook script itself still arrive by marketplace install.
- New `lib/tests/test-planner-lib-sync.sh` (17 assertions, wired into `make
  test-planner`): baseline copy, explicit-root overlay, ancestor-walk detection,
  pointer persistence and reuse from an unrelated session, linked worktrees not
  being recorded, stale-pointer removal, the downgrade guard and its equal-version
  case, the opt-out, the silent no-op, and a lookalike directory being rejected.

## ticket-planner 0.8.18 (2026-09-02)

Closes #233 — a blocking Crosscheck run told the operator to
`grep 'META|crosscheck|fail'` and read the raw state log. Every remediation round
therefore started by cross-referencing each raw finding line back against the spec
it cites, one line at a time, to work out which token tripped which code. On the
larger initiatives (82, 36 and 36 raw findings) that re-derivation, not the fixes
themselves, was the bulk of the round: cost tracked raw finding count rather than
distinct defect classes.

Presentation only. Nothing about detection changed, and the new renderer never
re-runs a check — it reads the same state-log entries `planner_crosscheck_findings_summary`
already reads, scoped the same way to the most recent Crosscheck attempt, so it
cannot disagree with what Crosscheck recorded.

- New in `lib/planner-crosscheck.sh`: `planner_crosscheck_findings_report
  <initiative_id>` — findings grouped artifact → code, each code carrying its
  count by kind (blocking/warn/accepted), a one-line fix hint, and one line per
  finding with the spec line number and the offending citation/token inline.
- New `planner_crosscheck_fix_hint <code>` — a canned remediation hint for each of
  the 14 finding codes, saying what shape the fix takes rather than what the fix
  is (the message already carries the specifics). Unknown codes get a generic
  fallback, so a check family added later renders without a change here.
- Grouping is derived from the finding message: a leading `<file>:<line>` locus
  where the check families emit one, otherwise the first `.md`-suffixed token in
  the message. Codes that are inherently about a set of artifacts
  (`RESOLUTION_NOT_PROPAGATED`, `CARVE_SCOPE_LOST`, `SIGNALS_UNIFORM`, listed in
  `PLANNER_CROSSCHECK_CROSS_FILE_CODES`) group under `(cross-file)` rather than
  being filed under an arbitrary member of the set.
- Log fields are peeled one at a time instead of with `IFS='|' read` — a
  `CONTRACT_MISMATCH` message separates its two quoted snippets with `" | "`, and
  splitting on every pipe drops everything after the first.
- `SKILL.md`: the Crosscheck halt path prints the report between the halt line and
  the artifact/resume hints (the raw-log grep stays, as an audit pointer), and
  `status` prints it below the counts when the initiative is halted on a blocking
  finding.
- `PLANNER_CROSSCHECK_REPORT_WIDTH` (default 160) truncates a long detail line so
  one finding cannot swamp the report.
- `lib/tests/test-planner-crosscheck.sh` gains 12 cases: clean run stays silent,
  paths render relative to `artifacts/`, same-file findings of one code collapse
  into a counted group, the token and fix hint render, a mid-message filename
  still groups, pipes inside a message survive, set-wide codes land in
  `(cross-file)`, a file-only finding renders no empty `L` prefix, warn findings
  are labelled warn, the `TOTAL:` line counts findings/groups/codes, the report is
  scoped to the latest attempt, an unknown code falls back, and the width knob
  truncates.

## ticket-planner 0.8.17 (2026-09-02)

Closes #228 — the Epic Gen phase prompt's Branch Directive idempotency check
called `_extract_md_section` and `_extract_field` without sourcing anything that
defines them. Both live in ticket-auto-pipeline's `planned-ticket-check.sh`, not
in this plugin, and nothing in the prompt's preamble brings them into scope. The
call was wrapped in `2>/dev/null || true`, so the resulting `command not found`
was swallowed: `EXISTING_BLOCK` read empty, the check concluded no directive was
present, and a re-entering run would have appended a second one. The call was
also passed the wrong way round — `_extract_md_section` takes the description and
heading as positional arguments, not the description on stdin.

An audit of all 10 phase prompts (helper references cross-checked against every
function defined in `ticket-planner/lib`, `ticket-auto-pipeline/lib` and
`grill-me/lib`, scoped to what each prompt actually sources) found these two the
only unresolvable references; the missing `branch-directive-check.sh` /
`planned-ticket-check.sh` files named in the issue exist and resolve — they are
owned by ticket-auto-pipeline by design, and `/ticket-planner doctor` has
reported on all three cross-plugin helpers since 0.8.13.

- New in `lib/branch-directive-gen.sh`: `_resolve_planned_ticket_check` (the same
  three-level plugin-cache → skills-lib → sibling-path fallback as
  `_resolve_branch_directive_checker`) and `branch_directive_source_md_helpers`,
  an idempotent sourcing wrapper that hard-fails with an install hint rather than
  leaving the helpers undefined.
- Epic Gen step 5c calls `branch_directive_source_md_helpers` before the check and
  records `branch-directive|fail` if the helper file cannot be resolved — a
  missing validator is a stop, not a silent skip of idempotency.
- The check now reads the epic's **live** description via
  `planner_linear_get_issue` rather than the description composed in this run. A
  directive appended by an earlier run exists only in Linear, so the old check
  could never have seen one. The append path uses the live description too, so a
  concurrent edit is not clobbered (and the literal `\n` that would never have
  expanded inside the double-quoted string is gone).
- Epic Gen's Constraints section states where the helpers come from and documents
  the two opposite calling conventions (`_extract_md_section` positional,
  `_extract_field` on stdin).
- `SKILL.md` gains a **Cross-plugin validators** subsection under Contracts: a
  table of the three externally-owned scripts (`planned-ticket-check.sh`,
  `branch-directive-check.sh`, `grill-seal.sh`), what each owns, and the planner
  call site for each. It calls out that the zero-colon bare-path `Target Symbols`
  rule lives only in `_validate_target_symbols` downstream — Crosscheck's citation
  linter checks that an entry *resolves*, never its *shape* — so a malformed entry
  surfaces as a late Ticket Gen creation failure, and a TargetSymbols grammar
  change must be made in both validators.
- `lib/tests/test-branch-directive-gen.sh` gains four cases: the resolver finds
  the file, the sourcing wrapper declares both helpers, a generated directive
  round-trips back out of a description by the exact call convention the prompt
  uses (and an absent directive extracts empty), and a static guard that the
  prompt sources the helpers before invoking them and never pipes a description
  into `_extract_md_section`.

## ticket-planner 0.8.16 (2026-09-02)

Closes #227 — a `blocked-by` target could only name a sibling spec inside the
same initiative. Both readers of a spec's `## Labels` line enforced that:
`planner_deps_validate_targets` required every target to be a member of the
ticket set about to be created, and the Crosscheck `DANGLING_BLOCKED_BY` check
reported anything that did not resolve to a sibling spec file. A real
cross-initiative prerequisite — initiative B's work cannot start until
initiative A's tickets are Done — was therefore inexpressible as a label and
survived only as prose in the ticket Description, where nothing enforces it and
nothing surfaces it to `ticket-auto` or `fleet-controller`. The prerequisite was
unenforceable in practice: only a human reading the description carefully stood
between a ticket and dispatch ahead of its own blockers.

- New in `lib/planner-deps-check.sh`: `planner_deps_is_external_ref` and
  `PLANNER_DEPS_EXTERNAL_REF_RE` — a target with the shape of an existing Linear
  identifier (uppercase team key, hyphen, number) is a cross-initiative
  prerequisite, already resolved, and is applied as a real `blocked-by:WIL-##`
  label. Sibling resolution is always attempted first, so the same-initiative
  path is unchanged; spec slugs are lowercase filenames, so the two namespaces
  do not collide.
- `planner_deps_validate_targets` exempts external refs from its same-set check
  (they name a ticket outside the set by design) while still failing on a
  dangling sibling ref on the same Labels line.
- `planner_crosscheck_deps` exempts external refs from `DANGLING_BLOCKED_BY` —
  there is no sibling spec for an already-real ticket ID to point at.
- `planner_branch_directive_recommend` now *drops* external refs from the
  dependency graph rather than leaving them as unmatched tokens. A ticket in
  another initiative is not part of this epic branch's merge topology; counting
  it would add a phantom edge that inflates chain depth and can flip the
  shared-branch recommendation on an otherwise flat initiative.
- Specify and Ticket Gen phase prompts document both target forms, and tell the
  Specify agent to use the real identifier rather than leaving a
  cross-initiative prerequisite as prose.

## ticket-planner 0.8.15 (2026-09-02)

Closes #226 — `planner_position_derive` returning the literal string
`"Completed"` means the terminal phase (10 of 10) still has to be dispatched;
only the empty string means the initiative is finished. The dispatch loop's
step 7 collapsed the two into "if it returns empty, we're done — Completed
phase reached", so a run that reached Ticket Gen's dispatch-gate write was
read as complete and stopped there. Tickets exist in Linear at that point —
the part operators watch — so nothing looked wrong, while `COMPLETED.md`, the
operator's primary summary document, was never written. Two live initiatives
(VS-1, VS-2) had theirs written by hand in a later session.

- New in `lib/planner-router.sh`: `PLANNER_TERMINAL_PHASE`,
  `planner_terminal_pending <id>` (the position is still the terminal phase),
  and `planner_completion_verify <id>` (both `artifacts/COMPLETED.md` and the
  terminal state log entry exist — the only check anywhere in the pipeline
  that looks for that file specifically).
- `SKILL.md` dispatch loop step 7 now spells out that any phase name it
  returns — the literal `Completed` included — is a phase still to dispatch,
  and that Completed runs in the same invocation as Ticket Gen. It writes only
  to disk, so `planner_create_gate_check` waves it through and no stop
  condition sits between the two unless `--until TicketGen` asked for one.
- `SKILL.md` step 8 gates the completion report on
  `planner_completion_verify`, re-dispatching Completed once (phases are
  idempotent) before failing. Resume mode's `PLANNER_COMPLETE=true` path runs
  the same check rather than reporting completion on the log entry alone.
- New regression tests in `test-planner-stop-conditions.sh`: the position
  after a dispatch-gate write is `Completed` and not empty, nothing stops the
  loop between Ticket Gen and it, and verification fails for a missing entry,
  a missing file, and an empty file alike.

## ticket-auto-pipeline 0.29.19 (2026-09-02)

Closes #207 — `ticket-retro`'s `scan_claude_log_failures` keyword list
matched a manually curated set of English-language failure phrases but
missed the pipeline's own structured error marker, `META|error|fail|`.
Confirmed on two separate tickets (CRE-22, CRE-19): structured errors with
wording outside the keyword list (e.g. "ticket directory not found for X")
were invisible to the Claude Log Failures section even though the pipeline
itself already flagged them.

- Fix: `retro.sh`'s Claude-log scan now also matches `|META|error|fail|`,
  a literal marker that's more reliable than any keyword list and doesn't
  need updating every time a new error message wording appears.

## ticket-auto-pipeline 0.29.18 (2026-09-02)

Closes #206 — `ticket-retro`'s heartbeat aggregation only counted
`category=fallback` events when `status=fired`, silently dropping the
majority of real-world fallback statuses (`ok`, `info`) observed in the log
corpus. Whether a fallback path fires at all is the trending signal worth
tracking; the outcome status is a secondary detail, not a reason to exclude
the event from the count.

- Fix: `retro.sh` now counts every `category=fallback` heartbeat event
  regardless of `status`.

## ticket-auto-pipeline 0.29.17 (2026-09-02)

Closes #201 — `RECONCILE_CYCLE` was computed by `detect-resume.sh`, emitted
in `DETECT_RESUME_RESULT`, and documented in five places, but no branch of
the router ever read it. Verify retry, PR iteration, and PR feedback
reconciliation are all capped at 3 cycles via router-side checks; gate
reconcile had the counter but no cap, so a hold → re-approve → re-hold
cycle could repeat without bound.

- Fix: `ticket-auto` STEP_3_5 now checks `RECONCILE_CYCLE` before dispatching
  `ticket-gate-reconcile`, gate-stopping with the new `RECONCILE_EXHAUSTED`
  code once the cap of 3 is reached — same pattern as STEP_5_5's
  `PR_FEEDBACK_EXHAUSTED` check.
- New test: `test_router_reconcile_cycle_caps_at_3` asserts the cap and
  gate-stop code are present in STEP_3_5.
- Docs: `RECONCILE_EXHAUSTED` added to the gate-stop code tables in
  `CLAUDE.md` and `pipeline-log-format.md`.

## ticket-auto-pipeline 0.29.16 (2026-09-02)

Closes #200 — `write_verifier_result` (`lib/verifier-result.sh`) built its
JSON payload with `printf '%s'` string interpolation instead of `jq`
argument binding. Any `"` or `\` in `verifier`, `verdict`, or `phase`
produced malformed JSON, which the `jq -e .` guard immediately below then
silently discarded (`return 0`, no write) — a verifier result vanishing
with no error, leaving a gap in the RLVR data the guard was meant to
protect.

- Fix: payload now built with `jq -n --arg`/`--argjson`, matching the
  pattern used elsewhere in this file's sibling library,
  `planned-feedback-write.sh`.
- New tests: quote-bearing verifier name and backslash-bearing phase both
  round-trip through valid JSON.

## fleet-controller 0.9.2 (2026-09-02)

Closes #199 — `fleet-notify.sh`'s worker-event notifier read the run file's
dispatch timestamp under the key `timestamp`, but the writer
(`supervisor.py`, and every other reader/writer in the tree) uses
`started_at`. The `.get()` default swallowed the mismatch silently, so
`dispatched_at` always resolved to the empty string and elapsed time
rendered as `unknown` in every Slack dead-letter and failure notification.

- Fix: `fleet_notify_worker_event` now reads `started_at` from
  `{tid}-run.json`, matching the writer.
- New test: asserts a notification built from a real run-file (with
  `started_at` set) renders a concrete elapsed value instead of `unknown`.

## fleet-controller 0.9.1 (2026-09-02)

Closes #197 — `detect_zombies`'s terminal check (`fleet-detect.sh`)
grepped the whole pipeline log for a matching `done`/`fail`/`skip`, with
no constraint that it appear *after* the `waiting` line being evaluated.
Any phase that runs more than once (verify retry, PR-review iteration, a
resumed run) writes an earlier terminal line for the same `phase|step`
pair; a later stalled `waiting` for that pair then found a match from the
prior cycle and could never be classified a zombie — suppressing
detection precisely in the retry loops it exists to catch.

- Fix: `detect_zombies` now finds each `waiting` line's number
  (`grep -n`) and scopes the terminal search to `tail -n +N+1` of the log,
  so only lines after the waiting entry count.
- New test fixture: an early `done` followed by a stalled `waiting` for
  the same phase/step now correctly returns KILL severity.

## ticket-planner 0.8.14 (2026-09-02)

Closes #225 — `CONTRACT_CONSUMERS_UNNOTIFIED`'s structure extraction scoped
its retire-phrase and negation search to *physical* markdown lines, so a
retirement claim was attributed to whatever backtick-quoted name happened to
share a line with a retire word after word-wrap. Found on the Evidence-Based
initiative's `ebc-c` spec: "…the interim shim module is retired.
`ValidationOutcome` itself is not / retired." put a genuine retire-phrase and
an unrelated structure on one physical line while that structure's own
negation wrapped onto the next, false-flagging `ValidationOutcome` as
silently retired. Re-wrapping the same prose only moved the problem — the
other arrangement puts the *next* sentence's retire-phrase on the negated
line. Distinct from the negation-word-order fix on VS-4 (`65ec29e`): that one
was about word order within a line, this one about the line being the wrong
unit.

- Fix (`lib/planner-crosscheck-contracts.sh`, new
  `_planner_crosscheck_contracts_sentences`): a paragraph's wrapped lines are
  joined and re-split into logical sentences on `.`/`!`/`?` + whitespace.
  Both the retire-phrase search and the negation-proximity window in
  `_planner_crosscheck_contracts_text_has_genuine_retire_phrase`, and the
  candidate-structure extraction in
  `planner_crosscheck_contract_consumers_unnotified`, now scope to the
  sentence. Structural line starts (list items, headings, table rows,
  blockquotes) stay boundaries, so a neighbouring bullet is still a separate
  claim — the over-association fixed in 0.8.13's bundle is preserved.
- Also fixes the mirror-image false *negative*: a genuine retirement whose
  retire word and structure name were split by a line break ("This ticket
  retires / `ValidationOutcome`, …") was previously missed entirely.
- New regression tests in `test-planner-crosscheck-contracts.sh`: both wrap
  arrangements of the `ebc-c` prose stay clean, a wrapped genuine retirement
  still fires, and a neighbouring bullet preserving a structure is not joined
  into the retiring one.

## ticket-planner 0.8.13 (2026-09-02)

Closes #224 — a compound two-symbol citation with two distinct line numbers
(`X()/Y():path:line1,line2`) checked both symbols against the first line
number only, dropping the second. Found on the Evidence-Based initiative's
`ebc-e` spec (`_run_triage()/_run_triage_inner():worker/main.py:1749,1758`):
`_run_triage_inner` is defined at 1758, but the checker only ever looked
near 1749, false-flagging `CITATION_SYMBOL_MISMATCH`. Worked around at the
time by splitting into two independent `Name:path:line` entries rather than
fixing the checker — this shape could recur for any future two-symbol
compound citation with two distinct line numbers.

- Fix (`lib/planner-crosscheck-citations.sh`,
  `_planner_crosscheck_scan_target_symbols`): when a compound `A()/B()`
  symbol name is cited against exactly as many comma-separated line
  numbers, pair each symbol with its own line positionally instead of
  checking every symbol against every line. Falls back to the prior
  behavior (checking the whole symbol string against each comma part) when
  the counts don't match 1:1 — the case where one non-compound symbol name
  cites several real supporting locations.
- New regression tests in `test-planner-crosscheck-citations.sh`: a
  positive case (two symbols at two distinct, correct lines now passes)
  and a negative case (a genuinely missing symbol in a compound citation
  still reports `CITATION_SYMBOL_MISMATCH`).

## ticket-planner 0.8.12 (2026-09-02)

Closes #232 — every planner prerequisite gap so far (`REPOS_ROOT` unset/wrong,
`LINEAR_TEAM_ID` unset, the 4 static contract labels silently missing —
including once where they vanished from the Linear team between checks, a
live `REPOS_ROOT` checkout on the wrong branch relative to what Discovery
explored, a missing per-initiative `INIT-*` label, a referenced-but-missing
cross-plugin helper script) was discovered live, mid-run, by hitting the
failure directly rather than caught before any Linear write was attempted.

- New `/ticket-planner doctor [INIT_ID] [--fix]` mode (`lib/planner-doctor.sh`,
  `planner_doctor_run`) — deterministic bash, no Linear writes unless `--fix`
  is passed. Checks: `REPOS_ROOT` resolves to a real directory; the Linear
  team resolves; each of the 4 static contract labels (`planned`, `epic`,
  `pre-approved`, `state:execution`) exists, individually, with `--fix`
  creating any that are missing via the existing
  `planner_linear_ensure_label` (#223); when an initiative id is given,
  whether the live `REPOS_ROOT` checkout for each repo Discovery explored
  still matches the ref it pinned, or an isolated worktree is available
  (reuses `planner_crosscheck_repo_ref_ensure`, #217); and whether the
  cross-plugin helper scripts the phase prompts depend on
  (`planned-ticket-check.sh`, `branch-directive-check.sh` from
  `ticket-auto-pipeline`, `grill-seal.sh` from `grill-me`) actually resolve
  on this install.
- Output uses the same `---BEGIN_VARS---`/`NAME|STATUS|VALUE|LOCATION|NOTE`
  shape as `/ticket-env-check` and `/fleet-env-check`, similar in spirit to
  `/skill-doctor`.
- `doctor` never initializes state and never dispatches a phase — wired into
  `SKILL.md` to short-circuit before the plan/resume flag-parsing and
  invocation-config-persistence steps.
- New `lib/tests/test-planner-doctor.sh`, wired into `make test-planner`.

## ticket-planner 0.8.11 (2026-09-02)

Closes #223 — Epic Gen's `issueCreate` for the Evidence-Based initiative
(INIT-1788116082-4791) failed outright because its own `INIT-*` label did not
exist yet: `planner_linear_resolve_label_ids` hard-fails on any label it
cannot resolve, which is correct for the 4 static contract labels
(`planned`/`epic`/`pre-approved`/`state:execution`, assumed pre-existing) but
wrong for `INIT-{id}` and `blocked-by:{ID}` — labels that name a real Linear
entity only knowable once this run creates it, so they can never be
pre-seeded ahead of time. A human had to create the label by hand and retry;
every initiative with intra-epic ticket dependencies hit the same one-off
manual step during Ticket Gen.

- New `planner_linear_ensure_label <team_id> <name> [color]`
  (`lib/planner-linear-api.sh`) — idempotent create-if-missing for a single
  dynamic label: resolves an existing id via the same lookup
  `planner_linear_resolve_label_ids` uses (warming its shared per-team cache
  on a hit), and only calls `issueLabelCreate` when genuinely absent.
- Wired into the Epic Gen prompt for the initiative's own `INIT-{id}` label,
  and into the Ticket Gen prompt for `INIT-{id}` and each
  `blocked-by:{dep}` label as it becomes knowable — both `lib/planner-phase-prompts.sh`.
  A failure to ensure a ticket's labels skips that ticket rather than aborting
  the run, the same failure mode `issueCreate` already had.
- Static contract labels are unchanged — still assumed pre-existing and still
  a hard failure if missing; a preflight check for those is separate scope
  (see the process-recommendations issue referenced from #223).
- New tests in `lib/tests/test-planner-linear-api.sh` covering create-if-missing
  end to end: an existing label resolves without a create call, a missing one
  is created and cached, a second call for the same name is served from cache.

## ticket-planner 0.8.10 (2026-09-02)

Closes #222 — three separate initiatives (VS-3, VS-4, VS-5) produced a genuine,
intentional `CARVE_SCOPE_LOST` finding (a documented N→M ticket rescope already
recorded in consensus.md or a post-Consensus coverage-audit doc, not a checker
bug), and each time the only way to unblock the create gate was hand-writing a
`META|crosscheck|accepted|...`-shaped line directly into `state.log` —
undocumented, easy to get wrong, and indistinguishable from an automated pass
unless you already knew to look for it.

- New `resume <INIT_ID> --accept CODE:"reason"` flag, parsed and persisted the
  same way `--create`/`--until` are (disk-backed, survives the dispatch-loop
  process boundary — the governing principle from #144). Rejected in `plan`
  mode, same restriction as `--create`; repeatable to accept more than one
  code in the same `resume`.
- New `planner_crosscheck_accept_set` (`lib/planner-crosscheck.sh`) writes
  `META|crosscheck|accepted|<CODE> <reason>` to the state log. A code accepted
  once stays accepted for the life of the initiative — there is no un-accept.
- `_planner_crosscheck_emit_finding` now checks the accepted-codes set before
  writing a blocking `fail` entry: a matching code is treated as non-blocking
  and re-recorded as `META|crosscheck|accepted|<CODE> <message>` every time it
  still occurs, rather than silently dropped, so the override stays auditable.
- `planner_crosscheck_findings_summary`'s `TOTAL:` line now reports
  `<n> blocking, <n> warn, <n> accepted`, and the Completed phase prompt
  instructs the agent to surface any `META|crosscheck|accepted` entry in
  COMPLETED.md's Warnings section — same visibility as an automated pass or
  fail.
- New tests in `lib/tests/test-planner-crosscheck.sh` covering the override
  end to end: a finding blocks unaccepted, `planner_crosscheck_accept_set`
  records it, the same finding is non-blocking on the next run, and the
  findings summary reports it as `accepted`.

## ticket-planner 0.8.9 (2026-09-02)

Closes #221 — Crosscheck's citation and contract checkers never looked at
`## Labels` dependency syntax at all, so a `blocked-by:<ref>` token that didn't
resolve to a real sibling spec was invisible to Crosscheck entirely. On VS-3
(INIT-1788079199-4192) all 5 specs used a short-form sibling reference in
`## Labels` that didn't resolve to a real ticket id at Ticket Gen time — caught
and fixed by hand before dispatch, but a dangling ref reaching Ticket Gen's
`issueCreate` call unnoticed is a harder failure to recover from mid-dispatch
(partial ticket creation) than catching it at the artifact-only gate.

- New `lib/planner-crosscheck-deps.sh`: `planner_crosscheck_deps` extracts every
  `blocked-by:<ref>` token from each spec's `## Labels` line (same
  backtick-tolerant parsing `planner_branch_directive_recommend` in
  `planner-deps-check.sh` already uses) and confirms `<ref>` resolves — as a
  full sibling-spec slug or an unambiguous `-`-bounded prefix of exactly one —
  to a real spec file in the same initiative's `artifacts/specs/`. A ref
  matching zero or 2+ slugs reports `DANGLING_BLOCKED_BY`.
- Wired into `planner-crosscheck.sh` as a sixth check family. `DANGLING_BLOCKED_BY`
  is blocking, same as the citation/propagation/bypass/contract/signals findings.
- New `lib/tests/test-planner-crosscheck-deps.sh` (14 tests).

## ticket-planner 0.8.8 (2026-09-02)

Closes #220 — Crosscheck had no check for uniform per-ticket Signals blocks. On
VS-2 (INIT-1788079196-3438) all 8 of the initiative's spec files carried the same
byte-identical `## Signals` JSON block — the initiative-level exploration signals,
copy-pasted instead of computed per ticket — which would have produced the exact
same 0.85 confidence for every ticket via `planner_confidence_derive`, from a
schema migration to a from-scratch FE review UI. Ticket Gen's own agent happened
to notice and halted rather than create tickets with fake variance; nothing in
Crosscheck, which runs before Ticket Gen and is supposed to be the deterministic
gate, caught it.

- New `lib/planner-crosscheck-signals.sh`: `planner_crosscheck_signals` groups an
  initiative's spec files by their Signals block. Byte-identical (key
  order/whitespace normalized via `jq -S -c`) across 2+ specs reports
  `SIGNALS_UNIFORM`; a second pass reports the same code for specs (not already
  reported byte-identical) matching only on `services_identified`/
  `symbols_resolved`/`prior_art_found` — the fields the issue calls out. The
  all-zero/false combination is excluded from the near-identical pass, since it's
  the legitimate default for genuinely trivial tickets, not evidence of
  copy-paste.
- Wired into `planner-crosscheck.sh` as a fifth check family. `SIGNALS_UNIFORM` is
  blocking, same as the citation/propagation/bypass/contract findings.
- New `lib/tests/test-planner-crosscheck-signals.sh` (10 tests).

## ticket-auto-pipeline 0.29.15 (2026-09-02)

Closes #198 — three `ticket-audit` heuristics read raw ticket text without
stripping the `## Planner Context` block, so planner-generated tickets tripped
checks on metadata the planner is *required* to emit. `Affected Services`
alone lists 3+ services on every planned ticket, which by construction fired
the oversized-ticket wiki-service-count signal and the scope-match check on
every planned ticket, while the block's own word count kept the empty-ticket
check from ever firing on a genuinely empty planned ticket.

- Fix: added `_strip_planner_context_block` (inverse of the existing
  `_extract_planner_context_block`) to `lib/planned-ticket-check.sh`.
- `skills/ticket-audit/SKILL.md` now strips the block from the description
  once per ticket and uses the stripped text for the wiki-service-count split
  signal, the scope-match check, and the empty-ticket word count.
- New unit tests for `_strip_planner_context_block` in
  `lib/tests/test-planned-ticket-check.sh`.

## ticket-auto-pipeline 0.29.14 (2026-09-02)

Closes #196 — `detect-resume.sh`'s EXEC-done branch grepped `EXEC|exec|done|`, a
marker no writer in the repo emits (the real terminal marker, written by
`ticket-appraise-exec`, is `EXEC|create-artifact|done|{simple-fix|openspec}` — the
one `gate-check.sh` already reads correctly). A pipeline that completed EXEC never
resumed at `STEP_2_5`; it fell through to a later, wrong branch. Fifth site of this
same dead-marker family — the archived `2026-07-25-ticket-auto-integrity-hardening`
change fixed the other four but missed this one.

- Fix: changed the grep pattern to the canonical `EXEC|create-artifact|done|` marker.
- New regression test `test_resume_step_2_5_on_exec_create_artifact_done` in
  `lib/tests/test-detect-resume.sh` asserting `RESUME_STEP` resolves to `STEP_2_5`
  on a log ending in that marker.

## ticket-auto-pipeline 0.29.13 (2026-09-02)

Closes #210 — `detect-resume.sh`'s schema-v1 warning write was unconditional: every
call against a schema-v1 log appended a fresh `META|schema|warn|` line, with no
"already written" guard. A naive re-invocation of `/ticket-auto` immediately after a
pipeline reached its terminal `META|outcome|info|completed:` line would push that
outcome line off the tail via a fresh warning line, permanently breaking the
tail-only `done` detection for every subsequent call — regressing the exact
naive-re-run-loops-forever failure mode #168 was fixed to prevent.

- Fix: the schema-v1 warning write is now guarded by the same whole-file grep
  idempotency pattern used elsewhere in this codebase (e.g. `pipeline-finalize.sh`,
  `pipeline-postmortem.sh`) — written once, early, and never again.

## ticket-auto-pipeline 0.29.12 (2026-09-02)

Closes #195 — `detect-resume.sh`'s gate-reconcile branch matched on the shared
`GATE|reconcile|done|` prefix that both of `ticket-gate-reconcile`'s terminal
outcomes write, so a reconcile that deliberately **held** for human input was
indistinguishable from one that came back **clean**. Both routed to `STEP_4`
(Implement), meaning a held ticket resumed straight into implementation on the
next run, bypassing the hold. The regex was originally widened to accept
`reconcile` in 215822b (#146) to fix a `STEP_3_5` infinite loop — that fix was
correct in intent but never discriminated on the message suffix.

- Fix: the branch now splits on the message field — `GATE|gate|done|` and
  `GATE|reconcile|done|clean` route to `STEP_4`; `GATE|reconcile|done|...held:`
  routes to `GATE_HELD` instead. A later `clean` cycle in the same log still
  wins over an earlier `held` cycle, preserving the #146 fix for the
  multi-cycle re-approval case.
- Tests: two new fixtures in `test-detect-resume.sh` cover the held-not-STEP_4
  case and the clean-after-prior-held-cycle case.

## ticket-auto-pipeline 0.29.11 (2026-09-02)

Closes #208 — `wiki-maintenance` Step 1's "no unresolved errata" branch stopped the
entire skill invocation, so Step 2.5 (ai-context.md promotion of successful-ticket
patterns/decisions/gotchas) only ran when *some* ticket in the run happened to also
log unresolved wiki errata. Errata existing or not is orthogonal to whether the
just-completed ticket has promotable ai-context.md findings.

- Fix: Step 1's clean-errata branch now proceeds directly into Step 2.5 instead of
  stopping the skill.

## ticket-auto-pipeline 0.29.10 (2026-09-02)

Closes #202 — `ticket-implement` Step 4b's code-review fix-and-re-review loop had no
iteration cap and treated every finding, at any severity, as a blocker. Every other
retry loop in the pipeline (verify retry, PR iteration, PR feedback reconciliation) is
capped at 3 with the counter tracked in the pipeline log; this one was not. Combined
with "all findings are blockers," a reviewer that reliably returns a low-severity nit
on each pass never converges — the phase spins until something external kills it.

- Fix: the loop is now capped at 3 cycles, tracked via a `cycle#N` log marker on the
  `IMPLEMENT|code-review` terminal line (same convention as PR feedback
  reconciliation's `PR_FEEDBACK_CYCLE`).
- Fix: only `medium` severity and above findings are blockers now. `low`-severity
  findings (style preferences, naming opinions) are appended to notes.md under a
  `## Code Review — Deferred Findings` heading and never gate the commit.
- New gate-stop code `CODE_REVIEW_EXHAUSTED`: reaching cycle 3 with medium+ findings
  still open halts the pipeline for human review instead of looping forever.
- Docs: `pipeline-log-format.md` documents the new cycle marker and gate-stop code;
  `ticket-auto-pipeline/CLAUDE.md`'s gate-stop code count and list updated (14 → 15).

## ticket-planner 0.8.7 (2026-09-02)

Closes #217 — the Crosscheck citation linter (`planner-crosscheck-citations.sh`,
#172) resolved every `path:line` citation against whatever branch the shared
`REPOS_ROOT` checkout happened to be on at the moment Crosscheck ran, not the
ref Discovery actually explored. On two initiatives (VS-2, VS-3) the live
checkout moved to a different branch between Discovery and Crosscheck —
another terminal, another initiative's pipeline — and genuine per-branch file
differences (`worker/metrics.py` existing only on `develop`; a file with a
different line count on each branch) produced `CITATION_UNRESOLVED` /
`CITATION_LINE_OUT_OF_RANGE` findings indistinguishable from a hallucinated
citation. Both times it was worked around by hand with a throwaway worktree.

- Discovery's phase prompt (`planner_prompt_discovery` in
  `lib/planner-phase-prompts.sh`) now records the ref it explored for every
  repo it touches: `META|discovery|repo-ref|<repo>@<branch>@<sha>`.
- New `lib/planner-crosscheck-repo-ref.sh`: `planner_crosscheck_repo_refs`
  reads those entries back; `planner_crosscheck_repo_ref_ensure` /
  `planner_crosscheck_repo_ref_setup` create an isolated `git worktree`
  alongside a REPOS_ROOT repo whose live checkout no longer matches the
  pinned sha, and hand back the live dir's basename for exclusion. The live
  checkout is never mutated — no `git checkout`/`switch`/`reset` anywhere in
  this path.
- `planner_crosscheck_citations` (`lib/planner-crosscheck-citations.sh`) now
  calls the setup helper before resolving any citation, temporarily excluding
  a stale live repo copy in favor of its pinned-ref worktree, then restores
  the exclude list afterward. Best-effort: a repo with no recorded ref, or a
  worktree-creation failure, falls back to the live checkout exactly as
  before — this never turns into a new way for Crosscheck to block.
- Documented the hard rule in `skills/ticket-planner/SKILL.md`'s Crosscheck
  section and in Discovery's own prompt: the planner never runs `git
  checkout`, `git switch`, or `git reset` against a REPOS_ROOT repo — read
  only, or a worktree alongside it.
- New `lib/tests/test-planner-crosscheck-repo-ref.sh` (11 tests): read-back,
  worktree creation/reuse, live-checkout-untouched, non-git-dir no-op, and an
  end-to-end citation resolving through the pinned-ref worktree.

## ticket-planner 0.8.6 (2026-09-02)

Closes #219 — the `TargetSymbols` citation grammar the Crosscheck linter
(`planner-crosscheck-citations.sh`, #172) actually enforces existed only
implicitly, encoded in its regexes. It had never been written down anywhere
the Specify prompt or a human author could read. Root-caused the majority of
findings across every initiative to date: 17 of 22 raw findings on one
initiative were annotations placed on the *path* side of `Name:path` instead
of the *Name* side; a similar share recurred on later initiatives. Each
remediation round was effectively re-deriving the grammar from checker
failures, one finding at a time, instead of following a spec.

- Added a `## Target Symbols Grammar` section to
  `skills/ticket-planner/SKILL.md` documenting the grammar as a formal
  production plus worked examples, verified against the linter's actual
  behavior (not just the issue's description of it) with live fixtures:
  annotations belong on the `Name` side only; `(new ...)` skips the
  unresolved-path check alone; a compound `Name1()/Name2()` entry with two
  distinct line ranges checks *every* name against *every* range rather than
  pairing them positionally, so it silently passes or fails depending on how
  close the two symbols happen to sit — write one entry per symbol instead;
  non-file concepts (a migration description, a sibling initiative's slug)
  aren't citable and belong in prose.
- Inlined a condensed version of the same grammar directly into the Specify
  phase prompt (`planner_prompt_specify` in `lib/planner-phase-prompts.sh`),
  right after the Signals JSON block, so the agent has it in-context before
  writing `TargetSymbols` entries rather than only self-linting after the
  fact ([#237](https://github.com/willard-pro/claude-plugins/issues/237)).
- No change to `planner-crosscheck-citations.sh` itself — this is
  documentation of existing enforced behavior, not a behavior change.

## ticket-planner 0.8.5 (2026-09-02)

Closes #218 — the citation + precedent linter (`planner-crosscheck-citations.sh`,
#172) only ran once, at Crosscheck (phase 7). Across the 7 initiatives run so
far, the large majority of raw Crosscheck findings (VS-1: 82, VS-3: 36, VS-4:
36, ebc: 22) were citation-grammar mistakes — annotation on the wrong side of
`Name:path`, off-by-one line ranges, missing `(new)` markers — authored during
Specify (phase 4) and left untouched by Review and Consensus, which critique
content, not citation syntax. By the time Crosscheck caught them, the spec had
already been through two review rounds and a full remediation round was
needed before Epic Gen could proceed.

- The Specify phase prompt (`planner_prompt_specify` in
  `lib/planner-phase-prompts.sh`) now has a Part 4 self-lint step: after
  writing proposal.md and the spec files, the agent sources
  `planner-crosscheck-citations.sh` and runs `planner_crosscheck_citations`
  against its own fresh output — the same deterministic check Crosscheck
  runs later — and fixes any findings itself (up to 3 fix-and-recheck
  passes) before handing off, all inside the context window that introduced
  the defect.
- Crosscheck at phase 7 is unchanged and remains the final gate — it still
  catches drift introduced by Review/Consensus edits and anything the
  self-lint missed. This front-loads the same check; it does not replace it.
- No change to `planner-crosscheck-citations.sh` itself or to the
  determinism boundary: the check stays deterministic bash, called directly
  by the (already-Bash-capable) Specify agent, exactly as Crosscheck already
  calls it from the router.

## ticket-auto-pipeline 0.29.9 (2026-09-02)

Closes #194 — `spawn_capture` (`lib/spawn-helper.sh`) passed its `PHASE`
argument straight through to `capture_agent_result`
(`lib/capture-transcript.sh`), which hard-rejects any phase that isn't
kebab-case. Every real call site passes the uppercase `PHASE` used elsewhere
in the router (`MAINTENANCE`, `IMPLEMENT`, `VERIFY`, `PR-REVIEW`), so the
rejection fired 100% of the time and no `{TICKET-ID}-{phase}-agent.log`
transcript was ever written. `spawn_agent_pre` and `spawn_agent_post` already
normalise `PHASE` (to uppercase, for `detect-resume.sh`); `spawn_capture` was
the one bracket helper missing the equivalent normalisation in the opposite
direction.

- Fix: `spawn_capture` now lowercases `PHASE` before calling
  `capture_agent_result`.
- New regression test in `test-spawn-helper.sh`
  (`test_capture_lowercases_uppercase_phase_for_real_capture`) exercises the
  real (unmocked) `capture_agent_result` with an uppercase `PHASE` and asserts
  the transcript file is written — the existing `spawn_capture` tests only
  covered param plumbing against a file-scoped mock that always returns 0, so
  they couldn't have caught this.

## ticket-auto-pipeline 0.29.8 (2026-09-01)

Closes #189 — `ticket-pr-review` Step 6b merged any PR with a ✅ verdict
directly via the GitHub REST API, with no awareness of the pipeline's own
`autonomy` setting or an epic's Branch Directive `Merge Policy`. The router's
own auto-merge logic (in `ticket-auto/SKILL.md`) correctly gates merge on
`{ autonomy=auto || autonomy=semi-auto } && complexity=simple` and never fires
in `manual` mode — but that gate runs *after* `STEP_4_6`, by which point
`ticket-pr-review` had already merged the PR itself. Confirmed live on CRE-22
(`autonomy=manual`, epic `Merge Policy: manual`): two child PRs were merged
with zero human sign-off the moment review passed.

- Fix: `resolve_branch_context` (`lib/branch-resolve.sh`) now also resolves
  and emits `MERGE_POLICY` from the parent epic's Branch Directive, mirroring
  the existing `UAT_POLICY` field — but, unlike `UAT_POLICY`, absence stays
  empty rather than materialising a default: "no epic opinion" and "epic
  requires manual merge" must stay distinguishable. New standalone
  `resolve_merge_policy <TICKET_ID>` helper mirrors `resolve_uat_policy` for
  invocations outside a pipeline run.
- `spawn_write_env` (`lib/spawn-helper.sh`) now accepts and exports `AUTONOMY`
  and `MERGE_POLICY` into the per-ticket agent env file — neither was plumbed
  through at all before this change, so `ticket-pr-review` had no way to see
  either signal even if it had checked.
- `ticket-auto/SKILL.md` Step 0.5 resolves and writes both fields (including
  on crash-resume rehydration), and `detect-resume.sh` parses `merge-policy`
  from the `META|branch-context` log line so a resumed pipeline doesn't lose
  the epic's policy.
- `ticket-pr-review/SKILL.md` Step 6b now checks `AUTONOMY`/`MERGE_POLICY`
  before spending any CI/conflict-check API calls: a non-`auto`/`semi-auto`
  autonomy or a declared epic `Merge Policy` (both existing enum values
  require a human — there is no `auto` value) skips the direct merge and
  reports the PR as ready for a human to merge instead. A standalone
  `/ticket-pr-review` invocation outside a pipeline run has neither env var
  set and falls back to resolving `MERGE_POLICY` directly (so it still
  honours an epic directive); `AUTONOMY` has no standalone meaning and stays
  non-blocking for that case, preserving existing interactive behaviour.
- New/updated tests: `test-branch-resolve.sh` (+7), `test-detect-resume.sh`
  (+2), `test-spawn-helper.sh` (+1 new, plus `AUTONOMY`/`MERGE_POLICY`
  assertions added to the existing all-fields test) covering resolution,
  defaulting, and env-file plumbing for both fields.

## ticket-planner 0.8.4 (2026-09-01)

Closes #175 — the fourth and final Crosscheck check family,
`planner-crosscheck-contracts.sh`. Every planner phase is scoped to one
initiative, so nothing ever checked whether a structure one initiative's
specs borrow from a sibling initiative's specs actually has the shape the
borrowing epic assumes. The August 31 audit found two live instances in
`INIT-1788116082-4791` (Evidence-Based Confidence): a dependent epic
inherited the wrong one of two contradictory upstream shapes for
`ClassificationResult`/`_llm_classify()` confidence reporting (per-field vs.
top-level), and a dependent epic retired `ValidationOutcome` mentioning only
its own call site while three upstream VS-6 tickets still gated on it.

- New: `planner_crosscheck_contract_undefined` — a spec paragraph declaring
  a structure "gains/adds fields for ..." in prose only, with no other
  backtick-quoted identifier anywhere in the paragraph, leaves the shape
  undefined for whoever reads it next. Code: `CONTRACT_UNDEFINED`
  (warn-level — an ambiguous upstream shape is a prompt for human judgment,
  not by itself proof of a defect). Needs no cross-initiative view.
- New: `planner_crosscheck_contract_mismatch` — for every backtick-quoted
  structure this initiative's specs share with a sibling initiative's specs
  under `${REPOS_ROOT}/.ticket-auto/initiatives/*/artifacts/specs`, compares
  the other backtick-quoted terms co-mentioned with it in each side's
  paragraph. A disjoint term set, or one side describing it as per-field and
  the other as top-level/document-level, is reported quoting both
  paragraphs. Code: `CONTRACT_MISMATCH` (blocking).
- New: `planner_crosscheck_contract_consumers_unnotified` — a paragraph that
  retires/removes/deprecates/replaces a structure without naming (by ticket
  slug) every other spec — in this initiative or a sibling — that still
  mentions that structure. Code: `CONTRACT_CONSUMERS_UNNOTIFIED` (blocking).
- True cross-language structural diffing needs a parser per language and a
  resolved symbol table — out of reach for a planner that only reads prose
  specs. This is the same bounded, backtick-identifier heuristic tradeoff
  `planner-crosscheck-bypass.sh` and `planner-crosscheck-propagation.sh`
  already make, documented in the file header. Reuses
  `planner-crosscheck-propagation.sh`'s known-slug helpers and
  `planner-crosscheck-bypass.sh`'s paragraph splitter rather than
  duplicating them.
- Wired into `planner-crosscheck.sh`'s orchestrator alongside the citation,
  propagation, and bypass families; `CONTRACT_UNDEFINED` added to
  `PLANNER_CROSSCHECK_WARN_CODES`.
- New test suite `test-planner-crosscheck-contracts.sh` (19 tests) covering
  all three checks plus the public entry point and the no-cross-initiative-
  references fast no-op (issue AC3).

## ticket-planner 0.8.3 / ticket-auto-pipeline 0.29.7 (2026-09-01)

Closes #190 — `_retry_classify` (and `_planner_retry_classify`, the same
function duplicated in `planner-linear-api.sh`) ran its transient-keyword
scan (`rate.limit|timeout|temporar`) against the raw response body on every
call, including well-formed GraphQL successes. A Linear issue whose title or
description legitimately mentions "timeout" (e.g. a Feign `connectTimeout`
config fix) made `get_issue`/`flow.sh` misclassify the successful response as
transient, burn all three retries, then hard-fail a call that had already
worked — discarding the real response entirely.

- Fix: both classifiers now short-circuit to `permanent` when the body
  already parses as a well-formed GraphQL success response (top-level `data`
  key present, `.errors` already ruled out above) — before reaching the
  keyword scan. Same false-positive class the existing `429`-substring
  exclusion above it already guards against, just via payload content
  instead of an HTTP status code.
- Found and fixed live in the Credit Network Biz workspace (CRE-66);
  `ticket-planner`'s copy carried the identical latent bug though it was
  never exercised in the original repro.
- New regression tests in both `test-linear-api.sh` and
  `test-planner-linear-api.sh` cover a success body containing "timeout" and
  "temporary"/"rate.limit", plus (planner side) confirming a genuinely
  non-GraphQL-success body still classifies as transient.

## ticket-planner 0.8.2 (2026-09-01)

Closes #174 — a third Crosscheck check family, `planner-crosscheck-bypass.sh`.
An August 31 audit of all seven existing initiatives found the planner
reasons forward from "what shall we build" and never asks "what already
exists that contradicts it": a pre-existing writer of the same guarded data
can silently defeat an epic's central guarantee while every spec in the set
stays internally correct.

- New: `planner_crosscheck_bypass_sweep` — for every spec paragraph that
  both names a backtick-quoted resource and matches a guard-declaration
  phrase ("derived from", "never overwritten", "hand-set", "only ... may",
  "must be audited/locked"), searches `REPOS_ROOT` for other file:line sites
  naming that resource on a line that looks like a write or definition site,
  excluding every file already cited anywhere in the spec set. Code:
  `BYPASS_PATH_UNADDRESSED` (blocking). True cross-runtime concept matching
  (the audit's `buildStorageKey` / `_build_classified_key` example — two
  functions with no shared name) needs an LLM; this is the bounded,
  deterministic slice of it, same tradeoff `planner-crosscheck-propagation.sh`
  already makes for term-only prose.
- New: `planner_crosscheck_discovery_gap` — a discovery.md self-declared
  exploration limitation ("quick-scan", "did not trace", "not explored",
  "assumed", ...) must have its substance recorded in proposal.md's Out of
  Scope section, or later phases reason confidently over a region the
  pipeline itself flagged as unexamined. Code: `DISCOVERY_GAP_UNRESOLVED`
  (warn) — a declared gap is a prompt for human judgment, not by itself
  proof of a defect.
- Changed: `planner-crosscheck.sh` wires the new family into
  `planner_crosscheck_run` alongside citation and propagation, and adds
  `DISCOVERY_GAP_UNRESOLVED` to `PLANNER_CROSSCHECK_WARN_CODES`.
- New test: `lib/tests/test-planner-crosscheck-bypass.sh` (11 assertions).

#175 (cross-initiative contract checking) remains separate and unimplemented.

## ticket-auto-pipeline 0.29.6 (2026-09-01)

Closes #186 — `gate-check.sh`'s entry gate had two false-hold bugs, both
found live while running CRE-22 (a complex, build-only, manual-autonomy
ticket) through the pipeline.

- **Manual-mode complex tickets could never clear the entry gate.**
  `_gate_entry`'s Check 3 ("complex tickets are always held")
  unconditionally returned before Check 4 — the check specifically
  designed to override the hold once a human approves in Linear
  (`approved` label + `Ready` state) — ever ran, but Check 4 only fires
  for `autonomy=manual`. Check 2.8b already handled the equivalent case
  for `auto`/`semi-auto`; its own comment ("manual has its own check at
  Check 4") described intent the code never implemented. Added Check
  2.8c, evaluated before Check 3, mirroring 2.8b for manual autonomy.
- **Build-only/API-only tickets could be held forever by an
  unsatisfiable nav-path critique finding.** The critique-plan
  cross-validation block ran unconditionally, unlike the mode-aware
  `missing_count` check just above it, which correctly skips
  browser-only prerequisites (nav path, test user) for tickets with no
  UI. A critique correctly flagging "no navigation path" on a
  build-only ticket held it indefinitely, since no plan can supply a
  navigation path that doesn't exist. Gated the whole block on
  `_ticket_mode = browser`.
- 3 new tests in `test-gate-check.sh`: manual+complex+approved passes,
  manual+complex+unapproved still holds (regression guard), and
  build-only cross-validation is skipped.

## ticket-auto-pipeline 0.29.5 (2026-09-01)

Closes #181 — prescan docs for repos outside a ticket's own scope sat
permanently `decayed`/`missing`, because nothing proactively refreshed
them independent of ticket dispatch. `/ticket-prescan` (bare, no repo
argument) already walks every repo under `REPOS_ROOT` and refreshes
anything non-fresh — but the only thing that ever invoked it that way
was `ticket-auto`'s per-ticket "Prescan gate", competing with that
ticket's own budget rather than running on a standing schedule.

- Added `lib/prescan-sweep.sh`: a zero-LLM, zero-Agent-spawn freshness
  sweep. Enumerates every repo under `REPOS_ROOT` the same way the
  per-ticket safety net does, runs `prescan-check.sh` on each, and
  reports counts by status plus a `needs_refresh` list (`--format
  text|json`). Exit 0 all fresh, 1 refresh needed, 2 on error.
- Documented (`skills/ticket-prescan/SKILL.md`) how to schedule bare
  `/ticket-prescan` runs (via the `schedule` skill or cron) decoupled
  from ticket dispatch, gated behind `prescan-sweep.sh` so a scheduled
  run that finds nothing stale never has to spawn a Claude session.
- 9 new tests in `test-prescan-sweep.sh` covering status counting, the
  `needs_refresh` list, both output formats, and error paths.

## ticket-auto-pipeline 0.29.4 (2026-09-01)

Closes #177 — `/ticket-retro` could not see `ticket-planner` runs at all.
`retro.sh`'s directory-mode log discovery was hardcoded to ticket-auto's
`./logs/*-pipeline.log` shape; the planner's `state.log` lives at a
different root (`${REPOS_ROOT}/.ticket-auto/initiatives/{INIT_ID}/state.log`),
under a fixed filename, keyed by initiative id rather than a `-pipeline.log`
stem.

- Fixed (ticket-auto-pipeline): `retro.sh` now discovers both log sources in
  `--window` mode — ticket-auto's `./logs/*-pipeline.log` and the planner's
  `${REPOS_ROOT}/.ticket-auto/initiatives/*/state.log` — tagging each
  discovered log with its source and reporting per-source
  scanned/skipped/with_failures counts in a new `logs_by_source` JSON field.
  Guarded on `PLANNER_INITIATIVES_DIR` existing, so a host with no planner
  runs (or `REPOS_ROOT` unset) sees byte-identical ticket-auto-only
  behaviour.
- Complexity-prediction accuracy (declared vs. actual) stays ticket-auto-only
  — planner initiatives have no `notes.md` score or outcome label, so
  planner-sourced logs are excluded from `complexity_predictions` rather
  than padding it with nulls. The planner's analogous quality signal
  (Crosscheck finding rate) is already reported via `crosscheck_*_total`.
- Cursor dedup (`retro-cursor.json`) works unmodified across both sources:
  ticket-auto ids (`CRE-47`) and planner initiative ids (`INIT-...`) are
  disjoint namespaces by construction, so a flat ticket-id key already
  dedupes each source independently.
- Added six planner Crosscheck codes (`CITATION_UNRESOLVED`,
  `CITATION_LINE_OUT_OF_RANGE`, `CITATION_SYMBOL_MISMATCH`,
  `RESOLUTION_NOT_PROPAGATED`, `FORWARD_REF_UNFULFILLED`,
  `CARVE_SCOPE_LOST`) to `ticket-retro/SKILL.md`'s code→skill-file mapping
  and per-code templates, so a proposal generated from a planner finding
  names `ticket-planner/lib/...` files as implicated — not a
  `ticket-auto-pipeline` skill.
- Added `ticket-auto-pipeline/lib/tests/test-retro-planner-source.sh` (6
  tests) covering multi-source discovery, per-source counts, cursor dedup,
  and ticket-auto-only backward compatibility.

## ticket-planner 0.8.1 / ticket-auto-pipeline 0.29.3 (2026-09-01)

Closes out the two remaining acceptance criteria on #176 that 0.8.0 left
open: the retro histogram claim was unverified, and `status` mode didn't
surface Crosscheck findings at all.

- Fixed (ticket-auto-pipeline): `retro.sh`'s failure-histogram parser
  bucketed every `META|crosscheck|fail` line under a single `"crosscheck"`
  key (it used `$step` as the bucket, the same generic path every other
  phase's fail line takes) instead of extracting the finding code the way
  it already does for `gate-stop`. Every distinct finding
  (`CITATION_UNRESOLVED`, `RESOLUTION_NOT_PROPAGATED`, ...) collapsed into
  one undifferentiated count — running retro directly against a planner
  `state.log`, as #176 AC2 asked, showed this immediately. Crosscheck now
  gets its own branch mirroring `gate-stop`'s, plus two new JSON fields,
  `crosscheck_blocking_total` and `crosscheck_warn_total`, so warn-level
  findings (`info <CODE> <message>`) are counted separately and never land
  in the blocking histogram (AC4). New test:
  `lib/tests/test-retro-crosscheck.sh`.
- New (ticket-planner): `planner_crosscheck_findings_summary
  <initiative_id>` in `lib/planner-crosscheck.sh` — reads recorded
  `META|crosscheck` entries back for `status` mode (#176 AC5), one
  `<count> <blocking|warn> <CODE>` line per distinct code plus a `TOTAL:`
  line. Scoped to the most recent Crosscheck attempt only (everything since
  the last `Crosscheck|check|start` marker) — state.log is append-only, so
  without that scoping a finding fixed by an earlier `resume` would report
  as outstanding forever.
- Changed: `SKILL.md` status mode now calls the new summary function and
  reports a "Crosscheck findings" section when the most recent attempt left
  any.

## ticket-planner 0.8.0 (2026-09-01)

Crosscheck lands as phase 7 of the planner's state machine, between Consensus
and Epic Gen — the last artifact-only phase, and the first point anything
compares the settled artifacts against each other and the live repo rather
than validating one file at a time. It wires in the two deterministic linters
built in 0.7.2/0.7.3 (citation resolution + precedent grep, and cross-ticket
propagation), which existed but had no call site (#178, closing out #176 for
the two check families that are implemented; #174/#175 remain separate,
unimplemented issues).

- New: `lib/planner-crosscheck.sh` — `planner_crosscheck_run <initiative_id>`
  runs both linters, writes every finding to state.log as
  `META|crosscheck|fail|<CODE> <message>` (the shape `ticket-retro`'s
  failure-histogram parser already reads, once #177 points it at planner
  logs), and writes the phase's own `Crosscheck|check|{start,done,fail}`
  progress markers.
- Changed: `planner_phase_sequence` gains `Crosscheck` between `Consensus`
  and `EpicGen` (9 phases → 10). `PLANNER_DRY_RUN_PHASE` and
  `PLANNER_CREATE_GATE_PHASE` move from `Consensus` to `Crosscheck` — `plan`
  now runs Crosscheck unconditionally (it's artifact-only, so authorization
  doesn't gate it) before stopping at the create-gate boundary.
  `planner_position_derive`, the retry budget, and `--until` validation need
  no changes — they're all derived from `planner_phase_sequence`.
- Changed: Crosscheck is dispatched as plain bash from SKILL.md's dispatch
  loop, not an Agent spawn — the only phase where that's true. A blocking
  finding stops the loop immediately (not folded into the phase-retry
  budget): the check is deterministic, so re-running it against unedited
  artifacts can't produce a different answer. Fixing the cited artifact and
  running `resume` re-runs Crosscheck and proceeds once clean.
- Docs: every phase-count/phase-sequence reference across the plugin
  (`CLAUDE.md` ×2, `SKILL.md`, `plugin-overview.md`, `docs/ticket-planner.md`,
  `state-log-format.md`, both `README.md`s, `plugin.json`,
  `marketplace.json`) updated 9→10 phases together, to avoid the "12-phase
  vs 9-phase" doc-drift bug class from the 0.21.2 entry below.

## fleet-controller 0.7.0 (2026-08-19)

`fleet_dispatch_initiative` becomes the single repeatable campaign command:
every invocation reconciles the epic's children (resume dead pipelines),
enqueues the next wave, and reports what it did. Fixes the four root causes
that made campaigns stall after a killed worker: unreachable reconcile
(startup-only), kill-poisoned classification, a dead-log capacity jam, and a
stop-file that pinned nothing.

- New: dispatch runs a campaign reconcile (Step 1.75) before child
  enumeration — `fleet_reconcile_orphans` scoped to ALL of the epic's
  children via new `FLEET_RECONCILE_TIDS` (space-separated scope; unset =
  the startup path's global scan), re-enqueueing incomplete pipelines with
  reason `campaign-resume from {epic}` (`FLEET_RECONCILE_EPIC`).
  `FLEET_RECONCILE_DRY_RUN` previews would-resume/would-dead-letter without
  writing. Generation resolution and the `FLEET_MAX_RESTARTS` cap are the
  existing mechanisms — no second counting scheme.
- Changed: `fleet_ticket_terminal_state` classifies a
  `stopped: fleet-kill` outcome as `incomplete` (kill = pause, stop-file
  pin = stop) unless the log carries a `|META|gate-stop|fail|` line
  (structural stop must not resume). Ships together with the stop-pinning
  fix — the pin is the load-bearing guard.
- Changed: capacity is live-only. `_active_pipeline_count` counts a
  no-outcome pipeline log only when its worker is pgrep-live or
  run-registry-alive; dispatch additionally reserves slots for the epic's
  own pending queue entries (`_fleet_queued_count_for_epic`). The monitor
  loop's consume path uses the same helper — fleetd and the monitor agree
  on capacity. A dead log no longer jams a campaign.
- Changed: `fleet_stop_initiative` resolves the epic's children from
  Linear, purges queue entries by reason
  (`planned-dispatch|campaign-resume from {epic}`) OR child tid, kills
  workers matching the same alternation, and pins every child whose
  pipeline log classifies incomplete — a stop with an empty queue and no
  live workers now pins its mid-flight children (the `tickets: []` gap).
  A children-query failure degrades with a warning, never aborts the stop.
- New: dispatch reports per-tid `  resumed {tid}` / `  blocked {tid}` /
  `  enqueued {tid}` lines and a summary last line
  (`fleet_dispatch: resumed N | blocked N | enqueued N ticket(s) for
  {epic}`; dry-run variant). `POST /dispatch` responses gain `resumed` and
  `blocked` arrays; `GET /epics` attributes `campaign-resume`-reasoned
  entries to their epic.
- Changed: fleetd's `_consume_queue_locked` stale-entry check now uses
  `_log_reached_terminal`, the Python mirror of the resume-relevant bash
  classification rules — the raw `|META|outcome|` grep would have dropped
  the campaign-resume entries. Both sides cross-reference each other.

## fleet-controller 0.6.0 (2026-08-18)

fleetd grows an on-demand HTTP control/query surface, an epic-scoped stop
lifecycle, and per-worker live status.

- New: HTTP API on the existing loopback server — `POST /dispatch` (scoped
  dispatch of one epic against the running daemon, independent of
  `FLEET_AUTO_DISPATCH`; reuses `fleet_dispatch_initiative`, so validation
  and idempotency are identical to the skill path, and spawns immediately
  rather than waiting for the poll cycle), `POST /stop` (epic-scoped stop:
  purge queue, escalate-kill workers, write stop-file), `GET /workers` and
  `GET /workers/<tid>` (live phase/anomalies/tokens/confidence per worker),
  `GET /queue` (entries + malformed lines), `GET /epics` (state-dir
  derivation — stopped/queued/running, no Linear calls). `GET /health`
  shape is unchanged and now documented. A single `threading.RLock`
  serializes all state mutation between the HTTP thread and the main loop.
- New: `fleet_stop_initiative` — the single stop implementation (skill
  `stop` subcommand and `POST /stop` both call it; works with fleetd down).
  Writes `stop-{epic}.json` pinning stopped tickets; every dispatch trigger
  path early-exits for a stopped epic, startup reconciliation skips pinned
  tickets, and only an explicit resume (`--resume` / `"resume": true`)
  clears it — dispatch is the single start/resume/un-stop entry point.
- New: epic-scoped dispatch flock (`{queue}.{epic}.dispatch.lock`) closes
  the check-then-append race between concurrent dispatchers (skill vs. HTTP
  vs. auto-sweep); `FLEET_DISPATCH_LOCK_TIMEOUT` (default 5).
- New: `FLEET_AUTO_DISPATCH` is a documented `fleet-config.sh` flag
  (default `false`, idle-until-invoked — behavior unchanged, now explicit).
- New: detection-cycle per-ticket results (phase, anomalies) are merged
  into live worker records instead of discarded — the previously-dead
  `ChildTable.update_phase` is now wired, with an `update_anomalies`
  sibling. Tokens are summed from `META|tokens` entries at query time;
  `confidence_predicted` is parsed once from the Planner Context block
  (cached), `confidence_actual` stays explicit `null` until the
  `META|planner-feedback` entry exists.
- New: `detect_initiative_dispatch` findings name an epic's stop-file when
  one is present, so a stopped epic is visible on the dashboard, not just
  on disk.

## fleet-controller 0.5.0 (2026-08-18)

`fleetd` worker spawn command is now configurable, plus a new environment
check skill.

- New: `CLAUDE_CMD` env var — a full shell-style command line (e.g.
  `claude-deepseek 2 --bypass`) that replaces the bare worker binary name.
  Takes precedence over the existing `CLAUDE_BIN`; the `-p '/ticket-auto
  {tid} --auto --from-planned'` invocation is always appended after it.
- Fix: `Supervisor._claude_bin` was set from the `claude_bin` constructor
  arg / `CLAUDE_BIN` env var but never threaded through to `spawn_worker` —
  it had no effect since the class was introduced. Now wired through
  `_consume_queue` alongside the new `_claude_cmd`.
- New: `/fleet-env-check` skill + `lib/fleet-env-check.sh` — validates
  `LINEAR_API_KEY`, `REPOS_ROOT`, `GITHUB_PERSONAL_ACCESS_TOKEN`/`GH_TOKEN`
  (only required when `FLEET_EPIC_AUTO_PR=true`), the fleetd worker spawn
  command (surfaces a missing `CLAUDE_CMD`/`CLAUDE_BIN` binary before
  fleetd hits it as a silent per-spawn `OSError`), and `jq`/`git`/`python3`/`gh`
  presence. Same pipe-delimited contract as ticket-auto-pipeline's
  `env-check.sh`, but scoped to fleet-controller's much smaller surface —
  no hooks/spawn-permission/UAT_URL checks. Masks secret values to `****` +
  last 4 chars rather than echoing them in full.

## ticket-auto-pipeline 0.26.0 · fleet-controller 0.4.0 (2026-08-17)

`fleetd` process supervision hardening plus two epic-branch correctness fixes.

- New: `fleet-reconcile.sh` — startup orphan reconciliation. Classifies every
  ticket with a pipeline log using the log alone (no Linear/gh calls) and
  re-enqueues tickets whose worker died while `fleetd` itself was down, so a
  controller crash no longer silently ends the run.
- New: `fleet-controller/systemd/fleetd.service` and
  `docs/process-supervision.md` — `fleetd` is externally supervised
  (`Restart=always`), not self-supervised; the existing single-instance
  `flock` guard prevents a supervisor restart from racing a still-shutting-down
  instance into a second concurrent supervisor.
- Fix: generation continuity survives registry-entry deletion. A dead or
  unverifiable worker's generation is preserved to `{tid}-last-generation`
  before its registry entry is deleted, so a reconciled re-spawn continues the
  generation sequence instead of restarting at 1.
- Fix: the spawn-queue rewrite in `fleetd` is now serialized with the same
  `flock` sidecar the bash dispatch-append path uses — a dispatch append
  landing between `fleetd`'s read and its rename was previously silently lost.
- Fix: `_fleet_scan_initiative_dispatch` now threads the workspace through to
  dispatch, so auto-dispatched spawn-queue entries resolve to the durable path
  `fleetd` actually reads instead of a CWD-relative one; also drops a stray
  epic Linear-state filter that made `state:execution` epics invisible to
  detection.
- Fix (`ticket-auto-pipeline`): epic-directive branch resolution was setting
  the base branch to the directive's `Base` instead of its `Branch` —
  children were not actually branching off / PR'ing into the shared epic
  branch as designed.
- Fix (`ticket-auto-pipeline`): `epic_branch_children_done` counted
  non-planned children toward the total, making epic readiness practically
  unreachable on epics with any unplanned future work.
- Chore: `fleet-controller/lib/config.sh` renamed to `fleet-config.sh` to
  avoid a collision with the SessionStart lib-sync step; `ticket-auto-pipeline`
  callers fall back to the old name for pre-rename installs.

## ticket-planner 0.4.0 · grill-me 0.1.0 (2026-07-26)

New `grill-me` plugin — a pre-work readiness gate that assesses business ideas
against profile-driven quality dimensions before any planning starts. The
ticket-planner gains an optional pre-flight gate that validates sealed intent
documents, making the planner refuse under-specified or tampered inputs before
creating any initiative state.

- New: `grill-me` plugin — profile-driven readiness assessment, deterministic
  bash scoring engine, interactive clarification question loop, and a
  cryptographic SHA-256 intent seal that makes tampering detectable.
- New: `product-idea` profile with 10 weighted dimensions, 3 qualitative flags
  (overscoped, conflicting_requirements, solution_masquerading_as_problem),
  configurable thresholds, and per-dimension evaluation probes.
- New: `planner-intent-gate.sh` — pre-flight gate that resolves `grill-seal.sh`
  through a three-level fallback (plugin cache → skills lib → relative path) and
  validates intent documents before `planner_state_init`. A tampered file, a
  missing seal, or a `do-not-proceed` verdict is a hard stop. No bundled copy
  of the verifier — a drifting duplicate would silently pass invalid seals.
- New: `PLANNER_REQUIRE_INTENT` (default `false`) — when `true`, raw idea strings
  are refused; the planner directs the user to `/grill-me`.
- Changed: Appraisal phase prompt now reads `${state_dir}/artifacts/intent.md`
  when present and treats it as authoritative for objective, scope, and criteria.
- Changed: ticket-planner 0.3.1 → 0.4.0.
- Tests: 55 new tests across 5 suites — profile validation (13), scoring engine
  (23), seal generation/verification (11), document rendering (5), and planner
  intent gate (14). Wired into `make test` via `test-grill` and
  `test-planner-intent-gate` targets.
- Fix: `planner-intent-gate.sh` carried file-scope `set -euo pipefail`, unlike
  every other sourceable file in `ticket-planner/lib/` — sourcing it into the
  router's shell silently turned on errexit there. A second leak in the same
  function unconditionally re-enabled errexit after an internal `set +e` probe,
  regardless of the caller's prior state; both now save/restore correctly.
- Fix: `_resolve_grill_seal`'s plugin-cache fallback assumed a non-versioned
  cache path that never matches the real marketplace-installed layout
  (`.../grill-me/{version}/lib/grill-seal.sh`), silently falling through to
  lower-priority resolution on every real install. Now mirrors
  `_resolve_branch_directive_checker`'s versioned-glob pattern exactly.
- Fix: `IDEA` derivation from `## Objective` in `ticket-planner`'s plan-mode
  step produced an empty idea for multi-line objectives, lowercase-starting
  prose, or the `_None specified_` placeholder, and its `|| echo "$path"`
  fallback was dead code (`head` always exits 0). Replaced with a full-section
  extraction that falls back on emptiness, not on exit status.
- Fix: `### Out of scope` rendered the `scope` dimension's `gap` field
  (assessment incompleteness) as if it were a stated exclusion. Added a
  `boundary` field to the assessment JSON contract for explicitly-stated
  exclusions; the renderer now sources `### Out of scope` from it.
- Fix: `## Open Gaps` rows were built by index-aligning the result's
  profile-ordered dimensions array against the assessment's array, which the
  scorer's own omission-coercion behavior guarantees can diverge in order and
  completeness — misattributing gap text across dimensions. Now looked up by
  dimension id.
- Docs: reconciled the `intent-document` openspec section-order requirement
  with the renderer, skill doc, and render test (all of which already agreed
  with each other) — only the spec had `Assumptions` ordered before
  `Risks`/`Edge Cases`.

## 0.21.2 (2026-07-25)

Documentation restructure — the root README covered install and configure but
never said what to type, and `fleet-controller` was listed in the marketplace
table with a link to a README that did not exist.

- Docs: root README rewritten as a high-level entry point — goal-indexed "which plugin do I need", ecosystem flow diagram, two-path first-run walkthrough, seven-phase run description, symptom-to-link troubleshooting table, and a documentation map indexing every doc by audience (previously only two of four plugin READMEs were linked at all).
- Docs: new `fleet-controller/README.md` — when the plugin is needed, dry-run-first quickstart, all five modes, the 12 detection engines, escalation path, `fleetd`, configuration reference, and migration off the deprecated `/ticket-fleet-controller`.
- Docs: `ticket-auto-pipeline/README.md` gains a Documentation map; it never linked its own `plugin-overview.md` or `docs/` index.
- Fix: `validate-linear-config.sh` path was wrong in three places — the script lives under `skills/ticket-flow/`, so the documented Configure step failed with "No such file". Replaced with the plugin-cache `find` idiom used elsewhere, since marketplace users have no clone.
- Fix: planner described as 12-phase in the root README and `marketplace.json` (listing merged-away phases such as Story Gen); actual is 9-phase per `plugin.json`, `SKILL.md`, and `CLAUDE.md`.
- Fix: "six phases" claim followed by a five-item diagram; actual is seven.
- Fix: `ticket-auto-pipeline` README taught the deprecated `/ticket-fleet-controller` commands; now points at the extracted plugin.
- Fix: duplicate `Crash recovery` heading silently broke anchor links — the troubleshooting one renamed to "Resuming an interrupted run".
- Chore: fleet-controller 0.3.1 → 0.3.2. `ticket-planner` intentionally unbumped — only its marketplace description changed, which is marketplace-level metadata, not plugin content.

## 0.21.1 (2026-07-25)

Release packaging for the shared epic-branch programme — 4 phases, 229 tasks,
4831 LOC across 46 files.

- Chore: patch bumps across three plugins for marketplace update detection — ticket-planner 0.3.0 → 0.3.1, fleet-controller 0.3.0 → 0.3.1.
- Docs: root README lists all 4 plugins (previously only `ticket-auto-pipeline`).
- Docs: root CLAUDE.md corrected — 12-phase → 9-phase planner, 11 → 12 detection engines; the engine count propagated across all CLAUDE.md and SKILL.md files.
- Docs: plugin descriptions gain epic branch, worktree, and Branch Directive mentions.

## 0.21.0 (2026-07-25)

Shared epic-branch programme, Phase 3 — epic branch lifecycle management.
fleet-controller 0.2.1 → 0.3.0.

- Feature: new `lib/epic-branch.sh` — `ensure_epic_branch` (create/push the directive-declared branch, idempotent), `epic_branch_sync` (merge base into epic; never rebases, never force-pushes), `epic_branch_children_done` (pure bash readiness check), `epic_branch_open_pr` (opens an integration PR, never auto-merges). All mutating paths gate behind `FLEET_DRY_RUN`.
- Feature: `fleet-dispatch.sh` fetches epic description in GraphQL, enforces an epic-branch precondition before enqueue, and syncs per cycle behind the `FLEET_EPIC_BRANCH_SYNC` gate.
- Feature: 12th detection engine `_fleet_scan_epic_branch_ready` registered in `fleet_detect_all` (D-12, severity 0–1).
- Feature: `fleet-monitor.sh` runs `worktree_gc` each cycle (non-fatal), closing a Phase 2 gap.
- Feature: `INTEGRATION_PR_GUARD` added before auto-merge squash; new config `FLEET_EPIC_BRANCH_SYNC` (default true) and `FLEET_EPIC_AUTO_PR` (default false).
- Test: 20 tests using an origin fixture and `gh` function mocks; all 4 shared-branch programme suites wired into the Makefile.

## 0.20.0 (2026-07-25)

Shared epic-branch programme, Phase 2 — per-ticket git worktree isolation.
Replaces shared-clone checkout, fixing the concurrent-pipeline race where two
tickets on the same repo observed each other's branches and uncommitted changes.

- Feature: `lib/spawn-helper.sh` gains `WORKTREE_ROOT` transport (param parser, heredoc placeholder, sed replacement). 60/60 tests pass.
- Feature: 5 skills migrated to worktrees — `ticket-implement` (`ensure_worktree` replaces cd+checkout+pull+checkout-b), `ticket-verify` (`gh pr list/create` use the worktree path), `ticket-document` (git diff/log and branch detection via worktree), `ticket-pr-review` (diff and conflict check in worktree), `ticket-auto` (`release_worktree` in STEP_6, non-fatal, after document).
- Chore: audit clean — 0 `cd {repo-path}`, 0 literal `develop`, `REPOS_ROOT` confined to prescan loops.
- Docs: 3 sharp edges recorded — worktree isolation is files-only (ports, databases, and seeded test state still collide), minimum git 2.17 for `git worktree remove`, and no migration needed for pre-existing branches.
- Known gap: 5 verification tasks deferred (end-to-end, concurrency, crash-resume, wrong-branch guard, `release_worktree` confirmation) — all require live Linear ticket runs.

## 0.18.0 (2026-07-24)

Planner integration, Part 7 — rollout, alignment, and a full determinism audit.
ticket-planner 0.2.0, fleet-controller 0.2.1.

- Docs: new `docs/rollout-plan.md` — 8-phase sequence with gating criteria and rollback procedures.
- Docs: new `docs/planner-state-alignment.md` — planner-to-ticket-auto state mapping, label bridge, confidence flow.
- Docs: new `docs/determinism-audit-2026-07-24.md` — full-system audit across all 7 parts; **0 candidates found for further bash migration**.
- Docs: root CLAUDE.md updated to the 4-plugin ecosystem architecture with a determinism boundary diagram.
- Test: new `test-handoff-e2e.sh` — 16 end-to-end integration tests with a mocked Linear API (planned ticket validation, depth mismatch, blocked-by resolution, concurrency, unplanned isolation).

## 0.17.0 (2026-07-24)

Exploration depth levels — Planner Context Schema-Version 2.

- Feature: `planned-ticket-check.sh` supports Schema-Version 2 with 5 optional exploration fields (Exploration Depth, Code Paths Traced, API Contracts Analyzed, Alternative Approaches, Open Questions). `SCHEMA_KNOWN_MAX` bumped to 2, forward-compatible with future versions.
- Feature: Exploration Depth enum validation (`quick-scan`/`standard`/`deep`) and Code Paths Traced format validation (`symbol:file`).
- Feature: `check_exploration_depth_mismatch()` detects quick-scan-on-complex tickets; surfaced in `gate-check.sh` as a **soft signal that warns but never blocks**.
- Feature: `planned-feedback-write.sh` computes `exploration_depth_actual`, `missed_symbols`, and `false_traces` from the diff versus traced paths; `fleet-feedback.sh` aggregates `exploration_accuracy` per initiative.
- Docs: appraise depth-consumption guidance (deep → trust traced paths, standard → supplement with targeted grep, quick-scan → full investigation). New `exploration-depth-levels.md` and `discovery-phase-spec.md`.
- Test: 9 new cases (5 V2 validation, 4 depth mismatch); all 29 pass, shfmt clean.

## 0.16.1 (2026-07-22)

Resolves 7 GitHub issues (#97–#103), including a P0 that broke `flow.sh` entirely.

- Fix (P0, #97): `linear-api.sh` removed `429` from the transient-keyword regex. UUID substrings (e.g. `dd816776-4ce4-429c-ad38`) triggered false-positive transient classification on every labels/states query, breaking `flow.sh`. HTTP 429 is already caught by the status-code check and GraphQL rate-limit errors by the `.errors` block.
- Fix (P1, #98): `gate-check.sh` allows complex + auto/semi-auto + approved to bypass the unconditional complex hold — a human approval label now auto-approves complex tickets in non-manual modes.
- Fix (P2, #99): `gate-check.sh` accepts both `✓` and `Y` in the verification plan Verifiable column; agents write ASCII `Y` but the grep required the Unicode mark.
- Fix (P2, #100): `gate-check.sh` accepts openspec directories as artifacts — `[ -f ]` returned false for directories, causing `EXEC_NO_ARTIFACT` false positives on every openspec ticket.
- Fix (P2, #102): `gate-check.sh` decouples the verification check from `critique_score`, preventing false holds on tickets with neither a verification plan section nor a critique.
- Fix (P2, #101): `spawn-helper.sh` sources `capture-transcript.sh` in `spawn_capture` when `capture_agent_result` is not loaded.

## 0.16.0 (2026-07-21)

- Docs: reconciled the ticket-planner tracker against shipped code. Parts 4 and 5 were marked TODO with 0 tasks while the fleet-side code had shipped on 2026-07-15.
- Docs: recorded 3 remaining gaps at the time — `--from-planned` flag, feedback writer, detection-to-dispatch actuation.
- Docs: noted fleetd-supervisor-daemon complete (PR #104, 58/58 tasks).

## 0.15.1 (2026-07-14)

- Feature: `ticket-retro` gains `--post-to-github` — a deterministic GitHub issue pipeline. New `lib/github-issues.sh` (4 functions wrapping the `gh` CLI with heartbeat instrumentation) and `lib/github-issue-retro.sh` (state file I/O, severity mapping, threshold check, create-vs-comment decisions — all mechanics in bash, content from AI).
- Feature: single `lib/github-issue-body.template.md` with `{PLACEHOLDER}` variables for consistent issue formatting; the SessionStart hook copies `*.template.md` to `lib/`.
- Feature: 3 new config constants — `GITHUB_ISSUE_REPO`, `GITHUB_ISSUE_STALE_DAYS`, `GITHUB_ISSUE_MAX_COMMENT_SIZE`.
- Design: deduplication via a local JSON state file, not GitHub labels. Graceful degradation — `gh` unavailable warns and skips, and the proposal is still written. Fleet-controller deliberately excluded as an architectural boundary.
- Test: 21 unit tests with a mocked `gh` CLI.

## 0.15.0 (2026-07-14)

Template selection, body validation, and the artifact plane for planned tickets.

- Feature: `lib/template-select.sh` — deterministic type-to-template resolution (`bug`/`feature`/`improvement`/`security`/`chore`, with `refactor` aliased to improvement).
- Feature: `lib/planner-artifacts.sh` — resolves the shared plane path `REPOS_ROOT/.ticket-auto/initiatives/{INIT}/tickets/{TID}/planner/`.
- Feature: `lib/planned-ticket-body-check.sh` — validates required body sections per type (universal: AC / Test User / Scope; bug adds Repro + Test Data; feature and improvement add Nav Path).
- Feature: two new gate-stops in `gate-check.sh` Check 2.7 — `NO_TEMPLATE_FOR_TYPE` and `PLANNED_BODY_INCOMPLETE`.
- Refactor: `planned-ticket-check.sh` exports the canonical `_extract_planner_context_block` as a single source of truth, deduped from `appraise-fast-path.sh`.
- Feature: `state-machine.json` registers Type labels (bug/feature/improvement/security/chore) and corrects the `pre-approved` description. New `templates/chore.md`.
- Feature: `setup.sh` seeds `context.md` from the plane's `body.md` on planned tickets; `ticket-appraise-exec` reuses `planner/proposal.md` when present; `ticket-verify` prefers the plane-seeded `context.md` over the Linear description.
- Test: 4 new suites (40 tests); all 120 existing plus new tests pass, lint and fmt-check clean.

## 0.14.3 (2026-07-08)

Appraise fast-path for planned tickets — Phase 2 of ticket-planner enrichment.
When a ticket carries the `planned` label and a valid `## Planner Context`
block, appraise skips the complexity sweep, prior art search, and codebase
investigation, using the planner's pre-computed metadata instead.

- Feature: `lib/appraise-fast-path.sh` — deterministic eligibility check, field extraction, strategy-to-complexity mapping (Conservative → simple; Balanced/Innovative → complex), and printf-based `notes.md` generation.
- Feature: SKILL.md Step 1.3 dispatches at bash level via `fast_path_action()`, replacing an LLM-interpreted decision table.
- Fix (post-review hardening): heredoc replaced with printf as defense-in-depth against shell injection; delegation to `planned-ticket-check.sh` helpers eliminates duplicated sed/awk; `unset_fast_path_vars()` prevents stale variable leaks across invocations; case catch-all added for unexpected validator exit codes.
- Test: 20 unit tests, wired into Makefile discovery.

## 0.14.2 (2026-07-08)

- Chore: version bump only, no functional change.

## 0.14.1 (2026-07-07)

Fleet controller extracted from `ticket-auto-pipeline/lib/` into a standalone
top-level `fleet-controller/` plugin (v0.1.0). Fleet sits architecturally above
both ticket-planner and ticket-auto as the parent orchestrator — the extraction
makes that explicit.

- **BREAKING (internal):** fleet lib scripts and the skill move to a new plugin namespace. The runtime skill path changes from `/ticket-auto-pipeline:ticket-fleet-controller` to `/fleet-controller:fleet-controller`. A deprecated forwarder remains for one release cycle.
- Feature: new plugin ships 6 lib scripts, 8 test files, 122 tests.
- Feature: 3 new detection engines — `detect_planner_feedback`, `detect_blocked_by`, `detect_initiative_dispatch` (11 total, up from 8).
- Feature: `fleet-dispatch.sh` — initiative epic to spawn queue dispatch with blocked-by resolution and `FLEET_MAX_CONCURRENT` enforcement.
- Feature: `fleet-feedback.sh` — `META|planner-feedback` aggregation grouped by initiative, structured JSON with confidence drift tracking.
- Feature: `fleet-monitor.sh` integrates spawn queue consumption into the monitor loop; `fleet-dashboard.sh` adds fleet-wide detector rows to terminal and markdown output.
- Chore: removed 4 fleet scripts and 4 tests from `ticket-auto-pipeline/lib/`.

## 0.14.0 (2026-07-06)

Closes 32+ integrity defects across prescan, router, pipeline phases, and
observability. **This is the release that shipped the work described in the
0.12.13 and 0.13.0 entries below** — `plugin.json` went from 0.12.12 straight to
0.14.0 in this commit.

- Fix: prescan — gitnexus indexing gaps, corpus-build failures, fan-out issues.
- Fix: router hardening, 14 fixes — 4 P0 (auto-merge dead code, retro firing every run, silent `flow.sh` skip, loop dedup suppression) and 5 P1 routing/counting integrity bugs.
- Feature: pipeline integrity Phase 1 — `return-completeness-check.sh` (warn-only, openspec-scoped); Section 2 — `simple-fix.md` Completion Checklist gate; Phase 3 — CORRECTIONS back-feed library with 3 consumers and round-trip tests; Phase 4 — prescan title fix via `meta.json` `doc_titles`.
- Fix: ticket-auto integrity hardening, 18 defects across 9 increments (A–I) — EXEC artifact-type token closeout (`exec|done|` → `create-artifact|done|`); router grep fixes and `VERIFY_ATTEMPTS` semantics; `gate-check.sh` `set -e` fix; `state-machine.json` unified to a single source with the root copy deleted; `flow.sh` from-precondition guard (warn-only `ILLEGAL_TRANSITION`); `linear-api.sh`/`flow.sh` robustness (429 retry, empty-200, lock path); outcome-label grep fix and `corrections-parse.sh` flock concurrency; loop-counter freeze fix hard-requiring `VERDICT=`/`cycle#N`; test and doc hygiene.

## 0.13.0 (2026-07-05)

Pipeline integrity, Phase 1 — closes the "agent self-reports done with zero
independent check" hole for the highest-value case: an implement agent claims
`done` while its openspec `tasks.md` still has unchecked boxes. Ships
warn-only, per the `openspec/changes/pipeline-integrity` design — it never
halts the pipeline in this phase; it only measures.

- Feature: new `lib/return-completeness-check.sh` — deterministic bash gate (0 complete / 1 incomplete / 2 error) that counts unchecked `- [ ]` boxes in a ticket's openspec `tasks.md`, resolved by searching `REPOS_ROOT` for the matching change directory (or via `--tasks-file` directly).
- Feature: `ticket-auto`'s STEP_4 (Implement) now runs this gate between `spawn_capture` and `spawn_agent_post`, scoped to openspec tickets only (`{ARTIFACT_TYPE}=openspec`) — simple-fix tickets are ungated in this phase (decision D1).
- Feature: a mismatch logs `|META|gate-warn|info|RETURN_INCOMPLETE — ...` — a new channel distinct from `gate-stop`, so `fleet-detect.sh` never escalates a warn-only mismatch to a human-must-resolve severity.
- Feature: `retro.sh` gains a `GATE_WARN_TOTAL` counter (and `{GATE_WARN_TOTAL}` in the `ticket-retro` report), separate from `GATE_STOP_TOTAL`, so the false-positive rate can be measured before any future flip to enforce mode. New `templates/RETURN_INCOMPLETE.md` investigation guide.
- Documented (not yet enforced): the D3 hard contract — once enforce mode ships (Phase 2), the router MUST call `spawn_agent_post RESULT=fail` on any non-zero gate exit, mirroring `gate-check.sh`'s existing contract.
- Test: added `lib/tests/test-return-completeness.sh` (6 cases: all-checked, unchecked, multi-unchecked count, missing tasks.md, `--tasks-file` bypass, unchecked-item listing), wired into the CI `Makefile`.

## 0.12.13 (2026-07-05)

Router hardening — `ticket-auto`'s thin dispatch router and `detect-resume.sh` coupled
deterministic greps to unspecified LLM free-text/emoji output in several places; this
release closes those gaps (14 findings, Increments A–F of the router-hardening plan).

- Fix: `detect-resume.sh` `VERIFY_ATTEMPTS` now counts only terminal `|VERIFY|verify|(done|fail)|` lines instead of any `|VERIFY|*|fail|` sub-step line — a pre-flight hiccup no longer double-counts a verify attempt. (R6)
- Fix: `MAINTENANCE_FROM` extraction now excludes `|MAINTENANCE|prescan|` lines — the auto-invoked prescan gate no longer gets mistaken for a resumable wiki-maintenance sub-step. (R7)
- Fix: preflight team-resolution distinguishes a failed Linear teams query from a genuine multi-team result, instead of reporting "multiple teams" on any query failure. (R14)
- Fix: `implement-complete`'s `flow.sh` resolution now falls back to the plugin-cache path (matching every other resolution site) and reports failure via `hb_retry` instead of silently swallowing it with `|| true` — plugin-cache-only installs no longer drift Linear state silently. (R3)
- Fix: prescan spawn success is now judged by grepping the captured `AGENT_RESULT` for the skill's completion marker, not by `spawn_capture`'s exit code (which is a log write and always succeeds). (R9)
- Fix: STEP_6's retro auto-trigger condition 2 now tests for positive success markers (`VERIFY|verify|done|PASS` + `PR-REVIEW|post-findings|done|Verdict: ✅`) instead of the absence of the outcome-write marker, which that same step wrote *after* the check ran — the retro agent no longer spawns on every clean run. (R2)
- Fix: `spawn_agent_post`'s done/fail idempotency guard is now tail-scoped (compares only the log's last line) instead of whole-file — loop phases (PR-review iteration, verify retry) now get a fresh terminal log line on every cycle instead of only the first. (R4)
- Feature: `spawn_agent_post` accepts an optional `VERDICT=<PASS|FAIL|OK|WARN|BLOCK>` parameter, prepended to `MSG` as a canonical token (`done|PASS — <text>`). `detect-resume.sh`'s STEP_4_6 routing and `ITERATION` counting now match these tokens instead of router prose / byte-exact emoji bytes. Documented in `pipeline-log-format.md#verdict-tokens`. (R5)
- Fix: added `VERIFY_LAST` resume hint — if the last terminal VERIFY event is a `fail` with no later `IMPLEMENT|implement|done`, the pipeline dispatches re-implement before re-verifying instead of re-running verify against the same unfixed code. (R8)
- Feature: auto-merge now reads the confirmed Linear outcome label via a new `META|outcome-label|info|<value>` line (written by `outcome-label-check.sh`) instead of the IMPLEMENT terminal line, which never carried the Smooth/Rough/Hard value. Auto-merge now fires in both `auto` and `semi-auto` autonomy modes (previously `semi-auto` only, and effectively dead code). (R1)
- Feature: STEP_5_5 (PR comment reconciliation) caps `PR_FEEDBACK_CYCLE` at 3, gate-stopping with `PR_FEEDBACK_EXHAUSTED` on a 4th round of new human comments; `pr-reconcile` now emits a `cycle#N` marker so the counter advances. (R10)
- Fix: the prescan freshness gate is skipped entirely when resuming at STEP_4 or later — crash recovery mid-implement/verify/PR-review/report no longer pays the per-repo freshness-check cost. (R11)
- Fix: the `META|autonomy` write is now guarded against a resume silently re-appending or switching modes — an explicit `META|mode-change|warn|` event is logged when a resume's `--mode` flag differs from the recorded autonomy. (R12)
- Fix: the tmux dashboard pane spawn now checks for an existing `dashboard.py $LOG_FILE` process before splitting a new pane — resuming a pipeline no longer stacks duplicate panes. (R13)
- Test: added ~70 new tests across `test-pipeline-phases.sh`, `test-detect-resume.sh` (new), `test-spawn-helper.sh`, and `test-outcome-label-check.sh` covering every fix above.
- Chore: `marketplace.json` version synced from 0.12.11 to 0.12.13 (had drifted behind `plugin.json` and `README.md`).

## 0.9.1 (2026-06-02)

- Fix: Fleet controller `_flow_mutex_held()` now uses `flock -n` on `./logs/.ticket-flow-{tid}.lock` instead of pidfile `kill -0` on `/tmp/ticket-auto-{tid}-flow.lock` — mutex check was dead code (wrong path, wrong primitive). (F1)
- Fix: Added 6th detector `detect_flow_failures` to fleet-detect.sh — scans heartbeat logs for `retry|flow-sh|fail` entries. 1 failure → WARN, 2+ → KILL. (F4)
- Fix: `fleet_restart_pipeline` now writes `META|fleet-restart-marker` to pipeline log instead of printing `RESTART_ELIGIBLE=` to stdout. Monitor loop updated to scan for markers and emit `ACTION:spawn-restart`. (F5)
- Fix: Heartbeat category `HB` now explicitly rejected in `hb_write` with diagnostic message. Added BASH_SOURCE caller validation warning. (Bug #1)
- Fix: `spawn_agent_pre` captures pinger/watchdog PIDs; `spawn_agent_post` reaps them via PID-targeted `wait` with 5-second timeout. Added stop-file existence check before spawn to close kill-during-spawn race window. (Bug #4, F10)
- Fix: Added `-c` compact flag to intermediate `jq -n` calls in `fleet_detect_all` (entry + summary JSON). Final output remains pretty-printed. (F2)
- Fix: `_last_field` now asserts `idx < 5` — fields 5+ require `_last_msg` to preserve embedded pipe characters. (F3)
- Fix: `fleet_kill_pipeline` guards against nonexistent pipeline logs — returns 1 instead of creating orphaned log directories. (F6)
- Fix: Severity capped at 2 (KILL) when `FLEET_AUTO_RESTART=false` — dashboard labels show "KILL (auto-restart off)" instead of misleading "RESTART". (F7)
- Fix: Added `FLEET_MAX_LOG_AGE_HOURS` config (empty default = no filter) — `fleet_detect_all` skips pipeline logs whose mtime exceeds threshold. (F8)
- Fix: `fleet-intervene.sh` now sources `heartbeat.sh` at file level with declare-guard pattern — `hb_decision` audit calls no longer silently skipped. (F9)
- Cleanup: Removed duplicate `LINEAR_API_KEY` + `chmod` block in `spawn-helper.sh` `spawn_write_env`. Removed duplicate test definitions and dispatcher registrations in `test-spawn-helper.sh`.
- Test: Added 24 new tests across `test-fleet-detect.sh`, `test-fleet-intervene.sh` (new), `test-heartbeat.sh`, and `test-spawn-helper.sh`. All existing tests pass.

## 0.9.0 (2026-06-02)

- Added: Ticket Fleet Controller — automated pipeline intervention with 5 detection engines (phase failures, stalls, zombies, loops, abandonment), severity-based escalation (WARN→KILL→KILL+RESTART), dry-run mode, health dashboard (terminal + markdown report), and three invocation modes (monitor, status, intervene).
- Added: `lib/fleet-detect.sh` (~300 lines) — detection engine with `detect_phase_failures`, `detect_stalls`, `detect_zombies`, `detect_loops`, `detect_abandoned`, `fleet_detect_all` aggregator, and diagnostic context extraction.
- Added: `lib/fleet-intervene.sh` (~150 lines) — intervention library with `fleet_kill_pipeline`, `fleet_restart_pipeline`, `fleet_can_restart`, `FLEET_DRY_RUN` guard, and flow.sh mutex awareness.
- Added: `lib/fleet-dashboard.sh` (~140 lines) — dashboard renderer with `fleet_render_dashboard` (terminal) and `fleet_write_report` (markdown).
- Added: `skills/ticket-fleet-controller/SKILL.md` — fleet controller skill with monitor, status, and intervene modes.
- Added: `lib/tests/test-fleet-detect.sh` — 32 unit tests for detection engine following existing pure-bash harness pattern.
- Added: 7 `FLEET_*` configuration variables to `lib/config.sh` with safe defaults (`FLEET_AUTO_RESTART` defaults to `false`).
- Added: `spawn_fleet_kill` function to `lib/spawn-helper.sh` — unified kill primitive touching both stop files with heartbeat audit.

## 0.8.1 (2026-06-02)

- Fix: Added missing comma after `version` field in `.claude-plugin/plugin.json` — JSON parse error `Expected '}'` prevented plugin installation.

## 0.7.10 (2026-06-02)

- Fix: `check_api_key` in `lib/linear-api.sh` now walks up from `$PWD` (max 3 levels) looking for `.env` containing `LINEAR_API_KEY=` — flow.sh invoked via `bash` from SKILL.md needs a fresh shell where the key is absent; `.env` walk-up provides automatic fallback without configuration changes.
- Fix: `lib/env-check.sh` now detects `LINEAR_API_KEY` from `$PROJECT_DIR/.env` in both `full` mode (pipe-delimited output) and `validate` mode (colored output) — emits `auto|(in .env)|.env` when key is read from `.env`, mirroring the existing `TICKET_AUTONOMY` pattern.
- Fix: `spawn_write_env` in `lib/spawn-helper.sh` now auto-appends `export LINEAR_API_KEY="${LINEAR_API_KEY}"` to the generated env file when the key is available — sub-agents can now access the Linear API directly without re-sourcing `.env`.
- Test: Added 8 new tests — 5 for `check_api_key` .env walk-up (current dir, parent dir, no key, key already set, wrong key), 1 for `env-check.sh` .env detection, 2 for `spawn_write_env` key propagation (key set, key unset). All 75 tests pass.

## 0.7.9 (2026-06-02)

- Fix: Added `>/dev/null 2>&1` to `hb_pinger_start` background subshell in `lib/heartbeat.sh` — the pinger inherited stdout from `$(spawn_agent_pre ...)` command substitution, causing bash to wait for ALL pipe writers to close before completing the substitution. This produced a 4+ minute delay on every agent spawn during WIL-39.
- Fix: Wired `spawn_write_env` into orchestrator Step 0.5 of `skills/ticket-auto/SKILL.md` — sub-agents now receive project context (`REPOS_ROOT`, `ISSUE_PREFIX`, `BE_SERVICES`, etc.) via `/tmp/ticket-auto-{ID}-env.sh`. Previously the function was defined but never called, so sub-agents operated without project context.
- Feature: Added optional `sleep_secs` parameter to `spawn_watchdog_start` (default 60s) — matches `hb_pinger_start` API pattern and enables testing without 60s delays.
- Test: Added 4 new tests — `test_pinger_no_stdout_output` (heartbeat), `test_watchdog_emits_heartbeats` (spawn-helper), `test_pre_prompt_includes_env_file_path` (spawn-helper), `test_pre_completes_when_env_file_missing` (spawn-helper). Total test count: 144 → 148.
- Test: Updated `hb_pinger_start` mock comment in `test-spawn-helper.sh` to cross-reference the real stdout isolation test in `test-heartbeat.sh`.

## 0.7.8 (2026-06-02)

- Fix: Swapped PR-REVIEW and MAINTENANCE phase order so documentation is generated after code review passes, preventing stale docs when review requests changes. Updated `detect-resume.sh` step table, `pipeline-log-format.md` documentation, and report table accordingly.
- Fix: Added heartbeat `phase-transition` events at all phase boundaries (START → APPRAISE, APPRAISE → REPRODUCE, REPRODUCE → EXEC, EXEC → GATE). Skipped phases emit transitions with "(skipped)" suffix.
- Feature: Added watchdog heartbeat (`spawn_watchdog_start`/`spawn_watchdog_stop` in `spawn-helper.sh`) that emits liveness signals every 60s during agent wait loops. Integrated into `spawn_agent_pre`/`spawn_agent_post`.
- Fix: Eliminated duplicate pipeline log entries by changing agent-written maintenance entries to use distinct step name `wiki-errata` instead of `maintenance`, preventing collision with `spawn_agent_post` phase bracket.
- Fix: Added guards on `META|title` and `META|artifact` emissions — title deferred until non-empty and non-"unknown", artifact deferred until path is absolute. Title emission uses at-most-once check.
- Test: Added 15 new tests across `test-pipeline-phases.sh` and `test-spawn-helper.sh` covering phase ordering, heartbeat transitions, watchdog behavior, log dedup, and metadata deferral.

## 0.7.6 (2026-06-02)

- Fix: removed `-u` (nounset) from `linear-api.sh` — Claude Code shell snapshots inject `ZSH_VERSION` references that trigger false-positive "unbound variable" errors; stderr pollution could contaminate `linear_graphql` JSON output
- Fix: added missing `-e` flags to multi-expression `sed` in `flow.sh` label substitution (line 102–104) — second expression was interpreted as a filename, blocking `human-approve` and `appraise-start` triggers
- Fix: added `"claimed"` to `removes` array in `state-machine.json` `human-approve` trigger — `claimed` and `approved` share the same Linear label group ("Flow"), causing Linear API to reject the mutation with "labelIds not exclusive child labels"

## 0.7.5 (2026-06-02)

- Fix: `spawn-helper.sh` now sources `heartbeat.sh` at load time — `hb_*` and `cl_write` calls were silently unresolved when `HB_LOG_FILE`/`CLAUDE_LOG_FILE` were set during real pipeline runs
- Fix: corrected `get_issue` return-value documentation and error-detection patterns in `ticket-auto/SKILL.md` and `lib/skill-preamble.md` — `get_issue()` returns the unwrapped issue object, not the raw `.data.issue` response; validation check changed from `jq -e '.data.issue'` to `jq -e '.id'`; jq extraction examples and live bug-label detection code updated accordingly

## 0.6.0 (2026-05-22)

- Feat: unit test suites for all 7 lib scripts (72 tests) — `linear-api.sh`, `env-check.sh`, `notes-parse.sh`, `ticket-dir.sh`, `heartbeat.sh`, `capture-transcript.sh`, `reconcile-comments.sh` — each with a self-contained test harness using `socat` for HTTP stubbing where needed
- Feat: ShellCheck linting across all 28 project shell scripts via `make lint`
- Feat: shfmt formatting enforcement via `make fmt-check` (CI-safe diff mode) and `make fmt` (local auto-fix)
- Feat: GitHub Actions CI workflow (`.github/workflows/test.yml`) — runs lint → format check → tests on push/PR to main; fails build on any non-zero exit
- Chore: `marketplace.json` version synced from 0.4.0 to 0.6.0 (missed 0.4.1, 0.5.0, 0.5.1, 0.5.2 bumps)

## 0.5.2 (2026-05-21)

- Feat: `-claude.log` visibility layer — a third log stream (`{TICKET-ID}-claude.log`) written by the orchestrator at each phase boundary; no 60-char MSG restriction. Carries handoff context before agent spawn, verbose done data after success, and diagnostic failure context (last heartbeat event, path existence) after failure. `cl_write`/`cl_init` helpers added to `lib/heartbeat.sh`; `CLAUDE_LOG_FILE` exported to all 10 agent spawn instructions for sub-agent access.
- Feat: pipeline verify guards — ticket-appraise pre-handoff completeness gate (checks `## Complexity` Score line and `## Initial Investigation` content before handing off to exec), ticket-setup post-script workspace verify (confirms `notes.md` and `context.md` exist after setup.sh), ticket-pr-iterate post-write section check (verifies `## PR Review #N` heading landed in the artifact), ticket-retro proposal file verify (confirms proposal file written before reporting success).

## 0.5.1 (2026-05-21)

- Fix: `flow.sh`, `validate-linear-config.sh`, `detect-resume.sh`, and `setup.sh` all used `$SCRIPT_DIR/../../lib/` to source shared libraries — this path breaks when skills are installed as symlinks (resolves to the plugin cache, not `~/.claude/skills/lib/`). All four scripts now use `${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}` instead, which works in both symlinked and direct-checkout layouts.
- Fix: `detect-resume.sh` now recognises `META|gate-stop|fail|EXEC_NO_ARTIFACT` in the pipeline log and maps it to `RESUME_STEP=STEP_2` (re-run EXEC), rather than silently advancing to STEP_3 as if EXEC had succeeded.
- Fix: `ticket-appraise-exec` SKILL.md — after writing `simple-fix.md`, the skill now immediately verifies the file exists on disk before logging `create-artifact|done`. The Step 3.4 coherence check now tests the actual file path instead of grepping `notes.md`, closing the gap where a blocked Write (e.g. from a PreToolUse hook) could go undetected.
- Fix: non-English output from DeepSeek models running at `max` effort — resolved by unsetting `CLAUDE_CODE_EFFORT_LEVEL` in the container config rather than adding a language guard to the skill preamble.

## 0.5.0 (2026-05-21)

- Adversarial review (Step 3.6) — spawns an adversarial agent for complex tickets that attacks the implementation plan from 7 angles (edge cases, data assumptions, error handling, security, side effects, test coverage, missing steps); blocks the pipeline on critical findings via `ADVERSARIAL_BLOCKED` gate-stop
- Project readiness (Step 0) in ticket-setup — detects project root, initializes CLAUDE.md via GitNexus/code-scan/empty-seeded paths, ensures GitNexus indexing; environment validation runs first before any external calls
- New safety gate: adversarial review blocked — pipeline halts if the adversarial agent finds blocking issues (incorrect behavior, data loss, security vulnerabilities)
- Documentation: EXEC phase steps, gate-stop codes table, safety gates count (5→6), pipeline log format

## 0.4.1 (2026-05-21)

- Token-tracker hooks — SubagentStart/Stop hooks that track per-phase token usage (input/output/cache) and wall-clock duration, appending `META|tokens` lines to the pipeline log with `elapsed_ms`
- Hooks bundled in `ticket-auto-pipeline/hooks/` and auto-installed via `plugin.json` — no manual setup required

## 0.4.0 (2026-05-20)

- REPRODUCE phase (Step 1.5) for bug tickets — reproduces the bug before implementation begins
- Interactive pipeline state diagram with full-view and phase drill-down
- Transcript capture for retrospective analysis — agent outputs persisted for post-mortem
- Heartbeat error diagnostics — captures API errors and gate-stop causes for retro enrichment
- Skill preamble deduplication — extracted shared preamble from 9 pipeline skills (290 lines removed)
- Env-check unification — dual-mode output (full pipe-delimited + colored validate) with thin wrapper
- jq error guards and flow.sh exit code handling in subskill error patterns
- RCE vector removed, dead code pruned, fragile JSON parsing replaced
- Documentation restructure: CHANGELOG, LICENSE, plugin-overview.md, per-plugin CLAUDE.md, docs/ index
- Catch-up bump: versions 0.3.17–0.3.22 were never tagged; 0.4.0 consolidates PRs #25–#30

## 0.3.16 (2026-05-20)

- PR comment reconciliation (Step 5.5) in ticket-auto pipeline
- Interactive pipeline state diagram with REPRODUCE phase
- Bug reproduction as Step 1.5 for bug tickets

## 0.3.15 (2026-05-20)

- jq error guards and flow.sh exit handling
- Loop agent failure logging
- Subskill error patterns

## 0.3.14 (2026-05-20)

- Env-check unification with dual-mode output (full + validate)
- Thin validate-env.sh wrapper delegates to env-check.sh

## 0.3.12 (2026-05-20)

- Shared skill preamble extraction — deduplicated 290 lines across 9 pipeline skills
- Parameterized agent spawn template

## 0.3.11 (2026-05-20)

- Ticket pipeline cleanup: removed RCE vector, dead code, fragile JSON
- Config centralization
- Defensive shell practices

## 0.3.10 (2026-05-20)

- Transcript capture for retro analysis
- Heartbeat error diagnostics — APPROVAL_REVOKED and VERDICT_UNPARSEABLE gate-stop enrichment
- EXEC_NO_ARTIFACT gate-stop enriched with artifact type and directory context

## 0.3.9 (2026-05-20)

- Gate comment reconciliation with code extraction
- Approval gate mechanism for complex tickets
- State machine trigger to re-add claimed label after approval in Approve state

## 0.3.7 (2026-05-19)

- Pipeline heartbeat log format (parallel stream to pipeline log)
- Heartbeat library (`lib/heartbeat.sh`) with 7 categorized helpers
- Dashboard, report, and retro consumers for heartbeat data

## 0.3.6 (2026-05-18)

- Log improvements: heartbeat log for full pipeline traceability
- Documented heartbeat log format in README

## 0.3.5 (2026-05-18)

- Fixed env-check.sh resolution to prefer plugin cache over synced lib
- Auto-discovery offer for missing/warn env values
- Row-count validation to prevent silent table truncation

## 0.3.4 (2026-05-18)

- Pipe-delimited table output for env-check
- Backtick-wrapped CLAUDE.md value handling
- `--show` flag for raw findings table with resolved env var values

## 0.3.2 (2026-05-17)

- `--summary-file` flag writes findings to file, skill displays verbatim
- Read-only env-check skill (no auto-writes)
- Structured output in env-check.sh for deterministic parsing

## 0.3.1 (2026-05-17)

- Simplified env-check to task-per-variable checklist
- Conversational /ticket-env-check with guided remediation

## 0.3.0 (2026-05-17)

- Removed UAT_URL git remote derivation
- Upgraded LOCAL_URL/UAT_URL to required with env var checks
- Replaced brittle REPOS_ROOT sed derivation with filesystem walk
- Removed project-specific hardcodes from validate-env.sh

## 0.2.4 (2026-05-17)

- Simplified /ticket-env-check output with auto-derived proposals

## 0.2.3 (2026-05-17)

- Simplified /ticket-env-check output
- Fixed env-check paths for plugin cache resolution

## 0.2.2 (2026-05-17)

- Added SessionStart hook to sync lib scripts
- Fallback path resolution for /ticket-env-check

## 0.2.1 (2026-05-17)

- Version bump with path corrections

## 0.2.0 (2026-05-16)

- Marketplace README and CLAUDE.md
- `linear-api.sh` script fallback for container pipeline runs
- `/ticket-env-check` slash command
- Corrected marketplace add command

## 0.1.0 (2026-05-15)

- Initial ticket-auto-pipeline plugin
- Core pipeline skills: ticket-auto, ticket-appraise, ticket-implement, ticket-verify, ticket-pr-review
- State machine (`state-machine.json`) with flow.sh executor
- Pipeline log format for crash recovery
- Shared bash libraries
