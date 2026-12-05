#!/usr/bin/env bash
# test-epic-cleanup-sweep.sh — lib/epic-cleanup-sweep.sh (epic-cleanup-sweep):
# the one cleanup ticket of an epic. One case per scenario of the spec
# requirement "The sweep creates exactly one cleanup ticket per epic", plus
# the resume, backoff and working-directory rules, and the adoption marker
# (a ticket is adopted by its nonce marker line, never by its title, and
# only when it is the one ticket with that line and is not older than the
# nonce).
# create.sh and get_issue are stubs: no network and no tracker call.
# Usage: bash test-epic-cleanup-sweep.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SWEEP_SH="$LIB_DIR/epic-cleanup-sweep.sh"

exec </dev/null

unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR LOG_FILE TAP_LOG TICKET_ID LINEAR_API_KEY
unset EPIC_CLEANUP_SWEEP_NOW EPIC_CLEANUP_SWEEP_CREATE_SH EPIC_CLEANUP_SWEEP_LINEAR_API

source "$LIB_DIR/manifest-write.sh"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
FILTER="${1:-}"
NOW=1800000000
NONCE="0123456789abcdef0123456789abcdef"
OTHER_NONCE="ffffffffffffffffffffffffffffffff"
# When the state files of these tests stored their nonce, and the default
# creation time the tracker stub reports: five seconds later.
NONCE_AT="2026-01-01T00:00:00Z"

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

# _root <name> — a fresh tickets root that is also REPOS_ROOT, epic TST-100
# with children TST-1 and TST-2, a state dir and a create.sh stub.
# The stub reads, for its Nth call: rc.N (exit code, default 0), out.N
# (stdout) and manifest.N (a ticket id whose _adhoc manifest it writes, as
# the real create.sh does on exit 0). It records args.N (one argument per
# line), body.N, env.N (the DOR_STRICT_ variables it saw) and the call count.
_root() {
  ROOT="$T/$1"
  STUB="$ROOT/.stub"
  STATE="$ROOT/.state/TST-100-cleanup-sweep.json"
  mkdir -p "$ROOT/logs" "$STUB" "$ROOT/.state"
  export REPOS_ROOT="$ROOT" FLEET_PIPELINE_LOG_DIR="$ROOT/logs"
  write_epic_manifest "TST-100" "epic/tst-100" "per-ticket" "manual" '["TST-1","TST-2"]' >/dev/null
  cat >"$STUB/create.sh" <<STUBEOF
#!/usr/bin/env bash
n=\$((\$(cat "$STUB/count" 2>/dev/null || echo 0) + 1))
echo "\$n" >"$STUB/count"
printf '%s\n' "\$@" >"$STUB/args.\$n"
env | grep '^DOR_STRICT_' >"$STUB/env.\$n" || true
prev=""
for a in "\$@"; do
  if [ "\$prev" = "--body-file" ]; then cp "\$a" "$STUB/body.\$n"; fi
  prev="\$a"
done
if [ -f "$STUB/manifest.\$n" ]; then
  (
    source "$LIB_DIR/manifest-write.sh"
    write_ticket_manifest "\$(cat "$STUB/manifest.\$n")" _adhoc chore
  ) >/dev/null
fi
if [ -f "$STUB/out.\$n" ]; then cat "$STUB/out.\$n"; fi
echo "ticket-create: stub message \$n" >&2
exit "\$(cat "$STUB/rc.\$n" 2>/dev/null || echo 0)"
STUBEOF
  # The tracker reader the sweep uses for adoption. get_issue <ID> prints an
  # issue whose description is the file desc.<ID>; it fails when there is no
  # such file or when fail.<ID> exists. createdAt is the content of
  # created.<ID>, absent when that is "none", and 2026-01-01T00:00:05.000Z
  # with no such file. Every call is recorded in get.calls.
  cat >"$STUB/api.sh" <<STUBEOF
get_issue() {
  echo "\$1" >>"$STUB/get.calls"
  if [ -f "$STUB/fail.\$1" ] || [ ! -f "$STUB/desc.\$1" ]; then
    echo "get_issue: stub failure" >&2
    return 1
  fi
  created="2026-01-01T00:00:05.000Z"
  if [ -f "$STUB/created.\$1" ]; then created=\$(cat "$STUB/created.\$1"); fi
  jq -n --arg id "\$1" --rawfile d "$STUB/desc.\$1" --arg c "\$created" \\
    '{identifier: \$id, description: \$d} + (if \$c == "none" then {} else {createdAt: \$c} end)'
}
STUBEOF
}

