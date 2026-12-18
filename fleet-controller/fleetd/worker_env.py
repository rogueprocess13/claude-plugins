"""The environment fleetd gives a process it starts.

One builder, two modes (`FLEET_WORKER_ENV_MODE`):

  inherit    (default) all of fleetd's own environment, as before.
  allowlist  only the names on the lists below. Exact names: no prefix pass
             and no rule that guesses a secret from a name. A name on no list
             is dropped, and the report says so.

A sidecar (fleetd's own telemetry exporter and observer) gets the `inherit`
environment in both modes.

A helper (a script or tool fleetd runs and waits for, started through
`fleetd/helper.py`) is a third kind, with a setting of its own
(`FLEET_HELPER_ENV_MODE`, read in `helper.py`):

  inherit    (default) fleetd's whole environment plus the names its call
             site sets, as before: nothing is dropped.
  narrow     (always, in a two-user deployment) a fixed `PATH`, the control
             user's `HOME`, the setting names, the credential groups of the
             helper's row in `helpers.tsv` and no others, and the names of
             that row. `narrow_helper_env` builds it.

With `FLEET_CONTROL_STATE_DIR` set the names are written to
`helper-env-report.json` there: in `inherit` what `narrow` would drop, in
`narrow` what it dropped. `helper.py` also prints one line per helper id
with the dropped names, so a name a helper needs and does not get is
visible with that setting unset too.

This is NOT a security boundary. fleetd and its workers are one Linux user:
a worker can read fleetd's environment from /proc, read the credential files
under HOME and the state directory, and edit the settings fleetd reads at its
next start. The allow-list only says what one process's own environment
holds. Programme Phase 7 (a second user behind a spawner) is the boundary.

Never print or store an environment VALUE from here: names and rules only.

Pure stdlib. Must not import `fleetd.supervisor`.
"""
import fnmatch
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import threading
from pathlib import Path

try:
    from fleetd.spawn_backend import BACKEND_INJECTED, KIND_SIDECAR
except ImportError:  # run as a script: python3 <plugin>/fleetd/worker_env.py
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fleetd.spawn_backend import BACKEND_INJECTED, KIND_SIDECAR

MODE_INHERIT = 'inherit'
MODE_ALLOWLIST = 'allowlist'
MODE_SETTING = 'FLEET_WORKER_ENV_MODE'
OPERATOR_SETTING = 'FLEET_WORKER_ENV_ALLOW'
REPORT_NAME = 'worker-env-report.json'
# The third kind of process (the other two are the spawn backend's).
KIND_HELPER = 'helper'
HELPER_REPORT_NAME = 'helper-env-report.json'
# The second mode of the helper kind (`FLEET_HELPER_ENV_MODE`).
MODE_NARROW = 'narrow'

RULE_UNLISTED = 'unlisted'
RULE_CONTROL_SECRET = 'never:control-secret'
RULE_LOADER = 'never:loader'
RULE_OPERATOR_REFUSED = 'operator-refused'
RULE_NEVER_INHERITED = 'never-inherited'
RULE_HELPER_NEVER = 'never:helper'
RULE_GROUP = 'group-not-granted'

_FLEETD_DIR = Path(__file__).resolve().parent
_PLUGIN_DIR = _FLEETD_DIR.parent
SETTINGS_FILE = _FLEETD_DIR / 'worker_env_settings.txt'

# What the worker was started with, read back by the pipeline. fleetd sets
# them from the worker's own command line; an inherited value never passes.
_NEVER_INHERITED = ('FLEET_PLAYWRIGHT_MCP_CONFIG',
                    'FLEET_WORKER_SETTING_SOURCES',
                    # two-user-split P4: the Stop hooks' identity. fleetd
                    # sets both for the worker it starts; the first one
                    # only in a two-user deployment, where its presence
                    # switches the hooks to the spawn environment. A copy
                    # left in fleetd's own environment would silence the
                    # hooks of every worker of a one-user deployment.
                    'FLEET_WORKER_SESSION_ID',
                    'FLEET_TICKET_ID',
                    # control-state-split: fleetd sets it for a worker only
                    # when the control directory is set and usable. A copy
                    # from fleetd's own environment without that would make
                    # the pipeline write its exchange files where fleetd
                    # does not read them.
                    'FLEET_WORKER_EXCHANGE_DIR',
                    # control-trust-audit: the script root is where control
                    # finds the scripts it runs. A worker runs the synced
                    # copy and is never told the root, in either mode.
                    'FLEET_SCRIPT_ROOT',
                    # control-recorded-facts D7: fleetd sets it for a step
                    # worker only with FLEET_CONTROL_FACTS on, after the
                    # recorder started. A copy from fleetd's own environment
                    # (a sidecar, or a value left in the service unit) would
                    # point a reader at facts fleetd does not keep.
                    'FLEET_CONTROL_FACTS_DIR',
                    # dispatch-faults-everywhere: where a person last
                    # started the ticket (the pipeline's start-point.sh).
                    # Only the spawn code may set it, per spawn and with
                    # that spawn's generation; a copy from fleetd's own
                    # environment never reaches a worker or a sidecar.
                    'FLEET_START_POINT',
                    # control-recorded-facts slice 5 (D12): fleetd sets
                    # them for its own merge-poll helper only. A leftover
                    # value would make a worker's finalize sweep judge
                    # against a stale control set.
                    'MERGE_POLL_CONTROL_FILE',
                    'MERGE_POLL_CONTROL_PRS',
                    'MERGE_POLL_CONTROL_GIVEN_UP',
                    # two-user-split P3b: the program control's scripts open
                    # a worker's file with. fleetd sets it for its helpers;
                    # a worker uses its own files plainly.
                    'FLEET_ZONE_TOOL')

