#!/usr/bin/env bash
# test-worker-zone.sh — lib/worker-zone.sh and the scripts that write through
# it (two-user-split, slice P3b).
#
# With no deployment file every function is the plain command. With one, a
# copy of lib/ whose deployment path points into the sandbox runs against
# fleetd's real tool (fleet-controller/fleetd/zone_io.py), and links, FIFOs
# and hard links are planted where a worker could plant them.
#
# One Linux user runs this: "the worker" of the deployment file is a user id
# this user is not, so the files both sides write are the shared ones. The
# worker's own files are covered in fleetd/tests/test_zone_io.py.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-worker-zone.sh [filter]
set -eo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LIB="$(cd "$HERE/.." && pwd -P)"
FLEET="$(cd "$HERE/../../../fleet-controller" 2>/dev/null && pwd -P)" || FLEET=""
if [ -z "$FLEET" ] || ! command -v python3 >/dev/null 2>&1; then
  echo "skip: fleet-controller or python3 not found"
  exit 0
fi
PASS=0
FAIL=0
ok() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1))
  else
    echo "  FAIL $1: expected '$2', got '$3'"
    FAIL=$((FAIL + 1))
  fi
}

TOP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TOP"' EXIT
ID=$(id -u)

# The tool as production runs it, but for the file's place and owner.
mkdir -p "$TOP/etc"
cat >"$TOP/tool.py" <<PY
import sys
sys.path.insert(0, '$FLEET')
from fleetd import assurance, zone_io
open('$TOP/calls', 'a').write(sys.argv[1] + '\n')
sys.exit(zone_io.main(deployment=assurance.load(
    '$TOP/etc/deployment.json', owner_uid=$ID, top='$TOP/etc')))
PY
deployment() { # <worker uid>
  printf '{"version": 1, "two_user": true, "managed": true, "worker_uid": %s, "control_uid": %s, "workspace_gid": %s}\n' \
    "$1" "$ID" "$(id -g)" >"$TOP/etc/deployment.json"
  chmod 644 "$TOP/etc/deployment.json"
}
chmod 755 "$TOP/etc"

# A copy of the pipeline whose library looks for that file.
mkdir -p "$TOP/plugin/skills"
cp -R "$LIB" "$TOP/plugin/lib"
cp -R "$LIB/../skills/ticket-flow" "$TOP/plugin/skills/ticket-flow"
sed -i "s|^_WZ_DEPLOYMENT=.*|_WZ_DEPLOYMENT=$TOP/etc/deployment.json|" "$TOP/plugin/lib/worker-zone.sh"
ZLIB="$TOP/plugin/lib"

SECRET='control only'
fresh() { # a new worker folder and control folder
  rm -rf "$TOP/zone" "$TOP/control" "$TOP/calls"
  mkdir -p "$TOP/zone/logs" "$TOP/zone/repos/.ticket-auto" "$TOP/control"
  chmod 755 "$TOP/zone" "$TOP/zone/logs" "$TOP/zone/repos" "$TOP/zone/repos/.ticket-auto"
  chmod 700 "$TOP/control"
  printf '%s\n' "$SECRET" >"$TOP/control/secret"
  : >"$TOP/calls"
}
export FLEET_CONTROL_STATE_DIR="$TOP/control" FLEET_WORKER_EXCHANGE_DIR="$TOP/zone/exchange"
export FLEET_PIPELINE_LOG_DIR="$TOP/zone/logs" REPOS_ROOT="$TOP/zone/repos"
export FLEET_ZONE_TOOL="$TOP/tool.py" HOME="$TOP/home"
unset CLAUDE_SKILLS_LIB FLEET_GENERATION FLEET_WORKER_PID FLEET_SCRIPT_ROOT
mkdir -p "$HOME"

# in_lib <lib folder> <code> — run code with worker-zone.sh loaded.
in_lib() {
  (cd "$TOP/zone" && timeout 60 bash -c 'set -eo pipefail; L="$1"; source "$L/worker-zone.sh"; eval "$2"' _ "$1" "$2") # trust-ok: the code is this test's own text
}
z() { in_lib "$ZLIB" "$1"; }
rc() {
  local r=0
  "$@" >/dev/null 2>&1 || r=$?
  echo "$r"
}
secret_kept() { ok "$1: control's file is unchanged" "$SECRET" "$(cat "$TOP/control/secret")"; }

test_plain_is_the_command_it_replaces() {
  fresh
  local f="$TOP/zone/f" d="$TOP/zone"
  in_lib "$LIB" 'wz_append f "a|b \n %s"; wz_append f ""; wz_put p "x"; wz_put p "y"; wz_ensure e; wz_mkdir m/n; wz_copy p c; wz_new n one; wz_append_own f z; wz_stop s'
  ok "append writes the text as it is" 'a|b \n %s
-
z' "$(sed 's/^$/-/' "$f")"
  ok "put replaces" y "$(cat "$d/p")"
  ok "put leaves no temporary file" 0 "$(find "$d" -name '*.tmp.*' | wc -l)"
  ok "ensure, mkdir, stop" 0 "$(rc test -f "$d/e" -a -d "$d/m/n" -a -f "$d/s")"
  ok "copy" y "$(cat "$d/c")"
  ok "new refuses a taken name" 1 "$(rc in_lib "$LIB" 'wz_new n two')"
  ok "and keeps it" one "$(cat "$d/n")"
  in_lib "$LIB" 'wz_rm n p absent'
  ok "rm" 1 "$(rc test -e "$d/n")"
  ok "append to a missing folder fails as before" 1 "$(rc in_lib "$LIB" 'wz_append no/f x')"
  # A link is followed, as the plain command does.
  ln -s f "$d/link"
  in_lib "$LIB" 'wz_append link more'
  ok "a link is followed" more "$(tail -1 "$f")"
  ok "open gives the path itself" "plain/path" "$(in_lib "$LIB" 'wz_open lock plain/path; echo "$_WZ_PATH"')"
  ok "the tool was never started" "" "$(cat "$TOP/calls")"
  ok "a judged path is never taken from the environment" plain \
    "$(_WZ_DEPLOYMENT="$TOP/etc/deployment.json" _WZ_MODE=zone in_lib "$LIB" 'wz_on && echo zone || echo plain')"
}

test_plain_starts_no_process() {
  fresh
  : >"$TOP/zone/f"
  # With an empty PATH only builtins can run.
  ok "append, open and the judgement are builtins" "0 t" "$(
    in_lib "$LIB" 'PATH=/nonexistent; wz_append f t; wz_append_own f t; wz_open read f; read -r x <"$_WZ_PATH"; wz_close; wz_on || echo "0 $x"'
  )"
}

