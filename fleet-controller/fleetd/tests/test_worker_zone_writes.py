"""Plain writes left in control-run code: counted, and the count only goes
down (two-user-split, slice P3).

In a two-user deployment control must write into a worker's folder through
one writer, `fleetd/worker_file.py`: the parent reached by descriptor with no
link followed, an explicit mode, the owner checked. A plain write (`open(…,
'w')`, `os.replace`, a shell redirect) has none of that. This test counts the
ones that are left, per file, against
`fixtures/worker-zone/plain-writes.tsv`:

- **fleetd/*.py** (all but `worker_file.py` itself): every plain write,
  wherever it goes. The text of a call does not say which folder it lands
  in, so the writes into control's own directory are counted too, and the
  row's reason says what they are. Forms: `open` in a write mode, `os.open`
  with a write flag, a number or flags the scan cannot read, `os` and `shutil`
  calls that make, rename, remove, link or change a file, the same `Path`
  methods, and `tempfile` with `dir=`; also under a name of their own
  (`from os import replace`, `import os as o`).
- **control-run bash** (the fleet-controller and ticket-auto-pipeline rows of
  `scripts/no-eval-source-control.txt`): each line with a redirect (`&>` and
  `>&` too), `tee`, `mv`, `cp`, `ln`, `touch`, `mkdir`, `rm`, `rmdir`,
  `unlink`, `chmod`, `truncate`, `install`, `dd of=` or `sed` with `-i`
  among its options whose target names something in a worker's folder
  (a log, the outbox, a manifest, notes, the run records, the scratch files,
  the ticket workspace), directly or through a variable set from such a name
  in the same file. In a two-user deployment these scripts write through
  `lib/worker-zone.sh` (slice P3b), which starts `fleetd/zone_io.py`; the
  lines counted are the plain form a script or that library keeps for a
  deployment with no deployment file, and the sites left for slice P3c.

Rules, the same as the other baselines of this repository:

- the file holds today's number: a higher count fails, and a lower one fails
  until the row is lowered (or removed at zero) in the same change;
- against the base ref (`WORKER_ZONE_WRITES_BASE`, default `origin/main`) a
  row that is new or higher needs `# allow-growth: <reason>` directly above
  it, and that line is removed once the base ref holds the same count. With
  no base ref, or one that has no such file yet, this part is skipped.

A baseline row is today's behaviour, not an approval: a site a two-user
fleetd can reach in a worker's folder goes through `worker_file` there, and
its plain form stays for a deployment with no deployment file.

The block that loads `lib/worker-zone.sh` is left out: its text is fixed by
test_worker_zone_loader.py.

What the scan cannot see: a write by a program a script starts (`jq`,
`python3`, `git`), a path that reaches a function as an argument (`local
f="$1"; echo x >>"$f"`) in a script that is not in `BASH_WRITERS` below (in
those, every write line counts), a name built at run time, a variable set from a command's output (but for `dirname`,
`mktemp` and functions named `…_path`, `…_file`, `…_dir`). It counts lines (bash) and calls (Python). It is a ratchet for
honest code, not a security control.

Print today's rows:  python3 test_worker_zone_writes.py --counts
Print every site:    python3 test_worker_zone_writes.py --lines
"""
import ast
import os
import re
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import worker_zone_loader  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
FLEETD = REPO / 'fleet-controller' / 'fleetd'
REL = 'fleet-controller/fleetd/tests/fixtures/worker-zone/plain-writes.tsv'
BASELINE = REPO / REL
CONTROL_LIST = REPO / 'scripts' / 'no-eval-source-control.txt'
WRITER = 'worker_file.py'
# Their write functions take the path as an argument, so every write line
# counts.
BASH_WRITERS = tuple(f'ticket-auto-pipeline/lib/{name}.sh' for name in (
    'capture-transcript', 'events', 'heartbeat', 'log-route',
    'manifest-write', 'plan-review', 'pr-evidence', 'router-step',
    'run-summary', 'worker-zone')) + (
        'fleet-controller/lib/fleet-intervene.sh',)

