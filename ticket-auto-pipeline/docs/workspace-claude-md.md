# The workspace CLAUDE.md generator

`lib/workspace-claude-md.sh` builds the tickets folder's `CLAUDE.md` from two
files a person owns in the wiki, `core/workspace.json` and `core/rules.md`.
No model is involved: the same inputs give the same bytes. A person approves
what goes live.

The pipeline runs only `preview`, for the `WORKSPACE_CLAUDE_MD` row of
`/ticket-env-check` (a warning, never a failure). `ticket-setup`, when the
tickets `CLAUDE.md` is missing and `core/workspace.json` exists, prints the
`render` command for a person and stops; no skill or agent runs `render` or
`--unattended`. A wiki without `core/workspace.json` is `unmanaged`, and then
nothing changes.

## Inputs

| Input | Where | In the approval |
|---|---|---|
| `core/workspace.json` | `WIKI_ROOT` | yes |
| `core/rules.md` | `WIKI_ROOT` | yes |
| `workspace-claude-md.tmpl` | beside the script (synced to `~/.claude/skills/lib/`) | no: its hash is the marker's `template=` |
| `REPOS_ROOT` | the environment, else the parent of the tickets folder | no |
| `WIKI_ROOT` | the environment, else `REPOS_ROOT/wiki` | no |

Both paths must be absolute, one line, with no backtick or control
character. The wiki must have a `.wiki-manifest.json` with format
`ticket-auto-wiki` and `schema_version` 1.

`workspace.json`:

```json
{
  "schema_version": 1,
  "project": "Sample Shop",
  "description": "an example web shop",
  "issue_prefix": "SMP",
  "fields": {"LOCAL_URL": "http://localhost:4200", "BE_TEST_CMD": "mvn -q test"},
  "repos": [
    {"path": "shop-api", "port": 8080, "layer": "backend", "base_branch": "develop", "purpose": "the API"}
  ]
}
```

Allowed `fields`, each one `KEY = value` line in the file:

| Key | Accepted value |
|---|---|
| `LOCAL_URL`, `UAT_URL` | an `http://` or `https://` URL: host, optional port and path, no user or password part |
| `BE_TEST_CMD`, `BE_TEST_RUNNER`, `FE_TEST_CMD` | one line of printable ASCII, no backtick |
| `BE_SERVICES` | names (`A-Z a-z 0-9 . _ / -`), comma or space separated |
| `VERIFY_SERVED_PORTS` | ports or `http(s)://` URLs, comma or space separated |
| `VERIFY_ALWAYS_RESTART` | one service name (`A-Z a-z 0-9 . _ -`, starting with a letter or digit) |
| `RECORD_ALLOWED` | `local`, `uat`, or both, comma-separated, each once; `uat` only with `RECORD_UAT_SYNTHETIC` `true` |
| `RECORD_UAT_SYNTHETIC` | `true` or `false` |
| `RECORD_BOARD_URL` | an `https://` URL with no user or password part and no whitespace |
| `DESIGN_ROOT` | one line, no `..` component, not starting with `-` or `~` |
| `SLACK_CHANNEL` | `#?[a-z0-9][a-z0-9._-]{0,79}` or a channel id `[CG][A-Z0-9]{8,}` |
| `PR_REVIEW_FIX_SEVERITY` | `blocker`, `major`, `minor`, `nit` |
| `FAST_PATH_CONFIDENCE_THRESHOLD` | 0.60 to 1.00 |

`REPOS_ROOT`, `WIKI_ROOT` and `ISSUE_PREFIX` are written as fields too.

Refused, with exit 2 and a message that names the key, file or line and never
a value: a key outside these lists, a value that fails its schema, a key or
value that looks like a secret (`lib/secret-patterns.sh`), a secret-like or
setting-like line (`KEY = value` or `KEY: value` in column 0) in `rules.md` or
the template, the marker text in an input, a character a person cannot see
(format characters such as zero-width and bidirectional controls, Unicode tag
characters U+E0000-E007F, private use, surrogates, line and paragraph
separators, the Hangul fillers U+115F, U+1160, U+3164, U+FFA0 and the Braille
blank U+2800) or text that is not UTF-8 in any input (`INVISIBLE_CHAR`), and a field that does not read back
with `claude_md_field` as the value given.

## The file

The generated part runs from the first line to the marker line:

```
<!-- workspace-claude-md END inputs=<sha256> template=<sha256> text=<sha256> -->
```

