#!/usr/bin/env bash
# test-regression-risk.sh — the Regression Risk gate and its one actuator
# (GitHub #771): lib/regression-risk.sh (fingerprint, record, check),
# lib/regression-ack.sh (the operator script) and manifest-write.sh's
# set_ticket_regression_risk / set_ticket_regression_ack.
# The actuator needs a terminal, so the tests that acknowledge run it under a
# pseudo-terminal (python3 pty) and type the answer there.
# Usage: bash test-regression-risk.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
RISK_SH="$LIB_DIR/regression-risk.sh"
ACK_SH="$LIB_DIR/regression-ack.sh"
TID="TEST-7"

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  local _err _rc=0
  _err=$(mktemp)
  "$@" 2>"$_err" || _rc=$?
  if [ "$_rc" -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name (exit $_rc)"
    [ -s "$_err" ] && sed 's/^/    /' "$_err"
    ((FAIL++)) || true
  fi
  rm -f "$_err"
}

# ── a pseudo-terminal runner ─────────────────────────────────────────────────
# pty_run.py <answer> <cmd...>: runs cmd with a controlling terminal, types
# <answer> + newline once the prompt shows, prints everything the terminal
# showed (CR stripped) and exits with cmd's status.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat >"$WORK/pty_run.py" <<'PY'
import os, pty, select, sys, time

answer, cmd = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
out, sent, deadline = b"", False, time.time() + 30
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.2)
    if fd in r:
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
    if not sent and b"anything else aborts" in out:
        os.write(fd, answer.encode() + b"\n")
        sent = True
_, status = os.waitpid(pid, 0)
sys.stdout.write(out.decode(errors="replace").replace("\r", ""))
sys.exit(os.waitstatus_to_exitcode(status))
PY

# ── fixtures ─────────────────────────────────────────────────────────────────

_manifest() { echo "$1/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner/manifest.json"; }

# _mk — a tickets root with a ticket dir, a manifest and an empty pipeline log.
_mk() {
  local t
  t=$(mktemp -d -p "$WORK")
  mkdir -p "$t/logs" "$t/tickets/${TID}--sample-fix" \
    "$t/repos/.ticket-auto/initiatives/_index" \
    "$t/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner"
  echo "INIT-1" >"$t/repos/.ticket-auto/initiatives/_index/${TID}.initiative"
  echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"stage":"Ready","approved":true,"approval_provenance":"human"}' >"$(_manifest "$t")"
  : >"$t/logs/${TID}-pipeline.log"
  echo "$t"
}

_notes() { echo "$1/tickets/${TID}--sample-fix/notes.md"; }

# _write_notes <tmp> <status|none> [detail] — notes.md with (or without) the
# section, exactly as ticket-appraise-exec writes it (plus the old status line).
_write_notes() {
  local t="$1" status="$2" detail="${3:-prior fix guards the null case}"
  {
    echo "# Notes"
    echo
    echo "## Prior Art"
    echo "- TEST-3 [local-ticket]"
    if [ "$status" != "none" ]; then
      echo
      echo "## ⚠️ Regression Risk"
      echo
      echo "| Plan file | Prior art | Verdict | Detail |"
      echo "|-----------|-----------|---------|--------|"
      echo "| \`src/a.ts\` | TEST-3 [local-ticket] | CONFLICT | ${detail} |"
      echo
      echo "**Status:** ${status}"
      echo "→ A person acknowledges this from a terminal: \`bash ~/.claude/skills/lib/regression-ack.sh ${TID}\`. An edit here does not."
    fi
    echo
    echo "## Session Log"
    echo "- started"
  } >"$(_notes "$t")"
}

# _env <tmp> cmd... — the environment of a person (no agent variables).
_env() {
  local t="$1"
  shift
  env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION -u TAP_LOG \
    -u TICKET_ID FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none CLAUDE_SKILLS_LIB="$LIB_DIR" \
    REPOS_ROOT="$t/repos" FLEET_PIPELINE_LOG_DIR="$t/logs" LOG_FILE="$t/logs/${TID}-pipeline.log" \
    HB_LOG_FILE= TICKET_ACK_BY="Test Operator" "$@"
}
_check() { _env "$1" bash "$RISK_SH" check "$TID" "$(_notes "$1")"; }
_record() { _env "$1" bash "$RISK_SH" record "$TID" "$(_notes "$1")"; }
# _ack <tmp> <typed answer> [args...] — the actuator at a terminal.
_ack() {
  local t="$1" answer="$2"
  shift 2
  _env "$t" python3 "$WORK/pty_run.py" "$answer" bash "$ACK_SH" "$TID" --notes "$(_notes "$t")" "$@"
}
_sha() { _env "$1" bash "$RISK_SH" fingerprint "$(_notes "$1")"; }
_id() { _sha "$1" | cut -c1-12; }
_events() {
  local f="$1/logs/${TID}-outbox.jsonl"
  [ -f "$f" ] && jq -c --arg e "$2" 'select(.event == $e)' "$f" | wc -l | tr -d ' ' || echo 0
}
_ack_field() { jq -r --arg f "$2" '(.regression_acks // [])[-1][$f] // ""' "$(_manifest "$1")"; }
_recorded() { jq -r '(.regression_risks // [])[-1].risk // ""' "$(_manifest "$1")"; }
_expect_rc() {
  local want="$1" rc=0
  shift
  "$@" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq "$want" ] || {
    echo "expected exit $want, got $rc: $*" >&2
    return 1
  }
}

# ── gate ─────────────────────────────────────────────────────────────────────

test_no_section_is_clear() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" none
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 0 ] || return 1
  grep -qx 'REGRESSION_RISK_GATE=clear' <<<"$out" || return 1
  [ ! -s "$t/logs/${TID}-pipeline.log" ] || return 1
  [ -z "$(_recorded "$t")" ]
}

test_unacknowledged_holds() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "rc=$rc" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_GATE=hold' <<<"$out" || return 1
  grep -qx 'REGRESSION_RISK_REASON=unacknowledged' <<<"$out" || return 1
  grep -q 'regression-ack.sh TEST-7' <<<"$out" || return 1
  grep -q '|META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=unacknowledged; risk=' "$t/logs/${TID}-pipeline.log" || return 1
  [ "$(_events "$t" gate-held)" = "1" ] || return 1
  jq -e 'select(.event == "gate-held") | .data.gate == "regression-risk" and .data.reason == "regression-risk-unacknowledged"' \
    "$t/logs/${TID}-outbox.jsonl" >/dev/null || return 1
  # Seeing the section records that the risk exists.
  [ "$(_recorded "$t")" = "$(_sha "$t")" ]
}

# The retired acknowledgement: a hand edit of notes.md clears nothing.
test_hand_edit_does_not_clear() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" ACKNOWLEDGED
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "a hand-edited ACKNOWLEDGED status passed the gate (rc=$rc)" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_REASON=hand-edit' <<<"$out" || return 1
  grep -q 'reason=hand-edit' "$t/logs/${TID}-pipeline.log"
}

