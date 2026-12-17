#!/usr/bin/env bash
# openspec-tracking-check.sh — deterministic durability guard for openspec plan
# artifacts (issue #363, OPENSPEC_ARTIFACTS_UNTRACKED).
#
# openspec/changes/{change-name}/ is the plan of record for a complex ticket —
# proposal, design.md, tasks.md, and spec deltas. The tickets repo (the
# workspace whose basename the shared preamble Guard requires to be
# "tickets") is the pipeline's canonical durable home for these directories:
# both ticket-appraise-exec and ticket-implement resolve `openspec/changes/*/`
# relative to that same CWD. Durability was previously assumed, never
# enforced — a ticket workspace repo whose root .gitignore blanket-ignores
# `openspec/` (a pattern that predates this requirement, often copied from a
# code-repo template where the pipeline never writes openspec artifacts at
# all) silently swallows every change dir `git add` would otherwise pick up,
# and nothing downstream ever notices.
#
# Deliberately scoped to the tickets repo only — never the code repos a
# ticket touches. If a code repo's own `openspec/` ignore is deliberate (its
# own unrelated openspec dogfooding, if any), that is not this script's
# concern; it never runs `git` inside anything but the tickets repo CWD.
#
# Four subcommands:
#   commit  — idempotent `git add -f` + commit of one change dir. Called by
#             ticket-appraise-exec immediately after the artifact is written.
#             Always runs against CWD — callers must invoke it from the
#             tickets repo (no --root; it is meant to run right after the
#             artifact is written, before any worktree cd happens).
#   assert  — read-only tracked/untracked check for one ticket's change dir.
#             Called by ticket-implement's close-out to warn (never gate-stop)
#             when the artifact that drove the implementation was never
#             persisted. Accepts --root <path> so a caller does not have to
#             trust ambient CWD after an earlier step `cd`'d into a code
#             worktree — pass the tickets repo path explicitly.
#   assert-warn — ticket-implement Step 5.5 in one call
#             (skill-deterministic-extraction 5): derives --expect (no
#             simple-fix.md plan → expect a change dir), runs assert, and on a
#             non-zero status writes the OPENSPEC_ARTIFACT_UNTRACKED gate-warn
#             and the notes.md durability-warning entry. Never gate-stops.
#   audit   — one-off sweep of every openspec/changes/*/ dir under a tickets
#             repo (--root <path>, default CWD), for detecting pre-existing
#             untracked artifacts.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
# control_git / control_git_legacy: the two names this file uses for git
# (lib/control-git.sh, control-trust-audit S8). With that file missing both
# names fail closed (exit 127): git is never run in its place.
# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

if ! declare -f control_git >/dev/null 2>&1; then
  if [ -f "$(dirname "${BASH_SOURCE[0]}")/control-git.sh" ]; then
    # shellcheck source=control-git.sh
    source "$(dirname "${BASH_SOURCE[0]}")/control-git.sh"
  fi
fi
if ! declare -f control_git >/dev/null 2>&1; then
  control_git() {
    echo "control_git: lib/control-git.sh is missing beside ${BASH_SOURCE[0]}: nothing was run in its place" >&2
    return 127
  }
  control_git_legacy() { control_git; }
fi

set -eo pipefail

_OTC_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_OTC_LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
if [ -f "$_OTC_LIB_DIR/heartbeat.sh" ]; then
  source "$_OTC_LIB_DIR/heartbeat.sh"
elif [ -f "$_OTC_SCRIPT_DIR/heartbeat.sh" ]; then
  source "$_OTC_SCRIPT_DIR/heartbeat.sh"
fi
# The one change-dir resolver (whole-ID match, review finding DET-IP-2).
# Prefer the copy beside this script so both come from the same version.
if [ -f "$_OTC_SCRIPT_DIR/ticket-dir.sh" ]; then
  source "$_OTC_SCRIPT_DIR/ticket-dir.sh"
elif [ -f "$_OTC_LIB_DIR/ticket-dir.sh" ]; then
  source "$_OTC_LIB_DIR/ticket-dir.sh"
fi

