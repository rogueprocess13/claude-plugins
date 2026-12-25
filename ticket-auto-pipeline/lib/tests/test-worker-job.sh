#!/usr/bin/env bash
# test-worker-job.sh — control's git with two Linux users (two-user-split,
# slice P6): lib/worker-job.sh, the two-user branch of lib/control-git.sh and
# the scripts that use it.
#
# Control runs a copy of lib/ whose deployment path points into the sandbox.
# The stub for bin/spawner-run takes the real arguments, holds each job to
# the rows of docs/worker-jobs.tsv, and runs it with a second copy of lib/
# that has no deployment file, as the worker's process has none of control's.
# One Linux user runs all of it. Repositories and remotes are real.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-worker-job.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LIB="$(cd "$HERE/.." && pwd -P)"
command -v python3 >/dev/null 2>&1 || {
  echo "skip: python3 not found"
  exit 0
}
PASS=0
FAIL=0
ok() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1))
  else
    echo "  FAIL $1: expected '$2', got '$3'"
    FAIL=$((FAIL + 1))
  fi
}
has() { # <what> <part> <text>
  local got="$3"
  [[ "$3" != *"$2"* ]] || got=yes
  ok "$1" yes "$got"
}

TOP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TOP"' EXIT
exec </dev/null
export HOME="$TOP/home" GIT_CONFIG_NOSYSTEM=1
unset CLAUDE_SKILLS_LIB FLEET_SCRIPT_ROOT GIT_DIR GIT_WORK_TREE FLEET_DRY_RUN REPOS_ROOT
mkdir -p "$HOME" "$TOP/etc" "$TOP/fc/fleetd" "$TOP/fc/bin" "$TOP/control" "$TOP/worker"
printf '[user]\n\tname = T\n\temail = t@example.invalid\n[init]\n\tdefaultBranch = main\n' >"$HOME/.gitconfig"
cp -R "$LIB" "$TOP/control/lib"
cp -R "$LIB" "$TOP/worker/lib"
sed -i "s|^_WZ_DEPLOYMENT=.*|_WZ_DEPLOYMENT=$TOP/etc/deployment.json|" "$TOP/control/lib/worker-zone.sh"
sed -i "s|^_WZ_DEPLOYMENT=.*|_WZ_DEPLOYMENT=$TOP/no-such-file|" "$TOP/worker/lib/worker-zone.sh"
printf '{"version": 1, "two_user": true, "managed": true, "worker_uid": 4242, "control_uid": %s, "workspace_gid": 1}\n' \
  "$(id -u)" >"$TOP/etc/deployment.json"
CL="$TOP/control/lib"
WL="$TOP/worker/lib"
: >"$TOP/fc/fleetd/zone_io.py"
export FLEET_ZONE_TOOL="$TOP/fc/fleetd/zone_io.py"

cat >"$TOP/fc/bin/spawner-run" <<PY
import json, os, re, subprocess, sys
TOP = '$TOP'
def text(name):
    try:
        return open(f'{TOP}/{name}').read()
    except OSError:
        return ''
args = sys.argv[1:]
mode = text('mode').strip()
if args[0] == 'workers':
    if mode == 'down':
        sys.exit(125)
    sys.stdout.write(text('workers'))
    sys.exit(0)
assert args[0] == 'job'
split = args.index('--')
opts, argv = args[1:split], args[split + 1:]
fd = int(opts[opts.index('--status-fd') + 1])
cwd = opts[opts.index('--cwd') + 1]
def status(result, kind='', code='', cut=0):
    os.write(fd, (f'SPAWNER_EXIT_TYPE={kind}\nSPAWNER_EXIT_CODE={code}\n'
                  f'SPAWNER_STDOUT_TRUNCATED={cut}\n'
                  f'SPAWNER_RESULT={result}\nSPAWNER_STATUS=end\n').encode())
with open(f'{TOP}/jobs', 'a') as f:
    f.write(cwd + ' ' + ' '.join(argv[2:]) + '\n')
rows = []
for line in text('rows.tsv').splitlines():
    if line and not line.startswith('#'):
        kind, path, spec = line.split('\t')
        assert (kind, path) == ('job', '/bin/bash')
        rows.append(json.loads(spec))
lib = re.escape(f'{TOP}/control/lib')
ok = argv[0] == '/bin/bash' and any(
    len(r) == len(argv) - 1 and all(
        re.fullmatch(p.replace('@LIB@', lib), a) for p, a in zip(r, argv[1:]))
    for r in rows)
