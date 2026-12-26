#!/usr/bin/env bash
# planner-stop-describe.sh — why a planner run stopped, and which answers
# resume it, as one machine-readable human-hold block (planner-headless-questions).
#
# Every planner halt is `exit 0` plus prose. A person reads the prose; a caller
# with no terminal (an orchestrator running `claude -p`, a Slack bridge) cannot
# tell why the run stopped or what it needs. This script derives the stop from
# the state log — the same facts the halts themselves read — and prints a
# human-hold Schema-Version 2 block (ticket-auto-pipeline/docs/human-hold-schema.md)
# whose question bindings map onto the existing resume flags. The answers come
# back through `resume <INIT_ID> --answers <file>` (lib/planner-answers.sh).
#
# It is a separate script on purpose: the halt sites in SKILL.md stay
# byte-identical (operators, docs and goldens see no change), and the
# describer is plain bash over files, unit-testable with fixture logs.
#
# Reasons, in the order they are checked:
#   COMPLETED               planner_position_derive returns empty
#   ADR_GATE                Architecture parked on a blocking ADR verdict
#   SPECIFY_DECISION        position Review with an open NEEDS_HUMAN_DECISION
#                           in proposal.md ## Business Outcomes — one
#                           specify-answer:O<n> input question per decision,
#                           audience either (planner-specify-waiting-on-human)
#   CONSENSUS_BLOCKED       position Crosscheck with consensus.md Readiness:
#                           blocked (one `note` question; the release is an
#                           edit of consensus.md or a Consensus re-run)
#   CONSENSUS_QUESTION      position Crosscheck, consensus-questions-v1
#                           marker, an OPEN_QUESTION line in consensus.md is
#                           pending: one consensus-answer:question:<n> input
#                           question per pending line (id oq-<n>-<hash8>),
#                           audience either; `keep` only with a plan default
#   CONSENSUS_ANSWER_UNAPPLIED as above, none pending and an owner answer
#                           differs from the plan: one `applied` approval per
#                           changed line (id oqa-<n>-<hash8>), audience operator
#   DRAFT_HARNESS_ERROR     as DRAFT_NOT_READY, but the run halted on its
#                           unevaluated share ((run) HARNESS_ERROR, seam-gate-
#                           safety D4): the evaluator, not the plan, failed
#   DRAFT_NOT_READY         position EpicGen, the latest draft readiness run
#                           blocked and every draft verdict is still current
#                           (one `note` question per blocked spec, one
#                           flag:accept:DRAFT_NOT_READY, one `resolved` note).
#                           A stale verdict is never reported as ready: the
#                           create-gate question then says the gate runs first
#   CREATE_GATE             the next phase writes to Linear, unauthorized
#   PROJECT_GATE            Epic Gen stopped on a single matching project
#   CROSSCHECK_BLOCKED      the last Crosscheck run has unaccepted blocking codes
#                           (CITED_ARTIFACT_UNRESOLVED also asks one
#                           consensus-answer:cited:<n> question per artifact;
#                           TEST_DATA_IMPLIED one consensus-answer:testdata:<slug>
#                           question per spec)
#   REFINEMENT_HALT         Refinement halted with waivable not-ready codes,
#                           or on BODY_DRIFT/BODY_UNVERIFIED (one
#                           flag:refresh-bodies question, never a waive)
#   REFINEMENT_HARNESS_ERROR Refinement halted on its unevaluated share
#                           (HARNESS_ERROR) with nothing to waive: one `note`
#                           question, a resume re-judges those tickets
#   UNTIL_STOP              the run stopped after its --until phase
#   FAILED_RETRY_EXHAUSTED  the current phase spent its retry budget
#   RUNNING                 none of the above — a plain resume makes progress
#
# Output: one v2 block, or one terminal line REASON=COMPLETED, REASON=RUNNING
# or REASON=FAILED_RETRY_EXHAUSTED. A COMPLETED initiative with tickets the
# evaluator could not judge adds `UNEVALUATED=<n>` and
# `UNEVALUATED_TICKETS=<TID,...>` (`unknown` when unreadable): a completion
# that is not clean. `--json` prints the underlying model
# instead (the form planner-answers.sh validates against).
#
# No agent, no network. Refinement questions read the local ticket manifests
# (ticket-auto-pipeline's manifest-read.sh, resolved like planner-refinement.sh
# resolves it) because that is where readiness verdicts live; the state log
# only records that the gate failed.
#
# Sourceable library (planner_stop_describe, planner_stop_describe_json,
# planner_stop_round) and standalone CLI. No set -euo pipefail at file scope
# (repo convention for this directory).

_PLANNER_STOP_DESCRIBE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_log >/dev/null 2>&1 ||
  source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-state.sh"
declare -f planner_stop_phase >/dev/null 2>&1 ||
  source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-router.sh"
declare -f planner_adr_gate_blocked >/dev/null 2>&1 ||
  source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-adr-gate.sh"
declare -f planner_specify_decisions_open >/dev/null 2>&1 ||
  source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-specify-decisions.sh"
declare -f planner_consensus_gate >/dev/null 2>&1 ||
  source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-consensus-gate.sh"
declare -f planner_draft_readiness_state >/dev/null 2>&1 ||
  source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-draft-readiness-gate.sh"

# The reason values this script emits as a block (the rest are terminal lines).
PLANNER_STOP_BLOCK_REASONS="CREATE_GATE DRAFT_NOT_READY DRAFT_HARNESS_ERROR CROSSCHECK_BLOCKED CONSENSUS_BLOCKED CONSENSUS_QUESTION CONSENSUS_ANSWER_UNAPPLIED ADR_GATE SPECIFY_DECISION PROJECT_GATE REFINEMENT_HALT REFINEMENT_HARNESS_ERROR UNTIL_STOP"

# Longest finding/message excerpt quoted inside a question.
_PLANNER_STOP_EXCERPT_MAX=200
# Longest Specify business question quoted inside a question (design D4).
_PLANNER_STOP_DECISION_MAX=600

# planner_stop_round <INIT>
# One more than the number of answered rounds. The same log always yields the
# same round.
planner_stop_round() {
  local log count
  log=$(planner_state_log "$1") || return 1
  count=0
  [ -f "$log" ] && count=$(grep -c '^[^|]*|META|human-hold|done|' "$log" 2>/dev/null) || true
  echo $((${count:-0} + 1))
}

# _planner_stop_excerpt <text> [max]
# Single-line, length-capped excerpt for question text (max defaults to 200).
_planner_stop_excerpt() {
  local text max="${2:-$_PLANNER_STOP_EXCERPT_MAX}"
  text=$(printf '%s' "$1" | tr '\n\r\t' '   ' | tr -s ' ')
  if [ "${#text}" -gt "$max" ]; then
    text="${text:0:$max}…"
  fi
  printf '%s' "$text"
}

# _planner_stop_question <id> <binding> <text> [options] [default]
_planner_stop_question() {
  jq -nc --arg id "$1" --arg binding "$2" --arg text "$3" \
    --arg options "${4:-}" --arg default "${5:-}" \
    '{id: $id, text: $text, binding: $binding}
     + (if $options == "" then {} else {options: ($options | split("|"))} end)
     + (if $default == "" then {} else {default: $default} end)'
}

