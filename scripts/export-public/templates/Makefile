# The plugin's own lint, format and test commands. The list of test commands
# is scripts/test-commands.txt; it is written when a release is made.
SCRIPTS := $(shell find . -name "*.sh" -not -path "./.git/*")

.PHONY: test test-list check-generated lint fmt-check fmt

# TEST_JOBS sets how many commands run at once (default: nproc).
test: check-generated
	bash scripts/run-tests.sh

test-list:
	@bash scripts/run-tests.sh --list

# The router's dispatch table in skills/ticket-auto/SKILL.md is generated
# from skills/ticket-flow/dispatch-table.json.
check-generated:
	python3 ticket-auto-pipeline/skills/ticket-flow/gen-dispatch-table.py --check

lint:
	shellcheck -S error $(SCRIPTS)

fmt-check:
	shfmt -i 2 -d $(SCRIPTS)

fmt:
	shfmt -i 2 -w $(SCRIPTS)
