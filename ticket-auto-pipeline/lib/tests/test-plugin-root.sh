#!/usr/bin/env bash
# test-plugin-root.sh — lib/plugin-root.sh, the one answer to "which folder
# holds plugin <name>?" (installed-root-resolution PR B).
#
# Covers:
#   1. Every shared case of plugin-root-fixture.sh (the same cases the Python
#      side is held to by fleetd/tests/test_plugin_root_parity.py): no record,
#      one record, two scopes, downgrade, a record naming a folder that is
#      gone, development root, unrecorded newer folder, key substring, unknown
#      format, torn record, project scope, a checkout on a host with an
#      install, an installed caller, a fleet worker.
#   2. The CLI: root, file, records, exit codes.
#   3. Sourced use: under `set -euo pipefail`, plugin_root_file, the marker
#      argument, a symlinked marker, no jq.
#   4. The real file: a checkout resolves itself and its siblings.
#   5. The byte-identical copies resolve from their own plugin.
#   6. Two Linux users (two-user-split P7): on a host with a deployment file
#      a record, a pointer or an answer that belongs to another user is not
#      used; with no file, and for the caller's own files, nothing changes.
#
# Every case runs with a temp HOME. Run:
#   bash ticket-auto-pipeline/lib/tests/test-plugin-root.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PLUGIN_ROOT}/.." && pwd)"
PR="${LIB_DIR}/plugin-root.sh"
FIXTURE="${SCRIPT_DIR}/plugin-root-fixture.sh"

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
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# case_field <dir> <KEY>
case_field() {
  sed -n "s/^${2}=//p" "$1/case.env"
}

# run_case <dir> <command...> — runs the command in the case's environment.
# stdout to <dir>/out, stderr to <dir>/err; prints the exit code.
run_case() {
  local dir="$1" rc=0
  shift
  local -a envv=("HOME=$dir/home" "PLUGIN_ROOT_SELF=$(case_field "$dir" SELF)")
  local file
  file=$(case_field "$dir" FILE)
  if [ -n "$file" ]; then envv+=("PLUGIN_ROOT_FILE=$file"); fi
  if [ "$(case_field "$dir" WORKER)" = 1 ]; then envv+=("FLEET_GENERATION=3"); fi
  (
    cd "$(case_field "$dir" CWD)"
    env -u FLEET_WORKER_PID -u FLEET_GENERATION -u PLUGIN_ROOT_FILE "${envv[@]}" "$@"
  ) >"$dir/out" 2>"$dir/err" || rc=$?
  echo "$rc"
}

echo "=== plugin_root (installed-root-resolution PR B) ==="

echo "--- 1: shared cases ---"
while IFS= read -r c; do
  d="$TMP/case-$c"
  mkdir -p "$d"
  bash "$FIXTURE" build "$c" "$d"
  rc=$(run_case "$d" bash "$PR" "$(case_field "$d" PLUGIN)")
  expect "1: $c prints the folder" "$(case_field "$d" EXPECT)" "$(cat "$d/out")"
  expect "1: $c return code" "$(case_field "$d" RC)" "$rc"
  n=$(grep -c . "$d/err") || true
  expect "1: $c stderr lines" "$(case_field "$d" STDERR)" "$n"
done < <(bash "$FIXTURE" list)

expect "1: unknown-format names the version on stderr" "1" \
  "$(grep -c 'has version 3, expected 2' "$TMP/case-unknown-format/err" || true)"

echo "--- 2: CLI ---"
d="$TMP/case-one-record"
want=$(case_field "$d" EXPECT)
rc=$(run_case "$d" bash "$PR" root ticket-auto-pipeline)
expect "2: root <plugin> prints the folder" "$want|0" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR" file ticket-auto-pipeline .claude-plugin/plugin.json)
expect "2: file prints a file inside it" "$want/.claude-plugin/plugin.json|0" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR" file ticket-auto-pipeline lib/no-such-file.sh)
expect "2: file that is not there prints nothing, exit 1" "|1" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR" records)
expect "2: records prints plugin, version, folder" \
  "ticket-auto-pipeline"$'\t'"1.0.0"$'\t'"$want|0" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR" fleet-controller)
expect "2: a plugin with no record prints nothing, exit 1" "|1" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR")
expect "2: no argument is a usage error" "|2" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR" 'Bad/Name')
expect "2: a name that is not a plugin name is a usage error" "|2" "$(cat "$d/out")|$rc"
rc=$(run_case "$d" bash "$PR" root)
expect "2: root with no plugin is a usage error" "|2" "$(cat "$d/out")|$rc"
rc=$(run_case "$TMP/case-no-record" bash "$PR" records)
expect "2: records with no install record prints nothing, exit 1" "|1" "$(cat "$TMP/case-no-record/out")|$rc"

