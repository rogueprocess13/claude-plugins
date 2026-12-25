#!/usr/bin/env bash
# epic-branch.sh — epic branch lifecycle management for ticket-auto-pipeline.
# Sourceable bash library. Does NOT set -euo pipefail (caller controls error
# handling). Creates, syncs, and opens integration PRs for epic branches declared
# via the `## Branch Directive` block on initiative epics.
#
# Dependencies: config.sh (for REPOS_ROOT), linear-api.sh (for get_issue,
#               get_parent_with_children), branch-directive-check.sh (for
#               check_branch_directive_description)
#
# Usage:
#   source lib/epic-branch.sh
#   ensure_epic_branch "CRE-100" "/path/to/repo"
#   epic_branch_sync "CRE-100" "/path/to/repo"
#   epic_branch_children_done "CRE-100"
#   epic_branch_open_pr "CRE-100" "/path/to/repo"

# control_git / control_git_legacy: the two names this file uses for git
# (lib/control-git.sh, control-trust-audit S8). With that file missing both
# names fail closed (exit 127): git is never run in its place.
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

# env_repo_listed (lib/env-branches.sh, environment-branches D4): a repo whose
# branches are environments (REPO_ENV_BRANCHES) never gets an epic branch.
# Without that file beside this one nothing is listed, as before.
if ! declare -f env_repo_listed >/dev/null 2>&1; then
  if [ -f "$(dirname "${BASH_SOURCE[0]}")/env-branches.sh" ]; then
    # shellcheck source=env-branches.sh
    source "$(dirname "${BASH_SOURCE[0]}")/env-branches.sh"
  fi
fi

# _epic_branch_env_skip <repo_path>: rc 0 (and one stdout line) when the repo
# is an environment repo, before any git or GitHub call; else rc 1.
_epic_branch_env_skip() {
  declare -f env_repo_listed >/dev/null 2>&1 || return 1
  local repo_path="${1:-.}" slug
  [ "$repo_path" = . ] && repo_path="$PWD"
  env_repo_listed "$repo_path" || return 1
  slug="$(env_repo_slug "$repo_path")"
  echo "epic-branch: $slug is an environment repo: no epic branch"
  return 0
}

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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# events.sh backs the pr-opened dual-write (via pr-evidence.sh) in epic_branch_open_pr below
# (tracker-event-vocabulary-and-emitter). Guarded — not every caller of this
# file has already sourced it, and this library does not enforce its own
# dependency sourcing (see header).
if ! declare -f emit_event >/dev/null 2>&1; then
  _EB_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ -f "$_EB_LIB_DIR/events.sh" ] && source "$_EB_LIB_DIR/events.sh"
fi

# manifest-write.sh (which sources manifest-read.sh) backs ensure_epic_branch's
# directive drift-refresh and epic_branch_children_done's local readiness
# check below (tracker-local-facts-read-migration). Same guarded-source
# pattern as events.sh above.
if ! declare -f write_epic_manifest >/dev/null 2>&1; then
  _EB_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  [ -f "$_EB_LIB_DIR/manifest-write.sh" ] && source "$_EB_LIB_DIR/manifest-write.sh"
fi

# ── Helpers ───────────────────────────────────────────────────────────────────

# _resolve_repo <repo_path>
# Resolves the repo path for epic branch operations. Falls back to current
# directory when not provided. Exits with error if the resolved path is not
# a git repository.
_resolve_repo() {
  local repo_path="${1:-.}"
  if [ ! -d "$repo_path/.git" ] && ! control_git "$repo_path" rev-parse --git-dir >/dev/null 2>&1; then
    echo "epic-branch: $repo_path is not a git repository" >&2
    return 1
  fi
  echo "$repo_path"
}

# _parse_directive <description>
# Parses the Branch Directive from an epic description and sets:
#   _DIRECTIVE_BRANCH, _DIRECTIVE_BASE, _DIRECTIVE_MERGE_POLICY, _DIRECTIVE_SYNC_POLICY,
#   _DIRECTIVE_UAT_POLICY (normalised — 'per-ticket' when the field is absent)
# Returns 0 when a valid directive is present, 1 when absent, 2 when malformed.
_parse_directive() {
  local description="$1"

  _DIRECTIVE_BRANCH=""
  _DIRECTIVE_BASE=""
  _DIRECTIVE_MERGE_POLICY=""
  _DIRECTIVE_SYNC_POLICY=""
  _DIRECTIVE_UAT_POLICY=""

  local directive_output
  directive_output=$(check_branch_directive_description "$description" 2>/dev/null) || {
    local directive_exit=$?
    return "$directive_exit"
  }

  # Extract parsed values via targeted sed — no eval, no sourcing untrusted input.
  # check_branch_directive_description emits: KEY='value' with single-quoted, validated values.
  _DIRECTIVE_BRANCH=$(echo "$directive_output" | sed -n "s/^BRANCH_DIRECTIVE_BRANCH='\\(.*\\)'$/\\1/p")
  _DIRECTIVE_BASE=$(echo "$directive_output" | sed -n "s/^BRANCH_DIRECTIVE_BASE='\\(.*\\)'$/\\1/p")
  _DIRECTIVE_MERGE_POLICY=$(echo "$directive_output" | sed -n "s/^BRANCH_DIRECTIVE_MERGE_POLICY='\\(.*\\)'$/\\1/p")
  _DIRECTIVE_SYNC_POLICY=$(echo "$directive_output" | sed -n "s/^BRANCH_DIRECTIVE_SYNC_POLICY='\\(.*\\)'$/\\1/p")
  _DIRECTIVE_UAT_POLICY=$(echo "$directive_output" | sed -n "s/^BRANCH_DIRECTIVE_UAT_POLICY='\\(.*\\)'$/\\1/p")

  return 0
}