if not ok or mode == 'refuse':
    sys.stderr.write('spawner-run: EXECUTABLE_REFUSED\n')
    status('not-run')
    sys.exit(125)
hit = re.search(text('when').strip() or '.', ' '.join(argv[2:]))
if mode == 'lost' and hit:         # never done, and no answer
    status('unknown')
    sys.exit(125)
if mode == 'dead' and hit:         # not even a status
    sys.exit(1)
if mode == 'nostart':              # as python3 or its file not there
    sys.exit(127)
argv[1] = argv[1].replace('/control/lib/', '/worker/lib/')
env = dict(os.environ, PATH='$PATH')
env.pop('GIT_TEST_ASSUME_DIFFERENT_OWNER', None)  # the worker owns it
got = subprocess.run(argv, cwd=cwd, stdin=subprocess.DEVNULL, env=env,
                     capture_output=True)
if mode == 'late' and hit:         # done, and the answer lost
    status('timed-out', 'signal', 9)
    sys.exit(137)
out = got.stdout[:32768]
if mode != 'output' or not hit:
    sys.stdout.buffer.write(out)
sys.stderr.buffer.write(got.stderr)
sys.stdout.flush()
status('output-lost' if mode == 'output' and hit else 'exited', 'exit',
       got.returncode, int(len(out) < len(got.stdout)))
sys.exit(got.returncode)
PY
cp "$LIB/../docs/worker-jobs.tsv" "$TOP/rows.tsv"

# mode <name> [job pattern]: how the stub answers the jobs that match.
mode() {
  echo "${1:-}" >"$TOP/mode"
  echo "${2:-}" >"$TOP/when"
  : >"$TOP/jobs"
}
# c <code>: run as control. Plain git is a stub that tells on a write.
mkdir -p "$TOP/bin"
REAL_GIT=$(command -v git)
cat >"$TOP/bin/git" <<SH
#!/bin/bash
printf '%s\n' "\$*" >>"$TOP/control-git"
printf '%s\n' "\${GIT_ALLOW_PROTOCOL-unset}" >>"$TOP/control-protocol"
exec "$REAL_GIT" "\$@"
SH
chmod +x "$TOP/bin/git"
c() {
  : >"$TOP/control-git"
  (cd "$TOP" && PATH="$TOP/bin:$PATH" timeout 120 bash -c 'L="$1"; source "$L/control-git.sh"; eval "$2"' _ "$CL" "$1") # trust-ok: the code is this test's own text
}
rc() {
  local r=0
  "$@" >/dev/null 2>&1 || r=$?
  echo "$r"
}
g() { git -C "$TOP/repo" "$@"; }
fresh() {
  rm -rf "$TOP/repo" "$TOP/origin.git"
  git init -q --bare "$TOP/origin.git"
  git init -q "$TOP/repo"
  (cd "$TOP/repo" && echo a >a && git add a && git commit -qm one &&
    git remote add origin "$TOP/origin.git" && git push -q origin main && git fetch -q origin) >/dev/null 2>&1
  mode ok
}

# ── the job script's own forms ──────────────────────────────────────────────
fresh
wj() { (cd "${DIR:-$TOP/repo}" && bash "$WL/worker-job.sh" "$@"); }
ok "check" "worker-job 1 $(id -u)" "$(wj check)"
while IFS= read -r line; do
  eval "set -- $line" # trust-ok: the lines below
  ok "refused: $line" 126 "$(rc wj "$@")"
done <<'L'

check x
shell
git
read
git status
git fetch
git fetch upstream
git fetch origin main
git fetch origin +a:b --quiet
git fetch origin --upload-pack=x --quiet
git fetch --upload-pack=x origin
git ls-remote origin --upload-pack=x
git ls-remote /tmp/x refs/heads/a
git branch -f main origin/main
git branch x main
git branch x origin/../y
git branch -D --all
git push --force origin main
git push origin +main
git push origin main:other
git push origin :main
git push /tmp/x main
git checkout -f
git checkout --orphan=x
git merge main
git merge -s origin/x
git worktree add /x y
git worktree remove /etc --force
git worktree remove /r/.ticket-auto/worktrees/../x --force
git worktree remove -f --force
git add -A -- .
git add -f -- src
git add -f -- openspec/changes/../../x
git commit -q --amend -- openspec/changes/a
git commit -q -m x -- src
git -c core.fsmonitor=x status
git config --global a.b c
read push
read status
read diff --ext-diff
rm-worktrees T-1
rm-worktrees ..
scrub /etc
L
mkdir -p "$TOP/ws/.ticket-auto/worktrees/T-1/r" "$TOP/ws/.ticket-auto/worktrees/T-2"
for bad in .. . "" a/b -rf; do
  ok "rm-worktrees '$bad'" 126 "$(DIR="$TOP/ws/.ticket-auto/worktrees" rc wj rm-worktrees "$bad")"