test_who_asks() {
  fresh
  deployment 4242
  ok "control" zone "$(z 'wz_on && echo zone || echo plain')"
  deployment "$ID"
  ok "the worker's own process" plain "$(z 'wz_on && echo zone || echo plain')"
  echo 'not json' >"$TOP/etc/deployment.json"
  ok "a file that says nothing" zone "$(z 'wz_on && echo zone || echo plain')"
  ok "adds to nothing" 4 "$(rc z 'wz_append logs/T-1-pipeline.log x')"
  printf '{"version": 1, "two_user": false, "managed": false}\n' >"$TOP/etc/deployment.json"
  ok "one user, but not root's word" zone "$(z 'wz_on && echo zone || echo plain')"
  rm -f "$TOP/etc/deployment.json"
  ln -s nowhere "$TOP/etc/deployment.json"
  ok "a dangling link is a file" zone "$(z 'wz_on && echo zone || echo plain')"
  rm -f "$TOP/etc/deployment.json"
  ok "no file" plain "$(z 'wz_on && echo zone || echo plain')"
  deployment 4242
  mv "$ZLIB/plugin-root.sh" "$TOP/pr"
  ok "no tool: nothing is written" 1 "$(FLEET_ZONE_TOOL=/nonexistent rc z 'wz_append logs/x y')"
  ok "no tool: nothing is opened" 1 "$(FLEET_ZONE_TOOL=/nonexistent rc z 'wz_open read logs/x')"
  mv "$TOP/pr" "$ZLIB/plugin-root.sh"
  ok "nothing there" 1 "$(rc test -e "$TOP/zone/logs/x")"
}

test_zone_operations() {
  fresh
  deployment 4242
  z 'wz_append logs/a one; wz_append logs/a "two|  x"; wz_put logs/p text; wz_put logs/p text2
     wz_ensure logs/e; wz_ensure logs/e; wz_mkdir logs/d/e; wz_copy logs/p logs/c; wz_new logs/n 1
     wz_put logs/own a; wz_append_own logs/own b; wz_stop logs/s; wz_stop no-folder/s'
  ok "append" "one
two|  x" "$(cat "$TOP/zone/logs/a")"
  ok "a file both write" "660 660" "$(stat -c %a "$TOP/zone/logs/a" "$TOP/zone/logs/e" | xargs)"
  ok "put" "text2 644" "$(cat "$TOP/zone/logs/p") $(stat -c %a "$TOP/zone/logs/p")"
  ok "mkdir" "2775 2775" "$(stat -c %a "$TOP/zone/logs/d" "$TOP/zone/logs/d/e" | xargs)"
  ok "copy, new, own" "text2 1 a b" "$(cat "$TOP/zone/logs/c" "$TOP/zone/logs/n" "$TOP/zone/logs/own" | xargs)"
  ok "a stop file, and no folder made for one" "0 1" \
    "$(rc test -f "$TOP/zone/logs/s") $(rc test -e "$TOP/zone/no-folder")"
  ok "new: taken" 3 "$(rc z 'wz_new logs/n 2')"
  z 'wz_rm logs/n logs/s logs/none'
  ok "rm" "1 1" "$(rc test -e "$TOP/zone/logs/n") $(rc test -e "$TOP/zone/logs/s")"
  ok "open read" "one" "$(z 'wz_open read logs/a; head -1 "$_WZ_PATH"; wz_close')"
  ok "the same file after the name is swapped" "one" "$(z 'wz_open read logs/a; mv logs/a logs/a2; ln -s '"$TOP"'/control/secret logs/a; head -1 "$_WZ_PATH"')"
  ok "open survives a redirected call, twice" "text2 a" \
    "$(z 'wz_open read logs/p 2>/dev/null; cat "$_WZ_PATH"; wz_open read logs/own 2>/dev/null; head -1 "$_WZ_PATH"; wz_close' | xargs)"
  ok "open of an absent file" 1 "$(rc z 'wz_open read logs/zzz')"
  ok "leaves no tool process" "" "$(pgrep -f "$TOP/tool.py" || true)"
}

test_zone_lock_excludes() {
  fresh
  deployment 4242
  ok "two processes, one lock" "busy free" "$(z '
    wz_open lock logs/l; exec 7>"$_WZ_PATH"; wz_close; flock -n 7
    if (exec 7>&-; wz_open lock logs/l; exec 8>"$_WZ_PATH"; flock -n 8); then echo free; else echo busy; fi
    exec 7>&-
    if (wz_open lock logs/l; exec 8>"$_WZ_PATH"; flock -n 8); then echo free; else echo busy; fi' | xargs)"
}

test_planted_names() {
  fresh
  deployment 4242
  local s="$TOP/control/secret" l="$TOP/zone/logs" op
  for op in 'wz_append logs/x e' 'wz_append_own logs/x e' 'wz_ensure logs/x' \
    'wz_open read logs/x' 'wz_open lock logs/x' 'wz_copy logs/x logs/y'; do
    rm -f "$l"/x "$l"/y
    ln -s "$s" "$l/x"
    ok "link: $op" 1 "$(rc z "$op")"
    secret_kept "link: $op"
    rm -f "$l/x"
    mkfifo "$l/x"
    ok "fifo: $op" 1 "$(rc z "$op")"
  done
  rm -f "$l/x"
  ln -s "$s" "$l/x"
  ok "nothing was copied" 1 "$(rc test -e "$l/y")"
  z 'wz_put logs/x mine'
  ok "put replaces the link" "mine 1" "$(cat "$l/x") $(rc test -L "$l/x")"
  secret_kept put
  rm -f "$l/x"
  ln -s "$s" "$l/x"
  z 'wz_rm logs/x'
  secret_kept rm
  # The log has a second name.
  z 'wz_append logs/h 1'
  ln "$l/h" "$l/h2"
  ok "hard link: append" 1 "$(rc z 'wz_append logs/h 2')"
  ok "hard link: no line added" 1 "$(wc -l <"$l/h" | xargs)"
}

test_planted_folder() {
  fresh
  deployment 4242
  local op
  mv "$TOP/zone/logs" "$TOP/zone/logs.moved"
  ln -s "$TOP/control" "$TOP/zone/logs"
  for op in 'wz_append logs/secret e' 'wz_append logs/new e' 'wz_put logs/secret e' \
    'wz_new logs/new e' 'wz_ensure logs/new' 'wz_mkdir logs/new' 'wz_open read logs/secret' \
    'wz_open lock logs/new' 'wz_rm logs/secret' 'wz_stop logs/new; false'; do
    ok "folder link: $op" 1 "$(rc z "$op")"
  done
  ok "nothing new in control's folder" secret "$(ls "$TOP/control")"
  secret_kept "folder link"
  # A path a script worked out from a link, so it names control's folder.
  ok "control's folder by its own name" 1 "$(rc z "wz_append $TOP/control/secret e")"
  ok "read" 1 "$(rc z "wz_open read $TOP/control/secret")"
  ok "remove" 1 "$(rc z "wz_rm $TOP/control/secret")"
  secret_kept "own name"
}

