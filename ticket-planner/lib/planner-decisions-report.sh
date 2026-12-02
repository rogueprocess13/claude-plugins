#!/usr/bin/env bash
# planner-decisions-report.sh — every decision of an initiative, side by side,
# with how it was settled (planner-decisions-report, M5b slice B1a).
#
# The plan's decisions live in six records; this file puts them in one list.
# It parses nothing an existing reader already parses and writes nothing: no
# file, no state-log line, no gate call. Untyped Consensus Open Questions are
# typed only in a scratch copy (mktemp -d, removed before returning).
#
#   origin      id                          read by
#   parameter   param:<key>                 planner_params_rows / _scan / _anchor_ok
#   outcome     outcome:O<n>                planner_specify_decisions_all
#   assumption  assumption:<slug>:<hash8>   planner_draft_revise_assumptions
#   question    question:<n>-<hash8>        planner_consensus_questions_lines
#               question:u<n>               _planner_cq_awk type (scratch copy)
#   testdata    testdata:<slug>             planner_testdata_confirm_lines / _resolved,
#                                           _planner_stop_testdata_slugs (pending)
#   cited       cited:<n>                   planner_cited_answer_lines
#
# Statuses (design D2): confirmed (a person stated it), sourced (a verified
# quote from the planner's own artifacts or the code), defaulted (the planner
# chose it and no rule asks), assumed (a draft revise Assumption row),
# deferred (a person chose not to decide now), open (nobody decided).
#
# Open Gaps (planner-open-gap-overlap D8): for an initiative with both the
# decisions-section-v1 and open-gap-overlap-v1 markers, a parameter row that
# planner_params_gap_overlap lists is labelled with its gap: an open row's
# from-text is `no answer (open gap: <dimension>)`, and a row the cap held
# back (anchored, so `sourced` before) is `defaulted` with from-text
# `planner default (open gap: <dimension>)`. Otherwise the output is unchanged.
#
# Functions:
#   planner_decisions_report <INIT> [--md|--json]
#       TSV (default): <id>\t<origin>\t<status>\t<specs>\t<acs>\t<label>\t<value>\t<from>
#       one line per decision, in the origin order above, then file order.
#       specs is the slugs joined by `,` (or `-`), acs a count (or `-`). Every
#       field has `|`, tab, CR and LF replaced by a space; read it with `cut` /
#       `awk -F'\t'` (value may be empty). --md: one markdown table per status,
#       open first, then a counts line. --json: {version, initiative, counts,
#       decisions[], notes[], incomplete[]}.
#       rc 0 printed (also: no rows), 1 initiative not resolvable, 2 usage.
#   planner_decisions_param_specs <INIT> <key>
#       the spec slugs naming `<key>` in backticks, sorted, joined by `,`
#       (INDEX.md and synth-marked test-data specs never count). The stop
#       describer's `used by` text is this with `, ` (_planner_stop_param_used_by).
#   planner_decisions_contract_initiative <INIT> / planner_decisions_contract_mark <INIT>
#       the `META|contract|start|decisions-section-v1` marker (slice B4; the
#       router writes it at the first Crosscheck dispatch from slice B5).
#   planner_decisions_counts_line <INIT>
#       `Decisions: <n> confirmed, … <n> open — bash lib/planner-decisions-report.sh
#       <INIT> --md` for a marked initiative, nothing otherwise (slice B6: the
#       create-gate halt report and the describer's CREATE_GATE question).
#   planner_decisions_section <INIT> <slug>
#       `## Decisions` for one ticket body (design D5): one bullet per decision
#       attributed to <slug>, ordered open, assumed, defaulted, deferred,
#       sourced, confirmed, then by id; `- None — …` when none. Each bullet
#       starts `- <status> — `, is at most 300 bytes (cut with `…`), its text
#       neutralised (_planner_specify_neutralise, `Source:` defused). No
#       table, no checkbox. The composer places it (planner_ticket_body_compose_with).
#   planner_decisions_epic_section <INIT>
#       `## Initiative decisions` for the epic: the decisions attributed to no
#       spec, same bullets and order; prints nothing when there are none.
#       Never holds `Branch Directive` or `UAT Policy` (lower-cased, hyphened).
#
# A legacy initiative (no specify-parameters-v1 marker) lists no `param:` rows
# and prints one note instead (stderr for TSV, under the counts for --md, the
# `notes` array for --json). A record that exists but cannot be read is a
# warning on stderr and an `incomplete` entry, never a silent empty list.
#
# CLI: planner-decisions-report.sh <INIT> [--md|--json]
#
# Sourceable library. No set -euo pipefail at file scope (repo convention for
# this directory).

_PLANNER_DECISIONS_REPORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_log >/dev/null 2>&1 ||
  source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-state.sh"
declare -f planner_specify_decisions_all >/dev/null 2>&1 ||
  source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-specify-decisions.sh"
