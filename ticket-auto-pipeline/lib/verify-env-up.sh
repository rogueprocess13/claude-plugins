#!/usr/bin/env bash
# verify-env-up.sh — ticket-verify Step 1.6 environment bring-up
# (skill-deterministic-extraction 4, staged).
#
# Usage:
#   verify-env-up.sh served-check <TICKET-ID> --local-url URL [--claude-md F]
#   verify-env-up.sh worktrees <TICKET-ID> --branch B [--services "S..."]
#                    [--tickets-root R] [--claude-md F]
#   verify-env-up.sh lock <TICKET-ID>
#   verify-env-up.sh up <TICKET-ID> --branch B --local-url URL --tickets-root R
#                    [--services "S..."] [--claude-md F] [--no-seed] [--lock-id ID]
#
# Every subcommand writes the same pipeline-log lines (through plog.sh, so
# TAP_LOG / LOG_FILE select the log) as the SKILL.md block it replaced.
# --claude-md defaults to ./CLAUDE.md, as the blocks did.
#
# served-check — Step 1.6b's served-checkout check. Resolves the process on
# LOCAL_URL's port plus every VERIFY_SERVED_PORTS port and compares each
# checkout with this ticket's verify worktrees (verify_served_check_ports):
#   0 ok            → VERIFY|served-worktree|done|<summary>
#   1 wrong         → META|gate-stop|fail|VERIFY_SERVED_WRONG_WORKTREE — <summary>,
#                     lock released, exit 1
#                     (VERIFY_SERVED_WORKTREE_ENFORCE=false: META|gate-warn instead)
#   4 no worktree   → META|gate-warn|warn|VERIFY_SERVED_UNVERIFIED — <summary>
#   3/other         → META|gate-warn|warn|VERIFY_SERVED_UNVERIFIED — could not tell …
#                     (VERIFY_SERVED_WORKTREE_STRICT=true: 4 and 3 gate-stop
#                     VERIFY_SERVED_UNVERIFIED, lock released, exit 1)
#
# worktrees — Step 1.6a4, run with the lock held. Resolves REPOS_ROOT
# (verify_env_init; unresolved → META|gate-stop|fail|VERIFY_WORKTREE_FAILED —
# REPOS_ROOT unresolved, lock released, exit 1), then for each service that is
# a git repo under REPOS_ROOT runs ensure_verify_worktree (destructive on
# reuse; a failure → VERIFY_WORKTREE_FAILED — <svc> @ <branch>, lock
# released, exit 1). A service name is REPOS_ROOT/<name> when that is a repo,
# else the one repo of that name one level deeper (REPOS_ROOT/<group>/<name>,
# #989; two such repos: neither is used, logged). Services: --services, else
# every repo directly under REPOS_ROOT, or one level deeper in a folder that is
# not a repo, that has the ticket branch (sorted) except the tickets root; a repo
# with no ticket branch logs META|verify-worktree-skip|info and is left out
# (#865). No repo matched → META|gate-warn|warn|VERIFY_WORKTREE_NONE …, or,
# when some repo under REPOS_ROOT has the ticket branch with commits ahead of
# its base (#989), META|gate-stop|fail|VERIFY_WORKTREE_NONE …, lock released,
# exit 1. Otherwise ends with VERIFY|worktree-setup|done|<n>
# worktree(s) ready for <branch>. VERIFY_ALWAYS_RESTART (the environment,
# else the workspace CLAUDE.md field; no default) names one service that `up`
# adds to every restart with a service list, for example the front end that
# serves LOCAL_URL. With --services, when a named service made a worktree,
# that service gets one too if the ticket branch has commits there (a list
# that names it beside other services is read without it); the done line then ends
# "(<name> added: …)", and a failure is VERIFY_WORKTREE_FAILED — <name> @
# <branch>. It never counts for the VERIFY_WORKTREE_NONE stop. An
# env-start.sh that does not start it from its VERIFY_REPO_PATH_<NAME> then
# ends at the served-check stop (VERIFY_SERVED_WRONG_WORKTREE) unless the
# primary checkout is clean and on the same commit. With the setting unset
# and a service list, no service is added: `up` writes one
# META|verify-always-restart|info|… line that says so. With --tickets-root, also warns
# META|verify-worktree-unwired when R/env-start.sh never reads
# VERIFY_REPO_PATH_* (advisory; not when there is no env-start.sh). The
# exports themselves die with this
# process; env-start.sh's shell re-derives them (verify_worktree_exports).
#
# lock — Step 1.6a3: verify_lock_acquire (waits up to
# VERIFY_LOCK_TIMEOUT_SECS). VERIFY|verify-lock|done|acquired, or
# VERIFY|verify-lock|fail|timed out waiting for the app-stack lock plus
# META|gate-stop|fail|VERIFY_LOCK_TIMEOUT — … and exit 1.
# The lock is held by verify-lock.sh's detached holder, so it outlives this
# process; Step 5 / Step 7 release it. Used alone on a resume past Step 1.6.
#
# up — Steps 1.6a3 to 1.6c in one process, in order: lock → worktrees →
# env-start.sh (with VERIFY_TICKET_ID and every VERIFY_REPO_PATH_<REPO>
# exported; `--restart <services> [VERIFY_ALWAYS_RESTART]` when --services is non-empty,
# else everything) → served-check (--local-url) → seed (seed-apply.sh in the
# first sorted verify worktree, else REPOS_ROOT). A tickets root with no
# env-start.sh is a pre-started stack (#865): nothing is started,
# META|verify-env-start|info|… is logged and LOCAL_URL must answer (curl, any
# HTTP status, VERIFY_ENV_PROBE_TIMEOUT seconds, default 5), else
# META|gate-stop|fail|VERIFY_ENV_NOT_STARTED — … and exit 1; served-check then
# runs as usual. No curl, or no --local-url, skips the probe with a
# META|gate-warn. Success leaves the lock held for the criteria. Any other
# exit releases it: a failing step, an env-start.sh failure
# (META|gate-stop|fail|VERIFY_ENV_START_FAILED — env-start.sh exited <n>,
# after a local VERIFY|env-start-reason|info|<its last stderr lines, cleaned
# and redacted> line, and its exit code returned), and SIGTERM/SIGINT/SIGHUP — the EXIT trap is installed before the
# acquire, and env-start.sh runs as a waited-on child so a signal is handled
# at once (the child gets SIGTERM). The trap releases only a lock this run
# took: a timed-out acquire never touches another ticket's holder. SIGKILL
# runs no trap; verify-lock.sh's max-hold backstop and same-ticket takeover
# cover it.
#
# --no-seed leaves the seed step out, --lock-id takes the lock under another
# name than the ticket's (both for lib/qa-explore.sh: the ticket's VERIFY has
# seeded, and a worker's VERIFY of the ticket must not take QA's lock for its
# own).
#
# seed (inside up) — on seed_apply failure: META|gate-stop|fail|
# VERIFY_SEED_FAILED — <msg>, a gate-held outbox event, lock released, exit 1.
#
# Every gate-stop above is an environment stop: verify-checkpoint.sh's
# VERIFY_ENV_BLOCK_RE lists these codes, and an attempt that wrote one is not
# a VERIFY attempt and owes no re-implement (#865).
#
# Exit codes: 0 continue, 1 stopped (gate-stop written, lock released),
# 2 usage; up also returns env-start.sh's own non-zero code.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_VEU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_veu_usage() {
  cat >&2 <<'USAGE'
