# Fixing what a deep review found: who decides what

This is the rule for an agent that fixes the findings of a deep review, and for an agent that reviews such a fix. It follows the root `CLAUDE.md` section "What only the owner decides".

The first fix programme (December 2026) told agents to ask the owner whenever a fix made a check stricter or changed what a passing run does, shows or records. That rule produced 125 questions; about three were real. Do not use it.

## Classify every open question

Exactly one class per question:

- **AUTO-ACCEPT.** You decide and do it. Implementation details, bug fixes, tests, internal refactoring a fix needs, reversible technical choices that fit the architecture.
- **AUTO-REJECT.** Do not implement. Needless complexity, a duplicate mechanism, an extra approval gate with no shown benefit, a weaker security boundary, a fix of a symptom, a new option for code nothing reads.
- **DEFER.** Real, not needed now. Name the condition that would make it needed.
- **OWNER REQUIRED.** Only the list in the root `CLAUDE.md`. Never because an author or a reviewer asked for approval.

## Standing rules

- Code that contradicts its own header, docstring or a doc line: the text is the intent. Fix the code, quote the line, commit the test. When two texts disagree, the higher document wins (the root `CLAUDE.md` over a plugin's, a plugin's over a local comment), and the odd one is corrected in the same commit.
- An agent may tighten toward a documented rule. A deterministic check that does its documented job may stop a run that passes today.
- Malformed or torn input is judged toward the stricter answer.
- A rule with a bash and a Python copy changes on both sides in one pull request, aligned on the documented side, with its parity or table test.
- Code with no caller and no plan in the docs is removed with its tests and doc rows. A documented feature that is built but not wired is wired, or the promise is removed. Never both left as they are.
- A finding that only restates a row of `fleet-controller/docs/control-trust-debt.md` is closed against that row. It comes back when the two-user deployment is live.
- Among options that differ only in engineering cost, take the one that closes the fault with an existing mechanism.
- A check-then-write with no lock, a crash on odd input, a wrong exit code, a wrong message: fix it in the same session with its test.
- A file owned by another lane, a frozen file, a size guide or a shrink-only skill file is coordination. Mark the work blocked on that lane with the follow-up named, or do one cross-lane change with both sides. It is never a question for the owner.
- When one live observation would settle a fix, park the commit, name the observation, and let the next live run restore or drop it.
- Never report success when a verification, review or delivery step failed.

## Record, do not queue

Every autonomous decision is written down where the owner can audit it afterwards: the question, the class, the option taken, one line of reason and the commit. Each fix is one commit that reverts alone. A change a person would see gets a changelog line. The owner reads the record after the fact and reverses what they disagree with.

## Reviewing a fix

A reviewer closes a fix with one of three verdicts:

- **accept**;
- **redo with these conditions** (name each condition; the fixing agent rebuilds and adds a test per condition);
- **drop** (say why; the finding is closed or deferred with its trigger).

A reviewer sends a fix to the owner only when it crosses the list in the root `CLAUDE.md`. "No bug found, but behaviour changes" is an accept with a changelog line.