declare -f planner_params_rows >/dev/null 2>&1 ||
  source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-specify-params.sh"
declare -f planner_consensus_questions_lines >/dev/null 2>&1 ||
  source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-consensus-gate.sh"
declare -f planner_testdata_confirm_lines >/dev/null 2>&1 ||
  source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-crosscheck-testdata.sh"
declare -f _planner_tb_ac_items >/dev/null 2>&1 ||
  source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-ticket-body.sh"

PLANNER_DECISIONS_STATUSES="confirmed sourced defaulted assumed deferred open"
PLANNER_DECISIONS_MD_ORDER="open assumed defaulted deferred sourced confirmed"
PLANNER_DECISIONS_LEGACY_NOTE="no specify-parameters-v1 marker: parameter rows not classified"

# ── Helpers ───────────────────────────────────────────────────────────────────

# _pdr_field <text> — one TSV field: `|`, tab, CR and LF become a space.
_pdr_field() {
  local v="$1"
  v="${v//|/ }"
  v="${v//$'\t'/ }"
  v="${v//$'\r'/ }"
  v="${v//$'\n'/ }"
  printf '%s' "$v"
}

_pdr_sha8() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-8
  else
    printf '%s' "$1" | shasum -a 256 | cut -c1-8
  fi
}

# _pdr_row <id> <origin> <status> <specs> <acs> <label> <value> <from>
# appends one row to _PDR_ROWS (set up by planner_decisions_report).
_pdr_row() {
  local out="" f i=0
  for f in "$@"; do
    i=$((i + 1))
    [ "$i" -gt 1 ] && out+=$'\t'
    out+="$(_pdr_field "$f")"
  done
  _PDR_ROWS+=("$out")
}

_pdr_incomplete() {
  _PDR_INCOMPLETE+=("$1")
  echo "planner-decisions-report: WARNING: ${1} could not be read — its decisions are not listed" >&2
}

# _pdr_spec_slugs <dir> — the attributable specs of the initiative, sorted:
# every artifacts/specs/*.md except INDEX.md and synth-marked test-data specs.
_pdr_spec_slugs() {
  local sd="$1/artifacts/specs" f
  [ -d "$sd" ] || return 0
  for f in "$sd"/*.md; do
    [ -f "$f" ] || continue
    [ "${f##*/}" = "INDEX.md" ] && continue
    _planner_testdata_spec_is_synth "$f" && continue
    printf '%s\n' "$(basename "$f" .md)"
  done | LC_ALL=C sort
}

# _pdr_specs_naming <dir> <token> — the attributable slugs whose spec holds
# `<token>` in backticks, joined by `,`, or `-`.
_pdr_specs_naming() {
  local dir="$1" tok="$2" s out=""
  [ -n "$tok" ] || {
    printf -- '-'
    return 0
  }
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    grep -qF -- "\`${tok}\`" "${dir}/artifacts/specs/${s}.md" 2>/dev/null && out+="${out:+,}${s}"
  done < <(_pdr_spec_slugs "$dir")
  printf '%s' "${out:--}"
}

# _pdr_specs_in_text <dir> <text> — the attributable slugs the text names in
# backticks, joined by `,`, or `-`.
_pdr_specs_in_text() {
  local dir="$1" text="$2" s out=""
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    [[ "$text" == *"\`${s}\`"* ]] && out+="${out:+,}${s}"
  done < <(_pdr_spec_slugs "$dir")
  printf '%s' "${out:--}"
}

# _pdr_who <role> <round> — the plain-language provenance of an answer.
_pdr_who() {
  case "$1" in
  operator) printf 'operator, round %s' "$2" ;;
  *) printf 'owner, round %s' "$2" ;;
  esac
}

planner_decisions_param_specs() {
  local dir out
  dir=$(planner_initiative_dir "$1" 2>/dev/null) || return 0
  out=$(_pdr_specs_naming "$dir" "$2")
  [ "$out" = "-" ] || printf '%s\n' "$out"
  return 0
}

