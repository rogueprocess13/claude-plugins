#!/usr/bin/env bash
# human-cost-report.sh — what a project's gates cost in human wait, and
# whether each gate changed anything (human-cost-evidence D7).
#
# Read-only, model-free, no network: bash + jq over files the pipeline has
# already written. It writes nothing, not even a temp file.
#
# Usage (from the tickets root, where ./CLAUDE.md declares REPOS_ROOT):
#   bash ~/.claude/skills/lib/human-cost-report.sh [--json]
#     [--log-dir DIR] [--repos-root DIR] [--tickets-root DIR] [--now ISO]
#
#   --json            one JSON object instead of the markdown sections
#   --log-dir DIR     the per-ticket state dir (outboxes, pipeline logs,
#                     runs.jsonl). Default: lib/log-dir.sh (an absolute
#                     FLEET_PIPELINE_LOG_DIR, else the anchor
#                     $REPOS_ROOT/.ticket-auto/log-dir), else ./logs when it
#                     is a directory
#   --repos-root DIR  where .ticket-auto/initiatives/ holds the manifests.
#                     Default: $REPOS_ROOT, else the REPOS_ROOT field of
#                     ./CLAUDE.md. Without one the report runs with no
#                     manifest data
#   --tickets-root D  where ticket workspace dirs and openspec/changes/ live
#                     (plan artifacts, read only for data from before
#                     human-cost-evidence). Default: the current directory
#   --now ISO         the time "still held" ages are measured against
#                     (default: now, UTC). For repeatable output
#
# Exit codes:
#   0  report printed (an empty report when the project has no tickets)
#   2  usage error
#   3  the log dir cannot be resolved (no --log-dir, no anchor, no ./logs)
#   4  jq is not installed
#
# Inputs, all optional per ticket. A malformed line is skipped and counted:
#   <log dir>/<TID>-outbox.jsonl   gate-held, gate-released, human-approved,
#                                  human-rejected, human-hold-requested,
#                                  human-hold-released, ticket-cancelled, ...
#   <log dir>/<TID>-pipeline.log   META|complexity, META|complexity-axes,
#                                  META|outcome-label, GATE|reconcile|...,
#                                  phase start lines, META|human-hold-released
#   <log dir>/runs.jsonl           kind run / human / merge
#   <repos root>/.ticket-auto/initiatives/*/tickets/<TID>/planner/manifest.json
#   the plan artifact (simple-fix.md or openspec tasks.md): `## Amendment`
#
# Rules (the jq program below is the one implementation):
#
# Pairing. A hold opens at the first `gate-held` of a gate (`data.gate`,
#   default `entry`); a later `gate-held` of the same open hold is a repeat
#   evaluation, not a new hold. It closes at the next `gate-released` of the
#   same gate. The entry gate also closes at a `human-rejected`
#   (release_source `rejection`) and, for data from before the release event
#   existed, at the hold's first `human-approved` (release_source `approval`)
#   when no release follows it before the ticket moves on: a new `gate-held`,
#   implement-completed, implement-outcome-recorded, pr-opened, re-claimed,
#   verify-failed-retrying, or the end of the outbox. `human-hold-requested`
#   pairs with `human-hold-released`, else with a later
#   `META|human-hold-released` log line (release_source `log`). A
#   `ticket-cancelled` closes every open hold as `cancelled`. Anything left is
#   `held`, with its age. Only `released` and `rejected` rows count in totals.
#
# Combined approval (one-approval-action). approve.sh acknowledges a recorded
#   Regression Risk in the same confirmation as the plan and marks that
#   `gate-released` with `data.via: "approve"`. It is the approval's own
#   action, already counted by its `human-approved`, so it is not counted as
#   a regression acknowledgement. The IMPLEMENT stop it saves never happened,
#   so there is usually no `regression-risk` hold for it: it closes one that
#   is open, and otherwise is ignored without counting as a release with no
#   hold. The saved stop shows as the absence of a `regression-risk` hold row.
#
# Changed something. For a closed gate hold, the window runs from the hold to
#   the first non-GATE phase start at or after the release (capped at the
#   ticket's next hold of that gate). True when the window holds any of:
#   `human-rejected`; `GATE|reconcile|info|amended`; `GATE|reconcile|done|clean
#   — answers recorded`; `GATE|reconcile|done|cycle#N held`; a human hold
#   released. A closed human hold is itself an answer. For a ticket whose log
#   has no `META|complexity-axes` line (data from before this change), a
#   `## Amendment` heading in the plan artifact marks the ticket's last closed
#   entry-gate hold as changed (`plan-amendment-heading`): the heading has no
#   date, so it cannot be tied to one hold.
#
# Class versus outcome. Mirrors skills/ticket-retro/retro.sh's
#   `complexity_calibration` (that code is inline in retro.sh and cannot be
#   sourced; lib/tests/test-human-cost-report.sh runs both over one population
#   and holds them together): a 2x3 declared x outcome matrix, the outcome
#   from the last `META|outcome-label` line, an incomplete pair counted as
#   unscoreable, a declared-simple ticket that ran Rough or Hard an
#   underestimate, and every declared-complex row confounded (never a miss,
#   in no rate). This report adds the split by `source`, and
#   `score.approvals_by_class` (auto-mode-no-complexity-hold D9): per declared
#   class (`simple`, `complex`, `unclassified`) the tickets and their
#   `human-approved` events by provenance (`human`, `policy`, `unknown`).
#   Evidence only: it changes no verdict and no rate.

