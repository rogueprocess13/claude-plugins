#!/usr/bin/env bash
# test-env-branches.sh — lib/env-branches.sh (environment-branches, design D3,
# interface contract section 1). Runs every row of the shared fixture tables
# lib/tests/fixtures/env-branches/{table,parse}.tsv, which fleetd's twin runs
# too (fleet-controller/fleetd/tests/test_env_branches_parity.py), plus the
# exact warning texts and env_branch_context_load.
set -uo pipefail

LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIX="$LIB/tests/fixtures/env-branches"
PASS=0
FAIL=0
pass() {
  PASS=$((PASS + 1))
  echo "  PASS $1"
}
fail() {
  FAIL=$((FAIL + 1))
  echo "  FAIL $1${2:+: $2}"
}
check() { # name expected actual
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$2], got [$3]"; fi
}
dash() { [ "$1" = - ] && printf '' || printf '%s' "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Each case runs in a fresh shell so memoisation does not leak between rows.
_run() { # value then a bash snippet
  local value="$1"
  shift
  REPO_ENV_BRANCHES="$value" bash -c "source '$LIB/env-branches.sh'; $*"
}

echo "fixture table.tsv"
while IFS=$'\t' read -r value repo base source env expected; do
  case "$value" in '#'* | '') continue ;; esac
  value="$(dash "$value")"
  base="$(dash "$base")"
  env="$(dash "$env")"
  out="$(REPO_ENV_BRANCHES="$value" bash -c '
    source "$1/env-branches.sh"
    repo_branch_for_ticket "$2" --base "$3" --source "$4" --env "$5"
    echo "rc=$?"' _ "$LIB" "$repo" "$base" "$source" "$env" 2>/dev/null)"
  if [ "$expected" = - ]; then
    check "[$value] $repo base=$base source=$source env=$env -> rc 2" "rc=2" "$out"
  else
    check "[$value] $repo base=$base source=$source env=$env -> $expected" \
      "$expected"$'\n'"rc=0" "$out"
  fi
done <"$FIX/table.tsv"

echo "fixture parse.tsv"
_normalised() { # print the parsed table as repo=b1:b2,… or -
  bash -c '
    source "$1/env-branches.sh"
    env_branches_parse "$2"
    out=""
    for r in $ENV_BRANCHES_REPOS; do
      bs="$(REPO_ENV_BRANCHES="$2" env_repo_branches "$r" | paste -sd: -)"
      out="${out:+$out,}$r=$bs"
    done
    printf "%s" "${out:--}"' _ "$LIB" "$1"
}
while IFS=$'\t' read -r value norm count; do
  case "$value" in '#'* | '') continue ;; esac
  value="$(dash "$value")"
  got="$(_normalised "$value" 2>/dev/null)"
  check "parse [$value] table" "$norm" "$got"
  n="$(_normalised "$value" 2>&1 >/dev/null | grep -c '^env-branches: REPO_ENV_BRANCHES entry ')"
  check "parse [$value] warnings" "$count" "$n"
done <"$FIX/parse.tsv"

echo "warning texts"
_warn() { _run "$1" 'env_branches_parse' 2>&1 >/dev/null; }
check "no '='" "env-branches: REPO_ENV_BRANCHES entry 'cloud-config' ignored: no '='" "$(_warn cloud-config)"
check "empty repo" "env-branches: REPO_ENV_BRANCHES entry '=a:b' ignored: empty repo name" "$(_warn '=a:b')"
check "bad repo" "env-branches: REPO_ENV_BRANCHES entry 'a b=a:b' ignored: bad repo name" "$(_warn 'a b=a:b')"
check "spec scenario" "env-branches: REPO_ENV_BRANCHES entry 'cloud-config=local' ignored: fewer than 2 branches" \
  "$(_warn 'cloud-config=local,platform=local:demo')"
check "more than 8" "env-branches: REPO_ENV_BRANCHES entry 'r=a:b:c:d:e:f:g:h:i' ignored: more than 8 branches" "$(_warn 'r=a:b:c:d:e:f:g:h:i')"
check "bad branch" "env-branches: REPO_ENV_BRANCHES entry 'r=a:b..c' ignored: bad branch name 'b..c'" "$(_warn 'r=a:b..c')"
check "duplicate branch" "env-branches: REPO_ENV_BRANCHES entry 'r=a:b:a' ignored: duplicate branch 'a'" "$(_warn 'r=a:b:a')"
check "listed twice" "env-branches: REPO_ENV_BRANCHES entry 'R=c:d' ignored: repo listed twice" "$(_warn 'r=a:b,R=c:d')"
bs="$(printf 'b%.0s' $(seq 1 100)).."
long="r=a:$bs"
check "entry cut to 80" "env-branches: REPO_ENV_BRANCHES entry '${long:0:80}' ignored: bad branch name '$bs'" "$(_warn "$long")"
check "spec scenario: platform listed, cloud-config not" "platform=yes cloud-config=no" \
  "$(_run 'cloud-config=local,platform=local:demo' 'p=no; c=no; env_repo_listed platform && p=yes; env_repo_listed cloud-config && c=yes; echo "platform=$p cloud-config=$c"' 2>/dev/null)"
check "warned once per process and value" "1" \
  "$(_run 'r=a' 'env_branches_parse; env_branches_parse; env_repo_listed r; repo_branch_for_ticket r --base x >/dev/null' 2>&1 | grep -c 'ignored')"

