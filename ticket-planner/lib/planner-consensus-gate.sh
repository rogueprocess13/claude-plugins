#!/usr/bin/env bash
# planner-consensus-gate.sh — Consensus `Readiness: blocked` halts the run
# before Crosscheck (DET-PL-11).
#
# The Consensus prompt tells the agent: "If a blocker finding cannot be
# resolved, mark readiness as `blocked` ... Do not force through a broken
# plan." Nothing read that field, so a Consensus run that wrote `blocked` and
# then `Consensus|resolve|done` went straight on to Crosscheck and, with
# --create, into Linear. This file is the bash that reads it.
#
# Functions:
#   planner_consensus_readiness <INIT>   prints the normalized value
#                                        (ready-for-spec | needs-further-discovery |
#                                        blocked); rc 0 found, 1 field absent or
#                                        not one of the three, 2 no consensus.md
#   planner_consensus_gate <INIT>        rc 3 readiness is `blocked` (halt),
#                                        rc 0 anything else (proceed — see below).
#                                        Holds no state and writes nothing.
#   planner_consensus_halt_report <INIT> <STATE_DIR>
#                                        the halt prose (stdout), quoting the
#                                        Readiness section's own explanation
#
# Product decision: only an explicit `blocked` halts. `needs-further-discovery`
# and a missing/unparseable field proceed exactly as before this gate existed,
# so no initiative planned under an older prompt changes behaviour. The gate
# releases when a person edits consensus.md's Readiness (after fixing the
# plan) or re-runs Consensus; it is re-evaluated on every dispatch at
# Crosscheck, so it needs no state of its own.
#
# Parse rules: fenced lines (``` / ~~~) are ignored. Every line of these
# forms is a candidate, and the first candidate whose value is one of the
# three words wins; a candidate with any other value does not end the scan:
#   - a label line: optional list marker / blockquote, then `Readiness`
#     (optionally bold), then `:`, a dash or other punctuation — the value is the rest of the line
#     (`**Readiness:** blocked`, `- **Readiness** — blocked — needs X`);
#   - a `#`..`####` heading `Readiness` — the value is the rest of the heading
#     line (`## Readiness: blocked`) or, when the heading holds none, the
#     first non-blank line before the next heading.
# The value is lowercased, stripped of `*`, `_` and backticks, and its leading
# words matched against the closed set, with spaces or hyphens between words.
#
# Written without regex intervals, so mawk runs it. Sourceable library; no
# set -euo pipefail at file scope (repo convention for this directory).

_PLANNER_CONSENSUS_GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_initiative_dir >/dev/null 2>&1 ||
  source "${_PLANNER_CONSENSUS_GATE_DIR}/planner-state.sh"

