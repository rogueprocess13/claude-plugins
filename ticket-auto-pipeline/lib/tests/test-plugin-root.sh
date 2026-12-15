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
#   7. Control (every process but the worker) takes nothing through a link
#      or a folder another user can change; the worker's lookup is as in 6.
#   8. zsh: no variable named `path`; the same answers when zsh is there.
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
# The deployment file's path, the caller's user id and the folder the walk
# starts at are shell variables of plugin-root.sh, set here after sourcing:
# no case needs root or reads /etc. Control's rule refuses a write bit for
# the group, so the cases are built as with umask 022, whatever the caller's.
chmod -R go-w "$TMP"
ME=$(id -u)
OTHER_UID=$((ME + 4242))
# Control: a deployment file that names another user as the worker (and an
# empty one, which names none). Worker: one that names the caller.
DEPLOY="$TMP/deployment.json"
printf '{"version": 1, "two_user": true,\n "worker_uid"\t: %s, "control_uid": %s}\n' "$((ME + 1))" "$ME" >"$DEPLOY"
DEPLOY_EMPTY="$TMP/deployment-empty.json"
: >"$DEPLOY_EMPTY"
DEPLOY_W="$TMP/deployment-worker.json"
printf '{"version": 1, "two_user": true, "worker_uid": %s, "control_uid": %s}\n' "$ME" "$((ME + 1))" >"$DEPLOY_W"
DEPLOY_WO="$TMP/deployment-worker-other.json"
printf '{"worker_uid":%s}\n' "$OTHER_UID" >"$DEPLOY_WO"
# two_user <dir> <deployment file> <uid> [<unused> [<top> [<function>]]] — the
# function (default plugin_root <plugin>) in the case's environment; stdout
# to <dir>/out, stderr to <dir>/err; prints the exit code.
two_user() {
  local dir="$1" dep="$2" uid="$3" top="${5:-$TMP}" fn="${6:-plugin_root}"
  # shellcheck disable=SC2016
  run_case "$dir" bash -c 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; _PLUGIN_ROOT_UID="$3"
    _PLUGIN_ROOT_TOP="$4"; if [ "$5" = plugin_root ]; then plugin_root "$6"; else "$5"; fi' \
    _ "$PR" "$dep" "$uid" "$top" "$fn" "$(case_field "$dir" PLUGIN)"
}
# fresh <case> <name> — a new copy of a shared case; prints its folder.
fresh() {
  local d="$TMP/two-$2"
  mkdir -p "$d"
  bash "$FIXTURE" build "$1" "$d"
  chmod -R go-w "$d"
  printf '%s\n' "$d"
}
answer() { printf '%s|%s|%s' "$(cat "$1/out")" "$2" "$(grep -c . "$1/err" || true)"; }
refused_control() {
  local n
  n=$(grep -c '^plugin-root: .*: it or a folder above it is a link, belongs to another user, or has a write bit for its group or for others (chmod g-w,o-w); not used (two-user deployment)$' "$1/err") || true
  [ "$n" -ge 1 ]
}

for v in 'DEPLOYMENT_FILE="/etc/fleet-controller/deployment.json"' 'UID=""' 'TOP="/"' 'ROLE=""' 'ROLE_KEY=""'; do
  expect "6: _PLUGIN_ROOT_${v%%=*} is a literal assignment" "1" "$(grep -cx "_PLUGIN_ROOT_$v" "$PR")"
done
# shellcheck disable=SC2016
got=$(_PLUGIN_ROOT_DEPLOYMENT_FILE="$DEPLOY" _PLUGIN_ROOT_UID=7 _PLUGIN_ROOT_TOP="$TMP" _PLUGIN_ROOT_ROLE=worker \
  bash -c 'source "$1"; printf "%s|%s|%s|%s" "$_PLUGIN_ROOT_DEPLOYMENT_FILE" "$_PLUGIN_ROOT_UID" "$_PLUGIN_ROOT_TOP" "$_PLUGIN_ROOT_ROLE"' _ "$PR")
expect "6: none is taken from the environment" "/etc/fleet-controller/deployment.json||/|" "$got"

