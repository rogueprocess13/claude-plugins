"""Every use of the state directory in code maps to a catalogue row.

`fleetd/state_files.tsv` is the catalogue of the files fleetd and the
pipeline keep (control-state-split). This test holds two things:

1. The catalogue is well formed.
2. Completeness. A static scan of the code of `fleet-controller/` and
   `ticket-auto-pipeline/` finds every place that builds a file name from
   the state directory:
     - bash: `${FLEET_STATE_DIR}/…`, `$(_fleet_state_dir …)/…`,
       `$(_worker_state_dir)/…`, the control and exchange helpers
       (`$(_fleet_control_dir …)/…`, `$(_fleet_exchange_dir …)/…`,
       `$(_fleet_notify_state_dir …)/…`), and `$var/…` for a variable
       whose name holds `state_dir` or `STATE_DIR`;
     - Python: `<expr with state_dir> / 'name'`, `os.path.join(<state_dir>,
       'name')` and `f'{state_dir}/name'`.
   Each name found (variables become `*`) must match a catalogue pattern,
   or have a row in `fixtures/state-files/uses.tsv` that names its kind (or
   `-` with the reason it is no state file). A use with neither fails and is
   named; so does a `uses.tsv` row that matches nothing any more.

Limits, on purpose: a directory held in a variable with another name (a
script that calls its state directory `workspace`), and a name built at run
time, are not seen. This keeps the catalogue honest for the common forms;
the run-time layout test is the stronger check. It is not a security control.
"""
import ast
import fnmatch
import re
import sys
import unittest
from pathlib import Path

FLEETD = Path(__file__).resolve().parent.parent
REPO = FLEETD.parent.parent
CATALOGUE = FLEETD / 'state_files.tsv'
USES = (Path(__file__).resolve().parent / 'fixtures' / 'state-files'
        / 'uses.tsv')

ROOTS = ('fleet-controller', 'ticket-auto-pipeline')
# The resolver is where the names are built on purpose; its own test holds
# its names to the catalogue (test_control_state.py).
SKIP_FILES = {'fleet-controller/fleetd/control_state.py'}
SKIP_PARTS = {'tests', 'docs', 'evals', 'fixtures', 'node_modules',
              '__pycache__'}

ZONES = {'control', 'control-readable', 'exchange', 'worker', 'outside'}
PLACES = {'state', 'log', 'scratch', 'repos', 'workspace', 'home'}
WRITERS = {'fleetd', 'fleet-script', 'worker', 'pipeline-script', 'person'}
READ_RE = re.compile(r'^(-|one-shot:\d+|tail:\d+)$')

_SH_ANCHOR = (
    r'(?:\$\{FLEET_STATE_DIR(?::-[^}]*)?\}|\$FLEET_STATE_DIR\b'
    r'|\$\((?:_fleet_state_dir|_worker_state_dir|_fleet_control_dir|'
    r'_fleet_control_dir_or|_fleet_exchange_dir|_fleet_notify_state_dir)'
    r'(?:\s(?:"[^"]*"|[^)"])*)?\)'
    r'|\$\{\w*(?:state_dir|STATE_DIR)\w*\}'
    r'|\$\w*(?:state_dir|STATE_DIR)\w*)')
_SH_USE = re.compile(_SH_ANCHOR + r'/([^"\'\s)|;&<>`]+)')
_SH_VAR = re.compile(r'\$\{[^}]*\}|\$\w+|\$\([^)]*\)')


def _collapse(text):
    return re.sub(r'\*+', '*', text)


def load_catalogue(path=CATALOGUE):
    rows = []
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith('#'):
            continue
        rows.append((number, line.split('\t')))
    return rows


def sh_uses(text):
    """(line number, name) for every state-directory file name in bash."""
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith('#'):
            continue
        for match in _SH_USE.finditer(line):
            found.append((number, _collapse(_SH_VAR.sub('*', match.group(1)))))
    return found


def _segment(node):
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return node.value
    if isinstance(node, ast.JoinedStr):
        return _collapse(''.join(
            v.value if isinstance(v, ast.Constant) else '*'
            for v in node.values))
    return '*'


def _flatten_div(node):
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
        return _flatten_div(node.left) + [node.right]
    return [node]


def _names_state_dir(source, node):
    return 'state_dir' in (ast.get_source_segment(source, node) or '').lower()


