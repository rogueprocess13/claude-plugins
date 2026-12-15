#!/usr/bin/env bash
# Shared Linear GraphQL API helpers. Source this file from skill scripts.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# Source heartbeat library if available
_HB_LIB="$(dirname "${BASH_SOURCE[0]}")/heartbeat.sh"
[ -f "$_HB_LIB" ] && source "$_HB_LIB"

# Source config for centralized constants
_CONFIG_LIB="$(dirname "${BASH_SOURCE[0]}")/config.sh"
[ -f "$_CONFIG_LIB" ] && source "$_CONFIG_LIB"

# Source error handler for standard error codes
_EH_LIB="$(dirname "${BASH_SOURCE[0]}")/error-handler.sh"
[ -f "$_EH_LIB" ] && source "$_EH_LIB"

# claude_md_field — the shared CLAUDE.md field grammar resolve_uat_url uses.
_CMF_LIB="$(dirname "${BASH_SOURCE[0]}")/claude-md-field.sh"
[ -f "$_CMF_LIB" ] && source "$_CMF_LIB"

LINEAR_API_URL="${LINEAR_API_URL:-https://api.linear.app/graphql}"

# ── Response shape contract (tracker-client-consolidation) ──────────────────
# Every function in this file that returns a Linear API result returns the
# payload with the transport envelope stripped — the same convention
# get_issue() already followed (returns .data.issue, never {data:{issue:...}}).
# A caller never sees `.data` or a root query-field wrapper: get_issue()
# returns the issue object directly, get_epics_by_label() returns the epic
# array directly, and so on. This is the ONLY response shape any caller of
# this file may assume. Code outside this file must never issue its own
# HTTP request to the tracker endpoint — every read and mutation routes
# through linear_graphql() (directly or via one of the functions below), so
# the shape contract and the retry/backoff behavior apply uniformly. A
# function that cannot produce a well-formed unwrapped payload MUST fail
# loudly (non-zero return, diagnostic on stderr, nothing on stdout) rather
# than pass through a partial or malformed result — see _jq_guard below.