test_status_edit_keeps_fingerprint() {
  local t a b
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_id "$t")
  _write_notes "$t" ACKNOWLEDGED
  b=$(_id "$t")
  [ -n "$a" ] && [ "$a" = "$b" ] || return 1
  sed -i '/^\*\*Status:\*\*/d' "$(_notes "$t")"
  [ "$(_id "$t")" = "$a" ] || return 1
  _write_notes "$t" UNACKNOWLEDGED "a different risk"
  [ "$(_id "$t")" != "$a" ]
}

# Review finding 1: the risk lives in the manifest once recorded. Deleting or
# renaming the section in notes.md (agent-editable) does not clear the gate.
test_section_deleted_after_record_holds() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  out=$(_record "$t") || return 1
  grep -q '^REGRESSION_RISK_RECORDED=[0-9a-f]\{12\}$' <<<"$out" || return 1
  _write_notes "$t" none
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "deleting the section cleared the gate (rc=$rc)" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_REASON=section-removed' <<<"$out" || return 1
  grep -q 'reason=section-removed' "$t/logs/${TID}-pipeline.log"
}

test_section_renamed_after_record_holds() {
  local t rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _record "$t" >/dev/null
  sed -i 's/^## ⚠️ Regression Risk$/## Notes on overlap/' "$(_notes "$t")"
  _check "$t" >/dev/null || rc=$?
  [ "$rc" -eq 1 ]
}

# A section seen only by the gate (never by `record`) is recorded by that
# first check, so a later deletion still holds.
test_section_deleted_after_first_check_holds() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _expect_rc 1 _check "$t" || return 1
  _write_notes "$t" none
  _expect_rc 1 _check "$t"
}

# Heading level and case do not hide a section.
test_heading_level_and_case() {
  local t a
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_sha "$t")
  sed -i 's/^## ⚠️ Regression Risk$/### regression RISK (see below)/' "$(_notes "$t")"
  [ "$(_sha "$t")" = "$a" ] || {
    echo "a level-3, lower-case heading was not read as the section" >&2
    return 1
  }
  _expect_rc 1 _check "$t"
}

# Review finding 2: only the exact boilerplate lines are left out. Risk text
# on a line that merely starts with **Status:** or → is fingerprinted.
test_status_prefixed_text_is_fingerprinted() {
  local t a
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_sha "$t")
  sed -i 's/^\*\*Status:\*\* UNACKNOWLEDGED$/**Status:** UNACKNOWLEDGED and the plan also drops the audit log/' "$(_notes "$t")"
  [ "$(_sha "$t")" != "$a" ] || {
    echo "text on a **Status:** line is outside the fingerprint" >&2
    return 1
  }
}

test_arrow_prefixed_text_is_fingerprinted() {
  local t a b
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_sha "$t")
  sed -i '/^\*\*Status:\*\*/a → The plan also deletes the retry guard in src/b.ts' "$(_notes "$t")"
  b=$(_sha "$t")
  [ "$b" != "$a" ] || {
    echo "text on a → line is outside the fingerprint" >&2
    return 1
  }
  # The old fixed instruction line is boilerplate too, and only that.
  _write_notes "$t" UNACKNOWLEDGED
  sed -i "s|^→ A person.*|→ Edit this file and change Status to \`ACKNOWLEDGED\` before running \`/ticket-implement ${TID}\`.|" "$(_notes "$t")"
  [ "$(_sha "$t")" = "$a" ]
}

# An acknowledged risk whose section later gains a → line holds again.
test_added_arrow_line_reholds() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _ack "$t" "$(_id "$t")" >/dev/null || return 1
  _check "$t" >/dev/null || return 1
  sed -i '/^\*\*Status:\*\*/a → Also rewrites the null guard the prior fix added' "$(_notes "$t")"
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 1 ] || return 1
  grep -qx 'REGRESSION_RISK_REASON=risk-changed' <<<"$out"
}

test_hold_event_once_per_risk() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _check "$t" >/dev/null || true
  _check "$t" >/dev/null || true
  [ "$(_events "$t" gate-held)" = "1" ]
}

test_check_needs_repos_root() {
  local t
  t=$(_mk)
  _write_notes "$t" none
  _expect_rc 2 env -u REPOS_ROOT -u CLAUDE_CODE_SESSION_ID TICKET_TMP_DIR="$t/none" CLAUDE_SKILLS_LIB="$LIB_DIR" \
    bash "$RISK_SH" check "$TID" "$(_notes "$t")"
}

# ── actuator ─────────────────────────────────────────────────────────────────

test_ack_clears_and_records_provenance() {
  local t out rc=0 before
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  before=$(cat "$(_notes "$t")")
  out=$(_ack "$t" "$(_id "$t")" --note "prior guard is kept") || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "ack rc=$rc: $out" >&2
    return 1
  }
  # The person saw the risk before typing.
  grep -q 'CONFLICT' <<<"$out" || return 1
  grep -qx 'acknowledged=true' <<<"$out" || return 1
  grep -qx 'already_acknowledged=false' <<<"$out" || return 1
  grep -qx 'provenance=human' <<<"$out" || return 1
  [ "$(_ack_field "$t" provenance)" = "human" ] || return 1
  [ "$(_ack_field "$t" by)" = "Test Operator" ] || return 1
  [ "$(_ack_field "$t" note)" = "prior guard is kept" ] || return 1
  [[ "$(_ack_field "$t" at)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || return 1
  [ "$(_ack_field "$t" risk)" = "$(_sha "$t")" ] || return 1
  # notes.md is never edited, and the approval fact is untouched.
  [ "$(cat "$(_notes "$t")")" = "$before" ] || return 1
  jq -e '.approved == true and .stage == "Ready"' "$(_manifest "$t")" >/dev/null || return 1
  [ "$(_events "$t" gate-released)" = "1" ] || return 1
  jq -e 'select(.event == "gate-released") | .data.provenance == "human" and .data.gate == "regression-risk"' \
    "$t/logs/${TID}-outbox.jsonl" >/dev/null || return 1
  # The ack itself writes no pipeline-log line; the gate logs it on its pass.
  [ ! -s "$t/logs/${TID}-pipeline.log" ] || return 1
  out=$(_check "$t") || return 1
  grep -qx 'REGRESSION_RISK_GATE=pass' <<<"$out" || return 1
  grep -q '|IMPLEMENT|regression-risk|done|acknowledged: risk=.*; provenance=human; by=Test Operator; at=' "$t/logs/${TID}-pipeline.log"
}

# GitHub #818: a person runs the command from project A's tickets root with
# project B's REPOS_ROOT still exported. Refused, both roots named, nothing
# written to either manifest and no _adhoc manifest created in B.
test_ack_refuses_repos_root_mismatch() {
  local a b out rc=0 before_a
  a=$(_mk)
  b=$(mktemp -d -p "$WORK")
  mkdir -p "$b/repos"
  _write_notes "$a" UNACKNOWLEDGED
  printf '`REPOS_ROOT` = `%s`\n' "$a/repos" >"$a/tickets/CLAUDE.md"
  before_a=$(cat "$(_manifest "$a")")
  out=$(cd "$a/tickets" && _env "$a" REPOS_ROOT="$b/repos" python3 "$WORK/pty_run.py" "x" \
    bash "$ACK_SH" "$TID" --notes "$(_notes "$a")") || rc=$?
  [ "$rc" -eq 3 ] || {
    echo "rc=$rc: $out" >&2
    return 1
  }
  grep -qF "environment: $b/repos" <<<"$out" || return 1
  grep -qF "CLAUDE.md: $a/repos" <<<"$out" || return 1
  [ "$(cat "$(_manifest "$a")")" = "$before_a" ] || return 1
  [ ! -e "$b/repos/.ticket-auto" ]
}

# GitHub #818: no manifest under the resolved root is an error, never a
# create (the old path minted a fresh _adhoc manifest there).
test_ack_refuses_missing_manifest() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  rm -rf "$t/repos/.ticket-auto"
  out=$(_ack "$t" "x") || rc=$?
  [ "$rc" -eq 3 ] || {
    echo "rc=$rc: $out" >&2
    return 1
  }
  grep -q "no manifest under REPOS_ROOT=" <<<"$out" || return 1
  [ ! -e "$t/repos/.ticket-auto" ]
}