# _get_epic_description <EPIC_ID>
# Fetches the epic's description from Linear. Emits the description string.
_get_epic_description() {
  local epic_id="$1"
  local issue_json
  issue_json=$(get_issue "$epic_id" 2>/dev/null) || {
    echo "epic-branch: failed to fetch epic $epic_id" >&2
    return 1
  }
  # get_issue already unwraps .data.issue — read the description directly.
  echo "$issue_json" | jq -r '.description // ""'
}

# _resolve_ref <repo_path> <branch>
# Echoes a resolvable ref for a branch — the local ref when present, otherwise
# the origin-tracking ref. Returns 1 when neither exists.
_resolve_ref() {
  local repo_path="$1"
  local branch="$2"

  if control_git "$repo_path" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null 2>&1; then
    echo "$branch"
    return 0
  fi
  if control_git "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null 2>&1; then
    echo "origin/$branch"
    return 0
  fi
  return 1
}

# _epic_branch_on_origin <repo_path> <branch>
# Returns 0 only when GitHub answers that the branch exists in the origin
# repository now. Any failure (gone, no gh, no network) returns 1.
_epic_branch_on_origin() {
  local url slug name
  url=$(control_git "$1" remote get-url origin 2>/dev/null) || return 1
  slug=$(echo "$url" | sed 's|.*[:/]\([^/]*/[^/]*\)\.git.*|\1|')
  name=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh api "repos/$slug/branches/$2" --jq '.name' 2>/dev/null) || return 1
  [ "$name" = "$2" ]
}

# _epic_branch_has_commits <repo_path> <branch> <base>
# Returns 0 when the epic branch, local or origin's, carries at least one
# commit beyond base.
#
# Returns 1 when it carries none, and also when either ref cannot be resolved.
# The repo set enumerated for an epic is every repo under REPOS_ROOT, which
# includes repos the epic never touched; attempting a PR for those fails on
# every detector cycle, forever. "Nothing to integrate" is the correct reading
# of both cases, so both skip rather than error.
_epic_branch_has_commits() {
  local repo_path="$1"
  local branch="$2"
  local base="$3"

  local branch_ref base_ref count
  branch_ref=$(_resolve_ref "$repo_path" "$branch") || return 1
  base_ref=$(_resolve_ref "$repo_path" "$base") || return 1

  count=$(control_git "$repo_path" rev-list --count "$base_ref..$branch_ref" 2>/dev/null) || return 1
  [ "${count:-0}" -le 0 ] || return 0

  # The local epic ref is created at the base and nothing moves it when child
  # pull requests merge on GitHub: origin's epic branch is then the one with
  # the commits. Judge it against origin's base, so an epic branch the base
  # already holds stays "nothing to integrate" while the local base is behind.
  # A tracking ref alone proves nothing: no fetch here prunes it, so it
  # outlives a branch origin deleted after the integration. The branch must
  # be on origin now; when that cannot be confirmed the answer above stands.
  [ "$branch_ref" != "origin/$branch" ] || return 1
  control_git "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null 2>&1 || return 1
  if control_git "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/$base" >/dev/null 2>&1; then
    base_ref="origin/$base"
  fi
  count=$(control_git "$repo_path" rev-list --count "$base_ref..origin/$branch" 2>/dev/null) || return 1
  [ "${count:-0}" -gt 0 ] || return 1
  _epic_branch_on_origin "$repo_path" "$branch"
}

# _branch_exists <repo_path> <branch_name>
# Returns 0 if the branch exists locally or on origin.
_branch_exists() {
  local repo_path="$1"
  local branch="$2"

  # Check local
  if control_git "$repo_path" rev-parse --verify "$branch" >/dev/null 2>&1; then
    return 0
  fi

  # Check remote
  if control_git "$repo_path" rev-parse --verify "origin/$branch" >/dev/null 2>&1; then
    return 0
  fi

  return 1
}

# _base_advanced <repo_path> <epic_branch> <base_branch>
# Returns 0 if the base branch has commits that are not yet in the epic branch.
# Fetch must have been called before this check.
_base_advanced() {
  local repo_path="$1"
  local epic_branch="$2"
  local base_branch="$3"

  # Ensure both refs exist
  control_git "$repo_path" rev-parse --verify "$epic_branch" >/dev/null 2>&1 || return 1
  control_git "$repo_path" rev-parse --verify "origin/$base_branch" >/dev/null 2>&1 || return 1

  # merge-base of epic and origin/base
  local merge_base
  merge_base=$(control_git "$repo_path" merge-base "$epic_branch" "origin/$base_branch" 2>/dev/null) || return 1

  # Base HEAD
  local base_head
  base_head=$(control_git "$repo_path" rev-parse "origin/$base_branch" 2>/dev/null) || return 1

  # Advanced if base HEAD differs from merge-base
  [ "$base_head" != "$merge_base" ]
}

# ── Public API ────────────────────────────────────────────────────────────────

