#!/usr/bin/env bash
# test-fleet-script-root-build.sh — bin/fleet-script-root-build.sh, the
# operator's script that builds the folder FLEET_SCRIPT_ROOT names.
#
# Shown here:
#   1. a build from this checkout's pipeline holds every file control reads
#      (fleetd's own start-up check accepts it), the board drivers, the agent
#      files and the Playwright definition, and none of the sync hook's own
#      bookkeeping; no link, no group or other write bit;
#   2. it equals what the pipeline's sync hook writes, file for file, plus the
#      five additions (no second copy list that could fall behind);
#   3. nothing outside the target is written (the caller's home folder, the
#      target's parent, the source);
#   4. every refusal, and that a refusal creates nothing;
#   5. a source that lacks a file control reads is exit 1 and names the file;
#      a source older than requires.tsv allows is refused before anything is
#      written; a source with files the hook could not copy is exit 1 and
#      names one; fleetd refuses a root with no pipeline-version, or an old one;
#   6. with no --from: the sibling checkout, else the install record, else a
#      refusal.
#
# Not a protection: one Linux user. The test shows what the script copies and
# where it refuses to write, not who can write the folder afterwards.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLEET="$(cd "$HERE/../.." && pwd)"
PIPELINE="$(cd "$FLEET/../ticket-auto-pipeline" 2>/dev/null && pwd)" || PIPELINE=""
BUILD="$FLEET/bin/fleet-script-root-build.sh"

fails=0
fail() {
  echo "FAIL: $*"
  fails=$((fails + 1))
}

if [ -z "$PIPELINE" ] || [ ! -f "$PIPELINE/hooks/lib-sync.sh" ]; then
  echo "SKIP: no ticket-auto-pipeline checkout beside fleet-controller"
  exit 0
fi

WORK="$(mktemp -d)"
WORK="$(cd -P "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/out"

# build [NAME=value...] -- <args>: the script in a cleared environment.
build() {
  local -a names=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    names+=("$1")
    shift
  done
  shift
  env -i PATH="$PATH" HOME="$WORK/home" LANG=C TICKET_TMP_DIR="$WORK/scratch" "${names[@]}" \
    bash "$BUILD" "$@" >"$WORK/stdout" 2>"$WORK/stderr" </dev/null
}

listing() {
  (cd "$1" && find . -mindepth 1 | LC_ALL=C sort)
}

# ── 1. A build from the checkout ─────────────────────────────────────────────
before=$fails
ROOT="$WORK/out/root"
src_before="$(listing "$PIPELINE" | cksum)"
build -- --from "$PIPELINE" "$ROOT"
rc=$?
[ "$rc" -eq 0 ] || fail "build: exit $rc: $(cat "$WORK/stderr")"
grep -q 'Not a protection' "$WORK/stdout" || fail "build: the output does not say it is not a protection"
grep -q 'again after each pipeline update' "$WORK/stdout" || fail "build: the output does not say to build again after an update"
for f in lib/events.sh lib/board-drivers/linear.sh lib/board-drivers/recorder.sh ticket-flow/flow.sh \
  ticket-flow/workflow.json ticket-flow/dispatch-table.json ticket-detect-resume/detect-resume.sh \
  ticket-create/create.sh agents/ticket-implement-agent.md mcp/playwright.json; do
  [ -f "$ROOT/$f" ] || fail "build: $f is not in the root"
