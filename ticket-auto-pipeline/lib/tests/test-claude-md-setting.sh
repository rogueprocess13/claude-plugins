#!/usr/bin/env bash
# test-claude-md-setting.sh — the settings reader of workspace-claude-md:
# claude_md_setting, workspace_tickets_root and workspace_generated_part in
# lib/claude-md-field.sh, and the four pipeline readers that use it
# (record.sh record_field, design-ref.sh design_ref_root,
# pr-review-severity.sh, fast-path-threshold.sh).
#
# The key rule: with no generated file in the tickets root, every reader
# returns what it returned before, so $REPOS_ROOT/CLAUDE.md keeps winning.
# When origin/main is there, the readers of that tree are run on the same
# fixtures and their output is compared byte for byte.
#
# Usage: bash test-claude-md-setting.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$LIB_DIR/../.." && pwd)"

exec </dev/null

# Every input comes from what a case sets.
unset REPOS_ROOT FLEETD_WORKSPACE FLEETD_SCAN FLEET_CONTROL_STATE_DIR \
  FLEET_WORKER_EXCHANGE_DIR FLEET_PIPELINE_LOG_DIR DESIGN_ROOT RECORD_ALLOWED \
  RECORD_UAT_SYNTHETIC RECORD_BOARD_URL PR_REVIEW_FIX_SEVERITY \
  FAST_PATH_CONFIDENCE_THRESHOLD STATE_ROOT_LOG

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
FILTER="${1:-}"

