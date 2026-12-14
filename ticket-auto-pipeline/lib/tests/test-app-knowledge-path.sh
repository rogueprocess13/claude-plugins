#!/usr/bin/env bash
# test-app-knowledge-path.sh — unit tests for lib/app-knowledge-path.sh
# (app-knowledge-in-wiki, tasks 1.1 and 1.2): wiki, no wiki, and a wiki
# whose files were not moved yet.
# Usage: bash test-app-knowledge-path.sh
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
AKP="$LIB_DIR/app-knowledge-path.sh"
BOOTSTRAP="$LIB_DIR/wiki-bootstrap.sh"

unset WIKI_ROOT TICKETS_ROOT

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_check() { # <name> <cmd...>
  local name="$1"
  shift
  if "$@"; then _ok "$name"; else _ko "$name"; fi
}

WS=$(mktemp -d)
WS=$(cd "$WS" && pwd -P)
trap 'rm -rf "$WS"' EXIT

# _akp [args...]: runs the script from $RUN_DIR (default $WS), evals its
# stdout (the output is eval-safe by contract), keeps stderr in ERR.
_akp() {
  local out
  RC=0
  out=$(cd "${RUN_DIR:-$WS}" && bash "$AKP" "$@" 2>"$WS/stderr") || RC=$?
  ERR=$(cat "$WS/stderr")
  APP_NAV_FILE="" APP_KNOWLEDGE_FILE="" APP_KNOWLEDGE_HOME="" APP_KNOWLEDGE_REASON=""
  eval "$out"
}

T="$WS/tickets root" # a space: the output must stay eval-safe
W="$WS/wiki"
mkdir -p "$T"

echo "=== no wiki ==="
_akp --tickets-root "$T"
_check "no wiki: tickets home" [ "$APP_KNOWLEDGE_HOME" = tickets ]
_check "no wiki: reason" [ "$APP_KNOWLEDGE_REASON" = no-wiki ]
_check "no wiki: tickets paths" [ "$APP_NAV_FILE" = "$T/nav-hints.md" ] && [ "$APP_KNOWLEDGE_FILE" = "$T/app-knowledge.md" ]
_check "no wiki: no warning" [ -z "$ERR" ]
_check "no wiki: exit 0" [ "$RC" = 0 ]
TICKETS_ROOT="$T" _akp
_check "no wiki: TICKETS_ROOT from the environment" [ "$APP_NAV_FILE" = "$T/nav-hints.md" ]
RUN_DIR="$T" _akp
_check "no wiki: the current folder is the tickets root" [ "$APP_KNOWLEDGE_FILE" = "$T/app-knowledge.md" ]
# No live run covers this case: WIKI_ROOT unset in the environment AND a
# tickets-root CLAUDE.md that declares other fields but not WIKI_ROOT.
printf '# Project\n\n`REPOS_ROOT` = `/srv/repos`\n`LOCAL_URL` = `http://localhost:8080`\nThe wiki is not used here.\n' >"$T/CLAUDE.md"
printf '# Navigation Hints\n\n## Orders\n- **Path:** /orders\n' >"$T/nav-hints.md"
(unset WIKI_ROOT && _akp --tickets-root "$T" && {
  [ "$APP_KNOWLEDGE_HOME" = tickets ] && [ "$APP_KNOWLEDGE_REASON" = no-wiki ] &&
    [ "$APP_NAV_FILE" = "$T/nav-hints.md" ] && [ "$APP_KNOWLEDGE_FILE" = "$T/app-knowledge.md" ] &&
    [ -z "$ERR" ] && [ "$RC" = 0 ]
}) && _ok "no wiki (env unset, CLAUDE.md without WIKI_ROOT): tickets home, exact tickets paths, no warning" ||
  _ko "no wiki (env unset, CLAUDE.md without WIKI_ROOT)"
(unset WIKI_ROOT && RUN_DIR="$T" _akp && {
  [ "$APP_KNOWLEDGE_HOME" = tickets ] && [ "$APP_NAV_FILE" = "$T/nav-hints.md" ] &&
    [ "$APP_KNOWLEDGE_FILE" = "$T/app-knowledge.md" ] && [ -z "$ERR" ]
}) && _ok "no wiki (same, from the tickets root with no flags): tickets home, no warning" ||
  _ko "no wiki (same, from the tickets root with no flags)"
rm -f "$T/CLAUDE.md" "$T/nav-hints.md"

