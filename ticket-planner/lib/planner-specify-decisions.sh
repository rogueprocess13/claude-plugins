#!/usr/bin/env bash
# planner-specify-decisions.sh — Specify's open business decisions
# (planner-specify-waiting-on-human).
#
# When no source gives an outcome an actor and a need, the Specify prompt has
# the agent write, under `## Business Outcomes` → `### O<n>`:
#
#   **Outcome:** NEEDS_HUMAN_DECISION — <question>
#
# and then finish the phase as usual. This file is the bash that notices. It
# scans proposal.md for those markers, gates the dispatch of Review on them,
# and renders the line that replaces a marker once a person answers or defers
# it. "Open" is a property of proposal.md, never of the state log: an answer
# removes its marker, so the next scan simply does not find it. Nothing here
# changes the state machine.
#
# Functions:
#   planner_specify_decisions_scan <INIT>    one line per decision, in file
#                                            order: O<n>\t<hash8>\t<line_no>\t<question>
#                                            rc 0 (also: no proposal), 1 cannot read
#   planner_specify_decisions_all <INIT>     every decision in any form (marker,
#                                            answered, deferred), file order:
#                                            O<n>\t<form>\t<line_no>\t<text>\t<title>
#                                            rc 0 (also: no proposal), 1 cannot read
#   planner_specify_decisions_open <INIT>    same output and rc (every decision
#                                            the scan takes is open)
#   planner_specify_decisions_stray <INIT>   tripwire: <line_no>\t<reason> for every
#                                            non-fenced NEEDS_HUMAN_DECISION line the
#                                            scan did not take; reason is one of
#                                            outside|heading|duplicate|variant|prose|param
#                                            (param: an invalid `## Parameters` row of a
#                                            contract initiative; valid rows are skipped)
#                                            rc 0, 1 cannot read
#   planner_specify_decisions_unasked <INIT> O<n>\t<line_no> for every `variant` line
#                                            under a `### O<n>` heading the scan reads
#                                            whose subsection holds no marker the scan
#                                            takes: the agent wrote that the outcome needs
#                                            a person, in a form that cannot be asked.
#                                            rc 0, 1 cannot read
#   planner_specify_gate <INIT>              rc 0 clear, 3 at least one open decision,
#                                            unasked outcome marker
#                                            or open parameter row (planner_params_scan,
#                                            contract initiatives only), 1 cannot scan. Writes no phase line; its
#                                            only write is one deduplicated
#                                            META|specify-gate|warn line per proposal sha8,
#                                            and under open-gap-overlap-v1 the
#                                            META|open-gap|warn lines (_planner_open_gap_tripwire)
#   planner_specify_halt_report <INIT> <STATE_DIR> [<position>]
#                                            the halt prose (stdout); rc 0, 1 cannot scan.
#                                            <position> Crosscheck words the first line
#                                            as the second stop after Consensus; under
#                                            open-gap-overlap-v1 the Review headline names
#                                            rows asked by the Open Gaps rule, and a line
#                                            lists rows the cap held back
#   planner_specify_render_answer <value> <round> <role>
#                                            the answered Outcome line; rc 1 bad round/role
#   planner_specify_render_defer <question>  the deferred Outcome line
#   planner_specify_substitute <proposal> <out> <line_no> <rendered>
#                                            writes <proposal> with line <line_no>
#                                            replaced by <rendered> to <out>; rc 0 ok,
#                                            1 I/O or usage, 2 target line is not a marker
#
# Scan rules (design D2): a line opening a ``` or ~~~ fence toggles fence state
# and fenced lines are never looked at. The section runs from
# `## Business Outcomes` to the next `#`/`##` heading. A subsection opens at
# `### O<n>` with <n> 1–999 and no leading zero — the same pattern as the
# `specify-answer:O<n>` binding in ticket-auto-pipeline's human-hold-parse.sh,
# so the scan can never emit a binding the parser rejects. A marker is
# anchored at the line start; only the first one in a subsection is taken.
# hash8 = first 8 hex of sha256("<oid>\n<question>").
#
# Values reach awk only through ENVIRON, never as program text or -v (which
# would interpret backslash escapes). Written without regex intervals, so
# mawk runs it, and under LC_ALL=C so `—`/`–` compare as bytes everywhere.
#
# Sourceable library. No set -euo pipefail at file scope (repo convention for
# this directory).