def py_uses(source):
    """(line number, name) for every state-directory file name in Python."""
    tree = ast.parse(source)
    found = []
    inner = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            if id(node) in inner:
                continue
            for sub in ast.walk(node):
                if isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.Div):
                    inner.add(id(sub))
            parts = _flatten_div(node)
            if len(parts) > 1 and _names_state_dir(source, parts[0]):
                found.append((node.lineno,
                              '/'.join(_segment(p) for p in parts[1:])))
        elif isinstance(node, ast.Call):
            func = ast.get_source_segment(source, node.func) or ''
            if (func.endswith('path.join') and len(node.args) > 1
                    and _names_state_dir(source, node.args[0])):
                found.append((node.lineno,
                              '/'.join(_segment(a) for a in node.args[1:])))
        elif isinstance(node, ast.JoinedStr):
            values = node.values
            for index, value in enumerate(values):
                if not (isinstance(value, ast.FormattedValue)
                        and _names_state_dir(source, value.value)):
                    continue
                rest = ''.join(
                    v.value if isinstance(v, ast.Constant) else '*'
                    for v in values[index + 1:])
                if rest.startswith('/'):
                    found.append((node.lineno, _collapse(rest[1:])))
    return found


def scan_tree(repo=REPO, roots=ROOTS):
    """{(file, name): first line number} over the code of both plugins."""
    uses = {}
    for root in roots:
        base = Path(repo) / root
        if not base.is_dir():
            continue
        for path in sorted(base.rglob('*')):
            if path.suffix not in ('.sh', '.py') or not path.is_file():
                continue
            rel = path.relative_to(repo)
            if SKIP_PARTS & set(rel.parts) or str(rel) in SKIP_FILES:
                continue
            text = path.read_text(errors='replace')
            if path.suffix == '.sh':
                found = sh_uses(text)
            else:
                try:
                    found = py_uses(text)
                except SyntaxError:
                    continue
            for number, name in found:
                uses.setdefault((str(rel), name), number)
    return uses


def matches_catalogue(name, patterns):
    """Whether a found name (variables are `*`) is one of the patterns."""
    concrete = name.replace('*', 'X')
    return any(fnmatch.fnmatchcase(concrete, pattern) for pattern in patterns)


def load_uses(path=USES):
    rows = {}
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        fields = line.split('\t')
        rows[(fields[0], fields[1])] = fields[2:]
    return rows


def unmapped(uses, patterns, exceptions):
    """Uses with no catalogue pattern and no exception row, sorted."""
    return sorted(
        (file, name, line) for (file, name), line in uses.items()
        if not matches_catalogue(name, patterns)
        and (file, name) not in exceptions)


class CatalogueShape(unittest.TestCase):

    def setUp(self):
        self.rows = load_catalogue()

    def test_every_row_has_seven_fields_and_none_is_empty(self):
        self.assertGreater(len(self.rows), 40)
        for number, fields in self.rows:
            with self.subTest(line=number):
                self.assertEqual(len(fields), 7, fields)
                self.assertTrue(all(f.strip() for f in fields), fields)

    def test_zone_place_writer_and_read_are_known_words(self):
        for number, fields in self.rows:
            with self.subTest(line=number):
                self.assertIn(fields[2], ZONES)
                self.assertIn(fields[3], PLACES)
                self.assertTrue(set(fields[4].split(',')) <= WRITERS,
                                fields[4])
                self.assertRegex(fields[5], READ_RE)

    def test_no_pattern_is_listed_twice_and_none_is_a_bare_wildcard(self):
        seen = set()
        for number, fields in self.rows:
            with self.subTest(line=number):
                self.assertNotIn(fields[1], seen)
                seen.add(fields[1])
                # A pattern must hold something a name can be told by.
                self.assertTrue(
                    any(len(piece) >= 4 for piece in fields[1].split('*')),
                    fields[1])

    def test_a_kind_has_one_zone(self):
        zones = {}
        for _number, fields in self.rows:
            zones.setdefault(fields[0], set()).add(fields[2])
        self.assertEqual(
            {k: z for k, z in zones.items() if len(z) > 1}, {})

    def test_worker_content_control_reads_has_a_read_rule(self):
        # The kinds the hardened reader will be used for name their limit.
        by_kind = {}
        for _number, fields in self.rows:
            by_kind.setdefault(fields[0], []).append(fields[5])
        for kind in ('hook-record', 'output-capture', 'pipeline-log',
                     'heartbeat', 'activity', 'ticket-manifest'):
            with self.subTest(kind=kind):
                self.assertTrue(by_kind.get(kind), kind)
                self.assertTrue(all(r != '-' for r in by_kind[kind]), kind)

    def test_a_log_read_from_its_first_line_names_that_limit(self):
        # fleetd's decision readers take these logs whole, up to the read
        # limit, and hold the ticket for a larger one (`worker_file`,
        # "Logs read from the first line"). Not a tail window.
        sys.path.insert(0, str(FLEETD.parent))
        from fleetd import worker_file
        reads = {fields[1]: fields[5] for _number, fields in self.rows}
        for pattern in ('*-pipeline.log', '*-outbox.jsonl',
                        '*-heartbeat.log', '*-activity.log'):
            with self.subTest(pattern=pattern):
                self.assertEqual(reads[pattern],
                                 f'one-shot:{worker_file.LOG_READ_LIMIT}')


