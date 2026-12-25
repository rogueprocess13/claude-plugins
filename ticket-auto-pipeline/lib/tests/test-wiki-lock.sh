#!/usr/bin/env bash
# test-wiki-lock.sh — unit tests for lib/wiki-lock.sh and its wiring into
# skills/wiki-maintenance/SKILL.md (concurrent wiki-maintenance runs must not
# collide, and a commit must never sweep in another ticket's WIKI_ROOT edits).
# Usage: bash test-wiki-lock.sh [test_name_filter]
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
LOCK="$LIB_DIR/wiki-lock.sh"
SKILL="$LIB_DIR/../skills/wiki-maintenance/SKILL.md"

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export WIKI_LOCK_POLL_SECS=0

PASS=0
FAIL=0

_run() {
  local name="${1}"
  shift
  local rc=0
  "$@" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name  (exit $rc)"
    ((FAIL++)) || true
  fi
}

_ws=""
_wiki=""
_log=""
_setup() {
  _ws=$(mktemp -d)
  _wiki="$_ws/wiki"
  _log="$_ws/pipeline.log"
  mkdir -p "$_wiki"
  git -C "$_wiki" init -q
  printf 'a\n' >"$_wiki/a.md"
  printf 'b\n' >"$_wiki/b.md"
  printf 'g\n' >"$_wiki/gone.md"
  git -C "$_wiki" add -A
  git -C "$_wiki" commit -q -m init
}
_teardown() {
  [ -n "$_ws" ] && rm -rf "$_ws"
  _ws=""
}

_OUT=""
_RC=0
_lock() {
  _RC=0
  _OUT=$(bash "$LOCK" "$@" 2>&1) || _RC=$?
}

_committed_files() { git -C "$_wiki" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' '; }

# ── acquire / contention / release ──────────────────────────────────────────

