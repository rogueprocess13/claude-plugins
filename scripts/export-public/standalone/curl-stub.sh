#!/usr/bin/env bash
# curl-stub.sh — stands in for curl during the standalone check
# (scripts/export-public/standalone-check.sh). No network: it answers the
# tracker's GraphQL calls from fixed text and fails every other request the
# way an unreachable host does (exit 7). Every call is written to
# $STANDALONE_CALLS. The stub ticket is STUB-1 in team STUB; its description
# is the file $STANDALONE_BODY.
payload=""
url=""
prev=""
for a in "$@"; do
  [ "$prev" = "-d" ] && payload="$a"
  case "$a" in http://* | https://*) url="$a" ;; esac
  prev="$a"
done
printf 'curl %s %s\n' "$url" "$(printf '%s' "$payload" | tr '\n' ' ' | cut -c1-200)" >>"${STANDALONE_CALLS:-/dev/null}"

case "$url" in
*linear.app/graphql*) ;;
*) exit 7 ;;
esac

TEAM_ID="00000000-0000-4000-8000-000000000001"
issue() {
  jq -cn --arg team "$TEAM_ID" --rawfile body "${STANDALONE_BODY:-/dev/null}" '{
    id: "00000000-0000-4000-8000-0000000000a1", identifier: "STUB-1",
    title: "Remove the unused legacy-report build profile", description: $body,
    priority: 3, url: "https://tracker.invalid/STUB-1",
    createdAt: "2026-01-01T00:00:00.000Z", dueDate: null, estimate: null,
    startedAt: null, completedAt: null, team: {id: $team, name: "Stub", key: "STUB"},
    state: {id: "s-backlog", name: "Backlog", type: "backlog"},
    labels: {nodes: []}, project: null, parent: null, children: {nodes: []},
    relations: {nodes: []}, inverseRelations: {nodes: []},
    comments: {nodes: [], pageInfo: {hasNextPage: false, endCursor: null}},
    assignee: null, creator: {id: "u-1", name: "Stub User"}
  }'
}
team="{\"id\":\"$TEAM_ID\",\"key\":\"STUB\",\"name\":\"Stub\"}"
case "$payload" in
*issueCreate*) body="{\"data\":{\"issueCreate\":{\"success\":true,\"issue\":$(issue)}}}" ;;
*issueUpdate*) body="{\"data\":{\"issueUpdate\":{\"success\":true,\"issue\":$(issue)}}}" ;;
*commentCreate*) body='{"data":{"commentCreate":{"success":true,"comment":{"id":"c-1"}}}}' ;;
*"issues(filter"*) body='{"data":{"issues":{"nodes":[]}}}' ;;
*"team(id"*) body=$(jq -cn --arg id "$TEAM_ID" '{data: {team: {id: $id, name: "Stub", key: "STUB",
    states: {nodes: [("Approve Backlog Blocked Canceled Done Ready Review Todo UAT" | split(" "))[] | {id: ("s-" + ascii_downcase), name: ., type: "unstarted"}]},
    labels: {nodes: [("needs-adr needs-info pre-approved rejected repro-failed reviewed" | split(" "))[] | {id: ("l-" + .), name: ., parent: null}],
      pageInfo: {hasNextPage: false, endCursor: null}}}}}') ;;
*teams*) body="{\"data\":{\"teams\":{\"nodes\":[$team]}}}" ;;
*"issue(id"*) body="{\"data\":{\"issue\":$(issue)}}" ;;
*viewer*) body='{"data":{"viewer":{"id":"u-1","name":"Stub User","email":"stub@example.invalid"}}}' ;;
*) body='{"data":{}}' ;;
esac
printf '%s\n200' "$body"
