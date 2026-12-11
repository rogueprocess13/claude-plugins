#!/usr/bin/env bash
# test-control-facts-off-gate.sh — frozen fixture gate.tsv
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# gate-check.sh --mode entry, reapprove and implement, run as its own process
# over mode x class x open [needs-human] count x manifest state (which also
# carries the plan binding). Each row records the exit code, stdout and
# stderr, the pipeline-log lines the run added, the flow.sh calls it made,
# the outbox events and the manifest after. Recorded on main before any
# caller reads control facts; later slices must reproduce it byte for byte
# with FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-gate.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=gate.tsv
CFF_KIND=file
CFF_SOURCES="lib/gate-check.sh lib/dor-check.sh lib/events.sh lib/autonomy.sh lib/plan-binding.sh lib/manifest-read.sh lib/manifest-write.sh lib/notes-parse.sh"

TID=CRE-47
MODES="auto semi-auto manual"
CLASSES="simple complex"
OPENS="0 1"
# none: no manifest; fresh: a manifest with no approval (stage Approve);
# policy: a policy approval at Ready; human: a person's approval at Ready,
# bound to the plan; human-changed: the same, then the plan edited;
# human-review: a person's approval, stage Review (past the approval point).
STATES="none fresh policy human human-changed human-review"
GATES="entry reapprove implement"

# The flow.sh the gate finds in the private HOME: records each call and, for
# a policy human-approve, does to the manifest what the real one does (the
# same stand-in test-gate-check.sh uses).
_mock_flow() {
  local home="$1"
  mkdir -p "$home/.claude/skills/ticket-flow"
  cat >"$home/.claude/skills/ticket-flow/flow.sh" <<EOF
#!/usr/bin/env bash
echo "flow.sh \$*" >>"\$CFF_FLOW_CALLS"
if [ "\${2:-}" = "human-approve" ] && [[ "\$*" == *"--provenance policy"* ]] && [ -n "\${REPOS_ROOT:-}" ]; then
  source "$CFF_LIB_DIR/manifest-write.sh"
  ensure_ticket_manifest "\$1" >/dev/null 2>&1 || exit 0
  set_ticket_approval "\$1" true policy >/dev/null 2>&1 || exit 0
  set_ticket_stage "\$1" Ready >/dev/null 2>&1 || exit 0
  _mp=\$(get_ticket_manifest_path "\$1") || exit 0
  jq '.rev = ((.rev // 0) + 1)' "\$_mp" >"\$_mp.tmp" && mv "\$_mp.tmp" "\$_mp"
fi
exit 0
EOF
  chmod +x "$home/.claude/skills/ticket-flow/flow.sh"
}

# _case_build <dir> <mode> <class> <open> <state>
_case_build() {
  local d="$1" mode="$2" class="$3" open="$4" state="$5"
  local root="$d/root" td="$d/root/$TID--test" plan log="$d/logs/$TID-pipeline.log"
  mkdir -p "$td" "$d/logs" "$d/tmp"
  cat >"$td/context.md" <<'EOF'
# Test Ticket

**Labels:** feature

## Description
1. Test acceptance criterion 1
2. Test acceptance criterion 2

## Steps to Reproduce
1. Go to /handover/
2. Click Send button
3. See error message
EOF
  {
    printf '## Complexity\n**Score:** %s\n' "$class"
    if [ "$open" -gt 0 ]; then
      printf '\n## Open Questions\n- [needs-human] Which payment provider should the refund use?\n'
    fi
  } >"$td/notes.md"
  if [ "$class" = simple ]; then
    plan="$td/simple-fix.md"
    printf '# Simple fix\n\n## Change\nFix the send button.\n\n## Completion Checklist\n- [ ] fix it\n' >"$plan"
  else
    plan="$root/openspec/changes/cre-47-test"
    mkdir -p "$plan"
    printf '# Proposal\n\nRework the handover send flow.\n' >"$plan/proposal.md"
    printf '# Tasks\n\n- [ ] 1.1 rework send\n- [ ] 1.2 tests\n' >"$plan/tasks.md"
  fi
  local type=simple-fix
  [ "$class" = complex ] && type=openspec
  {
    echo "2026-06-05T10:00:00Z|META|schema|info|1"
    echo "2026-06-05T10:00:00Z|META|title|info|ID:$TID -- Test Ticket"
    echo "2026-06-05T10:00:00Z|META|autonomy|info|$mode"
    echo "2026-06-05T10:00:01Z|APPRAISE|appraise|done|complexity=$class"
    echo "2026-06-05T10:00:02Z|META|artifact|info|plan:$plan"
    echo "2026-06-05T10:00:02Z|EXEC|create-artifact|done|$type"
  } >"$log"
  printf '{"id":"%s","identifier":"%s","title":"Test","description":"Fix the send button.","labels":{"nodes":[]}}\n' \
    "$TID" "$TID" >"$d/issue.json"

  [ "$state" = none ] && return 0
  (
    cd "$root" || exit 1
    export REPOS_ROOT="$root" USER=tester
    # shellcheck source=../manifest-write.sh
    source "$CFF_LIB_DIR/manifest-write.sh"
    # shellcheck source=../plan-binding.sh
    source "$CFF_LIB_DIR/plan-binding.sh"
    ensure_ticket_manifest "$TID" >/dev/null 2>&1 || exit 1
    case "$state" in
    fresh) set_ticket_stage "$TID" Approve >/dev/null ;;
    policy)
      set_ticket_approval "$TID" true policy >/dev/null
      set_ticket_stage "$TID" Ready >/dev/null
      ;;
    human | human-changed | human-review)
      set_ticket_approval "$TID" true human >/dev/null
      set_ticket_stage "$TID" Ready >/dev/null
      set_ticket_approved_plan "$TID" "$(plan_binding_compute "$TID" --log-file "$log")" tester >/dev/null
      [ "$state" = human-review ] && set_ticket_stage "$TID" Review >/dev/null
      if [ "$state" = human-changed ]; then
        if [ -d "$plan" ]; then
          printf -- '- [ ] 1.3 also rework receive\n' >>"$plan/tasks.md"
        else
          printf -- 'Also fix the receive button.\n' >>"$plan"
        fi
      fi
      ;;
    esac
  ) || return 1
}