# Name patterns a worker never inherits, in either mode
# (dispatch-faults-everywhere R2): fleetd's HTTP token. fleetd and its
# scripts read it from its 0600 file, never from the environment, so a copy
# in fleetd's own environment is passed to no worker. A sidecar (fleetd's
# own exporter and observer) and a helper keep fleetd's environment.
_WORKER_NEVER_PATTERNS = ('FLEETD_*TOKEN*',)


def _worker_never(name):
    upper = name.upper()
    return any(fnmatch.fnmatchcase(upper, pattern)
               for pattern in _WORKER_NEVER_PATTERNS)


# ── The lists (allowlist mode) ──────────────────────────────────────────────

BASE = (
    'PATH', 'HOME', 'USER', 'LOGNAME', 'SHELL', 'LANG', 'LC_ALL', 'LC_CTYPE',
    'TZ', 'TMPDIR', 'TERM', 'XDG_RUNTIME_DIR', 'XDG_CONFIG_HOME',
    'XDG_CACHE_HOME', 'XDG_DATA_HOME',
)
NETWORK = (
    'HTTPS_PROXY', 'HTTP_PROXY', 'NO_PROXY', 'https_proxy', 'http_proxy',
    'no_proxy', 'SSL_CERT_FILE', 'SSL_CERT_DIR', 'NODE_EXTRA_CA_CERTS',
)

# Every group below is recorded debt: a credential or a tool setting that a
# worker still gets because the work it does needs it today. The comment on
# each names the programme phase that takes it out of the worker.
GROUPS = {
    # Phase 7 (the worker's model login moves to the worker user's own home;
    # control keeps none of it in its environment).
    'model': (
        'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL',
        'ANTHROPIC_MODEL', 'ANTHROPIC_SMALL_FAST_MODEL',
        'ANTHROPIC_DEFAULT_OPUS_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL',
        'ANTHROPIC_DEFAULT_HAIKU_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL',
        'CLAUDE_CODE_OAUTH_TOKEN', 'CLAUDE_CONFIG_DIR',
        'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX',
        'AWS_REGION', 'AWS_DEFAULT_REGION', 'AWS_PROFILE',
        'ANTHROPIC_VERTEX_PROJECT_ID', 'CLOUD_ML_REGION',
        'CLAUDE_BIN', 'CLAUDE_CMD',
        # Set for the workers of a two-user deployment: no notes of one
        # worker that the next one reads.
        'CLAUDE_CODE_DISABLE_AUTO_MEMORY',
    ),
    # Phase 9 (control owns telemetry; Q3 asks whether a worker keeps the
    # endpoint credential that fleetd sets for it until then).
    'telemetry': (
        'OTEL_EXPORTER_OTLP_ENDPOINT', 'OTEL_EXPORTER_OTLP_PROTOCOL',
        'OTEL_SERVICE_NAME', 'OTEL_METRICS_EXPORTER', 'OTEL_LOGS_EXPORTER',
        'OTEL_TRACES_EXPORTER', 'CLAUDE_CODE_ENABLE_TELEMETRY',
    ),
    # Phase 4 (verify runs with a per-run test login handed over by control).
    # grep -rhoE 'PLAYWRIGHT_[A-Z_]+' ticket-auto-pipeline/{lib,skills,hooks}
    'verify': (
        'UAT_TEST_PASSWORD', 'PLAYWRIGHT_BROWSERS_PATH', 'PLAYWRIGHT_BROWSER',
        'PLAYWRIGHT_MCP', 'PLAYWRIGHT_MCP_BROWSER', 'PLAYWRIGHT_SCRUB',
        'PLAYWRIGHT_LAUNCH', 'PLAYWRIGHT_LAUNCH_FLEETD',
        'PLAYWRIGHT_SETUP_INSTALL_TIMEOUT', 'PLAYWRIGHT_SCRUB_SWEEP_TIMEOUT',
        'PLAYWRIGHT_PROBE_TIMEOUT', 'DISPLAY', 'WAYLAND_DISPLAY',
    ),
    # Phase 6 (the worker image carries its own toolchain settings).
    # NODE_OPTIONS is not here on purpose: it can load code into every node
    # process (--require, --import). It is on no list, so it is dropped by
    # default; an operator whose build needs it names it in
    # FLEET_WORKER_ENV_ALLOW. It is not on the never-list, which would make
    # that impossible.
    'toolchain': (
        'JAVA_HOME', 'MAVEN_HOME', 'MAVEN_OPTS', 'M2_HOME',
        'GRADLE_USER_HOME', 'NVM_DIR', 'NPM_CONFIG_USERCONFIG', 'SDKMAN_DIR',
        'SSH_AUTH_SOCK', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL',
        'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL', 'GIT_SSH_COMMAND',
    ),
}
# The `github` group (Phase 13: a second GitHub App, short-lived tokens) and
# the `tracker` group (programme decision S1: control hands the worker a
# snapshot, no tracker credential) are fleetd's own table in orchestration.py,
# read from there and not copied.
BORROWED_GROUPS = ('github', 'tracker')