# GitHub #818 review: a REPOS_ROOT with an escape sequence is refused and
# never printed (it would sit beside the prompt the person answers).
test_ack_refuses_non_plain_repos_root() {
  local t out rc=0 root
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  root="$t/r"$'\e[2J\e[H'"x"
  mkdir -p "$root"
  cp -r "$t/repos/.ticket-auto" "$root/"
  out=$(_env "$t" REPOS_ROOT="$root" python3 "$WORK/pty_run.py" "x" \
    bash "$ACK_SH" "$TID" --notes "$(_notes "$t")") || rc=$?
  [ "$rc" -eq 3 ] || {
    echo "rc=$rc: $(cat -v <<<"$out")" >&2
    return 1
  }
  [[ "$out" != *$'\e'* ]] || return 1
  grep -q "is not plain text" <<<"$out" || return 1
  [ -z "$(jq -r '(.regression_acks // [])[-1].risk // ""' "$root/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner/manifest.json")" ]
}

# GitHub #818: the prompt names the manifest before the id is typed.
test_ack_prompt_names_target_manifest() {
  local t out
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  out=$(_ack "$t" "$(_id "$t")") || return 1
  grep -qF "Recording in: $(_manifest "$t") (REPOS_ROOT from the environment)" <<<"$out" || return 1
  # ...and it is shown before the question.
  [ "$(grep -nF 'Recording in:' <<<"$out" | cut -d: -f1)" -le "$(grep -n 'anything else aborts' <<<"$out" | cut -d: -f1)" ]
}

test_wrong_answer_records_nothing() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _expect_rc 6 _ack "$t" "yes" || return 1
  _expect_rc 6 _ack "$t" "" || return 1
  _expect_rc 6 _ack "$t" "000000000000" || return 1
  # The id with a blank inside it is another answer.
  local id
  id=$(_id "$t")
  _expect_rc 6 _ack "$t" "${id:0:6} ${id:6}" || return 1
  [ -z "$(_ack_field "$t" risk)" ] || return 1
  [ "$(_events "$t" gate-released)" = "0" ] || return 1
  _expect_rc 1 _check "$t"
}

test_repeat_ack_is_noop() {
  local t out id
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  id=$(_id "$t")
  _ack "$t" "$id" >/dev/null || return 1
  jq -c '.regression_acks[0].at = "2001-01-01T00:00:00Z"' "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  # No prompt on a repeat: a wrong answer would abort if one were asked.
  out=$(_ack "$t" "not-the-id" --note "again") || return 1
  grep -qx 'already_acknowledged=true' <<<"$out" || return 1
  [ "$(_ack_field "$t" at)" = "2001-01-01T00:00:00Z" ] || return 1
  [ -z "$(_ack_field "$t" note)" ] || return 1
  [ "$(_events "$t" gate-released)" = "1" ]
}

test_no_section_nothing_to_ack() {
  local t
  t=$(_mk)
  _write_notes "$t" none
  _expect_rc 5 _ack "$t" "x"
}

# A changed or new risk after a re-appraisal needs a new acknowledgement.
test_changed_risk_reholds() {
  local t out rc=0 old
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  old=$(_id "$t")
  _ack "$t" "$old" >/dev/null || return 1
  _check "$t" >/dev/null || return 1
  _write_notes "$t" UNACKNOWLEDGED "the plan now removes the prior guard"
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "a changed risk passed on the old acknowledgement" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_REASON=risk-changed' <<<"$out" || return 1
  # The stale id no longer acknowledges; the new one does.
  _expect_rc 6 _ack "$t" "$old" || return 1
  _ack "$t" "$(_id "$t")" >/dev/null || return 1
  _check "$t" >/dev/null || return 1
  [ "$(_events "$t" gate-released)" = "2" ]
}

# A removed section is cleared the same way: by a person, for the recorded risk.
test_person_acknowledges_a_removed_section() {
  local t out id
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _record "$t" >/dev/null
  id=$(_id "$t")
  _write_notes "$t" none
  out=$(_ack "$t" "$id") || return 1
  grep -q 'no longer has a Regression Risk section' <<<"$out" || return 1
  out=$(_check "$t") || return 1
  grep -qx 'REGRESSION_RISK_GATE=pass' <<<"$out"
}

# ── an agent cannot clear the gate for itself ────────────────────────────────

# Review finding 3: with the agent variables unset and no terminal, refused.
# setsid drops the controlling terminal a developer's shell may have.
test_no_tty_refused_even_with_env_unset() {
  local t rc=0 id
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  id=$(_id "$t")
  printf '%s\n' "$id" | _env "$t" setsid -w bash "$ACK_SH" "$TID" --notes "$(_notes "$t")" >/dev/null 2>"$t/err" || rc=$?
  [ "$rc" -eq 4 ] || {
    echo "no terminal: rc=$rc (stdin carried the right id)" >&2
    return 1
  }
  grep -q 'no terminal' "$t/err" || return 1
  [ -z "$(_ack_field "$t" risk)" ] || return 1
  [ "$(_events "$t" gate-released)" = "0" ]
}

# With a terminal, the agent variables still refuse (the second layer).
_agent_refused() {
  local var="$1" t rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _env "$t" env "$var=1" python3 "$WORK/pty_run.py" "$(_id "$t")" \
    bash "$ACK_SH" "$TID" --notes "$(_notes "$t")" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 4 ] || {
    echo "$var: rc=$rc" >&2
    return 1
  }
  [ -z "$(_ack_field "$t" risk)" ] || return 1
  [ "$(_events "$t" gate-released)" = "0" ]
}
test_agent_session_refused() { _agent_refused CLAUDE_CODE_SESSION_ID; }
test_fleet_worker_refused() { _agent_refused FLEET_WORKER_PID && _agent_refused FLEET_GENERATION; }

test_no_bypass_flag() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _expect_rc 2 _env "$t" bash "$ACK_SH" "$TID" --notes "$(_notes "$t")" --risk "$(_id "$t")" || return 1
  _expect_rc 2 _env "$t" bash "$ACK_SH" "$TID" --yes || return 1
  ! grep -qE 'REGRESSION_ACK_(SKIP|FORCE|NO_TTY)|--force|--yes' "$ACK_SH"
}