# The scripts themselves: the same run in both modes.
run_sites() { # <lib>
  (
    cd "$TOP/zone"
    L="$1"
    export LOG_FILE="$TOP/zone/logs/T-1-pipeline.log" HB_LOG_FILE="$TOP/zone/logs/T-1-heartbeat.log"
    export CLAUDE_LOG_FILE="$TOP/zone/logs/T-1-claude.log"
    # shellcheck source=/dev/null
    source "$L/heartbeat.sh"
    hb_init
    cl_init
    _plog "$LOG_FILE" META schema info 1
    hb_heartbeat agent-progress hello
    # shellcheck source=/dev/null
    source "$L/manifest-write.sh"
    write_initiative_index T-1 INIT-1
    mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/T-1/planner"
    set_ticket_stage T-1 Review || true
    write_adhoc_ticket_manifest T-1 2>/dev/null || true
    # shellcheck source=/dev/null
    source "$L/events.sh"
    emit_event --idem k T-1 human-approved '{"provenance":"human"}' || echo "emit $?"
    emit_event --idem k T-1 human-approved '{"provenance":"human"}' || echo "emit $?"
    emit_event T-1 human-approved '{}' || echo "emit $?"
    # shellcheck source=/dev/null
    source "$L/run-summary.sh"
    runs_append "$TOP/zone/logs/runs.jsonl" '{"a":1}'
    # shellcheck source=/dev/null
    source "$L/capture-transcript.sh"
    capture_agent_result T-1 appraise once
    capture_agent_result T-1 appraise twice
    capture_agent_result T-1 verify first 1
    capture_agent_result T-1 verify second 2
    # shellcheck source=/dev/null
    source "$L/corrections-parse.sh"
    echo '# Notes' >logs/notes.md
    chmod 660 logs/notes.md
    append_correction logs/notes.md fact exec right
    # shellcheck source=/dev/null
    source "$L/log-dir.sh"
    ticket_log_dir_anchor_write "$TOP/zone/logs" >/dev/null
  ) 2>&1
}
snapshot() { # every file's name and text, times removed
  (cd "$TOP/zone" && find . -type f ! -name '*.lock' -print | LC_ALL=C sort | while IFS= read -r f; do
    echo "== $f"
    sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z/TIME/g' "$f"
  done)
}

test_the_same_files_in_both_modes() {
  local plain zone out
  fresh
  rm -f "$TOP/etc/deployment.json"
  out=$(run_sites "$ZLIB")
  ok "plain: nothing said" "" "$out"
  plain=$(snapshot)
  ok "plain: the tool was never started" "" "$(cat "$TOP/calls")"
  ok "plain: the run wrote its files" 0 "$(grep -q 'human-approved' <<<"$plain" && grep -q 'CORRECTIONS' <<<"$plain" && echo 0)"
  fresh
  deployment 4242
  out=$(run_sites "$ZLIB")
  ok "zone: nothing said" "" "$out"
  zone=$(snapshot)
  ok "the same files" "$plain" "$zone"
}

test_the_scripts_and_a_planted_link() {
  fresh
  deployment 4242
  local s="$TOP/control/secret" l="$TOP/zone/logs" f
  for f in T-1-pipeline.log T-1-heartbeat.log T-1-claude.log T-1-outbox.jsonl T-1-outbox.jsonl.lock \
    runs.jsonl runs.jsonl.lock T-1-verify-agent.log .T-1-outbox-origin.json; do
    ln -s "$s" "$l/$f"
  done
  run_sites "$ZLIB" >/dev/null 2>&1 || true
  secret_kept "every log a link"
  fresh
  mv "$TOP/zone/repos/.ticket-auto" "$TOP/zone/repos/.ta"
  ln -s "$TOP/control" "$TOP/zone/repos/.ticket-auto"
  run_sites "$ZLIB" >/dev/null 2>&1 || true
  ok "the manifest folder a link: nothing made there" secret "$(find "$TOP/control" -type f -printf '%f\n')"
  secret_kept "the manifest folder a link"
}

test_a_manifest_that_is_refused_is_not_written_over() {
  fresh
  deployment 4242
  local dir="$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/T-1/planner"
  mkdir -p "$dir"
  printf '{"tid": "T-1", "secret": "x"}\n' >"$TOP/control/secret"
  ln -s "$TOP/control/secret" "$dir/manifest.json"
  ok "read-modify-write stops" 9 "$(cd "$TOP/zone" && rc bash -c 'source "$1/manifest-write.sh"; _manifest_jq -c . "$2"' _ "$ZLIB" "$dir/manifest.json")"
  ok "the update fails" 1 "$(cd "$TOP/zone" && rc bash -c 'source "$1/manifest-write.sh"; _manifest_update "$2" ".stage = \"Done\""' _ "$ZLIB" "$dir/manifest.json")"
  ok "control's text did not reach the worker's folder" 1 "$(rc grep -rq secret "$TOP/zone")"
}

test_the_section_writers_refuse_in_control() {
  fresh
  deployment 4242
  echo '# Notes' >"$TOP/zone/notes.md"
  ok "verify-readiness" 1 "$(cd "$TOP/zone" && rc bash -c 'source "$1/verify-readiness.sh"; _vr_write_notes notes.md' _ "$ZLIB")"
  ok "playwright-scrub" "PLAYWRIGHT_SCRUB files=0 redacted=0 not-run" "$(cd "$TOP/zone" && bash "$ZLIB/playwright-scrub.sh" . 2>/dev/null)"
  ok "notes.md is as it was" '# Notes' "$(cat "$TOP/zone/notes.md")"
}

# How an agent's zsh sees a library: BASH_SOURCE is empty. bash has the same
# when the text is evaluated and not sourced.
unsourced() {                                                                                                                        # <library> <code>
  (cd "$TOP/zone" && timeout 60 bash -c 'set -eo pipefail; [ -z "${BASH_SOURCE[0]:-}" ]; eval "$(cat "$1")"; eval "$2"' _ "$1" "$2") # trust-ok: the code is this test's own text
}
zsh_run() {                                                                     # <library> <code>
  (cd "$TOP/zone" && timeout 60 zsh -f -c 'source "$1"; eval "$2"' _ "$1" "$2") # trust-ok: the code is this test's own text
}

test_a_library_loads_with_bash_source_empty() {
  local how log="$TOP/zone/logs/T-1-pipeline.log" lib
  local hows=(unsourced)
  rm -f "$TOP/etc/deployment.json"
  if command -v zsh >/dev/null 2>&1; then hows+=(zsh_run); else echo "  note: zsh not installed; its form is not run"; fi
  for how in "${hows[@]}"; do
    fresh
    ok "$how: a verdict is recorded" 0 "$(CLAUDE_SKILLS_LIB="$LIB" LOG_FILE="$log" rc "$how" "$LIB/verifier-result.sh" 'verify_record_verdict browser FAIL 2 3 1')"
    ok "$how: the verdict line" 1 "$(grep -c 'verifier-result.*FAIL' "$log")"
    CLAUDE_SKILLS_LIB="$LIB" "$how" "$LIB/pr-evidence.sh" "record_pr_created '$log' T-1 https://github.com/o/r/pull/7" >/dev/null 2>&1 || true
    ok "$how: the pull request line" 1 "$(grep -c '|META|pr-created|' "$log")"
    # No setting: the synced folder under HOME.
    mkdir -p "$HOME/.claude/skills"
    ln -sfn "$LIB" "$HOME/.claude/skills/lib"
    ok "$how: the synced folder" real "$("$how" "$LIB/verifier-result.sh" 'declare -f _wz_judge >/dev/null && echo real' 2>/dev/null)"
    rm -f "$HOME/.claude/skills/lib"
    for lib in heartbeat capture-transcript phase-inspector plan-binding verify-checkpoint corrections-parse; do
      ok "$how: $lib.sh" real "$(CLAUDE_SKILLS_LIB="$LIB" "$how" "$LIB/$lib.sh" 'declare -f _wz_judge >/dev/null && echo real' 2>/dev/null)"
    done
  done
}

