#!/usr/bin/env bash
# planner-linear-api.sh — Linear GraphQL API client with retry for ticket-planner.
#
# Pattern copied from ticket-auto's lib/linear-api.sh. Wraps curl with retry
# logic (3 attempts, exponential backoff: 1s, 2s, 4s) so transient 429/503
# responses don't count against PLANNER_MAX_PHASE_RETRIES.
#
# Usage:
#   planner_linear_graphql <query_json>
#     query_json: JSON with "query" and optional "variables" fields.
#     Outputs: raw JSON response on stdout.
#     Returns: 0 on success, 1 on permanent failure, 2 on retries exhausted.
#
#   planner_linear_create_issue <team_id> <title> <description> [labels_json] [parent_id] [project_ref] [milestone_ref]
#     Creates a Linear issue. labels_json holds label NAMES (resolved to UUIDs
#     internally); project_ref/milestone_ref take a name or UUID and default to
#     $LINEAR_PROJECT / $LINEAR_PROJECT_MILESTONE. Returns issue JSON on stdout.
#
#   planner_linear_update_issue_description <issue_id> <description>
#     issueUpdate of the description only. Returns 0 only on success:true.
#
#   planner_linear_build_issue_input <team_id> <title> <description> [label_ids_json] [parent_id] [project_id] [milestone_id]
#     Pure payload builder — no network. Unit-testable IssueCreateInput shape.
#
#   planner_linear_resolve_label_ids <team_id> <label_names_json>
#     Maps label names to UUIDs. Hard-fails naming any unresolvable label.
#
#   planner_linear_ensure_label <team_id> <name> [color]
#     Create-if-missing for a single dynamic label (INIT-*, blocked-by:*).
#     Idempotent — resolves the existing id when present, otherwise creates it.
#     Returns the label UUID on stdout.
#
#   planner_linear_resolve_team_id [name_key_or_id]
#     Resolves the team to create on: explicit ref → $LINEAR_TEAM_ID → the only
#     team. Ambiguity is an error, never a guess.
#
#   planner_linear_list_team_projects <team_id>
#     Lists {id, name} for every project on a team. Feeds the project gate.
#
#   planner_linear_detect_project_candidates <projects_json> <text>
#     Pure name matcher — project names appearing in the given text. Offered for
#     confirmation, never applied automatically.
#
#   planner_linear_get_issue <issue_id>
#     Fetches a single issue by ID. Returns issue JSON on stdout.
#
# Sourceable library — no set -euo pipefail.

LINEAR_API_URL="${LINEAR_API_URL:-https://api.linear.app/graphql}"

# ── Transport policy ──────────────────────────────────────────────────────────
#
# Same policy as ticket-auto-pipeline's lib/linear-api.sh (see its "Transport
# policy" block for the full rationale):
#   - timeouts: --connect-timeout ${LINEAR_CONNECT_TIMEOUT:-10},
#     --max-time ${LINEAR_MAX_TIME:-30}; a timeout is curl exit 28 (transient).
#   - the Authorization header goes to curl on stdin (-H @-), never argv.
#   - rate limits: HTTP 429, a GraphQL error with extensions.code RATELIMITED
#     (on any status), or a message matching rate[ ._-]?limit — all transient.
#   - a *Create mutation (issueCreate, issueLabelCreate, …) is only retried
#     when the request provably never took effect (curl exit 5/6/7/35, or a
#     rate-limit rejection). Any other transient failure returns 1 without a
#     retry, because a resend after a timeout/reset/5xx can duplicate a write
#     the server already committed. LINEAR_NON_IDEMPOTENT=1 forces this policy.

# True (0) when a response is a Linear rate-limit rejection.
_planner_is_rate_limited() {
  local http_code="$1" body="$2"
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

# True (0) when a curl exit code proves the request never reached the server.
_planner_curl_not_sent() {
  case "$1" in
  5 | 6 | 7 | 35) return 0 ;;
  esac
  return 1
}

