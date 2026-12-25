#!/usr/bin/env bash
# planner-skill-ref.sh — print the installed path of a file inside a
# ticket-planner skill directory (typically `references/<name>.md`).
#
# Usage:
#   bash "${PLUGIN_ROOT}/lib/planner-skill-ref.sh" <skill> <file>
#   e.g. planner-skill-ref.sh ticket-planner references/replan.md
#
# The planner's twin of ticket-auto-pipeline's lib/skill-ref.sh, which answers
# for that plugin's skills only. Resolves `skills/<skill>/<file>` through
# planner_cache_find (planner-plugin-cache.sh), a wrapper over the one
# resolver: this checkout, the recorded development root, else the install
# that installed_plugins.json records. SKILL.md's lib root comes from the same
# resolver, so a skill and its references are one version. Never
# CLAUDE_PLUGIN_ROOT (not set in every shell), and never the synced
# ~/.claude/skills folder, which holds lib/*.sh and no skill file.
#
# Exit codes:
#   0  path printed on stdout
#   1  the plugin does not resolve or has no such file (message on stderr, stdout empty)
#   2  usage: fewer than two arguments, an empty one, or an absolute path or
#      `..` component in either (a caller cannot leave the skill directory)

set -eo pipefail

_PSR_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_psr_usage() {
  echo "usage: planner-skill-ref.sh <skill> <file>${1:+ — $1}" >&2
  exit 2
}

# Refuse an absolute path or any `..` path component.
_psr_check_component() {
  local what="$1" value="$2"
  case "$value" in
  "") _psr_usage "empty ${what}" ;;
  /*) _psr_usage "${what} must be relative: ${value}" ;;
  esac
  case "/${value}/" in
  */../*) _psr_usage "${what} must not contain '..': ${value}" ;;
  esac
  return 0
}

[ "$#" -ge 2 ] || _psr_usage
_psr_check_component skill "$1"
_psr_check_component file "$2"

if ! declare -f planner_cache_find >/dev/null 2>&1; then
  if [ ! -f "$_PSR_LIB_DIR/planner-plugin-cache.sh" ]; then
    echo "planner-skill-ref.sh: planner-plugin-cache.sh not found in $_PSR_LIB_DIR" >&2
    exit 1
  fi
  # shellcheck source=planner-plugin-cache.sh
  source "$_PSR_LIB_DIR/planner-plugin-cache.sh"
fi

path=$(planner_cache_find ticket-planner "skills/${1}/${2}")
if [ -z "$path" ] || [ ! -f "$path" ]; then
  echo "planner-skill-ref.sh: no installed copy of skills/${1}/${2} (ticket-planner)" >&2
  exit 1
fi
echo "$path"