class Completeness(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.catalogue = load_catalogue()
        cls.patterns = [fields[1] for _n, fields in cls.catalogue]
        cls.kinds = {fields[0] for _n, fields in cls.catalogue}
        cls.exceptions = load_uses()
        cls.uses = scan_tree()

    def test_the_scan_finds_the_known_uses(self):
        # A scan that finds nothing would pass everything.
        names = {name for (_file, name) in self.uses}
        for expected in ('*-fence', '*-run.json', '*-gen*-hook.json',
                         'ticket-auto-*-*-stop', 'ticket-auto-*-bgpids.txt',
                         'fleet-*-spawn-queue.jsonl'):
            with self.subTest(name=expected):
                self.assertIn(expected, names)
        self.assertGreater(len(self.uses), 40)

    def test_every_use_maps_to_a_row(self):
        missing = unmapped(self.uses, self.patterns, self.exceptions)
        self.assertEqual(
            missing, [],
            'state-directory file names with no row in fleetd/state_files.tsv'
            ' and no row in fixtures/state-files/uses.tsv (file, name, line).'
            ' Add the file to the catalogue, with its zone and writer.')

    def test_every_exception_names_a_kind_or_a_reason(self):
        for (file, name), rest in self.exceptions.items():
            with self.subTest(file=file, name=name):
                self.assertEqual(len(rest), 2, rest)
                kind, note = rest
                self.assertTrue(note.strip() and note != '-', note)
                if kind != '-':
                    for one in kind.split(','):
                        self.assertIn(one, self.kinds)

    def test_no_exception_row_is_stale(self):
        stale = sorted(key for key in self.exceptions if key not in self.uses)
        self.assertEqual(
            stale, [],
            'rows in fixtures/state-files/uses.tsv that match no code any'
            ' more: delete them.')

    def test_no_exception_row_hides_a_catalogue_match(self):
        # An exception is only for a name the patterns cannot tell.
        hidden = sorted(
            (file, name) for (file, name) in self.exceptions
            if matches_catalogue(name, self.patterns))
        self.assertEqual(hidden, [])


class SelfCheck(unittest.TestCase):
    """The scan sees a planted use, in each form, and names it."""

    PATTERNS = ['*-fence', '*-run.json']

    def _missing(self, uses):
        return unmapped({('planted', n): ln for ln, n in uses},
                        self.PATTERNS, {})

    def test_bash_forms(self):
        text = '\n'.join([
            'a="${FLEET_STATE_DIR}/${tid}-fence"',
            'b="$(_fleet_state_dir "$ws")/${tid}-new-thing.json"',
            'c="$state_dir/${tid}-run.json"',
            'd="${_my_state_dir}/other-${x}.txt"',
            '# e="$state_dir/in-a-comment.json"',
            'f="$(_worker_state_dir)/ledger-${tid}.txt"',
            'g="${FLEET_STATE_DIR:-./logs}/${tid}-defaulted.json"',
            'h="$(_fleet_notify_state_dir "$state_dir")/${tid}-mark.json"',
            'i="$(_fleet_exchange_dir "$tid" "$ws")/${kind}-flag"',
        ])
        self.assertEqual(
            self._missing(sh_uses(text)),
            [('planted', '*-defaulted.json', 7),
             ('planted', '*-flag', 9),
             ('planted', '*-mark.json', 8),
             ('planted', '*-new-thing.json', 2),
             ('planted', 'ledger-*.txt', 6),
             ('planted', 'other-*.txt', 4)])

    def test_python_forms(self):
        source = '\n'.join([
            "a = Path(state_dir) / f'{tid}-fence'",
            "b = self._state_dir / 'kill-requests' / f'{tid}.json'",
            "c = os.path.join(state_dir, 'new-file.json')",
            "d = f'{state_dir}/{tid}-thing.log'",
            "e = Path(other) / 'not-state.json'",
            "f = state_dir / NAME",
        ])
        self.assertEqual(
            self._missing(py_uses(source)),
            [('planted', '*', 6),
             ('planted', '*-thing.log', 4),
             ('planted', 'kill-requests/*.json', 2),
             ('planted', 'new-file.json', 3)])

    def test_a_known_name_passes_and_an_exception_row_passes(self):
        uses = {('x.sh', '*-fence'): 1, ('x.sh', '*'): 2}
        self.assertEqual(
            unmapped(uses, self.PATTERNS, {('x.sh', '*'): ['-', 'why']}), [])

    def test_a_pattern_does_not_swallow_a_longer_name(self):
        self.assertTrue(matches_catalogue('*-run.json', self.PATTERNS))
        self.assertFalse(matches_catalogue('*-run.json.bak', self.PATTERNS))
        self.assertFalse(matches_catalogue('*', self.PATTERNS))


if __name__ == '__main__':
    sys.exit(unittest.main())