done
ok "rm-worktrees" 0 "$(DIR="$TOP/ws/.ticket-auto/worktrees" rc wj rm-worktrees T-1)"
ok "only that one" T-2 "$(ls "$TOP/ws/.ticket-auto/worktrees")"
ok "control's process is refused" 126 "$(cd "$TOP/repo" && rc bash "$CL/worker-job.sh" check)"
ok "a read keeps control_git's refusal of a filter" 125 "$(
  g config filter.x.clean cat
  rc wj read status --porcelain
)"

# A checkout names a branch, never a file: a name that is a tracked path and
# no branch is not restored from the index.
fresh
(cd "$TOP/repo" && mkdir epic && echo kept >epic/x && git add epic/x && git commit -qm path &&
  git branch -q side && git push -q origin side:far) >/dev/null 2>&1
echo edited >"$TOP/repo/epic/x"
ok "checkout of a path that is no branch: git's refusal" 128 "$(rc wj git checkout epic/x)"
ok "and the file's change is kept" edited "$(cat "$TOP/repo/epic/x")"
ok "checkout of a branch" "0 side" "$(rc wj git checkout side) $(g rev-parse --abbrev-ref HEAD)"
g fetch -q origin
ok "checkout of a branch only the remote has" "0 far" "$(rc wj git checkout far) $(g rev-parse --abbrev-ref HEAD)"
ok "the change is still kept" edited "$(cat "$TOP/repo/epic/x")"

# ── control_git_legacy and control_git ──────────────────────────────────────
fresh
R="$TOP/repo"
ok "fetch" 0 "$(rc c "control_git_legacy -C '$R' fetch origin")"
ok "control starts no git for it" "" "$(cat "$TOP/control-git")"
ok "the job runs in the repository" "$R git fetch origin" "$(cat "$TOP/jobs")"
ok "git's own exit code" 128 "$(rc c "control_git_legacy -C '$R' merge --abort")"
ok "a form off the list is not run" 125 "$(rc c "control_git_legacy -C '$R' push --force origin main")"
ok "and no plain git is" "" "$(cat "$TOP/control-git")"
ok "a folder that is not there" 125 "$(rc c "control_git_legacy -C '$TOP/none' fetch origin")"
echo b >>"$R/a"
ok "status is the worker's" " M a" "$(c "control_git '$R' status --porcelain")"
ok "diff is the worker's" 1 "$(rc c "control_git '$R' diff --quiet -- a")"
ok "no git as control" "" "$(cat "$TOP/control-git")"
: >"$TOP/control-protocol"
ok "another read runs as control" "$(g rev-parse HEAD)" "$(c "control_git '$R' rev-parse HEAD")"
has "with this folder as the one safe directory" "-c safe.directory=$R " "$(cat "$TOP/control-git")"
ok "and one random name as transport" yes "$([[ "$(cat "$TOP/control-protocol")" =~ ^[0-9a-f]{32}$ ]] && echo yes)"
c "control_git '$R' rev-parse HEAD" >/dev/null
ok "another one each time" 2 "$(sort -u "$TOP/control-protocol" | wc -l | tr -d ' ')"
mkdir -p "$R/sub/deep"
c "control_git '$R/sub/deep' rev-parse HEAD" >/dev/null
has "the top folder, from below it" "-c safe.directory=$R " "$(cat "$TOP/control-git")"
(cd "$TOP" && PATH="$TOP/bin:$PATH" bash -c 'source "$1/control-git.sh"; : >"$3"; control_git "$2" rev-parse HEAD' _ "$WL" "$R" "$TOP/control-git") >/dev/null
ok "one user: none is passed" 0 "$(grep -c safe.directory "$TOP/control-git")"
ok "one user: plain git" "-C $R fetch origin" "$(
  : >"$TOP/control-git"
  (cd "$TOP" && PATH="$TOP/bin:$PATH" bash -c 'source "$1/control-git.sh"; control_git_legacy -C "$2" fetch origin' _ "$WL" "$R") >/dev/null 2>&1
  cat "$TOP/control-git"
)"

