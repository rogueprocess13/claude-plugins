#!/usr/bin/env bash
# planner-specify-params.sh — the parameter registry in proposal.md
# (planner-specify-parameters).
#
# Specify declares every value the plan depends on, that someone could choose
# differently, once per initiative, as one pipe table under `## Parameters` in
# artifacts/proposal.md:
#
#   | Name | Key | Kind | Default | Value | Source |
#
# This file is the bash that reads it: which rows are valid, which sources
# verify, which rows are open (and so asked through the SPECIFY_DECISION
# round), the unit-literal tokenizer the anchors, intake and Crosscheck share,
# and the row rendering and substitution answer intake uses.
#
# Functions:
#   planner_params_contract_mark <INIT>        append META|contract|start|
#                                              specify-parameters-v1 once
#   planner_params_contract_initiative <INIT>  rc 0 when that line is present
#   planner_params_rows <INIT> [file]          one line per valid row:
#                                              <line>\t<key>\t<kind>\t<name>\t<default>\t<value>\t<source>
#                                              (cells unescaped; default may be empty)
#   planner_params_invalid <INIT> [file]       one line per problem: <line>\t<reason>;
#                                              reason is one of missing (line 0) |
#                                              empty | no-table | duplicate-section |
#                                              header | shape | name | key |
#                                              duplicate-key | kind | value | source
#   planner_params_anchor_ok <INIT> <key> <value> <source>
#                                              rc 0 the source verifies, 1 it does not
#   planner_params_keyword_kind <name> <key>   the must-ask kind the keyword table
#                                              implies, or nothing
#   planner_params_scan <INIT> [file]          one line per open row, table order:
#                                              <key>\t<line>\t<kind>\t<name>\t<suggestion>\t<question>
#                                              Prints nothing for a legacy (non-contract)
#                                              initiative. rc 0 (also: no proposal),
#                                              1 cannot read
#   planner_params_gap_overlap <INIT> [file]   one line per must-ask architecture/
#                                              appraisal row overlapping an Open Gap:
#                                              <key>\t<line>\t<family>\t<dimension>\t<clause>\t<matched>
#                                              (planner-open-gap-overlap; nothing for an
#                                              unmarked initiative)
#   _planner_params_gap_plan <INIT> [file]     one verified-copy check, the overlap,
#                                              ranking and cap for one scan call:
#                                              V\t<rc>\t<reason>, then A\t<overlap line>
#                                              (asked) / H\t<overlap line> (held back)
#   _planner_params_gap_overlap_with <INIT> <file> <rc> <reason> <gaps>
#                                              the same, given the verified-copy result
#   planner_params_gap_rank                    stdin→stdout, design D11 ranking
#   planner_params_gap_contract_initiative <INIT>
#                                              rc 0 when open-gap-overlap-v1 is logged
#   planner_params_gap_contract_mark <INIT>    append it once (router, first Specify
#                                              dispatch, PLANNER_OPEN_GAP_OVERLAP=true)
#   planner_params_literals <file|->           one line per unit literal:
#                                              <line>\t<canonical>\t<literal text>
#   _planner_params_canon <text>               the canonical form of <text> when it
#                                              tokenises to exactly one literal; rc 1 else
#   planner_params_render_row <name> <key> <kind> <default> <value> <round> <role>
#                                              the answered row line; rc 1 bad round/role
#   planner_params_substitute <INIT> <src> <out> <line_no> <key> <rendered>
#                                              write <src> with line <line_no> replaced
#                                              to <out>; rc 0 ok, 1 I/O or usage, 2 the
#                                              line is no longer the open row for <key>
#   planner_params_prompt_rules                the Specify prompt's parameter rules
#   planner_params_consensus_rule              the Consensus prompt's carry-over rule
#
# Parsing <TAB> output: the default and suggestion columns may be empty. Bash
# `read` with IFS=$'\t' collapses empty fields (tab is IFS whitespace), so read
# these lines with `awk -F'\t'` or `cut -f`, never with `IFS=$'\t' read`.
#
# Values reach awk only through ENVIRON. Every awk program here runs under
# LC_ALL=C with no regex intervals, so mawk runs it; lengths are checked in
# bash. `PLANNER_PARAMS_AWK` (default `awk`) names the interpreter, so the
# tests can run each program under mawk and gawk.
#
# Sourceable library. No set -euo pipefail at file scope (repo convention for
# this directory).

_PLANNER_SPECIFY_PARAMS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_log >/dev/null 2>&1 ||
  source "${_PLANNER_SPECIFY_PARAMS_DIR}/planner-state.sh"
declare -f _planner_specify_neutralise >/dev/null 2>&1 ||
  source "${_PLANNER_SPECIFY_PARAMS_DIR}/planner-specify-decisions.sh"
# The Open Gaps reader and the verified-copy check (planner-open-gap-overlap).
declare -f planner_intent_verified_copy >/dev/null 2>&1 ||
  source "${_PLANNER_SPECIFY_PARAMS_DIR}/planner-intent-gate.sh"

PLANNER_PARAMS_CONTRACT="specify-parameters-v1"
PLANNER_PARAMS_KINDS="policy rounding transaction failure fixed duration limit size"
PLANNER_PARAMS_MUST_ASK_KINDS="policy rounding transaction failure fixed"
PLANNER_PARAMS_ARTIFACTS="idea intent appraisal discovery architecture"
PLANNER_PARAMS_KEY_MAX=64
PLANNER_PARAMS_QUOTE_MIN=8
PLANNER_PARAMS_QUOTE_MAX=300

# The unit list (design D7), one `<word>:<class>:<multiplier>` entry each. It
# is added by this change on purpose, not derived from
# PLANNER_TESTDATA_UNIT_DENYLIST, which answers a different question (review
# round 1, C4). The tokenizer matches each word case-insensitively, singular
# or with an `s`; `retries` is spelled out. `businessday` and `dp` stand for
# the two-word units `business day` and `decimal place`, and `pct` for `%`:
# none of the three is reachable as a single word. Count words (`thread`,
# `connection`, `worker`, `request`, `time`, `try`, `px`) are left out, so a
# count assertion never blocks (review round 1, F3). Canonical classes: time
# in ms, month (year = 12), size in bytes (1024-based), pct in hundredths of
# a percent, attempt, char and dp as counts.
PLANNER_PARAMS_UNITS="ms:time:1 millisecond:time:1 s:time:1000 sec:time:1000 second:time:1000 min:time:60000 minute:time:60000 h:time:3600000 hr:time:3600000 hour:time:3600000 d:time:86400000 day:time:86400000 businessday:time:86400000 week:time:604800000 month:month:1 year:month:12 byte:size:1 kb:size:1024 mb:size:1048576 gb:size:1073741824 tb:size:1099511627776 percent:pct:100 pct:pct:100 attempt:attempt:1 retry:attempt:1 character:char:1 char:char:1 dp:dp:1"

