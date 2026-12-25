#!/usr/bin/env bash
# test-worktree.sh — unit tests for lib/worktree.sh
# Creates a real git repo fixture and tests worktree create/reuse/release/GC.
# Usage: bash test-worktree.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── CI-safe declare guards ─────────────────────────────────────────────────
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() { :; }
fi
if ! declare -f hb_gate >/dev/null 2>&1; then
  hb_gate() { :; }
fi

source "$LIB_DIR/config.sh"
source "$LIB_DIR/worktree.sh"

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

# Each test gets a fresh git repo with a base branch and one commit.
# Returns: FIXTURE_REPO path, FIXTURE_DIR temporary directory.
# Cleanup via trap on FIXTURE_DIR.
_setup_fixture() {
  FIXTURE_DIR=$(mktemp -d)
  export REPOS_ROOT="$FIXTURE_DIR/repos"

  # Create a fake repo under REPOS_ROOT
  FIXTURE_REPO="$REPOS_ROOT/my-service"
  mkdir -p "$FIXTURE_REPO"
  git -C "$FIXTURE_REPO" init -b main 2>/dev/null || git -C "$FIXTURE_REPO" init
  git -C "$FIXTURE_REPO" config user.email "test@test.com"
  git -C "$FIXTURE_REPO" config user.name "Test"
  echo "hello" >"$FIXTURE_REPO/README.md"
  git -C "$FIXTURE_REPO" add -A
  git -C "$FIXTURE_REPO" commit -m "initial" --no-gpg-sign
}

echo "=== Core tests ==="
echo ""

# ── 2.2: Create case ────────────────────────────────────────────────────────

test_create_worktree() {
  _setup_fixture
  local wt_path
  wt_path=$(ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>&1) || return 1

  # Worktree exists at expected path
  [ -d "$wt_path" ] || {
    echo "  worktree not at $wt_path" >&2
    return 1
  }
  # Has the README
  [ -f "$wt_path/README.md" ] || {
    echo "  README missing in worktree" >&2
    return 1
  }
  # On the expected branch
  local actual_branch
  actual_branch=$(git -C "$wt_path" rev-parse --abbrev-ref HEAD)
  [ "$actual_branch" = "feat/CRE-123-fix" ] || {
    echo "  expected branch feat/CRE-123-fix, got $actual_branch" >&2
    return 1
  }
  return 0
}
_run "create worktree at expected path on expected branch" test_create_worktree

# ── 2.3: Idempotent re-create ───────────────────────────────────────────────

test_idempotent_reuse() {
  _setup_fixture
  local wt_path1 wt_path2
  wt_path1=$(ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>&1) || return 1

  # Write a file in the worktree
  echo "modified" >"$wt_path1/newfile.txt"

  # Second call — should return same path, exit 0
  wt_path2=$(ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>&1) || {
    echo "  second ensure_worktree failed" >&2
    return 1
  }

  [ "$wt_path1" = "$wt_path2" ] || {
    echo "  paths differ: $wt_path1 vs $wt_path2" >&2
    return 1
  }
  # Modified file still exists (no re-checkout wiped it)
  [ -f "$wt_path2/newfile.txt" ] || {
    echo "  modified file was wiped by re-checkout" >&2
    return 1
  }
  return 0
}
_run "idempotent reuse preserves working files" test_idempotent_reuse

# ── 2.4: Wrong-branch guard ─────────────────────────────────────────────────

test_wrong_branch_guard() {
  _setup_fixture
  ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>/dev/null || return 1

  # Now ask for same ticket but different branch — should fail
  local actual=0
  ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-other" "main" 2>/dev/null || actual=$?

  [ "$actual" -ne 0 ] || {
    echo "  should have exited non-zero on wrong branch" >&2
    return 1
  }
  return 0
}
_run "wrong branch guard exits non-zero" test_wrong_branch_guard

# ── 2.5: worktree_path purity ───────────────────────────────────────────────

test_worktree_path_purity() {
  _setup_fixture
  local before_count
  before_count=$(git -C "$FIXTURE_REPO" worktree list 2>/dev/null | wc -l)

  # Call worktree_path — should create nothing
  local path
  path=$(worktree_path "CRE-999" "my-service") 2>&1

  # No worktree was created
  [ ! -d "$path" ] || {
    echo "  worktree_path created a directory!" >&2
    return 1
  }

  local after_count
  after_count=$(git -C "$FIXTURE_REPO" worktree list 2>/dev/null | wc -l)
  [ "$before_count" = "$after_count" ] || {
    echo "  worktree count changed" >&2
    return 1
  }
  return 0
}
_run "worktree_path creates nothing" test_worktree_path_purity