# _planner_stop_model <reason> <blocks> <round> <questions_json> [kind] [audience]
# kind defaults to approval and audience to operator — every stop but
# SPECIFY_DECISION, whose output must not move a byte.
_planner_stop_model() {
  jq -nc --arg reason "$1" --arg blocks "$2" --argjson round "$3" \
    --argjson questions "$4" --arg kind "${5:-approval}" \
    --arg audience "${6:-operator}" \
    '{reason: $reason, terminal: false, phase: "PLANNER", kind: $kind,
      audience: $audience, round: $round, blocks: $blocks,
      questions: $questions}'
}

_planner_stop_terminal() {
  jq -nc --arg reason "$1" --arg detail "${2:-}" \
    '{reason: $reason, terminal: true}
     + (if $detail == "" then {} else {detail: $detail} end)'
}

# Latest non-META line for <phase>: "<step>|<status>|<msg>".
_planner_stop_last_phase_line() {
  local log="$1" phase="$2"
  grep "^[^|]*|${phase}|" "$log" 2>/dev/null | tail -1 | cut -d'|' -f3-
}

# Every distinct backticked cited-artifact name in the latest Crosscheck
# attempt's <CODE> findings (#504), comma-separated — so an operator answering
# headlessly sees every artifact the code stands for, not just the first.
_planner_stop_cited_names() {
  _planner_stop_cited_name_list "$@" | head -20 | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g'
}

# The same names, one per line, without backticks, in finding order.
_planner_stop_cited_name_list() {
  local init="$1" code="$2" log start
  log=$(planner_state_log "$init") || return 1
  start=$(grep -n '|Crosscheck|check|start|' "$log" | tail -1 | cut -d: -f1)
  [ -n "$start" ] || return 0
  tail -n "+$((start + 1))" "$log" | grep "^[^|]*|META|crosscheck|fail|${code} " |
    cut -d'|' -f5- | grep -o 'cited artifact `[^`]*`' | sed 's/^cited artifact `//; s/`$//' |
    awk '!seen[$0]++'
}

# One headless question per unresolved cited artifact (#515), as JSON
# question objects on one line each. Each binds `consensus-answer:cited:<n>`,
# n being the artifact's question in consensus.md — the last CITED_ARTIFACT
# line for its name, the one Crosscheck reads. The id carries a hash of the
# name as well as n, so an answers file written before consensus.md was
# edited (questions renumbered) is refused as UNKNOWN_QUESTION_ID instead of
# answering the wrong artifact.
_planner_stop_cited_questions() {
  local init="$1" consensus key n lkey lname lkind lvalue lraw h
  declare -f planner_cited_answer_lines >/dev/null 2>&1 ||
    source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-crosscheck-testdata.sh"
  consensus="$(planner_initiative_dir "$init")/artifacts/consensus.md" || return 1
  [ -f "$consensus" ] || return 0

  # Effective (last) line per name key.
  local -A last_n=() last_name=() last_kind=()
  while IFS=$'\037' read -r n lkey lname lkind lvalue lraw; do
    last_n["$lkey"]="$n"
    last_name["$lkey"]="$lname"
    last_kind["$lkey"]="$lkind"
  done < <(planner_cited_answer_lines "$consensus")

  local name seen=" "
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    key=$(_planner_testdata_name_key "$name")
    [ -n "${last_n[$key]+set}" ] || continue
    [ "${last_kind[$key]}" = "unresolved" ] || continue
    n="${last_n[$key]}"
    case "$seen" in *" $n "*) continue ;; esac
    seen="${seen}${n} "
    h=$(printf '%s' "$key" | _planner_stop_sha | cut -c1-8)
    _planner_stop_question "cited-${n}-${h}" "consensus-answer:cited:${n}" \
      "Cited artifact \`$(_planner_stop_excerpt "${last_name[$key]}")\` (consensus.md cited-artifact question ${n}) is cited but not retrievable. Answer exists:<where> if it exists (say where), external:<who> if someone outside will supply it, or generate if it should be synthesised. The answer is written into consensus.md; every spec need that cites it must carry the same Source, or Crosscheck reports CITED_ARTIFACT_SOURCE_MISMATCH."
  done < <(_planner_stop_cited_name_list "$init" CITED_ARTIFACT_UNRESOLVED)
}

# Slugs named by the latest Crosscheck attempt's TEST_DATA_IMPLIED findings,
# one per line, in finding order. The finding message starts
# `<slug>.md [<hash8>] match="…"`.
_planner_stop_testdata_slugs() {
  local init="$1" log start
  log=$(planner_state_log "$init") || return 1
  start=$(grep -n '|Crosscheck|check|start|' "$log" | tail -1 | cut -d: -f1)
  [ -n "$start" ] || return 0
  tail -n "+$((start + 1))" "$log" | grep '^[^|]*|META|crosscheck|fail|TEST_DATA_IMPLIED ' |
    cut -d'|' -f5- | sed -n 's/^TEST_DATA_IMPLIED \([A-Za-z0-9_-]*\)\.md \[[0-9a-f]\{8\}\] .*/\1/p' |
    awk '!seen[$0]++'
}

# One test-data question per spec with a TEST_DATA_IMPLIED finding in the
# latest Crosscheck attempt (planner-test-data-derivation), as JSON question
# objects on one line each. Bound to `consensus-answer:testdata:<slug>`; the id
# carries the hash of the spec's CURRENT trigger criterion, not the finding's,
# so a criterion rewritten since Crosscheck re-asks under a new id and an
# answers file written against the old one is refused (UNKNOWN_QUESTION_ID)
# instead of confirming text nobody read. A spec whose trigger is gone, no
# longer strong, or already answered under its current hash gets no question.
# Headless default: `generate: <matched noun phrase>`.
_planner_stop_testdata_questions() {
  local init="$1" state_dir ents slug spec trig tier reason phrase hash crit
  declare -f _planner_testdata_spec_trigger >/dev/null 2>&1 ||
    source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-crosscheck-testdata.sh"
  state_dir=$(planner_initiative_dir "$init") || return 1
  ents=$(_planner_testdata_entity_names "$init")

  local -A resolved=()
  local r_slug r_hash r_rest
  while IFS=$'\037' read -r r_slug r_hash r_rest; do
    [ -n "$r_slug" ] && resolved["$r_slug"]="$r_hash"
  done < <(planner_testdata_confirm_resolved "$init" "$ents")

  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    spec="${state_dir}/artifacts/specs/${slug}.md"
    [ -f "$spec" ] || continue
    trig=$(_planner_testdata_spec_trigger "$spec" "$ents")
    [ -n "$trig" ] || continue
    IFS=$'\037' read -r tier reason phrase hash crit <<<"$trig"
    [ "$tier" = "strong" ] || continue
    [ "${resolved[$slug]:-}" = "$hash" ] && continue
    phrase=$(printf '%s' "$phrase" | tr -d '|\r\n`"')
    _planner_stop_question "testdata-${slug}-${hash}" "consensus-answer:testdata:${slug}" \
      "Spec \`${slug}\` says Test data none on every Verification Notes row, but its criterion \"$(_planner_stop_excerpt "$(printf '%s' "$crit" | tr -d '"')")\" implies data must exist first (matched \"${phrase}\"). Answer none if nothing must exist, generate: <what> to have the planner synthesise it, exists:<where> if it already exists, or external:<who> if someone outside will supply it. The answer is written into consensus.md as a TESTDATA_CONFIRM line for this criterion; rewriting the criterion voids it." \
      "none|generate: ${phrase}|exists|external" "generate: ${phrase}"
  done < <(_planner_stop_testdata_slugs "$init")
}