# _pdr_acs <dir> <value> <specs-csv> — the Acceptance Criteria items of the
# named specs holding a unit literal with the canonical form of one in
# <value>; `-` when <value> holds no unit literal.
_pdr_acs() {
  local dir="$1" value="$2" csv="$3" vl s n=0 f
  vl=$(printf '%s\n' "$value" | planner_params_literals - | cut -f2 | LC_ALL=C sort -u)
  if [ -z "$vl" ]; then
    printf -- '-'
    return 0
  fi
  if [ "$csv" != "-" ]; then
    for s in ${csv//,/ }; do
      f="${dir}/artifacts/specs/${s}.md"
      [ -f "$f" ] || continue
      # shellcheck disable=SC2016  # awk program, not shell
      n=$((n + $(_planner_tb_ac_items "$f" | planner_params_literals - |
        _PDR_VL="$vl" LC_ALL=C awk -F'\t' '
          BEGIN { k = split(ENVIRON["_PDR_VL"], v, "\n"); for (i = 1; i <= k; i++) want[v[i]] = 1 }
          ($2 in want) && !seen[$1]++ { c++ }
          END { print c + 0 }')))
    done
  fi
  printf '%s' "$n"
}

# ── Readers, one per origin ───────────────────────────────────────────────────

# _pdr_gap_label — design D8 of planner-open-gap-overlap, for a row that
# planner_params_gap_overlap lists with dimension $gap. The rule counts the
# row's architecture:/appraisal: Source as `default`. A row it opened that
# nobody has answered stays `open` (nobody decided; the counts line and the
# open-first order keep it visible) and names the gap in its from-text. A row
# the cap held back is `defaulted`: the planner chose the value where the
# sealed intent left it open, and no rule asks it in this wave. The rule never
# lists an answered (`human:`) row. Sets the caller's status and from.
_pdr_gap_label() {
  case "$status" in
  open) from="no answer (open gap: ${gap})" ;;
  sourced)
    status=defaulted
    from="planner default (open gap: ${gap})"
    ;;
  esac
}

_pdr_read_params() {
  local init="$1" dir="$2" rows open line key kind name val src status from specs acs art gapov="" gap
  if ! planner_params_contract_initiative "$init"; then
    _PDR_NOTES+=("$PLANNER_DECISIONS_LEGACY_NOTE")
    return 0
  fi
  rows=$(planner_params_rows "$init") || return 0
  [ -n "$rows" ] || return 0
  open=$(planner_params_scan "$init" | cut -f1) || open=""
  # Open Gaps (planner-open-gap-overlap D8): the rule's own overlap lines,
  # never re-derived here, and only for a decisions-section-v1 initiative.
  # The function is silent without open-gap-overlap-v1.
  if planner_decisions_contract_initiative "$init"; then
    gapov=$(planner_params_gap_overlap "$init" 2>/dev/null) || gapov=""
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=$(cut -f2 <<<"$line")
    kind=$(cut -f3 <<<"$line")
    name=$(cut -f4 <<<"$line")
    val=$(cut -f6 <<<"$line")
    src=$(cut -f7- <<<"$line")
    if grep -qxF -- "$key" <<<"$open"; then
      status=open
      from="no answer"
    elif [ "$src" != default ] && planner_params_anchor_ok "$init" "$key" "$val" "$src"; then
      case "$src" in
      human:*)
        [[ "$src" =~ ^human:r([0-9]+):([a-z]+)$ ]]
        status=confirmed
        from=$(_pdr_who "${BASH_REMATCH[2]}" "${BASH_REMATCH[1]}")
        ;;
      intent:*)
        status=confirmed
        from="brief quote"
        ;;
      idea:*)
        status=confirmed
        from="idea quote"
        ;;
      code:*)
        status=sourced
        art="${src#code:}"
        from="code quote, ${art%%:\"*}"
        ;;
      *)
        status=sourced
        from="${src%%:*}.md quote"
        ;;
      esac
    else
      status=defaulted
      if [ "$src" = default ]; then from="planner default"; else from="planner default (quote not found)"; fi
    fi
    if [ -n "$gapov" ]; then
      gap=$(_PDR_K="$key" awk -F'\t' '$1 == ENVIRON["_PDR_K"] { print $4; exit }' <<<"$gapov")
      [ -z "$gap" ] || _pdr_gap_label
    fi
    specs=$(_pdr_specs_naming "$dir" "$key")
    acs=$(_pdr_acs "$dir" "$val" "$specs")
    [ "$status" = open ] && val=""
    _pdr_row "param:${key}" parameter "$status" "$specs" "$acs" "${name} (${kind})" "$val" "$from"
  done <<<"$rows"
}

# _pdr_serves <dir> — "<O-id>\t<slug>" per Signals Serves entry, slugs sorted.
_pdr_serves() {
  local dir="$1" s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    planner_ticketgen_signals "${dir}/artifacts/specs/${s}.md" 2>/dev/null |
      jq -r --arg s "$s" '(.Serves // []) | if type == "array" then .[] else empty end | tostring | "\(.)\t\($s)"' 2>/dev/null
  done < <(_pdr_spec_slugs "$dir")
}