echo ""
echo "=== Release tests ==="
echo ""

# ── 2.6: Release removes worktree ───────────────────────────────────────────

test_release_removes_worktree() {
  _setup_fixture
  ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>/dev/null || return 1

  local wt_path
  wt_path=$(worktree_path "CRE-123" "my-service")

  # Release it
  release_worktree "CRE-123" 2>/dev/null || return 1

  # Worktree dir should be gone
  [ ! -d "$wt_path" ] || {
    echo "  worktree dir still exists after release" >&2
    return 1
  }
  # Ticket dir should be gone too
  local ticket_dir
  ticket_dir=$(dirname "$wt_path")
  [ ! -d "$ticket_dir" ] || {
    echo "  ticket dir still exists" >&2
    return 1
  }
  return 0
}
_run "release removes worktree" test_release_removes_worktree

# ── 2.7: Repeat-release idempotent ──────────────────────────────────────────

test_repeat_release_idempotent() {
  _setup_fixture
  ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>/dev/null || return 1
  release_worktree "CRE-123" 2>/dev/null || return 1

  # Second release should exit 0
  local actual=0
  release_worktree "CRE-123" 2>/dev/null || actual=$?

  [ "$actual" -eq 0 ] || {
    echo "  second release_worktree exited $actual" >&2
    return 1
  }
  return 0
}
_run "repeat release exits 0" test_repeat_release_idempotent

echo ""
echo "=== GC tests ==="
echo ""

# ── 2.8: GC removes terminal ticket worktrees ───────────────────────────────

test_gc_removes_terminal() {
  _setup_fixture
  ensure_worktree "CRE-T1" "$FIXTURE_REPO" "feat/CRE-T1-fix" "main" 2>/dev/null || return 1
  ensure_worktree "CRE-T2" "$FIXTURE_REPO" "feat/CRE-T2-feat" "main" 2>/dev/null || return 1

  # T1 is terminal, T2 is not
  export WORKTREE_GC_TICKETS="CRE-T1"
  worktree_gc 2>/dev/null

  local wt_t1
  wt_t1=$(worktree_path "CRE-T1" "my-service")
  local wt_t2
  wt_t2=$(worktree_path "CRE-T2" "my-service")

  [ ! -d "$wt_t1" ] || {
    echo "  terminal ticket T1 worktree still exists" >&2
    return 1
  }
  [ -d "$wt_t2" ] || {
    echo "  non-terminal ticket T2 worktree was incorrectly removed" >&2
    return 1
  }
  return 0
}
_run "GC removes terminal ticket worktrees only" test_gc_removes_terminal

echo ""
echo "=== Edge cases ==="
echo ""

# ── 2.9: Pre-existing branch works ──────────────────────────────────────────

test_preexisting_branch() {
  _setup_fixture
  # Create the branch in the main repo first
  git -C "$FIXTURE_REPO" checkout -b "feat/existing" 2>/dev/null
  git -C "$FIXTURE_REPO" checkout main 2>/dev/null

  local wt_path
  wt_path=$(ensure_worktree "CRE-456" "$FIXTURE_REPO" "feat/existing" "main" 2>&1) || return 1

  [ -d "$wt_path" ] || {
    echo "  worktree not created for pre-existing branch" >&2
    return 1
  }
  local actual_branch
  actual_branch=$(git -C "$wt_path" rev-parse --abbrev-ref HEAD)
  [ "$actual_branch" = "feat/existing" ] || {
    echo "  on wrong branch: $actual_branch" >&2
    return 1
  }
  return 0
}
_run "pre-existing branch worktree succeeds" test_preexisting_branch