done
missing="$(python3 "$FLEET/fleetd/script_root.py" check "$ROOT")" || fail "build: fleetd's check finds missing files: $missing"
out="$(env -i PATH="$PATH" HOME="$WORK/home" FLEET_SCRIPT_ROOT="$ROOT" python3 "$FLEET/fleetd/helper.py" script-root)"
[ -z "$out" ] || fail "build: fleetd would refuse the built root: $out"
[ -z "$(find "$ROOT" -name '.plugin-root' -o -name '.sync-*.json' -o -name '.build-home')" ] || fail "build: the hook's bookkeeping or the staging folder is left in the root"
[ -z "$(find "$ROOT" -type l)" ] || fail "build: a symbolic link is in the root"
[ -z "$(find "$ROOT" ! -type d ! -type f)" ] || fail "build: something that is no folder and no regular file is in the root"
[ -z "$(find "$ROOT" -perm /022)" ] || fail "build: a group or other write bit is left: $(find "$ROOT" -perm /022 | head -3)"
[ -x "$ROOT/ticket-flow/flow.sh" ] || [ ! -x "$PIPELINE/skills/ticket-flow/flow.sh" ] || fail "build: flow.sh lost its execute bit"
src_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PIPELINE/.claude-plugin/plugin.json" | head -1)"
[ "$(cat "$ROOT/pipeline-version" 2>/dev/null)" = "$src_version" ] || fail "build: pipeline-version does not hold the source's version $src_version"
[ "$fails" -eq "$before" ] && echo "PASS: a build holds every file control reads and nothing of the hook's bookkeeping"

# ── 2. The same files as the pipeline's own sync hook, plus four additions ───
before=$fails
mkdir -p "$WORK/hookhome"
env -i PATH="$PATH" HOME="$WORK/hookhome" CLAUDE_PLUGIN_ROOT="$PIPELINE" TICKET_LIB_SYNC_FORCE=1 \
  bash "$PIPELINE/hooks/lib-sync.sh" >/dev/null 2>&1 </dev/null
HOOK="$WORK/hookhome/.claude/skills"
if [ ! -d "$HOOK/lib" ]; then
  fail "hook: the pipeline's sync hook wrote nothing (the comparison cannot run)"
else
  want="$( (
    cd "$HOOK" && find . -type f ! -name '.plugin-root' ! -name '.sync-*.json'
    cd "$PIPELINE" && find ./lib/board-drivers -type f
    cd "$PIPELINE" && find ./agents -maxdepth 1 -type f -name '*.md'
    echo ./mcp/playwright.json
    echo ./ticket-retro/templates/auto-retro-finding.md
    echo ./pipeline-version
  ) | LC_ALL=C sort -u)"
  got="$(cd "$ROOT" && find . -type f | LC_ALL=C sort)"
  if [ "$want" != "$got" ]; then
    fail "hook: the root's files are not the hook's files plus board-drivers, agents, mcp, the issue template and pipeline-version (< hook, > root):"
    diff <(printf '%s\n' "$want") <(printf '%s\n' "$got") | head -20
  fi
  differ=0
  while IFS= read -r f; do
    [ -f "$HOOK/$f" ] || continue
    cmp -s "$HOOK/$f" "$ROOT/$f" || differ=$((differ + 1))
  done <<<"$got"
  [ "$differ" -eq 0 ] || fail "hook: $differ file(s) differ in content from the hook's copy"
  cmp -s "$PIPELINE/lib/board-drivers/linear.sh" "$ROOT/lib/board-drivers/linear.sh" || fail "hook: board-drivers/linear.sh differs from the source"
  cmp -s "$PIPELINE/mcp/playwright.json" "$ROOT/mcp/playwright.json" || fail "hook: mcp/playwright.json differs from the source"
fi
[ "$fails" -eq "$before" ] && echo "PASS: the root is the sync hook's own output plus lib/board-drivers, agents, mcp/playwright.json, the post-mortem's issue template and pipeline-version"

# ── 3. Nothing outside the target ────────────────────────────────────────────
before=$fails
[ -z "$(listing "$WORK/home")" ] || fail "outside: the caller's home folder was written: $(listing "$WORK/home" | head -3)"
[ "$(listing "$WORK/out")" = "$(cd "$WORK/out" && find ./root | LC_ALL=C sort)" ] || fail "outside: the target's parent holds something besides the target"
[ ! -e "$WORK/scratch" ] || fail "outside: the scratch folder was made"
[ "$(listing "$PIPELINE" | cksum)" = "$src_before" ] || fail "outside: the source folder's file list changed"
[ "$fails" -eq "$before" ] && echo "PASS: nothing is written outside the target"