# Who asks: the worker is the user the deployment file names first.
role() {
  # shellcheck disable=SC2016
  bash -c 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; _PLUGIN_ROOT_UID="$3"; _plugin_root_role; printf "%s" "$_PLUGIN_ROOT_ROLE"' _ "$PR" "$1" "$2"
}
expect "6: no deployment file: no role" "none" "$(role "$TMP/no-such-deployment.json" "")"
expect "6: the file names another worker: control" "control" "$(role "$DEPLOY" "")"
expect "6: an empty file: control" "control" "$(role "$DEPLOY_EMPTY" "")"
expect "6: the file names this user: the worker" "worker" "$(role "$DEPLOY_W" "")"
expect "6: the file names the asked user: the worker" "worker|control" "$(role "$DEPLOY_WO" "$OTHER_UID")|$(role "$DEPLOY_WO" "")"
# A file the worker's id cannot be read from with certainty: control's rule.
odd() {
  # shellcheck disable=SC2059
  printf "$1" "$ME" >"$TMP/deployment-odd.json"
  role "$TMP/deployment-odd.json" ""
}
expect "6: the name twice: control" "control" "$(odd '{"worker_uid": %s, "worker_uid": 7}')"
expect "6: the name twice, once in a text: control" "control" "$(odd '{"note": "worker_uid", "worker_uid": %s}')"
expect "6: a number in quotes: control" "control" "$(odd '{"worker_uid": "%s"}')"
expect "6: a fraction: control" "control" "$(odd '{"worker_uid": %s.5}')"
expect "6: an exponent: control" "control" "$(odd '{"worker_uid": %se0}')"
expect "6: a leading zero: control" "control" "$(odd '{"worker_uid": 0%s}')"
expect "6: a negative number: control" "control" "$(odd '{"worker_uid": -%s}')"
expect "6: no end of the value: control" "control" "$(odd '{"worker_uid": %s')"
expect "6: a NUL byte in the file: control" "control" "$(odd '{"worker_uid": %s, "x": "\000"}')"
expect "6: line breaks and tabs around the value: the worker" "worker" "$(odd '{\n"worker_uid"\t:\r\n %s\n}')"
expect "6: a plain file with one name: the worker" "worker" "$(odd '{"worker_uid":%s,"control_uid":1}')"
ln -s "$TMP/nowhere" "$TMP/dangling.json"
expect "6: a dangling link as the file: control" "control" "$(role "$TMP/dangling.json" "")"
mkdir "$TMP/deployment-dir.json"
expect "6: a folder as the file: control" "control" "$(role "$TMP/deployment-dir.json" "")"

for c in one-record two-scopes dev-root dev-root-sibling planner-pointer override-file; do
  d="$TMP/case-$c"
  want="$(case_field "$d" EXPECT)|$(case_field "$d" RC)|0"
  rc=$(two_user "$d" "$TMP/no-such-deployment.json" "$OTHER_UID" "" /)
  expect "6: $c, no deployment file: unchanged, whoever owns the files" "$want" "$(answer "$d" "$rc")"
  rc=$(two_user "$d" "$DEPLOY_W" "")
  expect "6: $c, the worker, its own files: unchanged" "$want" "$(answer "$d" "$rc")"
  rc=$(two_user "$d" "$DEPLOY_WO" "$OTHER_UID")
  expect "6: $c, the worker, another user's files: no folder" "|1" "$(cat "$d/out")|$rc"
  n=$(grep -c '^plugin-root: .* does not belong to this user or to root' "$d/err") || true
  if [ "$n" -ge 1 ]; then pass "6: $c names the file refused for the worker"; else fail "6: $c stderr" "no refusal line"; fi
  for dep in "$DEPLOY" "$DEPLOY_EMPTY"; do
    rc=$(two_user "$d" "$dep" "")
    expect "6: $c, control (${dep##*/}), files only it can change: unchanged" "$want" "$(answer "$d" "$rc")"
  done
  rc=$(two_user "$d" "$DEPLOY" "$OTHER_UID")
  expect "6: $c, control, another user's files: no folder" "|1" "$(cat "$d/out")|$rc"
  if refused_control "$d"; then pass "6: $c names the file refused for control"; else fail "6: $c stderr" "no refusal line"; fi