_PLANNER_SPECIFY_DECISIONS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_log >/dev/null 2>&1 ||
  source "${_PLANNER_SPECIFY_DECISIONS_DIR}/planner-state.sh"

PLANNER_SPECIFY_MARKER="NEEDS_HUMAN_DECISION"

_planner_specify_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

# _planner_specify_proposal <INIT> — print the proposal path. rc 0 exists and
# is readable, 2 does not exist, 1 cannot resolve or cannot read.
_planner_specify_proposal() {
  local dir p
  dir=$(planner_initiative_dir "$1") || return 1
  p="${dir}/artifacts/proposal.md"
  printf '%s\n' "$p"
  [ -e "$p" ] || return 2
  { [ -f "$p" ] && [ -r "$p" ]; } || return 1
  return 0
}

# _planner_specify_awk <file> — the one scan pass. Prints
#   T<TAB>O<n><TAB><line_no><TAB><question>   for a taken decision
#   S<TAB><line_no><TAB><reason>[<TAB>O<n>]    for a tripwire line; a `variant`
#                                              line under a first `### O<n>`
#                                              heading also names that outcome
#   H<TAB>O<n><TAB><title>                     for each first `### O<n>` heading
#   A<TAB>O<n><TAB><line_no><TAB><form><TAB><text>
#                                              for an answered or deferred line
# The scan reads only T, the tripwire only S; H and A feed
# planner_specify_decisions_all.
_planner_specify_awk() {
  # shellcheck disable=SC2016  # awk program, not shell
  LC_ALL=C _PSD_TOKEN="$PLANNER_SPECIFY_MARKER" awk '
    function ltrim(s) { sub(/^[ \t]+/, "", s); return s }
    function rtrim(s) { sub(/[ \t]+$/, "", s); return s }
    # The fence character this line opens or closes with, or "".
    function fence_char(s) {
      sub(/^(   |  | )?/, "", s)
      if (substr(s, 1, 3) == "```") return "`"
      if (substr(s, 1, 3) == "~~~") return "~"
      return ""
    }
    # Is s (already left-stripped of decoration) an outcome marker in one of
    # the forms the scan refuses? Used to tell "variant" from "prose".
    function variant_head(s) {
      if (index(s, "**Outcome:**") == 1) s = substr(s, 13)
      else if (index(s, "**Outcome**:") == 1) s = substr(s, 13)
      else return 0
      s = ltrim(s)
      return index(s, tok) == 1
    }
    BEGIN { tok = ENVIRON["_PSD_TOKEN"]; fence = ""; in_sec = 0; sub_state = "none" }
    {
      line = $0
      sub(/\r$/, "", line)
      fc = fence_char(line)
      if (fence != "") {
        if (fc == fence) fence = ""
        next
      }
      if (fc != "") { fence = fc; next }

      if (line ~ /^## Business Outcomes[ \t]*$/) {
        in_sec = 1; sub_state = "none"; next
      }
      if (line ~ /^#[ \t]/ || line ~ /^#$/ || line ~ /^##[ \t]/ || line ~ /^##$/) {
        in_sec = 0; sub_state = "none"
      } else if (in_sec && (line ~ /^###[ \t]/ || line ~ /^###$/)) {
        s = line
        sub(/^###[ \t]*/, "", s)
        id = s
        if (match(s, /[ \t]/)) id = substr(s, 1, RSTART - 1)
        if (id ~ /^O[1-9][0-9]?[0-9]?$/) {
          if (id in seen) sub_state = "dup"
          else {
            seen[id] = 1; sub_state = "ok"; cur = id; taken = 0; formed = 0
            # The heading text after the id, for planner_specify_decisions_all.
            ht = substr(s, length(id) + 1)
            gsub(/\t/, " ", ht)
            ht = ltrim(ht)
            n = split("\342\200\224 \342\200\223 -- - :", seps, " ")
            for (i = 1; i <= n; i++) {
              if (index(ht, seps[i]) == 1) { ht = substr(ht, length(seps[i]) + 1); break }
            }
            print "H\t" id "\t" rtrim(ltrim(ht))
          }
        } else {
          sub_state = "bad"
        }
        # A heading line is never a marker; a token in it is prose.
        if (index(line, tok)) print "S\t" NR "\tprose"
        next
      }

      # The answered and deferred forms intake renders (they never hold the
      # token), for planner_specify_decisions_all: the first one of a
      # subsection, as A<TAB>O<n><TAB><line_no><TAB><form><TAB><text>.
      if (in_sec && sub_state == "ok" && !formed && index(line, "**Outcome:**") == 1) {
        r = ltrim(substr(line, 13))
        f = ""
        if (index(r, "Human decision (verbatim, round ") == 1) f = "answered"
        else if (index(r, "Deferred decision:") == 1) { f = "deferred"; r = ltrim(substr(r, 19)) }
        if (f != "") {
          formed = 1
          gsub(/\t/, " ", r)
          print "A\t" cur "\t" NR "\t" f "\t" rtrim(r)
          next
        }
      }

      if (!index(line, tok)) next

      if (!in_sec) { print "S\t" NR "\toutside"; next }

      # Exact marker: **Outcome:** <ws> TOKEN, then nothing or <sep> question.
      is_marker = 0; q = ""
      if (index(line, "**Outcome:**") == 1) {
        r = ltrim(substr(line, 13))
        if (index(r, tok) == 1) {
          r = substr(r, length(tok) + 1)
          if (r ~ /^[ \t]*$/) { is_marker = 1 }
          else {
            r = ltrim(r)
            n = split("\342\200\224 \342\200\223 -- - :", seps, " ")
            for (i = 1; i <= n; i++) {
              if (index(r, seps[i]) == 1) {
                is_marker = 1; q = substr(r, length(seps[i]) + 1); break
              }
            }
          }
        }
      }

      if (is_marker) {
        if (sub_state == "ok" && !taken) {
          taken = 1
          gsub(/[|`\r]/, "", q)
          gsub(/[ \t]+/, " ", q)
          q = rtrim(ltrim(q))
          print "T\t" cur "\t" NR "\t" q
        } else if (sub_state == "ok" || sub_state == "dup") {
          print "S\t" NR "\tduplicate"
        } else {
          print "S\t" NR "\theading"
        }
        next
      }

      # Not exact: decorated (blockquote, list item, code span) or the
      # **Outcome**: spelling is a variant; anything else is prose.
      d = line
      while (1) {
        o = d
        sub(/^[ \t]+/, "", d)
        sub(/^>/, "", d)
        sub(/^[-*+][ \t]+/, "", d)
        sub(/^[0-9]+[.)][ \t]+/, "", d)
        sub(/^`+/, "", d)
        if (d == o) break
      }
      if (variant_head(d)) print "S\t" NR "\tvariant\t" (sub_state == "ok" ? cur : "")
      else print "S\t" NR "\tprose"
    }
  ' <"$1"
}

planner_specify_decisions_scan() {
  local init="$1" p rc=0 raw kind oid lno q h
  p=$(_planner_specify_proposal "$init") || rc=$?
  [ "$rc" -eq 2 ] && return 0
  [ "$rc" -eq 0 ] || return 1
  raw=$(_planner_specify_awk "$p") || return 1
  while IFS=$'\t' read -r kind oid lno q; do
    [ "$kind" = "T" ] || continue
    [ -n "$q" ] || q="(no question was written — state the business outcome for ${oid})"
    h=$(printf '%s\n%s' "$oid" "$q" | _planner_specify_sha256 | cut -c1-8)
    printf '%s\t%s\t%s\t%s\n' "$oid" "$h" "$lno" "$q"
  done <<<"$raw"
  return 0
}

# planner_specify_decisions_all <INIT> — every decision of `## Business
# Outcomes` in any of its three forms, one per outcome, in file order:
#   O<n>\t<form>\t<line_no>\t<text>\t<title>
# form `marker` (text: the question exactly as the scan prints it, empty when
# none was written), `answered` (text: the Outcome line after `**Outcome:**`,
# `Human decision (verbatim, round N, role): "…"`) or `deferred` (text: the
# question after `Deferred decision:`). title is the `### O<n>` heading text
# after the id, possibly empty. Same awk pass as the scan, so the two never
# disagree on which line is outcome O<n>; a marker in a subsection wins over
# an answered or deferred line there (the gate still sees it as open).
# Read with `cut`/`awk -F'\t'` (text and title may be empty).
# rc 0 (also: no proposal), 1 cannot read.
planner_specify_decisions_all() {
  local init="$1" p rc=0 raw
  p=$(_planner_specify_proposal "$init") || rc=$?
  [ "$rc" -eq 2 ] && return 0
  [ "$rc" -eq 0 ] || return 1
  raw=$(_planner_specify_awk "$p") || return 1
  # Records arrive in line order (H before its subsection's T/A), so one pass
  # keeps file order: a T replaces an A already printed for the same outcome.
  # shellcheck disable=SC2016  # awk program, not shell
  printf '%s\n' "$raw" | LC_ALL=C awk -F'\t' '
    $1 == "H" { title[$2] = $3; next }
    $1 == "T" { if (!($2 in pos)) pos[$2] = ++n; rec[pos[$2]] = $2 "\tmarker\t" $3 "\t" $4 "\t" title[$2]; next }
    $1 == "A" { if (!($2 in pos)) { pos[$2] = ++n; rec[n] = $2 "\t" $4 "\t" $3 "\t" $5 "\t" title[$2] }; next }
    END { for (i = 1; i <= n; i++) print rec[i] }'
  return 0
}

planner_specify_decisions_open() {
  planner_specify_decisions_scan "$@"
}

planner_specify_decisions_stray() {
  local init="$1" p rc=0 raw valid="" invalid=""
  p=$(_planner_specify_proposal "$init") || rc=$?
  [ "$rc" -eq 2 ] && return 0
  [ "$rc" -eq 0 ] || return 1
  raw=$(_planner_specify_awk "$p") || return 1
  # A contract initiative's `## Parameters` table (planner-specify-parameters):
  # a valid row's marker is a parameter question the scan takes there, so it
  # is not listed; an invalid row's marker is never asked, reason `param`. A
  # legacy initiative's table is not looked at, so its lines stay `outside`.
  if declare -f planner_params_contract_initiative >/dev/null 2>&1 &&
    planner_params_contract_initiative "$init"; then
    valid=$(planner_params_rows "$init" | cut -f1 | tr '\n' ' ') || valid=""
    invalid=$(planner_params_invalid "$init" | cut -f1 | tr '\n' ' ') || invalid=""
  fi
  # shellcheck disable=SC2016  # awk program, not shell
  printf '%s\n' "$raw" | _PSD_VALID=" ${valid}" _PSD_INVALID=" ${invalid}" awk -F'\t' '
    $1 != "S" { next }
    index(ENVIRON["_PSD_VALID"], " " $2 " ") { next }
    index(ENVIRON["_PSD_INVALID"], " " $2 " ") { print $2 "\tparam"; next }
    { print $2 "\t" $3 }'
  return 0
}

# planner_specify_decisions_unasked <INIT> — the outcomes the agent marked as
# needing a person in a form the scan refuses, with no marker it takes in the
# same subsection: `O<n>\t<line_no>`, file order. The same awk pass as the
# scan. No text of the line is printed: it is never asked as a question.
planner_specify_decisions_unasked() {
  local init="$1" p rc=0 raw
  p=$(_planner_specify_proposal "$init") || rc=$?
  [ "$rc" -eq 2 ] && return 0
  [ "$rc" -eq 0 ] || return 1
  raw=$(_planner_specify_awk "$p") || return 1
  # shellcheck disable=SC2016  # awk program, not shell
  printf '%s\n' "$raw" | LC_ALL=C awk -F'\t' '
    $1 == "T" { taken[$2] = 1; next }
    $1 == "S" && $3 == "variant" && $4 != "" { n++; oid[n] = $4; ln[n] = $2 }
    END { for (i = 1; i <= n; i++) if (!(oid[i] in taken)) print oid[i] "\t" ln[i] }'
  return 0
}

# _planner_specify_tripwire <INIT> <proposal> — write the warn line once per
# proposal sha8. Never fails the gate.
_planner_specify_tripwire() {
  local init="$1" p="$2" st sha8 log n list
  st=$(planner_specify_decisions_stray "$init") || return 0
  [ -n "$st" ] || return 0
  sha8=$(_planner_specify_sha256 <"$p" | cut -c1-8)
  log=$(planner_state_log "$init") || return 0
  if [ -f "$log" ] && grep -q "^[^|]*|META|specify-gate|warn|.*\[proposal ${sha8}\]\$" "$log" 2>/dev/null; then
    return 0
  fi
  n=$(printf '%s\n' "$st" | grep -c .)
  list=$(printf '%s\n' "$st" | awk -F'\t' '{ printf "%sL%s %s", (NR > 1 ? ", " : ""), $1, $2 }')
  planner_state_write "$init" META specify-gate warn \
    "${n} ${PLANNER_SPECIFY_MARKER} line(s) not asked: ${list} [proposal ${sha8}]" || true
  return 0
}

# _planner_open_gap_tripwire <INIT> <proposal> <open params> — the
# planner-open-gap-overlap warn lines (design D4/D11), only under the
# `open-gap-overlap-v1` marker: `META|open-gap|warn|<CODE> <detail> [proposal
# <sha8>]` with CODE `OPEN_GAP_SKIPPED unresolved`, `INTENT_UNVERIFIED
# <reason>` or `OPEN_GAP_CAP <n> not asked: <key>,…` (held-back rows that are
# not open for another reason). Each code is written at most once per proposal
# sha8, by its own grep — independent of the specify-gate tripwire, which
# returns early when there is no stray marker. Never fails the gate.
_planner_open_gap_tripwire() {
  local init="$1" p="$2" params="$3" plan head vrc reason sha8 log held open_keys k list="" n=0 code detail
  declare -f planner_params_gap_contract_initiative >/dev/null 2>&1 || return 0
  planner_params_gap_contract_initiative "$init" || return 0
  plan=$(_planner_params_gap_plan "$init") || return 0
  [ -n "$plan" ] || return 0
  head="${plan%%$'\n'*}"
  vrc=$(cut -f2 <<<"$head")
  reason=$(cut -f3 <<<"$head")
  held=$(_planner_params_gap_held "$plan")
  open_keys=$(cut -f1 <<<"$params")
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    # A held row the scan lists anyway (its anchor fails) is asked, not held.
    if [ -n "$params" ] && grep -qxF -- "$k" <<<"$open_keys"; then
      continue
    fi
    list="${list}${list:+,}${k}"
    n=$((n + 1))
  done <<<"$held"
  sha8=$(_planner_specify_sha256 <"$p" | cut -c1-8)
  log=$(planner_state_log "$init") || return 0
  for code in OPEN_GAP_SKIPPED INTENT_UNVERIFIED OPEN_GAP_CAP; do
    detail=""
    case "$code" in
    OPEN_GAP_SKIPPED) [ "$vrc" = 1 ] && [ "$reason" = unresolved ] && detail="unresolved" ;;
    INTENT_UNVERIFIED) [ "$vrc" = 1 ] && [ "$reason" != unresolved ] && detail="${reason:-unknown}" ;;
    OPEN_GAP_CAP) [ "$n" -gt 0 ] && detail="${n} not asked: ${list}" ;;
    esac
    [ -n "$detail" ] || continue
    if [ -f "$log" ] && grep -q "^[^|]*|META|open-gap|warn|${code} .*\[proposal ${sha8}\]\$" "$log" 2>/dev/null; then
      continue
    fi
    planner_state_write "$init" META open-gap warn "${code} ${detail} [proposal ${sha8}]" || true
  done
  return 0
}

planner_specify_gate() {
  local init="$1" p rc=0 open params unasked
  p=$(_planner_specify_proposal "$init") || rc=$?
  [ "$rc" -eq 2 ] && return 0
  [ "$rc" -eq 0 ] || return 1
  open=$(planner_specify_decisions_scan "$init") || return 1
  unasked=$(planner_specify_decisions_unasked "$init") || return 1
  params=$(_planner_specify_params_open "$init") || return 1
  _planner_specify_tripwire "$init" "$p"
  _planner_open_gap_tripwire "$init" "$p" "$params"
  [ -n "$open" ] && return 3
  [ -n "$unasked" ] && return 3
  [ -n "$params" ] && return 3
  return 0
}

# _planner_specify_params_open <INIT> — the open parameter rows
# (planner_params_scan); nothing for a legacy initiative or when the
# parameter lib is not installed alongside this one.
_planner_specify_params_open() {
  declare -f planner_params_scan >/dev/null 2>&1 || return 0
  planner_params_scan "$1"
}

# _planner_open_gap_report_facts <INIT> <open params> — sets the caller's
# `gap_asked` (open rows the Open Gaps rule asked) and `gap_held` (held-back
# keys not open for another reason, one per line). Read-only.
_planner_open_gap_report_facts() {
  local plan k open_keys
  plan=$(_planner_params_gap_plan "$1") || return 0
  [ -n "$plan" ] || return 0
  open_keys=$(cut -f1 <<<"$2")
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    grep -qxF -- "$k" <<<"$open_keys" && gap_asked=$((gap_asked + 1))
  done <<<"$(LC_ALL=C awk -F'\t' '$1 == "A" { print $2 }' <<<"$plan")"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    grep -qxF -- "$k" <<<"$open_keys" && continue
    gap_held="${gap_held}${gap_held:+$'\n'}${k}"
  done <<<"$(_planner_params_gap_held "$plan")"
  return 0
}

planner_specify_halt_report() {
  local init="$1" state_dir="$2" pos="${3:-Review}" open params n m oid h lno q gap_asked gap_held
  local unasked k=0
  open=$(planner_specify_decisions_scan "$init") || return 1
  unasked=$(planner_specify_decisions_unasked "$init") || return 1
  params=$(_planner_specify_params_open "$init") || return 1
  n=0
  m=0
  [ -n "$open" ] && n=$(printf '%s\n' "$open" | grep -c .)
  [ -n "$params" ] && m=$(printf '%s\n' "$params" | grep -c .)
  [ -n "$unasked" ] && k=$(printf '%s\n' "$unasked" | grep -c .)
  # planner-open-gap-overlap (design D7), only under its marker: whether an
  # open row was asked by the Open Gaps rule, and the held-back rows.
  gap_asked=0
  gap_held=""
  if declare -f planner_params_gap_contract_initiative >/dev/null 2>&1 &&
    planner_params_gap_contract_initiative "$init"; then
    _planner_open_gap_report_facts "$init" "$params"
  fi
  if [ "$pos" = "Crosscheck" ]; then
    echo "Consensus left $((n + m + k)) decision(s) open — this is a second stop, after Consensus and before Crosscheck."
  elif [ $((n + m)) -eq 0 ] && [ "$k" -gt 0 ]; then
    echo "Specify marked ${k} business outcome(s) as needing a person's decision, in a form the planner cannot ask."
  elif [ "$m" -gt 0 ] && [ "$gap_asked" -gt 0 ]; then
    echo "Specify is waiting on ${n} business decision(s) and ${m} parameter value(s) — the plan could not source them, or sourced them only from its own notes where the sealed intent left them open."
  elif [ "$m" -gt 0 ]; then
    echo "Specify is waiting on ${n} business decision(s) and ${m} parameter value(s) — the plan could not source them."
  else
    echo "Specify is waiting on ${n} business decision(s) — the proposal could not source them."
  fi
  echo ""
  if [ -n "$open" ]; then
    while IFS=$'\t' read -r oid h lno q; do
      printf '  %s  %s\n' "$oid" "$q"
    done <<<"$open"
  fi
  # The suggestion column may be empty, so not `IFS=$'\t' read` (tab is IFS
  # whitespace and would collapse it): key is field 1, question field 6.
  if [ -n "$params" ]; then
    printf '%s\n' "$params" | awk -F'\t' '{ printf "  %s  %s\n", $1, $6 }'
  fi
  # A decorated marker under an outcome with no marker the scan takes: the
  # line is named, never quoted, and the exact form is given.
  if [ "$k" -gt 0 ]; then
    if [ $((n + m)) -gt 0 ]; then
      echo ""
      echo "${k} more outcome(s) are marked ${PLANNER_SPECIFY_MARKER} in a form the planner cannot ask:"
    fi
    while IFS=$'\t' read -r oid lno; do
      printf '  %s  proposal.md line %s\n' "$oid" "$lno"
    done <<<"$unasked"
    echo "Write each as one line that starts exactly with: **Outcome:** ${PLANNER_SPECIFY_MARKER} — <question>"
    echo "(nothing before it: no list mark, quote mark or code span), or replace it with the decided outcome."
  fi
  if [ -n "$gap_held" ]; then
    echo ""
    echo "$(grep -c . <<<"$gap_held") more parameter row(s) overlap an Open Gap and were not asked: $(paste -sd, - <<<"$gap_held" | sed 's/,/, /g')"
  fi
  echo ""
  echo "Answer:     bash lib/planner-stop-describe.sh ${init}, then /ticket-planner resume ${init} --answers <file>"
  echo "            (or edit the Outcome line in proposal.md by hand, then /ticket-planner resume ${init})"
  echo "Proposal:   ${state_dir}/artifacts/proposal.md"
  return 0
}

# _planner_specify_neutralise <text> — one line with fences, HTML comments and
# the marker token made inert. Pure parameter expansion: nothing is evaluated.
_planner_specify_neutralise() {
  local v="$1" prev pre rest
  v="${v//$'\r'/ }"
  v="${v//$'\n'/ }"
  # Paired comments first, shortest match each time.
  while [[ "$v" == *'<!--'*'-->'* ]]; do
    pre="${v%%<!--*}"
    rest="${v#*<!--}"
    [[ "$rest" == *'-->'* ]] || break
    v="${pre}${rest#*-->}"
  done
  # Then any unpaired opener or closer and fence runs, until nothing changes
  # (a removal can join two halves into a new one).
  prev=""
  while [ "$v" != "$prev" ]; do
    prev="$v"
    v="${v//<!--/}"
    v="${v//-->/}"
    v="${v//~~~/}"
    v="${v//\`\`\`/}"
  done
  # Last, so no earlier removal can rebuild the token.
  v="${v//${PLANNER_SPECIFY_MARKER}/NEEDS-HUMAN-DECISION}"
  # Collapse whitespace runs and trim.
  v=$(printf '%s' "$v" | tr -s ' \t' '  ')
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

planner_specify_render_answer() {
  local value="$1" round="$2" role="$3" v
  [[ "$round" =~ ^[1-9][0-9]*$ ]] || {
    echo "planner_specify_render_answer: bad round '${round}'" >&2
    return 1
  }
  case "$role" in
  client | operator) ;;
  *)
    echo "planner_specify_render_answer: bad role '${role}'" >&2
    return 1
    ;;
  esac
  v=$(_planner_specify_neutralise "$value")
  v="${v//\"/\'}"
  printf '**Outcome:** Human decision (verbatim, round %s, %s): "%s"\n' "$round" "$role" "$v"
}

