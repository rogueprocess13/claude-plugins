#!/usr/bin/env bash
# test-plain-mode-diff.sh — old against new for every producer whose output a
# control-run script used to `eval` (control-trust-audit, slice S4).
#
# fixtures/plain-mode/old.txt is what the old consumers read (`eval` of the
# producer's default output), recorded by plain-mode-cases.sh from the
# scripts as they were before the plain modes existed. This test asserts, in
# the C locale and in a UTF-8 locale:
#   - the default output of today's producers still evaluates to the fixture
#     (worker-only callers keep `eval`, so it must not move);
#   - the plain output read with kv_read (or a line reader) gives the fixture.
# Then: a value with a newline (refused by the plan resolver, one line left
# out by the completeness check), a missing reader fails closed, and
# no replaced consumer reads a name only the old `eval` set.
#
# Usage: bash test-plain-mode-diff.sh [test_name_filter]
# -u (nounset) intentionally omitted (repo convention, see test-router-step.sh).
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CASES="$SCRIPT_DIR/plain-mode-cases.sh"
FIXTURE="$SCRIPT_DIR/fixtures/plain-mode/old.txt"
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

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE AUTONOMY REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION

PM_WS=$(mktemp -d)
PM_WS=$(cd "$PM_WS" && pwd -P)
trap 'rm -rf "$PM_WS"' EXIT

# A UTF-8 locale this host has, else empty (the UTF-8 cases then say so).
UTF8_LOCALE=""
for _l in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
  if locale -a 2>/dev/null | command grep -qix "$_l"; then
    UTF8_LOCALE="$_l"
    break
  fi
done
[ -n "$UTF8_LOCALE" ] || UTF8_LOCALE=$(locale -a 2>/dev/null | command grep -i 'utf-\{0,1\}8' | head -1 || true)

# _same <locale> <mode> — the generator's output equals the fixture.
_same() {
  local out="$PM_WS/out-$2-${1//[^A-Za-z0-9]/_}.txt"
  LC_ALL="$1" bash "$CASES" "$LIB_DIR" "$2" >"$out" 2>"$out.err" || {
    echo "  generator failed: $(head -3 "$out.err")"
    return 1
  }
  [ ! -s "$out.err" ] || {
    echo "  generator wrote to stderr: $(head -3 "$out.err")"
    return 1
  }
  cmp -s "$out" "$FIXTURE" || {
    echo "  differs from the fixture (first lines):"
    diff "$FIXTURE" "$out" | head -6 | sed 's/^/    /'
    return 1
  }
}

test_fixture_covers_every_producer() {
  local p
  for p in rpa rcc blast corr collect; do
    command grep -q "^$p|" "$FIXTURE" || return 1
  done
  [ "$(wc -l <"$FIXTURE")" -ge 1500 ]
}
test_default_output_c() { _same C old; }
test_plain_output_c() { _same C plain; }
# A host with no UTF-8 locale (a musl container) cannot run these two: they
# say so and pass, and the C-locale cases above still ran.
test_default_output_utf8() {
  [ -n "$UTF8_LOCALE" ] || {
    echo "  SKIP: no UTF-8 locale on this host"
    return 0
  }
  _same "$UTF8_LOCALE" old
}
test_plain_output_utf8() {
  [ -n "$UTF8_LOCALE" ] || {
    echo "  SKIP: no UTF-8 locale on this host"
    return 0
  }
  _same "$UTF8_LOCALE" plain
}

# ── a newline in a value ─────────────────────────────────────────────────────
# The plan resolver refuses (its one answer is the path). The completeness
# check leaves out the one line and keeps its status and counts.
NL_DIR="$PM_WS/nl
dir"

test_rpa_newline_refused() {
  mkdir -p "$NL_DIR/TST-1--slug" && : >"$NL_DIR/TST-1--slug/simple-fix.md"
  local rc=0 out
  # shellcheck source=../ticket-dir.sh
  out=$(source "$LIB_DIR/ticket-dir.sh" && resolve_plan_artifact --plain TST-1 --ticket-dir "$NL_DIR/TST-1--slug" 2>/dev/null) || rc=$?
  [ "$rc" = 65 ] && [ -z "$out" ] || return 1
  # The default mode still answers (its output is quoted).
  rc=0
  out=$(source "$LIB_DIR/ticket-dir.sh" && resolve_plan_artifact TST-1 --ticket-dir "$NL_DIR/TST-1--slug" 2>/dev/null) || rc=$?
  [ "$rc" = 0 ] && command grep -q '^PLAN_MODE=simple-fix$' <<<"$out"
}

