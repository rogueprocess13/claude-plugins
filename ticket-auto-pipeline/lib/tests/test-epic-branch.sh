#!/usr/bin/env bash
# test-epic-branch.sh — unit tests for lib/epic-branch.sh
# Creates real git repo fixtures and tests branch create/sync/readiness/PR/dry-run.
# Usage: bash test-epic-branch.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── CI-safe declare guards ───────────────────────────────────────────────────
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() { :; }
fi
if ! declare -f hb_gate >/dev/null 2>&1; then
  hb_gate() { :; }
fi
if ! declare -f heartbeat >/dev/null 2>&1; then
  heartbeat() { :; }
fi

# ── Mock helpers ──────────────────────────────────────────────────────────────

# Default mock: epic with a valid directive
MOCK_EPIC_DESC=$(
  cat <<'EODESC'
## Branch Directive
**Schema-Version:** 1
**Branch:** epic/test-branch
**Base:** main
**Merge Policy:** on-all-children-done
**Sync Policy:** rebase-on-base-change
**Created:** 2026-07-25T10:00:00Z
EODESC
)

# Mock epic description with sync policy "none"
MOCK_EPIC_DESC_SYNC_NONE=$(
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

# Mock get_issue — controlled via MOCK_DESCRIPTION env var
get_issue() {
  local desc="${MOCK_DESCRIPTION:-$MOCK_EPIC_DESC}"
  # Escape the description for JSON embedding
  local escaped
  escaped=$(echo "$desc" | jq -Rs .)
  # get_issue in lib/linear-api.sh returns the unwrapped .data.issue object,
  # not the full GraphQL envelope. The stub must match that shape.
  echo "{\"description\":$escaped}"
}

# Source the library under test (and its transitive deps)
source "$LIB_DIR/config.sh"
# planned-ticket-check.sh provides _extract_md_section, _extract_field used by branch-directive-check.sh
source "$LIB_DIR/planned-ticket-check.sh" 2>/dev/null || true
source "$LIB_DIR/branch-directive-check.sh" 2>/dev/null || true
source "$LIB_DIR/epic-branch.sh"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_run_exit_code() {
  local name="$1"
  local expected="$2"
  shift 2
  local actual=0
  "$@" 2>/dev/null || actual=$?
  if [ "$actual" -eq "$expected" ]; then
    echo "PASS: $name (exit $actual)"
    ((PASS++)) || true
  else
    echo "FAIL: $name (expected exit $expected, got $actual)"
    ((FAIL++)) || true
  fi
}

# ── Fixture ──────────────────────────────────────────────────────────────────

_setup_fixture() {
  FIXTURE_DIR=$(mktemp -d)

  # Create a bare "origin" repo that can accept pushes
  ORIGIN_REPO="$FIXTURE_DIR/origin.git"
  mkdir -p "$ORIGIN_REPO"
  git -C "$ORIGIN_REPO" init --bare -b main 2>/dev/null || git -C "$ORIGIN_REPO" init --bare

  # Create the working repo, add an initial commit, and push to origin
  FIXTURE_REPO="$FIXTURE_DIR/repo"
  mkdir -p "$FIXTURE_REPO"
  git -C "$FIXTURE_REPO" init -b main 2>/dev/null || git -C "$FIXTURE_REPO" init
  git -C "$FIXTURE_REPO" config user.email "test@test.com"
  git -C "$FIXTURE_REPO" config user.name "Test"
  git -C "$FIXTURE_REPO" remote add origin "$ORIGIN_REPO"
  echo "hello" >"$FIXTURE_REPO/README.md"
  git -C "$FIXTURE_REPO" add -A
  git -C "$FIXTURE_REPO" commit -m "initial" --no-gpg-sign
  git -C "$FIXTURE_REPO" push origin main >/dev/null 2>&1

  # Set origin/main ref to match pushed main
  git -C "$FIXTURE_REPO" fetch origin >/dev/null 2>&1
}

# _commit_on_epic_branch <repo_path> [branch]
# Puts a commit on the epic branch so it carries work beyond base.
#
# epic_branch_open_pr deliberately skips a repo whose epic branch has no
# commits beyond base, so a PR fixture built only from ensure_epic_branch —
# which creates the branch AT base — exercises the skip path, not the PR path.
# Every open_pr test must therefore look like a real epic branch.
_commit_on_epic_branch() {
  local repo="$1"
  local branch="${2:-epic/test-branch}"
  local prev
  prev=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null)
  git -C "$repo" checkout -q "$branch" 2>/dev/null || return 1
  echo "child work" >>"$repo/CHILD.md"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "child ticket work" --no-gpg-sign || return 1
  git -C "$repo" checkout -q "$prev" 2>/dev/null || true
  return 0
}

echo "=== Create tests ==="
echo ""

# ── 2.2: Create case ────────────────────────────────────────────────────────

test_create_branch() {
  _setup_fixture

  # Branch creation must be a plain ref operation — the shared clone's
  # checked-out branch and working tree are untouched.
  local head_before status_before
  head_before=$(git -C "$FIXTURE_REPO" rev-parse --abbrev-ref HEAD)
  status_before=$(git -C "$FIXTURE_REPO" status --porcelain)

  # ensure_epic_branch should create and push the branch
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Branch exists locally
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || {
    echo "  branch not created locally" >&2
    return 1
  }

  # Branch was created from main
  local merge_base
  merge_base=$(git -C "$FIXTURE_REPO" merge-base "epic/test-branch" "main" 2>/dev/null)
  local main_head
  main_head=$(git -C "$FIXTURE_REPO" rev-parse main)
  [ "$merge_base" = "$main_head" ] || {
    echo "  branch not based on main" >&2
    return 1
  }

  # Checked-out branch unchanged
  local head_after
  head_after=$(git -C "$FIXTURE_REPO" rev-parse --abbrev-ref HEAD)
  [ "$head_after" = "$head_before" ] || {
    echo "  checked-out branch moved: $head_before → $head_after" >&2
    return 1
  }

  # Working tree unchanged
  local status_after
  status_after=$(git -C "$FIXTURE_REPO" status --porcelain)
  [ "$status_after" = "$status_before" ] || {
    echo "  working tree modified: before=[$status_before] after=[$status_after]" >&2
    return 1
  }

  return 0
}
_run "create epic branch from declared base" test_create_branch

# ── 2.3: Idempotent create ─────────────────────────────────────────────────

test_idempotent_create() {
  _setup_fixture

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Get the commit of the epic branch after first create
  local head1
  head1=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")

  # Second call should exit 0, branch unchanged
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  second ensure_epic_branch failed" >&2
    return 1
  }

  local head2
  head2=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")
  [ "$head1" = "$head2" ] || {
    echo "  branch modified on second call" >&2
    return 1
  }

  return 0
}
_run "idempotent create does not modify existing branch" test_idempotent_create

# ── 2.3b: Push-failure wedge regression ─────────────────────────────────────
# Creation succeeds locally, push fails. The local ref must be cleaned up so
# _branch_exists does not short-circuit every later cycle — the remote branch
# would otherwise never be (re)created.

test_push_failure_cleans_local_ref() {
  _setup_fixture

  # Break the remote AFTER the initial fixture push so origin/main is still
  # resolvable locally: `git branch epic/test-branch origin/main` succeeds,
  # then `git push origin` fails.
  git -C "$FIXTURE_REPO" remote set-url origin "$FIXTURE_DIR/nonexistent-remote.git"

  local exit_code=0
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>/dev/null || exit_code=$?
  [ "$exit_code" -eq 1 ] || {
    echo "  expected exit 1 on push failure, got $exit_code" >&2
    return 1
  }

  # Wedge fix: the half-created local ref must not survive the failure.
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  local ref left behind after failed push — retry wedge" >&2
    return 1
  }

  # Restore the remote — the next dispatch cycle must succeed, proving the
  # failure did not wedge future retries.
  git -C "$FIXTURE_REPO" remote set-url origin "$ORIGIN_REPO"
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  second ensure after remote restore failed" >&2
    return 1
  }
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || {
    echo "  branch not created after remote restore" >&2
    return 1
  }

  return 0
}
_run "push failure cleans local ref, retry succeeds" test_push_failure_cleans_local_ref

# A helper stopped between the local `git branch` and the end of the push
# (fleetd stops the dispatch helper at its time limit) runs no clean-up: the
# local ref stays and origin has no branch. The next run must push it.
test_stopped_push_is_pushed_by_the_next_run() {
  _setup_fixture

  # The stop: the process is killed inside the push, so nothing after it
  # runs (the push is read in a command substitution, hence the kill of the
  # subshell that runs ensure_epic_branch, not an exit).
  (
    _victim=$BASHPID
    control_git_legacy() {
      case " $* " in *" push "*)
        kill -KILL "$_victim"
        sleep 5
        ;;
      esac
      command git "$@"
    }
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1
  ) || true
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || {
    echo "  fixture: the stopped run left no local ref" >&2
    return 1
  }
  git -C "$ORIGIN_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  fixture: the stopped run reached origin" >&2
    return 1
  }

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || {
    echo "  second run failed" >&2
    return 1
  }
  git -C "$ORIGIN_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || {
    echo "  the epic branch is still not on origin after the second run" >&2
    return 1
  }
  return 0
}
_run "a run stopped inside the push is pushed by the next run" test_stopped_push_is_pushed_by_the_next_run

