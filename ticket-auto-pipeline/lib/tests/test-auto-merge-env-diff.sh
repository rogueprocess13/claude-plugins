#!/usr/bin/env bash
# test-auto-merge-env-diff.sh — auto-merge.sh reads the ticket env file as
# text; old (the file is sourced) against new, on the same inputs
# (control-trust-audit, slice S5).
#
# fixtures/auto-merge-env/old.txt was recorded by auto-merge-env-cases.sh
# from the scripts that sourced the file: for every plain row of the
# merge-rule table and six env-file variants, auto-merge.sh's dry-run result,
# its log lines, its gh calls, what the gh child saw, and
# merge_blocked_reason after the file was read. Today's scripts must print
# the same. Then the cases the old reader could not have: nothing in the file
# runs, an unlisted name is not exported, and every "cannot read" is a skip.
#
# Usage: bash test-auto-merge-env-diff.sh [test_name_filter]
# -u (nounset) intentionally omitted (repo convention).
set -eo pipefail
# Control facts (slice 5) change the merge and the sweep; these cases are flag-off.
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
AM="$LIB_DIR/auto-merge.sh"
CASES="$SCRIPT_DIR/auto-merge-env-cases.sh"
FIXTURE="$SCRIPT_DIR/fixtures/auto-merge-env/old.txt"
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

unset LOG_FILE TAP_LOG HB_LOG_FILE AUTONOMY MERGE_POLICY INTEGRATION_BRANCH COMPLEXITY REPOS_ROOT \
  UAT_URL BASE_BRANCH TICKET_BRANCH UAT_POLICY FLEET_WORKER_PID FLEET_GENERATION \
  TICKET_TMP_DIR TICKET_TMP_OWNER_UID TICKET_TMP_GROUP_GID

TOP=$(mktemp -d)
trap 'rm -rf "$TOP"' EXIT
export AUTO_MERGE_CHECKS_WAIT_SEC=0

# ── old against new over the merge-rule table ────────────────────────────────
# merge-at-reviewed-commit (pipeline 0.226.0) changed auto-merge.sh's gh
# calls, not what it reads from the env file: the one head read became the
# head, its commit and its base, and CI is read before the merge. _recorded
# applies exactly that to the recorded file; every other line (exit code,
# output, log lines, what gh saw, merge_blocked_reason) is compared as it
# was recorded.
#
# One more difference, in what the rule answers and not in what is read: with
# an empty AUTONOMY (the `empty-over-env` variant) and a log that records
# `manual` (table rows 6, 7, 8, 23, 24 and 27), merge_blocked_reason now
# judges the log's mode. The run was a skip before and is one now; the
# reason and the skip line name the mode.
_recorded() {
  local manual='pipeline autonomy=manual requires human merge' rows='(6|7|8|23|24|27)'
  sed -E -e 's/^(am\|[^|]*\|[^|]*\|gh\|)pr view 12 --json headRefName --jq \.headRefName$/\1pr view 12 --json headRefName,headRefOid,baseRefName\n\1pr checks 12 --json name,state,bucket/' \
    -e "s/^(am\\|${rows}\\|empty-over-env\\|out\\|AUTO_MERGE_REASON=)autonomy=unset\$/\\1${manual}/" \
    -e "s/^(am\\|${rows}\\|empty-over-env\\|log\\|)\$/\\1META|pr-auto-merge|skip|MERGE_AUTHORIZATION: ${manual}/" \
    -e "s/^(mbr\\|${rows}\\|empty-over-env\\|reason=).*\$/\\1${manual}/" "$FIXTURE"
}
test_same_as_sourcing_the_file() {
  local out="$TOP/new.txt"
  bash "$CASES" "$LIB_DIR" new >"$out" 2>"$out.err" || return 1
  cmp -s "$out" <(_recorded) || {
    echo "  differs from the recorded old behaviour (first lines):"
    diff <(_recorded) "$out" | head -8 | sed 's/^/    /'
    return 1
  }
}