# ensure_epic_branch <EPIC_ID> [repo_path]
# Ensures the epic branch declared by the epic's Branch Directive exists and is
# pushed to origin. Idempotent — safe to call on every dispatch cycle.
# Exit codes:
#   0 — branch exists (created or pre-existing) OR no directive present
#   1 — error (fetch failure, git failure, malformed directive)
ensure_epic_branch() {
  local epic_id="$1"
  local repo_path="${2:-.}"
  local dry_run="${FLEET_DRY_RUN:-false}"

  _epic_branch_env_skip "$repo_path" && return 0

  # Resolve repo
  repo_path=$(_resolve_repo "$repo_path") || return 1

  # Fetch epic description
  local description
  description=$(_get_epic_description "$epic_id") || return 1

  # Parse directive
  _parse_directive "$description" || {
    local parse_exit=$?
    case "$parse_exit" in
    1) return 0 ;; # No directive — no-op
    2)
      echo "epic-branch: epic $epic_id has a malformed Branch Directive" >&2
      return 1
      ;;
    esac
  }

  # tracker-local-facts-read-migration (task 2.3): refresh the epic manifest's
  # cached directive when it has drifted from the live description just read
  # above — this is the one place the parse result is (re-)cached, since
  # ensure_epic_branch already reads the description on every dispatch today.
  # Also backfills a missing manifest (predates this migration, or the
  # EpicGen-time write failed) — an absent cached value simply never matches
  # a present directive field, so backfill and drift-refresh are the same
  # branch below. children[] is deliberately omitted from the write so an
  # existing list (built up by TicketGen) is preserved, not truncated.
  # Gated on REPOS_ROOT being set at all — an unconfigured REPOS_ROOT (bare
  # git-only invocations, most of this file's own test suite) is a normal,
  # silent no-manifest condition here, not a failure worth warning about.
  if [ -n "${REPOS_ROOT:-}" ] &&
    declare -f write_epic_manifest >/dev/null 2>&1; then
    local _norm_uat="${_DIRECTIVE_UAT_POLICY:-per-ticket}"
    local _cached_branch _cached_uat _cached_merge
    _cached_branch=$(get_epic_manifest_field "$epic_id" branch 2>/dev/null)
    _cached_uat=$(get_epic_manifest_field "$epic_id" uat_policy 2>/dev/null)
    _cached_merge=$(get_epic_manifest_field "$epic_id" merge_policy 2>/dev/null)

    # A changed branch name splits the epic: children already merged stay on
    # the old branch, later ones target the new one. Said once, here, before
    # the refresh makes the two copies equal again.
    if [ -n "$_cached_branch" ] && [ -n "${_DIRECTIVE_BRANCH:-}" ] &&
      [ "$_cached_branch" != "$_DIRECTIVE_BRANCH" ]; then
      echo "epic-branch: epic $epic_id Branch changed from '$_cached_branch' to '$_DIRECTIVE_BRANCH': work already merged into the old branch is not on the new one" >&2
    fi

    if [ "$_cached_branch" != "${_DIRECTIVE_BRANCH:-}" ] ||
      [ "$_cached_uat" != "$_norm_uat" ] ||
      [ "$_cached_merge" != "${_DIRECTIVE_MERGE_POLICY:-}" ]; then
      write_epic_manifest "$epic_id" "${_DIRECTIVE_BRANCH:-}" "$_norm_uat" "${_DIRECTIVE_MERGE_POLICY:-}" || {
        echo "epic-branch: failed to refresh epic manifest for $epic_id" >&2
      }
    fi
  fi

  # Shouldn't happen but guard against empty branch/base
  if [ -z "$_DIRECTIVE_BRANCH" ] || [ -z "$_DIRECTIVE_BASE" ]; then
    return 0
  fi

  local branch="$_DIRECTIVE_BRANCH"
  local base="$_DIRECTIVE_BASE"

  # Fetch origin to get latest refs
  local _fetched=true _have_local=false _ahead
  control_git_legacy -C "$repo_path" fetch origin 2>/dev/null || _fetched=false

  # Already exists?
  if _branch_exists "$repo_path" "$branch"; then
    # A run stopped between the `branch` and the end of the push below leaves
    # a local ref that origin never got. Only that state goes on to the push:
    # the fetch worked, origin has no such branch, and the local ref holds no
    # commit beyond origin's base. Anything else is "exists", as before.
    [ "$_fetched" = true ] || return 0
    ! control_git "$repo_path" rev-parse --verify "origin/$branch" >/dev/null 2>&1 || return 0
    _ahead=$(control_git "$repo_path" rev-list --count "origin/$base..$branch" 2>/dev/null) || return 0
    [ "$_ahead" = 0 ] || return 0
    _have_local=true
  fi

  # Create and push
  if [ "$dry_run" = "true" ]; then
    echo "[DRY-RUN] would create branch '$branch' from '$base' for epic $epic_id"
    return 0
  fi

  # Create the branch as a plain ref — no checkout. The shared clone may be
  # used concurrently by other processes; branch creation must never move
  # its checked-out HEAD or touch its working tree.
  if [ "$_have_local" != true ] &&
    ! control_git_legacy -C "$repo_path" branch "$branch" "origin/$base" >/dev/null 2>&1; then
    echo "epic-branch: failed to create branch '$branch' from '$base'" >&2
    return 1
  fi

  # Zero-commit invariant. The ref just created points at origin/<base>, so
  # the push carries no new commits. Assert that rather than assume it — a
  # future change to the creation step must not silently inherit the hook
  # skip below.
  # Both assignments carry an explicit `|| _x=""` so a rev-parse failure under
  # a `set -e` caller falls through to the safe _zero_commit=false rather than
  # aborting the caller's script — matching base_head's convention above.
  # Caveat: origin/<base> is the LOCAL tracking ref (refreshed by the earlier
  # best-effort fetch). If the remote base were rewound or force-pushed, the
  # tracking ref could name a commit no longer on origin and the push would
  # carry objects after all. Accepted: epic bases are develop/main, which are
  # not rewound; set EPIC_BRANCH_PUSH_VERIFY=true where that is not true.
  local _new_sha _base_sha _zero_commit=false
  _new_sha=$(control_git "$repo_path" rev-parse "$branch" 2>/dev/null) || _new_sha=""
  _base_sha=$(control_git "$repo_path" rev-parse "origin/$base" 2>/dev/null) || _base_sha=""
  if [ -n "$_new_sha" ] && [ "$_new_sha" = "$_base_sha" ]; then
    _zero_commit=true
  fi

  # Skip the pre-push hook for a zero-commit ref creation (GitHub #381). The
  # invariant is that the pushed ref is identical to origin/<base>, so there
  # is nothing for the hook to meaningfully check — but a repo-local pre-push
  # hook runs its preflight against whatever the shared clone happens to have
  # checked out, which may be an unrelated stale branch. That made epic
  # dispatch fail for reasons having nothing to do with the epic or its base.
  # Real commits pushed later by implement agents are untouched: those go
  # through a checked-out branch, _zero_commit is false, and the hook runs.
  # Set EPIC_BRANCH_PUSH_VERIFY=true to force full verification here.
  local -a push_args=(push origin "$branch")
  local _hook_skipped=false
  if [ "$_zero_commit" = "true" ] && [ "${EPIC_BRANCH_PUSH_VERIFY:-false}" != "true" ]; then
    push_args=(push --no-verify origin "$branch")
    _hook_skipped=true
  fi

  # Push to origin. On failure, delete the local ref: leaving it behind makes
  # _branch_exists short-circuit every later cycle, so the remote branch would
  # never be (re)created — the epic wedges until manual cleanup. Deleting lets
  # the next dispatch cycle retry creation from scratch. The push output is
  # captured, not discarded: the reason (hook rejection, auth, non-fast-forward)
  # is the only thing that makes this failure diagnosable upstream.
  local push_err
  if ! push_err=$(control_git_legacy -C "$repo_path" "${push_args[@]}" 2>&1); then
    control_git_legacy -C "$repo_path" branch -D "$branch" >/dev/null 2>&1 || true
    local push_reason
    push_reason=$(printf '%s' "$push_err" | tail -3 | tr '\n' ' ')
    echo "epic-branch: failed to push branch '$branch' to origin: ${push_reason}" >&2
    return 1
  fi

  if [ "$_hook_skipped" = "true" ]; then
    echo "epic-branch: created and pushed '$branch' (from '$base') for epic $epic_id (hook skipped — ref identical to origin/$base)"
  else
    echo "epic-branch: created and pushed '$branch' (from '$base') for epic $epic_id"
  fi
  return 0
}