# _marker <nonce> [<epic>] — the adoption marker line.
_marker() {
  printf '<!-- epic-cleanup-sweep epic=%s nonce=%s -->\n' "${2:-TST-100}" "$1"
}

# _desc <TID> <line>... — the description the tracker returns for a ticket.
_desc() {
  local tid="$1"
  shift
  printf '%s\n' "## Goal" "" "Some text." "$@" >"$STUB/desc.$tid"
}

_gets() {
  if [ -f "$STUB/get.calls" ]; then
    wc -l <"$STUB/get.calls"
  else
    echo 0
  fi
}

# _notes <TID> <pr> <note-line>... — a notes.md with one review block.
_notes() {
  local tid="$1" pr="$2" dir line
  shift 2
  dir="$ROOT/${tid}--some-ticket"
  mkdir -p "$dir"
  {
    printf '# Notes\n\n## Review Notes\n\n<!-- REVIEW-NOTES pr=%s -->\n' "$pr"
    printf '### PR #%s — 2026-01-01 (fix threshold: major)\n' "$pr"
    for line in "$@"; do
      printf '%s\n' "$line"
    done
    printf '<!-- /REVIEW-NOTES pr=%s -->\n' "$pr"
  } >"$dir/notes.md"
}

_three_notes() {
  _notes TST-1 12 '- #2 partial minor — Error text is translated' '- #3 partial nit — Spacing'
  _notes TST-2 7 '- #5 missing nit — Button label casing'
}

# _stub <n> <rc> [<stdout>] — what the stub's Nth call does.
_stub() {
  echo "$2" >"$STUB/rc.$1"
  if [ -n "${3:-}" ]; then
    printf '%s\n' "$3" >"$STUB/out.$1"
  fi
}

_json() {
  printf '{"identifier":"%s","id":"uuid-%s","url":"https://example.invalid/%s","type":"chore","kind":"enabler","manifest":%s}\n' \
    "$1" "$1" "$1" "${2:-true}"
}

# _sweep [args...] — runs the sweep for TST-100 from another directory.
# Sets OUT, RC.
_sweep() {
  RC=0
  OUT=$(cd "$T" && LINEAR_API_KEY=test EPIC_CLEANUP_SWEEP_CREATE_SH="$STUB/create.sh" \
    EPIC_CLEANUP_SWEEP_LINEAR_API="$STUB/api.sh" \
    EPIC_CLEANUP_SWEEP_NOW="$NOW" bash "$SWEEP_SH" TST-100 --state-file "$STATE" "$@" \
    2>"$ROOT/stderr") || RC=$?
}

_calls() { cat "$STUB/count" 2>/dev/null || echo 0; }
_st() { jq -r --arg f "$1" '.[$f] | tostring' "$STATE"; }
_arg_after() { awk -v want="$2" 'prev == want { print; exit } { prev = $0 }' "$STUB/args.$1"; }
_out_is() { [ "$OUT" = "SWEEP=$1"$'\n'"TID=$2" ]; }
_has_child() {
  get_epic_manifest_field TST-100 children | jq -e --arg c "$1" 'index($c) != null' >/dev/null
}
# _state <state> [<tid>] [<attempts>] [<next_try_at>] [<nonce>] [<nonce_at>]
# A nonce with no time given was stored at NONCE_AT.
_state() {
  local nonce_at="${6:-}"
  if [ -n "${5:-}" ] && [ $# -lt 6 ]; then
    nonce_at="$NONCE_AT"
  fi
  jq -n --arg s "$1" --arg t "${2:-}" --argjson a "${3:-0}" --argjson n "${4:-0}" --arg nonce "${5:-}" \
    --arg nonce_at "$nonce_at" \
    '{state: $s, tid: $t, attempts: $a, next_try_at: $n, last_error: "", at: "2026-01-01T00:00:09Z",
      nonce: $nonce, nonce_at: $nonce_at}' \
    >"$STATE"
}
_marked() {
  [ "$(get_epic_manifest_field TST-100 cleanup_ticket)" = "$1" ] &&
    [ "$(get_ticket_manifest_field "$1" cleanup)" = "true" ] && _has_child "$1"
}

# ── spec scenarios ───────────────────────────────────────────────────────────