# Keyword cross-check (design D2): one line per implied must-ask kind, then
# its token prefixes. Matched by prefix against the row's Name words and its
# Key split on `._-`, lowercased. `timeout` and `pool` are left out on
# purpose: they imply tuning kinds, which never open a row.
PLANNER_PARAMS_KIND_KEYWORDS="rounding round decimal precision
failure retry retries attempt backoff fallback deadletter dead-letter fail
transaction rollback transaction atomic commit idempot
policy refund fee price pricing trial retention grace quota penalty interest discount tax"

_planner_params_awk() {
  "${PLANNER_PARAMS_AWK:-awk}" "$@"
}

# ── Contract marker ───────────────────────────────────────────────────────────

planner_params_contract_initiative() {
  local log
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  [ -f "$log" ] || return 1
  grep -q "^[^|]*|META|contract|start|${PLANNER_PARAMS_CONTRACT}\$" "$log" 2>/dev/null
}

planner_params_contract_mark() {
  local init="$1"
  planner_params_contract_initiative "$init" && return 0
  planner_state_write "$init" META contract start "$PLANNER_PARAMS_CONTRACT"
}

# ── Table parse ───────────────────────────────────────────────────────────────

# _planner_params_table_awk <file> — the one structural pass. Fields are
# separated by \037 (not a tab: bash `read` keeps empty fields only with a
# non-whitespace IFS). Records:
#   S <line>                  the first `## Parameters` heading
#   D <line>                  a later `## Parameters` heading
#   N <line>                  `None.`
#   X <line>                  other content where the table should start
#   H <line> ok|bad           the header row
#   R <line> <n> <c1>..<cn>   a data row, cells trimmed and unescaped
_planner_params_table_awk() {
  # shellcheck disable=SC2016  # awk program, not shell
  LC_ALL=C _planner_params_awk '
    function fence_char(s) {
      sub(/^(   |  | )?/, "", s)
      if (substr(s, 1, 3) == "```") return "`"
      if (substr(s, 1, 3) == "~~~") return "~"
      return ""
    }
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    # Split a trimmed row (it starts with "|") into C[1..n]; returns n.
    # A backslash before a pipe makes the pipe part of the cell.
    function cells(s,   n, i, L, c, cur, lastsep) {
      s = substr(s, 2); L = length(s); n = 0; cur = ""; lastsep = 1; i = 1
      while (i <= L) {
        c = substr(s, i, 1)
        if (c == "\\" && substr(s, i + 1, 1) == "|") { cur = cur "|"; i += 2; lastsep = 0; continue }
        if (c == "|") { C[++n] = trim(cur); cur = ""; i++; lastsep = 1; continue }
        if (c == "\t") c = " "
        cur = cur c; i++; lastsep = 0
      }
      if (!lastsep) C[++n] = trim(cur)
      return n
    }
    BEGIN { US = "\037"; fence = ""; in_sec = 0; seen = 0; tstate = 0 }
    {
      line = $0
      sub(/\r$/, "", line)
      fc = fence_char(line)
      if (fence != "") { if (fc == fence) fence = ""; next }
      if (fc != "") { fence = fc; next }

      if (line ~ /^## Parameters[ \t]*$/) {
        if (seen) { print "D" US NR; in_sec = 0; next }
        seen = 1; in_sec = 1; tstate = 0
        print "S" US NR
        next
      }
      if (line ~ /^#[ \t]/ || line ~ /^#$/ || line ~ /^##[ \t]/ || line ~ /^##$/) { in_sec = 0; next }
      if (!in_sec || tstate == 3) next

      t = trim(line)
      if (t == "") { if (tstate > 0) tstate = 3; next }
      if (tstate == 0) {
        if (substr(t, 1, 1) == "|") {
          n = cells(t); h = ""
          for (k = 1; k <= n; k++) h = h (k > 1 ? "|" : "") tolower(C[k])
          print "H" US NR US (h == "name|key|kind|default|value|source" ? "ok" : "bad")
          tstate = 1
        } else if (t == "None." || t == "None") {
          print "N" US NR; tstate = 3
        } else {
          print "X" US NR; tstate = 3
        }
        next
      }
      if (substr(t, 1, 1) != "|") { tstate = 3; next }
      if (tstate == 1 && t ~ /^[|:\- \t]+$/ && index(t, "-")) { tstate = 2; next }
      tstate = 2
      n = cells(t)
      out = "R" US NR US n
      for (k = 1; k <= n; k++) out = out US C[k]
      print out
    }
  ' <"$1"
}

# _planner_params_file <INIT> [file] — the file to read: the given one, else
# the initiative's proposal. rc as _planner_specify_proposal (0 ok, 2 absent,
# 1 cannot resolve or read).
_planner_params_file() {
  if [ -n "${2:-}" ]; then
    printf '%s\n' "$2"
    [ -e "$2" ] || return 2
    { [ -f "$2" ] && [ -r "$2" ]; } || return 1
    return 0
  fi
  _planner_specify_proposal "$1"
}

_planner_params_in_list() {
  local w="$1" x
  for x in $2; do [ "$x" = "$w" ] && return 0; done
  return 1
}

_planner_params_is_marker() {
  [[ "$1" == "${PLANNER_SPECIFY_MARKER}"* ]]
}

# _planner_params_source_ok <source> <value> — the Source grammar (design D2).
_planner_params_source_ok() {
  local s="$1" v="$2" art rest path n
  case "$s" in
  default) return 0 ;;
  "—" | "–" | "-")
    _planner_params_is_marker "$v"
    return
    ;;
  human:*)
    [[ "$s" =~ ^human:r[1-9][0-9]*:(client|operator)$ ]]
    return
    ;;
  code:*)
    rest="${s#code:}"
    [[ "$rest" == *':"'*'"' ]] || return 1
    path="${rest%%:\"*}"
    [ -n "$path" ] || return 1
    case "$path" in /* | ~*) return 1 ;; esac
    case "/${path}/" in */../*) return 1 ;; esac
    return 0
    ;;
  esac
  art="${s%%:*}"
  [ "$art" != "$s" ] || return 1
  _planner_params_in_list "$art" "$PLANNER_PARAMS_ARTIFACTS" || return 1
  rest="${s#*:}"
  n=${#rest}
  [ "$n" -ge 2 ] || return 1
  [[ "$rest" == '"'*'"' ]]
}

# _planner_params_classify <INIT> [file] — rows and problems in one pass.
# Prints V<US><line><US><key><US><kind><US><name><US><default><US><value><US><source>
# and I<US><line><US><reason>. rc 0, 2 no proposal, 1 cannot read.
_planner_params_classify() {
  local init="$1" f rc=0 raw rec ln n kind name key def val src
  local -a F
  local -A keys=()
  local US=$'\037' sec="" hdr="" body=0 bad_hdr=0
  f=$(_planner_params_file "$init" "${2:-}") || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  raw=$(_planner_params_table_awk "$f") || return 1
  while IFS=$'\037' read -r -a F; do
    [ "${#F[@]}" -gt 0 ] || continue
    rec="${F[0]}"
    ln="${F[1]}"
    case "$rec" in
    S) sec="$ln" ;;
    D) printf 'I%s%s%sduplicate-section\n' "$US" "$ln" "$US" ;;
    N) body=1 ;;
    X)
      body=1
      printf 'I%s%s%sno-table\n' "$US" "$ln" "$US"
      ;;
    H)
      body=1
      hdr="$ln"
      if [ "${F[2]}" != "ok" ]; then
        bad_hdr=1
        printf 'I%s%s%sheader\n' "$US" "$ln" "$US"
      fi
      ;;
    R)
      if [ "$bad_hdr" -eq 1 ]; then
        printf 'I%s%s%sheader\n' "$US" "$ln" "$US"
        continue
      fi
      n="${F[2]}"
      if [ "$n" != 6 ]; then
        printf 'I%s%s%sshape\n' "$US" "$ln" "$US"
        continue
      fi
      name="${F[3]:-}" key="${F[4]:-}" kind="${F[5]:-}" def="${F[6]:-}" val="${F[7]:-}" src="${F[8]:-}"
      kind=$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')
      if [ -z "$name" ]; then
        printf 'I%s%s%sname\n' "$US" "$ln" "$US"
        continue
      fi
      if [[ "$key" != '`'*'`' ]]; then
        printf 'I%s%s%skey\n' "$US" "$ln" "$US"
        continue
      fi
      key="${key#\`}"
      key="${key%\`}"
      if [ "${#key}" -gt "$PLANNER_PARAMS_KEY_MAX" ] || ! [[ "$key" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]]; then
        printf 'I%s%s%skey\n' "$US" "$ln" "$US"
        continue
      fi
      if [ -n "${keys[$key]:-}" ]; then
        printf 'I%s%s%sduplicate-key\n' "$US" "$ln" "$US"
        continue
      fi
      keys[$key]="$ln"
      if ! _planner_params_in_list "$kind" "$PLANNER_PARAMS_KINDS"; then
        printf 'I%s%s%skind\n' "$US" "$ln" "$US"
        continue
      fi
      case "$val" in
      "" | "—" | "–" | "-")
        printf 'I%s%s%svalue\n' "$US" "$ln" "$US"
        continue
        ;;
      esac
      if ! _planner_params_source_ok "$src" "$val"; then
        printf 'I%s%s%ssource\n' "$US" "$ln" "$US"
        continue
      fi
      printf 'V%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n' "$US" "$ln" "$US" "$key" "$US" "$kind" "$US" "$name" \
        "$US" "$def" "$US" "$val" "$US" "$src"
      ;;
    esac
  done <<<"$raw"
  if [ -z "$sec" ]; then
    printf 'I%s0%smissing\n' "$US" "$US"
  elif [ "$body" -eq 0 ] && [ -z "$hdr" ]; then
    printf 'I%s%s%sempty\n' "$US" "$sec" "$US"
  fi
  return 0
}

planner_params_rows() {
  local out rc=0
  out=$(_planner_params_classify "$1" "${2:-}") || rc=$?
  [ "$rc" -eq 2 ] && return 0
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | awk -F'\037' -v OFS='\t' '$1 == "V" { print $2, $3, $4, $5, $6, $7, $8 }'
  return 0
}

planner_params_invalid() {
  local out rc=0
  out=$(_planner_params_classify "$1" "${2:-}") || rc=$?
  if [ "$rc" -eq 2 ]; then
    printf '0\tmissing\n'
    return 0
  fi
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out" | awk -F'\037' -v OFS='\t' '$1 == "I" { print $2, $3 }'
  return 0
}

# ── Literals ──────────────────────────────────────────────────────────────────

# planner_params_literals <file|-> — unit literals (design D7). A decimal
# number (30, 1.5, 2,000) followed by optional whitespace and a unit word, a
# hyphen and a unit word, a glued unit, or `%`. Never a literal: the value 0,
# 100%, a four-digit decade (1990s), anything in a fence, an inline code span,
# a link target or a URL, and a leading criterion label (`- [ ] 10h.`).
#
# Canonical form <class>:<integer>: time in ms (d and business day = 1 day),
# month (year = 12), size in bytes (1024-based), pct in hundredths of a
# percent, attempt, char and dp (decimal places) as counts.
planner_params_literals() {
  local f="${1:--}"
  # shellcheck disable=SC2016  # awk program, not shell
  LC_ALL=C PLANNER_PARAMS_UNITS="$PLANNER_PARAMS_UNITS" _planner_params_awk '
    function fence_char(s) {
      sub(/^(   |  | )?/, "", s)
      if (substr(s, 1, 3) == "```") return "`"
      if (substr(s, 1, 3) == "~~~") return "~"
      return ""
    }
    function isdigit(c) { return c != "" && index("0123456789", c) > 0 }
    function isalpha(c) { return c != "" && index("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ", c) > 0 }
    function isword(c) { return isdigit(c) || isalpha(c) || c == "_" }
    function blank(n,   s) { s = ""; while (n-- > 0) s = s " "; return s }
    # The unit a word names, or "".
    function unit_of(w,   b) {
      w = tolower(w)
      if (w in CLS) return w
      if (w == "retries") return "retry"
      b = substr(w, 1, length(w) - 1)
      if (length(w) > 1 && substr(w, length(w)) == "s" && (b in CLS)) return b
      return ""
    }
    # Read a run of letters starting at p; sets WEND (index after it).
    function word_at(s, p,   q) {
      q = p
      while (isalpha(substr(s, q, 1))) q++
      WEND = q
      return substr(s, p, q - p)
    }
    function skip_ws(s, p) {
      while (substr(s, p, 1) == " " || substr(s, p, 1) == "\t") p++
      return p
    }
    BEGIN {
      fence = ""
      n = split(ENVIRON["PLANNER_PARAMS_UNITS"], U, " ")
      for (k = 1; k <= n; k++) {
        split(U[k], P, ":")
        CLS[P[1]] = P[2]; MUL[P[1]] = P[3]
      }
      # Two-word units and the % sign are not reachable as a single word.
      delete CLS["businessday"]; delete CLS["dp"]; delete CLS["pct"]
      XCLS["businessday"] = "time"; XMUL["businessday"] = 86400000
      XCLS["dp"] = "dp"; XMUL["dp"] = 1
      XCLS["pct"] = "pct"; XMUL["pct"] = 100
      for (u in CLS) { XCLS[u] = CLS[u]; XMUL[u] = MUL[u] }
    }
    {
      line = $0
      sub(/\r$/, "", line)
      fc = fence_char(line)
      if (fence != "") { if (fc == fence) fence = ""; next }
      if (fc != "") { fence = fc; next }

      # Inline code spans, link targets and URLs are never prose.
      while (match(line, /`[^`]*`/)) line = substr(line, 1, RSTART - 1) blank(RLENGTH) substr(line, RSTART + RLENGTH)
      while (match(line, /\]\([^)]*\)/)) line = substr(line, 1, RSTART) blank(RLENGTH - 1) substr(line, RSTART + RLENGTH)
      while (match(line, /[A-Za-z][A-Za-z0-9+.-]*:\/\/[^ \t]*/)) line = substr(line, 1, RSTART - 1) blank(RLENGTH) substr(line, RSTART + RLENGTH)
      while (match(line, /www\.[^ \t]*/)) line = substr(line, 1, RSTART - 1) blank(RLENGTH) substr(line, RSTART + RLENGTH)

      # A leading criterion label: digits, at most one letter, then . ) or :
      # and whitespace or the end of the line.
      if (match(line, /^[ \t]*[-*+][ \t]+\[[ xX]\][ \t]+/)) {
        p = RSTART + RLENGTH; q = p
        while (isdigit(substr(line, q, 1))) q++
        if (q > p) {
          if (isalpha(substr(line, q, 1))) q++
          c = substr(line, q, 1)
          if ((c == "." || c == ")" || c == ":") && (substr(line, q + 1, 1) == "" || substr(line, q + 1, 1) == " " || substr(line, q + 1, 1) == "\t"))
            line = substr(line, 1, p - 1) blank(q - p + 1) substr(line, q + 1)
        }
      }

      L = length(line); i = 1
      while (i <= L) {
        c = substr(line, i, 1)
        pc = (i > 1) ? substr(line, i - 1, 1) : ""
        # Not the start of a number: inside a word, after a decimal point, or
        # the tail of a comma decimal (1,5 hours).
        if (!isdigit(c) || isword(pc) || pc == "." || (pc == "," && isdigit(substr(line, i - 2, 1)))) { i++; continue }
        j = i
        while (isdigit(substr(line, j, 1))) j++
        intpart = substr(line, i, j - i)
        while (substr(line, j, 1) == "," && isdigit(substr(line, j + 1, 1)) && isdigit(substr(line, j + 2, 1)) && isdigit(substr(line, j + 3, 1)) && !isdigit(substr(line, j + 4, 1))) j += 4
        if (substr(line, j, 1) == "." && isdigit(substr(line, j + 1, 1))) { j++; while (isdigit(substr(line, j, 1))) j++ }
        numtext = substr(line, i, j - i)
        num = numtext; gsub(/,/, "", num); num = num + 0

        u = ""; e = j; glued = 0
        c = substr(line, j, 1)
        if (c == "%") { u = "pct"; e = j + 1 }
        else if (c == "-" && isalpha(substr(line, j + 1, 1))) {
          w = word_at(line, j + 1); u = unit_of(w); e = WEND
        } else if (isalpha(c)) {
          w = word_at(line, j); u = unit_of(w); e = WEND; glued = 1
        } else if (c == " " || c == "\t") {
          k = skip_ws(line, j)
          if (isalpha(substr(line, k, 1))) {
            w = tolower(word_at(line, k)); e = WEND
            if (w == "business" || w == "decimal") {
              k2 = skip_ws(line, e)
              w2 = tolower(word_at(line, k2))
              if (w == "business" && (w2 == "day" || w2 == "days") && k2 > e) { u = "businessday"; e = WEND }
              else if (w == "decimal" && (w2 == "place" || w2 == "places") && k2 > e) { u = "dp"; e = WEND }
            } else u = unit_of(w)
          }
        }
        if (u != "" && (isdigit(substr(line, e, 1)) || substr(line, e, 1) == "_")) u = ""
        if (u != "" && glued && u == "s" && numtext ~ /^[0-9][0-9][0-9]0$/) u = ""
        if (u != "" && num == 0) u = ""
        if (u != "" && XCLS[u] == "pct" && num == 100) u = ""
        if (u == "") { i = j; continue }
        v = int(num * XMUL[u] + 0.5)
        printf "%d\t%s:%.0f\t%s\n", NR, XCLS[u], v, substr(line, i, e - i)
        i = e
      }
    }
  ' "$f"
}