# ── The never-list (allowlist mode; wins over every source) ────────────────

# Control secrets, by pattern over the upper-cased name.
_CONTROL_SECRET_PATTERNS = (
    '*SLACK*', '*DASHBOARD*TOKEN*', '*DASHBOARD*SECRET*', 'FLEETD_*TOKEN*',
    'FLEET_OTEL_HEADERS',
)
# Names that make a program load or run something at start.
LOADER_NAMES = frozenset({
    'LD_PRELOAD', 'LD_LIBRARY_PATH', 'LD_AUDIT', 'PYTHONPATH',
    'PYTHONSTARTUP', 'PYTHONHOME', 'BASH_ENV', 'ENV', 'NODE_PATH', 'PERL5LIB',
    'RUBYLIB', 'PROMPT_COMMAND',
})

_NAME_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*$')


def never_rule(name):
    """The never-list rule that a name falls under, or None."""
    if name in LOADER_NAMES:
        return RULE_LOADER
    upper = name.upper()
    for pattern in _CONTROL_SECRET_PATTERNS:
        if fnmatch.fnmatchcase(upper, pattern):
            return RULE_CONTROL_SECRET
    return None


# Names a helper never gets from fleetd's own environment either. Most of
# `_NEVER_INHERITED` is for workers only (a helper needs the script root, for
# one); these are set per spawn and mean nothing in another process.
_HELPER_DROPPED = ('FLEET_START_POINT',)


# ── The helper kind's lists (`narrow` mode) ─────────────────────────────────

# Plain names control's scripts read that are on no list above, because a
# worker must not inherit them (`_NEVER_INHERITED`) or gets them with a
# worker group. No credential.
HELPER_PLAIN = (
    'FLEET_WORKER_EXCHANGE_DIR', 'FLEET_SCRIPT_ROOT',
    'FLEET_CONTROL_FACTS_DIR',
    # The label a phase bracket's log line carries.
    'ANTHROPIC_MODEL',
)
# Groups only a helper is given, beside `tracker` and `github`. The worker
# groups (model, telemetry, verify, toolchain) are never given to a helper.
HELPER_GROUPS = {
    'slack': ('SLACK_BOT_TOKEN', 'SLACK_CHANNEL'),
    # The channel's name without the token (the preamble writes it into the
    # ticket's env file).
    'slack-channel': ('SLACK_CHANNEL',),
    # fleetd's own score exporter (its host is a plain setting name).
    'score-export': ('LANGFUSE_PUBLIC_KEY', 'LANGFUSE_SECRET_KEY'),
    # git over ssh (fetch, push).
    'ssh-agent': ('SSH_AUTH_SOCK',),
    # The password the scrubber removes from browser snapshots: it must know
    # the text it looks for.
    'verify-login': ('UAT_TEST_PASSWORD',),
    # The env check looks whether the worker command can be found.
    'worker-command': ('CLAUDE_BIN', 'CLAUDE_CMD'),
}
NO_GROUP = 'none'