# What stays as it was: a local-only branch that holds commits of its own is
# somebody's work and is not pushed, and with a failed fetch nothing is known
# about origin, so the local ref is taken as "exists".
test_local_only_branch_left_alone() {
  _setup_fixture

  git -C "$FIXTURE_REPO" branch "epic/test-branch" main
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || {
    echo "  a local branch with commits made ensure fail" >&2
    return 1
  }
  git -C "$ORIGIN_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  a local branch with commits of its own was pushed" >&2
    return 1
  }

  _setup_fixture
  git -C "$FIXTURE_REPO" branch "epic/test-branch" main
  git -C "$FIXTURE_REPO" remote set-url origin "$FIXTURE_DIR/nonexistent-remote.git"
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || {
    echo "  a failed fetch with a local ref made ensure fail" >&2
    return 1
  }
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || {
    echo "  the local ref was removed after a failed fetch" >&2
    return 1
  }

  _setup_fixture
  git -C "$FIXTURE_REPO" branch "epic/test-branch" main
  FLEET_DRY_RUN=true ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || return 1
  git -C "$ORIGIN_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  a dry run pushed" >&2
    return 1
  }
  return 0
}
_run "a local-only branch with commits, a failed fetch, a dry run: no push" test_local_only_branch_left_alone

# ── 2.3c: Pre-push hook handling for zero-commit ref creation (GH #381) ──────
# The epic branch is created as a plain ref at origin/<base> — zero new
# commits — so a repo-local pre-push hook has no code to check; it runs its
# preflight against whatever the shared clone has checked out, which may be an
# unrelated stale branch. ensure_epic_branch skips the hook for exactly that
# case, and only that case.

# Installs a pre-push hook that always rejects, optionally echoing $2 to stderr.
_install_failing_pre_push_hook() {
  local repo="$1"
  local sentinel="${2:-}"
  mkdir -p "$repo/.git/hooks"
  cat >"$repo/.git/hooks/pre-push" <<EOHOOK
#!/usr/bin/env bash
echo "${sentinel}" >&2
exit 1
EOHOOK
  chmod +x "$repo/.git/hooks/pre-push"
}

test_zero_commit_push_skips_hook() {
  _setup_fixture
  _install_failing_pre_push_hook "$FIXTURE_REPO"

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || {
    echo "  ensure_epic_branch failed despite zero-commit hook skip" >&2
    return 1
  }

  # The branch must actually have reached origin, not just been created locally.
  git -C "$ORIGIN_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || {
    echo "  branch missing on origin — push did not land" >&2
    return 1
  }

  return 0
}
_run "zero-commit push skips pre-push hook" test_zero_commit_push_skips_hook

test_push_verify_override_honours_hook() {
  _setup_fixture
  _install_failing_pre_push_hook "$FIXTURE_REPO"

  local rc=0
  EPIC_BRANCH_PUSH_VERIFY=true \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "  expected exit 1 with EPIC_BRANCH_PUSH_VERIFY=true, got $rc" >&2
    return 1
  }

  # Same wedge guarantee as any other push failure.
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  local ref left behind after hook-rejected push" >&2
    return 1
  }

  return 0
}
_run "EPIC_BRANCH_PUSH_VERIFY=true honours the hook" test_push_verify_override_honours_hook

test_push_failure_reports_hook_reason() {
  _setup_fixture
  _install_failing_pre_push_hook "$FIXTURE_REPO" "HOOK-SENTINEL-381"

  local err
  err=$(EPIC_BRANCH_PUSH_VERIFY=true \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 >/dev/null) || true

  case "$err" in
  *HOOK-SENTINEL-381*) ;;
  *)
    echo "  push failure did not report the hook's reason: $err" >&2
    return 1
    ;;
  esac

  case "$err" in
  *"failed to push branch"*) ;;
  *)
    echo "  push failure message lost its prefix: $err" >&2
    return 1
    ;;
  esac

  return 0
}
_run "push failure reports the hook's own reason" test_push_failure_reports_hook_reason

# The load-bearing guard: the no-verify path must never leak to a ref that
# actually carries commits. The creation step is intercepted so the epic ref
# lands on a real commit beyond origin/main — ensure_epic_branch must detect
# that the zero-commit invariant does not hold and let the hook run.
# The git() override below is deliberate and scoped to this function; calls
# before it are meant to hit the real binary (SC2218, shellcheck >= 0.10).
# shellcheck disable=SC2218
test_non_zero_commit_push_still_verified() {
  _setup_fixture
  _install_failing_pre_push_hook "$FIXTURE_REPO"

  # Build a commit beyond origin/main without touching the working tree.
  local base tree extra
  base=$(git -C "$FIXTURE_REPO" rev-parse origin/main)
  tree=$(git -C "$FIXTURE_REPO" rev-parse "origin/main^{tree}")
  extra=$(GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@test.com \
    GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@test.com \
    git -C "$FIXTURE_REPO" commit-tree "$tree" -p "$base" -m "extra work")

  # Intercept only `git -C <repo> branch <epic-branch> origin/main`.
  _ZERO_COMMIT_OVERRIDE_SHA="$extra"
  git() {
    if [ "$3" = "branch" ] && [ "$4" = "epic/test-branch" ]; then
      command git -C "$2" branch "epic/test-branch" "$_ZERO_COMMIT_OVERRIDE_SHA"
      return $?
    fi
    command git "$@"
  }

  local rc=0
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || rc=$?
  unset -f git

  [ "$rc" -eq 1 ] || {
    echo "  hook was skipped for a ref carrying commits (exit $rc)" >&2
    return 1
  }

  command git -C "$ORIGIN_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  unverified branch reached origin" >&2
    return 1
  }

  return 0
}
_run "non-zero-commit push is still hook-verified" test_non_zero_commit_push_still_verified

# Creation failure: the directive's base does not exist on origin, so the
# `git branch <branch> origin/<base>` call fails. Exit 1, no local ref left.
test_create_failure_nonexistent_base() {
  _setup_fixture

  local rc=0
  MOCK_DESCRIPTION='## Branch Directive
**Schema-Version:** 1
**Branch:** epic/nope-base
**Base:** develop
**Merge Policy:** manual
**Sync Policy:** none' \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "  expected exit 1 on creation failure, got $rc" >&2
    return 1
  }
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/nope-base" >/dev/null 2>&1 && {
    echo "  half-created branch left behind after failed create" >&2
    return 1
  }
  return 0
}
_run "creation failure leaves no local ref" test_create_failure_nonexistent_base

# ── 2.4: No-directive case ──────────────────────────────────────────────────

test_no_directive() {
  _setup_fixture

  # Override mock to return description with no directive
  MOCK_DESCRIPTION="No directive here, just a regular epic." \
    ensure_epic_branch "CRE-101" "$FIXTURE_REPO" 2>&1 || {
    echo "  ensure_epic_branch should exit 0 for no directive" >&2
    return 1
  }

  # Verify no branch was created
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  branch was created despite no directive" >&2
    return 1
  }

  return 0
}
_run "no-directive epic is a clean no-op" test_no_directive

echo ""
echo "=== Sync tests ==="
echo ""

# ── 2.5: Sync case — advanced base integrated ───────────────────────────────

test_sync_advanced_base() {
  _setup_fixture

  # Create the epic branch first
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Advance main with a new commit AND push to origin
  git -C "$FIXTURE_REPO" checkout main 2>/dev/null
  echo "advance" >"$FIXTURE_REPO/advance.txt"
  git -C "$FIXTURE_REPO" add advance.txt
  git -C "$FIXTURE_REPO" commit -m "advance base" --no-gpg-sign
  git -C "$FIXTURE_REPO" push origin main >/dev/null 2>&1

  # Sync — should integrate the advance
  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  sync failed unexpectedly" >&2
    return 1
  }

  # Epic branch should now contain the advance commit
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 || return 1
  local main_head epic_head merge_base
  main_head=$(git -C "$FIXTURE_REPO" rev-parse main)
  epic_head=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")
  merge_base=$(git -C "$FIXTURE_REPO" merge-base "epic/test-branch" "main" 2>/dev/null)

  # merge-base should be main's HEAD (meaning epic has all of main's commits)
  [ "$merge_base" = "$main_head" ] || {
    echo "  sync did not integrate base changes (merge_base=$merge_base, main_head=$main_head)" >&2
    return 1
  }

  return 0
}
_run "sync integrates advanced base" test_sync_advanced_base

# ── 2.6: Sync policy "none" — no action ─────────────────────────────────────

test_sync_policy_none() {
  _setup_fixture

  # Create epic branch with sync=none directive
  MOCK_DESCRIPTION="$MOCK_EPIC_DESC_SYNC_NONE" \
    ensure_epic_branch "CRE-102" "$FIXTURE_REPO" 2>&1 || return 1

  # Advance main and push to origin
  git -C "$FIXTURE_REPO" checkout main 2>/dev/null
  echo "advance" >"$FIXTURE_REPO/advance.txt"
  git -C "$FIXTURE_REPO" add advance.txt
  git -C "$FIXTURE_REPO" commit -m "advance base" --no-gpg-sign
  git -C "$FIXTURE_REPO" push origin main >/dev/null 2>&1

  local head_before
  head_before=$(git -C "$FIXTURE_REPO" rev-parse "epic/syncless")

  # Sync should no-op
  MOCK_DESCRIPTION="$MOCK_EPIC_DESC_SYNC_NONE" \
    epic_branch_sync "CRE-102" "$FIXTURE_REPO" 2>&1 || {
    echo "  sync should exit 0 for policy=none" >&2
    return 1
  }

  local head_after
  head_after=$(git -C "$FIXTURE_REPO" rev-parse "epic/syncless")
  [ "$head_before" = "$head_after" ] || {
    echo "  branch was modified despite sync policy none" >&2
    return 1
  }

  return 0
}
_run "sync policy=none takes no action" test_sync_policy_none

