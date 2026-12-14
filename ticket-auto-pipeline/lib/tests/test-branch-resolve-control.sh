#!/usr/bin/env bash
# test-branch-resolve-control.sh — control-recorded-facts slice 6b-D (task
# 6.4, plan-6b decision 3.11): the bash readers of the epic's Branch
# Directive take fleetd's values from the ticket's facts file.
#
#   - Merge Policy and UAT policy: the stricter of control and the
#     manifest (`manual` > `on-all-children-done` > empty; `per-ticket`
#     wins) until CONTROL_DIRECTIVE_CONFIRMED=1, then the control value
#     (D9), empty included (review of 6b-D, D-S1);
#   - integration branch: the control value when the record is of the
#     epic the manifest lookup finds (CONTROL_DIRECTIVE_EPIC) or confirmed,
#     else the manifest's (a re-parented ticket);
#   - `unverified`, `none`, a bad value, no file, FLEET_CONTROL_FACTS_DIR
#     unset, or lib/control-facts.sh absent: the manifest's values;
#   - `--branch` stays first.
# Readers: resolve_branch_context, resolve_uat_policy, resolve_merge_policy,
# merge_blocked_reason, uat_decide_trigger --ticket, uat-policy-guard.sh and
# control_facts_load's checks. The merge-rule parity of the Merge Policy is
# merge-rule/table-control.tsv (test-pr-merge-gate.sh, test_orchestration.py).
#
# Hermetic: a private HOME (control-facts-off-fixture.sh cff_home), no
# network.
#
#   bash test-branch-resolve-control.sh [filter]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

REPO_ROOT="$(cd "$CFF_PLUGIN_DIR/.." && pwd)"
FILTER="${1:-}"
PASS=0
FAIL=0
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export HOME="$WORK/home"
cff_home "$HOME"
export PATH="$HOME/bin:$PATH"

TID=BRC-7
EPIC=BRC-100
PARENT="{\"id\":\"$EPIC\",\"identifier\":\"$EPIC\",\"description\":\"\"}"

_run() {
  local name="$1"
  shift
  if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then
    return 0
  fi
  if ("$@"); then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $name"
    FAIL=$((FAIL + 1))
  fi
}

# _root <branch> <uat> <merge> — a fresh tickets root with the ticket's and
# the epic's manifests; prints its path.
_root() {
  local root
  root=$(mktemp -d "$WORK/root.XXXXXX")
  (
    export REPOS_ROOT="$root"
    # shellcheck source=../manifest-write.sh
    source "$CFF_LIB_DIR/manifest-write.sh"
    write_ticket_manifest "$TID" "$EPIC" feature '[]' >/dev/null
    write_epic_manifest "$EPIC" "$1" "$2" "$3" "[\"$TID\"]" >/dev/null
  )
  printf '%s\n' "$root"
}

# _facts <root> <state> <merge> <uat> <integration> <confirmed> — fleetd's
# facts file for TID under <root>/facts (`-` = the line is left out).
# CONTROL_DIRECTIVE_EPIC is $FACTS_EPIC, else $EPIC (`-`: left out).
_facts() {
  local dir="$1/facts" name value i=0
  mkdir -p "$dir"
  {
    echo "CONTROL_FACTS_V=1"
    echo "CONTROL_FACTS_STATE=ok"
    shift
    for name in CONTROL_DIRECTIVE_STATE CONTROL_MERGE_POLICY CONTROL_UAT_POLICY \
      CONTROL_INTEGRATION_BRANCH CONTROL_DIRECTIVE_CONFIRMED; do
      i=$((i + 1))
      value="${!i}"
      [ "$value" = - ] || echo "$name=$value"
    done
    value="${FACTS_EPIC:-$EPIC}"
    [ "$value" = - ] || echo "CONTROL_DIRECTIVE_EPIC=$value"
  } >"$dir/$TID.facts"
}