set -uo pipefail

_HC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so this entry point brings
# ~/.claude/skills to the installed version itself. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
# After a sync this file may have been rewritten under bash, so it runs itself
# again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
# in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
  _ls_f="$_HC_LIB_DIR/lib-sync-check.sh"
  if [ -f "$_ls_f" ]; then
    # shellcheck source=/dev/null
    source "$_ls_f" 2>/dev/null || true
  fi
  if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
    export LIB_SYNC_REEXEC=1
    exec bash "$0" "$@"
  fi
fi

_hc_usage() {
  sed -n '8,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

_hc_die_usage() {
  echo "human-cost-report: $1" >&2
  echo "Usage: human-cost-report.sh [--json] [--log-dir DIR] [--repos-root DIR] [--tickets-root DIR] [--now ISO]" >&2
  exit 2
}

HC_JSON=false
HC_LOG_DIR=""
HC_REPOS_ROOT=""
HC_TICKETS_ROOT="."
HC_NOW=""

while [ $# -gt 0 ]; do
  case "$1" in
  --json)
    HC_JSON=true
    shift
    ;;
  --log-dir | --repos-root | --tickets-root | --now)
    [ $# -ge 2 ] && [ -n "$2" ] || _hc_die_usage "$1 needs a value"
    case "$1" in
    --log-dir) HC_LOG_DIR="$2" ;;
    --repos-root) HC_REPOS_ROOT="$2" ;;
    --tickets-root) HC_TICKETS_ROOT="$2" ;;
    --now) HC_NOW="$2" ;;
    esac
    shift 2
    ;;
  -h | --help)
    _hc_usage
    exit 0
    ;;
  *)
    _hc_die_usage "unknown argument '$1'"
    ;;
  esac
done

if ! command -v jq >/dev/null 2>&1; then
  echo "human-cost-report: jq is required" >&2
  exit 4
fi

if [ -z "$HC_NOW" ]; then
  HC_NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ)
elif ! jq -en --arg t "$HC_NOW" '$t | fromdateiso8601' >/dev/null 2>&1; then
  _hc_die_usage "--now must look like 2026-12-03T10:00:00Z (got '$HC_NOW')"
fi

[ -d "$HC_TICKETS_ROOT" ] || _hc_die_usage "--tickets-root '$HC_TICKETS_ROOT' is not a directory"

# ── Roots ────────────────────────────────────────────────────────────────────
if [ -z "$HC_REPOS_ROOT" ]; then
  HC_REPOS_ROOT="${REPOS_ROOT:-}"
fi
if [ -z "$HC_REPOS_ROOT" ] && [ -f "$_HC_LIB_DIR/claude-md-field.sh" ]; then
  # shellcheck source=/dev/null
  source "$_HC_LIB_DIR/claude-md-field.sh" 2>/dev/null || true
  if declare -f claude_md_field >/dev/null 2>&1; then
    HC_REPOS_ROOT=$(claude_md_field ./CLAUDE.md REPOS_ROOT 2>/dev/null) || HC_REPOS_ROOT=""
  fi
fi
HC_REPOS_ROOT="${HC_REPOS_ROOT%/}"

if [ -z "$HC_LOG_DIR" ]; then
  if [ -f "$_HC_LIB_DIR/log-dir.sh" ]; then
    # shellcheck source=/dev/null
    source "$_HC_LIB_DIR/log-dir.sh" 2>/dev/null || true
  fi
  if declare -f ticket_log_dir >/dev/null 2>&1; then
    HC_LOG_DIR=$(REPOS_ROOT="$HC_REPOS_ROOT" ticket_log_dir 2>/dev/null) || HC_LOG_DIR=""
  fi
  if [ -z "$HC_LOG_DIR" ] && [ -d ./logs ]; then
    HC_LOG_DIR="./logs"
    echo "human-cost-report: log dir not anchored; reading ./logs" >&2
  fi
  if [ -z "$HC_LOG_DIR" ]; then
    echo "human-cost-report: log dir unresolvable: pass --log-dir, set FLEET_PIPELINE_LOG_DIR (absolute), or run from the tickets root" >&2
    exit 3
  fi
fi
HC_LOG_DIR="${HC_LOG_DIR%/}"
[ -n "$HC_LOG_DIR" ] || HC_LOG_DIR="/"

# ── Collectors: each prints JSON lines on stdout, nothing else ───────────────