echo "=== wiki ==="
bash "$BOOTSTRAP" --wiki-root "$W" >/dev/null
_akp --tickets-root "$T" --wiki-root "$W"
_check "wiki: wiki home" [ "$APP_KNOWLEDGE_HOME" = wiki ] && [ "$APP_KNOWLEDGE_REASON" = wiki ]
_check "wiki: wiki paths" [ "$APP_NAV_FILE" = "$W/app/navigation.md" ] && [ "$APP_KNOWLEDGE_FILE" = "$W/app/knowledge.md" ]
_check "wiki: no warning" [ -z "$ERR" ]
WIKI_ROOT="$W" _akp --tickets-root "$T"
_check "wiki: WIKI_ROOT from the environment" [ "$APP_NAV_FILE" = "$W/app/navigation.md" ]
printf '# Project\n\n`WIKI_ROOT` = `%s`\n' "$W" >"$T/CLAUDE.md"
_akp --tickets-root "$T"
_check "wiki: WIKI_ROOT from the tickets root's CLAUDE.md" [ "$APP_KNOWLEDGE_HOME" = wiki ] && [ "$APP_NAV_FILE" = "$W/app/navigation.md" ]
WIKI_ROOT="$WS/other" _akp --tickets-root "$T"
_check "wiki: the environment wins over CLAUDE.md" [ "$APP_NAV_FILE" = "$WS/other/app/navigation.md" ]
rm -f "$T/CLAUDE.md"
mkdir -p "$T/w2"
_akp --tickets-root "$T" --wiki-root w2/
_check "wiki: a relative WIKI_ROOT is taken from the tickets root" [ "$APP_NAV_FILE" = "$T/w2/app/navigation.md" ]
_akp --tickets-root "$WS/no-wiki-files" --wiki-root "$WS/empty-wiki"
_check "wiki: a wiki without the files and no tickets file is still the wiki" [ "$APP_KNOWLEDGE_HOME" = wiki ] && [ "$APP_NAV_FILE" = "$WS/empty-wiki/app/navigation.md" ]

echo "=== wiki, files not moved ==="
printf '# Navigation Hints\n\n## Orders\n- **Path:** /orders\n' >"$T/nav-hints.md"
# The wiki file holds only bootstrap's scaffold: not moved.
_akp --tickets-root "$T" --wiki-root "$W"
_check "not moved (scaffold only): tickets home" [ "$APP_KNOWLEDGE_HOME" = tickets ] && [ "$APP_KNOWLEDGE_REASON" = not-moved ]
_check "not moved: tickets paths" [ "$APP_NAV_FILE" = "$T/nav-hints.md" ] && [ "$APP_KNOWLEDGE_FILE" = "$T/app-knowledge.md" ]
_check "not moved: a warning on stderr" grep -q 'WARNING: .*not.*moved\|still in the tickets folder' <<<"$ERR"
_check "not moved: exit 0" [ "$RC" = 0 ]
rm -f "$W/app/navigation.md"
_akp --tickets-root "$T" --wiki-root "$W"
_check "not moved (wiki file missing): tickets home" [ "$APP_KNOWLEDGE_HOME" = tickets ] && [ -n "$ERR" ]
printf '# Navigation Hints\n\n## Errata\n\n' >"$W/app/navigation.md"
_akp --tickets-root "$T" --wiki-root "$W"
_check "not moved (empty Errata only): tickets home" [ "$APP_KNOWLEDGE_HOME" = tickets ]
printf '# Navigation Hints\n\n## Orders\n- **Path:** /orders\n' >"$W/app/navigation.md"
_akp --tickets-root "$T" --wiki-root "$W"
_check "moved (wiki has a hint, tickets copy still there): wiki home, no warning" [ "$APP_KNOWLEDGE_HOME" = wiki ] && [ -z "$ERR" ]
printf '# Navigation Hints\n\n## Errata\n\n### T-1\n**Gap:** new hint\n' >"$W/app/navigation.md"
_akp --tickets-root "$T" --wiki-root "$W"
_check "moved (wiki has an erratum entry): wiki home" [ "$APP_KNOWLEDGE_HOME" = wiki ]

echo "=== arguments ==="
_akp --bogus --tickets-root "$T"
_check "unknown argument: exit 0, ignored" [ "$RC" = 0 ] && [ "$APP_NAV_FILE" = "$T/nav-hints.md" ] && grep -q 'unknown argument' <<<"$ERR"
_akp --tickets-root
_check "a flag with no value: exit 0" [ "$RC" = 0 ] && [ -n "$APP_NAV_FILE" ]

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
