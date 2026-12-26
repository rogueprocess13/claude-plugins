#!/usr/bin/env bash
# qa-explore.sh — one independent QA run on a bug ticket that passed VERIFY,
# started by a person with /ticket-qa (openspec change independent-qa).
#
# Usage (from the tickets root):
#   qa-explore.sh prepare <TID> [--user EMAIL | --no-login]
#   qa-explore.sh seal    --run DIR
#   qa-explore.sh up      --run DIR
#   qa-explore.sh done    --run DIR
#   qa-explore.sh stop    --run DIR
#   qa-explore.sh label   <RUN_ID> <ROW> new|known|noise
#   qa-explore.sh report
#
# The order is fixed, so the expectations exist before the app does:
#   prepare  checks the ticket and makes a private folder. The agent is given
#            <DIR>/agent only: context.md, navigation.md, knowledge.md and,
#            with a sign-in, login.txt. Prints QA_RUN, QA_RUN_ID, QA_AGENT_DIR,
#            QA_LOCAL_URL, QA_USER, QA_LINES_REMOVED.
#   (agent)  writes checklist.md: 1 to 8 lines `Q<n> | <kind> | <action> |
#            <expected>`, kind negative, route, permission or reopen.
#   seal     checks the shape and keeps the checklist's SHA-256.
#   up       needs the seal. Starts the stack from the ticket's branch
#            (verify-env-up.sh up --no-seed) under the app-stack lock, taken
#            as QA-<TID> so that a worker's VERIFY never takes it for its own.
#   (agent)  writes findings.md: `Q<n> | ok|finding|not-run | <evidence>`.
#   done     releases the lock, scrubs the browser snapshots, checks the seal,
#            records the counts and prints the findings.
#   stop     the same clean-up with nothing recorded, for every other exit.
#
# Nothing here writes to the ticket: no pipeline log, outbox, manifest, pull
# request or tracker. The stack's log lines go to <DIR>/qa-up.log.
#
# Kept, in the log folder (lib/log-dir.sh):
#   qa-labels.tsv          append only, one line per fact, 8 fields:
#                          time, ticket, run, run|finding|label, row, kind,
#                          value, seconds
#   qa-findings-<run>.md   the checklist and the findings of a finished run
#
# Exit codes: 0 ok, 1 refused or failed (one stderr line says why), 2 usage.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_QA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_put() { _wz_absent "$1" && printf '%s\n' "$2" >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# shellcheck source=ticket-tmp.sh
source "$_QA_DIR/ticket-tmp.sh"
# shellcheck source=claude-md-field.sh
source "$_QA_DIR/claude-md-field.sh"
# shellcheck source=log-dir.sh
source "$_QA_DIR/log-dir.sh"

# When to build an automatic step (proposal, "When to go further").
QA_MIN_TICKETS=10 QA_MIN_NEW=3 QA_MIN_NEW_TICKETS=2
QA_MAX_ROWS=8
QA_KINDS="negative route permission reopen"