# ── Failure policy (tracker-read-failure-policy) ─────────────────────────────
# Every tracker read is classified "decision" (a branch depends on the value
# — routing, gating, dispatch, ordering, merge) or "informational" (metadata,
# telemetry, feedback, display only). See docs/tracker-read-classification.md
# for the full call-site inventory this classification was derived from.
#
# tracker_read <class> <safe-value> -- <command...>
#
#   <class>      "decision" or "informational" — selects the log tag only.
#                It never changes the return contract below: both classes
#                fail the same way, because the *consequence* of a failure
#                (proceed vs. hold vs. gate-stop) is the caller's business,
#                not this helper's.
#   <safe-value> For a decision read, the value to echo when the read fails
#                — the safe direction (e.g. "true" for an is_blocked flag,
#                "manual" for a merge policy that should require a human
#                rather than auto-merge). Pass "" for an informational read,
#                which has nothing to substitute.
#   <command...> The read to attempt, e.g. `get_issue "$id"`. The literal
#                `--` before it is required and is only a readability
#                separator — it is discarded, not parsed.
#
# Every function in this file already fails loudly per the response-shape
# contract above (non-zero exit, nothing on stdout), so this helper does not
# re-validate payload shape — a caller needing that still layers its own
# guard (require_issue_payload, a _jq_guard call) on top. This helper's job
# is the failure *consequence*, made uniform:
#
#   - Success (exit 0): echoes the command's real stdout verbatim, returns 0.
#   - Failure (non-zero exit): logs the failure once — META|tracker-read-fail
#     to the pipeline log when LOG_FILE is set, a "source" heartbeat entry
#     when HB_LOG_FILE is set, both no-ops otherwise — echoes <safe-value>
#     (possibly empty), and ALWAYS returns 1.
#
# The exit code is always the failure signal, never the presence or shape of
# stdout — a caller that only captures stdout (never checks $?) still gets
# the safe value rather than nothing, but a caller that branches on the exit
# code, as every decision read in this codebase should, can always tell "read
# failed, this is the safe substitute" apart from "read succeeded, this is
# the real (possibly empty) result." That is the issue #362 guarantee
# (LINEAR_GET_ISSUE_NULL_CONTINUES — a failed fetch must never be silently
# absorbed into an ambiguous empty/default state) generalized past the one
# call site that originally established it.
tracker_read() {
  local class="$1"
  local safe_value="$2"
  shift 2
  [ "${1:-}" = "--" ] && shift
  local out rc=0
  out=$("$@" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    _tracker_read_log_fail "$class" "$*"
    echo "$safe_value"
    return 1
  fi
  echo "$out"
  return 0
}

# Internal: uniform failure logging for tracker_read. Never fails the caller
# — _plog and hb_source are already no-ops when their respective log-file
# env var is unset, which covers every context this file is sourced into
# (a standalone script with neither var set logs nothing and still works).
_tracker_read_log_fail() {
  local class="$1"
  local site="$2"
  local _trf_log="${LOG_FILE:-${TAP_LOG:-}}"
  if [ -n "$_trf_log" ]; then
    _plog "$_trf_log" "META" "tracker-read-fail" "fail" "class=${class} site=${site}"
  fi
  hb_source "tracker-read-fail" "fail" "class=${class} site=${site}" "{\"class\":\"${class}\"}"
}

# rc 0 on a host with the deployment file of a two-user image
# (claude-md-field.sh, "A secret read from a file").
_linear_two_user() {
  if declare -f secret_file_two_user >/dev/null 2>&1; then
    secret_file_two_user
    return $?
  fi
  [ -e /etc/fleet-controller/deployment.json ] || [ -L /etc/fleet-controller/deployment.json ]
}

# The LINEAR_API_KEY line of the `.env` file $1, or nothing. On a host with a
# deployment file the file is read only under the rule of secret_file_text
# (control: a file only it or root can write; the worker: its own, or root's);
# a refusal is one stderr line, and with no secret_file_text loaded no file
# is read at all.
_linear_dotenv_line() {
  if _linear_two_user; then
    declare -f secret_file_text >/dev/null 2>&1 || return 0
    secret_file_text "$1" | grep -m1 '^LINEAR_API_KEY=' 2>/dev/null || true
    return 0
  fi
  grep -m1 '^LINEAR_API_KEY=' "$1" 2>/dev/null || true
  return 0
}

# Check LINEAR_API_KEY is set
check_api_key() {
  if [ -z "${LINEAR_API_KEY:-}" ]; then
    # Walk up from PWD (max 3 levels) looking for .env containing LINEAR_API_KEY=
    # Use grep extraction rather than 'source' to avoid executing arbitrary code
    # in .env files. Strips optional single/double quotes from the value.
    local _dir="$PWD"
    local _found=false
    local _key_value
    for _ in 1 2 3; do
      _key_value=""
      if [ -f "$_dir/.env" ]; then _key_value=$(_linear_dotenv_line "$_dir/.env"); fi
      if [ -n "$_key_value" ]; then
        _key_value="${_key_value#LINEAR_API_KEY=}"
        # Strip optional surrounding quotes
        _key_value="${_key_value#\"}"
        _key_value="${_key_value%\"}"
        _key_value="${_key_value#\'}"
        _key_value="${_key_value%\'}"
        if [ -n "$_key_value" ]; then
          export LINEAR_API_KEY="$_key_value"
          _found=true
          break
        fi
      fi
      _dir="$(dirname "$_dir")"
    done
    if ! $_found; then
      echo "LINEAR_API_KEY not set and not found in .env" >&2
      exit 4
    fi
  fi
}

# ── Transport policy (timeouts, credentials, rate limits, retries) ──────────
#
# Timeouts: every request carries `--connect-timeout ${LINEAR_CONNECT_TIMEOUT:-10}`
# and `--max-time ${LINEAR_MAX_TIME:-30}` (seconds). A black-holed connection
# would otherwise hang the caller indefinitely — flow.sh's outbox drain runs
# under its flock, so one stalled call used to wedge every later transition on
# the ticket. A timeout is curl exit 28, which the classifier below treats as
# transient (for idempotent requests — see the retry policy).
#
# Credentials: the Authorization header is handed to curl on stdin
# (`-H @-` fed by a here-string), never as an argv element, so the API key
# does not appear in /proc/<pid>/cmdline for other local users to read.
#
# Rate limits: Linear signals a rate limit with HTTP 429 and/or a GraphQL error
# whose `extensions.code` is "RATELIMITED" (which can arrive on a non-429
# status, e.g. 400). Both are transient. The message text is matched too, as
# a fallback, with `rate[ ._-]?limit` ("Rate limit exceeded", "ratelimited",
# "rate-limit") — the old `rate[.]limit` only matched a literal dot and so
# never matched a real Linear error.
#
# Retry policy for non-idempotent mutations: a *Create mutation (issue,
# comment and label creates, …) is not safe to resend blindly — a timeout,
# a connection reset, or a 5xx can all arrive after the server has already
# committed the write, and resending creates a duplicate. For such a request
# linear_graphql only retries failures that prove the request was never
# processed: curl could not resolve/connect/handshake (exit 5, 6, 7, 35) or
# Linear rejected it as rate-limited. Every other transient failure is
# reported (exit 10) without a retry, so a duplicate is never manufactured;
# the caller re-running its step is a deliberate, visible decision instead.
# Detection is automatic (a query beginning `mutation` that calls a field
# ending in `Create(`); set LINEAR_NON_IDEMPOTENT=1 to force the policy for
# any other request. Reads and update mutations (an update sets desired
# state, so a replay is harmless) keep the normal retry behaviour.

# True (0) when a response is a Linear rate-limit rejection.
# Args: <http_status_code> <response_body>
_linear_is_rate_limited() {
  local http_code="$1"
  local body="$2"
  [ "$http_code" = "429" ] && return 0
  [ -n "$body" ] || return 1
  if echo "$body" | jq -es '.[] | [.errors[]?.extensions.code? // empty] | any(. == "RATELIMITED")' >/dev/null 2>&1; then
    return 0
  fi
  if echo "$body" | jq -e '.errors' >/dev/null 2>&1; then
    echo "$body" | jq -r '.errors[]?.message // ""' 2>/dev/null | grep -qiE 'rate[ ._-]?limit'
    return $?
  fi
  return 1
}

# True (0) when a curl exit code proves the request never reached the server:
# 5 couldn't resolve proxy, 6 couldn't resolve host, 7 couldn't connect,
# 35 TLS handshake failed. Anything else (28 timeout, 52 empty reply,
# 56 recv failure, …) may have been processed.
_linear_curl_not_sent() {
  case "$1" in
  5 | 6 | 7 | 35) return 0 ;;
  esac
  return 1
}