# A failed `git worktree add` is a failure: no path, no folder, git's reason.
test_failed_add_is_a_failure() {
  _setup_fixture
  # The ticket branch is checked out in the shared clone: git refuses to
  # check it out a second time.
  git -C "$FIXTURE_REPO" checkout -q -b "feat/in-use"
  : >"$FIXTURE_REPO/.env"
  echo ".env" >"$FIXTURE_REPO/.gitignore"

  local out rc=0 err_file="$FIXTURE_DIR/err"
  out=$(ensure_worktree "CRE-700" "$FIXTURE_REPO" "feat/in-use" "main" 2>"$err_file") || rc=$?
  [ "$rc" -ne 0 ] || {
    echo "  exit 0 although no worktree was made (stdout: $out)" >&2
    return 1
  }
  [ -z "$out" ] || {
    echo "  a path was printed: $out" >&2
    return 1
  }
  [ ! -e "$REPOS_ROOT/.ticket-auto/worktrees/CRE-700/my-service" ] || {
    echo "  a folder was left behind" >&2
    return 1
  }
  command grep -q "feat/in-use" "$err_file" || {
    echo "  no reason on stderr: $(cat "$err_file")" >&2
    return 1
  }

  # A base that does not exist, for a branch that does not exist yet.
  rc=0
  out=$(ensure_worktree "CRE-701" "$FIXTURE_REPO" "feat/new" "no-such-base" 2>/dev/null) || rc=$?
  [ "$rc" -ne 0 ] && [ -z "$out" ] || {
    echo "  missing base: rc=$rc stdout=$out" >&2
    return 1
  }
  [ ! -e "$REPOS_ROOT/.ticket-auto/worktrees/CRE-701/my-service" ] || {
    echo "  missing base: a folder was left behind" >&2
    return 1
  }
  return 0
}
_run "a failed worktree add exits non-zero with no path and no folder" test_failed_add_is_a_failure

# Release non-existent ticket
test_release_nonexistent() {
  _setup_fixture
  local actual=0
  release_worktree "DOES_NOT_EXIST" 2>/dev/null || actual=$?
  [ "$actual" -eq 0 ] || {
    echo "  release of non-existent ticket should exit 0" >&2
    return 1
  }
  return 0
}
_run "release non-existent ticket exits 0" test_release_nonexistent

# #577: a worktree dir deleted without `git worktree remove` stays registered
# (and keeps its branch "in use"), so a plain `worktree add` fails.
test_recreate_after_rm_rf() {
  _setup_fixture
  local wt_path
  wt_path=$(ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>/dev/null) || return 1
  rm -rf "$wt_path"
  wt_path=$(ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>/dev/null) || return 1
  [ -e "$wt_path/.git" ] || {
    echo "  worktree not re-created after rm -rf (stale registration not pruned)" >&2
    return 1
  }
  [ "$(git -C "$wt_path" rev-parse --abbrev-ref HEAD)" = "feat/CRE-123-fix" ]
}
_run "#577: re-create succeeds after the worktree dir was rm -rf'd" test_recreate_after_rm_rf

# #577: release prunes the worktree's own repo, not the caller's cwd repo.
test_release_prunes_repo_from_any_cwd() {
  _setup_fixture
  local wt_path
  wt_path=$(ensure_worktree "CRE-123" "$FIXTURE_REPO" "feat/CRE-123-fix" "main" 2>/dev/null) || return 1
  # Lose the .git link so `worktree remove` cannot run for it.
  rm -f "$wt_path/.git"
  (cd / && release_worktree "CRE-123" >/dev/null 2>&1)
  local n
  n=$(git -C "$FIXTURE_REPO" worktree list --porcelain | grep -c '^worktree ')
  [ "$n" -eq 1 ] || {
    echo "  $n worktrees still registered after release (expected 1)" >&2
    return 1
  }
}
_run "#577: release prunes the worktree's own repo from any cwd" test_release_prunes_repo_from_any_cwd

# Gitignored env file (e.g. worker/.env) is mirrored into a fresh worktree
test_mirrors_gitignored_env_file() {
  _setup_fixture
  mkdir -p "$FIXTURE_REPO/worker"
  echo "SECRET=1" >"$FIXTURE_REPO/worker/.env"
  echo "worker/.env" >"$FIXTURE_REPO/.gitignore"
  git -C "$FIXTURE_REPO" add .gitignore
  git -C "$FIXTURE_REPO" commit -m "gitignore worker/.env" --no-gpg-sign >/dev/null 2>&1

  local wt_path
  wt_path=$(ensure_worktree "CRE-789" "$FIXTURE_REPO" "feat/CRE-789-fix" "main" 2>&1) || return 1

  [ -f "$wt_path/worker/.env" ] || {
    echo "  worker/.env was not mirrored into the worktree" >&2
    return 1
  }
  local content
  content=$(cat "$wt_path/worker/.env")
  [ "$content" = "SECRET=1" ] || {
    echo "  mirrored file content mismatch: got '$content'" >&2
    return 1
  }
  return 0
}
_run "gitignored env file is mirrored into fresh worktree" test_mirrors_gitignored_env_file