usage: verify-env-up.sh served-check <TICKET-ID> --local-url URL [--claude-md F]
       verify-env-up.sh worktrees <TICKET-ID> --branch B [--services "S..."] [--tickets-root R] [--claude-md F]
       verify-env-up.sh lock <TICKET-ID>
       verify-env-up.sh up <TICKET-ID> --branch B --local-url URL --tickets-root R [--services "S..."] [--claude-md F] [--no-seed] [--lock-id ID]
USAGE
}

_veu_plog() { bash "$_VEU_DIR/plog.sh" "$@"; }

# Lock state for the release decision. "standalone" (a lone subcommand)
# releases without a state check, as the per-step SKILL.md blocks did; `up`
# tracks acquiring → held → released|kept so it never releases twice and
# never releases a lock it did not take. Every release names _VEU_TID, so
# another ticket's live holder is left alone (verify_lock_release).
_VEU_LOCK=standalone
_VEU_TID=""     # the name the lock is held under
_VEU_LOCK_ID="" # --lock-id
_VEU_SEED=1     # 0 with --no-seed
_veu_release() {
  case "$_VEU_LOCK" in
  standalone)
    declare -f verify_lock_release >/dev/null 2>&1 && verify_lock_release "$_VEU_TID"
    ;;
  held)
    verify_lock_release "$_VEU_TID"
    _VEU_LOCK=released
    ;;
  acquiring)
    # Interrupted inside verify_lock_acquire: release only when the live
    # holder is this ticket's and records this run's owner.
    local _owner _info
    _owner=$(_verify_lock_owner_pid 2>/dev/null)
    _info=$(_verify_lock_info_file 2>/dev/null)
    if verify_lock_held_by "$_VEU_TID" 2>/dev/null &&
      [ -n "$_owner" ] && grep -qx "owner_pid=$_owner" "$_info" 2>/dev/null; then
      verify_lock_release "$_VEU_TID"
    fi
    # Still queued: stop this run's own waiter, or it takes the lock later
    # and holds it with nobody using it.
    verify_lock_cancel_wait
    _VEU_LOCK=released
    ;;
  esac
  return 0
}

_veu_source_libs() {
  # shellcheck source=/dev/null
  source "$_VEU_DIR/config.sh" 2>/dev/null || true
  # shellcheck source=/dev/null
  source "$_VEU_DIR/verify-worktree.sh"
  # shellcheck source=/dev/null
  source "$_VEU_DIR/verify-lock.sh" 2>/dev/null || true
  # shellcheck source=/dev/null
  source "$_VEU_DIR/ticket-tmp.sh" 2>/dev/null || true
}

# ── served-check (stage 1) ──────────────────────────────────────────────────
_veu_served_stop() { # code text
  _veu_plog META gate-stop fail "${1} — ${_served_msg}"
  echo "ticket-verify: ${2} — ${_served_msg}" >&2
  _veu_release
  return 1
}