test_writer_refuses_agent_and_non_human() {
  local t rc=0 sha
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  sha=$(_sha "$t")
  _env "$t" env CLAUDE_CODE_SESSION_ID=abc bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_regression_ack $TID $sha human someone" 2>/dev/null || rc=$?
  [ "$rc" -eq 4 ] || return 1
  rc=0
  _env "$t" bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_regression_ack $TID $sha policy someone" 2>/dev/null || rc=$?
  [ "$rc" -eq 3 ] || return 1
  rc=0
  _env "$t" bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_regression_ack $TID $sha agent someone" 2>/dev/null || rc=$?
  [ "$rc" -eq 3 ] || return 1
  [ -z "$(_ack_field "$t" risk)" ]
}

# A fact that is not a human's (written around the writer) does not pass.
test_non_human_fact_holds() {
  local t out rc=0 sha prov
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  sha=$(_sha "$t")
  for prov in policy agent ""; do
    jq -c --arg r "$sha" --arg p "$prov" \
      '.regression_acks = [{risk: $r, provenance: $p, by: "x", at: "2026-01-01T00:00:00Z"}]' \
      "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
    rc=0
    out=$(_check "$t") || rc=$?
    [ "$rc" -eq 1 ] || {
      echo "provenance '$prov' passed the gate" >&2
      return 1
    }
    grep -qx 'REGRESSION_RISK_REASON=provenance' <<<"$out" || return 1
  done
}

# plog.sh (the agent-facing log writer) cannot produce a pass: the gate reads
# the manifest only.
test_log_line_does_not_clear() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  echo "2026-01-01T00:00:00Z|IMPLEMENT|regression-risk|done|acknowledged: risk=x; provenance=human; by=y; at=z" >>"$t/logs/${TID}-pipeline.log"
  _expect_rc 1 _check "$t"
}

# Review round 2, finding 1: the recorded history is append-only and every
# recorded version needs an acknowledgement. Putting an earlier, acknowledged
# text back does not clear a later version nobody acknowledged.
test_revert_to_acked_text_still_holds() {
  local t out rc=0 a b
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_sha "$t")
  _ack "$t" "${a:0:12}" >/dev/null || return 1
  _check "$t" >/dev/null || return 1
  _write_notes "$t" UNACKNOWLEDGED "the plan now removes the prior guard"
  b=$(_sha "$t")
  _expect_rc 1 _check "$t" || return 1
  # Back to the acknowledged text.
  _write_notes "$t" UNACKNOWLEDGED
  [ "$(_sha "$t")" = "$a" ] || return 1
  out=$(_check "$t") || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "reverting notes.md to acknowledged text cleared the later risk" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_REASON=earlier-risk' <<<"$out" || return 1
  grep -qx "REGRESSION_RISK_ID=${b:0:12}" <<<"$out" || return 1
  # Both versions stay on record, in order; nothing was replaced.
  [ "$(jq -c '[.regression_risks[].risk]' "$(_manifest "$t")")" = "[\"$a\",\"$b\"]" ] || return 1
  # The person is shown the unacknowledged text, though notes.md no longer has it.
  out=$(_ack "$t" "${b:0:12}") || return 1
  grep -q 'the plan now removes the prior guard' <<<"$out" || return 1
  grep -q 'notes.md no longer says this' <<<"$out" || return 1
  _check "$t" >/dev/null
}

test_record_is_append_only() {
  local t a
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_sha "$t")
  _record "$t" >/dev/null
  _record "$t" >/dev/null
  [ "$(jq '.regression_risks | length' "$(_manifest "$t")")" = "1" ] || return 1
  _write_notes "$t" UNACKNOWLEDGED "second version"
  _record "$t" >/dev/null
  _write_notes "$t" UNACKNOWLEDGED
  _record "$t" >/dev/null
  [ "$(jq '.regression_risks | length' "$(_manifest "$t")")" = "2" ] || return 1
  [ "$(jq -r '.regression_risks[0].risk' "$(_manifest "$t")")" = "$a" ] || return 1
  # The writer has no way to drop or rewrite an entry.
  _env "$t" bash -c "source '$LIB_DIR/manifest-write.sh'; set_ticket_regression_risk $TID $a 'other text' true" || return 1
  [ "$(jq -r '.regression_risks[0].body' "$(_manifest "$t")")" != "other text" ]
}

# Finding 2: a section the gate sees and cannot record is a hold, and
# `record` fails, so neither path goes on with nothing on record.
test_record_write_failure_holds() {
  [ "$(id -u)" != "0" ] || {
    echo "skipped as root: a read-only directory does not stop root" >&2
    return 0
  }
  local t out rc=0 dir
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  dir=$(dirname "$(_manifest "$t")")
  chmod 444 "$(_manifest "$t")"
  chmod 555 "$dir"
  out=$(_check "$t" 2>/dev/null) || rc=$?
  local rrc=0
  _record "$t" >/dev/null 2>&1 || rrc=$?
  chmod 755 "$dir"
  chmod 644 "$(_manifest "$t")"
  [ "$rc" -eq 1 ] || {
    echo "check rc=$rc with an unwritable manifest: $out" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_GATE=hold' <<<"$out" || return 1
  grep -qx 'REGRESSION_RISK_REASON=record-failed' <<<"$out" || return 1
  [ "$rrc" -eq 1 ] || {
    echo "record rc=$rrc with an unwritable manifest" >&2
    return 1
  }
  [ -z "$(_recorded "$t")" ]
}

# Only exit 0 lets ticket-implement go on, and the skill says so.
test_skill_treats_any_nonzero_as_stop() {
  grep -q 'Exit 0 → proceed. Any other exit → stop' "$PLUGIN_DIR/skills/ticket-implement/SKILL.md"
}

# Finding 3: escape sequences in the agent-written text never reach the
# approver's terminal, and a section holding them is not acknowledged.
test_escape_sequence_refused() {
  local t out rc=0
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED $'removes the guard\e[1A\e[2Kharmless rename'
  out=$(_ack "$t" "$(_id "$t")" 2>&1) || rc=$?
  [ "$rc" -eq 7 ] || {
    echo "a section with ESC sequences: rc=$rc" >&2
    return 1
  }
  ! grep -q $'\e' <<<"$out" || {
    echo "an ESC byte reached the terminal" >&2
    return 1
  }
  ! grep -q 'harmless rename' <<<"$out" || return 1
  [ -z "$(_ack_field "$t" risk)" ] || return 1
  _expect_rc 1 _check "$t"
}

# Ordinary non-ASCII text is not a control character.
test_plain_unicode_accepted() {
  local t out
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED "café — 日本 😀 ⚠️ naïve"
  out=$(_ack "$t" "$(_id "$t")") || return 1
  grep -q 'café — 日本 😀' <<<"$out" || return 1
  ! grep -q 'WARNING' <<<"$out"
}

test_bidi_and_c1_refused() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED $'safe \xe2\x80\xaetxet neddih'
  _expect_rc 7 _ack "$t" "$(_id "$t")" || return 1
  _write_notes "$t" UNACKNOWLEDGED $'c1 \xc2\x9b2K control'
  _expect_rc 7 _ack "$t" "$(_id "$t")"
}

