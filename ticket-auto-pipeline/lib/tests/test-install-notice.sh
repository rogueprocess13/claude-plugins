#!/usr/bin/env bash
# test-install-notice.sh — install.sh prints the planner and fleet migration
# notice only on a host that has one of those plugins (plugin-repo-split 2.8).
# Each case runs a copy of install.sh in a scratch home, so no sibling plugin
# folder of this checkout is seen unless the case makes one.
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "$TEST_DIR/../.." && pwd)"
PASS=0
FAIL=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

_ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
_ko() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}

# _world <name> — a scratch home and a copy of the plugin's install.sh in
# <name>/plugins/ticket-auto-pipeline/. Sets H and P.
_world() {
  H="$T/$1/home"
  P="$T/$1/plugins/ticket-auto-pipeline"
  mkdir -p "$H/.claude/plugins" "$P" "$T/$1/cwd"
  cp "$PLUGIN_DIR/install.sh" "$P/install.sh"
}
# _install <name> — run the copy; prints its output.
_install() {
  (cd "$T/$1/cwd" && HOME="$H" bash "$P/install.sh" </dev/null 2>&1) || true
}
NOTICE='manifest-backfill.sh'

_world alone
out=$(_install alone)
grep -q 'permission rule' <<<"$out" && ! grep -q "$NOTICE" <<<"$out" && ! grep -qi 'planner\|fleet' <<<"$out" &&
  _ok "this plugin alone: no migration notice, no other plugin named" || _ko "this plugin alone: $out"

_world alone-record
printf '{"version":2,"plugins":{"ticket-auto-pipeline@some-marketplace":[{"scope":"user","installPath":"/x","version":"1.0.0"}]}}\n' \
  >"$H/.claude/plugins/installed_plugins.json"
out=$(_install alone-record)
! grep -q "$NOTICE" <<<"$out" &&
  _ok "an install record with this plugin only: no notice" || _ko "record with this plugin only: $out"

for other in ticket-planner fleet-controller; do
  _world "rec-$other"
  printf '{"version":2,"plugins":{"%s@some-marketplace":[{"scope":"user","installPath":"/x","version":"1.0.0"}]}}\n' "$other" \
    >"$H/.claude/plugins/installed_plugins.json"
  out=$(_install "rec-$other")
  grep -q "$NOTICE" <<<"$out" && grep -q 'approve.sh <ID>' <<<"$out" &&
    _ok "$other in the install record: the notice is printed" || _ko "$other in the install record: $out"

  _world "dir-$other"
  mkdir -p "$P/../$other/.claude-plugin"
  echo '{}' >"$P/../$other/.claude-plugin/plugin.json"
  out=$(_install "dir-$other")
  grep -q "$NOTICE" <<<"$out" &&
    _ok "$other beside this plugin in a checkout: the notice is printed" || _ko "$other in a checkout: $out"
done

echo ""
echo "install-notice: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