# The helper never-list is the worker's plus these and every `GIT_*`,
# `LD_*` and `PYTHON*` name. A name here reaches no
# helper from any list; a never-list name that a row's own group holds
# (the notifier's token, gh's settings folder) is given to that row only.
_HELPER_NEVER_NAMES = frozenset({'GH_CONFIG_DIR', 'XDG_CONFIG_HOME'})
# Set by fleetd for every helper, never inherited.
HELPER_SET_BY_FLEETD = 'CLAUDE_SKILLS_LIB'
# What replaces fleetd's own `PATH`, unless the deployment file names one.
HELPER_PATH = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'


def helper_groups():
    """Every credential group a row of `helpers.tsv` may name."""
    out = dict(HELPER_GROUPS)
    out.update(_borrowed_groups())
    return out


def unknown_helper_groups(text):
    """The words of a row's `groups` column that are no known group."""
    known = helper_groups()
    return [word for word in text.split()
            if word != NO_GROUP and word not in known]


def helper_drop_rule(name, extra_names='', row_groups=''):
    """The rule under which `narrow` keeps `name` from a helper whose table
    row has these `extra_names` (space separated, `*` allowed) and
    `groups`, or None when the helper gets it. A loader name loses to
    nothing; then the row's own groups win; then the never-list; then the
    fixed lists and the row's names. An unknown group gives nothing."""
    if name in LOADER_NAMES or name.startswith(('LD_', 'PYTHON')):
        return RULE_LOADER
    known = helper_groups()
    if any(name in known.get(word, ()) for word in row_groups.split()):
        return None
    rule = never_rule(name)
    if rule:
        return rule
    if name in _HELPER_NEVER_NAMES or name.startswith('GIT_'):
        return RULE_HELPER_NEVER
    if name in BACKEND_INJECTED:
        return RULE_NEVER_INHERITED
    if name in BASE or name in NETWORK or name in HELPER_PLAIN:
        return None
    if any(name in members for members in known.values()):
        return RULE_GROUP
    if name in _HELPER_SETTINGS or any(
            fnmatch.fnmatchcase(name, pattern)
            for pattern in extra_names.split() if pattern != '-'):
        return None
    return RULE_UNLISTED


def narrow_helper_env(env, extra_names='', row_groups='', path=HELPER_PATH,
                      home=None):
    """Return (narrowed environment, {dropped name: rule}) for one helper.

    `env` is what the call site would give it: fleetd's own environment,
    or a subset, plus the names the site sets. `PATH` is always `path`;
    `HOME` is `home` when given; `PYTHONSAFEPATH` is always 1. Values are
    passed on as they are and are never looked at."""
    out, dropped = {}, {}
    for name, value in env.items():
        rule = helper_drop_rule(name, extra_names, row_groups)
        if rule is None:
            out[name] = value
        else:
            dropped[name] = rule
    out['PATH'] = path
    if home is not None:
        out['HOME'] = home
    # A helper's script runs `python3 -c` in a folder a worker can write:
    # without this, Python (3.11 and later) imports a planted `json.py` there.
    out['PYTHONSAFEPATH'] = '1'
    dropped.pop('PYTHONSAFEPATH', None)
    return out, dropped


# ── Setting names ───────────────────────────────────────────────────────────

def _feature_names():
    """Every setting name in the plugin's features.json."""
    try:
        flags = json.loads((_PLUGIN_DIR / 'features.json').read_text())['flags']
        return tuple(sorted({f['name'] for f in flags
                             if isinstance(f.get('name'), str)}))
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as exc:
        print(f'fleetd: worker_env: features.json not read, its setting '
              f'names are not on the allow-list: {type(exc).__name__}',
              file=sys.stderr)
        return ()


def _settings_file_names(path=SETTINGS_FILE):
    """The committed list of names the pipeline and fleet scripts read."""
    try:
        lines = path.read_text().splitlines()
    except (OSError, ValueError) as exc:  # ValueError: not UTF-8
        print(f'fleetd: worker_env: {path.name} not read, its names are not '
              f'on the allow-list: {type(exc).__name__}', file=sys.stderr)
        return ()
    # A comment line and an empty line are not names.
    return tuple(line.strip() for line in lines
                 if _NAME_RE.match(line.strip()))


FEATURE_NAMES = _feature_names()
SCRIPT_SETTING_NAMES = _settings_file_names()
_HELPER_SETTINGS = frozenset(FEATURE_NAMES) | frozenset(SCRIPT_SETTING_NAMES)

_borrowed_cache = None


def _borrowed_groups():
    """The github and tracker groups, from fleetd's own table."""
    global _borrowed_cache
    if _borrowed_cache is None:
        from fleetd import orchestration
        _borrowed_cache = {group: tuple(orchestration._ENV_SECRETS[group])
                           for group in BORROWED_GROUPS}
    return _borrowed_cache


def groups():
    """Every named group: this module's and the two borrowed ones."""
    out = dict(GROUPS)
    out.update(_borrowed_groups())
    return out


