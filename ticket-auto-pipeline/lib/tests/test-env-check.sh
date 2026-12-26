#!/usr/bin/env bash
# test-env-check.sh — unit tests for lib/env-check.sh
# Targets env-check.sh directly (validate-env.sh is just a thin wrapper).
# Usage: bash test-env-check.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

# env-check asks before writing the log-dir anchor when stdin is a terminal;
# a test run must never block on that prompt.
exec </dev/null

# Speed + hermeticity. Validate mode probes api.github.com with the PAT. Shim
# curl to fail fast, the way the probe behaves offline and in CI. No assertion
# reads that result except the PAT tests below, each against its own fake curl.
_TEST_SCRATCH=$(mktemp -d)
trap 'rm -rf "$_TEST_SCRATCH"' EXIT
mkdir -p "$_TEST_SCRATCH/bin"
printf '#!/bin/sh\nexit 7\n' >"$_TEST_SCRATCH/bin/curl"
chmod +x "$_TEST_SCRATCH/bin/curl"
export PATH="$_TEST_SCRATCH/bin:$PATH"
# The Linear label check calls the API whenever LINEAR_API_KEY is set; only the
# label tests below turn it on, each against its own fake curl.
export ENV_CHECK_SKIP_LINEAR=1
# The skill-shadow check reads ~/.claude/skills; point it at an empty dir so
# the developer's own skills never change a result.
export ENV_CHECK_USER_SKILLS_DIR="$_TEST_SCRATCH/userskills"
mkdir -p "$ENV_CHECK_USER_SKILLS_DIR"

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

# Create a minimal valid project dir with CLAUDE.md and settings.json
_mk_project_dir() {
  local dir="$1"
  mkdir -p "$dir/.claude"
  cat >"$dir/CLAUDE.md" <<'EOF'
REPOS_ROOT=/tmp/test-repos
LOCAL_URL=http://localhost:3000
UAT_URL=http://uat.example.com
EOF
  cat >"$dir/.claude/settings.json" <<'EOF'
{
  "hooks": {
    "SubagentStart": [{"hooks": [{"command": "token-tracker-start.sh"}]}],
    "SubagentStop":  [{"hooks": [{"command": "token-tracker.sh"}]}]
  },
  "permissions": {
    "allow": [
      "Bash(source /home/user/.claude/skills/lib/spawn-helper.sh *)",
      "Bash(source /home/user/.claude/skills/lib/heartbeat.sh *)",
      "Write(/tmp/test-repos/logs/**)"
    ]
  }
}
EOF
}

# ── validate mode tests ───────────────────────────────────────────────────────

test_validate_passes_all_required() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local exit_code=0
  (LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir") >/dev/null 2>&1 || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 0 ]
}

test_validate_fails_missing_linear_key() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local exit_code=0
  (
    unset LINEAR_API_KEY
    GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir"
  ) >/dev/null 2>&1 || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -ne 0 ]
}

test_validate_fails_missing_github_token() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local exit_code=0
  (
    unset GITHUB_PERSONAL_ACCESS_TOKEN
    LINEAR_API_KEY=test \
      bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir"
  ) >/dev/null 2>&1 || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -ne 0 ]
}

test_validate_warns_missing_optional() {
  # SLACK_CHANNEL absent — should warn but still exit 0
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  # No SLACK_CHANNEL in CLAUDE.md (default _mk_project_dir doesn't add it)
  local exit_code=0
  (LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir") >/dev/null 2>&1 || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 0 ]
}

# ── full mode tests ───────────────────────────────────────────────────────────

test_full_mode_emits_begin_end_sentinels() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local output
  output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  rm -rf "$tmpdir"
  grep -q -e '---BEGIN_VARS---' <<<"$output" && grep -q -e '---END_VARS---' <<<"$output"
}

# GitHub #578 follow-up: full mode's VAR table is shown to the operator and
# lands in transcripts — a secret must appear masked, never in full.
test_full_mode_masks_secrets() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  output=$(LINEAR_API_KEY=lin_api_SECRETVALUE578abcd \
    GITHUB_PERSONAL_ACCESS_TOKEN=ghp_SECRETVALUE578wxyz \
    ANTHROPIC_AUTH_TOKEN=sk-SECRETVALUE578mnop \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  rm -rf "$tmpdir"
  ! grep -q 'SECRETVALUE578' <<<"$output" || return 1
  grep -q '^LINEAR_API_KEY|ok|\*\*\*\*abcd|' <<<"$output"
}

test_full_mode_rowcount_matches_var_lines() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local output
  output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  rm -rf "$tmpdir"

  local rowcount
  rowcount=$(echo "$output" | grep '^ROWCOUNT=' | sed 's/ROWCOUNT=//')
  local var_count
  var_count=$(echo "$output" |
    awk '/---BEGIN_VARS---/{p=1;next}/---END_VARS---/{p=0}p' |
    grep -v '^NAME|' |
    grep -v '^ROWCOUNT=' |
    grep -c '|' || true)

  [ -n "$rowcount" ] && [ "$rowcount" -eq "$var_count" ]
}

test_full_mode_gh_token_derived() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local output
  output=$(
    unset GH_TOKEN 2>/dev/null || true
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true
  )
  rm -rf "$tmpdir"
  echo "$output" | grep 'GH_TOKEN' | grep -q 'auto'
}

test_full_mode_local_url_env_priority() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local output
  output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test LOCAL_URL=http://env-priority.test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  rm -rf "$tmpdir"
  echo "$output" | grep 'LOCAL_URL' | grep -q 'http://env-priority.test'
}

test_full_mode_linear_key_in_dotenv() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  echo 'LINEAR_API_KEY=my-dotenv-key' >"$tmpdir/.env"
  local output
  output=$(
    unset LINEAR_API_KEY
    GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true
  )
  rm -rf "$tmpdir"
  echo "$output" | grep 'LINEAR_API_KEY' | grep -q 'auto|(in .env)|.env|key found in project .env'
}

test_full_mode_ticket_autonomy_warn() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local output
  output=$(
    unset TICKET_AUTONOMY 2>/dev/null || true
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true
  )
  rm -rf "$tmpdir"
  echo "$output" | grep 'TICKET_AUTONOMY' | grep -q 'warn'
}

# ── backticked CLAUDE.md fields (#417) ───────────────────────────────────────
# A project CLAUDE.md documents its fields as `KEY` = value. Validate mode used
# to anchor on a bare ^REPOS_ROOT and report a false MISS for that form, while
# report mode (and the runtime preamble) read it fine. Every mode must agree.

_mk_backticked_project_dir() {
  local dir="$1"
  _mk_project_dir "$dir"
  cat >"$dir/CLAUDE.md" <<'EOF'
`REPOS_ROOT` = /tmp/test-repos-backticked
`LOCAL_URL` = `http://localhost:4000`
`UAT_URL`: http://uat.example.com
`BE_TEST_CMD` = mvn -q test
EOF
}

test_validate_reads_backticked_repos_root() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_backticked_project_dir "$tmpdir"
  output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir" 2>&1 || true)
  rm -rf "$tmpdir"
  grep -q 'REPOS_ROOT (/tmp/test-repos-backticked)' <<<"$output" &&
    ! echo "$output" | grep 'REPOS_ROOT' | grep -q 'MISS'
}

test_validate_reads_backticked_local_url() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_backticked_project_dir "$tmpdir"
  output=$(
    unset LOCAL_URL
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir" 2>&1 || true
  )
  rm -rf "$tmpdir"
  grep -q 'LOCAL_URL (http://localhost:4000)' <<<"$output"
}