# _ctx <root> [--branch X] — resolve_branch_context's block as `K=V` words
# on one line (BASE, INTEGRATION, SOURCE, UAT, MERGE).
_ctx() {
  local root="$1"
  shift
  (
    export REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts"
    # shellcheck source=../branch-resolve.sh
    source "$CFF_LIB_DIR/branch-resolve.sh"
    resolve_branch_context "$TID" --title "Directive child" --parent-json "$PARENT" "$@" 2>/dev/null |
      awk -F': *' '
        /BASE_BRANCH:/ { b = $2 } /INTEGRATION_BRANCH:/ { i = $2 }
        /BRANCH_SOURCE:/ { s = $2 } /UAT_POLICY:/ { u = $2 } /MERGE_POLICY:/ { m = $2 }
        END { printf "base=%s int=%s src=%s uat=%s merge=%s\n", b, i, s, u, m }'
  )
}

# _call <root> <function> [args] — one branch-resolve.sh function with the
# facts directory set.
_call() {
  local root="$1"
  shift
  (
    export REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts"
    # shellcheck source=../branch-resolve.sh
    source "$CFF_LIB_DIR/branch-resolve.sh"
    "$@" 2>/dev/null
  )
}

_is() {
  if [ "$1" != "$2" ]; then
    echo "  got  '$1'" >&2
    echo "  want '$2'" >&2
    return 1
  fi
}

# ── verified wins ───────────────────────────────────────────────────────────

test_verified_wins() {
  local root ok=1
  root=$(_root epic/old per-ticket manual)
  _facts "$root" verified "" per-ticket epic/new 1
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=per-ticket merge=" || ok=0
  _is "$(_call "$root" resolve_merge_policy "$TID")" "" || ok=0
  # Not confirmed: the stricter of control and the manifest (D-S1).
  _facts "$root" verified on-all-children-done per-ticket epic/new 0
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=per-ticket merge=manual" || ok=0
  _is "$(_call "$root" resolve_merge_policy "$TID")" "manual" || ok=0
  root=$(_root epic/old per-ticket "")
  _facts "$root" verified on-all-children-done per-ticket epic/new 0
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=per-ticket merge=on-all-children-done" || ok=0
  _is "$(_call "$root" resolve_merge_policy "$TID")" "on-all-children-done" || ok=0
  [ "$ok" = 1 ]
}

# ── Merge Policy: stricter until a person confirmed (review of 6b-D) ──────

# D-S1 (a): the epic manifest tightened to `manual` after fleetd's first
# sight; fleetd's record still says empty. Before a confirm nothing loosens.
test_merge_stricter_until_confirmed() {
  local ok=1 root got spec mf cm cc want
  # manifest | control | confirmed | want
  for spec in "manual||0|manual" "manual|on-all-children-done|0|manual" \
    "on-all-children-done|manual|0|manual" "|on-all-children-done|0|on-all-children-done" \
    "manual||1|" "manual|on-all-children-done|1|on-all-children-done" "||0|"; do
    IFS='|' read -r mf cm cc want <<<"$spec"
    root=$(_root epic/one per-ticket "$mf")
    _facts "$root" verified "$cm" per-ticket epic/one "$cc"
    got=$(_ctx "$root")
    _is "${got#*merge=}" "$want" || {
      echo "  resolve_branch_context $spec" >&2
      ok=0
    }
    _is "$(_call "$root" resolve_merge_policy "$TID")" "$want" || {
      echo "  resolve_merge_policy $spec" >&2
      ok=0
    }
    # The env file holds the manifest's value of the run's start.
    got=$(AUTONOMY=auto MERGE_POLICY="$mf" _call "$root" merge_blocked_reason --skip-complexity "$TID")
    _is "$got" "${want:+epic Branch Directive Merge Policy: $want requires human merge}" || {
      echo "  merge_blocked_reason $spec" >&2
      ok=0
    }
    # Standalone (no AUTONOMY, no env file): the manifest lookup.
    got=$(AUTONOMY="" MERGE_POLICY="" _call "$root" merge_blocked_reason --skip-complexity "$TID")
    _is "$got" "${want:+epic Branch Directive Merge Policy: $want requires human merge}" || {
      echo "  merge_blocked_reason standalone $spec" >&2
      ok=0
    }
  done
  [ "$ok" = 1 ]
}