# A zsh has no BASH_SOURCE and no BASH_REMATCH: the worker's own shell must
# still be told apart from control's, and control's must find the tool.
test_zsh_knows_who_asks() {
  local load='source "$1/worker-zone.sh"; wz_on && { _wz_tool; echo "zone $_WZ_TOOL"; } || echo "plain $_WZ_LIB"'
  if ! command -v zsh >/dev/null 2>&1; then
    echo "  note: zsh not installed; not run"
    return 0
  fi
  fresh
  zsh_judge() { (cd "$TOP/zone" && env -u FLEET_ZONE_TOOL timeout 60 zsh -f -c "$load" _ "$1" 2>&1); }
  deployment "$ID"
  ok "the worker's own zsh" "plain $ZLIB" "$(zsh_judge "$ZLIB")"
  ok "its append is the plain command" "0 x" "$(rc zsh -f -c 'source "$1/worker-zone.sh"; wz_append "$2" x' _ "$ZLIB" "$TOP/zone/f") $(cat "$TOP/zone/f")"
  deployment 4242
  mkdir -p "$TOP/plugin/fleetd"
  : >"$TOP/plugin/fleetd/zone_io.py"
  ok "another user's zsh finds the tool" "zone $ZLIB/../fleetd/zone_io.py" "$(zsh_judge "$ZLIB")"
  rm -rf "$TOP/plugin/fleetd"
  # A view in zsh: read by a program, by a redirection, and a planted link.
  z 'wz_append logs/a one; wz_append logs/b two'
  zsh_view() { (cd "$TOP/zone" && timeout 60 zsh -f -c "source \"\$1/worker-zone.sh\"; $1" _ "$ZLIB" 2>/dev/null | xargs); }
  ok "zsh: two views, each read twice" "one two one two" \
    "$(zsh_view 'wz_view logs/a; a="$_WZ_PATH"; wz_view logs/b; b="$_WZ_PATH"; cat "$a" "$b"; read -r x <"$a"; echo "$x"; (cat "$b")')"
  ln -sf "$TOP/control/secret" "$TOP/zone/logs/a"
  ok "zsh: a link is refused" "rc 1" "$(zsh_view 'r=0; wz_view logs/a || r=$?; cat "$_WZ_PATH"; echo "rc $r"')"
}

test_a_library_by_a_name_with_no_folder() {
  ok "beside the file, not from PATH" real "$(cd "$LIB" && bash -c 'shopt -u sourcepath; source verifier-result.sh; declare -f _wz_judge >/dev/null && echo real')"
}