# ── Python ──────────────────────────────────────────────────────────────────

OS_CALLS = {'replace', 'rename', 'renames', 'link', 'symlink', 'unlink',
            'remove', 'removedirs', 'rmdir', 'mkdir', 'makedirs', 'chmod',
            'chown', 'truncate', 'mkfifo', 'mknod', 'utime'}
SHUTIL_CALLS = {'copy', 'copy2', 'copyfile', 'copytree', 'move', 'rmtree'}
PATH_CALLS = {'write_text', 'write_bytes', 'touch', 'unlink', 'mkdir',
              'rmdir', 'symlink_to', 'hardlink_to', 'chmod', 'rename'}
READ_FLAGS = {'O_RDONLY', 'O_NOFOLLOW', 'O_NONBLOCK', 'O_CLOEXEC',
              'O_DIRECTORY', 'O_NOCTTY', 'O_PATH'}


def _mode(call, position):
    mode = None
    if len(call.args) > position:
        mode = call.args[position]
    for keyword in call.keywords:
        if keyword.arg == 'mode':
            mode = keyword.value
    if mode is None:
        return 'r'
    if isinstance(mode, ast.Constant) and isinstance(mode.value, str):
        return mode.value
    return '?'


def _writes(mode):
    return any(ch in mode for ch in 'wax+?')


def _flag_names(node, named):
    """The `O_…` names in a flags expression, module constants looked up;
    None when a part of it cannot be read."""
    names = set()
    for part in ast.walk(node):
        if isinstance(part, ast.Attribute):
            names.add(part.attr)
        elif isinstance(part, ast.Name) and part.id not in ('os', 'getattr'):
            if part.id not in named:
                return None
            below = named[part.id]
            if below is None:
                return None
            names |= below
        elif (isinstance(part, ast.Constant) and part.value != 0
              and isinstance(part.value, int)):
            return None    # flags written as a number
    return {n for n in names if n.startswith('O_')}


def _imported(tree):
    """({local name: module}, {local name: (module, function)}) for the
    modules whose calls are counted."""
    known = ('os', 'shutil', 'tempfile', 'io')
    modules = {name: name for name in known}
    functions = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for name in node.names:
                if name.name in known and name.asname:
                    modules[name.asname] = name.name
        elif isinstance(node, ast.ImportFrom) and node.module in known:
            for name in node.names:
                functions[name.asname or name.name] = (node.module, name.name)
    return modules, functions


def python_writes(source):
    """[(line, form)] of each plain write in a module."""
    tree = ast.parse(source)
    named = {}
    for node in ast.walk(tree):
        if (isinstance(node, ast.Assign) and len(node.targets) == 1
                and isinstance(node.targets[0], ast.Name)
                and any(isinstance(p, ast.Attribute)
                        and p.attr.startswith('O_')
                        for p in ast.walk(node.value))):
            named[node.targets[0].id] = _flag_names(node.value, named)
    modules, functions = _imported(tree)
    hits = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        func = node.func
        if isinstance(func, ast.Name):
            owner, attr = functions.get(func.id, ('', func.id))
            if not owner:
                if attr == 'open' and _writes(_mode(node, 1)):
                    hits.append((node.lineno, 'open'))
                continue
        elif isinstance(func, ast.Attribute):
            owner = (modules.get(func.value.id, '')
                     if isinstance(func.value, ast.Name) else '')
            attr = func.attr
        else:
            continue
        if owner == 'os':
            if attr == 'open':
                flags = (_flag_names(node.args[1], named)
                         if len(node.args) > 1 else None)
                if flags is None or flags - READ_FLAGS:
                    hits.append((node.lineno, 'os.open'))
            elif attr in OS_CALLS:
                hits.append((node.lineno, f'os.{attr}'))
        elif owner == 'shutil':
            if attr in SHUTIL_CALLS:
                hits.append((node.lineno, f'shutil.{attr}'))
        elif owner == 'tempfile':
            if any(k.arg == 'dir' for k in node.keywords):
                hits.append((node.lineno, f'tempfile.{attr}'))
        elif owner == 'io':
            if attr == 'open' and _writes(_mode(node, 1)):
                hits.append((node.lineno, 'io.open'))
        elif attr == 'open':
            if _writes(_mode(node, 0)) and not isinstance(
                    func.value, ast.Constant):
                hits.append((node.lineno, '.open'))
        elif attr in PATH_CALLS:
            hits.append((node.lineno, f'.{attr}'))
        elif attr == 'replace' and len(node.args) == 1:
            # One argument: a Path's; a text's `replace` takes two.
            hits.append((node.lineno, '.replace'))
    return sorted(hits)


