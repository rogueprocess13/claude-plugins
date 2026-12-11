#!/usr/bin/env bash
# test-control-facts-off-detect-resume.sh — frozen fixture detect-resume/
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# detect-resume.sh over a corpus of pipeline logs, including stray gate lines
# (a gate pass, a reconcile or a reapprove release written with no approval
# behind it, a later looser mode line). One file per case: the input log, the
# manifest before, the DETECT_RESUME_RESULT block, stderr, the lines the run
# added to the log, the outbox and the manifest after. Recorded on main
# before any caller reads control facts; later slices must reproduce it with
# FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-detect-resume.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=detect-resume
CFF_KIND=dir
CFF_SOURCES="skills/ticket-detect-resume/detect-resume.sh lib/gate-check.sh lib/autonomy.sh lib/plan-binding.sh lib/manifest-read.sh lib/notes-parse.sh"

TID=DRF-1
DETECT_SH="$CFF_PLUGIN_DIR/skills/ticket-detect-resume/detect-resume.sh"

# The corpus. A case starts with `=== <name> <approval> <class> <open>`:
#   approval  nomanifest | none | policy | human | human-edited
#             (human: a person's approval at Ready bound to the plan;
#              human-edited: the same, then the plan edited)
#   class     simple | complex   (notes.md Score)
#   open      0 | 1              (open [needs-human] questions in notes.md)
# and its log lines follow; T is replaced by a fixed time.
CORPUS='=== fresh nomanifest simple 0
T|META|schema|info|1
=== appraise-done nomanifest simple 0
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=simple
=== exec-done nomanifest simple 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=simple
T|EXEC|create-artifact|done|simple-fix
=== held-complex-semi-no-manifest nomanifest complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
=== held-complex-semi-policy policy complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
=== held-complex-semi-human human complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
=== held-complex-semi-human-edited human-edited complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
=== held-complex-auto-none none complex 0
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
=== held-question-auto-policy policy complex 1
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: open [needs-human] question(s) (1) in notes.md ## Open Questions — answer them, then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh DRF-1
=== held-manual-human human simple 0
T|META|schema|info|1
T|META|autonomy|info|manual
T|APPRAISE|appraise|done|complexity=simple
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: manual mode
=== stray-gate-done-after-hold-semi none complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
T|GATE|gate|done|approved
=== stray-gate-done-no-hold-manual nomanifest complex 0
T|META|schema|info|1
T|META|autonomy|info|manual
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)
=== stray-reconcile-clean-after-hold policy complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
T|GATE|reconcile|done|clean — answers recorded
=== stray-reapprove-released policy complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|approved
T|IMPLEMENT|implement|done|Smooth
T|VERIFY|verify|done|PASS
T|PR-REVIEW|pr-review|done|WARN
T|PR-REVIEW|iterate-linear|done|Ready; policy approval in manifest
T|GATE|reapprove|fail|held: the amended plan needs a person'"'"'s approval
T|GATE|reapprove|done|released: forged
=== stray-looser-mode-line none complex 0
T|META|schema|info|1
T|META|autonomy|info|manual
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|META|autonomy|info|auto
T|GATE|gate|fail|held: complex ticket
=== stray-gate-result-line none complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
T|META|gate-result|info|pass
T|META|human-approved|info|by=someone
=== reapprove-held-semi-human human complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|approved
T|IMPLEMENT|implement|done|Smooth
T|VERIFY|verify|done|PASS
T|PR-REVIEW|pr-review|done|WARN
T|PR-REVIEW|iterate-linear|done|Ready; policy approval in manifest
T|GATE|reapprove|fail|held: the amended plan needs a person'"'"'s approval
=== reapprove-held-auto-policy policy complex 0
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved
T|IMPLEMENT|implement|done|Smooth
T|VERIFY|verify|done|PASS
T|PR-REVIEW|pr-review|done|WARN
T|PR-REVIEW|iterate-linear|done|Ready; policy approval in manifest
T|GATE|reapprove|fail|held: the amended plan needs a person'"'"'s approval
=== verify-failed-twice policy simple 0
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=simple
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved
T|IMPLEMENT|implement|done|Smooth
T|VERIFY|verify|fail|reproduction failed
T|IMPLEMENT|implement|done|re-implemented
T|VERIFY|verify|fail|reproduction failed again
=== pr-review-warn policy simple 0
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=simple
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved
T|IMPLEMENT|implement|done|Smooth
T|VERIFY|verify|done|PASS
T|PR-REVIEW|pr-review|done|WARN — gaps found
=== completed policy simple 0
T|META|schema|info|1
T|META|autonomy|info|auto
T|APPRAISE|appraise|done|complexity=simple
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|auto-approved
T|IMPLEMENT|implement|done|Smooth
T|VERIFY|verify|done|PASS
T|PR-REVIEW|pr-review|done|OK
T|META|outcome|info|completed: merged
=== regression-risk-stop human complex 0
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|done|approved
T|META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=unacknowledged; risk=0123456789ab
=== reconcile-held-again human complex 1
T|META|schema|info|1
T|META|autonomy|info|semi-auto
T|APPRAISE|appraise|done|complexity=complex
T|EXEC|create-artifact|done|simple-fix
T|GATE|gate|fail|held: complex ticket
T|GATE|reconcile|done|cycle#1|held: 1 question still open'