_pdr_read_outcomes() {
  local init="$1" dir="$2" all line oid form text title label value from status specs
  all=$(planner_specify_decisions_all "$init") || return 0
  [ -n "$all" ] || return 0
  declare -f planner_ticketgen_signals >/dev/null 2>&1 ||
    source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-ticket-body.sh"
  local -A serves=()
  local o s
  while IFS=$'\t' read -r o s; do
    [ -n "$o" ] || continue
    serves["$o"]="${serves[$o]:+${serves[$o]},}${s}"
  done < <(_pdr_serves "$dir")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    oid=$(cut -f1 <<<"$line")
    form=$(cut -f2 <<<"$line")
    text=$(cut -f4 <<<"$line")
    title=$(cut -f5 <<<"$line")
    value=""
    case "$form" in
    marker)
      status=open
      label="${text:-${title:-$oid}}"
      from="no answer"
      ;;
    deferred)
      status=deferred
      label="${text:-${title:-$oid}}"
      from="deferred by a person"
      ;;
    answered)
      status=confirmed
      label="${title:-$oid}"
      if [[ "$text" =~ ^Human\ decision\ \(verbatim,\ round\ ([0-9]+),\ ([a-z]+)\):\ \"(.*)\"$ ]]; then
        value="${BASH_REMATCH[3]}"
        from=$(_pdr_who "${BASH_REMATCH[2]}" "${BASH_REMATCH[1]}")
      else
        value="$text"
        from="owner answer"
      fi
      ;;
    *) continue ;;
    esac
    specs="${serves[$oid]:--}"
    _pdr_row "outcome:${oid}" outcome "$status" "$specs" - "$label" "$value" "$from"
  done <<<"$all"
}

_pdr_read_assumptions() {
  local dir="$1" s f a
  declare -f planner_draft_revise_assumptions >/dev/null 2>&1 ||
    source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-draft-revise.sh"
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    f="${dir}/artifacts/specs/${s}.md"
    if [ ! -r "$f" ]; then
      _pdr_incomplete "specs/${s}.md"
      continue
    fi
    while IFS= read -r a; do
      [ -n "$a" ] || continue
      _pdr_row "assumption:${s}:$(_pdr_sha8 "$a")" assumption assumed "$s" - "$a" "$a" "draft revise"
    done < <(planner_draft_revise_assumptions "$f")
  done < <(_pdr_spec_slugs "$dir")
}

# _pdr_cq_answer <item content> — "<answer>\t<round>\t<role>" of a typed
# OPEN_QUESTION item: the text after ` — Answer:` up to ` — Applied:`, with a
# trailing `(round N, role)` split off. Empty fields when absent.
_pdr_cq_answer() {
  local body="${1#OPEN_QUESTION:}" p rest round="" role=""
  p=$(_planner_cq_cut "$body" " — Answer:" " - Answer:")
  if [ "$p" -lt 0 ]; then
    printf '\t\t'
    return 0
  fi
  rest="${body:p}"
  rest="${rest#" — Answer:"}"
  rest="${rest#" - Answer:"}"
  p=$(_planner_cq_cut "$rest" " — Applied:" " - Applied:")
  [ "$p" -ge 0 ] && rest="${rest:0:p}"
  rest=$(_planner_cq_squash "$rest")
  if [[ "$rest" =~ ^(.*[^[:space:]])[[:space:]]*\(round\ ([0-9]+),\ ([^\)]*)\)$ ]]; then
    rest="${BASH_REMATCH[1]}"
    round="${BASH_REMATCH[2]}"
    role="${BASH_REMATCH[3]}"
  fi
  printf '%s\t%s\t%s' "$(_pdr_field "$rest")" "$round" "$(_pdr_field "$role")"
}

_pdr_read_questions() {
  local dir="$1" file="$2" lines contents line n hash state def text ans round role value from status specs
  local -a items=()
  local -A typed=()
  lines=$(planner_consensus_questions_lines "$file" 2>/dev/null) || lines=""
  mapfile -t items < <(_planner_cq_awk read "$file")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    n=$(cut -f1 <<<"$line")
    hash=$(cut -f2 <<<"$line")
    state=$(cut -f3 <<<"$line")
    def=$(cut -f4 <<<"$line")
    text=$(cut -f5- <<<"$line")
    typed["$hash"]=$((${typed[$hash]:-0} + 1))
    contents="${items[n - 1]:-}"
    ans=$(_pdr_cq_answer "$contents")
    round=$(cut -f2 <<<"$ans")
    role=$(cut -f3 <<<"$ans")
    ans=$(cut -f1 <<<"$ans")
    value=""
    case "$state" in
    kept)
      status=confirmed
      value="plan default kept: ${def}"
      ;;
    applied)
      status=confirmed
      value="$ans"
      ;;
    *) status=open ;;
    esac
    case "$state" in
    kept | applied)
      if [ -n "$round" ]; then from=$(_pdr_who "$role" "$round"); else from="owner answer"; fi
      ;;
    changed) from="owner answer, not applied yet" ;;
    *) from="no answer" ;;
    esac
    specs=$(_pdr_specs_in_text "$dir" "$contents")
    _pdr_row "question:${n}-${hash}" question "$status" "$specs" - "$text" "$value" "$from"
  done <<<"$lines"

  # Untyped items: typed in a scratch copy, never in the real file. An item
  # the real file already holds as an OPEN_QUESTION line is skipped by hash.
  local tmp k=0
  tmp=$(mktemp -d) || {
    _pdr_incomplete "consensus.md (untyped Open Questions)"
    return 0
  }
  if cp "$file" "${tmp}/in" 2>/dev/null && _planner_cq_awk type "${tmp}/in" "${tmp}/out" >/dev/null 2>&1 &&
    [ -f "${tmp}/out" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      hash=$(cut -f2 <<<"$line")
      if [ "${typed[$hash]:-0}" -gt 0 ]; then
        typed["$hash"]=$((typed[$hash] - 1))
        continue
      fi
      text=$(cut -f5- <<<"$line")
      k=$((k + 1))
      specs=$(_pdr_specs_in_text "$dir" "$text")
      _pdr_row "question:u${k}" question open "$specs" - "$text" "" "no answer"
    done < <(planner_consensus_questions_lines "${tmp}/out" 2>/dev/null)
  else
    _pdr_incomplete "consensus.md (untyped Open Questions)"
  fi
  rm -rf "$tmp"
}