usage() {
  cat >&2 <<'EOF'
Usage: openspec-tracking-check.sh commit <change-dir> <TICKET-ID>
       openspec-tracking-check.sh assert <TICKET-ID> [--expect] [--root <path>]
       openspec-tracking-check.sh assert-warn <TICKET-ID> [--root <path>] --ticket-dir <dir>
       openspec-tracking-check.sh audit [--root <path>]

commit always runs `git` against the current working directory — always the
tickets repo (the shared preamble Guard already requires this). assert and
audit accept --root so a caller need not trust ambient CWD (e.g. after a
prior step `cd`'d into a code worktree). Never point any subcommand at a
code repo.

commit <change-dir> <TICKET-ID>
  Force-adds and commits <change-dir> if it has anything untracked or
  modified relative to HEAD. Idempotent: a no-op when the dir is already
  tracked and unchanged. Refuses any <change-dir> not under openspec/changes/
  (defensive path guard — this subcommand force-adds past .gitignore).
  A tickets root outside every git work tree is a supported layout: prints
  OPENSPEC_COMMIT_STATUS=not-git and commits nothing.
  Exit 0 committed, no-op or not-git; 2 usage/git error.

assert <TICKET-ID> [--expect] [--root <path>]
  Locates the openspec change dir for TICKET-ID under <path>/openspec/changes/
  (default --root: current directory; case-insensitive whole-ID match on the
  directory name via ticket-dir.sh's resolve_change_dir — the name is the id
  or starts with "<id>-", so TEST-7 never matches test-77-*) and reports its
  tracking status: not-git (the tickets root is outside every git work tree,
  a supported layout, exit 0), tracked, partial (some files untracked, or a tracked file
  has an uncommitted modification — unstaged or staged), untracked,
  gitignored, or missing. Two or more matching dirs: status `ambiguous`
  (exit 1, dirs listed on stderr). Without a match: status `not-applicable` (exit 0) unless --expect
  is given, in which case a missing or empty change dir is status `missing`
  (exit 1) — pass --expect when the ticket's notes.md declares
  COMPLEXITY=complex, so a deleted-on-disk change dir is caught, not
  silently treated as "nothing to check".

assert-warn <TICKET-ID> [--root <path>] --ticket-dir <dir>
  ticket-implement Step 5.5. Passes --expect to assert unless
  `ticket-dir.sh plan --type simple-fix` finds a simple-fix.md plan under
  <path>. On a non-zero assert, writes
  META|gate-warn|info|OPENSPEC_ARTIFACT_UNTRACKED — ... through plog.sh and
  appends the "plan artifact durability warning" entry to <dir>/notes.md.
  Prints assert's KEY=value lines. Exit: assert's own code (0 tracked,
  not-git or not-applicable, 1 warned); 2 usage or git error (also warned).

audit [--root <path>]
  Scans <path>/openspec/changes/*/ (default: current directory) and reports
  one OPENSPEC_TRACK line per change dir plus an OPENSPEC_TRACK_SUMMARY line.

Emits KEY=value lines. Exit: 0 clean, 1 issue(s) found (untracked/missing),
2 usage or git error.
EOF
  exit 2
}

# ── Status classification ──────────────────────────────────────────────────

# Classifies a single change dir's git tracking state. Echoes one of:
#   tracked     — every file in the dir is tracked, staged clean, and matches
#                 HEAD (no unstaged or staged-but-uncommitted modifications)
#   partial     — some files tracked, some untracked, OR a tracked file has
#                 an unstaged/staged modification not yet committed
#   untracked   — dir exists, nothing in it is tracked, and it is not ignored
#   gitignored  — dir exists, nothing in it is tracked, and it IS ignored —
#                 the exact failure mode named in issue #363
#   missing     — dir does not exist on disk at all
_dir_status() {
  local dir="$1"
  [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ] || {
    echo "missing"
    return
  }

  local tracked_count untracked_count ignored_count modified
  tracked_count=$(control_git . ls-files -- "$dir" 2>/dev/null | wc -l | tr -d ' ')
  untracked_count=$(control_git . status --porcelain --ignored -- "$dir" 2>/dev/null | grep -c '^??' || true)
  untracked_count="${untracked_count:-0}"
  ignored_count=$(control_git . status --porcelain --ignored -- "$dir" 2>/dev/null | grep -c '^!!' || true)
  ignored_count="${ignored_count:-0}"

  # A tracked file with an uncommitted modification (unstaged OR staged) is
  # not durable — its last-committed content is stale relative to disk, the
  # exact "regenerated content / commit reverted between exec and implement"
  # scenario Step 5.5 exists to catch. `git status --porcelain` above only
  # ever reports `??`/`!!` prefixes for genuinely untracked/ignored paths —
  # a tracked-but-modified file shows as ` M`/`M ` there, which neither
  # counter catches, so it needs its own check.
  modified=0
  control_git . diff --quiet -- "$dir" 2>/dev/null || modified=1
  if [ "$modified" -eq 0 ]; then
    control_git . diff --cached --quiet -- "$dir" 2>/dev/null || modified=1
  fi

  if [ "$tracked_count" -gt 0 ] && [ "$untracked_count" -eq 0 ] && [ "$modified" -eq 0 ]; then
    echo "tracked"
  elif [ "$tracked_count" -gt 0 ]; then
    echo "partial"
  elif [ "$ignored_count" -gt 0 ]; then
    echo "gitignored"
  else
    echo "untracked"
  fi
}

# ── commit ────────────────────────────────────────────────────────────────

_cmd_commit() {
  local dir="$1" ticket_id="$2"

  [ -n "$dir" ] && [ -n "$ticket_id" ] || usage
  # A plain (non-git) tickets root is a supported layout (issue #763): there
  # is nothing to commit into, so say so and succeed. The plan is still used.
  if [ "$(tickets_root_layout . 2>/dev/null || true)" = plain ]; then
    echo "OPENSPEC_COMMIT_STATUS=not-git"
    return 0
  fi

  # Defensive path guard: only ever force-add something under
  # openspec/changes/ — never an arbitrary caller-supplied path. A string
  # prefix on the *unresolved* $dir is not enough: an absolute path (e.g.
  # the CHANGE_DIR ticket-implement's Step 5.5 writes into its own
  # remediation snippet, via `assert --root`) never starts with the literal
  # text "openspec/changes/", and a relative path with embedded ".." can
  # match that literal prefix while actually resolving somewhere else
  # entirely — both would defeat a bare `case`/glob check. Resolve $dir to
  # an absolute, `..`-collapsed path first (`realpath -m` — canonicalizes
  # lexically, no requirement that the path exist) and require it fall
  # strictly under the repo's own openspec/changes/, using literal (not
  # glob) prefix stripping so a repo path containing shell glob characters
  # can't produce a false accept.
  local repo_root resolved prefix rest
  repo_root=$(control_git . rev-parse --show-toplevel)
  resolved=$(realpath -m -- "$dir" 2>/dev/null || true)
  prefix="${repo_root%/}/openspec/changes/"
  rest="${resolved#"$prefix"}"
  if [ -z "$resolved" ] || [ "$rest" = "$resolved" ] || [ -z "$rest" ]; then
    echo "ERROR: refusing to commit a path outside openspec/changes/: $dir (resolved: ${resolved:-<unresolvable>})" >&2
    return 2
  fi

  if [ ! -d "$dir" ] || [ -z "$(ls -A "$dir" 2>/dev/null)" ]; then
    echo "ERROR: change dir not found or empty: $dir" >&2
    return 2
  fi

  # Force-add: openspec/ may be blanket-gitignored in the tickets repo by a
  # convention that predates this durability requirement. The tickets repo
  # is the designated durable home for these artifacts regardless of that
  # ignore rule — see file header.
  control_git_legacy add -f -- "$dir"

  if control_git . diff --cached --quiet -- "$dir"; then
    echo "OPENSPEC_COMMIT_STATUS=noop"
    hb_gate "openspec-tracking" "ok" "already tracked, nothing to commit" \
      "{\"ticket\":\"$ticket_id\",\"dir\":\"$dir\"}" 2>/dev/null || true
    return 0
  fi

  control_git_legacy commit -q -m "docs(${ticket_id}): commit openspec change for durability" -- "$dir"
  echo "OPENSPEC_COMMIT_STATUS=committed"
  hb_gate "openspec-tracking" "ok" "committed openspec change" \
    "{\"ticket\":\"$ticket_id\",\"dir\":\"$dir\"}" 2>/dev/null || true
  return 0
}

# ── assert ────────────────────────────────────────────────────────────────

# Prints this ticket's change dir relative to CWD ("openspec/changes/<name>/")
# via ticket-dir.sh's resolve_change_dir — whole-ID match, so TEST-7 never
# picks up test-77-*. Exit 0 found, 12 none, 2 several (listed on stderr).
_find_change_dir() {
  resolve_change_dir "$1" "."
}

_cmd_assert() {
  local ticket_id="" expect="" root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --expect)
      expect="--expect"
      shift
      ;;
    --root)
      root="${2:-.}"
      shift 2
      ;;
    -*)
      echo "Unknown flag: $1" >&2
      usage
      ;;
    *)
      if [ -z "$ticket_id" ]; then
        ticket_id="$1"
        shift
      else
        echo "Unexpected argument: $1" >&2
        usage
      fi
      ;;
    esac
  done
  [ -n "$ticket_id" ] || usage

  # A plain (non-git) tickets root is a supported layout (issue #763). The
  # change dir is still looked up first, so `missing` and `ambiguous` are
  # reported there too; only the tracking question has no answer (`not-git`).
  local layout
  layout=$(tickets_root_layout "$root" 2>/dev/null || true)
  if [ "$layout" = missing ]; then
    echo "ERROR: tickets root not found: $root" >&2
    return 2
  fi

  # Every git call below must run with CWD == $root (relative pathspecs like
  # "openspec/changes/*/" and the dir _find_change_dir/_dir_status resolve
  # are relative to it) — a caller's ambient CWD is never trusted, only
  # $root. Default "." preserves old behavior (CWD is the tickets repo).
  local change_dir status find_rc=0
  change_dir=$(cd "$root" && _find_change_dir "$ticket_id" 2>/dev/null) || find_rc=$?

  if [ "$find_rc" -eq 2 ]; then
    echo "OPENSPEC_TRACK_STATUS=ambiguous"
    echo "TICKET_ID=$ticket_id"
    (cd "$root" && _find_change_dir "$ticket_id" >/dev/null) || true
    hb_gate "openspec-tracking" "warn" "several openspec change dirs match ticket" \
      "{\"ticket\":\"$ticket_id\"}" 2>/dev/null || true
    return 1
  fi
  [ "$find_rc" -eq 0 ] || change_dir=""

  if [ -z "$change_dir" ]; then
    if [ "$expect" = "--expect" ]; then
      echo "OPENSPEC_TRACK_STATUS=missing"
      echo "TICKET_ID=$ticket_id"
      hb_gate "openspec-tracking" "warn" "expected openspec change dir not found" \
        "{\"ticket\":\"$ticket_id\"}" 2>/dev/null || true
      return 1
    fi
    echo "OPENSPEC_TRACK_STATUS=not-applicable"
    echo "TICKET_ID=$ticket_id"
    return 0
  fi

  if [ "$layout" = plain ]; then
    status="not-git"
  else
    status=$(cd "$root" && _dir_status "$change_dir")
  fi
  echo "OPENSPEC_TRACK_STATUS=$status"
  echo "TICKET_ID=$ticket_id"
  if [ "$root" = "." ]; then
    echo "CHANGE_DIR=${change_dir}"
  else
    echo "CHANGE_DIR=${root%/}/${change_dir}"
  fi

  case "$status" in
  tracked | not-git)
    return 0
    ;;
  *)
    hb_gate "openspec-tracking" "warn" "openspec change dir is $status" \
      "{\"ticket\":\"$ticket_id\",\"dir\":\"$change_dir\",\"status\":\"$status\"}" 2>/dev/null || true
    return 1
    ;;
  esac
}

