#!/usr/bin/env bash
# test-planner-entity-adopt.sh — Tests for the create path's re-entry:
# planner_entity_prepare_create and planner_entity_mark_created
# (planner-ticket-validate.sh), planner_linear_find_marked_issues
# (planner-linear-api.sh) and their call sites in the Epic Gen and Ticket Gen
# prompts.
#
# An intent file left at status `intent` after a create call says nothing
# about whether the tracker made the issue. A second create then made a
# second issue. Every create now carries one marker line with a nonce that is
# stored in the intent file first, and a later run looks that line up.
#
# Pinned here:
#   1. A first call stores a nonce and its time and prints the marker line;
#      it asks the tracker nothing.
#   2. An intent that already holds a nonce is looked up. One issue of the
#      team that holds the exact line and was created at or after the stored
#      time is adopted: the intent becomes `created` with that id, and the
#      same marker is printed.
#   3. No such issue: a new nonce, and the caller creates.
#   4. Never adopted: an issue with the same title and no marker, the marker
#      inside a longer line, an issue older than the nonce, a nonce of
#      another shape.
#   5. Two issues with the line, or a lookup the tracker did not answer in
#      full: rc 1, nothing adopted, the intent file unchanged.
#   6. The lookup reads every page, and gives up (rc 1) on a page it cannot
#      read.
#   7. planner_entity_mark_created replaces the file in one step, keeps the
#      nonce, and records the id over a file that is not JSON.
#   8. A run that created an issue and stopped before it recorded the id
#      creates no second issue on the next run.
#   9. Both prompts call planner_entity_prepare_create before they create,
#      and check planner_entity_mark_created.
#
# No test reaches a tracker: planner_linear_graphql is a function over a
# JSON file in the scratch folder, and a real call fails the test.
#
# Run: bash ticket-planner/lib/tests/test-planner-entity-adopt.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
export CLAUDE_PLUGIN_ROOT
CLAUDE_PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)"
unset LINEAR_API_KEY
export LINEAR_API_URL="http://127.0.0.1:9/not-a-tracker"

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-linear-api.sh"
source "${LIB_DIR}/planner-ticket-validate.sh"
source "${LIB_DIR}/branch-directive-gen.sh"
source "${LIB_DIR}/planner-phase-prompts.sh"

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