_qa_usage() {
  sed -n '6,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
_qa_die() {
  echo "ticket-qa: $*" >&2
  exit 1
}
_qa_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_qa_sum() { sha256sum "$1" | cut -d' ' -f1; }
_qa_trim() { sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$1"; }

# REPOS_ROOT and the log folder; both are needed by every subcommand that
# reads a ticket or keeps a result.
_qa_roots() {
  if [ -z "${REPOS_ROOT:-}" ]; then
    REPOS_ROOT=$(claude_md_field ./CLAUDE.md REPOS_ROOT) || REPOS_ROOT=""
    case "$REPOS_ROOT" in "~"/*) REPOS_ROOT="$HOME/${REPOS_ROOT#"~/"}" ;; esac
  fi
  [ -n "$REPOS_ROOT" ] && [ -d "$REPOS_ROOT" ] || _qa_die "REPOS_ROOT is not set: run this from the tickets root"
  export REPOS_ROOT
  QA_LOG_DIR=$(ticket_log_dir) || _qa_die "the log folder is not known (no $REPOS_ROOT/.ticket-auto/log-dir)"
  [ -d "$QA_LOG_DIR" ] || _qa_die "the log folder does not exist: $QA_LOG_DIR"
}

# _qa_load <DIR> — checks that DIR is a run folder of ours and reads its state.
_qa_load() {
  local dir="${1%/}" root
  root=$(ticket_tmp_dir) || exit 1
  case "$dir" in
  "$root"/qa-*) ;;
  *) _qa_die "not a QA run folder: $1" ;;
  esac
  case "${dir#"$root"/}" in */* | *..*) _qa_die "not a QA run folder: $1" ;; esac
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] && [ -f "$dir/state" ] ||
    _qa_die "not a QA run folder: $1"
  QA_RUN="$dir"
  QA_TID="" QA_RUN_ID="" QA_BRANCH="" QA_URL="" QA_SEAL="" QA_STARTED=0 QA_LOGIN=1
  kv_read QA_TID QA_RUN_ID QA_BRANCH QA_URL QA_SEAL QA_STARTED QA_LOGIN <"$dir/state"
  ticket_tmp_valid_id "$QA_TID" || _qa_die "the run folder has no ticket id"
}
_qa_state() { printf '%s=%s\n' "$1" "$2" >>"$QA_RUN/state"; }

# ── the app-stack lock ──────────────────────────────────────────────────────

# _qa_lock_ours — 0 when the live holder is this session's QA run.
_qa_lock_ours() {
  declare -f verify_lock_release >/dev/null 2>&1 ||
    source "$_QA_DIR/verify-lock.sh" || return 1
  local owner info
  verify_lock_held_by "QA-$QA_TID" >/dev/null 2>&1 || return 1
  owner=$(_verify_lock_owner_pid 2>/dev/null)
  info=$(_verify_lock_info_file 2>/dev/null) || return 1
  grep -qx "owner_pid=$owner" "$info" 2>/dev/null
}

# _qa_password — the configured test password; from a file only when
# claude_md_secret_field trusts it.
_qa_password() {
  if [ -n "${UAT_TEST_PASSWORD:-}" ]; then
    printf '%s\n' "$UAT_TEST_PASSWORD"
  else
    claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD
  fi
}