def listed_names():
    """Every name on a fixed list (everything but the operator's)."""
    names = set(BASE) | set(NETWORK) | set(FEATURE_NAMES) \
        | set(SCRIPT_SETTING_NAMES)
    for members in groups().values():
        names.update(members)
    return names


# ── Mode and operator list ──────────────────────────────────────────────────

def read_mode(environ):
    """Return (mode, valid). An unset or empty setting is `inherit`, valid.
    Any other value than the two modes reads as `inherit`, not valid: a typo
    must not strip a worker's environment and must not stop fleetd."""
    raw = (environ.get(MODE_SETTING) or '').strip()
    if raw in ('', MODE_INHERIT):
        return MODE_INHERIT, True
    if raw == MODE_ALLOWLIST:
        return MODE_ALLOWLIST, True
    return MODE_INHERIT, False


def fleetd_mode():
    """The mode of this fleetd process: `(mode, valid)`.

    The default is written out in this one call so that the settings
    catalog's drift test (`lib/tests/test-fleet-features.sh`) can read it.
    """
    return read_mode(
        {MODE_SETTING: os.environ.get('FLEET_WORKER_ENV_MODE', 'inherit')})


def read_operator(environ):
    """Return (allowed, refused, invalid_count) from FLEET_WORKER_ENV_ALLOW.

    Space or comma separated names. A never-list name is refused. An entry
    that is not shaped like a variable name is counted and never echoed.

    A setting that holds `=` anywhere is not used at all: it is most likely a
    pasted `NAME=value`, so no part of it is read as a name, written to the
    report or printed. It counts as one invalid entry.
    """
    raw = environ.get(OPERATOR_SETTING) or ''
    if '=' in raw:
        return [], [], 1
    allowed, refused, invalid = [], [], 0
    for token in re.split(r'[\s,]+', raw):
        if not token:
            continue
        if not _NAME_RE.match(token):
            invalid += 1
        elif never_rule(token) or token in BACKEND_INJECTED:
            if token not in refused:
                refused.append(token)
        elif token not in allowed:
            allowed.append(token)
    return allowed, refused, invalid


# ── The builder ─────────────────────────────────────────────────────────────

def _fixed_drop(name):
    return (name in BACKEND_INJECTED or name in _NEVER_INHERITED
            or name == 'LOG_FILE')


def report_for(environ, fleet_values=None, extra_env=None, kind=None):
    """What `allowlist` drops: names and rules only.

    `dropped`: each name of fleetd's environment a worker would not get, and
    each operator-list name that is removed all the same, with its rule.
    `dropped_set_values`: names fleetd or a phase set for this process that
    the never-list removed (`allowlist` mode, not a sidecar).
    """
    mode, valid = read_mode(environ)
    allowed, refused, invalid = read_operator(environ)
    keep = listed_names() | set(allowed)
    dropped = []
    for name in sorted(set(environ) | set(refused) | set(allowed)):
        if name in refused:
            rule = RULE_OPERATOR_REFUSED
        elif _fixed_drop(name):
            # Never inherited in either mode; shown only when the operator
            # list asked for it.
            rule = RULE_NEVER_INHERITED if name in allowed else None
        elif name not in environ:
            rule = None
        else:
            rule = never_rule(name) or (
                None if name in keep else RULE_UNLISTED)
        if rule:
            dropped.append({'name': name, 'rule': rule})
    set_values = []
    if mode == MODE_ALLOWLIST and kind != KIND_SIDECAR:
        given = set(fleet_values or {}) | set(extra_env or {})
        set_values = [{'name': name, 'rule': never_rule(name)}
                      for name in sorted(given) if never_rule(name)]
    return {
        'mode': mode,
        'mode_valid': valid,
        'dropped': dropped,
        'dropped_set_values': set_values,
        'operator_allowed': sorted(n for n in allowed if not _fixed_drop(n)),
        'operator_invalid_entries': invalid,
        'note': ('names and rules only; not a security boundary: the worker '
                 'and fleetd are one user'),
    }


