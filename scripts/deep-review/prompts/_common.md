
## What you get

- Repository root: the current directory. You have read-only tools (Read, Grep, Glob). Do not try to edit or run anything.
- Your scope: {SCOPE}
- The file list of your scope: `{FILES}` (path, first line, last line you own; read outside your lines when a call leads there).
- A facts file computed by script, with no model involved: `{FACTS}`. Read it first. It lists what changed since the last review, which tests name each file, functions that seem to have no caller, settings and their defaults, the mutation sample, and what is already known.
- Specs, when present: `{SPECS}/openspec/specs/`. Maintainer docs: `CLAUDE.md` at the root and in each plugin.

## Rules for a finding

1. Report only what you read in the code. Open the file and the lines before you cite them. A guess is not a finding.
2. Say whether it is live. Find the caller. If the code runs only with a setting that is off by default, or has no caller, say so in LIVENESS; that lowers the severity, it does not remove the finding.
3. Give the failure scenario: the input or state, then the wrong result. If you cannot name one, drop the finding.
4. Do not report: style, naming, wording, a missing comment, a limit that the docs already state as a limit, anything under "Already known" in the facts file, or the same thing twice.
5. Severity. P0: wrong result, lost data or a bypassed approval on the default path, today. P1: the same, but it needs a setting that is in real use, or an input that will occur. P2: needs an unusual input or state; or a test that proves nothing for code that matters. P3: worth knowing, low cost if left.
6. At most 12 findings. Choose the ones that matter most; depth on a few files beats a skim of all. Changed files first, then the files the facts file lists as not opened in the last review.
7. Be honest in COVERAGE (a script records which files you open with Read and prints both numbers side by side): how many files of your scope you read in full or in the relevant part, and what you left out.

## Answer format

End your answer with exactly one block in this form and nothing after it. Every field is one line.

```
REVIEW_RESULT v1
RUN: {RUN}
COVERAGE: <files read>/<files in scope>; <what you did not read>
FINDING F1
SEVERITY: <P0|P1|P2|P3>
KIND: <bug|fail-open|ambiguous-instruction|seam|hollow-test|missing-test|doc-mismatch|design|security|dead-code>
REF: <repository-relative path>:<line>
QUOTE: <text copied exactly from that line, at least 12 characters, one line of code and not a bare `fi` or `return 0`; a script checks it is there>
LIVENESS: <live | setting-off:NAME | no-caller | unknown>, then how you know
CLAIM: <one sentence: what is wrong>
SCENARIO: <the input or state, then the wrong result>
TEST: <the test that would catch it: where, what input, what it must assert; or - >
END_FINDING
END
```

If you have no finding, write the block with RUN and COVERAGE only. KIND meanings: `bug` wrong behaviour; `fail-open` an error or missing input is treated as a pass; `ambiguous-instruction` text a model follows that two careful readers would act on differently; `seam` a script reads model-written or person-written text and breaks on a harmless variation; `hollow-test` a test that would still pass with the behaviour broken; `missing-test` behaviour that matters with no test; `doc-mismatch` the docs or spec promise something the code does not do; `design` a structural weakness; `security` a trust or injection problem; `dead-code` code nothing reaches that readers will take for live.
