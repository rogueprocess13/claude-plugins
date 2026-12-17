"""The deployment file and the self-check (two-user-split, slices P1 and P2).

A deployment in which control (fleetd) and the workers are two Linux users
says so in one root-owned file, `/etc/fleet-controller/deployment.json`.
This module reads that file, decides whether it can be trusted, and runs the
self-check items fleetd can measure itself.

**With no file nothing changes.** `load` answers `absent`, the supervisor
runs no item, writes no state file and adds nothing to `GET /health`.

The file (version 1). Keys are strict: an unknown key, a missing required
key or a value of the wrong type makes the file bad.

    version        1
    two_user       true in every split image
    managed        true only when the image was built as managed; Phase 10
                   reads it. A file with `managed` true and `two_user`
                   false is bad.
    worker_uid     the worker's user id        (required when two_user)
    control_uid    control's user id           (required when two_user)
    worker_gids    the worker's group ids
    workspace_gid  the group control and the worker share
    spawner_socket absolute path of the spawner's socket
    probe          absolute path of the probe
    control_path   the control stage's PATH entries, absolute, no ':'
    control_paths  control files and folders the probe tries to change
    secret_paths   secret files the probe tries to read
    control_ports  TCP ports only control may bind
    sockets        Unix socket paths the probe tries to reach
    dashboard_auth "required" when the image's dashboard requires
                   authentication; item 8 fails without it
    capture_dir    absolute path of the folder the spawner writes worker
                   output to; the `spawner` item fails without it

The other keys are read by the item that needs them, which fails when its
key is missing.

Trust. The file is used only when it is a regular file, not a link, owned
by root and not group- or other-writable, and every folder above it up to
`/` is the same (a real folder, root-owned, not group- or other-writable).
A file that exists and fails any of this, or does not parse, is **bad**: it
counts as two-user and the self-check fails on the item `deployment-file`.
Only "no such file" (at the file or any folder above it) is `absent`.

The path and the owner are arguments, so a test passes a scratch file and
its own uid and a stray file on a developer's host cannot change a test.
Nothing here reads the environment for either.

Items (plan 3.3 numbers in brackets):

    deployment-file  the file is trusted and valid
    worker-user      [1] the worker runs under another user id than control,
                     and fleetd runs as control
    phase-dispatch   [6] phase dispatch is on (whole-ticket spawn is then
                     refused by `spawn_whole_ticket`)
    worker-env       [7] the worker environment is built in `allowlist` mode
    dashboard-auth   [8] the file says `dashboard_auth: "required"`,
                     fleetd's control token is in place and
                     `DASHBOARD_AUTH_DISABLED` is not set to a true value in
                     fleetd's environment (fail closed: the dashboard is
                     another process, so the image build declares it)
    control-dir      `FLEET_CONTROL_STATE_DIR` is set (the control and
                     exchange directories)
    script-root      `FLEET_SCRIPT_ROOT` is set, usable and complete
    helper-env       every helper fleetd starts gets a narrowed environment
                     (`helper.narrow_problem`; slice P5)
    spawner          the spawner backend is in use, the spawner answers, and
                     it reads the deployment file as fleetd does (`mode`)
    probe            [2 to 5, 7, 9 to 13] the probe, run by the spawner as
                     the worker, passed every one of its items
    control-git      control starts no git that writes, uses the network or
                     reads a working tree: the pipeline's `control-git.sh`
                     knows the two-user form, and the spawner runs its
                     `worker-job.sh` as the worker (slice P6)
    fleetd-socket    fleetd's HTTP API listens on a Unix socket in the
                     control directory, owned by fleetd's user, with no
                     group or other permission, and on no TCP port
                     (`listen.socket_problem`; slice P8)
    worker-dirs      the exchange root and the scratch directory have the
                     owner, group and mode of a two-user deployment, and
                     the file gives `workspace_gid`
                     (`worker_dirs.problem`; slice P4)

Three more items, only with a trusted file that says `managed`
(control-enforcement, slice E1):

    control-facts    `FLEET_CONTROL_FACTS` is on and the recorder runs
    ledger           the decision ledger has no fault and holds no decision
                     below the level `enforced`. "Not read yet" is no
                     failure of this item (a start would send a notice)
    enforcement      fails with `ENFORCEMENT_INCOMPLETE_<PART>` when the
                     rule, the guard, the judge, the decision routes or the
                     spawner is not in place in the running process
                     (`enforce_check.missing`)

This is structure, not a security boundary, until the split is on and the
self-check passes on the built image.

Stdlib only. Nothing here raises into the caller.
"""