_pdr_read_testdata() {
  local init="$1" dir="$2" file="$3" n slug hash kind value raw s specs status from
  local -a order=()
  local -A seen=() answered=() r_kind=() r_value=()
  while IFS=$'\037' read -r n slug hash kind value raw; do
    [ -n "$slug" ] || continue
    answered["$slug"]=1
    [ -n "${seen[$slug]+set}" ] && continue
    seen["$slug"]=1
    order+=("$slug")
  done < <(planner_testdata_confirm_lines "$file")
  declare -f _planner_stop_testdata_slugs >/dev/null 2>&1 ||
    source "${_PLANNER_DECISIONS_REPORT_DIR}/planner-stop-describe.sh"
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    [ -n "${seen[$slug]+set}" ] && continue
    seen["$slug"]=1
    order+=("$slug")
  done < <(_planner_stop_testdata_slugs "$init" 2>/dev/null)
  [ "${#order[@]}" -gt 0 ] || return 0
  local crit phrase
  while IFS=$'\037' read -r slug hash kind value crit phrase; do
    [ -n "$slug" ] || continue
    r_kind["$slug"]="$kind"
    r_value["$slug"]="$value"
  done < <(planner_testdata_confirm_resolved "$init" 2>/dev/null)
  for s in "${order[@]}"; do
    specs="-"
    [ -f "${dir}/artifacts/specs/${s}.md" ] && ! _planner_testdata_spec_is_synth "${dir}/artifacts/specs/${s}.md" &&
      specs="$s"
    value=""
    if [ -n "${r_kind[$s]+set}" ]; then
      status=confirmed
      value="${r_kind[$s]}"
      [ -n "${r_value[$s]}" ] && value="${value}: ${r_value[$s]}"
      from="owner answer"
    else
      status=open
      if [ -n "${answered[$s]+set}" ]; then from="answer for an earlier criterion"; else from="no answer"; fi
    fi
    _pdr_row "testdata:${s}" testdata "$status" "$specs" - "data that must exist before ${s} can be checked" "$value" "$from"
  done
}

_pdr_read_cited() {
  local dir="$1" file="$2" n key name kind value raw status from v specs
  while IFS=$'\037' read -r n key name kind value raw; do
    [ -n "$n" ] || continue
    case "$kind" in
    exists | external | generate)
      status=confirmed
      v="$kind"
      [ -n "$value" ] && v="${kind}: ${value}"
      from="owner answer"
      ;;
    *)
      status=open
      v=""
      from="no answer"
      ;;
    esac
    specs=$(_pdr_specs_naming "$dir" "$name")
    _pdr_row "cited:${n}" cited "$status" "$specs" - "cited artifact ${name}" "$v" "$from"
  done < <(planner_cited_answer_lines "$file")
}

# ── Rendering ─────────────────────────────────────────────────────────────────

_pdr_count() {
  local st="$1" r c=0
  for r in "${_PDR_ROWS[@]}"; do
    [ "$(cut -f3 <<<"$r")" = "$st" ] && c=$((c + 1))
  done
  printf '%s' "$c"
}