# _qa_filter — stdin to stdout, for every page the agent reads: a line that
# may hold a password or a token is left out. So are the line after a label
# that stands alone ("Password:") or a heading that ends in one, with the whole table or code block that
# starts there, and the rows of a table with such a column.
# A filter by shape: it misses a secret that nothing on the line gives away.
QA_LEFT_OUT='[line left out: it may hold a password]'
_qa_filter() {
  _QA_SECRET=$(_qa_password 2>/dev/null) awk -v note="$QA_LEFT_OUT" '
    BEGIN {
      sec = ENVIRON["_QA_SECRET"]
      if (length(sec) < 4) sec = ""
      kw = "(password|passwd|passcode|passphrase|pwd|(^|[^a-z])pw|secret|token|credentials?|authorization|api[ _-]?key)s?"
    }
    function left_out() { print note }
    {
      sub(/\r$/, "")
      l = tolower($0)
      fence = (l ~ /^[ \t]*(```|~~~)/)
      if (in_fence) { if (fence) in_fence = 0; left_out(); next }
      table = (l ~ /^[ \t]*\|/)
      if (!table) in_table = 0
      if (in_table) { left_out(); next }
      label = (l ~ ("^[-*_` \t]*" kw "[*_`: \t]*$") || l ~ ("^[ \t]*#+ .*" kw "[*_`: \t]*$") || l ~ (kw "[*_`\" ]*:[*_` \t]*$"))
      # A label after a label ("## Credentials", "Password:") still waits.
      if (after && l ~ /[^ \t]/) { after = (label && !table); in_table = table; in_fence = fence; left_out(); next }
      if (table && l ~ kw) { in_table = 1; left_out(); next }
      if (label) { after = 1; left_out(); next }
      if (l ~ (kw "[*_`\") ]*([:=]|(is|was) )") ||
        l ~ /@[a-z0-9.-]+[ `]*\/[ `]*[^ ]/ ||
        l ~ /:\/\/[^\/@ ]+@/ ||
        l ~ /bearer +[^ ]/ ||
        l ~ /(^|[^a-z0-9])(gh[opusr]_|github_pat_|sk-|xox[abpr]-|lin_api_|akia)[a-z0-9]/ ||
        (sec != "" && index($0, sec))) { left_out(); next }
      print
    }'
}

# _qa_redact <file> — the typed password out of a file that is kept or shown.
# The password comes from the script's own copy, never from login.txt, which
# the agent can write. A run with a sign-in and no copy is refused.
_qa_redact() {
  local tmp="$QA_RUN/redact" secret=""
  if [ "$QA_LOGIN" != 0 ]; then
    secret=$(cat "$QA_RUN/secret" 2>/dev/null) && [ -n "$secret" ] || return 1
  fi
  _QA_SECRET="$secret" awk '
    BEGIN { sec = ENVIRON["_QA_SECRET"] }
    {
      line = $0; out = ""
      while (sec != "" && (i = index(line, sec)) > 0) {
        out = out substr(line, 1, i - 1) "[REDACTED]"
        line = substr(line, i + length(sec))
      }
      print out line
    }' "$1" >"$tmp" && cat "$tmp" >"$1"
}

# _qa_clean — every exit: our lock only, the snapshots, the folder.
_qa_clean() {
  local scrub
  if _qa_lock_ours; then verify_lock_release; fi
  scrub=$(bash "$_QA_DIR/playwright-scrub.sh" 2>/dev/null) || scrub=not-run
  case "$scrub" in
  *not-run* | '') echo "ticket-qa: the browser snapshots in .playwright-mcp were not scrubbed: they may hold the test password, delete them" >&2 ;;
  esac
  case "$QA_RUN" in */qa-?*) rm -rf -- "$QA_RUN" ;; esac
}

# ── prepare ─────────────────────────────────────────────────────────────────

