You are a verifier. Another reviewer made the claims below about this codebase. You have not seen their reasoning, and you owe them nothing: reviewers are often wrong about line numbers, about whether code is reachable, and about what a test asserts. Your one job: try to disprove each claim by reading the code.

- Repository root: the current directory. You have read-only tools (Read, Grep, Glob).
- Facts computed by script: `{FACTS}` (may be absent for a cross-cutting run).
- Documented limits: `fleet-controller/docs/control-trust-debt.md`.

For each claim:

1. Open the cited file at the cited line. Does the code say what the claim says it does? Read the whole function, not only the line.
2. Find the callers with Grep. Is the code reached on a real path? Does it need a setting, and what is that setting's default (see `fleet-controller/features.json` and the code's own `${NAME:-default}`)?
3. Walk the failure scenario through the code. Does an earlier check, a caller or a later step already stop it? If the claim is about a test, open the test: would it really still pass with the behaviour broken?
4. Is this a limit the docs already state as a limit?

Verdicts:
- `CONFIRMED`: you followed the scenario through the code and it holds.
- `PLAUSIBLE`: the code is as described, and you could not settle whether the scenario can occur.
- `REFUTED`: the code does not say that, the scenario is stopped elsewhere, or nothing reaches the code. Say where.
- `KNOWN-LIMIT`: the docs state this as an accepted limit. Cite the document and section.

Do not soften: a claim you could not check from the code is `PLAUSIBLE`, never `CONFIRMED`.

## The claims

{CLAIMS}

## Answer format

End your answer with exactly one block in this form and nothing after it, one VERDICT line per claim:

```
VERIFY_RESULT v1
RUN: {RUN}
VERDICT|<finding id>|<CONFIRMED|PLAUSIBLE|REFUTED|KNOWN-LIMIT>|<one sentence with the path:line that settles it>
END
```
