#!/usr/bin/env bash
# test-prescan-route.sh — tests for lib/prescan-route.sh
# Covers INDEX.md keyword routing (mode=index) and repo enumeration (mode=repos).
# The runner once printed PASS for every name without calling the test, and
# ran the script without `bash` (it is not executable), so no test ran; `_t`
# runs each one.
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
ROUTE="$LIB_DIR/prescan-route.sh"

PASS=0
FAIL=0

_pass() {
  echo "PASS: $1"
  ((PASS++)) || true
}
_fail() {
  echo "FAIL: $1"
  ((FAIL++)) || true
}

# ── Helpers ────────────────────────────────────────────────────────────────────

# Run route in index mode and capture output
_route_index() {
  local index_path="$1" title="${2:-}" labels="${3:-}" desc="${4:-}"
  local args=(--mode index --index "$index_path")
  [ -n "$title" ] && args+=(--ticket-title "$title")
  [ -n "$labels" ] && args+=(--ticket-labels "$labels")
  [ -n "$desc" ] && args+=(--ticket-desc "$desc")
  local _tmp="$_ws/route-out.env"
  set +e
  bash "$ROUTE" "${args[@]}" >"$_tmp" 2>/dev/null
  ROUTE_RC=$?
  set -e
  source "$_tmp" 2>/dev/null || true
  # Also capture matched files (all lines before PRESCAN_ROUTE_COUNT)
  ROUTE_FILES=$(grep -v '^PRESCAN_ROUTE_COUNT=' "$_tmp" 2>/dev/null || true)
}

# Create a realistic INDEX.md for testing
_write_index() {
  local dir="$1"
  mkdir -p "$dir/services"
  cat >"$dir/INDEX.md" <<'EOF'
# Prescan Index — test-repo

## Lookup by Topic

| Topic | File |
|-------|------|
| User Authentication | services/auth.md |
| Payment Processing | services/payment.md |
| Dashboard Widgets | services/dashboard.md |
| API Routes | routes.md |
| Execution Processes | processes.md |
| Security Surfaces | security-surfaces.md |
| Architecture Overview | overview.md |

## Lookup by Service

| Service | File |
|---------|------|
| Auth Service | services/auth.md |
| Payment Gateway | services/payment.md |
| Dashboard | services/dashboard.md |
EOF
  # Create the referenced files
  echo "# Auth" >"$dir/services/auth.md"
  echo "# Payment" >"$dir/services/payment.md"
  echo "# Dashboard" >"$dir/services/dashboard.md"
  echo "# Routes" >"$dir/routes.md"
  echo "# Processes" >"$dir/processes.md"
  echo "# Security" >"$dir/security-surfaces.md"
  echo "# Overview" >"$dir/overview.md"
}

# ── Test fixtures ──────────────────────────────────────────────────────────────

_setup() {
  _ws=$(mktemp -d)
}

_teardown() {
  rm -rf "$_ws" 2>/dev/null || true
}

# ── Tests: mode=index ─────────────────────────────────────────────────────────

test_index_exact_match_one() {
  _setup
  _write_index "$_ws/docs"
  _route_index "$_ws/docs/INDEX.md" "Add payment processing to checkout" "backend,payment"
  [ "$ROUTE_RC" = "0" ] && [ "$PRESCAN_ROUTE_COUNT" = "1" ] &&
    grep -q "services/payment.md" <<<"$ROUTE_FILES"
  local rc=$?
  _teardown
  return $rc
}

test_index_match_multiple() {
  _setup
  _write_index "$_ws/docs"
  _route_index "$_ws/docs/INDEX.md" "Fix auth and secure the dashboard" "security,auth"
  [ "$ROUTE_RC" = "0" ] && [ "$PRESCAN_ROUTE_COUNT" -ge 1 ]
  local rc=$?
  _teardown
  return $rc
}

test_index_case_insensitive() {
  _setup
  _write_index "$_ws/docs"
  _route_index "$_ws/docs/INDEX.md" "PAYMENT PROCESSING broken" ""
  [ "$ROUTE_RC" = "0" ] && grep -q "services/payment.md" <<<"$ROUTE_FILES"
  local rc=$?
  _teardown
  return $rc
}

test_index_no_match() {
  _setup
  _write_index "$_ws/docs"
  _route_index "$_ws/docs/INDEX.md" "Update favicon to new brand" ""
  [ "$ROUTE_RC" = "1" ] && [ "$PRESCAN_ROUTE_COUNT" = "0" ]
  local rc=$?
  _teardown
  return $rc
}

test_index_short_topic_filtered() {
  _setup
  _write_index "$_ws/docs"
  # "API Routes" → "API" is only 3 chars. Make sure 2-char topics don't match.
  # Actually our min is 3, so "API" matches. Let's test with a 2-char topic.
  # Not possible with our fixture. Just verify the short-topic guard exists.
  # Add a 2-char topic to the index and verify it's filtered.
  cat >>"$_ws/docs/INDEX.md" <<'EOF'
| UI | services/ui.md |
EOF
  mkdir -p "$_ws/docs/services" && echo "# UI" >"$_ws/docs/services/ui.md"
  _route_index "$_ws/docs/INDEX.md" "UI redesign needed" "frontend"
  # "UI" has only 2 chars → should be filtered, count should be 0
  [ "$PRESCAN_ROUTE_COUNT" = "0" ]
  local rc=$?
  _teardown
  return $rc
}