veu_served_check() { # tid local_url claude_md
  local tid="$1" local_url="$2" claude_md="$3" _ports _served_rc=0
  verify_env_init "$tid" "$claude_md" || true
  _ports=$(verify_served_ports "$local_url" "${VERIFY_SERVED_PORTS:-}" 2>/dev/null)
  # shellcheck disable=SC2086
  _served_msg=$(verify_served_check_ports "$tid" $_ports) || _served_rc=$?
  _served_msg=$(printf '%s' "$_served_msg" | tr '\n|' ' /')
  case "$_served_rc" in
  0) _veu_plog VERIFY served-worktree done "${_served_msg}" ;;
  1)
    if [ "${VERIFY_SERVED_WORKTREE_ENFORCE:-true}" = "true" ]; then
      _veu_served_stop VERIFY_SERVED_WRONG_WORKTREE "the dev server is not serving this ticket's code. Stop the stale server on that port, or re-run env-start.sh with --restart for that service, so it starts from VERIFY_REPO_PATH_<REPO> (see the contract above)"
      return 1
    fi
    _veu_plog META gate-warn warn "VERIFY_SERVED_WRONG_WORKTREE — ${_served_msg} (VERIFY_SERVED_WORKTREE_ENFORCE=false)"
    ;;
  4)
    if [ "${VERIFY_SERVED_WORKTREE_STRICT:-false}" = "true" ]; then
      _veu_served_stop VERIFY_SERVED_UNVERIFIED "no verify worktree to compare the served checkout with"
      return 1
    fi
    _veu_plog META gate-warn warn "VERIFY_SERVED_UNVERIFIED — ${_served_msg}"
    ;;
  *)
    if [ "${VERIFY_SERVED_WORKTREE_STRICT:-false}" = "true" ]; then
      _veu_served_stop VERIFY_SERVED_UNVERIFIED "could not tell which checkout the dev server serves (VERIFY_SERVED_WORKTREE_STRICT=true)"
      return 1
    fi
    _veu_plog META gate-warn warn "VERIFY_SERVED_UNVERIFIED — could not tell which checkout LOCAL_URL's port serves: ${_served_msg}"
    ;;
  esac
  return 0
}

# ── worktrees (stage 2) ─────────────────────────────────────────────────────
_veu_stop() { # gate-stop-msg stderr-msg
  _veu_plog META gate-stop fail "$1"
  echo "ticket-verify: $2" >&2
  _veu_release
  return 1
}

# Every git repo under REPOS_ROOT, as a path relative to it: a directory
# directly under REPOS_ROOT that has a .git, or one level deeper inside a
# directory that is not itself a repo (repos grouped in folders such as
# microservices/<svc>, #989; the depth the ticket-dir resolver accepts).
# Depth 1 is listed as before. One level deeper: a link is never followed
# (a link folder pointing back at REPOS_ROOT would list every repo twice), a
# repo already listed (same `pwd -P`) is not listed again, and a name a depth-1
# repo has always belongs to that repo (the resolver's rule too). Dot folders
# (.verify-worktrees, .ticket-auto) are never searched.
_veu_repo_paths() { # tickets_root(pwd -P, may be empty)
  local tickets="$1" d e real nl=$'\n' seen=$'\n' flat=$'\n'
  for d in "$REPOS_ROOT"/*/; do
    d="${d%/}"
    [ -d "$d/.git" ] || continue
    real=$(cd "$d" && pwd -P) || continue
    [ "$real" != "$tickets" ] || continue
    seen+="$real$nl"
    flat+="${d##*/}$nl"
    printf '%s\n' "${d##*/}"
  done
  for d in "$REPOS_ROOT"/*/; do
    d="${d%/}"
    [ -d "$d" ] && [ ! -L "$d" ] && [ ! -d "$d/.git" ] || continue
    [ -z "$tickets" ] || [ "$(cd "$d" && pwd -P)" != "$tickets" ] || continue
    for e in "$d"/*/; do
      e="${e%/}"
      [ -d "$e/.git" ] && [ ! -L "$e" ] || continue
      case "$flat" in *"$nl${e##*/}$nl"*) continue ;; esac
      real=$(cd "$e" && pwd -P) || continue
      [ "$real" != "$tickets" ] || continue
      case "$seen" in *"$nl$real$nl"*) continue ;; esac
      seen+="$real$nl"
      printf '%s\n' "${d##*/}/${e##*/}"
    done
  done
}

