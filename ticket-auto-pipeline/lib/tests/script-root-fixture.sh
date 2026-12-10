#!/usr/bin/env bash
# script-root-fixture.sh — instrumented layouts and lookup drivers for the
# script-root tests (test-script-root-unset.sh, test-script-root-set.sh).
# Not a test. Sourced; sets no shell options.
#
# A layout is a scratch tree in which every place a lookup may read holds its
# own copy of every looked-up file. A driver runs one lookup of the real code
# and says which copy it took:
#
#   checkout   the plugin folder the script runs from, when that is a checkout
#   home       <HOME>/.claude/skills (the synced folder)
#   install    the folder the install record names (plugin cache)
#   root       the script root of the "set" tests
#   none       nothing found
#
# Lookups that are functions are driven as a slice of the function's own text
# (the files around them start processes, read the network or exit when
# sourced). Lookups at a script's top level are driven by running the script;
# the copies they would run are stubs that write their own label.
#
# A driver's environment is cleared: PATH, HOME, the sync switch, the pick
# file and the names the caller lists. Never the real HOME.

_SRF_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRF_PLUGIN_DIR="$(cd "$_SRF_TESTS_DIR/../.." && pwd)"
SRF_MKT="test-marketplace"

# site<TAB>file inside a plugin folder<TAB>file inside the synced layout
SRF_SITES="events-workflow	skills/ticket-flow/workflow.json	ticket-flow/workflow.json
linear-driver-workflow	skills/ticket-flow/workflow.json	ticket-flow/workflow.json
recorder-workflow	skills/ticket-flow/workflow.json	ticket-flow/workflow.json
linear-labels-workflow	skills/ticket-flow/workflow.json	ticket-flow/workflow.json
preamble-workflow	skills/ticket-flow/workflow.json	ticket-flow/workflow.json
preamble-validate	skills/ticket-flow/validate-linear-config.sh	ticket-flow/validate-linear-config.sh
gate-check-flow	skills/ticket-flow/flow.sh	ticket-flow/flow.sh
flow-run-flow	skills/ticket-flow/flow.sh	ticket-flow/flow.sh
finalize-postmortem	lib/pipeline-postmortem.sh	lib/pipeline-postmortem.sh
finalize-drain	skills/ticket-flow/outbox-drain.sh	ticket-flow/outbox-drain.sh
outbox-drain-lib	lib/board-drivers	lib/board-drivers"

SRF_LAYOUTS="checkout checkout-empty-home home-only installed-home installed-cache stale-home-run-home stale-home-run-install"

srf_site_names() { cut -f1 <<<"$SRF_SITES"; }

# srf_site_rel <site> plugin|synced
srf_site_rel() {
  local s p h
  while IFS=$'\t' read -r s p h; do
    if [ "$s" = "$1" ]; then
      if [ "$2" = plugin ]; then printf '%s\n' "$p"; else printf '%s\n' "$h"; fi
      return 0
    fi
  done <<<"$SRF_SITES"
  return 1
}

# _srf_copy_lib <dir> — the real lib, tests left out.
_srf_copy_lib() {
  mkdir -p "$1"
  (cd "$SRF_PLUGIN_DIR/lib" && tar cf - --exclude=./tests .) | (cd "$1" && tar xf -)
}

# _srf_stub <file> <site> <label> — a script that writes "<site>:<label>".
_srf_stub() {
  mkdir -p "$(dirname "$1")"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s:%s" >>"${SRF_PICK:?}"\nexit 0\n' "$2" "$3" >"$1"
}

# _srf_markers <base> plugin|synced <label>
_srf_markers() {
  local base="$1" kind="$2" label="$3" tf
  if [ "$kind" = plugin ]; then tf="$base/skills/ticket-flow"; else tf="$base/ticket-flow"; fi
  mkdir -p "$tf" "$base/lib/board-drivers"
  printf '{"srf_marker": "%s"}\n' "$label" >"$tf/workflow.json"
  _srf_stub "$tf/flow.sh" flow "$label"
  _srf_stub "$tf/validate-linear-config.sh" validate "$label"
  _srf_stub "$tf/outbox-drain.sh" drain "$label"
  _srf_stub "$base/lib/pipeline-postmortem.sh" postmortem "$label"
}