# #907: mirroring a gitignored .env is the designed path, so it is logged as
# a decision, never a fallback (retro-check reads fallback events as drift).
test_env_mirror_logged_as_decision() {
  _setup_fixture
  echo "SECRET=1" >"$FIXTURE_REPO/.env"
  echo ".env" >"$FIXTURE_REPO/.gitignore"
  git -C "$FIXTURE_REPO" add .gitignore
  git -C "$FIXTURE_REPO" commit -m "gitignore .env" --no-gpg-sign >/dev/null 2>&1
  local hb="$FIXTURE_DIR/hb.log"
  (
    # shellcheck source=/dev/null
    source "$LIB_DIR/heartbeat.sh"
    export HB_LOG_FILE="$hb"
    ensure_worktree "CRE-790" "$FIXTURE_REPO" "feat/CRE-790-fix" "main" >/dev/null 2>&1
  ) || return 1
  grep -q '|decision|worktree-env|info|' "$hb" || {
    echo "  no decision line for the mirrored env file" >&2
    return 1
  }
  if grep -q '|fallback|' "$hb"; then
    echo "  mirrored env file still logged as a fallback" >&2
    return 1
  fi
  return 0
}
_run "#907 env mirror is a decision, not a fallback" test_env_mirror_logged_as_decision

# Relative *_DIR/*_PATH/*_ROOT values are pinned to the primary checkout
test_pins_relative_env_paths() {
  _setup_fixture
  mkdir -p "$FIXTURE_REPO/worker"
  cat >"$FIXTURE_REPO/.env.local" <<'ENVEOF'
LOCAL_STORAGE_DIR=./data/uploads
export CACHE_PATH="./cache"
APP_ROOT=/abs/root
API_URL=./not-a-dir-key
OTHER_DIR=../up
ENVEOF
  printf '.env.local\n' >"$FIXTURE_REPO/.gitignore"
  git -C "$FIXTURE_REPO" add .gitignore
  git -C "$FIXTURE_REPO" commit -m "gitignore env" --no-gpg-sign >/dev/null 2>&1

  local wt_path
  wt_path=$(ensure_worktree "CRE-791" "$FIXTURE_REPO" "feat/CRE-791-fix" "main" 2>&1) || return 1

  local f="$wt_path/.env.local" root
  root="$(cd "$FIXTURE_REPO" && pwd)"
  grep -qxF "LOCAL_STORAGE_DIR=$root/data/uploads" "$f" || {
    echo "  LOCAL_STORAGE_DIR not pinned: $(cat "$f")" >&2
    return 1
  }
  grep -qxF "export CACHE_PATH=\"$root/cache\"" "$f" || {
    echo "  CACHE_PATH not pinned: $(cat "$f")" >&2
    return 1
  }
  grep -qxF "APP_ROOT=/abs/root" "$f" || {
    echo "  absolute path modified" >&2
    return 1
  }
  grep -qxF "API_URL=./not-a-dir-key" "$f" || {
    echo "  non-path key modified" >&2
    return 1
  }
  grep -qxF "OTHER_DIR=../up" "$f" || {
    echo "  ../ value modified" >&2
    return 1
  }
  # source untouched
  grep -qxF "LOCAL_STORAGE_DIR=./data/uploads" "$FIXTURE_REPO/.env.local" || {
    echo "  source env modified" >&2
    return 1
  }
  return 0
}
_run "relative *_DIR env values are pinned to primary checkout" test_pins_relative_env_paths

# Existing worktree file is never clobbered by the mirror step
test_does_not_clobber_existing_worktree_env() {
  _setup_fixture
  mkdir -p "$FIXTURE_REPO/worker"
  echo "SECRET=primary" >"$FIXTURE_REPO/worker/.env"
  echo "worker/.env" >"$FIXTURE_REPO/.gitignore"
  git -C "$FIXTURE_REPO" add .gitignore
  git -C "$FIXTURE_REPO" commit -m "gitignore worker/.env" --no-gpg-sign >/dev/null 2>&1

  local wt_path
  wt_path=$(ensure_worktree "CRE-790" "$FIXTURE_REPO" "feat/CRE-790-fix" "main" 2>&1) || return 1
  echo "SECRET=worktree-local" >"$wt_path/worker/.env"

  # Re-running ensure_worktree (idempotent reuse path) must not overwrite it
  ensure_worktree "CRE-790" "$FIXTURE_REPO" "feat/CRE-790-fix" "main" >/dev/null 2>&1 || return 1

  local content
  content=$(cat "$wt_path/worker/.env")
  [ "$content" = "SECRET=worktree-local" ] || {
    echo "  existing worktree .env was clobbered: got '$content'" >&2
    return 1
  }
  return 0
}
_run "existing worktree env file is not clobbered" test_does_not_clobber_existing_worktree_env

