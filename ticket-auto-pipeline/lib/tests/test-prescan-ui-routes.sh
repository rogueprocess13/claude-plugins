#!/usr/bin/env bash
# test-prescan-ui-routes.sh — lib/prescan-ui-routes.sh (the UI route map) and
# its prescan-docs.sh wiring (app-knowledge-in-wiki tasks 5.1, 5.2, 5.3).
#
# Fixture: fixtures/ui-routes/angular has two Angular apps. app/ is the
# standalone style (lazy loadChildren mounts across files, children nesting,
# data.authorities, loadComponent, redirectTo, a routing module, a
# commented-out route, a *.spec.ts and a node_modules route file that must not
# be read). jh/ is the JHipster module style: forRoot/forChild lists in
# *.module.ts files, route consts imported by name (`[auditsRoute]`,
# `forChild(ledgerRoute)`, `...errorRoute`, `children: ACCOUNT_ROUTES`), an
# Authority enum, a named outlet, an eagerly imported module and a dead one.
# angular.expected.md is the map it must give, byte for byte.
#
# Usage: bash test-prescan-ui-routes.sh
set -eo pipefail

T_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LIB_DIR="$(cd "$T_DIR/.." && pwd -P)"
UR="$LIB_DIR/prescan-ui-routes.sh"
FX="$T_DIR/fixtures/ui-routes"

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_same() {
  if [ "$2" = "$3" ]; then _ok "$1"; else
    _ko "$1"
    diff <(echo "$2") <(echo "$3") | sed 's/^/    /' || true
  fi
}

WS=$(mktemp -d)
WS=$(cd "$WS" && pwd -P)
trap 'rm -rf "$WS"' EXIT

echo "=== Angular map ==="
out=$(bash "$UR" --repo "$FX/angular")
_same "map equals angular.expected.md" "$(cat "$FX/angular.expected.md")" "$out"
_same "second run gives the same map" "$out" "$(bash "$UR" --repo "$FX/angular")"

# The same code in another place gives the same rows (title is the basename).
mkdir -p "$WS/elsewhere"
cp -R "$FX/angular" "$WS/elsewhere/angular"
_same "same code elsewhere, same map" "$out" "$(bash "$UR" --repo "$WS/elsewhere/angular")"

grep -q 'commented-out\|block-commented\|spec-only\|vendored' <<<"$out" &&
  _ko "comments, *.spec.ts and node_modules are not read" || _ok "comments, *.spec.ts and node_modules are not read"
grep -qx '| /admin/user-management/:login/edit | UserManagementUpdateComponent | ROLE_ADMIN, ROLE_USER_EDITOR | src/main/webapp/app/admin/user-management/user-management.route.ts |' <<<"$out" &&
  _ok "lazy mount two files deep, own authorities" || _ko "lazy mount"
grep -qx '| /admin/user-management/:login/view | UserManagementDetailComponent | ROLE_ADMIN | src/main/webapp/app/admin/user-management/user-management.route.ts |' <<<"$out" &&
  _ok "authorities inherited from the mounting route, enum resolved" || _ko "inherited authorities"
grep -qx '| /invoice/:id/summary | InvoiceSummaryComponent | ROLE_ACCOUNTANT, ROLE_AUDITOR | src/main/webapp/app/entities/invoice/invoice.routes.ts |' <<<"$out" &&
  _ok "children nesting, data after children" || _ko "children nesting"
grep -qx '| /admin/legacy/audits | AuditsComponent | ROLE_AUDITOR | src/main/webapp/app/admin/legacy/legacy-routing.module.ts |' <<<"$out" &&
  _ok "a .module import mounts its -routing.module" || _ko "module mount"
grep -qx '| /login | LoginComponent | - | src/main/webapp/app/app.routes.ts |' <<<"$out" &&
  _ok "loadComponent symbol" || _ko "loadComponent"
grep -qx '| /old-home | redirect to / | - | src/main/webapp/app/app.routes.ts |' <<<"$out" &&
  _ok "redirectTo" || _ko "redirectTo"
grep -q '| lazy: ' <<<"$out" && _ko "a resolved mount is not a row of its own" || _ok "a resolved mount is not a row of its own"

echo "=== JHipster module style ==="
grep -qx '| /reports/audits | AuditsComponent | ROLE_USER | src/main/webapp/jh/reports/audits/audits.route.ts |' <<<"$out" &&
  _ok "module -> [routeConst] mounted, parent authority inherited" || _ko "audits"
grep -qx '| /reports/ledger | LedgerComponent | ROLE_ADMIN | src/main/webapp/jh/reports/ledger/ledger.route.ts |' <<<"$out" &&
  grep -qx '| /reports/ledger/:id/edit | LedgerUpdateComponent | ROLE_USER | src/main/webapp/jh/reports/ledger/ledger.route.ts |' <<<"$out" &&
  _ok "forChild(routesConst), own enum authority" || _ko "ledger"
grep -qx '| /account/settings | SettingsComponent | ROLE_USER | src/main/webapp/jh/account/settings/settings.route.ts |' <<<"$out" &&
  _ok "children: CONST of imported consts, componentless parent not a row" || _ko "account"
grep -qx '| / | NavbarComponent (outlet: navbar) | - | src/main/webapp/jh/layouts/navbar.route.ts |' <<<"$out" &&
  grep -qx '| /error | ErrorComponent | - | src/main/webapp/jh/layouts/error.route.ts |' <<<"$out" &&
  _ok "...spread of an imported const, outlet, explicit [] authorities" || _ko "layout routes"
