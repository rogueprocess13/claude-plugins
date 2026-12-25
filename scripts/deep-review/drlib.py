#!/usr/bin/env python3
"""drlib.py: the model-free half of the monthly deep review.

deep-review.sh starts the agents; everything that can be computed is computed
here: which file belongs to which unit, which units a run covers, the facts
file an agent gets, the parse and reference check of what an agent returned,
and the final report with its ledger. Standard library only.

Sub-commands (all take --root, the repository root):
  units [--check]            one line per unit: id, files, lines, title
  files --unit U             the unit's files, one per line
  select --state DIR [--full] [--only a,b] [--rotate N]
                             the run list: <target><TAB><lens>, one per line
  facts --unit U --out FILE [--state DIR] [--mutation FILE]
  parse --run T.LENS --raw FILE --out FILE
                             prints ok<TAB>n | not_run:<reason><TAB>-
  parse-verify --run T.LENS --raw FILE --findings FILE --out FILE
  synth --out DIR --state DIR --sha SHA --date YYYY-MM-DD
"""
import argparse
import ast
import collections
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys

# DEEP_REVIEW_KIT: a folder with another units.tsv and cross.tsv (the self-test uses one).
HERE = os.environ.get("DEEP_REVIEW_KIT") or os.path.dirname(os.path.abspath(__file__))
SEVERITIES = ("P0", "P1", "P2", "P3")
KINDS = (
    "bug",
    "fail-open",
    "ambiguous-instruction",
    "seam",
    "hollow-test",
    "missing-test",
    "doc-mismatch",
    "design",
    "security",
    "dead-code",
)
VERDICTS = ("CONFIRMED", "PLAUSIBLE", "REFUTED", "KNOWN-LIMIT")
LENSES = ("analyzer", "qa", "security", "architect", "big-picture")
MAX_FINDINGS = 25
FIELDS = ("SEVERITY", "KIND", "REF", "QUOTE", "LIVENESS", "CLAIM", "SCENARIO", "TEST")
CODE_EXT = (".sh", ".py")
TEST_RE = re.compile(r"(^|/)(tests?|fixtures|evals|corpus[^/]*)/|(^|/)test[-_][^/]*$")
# A tracked file outside every unit is a review gap when it is one of these.
MUST_COVER_RE = re.compile(r"\.(sh|py)$|(^|/)SKILL\.md$|/agents/[^/]+\.md$")
TOKEN_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def die(msg, code=2):
    print("deep-review: " + msg, file=sys.stderr)
    sys.exit(code)


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def tsv_rows(path):
    rows = []
    for line in read(path).splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        rows.append(line.split("\t"))
    return rows


def clean(text):
    return re.sub(r"\s+", " ", text.replace("\t", " ")).strip()


# ── Units ────────────────────────────────────────────────────────────────────
def load_units(kit=HERE):
    units = []
    for row in tsv_rows(os.path.join(kit, "units.tsv")):
        if len(row) != 4:
            die("units.tsv: a line needs 4 tab-separated fields: " + "\t".join(row)[:60])
        uid, title, lenses, globs = row
        units.append({"id": uid, "title": title, "lenses": lenses.split(","), "globs": globs.split()})
    return units


def load_cross(kit=HERE):
    cross = []
    for row in tsv_rows(os.path.join(kit, "cross.tsv")):
        if len(row) != 5:
            die("cross.tsv: a line needs 5 tab-separated fields: " + "\t".join(row)[:60])
        cross.append({"id": row[0], "lens": row[1], "units": row[2].split(","), "title": row[3], "scope": row[4]})
    return cross


def tracked(root):
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "-z"], capture_output=True, check=False
    ).stdout.decode("utf-8", "replace")
    return [p for p in out.split("\0") if p]


def is_test(path):
    return bool(TEST_RE.search(path))


SLICES = {}  # (unit id, path) -> (k, n): the unit owns the k-th of n equal parts of the file


def assign(root, units):
    """Returns ({unit id: [files]}, [unassigned must-cover files], [test files]).

    A glob that ends in "#k/n" claims only the k-th of n equal parts of a file,
    so a very long file can be shared out between units; the other parts stay
    free for later "#k/n" globs, and a plain glob no longer takes that file.
    """
    by_unit = {u["id"]: [] for u in units}
    loose, tests = [], []
    for path in tracked(root):
        if is_test(path):
            tests.append(path)
            continue
        sliced = False
        for unit in units:
            hit = None
            for g in unit["globs"]:
                pat, _, part = g.partition("#")
                if fnmatch.fnmatchcase(path, pat) and (part or not sliced):
                    hit = part
                    break
            if hit is None:
                continue
            by_unit[unit["id"]].append(path)
            if not hit:
                break
            sliced = True
            k, _, n = hit.partition("/")
            SLICES[(unit["id"], path)] = (int(k), int(n))
        else:
            if not sliced and MUST_COVER_RE.search(path):
                loose.append(path)
    return by_unit, loose, tests


def slice_range(root, uid, path):
    """(first line, last line) the unit owns in the file; the whole file when it is not shared."""
    total = max(1, read(os.path.join(root, path)).count("\n"))
    if (uid, path) not in SLICES:
        return 1, total
    k, n = SLICES[(uid, path)]
    return (k - 1) * total // n + 1, (total if k == n else k * total // n)


def line_count(root, path):
    return read(os.path.join(root, path)).count("\n")


def cmd_units(args):
    units = load_units()
    by_unit, loose, _ = assign(args.root, units)
    for unit in units:
        files = by_unit[unit["id"]]
        lines = sum(b - a + 1 for a, b in (slice_range(args.root, unit["id"], f) for f in files))
        print("%s\t%d\t%d\t%s\t%s" % (unit["id"], len(files), lines, ",".join(unit["lenses"]), unit["title"]))
    if args.check:
        empty = [u["id"] for u in units if not by_unit[u["id"]]]
        for path in loose:
            print("UNASSIGNED\t" + path, file=sys.stderr)
        for uid in empty:
            print("EMPTY-UNIT\t" + uid, file=sys.stderr)
        if loose or empty:
            sys.exit(1)


