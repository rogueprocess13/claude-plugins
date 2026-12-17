#!/usr/bin/env bash
# planner-artifacts.sh — resolve and check planner artifact plane directories.
# Sourceable bash library. Does NOT set -euo pipefail (caller controls error
# handling). Derives the shared filesystem path where planner-authored artifacts
# (body.md, exploration.md, proposal.md) live for a given ticket.
#
# Exit codes:
#   0 — directory present / file exists
#   1 — directory missing (including: no local initiative index entry —
#       tracker-planner-and-fallback-cutover 3.3 removed the live
#       description-fetch-and-parse fallback this used to fall through to)
#
# Dependencies: manifest-read.sh (for _manifest_initiative_for_ticket)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/planned-ticket-check.sh"
source "$SCRIPT_DIR/manifest-read.sh"
#
# Usage:
#   source lib/planner-artifacts.sh
#   resolve_planner_dir "CRE-205"     # prints path, exit 0/1/2
#   has_planner_body "CRE-205"        # exit 0 if body.md present
#   has_planner_proposal "CRE-205"    # exit 0 if proposal.md present

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# ── Public API ────────────────────────────────────────────────────────────────

# resolve_planner_dir <TID> [description] [has_planned_label]
# Prints the planner artifact directory path for the ticket.
# Fetches ticket via get_issue if description not provided inline.
# Exit 0 → directory exists (path printed), 1 → directory missing,
# 2 → no Initiative field found.
# Two-user deployment: a path with a link in it is not resolved. The name
# itself is printed, exit 1, so that a caller who asks wz_view for a file
# below it is refused, not told that there is none.
resolve_planner_dir() {
  local ticket_id="$1"
  local description="${2:-}"
  local has_planned_label="${3:-}"

  # Derive path: $REPOS_ROOT/.ticket-auto/initiatives/{INIT}/tickets/{TID}/planner/
  local repos_root="${REPOS_ROOT:-}"
  if [ -z "$repos_root" ]; then
    echo "planner-artifacts: REPOS_ROOT is not set" >&2
    return 1
  fi

  # tracker-planner-and-fallback-cutover (3.3): {INIT} resolves from the
  # local initiative index alone — no live fetch, no description parsing,
  # no fallback. A ticket with no index entry (predates the manifest era,
  # or the write failed) is reported as directory-missing, never routed
  # onto a live description fetch (ticket-local-manifest spec:
  # resolve_planner_dir "SHALL NOT fetch the ticket's description").
  local initiative
  initiative=$(_manifest_initiative_for_ticket "$ticket_id" 2>/dev/null)
  [ -n "$initiative" ] || return 1

  # Sanitize path components — reject traversal sequences and non-ID characters.
  # Initiative IDs are alphanumeric with hyphens (e.g. INIT-42).
  # Ticket IDs are uppercase alphanumeric with hyphens (e.g. CRE-205).
  if ! [[ "$initiative" =~ ^[A-Za-z0-9][-A-Za-z0-9]*$ ]]; then
    echo "planner-artifacts: invalid Initiative value '$initiative'" >&2
    return 1
  fi
  if ! [[ "$ticket_id" =~ ^[A-Za-z0-9][-A-Za-z0-9]*$ ]]; then
    echo "planner-artifacts: invalid ticket ID '$ticket_id'" >&2
    return 1
  fi

  local planner_dir="$repos_root/.ticket-auto/initiatives/$initiative/tickets/$ticket_id/planner"

  # Defense-in-depth: resolve and verify the path stays within the allowed prefix.
  # Even after character validation, ensure no symlink or filesystem trickery escapes.
  local resolved allowed_prefix
  local named="$planner_dir"
  resolved=$(realpath "$planner_dir" 2>/dev/null) || true
  allowed_prefix=$(realpath "$repos_root/.ticket-auto/initiatives/" 2>/dev/null) || true
  if wz_on && [ "$resolved" != "$allowed_prefix/${named#"$repos_root/.ticket-auto/initiatives/"}" ]; then
    echo "$named"
    return 1
  fi
  if [ -n "$allowed_prefix" ] && [ -n "$resolved" ]; then
    if [[ "$resolved" != "$allowed_prefix"/* ]]; then
      echo "planner-artifacts: path traversal rejected — '$planner_dir' resolves outside '$allowed_prefix'" >&2
      return 1
    fi
    planner_dir="$resolved"
  fi

  if [ -d "$planner_dir" ]; then
    echo "$planner_dir"
    return 0
  fi

  # Directory doesn't exist — print the path anyway for diagnostics, but exit 1
  echo "$planner_dir"
  return 1
}

# has_planner_body <TID> [description] [has_planned_label]
# Exit 0 if planner/body.md exists for the ticket, 1 otherwise.
has_planner_body() {
  local planner_dir
  planner_dir=$(resolve_planner_dir "$@" 2>/dev/null) || return 1

  [ -f "$planner_dir/body.md" ] && return 0
  return 1
}

# has_planner_proposal <TID> [description] [has_planned_label]
# Exit 0 if planner/proposal.md exists for the ticket, 1 otherwise.
has_planner_proposal() {
  local planner_dir
  planner_dir=$(resolve_planner_dir "$@" 2>/dev/null) || return 1

  [ -f "$planner_dir/proposal.md" ] && return 0
  return 1
}

# ── Self-test mode ────────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ]; then
  echo "Running self-tests..."

  # Block extraction
  desc='## Planner Context
**Initiative:** INIT-42
**Epic:** EPIC-1

## Next Section'
  block=$(_extract_planner_context_block "$desc")
  if grep -q "INIT-42" <<<"$block" 2>/dev/null; then
    echo "✓ block extraction includes Initiative"
  else
    echo "✗ block extraction missing Initiative"
  fi

  if ! grep -q "Next Section" <<<"$block"; then
    echo "✓ block extraction stops at next ## heading"
  else
    echo "✗ block extraction includes content past next ## heading"
  fi

  # resolve_planner_dir with no REPOS_ROOT → exit 1
  saved_root="${REPOS_ROOT:-}"
  unset REPOS_ROOT
  if ! resolve_planner_dir "TEST-1" "## Planner Context
**Initiative:** INIT-1" "true" 2>/dev/null; then
    echo "✓ missing REPOS_ROOT → exit 1"
  else
    echo "✗ missing REPOS_ROOT should exit 1"
  fi
  [ -n "$saved_root" ] && export REPOS_ROOT="$saved_root"

  echo "Self-tests complete — run test-planner-artifacts.sh for full coverage."
  exit 0
fi