# _hc_jsonl <kind> <tid> <file>: one {k, tid, records, bad} object. A line
# that is not a JSON object is counted in `bad` and skipped.
_hc_jsonl() {
  jq -R -n -c --arg k "$1" --arg tid "$2" '
    reduce inputs as $l ({k: $k, tid: $tid, records: [], bad: 0};
      if ($l | test("^\\s*$")) then .
      else ($l | try fromjson catch null) as $o
        | if ($o | type) == "object" then .records += [$o] else .bad += 1 end
      end)' "$3" 2>/dev/null || true
}

# _hc_log <tid> <file>: the pipeline-log lines the report reads, as
# {ts, phase, step, status, msg}. A non-empty line with fewer than five
# fields is counted in `bad`.
_hc_log() {
  jq -R -n -c --arg tid "$1" '
    reduce inputs as $l ({k: "log", tid: $tid, lines: [], bad: 0};
      if ($l | test("^\\s*$")) then .
      else ($l | split("|")) as $p
        | if ($p | length) < 5 then .bad += 1
          elif ($p[3] == "start")
            or ($p[1] == "GATE" and $p[2] == "reconcile")
            or ($p[1] == "META" and ($p[2] | IN("complexity", "complexity-axes", "outcome-label", "human-hold-released")))
          then .lines += [{ts: $p[0], phase: $p[1], step: $p[2], status: $p[3], msg: ($p[4:] | join("|"))}]
          else . end
      end)' "$2" 2>/dev/null || true
}