def cmd_files(args):
    units = load_units()
    by_unit, _, _ = assign(args.root, units)
    if args.unit not in by_unit:
        die("no unit " + args.unit)
    for f in by_unit[args.unit]:
        a, b = slice_range(args.root, args.unit, f)
        print("%s\t%d\t%d" % (f, a, b))


# ── Selection ────────────────────────────────────────────────────────────────
def load_baseline(state):
    """unit id -> (sha, date) of the last complete review of that unit."""
    return {r[0]: (r[1], r[2]) for r in tsv_rows(os.path.join(state, "baseline.tsv")) if len(r) >= 3}


def changed_since(root, sha, files):
    if not sha:
        return list(files)
    res = subprocess.run(
        ["git", "-C", root, "diff", "--name-only", sha, "HEAD", "--"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:  # unknown commit: treat the unit as never reviewed
        return list(files)
    changed = set(res.stdout.split("\n"))
    return [f for f in files if f in changed]


def changed_tests_hit(root, sha, files, tests):
    """True when a test file changed since sha names one of the unit's code files."""
    names = {os.path.basename(f) for f in files if f.endswith(CODE_EXT)}
    names |= {n[:-3] for n in names if n.endswith(".py")}
    for test in changed_since(root, sha, tests):
        text = read(os.path.join(root, test))
        if any(n in text for n in names):
            return True
    return False


def select_units(root, state, full, only, rotate):
    units = load_units()
    ids = [u["id"] for u in units]
    if only:
        bad = [o for o in only if o not in ids and o not in [c["id"] for c in load_cross()]]
        if bad:
            die("unknown unit or cross run: " + ",".join(bad))
        return [i for i in ids if i in only]
    if full:
        return ids
    baseline = load_baseline(state)
    by_unit, _, tests = assign(root, units)
    picked = [i for i in ids if i not in baseline or changed_since(root, baseline[i][0], by_unit[i]) or changed_tests_hit(root, baseline[i][0], by_unit[i], tests)]
    rest = sorted((i for i in ids if i not in picked), key=lambda i: baseline[i][1])
    return [i for i in ids if i in picked or i in rest[:rotate]]


def cmd_select(args):
    only = [o for o in (args.only or "").split(",") if o]
    chosen = select_units(args.root, args.state, args.full, only, args.rotate)
    units = {u["id"]: u for u in load_units()}
    for uid in chosen:
        for lens in units[uid]["lenses"]:
            print("%s\t%s" % (uid, lens))
    for run in load_cross():
        if only:
            wanted = run["id"] in only
        else:  # a cross run goes with the units it spans: an id prefix, or * for any
            wanted = any(p == "*" or uid.startswith(p) for uid in chosen for p in run["units"])
        if wanted:
            print("%s\t%s" % (run["id"], run["lens"]))


# ── Facts ────────────────────────────────────────────────────────────────────
ASSERT_LINE = re.compile(r"^\s*(_?assert\w*|assert_\w+|_ok|_ko|pass|fail|check_\w+|expect\w*)\b|\|\|\s*(exit 1|_ko|fail)\b|&&\s*(_ok|pass)\b")


def bash_smells(text):
    notes = []
    lines = text.splitlines()
    checks = sum(1 for l in lines if ASSERT_LINE.search(l))
    if checks < 3:
        notes.append("%d assertion line(s) in %d lines" % (checks, len(lines)))
    soft = sum(1 for l in lines if re.search(r"assert", l) and re.search(r"\|\|\s*true\s*$", l))
    if soft:
        notes.append("%d assert line(s) end in '|| true'" % soft)
    return notes


def _calls(node):
    for sub in ast.walk(node):
        if isinstance(sub, ast.Call):
            fn = sub.func
            yield fn.attr if isinstance(fn, ast.Attribute) else getattr(fn, "id", "")


def py_smells(text):
    notes = []
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return ["does not parse"]
    hollow, mock_only, total = [], [], 0
    for node in ast.walk(tree):
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) or not node.name.startswith("test"):
            continue
        total += 1
        real = any(isinstance(s, ast.Assert) for s in ast.walk(node))
        mock = False
        for name in _calls(node):
            if name.startswith("assert_called") or name in ("assert_not_called", "assert_any_call", "assert_has_calls"):
                mock = True
            elif name.startswith("assert") or name in ("raises", "fail", "warns"):
                real = True
        if not real and mock:
            mock_only.append(node.name)
        elif not real:
            hollow.append(node.name)
    if hollow:
        notes.append("%d of %d test function(s) assert nothing in their own body: %s" % (len(hollow), total, ", ".join(hollow[:6])))
    if mock_only:
        notes.append("%d test function(s) check only that a mock was called: %s" % (len(mock_only), ", ".join(mock_only[:6])))
    skips = len(re.findall(r"pytest\.mark\.skip|pytest\.skip\(|unittest\.skip", text))
    if skips:
        notes.append("%d skip marker(s)" % skips)
    return notes


def test_refs(root, tests):
    """test path -> its text, for test scripts only (not fixtures)."""
    out = {}
    for path in tests:
        base = os.path.basename(path)
        if re.match(r"test[-_].*\.(sh|py)$", base) and "/fixtures/" not in path:
            out[path] = read(os.path.join(root, path))
    return out


def tests_for(path, texts):
    """Test files that name the code file: `name.sh` or `name.py` as a word, or,
    for Python, an import of the module or a `module.` use. A bare word such as
    `helper` or `store` in a sentence is not a hit."""
    base = os.path.basename(path)
    pats = [r"(?<![A-Za-z0-9_-])" + re.escape(base) + r"(?![A-Za-z0-9_-])"]
    if base.endswith(".py"):
        mod = re.escape(base[:-3])
        pats.append(r"^\s*(?:from|import)\s[^\n#]*\b%s\b|\b%s\.[A-Za-z_]" % (mod, mod))
    rx = re.compile("|".join(pats), re.M)
    return sorted(t for t, text in texts.items() if rx.search(text))


def squash(name):
    return re.sub(r"[-_]", "", name).lower()


def dedicated(path, test):
    """True when the test's file name carries the code file's name."""
    return squash(os.path.splitext(os.path.basename(path))[0]) in squash(os.path.basename(test))


def functions(path, text, first=1, last=10**9):
    if path.endswith(".sh"):
        pat = r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)"
    elif path.endswith(".py"):
        pat = r"^\s*def\s+([A-Za-z_][A-Za-z0-9_]*)"
    else:
        return []
    names = []
    for i, line in enumerate(text.splitlines(), 1):
        m = re.match(pat, line)
        if m and first <= i <= last and not m.group(1).startswith("__"):
            names.append(m.group(1))
    return names