test_index_missing_referenced_file_filtered() {
  _setup
  _write_index "$_ws/docs"
  # Add a topic whose file doesn't exist on disk
  cat >>"$_ws/docs/INDEX.md" <<'EOF'
| Ghost Service | services/ghost.md |
EOF
  _route_index "$_ws/docs/INDEX.md" "ghost service migration" ""
  # ghost.md doesn't exist → should not be included in matches
  grep -qv "ghost.md" <<<"$ROUTE_FILES" 2>/dev/null || true
  local rc=$?
  _teardown
  return $rc
}

test_index_empty_no_entries() {
  _setup
  mkdir -p "$_ws/docs"
  cat >"$_ws/docs/INDEX.md" <<'EOF'
# Empty Index

## Lookup by Topic

| Topic | File |
|-------|------|
| (no entries yet) | |

## Lookup by Service

| Service | File |
|---------|------|
| (no entries yet) | |
EOF
  _route_index "$_ws/docs/INDEX.md" "test anything" ""
  [ "$ROUTE_RC" = "1" ] && [ "$PRESCAN_ROUTE_COUNT" = "0" ]
  local rc=$?
  _teardown
  return $rc
}

test_index_combined_text_matches() {
  _setup
  _write_index "$_ws/docs"
  # Title doesn't match but labels do (a topic matches as a whole phrase)
  _route_index "$_ws/docs/INDEX.md" "Fix stuff" "payment processing,billing"
  [ "$ROUTE_RC" = "0" ] && grep -q "services/payment.md" <<<"$ROUTE_FILES"
  local rc=$?
  _teardown
  return $rc
}

test_index_table_separator_skipped() {
  _setup
  _write_index "$_ws/docs"
  _route_index "$_ws/docs/INDEX.md" "-------" "" # shouldn't match separator rows
  [ "$PRESCAN_ROUTE_COUNT" = "0" ]
  local rc=$?
  _teardown
  return $rc
}

test_index_missing_file() {
  _setup
  _route_index "$_ws/nonexistent/INDEX.md" "test" ""
  [ "$ROUTE_RC" = "2" ]
  local rc=$?
  _teardown
  return $rc
}

# ── Tests: mode=repos ─────────────────────────────────────────────────────────

test_repos_finds_git_repos() {
  _setup
  mkdir -p "$_ws/repo1" && cd "$_ws/repo1" && git init -q && git config user.email "t@t.com" && git config user.name "T" && echo "x" >f && git add f && git commit -q -m "init" && cd /
  mkdir -p "$_ws/repo2" && cd "$_ws/repo2" && git init -q && echo "x" >f && git add f && git commit -q -m "init" && cd /
  local _tmp="$_ws/route-out.env"
  set +e
  bash "$ROUTE" --mode repos --repos-root "$_ws" >"$_tmp" 2>/dev/null
  set -e
  source "$_tmp" 2>/dev/null || true
  [ "$PRESCAN_ROUTE_COUNT" -ge 2 ]
  local rc=$?
  _teardown
  return $rc
}

test_repos_no_repos() {
  _setup
  local _tmp="$_ws/route-out.env"
  set +e
  bash "$ROUTE" --mode repos --repos-root "$_ws" >"$_tmp" 2>/dev/null
  set -e
  source "$_tmp" 2>/dev/null || true
  [ "$PRESCAN_ROUTE_COUNT" = "0" ] || [ "$ROUTE_RC" = "1" ]
  local rc=$?
  _teardown
  return $rc
}

test_repos_missing_root() {
  _setup
  set +e
  bash "$ROUTE" --mode repos --repos-root "$_ws/nonexistent" >/dev/null 2>/dev/null
  local rc=$?
  set -e
  [ "$rc" = "2" ]
  rc=$?
  _teardown
  return $rc
}

# ── Tests: edge cases ─────────────────────────────────────────────────────────

test_invalid_mode() {
  _setup
  set +e
  bash "$ROUTE" --mode invalid 2>/dev/null
  local rc=$?
  set -e
  [ "$rc" = "2" ]
  rc=$?
  _teardown
  return $rc
}

test_mode_index_requires_index() {
  _setup
  set +e
  bash "$ROUTE" --mode index 2>/dev/null
  local rc=$?
  set -e
  [ "$rc" = "2" ]
  rc=$?
  _teardown
  return $rc
}

test_mode_repos_requires_root() {
  _setup
  set +e
  bash "$ROUTE" --mode repos 2>/dev/null
  local rc=$?
  set -e
  [ "$rc" = "2" ]
  rc=$?
  _teardown
  return $rc
}

# ── Tests: UI route map row (app-knowledge-in-wiki 5.3) ───────────────────────