# The sync copies worker-zone.sh late: for a moment it is not there.
test_worker_zone_is_not_there_yet() {
  local alone="$TOP/alone" f d
  fresh
  rm -rf "$alone"
  cp -R "$LIB" "$alone"
  rm "$alone/worker-zone.sh"
  f="$TOP/zone/logs/f"
  # Every stand-in there is, in one script.
  (cd "$FLEET/fleetd/tests" && python3 -c 'import worker_zone_loader as w; print(w.render(set(w.STAND_INS)), end="")') >"$alone/all.sh"
  sed -i "s|/etc/fleet-controller/deployment.json|$TOP/etc/deployment.json|g" "$alone"/*.sh
  rm -f "$TOP/etc/deployment.json"
  alone() { (cd "$TOP/zone/logs" && bash -c 'set -eo pipefail; source "$1"; eval "$2"' _ "$alone/all.sh" "$1"); } # trust-ok: the code is this test's own text
  alone 'wz_append f "a|b %s"; wz_append_own f c; wz_put p x; wz_put p y; wz_new n 1; wz_stop s; wz_ensure e
    wz_mkdir d/e; wz_copy p c; wz_open read p; cat "$_WZ_PATH" >o; wz_close; wz_rm n none; if wz_on; then touch on; fi'
  ok "no deployment file: the plain commands" 'a|b %s
c' "$(cat "$f")"
  ok "every file" "c d e f o p s y y y" "$(cd "$TOP/zone/logs" && { ls && cat p c o; } | xargs)"
  ok "a library alone" 0 "$(LOG_FILE="$f" rc bash -c 'source "$1/verifier-result.sh"; verify_record_verdict browser FAIL 2 3 1' _ "$alone")"
  ok "records its line" 1 "$(grep -c 'verifier-result.*FAIL' "$f")"
  deployment 4242
  fresh
  echo keep >"$f"
  for d in 'wz_append f x' 'wz_append_own f x' 'wz_put f x' 'wz_put_stdin f' 'wz_new g x' 'wz_stop g' 'wz_ensure g' \
    'wz_mkdir g' 'wz_copy f g' 'wz_rm f' 'wz_open read f' 'wz_open lock g'; do
    ok "refused: $d" 1 "$(rc alone "$d")"
  done
  ok "one line" 1 "$(alone 'wz_append f x' 2>&1 | wc -l)"
  ok "on" 0 "$(rc alone wz_on)"
  ok "nothing changed" "f keep" "$(cd "$TOP/zone/logs" && { ls && cat f; } | xargs)"
  ok "a manifest is refused, not absent" 2 "$(
    mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/E-1/epic"
    echo '{"stage": "Done"}' >"$REPOS_ROOT/.ticket-auto/initiatives/E-1/epic/manifest.json"
    rc bash -c 'source "$1/manifest-read.sh"; get_epic_manifest_field E-1 stage' _ "$alone"
  )"
  # The file arrives: the next library loads it over the stand-ins.
  cp "$ZLIB/worker-zone.sh" "$alone/"
  ok "the real one replaces the stand-ins" real "$(bash -c '
    mv "$1/worker-zone.sh" "$1/w"; source "$1/heartbeat.sh"; mv "$1/w" "$1/worker-zone.sh"
    source "$1/log-route.sh"; declare -f _wz_judge >/dev/null && echo real' _ "$alone")"
}

# A manifest read that control was refused is never "no manifest".
manifest() { # <ticket|epic> <id> <json> — a manifest as fleetd's tool writes it
  local dir="$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/$2/planner"
  [ "$1" = ticket ] || dir="$REPOS_ROOT/.ticket-auto/initiatives/$2/epic"
  mkdir -p "$dir" "$REPOS_ROOT/.ticket-auto/initiatives/_index"
  [ "$1" = epic ] || echo INIT-1 >"$REPOS_ROOT/.ticket-auto/initiatives/_index/$2.initiative"
  printf '%s\n' "$3" >"$dir/manifest.json"
  MANIFEST="$dir/manifest.json"
}
# with_lib <library> <code> — the code after sourcing one converted library.
with_lib() {
  (cd "$TOP/zone" && timeout 60 bash -c 'source "$1"; eval "$2"' _ "$ZLIB/$1" "$2" 2>/dev/null) # trust-ok: the code is this test's own text
}

# The tool refuses the next N opens, then works: the reads fail, the writes
# after them would not.
cat >"$TOP/flaky.py" <<PY
import sys
left = int(open('$TOP/refuse').read() or 0)
if sys.argv[1:3] == ['hold', 'read'] and left:
    open('$TOP/refuse', 'w').write(str(left - 1))
    sys.exit(1)
sys.argv[0] = '$TOP/tool.py'
exec(open('$TOP/tool.py').read())
PY

test_flow_stops_on_a_refused_read() {
  local n flow="$TOP/plugin/skills/ticket-flow/flow.sh" before
  local run=(env CLAUDE_SKILLS_LIB="$ZLIB" FLEET_ZONE_TOOL="$TOP/flaky.py" bash "$flow" T-1 appraise-complete --data complexity=simple)
  for n in 0 1 2 3 4 9; do
    fresh
    deployment 4242
    manifest ticket T-1 '{"tid": "T-1", "stage": "Canceled", "flags": [], "rev": 3}'
    before=$(cat "$MANIFEST")
    echo "$n" >"$TOP/refuse"
    case "$n" in 0) ok "a cancelled ticket is refused" 14 "$(cd "$TOP/zone" && rc "${run[@]}")" ;;
    *) ok "$n reads refused: not applied" 0 "$(cd "$TOP/zone" && case "$(rc "${run[@]}")" in 13 | 14) echo 0 ;; *) echo applied ;; esac)" ;; esac
    ok "$n: still Canceled" "$before" "$(cat "$MANIFEST")"
    ok "$n: no event" 1 "$(rc test -e "$TOP/zone/logs/T-1-outbox.jsonl")"
  done
  fresh
  manifest ticket T-1 '{"tid": "T-1", "stage": "Canceled", "flags": [], "rev": 3}'
  echo 1 >"$TOP/refuse"
  ok "the first read refused: exit 13" 13 "$(cd "$TOP/zone" && rc "${run[@]}")"
  # A ticket that is not cancelled, so the pending event's read is reached.
  for n in 1 2 3 4; do
    fresh
    manifest ticket T-1 '{"tid": "T-1", "stage": "Todo", "flags": [], "rev": 3}'
    before=$(cat "$MANIFEST")
    echo "$n" >"$TOP/refuse"
    ok "Todo, $n refused: exit 13" 13 "$(cd "$TOP/zone" && rc "${run[@]}")"
    ok "Todo, $n refused: as it was" "$before" "$(cat "$MANIFEST")"
  done
  mv "$MANIFEST" "$TOP/control/m"
  ln -s "$TOP/control/m" "$MANIFEST"
  echo 0 >"$TOP/refuse"
  ok "a linked manifest: exit 13" 13 "$(cd "$TOP/zone" && rc "${run[@]}")"
  # A manifest-read.sh of before manifest_refused (a half sync), one user.
  fresh
  rm -f "$TOP/etc/deployment.json"
  cp -R "$TOP/plugin" "$TOP/half"
  sed -i '/^manifest_refused() /d' "$TOP/half/lib/manifest-read.sh"
  manifest ticket T-1 '{"tid": "T-1", "stage": "Todo", "flags": [], "rev": 3}'
  ok "an older manifest-read.sh: no word of a missing function" 0 \
    "$(cd "$TOP/zone" && CLAUDE_SKILLS_LIB="$TOP/half/lib" bash "$TOP/half/skills/ticket-flow/flow.sh" T-1 nothing-like-it 2>&1 | grep -c 'manifest_refused')"
}

test_readers_on_a_refused_manifest() {
  local target="$TOP/control/m" log="$TOP/zone/logs/T-1-pipeline.log" mode
  # plain: what each reader says today for a link, and for no manifest.
  for mode in plain zone; do
    fresh
    rm -f "$TOP/etc/deployment.json"
    [ "$mode" = plain ] || deployment 4242
    manifest epic E-1 '{"branch": "epic/x", "uat_policy": "epic", "merge_policy": "manual", "children": ["T-1"], "cleanup_ticket": "T-9", "stage": "Done"}'
    mv "$MANIFEST" "$target-e" && ln -s "$target-e" "$MANIFEST"
    manifest ticket T-1 '{"initiative": "E-1", "stage": "Canceled", "rev": 1, "approved": true, "ready": {"status": "not-ready"}}'
    mv "$MANIFEST" "$target" && ln -s "$target" "$MANIFEST"
    printf '2026-01-01T00:00:00Z|META|outcome|info|completed:done\n' >"$log"
    ok "$mode: field" "$([ "$mode" = plain ] && echo 1 || echo 2)" \
      "$(rc with_lib manifest-read.sh 'get_ticket_manifest_field T-1 stage')"
    ok "$mode: cancelled?" "$([ "$mode" = plain ] && echo 1 || echo 2)" \
      "$(rc with_lib manifest-read.sh 'ticket_is_cancelled T-1')"
    ok "$mode: resolve_ticket_epic" "$([ "$mode" = plain ] && echo 1 || echo 2)" \
      "$(rc with_lib manifest-read.sh 'resolve_ticket_epic T-1')"
    ok "$mode: merge policy" "$([ "$mode" = plain ] || echo manual)" "$(with_lib branch-resolve.sh 'resolve_merge_policy T-1')"
    ok "$mode: epic directive" "$([ "$mode" = plain ] && echo "0 " || echo "2 manual")" \
      "$(with_lib branch-resolve.sh 'r=0; _epic_branch_directive E-1 || r=$?; echo "$r $_EBD_MERGE_POLICY"')"
    ok "$mode: an absent manifest" 1 "$(rc with_lib manifest-read.sh 'get_ticket_manifest_field T-7 stage')"
  done
  ok "a finished log of a refused ticket releases nothing" "unknown" "$(with_lib manifest-read.sh "ticket_pipeline_merge_state T-1 '$TOP/zone/logs'")"
  ok "review notes: no partial list" 1 "$(rc with_lib epic-review-notes.sh 'epic_review_notes_collect E-1')"
  ok "readiness is not computed again" "1 unavailable" "$(with_lib dor-check.sh 'r=0; ensure_ticket_readiness T-1 >/dev/null || r=$?; echo "$r $DOR_STATUS"')"
  ok "control's copies are as they were" "Canceled Done" "$(jq -r .stage "$target" "$target-e" | xargs)"
}

# A refused name is never "there is none": nothing new is written over it.
# plant <how> <path> — put something a worker can make at <path>.
plant() {
  mv "$2" "$TOP/control/kept" 2>/dev/null || true
  case "$1" in
  link) ln -s "$TOP/control/kept" "$2" ;;
  dangling) ln -s "$TOP/zone/nowhere" "$2" ;;
  fifo) mkfifo "$2" ;;
  esac
}
tree() { (cd "$REPOS_ROOT/.ticket-auto/initiatives" && find . -not -name '*.lock' -printf '%p %y %l\n' | LC_ALL=C sort); }

test_a_refused_name_is_not_made_anew() {
  local how what path before body='{"initiative": "INIT-1", "type": "bug", "stage": "Review", "blocked_by": ["T-0"]}'
  for what in index manifest; do
    for how in link dangling fifo; do
      fresh
      deployment 4242
      manifest ticket T-1 "$body"
      path="$MANIFEST"
      [ "$what" = manifest ] || path="$REPOS_ROOT/.ticket-auto/initiatives/_index/T-1.initiative"
      plant "$how" "$path"
      before=$(tree)
      # A link to a readable manifest stays: every later read refuses it.
      [ "$what-$how" = manifest-link ] ||
        ok "$what $how: ensure refuses" 1 "$([ "$(rc with_lib manifest-write.sh 'ensure_ticket_manifest T-1')" -ne 0 ] && echo 1)"
      rc with_lib manifest-write.sh 'ensure_ticket_manifest T-1' >/dev/null
      ok "$what $how: exists says refused" 2 "$(rc with_lib manifest-read.sh 'ticket_manifest_exists T-1')"
      ok "$what $how: a new manifest is refused" 1 "$(rc with_lib manifest-write.sh 'write_ticket_manifest T-1 INIT-1 chore')"
      ok "$what $how: so is an ad-hoc one over the index" "$([ "$what" = index ] && echo 1 || echo 0)" \
        "$([ "$what" = index ] && rc with_lib manifest-write.sh 'write_ticket_manifest T-1 _adhoc chore' || echo 0)"
      ok "$what $how: the tree is as it was" "$before" "$(tree)"
      # The cleanup sweep attaches a ticket whose manifest it cannot read: not at all.
      with_lib manifest-write.sh "$(sed -n '/^_ecs_mark_attach() {/,/^}/p' "$ZLIB/epic-cleanup-sweep.sh")"'
        EPIC=E-1 ST_ATTEMPTS=0
        _ecs_err() { :; }; _ecs_out() { exit 0; }; _ecs_state_write_or_die() { :; }
        _ecs_mark_attach T-1' >/dev/null || true
      ok "$what $how: the sweep leaves it too" "$before" "$(tree)"
    done
  done
  fresh
  ok "no entry at all: made" 0 "$(rc with_lib manifest-write.sh 'ensure_ticket_manifest T-5')"
  ok "as ad-hoc" _adhoc "$(cat "$REPOS_ROOT/.ticket-auto/initiatives/_index/T-5.initiative")"
  # An epic id whose epic manifest is refused gets no ticket manifest.
  manifest epic E-1 '{"stage": "Todo", "children": []}'
  plant fifo "$MANIFEST"
  before=$(tree)
  ok "flow.sh on a refused epic" 13 \
    "$(cd "$TOP/zone" && rc env CLAUDE_SKILLS_LIB="$ZLIB" bash "$TOP/plugin/skills/ticket-flow/flow.sh" E-1 appraise-start)"
  ok "and the tree is as it was" "$before" "$(tree)"
}

# A person confirmed a looser directive of the ticket's OLD epic. While the
# current epic cannot be read, that confirm does not count.
test_a_refused_epic_confirms_nothing() {
  local how what path idx mode
  for what in index manifest epic; do
    for how in none link dangling fifo; do
      fresh
      deployment 4242
      mkdir -p "$TOP/control/facts"
      printf '%s\n' CONTROL_FACTS_V=1 CONTROL_FACTS_STATE=ok CONTROL_DIRECTIVE_STATE=verified \
        CONTROL_MERGE_POLICY= CONTROL_UAT_POLICY=epic CONTROL_INTEGRATION_BRANCH=epic/old \
        CONTROL_DIRECTIVE_CONFIRMED=1 CONTROL_DIRECTIVE_EPIC=E-9 >"$TOP/control/facts/T-1.facts"
      manifest epic E-1 '{"branch": "epic/x", "uat_policy": "per-ticket", "merge_policy": "manual", "children": ["T-1"]}'
      path="$MANIFEST"
      manifest ticket T-1 '{"initiative": "INIT-1", "stage": "Review"}'
      idx="$REPOS_ROOT/.ticket-auto/initiatives/_index/T-1.initiative"
      case "$what" in index) path="$idx" ;; manifest) path="$MANIFEST" ;; esac
      [ "$how" = none ] || plant "$how" "$path"
      export FLEET_CONTROL_FACTS_DIR="$TOP/control/facts"
      ok "$what $how: merge policy" manual "$(with_lib branch-resolve.sh 'resolve_merge_policy T-1')"
      ok "$what $how: UAT policy" per-ticket "$(with_lib branch-resolve.sh 'resolve_uat_policy T-1')"
      ok "$what $how: UAT policy given today's" per-ticket "$(with_lib branch-resolve.sh 'branch_cf_uat_policy T-1 per-ticket')"
      ok "$what $how: the merge rule stops" "epic Branch Directive Merge Policy: manual requires human merge" \
        "$(with_lib branch-resolve.sh 'AUTONOMY=auto MERGE_POLICY=manual merge_blocked_reason T-1')"
      ok "$what $how: the branch is not the old epic's" 0 \
        "$(with_lib branch-resolve.sh 'resolve_branch_context T-1 --title x --parent-json "{\"id\":\"u\",\"identifier\":\"E-1\"}"' | grep -c epic/old || true)"
      unset FLEET_CONTROL_FACTS_DIR
    done
  done
}

# Every reader of a ticket's log, notes or outbox has one answer for a file
# control is refused, and it is the strict one: never that of a log that says
# all is done, and never that of an empty one. The planted link leads to just
# such a log, so an answer read through it would show.
LOGF= NOTESF=
good_ticket() {
  LOGF="$TOP/zone/logs/T-1-pipeline.log" NOTESF="$TOP/zone/T-1--x/notes.md"
  mkdir -p "$TOP/zone/T-1--x"
  printf '2026-01-01T00:00:0%s\n' \
    '0Z|META|schema|info|1' '0Z|META|autonomy|info|auto' '0Z|META|plan-review|info|inline' \
    '0Z|META|record|info|on' '1Z|META|run-id|info|{"run_id":"T-1-a"}' \
    '1Z|META|version|info|{"ticket_auto":"9.9.9"}' \
    '1Z|META|branch-context|info|base=main;ticket=T-1-branch' \
    '2Z|EXEC|create-artifact|done|openspec change made' \
    '3Z|IMPLEMENT|implement|waiting|x' '3Z|IMPLEMENT|implement|done|ok' '3Z|META|outcome-label|info|Smooth' \
    '4Z|VERIFY|verify|waiting|x' '4Z|VERIFY|verify|fail|no' '5Z|VERIFY|verify|waiting|x' \
    '5Z|VERIFY|verify|done|PASS' \
    '5Z|META|verifier-result|info|{"verifier":"browser","phase":"VERIFY","verdict":"PASS"}' \
    '6Z|PR-REVIEW|checkout-pr|done|7' '6Z|PR-REVIEW|pr-review|done|OK' \
    '7Z|MAINTENANCE|maintenance|done|x' '8Z|META|outcome|info|completed: STEP_6' >"$LOGF"
  printf '%s\n' '# Notes' '' '## Complexity' '' '**Score:** simple' '' '## Open Questions' '' 'None' >"$NOTESF"
  printf '%s\n' '{"seq": 1, "event": "stage-changed", "data": {}}' >"$TOP/zone/logs/T-1-outbox.jsonl"
}
test_a_refused_file_gets_the_strict_answer() {
  local how path code lib kind open strict got row
  # file kind ~ library ~ code ~ answer for the readable file ~ for a refused one
  local rows=(
    'log~verifier-result.sh~verifier_latest_verdict "$F"~~pipeline_log|REFUSED|BLOCK'
    'log~verify-checkpoint.sh~verify_attempt_count "$F"~1~99'
    'log~verify-checkpoint.sh~verify_latest_verdict "$F"~done~none'
    'log~verify-checkpoint.sh~verify_attempt_lines "$F" | wc -l~5~0'
    'log~verify-retry-decide.sh~verify_retry_decide "$F" | head -1~VERIFY_DECISION=advance~VERIFY_DECISION=exhausted'
    'log~plan-review.sh~plan_review_mode "$F"~inline~router'
    'log~plan-review.sh~plan_review_state "$F"~off~review'
    'log~record.sh~record_enabled "$F" && echo on || echo off~on~off'
    'log~phase-route.sh~phase_route VERIFY "$F" | tail -1~ROUTE_SOURCE=no-anchor~ROUTE_SOURCE=no-bracket'
    'log~run-summary.sh~run_summary_window "$F" | wc -l~16~0'
    'log~ticket-dir.sh~resolve_artifact_type "$F"~openspec~'
    'log~exit-path.sh~derive_failure_class "$F"~none~'
    'log~autonomy.sh~autonomy_effective "$F"~auto~manual'
    'log~branch-resolve.sh~merge_outcome_all_smooth "$F" T-1 && echo yes || echo no~yes~no'
    'log~ticket-dir.sh~bash "$L/router-step.sh" retro-check --log-file "$F" --no-drift-log | grep -c "no..VERIFY"~0~1'
    'log~auto-merge.sh~_am_last_msg "$F" "|PR-REVIEW|checkout-pr|done|"~7~'
    'log~ticket-dir.sh~bash "$L/gate-check.sh" T-1 "$F" - --mode reapprove 2>&1 | grep -c 'log.*refused'~0~1'
    'log~ticket-dir.sh~bash "$L/../skills/ticket-detect-resume/detect-resume.sh" T-1 | sed -n "s/.*RESUME_STEP: *//p"~done~SCHEMA_MISMATCH'
    'log~pr-feedback-check.sh~gh() { return 1; }; pr_feedback_check "$F"~NEXT=STEP_5~NEXT=REFUSED'
    'notes~notes-parse.sh~get_complexity "${F%/*}"~simple~'
    'notes~notes-parse.sh~get_open_needs_human_count "${F%/*}" >/dev/null && echo counted || echo unknown~counted~unknown'
    'outbox~ticket-dir.sh~source "$L/../skills/ticket-flow/outbox-drain.sh"; _outbox_drain_one_board T-1 b /bin/true && echo drained || echo stopped~drained~stopped'
  )
  cp -R "$LIB/../skills/ticket-detect-resume" "$TOP/plugin/skills/"
  for how in none link dangling fifo; do
    for row in "${rows[@]}"; do
      IFS='~' read -r kind lib code open strict <<<"$row"
      fresh
      deployment 4242
      good_ticket
      case "$kind" in log) path="$LOGF" ;; notes) path="$NOTESF" ;; *) path="$TOP/zone/logs/T-1-outbox.jsonl" ;; esac
      [ "$how" = none ] || { plant "$how" "$path" && open="$strict"; }
      got=$(export L="$ZLIB" F="$path" CLAUDE_SKILLS_LIB="$ZLIB" AUTONOMY=auto && with_lib "$lib" "$code") || true
      ok "$how $kind: ${code%%|*}" "$open" "$got"
    done
  done
}