def enclosing(path, text, line, with_line=False):
    """Name of the function whose definition is the last one at or before `line`."""
    if path.endswith(".sh"):
        pat = r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)"
    elif path.endswith(".py"):
        pat = r"^\s*def\s+([A-Za-z_][A-Za-z0-9_]*)"
    else:
        return ("", 0) if with_line else ""
    name, at = "", 0
    for i, row in enumerate(text.splitlines(), 1):
        if i > line:
            break
        m = re.match(pat, row)
        if m:
            name, at = m.group(1), i
    return (name, at) if with_line else name


def cmd_facts(args):
    root = args.root
    units = load_units()
    unit = next((u for u in units if u["id"] == args.unit), None)
    if unit is None:
        die("no unit " + args.unit)
    by_unit, _, tests = assign(root, units)
    files = by_unit[unit["id"]]
    texts = test_refs(root, tests)
    baseline = load_baseline(args.state).get(unit["id"], ("", "")) if args.state else ("", "")
    out = ["# Facts for %s: %s" % (unit["id"], unit["title"]), ""]
    out.append("Computed by scripts/deep-review/drlib.py with text search and git. No model wrote this.")
    out.append("Text search can be wrong: check a fact against the code before you build a finding on it.")

    # Files and churn.
    changed = changed_since(root, baseline[0], files) if baseline[0] else []
    out += ["", "## Files (%d)" % len(files), ""]
    if baseline[0]:
        out.append("Last reviewed at %s (%s). %d file(s) changed since; they are marked `changed`." % (baseline[0][:10], baseline[1], len(changed)))
    else:
        out.append("This unit has no earlier review: every file is new to the review.")
    out += ["", "| File | Lines | Tests that name it | |", "| --- | --- | --- | --- |"]
    mapped, untested = {}, []
    for path in files:
        hits = tests_for(path, texts) if path.endswith(CODE_EXT) else []
        mapped[path] = hits
        if path.endswith(CODE_EXT) and not hits:
            untested.append(path)
        a, b = slice_range(root, unit["id"], path)
        size = "lines %d-%d only" % (a, b) if (unit["id"], path) in SLICES else str(b)
        named = "%d, %d by its own name" % (len(hits), sum(dedicated(path, t) for t in hits)) if path.endswith(CODE_EXT) else "-"
        out.append("| `%s` | %s | %s | %s |" % (path, size, named, "changed" if path in changed else ""))
    if baseline[0]:
        log = subprocess.run(
            ["git", "-C", root, "log", "--oneline", "-40", baseline[0] + "..HEAD", "--"] + files,
            capture_output=True,
            text=True,
            check=False,
        ).stdout.strip()
        if log:
            out += ["", "## Commits since the last review (newest first, at most 40)", "", "```", log, "```"]

    out += ["", "## Code files that no test file names (%d)" % len(untested), ""]
    out += ["- `%s`" % p for p in untested] or ["None."]

    # Tests of this unit and their smells.
    unit_tests = sorted({t for hits in mapped.values() for t in hits})
    out += ["", "## Test files that name this unit's code (%d)" % len(unit_tests), ""]
    smells = []
    for tpath in unit_tests:
        notes = py_smells(texts[tpath]) if tpath.endswith(".py") else bash_smells(texts[tpath])
        if notes:
            smells.append("- `%s`: %s" % (tpath, "; ".join(notes)))
    out += ["- `%s`" % t for t in unit_tests] or ["None."]
    out += ["", "## Test smells found by pattern (a lead, not a verdict)", ""]
    out += smells or ["None found by pattern."]

    # Liveness.
    code_tokens, test_tokens = collections.Counter(), collections.Counter()
    for path in tracked(root):
        if not (path.endswith(CODE_EXT) or path.endswith((".md", ".json", ".yml", ".tsv")) or path == "Makefile"):
            continue
        (test_tokens if is_test(path) else code_tokens).update(TOKEN_RE.findall(read(os.path.join(root, path))))
    dead = []
    for path in files:
        for name in functions(path, read(os.path.join(root, path)), *slice_range(root, unit["id"], path)):
            if re.match(r"(do_[A-Z]+|main|setUp|tearDown|usage|cmd_\w+|test\w*)$", name):
                continue  # called by name by a framework or a dispatcher
            if code_tokens[name] <= 1:
                dead.append("- `%s` in `%s`: %s" % (name, path, "named only by tests" if test_tokens[name] else "named nowhere else"))
    out += ["", "## Functions whose name occurs once outside tests (%d)" % len(dead), ""]
    out.append("A finding in one of these is not live unless you find the caller (dynamic call, sourced name, CLI entry).")
    out.append("The list misses a dead function with a common name, because that name occurs elsewhere.")
    out += [""] + (dead[:80] or ["None."])

    # Flags.
    flags = []
    try:
        catalog = json.loads(read(os.path.join(root, "fleet-controller/features.json"))).get("flags", [])
    except ValueError:
        catalog = []
    unit_text = "\n".join(read(os.path.join(root, f)) for f in files)
    for flag in catalog:
        name = flag.get("name", "")
        if name and re.search(r"\b%s\b" % re.escape(name), unit_text):
            flags.append("| `%s` | `%s` | %s |" % (name, flag.get("default", "?"), clean(flag.get("summary", ""))[:140]))
    out += ["", "## Settings this unit reads (from fleet-controller/features.json)", ""]
    out.append("Code behind a setting whose default is off does not run for most users: say so in LIVENESS.")
    out += (["", "| Setting | Default | What it does |", "| --- | --- | --- |"] + flags) if flags else ["", "None catalogued."]

    # Mutation.
    out += ["", "## Mutation sample", ""]
    rows = [r for r in tsv_rows(args.mutation) if r and r[0] == unit["id"]] if args.mutation else []
    if rows:
        out.append("One small change was made to a line and some of the tests that name the file were run (listed per row).")
        out.append("`survived` means those tests still passed. It is a lead, not proof: a test that was not run may catch it.")
        out.append("Before you report a survivor, search the other tests for the changed function.")
        out.append("`uncovered` means the coverage map shows no test that runs the line at all: behaviour with no test.")
        out += ["", "| File:line | Change | Result | Tests run |", "| --- | --- | --- | --- |"]
        for r in rows:
            r += [""] * (9 - len(r))
            out.append("| `%s:%s` | `%s` → `%s` | %s | %s |" % (r[1], r[2], r[4][:60].replace("|", "¦"), r[5][:60].replace("|", "¦"), r[7], r[6]))
    else:
        out.append("Not run for this unit.")

    # Carried over: what the last review of this unit did not open.
    skipped = [r[1] for r in tsv_rows(os.path.join(args.state, "unread.tsv")) if len(r) == 2 and r[0] == unit["id"] and r[1] in files] if args.state else []
    out += ["", "## Not opened in the last review of this unit (%d)" % len(skipped), ""]
    out.append("Read these first, before the files you would pick yourself.")
    out += [""] + (["- `%s`" % p for p in skipped] or ["None, or no record."])

    # Known.
    out += ["", "## Already known", ""]
    rows = [r for r in tsv_rows(os.path.join(args.state, "ledger.tsv")) if len(r) >= 9 and r[5] == unit["id"]] if args.state else []
    known = [r for r in rows if r[3] == "open"]
    out.append("Do not report these again unless the code changed in a way that makes them worse.")
    out += [""] + (["- [%s, %s] `%s`: %s" % (r[3], r[4], r[7], r[8]) for r in known] or ["Nothing in the ledger for this unit."])
    # One verifier's verdict, with no document named in the ledger: listed apart
    # with its date (last_seen), and open to a second look.
    limits = [r for r in rows if r[3] == "known-limit"]
    out += ["", "## Called a documented limit by a verifier (%d)" % len(limits), ""]
    out.append("A verifier called these documented limits on the date shown. Report one again if you cannot find the document that states it.")
    out += [""] + (["- [%s, %s] `%s`: %s" % (r[2], r[4], r[7], r[8]) for r in limits] or ["None."])
    out += [
        "",
        "Documented limits are not findings: `fleet-controller/docs/control-trust-debt.md` lists the places",
        "where fleetd and its workers are one Linux user and a rule is a layout, not a protection.",
    ]
    with open(args.out, "w", encoding="utf-8") as fh:
        fh.write("\n".join(out) + "\n")