# _veu_resolve_repo <service> <tickets_root>: the repo path, relative to
# REPOS_ROOT, a service name names. REPOS_ROOT/<service> when it is a repo
# (the flat layout, and a relative path given as the service); else a bare
# name is looked up one level deeper (#989). Exactly one match only: none, or
# several (the name is ambiguous, logged), prints nothing and returns 1.
_veu_resolve_repo() {
  local svc="$1" tickets n=0 p found=""
  if [ -d "$REPOS_ROOT/$svc/.git" ]; then
    printf '%s\n' "$svc"
    return 0
  fi
  case "$svc" in '' | */* | .*) return 1 ;; esac
  tickets=$(cd "${2:-.}" 2>/dev/null && pwd -P) || tickets=""
  while IFS= read -r p; do
    [ "${p##*/}" = "$svc" ] && [ "$p" != "$svc" ] || continue
    n=$((n + 1))
    found="${found:+$found, }$p"
  done < <(_veu_repo_paths "$tickets")
  if [ "$n" -gt 1 ]; then
    _veu_plog META verify-worktree-skip info "${svc}: ${n} repos with this name under REPOS_ROOT (${found}); none chosen"
    return 1
  fi
  [ "$n" -eq 1 ] || return 1
  printf '%s\n' "$found"
}

# Every repo under REPOS_ROOT (_veu_repo_paths, relative paths) that has the
# ticket branch ($2, locally or on origin), sorted, except the tickets root
# ($1, else CWD). A tickets root that is its own git repo is a supported
# layout (issue #763) and holds plans, never a ticket branch: a worktree of it
# can only fail. A repo the ticket never touched has no ticket branch either
# (#865): it is skipped with a META|verify-worktree-skip line, not gate-stopped.
# Two repos with the same folder name would share one verify worktree and one
# VERIFY_REPO_PATH_<SLUG>: both are left out, logged, never guessed (#989).
_veu_all_repos() {
  local p d tickets branch="$2" base
  local -a picked=()
  tickets=$(cd "${1:-.}" 2>/dev/null && pwd -P) || tickets=""
  while IFS= read -r p; do
    d="$REPOS_ROOT/$p"
    git -C "$d" fetch origin "$branch" >/dev/null 2>&1 || true
    if ! git -C "$d" rev-parse --verify -q "refs/remotes/origin/$branch" >/dev/null &&
      ! git -C "$d" rev-parse --verify -q "refs/heads/$branch" >/dev/null; then
      _veu_plog META verify-worktree-skip info "${p}: no branch ${branch} — not touched by this ticket"
      continue
    fi
    picked+=("$p")
  done < <(_veu_repo_paths "$tickets")
  for p in "${picked[@]}"; do
    base="${p##*/}"
    if [ "$(printf '%s\n' "${picked[@]}" | awk -F/ -v b="$base" '$NF == b' | wc -l)" -gt 1 ]; then
      _veu_plog META verify-worktree-skip info "${p}: another repo under REPOS_ROOT has the name ${base}; none chosen"
      continue
    fi
    printf '%s\n' "$p"
  done | sort | tr '\n' ' ' | sed 's/ $//'
}

# _veu_touched_repos <tickets_root> <branch>: the repos under REPOS_ROOT
# (_veu_repo_paths) whose ticket branch, on origin or local, has commits that
# its base does not (#989). The base is the one the router resolved (the
# log's last META|branch-context base=, so an epic directive's branch
# counts), else BASE_BRANCH, else origin/HEAD, else develop, main or master,
# on origin first; a repo with no base found is left out (not known to be
# touched). An environment repo (REPO_ENV_BRANCHES) is first tried on its own
# branch for the ticket (repo_branch_for_ticket, with the line's source= and
# env=). Space-separated, sorted.
_veu_resolved_base() { _veu_branch_field base; }
_veu_branch_field() {
  local log="${TAP_LOG:-${LOG_FILE:-}}"
  [ -n "$log" ] && [ -f "$log" ] && [ ! -L "$log" ] || return 0
  grep '^[^|]*|META|branch-context|info|' "$log" 2>/dev/null | tail -1 |
    sed 's/^[^|]*|META|branch-context|info|//' | tr ';' '\n' | sed -n "s/^$1=//p" | head -1
}
_veu_touched_repos() {
  local p d tickets branch="$2" ref base b n rbase pb src tenv
  tickets=$(cd "${1:-.}" 2>/dev/null && pwd -P) || tickets=""
  rbase=$(_veu_resolved_base)
  case "$rbase" in *[!A-Za-z0-9._/-]* | -*) rbase="" ;; esac
  [ -n "$rbase" ] || rbase="${BASE_BRANCH:-}"
  src=$(_veu_branch_field source)
  tenv=$(_veu_branch_field env)
  # shellcheck source=env-branches.sh
  declare -f repo_branch_for_ticket >/dev/null 2>&1 ||
    source "$(dirname "${BASH_SOURCE[0]}")/env-branches.sh" 2>/dev/null || true
  if declare -f env_branches_parse >/dev/null 2>&1; then env_branches_parse; fi
  while IFS= read -r p; do
    d="$REPOS_ROOT/$p"
    git -C "$d" fetch origin "$branch" >/dev/null 2>&1 || true
    ref=""
    for b in "refs/remotes/origin/$branch" "refs/heads/$branch"; do
      git -C "$d" rev-parse --verify -q "$b" >/dev/null && ref="$b" && break
    done
    [ -n "$ref" ] || continue
    base="" pb="$rbase"
    if declare -f repo_branch_for_ticket >/dev/null 2>&1; then
      pb=$(repo_branch_for_ticket "$p" --base "$rbase" --source "$src" --env "$tenv") || pb="$rbase"
      case "$pb" in *[!A-Za-z0-9._/-]* | -*) pb="$rbase" ;; esac
    fi
    for b in ${pb:+"refs/remotes/origin/$pb" "refs/heads/$pb"} \
      ${rbase:+"refs/remotes/origin/$rbase" "refs/heads/$rbase"} \
      refs/remotes/origin/HEAD refs/remotes/origin/develop refs/remotes/origin/main \
      refs/remotes/origin/master refs/heads/develop refs/heads/main refs/heads/master; do
      git -C "$d" rev-parse --verify -q "$b" >/dev/null && base="$b" && break
    done
    [ -n "$base" ] || continue
    n=$(git -C "$d" rev-list --count "$base..$ref" 2>/dev/null) || n=0
    [ "${n:-0}" -gt 0 ] 2>/dev/null && printf '%s\n' "$p"
  done < <(_veu_repo_paths "$tickets")
  return 0
}

