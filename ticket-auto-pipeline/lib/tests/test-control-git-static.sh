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
#        - the line ends with `# git-ok: <reason>`, or sits between
#          `# git-ok-begin: <reason>` and `# git-ok-end`.
#      So a new script is a control script until someone says why it is not.
#      An exempted line is still counted: fixtures/control-git/
#      git-ok-baseline.tsv holds the number per file, and a different
#      number fails. An exemption is never silent.
#   2. control_git_legacy calls are counted per file against
#      fixtures/control-git/legacy-baseline.tsv. A higher count fails. A lower
#      count fails too, with "lower the baseline", so the file always holds
#      today's number.
#      A legacy call that must start the program (behind `timeout`, which
#      cannot run a shell function) keeps the word and ends with
#      `# legacy-git: <reason>`: it is not a finding, and it is counted as a
#      legacy call.
#   3. Both baselines are compared with the base ref (CONTROL_GIT_STATIC_BASE,
#      default origin/main), like the skill-size ratchet: a row whose count is
#      above the base ref's (or that the base ref does not have) needs a
#      `# allow-growth: <reason>` line directly above it. The line is used
#      up by that change: once the base ref holds the same count, the line
#      fails ("remove the allow-growth line"), so the next raise needs a new
#      reason. A push run on main has the base ref at HEAD itself, where every
#      raise of the last merge would look used up: that one rule is then
#      skipped with a NOTE, and the next change's run asks for the removal.
#      With no base ref, or
#      a base ref that does not hold the file yet, this part is skipped and
#      says so; then only "the file holds today's number" is enforced, and a
#      hand edit of both the code and the baseline passes.
#   4. The lists name only files that exist; a listed file with nothing to
#      exempt is reported, so the lists do not rot.
#
# What the scanner sees: the word as a command anywhere on a line (after
# `VAR=x`, `env`, `sudo`, `time`, `nice`, `coproc`, `xargs`, `-exec`,
# `timeout`, a `case` arm, in `$(...)` or backticks), with a path in front
# (/usr/bin/...), quoted or with a backslash. In a fleetd module: the word as
# a whole string (a list, a tuple, a wrapped or multi-line argument list) or
# at the start of a command string (shell=True, os.system).
# What it cannot see: the program started through a variable ("$GIT" ...),
# an array, `eval`, a here-document fed to a shell, a name built from pieces,
# the name alone between backticks, a command of the program that is not in
# the scanner's list of its commands and has no option or variable after it,
# a `command -v` result, an alias or function of another name, a Python name
# built at run time. It reads lines, not bash or Python.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-control-git-static.sh
#      CONTROL_GIT_STATIC_ROOT=<dir> ... (the self-check below uses it)

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${CONTROL_GIT_STATIC_ROOT:-$(cd "$TEST_DIR/../../.." && pwd)}"
FIX="${CONTROL_GIT_STATIC_FIXTURES:-$TEST_DIR/fixtures/control-git}"

