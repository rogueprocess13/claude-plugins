#!/usr/bin/env bash
# test-no-eval-source.sh — no new place where a script runs text it did not
# write (control-trust-audit, slices S4 and S5).
#
# Scans every plugin's and the repository's own *.sh files (tests, fixtures
# and evals left out) for six forms:
#
#   eval          `eval` as a command, also after `!`, `command`, `builtin`,
#                 `time` or `exec`
#   source-env    `source` or `.` of the ticket env file (ticket-env.sh)
#   source-data   `source` or `.` of a path that does not end in a named
#                 *.sh file: a variable, a process substitution, a data file
#   bash-c-text   `bash -c` or `sh -c` (also `-ec`, `-lc`, `-e -c`,
#                 `-o pipefail -c`) whose text is built from a value: a
#                 double-quoted string with an expansion, or an unquoted one
#   trap-text     `trap "..."` whose text is built from a value
#   run-data      `bash <path>` or `sh <path>` where the path is an expansion
#                 that does not end in a named *.sh file (a process
#                 substitution too). `bash -n` and the script's own `$0`
#                 are not counted.
#
# A line is not counted when it, or a comment line directly above it, holds
# `# trust-ok: <reason>`.
#
# scripts/no-eval-source-baseline.tsv holds the count per file and form. The
# baseline only shrinks, and that is checked twice:
#   - against the tree: a higher count fails, and a lower count fails too
#     until the baseline is lowered in the same change;
#   - against the base ref (NO_EVAL_SOURCE_BASE, default origin/main): a row
#     that is new or higher than the base ref's needs an
#     `# allow-growth: <reason>` line directly above it, so a hand-raised
#     count shows in review. With no base ref, or no baseline in it, this
#     half is skipped and says so.
#
# A file listed in scripts/no-eval-source-control.txt (scripts fleetd runs,
# and what they load) may hold no eval, no source-env, no bash-c-text and no
# trap-text at all; its source-data and run-data rows must be of class
# lib-lookup (a named script found through a path variable); and its
# `# trust-ok:` marks are counted in a `trust-ok` row, so a new mark in a
# control-run script is a baseline change too. Every script named in
# fleet-controller/fleetd/helpers.tsv must be on that list.
#
# Limits. This is a text scan of one line at a time, not a shell parser:
#   - It does not follow a value: `c=eval; $c "$x"`, `"$cmd" "$x"`, an alias
#     and a function named like a builtin are not seen.
#   - A command that continues from the line above (after `\`, `&&` or `|`
#     at a line end) is seen only when the keyword starts its own line or
#     follows `;`, `&`, `|`, `(`, `{`, `!`, `then`, `do` or `else`.
#   - Text inside a quoted string and the body of a heredoc are not counted,
#     so an echoed message is not a hit. That also leaves out `eval` inside
#     the fixed text of a `bash -c '...'` or a `trap '...'`, and a heredoc
#     that is piped to a shell.
#   - A string that runs over several lines is judged line by line.
#   - Other ways to run text are not scanned: `xargs sh`, `find -exec`,
#     `awk system()`, `python -c`, `ssh`, `env -S`, a here-string to `bash`.
#   - Only *.sh files are scanned; python and skill prose are not.
# A drift guard, not a security control: text that is not run is not thereby
# trusted, and a site this scan cannot see is not thereby absent.
#
# Usage: bash test-no-eval-source.sh [--counts | test_name_filter]
#   --counts   print `file<TAB>form<TAB>count` for the tree as it is
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NO_EVAL_SOURCE_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
BASELINE="${NO_EVAL_SOURCE_BASELINE:-$ROOT/scripts/no-eval-source-baseline.tsv}"
CONTROL="${NO_EVAL_SOURCE_CONTROL:-$ROOT/scripts/no-eval-source-control.txt}"
BASE_REF="${NO_EVAL_SOURCE_BASE:-origin/main}"
HELPERS="$ROOT/fleet-controller/fleetd/helpers.tsv"

_files() {
  (
    cd "$ROOT" || exit 1
    find ticket-auto-pipeline fleet-controller ticket-planner grill-me scripts \
      -name '*.sh' -type f \
      -not -path '*/tests/*' -not -path '*/fixtures/*' -not -path '*/evals/*' \
      -not -path '*/node_modules/*' 2>/dev/null | LC_ALL=C sort
  )
}