# D-S1 (b), plan-6b 3.10: a ticket re-parented to an epic with `manual`
# keeps its old epic's record (Merge Policy empty, its own Branch). Before
# a confirm: today's branch and the stricter Merge Policy; after: control.
test_reparented_ticket_keeps_todays_until_confirmed() {
  local ok=1 root
  root=$(_root epic/new epic manual)
  FACTS_EPIC=OLD-1 _facts "$root" verified on-all-children-done epic epic/old 0
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=epic merge=manual" || ok=0
  _is "$(_call "$root" resolve_merge_policy "$TID")" manual || ok=0
  # Same epic: the control branch.
  _facts "$root" verified on-all-children-done epic epic/old 0
  _is "$(_ctx "$root")" "base=epic/old int=epic/old src=epic-directive uat=epic merge=manual" || ok=0
  # Confirmed on the same epic: the control values.
  _facts "$root" verified on-all-children-done epic epic/old 1
  _is "$(_ctx "$root")" "base=epic/old int=epic/old src=epic-directive uat=epic merge=on-all-children-done" || ok=0
  # Confirmed on another epic (round R, R-S1): not this ticket's confirm.
  FACTS_EPIC=OLD-1 _facts "$root" verified on-all-children-done epic epic/old 1
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=epic merge=manual" || ok=0
  # No tracker parent today (no epic found), the record of OLD-1: today's
  # default branch.
  FACTS_EPIC=OLD-1 _facts "$root" verified "" per-ticket epic/old 0
  _is "$(PARENT='{}' BASE_BRANCH=develop _ctx "$root")" "base=develop int= src=default uat=per-ticket merge=" || ok=0
  [ "$ok" = 1 ]
}

# Round R of the 6b review (R-S1), the reviewer's scenario: TID moved from
# epic OLD-1 to $EPIC; a person confirmed OLD-1's loosening (Branch
# epic/old, no Merge Policy, UAT epic). fleetd's record for TID is still
# OLD-1's. The confirm is not TID's: $EPIC's branch and the stricter Merge
# Policy and UAT policy, in every reader. With no parent (lost) or the same
# epic, the confirm counts.
test_confirm_of_another_epic_does_not_count() {
  local ok=1 root
  root=$(_root epic/new per-ticket manual)
  FACTS_EPIC=OLD-1 _facts "$root" verified "" epic epic/old 1
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=per-ticket merge=manual" || ok=0
  _is "$(_call "$root" resolve_merge_policy "$TID")" manual || ok=0
  _is "$(_call "$root" resolve_uat_policy "$TID")" per-ticket || ok=0
  _is "$(_call "$root" branch_cf_uat_policy "$TID" per-ticket)" per-ticket || ok=0
  _is "$(_call "$root" uat_decide_trigger --ticket "$TID" --policy per-ticket --uat-url http://uat.test)" pr-review-pass-uat || ok=0
  # A stricter control value still counts (stricter-of, not today's alone).
  FACTS_EPIC=OLD-1 _facts "$root" verified "" per-ticket epic/old 1
  (
    export REPOS_ROOT="$root"
    # shellcheck source=../manifest-write.sh
    source "$CFF_LIB_DIR/manifest-write.sh"
    write_epic_manifest "$EPIC" epic/new epic on-all-children-done "[\"$TID\"]" >/dev/null
  )
  _is "$(_ctx "$root")" "base=epic/new int=epic/new src=epic-directive uat=per-ticket merge=on-all-children-done" || ok=0
  FACTS_EPIC=OLD-1 _facts "$root" verified manual epic epic/old 1
  _is "$(_call "$root" resolve_merge_policy "$TID")" manual || ok=0
  # Lost parent: no tracker parent, so the confirm counts.
  FACTS_EPIC=OLD-1 _facts "$root" verified "" epic epic/old 1
  _is "$(PARENT='{}' _ctx "$root")" "base=epic/old int=epic/old src=epic-directive uat=epic merge=" || ok=0
  # The same epic: the confirm counts.
  _facts "$root" verified "" epic epic/old 1
  _is "$(_ctx "$root")" "base=epic/old int=epic/old src=epic-directive uat=epic merge=" || ok=0
  _is "$(_call "$root" resolve_merge_policy "$TID")" "" || ok=0
  _is "$(_call "$root" resolve_uat_policy "$TID")" epic || ok=0
  [ "$ok" = 1 ]
}

