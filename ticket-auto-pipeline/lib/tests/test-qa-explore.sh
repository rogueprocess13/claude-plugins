#!/usr/bin/env bash
# test-qa-explore.sh — lib/qa-explore.sh, the script behind /ticket-qa, and
# the two options it uses of verify-env-up.sh (--no-seed, --lock-id).
#
# Runs over the workspace of test-verify-env-up.sh: real git repositories and
# the real lock, a stub env-start.sh and port probe. The agent's two files are
# written by the test.
#
# Usage: bash test-qa-explore.sh
set -eo pipefail

QT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test-verify-env-up.sh
VERIFY_ENV_UP_TEST_LIB_ONLY=1 source "$QT_DIR/test-verify-env-up.sh"

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_is() { if [ "$2" = "$3" ]; then _ok "$1"; else _ko "$1: want '$2', got '$3'"; fi; }
unset CLAUDE_CODE_SESSION_ID UAT_TEST_PASSWORD LOCAL_URL WIKI_ROOT TICKETS_ROOT TICKET_ID
trap '_ws_rm' EXIT

# A bug ticket that passed VERIFY, its run ended. The seed step would fail.
_qa_ws() {
  _ws_new
  _up_case up_ok_all
  export STUB_SEED_RC=1 REPOS_ROOT="$WS/repos"
  unset TAP_LOG
  LOGF="$WS/logs/$TID-pipeline.log"
  printf 'REPOS_ROOT = %s\nLOCAL_URL = http://localhost:3000\nUAT_TEST_PASSWORD = hunter22\n' "$WS/repos" >"$WS/tickets/CLAUDE.md"
  TD="$WS/tickets/$TID--fix"
  mkdir -p "$TD"
  printf '# T-4\n**Labels:** bug\n**User:** tester@example.com\nThe total is wrong.\nPassword: opensesame\nsign in as boss@example.com / letmein\n' >"$TD/context.md"
  printf 'SECRET-PLAN\n- Repos: svc-a | Branch: %s | Worktree: %s | Mode: simple-fix\n' "$VE_BRANCH" "$WS/repos/svc-a" >"$TD/notes.md"
  printf '## Orders\nclick Orders\n' >"$WS/tickets/nav-hints.md"
  printf '## Rules\ntotals round up\n' >"$WS/tickets/app-knowledge.md"
  {
    echo '2026-11-01T10:00:00Z|VERIFY|load-context|done|mode=browser'
    echo '2026-11-01T10:05:00Z|META|qa-supporting|info|checks=4;criterion_fails=0;observations=2'
    echo '2026-11-01T10:06:00Z|VERIFY|verify|done|PASS'
    echo '2026-11-01T10:20:00Z|META|outcome|info|completed: STEP_6'
  } >"$LOGF"
  echo '{"seq":1}' >"$WS/logs/$TID-outbox.jsonl"
  BEFORE=$(_ticket_sum)
}
_ticket_sum() { (cd "$WS" && find "logs/$TID-pipeline.log" "logs/$TID-outbox.jsonl" "tickets/$TID--fix" -type f -exec sha256sum {} + | sort); }
_qa() { # <args>: from the tickets root; sets OUT, ERR, RC
  RC=0
  OUT=$(cd "$WS/tickets" && bash "$WS/lib/qa-explore.sh" "$@" 2>"$WS/err") || RC=$?
  ERR=$(cat "$WS/err")
}
_val() { sed -n "s/^$1=//p" <<<"$OUT"; }
_prep() {
  _qa prepare "$TID" "$@"
  RUN=$(_val QA_RUN) RID=$(_val QA_RUN_ID)
}
_plan() { printf 'Q1 | reopen | do it twice | right both times\nQ2 | negative | empty name | refused\nQ3 | route | from the menu | the same total\n' >"$RUN/agent/checklist.md"; }
_found() { printf 'Q1 | ok | right\nQ2 | finding | saved, the row is empty\nQ3 | not-run | no second way in\n\nFiles Read: context.md\n' >"$RUN/agent/findings.md"; }
_refused() { # <name> <text>
  if [ "$RC" = 1 ] && grep -q "$2" <<<"$ERR"; then _ok "$1"; else _ko "$1 (rc $RC): $OUT $ERR"; fi
}
_no_run_left() { ! compgen -G "$WS/scratch/qa-*" >/dev/null; }

