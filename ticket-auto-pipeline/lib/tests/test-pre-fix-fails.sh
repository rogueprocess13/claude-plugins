#!/usr/bin/env bash
# test-pre-fix-fails.sh — lib/pre-fix-fails.sh (openspec change
# pre-fix-fails-gate): the pre-fix tree, the verdict rules, the flag.
# -u (nounset) intentionally omitted — see test-detect-resume.sh.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PFF="$LIB_DIR/pre-fix-fails.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

unset PRE_FIX_FAILS PRE_FIX_FAILS_TIMEOUT REPOS_ROOT LOG_FILE TAP_LOG CLAUDE_LOG_FILE TICKET_ID
unset BE_SERVICES BE_TEST_RUNNER FE_TEST_CMD
export BE_TEST_CMD="bash runtests.sh"
export TICKET_TMP_DIR="$WORK/tmp"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# The stub runner. VALUE comes from src/calc.txt; every tests/*.cases line is
# "<Class> <method> <expect> [error|needs:<file>|sleep]"; expect `any` always
# passes. tests/NOREPORT means exit 0 with no report. A missing needs: file
# exits 2 with no report (a build failure).
_runner() {
  cat <<'SH'
#!/usr/bin/env bash
v=$(cat src/calc.txt)
[ -f tests/NOREPORT ] && exit 0
mkdir -p target/reports
out=target/reports/TEST-cases.xml
rc=0
body=""
for f in tests/*.cases; do
  [ -f "$f" ] || continue
  while read -r cls m exp kind; do
    [ -n "$cls" ] || continue
    case "$kind" in
    needs:*) [ -f "${kind#needs:}" ] || exit 2 ;;
    sleep) [ "$v" = 1 ] && sleep 20 ;;
    esac
    if [ "$exp" = any ] || [ "$exp" = "$v" ]; then
      body="$body<testcase classname=\"com.x.$cls\" name=\"$m\"/>"
    elif [ "$kind" = error ]; then
      body="$body<testcase classname=\"com.x.$cls\" name=\"$m\"><error message=\"boom\"/></testcase>"
      rc=1
    else
      body="$body<testcase classname=\"com.x.$cls\" name=\"$m\"><failure message=\"want $exp got $v\"/></testcase>"
      rc=1
    fi
  done <"$f"
done
printf '<testsuite>%s</testsuite>\n' "$body" >"$out"
exit $rc
SH
}

# _repo <case> — a repo at main (calc=1, one passing case) checked out on
# branch fix with the fix (calc=2) uncommitted. Prints the repo path.
_repo() {
  local r="$WORK/$1/repo"
  mkdir -p "$r/src" "$r/tests"
  git -C "$r" init -q -b main
  _runner >"$r/runtests.sh"
  echo 1 >"$r/src/calc.txt"
  echo "CalcTest existing any" >"$r/tests/Calc.cases"
  printf 'target/\n' >"$r/.gitignore"
  git -C "$r" add -A
  git -C "$r" commit -qm base
  git -C "$r" checkout -qb fix
  echo 2 >"$r/src/calc.txt"
  echo "$r"
}

# _check <repo> <name>... — the CLI's stdout.
_check() {
  local r="$1" args=() n
  shift
  for n in "$@"; do args+=(--test "$n"); done
  bash "$PFF" check CRE-1 --worktree "$r" --base-ref main --claude-md /nonexistent "${args[@]}" 2>/dev/null
}

_verdict() { sed -n 's/^PRE_FIX_VERDICT=//p' <<<"$1"; }
_reason() { sed -n 's/^PRE_FIX_REASON=//p' <<<"$1"; }

_clean_after() {
  local r="$1"
  [ ! -e "$(dirname "$r")/.pre-fix-repo" ] &&
    [ "$(git -C "$r" worktree list | wc -l)" -eq 1 ]
}

test_proved_untracked_test_file() {
  local r out st_before
  r=$(_repo proved)
  echo "CalcTest fixed 2" >"$r/tests/Fix.cases" # untracked
  st_before=$(git -C "$r" status --porcelain)
  out=$(_check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = proved ] && [ "$(_reason "$out")" = ok ] &&
    grep -q $'^PRE_FIX_TEST\tCalcTest.fixed\tfailed\tpassed$' <<<"$out" &&
    [ "$(git -C "$r" status --porcelain)" = "$st_before" ] &&
    [ "$(cat "$r/src/calc.txt")" = 2 ] && _clean_after "$r"
}

test_passes_before_fix() {
  local r out
  r=$(_repo passes)
  echo "CalcTest fixed any" >>"$r/tests/Calc.cases"
  out=$(_check "$r" 'CalcTest#fixed')
  [ "$(_verdict "$out")" = unproven ] && [ "$(_reason "$out")" = passes-before-fix ] && _clean_after "$r"
}

test_error_is_weak() {
  local r out
  r=$(_repo errored)
  echo "CalcTest fixed 2 error" >>"$r/tests/Calc.cases"
  out=$(_check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = proved-weak ] &&
    grep -q $'^PRE_FIX_TEST\tCalcTest.fixed\terrored\tpassed$' <<<"$out"
}

test_did_not_build_is_weak() {
  local r out
  r=$(_repo nobuild)
  echo helper >"$r/src/helper.txt" # production file: never copied
  echo "CalcTest fixed 2 needs:src/helper.txt" >>"$r/tests/Calc.cases"
  out=$(_check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = proved-weak ] &&
    grep -q $'^PRE_FIX_TEST\tCalcTest.fixed\tdid-not-build\tpassed$' <<<"$out"
}

test_no_report() {
  local r out
  r=$(_repo noreport)
  : >"$r/tests/NOREPORT"
  _check_rc "$r" CalcTest.fixed
  out="$OUT"
  [ "$RC" -eq 0 ] && [ "$(_verdict "$out")" = unproven ] && [ "$(_reason "$out")" = no-report ] && _clean_after "$r"
}

test_ambiguous_names() {
  local r out
  r=$(_repo ambiguous)
  printf 'CalcTest fixed 2\nOtherTest fixed 2\n' >>"$r/tests/Calc.cases"
  out=$(_check "$r" CalcTest)
  [ "$(_reason "$out")" = ambiguous-name ] || return 1
  out=$(_check "$r" fixed)
  [ "$(_reason "$out")" = ambiguous-name ] || return 1
  out=$(_check "$r" OtherTest.fixed)
  [ "$(_verdict "$out")" = proved ]
}

test_not_passing_after() {
  local r out
  r=$(_repo notafter)
  echo "CalcTest fixed 3" >>"$r/tests/Calc.cases"
  out=$(_check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = unproven ] && [ "$(_reason "$out")" = not-passing-after ]
}

test_not_run_before_fix() {
  local r out
  r=$(_repo notrun)
  echo "CalcTest fixed 2" >>"$r/tests/Calc.cases"
  out=$(_check "$r" CalcTest.missing)
  [ "$(_reason "$out")" = not-run-before-fix ]
}

test_no_test_files() {
  local r out
  r=$(_repo notests)
  out=$(_check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = unproven ] && [ "$(_reason "$out")" = no-test-files ] && _clean_after "$r"
}

test_no_named_test() {
  local r out
  r=$(_repo noname)
  echo "CalcTest fixed 2" >>"$r/tests/Calc.cases"
  out=$(_check "$r")
  [ "$(_reason "$out")" = no-named-test ]
}

test_timeout_cleans_up() {
  local r out
  r=$(_repo timeout)
  echo "CalcTest fixed 2 sleep" >>"$r/tests/Calc.cases"
  PRE_FIX_FAILS_TIMEOUT=1 _check_rc "$r" CalcTest.fixed
  out="$OUT"
  [ "$RC" -eq 0 ] && [ "$(_verdict "$out")" = unproven ] && [ "$(_reason "$out")" = timeout ] && _clean_after "$r"
}

test_off_and_unknown_values() {
  local r out err
  r=$(_repo off)
  echo "CalcTest fixed 2" >>"$r/tests/Calc.cases"
  out=$(PRE_FIX_FAILS=off _check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = skipped ] && [ "$(_reason "$out")" = off ] || return 1
  err=$(PRE_FIX_FAILS=enforce bash "$PFF" check CRE-1 --worktree "$r" --base-ref main \
    --claude-md /nonexistent --test CalcTest.fixed 2>&1 >/dev/null)
  grep -q 'PRE_FIX_FAILS=enforce is not warn or off' <<<"$err"
}

test_no_test_command() {
  local r out
  r=$(_repo nocmd)
  echo "CalcTest fixed 2" >>"$r/tests/Calc.cases"
  out=$(BE_TEST_CMD="" _check "$r" CalcTest.fixed)
  [ "$(_verdict "$out")" = skipped ] && [ "$(_reason "$out")" = no-test-command ]
}

test_meta_line() {
  local r log
  r=$(_repo meta)
  echo "CalcTest fixed 2" >>"$r/tests/Calc.cases"
  log="$WORK/meta/CRE-1-pipeline.log"
  : >"$log"
  LOG_FILE="$log" _check "$r" CalcTest.fixed >/dev/null
  grep -q '|META|pre-fix-fails|info|verdict=proved reason=ok repo=repo mode=full rc_before=1 rc_after=0 base=' "$log" &&
    grep -q 'copied=1 report=junit' "$log" &&
    [ "$(grep -c '|IMPLEMENT|' "$log")" -eq 0 ] &&
    [ "$(grep -c 'verifier-result\|gate-stop' "$log")" -eq 0 ]
}

test_copy_set_renames_and_deletes() {
  local r set
  r=$(_repo renames)
  git -C "$r" mv tests/Calc.cases tests/Calc2.cases
  echo "x" >"$r/tests/Gone.cases"
  git -C "$r" add tests/Gone.cases
  git -C "$r" commit -qm wip
  git -C "$r" rm -q tests/Gone.cases
  mkdir -p "$r/src/main/test"
  echo "y" >"$r/src/main/test/AppTest.java" # under src/main: production
  set=$(bash -c 'source "$1"; pff_copy_set "$2" "$(git -C "$2" merge-base HEAD main)"' _ "$PFF" "$r")
  [ "$set" = $'C\ttests/Calc2.cases\nD\ttests/Calc.cases' ]
}

test_test_path_rule() {
  local p bad=0
  for p in tests/a.cases src/test/java/x/A.java app/__tests__/a.js a/__mocks__/b.js test_x.py \
    pkg/conftest.py x_test.go a.test.ts a.spec.ts src/x/FooTest.java FooTests.cs BarIT.java \
    a/testdata/in.json a/fixtures/f.json a/testutil/h.go; do
    bash -c 'source "$1"; pff_is_test_path "$2"' _ "$PFF" "$p" || {
      echo "  should be a test: $p" >&2
      bad=1
    }
  done
  for p in src/main/java/x/FooTest.java src/x/Latest.java LIMIT.java Submit.js Contest.java \
    src/spec/Dsl.kt lib/runtests.sh README.md; do
    if bash -c 'source "$1"; pff_is_test_path "$2"' _ "$PFF" "$p"; then
      echo "  should not be a test: $p" >&2
      bad=1
    fi
  done
  [ "$bad" -eq 0 ]
}

test_command_forms() {
  local got
  got=$(bash -c 'source "$1"; pff_command "mvn -q test" /j/r.xml com.x.FooTest.bar "BazTest#qux"' _ "$PFF")
  [ "$got" = $'targeted\tmvn -q test -Dtest=FooTest#bar\\,BazTest#qux -Dsurefire.failIfNoSpecifiedTests=false -DfailIfNoTests=false' ] || {
    echo "  mvn: $got" >&2
    return 1
  }
  got=$(bash -c 'source "$1"; pff_command "./mvnw test" /j/r.xml bare' _ "$PFF")
  [ "$got" = $'full\t./mvnw test' ] || return 1
  got=$(bash -c 'source "$1"; pff_command "python -m pytest" /j/r.xml tests/test_a.py::test_b TestC.test_d' _ "$PFF")
  [ "$got" = $'targeted\tpython -m pytest tests/test_a.py::test_b -k test_d --junitxml=/j/r.xml' ] || {
    echo "  pytest: $got" >&2
    return 1
  }
  got=$(bash -c 'source "$1"; pff_command "npm test" /j/r.xml a.b' _ "$PFF")
  [ "$got" = $'full\tnpm test' ]
}

test_wanted() {
  local root="$WORK/wanted" d bad=0
  d="$root/.ticket-auto/initiatives/INIT-1/tickets/CRE-7/planner"
  mkdir -p "$d" "$root/.ticket-auto/initiatives/_index"
  echo INIT-1 >"$root/.ticket-auto/initiatives/_index/CRE-7.initiative"
  echo '{"type":"bug"}' >"$d/manifest.json"
  printf '# CRE-8\n\n**Labels:** Bug\n' >"$WORK/bug.md"
  [ "$(REPOS_ROOT="$root" bash "$PFF" wanted CRE-7)" = true ] || bad=1
  [ "$(REPOS_ROOT="$root" PRE_FIX_FAILS=off bash "$PFF" wanted CRE-7)" = false ] || bad=1
  [ "$(REPOS_ROOT="$root" bash "$PFF" wanted CRE-9)" = false ] || bad=1
  [ "$(bash "$PFF" wanted CRE-8 "$WORK/bug.md")" = true ] || bad=1
  [ "$(PRE_FIX_FAILS=bogus bash "$PFF" wanted CRE-8 "$WORK/bug.md" 2>/dev/null)" = true ] || bad=1
  [ "$bad" -eq 0 ]
}

test_usage() {
  local rc
  for args in "" "nope" "wanted" "wanted -x" "check" "check CRE-1" "check CRE-1 --worktree /nonexistent --base-ref main" "check CRE-1 --bogus x"; do
    rc=0
    # shellcheck disable=SC2086
    bash "$PFF" $args >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 2 ] || {
      echo "  '$args' gave $rc" >&2
      return 1
    }
  done
}

# GitHub #1008: node_modules is linked into the pre-fix tree only when the
# tree's root build does not run `npm install` itself (Maven, Gradle); such
# a root gets a copy, so npm never writes the worktree's own folder. A plain
# npm project keeps the link, and .venv is linked either way.
# _tree_links <case> <build file or ""> — prints "<node_modules> <.venv>",
# each `link`, `copy` or `none`, then `pruned` when the worktree's
# node_modules lost its file after a write in the tree's. LOG_FILE and
# PATH pass through.
_tree_links() {
  local r tree nm venv pruned=""
  r=$(_repo "$1")
  printf 'node_modules/\n.venv/\n' >>"$r/.gitignore"
  [ -z "$2" ] || echo "<project/>" >"$r/$2"
  git -C "$r" add -A
  git -C "$r" commit -qm build
  mkdir -p "$r/.venv/bin"
  if [ -n "${TL_LINKED_NM:-}" ]; then # the worktree's node_modules is a link to a shared one
    mkdir -p "$WORK/$1/shared-nm/dep"
    ln -s "$WORK/$1/shared-nm" "$r/node_modules"
  else
    mkdir -p "$r/node_modules/dep"
  fi
  echo x >"$r/node_modules/dep/index.js"
  tree="$WORK/$1/tree"
  : >"$WORK/$1/set"
  bash -c 'source "$1"; _pff_tree "$2" "$(git -C "$2" rev-parse HEAD)" "$3" "$4"' _ "$PFF" "$r" "$tree" "$WORK/$1/set"
  nm=none venv=none
  if [ -L "$tree/node_modules" ]; then
    nm=link
  elif [ -d "$tree/node_modules" ] && [ -f "$tree/node_modules/dep/index.js" ]; then
    nm=copy
    rm -rf "$tree/node_modules/dep" # what npm's prune does
    [ -f "$r/node_modules/dep/index.js" ] || pruned=" pruned"
  fi
  [ ! -L "$tree/.venv" ] || venv=link
  git -C "$r" worktree remove --force "$tree" >/dev/null 2>&1 || true
  echo "$nm $venv$pruned"
}

test_node_modules_link_only_without_jvm_build() {
  local got f
  got=$(_tree_links nm-plain "")
  [ "$got" = "link link" ] || {
    echo "  plain npm project: got $got"
    return 1
  }
  for f in pom.xml build.gradle build.gradle.kts settings.gradle settings.gradle.kts; do
    got=$(_tree_links "nm-${f//./-}" "$f")
    [ "$got" = "copy link" ] || {
      echo "  $f: got $got"
      return 1
    }
  done
}

# The worktree's node_modules is itself a link (to a shared clone's): the
# tree gets a real folder, and a prune there leaves the shared one intact.
test_node_modules_linked_source_is_copied_not_linked() {
  local got
  got=$(TL_LINKED_NM=1 _tree_links nm-linked pom.xml)
  [ "$got" = "copy link" ] || {
    echo "  got $got"
    return 1
  }
}

# A copy that fails leaves the tree with no node_modules and one log line.
test_node_modules_copy_failure_goes_on() {
  local got stub="$WORK/nm-fail-bin" log="$WORK/nm-fail.log"
  mkdir -p "$stub"
  printf '#!/bin/sh\nexit 1\n' >"$stub/cp"
  chmod +x "$stub/cp"
  : >"$log"
  got=$(PATH="$stub:$PATH" LOG_FILE="$log" _tree_links nm-fail pom.xml)
  [ "$got" = "none link" ] &&
    [ "$(grep -c '|META|pre-fix-fails|info|node_modules copy failed' "$log")" = "1" ] || {
    echo "  got $got, log: $(cat "$log")"
    return 1
  }
}

test_sourcing_sets_no_options() {
  local before after
  before=$(set +o)
  # shellcheck disable=SC1090
  source "$PFF"
  after=$(set +o)
  [ "$before" = "$after" ] && declare -f pff_check >/dev/null
}

# _check_rc <repo> <name>... — as _check, into OUT, with the exit code in RC.
_check_rc() {
  RC=0
  OUT=$(_check "$@") || RC=$?
}

# git refuses to make the pre-fix tree (here: a stub git whose `worktree add`
# leaves a half-made folder and fails; every other git call is the real one).
# The check still ends with exit 0, says unproven no-pre-fix-tree, runs no
# test, and leaves no tree behind.
test_no_pre_fix_tree_is_unproven_and_exits_0() {
  local r stub="$WORK/notree-bin" log="$WORK/notree/CRE-1-pipeline.log" st_before
  r=$(_repo notree)
  echo "CalcTest fixed 2" >"$r/tests/Fix.cases"
  mkdir -p "$stub"
  cat >"$stub/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
*" worktree add "*)
  echo "\$*" >>"$WORK/notree/add.calls"
  for a in "\$@"; do
    case "\$a" in */.pre-fix-*) mkdir -p "\$a/half" && echo x >"\$a/half/file" ;; esac
  done
  echo "fatal: could not create the working tree" >&2
  exit 128
  ;;