# ── assert-warn ───────────────────────────────────────────────────────────

_cmd_assert_warn() {
  local ticket_id="" root="." td=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --root | --ticket-dir)
      [ $# -ge 2 ] || usage
      # An empty --root (an unset $IMPLEMENT_TICKETS_ROOT in a fresh Bash
      # call) means CWD, as assert's own --root does.
      if [ "$1" = --root ]; then root="${2:-.}"; else td="$2"; fi
      shift 2
      ;;
    -*)
      echo "Unknown flag: $1" >&2
      usage
      ;;
    *)
      [ -z "$ticket_id" ] || usage
      ticket_id="$1"
      shift
      ;;
    esac
  done
  [ -n "$ticket_id" ] && [ -n "$td" ] || usage

  local expect="" out rc=0 status change_dir
  (resolve_plan_artifact "$ticket_id" --root "$root" --type simple-fix) >/dev/null 2>&1 || expect="--expect"
  out=$(_cmd_assert "$ticket_id" $expect --root "$root") || rc=$?
  [ -z "$out" ] || echo "$out"
  [ "$rc" -ne 0 ] || return 0

  status=$(sed -n 's/^OPENSPEC_TRACK_STATUS=//p' <<<"$out")
  change_dir=$(sed -n 's/^CHANGE_DIR=//p' <<<"$out")
  bash "$_OTC_SCRIPT_DIR/plog.sh" META gate-warn info \
    "OPENSPEC_ARTIFACT_UNTRACKED — plan artifact for $ticket_id is not durably tracked in the tickets repo" || true
  wz_append "$td/notes.md" "$(
    printf '\n### %s — plan artifact durability warning\n' "$(date +%Y-%m-%d)"
    printf -- '- ⚠️ openspec change for %s is not durably tracked in the tickets repo (status:\n' "$ticket_id"
    printf '  %s). It is one `git clean` from loss. Fix with:\n' "${status:-unknown}" # git-ok: printed text, not a command
    printf '  `bash ~/.claude/skills/lib/openspec-tracking-check.sh commit "%s" "%s"`\n' "$change_dir" "$ticket_id"
    printf '  from the tickets repo root.\n'
  )" || echo "WARN: could not append the durability warning to $td/notes.md" >&2
  return "$rc"
}

