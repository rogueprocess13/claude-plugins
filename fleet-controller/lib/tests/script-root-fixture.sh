#!/usr/bin/env bash
# script-root-fixture.sh — instrumented layouts and lookup drivers for
# fleet-controller's script-root tests (test-fleet-script-root-unset.sh,
# test-fleet-script-root-set.sh). Not a test. Sourced; sets no shell options.
#
# A layout is a scratch tree: a copy of fleet-controller's real lib folder,
# and, in every place a lookup may read, a stub of every pipeline file a
# fleet script looks for. A stub appends "<file>:<label>" to the pick file
# when it is sourced or run, and defines the functions the fleet scripts'
# guards ask for. The labels:
#
#   checkout   the ticket-auto-pipeline folder beside fleet-controller
#   home       <HOME>/.claude/skills (the synced folder)
#   install    the folder the install record names (plugin cache)
#   named      the folder CLAUDE_SKILLS_LIB names
#   root       the script root of the "set" tests
#
# A driver (script-root-driver.sh) runs one lookup of the real code in a new
# shell with a cleared environment. A lookup at a script's top level is
# driven by sourcing the script. A lookup inside a function is driven as a
# slice of the function's own text, or by calling the function, after its
# file was sourced and the pick file was emptied.

_FSR_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FSR_FLEET_LIB="$(cd "$_FSR_TESTS_DIR/.." && pwd)"
FSR_MKT="test-marketplace"

# file in the synced layout<TAB>file in a plugin folder<TAB>functions it defines
FSR_FILES="lib/log-dir.sh	lib/log-dir.sh	ticket_log_dir
lib/manifest-read.sh	lib/manifest-read.sh	get_ticket_manifest_field get_epic_manifest_field
lib/manifest-write.sh	lib/manifest-write.sh	get_epic_manifest_field
lib/linear-api.sh	lib/linear-api.sh	get_issue
lib/hold-question.sh	lib/hold-question.sh	-
lib/heartbeat.sh	lib/heartbeat.sh	_plog
lib/events.sh	lib/events.sh	emit_event
lib/flow-lock.sh	lib/flow-lock.sh	flow_lock_path
lib/worktree.sh	lib/worktree.sh	worktree_gc
lib/planned-ticket-check.sh	lib/planned-ticket-check.sh	-
lib/branch-directive-check.sh	lib/branch-directive-check.sh	_parse_directive
lib/epic-branch.sh	lib/epic-branch.sh	ensure_epic_branch epic_branch_children_done
lib/control-git.sh	lib/control-git.sh	_control_git_refuse control_git
lib/dor-check.sh	lib/dor-check.sh	ensure_ticket_readiness
lib/exit-path.sh	lib/exit-path.sh	derive_failure_class
lib/planner-context-extract.sh	lib/planner-context-extract.sh	planner_context_field
lib/ticket-dir.sh	lib/ticket-dir.sh	resolve_ticket_dir
lib/pipeline-postmortem.sh	lib/pipeline-postmortem.sh	-
lib/epic-cleanup-sweep.sh	lib/epic-cleanup-sweep.sh	-
lib/epic-review-notes.sh	lib/epic-review-notes.sh	-
lib/human-terminal.sh	lib/human-terminal.sh	human_terminal_agent_context
ticket-flow/flow.sh	skills/ticket-flow/flow.sh	-
ticket-create/create.sh	skills/ticket-create/create.sh	-"

FSR_LAYOUTS="checkout checkout-empty-home installed-home installed-home-named synced-home installed-cache installed-empty-home"

# The lookups. top-*: the script's top level. The rest: one lookup inside a
# function of the named script.
FSR_SITES="top-fleet-log-dir top-fleet-config top-fleet-notify top-fleet-feedback top-fleet-dashboard
top-fleet-intervene top-fleet-dispatch top-fleet-monitor top-run-score-export top-fleet-detect top-fleet-reconcile
config-local-epics notify-comment-api notify-hold-question dispatch-manifest-write dispatch-dor
intervene-postmortem detect-blocked-by detect-initiative-dor detect-flow detect-ticket-dir
detect-sweep-script detect-sweep-create detect-sweep-notes detect-epic-linear-api detect-epic-libs
detect-stalled-manifest detect-stalled-dor detect-scan-blocked"