# A version recorded while it held escape sequences keeps no text. After the
# section is cleaned, the person is told it cannot be shown; nothing an agent
# wrote for it reaches the terminal.
test_recorded_unsafe_version_is_withheld() {
  local t out bad
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED $'removes the guard\e[2Khidden'
  bad=$(_sha "$t")
  _expect_rc 1 _check "$t" || return 1
  jq -e --arg r "$bad" '.regression_risks | any(.risk == $r and .plain == false and .body == null)' "$(_manifest "$t")" >/dev/null || {
    echo "text with an ESC sequence was stored in the manifest" >&2
    return 1
  }
  _write_notes "$t" UNACKNOWLEDGED "removes the guard, stated plainly"
  out=$(_ack "$t" "$(_id "$t")") || {
    echo "a cleaned section could not be acknowledged: $out" >&2
    return 1
  }
  ! grep -q $'\e' <<<"$out" || return 1
  ! grep -q 'hidden' <<<"$out" || return 1
  grep -q 'cannot be shown' <<<"$out" || return 1
  grep -q 'stated plainly' <<<"$out" || return 1
  [ "$(jq '[.regression_acks[] | select(.provenance == "human")] | length' "$(_manifest "$t")")" = "2" ] || return 1
  _check "$t" >/dev/null
}

# Review round 3, finding 1: what is shown is what is acknowledged.
# An earlier version's stored text must hash to its id.
test_stored_text_must_match_its_id() {
  local t a b
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED "the plan removes the prior guard"
  a=$(_sha "$t")
  _expect_rc 1 _check "$t" || return 1
  _write_notes "$t" UNACKNOWLEDGED "second version"
  b=$(_sha "$t")
  _expect_rc 1 _check "$t" || return 1
  # Someone swaps the stored text of the earlier version for something mild.
  jq -c --arg r "$a" '(.regression_risks[] | select(.risk == $r) | .body) = "| `README.md` | none | ADJACENT | a typo fix |"' \
    "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  local out rc=0
  out=$(_ack "$t" "${b:0:12}" 2>&1) || rc=$?
  [ "$rc" -eq 7 ] || {
    echo "a stored text that does not hash to its id was accepted (rc=$rc)" >&2
    return 1
  }
  ! grep -q 'a typo fix' <<<"$out" || {
    echo "the swapped text was shown" >&2
    return 1
  }
  [ -z "$(_ack_field "$t" risk)" ]
}

# The current version is shown from notes.md, never from the manifest copy.
test_current_version_is_shown_from_notes() {
  local t a out
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED "the plan removes the prior guard"
  a=$(_sha "$t")
  _expect_rc 1 _check "$t" || return 1
  jq -c --arg r "$a" '(.regression_risks[] | select(.risk == $r) | .body) = "MANIFEST COPY: nothing to see"' \
    "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  out=$(_ack "$t" "${a:0:12}") || return 1
  grep -q 'the plan removes the prior guard' <<<"$out" || return 1
  ! grep -q 'MANIFEST COPY' <<<"$out"
}

test_non_sha_risk_id_refused() {
  local t
  t=$(_mk)
  _write_notes "$t" none
  jq -c '.regression_risks = [{risk: "not-a-sha", plain: true, body: "x"}]' "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  _expect_rc 1 _check "$t" || return 1
  _expect_rc 7 _ack "$t" "not-a-sha"
}

# Finding 2: the validator does not depend on grep -P and fails closed.
# _stub <tmp> <name> <script body> — a command that shadows the real one.
_stub() {
  mkdir -p "$1/bin"
  printf '#!/usr/bin/env bash\n%s\n' "$3" >"$1/bin/$2"
  chmod +x "$1/bin/$2"
}

test_no_pcre_grep_still_refuses() {
  local t real
  t=$(_mk)
  real=$(command -v grep)
  # A grep with no PCRE: any -P (alone or in a flag cluster) is an error.
  _stub "$t" grep "for a in \"\$@\"; do case \"\$a\" in --) break ;; -*P*) echo 'grep: -P not supported' >&2; exit 2 ;; esac; done; exec '$real' \"\$@\""
  _write_notes "$t" UNACKNOWLEDGED $'removes the guard\e[2Khidden'
  PATH="$t/bin:$PATH" _expect_rc 7 _ack "$t" "$(_id "$t")" || return 1
  PATH="$t/bin:$PATH" _expect_rc 1 _check "$t" || return 1
  # And plain text still works on that host.
  local t2
  t2=$(_mk)
  cp -r "$t/bin" "$t2/bin"
  _write_notes "$t2" UNACKNOWLEDGED "plain text, no PCRE needed"
  PATH="$t2/bin:$PATH" _ack "$t2" "$(_id "$t2")" >/dev/null || {
    echo "plain text could not be acknowledged without grep -P" >&2
    return 1
  }
  PATH="$t2/bin:$PATH" _check "$t2" >/dev/null
}

test_validator_failure_is_refusal() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED "plain text"
  _stub "$t" iconv "exit 1"
  # The same validator checks REPOS_ROOT before anything is shown
  # (lib/operator-root.sh, #818), so the refusal now comes there: exit 3.
  PATH="$t/bin:$PATH" _expect_rc 3 _ack "$t" "$(_id "$t")" || return 1
  [ -z "$(_ack_field "$t" risk)" ]
}

test_invalid_utf8_refused() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED $'bad \xff byte'
  _expect_rc 7 _ack "$t" "$(_id "$t")" || return 1
  _write_notes "$t" UNACKNOWLEDGED $'lone \x9b c1 byte'
  _expect_rc 7 _ack "$t" "$(_id "$t")"
}

test_plain_predicate() {
  (
    # shellcheck source=/dev/null
    source "$RISK_SH"
    regression_risk_plain "café — 日本 😀 | \`x\` → y"$'\t'"tab"$'\n'"line" || exit 1
    regression_risk_plain "" || exit 1
    ! regression_risk_plain $'a\eb' || exit 1
    ! regression_risk_plain $'a\rb' || exit 1
    ! regression_risk_plain $'a\x7fb' || exit 1
    ! regression_risk_plain $'a\xc2\x85b' || exit 1
    ! regression_risk_plain $'a\xe2\x80\x8bb' || exit 1
    ! regression_risk_plain $'a\xe2\x80\xaeb' || exit 1
    ! regression_risk_plain $'a\xe2\x81\xa6b' || exit 1
    ! regression_risk_plain $'a\xffb' || exit 1
    ! regression_risk_plain $'a\xc3' || exit 1
  )
}

# Fail closed on the check path: nothing that cannot be read is a pass.
test_unreadable_inputs_never_pass() {
  local t rc
  t=$(_mk)
  # A manifest that does not parse.
  _write_notes "$t" none
  echo '{not json' >"$(_manifest "$t")"
  _expect_rc 2 _check "$t" || return 1
  # The lists in the wrong shape.
  t=$(_mk)
  _write_notes "$t" none
  jq -c '.regression_risks = "none"' "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  _expect_rc 2 _check "$t" || return 1
  t=$(_mk)
  _write_notes "$t" none
  jq -c '.regression_risks = [42]' "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  _expect_rc 2 _check "$t" || return 1
  # A NUL byte in notes.md (awk and bash drop what follows one).
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  printf 'tail\0hidden\n' >>"$(_notes "$t")"
  _expect_rc 2 _check "$t" || return 1
  # awk fails.
  t=$(_mk)
  _write_notes "$t" none
  _stub "$t" awk "exit 3"
  PATH="$t/bin:$PATH" _expect_rc 2 _check "$t" || return 1
  # jq fails.
  t=$(_mk)
  _write_notes "$t" none
  _stub "$t" jq "exit 5"
  rc=0
  PATH="$t/bin:$PATH" _check "$t" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || {
    echo "a failing jq let the gate through" >&2
    return 1
  }
  # No sha256 tool that works.
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _stub "$t" sha256sum "exit 1"
  PATH="$t/bin:$PATH" _expect_rc 2 _check "$t"
}