test_fixture_has_merges_and_skips() {
  [ "$(command grep -c '^am|.*|rc|0$' "$FIXTURE")" -ge 10 ] &&
    [ "$(command grep -c '^am|.*|rc|3$' "$FIXTURE")" -ge 50 ] &&
    command grep -q '^mbr|.*|policy|reason=epic Branch Directive Merge Policy: manual' "$FIXTURE" &&
    ! command grep -q 'READ_FAILED' "$FIXTURE"
}

# ── the name list ────────────────────────────────────────────────────────────
# Every function here takes the lib dir it scans, so the self-check below can
# run the same check over a changed copy.
_am_names() { sed -n 's/^_AM_ENV_NAMES="\(.*\)"$/\1/p' "${1:-$LIB_DIR}/auto-merge.sh"; }
_written_names() { sed -n 's/^[[:space:]]*_spawn_env_line \([A-Z_][A-Z0-9_]*\) .*/\1/p' "${1:-$LIB_DIR}/spawn-helper.sh" | sort -u; }

# Files auto-merge.sh reaches over source and bash edges that name a *.sh.
_closure() { # [lib dir]
  local LIB_DIR="${1:-$LIB_DIR}"
  # The first key is set by assignment: shfmt rewrites a name with a dash
  # inside an array literal's brackets as arithmetic.
  local -A seen=()
  local q=("auto-merge.sh") i=0 f b body
  seen["auto-merge.sh"]=1
  while [ "$i" -lt "${#q[@]}" ]; do
    f="${q[$i]}"
    i=$((i + 1))
    [ -f "$LIB_DIR/$f" ] || continue
    body=$(sed -E '/^[[:space:]]*#/d' "$LIB_DIR/$f")
    while IFS= read -r b; do
      [ -n "$b" ] && [ -z "${seen["$b"]:-}" ] && [ -f "$LIB_DIR/$b" ] || continue
      if command grep -q -E "(source|bash|_source_if_missing|_resolve_lib|^[[:space:]]*\.)[^#]*$b" <<<"$body"; then
        seen["$b"]=1
        q+=("$b")
      fi
    done < <(command grep -o -E '[A-Za-z0-9_-]+\.sh' <<<"$body" | sort -u)
  done
  printf '%s\n' "${!seen[@]}" | sort
}

# _coverage_check <lib dir> — every name spawn_write_env writes and a file of
# the closure reads is in _AM_ENV_NAMES.
_coverage_check() {
  local LIB_DIR="$1"
  local names closure n f ok=1 count=0
  names=" $(_am_names "$LIB_DIR") "
  closure=$(_closure "$LIB_DIR")
  # The closure must hold the script itself, the rule and the reader, or the
  # scan proves nothing.
  for f in auto-merge.sh branch-resolve.sh ticket-tmp.sh phase-route.sh autonomy.sh; do
    command grep -qx "$f" <<<"$closure" || {
      echo "  closure does not hold $f"
      return 1
    }
  done
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    count=$((count + 1))
    case "$names" in *" $n "*) continue ;; esac
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      if sed -E '/^[[:space:]]*#/d' "$LIB_DIR/$f" | command grep -q -E "\\\$\\{?$n([^A-Za-z0-9_]|\$)"; then
        echo "  $f reads $n, which spawn_write_env writes and _AM_ENV_NAMES (auto-merge.sh) does not list."
        echo "  Add $n to _AM_ENV_NAMES, or auto-merge.sh will run $f without the env file's value."
        ok=0
      fi
    done <<<"$closure"
  done < <(_written_names "$LIB_DIR")
  [ "$count" -ge 20 ] && [ "$ok" = 1 ]
}

test_list_covers_every_name_the_closure_reads() { _coverage_check "$LIB_DIR"; }

# The check must fail when it should: a copy whose auto-merge.sh (and, apart,
# whose rule file) reads a name the writer writes and the list does not hold.
_unlisted_written_name() {
  local n names
  names=" $(_am_names) "
  while IFS= read -r n; do
    case "$names" in *" $n "*) continue ;; esac
    if ! command grep -rqE "\\\$\\{?$n([^A-Za-z0-9_]|\$)" "$LIB_DIR/auto-merge.sh" "$LIB_DIR/branch-resolve.sh"; then
      printf '%s' "$n"
      return 0
    fi
  done < <(_written_names)
  return 1
}