done
for c in own-tree own-tree-sibling; do
  d="$TMP/case-$c"
  for dep in "$DEPLOY" "$DEPLOY_WO"; do
    rc=$(two_user "$d" "$dep" "$OTHER_UID" "" /)
    expect "6: $c, another user's HOME (${dep##*/}): the caller's own tree still answers" \
      "$(case_field "$d" EXPECT)|0|0" "$(answer "$d" "$rc")"
  done
done
d="$TMP/case-one-record"
rc=$(two_user "$d" "$TMP/dangling.json" "$OTHER_UID")
expect "6: a dangling deployment file link counts as present" "|1" "$(cat "$d/out")|$rc"
# The records listing follows the same rules.
rc=$(two_user "$d" "$DEPLOY" "$OTHER_UID" "" "$TMP" plugin_root_records)
expect "6: plugin_root_records gives control nothing from another user's record" "|1" "$(cat "$d/out")|$rc"
rc=$(two_user "$d" "$DEPLOY_WO" "$OTHER_UID" "" "$TMP" plugin_root_records)
expect "6: plugin_root_records gives the worker nothing from another user's record" "|1" "$(cat "$d/out")|$rc"
for dep in "$DEPLOY" "$DEPLOY_W"; do
  rc=$(two_user "$d" "$dep" "" "" "$TMP" plugin_root_records)
  expect "6: plugin_root_records reads the caller's own record (${dep##*/})" "1|0" "$(grep -c . "$d/out" || true)|$rc"
done

echo "--- 7: control takes nothing through a link or a folder another user can change ---"
# Each case: control gets no folder; the worker, whose rule is the owner of
# the file, and a host with no deployment file answer as before. The files
# stay the caller's own throughout: a worker reaches these states by a
# rename or a link in a folder it may write, never by owning the file.
# both_roles <label> <dir> — control refused, worker and no-file unchanged.
both_roles() {
  local label="$1" d="$2" want rc
  want="$(case_field "$d" EXPECT)|$(case_field "$d" RC)|0"
  rc=$(two_user "$d" "$DEPLOY" "")
  expect "7: $label: control gets no folder" "|1" "$(cat "$d/out")|$rc"
  if refused_control "$d"; then pass "7: $label: one line names what was refused"; else fail "7: $label stderr" "$(cat "$d/err")"; fi
  rc=$(two_user "$d" "$DEPLOY_W" "")
  expect "7: $label: the worker's own lookup is unchanged" "$want" "$(answer "$d" "$rc")"
  rc=$(two_user "$d" "$TMP/no-such-deployment.json" "")
  expect "7: $label: no deployment file, unchanged" "$want" "$(answer "$d" "$rc")"
}

# falls_back <label> <dir> — the same for a refused pointer in a case whose
# HOME also holds an install record: control then answers from the record
# (never from the pointer), with the line that names what was refused.
falls_back() {
  local label="$1" d="$2" want rc
  want="$(case_field "$d" EXPECT)|$(case_field "$d" RC)|0"
  rc=$(two_user "$d" "$DEPLOY" "")
  case "$(cat "$d/out")|$rc" in
  "$d/home/.claude/plugins/cache/"*"|0") pass "7: $label: control answers from the record, not the pointer" ;;
  *) fail "7: $label: control answers from the record" "got '$(cat "$d/out")|$rc'" ;;
  esac
  if refused_control "$d"; then pass "7: $label: one line names what was refused"; else fail "7: $label stderr" "$(cat "$d/err")"; fi
  rc=$(two_user "$d" "$DEPLOY_W" "")
  expect "7: $label: the worker's own lookup is unchanged" "$want" "$(answer "$d" "$rc")"
  rc=$(two_user "$d" "$TMP/no-such-deployment.json" "")
  expect "7: $label: no deployment file, unchanged" "$want" "$(answer "$d" "$rc")"
}

# The reviewer's case: HOME/.claude/plugins is a link to a folder elsewhere.
d=$(fresh one-record link-plugins)
mv "$d/home/.claude/plugins" "$d/elsewhere"
ln -s "$d/elsewhere" "$d/home/.claude/plugins"
both_roles "HOME/.claude/plugins is a link" "$d"

d=$(fresh one-record link-claude)
mv "$d/home/.claude" "$d/home/.claude-real"
ln -s .claude-real "$d/home/.claude"
both_roles "HOME/.claude is a link" "$d"

