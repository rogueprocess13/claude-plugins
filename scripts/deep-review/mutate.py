#!/usr/bin/env python3
"""mutate.py: a small mutation sample for one unit of the deep review.

"This test proves nothing" is an opinion until a changed line survives it.
For a few code files of the unit, this script changes one line at a time
(flips a comparison, an exit code, a boolean), runs the test files that name
the changed file, and records whether any of them noticed. It works in a
separate checkout (--sandbox), never in the repository itself, runs one test
at a time, and stops at a time budget. A changed line may break a clean-up
step, so each test runs with an allow-listed environment, a scratch HOME and
temp folder and, where bubblewrap works, a read-only file system outside the
checkout. No model is involved.

Usage: mutate.py --root DIR --sandbox DIR --unit U --out FILE
                 [--state DIR] [--files N] [--per-file N] [--budget SECONDS]
                 [--wrap CMD]      a command to run each test under (capped.sh)

Appends to --out: unit, file, line, operator, original, mutated, tests,
result, seconds. Result is survived | killed | timeout | uncovered. A file whose tests
fail before any change is recorded once with result baseline-fail, and a
file with no usable test with no-test. First the (at most 3) tests that are
most about the file run: its name in the test's name, then the number of
times the test mentions it. A change that passes those meets up to 4 more
tests that name the file, the ones that name the changed function first;
only then is it `survived`. Tests slower than 180 s are left out.
With --map (a coverage map built in CI, see coverage-map.sh) and a file that
has not changed since the map was built, the tests are instead the up to 7
quickest that really run the changed line, and a line that no test runs is
recorded as `uncovered` without running anything. A line that
stands word for word in three or more code files is not changed: such a copy
is held equal by a test of its own, which names none of the files.
"""
import argparse
import collections
import hashlib
import os
import random
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import covmap  # noqa: E402
import drlib  # noqa: E402

# (pattern, replacement): the first pattern that matches a line is used.
BASH_OPS = [
    (r" -eq ", " -ne "),
    (r" -ne ", " -eq "),
    (r" -lt ", " -ge "),
    (r" -gt ", " -le "),
    (r" -ge ", " -lt "),
    (r" -le ", " -gt "),
    (r" == ", " != "),
    (r" != ", " == "),
    (r"\[ -z ", "[ -n "),
    (r"\[ -n ", "[ -z "),
    (r"\breturn 0\b(?![\d.])", "return 1"),
    (r"\breturn 1\b(?![\d.])", "return 0"),
    (r"\bexit 0\b(?![\d.])", "exit 1"),
    (r"\bexit 1\b(?![\d.])", "exit 0"),
]
PY_OPS = [
    (r" == ", " != "),
    (r" != ", " == "),
    (r" is not None\b", " is None"),
    (r" is None\b", " is not None"),
    (r" < ", " >= "),
    (r" > ", " <= "),
    (r" >= ", " < "),
    (r" <= ", " > "),
    (r"\breturn True\b", "return False"),
    (r"\breturn False\b", "return True"),
    (r"\bif not ", "if "),
    (r" and ", " or "),
]
SKIP_LINE = re.compile(r"^\s*(#|echo\b|printf\b|log\w*\b|plog\b|print\(|\"|'|raise\b|logger\.|_log\()")
HEREDOC = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")
SLOW_TEST = 180.0  # seconds: slower tests are left out of the sample
DEFAULT_SECONDS = 20.0
CHILD = None  # the test that is running, so a signal can stop it
JAIL = []  # the bubblewrap prefix, set in main()


KEEP_ENV = ("PATH", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "USER", "LOGNAME", "SHELL", "TZ")


def test_env(sandbox):
    """The tests' environment, built from a short allow-list: no token, agent
    socket or fleet setting of the person reaches a changed line. HOME, the
    temp folder and the git config are scratch copies beside the checkout, and
    the libraries are the checkout's own, not an installed copy, so the changed
    line is the one that runs."""
    scratch = sandbox.rstrip("/") + ".scratch"
    for sub in ("home", "tmp", "ticket-tmp"):
        os.makedirs(os.path.join(scratch, sub), exist_ok=True)
    gitconfig = os.path.join(scratch, "home", ".gitconfig")
    with open(gitconfig, "w", encoding="utf-8") as fh:
        fh.write("[user]\n\tname = deep-review\n\temail = deep-review@example.invalid\n[init]\n\tdefaultBranch = main\n")
    env = {k: os.environ[k] for k in KEEP_ENV if k in os.environ}
    env.update(HOME=scratch + "/home", TMPDIR=scratch + "/tmp", TICKET_TMP_DIR=scratch + "/ticket-tmp", GIT_CONFIG_GLOBAL=gitconfig, PYTHONDONTWRITEBYTECODE="1")
    env["PATH"] = os.path.dirname(os.path.realpath(sys.executable)) + os.pathsep + env.get("PATH", "/usr/bin:/bin")
    env["PYTHONUSERBASE"] = os.path.join(os.path.expanduser("~"), ".local")  # read, never written
    lib = os.path.join(sandbox, "ticket-auto-pipeline", "lib")
    if os.path.isdir(lib):
        env["CLAUDE_SKILLS_LIB"] = lib
    return env