# _hc_manifest <tid>: the ticket's manifest fields the report reads.
_hc_manifest() {
  local tid="$1" f="" cand
  [ -n "$HC_REPOS_ROOT" ] || return 0
  for cand in "$HC_REPOS_ROOT"/.ticket-auto/initiatives/*/tickets/"$tid"/planner/manifest.json; do
    if [ -f "$cand" ]; then
      f="$cand"
      break
    fi
  done
  if [ -z "$f" ]; then
    return 0
  fi
  jq -c --arg tid "$tid" '
    if type == "object" then
      {k: "manifest", tid: $tid, state: "ok",
       manifest: {stage, approved, approval_provenance, approved_plan, last_approval}}
    else {k: "manifest", tid: $tid, state: "malformed"} end' "$f" 2>/dev/null ||
    jq -n -c --arg tid "$tid" '{k: "manifest", tid: $tid, state: "malformed"}'
}

# _hc_tid_matches_name <tid> <name>: lib/ticket-dir.sh's whole-ID rule
# (ticket_id_matches_name). Not sourced from there: that file loads the
# heartbeat writer, and this script must not be able to write.
_hc_tid_matches_name() {
  local tid name
  tid=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  name=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
  [ "$name" = "$tid" ] && return 0
  case "$name" in
  "$tid"-*) return 0 ;;
  esac
  return 1
}

# _hc_plan <tid> <log file>: count `## Amendment` headings in the plan
# artifact. Lookup order is resolve_plan_artifact's: the log's
# META|artifact|info|plan:<path>, simple-fix.md in the ticket workspace dir,
# then the ticket's openspec change tasks.md. Prints nothing when no plan
# is found.
_hc_plan() {
  local tid="$1" log="$2" root="${HC_TICKETS_ROOT%/}" plan="" logged="" cand d n
  if [ -f "$log" ]; then
    logged=$(grep '^[^|]*|META|artifact|info|plan:' "$log" 2>/dev/null | tail -1 | cut -d'|' -f5- | sed 's/^plan://' || true)
  fi
  if [ -n "$logged" ]; then
    for cand in "$logged" "$root/$logged"; do
      if [ -f "$cand" ]; then
        plan="$cand"
        break
      fi
    done
  fi
  if [ -z "$plan" ]; then
    for d in "$root"/*/ "$root"/*/*/; do
      [ -d "$d" ] || continue
      d="${d%/}"
      case "$(basename "$d" | tr '[:upper:]' '[:lower:]')" in
      "$(printf '%s' "$tid" | tr '[:upper:]' '[:lower:]')"--*)
        if [ -f "$d/simple-fix.md" ]; then
          plan="$d/simple-fix.md"
          break
        fi
        ;;
      esac
    done
  fi
  if [ -z "$plan" ]; then
    for d in "$root"/openspec/changes/*/; do
      [ -d "$d" ] || continue
      d="${d%/}"
      if _hc_tid_matches_name "$tid" "$(basename "$d")" && [ -f "$d/tasks.md" ]; then
        plan="$d/tasks.md"
        break
      fi
    done
  fi
  if [ -z "$plan" ]; then
    return 0
  fi
  n=$(grep -c '^## Amendment' "$plan" 2>/dev/null) || n=0
  jq -n -c --arg tid "$tid" --arg path "$plan" --argjson n "${n:-0}" \
    '{k: "plan", tid: $tid, amendments: $n, path: $path}'
}

# _hc_tids: ticket ids that have an outbox or a pipeline log, sorted.
# A file whose name is not <KEY>-<n> (a planner or fleet log) is not a ticket.
_hc_tids() {
  local f base
  [ -d "$HC_LOG_DIR" ] || return 0
  for f in "$HC_LOG_DIR"/*-outbox.jsonl "$HC_LOG_DIR"/*-pipeline.log; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    base="${base%-outbox.jsonl}"
    base="${base%-pipeline.log}"
    if [[ "$base" =~ ^[A-Za-z][A-Za-z0-9_]*-[0-9]+$ ]]; then
      printf '%s\n' "$base"
    fi
  done | LC_ALL=C sort -u
}

_hc_collect() {
  local tid
  while IFS= read -r tid; do
    [ -n "$tid" ] || continue
    jq -n -c --arg tid "$tid" '{k: "ticket", tid: $tid}'
    if [ -f "$HC_LOG_DIR/$tid-outbox.jsonl" ]; then
      _hc_jsonl outbox "$tid" "$HC_LOG_DIR/$tid-outbox.jsonl"
    fi
    if [ -f "$HC_LOG_DIR/$tid-pipeline.log" ]; then
      _hc_log "$tid" "$HC_LOG_DIR/$tid-pipeline.log"
    fi
    _hc_manifest "$tid"
    _hc_plan "$tid" "$HC_LOG_DIR/$tid-pipeline.log"
  done < <(_hc_tids)
  if [ -f "$HC_LOG_DIR/runs.jsonl" ]; then
    _hc_jsonl runs "" "$HC_LOG_DIR/runs.jsonl"
  fi
  return 0
}

# ── The report ───────────────────────────────────────────────────────────────
# shellcheck disable=SC2016
_HC_PROGRAM='
def ep:
  if type == "string" then
    (try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null)
  else null end;
def iso: if . == null then null else todateiso8601 end;
def obj: if type == "object" then . else {} end;
def str: if type == "string" and . != "" then . else null end;
def dur:
  if . == null then "-"
  elif . < 60 then "\(.) s"
  elif . < 3600 then "\(. / 60 | floor) min"
  else "\(. / 3600 | floor) h \((. % 3600) / 60 | floor) min" end;
def median:
  sort as $s | ($s | length) as $n
  | if $n == 0 then null
    elif $n % 2 == 1 then $s[($n - 1) / 2]
    else (($s[$n / 2 - 1] + $s[$n / 2]) / 2 | floor) end;
def pct($n; $d): if $d == 0 then null else ($n * 1000 / $d | round) / 10 end;
def cell: if . == null then "-" else tostring | gsub("\\|"; "/") | gsub("[\\r\\n]+"; " ") end;
def row: "| " + (map(cell) | join(" | ")) + " |";

def SOURCES: ["sweep", "blast-escalation", "fast-path-keyword", "planner-strategy", "unknown"];
def GATE_ORDER: ["entry", "regression-risk", "human-hold"];
def BOUNDARY: ["implement-completed", "implement-outcome-recorded", "pr-opened", "re-claimed", "verify-failed-retrying"];
def WORK_PHASES: ["APPRAISE", "EXEC", "IMPLEMENT", "VERIFY", "PR-REVIEW", "MAINTENANCE"];

def newhold($e; $g):
  {gate: $g, reason: ($e.data.reason | str), held_t: $e.t, repeats: 0, approval: null};
def closed($h; $t; $src; $prov; $status):
  $h + {released_t: $t, release_source: $src, provenance: $prov, status: $status};
def by_approval($h):
  closed($h; $h.approval.t; "approval"; ($h.approval.provenance // "unknown"); "released");

# Holds of one ticket, from its outbox events in file order.
def pair_holds($events; $log):
  (reduce $events[] as $e ({open: {}, rows: [], stray: 0};
    (if $e.event == "human-hold-requested" or $e.event == "human-hold-released"
     then "human-hold" else ($e.data.gate | str) // "entry" end) as $g
    | if $e.event == "gate-held" or $e.event == "human-hold-requested" then
        if .open[$g] == null then .open[$g] = newhold($e; $g)
        elif $g == "entry" and .open[$g].approval != null then
          .rows += [by_approval(.open[$g])] | .open[$g] = newhold($e; $g)
        else .open[$g].repeats += 1 end
      elif $e.event == "gate-released" or $e.event == "human-hold-released" then
        if .open[$g] != null then
          .rows += [closed(.open[$g]; $e.t;
            (if $g == "human-hold" then "human-hold-released" else "gate-released" end);
            (if $g == "human-hold" then "human" else ($e.data.provenance | str) // "unknown" end);
            "released")]
          | del(.open[$g])
        elif $e.data.via == "approve" then .
        else .stray += 1 end
      elif $e.event == "human-approved" then
        if .open.entry != null and .open.entry.approval == null then
          .open.entry.approval = {t: $e.t, provenance: ($e.data.provenance | str)}
        else . end
      elif $e.event == "human-rejected" then
        if .open.entry != null then
          .rows += [closed(.open.entry; $e.t; "rejection"; "human"; "rejected")] | del(.open.entry)
        else . end
      elif $e.event == "ticket-cancelled" then
        .rows += [.open[] | closed(.; $e.t; null; null; "cancelled")] | .open = {}
      elif ($e.event | IN(BOUNDARY[])) then
        if .open.entry != null and .open.entry.approval != null then
          .rows += [by_approval(.open.entry)] | del(.open.entry)
        else . end
      else . end))
  | .stray as $stray
  | (.rows + [.open[]
      | . as $h
      | if $h.gate == "entry" and $h.approval != null then by_approval($h)
        elif $h.gate == "human-hold" then
          ([$log[] | select(.phase == "META" and .step == "human-hold-released" and .t >= $h.held_t) | .t] | min) as $lt
          | if $lt != null then closed($h; $lt; "log"; "human"; "released")
            else closed($h; null; null; null; "held") end
        else closed($h; null; null; null; "held") end])
  | {rows: sort_by(.held_t), stray: $stray};

# changed / changed_reasons for every row of one ticket.
def mark_changed($events; $log; $pre_change; $plan_amendments):
  . as $rows
  | [range(0; $rows | length) as $i
     | $rows[$i] as $h
     | if ($h.status | IN("released", "rejected") | not) then $h + {changed: null, changed_reasons: []}
       elif $h.gate == "human-hold" then $h + {changed: true, changed_reasons: ["answered"]}
       else
         ([$log[] | select(.status == "start" and (.phase | IN(WORK_PHASES[])) and .t >= $h.released_t) | .t] | min) as $ps
         | ([$rows[] | select(.gate == $h.gate and .held_t > $h.held_t) | .held_t] | min) as $nh
         | ([$ps, $nh] | map(select(. != null)) | min) as $until
         | def inwin: . >= $h.held_t and ($until == null or . <= $until);
           ([ (if $h.status == "rejected" or any($events[]; .event == "human-rejected" and (.t | inwin)) then "rejected" else empty end),
              (if any($log[]; .phase == "GATE" and .step == "reconcile" and .status == "info" and (.msg | startswith("amended")) and (.t | inwin)) then "plan-amended" else empty end),
              (if any($log[]; .phase == "GATE" and .step == "reconcile" and .status == "done" and (.msg | test("^clean . answers recorded")) and (.t | inwin)) then "answers-recorded" else empty end),
              (if any($log[]; .phase == "GATE" and .step == "reconcile" and .status == "done" and (.msg | test("^cycle#[0-9]+ held")) and (.t | inwin)) then "re-held" else empty end),
              (if any($events[]; .event == "human-hold-released" and (.t | inwin))
                  or any($log[]; .phase == "META" and .step == "human-hold-released" and (.t | inwin)) then "human-hold-answered" else empty end)
            ]) as $reasons
         | $h + {changed: (($reasons | length) > 0), changed_reasons: $reasons}
       end]
  | if $pre_change and (($plan_amendments // 0) > 0) then
      ([range(0; length) as $i | select(.[$i].gate == "entry" and (.[$i].status | IN("released", "rejected"))) | $i] | max) as $last
      | if $last != null and (.[$last].changed_reasons | index("plan-amended") | not) then
          .[$last].changed = true | .[$last].changed_reasons += ["plan-amendment-heading"]
        else . end
    else . end;

def analyze($runs; $now):
  .tid as $tid
  | ([(.outbox // [])[] | {t: (.ts | ep), event: (.event | str), data: (.data | obj)}]) as $raw
  | ([$raw[] | select(.t != null and .event != null)]) as $events
  | ([(.log // [])[] | . + {t: (.ts | ep)} | select(.t != null)]) as $log
  | (.manifest | obj) as $m
  | ([$runs[] | select(.tid == $tid)]) as $tr
  | ([$log[] | select(.phase == "META" and .step == "complexity-axes") | .msg] | last
     | if . == null then null else (try fromjson catch null) end | if type == "object" then . else null end) as $axes
  | (any($log[]; .phase == "META" and .step == "complexity-axes") | not) as $pre_change
  | .plan_amendments as $pa
  | pair_holds($events; $log) as $p
  | ($p.rows | mark_changed($events; $log; $pre_change; $pa)) as $holds
  # class, source, outcome
  | (def cls: if type == "string" then (ascii_downcase | gsub("^\\s+|\\s+$"; "") | if IN("simple", "complex") then . else null end) else null end;
     ($axes.class | cls)
     // ([$log[] | select(.phase == "META" and .step == "complexity") | .msg] | last | cls)
     // ([$tr[] | select(.kind == "run") | .complexity] | last | cls)) as $class
  | (if $axes != null and ($axes.source | IN(SOURCES[])) then $axes.source else "unknown" end) as $source
  | (def oc: if type == "string" then (gsub("^\\s+|\\s+$"; "") | if IN("Smooth", "Rough", "Hard") then . else null end) else null end;
     ([$log[] | select(.phase == "META" and .step == "outcome-label") | .msg] | last | oc)
     // ([$events[] | select(.event == "implement-outcome-recorded") | .data.outcome] | last | oc)) as $outcome
  # human actions
  | ([$events[] | select(.event == "human-approved") | (.data.provenance | str) // "unknown"]) as $appr
  | ([$tr[] | select(.kind == "human")]) as $hr
  | ([$tr[] | select(.kind == "merge" and .state == "merged")] | last) as $merge
  | (any($tr[]; .kind == "run" and .merge_decision == "merged")) as $auto_merged
  | ({human: ([$appr[] | select(. == "human")] | length),
      policy: ([$appr[] | select(. == "policy")] | length),
      unknown: ([$appr[] | select(. != "human" and . != "policy")] | length)}) as $approvals
  | ([$events[] | select(.event == "human-rejected")] | length) as $rejections
  | ([$events[] | select(.event == "gate-released" and .data.gate == "regression-risk" and .data.via != "approve" and ((.data.provenance | str) // "human") == "human")] | length) as $acks
  | ([$holds[] | select(.gate == "human-hold" and .status == "released")] | length) as $answers
  | {
      tid: $tid,
      holds: [$holds[] | {
        tid: $tid, gate, reason, status,
        held_at: (.held_t | iso), released_at: (.released_t | iso),
        wait_seconds: (if (.status | IN("released", "rejected")) then ([.released_t - .held_t, 0] | max) else null end),
        age_seconds: (if .status == "held" then ([$now - .held_t, 0] | max) else null end),
        release_source, provenance,
        approved_at: (.approval.t | iso),
        repeats, changed, changed_reasons}],
      summary: {
        tid: $tid,
        approvals: $approvals,
        rejections: $rejections,
        regression_acks: $acks,
        hold_answers: $answers,
        local_actions: ($approvals.human + $approvals.unknown + $rejections + $acks + $answers),
        approvers: ([$hr[].approved_by, $m.approved_plan.by?, $m.last_approval.by?] | map(str) | map(select(. != null)) | unique),
        last_approval: (if ($m.last_approval | type) == "object"
                        then {provenance: ($m.last_approval.provenance | str), at: ($m.last_approval.at | str), by: ($m.last_approval.by | str)}
                        else null end),
        tracker_actions: ([$hr[].human_actions | numbers] | max),
        comment_words: ([$hr[].comment_words | numbers] | max),
        merge: (if $merge == null then null else
                  {merged_at: ($merge.merged_at | str), merged_by: ($merge.merged_by | str),
                   by: (if $auto_merged then "pipeline" else "person" end)} end),
        wait_seconds: ([$holds[] | select(.status | IN("released", "rejected")) | .released_t - .held_t | [., 0] | max] | add // 0),
        still_held: ([$holds[] | select(.status == "held")] | length)
      },
      score: {tid: $tid, class: $class, source: $source, outcome: $outcome, approvals: $approvals},
      releases_without_hold: $p.stray,
      bad: ((.outbox_bad // 0) + (.log_bad // 0) + (($raw | length) - ($events | length))),
      manifest_state: (.manifest_state // (if $ARGS.named.repos_root == "" then "unavailable" else "missing" end)),
      pre_change: $pre_change
    };

def gate_totals:
  group_by(.gate)
  | map(. as $g
      | ([$g[] | select(.status | IN("released", "rejected"))]) as $c
      | {gate: $g[0].gate,
         holds: ($g | length),
         closed: ($c | length),
         still_held: ([$g[] | select(.status == "held")] | length),
         cancelled: ([$g[] | select(.status == "cancelled")] | length),
         changed: ([$c[] | select(.changed == true)] | length),
         changed_share_pct: pct([$c[] | select(.changed == true)] | length; $c | length),
         wait_seconds_total: ([$c[].wait_seconds] | add // 0),
         wait_seconds_median: ([$c[].wait_seconds] | median),
         wait_seconds_max: ([$c[].wait_seconds] | max),
         inferred_from_approval: ([$c[] | select(.release_source == "approval")] | length),
         by_provenance: ($c | group_by(.provenance) | map({key: (.[0].provenance // "unknown"), value: length}) | from_entries)})
  | sort_by((.gate as $n | GATE_ORDER | index($n)) // 99, .gate);

def score_table:
  . as $s
  | ([$s[] | select(.class != null and .outcome != null)]) as $ok
  | def n($c; $o): [$ok[] | select(.class == $c and .outcome == $o)] | length;
    {
      matrix: {
        simple: {Smooth: n("simple"; "Smooth"), Rough: n("simple"; "Rough"), Hard: n("simple"; "Hard")},
        complex: {Smooth: n("complex"; "Smooth"), Rough: n("complex"; "Rough"), Hard: n("complex"; "Hard")}},
      rows: [SOURCES[] as $src | ("simple", "complex") as $c
        | ([$ok[] | select(.source == $src and .class == $c)]) as $r
        | select(($r | length) > 0)
        | {source: $src, class: $c, tickets: ($r | length),
           Smooth: ([$r[] | select(.outcome == "Smooth")] | length),
           Rough: ([$r[] | select(.outcome == "Rough")] | length),
           Hard: ([$r[] | select(.outcome == "Hard")] | length),
           verdict: (if $c == "complex" then "confounded" else "scored" end),
           underestimated: (if $c == "simple" then ([$r[] | select(.outcome != "Smooth")] | length) else null end),
           ticket_ids: [$r[].tid]}],
      false_simple_tickets: [$ok[] | select(.class == "simple" and .outcome != "Smooth") | {ticket: .tid, outcome, source}],
      unscoreable: {
        missing_declared: ([$s[] | select(.class == null)] | length),
        missing_outcome: ([$s[] | select(.outcome == null)] | length)},
      approvals_by_class: (
        def tally($c): ([$s[] | select(.class == $c)]) as $r
          | {tickets: ($r | length),
             human: ([$r[].approvals.human] | add // 0),
             policy: ([$r[].approvals.policy] | add // 0),
             unknown: ([$r[].approvals.unknown] | add // 0)};
        {simple: tally("simple"), complex: tally("complex"), unclassified: tally(null)}),
      confounded_rows: ["declared=complex"],
      confounded_reason: "A complex classification changes the treatment applied (delegated investigation, openspec plan, and a person'"'"'s approval where one is recorded), so a complex ticket outcome cannot be scored as an untreated observation. Excluded from every rate."
    };

def LIMITS: [
  "Waits are wall-clock time. Nights and weekends are included; there is no working-hours model.",
  "A wait ends at the release event, which the pipeline writes when it next evaluates the gate, not at the moment the person acted. `approved_at` in --json is the approval itself, when one was recorded.",
  "Answers a person typed into notes.md or a plan file are not recorded anywhere this report reads.",
  "Messages typed into a running session (\"continue\", a correction) are not recorded.",
  "Who merged is unknown for merges recorded before `merged_by` existed. A merge counts as the pipeline'"'"'s only when a run recorded `merge-decision: merged`; `merged_by` is the same account for a person and for auto-merge on many hosts, so it is shown as evidence only.",
  "Data from before human-cost-evidence has no `gate-released` for an approved complex ticket, no approval provenance and no complexity source: those rows end at the approval (`approval` in the Release column) and their source is `unknown`.",
  "For that older data a plan amendment is read from a `## Amendment` heading in the plan artifact. The heading has no date, so it is attributed to the ticket'"'"'s last closed entry-gate hold.",
  "Tracker actions and comment words come from the runs.jsonl `human` record and are empty when the run had no tracker key.",
  "A declared-complex ticket is confounded whatever its outcome (the same rule as /ticket-retro): complex changes the treatment, so Smooth may be the treatment working. Only declared-simple rows are scored. In `auto` mode a complex ticket is approved by policy, so the approvals by class show how many complex tickets a person approved.",
  "Only tickets with an outbox or a pipeline log in the log dir are seen. Rotated or deleted files, and holds that were never written to the outbox, are not."
];

def report($now):
  ([.[] | select(.k == "runs")] | .[0]) as $runsdoc
  | ($runsdoc.records // []) as $runs
  | ([.[] | select(.k != "runs")] | group_by(.tid)
     | map(reduce .[] as $x ({};
         . + {tid: $x.tid}
         + (if $x.k == "outbox" then {outbox: $x.records, outbox_bad: $x.bad}
            elif $x.k == "log" then {log: $x.lines, log_bad: $x.bad}
            elif $x.k == "manifest" then {manifest: ($x.manifest // null), manifest_state: $x.state}
            elif $x.k == "plan" then {plan_amendments: $x.amendments}
            else {} end)))
     | map(analyze($runs; $now))
     | sort_by(.tid | (capture("^(?<p>.*)-(?<n>[0-9]+)$") | [.p, (.n | tonumber)]))) as $t
  | ([$t[].holds[]] | sort_by(.held_at, .tid)) as $holds
  | ([$holds[] | select(.status | IN("released", "rejected"))]) as $closed
  | {
      generated_at: ($now | iso),
      log_dir: $ARGS.named.log_dir,
      repos_root: (if $ARGS.named.repos_root == "" then null else $ARGS.named.repos_root end),
      totals: {
        tickets: ($t | length),
        holds: ($holds | length),
        closed: ($closed | length),
        still_held: ([$holds[] | select(.status == "held")] | length),
        cancelled: ([$holds[] | select(.status == "cancelled")] | length),
        changed: ([$closed[] | select(.changed == true)] | length),
        changed_share_pct: pct([$closed[] | select(.changed == true)] | length; $closed | length),
        wait_seconds_total: ([$closed[].wait_seconds] | add // 0),
        inferred_from_approval: ([$closed[] | select(.release_source == "approval")] | length),
        local_actions: ([$t[].summary.local_actions] | add // 0)
      },
      gates: ($holds | gate_totals),
      holds: $holds,
      tickets: [$t[].summary],
      score: ([$t[].score] | score_table),
      warnings: {
        malformed_lines: (([$t[].bad] | add // 0) + ($runsdoc.bad // 0)),
        releases_without_hold: ([$t[].releases_without_hold] | add // 0),
        tickets_without_manifest: ([$t[] | select(.manifest_state != "ok")] | length),
        tickets_before_this_change: ([$t[] | select(.pre_change)] | length)
      },
      limits: LIMITS
    };

def markdown:
  . as $r
  | "# Human cost report",
    "",
    "- Generated: \($r.generated_at)",
    "- Log dir: \($r.log_dir)",
    "- Tickets: \($r.totals.tickets); holds: \($r.totals.holds) (\($r.totals.closed) closed, \($r.totals.still_held) still held, \($r.totals.cancelled) cancelled)",
    "- Total wait on closed holds: \($r.totals.wait_seconds_total | dur) (wall-clock)",
    "- Holds where the person changed something: \($r.totals.changed) of \($r.totals.closed)" + (if $r.totals.changed_share_pct == null then "" else " (\($r.totals.changed_share_pct)%)" end),
    "",
    "## Wait per gate kind",
    "",
    (if ($r.gates | length) == 0 then "No holds recorded."
     else
       (["Gate", "Holds", "Closed", "Still held", "Cancelled", "Changed something", "Share", "Total wait", "Median wait", "Longest wait", "Ended at approval"] | row),
       ([range(0; 11) | "---"] | row),
       ($r.gates[] | [.gate, .holds, .closed, .still_held, .cancelled, .changed,
          (if .changed_share_pct == null then null else "\(.changed_share_pct)%" end),
          (.wait_seconds_total | dur), (.wait_seconds_median | dur), (.wait_seconds_max | dur), .inferred_from_approval] | row)
     end),
    "",
    "## Holds",
    "",
    (if ($r.holds | length) == 0 then "No holds recorded."
     else
       (["Ticket", "Gate", "Reason", "Held at", "Ended at", "Wait", "Status", "Release", "Provenance", "Changed something"] | row),
       ([range(0; 10) | "---"] | row),
       ($r.holds[] | [.tid, .gate, .reason, .held_at, .released_at,
          (if .status == "held" then "held for \(.age_seconds | dur)" else (.wait_seconds | dur) end),
          (if .status == "held" then "still held" else .status end),
          .release_source, .provenance,
          (if .changed == null then null elif .changed then "yes: " + (.changed_reasons | join(", ")) else "no" end)] | row)
     end),
    "",
    "## Human actions per ticket",
    "",
    (if ($r.tickets | length) == 0 then "No tickets."
     else
       (["Ticket", "Approvals (person)", "Approvals (policy)", "Approvals (unknown)", "Rejections", "Regression acks", "Hold answers", "Approver", "Merged by", "Tracker actions", "Comment words", "Wait"] | row),
       ([range(0; 12) | "---"] | row),
       ($r.tickets[] | [.tid, .approvals.human, .approvals.policy, .approvals.unknown, .rejections, .regression_acks, .hold_answers,
          (if (.approvers | length) == 0 then null else (.approvers | join(", ")) end),
          (if .merge == null then null else .merge.by + (if .merge.merged_by == null then "" else " (\(.merge.merged_by))" end) end),
          .tracker_actions, .comment_words, (if .wait_seconds == 0 then null else (.wait_seconds | dur) end)] | row)
     end),
    "",
    "## Complexity class versus outcome, by source",
    "",
    (if ($r.score.rows | length) == 0 then "No ticket has both a class and an outcome."
     else
       (["Source", "Class", "Tickets", "Smooth", "Rough", "Hard", "Reading"] | row),
       ([range(0; 7) | "---"] | row),
       ($r.score.rows[] | [.source, .class, .tickets, .Smooth, .Rough, .Hard,
          (if .verdict == "confounded" then "confounded" else "\(.underestimated) underestimated" end)] | row)
     end),
    "",
    "- Underestimated (declared simple, ran Rough or Hard): " +
      (if ($r.score.false_simple_tickets | length) == 0 then "none"
       else ($r.score.false_simple_tickets | map("\(.ticket) (\(.outcome), \(.source))") | join(", ")) end),
    "- Not scoreable: \($r.score.unscoreable.missing_declared) with no class, \($r.score.unscoreable.missing_outcome) with no outcome",
    "- Approvals recorded, by class: " +
      ([("simple", "complex", "unclassified") as $c | $r.score.approvals_by_class[$c]
        | "\($c) \(.policy) by policy, \(.human) by a person, \(.unknown) unknown, \(.tickets) ticket(s)"] | join("; ")),
    "",
    "## Limits",
    "",
    ($r.limits[] | "- " + .),
    "",
    "## Data quality",
    "",
    "- Malformed lines skipped: \($r.warnings.malformed_lines)",
    "- Releases with no open hold (ignored): \($r.warnings.releases_without_hold)",
    "- Tickets with no readable manifest: \($r.warnings.tickets_without_manifest)",
    "- Tickets from before human-cost-evidence (no `META|complexity-axes` line): \($r.warnings.tickets_before_this_change)";

report($ARGS.named.now | fromdateiso8601)
| if $ARGS.named.json == "true" then . else markdown end
'

_hc_collect | jq -s -r \
  --arg now "$HC_NOW" --arg json "$HC_JSON" \
  --arg log_dir "$HC_LOG_DIR" --arg repos_root "$HC_REPOS_ROOT" \
  "$_HC_PROGRAM"