# fsr_stub_functions — every function name a stub defines.
fsr_stub_functions() {
  cut -f3 <<<"$FSR_FILES" | tr ' ' '\n' | grep -v '^-$' | sort -u
}

# fsr_site_spec <site> — sets FSR_KIND (top|slice|call), FSR_FILE, and for a
# slice FSR_START (a line prefix), FSR_OCC (which match), FSR_END (a whole
# line with FSR_END_MODE=eq, a line prefix with pre), FSR_END_INCL (1: the end
# line is part of the slice) and FSR_POST (text run after the slice); for a
# call FSR_CALL. FSR_NEEDS: the file names a missing-file message must name.
fsr_site_spec() {
  FSR_KIND=slice FSR_FILE="" FSR_START="" FSR_OCC=1 FSR_END="  fi" FSR_END_MODE=eq
  FSR_END_INCL=1 FSR_POST="" FSR_CALL="" FSR_NEEDS=""
  case "$1" in
  top-*)
    FSR_KIND=top
    FSR_FILE="${1#top-}.sh"
    ;;
  config-local-epics)
    # A call, not a slice: the lookup finds its own folder through BASH_SOURCE.
    FSR_KIND=call FSR_FILE=fleet-config.sh FSR_NEEDS="manifest-read.sh"
    FSR_CALL='fleet_local_epics'
    ;;
  notify-comment-api)
    FSR_FILE=fleet-notify.sh FSR_START='    local api="" cand' FSR_NEEDS="linear-api.sh"
    FSR_END='    if [ -z "$api" ]; then' FSR_END_MODE=pre FSR_END_INCL=0
    # shellcheck disable=SC2016
    FSR_POST='[ -z "$api" ] || source "$api"'
    ;;
  notify-hold-question)
    FSR_KIND=call FSR_FILE=fleet-notify.sh FSR_NEEDS="hold-question.sh"
    # shellcheck disable=SC2016
    FSR_CALL='_fleet_gate_held_question TST-1 "$FSR_LOG"'
    ;;
  dispatch-manifest-write)
    FSR_FILE=fleet-dispatch.sh FSR_START='  if ! declare -f get_epic_manifest_field' FSR_NEEDS="manifest-write.sh"
    ;;
  dispatch-dor)
    FSR_FILE=fleet-dispatch.sh FSR_START='  if ! declare -f ensure_ticket_readiness' FSR_NEEDS="dor-check.sh"
    ;;
  intervene-postmortem)
    FSR_KIND=call FSR_FILE=fleet-intervene.sh FSR_NEEDS="pipeline-postmortem.sh"
    FSR_CALL='FLEET_POSTMORTEM_ON_KILL=true _fleet_postmortem TST-1 /nonexistent/log /nonexistent/hb'
    ;;
  detect-blocked-by)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f get_ticket_manifest_field' FSR_NEEDS="manifest-read.sh"
    ;;
  detect-stalled-manifest)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f get_ticket_manifest_field' FSR_OCC=2 FSR_NEEDS="manifest-read.sh"
    ;;
  detect-scan-blocked)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f get_ticket_manifest_field' FSR_OCC=3 FSR_NEEDS="manifest-read.sh"
    ;;
  detect-initiative-dor)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f ensure_ticket_readiness' FSR_NEEDS="dor-check.sh"
    ;;
  detect-stalled-dor)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f ensure_ticket_readiness' FSR_OCC=2 FSR_NEEDS="dor-check.sh"
    ;;
  detect-flow)
    FSR_FILE=fleet-detect.sh FSR_START='  local _flow_sh=""' FSR_NEEDS="flow.sh"
    FSR_END='  [ -n "$_flow_sh" ] || return 0' FSR_END_MODE=pre FSR_END_INCL=0
    # shellcheck disable=SC2016
    FSR_POST='[ -z "$_flow_sh" ] || bash "$_flow_sh"'
    ;;
  detect-ticket-dir)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f resolve_ticket_dir' FSR_NEEDS="ticket-dir.sh"
    ;;
  detect-sweep-script)
    FSR_KIND=call FSR_FILE=fleet-detect.sh FSR_NEEDS="epic-cleanup-sweep.sh"
    # shellcheck disable=SC2016
    FSR_CALL='_fsr_p=$(_fleet_epic_cleanup_sweep_script) && bash "$_fsr_p"'
    ;;
  detect-sweep-create)
    FSR_KIND=call FSR_FILE=fleet-detect.sh FSR_NEEDS="create.sh"
    # shellcheck disable=SC2016
    FSR_CALL='_fsr_p=$(_fleet_epic_cleanup_sweep_create_sh) && bash "$_fsr_p"'
    ;;
  detect-sweep-notes)
    FSR_KIND=call FSR_FILE=fleet-detect.sh FSR_NEEDS="epic-review-notes.sh"
    # shellcheck disable=SC2016
    FSR_CALL='_fsr_p=$(_fleet_epic_cleanup_sweep_notes_script) && bash "$_fsr_p"'
    ;;
  detect-epic-linear-api)
    FSR_FILE=fleet-detect.sh FSR_START='  if ! declare -f get_issue' FSR_NEEDS="linear-api.sh"
    ;;
  detect-epic-libs)
    FSR_FILE=fleet-detect.sh FSR_START='  local _tap_lib' FSR_NEEDS="epic-branch.sh"
    FSR_END='  # Fail loud, not silently' FSR_END_MODE=pre FSR_END_INCL=0
    ;;
  *)
    echo "script-root-fixture: unknown site: $1" >&2
    return 2
    ;;
  esac
}