def jail(sandbox):
    """A bubblewrap prefix: the whole file system read-only, only the checkout
    and its scratch folder writable, /tmp a scratch folder. Empty when bwrap is
    missing, does not work here, or DEEP_REVIEW_NO_BWRAP is set; the scratch
    environment above is then the only fence, and main() says so."""
    scratch = sandbox.rstrip("/") + ".scratch"
    if os.environ.get("DEEP_REVIEW_NO_BWRAP") or not shutil.which("bwrap"):
        return []
    cmd = ["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--bind", scratch + "/tmp", "/tmp", "--bind", sandbox, sandbox, "--bind", scratch, scratch, "--die-with-parent"]
    ok = subprocess.run(cmd + ["true"], capture_output=True, check=False).returncode == 0
    return cmd if ok else []


def stop(signum, _frame):
    if CHILD is not None:
        try:
            os.killpg(CHILD.pid, signal.SIGKILL)
        except OSError:
            pass
    raise KeyboardInterrupt


def durations(root):
    out = {}
    for row in drlib.tsv_rows(os.path.join(root, "scripts/test-durations.tsv")):
        if len(row) == 2:
            try:
                out[row[0].split()[-1]] = float(row[1])
            except ValueError:
                pass
    return out


def test_cmd(test):
    if test.endswith(".py"):
        return [sys.executable, "-m", "pytest", test, "-q", "-x", "-p", "no:cacheprovider"]
    return ["bash", test]