test_acquire_fresh() {
  _setup
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^WIKI_LOCK_STATUS=acquired$' <<<"$_OUT" || ok=0
  grep -q '^T-1 [0-9]*$' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_second_ticket_waits_and_logs_once() {
  _setup
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  WIKI_LOCK_WAIT_SECS=0 _lock acquire --wiki-root "$_wiki" --ticket T-2 --log-file "$_log"
  [ "$_RC" -eq 3 ] || ok=0
  grep -q '^WIKI_LOCK_HOLDER=T-1$' <<<"$_OUT" || ok=0
  WIKI_LOCK_WAIT_SECS=0 _lock acquire --wiki-root "$_wiki" --ticket T-2 --log-file "$_log"
  [ "$_RC" -eq 3 ] || ok=0
  [ "$(grep -c 'META|wiki-contention|warn|' "$_log")" -eq 1 ] || ok=0
  # The first holder is untouched.
  grep -q '^T-1 ' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_gives_up_after_max_wait() {
  _setup
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  WIKI_LOCK_WAIT_SECS=0 WIKI_LOCK_MAX_WAIT_SECS=0 _lock acquire --wiki-root "$_wiki" --ticket T-2 --log-file "$_log"
  [ "$_RC" -eq 4 ] || ok=0
  grep -q 'META|wiki-contention|fail|' "$_log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_waiter_acquires_after_release() {
  _setup
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  WIKI_LOCK_WAIT_SECS=0 _lock acquire --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 3 ] || ok=0
  _lock release --wiki-root "$_wiki" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  _lock acquire --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^T-2 ' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_same_ticket_reacquires() {
  _setup
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^WIKI_LOCK_STATUS=reacquired$' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_stale_lock_broken() {
  _setup
  local ok=1
  mkdir "$_wiki/.git/wiki-maintenance.lock.d"
  echo "T-DEAD 1000" >"$_wiki/.git/wiki-maintenance.lock.d/owner"
  _lock acquire --wiki-root "$_wiki" --ticket T-2 --log-file "$_log"
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^WIKI_LOCK_PREVIOUS_HOLDER=T-DEAD$' <<<"$_OUT" || ok=0
  grep -q 'META|wiki-lock|warn|broke stale WIKI_ROOT lock held by T-DEAD' "$_log" || ok=0
  grep -q '^T-2 ' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_release_is_identity_safe() {
  _setup
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  _lock release --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 5 ] || ok=0
  [ -d "$_wiki/.git/wiki-maintenance.lock.d" ] || ok=0
  _lock release --wiki-root "$_wiki" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  [ ! -d "$_wiki/.git/wiki-maintenance.lock.d" ] || ok=0
  _lock release --wiki-root "$_wiki" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^WIKI_LOCK_STATUS=not-held$' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_concurrent_acquire_single_winner() {
  _setup
  local ok=1 i
  # A stale lock makes every racer take the break-and-retake path at once.
  mkdir "$_wiki/.git/wiki-maintenance.lock.d"
  echo "T-DEAD 1000" >"$_wiki/.git/wiki-maintenance.lock.d/owner"
  for i in 1 2 3 4 5 6; do
    (
      rc=0
      WIKI_LOCK_WAIT_SECS=0 bash "$LOCK" acquire --wiki-root "$_wiki" --ticket "T-$i" >/dev/null 2>&1 || rc=$?
      echo "$rc" >"$_ws/rc.$i"
    ) &
  done
  wait
  [ "$(cat "$_ws"/rc.* | grep -c '^0$')" -eq 1 ] || ok=0
  [ "$(cat "$_ws"/rc.* | grep -c '^3$')" -eq 5 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── lock artifact placement (no shared /tmp) ────────────────────────────────

# Every lock artifact for a git wiki — lock dir, guard, waiter file — lives
# under .git, and nothing is created in TMPDIR.
test_git_root_artifacts_stay_under_git() {
  _setup
  local ok=1
  mkdir -p "$_ws/tmp"
  TMPDIR="$_ws/tmp" _lock acquire --wiki-root "$_wiki" --ticket T-1
  TMPDIR="$_ws/tmp" WIKI_LOCK_WAIT_SECS=0 _lock acquire --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 3 ] || ok=0
  [ -e "$_wiki/.git/wiki-maintenance.lock.d.guard" ] || ok=0
  [ -e "$_wiki/.git/wiki-maintenance.lock.d.wait.T-2" ] || ok=0
  [ -z "$(ls -A "$_ws/tmp")" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A non-git wiki root keeps every lock artifact in a private per-user base
# (mode 700), never in a shared, predictable TMPDIR path.
test_nongit_root_uses_private_base() {
  _setup
  local ok=1 plain="$_ws/plain-wiki" base mode
  mkdir -p "$plain" "$_ws/tmp" "$_ws/home"
  HOME="$_ws/home" XDG_RUNTIME_DIR="" TMPDIR="$_ws/tmp" _lock acquire --wiki-root "$plain" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  HOME="$_ws/home" XDG_RUNTIME_DIR="" TMPDIR="$_ws/tmp" WIKI_LOCK_WAIT_SECS=0 _lock acquire --wiki-root "$plain" --ticket T-2
  [ "$_RC" -eq 3 ] || ok=0
  base="$_ws/home/.cache/ticket-auto/wiki-lock"
  [ -d "$base" ] && [ ! -L "$base" ] || ok=0
  mode=$(stat -c %a "$base" 2>/dev/null || stat -f %Lp "$base")
  [ "$mode" = 700 ] || ok=0
  ls "$base"/*.lock.d/owner >/dev/null 2>&1 || ok=0
  ls "$base"/*.lock.d.guard >/dev/null 2>&1 || ok=0
  ls "$base"/*.lock.d.wait.T-2 >/dev/null 2>&1 || ok=0
  [ -z "$(ls -A "$_ws/tmp")" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Symlinks another local user pre-planted at the old shared-TMPDIR names are
# never written through.
test_nongit_preplanted_tmp_symlinks_not_followed() {
  _setup
  local ok=1 plain="$_ws/plain-wiki" key old
  mkdir -p "$plain" "$_ws/tmp" "$_ws/home"
  printf 'precious\n' >"$_ws/victim"
  key=$(printf '%s' "$plain" | cksum | cut -d' ' -f1)
  old="$_ws/tmp/wiki-maintenance-${key}.lock.d"
  ln -s "$_ws/victim" "${old}.guard"
  ln -s "$_ws/victim" "${old}.wait.T-1"
  mkdir "$old"
  ln -s "$_ws/victim" "$old/owner.tmp"
  HOME="$_ws/home" XDG_RUNTIME_DIR="" TMPDIR="$_ws/tmp" WIKI_LOCK_WAIT_SECS=0 \
    _lock acquire --wiki-root "$plain" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(cat "$_ws/victim")" = precious ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_nongit_symlinked_base_refused() {
  _setup
  local ok=1 plain="$_ws/plain-wiki"
  mkdir -p "$plain" "$_ws/xdg/ticket-auto" "$_ws/elsewhere"
  ln -s "$_ws/elsewhere" "$_ws/xdg/ticket-auto/wiki-lock"
  XDG_RUNTIME_DIR="$_ws/xdg" _lock acquire --wiki-root "$plain" --ticket T-1
  [ "$_RC" -eq 7 ] || ok=0
  grep -q 'symlink' <<<"$_OUT" || ok=0
  [ -z "$(ls -A "$_ws/elsewhere")" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_nongit_foreign_owned_base_refused() {
  # "/" is owned by root; as any other user it stands in for a base dir
  # someone else created. Skipped when the suite itself runs as root.
  [ "$(id -u)" != 0 ] || return 0
  _setup
  local ok=1 plain="$_ws/plain-wiki"
  mkdir -p "$plain"
  WIKI_LOCK_BASE_DIR=/ _lock acquire --wiki-root "$plain" --ticket T-1
  [ "$_RC" -eq 7 ] || ok=0
  grep -q 'not owned' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── scoped commit ───────────────────────────────────────────────────────────

# The issue's core scenario: another ticket left uncommitted edits in
# WIKI_ROOT. This run's commit must contain only what this run changed.
test_commit_excludes_preexisting_foreign_edits() {
  _setup
  local ok=1
  printf 'b foreign\n' >>"$_wiki/b.md" # foreign modification
  printf 'c foreign\n' >"$_wiki/c.md"  # foreign untracked file
  printf 'e foreign\n' >"$_wiki/e.md"  # foreign, already staged
  git -C "$_wiki" add e.md
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'a mine\n' >>"$_wiki/a.md" # this run's edit
  printf 'd mine\n' >"$_wiki/d.md"  # this run's new file
  rm "$_wiki/gone.md"               # this run's deletion
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message "docs(wiki): T-1 test"
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "a.md d.md gone.md " ] || ok=0
  [ "$(git -C "$_wiki" log -1 --format=%s)" = "docs(wiki): T-1 test" ] || ok=0
  # Foreign edits are still there, still uncommitted.
  git -C "$_wiki" status --porcelain | grep -q '^ M b.md$' || ok=0
  git -C "$_wiki" status --porcelain | grep -q '^?? c.md$' || ok=0
  git -C "$_wiki" status --porcelain | grep -q '^A  e.md$' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_commit_includes_predirty_file_changed_further() {
  _setup
  local ok=1
  printf 'b foreign\n' >>"$_wiki/b.md"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'b mine\n' >>"$_wiki/b.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message "docs(wiki): T-1 b"
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "b.md " ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_commit_refused_without_lock() {
  _setup
  local ok=1 head
  head=$(git -C "$_wiki" rev-parse HEAD)
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'a\n' >>"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-2 --message "docs(wiki): T-2 steal"
  [ "$_RC" -eq 5 ] || ok=0
  [ "$(git -C "$_wiki" rev-parse HEAD)" = "$head" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_commit_nothing_of_this_runs() {
  _setup
  local ok=1 head
  printf 'b foreign\n' >>"$_wiki/b.md"
  head=$(git -C "$_wiki" rev-parse HEAD)
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message "docs(wiki): T-1 none"
  [ "$_RC" -eq 6 ] || ok=0
  [ "$(git -C "$_wiki" rev-parse HEAD)" = "$head" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_commit_handles_spaces_and_glob_chars() {
  _setup
  local ok=1
  printf 'x\n' >"$_wiki/[ab].md" # foreign; a glob pathspec would also match a.md/b.md
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  mkdir -p "$_wiki/flows"
  printf 'mine\n' >"$_wiki/flows/my flow.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message "docs(wiki): T-1 spaces"
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "flows/my flow.md " ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── --exclude (workspace-claude-md: core/ belongs to a person) ─────────────

_setup_core() {
  _setup
  mkdir -p "$_wiki/core"
  printf 'rules\n' >"$_wiki/core/rules.md"
  git -C "$_wiki" add -A
  git -C "$_wiki" commit -q -m core
}

# An excluded new file is never staged; the rest commits.
test_exclude_new_file_never_staged() {
  _setup_core
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf '{}\n' >"$_wiki/core/workspace.json"
  printf 'a mine\n' >>"$_wiki/a.md"
  GIT_LITERAL_PATHSPECS=1 _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "a.md " ] || ok=0
  grep -qx 'WIKI_LOCK_EXCLUDED=core/workspace.json' <<<"$_OUT" || ok=0
  git -C "$_wiki" status --porcelain | grep -q '^?? core/workspace.json$' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# An excluded tracked file the run modified is never staged.
test_exclude_modified_tracked_never_staged() {
  _setup_core
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'more\n' >>"$_wiki/core/rules.md"
  printf 'b mine\n' >>"$_wiki/b.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude core/
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "b.md " ] || ok=0
  grep -qx 'WIKI_LOCK_EXCLUDED=core/rules.md' <<<"$_OUT" || ok=0
  git -C "$_wiki" status --porcelain | grep -q '^ M core/rules.md$' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Only core/ changed: nothing to commit (6), core/ untouched in the tree.
test_exclude_only_core_changed_is_nothing() {
  _setup_core
  local ok=1 head
  head=$(git -C "$_wiki" rev-parse HEAD)
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'more\n' >>"$_wiki/core/rules.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude core
  [ "$_RC" -eq 6 ] || ok=0
  [ "$(git -C "$_wiki" rev-parse HEAD)" = "$head" ] || ok=0
  grep -qx 'WIKI_LOCK_EXCLUDED=core/rules.md' <<<"$_OUT" || ok=0
  git -C "$_wiki" status --porcelain | grep -q '^ M core/rules.md$' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# --exclude with no dirty core/: output and commit as without it.
test_exclude_without_dirty_core_is_unchanged() {
  _setup_core
  local ok=1 with without
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'a mine\n' >>"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "a.md " ] || ok=0
  with=$(sed 's/^WIKI_LOCK_COMMIT=.*/C/' <<<"$_OUT")
  printf 'a again\n' >>"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m
  without=$(sed 's/^WIKI_LOCK_COMMIT=.*/C/' <<<"$_OUT")
  [ "$with" = "$without" ] || ok=0
  grep -q 'WIKI_LOCK_EXCLUDED' <<<"$with" && ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A similar name (core2/, core.md) is not excluded: exact P/ prefix only.
test_exclude_similar_name_not_excluded() {
  _setup_core
  local ok=1
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  mkdir -p "$_wiki/core2"
  printf 'x\n' >"$_wiki/core2/x.md"
  printf 'y\n' >"$_wiki/core.md"
  printf 'more\n' >>"$_wiki/core/rules.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "core.md core2/x.md " ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A glob character in the excluded name and in file names: matched
# literally, never as a pattern (and with GIT_LITERAL_PATHSPECS=1).
test_exclude_glob_chars_literal() {
  _setup
  local ok=1
  mkdir -p "$_wiki/c*re" "$_wiki/core"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'x\n' >"$_wiki/c*re/x.md"
  printf 'y\n' >"$_wiki/core/y.md"
  printf 'z\n' >"$_wiki/[ab].md"
  GIT_LITERAL_PATHSPECS=1 _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude 'c*re'
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "[ab].md core/y.md " ] || ok=0
  git -C "$_wiki" status --porcelain | grep -qF '?? "c*re/"' ||
    git -C "$_wiki" status --porcelain | grep -qF '?? c*re/' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# --include does not override --exclude.
test_exclude_wins_over_include() {
  _setup
  local ok=1
  mkdir -p "$_wiki/core"
  printf 'r\n' >"$_wiki/core/rules.md"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'a mine\n' >>"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --include core/rules.md --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "a.md " ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Review proof: a name with a newline and a tab used to split the dirty
# snapshot into a forged second path `./core/rules.md`, which git staged.
test_exclude_newline_tab_name_cannot_forge_core() {
  _setup_core
  local ok=1 d
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'more\n' >>"$_wiki/core/rules.md"
  mkdir -p "$_wiki/flows"
  printf 'x\n' >"$_wiki/flows/x.md"
  d="$_wiki/flows/x.md"$'\n'"H"$'\t'"./core"
  mkdir -p "$d"
  printf 'y\n' >"$d/f"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "flows/x.md " ] || ok=0
  git -C "$_wiki" status --porcelain | grep -q '^ M core/rules.md$' || ok=0
  grep -q '^WIKI_LOCK_REFUSED=\$' <<<"$_OUT" || ok=0
  ! grep -q '^WIKI_LOCK_PATH=.*core' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# `./core/x`, `core//x` and a case variant are the same folder to git.
test_exclude_normalizes_dot_slash_and_case() {
  _setup
  local ok=1
  mkdir -p "$_wiki/core" "$_wiki/Core"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'r\n' >"$_wiki/core/rules.md"
  printf 'w\n' >"$_wiki/core/w.md"
  printf 'c\n' >"$_wiki/Core/x.md"
  printf 'a mine\n' >>"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m \
    --include ./core/rules.md --include core//w.md --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "a.md " ] || ok=0
  grep -qx 'WIKI_LOCK_EXCLUDED=Core/x.md' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A `..` component is refused before the exclude test.
test_dotdot_path_refused() {
  _setup
  local ok=1
  mkdir -p "$_wiki/core" "$_wiki/flows"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'r\n' >"$_wiki/core/rules.md"
  printf 'a mine\n' >>"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message m \
    --include flows/../core/rules.md --exclude core
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(_committed_files)" = "a.md " ] || ok=0
  grep -qx 'WIKI_LOCK_REFUSED=flows/../core/rules.md' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Last check: should a core/ path reach the index anyway (here the
# normalizer is replaced by one that lets `./core/` through), the commit is
# refused with 8, nothing is committed and the path is unstaged.
test_exclude_staged_check_refuses_commit() {
  _setup
  local ok=1 head rc=0 out
  head=$(git -C "$_wiki" rev-parse HEAD)
  mkdir -p "$_wiki/core"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  printf 'r\n' >"$_wiki/core/rules.md"
  printf 'a mine\n' >>"$_wiki/a.md"
  out=$(bash -c 'source "$1"; shift
    _wiki_lock_norm() { printf "%s" "$1"; }
    _wiki_lock_excluded() { [ "$1" = core/rules.md ]; }
    wiki_lock_commit "$@"' _ "$LOCK" --wiki-root "$_wiki" --ticket T-1 --message m \
    --include ./core/rules.md --exclude core 2>&1) || rc=$?
  [ "$rc" -eq 8 ] || ok=0
  grep -qx 'WIKI_LOCK_STATUS=refused-excluded-staged' <<<"$out" || ok=0
  [ "$(git -C "$_wiki" rev-parse HEAD)" = "$head" ] || ok=0
  [ -z "$(git -C "$_wiki" diff --cached --name-only -- core)" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_norm_unit() {
  # shellcheck source=/dev/null
  source "$LOCK"
  [ "$(_wiki_lock_norm ./core//x.md)" = core/x.md ] &&
    [ "$(_wiki_lock_norm .//./core/)" = core ] &&
    ! _wiki_lock_norm "a/../b" >/dev/null &&
    ! _wiki_lock_norm ".." >/dev/null &&
    ! _wiki_lock_norm "/etc/x" >/dev/null &&
    ! _wiki_lock_norm "a"$'\n'"b" >/dev/null &&
    ! _wiki_lock_norm "a"$'\t'"b" >/dev/null &&
    [ "$(_wiki_lock_norm 'x..y/z')" = 'x..y/z' ]
}

# The wiki's .git/config and hooks are writable by a worker, and a person's
# session runs this file too (wiki-note.sh): a planted file monitor or hook
# never runs, and GIT_DIR / GIT_INDEX_FILE from the environment are ignored.
test_planted_fsmonitor_and_hook_never_run() {
  _setup
  local ok=1 mark="$_ws/ran" other="$_ws/other"
  printf '#!/bin/sh\necho fsmonitor >>"%s"\nexit 1\n' "$mark" >"$_ws/mon.sh"
  chmod +x "$_ws/mon.sh"
  git -C "$_wiki" config core.fsmonitor "$_ws/mon.sh"
  printf '#!/bin/sh\necho hook >>"%s"\n' "$mark" >"$_wiki/.git/hooks/pre-commit"
  chmod +x "$_wiki/.git/hooks/pre-commit"
  cp "$_wiki/.git/hooks/pre-commit" "$_wiki/.git/hooks/post-commit"
  mkdir -p "$other"
  git -C "$other" init -q
  export GIT_DIR="$other/.git" GIT_INDEX_FILE="$other/.git/index"
  _lock acquire --wiki-root "$_wiki" --ticket T-1
  [ "$_RC" -eq 0 ] || ok=0
  printf 'changed\n' >"$_wiki/a.md"
  _lock commit --wiki-root "$_wiki" --ticket T-1 --message "docs: change"
  [ "$_RC" -eq 0 ] || ok=0
  unset GIT_DIR GIT_INDEX_FILE
  [ ! -e "$mark" ] || {
    echo "  ran: $(cat "$mark")"
    ok=0
  }
  [ "$(_committed_files)" = "a.md " ] || ok=0
  [ -z "$(git -C "$other" rev-parse -q --verify HEAD 2>/dev/null)" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── SKILL.md wiring ─────────────────────────────────────────────────────────

test_skill_has_no_unscoped_add() {
  ! grep -qE 'git -C "\$WIKI_ROOT" add -A' "$SKILL"
}

test_skill_acquires_before_bootstrap_and_commits_scoped() {
  # The scoped commit and its release moved into lib/wiki-finalize.sh
  # (skill-deterministic-extraction 6a; behaviour in test-wiki-finalize.sh).
  local acq boot fin fsh="$LIB_DIR/wiki-finalize.sh"
  acq=$(grep -n 'wiki-lock.sh" acquire' "$SKILL" | head -1 | cut -d: -f1)
  boot=$(grep -n '^wiki_bootstrap "\$WIKI_ROOT"' "$SKILL" | head -1 | cut -d: -f1)
  fin=$(grep -n 'lib/wiki-finalize.sh --wiki-root' "$SKILL" | head -1 | cut -d: -f1)
  [ -n "$acq" ] && [ -n "$boot" ] && [ -n "$fin" ] || return 1
  [ "$acq" -lt "$boot" ] && [ "$boot" -lt "$fin" ] || return 1
  grep -q '"\$_wlock" commit' "$fsh" && grep -q '"\$_wlock" release' "$fsh" &&
    ! grep -qE 'git -C "\$_WF_ROOT" add -A' "$fsh"
}

# ── the stale limit, at its boundary ────────────────────────────────────────

# _lock_at <now> <acquire args...>: acquire with the clock fixed at <now>
# (only the clock is replaced; the functions are the file's own, sourced).
_lock_at() {
  local _fixed_now="${1}"
  shift
  _RC=0
  _OUT=$(
    # shellcheck source=/dev/null
    source "$LOCK"
    _wiki_lock_now() { echo "$_fixed_now"; }
    WIKI_LOCK_WAIT_SECS=0 wiki_lock_acquire "$@" 2>&1
  ) || _RC=$?
}

_held_by() { # <owner file text, or - for no owner file>
  mkdir "$_wiki/.git/wiki-maintenance.lock.d"
  [ "${1}" = "-" ] || printf '%s\n' "${1}" >"$_wiki/.git/wiki-maintenance.lock.d/owner"
}

# "A holder that crashed is detected by age (WIKI_LOCK_STALE_SECS since the
# owner last acquired or refreshed)": a lock exactly that old is still held.
test_stale_limit_exact_age_is_busy() {
  _setup
  local ok=1
  _held_by "T-1 999900"
  WIKI_LOCK_STALE_SECS=100 _lock_at 1000000 --wiki-root "$_wiki" --ticket T-2 --log-file "$_log"
  [ "$_RC" -eq 3 ] || ok=0
  grep -q '^WIKI_LOCK_STATUS=busy$' <<<"$_OUT" || ok=0
  grep -q '^WIKI_LOCK_HOLDER=T-1$' <<<"$_OUT" || ok=0
  grep -q '^T-1 999900$' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  grep -q 'META|wiki-contention|warn|WIKI_ROOT lock held by T-1 (age 100s)' "$_log" || ok=0
  ! grep -q 'broke stale' "$_log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_stale_limit_one_second_past_is_broken() {
  _setup
  local ok=1
  _held_by "T-1 999899"
  WIKI_LOCK_STALE_SECS=100 _lock_at 1000000 --wiki-root "$_wiki" --ticket T-2 --log-file "$_log"
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^WIKI_LOCK_STATUS=stale-broken$' <<<"$_OUT" || ok=0
  grep -q '^WIKI_LOCK_PREVIOUS_HOLDER=T-1$' <<<"$_OUT" || ok=0
  grep -q '^T-2 1000000$' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  grep -q 'META|wiki-lock|warn|broke stale WIKI_ROOT lock held by T-1' "$_log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A young lock is busy, far inside the limit (the other side of "-gt").
test_stale_limit_young_lock_is_busy() {
  _setup
  local ok=1
  _held_by "T-1 999999"
  WIKI_LOCK_STALE_SECS=100 _lock_at 1000000 --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 3 ] || ok=0
  grep -q '^T-1 999999$' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# "A directory with no owner file yet (mid-acquire, or a crash between mkdir
# and the owner write) is aged by the directory's own mtime": a lock folder
# made just now, with no owner file or an empty one, is held, not broken.
test_no_owner_file_is_aged_by_the_folder() {
  _setup
  local ok=1 d="$_wiki/.git/wiki-maintenance.lock.d"
  _held_by -
  WIKI_LOCK_WAIT_SECS=0 WIKI_LOCK_STALE_SECS=3600 _lock acquire --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 3 ] || ok=0
  grep -q '^WIKI_LOCK_HOLDER=?$' <<<"$_OUT" || ok=0
  [ -d "$d" ] && [ ! -e "$d/owner" ] || ok=0
  : >"$d/owner"
  WIKI_LOCK_WAIT_SECS=0 WIKI_LOCK_STALE_SECS=3600 _lock acquire --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 3 ] || ok=0
  [ ! -s "$d/owner" ] || ok=0
  # The same folder, old: broken as stale.
  touch -d '2 hours ago' "$d"
  WIKI_LOCK_WAIT_SECS=0 WIKI_LOCK_STALE_SECS=3600 _lock acquire --wiki-root "$_wiki" --ticket T-2
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '^WIKI_LOCK_STATUS=stale-broken$' <<<"$_OUT" || ok=0
  grep -q '^T-2 [0-9]*$' "$d/owner" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Pins today's behaviour, which no doc states: an owner file whose time is not
# a number has time 0, so the lock is broken as stale at once, also when its
# folder is new. It changes if the owner decides such a lock is aged by its
# folder like a lock with no owner file.
test_owner_time_not_a_number_is_broken_at_once() {
  _setup
  local ok=1 text
  for text in "T-1 soon" "garbage" "T-1 12x4"; do
    rm -rf "$_wiki/.git/wiki-maintenance.lock.d"
    _held_by "$text"
    WIKI_LOCK_WAIT_SECS=0 WIKI_LOCK_STALE_SECS=3600 _lock acquire --wiki-root "$_wiki" --ticket T-2
    [ "$_RC" -eq 0 ] || ok=0
    grep -q '^WIKI_LOCK_STATUS=stale-broken$' <<<"$_OUT" || ok=0
    grep -q '^T-2 [0-9]*$' "$_wiki/.git/wiki-maintenance.lock.d/owner" || ok=0
  done
  # The same ticket's own lock with such a time is a refresh, not a break.
  rm -rf "$_wiki/.git/wiki-maintenance.lock.d"
  _held_by "T-2 soon"
  WIKI_LOCK_WAIT_SECS=0 _lock acquire --wiki-root "$_wiki" --ticket T-2
  grep -q '^WIKI_LOCK_STATUS=reacquired$' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── run ──────────────────────────────────────────────────────────────────────

FILTER="${1:-}"
for t in test_acquire_fresh test_second_ticket_waits_and_logs_once \
  test_gives_up_after_max_wait test_waiter_acquires_after_release \
  test_same_ticket_reacquires test_stale_lock_broken test_release_is_identity_safe \
  test_concurrent_acquire_single_winner test_git_root_artifacts_stay_under_git \
  test_nongit_root_uses_private_base test_nongit_preplanted_tmp_symlinks_not_followed \
  test_nongit_symlinked_base_refused test_nongit_foreign_owned_base_refused \
  test_commit_excludes_preexisting_foreign_edits \
  test_commit_includes_predirty_file_changed_further \
  test_commit_refused_without_lock test_commit_nothing_of_this_runs \
  test_commit_handles_spaces_and_glob_chars \
  test_exclude_new_file_never_staged test_exclude_modified_tracked_never_staged \
  test_exclude_only_core_changed_is_nothing test_exclude_without_dirty_core_is_unchanged \
  test_exclude_similar_name_not_excluded test_exclude_glob_chars_literal \
  test_exclude_wins_over_include \
  test_exclude_newline_tab_name_cannot_forge_core \
  test_exclude_normalizes_dot_slash_and_case test_dotdot_path_refused \
  test_exclude_staged_check_refuses_commit test_norm_unit \
  test_skill_has_no_unscoped_add test_skill_acquires_before_bootstrap_and_commits_scoped \
  test_planted_fsmonitor_and_hook_never_run \
  test_stale_limit_exact_age_is_busy test_stale_limit_one_second_past_is_broken \
  test_stale_limit_young_lock_is_busy test_no_owner_file_is_aged_by_the_folder \
  test_owner_time_not_a_number_is_broken_at_once; do
  if [ -n "$FILTER" ] && [[ "$t" != *"$FILTER"* ]]; then continue; fi
  _run "$t" "$t"
done

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
