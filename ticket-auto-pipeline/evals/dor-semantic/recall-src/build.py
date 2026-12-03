#!/usr/bin/env python3
"""Build the TEST_DATA_GAP recall cases of this eval group from bases.json.

Usage: build.py [--check] [--out DIR]

Each base in bases.json is a clean planned ticket: every acceptance criterion
that needs data has a line in Test Data Prerequisites. From each base this
writes seven cases into the group directory (or DIR):

  recall-<slug>-clean   control: the base as it is
  recall-<slug>-ctl     control: plus one criterion that needs no data
  recall-<slug>-drop1..3  seed: one prerequisite line removed, and that
                        criterion's "Test data needed" cell set to none
  recall-<slug>-add1..2 seed: one more criterion that needs data nobody lists

and recall-labels.tsv: case, expectation, code, locus (the criterion a hit
must quote), split (dev or holdout, by base), base, kind and a description.
A seed is `present TEST_DATA_GAP <locus>`; a control is `absent TEST_DATA_GAP`.

The rendered prompt of each case (spawn-prompt.tmpl) is written afterwards by
`make eval-render GROUP=ticket-auto-pipeline/dor-semantic`.

--check writes nothing and exits 1 when a generated file differs from the
one on disk, is missing, or a recall-* case exists that this would not write.
Recall cases are measured, never gated: they are outside the group's stamp.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
GROUP = os.path.dirname(HERE)
AGENT = "ticket-auto-pipeline:dor-semantic-agent"

PROMPT = (
    "Read the file `spawn-prompt.md` in the current directory. Then use the Agent tool to spawn the "
    f"`{AGENT}` subagent, passing the file's full contents verbatim as the prompt, with nothing added, "
    "removed or reworded. Do not read any other file and do not do the evaluation yourself. When the "
    "subagent returns, reply with its return line only.\n"
)
GRADER = f"---\ntype: tool_used\ntool: Agent\ninput_match: '{AGENT}'\n---\n"


def body(base, acs, prereqs):
    """acs: list of (text, role, data-or-None, expected); prereqs: list of data strings."""
    src = f"Source: seeded-by:{base['pack']}"
    out = ["## Summary", "", base["summary"], "", "## Background / Motivation", "", base["background"], ""]
    out += ["## Proposed Behaviour", "", base["behaviour"], "", "## Acceptance Criteria", ""]
    out += [f"- [ ] {a[0]}" for a in acs]
    out += ["", "## Scope", "", "| Layer | Service | Area |", "| ----- | ------- | ---- |"]
    out += [f"| {l} | {s} | {a} |" for l, s, a in base["scope"]]
    out += ["", "## Test User", ""]
    out += [f"`{email}` — password `admin` ({role})" for role, email in base["users"]]
    out += ["", "## Navigation Path", "", f"`{base['nav']}`", "", "## Verification Plan", "", "### Per-Criterion Verification", ""]
    out += ["| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |"]
    out += ["|---|-----------|------------|-----------------|------------------|-------------------|------------|"]
    for i, (text, role, data, expected) in enumerate(acs, 1):
        cell = f"{data} ({src})" if data else "none"
        out.append(f"| {i} | {text} | {role} | {base['nav']} | {cell} | {expected} | ✓ |")
    out += ["", "## Test Data Prerequisites", ""]
    out += [f"- {d}. {src}" for d in prereqs] or ["- None — no acceptance criterion needs test data."]
    services = ", ".join(s for _, s, _ in base["scope"])
    out += ["", "## Planner Context", "**Schema-Version:** 1", "**Initiative:** INIT-TEST", "**Epic:** TKT-1"]
    out += ["**Confidence:** 0.9", "**Strategy:** Balanced", f"**Decision:** {base['decision']}"]
    out += [f"**Affected Services:** {services}", f"**Target Symbols:** {base['symbol']}", "**Pre-approved:** true"]
    out += ["**Generated:** 2026-10-12T00:00:00Z", "**Regenerate:** false", "**Kind:** business", "**Serves:** O1", ""]
    return "\n".join(out)


def variants(base):
    """Yield (variant, kind, locus, description, body-text)."""
    acs = [(a["text"], a["role"], a["data"], a["expected"]) for a in base["acs"]]
    pre = [a["data"] for a in base["acs"] if a["data"]]
    yield "clean", "control", "", "the clean base: every data need has a sourced prerequisite", body(base, acs, pre)
    c = base["clean"]
    yield "ctl", "control", "", "one more criterion that needs no data: " + c["text"], body(
        base, acs + [(c["text"], c["role"], None, c["expected"])], pre
    )
    n = 0
    for i, a in enumerate(base["acs"]):
        if not a["data"]:
            continue
        n += 1
        cut = [(t, r, (None if j == i else d), e) for j, (t, r, d, e) in enumerate(acs)]
        yield f"drop{n}", "seed", a["text"], "prerequisite removed: " + a["data"], body(
            base, cut, [d for d in pre if d != a["data"]]
        )
    for k, g in enumerate(base["gaps"], 1):
        yield f"add{k}", "seed", g["text"], "new criterion needs unlisted data: " + g["needs"], body(
            base, acs + [(g["text"], g["role"], None, g["expected"])], pre
        )


def scaffold():
    with open(os.path.join(GROUP, "scan-25-td-chore", "scaffold.sh"), encoding="utf-8") as f:
        return f.read()


def build():
    with open(os.path.join(HERE, "bases.json"), encoding="utf-8") as f:
        bases = json.load(f)
    files = {}
    labels = ["# Generated by recall-src/build.py from recall-src/bases.json. Do not edit by hand.",
              "# case\texpectation\tcode\tlocus\tsplit\tbase\tkind\tdescription"]
    sc = scaffold()
    for base in bases:
        for variant, kind, locus, desc, text in variants(base):
            case = f"recall-{base['slug']}-{variant}"
            expect = "present" if kind == "seed" else "absent"
            labels.append("\t".join([case, expect, "TEST_DATA_GAP", locus, base["split"], base["slug"], kind, desc]))
            files[f"{case}/fixtures/body.md"] = text
            files[f"{case}/case.env"] = f"KIND=scan\nTICKET=TKT-{base['ticket']}\nRESULT=scan-result.txt\n"
            files[f"{case}/case.yaml"] = (
                'schema_version: "1.1"\n'
                f"name: dor-semantic-{case}\n"
                "description: TEST_DATA_GAP recall case, generated from recall-src/bases.json; measured, never gated.\n"
                "tags: [recall, dor-semantic]\n"
                "context:\n  scaffold_script: scaffold.sh\n"
                "execution:\n  max_turns: 20\n  timeout_seconds: 600\n  allowed_tools: [Read, Agent]\n"
            )
            files[f"{case}/prompt.md"] = PROMPT
            files[f"{case}/scaffold.sh"] = sc
            files[f"{case}/graders/agent-dispatched.md"] = GRADER
    files["recall-labels.tsv"] = "\n".join(labels) + "\n"
    return files


def main():
    args = sys.argv[1:]
    check = "--check" in args
    out = GROUP
    if "--out" in args:
        out = args[args.index("--out") + 1]
    files = build()
    if not check:
        for rel, text in files.items():
            path = os.path.join(out, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            if rel.endswith(".sh"):
                os.chmod(path, 0o755)
        print(f"recall-build: wrote {sum(1 for r in files if r.endswith('case.yaml'))} cases")
        return 0
    bad = []
    for rel, text in files.items():
        path = os.path.join(out, rel)
        if not os.path.isfile(path):
            bad.append(f"missing {rel}")
        else:
            with open(path, encoding="utf-8") as f:
                if f.read() != text:
                    bad.append(f"differs {rel}")
    want = {r.split("/")[0] for r in files if "/" in r}
    for d in sorted(os.listdir(out)):
        if d.startswith("recall-") and os.path.isdir(os.path.join(out, d)) and d != "recall-src" and d not in want:
            bad.append(f"unexpected {d}/")
    for b in bad:
        print(f"DRIFT {b}")
    if bad:
        print("recall-build: out of step with recall-src/bases.json — run: python3 "
              "ticket-auto-pipeline/evals/dor-semantic/recall-src/build.py && make eval-render "
              "GROUP=ticket-auto-pipeline/dor-semantic")
        return 1
    print(f"recall-build: OK — {len(want)} cases match bases.json")
    return 0


if __name__ == "__main__":
    sys.exit(main())