# epic_branch_sync <EPIC_ID> [repo_path]
# Integrates the base branch into the epic branch when the directive's sync
# policy is "rebase-on-base-change". No-op for policy "none" or unadvanced base.
#
# Prefers merge-from-base over rebase: the epic branch is published and in-flight
# worktrees are based on it, so history must never be rewritten.
#
# On conflict: leaves the branch untouched, reports, and exits non-zero.
# Never force-pushes.
#
# Exit codes:
#   0 — sync complete or no-op (no directive, policy=none, base unadvanced)
#   1 — error (conflict, git failure)
epic_branch_sync() {
  local epic_id="$1"
  local repo_path="${2:-.}"
  local dry_run="${FLEET_DRY_RUN:-false}"

  _epic_branch_env_skip "$repo_path" && return 0

  # Resolve repo
  repo_path=$(_resolve_repo "$repo_path") || return 1

  # Fetch epic description
  local description
  description=$(_get_epic_description "$epic_id") || return 1

  # Parse directive
  _parse_directive "$description" || {
    local parse_exit=$?
    case "$parse_exit" in
    1) return 0 ;; # No directive
    2)
      echo "epic-branch: epic $epic_id has a malformed Branch Directive" >&2
      return 1
      ;;
    esac
  }

  # No-op for "none" sync policy
  if [ "$_DIRECTIVE_SYNC_POLICY" = "none" ]; then
    return 0
  fi

  # Only "rebase-on-base-change" triggers sync
  if [ "$_DIRECTIVE_SYNC_POLICY" != "rebase-on-base-change" ]; then
    return 0
  fi

  local branch="$_DIRECTIVE_BRANCH"
  local base="$_DIRECTIVE_BASE"

  # Fetch latest from origin, then the epic branch by name: that second fetch
  # succeeds only while the branch is on origin now. No fetch here prunes, so
  # the tracking ref alone outlives a branch origin deleted.
  local fetch_branch on_origin=false
  local -a fetch_args
  for fetch_branch in "" "$branch"; do
    fetch_args=(fetch origin)
    [ -z "$fetch_branch" ] || fetch_args=(fetch origin "$fetch_branch" --quiet)
    if control_git_legacy -C "$repo_path" "${fetch_args[@]}" 2>/dev/null; then
      [ -z "$fetch_branch" ] || on_origin=true
    elif [ -z "$fetch_branch" ]; then
      echo "epic-branch: fetch failed for $epic_id" >&2
      return 1
    fi
  done

  # Ensure the epic branch exists
  if ! _branch_exists "$repo_path" "$branch"; then
    echo "epic-branch: epic branch '$branch' does not exist — run ensure_epic_branch first" >&2
    return 1
  fi

  # Check if base has advanced. Origin's epic branch is the one judged while
  # it is on origin: after a failed push the local branch already holds the
  # base, and judging that one would end every later run here with nothing
  # pushed. Not on origin, or not confirmed: the local branch, as before.
  local sync_ref="$branch"
  if [ "$on_origin" = true ] &&
    control_git "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null 2>&1; then
    sync_ref="origin/$branch"
  fi
  if ! _base_advanced "$repo_path" "$sync_ref" "$base"; then
    # Base hasn't advanced — no-op
    return 0
  fi

  if [ "$dry_run" = "true" ]; then
    echo "[DRY-RUN] would merge 'origin/$branch' and 'origin/$base' into '$branch' for epic $epic_id"
    return 0
  fi

  # Checkout the epic branch in the main repo (not a worktree)
  local original_branch
  original_branch=$(control_git "$repo_path" rev-parse --abbrev-ref HEAD 2>/dev/null)

  # Switch to epic branch, merge base, push result. `--` after the name: git
  # reads it as a branch only, never as a path. With two Linux users the
  # worker's job takes the two-word form alone (lib/worker-job.sh).
  local -a co_end=(--)
  if declare -f wz_on >/dev/null 2>&1 && wz_on; then
    co_end=()
  fi
  control_git_legacy -C "$repo_path" checkout "$branch" "${co_end[@]}" >/dev/null 2>&1 || {
    echo "epic-branch: failed to checkout '$branch' for sync" >&2
    return 1
  }

  # Merge origin/base into the epic branch. Never rebase — this is a published
  # branch that worktrees are based on. Origin's own epic branch comes first:
  # child pull requests merge there on GitHub, and without them the push
  # below is not a fast-forward. Normally that first merge is a fast-forward.
  local merge_output merge_rc=0 merge_from
  for merge_from in "origin/$branch" "origin/$base"; do
    if [ "$merge_from" = "origin/$branch" ]; then
      control_git "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/$branch" >/dev/null 2>&1 || continue
    fi
    merge_output=$(control_git_legacy -C "$repo_path" merge "$merge_from" 2>&1) || merge_rc=$?
    [ "$merge_rc" -eq 0 ] || {
      # Conflict — abort merge, leave branch untouched. 125: the worker's job
      # did not run, or what it did is not known (two Linux users).
      local merge_what="merge conflict"
      [ "$merge_rc" -ne 125 ] || merge_what="merge not confirmed"
      echo "epic-branch: $merge_what syncing '$branch' with '$merge_from': $merge_output" >&2
      control_git_legacy -C "$repo_path" merge --abort 2>/dev/null || true
      # Return to original branch if possible
      control_git_legacy -C "$repo_path" checkout "$original_branch" "${co_end[@]}" >/dev/null 2>&1 || true
      return 1
    }
  done

  # Push the merged result (NOT force-pushed)
  if ! control_git_legacy -C "$repo_path" push origin "$branch" >/dev/null 2>&1; then
    echo "epic-branch: failed to push merged '$branch'" >&2
    # Return to original branch
    control_git_legacy -C "$repo_path" checkout "$original_branch" "${co_end[@]}" >/dev/null 2>&1 || true
    return 1
  fi

  # Return to original branch
  control_git_legacy -C "$repo_path" checkout "$original_branch" "${co_end[@]}" >/dev/null 2>&1 || true

  echo "epic-branch: synced '$branch' with 'origin/$base' for epic $epic_id"
  return 0
}