# _srf_plugin <dir> <label> — a plugin folder: manifest, lib, marker copies.
_srf_plugin() {
  mkdir -p "$1/.claude-plugin"
  printf '{\n  "name": "ticket-auto-pipeline",\n  "version": "9.9.9"\n}\n' >"$1/.claude-plugin/plugin.json"
  _srf_copy_lib "$1/lib"
  _srf_markers "$1" plugin "$2"
}

_srf_synced() {
  _srf_copy_lib "$SRF_HOME/.claude/skills/lib"
  _srf_markers "$SRF_HOME/.claude/skills" synced home
}

_srf_install() {
  SRF_INSTALL="$SRF_HOME/.claude/plugins/cache/$SRF_MKT/ticket-auto-pipeline/9.9.9"
  _srf_plugin "$SRF_INSTALL" install
  printf '{"version": 2, "plugins": {"ticket-auto-pipeline@%s": [{"scope": "user", "installPath": "%s", "version": "9.9.9", "lastUpdated": "2026-01-01T00:00:00.000Z"}]}}\n' \
    "$SRF_MKT" "$SRF_INSTALL" >"$SRF_HOME/.claude/plugins/installed_plugins.json"
}

# srf_build <layout> <dir> — sets SRF_HOME, SRF_CWD, SRF_LIB (the lib the
# lookups run from), SRF_FLOWDIR (the ticket-flow folder beside it),
# SRF_CHECKOUT, SRF_INSTALL, SRF_ROOT (empty when the layout has none), and
# SRF_ERR (the file that holds the last lookup's stderr; its exit code is in
# $SRF_CWD/rc.txt).
srf_build() {
  local layout="$1" dir="$2"
  SRF_HOME="$dir/home"
  SRF_CWD="$dir/neutral"
  SRF_CHECKOUT=""
  SRF_INSTALL=""
  SRF_ROOT=""
  mkdir -p "$SRF_HOME" "$SRF_CWD"
  SRF_ERR="$SRF_CWD/stderr.txt"
  case "$layout" in
  checkout)
    SRF_CHECKOUT="$dir/co/ticket-auto-pipeline"
    _srf_plugin "$SRF_CHECKOUT" checkout
    _srf_synced
    _srf_install
    SRF_LIB="$SRF_CHECKOUT/lib"
    SRF_FLOWDIR="$SRF_CHECKOUT/skills/ticket-flow"
    ;;
  checkout-empty-home)
    SRF_CHECKOUT="$dir/co/ticket-auto-pipeline"
    _srf_plugin "$SRF_CHECKOUT" checkout
    SRF_LIB="$SRF_CHECKOUT/lib"
    SRF_FLOWDIR="$SRF_CHECKOUT/skills/ticket-flow"
    ;;
  home-only)
    _srf_synced
    SRF_LIB="$SRF_HOME/.claude/skills/lib"
    SRF_FLOWDIR="$SRF_HOME/.claude/skills/ticket-flow"
    ;;
  installed-home | stale-home-run-home)
    _srf_synced
    _srf_install
    SRF_LIB="$SRF_HOME/.claude/skills/lib"
    SRF_FLOWDIR="$SRF_HOME/.claude/skills/ticket-flow"
    ;;
  installed-cache | stale-home-run-install)
    _srf_synced
    _srf_install
    SRF_LIB="$SRF_INSTALL/lib"
    SRF_FLOWDIR="$SRF_INSTALL/skills/ticket-flow"
    ;;
  *)
    echo "script-root-fixture: unknown layout: $layout" >&2
    return 2
    ;;
  esac
  case "$layout" in
  stale-home-*)
    # An older synced folder: no plugin-root.sh, and (as in every layout) a
    # workflow.json that is not the one beside the running script.
    rm -f "$SRF_HOME/.claude/skills/lib/plugin-root.sh"
    printf '{"srf_marker": "home", "srf_stale": true}\n' >"$SRF_HOME/.claude/skills/ticket-flow/workflow.json"
    ;;
  esac
  return 0
}