esac
exec "$(command -v git)" "\$@"
EOF
  chmod +x "$stub/git"
  : >"$log"
  st_before=$(git -C "$r" status --porcelain)
  PATH="$stub:$PATH" LOG_FILE="$log" _check_rc "$r" CalcTest.fixed
  [ "$RC" -eq 0 ] || {
    echo "  exit $RC, want 0" >&2
    return 1
  }
  [ "$(wc -l <"$WORK/notree/add.calls")" -eq 1 ] || return 1
  [ "$OUT" = $'PRE_FIX_VERDICT=unproven\nPRE_FIX_REASON=no-pre-fix-tree' ] || {
    echo "  stdout: $OUT" >&2
    return 1
  }
  [ "$(grep -c '|META|pre-fix-fails|info|verdict=unproven reason=no-pre-fix-tree repo=repo base=[0-9a-f]\{12\}$' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|pre-fix-fails|' "$log")" -eq 1 ] || {
    echo "  log: $(cat "$log")" >&2
    return 1
  }
  # No test ran, the half-made tree is gone, the worktree is as it was.
  [ ! -e "$r/target" ] && _clean_after "$r" &&
    [ "$(git -C "$r" status --porcelain)" = "$st_before" ] && [ "$(cat "$r/src/calc.txt")" = 2 ]
}