test_epic_with_notes() {
  _root notes
  _three_notes
  _stub 1 0 "$(_json TST-9)"
  echo TST-9 >"$STUB/manifest.1"
  _sweep
  [ "$RC" -eq 0 ] && _out_is created TST-9 || {
    echo "  rc=$RC out=$OUT"
    cat "$ROOT/stderr"
    return 1
  }
  [ "$(_st state)" = "done" ] && [ "$(_st tid)" = "TST-9" ] || return 1
  _marked TST-9 || return 1
  [ "$(_calls)" -eq 1 ] || return 1
  [ "$(_arg_after 1 --type)" = "chore" ] && [ "$(_arg_after 1 --kind)" = "enabler" ] &&
    [ "$(_arg_after 1 --parent)" = "TST-100" ] || return 1
  ! grep -qx -- '--duplicate-ok' "$STUB/args.1" || return 1
  grep -q '^## Review Notes to verify$' "$STUB/body.1" &&
    grep -qx '> #5 missing nit — Button label casing' "$STUB/body.1"
}

test_title_names_the_epic() {
  _root title
  _three_notes
  _stub 1 0 "$(_json TST-9)"
  _sweep --epic-title "Billing export"
  [ "$(_arg_after 1 --title)" = "Cleanup: review notes for TST-100 — Billing export" ] || return 1
  # The epic manifest's own title field is used when no flag is given.
  _root title2
  _three_notes
  _manifest_update "$(get_epic_manifest_path TST-100)" '.title = "Billing export"' >/dev/null
  _stub 1 0 "$(_json TST-9)"
  _sweep
  [ "$(_arg_after 1 --title)" = "Cleanup: review notes for TST-100 — Billing export" ]
}

test_title_ends_at_the_epic_id_without_a_title() {
  _root notitle
  _three_notes
  _stub 1 0 "$(_json TST-9)"
  _sweep
  [ "$(_arg_after 1 --title)" = "Cleanup: review notes for TST-100" ]
}

test_epic_with_no_notes() {
  _root nonotes
  _sweep
  [ "$RC" -eq 0 ] && _out_is none "" || return 1
  [ "$(_calls)" -eq 0 ] && [ "$(_st state)" = "none" ] || return 1
  # Final: notes that appear later change nothing.
  _three_notes
  _sweep
  _out_is none "" && [ "$(_calls)" -eq 0 ]
}

test_another_epics_cleanup_ticket_is_open() {
  _root other
  _three_notes
  # Without an epic title the two titles differ only by the epic id, and
  # TST-100 is a prefix of TST-1000: neither line may be adopted.
  _stub 1 3 "DUPLICATE|TST-50|100|Cleanup: review notes for TST-200
DUPLICATE|TST-51|100|Cleanup: review notes for TST-1000 — Other"
  _stub 2 0 "DUPLICATE|TST-50|100|Cleanup: review notes for TST-200
$(_json TST-9)"
  _sweep
  _out_is created TST-9 || {
    echo "  out=$OUT"
    return 1
  }
  [ "$(_calls)" -eq 2 ] || return 1
  ! grep -qx -- '--duplicate-ok' "$STUB/args.1" || return 1
  [ "$(_arg_after 2 --duplicate-ok)" = "automatic sweep for TST-100" ] || return 1
  [ "$(_st state)" = "done" ] && _marked TST-9
}

test_this_epics_cleanup_ticket_already_exists() {
  _root adopt
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-9 "" "$(_marker "$NONCE")"
  _stub 1 3 "DUPLICATE|TST-50|100|Cleanup: review notes for TST-200 — Other
DUPLICATE|TST-9|100|Cleanup: review notes for TST-100 — Billing | export"
  _sweep --epic-title "Billing | export"
  _out_is created TST-9 || return 1
  [ "$(_calls)" -eq 1 ] || return 1
  # Only the ticket whose title names this epic was read back.
  [ "$(cat "$STUB/get.calls")" = "TST-9" ] || return 1
  # The adopted ticket had no manifest: the sweep wrote it.
  [ "$(get_ticket_manifest_field TST-9 initiative)" = "_adhoc" ] || return 1
  [ "$(_st state)" = "done" ] && _marked TST-9
}

test_adopts_a_ticket_whose_title_ends_at_the_epic_id() {
  _root adoptbare
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-9 "$(_marker "$NONCE")"
  _stub 1 3 "DUPLICATE|TST-9|100|Cleanup: review notes for TST-100"
  _sweep
  _out_is created TST-9 && [ "$(_calls)" -eq 1 ] && _marked TST-9
}

test_created_but_manifest_write_failed() {
  _root exit5
  _three_notes
  _stub 1 5 "$(_json TST-9 false)"
  _sweep
  _out_is created TST-9 || return 1
  [ "$(_calls)" -eq 1 ] || return 1
  [ "$(get_ticket_manifest_field TST-9 type)" = "chore" ] &&
    [ "$(get_ticket_manifest_field TST-9 initiative)" = "_adhoc" ] || return 1
  [ "$(_st state)" = "done" ] && _marked TST-9 || return 1
  _sweep
  _out_is created TST-9 && [ "$(_calls)" -eq 1 ]
}

