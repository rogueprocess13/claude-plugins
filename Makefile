SCRIPTS := $(shell find . -name "*.sh" -not -path "./.git/*")

.PHONY: test test-serial test-lib test-fleetd test-flow lint fmt-check fmt test-grill test-planner-intent-gate check-generated check-test-registration check-skill-size skill-baseline print-test-targets test-durations eval-render eval eval-accept check-evals deep-review deep-review-list deep-review-map

TEST_TARGETS := test-lib test-fleetd test-planner test-flow test-grill test-planner-intent-gate

# `make test` runs every test command from TEST_TARGETS in parallel
# (scripts/run-tests.sh; TEST_JOBS, default nproc; CI splits the same list into
# shards with --shard K/N). `make test-serial` is the
# old one-at-a-time run, for chasing a failure that only shows up in parallel.
# check-evals is a gate like the others: model-free, it never starts an eval.
test: check-generated check-test-registration check-skill-size check-evals
	bash scripts/run-tests.sh $(TEST_TARGETS)

test-serial: check-generated check-test-registration check-skill-size check-evals $(TEST_TARGETS)

# CI's test shards read the target list from here, so it is not repeated in
# .github/workflows/test.yml: run-tests.sh --shard K/4 $(make -s print-test-targets).
print-test-targets:
	@echo $(TEST_TARGETS)

# Re-measure every test command and rewrite scripts/test-durations.tsv, which
# sets run-tests.sh's start order and --shard split. RESULTS="a.tsv b.tsv"
# rebuilds it from existing run-tests.sh results.tsv files (e.g. CI shards')
# without running the suite.
test-durations:
ifdef RESULTS
	bash scripts/update-test-durations.sh $(RESULTS)
else
	d=$$(mktemp -d) && TEST_LOG_DIR="$$d" bash scripts/run-tests.sh $(TEST_TARGETS) && \
	bash scripts/update-test-durations.sh "$$d/results.tsv"
endif

check-generated:
	@echo "=== generated-section drift check ==="
	python3 ticket-auto-pipeline/skills/ticket-flow/gen-dispatch-table.py --check
	python3 ticket-auto-pipeline/skills/ticket-flow/check-diagram-drift.py

# Every test-*.sh / test_*.py / tests/phase*.sh on disk must appear in this
# Makefile (and every one listed must exist) — new test files are not
# auto-discovered, so an unregistered one would silently never run in CI.
check-test-registration:
	@echo "=== test-registration drift check ==="
	bash scripts/tests/test-check-test-registration.sh
	bash scripts/check-test-registration.sh

# Prompt material (skills, agents, skill preambles, personas) may only shrink:
# the gate fails on growth over scripts/skill-size-baseline.tsv, on a new skill
# over 500 body lines / 20,000 bytes, and on its structural rules. Every skill
# PR ends with `make skill-baseline`, which lowers entries and never raises one.
check-skill-size:
	@echo "=== skill-size drift check ==="
	bash scripts/tests/test-check-skill-size.sh
	bash scripts/check-skill-size.sh

skill-baseline:
	bash scripts/check-skill-size.sh --regenerate

# Reviewer eval cases send the prompt the production builder writes: this
# re-renders each case's spawn-prompt.tmpl (GROUP=<plugin>/<group>, or every
# group). scripts/tests/test-eval-render.sh fails `make test` when a committed
# one is out of step. No model call.
eval-render:
	bash scripts/eval-render.sh $(GROUP)

# Run one reviewer eval group with a REAL MODEL, on your own Claude login, and
# grade it with the reviewer's production parser. Local only: never in CI,
# never from a hook, and refused in an agent session unless you set
# EVAL_AGENT_BUDGET_USD. `make eval GROUP=<plugin>/<group>` runs the
# regression suite; SUITE=sensitivity|recall picks another; CASE=<glob> runs
# matching cases only, for iteration (never stampable). See scripts/eval-run.sh.
eval:
	@bash scripts/eval-run.sh --group "$(GROUP)" $(if $(SUITE),--suite "$(SUITE)") $(if $(CASE),--case "$(CASE)") $(if $(RUNS),--runs "$(RUNS)")

# Accept a small edit (at most 5 changed lines, at most 2 accepts since the
# last real run) to a group's owned prompt files without a model run. A
# person's decision: refused in an agent session. See scripts/eval-accept.sh.
eval-accept:
	@bash scripts/eval-accept.sh --group "$(GROUP)" --reason "$(REASON)"

# Model-free: is every eval group's prompt material what its last real run
# (`make eval`) tested, and is every agent owned by a group or listed in
# scripts/eval-unowned.tsv? See scripts/check-eval-stamp.sh for the codes.
# The monthly deep review (scripts/deep-review/deep-review.sh): a person runs it
# by hand, it calls a real model and it is never part of `make test` or CI.
# ARGS passes options through, e.g. make deep-review ARGS="--full" or
# ARGS="--only u02 --resume".
deep-review:
	@bash scripts/deep-review/deep-review.sh $(ARGS)

deep-review-list:
	@bash scripts/deep-review/deep-review.sh --list $(ARGS)

# Fetch the newest coverage map that CI built (which test runs which line),
# for the review's mutation sample. Build a new one first with
# `gh workflow run coverage-map.yml`; it runs the whole suite, so never locally.
deep-review-map:
	@bash scripts/deep-review/coverage-map.sh --fetch $(ARGS)