echo "=== a whole run ==="
_qa_ws
_prep
_is "prepare: exit" 0 "$RC"
_is "prepare: the agent's folder holds the inputs only" "context.md knowledge.md login.txt navigation.md" "$(ls "$RUN/agent" | paste -sd ' ')"
_is "prepare: the folder is private" 700 "$(stat -c %a "$RUN")"
_is "prepare: the user of the ticket" tester@example.com "$(_val QA_USER)"
_is "prepare: lines left out" 2 "$(_val QA_LINES_REMOVED)"
! grep -rqE 'opensesame|letmein|SECRET-PLAN' "$RUN/agent" && grep -q 'total is wrong' "$RUN/agent/context.md" &&
  _ok "prepare: no password or plan text reaches the agent" || _ko "prepare: agent folder"
! grep -q hunter22 <<<"$OUT$ERR" && grep -q 'password: hunter22' "$RUN/agent/login.txt" &&
  _ok "prepare: the password is in login.txt only" || _ko "prepare: password"
grep -q 'click Orders' "$RUN/agent/navigation.md" && grep -q 'round up' "$RUN/agent/knowledge.md" &&
  _ok "prepare: navigation and knowledge pages" || _ko "prepare: pages"
_qa up --run "$RUN"
_refused "up: refused before the seal" 'seal the checklist first'
[ ! -s "$STUB_CALLS" ] && _ok "up: nothing started before the seal" || _ko "up: started"
_plan
_qa seal --run "$RUN"
_is "seal" "0 QA_ROWS=3" "$RC $OUT"
_qa up --run "$RUN"
_is "up: exit, with the seed step left out" "0 QA_SERVED=checked" "$RC $OUT"
_is "up: the lock has QA's own name" "QA-$TID" "$(_lock_ticket)"
[ -s "$STUB_CALLS" ] && _ok "up: the stack was started" || _ko "up: env-start.sh did not run"
_found
_qa done --run "$RUN"
_is "done: exit" 0 "$RC"
grep -qx 'FINDING Q2 (negative): saved, the row is empty' <<<"$OUT" && grep -q 'QA_RESULT ok=1 finding=1 not-run=1 (route=1)' <<<"$OUT" &&
  grep -qx 'QA_VERIFY_OBSERVATIONS=2' <<<"$OUT" && _ok "done: findings and counts" || _ko "done: $OUT"
_lock_held && _ko "done: lock still held" || _ok "done: lock released"
_no_run_left && _ok "done: the private folder is gone" || _ko "done: folder left"
grep -q 'the row is empty' "$WS/logs/qa-findings-$RID.md" && ! grep -rq hunter22 "$WS/logs" &&
  _ok "done: findings kept, no password" || _ko "done: kept file"
_is "the ticket is byte for byte as before" "$BEFORE" "$(_ticket_sum)"
_qa report
grep -q 'unlabelled 1' <<<"$OUT" && grep -q 'label every finding' <<<"$OUT" && _ok "report: unlabelled, no decision" || _ko "report: $OUT"
_qa label "$RID" Q1 new
_refused "label: only a finding has a label" 'no finding Q1'
_qa label "$RID" Q2 noise
_qa label "$RID" Q2 new
_qa report
grep -q 'new 1 on 1 tickets, known 0, noise 0, unlabelled 0' <<<"$OUT" && _ok "label: the last one counts" || _ko "label: $OUT"
_ws_rm

