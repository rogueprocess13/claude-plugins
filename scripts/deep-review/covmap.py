#!/usr/bin/env python3
"""covmap.py: which test file runs which line of code.

The deep review's mutation sample needs to know which tests can notice a
change to a line. Picking tests by file name runs the wrong ones. This file
builds and reads a map from one full run of the test suite (in CI, see
.github/workflows/coverage-map.yml):

  reduce   read one test's bash trace from a named pipe until SIGTERM, then
           write `test<TAB>path<TAB>line ranges` rows
  python   the same rows from the coverage.py data files of one test
  merge    join the rows of all tests into one gzip file with a header
  show     print the tests that run a line: show MAP PATH LINE

A path outside the repository (a test that copies a script into a scratch
folder) is matched to the tracked file with the same name and the longest
common path ending; a name that fits several different files is dropped.
The map is evidence of what ran, not of what was checked: a test that runs
a line may still assert nothing about it.
"""
import argparse
import collections
import glob
import gzip
import os
import re
import signal
import subprocess
import sys

TRACE = re.compile(r"^\++\|([^|\n]+)\|(\d+)\| ")
CODE_EXT = (".sh", ".py")


class Paths:
    """Maps a path as a test saw it to a tracked code file."""

    def __init__(self, root):
        self.root = os.path.realpath(root)
        out = subprocess.run(["git", "-C", self.root, "ls-files"], capture_output=True, text=True, check=False).stdout
        self.tracked = {p for p in out.split("\n") if p.endswith(CODE_EXT)}
        self.by_name = collections.defaultdict(list)
        for p in self.tracked:
            self.by_name[os.path.basename(p)].append(p)
        self.cache = {}

    def _same(self, paths):
        blobs = set()
        for p in paths:
            try:
                with open(os.path.join(self.root, p), "rb") as fh:
                    blobs.add(fh.read())
            except OSError:
                return False
        return len(blobs) == 1

    def resolve(self, seen):
        """Tracked files `seen` stands for: one, several identical copies, or none."""
        if seen in self.cache:
            return self.cache[seen]
        found = ()
        real = os.path.realpath(seen) if os.path.isabs(seen) else os.path.realpath(os.path.join(self.root, seen))
        rel = os.path.relpath(real, self.root)
        if rel in self.tracked:
            found = (rel,)
        else:
            cands = self.by_name.get(os.path.basename(seen), [])
            parts = seen.replace("\\", "/").split("/")

            def tail(p):
                q, n = p.split("/"), 0
                while n < min(len(q), len(parts)) and q[-1 - n] == parts[-1 - n]:
                    n += 1
                return n

            if cands:
                best = max(tail(p) for p in cands)
                top = [p for p in cands if tail(p) == best]
                if len(top) == 1 or self._same(top):
                    found = tuple(sorted(top))
        self.cache[seen] = found
        return found


def ranges(lines):
    out, start, prev = [], None, None
    for n in sorted(lines):
        if start is None:
            start = prev = n
        elif n == prev + 1:
            prev = n
        else:
            out.append("%d-%d" % (start, prev) if prev > start else str(start))
            start = prev = n
    if start is not None:
        out.append("%d-%d" % (start, prev) if prev > start else str(start))
    return ",".join(out)


def write_rows(out, test, hits):
    with open(out, "a", encoding="utf-8") as fh:
        for path in sorted(hits):
            if hits[path]:
                fh.write("%s\t%s\t%s\n" % (test, path, ranges(hits[path])))


def cmd_reduce(args):
    paths, hits, stop = Paths(args.root), collections.defaultdict(set), []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    # Read and write: the pipe then never reports its end while tests come and go.
    fd = os.open(args.fifo, os.O_RDWR | os.O_NONBLOCK)
    buf = b""

    def take(chunk):
        nonlocal buf
        buf += chunk
        *whole, buf = buf.split(b"\n")
        for raw in whole:
            m = TRACE.match(raw.decode("utf-8", "replace"))
            if m:
                for path in paths.resolve(m.group(1)):
                    hits[path].add(int(m.group(2)))

    import select

    while True:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if ready:
            try:
                chunk = os.read(fd, 1 << 20)
            except BlockingIOError:
                chunk = b""
            if chunk:
                take(chunk)
                continue
        if stop:
            break
    os.close(fd)
    write_rows(args.out, args.test, hits)