_qa_prepare() {
  local tid="" user="" login=1 root f td log ctx mode pass="" last fin removed=0 name p
  while [ $# -gt 0 ]; do
    case "$1" in
    --user)
      [ -n "${2:-}" ] || _qa_usage
      user="$2"
      shift
      ;;
    --no-login) login=0 ;;
    -*) _qa_usage ;;
    *)
      [ -z "$tid" ] || _qa_usage
      tid="$1"
      ;;
    esac
    shift
  done
  [ -n "$tid" ] || _qa_usage
  ticket_tmp_valid_id "$tid" || _qa_die "not a ticket id: $tid"
  [ -z "${FLEET_WORKER_PID:-}" ] || _qa_die "a person starts this, not a fleetd worker"
  # The no-browser switch (VERIFY_NO_BROWSER=true): QA runs in a browser, so
  # it refuses with verify-mode.sh's note before anything is made.
  bash "$_QA_DIR/verify-mode.sh" browser-check qa || exit 1
  root=$(ticket_tmp_dir) || exit 1
  _qa_roots

  # The logging hooks find a ticket by the session id in its spawn-meta file:
  # in such a session every QA tool call would land in that ticket's logs.
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
    for f in "$root"/ticket-auto-*-spawn-meta.txt; do
      [ -f "$f" ] || continue
      ! grep -qxF "SESSION_ID=$CLAUDE_CODE_SESSION_ID" "$f" ||
        _qa_die "this session already ran a pipeline ticket, so QA would write into its logs: start a new session"
    done
  fi

  # shellcheck source=ticket-dir.sh
  source "$_QA_DIR/ticket-dir.sh"
  td=$(resolve_ticket_dir "$tid" .) || _qa_die "no single workspace folder for $tid here: run this from the tickets root"
  ctx="$td/context.md"
  [ -s "$ctx" ] || _qa_die "$ctx is missing"
  [ "$(VERIFY_QA_PERSONA=bug bash "$_QA_DIR/qa-persona-wanted.sh" "$tid" "$ctx" 2>/dev/null)" = true ] ||
    _qa_die "$tid is not a bug ticket"

  log="$QA_LOG_DIR/$tid-pipeline.log"
  wz_guard "$log" && [ -s "$log" ] || _qa_die "no pipeline log for $tid"
  last=$(grep -E '^[^|]*\|VERIFY\|verify\|(done|fail)\|' "$log" | tail -1)
  case "$last" in *'|verify|done|PASS'*) ;; *) _qa_die "the last VERIFY of $tid did not pass" ;; esac
  mode=$(grep '|VERIFY|load-context|done|' "$log" | tail -1 | sed -n 's/.*mode=\([a-z-]*\).*/\1/p')
  case "$mode" in '' | browser) ;; *) _qa_die "$tid was verified as $mode: QA runs on browser tickets only" ;; esac
  # A run in progress: no outcome line after the last phase line, and a log
  # that still changes.
  fin=$(awk -F'|' '$2 == "META" && $3 == "outcome" {o = 1} $2 != "META" {o = 0} END {print o + 0}' "$log")
  if [ "$fin" != 1 ] && [ -n "$(find "$log" -mmin -15 2>/dev/null)" ]; then
    _qa_die "$tid still seems to be running (its log changed in the last 15 minutes): try again when it has stopped"
  fi

  QA_BRANCH=$(bash "$_QA_DIR/notes-field.sh" branch "$td" 2>/dev/null) || QA_BRANCH=""
  [ -n "$QA_BRANCH" ] || _qa_die "notes.md names no branch for $tid"
  QA_URL="${LOCAL_URL:-$(claude_md_field ./CLAUDE.md LOCAL_URL)}"
  [ -n "$QA_URL" ] || _qa_die "LOCAL_URL is not set"

  if [ "$login" = 1 ]; then
    if [ -z "$user" ]; then
      user=$(sed -n 's/.*\*\*User:\*\*//p' "$ctx" | grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+' | head -1)
      [ -n "$user" ] || user=$(grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]+' "$ctx" | sort -u)
    fi
    case "$user" in
    '') _qa_die "the ticket names no test user: pass --user EMAIL, or --no-login for an app without sign-in" ;;
    *$'\n'*) _qa_die "the ticket names several users: pass --user EMAIL" ;;
    esac
    pass=$(_qa_password)
    [ -n "$pass" ] || _qa_die "no test password configured: set UAT_TEST_PASSWORD (never type it in the chat)"
  else
    user=""
  fi

  # A run that was never finished leaves its folder: a day is enough.
  find "$root" -maxdepth 1 -type d -name 'qa-*' -user "$EUID" -mmin +1440 -exec rm -rf -- {} + 2>/dev/null || true

  QA_RUN=$(mktemp -d "$root/qa-$tid.XXXXXX") || exit 1
  mkdir -m 700 "$QA_RUN/agent"
  umask 077
  # Nothing half-made is left behind, whatever stops this from here on.
  trap 'rm -rf -- "$QA_RUN"' EXIT
  _qa_filter <"$ctx" >"$QA_RUN/agent/context.md"
  local APP_NAV_FILE="" APP_KNOWLEDGE_FILE=""
  kv_read APP_NAV_FILE APP_KNOWLEDGE_FILE < <(bash "$_QA_DIR/app-knowledge-path.sh" --tickets-root "$PWD" 2>/dev/null)
  for name in navigation knowledge; do
    [ "$name" = navigation ] && p="$APP_NAV_FILE" || p="$APP_KNOWLEDGE_FILE"
    p="${p//\\/}" # printf %q of a path
    if [ -f "$p" ]; then _qa_filter <"$p"; else echo "(none)"; fi >"$QA_RUN/agent/$name.md"
  done
  removed=$(cat "$QA_RUN/agent/"*.md | grep -cxF "$QA_LEFT_OUT" || true)
  if [ "$login" = 1 ]; then
    printf 'user: %s\npassword: %s\n' "$user" "$pass" >"$QA_RUN/agent/login.txt"
    printf '%s\n' "$pass" >"$QA_RUN/secret"
  fi

  QA_RUN_ID="$tid-$(date -u +%Y%m%dT%H%M%SZ)"
  : >"$QA_RUN/state"
  _qa_state QA_TID "$tid"
  _qa_state QA_RUN_ID "$QA_RUN_ID"
  _qa_state QA_BRANCH "$QA_BRANCH"
  _qa_state QA_URL "$QA_URL"
  _qa_state QA_LOGIN "$login"
  _qa_state QA_STARTED "$(date +%s)"
  printf 'QA_RUN=%s\nQA_RUN_ID=%s\nQA_AGENT_DIR=%s\nQA_LOCAL_URL=%s\nQA_USER=%s\nQA_LINES_REMOVED=%s\n' \
    "$QA_RUN" "$QA_RUN_ID" "$QA_RUN/agent" "$QA_URL" "$user" "$removed"
  trap - EXIT
}

