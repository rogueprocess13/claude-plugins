#!/usr/bin/env bash
# test-control-git.sh — lib/control-git.sh (control-trust-audit, slice S8).
#
# Real repositories, no stub for the answers:
#   A. Each wrapped form prints the same stdout, stderr and exit status as a
#      plain `git -C <repo> ...` on an ordinary repository, a linked worktree,
#      a detached head, an empty repository and a missing one. The user's
#      global settings still apply (a url.*.insteadOf rewrite is printed).
#   B. Planted in the repository's own settings: a file-monitor program, a
#      hook, a pager, an external diff program, a textconv filter and a
#      replace ref. Each one runs (or changes the answer) with plain git and
#      does not through the wrapper. An inherited GIT_DIR or GIT_EXTERNAL_DIFF
#      does not steer a wrapped call.
#   C. Every command off the list is refused: exit 126, one stderr line, git
#      is not started.
#   D. No safe.directory is granted with one user. control_git_legacy is `git "$@"`: same
#      arguments, no added setting.
#   F. The repository's own clean or process filter refuses a working-tree
#      read; every other program a setting can name does not run.
#   G. A working-tree read runs against a private copy of the index: the
#      answer is plain git's, the repository's index is not written, the copy
#      is removed.
#   H. The time limit.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-control-git.sh

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${TEST_DIR}/.." && pwd)"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# The planted programs read stdin; never let one wait on the caller's.
exec </dev/null

# A closed world: this test's own global settings, no system settings, and
# none of the names a caller's shell may carry.
export HOME="$TMP/home"
mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1
unset XDG_CONFIG_HOME GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_EXTERNAL_DIFF \
  GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND GIT_PAGER PAGER GIT_CONFIG_GLOBAL \
  GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_NO_REPLACE_OBJECTS GIT_OPTIONAL_LOCKS GIT_NO_LAZY_FETCH \
  GIT_CONFIG GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_ATTR_SOURCE
cat >"$HOME/.gitconfig" <<'EOF'
[user]
	name = Test
	email = test@example.invalid
[init]
	defaultBranch = main
[url "https://rewritten.example.invalid/"]
	insteadOf = short:
EOF

# shellcheck source=../control-git.sh
source "$LIB_DIR/control-git.sh"

# ── Fixtures ────────────────────────────────────────────────────────────────
R="$TMP/repo"
git init -q "$R"
(
  cd "$R" || exit 1
  echo one >a.txt
  echo bin >b.dat
  echo '*.log' >.gitignore
  git add -A
  git commit -q -m one
  git checkout -q -b feat/x
  echo two >>a.txt
  echo new >c.txt
  git add -A
  git commit -q -m two
  git checkout -q main
  git remote add origin short:acme/widgets.git
  echo junk >ignored.log
  echo stray >untracked.txt
  git worktree add -q "$TMP/wt" feat/x
) >/dev/null 2>&1
D="$TMP/detached"
git clone -q "$R" "$D" >/dev/null 2>&1
git -C "$D" checkout -q --detach HEAD >/dev/null 2>&1
E="$TMP/empty"
git init -q "$E"
M="$TMP/missing"

# ── A. Same answer as plain git ─────────────────────────────────────────────
echo "A. same stdout, stderr and exit status as plain git"

_same() {
  local repo="$1" po pe prc wo we wrc
  shift
  po=$(git -C "$repo" "$@" 2>"$TMP/pe")
  prc=$?
  pe=$(cat "$TMP/pe")
  wo=$(control_git "$repo" "$@" 2>"$TMP/we")
  wrc=$?
  we=$(cat "$TMP/we")
  if [ "$po" = "$wo" ] && [ "$prc" = "$wrc" ] && [ "$pe" = "$we" ]; then
    return 0
  fi
  echo "    plain rc=$prc out=[$po] err=[$pe]" >&2
  echo "    wrapped rc=$wrc out=[$wo] err=[$we]" >&2
  return 1
}

# One line per form a control-run script uses. `|` separates arguments.
FORMS=(
  'rev-parse|--git-dir'
  'rev-parse|--is-bare-repository'
  'rev-parse|--is-inside-work-tree'
  'rev-parse|--show-toplevel'
  'rev-parse|--git-common-dir'
  'rev-parse|--abbrev-ref|HEAD'
  'rev-parse|HEAD'
  'rev-parse|feat/x'
  'rev-parse|--verify|main'
  'rev-parse|--verify|--quiet|refs/heads/main'
  'rev-parse|--verify|--quiet|refs/remotes/origin/main'
  'rev-parse|--verify|-q|feat/x^{commit}'
  'rev-parse|--verify|no-such-branch'
  'rev-list|--count|main..feat/x'
  'merge-base|main|feat/x'
  'merge-base|--is-ancestor|main|feat/x'
  'merge-base|--is-ancestor|feat/x|main'
  'cat-file|-e|HEAD'
  'cat-file|-e|0000000000000000000000000000000000000001'
  'cat-file|-t|HEAD'
  'diff|--name-only|main...feat/x'
  'diff|--name-only|main|feat/x|--|*.txt'
  'diff|--no-renames|--name-only|main|feat/x'
  'diff|--quiet'
  'diff|--quiet|--|a.txt'
  'diff|--cached|--quiet|--|.'
  'remote|get-url|origin'
  'remote|get-url|nope'
  'status|--porcelain'
  'status|--porcelain|--ignored|--|.'
  'ls-files'
  'ls-files|--|*.txt'
  'ls-files|--others|--ignored|--exclude-standard'
  'check-ref-format|--branch|feat/x'
  'check-ref-format|--branch|bad..name'
  'config|--get|remote.origin.url'
  'config|--get|no.such.name'
)

for label in ordinary worktree detached empty missing; do
  case "$label" in
  ordinary) repo="$R" ;;
  worktree) repo="$TMP/wt" ;;
  detached) repo="$D" ;;
  empty) repo="$E" ;;
  missing) repo="$M" ;;
  esac
  bad=0
  for form in "${FORMS[@]}"; do
    IFS='|' read -r -a argv <<<"$form"
    if ! _same "$repo" "${argv[@]}"; then
      bad=$((bad + 1))
      echo "    differs ($label): ${argv[*]}" >&2
    fi
  done
  if [ "$bad" -eq 0 ]; then
    pass "$label repository: ${#FORMS[@]} forms equal"
  else
    fail "$label repository" "$bad form(s) differ"
  fi
done

# A dirty tracked file: diff --quiet says 1 both ways.
echo dirty >>"$R/a.txt"
if _same "$R" diff --quiet && _same "$R" diff --name-only && _same "$R" status --porcelain; then
  pass "a modified tracked file: diff --quiet, diff --name-only and status equal"
else
  fail "modified file" "answers differ"
fi
git -C "$R" checkout -q -- a.txt

# The user's global settings are kept: the rewrite is printed.
url=$(control_git "$R" remote get-url origin)
if [ "$url" = "https://rewritten.example.invalid/acme/widgets.git" ]; then
  pass "remote get-url keeps the user's global url rewrite"
else
  fail "global settings" "got '$url'"
fi

# An empty repo path behaves as plain `git -C ""` does (no change of folder).
if (cd "$R" && _same "" rev-parse --show-toplevel); then
  pass "an empty repository argument reads the current folder, as plain git"
else
  fail "empty repo argument" "differs"
fi

# ── B. Planted programs do not run through the wrapper ─────────────────────
echo "B. planted settings"