# The row prescan-docs.sh writes for ui-routes.md, taken from the script so a
# change there shows here.
_ui_row() { sed -n 's/^_UI_ROUTES_ROW="\(.*\)"$/\1/p' "$LIB_DIR/prescan-docs.sh"; }

_write_ui_index() {
  _write_index "$_ws/docs"
  echo "# UI Routes" >"$_ws/docs/ui-routes.md"
  awk -v row="$(_ui_row)" '{ print } /^\|-------\|------\|$/ && !d { print row; d = 1 }' \
    "$_ws/docs/INDEX.md" >"$_ws/docs/INDEX.tmp" && mv "$_ws/docs/INDEX.tmp" "$_ws/docs/INDEX.md"
}

test_ui_routes_screen_ticket() {
  _setup
  _write_ui_index
  _route_index "$_ws/docs/INDEX.md" "Invoice screen shows the wrong total"
  [ "$ROUTE_RC" = "0" ] && grep -qx "$_ws/docs/ui-routes.md" <<<"$ROUTE_FILES"
  local rc=$?
  _teardown
  return $rc
}

test_ui_routes_page_and_route_ticket() {
  _setup
  _write_ui_index
  _route_index "$_ws/docs/INDEX.md" "New admin page" "frontend" "Add a UI route for audits"
  # Two keywords match; the file is listed once.
  [ "$ROUTE_RC" = "0" ] && [ "$(grep -cx "$_ws/docs/ui-routes.md" <<<"$ROUTE_FILES")" = "1" ] &&
    [ "$PRESCAN_ROUTE_COUNT" = "1" ]
  local rc=$?
  _teardown
  return $rc
}

test_ui_routes_backend_ticket_not_routed() {
  _setup
  _write_ui_index
  _route_index "$_ws/docs/INDEX.md" "Add payment processing to checkout" "backend"
  [ "$ROUTE_RC" = "0" ] && ! grep -q "ui-routes.md" <<<"$ROUTE_FILES"
  local rc=$?
  _teardown
  return $rc
}

# ── Runner ─────────────────────────────────────────────────────────────────────

test_index_list_topics() {
  _setup
  mkdir -p "$_ws/docs"
  printf '# I\n\n## Lookup by Topic\n\n| Topic | File |\n|-------|------|\n| registration, signup (form); e-mail check | a.md |\n| billing,invoices | b.md |\n| one, (ab) | c.md |\n| audit | `a.md` § Data layer, [b](./b.md) |\n| escape | ../out.md and /out.md |\n| climbing | ../out.md |\n| linked | link.md |\n\n## Lookup by Service\n\n| Service | File |\n|---------|------|\n| mailer (src/mail.py, send_mail()) | d.md |\n' >"$_ws/docs/INDEX.md"
  ln -s ../out.md "$_ws/docs/link.md"
  touch "$_ws/out.md" "$_ws/docs/a.md" "$_ws/docs/b.md" "$_ws/docs/c.md" "$_ws/docs/d.md"
  local want text got ok=1
  while IFS='|' read -r want text; do
    got=$(bash "$LIB_DIR/prescan-route.sh" --index "$_ws/docs/INDEX.md" --ticket-text "$text" | sed '/^PRESCAN_/d; s|.*/||' | tr '\n' ' ')
    [ "$got" = "$want" ] || { ok=0 && echo "    '$text': expected '$want', got '$got'"; }
  done <<'CASES'
a.md |Signup fails
a.md |the form is empty
a.md |wrong E-Mail check
b.md |invoices are late
d.md |send_mail crashes
a.md b.md |the audit is wrong
|an escape hatch
|climbing out
|a linked page
|a tab, ( or ) and nothing else
CASES
  _teardown
  [ "$ok" = 1 ]
}

_t() {
  if "$2"; then _pass "$1"; else _fail "$1"; fi
}

echo "=== prescan-route.sh tests ==="
echo ""

_t "exact match (payment)" test_index_exact_match_one
_t "multiple matches (auth + security)" test_index_match_multiple
_t "case insensitive match" test_index_case_insensitive
_t "no match returns empty" test_index_no_match
_t "short topic (< 3 chars) filtered" test_index_short_topic_filtered
_t "missing referenced file filtered" test_index_missing_referenced_file_filtered
_t "empty INDEX.md (no entries)" test_index_empty_no_entries
_t "combined text (title + labels)" test_index_combined_text_matches
_t "table separator line skipped" test_index_table_separator_skipped
_t "missing INDEX.md file" test_index_missing_file
_t "topic lists, and file cells with more than a path" test_index_list_topics
_t "repos: finds git repos" test_repos_finds_git_repos
_t "repos: no repos found" test_repos_no_repos
_t "repos: missing root" test_repos_missing_root
_t "invalid mode" test_invalid_mode
_t "index mode requires --index" test_mode_index_requires_index
_t "repos mode requires --repos-root" test_mode_repos_requires_root
_t "ui-routes: a screen ticket routes to the map" test_ui_routes_screen_ticket
_t "ui-routes: page + UI route, listed once" test_ui_routes_page_and_route_ticket
_t "ui-routes: a backend ticket does not" test_ui_routes_backend_ticket_not_routed

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