_run() {
  local name="$1"
  shift
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

A64=$(printf 'a%.0s' $(seq 64))
B64=$(printf 'b%.0s' $(seq 64))

# The readers of origin/main, when that ref is there.
OLD_LIB=""
if git -C "$REPO_DIR" rev-parse -q --verify 'origin/main^{commit}' >/dev/null 2>&1 &&
  mkdir -p "$T/old" &&
  git -C "$REPO_DIR" archive origin/main ticket-auto-pipeline/lib 2>/dev/null | tar -x -C "$T/old" 2>/dev/null; then
  OLD_LIB="$T/old/ticket-auto-pipeline/lib"
else
  echo "note: origin/main not found; the byte comparison with its readers is skipped"
fi

# _ws <name> — a workspace: REPOS_ROOT=$T/<name>/git, tickets root
# $T/<name>/git/tickets anchored by the log-dir anchor. $REPOS_ROOT/CLAUDE.md
# declares the "repos" values. Prints the workspace path.
_ws() {
  local w="$T/$1"
  mkdir -p "$w/git/tickets/logs" "$w/git/.ticket-auto" "$w/git/design-repos"
  printf '%s\n' "$w/git/tickets/logs" >"$w/git/.ticket-auto/log-dir"
  cat >"$w/git/CLAUDE.md" <<'EOF'
# Repos root
`PR_REVIEW_FIX_SEVERITY` = `nit`
FAST_PATH_CONFIDENCE_THRESHOLD = 0.90
DESIGN_ROOT = design-repos
RECORD_BOARD_URL = https://linear.app/x/view/repos
EOF
  printf '%s\n' "$w"
}

# The tickets file's own values, all different from the repos ones.
_TICKETS_FIELDS='`PR_REVIEW_FIX_SEVERITY` = `minor`
FAST_PATH_CONFIDENCE_THRESHOLD = 0.75
DESIGN_ROOT = design-tickets
RECORD_BOARD_URL = https://linear.app/x/view/tickets
'

# _hand <dir> — a hand-written tickets file declaring the tickets values.
_hand() {
  printf '# Tickets\n%s' "$_TICKETS_FIELDS" >"$1/CLAUDE.md"
}

# _gen <dir> <generated part> [tail] [text hash] [form] — a generated file.
# The text hash defaults to the right one; form `draft2` drops template=.
_gen() {
  local dir="$1" part="$2" tail="${3:-}" hash="${4:-}" form="${5:-}"
  printf '%s' "$part" >"$T/.part"
  [ -n "$hash" ] || hash=$(sha256sum <"$T/.part" | cut -d' ' -f1)
  {
    cat "$T/.part"
    if [ "$form" = draft2 ]; then
      printf '<!-- workspace-claude-md END inputs=%s text=%s -->\n' "$A64" "$hash"
    else
      printf '<!-- workspace-claude-md END inputs=%s template=%s text=%s -->\n' "$A64" "$B64" "$hash"
    fi
    printf '%s' "$tail"
  } >"$dir/CLAUDE.md"
}

# _readers <lib dir> — the four readers' answers, one line each. Runs in a
# fresh shell with this shell's environment.
_readers() {
  bash -c '
    L="$1"
    source "$L/record.sh"
    source "$L/design-ref.sh"
    source "$L/pr-review-severity.sh"
    source "$L/fast-path-threshold.sh"
    echo "record=$(record_field RECORD_BOARD_URL)"
    echo "design=$(design_ref_root)"
    pr_review_severity_resolve
    echo "pr=$PR_REVIEW_FIX_THRESHOLD/$PR_REVIEW_FIX_THRESHOLD_SOURCE"
    fast_path_threshold_resolve
    echo "fp=$FAST_PATH_THRESHOLD/$FAST_PATH_THRESHOLD_SOURCE"
  ' _ "$1"
}

_expect_repos() { # <REPOS_ROOT>
  printf '%s\n' "record=https://linear.app/x/view/repos" "design=$1/design-repos" \
    "pr=nit/CLAUDE.md" "fp=0.90/CLAUDE.md"
}

_expect_tickets() { # <REPOS_ROOT>
  printf '%s\n' "record=https://linear.app/x/view/tickets" "design=$1/design-tickets" \
    "pr=minor/CLAUDE.md" "fp=0.75/CLAUDE.md"
}

_expect_default() {
  printf '%s\n' "record=" "design=" "pr=major/default" "fp=0.85/default"
}

# _same_as_old <expected> — the new readers give <expected>, and so do the
# readers of origin/main when they are there.
_same_as_old() {
  local want="$1" got old
  got=$(_readers "$LIB_DIR" 2>&1)
  if [ "$got" != "$want" ]; then
    printf '  new readers:\n%s\n  want:\n%s\n' "$got" "$want" >&2
    return 1
  fi
  [ -n "$OLD_LIB" ] || return 0
  old=$(_readers "$OLD_LIB" 2>&1)
  if [ "$old" != "$got" ]; then
    printf '  origin/main readers:\n%s\n' "$old" >&2
    return 1
  fi
}

_setting() { # claude_md_setting through a fresh shell: value, then rc=<n>
  bash -c 'source "$1/claude-md-field.sh"; shift; claude_md_setting "$@"; echo "rc=$?"' _ "$LIB_DIR" "$@"
}

# ── No generated file: the old answer, byte for byte ────────────────────────

test_no_generated_file_repos_root_wins() {
  local w
  w=$(_ws nogen)
  _hand "$w/git/tickets"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_no_tickets_file_repos_root_wins() {
  local w
  w=$(_ws notickets)
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_env_wins_over_both() {
  local w
  w=$(_ws envwins)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  (
    export REPOS_ROOT="$w/git" PR_REVIEW_FIX_SEVERITY=blocker FAST_PATH_CONFIDENCE_THRESHOLD=1.00 \
      DESIGN_ROOT=/srv/d RECORD_BOARD_URL=https://linear.app/x/view/env
    _same_as_old "$(printf '%s\n' record=https://linear.app/x/view/env design=/srv/d pr=blocker/env fp=1.00/env)"
  )
}

# ── A generated file: its generated part wins ───────────────────────────────

test_generated_part_wins() {
  local w
  w=$(_ws gen)
  _gen "$w/git/tickets" "# Generated
$_TICKETS_FIELDS"
  local got
  got=$(REPOS_ROOT="$w/git" _readers "$LIB_DIR" 2>&1)
  [ "$got" = "$(_expect_tickets "$w/git")" ] || {
    printf '%s\n' "$got" >&2
    return 1
  }
}

test_generated_draft2_marker_wins() {
  local w got
  w=$(_ws gen2)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS" "" "" draft2
  got=$(REPOS_ROOT="$w/git" _readers "$LIB_DIR" 2>&1)
  [ "$got" = "$(_expect_tickets "$w/git")" ]
}

test_key_only_in_tail_ignored() {
  local w got
  w=$(_ws tailonly)
  _gen "$w/git/tickets" "# Generated, no settings
" "$_TICKETS_FIELDS"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_key_missing_from_generated_part_falls_through() {
  local w got
  w=$(_ws partial)
  _gen "$w/git/tickets" '`PR_REVIEW_FIX_SEVERITY` = `minor`
'
  got=$(REPOS_ROOT="$w/git" _readers "$LIB_DIR" 2>&1)
  [ "$got" = "$(printf '%s\n' "record=https://linear.app/x/view/repos" \
    "design=$w/git/design-repos" "pr=minor/CLAUDE.md" "fp=0.90/CLAUDE.md")" ]
}

test_duplicate_key_in_tail_generated_value() {
  local w ok=1
  w=$(_ws dup)
  _gen "$w/git/tickets" 'PR_REVIEW_FIX_SEVERITY = major
' 'PR_REVIEW_FIX_SEVERITY = nit
'
  [ "$(REPOS_ROOT="$w/git" _setting PR_REVIEW_FIX_SEVERITY)" = "$(printf 'major\nrc=0')" ] || ok=0
  # A whole-file reader takes the first match: the generated part's.
  [ "$(bash -c 'source "$1/claude-md-field.sh"; claude_md_field "$2" PR_REVIEW_FIX_SEVERITY' _ \
    "$LIB_DIR" "$w/git/tickets/CLAUDE.md")" = major ] || ok=0
  [ "$ok" -eq 1 ]
}

# ── Files that are not generated files ──────────────────────────────────────

test_forged_marker_wrong_hash() {
  local w
  w=$(_ws forged)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS" "" "$(printf 'c%.0s' $(seq 64))"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_two_marker_lines_not_generated() {
  local w
  w=$(_ws twomarks)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS" "<!-- workspace-claude-md END inputs=$A64 text=$B64 -->
"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_marker_not_anchored_not_generated() {
  local w
  w=$(_ws unanchored)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  sed -i 's/^<!-- workspace-claude-md END/  <!-- workspace-claude-md END/' "$w/git/tickets/CLAUDE.md"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_link_at_tickets_file_not_read() {
  local w
  w=$(_ws link)
  mkdir -p "$w/elsewhere"
  _gen "$w/elsewhere" "$_TICKETS_FIELDS"
  ln -s "$w/elsewhere/CLAUDE.md" "$w/git/tickets/CLAUDE.md"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

# ── The tickets root ────────────────────────────────────────────────────────

test_pwd_never_used() {
  local w ok=1
  w=$(_ws pwd)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  # A repository folder with a CLAUDE.md, no REPOS_ROOT, no FLEETD_WORKSPACE.
  (cd "$w/git/tickets" && _same_as_old "$(_expect_default)") || ok=0
  (cd "$w/git/tickets" && bash -c 'source "$1/claude-md-field.sh"; workspace_tickets_root; echo "rc=$?"' _ "$LIB_DIR") |
    grep -qx 'rc=1' || ok=0
  [ "$ok" -eq 1 ]
}

test_control_run_caller_skips_anchor() {
  local w ok=1 var
  w=$(_ws control)
  # A worker re-pointed the anchor at its own folder, holding a generated file.
  mkdir -p "$w/planted/logs"
  printf '%s\n' "$w/planted/logs" >"$w/git/.ticket-auto/log-dir"
  _gen "$w/planted" "$_TICKETS_FIELDS"
  [ "$(REPOS_ROOT="$w/git" bash -c 'source "$1/claude-md-field.sh"; workspace_tickets_root' _ "$LIB_DIR")" = "$w/planted" ] || ok=0
  for var in FLEET_CONTROL_STATE_DIR FLEETD_SCAN; do
    (
      export REPOS_ROOT="$w/git"
      printf -v "$var" %s "$T/ctl"
      export "${var?}"
      [ "$(bash -c 'source "$1/claude-md-field.sh"; workspace_tickets_root; echo "rc=$?"' _ "$LIB_DIR")" = rc=1 ] &&
        _same_as_old "$(_expect_repos "$w/git")"
    ) || ok=0
  done
  [ "$ok" -eq 1 ]
}

test_fleetd_workspace_stops_there() {
  local w ok=1
  w=$(_ws fleetd)
  # The anchor names a generated file; FLEETD_WORKSPACE names a folder
  # without CLAUDE.md. The resolver stops at FLEETD_WORKSPACE.
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  mkdir -p "$w/named"
  (
    export REPOS_ROOT="$w/git" FLEETD_WORKSPACE="$w/named"
    [ "$(bash -c 'source "$1/claude-md-field.sh"; workspace_tickets_root' _ "$LIB_DIR")" = "$w/named" ] &&
      _same_as_old "$(_expect_repos "$w/git")"
  ) || ok=0
  # A relative FLEETD_WORKSPACE is not taken.
  (
    export REPOS_ROOT="$w/git" FLEETD_WORKSPACE="named"
    [ "$(bash -c 'source "$1/claude-md-field.sh"; workspace_tickets_root' _ "$LIB_DIR")" = "$w/git/tickets" ]
  ) || ok=0
  # An absolute FLEETD_WORKSPACE that holds a generated file is read.
  _gen "$w/named" "$_TICKETS_FIELDS"
  [ "$(REPOS_ROOT="$w/git" FLEETD_WORKSPACE="$w/named" _setting FAST_PATH_CONFIDENCE_THRESHOLD)" = "$(printf '0.75\nrc=0')" ] || ok=0
  [ "$ok" -eq 1 ]
}

test_anchor_not_named_logs() {
  local w
  w=$(_ws notlogs)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  mkdir -p "$w/git/tickets/state"
  printf '%s\n' "$w/git/tickets/state" >"$w/git/.ticket-auto/log-dir"
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")")
}

test_resolver_writes_nothing() {
  local w before after ok=1
  w=$(_ws nowrite)
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  rm -rf "$w/git/.ticket-auto" "$w/git/tickets/logs"
  before=$(cd "$w" && find . -printf '%p %s %m %T@\n' | sort)
  (export REPOS_ROOT="$w/git" && _same_as_old "$(_expect_repos "$w/git")") || ok=0
  REPOS_ROOT="$w/git" _setting PR_REVIEW_FIX_SEVERITY >/dev/null
  after=$(cd "$w" && find . -printf '%p %s %m %T@\n' | sort)
  [ "$before" = "$after" ] || ok=0
  [ ! -e "$w/git/.ticket-auto" ] && [ ! -e "$w/git/tickets/logs" ] || ok=0
  # With the anchor and a generated file too.
  mkdir -p "$w/git/.ticket-auto" "$w/git/tickets/logs"
  printf '%s\n' "$w/git/tickets/logs" >"$w/git/.ticket-auto/log-dir"
  before=$(cd "$w" && find . -printf '%p %s %m %T@\n' | sort)
  REPOS_ROOT="$w/git" _readers "$LIB_DIR" >/dev/null 2>&1
  after=$(cd "$w" && find . -printf '%p %s %m %T@\n' | sort)
  [ "$before" = "$after" ] || ok=0
  [ "$ok" -eq 1 ]
}

# ── Contract of the function ────────────────────────────────────────────────

test_no_stderr_in_command_substitution() {
  local w state err
  w=$(_ws quiet)
  for state in hand gen forged; do
    case "$state" in
    hand) _hand "$w/git/tickets" ;;
    gen) _gen "$w/git/tickets" "$_TICKETS_FIELDS" ;;
    forged) _gen "$w/git/tickets" "$_TICKETS_FIELDS" "" "$B64" ;;
    esac
    err=$(REPOS_ROOT="$w/git" bash -c '
      source "$1/claude-md-field.sh"
      a=$(claude_md_setting PR_REVIEW_FIX_SEVERITY)
      b=$(claude_md_setting PR_REVIEW_FIX_SEVERITY)
      c=$(claude_md_setting NOT_DECLARED_ANYWHERE)
      d=$(claude_md_setting_source DESIGN_ROOT)
    ' _ "$LIB_DIR" 2>&1 >/dev/null)
    [ -z "$err" ] || {
      printf '  stderr (%s): %s\n' "$state" "$err" >&2
      return 1
    }
    err=$(REPOS_ROOT="$w/git" _readers "$LIB_DIR" 2>&1 >/dev/null)
    [ -z "$err" ] || return 1
  done
}

test_repos_root_key_refused() {
  local w ok=1
  w=$(_ws usage)
  [ "$(REPOS_ROOT="$w/git" _setting REPOS_ROOT 2>&1)" = rc=2 ] || ok=0
  [ "$(REPOS_ROOT="$w/git" _setting 'BAD KEY' 2>&1)" = rc=2 ] || ok=0
  [ "$(REPOS_ROOT="$w/git" _setting '' 2>&1)" = rc=2 ] || ok=0
  [ "$(REPOS_ROOT="$w/git" _setting NOT_DECLARED 2>&1)" = rc=1 ] || ok=0
  # record_field REPOS_ROOT keeps its own read.
  printf 'REPOS_ROOT = /declared\n' >>"$w/git/CLAUDE.md"
  [ "$(REPOS_ROOT="$w/git" bash -c 'source "$1/record.sh"; record_field REPOS_ROOT' _ "$LIB_DIR")" = "$w/git" ] || ok=0
  [ "$ok" -eq 1 ]
}

test_setting_source_names_the_file() {
  local w ok=1
  w=$(_ws source)
  _gen "$w/git/tickets" 'PR_REVIEW_FIX_SEVERITY = minor
'
  [ "$(REPOS_ROOT="$w/git" bash -c 'source "$1/claude-md-field.sh"; claude_md_setting_source PR_REVIEW_FIX_SEVERITY' _ "$LIB_DIR")" = "$w/git/tickets/CLAUDE.md" ] || ok=0
  [ "$(REPOS_ROOT="$w/git" bash -c 'source "$1/claude-md-field.sh"; claude_md_setting_source FAST_PATH_CONFIDENCE_THRESHOLD' _ "$LIB_DIR")" = "$w/git/CLAUDE.md" ] || ok=0
  [ "$(REPOS_ROOT="$w/git" FAST_PATH_CONFIDENCE_THRESHOLD=0.9 bash -c 'source "$1/claude-md-field.sh"; claude_md_setting_source FAST_PATH_CONFIDENCE_THRESHOLD' _ "$LIB_DIR")" = env ] || ok=0
  [ "$ok" -eq 1 ]
}

test_hand_written_file_never_hashed() {
  local w real log ok=1
  w=$(_ws nohash)
  # The hash is taken by the python3 reader: count its starts.
  real=$(command -v python3)
  mkdir -p "$T/stub"
  log="$T/stub/calls"
  printf '#!/usr/bin/env bash\necho call >>"%s"\nexec "%s" "$@"\n' "$log" "$real" >"$T/stub/python3"
  chmod +x "$T/stub/python3"
  _hand "$w/git/tickets"
  : >"$log"
  REPOS_ROOT="$w/git" PATH="$T/stub:$PATH" _readers "$LIB_DIR" >/dev/null 2>&1
  [ ! -s "$log" ] || ok=0
  # Nor is log-dir.sh loaded for it.
  [ "$(REPOS_ROOT="$w/git" bash -c 'source "$1/claude-md-field.sh"; x=$(claude_md_setting PR_REVIEW_FIX_SEVERITY); declare -F _tld_anchor_read wz_view | wc -l' _ "$LIB_DIR")" = 0 ] || ok=0
  # The stub does count: a generated file is hashed.
  _gen "$w/git/tickets" "$_TICKETS_FIELDS"
  REPOS_ROOT="$w/git" PATH="$T/stub:$PATH" _setting PR_REVIEW_FIX_SEVERITY >/dev/null 2>&1
  [ -s "$log" ] || ok=0
  [ "$ok" -eq 1 ]
}

# ── Managed: control's record decides ───────────────────────────────────────

# _managed <REPOS_ROOT> <exchange dir> <key> [control uid] — claude_md_setting
# in a shell that believes it is in a managed deployment whose control user is
# <control uid> (default: this user). Bounded: a read that blocks fails.
_managed() {
  REPOS_ROOT="$1" FLEET_WORKER_EXCHANGE_DIR="$2" timeout 20 bash -c '
    source "$3/claude-md-field.sh"
    source "$3/log-dir.sh"
    _SECRET_FILE_DEPLOYMENT="$4"
    wz_managed() { return 0; }
    control_uid="$6"
    wz_control_uid() { echo "$control_uid"; }
    claude_md_setting "$5"
    echo "rc=$?"
  ' _ "$1" "$2" "$LIB_DIR" "$T/deployment.json" "$3" "${4:-$(id -u)}"
}

test_managed_record_decides() {
  local w ex part sum ok=1
  w=$(_ws managed)
  ex="$w/exchange"
  mkdir -p "$ex"
  printf '{}\n' >"$T/deployment.json"
  part='PR_REVIEW_FIX_SEVERITY = minor
'
  _gen "$w/git/tickets" "$part"
  sum=$(printf '%s' "$part" | sha256sum | cut -d' ' -f1)
  # No record: step 3.
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  # The record matches: the generated part counts.
  printf '{"v": 1, "gen_sha256": "%s"}\n' "$sum" >"$ex/workspace-claude-md.json"
  chmod 600 "$ex/workspace-claude-md.json"
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY)" = "$(printf 'minor\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  # A worker rewrote a field and recomputed the marker: the record differs.
  _gen "$w/git/tickets" 'PR_REVIEW_FIX_SEVERITY = blocker
'
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  # A record others may write is not read.
  _gen "$w/git/tickets" "$part"
  chmod 666 "$ex/workspace-claude-md.json"
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY 2>/dev/null)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  chmod 620 "$ex/workspace-claude-md.json"
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY 2>/dev/null)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  # A record not owned by control's user or root (here: control is another
  # user, so this user's file stands for a worker's) is not read.
  chmod 600 "$ex/workspace-claude-md.json"
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY 4242)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  # No known control user: no record.
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY not-a-uid)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  [ "$ok" -eq 1 ]
}

