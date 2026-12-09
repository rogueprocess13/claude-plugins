#!/usr/bin/env bash
# test-no-eval-source.sh — no new place where a script runs text it did not
# write (control-trust-audit, slices S4 and S5).
#
# Scans every plugin's and the repository's own *.sh files (tests, fixtures
# and evals left out) for four forms:
#
#   eval          `eval` as a command
#   source-env    `source` or `.` of the ticket env file (ticket-env.sh)
#   source-data   `source` or `.` of a path that does not end in a named
#                 *.sh file: a variable, a process substitution, a data file
#   bash-c-text   `bash -c "..."` or `sh -c "..."` whose text holds a `$`
#
# A line is not counted when it, or a comment line directly above it, holds
# `# trust-ok: <reason>`.
#
# scripts/no-eval-source-baseline.tsv holds the count per file and form. The
# baseline only shrinks: a higher count fails, and a lower count fails too
# until the baseline is lowered in the same change. A file listed in
# scripts/no-eval-source-control.txt (scripts fleetd runs, and what they
# load) may hold no eval, no source-env and no bash-c-text at all, and its
# source-data rows must be of class lib-lookup (a named library found through
# a path variable); every script named in fleet-controller/fleetd/helpers.tsv
# must be on that list.
#
# This is a drift guard over an approximate scan, not a security control:
# text that is not run is not thereby trusted.
#
# Usage: bash test-no-eval-source.sh [--counts | test_name_filter]
#   --counts   print `file<TAB>form<TAB>count` for the tree as it is
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${NO_EVAL_SOURCE_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
BASELINE="${NO_EVAL_SOURCE_BASELINE:-$ROOT/scripts/no-eval-source-baseline.tsv}"
CONTROL="${NO_EVAL_SOURCE_CONTROL:-$ROOT/scripts/no-eval-source-control.txt}"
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
        if (mode == "lines") printf "%s:%d: %s: %s\n", FILENAME, FNR, form, substr($0, 1, 160)
        else n[FILENAME "\t" form]++
      }
      function flush(f,   k, i, forms) {
        if (mode != "count" || f == "") return
        forms[1] = "eval"; forms[2] = "source-env"; forms[3] = "source-data"; forms[4] = "bash-c-text"
        for (i = 1; i <= 4; i++) {
          k = f "\t" forms[i]
          if (n[k] > 0) printf "%s\t%d\n", k, n[k]
        }
      }
      FNR == 1 { flush(last); last = FILENAME; above = 0 }
      /^[ \t]*#/ { above = ($0 ~ /trust-ok:[ \t]*[^ \t]/); next }
      {
        ok = above || ($0 ~ /#[ \t]*trust-ok:[ \t]*[^ \t]/)
        above = 0
        if (ok) next
        line = $0
        if (line ~ /(^|[;&|({]|then|do|else)[ \t]*eval[ \t]/) hit("eval")
        rest = ""
        if (match(line, /(^|[;&|({]|then|do|else)[ \t]*source[ \t]+["\047$~\/<A-Za-z0-9._]/)) rest = substr(line, RSTART + RLENGTH - 1)
        else if (match(line, /(^|[;&|({]|then|do|else)[ \t]*\.[ \t]+(["$~]|\/[^ \t\/]|<\()/)) {
          rest = substr(line, RSTART, RLENGTH)
          sub(/^.*\.[ \t]+/, "", rest)
          rest = rest substr(line, RSTART + RLENGTH)
        }
        if (rest != "") {
          # The directory of this script is not data: "$(dirname "...")/x.sh".
          gsub(/\$\(dirname "[^"]*"\)/, "DIR", rest)
          gsub(/\$\(cd "[^"]*" && pwd\)/, "DIR", rest)
          t = rest
          sub(/[ \t;&|)].*$/, "", t)
          if (substr(rest, 1, 2) == "<(") hit("source-data")
          else if (t ~ /ticket-env\.sh/) hit("source-env")
          else if (t !~ /\.sh["\047]*$/) hit("source-data")
        }
        if (match(line, /(^|[^A-Za-z0-9_.\/-])(bash|sh)[ \t]+-l?c[ \t]+"/)) {
          if (index(substr(line, RSTART + RLENGTH), "$") > 0) hit("bash-c-text")
        }
      }
      END { flush(last) }
    ' "$@"
  )
}

_counts() {
  local files
  mapfile -t files < <(_files)
  _scan count "${files[@]}"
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
  esac
}

ACTUAL=$(_counts)

test_baseline_is_well_formed() {
  [ -f "$BASELINE" ] || return 1
  local ok=1 path form count class reason
  while IFS=$'\t' read -r path form count class reason; do
    case "$path" in "" | "#"*) continue ;; esac
    case "$form" in eval | source-env | source-data | bash-c-text) ;; *)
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
      echo "    If the text is the script's own (a saved trap, saved shell options), put"
      echo "    '# trust-ok: <reason>' on the line or on a comment line directly above it."
      _scan lines "$path" | command grep ": $form: " | sed 's/^/    /'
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

CONTROL_FILES=""
[ ! -f "$CONTROL" ] || CONTROL_FILES=$(command grep -v -e '^#' -e '^[[:space:]]*$' "$CONTROL" || true)
_control_files() { [ -z "$CONTROL_FILES" ] || printf '%s\n' "$CONTROL_FILES"; }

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
    hits=$(_scan lines "$f" | command grep -v ': source-data: ' || true)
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
    command grep -qx "$path" <<<"$CONTROL_FILES" || continue
    if [ "$form" != source-data ] || [ "$class" != lib-lookup ]; then
      echo "  $path is on the control list and has a baseline row '$form' of class '$class';"
      echo "    a control-run script may have source-data rows of class lib-lookup only."
      ok=0
    fi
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

# ── the scanner itself, on a small tree ──────────────────────────────────────
_T=$(mktemp -d)
trap 'rm -rf "$_T"' EXIT

_self() ( # <script text> — counts for one file in a scratch tree
  rm -rf "$_T/tree" && mkdir -p "$_T/tree/scripts"
  printf '%s\n' "$1" >"$_T/tree/scripts/x.sh"
  NO_EVAL_SOURCE_ROOT="$_T/tree" bash "${BASH_SOURCE[0]}" --counts | cut -f2,3 | tr '\t\n' '= '
)

test_scanner_finds_each_form() {
  local got
  got=$(_self 'eval "$x"
if true; then eval "$y"; fi
source "$HOME/ticket-env.sh" TST-1
. "$file"
source <(printf x)
source "$dir/lib.sh"
. "$dir/lib.sh"
bash -c "source $lib; f"
bash -c '"'"'f "$1"'"'"' _ "$x"
bash -c "$cmd"')
  [ "$got" = "eval=2 source-env=1 source-data=2 bash-c-text=2 " ] || {
    echo "  got: $got"
    return 1
  }
}

test_scanner_skips_comments_and_trust_ok() {
  local got
  got=$(_self '# eval "$x"
eval "$saved_trap" # trust-ok: restores the trap this function saved
# trust-ok: the options this function saved
eval "$saved_opts"
x="evaluate"; retrieval x
jq '"'"'. as $x | $x'"'"' f
echo done')
  [ -z "$got" ] || {
    echo "  got: $got"
    return 1
  }
  # A bare marker with no reason does not count.
  got=$(_self 'eval "$x" # trust-ok:')
  [ "$got" = "eval=1 " ]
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

_run "baseline is well formed" test_baseline_is_well_formed
_run "counts match the baseline (no more, no fewer)" test_counts_match_the_baseline
_run "control-run scripts hold no eval, env-file source or text-built bash -c" test_control_files_hold_none
_run "control-run scripts have library-lookup rows only" test_control_files_have_lookup_rows_only
_run "every helpers.tsv script is on the control list" test_helper_scripts_are_on_the_control_list
if [ -z "${NO_EVAL_SOURCE_ROOT:-}" ]; then
  _run "scanner finds each form" test_scanner_finds_each_form
  _run "scanner skips comments and trust-ok lines" test_scanner_skips_comments_and_trust_ok
  _run "a failure names the file, the form and the fix" test_failure_names_file_form_and_fix
fi

echo ""
echo "no-eval-source: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