test_validate_passes_backticked_project() {
  local tmpdir exit_code=0
  tmpdir=$(mktemp -d)
  _mk_backticked_project_dir "$tmpdir"
  (
    unset LOCAL_URL UAT_URL
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir"
  ) >/dev/null 2>&1 || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 0 ]
}

test_full_mode_reads_backticked_fields() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_backticked_project_dir "$tmpdir"
  output=$(
    unset LOCAL_URL UAT_URL
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true
  )
  rm -rf "$tmpdir"
  grep -q '^REPOS_ROOT|ok|/tmp/test-repos-backticked|' <<<"$output" &&
    grep -q '^LOCAL_URL|ok|http://localhost:4000|' <<<"$output" &&
    grep -q '^UAT_URL|ok|http://uat.example.com|' <<<"$output"
}

# The shared reader the preamble (runtime) and env-check (diagnostic) both
# call: backticks on either side, values with spaces, absent key -> rc 1.
test_claude_md_field_grammar() {
  local tmpdir rc=0 got
  tmpdir=$(mktemp -d)
  _mk_backticked_project_dir "$tmpdir"
  got=$(
    source "$LIB_DIR/claude-md-field.sh"
    printf '%s|' "$(claude_md_field "$tmpdir/CLAUDE.md" REPOS_ROOT)" \
      "$(claude_md_field "$tmpdir/CLAUDE.md" LOCAL_URL)" \
      "$(claude_md_field "$tmpdir/CLAUDE.md" UAT_URL)" \
      "$(claude_md_field "$tmpdir/CLAUDE.md" BE_TEST_CMD)"
    claude_md_field "$tmpdir/CLAUDE.md" NOT_DECLARED >/dev/null && exit 9
    exit 0
  ) || rc=$?
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] &&
    [ "$got" = "/tmp/test-repos-backticked|http://localhost:4000|http://uat.example.com|mvn -q test|" ]
}

# resolve_uat_url reads the same grammar and no looser one: UAT_URL= in the
# middle of a line is text, not a setting.
_uat_of() { # <CLAUDE.md text, printf format> -> "<value>|<rc>"
  local tmpdir out rc=0
  tmpdir=$(mktemp -d)
  # shellcheck disable=SC2059
  printf -- "$1" >"$tmpdir/CLAUDE.md"
  out=$(
    unset UAT_URL
    source "$LIB_DIR/linear-api.sh"
    resolve_uat_url "$tmpdir"
  ) || rc=$?
  rm -rf "$tmpdir"
  printf '%s|%s' "$out" "$rc"
}

test_uat_url_inside_a_line_is_no_setting() {
  local text got ok=1
  for text in \
    'For the demo see UAT_URL=https://x.example and more.\n' \
    'see `UAT_URL: https://x.example`\n' \
    '- UAT_URL: https://x.example\n' \
    '  UAT_URL=https://x.example\n' \
    'export UAT_URL=https://x.example\n' \
    'MY_UAT_URL=https://x.example\n'; do
    got=$(_uat_of "$text")
    [ "$got" = "|1" ] || {
      echo "  '$text' gave '$got'"
      ok=0
    }
  done
  # A planted sentence does not hide or replace the real line.
  got=$(_uat_of 'see UAT_URL=https://x.example\n\nUAT_URL: https://uat.example.com\n')
  [ "$got" = "https://uat.example.com|0" ] || ok=0
  [ "$ok" = 1 ]
}

# Every form this repository documents for the field.
test_uat_url_documented_forms_are_read() {
  local text got ok=1
  for text in \
    'UAT_URL: https://uat.example.com\n' \
    'UAT_URL = https://uat.example.com\n' \
    'UAT_URL=https://uat.example.com\n' \
    '`UAT_URL` = `https://uat.example.com`\n' \
    '`UAT_URL`: https://uat.example.com\n' \
    '```yaml\nUAT_URL: https://uat.example.com\n```\n'; do
    got=$(_uat_of "$text")
    [ "$got" = "https://uat.example.com|0" ] || {
      echo "  '$text' gave '$got'"
      ok=0
    }
  done
  [ "$ok" = 1 ]
}

test_uat_url_in_prose_is_missing_in_both_modes() {
  local tmpdir full validate
  tmpdir=$(mktemp -d)
  _mk_backticked_project_dir "$tmpdir"
  sed -i 's/^`UAT_URL`.*/For the demo see UAT_URL=https:\/\/x.example here./' "$tmpdir/CLAUDE.md"
  full=$(unset UAT_URL && LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  validate=$(unset UAT_URL && LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir" 2>&1 || true)
  rm -rf "$tmpdir"
  grep -q '^UAT_URL|missing|' <<<"$full" && ! grep -q 'x\.example' <<<"$full$validate" &&
    grep 'UAT_URL' <<<"$validate" | grep -q 'required by ticket-verify'
}

# ── argument parsing edge cases ───────────────────────────────────────────────

_validate_output() {
  LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$1" 2>&1 || true
}

test_validate_warns_unwired_env_start() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  printf '#!/usr/bin/env bash\nAPP_DIR="$REPOS_ROOT/app"\n' >"$tmpdir/env-start.sh"
  output=$(_validate_output "$tmpdir")
  rm -rf "$tmpdir"
  echo "$output" | grep 'env-start.sh' | grep -q 'warn.*VERIFY_SERVED_WRONG_WORKTREE'
}

test_validate_passes_wired_env_start() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  printf '#!/usr/bin/env bash\nAPP_DIR="${VERIFY_REPO_PATH_APP:-$REPOS_ROOT/app}"\n' >"$tmpdir/env-start.sh"
  output=$(_validate_output "$tmpdir")
  rm -rf "$tmpdir"
  grep -q 'ok.*env-start.sh reads VERIFY_REPO_PATH_' <<<"$output"
}

# GitHub #772: a missing env-start.sh used to be silent here and surfaced only
# as verify-env-up.sh's exit 127 mid-run. A warning, never a failure.
test_validate_warns_missing_env_start() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  output=$(_validate_output "$tmpdir")
  rm -rf "$tmpdir"
  grep -q 'warn.*VERIFY_ENV_START.*env-start.sh not found' <<<"$output" &&
    ! grep -q 'MISS.*env-start' <<<"$output"
}

test_validate_verify_served_ports() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  echo 'VERIFY_SERVED_PORTS = 8080, http://localhost:9000' >>"$tmpdir/CLAUDE.md"
  output=$(_validate_output "$tmpdir")
  grep -q 'ok.*VERIFY_SERVED_PORTS (8080, http://localhost:9000)' <<<"$output" || {
    rm -rf "$tmpdir"
    return 1
  }
  _mk_project_dir "$tmpdir"
  echo 'VERIFY_SERVED_PORTS = 8080 nope' >>"$tmpdir/CLAUDE.md"
  output=$(_validate_output "$tmpdir")
  rm -rf "$tmpdir"
  echo "$output" | grep 'VERIFY_SERVED_PORTS' | grep -q 'warn.*nope'
}

