#!/usr/bin/env bash
# test-script-root-set.sh — with FLEET_SCRIPT_ROOT set, every changed lookup
# takes the root's copy, and with that copy gone it fails with a message that
# names the file and the setting. It never reads the home folder or the
# installed plugin: every layout here holds marker copies in both, and a
# lookup that took one would say "home" or "install".
#
# Layouts and drivers: script-root-fixture.sh. The root is the synced layout
# (lib/, ticket-flow/, ticket-detect-resume/) plus lib/board-drivers/.
# The unset side is test-script-root-unset.sh's frozen fixture.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script-root-fixture.sh
source "$TESTS_DIR/script-root-fixture.sh"

command -v jq >/dev/null 2>&1 || {
  echo "SKIP: jq not found (the install record is read with it)"
  exit 0
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/srf-set.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAIL=0

_ok() {
  PASS=$((PASS + 1))
}
_bad() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}

# _expect <what> <got> <want>
_expect() {
  if [ "$2" = "$3" ]; then _ok; else _bad "$1: got '$2', want '$3'"; fi
}

# _message_ok <what> <site> — the last lookup's stderr names the setting and
# the missing file.
_message_ok() {
  local name
  name=$(basename "$(srf_site_rel "$2" synced)")
  if grep -q 'FLEET_SCRIPT_ROOT' "$SRF_ERR" && grep -q -- "$name" "$SRF_ERR"; then
    _ok
  else
    _bad "$1: the message does not name FLEET_SCRIPT_ROOT and $name: $(head -c 300 "$SRF_ERR")"
  fi
}

srf_drivers "$WORK/drivers" || {
  echo "FAIL: could not build the drivers"
  exit 1
}

_is_workflow_site() {
  case "$1" in *-workflow) return 0 ;; esac
  return 1
}

for layout in checkout installed-home installed-cache stale-home-run-install; do
  srf_build "$layout" "$WORK/$layout"
  srf_add_root "$WORK/$layout"
  own_lib="$SRF_LIB"
  own_flow="$SRF_FLOWDIR"
  case "$layout" in checkout) own=checkout ;; installed-home) own=home ;; *) own=install ;; esac

  # 1. Run from the root (what fleetd does): the root's copy, then nothing.
  SRF_LIB="$SRF_ROOT/lib"
  SRF_FLOWDIR="$SRF_ROOT/ticket-flow"
  for site in $(srf_site_names); do
    want="root>none"
    [ "$site" = linear-labels-workflow ] && want="root>root!absent"
    got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT" CLAUDE_SKILLS_LIB="$SRF_ROOT/lib")
    _expect "$layout, run from the root, $site" "$got" "$want"
    _message_ok "$layout, run from the root, $site" "$site"
    # A trailing slash on the setting changes nothing.
    got=$(srf_pick "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT/" CLAUDE_SKILLS_LIB="$SRF_ROOT/lib")
    _expect "$layout, trailing slash, $site" "$got" "root"
  done

  # 2. Run from the layout's own folder with the setting in the environment:
  #    a script lookup still takes the root's copy; a workflow.json lookup
  #    takes the copy beside the running script's own lib. Never the home
  #    copy or the installed plugin (unless that is the folder it runs from).
  SRF_LIB="$own_lib"
  SRF_FLOWDIR="$own_flow"
  for site in $(srf_site_names); do
    if _is_workflow_site "$site"; then
      want="$own>none"
      [ "$site" = linear-labels-workflow ] && want="$own>$own!absent"
    else
      want="root>none"
    fi
    got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT")
    _expect "$layout, run from $own, $site" "$got" "$want"
    _message_ok "$layout, run from $own, $site" "$site"
  done

  # 3. Unset, run from the root folder: a folder in the synced layout that is
  #    not the home folder now reads the workflow.json beside its lib first
  #    (the one named default-path difference), then the home copy.
  SRF_LIB="$SRF_ROOT/lib"
  SRF_FLOWDIR="$SRF_ROOT/ticket-flow"
  got=$(srf_pick events-workflow "$WORK/drivers")
  _expect "$layout, unset, a synced-layout folder reads its own workflow.json" "$got" "root"
  got=$(srf_chain events-workflow "$WORK/drivers")
  case "$got" in
  "root>home>"*) _ok ;;
  *) _bad "$layout, unset, own copy then home: got '$got'" ;;
  esac
  rm -rf "${WORK:?}/$layout"
