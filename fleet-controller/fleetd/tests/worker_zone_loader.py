#!/usr/bin/env python3
"""
The block that loads lib/worker-zone.sh, as every script that calls a `wz_…`
function carries it (two-user-split, slice P3b).

    python3 fleet-controller/fleetd/tests/worker_zone_loader.py          check
    python3 fleet-controller/fleetd/tests/worker_zone_loader.py --write  fix

The block cannot be a file of its own: it says what to do when the file is
not there. It is therefore rendered here and held equal by
test_worker_zone_loader.py. A script gets a stand-in for each function it
calls, and no other.
"""
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
LIBRARY = 'worker-zone.sh'
START = '# >>> worker-zone loader (worker_zone_loader.py --write)'
END = '# <<< worker-zone loader'

#: A stand-in is the plain command, refused when there is a deployment file.
STAND_INS = {
    'append': '''wz_append() { _wz_absent "$1" && printf '%s\\n' "$2" >>"$1"; }''',
    'append_own':
        '''wz_append_own() { _wz_absent "$1" && printf '%s\\n' "$2" >>"$1"; }''',
    'put': '''wz_put() { _wz_absent "$1" && printf '%s\\n' "$2" '''
           '''>"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }''',
    'new': '''wz_new() { _wz_absent "$1" && '''
           '''(set -o noclobber && printf '%s\\n' "$2" >"$1"); }''',
    # The callers use it in a two-user deployment only.
    'put_stdin': 'wz_put_stdin() { _wz_absent "$1" && return 1; }',
    'stop': 'wz_stop() { _wz_absent "$1" && touch "$1"; }',
    'ensure': 'wz_ensure() { _wz_absent "$1" && touch "$1"; }',
    'mkdir': 'wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }',
    'rm': 'wz_rm() { _wz_absent "$1" && rm -f "$@"; }',
    'copy': 'wz_copy() { _wz_absent "$2" && cp -f "$1" "$2"; }',
    'open': '''wz_open() { _WZ_PATH="$2" && _wz_absent "$2" || '''
            '''{ _WZ_PATH=/dev/null/refused && return 1; }; }''',
    'close': 'wz_close() { _WZ_PATH=""; }',
    'view': '''wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || '''
            '''{ _WZ_PATH=/dev/null/refused && return 1; }; }''',
    'view_scan': 'wz_view_scan() { :; }',
    'view_end': 'wz_view_end() { :; }',
    'on': 'wz_on() { ! _wz_absent 2>/dev/null; }',
    # Strict: without the library nobody can read what the file says.
    'managed': 'wz_managed() { ! _wz_absent 2>/dev/null; }',
    'control_uid': 'wz_control_uid() { return 1; }',
    # Used in a two-user deployment only; 127 is "not started".
    'spawner': 'wz_spawner() { return 127; }',
}
#: Scripts with no block: they get the functions through the named library,
#: whose block therefore has their stand-ins too.
THROUGH = {
    'ticket-auto-pipeline/lib/gate-reconcile-prep.sh':
        'ticket-auto-pipeline/lib/ticket-dir.sh',
    'ticket-auto-pipeline/lib/gate-reconcile-finish.sh':
        'ticket-auto-pipeline/lib/ticket-dir.sh',
    'ticket-auto-pipeline/lib/manifest-backfill.sh':
        'ticket-auto-pipeline/lib/manifest-write.sh',
    'ticket-auto-pipeline/skills/ticket-flow/flow.sh':
        'ticket-auto-pipeline/lib/manifest-write.sh',
    'ticket-auto-pipeline/lib/board-drivers/linear.sh':
        'ticket-auto-pipeline/lib/heartbeat.sh',
    'ticket-auto-pipeline/lib/board-drivers/recorder.sh':
        'ticket-auto-pipeline/lib/record.sh',
    'ticket-auto-pipeline/skills/ticket-detect-resume/detect-resume.sh':
        'ticket-auto-pipeline/lib/heartbeat.sh',
    'ticket-auto-pipeline/skills/ticket-flow/outbox-drain.sh':
        'ticket-auto-pipeline/lib/heartbeat.sh',
    'ticket-auto-pipeline/skills/ticket-approve/approve.sh':
        'ticket-auto-pipeline/lib/manifest-write.sh',
    'ticket-auto-pipeline/skills/ticket-cancel/cancel.sh':
        'ticket-auto-pipeline/lib/manifest-write.sh',
    # Loads log-dir.sh lazily, only when a generated tickets file may be
    # there (workspace-claude-md).
    'ticket-auto-pipeline/lib/claude-md-field.sh':
        'ticket-auto-pipeline/lib/log-dir.sh',
}
CALL = re.compile(r'\bwz_(' + '|'.join(sorted(STAND_INS, key=len,
                                              reverse=True)) + r')\b')
BLOCK = re.compile(re.escape(START) + r'\n.*?' + re.escape(END) + r'\n',
                   re.S)


def without_block(source):
    """`source` with the block's lines empty, so line numbers stay."""
    return BLOCK.sub(lambda m: '\n' * m.group(0).count('\n'), source)


def calls(source):
    code = '\n'.join(line for line in without_block(source).splitlines()
                     if not line.lstrip().startswith('#'))
    return set(CALL.findall(code))


def render(names):
    stand_ins = '\n'.join('    ' + STAND_INS[name]
                          for name in STAND_INS if name in names)
    return f'''{START}
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${{BASH_SOURCE[0]:-${{CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}}/.}}"
  case "$_wz_dir" in */*) _wz_dir="${{_wz_dir%/*}}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${{_wz_dir}}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${{_wz_dir}}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {{
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${{1:-}}" >&2
      return 1
    }}
{stand_ins}
  fi
  unset _wz_dir
fi
{END}
'''


def scripts(repo=REPO):
    """{path: source} of each script that calls a function or has a block."""
    found = {}
    for plugin in ('ticket-auto-pipeline', 'fleet-controller'):
        for path in sorted((repo / plugin).rglob('*.sh')):
            if 'tests' in path.parts or path.name == LIBRARY:
                continue
            source = path.read_text()
            if START in source or calls(source):
                found[str(path.relative_to(repo))] = source
    return found


def expected(found):
    """{path: the block it must carry}."""
    needs = {name: calls(source) for name, source in found.items()}
    for name, library in THROUGH.items():
        needs.setdefault(library, set()).update(needs.pop(name, set()))
    return {name: render(names) for name, names in needs.items()}


def findings(repo=REPO):
    found = scripts(repo)
    blocks = expected(found)
    out = []
    for name, source in found.items():
        held = BLOCK.findall(source)
        if name in THROUGH:
            if held:
                out.append(f'{name}: has a block, and THROUGH names it')
        elif held != [blocks[name]]:
            out.append(f'{name}: {"no" if not held else "not the rendered"} '
                       f'worker-zone loader block')
    return out


def write(repo=REPO):
    for name, block in expected(scripts(repo)).items():
        path = repo / name
        source = path.read_text()
        if START not in source:
            print(f'{name}: put the line "{START}" and the line "{END}" '
                  f'where the block belongs', file=sys.stderr)
            continue
        new = BLOCK.sub(lambda _m: block, source)
        if new != source:
            path.write_text(new)
            print(name)


if __name__ == '__main__':
    if sys.argv[1:] == ['--write']:
        write()
    told = findings()
    print('\n'.join(told))
    sys.exit(1 if told else 0)