# ── bash ────────────────────────────────────────────────────────────────────

# Words that name something in a worker's folder.
ZONE = re.compile(
    r'log_file|_log\b|log_dir|-(?:pipeline|heartbeat|activity|claude)\.log'
    r'|outbox|heartbeat|manifest|runs_file|runs\.jsonl|anchor|notes|exchange'
    r'|trajectory|spawn.?meta|env_file|-env\.sh|-ctx\.txt|ticket_tmp'
    r'|ticket_dir|\.ticket-auto|repos_root', re.I)
REDIRECT = re.compile(
    r'(?:(?:^|[^&<>=\-\\])[0-9]?>{1,2}\|?|&>{1,2}|>&(?!\s*"?[0-9-]))\s*'
    r'(?!&|\(|"?/dev/)("[^"]+"|[^\s;|&)"]+)')
COMMAND = re.compile(
    r'(?:^|[;&|({!]|\b(?:then|else|do|if)\b)\s*(?:command\s+)?'
    r'(mv|cp|ln|touch|mkdir|rm|rmdir|unlink|tee|chmod|truncate|install'
    # `sed` with `-i` anywhere among its words, quoted ones stepped over.
    r'|sed(?:\s+(?:\'[^\']*\'|"[^"]*"|[^\s;|&\'"]+))*?'
    r'\s+(?:-[a-zA-Z]*i\S*|--in-place\S*))'
    r'\s+((?:\'[^\']*\'|"[^"]*"|[^;|&])*)')
DD = re.compile(r'\bdd\s[^;|&]*?\bof=("[^"]+"|[^\s;|&]+)')
ASSIGN = re.compile(
    r'(?:^|[;&|(]|\b(?:local|export|readonly|then|do)\b)\s*'
    r'(?:-[a-z]+\s+)*([A-Za-z_]\w*)=("[^"]*"|[^\s;|&]*)')
# A variable set from a command that prints a path: `dirname`, `mktemp`, or a
# function whose name says it returns one.
PATH_COMMAND = re.compile(
    r'\b([A-Za-z_]\w*)="?\$\(\s*'
    r'((?:dirname|mktemp|readlink|realpath)\b[^)]*|\w*_(?:path|file|dir)\b)')
VARIABLE = re.compile(r'\$\{?(\w+)')
PLACEHOLDER = re.compile(r'<[A-Za-z][\w|.-]*>')


def _code_lines(source):
    for number, line in enumerate(source.splitlines(), 1):
        if line.lstrip().startswith('#'):
            continue
        yield number, PLACEHOLDER.sub('', re.sub(r'\s#\s.*$', '', line))


def bash_writes(source, every=False):
    """[(line, target)] of each line that writes to a worker's name."""
    lines = list(_code_lines(source))
    assigned = [(m.group(1), m.group(2)) for _n, line in lines
                for m in ASSIGN.finditer(line) if '$(' not in m.group(2)]
    assigned += [(m.group(1), m.group(2)) for _n, line in lines
                 for m in PATH_COMMAND.finditer(line)]
    tainted = set()

    def names_zone(text):
        return bool(ZONE.search(text)) or any(
            v in tainted for v in VARIABLE.findall(text))

    grew = True
    while grew:
        grew = False
        for name, value in assigned:
            if name not in tainted and names_zone(value):
                tainted.add(name)
                grew = True
    hits = []
    for number, line in lines:
        targets = [m.group(1) for m in REDIRECT.finditer(line)]
        targets += [m.group(2) for m in COMMAND.finditer(line)]
        targets += [m.group(1) for m in DD.finditer(line)]
        told = [t for t in targets if every or names_zone(t)]
        if told:
            hits.append((number, told[0].strip()))
    return hits