test_rcc_newline_drops_only_that_line() {
  mkdir -p "$NL_DIR" && printf -- '- [x] done\n- [ ] open\n' >"$NL_DIR/tasks.md"
  local rc=0 out def drc=0 log="$PM_WS/rcc.log" n
  : >"$log"
  out=$(bash "$LIB_DIR/return-completeness-check.sh" TST-1 --plain --tasks-file "$NL_DIR/tasks.md" --log-file "$log" 2>"$PM_WS/rcc.err") || rc=$?
  def=$(bash "$LIB_DIR/return-completeness-check.sh" TST-1 --tasks-file "$NL_DIR/tasks.md" --log-file "$log" 2>/dev/null) || drc=$?
  # The default mode's exit code, and its line for every name but the path.
  [ "$rc" = "$drc" ] && [ "$rc" = 1 ] || {
    echo "  exit plain=$rc default=$drc"
    return 1
  }
  ! command grep -q '^TASKS_FILE=' <<<"$out" || return 1
  [ "$(wc -l <<<"$out")" = 9 ] || return 1 # eight names and VERIFIER_RESULT
  for n in RETURN_COMPLETENESS_STATUS UNCHECKED_COUNT TOTAL_COUNT REASON ARTIFACT_TYPE HUMAN_UNCHECKED_COUNT VERIFIER_RESULT; do
    [ "$(command grep "^$n=" <<<"$out")" = "$(command grep "^$n=" <<<"$def")" ] || {
      echo "  $n differs from the default output"
      return 1
    }
  done
  command grep -qx 'RETURN_COMPLETENESS_STATUS=incomplete' <<<"$out" &&
    command grep -qx 'UNCHECKED_COUNT=1' <<<"$out" &&
    command grep -q 'TASKS_FILE holds a newline' "$PM_WS/rcc.err" &&
    ! command grep -q "$NL_DIR" "$PM_WS/rcc.err" &&
    command grep -q '|META|verifier-result|' "$log"
}

test_plan_binding_maps_refusal_to_2() {
  local rc=0
  (
    # shellcheck source=../plan-binding.sh
    source "$LIB_DIR/plan-binding.sh" || exit 90
    set +e
    # The resolver refuses (65), as it does for a path with a newline.
    resolve_plan_artifact() { return 65; }
    _pb_resolve_one TST-1 >/dev/null 2>&1
    exit $?
  ) || rc=$?
  [ "$rc" = 2 ]
}

# ── mixed versions: the reader is missing ────────────────────────────────────
# A copy of lib whose ticket-tmp.sh is the one from before the readers.
_old_reader_lib() {
  local d="$PM_WS/lib-noreader"
  if [ ! -d "$d" ]; then
    mkdir -p "$d"
    cp -r "$LIB_DIR/." "$d/"
    rm -rf "$d/tests"
    printf '\nunset -f kv_read ticket_env_read 2>/dev/null || true\n' >>"$d/ticket-tmp.sh"
  fi
  printf '%s' "$d"
}

# shellcheck source=test-router-step.sh
ROUTER_STEP_TEST_LIB_ONLY=1 source "$SCRIPT_DIR/test-router-step.sh"

_post_spawn_implement() { # <lib dir> — a complete tasks.md; prints stdout
  _ws_new
  _case_post_impl_complete
  local out
  out=$(cd "$WS" && CLAUDE_SKILLS_LIB="$1" bash "$1/router-step.sh" post-spawn IMPLEMENT "$TID" \
    --log-file "$LOG" --repos-root "$WS/repos" 2>/dev/null) || true
  printf '%s\n' "$out"
  command grep -c 'RETURN_CHECK_UNREADABLE' "$LOG" | sed 's/^/WARN_LINES=/'
  _ws_rm
}