# _planner_consensus_readiness_raw <file> — every candidate value text, one
# per line, in file order.
_planner_consensus_readiness_raw() {
  LC_ALL=C awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    { sub(/\r$/, "") }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    want_next {
      if ($0 ~ /^[ \t]*$/) next
      want_next = 0
      # A heading ends the wait; any other line is the value, and may be a
      # label line too (read below).
      if ($0 !~ /^#/) print trim($0)
    }
    {
      low = tolower($0)
      if (low ~ /^#+[ \t]*\**readiness\**[ \t]*:?[ \t]*$/) { want_next = 1; next }
      # label form: [#.. ] [>|-|*|+ ] [**]Readiness[**] then : or a dash
      tmp = low
      head = sub(/^#+[ \t]*/, "", tmp)
      sub(/^[ \t>]*/, "", tmp)
      sub(/^[-*+][ \t]+/, "", tmp)
      gsub(/\*/, "", tmp)
      if (tmp ~ /^readiness[ \t]*[^a-z0-9 \t]/) {
        sub(/^readiness[ \t]*/, "", tmp)
        sub(/^[^a-z0-9`]+/, "", tmp)
        tmp = trim(tmp)
        if (tmp != "") print tmp
        else if (head) want_next = 1
      }
    }
  ' "$1"
}

# _planner_consensus_readiness_norm <raw> — prints the value of the closed set
# the text starts with; rc 1 when it starts with none.
_planner_consensus_readiness_norm() {
  local norm
  # Lowercase, drop markdown, and turn hyphens/punctuation into single spaces,
  # so "Ready-for-spec", "`blocked`." and "needs further discovery" all match.
  norm=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '*_`' |
    tr -s ' \t.,;:()-' ' ' | sed 's/^ //')
  case "$norm" in
  blocked | "blocked "*)
    echo "blocked"
    ;;
  "ready for spec" | "ready for spec "*)
    echo "ready-for-spec"
    ;;
  "needs further discovery" | "needs further discovery "*)
    echo "needs-further-discovery"
    ;;
  *)
    return 1
    ;;
  esac
}

# _planner_consensus_readiness_pick <file> — "<value>\t<raw>" of the first
# candidate with a known value; rc 1 when no candidate has one.
_planner_consensus_readiness_pick() {
  local raw value
  while IFS= read -r raw; do
    if value=$(_planner_consensus_readiness_norm "$raw"); then
      printf '%s\t%s\n' "$value" "$raw"
      return 0
    fi
  done < <(_planner_consensus_readiness_raw "$1")
  return 1
}

planner_consensus_readiness() {
  local init="$1" dir file picked
  dir=$(planner_initiative_dir "$init") || return 2
  file="${dir}/artifacts/consensus.md"
  [ -r "$file" ] || return 2
  picked=$(_planner_consensus_readiness_pick "$file") || return 1
  printf '%s\n' "${picked%%$'\t'*}"
}

planner_consensus_gate() {
  local value
  value=$(planner_consensus_readiness "$1") || return 0
  [ "$value" = "blocked" ] && return 3
  return 0
}

# planner_consensus_halt_report <INIT> <STATE_DIR>
planner_consensus_halt_report() {
  local init="$1" state_dir="$2" file explanation
  file="${state_dir}/artifacts/consensus.md"
  explanation=$(_planner_consensus_readiness_pick "$file" 2>/dev/null) || explanation=""
  explanation="${explanation#*$'\t'}"
  echo "Consensus marked this plan Readiness: blocked — the run stops before Crosscheck."
  echo ""
  echo "Consensus could not resolve a blocking review finding. Its own explanation:"
  echo "  ${explanation:-(see consensus.md ## Readiness)}"
  echo ""
  echo "Fix the plan (proposal.md / specs), then change consensus.md's Readiness to"
  echo "ready-for-spec, or re-run Consensus. Nothing was created in Linear."
  echo ""
  echo "Artifacts:  ${state_dir}/artifacts/"
  echo "Consensus:  ${file}"
  echo "Resume:     /ticket-planner resume ${init}"
}

# ── Open Questions typed by bash (planner-consensus-questions-stop D1/D2) ──────
#
# Under the consensus-questions-v1 marker, every top-level list item under
# consensus.md `## Open Questions` becomes one typed line
#   - OPEN_QUESTION: <text> — Answer: PENDING
# so bash can tell an owner question from free text. The router writes the
# marker at the first Consensus dispatch when PLANNER_CONSENSUS_QUESTION_STOP
# is true (_planner_dispatch_contract_mark), runs the sync after Consensus
# and before Crosscheck (_planner_dispatch_consensus_facts), and stops before
# Crosscheck through planner_consensus_questions_gate (below). Intake writes
# answers through planner_consensus_questions_answer_set (end of file).
#
#   planner_consensus_questions_contract_initiative <INIT>
#                                rc 0 when the state log holds the marker
#   planner_consensus_questions_contract_mark <INIT>
#                                writes the marker once (idempotent)
#   planner_consensus_questions_sync <INIT>
#                                types the section in place. The marker gate
#                                lives here, not in the caller: an unmarked
#                                initiative returns 0 and its file is never
#                                opened for writing. rc 1 when REPOS_ROOT /
#                                the initiative cannot be resolved or the
#                                file cannot be written.
#   planner_consensus_questions_lines <file>
#                                one line per OPEN_QUESTION, in file order:
#                                <n>\t<hash8>\t<state>\t<default>\t<text>
#                                rc 2 when the file is missing. Reads any
#                                file; it does not look at the marker.
#
# Typing rules (D2). The section runs from a `## Open Questions` heading to
# the next `#` or `##` heading; fenced lines are ignored. A top-level item is
# a `-`, `*`, `+`, `1.` or `1)` marker at indent 0-3 (spaces) that is not
# nested in the open item (indent below its content column). Following lines
# that are indented (sub-bullets included) are its continuation: plain text
# is joined with a space, a sub-bullet with "; " and its marker dropped. A
# blank line, a heading, a fence or an unindented line ends the item. An item
# is left untouched when it already starts `OPEN_QUESTION:` (only a ` - Answer:`
# delimiter is rewritten to ` — Answer:`), when any of its lines holds
# `CITED_ARTIFACT:` or `TESTDATA_CONFIRM:`, or when it only says there is
# nothing to ask (after dropping markdown and punctuation: `none`, `n/a`,
# `no [open|operator] question[s]`, or a start `none for the operator`).
# Prose lines that are not list items are never touched.
#
# Line state (D2/D4): `pending` (answer PENDING, blank, missing, or failing
# the answer rules: `keep` with no plan default, over 500 characters, or
# holding `|`, CR, `Answer:`, `Applied:`, `CITED_ARTIFACT:`,
# `TESTDATA_CONFIRM:`), `kept`, `changed` (owner text, no Applied mark) or
# `applied` (owner text followed by ` — Applied:`). A trailing
# `(round N, <role>)` is dropped before the answer is judged. hash8 is the
# first 8 hex of sha256 over the text before `Plan default:`, whitespace
# collapsed and trimmed, so rewording the default never makes an answer stale.

PLANNER_CONSENSUS_QUESTIONS_CONTRACT="consensus-questions-v1"
PLANNER_CONSENSUS_QUESTIONS_ANSWER_MAX=500

planner_consensus_questions_contract_initiative() {
  local log
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  [ -f "$log" ] || return 1
  grep -q "^[^|]*|META|contract|start|${PLANNER_CONSENSUS_QUESTIONS_CONTRACT}\$" "$log" 2>/dev/null
}

planner_consensus_questions_contract_mark() {
  local init="$1"
  planner_consensus_questions_contract_initiative "$init" && return 0
  planner_state_write "$init" META contract start "$PLANNER_CONSENSUS_QUESTIONS_CONTRACT"
}

# The section scanner every reader shares. mode=type writes the typed file to
# `out` and prints the number of rewritten items; mode=read prints the
# content (after the list marker, CR dropped) of each OPEN_QUESTION item;
# mode=filtered prints each item dropped as "nothing to ask" (the offline
# count, D8.1); mode=loc prints "<first>\t<last>" physical line numbers of
# each OPEN_QUESTION item, in the order mode=read prints them.
# Usage: _planner_cq_awk <type|read|filtered|loc> <file> [<out>]
_planner_cq_awk() {
  LC_ALL=C awk -v mode="$1" -v out="${3:-}" '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    # Width of a list marker plus its following blanks at the start of t, else 0.
    function marker(t) {
      if (match(t, /^[-*+][ \t]+/)) return RLENGTH
      if (match(t, /^[0-9]+[.)][ \t]+/)) return RLENGTH
      return 0
    }
    function nothing(t,   s) {
      s = tolower(t)
      gsub(/[*_`]/, "", s)
      gsub(/[^a-z0-9\/ ]/, " ", s)
      gsub(/ +/, " ", s)
      s = trim(s)
      return s == "none" || s == "n/a" || s ~ /^no (open |operator )?questions?$/ || s ~ /^none for the operator/
    }
    function flush(   j, c, p, q) {
      if (!open) return
      open = 0
      if (iall ~ /CITED_ARTIFACT:/ || iall ~ /TESTDATA_CONFIRM:/) return
      if (itext ~ /^OPEN_QUESTION:/) {
        if (mode == "read") { print itext; return }
        if (mode == "loc") { print is "\t" ie; return }
        c = outl[is]
        if (index(c, " — Answer:") == 0 && (p = index(c, " - Answer:")) > 0) {
          outl[is] = substr(c, 1, p - 1) " — Answer:" substr(c, p + 10)
          changed++
        }
        return
      }
      if (nothing(itext)) { if (mode == "filtered") print itext; return }
      if (mode != "type") return
      q = itext
      gsub(/\|/, "", q); gsub(/\r/, "", q); gsub(/Answer:/, "", q)
      gsub(/[ \t]+/, " ", q)
      q = trim(q)
      if (q == "") return
      outl[is] = "- OPEN_QUESTION: " q " — Answer: PENDING" icr
      for (j = is + 1; j <= ie; j++) drop[j] = 1
      changed++
    }
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        outl[i] = line[i]
        raw = line[i]; cr = ""
        if (raw ~ /\r$/) { cr = "\r"; raw = substr(raw, 1, length(raw) - 1) }
        if (raw ~ /^[ \t]*(```|~~~)/) { flush(); fence = !fence; continue }
        if (fence) continue
        if (raw ~ /^##?[ \t]/ || raw ~ /^##?$/) {
          flush()
          h = raw; sub(/^#+/, "", h)
          insec = (raw ~ /^##[ \t]/ && tolower(trim(h)) == "open questions")
          continue
        }
        if (!insec) continue
        if (raw ~ /^[ \t]*$/) { flush(); continue }
        match(raw, /^[ \t]*/); lead = RLENGTH
        t = substr(raw, lead + 1)
        mk = marker(t)
        hastab = (index(substr(raw, 1, lead), "\t") > 0)
        if (mk > 0 && !hastab && lead <= 3 && (!open || lead < ccol)) {
          flush()
          open = 1; is = i; ie = i; icr = cr; ccol = lead + mk
          itext = trim(substr(t, mk + 1)); iall = raw
          continue
        }
        if (open && lead > 0) {
          ie = i; iall = iall "\n" raw
          if (mk > 0) itext = itext "; " trim(substr(t, mk + 1))
          else itext = itext " " trim(t)
          continue
        }
        flush()
      }
      flush()
      if (mode != "type") exit
      for (i = 1; i <= NR; i++) if (!(i in drop)) print outl[i] > out
      close(out)
      print changed + 0
    }
  ' "$2"
}

# planner_consensus_questions_sync <INIT> — see the block comment above.
planner_consensus_questions_sync() {
  local init="$1" dir file tmp n
  [ -n "${REPOS_ROOT:-}" ] || {
    echo "ERROR: REPOS_ROOT is not set — refusing to guess (#459)" >&2
    return 1
  }
  dir=$(planner_initiative_dir "$init") || return 1
  planner_consensus_questions_contract_initiative "$init" || return 0
  file="${dir}/artifacts/consensus.md"
  [ -f "$file" ] || return 0
  tmp="${file}.tmp.$$"
  # cp -p keeps the mode; u+w so a read-only consensus.md (a copied
  # rehearsal artifact) can still be typed through the tmp file.
  if ! cp -p "$file" "$tmp" || ! chmod u+w "$tmp" ||
    ! n=$(_planner_cq_awk type "$file" "$tmp"); then
    rm -f "$tmp"
    echo "planner_consensus_questions_sync: could not write ${file}" >&2
    return 1
  fi
  if [ "${n:-0}" = 0 ]; then
    rm -f "$tmp"
    return 0
  fi
  mv -f "$tmp" "$file" || {
    rm -f "$tmp"
    echo "planner_consensus_questions_sync: could not write ${file}" >&2
    return 1
  }
}

_planner_cq_sha8() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-8
  else
    printf '%s' "$1" | shasum -a 256 | cut -c1-8
  fi
}

# _planner_cq_squash <s> — whitespace runs collapsed to one space, trimmed.
_planner_cq_squash() {
  local s="$1"
  s="${s//$'\t'/ }"
  while [[ "$s" == *"  "* ]]; do s="${s//  / }"; done
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# _planner_cq_answer_state <answer|-> <applied 0|1> <default> — prints the D2
# state. "-" is a missing answer (no delimiter on the line).
_planner_cq_answer_state() {
  local ans="$1" applied="$2" def="$3" v lv bare
  if [ "$ans" = "-" ] || [ -z "$ans" ] || [ "${ans^^}" = PENDING ]; then
    echo pending
    return 0
  fi
  v="$ans"
  if [[ "$v" =~ ^(.*[^[:space:]])[[:space:]]*\(round\ [0-9]+,\ [^\)]*\)$ ]]; then
    v="${BASH_REMATCH[1]}"
  fi
  lv="${v,,}"
  lv="${lv%.}"
  lv=$(_planner_cq_squash "$lv")
  if [ "$lv" = keep ]; then
    if [ -n "$def" ]; then echo kept; else echo pending; fi
    return 0
  fi
  case "$v" in
  *'|'* | *$'\r'* | *Answer:* | *Applied:* | *CITED_ARTIFACT:* | *TESTDATA_CONFIRM:*)
    echo pending
    return 0
    ;;
  esac
  # Characters, not bytes: drop UTF-8 continuation bytes before counting.
  bare="${v//[$'\x80'-$'\xbf']/}"
  if [ "${#bare}" -gt "$PLANNER_CONSENSUS_QUESTIONS_ANSWER_MAX" ]; then
    echo pending
    return 0
  fi
  if [ "$applied" = 1 ]; then echo applied; else echo changed; fi
}