# ── seal, up ────────────────────────────────────────────────────────────────

_qa_seal() {
  local f="$QA_RUN/agent/checklist.md" bad
  [ -z "$QA_SEAL" ] || _qa_die "the checklist is already sealed"
  [ -f "$f" ] && [ ! -L "$f" ] || _qa_die "the agent wrote no checklist.md"
  bad=$(awk -F'|' -v kinds=" $QA_KINDS " -v max="$QA_MAX_ROWS" '
    function t(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    /^Q/ {
      n++; id = t($1); k = t($2)
      if (id !~ /^Q[0-9]+$/ || NF != 4 || t($3) == "" || t($4) == "") print "row " n " is not `Q<n> | kind | action | expected`"
      else if (index(kinds, " " k " ") == 0) print id ": unknown kind"
      else if (id in seen) print id " is there twice"
      seen[id] = 1
    }
    END { if (n < 1 || n > max) print n + 0 " rows, 1 to " max " wanted" }' "$f")
  [ -z "$bad" ] || _qa_die "checklist.md: $(head -3 <<<"$bad" | paste -sd ';')"
  _qa_state QA_SEAL "$(_qa_sum "$f")"
  echo "QA_ROWS=$(grep -c '^Q' "$f")"
}

_qa_up() {
  local log="$QA_RUN/qa-up.log" rc=0
  [ -n "$QA_SEAL" ] || _qa_die "seal the checklist first"
  _qa_roots
  : >"$log"
  env -u TICKET_ID TAP_LOG="$log" LOG_FILE="$log" \
    VERIFY_LOCK_TIMEOUT_SECS="${VERIFY_LOCK_TIMEOUT_SECS:-300}" \
    bash "$_QA_DIR/verify-env-up.sh" up "$QA_TID" --no-seed --lock-id "QA-$QA_TID" \
    --branch "$QA_BRANCH" --local-url "$QA_URL" --tickets-root "$PWD" --claude-md ./CLAUDE.md >&2 || rc=$?
  if [ "$rc" -ne 0 ]; then
    sed -n 's/^[^|]*|META|gate-stop|fail|/ticket-qa: /p' "$log" | tail -1 >&2
    _qa_die "the app did not start from $QA_BRANCH"
  fi
  # VERIFY goes on with a warning when no repository has the branch; a QA run
  # would then test other code.
  if ! grep -q '|VERIFY|worktree-setup|done|[1-9]' "$log"; then
    if _qa_lock_ours; then verify_lock_release; fi
    _qa_die "no repository has the branch $QA_BRANCH any more, so its code cannot be started"
  fi
  if grep -q '|VERIFY|served-worktree|done|' "$log"; then
    echo "QA_SERVED=checked"
  else
    echo "QA_SERVED=unchecked"
  fi
}

# ── done ────────────────────────────────────────────────────────────────────

_qa_keep() { # ticket run type row kind value seconds
  local file="$QA_LOG_DIR/qa-labels.tsv" line f
  line=$(_qa_now)
  for f in "$@"; do line+=$'\t'$(tr '\t\r\n' '   ' <<<"$f" | cut -c1-300 | sed 's/ *$//'); done
  wz_guard "$file" && wz_append "$file" "$line"
}

# _qa_unkept — the folder goes, so the findings are shown instead.
_qa_unkept() {
  cat "$QA_RUN/agent/findings.md" >&2
  _qa_die "cannot write to $QA_LOG_DIR: the findings above are not kept"
}

_qa_done() {
  local agent="$QA_RUN/agent" why="" secs held=0 id kind res ev line out="" ok=0 found=0 skip=0 skipped="" warn=0
  # From here every way out cleans up, also a failed write.
  trap _qa_clean EXIT
  _qa_roots
  secs=$(($(date +%s) - QA_STARTED))
  _qa_lock_ours && held=1
  if [ -z "$QA_SEAL" ]; then
    why="the checklist was never sealed"
  elif [ ! -f "$agent/checklist.md" ] || [ "$(_qa_sum "$agent/checklist.md")" != "$QA_SEAL" ]; then
    why="the checklist changed after it was sealed"
  elif [ "$held" != 1 ]; then
    why="the app-stack lock was lost during the run, so another ticket's code may have been tested"
  elif [ ! -s "$agent/findings.md" ]; then
    why="the agent wrote no findings.md"
  fi
  if [ -n "$why" ]; then
    _qa_keep "$QA_TID" "$QA_RUN_ID" run - refused "$why" "$secs"
    _qa_die "run not counted: $why"
  fi
  _qa_redact "$agent/checklist.md" && _qa_redact "$agent/findings.md" || _qa_die "cannot redact the findings: nothing kept"
  while IFS='|' read -r id kind _; do
    id=$(_qa_trim "$id")
    kind=$(_qa_trim "$kind")
    line=$(grep -E "^${id}[[:space:]]*\|" "$agent/findings.md" | head -1)
    res=$(_qa_trim "$(cut -d'|' -f2 <<<"$line")")
    ev=$(_qa_trim "$(cut -d'|' -f3- <<<"$line")")
    case "$res" in
    ok) ok=$((ok + 1)) ;;
    finding)
      found=$((found + 1))
      out+="FINDING $id ($kind): $ev"$'\n'
      _qa_keep "$QA_TID" "$QA_RUN_ID" finding "$id" "$kind" "$ev" "$secs" || _qa_unkept
      ;;
    *)
      [ "$res" = not-run ] || warn=$((warn + 1))
      skip=$((skip + 1))
      skipped+=" $kind"
      ;;
    esac
  done < <(grep '^Q' "$agent/checklist.md")
  skipped=$(tr ' ' '\n' <<<"$skipped" | sed '/^$/d' | sort | uniq -c | awk '{printf "%s%s=%s", s, $2, $1; s = ","}')
  _qa_keep "$QA_TID" "$QA_RUN_ID" run - counted "ok=$ok;finding=$found;not-run=$skip${skipped:+($skipped)}" "$secs" || _qa_unkept
  wz_put "$QA_LOG_DIR/qa-findings-$QA_RUN_ID.md" "# QA run $QA_RUN_ID