# ── The count and the baseline ──────────────────────────────────────────────

def control_scripts(control_list=CONTROL_LIST):
    return [line.strip() for line in control_list.read_text().splitlines()
            if line.startswith(('fleet-controller/', 'ticket-auto-pipeline/'))]


def sites(repo=REPO):
    """{path: [(line, what)]} for every file with a plain write."""
    found = {}
    fleetd = repo / 'fleet-controller' / 'fleetd'
    for path in sorted(fleetd.glob('*.py')):
        if path.name != WRITER:
            found[str(path.relative_to(repo))] = python_writes(
                path.read_text())
    for name in control_scripts(repo / 'scripts'
                                / 'no-eval-source-control.txt'):
        path = repo / name
        if path.is_file():
            found[name] = bash_writes(
                worker_zone_loader.without_block(path.read_text()),
                every=name in BASH_WRITERS)
    return {name: hits for name, hits in found.items() if hits}


def read_rows(text):
    """({path: count}, {path under an allow-growth line}, [bad lines])."""
    rows, allowed, bad = {}, set(), []
    above = ''
    for line in text.splitlines():
        if line.startswith('#'):
            above = line
            continue
        if not line.strip():
            above = ''
            continue
        fields = line.split('\t')
        if (len(fields) != 3 or not fields[1].isdigit()
                or int(fields[1]) < 1 or not fields[2].strip()
                or fields[0] in rows):
            bad.append(line)
        else:
            rows[fields[0]] = int(fields[1])
            if re.match(r'#\s*allow-growth:\s*\S', above):
                allowed.add(fields[0])
        above = ''
    return rows, allowed, bad


def check(counts, text, base_text=None, base_is_head=False):
    """The findings, as a list of texts.

    With `base_is_head` (the base ref is the commit checked out: a push run
    on main) a used-up allow-growth line is not a finding, as in the bash
    gate (`lib/tests/test-control-git-static.sh`): the change that used it
    has landed, and the next change removes the line."""
    rows, allowed, bad = read_rows(text)
    out = [f'bad row (path, count above 0, reason): {line!r}' for line in bad]
    for name in sorted(set(counts) | set(rows)):
        now, held = counts.get(name, 0), rows.get(name, 0)
        if now > held:
            out.append(
                f'{name}: {now} plain writes, the baseline holds {held}. '
                f'Write into a worker\'s folder through '
                f'{"lib/worker-zone.sh" if name.endswith(".sh") else "fleetd/worker_file.py"}'
                f'; for a write into control\'s own '
                f'directory raise the row under an "# allow-growth: '
                f'<reason>" line')
        elif now < held:
            out.append(f'{name}: {now} plain writes, the baseline says '
                       f'{held}: lower the row (remove it at zero)')
    if base_text is not None:
        base = read_rows(base_text)[0]
        for name, held in sorted(rows.items()):
            was = base.get(name, 0)
            if held > was and name not in allowed:
                out.append(f'{name}: the row went from {was} to {held} '
                           f'against the base ref and needs an '
                           f'"# allow-growth: <reason>" line above it')
            elif held == was and name in allowed and not base_is_head:
                out.append(f'{name}: its allow-growth line was used by the '
                           f'change that raised the row; remove the line')
    return out


def base_ref():
    return os.environ.get('WORKER_ZONE_WRITES_BASE') or 'origin/main'