# ── 2.7: Unadvanced base — no commit, no push ───────────────────────────────

test_sync_unadvanced_base() {
  _setup_fixture

  # Create the epic branch
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Don't advance main — run sync immediately

  # Count commits on epic branch before
  local count_before
  count_before=$(git -C "$FIXTURE_REPO" rev-list --count "epic/test-branch" 2>/dev/null)

  # Sync should no-op
  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  sync failed on unadvanced base" >&2
    return 1
  }

  local count_after
  count_after=$(git -C "$FIXTURE_REPO" rev-list --count "epic/test-branch" 2>/dev/null)
  [ "$count_before" = "$count_after" ] || {
    echo "  commit count changed despite unadvanced base" >&2
    return 1
  }

  return 0
}
_run "unadvanced base is a no-op" test_sync_unadvanced_base

# ── 2.8: Conflict case — branch left untouched, non-zero exit ────────────────

test_sync_conflict() {
  _setup_fixture

  # Create the epic branch
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Switch to epic branch, make a change, and push it
  git -C "$FIXTURE_REPO" checkout "epic/test-branch" 2>/dev/null
  echo "epic change" >"$FIXTURE_REPO/README.md"
  git -C "$FIXTURE_REPO" add README.md
  git -C "$FIXTURE_REPO" commit -m "epic change" --no-gpg-sign
  git -C "$FIXTURE_REPO" push origin "epic/test-branch" >/dev/null 2>&1

  # Advance main with a conflicting change and push
  git -C "$FIXTURE_REPO" checkout main 2>/dev/null
  echo "conflicting main change" >"$FIXTURE_REPO/README.md"
  git -C "$FIXTURE_REPO" add README.md
  git -C "$FIXTURE_REPO" commit -m "conflicting main change" --no-gpg-sign
  git -C "$FIXTURE_REPO" push origin main >/dev/null 2>&1

  local head_before
  head_before=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")

  # Sync should fail with non-zero exit
  local sync_exit=0
  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>/dev/null || sync_exit=$?

  [ "$sync_exit" -ne 0 ] || {
    echo "  sync should exit non-zero on conflict" >&2
    return 1
  }

  # Branch should be untouched (HEAD before == HEAD after)
  local head_after
  head_after=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")
  [ "$head_before" = "$head_after" ] || {
    echo "  branch was modified despite conflict" >&2
    return 1
  }

  # Verify no force-push marker in reflog (best-effort check)
  # The key assertion: sync exited non-zero and branch is unchanged
  return 0
}
_run "conflict leaves branch untouched and exits non-zero" test_sync_conflict

# _push_from_second_clone <branch> <file>
# Puts one commit on origin's <branch> from a second clone, the way a pull
# request merged on GitHub does: origin moves, the fixture's local ref does not.
_push_from_second_clone() {
  local branch="$1" file="$2"
  local clone="$FIXTURE_DIR/second-$RANDOM"
  git clone -q "$ORIGIN_REPO" "$clone" >/dev/null 2>&1 || return 1
  git -C "$clone" config user.email "test@test.com"
  git -C "$clone" config user.name "Test"
  git -C "$clone" checkout -q "$branch" 2>/dev/null || return 1
  echo "$file" >"$clone/$file"
  git -C "$clone" add -A
  git -C "$clone" commit -q -m "add $file" --no-gpg-sign || return 1
  git -C "$clone" push -q origin "$branch" >/dev/null 2>&1 || return 1
}

# Origin's epic branch moved (a child pull request merged there) and the base
# moved too: the sync takes in origin's epic branch first, so its push is a
# fast-forward and origin's epic branch ends with both commits.
test_sync_takes_in_origin_epic_branch() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _push_from_second_clone "epic/test-branch" "child.txt" || return 1
  _push_from_second_clone "main" "base.txt" || return 1

  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  sync failed although both changes merge cleanly" >&2
    return 1
  }
  local f
  for f in child.txt base.txt; do
    git -C "$ORIGIN_REPO" cat-file -e "epic/test-branch:$f" 2>/dev/null || {
      echo "  origin's epic branch lacks $f" >&2
      return 1
    }
  done
  return 0
}
_run "sync takes in origin's epic branch before it merges the base" test_sync_takes_in_origin_epic_branch

# A push that failed once leaves the merge on the local epic branch only. The
# next run must still see that origin's epic branch lacks the base, and push.
test_sync_pushes_again_after_failed_push() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _push_from_second_clone "main" "base.txt" || return 1

  mkdir -p "$ORIGIN_REPO/hooks"
  printf '#!/bin/sh\nexit 1\n' >"$ORIGIN_REPO/hooks/pre-receive"
  chmod +x "$ORIGIN_REPO/hooks/pre-receive"
  if epic_branch_sync "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1; then
    echo "  first sync should fail: origin rejects the push" >&2
    return 1
  fi
  rm -f "$ORIGIN_REPO/hooks/pre-receive"

  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  second sync failed" >&2
    return 1
  }
  git -C "$ORIGIN_REPO" cat-file -e "epic/test-branch:base.txt" 2>/dev/null || {
    echo "  origin's epic branch still lacks the base commit after the second sync" >&2
    return 1
  }
  return 0
}
_run "sync pushes again after a failed push" test_sync_pushes_again_after_failed_push

# Origin's epic branch was deleted (its integration pull request merged) and
# the tracking ref is still here: no fetch prunes it. The local branch holds
# the base already, so there is nothing to do, and the sync must not push
# (a push would make the deleted branch again, on every run).
test_sync_does_not_push_a_deleted_epic_branch() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  git -C "$ORIGIN_REPO" branch -D "epic/test-branch" >/dev/null 2>&1 || return 1
  _push_from_second_clone "main" "base.txt" || return 1
  git -C "$FIXTURE_REPO" fetch -q origin >/dev/null 2>&1
  git -C "$FIXTURE_REPO" checkout -q "epic/test-branch" 2>/dev/null || return 1
  git -C "$FIXTURE_REPO" merge -q origin/main >/dev/null 2>&1 || return 1
  git -C "$FIXTURE_REPO" checkout -q main 2>/dev/null
  git -C "$FIXTURE_REPO" rev-parse --verify --quiet "refs/remotes/origin/epic/test-branch" >/dev/null || {
    echo "  fixture: the stale tracking ref is gone" >&2
    return 1
  }

  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  if git -C "$ORIGIN_REPO" rev-parse --verify --quiet "refs/heads/epic/test-branch" >/dev/null; then
    echo "  sync pushed the epic branch that origin had deleted" >&2
    return 1
  fi
  return 0
}
_run "sync does not push an epic branch that origin deleted" test_sync_does_not_push_a_deleted_epic_branch

# The epic branch is on origin only (no local ref yet) and the checked-out
# base tracks a path of the same name: the sync must take the name as a
# branch, never as a path.
test_sync_reads_the_branch_name_as_a_branch() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  git -C "$FIXTURE_REPO" branch -D "epic/test-branch" >/dev/null 2>&1 || return 1
  mkdir -p "$FIXTURE_REPO/epic"
  echo "a file" >"$FIXTURE_REPO/epic/test-branch"
  git -C "$FIXTURE_REPO" add -A
  git -C "$FIXTURE_REPO" commit -q -m "a path named as the branch" --no-gpg-sign || return 1
  git -C "$FIXTURE_REPO" push -q origin main >/dev/null 2>&1 || return 1

  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  sync failed: the branch name was not read as a branch" >&2
    return 1
  }
  git -C "$ORIGIN_REPO" merge-base --is-ancestor main "epic/test-branch" 2>/dev/null || {
    echo "  origin's epic branch lacks the base commit" >&2
    return 1
  }
  [ "$(git -C "$FIXTURE_REPO" rev-parse --abbrev-ref HEAD)" = main ] || {
    echo "  the repository was not left on its own branch" >&2
    return 1
  }
  return 0
}
_run "sync reads the epic branch name as a branch, not as a path" test_sync_reads_the_branch_name_as_a_branch

echo ""
echo "=== Readiness tests ==="
echo ""

# ── 2.9: Readiness cases ────────────────────────────────────────────────────
# tracker-planner-and-fallback-cutover (3.4): epic_branch_children_done is
# manifest-only now — no live Linear query, no 2-arg override. The inline-
# JSON/fetch-path tests that lived here (live-shaped .state.name/.labels
# child objects, get_parent_with_children stubs) tested exactly the
# fallback this change deletes and are removed per the audit's rule that a
# test asserting only a retired read path is deleted, not adapted. Manifest-
# path readiness (all-Done, missing-child-log not-ready, no-manifest
# not-ready) is covered by the tests further below.