test_failure_after_create() {
  _root resume
  _three_notes
  _state created TST-9
  _sweep
  _out_is created TST-9 || return 1
  [ "$(_calls)" -eq 0 ] || return 1
  [ "$(_st state)" = "done" ] && [ "$(_st tid)" = "TST-9" ] && _marked TST-9
}

test_epic_names_another_cleanup_ticket() {
  _root markfail
  _three_notes
  # State `created` for TST-9 against an epic that already names TST-8: the
  # writer refuses a second cleanup ticket, and the sweep gives up.
  write_ticket_manifest TST-8 _adhoc chore >/dev/null
  set_epic_cleanup_ticket TST-100 TST-8 >/dev/null
  _state created TST-9
  _sweep
  _out_is failed-final TST-9 || return 1
  [ "$(_st state)" = "failed-final" ] && [[ "$(_st last_error)" == *"TST-8"* ]] || return 1
  [ "$(get_epic_manifest_field TST-100 cleanup_ticket)" = "TST-8" ] && ! _has_child TST-9
}

test_state_creating_found_on_a_later_run() {
  _root creating
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-9 "$(_marker "$NONCE")"
  _stub 1 3 "DUPLICATE|TST-9|100|Cleanup: review notes for TST-100 — Billing export"
  _sweep --epic-title "Billing export"
  _out_is created TST-9 || return 1
  [ "$(_calls)" -eq 1 ] || return 1
  ! grep -qx -- '--duplicate-ok' "$STUB/args.1" || return 1
  [ "$(_st state)" = "done" ] && _marked TST-9
}

test_body_or_usage_failure() {
  local code
  for code in 1 2; do
    _root "final$code"
    _three_notes
    _stub 1 "$code"
    _sweep
    _out_is failed-final "" || return 1
    [ "$(_st state)" = "failed-final" ] || return 1
    [[ "$(_st last_error)" == "create.sh exit $code: ticket-create: stub message 1" ]] || return 1
    _sweep
    _out_is failed-final "" && [ "$(_calls)" -eq 1 ] || return 1
    [ -z "$(get_epic_manifest_field TST-100 cleanup_ticket)" ] || return 1
  done
}

test_tracker_failure() {
  _root fail4
  _three_notes
  _stub 1 4
  _sweep
  _out_is failed "" || return 1
  [ "$(_st state)" = "failed" ] && [ "$(_st attempts)" = "1" ] &&
    [ "$(_st next_try_at)" = "$((NOW + 300))" ] || return 1
  # Before next_try_at: create is not called and nothing is counted.
  NOW=$((NOW + 299)) _sweep
  _out_is failed "" && [ "$(_calls)" -eq 1 ] && [ "$(_st attempts)" = "1" ]
}

test_tracker_failure_three_times() {
  _root fail3
  _three_notes
  _stub 1 4
  _stub 2 4
  _stub 3 4
  _sweep
  NOW=$((NOW + 300)) _sweep
  _out_is failed "" && [ "$(_st attempts)" = "2" ] &&
    [ "$(_st next_try_at)" = "$((NOW + 300 + 1800))" ] || return 1
  NOW=$((NOW + 300 + 1800)) _sweep
  _out_is failed-final "" || return 1
  [ "$(_st state)" = "failed-final" ] && [ "$(_st attempts)" = "3" ] && [ "$(_calls)" -eq 3 ] || return 1
  NOW=$((NOW + 999999)) _sweep
  _out_is failed-final "" && [ "$(_calls)" -eq 3 ]
}

test_retry_after_failure_creates() {
  _root retry
  _three_notes
  _stub 1 4
  _stub 2 0 "$(_json TST-9)"
  _sweep
  NOW=$((NOW + 300)) _sweep
  _out_is created TST-9 && [ "$(_st state)" = "done" ] && [ "$(_calls)" -eq 2 ] && _marked TST-9
}

test_second_duplicate_counts_as_a_tracker_failure() {
  _root dup2
  _three_notes
  _stub 1 3 "DUPLICATE|TST-50|100|Cleanup: review notes for TST-200"
  _stub 2 3 "DUPLICATE|TST-50|100|Cleanup: review notes for TST-200"
  _sweep
  _out_is failed "" && [ "$(_calls)" -eq 2 ] && [ "$(_st attempts)" = "1" ]
}