# wz_view itself: what one call answers, and that the name stays good.
test_view() {
  fresh
  deployment 4242
  z 'wz_append logs/a one; wz_append logs/b two'
  ok "read by it, twice, in a subshell too" "one one one" \
    "$(z 'wz_view logs/a; v="$_WZ_PATH"; cat "$v"; cat "$v"; (cat "$v")' | xargs)"
  ok "a line added later is there" "one more" \
    "$(z 'wz_view logs/a; v="$_WZ_PATH"; wz_append logs/a more; cat "$v"' | xargs)"
  ok "a view of a view" two "$(z 'wz_view logs/b; wz_view "$_WZ_PATH"; cat "$_WZ_PATH"')"
  ok "one process per file" 1 "$(: >"$TOP/calls" && z 'for i in 1 2 3; do wz_view logs/a; done' && wc -l <"$TOP/calls")"
  ok "a name swapped for another file is opened anew" two \
    "$(z 'wz_view logs/a; mv logs/b logs/a; wz_view logs/a; cat "$_WZ_PATH"')"
  z 'wz_append logs/b two'
  ok "swapped for a link: refused, the old name still reads the old file" "two 1" \
    "$(z 'wz_view logs/a; v="$_WZ_PATH"; ln -sf "'"$TOP"'/control/secret" logs/a; r=0; wz_view logs/a 2>/dev/null || r=$?; echo "$(cat "$v") $r"')"
  ok "absent and empty names: rc 0 and nothing to open" "0 0" \
    "$(z 'wz_view logs/zz; a=$?; ! [ -r "$_WZ_PATH" ]; wz_view ""; echo "$a $?"; ! [ -r "$_WZ_PATH" ]')"
  ok "a scan: one process for all, refused ones stay so" "two 1 1" \
    "$(: >"$TOP/calls" && z 'wz_view_scan logs/a logs/b logs/none 2>/dev/null; wz_view logs/b; cat "$_WZ_PATH"; r=0; wz_view logs/a || r=$?; echo "$r"; wz_view_end' | xargs) $(wc -l <"$TOP/calls")"
  rm -f "$TOP/etc/deployment.json"
  : >"$TOP/calls"
  ok "no deployment file: the name itself, no process" "$TOP/control/secret 0" \
    "$(z 'wz_view_scan logs/a; wz_view "'"$TOP"'/control/secret"; echo "$_WZ_PATH"; wz_view_end') $(wc -l <"$TOP/calls")"
}