check-evals:
	@bash scripts/check-eval-stamp.sh

test-lib:
	@echo "=== lib unit tests ==="
	bash ticket-auto-pipeline/lib/tests/test-dispatch-table.sh
	bash ticket-auto-pipeline/lib/tests/test-diagram-drift.sh
	bash ticket-auto-pipeline/lib/tests/test-linear-api.sh
	bash ticket-auto-pipeline/lib/tests/test-linear-api-transport.sh
	bash ticket-auto-pipeline/lib/tests/test-env-check.sh
	bash ticket-auto-pipeline/lib/tests/test-claude-md-setting.sh
	bash ticket-auto-pipeline/lib/tests/test-workspace-claude-md.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-note.sh
	bash ticket-auto-pipeline/lib/tests/test-unseen-chars.sh
	bash ticket-auto-pipeline/lib/tests/test-readiness-env-check.sh
	bash ticket-auto-pipeline/lib/tests/test-playwright-setup.sh
	bash ticket-auto-pipeline/lib/tests/test-skill-shadow.sh
	bash ticket-auto-pipeline/lib/tests/test-notes-parse.sh
	bash ticket-auto-pipeline/lib/tests/test-complexity-score.sh
	bash ticket-auto-pipeline/lib/tests/test-adversarial-rounds.sh
	bash ticket-auto-pipeline/lib/tests/test-adversarial-override.sh
	bash ticket-auto-pipeline/lib/tests/test-regression-risk.sh
	bash ticket-auto-pipeline/lib/tests/test-regression-ack-lib.sh
	bash ticket-auto-pipeline/lib/tests/test-hold-question.sh
	bash ticket-auto-pipeline/lib/tests/test-assumed-question.sh
	bash ticket-auto-pipeline/lib/tests/test-regression-guard.sh
	bash ticket-auto-pipeline/lib/tests/test-plan-binding.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-dir.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-setup.sh
	bash ticket-auto-pipeline/lib/tests/test-plan-artifact-callers.sh
	bash ticket-auto-pipeline/lib/tests/test-heartbeat.sh
	bash ticket-auto-pipeline/lib/tests/test-capture-transcript.sh
	bash ticket-auto-pipeline/lib/tests/test-reconcile-comments.sh
	bash ticket-auto-pipeline/lib/tests/test-reconcile-decide.sh
	bash ticket-auto-pipeline/lib/tests/test-ac-drift.sh
	bash ticket-auto-pipeline/lib/tests/test-seed-precheck.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-preamble.sh
	bash ticket-auto-pipeline/lib/tests/test-record.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-record-reference.sh
	bash ticket-auto-pipeline/lib/tests/test-qa-explore.sh
	bash ticket-auto-pipeline/lib/tests/test-record-stitch.sh
	bash ticket-auto-pipeline/lib/tests/test-record-assets.sh
	bash ticket-auto-pipeline/lib/tests/test-recorder-driver.sh
	bash ticket-auto-pipeline/lib/tests/test-run-identity.sh
	bash ticket-auto-pipeline/lib/tests/test-run-summary.sh
	bash ticket-auto-pipeline/lib/tests/test-merge-poll.sh
	bash ticket-auto-pipeline/lib/tests/test-human-cost-report.sh
	bash ticket-auto-pipeline/lib/tests/test-auto-merge.sh
	bash ticket-auto-pipeline/lib/tests/test-auto-merge-env-diff.sh
	bash ticket-auto-pipeline/lib/tests/test-phase-route.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-retry-decide.sh
	bash ticket-auto-pipeline/lib/tests/test-start-point.sh
	bash ticket-auto-pipeline/lib/tests/test-rereview.sh
	bash ticket-auto-pipeline/lib/tests/test-implement-diff-check.sh
	bash ticket-auto-pipeline/lib/tests/test-conflict-marker-scan.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-repo-resolve.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-set.sh
	bash ticket-auto-pipeline/lib/tests/test-reviewed-commit.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-set-merge.sh
	bash ticket-auto-pipeline/lib/tests/test-notes-field.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-merge-gate.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-review-transition.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-review-comment.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-review-severity.sh
	bash ticket-auto-pipeline/lib/tests/test-review-notes.sh
	bash ticket-auto-pipeline/lib/tests/test-epic-review-notes.sh
	bash ticket-auto-pipeline/lib/tests/test-epic-cleanup-sweep.sh
	bash ticket-auto-pipeline/lib/tests/test-env-tickets.sh
	bash ticket-auto-pipeline/lib/tests/test-env-carry.sh
	bash ticket-auto-pipeline/lib/tests/test-plan-append-review.sh
	bash ticket-auto-pipeline/lib/tests/test-router-step.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-feedback-check.sh
	bash ticket-auto-pipeline/lib/tests/test-plan-review.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-run.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-mode.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-readiness.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-record-verdict.sh
	bash ticket-auto-pipeline/lib/tests/test-remediation-append.sh
	bash ticket-auto-pipeline/lib/tests/test-uat-policy-guard.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-env-up.sh
	bash ticket-auto-pipeline/lib/tests/test-appraise-knowledge-load.sh
	bash ticket-auto-pipeline/lib/tests/test-appraise-exec-coherence.sh
	bash ticket-auto-pipeline/lib/tests/test-plan-commit.sh
	bash ticket-auto-pipeline/lib/tests/test-plan-base-moved.sh
	bash ticket-auto-pipeline/lib/tests/test-implement-feedback.sh
	bash ticket-auto-pipeline/lib/tests/test-remediation-check.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-finalize.sh
	bash ticket-auto-pipeline/lib/tests/test-ai-context.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-subcommands.sh
	bash ticket-auto-pipeline/lib/tests/test-guidance-record-finding.sh
	bash ticket-auto-pipeline/lib/tests/test-gate-reconcile.sh
	bash ticket-auto-pipeline/lib/tests/test-critique-fetch.sh
	bash ticket-auto-pipeline/lib/tests/test-audit-run-checks.sh
	bash ticket-auto-pipeline/lib/tests/test-audit-title-similarity.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-exec-cli.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-run-repo.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-headless.sh
	bash ticket-auto-pipeline/lib/tests/test-appraise-handoff-check.sh
	bash ticket-auto-pipeline/lib/tests/test-appraise-resume-mode.sh
	bash ticket-auto-pipeline/lib/tests/test-pr-evidence.sh
	bash ticket-auto-pipeline/lib/tests/test-pipeline-finalize.sh
	bash ticket-auto-pipeline/lib/tests/test-spawn-helper.sh
	bash ticket-auto-pipeline/lib/tests/test-spawn-skill-qualified.sh
	bash ticket-auto-pipeline/lib/tests/test-worker-hooks.sh
	bash ticket-auto-pipeline/lib/tests/test-worker-exchange.sh
	bash ticket-auto-pipeline/lib/tests/test-agent-activity.sh
	bash ticket-auto-pipeline/lib/tests/test-tool-error-capture.sh
	bash ticket-auto-pipeline/lib/tests/test-error-handler.sh
	bash ticket-auto-pipeline/lib/tests/test-trajectory.sh
	bash ticket-auto-pipeline/lib/tests/test-verifier-result.sh
	bash ticket-auto-pipeline/lib/tests/test-pipeline-postmortem.sh
	bash ticket-auto-pipeline/lib/tests/test-exit-path.sh
	bash ticket-auto-pipeline/lib/tests/test-phase-inspector.sh
	bash ticket-auto-pipeline/lib/tests/test-inspect-verifiers.sh
	bash ticket-auto-pipeline/lib/tests/test-skill-fingerprint.sh
	bash ticket-auto-pipeline/lib/tests/test-adr-store.sh
	bash ticket-auto-pipeline/lib/tests/test-adr-check.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-bootstrap.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-verify.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-lock.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-manifest.sh
	bash ticket-auto-pipeline/lib/tests/test-app-knowledge-path.sh
	bash ticket-auto-pipeline/lib/tests/test-adr-gate-parse.sh
	# tracker-event-vocabulary-and-emitter
	bash ticket-auto-pipeline/lib/tests/test-fence-check.sh
	bash ticket-auto-pipeline/lib/tests/test-events.sh
	bash ticket-auto-pipeline/lib/tests/test-jq16-empty-input.sh
	bash ticket-auto-pipeline/lib/tests/test-workflow-vocabulary.sh
	# tracker-event-board-pusher
	bash ticket-auto-pipeline/lib/tests/test-board-cursor.sh
	bash ticket-auto-pipeline/lib/tests/test-board-drivers.sh
	bash ticket-auto-pipeline/lib/tests/test-outbox-drain.sh
	bash ticket-auto-pipeline/lib/tests/test-board-pusher-integration.sh
	bash ticket-auto-pipeline/lib/tests/test-board-cursor-fastforward.sh
	bash ticket-auto-pipeline/lib/tests/test-board-cursor-control.sh
	# state-root-anchor
	bash ticket-auto-pipeline/lib/tests/test-log-dir.sh
	bash ticket-auto-pipeline/lib/tests/test-log-dir-readers.sh
	bash ticket-auto-pipeline/lib/tests/test-worker-zone.sh
	bash ticket-auto-pipeline/lib/tests/test-managed-deployment.sh
	bash ticket-auto-pipeline/lib/tests/test-state-root-anchor.sh
	# fleet-controller tests
	bash fleet-controller/lib/tests/test-fleet-detect.sh
	bash fleet-controller/lib/tests/test-fleet-detect-new.sh
	bash fleet-controller/lib/tests/test-fleet-detect-activity.sh
	bash fleet-controller/lib/tests/test-fleet-detect-signals.sh
	bash fleet-controller/lib/tests/test-fleet-detect-wz-guard.sh
	bash fleet-controller/lib/tests/test-fleet-detect-log-refused.sh
	bash fleet-controller/lib/tests/test-fleet-log-refused-sites.sh
	bash fleet-controller/lib/tests/test-fleet-log-refused-rule.sh
	bash fleet-controller/lib/tests/test-fleet-detect-outbox-staleness.sh
	bash fleet-controller/lib/tests/test-fleet-detect-attention.sh
	bash fleet-controller/lib/tests/test-fleet-detect-queued.sh
	bash fleet-controller/lib/tests/test-fleet-store-parity.sh
	bash fleet-controller/lib/tests/test-detect-epic-branch-ready.sh
	bash fleet-controller/lib/tests/test-fleet-intervene.sh
	bash fleet-controller/lib/tests/test-fleet-registry.sh
	bash fleet-controller/lib/tests/test-fleet-dashboard.sh
	bash fleet-controller/lib/tests/test-fleet-dashboard-log-unreadable.sh
	bash fleet-controller/lib/tests/test-fleet-dashboard-control-facts.sh
	bash fleet-controller/lib/tests/test-fleet-dashboard-self-check.sh
	bash fleet-controller/lib/tests/test-fleet-dashboard-marketplace.sh
	bash fleet-controller/lib/tests/test-fleet-dashboard-spawn-hold.sh
	bash fleet-controller/lib/tests/test-fleetd-http.sh
	bash fleet-controller/lib/tests/test-fleet-dispatch.sh
	bash fleet-controller/lib/tests/test-fleet-start.sh
	bash fleet-controller/lib/tests/test-fleet-dispatch-waits.sh
	bash fleet-controller/lib/tests/test-fleet-dispatch-env-repos.sh
	bash fleet-controller/lib/tests/test-fleet-reconcile.sh
	bash fleet-controller/lib/tests/test-fleet-feedback.sh
	bash fleet-controller/lib/tests/test-fleet-jq16-empty-input.sh
	bash fleet-controller/lib/tests/test-fleet-monitor.sh
	bash fleet-controller/lib/tests/test-fleet-monitor-dispatch.sh
	bash fleet-controller/lib/tests/test-plugin-structure.sh
	bash fleet-controller/lib/tests/test-fleet-env-check.sh
	bash fleet-controller/lib/tests/test-fleetd-start.sh
	bash fleet-controller/lib/tests/test-fleet-log-dir.sh
	bash fleet-controller/lib/tests/test-fleet-control-dir.sh
	# script-root completion, part 2: the fleet lookups' unset side, frozen before they changed
	bash fleet-controller/lib/tests/test-fleet-script-root-unset.sh
	bash fleet-controller/lib/tests/test-fleet-script-root-set.sh
	bash fleet-controller/lib/tests/test-fleet-script-root-build.sh
	bash fleet-controller/lib/tests/test-fleet-features.sh
	bash fleet-controller/lib/tests/test-fleet-notify.sh
	bash fleet-controller/lib/tests/test-run-score-export.sh
	# ticket-planner enrichment tests
	bash ticket-auto-pipeline/lib/tests/test-planned-ticket-check.sh
	bash ticket-auto-pipeline/lib/tests/test-planner-context-extract.sh
	bash ticket-auto-pipeline/lib/tests/test-planned-feedback-write.sh
	bash ticket-auto-pipeline/lib/tests/test-appraise-fast-path.sh
	bash ticket-auto-pipeline/lib/tests/test-fast-path-threshold.sh
	bash ticket-auto-pipeline/lib/tests/test-template-select.sh
	bash ticket-auto-pipeline/lib/tests/test-planner-artifacts.sh
	# tracker-local-facts-read-migration
	bash ticket-auto-pipeline/lib/tests/test-manifest-read.sh
	bash ticket-auto-pipeline/lib/tests/test-terminal-rule.sh
	bash ticket-auto-pipeline/lib/tests/test-manifest-write.sh
	bash ticket-auto-pipeline/lib/tests/test-readiness-waiver.sh
	bash ticket-auto-pipeline/lib/tests/test-manifest-write-lock.sh
	# dor-readiness-gate-foundation
	bash ticket-auto-pipeline/lib/tests/test-vplan-parse.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-check.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-body-v2.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-ac-tags.sh
	bash ticket-auto-pipeline/lib/tests/test-design-ref.sh
	bash ticket-auto-pipeline/lib/tests/test-seed-apply.sh
	bash ticket-auto-pipeline/lib/tests/test-seed-run.sh
	# dor-semantic-evaluator
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-parse.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-testdata.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-section-staleness.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-lineage.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-audit-demotion.sh
	# planner-draft-readiness S1
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-draft.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-scoped-carry.sh
	# seam-bash-derives slice 3
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-request.sh
	# planner-draft-blocker-context slice 3
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-source.sh
	# seam-gate-safety G6
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-format-retry.sh
	bash ticket-auto-pipeline/lib/tests/test-dor-semantic-harness.sh
	bash ticket-auto-pipeline/lib/tests/test-body-baseline.sh
	bash ticket-auto-pipeline/lib/tests/test-refinement-carryover.sh
	# tracker-approval-by-script
	bash ticket-auto-pipeline/lib/tests/test-ticket-approve.sh
	# cancel transition (#770)
	bash ticket-auto-pipeline/lib/tests/test-ticket-cancel.sh
	# one fact, one outbox record (#767)
	bash ticket-auto-pipeline/lib/tests/test-outbox-single-fact.sh
	# ticket-create-skill
	bash ticket-auto-pipeline/lib/tests/test-ticket-create.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-create-guard.sh
	bash ticket-auto-pipeline/lib/tests/test-manifest-backfill.sh
	bash ticket-auto-pipeline/lib/tests/test-planned-body-check.sh
	bash ticket-auto-pipeline/lib/tests/test-decisions-body-tolerance.sh
	bash ticket-auto-pipeline/lib/tests/test-appraise-exec-planned.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" \
	bash ticket-auto-pipeline/lib/tests/test-gate-no-template.sh
	bash ticket-auto-pipeline/lib/tests/test-state-machine-labels.sh
	bash ticket-auto-pipeline/lib/tests/test-config.sh
	bash ticket-auto-pipeline/lib/test-persona-select.sh
	bash ticket-auto-pipeline/lib/tests/test-persona-refresh.sh
	bash ticket-auto-pipeline/lib/tests/test-persona-injection.sh
	bash ticket-auto-pipeline/lib/tests/test-qa-persona-wanted.sh
	bash ticket-auto-pipeline/lib/tests/test-pre-fix-fails.sh
	bash ticket-auto-pipeline/lib/tests/test-playwright-scrub.sh
	bash ticket-auto-pipeline/lib/tests/test-reproduce-plan-secrets.sh
	bash ticket-auto-pipeline/lib/tests/test-secret-file.sh
	bash ticket-auto-pipeline/lib/tests/test-secret-patterns.sh
	bash ticket-auto-pipeline/lib/tests/test-critique-status.sh
	bash ticket-auto-pipeline/lib/tests/test-critique-no-post.sh
	bash scripts/tests/test-e2e-preflight.sh
	bash scripts/tests/test-run-tests.sh
	bash scripts/tests/test-select-tests.sh
	bash scripts/tests/test-ci-nightly-issue.sh
	bash scripts/tests/test-check-grep-q-pipe.sh
	bash scripts/tests/test-rewrite-grep-q-pipe.sh
	bash scripts/tests/test-drift-report.sh
	# plugin-repo-split: the public export, its public check and its standalone check
	bash scripts/tests/test-export-public.sh
	bash scripts/tests/test-deep-review.sh
	bash scripts/tests/test-coverage-map.sh
	bash scripts/tests/test-corpus-scrub.sh
	bash scripts/tests/test-corpus-harvest.sh
	bash scripts/tests/test-eval-render.sh
	bash scripts/tests/test-eval-grade.sh
	bash scripts/tests/test-eval-run.sh
	bash scripts/tests/test-check-eval-stamp.sh
	bash scripts/tests/test-eval-stamp-guard.sh
	bash scripts/tests/test-eval-recall-report.sh
	# lib-sync-check.sh and hooks/sync-contract.sh are byte-identical in every plugin that ships them
	bash scripts/tests/test-shared-copies.sh
	bash scripts/tests/test-no-eval-source.sh
	# control-recorded-facts 8.1: control-run bash reads of worker-written files only go down
	bash scripts/tests/test-bash-worker-reads.sh
	bash scripts/tests/test-script-root-path-rule.sh
	# a plugin update end to end, all four plugins, in a fake HOME (installed-root-resolution A6)
	bash scripts/tests/test-plugin-update-e2e.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" \
	bash ticket-auto-pipeline/lib/tests/test-gate-check.sh
	bash ticket-auto-pipeline/lib/tests/test-gate-release-idem.sh
	bash ticket-auto-pipeline/lib/tests/test-autonomy.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" \
	bash ticket-auto-pipeline/lib/tests/test-outcome-label-check.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" \
	bash ticket-auto-pipeline/lib/tests/test-pipeline-phases.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" \
	bash ticket-auto-pipeline/lib/tests/test-detect-resume.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-outcome-parse.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-crosscheck.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-planner-source.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-fallback-status.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-claude-log-marker.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-gate-held.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-complexity-calibration.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-lib-layout.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-failure-tickets.sh
	# ticket-audit tests
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-split-detection.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-drift.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-cache.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-checklist.sh
	bash ticket-auto-pipeline/lib/tests/test-linear-api-audit.sh
	# ticket-audit-exec tests
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-exec-resume.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-exec-phase-gate.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-audit-exec-dedup.sh
	bash ticket-auto-pipeline/lib/tests/test-audit-comment-guard.sh
	# prescan tests
	bash ticket-auto-pipeline/lib/tests/test-prescan-check.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-verify.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-sweep.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-route.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-system-index.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-route.sh
	bash ticket-auto-pipeline/lib/tests/test-index-schema-contract.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-docs.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-ui-routes.sh
	bash ticket-auto-pipeline/lib/tests/test-prescan-wire-claude-md.sh
	bash ticket-auto-pipeline/lib/tests/test-wiki-check.sh
	bash ticket-auto-pipeline/lib/tests/test-openspec-tracking-check.sh
	# pipeline-integrity tests
	bash ticket-auto-pipeline/lib/tests/test-return-completeness.sh
	bash ticket-auto-pipeline/lib/tests/test-phase-result-parse.sh
	bash ticket-auto-pipeline/lib/tests/test-verdict-recompute.sh
	bash ticket-auto-pipeline/lib/tests/test-human-hold-parse.sh
	bash ticket-auto-pipeline/lib/tests/test-corrections.sh
	bash ticket-auto-pipeline/lib/tests/test-guidance-store.sh
	# planner→fleet→ticket-auto→feedback handoff chain (mocked Linear)
	bash ticket-auto-pipeline/lib/tests/test-handoff-e2e.sh
	# retro GitHub issues tests
	bash ticket-auto-pipeline/lib/tests/test-github-issues.sh
	# shared-branch programme tests (Phases 1-3)
	bash ticket-auto-pipeline/lib/tests/test-branch-directive-check.sh
	bash ticket-auto-pipeline/lib/tests/test-directive-fetch.sh
	bash ticket-auto-pipeline/lib/tests/test-branch-resolve.sh
	bash ticket-auto-pipeline/lib/tests/test-env-branches.sh
	bash ticket-auto-pipeline/lib/tests/test-env-branch-context.sh
	bash ticket-auto-pipeline/lib/tests/test-env-branches-mixed.sh
	bash ticket-auto-pipeline/lib/tests/test-env-notes.sh
	bash ticket-auto-pipeline/lib/tests/test-branch-resolve-control.sh
	bash ticket-auto-pipeline/lib/tests/test-worktree.sh
	bash ticket-auto-pipeline/lib/tests/test-epic-branch.sh
	# ticket-verify isolated worktrees + single-flight lock (#333)
	bash ticket-auto-pipeline/lib/tests/test-verify-worktree.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-lock.sh
	# GitNexus pre-flight branch verification (#359)
	bash ticket-auto-pipeline/lib/tests/test-gitnexus-preflight.sh
	bash ticket-auto-pipeline/lib/tests/test-gitnexus-refresh.sh
	bash ticket-auto-pipeline/lib/tests/test-gitnexus-agent-tools.sh
	# every tool a phase skill tells its agent to use is in the agent's tools: line (#667)
	bash ticket-auto-pipeline/lib/tests/test-agent-tool-coverage.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-agent-guard.sh
	# version-aware plugin-cache lookup (#468)
	bash ticket-auto-pipeline/lib/tests/test-plugin-cache.sh
	bash ticket-auto-pipeline/lib/tests/test-overseer-report.sh
	# the one resolver of a plugin's folder (installed-root-resolution PR B)
	bash ticket-auto-pipeline/lib/tests/test-plugin-root.sh
	# script-root completion: the lookups' unset side, frozen before they changed
	bash ticket-auto-pipeline/lib/tests/test-script-root-unset.sh
	bash ticket-auto-pipeline/lib/tests/test-script-root-set.sh
	bash ticket-auto-pipeline/lib/tests/test-script-root-drain-notify.sh
	bash ticket-auto-pipeline/lib/tests/test-script-root-postmortem.sh
	bash ticket-auto-pipeline/lib/tests/test-script-root-fleet-config.sh
	# control-recorded-facts slice 0: flag-off behaviour, frozen before any caller reads control facts
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-gate.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-detect-resume.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-autonomy.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-branch-resolve.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-merge-poll.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-pr-feedback-check.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-pr-merge-gate.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-approve.sh
	bash ticket-auto-pipeline/lib/tests/test-control-facts-off-reject.sh
	# control facts read by the bash consumers (control-recorded-facts slice 3)
	bash ticket-auto-pipeline/lib/tests/test-control-facts.sh
	bash ticket-auto-pipeline/lib/tests/test-plugin-requires.sh
	# shared scripts re-sync when the plugin was updated in a running session
	bash ticket-auto-pipeline/lib/tests/test-lib-sync-check.sh
	# sync contract of the SessionStart sync hooks: stamp file, removal of dropped files
	bash ticket-auto-pipeline/lib/tests/test-lib-sync-contract.sh
	bash ticket-auto-pipeline/lib/tests/test-lib-sync-callers.sh
	bash ticket-auto-pipeline/lib/tests/test-flow-run.sh
	bash ticket-auto-pipeline/lib/tests/test-plog.sh
	bash ticket-auto-pipeline/lib/tests/test-wz-guard.sh
	bash ticket-auto-pipeline/lib/tests/test-verify-carry.sh
	bash ticket-auto-pipeline/lib/tests/test-log-route.sh
	# control-trust-audit S8: the read-only git wrapper and the static rule
	bash ticket-auto-pipeline/lib/tests/test-control-git.sh
	bash ticket-auto-pipeline/lib/tests/test-control-git-static.sh
	bash ticket-auto-pipeline/lib/tests/test-worker-job.sh
	bash ticket-auto-pipeline/lib/tests/test-ticket-tmp.sh
	bash ticket-auto-pipeline/lib/tests/test-kv-read.sh
	bash ticket-auto-pipeline/lib/tests/test-plain-mode-diff.sh
	bash ticket-auto-pipeline/lib/tests/test-tmp-trust.sh
	bash ticket-auto-pipeline/lib/tests/test-skill-ref.sh
	bash ticket-auto-pipeline/lib/tests/test-retro-template-sync.sh
	bash ticket-auto-pipeline/lib/tests/test-skill-references.sh
	bash ticket-auto-pipeline/lib/tests/test-skill-preamble-fetch.sh
	bash fleet-controller/lib/tests/test-fleet-plugin-cache.sh
	bash fleet-controller/lib/tests/test-fleet-skill-locator.sh