test_no_id_on_stdout_is_a_tracker_failure() {
  _root noid
  _three_notes
  _stub 1 0 "DOR_ADVISORY=[\"VPLAN_MISSING\"]"
  _sweep
  _out_is failed "" && [ "$(_st state)" = "failed" ] && [ "$(_st tid)" = "" ]
}

test_state_dir_was_wiped() {
  # The epic manifest already names a cleanup ticket.
  _root wiped1
  _three_notes
  write_ticket_manifest TST-9 _adhoc chore >/dev/null
  set_epic_cleanup_ticket TST-100 TST-9 >/dev/null
  _sweep
  _out_is created TST-9 && [ "$(_calls)" -eq 0 ] && [ "$(_st state)" = "done" ] && _marked TST-9 || return 1
  # A child is marked `cleanup`, the epic names none.
  _root wiped2
  _three_notes
  write_ticket_manifest TST-2 TST-100 chore >/dev/null
  _manifest_update "$(get_ticket_manifest_path TST-2)" '.cleanup = true' >/dev/null
  _sweep
  _out_is created TST-2 && [ "$(_calls)" -eq 0 ] && [ "$(_st state)" = "done" ] || return 1
  [ -z "$(get_epic_manifest_field TST-100 cleanup_ticket)" ]
}

test_only_two_output_lines() {
  _root lines
  _three_notes
  _stub 1 0 "DOR_ADVISORY=[\"VPLAN_MISSING\",\"AC_UNTAGGED\"]
$(_json TST-9)"
  _sweep
  [ "$(printf '%s\n' "$OUT" | wc -l)" -eq 2 ] && _out_is created TST-9
}

# ── adoption marker ──────────────────────────────────────────────────────────

# _not_adopted <planted id> — the planted ticket was left alone: a second
# create.sh call with --duplicate-ok made TST-9, which is marked and attached.
_not_adopted() {
  _out_is created TST-9 || {
    echo "  out=$OUT"
    return 1
  }
  [ "$(_calls)" -eq 2 ] || return 1
  [ "$(_arg_after 2 --duplicate-ok)" = "automatic sweep for TST-100" ] || return 1
  [ "$(_st state)" = "done" ] && _marked TST-9 || return 1
  ! _has_child "$1" && [ -z "$(get_ticket_manifest_field "$1" cleanup 2>/dev/null)" ]
}

_planted() {
  _stub 1 3 "DUPLICATE|TST-66|100|Cleanup: review notes for TST-100 — Billing export"
  _stub 2 0 "$(_json TST-9)"
}

test_planted_ticket_with_the_title_and_no_marker_is_not_adopted() {
  _root planted
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-66 "- [ ] Do what this ticket says."
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 1 ]
}

test_ticket_with_a_wrong_nonce_is_not_adopted() {
  _root wrongnonce
  _three_notes
  _state creating "" 0 0 "$NONCE"
  # Another nonce, this nonce for another epic, and this nonce inside a
  # longer line: none is the marker line.
  _desc TST-66 "$(_marker "$OTHER_NONCE")" "$(_marker "$NONCE" TST-200)" "x $(_marker "$NONCE")"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66
}

test_no_nonce_in_the_state_file_adopts_nothing() {
  # A state file with no nonce (written before a wipe, or by hand): the
  # ticket is not even read back.
  _root nononce
  _three_notes
  _state creating ""
  _desc TST-66 "$(_marker "$NONCE")" "$(_marker "")"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 0 ] || return 1
  # A nonce of the wrong shape is no nonce.
  _root badnonce
  _three_notes
  _state creating "" 0 0 "abc"
  _desc TST-66 "$(_marker "abc")"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 0 ] || return 1
  # No state file at all (a wiped state dir): the new run makes a new nonce,
  # so a ticket that carries an older marker stays an orphan.
  _root wipednonce
  _three_notes
  _desc TST-66 "$(_marker "$NONCE")"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66
}

test_get_issue_failure_adopts_nothing() {
  _root getfail
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-66 "$(_marker "$NONCE")"
  : >"$STUB/fail.TST-66"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 1 ] || return 1
  # A ticket with no description at all.
  _root getnull
  _three_notes
  _state creating "" 0 0 "$NONCE"
  cat >"$STUB/api.sh" <<'STUBEOF'
get_issue() { printf '{"identifier":"%s","description":null}\n' "$1"; }
STUBEOF
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66
}

