#!/usr/bin/env bash
# reconcile-comments.sh — boundary detection for pipeline comment reconciliation.
# Reads normalized comments JSON array from stdin.
# Args: <ticket_id> <log_file>
# Outputs structured key:value data for the orchestrator to parse:
#   LAST_RECONCILE_AT     the later of the appraisal comment's time and the
#                         newest comment the last finished reconcile fetched
#                         (the log's `GATE|reconcile|info|fetched newest=`
#                         record; see below). Never an amendment comment's time.
#   APPRAISAL_COMMENT_AT  the newest appraisal comment, else the log's first
#                         APPRAISE done line
#   UNPROCESSED_COMMENTS  the comments after LAST_RECONCILE_AT that are not
#                         the pipeline's own (`createdAt|user|body`), or (none)
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

TICKET_ID="${1:-}"
LOG_FILE="${2:-}"
[ -z "$TICKET_ID" ] && {
  echo "Usage: $0 <ticket_id> <log_file>" >&2
  exit 1
}
[ -z "$LOG_FILE" ] && {
  echo "Usage: $0 <ticket_id> <log_file>" >&2
  exit 1
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/linear-api.sh"

# Read stdin and normalize
COMMENTS_JSON=$(cat | normalize_comments)

# Pipeline-authored comments are recognised (to leave them out of the list,
# and the appraisal one as a boundary) by a hidden marker the posting
# skill appends verbatim (GitHub #568/#582): agents paraphrase the bold
# heading ("**Ticket appraised.**"), so an exact prefix match let the
# pipeline's own comment count as unprocessed user feedback. Comments
# without the marker (legacy, or a marker the agent dropped) fall back to a
# tolerant heading match.
APPRAISAL_MARKER='<!-- ticket-auto:appraisal -->'
AMENDMENT_MARKER='<!-- ticket-auto:amendment -->'
# shellcheck disable=SC2016 # jq program, not shell expansion
JQ_DEFS='
  def is_appraisal: (.body // "") as $b
    | ($b | contains($appraisal_marker))
      or ($b | test("^\\s*\\*\\*\\s*Ticket appraised\\b"; "i"));
  def is_amendment: (.body // "") as $b
    | ($b | contains($amendment_marker))
      or ($b | test("^\\s*\\*\\*\\s*Amendment cycle\\s*#"; "i"));
'
_jq() {
  jq -r --arg appraisal_marker "$APPRAISAL_MARKER" \
    --arg amendment_marker "$AMENDMENT_MARKER" "$@"
}

# Find appraisal comment
APPRAISAL_COMMENT_AT=$(echo "$COMMENTS_JSON" | _jq \
  "$JQ_DEFS"' .[] | select(is_appraisal) | .createdAt' |
  sort | tail -1)

# Fallback to pipeline log if no appraisal comment found (deleted, or pre-standardization)
if [ -z "$APPRAISAL_COMMENT_AT" ]; then
  APPRAISAL_COMMENT_AT=$(grep '|APPRAISE|appraise|done|' "$LOG_FILE" 2>/dev/null |
    head -1 | cut -d'|' -f1 || true)
fi

# What the last finished reconcile fetched. gate-reconcile-prep.sh logs
# `GATE|reconcile|info|fetched newest=<createdAt>` for every fetch: the
# tracker's own time of the newest comment it read, never this host's clock.
# A cycle has finished with its fetch once its own closing line follows it:
# `GATE|reconcile|done|cycle#N held:` or `GATE|reconcile|done|clean`. The
# fetch line before the log's last such line is the boundary. A fetch with
# no such line after it is none, so its comments are shown again: also when
# the cycle died after its `amended #N` line (the amend step answers
# AMEND=already on the next run, so nothing is appended twice).
#
# An amendment comment is never a boundary. Anyone who can comment can post
# its marker, the pipeline and a person post with one tracker key, and the
# pipeline posts it some time after its fetch: a comment written in between
# was shown to no reconcile. A value that is not a time, and a log with no
# such record (a ticket reconciled before this record existed), leave the
# appraisal as the boundary: more comments are shown, never fewer.
LAST_FETCH_AT=""
if [ -f "$LOG_FILE" ] && [ -r "$LOG_FILE" ]; then
  _rc_end=$(grep -n '^[^|]*|GATE|reconcile|done|\(cycle#[0-9][0-9]* held:\|clean\)' "$LOG_FILE" 2>/dev/null |
    tail -n 1 | cut -d: -f1 || true)
  if [ -n "$_rc_end" ]; then
    LAST_FETCH_AT=$(head -n "$_rc_end" "$LOG_FILE" 2>/dev/null |
      grep '^[^|]*|GATE|reconcile|info|fetched newest=' | tail -n 1 | cut -d'|' -f5 || true)
    LAST_FETCH_AT="${LAST_FETCH_AT#fetched newest=}"
    [[ "$LAST_FETCH_AT" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$ ]] || LAST_FETCH_AT=""
  fi
fi

# LAST_RECONCILE_AT is the later of the appraisal and that fetch
if [ -n "$LAST_FETCH_AT" ] && [[ "$LAST_FETCH_AT" > "$APPRAISAL_COMMENT_AT" ]]; then
  LAST_RECONCILE_AT="$LAST_FETCH_AT"
else
  LAST_RECONCILE_AT="$APPRAISAL_COMMENT_AT"
fi

# Extract comments strictly after boundary, excluding pipeline-authored comments
UNPROCESSED_COMMENTS=$(echo "$COMMENTS_JSON" | _jq --arg boundary "$LAST_RECONCILE_AT" \
  "$JQ_DEFS"' .[] | select(.createdAt > $boundary) | select((is_appraisal or is_amendment) | not) | "\(.createdAt)|\(.user.name)|\(.body)"')

echo "LAST_RECONCILE_AT: ${LAST_RECONCILE_AT}"
echo "APPRAISAL_COMMENT_AT: ${APPRAISAL_COMMENT_AT}"
echo "UNPROCESSED_COMMENTS:"
if [ -n "$UNPROCESSED_COMMENTS" ]; then
  echo "$UNPROCESSED_COMMENTS"
else
  echo "(none)"
fi