# Round R2 of the 6b review (N-c): resolve_uat_policy has already resolved
# the ticket's epic, so a confirmed directive does not look it up again.
# resolve_ticket_epic is a counting stub; the answer is unchanged.
test_uat_policy_resolves_the_epic_once() {
  local ok=1 root out
  root=$(_root epic/new per-ticket manual)
  _facts "$root" verified "" epic epic/old 1
  out=$(
    export REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts"
    # shellcheck source=../branch-resolve.sh
    source "$CFF_LIB_DIR/branch-resolve.sh"
    resolve_ticket_epic() {
      echo x >>"$root/epic-lookups"
      printf '%s\n' "$EPIC"
    }
    resolve_uat_policy "$TID"
  )
  _is "$out" epic || ok=0
  _is "$(wc -l <"$root/epic-lookups" | tr -d ' ')" 1 || ok=0
  [ "$ok" = 1 ]
}

test_verified_empty_branch_is_the_default() {
  local root ok=1
  root=$(_root epic/old per-ticket manual)
  _facts "$root" verified "" per-ticket "" 1
  _is "$(BASE_BRANCH=develop _ctx "$root")" "base=develop int= src=default uat=per-ticket merge=" || ok=0
  [ "$ok" = 1 ]
}

# ── unverified, none and bad values are ignored ─────────────────────────────

test_unverified_and_none_are_ignored() {
  local root ok=1 state want
  root=$(_root epic/old epic manual)
  want="base=epic/old int=epic/old src=epic-directive uat=epic merge=manual"
  for state in unverified none; do
    _facts "$root" "$state" "" per-ticket epic/new 1
    _is "$(_ctx "$root")" "$want" || ok=0
    _is "$(_call "$root" resolve_merge_policy "$TID")" manual || ok=0
    _is "$(_call "$root" resolve_uat_policy "$TID")" epic || ok=0
  done
  [ "$ok" = 1 ]
}

test_bad_values_are_ignored() {
  local root ok=1 want spec
  root=$(_root epic/old epic manual)
  want="base=epic/old int=epic/old src=epic-directive uat=epic merge=manual"
  # One bad value of the five: the whole directive reads as `none`.
  for spec in "verified|yolo|epic|epic/new|1" "verified||sometimes|epic/new|1" \
    "verified||epic|Epic/New|1" "verified||epic|epic/../x|1" "verified||epic|epic/new/|1" \
    "verified||epic|epic/new|2" "verified||epic|epic/new|-" "trusted||epic|epic/new|1" \
    "-||epic|epic/new|1"; do
    IFS='|' read -r s m u b c <<<"$spec"
    _facts "$root" "$s" "$m" "$u" "$b" "$c"
    _is "$(_ctx "$root")" "$want" || {
      echo "  spec $spec" >&2
      ok=0
    }
  done
  # Review of 6b-D: a verified record names its epic (CONTROL_DIRECTIVE_EPIC).
  for spec in - "" "E 1" "-x" "a/b"; do
    FACTS_EPIC="$spec" _facts "$root" verified "" epic epic/new 1
    [ -n "$spec" ] || sed -i 's/^CONTROL_DIRECTIVE_EPIC=.*/CONTROL_DIRECTIVE_EPIC=/' "$root/facts/$TID.facts"
    _is "$(_ctx "$root")" "$want" || {
      echo "  epic '$spec'" >&2
      ok=0
    }
  done
  [ "$ok" = 1 ]
}

