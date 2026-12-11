#!/usr/bin/env bash
# test-control-facts-off-branch-resolve.sh — frozen fixture branch-resolve/
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# lib/branch-resolve.sh with FLEET_CONTROL_FACTS unset:
#   context.tsv  resolve_branch_context (the branch target) per epic manifest
#                x parent link x --branch override x ticket fetch path
#   policy.tsv   resolve_uat_policy, resolve_merge_policy and
#                uat_decide_trigger per epic manifest
#   merge.tsv    merge_blocked_reason per AUTONOMY x log mode x outcome
#                label x complexity x epic Merge Policy
# Recorded on main before any caller reads control facts; later slices must
# reproduce it with FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-branch-resolve.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=branch-resolve
CFF_KIND=dir
CFF_SOURCES="lib/branch-resolve.sh lib/autonomy.sh lib/manifest-read.sh lib/config.sh"

TID=BRF-7
EPIC=BRF-100
# epic manifest: name|branch|uat_policy|merge_policy ("-" = no manifest)
EPICS='none|-|-|-
branch-only|epic/one|per-ticket
uat-epic|epic/two|epic
merge-manual|epic/three|per-ticket|manual
uat-epic-merge-manual|epic/four|epic|manual
no-branch-merge-manual||per-ticket|manual'
# parent link: none | identifier (parent named by identifier) | uuid (parent
# by tracker UUID; the epic lists the ticket in children[])
LINKS="none identifier uuid"
OVERRIDES="- epic/override"

_root_for() {
  local root="$1" spec="$2" name branch uat merge
  IFS='|' read -r name branch uat merge <<<"$spec"
  rm -rf "$root"
  mkdir -p "$root"
  [ "$branch" = - ] && return 0
  (
    export REPOS_ROOT="$root"
    # shellcheck source=../manifest-write.sh
    source "$CFF_LIB_DIR/manifest-write.sh"
    write_epic_manifest "$EPIC" "$branch" "$uat" "$merge" "[\"$TID\"]" >/dev/null
  )
}