_pdr_render_md() {
  local init="$1" st r any n
  printf '## Decisions: %s\n' "$init"
  for st in $PLANNER_DECISIONS_MD_ORDER; do
    any=0
    for r in "${_PDR_ROWS[@]}"; do
      [ "$(cut -f3 <<<"$r")" = "$st" ] || continue
      if [ "$any" -eq 0 ]; then
        printf '\n### %s\n\n| Id | Origin | Specs | ACs | Decision | Value | From |\n|---|---|---|---|---|---|---|\n' "$st"
        any=1
      fi
      printf '%s\n' "$r" | awk -F'\t' '{ printf "| %s | %s | %s | %s | %s | %s | %s |\n", $1, $2, $4, $5, $6, $7, $8 }'
    done
  done
  printf '\nCounts: '
  n=0
  for st in $PLANNER_DECISIONS_STATUSES; do
    [ "$n" -gt 0 ] && printf ', '
    printf '%s %s' "$(_pdr_count "$st")" "$st"
    n=$((n + 1))
  done
  printf '\n'
  for r in "${_PDR_NOTES[@]}"; do printf 'Note: %s\n' "$r"; done
  for r in "${_PDR_INCOMPLETE[@]}"; do printf 'Incomplete: %s could not be read\n' "$r"; done
}

_pdr_render_json() {
  local init="$1" notes inc
  notes=$(printf '%s\n' "${_PDR_NOTES[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0))')
  inc=$(printf '%s\n' "${_PDR_INCOMPLETE[@]}" | jq -R -s -c 'split("\n") | map(select(length > 0))')
  printf '%s\n' "${_PDR_ROWS[@]}" | jq -R -s --arg init "$init" --argjson notes "$notes" --argjson inc "$inc" '
    [split("\n")[] | select(length > 0) | split("\t")
      | { id: .[0], origin: .[1], status: .[2],
          specs: (if .[3] == "-" then [] else (.[3] | split(",")) end),
          acs: (if .[4] == "-" then null else (.[4] | tonumber) end),
          label: .[5], value: (.[6] // ""), from: (.[7] // "") }] as $d
    | { version: 1, initiative: $init,
        counts: (reduce ("confirmed", "sourced", "defaulted", "assumed", "deferred", "open") as $s
                   ({}; .[$s] = ([$d[] | select(.status == $s)] | length))),
        decisions: $d, notes: $notes, incomplete: $inc }'
}

# ── Contract marker (slice B4; written by the router in B5) ──────────────────

PLANNER_DECISIONS_CONTRACT="decisions-section-v1"
PLANNER_DECISIONS_BULLET_MAX=300
PLANNER_DECISIONS_NONE_BULLET="- None — no recorded decision applies to this ticket."

planner_decisions_contract_initiative() {
  local log
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  [ -f "$log" ] || return 1
  grep -q "^[^|]*|META|contract|start|${PLANNER_DECISIONS_CONTRACT}\$" "$log" 2>/dev/null
}

planner_decisions_contract_mark() {
  local init="$1"
  planner_decisions_contract_initiative "$init" && return 0
  planner_state_write "$init" META contract start "$PLANNER_DECISIONS_CONTRACT"
}

# ── Owner display (slice B6, design D8) ───────────────────────────────────────

# planner_decisions_counts_line <INIT>
# The create gate's counts line for a decisions-section-v1 initiative:
# `Decisions: <c> confirmed, <s> sourced, <d> defaulted, <a> assumed,
# <f> deferred, <o> open — bash lib/planner-decisions-report.sh <INIT> --md`.
# Prints nothing for an unmarked or unresolvable initiative. Display only:
# always rc 0, nothing reads it back.
planner_decisions_counts_line() {
  local init="$1" dir counts
  planner_decisions_contract_initiative "$init" || return 0
  dir=$(planner_initiative_dir "$init" 2>/dev/null) || return 0
  [ -d "$dir" ] || return 0
  local -a _PDR_ROWS=() _PDR_NOTES=() _PDR_INCOMPLETE=()
  _pdr_collect "$init" "$dir" 2>/dev/null
  # One awk pass over a here-string (not a pipe: pipefail-safe, and fast at
  # thousands of rows where _pdr_count forks per row).
  counts=$(awk -F'\t' -v order="$PLANNER_DECISIONS_STATUSES" '
      NF { n[$3]++ }
      END {
        k = split(order, st, " ")
        for (i = 1; i <= k; i++) printf "%s%d %s", (i > 1 ? ", " : ""), n[st[i]] + 0, st[i]
      }' <<<"$(printf '%s\n' "${_PDR_ROWS[@]}")")
  [ -n "$counts" ] || return 0
  printf 'Decisions: %s — bash lib/planner-decisions-report.sh %s --md\n' "$counts" "$init"
}

# ── Body and epic sections (design D5) ────────────────────────────────────────

# _pdr_text <text> — one bullet field: comments, fences and the marker token
# neutralised, `Source:` defused, and the two epic directive field names
# lower-cased so no bullet reads as a Branch Directive field.
_pdr_text() {
  local v
  v=$(_planner_specify_neutralise "$1")
  v="${v//Source:/Source -}"
  v="${v//[Bb][Rr][Aa][Nn][Cc][Hh] [Dd][Ii][Rr][Ee][Cc][Tt][Ii][Vv][Ee]/branch-directive}"
  v="${v//[Uu][Aa][Tt] [Pp][Oo][Ll][Ii][Cc][Yy]/UAT-policy}"
  printf '%s' "$v"
}

# _pdr_cut <bullet> — at most PLANNER_DECISIONS_BULLET_MAX bytes (so at most
# that many characters in any locale), cut with `…` on a character boundary.
_pdr_cut() {
  (
    LC_ALL=C
    v="$1"
    max="$PLANNER_DECISIONS_BULLET_MAX"
    if [ "${#v}" -le "$max" ]; then
      printf '%s' "$v"
      exit 0
    fi
    v="${v:0:max-3}"
    # Drop a trailing partial (or any trailing) multi-byte character.
    while [[ "$v" == *[$'\x80'-$'\xff'] ]]; do v="${v%?}"; done
    v="${v%"${v##*[![:space:]]}"}"
    printf '%s…' "$v"
  )
}

# _pdr_from_phrase <status> <from> — the provenance tail of a bullet.
_pdr_from_phrase() {
  local st="$1" from="$2"
  case "$st:$from" in
  defaulted:"planner default") printf "the planner's default" ;;
  defaulted:"planner default (quote not found)") printf "the planner's default (its quote was not found)" ;;
  defaulted:"planner default (open gap: "*) printf "the planner's default (open gap: %s" "${from#planner default (open gap: }" ;;
  *:"owner, round "*) printf 'owner answer, round %s' "${from#owner, round }" ;;
  *:"operator, round "*) printf 'operator answer, round %s' "${from#operator, round }" ;;
  *:"brief quote") printf "quoted from the owner's brief" ;;
  *:"idea quote") printf 'quoted from the idea' ;;
  *:"code quote, "*) printf 'quoted from the code, %s' "${from#code quote, }" ;;
  *:*.md\ quote) printf 'quoted from %s' "${from% quote}" ;;
  *) printf '%s' "$from" ;;
  esac
}