## Checklist

$(cat "$agent/checklist.md")

## Findings

$(cat "$agent/findings.md")" || _qa_unkept
  printf '%s' "$out"
  echo "QA_RESULT ok=$ok finding=$found not-run=$skip${skipped:+ ($skipped)} minutes=$((secs / 60))"
  [ "$warn" -eq 0 ] || echo "QA_WARN $warn row(s) without a usable result, counted as not-run"
  # What VERIFY's own QA persona noted, for the `known` label.
  line=$(grep '|META|qa-supporting|' "$QA_LOG_DIR/$QA_TID-pipeline.log" 2>/dev/null | tail -1 | sed -n 's/.*observations=\([0-9]*\).*/\1/p')
  echo "QA_VERIFY_OBSERVATIONS=${line:-unknown}"
  echo "QA_FILE=$QA_LOG_DIR/qa-findings-$QA_RUN_ID.md"
}

# ── label, report ───────────────────────────────────────────────────────────

_qa_label() {
  local run="${1:-}" row="${2:-}" label="${3:-}" file tid
  [ $# -eq 3 ] || _qa_usage
  case "$label" in new | known | noise) ;; *) _qa_usage ;; esac
  _qa_roots
  file="$QA_LOG_DIR/qa-labels.tsv"
  tid=$(awk -F'\t' -v r="$run" -v q="$row" '$3 == r && $4 == "finding" && $5 == q {print $2; exit}' "$file" 2>/dev/null)
  [ -n "$tid" ] || _qa_die "no finding $row in run $run"
  _qa_keep "$tid" "$run" label "$row" - "$label" - || _qa_die "cannot write $file"
  echo "labelled $run $row: $label"
}

