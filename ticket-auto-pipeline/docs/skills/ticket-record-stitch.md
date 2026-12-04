# ticket-record-stitch

> Builds a video from the recordings of one or more tickets that ran with `--record` — a title card per ticket, then its board and app frames in time order. Use when the user says "/ticket-record-stitch {ID}", "stitch the recording for {ID}", "make the video for {ID}", or "build the demo video".

## What it does

`ticket-record-stitch` turns the frames a recording run saved under each ticket's `artifacts/recordings/` into one MP4. It is a thin wrapper around `lib/record-stitch.sh`: a bash/jq planner reads each ticket's `manifest.jsonl` and decides which frames go in, and a small runner hands that plan to `ffmpeg`. It is not a pipeline phase: it writes no pipeline log line, moves no ticket, and can be re-run at any time from what is on disk.

The planner, not the caller, decides what is shown: only `ok` entries, only frames from an environment `RECORD_ALLOWED` allows at stitch time, only the latest VERIFY attempt, and only files whose names and real paths sit inside that ticket's own `artifacts/recordings/`.

With `--epic <EPIC-ID>` the skill takes the tickets from the epic instead of from the arguments: the `children` list of the epic's local manifest (`$REPOS_ROOT/.ticket-auto/initiatives/<EPIC-ID>/epic/manifest.json`). Everything after that is the same as for those tickets given by hand, with the same frame rules. The result is one walkthrough video of the epic, `./recording-<EPIC-ID>-epic.mp4`. The frames come from each ticket's own branch, as that ticket was verified. The video is not a recording of the integrated epic, and a ticket that ran without `--record` adds nothing to it.

By default every frame also carries an overlay, taken read-only from the ticket's pipeline log: phase agents' tokens as logged (total and output), wall-clock time since the ticket started, and the number of agents running at that moment across every ticket in the video. A value changes only when the log gains one. `--no-overlay` leaves it out. `--anim` adds a small pixel-art coder in the bottom-left corner that idles with no agent running and types faster with two or more agents or a high output-token rate (`RECORD_ANIM_FAST_TPS`, default 10 per second).

## Trigger

**Slash command:** `/ticket-record-stitch <ID>... [--out FILE] [--order given] [--anim] [--no-overlay]` or `/ticket-record-stitch --clip <ID> [--anim] [--no-overlay]` or `/ticket-record-stitch --epic <EPIC-ID> [--out FILE] [--order given] [--anim] [--no-overlay]`

**Natural language:** "stitch the recording for <ID>", "make the video for <ID>", "build the demo video"

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID(s) | Arguments | Yes, unless `--epic` |
| `--epic <EPIC-ID>` | Argument (video only; never together with a ticket ID or `--clip`) | No |
| Epic manifest (`children`) | `$REPOS_ROOT/.ticket-auto/initiatives/<EPIC-ID>/epic/manifest.json` | With `--epic` |
| `--out FILE` | Argument (video only) | No |
| `--order given` | Argument (video only; default is by first frame time). With `--epic` it is the manifest's order, which is sorted text and not a dependency order | No |
| `--clip` | Argument (one ticket's verification clip) | No |
| `--anim` | Argument (adds the pixel-art coder) | No |
| `--no-overlay` | Argument (no token/time/agent text) | No |
| `{ID}-pipeline.log` | The log dir `lib/log-dir.sh` resolves (overlay values; read only) | No |
| `RECORD_ANIM_FAST_TPS` | Environment (output tokens per second for the fast animation, default 10) | No |
| `REPOS_ROOT` | Environment, else `./CLAUDE.md` | Yes |
| `RECORD_ALLOWED` (+ `RECORD_UAT_SYNTHETIC`) | Environment, else `$REPOS_ROOT/CLAUDE.md` | Yes |
| `artifacts/recordings/manifest.jsonl` and its frames | Each ticket's workspace | Yes |
| `context.md` | Each ticket's workspace (title card text) | No |
| `ffmpeg` | PATH | Yes |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Video | `./recording-<ID>.mp4` (`./recording-<ID>-plus<N>.mp4` for several tickets), or `--out` | Per ticket: a 2 s title card, then board frames (2 s) and app frames (1.5 s) in time order; 1280×800, H.264 |
| Epic video (`--epic`) | `./recording-<EPIC-ID>-epic.mp4`, or `--out` | The same video for all child tickets of the epic. A child with no workspace or no recordings is left out with a note; a child value that is not a ticket ID is skipped with a note |
| Clip (`--clip`) | `<ticket dir>/artifacts/recordings/<ID>-verify.mp4` | The latest VERIFY attempt's app frames, 1.5 s each |
| Output path | Stdout | Printed on success |
| Exit code | Process | 2 usage or bad ID, 3 nothing to stitch, 4 no `ffmpeg`, 5 `ffmpeg` failed; no file is written on 2–5 |

### Exit codes with `--epic`

| Exit | When |
|------|------|
| 2 | `--epic` has no value, is given twice, or is given together with a ticket ID |
| 2 | The epic ID is not well formed, the epic has no local manifest, the manifest cannot be read, or `REPOS_ROOT` is not set. The message names the manifest path that was looked for |
| 3 | The manifest lists no child ticket: `children` is empty, absent, not a list, or every child was skipped |
| 3 | No child has a usable frame |
| 4, 5 | As without `--epic` |

`--epic` works for the video only. The planner (`record-stitch.sh plan`) and `--clip` do not take it.

### When to run it

Run it from the tickets root at any time. When fleet-controller runs, it sends one Slack message per epic with the command, the first time it finds every ticket of the epic Done and at least one ticket with recordings (`FLEET_EPIC_WALKTHROUGH_NOTIFY`, default `true`). The message is a hint: the command works without it, and fleet renders nothing.

## How it works

```mermaid
flowchart TD
    A([Start: /ticket-record-stitch]) --> B{--clip?}
    B -- no --> C[record-stitch.sh video]
    B -- yes --> D[record-stitch.sh clip]
    C --> C2{--epic?}
    C2 -- no --> E
    C2 -- yes --> C3[Read children from\nthe epic manifest]
    C3 --> C4{Any child\nticket ID?}
    C4 -- no --> J
    C4 -- yes --> E[Check every ID\nis a ticket ID]
    D --> E
    E --> F[Resolve ticket dirs\nunder REPOS_ROOT]
    F --> G[Plan: read manifest.jsonl\nok entries, allowed env,\nlatest VERIFY attempt]
    G --> H[Whitelist each file:\nname, real path, no symlink]
    H --> H2[Overlay values per frame\nfrom the pipeline logs]
    H2 --> I{Any frames?}
    I -- no --> J([Exit 3, no file])
    I -- yes --> K{ffmpeg installed?}
    K -- no --> L([Exit 4, no file])
    K -- yes --> M[Draw title cards,\nscale and pad frames,\ndraw overlay text]
    M --> M2{--anim?}
    M2 -- no --> N[ffmpeg concat to H.264]
    M2 -- yes --> N2[One segment per frame\nwith the coder loop,\nconcat with -c copy]
    N2 --> O
    N --> O([Print the output path])
```

## Related skills

- [`/ticket-auto`](ticket-auto.md) — `--record` turns recording on for a ticket
- [`/ticket-verify`](ticket-verify.md) — saves the app frames this skill stitches
- [`/ticket-env-check`](ticket-env-check.md) — reports `RECORD_ALLOWED`