test-fleetd:
	@echo "=== fleetd supervisor tests (must run from repo root) ==="
	python3 -m pytest fleet-controller/fleetd/tests/test_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_supervisor_lifecycle.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_terminal_trailing_lines.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_terminal_rule_table.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_store.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_phase_dispatch.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_gate_hold.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_gate_hold_probe_resume.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_flow_sh_hermetic.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_human_hold_integration.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_preamble.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_orchestration.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_reviewed_commit_parity.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_pusher.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_otel.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_main.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_observer.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_status_api.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_telemetry_env.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_http_control_auth.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_router_step.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_log_dir.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_pipeline_log_dir.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_state_files_complete.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_state_files_static.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_state.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_file.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_file_sites.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_zone.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_zone_loader.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_zone_writes.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_plain_reads.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_sidecar_reads.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_zone_io.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_log_reads.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_log_hold_review.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_log_hold_review2.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_log_hold_replay.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_exchange.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_state_refusals.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_state_layout.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_pusher_split.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_store_readonly_spike.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_scratch_dir_cases.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_env_file_cases.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_router_step_parity.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_router_step_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_phase_dispatch_coverage.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_orchestration_runner.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_post_dispatch.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_auto_merge_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_plan_review.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_plan_review_steps.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_plan_review_dispatch.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_sequence_dispatch.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_phase_transitions_doc.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_playwright_mcp.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_detection_scan_env.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_lib_sync_cycle.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_plugin_root_parity.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_env_branches_parity.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_env_branches_sites.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_home.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_two_user_pipeline.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_json_shapes.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_version_drift.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_spawn_backend.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_assurance.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_dirs.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_self_check_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_spawner_protocol.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_spawner_backend.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_spawner_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_spawner_run.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_two_user_first_start.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_listen.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_spawn_bypass.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helpers_table.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_parity.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_parity_hold_pusher.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_parity_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_patch_canary.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_script_root.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_script_root_hold_pusher.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_script_root_files.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_script_root_hermetic.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_hold_pusher_helpers.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_supervisor_helpers.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_script_root_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_env_static.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_env_report.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_helper_env_narrow.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_env.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_worker_env_children.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_ledger_format.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_ledger_chain.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_ledger_tools.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_content_id.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_content_id_compare.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_decisions.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_facts_off_cycle_trace.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_facts_flag.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_terminal_decision.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_records.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_guard.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_no_recorder.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_queue_take_once.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_gate_release_pairing.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_merge.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_start.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_start_book.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_queue_waits.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_ticket_cap.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_marketplace_mix.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_approvals.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_risk_versions.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_decision_contract.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_check.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_decision_http.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_decision_directive.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_questions.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_enforce_worker_side.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_supervisor.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_generation_resolve.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_consumers.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_prs.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_directive.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_release.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_terminal_decision_questions.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_question_parity.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_merge.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_lines.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_hold.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_brackets.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_hold_wiring.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_control_catalogue.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_facts_directive_hold.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_directive_release.py -v
	python3 -m pytest fleet-controller/fleetd/tests/test_terminal_decision_directive.py -v
	python3 -m pytest ticket-auto-pipeline/skills/ticket-auto/tests/test_dashboard_fleet.py -v