# plugin-repo-split 2.1: validate mode never searches the machine for another
# project's lock file and never deletes one.
test_validate_deletes_no_lock_file() {
  local tmpdir output lock
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  lock="$tmpdir/some-registry/repo/jgit/config.lock"
  mkdir -p "$(dirname "$lock")"
  : >"$lock"
  touch -d '2 hours ago' "$lock"
  output=$(_validate_output "$tmpdir")
  local kept=1
  [ -e "$lock" ] && kept=0
  rm -rf "$tmpdir"
  [ "$kept" -eq 0 ] && ! grep -qi 'jgit' <<<"$output" &&
    ! grep -Eq 'find +"?(\$\{[A-Z_]+:-)?/"?\}? ' "$LIB_DIR/env-check.sh"
}

# plugin-repo-split 2.3: the token check reads the user endpoint's answer and
# names no organisation. $1 = the header text the fake curl prints.
_pat_output() {
  local headers="$1" tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  mkdir -p "$tmpdir/bin"
  {
    echo '#!/bin/sh'
    echo 'cat >/dev/null'
    echo 'printf "%s\n" "$*" >>"$(dirname "$0")/calls"'
    # The header text is the fake's printf format, so its \r\n are line ends.
    printf "printf '%s'\n" "$headers"
  } >"$tmpdir/bin/curl"
  chmod +x "$tmpdir/bin/curl"
  output=$(PATH="$tmpdir/bin:$PATH" _validate_output "$tmpdir")
  printf '%s\n' "$output"
  printf 'CALLS: %s\n' "$(tr '\n' ' ' <"$tmpdir/bin/calls" 2>/dev/null)"
  rm -rf "$tmpdir"
}

test_pat_classic_with_repo_scope_passes() {
  local out
  out=$(_pat_output 'HTTP/2 200 \r\nX-OAuth-Scopes: read:org, repo, workflow\r\n')
  grep -q 'GitHub PAT (authenticated, repo scope confirmed)' <<<"$out"
}

test_pat_classic_without_repo_scope_warns() {
  local out
  out=$(_pat_output 'HTTP/2 200 \r\nx-oauth-scopes: read:org, public_repo\r\n')
  grep -q "GitHub PAT (authenticated, but the token has no 'repo' scope" <<<"$out" &&
    ! grep -q 'repo scope confirmed' <<<"$out"
}

test_pat_fine_grained_is_not_called_confirmed() {
  local out
  out=$(_pat_output 'HTTP/2 200 \r\ncontent-type: application/json\r\n')
  grep -q 'GitHub PAT (authenticated; a fine-grained token' <<<"$out" &&
    ! grep -q 'repo scope confirmed' <<<"$out"
}

test_pat_refused_token_warns() {
  local out
  out=$(_pat_output 'HTTP/2 401 \r\n')
  grep -q 'GitHub PAT (GitHub refused the token: HTTP 401' <<<"$out"
}

test_pat_unreachable_api_warns() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  output=$(_validate_output "$tmpdir")
  rm -rf "$tmpdir"
  grep -q 'GitHub PAT (scope validation unavailable' <<<"$output"
}

test_pat_check_names_no_organisation() {
  local out
  out=$(_pat_output 'HTTP/2 200 \r\nX-OAuth-Scopes: repo\r\n')
  grep -q 'CALLS: .*https://api.github.com/user ' <<<"$out" &&
    ! grep -q 'CALLS: .*/orgs/' <<<"$out" &&
    ! grep -q 'api.github.com/orgs/' "$LIB_DIR/env-check.sh"
}

test_unknown_mode_exits_1() {
  local exit_code=0
  bash "$LIB_DIR/env-check.sh" --mode=garbage >/dev/null 2>&1 || exit_code=$?
  # Migration to error-handler.sh: E_ENV=12
  [ "$exit_code" -eq 12 ]
}

test_summary_file_flag_writes_to_path() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  local summary_file="$tmpdir/summary.txt"
  local stdout_output
  stdout_output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full --summary-file="$summary_file" "$tmpdir" 2>/dev/null || true)
  local ok=0
  [ -f "$summary_file" ] && grep -q "Summary written to" <<<"$stdout_output" || ok=1
  rm -rf "$tmpdir"
  [ "$ok" -eq 0 ]
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"

# ── Linear board labels ──────────────────────────────────────────────────────

# Fake curl answering the three Linear calls the label check makes. The team
# has needs-info (as "Needs-Info", to prove the case-insensitive match) and
# reviewed. Each created label name is appended to <dir>/mutations.
_mk_fake_linear() {
  local dir="$1"
  mkdir -p "$dir/bin"
  : >"$dir/mutations"
  {
    echo '#!/usr/bin/env bash'
    echo "MUT='$dir/mutations'"
    cat <<'CURL'
cat >/dev/null
payload=""
while [ $# -gt 0 ]; do
  [ "$1" = "-d" ] && payload="$2"
  shift
done
case "$payload" in
*issueLabelCreate*)
  name=$(printf '%s' "$payload" | jq -r '.variables.input.name')
  echo "$name" >>"$MUT"
  printf '{"data":{"issueLabelCreate":{"success":true,"issueLabel":{"id":"new-%s","name":"%s"}}}}\n200' "$name" "$name"
  ;;
*"teams("*)
  printf '{"data":{"teams":{"nodes":[{"id":"11111111-1111-1111-1111-111111111111","key":"SUN","name":"Sun"}]}}}\n200'
  ;;
*"team("*)
  printf '{"data":{"team":{"id":"t","name":"Sun","states":{"nodes":[]},"labels":{"nodes":[{"id":"L1","name":"Needs-Info","parent":null},{"id":"L4","name":"reviewed","parent":null}],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}\n200'
  ;;
*) printf '{}\n500' ;;
esac
CURL
  } >"$dir/bin/curl"
  chmod +x "$dir/bin/curl"
}

_label_env_check() {
  local tmpdir="$1"
  shift
  PATH="$tmpdir/fake/bin:$PATH" ENV_CHECK_SKIP_LINEAR= LINEAR_RETRY_DELAYS="0 0 0" \
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" "$@" 2>/dev/null || true
}