# ── Parse a reviewer's answer ────────────────────────────────────────────────
def result_text(raw_path):
    """(text, cost, error). A JSON envelope gives .result; anything else is the text."""
    raw = read(raw_path)
    if not raw.strip():
        return "", 0.0, "empty"
    try:
        env = json.loads(raw)
    except ValueError:
        return raw, 0.0, ""
    if isinstance(env, dict) and "result" in env:
        if env.get("is_error"):
            return "", float(env.get("total_cost_usd") or 0), "is-error"
        return str(env.get("result") or ""), float(env.get("total_cost_usd") or 0), ""
    return raw, 0.0, ""


def last_block(text, head, run):
    lines = [l.rstrip("\r").strip() for l in text.splitlines()]
    starts = [i for i, l in enumerate(lines) if l == head]
    if not starts:
        return None
    body = lines[starts[-1] + 1 :]
    if not body or body[0] != "RUN: " + run or "END" not in body:
        return None
    return body[1 : len(body) - 1 - body[::-1].index("END")]


def check_ref(root, ref, quote):
    """(status, corrected ref). ok | moved | no-quote | quote-missing | no-line | no-file."""
    path, _, line = ref.partition(":")
    line = line.split("-")[0]
    full = os.path.join(root, path)
    if os.path.isabs(path) or ".." in path.split("/") or not os.path.isfile(full):
        return "no-file", ref
    lines = read(full).splitlines()
    n = int(line) if line.isdigit() else 0
    if line and not (1 <= n <= len(lines)):
        return "no-line", ref
    want = clean(quote).strip("`")
    if len(want) < 12:  # too short to tell one line from its neighbours
        return "no-quote", ref
    squashed = [clean(l) for l in lines]
    if n and want in " ".join(squashed[max(0, n - 4) : n + 3]):
        return "ok", ref
    for i, l in enumerate(squashed):
        if want in l:
            return "moved", "%s:%d" % (path, i + 1)
    if want in " ".join(squashed):  # a quote that runs over a line break
        return "moved", "%s:%d" % (path, n or 1)
    return "quote-missing", ref


def cmd_parse(args):
    target, _, lens = args.run.partition(".")

    def done(status, n="-"):
        print("%s\t%s" % (status, n))
        sys.exit(0)

    open(args.out, "w").close()
    text, _, err = result_text(args.raw)
    if err:
        done("not_run:" + err)
    body = last_block(text, "REVIEW_RESULT v1", args.run)
    if body is None:
        done("not_run:malformed")
    coverage, findings, cur, dropped = "", [], None, 0
    for line in body:
        if not line:
            continue
        if cur is None:
            if line.startswith("COVERAGE:"):
                coverage = clean(line[9:])
            elif re.fullmatch(r"FINDING [A-Za-z0-9_.-]+", line):
                cur = {"id": line.split()[1]}
            else:
                done("not_run:malformed")
        elif line == "END_FINDING":
            findings.append(cur)
            cur = None
        else:
            key, sep, value = line.partition(":")
            if sep and key in FIELDS:
                cur[key] = clean(value)
            else:
                cur["bad"] = True
    if cur is not None or not coverage:
        done("not_run:malformed")
    # One bad finding does not cost the run its good ones; a run with nothing
    # but bad findings is malformed.
    good = [f for f in findings if "bad" not in f and all(k in f for k in FIELDS) and f["SEVERITY"] in SEVERITIES and f["KIND"] in KINDS and f["CLAIM"] and f["REF"]]
    dropped = len(findings) - len(good)
    if dropped and not good:
        done("not_run:malformed")
    good.sort(key=lambda f: f["SEVERITY"])
    kept = good[:MAX_FINDINGS]
    with open(args.out, "w", encoding="utf-8") as fh:
        fh.write("#coverage\t%s\n" % coverage)
        if dropped or len(good) > len(kept):
            fh.write("#lost\t%d malformed finding(s) dropped, %d over the limit of %d cut\n" % (dropped, len(good) - len(kept), MAX_FINDINGS))
        for f in kept:
            status, ref = check_ref(args.root, f["REF"], f["QUOTE"])
            fh.write("\t".join([args.run, target, lens, f["id"], f["SEVERITY"], f["KIND"], ref, status, f["LIVENESS"], f["QUOTE"], f["CLAIM"], f["SCENARIO"], f["TEST"]]) + "\n")
    done("ok", str(len(kept)))