test_router_step_complete_with_reader() {
  local out
  out=$(_post_spawn_implement "$LIB_DIR")
  command grep -qx 'RETURN_COMPLETENESS_STATUS=complete' <<<"$out" && command grep -qx 'WARN_LINES=0' <<<"$out"
}

# A tasks.md under a path with a line break: the status and its warning are
# what they are for any other path (they were `unreadable` for a short time).
_post_spawn_implement_nl() { # <checked> <unchecked>
  _ws_new
  _return_file IMPLEMENT PASS
  _tasks "$1" "$2"
  mv "$WS/repos/app" "$WS/repos/ap
p"
  local out
  out=$(cd "$WS" && CLAUDE_SKILLS_LIB="$LIB_DIR" bash "$LIB_DIR/router-step.sh" post-spawn IMPLEMENT "$TID" \
    --log-file "$LOG" --repos-root "$WS/repos" 2>/dev/null) || true
  printf '%s\n' "$out"
  command grep -o '|META|gate-warn|info|RETURN_[A-Z_]*' "$LOG" | sed 's/^.*|/WARN=/'
  _ws_rm
}

test_router_step_newline_path_keeps_the_status() {
  local out
  out=$(_post_spawn_implement_nl 1 2)
  command grep -qx 'RETURN_COMPLETENESS_STATUS=incomplete' <<<"$out" &&
    command grep -qx 'WARN=RETURN_INCOMPLETE' <<<"$out" &&
    ! command grep -q 'UNREADABLE' <<<"$out" || {
    echo "  got: $out"
    return 1
  }
  out=$(_post_spawn_implement_nl 2 0)
  command grep -qx 'RETURN_COMPLETENESS_STATUS=complete' <<<"$out" && ! command grep -q '^WARN=' <<<"$out"
}

# A status word outside the check's four is not a status.
test_router_step_unknown_status_is_unreadable() {
  local out d="$PM_WS/lib-oddstatus" w
  mkdir -p "$d" && cp -r "$LIB_DIR/." "$d/" && rm -rf "$d/tests"
  for w in Complete 'complete ' done ok ''; do
    printf '%s\n' '#!/usr/bin/env bash' "printf 'RETURN_COMPLETENESS_STATUS=%s\n' '$w'" 'exit 0' \
      >"$d/return-completeness-check.sh"
    out=$(_post_spawn_implement "$d")
    command grep -qx 'RETURN_COMPLETENESS_STATUS=unreadable' <<<"$out" || {
      echo "  status '$w' gave: $out"
      return 1
    }
  done
}

test_router_step_reader_missing_is_not_complete() {
  local out d
  d=$(_old_reader_lib)
  out=$(_post_spawn_implement "$d")
  command grep -qx 'RETURN_COMPLETENESS_STATUS=unreadable' <<<"$out" &&
    ! command grep -q 'RETURN_COMPLETENESS_STATUS=complete' <<<"$out" &&
    command grep -qx 'WARN_LINES=1' <<<"$out"
}

# An older check that does not know --plain: no readable result, not complete.
test_router_step_old_producer_is_not_complete() {
  local out d="$PM_WS/lib-oldcheck"
  mkdir -p "$d" && cp -r "$LIB_DIR/." "$d/" && rm -rf "$d/tests"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "Usage: return-completeness-check.sh <TICKET-ID>" >&2' 'exit 2' \
    >"$d/return-completeness-check.sh"
  out=$(_post_spawn_implement "$d")
  command grep -qx 'RETURN_COMPLETENESS_STATUS=unreadable' <<<"$out" || return 1
  # …and one that answers in the old quoted form with a quoted value.
  printf '%s\n' '#!/usr/bin/env bash' "printf 'RETURN_COMPLETENESS_STATUS=%s\n' \"'complete'\"" 'exit 0' \
    >"$d/return-completeness-check.sh"
  out=$(_post_spawn_implement "$d")
  ! command grep -qx 'RETURN_COMPLETENESS_STATUS=complete' <<<"$out"
}