P="$TMP/planted"
git clone -q "$R" "$P" >/dev/null 2>&1
git -C "$P" checkout -q -b feat/x origin/feat/x >/dev/null 2>&1
git -C "$P" checkout -q main >/dev/null 2>&1
MARK="$TMP/marks"
mkdir -p "$MARK" "$TMP/bin"
_plant() {
  # _plant <name> : a program that leaves a marker, then acts as `cat`.
  cat >"$TMP/bin/$1" <<EOF
#!/usr/bin/env bash
: >"$MARK/$1"
exec cat
EOF
  chmod +x "$TMP/bin/$1"
}
_marked() { [ -e "$MARK/$1" ]; }
_clear() { rm -f "$MARK"/*; }

# 1. File-monitor program.
_plant fsmonitor
git -C "$P" config core.fsmonitor "$TMP/bin/fsmonitor"
_clear
git -C "$P" status --porcelain >/dev/null 2>&1
if _marked fsmonitor; then
  pass "plain git status runs the planted file-monitor program"
else
  fail "file-monitor plant" "plain git did not run it; the check below proves nothing"
fi
_clear
control_git "$P" status --porcelain >/dev/null 2>&1
control_git "$P" diff --quiet >/dev/null 2>&1
control_git "$P" diff --name-only >/dev/null 2>&1
control_git "$P" ls-files >/dev/null 2>&1
if _marked fsmonitor; then
  fail "file-monitor program" "ran through control_git"
else
  pass "control_git status, diff and ls-files do not run the file-monitor program"
fi
git -C "$P" config --unset core.fsmonitor

# 2. Hook. post-index-change runs when a command rewrites the index; a plain
# status does that after a tracked file's timestamp moved.
mkdir -p "$TMP/hooks"
cat >"$TMP/hooks/post-index-change" <<EOF
#!/usr/bin/env bash
: >"$MARK/hook"
EOF
chmod +x "$TMP/hooks/post-index-change"
git -C "$P" config core.hooksPath "$TMP/hooks"
_clear
touch -d '2001-01-01 00:00:00' "$P/a.txt"
idx_before=$(sha256sum <"$P/.git/index")
control_git "$P" status --porcelain >/dev/null 2>&1
control_git "$P" diff --quiet >/dev/null 2>&1
control_git "$P" diff --name-only >/dev/null 2>&1
if _marked hook; then
  fail "hook" "post-index-change ran through control_git"
else
  pass "control_git status and diff do not run the planted hook"
fi
# Plain `diff` rewrites the index after a file's timestamp moved; the wrapper
# must not (its refresh lands in a private copy, see G).
if [ "$(sha256sum <"$P/.git/index")" = "$idx_before" ]; then
  pass "control_git status and diff leave the index file unchanged"
else
  fail "index file" "rewritten by a wrapped read"
fi
git -C "$P" status --porcelain >/dev/null 2>&1
if _marked hook; then
  pass "plain git status runs the planted hook on the same repository"
else
  fail "hook plant" "plain git did not run it; the check above proves nothing"
fi
git -C "$P" config --unset core.hooksPath

# 3. External diff program and textconv filter.
_plant extdiff
_plant textconv
git -C "$P" config diff.external "$TMP/bin/extdiff"
git -C "$P" config diff.tc.textconv "$TMP/bin/textconv"
echo '*.dat diff=tc' >"$P/.gitattributes"
echo more >>"$P/a.txt"
echo more >>"$P/b.dat"
_clear
git -C "$P" diff >/dev/null 2>&1
if _marked extdiff; then
  pass "plain git diff runs the planted external diff program"
else
  fail "external diff plant" "plain git did not run it"
fi
git -C "$P" config --unset diff.external
_clear
git -C "$P" diff >/dev/null 2>&1
if _marked textconv; then
  pass "plain git diff runs the planted textconv filter"
else
  fail "textconv plant" "plain git did not run it"
fi
git -C "$P" config --unset diff.tc.textconv
git -C "$P" config diff.external "$TMP/bin/extdiff"
_clear
out=$(control_git "$P" diff --name-only 2>/dev/null | sort | tr '\n' ' ')
control_git "$P" diff --quiet >/dev/null 2>&1
qrc=$?
GIT_EXTERNAL_DIFF="$TMP/bin/extdiff" control_git "$P" diff --quiet >/dev/null 2>&1
if _marked extdiff || _marked textconv; then
  fail "external diff / textconv" "ran through control_git"
elif [ "$out" = "a.txt b.dat " ] && [ "$qrc" -eq 1 ]; then
  pass "control_git diff --name-only and --quiet do not run the external diff program and still answer"
else
  fail "control_git diff answer" "names='$out' quiet rc=$qrc"
fi
git -C "$P" config --unset diff.external
# The repository's own textconv program: no allowed form runs it, so a
# working-tree diff and a diff between two commits both answer.
git -C "$P" config diff.tc.textconv "$TMP/bin/textconv"
_clear
control_git "$P" diff --name-only >/dev/null 2>&1
trc=$?
two=$(control_git "$P" diff --name-only main feat/x -- 2>/dev/null | tr '\n' ' ')
if _marked textconv; then
  fail "textconv" "ran through control_git"
elif [ "$trc" -eq 0 ] && [ "$two" = "a.txt c.txt " ]; then
  pass "with a textconv program in the repository's settings: working-tree diff and two-commit diff answer, program not run"
else
  fail "textconv refusal" "tree rc=$trc two-commit='$two'"
fi
git -C "$P" config --unset diff.tc.textconv
git -C "$P" checkout -q -- a.txt b.dat
rm -f "$P/.gitattributes"

# 4. Replace ref: plain git answers from the replacement, the wrapper from
# the real object.
real=$(git -C "$P" rev-list --count feat/x)
git -C "$P" replace "$(git -C "$P" rev-parse feat/x)" "$(git -C "$P" rev-parse main)"
lied=$(git -C "$P" rev-list --count feat/x)
lied_dn=$(git -C "$P" diff --name-only main feat/x | tr '\n' ' ')
seen=$(control_git "$P" rev-list --count feat/x)
dn=$(control_git "$P" diff --name-only main feat/x -- | tr '\n' ' ')
if [ "$real" = "2" ] && [ "$lied" = "1" ] && [ -z "$lied_dn" ] && [ "$seen" = "2" ] && [ "$dn" = "a.txt c.txt " ]; then
  pass "a replace ref changes plain git's rev-list and diff answers and not control_git's"
else
  fail "replace ref" "real=$real plain=$lied plain-diff='$lied_dn' wrapped=$seen diff='$dn'"
fi
git -C "$P" replace -d "$(git -C "$P" rev-parse feat/x)" >/dev/null 2>&1

# 5. Pager. A pager starts only on a terminal, so this part needs python3's
# pty module; without it the argument check in D still holds.
_plant pager
git -C "$P" config core.pager "$TMP/bin/pager"
git -C "$P" config pager.status true
git -C "$P" config pager.rev-parse true
cat >"$TMP/pty-run.sh" <<EOF
#!/usr/bin/env bash
export HOME="$HOME" GIT_CONFIG_NOSYSTEM=1
source "$LIB_DIR/control-git.sh"
if [ "\$1" = plain ]; then
  git -C "$P" status --porcelain
else
  control_git "$P" status --porcelain
  control_git "$P" rev-parse HEAD
fi
EOF
_pty() {
  python3 - "$TMP/pty-run.sh" "$1" <<'PY' >/dev/null 2>&1
import pty, sys
pty.spawn(['bash', sys.argv[1], sys.argv[2]], lambda fd: __import__('os').read(fd, 65536))
PY
}
if command -v python3 >/dev/null 2>&1 && _clear && _pty plain && _marked pager; then
  pass "plain git status on a terminal runs the planted pager"
  _clear
  _pty wrapped
  if _marked pager; then
    fail "pager" "ran through control_git on a terminal"
  else
    pass "control_git on a terminal does not run the planted pager"
  fi
else
  echo "  SKIP pager on a terminal (no python3 pty, or the plant did not run)"
fi
git -C "$P" config --unset core.pager
git -C "$P" config --unset pager.status
git -C "$P" config --unset pager.rev-parse

# 6. An inherited GIT_DIR / GIT_WORK_TREE does not move a wrapped call to
# another repository.
want=$(git -C "$R" rev-parse HEAD)
got=$(GIT_DIR="$E/.git" GIT_WORK_TREE="$E" control_git "$R" rev-parse HEAD 2>/dev/null)
if [ "$got" = "$want" ]; then
  pass "an inherited GIT_DIR and GIT_WORK_TREE do not steer control_git"
else
  fail "inherited GIT_DIR" "got '$got'"
fi

# ── C. Refusals ─────────────────────────────────────────────────────────────
echo "C. refusals"

# A recording `git` first on PATH: it must never be started by a refusal.
REAL_GIT=$(command -v git)
mkdir -p "$TMP/stub"
cat >"$TMP/stub/git" <<EOF
#!/usr/bin/env bash
{
  printf 'argv:'
  printf ' [%s]' "\$@"
  printf '\n'
  printf 'env:'
  for n in GIT_NO_REPLACE_OBJECTS GIT_OPTIONAL_LOCKS GIT_TERMINAL_PROMPT GIT_PAGER GIT_NO_LAZY_FETCH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_EXTERNAL_DIFF GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_ATTR_SOURCE GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT; do
    if [ -n "\${!n+x}" ]; then printf ' %s=%s' "\$n" "\${!n}"; fi
  done
  printf '\n'
} >>"$TMP/stub/calls"
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$TMP/stub/git"

REFUSED=(
  'fetch|origin'
  'push|origin|main'
  'pull'
  'clone|x|y'
  'commit|-m|x'
  'add|-A'
  'checkout|main'
  'switch|main'
  'merge|main'
  'branch|-D|feat/x'
  'branch'
  'config|user.name'
  'config|user.name|x'
  'config|--get-all|remote.origin.url'
  'config|--get|remote.origin.url|extra'
  'config|--get|--global'
  'config|--get'
  'config|--unset|user.name'
  'config|--list'
  'config|--get|alias.x;y'
  'worktree|list'
  'worktree|prune'
  'remote'
  'remote|-v'
  'remote|set-url|origin|x'
  'remote|add|o2|x'
  'cat-file|-p|HEAD'
  'cat-file|--textconv|HEAD:b.dat'
  'cat-file|--filters|HEAD:b.dat'
  'cat-file|--batch'
  'cat-file|HEAD'
  'diff'
  'diff|main|feat/x'
  'diff|--name-only|--output=x'
  'diff|--output|x|--quiet'
  'diff|--name-only|--ext-diff'
  'diff|--quiet|--textconv'
  'diff|--no-index|--quiet|a|b'
  'diff|--|--name-only'
  'status'
  'status|-s'
  'status|--|--porcelain'
  'log|-1'
  'show|HEAD'
  'gc'
  'update-ref|refs/heads/x|HEAD'
  'for-each-ref'
  'show-ref'
  '-c|core.pager=x|status|--porcelain'
  '--exec-path=/tmp|rev-parse|HEAD'
  'ls-remote|origin'
  'submodule|update'
  'REV-PARSE|HEAD'
  'rev-parse|--output=@OUT@|HEAD'
  'rev-parse|HEAD|--output=@OUT@'
  'rev-parse|--format=%G?|HEAD'
  'rev-parse|HEAD|--format=%G?'
  'rev-parse|--no-such-option|HEAD'
  'rev-parse|HEAD|--no-such-option'
  'rev-list|--output=@OUT@|HEAD'
  'rev-list|HEAD|--output=@OUT@'
  'rev-list|--format=%G?|HEAD'
  'rev-list|HEAD|--format=%G?'
  'rev-list|--no-such-option|HEAD'
  'rev-list|HEAD|--no-such-option'
  'merge-base|--output=@OUT@|main|feat/x'
  'merge-base|main|feat/x|--output=@OUT@'
  'merge-base|--format=%G?|main|feat/x'
  'merge-base|main|feat/x|--format=%G?'
  'merge-base|--no-such-option|main|feat/x'
  'merge-base|main|feat/x|--no-such-option'
  'cat-file|--output=@OUT@|-e|HEAD'
  'cat-file|-e|HEAD|--output=@OUT@'
  'cat-file|--format=%G?|-e|HEAD'
  'cat-file|-e|HEAD|--format=%G?'
  'cat-file|--no-such-option|-e|HEAD'
  'cat-file|-e|HEAD|--no-such-option'
  'check-ref-format|--output=@OUT@|--branch|main'
  'check-ref-format|--branch|main|--output=@OUT@'
  'check-ref-format|--format=%G?|--branch|main'
  'check-ref-format|--branch|main|--format=%G?'
  'check-ref-format|--no-such-option|--branch|main'
  'check-ref-format|--branch|main|--no-such-option'
  'remote|--output=@OUT@|get-url|origin'
  'remote|get-url|origin|--output=@OUT@'
  'remote|--format=%G?|get-url|origin'
  'remote|get-url|origin|--format=%G?'
  'remote|--no-such-option|get-url|origin'
  'remote|get-url|origin|--no-such-option'
  'ls-files|--output=@OUT@'
  'ls-files|--format=%G?'
  'ls-files|--no-such-option'
  'diff|--output=@OUT@|--name-only'
  'diff|--name-only|--output=@OUT@'
  'diff|--format=%G?|--name-only'
  'diff|--name-only|--format=%G?'
  'diff|--no-such-option|--name-only'
  'diff|--name-only|--no-such-option'
  'status|--output=@OUT@|--porcelain'
  'status|--porcelain|--output=@OUT@'
  'status|--format=%G?|--porcelain'
  'status|--porcelain|--format=%G?'
  'status|--no-such-option|--porcelain'
  'status|--porcelain|--no-such-option'
  'config|--output=@OUT@|--get|user.name'
  'config|--get|user.name|--output=@OUT@'
  'config|--format=%G?|--get|user.name'
  'config|--get|user.name|--format=%G?'
  'config|--no-such-option|--get|user.name'
  'config|--get|user.name|--no-such-option'
  'rev-list|HEAD'
  'rev-list|--count|HEAD|--|a.txt'
  'rev-list|--count|--all'
  'rev-list|--max-count=1|HEAD'
  'rev-parse|--output-object-format=sha256|HEAD'
  'rev-parse|--default|x'
  'merge-base|--all|main|feat/x'
  'merge-base|main'
  'merge-base|--fork-point|main'
  'cat-file|-e|-t|HEAD'
  'cat-file|-e|-p'
  'check-ref-format|refs/heads/x'
  'check-ref-format|--normalize|refs/heads/x'
  'remote|get-url|--push|origin'
  'remote|get-url|--all|origin'
  'ls-files|-m'
  'ls-files|--eol'
  'ls-files|-d'
  'ls-files|a.txt'
  'ls-files|--recurse-submodules'
  'diff|--name-only|-O/x'
  'diff|--quiet|--ignore-submodules=none'
  'diff|--name-only|--src-prefix=x'
  'status|--porcelain|--ignore-submodules=none'
  'status|--porcelain|-uall'
  'status|--porcelain|a.txt'
  'status|--porcelain|--untracked-files=all'
  'diff|--name-only --quiet --cached'
  'diff|--quiet --cached'
  'diff|--name-only|--cached --no-renames'
  'diff| --quiet'
  'diff|--quiet '
  'status|--porcelain --ignored'
  'status|--porcelain|--ignored --untracked-files=no'
  'rev-parse|--verify -q|HEAD'
  'rev-parse|--quiet --abbrev-ref|HEAD'
  'ls-files|--others --ignored'
  'ls-files|--ignored --exclude-standard'
  'cat-file|-e -t|HEAD'
  'rev-list|--count --count|HEAD'
  'merge-base|--is-ancestor --is-ancestor|main|feat/x'
)
bad=0
: >"$TMP/stub/calls"
# A file an --output option would truncate: it must keep its content.
OUTF="$TMP/keep.txt"
echo keep >"$OUTF"
for form in "${REFUSED[@]}"; do
  form="${form//@OUT@/$OUTF}"
  IFS='|' read -r -a argv <<<"$form"
  err=$(PATH="$TMP/stub:$PATH" control_git "$P" "${argv[@]}" 2>&1 >/dev/null)
  rc=$?
  lines=$(printf '%s\n' "$err" | wc -l | tr -d ' ')
  case "$err" in
  "control_git: refused: "*) ok=1 ;;
  *) ok=0 ;;
  esac
  if [ "$rc" -ne 126 ] || [ "$ok" -ne 1 ] || [ "$lines" -ne 1 ]; then
    bad=$((bad + 1))
    echo "    not refused cleanly: ${argv[*]} (rc=$rc, err=[$err])" >&2
  fi
done
if [ "$(cat "$OUTF")" = keep ]; then
  pass "no refused form wrote the file an --output option names"
else
  fail "--output" "the file was changed"
fi
# Plain rev-list with --output does truncate it: the plant is real.
git -C "$P" rev-list --output="$OUTF" HEAD >/dev/null 2>&1
if [ ! -s "$OUTF" ] || [ "$(cat "$OUTF")" != keep ]; then
  pass "plain rev-list --output=<file> rewrites that file (what the wrapper refuses)"
else
  echo "  SKIP this git's rev-list ignores --output"
fi
# A word with a tab or a line break in it is no listed option either.
for word in $'--quiet\t--cached' $'--name-only\n--cached' $'--porcelain\t--ignored'; do
  case "$word" in
  --porcelain*) cmd=status ;;
  *) cmd=diff ;;
  esac
  PATH="$TMP/stub:$PATH" control_git "$P" "$cmd" "$word" >/dev/null 2>&1
  if [ "$?" -ne 126 ]; then
    bad=$((bad + 1))
    echo "    not refused: $cmd with a tab or line break inside an option word" >&2
  fi
done
if [ "$bad" -eq 0 ] && [ ! -s "$TMP/stub/calls" ]; then
  pass "${#REFUSED[@]} forms off the list (and an option word with a space, tab or line break in it): exit 126, one stderr line, git never started"
else
  fail "refusals" "$bad form(s) not refused; git calls: $(wc -l <"$TMP/stub/calls")"
fi

control_git "$P" >/dev/null 2>"$TMP/e"
rc=$?
control_git >/dev/null 2>>"$TMP/e"
rc2=$?
if [ "$rc" -eq 2 ] && [ "$rc2" -eq 2 ] && [ ! -s "$TMP/stub/calls" ] && grep -q 'usage' "$TMP/e"; then
  pass "too few arguments: usage, exit 2"
else
  fail "usage" "rc=$rc rc2=$rc2"
fi

# Under `set -eu` the wrapper and a refusal behave (no unbound name).
if out=$(
  set -eu
  control_git "$R" rev-parse --abbrev-ref HEAD
  control_git "$R" fetch 2>/dev/null || echo "refused=$?"
) && [ "$out" = "main
refused=126" ]; then
  pass "safe under set -eu"
else
  fail "set -eu" "got [$out]"
fi

# ── D. What the wrapper passes, and the legacy entry point ─────────────────
echo "D. arguments and environment"

: >"$TMP/stub/calls"
GIT_SSH=/x/ssh GIT_SSH_COMMAND='x' GIT_PROXY_COMMAND=/x/p GIT_EXTERNAL_DIFF=/x/d \
  GIT_COMMON_DIR=/x/c GIT_OBJECT_DIRECTORY=/x/o GIT_ALTERNATE_OBJECT_DIRECTORIES=/x/a GIT_NAMESPACE=x \
  GIT_ATTR_SOURCE=HEAD GIT_CONFIG=/x/cfg GIT_CONFIG_PARAMETERS="'core.pager=x'" \
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=x \
  GIT_INDEX_FILE=/x/i PATH="$TMP/stub:$PATH" control_git "$R" diff --name-only main feat/x -- >/dev/null 2>&1
want_argv="argv: [-c] [core.hooksPath=/dev/null] [-c] [core.fsmonitor=false] [-c] [core.pager=cat] [-c] [pager.diff=false] [--no-pager] [-C] [$R] [diff] [--no-ext-diff] [--no-textconv] [--name-only] [main] [feat/x] [--]"
want_env="env: GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat GIT_NO_LAZY_FETCH=1"
if [ "$(sed -n 1p "$TMP/stub/calls")" = "$want_argv" ] && [ "$(sed -n 2p "$TMP/stub/calls")" = "$want_env" ] &&
  [ "$(wc -l <"$TMP/stub/calls" | tr -d ' ')" -eq 2 ]; then
  pass "one git call with the fixed settings; none of 15 inherited names (ssh, proxy, external diff, index, object and settings names) reaches it"
else
  fail "arguments" "$(cat "$TMP/stub/calls")"
fi
# The numbered settings names stay in the environment; with no count git must
# not read them. Plain git does.
planted() {
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=test.planted GIT_CONFIG_VALUE_0=yes "$@" config --get test.planted 2>/dev/null || true
}
if [ "$(planted git -C "$R")" = yes ] && [ -z "$(planted control_git "$R")" ]; then
  pass "a setting planted through GIT_CONFIG_COUNT is not read"
else
  fail "GIT_CONFIG_COUNT" "plain [$(planted git -C "$R")] wrapper [$(planted control_git "$R")]"
fi
if grep -q 'safe\.directory' "$TMP/stub/calls"; then
  fail "safe.directory" "passed with one user"
else
  pass "no safe.directory is passed"
fi
# With two users it is one folder, never a pattern (test-worker-job.sh).
if grep -v '^ *#' "$LIB_DIR/control-git.sh" | grep -q 'safe\.directory=\*'; then
  fail "safe.directory" "a pattern is granted"
else
  pass "the wrapper never grants every folder"
fi

# git's own test switch: treat every repository as another user's. Plain git
# refuses; the wrapper must refuse the same way, not grant an exception.
po=$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git -C "$R" rev-parse HEAD 2>/dev/null)
prc=$?
wo=$(GIT_TEST_ASSUME_DIFFERENT_OWNER=1 control_git "$R" rev-parse HEAD 2>/dev/null)
wrc=$?
if [ "$prc" -ne 0 ]; then
  if [ "$wrc" -eq "$prc" ] && [ -z "$wo" ]; then
    pass "a repository owned by another user is refused by control_git exactly as by plain git"
  else
    fail "other owner" "plain rc=$prc, wrapped rc=$wrc out=[$wo]"
  fi
else
  echo "  SKIP other-owner refusal (this git has no GIT_TEST_ASSUME_DIFFERENT_OWNER; out=[$po])"
fi

: >"$TMP/stub/calls"
GIT_SSH_COMMAND='keep me' PATH="$TMP/stub:$PATH" control_git_legacy -C "$R" rev-parse --verify -q "feat/x^{commit}" >/dev/null 2>&1
rc=$?
PATH="$TMP/stub:$PATH" control_git_legacy -C "$R" rev-parse --verify -q nope >/dev/null 2>&1
rc2=$?
if [ "$(sed -n 1p "$TMP/stub/calls")" = "argv: [-C] [$R] [rev-parse] [--verify] [-q] [feat/x^{commit}]" ] &&
  [ "$(sed -n 2p "$TMP/stub/calls")" = "env: GIT_SSH_COMMAND=keep me" ] && [ "$rc" -eq 0 ] && [ "$rc2" -ne 0 ]; then
  pass "control_git_legacy is git \"\$@\": same arguments, nothing added to the environment, exit status passed on"
else
  fail "legacy" "rc=$rc rc2=$rc2 $(cat "$TMP/stub/calls")"
fi

# A working-tree read asks for the settings first, then for the place of the
# index, then runs the command against its own copy: three calls, in that
# order, the third with GIT_INDEX_FILE outside the repository.
: >"$TMP/stub/calls"
PATH="$TMP/stub:$PATH" control_git "$R" status --porcelain >/dev/null 2>&1
c1=$(sed -n 1p "$TMP/stub/calls")
c3=$(sed -n 3p "$TMP/stub/calls")
c5=$(sed -n 5p "$TMP/stub/calls")
c6=$(sed -n 6p "$TMP/stub/calls")
case "$c1|$c3|$c5" in
*"[-C] [$R] [config] [--show-scope] [--get-regexp] "*"|"*"[-C] [$R] [rev-parse] [--git-path] [index]|"*"[-c] [core.splitIndex=false] "*"[-C] [$R] [status] [--ignore-submodules=dirty] [--porcelain]")
  case "$c6" in
  *" GIT_INDEX_FILE=$R/"* | *" GIT_INDEX_FILE=/x/"*) fail "working-tree read calls" "the index named is the repository's own: $c6" ;;
  *" GIT_INDEX_FILE=/"*"/index"*)
    if [ "$(wc -l <"$TMP/stub/calls" | tr -d ' ')" -eq 6 ]; then
      pass "a working-tree read is three git calls: the settings read, the index lookup, then the command with its own copy of the index"
    else
      fail "working-tree read calls" "$(cat "$TMP/stub/calls")"
    fi
    ;;
  *) fail "working-tree read calls" "no private index: $c6" ;;
  esac
  ;;
*) fail "working-tree read calls" "$(cat "$TMP/stub/calls")" ;;
esac

# ── F. The repository's own filter, diff and merge programs ────────────────
echo "F. programs named by the repository's settings"

F="$TMP/drivers"
git clone -q "$R" "$F" >/dev/null 2>&1
git -C "$F" checkout -q -b feat/x origin/feat/x >/dev/null 2>&1
git -C "$F" checkout -q main >/dev/null 2>&1
# Forms the callers use that read the working tree, and forms that do not.
TREE_FORMS=(
  "status|--porcelain"
  "status|--porcelain|--untracked-files=no|--|.|:(exclude).gitnexus"
  "status|--porcelain|--ignored|--|."
  "diff|--quiet|--|."
  "diff|--name-only"
  "diff|--name-only|main"
  "diff|--name-only|main...feat/x"
  "diff|--name-only|main|feat/x"
)
FREE_FORMS=(
  "diff|--cached|--quiet|--|."
  "diff|--name-only|main...feat/x|--"
  "diff|--name-only|main..feat/x|--|*.txt"
  "diff|--name-only|main|feat/x|--|*.txt"
  "diff|--no-renames|--name-only|main|feat/x|--"
  "ls-files"
  "ls-files|--|."
  "ls-files|--others|--ignored|--exclude-standard"
  "rev-parse|HEAD"
  "rev-parse|--show-toplevel"
  "rev-list|--count|HEAD"
  "merge-base|main|feat/x"
  "cat-file|-t|HEAD"
  "cat-file|-e|HEAD:a.txt"
  "remote|get-url|origin"
  "config|--get|remote.origin.url"
  "check-ref-format|--branch|feat/x"
)
_run_forms() { # _run_forms <array name> : prints "<rc> <form>" per form
  local -n _forms="$1"
  local form
  for form in "${_forms[@]}"; do
    IFS='|' read -r -a argv <<<"$form"
    control_git "$F" "${argv[@]}" >/dev/null 2>&1
    echo "$? ${argv[*]}"
  done
}

# 1. With no program in the repository's settings every form is answered,
# and a filter the user's own (global) settings define is allowed.
git config --global filter.usr.clean cat
tree_ok=$(_run_forms TREE_FORMS | grep -c -v '^125 ')
git config --global --unset filter.usr.clean
if [ "$tree_ok" -eq "${#TREE_FORMS[@]}" ]; then
  pass "a filter only in the user's global settings: every working-tree form still runs"
else
  fail "global filter" "$tree_ok of ${#TREE_FORMS[@]} forms ran"
fi

# 2. Every kind of program, planted in the repository's own settings. With a
# clean or a process filter among them every working-tree form is refused.
printf '* filter=x diff=x merge=x\n' >"$F/.gitattributes"
for prog in clean smudge process textconv diffcommand mergedriver fsmon editor sshcommand askpass credhelper gpg altrefs packhook; do
  _plant "$prog"
done
_plant_all() { # _plant_all <clean|process>
  git -C "$F" config "filter.x.$1" "$TMP/bin/$1"
  [ "$1" = clean ] && git -C "$F" config filter.x.smudge "$TMP/bin/smudge"
  git -C "$F" config diff.x.textconv "$TMP/bin/textconv"
  git -C "$F" config diff.x.command "$TMP/bin/diffcommand"
  git -C "$F" config merge.x.driver "$TMP/bin/mergedriver %A"
  git -C "$F" config core.fsmonitor "$TMP/bin/fsmon"
  git -C "$F" config core.editor "$TMP/bin/editor"
  git -C "$F" config core.sshCommand "$TMP/bin/sshcommand"
  git -C "$F" config core.askPass "$TMP/bin/askpass"
  git -C "$F" config credential.helper "$TMP/bin/credhelper"
  git -C "$F" config gpg.program "$TMP/bin/gpg"
  git -C "$F" config core.alternateRefsCommand "$TMP/bin/altrefs"
  git -C "$F" config uploadpack.packObjectsHook "$TMP/bin/packhook"
}
echo changed >>"$F/a.txt"
# git hashes a file (and so runs its filter) when the file's timestamp no
# longer matches the index. Plain status then stores the new timestamp, so
# the timestamp is moved again before each run.
stamp=2001
for kind in clean process; do
  git -C "$F" config --remove-section filter.x >/dev/null 2>&1
  _plant_all "$kind"
  _clear
  stamp=$((stamp + 1))
  touch -d "$stamp-01-01 00:00:00" "$F/b.dat"
  git -C "$F" status --porcelain >/dev/null 2>&1
  if _marked "$kind"; then
    pass "plain git status runs the planted $kind filter"
  else
    fail "$kind filter plant" "plain git did not run it; the checks below prove nothing"
  fi
  stamp=$((stamp + 1))
  touch -d "$stamp-01-01 00:00:00" "$F/b.dat"
  _clear
  refused=$(_run_forms TREE_FORMS | grep -c '^125 ')
  ran=$(ls "$MARK" | tr '\n' ' ')
  if [ "$refused" -eq "${#TREE_FORMS[@]}" ] && [ -z "$ran" ]; then
    pass "$kind filter in the repository's settings: all ${#TREE_FORMS[@]} working-tree forms refused (125), no planted program ran"
  else
    fail "$kind filter, working-tree forms" "refused=$refused of ${#TREE_FORMS[@]}, ran: $ran"
  fi
  _clear
  free_refused=$(_run_forms FREE_FORMS | grep -c '^12[56] ')
  ran=$(ls "$MARK" | tr '\n' ' ')
  if [ "$free_refused" -eq 0 ] && [ -z "$ran" ]; then
    pass "$kind filter in the repository's settings: all ${#FREE_FORMS[@]} forms that do not read the working tree run, no planted program ran"
  else
    fail "$kind filter, other forms" "refused=$free_refused, ran: $ran"
  fi
done
msg=$(control_git "$F" status --porcelain 2>&1 >/dev/null)
case "$msg" in
*"control_git: refused: status reads the working tree"*"filter (filter.x."*")"*)
  case "$msg" in
  *"$TMP/bin"*) fail "refusal message" "prints the setting's value" ;;
  *) pass "the refusal is one stderr line that names the setting and not its value" ;;
  esac
  ;;
*) fail "refusal message" "$msg" ;;
esac

# 2b. The same plant without the clean and process filters: a smudge filter,
# a textconv and a diff program, a merge driver and the eight other programs.
# Plain git runs the smudge, textconv and diff programs (the plant is real);
# no allowed form does, and none is refused.
git -C "$F" config --remove-section filter.x >/dev/null 2>&1
git -C "$F" config filter.x.smudge "$TMP/bin/smudge"
git -C "$F" config --unset core.fsmonitor
_clear
rm -f "$F/b.dat"
git -C "$F" checkout -q -- b.dat >/dev/null 2>&1
git -C "$F" diff >/dev/null 2>&1
if _marked smudge && { _marked textconv || _marked diffcommand; }; then
  pass "plain git runs the planted smudge filter and the planted diff program"
else
  fail "smudge / diff program plant" "plain git ran: $(ls "$MARK" | tr '\n' ' ')"
fi
git -C "$F" config core.fsmonitor "$TMP/bin/fsmon"
stamp=$((stamp + 1))
touch -d "$stamp-01-01 00:00:00" "$F/b.dat" "$F/a.txt"
_clear
refused=$(_run_forms TREE_FORMS | grep -c '^12[56] ')
free_refused=$(_run_forms FREE_FORMS | grep -c '^12[56] ')
ran=$(ls "$MARK" | tr '\n' ' ')
if [ "$refused" -eq 0 ] && [ "$free_refused" -eq 0 ] && [ -z "$ran" ]; then
  pass "smudge filter, textconv, diff program, merge driver and 8 other programs in the repository's settings: all $((${#TREE_FORMS[@]} + ${#FREE_FORMS[@]})) forms answer, no planted program ran"
else
  fail "programs other than clean and process" "refused tree=$refused other=$free_refused, ran: $ran"
fi

# 3. One setting at a time: a clean or a process filter alone refuses; each
# of the four others alone does not, and its program does not run.
git -C "$F" config --remove-section filter.x >/dev/null 2>&1
git -C "$F" config --remove-section diff.x >/dev/null 2>&1
git -C "$F" config --remove-section merge.x >/dev/null 2>&1
bad=""
for key in filter.x.clean filter.x.process; do
  git -C "$F" config "$key" "$TMP/bin/clean"
  control_git "$F" status --porcelain >/dev/null 2>&1
  [ "$?" -eq 125 ] || bad="$bad $key"
  git -C "$F" config --unset "$key"
done
_plant single
for key in filter.x.smudge diff.x.textconv diff.x.command merge.x.driver; do
  git -C "$F" config "$key" "$TMP/bin/single"
  stamp=$((stamp + 1))
  touch -d "$stamp-01-01 00:00:00" "$F/b.dat" "$F/a.txt"
  _clear
  for form in "${TREE_FORMS[@]}"; do
    IFS='|' read -r -a argv <<<"$form"
    control_git "$F" "${argv[@]}" >/dev/null 2>&1
    case "$?" in 125 | 126) bad="$bad $key(refused: ${argv[*]})" ;; esac
  done
  _marked single && bad="$bad $key(ran)"
  git -C "$F" config --unset "$key"
done
if [ -z "$bad" ]; then
  pass "a clean or a process filter alone refuses a working-tree read; smudge, textconv, diff command and merge driver alone do not, and do not run"
else
  fail "single setting" "$bad"
fi

# 4. A program named in a file the repository's settings include counts.
printf '[filter "x"]\n\tclean = %s\n' "$TMP/bin/clean" >"$TMP/included.cfg"
git -C "$F" config include.path "$TMP/included.cfg"
_clear
control_git "$F" status --porcelain >/dev/null 2>&1
irc=$?
if [ "$irc" -eq 125 ] && ! _marked clean; then
  pass "a filter named in a file the repository's settings include refuses too"
else
  fail "included file" "rc=$irc"
fi
git -C "$F" config --unset include.path

# 5. With the settings gone the answers are plain git's again.
git -C "$F" config --unset core.fsmonitor
if _same "$F" status --porcelain && _same "$F" diff --quiet -- . && _same "$F" diff --name-only; then
  pass "with the programs removed the working-tree forms equal plain git again"
else
  fail "after removal" "answers differ"
fi

# 6. A submodule's own settings. Plain git starts a second git inside the
# submodule, which runs the submodule's filter; the wrapper does not start it
# and still reports a submodule that is at another commit.
SUB="$TMP/subsrc"
SUP="$TMP/super"
git init -q "$SUB"
printf '* filter=x\n' >"$SUB/.gitattributes"
echo one >"$SUB/s.txt"
git -C "$SUB" add -A >/dev/null 2>&1
git -C "$SUB" commit -q -m one
git init -q "$SUP"
git -C "$SUP" -c protocol.file.allow=always submodule add -q "$SUB" sub >/dev/null 2>&1
git -C "$SUP" commit -q -m sub
git -C "$SUP/sub" config filter.x.clean "$TMP/bin/clean"
touch -d '2003-01-01 00:00:00' "$SUP/sub/s.txt"
_clear
git -C "$SUP" status --porcelain >/dev/null 2>&1
if _marked clean; then
  pass "plain git status of a repository with a submodule runs the submodule's filter"
else
  fail "submodule filter plant" "plain git did not run it; the check below proves nothing"
fi
touch -d '2004-01-01 00:00:00' "$SUP/sub/s.txt"
_clear
control_git "$SUP" status --porcelain >/dev/null 2>&1
control_git "$SUP" diff --quiet >/dev/null 2>&1
control_git "$SUP" diff --name-only >/dev/null 2>&1
if _marked clean; then
  fail "submodule filter" "ran through control_git"
else
  pass "control_git status and diff do not run a filter a submodule's settings name"
fi
git -C "$SUP/sub" config --unset filter.x.clean
git -C "$SUP/sub" commit -q --allow-empty -m moved
moved=$(control_git "$SUP" status --porcelain 2>/dev/null)
control_git "$SUP" status --porcelain --ignore-submodules=none >/dev/null 2>&1
nrc=$?
if [ "$moved" = " M sub" ] && [ "$nrc" -eq 126 ]; then
  pass "a submodule at another commit is still reported; --ignore-submodules=none is refused"
else
  fail "submodule answer" "status='$moved' none rc=$nrc"
fi

# 7. A settings read that fails in a repository is a refusal, not a pass.
printf '#!/usr/bin/env bash\ncase " $* " in *" config "*) exit 129 ;; *" rev-parse "*) exit 0 ;; esac\necho ran >>"%s/ran"\n' "$TMP" >"$TMP/stub129"
mkdir -p "$TMP/stub2"
cp "$TMP/stub129" "$TMP/stub2/git"
chmod +x "$TMP/stub2/git"
rm -f "$TMP/ran"
PATH="$TMP/stub2:$PATH" control_git "$R" status --porcelain >/dev/null 2>&1
frc=$?
if [ "$frc" -eq 125 ] && [ ! -e "$TMP/ran" ]; then
  pass "a settings read that fails (an older git) refuses the working-tree read"
else
  fail "failed settings read" "rc=$frc"
fi

# ── G. A private copy of the index ─────────────────────────────────────────
echo "G. working-tree reads and the index"

# The wrapper first, then plain git (which stores new timestamps in the index,
# so the order matters). Same stdout, stderr and exit status; the repository's
# index file has the same bytes before and after the wrapped call.
G_BAD=""
_tree_same() { # _tree_same <label> <repo> <index file> args...
  local label="$1" repo="$2" idx="$3" before="" after="" wo we wrc po pe prc
  shift 3
  [ -e "$idx" ] && before=$(sha256sum <"$idx")
  wo=$(control_git "$repo" "$@" 2>"$TMP/we")
  wrc=$?
  # One stderr line is left out of the comparison, and only that line: the
  # line-ending warning ("in the working copy of '<file>', LF will be
  # replaced by CRLF ..."). The wrapper always passes --no-ext-diff. A newer
  # git (seen with 2.54, not with 2.43) reads a changed file's content for a
  # plain `diff --quiet`, because an external diff program might want it, and
  # the read prints the warning; with --no-ext-diff it answers from the mode
  # change alone and reads nothing. Stdout and exit status are compared whole.
  we=$(grep -v "^warning: in the working copy of '.*', LF will be replaced by CRLF the next time Git touches it\$" "$TMP/we")
  [ -e "$idx" ] && after=$(sha256sum <"$idx")
  po=$(git -C "$repo" "$@" 2>"$TMP/pe")
  prc=$?
  pe=$(grep -v "^warning: in the working copy of '.*', LF will be replaced by CRLF the next time Git touches it\$" "$TMP/pe")
  if [ "$po" != "$wo" ] || [ "$prc" != "$wrc" ] || [ "$pe" != "$we" ]; then
    G_BAD="$G_BAD [$label: $* plain=$prc($po)($pe) wrapped=$wrc($wo)($we)]"
  fi
  if [ "$before" != "$after" ]; then
    G_BAD="$G_BAD [$label: $* changed the repository's index]"
  fi
}
G_FORMS=('diff|--quiet|--|.' 'diff|--name-only' 'status|--porcelain' 'status|--porcelain|--untracked-files=no|--|.')
_tree_cases() { # _tree_cases <label> <repo> <index file>
  local label="$1" repo="$2" idx="$3" form state
  for state in touched same-bytes crlf mode changed; do
    for form in "${G_FORMS[@]}"; do
      IFS='|' read -r -a argv <<<"$form"
      # Put the state back before every wrapped call: plain git has just
      # stored the timestamps.
      case "$state" in
      touched) touch -d '2005-05-05 05:05:05' "$repo/a.txt" ;;
      same-bytes)
        cat "$repo/a.txt" >"$TMP/same"
        cat "$TMP/same" >"$repo/a.txt"
        touch -d '2006-06-06 06:06:06' "$repo/a.txt"
        ;;
      crlf) touch -d '2007-07-07 07:07:07' "$repo/crlf.txt" ;;
      mode) chmod +x "$repo/a.txt" ;;
      changed) echo changed >>"$repo/a.txt" ;;
      esac
      _tree_same "$label/$state" "$repo" "$idx" "${argv[@]}"
    done
    case "$state" in
    mode) chmod -x "$repo/a.txt" ;;
    changed) git -C "$repo" checkout -q -- a.txt ;;
    esac
  done
}
_tree_repo() { # _tree_repo <dir> : a repository with a CRLF file under core.autocrlf
  git init -q "$1"
  git -C "$1" config core.autocrlf true
  echo one >"$1/a.txt"
  printf 'x\r\ny\r\n' >"$1/crlf.txt"
  git -C "$1" add -A >/dev/null 2>&1
  git -C "$1" commit -q -m one >/dev/null 2>&1
}
export TMPDIR="$TMP/private tmp"
mkdir -p "$TMPDIR"
_tree_repo "$TMP/g-normal"
_tree_repo "$TMP/g with spaces"
git -C "$TMP/g-normal" worktree add -q "$TMP/g-linked" -b linked >/dev/null 2>&1
linked_idx=$(git -C "$TMP/g-linked" rev-parse --path-format=absolute --git-path index 2>/dev/null)
_tree_cases normal "$TMP/g-normal" "$TMP/g-normal/.git/index"
_tree_cases spaces "$TMP/g with spaces" "$TMP/g with spaces/.git/index"
if [ -n "$linked_idx" ] && [ -e "$linked_idx" ]; then
  _tree_cases linked "$TMP/g-linked" "$linked_idx"
else
  G_BAD="$G_BAD [linked worktree: no index found]"
fi
if [ -z "$G_BAD" ]; then
  pass "touched, rewritten with the same bytes, CRLF under core.autocrlf, mode change, real change: ${#G_FORMS[@]} forms equal plain git in a repository, a linked worktree and a path with spaces; the repository's index keeps its bytes"
else
  fail "working-tree answers" "$G_BAD"
fi

# An empty repository has no index: the answer is plain git's and none is made.
echo stray >"$E/stray.txt"
G_BAD=""
_tree_same empty "$E" "$E/.git/index" status --porcelain
_tree_same empty "$E" "$E/.git/index" diff --quiet -- .
if [ -z "$G_BAD" ] && [ ! -e "$E/.git/index" ]; then
  pass "an empty repository (no index): status and diff equal plain git, no index is created"
else
  fail "empty repository" "$G_BAD index=$(ls "$E/.git/index" 2>/dev/null)"
fi
rm -f "$E/stray.txt"

# The wrapper's own diff used to answer "different" for a touched file; with
# the copy it answers as plain git every time, without a refresh in between.
touch -d '2008-08-08 08:08:08' "$TMP/g-normal/a.txt" "$TMP/g-normal/crlf.txt"
r1=0
control_git "$TMP/g-normal" diff --quiet -- . || r1=$?
r2=0
control_git "$TMP/g-normal" diff --quiet -- . || r2=$?
n=$(control_git "$TMP/g-normal" diff --name-only)
if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ -z "$n" ]; then
  pass "a touched file and a CRLF file read as unchanged on every wrapped diff, with no plain git in between"
else
  fail "touched file" "rc=$r1,$r2 names=[$n]"
fi

# Nothing can be written in a read-only .git folder (so no index.lock was ever
# needed there), and the answer is still right.
if [ "$(id -u)" -ne 0 ]; then
  touch -d '2009-09-09 09:09:09' "$TMP/g-normal/a.txt"
  echo more >>"$TMP/g-normal/crlf.txt"
  chmod -R a-w "$TMP/g-normal/.git"
  ro_s=$(control_git "$TMP/g-normal" status --porcelain 2>/dev/null)
  ro_q=0
  control_git "$TMP/g-normal" diff --quiet -- . 2>/dev/null || ro_q=$?
  ro_n=$(control_git "$TMP/g-normal" diff --name-only 2>/dev/null)
  chmod -R u+w "$TMP/g-normal/.git"
  if [ "$ro_s" = " M crlf.txt" ] && [ "$ro_q" -eq 1 ] && [ "$ro_n" = "crlf.txt" ]; then
    pass "with a read-only .git folder status and diff still answer exactly (no lock file, no write in the repository)"
  else
    fail "read-only .git" "status=[$ro_s] quiet=$ro_q names=[$ro_n]"
  fi
  git -C "$TMP/g-normal" checkout -q -- crlf.txt
else
  echo "  SKIP read-only .git folder (running as root)"
fi
if find "$TMP/g-normal/.git" "$TMP/g with spaces/.git" -name 'index.lock' | grep -q .; then
  fail "index.lock" "left in a repository"
else
  pass "no index.lock is left in a repository"
fi

# The private copy: mode 0600 in a 0700 folder while the call runs, gone after.
cat >"$TMP/stub3" <<EOF
#!/usr/bin/env bash
if [ -n "\${GIT_INDEX_FILE:-}" ]; then
  stat -c '%a %n' "\$(dirname "\$GIT_INDEX_FILE")" "\$GIT_INDEX_FILE" >>"$TMP/copy-modes" 2>&1
fi
exec "$REAL_GIT" "\$@"
EOF
mkdir -p "$TMP/stub3d"
cp "$TMP/stub3" "$TMP/stub3d/git"
chmod +x "$TMP/stub3d/git"
rm -f "$TMP/copy-modes"
PATH="$TMP/stub3d:$PATH" control_git "$TMP/g-normal" status --porcelain >/dev/null 2>&1
if [ "$(sed -n 1p "$TMP/copy-modes" | cut -d' ' -f1)" = 700 ] && [ "$(sed -n 2p "$TMP/copy-modes" | cut -d' ' -f1)" = 600 ] &&
  grep -q "^600 $TMPDIR/control-git\." "$TMP/copy-modes"; then
  pass "the copy is mode 0600 in a new 0700 folder under TMPDIR"
else
  fail "copy modes" "$(cat "$TMP/copy-modes" 2>/dev/null)"
fi
# After success, after a call git fails, after a refusal: nothing is left.
control_git "$TMP/g-normal" status --porcelain >/dev/null 2>&1
control_git "$TMP/g-normal" diff --name-only no-such-rev >/dev/null 2>&1
bad_rc=$?
git -C "$TMP/g-normal" config filter.x.clean cat
control_git "$TMP/g-normal" status --porcelain >/dev/null 2>&1
ref_rc=$?
git -C "$TMP/g-normal" config --unset filter.x.clean
left=$(ls -A "$TMPDIR" | tr '\n' ' ')
if [ -z "$left" ] && [ "$bad_rc" -ne 0 ] && [ "$bad_rc" -ne 125 ] && [ "$ref_rc" -eq 125 ]; then
  pass "the copy is removed after a successful call, a call git fails (exit $bad_rc) and a refusal"
else
  fail "copy removal" "left=[$left] failed rc=$bad_rc refused rc=$ref_rc"
fi
# No folder for the copy: not read, never a read against the repository's index.
nt_err=$(TMPDIR="$TMP/no-such-folder" control_git "$TMP/g-normal" status --porcelain 2>&1 >/dev/null)
nt_rc=$?
case "$nt_rc|$nt_err" in
"125|control_git: not read: status reads the working tree and no private folder"*) pass "with no folder for the copy a working-tree read is not read (exit 125)" ;;
*) fail "no private folder" "rc=$nt_rc err=[$nt_err]" ;;
esac

# A split index: the answer is plain git's; the index and the shared index
# file keep their bytes and no new shared file appears. (git itself sets the
# shared file's timestamp on every read, plain or wrapped.)
SP="$TMP/g-split"
_tree_repo "$SP"
if git -C "$SP" update-index --split-index >/dev/null 2>&1 && ls "$SP"/.git/sharedindex.* >/dev/null 2>&1; then
  echo two >"$SP/b.txt"
  git -C "$SP" add b.txt >/dev/null 2>&1
  shared_before=$(cat "$SP"/.git/sharedindex.* | sha256sum)
  shared_n=$(ls "$SP"/.git/sharedindex.* | wc -l | tr -d ' ')
  G_BAD=""
  _tree_cases split "$SP" "$SP/.git/index"
  # _tree_cases runs plain git as well, which may write; so one more wrapped
  # round alone, measured on its own.
  shared_before=$(cat "$SP"/.git/sharedindex.* | sha256sum)
  shared_n=$(ls "$SP"/.git/sharedindex.* | wc -l | tr -d ' ')
  idx_before=$(sha256sum <"$SP/.git/index")
  touch -d '2010-10-10 10:10:10' "$SP/a.txt"
  control_git "$SP" status --porcelain >/dev/null 2>&1
  control_git "$SP" diff --quiet -- . >/dev/null 2>&1
  control_git "$SP" diff --name-only >/dev/null 2>&1
  if [ -z "$G_BAD" ] && [ "$(sha256sum <"$SP/.git/index")" = "$idx_before" ] &&
    [ "$(cat "$SP"/.git/sharedindex.* | sha256sum)" = "$shared_before" ] &&
    [ "$(ls "$SP"/.git/sharedindex.* | wc -l | tr -d ' ')" = "$shared_n" ]; then
    pass "a split index: answers equal plain git; index and shared index keep their bytes, no new shared file"
  else
    fail "split index" "$G_BAD"
  fi
else
  echo "  SKIP split index (this git does not make one)"
fi

# A sparse index, where this git has one.
SX="$TMP/g-sparse"
_tree_repo "$SX"
mkdir -p "$SX/in" "$SX/out"
echo in >"$SX/in/f.txt"
echo out >"$SX/out/f.txt"
git -C "$SX" add -A >/dev/null 2>&1
git -C "$SX" commit -q -m dirs >/dev/null 2>&1
if git -C "$SX" sparse-checkout set --cone --sparse-index in >/dev/null 2>&1; then
  G_BAD=""
  _tree_cases sparse "$SX" "$SX/.git/index"
  if [ -z "$G_BAD" ]; then
    pass "a sparse index: answers equal plain git, the index keeps its bytes"
  else
    fail "sparse index" "$G_BAD"
  fi
else
  echo "  SKIP sparse index (this git has no sparse-checkout --sparse-index)"
fi
unset TMPDIR

# ── H. The time limit ───────────────────────────────────────────────────────
echo "H. time limit"
if [ "$(CONTROL_GIT_TIME_LIMIT=1 bash -c 'source "$1"; echo "$CONTROL_GIT_TIME_LIMIT"' _ "$LIB_DIR/control-git.sh")" = 120 ]; then
  pass "the limit is 120 seconds whatever the environment says"
else
  fail "time limit value" "the environment changed it"
fi
if command -v timeout >/dev/null 2>&1 && mkfifo "$TMP/never" 2>/dev/null; then
  HG="$TMP/h-repo"
  _tree_repo "$HG"
  # A settings file that includes a file nobody ever writes to: every git
  # command in this repository waits for ever.
  printf '[include]\n\tpath = %s\n' "$TMP/never" >>"$HG/.git/config"
  CONTROL_GIT_TIME_LIMIT=2
  export TMPDIR="$TMP/private tmp"
  t0=$(date +%s)
  h1_err=$(control_git "$HG" rev-parse HEAD 2>&1 >/dev/null)
  h1=$?
  h2_err=$(control_git "$HG" status --porcelain 2>&1 >/dev/null)
  h2=$?
  took=$(($(date +%s) - t0))
  left=$(ls -A "$TMPDIR" | tr '\n' ' ')
  unset TMPDIR
  CONTROL_GIT_TIME_LIMIT=120
  case "$h1|$h2|$h1_err|$h2_err" in
  "125|125|control_git: not read: rev-parse was stopped at the time limit"*"|control_git: not read: status reads the working tree"*"time limit"*)
    if [ "$took" -le 15 ] && [ -z "$left" ] && [ "$(printf '%s\n' "$h2_err" | wc -l | tr -d ' ')" -eq 1 ]; then
      pass "a repository whose settings never answer: a read and a working-tree read stop at the limit with exit 125 and one stderr line each, one limit per call, no copy left"
    else
      fail "time limit" "took ${took}s left=[$left] err=[$h2_err]"
    fi
    ;;
  *) fail "time limit" "rc=$h1,$h2 err=[$h1_err][$h2_err]" ;;
  esac
else
  echo "  SKIP time limit (no timeout or mkfifo on this host)"
fi
# An index that never answers a read (a FIFO where the index is): the copy
# has the limit too. The whole call runs under an outer limit, so a copy
# with no limit fails this case and does not hang the test.
HI="$TMP/h-index"
_tree_repo "$HI"
rm -f "$HI/.git/index"
if command -v timeout >/dev/null 2>&1 && mkfifo "$HI/.git/index" 2>/dev/null; then
  export TMPDIR="$TMP/private tmp"
  t0=$(date +%s)
  hi_err=$(timeout -k 2 20 bash -c 'source "$1"; CONTROL_GIT_TIME_LIMIT=2; control_git "$2" status --porcelain' _ "$LIB_DIR/control-git.sh" "$HI" 2>&1 >/dev/null)
  hi=$?
  took=$(($(date +%s) - t0))
  left=$(ls -A "$TMPDIR" | tr '\n' ' ')
  unset TMPDIR
  # Let a copy that still waits (the fault) end.
  (exec 9<>"$HI/.git/index") 2>/dev/null
  rm -f "$HI/.git/index"
  case "$hi|$hi_err" in
  "125|control_git: not read: status reads the working tree"*"time limit of 2 seconds")
    if [ "$took" -le 15 ] && [ -z "$left" ]; then
      pass "an index that never answers a read: the copy stops at the limit with exit 125 and one stderr line, no copy left"
    else
      fail "index copy time limit" "took ${took}s left=[$left]"
    fi
    ;;
  *) fail "index copy time limit" "rc=$hi took=${took}s err=[$hi_err]" ;;
  esac
else
  echo "  SKIP index copy time limit (no timeout or mkfifo on this host)"
fi

# ── E. A lib file with no control-git.sh beside it fails closed ────────────
echo "E. missing control-git.sh"
mkdir -p "$TMP/half"
missing_bad=""
for f in epic-branch.sh worktree.sh config.sh ticket-dir.sh planned-feedback-write.sh \
  prescan-check.sh verify-carry.sh pr-evidence.sh openspec-tracking-check.sh gitnexus-refresh.sh; do
  if ! grep -q 'is missing beside' "$LIB_DIR/$f"; then
    missing_bad="$missing_bad $f(no stand-in)"
    continue
  fi
  # The stand-in block alone, as the file carries it, in a directory that
  # has no control-git.sh.
  awk '/^if ! declare -f control_git/ { p = 1 } p { print } p && /^fi$/ { n++; if (n == 2) exit }' \
    "$LIB_DIR/$f" >"$TMP/half/$f"
  : >"$TMP/stub/calls"
  out=$(PATH="$TMP/stub:$PATH" bash -c 'source "$1"; control_git "$2" rev-parse HEAD; a=$?; control_git_legacy -C "$2" fetch origin; echo "rc=$a,$?"' _ "$TMP/half/$f" "$R" 2>"$TMP/half/err")
  if [ "$out" != "rc=127,127" ] || [ -s "$TMP/stub/calls" ] ||
    [ "$(grep -c 'control-git.sh is missing beside' "$TMP/half/err")" -ne 2 ]; then
    missing_bad="$missing_bad $f(out=$out)"
  fi
done
if [ -z "$missing_bad" ]; then
  pass "each of the 10 lib files: both names return 127 with one stderr line each, and git is never started"
else
  fail "missing control-git.sh" "$missing_bad"
fi

echo ""
echo "control-git: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