# srf_add_root <dir> — a script root in the synced layout plus
# lib/board-drivers/, with marker copies labelled "root". Sets SRF_ROOT.
srf_add_root() {
  SRF_ROOT="$1/script-root"
  _srf_copy_lib "$SRF_ROOT/lib"
  _srf_markers "$SRF_ROOT" synced root
  mkdir -p "$SRF_ROOT/ticket-detect-resume"
}

# srf_loc_path <site> <label> — where that label's copy of the site's file is.
srf_loc_path() {
  case "$2" in
  checkout) printf '%s/%s\n' "$SRF_CHECKOUT" "$(srf_site_rel "$1" plugin)" ;;
  install) printf '%s/%s\n' "$SRF_INSTALL" "$(srf_site_rel "$1" plugin)" ;;
  home) printf '%s/.claude/skills/%s\n' "$SRF_HOME" "$(srf_site_rel "$1" synced)" ;;
  root) printf '%s/%s\n' "$SRF_ROOT" "$(srf_site_rel "$1" synced)" ;;
  *) return 1 ;;
  esac
}

_srf_real() {
  local d b
  d=$(dirname "$1")
  b=$(basename "$1")
  d=$(cd "$d" 2>/dev/null && pwd -P) || {
    printf '%s\n' "$1"
    return 0
  }
  printf '%s/%s\n' "$d" "$b"
}