# The feedback check gets the log's name from detect-resume.sh, never the
# view: it reads the ticket id in it and writes its warnings there.
test_resume_checks_the_pull_request() {
  fresh
  deployment 4242
  mkdir -p "$TOP/bin" "$TOP/control/facts"
  cp -R "$LIB/../skills/ticket-detect-resume" "$TOP/plugin/skills/"
  cat >"$TOP/bin/gh" <<'EOF'
#!/bin/bash
case "$*" in *"pr view 7 --repo acme/web --json state"*) echo MERGED ;; esac
EOF
  chmod 755 "$TOP/bin/gh"
  local how got
  for how in acme/web:7 acme/web:8; do
    good_ticket
    sed -i '/|MAINTENANCE|/d; /|META|outcome|/d' "$LOGF"
    echo '7Z|META|pr-created|info|{"pr":7,"url":"https://github.com/acme/web/pull/7","repo":"acme/web"}' >>"$LOGF"
    chmod 664 "$LOGF" # both users write a log, whatever this shell's umask is
    printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_POSITION=STEP_4_6\nCONTROL_PRS=%s\n' "$how" >"$TOP/control/facts/T-1.facts"
    got=$(cd "$TOP/zone" && PATH="$TOP/bin:$PATH" FLEET_CONTROL_FACTS_DIR="$TOP/control/facts" CLAUDE_SKILLS_LIB="$ZLIB" \
      bash "$ZLIB/../skills/ticket-detect-resume/detect-resume.sh" T-1 | sed -n 's/.*RESUME_STEP: *//p') || true
    case "$how" in
    *:7) ok "a listed pull request is read: merged" "STEP_6 0" "$got $(grep -c PR_UNVERIFIED "$LOGF")" ;;
    *) ok "one that is not listed: not read, and the log says so" "STEP_5 1" "$got $(grep -c PR_UNVERIFIED "$LOGF")" ;;
    esac
  done
}

