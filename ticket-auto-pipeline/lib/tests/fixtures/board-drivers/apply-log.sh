#!/usr/bin/env bash
# apply-log.sh — TEST-ONLY board driver that records EVERY apply call.
#
# Unlike jsonl-audit.sh, which keeps one record per seq, this driver appends
# one line per call, so a test sees an event that was sent to the board
# twice (a replay). Never referenced in production config.
#
# Usage: apply-log.sh apply <TID> <EVENT> <SEQ> <JSON_DATA>
#
# One JSON line per call in {log dir}/{TID}-board-calls-apply-log.jsonl.
# APPLY_LOG_FAIL=1 makes every call fail (exit 1) after it is recorded.
set -eo pipefail

case "${1:-}" in
apply)
  tid="${2:-}" event="${3:-}" seq="${4:-}"
  if [ -z "$tid" ] || [ -z "$event" ] || [ -z "$seq" ]; then
    echo "apply-log.sh apply: TID, EVENT and SEQ are required" >&2
    exit 2
  fi
  dir="${FLEET_PIPELINE_LOG_DIR:-./logs}"
  mkdir -p "$dir" 2>/dev/null || true
  jq -nc --arg tid "$tid" --arg event "$event" --argjson seq "$seq" \
    '{tid: $tid, event: $event, seq: $seq}' >>"$dir/${tid}-board-calls-apply-log.jsonl"
  [ "${APPLY_LOG_FAIL:-}" = 1 ] && exit 1
  exit 0
  ;;
*)
  echo "Usage: apply-log.sh apply <TID> <EVENT> <SEQ> <JSON_DATA>" >&2
  exit 1
  ;;
esac