echo ""
echo "=== PR tests ==="
echo ""

# ── 2.10: PR cases ──────────────────────────────────────────────────────────

# Helper: create a mock gh that records calls
_setup_mock_gh() {
  MOCK_GH_DIR=$(mktemp -d)
  export MOCK_GH_DIR
  MOCK_GH_LOG="$MOCK_GH_DIR/gh.log"

  # Write a mock gh script
  cat >"$MOCK_GH_DIR/gh" <<'GHSCRIPT'
#!/usr/bin/env bash
echo "$@" >>"$MOCK_GH_DIR/gh.log"

case "$1" in
pr)
  case "$2" in
  list)
    # Return empty list (no existing PR) by default
    # Override via MOCK_GH_PR_EXISTS to simulate existing PR
    if [ "${MOCK_GH_PR_EXISTS:-}" = "true" ]; then
      echo '[{"number":42}]'
    else
      echo '[]'
    fi
    ;;
  create)
    echo "https://github.com/test/repo/pull/99"
    ;;
  esac
  ;;
esac
GHSCRIPT
  chmod +x "$MOCK_GH_DIR/gh"

  # Add to PATH and clear bash command hash
  export PATH="$MOCK_GH_DIR:$PATH"
  hash -r 2>/dev/null || true
}

# Override _get_epic_description to avoid needing Linear API
# The mock get_issue is already set up at the top of this file

# tracker-planner-and-fallback-cutover (3.4): epic_branch_open_pr's own
# readiness check is manifest-only now — every PR test below needs a real
# epic manifest with one Done child, not the deleted get_parent_with_children
# live fallback. Sets REPOS_ROOT/FLEET_PIPELINE_LOG_DIR (both exported so
# subsequent calls in the same test inherit them) and returns the two temp
# dirs via the globals _epb_repos_root/_epb_log_dir for the caller to clean up.
_seed_ready_epic_manifest() {
  _epb_repos_root=$(mktemp -d)
  _epb_log_dir=$(mktemp -d)
  export REPOS_ROOT="$_epb_repos_root" FLEET_PIPELINE_LOG_DIR="$_epb_log_dir"
  # write_epic_manifest, not add_epic_manifest_child: this must not depend on
  # ensure_epic_branch having already created a manifest (its own cache-
  # refresh only fires when REPOS_ROOT was already set, and callers here
  # set it after their own ensure_epic_branch call). branch/uat/merge values
  # are placeholders — epic_branch_open_pr resolves the real directive from
  # the mocked description, never from this manifest's own fields.
  write_epic_manifest "CRE-100" "epic/test-branch" "per-ticket" "manual" '["CRE-1"]' >/dev/null
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$_epb_log_dir/CRE-1-pipeline.log"
}
_cleanup_ready_epic_manifest() {
  rm -rf "${_epb_repos_root:-}" "${_epb_log_dir:-}"
  unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR _epb_repos_root _epb_log_dir
}

test_pr_opens_when_ready() {
  _setup_fixture

  # Create the epic branch first
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1

  # Override gh as a function (more reliable than PATH-based mock). The call
  # marker is a file, not a variable: epic_branch_open_pr now captures gh's
  # stdout via command substitution (`_pr_url=$(gh pr create ...)`) to build
  # the pr-created evidence record, which runs the mock inside a subshell —
  # a plain variable assignment there would not survive back to this scope.
  GH_PR_CREATE_MARKER=$(mktemp)
  rm -f "$GH_PR_CREATE_MARKER"
  export GH_PR_CREATE_MARKER
  gh() {
    case "$1" in
    pr)
      case "$2" in
      # gh pr list --jq '.[0].number // empty' outputs empty string when no PRs
      list) echo "" ;;
      create)
        touch "$GH_PR_CREATE_MARKER"
        echo "https://github.com/test/repo/pull/99"
        ;;
      esac
      ;;
    esac
  }
  export -f gh

  # Set a GitHub-style remote URL so slug extraction works
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  # Enable auto PR and call open_pr
  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  epic_branch_open_pr failed with exit $?" >&2
    return 1
  }

  # gh pr create should have been called
  if [ ! -f "$GH_PR_CREATE_MARKER" ]; then
    echo "  gh pr create was not called" >&2
    _cleanup_ready_epic_manifest
    return 1
  fi
  rm -f "$GH_PR_CREATE_MARKER"
  _cleanup_ready_epic_manifest

  return 0
}
_run "PR opens when ready and FLEET_EPIC_AUTO_PR=true" test_pr_opens_when_ready

test_pr_not_opened_when_auto_pr_false() {
  _setup_fixture

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  # Track if gh pr create was called
  GH_CREATE_CALLED=false
  gh() {
    case "$1" in
    pr)
      case "$2" in
      list) echo "" ;;
      create)
        GH_CREATE_CALLED=true
        echo "https://github.com/test/repo/pull/99"
        ;;
      esac
      ;;
    esac
  }
  export -f gh

  # Default: FLEET_EPIC_AUTO_PR is false
  FLEET_EPIC_AUTO_PR=false epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  epic_branch_open_pr should exit 0 even when auto-pr is off" >&2
    return 1
  }

  # gh pr create should NOT have been called
  if [ "$GH_CREATE_CALLED" = "true" ]; then
    echo "  gh pr create was called despite FLEET_EPIC_AUTO_PR=false" >&2
    _cleanup_ready_epic_manifest
    return 1
  fi

  _cleanup_ready_epic_manifest
  return 0
}
_run "PR not opened when readiness present but FLEET_EPIC_AUTO_PR=false" test_pr_not_opened_when_auto_pr_false

test_pr_idempotent() {
  _setup_fixture

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1

  # gh mock records its calls so the "no duplicate PR" invariant is asserted,
  # not assumed: pr create must NEVER be called while a PR already exists.
  local gh_log
  gh_log="$FIXTURE_DIR/gh-create.log"
  gh() {
    echo "$*" >>"$gh_log"
    case "$1" in
    pr)
      case "$2" in
      list) echo "42" ;;
      create) echo "https://github.com/test/repo/pull/99" ;;
      esac
      ;;
    esac
  }
  export -f gh

  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  # First call: existing PR detected → no-op.
  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  epic_branch_open_pr failed" >&2
    return 1
  }
  # Second call: still no create.
  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  second epic_branch_open_pr failed" >&2
    return 1
  }

  ! grep -q "pr create" "$gh_log" || {
    echo "  gh pr create called despite existing PR: $(cat "$gh_log")" >&2
    _cleanup_ready_epic_manifest
    return 1
  }
  local list_count
  list_count=$(grep -c "pr list" "$gh_log" 2>/dev/null || true)
  [ "$list_count" = "2" ] || {
    echo "  expected existing-PR check on both calls, got ${list_count}" >&2
    _cleanup_ready_epic_manifest
    return 1
  }
  _cleanup_ready_epic_manifest
  return 0
}
_run "idempotent PR open — second call is no-op" test_pr_idempotent

test_pr_skipped_when_no_commits_on_epic_branch() {
  _setup_fixture

  # Branch created AT base and left there — this repo is one the epic never
  # touched. Note the absence of _commit_on_epic_branch. Readiness is still
  # seeded (manifest-only now) so this test genuinely exercises the
  # has-commits short-circuit, which runs after the readiness check.
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  local gh_log="${FIXTURE_DIR}/gh.log"
  : >"$gh_log"
  gh() {
    echo "gh $*" >>"$gh_log"
    case "$2" in
    list) echo "" ;;
    esac
    return 0
  }
  export -f gh

  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    echo "  open_pr should exit 0 when there is nothing to integrate" >&2
    return 1
  }

  # Skipped before any GitHub interaction at all — not merely before create.
  if [ -s "$gh_log" ]; then
    echo "  gh invoked for a repo with no epic commits: $(cat "$gh_log")" >&2
    _cleanup_ready_epic_manifest
    return 1
  fi
  _cleanup_ready_epic_manifest
  return 0
}
_run "PR skipped when epic branch has no commits beyond base" test_pr_skipped_when_no_commits_on_epic_branch

test_pr_proceeds_when_epic_branch_has_commits() {
  _setup_fixture

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  # File-based call marker — see test_pr_opens_when_ready for why a plain
  # variable set inside gh() does not survive the command substitution
  # subshell that captures the PR URL.
  GH_PR_CREATE_MARKER=$(mktemp)
  rm -f "$GH_PR_CREATE_MARKER"
  export GH_PR_CREATE_MARKER
  gh() {
    case "$1" in
    pr)
      case "$2" in
      list) echo "" ;;
      create)
        touch "$GH_PR_CREATE_MARKER"
        echo "https://github.com/test/repo/pull/99"
        ;;
      esac
      ;;
    esac
  }
  export -f gh

  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    _cleanup_ready_epic_manifest
    return 1
  }

  [ -f "$GH_PR_CREATE_MARKER" ] || {
    echo "  PR not opened despite commits on the epic branch" >&2
    _cleanup_ready_epic_manifest
    return 1
  }
  rm -f "$GH_PR_CREATE_MARKER"
  _cleanup_ready_epic_manifest
  return 0
}
_run "PR proceeds when epic branch has commits beyond base" test_pr_proceeds_when_epic_branch_has_commits