# ── 4. Refusals ──────────────────────────────────────────────────────────────
before=$fails
# refused <label> <text in stderr> <path that must not exist afterwards|-> [NAME=value...] -- <args>
refused() {
  local label="$1" text="$2" absent="$3" rc
  shift 3
  build "$@"
  rc=$?
  [ "$rc" -eq 1 ] || fail "refusal, $label: exit $rc, wanted 1 ($(head -1 "$WORK/stderr"))"
  grep -qF -- "$text" "$WORK/stderr" || fail "refusal, $label: stderr does not say '$text': $(head -1 "$WORK/stderr")"
  [ "$absent" = "-" ] || [ ! -e "$absent" ] || fail "refusal, $label: $absent was created"
}
mkdir -p "$WORK/zone/repos" "$WORK/zone/exchange" "$WORK/zone/logs" "$WORK/home/.claude/skills" "$WORK/full" "$WORK/real"
echo x >"$WORK/full/file"
echo x >"$WORK/afile"
ln -s "$WORK/real" "$WORK/link"
refused "relative target" "must be an absolute path" "-" -- --from "$PIPELINE" relative/root
refused "target /" "must not be /" "-" -- --from "$PIPELINE" /
refused "parent missing" "parent folder does not exist" "$WORK/nowhere" -- --from "$PIPELINE" "$WORK/nowhere/root"
refused "target is a file" "exists and is not a folder" "-" -- --from "$PIPELINE" "$WORK/afile"
refused "target not empty" "exists and is not empty" "-" -- --from "$PIPELINE" "$WORK/full"
[ "$(listing "$WORK/full")" = "./file" ] || fail "refusal, target not empty: the folder was changed"
refused "target is a link" "reached through a symbolic link" "-" -- --from "$PIPELINE" "$WORK/link"
refused "under a linked parent" "reached through a symbolic link" "$WORK/real/root" -- --from "$PIPELINE" "$WORK/link/root"
# A path that is not plain has its own words (not the link message).
refused "target with .." "must be a plain absolute path" "$WORK/out/dots" -- --from "$PIPELINE" "$WORK/out/../out/dots"
refused "target with //" "must be a plain absolute path" "$WORK/out/slashes" -- --from "$PIPELINE" "$WORK/out//slashes"
refused "target with /./" "must be a plain absolute path" "$WORK/out/dot" -- --from "$PIPELINE" "$WORK/out/./dot"
! grep -q 'symbolic link' "$WORK/stderr" || fail "refusal, target with /./: the message speaks of a symbolic link"
# A zone folder that does not exist yet is still the zone (compared by path).
mkdir -p "$WORK/newhome"
refused "the home .claude folder, not there yet" "inside the home .claude folder" "$WORK/newhome/.claude" HOME="$WORK/newhome" -- --from "$PIPELINE" "$WORK/newhome/.claude"
refused "a REPOS_ROOT that is not there yet" "inside REPOS_ROOT" "$WORK/zone/later" REPOS_ROOT="$WORK/zone/later" -- --from "$PIPELINE" "$WORK/zone/later"
refused "the home skills folder" "inside the home .claude folder" "-" -- --from "$PIPELINE" "$WORK/home/.claude/skills"
refused "inside the home .claude folder" "inside the home .claude folder" "$WORK/home/.claude/root" -- --from "$PIPELINE" "$WORK/home/.claude/root"
refused "inside REPOS_ROOT" "inside REPOS_ROOT" "$WORK/zone/repos/root" REPOS_ROOT="$WORK/zone/repos" -- --from "$PIPELINE" "$WORK/zone/repos/root"
refused "inside the exchange directory" "inside the worker exchange directory" "$WORK/zone/exchange/root" FLEET_WORKER_EXCHANGE_DIR="$WORK/zone/exchange" -- --from "$PIPELINE" "$WORK/zone/exchange/root"
refused "inside the log directory" "inside the pipeline log directory" "$WORK/zone/logs/root" FLEET_PIPELINE_LOG_DIR="$WORK/zone/logs" -- --from "$PIPELINE" "$WORK/zone/logs/root"
mkdir -p "$WORK/scratchzone"
refused "inside the scratch folder" "inside the pipeline's scratch folder" "$WORK/scratchzone/root" TICKET_TMP_DIR="$WORK/scratchzone" -- --from "$PIPELINE" "$WORK/scratchzone/root"
rmdir "$WORK/scratchzone"
refused "inside the source" "inside the source folder" "$PIPELINE/.script-root-test" -- --from "$PIPELINE" "$PIPELINE/.script-root-test"
refused "inside fleet-controller" "inside fleet-controller's own folder" "$FLEET/.script-root-test" -- --from "$PIPELINE" "$FLEET/.script-root-test"
refused "source is no pipeline folder" "not a ticket-auto-pipeline plugin folder" "$WORK/out/r2" -- --from "$FLEET" "$WORK/out/r2"
refused "source missing" "cannot be entered" "$WORK/out/r2" -- --from "$WORK/nowhere" "$WORK/out/r2"
# A zone that only starts with the same name is not the zone.
build REPOS_ROOT="$WORK/zone/rep" -- --from "$PIPELINE" "$WORK/zone/repos/ok"
[ $? -eq 0 ] || fail "refusal: a REPOS_ROOT whose name only starts the same refused the build: $(head -1 "$WORK/stderr")"
for args in "" "--from" "--from $PIPELINE" "--from $PIPELINE a b" "--other $WORK/out/r3"; do
  # shellcheck disable=SC2086
  build -- $args
  [ $? -eq 2 ] || fail "usage: '$args' is not exit 2"