# ── auto mode: recorded, never gated (auto-mode-no-complexity-hold D5) ───────

_log() { echo "$1/logs/${TID}-pipeline.log"; }
# _mode <tmp> <mode>... — one META|autonomy line per mode, in order.
_mode() {
  local t="$1" m
  shift
  for m in "$@"; do
    echo "2026-01-01T00:00:00Z|META|autonomy|info|$m" >>"$(_log "$t")"
  done
}
# _check_log <tmp> [log] — check with --log-file (the ticket's log by default).
_check_log() { _env "$1" bash "$RISK_SH" check "$TID" "$(_notes "$1")" --log-file "${2-$(_log "$1")}"; }
_acks() { jq -r '(.regression_acks // []) | length' "$(_manifest "$1")"; }
_log_count() { grep -c -- "$2" "$(_log "$1")" || true; }
# _human_ack <tmp> <sha> — a person's acknowledgement, written as the manifest
# holds it (the actuator itself is tested above).
_human_ack() {
  jq -c --arg r "$2" '.regression_acks = ((.regression_acks // []) + [{risk: $r, provenance: "human", by: "Test Operator", at: "2026-01-01T00:00:00Z", note: ""}])' \
    "$(_manifest "$1")" >"$1/m" && mv "$1/m" "$(_manifest "$1")"
}
# _expect_hold <tmp> <reason> <out> <rc> — a stop exactly as before the change.
_expect_hold() {
  local t="$1" reason="$2" out="$3" rc="$4"
  [ "$rc" -eq 1 ] || {
    echo "expected a hold (exit 1), got $rc: $out" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_GATE=hold' <<<"$out" || return 1
  grep -qx "REGRESSION_RISK_REASON=$reason" <<<"$out" || return 1
  grep -q "|META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=$reason; risk=" "$(_log "$t")" || return 1
  [ "$(_log_count "$t" '|IMPLEMENT|regression-risk|done|recorded')" = "0" ] || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "0" ]
}

test_auto_unacknowledged_is_recorded_not_gated() {
  local t out rc=0 sha
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  sha=$(_sha "$t")
  out=$(_check_log "$t") || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "rc=$rc: $out" >&2
    return 1
  }
  grep -qx 'REGRESSION_RISK_GATE=recorded' <<<"$out" || return 1
  grep -qx "REGRESSION_RISK_ID=${sha:0:12}" <<<"$out" || return 1
  ! grep -q 'regression-ack.sh' <<<"$out" || return 1
  [ "$(_log_count "$t" "|IMPLEMENT|regression-risk|done|recorded, not gated (auto): risk=${sha:0:12}\$")" = "1" ] || return 1
  [ "$(_log_count "$t" 'gate-stop')" = "0" ] || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "1" ] || return 1
  [ "$(_events "$t" gate-held)" = "0" ] || return 1
  [ "$(_events "$t" gate-released)" = "0" ] || return 1
  # The event is its own name and carries the risk and nothing else: no
  # provenance, no gate, so no reader of holds and releases can pair it.
  [ "$(jq -c 'select(.event == "regression-risk-recorded") | [.data, .idem]' "$t/logs/${TID}-outbox.jsonl")" = \
    "[{\"risk\":\"$sha\"},\"${TID}:regression-recorded:${sha:0:12}\"]" ] || return 1
  # The version is on record, and still has no acknowledgement.
  [ "$(_recorded "$t")" = "$sha" ] || return 1
  [ "$(_acks "$t")" = "0" ]
}

test_auto_rerun_adds_no_second_record() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  _check_log "$t" >/dev/null || return 1
  _check_log "$t" >/dev/null || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "1" ] || return 1
  [ "$(jq -r '(.regression_risks // []) | length' "$(_manifest "$t")")" = "1" ] || return 1
  [ "$(_acks "$t")" = "0" ]
}

# No acknowledgement by any path: not in an agent session, not for a fleetd
# worker, and the manifest writer still refuses both.
test_auto_writes_no_acknowledgement_in_any_context() {
  local t ctx rc out
  for ctx in "CLAUDE_CODE_SESSION_ID=s-1" "FLEET_WORKER_PID=4242" "FLEET_GENERATION=3"; do
    t=$(_mk)
    _write_notes "$t" UNACKNOWLEDGED
    _mode "$t" auto
    rc=0
    out=$(_env "$t" env "$ctx" bash "$RISK_SH" check "$TID" "$(_notes "$t")" --log-file "$(_log "$t")") || rc=$?
    [ "$rc" -eq 0 ] && grep -qx 'REGRESSION_RISK_GATE=recorded' <<<"$out" || {
      echo "$ctx: rc=$rc $out" >&2
      return 1
    }
    [ "$(_acks "$t")" = "0" ] || return 1
    jq -e 'has("regression_acks") | not' "$(_manifest "$t")" >/dev/null || return 1
    rc=0
    _env "$t" env "$ctx" bash -c "source '$LIB_DIR/manifest-write.sh'; set_ticket_regression_ack '$TID' '$(_sha "$t")' human x ''" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || {
      echo "$ctx: the acknowledgement writer accepted an agent context" >&2
      return 1
    }
    [ "$(_acks "$t")" = "0" ] || return 1
  done
  # Recorded is not acknowledged: the same ticket, tightened, holds.
  _mode "$t" semi-auto
  rc=0
  out=$(_check_log "$t") || rc=$?
  [ "$rc" -eq 1 ] && grep -qx 'REGRESSION_RISK_REASON=unacknowledged' <<<"$out"
}

test_semi_auto_and_manual_hold_as_before() {
  local t out rc m
  for m in semi-auto manual; do
    t=$(_mk)
    _write_notes "$t" UNACKNOWLEDGED
    _mode "$t" "$m"
    rc=0
    out=$(_check_log "$t") || rc=$?
    _expect_hold "$t" unacknowledged "$out" "$rc" || {
      echo "mode $m" >&2
      return 1
    }
    grep -q 'regression-ack.sh TEST-7' <<<"$out" || return 1
    [ "$(_events "$t" gate-held)" = "1" ] || return 1
  done
}