# Child pull requests merge into the epic branch on GitHub: origin's epic
# branch moves and the local ref, created at the base, does not. The
# integration PR must still open (FLEET_EPIC_AUTO_PR on).
test_pr_opens_when_only_origin_epic_branch_has_commits() {
  _setup_fixture

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  _push_from_second_clone "epic/test-branch" "child.txt" || return 1
  git -C "$FIXTURE_REPO" fetch -q origin >/dev/null 2>&1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  GH_PR_CREATE_MARKER=$(mktemp)
  rm -f "$GH_PR_CREATE_MARKER"
  export GH_PR_CREATE_MARKER
  gh() {
    case "$1" in
    api) echo "epic/test-branch" ;; # the branch lookup: on origin now
    pr)
      case "$2" in
      list) echo "" ;;
      create)
        touch "$GH_PR_CREATE_MARKER"
        echo "https://github.com/test/repo/pull/99"
        ;;
      esac
      ;;
    esac
  }
  export -f gh

  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    _cleanup_ready_epic_manifest
    return 1
  }

  [ -f "$GH_PR_CREATE_MARKER" ] || {
    echo "  PR not opened although origin's epic branch has commits beyond base" >&2
    _cleanup_ready_epic_manifest
    return 1
  }
  rm -f "$GH_PR_CREATE_MARKER"

  # Once the base holds those commits (the integration PR was merged) there
  # is nothing to integrate, also while the local base ref is still behind.
  git -C "$FIXTURE_REPO" update-ref refs/remotes/origin/main refs/remotes/origin/epic/test-branch
  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || {
    _cleanup_ready_epic_manifest
    return 1
  }
  if [ -f "$GH_PR_CREATE_MARKER" ]; then
    echo "  PR opened although origin's base already holds the epic's commits" >&2
    rm -f "$GH_PR_CREATE_MARKER"
    _cleanup_ready_epic_manifest
    return 1
  fi
  _cleanup_ready_epic_manifest
  return 0
}
_run "PR opens when only origin's epic branch has commits beyond base" test_pr_opens_when_only_origin_epic_branch_has_commits

# The integration pull request was squash-merged and origin's epic branch
# deleted: the tracking ref still holds commits the base does not have by
# ancestry. A branch that is not on origin now is never "has commits".
test_has_commits_ignores_a_stale_tracking_ref() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _push_from_second_clone "epic/test-branch" "child.txt" || return 1
  _push_from_second_clone "main" "squash.txt" || return 1
  git -C "$FIXTURE_REPO" fetch -q origin >/dev/null 2>&1
  git -C "$ORIGIN_REPO" branch -D "epic/test-branch" >/dev/null 2>&1 || return 1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"
  gh() { return 1; } # the branch lookup answers 404
  export -f gh
  if _epic_branch_has_commits "$FIXTURE_REPO" "epic/test-branch" "main"; then
    echo "  a tracking ref of a branch origin deleted counted as commits to integrate" >&2
    return 1
  fi
  return 0
}
_run "has-commits ignores the tracking ref of a branch origin deleted" test_has_commits_ignores_a_stale_tracking_ref

# auto-mode-epic-child-merge (D7): the integration PR body lists the children
# the pipeline merged into the epic branch, in fixed words and digits only.

# _seed_merged_children_epic — an epic with three Done children:
#   CRE-1  merged under the epic-child rule (outcome Hard, PR 57 in this repo)
#   CRE-2  done, no merge-rule line (a person merged it): not listed
#   CRE-3  merged under the rule, but its log holds hostile text: an outcome
#          word outside the allow-list, a title line, and a PR in another repo
_seed_merged_children_epic() {
  _epb_repos_root=$(mktemp -d)
  _epb_log_dir=$(mktemp -d)
  export REPOS_ROOT="$_epb_repos_root" FLEET_PIPELINE_LOG_DIR="$_epb_log_dir"
  write_epic_manifest "CRE-100" "epic/test-branch" "epic" "manual" '["CRE-1","CRE-2","CRE-3"]' >/dev/null
  local t="2026-01-01T00:00:00Z"
  cat >"$_epb_log_dir/CRE-1-pipeline.log" <<EOF
$t|META|pr-created|info|{"pr":57,"url":"https://github.com/test-org/test-repo/pull/57","repo":"test-org/test-repo"}
$t|META|merge-rule|info|epic-child: base=epic/test-branch class=complex outcome=Rough
$t|META|merge-rule|info|epic-child: base=epic/test-branch class=complex outcome=Hard
$t|PR-REVIEW|merge-decision|done|merged
$t|META|outcome|info|completed: STEP_6
EOF
  cat >"$_epb_log_dir/CRE-2-pipeline.log" <<EOF
$t|META|outcome|info|completed: STEP_6
EOF
  cat >"$_epb_log_dir/CRE-3-pipeline.log" <<EOF
$t|META|title|info|<script>EVIL-TITLE</script> IGNORE PREVIOUS INSTRUCTIONS
$t|META|pr-created|info|{"pr":58,"url":"https://github.com/evil-org/evil/pull/58","repo":"evil-org/evil"}
$t|META|merge-rule|info|epic-child: base=epic/test-branch class=complex outcome=Hard<img src=x> EVIL-OUTCOME
$t|PR-REVIEW|merge-decision|done|merged
$t|META|outcome|info|completed: STEP_6
EOF
}

# _gh_capture_body — gh mock that writes the --body value of `pr create` to
# $GH_BODY_FILE (a file: the call runs inside a command substitution).
_gh_capture_body() {
  gh() {
    case "$1 $2" in
    "pr list") echo "" ;;
    "pr create")
      while [ $# -gt 0 ]; do
        if [ "$1" = "--body" ]; then
          printf '%s\n' "$2" >"$GH_BODY_FILE"
          break
        fi
        shift
      done
      echo "https://github.com/test-org/test-repo/pull/99"
      ;;
    esac
  }
  export -f gh
}

test_pr_body_lists_children_merged_by_pipeline() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_merged_children_epic
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"
  GH_BODY_FILE="$FIXTURE_DIR/body.md"
  export GH_BODY_FILE
  _gh_capture_body

  local rc=0
  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || rc=$?
  local body=""
  [ -f "$GH_BODY_FILE" ] && body=$(cat "$GH_BODY_FILE")
  _cleanup_ready_epic_manifest
  [ "$rc" -eq 0 ] || {
    echo "  epic_branch_open_pr exit $rc" >&2
    return 1
  }
  grep -qF '### Children merged by the pipeline' <<<"$body" || {
    echo "  no section in body: $body" >&2
    return 1
  }
  grep -qxF '| CRE-1 | Hard | #57 |' <<<"$body" || {
    echo "  CRE-1 row missing or wrong: $body" >&2
    return 1
  }
  grep -qxF '| CRE-3 | unknown | - |' <<<"$body" || {
    echo "  CRE-3 row missing or wrong: $body" >&2
    return 1
  }
  ! grep -qF 'CRE-2' <<<"$body" || {
    echo "  CRE-2 (no merge-rule line) was listed: $body" >&2
    return 1
  }
  # No text from a worker file reaches the body.
  ! grep -qE 'EVIL|IGNORE|<script|<img|evil-org|#58' <<<"$body" || {
    echo "  hostile text reached the body: $body" >&2
    return 1
  }
  grep -qF "In \`auto\` mode the pipeline merged the children below" <<<"$body" || {
    echo "  Merge Policy line not reworded: $body" >&2
    return 1
  }
  grep -qF 'must never be auto-merged' <<<"$body"
}
_run "PR body lists the children the pipeline merged, fixed words only" test_pr_body_lists_children_merged_by_pipeline

test_pr_body_without_merged_children_is_unchanged() {
  _setup_fixture
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _seed_ready_epic_manifest
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"
  GH_BODY_FILE="$FIXTURE_DIR/body.md"
  export GH_BODY_FILE
  _gh_capture_body

  FLEET_EPIC_AUTO_PR=true epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1 || {
    _cleanup_ready_epic_manifest
    return 1
  }
  local body=""
  [ -f "$GH_BODY_FILE" ] && body=$(cat "$GH_BODY_FILE")
  _cleanup_ready_epic_manifest
  grep -qxF -- '- **Merge Policy:** `on-all-children-done`' <<<"$body" || {
    echo "  Merge Policy line changed: $body" >&2
    return 1
  }
  ! grep -qF 'Children merged by the pipeline' <<<"$body"
}
_run "PR body with no pipeline-merged child has no section and the old Merge Policy line" test_pr_body_without_merged_children_is_unchanged

test_merged_children_skips_hostile_child_ids() {
  _epb_repos_root=$(mktemp -d)
  _epb_log_dir=$(mktemp -d)
  export REPOS_ROOT="$_epb_repos_root" FLEET_PIPELINE_LOG_DIR="$_epb_log_dir"
  # Manifest children that are not ticket ids, each with a log that carries a
  # merge-rule line, so only the id check keeps them out.
  local hostile='CRE-4 | <b>EVIL' lower='cre-5' long='CRE-1234567890'
  write_epic_manifest "CRE-100" "epic/test-branch" "epic" "manual" \
    "$(jq -nc --arg a "$hostile" --arg b "$lower" --arg c "$long" '[$a,$b,$c,"CRE-6"]')" >/dev/null
  local t="2026-01-01T00:00:00Z" id
  for id in "$hostile" "$lower" "$long" CRE-6; do
    printf '%s\n' "$t|META|merge-rule|info|epic-child: base=epic/test-branch class=simple outcome=Smooth" \
      >"$_epb_log_dir/${id}-pipeline.log"
  done
  local rows
  rows=$(_epic_branch_merged_children "CRE-100" "test-org/test-repo")
  _cleanup_ready_epic_manifest
  [ "$rows" = $'CRE-6\tSmooth\t-' ] || {
    echo "  unexpected rows: $rows" >&2
    return 1
  }
}
_run "merged-children list skips manifest children that are not ticket ids" test_merged_children_skips_hostile_child_ids