# epic_branch_children_done <EPIC_ID>
# Checks whether every child recorded on the epic manifest is in a Done
# terminal state. Pure bash — no LLM involvement, no live tracker query.
#
# tracker-planner-and-fallback-cutover (3.4): the pre-migration live-query
# fallback (and the 2-arg explicit-override form it also served) is
# deleted — the epic manifest's children[] is the only population, and each
# child's own pipeline-log terminal state (ticket_pipeline_terminal_done)
# the only readiness signal. That check is merge-aware (GitHub #412): a child
# whose run completed with its PR still open into the epic branch is not
# Done until the merge is recorded, so the integration PR never opens over a
# branch missing a child's code. Children route Review → Done under
# `UAT Policy: epic` regardless — this waits on the merge, not on UAT, so it
# cannot deadlock on an acceptance step that only happens at the epic level.
# No epic manifest at all is reported as
# not-ready (exit 1), same as "some children not Done" — a missing
# manifest is never silently treated as "nothing to block on".
#
# One exception (epic-cleanup-sweep, D7): a cancelled child whose id equals
# the epic manifest's `cleanup_ticket` counts as done. Any other cancelled
# child still holds the epic.
#
# Exit codes:
#   0 — all children are Done
#   1 — not ready (no manifest, some children not Done, or zero children)
epic_branch_children_done() {
  local epic_id="$1"

  declare -f epic_manifest_exists >/dev/null 2>&1 && epic_manifest_exists "$epic_id" 2>/dev/null || return 1

  local manifest_children child_count=0 done_count=0 child
  manifest_children=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
  [ -z "$manifest_children" ] && manifest_children='[]'

  # epic-cleanup-sweep (D7): the epic's one cleanup ticket, named by the epic
  # manifest's `cleanup_ticket`. A missing or null field is "none".
  local cleanup_tid=""
  cleanup_tid=$(get_epic_manifest_field "$epic_id" cleanup_ticket 2>/dev/null) || cleanup_tid=""
  if [ "$cleanup_tid" = "null" ]; then
    cleanup_tid=""
  fi

  while IFS= read -r child; do
    [ -z "$child" ] && continue
    child_count=$((child_count + 1))
    if ticket_pipeline_terminal_done "$child"; then
      done_count=$((done_count + 1))
    elif [ -n "$cleanup_tid" ] && [ "$child" = "$cleanup_tid" ] && ticket_is_cancelled "$child"; then
      # A cancelled cleanup ticket does not hold its epic. The exception is
      # here only: ticket_pipeline_terminal_done and the merge state still
      # report it as not Done, so it never releases a ticket it blocks, and
      # the ticket's own `cleanup` mark alone releases nothing.
      done_count=$((done_count + 1))
    fi
  done < <(echo "$manifest_children" | jq -r '.[]?' 2>/dev/null)

  [ "$child_count" -eq 0 ] && return 1
  [ "$done_count" -eq "$child_count" ]
}

