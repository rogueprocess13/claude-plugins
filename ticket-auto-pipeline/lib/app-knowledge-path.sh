#!/usr/bin/env bash
# app-knowledge-path.sh — where a project's navigation hints and app knowledge
# live (app-knowledge-in-wiki, design D2 and D3). Every skill that reads or
# writes them takes the two paths from here and never builds them itself.
#
# Usage:
#   app-knowledge-path.sh [--tickets-root P] [--wiki-root P]
#
# Resolution, the same precedence the runtime preamble uses for a project
# field (env first, then the project CLAUDE.md, via claude_md_field):
#   tickets root  --tickets-root, else $TICKETS_ROOT, else the current folder
#   wiki root     --wiki-root, else $WIKI_ROOT, else WIKI_ROOT in
#                 <tickets root>/CLAUDE.md. A relative value is taken from
#                 the tickets root.
#
# Rule:
#   no wiki root                       -> tickets: <tickets>/nav-hints.md and
#                                         <tickets>/app-knowledge.md
#   wiki root, files not moved yet     -> tickets, plus one warning on stderr.
#     "Not moved" means <tickets>/nav-hints.md exists and
#     <wiki>/app/navigation.md is missing or holds no entry yet (only the
#     header wiki-bootstrap.sh scaffolds: no `##`/`###` heading other than
#     `## Errata`). The script never reads both files and never merges.
#   otherwise                          -> wiki: <wiki>/app/navigation.md and
#                                         <wiki>/app/knowledge.md
#
# Output (eval-safe, printf %q):
#   APP_NAV_FILE=<path>
#   APP_KNOWLEDGE_FILE=<path>
#   APP_KNOWLEDGE_HOME=wiki|tickets
#   APP_KNOWLEDGE_REASON=wiki|no-wiki|not-moved
# The files may not exist: a writer creates them, a reader treats a missing
# file as empty.
# Exit: 0 always (an unknown argument is a stderr line and is ignored).
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).
set -eo pipefail

_AKP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./claude-md-field.sh
source "$_AKP_DIR/claude-md-field.sh"

# rc 0 when file $1 holds at least one hint or rule entry: a `##` or `###`
# heading other than `## Errata`.
_akp_has_entries() {
  [ -f "$1" ] || return 1
  grep -qE '^#{2,3}[[:space:]]+' "$1" 2>/dev/null || return 1
  grep -E '^#{2,3}[[:space:]]+' "$1" 2>/dev/null | grep -qvE '^##[[:space:]]+Errata[[:space:]]*$'
}

_akp_tickets=""
_akp_wiki=""
while [ $# -gt 0 ]; do
  case "$1" in
  --tickets-root) _akp_tickets="${2:-}" ;;
  --wiki-root) _akp_wiki="${2:-}" ;;
  *)
    echo "app-knowledge-path: unknown argument ignored: $1" >&2
    shift
    continue
    ;;
  esac
  shift 2 || shift $#
done

[ -n "$_akp_tickets" ] || _akp_tickets="${TICKETS_ROOT:-}"
[ -n "$_akp_tickets" ] || _akp_tickets="$PWD"
_akp_tickets="${_akp_tickets%/}"
[ -n "$_akp_tickets" ] || _akp_tickets="/"

[ -n "$_akp_wiki" ] || _akp_wiki="${WIKI_ROOT:-}"
if [ -z "$_akp_wiki" ]; then
  _akp_wiki=$(claude_md_field "$_akp_tickets/CLAUDE.md" WIKI_ROOT 2>/dev/null) || _akp_wiki=""
fi
case "$_akp_wiki" in
"" | /*) ;;
*) _akp_wiki="$_akp_tickets/${_akp_wiki#./}" ;;
esac
_akp_wiki="${_akp_wiki%/}"

_akp_t_nav="$_akp_tickets/nav-hints.md"
_akp_t_know="$_akp_tickets/app-knowledge.md"

if [ -z "$_akp_wiki" ]; then
  home=tickets reason=no-wiki
  nav="$_akp_t_nav" know="$_akp_t_know"
elif [ -f "$_akp_t_nav" ] && ! _akp_has_entries "$_akp_wiki/app/navigation.md"; then
  home=tickets reason=not-moved
  nav="$_akp_t_nav" know="$_akp_t_know"
  echo "app-knowledge-path: WARNING: WIKI_ROOT is set ($_akp_wiki) but the navigation hints are still in the tickets folder ($_akp_t_nav); using the tickets-folder files. Move nav-hints.md and app-knowledge.md to $_akp_wiki/app/navigation.md and $_akp_wiki/app/knowledge.md." >&2
else
  home=wiki reason=wiki
  nav="$_akp_wiki/app/navigation.md" know="$_akp_wiki/app/knowledge.md"
fi

printf 'APP_NAV_FILE=%q\n' "$nav"
printf 'APP_KNOWLEDGE_FILE=%q\n' "$know"
printf 'APP_KNOWLEDGE_HOME=%q\n' "$home"
printf 'APP_KNOWLEDGE_REASON=%q\n' "$reason"
exit 0
