#!/usr/bin/env bash
# planner-initiative-review.sh — the initiative-level review of the draft
# readiness gate (openspec change planner-initiative-review, slice S1:
# design D2, D4, D6).
#
# Two agents read the sealed intent's `## Original Brief` and every draft
# body of one initiative. Checklist A writes a coverage matrix
# (`A-matrix.json`), checklist B writes cross-ticket findings (`B.json`).
# The agents reason; bash derives and checks (determinism boundary):
#
#   - A findings are derived from the matrix here, never written by the agent:
#     a row whose brief quote is not in the brief is dropped, a coverage quote
#     counts only inside one `- [ ]` line or the `## Out of Scope` section of
#     the named ticket, the final status is the worse of the agent's and the
#     derived one, NONE -> `uncovered`, PARTIAL -> `partial`. This is a bash +
#     jq port of the offline `derive_gaps.py`; `planner_initiative_review_derive_a`
#     writes the port's pre-dedupe output to `A-raw.json` (parity with the
#     reference) and the findings deduped by brief line to `A.json`.
#   - every B quote must be, after whitespace normalisation, a substring of its
#     source (`brief` or a ticket id's draft body); a finding with a failed
#     quote, or with no quote at all, is dropped and counted `unverified`.
#
# Shadow wiring (design D4; the gate hook itself is slice S3 — nothing sources
# this file yet):
#
#   planner_initiative_review_enabled          rc 0 when PLANNER_INITIATIVE_REVIEW=shadow;
#                                              off/unset rc 1; any other value
#                                              warns once and reads as off
#   planner_initiative_review_due <INIT>       rc 0 when the two spawns are due
#                                              in this gate run's first list
#   planner_initiative_review_next <INIT>      writes the prompts, prints two
#                                              spawn lines (id `_initiative`)
#   planner_initiative_review_apply <INIT>     reads the results, writes
#                                              `findings.json` and one META line;
#                                              never fails the gate
#   planner_initiative_review_report <INIT>    the advisory report section
#   planner_initiative_review_derive_a <INIT>  A.json / A-raw.json / derive.txt
#   planner_initiative_review_verify_b <INIT>  B-verified.json
#
# Files, under artifacts/draft-readiness/_initiative/ (a leading underscore is
# never a spec slug): A-prompt.txt, B-prompt.txt, A-matrix.json, B.json,
# {A,B}-files-read.txt (agent-written), pending and done (the gate run hash —
# the hash field of artifacts/draft-readiness/spawns), index.json, A-raw.json,
# A.json, derive.txt, B-verified.json, findings.json (A then B).
#
# State lines (step `initiative-review`, repeatable per gate run):
#   META|initiative-review|done|<sha12> A=<n> B=<n> unverified=<n> rows=<n> demoted=<n> unenumerated=<n>
#   META|initiative-review|fail|<sha12> <A|B> NOT_RUN <no-result|malformed|no-brief>
#   META|initiative-review|skip|<sha12> NO_BRIEF
# `-` stands for a checklist that did not run. Nothing here writes a
# findings.r<N>.json, changes a verdict or halts the run.
#
# Sourceable library — no set -euo pipefail.

_PLANNER_INITIATIVE_REVIEW_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_write >/dev/null 2>&1 ||
  source "${_PLANNER_INITIATIVE_REVIEW_LIB_DIR}/planner-state.sh"

case " ${PLANNER_REPEATABLE_META_STEPS:-} " in
*" initiative-review "*) ;;
*) PLANNER_REPEATABLE_META_STEPS="${PLANNER_REPEATABLE_META_STEPS:-} initiative-review" ;;
esac

PLANNER_INITIATIVE_REVIEW_ID="_initiative"
PLANNER_INITIATIVE_REVIEW_B_MAX=12