_planner_params_canon() {
  local out n
  out=$(printf '%s\n' "$1" | planner_params_literals -) || return 1
  [ -n "$out" ] || return 1
  n=$(printf '%s\n' "$out" | grep -c .)
  [ "$n" -eq 1 ] || return 1
  printf '%s\n' "$out" | cut -f2
}

# ── Anchors ───────────────────────────────────────────────────────────────────

# _planner_params_norm — whitespace runs (newlines included) to one space,
# trimmed. stdin → stdout, no trailing newline.
_planner_params_norm() {
  tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//'
}

planner_params_anchor_ok() {
  local init="$1" key="$2" value="$3" src="$4" dir art rest quote file path n
  local vlits qlits c rf role
  dir=$(planner_initiative_dir "$init" 2>/dev/null) || return 1
  case "$src" in
  human:*)
    [[ "$src" =~ ^human:r([1-9][0-9]*):(client|operator)$ ]] || return 1
    n="${BASH_REMATCH[1]}"
    role="${BASH_REMATCH[2]}"
    rf="${dir}/artifacts/answers/round-${n}.json"
    [ -f "$rf" ] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    local v
    while IFS= read -r -d '' v; do
      [ "$(_planner_specify_neutralise "$v")" = "$value" ] && return 0
    done < <(jq -j --arg b "specify-param:${key}" --arg role "$role" \
      '(.answers // [])[] | select(.binding == $b and .role == $role) | (.value // "" | tostring), "\u0000"' \
      "$rf" 2>/dev/null)
    return 1
    ;;
  code:*)
    rest="${src#code:}"
    path="${rest%%:\"*}"
    quote="${rest#*:\"}"
    quote="${quote%\"}"
    case "$path" in /* | ~* | "") return 1 ;; esac
    case "/${path}/" in */../*) return 1 ;; esac
    file="$(planner_repos_root 2>/dev/null)/${path}" || return 1
    ;;
  *:*)
    art="${src%%:*}"
    _planner_params_in_list "$art" "$PLANNER_PARAMS_ARTIFACTS" || return 1
    quote="${src#*:}"
    [[ "$quote" == '"'*'"' ]] || return 1
    quote="${quote#\"}"
    quote="${quote%\"}"
    if [ "$art" = idea ]; then file="${dir}/artifacts/idea.txt"; else file="${dir}/artifacts/${art}.md"; fi
    ;;
  *) return 1 ;;
  esac
  quote=$(printf '%s' "$quote" | _planner_params_norm)
  n=${#quote}
  { [ "$n" -ge "$PLANNER_PARAMS_QUOTE_MIN" ] && [ "$n" -le "$PLANNER_PARAMS_QUOTE_MAX" ]; } || return 1
  { [ -f "$file" ] && [ -r "$file" ]; } || return 1
  # shellcheck disable=SC2016  # awk program, not shell
  _PSP_HAY="$(_planner_params_norm <"$file")" _PSP_NEEDLE="$quote" LC_ALL=C _planner_params_awk \
    'BEGIN { exit !(index(ENVIRON["_PSP_HAY"], ENVIRON["_PSP_NEEDLE"]) > 0) }' || return 1
  # A numeric Value must be stated by the quote itself.
  vlits=$(printf '%s\n' "$value" | planner_params_literals - | cut -f2)
  [ -n "$vlits" ] || return 0
  qlits=$(printf '%s\n' "$quote" | planner_params_literals - | cut -f2)
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    grep -qxF -- "$c" <<<"$qlits" || return 1
  done <<<"$vlits"
  return 0
}

# ── Open rows ─────────────────────────────────────────────────────────────────

planner_params_keyword_kind() {
  local name="$1" key="$2" toks tok line kind p
  toks="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]') $(printf '%s' "$key" | tr '[:upper:]' '[:lower:]' | tr '._-' '   ')"
  while IFS= read -r line; do
    kind="${line%% *}"
    for tok in $toks; do
      for p in ${line#* }; do
        if [[ "$tok" == "$p"* ]]; then
          printf '%s\n' "$kind"
          return 0
        fi
      done
    done
  done <<<"$PLANNER_PARAMS_KIND_KEYWORDS"
  return 0
}

# _planner_params_marker_question <value> <name>
_planner_params_marker_question() {
  local r="${1#"$PLANNER_SPECIFY_MARKER"}" name="$2" sep
  r="${r#"${r%%[![:space:]]*}"}"
  for sep in "—" "–" "--" "-" ":"; do
    if [[ "$r" == "$sep"* ]]; then
      r="${r#"$sep"}"
      break
    fi
  done
  r="${r//\`/}"
  r=$(printf '%s' "$r" | tr -s ' \t' '  ')
  r="${r#"${r%%[![:space:]]*}"}"
  r="${r%"${r##*[![:space:]]}"}"
  [ -n "$r" ] || r="(no question was written — what should ${name} be?)"
  printf '%s' "$r"
}

planner_params_scan() {
  local init="$1" rows line ln key kind name def val src implied sugg q plan="" adm
  planner_params_contract_initiative "$init" || return 0
  rows=$(planner_params_rows "$init" "${2:-}") || return 1
  [ -n "$rows" ] || return 0
  # Under open-gap-overlap-v1: one verified-copy check, one overlap pass and
  # one cap for the whole call (design D4/D11). Nothing is written.
  if planner_params_gap_contract_initiative "$init"; then
    plan=$(_planner_params_gap_plan "$init" "${2:-}") || plan=""
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    ln=$(cut -f1 <<<"$line")
    key=$(cut -f2 <<<"$line")
    kind=$(cut -f3 <<<"$line")
    name=$(cut -f4 <<<"$line")
    def=$(cut -f5 <<<"$line")
    val=$(cut -f6 <<<"$line")
    src=$(cut -f7- <<<"$line")
    sugg=""
    case "$def" in "" | "—" | "–" | "-") ;; *) sugg="$def" ;; esac
    if _planner_params_is_marker "$val"; then
      q=$(_planner_params_marker_question "$val" "$name")
    else
      [ -n "$sugg" ] || sugg="$val"
      implied=$(planner_params_keyword_kind "$name" "$key")
      if ! _planner_params_in_list "$kind" "$PLANNER_PARAMS_MUST_ASK_KINDS" && [ -z "$implied" ]; then
        continue
      fi
      adm=""
      [ -z "$plan" ] || adm=$(_planner_params_gap_admitted "$plan" "$key" "$ln")
      if [ -n "$adm" ]; then
        # Asked by the Open Gaps rule: open as if its Source were `default`.
        q=$(_planner_params_gap_question "$val" "$adm")
      elif [ "$src" != default ] && planner_params_anchor_ok "$init" "$key" "$val" "$src"; then
        continue
      else
        q="Specify assumed \"${val}\" — is that right?"
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "$ln" "$kind" "$name" "$sugg" "$q"
  done <<<"$rows"
  return 0
}

# ── Open Gaps overlap (planner-open-gap-overlap, design D5/D11) ───────────────
#
# Pure: reads proposal.md (or the candidate file) and the gap rows it is
# given, writes nothing. planner_params_scan applies it under the
# `open-gap-overlap-v1` marker (slice C3b): an asked row is open as if its
# Source were `default`, rows past the cap keep their anchored status, and
# planner_specify_gate writes the META|open-gap|warn lines. A row overlaps
# an Open Gap when some clause of an eligible gap shares at least
# PLANNER_GAP_OVERLAP_MIN distinct significant tokens with the row's Name and
# Key. Constants, not environment knobs: a tuning change is a reviewed code
# change, pinned by lib/tests/fixtures/open-gap-overlap/labelled.tsv.

PLANNER_GAP_CONTRACT="open-gap-overlap-v1"
# Why-dimensions: they say why, not how the system behaves (design D5 step 1).
PLANNER_GAP_SKIP_DIMENSIONS="objective users_problem success_criteria"
# Function words plus the vocabulary grill-me's gap prose uses on every row.
# Checked on the token as written and after the plural fold.
PLANNER_GAP_STOPWORDS="the and for with from that this these those than then there their them they are was were been being has have had not nor but yet any all its into onto per via etc also only each every other own same such some can may might must shall should would could does did will about between whether which what when where who whom whose how why remain still rule unstated stated specified unspecified confirmed unconfirmed unclear missing partial behaviour behavior value default defined undefined decided undecided"
PLANNER_GAP_OVERLAP_MIN=2
PLANNER_GAP_PREFIX_MIN=5
PLANNER_GAP_OVERLAP_MAX=5

# planner_params_gap_contract_initiative <INIT> — rc 0 when the
# `open-gap-overlap-v1` marker is in the state log.
planner_params_gap_contract_initiative() {
  local log
  log=$(planner_state_log "$1" 2>/dev/null) || return 1
  [ -f "$log" ] || return 1
  grep -q "^[^|]*|META|contract|start|${PLANNER_GAP_CONTRACT}\$" "$log" 2>/dev/null
}

# planner_params_gap_contract_mark <INIT> — append
# `META|contract|start|open-gap-overlap-v1` once. Called only by
# _planner_dispatch_contract_mark at the first Specify dispatch, when
# PLANNER_OPEN_GAP_OVERLAP is exactly `true`; nothing here reads the flag.
planner_params_gap_contract_mark() {
  local init="$1"
  planner_params_gap_contract_initiative "$init" && return 0
  planner_state_write "$init" META contract start "$PLANNER_GAP_CONTRACT"
}

# _planner_params_gap_candidates <INIT> [file] — the rows the rule may open:
# valid, must-ask (kind or keyword), Source family architecture or appraisal
# (anchor verified or not). One line each, table order:
# <line>\t<key>\t<family>\t<name>. rc 1 cannot read.
_planner_params_gap_candidates() {
  local init="$1" rows line ln key kind name src fam
  rows=$(planner_params_rows "$init" "${2:-}") || return 1
  [ -n "$rows" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    src=$(cut -f7- <<<"$line")
    case "$src" in
    architecture:*) fam=architecture ;;
    appraisal:*) fam=appraisal ;;
    *) continue ;;
    esac
    ln=$(cut -f1 <<<"$line")
    key=$(cut -f2 <<<"$line")
    kind=$(cut -f3 <<<"$line")
    name=$(cut -f4 <<<"$line")
    if ! _planner_params_in_list "$kind" "$PLANNER_PARAMS_MUST_ASK_KINDS" &&
      [ -z "$(planner_params_keyword_kind "$name" "$key")" ]; then
      continue
    fi
    printf '%s\t%s\t%s\t%s\n' "$ln" "$key" "$fam" "$name"
  done <<<"$rows"
  return 0
}

# _planner_params_gap_match <gaps> <candidates> — the one awk program: clause
# split, tokens and matching (design D5 steps 2-6). <gaps> is
# `<dimension>\t<status>\t<gap>` lines (the Open Gaps reader's shape),
# <candidates> is _planner_params_gap_candidates' shape. Prints
# <key>\t<line>\t<family>\t<dimension>\t<clause>\t<matched> per overlapping
# candidate, candidate order; <matched> is the clause's matching tokens,
# comma-separated, in clause order.
_planner_params_gap_match() {
  # shellcheck disable=SC2016  # awk program, not shell
  LC_ALL=C _PGO_GAPS="$1" _PGO_ROWS="$2" _PGO_STOP="$PLANNER_GAP_STOPWORDS" \
    _PGO_SKIP="$PLANNER_GAP_SKIP_DIMENSIONS" _PGO_MIN="$PLANNER_GAP_OVERLAP_MIN" \
    _PGO_PREFIX="$PLANNER_GAP_PREFIX_MIN" _planner_params_awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    # Distinct tokens of s into T[1..n], in order; returns n.
    function tokens(s, T,   W, n, m, i, w, raw, seen) {
      s = tolower(s)
      gsub(/[^a-z0-9]+/, " ", s)
      n = split(s, W, " ")
      m = 0
      for (i = 1; i <= n; i++) {
        raw = W[i]
        if (length(raw) < 3 || raw ~ /^[0-9]+$/ || (raw in STOP)) continue
        w = raw
        if (length(w) > 4 && substr(w, length(w)) == "s") w = substr(w, 1, length(w) - 1)
        if ((w in STOP) || (w in seen)) continue
        seen[w] = 1
        T[++m] = w
      }
      return m
    }
    function tmatch(a, b,   s, l) {
      if (a == b) return 1
      if (length(a) < length(b)) { s = a; l = b } else { s = b; l = a }
      return length(s) >= PMIN && substr(l, 1, length(s)) == s
    }
    # Clauses of g into C[1..n]: split at ; : ( ) and a . before a blank or the end.
    function clauses(g, C,   n, i, c, cur, nx) {
      n = 0; cur = ""
      for (i = 1; i <= length(g); i++) {
        c = substr(g, i, 1)
        nx = substr(g, i + 1, 1)
        if (c == ";" || c == ":" || c == "(" || c == ")" || (c == "." && (nx == "" || nx == " " || nx == "\t"))) {
          C[++n] = cur; cur = ""
        } else cur = cur c
      }
      C[++n] = cur
      return n
    }
    BEGIN {
      PMIN = ENVIRON["_PGO_PREFIX"] + 0
      MIN = ENVIRON["_PGO_MIN"] + 0
      k = split(ENVIRON["_PGO_STOP"], A, " "); for (i = 1; i <= k; i++) STOP[A[i]] = 1
      k = split(ENVIRON["_PGO_SKIP"], A, " "); for (i = 1; i <= k; i++) SKIP[A[i]] = 1
      nc = 0
      ng = split(ENVIRON["_PGO_GAPS"], GL, "\n")
      for (g = 1; g <= ng; g++) {
        line = GL[g]; sub(/\r$/, "", line)
        t = index(line, "\t"); if (!t) continue
        dim = substr(line, 1, t - 1); rest = substr(line, t + 1)
        t = index(rest, "\t"); if (!t) continue
        gap = substr(rest, t + 1)
        if (dim == "" || (dim in SKIP)) continue
        gsub(/`/, "", gap); gsub(/\t/, " ", gap)
        n = clauses(gap, CL)
        for (j = 1; j <= n; j++) {
          c = trim(CL[j])
          split("", T)
          m = tokens(c, T)
          if (m == 0) continue
          nc++; CDIM[nc] = dim; CTXT[nc] = c; CN[nc] = m
          for (x = 1; x <= m; x++) CT[nc, x] = T[x]
        }
      }
      nr = split(ENVIRON["_PGO_ROWS"], RL, "\n")
      for (r = 1; r <= nr; r++) {
        k = split(RL[r], F, "\t")
        if (k < 4) continue
        split("", RTOK)
        rn = tokens(F[4] " " F[2], RTOK)
        best = 0; bi = 0; bm = ""
        for (c = 1; c <= nc; c++) {
          cnt = 0; mt = ""
          for (x = 1; x <= CN[c]; x++) {
            for (y = 1; y <= rn; y++) if (tmatch(CT[c, x], RTOK[y])) break
            if (y <= rn) { cnt++; mt = mt (mt == "" ? "" : ",") CT[c, x] }
          }
          if (cnt > best) { best = cnt; bi = c; bm = mt }
        }
        if (best >= MIN) printf "%s\t%s\t%s\t%s\t%s\t%s\n", F[2], F[1], F[3], CDIM[bi], CTXT[bi], bm
      }
    }'
}

# _planner_params_gap_overlap_with <INIT> <file> <rc> <reason> <gaps> — the
# overlap given the verified-copy result (design D4: one seal verify per scan,
# its result passed in). <file> empty = artifacts/proposal.md; <gaps> is the
# Open Gaps reader's output for the verified copy, read only when rc is 0.
#   rc 2 (no intent), rc 1 `unresolved`  → nothing
#   rc 1, any other reason               → every candidate, dimension
#                                          `(unverified)`, clause and matched empty
#   rc 0                                 → the D5 judgement
# Never checks the marker (the caller did). rc 1 when the file cannot be read.
_planner_params_gap_overlap_with() {
  local init="$1" file="${2:-}" vrc="$3" reason="${4:-}" gaps="${5:-}" cands
  case "$vrc" in
  2) return 0 ;;
  1) [ "$reason" != unresolved ] || return 0 ;;
  0) [ -n "$gaps" ] || return 0 ;;
  *) return 1 ;;
  esac
  cands=$(_planner_params_gap_candidates "$init" "$file") || return 1
  [ -n "$cands" ] || return 0
  if [ "$vrc" = 1 ]; then
    printf '%s\n' "$cands" | _planner_params_awk -F'\t' -v OFS='\t' '{ print $2, $1, $3, "(unverified)", "", "" }'
    return 0
  fi
  _planner_params_gap_match "$gaps" "$cands"
}

# planner_params_gap_overlap <INIT> [file] — the design D5 lines for a marked
# initiative; rc 0 and no output when unmarked. One verified-copy check
# (planner-intent-gate.sh, sourced at the top of this file).
planner_params_gap_overlap() {
  local init="$1" file="${2:-}" reason="" vrc=0 gaps=""
  planner_params_gap_contract_initiative "$init" || return 0
  _planner_params_gap_verify "$init"
  _planner_params_gap_overlap_with "$init" "$file" "$vrc" "$reason" "$gaps"
}

# _planner_params_gap_verify <INIT> — the one verified-copy check of a call
# (design D4). Sets the caller's `vrc`, `reason` (first line only) and `gaps`
# (the Open Gaps reader's lines when vrc is 0), which the caller declares
# local. Writes nothing.
_planner_params_gap_verify() {
  local _gv_init="$1" _gv_idir
  vrc=0
  reason=$(planner_intent_verified_copy "$_gv_init") || vrc=$?
  reason="${reason%%$'\n'*}"
  gaps=""
  if [ "$vrc" = 0 ] && _gv_idir=$(planner_initiative_dir "$_gv_init" 2>/dev/null); then
    gaps=$(planner_intent_open_gaps "${_gv_idir}/artifacts/intent.md" 2>/dev/null) || gaps=""
  fi
  return 0
}

# _planner_params_gap_plan <INIT> [file] — what the rule does to one scan call
# (design D4/D11): one verified-copy check, the overlap, the ranking and the
# cap, computed once. Prints `V\t<rc>\t<reason>`, then one line per overlap
# row in rank order: `A\t<overlap line>` for the first
# PLANNER_GAP_OVERLAP_MAX (asked), `H\t<overlap line>` for the rest (held
# back, anchored status kept). Nothing for an unmarked initiative; rc 1 when
# the file cannot be read. Pure.
_planner_params_gap_plan() {
  local init="$1" file="${2:-}" vrc reason gaps ov
  planner_params_gap_contract_initiative "$init" || return 0
  _planner_params_gap_verify "$init"
  printf 'V\t%s\t%s\n' "$vrc" "$reason"
  ov=$(_planner_params_gap_overlap_with "$init" "$file" "$vrc" "$reason" "$gaps") || return 1
  [ -n "$ov" ] || return 0
  # shellcheck disable=SC2016  # awk program, not shell
  planner_params_gap_rank <<<"$ov" | _PGP_MAX="$PLANNER_GAP_OVERLAP_MAX" LC_ALL=C _planner_params_awk '
    NF { n++; print ((n <= ENVIRON["_PGP_MAX"] + 0) ? "A" : "H") "\t" $0 }'
}

# _planner_params_gap_admitted <plan> <key> <line> — the plan's overlap line
# (tag removed) when the rule asks that row; nothing otherwise.
_planner_params_gap_admitted() {
  # shellcheck disable=SC2016  # awk program, not shell
  _PGP_KEY="$2" _PGP_LN="$3" LC_ALL=C _planner_params_awk -F'\t' '
    $1 == "A" && $2 == ENVIRON["_PGP_KEY"] && $3 == ENVIRON["_PGP_LN"] { print substr($0, 3) }
  ' <<<"$1"
}

# _planner_params_gap_held <plan> — the held-back keys, rank order, one per line.
_planner_params_gap_held() {
  LC_ALL=C _planner_params_awk -F'\t' '$1 == "H" { print $2 }' <<<"$1"
}

# _planner_params_gap_question <value> <overlap line> — the design D7 question
# (clause cut at 160 characters; the fallback wording for `(unverified)`).
_planner_params_gap_question() {
  local val="$1" fam dim clause
  fam=$(cut -f3 <<<"$2")
  dim=$(cut -f4 <<<"$2")
  clause=$(cut -f5 <<<"$2")
  if [ "$dim" = "(unverified)" ]; then
    printf 'Specify assumed "%s" from the %s notes, but the sealed intent could not be read, so it is asked — is that right?' \
      "$val" "$fam"
  else
    printf 'Specify assumed "%s" from the %s notes, but the sealed intent left this open (%s: "%s") — is that right?' \
      "$val" "$fam" "$dim" "${clause:0:160}"
  fi
}

# planner_params_gap_rank — the design D11 ranking, stdin to stdout: overlap
# lines by matched-token count, highest first, then table order (the line
# column); fallback lines have no matched tokens, so they keep table order.
planner_params_gap_rank() {
  LC_ALL=C _planner_params_awk -F'\t' -v OFS='\t' '
    NF >= 2 { n = ($6 == "") ? 0 : split($6, M, ","); print n, $2 + 0, NR, $0 }
  ' | sort -t "$(printf '\t')" -k1,1nr -k2,2n -k3,3n | cut -f4-
}

# ── Rendering and substitution ────────────────────────────────────────────────

# _planner_params_cell <text> — one table cell: neutralised, pipes escaped.
_planner_params_cell() {
  local v
  v=$(_planner_specify_neutralise "$1")
  printf '%s' "${v//|/\\|}"
}

planner_params_render_row() {
  local name="$1" key="$2" kind="$3" def="$4" value="$5" round="$6" role="$7"
  [[ "$round" =~ ^[1-9][0-9]*$ ]] || {
    echo "planner_params_render_row: bad round '${round}'" >&2
    return 1
  }
  case "$role" in
  client | operator) ;;
  *)
    echo "planner_params_render_row: bad role '${role}'" >&2
    return 1
    ;;
  esac
  { [ "${#key}" -le "$PLANNER_PARAMS_KEY_MAX" ] && [[ "$key" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]]; } || {
    echo "planner_params_render_row: bad key '${key}'" >&2
    return 1
  }
  # shellcheck disable=SC2016  # literal backticks around the key
  printf '| %s | `%s` | %s | %s | %s | human:r%s:%s |\n' \
    "$(_planner_params_cell "$name")" "$key" "$(_planner_params_cell "$kind")" \
    "$(_planner_params_cell "$def")" "$(_planner_params_cell "$value")" "$round" "$role"
}

planner_params_substitute() {
  local init="$1" src="$2" out="$3" lno="$4" key="$5" rendered="$6" open
  if [ "$#" -ne 6 ] || [ ! -f "$src" ] || [ ! -r "$src" ] || [ -z "$out" ]; then
    echo "planner_params_substitute: usage <INIT> <src> <out> <line_no> <key> <rendered>" >&2
    return 1
  fi
  [[ "$lno" =~ ^[1-9][0-9]*$ ]] || {
    echo "planner_params_substitute: bad line number '${lno}'" >&2
    return 2
  }
  open=$(planner_params_scan "$init" "$src") || return 1
  # shellcheck disable=SC2016  # awk program, not shell
  if ! printf '%s\n' "$open" | _PSP_KEY="$key" _PSP_LNO="$lno" awk -F'\t' '
    BEGIN { r = 1 }
    $1 == ENVIRON["_PSP_KEY"] && $2 == ENVIRON["_PSP_LNO"] { r = 0 }
    END { exit r }'; then
    echo "planner_params_substitute: line ${lno} is not the open row for '${key}'" >&2
    return 2
  fi
  # shellcheck disable=SC2016  # awk program, not shell
  _PSP_LNO="$lno" _PSP_RENDERED="$rendered" _planner_params_awk '
    NR == ENVIRON["_PSP_LNO"] + 0 { print ENVIRON["_PSP_RENDERED"]; next }
    { print }
  ' "$src" >"$out" || return 1
  return 0
}

# ── Prompt wording (design D10) ───────────────────────────────────────────────
#
# The Specify and Consensus prompts pull these in with one `$(…)` line each,
# so a later wording change touches this file, not the prompt heredoc. The
# Specify block starts with a newline: its `$(…)` line follows the Business
# Outcomes rules directly, and the prompt's own blank line separates it from
# `### Part 2`. The Consensus block is indented to sit inside step 3.

planner_params_prompt_rules() {
  cat <<'RULES'

### Parameters (planner-specify-parameters)

Declare once every value the plan depends on that someone could choose
differently (a timeout, a retry rule, a rounding mode, a fee) in a
`## Parameters` section directly after `## Business Outcomes`. Write `None.`
when there are none; otherwise write one table:

```
## Parameters

| Name | Key | Kind | Default | Value | Source |
|------|-----|------|---------|-------|--------|
| Idle session timeout | `auth.session_idle_minutes` | duration | 30 minutes | 30 minutes | default |
| Invoice rounding | `billing.total_rounding` | rounding | half-up, 2 decimal places | NEEDS_HUMAN_DECISION — Should we round each line, or only the invoice total? | — |
```

- **Key** — backticked, a letter then letters, digits, `_`, `.` or `-`, at
  most 64 characters, unique.
- **Kind** — `policy`, `rounding`, `transaction`, `failure` and `fixed` change
  what an acceptance criterion means: a person is asked unless a source states
  the value. `duration`, `limit` and `size` are tuning values and may use
  Source `default`. A Name or Key word such as retry, round, fee or refund
  makes a tuning row asked too.
- **Source** — `default`, `<artifact>:"<quote>"` (artifact `idea`, `intent`,
  `appraisal`, `discovery` or `architecture`) or `code:<path>:"<quote>"`
  (relative path). Bash checks the anchor: the quote, 8 to 300 characters, is
  copied exactly from that file and holds the same number and unit as the
  Value. A quote that does not check counts as `default`.
- **Open value** — when no source states a must-ask value, write Value
  `NEEDS_HUMAN_DECISION — <question>`, Source `—`, and your suggestion in
  Default. Write the question in plain language a client understands, without
  key names.
- Never write a `human:` source. A row that has one was answered by a person:
  keep it verbatim.
- **Specs** — write each Value verbatim in the specs that use it, and name its
  key in backticks in the spec's `## Technical Context` (a `fixed` row covers
  only specs that name its key). Crosscheck blocks a number with a unit (time,
  size, percent, attempts, characters, decimal places) in an acceptance
  criterion or a Verification Notes Expected cell that no decided row declares.
RULES
}

planner_params_consensus_rule() {
  cat <<'RULE'
   Carry the `## Parameters` section over intact too. Never change a `human:`
   row: a person answered it. Add a new parameter as a new row, with Value
   `NEEDS_HUMAN_DECISION — <question>` when no source states it. When you
   change a row's Value, update every spec literal that held the old value.
RULE
}