# _pdr_bullet <row> <plan-default> — one D5 bullet for a report row.
_pdr_bullet() {
  local row="$1" def="$2" id origin st label value from key="" b
  id=$(cut -f1 <<<"$row")
  origin=$(cut -f2 <<<"$row")
  st=$(cut -f3 <<<"$row")
  label=$(cut -f6 <<<"$row")
  value=$(cut -f7 <<<"$row")
  from=$(cut -f8 <<<"$row")
  if [ "$origin" = parameter ]; then
    key="${id#param:}"
    label="${label% (*)}"
  fi
  label=$(_pdr_text "$label")
  value=$(_pdr_text "$value")
  def=$(_pdr_text "$def")
  [ -n "$key" ] && label="${label} (\`$(_pdr_text "$key")\`)"
  case "$st" in
  open)
    b="- open — ${label}: no decision yet"
    if [ -n "$def" ]; then b+="; the plan uses \"${def}\"."; else b+="."; fi
    ;;
  assumed)
    if [ "$label" = "$value" ] || [ -z "$value" ]; then
      b="- assumed — \"${label}\", chosen by the planner in review; not confirmed."
    else
      b="- assumed — ${label}: \"${value}\", chosen by the planner in review; not confirmed."
    fi
    ;;
  deferred) b="- deferred — ${label}: deferred by a person; no decision yet." ;;
  *) b="- ${st} — ${label}: ${value}, $(_pdr_text "$(_pdr_from_phrase "$st" "$from")")." ;;
  esac
  _pdr_cut "$b"
}

# _pdr_rank <status> — the D5 bullet order.
_pdr_rank() {
  case "$1" in
  open) echo 1 ;; assumed) echo 2 ;; defaulted) echo 3 ;;
  deferred) echo 4 ;; sourced) echo 5 ;; *) echo 6 ;;
  esac
}

# _pdr_bullets <INIT> <slug|-> — the sorted bullets of the decisions
# attributed to <slug>, or (for `-`) attributed to no spec. rc 1 when the
# initiative cannot be resolved.
_pdr_bullets() {
  local init="$1" want="$2" dir r id specs st def k v n
  dir=$(planner_initiative_dir "$init" 2>/dev/null) || return 1
  [ -d "$dir" ] || return 1
  local -a _PDR_ROWS=() _PDR_NOTES=() _PDR_INCOMPLETE=()
  _pdr_collect "$init" "$dir"
  [ "${#_PDR_ROWS[@]}" -gt 0 ] || return 0
  # Plan defaults of open rows: a parameter's suggestion, a typed question's
  # `Plan default:`. TSV with empty columns: read with cut, never IFS read.
  local -A defs=()
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    k=$(cut -f1 <<<"$r")
    v=$(cut -f5 <<<"$r")
    defs["param:${k}"]="$v"
  done < <(planner_params_contract_initiative "$init" && planner_params_scan "$init" 2>/dev/null)
  if [ -f "${dir}/artifacts/consensus.md" ]; then
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      n=$(cut -f1 <<<"$r")
      defs["question:${n}-$(cut -f2 <<<"$r")"]=$(cut -f4 <<<"$r")
    done < <(planner_consensus_questions_lines "${dir}/artifacts/consensus.md" 2>/dev/null)
  fi
  for r in "${_PDR_ROWS[@]}"; do
    id=$(cut -f1 <<<"$r")
    st=$(cut -f3 <<<"$r")
    specs=$(cut -f4 <<<"$r")
    if [ "$want" = "-" ]; then
      [ "$specs" = "-" ] || continue
    else
      [[ ",${specs}," == *",${want},"* ]] || continue
    fi
    def=""
    [ "$st" = open ] && def="${defs[$id]:-}"
    printf '%s\t%s\t%s\n' "$(_pdr_rank "$st")" "$id" "$(_pdr_bullet "$r" "$def")"
  done | LC_ALL=C sort -t$'\t' -k1,1n -k2,2 | cut -f3-
}