# _planner_stop_param_hint <kind> — the format hint for a tuning kind
# (planner-specify-parameters D5), matching what intake accepts for it.
_planner_stop_param_hint() {
  case "$1" in
  duration) printf ' as a number with a unit, e.g. 30 minutes' ;;
  limit) printf ' as a number, or a number with a unit, e.g. 50 or 500 characters' ;;
  size) printf ' as a number, or a number with a unit, e.g. 20 or 2 GB' ;;
  esac
}

# _planner_stop_param_used_by <INIT> <key> — the spec slugs that name the key
# in backticks, sorted, joined by ", " for question text. The rule lives in
# planner_decisions_param_specs (planner-decisions-report.sh), which joins by
# "," only; INDEX.md and synth-marked test-data specs never count.
_planner_stop_param_used_by() {
  declare -f planner_decisions_param_specs >/dev/null 2>&1 ||
    source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-decisions-report.sh"
  planner_decisions_param_specs "$1" "$2" | sed 's/,/, /g'
}

# _planner_stop_param_previous <INIT> <key> — "<N>\t<value>" for the latest
# round file holding a specify-param:<key> answer, or nothing. A hint only.
_planner_stop_param_previous() {
  local ad f n best=0 v bestv=""
  ad="$(planner_initiative_dir "$1")/artifacts/answers"
  [ -d "$ad" ] || return 0
  for f in "$ad"/round-*.json; do
    [ -f "$f" ] || continue
    n="${f##*/round-}"
    n="${n%.json}"
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    [ "$n" -gt "$best" ] || continue
    v=$(jq -r --arg b "specify-param:$2" \
      '[(.answers // [])[] | select(.binding == $b) | (.value // "" | tostring)] | last // empty' "$f" 2>/dev/null)
    [ -n "$v" ] || continue
    best="$n"
    bestv="$v"
  done
  [ "$best" -gt 0 ] && printf '%s\t%s\n' "$best" "$bestv"
  return 0
}