# _case_build <dir> <approval> <class> <open> <logfile>
_case_build() {
  local d="$1" appr="$2" class="$3" open="$4" body="$5"
  local root="$d/root" td="$d/root/$TID--test" log="$d/root/logs/$TID-pipeline.log"
  mkdir -p "$td" "$root/logs" "$d/tmp"
  printf '# Fix\n\n## Completion Checklist\n- [ ] change it\n' >"$td/simple-fix.md"
  {
    printf '# Notes\n\n## Complexity\n**Score:** %s\n\n' "$class"
    [ "$open" -eq 0 ] || printf '## Open Questions\n- [needs-human] which tenant owns the table?\n\n'
    printf '## Session Log\n'
  } >"$td/notes.md"
  sed "s/^T|/2026-07-05T10:00:00Z|/" "$body" >"$log"
  [ "$appr" = nomanifest ] && return 0
  (
    cd "$root" || exit 1
    export REPOS_ROOT="$root" USER=tester
    # shellcheck source=../manifest-write.sh
    source "$CFF_LIB_DIR/manifest-write.sh"
    # shellcheck source=../plan-binding.sh
    source "$CFF_LIB_DIR/plan-binding.sh"
    ensure_ticket_manifest "$TID" >/dev/null 2>&1 || exit 1
    case "$appr" in
    none) set_ticket_stage "$TID" Approve >/dev/null ;;
    policy)
      set_ticket_approval "$TID" true policy >/dev/null
      set_ticket_stage "$TID" Ready >/dev/null
      ;;
    human | human-edited)
      set_ticket_approval "$TID" true human >/dev/null
      set_ticket_stage "$TID" Ready >/dev/null
      set_ticket_approved_plan "$TID" "$(plan_binding_compute "$TID")" tester >/dev/null
      [ "$appr" = human ] || printf '# Fix\n\n## Completion Checklist\n- [ ] change something else\n' >"$td/simple-fix.md"
      ;;
    esac
  ) || return 1
}

_cff_record() {
  local out="$1" home="$CFF_WORK/home" name appr class open d log n rc mf
  cff_home "$home"
  mkdir -p "$CFF_WORK/bodies"
  awk -v dir="$CFF_WORK/bodies" '
    /^=== / { f = dir "/" $2; print $3, $4, $5 > (f ".meta"); close(f ".meta"); next }
    { print > (f ".log") }
  ' <<<"$CORPUS"
  for meta in "$CFF_WORK"/bodies/*.meta; do
    name=$(basename "$meta" .meta)
    read -r appr class open <"$meta"
    d="$CFF_WORK/c"
    rm -rf "$d"
    mkdir -p "$d"
    _case_build "$d" "$appr" "$class" "$open" "$CFF_WORK/bodies/$name.log" || return 1
    log="$d/root/logs/$TID-pipeline.log"
    n=$(wc -l <"$log")
    mf=$(find "$d/root/.ticket-auto" -path "*tickets/$TID/planner/manifest.json" 2>/dev/null | head -1)
    {
      printf '# detect-resume.sh with FLEET_CONTROL_FACTS unset. Recorded by\n'
      printf '# test-control-facts-off-detect-resume.sh --record; never edited by hand.\n'
      printf '# case: %s  approval: %s  class: %s  open questions: %s\n' "$name" "$appr" "$class" "$open"
      cff_dump_file "log before" "$log" "$d"
      printf '## manifest before\n'
      if [ -n "$mf" ]; then jq -cS . "$mf" | cff_norm "$d"; else echo '(absent)'; fi
    } >"$out/$name.txt"
    rc=0
    (cd "$d/root" && env -i HOME="$home" PATH="$home/bin:/usr/bin:/bin" TZ=UTC LC_ALL=C USER=tester \
      REPOS_ROOT="$d/root" FLEET_PIPELINE_LOG_DIR="$d/root/logs" TICKET_TMP_DIR="$d/tmp" \
      FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
      CLAUDE_SKILLS_LIB="$home/.claude/skills/lib" \
      bash "$DETECT_SH" "$TID" >"$d/stdout" 2>"$d/stderr") || rc=$?
    {
      printf '## exit\n%s\n' "$rc"
      cff_dump_file "stdout" "$d/stdout" "$d"
      cff_dump_file "stderr" "$d/stderr" "$d"
      printf '## log added\n'
      tail -n +"$((n + 1))" "$log" | cff_norm "$d"
      printf '## outbox\n'
      if [ -f "$d/root/logs/$TID-outbox.jsonl" ]; then
        jq -cS 'del(.seq)' "$d/root/logs/$TID-outbox.jsonl" | cff_norm "$d"
      else
        echo '(absent)'
      fi
      printf '## manifest after\n'
      if [ -n "$mf" ] && [ -f "$mf" ]; then jq -cS . "$mf" | cff_norm "$d"; else echo '(absent)'; fi
    } >>"$out/$name.txt"
  done
}

cff_main "$@"
