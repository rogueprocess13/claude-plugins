#!/usr/bin/env bash
# test-wiki-check.sh — tests for lib/wiki-check.sh
# Covers the freshness contract lint: frontmatter completeness, broken
# `related:` links, backticked class-name resolution against a repo tree, and
# fresh/stale/decayed classification (wiki-cross-repo-knowledge-layer, #335
# change 5).
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
CHECK="$LIB_DIR/wiki-check.sh"

PASS=0
FAIL=0

_pass() {
  echo "PASS: $1"
  ((PASS++)) || true
}
_fail() {
  echo "FAIL: $1"
  ((FAIL++)) || true
}

_ws=""
_repo=""
_sha_v1=""
_sha_v2=""

_setup() {
  _ws="$(mktemp -d)"
  mkdir -p "$_ws/wiki"
  mkdir -p "$_ws/repos/bom"
  _repo="$_ws/repos/bom"
  git init -q "$_repo"
  printf 'public class BomFeignClient {}\n' >"$_repo/BomFeignClient.java"
  git -C "$_repo" add -A
  git -C "$_repo" -c user.email=t@t.com -c user.name=t commit -q -m init
  _sha_v1=$(git -C "$_repo" rev-parse HEAD)
  printf 'public class Extra {}\n' >"$_repo/Extra.java"
  git -C "$_repo" add -A
  git -C "$_repo" -c user.email=t@t.com -c user.name=t commit -q -m "add extra"
  _sha_v2=$(git -C "$_repo" rev-parse HEAD)
}

_teardown() {
  [ -n "$_ws" ] && rm -rf "$_ws"
  _ws=""
  _repo=""
  _sha_v1=""
  _sha_v2=""
}

_write_wiki_file() {
  # _write_wiki_file <relpath> <content>
  mkdir -p "$(dirname "$_ws/wiki/$1")"
  printf '%s' "$2" >"$_ws/wiki/$1"
}

# ── Fixtures (frontmatter templates) ────────────────────────────────────────────