# A cut read is not read; a cut write keeps its answer.
(cd "$R" && for i in $(seq 1 900); do : >"a-long-name-of-an-untracked-file-number-$i"; done)
ok "a cut answer: nothing, and 125" "125 " "$(
  out=$(c "control_git '$R' status --porcelain" 2>/dev/null)
  echo "$? $out"
)"
(cd "$R" && rm -f a-long-*)
mode output
ok "a read whose output is lost" 125 "$(rc c "control_git '$R' status --porcelain")"
ok "a write whose output is lost keeps its code" 0 "$(rc c "control_git_legacy -C '$R' fetch origin")"
mode refuse
ok "a refused read" 125 "$(rc c "control_git '$R' status --porcelain")"
ok "a refused write" 125 "$(rc c "control_git_legacy -C '$R' fetch origin")"

# A repository of the worker's that wants a program run as control: a missing
# object of a partial clone, and a remote for each name git can be told.
# Without git's own guard, so that the transport list is tested alone.
fresh
cp -R "$CL" "$TOP/control/lib-lazy"
sed -i 's/ GIT_NO_LAZY_FETCH=1//' "$TOP/control/lib-lazy/control-git.sh"
ok "git's own guard is out" 0 "$(grep -c 'GIT_NO_LAZY_FETCH=' "$TOP/control/lib-lazy/control-git.sh")"
printf '#!/bin/bash\n: >"%s/hit"\n' "$TOP" >"$TOP/tell"
chmod +x "$TOP/tell"
g config core.repositoryFormatVersion 1
g config extensions.partialClone evil
g config remote.evil.promisor true
g config protocol.allow always
for p in none ext file foo; do
  g config "protocol.$p.allow" always
  g config "alias.remote-$p" "!$TOP/tell"
done
printf '[alias]\n\tremote- = !%s/tell\n' "$TOP" >>"$R/.git/config"
missing=1111111111111111111111111111111111111111
lazy() { # <library folder>: RAN when the repository's program ran
  rm -f "$TOP/hit"
  CL="$1" c "control_git '$R' cat-file -e $missing" >/dev/null 2>&1
  [ -e "$TOP/hit" ] && echo RAN || echo no
}
for url in none::x "ext::$TOP/tell" ::x foo::x vcs=none vcs=; do
  g config --unset remote.evil.vcs
  case "$url" in
  vcs=*) g config remote.evil.vcs "${url#vcs=}" && g config remote.evil.url x ;;
  *) g config remote.evil.url "$url" ;;
  esac
  rm -f "$TOP/hit"
  GIT_NO_LAZY_FETCH=0 g cat-file -e "$missing" >/dev/null 2>&1
  ok "$url: plain git runs it" yes "$([ -e "$TOP/hit" ] && echo yes)"
  ok "$url: control's read does not" no "$(lazy "$TOP/control/lib-lazy")"
done
g config remote.evil.url none::x
g config --unset remote.evil.vcs
cp -R "$TOP/control/lib-lazy" "$TOP/control/lib-norandom"
sed -i 's|/dev/urandom 2>|/dev/null 2>|' "$TOP/control/lib-norandom/control-git.sh"
ok "no random name: not read" 125 "$(CL="$TOP/control/lib-norandom" rc c "control_git '$R' rev-parse HEAD")"

# A git folder itself, in a repository of another user.
fresh
mkdir -p "$R/.git/modules"
git clone -q --bare "$R" "$R/.git/modules/sub" 2>/dev/null
g worktree add -q "$TOP/app" -b app 2>/dev/null
export GIT_TEST_ASSUME_DIFFERENT_OWNER=1
ok "another user's repository: plain git refuses" 128 "$(rc g rev-parse HEAD)"
for d in "$R" "$R/.git" "$R/.git/modules/sub" "$R/.git/worktrees/app" "$TOP/app"; do
  ok "read: ${d#"$TOP/"}" 0 "$(rc c "control_git '$d' rev-parse HEAD")"
done
unset GIT_TEST_ASSUME_DIFFERENT_OWNER
g worktree remove --force "$TOP/app"