test_plan_binding_reader_missing_is_error() {
  local d rc=0
  d=$(_old_reader_lib)
  mkdir -p "$PM_WS/pb/TST-1--slug" && : >"$PM_WS/pb/TST-1--slug/simple-fix.md"
  (
    # shellcheck source=/dev/null
    source "$d/plan-binding.sh" || exit 90
    set +e
    cd "$PM_WS/pb" && _pb_resolve_one TST-1 >/dev/null 2>&1
    exit $?
  ) || rc=$?
  [ "$rc" = 2 ] || return 1
  # With the reader the same call resolves the plan.
  rc=0
  (
    # shellcheck source=../plan-binding.sh
    source "$LIB_DIR/plan-binding.sh" || exit 90
    set +e
    cd "$PM_WS/pb" && _pb_resolve_one TST-1 >/dev/null 2>&1
    exit $?
  ) || rc=$?
  [ "$rc" = 0 ]
}

test_plan_review_reader_missing_gives_no_path() {
  local d out
  d=$(_old_reader_lib)
  mkdir -p "$PM_WS/pr/TST-1--slug" && : >"$PM_WS/pr/TST-1--slug/simple-fix.md"
  out=$(
    # shellcheck source=/dev/null
    source "$d/plan-review.sh" >/dev/null 2>&1 || exit 0
    set +e
    cd "$PM_WS/pr" && _prv_tid=TST-1 _prv_log="" && _prv_plan_paths "$PM_WS/pr/TST-1--slug" 2>/dev/null
  ) || true
  [ -z "$out" ] || {
    echo "  printed: $out"
    return 1
  }
  # With the reader the same call names the plan.
  out=$(
    # shellcheck source=../plan-review.sh
    source "$LIB_DIR/plan-review.sh" >/dev/null 2>&1 || exit 0
    set +e
    cd "$PM_WS/pr" && _prv_tid=TST-1 _prv_log="" && _prv_plan_paths "$PM_WS/pr/TST-1--slug" 2>/dev/null
  ) || true
  command grep -q 'simple-fix.md' <<<"$out"
}

# A plan under a path with a line break is still reviewed, as it was when the
# resolver's output was evaluated: a fixed sentence stands in for the path
# and one warning line says so. Never a silent skip.
test_plan_review_newline_path_is_still_reviewed() {
  local w="$PM_WS/prnl" d out log
  d="$w/nl
dir/TST-1--slug"
  mkdir -p "$d" "$w/logs"
  printf '# fix\n' >"$d/simple-fix.md"
  printf '## Complexity\n**Score:** complex\n' >"$d/notes.md"
  log="$w/logs/TST-1-pipeline.log"
  printf '%s\n' '2026-11-10T10:00:00Z|META|schema|info|1' '2026-11-10T10:00:01Z|META|plan-review|info|router' >"$log"
  out=$(cd "$w" && bash "$LIB_DIR/plan-review.sh" prepare TST-1 --log-file "$log" --ticket-dir "$d" \
    --out "$w/logs/ins.txt" 2>/dev/null) || return 1
  command grep -qx 'PLAN_REVIEW_READY=spawn' <<<"$out" || {
    echo "  got: $out"
    return 1
  }
  command grep -q '^Plan artifact under review: (its path holds a line break' "$w/logs/ins.txt" || return 1
  [ "$(command grep -c '|META|gate-warn|warn|PLAN_PATH_NOT_ONE_LINE' "$log")" = 1 ] || return 1
  ! command grep -q '|EXEC|plan-review|skip|' "$log" || return 1
  # A second prepare adds no second warning.
  (cd "$w" && bash "$LIB_DIR/plan-review.sh" prepare TST-1 --log-file "$log" --ticket-dir "$d" \
    --out "$w/logs/ins.txt" >/dev/null 2>&1) || true
  [ "$(command grep -c 'PLAN_PATH_NOT_ONE_LINE' "$log")" = 1 ]
}

test_complexity_blast_reader_missing_fails() {
  local d rc=0 td="$PM_WS/cs"
  d=$(_old_reader_lib)
  mkdir -p "$td"
  {
    printf '# Notes\n\n## Complexity\n**Score:** simple\n**Weighted:** 0\n**Axes:** none\n**Reason:** r\n\n'
    printf '## Blast Radius\n\n| Target | Risk | d=1 (WILL BREAK) | d=2 (LIKELY AFFECTED) | Affected Flows | Edit |\n'
    printf '|---|---|---|---|---|---|\n| svc | HIGH | 5 callers | 1 | a flow | modifying |\n'
  } >"$td/notes.md"
  cp "$td/notes.md" "$td/before.md"
  bash "$d/complexity-score.sh" blast "$td" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] && cmp -s "$td/notes.md" "$td/before.md"
}