test_load_checks_the_values() {
  local root ok=1 got
  root=$(_root epic/old epic manual)
  _facts "$root" verified on-all-children-done epic epic/new 1
  got=$(
    export FLEET_CONTROL_FACTS_DIR="$root/facts"
    # shellcheck source=../control-facts.sh
    source "$CFF_LIB_DIR/control-facts.sh"
    control_facts_load "$TID" || exit 1
    echo "$CONTROL_DIRECTIVE_STATE/$CONTROL_MERGE_POLICY/$CONTROL_UAT_POLICY/$CONTROL_INTEGRATION_BRANCH/$CONTROL_DIRECTIVE_CONFIRMED"
  )
  _is "$got" "verified/on-all-children-done/epic/epic/new/1" || ok=0
  # unverified carries no values; a bad value is `none`; never a refusal.
  _facts "$root" unverified manual epic epic/new 1
  got=$(
    export FLEET_CONTROL_FACTS_DIR="$root/facts"
    source "$CFF_LIB_DIR/control-facts.sh"
    control_facts_load "$TID" || exit 1
    echo "$CONTROL_DIRECTIVE_STATE/$CONTROL_MERGE_POLICY/$CONTROL_UAT_POLICY/$CONTROL_INTEGRATION_BRANCH/$CONTROL_DIRECTIVE_CONFIRMED"
  )
  _is "$got" "unverified////0" || ok=0
  _facts "$root" verified yolo epic epic/new 1
  got=$(
    export FLEET_CONTROL_FACTS_DIR="$root/facts"
    source "$CFF_LIB_DIR/control-facts.sh"
    control_facts_load "$TID" || exit 1
    echo "$CONTROL_DIRECTIVE_STATE/$CONTROL_MERGE_POLICY/$CONTROL_UAT_POLICY/$CONTROL_INTEGRATION_BRANCH/$CONTROL_DIRECTIVE_CONFIRMED/$CONTROL_FACTS_STATE"
  )
  _is "$got" "none////0/ok" || ok=0
  [ "$ok" = 1 ]
}

# ── --branch stays first ────────────────────────────────────────────────────

test_branch_flag_stays_first() {
  local root ok=1
  root=$(_root epic/old per-ticket manual)
  _facts "$root" verified "" per-ticket epic/new 1
  _is "$(_ctx "$root" --branch epic/override)" \
    "base=epic/override int=epic/override src=flag uat=per-ticket merge=" || ok=0
  [ "$ok" = 1 ]
}

# ── UAT policy: stricter until a person confirmed ───────────────────────────