def build_env(kind, mode, environ, fleet_values, extra_env):
    """The environment of one process fleetd starts. No report, no file.

    Order, in every mode: the start set; less the names that are never
    inherited; plus the values fleetd sets for the process; less `LOG_FILE`;
    plus `extra_env` (a phase's own values) last. In `allowlist` mode the
    never-list is applied after that and wins over every source. The identity
    pair is never in the result: the spawn backend sets it.

    kind: a sidecar gets the `inherit` start set whatever the mode. A
    helper gets all of `environ` but `_HELPER_DROPPED`, plus `fleet_values`
    and `extra_env`, values as given, in both modes: a worker mode does not change a helper, and
    `helper.py` narrows what this returns when `FLEET_HELPER_ENV_MODE` says
    so (`narrow_helper_env`).
    """
    if kind == KIND_HELPER:
        env = dict(environ)
        for name in _HELPER_DROPPED:
            env.pop(name, None)
        env.update(fleet_values or {})
        env.update(extra_env or {})
        return env
    allowlist = mode == MODE_ALLOWLIST and kind != KIND_SIDECAR
    if allowlist:
        keep = listed_names() | set(read_operator(environ)[0])
        env = {name: value for name, value in environ.items() if name in keep}
    else:
        env = dict(environ)
    for name in _NEVER_INHERITED:
        env.pop(name, None)
    if kind != KIND_SIDECAR:
        for name in [n for n in env if _worker_never(n)]:
            del env[name]
    env.update(fleet_values or {})
    # Never a bare LOG_FILE from fleetd's own environment (GitHub #575).
    env.pop('LOG_FILE', None)
    if extra_env:
        env.update({k: str(v) for k, v in extra_env.items()})
    if allowlist:
        for name in [n for n in env if never_rule(n)]:
            del env[name]
    for name in BACKEND_INJECTED:
        env.pop(name, None)
    return env


def build(kind, mode, environ, fleet_values, extra_env):
    """Return (env, report). The report is `None` when it could not be made:
    a report must never cost the environment, and so never a spawn."""
    env = build_env(kind, mode, environ, fleet_values, extra_env)
    try:
        report = report_for(environ, fleet_values, extra_env, kind)
    except Exception as exc:  # noqa: BLE001 - see docstring
        _log_once('report-build', f'{REPORT_NAME} not built: '
                  f'{type(exc).__name__}')
        report = None
    return env, report


# ── Logging once, and the report file ───────────────────────────────────────

_logged = set()
_last_report = {}


def _log_once(key, message):
    if key in _logged:
        return
    _logged.add(key)
    print(f'fleetd: {message}', file=sys.stderr)


def announce(environ):
    """One line each, once per fleetd life, for an unknown mode, a refused
    operator name and entries that are not names. No value is printed."""
    _mode, valid = read_mode(environ)
    if not valid:
        _log_once('mode', f'{MODE_SETTING} has an unknown value; workers get '
                  f'the {MODE_INHERIT} environment (allowed: {MODE_INHERIT}, '
                  f'{MODE_ALLOWLIST})')
    _allowed, refused, invalid = read_operator(environ)
    for name in refused:
        _log_once(('refused', name), f'{OPERATOR_SETTING}: {name} is on the '
                  f'never-list and is not passed to workers')
    if invalid:
        _log_once('invalid', f'{OPERATOR_SETTING}: {invalid} entries are not '
                  f'variable names and were ignored')


def write_report(state_dir, report, name=REPORT_NAME):
    """Write `worker-env-report.json` (mode 0600, atomic) when it changed.
    `name` is the file's name: the helper kind's report has its own.

    Returns True when written. A failure costs the report, never a spawn.
    """
    if report is None:
        return False
    key = str(state_dir) if name == REPORT_NAME else f'{state_dir}/{name}'
    try:
        text = json.dumps(report, indent=2, sort_keys=True) + '\n'
        target = Path(state_dir) / name
        if _last_report.get(key) == text and target.exists():
            return False
        tmp = Path(state_dir) / f'.{name}.{os.getpid()}.tmp'
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                     | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            os.write(fd, text.encode())
        finally:
            os.close(fd)
        os.replace(tmp, target)
    except (OSError, ValueError, TypeError) as exc:
        _log_once(('report', key), f'{name} not written: '
                  f'{getattr(exc, "strerror", None) or type(exc).__name__}')
        return False
    _last_report[key] = text
    return True


def reset_for_test():
    global _helper_pending, _helper_mode
    _logged.clear()
    _last_report.clear()
    _helper_seen.clear()
    _helper_mode = MODE_INHERIT
    _helper_pending = False


# ── The helper kind's report ────────────────────────────────────────────────

# helper id -> {'names': set, 'would_drop': {name: rule}}: every name seen
# in that helper's environment, before a narrowing, since fleetd started.
# Names only.
_helper_seen = {}
_helper_pending = False
# The helper mode the names were noted under.
_helper_mode = MODE_INHERIT
# Never waited for by a helper start: a note that cannot take it at once is
# skipped, and so is a write while another one runs.
_helper_lock = threading.Lock()
_helper_write_lock = threading.Lock()


def helper_would_drop(names, extra_names='', row_groups=''):
    """{name: rule} for the names `narrow` keeps from a helper with this
    table row (`helper_drop_rule`)."""
    out = {}
    for name in names:
        rule = helper_drop_rule(name, extra_names, row_groups)
        if rule:
            out[name] = rule
    return out