done
# One trailing slash is allowed (the refusal's own words).
build -- --from "$PIPELINE" "$WORK/out/slash/"
[ $? -eq 0 ] && [ -f "$WORK/out/slash/pipeline-version" ] || fail "a target with one trailing slash was not built: $(head -1 "$WORK/stderr")"
refused "target with two trailing slashes" "must be a plain absolute path" "$WORK/out/slash2" -- --from "$PIPELINE" "$WORK/out/slash2//"
# An empty folder that exists is built into.
mkdir "$WORK/out/empty"
build -- --from "$PIPELINE" "$WORK/out/empty"
[ $? -eq 0 ] && [ -f "$WORK/out/empty/lib/events.sh" ] || fail "an empty existing target was not built into: $(head -1 "$WORK/stderr")"
# A second run on the built root changes nothing.
sum_before="$(cd "$ROOT" && find . -type f -exec cksum {} + | LC_ALL=C sort | cksum)"
refused "built root again" "exists and is not empty" "-" -- --from "$PIPELINE" "$ROOT"
[ "$(cd "$ROOT" && find . -type f -exec cksum {} + | LC_ALL=C sort | cksum)" = "$sum_before" ] || fail "refusal, built root again: the root was changed"
[ "$fails" -eq "$before" ] && echo "PASS: every refusal is exit 1 with its reason and creates nothing; usage errors are exit 2"