test_uat_stricter_until_confirmed() {
  local ok=1 spec mf cu cc want root got trig
  # manifest uat | control uat | confirmed | want
  for spec in "epic|per-ticket|0|per-ticket" "per-ticket|epic|0|per-ticket" \
    "epic|epic|0|epic" "epic||0|per-ticket" "per-ticket|epic|1|epic" \
    "epic|per-ticket|1|per-ticket" "epic||1|per-ticket"; do
    IFS='|' read -r mf cu cc want <<<"$spec"
    root=$(_root epic/one "$mf" manual)
    _facts "$root" verified manual "$cu" epic/one "$cc"
    got=$(_call "$root" resolve_uat_policy "$TID")
    _is "$got" "$want" || {
      echo "  resolve_uat_policy $spec" >&2
      ok=0
    }
    got=$(_ctx "$root")
    _is "${got#*uat=}" "$want merge=manual" || {
      echo "  resolve_branch_context $spec" >&2
      ok=0
    }
    # Decision time: the env file's policy (the manifest's at the start)
    # is judged against fleetd's again.
    got=$(_call "$root" branch_cf_uat_policy "$TID" "$mf")
    _is "$got" "$want" || {
      echo "  branch_cf_uat_policy $spec" >&2
      ok=0
    }
    trig=pr-review-pass-done
    [ "$want" = epic ] && trig=pr-review-pass-merge-pending
    [ "$want" = epic ] || trig=pr-review-pass-uat
    got=$(_call "$root" uat_decide_trigger --ticket "$TID" --policy "$mf" --uat-url http://uat.example --merge-pending)
    _is "$got" "$trig" || {
      echo "  uat_decide_trigger $spec" >&2
      ok=0
    }
  done
  [ "$ok" = 1 ]
}

test_uat_policy_guard_reads_control() {
  local ok=1 root rc
  root=$(_root epic/one epic manual)
  # Manifest and env say epic; fleetd's verified, unconfirmed per-ticket
  # wins (stricter): a UAT run is allowed.
  _facts "$root" verified manual per-ticket epic/one 0
  rc=0
  (cd "$WORK" && REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts" UAT_POLICY=epic \
    bash "$CFF_LIB_DIR/uat-policy-guard.sh" "$TID" --env uat >/dev/null 2>&1) || rc=$?
  _is "$rc" 0 || ok=0
  # A confirmed epic policy refuses the UAT run even with UAT_POLICY=per-ticket.
  _facts "$root" verified manual epic epic/one 1
  rc=0
  (cd "$WORK" && REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts" UAT_POLICY=per-ticket \
    LOG_FILE="$WORK/guard.log" bash "$CFF_LIB_DIR/uat-policy-guard.sh" "$TID" --env uat >/dev/null 2>&1) || rc=$?
  _is "$rc" 3 || ok=0
  # Flag off: today's (UAT_POLICY=per-ticket proceeds).
  rc=0
  (cd "$WORK" && REPOS_ROOT="$root" UAT_POLICY=per-ticket \
    bash "$CFF_LIB_DIR/uat-policy-guard.sh" "$TID" --env uat >/dev/null 2>&1) || rc=$?
  _is "$rc" 0 || ok=0
  [ "$ok" = 1 ]
}

# ── merge_blocked_reason ────────────────────────────────────────────────────

test_merge_rule_reads_the_verified_merge_policy() {
  local ok=1 root got
  root=$(_root epic/one per-ticket manual)
  # A confirmed loosening: control says empty, the env file still `manual`.
  _facts "$root" verified "" per-ticket epic/one 1
  got=$(AUTONOMY=auto MERGE_POLICY=manual _call "$root" merge_blocked_reason --skip-complexity "$TID")
  _is "$got" "" || ok=0
  _facts "$root" unverified "" per-ticket epic/one 1
  got=$(AUTONOMY=auto MERGE_POLICY=manual _call "$root" merge_blocked_reason --skip-complexity "$TID")
  _is "$got" "epic Branch Directive Merge Policy: manual requires human merge" || ok=0
  # A verified control Merge Policy blocks with an empty env file value.
  _facts "$root" verified on-all-children-done per-ticket epic/one 0
  got=$(AUTONOMY=auto MERGE_POLICY="" _call "$root" merge_blocked_reason --skip-complexity "$TID")
  _is "$got" "epic Branch Directive Merge Policy: on-all-children-done requires human merge" || ok=0
  # Standalone (no AUTONOMY): resolve_merge_policy reads control too.
  _facts "$root" verified "" per-ticket epic/one 1
  got=$(AUTONOMY="" MERGE_POLICY="" _call "$root" merge_blocked_reason --skip-complexity "$TID")
  _is "$got" "" || ok=0
  [ "$ok" = 1 ]
}

# ── flag off, set -u, and an older lib (P16, F15) ───────────────────────────

test_flag_off_under_set_u() {
  local ok=1 root got
  root=$(_root epic/old epic manual)
  _facts "$root" verified "" per-ticket epic/new 1 # never read
  got=$(
    set -u
    cd "$WORK" || exit 1
    unset FLEET_CONTROL_FACTS_DIR CONTROL_DIRECTIVE_STATE CONTROL_DIRECTIVE_CONFIRMED
    export REPOS_ROOT="$root"
    source "$CFF_LIB_DIR/branch-resolve.sh"
    a=$(resolve_branch_context "$TID" --title "Directive child" --parent-json "$PARENT" 2>&1 |
      grep -E 'BASE_BRANCH|UAT_POLICY|MERGE_POLICY' | tr -s ' \n' ' ')
    echo "$a|$(resolve_uat_policy "$TID")|$(resolve_merge_policy "$TID")|$(uat_decide_trigger --ticket "$TID" --uat-url http://uat.example)|$(branch_cf_uat_policy "$TID" per-ticket)"
  )
  _is "$got" " BASE_BRANCH: epic/old UAT_POLICY: epic MERGE_POLICY: manual |epic|manual|pr-review-pass-done|per-ticket" || ok=0
  [ "$ok" = 1 ]
}

test_control_facts_lib_absent() {
  local ok=1 root lib err got
  root=$(_root epic/old epic manual)
  _facts "$root" verified "" per-ticket epic/new 1
  lib="$WORK/oldlib"
  rm -rf "$lib"
  mkdir -p "$lib"
  cp "$CFF_LIB_DIR"/*.sh "$lib/"
  rm -f "$lib/control-facts.sh"
  err="$WORK/oldlib.err"
  got=$(
    set -u
    exec 2>"$err"
    export REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts"
    source "$lib/branch-resolve.sh"
    echo "$(resolve_uat_policy "$TID")|$(resolve_merge_policy "$TID")"
  )
  _is "$got" "epic|manual" || ok=0
  grep -q 'lib/control-facts.sh is not next to branch-resolve.sh' "$err" || {
    echo "  no stderr line about the older lib" >&2
    ok=0
  }
  [ "$ok" = 1 ]
}

# Review of 6b-D (N1): the UAT readers in $(...) do not repeat the older-lib
# line on every call (the told-once flag does not survive a subshell).
test_older_lib_line_not_repeated_by_uat_readers() {
  local ok=1 root lib err n
  root=$(_root epic/old epic manual)
  _facts "$root" verified "" per-ticket epic/new 1
  lib="$WORK/oldlib2"
  rm -rf "$lib"
  mkdir -p "$lib"
  cp "$CFF_LIB_DIR"/*.sh "$lib/"
  rm -f "$lib/control-facts.sh"
  err="$WORK/oldlib2.err"
  (
    exec 2>"$err"
    export REPOS_ROOT="$root" FLEET_CONTROL_FACTS_DIR="$root/facts"
    source "$lib/branch-resolve.sh"
    for _ in 1 2 3; do
      uat_decide_trigger --ticket "$TID" --uat-url http://uat.example >/dev/null
      uat_decide_trigger --ticket "$TID" --policy epic --uat-url http://uat.example >/dev/null
      : "$(resolve_uat_policy "$TID")"
    done
  )
  n=$(grep -c 'lib/control-facts.sh is not next to branch-resolve.sh' "$err")
  [ "$n" -le 1 ] || {
    echo "  the line came $n times" >&2
    ok=0
  }
  [ "$ok" = 1 ]
}

test_no_facts_file_is_todays() {
  local ok=1 root
  root=$(_root epic/old epic manual)
  mkdir -p "$root/facts"
  _is "$(_ctx "$root")" "base=epic/old int=epic/old src=epic-directive uat=epic merge=manual" || ok=0
  [ "$ok" = 1 ]
}

# ── the names fleetd writes are the names bash reads ────────────────────────

test_names_match_fleetd() {
  local bash_names py_names
  bash_names=$(
    source "$CFF_LIB_DIR/control-facts.sh"
    # shellcheck disable=SC2086
    printf '%s\n' $CONTROL_FACTS_NAMES
  )
  py_names=$(cd "$REPO_ROOT/fleet-controller" &&
    python3 -c 'from fleetd import facts; print("\n".join(facts.FILE_NAMES))')
  _is "$bash_names" "$py_names"
}

_run "verified: integration branch and Merge Policy are fleetd's" test_verified_wins
_run "verified with an empty Branch: the default branch" test_verified_empty_branch_is_the_default
_run "unverified and none: the manifest's values" test_unverified_and_none_are_ignored
_run "a bad value: the manifest's values, never a refusal" test_bad_values_are_ignored
_run "control_facts_load checks the six directive values" test_load_checks_the_values
_run "Merge Policy: stricter until a person confirmed (D-S1)" test_merge_stricter_until_confirmed
_run "a re-parented ticket: today's branch until confirmed (D-S1)" test_reparented_ticket_keeps_todays_until_confirmed
_run "a confirm of another epic does not count (round R, R-S1)" test_confirm_of_another_epic_does_not_count
_run "resolve_uat_policy resolves the epic once (round R2, N-c)" test_uat_policy_resolves_the_epic_once
_run "--branch stays first" test_branch_flag_stays_first
_run "UAT policy: stricter until a person confirmed" test_uat_stricter_until_confirmed
_run "uat-policy-guard.sh reads fleetd's directive" test_uat_policy_guard_reads_control
_run "merge_blocked_reason: the verified Merge Policy" test_merge_rule_reads_the_verified_merge_policy
_run "flag off under set -u: today's values" test_flag_off_under_set_u
_run "lib/control-facts.sh absent: today's values and one line" test_control_facts_lib_absent
_run "older lib: the UAT readers do not repeat its line (N1)" test_older_lib_line_not_repeated_by_uat_readers
_run "no facts file: today's values" test_no_facts_file_is_todays
_run "CONTROL_FACTS_NAMES is fleetd's FILE_NAMES" test_names_match_fleetd

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