# True (0) when a payload must not be blindly retried (see retry policy above).
_linear_payload_non_idempotent() {
  local payload="$1"
  [ "${LINEAR_NON_IDEMPOTENT:-}" = "1" ] && return 0
  local q
  q=$(echo "$payload" | jq -r '.query // ""' 2>/dev/null) || return 1
  [[ "$q" =~ ^[[:space:]]*mutation ]] || return 1
  [[ "$q" =~ [A-Za-z]Create[[:space:]]*\( ]]
}

# Classify a curl result as "transient" (retry) or "permanent" (hard-fail).
# Args: <curl_exit_code> <http_status_code> <response_body>
_retry_classify() {
  local curl_exit="$1"
  local http_code="$2"
  local body="$3"

  # curl failed (network error, timeout, etc.)
  if [ "$curl_exit" -ne 0 ]; then
    echo "transient"
    return
  fi

  # Rate limiting is transient by definition: HTTP 429, or a GraphQL error
  # carrying extensions.code RATELIMITED (on any status), or a rate-limit
  # message. Checked before the generic GraphQL-error rule below.
  if _linear_is_rate_limited "$http_code" "$body"; then
    echo "transient"
    return
  fi

  # HTTP 5xx server errors
  if [[ "$http_code" =~ ^5 ]]; then
    echo "transient"
    return
  fi

  # ── GraphQL error detection (run BEFORE transient keyword scan) ─────────────
  # HTTP 200 with {"errors":[...]} is a terminal GraphQL error — NOT transient.
  # Rate-limit GraphQL errors were already classified above. All other
  # GraphQL-level errors (validation, auth, field-not-found, etc.) are
  # permanent failures.
  if echo "$body" | jq -e '.errors' >/dev/null 2>&1; then
    echo "permanent"
    return
  fi

  # A well-formed GraphQL success response (top-level "data" key, no .errors —
  # already ruled out above) is terminal regardless of what its field content
  # says. Skip the keyword scan below entirely, otherwise a ticket whose title
  # or description legitimately mentions "timeout"/"temporary"/"rate limit"
  # false-positives as transient on a request that already succeeded, burning
  # all retries and then hard-failing a call that worked.
  if echo "$body" | jq -e '.data' >/dev/null 2>&1; then
    echo "permanent"
    return
  fi

  # HTTP-level transient messages in the body (non-GraphQL-error responses).
  # Rate-limit info embedded in a non-JSON body, timeout/temporary keywords.
  # NOTE: '429' deliberately excluded — UUID substrings trigger false positives on
  # successful responses (e.g. dd816776-4ce4-429c-ad38). HTTP 429 is caught by the
  # status-code check above; GraphQL rate-limit errors by _linear_is_rate_limited.
  if grep -qiE 'rate[ ._-]?limit|timeout|temporar' <<<"$body"; then
    echo "transient"
    return
  fi

  echo "permanent"
}

# One HTTP attempt. Prints "<body>\n<http_code>" (curl -w) and returns curl's
# exit code. The Authorization header travels on stdin, never argv.
_linear_curl() {
  local payload="$1"
  curl -s -w '\n%{http_code}' -X POST "$LINEAR_API_URL" \
    --connect-timeout "${LINEAR_CONNECT_TIMEOUT:-10}" \
    --max-time "${LINEAR_MAX_TIME:-30}" \
    -H @- \
    -d "$payload" <<<"Authorization: ${LINEAR_API_KEY}
Content-Type: application/json"
}

# Low-level GraphQL call. Args: query_json_string
# query_json_string = jq -n formatted {"query": "...", "variables": {...}}
linear_graphql() {
  local payload="$1"
  check_api_key

  local attempt=0
  read -ra delays <<<"${LINEAR_RETRY_DELAYS:-1 2 4}"
  local max_retries="${LINEAR_MAX_RETRIES:-3}"
  local resp http_code curl_exit
  local non_idempotent=false
  _linear_payload_non_idempotent "$payload" && non_idempotent=true

  while true; do
    http_code=""
    curl_exit=0

    local api_start
    api_start=$(date +%s%3N 2>/dev/null || echo 0)

    resp=$(_linear_curl "$payload" 2>/dev/null) || curl_exit=$?

    local api_elapsed
    if [ "$api_start" -ne 0 ]; then
      api_elapsed=$(($(date +%s%3N 2>/dev/null || echo 0) - api_start))
    else
      api_elapsed=0
    fi

    if [ "$curl_exit" -eq 0 ]; then
      http_code=$(echo "$resp" | tail -1)
      resp=$(echo "$resp" | head -n -1)
    fi

    local class
    class=$(_retry_classify "$curl_exit" "${http_code:-0}" "$resp")

    # Heartbeat: retry classification
    if [ "$class" = "transient" ]; then
      hb_retry "classify" "info" "transient: HTTP ${http_code:-curl-err}" "{\"http_code\":\"${http_code:-curl-err}\",\"attempt\":\"$((attempt + 1))\"}"
    fi

    # Heartbeat: API call result
    if [ "$curl_exit" -eq 0 ] && [ "$class" = "permanent" ]; then
      hb_api "linear-request" "ok" "GraphQL call succeeded" "{\"elapsed_ms\":\"$api_elapsed\",\"http_code\":\"$http_code\"}"
    elif [ "$curl_exit" -ne 0 ] || { [ "$class" = "transient" ] && [ "$attempt" -ge "$max_retries" ]; }; then
      hb_api "linear-request" "fail" "GraphQL call failed" "{\"elapsed_ms\":\"$api_elapsed\",\"http_code\":\"${http_code:-curl-err}\"}"
    fi

    # Non-idempotent create: retry only when the request provably never took
    # effect (see "Retry policy for non-idempotent mutations" above).
    if [ "$class" = "transient" ] && $non_idempotent &&
      ! _linear_curl_not_sent "$curl_exit" &&
      ! { [ "$curl_exit" -eq 0 ] && _linear_is_rate_limited "$http_code" "$resp"; }; then
      echo "linear_graphql: ambiguous failure on a non-idempotent mutation (curl exit $curl_exit, http=${http_code:-curl-err}) — not retried, the write may already have been applied" >&2
      error_exit 10 "linear_api: non-idempotent mutation failed ambiguously; not retried to avoid a duplicate"
    fi

    if [ "$class" = "transient" ] && [ "$attempt" -lt "$max_retries" ]; then
      # Bounds-safe delay lookup: fall back to last array element when
      # attempt index exceeds the configured delays array length.
      local delay
      if [ -n "${delays[$attempt]:-}" ]; then
        delay="${delays[$attempt]}"
      else
        delay="${delays[-1]:-4}"
      fi
      echo "linear_graphql: transient error (attempt $((attempt + 1))/$max_retries, http=${http_code:-curl-err}), retrying in ${delay}s" >&2
      sleep "$delay"
      ((attempt++)) || true
      continue
    fi

    if [ "$curl_exit" -ne 0 ]; then
      echo "curl error after $attempt retries: $resp" >&2
      error_exit 10 "linear_api: API request failed after retries"
    fi

    if [ "$class" = "transient" ]; then
      echo "linear_graphql: transient error persisted after $max_retries attempts (http=$http_code)" >&2
      error_exit 10 "linear_api: API request failed after retries"
    fi

    # Empty-body guard: an HTTP 200 with no response body is a transient
    # read-after-write consistency gap — retry if attempts remain.
    # Only retry when _retry_classify didn't already identify a terminal
    # GraphQL error (checked above — this path only reached for non-error bodies).
    if [ -z "$resp" ] && $non_idempotent; then
      echo "linear_graphql: empty response body on a non-idempotent mutation — not retried, the write may already have been applied" >&2
      error_exit 10 "linear_api: empty response to non-idempotent mutation"
    fi
    if [ -z "$resp" ] && [ "$attempt" -lt "$max_retries" ]; then
      echo "linear_graphql: empty response body (attempt $((attempt + 1))/$max_retries), retrying" >&2
      ((attempt++)) || true
      continue
    fi

    # Guard: validate resp is valid JSON before querying with jq.
    # Malformed responses (HTML error pages, connection resets, etc.)
    # surface here rather than producing cryptic jq parse errors.
    if ! echo "$resp" | jq empty 2>/dev/null; then
      echo "linear_graphql: response is not valid JSON (HTTP $http_code)" >&2
      # If this was classified as permanent (terminal), error out immediately.
      # Otherwise retry if attempts remain.
      if [ "$class" = "permanent" ]; then
        error_exit 10 "linear_api: non-JSON response (HTTP $http_code)"
      elif [ "$attempt" -lt "$max_retries" ]; then
        ((attempt++)) || true
        continue
      fi
      error_exit 10 "linear_api: non-JSON response after retries (HTTP $http_code)"
    fi

    # Check for GraphQL errors in the body — terminal, surface the message
    if echo "$resp" | jq -es '.[] | .errors' >/dev/null 2>&1; then
      local gql_msg
      gql_msg=$(echo "$resp" | jq -r '.errors[0].message // "unknown"' 2>/dev/null || echo "unknown")
      echo "GraphQL error: $gql_msg" >&2
      error_exit 10 "linear_api: GraphQL error — $gql_msg"
    fi

    echo "$resp"
    return 0
  done
}

# ── jq type-guard helpers ────────────────────────────────────────────────────

# Guard: ensure the JSON path exists and is the expected type before querying.
# Usage: _jq_guard <json> <jq_filter> <expected_type>
# Returns 0 if the path exists and matches the type, 1 otherwise.
# expected_type: "array", "object", "string", "number", "boolean", "null"
_jq_guard() {
  local json="$1"
  local filter="$2"
  local expected_type="$3"
  echo "$json" | jq -es --arg t "$expected_type" \
    ".[] | ($filter) != null and (($filter) | type == \$t)" >/dev/null 2>&1
}

# Fetch an issue with all relevant fields. Returns JSON on stdout.
#
# Fails loudly (issue #362, LINEAR_GET_ISSUE_NULL_CONTINUES): on a malformed
# or missing .data.issue, this returns non-zero and prints NOTHING to stdout
# — never a fabricated "null" that a caller could capture as if it were a
# real (if empty) payload. A caller that does not check the exit status gets
# an empty string, which is still safely non-JSON — a subsequent `jq -e`
# guard trips instead of silently succeeding on `.foo // default`-shaped
# filters. Callers MUST check the exit status (or pipe through
# require_issue_payload below) before using the result for gate or label
# decisions — absence of labels is not the same thing as a failed fetch.
get_issue() {
  local issue_id="$1"
  local query
  query=$(jq -n --arg id "$issue_id" '{
    query: "query($id: String!) { issue(id: $id) { id identifier title description priority url createdAt dueDate estimate startedAt completedAt team { id name } state { id name type } labels { nodes { id name parent { id } } } project { id name } parent { id identifier title description } assignee { id name } creator { id name } } }",
    variables: {id: $id}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  # Type guard: verify .data.issue exists before querying
  if ! _jq_guard "$resp" ".data.issue" "object"; then
    echo "get_issue: unexpected response shape — .data.issue missing or not an object (HTTP status embedded above via linear_graphql, if available)" >&2
    return 1
  fi
  echo "$resp" | jq '.data.issue'
}

# Validate a get_issue() response before it drives any gate or label
# decision (issue #362, LINEAR_GET_ISSUE_NULL_CONTINUES). A failed or
# malformed fetch must never be treated as "an issue with zero labels" —
# the two are distinguishable outcomes, and callers that collapse them
# make gate/label decisions against null input.
#
# Usage: require_issue_payload <json>
# Returns 0 when $1 is a JSON object with a non-null identifying field
# (.id or .identifier — get_issue's query always requests both, but this
# accepts either so callers/tests that only populate one still validate
# correctly) and a .labels.nodes array (an empty array is valid — zero
# labels is a real, distinguishable state). Returns 1 with a diagnostic on
# stderr otherwise, covering: empty string, literal "null", non-JSON, or a
# JSON value missing both identifying fields or the labels array.
require_issue_payload() {
  local json="$1"
  if [ -z "$json" ]; then
    echo "require_issue_payload: empty issue payload — get_issue fetch failed" >&2
    return 1
  fi
  if ! echo "$json" | jq -e \
    '(type == "object") and ((.id != null) or (.identifier != null)) and (.labels.nodes != null) and (.labels.nodes | type == "array")' \
    >/dev/null 2>&1; then
    echo "require_issue_payload: issue payload missing .id/.identifier or .labels.nodes (array) — fetch failed or malformed response" >&2
    return 1
  fi
  return 0
}

# Fetch comments for an issue. Returns JSON array on stdout.
#
# Fails loudly (BE-3): a transport/API failure returns non-zero with nothing
# on stdout — never a fabricated `[]`. An outage and "no comments yet" are
# different answers: a caller that reads `[]` as "nobody replied" (fleetd's
# human-hold probe, reached through tracker_read or directly) must be able
# to tell them apart. `[]` is printed only when Linear answered with the
# issue present and no comment nodes. An issue that resolved to null (not
# found / no access) is also a failure.
get_comments() {
  local issue_id="$1"
  local query
  query=$(jq -n --arg id "$issue_id" '{
    query: "query($id: String!) { issue(id: $id) { comments { nodes { id body createdAt user { id name } } } } }",
    variables: {id: $id}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  # Type guard: verify .data.issue.comments.nodes exists as array
  if ! _jq_guard "$resp" ".data.issue.comments.nodes" "array"; then
    if ! _jq_guard "$resp" ".data.issue" "object"; then
      echo "get_comments: unexpected response shape — .data.issue missing or not an object" >&2
      return 1
    fi
    # Issue present, nodes null — a real (empty) answer.
    echo "[]"
    return 0
  fi
  echo "$resp" | jq '.data.issue.comments.nodes'
}

# Fetch an issue's history (Commercial Evidence MVP, Branch B — human
# approval attribution). Returns JSON array on stdout. `first: 100` is a
# known limit — sufficient for the recent-history approval-detection window
# this is used for, not exhaustive for a long-lived ticket (see design.md
# Risks). botActor identifies a workflow/automation change, distinct from
# a real human actor.
get_issue_history() {
  local issue_id="$1"
  local query
  query=$(jq -n --arg id "$issue_id" '{
    query: "query($id: String!) { issue(id: $id) { history(first: 100) { nodes { id createdAt actor { id name } botActor { id name } addedLabels { name } removedLabels { name } } } } }",
    variables: {id: $id}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  # Type guard: verify .data.issue.history.nodes exists as array
  if ! _jq_guard "$resp" ".data.issue.history.nodes" "array"; then
    # Same contract as get_comments (BE-3): a missing issue is a failure,
    # a present issue with no history nodes is a real empty answer. (A
    # history field unknown to the API is a GraphQL error, which
    # linear_graphql already fails on.)
    if ! _jq_guard "$resp" ".data.issue" "object"; then
      echo "get_issue_history: unexpected response shape — .data.issue missing or not an object" >&2
      return 1
    fi
    echo "[]"
    return 0
  fi
  echo "$resp" | jq '.data.issue.history.nodes'
}

# Normalize comments JSON from bash get_comments or MCP fallback to a flat array.
# Reads JSON from stdin, outputs normalized array to stdout.
# Handles: raw array, .data.issue.comments.nodes, .data.issue.comments,
#          .data.comments, .comments
normalize_comments() {
  jq 'if type == "array" then .
      elif (.data?.issue?.comments?.nodes? // false) then .data.issue.comments.nodes
      elif (.data?.issue?.comments // false) then .data.issue.comments
      elif (.data?.comments // false) then .data.comments
      elif (.comments // false) then .comments
      else . end'
}

# Fetch team states and labels. Returns JSON: {states: [...], labels: [...]}
#
# labels is a paginated GraphQL connection (Linear's default page size is 50).
# Teams accumulate 50+ labels naturally from planner-generated labels
# (blocked-by:*, INIT-*), so a single unpaginated fetch silently drops every
# label past the first page — see issue #280. This loops with first:100,
# merging labels.nodes across pages until labels.pageInfo.hasNextPage is
# false. `after` is only sent from the second page onward: Linear rejects
# `after` without `first` (CannotUseWithoutAny), so the first-page query
# variant omits the $after variable entirely rather than sending it empty.
# states is NOT paginated — teams rarely exceed 50 workflow states, and the
# issue is scoped to labels only.
# Each label carries `parent { id }` (null for an ungrouped label) so the
# board driver can honour Linear's label-group exclusivity — see
# lib/board-drivers/linear.sh and issue #423.
get_team() {
  local team_id="$1"
  local page_size="${LINEAR_TEAM_LABELS_PAGE_SIZE:-100}"
  local max_pages=100 # safety cap: 100 pages * 100/page = 10k labels
  local cursor="" has_next="true" page=0
  local states_json="[]" labels_json="[]"

  while [ "$has_next" = "true" ]; do
    page=$((page + 1))
    if [ "$page" -gt "$max_pages" ]; then
      echo "get_team: exceeded max_pages ($max_pages) fetching labels — returning partial result" >&2
      break
    fi

    local query resp
    if [ -z "$cursor" ]; then
      # First page: no $after variable — Linear rejects `after` without `first`
      # (CannotUseWithoutAny), so the paginated variant is only used once a
      # cursor exists.
      query=$(jq -n --arg tid "$team_id" --argjson first "$page_size" '{
        query: "query($tid: String!, $first: Int!) { team(id: $tid) { id name states { nodes { id name type } } labels(first: $first) { nodes { id name parent { id } } pageInfo { hasNextPage endCursor } } } }",
        variables: {tid: $tid, first: $first}
      }')
    else
      query=$(jq -n --arg tid "$team_id" --argjson first "$page_size" --arg after "$cursor" '{
        query: "query($tid: String!, $first: Int!, $after: String) { team(id: $tid) { id name states { nodes { id name type } } labels(first: $first, after: $after) { nodes { id name parent { id } } pageInfo { hasNextPage endCursor } } } }",
        variables: {tid: $tid, first: $first, after: $after}
      }')
    fi

    resp=$(linear_graphql "$query") || return $?

    # Type guard: verify .data.team exists before querying sub-fields.
    # A guard failure on ANY page — including a later one — is a hard
    # failure, not a best-effort partial result: silently returning a
    # truncated-but-successful label set on a page>=2 hiccup is exactly the
    # silent-truncation failure mode issue #280 was filed to fix, just
    # triggered by a transient API error instead of missing pagination.
    if ! _jq_guard "$resp" ".data.team" "object"; then
      echo "get_team: unexpected response shape (page $page)" >&2
      echo '{"states":[],"labels":[]}'
      return 1
    fi

    # states is captured from page 1 only — it isn't paginated, so every page
    # carries the same full list, but only the first page is trusted for it
    # (no assumption that later pages repeat it correctly).
    if [ "$page" -eq 1 ]; then
      states_json=$(echo "$resp" | jq -c '.data.team.states.nodes')
    fi

    local page_labels
    page_labels=$(echo "$resp" | jq -c '.data.team.labels.nodes')
    labels_json=$(jq -cn --argjson a "$labels_json" --argjson b "$page_labels" '$a + $b')

    has_next=$(echo "$resp" | jq -r '.data.team.labels.pageInfo.hasNextPage // false')
    cursor=$(echo "$resp" | jq -r '.data.team.labels.pageInfo.endCursor // empty')
    # Safety: hasNextPage true with no cursor would loop forever — stop.
    if [ "$has_next" = "true" ] && [ -z "$cursor" ]; then
      has_next="false"
    fi
  done

  jq -cn --argjson states "$states_json" --argjson labels "$labels_json" '{states: $states, labels: $labels}'
}

# Fetch epics carrying a given label, together with their children. Returns
# a bare JSON array on stdout (unwrapped — no .data.issues.nodes prefix),
# one object per epic. Built on linear_graphql, so it inherits retry and
# backoff uniformly (tracker-client-consolidation) — this replaces four
# near-duplicate inline curl queries that differed only in selected fields
# (fleet-detect.sh's D-11/D-12/D-18 scans and fleet-dispatch.sh's epic fetch).
#
# field_set selects which EPIC-level fields are included, beyond the
# always-present id/identifier/title/labels/children (every caller needs
# these):
#   base        (default) — no extra epic-level fields.
#   description — adds description.
#   full        — adds description and state { name }.
# Children are always fetched with the union of fields any caller needs
# (id/identifier/title/state/labels/priority) regardless of field_set —
# cheaper to over-fetch a few scalar child fields once than to add a second
# selector dimension (design D1/R4: capped at the field sets callers
# actually need, no per-caller flags).
#
# Usage: get_epics_by_label <label> [field_set]
get_epics_by_label() {
  local label="$1"
  local field_set="${2:-base}"

  if [ -z "$label" ]; then
    echo "get_epics_by_label: label is required" >&2
    return 1
  fi

  local epic_extra=""
  case "$field_set" in
  base) ;;
  description) epic_extra="description" ;;
  full) epic_extra="description state { name }" ;;
  *)
    echo "get_epics_by_label: unknown field-set '$field_set' (expected base|description|full)" >&2
    return 1
    ;;
  esac

  local query
  query=$(jq -n --arg label "$label" --arg extra "$epic_extra" '{
    query: ("query($label: String!) { issues(filter: {labels: {name: {eq: $label}}}) { nodes { id identifier title " + $extra + " labels { nodes { name } } children { nodes { id identifier title state { name } labels { nodes { name } } priority } } } } }"),
    variables: {label: $label}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?

  # Type guard: verify .data.issues.nodes exists as an array before
  # unwrapping. A malformed payload returns non-zero with a stderr
  # diagnostic — never a fabricated empty array a caller could mistake for
  # "no epics carry this label" (tracker-client-access spec: "Malformed
  # response is rejected, not passed through").
  if ! _jq_guard "$resp" ".data.issues.nodes" "array"; then
    echo "get_epics_by_label: unexpected response shape — .data.issues.nodes missing or not an array" >&2
    return 1
  fi
  echo "$resp" | jq '.data.issues.nodes'
}

# Update an issue.
#
# Two argument shapes are supported, and may be combined in a single call:
#
#   1. Legacy positional (backward compatible — pre-existing call shape,
#      unchanged for every current caller):
#        update_issue <issue_id> [state_id] [label_ids_json] [assignee_id]
#      Pass empty strings ("") to skip state/labels/assignee.
#
#   2. Named flags (new — reaches the rest of IssueUpdateInput):
#        update_issue <issue_id> [--state <id>] [--labels <json>] [--assignee <id>]
#                                 [--title <str>] [--description <str>]
#                                 [--project <id>] [--parent <id>] [--priority <0-4>]
#
# Detection is unambiguous, not clever: after <issue_id>, up to 3 leading
# args are consumed as state_id/label_ids/assignee_id (shape 1) ONE AT A
# TIME, stopping the instant an arg starts with "--" — so 0, 1, 2, or 3
# legacy positionals may precede the flags in a single call. Whatever
# remains is parsed strictly as --flag value pairs. An unrecognized --flag
# is a hard error (return 1) rather than a silent no-op.
#
# Only non-empty fields are added to the IssueUpdateInput; omitted/empty
# fields are left untouched on the Linear issue (unchanged behavior for
# state/labels/assignee, extended to title/description/project/parent/priority).
update_issue() {
  local issue_id="$1"
  shift || true

  local state_id="" label_ids="" assignee_id=""
  local title="" description="" project_id="" parent_id="" priority=""

  # Legacy positional mode: consume at most 3 leading args, but stop as
  # soon as a --flag is seen — re-checked before EACH slot, not just once,
  # so a call with 1 or 2 legacy positionals followed by flags parses
  # correctly instead of swallowing the flag token as a positional value.
  if [ $# -gt 0 ] && [[ "$1" != --* ]]; then
    state_id="${1:-}"
    shift
  fi
  if [ $# -gt 0 ] && [[ "$1" != --* ]]; then
    label_ids="${1:-}"
    shift
  fi
  if [ $# -gt 0 ] && [[ "$1" != --* ]]; then
    assignee_id="${1:-}"
    shift
  fi

  while [ $# -gt 0 ]; do
    case "$1" in
    --state)
      state_id="${2:-}"
      shift 2
      ;;
    --labels)
      label_ids="${2:-}"
      shift 2
      ;;
    --assignee)
      assignee_id="${2:-}"
      shift 2
      ;;
    --title)
      title="${2:-}"
      shift 2
      ;;
    --description)
      description="${2:-}"
      shift 2
      ;;
    --project)
      project_id="${2:-}"
      shift 2
      ;;
    --parent)
      parent_id="${2:-}"
      shift 2
      ;;
    --priority)
      priority="${2:-}"
      shift 2
      ;;
    *)
      echo "update_issue: unknown argument: $1" >&2
      return 1
      ;;
    esac
  done

  # Build input object dynamically — only non-empty fields are included.
  local input="{}"
  [ -n "$state_id" ] && input=$(echo "$input" | jq --arg s "$state_id" '. + {stateId: $s}')
  [ -n "$label_ids" ] && input=$(echo "$input" | jq --argjson l "$label_ids" '. + {labelIds: $l}')
  [ -n "$assignee_id" ] && input=$(echo "$input" | jq --arg a "$assignee_id" '. + {assigneeId: $a}')
  [ -n "$title" ] && input=$(echo "$input" | jq --arg v "$title" '. + {title: $v}')
  [ -n "$description" ] && input=$(echo "$input" | jq --arg v "$description" '. + {description: $v}')
  [ -n "$project_id" ] && input=$(echo "$input" | jq --arg v "$project_id" '. + {projectId: $v}')
  [ -n "$parent_id" ] && input=$(echo "$input" | jq --arg v "$parent_id" '. + {parentId: $v}')
  if [ -n "$priority" ]; then
    input=$(echo "$input" | jq --arg v "$priority" '. + {priority: ($v | tonumber)}') || {
      echo "update_issue: --priority must be numeric, got: $priority" >&2
      return 1
    }
  fi

  local query
  query=$(jq -n --arg id "$issue_id" --argjson input "$input" '{
    query: "mutation($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success issue { id identifier } } }",
    variables: {id: $id, input: $input}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  echo "$resp" | jq '.data.issueUpdate'
}

# Create a new Linear issue.
#
# Positional argument shape — deliberately NOT the flag-based style
# update_issue() grew in #284. update_issue() moved to flags because an
# update call legitimately skips almost every field ("4 args is already a
# lot, more make it unreadable"), so flags let a caller name only the
# field(s) it's touching. create_issue() doesn't have that ambiguity: every
# call needs team_id + title + description as required fields, and
# project_id/parent_id/label_ids are a small, fixed, ordered set of optional
# trailing fields — there's no "which of these am I skipping" confusion a
# flag shape would resolve. This mirrors the issue's own suggested
# signature.
#
# ticket-planner/lib/planner-linear-api.sh's planner_linear_build_issue_input()
# builds a comparably-shaped IssueCreateInput, but it additionally resolves
# label NAMES and project/milestone refs to Linear IDs via get_team()/
# get_project() lookups. This helper deliberately does none of that — per
# #283 (which cites #280, handled separately) it accepts only a
# pre-resolved label_ids JSON array, same convention update_issue() already
# uses for its label_ids argument. Callers that need name resolution do it
# themselves before calling in.
#
# Only non-empty optional fields are added to the IssueCreateInput (dynamic
# jq '. + {field: $v}' build, same incremental pattern update_issue() uses).
# The response is guarded with _jq_guard on .data.issueCreate.issue before
# unwrapping — same convention as get_issue()/get_team() — so a malformed
# response or a success:false result (Linear returns a null issue in that
# case) is a clean error return, not a silent/corrupt object.
#
# Args: <team_id> <title> <description> [project_id] [parent_id] [label_ids_json]
# Output: {id, identifier, title, url} JSON on stdout (the created issue).
create_issue() {
  local team_id="$1"
  local title="$2"
  local description="$3"
  local project_id="${4:-}"
  local parent_id="${5:-}"
  local label_ids="${6:-}"

  if [ -z "$team_id" ] || [ -z "$title" ] || [ -z "$description" ]; then
    echo "create_issue: team_id, title, and description are required" >&2
    return 1
  fi

  local input
  input=$(jq -n --arg teamId "$team_id" --arg title "$title" --arg description "$description" '{
    teamId: $teamId,
    title: $title,
    description: $description
  }')
  [ -n "$project_id" ] && input=$(echo "$input" | jq --arg v "$project_id" '. + {projectId: $v}')
  [ -n "$parent_id" ] && input=$(echo "$input" | jq --arg v "$parent_id" '. + {parentId: $v}')
  if [ -n "$label_ids" ]; then
    if ! echo "$label_ids" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
      echo "create_issue: label_ids must be a JSON array string, got: $label_ids" >&2
      return 1
    fi
    input=$(echo "$input" | jq --argjson l "$label_ids" '. + {labelIds: $l}')
  fi

  local query
  query=$(jq -n --argjson input "$input" '{
    query: "mutation($input: IssueCreateInput!) { issueCreate(input: $input) { success issue { id identifier title url } } }",
    variables: {input: $input}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?

  # Type guard: verify .data.issueCreate.issue exists before querying.
  # A success:false response comes back with issue: null, so this guard
  # also catches that case, not just a structurally malformed response.
  if ! _jq_guard "$resp" ".data.issueCreate.issue" "object"; then
    echo "create_issue: unexpected response shape — .data.issueCreate.issue missing or not an object" >&2
    echo "null"
    return 1
  fi
  echo "$resp" | jq '.data.issueCreate.issue'
}

# Significant title terms, one per line: lowercased, punctuation stripped,
# stop-words and words under 4 chars dropped, crude suffix stemming
# (-ing/-ed/-es/-s, only when 4+ chars remain), de-duplicated in first-seen
# order. Shared by search_issues (filter terms — a stem still substring-
# matches every inflection under containsIgnoreCase) and ticket-create's
# duplicate scoring (so "surfaced" and "surfaces" count as the same word).
# Usage: _title_terms <text>
_title_terms() {
  local stop=" this that with from into have what when where which their there then than them they been were will would should could about after before over under also only just more most some such very does make made used using upon onto ticket issue "
  local w stem
  local -A seen=()
  for w in $(echo "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9[:space:]]/ /g'); do
    [ "${#w}" -ge 4 ] || continue
    [[ "$stop" == *" $w "* ]] && continue
    stem="$w"
    case "$w" in
    *ing) [ "${#w}" -ge 7 ] && stem="${w%ing}" ;;
    *ed) [ "${#w}" -ge 6 ] && stem="${w%ed}" ;;
    *es) [ "${#w}" -ge 6 ] && stem="${w%es}" ;;
    *ss) ;;
    *s) [ "${#w}" -ge 5 ] && stem="${w%s}" ;;
    esac
    [ -n "${seen[$stem]:-}" ] && continue
    seen[$stem]=1
    echo "$stem"
  done
}