test-planner:
	@echo "=== ticket-planner unit tests ==="
	bash ticket-planner/lib/tests/test-planner-sanitize.sh
	bash ticket-planner/lib/tests/test-planner-state.sh
	bash ticket-planner/lib/tests/test-planner-repos-root-required.sh
	bash ticket-planner/lib/tests/test-planner-lib-root.sh
	bash ticket-planner/lib/tests/test-planner-lib-sync.sh
	bash ticket-planner/lib/tests/test-planner-linear-api.sh
	bash ticket-planner/lib/tests/test-planner-linear-transport.sh
	bash ticket-planner/lib/tests/test-planner-stop-conditions.sh
	bash ticket-planner/lib/tests/test-planner-completed-render.sh
	bash ticket-planner/lib/tests/test-planner-project-gate.sh
	bash ticket-planner/lib/tests/test-planner-config-durability.sh
	bash ticket-planner/lib/tests/test-planner-transitions.sh
	bash ticket-planner/lib/tests/test-planner-generation.sh
	bash ticket-planner/lib/tests/test-planner-ticketgen-manifest.sh
	bash ticket-planner/lib/tests/test-planner-entity-adopt.sh
	bash ticket-planner/lib/tests/test-planner-replan.sh
	bash ticket-planner/lib/tests/test-planner-jq16-empty-input.sh
	bash ticket-planner/lib/tests/test-planner-integration.sh
	bash ticket-planner/lib/tests/test-branch-decision.sh
	bash ticket-planner/lib/tests/test-branch-directive-gen.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-citations.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-repo-ref.sh
	bash ticket-planner/lib/tests/test-planner-base-branch.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-propagation.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-false-fires.sh
	bash ticket-planner/lib/tests/test-planner-corpus.sh
	bash ticket-planner/lib/tests/test-corpus-privacy.sh
	bash ticket-planner/lib/tests/test-planner-gate-ledger.sh
	bash ticket-planner/lib/tests/test-planner-corpus-replay.sh
	bash ticket-planner/lib/tests/test-planner-halt-recall.sh
	bash ticket-planner/lib/tests/test-planner-semantic-format-retry.sh
	bash ticket-planner/lib/tests/test-planner-semantic-harness-errors.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-bypass.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-contracts.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-signals.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-deps.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-testdata.sh
	bash ticket-planner/lib/tests/test-planner-testdata-implied.sh
	bash ticket-planner/lib/tests/test-planner-testdata-rewording.sh
	bash ticket-planner/lib/tests/test-planner-testdata-synth.sh
	bash ticket-planner/lib/tests/test-planner-intent-testdata.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-fixtures.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-ac-coverage.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-codespan.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-ui-foundation.sh
	bash ticket-planner/lib/tests/test-planner-design-map.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-units.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-params.sh
	bash ticket-planner/lib/tests/test-planner-spec-ownership.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-ownership.sh
	bash ticket-planner/lib/tests/test-planner-ac-precondition.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-ac-precondition.sh
	bash ticket-planner/lib/tests/test-planner-goldfish.sh
	bash ticket-planner/lib/tests/test-planner-crosscheck-goldfish.sh
	bash ticket-planner/lib/tests/test-planner-personas.sh
	bash ticket-planner/lib/tests/test-planner-panel.sh
	bash ticket-planner/lib/tests/test-planner-panel-wiring.sh
	bash ticket-planner/lib/tests/test-planner-uat-policy.sh
	bash ticket-planner/lib/tests/test-planner-doctor.sh
	bash ticket-planner/lib/tests/test-planner-body-template-humanizer.sh
	bash ticket-planner/lib/tests/test-planner-business-framing.sh
	bash ticket-planner/lib/tests/test-planner-body-template.sh
	bash ticket-planner/lib/tests/test-planner-design-reference.sh
	bash ticket-planner/lib/tests/test-planner-ac-checklist.sh
	bash ticket-planner/lib/tests/test-planner-sibling-rules.sh
	bash ticket-planner/lib/tests/test-planner-initiative-review.sh
	bash ticket-planner/lib/tests/test-planner-adr-gate.sh
	bash ticket-planner/lib/tests/test-planner-refinement.sh
	bash ticket-planner/lib/tests/test-planner-refinement-convergence.sh
	bash ticket-planner/lib/tests/test-planner-body-drift.sh
	bash ticket-planner/lib/tests/test-planner-stop-describe.sh
	bash ticket-planner/lib/tests/test-planner-readiness-waiver.sh
	bash ticket-planner/lib/tests/test-planner-specify-decisions.sh
	bash ticket-planner/lib/tests/test-planner-spec-validate.sh
	bash ticket-planner/lib/tests/test-planner-signals-block.sh
	bash ticket-planner/lib/tests/test-planner-specify-params.sh
	bash ticket-planner/lib/tests/test-planner-decisions-report.sh
	bash ticket-planner/lib/tests/test-planner-decisions-section.sh
	bash ticket-planner/lib/tests/test-planner-decisions-owner-display.sh
	bash ticket-planner/lib/tests/test-planner-decisions-e2e.sh
	bash ticket-planner/lib/tests/test-planner-consensus-gate.sh
	bash ticket-planner/lib/tests/test-planner-dispatch-gate.sh
	bash ticket-planner/lib/tests/test-planner-invocation.sh
	bash ticket-planner/lib/tests/test-planner-answers.sh
	bash ticket-planner/lib/tests/test-planner-answers-durability.sh
	bash ticket-planner/lib/tests/test-planner-cited-answers.sh
	bash ticket-planner/lib/tests/test-planner-artifact-qa.sh
	bash ticket-planner/lib/tests/test-planner-vplan-generation.sh
	bash ticket-planner/lib/tests/test-planner-ticket-body.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-helpers.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-gate-flow.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-gate-block.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-gate-recover.sh
	bash ticket-planner/lib/tests/test-planner-draft-revise.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-loop-rounds.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-loop-limits.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-loop-reasons.sh
	bash ticket-planner/lib/tests/test-planner-draft-readiness-loop-regression.sh
	bash ticket-planner/lib/tests/test-planner-draft-carryover.sh
	bash ticket-planner/lib/tests/test-planner-draft-carryover-e2e.sh
	bash ticket-planner/lib/tests/test-planner-draft-render-normalise.sh
	bash ticket-planner/lib/tests/test-planner-run-telemetry.sh
	bash ticket-planner/lib/tests/test-skill-arg-substitution.sh