# srf_label <path> — the label of the place a path is in.
srf_label() {
  local p r label
  p=$(_srf_real "$1")
  for label in root checkout install home; do
    case "$label" in
    root) r="$SRF_ROOT" ;;
    checkout) r="$SRF_CHECKOUT" ;;
    install) r="$SRF_INSTALL" ;;
    home) r="$SRF_HOME/.claude/skills" ;;
    esac
    [ -n "$r" ] || continue
    r=$(_srf_real "$r")
    case "$p" in "$r"/*)
      printf '%s\n' "$label"
      return 0
      ;;
    esac
  done
  printf 'other\n'
}

# _srf_slice <file> <function> — the function's own text.
_srf_slice() {
  awk -v fn="$2() {" '$0 == fn {p = 1} p {print} p && $0 == "}" {exit}' "$1"
}

# srf_drivers <dir> — write one driver per function site, from the code as it
# is in this tree.
srf_drivers() {
  local d="$1" lib="$SRF_PLUGIN_DIR/lib" od="$SRF_PLUGIN_DIR/skills/ticket-flow/outbox-drain.sh"
  mkdir -p "$d"
  {
    printf '_EV_LIB_DIR="$SRF_LIB"\n'
    _srf_slice "$lib/events.sh" _events_resolve_workflow_json
    printf '_events_resolve_workflow_json\n'
  } >"$d/events-workflow.sh"
  {
    printf '_LD_LIB_DIR="$SRF_LIB"\n'
    _srf_slice "$lib/board-drivers/linear.sh" _linear_driver_resolve_workflow_json
    printf '_linear_driver_resolve_workflow_json\n'
  } >"$d/linear-driver-workflow.sh"
  {
    printf '_RD_LIB_DIR="$SRF_LIB"\n'
    _srf_slice "$lib/board-drivers/recorder.sh" _recorder_workflow_json
    printf '_recorder_workflow_json\n'
  } >"$d/recorder-workflow.sh"
  {
    printf '_LL_DIR="$SRF_LIB"\n'
    _srf_slice "$lib/linear-labels.sh" _ll_workflow_json
    printf '_ll_workflow_json\n'
  } >"$d/linear-labels-workflow.sh"
  {
    printf '_TP_LIB_DIR="$SRF_LIB"\n'
    _srf_slice "$lib/ticket-preamble.sh" _tp_state_machine
    printf '_tp_state_machine\n'
  } >"$d/preamble-workflow.sh"
  {
    printf '_TP_LIB_DIR="$SRF_LIB"\n'
    _srf_slice "$lib/ticket-preamble.sh" _tp_validate_script
    printf '_tp_validate_script\n'
  } >"$d/preamble-validate.sh"
  {
    printf 'SCRIPT_DIR="$SRF_LIB"\nLIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"\n'
    _srf_slice "$lib/gate-check.sh" _resolve_flow_sh
    printf '_resolve_flow_sh\n'
  } >"$d/gate-check-flow.sh"
  {
    printf '_OD_DIR="$SRF_FLOWDIR"\n'
    _srf_slice "$od" _outbox_drain_lib_complete
    _srf_slice "$od" _outbox_drain_resolve_lib_dir
    printf '_outbox_drain_resolve_lib_dir\n'
  } >"$d/outbox-drain-lib.sh"
  local f
  for f in "$d"/*.sh; do
    [ "$(wc -l <"$f")" -ge 4 ] || {
      echo "script-root-fixture: empty slice in $f" >&2
      return 1
    }
  done
}

# srf_pick <site> <drivers dir> [NAME=value ...] — run one lookup. Prints the
# label of the copy it took ("none" for nothing; "<label>!absent" when the
# lookup named a file that is not there).
srf_pick() {
  local site="$1" drv="$2" out pick
  shift 2
  pick="$SRF_CWD/pick.txt"
  : >"$pick"
  : >"$SRF_ERR"
  SRF_RC=0
  local -a envv=(PATH="$PATH" HOME="$SRF_HOME" TICKET_LIB_SYNC_CHECK=off SRF_PICK="$pick"
    SRF_LIB="$SRF_LIB" SRF_FLOWDIR="$SRF_FLOWDIR" "$@")
  case "$site" in
  flow-run-flow)
    (cd "$SRF_CWD" && env -i "${envv[@]}" bash "$SRF_LIB/flow-run.sh" TST-1 srf-probe) >/dev/null 2>"$SRF_ERR" || SRF_RC=$?
    out=$(sed -n 's/^flow://p' "$pick" | head -1)
    ;;
  finalize-postmortem | finalize-drain)
    : >"$SRF_CWD/TST-1-pipeline.log"
    (cd "$SRF_CWD" && env -i "${envv[@]}" bash "$SRF_LIB/pipeline-finalize.sh" TST-1 0 "$SRF_CWD/TST-1-pipeline.log") >/dev/null 2>"$SRF_ERR" || SRF_RC=$?
    if [ "$site" = finalize-postmortem ]; then
      out=$(sed -n 's/^postmortem://p' "$pick" | head -1)
    else
      out=$(sed -n 's/^drain://p' "$pick" | head -1)
    fi
    ;;
  *)
    out=$(cd "$SRF_CWD" && env -i "${envv[@]}" bash "$drv/$site.sh" 2>"$SRF_ERR") || SRF_RC=$?
    if [ -n "$out" ]; then
      if [ -e "$out" ]; then
        out=$(srf_label "$out")
      else
        out="$(srf_label "$out")!absent"
      fi
    fi
    ;;
  esac
  printf '%s\n' "$SRF_RC" >"$SRF_CWD/rc.txt"
  printf '%s\n' "${out:-none}"
}

# srf_chain <site> <drivers dir> [NAME=value ...] — the lookup's whole order
# in the built layout: take the pick, put that copy aside, ask again, until
# nothing is found. Prints e.g. "checkout>home>none". Every copy is put back.
srf_chain() {
  local site="$1" drv="$2" chain="" label path i seen=" "
  local -a aside=()
  shift 2
  for i in 1 2 3 4 5 6; do
    label=$(srf_pick "$site" "$drv" "$@")
    chain="${chain:+$chain>}$label"
    case "$label" in none | other | *'!absent') break ;; esac
    case "$seen" in *" $label "*)
      chain="$chain>LOOP"
      break
      ;;
    esac
    seen="$seen$label "
    path=$(srf_loc_path "$site" "$label") || break
    [ -e "$path" ] || break
    mv "$path" "$path.srf-aside"
    aside+=("$path")
  done
  for path in "${aside[@]}"; do mv "$path.srf-aside" "$path"; done
  printf '%s\n' "$chain"
}