# _scan <mode> <file...> — mode `count`: file<TAB>form<TAB>count; mode
# `lines`: file:line: form: text. Plain awk (no interval, no class names).
_scan() {
  local mode="$1"
  shift
  [ "$#" -gt 0 ] || return 0
  (
    cd "$ROOT" || exit 1
    LC_ALL=C awk -v mode="$mode" '
      function hit(form) {
        if (seen_form[form] == FNR) return
        seen_form[form] = FNR
        if (mode == "lines") printf "%s:%d: %s: %s\n", FILENAME, FNR, form, substr($0, 1, 160)
        else n[FILENAME "\t" form]++
      }
      function flush(f,   k, i) {
        if (mode != "count" || f == "") return
        for (i = 1; i <= NFORMS; i++) {
          k = f "\t" FORMS[i]
          if (n[k] > 0) printf "%s\t%d\n", k, n[k]
        }
      }
      # inq(s, pos) — 1 when character pos of s is inside a quoted string or
      # after a comment mark; a command substitution inside double quotes is
      # code again.
      function inq(s, pos,   i, c, sp, prev) {
        sp = 1; ctx[1] = "n"; dep[1] = 0; prev = " "
        for (i = 1; i < pos; i++) {
          c = substr(s, i, 1)
          if (ctx[sp] == "s") { if (c == "\047") sp--; prev = c; continue }
          if (c == "\\") { i++; prev = "x"; continue }
          if (ctx[sp] == "d") {
            if (c == "\"") sp--
            else if (c == "$" && substr(s, i + 1, 1) == "(") { sp++; ctx[sp] = "n"; dep[sp] = 0; i++ }
            else if (c == "`") { sp++; ctx[sp] = "b" }
            prev = c
            continue
          }
          if (ctx[sp] == "b" && c == "`") { sp--; prev = c; continue }
          if (c == "\"") { sp++; ctx[sp] = "d" }
          else if (c == "\047") { sp++; ctx[sp] = "s" }
          else if (c == "`") { sp++; ctx[sp] = "b" }
          else if (c == "(") dep[sp]++
          else if (c == ")") { if (dep[sp] > 0) dep[sp]--; else if (sp > 1) sp-- }
          else if (c == "#" && (prev == " " || prev == "\t" || prev == ";") && sp == 1) return 1
          prev = c
        }
        return (ctx[sp] == "d" || ctx[sp] == "s")
      }
      # find(re) — the first match of re in `line` whose last character is
      # code (not inside a string). Sets M_END (index after the match).
      function find(re,   off, s) {
        off = 0; s = line
        while (match(s, re)) {
          M_END = off + RSTART + RLENGTH
          if (!inq(line, M_END - 1)) return 1
          off += RSTART + RLENGTH - 1
          s = substr(s, RSTART + RLENGTH)
        }
        return 0
      }
      # built(rest) — 1 when the first word of rest is text built from a
      # value: an unquoted expansion, or a double-quoted string with one.
      function built(rest,   i, c) {
        c = substr(rest, 1, 1)
        if (c == "$") return 1
        if (c != "\"") return 0
        for (i = 2; i <= length(rest); i++) {
          c = substr(rest, i, 1)
          if (c == "\\") { i++; continue }
          if (c == "\"") return 0
          if (c == "$" || c == "`") return 1
        }
        return 1
      }
      # named(rest) — 1 when the first word of rest ends in a named *.sh.
      function named(rest,   t) {
        gsub(/\$\(dirname "[^"]*"\)/, "DIR", rest)
        gsub(/\$\(cd "[^"]*" && pwd\)/, "DIR", rest)
        t = rest
        sub(/[ \t;&|)].*$/, "", t)
        T_WORD = t
        # The script itself is not data: "$0", "${BASH_SOURCE[0]}".
        if (t == "\"$0\"" || t == "\"${BASH_SOURCE[0]}\"") return 1
        return (t ~ /\.sh["\047]*$/)
      }
      BEGIN {
        NFORMS = split("eval source-env source-data bash-c-text trap-text run-data", FORMS, " ")
        PRE = "(^|[;&|({!]|then|do|else)[ \t]*((command|builtin|time|exec)[ \t]+(-[a-z]+[ \t]+)*)*"
      }
      FNR == 1 { flush(last); last = FILENAME; above = 0; hd = ""; split("", seen_form) }
      hd != "" {
        t = $0
        if (hdstrip) sub(/^\t+/, "", t)
        if (t == hd) hd = ""
        next
      }
      /^[ \t]*#/ { above = ($0 ~ /trust-ok:[ \t]*[^ \t]/); next }
      {
        ok = above || ($0 ~ /#[ \t]*trust-ok:[ \t]*[^ \t]/)
        above = 0
        line = $0
        # A heredoc body is text, not commands: skipped up to its end word.
        h = line
        gsub(/<<</, "   ", h)
        if (match(h, /<<-?[ \t]*["\047\\]?[A-Za-z_][A-Za-z0-9_]*/) && !inq(line, RSTART)) {
          hd = substr(h, RSTART, RLENGTH)
          hdstrip = (hd ~ /^<<-/)
          sub(/^<<-?[ \t]*["\047\\]?/, "", hd)
        }
        if (ok) next
        if (find(PRE "eval[ \t]")) hit("eval")
        rest = ""
        if (find(PRE "source[ \t]+[\"\047$~\\/<A-Za-z0-9._]")) rest = substr(line, M_END - 1)
        else if (find("(^|[;&|({!]|then|do|else)[ \t]*\\.[ \t]+(\"|[$]|~|\\/[^ \t\\/]|<\\()")) { rest = substr(line, M_END - 2); sub(/^[^"$~\/<]*/, "", rest) }
        if (rest != "") {
          if (substr(rest, 1, 2) == "<(") hit("source-data")
          else if (named(rest)) { if (T_WORD ~ /ticket-env\.sh/) hit("source-env") }
          else if (T_WORD ~ /ticket-env\.sh/) hit("source-env")
          else hit("source-data")
        }
        if (find("(^|[^A-Za-z0-9_.\\/-])(bash|sh)[ \t]+((-|\\+)[A-Za-z]+[ \t]+(pipefail[ \t]+|errexit[ \t]+|nounset[ \t]+)?)*-[A-Za-z]*c[A-Za-z]*[ \t]+")) {
          if (built(substr(line, M_END))) hit("bash-c-text")
        } else if (find("(^|[^A-Za-z0-9_.\\/-])(bash|sh)[ \t]+((-|\\+)[A-Za-z]+[ \t]+(pipefail[ \t]+|errexit[ \t]+|nounset[ \t]+)?)*[\"$<]")) {
          rest = substr(line, M_END - 1)
          flags = substr(line, 1, M_END - 2)
          sub(/^.*(bash|sh)[ \t]+/, "", flags)
          # `bash -n` only parses; `--arg sh "$x"` is a jq variable name.
          if (flags !~ /(^|[ \t])-[A-Za-z]*n/ && line !~ /--arg(json)?[ \t]+(bash|sh)[ \t]/) {
            if (substr(rest, 1, 2) == "<(") hit("run-data")
            else if (substr(rest, 1, 1) != "<" && !named(rest) && built(rest)) hit("run-data")
          }
        }
        if (find("(^|[;&|({]|then|do|else)[ \t]*trap[ \t]+(--[ \t]+)?[\"$]")) {
          if (built(substr(line, M_END - 1))) hit("trap-text")
        }
      }
      END { flush(last) }
    ' "$@"
  )
}

CONTROL_FILES=""
[ ! -f "$CONTROL" ] || CONTROL_FILES=$(command grep -v -e '^#' -e '^[[:space:]]*$' "$CONTROL" || true)
_control_files() { [ -z "$CONTROL_FILES" ] || printf '%s\n' "$CONTROL_FILES"; }

# _trust_ok_counts — file<TAB>trust-ok<TAB>count for each control-list file
# that holds a `# trust-ok: <reason>` mark.
_trust_ok_counts() {
  local f n
  while IFS= read -r f; do
    [ -f "$ROOT/$f" ] || continue
    n=$(command grep -c -E '#[[:space:]]*trust-ok:[[:space:]]*[^[:space:]]' "$ROOT/$f" || true)
    [ "${n:-0}" -gt 0 ] && printf '%s\ttrust-ok\t%s\n' "$f" "$n"
  done < <(_control_files)
  return 0
}

_counts() {
  local files
  mapfile -t files < <(_files)
  {
    _scan count "${files[@]}"
    _trust_ok_counts
  } | LC_ALL=C sort
}

if [ "${1:-}" = "--counts" ]; then
  _counts
  exit 0
fi

FILTER="${1:-}"
PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_fix() {
  case "$1" in
  eval) echo "read the output as text: a plain mode on the producer and kv_read (ticket-auto-pipeline/lib/ticket-tmp.sh) with the names you need" ;;
  source-env) echo "read the names you need with ticket_env_read (ticket-auto-pipeline/lib/ticket-tmp.sh); only a worker reading its own file sources ticket-env.sh" ;;
  source-data) echo "source a script by its own name, or read the file as text (kv_read, ticket_env_read)" ;;
  bash-c-text) echo "pass values as arguments: bash -c '...\"\$1\"...' _ \"\$value\"" ;;
  trap-text) echo "write the trap in single quotes so it reads the variable when it runs: trap 'rm -f \"\$tmp\"' EXIT" ;;
  run-data) echo "run a script by its own name (bash \"\$dir/name.sh\"), or give the row a reason when the path is a looked-up script" ;;
  trust-ok) echo "a control-run script's trust-ok marks are counted: fix the site, or raise the row under an '# allow-growth: <reason>' line" ;;
  esac
}

ACTUAL=$(_counts)

test_baseline_is_well_formed() {
  [ -f "$BASELINE" ] || return 1
  local ok=1 path form count class reason
  while IFS=$'\t' read -r path form count class reason; do
    case "$path" in "" | "#"*) continue ;; esac
    case "$form" in eval | source-env | source-data | bash-c-text | trap-text | run-data | trust-ok) ;; *)
      echo "  $path: unknown form '$form'"
      ok=0
      ;;
    esac
    [[ "$count" =~ ^[1-9][0-9]*$ ]] || {
      echo "  $path $form: count '$count' is not a positive number (remove the row at zero)"
      ok=0
    }
    case "$class" in worker-only | operator | self | configured-command | lib-lookup | planner | maintainer) ;; *)
      echo "  $path $form: class '$class' is not one of worker-only, operator, self, configured-command, lib-lookup, planner, maintainer"
      ok=0
      ;;
    esac
    [ -n "$reason" ] || {
      echo "  $path $form: no reason"
      ok=0
    }
  done <"$BASELINE"
  [ "$ok" = 1 ]
}