# ── The tracker stand-in ─────────────────────────────────────────────────
# TRACKER is a JSON array of {identifier, createdAt, description, title}.
# The stand-in answers the marked-issue query (team and createdAt filter,
# pages of PAGE issues) and the create mutation, and counts both.
TRACKER="${WORK}/tracker.json"
CALLS="${WORK}/calls"
PAGE=50
FIND_FAIL=""
CREATE_MODE="ok"
_tracker_reset() {
  echo '[]' >"$TRACKER"
  : >"$CALLS"
  FIND_FAIL=""
  CREATE_MODE="ok"
}
_tracker_add() {
  local id="$1" created="$2" description="$3" title="${4:-a title}" tmp="${TRACKER}.tmp"
  jq -c --arg id "$id" --arg c "$created" --arg d "$description" --arg t "$title" \
    '. + [{identifier: $id, createdAt: $c, description: $d, title: $t}]' "$TRACKER" >"$tmp" && mv -f "$tmp" "$TRACKER"
}
_calls() { grep -c "^$1" "$CALLS"; }
planner_linear_graphql() {
  local payload="$1" query
  query=$(jq -r '.query' <<<"$payload")
  case "$query" in
  *"issues("*)
    echo "find $(jq -c '.variables' <<<"$payload")" >>"$CALLS"
    if [ "$FIND_FAIL" = "rc" ]; then
      return 1
    fi
    if [ "$FIND_FAIL" = "shape" ]; then
      echo '{"data":{"issues":null}}'
      return 0
    fi
    jq -c --argjson v "$(jq -c '.variables' <<<"$payload")" --argjson page "$PAGE" --arg fail "$FIND_FAIL" '
      ($v.after // "0" | tonumber) as $from
      | [.[] | select((.createdAt[0:19] + "Z") >= $v.filter.createdAt.gte)] as $all
      | {data: {issues: {
          nodes: ($all[$from:$from + $page] | map({identifier, createdAt, description})),
          pageInfo: {hasNextPage: (($from + $page) < ($all | length)),
                     endCursor: (if $fail == "cursor" then null else (($from + $page) | tostring) end)}}}}' "$TRACKER"
    return 0
    ;;
  *"issueCreate("*)
    echo "create" >>"$CALLS"
    local n id
    n=$(jq 'length' "$TRACKER")
    id="CRE-$((900 + n))"
    _tracker_add "$id" "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" \
      "$(jq -r '.variables.input.description' <<<"$payload")" "$(jq -r '.variables.input.title' <<<"$payload")"
    if [ "$CREATE_MODE" = "lost" ]; then
      return 1
    fi
    jq -nc --arg id "$id" '{data: {issueCreate: {success: true, issue: {id: "u", identifier: $id}}}}'
    return 0
    ;;
  esac
  echo "unexpected tracker call: $query" >&2
  echo "other" >>"$CALLS"
  return 1
}
# planner_linear_create_issue resolves labels, projects and parents through
# the tracker; the create under test needs none of that.
_create() {
  local title="$1" description="$2" payload
  payload=$(jq -nc --arg t "$title" --arg d "$description" \
    '{query: "mutation CreateIssue($input: IssueCreateInput!) { issueCreate(input: $input) { success issue { id identifier } } }",
      variables: {input: {teamId: "team-1", title: $t, description: $d}}}')
  planner_linear_graphql "$payload"
}

INIT="INIT-1700000000-8201"
TEAM="11111111-2222-3333-4444-555555555555"
planner_state_init "$INIT" "an idea" >/dev/null
LOG=$(planner_state_log "$INIT")
intent() { echo "${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/.intents/$1.json"; }
field() { jq -r --arg f "$2" '.[$f] // ""' "$(intent "$1")"; }
MARKER_RE='^<!-- ticket-planner create nonce=[0-9a-f]{32} -->$'
OLD_NONCE="0123456789abcdef0123456789abcdef"
OLD_MARKER="<!-- ticket-planner create nonce=${OLD_NONCE} -->"
# An intent a run left behind: a create call was sent, no outcome recorded.
_left_behind() {
  local key="$1" nonce="${2:-$OLD_NONCE}" at="${3:-2026-01-01T10:00:00Z}"
  mkdir -p "$(dirname "$(intent "$key")")"
  jq -nc --arg k "$key" --arg n "$nonce" --arg at "$at" \
    '{initiative_id: "x", entity_key: $k, status: "intent", create_nonce: $n, create_nonce_at: $at}' >"$(intent "$key")"
}

echo "=== planner entity adopt tests ==="

if ! declare -f planner_entity_prepare_create >/dev/null || ! declare -f planner_linear_find_marked_issues >/dev/null; then
  fail "planner_entity_prepare_create and planner_linear_find_marked_issues are defined" "missing"
  planner_entity_prepare_create() { return 0; }
  planner_linear_find_marked_issues() { return 0; }
fi

