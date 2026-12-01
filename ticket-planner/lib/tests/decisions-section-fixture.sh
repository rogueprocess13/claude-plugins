#!/usr/bin/env bash
# decisions-section-fixture.sh — the fixture initiative of the Decisions
# section suites (planner-decisions-report B4/B5): test-planner-decisions-section.sh
# and test-planner-decisions-e2e.sh. Sourced, never run, after planner-state.sh
# with REPOS_ROOT set.
#
#   build_init <id> <marked:yes|no>   specs zero, one, five (table notes) and
#                                     legacy (numbered notes); five parameters,
#                                     one untyped Open Question, Crosscheck done
#                                     and an EpicGen EPIC_ID=CRE-10 line.

# _spec <dir> <slug> <tc-text> <scope-extra> <notes:table|numbered>
_spec() {
  local d="$1" slug="$2" tc="$3" scope="$4" mode="$5" notes
  if [ "$mode" = table ]; then
    notes="## Verification Notes

| Criterion | Role | Test data | Navigation path | Expected | Verifiable |
|---|---|---|---|---|---|
| The export finishes | finance user | none | | done | yes |"
  else
    notes="## Test Data Prerequisites

Five invoices exist for the finance account.

## Verification Notes

1. Role: finance user. Test data: five invoices."
  fi
  cat >"${d}/${slug}.md" <<SPEC
# ${slug}

## Title

Export step ${slug}

## Description

## Summary

Export step ${slug}, in plain language.

## Outcome

**Serves:** O1

**Outcome:** Invoices can be exported.

## Technical Context

${tc}

## Acceptance Criteria

- [ ] The export finishes

## Scope

| Layer | Service | Area |
|---|---|---|
| FE | web | invoices |
${scope}

## Related Tickets

None

## Labels

planned, feature

## Signals

\`\`\`json
{"services_identified": 1, "symbols_resolved": 1, "prior_art_found": true, "Strategy": "Balanced", "Decision": "Export", "AffectedServices": "web", "TargetSymbols": "x:web/x.ts:1", "Kind": "business", "Serves": ["O1"], "Enables": []}
\`\`\`

${notes}
SPEC
}

# build_init <id> <marked:yes|no>
build_init() {
  local id="$1" d s
  planner_state_init "$id" "decisions section test" >/dev/null 2>&1
  d="$(planner_initiative_dir "$id")/artifacts"
  s="${d}/specs"
  mkdir -p "$s" "${d}/answers"
  {
    printf '2026-12-01T00:00:00Z|META|contract|start|specify-parameters-v1\n'
    [ "$2" = yes ] && printf '2026-12-01T00:00:00Z|META|contract|start|decisions-section-v1\n'
    printf '2026-12-01T00:00:01Z|Crosscheck|check|start|\n'
    printf '2026-12-01T00:00:02Z|Crosscheck|check|done|clean\n'
    printf '2026-12-01T00:00:05Z|EpicGen|create|done|EPIC_ID=CRE-10\n'
  } >>"$(planner_state_log "$id")"
  cat >"${d}/proposal.md" <<'EOF'
# Proposal

## Business Outcomes

### O1 — Totals
**Outcome:** Accountants see the totals.

### O2 — Sign-off
**Outcome:** Deferred decision: should the Branch Directive name a UAT Policy for exports?

## Parameters

| Name | Key | Kind | Default | Value | Source |
|---|---|---|---|---|---|
| Idle session timeout | `auth.session_idle_minutes` | duration | 30 minutes | 30 minutes | human:r2:client |
| Payment retries | `payments.retry_attempts` | failure | — | 3 attempts | architecture:"retries 3 attempts with backoff" |
| Export row limit | `export.max_rows` | limit | 500 | 500 | default |
| Refund policy | `billing.refund_policy` | policy | — | NEEDS_HUMAN_DECISION — which refund policy? | — |
| Cache lifetime | `cache.ttl_minutes` | duration | 10 minutes | 10 minutes | default |

## Risks

None.
EOF
  printf '# Architecture\n\nThe payment client retries 3 attempts with backoff before giving up.\n' >"${d}/architecture.md"
  printf '{"round": 2, "answers": [{"binding": "specify-param:auth.session_idle_minutes", "role": "client", "value": "30 minutes"}]}\n' \
    >"${d}/answers/round-2.json"
  printf '# Consensus\n\n## Open Questions\n\n- Who approves refunds over the limit?\n\n## Readiness\n\nready-for-spec\n' \
    >"${d}/consensus.md"
  _spec "$s" zero "- Route \`GET /api/export\`." "" table
  _spec "$s" one "- Route \`GET /api/export/one\`." \
    "
- Assumption: The export keeps the current column order." table
  _spec "$s" five "- Uses \`auth.session_idle_minutes\`, \`payments.retry_attempts\`, \`export.max_rows\` and \`billing.refund_policy\`." \
    "
- Assumption: Exports run in the browser time zone." table
  _spec "$s" legacy "- Reads \`export.max_rows\`." "" numbered
  printf '# Spec Index\n' >"${s}/INDEX.md"
}