# _planner_cq_cut <s> <delim1> <delim2> — prints the earliest-delimiter split
# as "<pos>" (byte offset of the delimiter, -1 when neither is present).
_planner_cq_cut() {
  local s="$1" a b pa=-1 pb=-1
  a="${s%%"$2"*}"
  b="${s%%"$3"*}"
  [ "$a" = "$s" ] || pa=${#a}
  [ "$b" = "$s" ] || pb=${#b}
  if [ "$pa" -lt 0 ]; then
    echo "$pb"
  elif [ "$pb" -lt 0 ] || [ "$pa" -le "$pb" ]; then
    echo "$pa"
  else
    echo "$pb"
  fi
}

# planner_consensus_questions_lines <file> — see the block comment above.
planner_consensus_questions_lines() {
  local file="$1" LC_ALL=C
  [ -f "$file" ] || return 2
  local content body q ans applied p rest low pre text def paren n=0 state hash
  while IFS= read -r content; do
    body="${content#OPEN_QUESTION:}"
    ans="-" applied=0
    p=$(_planner_cq_cut "$body" " — Answer:" " - Answer:")
    if [ "$p" -ge 0 ]; then
      q="${body:0:p}"
      rest="${body:p}"
      rest="${rest#" — Answer:"}"
      rest="${rest#" - Answer:"}"
      p=$(_planner_cq_cut "$rest" " — Applied:" " - Applied:")
      if [ "$p" -ge 0 ]; then
        applied=1
        rest="${rest:0:p}"
      fi
      ans=$(_planner_cq_squash "$rest")
    else
      q="$body"
    fi
    low="${q,,}"
    pre="${low%%plan default:*}"
    text="$q" def="" paren=0
    if [ "$pre" != "$low" ]; then
      text="${q:0:${#pre}}"
      def="${q:${#pre}+13}"
      # Markdown around the label: **Plan default:** / (Plan default: …)
      while [[ "$text" =~ [[:space:]\*\(]$ ]]; do
        [ "${text: -1}" = "(" ] && paren=1
        text="${text%?}"
      done
      def="${def#\*\*}"
      def=$(_planner_cq_squash "$def")
      if [ "$paren" = 1 ]; then def="${def%)}"; fi
      def=$(_planner_cq_squash "$def")
    fi
    text=$(_planner_cq_squash "$text")
    n=$((n + 1))
    state=$(_planner_cq_answer_state "$ans" "$applied" "$def")
    hash=$(_planner_cq_sha8 "$text")
    printf '%s\t%s\t%s\t%s\t%s\n' "$n" "$hash" "$state" "$def" "$text"
  done < <(_planner_cq_awk read "$file")
  return 0
}

# ── The stop before Crosscheck (planner-consensus-questions-stop D3) ──────────
#
#   planner_consensus_questions_gate <INIT> <STATE_DIR>
#                                rc 0 proceed, 3 a line is `pending`, 4 none
#                                is pending and a line is `changed`. Prints
#                                nothing and writes nothing. An unmarked
#                                initiative, or one with no consensus.md,
#                                proceeds without the file being read.
#   planner_consensus_questions_halt_report <INIT> <STATE_DIR>
#                                the pending-question report (stdout)
#   planner_consensus_questions_unapplied_report <INIT> <STATE_DIR>
#                                the changed-answer report (stdout)
#
# The router's `consensus` case runs the gate after the Readiness check, so a
# blocked plan is fixed before questions about it are asked.

planner_consensus_questions_gate() {
  local init="$1" state_dir="$2" lines
  planner_consensus_questions_contract_initiative "$init" || return 0
  [ -f "${state_dir}/artifacts/consensus.md" ] || return 0
  lines=$(planner_consensus_questions_lines "${state_dir}/artifacts/consensus.md") || return 0
  [ -n "$lines" ] || return 0
  if awk -F'\t' '$3 == "pending" { f = 1 } END { exit !f }' <<<"$lines"; then
    return 3
  fi
  if awk -F'\t' '$3 == "changed" { f = 1 } END { exit !f }' <<<"$lines"; then
    return 4
  fi
  return 0
}

# _planner_cq_rows <file> <state> — "<n>\t<default>\t<text>" per line in that
# state. awk, not `IFS=$'\t' read`: an empty default would collapse.
_planner_cq_rows() {
  planner_consensus_questions_lines "$1" 2>/dev/null |
    awk -F'\t' -v s="$2" '$3 == s { printf "%s\t%s\t%s\n", $1, $4, $5 }'
}

planner_consensus_questions_halt_report() {
  local init="$1" state_dir="$2" file rows count row n def text
  file="${state_dir}/artifacts/consensus.md"
  rows=$(_planner_cq_rows "$file" pending)
  count=$(grep -c . <<<"$rows" || true)
  echo "Consensus left ${count} question(s) for the owner open — the run stops before Crosscheck."
  echo ""
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    n="${row%%$'\t'*}"
    row="${row#*$'\t'}"
    def="${row%%$'\t'*}"
    text="${row#*$'\t'}"
    echo "Question ${n}: ${text}"
    if [ -n "$def" ]; then
      echo "  Plan default:  ${def}"
      echo "  Edit:          in ${file}, end its OPEN_QUESTION line with"
      echo "                 \"— Answer: keep\" (keeps the plan default) or \"— Answer: <your answer>\""
    else
      echo "  Plan default:  no plan default stated"
      echo "  Edit:          in ${file}, end its OPEN_QUESTION line with"
      echo "                 \"— Answer: <your answer>\""
    fi
    echo "  Or --answers:  binding consensus-answer:question:${n}"
    echo ""
  done <<<"$rows"
  echo "An answer is one line of at most ${PLANNER_CONSENSUS_QUESTIONS_ANSWER_MAX} characters, with no '|',"
  echo "'Answer:' or 'Applied:' in it. Nothing was created in Linear."
  echo ""
  echo "Answer:     bash lib/planner-stop-describe.sh ${init}, then /ticket-planner resume ${init} --answers <file>"
  echo "            (or edit the lines in consensus.md by hand, then /ticket-planner resume ${init})"
  echo "Consensus:  ${file}"
  return 0
}

planner_consensus_questions_unapplied_report() {
  local init="$1" state_dir="$2" file rows row n text
  file="${state_dir}/artifacts/consensus.md"
  rows=$(_planner_cq_rows "$file" changed)
  echo "An owner answer differs from the plan — the run stops before Crosscheck."
  echo ""
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    n="${row%%$'\t'*}"
    text="${row##*$'\t'}"
    echo "The owner's answer to question ${n} differs from the plan. Change proposal.md and the specs to"
    echo "follow it, then mark it applied: append \" — Applied: <what changed>\" to the line, or answer"
    echo "\"applied\" through --answers (binding consensus-answer:question:${n})."
    echo "  Question ${n}: ${text}"
    echo ""
  done <<<"$rows"
  echo "Nothing was created in Linear."
  echo ""
  echo "Answer:     bash lib/planner-stop-describe.sh ${init}, then /ticket-planner resume ${init} --answers <file>"
  echo "            (or append the Applied mark in consensus.md by hand, then /ticket-planner resume ${init})"
  echo "Consensus:  ${file}"
  echo "Proposal:   ${state_dir}/artifacts/proposal.md"
  echo "Specs:      ${state_dir}/artifacts/specs/"
  return 0
}

# ── Answers written by intake (planner-consensus-questions-stop D4) ───────────
#
#   planner_consensus_questions_item <file> <n>
#                                the nth OPEN_QUESTION item as the scanner
#                                reads it (after the list marker, CR dropped);
#                                rc 1 when there is no nth item
#   planner_consensus_questions_answer_set <file> <n> <hash8> <keep|text|applied> <value> <round> <role>
#                                rewrites the nth OPEN_QUESTION line in place
#                                (tmp + mv, CRLF kept): keep and text replace
#                                everything from the answer delimiter on with
#                                ` — Answer: keep (round N, <role>)` /
#                                ` — Answer: <value> (round N, <role>)`;
#                                applied appends ` — Applied: round N, <role>`.
#                                The line is re-read first: rc 4 when its hash
#                                is no longer <hash8> (or there is no nth
#                                line), rc 5 when its state does not take this
#                                answer (keep/text need `pending`, applied
#                                needs `changed`). The rewritten file is read
#                                back before the mv; rc 1 when the line would
#                                not read as kept/changed/applied with the same
#                                hash, or on any write failure. The value is
#                                trusted to be checked already (intake's D4
#                                rules); it reaches awk only through ENVIRON.

planner_consensus_questions_item() {
  [[ "$2" =~ ^[1-9][0-9]*$ ]] || return 1
  [ -f "$1" ] || return 1
  _planner_cq_awk read "$1" | awk -v n="$2" 'NR == n { print; f = 1 } END { exit !f }'
}

planner_consensus_questions_answer_set() {
  local file="$1" n="$2" want="$3" mode="$4" value="$5" round="$6" role="$7" LC_ALL=C
  local row hash state need expect loc first last raw cr p new tmp got
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || {
    echo "planner_consensus_questions_answer_set: '${n}' is not a question number" >&2
    return 1
  }
  [ -f "$file" ] || {
    echo "planner_consensus_questions_answer_set: ${file} not found" >&2
    return 1
  }
  case "$mode" in
  keep) need=pending expect=kept ;;
  text) need=pending expect=changed ;;
  applied) need=changed expect=applied ;;
  *)
    echo "planner_consensus_questions_answer_set: unknown mode '${mode}'" >&2
    return 1
    ;;
  esac
  row=$(planner_consensus_questions_lines "$file" | awk -F'\t' -v n="$n" '$1 == n { print; exit }')
  hash=$(cut -f2 <<<"$row")
  state=$(cut -f3 <<<"$row")
  if [ -z "$row" ] || [ "$hash" != "$want" ]; then
    echo "planner_consensus_questions_answer_set: question ${n} is not the one asked (hash ${hash:-none}, asked ${want})" >&2
    return 4
  fi
  if [ "$state" != "$need" ]; then
    echo "planner_consensus_questions_answer_set: question ${n} is ${state}" >&2
    return 5
  fi
  loc=$(_planner_cq_awk loc "$file" | sed -n "${n}p")
  first="${loc%%$'\t'*}"
  last="${loc#*$'\t'}"
  if [ -z "$loc" ] || [ "$first" != "$last" ]; then
    echo "planner_consensus_questions_answer_set: question ${n} spans more than one line — edit it by hand" >&2
    return 1
  fi
  raw=$(sed -n "${first}p" "$file")
  cr=""
  if [[ "$raw" == *$'\r' ]]; then
    cr=$'\r'
    raw="${raw%$'\r'}"
  fi
  raw="${raw%"${raw##*[![:space:]]}"}"
  case "$mode" in
  applied) new="${raw} — Applied: round ${round}, ${role}" ;;
  *)
    p=$(_planner_cq_cut "$raw" " — Answer:" " - Answer:")
    [ "$p" -lt 0 ] || raw="${raw:0:p}"
    if [ "$mode" = keep ]; then
      new="${raw} — Answer: keep (round ${round}, ${role})"
    else
      new="${raw} — Answer: ${value} (round ${round}, ${role})"
    fi
    ;;
  esac
  tmp="${file}.tmp.$$"
  if ! cp -p "$file" "$tmp" || ! chmod u+w "$tmp" ||
    ! _PCQ_NEW="${new}${cr}" awk -v at="$first" 'NR == at { print ENVIRON["_PCQ_NEW"]; next } { print }' \
      "$file" >"$tmp"; then
    rm -f "$tmp"
    echo "planner_consensus_questions_answer_set: could not write ${file}" >&2
    return 1
  fi
  got=$(planner_consensus_questions_lines "$tmp" | awk -F'\t' -v n="$n" '$1 == n { print $2 "\t" $3; exit }')
  if [ "$got" != "${want}"$'\t'"${expect}" ]; then
    rm -f "$tmp"
    echo "planner_consensus_questions_answer_set: rewritten question ${n} would read back as '${got/$'\t'/ }', not '${want} ${expect}'" >&2
    return 1
  fi
  mv -f "$tmp" "$file" || {
    rm -f "$tmp"
    echo "planner_consensus_questions_answer_set: could not write ${file}" >&2
    return 1
  }
}