echo "--- 3: sourced ---"
cat >"$TMP/sourced.sh" <<'EOF'
set -euo pipefail
source "$1"
shift
"$@"
echo "rc=$?"
EOF
rc=$(run_case "$d" bash "$TMP/sourced.sh" "$PR" plugin_root ticket-auto-pipeline)
expect "3: sourced under set -euo pipefail" "$want"$'\n'"rc=0|0" "$(cat "$d/out")|$rc"
cat >"$TMP/sourced-miss.sh" <<'EOF'
set -euo pipefail
source "$1"
r=$(plugin_root "$2") || r="none"
echo "$r"
f=$(plugin_root_file ticket-auto-pipeline lib/nope.sh) || f="none"
echo "$f"
EOF
rc=$(run_case "$d" bash "$TMP/sourced-miss.sh" "$PR" grill-me)
expect "3: a miss returns 1 and can be guarded under set -e" "none"$'\n'"none|0" "$(cat "$d/out")|$rc"

# The marker argument: a file other than ~/.claude/skills/lib/.plugin-root.
d2="$TMP/marker-arg"
mkdir -p "$d2"
bash "$FIXTURE" build one-record "$d2"
mkdir -p "$d2/dev/ticket-auto-pipeline/.claude-plugin"
printf '{"name": "ticket-auto-pipeline"}\n' >"$d2/dev/ticket-auto-pipeline/.claude-plugin/plugin.json"
printf '%s\n' "$d2/dev/ticket-auto-pipeline" >"$d2/my-root"
rc=$(run_case "$d2" bash "$TMP/sourced.sh" "$PR" plugin_root ticket-auto-pipeline "$d2/my-root")
expect "3: the second argument names the recorded-root file" \
  "$d2/dev/ticket-auto-pipeline"$'\n'"rc=0|0" "$(cat "$d2/out")|$rc"
ln -s "$d2/my-root" "$d2/my-root-link"
want2=$(case_field "$d2" EXPECT)
rc=$(run_case "$d2" bash "$TMP/sourced.sh" "$PR" plugin_root ticket-auto-pipeline "$d2/my-root-link")
expect "3: a symlinked recorded-root file is ignored" "$want2"$'\n'"rc=0|0" "$(cat "$d2/out")|$rc"
# A development root whose plugin.json names another plugin is not used.
printf '{"name": "something-else"}\n' >"$d2/dev/ticket-auto-pipeline/.claude-plugin/plugin.json"
rc=$(run_case "$d2" bash "$TMP/sourced.sh" "$PR" plugin_root ticket-auto-pipeline "$d2/my-root")
expect "3: a recorded root that is not this plugin falls through to the record" \
  "$want2"$'\n'"rc=0|0" "$(cat "$d2/out")|$rc"

# No jq: the record cannot be read, so nothing resolves from it.
mkdir -p "$TMP/nojq-bin"
for tool in bash sed sleep dirname env cat; do
  t=$(command -v "$tool") && ln -s "$t" "$TMP/nojq-bin/$tool"
done
rc=$(run_case "$d" env PATH="$TMP/nojq-bin" bash "$PR" ticket-auto-pipeline)
expect "3: without jq the record gives nothing, exit 1" "|1" "$(cat "$d/out")|$rc"

echo "--- 4: the real file, from this checkout ---"
# HOME has an install record; no override: the checkout answers.
d="$TMP/case-one-record"
got=$(HOME="$d/home" env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE -u FLEET_GENERATION -u FLEET_WORKER_PID bash "$PR" ticket-auto-pipeline) || true
expect "4: a checkout on a host with an install resolves itself" "$PLUGIN_ROOT" "$got"
for sib in fleet-controller ticket-planner grill-me; do
  got=$(HOME="$d/home" env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE -u FLEET_GENERATION -u FLEET_WORKER_PID bash "$PR" "$sib") || true
  expect "4: and its sibling $sib" "$REPO_ROOT/$sib" "$got"
done
got=$(HOME="$TMP/case-no-record/home" env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE -u FLEET_GENERATION -u FLEET_WORKER_PID bash "$PR" ticket-auto-pipeline) || true
expect "4: a HOME with no install record still resolves the checkout" "$PLUGIN_ROOT" "$got"

echo "--- 5: the copies ---"
for p in fleet-controller ticket-planner; do
  got=$(HOME="$d/home" env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE -u FLEET_GENERATION -u FLEET_WORKER_PID bash "$REPO_ROOT/$p/lib/plugin-root.sh" "$p") || true
  expect "5: $p's copy resolves its own plugin" "$REPO_ROOT/$p" "$got"
  got=$(HOME="$d/home" env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE -u FLEET_GENERATION -u FLEET_WORKER_PID bash "$REPO_ROOT/$p/lib/plugin-root.sh" ticket-auto-pipeline) || true
  expect "5: $p's copy resolves the pipeline beside it" "$PLUGIN_ROOT" "$got"