echo "=== secrets ==="
_qa_ws
cat >"$TD/context.md" <<'CTX'
**Labels:** bug
**User:** tester@example.com
keep: the password field rejects a long name
Password:

leak-next-line
## Credentials
leak-under-heading
keep: after the heading
| User | Password |
|---|---|
| bob | leak-cell |
keep: after the table
the password is leak-sentence
curl -H "Authorization: Bearer leak-bearer"
open https://bob:leak-url@example.com/x
use ghp_leakprefix1 here
type hunter22 in the box
keep: task-12 is done
## Login secret

| who | word |
|---|---|
| bob | leak-after-heading-table |
keep: after the second table
Token:
```
leak-in-fence-1

leak-in-fence-2
```
keep: after the fence
## Credentials

Password:
leak-after-two-labels
keep: after two labels
## Credentials
**Password:**
```
leak-after-two-labels-fenced
```
keep: after two labels and a fence
CTX
printf 'Password:\r\nleak-crlf\r\nkeep: after crlf\r\n' >>"$TD/context.md"
printf '## Login\ntoken = leak-knowledge\nkeep: rules\n' >"$WS/tickets/app-knowledge.md"
_prep
! grep -rqE 'leak|hunter22' "$RUN/agent/"*.md && [ "$(grep -rh '^keep' "$RUN/agent/"*.md | wc -l)" = 10 ] &&
  _ok "filter: every secret line is out, the others stay" || _ko "filter: $(cat "$RUN/agent/"*.md)"
_plan
_qa seal --run "$RUN"
_qa up --run "$RUN"
_found
sed -i 's/saved, the row/typed hunter22 twice, the row/' "$RUN/agent/findings.md"
echo 'user: x' >"$RUN/agent/login.txt" # the agent can write it
_qa done --run "$RUN"
[ "$RC" = 0 ] && grep -q 'typed \[REDACTED\] twice' <<<"$OUT" && ! grep -rq hunter22 "$WS/logs" && ! grep -q hunter22 <<<"$OUT$ERR" &&
  _ok "done: a password in a finding is redacted" || _ko "done: redaction: $OUT $ERR"
_ws_rm
_qa_ws
_prep
_plan
_qa seal --run "$RUN"
_qa up --run "$RUN"
_found
rm "$RUN/secret"
_qa done --run "$RUN"
_refused "done: no password to redact with" 'nothing kept'
! compgen -G "$WS/logs/qa-*" >/dev/null && ! grep -q 'row is empty' <<<"$OUT$ERR" && _no_run_left &&
  _ok "done: nothing kept or shown then" || _ko "done: kept: $OUT $ERR"
_ws_rm
# The log folder cannot be written: still cleaned up, and the findings shown.
_qa_ws
_prep
_plan
_qa seal --run "$RUN"
_qa up --run "$RUN"
_found
mkdir "$WS/logs/qa-labels.tsv"
_qa done --run "$RUN"
_refused "a failed write" 'are not kept'
grep -q 'the row is empty' <<<"$ERR" && _no_run_left && ! _lock_held &&
  _ok "a failed write: findings shown, folder and lock gone" || _ko "a failed write: $ERR"
_ws_rm

