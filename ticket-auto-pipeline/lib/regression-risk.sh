#!/usr/bin/env bash
# regression-risk.sh — the Regression Risk gate of ticket-implement Step 1
# (GitHub #771), as deterministic bash.
#
# ticket-appraise-exec Step 3.5 writes a `## ⚠️ Regression Risk` section into
# notes.md (through lib/regression-guard.sh, GitHub #823) when the plan
# conflicts with, or replaces without depending on, a file a prior fix
# touched. In semi-auto and manual mode a person must acknowledge that risk
# before implementation starts. In auto mode the risk is recorded and the
# ticket proceeds (auto-mode-no-complexity-hold D5); see `check` below.
#
# Two append-only lists in the ticket's local manifest carry the gate.
# notes.md is only where the risk is described:
#
#   "regression_risks": [{"risk": "<sha256>", "recorded_at": "<ISO>",
#                         "plain": true|false, "body": "<text>"|null}]
#       Every version of the risk that was ever seen. Written by `record`
#       (ticket-appraise-exec, right after the section is written) and by
#       `check` for any section it sees. Entries are never changed or
#       removed. `body` is kept only for plain text (regression_risk_plain).
#   "regression_acks": [{"risk": "<sha256>", "provenance": "human",
#                        "by": "<who>", "at": "<ISO>", "note": "<optional>"}]
#       A person acknowledged that version. Written only by
#       regression_ack_record below, which the two operator scripts call:
#       lib/regression-ack.sh and skills/ticket-approve/approve.sh.
#
# Outside auto mode the gate passes only when EVERY recorded risk has a human
# acknowledgement. So none of these clears it: changing `**Status:** UNACKNOWLEDGED` to
# `ACKNOWLEDGED` by hand, deleting or renaming the section, or putting an
# earlier, already acknowledged text back while a later version was never
# acknowledged.
#
# One rule for failures: whatever cannot be read, parsed, hashed or written
# is not a pass. `check` exits 0 only on a positive `clear` or `pass`; a tool
# that fails, a manifest that is missing, unreadable or not the expected
# shape, a notes.md with a NUL byte, and a section that cannot be recorded
# all end in exit 1 (hold) or exit 2 (could not evaluate). The caller treats
# every non-zero exit as a stop.
#
# Sourced:
#   regression_risk_body <notes.md>         normalised section text; rc 1 = no section, 2 = unreadable
#   regression_risk_fingerprint <notes.md>  64-hex sha256 of that text; same rc
#   regression_risk_text_sha <text>         the same hash of a given text
#   regression_risk_plain <text>            0 when text is valid UTF-8 with no control or invisible character
#   regression_risk_state <TID>             sets RR_MANIFEST; rc 2 unless the manifest is usable
#   regression_risk_recorded <TID>          recorded risk shas, oldest first
#   regression_risk_outstanding <TID>       recorded shas with no human acknowledgement
#   regression_risk_ack_json <TID>          the latest human acknowledgement, or nothing
#   regression_ack_collect <TID> [<notes.md>]
#   regression_ack_unchanged <TID>
#   regression_ack_record <TID> <by> <note> <via> <risk sha>...
#       The acknowledgement itself, shared by lib/regression-ack.sh and
#       skills/ticket-approve/approve.sh (one-approval-action). See the
#       block above the functions. They return, never exit, and never ask:
#       the caller owns the terminal check, the prompt and the exit codes.
#
# CLI:
#   regression-risk.sh record <TID> [<notes.md>]
#     Records the section's fingerprint. Prints
#     REGRESSION_RISK_RECORDED=<12 hex>|none. Exit 0, 1 the manifest write
#     failed (the caller stops), 2 could not evaluate.
#   regression-risk.sh check <TID> [<notes.md>] [--log-file <pipeline log>]
#     Prints REGRESSION_RISK_GATE=clear|pass|recorded|hold and
#     REGRESSION_RISK_ID=<12 hex>.
#     clear    no section and nothing ever recorded                   exit 0
#     pass     every recorded risk has a human acknowledgement        exit 0
#              log: IMPLEMENT|regression-risk|done|acknowledged: risk=…; provenance=human; by=…; at=…
#     recorded auto mode only: a risk no person acknowledged, and the
#              record can be trusted (reason unacknowledged,
#              risk-changed or earlier-risk)                          exit 0
#              log: IMPLEMENT|regression-risk|done|recorded, not gated (auto): risk=…
#              outbox: regression-risk-recorded {risk}, once per risk
#              version (idem <TID>:regression-recorded:<12 hex>)
#              No acknowledgement is written, by anyone: the manifest
#              keeps the version as unacknowledged.
#     hold     anything else                                          exit 1
#              log: META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=…; risk=…
#              outbox: gate-held, once per risk
#     could not evaluate (see the rule above)                         exit 2
#     The mode is the effective mode of the log named by --log-file
#     (lib/autonomy.sh autonomy_effective: the strictest META|autonomy
#     line). No --log-file, a log that cannot be read, a log with no such
#     line, or autonomy.sh missing all read as manual, so the gate holds as
#     it always did. The mode never comes from the environment. The reasons
#     section-removed, record-failed, hand-edit and provenance mean the
#     record itself cannot be trusted and hold in every mode. In auto mode a
#     `**Status:** ACKNOWLEDGED` line in notes.md always holds as hand-edit,
#     also beside a changed or an earlier risk.
#     Hold reasons: unacknowledged, risk-changed (the section differs from
#     what was acknowledged), earlier-risk (the section as it stands is
#     acknowledged, another recorded version is not), section-removed,
#     record-failed (the section could not be written to the manifest),
#     hand-edit (notes.md says ACKNOWLEDGED, the manifest does not),
#     provenance (an entry that is not a human's).
#   regression-risk.sh fingerprint <notes.md>
#
# What this does not guarantee: the manifest is a file an agent can write.
# The gate stops an agent that edits notes.md or skips a step; it does not
# stop one that rewrites the manifest by hand.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active. Repo convention.

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_managed() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_RR_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# regression_risk_body <notes.md>
# Every line of every Regression Risk section, whitespace-normalised. A
# section starts at a heading of any level (two or more `#`, up to three
# leading spaces) whose text contains "regression risk" in any case, and ends
# at the next heading of the same or a higher level. Dropped: the heading,
# blank lines, and exactly three boilerplate lines, matched as whole lines:
# the status line (`**Status:** UNACKNOWLEDGED` / `ACKNOWLEDGED`) and the two
# fixed instruction lines ticket-appraise-exec has written. Any other line is
# part of the risk, including one that only starts with `**Status:**` or `→`.
# rc 0 a section was found, 1 none, 2 the file is unreadable, holds a NUL
# byte (awk and bash both drop text after one) or awk failed.
regression_risk_body() {
  local notes="$1" rc=0
  local notes_view
  wz_view "$notes" && [ -f "$notes" ] && [ -r "$notes" ] || return 2
  notes_view="$_WZ_PATH"
  LC_ALL=C tr -d '\000' <"$notes_view" | cmp -s - "$notes_view" || return 2
  awk '
    function hlevel(s,   n) { sub(/^ +/, "", s); n = 0; while (substr(s, n + 1, 1) == "#") n++; return n }
    {
      gsub(/\r/, "")
      line = $0
    }
    line ~ /^ ? ? ?##+[ \t]/ {
      lv = hlevel(line)
      if (tolower(line) ~ /regression risk/) { insec = 1; seclv = lv; found = 1; next }
      if (insec && lv <= seclv) insec = 0
      if (!insec) next
    }
    !insec { next }
    {
      gsub(/[ \t]+/, " ", line)
      sub(/^ /, "", line); sub(/ $/, "", line)
      if (line == "") next
      if (line ~ /^\*\*Status:\*\* ?(UNACKNOWLEDGED|ACKNOWLEDGED)$/) next
      if (line ~ /^→ Edit this file and change Status to `ACKNOWLEDGED` before running `\/ticket-implement [A-Za-z{}-]+[0-9]*`\.$/) next
      if (line ~ /^→ A person acknowledges this from a terminal: `bash ~\/\.claude\/skills\/lib\/regression-ack\.sh [A-Za-z{}-]+[0-9]*`\. An edit here does not\.$/) next
      print line
    }
    END { exit(found ? 0 : 1) }
  ' "$notes_view" || rc=$?
  case "$rc" in 0 | 1) return "$rc" ;; *) return 2 ;; esac
}