# "Exit 0 on any verdict": the check never fails the step that runs it.
# One row per way out of pff_check: <case> <reason> <verdict> (`ok` is the
# last one, which every judged run takes). The other ways out are in
# test_no_report and test_timeout_cleans_up, and the tree git refuses is in
# the test above; "no python3" has no case.
test_every_verdict_exits_0() {
  local row c want_reason want_verdict r bad=0
  for row in "ok ok proved" "notests no-test-files unproven" "noname no-named-test unproven" \
    "nobase no-merge-base unproven" "off off skipped" "nocmd no-test-command skipped"; do
    # shellcheck disable=SC2086 # three words
    set -- $row
    c="$1" want_reason="$2" want_verdict="$3"
    r=$(_repo "rc-$c")
    case "$c" in
    ok | noname | nobase | off | nocmd) echo "CalcTest fixed 2" >>"$r/tests/Calc.cases" ;;
    notests) ;;
    esac
    case "$c" in
    noname) _check_rc "$r" ;;
    off) PRE_FIX_FAILS=off _check_rc "$r" CalcTest.fixed ;;
    nocmd) BE_TEST_CMD="" _check_rc "$r" CalcTest.fixed ;;
    nobase)
      RC=0
      OUT=$(bash "$PFF" check CRE-1 --worktree "$r" --base-ref no-such-ref --claude-md /nonexistent \
        --test CalcTest.fixed 2>/dev/null) || RC=$?
      ;;
    *) _check_rc "$r" CalcTest.fixed ;;
    esac
    [ "$RC" -eq 0 ] && [ "$(_verdict "$OUT")" = "$want_verdict" ] && [ "$(_reason "$OUT")" = "$want_reason" ] || {
      echo "  $c: exit $RC verdict=$(_verdict "$OUT") reason=$(_reason "$OUT")" >&2
      bad=1
    }
  done
  [ "$bad" -eq 0 ]
}

for t in \
  test_proved_untracked_test_file \
  test_passes_before_fix \
  test_error_is_weak \
  test_did_not_build_is_weak \
  test_no_report \
  test_ambiguous_names \
  test_not_passing_after \
  test_not_run_before_fix \
  test_no_test_files \
  test_no_named_test \
  test_timeout_cleans_up \
  test_off_and_unknown_values \
  test_no_test_command \
  test_meta_line \
  test_copy_set_renames_and_deletes \
  test_test_path_rule \
  test_command_forms \
  test_wanted \
  test_usage \
  test_node_modules_link_only_without_jvm_build \
  test_node_modules_linked_source_is_copied_not_linked \
  test_node_modules_copy_failure_goes_on \
  test_sourcing_sets_no_options \
  test_no_pre_fix_tree_is_unproven_and_exits_0 \
  test_every_verdict_exits_0; do
  _run "$t" "$t"
done

echo ""
echo "test-pre-fix-fails.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