# True (0) when a payload is a non-idempotent create mutation.
_planner_payload_non_idempotent() {
  [ "${LINEAR_NON_IDEMPOTENT:-}" = "1" ] && return 0
  local q
  q=$(echo "$1" | jq -r '.query // ""' 2>/dev/null) || return 1
  [[ "$q" =~ ^[[:space:]]*mutation ]] || return 1
  [[ "$q" =~ [A-Za-z]Create[[:space:]]*\( ]]
}

# One HTTP attempt; Authorization on stdin, never argv.
_planner_linear_curl() {
  curl -s -w "\n%{http_code}" \
    -X POST "$LINEAR_API_URL" \
    --connect-timeout "${LINEAR_CONNECT_TIMEOUT:-10}" \
    --max-time "${LINEAR_MAX_TIME:-30}" \
    -H @- \
    -d "$1" <<<"Authorization: ${LINEAR_API_KEY}
Content-Type: application/json"
}

# ── Retry classification ──────────────────────────────────────────────────────

# Classify a curl result as "transient" (retry) or "permanent" (hard-fail).
# Args: <curl_exit_code> <http_status_code> <response_body>
_planner_retry_classify() {
  local curl_exit="$1" http_code="$2" body="$3"

  # curl failed (network error, timeout, etc.)
  if [ "$curl_exit" -ne 0 ]; then
    echo "transient"
    return
  fi

  # Rate limiting is transient: HTTP 429, extensions.code RATELIMITED on any
  # status, or a rate-limit message.
  if _planner_is_rate_limited "$http_code" "$body"; then
    echo "transient"
    return
  fi

  # HTTP 5xx server errors
  if [[ "$http_code" =~ ^5 ]]; then
    echo "transient"
    return
  fi

  # GraphQL errors — rate-limit ones were classified above; the rest are terminal
  if echo "$body" | jq -e '.errors' >/dev/null 2>&1; then
    echo "permanent"
    return
  fi

  # A well-formed GraphQL success response (top-level "data" key, no .errors —
  # already ruled out above) is terminal regardless of what its field content
  # says. Skip the keyword scan below entirely, otherwise a ticket whose title
  # or description legitimately mentions "timeout"/"temporary"/"rate limit"
  # false-positives as transient on a request that already succeeded.
  if echo "$body" | jq -e '.data' >/dev/null 2>&1; then
    echo "permanent"
    return
  fi

  # Body contains transient keywords (rate limit, timeout, temporary)
  if grep -qiE 'rate[ ._-]?limit|timeout|temporar' <<<"$body"; then
    echo "transient"
    return
  fi

  echo "permanent"
}

# ── Low-level GraphQL call ────────────────────────────────────────────────────

# Execute a Linear GraphQL query with retry.
# Args: query_json_string ({"query": "...", "variables": {...}})
# Output: raw JSON response on stdout.
# Returns: 0 on success, 1 on permanent failure, 2 on retries exhausted.
planner_linear_graphql() {
  local payload="$1"

  if [ -z "${LINEAR_API_KEY:-}" ]; then
    echo "planner-linear-api: LINEAR_API_KEY not set" >&2
    return 1
  fi

  local attempt=0
  local max_retries="${LINEAR_MAX_RETRIES:-3}"
  local delays
  read -ra delays <<<"${LINEAR_RETRY_DELAYS:-1 2 4}"
  local resp http_code curl_exit classification
  local non_idempotent=false
  _planner_payload_non_idempotent "$payload" && non_idempotent=true

  while true; do
    http_code=""
    curl_exit=0

    resp=$(_planner_linear_curl "$payload" 2>/dev/null) || curl_exit=$?

    http_code=$(echo "$resp" | tail -1)
    resp=$(echo "$resp" | sed '$d')

    classification=$(_planner_retry_classify "$curl_exit" "$http_code" "$resp")

    if [ "$classification" = "permanent" ]; then
      # "permanent" here means "do not retry" — _planner_retry_classify is
      # deliberately blind to success vs. failure within that verdict (see
      # its own tests: a genuine success body is classified "permanent"
      # specifically so field content mentioning "timeout"/"rate.limit"
      # doesn't false-positive as transient). Conflating "don't retry" with
      # "failed" here meant a request that genuinely succeeded (HTTP 200,
      # top-level "data", no "errors") was still returned as exit 1 with its
      # own success body on stdout — every caller up the stack
      # (planner_linear_create_issue's `|| return 1`,
      # planner_linear_resolve_label_ids) then treated a successful mutation
      # or query as a hard failure. Confirmed live: an EpicGen run's
      # issueCreate returned `{"data":{"issueCreate":{"success":true,...}}}`
      # and this function still reported exit 1. Decide success/failure once,
      # here, instead of collapsing both into "permanent".
      if [ "$curl_exit" -eq 0 ] && [[ "$http_code" =~ ^2 ]] &&
        echo "$resp" | jq -e '.data' >/dev/null 2>&1 &&
        ! echo "$resp" | jq -e '.errors' >/dev/null 2>&1; then
        echo "$resp"
        return 0
      fi
      echo "planner-linear-api: permanent failure (HTTP $http_code, curl exit $curl_exit)" >&2
      echo "$resp"
      return 1
    fi

    # Transient on a non-idempotent create: only retry when the request
    # provably never took effect (see "Transport policy" above).
    if $non_idempotent && ! _planner_curl_not_sent "$curl_exit" &&
      ! { [ "$curl_exit" -eq 0 ] && _planner_is_rate_limited "$http_code" "$resp"; }; then
      echo "planner-linear-api: ambiguous failure on a non-idempotent mutation (HTTP $http_code, curl exit $curl_exit) — not retried, the write may already have been applied" >&2
      echo "$resp"
      return 1
    fi

    # Transient — retry if attempts remain
    attempt=$((attempt + 1))
    if [ "$attempt" -ge "$max_retries" ]; then
      echo "planner-linear-api: retries exhausted after $attempt attempts (HTTP $http_code)" >&2
      echo "$resp"
      return 2
    fi

    local delay="${delays[$((attempt - 1))]:-4}"
    echo "planner-linear-api: transient failure (HTTP $http_code), retrying in ${delay}s (attempt $attempt/$max_retries)" >&2
    sleep "$delay"
  done
}

# ── Name → id resolution ──────────────────────────────────────────────────────

# True when the argument already looks like a Linear entity UUID.
_planner_is_uuid() {
  [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

# Per-team name→id cache, so creating N tickets costs one lookup per distinct
# label, not one per ticket. Holds a JSON object: {"planned": "uuid", ...}.
declare -gA _PLANNER_LABEL_CACHE 2>/dev/null || true

# Resolve label NAMES to label UUIDs for a team.
#
# IssueCreateInput.labelIds is typed [String!] and takes label UUIDs. Linear does
# not create labels implicitly and has no name-based variant on this input, so
# names must be resolved first. An unresolvable name is a hard failure: silently
# dropping one would produce a ticket missing a label the caller asked for. (The
# planner itself now creates issues with an empty label set; the `planned` label
# this comment once named is retired — ticket manifest existence replaced it.)
#
# The query filters on the requested names rather than listing the workspace, so
# it stays correct in a workspace whose `blocked-by:*` and `INIT-*` families have
# grown past any page size. Workspace-level labels (team == null) are usable by
# any team, so both are accepted, with a team-owned label winning over a
# workspace one of the same name.
#
# Usage: planner_linear_resolve_label_ids <team_id> <label_names_json>
# Output: JSON array of label UUIDs on stdout, in the requested order.
# Returns: 0 on success, 1 when any name is unresolvable.
planner_linear_resolve_label_ids() {
  local team_id="$1" names_json="${2:-[]}"

  # Nothing to resolve
  if [ -z "$names_json" ] || [ "$(echo "$names_json" | jq -r 'length')" = "0" ]; then
    echo "[]"
    return 0
  fi

  # Already UUIDs — pass through untouched (callers may pre-resolve). Matched on
  # the full UUID shape, not a prefix, so a label legitimately named like one
  # ("deadbeef-migration") is still resolved rather than sent through as an id.
  if [ "$(echo "$names_json" | jq -r 'map(test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")) | all')" = "true" ]; then
    echo "$names_json" | jq -c .
    return 0
  fi

  local cache="${_PLANNER_LABEL_CACHE[$team_id]:-}"
  [ -z "$cache" ] && cache="{}"

  # Only look up names the cache does not already hold.
  local wanted
  wanted=$(jq -nc --argjson names "$names_json" --argjson cache "$cache" \
    '[$names[] as $n | select($cache | has($n) | not) | $n] | unique')

  if [ "$(echo "$wanted" | jq -r 'length')" != "0" ]; then
    local query='query LabelIds($names: [String!]!) { issueLabels(first: 250, filter: { name: { in: $names } }) { nodes { id name team { id } } } }'
    local payload resp nodes
    payload=$(jq -nc --arg query "$query" --argjson names "$wanted" \
      '{query: $query, variables: {names: $names}}')
    resp=$(planner_linear_graphql "$payload") || {
      echo "planner-linear-api: label lookup failed for team ${team_id}" >&2
      return 1
    }
    nodes=$(echo "$resp" | jq -c '.data.issueLabels.nodes // []')
    if [ "$nodes" = "null" ]; then nodes="[]"; fi

    # Merge into the cache, preferring a team-owned label over a same-named
    # workspace one.
    cache=$(jq -nc --argjson cache "$cache" --argjson nodes "$nodes" --arg teamId "$team_id" \
      '$cache + (
         [ $nodes[] | .name ] | unique
         | map(. as $n
             | ( [ $nodes[] | select(.name == $n) ]
                 | ( map(select(.team.id == $teamId)) + map(select(.team == null)) )
                 | first )
             | select(. != null)
             | {key: $n, value: .id})
         | from_entries
       )')
    _PLANNER_LABEL_CACHE[$team_id]="$cache"
  fi

  local missing
  missing=$(jq -rn --argjson names "$names_json" --argjson cache "$cache" \
    '[$names[] as $n | select($cache | has($n) | not) | $n] | unique | join(", ")')
  if [ -n "$missing" ]; then
    echo "planner-linear-api: unknown label(s) for team ${team_id}: ${missing}" >&2
    echo "Create them in Linear (or via issueLabelCreate) before planning — the planner" >&2
    echo "does not create labels implicitly, and dropping one would break the ticket-auto fast-path." >&2
    return 1
  fi

  jq -cn --argjson names "$names_json" --argjson cache "$cache" '[$names[] as $n | $cache[$n]]'
}

# Ensure a Linear label exists for a team, creating it if missing.
#
# INIT-* (per-initiative) and blocked-by:* (per-ticket) labels are dynamic —
# each names a real Linear entity (the initiative itself, or a sibling ticket)
# that only gets an id once EpicGen/TicketGen creates it, so they can never be
# pre-seeded in Linear ahead of a run. planner_linear_resolve_label_ids hard-fails
# on an unresolvable name by design (see its own header) — correct for the
# static contract labels (`planned`, `epic`, ... — since retired, see
# planner-doctor.sh), which really were supposed to exist ahead of time, but
# wrong for these: EpicGen's issueCreate for the
# Evidence-Based initiative (INIT-1788116082-4791) failed outright because its
# own INIT-* label did not exist yet, requiring a human to create it and retry
# before Epic Gen could proceed.
#
# Idempotent: looks the name up first (via planner_linear_resolve_label_ids,
# which populates the shared per-team cache on a hit) and only calls
# issueLabelCreate when genuinely absent.
#
# Usage: planner_linear_ensure_label <team_id> <name> [color]
# Output: label UUID on stdout. Returns 1 on failure.
planner_linear_ensure_label() {
  local team_id="$1" name="$2" color="${3:-}"

  if [ -z "$name" ]; then
    echo "planner-linear-api: planner_linear_ensure_label requires a name" >&2
    return 1
  fi

  local ids
  if ids=$(planner_linear_resolve_label_ids "$team_id" "$(jq -nc --arg n "$name" '[$n]')" 2>/dev/null); then
    echo "$ids" | jq -r '.[0]'
    return 0
  fi

  local query='mutation CreateLabel($input: IssueLabelCreateInput!) { issueLabelCreate(input: $input) { success issueLabel { id name } } }'
  local input_json
  input_json=$(jq -nc --arg name "$name" --arg teamId "$team_id" --arg color "$color" \
    '{name: $name, teamId: $teamId} + (if $color == "" then {} else {color: $color} end)')
  local payload resp id
  payload=$(jq -nc --arg query "$query" --argjson input "$input_json" '{query: $query, variables: {input: $input}}')
  resp=$(planner_linear_graphql "$payload") || {
    echo "planner-linear-api: issueLabelCreate failed for '${name}'" >&2
    return 1
  }

  id=$(echo "$resp" | jq -r '.data.issueLabelCreate.issueLabel.id // empty')
  if [ -z "$id" ]; then
    echo "planner-linear-api: issueLabelCreate returned no id for '${name}'" >&2
    return 1
  fi

  local cache="${_PLANNER_LABEL_CACHE[$team_id]:-}"
  [ -z "$cache" ] && cache="{}"
  _PLANNER_LABEL_CACHE[$team_id]=$(echo "$cache" | jq -c --arg n "$name" --arg id "$id" '. + {($n): $id}')

  echo "$id"
}

# Resolve a Linear project by name or id, scoped to a team.
# ── Team resolution ───────────────────────────────────────────────────────────

# Resolve the Linear team to create issues on.
#
# Every issue the planner creates needs a teamId, and nothing else in the planner
# derives one — the phase prompts referenced a $TEAM_ID that was never assigned,
# so every create call would have gone out with an empty team. Resolution order:
#
#   1. an explicit ref (the --team flag, persisted as config)
#   2. $LINEAR_TEAM_ID, the convention ticket-auto already uses
#   3. the workspace's only team, when there is exactly one
#
# More than one team with no ref is an error, not a guess: picking one would file
# a whole initiative against the wrong board.
#
# Usage: planner_linear_resolve_team_id [name_key_or_id]
# Output: team UUID on stdout. Returns 1 if unresolvable.
planner_linear_resolve_team_id() {
  local ref="${1:-${LINEAR_TEAM_ID:-}}"

  if _planner_is_uuid "$ref"; then
    echo "$ref"
    return 0
  fi

  local query='query Teams { teams(first: 250) { nodes { id key name } } }'
  local payload resp id count
  payload=$(jq -nc --arg query "$query" '{query: $query}')
  resp=$(planner_linear_graphql "$payload") || return 1

  if [ -n "$ref" ]; then
    # A team is addressable by key ("CRE") or by name — accept either.
    id=$(echo "$resp" | jq -r --arg ref "$ref" \
      '[.data.teams.nodes[]? | select(.key == $ref or .name == $ref) | .id] | first // ""')
    if [ -z "$id" ]; then
      echo "planner-linear-api: no team with key or name '${ref}'" >&2
      echo "Available: $(echo "$resp" | jq -r '[.data.teams.nodes[]? | "\(.key) (\(.name))"] | join(", ")')" >&2
      return 1
    fi
    echo "$id"
    return 0
  fi

  count=$(echo "$resp" | jq -r '[.data.teams.nodes[]?] | length')
  if [ "$count" = "1" ]; then
    echo "$resp" | jq -r '.data.teams.nodes[0].id'
    return 0
  fi

  if [ "$count" = "0" ]; then
    echo "planner-linear-api: the API token has access to no teams" >&2
    return 1
  fi

  echo "planner-linear-api: ${count} teams are visible — set LINEAR_TEAM_ID or pass --team" >&2
  echo "Available: $(echo "$resp" | jq -r '[.data.teams.nodes[]? | "\(.key) (\(.name))"] | join(", ")')" >&2
  return 1
}

# Usage: planner_linear_resolve_project <team_id> <name_or_id>
# Output: project UUID on stdout. Returns 1 if not found.
planner_linear_resolve_project() {
  local team_id="$1" ref="$2"

  [ -z "$ref" ] && {
    echo ""
    return 0
  }
  if _planner_is_uuid "$ref"; then
    echo "$ref"
    return 0
  fi

  local query='query TeamProjects($teamId: String!) { team(id: $teamId) { projects(first: 250) { nodes { id name } } } }'
  local payload resp id
  payload=$(jq -nc --arg query "$query" --arg teamId "$team_id" '{query: $query, variables: {teamId: $teamId}}')
  resp=$(planner_linear_graphql "$payload") || return 1

  id=$(echo "$resp" | jq -r --arg name "$ref" \
    '[.data.team.projects.nodes[]? | select(.name == $name) | .id] | first // ""')
  if [ -z "$id" ]; then
    echo "planner-linear-api: no project named '${ref}' on team ${team_id}" >&2
    echo "Available: $(echo "$resp" | jq -r '[.data.team.projects.nodes[]?.name] | join(", ")')" >&2
    return 1
  fi
  echo "$id"
}

# List every project on a team.
#
# `planner_linear_resolve_project` only ever answers "what UUID is this name?".
# The project gate needs the other direction — the full set, so it can tell an
# absent --project apart from a workspace that genuinely has no projects (#256).
#
# Usage: planner_linear_list_team_projects <team_id>
# Output: JSON array of {id, name} on stdout ([] when the team has none).
planner_linear_list_team_projects() {
  local team_id="$1"

  if [ -z "$team_id" ]; then
    echo "planner-linear-api: planner_linear_list_team_projects requires a team id" >&2
    return 1
  fi

  local query='query TeamProjects($teamId: String!) { team(id: $teamId) { projects(first: 250) { nodes { id name } } } }'
  local payload resp
  payload=$(jq -nc --arg query "$query" --arg teamId "$team_id" '{query: $query, variables: {teamId: $teamId}}')
  resp=$(planner_linear_graphql "$payload") || return 1

  echo "$resp" | jq -c '[.data.team.projects.nodes[]? | {id, name}]'
}

# Detect projects whose name plausibly names this initiative.
#
# Pure — no network, no state. A project is a candidate when its name appears as a
# case-insensitive substring of the supplied text (the initiative idea and its
# Affected Services). The result is only ever offered to the operator for
# confirmation, never applied: the same rule planner_linear_resolve_team_id
# applies to team ambiguity — never guess, fail loudly instead.
#
# Names shorter than PLANNER_PROJECT_MATCH_MIN_LEN (default 3) are ignored: a
# project called "ML" would match almost any prose, and a spurious single match
# stops a run.
#
# Usage: planner_linear_detect_project_candidates <projects_json> <text>
# Output: matching project names, one per line; empty when none match.
planner_linear_detect_project_candidates() {
  local projects_json="${1:-[]}" text="${2:-}"
  [ -z "$projects_json" ] && projects_json="[]"

  local min_len="${PLANNER_PROJECT_MATCH_MIN_LEN:-3}"
  case "$min_len" in
  '' | *[!0-9]*) min_len=3 ;;
  esac

  printf '%s' "$projects_json" | jq -r --arg text "$text" --argjson min "$min_len" '
    ($text | ascii_downcase) as $hay
    | [ .[]? | .name
        | select(type == "string")
        | select(length >= $min)
        | . as $name
        | ascii_downcase as $needle
        | select($hay | contains($needle))
        | $name ]
    | unique
    | .[]
  ' 2>/dev/null
}

# Resolve a project milestone by name or id within a project.
# Milestone creation is deliberately out of scope — a missing milestone is an error.
# Usage: planner_linear_resolve_milestone <project_id> <name_or_id>
# Output: milestone UUID on stdout. Returns 1 if not found.
planner_linear_resolve_milestone() {
  local project_id="$1" ref="$2"

  [ -z "$ref" ] && {
    echo ""
    return 0
  }
  if _planner_is_uuid "$ref"; then
    echo "$ref"
    return 0
  fi
  if [ -z "$project_id" ]; then
    echo "planner-linear-api: cannot resolve milestone '${ref}' without a project" >&2
    return 1
  fi

  local query='query ProjectMilestones($id: String!) { project(id: $id) { projectMilestones(first: 250) { nodes { id name } } } }'
  local payload resp id
  payload=$(jq -nc --arg query "$query" --arg id "$project_id" '{query: $query, variables: {id: $id}}')
  resp=$(planner_linear_graphql "$payload") || return 1

  id=$(echo "$resp" | jq -r --arg name "$ref" \
    '[.data.project.projectMilestones.nodes[]? | select(.name == $name) | .id] | first // ""')
  if [ -z "$id" ]; then
    echo "planner-linear-api: no milestone named '${ref}' in project ${project_id}" >&2
    echo "Available: $(echo "$resp" | jq -r '[.data.project.projectMilestones.nodes[]?.name] | join(", ")')" >&2
    return 1
  fi
  echo "$id"
}

# ── Issue helpers ─────────────────────────────────────────────────────────────

# Build the IssueCreateInput variables payload. Pure — makes no network call, so
# the payload shape is unit-testable without a token.
#
# Every scalar goes through `jq --arg`, which takes its value as a literal string.
# `--argjson` parses its value as JSON and so aborts on a bare UUID — that was the
# teamId defect. Optional fields are omitted entirely when empty rather than sent
# as null, so a workspace that does not use projects sees an unchanged payload.
#
# `priority` is Linear's integer scale (0 none, 1 urgent, 2 high, 3 medium,
# 4 low); empty omits the field, so the team default applies. Anything else is
# refused (rc 1) rather than sent and rejected by the API mid-run.
#
# Args: <team_id> <title> <description> [label_ids_json] [parent_id] [project_id] [project_milestone_id] [priority]
# Output: {"input": {...}} on stdout.
planner_linear_build_issue_input() {
  local team_id="$1" title="$2" description="$3"
  local label_ids_json="${4:-[]}" parent_id="${5:-}" project_id="${6:-}" milestone_id="${7:-}"
  local priority="${8:-}"

  [ -z "$label_ids_json" ] && label_ids_json="[]"
  case "$priority" in
  "" | [0-4]) ;;
  *)
    echo "planner-linear-api: priority must be 0-4, got '${priority}'" >&2
    return 1
    ;;
  esac

  jq -nc \
    --arg teamId "$team_id" \
    --arg title "$title" \
    --arg description "$description" \
    --argjson labelIds "$label_ids_json" \
    --arg parentId "$parent_id" \
    --arg projectId "$project_id" \
    --arg projectMilestoneId "$milestone_id" \
    --arg priority "$priority" \
    '{
      input: (
        {
          teamId: $teamId,
          title: $title,
          description: $description,
          labelIds: $labelIds
        }
        + (if $parentId == "" then {} else {parentId: $parentId} end)
        + (if $projectId == "" then {} else {projectId: $projectId} end)
        + (if $projectMilestoneId == "" then {} else {projectMilestoneId: $projectMilestoneId} end)
        + (if $priority == "" then {} else {priority: ($priority | tonumber)} end)
      )
    }'
}