test_counts_match_the_baseline() {
  local ok=1 path form count base files
  # More than the baseline, or not in it.
  while IFS=$'\t' read -r path form count; do
    [ -n "$path" ] || continue
    base=$(awk -F'\t' -v p="$path" -v f="$form" '$1 == p && $2 == f { print $3; exit }' "$BASELINE")
    base="${base:-0}"
    if [ "$count" -gt "$base" ]; then
      ok=0
      echo "  $path: $count of form '$form', the baseline allows $base."
      echo "    Fix: $(_fix "$form")."
      if [ "$form" = trust-ok ]; then
        command grep -n -E '#[[:space:]]*trust-ok:' "$ROOT/$path" | sed 's/^/    /'
      else
        echo "    If the text is the script's own (a saved trap, saved shell options), put"
        echo "    '# trust-ok: <reason>' on the line or on a comment line directly above it."
        _scan lines "$path" | command grep ": $form: " | sed 's/^/    /'
      fi
    elif [ "$count" -lt "$base" ]; then
      ok=0
      echo "  $path: $count of form '$form', the baseline says $base: lower the baseline"
      echo "    (scripts/no-eval-source-baseline.tsv) to $count in this change."
    fi
  done <<<"$ACTUAL"
  # In the baseline and gone from the tree.
  while IFS=$'\t' read -r path form count _; do
    case "$path" in "" | "#"*) continue ;; esac
    if ! command grep -q "^$path	$form	" <<<"$ACTUAL"; then
      ok=0
      echo "  $path: 0 of form '$form', the baseline says $count: lower the baseline"
      echo "    (remove the row from scripts/no-eval-source-baseline.tsv) in this change."
    fi
  done <"$BASELINE"
  [ "$ok" = 1 ]
}