test_managed_no_record_tickets_file_not_opened() {
  local w ex ok=1
  w=$(_ws managedfifo)
  ex="$w/exchange"
  mkdir -p "$ex"
  printf '{}\n' >"$T/deployment.json"
  # A named pipe at the tickets file: opening it for reading would block.
  mkfifo "$w/git/tickets/CLAUDE.md"
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  # With a record, the reader opens it without waiting and refuses it.
  printf '{"gen_sha256": "%s"}\n' "$A64" >"$ex/workspace-claude-md.json"
  chmod 600 "$ex/workspace-claude-md.json"
  [ "$(_managed "$w/git" "$ex" PR_REVIEW_FIX_SEVERITY)" = "$(printf 'nit\nrc=0')" ] || {
    echo "  line $LINENO" >&2
    ok=0
  }
  [ "$ok" -eq 1 ]
}

for fn in \
  test_no_generated_file_repos_root_wins \
  test_no_tickets_file_repos_root_wins \
  test_env_wins_over_both \
  test_generated_part_wins \
  test_generated_draft2_marker_wins \
  test_key_only_in_tail_ignored \
  test_key_missing_from_generated_part_falls_through \
  test_duplicate_key_in_tail_generated_value \
  test_forged_marker_wrong_hash \
  test_two_marker_lines_not_generated \
  test_marker_not_anchored_not_generated \
  test_link_at_tickets_file_not_read \
  test_pwd_never_used \
  test_control_run_caller_skips_anchor \
  test_fleetd_workspace_stops_there \
  test_anchor_not_named_logs \
  test_resolver_writes_nothing \
  test_no_stderr_in_command_substitution \
  test_repos_root_key_refused \
  test_setting_source_names_the_file \
  test_hand_written_file_never_hashed \
  test_managed_record_decides \
  test_managed_no_record_tickets_file_not_opened; do
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