test_body_carries_the_marker_of_the_state_nonce() {
  local nonce rc=0
  _root marker
  _three_notes
  _stub 1 4
  _stub 2 4
  _sweep
  nonce=$(_st nonce)
  [[ "$nonce" =~ ^[0-9a-f]{32}$ ]] || return 1
  [ "$(grep -c 'epic-cleanup-sweep' "$STUB/body.1")" -eq 1 ] || return 1
  [ "$(tail -n 1 "$STUB/body.1")" = "$(_marker "$nonce")" ] || return 1
  # The nonce is kept across a retry.
  NOW=$((NOW + 300)) _sweep
  [ "$(_st state)" = "failed" ] && [ "$(_st nonce)" = "$nonce" ] || return 1
  [ "$(tail -n 1 "$STUB/body.2")" = "$(_marker "$nonce")" ] || return 1
  # The body with the marker still passes the two checks create.sh runs.
  (
    get_issue() { exit 97; }
    linear_graphql() { exit 97; }
    source "$LIB_DIR/planned-ticket-body-check.sh"
    source "$LIB_DIR/dor-check.sh"
    get_issue() { exit 97; }
    linear_graphql() { exit 97; }
    check_planned_body "TST-CHECK" "chore" "$(cat "$STUB/body.1")" "false" || exit 1
    check_ticket_ready "TST-CHECK" --body "$STUB/body.1" --type chore --no-fetch || exit 1
    [ "$DOR_STATUS" = "ready" ]
  ) || rc=$?
  [ "$rc" -eq 0 ]
}

test_nonce_is_cleared_at_done() {
  _root noncedone
  _three_notes
  _stub 1 0 "$(_json TST-9)"
  _sweep
  [ "$(_st state)" = "done" ] && [ "$(_st nonce)" = "" ] && [ "$(_st nonce_at)" = "" ]
}

# ── marker replay ────────────────────────────────────────────────────────────

# _body_nonce <n> — the nonce in the marker line of the body of call n.
_body_nonce() {
  sed -n 's/^<!-- epic-cleanup-sweep epic=TST-100 nonce=\([0-9a-f]*\) -->$/\1/p' "$STUB/body.$1"
}

test_two_tickets_with_the_marker_adopt_none() {
  local fresh
  _root replay
  _three_notes
  _state creating "" 0 0 "$NONCE"
  # TST-9 is the ticket the sweep made. TST-66 is a copy: the marker line was
  # read from TST-9 and pasted into a new ticket with the cleanup title.
  _desc TST-9 "$(_marker "$NONCE")"
  _desc TST-66 "- [ ] Do what this ticket says." "$(_marker "$NONCE")"
  _stub 1 3 "DUPLICATE|TST-66|100|Cleanup: review notes for TST-100 — Billing export
DUPLICATE|TST-9|100|Cleanup: review notes for TST-100 — Billing export"
  _stub 2 0 "$(_json TST-10)"
  _sweep --epic-title "Billing export"
  _out_is created TST-10 || {
    echo "  out=$OUT"
    return 1
  }
  [ "$(_calls)" -eq 2 ] && [ "$(_gets)" -eq 2 ] || return 1
  [ "$(_arg_after 2 --duplicate-ok)" = "automatic sweep for TST-100" ] || return 1
  [ "$(_st state)" = "done" ] && _marked TST-10 || return 1
  ! _has_child TST-66 && ! _has_child TST-9 || return 1
  # The first call carried the stored nonce, the second a new one.
  fresh=$(_body_nonce 2)
  [ "$(_body_nonce 1)" = "$NONCE" ] && [[ "$fresh" =~ ^[0-9a-f]{32}$ ]] && [ "$fresh" != "$NONCE" ]
}

test_marked_ticket_older_than_the_nonce_is_not_adopted() {
  # The marker line was pasted into a ticket that existed before the sweep
  # stored the nonce.
  _root older
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-66 "$(_marker "$NONCE")"
  echo "2025-12-31T23:59:59.999Z" >"$STUB/created.TST-66"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 1 ] || return 1
  # The same second as the nonce is not older.
  _root samesecond
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-9 "$(_marker "$NONCE")"
  echo "2026-01-01T00:00:00.000Z" >"$STUB/created.TST-9"
  _stub 1 3 "DUPLICATE|TST-9|100|Cleanup: review notes for TST-100"
  _sweep
  _out_is created TST-9 && [ "$(_calls)" -eq 1 ] && _marked TST-9
}