import json
import os
import re
import stat
from collections import namedtuple
from datetime import datetime, timezone

DEPLOYMENT_FILE = '/etc/fleet-controller/deployment.json'
VERSION = 1
MAX_BYTES = 65536

SELF_CHECK_SETTING = 'FLEET_SELF_CHECK_SECONDS'
DEFAULT_SELF_CHECK_SECONDS = 300
MIN_SELF_CHECK_SECONDS = 10

DASHBOARD_AUTH_SETTING = 'DASHBOARD_AUTH_DISABLED'

ABSENT = 'absent'
TRUSTED = 'trusted'
BAD = 'bad'

# Key -> kind. `int` never accepts a bool; `bool` accepts only a bool.
_PATH_ENTRIES = 'path-entries'
_INT, _BOOL, _PATH, _INTS, _PATHS, _PORTS = (
    'int', 'bool', 'path', 'ints', 'paths', 'ports')
KEYS = {
    'version': _INT,
    'two_user': _BOOL,
    'managed': _BOOL,
    'worker_uid': _INT,
    'control_uid': _INT,
    'worker_gids': _INTS,
    'workspace_gid': _INT,
    'spawner_socket': _PATH,
    'probe': _PATH,
    'control_path': _PATH_ENTRIES,
    'control_paths': _PATHS,
    'secret_paths': _PATHS,
    'control_ports': _PORTS,
    'sockets': _PATHS,
    'dashboard_auth': 'dashboard_auth',
    'capture_dir': _PATH,
}
# The one value `dashboard_auth` may hold. The image build writes it when
# the dashboard it ships requires authentication (plan item 8).
DASHBOARD_AUTH_REQUIRED = 'required'
REQUIRED = ('version', 'two_user', 'managed')
REQUIRED_TWO_USER = ('worker_uid', 'control_uid')
_MAX_LIST = 256
_MAX_PATH = 4096

# Item ids in the order they are checked and shown.
ITEMS = ('deployment-file', 'worker-user', 'phase-dispatch', 'worker-env',
         'dashboard-auth', 'control-dir', 'script-root', 'helper-env',
         'spawner', 'probe', 'worker-dirs', 'control-git', 'fleetd-socket')
# The items after them in a managed deployment.
MANAGED_ITEMS = ('control-facts', 'ledger', 'enforcement')
# Managed only: one item gets at most one notice in this time, also when it
# passed in between.
NOTICE_MIN_SECS = 3600
# The plan's numbers (section 3.3) where an item has one.
PLAN_NUMBER = {'worker-user': '1', 'phase-dispatch': '6', 'worker-env': '7',
               'dashboard-auth': '8', 'probe': '2-5, 7, 9-13'}

_CODE = re.compile(r'^[A-Z][A-Z0-9_]{0,63}$')
_TRUE_WORDS = ('1', 'true', 'yes', 'on')


class Deployment(namedtuple('Deployment', 'state two_user managed data code')):
    """What the file says.

    state:    `absent`, `trusted` or `bad`.
    two_user: True for a trusted file that says so, and for every bad file.
    managed:  True only for a trusted file that says so.
    data:     the parsed keys of a trusted file, else {}.
    code:     why a file is bad (a fixed word, never a value), else ''.
    """
    __slots__ = ()

    @property
    def present(self):
        return self.state != ABSENT


NO_FILE = Deployment(ABSENT, False, False, {}, '')


def _bad(code):
    return Deployment(BAD, True, False, {}, code)


def _mode_problem(st, owner_uid, what):
    if st.st_uid != owner_uid:
        return f'{what}_NOT_ROOT_OWNED'
    if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        return f'{what}_WRITABLE'
    return ''


def _parents(path, top=None):
    """The folders above `path`, from its own folder up to `/`, or up to
    and including `top` when `top` is one of them."""
    out = []
    here = os.path.dirname(path)
    while True:
        out.append(here)
        up = os.path.dirname(here)
        if here == top or up == here:
            return out
        here = up


def _check_value(kind, value):
    if kind == _INT:
        return isinstance(value, int) and not isinstance(value, bool) \
            and 0 <= value <= 2 ** 31
    if kind == _BOOL:
        return isinstance(value, bool)
    if kind == 'dashboard_auth':
        return value == DASHBOARD_AUTH_REQUIRED
    if kind == _PATH:
        return (isinstance(value, str) and value.startswith('/')
                and 0 < len(value) <= _MAX_PATH and '\x00' not in value)
    if kind == _PATH_ENTRIES:
        # The entries are joined with ':' into one PATH: an entry that
        # holds one is two, and the second need not be absolute.
        return _check_value(_PATHS, value) and \
            not any(':' in v for v in value)
    if kind in (_INTS, _PATHS, _PORTS):
        if not isinstance(value, list) or len(value) > _MAX_LIST:
            return False
        inner = {_INTS: _INT, _PATHS: _PATH, _PORTS: _INT}[kind]
        if not all(_check_value(inner, v) for v in value):
            return False
        if kind == _PORTS:
            return all(1 <= v <= 65535 for v in value)
        return True
    return False