_qa_report() {
  _qa_roots
  local file="$QA_LOG_DIR/qa-labels.tsv"
  [ -s "$file" ] || {
    echo "No QA run yet."
    return 0
  }
  awk -F'\t' -v mt="$QA_MIN_TICKETS" -v mn="$QA_MIN_NEW" -v mnt="$QA_MIN_NEW_TICKETS" '
    $4 == "run" && $6 == "counted" { runs++; secs += $8; if (!($2 in t)) { t[$2] = 1; tickets++ } }
    $4 == "run" && $6 == "refused" { refused++ }
    $4 == "finding" { k = $3 SUBSEP $5; if (!(k in own)) { own[k] = $2; found++ } }
    $4 == "label" { lab[$3 SUBSEP $5] = $7 }
    END {
      for (k in own) {
        l = lab[k]
        if (l == "") open++; else n[l]++
        if (l == "new" && !(own[k] in nt)) { nt[own[k]] = 1; newt++ }
      }
      printf "Tickets: %d of %d (%d runs, %d not counted)\n", tickets, mt, runs, refused
      printf "Findings: %d (new %d on %d tickets, known %d, noise %d, unlabelled %d)\n", found, n["new"], newt, n["known"], n["noise"], open
      if (runs) printf "Average time: %d minutes per run\n", secs / runs / 60
      if (open) print "No decision yet: label every finding first."
      else if (tickets < mt) print "No decision yet: more tickets are needed."
      else if (n["new"] >= mn && newt >= mnt && n["noise"] * 2 < found) print "Result: the numbers support an automatic step."
      else print "Result: the numbers do not support an automatic step."
    }' "$file"
}

# ── CLI ─────────────────────────────────────────────────────────────────────

_qa_cmd="${1:-}"
[ $# -eq 0 ] || shift
case "$_qa_cmd" in
prepare) _qa_prepare "$@" ;;
label) _qa_label "$@" ;;
report) _qa_report ;;
seal | up | done | stop)
  [ "${1:-}" = --run ] && [ -n "${2:-}" ] && [ $# -eq 2 ] || _qa_usage
  _qa_load "$2"
  case "$_qa_cmd" in
  seal) _qa_seal ;;
  up) _qa_up ;;
  done) _qa_done ;;
  stop)
    _qa_clean
    echo "stopped: nothing recorded"
    ;;
  esac
  ;;
*) _qa_usage ;;
esac
