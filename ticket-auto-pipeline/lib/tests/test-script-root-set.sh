#!/usr/bin/env bash
# test-script-root-set.sh — FLEET_SCRIPT_ROOT set.
#
# 1. A script run FROM the root (its own folder is <root>/lib, by physical
#    path) takes the root's copy at every changed lookup, and with that copy
#    gone it fails with a message that names the file and the setting. It
#    never reads the home folder or the installed plugin: every layout holds
#    marker copies in both, and a lookup that took one would say "home" or
#    "install".
# 2. A script run from ANY OTHER folder (the home folder, an installed plugin,
#    a checkout) ignores the setting: with it set, every lookup's whole order
#    equals the frozen "unset" fixture. A fleetd worker inherits the setting
#    and runs its home copy, so this is the worker case.
# 3. The same with the real scripts: a home copy and a root whose
#    workflow.json differ.
#
# Layouts and drivers: script-root-fixture.sh. The root is the synced layout
# (lib/, ticket-flow/, ticket-detect-resume/) plus lib/board-drivers/.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script-root-fixture.sh
source "$TESTS_DIR/script-root-fixture.sh"
FIXTURE="$TESTS_DIR/fixtures/script-root/unset-lookups.tsv"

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

# ── 1. run from the root ─────────────────────────────────────────────────────
for layout in checkout installed-home installed-cache stale-home-run-install; do
  srf_build "$layout" "$WORK/$layout"
  srf_add_root "$WORK/$layout"
  SRF_LIB="$SRF_ROOT/lib"
  SRF_FLOWDIR="$SRF_ROOT/ticket-flow"
  ln -s "$SRF_ROOT" "$WORK/$layout/root-link"
  for site in $(srf_site_names); do
    want="root>none"
    [ "$site" = linear-labels-workflow ] && want="root>root!absent"
    got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT" CLAUDE_SKILLS_LIB="$SRF_ROOT/lib")
    _expect "$layout, run from the root, $site" "$got" "$want"
    _message_ok "$layout, run from the root, $site" "$site"
    # The setting spelled another way names the same folder: a trailing
    # slash, a relative path (the lookups run in <layout>/neutral), a link.
    for spelled in "$SRF_ROOT/" "../script-root" "$WORK/$layout/root-link"; do
      got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$spelled")
      _expect "$layout, root given as ${spelled#"$WORK/$layout/"}, $site" "$got" "$want"
    done
  done

  # Unset, run from the root folder: a folder in the synced layout that is
  # not the home folder reads the workflow.json beside its lib first (the one
  # named default-path difference), then the home copy.
  got=$(srf_chain events-workflow "$WORK/drivers")
  case "$got" in
  "root>home>"*) _ok ;;
  *) _bad "$layout, unset, own copy then home: got '$got'" ;;
  esac
  rm -rf "${WORK:?}/$layout"
done

# ── 2. run from any other folder: the setting changes nothing ────────────────
for layout in $SRF_LAYOUTS; do
  srf_build "$layout" "$WORK/$layout"
  own_lib="$SRF_LIB"
  own_flow="$SRF_FLOWDIR"
  srf_add_root "$WORK/$layout"
  SRF_LIB="$own_lib"
  SRF_FLOWDIR="$own_flow"
  for site in $(srf_site_names); do
    want=$(awk -F'\t' -v l="$layout" -v s="$site" '$1 == l && $2 == s {print $3}' "$FIXTURE")
    got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$SRF_ROOT")
    _expect "$layout, not run from the root, setting set, $site (as recorded unset)" "$got" "$want"
    if grep -q 'FLEET_SCRIPT_ROOT' "$SRF_ERR"; then
      _bad "$layout, not run from the root, $site: a script-root message was printed"
    else
      _ok
    fi
  done
  # A root that does not exist is no root.
  for site in events-workflow flow-run-flow outbox-drain-lib; do
    want=$(awk -F'\t' -v l="$layout" -v s="$site" '$1 == l && $2 == s {print $3}' "$FIXTURE")
    got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT="$WORK/$layout/no-such-folder")
    _expect "$layout, the setting names no folder, $site" "$got" "$want"
  done
  rm -rf "${WORK:?}/$layout"
done

# ── flow-run.sh and pipeline-finalize.sh run from a root that lacks a file ──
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

rm "$SRF_ROOT/lib/pipeline-postmortem.sh" "$SRF_ROOT/ticket-flow/outbox-drain.sh"
: >"$SRF_CWD/TST-2-pipeline.log"
rc=0
(cd "$SRF_CWD" && env -i PATH="$PATH" HOME="$SRF_HOME" TICKET_LIB_SYNC_CHECK=off \
  SRF_PICK="$SRF_CWD/pick2.txt" FLEET_SCRIPT_ROOT="$SRF_ROOT" \
  bash "$SRF_ROOT/lib/pipeline-finalize.sh" TST-2 7 "$SRF_CWD/TST-2-pipeline.log") >/dev/null 2>"$SRF_CWD/err2.txt" || rc=$?
_expect "pipeline-finalize.sh, empty root: the exit code is the caller's" "$rc" "7"
if [ -s "$SRF_CWD/pick2.txt" ]; then _bad "pipeline-finalize.sh ran a copy outside the root: $(cat "$SRF_CWD/pick2.txt")"; else _ok; fi
if [ "$(grep -c 'FLEET_SCRIPT_ROOT' "$SRF_CWD/err2.txt")" -ge 2 ]; then _ok; else _bad "pipeline-finalize.sh: two warnings expected"; fi