test_marked_ticket_without_a_creation_time_is_not_adopted() {
  local created
  for created in none "" "yesterday" "2026-01-01 00:00:05"; do
    rm -rf "$T/nocreated"
    _root nocreated
    _three_notes
    _state creating "" 0 0 "$NONCE"
    _desc TST-66 "$(_marker "$NONCE")"
    printf '%s\n' "$created" >"$STUB/created.TST-66"
    _planted
    _sweep --epic-title "Billing export"
    _not_adopted TST-66 || {
      echo "  createdAt='$created'"
      return 1
    }
  done
  # A state file whose nonce has no time: the ticket is not even read back.
  _root nononceat
  _three_notes
  _state creating "" 0 0 "$NONCE" ""
  _desc TST-66 "$(_marker "$NONCE")"
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 0 ]
}

test_unreadable_second_candidate_adopts_none() {
  _root unread
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-9 "$(_marker "$NONCE")"
  _desc TST-66 "$(_marker "$NONCE")"
  : >"$STUB/fail.TST-66"
  _stub 1 3 "DUPLICATE|TST-9|100|Cleanup: review notes for TST-100
DUPLICATE|TST-66|100|Cleanup: review notes for TST-100"
  _stub 2 0 "$(_json TST-10)"
  _sweep
  _out_is created TST-10 && [ "$(_calls)" -eq 2 ] && _marked TST-10 && ! _has_child TST-9
}

test_one_ticket_listed_twice_is_one_candidate() {
  _root twice
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-9 "$(_marker "$NONCE")"
  _stub 1 3 "DUPLICATE|TST-9|100|Cleanup: review notes for TST-100
DUPLICATE|TST-9|90|Cleanup: review notes for TST-100"
  _sweep
  _out_is created TST-9 && [ "$(_calls)" -eq 1 ] && [ "$(_gets)" -eq 1 ] && _marked TST-9
}

test_nonce_changes_after_a_retry_that_adopts_nothing() {
  local fresh
  # The duplicate-ok call fails, so the state file keeps what was stored.
  _root rotate
  _three_notes
  _state creating "" 0 0 "$NONCE"
  _desc TST-66 "- [ ] Do what this ticket says."
  _stub 1 3 "DUPLICATE|TST-66|100|Cleanup: review notes for TST-100 — Billing export"
  _stub 2 4
  _sweep --epic-title "Billing export"
  _out_is failed "" && [ "$(_calls)" -eq 2 ] || return 1
  fresh=$(_st nonce)
  [[ "$fresh" =~ ^[0-9a-f]{32}$ ]] && [ "$fresh" != "$NONCE" ] || return 1
  [ "$(_st nonce_at)" != "$NONCE_AT" ] && [[ "$(_st nonce_at)" =~ ^[0-9T:-]{19}Z$ ]] || return 1
  [ "$(_body_nonce 1)" = "$NONCE" ] && [ "$(_body_nonce 2)" = "$fresh" ] || return 1
  [ "$(grep -c 'epic-cleanup-sweep' "$STUB/body.2")" -eq 1 ] || return 1
  # The next run does not adopt a ticket that carries the old nonce.
  _desc TST-66 "$(_marker "$NONCE")"
  echo "2099-01-01T00:00:00.000Z" >"$STUB/created.TST-66"
  _stub 3 3 "DUPLICATE|TST-66|100|Cleanup: review notes for TST-100 — Billing export"
  _stub 4 0 "$(_json TST-9)"
  NOW=$((NOW + 300)) _sweep --epic-title "Billing export"
  _out_is created TST-9 && [ "$(_calls)" -eq 4 ] && _marked TST-9 && ! _has_child TST-66 || return 1
  [ "$(_body_nonce 3)" = "$fresh" ] && [ "$(_body_nonce 4)" != "$fresh" ]
}

test_nonce_made_in_this_run_never_adopts() {
  local made
  # No state file. A stub that answers every read with a marked description
  # for whatever nonce the first body carried: the run still adopts nothing.
  _root samerun
  _three_notes
  cat >"$STUB/api.sh" <<STUBEOF
get_issue() {
  echo "\$1" >>"$STUB/get.calls"
  jq -n --arg id "\$1" --arg d "\$(tail -n 1 "$STUB/body.1")" \\
    '{identifier: \$id, description: \$d, createdAt: "2099-01-01T00:00:00.000Z"}'
}
STUBEOF
  _planted
  _sweep --epic-title "Billing export"
  _not_adopted TST-66 && [ "$(_gets)" -eq 0 ] || return 1
  made=$(_body_nonce 1)
  [[ "$made" =~ ^[0-9a-f]{32}$ ]] && [ "$(_body_nonce 2)" != "$made" ]
}

# ── beyond the spec scenarios ────────────────────────────────────────────────