# _planner_stop_specify_questions <INIT>
# The SPECIFY_DECISION questions as one JSON array: open outcome decisions in
# file order, then open parameter rows in table order (planner-specify-
# parameters D5). `[]` when nothing is open; rc 1 when proposal.md cannot be
# scanned. Read-only: the scans, never the gate (which writes the tripwire).
_planner_stop_specify_questions() {
  local init="$1" open params qs="[]" q oid h8 lno dq line
  local key kind name sugg pq text prev used hint unasked=""
  open=$(planner_specify_decisions_open "$init") || return 1
  if declare -f planner_specify_decisions_unasked >/dev/null 2>&1; then
    unasked=$(planner_specify_decisions_unasked "$init") || return 1
  fi
  params=""
  if declare -f planner_params_scan >/dev/null 2>&1; then
    params=$(planner_params_scan "$init") || return 1
  fi
  if [ -n "$open" ]; then
    while IFS=$'\t' read -r oid h8 lno dq; do
      [ -n "$oid" ] || continue
      q=$(_planner_stop_question "decision-${oid}-${h8}" "specify-answer:${oid}" \
        "Specify could not source business outcome ${oid} and needs a decision: $(_planner_stop_excerpt "$dq" "$_PLANNER_STOP_DECISION_MAX"). Answer in one line (at most 500 characters); it is written into proposal.md as a verbatim human decision. Answer __defer__ to leave it open and carry the question into the epic unresolved.")
      qs=$(jq -nc --argjson a "$qs" --argjson q "$q" '$a + [$q]')
    done <<<"$open"
  fi
  # Scan columns: key, line, kind, name, suggestion (may be empty), question.
  # Not `IFS=$'\t' read`: an empty suggestion would shift the columns.
  if [ -n "$params" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      key=$(cut -f1 <<<"$line")
      kind=$(cut -f3 <<<"$line")
      name=$(cut -f4 <<<"$line")
      sugg=$(cut -f5 <<<"$line")
      pq=$(cut -f6- <<<"$line")
      hint=$(_planner_stop_param_hint "$kind")
      text="$pq"
      if [ -n "$sugg" ]; then
        text="${text} Suggested: \"${sugg}\" — reply with exactly that text to accept it, or give your own value${hint}."
      else
        text="${text} Give a value${hint}."
      fi
      prev=$(_planner_stop_param_previous "$init" "$key")
      [ -n "$prev" ] &&
        text="${text} Previously answered in round $(cut -f1 <<<"$prev"): \"$(_planner_stop_excerpt "$(cut -f2- <<<"$prev")")\"."
      used=$(_planner_stop_param_used_by "$init" "$key")
      text="${text} (${name}; key ${key}, ${kind}${used:+; used by ${used}})"
      q=$(_planner_stop_question "param-${key}" "specify-param:${key}" \
        "$(_planner_stop_excerpt "$text" "$_PLANNER_STOP_DECISION_MAX")")
      qs=$(jq -nc --argjson a "$qs" --argjson q "$q" '$a + [$q]')
    done <<<"$params"
  fi
  # An outcome the agent marked as needing a person in a form the scan
  # refuses (planner_specify_decisions_unasked): one `note` question that
  # names the line and the exact form. No text of the line is quoted; the
  # stop ends when the line is edited, not when the note is answered.
  if [ -n "$unasked" ]; then
    while IFS=$'\t' read -r oid lno; do
      [ -n "$oid" ] || continue
      q=$(_planner_stop_question "unasked-${oid}-L${lno}" "note" \
        "proposal.md line ${lno} marks business outcome ${oid} as needing a person's decision, in a form the planner cannot ask. Edit that line so that it starts exactly with **Outcome:** NEEDS_HUMAN_DECISION — <question> (nothing before it: no list mark, quote mark or code span), or replace it with the decided outcome. Then answer resolved.")
      qs=$(jq -nc --argjson a "$qs" --argjson q "$q" '$a + [$q]')
    done <<<"$unasked"
  fi
  printf '%s\n' "$qs"
}

# _planner_stop_cq_questions <consensus.md> <pending|changed>
# The CONSENSUS_QUESTION (pending) or CONSENSUS_ANSWER_UNAPPLIED (changed)
# questions as one JSON array, in file order (planner-consensus-questions-stop
# D5). Ids oq-<n>-<hash8> / oqa-<n>-<hash8>, the shape planner-answers.sh
# parses; the question and the plan default are each cut at 600 characters.
# A pending line offers `keep` (and defaults to it) only when it states a
# plan default: without one there is nothing to keep.
_planner_stop_cq_questions() {
  local file="$1" want="$2" qs="[]" row n h8 st def text q
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    # cut, not `IFS=$'\t' read`: an empty default would shift the columns.
    n=$(cut -f1 <<<"$row")
    h8=$(cut -f2 <<<"$row")
    st=$(cut -f3 <<<"$row")
    def=$(cut -f4 <<<"$row")
    text=$(cut -f5- <<<"$row")
    [ "$st" = "$want" ] || continue
    if [ "$want" = "pending" ] && [ -n "$def" ]; then
      q=$(_planner_stop_question "oq-${n}-${h8}" "consensus-answer:question:${n}" \
        "Consensus left question ${n} for the owner: $(_planner_stop_excerpt "$text" "$_PLANNER_STOP_DECISION_MAX") Plan default: $(_planner_stop_excerpt "$def" "$_PLANNER_STOP_DECISION_MAX") Answer 'keep' to keep the plan default, or give your own answer in one line (at most ${PLANNER_CONSENSUS_QUESTIONS_ANSWER_MAX} characters, no '|', 'Answer:' or 'Applied:'); it is written into consensus.md." \
        "keep" "keep")
    elif [ "$want" = "pending" ]; then
      q=$(_planner_stop_question "oq-${n}-${h8}" "consensus-answer:question:${n}" \
        "Consensus left question ${n} for the owner: $(_planner_stop_excerpt "$text" "$_PLANNER_STOP_DECISION_MAX") No plan default is stated. Give your answer in one line (at most ${PLANNER_CONSENSUS_QUESTIONS_ANSWER_MAX} characters, no '|', 'Answer:' or 'Applied:'); it is written into consensus.md.")
    else
      q=$(_planner_stop_question "oqa-${n}-${h8}" "consensus-answer:question:${n}" \
        "The owner's answer to consensus question ${n} differs from the plan: $(_planner_stop_excerpt "$text" "$_PLANNER_STOP_DECISION_MAX") Change proposal.md and the specs to follow the answer, then answer 'applied' to mark it applied and run Crosscheck." \
        "applied" "")
    fi
    qs=$(jq -nc --argjson a "$qs" --argjson q "$q" '$a + [$q]')
  done < <(planner_consensus_questions_lines "$file" 2>/dev/null)
  printf '%s\n' "$qs"
}

# _planner_stop_param_literals_question <INIT> <count>
# The note question that replaces flag:accept:PARAM_LITERAL (planner-specify-
# parameters D5/D7): headless callers get no blanket accept. Each finding
# message carries its own accept command, `--accept PARAM_LITERAL@<slug>:"<literal>"`;
# the literals are read back from those.
_planner_stop_param_literals_question() {
  local init="$1" count="$2" log start list
  log=$(planner_state_log "$init") || return 1
  start=$(grep -n '|Crosscheck|check|start|' "$log" | tail -1 | cut -d: -f1)
  list=$(tail -n "+$((${start:-0} + 1))" "$log" | grep '^[^|]*|META|crosscheck|fail|PARAM_LITERAL ' |
    grep -o 'PARAM_LITERAL@[A-Za-z0-9_-]*:"[^"]*"$' | awk '!seen[$0]++' |
    sed 's/^PARAM_LITERAL@\([^:]*\):/\1 /' | paste -sd';' - | sed 's/;/; /g')
  _planner_stop_question "param-literals" "note" \
    "Crosscheck found ${count} unit literal(s) in acceptance criteria or Expected cells that no ## Parameters row declares: $(_planner_stop_excerpt "${list:-see state.log}" 300). Declare each value in proposal.md ## Parameters, or change the spec to a declared value, then answer 'resolved' to re-run Crosscheck. To accept one literal as genuine, run from a terminal: resume ${init} --accept PARAM_LITERAL@<slug>:\"<literal>\" (there is no headless accept)." \
    "resolved" ""
}

# _planner_stop_ownership_question <INIT> <count>
# The note question for the four ownership instance codes
# (planner-crosscheck-ownership D11), asked once for all of them: counts per
# code, the instance tokens read back from each fail message's trailing
# accept command, how to fix each kind, and the terminal accept forms.
_planner_stop_ownership_question() {
  local init="$1" log start lines code n counts="" list="" line tok seen=" "
  log=$(planner_state_log "$init") || return 1
  start=$(grep -n '|Crosscheck|check|start|' "$log" | tail -1 | cut -d: -f1)
  lines=$(tail -n "+$((${start:-0} + 1))" "$log" |
    grep -E '^[^|]*\|META\|crosscheck\|fail\|OWN_(MULTI_WRITER|MULTI_FIRE|NO_WRITER|TRIGGER_UNOWNED) ' | cut -d'|' -f5-)
  for code in OWN_MULTI_WRITER OWN_MULTI_FIRE OWN_NO_WRITER OWN_TRIGGER_UNOWNED; do
    n=$(grep -c "^${code} " <<<"$lines" || true)
    [ "${n:-0}" -gt 0 ] && counts+="${counts:+, }${n} ${code}"
  done
  planner_crosscheck_instance_load OWN_NO_WRITER >/dev/null 2>&1 || true
  if declare -f planner_crosscheck_ownership_instance >/dev/null 2>&1; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      tok=$(planner_crosscheck_ownership_instance "${line#* }")
      [ -n "$tok" ] || continue
      case "$seen" in *" ${tok} "*) continue ;; esac
      seen+="${tok} "
      list+="${list:+; }${tok}"
    done <<<"$lines"
  fi
  _planner_stop_question "ownership-findings" "note" \
    "Crosscheck found data-ownership conflicts in the specs' ## Writes and ## Reads tables: ${counts:-see state.log}. Instances: $(_planner_stop_excerpt "${list:-see state.log}" 300). Fix each in the specs: OWN_MULTI_WRITER, give the key one owner and have the others read it, or make each transition leave different states; OWN_NO_WRITER, add the write to the spec that owns the key, or anchor the read with code:, framework: or external:; OWN_MULTI_FIRE, keep one fire owner and make the others trigger it; OWN_TRIGGER_UNOWNED, add a fire row to the spec that owns the effect, or remove the trigger. Then answer 'resolved' to re-run Crosscheck. To accept one instance as genuine, run from a terminal: resume ${init} --accept <CODE>@<instance>:\"<reason>\", or <CODE>@*:\"<reason>\" for every instance the latest Crosscheck attempt found (there is no headless accept)." \
    "resolved" ""
}