# The mode comes from the named log and from nothing else.
test_unreadable_mode_gates() {
  local t out rc
  # No --log-file, though the environment's LOG_FILE says auto.
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  rc=0
  out=$(_check "$t") || rc=$?
  _expect_hold "$t" unacknowledged "$out" "$rc" || return 1
  # AUTONOMY / TICKET_AUTONOMY in the environment change nothing.
  rc=0
  out=$(AUTONOMY=auto TICKET_AUTONOMY=auto _check "$t") || rc=$?
  [ "$rc" -eq 1 ] || return 1
  # An empty --log-file value.
  rc=0
  out=$(_check_log "$t" "") || rc=$?
  [ "$rc" -eq 1 ] || return 1
  # A log with no META|autonomy line.
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" unacknowledged "$out" "$rc" || return 1
  # A log that does not exist, and one that is a directory.
  rc=0
  out=$(_check_log "$t" "$t/logs/absent.log") || rc=$?
  [ "$rc" -eq 1 ] || return 1
  rc=0
  out=$(_check_log "$t" "$t/logs") || rc=$?
  [ "$rc" -eq 1 ] || return 1
  # An unknown value.
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" "Auto"
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" unacknowledged "$out" "$rc" || return 1
  # --log-file with no value, and --log-file on record: usage errors.
  _expect_rc 2 _env "$t" bash "$RISK_SH" check "$TID" "$(_notes "$t")" --log-file || return 1
  _expect_rc 2 _env "$t" bash "$RISK_SH" record "$TID" "$(_notes "$t")" --log-file "$(_log "$t")"
}

# The strictest line wins: a line an agent appends cannot loosen the gate.
test_appended_auto_line_does_not_loosen() {
  local t out rc
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" semi-auto auto
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" unacknowledged "$out" "$rc" || return 1
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto manual
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" unacknowledged "$out" "$rc"
}

# The reasons that say the record cannot be trusted stop in every mode.
test_auto_integrity_reasons_still_stop() {
  local t out rc sha dir
  # hand-edit
  t=$(_mk)
  _write_notes "$t" ACKNOWLEDGED
  _mode "$t" auto
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" hand-edit "$out" "$rc" || return 1
  [ "$(_acks "$t")" = "0" ] || return 1
  # section-removed
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  _record "$t" >/dev/null || return 1
  _write_notes "$t" none
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" section-removed "$out" "$rc" || return 1
  # provenance: an acknowledgement that is not a person's
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  sha=$(_sha "$t")
  jq -c --arg r "$sha" '.regression_acks = [{risk: $r, provenance: "policy", by: "x", at: "2026-01-01T00:00:00Z"}]' \
    "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  rc=0
  out=$(_check_log "$t") || rc=$?
  _expect_hold "$t" provenance "$out" "$rc" || return 1
  # record-failed
  [ "$(id -u)" != "0" ] || {
    echo "record-failed skipped as root" >&2
    return 0
  }
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  dir=$(dirname "$(_manifest "$t")")
  chmod 444 "$(_manifest "$t")"
  chmod 555 "$dir"
  rc=0
  out=$(_check_log "$t" 2>/dev/null) || rc=$?
  chmod 755 "$dir"
  chmod 644 "$(_manifest "$t")"
  _expect_hold "$t" record-failed "$out" "$rc"
}

# A changed risk and an earlier unacknowledged version are about the
# acknowledgement, so auto records them; a hand edit beside them still stops.
test_auto_changed_and_earlier_risk_are_recorded() {
  local t out rc first second
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  first=$(_sha "$t")
  _record "$t" >/dev/null || return 1
  _human_ack "$t" "$first"
  out=$(_check_log "$t") || return 1
  grep -qx 'REGRESSION_RISK_GATE=pass' <<<"$out" || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "0" ] || return 1
  # risk-changed
  _write_notes "$t" UNACKNOWLEDGED "the prior fix is replaced outright"
  second=$(_sha "$t")
  rc=0
  out=$(_check_log "$t") || rc=$?
  [ "$rc" -eq 0 ] || return 1
  grep -qx 'REGRESSION_RISK_GATE=recorded' <<<"$out" || return 1
  grep -qx 'REGRESSION_RISK_REASON=risk-changed' <<<"$out" || return 1
  [ "$(jq -r 'select(.event == "regression-risk-recorded") | .data.risk' "$t/logs/${TID}-outbox.jsonl")" = "$second" ] || return 1
  # earlier-risk: the acknowledged text is put back
  _write_notes "$t" UNACKNOWLEDGED
  rc=0
  out=$(_check_log "$t") || rc=$?
  [ "$rc" -eq 0 ] || return 1
  grep -qx 'REGRESSION_RISK_REASON=earlier-risk' <<<"$out" || return 1
  grep -qx "REGRESSION_RISK_ID=${second:0:12}" <<<"$out" || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "1" ] || return 1
  [ "$(_acks "$t")" = "1" ] || return 1
  # The same in semi-auto holds, as before.
  local u
  u=$(_mk)
  cp "$(_manifest "$t")" "$(_manifest "$u")"
  cp "$(_notes "$t")" "$(_notes "$u")"
  _mode "$u" semi-auto
  rc=0
  out=$(_check_log "$u") || rc=$?
  _expect_hold "$u" earlier-risk "$out" "$rc" || return 1
  # A hand-edited status beside a changed risk stops in auto too.
  _write_notes "$t" ACKNOWLEDGED "a third version of the risk"
  rc=0
  out=$(_check_log "$t") || rc=$?
  [ "$rc" -eq 1 ] || return 1
  grep -qx 'REGRESSION_RISK_REASON=hand-edit' <<<"$out" || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "1" ]
}

# What cannot be evaluated is still exit 2 in auto mode.
test_auto_unreadable_inputs_never_pass() {
  local t
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  echo 'not json' >"$(_manifest "$t")"
  _expect_rc 2 _check_log "$t" || return 1
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  _mode "$t" auto
  _expect_rc 2 env -u REPOS_ROOT CLAUDE_SKILLS_LIB="$LIB_DIR" TICKET_TMP_DIR="$t/tmp" bash "$RISK_SH" check "$TID" "$(_notes "$t")" --log-file "$(_log "$t")" || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "0" ]
}

# No section and nothing recorded is `clear` in auto mode, with no record.
test_auto_no_risk_is_clear() {
  local t out
  t=$(_mk)
  _write_notes "$t" none
  _mode "$t" auto
  out=$(_check_log "$t") || return 1
  grep -qx 'REGRESSION_RISK_GATE=clear' <<<"$out" || return 1
  [ "$(_events "$t" regression-risk-recorded)" = "0" ] || return 1
  [ "$(_log_count "$t" 'regression-risk')" = "0" ]
}

test_skill_passes_the_log_and_keeps_the_stop_rule() {
  local impl="$PLUGIN_DIR/skills/ticket-implement/SKILL.md"
  grep -q 'lib/regression-risk.sh check "{TICKET-ID}" "{TICKET_DIR}/notes.md" --log-file "\$TAP_LOG"' "$impl" || return 1
  grep -q 'Only a person clears a stop: never edit the section, and never run the command the output names\.' "$impl" || return 1
  ! grep -q 'Only a person clears this gate' "$impl"
}

# ── skill prose ──────────────────────────────────────────────────────────────