# Resolve an issue identifier (CRE-160) or UUID to the issue's UUID. A UUID is
# returned unchanged with no API call. An identifier that does not resolve is a
# hard failure — a child created with no parent would silently fall out of its
# epic.
#
# Usage: planner_linear_resolve_issue_id <identifier|uuid>
# Output: the issue UUID on stdout. Returns 1 when it cannot be resolved.
planner_linear_resolve_issue_id() {
  local ref="$1"
  if [ -z "$ref" ]; then
    echo "planner-linear-api: empty issue reference" >&2
    return 1
  fi
  if _planner_is_uuid "$ref"; then
    echo "$ref"
    return 0
  fi
  local resp id
  resp=$(planner_linear_get_issue "$ref") || resp=""
  id=$(echo "$resp" | jq -r '.data.issue.id // empty' 2>/dev/null)
  if [ -z "$id" ]; then
    echo "planner-linear-api: cannot resolve issue '$ref' to an id" >&2
    return 1
  fi
  echo "$id"
}

# Create a Linear issue.
#
# `parent_id` accepts an issue identifier or a UUID; an identifier is resolved
# to the UUID before the mutation (planner_linear_resolve_issue_id).
#
# `labels_json` accepts label NAMES (the natural thing for callers to have) and
# resolves them to UUIDs before the mutation. Passing UUIDs directly also works.
# `project_ref` / `milestone_ref` accept a name or a UUID; both are optional and
# omitted from the input when empty.
#
# `priority` (optional, 0-4) is passed through to planner_linear_build_issue_input.
#
# Args: <team_id> <title> <description> [labels_json] [parent_id] [project_ref] [milestone_ref] [priority]
# Output: created issue JSON on stdout.
planner_linear_create_issue() {
  local team_id="$1" title="$2" description="$3"
  local labels_json="${4:-[]}" parent_id="${5:-}"
  local project_ref="${6:-${LINEAR_PROJECT:-}}"
  local milestone_ref="${7:-${LINEAR_PROJECT_MILESTONE:-}}"
  local priority="${8:-}"

  local label_ids
  label_ids=$(planner_linear_resolve_label_ids "$team_id" "$labels_json") || return 1

  local project_id=""
  if [ -n "$project_ref" ]; then
    project_id=$(planner_linear_resolve_project "$team_id" "$project_ref") || return 1
  fi

  local milestone_id=""
  if [ -n "$milestone_ref" ]; then
    milestone_id=$(planner_linear_resolve_milestone "$project_id" "$milestone_ref") || return 1
  fi

  # parentId is typed as an issue id; resolve an identifier (CRE-160) to its
  # UUID here so no caller has to know or guess which form issueCreate takes
  # (#499).
  if [ -n "$parent_id" ]; then
    parent_id=$(planner_linear_resolve_issue_id "$parent_id") || return 1
  fi

  local variables
  variables=$(planner_linear_build_issue_input \
    "$team_id" "$title" "$description" "$label_ids" "$parent_id" "$project_id" "$milestone_id" "$priority") || return 1

  local query='mutation CreateIssue($input: IssueCreateInput!) { issueCreate(input: $input) { success issue { id identifier title url } } }'
  local payload
  payload=$(jq -nc --arg query "$query" --argjson variables "$variables" '{query: $query, variables: $variables}')

  planner_linear_graphql "$payload"
}