echo "=== refusals before anything is made ==="
_qa_ws
_try() { # <name> <text> [args]
  local name="$1" text="$2"
  shift 2
  _prep "$@"
  _refused "$name" "$text"
  _no_run_left || _ko "$name: a folder was left"
}
export CLAUDE_CODE_SESSION_ID=sess-1
echo 'SESSION_ID=sess-1' >"$WS/scratch/ticket-auto-OTHER-9-spawn-meta.txt"
_try "a session that ran a pipeline ticket" 'start a new session'
echo 'SESSION_ID=sess-2' >"$WS/scratch/ticket-auto-OTHER-9-spawn-meta.txt"
_prep
_is "another session's ticket is no reason" 0 "$RC"
_qa stop --run "$RUN"
unset CLAUDE_CODE_SESSION_ID
export FLEET_WORKER_PID=1
_try "a fleetd worker" 'a person starts this'
unset FLEET_WORKER_PID
sed -i 's/ bug$/ feature/' "$TD/context.md"
_try "not a bug" 'not a bug ticket'
sed -i 's/ feature$/ bug/' "$TD/context.md"
sed -i 's/mode=browser/mode=build-only/' "$LOGF"
_try "not a browser ticket" 'browser tickets only'
sed -i 's/mode=build-only/mode=browser/' "$LOGF"
echo '2026-11-01T11:00:00Z|IMPLEMENT|implement|start|again' >>"$LOGF"
_try "a run in progress" 'still seems to be running'
touch -d '1 hour ago' "$LOGF"
_prep
_is "a run that stopped long ago is no reason" 0 "$RC"
_qa stop --run "$RUN"
echo '2026-11-01T12:00:00Z|VERIFY|verify|fail|no' >>"$LOGF"
_try "VERIFY failed last" 'did not pass'
sed -i '$d' "$LOGF"
touch -d '1 hour ago' "$LOGF"
sed -i '/UAT_TEST_PASSWORD/d' "$WS/tickets/CLAUDE.md"
_try "no password configured" 'never type it in the chat'
sed -i '/\*\*User/d; s/boss@/a@example.com b@/' "$TD/context.md"
_try "several users named" 'several users'
_prep --no-login
[ "$RC" = 0 ] && [ ! -e "$RUN/agent/login.txt" ] && _ok "--no-login: no login.txt" || _ko "--no-login (rc $RC): $ERR"

echo "=== seal and run folder ==="
for bad in '' 'Q1 | reopen | a' 'Q1 | speed | a | b' $'Q1 | reopen | a | b\nQ1 | route | a | b' \
  "$(for i in 1 2 3 4 5 6 7 8 9; do echo "Q$i | reopen | a | b"; done)"; do
  printf '%s\n' "$bad" >"$RUN/agent/checklist.md"
  _qa seal --run "$RUN"
  _refused "seal: refused: ${bad:0:24}" 'checklist.md: '
done
for dir in "$WS/tickets" "$WS/scratch" "$WS/scratch/qa-x/../../logs" "$RUN/agent"; do
  _qa stop --run "$dir"
  _refused "stop: not a run folder: ${dir#"$WS"}" 'not a QA run folder'
done
[ -d "$WS/logs" ] && [ -d "$RUN" ] && _ok "stop: nothing was removed" || _ko "stop: removed something"
_ws_rm

echo "=== runs that do not count ==="
_started() {
  _qa_ws
  _prep
  _plan
  _qa seal --run "$RUN"
  _qa up --run "$RUN"
  _found
}
_not_counted() { # <name> <text>
  _qa done --run "$RUN"
  _refused "$1" "$2"
  grep -q $'\trun\t-\trefused\t' "$WS/logs/qa-labels.tsv" && ! grep -q $'\tfinding\t' "$WS/logs/qa-labels.tsv" &&
    _no_run_left && _ok "$1: no finding counted, folder gone" || _ko "$1: $(cat "$WS/logs/qa-labels.tsv")"
  [ "$BEFORE" = "$(_ticket_sum)" ] && _ok "$1: ticket unchanged" || _ko "$1: ticket changed"
}
_started
echo 'Q4 | reopen | added later | fits' >>"$RUN/agent/checklist.md"
_not_counted "a checklist changed after the seal" 'changed after it was sealed'
_lock_held && _ko "changed checklist: lock still held" || _ok "changed checklist: lock released"
_ws_rm
# The lock went to another ticket meanwhile: QA must not stop that holder.
_started
(source "$WS/lib/verify-lock.sh" && verify_lock_release && verify_lock_acquire OTHER-9 5) >/dev/null 2>&1
_not_counted "a lost lock" 'lock was lost'
_is "a lost lock: the other holder keeps it" OTHER-9 "$(_lock_ticket)"
_ws_rm
_started
(source "$WS/lib/verify-lock.sh" && verify_lock_release && VERIFY_LOCK_OWNER_PID=1 verify_lock_acquire "QA-$TID" 5) >/dev/null 2>&1
_qa stop --run "$RUN"
_is "stop: another session's QA run of the ticket keeps its lock" "QA-$TID" "$(_lock_ticket)"
_ws_rm

