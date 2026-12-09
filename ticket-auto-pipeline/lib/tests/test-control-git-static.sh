#!/usr/bin/env bash
# test-control-git-static.sh — no new control-side git outside the two names
# of lib/control-git.sh (control-trust-audit, slice S8, T82).
#
# Scope: every script of fleet-controller (lib/, bin/, hooks/, fleetd/*.py)
# and ticket-auto-pipeline (lib/, skills/, hooks/), tests left out.
#
#   1. A script in scope that runs `git` directly fails, unless
#        - the file is listed in fixtures/control-git/not-control.tsv with a
#          reason (it runs in a worker, or in a person's own terminal), or
#        - the line ends with `# trust-ok: <reason>`, or sits between
#          `# trust-ok-begin: <reason>` and `# trust-ok-end`.
#      So a new script is a control script until someone says why it is not.
#   2. control_git_legacy calls are counted per file against
#      fixtures/control-git/legacy-baseline.tsv. A higher count fails. A lower
#      count fails too, with "lower the baseline", so the file always holds
#      today's number and may only shrink.
#      A legacy call that must start git as a program (behind `timeout`,
#      which cannot run a shell function) keeps the word git and ends with
#      `# legacy-git: <reason>`: it is not a finding, and it is counted as a
#      legacy call.
#   3. Both lists name only files that exist; a listed file with nothing to
#      exempt is reported, so the lists do not rot.
#
# What it cannot see: git started through a variable ("$GIT" ...), an array
# or `eval`; a command inside a quoted string handed to `bash -c`. It reads
# lines, not bash.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-control-git-static.sh
#      CONTROL_GIT_STATIC_ROOT=<dir> ... (the self-check below uses it)

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${CONTROL_GIT_STATIC_ROOT:-$(cd "$TEST_DIR/../../.." && pwd)}"
FIX="${CONTROL_GIT_STATIC_FIXTURES:-$TEST_DIR/fixtures/control-git}"