# fsr_slice <file> — the slice of the current site spec, on stdout.
fsr_slice() {
  awk -v s="$FSR_START" -v e="$FSR_END" -v mode="$FSR_END_MODE" -v incl="$FSR_END_INCL" -v occ="$FSR_OCC" '
    !on && index($0, s) == 1 { n++; if (n == occ) { on = 1; print; next } }
    on {
      hit = (mode == "eq") ? ($0 == e) : (index($0, e) == 1)
      if (hit) { if (incl == 1) print; done = 1; exit }
      print
    }
    END { if (!done) exit 3 }
  ' "$1"
}

# _fsr_stub <file> <mark> <label> <functions>
_fsr_stub() {
  local fn
  mkdir -p "$(dirname "$1")"
  {
    printf '#!/usr/bin/env bash\n'
    printf "printf '%%s\\\\n' '%s:%s' >>'%s'\n" "$2" "$3" "$FSR_PICK"
    for fn in $4; do
      [ "$fn" = "-" ] || printf '%s() { return 1; }\n' "$fn"
    done
  } >"$1"
}

# _fsr_stubs <base> plugin|synced <label>
_fsr_stubs() {
  local base="$1" kind="$2" label="$3" synced plugin fns
  while IFS=$'\t' read -r synced plugin fns; do
    if [ "$kind" = plugin ]; then
      _fsr_stub "$base/$plugin" "$synced" "$label" "$fns"
    else
      _fsr_stub "$base/$synced" "$synced" "$label" "$fns"
    fi
  done <<<"$FSR_FILES"
}

# _fsr_copy_fleet_lib <dir> — the real lib, tests left out.
_fsr_copy_fleet_lib() {
  mkdir -p "$1"
  (cd "$FSR_FLEET_LIB" && tar cf - --exclude=./tests .) | (cd "$1" && tar xf -)
}