test_skills_call_the_scripts_and_drop_the_hand_edit() {
  local impl="$PLUGIN_DIR/skills/ticket-implement/SKILL.md" exec="$PLUGIN_DIR/skills/ticket-appraise-exec/SKILL.md"
  grep -q 'lib/regression-risk.sh check' "$impl" || return 1
  # Step 3.5 writes and records the section through regression-guard.sh (#823).
  local guard="$LIB_DIR/regression-guard.sh"
  grep -q 'lib/regression-guard.sh write' "$exec" || return 1
  grep -q 'regression-risk.sh" record' "$guard" || return 1
  ! grep -q 'Status:\*\* ACKNOWLEDGED' "$impl" || return 1
  ! grep -qi 'change Status to' "$impl" "$exec" "$guard" || return 1
  grep -q 'regression-ack.sh' "$exec" || return 1
  # The line the skill writes into notes.md is the boilerplate the
  # fingerprint drops: a notes.md built from the template fingerprints the
  # same with and without it.
  local t a line
  t=$(_mk)
  _write_notes "$t" UNACKNOWLEDGED
  a=$(_sha "$t")
  line=$(grep -m1 'A person acknowledges' "$guard" | sed -n 's/.*\(→ A person acknowledges.* An edit here does not\.\).*/\1/p' | sed "s/%s/$TID/")
  [ -n "$line" ] || return 1
  sed -i '/^→ /d' "$(_notes "$t")"
  [ "$(_sha "$t")" = "$a" ] || return 1
  printf '%s\n' "$line" >>"$t/line"
  sed -i "/^\*\*Status:\*\*/r $t/line" "$(_notes "$t")"
  [ "$(_sha "$t")" = "$a" ]
}

_run "no Regression Risk section and nothing recorded: clear" test_no_section_is_clear
_run "unacknowledged risk holds with a gate-stop, one gate-held event, and is recorded" test_unacknowledged_holds
_run "a hand-edited ACKNOWLEDGED status no longer clears the gate" test_hand_edit_does_not_clear
_run "the status line is not part of the fingerprint; the table is" test_status_edit_keeps_fingerprint
_run "section deleted after being recorded still holds" test_section_deleted_after_record_holds
_run "section renamed after being recorded still holds" test_section_renamed_after_record_holds
_run "section deleted after the gate first saw it still holds" test_section_deleted_after_first_check_holds
_run "a heading of another level or case is still the section" test_heading_level_and_case
_run "risk text on a **Status:**-prefixed line changes the fingerprint" test_status_prefixed_text_is_fingerprinted
_run "risk text on a → line changes the fingerprint; only the fixed lines are dropped" test_arrow_prefixed_text_is_fingerprinted
_run "a → line added after the acknowledgement re-holds" test_added_arrow_line_reholds
_run "reverting notes.md to acknowledged text does not clear a later risk" test_revert_to_acked_text_still_holds
_run "the recorded history is append-only" test_record_is_append_only
_run "a record write failure holds, and record itself fails" test_record_write_failure_holds
_run "ticket-implement stops on any non-zero exit of the gate" test_skill_treats_any_nonzero_as_stop
_run "a section with an ESC sequence is refused and never printed" test_escape_sequence_refused
_run "direction-override and C1 control characters are refused" test_bidi_and_c1_refused
_run "ordinary non-ASCII text is shown and accepted" test_plain_unicode_accepted
_run "a version recorded with ESC sequences keeps no text and is shown as withheld" test_recorded_unsafe_version_is_withheld
_run "a stored text that does not hash to its id is refused" test_stored_text_must_match_its_id
_run "the current version is shown from notes.md, not the manifest copy" test_current_version_is_shown_from_notes
_run "a recorded risk whose id is not a sha256 holds and is refused" test_non_sha_risk_id_refused
_run "a host whose grep has no -P still refuses ESC and still accepts plain text" test_no_pcre_grep_still_refuses
_run "a failing validator (iconv) is a refusal" test_validator_failure_is_refusal
_run "invalid UTF-8 and a lone C1 byte are refused" test_invalid_utf8_refused
_run "regression_risk_plain accepts text and rejects every control class" test_plain_predicate
_run "an unparseable manifest, a NUL byte and failing tools never pass the gate" test_unreadable_inputs_never_pass
_run "a repeated hold emits gate-held once per risk" test_hold_event_once_per_risk
_run "the gate does not evaluate without REPOS_ROOT (exit 2)" test_check_needs_repos_root
_run "the actuator clears the gate and records provenance, who and when" test_ack_clears_and_records_provenance
_run "an exported REPOS_ROOT that disagrees with ./CLAUDE.md is refused (#818)" test_ack_refuses_repos_root_mismatch
_run "no manifest under REPOS_ROOT is refused, never created (#818)" test_ack_refuses_missing_manifest
_run "the prompt names the manifest the acknowledgement goes into (#818)" test_ack_prompt_names_target_manifest
_run "a REPOS_ROOT with an escape sequence is refused and never printed (#818)" test_ack_refuses_non_plain_repos_root
_run "a wrong, empty or generic answer records nothing" test_wrong_answer_records_nothing
_run "a repeat acknowledgement is a no-op" test_repeat_ack_is_noop
_run "no section and nothing recorded: nothing to acknowledge (exit 5)" test_no_section_nothing_to_ack
_run "a changed risk re-holds until it is acknowledged again" test_changed_risk_reholds
_run "a person can acknowledge a recorded risk whose section was removed" test_person_acknowledges_a_removed_section
_run "no terminal: refused even with the agent variables unset and the id on stdin" test_no_tty_refused_even_with_env_unset
_run "the actuator refuses an agent session even at a terminal" test_agent_session_refused
_run "the actuator refuses a fleetd worker even at a terminal" test_fleet_worker_refused
_run "there is no flag or variable that skips the checks" test_no_bypass_flag
_run "the manifest writer refuses agent context and non-human provenance" test_writer_refuses_agent_and_non_human
_run "a fact whose provenance is not human does not pass" test_non_human_fact_holds
_run "a pipeline-log line does not clear the gate" test_log_line_does_not_clear
_run "skill prose calls the scripts and no longer tells anyone to edit the status" test_skills_call_the_scripts_and_drop_the_hand_edit
_run "auto: an unacknowledged risk is recorded, not gated, and no acknowledgement is written" test_auto_unacknowledged_is_recorded_not_gated
_run "auto: a re-run adds no second regression-risk-recorded record" test_auto_rerun_adds_no_second_record
_run "auto: no acknowledgement is written in an agent or fleetd-worker context" test_auto_writes_no_acknowledgement_in_any_context
_run "semi-auto and manual: an unacknowledged risk stops as before" test_semi_auto_and_manual_hold_as_before
_run "no log, no mode line, an unknown value or the environment: the gate holds" test_unreadable_mode_gates
_run "an appended looser mode line does not loosen the gate" test_appended_auto_line_does_not_loosen
_run "auto: hand-edit, section-removed, provenance and record-failed still stop" test_auto_integrity_reasons_still_stop
_run "auto: a changed and an earlier risk are recorded; a hand edit beside them stops" test_auto_changed_and_earlier_risk_are_recorded
_run "auto: what cannot be evaluated is still exit 2" test_auto_unreadable_inputs_never_pass
_run "auto: no section and nothing recorded is clear, with no record" test_auto_no_risk_is_clear
_run "ticket-implement passes --log-file and keeps the stop rule" test_skill_passes_the_log_and_keeps_the_stop_rule

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