# _veu_always_restart_note: `up` with a service list and no
# VERIFY_ALWAYS_RESTART says that no service is added to the restart (and so
# none got an extra worktree).
_veu_always_restart_note() {
  [ -z "${VERIFY_ALWAYS_RESTART:-}" ] || return 0
  _veu_plog META verify-always-restart info "VERIFY_ALWAYS_RESTART is not set — only the listed services are restarted and get a worktree; set it in the workspace CLAUDE.md when one service (for example the front end) must restart on every run" || true
}

veu_worktrees() { # tid branch services tickets_root claude_md
  local tid="$1" _branch="$2" _verify_services="$3" tickets_root="$4" claude_md="$5"
  verify_env_init "$tid" "$claude_md" || {
    _veu_stop "VERIFY_WORKTREE_FAILED — REPOS_ROOT unresolved" "REPOS_ROOT could not be resolved — see stderr above."
    return 1
  }
  local _named=1
  if [ -z "$_verify_services" ]; then
    _named=0
    _verify_services=$(_veu_all_repos "$tickets_root" "$_branch")
  fi
  # The VERIFY_ALWAYS_RESTART service is not one of the named services, even
  # when the caller's list holds it beside others: it is handled after them,
  # and gets a worktree only when this ticket has commits there. A list that
  # names nothing else keeps it.
  local _fe="${VERIFY_ALWAYS_RESTART:-}" _kept=""
  if [ "$_named" = 1 ] && [ -n "$_fe" ]; then
    local _s
    for _s in $_verify_services; do
      [ "$_s" = "$_fe" ] || _kept+="${_kept:+ }$_s"
    done
    [ -z "$_kept" ] || _verify_services="$_kept"
  fi
  local _wt_count=0 _svc _repo_path _wt
  local _rel _made=$'\n'
  for _svc in $_verify_services; do
    _rel=$(_veu_resolve_repo "$_svc" "$tickets_root") || continue
    _repo_path="$REPOS_ROOT/$_rel"
    _wt=$(ensure_verify_worktree "$tid" "$_repo_path" "$_branch") || {
      _veu_stop "VERIFY_WORKTREE_FAILED — $_svc @ $_branch" "could not prepare an isolated worktree for $_svc on branch $_branch — see stderr above."
      return 1
    }
    export "$(verify_worktree_env_var "${_rel##*/}")=$_wt"
    _wt_count=$((_wt_count + 1))
    _made+="$_rel"$'\n'
  done
  if [ "$_wt_count" -eq 0 ]; then
    # #989: a repo that holds this ticket's commits but got no worktree
    # means the stack would serve other code: stop. A ticket that touched no
    # repo under REPOS_ROOT only warns, as before.
    local _touched
    _touched=$(_veu_touched_repos "$tickets_root" "$_branch" | sort | tr '\n' ' ' | sed 's/ $//')
    if [ -n "$_touched" ]; then
      _veu_stop "VERIFY_WORKTREE_NONE — ${_branch} has commits in ${_touched} under ${REPOS_ROOT}, but no verify worktree was made from '${_verify_services}'; name those repos as the services (or fix the services list), then resume" \
        "branch ${_branch} has commits in ${_touched}, but no verify worktree was made for it — the stack would serve other code."
      return 1
    fi
    _veu_plog META gate-warn warn "VERIFY_WORKTREE_NONE — none of '${_verify_services}' is a git repo under ${REPOS_ROOT}; the stack will serve whatever the primary checkouts hold"
  fi
  # With a service list veu_start also restarts the VERIFY_ALWAYS_RESTART
  # service, and Step 1.6a never lists it. When this ticket has commits there
  # (_veu_touched_repos: commits, not a bare branch) it gets a worktree as
  # well, so it is not restarted from the primary checkout. Only after the
  # services the caller named made a worktree: the stop above is about them,
  # and this one never stands in for them.
  local _fe_note=""
  if [ -n "$_fe" ] && [ "$_named" = 1 ] && [ "$_wt_count" -gt 0 ] && _rel=$(_veu_resolve_repo "$_fe" "$tickets_root"); then
    case "$_made" in
    *$'\n'"$_rel"$'\n'*) ;;
    *)
      _repo_path="$REPOS_ROOT/$_rel"
      git -C "$_repo_path" fetch origin "$_branch" >/dev/null 2>&1 || true
      if { git -C "$_repo_path" rev-parse --verify -q "refs/remotes/origin/$_branch" >/dev/null ||
        git -C "$_repo_path" rev-parse --verify -q "refs/heads/$_branch" >/dev/null; } &&
        _veu_touched_repos "$tickets_root" "$_branch" | grep -qxF -- "$_rel"; then
        _wt=$(ensure_verify_worktree "$tid" "$_repo_path" "$_branch") || {
          _veu_stop "VERIFY_WORKTREE_FAILED — $_fe @ $_branch" "could not prepare an isolated worktree for $_fe on branch $_branch (this ticket has commits there, and VERIFY_ALWAYS_RESTART names it) — see stderr above."
          return 1
        }
        export "$(verify_worktree_env_var "${_rel##*/}")=$_wt"
        _wt_count=$((_wt_count + 1))
        _fe_note=" ($_fe added: this ticket has commits there; env-start.sh must start it from $(verify_worktree_env_var "${_rel##*/}"))"
      fi
      ;;
    esac
  fi
  _veu_plog VERIFY worktree-setup done "${_wt_count} worktree(s) ready for ${_branch}${_fe_note}"
  if [ -n "$tickets_root" ] && [ -f "$tickets_root/env-start.sh" ] &&
    ! grep -q "VERIFY_REPO_PATH" "$tickets_root/env-start.sh" 2>/dev/null; then
    _veu_plog META verify-worktree-unwired warn "env-start.sh does not read VERIFY_REPO_PATH_* — branch isolation is partial (worktree checkout is correct; the running app stack may still build from the shared clone) until env-start.sh is updated to consume it"
  fi
  return 0
}

# ── lock, start, seed, up (stage 3) ──────────────────────────────────────────
veu_lock() { # tid
  if ! verify_lock_acquire "$1"; then
    _veu_plog VERIFY verify-lock fail "timed out waiting for the app-stack lock"
    _veu_plog META gate-stop fail "VERIFY_LOCK_TIMEOUT — another verify run held the app-stack lock past VERIFY_LOCK_TIMEOUT_SECS"
    echo "ticket-verify: could not acquire the single-flight verify lock — see the diagnostic above for who currently holds it. Retry later." >&2
    return 1
  fi
  _veu_plog VERIFY verify-lock done "acquired"
}

# _veu_prestarted <tickets_root> <local_url> — no env-start.sh (#865): the
# project starts its stack itself. Check that LOCAL_URL answers at all; the
# served-check that follows decides whether it serves this ticket's code.
_veu_prestarted() {
  local tickets_root="$1" local_url="$2" rc=0
  _veu_plog META verify-env-start info "no env-start.sh in ${tickets_root}: the stack must be pre-started; nothing started"
  if [ -z "$local_url" ] || ! command -v curl >/dev/null 2>&1; then
    _veu_plog META gate-warn warn "VERIFY_ENV_UNCHECKED — no env-start.sh and no LOCAL_URL probe possible (no --local-url or no curl)"
    return 0
  fi
  curl -sk -o /dev/null --max-time "${VERIFY_ENV_PROBE_TIMEOUT:-5}" "$local_url" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    _veu_plog META gate-stop fail "VERIFY_ENV_NOT_STARTED — no env-start.sh in ${tickets_root} and nothing answers at ${local_url} (curl exit ${rc}); start the stack from this ticket's worktrees, then resume"
    echo "ticket-verify: no env-start.sh in ${tickets_root}, so the stack must be pre-started, and nothing answers at ${local_url}" >&2
    _veu_release
    return 1
  fi
  _veu_plog META verify-env-start info "pre-started stack answers at ${local_url}"
  return 0
}

# _veu_start_reason <stderr-file>: why env-start.sh failed (#993), for a
# local VERIFY|env-start-reason|info line. Never put on the gate-stop line:
# fleet-reconcile.sh posts the text after " — " there to Slack. Its last 3
# non-empty stderr lines on one line: colour codes and control characters
# removed, `|` turned into `/`, secret-shaped text replaced by [redacted]
# (NAME=value and NAME = value, `Bearer x`, `token x`, `password: x` and
# `password:x`, quoted values, `--password x`, `-pX`, URL credentials, JSON
# values of secret-named keys, known token prefixes, any run of 32+ token
# characters), at most 200 characters (not bytes). Bounded work: only the
# file's last 16 KB is read (seek), each line is cut to 2 KB before any
# pattern runs, every pattern has bounded repeats, and the step runs under
# `timeout 5` when `timeout` is on PATH. Empty when env-start.sh wrote
# nothing, with no python3, or when the step fails or times out.
_veu_start_reason() {
  [ -s "$1" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  local -a _to=()
  if command -v timeout >/dev/null 2>&1; then _to=(timeout -k 1 5); fi
  local _out
  _out=$(
    "${_to[@]}" python3 -I - "$1" 2>/dev/null <<'PY'
import os, re, sys
with open(sys.argv[1], 'rb') as fh:
    fh.seek(0, os.SEEK_END)
    size = fh.tell()
    fh.seek(max(0, size - 16384))
    raw = fh.read(16384).decode('utf-8', 'replace')
raw = re.sub(r'\x1b\[[0-9;?]{0,32}[A-Za-z]', '', raw).replace('\r', '\n').replace('\t', ' ')
raw = re.sub(r'[\x00-\x09\x0b-\x1f\x7f]', '', raw)
t = ' '.join([l[-2048:] for l in raw.split('\n') if l.strip()][-3:])
I = re.I
W = r'[A-Za-z0-9_-]{0,64}'
SECRET = r'(?:pass(?:wd|word)?|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|auth|credential)'
VAL = r'(?:"[^"]{0,512}"|\'[^\']{0,512}\'|(?!\[redacted\])\S{1,512})'
R = '[redacted]'
t = re.sub(r'://[^/@\s]{1,256}@', '://' + R + '@', t)
t = re.sub(r'\b(Bearer|Basic|token)\s{1,8}(?!\[redacted\])\S{1,512}', lambda m: m.group(1) + ' ' + R, t, flags=I)
t = re.sub(r'("[^"]{0,64}' + SECRET + r'[^"]{0,64}"\s{0,8}:\s{0,8})(?:"[^"]{0,512}"|[^\s,}\]]{1,512})', lambda m: m.group(1) + '"' + R + '"', t, flags=I)
t = re.sub(r'(--?' + W + SECRET + W + r')(\s{1,8}|=)(?!-)' + VAL, lambda m: m.group(1) + m.group(2) + R, t, flags=I)
t = re.sub(r'(?<!\S)-p(?:\s{1,8}(?!-)\S{1,512}|(?!\s)\S{1,512})', '-p' + R, t)
t = re.sub(r'\b([A-Za-z0-9_.-]{0,64}' + SECRET + r'[A-Za-z0-9_.-]{0,64})\s{0,8}:\s{0,8}' + VAL, lambda m: m.group(1) + ': ' + R, t, flags=I)
t = re.sub(r'\b([A-Za-z_][A-Za-z0-9_]{0,64})\s{0,8}=\s{0,8}' + VAL, lambda m: m.group(1) + '=' + R, t)
t = re.sub(r'(?<![A-Za-z0-9])(?:ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|sk-|xox[abpr]-|lin_api_|AKIA)[A-Za-z0-9_-]{0,256}', R, t)
t = re.sub(r'[A-Za-z0-9_-]{32,}', R, t)
t = re.sub(r'\s{1,4096}', ' ', t.replace('|', '/')).strip()
sys.stdout.write(t[:200])
PY
  ) || return 0
  printf '%s' "$_out"
}

_VEU_CHILD=""
_VEU_ERR=""
# _veu_err_flush: copy env-start.sh's captured stderr to ours, then remove
# the file. Called after env-start.sh returns and from the EXIT trap.
_veu_err_flush() {
  [ -n "$_VEU_ERR" ] || return 0
  cat "$_VEU_ERR" >&2 2>/dev/null || true
  rm -f "$_VEU_ERR" 2>/dev/null || true
  _VEU_ERR=""
}
veu_start() { # tid tickets_root services claude_md local_url
  local tid="$1" tickets_root="$2" services="$3" claude_md="$4" local_url="$5" rc=0
  if [ ! -f "$tickets_root/env-start.sh" ]; then
    _veu_prestarted "$tickets_root" "$local_url"
    return $?
  fi
  verify_env_init "$tid" "$claude_md" || true
  eval "$(verify_worktree_exports "$tid")"
  # env-start.sh's stderr goes to a file in the private scratch dir, copied to
  # our stderr once env-start.sh returns (or by the EXIT trap), so its last
  # lines can name the cause (#993). No file: stderr stays inherited.
  local _why="" _base=""
  _VEU_ERR=""
  if declare -f ticket_tmp_path >/dev/null 2>&1; then
    _base=$(ticket_tmp_path "$tid" verify-env-start-err 2>/dev/null) || _base=""
  fi
  if [ -n "$_base" ]; then
    _VEU_ERR=$(mktemp "${_base}.XXXXXX" 2>/dev/null) || _VEU_ERR=""
  fi
  # The VERIFY_ALWAYS_RESTART service joins a service list that does not
  # already name it. verify_env_init has checked that it is one plain name.
  local _always="${VERIFY_ALWAYS_RESTART:-}"
  if [ -n "$services" ]; then
    _veu_always_restart_note
    case " $services " in
    *" $_always "*) _always="" ;;
    esac
  fi
  if [ -n "$_VEU_ERR" ]; then
    if [ -n "$services" ]; then
      # shellcheck disable=SC2086
      bash "$tickets_root/env-start.sh" --restart $services $_always 2>"$_VEU_ERR" &
    else
      bash "$tickets_root/env-start.sh" 2>"$_VEU_ERR" &
    fi
  elif [ -n "$services" ]; then
    # shellcheck disable=SC2086
    bash "$tickets_root/env-start.sh" --restart $services $_always &
  else
    bash "$tickets_root/env-start.sh" &
  fi
  _VEU_CHILD=$!
  wait "$_VEU_CHILD" || rc=$?
  _VEU_CHILD=""
  if [ -n "$_VEU_ERR" ]; then
    [ "$rc" -eq 0 ] || _why=$(_veu_start_reason "$_VEU_ERR")
    _veu_err_flush
  fi
  if [ "$rc" -ne 0 ]; then
    [ -z "$_why" ] || _veu_plog VERIFY env-start-reason info "$_why"
    _veu_plog META gate-stop fail "VERIFY_ENV_START_FAILED — env-start.sh exited ${rc}"
    _veu_release
    return "$rc"
  fi
  return 0
}

veu_seed() { # tid claude_md
  local tid="$1" claude_md="$2" _seed_wt _seed_rc=0
  # shellcheck source=/dev/null
  source "$_VEU_DIR/events.sh" 2>/dev/null || true
  # shellcheck source=/dev/null
  source "$_VEU_DIR/seed-apply.sh"
  verify_env_init "$tid" "$claude_md" || true
  _seed_wt=$(ls -d "${REPOS_ROOT}"/.verify-worktrees/*/"$tid" 2>/dev/null | sort | head -1)
  [ -n "$_seed_wt" ] || _seed_wt="$REPOS_ROOT"
  seed_apply "$tid" "$_seed_wt" || _seed_rc=$?
  if [ "$_seed_rc" -ne 0 ]; then
    _veu_plog META gate-stop fail "VERIFY_SEED_FAILED — ${SEED_APPLY_MSG}"
    if declare -f emit_event >/dev/null 2>&1; then
      emit_event "$tid" gate-held "$(jq -nc --arg r "VERIFY_SEED_FAILED — ${SEED_APPLY_MSG}" '{reason: $r}')" 2>/dev/null || true
    fi
    echo "ticket-verify: test data could not be loaded — ${SEED_APPLY_MSG}" >&2
    _veu_release
    return 1
  fi
  return 0
}

_veu_on_exit() {
  local rc=$?
  if [ -n "$_VEU_CHILD" ]; then
    kill -TERM "$_VEU_CHILD" 2>/dev/null || true
  fi
  _veu_err_flush
  [ "$rc" -eq 0 ] || _veu_release
  return "$rc"
}

veu_up() { # tid branch services tickets_root local_url claude_md
  local tid="$1" branch="$2" services="$3" tickets_root="$4" local_url="$5" claude_md="$6" rc=0
  _VEU_TID="${_VEU_LOCK_ID:-$tid}"
  _VEU_LOCK=none
  trap _veu_on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  _VEU_LOCK=acquiring
  veu_lock "$_VEU_TID" || {
    _VEU_LOCK=released
    return 1
  }
  _VEU_LOCK=held
  veu_worktrees "$tid" "$branch" "$services" "$tickets_root" "$claude_md" || return 1
  veu_start "$tid" "$tickets_root" "$services" "$claude_md" "$local_url" || return $?
  veu_served_check "$tid" "$local_url" "$claude_md" || return 1
  [ "$_VEU_SEED" = 0 ] || veu_seed "$tid" "$claude_md" || return 1
  _VEU_LOCK=kept
  return 0
}

# ── CLI ─────────────────────────────────────────────────────────────────────
_veu_main() {
  local cmd="${1:-}"
  shift || true
  local tid="" local_url="" claude_md="./CLAUDE.md" branch="" services="" tickets_root=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --no-seed)
      _VEU_SEED=0
      shift
      ;;
    --local-url | --claude-md | --branch | --services | --tickets-root | --lock-id)
      [ $# -ge 2 ] || {
        _veu_usage
        return 2
      }
      case "$1" in
      --local-url) local_url="$2" ;;
      --claude-md) claude_md="$2" ;;
      --branch) branch="$2" ;;
      --services) services="$2" ;;
      --tickets-root) tickets_root="$2" ;;
      --lock-id) _VEU_LOCK_ID="$2" ;;
      esac
      shift 2
      ;;
    -*)
      _veu_usage
      return 2
      ;;
    *)
      [ -z "$tid" ] || {
        _veu_usage
        return 2
      }
      tid="$1"
      shift
      ;;
    esac
  done
  [ -n "$tid" ] || {
    _veu_usage
    return 2
  }
  _VEU_TID="${_VEU_LOCK_ID:-$tid}"
  case "$cmd" in
  served-check)
    _veu_source_libs
    veu_served_check "$tid" "$local_url" "$claude_md"
    ;;
  lock)
    _veu_source_libs
    # A signal while queued stops this call's waiter (a no-op once acquired).
    trap verify_lock_cancel_wait EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    veu_lock "$tid"
    ;;
  up)
    [ -n "$branch" ] && [ -n "$tickets_root" ] || {
      _veu_usage
      return 2
    }
    _veu_source_libs
    veu_up "$tid" "$branch" "$services" "$tickets_root" "$local_url" "$claude_md"
    ;;
  worktrees)
    [ -n "$branch" ] || {
      _veu_usage
      return 2
    }
    _veu_source_libs
    veu_worktrees "$tid" "$branch" "$services" "$tickets_root" "$claude_md"
    ;;
  *)
    _veu_usage
    return 2
    ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _veu_main "$@"
  exit $?
fi