# ── The scanner ─────────────────────────────────────────────────────────────
# _git_hits <bash|python> <findings|exempt> <file>
#   findings: prints `<line number>:<line>` for each direct command that no
#             escape covers.
#   exempt:   prints the number of such lines an escape does cover.
_git_hits() {
  awk -v lang="$1" -v mode="$2" '
    # A word that follows the program name as a command of it.
    function subcmd(w) {
      return w ~ /^(add|am|apply|bisect|blame|branch|cat-file|check-ignore|check-ref-format|checkout|cherry-pick|clean|clone|commit|config|describe|diff|diff-index|diff-tree|fetch|for-each-ref|fsck|gc|grep|hash-object|init|lfs|log|ls-files|ls-remote|ls-tree|merge|merge-base|mv|notes|pull|push|rebase|reflog|remote|reset|restore|rev-list|rev-parse|rm|show|show-ref|stash|status|submodule|switch|symbolic-ref|tag|update-index|update-ref|version|worktree)$/
    }
    # Is the text before the name the start of a command?
    function cmdpos(before) {
      sub(/[ \t\\"\047]+$/, "", before)
      if (before == "" || before ~ /[;|&({!`]$/) return 1
      return before ~ /(^|[ \t;|&(])(if|then|else|do|elif|while|until|exec|command|sudo|time|nohup|coproc|eval|env|xargs)$/
    }
    # 1 when the line starts the program somewhere: the name followed by an
    # option, a variable or one of its commands; or the name alone where a
    # command starts.
    function runs(line,   rest, done, tail, w) {
      rest = line
      done = ""
      while (match(rest, /(^|[^A-Za-z0-9_.\/-])[\\"\047]?(\/[A-Za-z0-9_.\/-]*\/)?git["\047]?([ \t;|&)`]|$)/)) {
        tail = substr(rest, RSTART + RLENGTH - 1, 1)
        tail = (tail ~ /[ \t;|&)`]/) ? tail substr(rest, RSTART + RLENGTH) : ""
        if (tail ~ /^[ \t]*($|;)/ || tail ~ /^[ \t]*[|&)`]/ && tail !~ /^[|)]/) {
          # The name alone between backticks is a word in a text.
          if (tail ~ /^`/ && substr(rest, RSTART, 1) == "`") {
          } else if (lang == "bash" && cmdpos(done substr(rest, 1, RSTART))) return 1
        } else if (tail ~ /^[ \t]/) {
          sub(/^[ \t]+/, "", tail)
          if (tail ~ /^["\047]?[-$]/) return 1
          w = tail
          sub(/[^a-z-].*$/, "", w)
          if (subcmd(w)) return 1
        }
        if (RSTART + RLENGTH > length(rest)) break
        done = done substr(rest, 1, RSTART + RLENGTH - 2)
        rest = substr(rest, RSTART + RLENGTH - 1)
      }
      return 0
    }
    function pyruns(line) {
      if (line ~ /["\047]([^"\047 ]*\/)?git["\047]/) return 1
      if (match(line, /["\047]([^"\047 ]*\/)?git /)) return runs(substr(line, RSTART + 1))
      return 0
    }
    /#[ \t]*git-ok-begin:[ \t]*[^ \t]/ { blk = 1; next }
    /#[ \t]*git-ok-end/ { blk = 0; next }
    /^[ \t]*#/ { next }
    /#[ \t]*legacy-git:[ \t]*[^ \t]/ { next }
    {
      line = $0
      ok = (line ~ /#[ \t]*git-ok:[ \t]*[^ \t]/) || blk
      sub(/[ \t]#[ \t].*$/, "", line)
      hit = (lang == "python") ? pyruns(line) : runs(line)
      if (!hit) next
      if (mode == "findings" && !ok) printf "%d:%s\n", NR, $0
      if (mode == "exempt" && ok) n++
    }
    END { if (mode == "exempt") print n + 0 }
  ' "$3"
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

# _base_copy <baseline file name> : the file as the base ref has it; rc 1 when
# there is no base ref or it does not hold the file.
_base_copy() {
  if [ -n "${CONTROL_GIT_STATIC_BASE_DIR:-}" ]; then
    [ -f "$CONTROL_GIT_STATIC_BASE_DIR/$1" ] || return 1
    cat "$CONTROL_GIT_STATIC_BASE_DIR/$1"
    return 0
  fi
  local rel="${FIX#"$REPO_ROOT"/}"
  [ "$rel" != "$FIX" ] || return 1
  git -C "$REPO_ROOT" show "${CONTROL_GIT_STATIC_BASE:-origin/main}:$rel/$1" 2>/dev/null
}

# _base_is_head : 0 when the base ref is the commit that is checked out.
_base_is_head() {
  [ -z "${CONTROL_GIT_STATIC_BASE_DIR:-}" ] || return 1
  local head base
  head=$(git -C "$REPO_ROOT" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) || return 1
  base=$(git -C "$REPO_ROOT" rev-parse --verify -q "${CONTROL_GIT_STATIC_BASE:-origin/main}^{commit}" 2>/dev/null) || return 1
  [ "$head" = "$base" ]
}

_tsv_value() { # _tsv_value <file> <path> : column 2 of the row, rc 1 when absent
  awk -F'\t' -v p="$2" '$0 !~ /^#/ && $1 == p { print $2; found = 1; exit } END { exit !found }' "$1"
}

# run_check: prints findings, returns the number of failures (capped at 250).
run_check() {
  local fails=0 f hits n base reason lang ex
  local not_control="$FIX/not-control.tsv" baseline="$FIX/legacy-baseline.tsv"
  local trustok="$FIX/git-ok-baseline.tsv"

  for f in "$not_control" "$baseline" "$trustok"; do
    if [ ! -f "$f" ]; then
      echo "FAIL missing list: $f"
      return 1
    fi
  done

  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in
    ticket-auto-pipeline/lib/control-git.sh) continue ;; # the wrapper itself
    *.py) lang=python ;;
    *) lang=bash ;;
    esac
    hits=$(_git_hits "$lang" findings "$REPO_ROOT/$f")
    ex=$(_git_hits "$lang" exempt "$REPO_ROOT/$f")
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
      echo "     For one line that is not a command: end it with '# git-ok: <reason>'."
      fails=$((fails + 1))
    fi

    # Exempted lines of a control-run script are counted, never silent.
    if ! _tsv_value "$not_control" "$f" >/dev/null; then
      if base=$(_tsv_value "$trustok" "$f"); then
        if [ "$ex" -ne "$base" ]; then
          echo "FAIL $f: $ex line(s) exempt by git-ok, git-ok-baseline.tsv says $base. Set the"
          echo "     row to $ex in this change (a higher number needs '# allow-growth: <reason>')."
          fails=$((fails + 1))
        fi
      elif [ "$ex" -gt 0 ]; then
        echo "FAIL $f: $ex line(s) exempt by git-ok and no row in git-ok-baseline.tsv."
        echo "     Add '$f<TAB>$ex' under a '# allow-growth: <reason>' line."
        fails=$((fails + 1))
      fi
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
  for f in "$not_control" "$baseline" "$trustok"; do
    while IFS=$'\t' read -r p _; do
      case "$p" in '' | '#'*) continue ;; esac
      if ! grep -qxF "$p" <<<"$scope_list"; then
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
  while IFS=$'\t' read -r p c; do
    case "$p" in '' | '#'*) continue ;; esac
    case "$c" in
    '' | *[!0-9]* | 0)
      echo "FAIL git-ok-baseline.tsv: '$p' needs a count above 0 (remove the row at 0)"
      fails=$((fails + 1))
      ;;
    esac
  done <"$trustok"

  # Against the base ref: a count may go up only under an allow-growth line.
  local bf basetext cur prev grown
  for bf in legacy-baseline.tsv git-ok-baseline.tsv; do
    if ! basetext=$(_base_copy "$bf"); then
      echo "NOTE $bf: no copy at the base ref (${CONTROL_GIT_STATIC_BASE:-origin/main}); growth against it was not checked"
      continue
    fi
    grown=$(awk -F'\t' -v basetext="$basetext" '
      BEGIN {
        n = split(basetext, rows, "\n")
        for (i = 1; i <= n; i++) { split(rows[i], c, "\t"); if (c[1] !~ /^#/ && c[1] != "") was[c[1]] = c[2] + 0 }
      }
      /^#/ { prev = $0; next }
      $1 == "" { prev = ""; next }
      {
        allowed = (prev ~ /^#[ \t]*allow-growth:/)
        if ($2 + 0 > was[$1] + 0 && prev !~ /^#[ \t]*allow-growth:[ \t]*[^ \t]/) printf "%s\t%d\t%d\tgrown\n", $1, was[$1] + 0, $2
        else if (allowed && ($1 in was) && $2 + 0 == was[$1] + 0) printf "%s\t%d\t%d\tstale\n", $1, was[$1] + 0, $2
        prev = ""
      }' "$FIX/$bf")
    while IFS=$'\t' read -r p prev cur kind; do
      [ -n "$p" ] || continue
      if [ "$kind" = stale ] && _base_is_head; then
        echo "NOTE $bf: the base ref is HEAD; the '# allow-growth:' line of '$p' is left to the next change"
        continue
      elif [ "$kind" = stale ]; then
        echo "FAIL $bf: '$p' is at $cur, as at the base ref, under an '# allow-growth:' line. That line"
        echo "     was used by the change that raised the count: remove the allow-growth line."
      else
        echo "FAIL $bf: '$p' went from $prev to $cur against the base ref. A higher count needs a"
        echo "     '# allow-growth: <reason>' line directly above the row."
      fi
      fails=$((fails + 1))
    done <<<"$grown"
  done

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
  printf '# path\tcount\n' >"$TMP/fx/git-ok-baseline.tsv"
  rm -rf "$TMP/base"
  printf '# path\treason\nticket-auto-pipeline/lib/worker.sh\truns in a worker\n' >"$TMP/fx/not-control.tsv"
}
_check() { # prints the findings; rc = number of failures
  CONTROL_GIT_STATIC_ROOT="$TMP/r" CONTROL_GIT_STATIC_FIXTURES="$TMP/fx" \
    CONTROL_GIT_STATIC_BASE_DIR="$TMP/base" bash "${BASH_SOURCE[0]}" --check-only | grep -v '^NOTE '
  return "${PIPESTATUS[0]}"
}
_expect() { # _expect <name> <want failures: 0 | 1+> <text the output must hold>
  local name="$1" want="$2" text="$3" got rc
  got=$(_check)
  rc=$?
  if { [ "$want" = 0 ] && [ "$rc" -eq 0 ]; } ||
    { [ "$want" != 0 ] && [ "$rc" -ne 0 ] && grep -qF -- "$text" <<<"$got"; }; then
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
  'done < <(git ls-files)' \
  'GIT_TRACE=1 git -C "$r" status' \
  'env LANG=C git status' \
  '/usr/bin/git -C "$r" fetch' \
  '  x) git -C "$r" gc ;;' \
  'ls | xargs -n1 git add' \
  'find . -name x -exec git add {} +' \
  'sudo git status' \
  'time git status' \
  'nice -n 5 git gc' \
  'coproc git cat-file --batch' \
  '"git" -C "$r" status' \
  '\git status' \
  'foo | git' \
  'command git "$@"'; do
  _tree
  printf '%s\n' "$planted" >>"$TMP/r/fleet-controller/lib/a.sh"
  _expect "direct git fails: $planted" 1 "git is run directly in a control-run script"
done

_tree
printf 'echo "(git init here)" # git-ok: message text\n# git-ok-begin: fixture builder\ngit init x\ngit add -A\n# git-ok-end\n' \
  >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "an escaped line with no row in the git-ok baseline fails: it is counted, not silent" 1 "exempt by git-ok and no row"
printf 'fleet-controller/lib/a.sh\t3\n' >>"$TMP/fx/git-ok-baseline.tsv"
_expect "the inline and block escapes pass once the three lines are counted" 0 ""
printf 'git status # git-ok: a real command, said so\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "one more escaped command than the count fails" 1 "git-ok-baseline.tsv says 3"

# Against the base ref.
_tree
mkdir -p "$TMP/base"
cp "$TMP/fx/legacy-baseline.tsv" "$TMP/fx/git-ok-baseline.tsv" "$TMP/base/"
_expect "baselines equal to the base ref pass" 0 ""
printf 'control_git_legacy -C "$r" push origin x\n' >>"$TMP/r/fleet-controller/lib/a.sh"
printf '# path\tcount\nfleet-controller/lib/a.sh\t2\n' >"$TMP/fx/legacy-baseline.tsv"
_expect "a raised legacy count with the baseline raised by hand fails against the base ref" 1 "went from 1 to 2"
printf '# path\tcount\n# allow-growth: one more push, owner said yes\nfleet-controller/lib/a.sh\t2\n' >"$TMP/fx/legacy-baseline.tsv"
_expect "the same raise under an allow-growth line passes" 0 ""
printf '# path\tcount\n# allow-growth:\nfleet-controller/lib/a.sh\t2\n' >"$TMP/fx/legacy-baseline.tsv"
_expect "an allow-growth line with no reason does not pass" 1 "went from 1 to 2"
# The raise has landed: the base ref now holds 2. The old line is used up.
printf '# path\tcount\n# allow-growth: one more push, owner said yes\nfleet-controller/lib/a.sh\t2\n' >"$TMP/fx/legacy-baseline.tsv"
printf '# path\tcount\nfleet-controller/lib/a.sh\t2\n' >"$TMP/base/legacy-baseline.tsv"
_expect "an allow-growth line over a count equal to the base ref fails: it was used up" 1 "remove the allow-growth line"
printf 'control_git_legacy -C "$r" push origin y\n' >>"$TMP/r/fleet-controller/lib/a.sh"
printf '# path\tcount\n# allow-growth: one more push, owner said yes\nfleet-controller/lib/a.sh\t3\n' >"$TMP/fx/legacy-baseline.tsv"
_expect "a later raise under an allow-growth line passes (a new reason is the reviewer's to ask for)" 0 ""
# The same rule for the exempt-line baseline.
_tree
mkdir -p "$TMP/base"
printf 'echo x; git status # git-ok: a real command, said so\n' >>"$TMP/r/fleet-controller/lib/a.sh"
printf '# path\tcount\nfleet-controller/lib/a.sh\t1\n' >"$TMP/fx/git-ok-baseline.tsv"
cp "$TMP/fx/legacy-baseline.tsv" "$TMP/fx/git-ok-baseline.tsv" "$TMP/base/"
_expect "an exempt-line count equal to the base ref passes" 0 ""
printf '# path\tcount\n# allow-growth: an old reason\nfleet-controller/lib/a.sh\t1\n' >"$TMP/fx/git-ok-baseline.tsv"
_expect "a used-up allow-growth line fails in the exempt-line baseline too" 1 "git-ok-baseline.tsv: 'fleet-controller/lib/a.sh' is at 1, as at the base ref"
rm -rf "$TMP/base"
out=$(CONTROL_GIT_STATIC_ROOT="$TMP/r" CONTROL_GIT_STATIC_FIXTURES="$TMP/fx" CONTROL_GIT_STATIC_BASE_DIR="$TMP/base" bash "${BASH_SOURCE[0]}" --check-only)
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^NOTE legacy-baseline.tsv: no copy at the base ref' <<<"$out"; then
  pass "with no base copy the growth check is skipped and says so"
else
  fail "no base copy" "rc=$rc out=[$out]"
fi

# The base ref is HEAD (a push run on main): only the used-up rule is skipped.
_tree
mkdir -p "$TMP/r/fx"
printf 'control_git_legacy -C "$r" push origin x\n' >>"$TMP/r/fleet-controller/lib/a.sh"
cp "$TMP/fx/"* "$TMP/r/fx/"
printf '# path\tcount\n# allow-growth: one more push, owner said yes\nfleet-controller/lib/a.sh\t2\n' >"$TMP/r/fx/legacy-baseline.tsv"
_rgit() { git -C "$TMP/r" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
_at_base() { # the check in the repository at $TMP/r, base ref `base`
  (
    unset CONTROL_GIT_STATIC_BASE_DIR
    CONTROL_GIT_STATIC_ROOT="$TMP/r" CONTROL_GIT_STATIC_FIXTURES="$TMP/r/fx" \
      CONTROL_GIT_STATIC_BASE=base bash "${BASH_SOURCE[0]}" --check-only
  )
}
_at_expect() { # _at_expect <name> <want rc: 0 | 1> <text>
  local out rc=0
  out=$(_at_base) || rc=$?
  [ "$rc" -eq 0 ] || rc=1
  if [ "$rc" = "$2" ] && grep -qF -- "$3" <<<"$out"; then
    pass "$1"
  else
    fail "$1" "rc=$rc out=[$out]"
  fi
}
_rgit init -q && _rgit add -A && _rgit commit -qm one && _rgit branch base
_at_expect "with the base ref at HEAD a used-up allow-growth line is a NOTE" 0 "NOTE legacy-baseline.tsv: the base ref is HEAD"
printf 'control_git_legacy -C "$r" push origin y\n' >>"$TMP/r/fleet-controller/lib/a.sh"
printf '# path\tcount\nfleet-controller/lib/a.sh\t3\n' >"$TMP/r/fx/legacy-baseline.tsv"
_at_expect "with the base ref at HEAD a raised count without the line still fails" 1 "went from 2 to 3"
_rgit checkout -q -- . && _rgit commit -q --allow-empty -m two
_at_expect "with the base ref behind HEAD the used-up line fails" 1 "remove the allow-growth line"
rm -rf "$TMP/r/.git" "$TMP/r/fx"

_tree
printf 'echo "this is not a git repository"\necho "the git work tree"\nfor t in jq git python3; do :; done\nx="$d/.git"\ncommand -v git >/dev/null\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "prose, a tool list, a .git path and command -v are not findings" 0 ""

_tree
printf 'timeout 5 git -C "$r" fetch origin # legacy-git: timeout needs a program\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "a marked legacy call is counted against the baseline" 1 "the baseline allows 1"
printf '# path\tcount\nfleet-controller/lib/a.sh\t2\n' >"$TMP/fx/legacy-baseline.tsv"
_expect "and passes when the baseline holds it" 0 ""

_tree
printf 'git status # git-ok:\n' >>"$TMP/r/fleet-controller/lib/a.sh"
_expect "an escape with no reason does not pass" 1 "git is run directly"

_tree
printf 'git status\n' >"$TMP/r/ticket-auto-pipeline/lib/new.sh"
_expect "a new script with git is a control script until listed" 1 "ticket-auto-pipeline/lib/new.sh"

for planted in \
  "subprocess.run(['@@', 'status'])" \
  "subprocess.run(('@@', 'status'))" \
  "subprocess.run('@@ status', shell=True)" \
  "os.system('@@ -C x fetch')" \
  "subprocess.run(['timeout', '5', '@@', 'fetch'])" \
  "        '/usr/bin/@@'," \
  '    "@@",'; do
  _tree
  printf '%s\n' "${planted//@@/git}" >>"$TMP/r/fleet-controller/fleetd/m.py"
  _expect "a fleetd module fails: ${planted//@@/git}" 1 "fleet-controller/fleetd/m.py"
done
_tree
printf "log.info('not a git repository')\n" >>"$TMP/r/fleet-controller/fleetd/m.py"
_expect "prose in a fleetd module is not a finding" 0 ""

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