# _epic_branch_merged_children <EPIC_ID> <repo_slug>
# auto-mode-epic-child-merge (D7): prints the rows "<TID>\t<outcome>\t<pr>",
# one per child of the epic manifest's children[] whose pipeline log has a
# `META|merge-rule|info|epic-child:` line. That line is written only by
# auto-merge.sh and pr-merge-gate.sh, right before their own merge line, and
# only when the merge under the epic-child rule went through, so it is the
# record that the pipeline (not a person) merged the child. The merge-poll
# `merged_by` login is not used: a person and the pipeline can share one
# account.
#
# Fixed words and digits only, never text from the log or the manifest:
#   TID      must match ^[A-Z][A-Z0-9]{0,9}-[0-9]{1,9}$, else the child is skipped
#   outcome  the worst `outcome=` word over the child's lines, from the
#            allow-list Hard, Rough, Smooth; anything else is `unknown`
#   pr       the child's pull request number in this repository (1 to 9
#            digits), else `-`
# A child whose log cannot be read is not listed: whether the pipeline merged
# it is not known. Prints nothing when no child qualifies. Always returns 0.
_epic_branch_merged_children() {
  local epic_id="$1" repo_slug="${2:-}"
  local children child workspace log view lines line msg word worst seen
  local pr refs ref_repo ref_pr slug_lc
  children=$(get_epic_manifest_field "$epic_id" children 2>/dev/null) || return 0
  [ -n "$children" ] || return 0
  if declare -f ticket_log_dir_or >/dev/null 2>&1; then
    workspace=$(ticket_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")
  else
    workspace="${FLEET_PIPELINE_LOG_DIR:-./logs}"
  fi
  slug_lc=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
  while IFS= read -r child; do
    [[ "$child" =~ ^[A-Z][A-Z0-9]{0,9}-[0-9]{1,9}$ ]] || continue
    log="$workspace/${child}-pipeline.log"
    [ -f "$log" ] && [ ! -L "$log" ] || continue
    view="$log"
    if declare -f wz_view >/dev/null 2>&1; then
      wz_view "$log" || continue
      view="$_WZ_PATH"
    fi
    lines=$(grep -F '|META|merge-rule|info|epic-child: ' "$view" 2>/dev/null) || lines=""
    [ -n "$lines" ] || continue
    # Same order as the rule's own _mec_worst_outcome: Hard, then Rough,
    # then unknown, then Smooth.
    seen=""
    while IFS= read -r line; do
      msg="${line#*|META|merge-rule|info|epic-child: }"
      word="unknown"
      if [[ " $msg " =~ \ outcome=([A-Za-z]+)\  ]]; then
        case "${BASH_REMATCH[1]}" in
        Hard | Rough | Smooth) word="${BASH_REMATCH[1]}" ;;
        esac
      fi
      seen="$seen $word"
    done <<<"$lines"
    case "$seen " in
    *" Hard "*) worst="Hard" ;;
    *" Rough "*) worst="Rough" ;;
    *" unknown "*) worst="unknown" ;;
    *) worst="Smooth" ;;
    esac
    pr="-"
    refs=""
    if declare -f ticket_pipeline_pr_refs >/dev/null 2>&1; then
      refs=$(ticket_pipeline_pr_refs "$log" 2>/dev/null) || refs=""
    fi
    if [ -z "$refs" ] && declare -f ticket_pipeline_pr_ref >/dev/null 2>&1; then
      refs=$(ticket_pipeline_pr_ref "$log" 2>/dev/null) || refs=""
    fi
    while IFS=$'\t' read -r _ ref_pr ref_repo; do
      [[ "$ref_pr" =~ ^[0-9]{1,9}$ ]] || continue
      ref_repo=$(printf '%s' "$ref_repo" | tr '[:upper:]' '[:lower:]')
      if [ -z "$ref_repo" ] || [ "$ref_repo" = "$slug_lc" ]; then
        pr="$ref_pr"
      fi
    done <<<"$refs"
    printf '%s\t%s\t%s\n' "$child" "$worst" "$pr"
  done < <(printf '%s' "$children" | jq -r '.[]? | strings' 2>/dev/null)
  return 0
}

# epic_branch_open_pr <EPIC_ID> [repo_path] [children_json] [epic_description]
# Opens a pull request from the epic branch to its declared base when the epic
# is ready (all children Done) and no integration PR already exists.
#
# Idempotent — second call finds the existing PR and exits 0.
# NEVER merges the PR, regardless of FLEET_EPIC_AUTO_PR or any other setting.
# FLEET_EPIC_AUTO_PR (default false) gates whether the PR is opened automatically.
#
# children_json is accepted for signature stability only (tracker-planner-
# and-fallback-cutover, 3.4) — epic_branch_children_done's readiness check
# is manifest-only now and takes no override, so this parameter is never
# read. epic_description remains a genuine cache: when a caller has already
# fetched it for the epic (a scan iterating many repositories, for
# instance), passing it in avoids re-fetching per repository.
#
# Exit codes:
#   0 — PR exists or was opened, OR nothing to do (not ready, disabled, skipped)
#   1 — error
#
# Because exit 0 covers both "a PR is open" and "nothing was opened", loop
# completion is NOT evidence that any PR exists. Callers that need to know read
# EPIC_BRANCH_PR_STATE, set on every return path:
#   open — an integration PR exists for this repo (pre-existing or just opened)
#   none — no PR was opened and none exists
EPIC_BRANCH_PR_STATE="none"