echo ""
echo "=== Base ref freshness (issue #414) ==="
echo ""

# A bare "origin", a lagging clone (FIXTURE_REPO, under REPOS_ROOT) and a
# second "other" clone that pushes new commits to origin. Both main and
# epic/shared exist on origin. After setup, FIXTURE_REPO's local main and
# epic/shared are both behind origin, and its remote-tracking refs are stale
# too (it hasn't fetched) — exactly the state ensure_worktree finds in a
# shared clone on a fast-moving epic branch.
_setup_remote_fixture() {
  FIXTURE_DIR=$(mktemp -d)
  export REPOS_ROOT="$FIXTURE_DIR/repos"
  ORIGIN_REPO="$FIXTURE_DIR/origin.git"
  OTHER_REPO="$FIXTURE_DIR/other"
  FIXTURE_REPO="$REPOS_ROOT/my-service"

  git init -q --bare -b main "$ORIGIN_REPO" 2>/dev/null || git init -q --bare "$ORIGIN_REPO"
  git -C "$ORIGIN_REPO" symbolic-ref HEAD refs/heads/main
  git clone -q "$ORIGIN_REPO" "$OTHER_REPO" 2>/dev/null
  git -C "$OTHER_REPO" config user.email "test@test.com"
  git -C "$OTHER_REPO" config user.name "Test"
  git -C "$OTHER_REPO" checkout -q -b main 2>/dev/null || true
  echo "hello" >"$OTHER_REPO/README.md"
  git -C "$OTHER_REPO" add -A
  git -C "$OTHER_REPO" commit -q -m "initial" --no-gpg-sign
  git -C "$OTHER_REPO" push -q origin main
  git -C "$OTHER_REPO" push -q origin main:epic/shared

  mkdir -p "$REPOS_ROOT"
  git clone -q "$ORIGIN_REPO" "$FIXTURE_REPO" 2>/dev/null
  git -C "$FIXTURE_REPO" config user.email "test@test.com"
  git -C "$FIXTURE_REPO" config user.name "Test"
  git -C "$FIXTURE_REPO" branch -q epic/shared origin/epic/shared

  # Advance origin's main and epic/shared behind the lagging clone's back
  git -C "$OTHER_REPO" fetch -q origin
  git -C "$OTHER_REPO" checkout -q -b epic/shared origin/epic/shared
  echo "child 1" >"$OTHER_REPO/child1.txt"
  git -C "$OTHER_REPO" add -A
  git -C "$OTHER_REPO" commit -q -m "child 1 merged" --no-gpg-sign
  echo "child 2" >"$OTHER_REPO/child2.txt"
  git -C "$OTHER_REPO" add -A
  git -C "$OTHER_REPO" commit -q -m "child 2 merged" --no-gpg-sign
  git -C "$OTHER_REPO" push -q origin epic/shared
  git -C "$OTHER_REPO" checkout -q main
  echo "main moved" >"$OTHER_REPO/main.txt"
  git -C "$OTHER_REPO" add -A
  git -C "$OTHER_REPO" commit -q -m "main moved" --no-gpg-sign
  git -C "$OTHER_REPO" push -q origin main
}

# New branch off a lagging local epic ref must start at origin's epic tip
test_new_branch_from_fresh_epic_remote() {
  _setup_remote_fixture
  local stale_sha origin_sha wt_path head_sha
  stale_sha=$(git -C "$FIXTURE_REPO" rev-parse epic/shared)
  origin_sha=$(git -C "$ORIGIN_REPO" rev-parse epic/shared)
  [ "$stale_sha" != "$origin_sha" ] || {
    echo "  fixture broken: local epic is not behind origin" >&2
    return 1
  }

  wt_path=$(ensure_worktree "CRE-414" "$FIXTURE_REPO" "feat/CRE-414-x" "epic/shared") || return 1
  head_sha=$(git -C "$wt_path" rev-parse HEAD)
  [ "$head_sha" = "$origin_sha" ] || {
    echo "  branched from $head_sha, expected origin epic tip $origin_sha (stale local was $stale_sha)" >&2
    return 1
  }
  # The ticket branch must not silently track the epic's remote ref
  local upstream
  upstream=$(git -C "$FIXTURE_REPO" config --get "branch.feat/CRE-414-x.merge" || true)
  [ -z "$upstream" ] || {
    echo "  new branch unexpectedly tracks '$upstream'" >&2
    return 1
  }
  return 0
}
_run "new branch starts at origin epic tip, not stale local epic" test_new_branch_from_fresh_epic_remote