def _commit(repo, ref):
    try:
        got = subprocess.run(
            ['git', '-C', str(repo), 'rev-parse', '--verify', '-q',
             f'{ref}^{{commit}}'],
            capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return got.stdout.strip() if got.returncode == 0 else None


def base_is_head(repo=REPO, ref=None):
    """True when the base ref is the commit checked out in `repo`."""
    head = _commit(repo, 'HEAD')
    return head is not None and head == _commit(repo, ref or base_ref())


def base_copy():
    """The baseline at the base ref, or None."""
    ref = base_ref()
    try:
        got = subprocess.run(
            ['git', '-C', str(REPO), 'show', f'{ref}:{REL}'],
            capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return got.stdout if got.returncode == 0 else None


class Repository(unittest.TestCase):

    def test_the_counts_are_the_baseline(self):
        base = base_copy()
        if base is None:
            print('\nnote: no copy of the plain-write baseline at the base '
                  'ref; growth against it was not checked', file=sys.stderr)
        found = sites()
        counts = {name: len(hits) for name, hits in found.items()}
        findings = check(counts, BASELINE.read_text(), base,
                         base_is_head=base_is_head())
        if findings:
            self.fail('\n'.join(findings) + '\nEvery site: python3 ' +
                      str(Path(__file__).relative_to(REPO)) + ' --lines')

    def test_the_scan_sees_both_kinds(self):
        found = sites()
        self.assertGreater(
            len(found['fleet-controller/fleetd/supervisor.py']), 10)
        self.assertIn('ticket-auto-pipeline/lib/log-dir.sh', found)
        self.assertNotIn(f'fleet-controller/fleetd/{WRITER}', found)


class PythonScan(unittest.TestCase):

    def test_each_plain_form_is_counted(self):
        for line in ("open(p, 'a')", "open(p, mode='w')", "open(p, m)",
                     "open(p, 'r+')", "Path(p).open('w')",
                     "os.open(p, os.O_WRONLY | os.O_CREAT, 0o644)",
                     "os.open(p, flags)", "os.replace(a, b)",
                     "os.unlink(p)", "os.makedirs(p, exist_ok=True)",
                     "shutil.move(a, b)", "p.write_text(t)",
                     "p.unlink()", "p.replace(q)", "p.touch()",
                     "tempfile.mkstemp(dir=d)"):
            with self.subTest(line=line):
                self.assertEqual(len(python_writes(line + '\n')), 1)

    def test_a_mode_given_by_name_is_counted(self):
        self.assertEqual(python_writes("Path(p).open(mode='w')\n"),
                         [(1, '.open')])
        self.assertEqual(python_writes("Path(p).open(mode='r')\n"), [])

    def test_flags_written_as_a_number_are_counted(self):
        for line in ('os.open(p, 65)', 'os.open(p, os.O_RDONLY | 1)',
                     'FLAGS = 65\nos.open(p, FLAGS)'):
            with self.subTest(line=line):
                self.assertEqual(len(python_writes(line + '\n')), 1)
        self.assertEqual(python_writes(
            "os.open(p, os.O_RDONLY | getattr(os, 'O_CLOEXEC', 0))\n"), [])

    def test_an_imported_function_is_counted(self):
        for source, form in (
                ('from os import replace\nreplace(a, b)\n', 'os.replace'),
                ('from os import replace as r\nr(a, b)\n', 'os.replace'),
                ('from os import open as o\no(p, 65)\n', 'os.open'),
                ('from shutil import move\nmove(a, b)\n', 'shutil.move'),
                ('import os as o\no.unlink(p)\n', 'os.unlink')):
            with self.subTest(source=source):
                self.assertEqual(python_writes(source), [(2, form)])
        self.assertEqual(python_writes('from os import stat\nstat(p)\n'),
                         [])

    def test_reads_and_texts_are_not_counted(self):
        for line in ("open(p)", "open(p, 'rb')", "Path(p).open()",
                     "os.open(p, os.O_RDONLY | os.O_NOFOLLOW)",
                     "text.replace('a', 'b')", "os.stat(p)",
                     "tempfile.TemporaryDirectory()",
                     "worker_file.write_atomic_path(p, t)"):
            with self.subTest(line=line):
                self.assertEqual(python_writes(line + '\n'), [])

    def test_named_flags_are_looked_up(self):
        source = ('READ = os.O_RDONLY | os.O_CLOEXEC\n'
                  'ADD = READ | os.O_APPEND\n'
                  'os.open(p, READ)\nos.open(p, ADD)\n')
        self.assertEqual(python_writes(source), [(4, 'os.open')])


class BashScan(unittest.TestCase):

    def test_each_form_is_counted(self):
        for line in ('echo x >>"$LOG_FILE"', 'echo x > "$log_file"',
                     'printf y | tee -a "$outbox_file"',
                     'mv "$tmp" "$notes"', 'touch "$LOG_FILE"',
                     'if ! cp a "$manifest"; then', 'exec 9>>"$d/runs.jsonl"',
                     'mkdir -p "$REPOS_ROOT/.ticket-auto"',
                     'sed -i s/a/b/ "$ticket_dir/x"'):
            with self.subTest(line=line):
                self.assertEqual(len(bash_writes(line + '\n')), 1)

    def test_a_redirect_of_both_streams_is_counted(self):
        for line in ('cmd &>>"$LOG_FILE"', 'cmd &> "$LOG_FILE"',
                     'cmd >&"$LOG_FILE"'):
            with self.subTest(line=line):
                self.assertEqual(len(bash_writes(line + '\n')), 1)
        self.assertEqual(bash_writes('cat "$LOG_FILE" >&2\n'), [])

    def test_dd_is_counted_by_its_output(self):
        self.assertEqual(
            len(bash_writes('dd if=/dev/null of="$LOG_FILE" bs=1\n')), 1)
        self.assertEqual(bash_writes('dd if="$LOG_FILE" of=/tmp/x\n'), [])

    def test_unlink_is_counted(self):
        self.assertEqual(len(bash_writes('unlink "$LOG_FILE"\n')), 1)

    def test_sed_in_place_is_counted_wherever_the_option_is(self):
        for line in ('sed -E -i s/a/b/ "$notes"', 'sed -Ei s/a/b/ "$notes"',
                     "sed -e 's|a|b|' -i.bak \"$notes\"",
                     "sed -i 's|a|b|' \"$notes\"",
                     'sed --in-place=.b s/a/b/ "$notes"'):
            with self.subTest(line=line):
                self.assertEqual(len(bash_writes(line + '\n')), 1)
        for line in ("sed -E 's/a -i b/c/' \"$notes\"",
                     'sed -n 1p "$notes" | grep -i x'):
            with self.subTest(line=line):
                self.assertEqual(bash_writes(line + '\n'), [])

    def test_a_variable_set_from_a_worker_name_is_followed(self):
        source = ('path="$REPOS_ROOT/.ticket-auto/x"\n'
                  'tmp="$path.tmp"\necho x >"$tmp"\nmv "$tmp" "$path"\n')
        self.assertEqual([n for n, _t in bash_writes(source)], [3, 4])

    def test_every_write_line_of_a_writer_is_counted(self):
        source = ('f() { local f="$1"; echo x >>"$f"; }\n'
                  'printf x >"$out"\ntouch "$_out"\ntouch "$stop_file"\n')
        self.assertEqual(bash_writes(source), [])
        self.assertEqual([n for n, _t in bash_writes(source, every=True)],
                         [1, 2, 3, 4])
        for name in ('ticket-auto-pipeline/lib/pr-evidence.sh',
                     'ticket-auto-pipeline/lib/plan-review.sh',
                     'ticket-auto-pipeline/lib/router-step.sh',
                     'fleet-controller/lib/fleet-intervene.sh'):
            self.assertIn(name, BASH_WRITERS)
            self.assertIn(name, control_scripts())

    def test_the_finding_names_the_way_to_write(self):
        self.assertIn('lib/worker-zone.sh', check({'a.sh': 1}, '')[0])
        self.assertIn('worker_file.py', check({'a.py': 1}, '')[0])

    def test_a_path_command_is_followed(self):
        source = ('p=$(get_ticket_manifest_path "$tid")\n'
                  't="$(mktemp "$p.XXXX")"\nmv "$t" "$p"\n'
                  'text=$(cat "$LOG_FILE")\necho "$text" >"$text"\n')
        self.assertEqual([n for n, _t in bash_writes(source)], [3])

    def test_other_lines_are_not_counted(self):
        for line in ('# echo x >>"$LOG_FILE"', 'echo x >&2',
                     'grep -q x "$LOG_FILE" 2>/dev/null',
                     'echo "Usage: x <LOG_FILE>" >&2',
                     'x=$(cat <"$LOG_FILE")', '[ "$a" -gt 1 ]',
                     'echo x >"$queue"'):
            with self.subTest(line=line):
                self.assertEqual(bash_writes(line + '\n'), [])


class Rules(unittest.TestCase):

    def test_equal_passes(self):
        self.assertEqual(check({'a': 2}, 'a\t2\twhy\n', 'a\t2\twhy\n'), [])

    def test_higher_lower_new_and_gone_fail(self):
        for counts, text in (({'a': 3}, 'a\t2\twhy\n'),
                             ({'a': 1}, 'a\t2\twhy\n'),
                             ({'a': 2, 'b': 1}, 'a\t2\twhy\n'),
                             ({}, 'a\t2\twhy\n')):
            with self.subTest(counts=counts):
                self.assertEqual(len(check(counts, text)), 1)

    def test_a_raise_against_the_base_ref_needs_the_line(self):
        raised = 'a\t3\twhy\n'
        base = 'a\t2\twhy\n'
        self.assertEqual(len(check({'a': 3}, raised, base)), 1)
        self.assertEqual(len(check(
            {'a': 3}, '# allow-growth:\n' + raised, base)), 1)
        self.assertEqual(check(
            {'a': 3}, '# allow-growth: a new control file\n' + raised,
            base), [])
        # A new row is a raise from zero.
        self.assertEqual(len(check({'a': 3}, raised, '')), 1)

    def test_a_used_growth_line_fails(self):
        text = '# allow-growth: done\na\t3\twhy\n'
        self.assertEqual(len(check({'a': 3}, text, 'a\t3\twhy\n')), 1)

    def test_a_used_growth_line_passes_when_the_base_ref_is_head(self):
        # A push run on main: the raise has landed and the line is the next
        # change's to remove (#988). A raise without the line still fails.
        text = '# allow-growth: done\na\t3\twhy\n'
        self.assertEqual(
            check({'a': 3}, text, 'a\t3\twhy\n', base_is_head=True), [])
        self.assertEqual(len(check(
            {'a': 4}, 'a\t4\twhy\n', 'a\t3\twhy\n', base_is_head=True)), 1)

    def test_base_is_head_reads_the_repository(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            def git(*args):
                subprocess.run(
                    ['git', '-C', tmp, '-c', 'user.name=t',
                     '-c', 'user.email=t@example.invalid',
                     '-c', 'commit.gpgsign=false',
                     '-c', 'core.hooksPath=/dev/null', *args],
                    check=True, capture_output=True)
            git('init', '-q')
            git('commit', '-q', '--allow-empty', '-m', 'one')
            git('branch', 'base')
            self.assertTrue(base_is_head(tmp, 'base'))
            git('commit', '-q', '--allow-empty', '-m', 'two')
            self.assertFalse(base_is_head(tmp, 'base'))
            self.assertFalse(base_is_head(tmp, 'no-such-ref'))

    def test_a_bad_row_fails(self):
        for row in ('a\t2\n', 'a\tx\twhy\n', 'a\t0\twhy\n', 'a\t2\t \n'):
            with self.subTest(row=row):
                self.assertTrue(check({'a': 2}, row))


if __name__ == '__main__':
    if '--counts' in sys.argv or '--lines' in sys.argv:
        for name_, hits_ in sorted(sites().items()):
            if '--counts' in sys.argv:
                print(f'{name_}\t{len(hits_)}')
                continue
            for line_, what_ in hits_:
                print(f'{name_}:{line_}  {what_}')
    else:
        unittest.main()