# The baseline against the base ref's: a new row, or a count above the base
# ref's, needs `# allow-growth: <reason>` on the line directly above it.
_base_baseline() {
  if [ -n "${NO_EVAL_SOURCE_BASE_FILE:-}" ]; then
    cat "$NO_EVAL_SOURCE_BASE_FILE" 2>/dev/null
    return
  fi
  git -C "$ROOT" rev-parse --verify -q "$BASE_REF^{commit}" >/dev/null 2>&1 || return 1
  git -C "$ROOT" show "$BASE_REF:scripts/no-eval-source-baseline.tsv" 2>/dev/null
}

test_baseline_only_shrinks_against_the_base_ref() {
  local base out
  base=$(_base_baseline) || {
    echo "  SKIP: no baseline at the base ref ($BASE_REF); nothing to compare with"
    return 0
  }
  [ -n "$base" ] || {
    echo "  SKIP: the base ref's baseline is empty; nothing to compare with"
    return 0
  }
  out=$(awk -F'\t' '
    FNR == NR { if ($0 !~ /^#/ && NF >= 3) b[$1 "\t" $2] = $3 + 0; next }
    /^#/ { marked = ($0 ~ /^# allow-growth:[ \t]*[^ \t]/); next }
    NF < 3 { marked = 0; next }
    {
      k = $1 "\t" $2; was = (k in b) ? b[k] : 0
      if ($3 + 0 > was && !marked) printf "  %s: form %s is %d here and %d at the base ref.\n", $1, $2, $3, was
      marked = 0
    }
  ' <(printf '%s\n' "$base") "$BASELINE")
  [ -z "$out" ] || {
    printf '%s\n' "$out"
    echo "    The baseline only shrinks. Fix the new site, or put a line"
    echo "    '# allow-growth: <reason>' directly above the row in"
    echo "    scripts/no-eval-source-baseline.tsv, so the raise shows in review."
    return 1
  }
}

test_control_files_hold_none() {
  [ -f "$CONTROL" ] || return 1
  local ok=1 f hits n=0
  while IFS= read -r f; do
    n=$((n + 1))
    [ -f "$ROOT/$f" ] || {
      echo "  $f is on the control list (scripts/no-eval-source-control.txt) and does not exist"
      ok=0
      continue
    }
    hits=$(_scan lines "$f" | command grep -v -e ': source-data: ' -e ': run-data: ' || true)
    if [ -n "$hits" ]; then
      ok=0
      echo "  $f is run by fleetd or loaded by a script fleetd runs, and holds:"
      sed 's/^/    /' <<<"$hits"
      echo "    A control-run script reads worker-written text as text and never runs it."
      while IFS= read -r form; do
        echo "    Fix ($form): $(_fix "$form")."
      done < <(sed -E 's/^[^:]+:[0-9]+: ([a-z-]+): .*/\1/' <<<"$hits" | sort -u)
    fi
  done < <(_control_files)
  [ "$n" -ge 20 ] && [ "$ok" = 1 ]
}

test_control_files_have_lookup_rows_only() {
  local ok=1 path form count class _
  while IFS=$'\t' read -r path form count class _; do
    case "$path" in "" | "#"*) continue ;; esac
    if [ "$form" = trust-ok ]; then
      command grep -qx "$path" <<<"$CONTROL_FILES" || {
        echo "  $path has a trust-ok row and is not on the control list; only control-run scripts have one."
        ok=0
      }
      continue
    fi
    command grep -qx "$path" <<<"$CONTROL_FILES" || continue
    case "$form/$class" in source-data/lib-lookup | run-data/lib-lookup) continue ;; esac
    echo "  $path is on the control list and has a baseline row '$form' of class '$class';"
    echo "    a control-run script may have source-data and run-data rows of class lib-lookup only."
    ok=0
  done <"$BASELINE"
  [ "$ok" = 1 ]
}

# Every *.sh a helpers.tsv row names is on the control list.
test_helper_scripts_are_on_the_control_list() {
  [ -f "$HELPERS" ] || return 1
  local ok=1 n=0 name path all
  all=$(_files)
  while IFS= read -r name; do
    n=$((n + 1))
    path=$(command grep -E "(^|/)$name\$" <<<"$all" | command grep -E '^(ticket-auto-pipeline|fleet-controller)/' || true)
    [ -n "$path" ] || {
      echo "  helpers.tsv names $name, and no such script exists"
      ok=0
      continue
    }
    while IFS= read -r path; do
      command grep -qx "$path" <<<"$CONTROL_FILES" || {
        echo "  $path is started by fleetd (fleet-controller/fleetd/helpers.tsv) and is not in"
        echo "    scripts/no-eval-source-control.txt. Add it, with every script it sources or runs."
        ok=0
      }
    done <<<"$path"
  done < <(awk -F'\t' '!/^#/ && NF >= 2 { print $2 }' "$HELPERS" | command grep -o -E '[A-Za-z0-9_-]+\.sh' | sort -u)
  [ "$n" -ge 10 ] && [ "$ok" = 1 ]
}

# Scripts fleetd reaches without a helpers.tsv row: its own start script, the
# sync hooks its shared-scripts check runs, and the tracker config check the
# preamble runs.
test_named_entry_scripts_are_on_the_control_list() {
  local ok=1 f
  for f in fleet-controller/bin/fleetd-start.sh ticket-auto-pipeline/hooks/lib-sync.sh \
    ticket-auto-pipeline/hooks/sync-contract.sh fleet-controller/hooks/lib-sync.sh \
    fleet-controller/hooks/sync-contract.sh ticket-auto-pipeline/skills/ticket-flow/validate-linear-config.sh \
    ticket-planner/hooks/planner-lib-sync.sh ticket-planner/hooks/sync-contract.sh \
    grill-me/hooks/lib-sync.sh grill-me/hooks/sync-contract.sh \
    ticket-auto-pipeline/lib/auto-merge.sh; do
    command grep -qx "$f" <<<"$CONTROL_FILES" || {
      echo "  $f is not in scripts/no-eval-source-control.txt"
      ok=0
    }
  done
  [ "$ok" = 1 ]
}

# ── the scanner itself, on a small tree ──────────────────────────────────────
_T=$(mktemp -d)
trap 'rm -rf "$_T"' EXIT

_self() ( # <script text> — counts for one file in a scratch tree
  rm -rf "$_T/tree" && mkdir -p "$_T/tree/scripts"
  printf '%s\n' "$1" >"$_T/tree/scripts/x.sh"
  NO_EVAL_SOURCE_ROOT="$_T/tree" bash "${BASH_SOURCE[0]}" --counts | cut -f2,3 | tr '\t\n' '= '
)

_expect() { # <want> <script text>
  local got
  got=$(_self "$2")
  [ "$got" = "$1" ] || {
    echo "  want: $1"
    echo "  got:  $got"
    echo "  for:  ${2%%$'\n'*}"
    return 1
  }
}

# Two files with an eval on the same line number: each is counted (the
# once-per-line mark is per file).
test_scanner_counts_each_file_on_its_own() {
  rm -rf "$_T/m" && mkdir -p "$_T/m/scripts"
  printf '%s\n' 'x=1' 'eval "$a"' >"$_T/m/scripts/a.sh"
  printf '%s\n' 'y=1' 'eval "$b"' >"$_T/m/scripts/b.sh"
  local got want
  got=$(ROOT="$_T/m" _scan count scripts/a.sh scripts/b.sh)
  want=$(printf 'scripts/a.sh\teval\t1\nscripts/b.sh\teval\t1')
  [ "$got" = "$want" ] || {
    printf '  want:\n%s\n  got:\n%s\n' "$want" "$got"
    return 1
  }
}

test_scanner_finds_each_form() {
  _expect "bash-c-text=2 eval=2 source-data=2 source-env=1 " 'eval "$x"
if true; then eval "$y"; fi
source "$HOME/ticket-env.sh" TST-1
. "$file"
source <(printf x)
source "$dir/lib.sh"
. "$dir/lib.sh"
bash -c "source $lib; f"
bash -c '"'"'f "$1"'"'"' _ "$x"
bash -c "$cmd"'
}

test_scanner_finds_eval_after_a_prefix() {
  _expect "eval=6 " 'if ! eval "$a"; then :; fi
command eval "$b"
builtin eval "$c"
time eval "$d"
x=$(eval "$e")
y="$(command eval "$f")"' || return 1
  _expect "source-data=2 " '! source "$f"
builtin source "$g"'
}

test_scanner_finds_bash_c_shapes() {
  _expect "bash-c-text=7 " 'bash -ec "$cmd"
bash -lc "run $x"
bash -e -c "$cmd"
bash -o pipefail -c "$cmd"
sh -c $cmd
timeout 5 bash -c "$1"
env A=1 sh -xc "$cmd"' || return 1
  # Fixed text with values passed as arguments is not text built from a value.
  _expect "" 'bash -c '"'"'f "$1"'"'"' _ "$x"
bash -ec "echo fixed" _ "$x"
bash -c "printf \"\\\$HOME\\n\""'
}

test_scanner_finds_trap_text_and_run_data() {
  _expect "run-data=4 trap-text=2 " 'trap "rm -f $tmp" EXIT
trap "$cleanup" INT
trap '"'"'rm -f "$tmp"'"'"' EXIT
trap - EXIT
bash "$script" a b
sh $script
timeout 5 bash "$dir/$name" x
bash <(printf x)
bash "$dir/named.sh" "$x"
bash "$(dirname "$0")/named.sh"
exec bash "$0" "$@"
bash -n "$file"
jq --arg sh "$x" .
command -v bash >/dev/null'
}

test_scanner_skips_comments_and_trust_ok() {
  _expect "" '# eval "$x"
eval "$saved_trap" # trust-ok: restores the trap this function saved
# trust-ok: the options this function saved
eval "$saved_opts"
x="evaluate"; retrieval x
jq '"'"'. as $x | $x'"'"' f
echo done' || return 1
  # A bare marker with no reason does not count.
  _expect "eval=1 " 'eval "$x" # trust-ok:'
}

# An echoed message and a heredoc body are text, not commands.
test_scanner_skips_strings_and_heredocs() {
  _expect "" 'echo "next: eval \"\$x\"; source $file"
printf "%s\n" "run: bash -c \"$cmd\""
msg="then; eval $x"
echo '"'"'; source "$f"'"'"'
cat <<EOF
eval "$x"
source "$file"
bash -c "$cmd"
EOF
cat <<-'"'"'EOT'"'"'
	eval "$y"
	EOT
x=1 # then eval "$z"' || return 1
  # After the heredoc ends, and inside a command substitution, code counts.
  _expect "eval=2 " 'cat <<EOF
eval "$x"
EOF
eval "$y"
echo "got: $(eval "$z")"' || return 1
  # A here-string is not a heredoc.
  _expect "eval=1 " 'read -r a <<<"$b"
eval "$a"'
}

# The failure messages name the file, the form and the fix.
test_failure_names_file_form_and_fix() {
  rm -rf "$_T/t2" && mkdir -p "$_T/t2/scripts" "$_T/t2/fleet-controller/fleetd"
  printf 'eval "$x"\n' >"$_T/t2/scripts/new.sh"
  printf 'a=1\n' >"$_T/t2/scripts/fewer.sh"
  : >"$_T/t2/fleet-controller/fleetd/helpers.tsv"
  printf 'scripts/fewer.sh\teval\t2\tself\tr\n' >"$_T/t2/base.tsv"
  : >"$_T/t2/control.txt"
  local out
  out=$(NO_EVAL_SOURCE_ROOT="$_T/t2" NO_EVAL_SOURCE_BASELINE="$_T/t2/base.tsv" NO_EVAL_SOURCE_CONTROL="$_T/t2/control.txt" \
    bash "${BASH_SOURCE[0]}" counts 2>&1) && return 1
  command grep -q "scripts/new.sh: 1 of form 'eval', the baseline allows 0" <<<"$out" &&
    command grep -q 'Fix: read the output as text' <<<"$out" &&
    command grep -q 'scripts/new.sh:1: eval: eval' <<<"$out" &&
    command grep -q "scripts/fewer.sh: 0 of form 'eval', the baseline says 2: lower the baseline" <<<"$out"
}

# The base-ref half: a raised count and a new row fail without the mark and
# pass with it; a lowered count passes; no base ref is a skip.
_base_case() { # <base rows> <current baseline text> — runs the one test
  rm -rf "$_T/t3" && mkdir -p "$_T/t3/scripts"
  printf '%b' "$1" >"$_T/t3/base-ref.tsv"
  printf '%b' "$2" >"$_T/t3/base.tsv"
  : >"$_T/t3/control.txt"
  NO_EVAL_SOURCE_ROOT="$_T/t3" NO_EVAL_SOURCE_BASELINE="$_T/t3/base.tsv" NO_EVAL_SOURCE_CONTROL="$_T/t3/control.txt" \
    NO_EVAL_SOURCE_BASE_FILE="$_T/t3/base-ref.tsv" bash "${BASH_SOURCE[0]}" 'only shrinks' 2>&1
}

test_base_ref_check_needs_allow_growth() {
  local out base='scripts/a.sh\teval\t2\tself\tr\n'
  out=$(_base_case "$base" 'scripts/a.sh\teval\t3\tself\tr\n') && return 1
  command grep -q 'scripts/a.sh: form eval is 3 here and 2 at the base ref' <<<"$out" &&
    command grep -q "allow-growth: <reason>" <<<"$out" || return 1
  out=$(_base_case "$base" 'scripts/a.sh\teval\t2\tself\tr\nscripts/b.sh\trun-data\t1\tself\tr\n') && return 1
  command grep -q 'scripts/b.sh: form run-data is 1 here and 0 at the base ref' <<<"$out" || return 1
  # A mark with no reason, or not directly above the row, does not count.
  _base_case "$base" '# allow-growth:\nscripts/a.sh\teval\t3\tself\tr\n' >/dev/null && return 1
  _base_case "$base" '# allow-growth: moved\n# note\nscripts/a.sh\teval\t3\tself\tr\n' >/dev/null && return 1
  _base_case "$base" '# allow-growth: a second saved trap\nscripts/a.sh\teval\t3\tself\tr\n' >/dev/null || return 1
  _base_case "$base" 'scripts/a.sh\teval\t1\tself\tr\n' >/dev/null || return 1
  # No base ref at all: a skip that passes.
  rm -rf "$_T/t4" && mkdir -p "$_T/t4/scripts"
  printf 'scripts/a.sh\teval\t3\tself\tr\n' >"$_T/t4/base.tsv"
  out=$(NO_EVAL_SOURCE_ROOT="$_T/t4" NO_EVAL_SOURCE_BASELINE="$_T/t4/base.tsv" NO_EVAL_SOURCE_CONTROL=/dev/null \
    NO_EVAL_SOURCE_BASE=no-such-ref bash "${BASH_SOURCE[0]}" 'only shrinks' 2>&1) || return 1
  command grep -q 'SKIP: no baseline at the base ref' <<<"$out"
}

# A new trust-ok mark in a control-run script is a count change.
test_trust_ok_marks_in_control_files_are_counted() {
  rm -rf "$_T/t5" && mkdir -p "$_T/t5/scripts"
  printf '%s\n' '# trust-ok: saved options' 'eval "$saved"' >"$_T/t5/scripts/ctl.sh"
  printf '%s\n' 'eval "$other" # trust-ok: not a control script' >"$_T/t5/scripts/free.sh"
  printf 'scripts/ctl.sh\n' >"$_T/t5/control.txt"
  : >"$_T/t5/base.tsv"
  local out
  out=$(NO_EVAL_SOURCE_ROOT="$_T/t5" NO_EVAL_SOURCE_BASELINE="$_T/t5/base.tsv" NO_EVAL_SOURCE_CONTROL="$_T/t5/control.txt" \
    bash "${BASH_SOURCE[0]}" 'counts match' 2>&1) && return 1
  command grep -q "scripts/ctl.sh: 1 of form 'trust-ok', the baseline allows 0" <<<"$out" || return 1
  ! command grep -q 'scripts/free.sh' <<<"$out" || return 1
  printf 'scripts/ctl.sh\ttrust-ok\t1\tself\tsaved options\n' >"$_T/t5/base.tsv"
  NO_EVAL_SOURCE_ROOT="$_T/t5" NO_EVAL_SOURCE_BASELINE="$_T/t5/base.tsv" NO_EVAL_SOURCE_CONTROL="$_T/t5/control.txt" \
    bash "${BASH_SOURCE[0]}" 'counts match' >/dev/null 2>&1
}

_run "baseline is well formed" test_baseline_is_well_formed
_run "counts match the baseline (no more, no fewer)" test_counts_match_the_baseline
_run "the baseline only shrinks against the base ref" test_baseline_only_shrinks_against_the_base_ref
_run "control-run scripts hold no eval, env-file source, text-built bash -c or trap" test_control_files_hold_none
_run "control-run scripts have library-lookup rows only" test_control_files_have_lookup_rows_only
_run "every helpers.tsv script is on the control list" test_helper_scripts_are_on_the_control_list
if [ -z "${NO_EVAL_SOURCE_ROOT:-}" ]; then
  _run "fleetd's start script, the sync hooks and the config check are on the control list" test_named_entry_scripts_are_on_the_control_list
  _run "scanner finds each form" test_scanner_finds_each_form
  _run "scanner counts each file on its own" test_scanner_counts_each_file_on_its_own
  _run "scanner finds eval and source after !, command, builtin, time" test_scanner_finds_eval_after_a_prefix
  _run "scanner finds bash -ec, combined flags and an unquoted -c value" test_scanner_finds_bash_c_shapes
  _run "scanner finds trap text and a script run through a variable" test_scanner_finds_trap_text_and_run_data
  _run "scanner skips comments and trust-ok lines" test_scanner_skips_comments_and_trust_ok
  _run "scanner skips strings and heredoc bodies" test_scanner_skips_strings_and_heredocs
  _run "a failure names the file, the form and the fix" test_failure_names_file_form_and_fix
  _run "the base-ref check needs an allow-growth line" test_base_ref_check_needs_allow_growth
  _run "trust-ok marks in control-run scripts are counted" test_trust_ok_marks_in_control_files_are_counted
fi

echo ""
echo "no-eval-source: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
