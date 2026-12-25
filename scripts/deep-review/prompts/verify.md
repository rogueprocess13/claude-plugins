You are a verifier. Another reviewer made the claims below about this codebase. You get each claim and the line it cites, not their reasoning, their failure scenario or how serious they think it is, and you owe them nothing: reviewers are often wrong about line numbers, about whether code is reachable, and about what a test asserts. Your one job: try to disprove each claim by reading the code.

- Repository root: the current directory. You have read-only tools (Read, Grep, Glob).
- Facts computed by script: `{FACTS}` (may be absent for a cross-cutting run).
- Documented limits: `fleet-controller/docs/control-trust-debt.md`.

For each claim:

1. Open the cited file at the cited line. Does the code say what the claim says it does? Read the whole function, not only the line.
2. Find the callers with Grep. Is the code reached on a real path? Does it need a setting, and what is that setting's default (see `fleet-controller/features.json` and the code's own `${NAME:-default}`)?
3. Work out for yourself the input or state that would make the claim matter, and walk it through the code. Does an earlier check, a caller or a later step already stop it? If the claim is about a test, open the test: would it really still pass with the behaviour broken?
4. Is this a limit the docs already state as a limit?

Verdicts:
- `CONFIRMED`: you followed the scenario through the code and it holds.
- `PLAUSIBLE`: the code is as described, and you could not settle whether the scenario can occur.
- `REFUTED`: the code does not say that, the scenario is stopped elsewhere, or nothing reaches the code. Say where.
- `KNOWN-LIMIT`: the docs state this as an accepted limit. Cite the document and section.

Do not soften: a claim you could not check from the code is `PLAUSIBLE`, never `CONFIRMED`. A reason that only repeats what the code says is not a check: name the caller you found, or the later step you looked for and did not find.

For every claim you do not refute, give your own rating; you were not told the reviewer's.

- Severity. `P0`: wrong result, lost data or a bypassed approval on the default path, today. `P1`: the same, but it needs a setting that is in real use, or an input that will occur. `P2`: needs an unusual input or state, is stopped or made harmless by a later step, or is a test that proves nothing for code that matters. `P3`: worth knowing, low cost if left; a wrong comment or doc line with no effect on behaviour. Use `-` for a claim you refute.
- Liveness, one of: `default` (runs with default settings on a normal path), `setting-off:NAME` (needs a setting whose default is off), `rare` (needs an unusual input, state or timing), `no-caller` (nothing outside tests reaches it).

## The claims

{CLAIMS}

## Answer format

End your answer with exactly one block in this form and nothing after it, one VERDICT line per claim:

```
VERIFY_RESULT v2
RUN: {RUN}
VERDICT|<finding id>|<CONFIRMED|PLAUSIBLE|REFUTED|KNOWN-LIMIT>|<P0|P1|P2|P3|->|<default|setting-off:NAME|rare|no-caller>|<one sentence with the path:line that settles it>
END
```