_enc() { sed -e 's/\t/\\t/g' | awk 'BEGIN{ORS=""} NR>1{print "\\n"} {print}'; }

_cff_record() {
  local out="$1" gate home
  home="$CFF_WORK/home"
  cff_home "$home"
  _mock_flow "$home"
  {
    printf '# gate-check.sh with FLEET_CONTROL_FACTS unset, per case. Recorded by\n'
    printf '# test-control-facts-off-gate.sh --record; never edited by hand.\n'
    printf '# Multi-line cells: "\\n" between lines. @WS@ is the case folder, @TS@ a time.\n'
    printf '# gate\tmode\tclass\topen\tstate\texit\tstdout\tstderr\tlog_added\tflow_calls\toutbox\tmanifest_after\n'
  } >"$out"
  # One worker per gate mode, each in its own case folder; joined in order.
  for gate in $GATES; do
    _record_gate "$gate" "$home" >"$CFF_WORK/rows.$gate" &
  done
  wait
  for gate in $GATES; do
    [ -s "$CFF_WORK/rows.$gate" ] || return 1
    cat "$CFF_WORK/rows.$gate" >>"$out"
  done
}

_record_gate() {
  local gate="$1" home="$2" mode class open state d n rc log
  {
    for mode in $MODES; do
      for class in $CLASSES; do
        for open in $OPENS; do
          for state in $STATES; do
            d="$CFF_WORK/c-$gate"
            rm -rf "$d"
            mkdir -p "$d"
            _case_build "$d" "$mode" "$class" "$open" "$state" || return 1
            : >"$d/flow-calls"
            log="$d/logs/$TID-pipeline.log"
            n=$(wc -l <"$log")
            local logarg="$log"
            [ "$gate" = implement ] && logarg=-
            rc=0
            (cd "$d/root" && env -i HOME="$home" PATH="$home/bin:/usr/bin:/bin" TZ=UTC LC_ALL=C USER=tester \
              REPOS_ROOT="$d/root" FLEET_PIPELINE_LOG_DIR="$d/logs" TICKET_TMP_DIR="$d/tmp" \
              CLAUDE_SKILLS_LIB="$home/.claude/skills/lib" CFF_ISSUE_JSON="$d/issue.json" \
              CFF_FLOW_CALLS="$d/flow-calls" TAP_LOG="$log" \
              bash "$CFF_LIB_DIR/gate-check.sh" "$TID" "$logarg" "$d/logs/$TID-heartbeat.log" --mode "$gate" \
              >"$d/stdout" 2>"$d/stderr") || rc=$?
            local mf
            mf=$(find "$d/root/.ticket-auto" -path "*tickets/$TID/planner/manifest.json" 2>/dev/null | head -1)
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
              "$gate" "$mode" "$class" "$open" "$state" "$rc" \
              "$(cff_norm "$d" <"$d/stdout" | _enc)" \
              "$(cff_norm "$d" <"$d/stderr" | _enc)" \
              "$(tail -n +"$((n + 1))" "$log" | cff_norm "$d" | _enc)" \
              "$(cff_norm "$d" <"$d/flow-calls" 2>/dev/null | _enc)" \
              "$(jq -cS 'del(.seq)' "$d/logs/$TID-outbox.jsonl" 2>/dev/null | cff_norm "$d" | _enc)" \
              "$(if [ -n "$mf" ]; then jq -cS . "$mf" | cff_norm "$d"; else echo absent; fi)"
          done
        done
      done
    done
  }
}

cff_main "$@"
