"""`FLEET_SCRIPT_ROOT`, the whole control side at once: with the setting set
nothing of the pipeline is read from outside the root.

The layout, all in one scratch folder:

  inst/fleet-controller   a copy of this plugin (no tests), with NO pipeline
                          plugin beside it: the layout of an installed plugin
  root                    built by the copy's own
                          `bin/fleet-script-root-build.sh` from this
                          checkout's pipeline: the real scripts, unchanged
  home                    a tripwire. `~/.claude/skills` holds a file for
                          every file of the root: each script notes its own
                          name in the mark file and fails, each other file is
                          not what its name says. `~/.claude/plugins` holds
                          an install record that names a pipeline folder made
                          the same way.

The driver is a second Python process started from the copy, with a cleared
environment, `HOME` = the tripwire and `curl`/`gh` replaced by programs that
fail. It runs, with the real scripts of the root:

  - fleetd's start-up gate, the dispatch table, the agent file and the
    Playwright definition lookups;
  - every helper of `supervisor.py` (`test_script_root_supervisor.py`'s
    list): the detection scan, an epic dispatch dry run, an epic stop, the
    notices, the orphan reconcile, the merge poll, the score export, the
    verify-retry event;
  - a `flow.sh` trigger through `orchestration.run_flow_trigger` (manifest,
    outbox event and exit-time drain), the entry gate, the hold question and
    `detect-resume.sh`;
  - `fleet_notify_gate_held` with a pipeline log (the hold-question path of
    fleet-controller's own notifier).

Three ways a read of the tripwire shows:

  1. a script that ran or was sourced left a mark and failed;
  2. `jq`, `cat`, `grep`, `awk`, `sed`, `head`, `tail`, `cut`, `sort`, `wc`,
     `cp`, `find` and `ls` are replaced by programs that note each argument
     that is a path under the tripwire home, then run the real tool;
  3. a file whose content was read has a new access time (every tripwire
     file starts with an access time years back). This needs a file system
     that updates access times; a canary file is read first and the check is
     skipped, visibly, when its time does not move (a `noatime` mount).

So on a `noatime` mount a data file read by a shell built-in (`read <file`,
`$(<file)`) or by a tool not in the list of 2 is not seen. A Python read of a
tripwire data file is seen when its content matters: no tripwire file parses
as what its name says.

The same driver with the setting unset is the control: there the tripwire
must fire, or the test would prove nothing.

NOT covered here, and so not claimed:

  - a test for existence (`[ -f ]`, `stat`) is not a read and is not seen;
    a folder listing is not seen (only files are checked);
  - fleetd's shared-scripts check (`lib_sync`) and the env check, which read
    the home folder and the install record by design: the driver runs with
    `TICKET_LIB_SYNC_CHECK=off` and `FLEET_STARTUP_ENV_CHECK=false`;
  - `control_state`'s read of the installed pipeline's version
    (`FLEET_CONTROL_STATE_DIR` is not set here);
  - a worker: none is spawned, and a worker runs the home copy by design;
  - the main loop (`run_observe`), the HTTP routes, the pusher's pass over a
    real tracker, and every path that needs a tracker or GitHub answer:
    `curl` and `gh` fail at once, so each helper runs its first steps only;
  - phase dispatch of a whole ticket;
  - tools found through `PATH`, `BASH_ENV`, hooks (out of scope by design).

Not a protection: fleetd and its workers are one Linux user. This shows
which folder is read, not who can write it.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
_PIPELINE = _PLUGIN_ROOT.parent / 'ticket-auto-pipeline'
SETTING = 'FLEET_SCRIPT_ROOT'
_OLD = 978307200  # 2001-01-01, the access time every tripwire file starts at

_POISON_SH = '''#!/bin/bash
printf '%s\\n' '{label}:{rel}' >> '{mark}'
echo "tripwire: {label}:{rel} was run or sourced" >&2
return 97 2>/dev/null || exit 97
'''

_LOG = '''2026-12-10T10:00:00Z|META|schema|info|1
2026-12-10T10:00:01Z|META|title|info|Hermetic test ticket
2026-12-10T10:00:02Z|META|autonomy|info|semi-auto
2026-12-10T10:00:03Z|META|complexity|info|complex
2026-12-10T10:00:04Z|META|complexity-axes|info|{"class":"complex","sweep":2,"blast":3,"axes":[{"name":"multi-service","weight":2},{"name":"blast-radius","weight":3}],"source":"blast-escalation"}
2026-12-10T10:00:05Z|GATE|gate|waiting|entry gate
2026-12-10T10:00:06Z|GATE|gate|fail|held: complex ticket
'''

_LOG_RUNNING = '''2026-12-10T10:00:00Z|META|schema|info|1
2026-12-10T10:00:01Z|META|title|info|Hermetic test ticket two
2026-12-10T10:00:02Z|IMPLEMENT|implement|waiting|agent spawned
'''

# Notes each argument that is a path under the tripwire, then runs the tool.
_TOOL_SHIM = r'''#!/bin/bash
for a in "$@"; do
  case "$a" in
    "@HOME@"/*) printf '%s\n' "tool:@TOOL@:${a#"@HOME@"/}" >> '@MARK@' ;;
  esac
done
exec '@REAL@' "$@"
'''
_TOOLS = ('jq', 'cat', 'grep', 'awk', 'sed', 'head', 'tail', 'cut', 'sort',
          'wc', 'cp', 'find', 'ls')

_DRIVER = r'''
import contextlib, io, json, os, subprocess, sys, traceback
from pathlib import Path
from unittest import mock

copy, state, log, ws = (Path(a) for a in sys.argv[1:5])
sys.path.insert(0, str(copy))
from fleetd import __main__ as main_mod
from fleetd import gate_hold, helper, orchestration, phase_dispatch
from fleetd import supervisor as sup_mod

lib = str(copy / 'lib')
st = str(state)
out = {'module': str(Path(sup_mod.__file__).resolve())}


def sup():
    return sup_mod.Supervisor(state_dir=st, pidfile=str(state / 'fleetd.pid'),
                              fleet_lib_dir=lib, spawn_enabled=False)


def gate():
    err = io.StringIO()
    code = None
    with contextlib.redirect_stderr(err):
        try:
            main_mod.script_root_gate()
        except SystemExit as exc:
            code = exc.code
    return {'exit': code, 'stderr': err.getvalue()}


def lookups():
    table = phase_dispatch.dispatch_table_path()
    agent = phase_dispatch._agent_md_path(
        'ticket-auto-pipeline:ticket-implement-agent')
    mcp = sup_mod._playwright_mcp_config_path()
    return {
        'table': str(table), 'steps': len(json.loads(Path(table).read_text())
                                          .get('steps') or []),
        'agent': str(agent), 'agent_head': agent.read_text()[:3],
        'mcp': str(mcp),
        'mcp_servers': sorted(json.loads(mcp.read_text())
                              .get('mcpServers') or {}),
        'lib': str(helper.script_lib_dir()),
        'flow': str(phase_dispatch.ticket_flow_script()),
        'detect_resume': str(phase_dispatch.detect_resume_script_path()),
    }


def flow_trigger():
    ctx = {'tid': 'TST-1', 'LOG_FILE': str(log), 'FLEET_STATE_DIR': st,
           'cwd': str(ws)}
    ctx['env'] = orchestration.build_item_env(ctx)
    ctx['secret_env'] = orchestration.secret_env()
    result = orchestration.run_flow_trigger(
        {'kind': 'flow_trigger', 'trigger': 'needs-info'}, ctx)
    return {'status': result.status, 'detail': result.detail,
            'rc': result.exit_code}


def detect_resume():
    script = phase_dispatch.detect_resume_script_path()
    proc = helper.run_helper(
        'detect-resume', ['bash', str(script), 'TST-1'],
        env=helper.helper_env(dict(os.environ, LOG_FILE=str(log))),
        cwd=str(ws), capture_output=True, text=True, timeout=60)
    return {'rc': proc.returncode, 'stdout': proc.stdout[-1500:],
            'stderr': proc.stderr[-500:]}


def notifier():
    text = ('source "$1/fleet-notify.sh" && fleet_notify_gate_held TST-1 '
            '"$2" "" "complex ticket" hold-1 "$3"')
    proc = subprocess.run(['bash', '-c', text, '_', lib, st, str(log)],
                          capture_output=True, text=True, timeout=60)
    return {'rc': proc.returncode, 'stdout': proc.stdout[-1500:],
            'stderr': proc.stderr[-1500:]}


def score_export():
    return sup()._score_export_sweep()


sites = {
    'start gate': gate,
    'lookups': lookups,
    'predicted confidence':
        lambda: sup_mod._read_confidence_predicted('TST-1', lib),
    'detection scan':
        lambda: sup_mod.DetectionCycle(fleet_lib_dir=lib).run(str(log.parent)),
    'worker notice': lambda: sup_mod._notify_worker_event(
        lib, st, 'TST-1', 'crashed', 'exit 3'),
    'gate-stop notice': lambda: sup_mod._notify_gate_stop(
        lib, st, 'TST-1', 'EXEC_NO_ARTIFACT', 'no plan'),
    'verify-retry event':
        lambda: sup_mod._emit_verify_failed_retrying('TST-1', 1, 3),
    'hold notice': lambda: sup_mod._notify_hold(lib, st, 'TST-1', 'created'),
    'gate-held notice': lambda: sup_mod._notify_gate_held(
        lib, st, 'TST-1', 'hold-1', 'complex ticket'),
    'orphan reconcile': lambda: sup().reconcile_orphaned_tickets(),
    'version notice':
        lambda: sup()._notify_version_drift('1.0.0 runs, 1.1.0 installed'),
    'epic dispatch': lambda: sup().dispatch_epic('TST-100', dry_run=True),
    'epic stop': lambda: sup().stop_epic('TST-100', 'test'),
    'merge poll': lambda: sup()._merge_poll_sweep(),
    'score export': score_export,
    'hold question':
        lambda: gate_hold.hold_question('TST-1', 'complex-ticket', str(log)),
    'entry gate': lambda: repr(gate_hold.run_entry_gate('TST-1')),
    'detect resume': detect_resume,
    'flow trigger': flow_trigger,
    'notifier hold question': notifier,
}
for name, call in sites.items():
    try:
        with mock.patch.object(sup_mod, 'FLEET_INSTANCE_ID', 'default'):
            value = call()
        out[name] = {'ok': True, 'value': value}
    except Exception:
        out[name] = {'ok': False, 'error': traceback.format_exc()[-1500:]}
json.dump(out, sys.stdout, default=repr)
'''


def _poison(source, target, label, mark):
    """A file in `target` for every file of `source`: a script that notes
    its name and fails, or text that is not what the name says."""
    for path in sorted(source.rglob('*')):
        if not path.is_file() or path.is_symlink():
            continue
        rel = path.relative_to(source)
        out = target / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        if path.suffix == '.sh':
            out.write_text(_POISON_SH.format(label=label, rel=rel.as_posix(),
                                             mark=mark))
            out.chmod(0o755)
        elif path.name == 'plugin.json':
            out.write_text(json.dumps({'name': 'ticket-auto-pipeline',
                                       'version': '999.0.0'}))
        else:
            out.write_text('tripwire: not the file its name says\n')


def _age(top):
    """Every file under `top` gets an access time years back."""
    files = [p for p in top.rglob('*') if p.is_file() and not p.is_symlink()]
    for path in files:
        os.utime(path, (_OLD, path.stat().st_mtime))
    return files


@unittest.skipUnless(_PIPELINE.is_dir(), 'no ticket-auto-pipeline checkout')
@unittest.skipUnless(shutil.which('jq'), 'jq is not installed')
class Hermetic(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix='script-root-hermetic-')
        cls.addClassCleanup(cls._tmp.cleanup)
        tmp = cls.tmp = Path(cls._tmp.name).resolve()
        cls.mark = tmp / 'mark'
        cls.mark.write_text('')

        # The installed fleet-controller: no pipeline plugin beside it.
        cls.copy = tmp / 'inst' / 'fleet-controller'
        shutil.copytree(
            _PLUGIN_ROOT, cls.copy,
            ignore=shutil.ignore_patterns('tests', '__pycache__', 'docs',
                                          '.pytest_cache'))
        assert not (cls.copy.parent / 'ticket-auto-pipeline').exists()

        # The root, built by the copy's own script.
        cls.root = tmp / 'root'
        build = subprocess.run(
            ['bash', str(cls.copy / 'bin' / 'fleet-script-root-build.sh'),
             '--from', str(_PIPELINE), str(cls.root)],
            env={'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                 'HOME': str(tmp / 'buildhome'), 'LANG': 'C',
                 'TICKET_TMP_DIR': str(tmp / 'scratch')},
            capture_output=True, text=True, timeout=120)
        if build.returncode != 0:
            raise AssertionError(f'the build script failed: {build.stderr}')

        # The tripwire home.
        cls.home = tmp / 'home'
        cls.skills = cls.home / '.claude' / 'skills'
        _poison(cls.root, cls.skills, 'home', cls.mark)
        cls.installed = (cls.home / '.claude' / 'plugins' / 'cache' / 'mkt'
                         / 'ticket-auto-pipeline' / '999.0.0')
        for part in ('lib', 'skills', 'hooks', 'agents', 'mcp',
                     '.claude-plugin'):
            _poison(_PIPELINE / part, cls.installed / part, 'install',
                    cls.mark)
        # fleet-controller's fleet-config.sh under its new and old name, at
        # the two home places fence-check.sh and spawn-helper.sh look in
        # when they do not run from the root.
        cls.fleet_home = []
        for top in ('skills', 'plugins'):
            for name in ('fleet-config.sh', 'config.sh'):
                rel = Path('fleet-controller') / 'lib' / name
                out = cls.home / '.claude' / top / rel
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_text(_POISON_SH.format(
                    label='home-' + top, rel=rel.as_posix(), mark=cls.mark))
                out.chmod(0o755)
                cls.fleet_home.append(out)
        cls.record = cls.home / '.claude' / 'plugins' / 'installed_plugins.json'
        cls.record.write_text(json.dumps({'version': 2, 'plugins': {
            'ticket-auto-pipeline@mkt': [{
                'installPath': str(cls.installed), 'version': '999.0.0',
                'lastUpdated': '2026-12-10T00:00:00Z'}]}}))

        # Tools that would leave the machine fail at once.
        cls.bin = tmp / 'bin'
        cls.bin.mkdir()
        for tool in ('curl', 'gh'):
            (cls.bin / tool).write_text('#!/bin/sh\nexit 7\n')
            (cls.bin / tool).chmod(0o755)

        for tool in _TOOLS:
            real = shutil.which(tool)
            if not real:
                continue
            (cls.bin / tool).write_text(
                _TOOL_SHIM.replace('@HOME@', str(cls.home))
                .replace('@TOOL@', tool).replace('@MARK@', str(cls.mark))
                .replace('@REAL@', real))
            (cls.bin / tool).chmod(0o755)

        cls.atime_seen = cls._atime_works(tmp)
        cls.set = cls._run('set', {SETTING: str(cls.root)})
        cls.unset = cls._run('unset', {})

    @staticmethod
    def _atime_works(tmp):
        canary = tmp / 'canary'
        canary.write_text('x\n')
        os.utime(canary, (_OLD, canary.stat().st_mtime))
        canary.read_text()
        return canary.stat().st_atime > _OLD + 1

    @classmethod
    def _run(cls, name, names):
        """One driver run in its own state, log and repos folders. Returns
        {'sites', 'marks', 'read', 'dirs'}."""
        base = cls.tmp / name
        state, logs, repos, ws = (base / 'state', base / 'logs',
                                  base / 'repos', base / 'ws')
        for folder in (state, logs, ws):
            folder.mkdir(parents=True)
        log = logs / 'TST-1-pipeline.log'
        log.write_text(_LOG)
        (logs / 'TST-2-pipeline.log').write_text(_LOG_RUNNING)
        # A ticket and an epic that lists it, written by the pipeline's own
        # writer (set-up may use the checkout; the driver may not).
        subprocess.run(
            ['bash', '-c',
             'source "$1/lib/manifest-write.sh" && '
             'write_ticket_manifest TST-1 TST-100 feature && '
             'write_ticket_manifest TST-2 TST-100 feature && '
             'write_epic_manifest TST-100 "" per-ticket "" '
             '\'["TST-1","TST-2"]\' && stamp_epic_dispatch TST-100',
             '_', str(_PIPELINE)],
            env={'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                 'HOME': str(cls.tmp / 'buildhome'), 'REPOS_ROOT': str(repos),
                 'LANG': 'C'},
            capture_output=True, text=True, timeout=60)
        cls.mark.write_text('')
        files = _age(cls.home)
        env = {'PATH': f'{cls.bin}:' + os.environ.get('PATH', '/usr/bin:/bin'),
               'HOME': str(cls.home), 'LANG': 'C',
               'REPOS_ROOT': str(repos), 'FLEET_STATE_DIR': str(state),
               'FLEET_PIPELINE_LOG_DIR': str(logs),
               'FLEETD_WORKSPACE': str(ws),
               'TICKET_TMP_DIR': str(base / 'scratch'),
               'FLEETD_HELPER_STRICT': '1', 'TICKET_LIB_SYNC_CHECK': 'off',
               'FLEET_STARTUP_ENV_CHECK': 'false',
               'PYTHONDONTWRITEBYTECODE': '1'}
        env.update(names)
        proc = subprocess.run(
            [sys.executable, '-c', _DRIVER, str(cls.copy), str(state),
             str(log), str(ws)],
            env=env, cwd=str(ws), capture_output=True, text=True, timeout=900)
        try:
            sites = json.loads(proc.stdout)
        except ValueError:
            raise AssertionError(
                f'the driver printed no result ({name}): rc={proc.returncode}'
                f'\n{proc.stdout[-2000:]}\n{proc.stderr[-4000:]}')
        read = sorted(str(p.relative_to(cls.home)) for p in files
                      if p.stat().st_atime > _OLD + 1)
        return {'sites': sites, 'stderr': proc.stderr,
                'marks': list(dict.fromkeys(
                    cls.mark.read_text().splitlines())),
                'read': read, 'state': state, 'logs': logs, 'repos': repos}

    # ── The run is the copy's, and every part of it did real work ─────────

    def test_the_driver_ran_the_copy_with_no_pipeline_beside_it(self):
        for run in (self.set, self.unset):
            self.assertEqual(run['sites']['module'],
                             str(self.copy / 'fleetd' / 'supervisor.py'))
        self.assertFalse((self.copy.parent / 'ticket-auto-pipeline').exists())
        self.assertFalse((self.copy / 'lib' / 'tests').exists())

    def test_set_no_site_raised(self):
        for name, result in self.set['sites'].items():
            if name == 'module':
                continue
            with self.subTest(site=name):
                self.assertTrue(result['ok'], result.get('error'))

    def value(self, site):
        result = self.set['sites'][site]
        self.assertTrue(result['ok'], result.get('error'))
        return result['value']

    def test_set_fleetd_starts_on_the_built_root(self):
        gate = self.value('start gate')
        self.assertIsNone(gate['exit'], gate['stderr'])
        # The scratch folder is a temporary folder: the one warning, and no
        # "incomplete" notice.
        self.assertEqual(len(gate['stderr'].splitlines()), 1, gate['stderr'])
        self.assertIn('a worker could change', gate['stderr'])
        self.assertNotIn('incomplete', gate['stderr'])

    def test_set_fleetds_own_lookups_answer_inside_the_root(self):
        found = self.value('lookups')
        root = str(self.root)
        for key in ('table', 'agent', 'mcp', 'lib', 'flow', 'detect_resume'):
            with self.subTest(key=key):
                self.assertTrue(found[key].startswith(root + '/'), found[key])
        self.assertGreater(found['steps'], 5)
        self.assertEqual(found['agent_head'], '---')
        self.assertEqual(found['mcp_servers'], ['playwright'])

    def test_set_the_detection_scan_saw_both_tickets_and_the_epic(self):
        scan = self.value('detection scan')
        rows = {row['tid']: row for row in scan['pipelines']}
        self.assertEqual(sorted(rows), ['TST-1', 'TST-2'])
        self.assertEqual(rows['TST-1']['phase'], 'GATE')
        self.assertEqual(rows['TST-2']['phase'], 'IMPLEMENT')
        self.assertIn('zombie', rows['TST-2']['anomalies'])
        # A fleet-wide engine read the epic's manifest and its children's
        # readiness through the root's manifest and DoR libraries.
        wide = {row['name']: row['findings'] for row in scan['fleet_wide']}
        self.assertIn('TST-100', wide['detect_initiative_dispatch'])

    def test_set_the_dispatch_dry_run_read_the_epic(self):
        result = self.value('epic dispatch')
        self.assertEqual(result['gate_stop'], '', result)
        self.assertRegex(
            result['message'],
            r'^\[DRY-RUN\] would resume 0 \| blocked 0 \| not_ready 2 \| '
            r'would enqueue 0 ticket\(s\) for TST-100$')

    def test_the_tool_tripwire_itself_works(self):
        before = self.mark.read_text()
        target = self.skills / 'ticket-flow' / 'workflow.json'
        subprocess.run([str(self.bin / 'cat'), str(target)],
                       capture_output=True, timeout=10)
        try:
            self.assertIn('tool:cat:.claude/skills/ticket-flow/workflow.json',
                          self.mark.read_text())
        finally:
            self.mark.write_text(before)

    def test_set_the_hold_question_is_the_real_scripts_answer(self):
        self.assertEqual(
            self.value('hold question'),
            'Complex because of: multi-service (2), blast-radius (3).')
        notice = self.value('notifier hold question')
        self.assertEqual(notice['rc'], 0, notice)
        self.assertIn(
            'Complex because of: multi-service (2), blast-radius (3).',
            notice['stdout'] + notice['stderr'])

    def test_set_the_flow_trigger_wrote_the_manifest_and_one_event(self):
        result = self.value('flow trigger')
        self.assertEqual((result['status'], result['rc']), ('ok', 0), result)
        manifests = list(self.set['repos'].rglob('TST-1/planner/manifest.json'))
        self.assertEqual(len(manifests), 1)
        manifest = json.loads(manifests[0].read_text())
        self.assertIn('needs-info', manifest.get('flags') or [])
        self.assertGreaterEqual(manifest.get('rev') or 0, 1)
        outbox = self.set['logs'] / 'TST-1-outbox.jsonl'
        events = [json.loads(line)['event']
                  for line in outbox.read_text().splitlines()]
        # The verify-retry helper's event, then the trigger's own.
        self.assertIn('verify-failed-retrying', events)
        self.assertEqual(len(events), 2, events)

    def test_set_detect_resume_and_the_entry_gate_ran(self):
        resume = self.value('detect resume')
        self.assertEqual(resume['rc'], 0, resume)
        self.assertIn('RESUME_STEP', resume['stdout'])
        self.assertNotIn('tripwire', resume['stderr'])
        self.assertNotIn('UNAVAILABLE', self.value('entry gate').upper())

    # ── Nothing of the pipeline is read from outside the root ─────────────

    def test_set_no_script_of_the_tripwire_ran(self):
        # No script mark (`home:`, `install:`) and no tool mark (`tool:`).
        self.assertEqual(self.set['marks'], [])
        for name, result in self.set['sites'].items():
            self.assertNotIn('tripwire', json.dumps(result), name)
        self.assertNotIn('tripwire', self.set['stderr'])

    def test_set_no_file_of_the_tripwire_was_read(self):
        if not self.atime_seen:
            self.skipTest('this file system does not update access times: '
                          'a read of a tripwire data file cannot be seen')
        self.assertEqual(self.set['read'], [])

    def test_set_the_home_folder_was_not_written(self):
        files = {str(p.relative_to(self.home))
                 for p in self.home.rglob('*') if p.is_file()}
        expected = {str(p.relative_to(self.home))
                    for top in (self.skills, self.installed)
                    for p in top.rglob('*') if p.is_file()}
        expected.add(str(self.record.relative_to(self.home)))
        expected.update(str(p.relative_to(self.home))
                        for p in self.fleet_home)
        self.assertEqual(sorted(files - expected), [])

    def test_unset_the_tripwire_fires(self):
        """The control. In this layout (no pipeline beside fleet-controller)
        an unset fleetd reads the home folder, so marks must appear; if they
        did not, the checks above would show nothing."""
        home = [m for m in self.unset['marks'] if m.startswith('home:')]
        self.assertGreater(len(home), 10, self.unset['marks'])
        for name in ('home:lib/log-dir.sh', 'home:lib/hold-question.sh',
                     'home:lib/flow-run.sh', 'home:lib/gate-check.sh',
                     'home:ticket-detect-resume/detect-resume.sh'):
            self.assertIn(name, home)
        # And the work the set run did is not done: the scripts are not
        # the real ones.
        sites = self.unset['sites']
        self.assertEqual(sites['hold question']['value'], '')
        self.assertEqual(sites['flow trigger']['value']['status'],
                         'unavailable')
        self.assertFalse(sites['lookups']['ok'])
        if self.atime_seen:
            self.assertIn('.claude/skills/lib/log-dir.sh', self.unset['read'])


if __name__ == '__main__':
    unittest.main()