d=$(fresh dev-root link-skills-lib)
mv "$d/home/.claude/skills/lib" "$d/home/.claude/skills/lib-real"
ln -s lib-real "$d/home/.claude/skills/lib"
falls_back "HOME/.claude/skills/lib is a link" "$d"

d=$(fresh dev-root link-skills)
mv "$d/home/.claude/skills" "$d/home/.claude/skills-real"
ln -s skills-real "$d/home/.claude/skills"
falls_back "HOME/.claude/skills is a link" "$d"

# HOME itself is a link (the fixture's record names the real folder).
d=$(fresh one-record link-home)
mv "$d/home" "$d/home-real"
ln -s home-real "$d/home"
sed -i "s|$d/home/|$d/home-real/|g" "$d/home-real/.claude/plugins/installed_plugins.json"
want="$d/home-real/.claude/plugins/cache/test-marketplace/ticket-auto-pipeline/1.0.0"
rc=$(two_user "$d" "$TMP/no-such-deployment.json" "")
expect "7: HOME is a link: no deployment file, the record answers" "$want|0|0" "$(answer "$d" "$rc")"
rc=$(two_user "$d" "$DEPLOY_W" "")
expect "7: HOME is a link: the worker's own lookup is unchanged" "$want|0|0" "$(answer "$d" "$rc")"
rc=$(two_user "$d" "$DEPLOY" "")
expect "7: HOME is a link: control gets no folder" "|1" "$(cat "$d/out")|$rc"

# A folder that others, or its group (the caller's own too), may write.
for sub in "" ".claude" ".claude/plugins"; do
  d=$(fresh one-record "other-write-$(printf '%s' "${sub:-home}" | tr '/.' '--')")
  chmod o+w "$d/home/$sub"
  both_roles "others may write HOME/${sub}" "$d"
  chmod o-w "$d/home/$sub"
  chmod g+w "$d/home/$sub"
  both_roles "the caller's own group may write HOME/${sub}" "$d"
done
for sub in ".claude/skills" ".claude/skills/lib"; do
  d=$(fresh dev-root "other-write-$(printf '%s' "$sub" | tr '/.' '--')")
  chmod o+w "$d/home/$sub"
  falls_back "others may write HOME/${sub}" "$d"
done

# The record and the pointer themselves.
d=$(fresh one-record record-mode)
chmod o+w "$d/home/.claude/plugins/installed_plugins.json"
both_roles "others may write the record" "$d"
# The record by mode: 0660 is refused, also for the caller's own group (with
# an access control list that bit is the list's mask); 0640 and 0600 pass.
chmod 660 "$d/home/.claude/plugins/installed_plugins.json"
both_roles "the record is 0660" "$d"
for m in 640 600 644; do
  chmod "$m" "$d/home/.claude/plugins/installed_plugins.json"
  rc=$(two_user "$d" "$DEPLOY" "")
  expect "7: the record is 0$m: control reads it" "$(case_field "$d" EXPECT)|0|0" "$(answer "$d" "$rc")"
done
d=$(fresh dev-root marker-mode)
chmod o+w "$d/home/.claude/skills/lib/.plugin-root"
falls_back "others may write the pointer" "$d"

# The answered folder: every folder above it, and its plugin.json.
d=$(fresh one-record answer-parent)
chmod o+w "$d/home/.claude/plugins/cache/test-marketplace"
both_roles "others may write a folder above the recorded plugin folder (a rename)" "$d"
d=$(fresh dev-root answer-dev-parent)
chmod o+w "$d/dev"
falls_back "others may write the folder that holds the development root" "$d"
d=$(fresh dev-root-sibling answer-sibling-parent)
chmod g+w "$d/dev"
rc=$(two_user "$d" "$DEPLOY" "")
expect "7: its group may write the folder that holds the sibling plugin: no folder" "|1" "$(cat "$d/out")|$rc"
d=$(fresh planner-pointer answer-planner-parent)
chmod o+w "$d/dev"
falls_back "others may write the folder the planner's pointer names" "$d"
d=$(fresh one-record answer-manifest-link)
p="$(case_field "$d" EXPECT)/.claude-plugin"
mv "$p/plugin.json" "$p/real.json"
ln -s real.json "$p/plugin.json"
both_roles "the answered folder's plugin.json is a link" "$d"
d=$(fresh one-record answer-manifest-dir-link)
p="$(case_field "$d" EXPECT)"
mv "$p/.claude-plugin" "$p/.real"
ln -s .real "$p/.claude-plugin"
both_roles "the answered folder's .claude-plugin is a link" "$d"
d=$(fresh one-record answer-folder-link)
p="$(case_field "$d" EXPECT)"
mv "$p" "$p-real"
ln -s "${p##*/}-real" "$p"
both_roles "the answered folder is a link" "$d"

