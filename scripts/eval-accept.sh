#!/usr/bin/env bash
# eval-accept.sh — accept a small edit to a group's owned prompt files without
# a real-model run (reviewer-eval-harness; `make eval-accept GROUP= REASON=`).
# For a typo or a reworded sentence. A person's decision: it is refused in a
# session that carries an agent variable (CLAUDE_CODE_SESSION_ID,
# FLEET_WORKER_PID or FLEET_GENERATION), whatever EVAL_AGENT_BUDGET_USD is.
# It does not ask for a terminal, so a process that unsets those variables is
# not stopped: this is a drift guard, not a security control.
#
# Usage: eval-accept.sh --group <plugin>/<group> --reason "<why no run is needed>" [--root DIR]
#
# It moves each owned file's `accepted` blob in the stamp to the file's current
# content, keeps `evaluated`, and adds an `accept` row with the date, the
# changed-line count and the reason. check-eval-stamp.sh lists every accept
# under ACCEPTED:.
#
# Refused when: the reason is empty; the group has no valid stamp; the case
# set or the set of owned files changed (that needs a run); the group already
# has 2 accepts since its last real run; the lines changed since `evaluated`,
# over all owned files, are more than 5 (per file, the larger of lines added
# and lines removed); or an evaluated version is not in this clone's git
# objects, so the lines cannot be counted. A real run resets both counts.
#
# One accept per group at a time: the stamp is read, checked and written under
# an exclusive `flock` on the group's folder, so a second accept started
# meanwhile waits (60 s at most, then it is refused) and then judges the stamp
# the first one wrote. On a machine with no `flock` nothing is locked.
#
# Exit 0 accepted, 2 usage, 3 refused.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
GROUP=""
REASON=""
die() {
  echo "eval-accept: $1" >&2
  exit 2
}
refuse() {
  echo "eval-accept: refused — $1" >&2
  exit 3
}
while [ "$#" -gt 0 ]; do
  case "$1" in
  --group | --reason | --root)
    [ "$#" -ge 2 ] || die "$1 needs a value"
    case "$1" in
    --group) GROUP="$2" ;;
    --reason) REASON="$2" ;;
    --root) ROOT="$2" ;;
    esac
    shift 2
    ;;
  *) die "unknown argument: $1" ;;
  esac
done
case "$GROUP" in
*/*/* | /* | */ | *..* | "") die "--group must be <plugin>/<group> (make eval-accept GROUP=<plugin>/<group> REASON=\"...\")" ;;
*/*) ;;
*) die "--group must be <plugin>/<group> (make eval-accept GROUP=<plugin>/<group> REASON=\"...\")" ;;
esac
[ -d "$ROOT" ] || die "root not found: $ROOT"
ROOT="$(cd "$ROOT" && pwd)"
PLUGIN="${GROUP%%/*}"
GDIR="$ROOT/$PLUGIN/evals/${GROUP#*/}"
[ -f "$GDIR/group.yaml" ] || die "no such group: $PLUGIN/evals/${GROUP#*/}"
# shellcheck source=scripts/eval-stamp-lib.sh
source "$SELF_DIR/eval-stamp-lib.sh"
# shellcheck source=/dev/null
source "$SELF_DIR/../ticket-auto-pipeline/lib/human-terminal.sh"
RUN="make eval GROUP=$GROUP"

if human_terminal_agent_context; then
  refuse "accepting an edit without a run is a person's decision. Ask them to run this in their own terminal: make eval-accept GROUP=$GROUP REASON=\"...\""
fi
REASON="$(printf '%s' "$REASON" | tr '\t\n\r' '   ' | sed -E 's/^ +//; s/ +$//')"
[ -n "$REASON" ] || refuse "REASON is empty. Say why this edit needs no real run"

STAMP="$GDIR/stamp.tsv"
# Held until this process ends: every read of the stamp below and the write.
if command -v flock >/dev/null 2>&1; then
  exec 9<"$GDIR"
  flock -w 60 9 || refuse "another eval-accept for $GROUP is still running. Run it again when that one has ended"
fi
[ -f "$STAMP" ] || refuse "the group has no stamp. Run: $RUN"
eval_stamp_wellformed "$STAMP" >/dev/null && [ "$(awk -F'\t' '$1 == "digest" { print $2 }' "$STAMP")" = "$(eval_stamp_digest "$STAMP")" ] ||
  refuse "the stamp is malformed or its digest does not match. Run: $RUN"
[ "$(awk -F'\t' '$1 == "cases" { print $2 }' "$STAMP")" = "$(eval_cases_hash "$ROOT" "$GDIR")" ] ||
  refuse "the case set changed; that needs a real run. Run: $RUN"
[ "$(eval_owned_paths "$ROOT" "$PLUGIN" "$GDIR")" = "$(awk -F'\t' '$1 == "file" { print $2 }' "$STAMP" | LC_ALL=C sort)" ] ||
  refuse "the set of owned files changed; that needs a real run. Run: $RUN"
N=$(grep -c $'^accept\t' "$STAMP" || true)
[ "$N" -lt "$EVAL_ACCEPT_MAX" ] ||
  refuse "the group already has ${N} accepts since its last real run (at most ${EVAL_ACCEPT_MAX}). Run: $RUN"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
LINES_CHANGED=0
MOVED=0
: >"$TMP/rows"
while IFS= read -r p; do
  ev=$(eval_stamp_file_field "$STAMP" "$p" evaluated)
  ac=$(eval_stamp_file_field "$STAMP" "$p" accepted)
  [ -f "$ROOT/$p" ] || refuse "$p does not exist. Run: $RUN"
  now=$(eval_blob "$ROOT/$p")
  [ "$now" = "$ac" ] || MOVED=1
  if [ "$now" != "$ev" ]; then
    git -C "$ROOT" cat-file -p "$ev" >"$TMP/old" 2>/dev/null ||
      refuse "the evaluated version of $p is not in this clone, so its changed lines cannot be counted. Run: $RUN"
    added=$(diff "$TMP/old" "$ROOT/$p" | grep -c '^>' || true)
    removed=$(diff "$TMP/old" "$ROOT/$p" | grep -c '^<' || true)
    LINES_CHANGED=$((LINES_CHANGED + (added > removed ? added : removed)))
  fi
  printf 'file\t%s\tevaluated=%s\taccepted=%s\n' "$p" "$ev" "$now" >>"$TMP/rows"
done < <(awk -F'\t' '$1 == "file" { print $2 }' "$STAMP")
[ "$MOVED" -eq 1 ] || refuse "nothing to accept: every owned file is the accepted version"
[ "$LINES_CHANGED" -le "$EVAL_ACCEPT_MAX_LINES" ] ||
  refuse "${LINES_CHANGED} lines changed since the last real run (at most ${EVAL_ACCEPT_MAX_LINES} may be accepted). Run: $RUN"

{
  grep -E $'^(#|meta\t|cases\t)' "$STAMP"
  cat "$TMP/rows"
  grep $'^accept\t' "$STAMP" || true
  printf 'accept\t%s\tlines=%s\t%s\n' "$(date -u +%Y-%m-%d)" "$LINES_CHANGED" "$REASON"
} >"$TMP/stamp"
eval_stamp_seal "$TMP/stamp"
cp "$TMP/stamp" "$STAMP"
echo "eval-accept: accepted ${LINES_CHANGED} changed line(s) for ${GROUP} (accept $((N + 1)) of ${EVAL_ACCEPT_MAX}): ${REASON}"
echo "eval-accept: commit ${STAMP#"$ROOT"/}; make check-evals lists it under ACCEPTED: until the next real run"