# _planner_stop_acpre_question <INIT> <count>
# The note question for AC_PRECONDITION_UNREACHABLE (planner-ac-code-
# precondition D10): the count, the instance tokens read back from each fail
# message's trailing accept command, the three fixes and the terminal accept
# forms. AC_PRECONDITION_TABLE_INVALID keeps its flag:accept question.
_planner_stop_acpre_question() {
  local init="$1" count="$2" log start lines list="" line tok seen=" "
  log=$(planner_state_log "$init") || return 1
  start=$(grep -n '|Crosscheck|check|start|' "$log" | tail -1 | cut -d: -f1)
  lines=$(tail -n "+$((${start:-0} + 1))" "$log" |
    grep '^[^|]*|META|crosscheck|fail|AC_PRECONDITION_UNREACHABLE ' | cut -d'|' -f5-)
  planner_crosscheck_instance_load AC_PRECONDITION_UNREACHABLE >/dev/null 2>&1 || true
  if declare -f planner_crosscheck_acpre_instance >/dev/null 2>&1; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      tok=$(planner_crosscheck_acpre_instance "${line#* }")
      [ -n "$tok" ] || continue
      case "$seen" in *" ${tok} "*) continue ;; esac
      seen+="${tok} "
      list+="${list:+; }${tok}"
    done <<<"$lines"
  fi
  _planner_stop_question "ac-precondition-findings" "note" \
    "Crosscheck found ${count} acceptance criterion precondition(s) the code cannot reach: a criterion needs a starting state the schema forbids. Instances: $(_planner_stop_excerpt "${list:-see state.log}" 300). Fix each in the spec: change the criterion, mark the ## Preconditions row Mode input if the test submits the value, or set Basis spec:<slug> for a spec of this initiative that changes the schema. Then answer 'resolved' to re-run Crosscheck. To accept one instance as genuine, run from a terminal: resume ${init} --accept AC_PRECONDITION_UNREACHABLE@<slug>/<key>/<requires>:\"<reason>\", or AC_PRECONDITION_UNREACHABLE@*:\"<reason>\" for every instance the latest Crosscheck attempt found (there is no headless accept)." \
    "resolved" ""
}

_planner_stop_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

# Unaccepted blocking codes from the latest Crosscheck attempt, one
# "<CODE>\t<count>\t<first message>" line each, sorted by code.
_planner_stop_crosscheck_codes() {
  local init="$1" log start accepted
  log=$(planner_state_log "$init") || return 1
  start=$(grep -n '|Crosscheck|check|start|' "$log" | tail -1 | cut -d: -f1)
  [ -n "$start" ] || return 0

  # Accepted codes, read the way planner_crosscheck_run reads them: once
  # accepted, a code stays accepted for the life of the initiative.
  accepted=" $(grep '^[^|]*|META|crosscheck|accepted|' "$log" | cut -d'|' -f5- |
    awk '{print $1}' | sort -u | tr '\n' ' ')"

  tail -n "+$((start + 1))" "$log" | grep '^[^|]*|META|crosscheck|fail|' |
    cut -d'|' -f5- | awk -v accepted="$accepted" '
      { code = $1; msg = $0; sub(/^[^ ]+ ?/, "", msg)
        if (index(accepted, " " code " ")) next
        if (!(code in count)) first[code] = msg
        count[code]++ }
      END { for (c in count) printf "%s\t%d\t%s\n", c, count[c], first[c] }' |
    LC_ALL=C sort
}

# The codes of a `ready` object that still count after its waivers: the
# rule of ticket-auto-pipeline's manifest-write.sh (_MANIFEST_JQ_UNWAIVED),
# as the same jq line (the key `*`, a legacy waiver, waives every code but
# BODY_DRIFT, BODY_UNVERIFIED and FLAG_NEEDS_INFO). Held equal by
# lib/tests/test-planner-readiness-waiver.sh.
_PLANNER_STOP_JQ_UNWAIVED='def unwaived: ((.waived // {}) | keys) as $w | (.missing // []) as $m | if ($w | index("*")) != null then [$m[] | select(. == "BODY_DRIFT" or . == "BODY_UNVERIFIED" or . == "FLAG_NEEDS_INFO")] else $m - $w end;'