def load_findings(path):
    return [r for r in tsv_rows(path) if len(r) == 13]


def cmd_parse_verify(args):
    def done(status, n="-"):
        print("%s\t%s" % (status, n))
        sys.exit(0)

    open(args.out, "w").close()
    ids = [r[3] for r in load_findings(args.findings)]
    text, _, err = result_text(args.raw)
    if err:
        done("not_run:" + err)
    body = last_block(text, "VERIFY_RESULT v2", args.run)
    if body is None:
        done("not_run:malformed")
    seen = {}
    for line in body:
        if not line:
            continue
        # VERDICT|id|verdict|severity|liveness|reason. The verifier rates the
        # severity and the liveness itself; it never saw the reviewer's.
        parts = line.split("|", 5)
        if len(parts) != 6 or parts[0] != "VERDICT" or parts[2] not in VERDICTS or parts[3] not in SEVERITIES + ("-",):
            done("not_run:malformed")
        if parts[1] in ids:
            seen[parts[1]] = (parts[2], clean(parts[5]), parts[3], clean(parts[4]))
    with open(args.out, "w", encoding="utf-8") as fh:
        for fid in ids:
            fh.write("\t".join((args.run, fid) + seen.get(fid, ("UNVERIFIED", "the verifier gave no verdict", "-", ""))) + "\n")
    done("ok", str(len(seen)))


# ── Synthesis ────────────────────────────────────────────────────────────────
def fingerprint(path, quote, claim):
    """Path and quoted line: stable when lines move or a lens names the kind differently."""
    basis = clean(quote) if len(clean(quote)) >= 12 else clean(claim)[:60]
    return hashlib.sha1(("%s\0%s" % (path, basis)).encode()).hexdigest()[:12]


def ref_parts(ref):
    path, _, line = ref.partition(":")
    line = line.split("-")[0]
    return path, int(line) if line.isdigit() else 0


NOT_DEFAULT = ("setting-off", "no-caller")


