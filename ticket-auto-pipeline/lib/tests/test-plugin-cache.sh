#!/usr/bin/env bash
# test-plugin-cache.sh — plugin-cache resolvers pick the recorded install and
# never a cached folder the install record does not list (#468;
# installed-root-resolution PR B).
#
# A text sort puts 0.9.4 after 0.62.7, so a cache holding both used to resolve
# to the stale 0.9.4 copy of flow.sh / workflow.json / ... for every caller.
# tap_cache_find and tap_installed_find are now wrappers over plugin_root
# (lib/plugin-root.sh, tested in test-plugin-root.sh).
#
# Covers:
#   1. tap_cache_find / tap_installed_find (lib/plugin-cache.sh) — the record
#      wins, no record or a stale record finds nothing (no cache scan), the
#      newest lastUpdated wins, a checkout finds its own file, always rc 0.
#   2. The lib resolver functions that use it, extracted from their files and
#      run against a fixture HOME.
#   3. Every inline SKILL.md / skill-preamble bootstrap block, run verbatim.
#   4. No lexical `sort | tail -1` / `head -1` plugin-cache lookup remains.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-plugin-cache.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PLUGIN_ROOT}/.." && pwd)"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}
expect() {
  # expect <name> <expected> <got>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FX_HOME="${TMP}/home"
CACHE="${FX_HOME}/.claude/plugins/cache/willard-pro-claude-plugins"
INSTALLED="${FX_HOME}/.claude/plugins/installed_plugins.json"

# Files the resolvers under test look up, per plugin.
TAP_FILES="skills/ticket-flow/flow.sh skills/ticket-flow/workflow.json
skills/ticket-flow/validate-linear-config.sh skills/ticket-flow/outbox-drain.sh
skills/ticket-detect-resume/detect-resume.sh lib/planned-feedback-write.sh
lib/env-check.sh lib/pipeline-postmortem.sh
skills/ticket-retro/templates/auto-retro-finding.md"
FC_FILES="lib/fleet-notify.sh lib/fleet-env-check.sh"

for v in 0.9.4 0.62.7; do
  for f in $TAP_FILES; do
    mkdir -p "$(dirname "${CACHE}/ticket-auto-pipeline/${v}/${f}")"
    echo "$v" >"${CACHE}/ticket-auto-pipeline/${v}/${f}"
  done
  for f in $FC_FILES; do
    mkdir -p "$(dirname "${CACHE}/fleet-controller/${v}/${f}")"
    echo "$v" >"${CACHE}/fleet-controller/${v}/${f}"
  done
  # A recorded folder counts only when it holds .claude-plugin/plugin.json.
  for p in ticket-auto-pipeline fleet-controller; do
    mkdir -p "${CACHE}/${p}/${v}/.claude-plugin"
    printf '{"name": "%s", "version": "%s"}\n' "$p" "$v" >"${CACHE}/${p}/${v}/.claude-plugin/plugin.json"
  done
done

# installed_plugins.json pointing both plugins at <version>.
write_installed() {
  cat >"$INSTALLED" <<JSON
{
  "version": 2,
  "plugins": {
    "ticket-auto-pipeline@willard-pro-claude-plugins": [
      {
        "scope": "user",
        "installPath": "${CACHE}/ticket-auto-pipeline/${1}",
        "version": "${1}"
      }
    ],
    "fleet-controller@willard-pro-claude-plugins": [
      {
        "scope": "user",
        "installPath": "${CACHE}/fleet-controller/${1}/",
        "version": "${1}"
      }
    ]
  }
}
JSON
}

echo "=== plugin-cache resolver tests (#468) ==="

# ── Test 1: tap_cache_find ──────────────────────────────────────────────────────

echo "--- Test 1: tap_cache_find ---"

# The lookups run from a fixture lib dir that is not a plugin folder, like the
# synced ~/.claude/skills/lib, so the install record is what answers.
FX_LIB="${TMP}/fxroot/lib"
mkdir -p "$FX_LIB"
cp "${LIB_DIR}/plugin-cache.sh" "${LIB_DIR}/plugin-root.sh" "$FX_LIB/"

find_with() {
  HOME="$FX_HOME" bash -c 'set -eo pipefail; source "$1"; tap_cache_find "$2" "$3"; echo "rc=$?"' \
    _ "${FX_LIB}/plugin-cache.sh" "$1" "$2"
}
installed_with() {
  HOME="$FX_HOME" bash -c 'set -eo pipefail; source "$1"; tap_installed_find "$2" "$3"; echo "rc=$?"' \
    _ "${FX_LIB}/plugin-cache.sh" "$1" "$2"
}

rm -f "$INSTALLED"
expect "1a: no install record finds nothing (no cache scan), rc 0" \
  "rc=0" "$(find_with ticket-auto-pipeline skills/ticket-flow/flow.sh)"

write_installed 0.9.4
expect "1b: installPath wins over a newer cache dir" \
  "${CACHE}/ticket-auto-pipeline/0.9.4/skills/ticket-flow/flow.sh"$'\n'"rc=0" \
  "$(find_with ticket-auto-pipeline skills/ticket-flow/flow.sh)"
expect "1b: tap_installed_find gives the same answer" \
  "${CACHE}/ticket-auto-pipeline/0.9.4/skills/ticket-flow/flow.sh"$'\n'"rc=0" \
  "$(installed_with ticket-auto-pipeline skills/ticket-flow/flow.sh)"
expect "1c: installPath with a trailing slash resolves" \
  "${CACHE}/fleet-controller/0.9.4/lib/fleet-notify.sh"$'\n'"rc=0" \
  "$(find_with fleet-controller lib/fleet-notify.sh)"

write_installed 9.9.9
expect "1d: a record naming a folder that is gone finds nothing" \
  "rc=0" "$(find_with ticket-auto-pipeline skills/ticket-flow/flow.sh)"

write_installed 0.62.7
expect "1e: a file the plugin does not ship prints nothing and returns 0 under set -e" \
  "rc=0" "$(find_with ticket-auto-pipeline lib/does-not-exist.sh)"

# Two records: the newest lastUpdated wins, also when it is the lower version.
cat >"$INSTALLED" <<JSON
{"version": 2, "plugins": {"ticket-auto-pipeline@willard-pro-claude-plugins": [
  {"scope": "user", "installPath": "${CACHE}/ticket-auto-pipeline/0.62.7", "version": "0.62.7", "lastUpdated": "2026-01-01T00:00:00.000Z"},
  {"scope": "project", "installPath": "${CACHE}/ticket-auto-pipeline/0.9.4", "version": "0.9.4", "lastUpdated": "2026-01-02T00:00:00.000Z"}
]}}
JSON
expect "1f: the newest lastUpdated wins over the higher version" \
  "${CACHE}/ticket-auto-pipeline/0.9.4/skills/ticket-flow/flow.sh"$'\n'"rc=0" \
  "$(find_with ticket-auto-pipeline skills/ticket-flow/flow.sh)"

# A checkout on a host with an install runs its own code.
got=$(HOME="$FX_HOME" bash -c 'source "$1"; tap_cache_find ticket-auto-pipeline skills/ticket-flow/flow.sh' \
  _ "${LIB_DIR}/plugin-cache.sh")
expect "1g: the checkout's plugin-cache.sh finds the checkout's file" \
  "${PLUGIN_ROOT}/skills/ticket-flow/flow.sh" "$got"

# ── Test 2: lib resolver functions ──────────────────────────────────────────────
#
# Each function is extracted verbatim from its file and run with its lib-dir
# variable pointed at a fixture holding only plugin-cache.sh and
# plugin-root.sh, so the sibling (source-tree) candidates miss and the install
# record is what answers.

echo "--- Test 2: lib resolver functions ---"

# run_fn <file> <function> <lib-dir-var>
run_fn() {
  local body
  body=$(sed -n "/^${2}() {/,/^}/p" "$1")
  if [ -z "$body" ]; then
    echo "MISSING:${2}"
    return 0
  fi
  HOME="$FX_HOME" FN_BODY="$body" bash -c "${3}='${FX_LIB}'; SCRIPT_DIR='${FX_LIB}'; eval \"\$FN_BODY\"; ${2} || true"
}

check_fns() {
  local want="$1" label="$2"
  local file fn var rel got
  while read -r file fn var rel; do
    [ -n "$file" ] || continue
    got=$(run_fn "${PLUGIN_ROOT}/${file}" "$fn" "$var")
    expect "2: ${fn} ${label}" "${CACHE}/${rel/@V@/$want}" "$got"
  done <<SPEC
lib/events.sh _events_resolve_workflow_json _EV_LIB_DIR ticket-auto-pipeline/@V@/skills/ticket-flow/workflow.json
lib/board-drivers/linear.sh _linear_driver_resolve_workflow_json _LD_LIB_DIR ticket-auto-pipeline/@V@/skills/ticket-flow/workflow.json
lib/ticket-preamble.sh _tp_state_machine _TP_LIB_DIR ticket-auto-pipeline/@V@/skills/ticket-flow/workflow.json
lib/ticket-preamble.sh _tp_validate_script _TP_LIB_DIR ticket-auto-pipeline/@V@/skills/ticket-flow/validate-linear-config.sh
lib/gate-check.sh _resolve_flow_sh SCRIPT_DIR ticket-auto-pipeline/@V@/skills/ticket-flow/flow.sh
skills/ticket-flow/outbox-drain.sh _outbox_drain_resolve_fleet_notify _OD_LIB_DIR fleet-controller/@V@/lib/fleet-notify.sh
SPEC
}

write_installed 0.62.7
check_fns 0.62.7 "follows installPath (0.62.7)"
write_installed 0.9.4
check_fns 0.9.4 "follows installPath (0.9.4, the older cached version)"

# ── Test 3: inline SKILL.md / preamble bootstrap blocks, run verbatim ───────────
#
# These run before any helper can be sourced, so they carry their own copy of
# the lookup. Every block starts at its `VAR=` default line and ends at the
# cache-scan line.

echo "--- Test 3: inline bootstrap blocks ---"

# skill-preamble.md, skill-preamble-auto.md and ticket-gate-reconcile/SKILL.md no
# longer carry a flow.sh resolver: they fire triggers through lib/flow-run.sh,
# which uses tap_cache_find (guarded by lib/tests/test-flow-run.sh).
# ticket-flow, ticket-env-check (tap_cache_find) and fleet-features
# (fleet_cache_find) source the synced resolver instead of a pasted block, so
# they are not listed. ticket-auto lost its last block (Step 0.4 _validate_sh)
# to lib/ticket-preamble.sh (_tp_validate_script, Test 2), and fleet-env-check
# its own to `fleet-plugin-cache.sh run` (fleet_cache_find; guarded by
# fleet-controller/lib/tests/test-fleet-skill-locator.sh). Only files that
# still carry a block belong here — a listed file with none fails, and an
# unlisted markdown file that grows one fails the sweep below.
BLOCK_FILES=""

# extract_blocks <file> — prints each block, NUL-separated.
extract_blocks() {
  awk '
    { line[NR] = $0 }
    /^[[:space:]]*\[ -f "\$[A-Za-z_]+" \] \|\| [A-Za-z_]+=\$\(find "\$\{HOME\}\/\.claude\/plugins\/cache" \\$/ { ends[++n] = NR + 1 }
    END {
      for (k = 1; k <= n; k++) {
        e = ends[k]
        # Walk back to the `VAR=` default assignment that opens the block.
        for (s = e; s > 0; s--) if (line[s] ~ /^[[:space:]]*[A-Za-z_]+="/ || line[s] ~ /^[[:space:]]*[A-Za-z_]+=""$/) break
        for (i = s; i <= e; i++) print line[i]
        printf "%c", 0
      }
    }' "$1"
}

total_blocks=0
run_blocks() {
  local want="$1" label="$2" f block var got n
  for f in $BLOCK_FILES; do
    n=0
    while IFS= read -r -d '' block; do
      n=$((n + 1))
      var=$(printf '%s\n' "$block" | sed -n 's/^[[:space:]]*\[ -f "\$\([A-Za-z_]*\)" \] || .*/\1/p' | head -1)
      got=$(HOME="$FX_HOME" BLOCK="$block" bash -c 'eval "$BLOCK"; echo "${'"$var"'}"')
      case "$got" in
      */"${want}"/*) pass "3: ${f} block ${n} (${var}) ${label}" ;;
      *) fail "3: ${f} block ${n} (${var}) ${label}" "got '$got'" ;;
      esac
    done < <(extract_blocks "${REPO_ROOT}/${f}")
    if [ "$n" -eq 0 ]; then
      fail "3: ${f} has a version-aware bootstrap block" "none found"
    fi
    total_blocks=$((total_blocks + n))
  done
}

rm -f "$INSTALLED"
run_blocks 0.62.7 "picks 0.62.7 over 0.9.4"
write_installed 0.9.4
run_blocks 0.9.4 "follows installPath"
write_installed 9.9.9
run_blocks 0.62.7 "falls back from a stale installPath"
echo "  ($((total_blocks / 3)) blocks)"

# No markdown file outside BLOCK_FILES may carry an inline bootstrap block.
unlisted=""
while IFS= read -r f; do
  case " $BLOCK_FILES " in *" $f "*) continue ;; esac
  if [ -n "$(extract_blocks "${REPO_ROOT}/${f}" | tr -d '\0')" ]; then unlisted="$unlisted $f"; fi
done < <(cd "$REPO_ROOT" && find ticket-auto-pipeline fleet-controller -name '*.md' -path '*/skills/*' -o -name '*.md' -path '*/lib/*' | sort)
if [ -z "$unlisted" ]; then
  pass "3: no unlisted SKILL.md/preamble carries an inline bootstrap block"
else
  fail "3: no unlisted SKILL.md/preamble carries an inline bootstrap block" "found in:$unlisted"
fi

# ticket-flow/SKILL.md's main execution block used to carry its own flow.sh
# resolver; it now delegates to lib/flow-run.sh (tap_cache_find). Make sure it
# did not regress back to an inline copy.
if grep -q '^bash "\$_flow_sh"' "${PLUGIN_ROOT}/skills/ticket-flow/SKILL.md"; then
  fail "3: ticket-flow SKILL.md runs flow.sh through lib/flow-run.sh" "inline resolver is back"
else
  pass "3: ticket-flow SKILL.md runs flow.sh through lib/flow-run.sh"
fi

# ── Test 4: no lexical plugin-cache lookup remains ──────────────────────────────

echo "--- Test 4: no text-sorted plugin-cache lookup remains ---"

# A lookup may span two lines (`find "$HOME/.claude/plugins/cache" ... \` then
# `-path ... | sort | tail -1`), so a text-sorted line counts when it or the
# line before it names the plugin cache.
hits=$(cd "$REPO_ROOT" && find ticket-auto-pipeline fleet-controller \
  -path '*/tests' -prune -o -type f \( -name '*.sh' -o -name '*.md' \) ! -name README.md -print |
  sort | xargs awk '
    FNR == 1 { prev = "" }
    !/^[[:space:]]*#/ && /\| *sort *\| *tail -1|\| *head -1/ && (($0 prev) ~ /plugins\/cache/) { print FILENAME ":" FNR ": " $0 }
    { prev = $0 }' || true)
if [ -z "$hits" ]; then
  pass "4: no 'plugins/cache ... | sort | tail -1' or '| head -1' lookup"
else
  fail "4: lexical plugin-cache lookups remain" ""
  printf '%s\n' "$hits" | sed 's/^/    /'
fi

echo
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