# ── 5. A source that lacks a file control reads ──────────────────────────────
before=$fails
SHORT="$WORK/short-pipeline"
mkdir -p "$SHORT"
cp -R "$PIPELINE/.claude-plugin" "$PIPELINE/hooks" "$PIPELINE/lib" "$PIPELINE/skills" "$PIPELINE/agents" "$PIPELINE/mcp" "$SHORT/"
cp "$PIPELINE"/*.md "$SHORT/" 2>/dev/null
rm -f "$SHORT/lib/epic-branch.sh" "$SHORT/lib/board-drivers/linear.sh"
build -- --from "$SHORT" "$WORK/out/short"
rc=$?
[ "$rc" -eq 1 ] || fail "short source: exit $rc, wanted 1"
grep -q 'lacks files control reads' "$WORK/stderr" || fail "short source: stderr does not say files are missing"
grep -qx '  lib/epic-branch.sh' "$WORK/stderr" || fail "short source: lib/epic-branch.sh is not named"
grep -qx '  lib/board-drivers/linear.sh' "$WORK/stderr" || fail "short source: lib/board-drivers/linear.sh is not named"
! grep -q 'Set FLEET_SCRIPT_ROOT' "$WORK/stdout" || fail "short source: the output still says to use the folder"
out="$(env -i PATH="$PATH" HOME="$WORK/home" FLEET_SCRIPT_ROOT="$WORK/out/short" python3 "$FLEET/fleetd/helper.py" script-root)"
case "$out" in
SCRIPT_ROOT_INCOMPLETE*lib/epic-branch.sh*) ;;
*) fail "short source: fleetd would not refuse that folder: $out" ;;
esac
[ "$fails" -eq "$before" ] && echo "PASS: a source that lacks a file control reads is exit 1 and names it; fleetd refuses that folder too"

# ── 5b. A source older than requires.tsv allows ──────────────────────────────
before=$fails
minimum="$(python3 -B "$FLEET/fleetd/script_root.py" minimum)"
[ "$minimum" = "$(awk -F'\t' '$1 == "ticket-auto-pipeline" {v = $2} END {print v}' "$FLEET/requires.tsv")" ] && [ -n "$minimum" ] ||
  fail "old source: the minimum '$minimum' is not the ticket-auto-pipeline line of requires.tsv"
OLD="$WORK/old-pipeline"
mkdir -p "$OLD"
cp -R "$PIPELINE/.claude-plugin" "$PIPELINE/hooks" "$PIPELINE/lib" "$PIPELINE/skills" "$PIPELINE/agents" "$PIPELINE/mcp" "$OLD/"
# One patch below the minimum, and a version text sort puts above it.
for old in "${minimum%.*}.$((${minimum##*.} - 1))" "0.99.9"; do
  case "$old" in *.-1) old="0.0.1" ;; esac
  sed -i.bak "s/\"version\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\"version\": \"$old\"/" "$OLD/.claude-plugin/plugin.json"
  refused "old source $old" "needs $minimum or later" "$WORK/out/old" -- --from "$OLD" "$WORK/out/old"
done
# A version that is not three numbers is refused before anything is written.
for old in "1.2" "${minimum%.*}" "9.9.9.9" "v9.9.9" "9.9.x"; do
  sed -i.bak "s/\"version\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\"version\": \"$old\"/" "$OLD/.claude-plugin/plugin.json"
  refused "source version $old" "not three numbers" "$WORK/out/old" -- --from "$OLD" "$WORK/out/old"
done
sed -i.bak "s/\"version\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\"version\": \"$minimum\"/" "$OLD/.claude-plugin/plugin.json"
build -- --from "$OLD" "$WORK/out/atmin"
[ $? -eq 0 ] || fail "old source: a source at the minimum itself was refused: $(head -1 "$WORK/stderr")"
# fleetd refuses a root that does not say its version, or says an old one.
AGED="$WORK/out/atmin"
gate() {
  env -i PATH="$PATH" HOME="$WORK/home" FLEET_SCRIPT_ROOT="$AGED" "$@" python3 -B "$FLEET/fleetd/helper.py" script-root
}
[ -z "$(gate)" ] || fail "old root: fleetd refuses a root built at the minimum: $(gate)"
echo "0.99.9" >"$AGED/pipeline-version"
case "$(gate)" in
SCRIPT_ROOT_INCOMPLETE*pipeline-version*0.99.9*"$minimum"*) ;;
*) fail "old root: fleetd does not refuse a root built from 0.99.9: $(gate)" ;;
esac
echo "not a version" >"$AGED/pipeline-version"
case "$(gate)" in
SCRIPT_ROOT_INCOMPLETE*pipeline-version*) ;;
*) fail "old root: fleetd does not refuse a pipeline-version that holds no version: $(gate)" ;;
esac
rm -f "$AGED/pipeline-version"
case "$(gate)" in
SCRIPT_ROOT_INCOMPLETE*pipeline-version*) ;;
*) fail "old root: fleetd does not refuse a root with no pipeline-version: $(gate)" ;;
esac
echo "$minimum" >"$AGED/pipeline-version"
# A dispatch table that is not JSON, and driver names.
cp "$AGED/ticket-flow/dispatch-table.json" "$WORK/table.keep"
echo '{ not json' >"$AGED/ticket-flow/dispatch-table.json"
case "$(gate)" in
SCRIPT_ROOT_INCOMPLETE*"ticket-flow/dispatch-table.json (not valid JSON)"*) ;;
*) fail "table: fleetd does not refuse a dispatch table that is not JSON: $(gate)" ;;
esac
for text in '[]' '"x"' '{}' '{"steps": []}'; do
  printf '%s\n' "$text" >"$AGED/ticket-flow/dispatch-table.json"
  case "$(gate)" in
  SCRIPT_ROOT_INCOMPLETE*"ticket-flow/dispatch-table.json (valid JSON, but not a dispatch table"*) ;;
  *) fail "table: fleetd does not refuse a dispatch table that is $text: $(gate)" ;;
  esac
done
cp "$WORK/table.keep" "$AGED/ticket-flow/dispatch-table.json"
[ -z "$(gate)" ] || fail "table: the real table is refused after it was put back: $(gate)"
[ -z "$(gate FLEET_BOARD_DRIVERS=)" ] || fail "drivers: an empty FLEET_BOARD_DRIVERS is refused on a whole root: $(gate FLEET_BOARD_DRIVERS=)"
mv "$AGED/lib/board-drivers/linear.sh" "$WORK/linear.keep"
case "$(gate FLEET_BOARD_DRIVERS=)" in
SCRIPT_ROOT_INCOMPLETE*lib/board-drivers/linear.sh*) ;;
*) fail "drivers: an empty FLEET_BOARD_DRIVERS does not need linear.sh (outbox-drain.sh reads it as linear): $(gate FLEET_BOARD_DRIVERS=)" ;;
esac
[ -z "$(gate FLEET_BOARD_DRIVERS=recorder)" ] || fail "drivers: recorder alone needs linear.sh: $(gate FLEET_BOARD_DRIVERS=recorder)"
# A value that is not empty and yields no name is no driver, as in
# outbox-drain.sh (its default is for an empty value only) and in pusher.py.
[ -z "$(gate "FLEET_BOARD_DRIVERS= , ")" ] || fail "drivers: ' , ' asks for a driver file: $(gate "FLEET_BOARD_DRIVERS= , ")"
mv "$WORK/linear.keep" "$AGED/lib/board-drivers/linear.sh"
out="$(gate FLEET_BOARD_DRIVERS=linear,../evil)"
case "$out" in
SCRIPT_ROOT_INCOMPLETE*FLEET_BOARD_DRIVERS*"not a plain name"*) ;;
*) fail "drivers: a driver name that is not a plain name is not refused: $out" ;;
esac
case "$out" in *evil*) fail "drivers: the refusal prints the setting's value: $out" ;; esac
# No minimum that can be read: the build and fleetd both refuse (never a
# pass). An installed fleet-controller copy whose requires.tsv is gone, has
# no pipeline line, or holds a version that is not three numbers.
NOMIN="$WORK/nomin/fleet-controller"
mkdir -p "$NOMIN"
cp -R "$FLEET/bin" "$FLEET/lib" "$FLEET/fleetd" "$FLEET/.claude-plugin" "$NOMIN/"
rm -rf "$NOMIN/lib/tests" "$NOMIN/fleetd/tests"
nomin=0
for text in "-" "# nothing" "ticket-auto-pipeline	1.2" "other-plugin	1.0.0"; do
  rm -f "$NOMIN/requires.tsv"
  [ "$text" = "-" ] || printf '%s\n' "$text" >"$NOMIN/requires.tsv"
  env -i PATH="$PATH" HOME="$WORK/home" LANG=C TICKET_TMP_DIR="$WORK/scratch" \
    bash "$NOMIN/bin/fleet-script-root-build.sh" --from "$PIPELINE" "$WORK/out/nomin" >"$WORK/stdout" 2>"$WORK/stderr" </dev/null
  rc=$?
  [ "$rc" -eq 1 ] && grep -q 'requires.tsv (it names no ticket-auto-pipeline minimum' "$WORK/stderr" ||
    fail "no minimum ($text): the build is not refused with the reason (rc=$rc): $(head -1 "$WORK/stderr")"
  [ ! -e "$WORK/out/nomin" ] || fail "no minimum ($text): the target was created"
  out="$(env -i PATH="$PATH" HOME="$WORK/home" FLEET_SCRIPT_ROOT="$AGED" python3 -B "$NOMIN/fleetd/helper.py" script-root)"
  case "$out" in
  SCRIPT_ROOT_INCOMPLETE*"requires.tsv (it names no ticket-auto-pipeline minimum"*) ;;
  *) fail "no minimum ($text): fleetd accepts a root whose age it cannot tell: $out" ;;
  esac
  nomin=$((nomin + 1))
done
[ "$nomin" -eq 4 ] || fail "no minimum: $nomin of 4 cases ran"
[ "$fails" -eq "$before" ] && echo "PASS: an older source, a version that is not three numbers and a missing minimum are refused before anything is written; fleetd refuses an old or unmarked root, an unknown minimum, a table that is not a dispatch table and a driver name that is not plain"

# ── 5c. A source with files the hook cannot copy ─────────────────────────────
before=$fails
if [ "$(id -u)" -eq 0 ]; then
  echo "NOTE: run as root, which reads every file: the unreadable-source case was not run"
else
  chmod 000 "$OLD/lib/fence-check.sh" "$OLD/lib/ticket-tmp.sh" "$OLD/lib/plugin-cache.sh"
  build -- --from "$OLD" "$WORK/out/half"
  rc=$?
  chmod 644 "$OLD/lib/fence-check.sh" "$OLD/lib/ticket-tmp.sh" "$OLD/lib/plugin-cache.sh"
  [ "$rc" -eq 1 ] || fail "half copy: exit $rc, wanted 1"
  grep -q 'the copy is not whole' "$WORK/stderr" || fail "half copy: stderr does not say the copy is not whole: $(head -1 "$WORK/stderr")"
  grep -Eq 'lib/(fence-check|ticket-tmp|plugin-cache)\.sh' "$WORK/stderr" || fail "half copy: no file is named: $(head -1 "$WORK/stderr")"
  ! grep -q '^Built' "$WORK/stdout" || fail "half copy: the output says Built"
  # The leftover is not a root: pipeline-version is written last.
  [ -d "$WORK/out/half" ] || fail "half copy: no leftover folder to look at (the case shows nothing)"
  [ ! -e "$WORK/out/half/pipeline-version" ] || fail "half copy: the leftover holds pipeline-version"
  left="$(python3 -B "$FLEET/fleetd/script_root.py" check "$WORK/out/half")" && fail "half copy: fleetd's check accepts the leftover"
  grep -q '^pipeline-version ' <<<"$left" || fail "half copy: the check does not name pipeline-version: $left"
  out="$(env -i PATH="$PATH" HOME="$WORK/home" FLEET_SCRIPT_ROOT="$WORK/out/half" python3 -B "$FLEET/fleetd/helper.py" script-root)"
  case "$out" in
  SCRIPT_ROOT_INCOMPLETE*) ;;
  *) fail "half copy: fleetd would start on the leftover: $out" ;;
  esac
  # A file of ticket-flow with other bytes in the target cannot be made
  # through the hook; a file missing from a folder this script copies can.
  chmod 000 "$OLD/skills/ticket-flow/flow.sh"
  build -- --from "$OLD" "$WORK/out/half2"
  rc=$?
  chmod 755 "$OLD/skills/ticket-flow/flow.sh"
  [ "$rc" -eq 1 ] && grep -q 'ticket-flow/flow.sh' "$WORK/stderr" || fail "half copy: an unreadable ticket-flow/flow.sh is not exit 1 with its name (rc=$rc): $(head -1 "$WORK/stderr")"
  [ ! -e "$WORK/out/half2/pipeline-version" ] || fail "half copy: the second leftover holds pipeline-version"
fi
[ "$fails" -eq "$before" ] && echo "PASS: a source the hook could not copy whole is exit 1 with a file named, never Built"

# ── 6. With no --from ────────────────────────────────────────────────────────
before=$fails
# The sibling checkout (this repository's layout).
build -- "$WORK/out/sibling"
[ $? -eq 0 ] && cmp -s "$PIPELINE/lib/events.sh" "$WORK/out/sibling/lib/events.sh" || fail "no --from, checkout: the sibling pipeline was not used: $(head -1 "$WORK/stderr")"
# An installed fleet-controller: no sibling. Nothing recorded: a refusal.
INST="$WORK/inst/cache/mkt/fleet-controller/9.9.9"
mkdir -p "$INST"
cp -R "$FLEET/bin" "$FLEET/lib" "$FLEET/fleetd" "$FLEET/.claude-plugin" "$FLEET/requires.tsv" "$INST/"
find "$INST" -name '__pycache__' -prune -exec rm -rf {} +
rm -rf "$INST/lib/tests" "$INST/fleetd/tests"
env -i PATH="$PATH" HOME="$WORK/home" LANG=C bash "$INST/bin/fleet-script-root-build.sh" "$WORK/out/none" >"$WORK/stdout" 2>"$WORK/stderr" </dev/null
[ $? -eq 1 ] && grep -q 'name it with --from' "$WORK/stderr" || fail "no --from, nothing installed: not refused with the --from hint: $(head -1 "$WORK/stderr")"
[ ! -e "$WORK/out/none" ] || fail "no --from, nothing installed: the target was created"
# The install record names a pipeline folder.
H2="$WORK/home2"
PINST="$H2/.claude/plugins/cache/mkt/ticket-auto-pipeline/1.2.3"
mkdir -p "$PINST" "$H2/.claude/plugins/cache/mkt/fleet-controller"
cp -R "$SHORT/." "$PINST/"
cp "$PIPELINE/lib/epic-branch.sh" "$PINST/lib/"
cp "$PIPELINE/lib/board-drivers/linear.sh" "$PINST/lib/board-drivers/"
cp -R "$INST" "$H2/.claude/plugins/cache/mkt/fleet-controller/9.9.9"
cat >"$H2/.claude/plugins/installed_plugins.json" <<EOF
{"version": 2, "plugins": {
  "ticket-auto-pipeline@mkt": [{"installPath": "$PINST", "version": "1.2.3", "lastUpdated": "2026-12-10T00:00:00Z"}],
  "fleet-controller@mkt": [{"installPath": "$H2/.claude/plugins/cache/mkt/fleet-controller/9.9.9", "version": "9.9.9", "lastUpdated": "2026-12-10T00:00:00Z"}]}}
EOF
if command -v jq >/dev/null 2>&1; then
  env -i PATH="$PATH" HOME="$H2" LANG=C bash "$H2/.claude/plugins/cache/mkt/fleet-controller/9.9.9/bin/fleet-script-root-build.sh" "$WORK/out/recorded" >"$WORK/stdout" 2>"$WORK/stderr" </dev/null
  [ $? -eq 0 ] && [ -f "$WORK/out/recorded/lib/board-drivers/linear.sh" ] || fail "no --from, install record: not built from the recorded pipeline: $(head -1 "$WORK/stderr")"
  [ ! -e "$H2/.claude/skills" ] || fail "no --from, install record: the home skills folder was written"
  [ -z "$(find "$H2/.claude/plugins/cache/mkt/fleet-controller" -name '__pycache__')" ] || fail "no --from, install record: the build wrote __pycache__ into the installed fleet-controller"
else
  echo "NOTE: no jq, the install-record case was not run"
fi
[ "$fails" -eq "$before" ] && echo "PASS: with no --from the sibling checkout or the install record's pipeline is used, else a refusal"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