def parse(text):
    """The parsed file as `(data, code)`: `code` is '' for a valid file."""
    try:
        data = json.loads(text)
    except (ValueError, TypeError):
        return {}, 'NOT_JSON'
    if not isinstance(data, dict):
        return {}, 'NOT_AN_OBJECT'
    for key in data:
        if key not in KEYS:
            return {}, 'UNKNOWN_KEY'
    for key in REQUIRED:
        if key not in data:
            return {}, 'MISSING_KEY'
    for key, value in data.items():
        if not _check_value(KEYS[key], value):
            return {}, 'BAD_VALUE'
    if data['version'] != VERSION:
        return {}, 'BAD_VERSION'
    if data['managed'] and not data['two_user']:
        return {}, 'MANAGED_NOT_TWO_USER'
    if data['two_user']:
        for key in REQUIRED_TWO_USER:
            if key not in data:
                return {}, 'MISSING_KEY'
    return data, ''


def load(path=DEPLOYMENT_FILE, owner_uid=0, top=None):
    """Read and judge the deployment file at `path`. Never raises.

    `owner_uid` is the owner the file and its folders must have: root in
    production, the test's own uid in a test. `top` (tests only) ends the
    walk of the folders above the file at that folder, so a test checks
    the folders of its own scratch tree; None walks up to `/`.

    The file itself is looked up first. No such file, a folder on the way
    that is not a folder, or a folder that cannot be searched means
    `absent`, and no folder is judged: a host whose `/` or `/etc` is not
    root-owned (a sandbox, a user-namespace remap) and has no file stays
    as today. A folder fleetd cannot search reads as no file because on a
    split image every folder above the file is root-owned, and a worker
    cannot change the mode of a root-owned folder. Folders are judged only
    once the file is known to exist.
    """
    if not path:
        return NO_FILE
    try:
        path = os.path.abspath(str(path))
        if top is not None:
            top = os.path.abspath(str(top))
        try:
            os.lstat(path)
        except (FileNotFoundError, NotADirectoryError, PermissionError):
            return NO_FILE
        for parent in reversed(_parents(path, top)):
            try:
                st = os.lstat(parent)
            except FileNotFoundError:
                return NO_FILE
            if stat.S_ISLNK(st.st_mode):
                return _bad('PARENT_IS_LINK')
            if not stat.S_ISDIR(st.st_mode):
                return _bad('PARENT_NOT_FOLDER')
            problem = _mode_problem(st, owner_uid, 'PARENT')
            if problem:
                return _bad(problem)
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                         | getattr(os, 'O_CLOEXEC', 0))
        except FileNotFoundError:
            return NO_FILE
        except OSError:
            try:
                if stat.S_ISLNK(os.lstat(path).st_mode):
                    return _bad('FILE_IS_LINK')
            except OSError:
                pass
            return _bad('UNREADABLE')
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                return _bad('NOT_REGULAR')
            problem = _mode_problem(st, owner_uid, 'FILE')
            if problem:
                return _bad(problem)
            if st.st_size > MAX_BYTES:
                return _bad('TOO_LARGE')
            chunks = []
            total = 0
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_BYTES:
                    return _bad('TOO_LARGE')
                chunks.append(chunk)
        finally:
            os.close(fd)
        try:
            text = b''.join(chunks).decode('utf-8')
        except UnicodeDecodeError:
            return _bad('NOT_JSON')
        data, code = parse(text)
        if code:
            return _bad(code)
        return Deployment(TRUSTED, bool(data['two_user']),
                          bool(data['managed']), data, '')
    except Exception:  # noqa: BLE001 - a check that cannot run is a fail
        return _bad('UNREADABLE')


def check_seconds(environ=None):
    """`FLEET_SELF_CHECK_SECONDS`: seconds between two self-checks.
    Unset, empty or not a whole number: the default. Below the minimum:
    the minimum."""
    if environ is None:
        # Written out in one call so the settings catalog's drift test
        # (`lib/tests/test-fleet-features.sh`) reads the default.
        raw = os.environ.get('FLEET_SELF_CHECK_SECONDS', '300')
    else:
        raw = environ.get(SELF_CHECK_SETTING, '300')
    raw = (raw or '').strip()
    try:
        value = int(raw)
    except ValueError:
        return DEFAULT_SELF_CHECK_SECONDS
    return max(MIN_SELF_CHECK_SECONDS, value)