def cmd_python(args):
    try:
        from coverage import CoverageData
    except ImportError:
        print("covmap: the coverage package is not installed; no Python rows", file=sys.stderr)
        return
    paths, hits = Paths(args.root), collections.defaultdict(set)
    for name in sorted(glob.glob(os.path.join(args.data, ".coverage*"))):
        try:
            data = CoverageData(basename=name)
            data.read()
            for seen in data.measured_files():
                for path in paths.resolve(seen):
                    hits[path].update(data.lines(seen) or ())
        except Exception as exc:  # noqa: BLE001  one torn data file must not lose the rest
            print("covmap: %s: %s" % (name, exc), file=sys.stderr)
    write_rows(args.out, args.test, hits)


def cmd_merge(args):
    rows = set()
    for part in args.parts:
        with open(part, encoding="utf-8") as fh:
            rows.update(line.rstrip("\n") for line in fh if line.count("\t") == 2)
    merged = collections.defaultdict(set)
    for row in rows:
        test, path, spec = row.split("\t")
        merged[(test, path)].update(expand(spec))
    with gzip.open(args.out, "wt", encoding="utf-8") as fh:
        fh.write("# coverage-map v1\tcommit %s\tdate %s\n" % (args.sha, args.date))
        for test, path in sorted(merged):
            fh.write("%s\t%s\t%s\n" % (test, path, ranges(merged[(test, path)])))
    kinds = collections.Counter(os.path.splitext(p)[1] for _, p in merged)
    print("coverage-map: %d test files, %d code files (%s)" % (len({t for t, _ in merged}), len({p for _, p in merged}), ", ".join("%s %d" % kv for kv in sorted(kinds.items()))))
    missing = [ext for ext in args.need if not kinds[ext]]
    if missing:
        sys.exit("coverage-map: no rows for %s: that half of the map was not collected" % ", ".join(missing))


MAX_LINE = 200000  # no code file is longer; a larger number is a broken or hostile map


def expand(spec):
    for part in spec.split(","):
        a, _, b = part.partition("-")
        b = b or a
        if a.isdigit() and b.isdigit() and 0 < int(a) <= int(b) <= MAX_LINE:
            yield from range(int(a), int(b) + 1)


def load(path):
    """(commit, {code path: {line: set of tests}}); (None, {}) when there is no usable map."""
    if not path or not os.path.isfile(path):
        return None, {}
    commit, out = None, collections.defaultdict(lambda: collections.defaultdict(set))
    try:
        with gzip.open(path, "rt", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("#"):
                    m = re.search(r"\tcommit ([0-9a-f]{7,40})", line)
                    commit = m.group(1) if m else commit
                    continue
                parts = line.rstrip("\n").split("\t")
                if len(parts) == 3 and ROW.fullmatch(line.rstrip("\n")):
                    for n in expand(parts[2]):
                        out[parts[1]][n].add(parts[0])
    except (OSError, EOFError, UnicodeDecodeError):
        return None, {}
    return commit, out


ROW = re.compile(r"[A-Za-z0-9_./-]+\t[A-Za-z0-9_./-]+\t[0-9,-]+")


def cmd_check(args):
    """Exit 0 when the file is a map of the given commit and nothing else."""
    try:
        with gzip.open(args.map, "rt", encoding="utf-8") as fh:
            head = fh.readline().rstrip("\n")
            if not re.fullmatch(r"# coverage-map v1\tcommit %s\tdate \d{4}-\d{2}-\d{2}" % re.escape(args.sha), head):
                sys.exit(1)
            for line in fh:
                if not ROW.fullmatch(line.rstrip("\n")):
                    sys.exit(1)
    except (OSError, EOFError, UnicodeDecodeError):
        sys.exit(1)


def cmd_show(args):
    commit, cov = load(args.map)
    print("map of commit %s" % commit)
    for test in sorted(cov.get(args.path, {}).get(args.line, ())):
        print(test)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("reduce", "python"):
        p = sub.add_parser(name)
        p.add_argument("--root", required=True)
        p.add_argument("--test", required=True)
        p.add_argument("--out", required=True)
        p.add_argument("--fifo" if name == "reduce" else "--data", required=True)
    p = sub.add_parser("merge")
    p.add_argument("--out", required=True)
    p.add_argument("--sha", required=True)
    p.add_argument("--date", required=True)
    p.add_argument("--need", action="append", default=[])
    p.add_argument("parts", nargs="+")
    p = sub.add_parser("check")
    p.add_argument("map")
    p.add_argument("sha")
    p = sub.add_parser("show")
    p.add_argument("map")
    p.add_argument("path")
    p.add_argument("line", type=int)
    args = ap.parse_args()
    {"reduce": cmd_reduce, "python": cmd_python, "merge": cmd_merge, "check": cmd_check, "show": cmd_show}[args.cmd](args)


if __name__ == "__main__":
    main()