# Fetch a single issue by identifier (e.g., "CRE-123").
# Args: <issue_identifier>
# Output: issue JSON on stdout.
planner_linear_get_issue() {
  local identifier="$1"

  local query='query GetIssue($id: String!) { issue(id: $id) { id identifier title description state { name } labels { nodes { name } } parent { id } } }'
  local payload
  payload=$(jq -nc --arg query "$query" --arg id "$identifier" '{query: $query, variables: {id: $id}}')

  planner_linear_graphql "$payload"
}

# The issues of a team that carry one marker line (the create path's
# re-entry, planner_entity_prepare_create). Read-only: one `issues` query per
# page of 50, for the team and for `createdAt` at or after <since>.
#
# An issue is printed only when one whole line of its description (CR
# dropped) is exactly <marker_line> and its `createdAt`, to the second, is at
# or after <since>. A title is never looked at. Nothing is printed unless
# every page was read: a failed call, an answer of another shape, a next page
# with no cursor, or more than 40 pages is rc 1 with no output, so a caller
# never takes a partial list for "none".
#
# Usage: planner_linear_find_marked_issues <team_id> <since: YYYY-MM-DDTHH:MM:SSZ> <marker_line>
# Output: one issue identifier per line, in the tracker's order. rc 0 or 1.
planner_linear_find_marked_issues() {
  local team_id="$1" since="$2" marker="$3"
  local query payload resp page after="" pages=0 out="" found
  if [ -z "$team_id" ] || [ -z "$marker" ] ||
    ! [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    echo "planner-linear-api: marked-issue lookup needs a team id, a UTC time and a marker line" >&2
    return 1
  fi
  query='query MarkedIssues($filter: IssueFilter, $after: String) { issues(filter: $filter, first: 50, after: $after) { nodes { identifier createdAt description } pageInfo { hasNextPage endCursor } } }'
  while true; do
    pages=$((pages + 1))
    if [ "$pages" -gt 40 ]; then
      echo "planner-linear-api: marked-issue lookup stopped after 40 pages" >&2
      return 1
    fi
    payload=$(jq -nc --arg query "$query" --arg team "$team_id" --arg since "$since" --arg after "$after" \
      '{query: $query, variables: {filter: {team: {id: {eq: $team}}, createdAt: {gte: $since}},
        after: (if $after == "" then null else $after end)}}') || return 1
    resp=$(planner_linear_graphql "$payload" 2>/dev/null) || return 1
    page=$(jq -c '.data.issues
      | select(type == "object" and (.nodes | type) == "array" and (.pageInfo | type) == "object")' \
      <<<"$resp" 2>/dev/null) || return 1
    [ -n "$page" ] || return 1
    found=$(jq -r --arg m "$marker" --arg since "$since" '
      .nodes[]
      | select(type == "object")
      | select((.identifier | type) == "string" and (.createdAt | type) == "string")
      | select((.createdAt | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?Z$"))
               and ((.createdAt[0:19] + "Z") >= $since))
      | select((.description // "" | strings | gsub("\r"; "") | split("\n") | index($m)) != null)
      | .identifier' <<<"$page" 2>/dev/null) || return 1
    if [ -n "$found" ]; then
      out+="${found}"$'\n'
    fi
    if [ "$(jq -r '.pageInfo.hasNextPage == true' <<<"$page")" != "true" ]; then
      break
    fi
    after=$(jq -r '.pageInfo.endCursor // "" | strings' <<<"$page" 2>/dev/null) || after=""
    [ -n "$after" ] || return 1
  done
  printf '%s' "$out"
  return 0
}

# Replace an issue's description (issue #498). Epic Gen step 5c uses it to write
# the Branch Directive-appended description back to the epic — the call the
# phase prompt used to leave as a "... Linear API update call ..." placeholder.
# Args: <issue_identifier_or_id> <description>
# Output: the issueUpdate response JSON on stdout.
# Returns: 0 only when Linear reports success:true; 1 on any failure (transport
# error, GraphQL error, or success:false), with a reason on stderr.
planner_linear_update_issue_description() {
  local identifier="$1" description="$2"

  if [ -z "$identifier" ]; then
    echo "planner-linear-api: update_issue_description requires an issue id" >&2
    return 1
  fi

  local query='mutation UpdateIssue($id: String!, $input: IssueUpdateInput!) { issueUpdate(id: $id, input: $input) { success issue { id identifier } } }'
  local payload
  payload=$(jq -nc --arg query "$query" --arg id "$identifier" --arg desc "$description" \
    '{query: $query, variables: {id: $id, input: {description: $desc}}}')

  local resp
  resp=$(planner_linear_graphql "$payload") || {
    echo "planner-linear-api: issueUpdate failed for ${identifier}" >&2
    echo "$resp"
    return 1
  }

  if ! echo "$resp" | jq -e '.data.issueUpdate.success == true' >/dev/null 2>&1; then
    echo "planner-linear-api: issueUpdate for ${identifier} did not report success" >&2
    echo "$resp"
    return 1
  fi

  echo "$resp"
}