test_coverage_check_fails_on_an_unlisted_read() {
  local d="$TOP/lib-mutant" n f out
  n=$(_unlisted_written_name) || {
    echo "  no unlisted written name to plant"
    return 1
  }
  for f in auto-merge.sh branch-resolve.sh; do
    rm -rf "$d" && mkdir -p "$d" && cp -r "$LIB_DIR/." "$d/" && rm -rf "$d/tests"
    # The unchanged copy passes, so a failure below is the planted line's.
    _coverage_check "$d" >/dev/null || {
      echo "  the unchanged copy fails the check"
      return 1
    }
    printf '\n_planted_read() { printf "%%s" "${%s:-}"; }\n' "$n" >>"$d/$f"
    if out=$(_coverage_check "$d"); then
      echo "  a read of $n planted in $f was not found"
      return 1
    fi
    command grep -q "$f reads $n" <<<"$out" || {
      echo "  failed for another reason: $out"
      return 1
    }
  done
}

# A listed value that is not valid UTF-8 is read as `source` read it, in the
# C locale and in a UTF-8 locale: the merge decision does not change.
test_bytes_that_are_not_utf8_do_not_change_the_decision() {
  local loc u=""
  for loc in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    if locale -a 2>/dev/null | command grep -qix "$loc"; then
      u="$loc"
      break
    fi
  done
  [ -n "$u" ] || echo "  SKIP (UTF-8 half): no UTF-8 locale on this host"
  for loc in C $u; do
    _setup
    printf 'export UAT_URL="http://uat.example/\xff\xfe"\nexport REPOS_ROOT="%s/r\xc3"\n' "$_ws" >>"$_ws/env.sh"
    # The root must exist: a configured REPOS_ROOT that is missing blocks
    # the merge (assumed-question.sh merge-check, 0.227.0).
    mkdir -p "$(printf '%s/r\xc3' "$_ws")"
    LC_ALL="$loc" _am
    _would_merge || {
      echo "  $loc: rc=$_rc out=$_out"
      return 1
    }
    # The gate's implement mode finds its log through a path with such bytes.
    local tmp="$_ws/tmp" d out
    d="$_ws/l"$'\xff\xfe'"g"
    mkdir -m 700 "$tmp" && mkdir -p "$d" && cp "$_ws/log" "$d/log"
    printf 'export TAP_LOG="%s/log"\n' "$d" >"$tmp/ticket-auto-TST-2-env.sh"
    chmod 600 "$tmp/ticket-auto-TST-2-env.sh"
    out=$(
      LC_ALL="$loc" bash -c '
        source "$1/ticket-tmp.sh"
        TAP_LOG=""
        ticket_env_read "$2" TAP_LOG LOG_FILE
        echo "rc=$?"
        [ -r "$TAP_LOG" ] && echo readable
      ' _ "$LIB_DIR" "$tmp/ticket-auto-TST-2-env.sh"
    )
    [ "$out" = $'rc=0\nreadable' ] || {
      echo "  $loc: the gate's log path was not read: $out"
      return 1
    }
  done
}

test_every_listed_name_is_written() {
  local n written
  written=$(_written_names)
  [ -n "$(_am_names)" ] || return 1
  for n in $(_am_names); do
    command grep -qx "$n" <<<"$written" || {
      echo "  $n is in _AM_ENV_NAMES and spawn_write_env does not write it"
      return 1
    }
  done
}

test_script_does_not_source_the_env_file() {
  ! command grep -nE '^[[:space:]]*(source|\.)[[:space:]]+"?\$\{?(env_file|_gc_env)' "$AM" "$LIB_DIR/gate-check.sh" "$LIB_DIR/verify-carry.sh"
}