# planner_decisions_section <INIT> <slug> — the `## Decisions` section of one
# ticket body: one bullet per decision the report attributes to <slug>, or the
# None bullet. Read-only. rc 1 when the initiative cannot be resolved.
planner_decisions_section() {
  local b
  b=$(_pdr_bullets "$1" "$2") || {
    echo "planner-decisions-report: cannot resolve initiative ${1}" >&2
    return 1
  }
  printf '## Decisions\n\n%s\n' "${b:-$PLANNER_DECISIONS_NONE_BULLET}"
}

# planner_decisions_epic_section <INIT> — the epic's `## Initiative decisions`
# section: the decisions attributed to no spec, same bullets and order, or
# nothing (rc 0) when there are none.
planner_decisions_epic_section() {
  local b
  b=$(_pdr_bullets "$1" -) || {
    echo "planner-decisions-report: cannot resolve initiative ${1}" >&2
    return 1
  }
  [ -n "$b" ] || return 0
  printf '## Initiative decisions\n\n%s\n' "$b"
}

# ── Entry point ───────────────────────────────────────────────────────────────

planner_decisions_report() {
  local init="${1:-}" fmt="tsv" dir r
  if [ -z "$init" ] || [ "$#" -gt 2 ]; then
    echo "Usage: planner-decisions-report.sh <INIT_ID> [--md|--json]" >&2
    return 2
  fi
  case "${2:-}" in
  "") ;;
  --md) fmt=md ;;
  --json) fmt=json ;;
  *)
    echo "Usage: planner-decisions-report.sh <INIT_ID> [--md|--json]" >&2
    return 2
    ;;
  esac
  dir=$(planner_initiative_dir "$init" 2>/dev/null) || {
    echo "planner-decisions-report: cannot resolve initiative ${init}" >&2
    return 1
  }
  [ -d "$dir" ] || {
    echo "planner-decisions-report: no initiative ${init} under ${dir%/*}" >&2
    return 1
  }
  local -a _PDR_ROWS=() _PDR_NOTES=() _PDR_INCOMPLETE=()
  _pdr_collect "$init" "$dir"

  case "$fmt" in
  tsv)
    for r in "${_PDR_NOTES[@]}"; do echo "planner-decisions-report: note: ${r}" >&2; done
    [ "${#_PDR_ROWS[@]}" -gt 0 ] && printf '%s\n' "${_PDR_ROWS[@]}"
    ;;
  md) _pdr_render_md "$init" ;;
  json) _pdr_render_json "$init" || return 1 ;;
  esac
  return 0
}

# _pdr_collect <INIT> <dir> — fills the caller's _PDR_ROWS, _PDR_NOTES and
# _PDR_INCOMPLETE arrays (declared local by the caller), in report order.
_pdr_collect() {
  local init="$1" dir="$2" prop cons
  prop="${dir}/artifacts/proposal.md"
  cons="${dir}/artifacts/consensus.md"

  if [ -e "$prop" ] && [ ! -r "$prop" ]; then
    _pdr_incomplete proposal.md
    planner_params_contract_initiative "$init" || _PDR_NOTES+=("$PLANNER_DECISIONS_LEGACY_NOTE")
  else
    _pdr_read_params "$init" "$dir"
    _pdr_read_outcomes "$init" "$dir"
  fi
  _pdr_read_assumptions "$dir"
  if [ -e "$cons" ] && [ ! -r "$cons" ]; then
    _pdr_incomplete consensus.md
  elif [ -f "$cons" ]; then
    _pdr_read_questions "$dir" "$cons"
    _pdr_read_testdata "$init" "$dir" "$cons"
    _pdr_read_cited "$dir" "$cons"
  else
    # No consensus.md yet: pending test-data questions still come from the log.
    _pdr_read_testdata "$init" "$dir" "$cons"
  fi
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  planner_decisions_report "$@"
  exit $?
fi