- `inputs`: sha256 of the listing `<sha256 of workspace.json>  workspace.json`
  and `<sha256 of rules.md>  rules.md` (two lines, `sha256sum`'s form).
- `template`: sha256 of the template. The script lists every digest the plugin
  shipped; `template_known` says whether this one is among them.
- `text`: sha256 of every byte above the marker line.

Text after the marker (the tail) belongs to other tools. It is kept as it is
and is in no hash. The readers of `claude_md_setting` never read a setting from
it. At the first switch from a hand-written file only `<!-- name START -->` to
`<!-- name END -->` blocks are carried into the tail; all other text is
replaced. The form without `template=` (draft 2) is still read.

## States

| File | Marker | `text` hash | Approval of current `inputs` | New bytes equal | State | Exit |
|---|---|---|---|---|---|---|
| no `core/workspace.json` | - | - | - | - | `unmanaged` | 0 |
| missing | - | - | - | - | `stale` | 1 |
| present | none, or more than one | - | - | - | `hand-edited` | 1 |
| present | one | wrong | - | - | `hand-edited` | 1 |
| present | one | right | no | - | `approval pending` | 1 |
| present | one | right | yes | no | `stale` | 1 |
| present | one, draft 3 | right | yes | yes | `current` | 0 |

A template-only change (to a shipped digest), a path change and a draft 2
marker land in `stale` with the approval still valid, so `render --unattended`
writes. `--unattended` never writes with a template the plugin did not ship
(`template_known: false`); a person's `render` still can, since the person
sees the text. In a managed deployment the approval is not the script's to read: a
file with the right hash is `current` when the bytes are equal, else `stale`.

## Modes

| Mode | Who | What |
|---|---|---|
| `check` | anyone | prints the state |
| `preview` | anyone, no terminal needed | one JSON object; writes nothing outside a private temp folder |
| `preview --issue-code` | a dashboard, never an agent context | the same object with a one-time code for `accept` (below); writes only the code record |
| `accept --code-stdin --by NAME` | a dashboard, never an agent context | a person typed the code of the last preview: records the approval, writes the file, prints the new preview |
| `--dry-run` | anyone | the difference |
| `render` | a person in a terminal | shows the whole new generated part, the difference, the carried blocks, the tail and the settings in the tail (through `/usr/bin/less` (else `/bin/less`, never a `PATH` search) with `LESSSECURE=1` and no input preprocessor when longer than the screen, never the person's `PAGER`; every invisible character as a mark), then a fixed summary straight to the terminal (line counts, changed lines, field names, tail settings, `inputs`, `template`), then asks for the first 12 hex characters of `inputs`. When `RECORD_ALLOWED` includes `uat`, the line "This approval enables recording against UAT" is directly above the question. Any other answer writes nothing |
| `render --unattended` | a person's own scheduled command | writes only with a valid approval of the current `inputs`, never over a file without a marker |

`--tickets DIR` names the tickets folder; else the current folder. Exit: 0
done or current, 1 refused or not current, 2 usage or input error.

`render` is refused with exit 1 in an agent context (`CLAUDE_CODE_SESSION_ID`,
`FLEET_WORKER_PID` or `FLEET_GENERATION` set) and without `/dev/tty`, and the
answer is read from the terminal, never from standard input
(`lib/human-terminal.sh`). `--unattended`, `--issue-code` and `accept` are
refused in an agent context.

### The approval file

`$WORKSPACE_APPROVAL_DIR` (default
`~/.claude/state/ticket-auto/workspace-approval`)`/<project>.json`, written
only by a person's `render` (`human`) or by `accept` (`dashboard`):

```json
{"v": 1, "inputs": "<64 hex>", "provenance": "human", "at": "2026-12-18T10:00:00Z", "by": "<user>"}
```

Anything else is no approval: a bare hash, another `provenance`, a link, a
file that is not regular, unreadable or malformed. This script is the only
reader of the file: `check`, `preview` and `render --unattended` take both
values alike. A plugin older than 0.223.26 takes only `human`, so a
`dashboard` approval is `approval pending` there. No ticket approval accepts
either one: that is another record.

### Approving from a dashboard

For a program with no terminal that shows the preview to a person:

1. `preview --issue-code` prints the preview with three more keys:

   | Key | Value |
   |---|---|
   | `code` | `XXXX-XXXX-XXXX`, or `null` when there is nothing to accept |
   | `code_expires_at` | a UTC time, or `null` |
   | `code_refused` | `null`, or why there is no code: `CURRENT` (nothing to approve or write), `HAND_EDITED`, `TEMPLATE_UNKNOWN` |

   The exit code is the state's, as for `preview`: 1 is normal here. Show the
   whole `text` and `diff`, escaped, and then the code. For a first switch
   (`first_switch`), say that the hand-written text is replaced.
2. The person types the code.
3. `accept --code-stdin --by NAME`, with the code on standard input, through a
   pipe or a socket. On success it prints the preview JSON of the new state
   (`current`, exit 0).

```bash
printf '%s\n' "$typed" | bash ~/.claude/skills/lib/workspace-claude-md.sh \
  accept --code-stdin --by "$name" --tickets "$tickets"
```

The code has 60 random bits, is valid for 15 minutes, and works once. A new
one replaces the last one. Case, spaces and dashes do not matter; `O` is read
as `0`, `I` and `L` as `1`. After five wrong codes it is deleted.
`<project>.accept-code` in the approval folder (mode 0600) holds its salted
hash and the hashes of what the preview showed: `inputs`, `file_sha256`, the
present `CLAUDE.md` and the tickets folder.

`accept` builds the text again itself. Under a lock it checks the code, deletes
it, and compares the four hashes. Only when all are the same does it write the
approval and then, with the code of `render --unattended`, the file. Unlike
`--unattended` it makes the first switch from a hand-written file, because the
person saw the difference and that exact file is one of the hashes. It never
writes over a hand-edited generated part or with an unknown template.

Why standard input: an argument is in the process list while the command
runs, and an environment variable goes to every child process. A file would
stay on the disk. `--code-stdin` must be given, and a terminal or a file on
standard input is refused. There is no `--code` argument.

A refusal is one JSON object, `{"v": 1, "state": "refused", "code", "detail"}`,
and never holds the typed code (`code` is the reason here):

| Exit | `code` | Meaning |
|---|---|---|
| 1 | `INPUTS_CHANGED`, `FILE_CHANGED`, `BUILD_CHANGED`, `TICKETS_CHANGED` | what changed since the preview: `core/`, the present `CLAUDE.md`, the template or a machine path, the tickets folder. The code is used up |
| 1 | `CODE_WRONG`, `CODE_EXPIRED`, `CODE_LOCKED`, `CODE_NONE` | wrong (the detail says how many tries are left), too old, five wrong tries, none open or already used |
| 1 | `AGENT_CONTEXT`, `MANAGED` | not allowed here |
| 1 | `HAND_EDITED`, `TEMPLATE_UNKNOWN`, `CURRENT` | nothing `accept` may write |
| 1 | `BUSY`, `APPROVAL_DIR`, `NOT_WRITTEN` | another call holds the lock for 10 seconds, the approval folder failed, the file could not be written (the detail says when the approval is recorded) |
| 2 | `CODE_SOURCE`, `BY_INVALID`, `UNMANAGED`, or a code of `preview` | an input error; the code is not used up |

`--by` is 1 to 64 characters of plain text. The script cannot check it: it is
what the caller says.

**This is not a protection where the caller and a worker are one Linux user.**
The code proves that the text was shown and typed for, to a caller that
follows these steps. A process of the same user that unsets the agent
variables can issue itself a code and accept it under any name, as it can
write the approval file itself. It is one only where the approval folder and
the tickets file are out of a worker's reach.

### Preview JSON

```json
{"v": 1, "state": "approval-pending", "inputs": "<64 hex>", "template": "<64 hex>",
 "template_known": true, "gen_sha256": "<64 hex>", "file_sha256": "<64 hex>",
 "tail_sha256": "<64 hex>", "tail_settings": ["SLACK_CHANNEL"],
 "approved": false, "approval_file": "absent", "first_switch": false,
 "carried_blocks": [], "input_sha256": {"workspace.json": "<64 hex>", "rules.md": "<64 hex>"},
 "text": "<whole new file>", "diff": "<unified diff>"}
```

- `state`: `current`, `stale`, `hand-edited`, `approval-pending`, `unmanaged`,
  `refused`.
- `refused`: only `v`, `state`, `code`, `detail`; exit 2. Codes: `NOT_A_WIKI`,
  `INPUT_MISSING`, `INPUT_UNREADABLE`, `KEY_NOT_ALLOWED`, `VALUE_INVALID`,
  `SECRET_LIKE`, `SETTING_IN_TEXT`, `MARKER_IN_INPUT`, `PATH_INVALID`,
  `READBACK_FAILED`, `TARGET_UNREADABLE`, `INVISIBLE_CHAR`.
- `unmanaged`: only `v` and `state`; exit 0.
- Every other state carries every key. `text` is the whole file a render would
  write (generated part and tail); `gen_sha256` is the marker's `text=` value;
  `file_sha256` is the sha256 of `text`. `diff` is against `/dev/null` when the
  file is missing. `first_switch` is true when the file exists without a
  marker, and `carried_blocks` then names the blocks. `approval_file`: `valid`,
  `absent`, `invalid`, or `not-read` in a managed deployment, where `approved`
  is `null`. `input_sha256` holds the two hashes `inputs` is made of.
- `text` and `diff` are worker-derived: show them escaped.
- Contract notes for a consumer such as Dexter: the test commands
  (`BE_TEST_CMD`, `BE_TEST_RUNNER`, `FE_TEST_CMD`) are printable ASCII only;
  `LOCAL_URL` and `UAT_URL` match `^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$`
  (host, optional port and path, no user or password part, no whitespace). A
  form that edits `workspace.json` should apply the same rules, and the
  generator stays the judge.
- A consumer such as the Dexter dashboard calls `preview` and uses its
  `inputs`, `input_sha256`, `gen_sha256` and `file_sha256` as given. It never
  recomputes the hashes itself.

### Reads and writes

Every file in a worker's reach (`.wiki-manifest.json`, the two inputs, the
tickets `CLAUDE.md`, the approval file) is read once by a `python3 -I` reader:
no link followed below the named folder, a regular file of at most 1 MiB, no
wait on a named pipe. `core/` must not be a link. A write goes to a temporary
file with a random name beside the target and is renamed over it, after the
current file was read again and compared. The code record is read and replaced
without following a link. The script runs no `git` and does
not `source` or `eval` wiki text.

## What it does not protect

| | Standalone | Managed |
|---|---|---|
| An agent session or fleet worker approves by mistake | No: agent-context check, `/dev/tty`, typed id after the whole text | No: the script never writes |
| A worker passes a hash to make the script write | No: there is no such argument; `--unattended` refuses agents | No |
| A worker writes the approval file, or sets `WORKSPACE_APPROVAL_DIR` to a folder it wrote | Passes. A process that writes that file, or opens its own pseudo-terminal, is not stopped (the same limit as `approve.sh`) | Not read |
| A worker issues itself an accept code | Refused in an agent context. A worker that unsets the variables passes, unless another Linux user owns the approval folder | No: the script issues and accepts none |
| A worker rewrites the tickets file after the render | Not prevented. `check` reports `hand-edited` unless the worker also recomputes the marker | The same |
| A worker edits the tail | Not prevented and not approved. The settings readers never read the tail; `check` and `preview` name tail settings | The same |
| A worker swaps the synced template | `preview` reports `template_known: false`; `--unattended` writes nothing | The same |

A marker's hash is not authentication: outside managed, a worker that can
write the tickets file can write a generated part with any allowed field and a
matching marker, as it can write `$REPOS_ROOT/CLAUDE.md` today. "Approved"
means what a person saw at the render, not what is in the file now. The secret
patterns are a list; a secret in a form they miss gets through.

## Switching a project

1. Write `core/workspace.json` and `core/rules.md` in the wiki from the
   current tickets `CLAUDE.md`. Settings go to `fields`; a `KEY = value` line
   left in `rules.md` is refused.
2. Commit them in the wiki yourself; the pipeline never commits `core/`.
3. In the tickets folder, run `bash ~/.claude/skills/lib/workspace-claude-md.sh
   render` in your own terminal and type the id it asks for.

From the first render on, the settings readers of that project take the keys
in the generated part over `$REPOS_ROOT/CLAUDE.md`; a key not written there
still comes from `$REPOS_ROOT/CLAUDE.md`.

## Notes from other sources

Knowledge that is not from a ticket run (a memory file, a handoff, a person's
note, a finished openspec change) reaches the wiki by one route: the
`wiki-note` skill files it as an errata entry with `lib/wiki-note.sh add`,
`wiki-maintenance` folds it into a page, `wiki-finalize.sh` commits, and a
person pushes the wiki. Only a person changes `core/`: `wiki-note` refuses a
page there, and `wiki-maintenance` leaves an entry aimed at `core/` in
`inbox.md`, tagged `[core]`, for a person. The note text is data: one line,
checked for the generator's marker text, settings and secrets among other
things (see [the skill page](skills/wiki-note.md)).