# ── a write that is not known ───────────────────────────────────────────────
once() { ok "$1: asked once" 1 "$(grep -c "$2" "$TOP/jobs")"; }
fresh
for how in lost dead late; do
  want=125
  [ "$how" != late ] || want=0
  while IFS='~' read -r form pattern; do
    mode ok
    g checkout -q main 2>/dev/null
    g branch -qD gone new 2>/dev/null
    g branch -q gone
    g branch -qf feat
    (cd "$R" && git checkout -q feat && git reset -q --hard main && git commit -q --allow-empty -m "$how $form" && git checkout -q main)
    git -C "$TOP/origin.git" update-ref -d refs/heads/feat 2>/dev/null
    mode "$how" "^git $pattern"
    ok "$how: $form" "$want" "$(rc c "control_git_legacy -C '$R' $form")"
    once "$how: $form" "$pattern"
  done <<'L'
push origin feat~push
branch new origin/main~branch
branch -D gone~branch
checkout feat~checkout
L
done
mode late '^git fetch'
ok "a fetch shows nothing: not known" 125 "$(rc c "control_git_legacy -C '$R' fetch origin")"
mode late '^git'
ok "a push whose look-up is not known either" 125 "$(rc c "control_git_legacy -C '$R' push origin feat")"

# spawner-run that cannot start at all: not run, and nothing is looked up.
mode nostart
: >"$TOP/control-git"
out=$(c "control_git_legacy -C '$R' push origin feat" 2>&1)
ok "spawner-run does not start" 125 "$?"
has "that is said" "push: not run: bin/spawner-run" "$out"
ok "no look-up" "1 0" "$(wc -l <"$TOP/jobs" | tr -d ' ') $(wc -l <"$TOP/control-git" | tr -d ' ')"
mv "$TOP/fc/bin/spawner-run" "$TOP/fc/bin/away"
out=$(c "control_git_legacy -C '$R' push origin feat" 2>&1)
ok "spawner-run is not there" 125 "$?"
has "that is said too" "push: not run: bin/spawner-run" "$out"
ok "and no look-up" "" "$(cat "$TOP/control-git")"
mv "$TOP/fc/bin/away" "$TOP/fc/bin/spawner-run"
mode late '^git fetch'
limits=$(c 'echo $((CONTROL_GIT_JOB_LIMIT + _CONTROL_GIT_LOOKUP_LIMIT))')
ok "a push and its look-up fit in a helper's 300 seconds" yes "$([ "$limits" -le 240 ] && echo yes)"

# ── the scripts ─────────────────────────────────────────────────────────────
cat >"$TOP/epic.sh" <<'SH'
source "$1/planned-ticket-check.sh"
source "$1/branch-directive-check.sh"
source "$1/epic-branch.sh"
_get_epic_description() {
  printf '## Branch Directive\n\n**Schema-Version:** 1\n**Branch:** epic/e-1\n**Base:** main\n**Merge Policy:** manual\n**Sync Policy:** rebase-on-base-change\n**Created:** 2026-01-01T00:00:00Z\n'
}
"$2" E-1 "$3"
SH
epic() { (cd "$TOP" && PATH="$TOP/bin:$PATH" bash "$TOP/epic.sh" "$CL" "$1" "$R"); }
fresh
: >"$TOP/control-git"
out=$(epic ensure_epic_branch 2>&1)
has "an epic branch is made and pushed" "created and pushed 'epic/e-1'" "$out"
ok "on the remote" "$(g rev-parse main)" "$(git -C "$TOP/origin.git" rev-parse refs/heads/epic/e-1)"
(cd "$R" && echo n >n && git add n && git commit -qm two && git push -q origin main) >/dev/null 2>&1
has "and synced" "synced 'epic/e-1'" "$(epic epic_branch_sync 2>&1)"
ok "the remote has the base" "$(g rev-parse epic/e-1)" "$(git -C "$TOP/origin.git" rev-parse refs/heads/epic/e-1)"
ok "back on the first branch" main "$(g rev-parse --abbrev-ref HEAD)"
ok "control only read" "" "$(sed -E 's/.*safe.directory=[^ ]* //' "$TOP/control-git" | grep -E '(^| )(push|fetch|branch|checkout|merge|status|diff)( |$)')"
(cd "$R" && echo n2 >n && git commit -qam three && git push -q origin main) >/dev/null 2>&1
mode lost '^git merge origin'
out=$(epic epic_branch_sync 2>&1)
has "a merge that is not known is not called a conflict" "merge not confirmed" "$out"
ok "and nothing is pushed" 0 "$(grep -c 'git push' "$TOP/jobs")"