# ── Items ─────────────────────────────────────────────────────────────────

Item = namedtuple('Item', 'id ok code')

#: What the supervisor measures and hands to `evaluate`. Every field is a
#: plain value, so a test builds one by hand.
Facts = namedtuple('Facts', [
    'euid',                # fleetd's effective user id
    'phase_dispatch',      # FLEET_PHASE_DISPATCH_ENABLE as fleetd read it
    'worker_env_mode',     # (mode, valid) from worker_env.fleetd_mode()
    'dashboard_auth_off',  # DASHBOARD_AUTH_DISABLED set to a true value
    'control_token',       # fleetd's control token file is in place
    'control_dir',         # FLEET_CONTROL_STATE_DIR set (control_state.split)
    'script_root',         # '' when set, usable and complete, else a code
    'helper_env',          # '' when helpers are narrowed, else a code
    'spawner',             # '' when the spawner is in use and answers, else a code
    'probe',               # '' when the probe passed, else a code
    'listen',              # '' when fleetd is on its Unix socket, else a code
    'worker_dirs',         # '' when the exchange root and the scratch
                           # directory have their shape, else a code
    'control_git',         # '' when git that writes runs as the worker, else a code
    # Read only in a managed deployment.
    'control_facts',       # '' when the facts are recorded, else a code
    'ledger',              # '' when the ledger has no known problem, else a code
    'enforcement',         # '' when the enforcement is complete, else a code
], defaults=('', '', ''))


def auth_disabled(environ=None):
    """Whether `DASHBOARD_AUTH_DISABLED` is set to a true value."""
    env = os.environ if environ is None else environ
    return (env.get(DASHBOARD_AUTH_SETTING) or '').strip().lower() \
        in _TRUE_WORDS


def evaluate(deployment, facts):
    """The items, in `ITEMS` order (managed: then `MANAGED_ITEMS`), as a
    list of `Item`. Never raises."""
    out = []

    def add(item_id, ok, code=''):
        out.append(Item(item_id, bool(ok), '' if ok else (code or 'FAIL')))

    data = deployment.data if deployment.state == TRUSTED else {}
    add('deployment-file', deployment.state == TRUSTED, deployment.code)

    worker_uid = data.get('worker_uid')
    control_uid = data.get('control_uid')
    if deployment.state != TRUSTED:
        add('worker-user', False, 'NO_TRUSTED_FILE')
    elif not deployment.two_user:
        add('worker-user', False, 'NOT_TWO_USER')
    elif worker_uid == control_uid:
        add('worker-user', False, 'SAME_USER')
    elif worker_uid == 0 or control_uid == 0:
        add('worker-user', False, 'ROOT_USER')
    elif facts.euid != control_uid:
        add('worker-user', False, 'FLEETD_NOT_CONTROL_USER')
    else:
        add('worker-user', True)

    add('phase-dispatch', facts.phase_dispatch is True,
        'PHASE_DISPATCH_OFF')
    mode, valid = facts.worker_env_mode
    add('worker-env', mode == 'allowlist' and valid, 'NOT_ALLOWLIST')
    if data.get('dashboard_auth') != DASHBOARD_AUTH_REQUIRED:
        add('dashboard-auth', False, 'DASHBOARD_AUTH_NOT_DECLARED')
    elif facts.dashboard_auth_off:
        add('dashboard-auth', False, 'DASHBOARD_AUTH_DISABLED')
    else:
        add('dashboard-auth', facts.control_token, 'NO_CONTROL_TOKEN')
    add('control-dir', facts.control_dir, 'CONTROL_DIR_UNSET')
    add('script-root', not facts.script_root, facts.script_root)
    add('helper-env', not facts.helper_env, facts.helper_env)
    add('spawner', not facts.spawner, facts.spawner)
    add('probe', not facts.probe, facts.probe)
    add('worker-dirs', not facts.worker_dirs, facts.worker_dirs)
    add('control-git', not facts.control_git, facts.control_git)
    add('fleetd-socket', not facts.listen, facts.listen)
    if deployment.state == TRUSTED and deployment.managed:
        add('control-facts', not facts.control_facts, facts.control_facts)
        add('ledger', not facts.ledger, facts.ledger)
        add('enforcement', not facts.enforcement, facts.enforcement)
    return out


def _now():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