_fm_complete_fresh() {
  cat <<EOF
---
services: [bom]
related: []
verified_at: "$(date -u +%Y-%m-%d)"
verified_against: {repo: "bom", sha: "$_sha_v2"}
stale_after: 90
verified: machine-verified
---

# Flow

Calls \`BomFeignClient.charge()\`.
EOF
}

_fm_stale() {
  cat <<EOF
---
services: [bom]
related: []
verified_at: "$(date -u +%Y-%m-%d)"
verified_against: {repo: "bom", sha: "$_sha_v1"}
stale_after: 90
verified: machine-verified
---

# Flow

One commit landed since verification.
EOF
}

_fm_decayed_age() {
  cat <<EOF
---
services: [bom]
related: []
verified_at: "2020-01-01"
verified_against: {repo: "bom", sha: "$_sha_v2"}
stale_after: 90
verified: human-reviewed
---

# Flow

Verified long ago — past stale_after.
EOF
}

_fm_broken_related() {
  cat <<EOF
---
services: [bom]
related: ["does-not-exist.md"]
verified_at: "$(date -u +%Y-%m-%d)"
verified_against: {repo: "bom", sha: "$_sha_v2"}
stale_after: 90
verified: machine-verified
---

# Flow
EOF
}

_fm_unknown_class() {
  cat <<EOF
---
services: [bom]
related: []
verified_at: "$(date -u +%Y-%m-%d)"
verified_against: {repo: "bom", sha: "$_sha_v2"}
stale_after: 90
verified: machine-verified
---

# Flow

Calls \`TotallyMadeUpClass.doThing()\`.
EOF
}

# ── Tests ────────────────────────────────────────────────────────────────────

test_complete_frontmatter_fresh() {
  _setup
  _write_wiki_file "a.md" "$(_fm_complete_fresh)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'frontmatter=complete' <<<"$out" &&
    grep -qF 'freshness=fresh' <<<"$out" &&
    grep -qF 'broken_related=0' <<<"$out" &&
    grep -qF 'unknown_classes=0' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_stale_after_one_commit() {
  _setup
  _write_wiki_file "a.md" "$(_fm_stale)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'freshness=stale' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_decayed_by_age() {
  _setup
  _write_wiki_file "a.md" "$(_fm_decayed_age)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'freshness=decayed' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_no_frontmatter_is_incomplete_and_decayed() {
  _setup
  _write_wiki_file "a.md" '# Plain file

No frontmatter block at all.
'
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'frontmatter=incomplete' <<<"$out" &&
    grep -qF 'freshness=decayed' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_broken_related_link_detected() {
  _setup
  _write_wiki_file "a.md" "$(_fm_broken_related)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'broken_related=1:does-not-exist.md' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_related_link_that_exists_not_flagged() {
  _setup
  _write_wiki_file "b.md" "# b"
  local content
  content=$(_fm_complete_fresh | sed 's/related: \[\]/related: ["b.md"]/')
  _write_wiki_file "a.md" "$content"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'broken_related=0' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_unknown_class_flagged() {
  _setup
  _write_wiki_file "a.md" "$(_fm_unknown_class)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'unknown_classes=1:TotallyMadeUpClass' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_known_class_not_flagged() {
  _setup
  _write_wiki_file "a.md" "$(_fm_complete_fresh)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'unknown_classes=0' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_no_repos_root_skips_class_check() {
  _setup
  _write_wiki_file "a.md" "$(_fm_unknown_class)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --file a.md)
  local ok=1
  grep -qF 'unknown_classes=0' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_index_md_excluded_from_full_scan() {
  _setup
  _write_wiki_file "index.md" "# index"
  _write_wiki_file "a.md" "$(_fm_complete_fresh)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos")
  local ok=1
  grep -qF 'files=1' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_exit_code_zero_when_clean() {
  _setup
  _write_wiki_file "a.md" "$(_fm_complete_fresh)"
  local rc=0
  bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md >/dev/null || rc=$?
  _teardown
  [ "$rc" -eq 0 ]
}

test_exit_code_nonzero_when_issues_found() {
  _setup
  _write_wiki_file "a.md" "$(_fm_decayed_age)"
  local rc=0
  bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md >/dev/null || rc=$?
  _teardown
  [ "$rc" -eq 1 ]
}

test_missing_wiki_root_errors() {
  local rc=0
  bash "$CHECK" --wiki-root /nonexistent/path/xyz >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
}

test_changed_only_scopes_to_git_status() {
  _setup
  _write_wiki_file "committed.md" "$(_fm_complete_fresh)"
  git -C "$_ws/wiki" init -q
  git -C "$_ws/wiki" add -A
  git -C "$_ws/wiki" -c user.email=t@t.com -c user.name=t commit -q -m init
  _write_wiki_file "uncommitted.md" "$(_fm_complete_fresh)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --changed-only)
  local has_uncommitted=1 has_committed=1
  grep -qF 'uncommitted.md' <<<"$out" && has_uncommitted=0
  grep -qF '|committed.md|' <<<"$out" && has_committed=0
  _teardown
  [ "$has_uncommitted" -eq 0 ] && [ "$has_committed" -eq 1 ]
}

# ── #416: worktree exclusion + time bound on the class-name check ──────────────

test_class_only_in_worktree_trees_is_unknown() {
  # A class defined only inside .ticket-auto/ worktrees, .verify-worktrees/,
  # or a build output must NOT count as resolved: those trees are excluded
  # from the walk (they multiply the search by every in-flight ticket).
  _setup
  mkdir -p "$_ws/repos/.ticket-auto/worktrees/T-1--slug/src" \
    "$_ws/repos/.verify-worktrees/T-1/src" "$_ws/repos/bom/build"
  printf 'class TotallyMadeUpClass {}\n' >"$_ws/repos/.ticket-auto/worktrees/T-1--slug/src/A.java"
  printf 'class TotallyMadeUpClass {}\n' >"$_ws/repos/.verify-worktrees/T-1/src/A.java"
  printf 'class TotallyMadeUpClass {}\n' >"$_ws/repos/bom/build/A.java"
  _write_wiki_file "a.md" "$(_fm_unknown_class)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md)
  local ok=1
  grep -qF 'unknown_classes=1:TotallyMadeUpClass' <<<"$out" && ok=0
  _teardown
  [ "$ok" -eq 0 ]
}

test_class_budget_exhausted_skips_not_unknown() {
  # Budget of 0s: every name is skipped. Skipped names are not unknown, the
  # stdout grammar is unchanged, and a WIKI_CHECK_NOTE lands on stderr.
  _setup
  _write_wiki_file "a.md" "$(_fm_unknown_class)"
  local out err rc=0
  err="$_ws/err.txt"
  out=$(WIKI_CHECK_CLASS_BUDGET_SECS=0 bash "$CHECK" --wiki-root "$_ws/wiki" \
    --repos-root "$_ws/repos" --file a.md 2>"$err") || rc=$?
  local ok=1
  if grep -qF 'unknown_classes=0|' <<<"$out" &&
    grep -q '^WIKI_CHECK_SUMMARY|' <<<"$out" &&
    ! grep -q 'WIKI_CHECK_NOTE' <<<"$out" &&
    grep -qF 'WIKI_CHECK_NOTE|a.md|class_check=partial|skipped=1|' "$err" &&
    [ "$rc" -eq 0 ]; then
    ok=0
  fi
  _teardown
  [ "$ok" -eq 0 ]
}

test_class_grep_hang_is_time_bounded() {
  # A grep that would hang (stubbed to sleep) is killed by the per-grep
  # timeout and degrades to "skipped" instead of blocking the lint.
  if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1; then
    echo "SKIP: no timeout binary"
    return 0
  fi
  _setup
  _write_wiki_file "a.md" "$(_fm_unknown_class)"
  local real_grep
  real_grep=$(command -v grep)
  mkdir -p "$_ws/bin"
  cat >"$_ws/bin/grep" <<EOF
#!/usr/bin/env bash
# Recursive tree walks hang; every other grep behaves normally.
for a in "\$@"; do
  case "\$a" in -r*) exec sleep 30 ;; esac
done
exec "$real_grep" "\$@"
EOF
  chmod +x "$_ws/bin/grep"
  local out err start elapsed
  err="$_ws/err.txt"
  start=$(date +%s)
  out=$(PATH="$_ws/bin:$PATH" WIKI_CHECK_CLASS_GREP_TIMEOUT_SECS=1 bash "$CHECK" \
    --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md 2>"$err") || true
  elapsed=$(($(date +%s) - start))
  local ok=1
  if [ "$elapsed" -lt 15 ] &&
    grep -qF 'unknown_classes=0|' <<<"$out" &&
    grep -qF 'class_check=partial|skipped=1|' "$err"; then
    ok=0
  fi
  _teardown
  [ "$ok" -eq 0 ]
}

# ── verified_against shapes (#576) ─────────────────────────────────────────────

_sha_ledger=""
_setup_two_repos() {
  _setup
  git init -q "$_ws/repos/ledger"
  printf 'x\n' >"$_ws/repos/ledger/a.txt"
  git -C "$_ws/repos/ledger" add -A
  git -C "$_ws/repos/ledger" -c user.email=t@t.com -c user.name=t commit -q -m init
  _sha_ledger=$(git -C "$_ws/repos/ledger" rev-parse HEAD)
}

# _fm_va <verified_against-lines> — a complete frontmatter whose
# verified_against key (and anything under it) is the given text.
_fm_va() {
  cat <<EOF
---
services: [bom]
related: []
verified_at: "$(date -u +%Y-%m-%d)"
$1
stale_after: 90
verified: machine-verified
---

# Flow
EOF
}

_va_run() {
  # _va_run <verified_against-lines> [env...] — prints the WIKI_CHECK line
  _write_wiki_file "a.md" "$(_fm_va "$1")"
  shift
  env "$@" bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md 2>/dev/null || true
}

test_va_block_repo_sha_is_complete() {
  _setup
  local out
  out=$(_va_run "$(printf 'verified_against:\n  repo: bom\n  sha: %s' "$_sha_v2")")
  _teardown
  [[ "$out" == *"frontmatter=complete"* && "$out" == *"freshness=fresh"* ]]
}

test_va_multiline_map_is_complete_and_fresh() {
  _setup_two_repos
  local out
  out=$(_va_run "$(printf 'verified_against:\n  bom: %s\n  ledger: %s' "${_sha_v2:0:12}" "$_sha_ledger")")
  _teardown
  [[ "$out" == *"frontmatter=complete"* && "$out" == *"freshness=fresh"* ]]
}

test_va_inline_flow_map_is_complete() {
  _setup_two_repos
  local out
  out=$(_va_run "verified_against: {bom: \"$_sha_v2\", ledger: $_sha_ledger}")
  _teardown
  [[ "$out" == *"frontmatter=complete"* && "$out" == *"freshness=fresh"* ]]
}

test_va_map_worst_entry_wins_stale() {
  _setup_two_repos
  local out
  # bom is one commit behind, ledger is current: the file is stale, not fresh.
  out=$(_va_run "$(printf 'verified_against:\n  ledger: %s\n  bom: %s' "$_sha_ledger" "$_sha_v1")")
  _teardown
  [[ "$out" == *"frontmatter=complete"* && "$out" == *"freshness=stale"* ]]
}

test_va_map_worst_entry_wins_decayed() {
  _setup_two_repos
  local out
  out=$(_va_run "$(printf 'verified_against:\n  ledger: %s\n  bom: %s' "$_sha_ledger" "$_sha_v1")" WIKI_CHECK_DECAY_COMMIT_LIMIT=1)
  _teardown
  [[ "$out" == *"frontmatter=complete"* && "$out" == *"freshness=decayed"* ]]
}

test_va_map_unresolvable_repo_is_stale() {
  _setup_two_repos
  local out
  out=$(_va_run "$(printf 'verified_against:\n  ledger: %s\n  no-such-repo: abcdef1234' "$_sha_ledger")")
  _teardown
  [[ "$out" == *"frontmatter=complete"* && "$out" == *"freshness=stale"* ]]
}

test_va_map_bad_sha_is_incomplete() {
  _setup_two_repos
  local out
  out=$(_va_run "$(printf 'verified_against:\n  ledger: %s\n  bom: not-a-sha' "$_sha_ledger")")
  _teardown
  [[ "$out" == *"frontmatter=incomplete:verified_against"* && "$out" == *"freshness=decayed"* ]]
}

test_va_empty_block_is_incomplete() {
  _setup
  local out
  out=$(_va_run "verified_against:")
  _teardown
  [[ "$out" == *"frontmatter=incomplete:verified_against"* ]]
}

# The scaffold's empty pair: complete and judged by age in the three files
# wiki-bootstrap.sh writes, incomplete when the key is gone. Since #1025 the
# pair counts in any file (test_va_empty_pair_in_any_file).
test_va_empty_pair_only_for_scaffolded_files() {
  _setup
  local out f ok=1 pair='verified_against: {repo: "", sha: ""}'
  for f in glossary.md app/navigation.md app/knowledge.md; do
    _write_wiki_file "$f" "$(_fm_va "$pair")"
    out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file "$f" 2>/dev/null) || ok=0
    [[ "$out" == *"frontmatter=complete"*"freshness=fresh"* ]] || ok=0
    _write_wiki_file "$f" "$(_fm_va "$pair" | sed 's/^verified_at: .*/verified_at: "2020-01-01"/')"
    out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --file "$f" 2>/dev/null) && ok=0
    [[ "$out" == *"frontmatter=complete"*"freshness=decayed"* ]] || ok=0
    _write_wiki_file "$f" "$(_fm_va "$pair" | sed 's/^verified_at: .*/verified_at: "soon"/')"
    out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --file "$f" 2>/dev/null) && ok=0
    [[ "$out" == *"freshness=decayed"* ]] || ok=0
    _write_wiki_file "$f" "$(_fm_va "related2: []")"
    out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --file "$f" 2>/dev/null) && ok=0
    [[ "$out" == *"frontmatter=incomplete:verified_against"* ]] || ok=0
  done
  _teardown
  [ "$ok" = "1" ]
}

# ── Navigation hints (app-knowledge-in-wiki 4.4) ──────────────────────────────

_days_ago() { date -u -d "-$1 days" +%Y-%m-%d 2>/dev/null || date -u -v-"$1"d +%Y-%m-%d; }

# app/navigation.md with a fresh, an old and an undated hint, a hint-like
# entry inside a fence, and errata (never hints). stale_after from $1.
_nav_file() {
  cat <<NAV
---
verified_at: "$(date -u +%Y-%m-%d)"
verified_against: {repo: "bom", sha: "$_sha_v2"}
stale_after: ${1:-90}
verified: machine-verified
---

# Navigation Hints — test

## Login
- **Path:** \`/login\`
- **Steps:**
  1. Click "Sign in" in the nav bar
- **Last verified:** $(_days_ago 5)
- **Learned from:** ABC-1

## Invoice List
- **Path:** \`/invoice\`
- **Steps:**
  1. Click "Billing", then "Invoices"
- **Last verified:** $(_days_ago 120)
- **Learned from:** ABC-2, ABC-7

## Audit Log
- **Path:** \`/admin/audits\`
- **Steps:**
  1. Click "Admin", then "Audits"
- **Learned from:** ABC-3

\`\`\`markdown
## Not A Hint
- **Last verified:** 2001-01-01
\`\`\`

## Errata

### ABC-9 — new hint: Payments
- **Path:** \`/payments\`
- **Date:** 2001-01-01
NAV
}

test_hints_decayed_and_undated_reported() {
  _setup
  _write_wiki_file "app/navigation.md" "$(_nav_file)"
  local out rc=0 ok=1
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file app/navigation.md) || rc=$?
  if grep -qE '^WIKI_CHECK_HINT\|app/navigation\.md\|area=Invoice List\|last_verified=[0-9-]{10}\|age_days=12[0-9]\|status=decayed$' <<<"$out" &&
    grep -qx 'WIKI_CHECK_HINT|app/navigation.md|area=Audit Log|last_verified=none|age_days=|status=undated' <<<"$out" &&
    ! grep -q 'area=Login' <<<"$out" && ! grep -q 'Not A Hint\|Payments\|area=Errata' <<<"$out" &&
    [ "$(grep -c '^WIKI_CHECK_HINT|' <<<"$out")" = "2" ] &&
    grep -q '|hints_decayed=1|hints_undated=1$' <<<"$out" &&
    grep -q '^WIKI_CHECK|app/navigation.md|.*|freshness=fresh$' <<<"$out" &&
    [ "$rc" -eq 1 ]; then
    ok=0
  else
    echo "$out" >&2
  fi
  _teardown
  [ "$ok" -eq 0 ]
}

test_hints_threshold_follows_stale_after() {
  # stale_after 200: the 120-day hint is inside the threshold.
  _setup
  _write_wiki_file "app/navigation.md" "$(_nav_file 200)"
  local out ok=1
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file app/navigation.md || true)
  if ! grep -q 'area=Invoice List' <<<"$out" && grep -q '|hints_decayed=0|hints_undated=1$' <<<"$out"; then ok=0; fi
  _teardown
  [ "$ok" -eq 0 ]
}

test_hints_threshold_env_override() {
  _setup
  _write_wiki_file "app/navigation.md" "$(_nav_file)"
  local out ok=1
  out=$(WIKI_CHECK_HINT_STALE_DAYS=3 bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file app/navigation.md || true)
  if grep -q 'area=Login|.*|status=decayed$' <<<"$out" && grep -q '|hints_decayed=2|hints_undated=1$' <<<"$out"; then ok=0; fi
  _teardown
  [ "$ok" -eq 0 ]
}

test_hints_all_fresh_is_clean() {
  # Only the fresh Login hint is left: no hint line, exit 0.
  _setup
  _write_wiki_file "app/navigation.md" "$(_nav_file | awk '/^## Invoice List/ { skip = 1 } /^## Errata/ { skip = 0 } !skip')"
  local out rc=0 ok=1
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file app/navigation.md) || rc=$?
  if ! grep -q '^WIKI_CHECK_HINT|' <<<"$out" && grep -q '|hints_decayed=0|hints_undated=0$' <<<"$out" && [ "$rc" -eq 0 ]; then
    ok=0
  else
    echo "$out" >&2
  fi
  _teardown
  [ "$ok" -eq 0 ]
}

test_hints_only_in_navigation_md() {
  # The same entries in another file are not hints.
  _setup
  _write_wiki_file "flows/nav-like.md" "$(_nav_file)"
  local out
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file flows/nav-like.md || true)
  _teardown
  ! grep -q '^WIKI_CHECK_HINT|' <<<"$out"
}

# ── #1025: stale_after as a date, unexpanded backtick globs, ADRs, empty pair ──

# _sa_run <stale_after value> — prints the WIKI_CHECK line for a file that is
# fresh by commits (verified today against HEAD) with that stale_after.
_sa_run() {
  _write_wiki_file "a.md" "$(_fm_complete_fresh | sed "s/^stale_after: .*/stale_after: $1/")"
  { bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md 2>/dev/null || true; } | grep '^WIKI_CHECK|' || true
}

# A date in stale_after expires the file once the date is past; a date still
# ahead does not; a value that is neither a number nor a date is incomplete.
test_stale_after_date_expires() {
  _setup
  local out ok=1
  out=$(_sa_run 2020-02-01)
  [[ "$out" == *"frontmatter=complete"*"freshness=decayed" ]] || ok=0
  out=$(_sa_run '"2020-02-01"')
  [[ "$out" == *"frontmatter=complete"*"freshness=decayed" ]] || ok=0
  out=$(_sa_run 2999-12-31)
  [[ "$out" == *"frontmatter=complete"*"freshness=fresh" ]] || ok=0
  out=$(_sa_run 30)
  [[ "$out" == *"frontmatter=complete"*"freshness=fresh" ]] || ok=0
  local bad
  for bad in soon 2020-13-45 2026-02-30 2020-1-1 -5; do
    out=$(_sa_run "$bad")
    [[ "$out" == *"frontmatter=incomplete:stale_after"*"freshness=decayed" ]] || ok=0
  done
  _teardown
  [ "$ok" = "1" ]
}

# A backticked `*` segment is text, not a file pattern: the result must not
# depend on the directory the script runs from.
test_backtick_glob_not_expanded() {
  _setup
  _write_wiki_file "a.md" "$(_fm_complete_fresh)
Error keys: \`app.upload.error.*\` and \`*\`.
"
  mkdir -p "$_ws/cwd"
  : >"$_ws/cwd/Unrelated-File"
  local out ok=1
  out=$(cd "$_ws/cwd" && bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file a.md 2>/dev/null) || true
  [[ "$out" == *"unknown_classes=0|"* ]] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# decisions/ follows the ADR schema (adr-check.sh covers it): a full scan
# leaves it out.
test_decisions_dir_skipped() {
  _setup
  _write_wiki_file "a.md" "$(_fm_complete_fresh)"
  _write_wiki_file "decisions/ADR-0001-x.md" '---
id: ADR-0001
status: proposed
date: 2026-09-11
---

# ADR-0001: x
'
  local out ok=1
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" 2>/dev/null) || ok=0
  [[ "$out" != *"decisions/"* ]] || ok=0
  [[ "$out" == *"WIKI_CHECK_SUMMARY|files=1|"* ]] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# The explicit empty pair means "no source repo" in any file, judged by age.
test_va_empty_pair_in_any_file() {
  _setup
  local out ok=1 pair='verified_against: {repo: "", sha: ""}'
  _write_wiki_file "tools/README.md" "$(_fm_va "$pair")"
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file tools/README.md 2>/dev/null) || ok=0
  [[ "$out" == *"frontmatter=complete"*"freshness=fresh"$'\n'* ]] || ok=0
  _write_wiki_file "tools/README.md" "$(_fm_va "$pair" | sed 's/^verified_at: .*/verified_at: 2020-01-01/')"
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --file tools/README.md 2>/dev/null) && ok=0
  [[ "$out" == *"frontmatter=complete"*"freshness=decayed"$'\n'* ]] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# workspace-claude-md: core/workspace.json is a person's settings file, not a
# page; it is never reported, even by --file. core/rules.md is a page.
test_core_workspace_json_skipped_rules_md_checked() {
  _setup
  _write_wiki_file "a.md" "$(_fm_complete_fresh)"
  _write_wiki_file "core/workspace.json" '{"fields": {}}'
  _write_wiki_file "core/rules.md" "$(_fm_complete_fresh)"
  local out ok=1 rc=0
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" 2>/dev/null) || rc=$?
  grep -q '^WIKI_CHECK|core/rules.md|' <<<"$out" || ok=0
  grep -q 'workspace.json' <<<"$out" && ok=0
  grep -q '|files=2|' <<<"$out" || ok=0
  rc=0
  out=$(bash "$CHECK" --wiki-root "$_ws/wiki" --repos-root "$_ws/repos" --file core/workspace.json 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || ok=0
  grep -q 'workspace.json' <<<"$out" && ok=0
  grep -q '|files=0|' <<<"$out" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# The core/workspace.json skip compares physical paths: a --file reached
# through another symlink route to the same wiki is skipped too.
test_core_workspace_json_skipped_through_symlink_route() {
  _setup
  _write_wiki_file "core/workspace.json" '{"fields": {}}'
  ln -s "$_ws/wiki" "$_ws/wikilink"
  local out ok=1 rc=0
  out=$(bash "$CHECK" --wiki-root "$_ws/wikilink" --file "$_ws/wiki/core/workspace.json" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || ok=0
  grep -q 'workspace.json' <<<"$out" && ok=0
  grep -q '|files=0|' <<<"$out" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── verified_against.repo found by its slug (no folder of that exact name) ────
# The repo value is compared as a slug (lower case, every other character a
# dash) with every git repo under --repos-root whose .git is at most three
# levels down, outside .ticket-auto/ and .verify-worktrees/.

_slug_sha1=""
_slug_sha2=""
_slug_repo() { # <path under repos/> — a git repo with two commits
  local r="$_ws/repos/$1"
  mkdir -p "$r"
  git init -q "$r"
  printf 'one\n' >"$r/a.txt"
  git -C "$r" add -A
  git -C "$r" -c user.email=t@t.com -c user.name=t commit -q -m one
  _slug_sha1=$(git -C "$r" rev-parse HEAD)
  printf 'two\n' >"$r/a.txt"
  git -C "$r" add -A
  git -C "$r" -c user.email=t@t.com -c user.name=t commit -q -m two
  _slug_sha2=$(git -C "$r" rev-parse HEAD)
}

test_va_repo_found_by_slug_in_a_group_folder() {
  _setup
  _slug_repo "group/My-Repo"
  local fresh behind none ok=0
  # At the repo's HEAD: fresh, which only a resolved repo can be.
  fresh=$(_va_run "verified_against: {repo: \"my_repo\", sha: \"$_slug_sha2\"}")
  # One commit behind with a churn limit of 1: decayed by that repo's own
  # history. A repo that is not found is stale, never decayed here.
  behind=$(_va_run "verified_against: {repo: \"my_repo\", sha: \"$_slug_sha1\"}" WIKI_CHECK_DECAY_COMMIT_LIMIT=1)
  # No repo with that slug: not resolved, so stale.
  none=$(_va_run "verified_against: {repo: \"other_repo\", sha: \"$_slug_sha2\"}" WIKI_CHECK_DECAY_COMMIT_LIMIT=1)
  [[ "$fresh" == *"frontmatter=complete"* && "$fresh" == *"freshness=fresh"* ]] || ok=1
  [[ "$behind" == *"frontmatter=complete"* && "$behind" == *"freshness=decayed"* ]] || ok=1
  [[ "$none" == *"frontmatter=complete"* && "$none" == *"freshness=stale"* ]] || ok=1
  [ "$ok" -eq 0 ] || printf '%s\n' "fresh: $fresh" "behind: $behind" "none: $none" >&2
  _teardown
  [ "$ok" -eq 0 ]
}

test_va_repo_slug_search_bounds() {
  _setup
  local deep scratch verify ok=0
  # .git four levels down is outside the search.
  _slug_repo "a/b/Deep-Repo"
  deep=$(_va_run "verified_against: {repo: \"deep_repo\", sha: \"$_slug_sha2\"}")
  # A checkout under .ticket-auto/ or .verify-worktrees/ is never the repo.
  _slug_repo ".ticket-auto/Scratch-Repo"
  scratch=$(_va_run "verified_against: {repo: \"scratch_repo\", sha: \"$_slug_sha2\"}")
  _slug_repo ".verify-worktrees/Verify-Repo"
  verify=$(_va_run "verified_against: {repo: \"verify_repo\", sha: \"$_slug_sha2\"}")
  [[ "$deep" == *"freshness=stale"* ]] || ok=1
  [[ "$scratch" == *"freshness=stale"* ]] || ok=1
  [[ "$verify" == *"freshness=stale"* ]] || ok=1
  [ "$ok" -eq 0 ] || printf '%s\n' "deep: $deep" "scratch: $scratch" "verify: $verify" >&2
  _teardown
  [ "$ok" -eq 0 ]
}

# ── Runner ───────────────────────────────────────────────────────────────────

for t in test_complete_frontmatter_fresh test_stale_after_one_commit \
  test_decayed_by_age test_no_frontmatter_is_incomplete_and_decayed \
  test_broken_related_link_detected test_related_link_that_exists_not_flagged \
  test_unknown_class_flagged test_known_class_not_flagged \
  test_no_repos_root_skips_class_check test_index_md_excluded_from_full_scan \
  test_exit_code_zero_when_clean test_exit_code_nonzero_when_issues_found \
  test_missing_wiki_root_errors test_changed_only_scopes_to_git_status \
  test_class_only_in_worktree_trees_is_unknown \
  test_class_budget_exhausted_skips_not_unknown \
  test_class_grep_hang_is_time_bounded \
  test_va_block_repo_sha_is_complete \
  test_va_multiline_map_is_complete_and_fresh \
  test_va_inline_flow_map_is_complete \
  test_va_map_worst_entry_wins_stale \
  test_va_map_worst_entry_wins_decayed \
  test_va_map_unresolvable_repo_is_stale \
  test_va_map_bad_sha_is_incomplete \
  test_va_empty_block_is_incomplete \
  test_va_empty_pair_only_for_scaffolded_files \
  test_hints_decayed_and_undated_reported \
  test_hints_threshold_follows_stale_after \
  test_hints_threshold_env_override \
  test_hints_all_fresh_is_clean \
  test_hints_only_in_navigation_md \
  test_stale_after_date_expires test_backtick_glob_not_expanded \
  test_decisions_dir_skipped test_va_empty_pair_in_any_file \
  test_core_workspace_json_skipped_rules_md_checked \
  test_core_workspace_json_skipped_through_symlink_route \
  test_va_repo_found_by_slug_in_a_group_folder \
  test_va_repo_slug_search_bounds; do
  if "$t"; then
    _pass "$t"
  else
    _fail "$t"
  fi
done

echo ""
echo "=== test-wiki-check.sh: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