def cluster(findings, root=None):
    """One cluster per defect, not per report of it. Two findings in the same
    file are joined when they are within 8 lines of each other, or when one
    sits in the first lines of a function and the other quotes a call of that
    function (a short function and its caller). Two faults far apart in one
    long function stay two rows."""
    items = sorted(findings, key=lambda f: ref_parts(f["ref"]))
    texts = {}
    for f in items:
        path, line = ref_parts(f["ref"])
        if root and path not in texts:
            full = os.path.join(root, path)
            texts[path] = read(full) if os.path.isfile(full) else ""
        f["fn"], at = enclosing(path, texts.get(path, ""), line, True) if line else ("", 0)
        if not f["fn"] or line - at > 12:
            f["fn"] = ""  # not at the head of a function: nothing to match a call against
    parent = list(range(len(items)))

    def find(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    by_path = collections.defaultdict(list)
    for i, f in enumerate(items):
        by_path[ref_parts(f["ref"])[0]].append(i)
    for idx in by_path.values():
        for n, i in enumerate(idx):
            for j in idx[n + 1 :]:
                a, b = items[i], items[j]
                la, lb = ref_parts(a["ref"])[1], ref_parts(b["ref"])[1]
                near = la and lb and abs(lb - la) <= 8
                names = any(len(x["fn"]) >= 8 and re.search(r"\b%s\(" % re.escape(x["fn"]), y["quote"]) for x, y in ((a, b), (b, a)))
                if near or names:
                    parent[find(j)] = find(i)
    groups = collections.OrderedDict()
    for i, f in enumerate(items):
        path, line = ref_parts(f["ref"])
        groups.setdefault(find(i), {"path": path, "line": line, "items": []})["items"].append(f)
    return list(groups.values())


def cell(text, width=0):
    text = clean(text).replace("|", "¦")
    return text[:width] if width else text


def cmd_synth(args):
    out, state, root = args.out, args.state, args.root
    os.makedirs(state, exist_ok=True)
    runs = tsv_rows(os.path.join(out, "results.tsv"))  # run, stage, status, n
    verdicts = {}
    findings = []
    for name in sorted(os.listdir(os.path.join(out, "res"))):
        path = os.path.join(out, "res", name)
        if name.endswith(".verdicts.tsv"):
            for r in tsv_rows(path):
                if len(r) >= 4:
                    verdicts[(r[0], r[1])] = (r[2], r[3], r[4] if len(r) > 4 else "-", r[5] if len(r) > 5 else "")
    coverage, lost = {}, []
    for name in sorted(os.listdir(os.path.join(out, "res"))):
        path = os.path.join(out, "res", name)
        if not name.endswith(".findings.tsv"):
            continue
        for line in read(path).splitlines():
            if line.startswith("#coverage\t"):
                coverage[name[: -len(".findings.tsv")]] = line.split("\t", 1)[1]
            if line.startswith("#lost\t"):
                lost.append("%s: %s" % (name[: -len(".findings.tsv")], line.split("\t", 1)[1]))
        for r in load_findings(path):
            verdict, why, vsev, vlive = verdicts.get((r[0], r[3]), ("UNVERIFIED", "no verify run", "-", ""))
            # Two ratings made apart: the lower one ranks the finding, and a
            # verifier that rated higher is shown, so an under-rated bug is seen.
            sev = max(r[4], vsev) if vsev in SEVERITIES else r[4]
            findings.append(
                {"run": r[0], "unit": r[1], "lens": r[2], "id": r[3], "sev": sev, "rsev": r[4], "vsev": vsev, "vlive": vlive, "kind": r[5], "ref": r[6], "refcheck": r[7], "live": r[8], "quote": r[9], "claim": r[10], "scenario": r[11], "test": r[12], "verdict": verdict, "why": why}
            )
    for f in findings:
        f["fp"] = fingerprint(ref_parts(f["ref"])[0], f["quote"], f["claim"])

    # Ledger: fp, first_seen, last_seen, status, severity, unit, kind, ref, claim, quote.
    ledger_path = os.path.join(state, "ledger.tsv")
    ledger = collections.OrderedDict((r[0], (r + [""])[:10]) for r in tsv_rows(ledger_path) if len(r) >= 9)
    all_lenses = {u["id"]: u["lenses"] for u in load_units()}
    ok_runs = {r[0] for r in runs if r[1] == "review" and r[2] == "ok"}
    for name in os.listdir(os.path.join(out, "res")):  # runs of an earlier call with another --lens
        if name.endswith(".review.tsv"):
            ok_runs |= {r[0] for r in tsv_rows(os.path.join(out, "res", name)) if len(r) >= 3 and r[2] == "ok"}
    # A unit is reviewed only when every lens units.tsv lists for it ran.
    reviewed = {u for u, lenses in all_lenses.items() if all("%s.%s" % (u, l) in ok_runs for l in lenses)}
    # A cross run has one lens; its ledger rows carry its id as the unit. Its
    # id is in `reviewed` for the ledger only: baseline.tsv is written per unit.
    reviewed |= {c["id"] for c in load_cross() if "%s.%s" % (c["id"], c["lens"]) in ok_runs}
    seen_now = set()
    for f in findings:
        old = ledger.get(f["fp"])
        if f["verdict"] == "REFUTED":
            status, f["history"] = "refuted", "refuted"
        elif f["verdict"] == "KNOWN-LIMIT":
            status, f["history"] = "known-limit", "known limit"
        else:
            status = "open"
            if old is None:
                f["history"] = "new"
            elif old[3] == "open":
                # A second synth of the same run (a resume) is not an earlier run.
                f["history"] = "new" if old[1] == args.date else "still open since " + old[1]
            elif old[3] == "fixed":
                f["history"] = "came back"
            else:
                f["history"] = "raised again, was " + old[3]
        seen_now.add(f["fp"])
        ledger[f["fp"]] = [f["fp"], old[1] if old else args.date, args.date, status, f["sev"], f["unit"], f["kind"], f["ref"], f["claim"], f["quote"]]
    gone, quiet = [], []
    for fp, row in ledger.items():
        if fp in seen_now or row[3] != "open" or row[5] not in reviewed:
            continue
        # Not raised again in a unit, or by a cross run, that fully ran: closed when the
        # file or the quoted line is gone, left open (and listed) when it is not.
        path, _ = ref_parts(row[7])
        text = clean(read(os.path.join(root, path))) if os.path.isfile(os.path.join(root, path)) else ""
        if text and (len(row[9]) < 8 or row[9] in text):
            quiet.append(row)
        else:
            row[3] = "fixed"
            gone.append(row)
    with open(ledger_path, "w", encoding="utf-8") as fh:
        fh.write("# fingerprint\tfirst_seen\tlast_seen\tstatus\tseverity\tunit\tkind\tref\tclaim\tquote\n")
        for row in ledger.values():
            fh.write("\t".join(row) + "\n")

    # Baseline: a unit counts as reviewed when every one of its review runs ran.
    baseline = load_baseline(state)
    by_target = collections.defaultdict(list)
    for r in runs:
        if r[1] == "review":
            by_target[r[0].split(".")[0]].append(r[2])
    unit_ids = [u["id"] for u in load_units()]
    for target in by_target:
        if target in reviewed:
            baseline[target] = (args.sha, args.date)
    with open(os.path.join(state, "baseline.tsv"), "w", encoding="utf-8") as fh:
        fh.write("# unit\tlast fully reviewed commit\tdate\n")
        for uid in unit_ids:
            if uid in baseline:
                fh.write("%s\t%s\t%s\n" % (uid, baseline[uid][0], baseline[uid][1]))

    # Report.
    live = [f for f in findings if f["verdict"] not in ("REFUTED", "KNOWN-LIMIT")]
    order = {"CONFIRMED": 0, "PLAUSIBLE": 1, "UNVERIFIED": 2}
    groups = cluster(live, root)
    for g in groups:
        g["lenses"] = sorted({f["lens"] for f in g["items"]})
        g["sev"] = min(f["sev"] for f in g["items"])
        # Off the default path when every verifier that spoke said so.
        said = [f["vlive"] for f in g["items"] if f["vlive"]]
        g["off"] = bool(said) and all(v.startswith(NOT_DEFAULT) for v in said)
        g["verdict"] = min((f["verdict"] for f in g["items"]), key=lambda v: order.get(v, 3))
    bad_ref = ("quote-missing", "no-line", "no-file")
    for g in groups:
        # A reference that does not hold is probably invented: below everything
        # else, unless the verifier confirmed the finding anyway.
        g["shaky"] = g["verdict"] != "CONFIRMED" and all(f["refcheck"] in bad_ref for f in g["items"])
    groups.sort(key=lambda g: (g["shaky"], g["sev"], g["off"], order.get(g["verdict"], 3), -len(g["lenses"]), g["path"]))
    not_run = [r for r in runs if r[2].startswith("not_run")]
    counts = collections.Counter(f["verdict"] for f in findings)
    md = ["# Deep review, %s" % args.date, ""]
    md.append("Commit `%s`. %d review run(s), %d not run. %d finding(s): %d confirmed, %d plausible, %d unverified, %d refuted, %d known limit." % (args.sha[:10], sum(1 for r in runs if r[1] == "review"), len(not_run), len(findings), counts["CONFIRMED"], counts["PLAUSIBLE"], counts["UNVERIFIED"], counts["REFUTED"], counts["KNOWN-LIMIT"]))
    kept_sev = collections.Counter(g["sev"] for g in groups)
    md.append("")
    md.append("Kept, one row per defect: %d (%s). Of the P0 and P1 rows, %d are off the default path (a setting that is off, or no caller)." % (len(groups), ", ".join("%s %d" % (s, kept_sev[s]) for s in SEVERITIES), sum(g["off"] for g in groups if g["sev"] in ("P0", "P1"))))
    md.append("The verifier rated %d finding(s) lower than the reviewer and %d higher; the lower rating ranks a finding, the other is shown beside it." % (sum(f["vsev"] in SEVERITIES and f["vsev"] > f["rsev"] for f in live), sum(f["vsev"] in SEVERITIES and f["vsev"] < f["rsev"] for f in live)))
    # What each unit's reviewers opened with Read, against the unit's file list.
    opened, unread = {}, {}
    for uid in all_lenses:
        scope = [r[0] for r in tsv_rows(os.path.join(out, "files", uid + ".tsv")) if r]
        seen, any_record = set(), False
        for lens in all_lenses[uid]:
            rec = os.path.join(out, "raw", "%s.%s.review.read" % (uid, lens))
            if os.path.isfile(rec):
                any_record = True
                got = read(rec).split("\n")
                seen |= {f for f in scope if any(g == f or g.endswith("/" + f) for g in got)}
        if scope and any_record:
            opened[uid] = (len(seen), len(scope))
            unread[uid] = [f for f in scope if f not in seen]
    kept_unread = [(r[0], r[1]) for r in tsv_rows(os.path.join(state, "unread.tsv")) if len(r) == 2 and r[0] not in unread]
    with open(os.path.join(state, "unread.tsv"), "w", encoding="utf-8") as fh:
        fh.write("# unit\tfile no reviewer opened in the unit's last review\n")
        for uid, path in kept_unread:
            fh.write("%s\t%s\n" % (uid, path))
        for uid, paths in sorted(unread.items()):
            for path in paths:
                fh.write("%s\t%s\n" % (uid, path))
    if opened:
        md.append("Opened with the Read tool, by script: %d of %d files in scope (%d%%). Files nobody opened are listed under Not opened, and the next review of the unit is told to read them first." % (sum(v[0] for v in opened.values()), sum(v[1] for v in opened.values()), 100 * sum(v[0] for v in opened.values()) // max(1, sum(v[1] for v in opened.values()))))
    read_n = scope_n = 0
    cov_of = {}
    for run, text in coverage.items():
        m = re.match(r"\s*(\d+)\s*/\s*~?\s*(\d+)", text)
        if m and int(m.group(2)):
            cov_of[run] = (min(int(m.group(1)), int(m.group(2))), int(m.group(2)))
    for uid in all_lenses:
        best = max((cov_of[r] for r in cov_of if r.split(".")[0] == uid), default=None, key=lambda c: c[0] / c[1])
        if best:
            read_n, scope_n = read_n + best[0], scope_n + best[1]
    if scope_n:
        md.append("Reviewers say they read %d of %d files in scope (%d%%), counting the best-read lens of each unit. What a reviewer did not read was not reviewed: see Numbers per unit." % (read_n, scope_n, 100 * read_n // scope_n))
    md += [
        "",
        "Models wrote the findings; a second model tried to disprove each one. Read the code before you act on any of them.",
        "`Ref` says what a script found at the cited line: `ok` the quoted text is there, `moved` it is in the file at the line now shown,",
        "`quote-missing` / `no-line` / `no-file` the reference does not hold (check these first), `no-quote` no text was quoted.",
        "A run that is listed under Not run says nothing about its unit: it is not a clean result. A run that ran covers only the files its reviewer read.",
        "`Default path`: the verifier's own reading of whether the code runs with default settings.",
    ]
    md += ["", "## Ranked findings", ""]
    if groups:
        md += ["| # | Sev | Verdict | Lenses | Where | Ref | Kind | Default path | History | Claim |", "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
        for i, g in enumerate(groups, 1):
            f = min(g["items"], key=lambda f: (f["sev"], order.get(f["verdict"], 3)))
            also = " (+%d on the same code)" % (len(g["items"]) - 1) if len(g["items"]) > 1 else ""
            sev = g["sev"] if f["vsev"] not in SEVERITIES or f["vsev"] == f["rsev"] else "%s (reviewer %s, verifier %s)" % (g["sev"], f["rsev"], f["vsev"])
            md.append("| %d | %s | %s | %s | `%s` | %s | %s | %s | %s | %s%s |" % (i, sev, g["verdict"], ", ".join(g["lenses"]), f["ref"], f["refcheck"], f["kind"], cell(f["vlive"] or f["live"], 40), f["history"], cell(f["claim"], 300), also))
        md += ["", "## Detail", ""]
        for i, g in enumerate(groups, 1):
            for f in g["items"]:
                md += [
                    "### %d. %s %s `%s` (%s, %s)" % (i, f["sev"], f["kind"], f["ref"], f["run"], f["id"]),
                    "",
                    "- Claim: " + f["claim"],
                    "- Quoted: `%s` (ref %s)" % (f["quote"].replace("`", "'"), f["refcheck"]),
                    "- Failure scenario: " + f["scenario"],
                    "- Liveness, reviewer: " + f["live"],
                    "- Liveness, verifier: " + (f["vlive"] or "-"),
                    "- Severity: reviewer %s, verifier %s" % (f["rsev"], f["vsev"]),
                    "- Test to add: " + f["test"],
                    "- Verifier: %s. %s" % (f["verdict"], f["why"]),
                    "",
                ]
    else:
        md.append("None.")
    md += ["## Numbers per unit", "", "| Unit | Findings kept | P0 | P1 | Mutants survived / run | Files opened / in scope | Files read, as the reviewer says | Reviewer coverage |", "| --- | --- | --- | --- | --- | --- | --- | --- |"]
    mut = collections.defaultdict(lambda: [0, 0])
    for r in tsv_rows(os.path.join(out, "mutation.tsv")):
        if len(r) >= 8 and r[7] in ("survived", "killed"):
            mut[r[0]][1] += 1
            mut[r[0]][0] += r[7] == "survived"
    for target in sorted(by_target):
        mine = [f for f in live if f["unit"] == target]
        cov = "; ".join("%s: %s" % (k.split(".", 1)[1], v) for k, v in sorted(coverage.items()) if k.split(".")[0] == target)
        nums = "; ".join("%s %d/%d" % (k.split(".", 1)[1], v[0], v[1]) for k, v in sorted(cov_of.items()) if k.split(".")[0] == target) or "-"
        md.append("| %s | %d | %d | %d | %s | %s | %s | %s |" % (target, len(mine), sum(f["sev"] == "P0" for f in mine), sum(f["sev"] == "P1" for f in mine), "%d / %d" % tuple(mut[target]) if target in mut else "-", "%d / %d" % opened[target] if target in opened else "-", nums, cell(cov, 200)))
    if unread:
        md += ["", "## Not opened (%d files)" % sum(len(v) for v in unread.values()), "", "No reviewer of the unit opened these with Read. A search hit is not a read."]
        for uid, paths in sorted(unread.items()):
            if paths:
                md.append("- %s (%d): %s" % (uid, len(paths), ", ".join("`%s`" % p for p in paths)))
    md += ["", "## Against the ledger", ""]
    md.append("- New: %d. Still open from an earlier run: %d. Came back after a fix: %d." % (sum(f["history"] == "new" for f in live), sum(f["history"].startswith("still") for f in live), sum(f["history"] == "came back" for f in live)))
    md.append("- Open in the ledger, unit or cross run reviewed, not raised again (%d): they stay open. Check and close them by hand in `ledger.tsv`." % len(quiet))
    md += ["  - `%s` %s" % (r[7], cell(r[8], 160)) for r in quiet]
    md.append("- Closed because the cited file or the quoted line is gone (%d)." % len(gone))
    md += ["  - `%s` %s" % (r[7], cell(r[8], 160)) for r in gone[:40]]
    if lost:
        md += ["", "## Findings lost in parsing", ""] + ["- " + l for l in lost]
    for title, verdict in (("Refuted by the verifier", "REFUTED"), ("Known limits, not findings", "KNOWN-LIMIT")):
        rows = [f for f in findings if f["verdict"] == verdict]
        md += ["", "## %s (%d)" % (title, len(rows)), ""]
        if verdict == "KNOWN-LIMIT" and rows:
            md += ["Confirm each: open the document the verifier names. Later reviewers of a unit are given that unit's rows as limits a verifier called documented, with this run's date (a row of a cross-cutting run is given to no reviewer); where no document states it, set the row to `open` in `ledger.tsv`.", ""]
        md += ["- %s `%s` %s. Verifier: %s" % (f["sev"], f["ref"], cell(f["claim"], 200), cell(f["why"], 200)) for f in rows] or ["None."]
    md += ["", "## Not run (%d)" % len(not_run), ""]
    md += ["- %s (%s): %s" % (r[0], r[1], r[2][8:]) for r in not_run] or ["None."]
    with open(os.path.join(out, "README.md"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(md) + "\n")
    with open(os.path.join(out, "findings.tsv"), "w", encoding="utf-8") as fh:
        fh.write("# run\tid\tseverity\tkind\tref\trefcheck\tverdict\thistory\tliveness\tclaim\tscenario\ttest\treviewer_severity\tverifier_severity\tverifier_liveness\n")
        for f in findings:
            fh.write("\t".join([f["run"], f["id"], f["sev"], f["kind"], f["ref"], f["refcheck"], f["verdict"], f["history"], f["live"], f["claim"], f["scenario"], f["test"], f["rsev"], f["vsev"], f["vlive"]]) + "\n")
    print("findings %d kept %d not_run %d" % (len(findings), len(live), len(not_run)))


def cmd_prompt(args):
    """Joins the prompt parts and fills {NAME} placeholders, with no pattern rules:
    a value may hold &, a backslash or a brace and arrives as it is."""
    text = "".join(read(p) for p in args.part)
    values = dict(kv.split("=", 1) for kv in args.set or [])
    for kv in args.set_file or []:
        key, path = kv.split("=", 1)
        values[key] = read(path).rstrip("\n")
    sys.stdout.write(re.sub(r"\{([A-Z]+)\}", lambda m: values.get(m.group(1), m.group(0)), text))


def main():
    ap = argparse.ArgumentParser(prog="drlib.py")
    ap.add_argument("--root", default=".")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("units")
    p.add_argument("--check", action="store_true")
    p = sub.add_parser("files")
    p.add_argument("--unit", required=True)
    p = sub.add_parser("select")
    p.add_argument("--state", required=True)
    p.add_argument("--full", action="store_true")
    p.add_argument("--only")
    p.add_argument("--rotate", type=int, default=3)
    p = sub.add_parser("facts")
    p.add_argument("--unit", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--state")
    p.add_argument("--mutation")
    p = sub.add_parser("parse")
    p.add_argument("--run", required=True)
    p.add_argument("--raw", required=True)
    p.add_argument("--out", required=True)
    p = sub.add_parser("parse-verify")
    p.add_argument("--run", required=True)
    p.add_argument("--raw", required=True)
    p.add_argument("--findings", required=True)
    p.add_argument("--out", required=True)
    p = sub.add_parser("prompt")
    p.add_argument("--part", action="append", required=True)
    p.add_argument("--set", action="append")
    p.add_argument("--set-file", action="append")
    p = sub.add_parser("synth")
    p.add_argument("--out", required=True)
    p.add_argument("--state", required=True)
    p.add_argument("--sha", required=True)
    p.add_argument("--date", required=True)
    args = ap.parse_args()
    args.root = os.path.abspath(args.root)
    {"units": cmd_units, "files": cmd_files, "select": cmd_select, "facts": cmd_facts, "parse": cmd_parse, "parse-verify": cmd_parse_verify, "prompt": cmd_prompt, "synth": cmd_synth}[args.cmd](args)


if __name__ == "__main__":
    main()