test-planner-intent-gate:
	@echo "=== planner intent gate tests ==="
	bash ticket-planner/lib/tests/test-planner-intent-gate.sh

test-grill:
	@echo "=== grill-me unit tests ==="
	bash grill-me/lib/tests/test-grill-input.sh
	bash grill-me/lib/tests/test-grill-profile.sh
	bash grill-me/lib/tests/test-grill-score.sh
	bash grill-me/lib/tests/test-grill-seal.sh
	bash grill-me/lib/tests/test-grill-render.sh
	bash grill-me/lib/tests/test-grill-hold.sh
	bash grill-me/lib/tests/test-grill-telemetry.sh
	bash grill-me/lib/tests/test-grill-skill-sources.sh
	bash grill-me/lib/tests/test-grill-lib-sync.sh

test-flow:
	@echo "=== ticket-flow tests ==="
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" bash ticket-auto-pipeline/skills/ticket-flow/tests/phase1.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" bash ticket-auto-pipeline/skills/ticket-flow/tests/phase2.sh
	bash ticket-auto-pipeline/skills/ticket-flow/tests/test-initial-stage.sh

# `echo … | grep -q` under pipefail misreads a match as a miss (SIGPIPE 141,
# GitHub #640); scripts/check-grep-q-pipe.sh fails on any such line in non-test shell.
lint:
	shellcheck -S error $(SCRIPTS)
	bash scripts/check-grep-q-pipe.sh

lint-strict:
	shellcheck $(SCRIPTS)

fmt-check:
	shfmt -i 2 -d $(SCRIPTS)

fmt:
	shfmt -i 2 -w $(SCRIPTS)