done
# A synced copy (~/.claude/skills/lib) is not a plugin folder: the record answers.
mkdir -p "$d/home/.claude/skills/lib"
cp "$PR" "$d/home/.claude/skills/lib/plugin-root.sh"
got=$(HOME="$d/home" env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE -u FLEET_GENERATION -u FLEET_WORKER_PID bash "$d/home/.claude/skills/lib/plugin-root.sh" ticket-auto-pipeline) || true
expect "5: the synced copy resolves the recorded install" "$(case_field "$d" EXPECT)" "$got"

echo "--- 6: two Linux users (two-user-split P7) ---"
# The deployment file's path and the caller's user id are shell variables of
# plugin-root.sh, set here after sourcing: no case needs root or reads /etc.
DEPLOY="$TMP/deployment.json"
: >"$DEPLOY"
OTHER_UID=$(($(id -u) + 4242))
# two_user <dir> <deployment file> <uid> — plugin_root in the case's
# environment; stdout to <dir>/out, stderr to <dir>/err; prints the exit code.
two_user() {
  local dir="$1" dep="$2" uid="$3"
  # shellcheck disable=SC2016
  run_case "$dir" bash -c 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; _PLUGIN_ROOT_UID="$3"; plugin_root "$4"' \
    _ "$PR" "$dep" "$uid" "$(case_field "$dir" PLUGIN)"
}
expect "6: the deployment file's path is a literal assignment" "1" \
  "$(grep -cx '_PLUGIN_ROOT_DEPLOYMENT_FILE="/etc/fleet-controller/deployment.json"' "$PR")"
expect "6: the user id is a literal assignment" "1" "$(grep -cx '_PLUGIN_ROOT_UID=""' "$PR")"
# shellcheck disable=SC2016
got=$(_PLUGIN_ROOT_DEPLOYMENT_FILE="$DEPLOY" _PLUGIN_ROOT_UID=7 bash -c 'source "$1"; printf "%s|%s" "$_PLUGIN_ROOT_DEPLOYMENT_FILE" "$_PLUGIN_ROOT_UID"' _ "$PR")
expect "6: neither is taken from the environment" "/etc/fleet-controller/deployment.json|" "$got"
for c in one-record two-scopes dev-root dev-root-sibling planner-pointer override-file; do
  d="$TMP/case-$c"
  want="$(case_field "$d" EXPECT)|$(case_field "$d" RC)"
  rc=$(two_user "$d" "$TMP/no-such-deployment.json" "$OTHER_UID")
  expect "6: $c, no deployment file: unchanged, whoever owns the files" "$want|0" "$(cat "$d/out")|$rc|$(grep -c . "$d/err" || true)"
  rc=$(two_user "$d" "$DEPLOY" "")
  expect "6: $c, deployment file, the caller's own files: unchanged" "$want|0" "$(cat "$d/out")|$rc|$(grep -c . "$d/err" || true)"
  rc=$(two_user "$d" "$DEPLOY" "$OTHER_UID")
  expect "6: $c, deployment file, another user's files: no folder" "|1" "$(cat "$d/out")|$rc"
  n=$(grep -c '^plugin-root: .* does not belong to this user or to root' "$d/err") || true
  if [ "$n" -ge 1 ]; then pass "6: $c names the refused file on stderr"; else fail "6: $c stderr" "no refusal line"; fi
done
for c in own-tree own-tree-sibling; do
  d="$TMP/case-$c"
  rc=$(two_user "$d" "$DEPLOY" "$OTHER_UID")
  expect "6: $c, another user's HOME: the caller's own tree still answers" \
    "$(case_field "$d" EXPECT)|0|0" "$(cat "$d/out")|$rc|$(grep -c . "$d/err" || true)"
done
# A dangling link as the deployment file counts as present.
ln -s "$TMP/nowhere" "$TMP/dangling.json"
d="$TMP/case-one-record"
rc=$(two_user "$d" "$TMP/dangling.json" "$OTHER_UID")
expect "6: a dangling deployment file link counts as present" "|1" "$(cat "$d/out")|$rc"
# The records listing follows the same rule.
# shellcheck disable=SC2016
rc=$(run_case "$d" bash -c 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; _PLUGIN_ROOT_UID="$3"; plugin_root_records' _ "$PR" "$DEPLOY" "$OTHER_UID")
expect "6: plugin_root_records gives nothing from another user's record" "|1" "$(cat "$d/out")|$rc"
# shellcheck disable=SC2016
rc=$(run_case "$d" bash -c 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; plugin_root_records | wc -l' _ "$PR" "$DEPLOY")
expect "6: plugin_root_records reads the caller's own record" "1|0" "$(tr -d ' ' <"$d/out")|$rc"

echo
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
