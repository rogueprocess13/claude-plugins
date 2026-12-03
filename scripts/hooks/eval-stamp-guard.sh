#!/usr/bin/env bash
# eval-stamp-guard.sh — PreToolUse hook (reviewer-eval-harness, design D9).
# Denies opening a pull request from a Claude Code session while the reviewer
# eval stamp gate (scripts/check-eval-stamp.sh, `make check-evals`) fails for
# the checkout the pull request comes from. The denial carries the gate's
# message, which names the group and the command a person runs.
#
# Registered in .claude/settings.json for the Bash tool and for the GitHub
# MCP create_pull_request tool. It never starts an eval, never calls a model
# and never fetches from a remote: the gate it runs reads the working tree only.
#
# Denied:
#   - Bash whose command runs `gh pr create` (at the start of a line or after
#     ; & | ( with optional VAR=value words before it)
#   - mcp__*__create_pull_request for this checkout's own repository
# Allowed, with no gate run: every other command or tool; a call when
# EVAL_STAMP_GUARD=off (set in the session environment — a `VAR=off` prefix
# inside the command never reaches the hook); a checkout that is not this
# repository or one of its worktrees; an MCP call for another owner/repo.
#
# Which checkout: the payload's `cwd`, or the directory a leading `cd <dir> &&`
# in the command moves to. A worktree of this repository is checked as itself:
# its own files, read by the gate script that sits next to this hook. No
# script from the selected checkout is ever executed.
#
# Fails open. Missing jq, an unreadable payload, a directory that is not a git
# checkout, a missing gate script, a gate that exits with anything but 0 or 1,
# or one that runs longer than EVAL_STAMP_GUARD_TIMEOUT seconds (default 10):
# the call is allowed and a note goes to stderr. CI runs the same gate and is
# the real check.
#
# Threat model: a drift guard, not a security control. It stops an agent that
# opens a pull request out of habit with a stale stamp. `git push` plus the
# web UI, a script that calls gh, or the kill switch all get past it. Like
# every project hook, this file and the gate beside it are working-tree
# files: someone who can edit them can change what runs before a Bash call is
# approved. Review changes to scripts/hooks/ and scripts/check-eval-stamp.sh
# as you would a change to .claude/settings.json.

[ "${EVAL_STAMP_GUARD:-on}" = "off" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0

payload=$(cat 2>/dev/null) || exit 0
tool=$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null) || exit 0
[ -n "$tool" ] || exit 0

note() { echo "eval-stamp-guard: $1 — allowing the call" >&2; }

dir=$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null) || exit 0
mcp_repo=""
if [ "$tool" = "Bash" ]; then
  cmd=$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
  # Prefilter: cheap text tests first, so every other command leaves at once.
  case "$cmd" in *gh*pr*create*) ;; *) exit 0 ;; esac
  printf '%s\n' "$cmd" | grep -qE '(^|[;&|(])[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*gh[[:space:]]+pr[[:space:]]+create([[:space:]]|$)' || exit 0
  # A leading `cd <dir> &&` (or `;`) moves the command to another checkout.
  first=$(printf '%s\n' "$cmd" | head -1)
  if [[ "$first" =~ ^[[:space:]]*cd[[:space:]]+(\"([^\"]+)\"|\'([^\']+)\'|([^[:space:]\;\&]+))[[:space:]]*(\&\&|\;) ]]; then
    to="${BASH_REMATCH[2]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
    to="${to/#\~/$HOME}"
    case "$to" in
    /*) dir="$to" ;;
    *) dir="${dir:-.}/$to" ;;
    esac
  fi
elif [[ "$tool" =~ ^mcp__.*__create_pull_request$ ]]; then
  mcp_repo=$(printf '%s' "$payload" | jq -r '[.tool_input.owner // "", .tool_input.repo // ""] | join("/")' 2>/dev/null) || exit 0
else
  exit 0
fi

[ -n "$dir" ] && [ -d "$dir" ] || exit 0
top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -n "$top" ] || exit 0

# Is that checkout this repository (the one this hook file belongs to) or one
# of its worktrees? Worktrees share one git common directory.
self=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd) || exit 0
common_of() { (cd "$1" && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P); }
c_self=$(common_of "$self") || exit 0
c_top=$(common_of "$top") || exit 0
[ -n "$c_self" ] && [ "$c_self" = "$c_top" ] || exit 0

# An MCP call names its repository: one that is not this checkout's origin is
# someone else's pull request.
if [ -n "$mcp_repo" ] && [ "$mcp_repo" != "/" ]; then
  origin=$(git -C "$top" remote get-url origin 2>/dev/null) || origin=""
  if [ -n "$origin" ]; then
    origin="${origin%.git}"
    shopt -s nocasematch
    case "$origin" in *[:/]"$mcp_repo") ;; *)
      shopt -u nocasematch
      exit 0
      ;;
    esac
    shopt -u nocasematch
  fi
fi

# The gate that runs is the one next to this hook file, never the copy in the
# checkout a `cd` or a worktree selects: the hook runs before the tool call is
# approved, so it must not execute a script the command itself chose. The
# gate only reads the target checkout's files; it runs none of them.
gate="$self/scripts/check-eval-stamp.sh"
if [ ! -f "$gate" ]; then
  note "no scripts/check-eval-stamp.sh in ${self}"
  exit 0
fi
secs="${EVAL_STAMP_GUARD_TIMEOUT:-10}"
[[ "$secs" =~ ^[1-9][0-9]*$ ]] || secs=10
out=$(timeout "$secs" bash "$gate" --root "$top" 2>&1)
rc=$?
case "$rc" in
0) exit 0 ;;
1) ;;
124)
  note "the stamp gate ran longer than ${secs}s"
  exit 0
  ;;
*)
  note "the stamp gate could not run (exit ${rc})"
  exit 0
  ;;
esac

msg=$(printf '%s\n' "$out" | grep -E '^(FAIL |ACCEPTED:|Refresh )' | head -40)
jq -cn --arg m "$msg" --arg top "$top" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
  permissionDecisionReason: ("Opening a pull request is blocked: `make check-evals` fails in " + $top + ", so CI would fail too.\n" + $m + "\nA stale or missing stamp needs a real-model eval run, which this hook never starts. Tell the person and give them the Refresh command to run in their own terminal (it uses their Claude login); for an edit of a few lines they can run `make eval-accept GROUP=<plugin>/<group> REASON=\"...\"` instead. An agent runs `make eval` only when the person set EVAL_AGENT_BUDGET_USD, and never `make eval-accept`. Other FAIL codes are fixed in the files they name. EVAL_STAMP_GUARD=off in the Claude Code session environment bypasses this hook, not CI.")}}'
exit 0