def note_helper(helper_id, env, environ, extra_names='', row_groups='',
                mode=MODE_INHERIT):
    """Keep the names of one helper start for the report. `env` is what the
    call site gives the child, `None` when the child inherits `environ`;
    in `narrow` mode it is the environment before the narrowing. No value
    is read. Cheap when every name was seen before; skipped when another
    thread holds the note."""
    global _helper_pending, _helper_mode
    names = (environ if env is None else env).keys()
    if not _helper_lock.acquire(blocking=False):
        return
    try:
        if mode != _helper_mode:
            _helper_mode = mode
            _helper_pending = True
        entry = _helper_seen.get(helper_id)
        if entry is not None and entry['names'].issuperset(names):
            return
        if entry is None:
            entry = _helper_seen[helper_id] = {'names': set(),
                                               'would_drop': {}}
        new = {str(name) for name in names} - entry['names']
        if not new:
            return
        entry['would_drop'].update(
            helper_would_drop(new, extra_names, row_groups))
        entry['names'].update(new)
        _helper_pending = True
    finally:
        _helper_lock.release()


def helper_report_pending():
    """Whether a name was noted that the report file does not hold yet."""
    return _helper_pending


def helper_report():
    """The helper kind's report: names and rules only. `names` are the
    names a helper got."""
    narrow = _helper_mode == MODE_NARROW
    helpers = {}
    for helper_id, entry in _helper_seen.items():
        drop = entry['would_drop']
        helpers[str(helper_id)] = {
            'names': sorted(entry['names'] - set(drop) if narrow
                            else entry['names']),
            'dropped' if narrow else 'would_drop': [
                {'name': name, 'rule': rule}
                for name, rule in sorted(drop.items())],
        }
    if narrow:
        what = ('a helper gets the names listed and not the names under '
                'dropped; PATH and HOME are set by fleetd')
    else:
        what = ('a helper gets every name listed (nothing is dropped in '
                'this mode); would_drop is what FLEET_HELPER_ENV_MODE='
                'narrow would remove')
    return {
        'kind': KIND_HELPER,
        'mode': _helper_mode,
        'helpers': helpers,
        'note': ('names and rules only, per helper id, of every start '
                 f'since fleetd started; {what}; not a security boundary '
                 'while fleetd, its helpers and its workers are one user'),
    }


def flush_helper_report(control_dir):
    """Write `helper-env-report.json` into `control_dir` when a name was
    noted since the last write. Returns True when written. One attempt per
    change: a failed write is not tried again until a new name is noted."""
    global _helper_pending
    if not _helper_pending:
        return False
    if not _helper_write_lock.acquire(blocking=False):
        return False
    try:
        with _helper_lock:
            report = helper_report()
            _helper_pending = False
        return write_report(control_dir, report, name=HELPER_REPORT_NAME)
    finally:
        _helper_write_lock.release()


# ── The committed script-settings list ──────────────────────────────────────

# A name a shell script gives a default for or tests (`${NAME:-…}`,
# `${NAME:?…}`, `${NAME+x}`), and a name a Python script reads from
# os.environ. Upper-case names of three characters or more.
_SH_NAME = re.compile(r'\$\{([A-Z][A-Z0-9_]{2,})(?::?[-=?+])')
_PY_NAME = re.compile(
    r'''environ(?:\.get)?\s*[\(\[]\s*['"]([A-Z][A-Z0-9_]{2,})['"]''')
# Where a worker's scripts live, relative to the repository root. `tests`
# directories are left out.
SCAN_ROOTS = (
    'ticket-auto-pipeline/lib', 'ticket-auto-pipeline/skills',
    'ticket-auto-pipeline/hooks', 'ticket-auto-pipeline/agents',
    'fleet-controller/lib', 'fleet-controller/hooks',
)
# A found name of this shape is never written to the list: a credential goes
# in a named group, by hand, or stays off every list. This decides only what
# the generator writes; it is not a rule the builder applies to a name.
_SECRET_SHAPED = re.compile(
    r'(TOKEN|SECRET|PASSWORD|PASSWD|_KEY|CREDENTIALS|HEADERS)$')