# ── jq definitions (one copy; every check below uses them) ─────────────────
# pir_norm is derive_gaps.py's norm: whitespace runs to one space, trimmed.
# Anchors are \A / \z: Oniguruma's ^ and $ also match at inner newlines.
_PIR_JQ_DEFS='
def pir_truthy: . != null and . != false and . != 0 and . != "" and . != [] and . != {};
def pir_strip: sub("\\A\\s+"; "") | sub("\\s+\\z"; "");
def pir_norm: if type == "string" then gsub("\\s+"; " ") | pir_strip else "" end;
def pir_pystr: if . == null then "None" elif type == "string" then . elif . == true then "True" elif . == false then "False" else tojson end;
def pir_uniq: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
def pir_rank: {"COVERED": 0, "PARTIAL": 1, "NONE": 2}[.];
def pir_lines: split("\n") | map(sub("\r\\z"; ""));

def pir_brief:
  pir_lines as $L
  | ([range(0; $L | length) | select($L[.] | contains("## Original Brief"))] | first) as $s
  | if $s == null then error("no-brief") else
      (([range($s + 1; $L | length) | select($L[.] | contains("## Intent Seal"))] | first) // ($L | length)) as $e
      | $L[$s:$e] as $B
      | {brief: ($B | join("\n") | pir_norm),
         brief_raw: $B,
         brief_lines: [range(0; $B | length) | {n: ($s + . + 1), t: ($B[.] | pir_norm)} | select(.t != "")]}
    end;

def pir_tindex:
  (pir_lines | reduce .[] as $l ({crit: [], oos: [], in: false};
     if ($l | startswith("## ")) then .in = (($l | pir_strip | ascii_downcase) == "## out of scope")
     else (if ($l | test("\\A\\s*- \\[ \\]")) then .crit += [$l | pir_norm] else . end)
       | (if .in then .oos += [$l] else . end)
     end)) as $x
  | {crit: $x.crit, oos: ($x.oos | join(" ") | pir_norm), body: pir_norm};

def pir_gated($idx; $t; $q):
  ($q | pir_norm) as $nq
  | ($t | type) == "string" and $nq != "" and ($idx.tickets | has($t))
    and (any($idx.tickets[$t].crit[]; contains($nq)) or ($idx.tickets[$t].oos | contains($nq)));

def pir_derive($idx):
  (if type == "object" then .rows else . end) as $rows
  | if ($rows | type) != "array" or any($rows[]; type != "object") then error("malformed") else . end
  | reduce $rows[] as $r ({findings: [], stats: {rows: ($rows | length), COVERED: 0, PARTIAL: 0, NONE: 0,
                            unverified_rows: 0, demoted: 0, spanning: 0}, log: [], quoted: []};
      ($r | if has("req") then .req else "?" end) as $rid
      | ($r | if has("brief_quote") then .brief_quote else "" end) as $bq
      | ($bq | pir_norm) as $nbq
      | if $nbq == "" or ($idx.brief | contains($nbq) | not) then
          .stats.unverified_rows += 1
          | .log += ["UNVERIFIED_ROW \($rid) \($bq | pir_pystr | .[0:80])"]
        else
          .quoted += [$nbq]
          | ($r.status | (if pir_truthy and type == "string" then ascii_upcase else "NONE" end)
             | if IN("COVERED", "PARTIAL", "NONE") then . else "NONE" end) as $agent
          | ($r.covered_by | (if pir_truthy and type == "array" then . else [] end)
             | map({c: ., ok: (if type == "object" then pir_gated($idx; .ticket; .quote) else false end)})) as $cbx
          | [$cbx[] | select(.ok) | .c] as $cov
          | ($r.places | (if pir_truthy and type == "array" then . else [] end)
             | map({p: ., ok: (type == "object" and (.ticket | . != null and . != "" and . != "NONE")
                               and pir_gated($idx; .ticket; .quote))})) as $px
          | [$px[] | select(.ok) | .p] as $ok
          | ($r.spanning | pir_truthy) as $sp
          | (if $sp and ($px | length) > 0 then
               if ($ok | length) == 0 then (if ($cov | length) > 0 then "PARTIAL" else "NONE" end)
               elif ($ok | length) < ($px | length) or all($ok[]; .implied | pir_truthy) then "PARTIAL"
               else "COVERED" end
             elif ($cov | length) > 0 or ($ok | length) > 0 then "COVERED"
             else "NONE" end) as $derived
          | (if ($derived | pir_rank) > ($agent | pir_rank) then $derived else $agent end) as $final
          | .log += [$cbx[] | select(.ok | not) | .c
              | "UNGATED_QUOTE \($rid) \(if type == "object" then (.ticket | pir_pystr) else "None" end) \(if type == "object" then (.quote | pir_pystr | .[0:80]) else "" end)"]
          | (if $sp then .stats.spanning += 1 else . end)
          | (if $final != $agent then
               (if $derived == "NONE" then .stats.demoted += 1 else . end)
               | .log += ["RAISED \($rid) \($agent)->\($final) (derived \($derived))"]
             else . end)
          | .stats[$final] += 1
          | if $final == "COVERED" then . else
              ($r.reason | if pir_truthy then (if type == "string" then . else tostring end) else "" end) as $r0
              | (if $final == "NONE" and $agent != "NONE" then ($r0 + " [derived: no gated criterion]" | pir_strip) else $r0 end) as $r1
              | [$px[] | select(.ok | not) | .p | (if type == "object" then .place else null end) | pir_pystr] as $missing
              | (if ($missing | length) > 0 then $r1 + " Missing places: " + ($missing | join("; ")) else $r1 end) as $reason
              | ([$cov[] | .ticket] + (if ($r.proposed_owner | pir_truthy) then [$r.proposed_owner] else [] end) | unique) as $tk
              | .findings += [{
                  id: "A\(.findings | length + 1)", checklist: "A", req: $rid,
                  area: ($r | if has("section") then .section else "" end),
                  kind: (if $final == "NONE" then "uncovered" else "partial" end),
                  severity: "medium", tickets: $tk,
                  quotes: ([{source: "brief", text: $bq}] + [$cov[] | {source: .ticket, text: .quote}]),
                  problem: $reason,
                  proposed_owner: ($r | if has("proposed_owner") then .proposed_owner else "" end)}]
            end
        end)
  | . as $st
  | .unenumerated = (reduce $idx.brief_raw[] as $line ({sect: "", out: []};
      ($line | if startswith("> ") then .[2:] else "" end) as $t
      | if ($t | startswith("#")) then .sect = ($t | ascii_downcase)
        elif ($t | pir_strip) == "" or (.sect | contains("problem")) or (.sect | contains("users"))
             or ($t | pir_strip | test("\\A[|-]+\\z"))
             or ($t | startswith("| Role")) or ($t | startswith("| Slug")) then .
        else ($t | pir_norm) as $nt
          | if any($st.quoted[]; . as $q | ($nt | contains($q)) or ($q | contains($nt))) then .
            else .out += [$nt[0:100]] end
        end) | .out)
  | del(.quoted);

def pir_lineof($idx):
  . as $nq | ($idx.brief_lines | map(.t)) as $T
  | ([range(0; $T | length) | select($T[.] | contains($nq))] | first) as $a
  | if $a != null then $idx.brief_lines[$a].n else
      ([range(0; $T | length) as $j | select($T[0:$j + 1] | join(" ") | contains($nq)) | $j] | first) as $E
      | if $E == null then null else
          ([range(0; $E + 1) as $i | select($T[$i:$E + 1] | join(" ") | contains($nq)) | $i] | last) as $S
          | $idx.brief_lines[$S].n
        end
    end;

def pir_dedupe($idx):
  map(. + {brief_line: (.quotes[0].text | pir_norm | pir_lineof($idx))})
  | group_by(.brief_line)
  | to_entries
  | map(.key as $k | .value as $g
      | ($g | map(.proposed_owner)) as $o
      | {id: "A\($k + 1)", checklist: "A", req: ($g | map(.req) | pir_uniq),
         brief_line: $g[0].brief_line, area: $g[0].area,
         kind: (if any($g[]; .kind == "uncovered") then "uncovered" else "partial" end),
         severity: "medium",
         tickets: ($g | map(.tickets[]) | unique),
         quotes: ($g | map(.quotes[]) | pir_uniq),
         problem: ($g | map(.problem | pir_strip | select(. != "")) | pir_uniq | join("; ")),
         proposed_owner: (reduce ($o | pir_uniq)[] as $x ({b: null, c: 0};
             ([$o[] | select(. == $x)] | length) as $c | if $c > .c then {b: $x, c: $c} else . end) | .b)});

def pir_quote_ok($idx):
  type == "object" and (.source | type) == "string" and (.text | type) == "string"
  and ((.text | pir_norm) as $t | $t != ""
       and ((if .source == "brief" then $idx.brief else ($idx.tickets[.source].body // "") end) | contains($t)));

def pir_finding_ok($idx):
  type == "object" and (.quotes | type) == "array" and (.quotes | length) > 0
  and all(.quotes[]; pir_quote_ok($idx));

def pir_verify_b($idx; $max):
  if type != "array" then error("malformed") else . end
  | (length > $max) as $capped | .[0:$max]
  | {findings: [.[] | select(pir_finding_ok($idx))],
     unverified: ([.[] | select(pir_finding_ok($idx) | not)] | length),
     capped: $capped};
'

_pir_jq() { jq "$@"; }

# ── Flag ───────────────────────────────────────────────────────────────────

# The only reader of PLANNER_INITIATIVE_REVIEW.
planner_initiative_review_enabled() {
  case "${PLANNER_INITIATIVE_REVIEW:-off}" in
  off) return 1 ;;
  shadow) return 0 ;;
  *)
    if [ -z "${_PIR_FLAG_WARNED:-}" ]; then
      _PIR_FLAG_WARNED=1
      printf 'planner-initiative-review: PLANNER_INITIATIVE_REVIEW=%q is not off or shadow; treated as off\n' \
        "${PLANNER_INITIATIVE_REVIEW}" >&2
    fi
    return 1
    ;;
  esac
}

# ── Pure helpers (paths in, text out) ──────────────────────────────────────

# stdin -> the normalised text (derive_gaps.py's norm).
_pir_norm() { _pir_jq -Rrs "${_PIR_JQ_DEFS} pir_norm"; }

# _pir_brief <intent> — the raw brief section, one line per line; rc 1 when
# the intent has no `## Original Brief`.
_pir_brief() {
  [ -r "$1" ] || return 1
  _pir_jq -Rrs "${_PIR_JQ_DEFS} pir_brief | .brief_raw[]" <"$1" 2>/dev/null
}

# _pir_ticket_index <TID> <body> — {"<TID>": {crit[], oos, body}}.
_pir_ticket_index() {
  _pir_jq -Rsc --arg t "$1" "${_PIR_JQ_DEFS} {(\$t): pir_tindex}" <"$2"
}

# _pir_index_files <intent> [<TID> <body>]... — the index JSON every check
# reads: {brief, brief_raw[], brief_lines[{n, t}], tickets{TID: {crit, oos, body}}}.
# rc 1 when the intent is unreadable or has no brief, or a body is unreadable.
_pir_index_files() {
  local intent="$1" tix='{}' one
  shift
  [ -r "$intent" ] || return 1
  while [ "$#" -ge 2 ]; do
    [ -r "$2" ] || return 1
    one=$(_pir_ticket_index "$1" "$2") || return 1
    tix=$(printf '%s' "$tix" | _pir_jq -c --argjson o "$one" '. + $o') || return 1
    shift 2
  done
  printf '%s' "$tix" | _pir_jq -c --rawfile i "$intent" "${_PIR_JQ_DEFS}"'
    . as $tix | ($i | pir_brief) + {tickets: $tix}' 2>/dev/null
}

# _pir_derive_json <index> <matrix> — {findings (pre-dedupe), stats, log[],
# unenumerated[]}; rc 1 when the matrix is not JSON or not a rows array.
_pir_derive_json() {
  _pir_jq -c --slurpfile idx "$1" "${_PIR_JQ_DEFS} pir_derive(\$idx[0])" "$2" 2>/dev/null
}

# _pir_dedupe <index> — stdin pre-dedupe findings -> one finding per brief line.
_pir_dedupe() {
  _pir_jq -c --slurpfile idx "$1" "${_PIR_JQ_DEFS} pir_dedupe(\$idx[0])"
}

# _pir_verify_b_json <index> <B.json> — {findings, unverified, capped}; rc 1
# when the file is not a JSON array.
_pir_verify_b_json() {
  _pir_jq -c --slurpfile idx "$1" --argjson max "$PLANNER_INITIATIVE_REVIEW_B_MAX" \
    "${_PIR_JQ_DEFS} pir_verify_b(\$idx[0]; \$max)" "$2" 2>/dev/null
}

# ── Layout ─────────────────────────────────────────────────────────────────

_pir_root() {
  if declare -f planner_draft_readiness_root >/dev/null 2>&1; then
    planner_draft_readiness_root "$1"
  else
    local d
    d=$(planner_initiative_dir "$1") || return 1
    printf '%s/artifacts/draft-readiness' "$d"
  fi
}

_pir_dir() {
  local r
  r=$(_pir_root "$1") || return 1
  printf '%s/%s' "$r" "$PLANNER_INITIATIVE_REVIEW_ID"
}

_pir_intent() {
  local d
  d=$(planner_initiative_dir "$1") || return 1
  printf '%s/artifacts/intent.md' "$d"
}

_pir_tid() { printf '%s%s' "${PLANNER_DRAFT_ID_PREFIX:-DRAFT-}" "$1"; }

# Spec slugs (artifacts/specs/*.md minus INDEX.md, C-sorted) whose draft
# body.md exists.
_pir_slugs() {
  local d root f s
  d=$(planner_initiative_dir "$1") || return 1
  root=$(_pir_root "$1") || return 1
  for f in "${d}/artifacts/specs"/*.md; do
    [ -f "$f" ] || continue
    s=$(basename "$f" .md)
    [ "$s" != "INDEX" ] || continue
    [ -f "${root}/${s}/body.md" ] && printf '%s\n' "$s"
  done | LC_ALL=C sort
}

# The gate run's start hash: the hash field of artifacts/draft-readiness/spawns.
_pir_run_hash() {
  local f h=""
  f="$(_pir_root "$1")/spawns" || return 1
  [ -f "$f" ] && read -r _ h <"$f"
  printf '%s' "$h"
}

_pir_read() {
  local v=""
  [ -f "$1" ] && read -r v <"$1"
  printf '%s' "$v"
}

# Atomic write of stdin to <file>.
_pir_write() {
  local tmp
  tmp="$1.tmp.$$"
  cat >"$tmp" && mv -f "$tmp" "$1"
}

# rc 0 when a revise round has opened in the latest gate run (a
# `META|draft-revise|start` line after the latest `META|draft-readiness|start`).
_pir_round_opened() {
  local log start
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  [ -f "$log" ] || return 1
  start=$(grep -n '^[^|]*|META|draft-readiness|start|' "$log" | tail -1 | cut -d: -f1)
  tail -n "+$((${start:-0} + 1))" "$log" | grep -q '^[^|]*|META|draft-revise|start|'
}

# _pir_index <INIT> — builds _initiative/index.json from the intent and the
# draft bodies. rc 1 (nothing written) when the intent has no brief.
_pir_index() {
  local init="$1" d root intent slug
  local -a args=()
  d=$(_pir_dir "$init") || return 1
  root=$(_pir_root "$init") || return 1
  intent=$(_pir_intent "$init") || return 1
  while IFS= read -r slug; do
    [ -n "$slug" ] && args+=("$(_pir_tid "$slug")" "${root}/${slug}/body.md")
  done < <(_pir_slugs "$init")
  mkdir -p "$d" || return 1
  _pir_index_files "$intent" "${args[@]}" | _pir_write "${d}/index.json" || return 1
  [ -s "${d}/index.json" ] || {
    rm -f "${d}/index.json"
    return 1
  }
}

# ── Derivation and verification (INIT wrappers) ────────────────────────────

# planner_initiative_review_derive_a <INIT>
# Reads _initiative/A-matrix.json; writes A-raw.json (the reference port's
# output, before dedupe), A.json (one finding per brief line) and derive.txt
# (stats JSON, findings=<n>, the log lines, UNENUMERATED lines). Prints
# `rows=<n> demoted=<n> unenumerated=<n> findings=<n>`.
# rc 0, 2 no result, 3 malformed, 1 no brief or a write error.
planner_initiative_review_derive_a() {
  local init="$1" d out
  d=$(_pir_dir "$init") || return 1
  [ -s "${d}/A-matrix.json" ] || return 2
  [ -s "${d}/index.json" ] || _pir_index "$init" || return 1
  out=$(_pir_derive_json "${d}/index.json" "${d}/A-matrix.json") && [ -n "$out" ] || return 3
  printf '%s' "$out" | _pir_jq '.findings' | _pir_write "${d}/A-raw.json" || return 1
  printf '%s' "$out" | _pir_jq '.findings' | _pir_dedupe "${d}/index.json" | _pir_jq . | _pir_write "${d}/A.json" || return 1
  printf '%s' "$out" | _pir_jq -r '
    (.stats | tojson), "findings=\(.findings | length)", .log[], (.unenumerated[] | "UNENUMERATED " + .)' |
    _pir_write "${d}/derive.txt" || return 1
  printf 'rows=%s demoted=%s unenumerated=%s findings=%s\n' \
    "$(printf '%s' "$out" | _pir_jq '.stats.rows')" \
    "$(printf '%s' "$out" | _pir_jq '.stats.demoted')" \
    "$(printf '%s' "$out" | _pir_jq '.unenumerated | length')" \
    "$(_pir_jq 'length' "${d}/A.json")"
}

# planner_initiative_review_verify_b <INIT>
# Reads _initiative/B.json; writes B-verified.json (the findings whose every
# quote verified, at most 12). Prints `findings=<n> unverified=<n>[ capped]`.
# rc 0, 2 no result, 3 malformed, 1 no brief or a write error.
planner_initiative_review_verify_b() {
  local init="$1" d out
  d=$(_pir_dir "$init") || return 1
  [ -s "${d}/B.json" ] || return 2
  [ -s "${d}/index.json" ] || _pir_index "$init" || return 1
  out=$(_pir_verify_b_json "${d}/index.json" "${d}/B.json") && [ -n "$out" ] || return 3
  printf '%s' "$out" | _pir_jq '.findings' | _pir_write "${d}/B-verified.json" || return 1
  printf '%s' "$out" | _pir_jq -r '"findings=\(.findings | length) unverified=\(.unverified)\(if .capped then " capped" else "" end)"'
}

# ── Shadow spawn-list hooks ────────────────────────────────────────────────

# planner_initiative_review_due <INIT>
# rc 0 when the flag is shadow, the gate run has a start hash, the review has
# not run (done) or been handed out (pending) for that hash, no revise round
# of this gate run has opened, and at least one draft exists. An intent with
# no brief records `skip … NO_BRIEF` once per gate run and is never due.
planner_initiative_review_due() {
  local init="$1" h d intent
  planner_initiative_review_enabled || return 1
  h=$(_pir_run_hash "$init") || return 1
  [ -n "$h" ] || return 1
  d=$(_pir_dir "$init") || return 1
  [ "$(_pir_read "${d}/done")" != "$h" ] || return 1
  [ "$(_pir_read "${d}/pending")" != "$h" ] || return 1
  if _pir_round_opened "$init"; then return 1; fi
  intent=$(_pir_intent "$init") || return 1
  if ! [ -f "$intent" ] || ! grep -qF '## Original Brief' "$intent"; then
    mkdir -p "$d" || return 1
    printf '%s\n' "$h" | _pir_write "${d}/done" || return 1
    planner_state_write "$init" "META" "initiative-review" "skip" "${h:0:12} NO_BRIEF" || true
    return 1
  fi
  [ -n "$(_pir_slugs "$init")" ] || return 1
  return 0
}

# _pir_prompt <A|B> <intent> <ticket-lines> <result> <files-read>
_pir_prompt() {
  local ck="$1" lower
  lower=$(printf '%s' "$1" | tr 'AB' 'ab')
  cat <<EOF
You are running as \`initiative-review-${lower}-agent\` (ticket-planner, planner-initiative-review,
checklist ${ck}). Follow your agent instructions exactly. Use only the Read and Write tools.

Files you may read (and nothing else; do not list directories, do not read any other path):
- Intent (its \`## Original Brief\` section is the brief): $2
$3
A ticket is named by the id shown before its path (for example \`$(_pir_tid example)\`): use that id
wherever your instructions ask for a ticket, never the path.

Write exactly this file:
- $4

Additionally write $5 listing every file you opened, one per line, honestly.
EOF
}

# planner_initiative_review_next <INIT>
# Writes _initiative/{A,B}-prompt.txt, clears the previous run's results and
# derived files, records the gate run hash in `pending`, and prints the two
# spawn lines:
#   _initiative\tinitiative-review-a\tticket-planner:initiative-review-a-agent\t<A-prompt>\t<A-matrix.json>
#   _initiative\tinitiative-review-b\tticket-planner:initiative-review-b-agent\t<B-prompt>\t<B.json>
# Call it only after planner_initiative_review_due returned 0.
planner_initiative_review_next() {
  local init="$1" d root intent h slug tickets="" ck lower res out=""
  d=$(_pir_dir "$init") || return 1
  root=$(_pir_root "$init") || return 1
  intent=$(_pir_intent "$init") || return 1
  h=$(_pir_run_hash "$init") || return 1
  [ -n "$h" ] || return 1
  mkdir -p "$d" || return 1
  while IFS= read -r slug; do
    [ -n "$slug" ] && tickets+="- Ticket $(_pir_tid "$slug"): ${root}/${slug}/body.md"$'\n'
  done < <(_pir_slugs "$init")
  rm -f "${d}/A-matrix.json" "${d}/B.json" "${d}/A-files-read.txt" "${d}/B-files-read.txt" \
    "${d}/index.json" "${d}/A-raw.json" "${d}/A.json" "${d}/derive.txt" "${d}/B-verified.json" \
    "${d}/findings.json"
  for ck in A B; do
    lower=$(printf '%s' "$ck" | tr 'AB' 'ab')
    if [ "$ck" = "A" ]; then res="${d}/A-matrix.json"; else res="${d}/B.json"; fi
    _pir_prompt "$ck" "$intent" "${tickets%$'\n'}" "$res" "${d}/${ck}-files-read.txt" |
      _pir_write "${d}/${ck}-prompt.txt" || return 1
    out+="${PLANNER_INITIATIVE_REVIEW_ID}"$'\t'"initiative-review-${lower}"$'\t'"ticket-planner:initiative-review-${lower}-agent"$'\t'"${d}/${ck}-prompt.txt"$'\t'"${res}"$'\n'
  done
  printf '%s\n' "$h" | _pir_write "${d}/pending" || return 1
  printf '%s' "$out"
}

# planner_initiative_review_apply <INIT>
# Settles a handed-out review (nothing to do without `pending`): derives A,
# verifies B, writes findings.json (A then B), one `fail … NOT_RUN` line per
# checklist that has no usable result and one `done` line when either ran;
# moves the hash from `pending` to `done`. No retry. Always rc 0 unless the
# initiative cannot be resolved: a shadow review never fails the gate.
planner_initiative_review_apply() {
  local init="$1" d h s ck rc a_out="" b_out="" a_n="-" b_n="-" unv="-" rows="-" dem="-" unen="-"
  d=$(_pir_dir "$init") || return 1
  [ -f "${d}/pending" ] || return 0
  h=$(_pir_read "${d}/pending")
  s="${h:0:12}"
  rm -f "${d}/index.json"
  for ck in A B; do
    if ! [ -s "${d}/index.json" ] && ! _pir_index "$init"; then
      rc=4
    elif [ "$ck" = "A" ]; then
      a_out=$(planner_initiative_review_derive_a "$init")
      rc=$?
    else
      b_out=$(planner_initiative_review_verify_b "$init")
      rc=$?
    fi
    case "$rc" in
    0) ;;
    2) planner_state_write "$init" "META" "initiative-review" "fail" "${s} ${ck} NOT_RUN no-result" || true ;;
    3) planner_state_write "$init" "META" "initiative-review" "fail" "${s} ${ck} NOT_RUN malformed" || true ;;
    *) planner_state_write "$init" "META" "initiative-review" "fail" "${s} ${ck} NOT_RUN no-brief" || true ;;
    esac
  done
  if [ -n "$a_out" ]; then
    a_n=$(_pir_jq 'length' "${d}/A.json")
    rows=$(sed -n 's/.*rows=\([0-9]*\).*/\1/p' <<<"$a_out")
    dem=$(sed -n 's/.*demoted=\([0-9]*\).*/\1/p' <<<"$a_out")
    unen=$(sed -n 's/.*unenumerated=\([0-9]*\).*/\1/p' <<<"$a_out")
  fi
  if [ -n "$b_out" ]; then
    b_n=$(_pir_jq 'length' "${d}/B-verified.json")
    unv=$(sed -n 's/.*unverified=\([0-9]*\).*/\1/p' <<<"$b_out")
  fi
  if [ -n "$a_out" ] || [ -n "$b_out" ]; then
    _pir_jq -s '(.[0] // []) + (.[1] // [])' \
      <(if [ -n "$a_out" ]; then cat "${d}/A.json"; else echo '[]'; fi) \
      <(if [ -n "$b_out" ]; then cat "${d}/B-verified.json"; else echo '[]'; fi) |
      _pir_write "${d}/findings.json" || true
    planner_state_write "$init" "META" "initiative-review" "done" \
      "${s} A=${a_n} B=${b_n} unverified=${unv} rows=${rows} demoted=${dem} unenumerated=${unen}" || true
  fi
  printf '%s\n' "$h" | _pir_write "${d}/done" || true
  rm -f "${d}/pending"
  return 0
}

# planner_initiative_review_report <INIT>
# The advisory section for the gate's pass and halt reports. Prints nothing
# when the flag is not shadow or the latest review has no finding.
planner_initiative_review_report() {
  local init="$1" d n
  planner_initiative_review_enabled || return 0
  d=$(_pir_dir "$init") || return 0
  [ -s "${d}/findings.json" ] || return 0
  n=$(_pir_jq 'length' "${d}/findings.json" 2>/dev/null) || return 0
  [ "${n:-0}" -gt 0 ] || return 0
  printf '\n## Initiative review (shadow: advisory, nothing routed to revise)\n\n'
  _pir_jq -r '
    def one: tostring | gsub("[\r\n]+"; " ");
    .[] | if .checklist == "A" then
      "- \(.id | one) [\(.kind | one)] brief line \(.brief_line | one): \"\(.quotes[0].text | one)\" (\(.problem | one)) owner \(.proposed_owner | one)"
    else
      "- \(.id | one) [\(.kind | one), \(.severity | one)] \(.tickets | map(one) | join(", ")): \(.problem | one) owner \(.proposed_owner | one)"
    end' "${d}/findings.json"
}