# Same for the default branch as base (BASE_BRANCH=develop/main case)
test_new_branch_from_fresh_default_remote() {
  _setup_remote_fixture
  local origin_sha wt_path head_sha
  origin_sha=$(git -C "$ORIGIN_REPO" rev-parse main)
  wt_path=$(ensure_worktree "CRE-415" "$FIXTURE_REPO" "feat/CRE-415-x" "main") || return 1
  head_sha=$(git -C "$wt_path" rev-parse HEAD)
  [ "$head_sha" = "$origin_sha" ] || {
    echo "  branched from $head_sha, expected origin main tip $origin_sha" >&2
    return 1
  }
  return 0
}
_run "new branch off default base starts at origin tip" test_new_branch_from_fresh_default_remote

# A base with no remote counterpart falls back to the local branch
test_new_branch_local_only_base() {
  _setup_remote_fixture
  git -C "$FIXTURE_REPO" branch -q epic/local-only main
  local local_sha wt_path head_sha
  local_sha=$(git -C "$FIXTURE_REPO" rev-parse epic/local-only)
  wt_path=$(ensure_worktree "CRE-416" "$FIXTURE_REPO" "feat/CRE-416-x" "epic/local-only") || return 1
  head_sha=$(git -C "$wt_path" rev-parse HEAD 2>/dev/null || true)
  [ "$head_sha" = "$local_sha" ] || {
    echo "  local-only base: got '$head_sha', expected $local_sha" >&2
    return 1
  }
  return 0
}
_run "local-only base (no origin ref) falls back to local branch" test_new_branch_local_only_base

# Unpushed local commits on the base are not silently dropped
test_new_branch_local_ahead_of_remote() {
  _setup_remote_fixture
  git -C "$FIXTURE_REPO" fetch -q origin
  git -C "$FIXTURE_REPO" checkout -q epic/shared
  git -C "$FIXTURE_REPO" reset -q --hard origin/epic/shared
  echo "unpushed" >"$FIXTURE_REPO/unpushed.txt"
  git -C "$FIXTURE_REPO" add -A
  git -C "$FIXTURE_REPO" commit -q -m "unpushed" --no-gpg-sign
  git -C "$FIXTURE_REPO" checkout -q main
  local local_sha wt_path head_sha
  local_sha=$(git -C "$FIXTURE_REPO" rev-parse epic/shared)
  wt_path=$(ensure_worktree "CRE-417" "$FIXTURE_REPO" "feat/CRE-417-x" "epic/shared") || return 1
  head_sha=$(git -C "$wt_path" rev-parse HEAD)
  [ "$head_sha" = "$local_sha" ] || {
    echo "  local-ahead base: got $head_sha, expected local $local_sha" >&2
    return 1
  }
  return 0
}
_run "local base ahead of origin keeps unpushed commits" test_new_branch_local_ahead_of_remote

# An already-existing ticket branch is checked out as-is, never re-pointed
test_existing_branch_untouched_with_remote() {
  _setup_remote_fixture
  git -C "$FIXTURE_REPO" branch -q feat/CRE-418-x epic/shared
  local branch_sha wt_path head_sha
  branch_sha=$(git -C "$FIXTURE_REPO" rev-parse feat/CRE-418-x)
  wt_path=$(ensure_worktree "CRE-418" "$FIXTURE_REPO" "feat/CRE-418-x" "epic/shared") || return 1
  head_sha=$(git -C "$wt_path" rev-parse HEAD)
  [ "$head_sha" = "$branch_sha" ] || {
    echo "  existing branch moved: got $head_sha, expected $branch_sha" >&2
    return 1
  }
  [ "$(git -C "$wt_path" rev-parse --abbrev-ref HEAD)" = "feat/CRE-418-x" ] || return 1
  return 0
}
_run "existing ticket branch is reused, not re-pointed" test_existing_branch_untouched_with_remote

# GC with no worktrees
test_gc_no_worktrees() {
  _setup_fixture
  local actual=0
  worktree_gc 2>/dev/null || actual=$?
  [ "$actual" -eq 0 ] || {
    echo "  GC with no worktrees should exit 0" >&2
    return 1
  }
  return 0
}
_run "GC with no worktrees exits 0" test_gc_no_worktrees

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