# ── audit ─────────────────────────────────────────────────────────────────

_cmd_audit() {
  local root="."
  while [ $# -gt 0 ]; do
    case "$1" in
    --root)
      root="${2:-.}"
      shift 2
      ;;
    *)
      echo "Unknown flag: $1" >&2
      usage
      ;;
    esac
  done

  control_git "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
    echo "ERROR: not inside a git repo: $root" >&2
    return 2
  }

  local issues=0 total=0 change_dir status
  # Process substitution (not a pipe) so counters set in the loop body
  # survive in this shell rather than a subshell.
  while IFS= read -r change_dir; do
    [ -n "$change_dir" ] || continue
    total=$((total + 1))
    status=$(cd "$root" && _dir_status "$change_dir")
    [ "$status" = "tracked" ] || issues=$((issues + 1))
    echo "OPENSPEC_TRACK|${root%/}/${change_dir}|$status"
  done < <(cd "$root" && ls -d openspec/changes/*/ 2>/dev/null || true)

  echo "OPENSPEC_TRACK_SUMMARY|total=$total|issues=$issues"

  [ "$issues" -eq 0 ]
}

# ── Main dispatch (only when executed directly, not when sourced for testing) ─

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  SUBCOMMAND="${1:-}"
  [ -n "$SUBCOMMAND" ] && shift || true

  case "$SUBCOMMAND" in
  commit)
    _cmd_commit "$@"
    exit $?
    ;;
  assert)
    _cmd_assert "$@"
    exit $?
    ;;
  assert-warn)
    _cmd_assert_warn "$@"
    exit $?
    ;;
  audit)
    _cmd_audit "$@"
    exit $?
    ;;
  --help | -h | "")
    usage
    ;;
  *)
    echo "Unknown subcommand: $SUBCOMMAND" >&2
    usage
    ;;
  esac
fi