echo "=== the stack does not start ==="
_qa_ws
_prep
_plan
_qa seal --run "$RUN"
export STUB_ENVSTART_RC=3
_qa up --run "$RUN"
_refused "env-start.sh fails" 'VERIFY_ENV_START_FAILED'
_lock_held && _ko "env-start.sh fails: lock held" || _ok "env-start.sh fails: lock released"
_is "env-start.sh fails: ticket unchanged" "$BEFORE" "$(_ticket_sum)"
_qa stop --run "$RUN"
_no_run_left && _ok "stop: the folder is gone" || _ko "stop: folder left"
unset STUB_ENVSTART_RC
sed -i "s#Branch: $VE_BRANCH#Branch: feat/T-4-gone#" "$TD/notes.md"
_prep
_plan
_qa seal --run "$RUN"
_qa up --run "$RUN"
_refused "the branch is gone" 'feat/T-4-gone any more'
_lock_held && _ko "the branch is gone: lock held" || _ok "the branch is gone: lock released"
_qa stop --run "$RUN"
_ws_rm

echo "=== report ==="
_qa_ws
F="$WS/logs/qa-labels.tsv"
_row() { printf 't\t%s\t%s\t%s\t%s\t-\t%s\t600\n' "$@" >>"$F"; }
_fill() { # <tickets> <label>...: one counted run per ticket, finding i in run i
  local i=0 l
  : >"$F"
  for i in $(seq 1 "$1"); do printf 't\tA-%s\tr%s\trun\t-\tcounted\tx\t600\n' "$i" "$i" >>"$F"; done
  shift
  i=0
  for l in "$@"; do
    i=$((i + 1))
    _row "A-$i" "r$i" finding Q1 seen
    _row "A-$i" "r$i" label Q1 "$l"
  done
  _qa report
}
_fill 9 new new new
grep -q 'more tickets are needed' <<<"$OUT" && _ok "9 tickets: no decision" || _ko "9 tickets: $OUT"
_fill 10 new new new noise noise
grep -q 'numbers support' <<<"$OUT" && grep -q 'Average time: 10 minutes' <<<"$OUT" && _ok "10 tickets, 3 new, 2 noise: go" || _ko "go: $OUT"
_fill 10 new new new noise noise noise
grep -q 'do not support' <<<"$OUT" && _ok "half is noise: stop" || _ko "half noise: $OUT"
_fill 10 new new known
grep -q 'do not support' <<<"$OUT" && _ok "2 new: stop" || _ko "2 new: $OUT"
_fill 10 new
_row A-1 r1 finding Q2 seen
_row A-1 r1 label Q2 new
_row A-1 r1 finding Q3 seen
_row A-1 r1 label Q3 new
_qa report
grep -q 'do not support' <<<"$OUT" && _ok "3 new on one ticket: stop" || _ko "one ticket: $OUT"
_ws_rm
_up_unenv

echo "=== the agent has no shell ==="
A="$QT_DIR/../../agents/ticket-qa-agent.md"
tools=$(sed -n 's/^tools: //p' "$A")
! grep -qE 'Bash|Edit|Agent|Skill|Grep|Glob|evaluate|file_upload|run_code' <<<"$tools" && grep -q 'Read, Write' <<<"$tools" &&
  _ok "ticket-qa-agent: read, write and the browser" || _ko "ticket-qa-agent tools: $tools"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