def scan_script_names(repo_root):
    """Names the worker-side scripts read, less what another list or the
    never-list already decides. Deterministic: sorted."""
    found = set()
    for rel in SCAN_ROOTS:
        root = Path(repo_root) / rel
        if not root.is_dir():
            continue
        for path in root.rglob('*'):
            if 'tests' in path.parts or not path.is_file():
                continue
            if path.suffix not in ('.sh', '.md', '.py'):
                continue
            try:
                text = path.read_text(errors='replace')
            except OSError:
                continue
            found.update(m.group(1) for m in _SH_NAME.finditer(text))
            if path.suffix == '.py':
                found.update(m.group(1) for m in _PY_NAME.finditer(text))
    decided = set(BASE) | set(NETWORK) | set(BACKEND_INJECTED) \
        | set(_NEVER_INHERITED) | {'LOG_FILE'}
    for members in groups().values():
        decided.update(members)
    return sorted(n for n in found
                  if n not in decided and not never_rule(n)
                  and not _SECRET_SHAPED.search(n))


_SETTINGS_HEADER = '''\
# Names the pipeline's and the fleet's worker-side scripts read from the
# environment, one per line. In allowlist mode a worker gets these names
# (FLEET_WORKER_ENV_MODE). Generated; do not edit by hand:
#   python3 fleet-controller/fleetd/worker_env.py regen
# A credential does not belong here: it goes in a named group in
# worker_env.py, with the phase that removes it.
'''


def render_settings_file(repo_root):
    return _SETTINGS_HEADER + ''.join(
        f'{name}\n' for name in scan_script_names(repo_root))


# ── Command line (used by lib/fleet-env-check.sh) ───────────────────────────

# The value of FLEET_HELPER_NARROWED in a two-user deployment ('1' with one
# user). `helper.py` sets it for `fleet-env-check.sh` only.
HELPER_TWO_USER = 'two-user'


def preflight_commands(environ):
    """The three commands every worker needs, as argv lists."""
    claude_cmd = (environ.get('CLAUDE_CMD') or '').strip()
    if claude_cmd:
        try:
            claude = shlex.split(claude_cmd)[0]
        except (ValueError, IndexError):
            claude = claude_cmd
    else:
        claude = environ.get('CLAUDE_BIN') or 'claude'
    return [['git', '--version'], ['gh', 'auth', 'status'],  # git-ok: version probe, reads no repository
            [claude, '--version']]


def preflight(environ, timeout=30):
    """Run each command with exactly the environment an `allowlist` worker
    would get from `environ`. Returns
    [(label, 'ok'|'failed'|'not-found'|'not-run')].

    `not-run`: in a two-user deployment fleetd's own start check gets here as
    control, and the last command is the worker's program, perhaps a file
    the worker can replace. Control looks for it and never runs it.

    The environment goes to the child as its environment, never on a command
    line. A helper process, not a worker: no session, no group, short.
    """
    env = build_env('worker', MODE_ALLOWLIST, environ, {}, None)
    results = []
    two_user = environ.get('FLEET_HELPER_NARROWED') == HELPER_TWO_USER
    commands = preflight_commands(environ)
    for argv in commands:
        label = ' '.join([os.path.basename(argv[0])] + argv[1:])
        binary = shutil.which(argv[0], path=env.get('PATH'))
        if not binary:
            results.append((label, 'not-found'))
            continue
        if two_user and argv is commands[-1]:
            results.append((label, 'not-run'))
            continue
        try:
            done = subprocess.run(
                [binary] + argv[1:], env=env, timeout=timeout,
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL, check=False)
            results.append((label, 'ok' if done.returncode == 0 else 'failed'))
        except subprocess.TimeoutExpired:
            results.append((label, 'failed'))
        except OSError:
            results.append((label, 'not-found'))
    return results


def _main(argv):
    """`check`: MODE|<mode>|<valid>, REFUSED|<name>, INVALID|<count>, then
    one KEEP|<name> per name of this environment a worker would get in
    allowlist mode. Names only. `regen`: rewrite the script-settings list.
    """
    if argv[1:2] == ['check']:
        mode, valid = read_mode(os.environ)
        print(f'MODE|{mode}|{1 if valid else 0}')
        _allowed, refused, invalid = read_operator(os.environ)
        for name in refused:
            print(f'REFUSED|{name}')
        print(f'INVALID|{invalid}')
        env = build_env('worker', MODE_ALLOWLIST, os.environ, {}, None)
        for name in sorted(env):
            if _NAME_RE.match(name):
                print(f'KEEP|{name}')
        return 0
    if argv[1:2] == ['preflight']:
        # One PREFLIGHT|<command>|<ok|failed|not-found|not-run> line per command.
        for label, result in preflight(os.environ):
            print(f'PREFLIGHT|{label}|{result}')
        return 0
    if argv[1:2] == ['regen']:
        repo_root = _PLUGIN_DIR.parent
        SETTINGS_FILE.write_text(render_settings_file(repo_root))
        print(f'wrote {SETTINGS_FILE.relative_to(repo_root)}')
        return 0
    print('usage: worker_env.py check | preflight | regen', file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(_main(sys.argv))