# ── The scanner ─────────────────────────────────────────────────────────────
# Prints `<line number>:<line>` for each direct git command in a bash file.
_bare_git_bash() {
  awk '
    function report() { printf "%d:%s\n", NR, $0 }
    /#[ \t]*trust-ok-begin:[ \t]*[^ \t]/ { skip = 1; next }
    /#[ \t]*trust-ok-end/ { skip = 0; next }
    skip { next }
    /^[ \t]*#/ { next }
    /#[ \t]*trust-ok:[ \t]*[^ \t]/ { next }
    /#[ \t]*legacy-git:[ \t]*[^ \t]/ { next }
    {
      line = $0
      if (line ~ /(^[ \t]*|[;&|(!{`][ \t]*|\$\([ \t]*)git([ \t]|$)/) { report(); next }
      if (line ~ /(^|[ \t;(])(if|then|else|do|elif|while|until|exec|command|xargs|env|nice|nohup)[ \t]+(![ \t]+)?git([ \t]|$)/) { report(); next }
      if (line ~ /(^|[ \t;(])timeout[ \t][^|;&]*[ \t]git([ \t]|$)/) { report(); next }
    }
  ' "$1"
}

# The same for a fleetd Python module: `git` as a program name in a list.
_bare_git_python() {
  awk '
    /#[ \t]*trust-ok:[ \t]*[^ \t]/ { next }
    /^[ \t]*#/ { next }
    /\[[ \t]*["\047]git["\047]/ { printf "%d:%s\n", NR, $0 }
  ' "$1"
}

_legacy_count() {
  awk '
    /^[ \t]*#/ { next }
    /control_git_legacy\(\)/ { next }
    /#[ \t]*legacy-git:[ \t]*[^ \t]/ { n++; next }
    /(^|[^A-Za-z0-9_])control_git_legacy([ \t]|$)/ { n++ }
    END { print n + 0 }
  ' "$1"
}

_scope() {
  (
    cd "$REPO_ROOT" || exit 1
    {
      find fleet-controller/lib fleet-controller/bin fleet-controller/hooks \
        ticket-auto-pipeline/lib ticket-auto-pipeline/skills ticket-auto-pipeline/hooks \
        -type f -name '*.sh' 2>/dev/null
      find fleet-controller/fleetd -maxdepth 1 -type f -name '*.py' 2>/dev/null
    } | grep -v '/tests/' | LC_ALL=C sort
  )
}

_tsv_value() { # _tsv_value <file> <path> : column 2 of the row, rc 1 when absent
  awk -F'\t' -v p="$2" '$0 !~ /^#/ && $1 == p { print $2; found = 1; exit } END { exit !found }' "$1"
}

# run_check: prints findings, returns the number of failures (capped at 250).
run_check() {
  local fails=0 f hits n base reason
  local not_control="$FIX/not-control.tsv" baseline="$FIX/legacy-baseline.tsv"

  for f in "$not_control" "$baseline"; do
    if [ ! -f "$f" ]; then
      echo "FAIL missing list: $f"
      return 1
    fi
  done

  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in
    ticket-auto-pipeline/lib/control-git.sh) continue ;; # the wrapper itself
    *.py) hits=$(_bare_git_python "$REPO_ROOT/$f") ;;
    *) hits=$(_bare_git_bash "$REPO_ROOT/$f") ;;
    esac
    if reason=$(_tsv_value "$not_control" "$f"); then
      if [ -z "$reason" ]; then
        echo "FAIL $f: listed in not-control.tsv with no reason"
        fails=$((fails + 1))
      fi
      if [ -z "$hits" ]; then
        echo "FAIL $f: listed in not-control.tsv but runs no git directly; remove the row"
        fails=$((fails + 1))
      fi
      if _tsv_value "$baseline" "$f" >/dev/null; then
        echo "FAIL $f: in both lists; a control script cannot also be exempt"
        fails=$((fails + 1))
      fi
    elif [ -n "$hits" ]; then
      echo "FAIL $f: git is run directly in a control-run script:"
      printf '%s\n' "$hits" | sed 's/^/       /'
      echo "     Use control_git <repo> <read-only command> (lib/control-git.sh). A write or"
      echo "     network call that already exists goes through control_git_legacy and the"
      echo "     baseline; a new one is not added here. If this script never runs as"
      echo "     control, add it to fixtures/control-git/not-control.tsv with the reason."
      echo "     For one line that is not a command: end it with '# trust-ok: <reason>'."
      fails=$((fails + 1))
    fi

    case "$f" in *.py) continue ;; esac
    n=$(_legacy_count "$REPO_ROOT/$f")
    if base=$(_tsv_value "$baseline" "$f"); then
      if [ "$n" -gt "$base" ]; then
        echo "FAIL $f: $n control_git_legacy calls, the baseline allows $base. A new control-side"
        echo "     write or network git call is not added; see docs/control-trust-debt.md."
        fails=$((fails + 1))
      elif [ "$n" -lt "$base" ]; then
        echo "FAIL $f: $n control_git_legacy calls, the baseline says $base: lower the baseline"
        echo "     (fixtures/control-git/legacy-baseline.tsv) to $n in this change."
        fails=$((fails + 1))
      fi
    elif [ "$n" -gt 0 ]; then
      echo "FAIL $f: $n control_git_legacy calls and no baseline row. A new control-side write"
      echo "     or network git call is not added; see docs/control-trust-debt.md."
      fails=$((fails + 1))
    fi
  done < <(_scope)

  # Rows that name no file in scope.
  local scope_list
  scope_list=$(_scope)
  for f in "$not_control" "$baseline"; do
    while IFS=$'\t' read -r p _; do
      case "$p" in '' | '#'*) continue ;; esac
      if ! printf '%s\n' "$scope_list" | grep -qxF "$p"; then
        echo "FAIL $(basename "$f"): '$p' is not a script in scope; remove the row"
        fails=$((fails + 1))
      fi
    done <"$f"
  done
  while IFS=$'\t' read -r p c; do
    case "$p" in '' | '#'*) continue ;; esac
    case "$c" in
    '' | *[!0-9]* | 0)
      echo "FAIL legacy-baseline.tsv: '$p' needs a count above 0 (remove the row at 0)"
      fails=$((fails + 1))
      ;;
    esac
  done <"$baseline"

  [ "$fails" -le 250 ] || fails=250
  return "$fails"
}

if [ "${1:-}" = "--check-only" ]; then
  run_check
  exit $?
fi

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}

echo "1. the repository"
out=$(run_check)
rc=$?
if [ "$rc" -eq 0 ]; then
  total=$(awk -F'\t' '$0 !~ /^#/ && NF >= 2 { s += $2 } END { print s + 0 }' "$FIX/legacy-baseline.tsv")
  exempt=$(grep -c -v -e '^#' -e '^$' "$FIX/not-control.tsv")
  pass "no direct git in a control-run script; control_git_legacy calls equal the baseline (total $total); $exempt scripts exempt with a reason"
else
  printf '%s\n' "$out"
  fail "repository" "$rc finding(s) above"
fi

# ── 2. The check itself, against a small planted tree ──────────────────────
echo "2. the check catches what it claims to"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
_tree() {
  rm -rf "$TMP/r" "$TMP/fx"
  mkdir -p "$TMP/r/fleet-controller/lib" "$TMP/r/fleet-controller/fleetd" \
    "$TMP/r/ticket-auto-pipeline/lib/tests" "$TMP/fx"
  printf '#!/usr/bin/env bash\ncontrol_git "$r" rev-parse HEAD\ncontrol_git_legacy -C "$r" fetch origin\n# git in a comment\necho "not a git repository"\n' \
    >"$TMP/r/fleet-controller/lib/a.sh"
  printf '#!/usr/bin/env bash\ngit -C "$r" status\n' >"$TMP/r/ticket-auto-pipeline/lib/worker.sh"
  printf 'git status\n' >"$TMP/r/ticket-auto-pipeline/lib/tests/t.sh"
  printf 'import subprocess\n' >"$TMP/r/fleet-controller/fleetd/m.py"
  printf '# path\tcount\nfleet-controller/lib/a.sh\t1\n' >"$TMP/fx/legacy-baseline.tsv"
  printf '# path\treason\nticket-auto-pipeline/lib/worker.sh\truns in a worker\n' >"$TMP/fx/not-control.tsv"
}
_check() { # prints the findings; rc = number of failures
  CONTROL_GIT_STATIC_ROOT="$TMP/r" CONTROL_GIT_STATIC_FIXTURES="$TMP/fx" \
    bash "${BASH_SOURCE[0]}" --check-only
}
_expect() { # _expect <name> <want failures: 0 | 1+> <text the output must hold>
  local name="$1" want="$2" text="$3" got rc
  got=$(_check)
  rc=$?
  if { [ "$want" = 0 ] && [ "$rc" -eq 0 ]; } ||
    { [ "$want" != 0 ] && [ "$rc" -ne 0 ] && printf '%s' "$got" | grep -qF -- "$text"; }; then
    pass "$name"
  else
    fail "$name" "rc=$rc out=[$got]"
  fi
}

_tree
_expect "a clean tree passes (comment, message text, tests and an exempt file are not findings)" 0 ""

for planted in \
  'git -C "$r" push origin main' \
  '  git fetch' \
  'x=$(git -C "$r" rev-parse HEAD)' \
  'if ! git -C "$r" diff --quiet; then :; fi' \
  'true && git status' \
  'foo | git hash-object --stdin' \
  'timeout -k 2 5 git -C "$r" ls-remote' \
  'x=`git status`' \
  'exec git status' \
  'done < <(git ls-files)'; do
  _tree
  printf '%s\n' "$planted" >>"$TMP/r/fleet-controller/lib/a.sh"
  _expect "direct git fails: $planted" 1 "git is run directly in a control-run script"
done

_tree
printf 'echo "(git init here)" # trust-ok: message text\n# trust-ok-begin: fixture builder\ngit init x\ngit add -A\n# trust-ok-end\n' \
  >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "the inline and block escapes pass" 0 ""

_tree
printf 'timeout 5 git -C "$r" fetch origin # legacy-git: timeout needs a program\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "a marked legacy call is counted against the baseline" 1 "the baseline allows 1"
printf '# path\tcount\nfleet-controller/lib/a.sh\t2\n' >"$TMP/fx/legacy-baseline.tsv"
_expect "and passes when the baseline holds it" 0 ""

_tree
printf 'git status # trust-ok:\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "an escape with no reason does not pass" 1 "git is run directly"

_tree
printf 'git status\n' >"$TMP/r/ticket-auto-pipeline/lib/new.sh"
_expect "a new script with git is a control script until listed" 1 "ticket-auto-pipeline/lib/new.sh"

_tree
printf "subprocess.run(['git', 'status'])\n" >>"$TMP/r/fleet-controller/fleetd/m.py"
_expect "git in a fleetd module fails" 1 "fleet-controller/fleetd/m.py"

_tree
printf 'control_git_legacy -C "$r" push origin x\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "one more legacy call than the baseline fails" 1 "the baseline allows 1"

_tree
printf '#!/usr/bin/env bash\ncontrol_git "$r" rev-parse HEAD\n' >"$TMP/r/fleet-controller/lib/a.sh"
_expect "one fewer legacy call fails with 'lower the baseline'" 1 "lower the baseline"

_tree
printf '#!/usr/bin/env bash\ncontrol_git_legacy -C "$r" fetch\n' >"$TMP/r/fleet-controller/lib/b.sh"
_expect "a legacy call in a file with no baseline row fails" 1 "no baseline row"

_tree
printf '#!/usr/bin/env bash\ntrue\n' >"$TMP/r/ticket-auto-pipeline/lib/worker.sh"
_expect "an exempt file that runs no git must leave the list" 1 "remove the row"

_tree
printf 'fleet-controller/lib/gone.sh\tworker\n' >>"$TMP/fx/not-control.tsv"
_expect "a row for a file that is gone fails" 1 "not a script in scope"

_tree
printf '# path\treason\nticket-auto-pipeline/lib/worker.sh\t\n' >"$TMP/fx/not-control.tsv"
_expect "an exemption with no reason fails" 1 "with no reason"

echo ""
echo "control-git-static: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