echo "unset and empty"
check "unset: not listed, base" "develop rc=1" \
  "$(env -u REPO_ENV_BRANCHES bash -c "source '$LIB/env-branches.sh'; BASE_BRANCH=develop; b=\$(repo_branch_for_ticket cloud-config); env_repo_listed cloud-config; echo \"\$b rc=\$?\"")"
check "empty: not listed, base" "develop rc=1" \
  "$(_run '' 'BASE_BRANCH=develop; b=$(repo_branch_for_ticket cloud-config); env_repo_listed cloud-config; echo "$b rc=$?"')"
check "unset: no stderr" "" "$(env -u REPO_ENV_BRANCHES bash -c "source '$LIB/env-branches.sh'; env_branches_parse; repo_branch_for_ticket x --base y" 2>&1 >/dev/null)"

echo "accessors"
V='cloud-config=local:demo:uat,platform=local:demo:uat:prod'
check "branches" "local demo uat" "$(_run "$V" 'env_repo_branches Cloud-Config | paste -sd" " -')"
check "work branch" "local" "$(_run "$V" 'env_repo_work_branch acme/cloud-config.git')"
check "other branches" "demo uat prod" "$(_run "$V" 'env_repo_other_branches platform | paste -sd" " -')"
check "not listed rc 1" "1 1 1" "$(_run "$V" 'env_repo_branches bom; a=$?; env_repo_work_branch bom; b=$?; env_repo_other_branches bom; echo "$a $b $?"')"
check "known" "0 0 1" "$(_run "$V" 'env_branch_known prod; a=$?; env_branch_known uat; b=$?; env_branch_known develop; echo "$a $b $?"')"
check "ENV_BRANCHES_REPOS sorted" "cloud-config platform" \
  "$(_run 'platform=a:b,cloud-config=a:b' 'env_branches_parse; echo "$ENV_BRANCHES_REPOS"')"
check "slug" "cloud-config cloud-config cloud-config bom" \
  "$(_run '' 'echo $(env_repo_slug /r/Cloud-Config/) $(env_repo_slug acme/cloud-config.git) $(env_repo_slug cloud-config) $(env_repo_slug BOM)')"
check "defaults from the environment" "demo" \
  "$(_run "$V" 'BASE_BRANCH=develop BRANCH_SOURCE=default TICKET_ENV=demo repo_branch_for_ticket cloud-config')"
check "worktree ref" "origin/local origin/develop" \
  "$(_run "$V" 'BASE_BRANCH=develop; echo $(repo_base_ref_for_worktree /r/.worktrees/T-1/cloud-config) $(repo_base_ref_for_worktree /r/.worktrees/T-1/bom/)')"
check "worktree ref, empty base, not listed: rc 2" "rc=2" \
  "$(_run "$V" 'BASE_BRANCH=; repo_base_ref_for_worktree /r/bom; echo "rc=$?"')"

echo "env_branch_context_load"
L="$TMP/T-1-pipeline.log"
printf '%s\n' \
  '2026-12-24T00:00:00Z|META|schema|info|1' \
  '2026-12-24T00:00:01Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/T-1;uat-policy=per-ticket;merge-policy=' \
  '2026-12-24T00:00:02Z|META|branch-context|info|base=epic/x;integration=epic/x;source=epic-directive;ticket=feat/T-1;uat-policy=per-ticket;merge-policy=;env=demo' >"$L"
check "last line, by key" "epic/x|epic/x|epic-directive|demo|0" \
  "$(_run '' "BASE_BRANCH=zz; env_branch_context_load '$L'; rc=\$?; echo \"\$BASE_BRANCH|\$INTEGRATION_BRANCH|\$BRANCH_SOURCE|\$TICKET_ENV|\$rc\"")"
head -2 "$L" >"$TMP/old.log"
check "older line: env empty" "develop||default||0" \
  "$(_run '' "TICKET_ENV=stale; env_branch_context_load '$TMP/old.log'; rc=\$?; echo \"\$BASE_BRANCH|\$INTEGRATION_BRANCH|\$BRANCH_SOURCE|\$TICKET_ENV|\$rc\"")"
head -1 "$L" >"$TMP/none.log"
check "no line: nothing changes, rc 1" "keep|1" \
  "$(_run '' "BASE_BRANCH=keep; env_branch_context_load '$TMP/none.log'; rc=\$?; echo \"\$BASE_BRANCH|\$rc\"")"
check "missing log: rc 1" "keep|1" \
  "$(_run '' "BASE_BRANCH=keep; env_branch_context_load '$TMP/nope.log'; rc=\$?; echo \"\$BASE_BRANCH|\$rc\"")"

echo "contract: no other file sourced, no git, no jq, no set -e"
src="$(grep -v '^[[:space:]]*#' "$LIB/env-branches.sh")"
if grep -Eq '(^|[;&| ])(source|\.) ' <<<"$src"; then fail "sources nothing"; else pass "sources nothing"; fi
if grep -Eq '(^|[;&|( ])(git|jq) ' <<<"$src"; then fail "no git, no jq"; else pass "no git, no jq"; fi
if grep -Eq 'set -e' <<<"$src"; then fail "no set -e"; else pass "no set -e"; fi
check "config.sh sources it" "local" \
  "$(REPO_ENV_BRANCHES='cloud-config=local:demo' bash -c "source '$LIB/config.sh' >/dev/null 2>&1; repo_branch_for_ticket cloud-config")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