# fsr_build <layout> <dir> — sets FSR_HOME, FSR_CWD, FSR_LIB (the fleet lib
# the lookups run from), FSR_PICK, FSR_ERR (the last driver's stderr),
# FSR_NAMED (the CLAUDE_SKILLS_LIB of the layout, or empty) and FSR_ROOT
# (empty until fsr_add_root).
fsr_build() {
  local layout="$1" dir="$2" inst
  FSR_HOME="$dir/home"
  FSR_CWD="$dir/neutral"
  FSR_PICK="$dir/pick"
  FSR_ERR="$dir/stderr.txt"
  FSR_NAMED=""
  FSR_ROOT=""
  mkdir -p "$FSR_HOME" "$FSR_CWD"
  : >"$FSR_PICK"
  case "$layout" in
  checkout | checkout-empty-home)
    FSR_LIB="$dir/co/fleet-controller/lib"
    _fsr_copy_fleet_lib "$FSR_LIB"
    _fsr_stubs "$dir/co/ticket-auto-pipeline" plugin checkout
    [ "$layout" = checkout-empty-home ] || _fsr_stubs "$FSR_HOME/.claude/skills" synced home
    ;;
  installed-home | installed-home-named)
    FSR_LIB="$dir/inst/fleet-controller/lib"
    _fsr_copy_fleet_lib "$FSR_LIB"
    _fsr_stubs "$FSR_HOME/.claude/skills" synced home
    if [ "$layout" = installed-home-named ]; then
      _fsr_stubs "$dir/named" synced named
      FSR_NAMED="$dir/named/lib"
    fi
    ;;
  synced-home)
    FSR_LIB="$FSR_HOME/.claude/skills/lib"
    _fsr_copy_fleet_lib "$FSR_LIB"
    _fsr_stubs "$FSR_HOME/.claude/skills" synced home
    ;;
  installed-cache)
    FSR_LIB="$dir/inst/fleet-controller/lib"
    _fsr_copy_fleet_lib "$FSR_LIB"
    inst="$FSR_HOME/.claude/plugins/cache/$FSR_MKT/ticket-auto-pipeline/9.9.9"
    mkdir -p "$inst/.claude-plugin"
    printf '{\n  "name": "ticket-auto-pipeline",\n  "version": "9.9.9"\n}\n' >"$inst/.claude-plugin/plugin.json"
    _fsr_stubs "$inst" plugin install
    printf '{"version": 2, "plugins": {"ticket-auto-pipeline@%s": [{"scope": "user", "installPath": "%s", "version": "9.9.9", "lastUpdated": "2026-01-01T00:00:00.000Z"}]}}\n' \
      "$FSR_MKT" "$inst" >"$FSR_HOME/.claude/plugins/installed_plugins.json"
    ;;
  installed-empty-home)
    FSR_LIB="$dir/inst/fleet-controller/lib"
    _fsr_copy_fleet_lib "$FSR_LIB"
    ;;
  *)
    echo "script-root-fixture: unknown layout: $layout" >&2
    return 2
    ;;
  esac
  return 0
}

# fsr_add_root <dir> [empty] — a script root in the synced layout with stubs
# labelled "root"; with `empty`, the folders and no file. Sets FSR_ROOT.
fsr_add_root() {
  FSR_ROOT="$1/script-root"
  mkdir -p "$FSR_ROOT/lib" "$FSR_ROOT/ticket-flow" "$FSR_ROOT/ticket-detect-resume" "$FSR_ROOT/ticket-create"
  [ "${2:-}" = empty ] || _fsr_stubs "$FSR_ROOT" synced root
}

# fsr_run <site> [NAME=value ...] — runs the driver for one site in the
# current layout. Prints the marks on one line ("none" when there are none).
# The driver's stderr is in $FSR_ERR.
fsr_run() {
  local site="$1"
  shift
  : >"$FSR_PICK"
  local -a envv=(PATH="$PATH" HOME="$FSR_HOME" LANG=C TICKET_LIB_SYNC_CHECK=off FSR_PICK="$FSR_PICK")
  [ -z "$FSR_NAMED" ] || envv+=(CLAUDE_SKILLS_LIB="$FSR_NAMED")
  (cd "$FSR_CWD" && env -i "${envv[@]}" "$@" bash "$_FSR_TESTS_DIR/script-root-driver.sh" "$FSR_LIB" "$site") \
    >/dev/null 2>"$FSR_ERR" </dev/null
  if [ -s "$FSR_PICK" ]; then
    paste -sd' ' "$FSR_PICK"
  else
    echo none
  fi
}