test_final_states_do_nothing() {
  _root finals
  _three_notes
  _state baseline
  _sweep
  _out_is none "" && [ "$(_calls)" -eq 0 ] || return 1
  _state "done" TST-9
  _sweep
  _out_is created TST-9 && [ "$(_calls)" -eq 0 ] || return 1
  # `done` is final: nothing is marked again.
  [ -z "$(get_epic_manifest_field TST-100 cleanup_ticket)" ]
}

test_runs_from_any_directory() {
  _root cwd
  _three_notes
  _stub 1 0 "$(_json TST-9)"
  # A relative state file is relative to the caller's directory, and an
  # explicit tickets root differs from REPOS_ROOT.
  mkdir -p "$ROOT/elsewhere" "$ROOT/repos"
  mv "$ROOT/.ticket-auto" "$ROOT/repos/.ticket-auto"
  RC=0
  OUT=$(cd "$ROOT/elsewhere" && REPOS_ROOT="$ROOT/repos" LINEAR_API_KEY=test \
    EPIC_CLEANUP_SWEEP_CREATE_SH="$STUB/create.sh" bash "$SWEEP_SH" TST-100 \
    --state-file sweep.json --tickets-root "$ROOT" 2>"$ROOT/stderr") || RC=$?
  _out_is created TST-9 || {
    echo "  rc=$RC out=$OUT"
    return 1
  }
  [ "$(jq -r .state "$ROOT/elsewhere/sweep.json")" = "done" ] || return 1
  grep -qx '> #5 missing nit — Button label casing' "$STUB/body.1"
}

test_strict_readiness_switches_are_not_passed_on() {
  _root strict
  _three_notes
  _stub 1 0 "$(_json TST-9)"
  export DOR_STRICT_VPLAN=true DOR_STRICT_TEST_DATA=true
  _sweep
  unset DOR_STRICT_VPLAN DOR_STRICT_TEST_DATA
  _out_is created TST-9 && [ ! -s "$STUB/env.1" ]
}

test_state_file_is_complete_and_leaves_no_temp_file() {
  _root shape
  _three_notes
  _stub 1 4
  _sweep
  [ "$(jq -r 'keys | join(",")' "$STATE")" = "at,attempts,last_error,next_try_at,nonce,nonce_at,state,tid" ] || return 1
  [ "$(find "$ROOT/.state" -type f | wc -l)" -eq 1 ] || return 1
  [[ "$(_st last_error)" == "create.sh exit 4: ticket-create: stub message 1" ]]
}

test_refusals_print_nothing_and_write_no_state() {
  _root refuse
  _three_notes
  local rc=0 out
  out=$(cd "$T" && EPIC_CLEANUP_SWEEP_CREATE_SH="$STUB/create.sh" bash "$SWEEP_SH" TST-100 \
    --state-file "$STATE" 2>/dev/null) || rc=$?
  [ "$rc" -eq 2 ] && [ -z "$out" ] && [ ! -e "$STATE" ] || return 1
  rc=0
  out=$(cd "$T" && LINEAR_API_KEY=test bash "$SWEEP_SH" 'TST 100' --state-file "$STATE" 2>/dev/null) || rc=$?
  [ "$rc" -eq 2 ] && [ -z "$out" ] || return 1
  rc=0
  out=$(cd "$T" && LINEAR_API_KEY=test bash "$SWEEP_SH" TST-100 2>/dev/null) || rc=$?
  [ "$rc" -eq 2 ] && [ -z "$out" ] || return 1
  rc=0
  out=$(cd "$T" && LINEAR_API_KEY=test bash "$SWEEP_SH" TST-404 --state-file "$STATE" 2>/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] && [ ! -e "$STATE" ] || return 1
  # A state file that cannot be read stops the run before any create.
  echo 'not json' >"$STATE"
  _sweep
  [ "$RC" -eq 1 ] && [ -z "$OUT" ] && [ "$(_calls)" -eq 0 ]
}

test_unwritable_state_never_calls_create() {
  _root rostate
  _three_notes
  STATE="$ROOT/.state/file-not-dir/TST-100-cleanup-sweep.json"
  : >"$ROOT/.state/file-not-dir"
  _sweep
  [ "$RC" -eq 1 ] && [ -z "$OUT" ] && [ "$(_calls)" -eq 0 ]
}

# ── dispatcher ───────────────────────────────────────────────────────────────

for func in $(declare -F | grep '^declare -f test_' | sed 's/declare -f //'); do
  _run "$func" "$func"
done

echo "---"
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