epic_branch_open_pr() {
  local epic_id="$1"
  local repo_path="${2:-.}"
  local children_json="${3:-}"
  local cached_description="${4:-}"
  local dry_run="${FLEET_DRY_RUN:-false}"
  local auto_pr="${FLEET_EPIC_AUTO_PR:-false}"

  EPIC_BRANCH_PR_STATE="none"

  _epic_branch_env_skip "$repo_path" && return 0

  # Resolve repo
  repo_path=$(_resolve_repo "$repo_path") || return 1

  # Check readiness — manifest-only, no override (3.4); children_json is
  # never forwarded.
  local _ready=0
  epic_branch_children_done "$epic_id" || _ready=$?
  if [ "$_ready" -ne 0 ]; then
    # Not ready — nothing to do
    return 0
  fi

  # Epic description — reuse the caller's when supplied.
  local description
  if [ -n "$cached_description" ]; then
    description="$cached_description"
  else
    description=$(_get_epic_description "$epic_id") || return 1
  fi

  _parse_directive "$description" || {
    local parse_exit=$?
    case "$parse_exit" in
    1) return 0 ;; # No directive
    2)
      echo "epic-branch: epic $epic_id has a malformed Branch Directive" >&2
      return 1
      ;;
    esac
  }

  local branch="$_DIRECTIVE_BRANCH"
  local base="$_DIRECTIVE_BASE"

  # Skip repos the epic never touched. They are enumerated alongside the ones
  # it did, and without this every cycle attempts — and fails — a PR for each.
  if ! _epic_branch_has_commits "$repo_path" "$branch" "$base"; then
    return 0
  fi

  # Check if a PR already exists for this branch→base pair
  local remote_url repo_slug existing_pr
  remote_url=$(control_git "$repo_path" remote get-url origin 2>/dev/null || echo "")
  repo_slug=$(echo "$remote_url" | sed 's|.*[:/]\([^/]*/[^/]*\)\.git.*|\1|')
  existing_pr=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr list --repo "$repo_slug" \
    --head "$branch" --base "$base" --json number --jq '.[0].number // empty' 2>/dev/null)

  if [ -n "$existing_pr" ]; then
    # PR already exists — idempotent, never merge
    EPIC_BRANCH_PR_STATE="open"
    return 0
  fi

  # Ready, no PR exists — open one if enabled
  if [ "$dry_run" = "true" ]; then
    echo "[DRY-RUN] would open integration PR from '$branch' into '$base' for epic $epic_id"
    return 0
  fi

  if [ "$auto_pr" != "true" ]; then
    echo "epic-branch: epic $epic_id ready but FLEET_EPIC_AUTO_PR is not enabled — PR not opened"
    return 0
  fi

  # Open the PR — NEVER merge it
  local pr_title pr_body merged_rows policy_line merged_section=""
  pr_title="Integration: $epic_id to $base"
  # auto-mode-epic-child-merge (D7): children the pipeline merged into the
  # epic branch, fixed words and digits only. A record at open time; an
  # integration PR that is already open is not updated.
  merged_rows=$(_epic_branch_merged_children "$epic_id" "$repo_slug")
  policy_line="- **Merge Policy:** \`$_DIRECTIVE_MERGE_POLICY\`"
  if [ -n "$merged_rows" ]; then
    policy_line="- **Merge Policy:** \`$_DIRECTIVE_MERGE_POLICY\` (\`semi-auto\` and \`manual\` mode). In \`auto\` mode the pipeline merged the children below into the epic branch after review and CI; this pull request is a person's merge."
    merged_section=$'\n\n### Children merged by the pipeline\n\n| Ticket | Outcome | Pull request |\n|---|---|---|'
    local _mc_tid _mc_out _mc_pr _mc_cell
    while IFS=$'\t' read -r _mc_tid _mc_out _mc_pr; do
      _mc_cell="-"
      [ "$_mc_pr" = "-" ] || _mc_cell="#$_mc_pr"
      merged_section+=$'\n'"| $_mc_tid | $_mc_out | $_mc_cell |"
    done <<<"$merged_rows"
  fi
  pr_body=$(
    cat <<EOF
## Epic Integration PR — $epic_id

This PR integrates all completed child tickets from the \`$branch\` epic branch into \`$base\`.

**IMPORTANT: This PR must never be auto-merged.** Review and merge manually.

### Branch Directive
- **Branch:** \`$branch\`
- **Base:** \`$base\`
$policy_line
- **Sync Policy:** \`$_DIRECTIVE_SYNC_POLICY\`$merged_section
EOF
  )

  local _pr_url
  if ! _pr_url=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr create --repo "$repo_slug" \
    --head "$branch" --base "$base" \
    --title "$pr_title" --body "$pr_body" 2>/dev/null); then
    echo "epic-branch: failed to open integration PR for epic $epic_id" >&2
    return 1
  fi

  EPIC_BRANCH_PR_STATE="open"
  echo "epic-branch: opened integration PR from '$branch' to '$base' for epic $epic_id"

  # pr-created capture for epic integration PRs, only when the caller has a
  # pipeline log open — epic branch sync can run outside any single ticket's
  # pipeline run. lib/pr-evidence.sh is the one writer of the marker and the
  # pr-opened event (GitHub #525).
  local _eb_log="${LOG_FILE:-${TAP_LOG:-}}"
  if [ -n "$_eb_log" ] && [ -n "$_pr_url" ]; then
    if ! declare -f record_pr_created >/dev/null 2>&1; then
      _EB_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
      [ -f "$_EB_LIB_DIR/pr-evidence.sh" ] && source "$_EB_LIB_DIR/pr-evidence.sh"
    fi
    if declare -f record_pr_created >/dev/null 2>&1; then
      record_pr_created --new --epic "$_eb_log" "$epic_id" "$_pr_url" >/dev/null 2>&1 || true
    fi
  fi

  return 0
}

# ── Self-test mode ────────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ]; then
  set -- ""
  echo "Running self-tests..."

  # Source deps
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  source "$SCRIPT_DIR/config.sh" 2>/dev/null || true
  # planned-ticket-check.sh for _extract_md_section, _extract_field, _validate_enum, _validate_iso8601
  source "$SCRIPT_DIR/planned-ticket-check.sh" 2>/dev/null || true
  source "$SCRIPT_DIR/branch-directive-check.sh" 2>/dev/null || true

  # ── _parse_directive smoke tests ───────────────────────────────────────────

  valid_desc=$(
    cat <<'EODESC'
## Branch Directive
**Schema-Version:** 1
**Branch:** epic/test-branch
**Base:** develop
**Merge Policy:** on-all-children-done
**Sync Policy:** rebase-on-base-change
**Created:** 2026-07-25T10:00:00Z
EODESC
  )
  _parse_directive "$valid_desc" && echo "PASS: parse valid directive" || echo "FAIL: parse valid directive"
  [ "$_DIRECTIVE_BRANCH" = "epic/test-branch" ] && echo "PASS: branch parsed" || echo "FAIL: branch: got '$_DIRECTIVE_BRANCH'"
  [ "$_DIRECTIVE_BASE" = "develop" ] && echo "PASS: base parsed" || echo "FAIL: base: got '$_DIRECTIVE_BASE'"
  [ "$_DIRECTIVE_MERGE_POLICY" = "on-all-children-done" ] && echo "PASS: merge policy parsed" || echo "FAIL: merge policy: got '$_DIRECTIVE_MERGE_POLICY'"
  [ "$_DIRECTIVE_SYNC_POLICY" = "rebase-on-base-change" ] && echo "PASS: sync policy parsed" || echo "FAIL: sync policy: got '$_DIRECTIVE_SYNC_POLICY'"

  # Absent directive
  _parse_directive "No directive here" && echo "FAIL: absent directive should return non-zero" || echo "PASS: absent directive returns non-zero"

  # Malformed directive — missing required fields
  bad_desc=$(
    cat <<'EODESC'
## Branch Directive
**Schema-Version:** 1
**Branch:** epic/bad
**Base:** develop
EODESC
  )
  _parse_directive "$bad_desc" && echo "FAIL: malformed directive should return non-zero" || echo "PASS: malformed directive returns non-zero"

  # Sync policy "none"
  none_desc=$(
    cat <<'EODESC'
## Branch Directive
**Schema-Version:** 1
**Branch:** epic/syncless
**Base:** main
**Merge Policy:** manual
**Sync Policy:** none
**Created:** 2026-07-25T10:00:00Z
EODESC
  )
  _parse_directive "$none_desc" && echo "PASS: parse sync=none directive" || echo "FAIL: parse sync=none directive"
  [ "$_DIRECTIVE_SYNC_POLICY" = "none" ] && echo "PASS: sync policy none" || echo "FAIL: sync policy: got '$_DIRECTIVE_SYNC_POLICY'"

  # ── _branch_exists tests ──────────────────────────────────────────────────

  # git-ok-begin: self-test fixture: a throwaway repository under mktemp, only with --self-test
  test_repo=$(mktemp -d)
  git -C "$test_repo" init -b main 2>/dev/null || git -C "$test_repo" init
  git -C "$test_repo" config user.email "test@test.com"
  git -C "$test_repo" config user.name "Test"
  echo "hello" >"$test_repo/README.md"
  git -C "$test_repo" add -A
  git -C "$test_repo" commit -m "initial" --no-gpg-sign

  # Create a branch
  git -C "$test_repo" checkout -b "feat/exists" 2>/dev/null
  git -C "$test_repo" checkout main 2>/dev/null

  _branch_exists "$test_repo" "feat/exists" && echo "PASS: branch_exists finds local branch" || echo "FAIL: branch_exists missed local branch"
  _branch_exists "$test_repo" "main" && echo "PASS: branch_exists finds main" || echo "FAIL: branch_exists missed main"
  ! _branch_exists "$test_repo" "no/such-branch" && echo "PASS: branch_exists rejects nonexistent" || echo "FAIL: branch_exists should reject nonexistent"

  # ── _base_advanced tests ──────────────────────────────────────────────────

  git -C "$test_repo" checkout main 2>/dev/null
  epic_branch="feat/epic-test"
  git -C "$test_repo" checkout -b "$epic_branch" 2>/dev/null

  # Create an "origin/main" proper remote ref by using git update-ref
  git -C "$test_repo" checkout main 2>/dev/null
  echo "advance" >"$test_repo/advance.txt"
  git -C "$test_repo" add advance.txt
  git -C "$test_repo" commit -m "advance base" --no-gpg-sign
  # Create a proper refs/remotes/origin/main pointing to the advanced main
  git -C "$test_repo" update-ref refs/remotes/origin/main HEAD 2>/dev/null

  _base_advanced "$test_repo" "$epic_branch" "main" && echo "PASS: base_advanced detects advancement" || echo "FAIL: base_advanced should detect advancement"

  # Make them equal: merge the advanced base into epic branch, update origin/main
  git -C "$test_repo" checkout "$epic_branch" 2>/dev/null
  git -C "$test_repo" merge main -m "merge" --no-gpg-sign 2>/dev/null || true
  git -C "$test_repo" update-ref refs/remotes/origin/main HEAD 2>/dev/null

  ! _base_advanced "$test_repo" "$epic_branch" "main" && echo "PASS: base_advanced no-op when equal" || echo "FAIL: base_advanced should report no advancement"

  # Cleanup
  rm -rf "$test_repo"

  # ── _resolve_repo tests ───────────────────────────────────────────────────

  good_repo=$(mktemp -d)
  git -C "$good_repo" init 2>/dev/null
  _resolve_repo "$good_repo" >/dev/null 2>&1 && echo "PASS: resolve_repo accepts git repo" || echo "FAIL: resolve_repo should accept git repo"
  rm -rf "$good_repo"

  bad_repo=$(mktemp -d)
  ! _resolve_repo "$bad_repo" >/dev/null 2>&1 && echo "PASS: resolve_repo rejects non-git dir" || echo "FAIL: resolve_repo should reject non-git dir"
  rm -rf "$bad_repo"

  # git-ok-end
  echo "Self-tests complete."
  exit 0
fi