# ── leaked names: what the old eval set and the new reader does not ──────────
# router-step.sh post-spawn: TASKS_FILE UNCHECKED_ITEMS HUMAN_UNCHECKED_COUNT
# HUMAN_UNCHECKED_ITEMS VERIFIER_RESULT. plan-review.sh: PLAN_MODE.
test_no_consumer_reads_a_leaked_name() {
  local ok=1 n
  for n in TASKS_FILE UNCHECKED_ITEMS HUMAN_UNCHECKED_COUNT HUMAN_UNCHECKED_ITEMS VERIFIER_RESULT; do
    if command grep -nE "\\\$\{?$n\b" "$LIB_DIR/router-step.sh"; then
      echo "  router-step.sh reads $n, which kv_read does not set there"
      ok=0
    fi
  done
  if command grep -nE '\$\{?PLAN_MODE\b' "$LIB_DIR/plan-review.sh"; then
    echo "  plan-review.sh reads PLAN_MODE, which kv_read does not set there"
    ok=0
  fi
  [ "$ok" = 1 ]
}

# The control-run consumers hold no eval of a producer's output any more.
test_consumers_have_no_eval() {
  local f ok=1
  for f in router-step.sh plan-review.sh plan-binding.sh prescan-run.sh complexity-score.sh corrections-parse.sh; do
    if command grep -nE '^[[:space:]]*eval[[:space:]]' "$LIB_DIR/$f"; then
      echo "  $f still has an eval"
      ok=0
    fi
  done
  [ "$ok" = 1 ]
}

# corrections: the old functions print what they printed and set no global.
test_corrections_set_no_global() {
  local notes="$PM_WS/corr-notes.md" out
  printf '<!-- CORRECTIONS -->\n- fact: a\n- source: prescan\n- corrected: b\n<!-- /CORRECTIONS -->\n' >"$notes"
  out=$(
    # shellcheck source=../corrections-parse.sh
    source "$LIB_DIR/corrections-parse.sh"
    set +e
    get_corrections_by_source "$notes" prescan >/dev/null
    get_corrections "$notes" >/dev/null
    printf '%s/%s' "${CORRECTION_COUNT-unset}" "${CORRECTION_0_FACT-unset}"
  )
  [ "$out" = "unset/unset" ]
}

_run "fixture covers every producer" test_fixture_covers_every_producer
_run "default output evaluates to the fixture (C)" test_default_output_c
_run "plain output reads as the fixture (C)" test_plain_output_c
_run "default output evaluates to the fixture (UTF-8)" test_default_output_utf8
_run "plain output reads as the fixture (UTF-8)" test_plain_output_utf8
_run "newline: resolve_plan_artifact --plain refuses (65)" test_rpa_newline_refused
_run "newline: return-completeness-check --plain drops only that line" test_rcc_newline_drops_only_that_line
_run "newline: plan-binding maps the refusal to its error" test_plan_binding_maps_refusal_to_2
_run "router-step: complete with the reader" test_router_step_complete_with_reader
_run "router-step: a newline in the tasks path keeps the status" test_router_step_newline_path_keeps_the_status
_run "router-step: an unknown status word is unreadable" test_router_step_unknown_status_is_unreadable
_run "router-step: reader missing is unreadable, not complete" test_router_step_reader_missing_is_not_complete
_run "router-step: an older check is unreadable, not complete" test_router_step_old_producer_is_not_complete
_run "plan-binding: reader missing is an error" test_plan_binding_reader_missing_is_error
_run "plan-review: reader missing gives no path" test_plan_review_reader_missing_gives_no_path
_run "plan-review: a newline in the plan path is still reviewed" test_plan_review_newline_path_is_still_reviewed
_run "complexity-score blast: reader missing fails, notes untouched" test_complexity_blast_reader_missing_fails
_run "no consumer reads a name only the old eval set" test_no_consumer_reads_a_leaked_name
_run "the replaced consumers hold no eval" test_consumers_have_no_eval
_run "corrections functions set no global" test_corrections_set_no_global

echo ""
echo "plain-mode-diff: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