_cff_record() {
  local out="$1" root="$CFF_WORK/root" spec name link ov parent res rc
  export HOME="$CFF_WORK/home"
  cff_home "$HOME"
  export PATH="$HOME/bin:$PATH"
  # shellcheck source=../branch-resolve.sh
  source "$CFF_LIB_DIR/branch-resolve.sh"
  get_issue() {
    [ -f "${CFF_ISSUE_JSON:-}" ] || return 1
    cat "$CFF_ISSUE_JSON"
  }

  {
    printf '# resolve_branch_context with FLEET_CONTROL_FACTS unset. Recorded by\n'
    printf '# test-control-facts-off-branch-resolve.sh --record; never edited by hand.\n'
    printf '# epic\tlink\toverride\tfetch\texit\tresult (one line, fields joined by ;)\tstderr\n'
  } >"$out/context.tsv"
  {
    printf '# resolve_uat_policy, resolve_merge_policy, uat_decide_trigger with FLEET_CONTROL_FACTS unset.\n'
    printf '# epic\tuat_policy\tmerge_policy\ttrigger(--ticket)\ttrigger(--ticket --uat-url)\ttrigger(--ticket --merge-pending)\ttrigger(--policy per-ticket, no url)\n'
  } >"$out/policy.tsv"

  while IFS= read -r spec; do
    name=${spec%%|*}
    _root_for "$root" "$spec"
    export REPOS_ROOT="$root"
    # A ticket manifest names no initiative, so the epic is found by children[].
    (
      source "$CFF_LIB_DIR/manifest-write.sh"
      ensure_ticket_manifest "$TID" >/dev/null 2>&1
    )
    for link in $LINKS; do
      case "$link" in
      none) parent='' ;;
      identifier) parent="{\"id\":\"$EPIC\",\"identifier\":\"$EPIC\",\"description\":\"## Branch Directive\"}" ;;
      uuid) parent='{"id":"6f1c2a52-0000-4000-8000-000000000001","identifier":"","description":"## Branch Directive"}' ;;
      esac
      for ov in $OVERRIDES; do
        for fetch in inline get_issue; do
          local args=("$TID")
          [ "$ov" = - ] || args+=(--branch "$ov")
          if [ "$fetch" = inline ]; then
            args+=(--title "Fix the auth bug")
            [ -z "$parent" ] || args+=(--parent-json "$parent")
            unset CFF_ISSUE_JSON
          else
            export CFF_ISSUE_JSON="$CFF_WORK/issue.json"
            if [ -n "$parent" ]; then
              jq -nc --argjson p "$parent" --arg t "$TID" '{id:$t, identifier:$t, title:"Fix the auth bug", parent:$p}' >"$CFF_ISSUE_JSON"
            else
              jq -nc --arg t "$TID" '{id:$t, identifier:$t, title:"Fix the auth bug", parent:null}' >"$CFF_ISSUE_JSON"
            fi
          fi
          rc=0
          res=$(resolve_branch_context "${args[@]}" 2>"$CFF_WORK/err") || rc=$?
          printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$link" "$ov" "$fetch" "$rc" \
            "$(sed -e 's/^ *//' -e 's/  */ /g' <<<"$res" | paste -sd';')" \
            "$(cff_norm "$CFF_WORK" <"$CFF_WORK/err" | paste -sd';')" >>"$out/context.tsv"
        done
      done
    done
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" \
      "$(resolve_uat_policy "$TID" 2>&1)" "$(resolve_merge_policy "$TID" 2>&1)" \
      "$(uat_decide_trigger --ticket "$TID" --uat-url "" 2>&1)" \
      "$(uat_decide_trigger --ticket "$TID" --uat-url "https://uat.example.test" 2>&1)" \
      "$(uat_decide_trigger --ticket "$TID" --uat-url "" --merge-pending 2>&1)" \
      "$(uat_decide_trigger --policy per-ticket --uat-url "" 2>&1)" >>"$out/policy.tsv"
  done <<<"$EPICS"

  # merge_blocked_reason
  {
    printf '# merge_blocked_reason with FLEET_CONTROL_FACTS unset.\n'
    printf '# AUTONOMY env ("-" unset), log effective mode ("-" no log), outcome labels, notes.md class ("-" none), epic Merge Policy\n'
    printf '# env_autonomy\tlog_mode\toutcome\tclass\tepic\treason\treason(--skip-complexity)\n'
  } >"$out/merge.tsv"
  local envm logm outc cls ep log td
  for ep in none manual; do
    _root_for "$root" "$(if [ "$ep" = none ]; then echo 'none|-|-|-'; else echo 'm|epic/m|per-ticket|manual'; fi)"
    export REPOS_ROOT="$root"
    (
      source "$CFF_LIB_DIR/manifest-write.sh"
      ensure_ticket_manifest "$TID" >/dev/null 2>&1
    )
    td="$root/$TID--merge"
    for cls in simple complex -; do
      rm -rf "$td"
      mkdir -p "$td"
      [ "$cls" = - ] || printf '## Complexity\n**Score:** %s\n' "$cls" >"$td/notes.md"
      for logm in auto semi-auto manual -; do
        for outc in Smooth Rough Smooth,Rough -; do
          log="$CFF_WORK/merge-pipeline.log"
          rm -f "$log"
          if [ "$logm" != - ]; then
            {
              echo "2026-06-05T10:00:00Z|META|schema|info|1"
              echo "2026-06-05T10:00:00Z|META|autonomy|info|$logm"
              if [ "$outc" != - ]; then
                local o
                for o in ${outc//,/ }; do echo "2026-06-05T10:00:01Z|META|outcome-label|info|$o"; done
              fi
            } >"$log"
          fi
          for envm in - auto semi-auto manual; do
            local r1 r2
            if [ "$envm" = - ]; then
              r1=$(cd "$root" && unset AUTONOMY MERGE_POLICY COMPLEXITY TICKET_DIR && merge_blocked_reason --log-file "$log" "$TID" 2>&1)
              r2=$(cd "$root" && unset AUTONOMY MERGE_POLICY COMPLEXITY TICKET_DIR && merge_blocked_reason --skip-complexity --log-file "$log" "$TID" 2>&1)
            else
              r1=$(cd "$root" && unset MERGE_POLICY COMPLEXITY TICKET_DIR && AUTONOMY="$envm" merge_blocked_reason --log-file "$log" "$TID" 2>&1)
              r2=$(cd "$root" && unset MERGE_POLICY COMPLEXITY TICKET_DIR && AUTONOMY="$envm" merge_blocked_reason --skip-complexity --log-file "$log" "$TID" 2>&1)
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$envm" "$logm" "$outc" "$cls" "$ep" "$r1" "$r2" >>"$out/merge.tsv"
          done
        done
      done
    done
  done
}

cff_main "$@"