mode ok
export REPOS_ROOT="$TOP/ws"
WT="$TOP/ws/.ticket-auto/worktrees/T-9"
mkdir -p "$WT"
g worktree add -q "$WT/repo" -b t9 >/dev/null 2>&1
echo secret >"$WT/left"
(cd "$TOP" && GIT_TEST_ASSUME_DIFFERENT_OWNER=1 PATH="$TOP/bin:$PATH" bash -c 'source "$1/worktree.sh"; release_worktree T-9' _ "$CL") 2>&1
ok "a ticket's worktrees are removed" no "$([ -e "$WT" ] && echo yes || echo no)"
ok "by the worker" 1 "$(grep -c 'worktrees rm-worktrees T-9$' "$TOP/jobs")"
ok "and forgotten" 1 "$(g worktree list | wc -l | tr -d ' ')"
unset REPOS_ROOT

W="$TOP/ws"
git init -q "$W"
mkdir -p "$W/openspec/changes/t-1-x" "$W/.playwright-mcp"
echo p >"$W/openspec/changes/t-1-x/proposal.md"
out=$(cd "$W" && PATH="$TOP/bin:$PATH" bash "$CL/openspec-tracking-check.sh" commit openspec/changes/t-1-x T-1 2>&1)
has "a plan is committed" "OPENSPEC_COMMIT_STATUS=committed" "$out"
ok "with its message" "docs(T-1): commit openspec change for durability" "$(git -C "$W" log -1 --format=%s)"

echo '- textbox "Password" [ref=f1]: hunter22' >"$W/.playwright-mcp/a.yml"
ok "snapshots are scrubbed" "PLAYWRIGHT_SCRUB files=1 redacted=1" "$(cd "$W" && bash "$CL/playwright-scrub.sh" 2>/dev/null)"
ok "the password is gone" 0 "$(grep -c hunter22 "$W/.playwright-mcp/a.yml")"
mode refuse
ok "no job: that is said" "PLAYWRIGHT_SCRUB files=0 redacted=0 not-run" "$(cd "$W" && bash "$CL/playwright-scrub.sh" 2>/dev/null)"

# ── who is alive: ticket-cancel and ticket-detect-resume ────────────────────
fn() { sed -n "/^$2() {/,/^}/p" "$LIB/../skills/$1"; }
alive() { # <script> <function> <call>
  (cd "$TOP" && bash -c 'source "$1/worker-zone.sh"; TICKET_ID=T-1 LOG_DIR="" TICKET_CANCEL_PGREP=false _DR_LOG_DIR=/nowhere; pgrep() { return 1; }; eval "$2"; if '"$3"' >/dev/null; then echo alive; else echo gone; fi' _ "${L:-$CL}" "$(
    fn "$1" "$2"
    fn "$1" _proc_ancestry
  )") # trust-ok: functions of this repository
}
for who in "ticket-cancel/cancel.sh _tc_worker_alive _tc_worker_alive" \
  "ticket-detect-resume/detect-resume.sh _ticket_worker_alive _ticket_worker_alive§T-1"; do
  read -r script name call <<<"$who"
  call="${call/§/ }"
  mode ok
  echo "T-1 h1 99999999 3" >"$TOP/workers"
  ok "$name: a phase worker the spawner holds" alive "$(alive "$script" "$name" "$call")"
  : >"$TOP/workers"
  ok "$name: none held" gone "$(alive "$script" "$name" "$call")"
  mode down
  ok "$name: no answer is never gone" alive "$(alive "$script" "$name" "$call" 2>/dev/null)"
  ok "$name: one user asks no spawner" gone "$(L="$WL" alive "$script" "$name" "$call")"
done

# ── an agent's zsh ──────────────────────────────────────────────────────────
if command -v zsh >/dev/null 2>&1; then
  fresh
  z() { (cd "$TOP" && CLAUDE_SKILLS_LIB="$1" timeout 60 zsh -f -c 'source "$1/control-git.sh"; eval "$2"' _ "$1" "$2"); } # trust-ok: this test's own text
  for l in "$WL" "$CL"; do
    ok "zsh: fetch (${l#"$TOP/"})" 0 "$(rc z "$l" "control_git_legacy -C '$R' fetch origin")"
    ok "zsh: status (${l#"$TOP/"})" "0 " "$(
      out=$(z "$l" "control_git '$R' status --porcelain" 2>/dev/null)
      echo "$? $out"
    )"
  done
else
  echo "  note: zsh not installed; its form is not run"
fi

echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