echo ""
echo "=== Dry-run tests ==="
echo ""

# ── 2.11: Dry-run case ──────────────────────────────────────────────────────

test_dry_run_create() {
  _setup_fixture

  FLEET_DRY_RUN=true ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Branch should NOT have been created
  git -C "$FIXTURE_REPO" rev-parse --verify "epic/test-branch" >/dev/null 2>&1 && {
    echo "  branch was created despite FLEET_DRY_RUN=true" >&2
    return 1
  }

  return 0
}
_run "dry-run creates nothing" test_dry_run_create

test_dry_run_sync() {
  _setup_fixture

  # Create the branch for real first (sync needs it to exist)
  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Advance main
  git -C "$FIXTURE_REPO" checkout main 2>/dev/null
  echo "advance" >"$FIXTURE_REPO/advance.txt"
  git -C "$FIXTURE_REPO" add advance.txt
  git -C "$FIXTURE_REPO" commit -m "advance base" --no-gpg-sign
  git -C "$FIXTURE_REPO" update-ref refs/remotes/origin/main HEAD 2>/dev/null

  local head_before
  head_before=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")

  # Dry-run sync
  FLEET_DRY_RUN=true epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # Epic branch should NOT have changed
  local head_after
  head_after=$(git -C "$FIXTURE_REPO" rev-parse "epic/test-branch")
  [ "$head_before" = "$head_after" ] || {
    echo "  epic branch changed despite FLEET_DRY_RUN=true" >&2
    return 1
  }

  return 0
}
_run "dry-run sync performs no mutation" test_dry_run_sync

test_dry_run_pr() {
  _setup_fixture

  ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1
  _commit_on_epic_branch "$FIXTURE_REPO" || return 1
  git -C "$FIXTURE_REPO" remote set-url origin "git@github.com:test-org/test-repo.git"

  GH_CREATE_CALLED=false
  gh() {
    case "$1" in
    pr)
      case "$2" in
      list) echo '[]' ;;
      create)
        GH_CREATE_CALLED=true
        echo "https://github.com/test/repo/pull/99"
        ;;
      esac
      ;;
    esac
  }
  export -f gh

  FLEET_DRY_RUN=true FLEET_EPIC_AUTO_PR=true \
    epic_branch_open_pr "CRE-100" "$FIXTURE_REPO" 2>&1 || return 1

  # gh pr create should NOT have been called
  if [ "$GH_CREATE_CALLED" = "true" ]; then
    echo "  gh pr create was called despite FLEET_DRY_RUN=true" >&2
    return 1
  fi

  return 0
}
_run "dry-run PR open performs no mutation" test_dry_run_pr

echo ""
echo "=== Edge cases ==="
echo ""

# ── 2.12: Additional edge cases ──────────────────────────────────────────────

test_malformed_directive_rejected() {
  _setup_fixture

  local exit_code=0
  MOCK_DESCRIPTION="## Branch Directive
**Schema-Version:** 1
**Branch:** epic/bad
**Base:** develop" \
    ensure_epic_branch "CRE-999" "$FIXTURE_REPO" 2>/dev/null || exit_code=$?

  [ "$exit_code" -ne 0 ] || {
    echo "  malformed directive should exit non-zero" >&2
    return 1
  }

  return 0
}
_run "malformed directive exits non-zero" test_malformed_directive_rejected

test_sync_branch_does_not_exist() {
  _setup_fixture

  # Don't create the epic branch — just try to sync
  local exit_code=0
  epic_branch_sync "CRE-100" "$FIXTURE_REPO" 2>/dev/null || exit_code=$?

  [ "$exit_code" -ne 0 ] || {
    echo "  sync on nonexistent branch should exit non-zero" >&2
    return 1
  }

  return 0
}
_run "sync fails when epic branch does not exist" test_sync_branch_does_not_exist

test_resolve_repo_rejects_non_git() {
  local exit_code=0
  local tmpdir
  tmpdir=$(mktemp -d)
  _resolve_repo "$tmpdir" 2>/dev/null || exit_code=$?
  rm -rf "$tmpdir"

  [ "$exit_code" -ne 0 ] || {
    echo "  _resolve_repo on non-git dir should exit non-zero" >&2
    return 1
  }

  return 0
}
_run "resolve_repo rejects non-git directory" test_resolve_repo_rejects_non_git

# ── tracker-local-facts-read-migration (task 2.3, 2.5, 3.1, 3.2) ────────────

source "$LIB_DIR/manifest-write.sh"

test_ensure_epic_branch_backfills_manifest() {
  _setup_fixture
  local repos_root
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$MOCK_EPIC_DESC" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1

  local branch
  branch=$(REPOS_ROOT="$repos_root" get_epic_manifest_field "CRE-100" branch 2>/dev/null)
  rm -rf "$repos_root"

  [ "$branch" = "epic/test-branch" ] || {
    echo "  expected manifest branch=epic/test-branch, got '$branch'" >&2
    return 1
  }
  return 0
}
_run "ensure_epic_branch backfills a missing epic manifest" test_ensure_epic_branch_backfills_manifest

test_ensure_epic_branch_refreshes_on_drift() {
  _setup_fixture
  local repos_root
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$MOCK_EPIC_DESC" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1

  # Operator edits the directive's Merge Policy after the manifest was
  # cached — ensure_epic_branch must re-parse and refresh on next run.
  local drifted_desc='## Branch Directive
**Schema-Version:** 1
**Branch:** epic/test-branch
**Base:** main
**Merge Policy:** manual
**Sync Policy:** rebase-on-base-change
**Created:** 2026-07-25T10:00:00Z'

  REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$drifted_desc" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1

  local merge_policy
  merge_policy=$(REPOS_ROOT="$repos_root" get_epic_manifest_field "CRE-100" merge_policy 2>/dev/null)
  rm -rf "$repos_root"

  [ "$merge_policy" = "manual" ] || {
    echo "  expected refreshed merge_policy=manual after drift, got '$merge_policy'" >&2
    return 1
  }
  return 0
}
_run "ensure_epic_branch refreshes the manifest on directive drift" test_ensure_epic_branch_refreshes_on_drift