# Two files at once: a function that opens its own view does not change or
# close the caller's, and neither does a later wz_open and wz_close.
test_views_of_two_files() {
  fresh
  deployment 4242
  z 'wz_append logs/a one; wz_append logs/b two'
  ok "the caller's view outlives the callee's" "two one one" "$(z '
    callee() { wz_view logs/b; cat "$_WZ_PATH"; }
    wz_view logs/a; mine_view="$_WZ_PATH"
    callee; cat "$mine_view"
    wz_open read logs/b; wz_close
    cat "$mine_view"' | xargs)"
  ok "many more do not close it" one "$(z '
    wz_view logs/a; mine_view="$_WZ_PATH"
    for i in $(seq 30); do echo "$i" >"logs/n$i"; wz_view "logs/n$i"; done
    cat "$mine_view"')"
}

# One manifest jq cannot parse, of three opened together: it is refused, and
# only it.
test_one_bad_manifest_of_three() {
  local t names=()
  fresh
  deployment 4242
  for t in T-1 T-2 T-3; do
    manifest ticket "$t" "{\"tid\": \"$t\", \"stage\": \"Todo\"}"
    names+=("$MANIFEST")
    [ "$t" != T-2 ] || python3 -c 'print("{\"stage\": " + "[" * 100000 + "]" * 100000 + "}")' >"$MANIFEST"
  done
  ok "each ticket has its own answer" "Todo 0 2 refused Todo 0" "$(export L="$ZLIB" NAMES="${names[*]}" && with_lib manifest-read.sh '
    wz_view_scan $NAMES
    for t in T-1 T-2 T-3; do
      r=0; v=$(get_ticket_manifest_field "$t" stage 2>/dev/null) || r=$?
      echo "$v $r"; ! manifest_refused "$r" || echo refused
    done' | xargs)"
}

# One line of one ticket: it may not clear a recorded BLOCK, and in the file
# all tickets share it may not end the poll for the others.
test_one_bad_line() {
  local runs verdict='x|META|verifier-result|info|{"verifier":"pr_review","phase":"PR-REVIEW","verdict":"BLOCK"}'
  fresh
  deployment 4242
  runs="$TOP/zone/logs/runs.jsonl"
  z "wz_append logs/T-1-pipeline.log '$verdict'"
  latest() { LOG="$TOP/zone/logs/T-1-pipeline.log" with_lib verifier-result.sh 'verifier_latest_verdict "$LOG"'; }
  export L="$ZLIB"
  ok "the verdict" "pr_review|PR-REVIEW|BLOCK" "$(latest)"
  echo 'x|META|verifier-result|info|{bad' >>"$TOP/zone/logs/T-1-pipeline.log"
  ok "a record that is no JSON clears nothing" "pipeline_log|REFUSED|BLOCK" "$(latest)"
  printf '%s\n' '{"kind":"run","tid":"T-1","pr":{"pr":1}}' '{bad' '[1]' '{"kind":"run","tid":"T-2","pr":{"pr":2}}' >"$runs"
  python3 -c 'print("[" * 100000 + "]" * 100000)' >>"$runs"
  ok "the others are still polled" "T-1 T-2" "$(RUNS="$runs" with_lib merge-poll.sh 'merge_poll_candidates "$RUNS" | jq -r ".[].tid"' 2>/dev/null | xargs)"
  rm -f "$TOP/etc/deployment.json"
  ok "one user: as before" "[]" "$(RUNS="$runs" with_lib merge-poll.sh 'merge_poll_candidates "$RUNS"' 2>/dev/null)"
  ok "one user: as before, verdict" "" "$(latest)"
  unset L
}

# A log swapped for a link after the first look: its restarts are not "none".
test_restarts_of_a_refused_log() {
  fresh
  deployment 4242
  cp -R "$FLEET/lib" "$TOP/fleetlib"
  cp "$ZLIB/worker-zone.sh" "$TOP/fleetlib/"
  good_ticket
  local code='source "$TOP/fleetlib/fleet-log-dir.sh"; source "$TOP/fleetlib/fleet-detect.sh"; source "$TOP/fleetlib/fleet-intervene.sh"; '
  ok "read" "0 rc 0" "$(export TOP LOGF && z "$code"'r=0; n=$(_count_restarts "$LOGF") || r=$?; echo "$n rc $r"' 2>/dev/null)"
  plant link "$LOGF"
  ok "refused" "0 rc 1" "$(export TOP LOGF && z "$code"'r=0; n=$(_count_restarts "$LOGF") || r=$?; echo "$n rc $r"' 2>/dev/null)"
  ok "refused: no restart" 1 "$(export TOP LOGF && z "$code"'_flow_mutex_held() { return 1; }; fleet_can_restart T-1 "${LOGF%/*}"' 2>/dev/null | grep -c unreadable)"
}

echo "worker zone ($LIB)"
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  [ -z "${1:-}" ] || [[ "$t" == *"$1"* ]] || continue
  echo "$t"
  "$t"
done
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