planner_specify_render_defer() {
  local q
  q=$(_planner_specify_neutralise "$1")
  printf '**Outcome:** Deferred decision: %s\n' "$q"
}

planner_specify_substitute() {
  local proposal="$1" out="$2" lno="$3" rendered="$4" target
  if [ "$#" -ne 4 ] || [ ! -f "$proposal" ] || [ ! -r "$proposal" ] || [ -z "$out" ]; then
    echo "planner_specify_substitute: usage <proposal> <out> <line_no> <rendered>" >&2
    return 1
  fi
  [[ "$lno" =~ ^[1-9][0-9]*$ ]] || {
    echo "planner_specify_substitute: bad line number '${lno}'" >&2
    return 2
  }
  target=$(sed -n "${lno}p" "$proposal" | tr -d '\r')
  case "$target" in
  "**Outcome:**"*"${PLANNER_SPECIFY_MARKER}"*) ;;
  *)
    echo "planner_specify_substitute: line ${lno} is not a ${PLANNER_SPECIFY_MARKER} marker" >&2
    return 2
    ;;
  esac
  # shellcheck disable=SC2016  # awk program, not shell
  _PSD_LNO="$lno" _PSD_RENDERED="$rendered" awk '
    NR == ENVIRON["_PSD_LNO"] + 0 { print ENVIRON["_PSD_RENDERED"]; next }
    { print }
  ' "$proposal" >"$out" || return 1
  return 0
}

# The parameter registry (planner-specify-parameters). Sourced last: it sources
# this file back when loaded first, and needs these functions defined.
if ! declare -f planner_params_scan >/dev/null 2>&1 && [ -z "${_PLANNER_SPECIFY_PARAMS_DIR:-}" ] &&
  [ -f "${_PLANNER_SPECIFY_DECISIONS_DIR}/planner-specify-params.sh" ]; then
  source "${_PLANNER_SPECIFY_DECISIONS_DIR}/planner-specify-params.sh"
fi