def run_test(sandbox, test, limit, wrap, env):
    """True passed, False failed, None timed out. The wrapper keeps the caller's
    environment (a CPU cap may need it); the test gets only `env`."""
    global CHILD
    clean_env = ["env", "-i"] + ["%s=%s" % kv for kv in env.items()]
    cmd = wrap + JAIL + clean_env + test_cmd(test)
    CHILD = proc = subprocess.Popen(cmd, cwd=sandbox, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        return proc.wait(timeout=limit) == 0
    except subprocess.TimeoutExpired:
        return None
    finally:  # also stops what a finished test left running
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        proc.wait()
        CHILD = None


def parses(path):
    if path.endswith(".py"):
        return subprocess.run(["python3", "-m", "py_compile", path], capture_output=True, check=False, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1")).returncode == 0
    return subprocess.run(["bash", "-n", path], capture_output=True, check=False).returncode == 0


def copied_lines(root):
    """Lines of code that stand in three or more code files."""
    seen = collections.Counter()
    for path in drlib.tracked(root):
        if path.endswith(drlib.CODE_EXT) and not drlib.is_test(path):
            seen.update({ln.strip() for ln in drlib.read(os.path.join(root, path)).split("\n") if len(ln.strip()) >= 16})
    return {ln for ln, n in seen.items() if n >= 3}


def in_string(line, pos):
    """True when `pos` is inside a quoted string of the line (a message, not code)."""
    quote = None
    for ch in line[:pos]:
        if quote is None and ch in "\"'":
            quote = ch
        elif ch == quote:
            quote = None
    return quote is not None


def candidates(path, lines, first, last, copied=frozenset()):
    """(line number, operator, changed line) for lines of code: not a comment, a
    message, a here-document or a multi-line string, and only before a trailing
    comment."""
    py = path.endswith(".py")
    ops = PY_OPS if py else BASH_OPS
    out, until, in_string = [], None, False
    for i, line in enumerate(lines, 1):
        if py:
            quotes = line.count('"""') + line.count("'''")
            if in_string or quotes:
                in_string = in_string != (quotes % 2 == 1)
                continue
        else:
            if until is not None:
                if line.strip() == until:
                    until = None
                continue
            m = HEREDOC.search(line)
            if m:
                until = m.group(1)
                continue
        if not (first <= i <= last) or SKIP_LINE.match(line) or line.strip() in copied:
            continue
        code_end = line.find(" #") if line.find(" #") >= 0 else len(line)
        for pat, new in ops:
            m = re.search(pat, line)
            if m and m.end() <= code_end and not (py and in_string(line, m.start())):
                out.append((i, "%s→%s" % (m.group(0).strip(), new.strip()), line[: m.start()] + new + line[m.end() :]))
                break
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--sandbox", required=True)
    ap.add_argument("--unit", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--state")
    ap.add_argument("--files", type=int, default=5)
    ap.add_argument("--per-file", type=int, default=3)
    ap.add_argument("--budget", type=float, default=480)
    ap.add_argument("--wrap", default="")
    ap.add_argument("--map", default="")
    args = ap.parse_args()
    root, sandbox = os.path.abspath(args.root), os.path.abspath(args.sandbox)
    if not os.path.isdir(sandbox) or os.path.samefile(root, sandbox):
        drlib.die("mutate: --sandbox must be a separate checkout")
    wrap = shlex.split(args.wrap)
    env = test_env(sandbox)
    global JAIL
    JAIL = jail(sandbox)
    if not JAIL:
        print("mutate: no bubblewrap sandbox here; tests run with a scratch HOME and temp folder only", file=sys.stderr)
    signal.signal(signal.SIGTERM, stop)
    units = drlib.load_units()
    by_unit, _, tests = drlib.assign(root, units)
    if args.unit not in by_unit:
        drlib.die("no unit " + args.unit)
    texts = drlib.test_refs(root, tests)
    secs = durations(root)
    copied = copied_lines(root)
    base = drlib.load_baseline(args.state).get(args.unit, ("", ""))[0] if args.state else ""
    code = [f for f in by_unit[args.unit] if f.endswith(drlib.CODE_EXT)]
    changed = set(drlib.changed_since(root, base, code)) if base else set()
    rng = random.Random(int(hashlib.sha1(args.unit.encode()).hexdigest()[:8], 16))
    # Changed files first, then files with the most lines; stable for one commit.
    code.sort(key=lambda f: (f not in changed, -drlib.line_count(root, f), f))
    started, baseline_ok, done_files = time.time(), {}, 0
    rows = []

    def record(path, line, op, old, new, used, result, took):
        rows.append([args.unit, path, str(line), op, drlib.clean(old), drlib.clean(new), ",".join(os.path.basename(t) for t in used), result, "%.0f" % took])
        with open(args.out, "a", encoding="utf-8") as fh:  # at once: an interrupted unit keeps its rows
            fh.write("\t".join(rows[-1]) + "\n")

    map_commit, cov = covmap.load(args.map)
    if args.map and not cov:
        print("mutate: no usable coverage map at %s; tests are picked by file name" % args.map, file=sys.stderr)

    def unchanged_since_map(path):
        if not map_commit:
            return False
        return subprocess.run(["git", "-C", root, "diff", "--quiet", map_commit, "HEAD", "--", path], capture_output=True, check=False).returncode == 0

    def passes_unchanged(test):
        if test not in baseline_ok:
            baseline_ok[test] = run_test(sandbox, test, max(90, 4 * secs.get(test, DEFAULT_SECONDS)), wrap, env) is True
        return baseline_ok[test]

    def with_map(path):
        """Each change meets the tests that run its line, by the map."""
        target = os.path.join(sandbox, path)
        original = drlib.read(target)
        lines = original.split("\n")
        cands = candidates(path, lines, *drlib.slice_range(root, args.unit, path), copied)
        rng.shuffle(cands)

        def covering(line_no):
            tests = [t for t in cov[path].get(line_no, ()) if t in texts and secs.get(t, DEFAULT_SECONDS) <= SLOW_TEST]
            return sorted(tests, key=lambda t: (secs.get(t, DEFAULT_SECONDS), t))[:7]

        cands.sort(key=lambda c: not covering(c[0]))  # covered lines first, the shuffle kept within each half
        made = bare = 0
        for line_no, op, mutated in cands:
            if made >= args.per_file or time.time() - started > args.budget:
                break
            tests = covering(line_no)
            if not tests:
                if bare == 0:  # one per file: it is a finding, more of them are noise
                    record(path, line_no, op, lines[line_no - 1], mutated, [], "uncovered", 0)
                bare += 1
                continue
            tests = [t for t in tests if passes_unchanged(t)]
            if not tests:
                continue
            patched = list(lines)
            patched[line_no - 1] = mutated
            try:
                with open(target, "w", encoding="utf-8") as fh:
                    fh.write("\n".join(patched))
                if not parses(target):
                    continue
                t0, result, ran = time.time(), "survived", []
                for test in tests:
                    ran.append(test)
                    passed = run_test(sandbox, test, max(90, 4 * secs.get(test, DEFAULT_SECONDS)), wrap, env)
                    if passed is not True:
                        result = "timeout" if passed is None else "killed"
                        break
                record(path, line_no, op, lines[line_no - 1], mutated, ran, result, time.time() - t0)
                made += 1
            finally:
                with open(target, "w", encoding="utf-8") as fh:
                    fh.write(original)

    for path in code:
        if done_files >= args.files or time.time() - started > args.budget:
            break
        if path in cov and unchanged_since_map(path):
            with_map(path)
            done_files += 1
            continue
        # The tests most about this file first: its name in the test's name, then
        # how often the test mentions it. A test that only names the file in
        # passing would let every change "survive" and prove nothing.
        stem = re.sub(r"[-_]", "", os.path.splitext(os.path.basename(path))[0]).lower()
        base = os.path.basename(path)

        def about(test):
            named = stem in re.sub(r"[-_]", "", os.path.basename(test)).lower()
            return (not named, -texts[test].count(base if path.endswith(".sh") else base[:-3]), secs.get(test, DEFAULT_SECONDS))

        mapped = sorted((t for t in drlib.tests_for(path, texts) if secs.get(t, DEFAULT_SECONDS) <= SLOW_TEST), key=about)
        usable = []
        for test in mapped[:4]:
            if test not in baseline_ok:
                baseline_ok[test] = run_test(sandbox, test, max(90, 4 * secs.get(test, DEFAULT_SECONDS)), wrap, env) is True
            if baseline_ok[test]:
                usable.append(test)
            if len(usable) == 3:
                break
        if not usable:
            record(path, 0, "-", "", "", mapped[:4], "baseline-fail" if mapped else "no-test", 0)
            continue
        target = os.path.join(sandbox, path)
        original = drlib.read(target)
        lines = original.split("\n")
        first, last = drlib.slice_range(root, args.unit, path)
        cands = candidates(path, lines, first, last, copied)
        others = [t for t in mapped if t not in usable]
        rng.shuffle(cands)
        made = 0
        for line_no, op, mutated in cands:
            if made >= args.per_file or time.time() - started > args.budget:
                break
            patched = list(lines)
            patched[line_no - 1] = mutated
            try:
                with open(target, "w", encoding="utf-8") as fh:
                    fh.write("\n".join(patched))
                if not parses(target):
                    continue
                t0, result, ran = time.time(), "survived", []
                # A change that passes the tests most about the file meets up to
                # 4 more that name the file, those naming its function first.
                fn = drlib.enclosing(path, original, line_no)
                more = sorted(others, key=lambda t: (not (fn and re.search(r"\b%s\b" % re.escape(fn), texts[t])), about(t)))
                extra = 0
                for test in usable + more:
                    second = test not in usable
                    if second:
                        if extra >= 4 or time.time() - started > args.budget:
                            break
                        if test not in baseline_ok:
                            with open(target, "w", encoding="utf-8") as fh:
                                fh.write(original)
                            baseline_ok[test] = run_test(sandbox, test, max(90, 4 * secs.get(test, DEFAULT_SECONDS)), wrap, env) is True
                            with open(target, "w", encoding="utf-8") as fh:
                                fh.write("\n".join(patched))
                        if not baseline_ok[test]:
                            continue
                        extra += 1
                    ran.append(test)
                    passed = run_test(sandbox, test, max(90, 4 * secs.get(test, DEFAULT_SECONDS)), wrap, env)
                    if passed is None:
                        result = "timeout"
                        break
                    if not passed:
                        result = "killed"
                        break
                record(path, line_no, op, lines[line_no - 1], mutated, ran, result, time.time() - t0)
                made += 1
            finally:
                with open(target, "w", encoding="utf-8") as fh:
                    fh.write(original)
        done_files += 1
    tally = {k: sum(r[7] == k for r in rows) for k in ("survived", "killed", "timeout", "uncovered", "no-test", "baseline-fail")}
    print("%s: %s" % (args.unit, " ".join("%s=%d" % kv for kv in tally.items())))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
