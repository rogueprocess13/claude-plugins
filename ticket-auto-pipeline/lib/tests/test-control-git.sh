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
#   D. No safe.directory is granted. control_git_legacy is `git "$@"`: same
#      arguments, no added setting.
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
  GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_NO_REPLACE_OBJECTS GIT_OPTIONAL_LOCKS GIT_NO_LAZY_FETCH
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
control_git "$P" status --porcelain >/dev/null 2>&1
control_git "$P" diff --quiet >/dev/null 2>&1
if _marked hook; then
  fail "hook" "post-index-change ran through control_git"
else
  pass "control_git status and diff do not run the planted hook"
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
git -C "$P" config diff.external "$TMP/bin/extdiff"
_clear
out=$(control_git "$P" diff --name-only 2>/dev/null | sort | tr '\n' ' ')
control_git "$P" diff --quiet >/dev/null 2>&1
qrc=$?
GIT_EXTERNAL_DIFF="$TMP/bin/extdiff" control_git "$P" diff --quiet >/dev/null 2>&1
if _marked extdiff || _marked textconv; then
  fail "external diff / textconv" "ran through control_git"
elif [ "$out" = "a.txt b.dat " ] && [ "$qrc" -eq 1 ]; then
  pass "control_git diff --name-only and --quiet run neither program and still answer"
else
  fail "control_git diff answer" "names='$out' quiet rc=$qrc"
fi
git -C "$P" config --unset diff.external
git -C "$P" checkout -q -- a.txt b.dat
rm -f "$P/.gitattributes"

# 4. Replace ref: plain git answers from the replacement, the wrapper from
# the real object.
real=$(git -C "$P" rev-list --count feat/x)
git -C "$P" replace "$(git -C "$P" rev-parse feat/x)" "$(git -C "$P" rev-parse main)"
lied=$(git -C "$P" rev-list --count feat/x)
lied_dn=$(git -C "$P" diff --name-only main feat/x | tr '\n' ' ')
seen=$(control_git "$P" rev-list --count feat/x)
dn=$(control_git "$P" diff --name-only main feat/x | tr '\n' ' ')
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
  for n in GIT_NO_REPLACE_OBJECTS GIT_OPTIONAL_LOCKS GIT_TERMINAL_PROMPT GIT_PAGER GIT_NO_LAZY_FETCH GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_EXTERNAL_DIFF GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND; do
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
)
bad=0
: >"$TMP/stub/calls"
for form in "${REFUSED[@]}"; do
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
if [ "$bad" -eq 0 ] && [ ! -s "$TMP/stub/calls" ]; then
  pass "${#REFUSED[@]} forms off the list: exit 126, one stderr line, git never started"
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
  GIT_INDEX_FILE=/x/i PATH="$TMP/stub:$PATH" control_git "$R" diff --name-only main feat/x >/dev/null 2>&1
want_argv="argv: [-c] [core.hooksPath=/dev/null] [-c] [core.fsmonitor=false] [-c] [core.pager=cat] [-c] [pager.diff=false] [--no-pager] [-C] [$R] [diff] [--no-ext-diff] [--no-textconv] [--name-only] [main] [feat/x]"
want_env="env: GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat GIT_NO_LAZY_FETCH=1"
if [ "$(sed -n 1p "$TMP/stub/calls")" = "$want_argv" ] && [ "$(sed -n 2p "$TMP/stub/calls")" = "$want_env" ] &&
  [ "$(wc -l <"$TMP/stub/calls" | tr -d ' ')" -eq 2 ]; then
  pass "one git call with the fixed settings; inherited GIT_SSH, proxy, external diff and index names removed"
else
  fail "arguments" "$(cat "$TMP/stub/calls")"
fi
if grep -q 'safe\.directory' "$TMP/stub/calls" "$LIB_DIR/control-git.sh" 2>/dev/null &&
  grep -v '^#' "$LIB_DIR/control-git.sh" | grep -q 'safe\.directory'; then
  fail "safe.directory" "the wrapper names it outside a comment"
else
  pass "no safe.directory is passed"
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