# Waivable not-ready codes per Refinement child, "<TID>\t<CODE>" each, in
# epic-children order then code order. SEMANTIC_UNAVAILABLE/UNVERIFIED/STALE
# are excluded: resume retries those by itself, a waiver is not the answer.
# BODY_DRIFT/BODY_UNVERIFIED are excluded too — never waivable, they get the
# refresh question instead (_planner_stop_refinement_body_tids) — and so is
# any code in `ready.demoted` (an audit demotion no longer blocks).
_planner_stop_refinement_codes() {
  local init="$1"
  declare -f _planner_refinement_source_deps >/dev/null 2>&1 ||
    source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-refinement.sh"
  _planner_refinement_source_deps >/dev/null 2>&1 || return 1

  local epic_id children tid ready_json
  epic_id=$(planner_epic_id "$init") || return 1
  children=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
  [ -n "$children" ] || children='[]'

  for tid in $(echo "$children" | jq -r '.[]' 2>/dev/null); do
    ready_json=$(get_ticket_manifest_field "$tid" ready 2>/dev/null)
    [ -n "$ready_json" ] && [ "$ready_json" != "null" ] || continue
    echo "$ready_json" | jq -r --arg tid "$tid" "$_PLANNER_STOP_JQ_UNWAIVED"'
      select(.status != "ready")
      | (.demoted // {} | keys) as $d
      | unwaived[]
      | select(. as $c | ($d | index($c)) | not)
      | select(. != "SEMANTIC_UNAVAILABLE" and . != "SEMANTIC_UNVERIFIED" and . != "SEMANTIC_STALE")
      | select(. != "BODY_DRIFT" and . != "BODY_UNVERIFIED")
      | "\($tid)\t\(.)"' 2>/dev/null | LC_ALL=C sort -u
  done
}

# Not-ready Refinement children held on BODY_DRIFT or BODY_UNVERIFIED
# (planner-refinement-convergence D6), "<TID>\t<CODE[,CODE]>" each, in
# epic-children order.
_planner_stop_refinement_body_tids() {
  local init="$1"
  declare -f _planner_refinement_source_deps >/dev/null 2>&1 ||
    source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-refinement.sh"
  _planner_refinement_source_deps >/dev/null 2>&1 || return 1

  local epic_id children tid ready_json
  epic_id=$(planner_epic_id "$init") || return 1
  children=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
  [ -n "$children" ] || children='[]'

  for tid in $(echo "$children" | jq -r '.[]' 2>/dev/null); do
    ready_json=$(get_ticket_manifest_field "$tid" ready 2>/dev/null)
    [ -n "$ready_json" ] && [ "$ready_json" != "null" ] || continue
    echo "$ready_json" | jq -r --arg tid "$tid" '
      select(.status != "ready")
      | [(.missing // [])[] | select(. == "BODY_DRIFT" or . == "BODY_UNVERIFIED")] | unique
      | select(length > 0)
      | "\($tid)\t\(join(","))"' 2>/dev/null
  done
}

# _planner_stop_unevaluated <INIT> — "<n>\t<TID,...>" for the epic's
# children the evaluator could not judge (planner_refinement_unevaluated),
# nothing when there are none or no epic, "unknown" when the manifests
# cannot be read. Runs in a subshell: sourcing stays out of the caller.
_planner_stop_unevaluated() {
  (
    local log tids
    log=$(planner_state_log "$1") || exit 0
    grep -q '^[^|]*|EpicGen|' "$log" 2>/dev/null || exit 0
    declare -f planner_refinement_unevaluated >/dev/null 2>&1 ||
      source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-refinement.sh" 2>/dev/null || {
      echo unknown
      exit 0
    }
    _planner_refinement_source_deps >/dev/null 2>&1 || {
      echo unknown
      exit 0
    }
    tids=$(planner_refinement_unevaluated "$1" 2>/dev/null | cut -f1 | paste -sd, -)
    [ -z "$tids" ] || printf '%s\t%s\n' "$(awk -F, '{print NF}' <<<"$tids")" "$tids"
  )
}

# planner_stop_describe_json <INIT>
# Prints the stop model as one JSON object.
planner_stop_describe_json() {
  local init="$1" log pos round
  planner_validate_initiative_id "$init" || return 1
  log=$(planner_state_log "$init") || return 1
  if [ ! -f "$log" ]; then
    echo "planner-stop-describe: no state log for '${init}'" >&2
    return 1
  fi

  pos=$(planner_position_derive "$init")
  if [ -z "$pos" ]; then
    local unev
    unev=$(_planner_stop_unevaluated "$init")
    if [ -z "$unev" ]; then
      _planner_stop_terminal COMPLETED
    else
      _planner_stop_terminal COMPLETED | jq -c --arg u "$unev" \
        '. + {unevaluated: ($u | split("\t") | {count: .[0], tickets: (.[1] // "")})}'
    fi
    return 0
  fi

  round=$(planner_stop_round "$init")
  local q questions="[]"

  # ── ADR gate ───────────────────────────────────────────────────────────
  # Bound as `note`, not `adr:<ID>`: adr-store.sh's adr_accept refuses to run
  # inside an agent session (CLAUDE_CODE_SESSION_ID), so acceptance stays a
  # human action outside the planner. The answer only records that it was done.
  if [ "$pos" = "Architecture" ]; then
    local hit verdict adr_id
    if hit=$(planner_adr_gate_blocked "$init" "Architecture" "design"); then
      verdict=$(printf '%s' "$hit" | cut -f1)
      adr_id=$(printf '%s' "$hit" | cut -f2)
      q=$(_planner_stop_question "adr-${adr_id:-unknown}" "note" \
        "Architecture is parked on the ADR gate (${verdict}, ${adr_id:-no id}). Accept or resolve ${adr_id:-the ADR} out of band (adr-store.sh accept), then answer 'resolved' to re-run Architecture." \
        "resolved" "")
      questions=$(jq -nc --argjson q "$q" '[$q]')
      _planner_stop_model ADR_GATE "artifacts/architecture.md" "$round" "$questions"
      return 0
    fi
  fi

  # ── Specify decisions ──────────────────────────────────────────────────
  # Read-only: the scan of proposal.md, never planner_specify_gate (which
  # writes the tripwire line). Checked before the create gate and --until,
  # so a run stopped by --until Specify surfaces the decision in the same
  # run. No OPTIONS and no DEFAULT: a default would be a business outcome
  # the planner made up.
  # Parameter rows (planner-specify-parameters) follow the outcomes in the
  # same block; a legacy initiative's scan prints none.
  if [ "$pos" = "Review" ]; then
    if ! questions=$(_planner_stop_specify_questions "$init"); then
      echo "planner-stop-describe: cannot scan proposal.md for '${init}'" >&2
      return 1
    fi
    if [ "$questions" != "[]" ]; then
      _planner_stop_model SPECIFY_DECISION "artifacts/proposal.md" "$round" "$questions" input either
      return 0
    fi
  fi

  # ── consensus readiness ────────────────────────────────────────────────
  # Read-only, like the halt itself (planner-consensus-gate.sh): bound as
  # `note` — the answer records that the plan was fixed; the gate releases
  # only when consensus.md's Readiness is no longer `blocked`.
  if [ "$pos" = "Crosscheck" ]; then
    local cg_rc=0
    planner_consensus_gate "$init" || cg_rc=$?
    if [ "$cg_rc" -eq 3 ]; then
      q=$(_planner_stop_question "consensus-blocked" "note" \
        "Consensus marked the plan Readiness: blocked — it could not resolve a blocking review finding. Fix the plan, change consensus.md's Readiness to ready-for-spec (or re-run Consensus), then answer 'resolved' to run Crosscheck." \
        "resolved" "")
      questions=$(jq -nc --argjson q "$q" '[$q]')
      _planner_stop_model CONSENSUS_BLOCKED "artifacts/consensus.md" "$round" "$questions"
      return 0
    fi
  fi

  # ── consensus owner questions (planner-consensus-questions-stop D5) ────
  # Marker initiatives only. Read-only: the same gate function the router's
  # `consensus` case runs after Readiness, so this block is reported exactly
  # when the gate halts. consensus.md is read as it is on disk; the pre gate's
  # sync, which types untyped bullets, is the router's, never the describer's.
  if [ "$pos" = "Crosscheck" ] && declare -f planner_consensus_questions_gate >/dev/null 2>&1; then
    local cq_dir cq_rc=0
    cq_dir=$(planner_initiative_dir "$init") || return 1
    planner_consensus_questions_gate "$init" "$cq_dir" || cq_rc=$?
    case "$cq_rc" in
    3)
      questions=$(_planner_stop_cq_questions "${cq_dir}/artifacts/consensus.md" pending)
      _planner_stop_model CONSENSUS_QUESTION "artifacts/consensus.md" "$round" "$questions" input either
      return 0
      ;;
    4)
      questions=$(_planner_stop_cq_questions "${cq_dir}/artifacts/consensus.md" changed)
      _planner_stop_model CONSENSUS_ANSWER_UNAPPLIED "artifacts/consensus.md" "$round" "$questions"
      return 0
      ;;
    esac
  fi

  # ── Specify decisions, second stop (planner-specify-parameters D4) ─────
  # After Consensus, before Crosscheck: rows and outcome markers Consensus
  # added or reopened. Contract initiatives only — the describer does not go
  # through the gate, so it checks the marker itself. A separate block: the
  # Review guard above is not widened.
  if [ "$pos" = "Crosscheck" ] && declare -f planner_params_contract_initiative >/dev/null 2>&1 &&
    planner_params_contract_initiative "$init"; then
    if ! questions=$(_planner_stop_specify_questions "$init"); then
      echo "planner-stop-describe: cannot scan proposal.md for '${init}'" >&2
      return 1
    fi
    if [ "$questions" != "[]" ]; then
      _planner_stop_model SPECIFY_DECISION "artifacts/proposal.md" "$round" "$questions" input either
      return 0
    fi
  fi

  # ── draft readiness (planner-draft-readiness D6) ───────────────────────
  # Read-only: composes the drafts in memory and compares them with the
  # verdict files. Checked before the create gate, like the consensus gate.
  local dr_state="none"
  if [ "$pos" = "EpicGen" ]; then
    dr_state=$(planner_draft_readiness_state "$init" 2>/dev/null) || dr_state="none"
    if [ "$dr_state" = "blocked" ]; then
      local d_slug d_code d_quote d_text d_hist d_harness=0
      local -A d_seen=()
      local -a d_order=()
      while IFS=$'\t' read -r d_slug d_code d_quote; do
        [ -n "$d_slug" ] || continue
        [ -n "${d_seen[$d_slug]:-}" ] || d_order+=("$d_slug")
        d_seen[$d_slug]+="${d_code}${d_quote:+ ${d_quote}}; "
      done < <(planner_draft_readiness_blocked_findings "$init")
      for d_slug in "${d_order[@]}"; do
        d_text="${d_seen[$d_slug]%; }"
        if [ "$d_slug" = "(run)" ] && [ "${d_text%% *}" = "HARNESS_ERROR" ]; then
          d_harness=1
          q=$(_planner_stop_question "draft-run" "note" \
            "The semantic evaluator could not judge $(_planner_stop_excerpt "${d_text#HARNESS_ERROR }") drafts — a harness error, not a plan defect. Answer 'resolved' to re-run draft readiness (unevaluated drafts are re-judged)." "resolved" "")
        elif [ "$d_slug" = "(run)" ]; then
          q=$(_planner_stop_question "draft-run" "note" \
            "Draft readiness stopped the revise loop: $(_planner_stop_excerpt "$d_text"). Answer 'resolved' to re-run draft readiness." "resolved" "")
        else
          d_hist=$(planner_draft_readiness_history "$init" "$d_slug" 2>/dev/null)
          q=$(_planner_stop_question "draft-${d_slug}" "note" \
            "The draft ticket body for spec ${d_slug} is not ready: $(_planner_stop_excerpt "$d_text").${d_hist:+ Auto-revise: ${d_hist}.} Edit artifacts/specs/${d_slug}.md, then answer 'resolved' to re-run draft readiness." \
            "resolved" "")
        fi
        questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
      done
      q=$(_planner_stop_question "accept-DRAFT_NOT_READY" "flag:accept:DRAFT_NOT_READY" \
        "Accept the draft readiness findings as they are and continue? Give a reason (or __skip__). The accept holds only until a spec changes.")
      questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
      q=$(_planner_stop_question "draft-resolved" "note" \
        "Answer 'resolved' once the specs are fixed; the resume re-runs Crosscheck when a spec changed, then draft readiness." \
        "resolved" "")
      questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
      if [ "$d_harness" = 1 ]; then
        _planner_stop_model DRAFT_HARNESS_ERROR "artifacts/draft-readiness/" "$round" "$questions"
      else
        _planner_stop_model DRAFT_NOT_READY "artifacts/draft-readiness/" "$round" "$questions"
      fi
      return 0
    fi
  fi

  # ── create gate ────────────────────────────────────────────────────────
  if planner_phase_writes_linear "$pos" && ! planner_create_authorized "$init"; then
    local create_text="Planning for ${init} reached the create gate: Crosscheck passed and nothing is in Linear yet. Create the epic and its tickets in Linear?"
    # planner-decisions-report B6 (D8): the counts sentence, marked
    # initiatives only — display, never read back by --answers.
    local counts_line=""
    declare -f planner_decisions_owner_line >/dev/null 2>&1 &&
      counts_line=$(planner_decisions_owner_line "$init")
    [ -n "$counts_line" ] && create_text="${create_text} ${counts_line}"
    [ "$dr_state" = "stale" ] &&
      create_text="${create_text} The specs changed since the last draft readiness run, so it runs again first on resume."
    q=$(_planner_stop_question "create" "flag:create" \
      "$create_text" \
      "yes|no" "no")
    questions=$(jq -nc --argjson q "$q" '[$q]')
    _planner_stop_model CREATE_GATE "artifacts/specs/" "$round" "$questions"
    return 0
  fi

  # ── project gate ───────────────────────────────────────────────────────
  if [ "$pos" = "EpicGen" ]; then
    local last candidate=""
    declare -f planner_project_gate_held >/dev/null 2>&1 ||
      source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-project-gate.sh"
    # The gate's own line (planner_project_gate_held), or the phase fail line
    # the gate wrote before it had one.
    candidate=$(planner_project_gate_held "$init") || candidate=""
    last=$(_planner_stop_last_phase_line "$log" "EpicGen")
    # An answer already on record (--project, --no-project) ends the question.
    if [ -n "$(planner_config_get "$init" "linear-project")" ] ||
      [ "$(planner_config_get "$init" "no-project")" = "true" ]; then
      last=""
    fi
    case "${candidate:+held}|${last}" in
    "held|"* | "|project|fail|"*"matches this initiative"*)
      [ -n "$candidate" ] ||
        candidate=$(printf '%s' "$last" | sed -n "s/.*team project '\(.*\)' matches this initiative.*/\1/p")
      if [ -n "$candidate" ]; then
        q=$(_planner_stop_question "project" "flag:project" \
          "Epic Gen stopped: no Linear project is set, but the team project '${candidate}' matches this initiative. File the epic and its tickets under it? Answer with a project name or id, or __none__ for no project." \
          "${candidate}|__none__" "")
        questions=$(jq -nc --argjson q "$q" '[$q]')
        _planner_stop_model PROJECT_GATE "state.log#EpicGen-project" "$round" "$questions"
        return 0
      fi
      ;;
    esac
  fi

  # ── crosscheck blocker ─────────────────────────────────────────────────
  if [ "$pos" = "Crosscheck" ] &&
    [ "$(grep '|Crosscheck|check|' "$log" | tail -1 | cut -d'|' -f4)" = "fail" ]; then
    local code count msg
    local cited note notes_done=" "
    declare -f planner_crosscheck_instance_field >/dev/null 2>&1 ||
      source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-crosscheck.sh"
    while IFS=$'\t' read -r code count msg; do
      [ -n "$code" ] || continue
      # A per-instance code (PLANNER_CROSSCHECK_INSTANCE_CODES — PARAM_LITERAL,
      # planner-specify-parameters) never gets a blanket accept: a new
      # instance must always block. Its note question (for PARAM_LITERAL, one
      # naming each literal and the terminal per-literal accept), once per note.
      if planner_crosscheck_is_instance_code "$code"; then
        note=$(planner_crosscheck_instance_field "$code" note)
        [ -n "$note" ] || continue
        case "$notes_done" in *" ${note} "*) continue ;; esac
        notes_done="${notes_done}${note} "
        q=$("$note" "$init" "$count")
        questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
        continue
      fi
      case "$code" in
      CITED_ARTIFACT_*)
        # #515: an unanswered artifact gets its own question, whose answer is
        # written into consensus.md. Emitted ahead of the code's accept
        # question, which stays as the blanket override (#504).
        if [ "$code" = "CITED_ARTIFACT_UNRESOLVED" ]; then
          while IFS= read -r q; do
            [ -n "$q" ] || continue
            questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
          done < <(_planner_stop_cited_questions "$init")
        fi
        # #504: name every artifact, and say how to answer each one; the
        # accept binding stays as the blanket override.
        cited=$(_planner_stop_cited_names "$init" "$code")
        q=$(_planner_stop_question "accept-${code}" "flag:accept:${code}" \
          "Crosscheck blocking finding ${code} (${count}x) for cited artifact(s): ${cited:-see state.log} — answer each in consensus.md ## Open Questions (Answer: exists:<where>, external:<who> or generate), set the matching specs' Source to it, and resume. Or accept the code for every artifact as genuine and expected: answer with the reason, or __skip__ to fix the artifacts instead.")
        ;;
      *)
        # planner-test-data-derivation: one TESTDATA_CONFIRM question per
        # spec, ahead of the code's blanket accept question.
        if [ "$code" = "TEST_DATA_IMPLIED" ]; then
          while IFS= read -r q; do
            [ -n "$q" ] || continue
            questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
          done < <(_planner_stop_testdata_questions "$init")
        fi
        q=$(_planner_stop_question "accept-${code}" "flag:accept:${code}" \
          "Crosscheck blocking finding ${code} (${count}x): $(_planner_stop_excerpt "$msg") — Accept it as genuine and expected? Answer with the reason, or __skip__ to fix the artifacts instead.")
        ;;
      esac
      questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
    done < <(_planner_stop_crosscheck_codes "$init")
    if [ "$questions" != "[]" ]; then
      _planner_stop_model CROSSCHECK_BLOCKED "state.log#Crosscheck" "$round" "$questions"
      return 0
    fi
  fi

  # ── refinement halt ────────────────────────────────────────────────────
  if [ "$pos" = "Refinement" ] && grep -q '|META|refinement-gate|fail|' "$log" 2>/dev/null; then
    local tid code
    # Sourced here, not inside the helper: the helper runs in a process
    # substitution, and planner_epic_id is needed in this shell too.
    declare -f planner_epic_id >/dev/null 2>&1 ||
      source "${_PLANNER_STOP_DESCRIBE_DIR}/planner-refinement.sh"
    # Body drift is answered by taking Linear's text, never by a waiver
    # (planner-refinement-convergence D6): one question for the epic, bound
    # to the one-shot --refresh-bodies flag.
    local body_list
    body_list=$(_planner_stop_refinement_body_tids "$init" | awk -F'\t' '{printf "%s%s (%s)", (NR > 1 ? ", " : ""), $1, $2}')
    if [ -n "$body_list" ]; then
      q=$(_planner_stop_question "refresh-bodies" "flag:refresh-bodies" \
        "Refinement cannot trust these bodies: $(_planner_stop_excerpt "$body_list"). BODY_DRIFT means the Linear description and the body Refinement evaluated disagree; BODY_UNVERIFIED means Linear could not be read. Neither can be waived. Take Linear's text for every drifted ticket (resume --refresh-bodies)? For a local-ahead ticket, copy the local edit into Linear first." \
        "yes|no" "no")
      questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
    fi
    while IFS=$'\t' read -r tid code; do
      [ -n "$tid" ] || continue
      if [ "$code" = "FLAG_NEEDS_INFO" ]; then
        # A person's hold: a waiver is refused outside a terminal, and it
        # would not release the ticket. Clearing the flag does.
        q=$(_planner_stop_question "needs-info-${tid}" "note" \
          "${tid} is held for missing information (needs-info). This cannot be waived here. Give the information on the ticket, then clear the hold with /ticket-flow ${tid} needs-info-resolved. Answer 'resolved' to resume." "resolved" "")
      else
        q=$(_planner_stop_question "waive-${tid}-${code}" "waive:${tid}:${code}" \
          "${tid} is not ready: ${code}. Waive it? Answer with the reason, or __skip__ to fix the ticket instead.")
      fi
      questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
    done < <(_planner_stop_refinement_codes "$init")
    if [ "$questions" != "[]" ]; then
      _planner_stop_model REFINEMENT_HALT "epic $(planner_epic_id "$init")" "$round" "$questions"
      return 0
    fi
    # Halted on the unevaluated share (seam-gate-safety D4): nothing to
    # waive, a resume re-judges those tickets.
    local r_fail
    r_fail=$(grep '|META|refinement-gate|fail|' "$log" | tail -1 | cut -d'|' -f5-)
    if [ "${r_fail%% *}" = "HARNESS_ERROR" ]; then
      q=$(_planner_stop_question "refinement-harness-error" "note" \
        "The semantic evaluator could not judge $(_planner_stop_excerpt "${r_fail#HARNESS_ERROR }") — a harness error, not a plan defect. Answer 'resolved' to resume; Refinement re-judges those tickets." "resolved" "")
      questions=$(jq -nc --argjson a "$questions" --argjson q "$q" '$a + [$q]')
      _planner_stop_model REFINEMENT_HARNESS_ERROR "epic $(planner_epic_id "$init")" "$round" "$questions"
      return 0
    fi
  fi

  # ── --until stop ───────────────────────────────────────────────────────
  local until_phase until_idx pos_idx
  until_phase=$(planner_config_get "$init" "stop-after")
  if [ -n "$until_phase" ]; then
    until_idx=$(planner_phase_index "$until_phase" 2>/dev/null) || until_idx=-1
    pos_idx=$(planner_phase_index "$pos" 2>/dev/null) || pos_idx=-1
    if [ "$until_idx" -ge 0 ] && [ "$pos_idx" -eq $((until_idx + 1)) ] &&
      planner_phase_is_done "$init" "$until_phase"; then
      q=$(_planner_stop_question "continue" "note" \
        "The run stopped after ${until_phase} because --until ${until_phase} was set. Answer 'continue' to resume from ${pos}." \
        "continue" "")
      questions=$(jq -nc --argjson q "$q" '[$q]')
      _planner_stop_model UNTIL_STOP "state.log#stop-after" "$round" "$questions"
      return 0
    fi
  fi

  if planner_phase_retries_exhausted "$init" "$pos"; then
    _planner_stop_terminal FAILED_RETRY_EXHAUSTED "${pos} exhausted its retry budget"
    return 0
  fi

  _planner_stop_terminal RUNNING "resume continues from ${pos}"
}

# planner_stop_describe <INIT>
# Prints the v2 hold block, or one REASON=<terminal> line.
planner_stop_describe() {
  local model
  model=$(planner_stop_describe_json "$1") || return 1

  if [ "$(printf '%s' "$model" | jq -r '.terminal')" = "true" ]; then
    echo "REASON=$(printf '%s' "$model" | jq -r '.reason')"
    printf '%s' "$model" | jq -r '.unevaluated // empty | "UNEVALUATED=\(.count)", "UNEVALUATED_TICKETS=\(.tickets)"'
    return 0
  fi

  # Values are single-line by construction (_planner_stop_excerpt and the
  # fixed templates above); jq -r renders them as data, never through a shell.
  printf '%s' "$model" | jq -r '
    "=== HUMAN_HOLD ===",
    "SCHEMA_VERSION: 2",
    "PHASE: \(.phase)",
    "REASON: \(.reason)",
    "BLOCKS: \(.blocks)",
    "ROUND: \(.round)",
    "KIND: \(.kind)",
    "AUDIENCE: \(.audience)",
    (.questions | to_entries[] | (.key + 1) as $n | .value |
      "QUESTION_\($n): \(.text)",
      "QUESTION_\($n)_ID: \(.id)",
      (if .options then "QUESTION_\($n)_OPTIONS: \(.options | join("|"))" else empty end),
      (if .default then "QUESTION_\($n)_DEFAULT: \(.default)" else empty end),
      "QUESTION_\($n)_BINDING: \(.binding)"),
    "=== END HUMAN_HOLD ==="'
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  if [ -z "${1:-}" ]; then
    echo "Usage: planner-stop-describe.sh <INIT_ID> [--json]" >&2
    exit 2
  fi
  if [ "${2:-}" = "--json" ]; then
    planner_stop_describe_json "$1"
  else
    planner_stop_describe "$1"
  fi
  exit $?
fi