# A path with a `..` part is not walked, and the walk starts at / when the
# file is not below the start folder.
d=$(fresh dev-root dotdot)
printf '%s\n' "$d/dev/../dev/checkout-of-pipeline" >"$d/home/.claude/skills/lib/.plugin-root"
rc=$(two_user "$d" "$TMP/no-such-deployment.json" "")
expect "7: a pointer with a .. part: no deployment file, it answers" "$d/dev/../dev/checkout-of-pipeline|0|0" "$(answer "$d" "$rc")"
rc=$(two_user "$d" "$DEPLOY" "")
expect "7: a pointer with a .. part: control answers from the record" \
  "$d/home/.claude/plugins/cache/test-marketplace/ticket-auto-pipeline/1.0.0|0" "$(cat "$d/out")|$rc"
d=$(fresh one-record top-elsewhere)
mkdir -p "$TMP/top-elsewhere-start"
chmod o+w "$TMP"
rc=$(two_user "$d" "$DEPLOY" "" "" "$TMP/top-elsewhere-start")
chmod o-w "$TMP"
expect "7: a file outside the start folder is walked from /: a folder others may write refuses it" "|1" "$(cat "$d/out")|$rc"

echo "--- 8: zsh ---"
# An agent's shell may be zsh, where `path` is tied to PATH: a function that
# names a local variable `path` loses every program. No function here does.
n=$(grep -cE '^[[:space:]]*(local|read)[[:space:]].*[[:space:]]path([[:space:]=;]|$)' "$PR") || true
expect "8: no function has a local or read variable named path" "0" "$n"
if command -v zsh >/dev/null 2>&1; then
  d=$(fresh one-record zsh)
  want="$(case_field "$d" EXPECT)"
  zsh_case() { # <deployment file> <uid> <code>
    # shellcheck disable=SC2016
    run_case "$d" zsh -f -c 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; _PLUGIN_ROOT_UID="$3"; _PLUGIN_ROOT_TOP="$4"; eval "$5"' \
      _ "$PR" "$1" "$2" "$TMP" "$3" # trust-ok: the code is this test's own text
  }
  rc=$(zsh_case "$TMP/no-such-deployment.json" "" 'plugin_root ticket-auto-pipeline')
  expect "8: zsh, no deployment file" "$want|0|0" "$(answer "$d" "$rc")"
  rc=$(zsh_case "$DEPLOY" "" 'plugin_root ticket-auto-pipeline')
  expect "8: zsh, control, files only it can change" "$want|0|0" "$(answer "$d" "$rc")"
  rc=$(zsh_case "$DEPLOY_W" "" 'plugin_root ticket-auto-pipeline')
  expect "8: zsh, the worker" "$want|0|0" "$(answer "$d" "$rc")"
  rc=$(zsh_case "$DEPLOY" "" '_plugin_root_role; print -r -- "$_PLUGIN_ROOT_ROLE"; plugin_root_records | wc -l | tr -d " "')
  expect "8: zsh, the role and the records" "control"$'\n'"1|0" "$(cat "$d/out")|$rc"
  rc=$(zsh_case "$DEPLOY" "$OTHER_UID" 'plugin_root ticket-auto-pipeline')
  expect "8: zsh, control, another user's files: no folder" "|1" "$(cat "$d/out")|$rc"
  chmod g+w "$d/home/.claude"
  rc=$(zsh_case "$DEPLOY" "" 'plugin_root ticket-auto-pipeline')
  expect "8: zsh, control, a folder its group may write: no folder" "|1" "$(cat "$d/out")|$rc"
else
  echo "  note: zsh not installed; its cases are not run"
fi

echo
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