grep -qx '| /eager-page | EagerComponent | - | src/main/webapp/jh/eager/eager.module.ts |' <<<"$out" &&
  _ok "an eagerly imported module is a root" || _ko "eager module"
grep -q 'old-page\|OldComponent' <<<"$out" && _ko "a module nothing imports or loads is not listed" ||
  _ok "a module nothing imports or loads is not listed (commented import ignored)"
grep -q '^| /:\|^| /new \|^| /settings ' <<<"$out" && _ko "no route lost its prefix" || _ok "no route lost its prefix"

echo "=== --out ==="
o="$WS/docs/ui-routes.md"
st=$(bash "$UR" --repo "$FX/angular" --out "$o")
_same "--out status" "UI_ROUTES_STATUS=written
UI_ROUTES_FRAMEWORK=angular
UI_ROUTES_COUNT=23
UI_ROUTES_FILES=21" "$st"
_same "--out file equals stdout map" "$out" "$(cat "$o")"

st=$(bash "$UR" --repo "$FX/none" --out "$o")
_same "no route files: none" "UI_ROUTES_STATUS=none
UI_ROUTES_FRAMEWORK=none
UI_ROUTES_COUNT=0
UI_ROUTES_FILES=0" "$st"
[ ! -e "$o" ] && _ok "no route files: an earlier map is removed" || _ko "stale map kept"
_same "no route files, stdout: nothing" "" "$(bash "$UR" --repo "$FX/none")"

st=$(bash "$UR" --repo "$FX/react" --out "$o")
grep -qx 'UI_ROUTES_STATUS=unsupported' <<<"$st" && grep -qx 'UI_ROUTES_FRAMEWORK=react-router' <<<"$st" && [ ! -e "$o" ] &&
  _ok "React Router: unsupported, no file" || _ko "react: $st"
mkdir -p "$WS/vue" "$WS/next/web"
printf '{ "dependencies": { "vue": "3.4.0", "vue-router": "4.2.0" } }\n' >"$WS/vue/package.json"
printf 'module.exports = {}\n' >"$WS/next/web/next.config.js"
grep -qx 'UI_ROUTES_FRAMEWORK=vue-router' <<<"$(bash "$UR" --repo "$WS/vue" --out "$o")" &&
  _ok "Vue router detected" || _ko "vue"
grep -qx 'UI_ROUTES_FRAMEWORK=next' <<<"$(bash "$UR" --repo "$WS/next" --out "$o")" &&
  _ok "Next.js detected" || _ko "next"

rc=0
bash "$UR" >/dev/null 2>&1 || rc=$?
_same "no --repo: exit 2" 2 "$rc"
rc=0
bash "$UR" --repo "$WS/missing" >/dev/null 2>&1 || rc=$?
_same "missing repo: exit 2" 2 "$rc"

echo "=== prescan-docs.sh wiring ==="
if command -v jq >/dev/null 2>&1; then
  R="$WS/repos"
  D="$R/.ticket-auto/app/docs"
  mkdir -p "$R"
  pd=$(bash "$LIB_DIR/prescan-docs.sh" --repos-root "$R" --repo-slug app --repo-path "$FX/angular")
  grep -qx 'PRESCAN_DOCS_UI_ROUTES=written' <<<"$pd" && _same "prescan-docs writes ui-routes.md" "$out" "$(cat "$D/ui-routes.md")" ||
    _ko "prescan-docs: $pd"
  _same "INDEX.md has one ui-routes row" 1 "$(grep -c '| ui-routes.md |$' "$D/INDEX.md")"
  # --ui-routes-only on an agent-written INDEX.md: row added once, rest kept.
  printf '# Agent index\n\n## Lookup by Topic\n\n| Topic | File |\n|-------|------|\n| Overview | overview.md |\n\n## Lookup by Service\n\n| Service | File |\n|---------|------|\n' >"$D/INDEX.md"
  bash "$LIB_DIR/prescan-docs.sh" --repos-root "$R" --repo-slug app --repo-path "$FX/angular" --ui-routes-only >/dev/null
  bash "$LIB_DIR/prescan-docs.sh" --repos-root "$R" --repo-slug app --repo-path "$FX/angular" --ui-routes-only >/dev/null
  _same "--ui-routes-only: row added once, rest kept" "# Agent index

## Lookup by Topic

| Topic | File |
|-------|------|
| UI route / screen / page | ui-routes.md |
| Overview | overview.md |

## Lookup by Service

| Service | File |
|---------|------|" "$(cat "$D/INDEX.md")"
  pd=$(bash "$LIB_DIR/prescan-docs.sh" --repos-root "$R" --repo-slug app --repo-path "$FX/react" --ui-routes-only)
  grep -q '^PRESCAN_DOCS_NOTE=.*react-router' <<<"$pd" && [ ! -e "$D/ui-routes.md" ] &&
    ! grep -q 'ui-routes.md' "$D/INDEX.md" && _ok "unknown framework: note, map and row removed" || _ko "react wiring: $pd"
  pd=$(bash "$LIB_DIR/prescan-docs.sh" --repos-root "$R" --repo-slug app --repo-path "$FX/none" --ui-routes-only)
  grep -q '^PRESCAN_DOCS_NOTE=' <<<"$pd" && _ko "no route files must be silent" || _ok "no route files: silent"
  rc=0
  bash "$LIB_DIR/prescan-docs.sh" --repos-root "$R" --repo-slug app --ui-routes-only >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] && _ok "--ui-routes-only needs --repo-path" || _ko "--ui-routes-only without --repo-path"
else
  echo "  SKIP: jq not installed"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