class SelfCheck:
    """The self-check's state in one fleetd: the last result, when it ran,
    and which failed items have had their notice.

    A failed item gets one notice. An item that passes again loses its
    mark, so a later failure gets a new notice. The marks are kept in the
    status file, so a restart does not repeat a notice.

    Managed: a mark stays for `NOTICE_MIN_SECS` after its notice, so a
    check that fails and passes in turn sends one notice an hour. An item
    that passed in that time and is failed when it is over gets its next
    notice then: the person saw the first fault end. A mark read from the
    status file counts from the first run after the restart.
    """

    def __init__(self, deployment, interval=None):
        self.deployment = deployment
        self.interval = (check_seconds() if interval is None
                         else int(interval))
        self.items = []
        self.at = ''
        self.last_run = None
        self.noticed = set()
        self._noticed_at = {}      # item id -> time of its notice (managed)
        self._passed = set()       # noticed items that passed since (managed)

    @property
    def active(self):
        return self.deployment.present

    def due(self, now):
        return self.last_run is None or now - self.last_run >= self.interval

    def run(self, facts, now):
        """Evaluate the items. Returns the failed items that have no notice
        yet; they are marked as noticed."""
        self.items = evaluate(self.deployment, facts)
        self.at = _now()
        self.last_run = now
        failed = {i.id for i in self.items if not i.ok}
        keep = failed
        if self.deployment.managed:
            for item_id in self.noticed:
                self._noticed_at.setdefault(item_id, now)
            self._passed |= self.noticed - failed
            keep = (failed - self._passed) | {
                item_id for item_id, at in self._noticed_at.items()
                if now - at < NOTICE_MIN_SECS}
        self.noticed &= keep
        self._passed &= self.noticed
        new = [i for i in self.items if not i.ok and i.id not in self.noticed]
        self.noticed |= {i.id for i in new}
        if self.deployment.managed:
            self._noticed_at = {
                **{k: at for k, at in self._noticed_at.items()
                   if k in self.noticed},
                **{i.id: now for i in new}}
        return new

    def unmark(self, item_id):
        """Forget a notice that could not be sent, so the next check tries
        again."""
        self.noticed.discard(item_id)
        self._noticed_at.pop(item_id, None)
        self._passed.discard(item_id)

    @property
    def passed(self):
        """True only after a check in which every item passed."""
        return bool(self.items) and all(i.ok for i in self.items)

    def failed_ids(self):
        if not self.items:
            return ['not-run']
        return [i.id for i in self.items if not i.ok]

    def summary(self):
        """`pass`, or `fail` and the failed item ids."""
        if self.passed:
            return 'pass'
        return 'fail ' + ' '.join(self.failed_ids())

    def health(self):
        """The `self_check` value of `GET /health`."""
        return {
            'result': 'pass' if self.passed else 'fail',
            'summary': self.summary(),
            'failed': [] if self.passed else self.failed_ids(),
            'items': [{'id': i.id, 'plan_item': PLAN_NUMBER.get(i.id),
                       'ok': i.ok, 'code': i.code} for i in self.items],
            'deployment': self.deployment.state,
            'two_user': self.deployment.two_user,
            'managed': self.deployment.managed,
            'checked_at': self.at or None,
            'interval_secs': self.interval,
        }

    def status(self, pid):
        """The status file's content (for the dashboard and the monitor)."""
        body = self.health()
        body['pid'] = int(pid)
        body['noticed'] = sorted(self.noticed)
        if self.deployment.managed:
            body['noticed_passed'] = sorted(self._passed)
        return body

    def load_noticed(self, text):
        """Take the notice marks of an earlier fleetd's status file. Only
        known item ids are taken. Never raises."""
        try:
            data = json.loads(text)
            marks = data.get('noticed') if isinstance(data, dict) else None
            if isinstance(marks, list):
                self.noticed = {m for m in marks
                                if isinstance(m, str)
                                and m in ITEMS + MANAGED_ITEMS}
                passed = data.get('noticed_passed')
                if self.deployment.managed and isinstance(passed, list):
                    self._passed = {m for m in passed if isinstance(m, str)
                                    and m in self.noticed}
        except (ValueError, TypeError):
            pass


def notice_text(item):
    """The one notice for a failed item. Only fixed words and ids."""
    number = PLAN_NUMBER.get(item.id)
    label = f'{item.id} (plan item {number})' if number else item.id
    code = item.code if _CODE.match(item.code or '') else 'FAIL'
    return (f':warning: fleetd self-check failed: {label}: {code}. '
            f'fleetd dispatches nothing until every self-check item passes '
            f'(two-user deployment, fleet-controller docs/'
            f'control-trust-debt.md section 13a).')