# ── cases the old reader could not have ──────────────────────────────────────
_ws=""
_setup() {
  _ws=$(mktemp -d "$TOP/ws-XXXXXX")
  mkdir -p "$_ws/bin"
  : >"$_ws/gh.calls"
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
printf '%s|%s|%s\n' "\${BE_TEST_CMD-unset}" "\${WORKTREE_ROOT-unset}" "\${TICKET_BRANCH-unset}" >"$_ws/gh.env"
case "\$1 \$2" in
"pr view")
  case "\$*" in
  *--jq*) echo "1111111111111111111111111111111111111111 develop" ;;
  *headRefOid*) echo '{"headRefName":"feat/tst-2","headRefOid":"1111111111111111111111111111111111111111","baseRefName":"develop"}' ;;
  *) echo "feat/tst-2" ;;
  esac
  ;;
"pr checks") echo '[]' ;;
esac
exit 0
EOF
  chmod +x "$_ws/bin/gh"
  cat >"$_ws/log" <<'EOF'
2026-10-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/tst-2;uat-policy=per-ticket;merge-policy=
2026-10-01T00:00:00Z|META|outcome-label|info|Smooth
2026-10-01T00:00:01Z|PR-REVIEW|pr-review|waiting|Agent launched — Review the PR
2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR
2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 1111111111111111111111111111111111111111 develop
2026-10-01T00:00:01Z|PR-REVIEW|checkout-pr|done|12
2026-10-01T00:00:02Z|META|phase-route-anchor|info|PR-REVIEW attempt=1
2026-10-01T00:00:02Z|META|phase-result|info|{"phase":"PR-REVIEW","claimed_verdict":"PASS","parse_status":"ok"}
2026-10-01T00:00:02Z|PR-REVIEW|pr-review|done|OK — Verdict: all requirements addressed
EOF
  printf 'export AUTONOMY="auto"\nexport MERGE_POLICY=""\nexport TICKET_BRANCH="feat/tst-2"\n' >"$_ws/env.sh"
}

# _am [lib dir] — dry run with the workspace's env file; rc in _rc, stdout in _out.
_rc=0
_out=""
_am() {
  local lib="${1:-$LIB_DIR}"
  _rc=0
  _out=$(cd "$_ws" && PATH="$_ws/bin:$PATH" bash "$lib/auto-merge.sh" --env-file "$_ws/env.sh" \
    --complexity simple --dry-run TST-2 "$_ws/log" 2>/dev/null) || _rc=$?
}
_would_merge() { [ "$_rc" = 0 ] && command grep -q '^AUTO_MERGE=merged' <<<"$_out"; }
_skipped() { [ "$_rc" = 3 ] && command grep -q '^AUTO_MERGE=skipped' <<<"$_out" && ! command grep -q '^pr merge' "$_ws/gh.calls"; }

test_baseline_would_merge() {
  _setup
  _am
  _would_merge
}

test_nothing_in_the_file_runs() {
  _setup
  {
    printf 'touch "%s/ran-1"\n' "$_ws"
    printf 'export UAT_URL="$(touch %s/ran-2)"\n' "$_ws"
    printf 'export BASE_BRANCH="`touch %s/ran-3`"\n' "$_ws"
    printf 'export BE_TEST_CMD="x"; touch "%s/ran-4"\n' "$_ws"
    printf 'PATH=/nonexistent\n'
  } >>"$_ws/env.sh"
  _am
  _would_merge && [ -z "$(ls "$_ws" | command grep '^ran-' || true)" ]
}

test_unlisted_name_is_not_exported() {
  _setup
  # TICKET_ID is listed since 0.227.0 (plog.sh, through assumed-question.sh).
  printf 'export BE_TEST_CMD="mvn test"\nexport WORKTREE_ROOT="/w"\n' >>"$_ws/env.sh"
  _am
  _would_merge && [ "$(cat "$_ws/gh.env")" = "unset|unset|feat/tst-2" ]
}

test_export_merge_policy_skips() {
  _setup
  printf 'export MERGE_POLICY="manual"\n' >>"$_ws/env.sh"
  _am
  _skipped && command grep -q 'Merge Policy: manual' <<<"$_out"
}