# Search a team's open issues (state type not completed/canceled) whose
# titles contain any of the significant terms of <text> (_title_terms, at
# most 5, OR-combined, case-insensitive). Used by ticket-create's duplicate
# check — ranking is done locally by the caller, never by Linear's opaque
# full-text search (ticket-create-skill design D3).
#
# Usage: search_issues <team_id> <text> [limit]
# Output: JSON array of {id, identifier, title, url} on stdout ([] when the
# text has no significant terms — no query is sent). Non-zero on a malformed
# response.
search_issues() {
  local team_id="$1" text="$2" limit="${3:-50}"
  if [ -z "$team_id" ]; then
    echo "search_issues: team_id is required" >&2
    return 1
  fi

  local terms
  terms=$(_title_terms "$text" | awk 'NR <= 5' | jq -R . | jq -sc .)
  if [ "$terms" = "[]" ]; then
    echo "[]"
    return 0
  fi

  local query
  query=$(jq -n --arg tid "$team_id" --argjson terms "$terms" --argjson first "$limit" '{
    query: "query($filter: IssueFilter!, $first: Int!) { issues(filter: $filter, first: $first) { nodes { id identifier title url } } }",
    variables: {
      first: $first,
      filter: {
        team: {id: {eq: $tid}},
        state: {type: {nin: ["completed", "canceled"]}},
        or: [$terms[] | {title: {containsIgnoreCase: .}}]
      }
    }
  }')
  local resp
  resp=$(linear_graphql "$query") || return 1
  if ! _jq_guard "$resp" ".data.issues.nodes" "array"; then
    echo "search_issues: unexpected response shape — .data.issues.nodes missing or not an array" >&2
    return 1
  fi
  echo "$resp" | jq -c '.data.issues.nodes'
}