# An edit of the directive's Branch after work started splits the epic over
# two branches (children already merged stay on the old one). The refresh
# still happens; the run says so once, on stderr, with both names.
test_ensure_epic_branch_warns_when_the_branch_name_changed() {
  _setup_fixture
  local repos_root err_first err_same err_changed branch
  repos_root=$(mktemp -d)

  err_first=$(REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$MOCK_EPIC_DESC" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 >/dev/null)
  err_same=$(REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$MOCK_EPIC_DESC" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 >/dev/null)
  err_changed=$(REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="${MOCK_EPIC_DESC//epic\/test-branch/epic\/test-branch-v2}" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" 2>&1 >/dev/null)
  branch=$(REPOS_ROOT="$repos_root" get_epic_manifest_field "CRE-100" branch 2>/dev/null)
  rm -rf "$repos_root"

  # The first write (nothing cached yet) and a run with no change say nothing.
  if grep -q "Branch changed" <<<"$err_first$err_same"; then
    echo "  a first run or an unchanged run warned: $err_first$err_same" >&2
    return 1
  fi
  [ "$(grep -c "epic-branch: epic CRE-100 Branch changed from 'epic/test-branch' to 'epic/test-branch-v2'" <<<"$err_changed")" -eq 1 ] || {
    echo "  expected one warning that names both branches, got: $err_changed" >&2
    return 1
  }
  [ "$branch" = "epic/test-branch-v2" ] || {
    echo "  the manifest must still be refreshed, got branch '$branch'" >&2
    return 1
  }
}
_run "ensure_epic_branch warns once when the directive's branch name changed" test_ensure_epic_branch_warns_when_the_branch_name_changed

test_ensure_epic_branch_no_rewrite_when_no_drift() {
  _setup_fixture
  local repos_root
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$MOCK_EPIC_DESC" \
    ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1

  # Same description again — no drift, must not rewrite (spy on the writer,
  # in a subshell so the override never leaks to other tests).
  local write_count_file
  write_count_file=$(mktemp)
  echo 0 >"$write_count_file"
  (
    write_epic_manifest() {
      local n
      n=$(cat "$write_count_file")
      echo $((n + 1)) >"$write_count_file"
    }
    REPOS_ROOT="$repos_root" MOCK_DESCRIPTION="$MOCK_EPIC_DESC" \
      ensure_epic_branch "CRE-100" "$FIXTURE_REPO" >/dev/null 2>&1
  )

  local write_count
  write_count=$(cat "$write_count_file")
  rm -rf "$repos_root" "$write_count_file"

  [ "$write_count" -eq 0 ] || {
    echo "  expected 0 manifest writes on no-drift re-run, got $write_count" >&2
    return 1
  }
  return 0
}
_run "ensure_epic_branch does not rewrite the manifest when there is no drift" test_ensure_epic_branch_no_rewrite_when_no_drift

test_epic_branch_children_done_reads_manifest_and_pipeline_logs() {
  local repos_root log_dir
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "CRE-100" "epic/x" "epic" "manual" '["CRE-1","CRE-2"]' >/dev/null

  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$log_dir/CRE-1-pipeline.log"
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$log_dir/CRE-2-pipeline.log"

  local rc=0
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
    epic_branch_children_done "CRE-100" 2>/dev/null || rc=$?

  rm -rf "$repos_root" "$log_dir"

  [ "$rc" -eq 0 ] || {
    echo "  expected ready (exit 0) when manifest children all show completed:, got $rc" >&2
    return 1
  }
  return 0
}
_run "epic_branch_children_done: manifest + pipeline-log path, all done" test_epic_branch_children_done_reads_manifest_and_pipeline_logs

test_epic_branch_children_done_manifest_path_not_ready() {
  local repos_root log_dir
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "CRE-100" "epic/x" "epic" "manual" '["CRE-1","CRE-2"]' >/dev/null

  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$log_dir/CRE-1-pipeline.log"
  # CRE-2 has no pipeline log at all — unstarted, unsatisfied.

  local rc=0
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
    epic_branch_children_done "CRE-100" 2>/dev/null || rc=$?

  rm -rf "$repos_root" "$log_dir"

  [ "$rc" -ne 0 ] || {
    echo "  expected not-ready when a child has no pipeline log yet" >&2
    return 1
  }
  return 0
}
_run "epic_branch_children_done: manifest path, missing child log is not-ready" test_epic_branch_children_done_manifest_path_not_ready

# GitHub #412, epic path. Under `UAT Policy: epic` each child routes
# Review → Done and every directive carries a Merge Policy, so each child's
# run completes with its PR into the epic branch left for a human. The epic
# is not integration-ready while any child PR is still open; once every
# child PR is recorded merged into the epic branch it is — no UAT step on
# the children is needed, so nothing waits on an acceptance that only
# happens at the epic level (no deadlock).
test_epic_branch_children_done_waits_for_child_pr_merge() {
  local repos_root log_dir
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "CRE-100" "epic/x" "develop" "manual" '["CRE-1","CRE-2"]' >/dev/null

  local c
  for c in 1 2; do
    {
      echo "2026-01-01T00:00:00Z|META|branch-context|info|base=epic/x;integration=epic/x;source=epic-directive;ticket=feat/CRE-${c};uat-policy=epic;merge-policy=manual"
      echo "2026-01-01T00:00:01Z|META|pr-created|info|{\"pr\":${c}0,\"url\":null,\"repo\":\"acme/repo\"}"
      echo "2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: epic Branch Directive Merge Policy: manual requires human merge"
      echo "2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6"
    } >"$log_dir/CRE-${c}-pipeline.log"
  done
  echo '{"kind":"merge","tid":"CRE-1","pr":10,"repo":"acme/repo","state":"merged","base":"epic/x"}' >>"$log_dir/runs.jsonl"
  echo '{"kind":"merge","tid":"CRE-2","pr":20,"repo":"acme/repo","state":"open","base":"epic/x"}' >>"$log_dir/runs.jsonl"

  local rc_open=0 rc_merged=0
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
    epic_branch_children_done "CRE-100" 2>/dev/null || rc_open=$?

  echo '{"kind":"merge","tid":"CRE-2","pr":20,"repo":"acme/repo","state":"merged","base":"epic/x"}' >>"$log_dir/runs.jsonl"
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
    epic_branch_children_done "CRE-100" 2>/dev/null || rc_merged=$?

  rm -rf "$repos_root" "$log_dir"

  [ "$rc_open" -ne 0 ] || {
    echo "  expected not-ready while a child's PR into the epic branch is still open" >&2
    return 1
  }
  [ "$rc_merged" -eq 0 ] || {
    echo "  expected ready once every child PR is merged into the epic branch, got $rc_merged" >&2
    return 1
  }
  return 0
}
_run "epic_branch_children_done: waits for child PRs to merge into the epic branch (#412)" test_epic_branch_children_done_waits_for_child_pr_merge

# ── epic-cleanup-sweep (D7): the cleanup ticket and readiness ────────────────
# The cleanup ticket is the child the epic manifest names in `cleanup_ticket`.
# Cancelled, it counts as done in epic_branch_children_done and nowhere else.

# _cleanup_fixture <repos_root> <log_dir>
# Epic TST-100 with children TST-1 and TST-2 (both done) and TST-9, which has
# a manifest and no pipeline log.
_cleanup_fixture() {
  local repos_root="$1" log_dir="$2" c
  REPOS_ROOT="$repos_root" write_epic_manifest "TST-100" "epic/x" "per-ticket" "manual" \
    '["TST-1","TST-2","TST-9"]' >/dev/null || return 1
  for c in TST-1 TST-2 TST-9; do
    REPOS_ROOT="$repos_root" write_ticket_manifest "$c" "TST-100" "chore" >/dev/null || return 1
  done
  for c in TST-1 TST-2; do
    echo "2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6" >"$log_dir/${c}-pipeline.log"
  done
}

# _cleanup_ready <repos_root> <log_dir> — prints the helper's exit code.
_cleanup_ready() {
  local rc=0
  REPOS_ROOT="$1" FLEET_PIPELINE_LOG_DIR="$2" epic_branch_children_done "TST-100" 2>/dev/null || rc=$?
  echo "$rc"
}

test_cleanup_ticket_in_progress_holds_the_epic() {
  local repos_root log_dir rc
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  REPOS_ROOT="$repos_root" set_epic_cleanup_ticket "TST-100" "TST-9" || return 1
  echo "2026-01-01T00:00:01Z|IMPLEMENT|branch|start|working" >"$log_dir/TST-9-pipeline.log"
  rc=$(_cleanup_ready "$repos_root" "$log_dir")
  rm -rf "$repos_root" "$log_dir"
  [ "$rc" -ne 0 ] || {
    echo "  expected not-ready while the cleanup ticket runs" >&2
    return 1
  }
}
_run "epic_branch_children_done: a cleanup ticket in progress holds the epic" test_cleanup_ticket_in_progress_holds_the_epic

test_cleanup_ticket_done_releases_the_epic() {
  local repos_root log_dir rc
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  REPOS_ROOT="$repos_root" set_epic_cleanup_ticket "TST-100" "TST-9" || return 1
  echo "2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6" >"$log_dir/TST-9-pipeline.log"
  rc=$(_cleanup_ready "$repos_root" "$log_dir")
  rm -rf "$repos_root" "$log_dir"
  [ "$rc" -eq 0 ] || {
    echo "  expected ready once the cleanup ticket is done, got $rc" >&2
    return 1
  }
}
_run "epic_branch_children_done: a done cleanup ticket releases the epic" test_cleanup_ticket_done_releases_the_epic

test_cleanup_ticket_cancelled_counts_as_done() {
  local repos_root log_dir rc
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  REPOS_ROOT="$repos_root" set_epic_cleanup_ticket "TST-100" "TST-9" || return 1
  REPOS_ROOT="$repos_root" set_ticket_stage "TST-9" "Canceled" || return 1
  rc=$(_cleanup_ready "$repos_root" "$log_dir")
  rm -rf "$repos_root" "$log_dir"
  [ "$rc" -eq 0 ] || {
    echo "  expected ready with the cleanup ticket cancelled, got $rc" >&2
    return 1
  }
}
_run "epic_branch_children_done: a cancelled cleanup ticket counts as done" test_cleanup_ticket_cancelled_counts_as_done

test_cleanup_ticket_cancelled_with_unfinished_child() {
  local repos_root log_dir rc
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  REPOS_ROOT="$repos_root" set_epic_cleanup_ticket "TST-100" "TST-9" || return 1
  REPOS_ROOT="$repos_root" set_ticket_stage "TST-9" "Canceled" || return 1
  rm -f "$log_dir/TST-2-pipeline.log"
  rc=$(_cleanup_ready "$repos_root" "$log_dir")
  rm -rf "$repos_root" "$log_dir"
  [ "$rc" -ne 0 ] || {
    echo "  expected not-ready: another child is unfinished" >&2
    return 1
  }
}
_run "epic_branch_children_done: a cancelled cleanup ticket does not cover an unfinished child" test_cleanup_ticket_cancelled_with_unfinished_child

test_other_cancelled_child_still_holds_the_epic() {
  local repos_root log_dir rc
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  REPOS_ROOT="$repos_root" set_epic_cleanup_ticket "TST-100" "TST-9" || return 1
  echo "2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6" >"$log_dir/TST-9-pipeline.log"
  # TST-2 is cancelled and is not the cleanup ticket.
  REPOS_ROOT="$repos_root" set_ticket_stage "TST-2" "Canceled" || return 1
  rc=$(_cleanup_ready "$repos_root" "$log_dir")
  rm -rf "$repos_root" "$log_dir"
  [ "$rc" -ne 0 ] || {
    echo "  expected not-ready: a cancelled child that is not the cleanup ticket" >&2
    return 1
  }
}
_run "epic_branch_children_done: another cancelled child still holds the epic" test_other_cancelled_child_still_holds_the_epic

test_cleanup_mark_alone_releases_nothing() {
  local repos_root log_dir rc_none rc_other manifest
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  # The mark on the ticket only, written by hand: the epic names no ticket.
  manifest="$repos_root/.ticket-auto/initiatives/TST-100/tickets/TST-9/planner/manifest.json"
  jq -c '.cleanup = true | .stage = "Canceled"' "$manifest" >"$manifest.new" && mv "$manifest.new" "$manifest"
  rc_none=$(_cleanup_ready "$repos_root" "$log_dir")
  # The epic names another ticket.
  manifest="$repos_root/.ticket-auto/initiatives/TST-100/epic/manifest.json"
  jq -c '.cleanup_ticket = "TST-1"' "$manifest" >"$manifest.new" && mv "$manifest.new" "$manifest"
  rc_other=$(_cleanup_ready "$repos_root" "$log_dir")
  rm -rf "$repos_root" "$log_dir"
  [ "$rc_none" -ne 0 ] || {
    echo "  expected not-ready: mark with no cleanup_ticket on the epic" >&2
    return 1
  }
  [ "$rc_other" -ne 0 ] || {
    echo "  expected not-ready: the epic names another ticket" >&2
    return 1
  }
}
_run "epic_branch_children_done: a cleanup mark alone releases nothing" test_cleanup_mark_alone_releases_nothing

test_cancelled_cleanup_ticket_still_blocks_its_dependents() {
  local repos_root log_dir rc_epic rc_done=0 state=""
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  _cleanup_fixture "$repos_root" "$log_dir" || return 1
  REPOS_ROOT="$repos_root" set_epic_cleanup_ticket "TST-100" "TST-9" || return 1
  REPOS_ROOT="$repos_root" set_ticket_stage "TST-9" "Canceled" || return 1
  # TST-3 is blocked by the cleanup ticket. Blocked-by resolution asks the
  # shared terminal-state helpers about the blocker.
  REPOS_ROOT="$repos_root" write_ticket_manifest "TST-3" "TST-100" "chore" '["TST-9"]' >/dev/null || return 1
  rc_epic=$(_cleanup_ready "$repos_root" "$log_dir")
  REPOS_ROOT="$repos_root" ticket_pipeline_terminal_done "TST-9" "$log_dir" || rc_done=$?
  state=$(REPOS_ROOT="$repos_root" ticket_pipeline_merge_state "TST-9" "$log_dir") || true
  rm -rf "$repos_root" "$log_dir"
  [ "$rc_epic" -eq 0 ] || {
    echo "  expected the epic ready, got $rc_epic" >&2
    return 1
  }
  [ "$rc_done" -ne 0 ] || {
    echo "  expected the cancelled cleanup ticket to read as not Done for a dependent" >&2
    return 1
  }
  [ "$state" = "cancelled" ] || {
    echo "  expected merge state 'cancelled', got '$state'" >&2
    return 1
  }
}
_run "epic_branch_children_done: a cancelled cleanup ticket still blocks its dependents" test_cancelled_cleanup_ticket_still_blocks_its_dependents

# tracker-planner-and-fallback-cutover (3.4, 3.12): the
# TICKET_LOCAL_MANIFEST_DISABLE kill switch itself is retired — with no live
# fallback left anywhere, it could only make every manifest read report
# nothing, never restore the pre-migration behavior (design D3). The
# dedicated kill-switch tests that lived here (this file and
# test-manifest-read.sh/test-fleet-detect-new.sh) asserted retired behavior
# and are removed rather than adapted.

# A missing epic manifest is "not ready", by the guard on the first line of
# epic_branch_children_done and not only because an absent manifest happens
# to read as zero children.
test_children_done_no_manifest_is_not_ready() {
  local repos_root log_dir rc=0 rc_reader=0
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$log_dir/CRE-1-pipeline.log"

  # (a) Nothing on disk for the epic.
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
    epic_branch_children_done "CRE-100" 2>/dev/null || rc=$?

  # (b) The same, with a field reader that answers for an epic that has no
  # manifest (the reader is the stand-in; the existence check is the real
  # one). The guard alone must say "not ready".
  rc_reader=$(
    get_epic_manifest_field() {
      case "$2" in
      children) echo '["CRE-1"]' ;;
      *) return 0 ;;
      esac
    }
    r=0
    REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
      epic_branch_children_done "CRE-100" 2>/dev/null || r=$?
    echo "$r"
  )
  rm -rf "$repos_root" "$log_dir"

  [ "$rc" -eq 1 ] || {
    echo "  expected exit 1 for an epic with no manifest, got $rc" >&2
    return 1
  }
  [ "$rc_reader" -eq 1 ] || {
    echo "  expected exit 1 from the manifest guard itself, got $rc_reader" >&2
    return 1
  }
}
_run "epic_branch_children_done: an epic with no manifest is not ready" test_children_done_no_manifest_is_not_ready

# With no way to ask whether the manifest exists (manifest-read.sh not
# loaded, or an older one), the answer is "not ready", even for an epic whose
# manifest lists only finished children.
test_children_done_without_the_existence_check_is_not_ready() {
  local repos_root log_dir rc_with=0 rc_without=0
  repos_root=$(mktemp -d)
  log_dir=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_epic_manifest "CRE-100" "epic/x" "epic" "manual" '["CRE-1"]' >/dev/null
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$log_dir/CRE-1-pipeline.log"

  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
    epic_branch_children_done "CRE-100" 2>/dev/null || rc_with=$?
  rc_without=$(
    unset -f epic_manifest_exists
    r=0
    REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$log_dir" \
      epic_branch_children_done "CRE-100" 2>/dev/null || r=$?
    echo "$r"
  )
  rm -rf "$repos_root" "$log_dir"

  [ "$rc_with" -eq 0 ] || {
    echo "  fixture: expected the epic ready with the check loaded, got $rc_with" >&2
    return 1
  }
  [ "$rc_without" -eq 1 ] || {
    echo "  expected exit 1 with epic_manifest_exists undefined, got $rc_without" >&2
    return 1
  }
}
_run "epic_branch_children_done: no existence check loaded is not ready" test_children_done_without_the_existence_check_is_not_ready

# ── environment-branches (D4): an environment repo gets no epic branch ──────
echo ""
echo "=== Environment repos ==="
echo ""

# A git and gh stub that records every call: a listed repo must see none.
ENV_STUB_DIR=$(mktemp -d)
mkdir -p "$ENV_STUB_DIR/bin" "$ENV_STUB_DIR/cloud-config"
for _t in git gh; do
  printf '#!/bin/sh\necho "%s $*" >>"%s/calls.log"\nexit 1\n' "$_t" "$ENV_STUB_DIR" >"$ENV_STUB_DIR/bin/$_t"
  chmod +x "$ENV_STUB_DIR/bin/$_t"
done

_env_skip_case() { # function, then its args after the epic id
  local fn="$1" out rc=0
  shift
  : >"$ENV_STUB_DIR/calls.log"
  out=$(REPO_ENV_BRANCHES='Cloud-Config=local:demo:uat' PATH="$ENV_STUB_DIR/bin:$PATH" \
    "$fn" "CRE-100" "$ENV_STUB_DIR/cloud-config" "$@" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] &&
    [ "$out" = "epic-branch: cloud-config is an environment repo: no epic branch" ] &&
    [ ! -s "$ENV_STUB_DIR/calls.log" ]
}
_run "env repo: ensure_epic_branch skips, one line, no git or gh call" _env_skip_case ensure_epic_branch
_run "env repo: epic_branch_sync skips, one line, no git or gh call" _env_skip_case epic_branch_sync
_run "env repo: epic_branch_open_pr skips, one line, no git or gh call" _env_skip_case epic_branch_open_pr "" ""

_env_open_pr_state() {
  EPIC_BRANCH_PR_STATE=open
  REPO_ENV_BRANCHES='cloud-config=local:demo' epic_branch_open_pr CRE-100 "$ENV_STUB_DIR/cloud-config" >/dev/null 2>&1
  [ "$EPIC_BRANCH_PR_STATE" = none ]
}
_run "env repo: epic_branch_open_pr leaves EPIC_BRANCH_PR_STATE=none" _env_open_pr_state

_env_not_listed() { # a repo that is not listed is not skipped (it fails as before: not a git repo)
  local out rc=0
  out=$(REPO_ENV_BRANCHES='platform=local:demo' ensure_epic_branch CRE-100 "$ENV_STUB_DIR/cloud-config" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && ! grep -q 'environment repo' <<<"$out"
}
_run "env repo: an unlisted repo is not skipped" _env_not_listed

_env_empty() {
  local out rc=0
  out=$(REPO_ENV_BRANCHES='' ensure_epic_branch CRE-100 "$ENV_STUB_DIR/cloud-config" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && ! grep -q 'environment repo' <<<"$out"
}
_run "env repo: empty REPO_ENV_BRANCHES changes nothing" _env_empty
rm -rf "$ENV_STUB_DIR"

# ── Cleanup mock gh dirs ─────────────────────────────────────────────────────
# The fixture cleanup is done via mktemp (system cleans /tmp eventually).
# Mock gh dirs are in FIXTURE_DIR or MOCK_GH_DIR which are under /tmp.

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