# regression_risk_text_sha <text> — rc 2 when no sha256 tool gives 64 hex.
regression_risk_text_sha() {
  local sum=""
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$1" | sha256sum | awk '{print $1}') || sum=""
  elif command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$1" | shasum -a 256 | awk '{print $1}') || sum=""
  fi
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 2
  printf '%s\n' "$sum"
}

regression_risk_fingerprint() {
  local body rc=0
  body=$(regression_risk_body "$1") || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  regression_risk_text_sha "$body"
}

# regression_risk_plain <text>
# 0 only when the text is safe to put on a person's terminal as it is: valid
# UTF-8 (iconv is the validator) with no C0 control but tab and newline, no
# DEL, no C1 control (U+0080–U+009F), no zero-width or direction mark
# (U+200B–U+200F, U+202A–U+202E, U+2066–U+2069). Bytes are matched by bash
# itself in the C locale, so no grep flavour is involved; a missing or
# failing iconv is "not plain".
regression_risk_plain() {
  local LC_ALL=C s="$1"
  case "$s" in
  *[$'\001'-$'\010'$'\013'-$'\037'$'\177']*) return 1 ;;
  *$'\xc2'[$'\x80'-$'\x9f']*) return 1 ;;
  *$'\xe2\x80'[$'\x8b'-$'\x8f']* | *$'\xe2\x80'[$'\xaa'-$'\xae']*) return 1 ;;
  *$'\xe2\x81'[$'\xa6'-$'\xa9']*) return 1 ;;
  esac
  command -v iconv >/dev/null 2>&1 || return 1
  printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || return 1
  return 0
}

# regression_risk_hand_edited <notes.md> — 0 when a `**Status:** ACKNOWLEDGED`
# line stands in the file (the retired hand-edit acknowledgement). Only
# names the reason of a hold; never part of the verdict.
regression_risk_hand_edited() {
  grep -qE '^[[:space:]]*\*\*Status:\*\*[[:space:]]*ACKNOWLEDGED[[:space:]]*$' "$1" 2>/dev/null
}