# A listed name assigned in a shape the reader does not take: skip, never a
# merge judged without that line.
test_misshaped_listed_name_skips() {
  local line
  for line in 'MERGE_POLICY="manual"' "export MERGE_POLICY='manual'" 'export MERGE_POLICY=manual' ' export AUTONOMY="manual"'; do
    _setup
    printf '%s\n' "$line" >>"$_ws/env.sh"
    _am
    _skipped && command grep -q 'env file not readable' <<<"$_out" || {
      echo "  [$line]: rc=$_rc out=$_out"
      return 1
    }
  done
}

test_env_file_is_a_directory_or_unreadable() {
  _setup
  rm -f "$_ws/env.sh" && mkdir "$_ws/env.sh"
  _am
  # Not a regular file: read as no env file (as before), judged on flags and
  # the process environment, which name no mode here: no merge.
  [ "$_rc" = 3 ] || return 1
  if [ "$(id -u)" != 0 ]; then
    _setup
    chmod 000 "$_ws/env.sh"
    _am
    chmod 600 "$_ws/env.sh"
    _skipped && command grep -q 'env file not readable' <<<"$_out"
  fi
}

test_reader_missing_skips() {
  local d="$TOP/lib-noreader"
  mkdir -p "$d" && cp -r "$LIB_DIR/." "$d/" && rm -rf "$d/tests"
  printf '\nunset -f kv_read ticket_env_read 2>/dev/null || true\n' >>"$d/ticket-tmp.sh"
  _setup
  _am "$d"
  _skipped && command grep -q 'env file reader unavailable' <<<"$_out" || return 1
  rm -f "$d/ticket-tmp.sh"
  _setup
  _am "$d"
  _skipped
}

# gate-check.sh --mode implement finds the log through the env file, as text.
test_gate_check_reads_log_name_as_text() {
  _setup
  local tmp="$_ws/tmp" out rc=0
  mkdir -m 700 "$tmp"
  {
    printf 'touch "%s/ran-gate"\n' "$_ws"
    printf 'export TAP_LOG="%s/log"\n' "$_ws"
  } >"$tmp/ticket-auto-TST-2-env.sh"
  chmod 600 "$tmp/ticket-auto-TST-2-env.sh"
  out=$(cd "$_ws" && CLAUDE_SKILLS_LIB="$LIB_DIR" TICKET_TMP_DIR="$tmp" bash "$LIB_DIR/gate-check.sh" TST-2 - - --mode implement 2>/dev/null) || rc=$?
  # No manifest here, so the answer is "none"; the point is that the file's
  # command did not run and the gate answered.
  [ ! -e "$_ws/ran-gate" ] && command grep -q '^IMPLEMENT_AUTH=' <<<"$out"
}

_run "auto-merge and merge_blocked_reason: same as sourcing the file" test_same_as_sourcing_the_file
_run "the fixture holds merges, skips and a policy block" test_fixture_has_merges_and_skips
_run "_AM_ENV_NAMES covers every env-file name the closure reads" test_list_covers_every_name_the_closure_reads
_run "the coverage check fails on a planted unlisted read" test_coverage_check_fails_on_an_unlisted_read
_run "every listed name is one spawn_write_env writes" test_every_listed_name_is_written
_run "bytes that are not valid UTF-8 do not change the decision (C and UTF-8)" test_bytes_that_are_not_utf8_do_not_change_the_decision
_run "no script sources the env file" test_script_does_not_source_the_env_file
_run "baseline: would merge" test_baseline_would_merge
_run "nothing in the env file runs" test_nothing_in_the_file_runs
_run "an unlisted name is not exported to child processes" test_unlisted_name_is_not_exported
_run "export MERGE_POLICY=\"manual\" skips" test_export_merge_policy_skips
_run "a mis-shaped line for a listed name skips" test_misshaped_listed_name_skips
_run "an env file that is a directory or unreadable never merges" test_env_file_is_a_directory_or_unreadable
_run "reader missing: skipped" test_reader_missing_skips
_run "gate-check implement mode reads the env file as text" test_gate_check_reads_log_name_as_text

echo ""
echo "auto-merge-env-diff: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