test_full_mode_reports_missing_labels() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _mk_fake_linear "$tmpdir/fake"
  output=$(_label_env_check "$tmpdir")
  {
    grep -q '^LINEAR_TEAM|ok|11111111-1111-1111-1111-111111111111|' <<<"$output" &&
      grep -q '^label:needs-info|ok|L1|' <<<"$output" &&
      grep -q '^label:reviewed|ok|L4|' <<<"$output" &&
      grep -q '^label:needs-adr|missing||' <<<"$output" &&
      grep -q '^label:rejected|missing||' <<<"$output" &&
      [ ! -s "$tmpdir/fake/mutations" ]
  } || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_full_mode_create_labels_creates_only_missing() {
  local tmpdir output rc=0 cache
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _mk_fake_linear "$tmpdir/fake"
  mkdir -p "$tmpdir/logs"
  cache="$tmpdir/logs/.linear-team-11111111-1111-1111-1111-111111111111.json"
  echo '{}' >"$cache"
  output=$(FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" _label_env_check "$tmpdir" --create-labels)
  {
    grep -q '^label:needs-adr|ok|new-needs-adr|Linear|created by --create-labels' <<<"$output" &&
      grep -q '^label:rejected|ok|new-rejected|' <<<"$output" &&
      grep -q '^label:needs-info|ok|L1|' <<<"$output" &&
      [ "$(sort "$tmpdir/fake/mutations" | tr '\n' ' ')" = "needs-adr rejected " ] &&
      [ ! -e "$cache" ]
  } || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_full_mode_labels_skipped_without_key() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _mk_fake_linear "$tmpdir/fake"
  output=$(
    unset LINEAR_API_KEY
    PATH="$tmpdir/fake/bin:$PATH" ENV_CHECK_SKIP_LINEAR= HOME="$tmpdir" GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" --create-labels 2>/dev/null || true
  )
  { ! grep -q '^label:\|^LINEAR_TEAM|' <<<"$output" && [ ! -s "$tmpdir/fake/mutations" ]; } || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_full_mode_labels_unknown_team_warns() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _mk_fake_linear "$tmpdir/fake"
  output=$(LINEAR_TEAM_ID=NOPE _label_env_check "$tmpdir" --create-labels)
  {
    grep -q '^LINEAR_TEAM|warn|NOPE|' <<<"$output" &&
      ! grep -q '^label:' <<<"$output" &&
      [ ! -s "$tmpdir/fake/mutations" ]
  } || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_full_mode_labels_team_by_key() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _mk_fake_linear "$tmpdir/fake"
  output=$(LINEAR_TEAM_ID=sun _label_env_check "$tmpdir")
  grep -q '^LINEAR_TEAM|ok|11111111-1111-1111-1111-111111111111|settings.local.json|' <<<"$output" || rc=1
  rm -rf "$tmpdir"
  return $rc
}

# ── Skill shadowing and plugin-registered hooks ─────────────────────────────

test_full_mode_reports_shadowing_skill() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  mkdir -p "$tmpdir/userskills/ticket-auto"
  printf -- '---\nname: ticket-auto\n---\nold\n' >"$tmpdir/userskills/ticket-auto/SKILL.md"
  output=$(ENV_CHECK_USER_SKILLS_DIR="$tmpdir/userskills" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  grep -q "^SKILL_SHADOW:ticket-auto|missing|$tmpdir/userskills/ticket-auto/SKILL.md|" <<<"$output" || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_full_mode_shadow_ok_when_clean() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  grep -q '^SKILL_SHADOW|ok|none|' <<<"$output" || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_validate_fails_on_shadowing_skill() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  mkdir -p "$tmpdir/.claude/skills/ticket-verify"
  printf -- '---\nname: ticket-verify\n---\nold\n' >"$tmpdir/.claude/skills/ticket-verify/SKILL.md"
  output=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir" 2>&1) && rc=1
  grep -q "SKILL.md shadows plugin skill 'ticket-verify'" <<<"$output" || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_hooks_ok_when_plugin_registers_them() {
  local tmpdir output rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  # No token-tracker hooks in any settings.json: the plugin's own plugin.json
  # registers them, so this is not a missing hook.
  echo '{"permissions":{"allow":[]}}' >"$tmpdir/.claude/settings.json"
  output=$(HOME="$tmpdir" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  grep -q '^HOOKS_CONFIGURED|ok|SubagentStart + SubagentStop|plugin.json|registered by the plugin' <<<"$output" || rc=1
  rm -rf "$tmpdir"
  return $rc
}

# Shared scripts older than the installed plugin (lib/lib-sync-check.sh): a
# LIB_SYNC warn row with the fix, never an issue; no row with no install.
test_full_mode_reports_stale_shared_scripts() {
  local tmpdir output rc=0 cache v
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  cache="$tmpdir/.claude/plugins/cache/mkt/ticket-auto-pipeline"
  for v in 0.1.0 0.2.0; do
    mkdir -p "$cache/$v/hooks" "$cache/$v/lib"
    # A hook that follows the sync contract (the check looks for the call).
    echo 'exit 0 # sync_contract_finish' >"$cache/$v/hooks/lib-sync.sh"
  done
  mkdir -p "$tmpdir/.claude/skills/lib"
  output=$(HOME="$tmpdir" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  if grep -q '^LIB_SYNC|' <<<"$output"; then rc=1; fi
  printf '{"plugins":{"ticket-auto-pipeline@mkt":[{"installPath": "%s"}]}}\n' "$cache/0.2.0" \
    >"$tmpdir/.claude/plugins/installed_plugins.json"
  printf '{"plugin":"ticket-auto-pipeline","version":"0.1.0","root":"%s","files":[]}\n' "$cache/0.1.0" \
    >"$tmpdir/.claude/skills/lib/.sync-ticket-auto-pipeline.json"
  output=$(HOME="$tmpdir" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  grep -q '^LIB_SYNC|warn|ticket-auto-pipeline 0.1.0|~/.claude/skills/lib|stale: 0.2.0 is installed — start a new session, or run the pipeline once: it re-syncs itself' <<<"$output" || rc=1
  [ "$(grep -c '^LIB_SYNC|' <<<"$output")" = "1" ] || rc=1
  # Validate mode says the same, as a warning and never a failure.
  output=$(HOME="$tmpdir" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$tmpdir" 2>&1 || true)
  grep -q 'shared scripts in ~/.claude/skills/lib (ticket-auto-pipeline 0.1.0)' <<<"$output" || rc=1
  printf '{"plugin":"ticket-auto-pipeline","version":"0.2.0","root":"%s","files":[]}\n' "$cache/0.2.0" \
    >"$tmpdir/.claude/skills/lib/.sync-ticket-auto-pipeline.json"
  output=$(HOME="$tmpdir" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  grep -q '^LIB_SYNC|ok|ticket-auto-pipeline 0.2.0|' <<<"$output" || rc=1
  # One row per installed plugin: fleet-controller in sync, ticket-planner
  # stale, grill-me not installed (no row).
  local p pc
  for p in fleet-controller ticket-planner; do
    pc="$tmpdir/.claude/plugins/cache/mkt/$p"
    mkdir -p "$pc/1.0.0/hooks" "$pc/1.1.0/hooks"
    echo 'exit 0 # sync_contract_finish' >"$pc/1.0.0/hooks/lib-sync.sh"
    echo 'exit 0 # sync_contract_finish' >"$pc/1.1.0/hooks/lib-sync.sh"
    cp "$pc/1.1.0/hooks/lib-sync.sh" "$pc/1.1.0/hooks/planner-lib-sync.sh"
  done
  printf '{"plugins":{"ticket-auto-pipeline@mkt":[{"installPath": "%s"}],"fleet-controller@mkt":[{"installPath": "%s"}],"ticket-planner@mkt":[{"installPath": "%s"}]}}\n' \
    "$cache/0.2.0" "$tmpdir/.claude/plugins/cache/mkt/fleet-controller/1.1.0" \
    "$tmpdir/.claude/plugins/cache/mkt/ticket-planner/1.1.0" >"$tmpdir/.claude/plugins/installed_plugins.json"
  printf '{"plugin":"fleet-controller","version":"1.1.0","root":"%s","files":[]}\n' \
    "$tmpdir/.claude/plugins/cache/mkt/fleet-controller/1.1.0" >"$tmpdir/.claude/skills/lib/.sync-fleet-controller.json"
  printf '{"plugin":"ticket-planner","version":"1.0.0","root":"%s","files":[]}\n' \
    "$tmpdir/.claude/plugins/cache/mkt/ticket-planner/1.0.0" >"$tmpdir/.claude/skills/lib/.sync-ticket-planner.json"
  output=$(HOME="$tmpdir" LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=full "$tmpdir" 2>/dev/null || true)
  grep -q '^LIB_SYNC|ok|ticket-auto-pipeline 0.2.0|' <<<"$output" || rc=1
  grep -q '^LIB_SYNC|ok|fleet-controller 1.1.0|' <<<"$output" || rc=1
  grep -q '^LIB_SYNC|warn|ticket-planner 1.0.0|~/.claude/skills/lib|stale: 1.1.0 is installed' <<<"$output" || rc=1
  [ "$(grep -c '^LIB_SYNC|' <<<"$output")" = "3" ] || rc=1
  # A stale row is never an issue.
  if grep '^LIB_SYNC|' <<<"$output" | grep -q '|missing|\||fail|'; then rc=1; fi
  rm -rf "$tmpdir"
  return $rc
}

# Issue #763: env-check names the tickets-root layout and says when it is
# the unsupported one (a tickets root inside another repo's work tree).
_layout_row() { # project-dir -> the TICKETS_LAYOUT row
  (LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" "$1" </dev/null 2>/dev/null || true) | grep '^TICKETS_LAYOUT|' || true
}

test_full_mode_reports_tickets_layout() {
  local d ok=1
  d=$(mktemp -d)
  mkdir -p "$d/plain" "$d/own" "$d/outer/tickets"
  _mk_project_dir "$d/plain"
  _mk_project_dir "$d/own"
  _mk_project_dir "$d/outer/tickets"
  git init -q "$d/own"
  git init -q "$d/outer"
  [[ "$(_layout_row "$d/plain")" == "TICKETS_LAYOUT|ok|plain directory|"*"|supported"* ]] || ok=0
  [[ "$(_layout_row "$d/own")" == "TICKETS_LAYOUT|ok|git repo|"*"|supported"* ]] || ok=0
  [[ "$(_layout_row "$d/outer/tickets")" == "TICKETS_LAYOUT|warn|inside another git repo|"*"|UNSUPPORTED"* ]] || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_validate_reports_tickets_layout() {
  local d out rc=0 ok=1
  d=$(mktemp -d)
  mkdir -p "$d/outer/tickets"
  _mk_project_dir "$d/outer/tickets"
  git init -q "$d/outer"
  out=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$d/outer/tickets" 2>&1) || rc=$?
  # Reported, never a failure.
  [ "$rc" -eq 0 ] && grep -q 'tickets root: inside another git repo.*UNSUPPORTED' <<<"$out" || ok=0
  rm -rf "$d/outer/.git"
  out=$(LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
    bash "$LIB_DIR/env-check.sh" --mode=validate "$d/outer/tickets" 2>&1) || true
  grep -q 'tickets root: plain directory' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# review-finding-rule: the PR_REVIEW_FIX_SEVERITY row. Absent when the field
# is unset, `info` for a valid value, `warn` for an invalid one, never an
# issue, in both modes.
_fix_sev_run() { # mode project-dir -> env-check output, then a last line RC=<n>
  local rc=0
  (
    unset PR_REVIEW_FIX_SEVERITY REPOS_ROOT
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test \
      bash "$LIB_DIR/env-check.sh" --mode="$1" "$2" </dev/null 2>/dev/null
  ) || rc=$?
  echo "RC=$rc"
}

# The settings rows read with the real REPOS_ROOT (workspace-claude-md): a
# project whose CLAUDE.md names its own folder as REPOS_ROOT reads its own
# fields, as every row did before.
_own_repos_root() { sed -i "s|^REPOS_ROOT=.*|REPOS_ROOT=$1|" "$1/CLAUDE.md"; }

test_fix_severity_row_absent_when_unset() {
  local d ok=1
  d=$(mktemp -d)
  _mk_project_dir "$d"
  ! _fix_sev_run full "$d" | grep -q 'PR_REVIEW_FIX_SEVERITY' || ok=0
  ! _fix_sev_run validate "$d" | grep -q 'PR_REVIEW_FIX_SEVERITY' || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_fix_severity_row_info_when_valid() {
  local d out rc_full rc_validate ok=1
  d=$(mktemp -d)
  _mk_project_dir "$d"
  _own_repos_root "$d"
  rc_full=$(_fix_sev_run full "$d" | tail -1)
  rc_validate=$(_fix_sev_run validate "$d" | tail -1)
  echo 'PR_REVIEW_FIX_SEVERITY = Minor' >>"$d/CLAUDE.md"
  out=$(_fix_sev_run full "$d")
  grep -q '^PR_REVIEW_FIX_SEVERITY|info|minor|CLAUDE.md|.*nit rows are recorded as notes' <<<"$out" || ok=0
  # Never an issue: the exit code is what it was without the field.
  [ "$(tail -1 <<<"$out")" = "$rc_full" ] || ok=0
  out=$(_fix_sev_run validate "$d")
  grep -q 'info.*PR_REVIEW_FIX_SEVERITY (minor via CLAUDE.md)' <<<"$out" || ok=0
  [ "$(tail -1 <<<"$out")" = "$rc_validate" ] || ok=0
  # The environment wins over the field.
  out=$(
    unset REPOS_ROOT
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test PR_REVIEW_FIX_SEVERITY=nit \
      bash "$LIB_DIR/env-check.sh" --mode=full "$d" </dev/null 2>/dev/null
  ) || true
  grep -q '^PR_REVIEW_FIX_SEVERITY|info|nit|env|' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_fix_severity_row_warn_when_invalid() {
  local d out rc_full rc_validate ok=1
  d=$(mktemp -d)
  _mk_project_dir "$d"
  _own_repos_root "$d"
  rc_full=$(_fix_sev_run full "$d" | tail -1)
  rc_validate=$(_fix_sev_run validate "$d" | tail -1)
  echo 'PR_REVIEW_FIX_SEVERITY: high' >>"$d/CLAUDE.md"
  out=$(_fix_sev_run full "$d")
  grep -q '^PR_REVIEW_FIX_SEVERITY|warn|high|CLAUDE.md|invalid: .*the default major applies' <<<"$out" || ok=0
  # A warning, never an issue or a failure.
  [ "$(tail -1 <<<"$out")" = "$rc_full" ] || ok=0
  out=$(_fix_sev_run validate "$d")
  grep -q 'warn.*PR_REVIEW_FIX_SEVERITY (high via CLAUDE.md)' <<<"$out" || ok=0
  [ "$(tail -1 <<<"$out")" = "$rc_validate" ] || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# workspace-claude-md: the settings rows show what a run uses, read with the
# real REPOS_ROOT; CLAUDE_MD_SPLIT names a setting the tickets file declares
# that a run takes with another value or does not read. Both are warnings:
# the exit code is the one the same project gives without the split.
_split_ws() { # <dir> — REPOS_ROOT=<dir>/git, tickets folder <dir>/git/tickets
  local d="$1"
  _mk_project_dir "$d/git/tickets"
  sed -i "s|^REPOS_ROOT=.*|REPOS_ROOT=$d/git|" "$d/git/tickets/CLAUDE.md"
  mkdir -p "$d/git/design" "$d/git/tickets/design-tickets" "$d/git/.ticket-auto" "$d/git/tickets/logs"
  printf '%s\n' "$d/git/tickets/logs" >"$d/git/.ticket-auto/log-dir"
  printf 'PR_REVIEW_FIX_SEVERITY = nit\nDESIGN_ROOT = design\n' >"$d/git/CLAUDE.md"
}

_split_fields() { # <tickets CLAUDE.md>
  printf 'PR_REVIEW_FIX_SEVERITY = minor\nFAST_PATH_CONFIDENCE_THRESHOLD = 0.75\nDESIGN_ROOT = design-tickets\n' >>"$1"
}

test_settings_rows_read_real_repos_root() {
  local d out run ok=1
  d=$(mktemp -d)
  _split_ws "$d"
  _split_fields "$d/git/tickets/CLAUDE.md"
  out=$(_fix_sev_run full "$d/git/tickets")
  # The run's values, not the tickets file's.
  grep -q '^PR_REVIEW_FIX_SEVERITY|info|nit|CLAUDE.md|' <<<"$out" || ok=0
  ! grep -q '^FAST_PATH_CONFIDENCE_THRESHOLD|' <<<"$out" || ok=0
  grep -q "^DESIGN_ROOT|ok|$d/git/design|" <<<"$out" || ok=0
  # A relative DESIGN_ROOT: env-check and the run agree.
  run=$(env -u DESIGN_ROOT REPOS_ROOT="$d/git" bash "$LIB_DIR/design-ref.sh" root)
  grep -q "^DESIGN_ROOT|ok|$run|" <<<"$out" || ok=0
  run=$(env -u PR_REVIEW_FIX_SEVERITY REPOS_ROOT="$d/git" bash -c \
    'source "$1/pr-review-severity.sh"; pr_review_severity_resolve; echo "$PR_REVIEW_FIX_THRESHOLD"' _ "$LIB_DIR")
  [ "$run" = nit ] || ok=0
  # One split row per key, naming both files.
  grep -q "^CLAUDE_MD_SPLIT|warn|PR_REVIEW_FIX_SEVERITY|$d/git/tickets/CLAUDE.md|.*from $d/git/CLAUDE.md" <<<"$out" || ok=0
  grep -q "^CLAUDE_MD_SPLIT|warn|FAST_PATH_CONFIDENCE_THRESHOLD|$d/git/tickets/CLAUDE.md|.*does not read.*$d/git/CLAUDE.md" <<<"$out" || ok=0
  grep -q "^CLAUDE_MD_SPLIT|warn|DESIGN_ROOT|" <<<"$out" || ok=0
  [ "$(grep -c '^CLAUDE_MD_SPLIT|' <<<"$out")" -eq 3 ] || ok=0
  # No value in a split row.
  ! grep '^CLAUDE_MD_SPLIT|' <<<"$out" | grep -q 'minor\|0\.75' || ok=0
  out=$(_fix_sev_run validate "$d/git/tickets")
  grep -q 'PR_REVIEW_FIX_SEVERITY (nit via CLAUDE.md)' <<<"$out" || ok=0
  grep -q "DESIGN_ROOT ($d/git/design)" <<<"$out" || ok=0
  grep -q 'warn.*CLAUDE_MD_SPLIT (FAST_PATH_CONFIDENCE_THRESHOLD in ' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_split_rows_leave_exit_code() {
  local d out base_full base_validate ok=1
  d=$(mktemp -d)
  _split_ws "$d"
  base_full=$(_fix_sev_run full "$d/git/tickets" | tail -1)
  base_validate=$(_fix_sev_run validate "$d/git/tickets" | tail -1)
  out=$(_fix_sev_run full "$d/git/tickets")
  ! grep -q CLAUDE_MD_SPLIT <<<"$out" || ok=0
  _split_fields "$d/git/tickets/CLAUDE.md"
  out=$(_fix_sev_run full "$d/git/tickets")
  grep -q '^CLAUDE_MD_SPLIT|' <<<"$out" || ok=0
  [ "$(tail -1 <<<"$out")" = "$base_full" ] || ok=0
  [ "$(_fix_sev_run validate "$d/git/tickets" | tail -1)" = "$base_validate" ] || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_no_split_when_same_values() {
  local d out ok=1
  d=$(mktemp -d)
  _split_ws "$d"
  printf 'PR_REVIEW_FIX_SEVERITY = nit\nDESIGN_ROOT = design\n' >>"$d/git/tickets/CLAUDE.md"
  out=$(_fix_sev_run full "$d/git/tickets")
  ! grep -q 'CLAUDE_MD_SPLIT' <<<"$out" || ok=0
  out=$(_fix_sev_run validate "$d/git/tickets")
  ! grep -q 'CLAUDE_MD_SPLIT' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_generated_tickets_file_rows() {
  local d part sum out ok=1
  d=$(mktemp -d)
  _split_ws "$d"
  # A generated tickets file: PR_REVIEW_FIX_SEVERITY in the generated part,
  # FAST_PATH_CONFIDENCE_THRESHOLD only in the tail.
  part="$(cat "$d/git/tickets/CLAUDE.md")
PR_REVIEW_FIX_SEVERITY = minor
"
  sum=$(printf '%s' "$part" | sha256sum | cut -d' ' -f1)
  {
    printf '%s' "$part"
    printf '<!-- workspace-claude-md END inputs=%s text=%s -->\n' "$(printf 'a%.0s' $(seq 64))" "$sum"
    printf 'FAST_PATH_CONFIDENCE_THRESHOLD = 0.75\n'
  } >"$d/git/tickets/CLAUDE.md"
  out=$(_fix_sev_run full "$d/git/tickets")
  grep -q '^PR_REVIEW_FIX_SEVERITY|info|minor|CLAUDE.md|' <<<"$out" || ok=0
  ! grep -q '^CLAUDE_MD_SPLIT|warn|PR_REVIEW_FIX_SEVERITY|' <<<"$out" || ok=0
  grep -q '^CLAUDE_MD_SPLIT|warn|FAST_PATH_CONFIDENCE_THRESHOLD|' <<<"$out" || ok=0
  ! grep -q '^FAST_PATH_CONFIDENCE_THRESHOLD|' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# workspace-claude-md slice 4: the WORKSPACE_CLAUDE_MD row. Printed only when
# the wiki has core/workspace.json; ok only for current, warn otherwise; never
# an issue. The state comes from the generator's preview. Fixtures: project
# folder P with P/wiki and the tickets folder P/tickets (REPOS_ROOT defaults
# to P), an approval folder P/approval. No render runs: a "current" file is
# the preview's own text plus an approval file, as a person's render writes.
_wcm_ws() { # <dir>
  local P="$1"
  mkdir -p "$P/wiki/core" "$P/tickets" "$P/approval"
  printf '{"format":"ticket-auto-wiki","schema_version":1}\n' >"$P/wiki/.wiki-manifest.json"
  cat >"$P/wiki/core/workspace.json" <<'EOF2'
{
  "schema_version": 1,
  "project": "Sample Shop",
  "description": "an example web shop",
  "issue_prefix": "SMP",
  "fields": {"LOCAL_URL": "http://localhost:4200", "UAT_URL": "https://uat.example.test/"},
  "repos": [{"path": "shop-api", "layer": "backend", "base_branch": "develop", "purpose": "the API"}]
}
EOF2
  printf '## House rules\n\n- Run the tests before a push.\n' >"$P/wiki/core/rules.md"
}
_wcm_lib() { printf '%s\n' "${WCM_LIB:-$LIB_DIR}"; }
_wcm_preview() { # <dir>
  (cd "$1/tickets" && env -u REPOS_ROOT -u WIKI_ROOT WORKSPACE_APPROVAL_DIR="$1/approval" \
    bash "$(_wcm_lib)/workspace-claude-md.sh" preview --tickets "$1/tickets" 2>/dev/null)
}
_wcm_current() { # <dir> — write the generated file and its approval
  local j
  j=$(_wcm_preview "$1")
  jq -j .text <<<"$j" >"$1/tickets/CLAUDE.md"
  jq -n --arg h "$(jq -r .inputs <<<"$j")" \
    '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z", by: "someone"}' >"$1/approval/Sample_Shop.json"
}
_wcm_run() { # <mode> <dir> -> env-check output, then RC=<n>
  local rc=0
  (
    unset REPOS_ROOT WIKI_ROOT CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION FLEETD_WORKSPACE
    LINEAR_API_KEY=test GITHUB_PERSONAL_ACCESS_TOKEN=test WORKSPACE_APPROVAL_DIR="$2/approval" \
      bash "$(_wcm_lib)/env-check.sh" --mode="$1" "$2/tickets" </dev/null 2>/dev/null
  ) || rc=$?
  echo "RC=$rc"
}

test_workspace_row_absent_without_core() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  rm -rf "$d/wiki/core"
  out=$(_wcm_run full "$d")
  grep -q '^ROWCOUNT=' <<<"$out" || ok=0
  ! grep -q WORKSPACE_CLAUDE_MD <<<"$out" || ok=0
  ! grep -q WORKSPACE_CLAUDE_MD <<<"$(_wcm_run validate "$d")" || ok=0
  # No wiki at all: the same.
  rm -rf "$d/wiki"
  ! grep -q WORKSPACE_CLAUDE_MD <<<"$(_wcm_run full "$d")" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_current_ok() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|ok|current|CLAUDE.md|' <<<"$out" || ok=0
  [ "$(grep -c '^WORKSPACE_CLAUDE_MD|' <<<"$out")" -eq 1 ] || ok=0
  out=$(_wcm_run validate "$d")
  grep -q 'ok.*WORKSPACE_CLAUDE_MD (current)' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_states_warn() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  # approval pending: the file is right, no approval of these inputs.
  rm "$d/approval/Sample_Shop.json"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|approval-pending|CLAUDE.md|.*workspace-claude-md.sh render' <<<"$out" || ok=0
  grep -q 'warn.*WORKSPACE_CLAUDE_MD (approval-pending)' <<<"$(_wcm_run validate "$d")" || ok=0
  # hand-edited: a line of the generated part changed.
  _wcm_current "$d"
  sed -i '1s/.*/# CLAUDE.md edited/' "$d/tickets/CLAUDE.md"
  grep -q '^WORKSPACE_CLAUDE_MD|warn|hand-edited|' <<<"$(_wcm_run full "$d")" || ok=0
  # stale: approved inputs, the file is gone.
  _wcm_current "$d"
  rm "$d/tickets/CLAUDE.md"
  grep -q '^WORKSPACE_CLAUDE_MD|warn|stale|' <<<"$(_wcm_run full "$d")" || ok=0
  # refused: workspace.json is not JSON. Code named, never a value.
  _wcm_current "$d"
  printf '{ not json\n' >"$d/wiki/core/workspace.json"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|refused|CLAUDE.md|[A-Z_]\+: ' <<<"$out" || ok=0
  ! grep -q '^WORKSPACE_CLAUDE_MD|.*not json' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_tail_setting_warns() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  printf '\nSLACK_CHANNEL = #somewhere\n' >>"$d/tickets/CLAUDE.md"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|current|CLAUDE.md|.*not approved: SLACK_CHANNEL' <<<"$out" || ok=0
  ! grep '^WORKSPACE_CLAUDE_MD|' <<<"$out" | grep -q somewhere || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_unknown_template_warns() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  mkdir "$d/lib"
  cp -p "$LIB_DIR/"*.sh "$LIB_DIR/"*.tmpl "$d/lib/"
  printf '\n<!-- a changed template -->\n' >>"$d/lib/workspace-claude-md.tmpl"
  WCM_LIB="$d/lib" _wcm_current "$d"
  out=$(WCM_LIB="$d/lib" _wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|current|CLAUDE.md|.*template is not one this plugin shipped' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_uncommitted_core_warns() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  git -C "$d/wiki" init -q
  git -C "$d/wiki" add -A
  git -C "$d/wiki" -c user.name=t -c user.email=t@example.test commit -qm init
  grep -q '^WORKSPACE_CLAUDE_MD|ok|current|' <<<"$(_wcm_run full "$d")" || ok=0
  printf 'draft\n' >"$d/wiki/core/notes-draft.md"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|current|CLAUDE.md|.*core/ has changes not committed' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# The wiki's own git settings run nothing: a core.fsmonitor program is never
# started, and a clean filter makes the check "could not check", never clean.
test_workspace_row_git_runs_no_wiki_program() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  git -C "$d/wiki" init -q
  git -C "$d/wiki" add -A
  git -C "$d/wiki" -c user.name=t -c user.email=t@example.test commit -qm init
  printf '#!/bin/sh\ntouch "%s/fsmonitor-ran"\n' "$d" >"$d/mon.sh"
  chmod +x "$d/mon.sh"
  git -C "$d/wiki" config core.fsmonitor "$d/mon.sh"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|ok|current|' <<<"$out" || ok=0
  [ ! -e "$d/fsmonitor-ran" ] || ok=0
  # A clean filter: not read, said so, and never reported as clean.
  git -C "$d/wiki" config --unset core.fsmonitor
  printf '#!/bin/sh\ntouch "%s/filter-ran"\ncat\n' "$d" >"$d/filt.sh"
  chmod +x "$d/filt.sh"
  git -C "$d/wiki" config filter.x.clean "$d/filt.sh"
  printf '* filter=x\n' >"$d/wiki/.gitattributes"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|current|CLAUDE.md|.*could not check core/' <<<"$out" || ok=0
  [ ! -e "$d/filter-ran" ] || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# A wiki that is not its own repository is never read through a parent one.
test_workspace_row_no_parent_repo_walk() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  git -C "$d" init -q
  printf 'draft\n' >"$d/wiki/core/notes-draft.md"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|ok|current|' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# WIKI_ROOT is the run's own setting: a WIKI_ROOT line in the tail of the
# tickets file (not approved, worker-writable) never moves the row.
test_workspace_row_ignores_tail_wiki_root() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  _wcm_ws "$d/other"
  printf '{ not json\n' >"$d/other/wiki/core/workspace.json"
  printf 'WIKI_ROOT = %s\n' "$d/other/wiki" >>"$d/tickets/CLAUDE.md"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|current|' <<<"$out" || ok=0
  ! grep -q '^WORKSPACE_CLAUDE_MD|warn|refused|' <<<"$out" || ok=0
  # A hand-written tickets file (no marker) whose WIKI_ROOT a run does not
  # read: the row stays on the run's wiki.
  printf 'REPOS_ROOT=%s\nWIKI_ROOT = %s\n' "$d" "$d/other/wiki" >"$d/tickets/CLAUDE.md"
  out=$(_wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|hand-edited|' <<<"$out" || ok=0
  ! grep -q '^WORKSPACE_CLAUDE_MD|warn|refused|' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_no_jq_warns() {
  local d out bin f ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  # A PATH with every command but jq.
  bin="$d/nojq"
  mkdir "$bin"
  local IFS=:
  for f in $PATH; do
    [ -d "$f" ] || continue
    for f in "$f"/*; do
      [ -x "$f" ] && [ ! -d "$f" ] || continue
      [ "${f##*/}" != jq ] || continue
      [ -e "$bin/${f##*/}" ] || ln -s "$f" "$bin/${f##*/}"
    done
  done
  unset IFS
  out=$(PATH="$bin" _wcm_run full "$d")
  grep -q '^WORKSPACE_CLAUDE_MD|warn|unknown|CLAUDE.md|jq is not installed' <<<"$out" || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

test_workspace_row_leaves_exit_code() {
  local d base_full base_validate ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  mv "$d/wiki/core" "$d/core.off"
  base_full=$(_wcm_run full "$d" | tail -1)
  base_validate=$(_wcm_run validate "$d" | tail -1)
  mv "$d/core.off" "$d/wiki/core"
  rm "$d/approval/Sample_Shop.json"
  grep -q '^WORKSPACE_CLAUDE_MD|warn|' <<<"$(_wcm_run full "$d")" || ok=0
  [ "$(_wcm_run full "$d" | tail -1)" = "$base_full" ] || ok=0
  [ "$(_wcm_run validate "$d" | tail -1)" = "$base_validate" ] || ok=0
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# ticket-setup (workspace-claude-md slice 4): with core/workspace.json in the
# wiki and no tickets CLAUDE.md, the reference names the render command for a
# person, and setup.sh (the only script ticket-setup runs) writes no CLAUDE.md.
test_setup_reference_names_render() {
  local text ok=1
  # shellcheck source=skill-text.sh
  source "$SCRIPT_DIR/skill-text.sh"
  text=$(_section_ref ticket-setup/references/project-init.md '^#### Step 0\.4\.0' '^#### Step 0\.4a') || return 1
  grep -qF 'core/workspace.json' <<<"$text" || ok=0
  grep -qF 'bash ~/.claude/skills/lib/workspace-claude-md.sh render' <<<"$text" || ok=0
  grep -qi 'stop' <<<"$text" || ok=0
  # The check comes before every way of initializing CLAUDE.md.
  [ "$(_section_ref ticket-setup/references/project-init.md '^#### Step 0\.4' | grep -m1 '^#### ')" = "#### Step 0.4.0 — Generated from the wiki: stop" ] || ok=0
  # Neither skill file runs the generator unattended.
  ! grep -q -- '--unattended' "$LIB_DIR/../skills/ticket-setup/SKILL.md" "$LIB_DIR/../skills/ticket-setup/references/project-init.md" || ok=0
  [ "$ok" -eq 1 ]
}

test_setup_writes_no_claude_md_with_core() {
  local d lib out rc=0 ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  lib="$d/lib"
  mkdir "$lib"
  cp -p "$LIB_DIR/"*.sh "$lib/"
  cat >"$lib/linear-api.sh" <<'EOF2'
get_issue() { printf '%s\n' '{"identifier":"SMP-1","title":"Sample","description":"None","state":{"name":"Todo"},"labels":{"nodes":[]},"project":{"name":"Sample Shop"}}'; }
get_comments() { printf '%s\n' '{"nodes":[]}'; }
EOF2
  out=$(cd "$d/tickets" && env -u REPOS_ROOT CLAUDE_SKILLS_LIB="$lib" WIKI_ROOT="$d/wiki" \
    bash "$LIB_DIR/../skills/ticket-setup/setup.sh" SMP-1 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || ok=0
  [ -n "$(find "$d/tickets" -mindepth 1 -maxdepth 1 -type d -name 'SMP-1--*')" ] || ok=0
  [ ! -e "$d/tickets/CLAUDE.md" ] || ok=0
  [ -z "$(find "$d" -name CLAUDE.md)" ] || ok=0
  [ "$ok" -eq 1 ] || printf '%s\n' "$out" >&2
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

# A core/workspace.json that is a link to nothing still means "this wiki is
# managed": the row is printed (a warn, never ok) and not left out. A wiki
# with core/ and no workspace.json at all prints no row.
test_workspace_row_dangling_link_warns() {
  local d out ok=1
  d=$(mktemp -d)
  _wcm_ws "$d"
  _wcm_current "$d"
  rm "$d/wiki/core/workspace.json"
  out=$(_wcm_run full "$d")
  grep -q '^ROWCOUNT=' <<<"$out" || ok=0
  ! grep -q WORKSPACE_CLAUDE_MD <<<"$out" || ok=0
  ln -s "$d/wiki/core/no-such-file.json" "$d/wiki/core/workspace.json"
  out=$(_wcm_run full "$d")
  [ "$(grep -c '^WORKSPACE_CLAUDE_MD|warn|refused|CLAUDE.md|' <<<"$out")" -eq 1 ] || ok=0
  ! grep -q '^WORKSPACE_CLAUDE_MD|ok|' <<<"$out" || ok=0
  grep -q 'warn.*WORKSPACE_CLAUDE_MD' <<<"$(_wcm_run validate "$d")" || ok=0
  [ "$ok" -eq 1 ] || printf '%s\n' "$out" >&2
  rm -rf "$d"
  [ "$ok" -eq 1 ]
}

for fn in \
  test_validate_passes_all_required \
  test_setup_reference_names_render \
  test_setup_writes_no_claude_md_with_core \
  test_workspace_row_absent_without_core \
  test_workspace_row_current_ok \
  test_workspace_row_states_warn \
  test_workspace_row_tail_setting_warns \
  test_workspace_row_unknown_template_warns \
  test_workspace_row_uncommitted_core_warns \
  test_workspace_row_no_jq_warns \
  test_workspace_row_ignores_tail_wiki_root \
  test_workspace_row_git_runs_no_wiki_program \
  test_workspace_row_no_parent_repo_walk \
  test_workspace_row_leaves_exit_code \
  test_settings_rows_read_real_repos_root \
  test_split_rows_leave_exit_code \
  test_no_split_when_same_values \
  test_generated_tickets_file_rows \
  test_fix_severity_row_absent_when_unset \
  test_fix_severity_row_info_when_valid \
  test_fix_severity_row_warn_when_invalid \
  test_validate_fails_missing_linear_key \
  test_validate_fails_missing_github_token \
  test_validate_warns_missing_optional \
  test_full_mode_emits_begin_end_sentinels \
  test_full_mode_rowcount_matches_var_lines \
  test_full_mode_masks_secrets \
  test_full_mode_gh_token_derived \
  test_full_mode_local_url_env_priority \
  test_full_mode_linear_key_in_dotenv \
  test_full_mode_ticket_autonomy_warn \
  test_validate_reads_backticked_repos_root \
  test_validate_reads_backticked_local_url \
  test_validate_passes_backticked_project \
  test_full_mode_reads_backticked_fields \
  test_claude_md_field_grammar \
  test_uat_url_inside_a_line_is_no_setting \
  test_uat_url_documented_forms_are_read \
  test_uat_url_in_prose_is_missing_in_both_modes \
  test_validate_warns_unwired_env_start \
  test_validate_passes_wired_env_start \
  test_validate_warns_missing_env_start \
  test_validate_verify_served_ports \
  test_validate_deletes_no_lock_file \
  test_pat_classic_with_repo_scope_passes \
  test_pat_classic_without_repo_scope_warns \
  test_pat_fine_grained_is_not_called_confirmed \
  test_pat_refused_token_warns \
  test_pat_unreachable_api_warns \
  test_pat_check_names_no_organisation \
  test_unknown_mode_exits_1 \
  test_summary_file_flag_writes_to_path \
  test_full_mode_reports_missing_labels \
  test_full_mode_create_labels_creates_only_missing \
  test_full_mode_labels_skipped_without_key \
  test_full_mode_labels_unknown_team_warns \
  test_full_mode_labels_team_by_key \
  test_full_mode_reports_shadowing_skill \
  test_full_mode_shadow_ok_when_clean \
  test_validate_fails_on_shadowing_skill \
  test_hooks_ok_when_plugin_registers_them \
  test_full_mode_reports_stale_shared_scripts \
  test_full_mode_reports_tickets_layout \
  test_validate_reports_tickets_layout \
  test_workspace_row_dangling_link_warns; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