# Get current user (me) info from Linear
get_me() {
  local query
  query='{"query": "query { viewer { id name } }"}'
  local resp
  resp=$(linear_graphql "$query") || return $?
  echo "$resp" | jq '.data.viewer'
}

# ── Audit / milestone / parent-child queries ──────────────────────────────────────

# Fetch milestones for a project. Returns JSON array on stdout.
# Each milestone: {id, name, description, targetDate, status}
get_project_milestones() {
  local project_id="$1"
  local query
  query=$(jq -n --arg pid "$project_id" '{
    query: "query($pid: String!) { project(id: $pid) { milestones { nodes { id name description targetDate status } } } }",
    variables: {pid: $pid}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  echo "$resp" | jq '.data.project.milestones.nodes'
}

# Fetch issues under a milestone. Returns JSON: {meta: {name, description}, issues: [...]}
# Each issue includes: id, identifier, title, description, state {id, name, type},
# labels {nodes: [{id, name}]}, parent {id, identifier, title}, assignee {id, name},
# createdAt, updatedAt
get_milestone_issues() {
  local milestone_id="$1"
  local query
  query=$(jq -n --arg mid "$milestone_id" '{
    query: "query($mid: String!) { milestone: node(id: $mid) { ... on Milestone { name description issues { nodes { id identifier title description state { id name type } labels { nodes { id name } } parent { id identifier title } assignee { id name } createdAt updatedAt } } } } }",
    variables: {mid: $mid}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  echo "$resp" | jq '{meta: {name: .data.milestone.name, description: .data.milestone.description}, issues: (.data.milestone.issues.nodes // [])}'
}

# Fetch a parent issue with all its children. Returns JSON: {parent: {...}, children: [...]}
# Parent includes: id, identifier, title, description
# Children include same issue fields as get_milestone_issues
get_parent_with_children() {
  local parent_id="$1"
  local query
  query=$(jq -n --arg pid "$parent_id" '{
    query: "query($pid: String!) { issue(id: $pid) { id identifier title description children { nodes { id identifier title description state { id name type } labels { nodes { id name } } parent { id identifier title } assignee { id name } createdAt updatedAt } } } }",
    variables: {pid: $pid}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  echo "$resp" | jq '{parent: {id: .data.issue.id, identifier: .data.issue.identifier, title: .data.issue.title, description: .data.issue.description}, children: (.data.issue.children.nodes // [])}'
}

# resolve_uat_url [project_dir]
# Echoes the configured UAT environment URL. Resolution order:
#   1. UAT_URL environment variable
#   2. a UAT_URL line in project_dir/CLAUDE.md (default: current directory)
# Exit 0 when a URL was resolved (echoed on stdout), 1 when none is configured.
#
# Factored out of env-check.sh, which is a reporting script with top-level
# argument parsing and therefore cannot be sourced. This is the resolver that
# replaces get_project_config — a function that no longer exists in this file,
# but which the UAT-vs-Done routing step still called.
resolve_uat_url() {
  local project_dir="${1:-.}"

  if [ -n "${UAT_URL:-}" ]; then
    echo "$UAT_URL"
    return 0
  fi

  local claude_md="$project_dir/CLAUDE.md"
  [ -f "$claude_md" ] || return 1

  local val=""
  # Anchored form first (claude_md_field — the grammar every CLAUDE.md reader
  # shares), then the looser inline form this resolver also accepts.
  val=$(claude_md_field "$claude_md" UAT_URL || true)
  if [ -z "$val" ]; then
    val=$(grep -oP 'UAT_URL[=:]\s*\K\S+' "$claude_md" 2>/dev/null | head -1 | tr -d '`' | tr -d ' ' || true)
  fi

  [ -n "$val" ] || return 1
  echo "$val"
  return 0
}

# Post a comment to an issue. Returns comment JSON: {id, body}
save_comment() {
  local issue_id="$1"
  local body="$2"
  local query
  query=$(jq -n --arg issueId "$issue_id" --arg body "$body" '{
    query: "mutation($input: CommentCreateInput!) { commentCreate(input: $input) { success comment { id body } } }",
    variables: {input: {issueId: $issueId, body: $body}}
  }')
  local resp
  resp=$(linear_graphql "$query") || return $?
  echo "$resp" | jq '.data.commentCreate.comment'
}