done

# flow-run.sh: the exit code and the record of a root with no flow.sh.
srf_build installed-home "$WORK/fr"
srf_add_root "$WORK/fr"
SRF_LIB="$SRF_ROOT/lib"
rm "$SRF_ROOT/ticket-flow/flow.sh"
got=$(srf_pick flow-run-flow "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT")
_expect "flow-run.sh, no flow.sh in the root: nothing runs" "$got" "none"
_expect "flow-run.sh, no flow.sh in the root: exit code" "$(cat "$SRF_CWD/rc.txt")" "127"
# The explicit override (a caller's own path) is still the first choice.
got=$(srf_pick flow-run-flow "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT" \
  FLOW_RUN_FLOW_SH="$SRF_HOME/.claude/skills/ticket-flow/flow.sh")
_expect "flow-run.sh, FLOW_RUN_FLOW_SH is still honoured" "$got" "home"

# pipeline-finalize.sh keeps the caller's exit code with nothing in the root.
rm "$SRF_ROOT/lib/pipeline-postmortem.sh" "$SRF_ROOT/ticket-flow/outbox-drain.sh"
: >"$SRF_CWD/TST-2-pipeline.log"
rc=0
(cd "$SRF_CWD" && env -i PATH="$PATH" HOME="$SRF_HOME" TICKET_LIB_SYNC_CHECK=off \
  SRF_PICK="$SRF_CWD/pick2.txt" FLEET_SCRIPT_ROOT="$SRF_ROOT" \
  bash "$SRF_ROOT/lib/pipeline-finalize.sh" TST-2 7 "$SRF_CWD/TST-2-pipeline.log") >/dev/null 2>"$SRF_CWD/err2.txt" || rc=$?
_expect "pipeline-finalize.sh, empty root: the exit code is the caller's" "$rc" "7"
if [ -s "$SRF_CWD/pick2.txt" ]; then _bad "pipeline-finalize.sh ran a copy outside the root: $(cat "$SRF_CWD/pick2.txt")"; else _ok; fi
if [ "$(grep -c 'FLEET_SCRIPT_ROOT' "$SRF_CWD/err2.txt")" -ge 2 ]; then _ok; else _bad "pipeline-finalize.sh: two warnings expected"; fi

# outbox-drain.sh itself (not a slice): a root without lib/board-drivers/ is
# refused; it does not fall to the installed plugin, which is complete.
srf_build installed-home "$WORK/od"
srf_add_root "$WORK/od"
cp "$SRF_PLUGIN_DIR/skills/ticket-flow/outbox-drain.sh" "$SRF_ROOT/ticket-flow/outbox-drain.sh"
rm -rf "$SRF_ROOT/lib/board-drivers"
rc=0
(cd "$SRF_CWD" && env -i PATH="$PATH" HOME="$SRF_HOME" FLEET_SCRIPT_ROOT="$SRF_ROOT" \
  FLEET_PIPELINE_LOG_DIR="$SRF_CWD" bash "$SRF_ROOT/ticket-flow/outbox-drain.sh" TST-3) >/dev/null 2>"$SRF_CWD/err3.txt" || rc=$?
_expect "outbox-drain.sh, root without board-drivers: refused" "$rc" "1"
if grep -q 'FLEET_SCRIPT_ROOT' "$SRF_CWD/err3.txt" && grep -q 'board-drivers' "$SRF_CWD/err3.txt"; then
  _ok
else
  _bad "outbox-drain.sh: the message names neither the setting nor board-drivers: $(head -c 300 "$SRF_CWD/err3.txt")"
fi
if [ "$(wc -l <"$SRF_CWD/err3.txt")" -eq 1 ]; then _ok; else _bad "outbox-drain.sh: one message line expected"; fi

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