echo "--- 1. a first call ---"
_tracker_reset
planner_record_intent "$INIT" "TicketGen" "ticket" "ticket-a"
rc=0
m=$(planner_entity_prepare_create "$INIT" "ticket-a" "$TEAM" 2>"${WORK}/err") || rc=$?
if [ "$rc" -eq 0 ] && [[ "$m" =~ $MARKER_RE ]] && [ "$m" = "<!-- ticket-planner create nonce=$(field ticket-a create_nonce) -->" ] &&
  [[ "$(field ticket-a create_nonce_at)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] &&
  [ "$(field ticket-a status)" = "intent" ] && [ "$(field ticket-a entity_type)" = "ticket" ]; then
  pass "a new intent gets a nonce and its time; the marker line is printed"
else
  fail "a new intent gets a nonce and its time; the marker line is printed" "rc=$rc m='$m' $(cat "$(intent ticket-a)") $(cat "${WORK}/err")"
fi
if [ "$(_calls find)" -eq 0 ]; then
  pass "a new intent asks the tracker nothing"
else
  fail "a new intent asks the tracker nothing" "$(cat "$CALLS")"
fi
rc=0
planner_entity_prepare_create "$INIT" "ticket-none" "$TEAM" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  pass "no intent file: rc 1"
else
  fail "no intent file: rc 1" "rc=0"
fi

echo "--- 2. one marked issue is adopted ---"
_tracker_reset
_left_behind "ticket-b"
_tracker_add "CRE-10" "2025-12-31T09:00:00.000Z" "an older issue"
_tracker_add "CRE-11" "2026-01-01T10:00:00.120Z" "$(printf 'A body.\n\n## Planner Context\n**Initiative:** x\r\n\r\n%s\r\n' "$OLD_MARKER")" "Ticket B"
_tracker_add "CRE-12" "2026-01-01T10:00:05.000Z" "another body" "Ticket B"
rc=0
m=$(planner_entity_prepare_create "$INIT" "ticket-b" "$TEAM" 2>"${WORK}/err") || rc=$?
if [ "$rc" -eq 0 ] && [ "$m" = "$OLD_MARKER" ] && planner_entity_exists "$INIT" "ticket-b" &&
  [ "$(planner_entity_get_id "$INIT" "ticket-b")" = "CRE-11" ] && [ "$(field ticket-b create_nonce)" = "$OLD_NONCE" ]; then
  pass "the one issue with the marker line is adopted; its marker is printed"
else
  fail "the one issue with the marker line is adopted; its marker is printed" "rc=$rc m='$m' $(cat "$(intent ticket-b)") $(cat "${WORK}/err")"
fi
if grep -q '|META|entity-adopt|info|ticket-b CRE-11$' "$LOG"; then
  pass "the adoption is in the state log"
else
  fail "the adoption is in the state log" "$(tail -2 "$LOG")"
fi
want=$(jq -nc --arg t "$TEAM" '{filter: {team: {id: {eq: $t}}, createdAt: {gte: "2026-01-01T10:00:00Z"}}, after: null}')
if [ "$(_calls find)" -eq 1 ] && [ "$(sed -n 's/^find //p' "$CALLS" | jq -c .)" = "$want" ]; then
  pass "the lookup is one query, for the team and from the nonce's time"
else
  fail "the lookup is one query, for the team and from the nonce's time" "$(cat "$CALLS")"
fi
: >"$CALLS"
m2=$(planner_entity_prepare_create "$INIT" "ticket-b" "$TEAM" 2>/dev/null)
if [ "$m2" = "$OLD_MARKER" ] && [ "$(_calls find)" -eq 0 ]; then
  pass "a created entity prints its stored marker and asks the tracker nothing"
else
  fail "a created entity prints its stored marker and asks the tracker nothing" "m='$m2' $(cat "$CALLS")"
fi
planner_record_intent "$INIT" "TicketGen" "ticket" "ticket-old"
jq -c '. + {status: "created", linear_id: "CRE-5"}' "$(intent ticket-old)" >"${WORK}/t" && mv -f "${WORK}/t" "$(intent ticket-old)"
rc=0
m3=$(planner_entity_prepare_create "$INIT" "ticket-old" "$TEAM" 2>/dev/null) || rc=$?
if [ "$rc" -eq 0 ] && [ -z "$m3" ] && [ "$(_calls find)" -eq 0 ]; then
  pass "an entity created before markers existed prints nothing"
else
  fail "an entity created before markers existed prints nothing" "rc=$rc m='$m3'"
fi

echo "--- 3. no marked issue: a new nonce ---"
_tracker_reset
_left_behind "ticket-c"
_tracker_add "CRE-20" "2026-01-01T11:00:00.000Z" "no marker here" "Ticket C"
rc=0
m=$(planner_entity_prepare_create "$INIT" "ticket-c" "$TEAM" 2>/dev/null) || rc=$?
if [ "$rc" -eq 0 ] && [[ "$m" =~ $MARKER_RE ]] && [ "$m" != "$OLD_MARKER" ] && [ "$(field ticket-c status)" = "intent" ] &&
  [ "$(field ticket-c create_nonce)" != "$OLD_NONCE" ] && [ -z "$(field ticket-c linear_id)" ]; then
  pass "nothing adopted: the intent stays open and gets a new nonce"
else
  fail "nothing adopted: the intent stays open and gets a new nonce" "rc=$rc m='$m' $(cat "$(intent ticket-c)")"
fi

echo "--- 4. what is never adopted ---"
_never() {
  local label="$1" key="$2" rc=0 m
  m=$(planner_entity_prepare_create "$INIT" "$key" "$TEAM" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(field "$key" status)" = "intent" ] && [ -z "$(field "$key" linear_id)" ] &&
    [[ "$m" =~ $MARKER_RE ]] && [ "$m" != "$OLD_MARKER" ]; then
    pass "$label"
  else
    fail "$label" "rc=$rc m='$m' $(cat "$(intent "$key")")"
  fi
}
_tracker_reset
_left_behind "ticket-d1"
_tracker_add "CRE-30" "2026-01-01T10:00:01.000Z" "$(printf 'body\n\n> %s\n' "$OLD_MARKER")"
_tracker_add "CRE-31" "2026-01-01T10:00:02.000Z" "$(printf 'body\n\n%s and more\n' "$OLD_MARKER")"
_tracker_add "CRE-32" "2026-01-01T10:00:03.000Z" "<!-- ticket-planner create nonce=ffffffffffffffffffffffffffffffff -->"
_never "the marker inside a longer line, or another nonce, adopts nothing" "ticket-d1"
_tracker_reset
_left_behind "ticket-d2"
_tracker_add "CRE-33" "2026-01-01T09:59:59.900Z" "$OLD_MARKER"
_never "an issue created before the nonce was stored is not adopted" "ticket-d2"
_tracker_reset
_left_behind "ticket-d3" "not-a-nonce"
_tracker_add "CRE-34" "2026-01-01T10:00:01.000Z" "<!-- ticket-planner create nonce=not-a-nonce -->"
_never "a nonce of another shape is no nonce" "ticket-d3"
if [ "$(_calls find)" -eq 0 ]; then
  pass "and no lookup is made for it"
else
  fail "and no lookup is made for it" "$(cat "$CALLS")"
fi
_tracker_reset
_left_behind "ticket-d4" "$OLD_NONCE" "yesterday"
_tracker_add "CRE-35" "2026-01-01T10:00:01.000Z" "$OLD_MARKER"
_never "a nonce with no usable time is no nonce" "ticket-d4"

echo "--- 5. no single answer ---"
_stays() {
  local label="$1" key="$2" want_err="$3" rc=0 before
  before=$(cat "$(intent "$key")")
  planner_entity_prepare_create "$INIT" "$key" "$TEAM" >"${WORK}/out" 2>"${WORK}/err" || rc=$?
  if [ "$rc" -ne 0 ] && [ ! -s "${WORK}/out" ] && [ "$(cat "$(intent "$key")")" = "$before" ] &&
    grep -q "$want_err" "${WORK}/err" && [ "$(_calls create)" -eq 0 ]; then
    pass "$label"
  else
    fail "$label" "rc=$rc out='$(cat "${WORK}/out")' err='$(cat "${WORK}/err")' $(cat "$(intent "$key")")"
  fi
}
_tracker_reset
_left_behind "ticket-e1"
_tracker_add "CRE-40" "2026-01-01T10:00:01.000Z" "$OLD_MARKER"
_tracker_add "CRE-41" "2026-01-01T10:05:00.000Z" "$(printf 'a copy\n%s\n' "$OLD_MARKER")"
_stays "two issues with the marker: rc 1, both named, none adopted" "ticket-e1" "CRE-40,CRE-41"
_tracker_reset
_left_behind "ticket-e2"
_tracker_add "CRE-42" "2026-01-01T10:00:01.000Z" "$OLD_MARKER"
FIND_FAIL="rc"
_stays "the tracker does not answer: rc 1, the intent is unchanged" "ticket-e2" "ticket-e2"
FIND_FAIL="shape"
_stays "an answer of another shape: rc 1" "ticket-e2" "ticket-e2"
FIND_FAIL=""
rc=0
planner_entity_prepare_create "$INIT" "ticket-e2" "" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ "$(field ticket-e2 status)" = "intent" ]; then
  pass "no team id: rc 1, no lookup without one"
else
  fail "no team id: rc 1, no lookup without one" "rc=$rc"
fi

echo "--- 6. pages ---"
_tracker_reset
PAGE=2
for i in 1 2 3 4; do
  _tracker_add "CRE-5$i" "2026-01-01T10:00:0${i}.000Z" "filler $i"
done
_tracker_add "CRE-55" "2026-01-01T10:00:09.000Z" "$OLD_MARKER"
rc=0
found=$(planner_linear_find_marked_issues "$TEAM" "2026-01-01T10:00:00Z" "$OLD_MARKER" 2>/dev/null) || rc=$?
if [ "$rc" -eq 0 ] && [ "$found" = "CRE-55" ] && [ "$(_calls find)" -eq 3 ]; then
  pass "the lookup reads every page"
else
  fail "the lookup reads every page" "rc=$rc found='$found' calls=$(_calls find)"
fi
FIND_FAIL="cursor"
rc=0
found=$(planner_linear_find_marked_issues "$TEAM" "2026-01-01T10:00:00Z" "$OLD_MARKER" 2>/dev/null) || rc=$?
if [ "$rc" -ne 0 ] && [ -z "$found" ]; then
  pass "a next page with no cursor: rc 1 and no partial answer"
else
  fail "a next page with no cursor: rc 1 and no partial answer" "rc=$rc found='$found'"
fi
FIND_FAIL=""
PAGE=50
rc=0
planner_linear_find_marked_issues "$TEAM" "soon" "$OLD_MARKER" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  pass "a time of another shape: rc 1"
else
  fail "a time of another shape: rc 1" "rc=0"
fi

echo "--- 7. planner_entity_mark_created ---"
_tracker_reset
_left_behind "ticket-f"
rc=0
planner_entity_mark_created "$INIT" "ticket-f" "CRE-60" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(field ticket-f status)" = "created" ] && [ "$(field ticket-f linear_id)" = "CRE-60" ] &&
  [ "$(field ticket-f create_nonce)" = "$OLD_NONCE" ] && [ "$(field ticket-f entity_key)" = "ticket-f" ] &&
  [ -z "$(find "$(dirname "$(intent ticket-f)")" -name '*.tmp*' | head -1)" ]; then
  pass "the id is recorded, the other fields and the nonce are kept, no temp file is left"
else
  fail "the id is recorded, the other fields and the nonce are kept, no temp file is left" "rc=$rc $(cat "$(intent ticket-f)")"
fi
printf '{"status": "inte' >"$(intent ticket-g)"
rc=0
planner_entity_mark_created "$INIT" "ticket-g" "CRE-61" 2>/dev/null || rc=$?
if [ "$rc" -eq 0 ] && [ "$(field ticket-g status)" = "created" ] && [ "$(field ticket-g linear_id)" = "CRE-61" ]; then
  pass "a torn intent file still records the id"
else
  fail "a torn intent file still records the id" "rc=$rc '$(cat "$(intent ticket-g)")'"
fi
if [ "$(id -u)" -ne 0 ]; then
  _left_behind "ticket-h"
  before=$(cat "$(intent ticket-h)")
  chmod 555 "$(dirname "$(intent ticket-h)")"
  rc=0
  planner_entity_mark_created "$INIT" "ticket-h" "CRE-62" 2>/dev/null || rc=$?
  chmod 755 "$(dirname "$(intent ticket-h)")"
  if [ "$rc" -ne 0 ] && [ "$(cat "$(intent ticket-h)")" = "$before" ]; then
    pass "a write that cannot finish returns non-zero and leaves the file whole"
  else
    fail "a write that cannot finish returns non-zero and leaves the file whole" "rc=$rc $(cat "$(intent ticket-h)")"
  fi
fi

echo "--- 8. two runs, one issue ---"
# The order of the Ticket Gen prompt's steps 6 and 7 for one spec.
_run_once() {
  local key="$1" title="$2" body="$3" marker resp id
  planner_record_intent "$INIT" "TicketGen" "ticket" "$key"
  marker=$(planner_entity_prepare_create "$INIT" "$key" "$TEAM" 2>/dev/null) || return 7
  if [ -n "$marker" ]; then
    body="${body}

${marker}"
  fi
  if planner_entity_exists "$INIT" "$key"; then
    return 0
  fi
  resp=$(_create "$title" "$body") || return 1
  id=$(jq -r '.data.issueCreate.issue.identifier // empty' <<<"$resp")
  planner_entity_mark_created "$INIT" "$key" "$id" || return 1
}
_tracker_reset
CREATE_MODE="lost"
rc=0
_run_once "ticket-z" "Ticket Z" "The body." || rc=$?
if [ "$rc" -eq 1 ] && [ "$(_calls create)" -eq 1 ] && [ "$(field ticket-z status)" = "intent" ] &&
  jq -e --arg m "<!-- ticket-planner create nonce=$(field ticket-z create_nonce) -->" \
    '.[0].description | endswith("\n\n" + $m)' "$TRACKER" >/dev/null; then
  pass "run 1: the issue is made with the marker as its last line, the answer is lost"
else
  fail "run 1: the issue is made with the marker as its last line, the answer is lost" "rc=$rc $(cat "$TRACKER")"
fi
CREATE_MODE="ok"
rc=0
_run_once "ticket-z" "Ticket Z" "The body." || rc=$?
if [ "$rc" -eq 0 ] && [ "$(_calls create)" -eq 1 ] && [ "$(jq 'length' "$TRACKER")" -eq 1 ] &&
  [ "$(planner_entity_get_id "$INIT" "ticket-z")" = "$(jq -r '.[0].identifier' "$TRACKER")" ]; then
  pass "run 2: no second create; the issue of run 1 is adopted"
else
  fail "run 2: no second create; the issue of run 1 is adopted" "rc=$rc creates=$(_calls create) $(cat "$(intent ticket-z)")"
fi
# A create the tracker refused cleanly: nothing to adopt, the next run creates.
_tracker_reset
planner_record_intent "$INIT" "TicketGen" "ticket" "ticket-y"
planner_entity_prepare_create "$INIT" "ticket-y" "$TEAM" >/dev/null 2>&1
first_nonce=$(field ticket-y create_nonce)
rc=0
_run_once "ticket-y" "Ticket Y" "The body." || rc=$?
if [ "$rc" -eq 0 ] && [ "$(_calls create)" -eq 1 ] && [ "$(_calls find)" -eq 1 ] &&
  [ "$(field ticket-y create_nonce)" != "$first_nonce" ] && [ "$(field ticket-y status)" = "created" ]; then
  pass "a create that made nothing: the next run looks once, then creates with a new nonce"
else
  fail "a create that made nothing: the next run looks once, then creates with a new nonce" "rc=$rc $(cat "$CALLS")"
fi
if [ "$(_calls other)" -eq 0 ]; then
  pass "no call left the stand-in"
else
  fail "no call left the stand-in" "$(cat "$CALLS")"
fi

echo "--- 9. the prompts ---"
STATE_DIR="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}"
TG=$(planner_prompt_ticketgen "$INIT" "an idea" "$STATE_DIR")
EG=$(planner_prompt_epicgen "$INIT" "an idea" "$STATE_DIR" 2>/dev/null)
_order() { # <text> <first> <second>: both present, first before second
  local a b
  a=$(grep -nF -- "$2" <<<"$1" | head -1 | cut -d: -f1)
  b=$(grep -nF -- "$3" <<<"$1" | head -1 | cut -d: -f1)
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
if _order "$TG" 'CREATE_MARKER=$(planner_entity_prepare_create "'"$INIT"'" "$ENTITY_KEY" "$TEAM_ID")' \
  'if planner_entity_exists "'"$INIT"'" "$ENTITY_KEY"; then' &&
  _order "$TG" 'if planner_entity_exists "'"$INIT"'" "$ENTITY_KEY"; then' 'TICKET_RESPONSE=$(planner_linear_create_issue'; then
  pass "Ticket Gen: prepare, then the existence check, then the create"
else
  fail "Ticket Gen: prepare, then the existence check, then the create" "$(grep -n 'prepare_create\|planner_entity_exists\|planner_linear_create_issue' <<<"$TG")"
fi
if grep -qF 'planner_entity_mark_created "'"$INIT"'" "$ENTITY_KEY" "$CREATED_TICKET_ID" || {' <<<"$TG" &&
  grep -qF 'planner_entity_mark_created "'"$INIT"'" "$ENTITY_KEY" "$CREATED_EPIC_ID" || {' <<<"$EG"; then
  pass "both prompts check planner_entity_mark_created"
else
  fail "both prompts check planner_entity_mark_created" "$(grep -n 'mark_created' <<<"$TG$EG")"
fi
if _order "$EG" 'CREATE_MARKER=$(planner_entity_prepare_create "'"$INIT"'" "$ENTITY_KEY" "$TEAM_ID")' \
  'EPIC_RESPONSE=$(planner_linear_create_issue'; then
  pass "Epic Gen: prepare before the create"
else
  fail "Epic Gen: prepare before the create" "$(grep -n 'prepare_create\|planner_linear_create_issue' <<<"$EG")"
fi
# The block from the first create-branch test to the end of the bash fence
# is run with the stand-in: an epic whose create answer was lost is adopted
# and bound as EPIC_ID, and nothing is created.
eg_block=$(awk '/^# Only create when step 2 did not/ { on = 1 } on && /^```$/ { exit } on' <<<"$EG")
_tracker_reset
EKEY="epic-${INIT}"
_left_behind "$EKEY"
_tracker_add "CRE-70" "2026-01-01T10:00:02.000Z" "$(printf 'Epic body.\n\n%s' "$OLD_MARKER")" "The epic"
out=$(
  planner_linear_create_issue() {
    echo "create" >>"$CALLS"
    return 1
  }
  # The names the prompt's own block reads.
  # shellcheck disable=SC2034
  ENTITY_KEY="$EKEY" TEAM_ID="$TEAM" CREATED_EPIC_ID="" EPIC_TITLE="The epic" EPIC_DESCRIPTION="Epic body." \
    RESOLVED_PROJECT_ID="" RESOLVED_MILESTONE_ID=""
  # trust-ok: the text is this repository's own Epic Gen prompt
  eval "$eg_block" 2>&1
)
if [ -n "$eg_block" ] && grep -qx 'EPIC_ID=CRE-70' <<<"$out" && [ "$(_calls create)" -eq 0 ] &&
  tail -1 "$LOG" | grep -q '|EpicGen|create|done|EPIC_ID=CRE-70$'; then
  pass "Epic Gen's create block adopts the epic of a lost answer and creates nothing"
else
  fail "Epic Gen's create block adopts the epic of a lost answer and creates nothing" "out='$out' creates=$(_calls create) $(tail -2 "$LOG")"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