# regression_risk_state <TID>
# Sets RR_MANIFEST to the ticket's manifest after checking it can carry the
# gate: it exists (created when absent), parses, and regression_risks /
# regression_acks are arrays of objects when present. rc 2 otherwise: the
# gate cannot be evaluated, which is never a pass.
regression_risk_state() {
  local tid="$1" path
  RR_MANIFEST=""
  command -v jq >/dev/null 2>&1 || return 2
  declare -f ensure_ticket_manifest >/dev/null 2>&1 ||
    source "$_RR_LIB_DIR/manifest-write.sh" 2>/dev/null || return 2
  # RR_STATE_READ_ONLY (set by regression_ack_collect, as a local): a missing
  # manifest is "not usable", never created.
  if [ -z "${RR_STATE_READ_ONLY:-}" ]; then
    ensure_ticket_manifest "$tid" >/dev/null 2>&1 || return 2
  fi
  path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 2
  [ -f "$path" ] && [ -r "$path" ] || return 2
  jq -es '.[] | type == "object"
    and ((.regression_risks // []) | type == "array" and all(.[]; type == "object" and (.risk | type == "string")))
    and ((.regression_acks // []) | type == "array" and all(.[]; type == "object" and (.risk | type == "string")))' \
    "$path" >/dev/null 2>&1 || return 2
  RR_MANIFEST="$path"
}

# The three readers below need regression_risk_state to have passed in this
# shell: they read RR_MANIFEST and fail (rc 2) without it.
regression_risk_recorded() {
  [ -n "${RR_MANIFEST:-}" ] || return 2
  jq -r '(.regression_risks // [])[] | .risk' "$RR_MANIFEST" || return 2
}

regression_risk_outstanding() {
  [ -n "${RR_MANIFEST:-}" ] || return 2
  jq -r '(.regression_acks // []) as $a
    | (.regression_risks // [])[] | .risk as $r
    | select(($a | any(.risk == $r and .provenance == "human")) | not) | $r' \
    "$RR_MANIFEST" || return 2
}

regression_risk_ack_json() {
  [ -n "${RR_MANIFEST:-}" ] || return 2
  jq -c '[(.regression_acks // [])[] | select(.provenance == "human")] | last // empty' \
    "$RR_MANIFEST" || return 2
}

# _rr_record <TID> <sha> <body> — append this version to the recorded list
# unless it is there, then confirm it is. rc 1 when it is not on record
# afterwards, whatever the reason.
_rr_record() {
  local tid="$1" sha="$2" body="$3" recorded plain=true
  recorded=$(regression_risk_recorded "$tid") || return 1
  if ! grep -qxF "$sha" <<<"$recorded"; then
    regression_risk_plain "$body" || plain=false
    set_ticket_regression_risk "$tid" "$sha" "$body" "$plain" >/dev/null 2>&1 || return 1
    recorded=$(regression_risk_recorded "$tid") || return 1
  fi
  grep -qxF "$sha" <<<"$recorded"
}

# _rr_resolve <TID> <notes-arg> — sets RR_NOTES and RR_MANIFEST; rc 2 with a
# message when the ticket id is bad, notes.md is not found, REPOS_ROOT
# cannot be resolved or the manifest is not usable.
_rr_resolve() {
  local tid="$1" notes="${2:-}" dir
  [[ "$tid" =~ ^[A-Z]+-[0-9]+$ ]] || {
    echo "regression-risk: invalid ticket id '$tid'" >&2
    return 2
  }
  if [ -z "$notes" ]; then
    declare -f resolve_ticket_dir >/dev/null 2>&1 || source "$_RR_LIB_DIR/ticket-dir.sh" 2>/dev/null || true
    dir=$(resolve_ticket_dir "$tid" . 2>/dev/null) || dir=""
    [ -z "$dir" ] || notes="$dir/notes.md"
  fi
  if [ -z "$notes" ] || [ ! -f "$notes" ]; then
    echo "regression-risk: notes.md for $tid not found — pass its path as the last argument" >&2
    return 2
  fi
  if [ -z "${REPOS_ROOT:-}" ] && [ -f "$_RR_LIB_DIR/ticket-env.sh" ]; then
    # shellcheck source=/dev/null
    source "$_RR_LIB_DIR/ticket-env.sh" "$tid" 2>/dev/null || true
  fi
  if [ -z "${REPOS_ROOT:-}" ]; then
    echo "regression-risk: REPOS_ROOT is not set — the gate cannot read the ticket manifest for $tid. Export REPOS_ROOT and retry." >&2
    return 2
  fi
  regression_risk_state "$tid" || {
    echo "regression-risk: the manifest for $tid is missing, unreadable or not in the expected shape — the gate cannot be evaluated. Nothing proceeds until it is repaired." >&2
    return 2
  }
  RR_NOTES="$notes"
}

# _rr_section <notes.md> — sets RR_BODY and RR_SHA ("" when there is no
# section). rc 2 with a message when the section cannot be read or hashed.
_rr_section() {
  local rc=0
  RR_BODY="" RR_SHA=""
  RR_BODY=$(regression_risk_body "$1") || rc=$?
  if [ "$rc" -eq 1 ]; then
    RR_BODY=""
    return 0
  elif [ "$rc" -ne 0 ]; then
    echo "regression-risk: $1 could not be read as text (unreadable, a NUL byte, or awk failed) — the gate cannot be evaluated" >&2
    return 2
  fi
  RR_SHA=$(regression_risk_text_sha "$RR_BODY") || {
    RR_SHA=""
    echo "regression-risk: no sha256 tool (sha256sum or shasum) — cannot fingerprint the risk" >&2
    return 2
  }
}

# ── The acknowledgement: collect, check, record ──────────────────────────────
# One implementation for the two actuators that may record a person's
# acknowledgement: lib/regression-ack.sh and skills/ticket-approve/approve.sh.
# Neither function asks anything or checks for a terminal; the caller does
# both, shows exactly RR_ACK_DISPLAY, and passes to the record step exactly
# the ids it showed.
#
# Every result is a global. RR_ACK_RC is also the return value:
#   0 done                         4 agent or fleetd-worker context (record)
#   1 a tool or a write failed     5 no risk on record
#   3 notes.md or the manifest     6 changed while on screen (nothing recorded)
#     is not usable                7 the text cannot be shown safely, or does
#                                    not match its id
# RR_ACK_MSG is the reason, with no prefix, or "" when a helper already
# wrote it to stderr (_rr_resolve, _rr_section).

# _rr_ack_fail <rc> <msg> — sets RR_ACK_RC / RR_ACK_MSG, returns rc.
_rr_ack_fail() {
  RR_ACK_RC="$1"
  RR_ACK_MSG="${2:-}"
  return "$1"
}

# _rr_ack_outstanding <TID> <current sha|""> — the versions with no human
# acknowledgement, oldest first: the recorded ones (regression_risk_outstanding)
# and, last, the section as it stands when it is not on record yet. Reads
# only. rc 2 when the manifest cannot be read.
_rr_ack_outstanding() {
  local tid="$1" cur="$2" out known
  out=$(regression_risk_outstanding "$tid") || return 2
  [ -z "$out" ] || printf '%s\n' "$out"
  [ -n "$cur" ] || return 0
  known=$(jq -r --arg r "$cur" \
    '[((.regression_risks // [])[] | select(.risk == $r)),
      ((.regression_acks // [])[] | select(.risk == $r and .provenance == "human"))] | length' \
    "$RR_MANIFEST") || return 2
  [[ "$known" =~ ^[0-9]+$ ]] || return 2
  [ "$known" -ne 0 ] || printf '%s\n' "$cur"
}

# regression_ack_collect <TID> [<notes.md>]
# Read-only: resolves notes.md and the manifest, reads the section, lists the
# versions no person has acknowledged, and checks every text that would be
# shown (it hashes to the id it is shown under, and is plain). It writes
# nothing: not the manifest (a missing one is rc 3, never created), not the
# log, not the outbox. The section as it stands is recorded later, by
# regression_ack_record, after the person confirmed.
# Sets:
#   RR_ACK_RC, RR_ACK_MSG   see above (0, 1, 3, 5 or 7)
#   RR_ACK_NOTES            the notes.md that was read
#   RR_ACK_CUR              sha256 of the section as it stands, "" for none
#   RR_ACK_OUTSTANDING      array: full sha256 of each version to acknowledge,
#                           oldest first; empty when nothing is left
#   RR_ACK_LAST             the last of them (its first 12 hex is the answer)
#   RR_ACK_DISPLAY          array: the lines to show, one block per version
#                           (a blank line, a `--- risk <12 hex>: … ---` line,
#                           the text indented by two spaces)
#   RR_ACK_WITHHELD         how many of them have no stored text (recorded as
#                           not plain); their block says so
#   RR_ACK_WARN_REMOVED     one line, set when notes.md has no section now
#   RR_ACK_WARN_STALE       one line, set when notes.md shows a version that
#                           is acknowledged while another is not
# Also leaves RR_MANIFEST, RR_NOTES, RR_SHA and RR_BODY set.
regression_ack_collect() {
  local tid="$1" notes_arg="${2:-}" RR_STATE_READ_ONLY=1
  local recorded outstanding_text r body entry sum
  RR_ACK_RC=0 RR_ACK_MSG="" RR_ACK_NOTES="" RR_ACK_CUR="" RR_ACK_LAST=""
  RR_ACK_WITHHELD=0 RR_ACK_WARN_REMOVED="" RR_ACK_WARN_STALE=""
  declare -ga RR_ACK_OUTSTANDING=() RR_ACK_DISPLAY=()

  _rr_resolve "$tid" "$notes_arg" || {
    _rr_ack_fail 3 ""
    return 3
  }
  local notes="$RR_NOTES"
  RR_ACK_NOTES="$notes"
  # The section as it stands: read once, here. This text is what is shown,
  # hashed and, after the confirmation, recorded and acknowledged.
  _rr_section "$notes" || {
    _rr_ack_fail 7 ""
    return 7
  }
  local cur="$RR_SHA" cur_body="$RR_BODY"
  RR_ACK_CUR="$cur"
  if [ -n "$cur" ]; then
    regression_risk_plain "$cur_body" || {
      _rr_ack_fail 7 "the Regression Risk section for $tid (risk ${cur:0:12}) is not plain text: it holds control or invisible characters, or is not valid UTF-8. Such text can hide or rewrite what a terminal shows, so nothing is displayed and nothing is acknowledged. Inspect it with 'cat -v $notes', have the section rewritten as plain text, then run this again."
      return 7
    }
  fi

  recorded=$(regression_risk_recorded "$tid") || {
    _rr_ack_fail 3 "the manifest for $tid could not be read"
    return 3
  }
  if [ -z "$recorded" ] && [ -z "$cur" ]; then
    _rr_ack_fail 5 "$notes has no Regression Risk section and no risk is recorded for $tid — nothing to acknowledge"
    return 5
  fi
  outstanding_text=$(_rr_ack_outstanding "$tid" "$cur") || {
    _rr_ack_fail 3 "the manifest for $tid could not be read"
    return 3
  }
  while IFS= read -r r; do
    [ -z "$r" ] || RR_ACK_OUTSTANDING+=("$r")
  done <<<"$outstanding_text"
  [ "${#RR_ACK_OUTSTANDING[@]}" -gt 0 ] || return 0

  # Every version is checked before anything is shown: its id is a sha256,
  # and the text to be shown hashes to exactly that id and is plain.
  local -A show=() withheld=()
  for r in "${RR_ACK_OUTSTANDING[@]}"; do
    [[ "$r" =~ ^[0-9a-f]{64}$ ]] || {
      _rr_ack_fail 7 "the manifest for $tid holds a recorded risk whose id is not a sha256 — it was not written by the pipeline. Nothing is acknowledged."
      return 7
    }
    if [ "$r" = "$cur" ]; then
      body="$cur_body"
    else
      entry=$(jq -c --arg r "$r" '[(.regression_risks // [])[] | select(.risk == $r)] | if length == 1 then .[0] else error("ambiguous") end' "$RR_MANIFEST") || {
        _rr_ack_fail 7 "the manifest for $tid has no single entry for risk ${r:0:12}. Nothing is acknowledged."
        return 7
      }
      if [ "$(jq -r '.plain | tostring' <<<"$entry")" != "true" ]; then
        withheld[$r]=1
        RR_ACK_WITHHELD=$((RR_ACK_WITHHELD + 1))
        continue
      fi
      body=$(jq -r 'if (.body | type) == "string" then .body else error("no body") end' <<<"$entry") || {
        _rr_ack_fail 7 "risk ${r:0:12} for $tid has no recorded text. Nothing is acknowledged."
        return 7
      }
    fi
    sum=$(regression_risk_text_sha "$body") || {
      _rr_ack_fail 1 "no sha256 tool (sha256sum or shasum)"
      return 1
    }
    [ "$sum" = "$r" ] || {
      _rr_ack_fail 7 "the text recorded for risk ${r:0:12} does not match its id: what would be shown is not what would be acknowledged. The manifest for $tid was changed outside the pipeline. Nothing is acknowledged."
      return 7
    }
    regression_risk_plain "$body" || {
      _rr_ack_fail 7 "the text recorded for risk ${r:0:12} is not plain text. Nothing is displayed and nothing is acknowledged."
      return 7
    }
    show[$r]="$body"
  done

  RR_ACK_LAST="${RR_ACK_OUTSTANDING[$((${#RR_ACK_OUTSTANDING[@]} - 1))]}"
  local line
  for r in "${RR_ACK_OUTSTANDING[@]}"; do
    RR_ACK_DISPLAY+=("")
    if [ "$r" = "$cur" ]; then
      RR_ACK_DISPLAY+=("--- risk ${r:0:12}: the section as notes.md has it now ---")
    else
      RR_ACK_DISPLAY+=("--- risk ${r:0:12}: recorded earlier; notes.md no longer says this ---")
    fi
    if [ -n "${withheld[$r]:-}" ]; then
      RR_ACK_DISPLAY+=("  !! This version held control or invisible characters when it was recorded.")
      RR_ACK_DISPLAY+=("  !! Its text was not kept and cannot be shown. You are acknowledging a")
      RR_ACK_DISPLAY+=("  !! version you cannot read here. Ask what it said before you go on.")
    else
      while IFS= read -r line; do
        RR_ACK_DISPLAY+=("  $line")
      done <<<"${show[$r]}"
    fi
  done
  if [ -z "$cur" ]; then
    RR_ACK_WARN_REMOVED="notes.md no longer has a Regression Risk section. Find out why before you acknowledge."
  elif [ "$RR_ACK_LAST" != "$cur" ]; then
    RR_ACK_WARN_STALE="notes.md now shows a version that is already acknowledged. The text above is what is not."
  fi
  return 0
}

# regression_ack_unchanged <TID>
# Read-only, after regression_ack_collect in the same shell: is what was
# shown still what stands? Re-reads the section and the versions waiting for
# a person. Sets RR_ACK_RC / RR_ACK_MSG: 0 the same, 6 the section or the
# list changed, 7 the section cannot be read, 3 the manifest cannot.
regression_ack_unchanged() {
  local tid="$1" now r shown=""
  RR_ACK_RC=0 RR_ACK_MSG=""
  if [ -z "${RR_ACK_NOTES:-}" ] || [ -z "${RR_MANIFEST:-}" ]; then
    _rr_ack_fail 1 "nothing was collected for $tid"
    return 1
  fi
  _rr_section "$RR_ACK_NOTES" || {
    _rr_ack_fail 7 ""
    return 7
  }
  [ "$RR_SHA" = "$RR_ACK_CUR" ] || {
    _rr_ack_fail 6 "notes.md changed while the risk was on screen. Nothing was recorded; run this again."
    return 6
  }
  now=$(_rr_ack_outstanding "$tid" "$RR_ACK_CUR") || {
    _rr_ack_fail 3 "the manifest for $tid could not be read"
    return 3
  }
  for r in "${RR_ACK_OUTSTANDING[@]}"; do
    shown="${shown:+$shown$'\n'}$r"
  done
  [ "$now" = "$shown" ] || {
    _rr_ack_fail 6 "the recorded versions of the risk for $tid changed while they were on screen. Nothing was recorded; run this again."
    return 6
  }
  return 0
}

# regression_ack_record <TID> <by> <note> <via> <risk sha>...
# After the person confirmed, and after regression_ack_collect in the same
# shell (it reads RR_ACK_NOTES, RR_ACK_CUR, RR_ACK_OUTSTANDING, RR_MANIFEST).
# Re-reads the section (rc 6 when it is no longer what was shown; nothing is
# written), records the section as it stands in the manifest, then writes one
# human acknowledgement for each sha given and for no other. A sha that
# regression_ack_collect did not list is refused before any write (rc 1): an
# acknowledgement covers only what was shown. When a version is still
# unacknowledged afterwards (one was recorded meanwhile, or the caller passed
# fewer than were shown) it is rc 1 and no event is written; what was written
# stays. Then one `gate-released` outbox event per sha
# ({provenance: "human", gate: "regression-risk", risk[, via]}, idem
# `<TID>:regression-ack:<12 hex>`), fail-soft: the manifest fact is the record
# the gate reads.
# <by> is cleaned here (newline, CR, pipe, semicolon to spaces; not plain or
# empty becomes "unknown"). <note> must be plain, one line, or "". <via> is
# "" (regression-ack.sh) or a lower-case word naming the other actuator
# ("approve"); it is evidence for a report, never a gate input.
# Refused (rc 4) in an agent or fleetd-worker context, before anything is
# read; set_ticket_regression_ack refuses the same on its own.
# Sets RR_ACK_RC / RR_ACK_MSG, and:
#   RR_ACK_ACKED           how many acknowledgements this call wrote or found
#   RR_ACK_EVENT           written | failed | "" (no event was attempted)
#   RR_ACK_EVENTS_FAILED   how many events could not be written
regression_ack_record() {
  local tid="$1" by="${2:-}" note="${3:-}" via="${4:-}"
  RR_ACK_RC=0 RR_ACK_MSG="" RR_ACK_ACKED=0 RR_ACK_EVENT="" RR_ACK_EVENTS_FAILED=0
  if [ $# -lt 5 ]; then
    _rr_ack_fail 1 "no risk to acknowledge was given for $tid"
    return 1
  fi
  shift 4
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
    _rr_ack_fail 4 "a regression-risk acknowledgement is a person's — refused in an agent or fleetd-worker context"
    return 4
  fi
  if [ -z "${RR_ACK_NOTES:-}" ] || [ -z "${RR_MANIFEST:-}" ]; then
    _rr_ack_fail 1 "nothing was collected for $tid"
    return 1
  fi
  [[ "$via" =~ ^[a-z-]*$ ]] || {
    _rr_ack_fail 1 "invalid via '$via'"
    return 1
  }
  if [ -n "$note" ] && { ! regression_risk_plain "$note" || [[ "$note" == *$'\n'* ]]; }; then
    _rr_ack_fail 1 "the note is not plain text"
    return 1
  fi
  local r s shown
  for r in "$@"; do
    shown=false
    for s in "${RR_ACK_OUTSTANDING[@]}"; do
      [ "$s" != "$r" ] || shown=true
    done
    if ! [[ "$r" =~ ^[0-9a-f]{64}$ ]] || ! $shown; then
      _rr_ack_fail 1 "a risk that was not shown cannot be acknowledged. Nothing was recorded."
      return 1
    fi
  done
  by=$(printf '%s' "$by" | tr '\n\r|;' '    ') || by="unknown"
  regression_risk_plain "$by" || by="unknown"
  [ -n "$by" ] || by="unknown"

  # notes.md must still say what was shown: a section changed while the
  # person was reading is not what they acknowledged.
  _rr_section "$RR_ACK_NOTES" || {
    _rr_ack_fail 7 ""
    return 7
  }
  [ "$RR_SHA" = "$RR_ACK_CUR" ] || {
    _rr_ack_fail 6 "notes.md changed while the risk was on screen. Nothing was recorded; run this again."
    return 6
  }
  if [ -n "$RR_SHA" ]; then
    _rr_record "$tid" "$RR_SHA" "$RR_BODY" || {
      _rr_ack_fail 1 "could not record the risk in the manifest for $tid"
      return 1
    }
  fi

  for r in "$@"; do
    set_ticket_regression_ack "$tid" "$r" human "$by" "$note" || {
      _rr_ack_fail 1 "manifest write failed for $tid"
      return 1
    }
    RR_ACK_ACKED=$((RR_ACK_ACKED + 1))
  done
  local left
  left=$(regression_risk_outstanding "$tid") || {
    _rr_ack_fail 1 "the manifest for $tid could not be read back"
    return 1
  }
  [ -z "$left" ] || {
    _rr_ack_fail 1 "the manifest still shows an unacknowledged risk after the write"
    return 1
  }
  # One gate-released record per acknowledged risk; fail-soft, the manifest
  # fact is the record the gate reads.
  RR_ACK_EVENT="written"
  for r in "$@"; do
    (
      source "$_RR_LIB_DIR/events.sh" 2>/dev/null || exit 1
      emit_event --idem "${tid}:regression-ack:${r:0:12}" "$tid" gate-released \
        "$(jq -nc --arg r "$r" --arg v "$via" \
          '{provenance: "human", gate: "regression-risk", risk: $r} + (if $v == "" then {} else {via: $v} end)')"
    ) >/dev/null 2>&1 || {
      RR_ACK_EVENT="failed"
      RR_ACK_EVENTS_FAILED=$((RR_ACK_EVENTS_FAILED + 1))
    }
  done
  return 0
}

_rr_record_cli() {
  local tid="$1"
  _rr_resolve "$1" "${2:-}" || return 2
  _rr_section "$RR_NOTES" || return 2
  if [ -z "$RR_SHA" ]; then
    echo "REGRESSION_RISK_RECORDED=none"
    return 0
  fi
  _rr_record "$tid" "$RR_SHA" "$RR_BODY" || {
    echo "regression-risk: could not record the risk in the manifest for $tid — stop; do not continue without it" >&2
    return 1
  }
  echo "REGRESSION_RISK_RECORDED=${RR_SHA:0:12}"
}

# _rr_mode <log-file> — the ticket's effective autonomy mode, for `check`
# only. Anything that cannot be read is `manual` (the gate holds).
_rr_mode() {
  local log="${1:-}"
  [ -n "$log" ] || {
    echo "manual"
    return 0
  }
  declare -f autonomy_effective >/dev/null 2>&1 ||
    source "$_RR_LIB_DIR/autonomy.sh" 2>/dev/null || true
  if declare -f autonomy_effective >/dev/null 2>&1; then
    autonomy_effective "$log"
  else
    echo "manual"
  fi
}

# _rr_managed — a managed deployment: a person's decision is in fleetd's
# ledger, and no command acknowledges a risk.
_rr_managed() {
  declare -f wz_managed >/dev/null 2>&1 && wz_managed
}

# regression_risk_repair <TID> <reason> — managed only: what ends a stop, one
# paragraph. fleet-notify.sh's _fleet_risk_repair says the same in Slack and
# on the tracker (lib/tests/test-fleet-notify.sh holds the two equal).
regression_risk_repair() {
  local again="Then start $1 again in the dashboard."
  case "$2" in
  section-removed) echo "Put the Regression Risk section back into the ticket's notes.md; its text is in the ticket's manifest, under regression_risks. $again It is a change of the plan, so the plan is approved again, with the risk in it." ;;
  hand-edit) echo "Delete the line \"**Status:** ACKNOWLEDGED\" from the ticket's notes.md: nobody acknowledged the risk there. $again It is a change of the plan, so the plan is approved again, with the risk in it." ;;
  provenance) echo "Delete the entries of regression_acks from the ticket's manifest: they are not a person's. $again" ;;
  record-failed) echo "Make the ticket's manifest file writable again (permissions, disk). $again" ;;
  *) echo "Start $1 in the dashboard: fleetd gives its worker the approved plan, and the risk is part of that plan." ;;
  esac
}

# _rr_approved <TID> — managed only: prints the folder of control's copy of
# the approved plan for this worker. The approval covers the risk, which is in
# the notes.md of that copy.
_rr_approved() {
  _rr_managed || return 1
  declare -f control_plan_copy >/dev/null 2>&1 ||
    source "$_RR_LIB_DIR/control-facts.sh" 2>/dev/null || return 1
  control_plan_copy "$1" 2>/dev/null
}

# _rr_approved_all <copy> <sha of the copy's own risk> <TID> — true when every
# version on record was shown to the person who approved the plan, or when the
# approval was the pipeline's own. Control writes the list next to the copy
# (`approved-risks`); without it no earlier version was shown.
_rr_approved_all() {
  local list="$1/approved-risks" r
  [ -f "$list" ] && grep -qxF 'by=policy' "$list" && return 0
  while IFS= read -r r; do
    [ -z "$r" ] || [ "$r" = "$2" ] || grep -qxF "$r" "$list" 2>/dev/null || return 1
  done < <(regression_risk_recorded "$3")
}

# _rr_check <TID> [<notes.md>] [<log-file>]
_rr_check() {
  local tid="$1" notes cur record_failed=false log="${3:-}" approved
  _rr_resolve "$1" "${2:-}" || return 2
  notes="$RR_NOTES"
  # Judged as it was approved, not as it is in the workspace now.
  approved=$(_rr_approved "$tid") && notes="$approved/notes.md"
  _rr_section "$notes" || return 2
  cur="$RR_SHA"
  if [ -n "$cur" ]; then
    _rr_record "$tid" "$cur" "$RR_BODY" || record_failed=true
  fi

  local recorded outstanding
  recorded=$(regression_risk_recorded "$tid") || return 2
  outstanding=$(regression_risk_outstanding "$tid") || return 2
  # No command acknowledges a risk there: such an entry counts for nothing.
  ! _rr_managed || outstanding="$recorded"
  if [ -z "$cur" ] && [ -z "$recorded" ]; then
    # Managed: the copy leaves out the text of the log sections, so a risk
    # that stands only there was shown to nobody. Said, not gated.
    if [ -n "$approved" ] && _rr_section "$RR_NOTES" 2>/dev/null && [ -n "$RR_SHA" ]; then
      bash "$_RR_LIB_DIR/plog.sh" --log-file "$log" IMPLEMENT regression-risk info \
        "not in the approved plan: risk=${RR_SHA:0:12} stands only in the workspace's notes.md" 2>/dev/null || true
    fi
    echo "REGRESSION_RISK_GATE=clear"
    return 0
  fi

  # The risk named in the output: the section as it stands when that is what
  # holds, else the newest version still waiting for a person.
  local sha="$cur"
  if [ -z "$sha" ] || { ! $record_failed && ! grep -qxF "$sha" <<<"$outstanding"; }; then
    sha=$(tail -n 1 <<<"$outstanding")
  fi
  [ -n "$sha" ] || sha="${cur:-$(tail -n 1 <<<"$recorded")}"
  local id="${sha:0:12}"

  export TICKET_ID="${TICKET_ID:-$tid}"
  echo "REGRESSION_RISK_ID=$id"
  # Pass: nothing failed, nothing is outstanding, and the section as it
  # stands (when there is one) is on record.
  if ! $record_failed && [ -z "$outstanding" ] && { [ -z "$cur" ] || grep -qxF "$cur" <<<"$recorded"; }; then
    local ack ack_by ack_at
    ack=$(regression_risk_ack_json "$tid") || return 2
    [ -n "$ack" ] || ack='{}'
    ack_by=$(jq -r '.by // "unknown"' <<<"$ack" 2>/dev/null) || ack_by="unknown"
    ack_at=$(jq -r '.at // "unknown"' <<<"$ack" 2>/dev/null) || ack_at="unknown"
    bash "$_RR_LIB_DIR/plog.sh" IMPLEMENT regression-risk done \
      "acknowledged: risk=${id}; provenance=human; by=${ack_by}; at=${ack_at}" 2>/dev/null || true
    echo "REGRESSION_RISK_GATE=pass"
    return 0
  fi

  # From here on the verdict is hold. What follows only names the reason;
  # a failure in it falls back to "unacknowledged".
  local any_ack="" foreign=""
  any_ack=$(jq -r '[(.regression_acks // [])[] | select(.provenance == "human")] | length' "$RR_MANIFEST" 2>/dev/null) || any_ack=""
  foreign=$(jq -r --arg r "$sha" '[(.regression_acks // [])[] | select(.risk == $r and .provenance != "human")] | length' "$RR_MANIFEST" 2>/dev/null) || foreign=""
  local reason="unacknowledged"
  if $record_failed; then
    reason="record-failed"
  elif [ -z "$cur" ]; then
    reason="section-removed"
  elif ! grep -qxF "$cur" <<<"$outstanding"; then
    reason="earlier-risk"
  elif [[ "$foreign" =~ ^[1-9] ]]; then
    reason="provenance"
  elif [[ "$any_ack" =~ ^[1-9] ]]; then
    reason="risk-changed"
  elif regression_risk_hand_edited "$notes"; then
    reason="hand-edit"
  fi

  # Auto mode (auto-mode-no-complexity-hold D5): a risk no person
  # acknowledged is recorded and the ticket proceeds. Only for the three
  # reasons that are about the acknowledgement; the four that say the record
  # cannot be trusted hold below, in every mode. Nothing here writes an
  # acknowledgement: the manifest keeps every version as unacknowledged.
  # A managed deployment does the same under an approved plan, in every mode.
  local said="recorded, not gated (auto)" said_why="(auto mode)"
  case "$reason" in
  unacknowledged | risk-changed | earlier-risk)
    if [ -n "$approved" ] && _rr_approved_all "$approved" "$cur" "$tid"; then
      said="recorded, part of the approved plan" said_why="(it is part of the approved plan)"
    fi
    if [ "$said_why" = "(auto mode)" ] && [ "$(_rr_mode "$log")" != "auto" ]; then
      :
    elif regression_risk_hand_edited "$notes"; then
      # notes.md claims an acknowledgement the manifest does not hold. In the
      # other modes the reason above already holds; in auto it must not be
      # passed over as "recorded".
      reason="hand-edit"
    else
      bash "$_RR_LIB_DIR/plog.sh" --log-file "$log" IMPLEMENT regression-risk done \
        "${said}: risk=${id}" 2>/dev/null || true
      # One record per risk version still waiting (the idem key), fail-soft.
      local r
      while IFS= read -r r; do
        [ -n "$r" ] || continue
        (
          source "$_RR_LIB_DIR/events.sh" 2>/dev/null || exit 0
          emit_event --idem "${tid}:regression-recorded:${r:0:12}" "$tid" regression-risk-recorded \
            "$(jq -nc --arg r "$r" '{risk: $r}')"
        ) >/dev/null 2>&1 || true
      done <<<"$outstanding"
      echo "REGRESSION_RISK_GATE=recorded"
      echo "REGRESSION_RISK_REASON=$reason"
      echo "Regression risk ${id} is recorded and not gated ${said_why}. It stays in the Regression Risk section of notes.md."
      return 0
    fi
    ;;
  esac

  bash "$_RR_LIB_DIR/plog.sh" META gate-stop fail \
    "REGRESSION_RISK_UNACKNOWLEDGED — reason=${reason}; risk=${id}" 2>/dev/null || true
  # One gate-held record per risk (the idem key), fail-soft: the gate's
  # verdict never depends on the outbox.
  (
    source "$_RR_LIB_DIR/events.sh" 2>/dev/null || exit 0
    emit_event --idem "${tid}:regression-hold:${id}" "$tid" gate-held \
      "$(jq -nc --arg r "$sha" '{reason: "regression-risk-unacknowledged", gate: "regression-risk", risk: $r}')"
  ) >/dev/null 2>&1 || true

  echo "REGRESSION_RISK_GATE=hold"
  echo "REGRESSION_RISK_REASON=$reason"
  if _rr_managed; then
    cat <<EOF

Implementation blocked — the regression risk on record is not settled (${reason}).

$(regression_risk_repair "$tid" "$reason")
EOF
    return 1
  fi
  cat <<EOF

Implementation blocked — unacknowledged regression risk (${reason}).

The plan for ${tid} touches code a prior fix touched. A person must review the
"Regression Risk" section of notes.md and acknowledge it, in a terminal:

  bash ~/.claude/skills/lib/regression-ack.sh ${tid}

Editing or removing the section does not acknowledge the risk, and the script
needs a person at a terminal. Re-run /ticket-implement ${tid} after the
acknowledgement.
EOF
  case "$reason" in
  hand-edit) echo "notes.md says ACKNOWLEDGED, but no acknowledgement is recorded. A hand edit no longer counts." ;;
  risk-changed) echo "The risk changed since it was last acknowledged. The new version needs its own acknowledgement." ;;
  earlier-risk) echo "notes.md shows a version that was acknowledged, but another recorded version of the risk never was. Putting old text back does not clear it." ;;
  section-removed) echo "A regression risk was recorded for this ticket, and notes.md no longer has the section. Removing it does not clear the gate." ;;
  record-failed) echo "The risk could not be written to the ticket manifest, so the gate holds. Fix the manifest (permissions, disk) and re-run." ;;
  esac
  if [ -n "$cur" ] && ! regression_risk_plain "$RR_BODY"; then
    echo "The section holds control or invisible characters. regression-ack.sh will refuse it until it is rewritten as plain text."
  fi
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
  check | record)
    _rr_cmd="$1"
    shift
    _rr_tid="" _rr_notes_arg="" _rr_log="" _rr_pos=0 _rr_bad=false
    while [ $# -gt 0 ]; do
      case "$1" in
      --log-file)
        # check only. An empty value (an unset $TAP_LOG in the caller) is
        # "no log", which gates as manual.
        if [ "$_rr_cmd" != "check" ] || [ $# -lt 2 ]; then
          _rr_bad=true
          break
        fi
        _rr_log="$2"
        shift 2
        ;;
      *)
        _rr_pos=$((_rr_pos + 1))
        case "$_rr_pos" in
        1) _rr_tid="$1" ;;
        2) _rr_notes_arg="$1" ;;
        *) _rr_bad=true ;;
        esac
        shift
        ;;
      esac
    done
    if $_rr_bad || [ -z "$_rr_tid" ]; then
      if [ "$_rr_cmd" = "check" ]; then
        echo "usage: regression-risk.sh check <TICKET-ID> [<notes.md>] [--log-file <pipeline log>]" >&2
      else
        echo "usage: regression-risk.sh record <TICKET-ID> [<notes.md>]" >&2
      fi
      exit 2
    fi
    if [ "$_rr_cmd" = "check" ]; then
      _rr_check "$_rr_tid" "$_rr_notes_arg" "$_rr_log"
    else
      _rr_record_cli "$_rr_tid" "$_rr_notes_arg"
    fi
    exit $?
    ;;
  fingerprint)
    [ -n "${2:-}" ] || {
      echo "usage: regression-risk.sh fingerprint <notes.md>" >&2
      exit 2
    }
    regression_risk_fingerprint "$2"
    exit $?
    ;;
  *)
    echo "usage: regression-risk.sh check <TICKET-ID> [<notes.md>] [--log-file <pipeline log>] | record <TICKET-ID> [<notes.md>] | fingerprint <notes.md>" >&2
    exit 2
    ;;
  esac
fi