# ── 3. the real scripts ──────────────────────────────────────────────────────
# _real_synced <base> — <base>/lib + <base>/ticket-flow with the real files.
_real_synced() {
  mkdir -p "$1/ticket-flow"
  _srf_copy_lib "$1/lib"
  cp "$SRF_PLUGIN_DIR"/skills/ticket-flow/*.sh "$SRF_PLUGIN_DIR"/skills/ticket-flow/*.json "$1/ticket-flow/"
}

R="$WORK/real"
_real_synced "$R/home/.claude/skills"
_real_synced "$R/root"
mkdir -p "$R/root/lib/board-drivers" "$R/repos" "$R/cwd"
# The root declares the claim event under another name; the home copy does not.
sed 's/"appraise-started"/"appraise-begun"/g' "$R/home/.claude/skills/ticket-flow/workflow.json" >"$R/root/ticket-flow/workflow.json"
grep -q '"appraise-begun"' "$R/root/ticket-flow/workflow.json" || _bad "real scripts: the root's vocabulary was not changed"

# _flow <logs> <flow-run.sh> [NAME=value ...] — one real trigger; prints the
# event name written to the outbox (nothing when none was).
_flow() {
  local logs="$R/$1" fr="$2"
  shift 2
  mkdir -p "$logs"
  (cd "$R/cwd" && env -i PATH="$PATH" HOME="$R/home" REPOS_ROOT="$R/repos-$(basename "$logs")" \
    FLEET_PIPELINE_LOG_DIR="$logs" TICKET_LIB_SYNC_CHECK=off "$@" \
    bash "$fr" TST-1 appraise-start) >"$logs/out.txt" 2>"$logs/err.txt"
  echo "rc=$?" >>"$logs/out.txt"
  jq -r '.event' "$logs/TST-1-outbox.jsonl" 2>/dev/null | tr '\n' ' '
}
mkdir -p "$R/repos-unset" "$R/repos-worker" "$R/repos-control"

# A worker: its home copy, the setting inherited. Same result as unset: the
# home flow.sh, the home vocabulary, the event emitted.
unset_event=$(_flow unset "$R/home/.claude/skills/lib/flow-run.sh")
worker_event=$(_flow worker "$R/home/.claude/skills/lib/flow-run.sh" FLEET_SCRIPT_ROOT="$R/root")
_expect "real scripts, home copy, unset: the home vocabulary's event" "$unset_event" "appraise-started "
_expect "real scripts, home copy with the setting set: same as unset" "$worker_event" "$unset_event"
if grep -q '"event_emitted": true' "$R/worker/out.txt" && grep -q '^rc=0$' "$R/worker/out.txt"; then
  _ok
else
  _bad "real scripts, home copy with the setting set: not emitted: $(head -c 400 "$R/worker/out.txt" "$R/worker/err.txt")"
fi

# Control: run from the root with the root's lib (what fleetd passes). The
# root's flow.sh and the root's vocabulary: one file for both.
control_event=$(_flow control "$R/root/lib/flow-run.sh" FLEET_SCRIPT_ROOT="$R/root" CLAUDE_SKILLS_LIB="$R/root/lib")
_expect "real scripts, run from the root: the root vocabulary's event" "$control_event" "appraise-begun "

# outbox-drain.sh itself: run from a root without lib/board-drivers/ it is
# refused and does not fall to the installed plugin; the home copy with the
# setting set drains as before.
srf_build installed-home "$WORK/od"
srf_add_root "$WORK/od"
cp "$SRF_PLUGIN_DIR/skills/ticket-flow/outbox-drain.sh" "$SRF_ROOT/ticket-flow/outbox-drain.sh"
cp "$SRF_PLUGIN_DIR/skills/ticket-flow/outbox-drain.sh" "$SRF_HOME/.claude/skills/ticket-flow/outbox-drain.sh"
rm -rf "$SRF_ROOT/lib/board-drivers"
rc=0
(cd "$SRF_CWD" && env -i PATH="$PATH" HOME="$SRF_HOME" FLEET_SCRIPT_ROOT="$SRF_ROOT" \
  FLEET_PIPELINE_LOG_DIR="$SRF_CWD" bash "$SRF_ROOT/ticket-flow/outbox-drain.sh" TST-3) >/dev/null 2>"$SRF_CWD/err3.txt" || rc=$?
_expect "outbox-drain.sh, run from a root without board-drivers: refused" "$rc" "1"
if grep -q 'FLEET_SCRIPT_ROOT' "$SRF_CWD/err3.txt" && grep -q 'board-drivers' "$SRF_CWD/err3.txt"; then
  _ok
else
  _bad "outbox-drain.sh: the message names neither the setting nor board-drivers: $(head -c 300 "$SRF_CWD/err3.txt")"
fi
rc=0
(cd "$SRF_CWD" && env -i PATH="$PATH" HOME="$SRF_HOME" FLEET_SCRIPT_ROOT="$SRF_ROOT" \
  FLEET_PIPELINE_LOG_DIR="$SRF_CWD" bash "$SRF_HOME/.claude/skills/ticket-flow/outbox-drain.sh" TST-3) >/dev/null 2>"$SRF_CWD/err4.txt" || rc=$?
_expect "outbox-drain.sh, home copy with the setting set: drains as before" "$rc" "0"
if grep -q 'FLEET_SCRIPT_ROOT' "$SRF_CWD/err4.txt"; then _bad "outbox-drain.sh, home copy: a script-root message was printed"; else _ok; fi

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
