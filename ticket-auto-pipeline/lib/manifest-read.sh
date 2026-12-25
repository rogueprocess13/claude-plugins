#!/usr/bin/env bash
# manifest-read.sh — shared local-manifest read helpers (Track B Phase B3a,
# tracker-local-facts-read-migration). Sourceable bash library. Does NOT set
# -euo pipefail (caller controls error handling).
#
# Every call site migrated by this change reads ticket/epic classification
# and routing state through get_ticket_manifest_field/get_epic_manifest_field
# instead of independently parsing manifest.json — see
# specs/ticket-local-manifest "A single shared library backs every manifest
# read".
#
# Layout (written by manifest-write.sh, ticket-planner-side):
#   $REPOS_ROOT/.ticket-auto/initiatives/{INIT}/tickets/{TID}/planner/manifest.json
#   $REPOS_ROOT/.ticket-auto/initiatives/{EPIC}/epic/manifest.json
#   $REPOS_ROOT/.ticket-auto/initiatives/_index/{TID}.initiative   (one line: INIT id)
#
# Note: an epic IS an initiative in this codebase (fleet-dispatch.sh and
# friends already treat initiative_id/epic identifier interchangeably), so
# the epic manifest lives directly under initiatives/{EPIC}/, not behind a
# second index.
#
# Exit codes (get_ticket_manifest_field / get_epic_manifest_field):
#   0 — read succeeded (field value printed; empty output for an absent
#       field is a normal, valid outcome — see ticket-local-manifest spec's
#       "fields are overwritten, not appended" — absence is not an error)
#   1 — no manifest file for this ticket/epic (distinct from field-absent —
#       ticket-local-manifest spec's "missing manifest is reported, not
#       silently treated as not planned")
#   2 — manifest file exists but failed to parse as JSON (malformed)
#   3 — REPOS_ROOT unset, or an invalid ticket/epic/initiative ID shape
#
# Exit 2 also covers a manifest that control may not read in a two-user
# deployment (two-user-split P3b). A caller that would act on "empty" as if
# the field were absent asks `manifest_refused <rc>` first and stops.
#
# Callers that need to distinguish "no manifest" from "field absent" must
# check the exit code — never assume empty output means "not planned".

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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# log-dir.sh — the per-ticket state dir resolver (state-root-anchor).
declare -f ticket_log_dir_or >/dev/null 2>&1 ||
  source "$(dirname "${BASH_SOURCE[0]}")/log-dir.sh" 2>/dev/null || true
# env-branches.sh — each repo's branch for a ticket (environment-branches).
declare -f repo_branch_for_ticket >/dev/null 2>&1 ||
  source "$(dirname "${BASH_SOURCE[0]}")/env-branches.sh" 2>/dev/null || true

# Leading `_` is allowed (and only meaningful) on an initiative name — the
# reserved `_adhoc` initiative (tracker-approval-by-script) must pass this
# same check every ordinary ticket/epic/initiative ID does.
_MANIFEST_ID_RE='^_?[A-Za-z0-9][-A-Za-z0-9]*$'

# _manifest_repos_root — prints REPOS_ROOT or returns 3
#
# tracker-planner-and-fallback-cutover (task 3.12): the
# TICKET_LOCAL_MANIFEST_DISABLE kill switch this function used to centralize
# is retired — design D3: with no live fallbacks left anywhere in the
# codebase, the flag could no longer restore the pre-migration read path, it
# could only make every manifest read return nothing while every caller has
# no alternative. Every read function in this file (and manifest-write.sh,
# which sources it) still resolves REPOS_ROOT through this one function.
_manifest_repos_root() {
  local repos_root="${REPOS_ROOT:-}"
  [ -n "$repos_root" ] || return 3
  echo "$repos_root"
}

# _manifest_initiative_for_ticket <TID>
# Looks up {INIT} for a ticket from the local initiative index.
# Exit 0 → prints INIT, 1 → no index entry, 2 → the entry was refused
# (manifest_refused), 3 → REPOS_ROOT unset.
#
# An initiative name beginning with `_` (e.g. the reserved `_adhoc`
# initiative ensure_ticket_manifest in manifest-write.sh creates for a
# ticket with no planner-assigned initiative) needs no special-casing
# here — it resolves through the exact same path lookup as any other
# initiative name. The underscore prefix only matters to enumerators that
# walk `initiatives/*` looking for dispatchable work; every such enumerator
# skips underscore-prefixed directories (tracker-approval-by-script).
_manifest_initiative_for_ticket() {
  local tid="$1"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3

  local idx="$repos_root/.ticket-auto/initiatives/_index/${tid}.initiative"
  [ -f "$idx" ] || _manifest_absent "$idx" || return $?

  local init
  if ! wz_view "$idx"; then
    echo "manifest-read: refused: $idx" >&2
    return 2
  fi
  init=$(head -1 "$_WZ_PATH" 2>/dev/null | tr -d '[:space:]')
  [ -n "$init" ] || return 1
  echo "$init"
}

# manifest_refused <rc> — 0 when <rc>, of a field read above, means control
# was refused the manifest in a two-user deployment. Never true without a
# deployment file: there exit 2 is a malformed file, and each caller does
# with it what it always did.
manifest_refused() { [ "${1:-0}" -eq 2 ] && wz_on; }

# _manifest_guard <path> — 1, with one stderr line, when the manifest path is
# a symbolic link or exists and is not a regular file; 0 otherwise. It asks
# wz_guard (log-dir.sh) when that is loaded and makes the same check itself
# when it is not (this file copied without log-dir.sh, or loaded after an
# older one). It never answers "refused" because a lib is missing: a reader
# that took a missing lib for "no manifest" would let a caller write a new
# approval over a person's.
_manifest_guard() {
  local path="${1:-}"
  if declare -f wz_guard >/dev/null 2>&1; then
    wz_guard "$path"
    return $?
  fi
  [ -n "$path" ] || return 0
  if [ -L "$path" ]; then
    echo "manifest-read: refused (symbolic link): $path" >&2
    return 1
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    echo "manifest-read: refused (not a regular file): $path" >&2
    return 1
  fi
  return 0
}

# _manifest_absent <path> — the exit code for a path that is no regular file:
# 1, "no manifest". In a two-user deployment 1 is only for a path wz_view says
# nothing is at; 2 when something is there, or when a folder above it (no
# permission, a dangling link, a loop) hides whether there is.
_manifest_absent() {
  wz_on || return 1
  if [ ! -L "$1" ] && [ ! -e "$1" ] && wz_view "$1"; then return 1; fi
  echo "manifest-read: refused (not a regular file, or not reachable): $1" >&2
  return 2
}

# _manifest_there <path> — 0 when the manifest is there; 1 and 2 as
# _manifest_absent. In a two-user deployment 0 is only for one that the field
# read after it will be given too.
_manifest_there() {
  [ -f "$1" ] || _manifest_absent "$1" || return $?
  ! wz_on || wz_view "$1" || return 2
}

# _manifest_read_field <manifest_path> <field>
# Shared jq read: distinguishes absent field (exit 0, empty output) from
# malformed JSON (exit 2). `has($f)` is used rather than `//` so an explicit
# `false` value is never coerced into "absent" (jq's `//` treats `false` and
# `null` as falsy, which would silently corrupt a `dispatch: false` read).
_manifest_read_field() {
  local manifest_path="$1" field="$2"

  # A manifest that is a symbolic link or not a regular file is not read
  # (_manifest_guard): it is "no manifest", exit 1. A regular manifest is
  # read whether or not log-dir.sh is beside this file. In a two-user
  # deployment a link there is a worker's doing: refused, not absent.
  _manifest_guard "$manifest_path" || {
    ! wz_on || return 2
    return 1
  }

  # Two-user deployment: opened once by the hardened reader, and refused is
  # "cannot read", never "no manifest".
  if ! wz_view "$manifest_path"; then
    echo "manifest-read: refused: $manifest_path" >&2
    return 2
  fi
  if ! jq -es '.[]' "$_WZ_PATH" >/dev/null 2>&1; then
    echo "manifest-read: malformed JSON in $manifest_path" >&2
    return 2
  fi

  jq -r --arg f "$field" 'if has($f) then (.[$f] | tostring) else empty end' "$_WZ_PATH"
  return 0
}

# get_ticket_manifest_field <TID> <field>
get_ticket_manifest_field() {
  local tid="$1" field="$2"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3

  if ! [[ "$tid" =~ $_MANIFEST_ID_RE ]]; then
    echo "manifest-read: invalid ticket ID '$tid'" >&2
    return 3
  fi

  local init init_rc=0
  init=$(_manifest_initiative_for_ticket "$tid") || init_rc=$?
  [ "$init_rc" -eq 0 ] || return "$init_rc"

  if ! [[ "$init" =~ $_MANIFEST_ID_RE ]]; then
    echo "manifest-read: invalid initiative value '$init' for $tid" >&2
    return 3
  fi

  local manifest_path="$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
  [ -f "$manifest_path" ] || _manifest_absent "$manifest_path" || return $?

  _manifest_read_field "$manifest_path" "$field"
}

# get_epic_manifest_field <EPIC> <field>
get_epic_manifest_field() {
  local epic="$1" field="$2"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3

  if ! [[ "$epic" =~ $_MANIFEST_ID_RE ]]; then
    echo "manifest-read: invalid epic ID '$epic'" >&2
    return 3
  fi

  local manifest_path="$repos_root/.ticket-auto/initiatives/$epic/epic/manifest.json"
  [ -f "$manifest_path" ] || _manifest_absent "$manifest_path" || return $?

  _manifest_read_field "$manifest_path" "$field"
}

# ticket_manifest_exists <TID> — exit 0 if a ticket manifest file exists, 1
# if none does. 2 (two-user deployment only): the index entry or the manifest
# is there and is no file control reads, so a caller must not write a new one.
ticket_manifest_exists() {
  local tid="$1"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || return 3

  local init
  init=$(_manifest_initiative_for_ticket "$tid") || return $?
  [[ "$init" =~ $_MANIFEST_ID_RE ]] || return 3

  local _tme_path="$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
  # A linked manifest is "no manifest" here as it is for the field read
  # (_manifest_read_field).
  _manifest_guard "$_tme_path" 2>/dev/null || {
    ! wz_on || return 2
    return 1
  }
  _manifest_there "$_tme_path"
}

# epic_manifest_exists <EPIC> — exit 0 if an epic manifest file exists; 1 and
# 2 as ticket_manifest_exists.
epic_manifest_exists() {
  local epic="$1"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$epic" =~ $_MANIFEST_ID_RE ]] || return 3

  local _eme_path="$repos_root/.ticket-auto/initiatives/$epic/epic/manifest.json"
  _manifest_there "$_eme_path"
}

# _manifest_canonical_epic <repos_root> <EPIC>
# Prints the real directory name behind initiatives/<EPIC>/epic — <EPIC>
# itself unless an operator symlink (#524 workaround) points elsewhere
# under initiatives/. Falls back to <EPIC> when it cannot be resolved.
_manifest_canonical_epic() {
  local repos_root="$1" epic="$2" base real
  base=$(cd "$repos_root/.ticket-auto/initiatives" 2>/dev/null && pwd -P) || base=""
  real=$(cd "$repos_root/.ticket-auto/initiatives/$epic/epic" 2>/dev/null && pwd -P) || real=""
  real="${real%/epic}"
  if [ -n "$base" ] && [ "${real%/*}" = "$base" ] && [[ "${real##*/}" =~ $_MANIFEST_ID_RE ]]; then
    echo "${real##*/}"
  else
    echo "$epic"
  fi
}

# _manifest_epic_files <initiatives dir> — the epic manifests below it, one a
# line. Two-user deployment: the name each initiative's manifest would have,
# so that one hidden by a link or by a folder without permission is asked for
# and refused, not left out.
_manifest_epic_files() {
  if wz_on; then
    find "$1" -mindepth 1 -maxdepth 1 -printf '%p/epic/manifest.json\n' 2>/dev/null
  else
    find "$1" -mindepth 3 -maxdepth 3 -type f -path '*/epic/manifest.json' 2>/dev/null
  fi
}

# resolve_ticket_epic <TID> [candidate...]
# Prints the epic id (the directory name under initiatives/ that holds
# epic/manifest.json) a ticket belongs to. GitHub #524: no single id a
# caller holds is reliably that directory name — the tracker's parent UUID
# never is, and a planner child's `initiative` (INIT-<n>) has no epic/ of
# its own because EpicGen writes the epic manifest under the epic's
# identifier. Resolution order, first hit wins:
#   1. each non-empty <candidate> (e.g. parent identifier, parent UUID) that
#      has an epic manifest;
#   2. the ticket manifest's `initiative`, when it is itself an epic;
#   3. the epic whose manifest lists <TID> in children[] — the relation
#      TicketGen's add_epic_manifest_child records. Real directories are
#      scanned (find does not follow symlinks), so operator workaround
#      symlinks never shadow the real epic id.
# Exit 0 → id printed; 1 → no epic found; 2 → a manifest was refused
# (manifest_refused), so the epic is unknown; 3 → REPOS_ROOT unset / bad TID.
resolve_ticket_epic() {
  local tid="$1"
  shift
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || return 3

  local cand cand_rc
  for cand in "$@"; do
    [ -n "$cand" ] || continue
    cand_rc=0
    epic_manifest_exists "$cand" 2>/dev/null || cand_rc=$?
    ! manifest_refused "$cand_rc" || return 2
    if [ "$cand_rc" -eq 0 ]; then
      _manifest_canonical_epic "$repos_root" "$cand"
      return 0
    fi
  done

  local init init_rc=0
  init=$(get_ticket_manifest_field "$tid" initiative 2>/dev/null) || init_rc=$?
  ! manifest_refused "$init_rc" || return 2
  [ "$init_rc" -eq 0 ] || init=""
  case "$init" in "" | null | _adhoc) ;; *)
    cand_rc=0
    epic_manifest_exists "$init" 2>/dev/null || cand_rc=$?
    ! manifest_refused "$cand_rc" || return 2
    if [ "$cand_rc" -eq 0 ]; then
      _manifest_canonical_epic "$repos_root" "$init"
      return 0
    fi
    ;;
  esac

  local base="$repos_root/.ticket-auto/initiatives" m epic none=1
  [ -d "$base" ] || _manifest_absent "$base" || return $?
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    epic="${m#"$base"/}"
    epic="${epic%%/*}"
    case "$epic" in _*) continue ;; esac
    [[ "$epic" =~ $_MANIFEST_ID_RE ]] || continue
    # A link to another initiative here is listed by that one's own name.
    if { [ -L "$base/$epic" ] || [ -L "$base/$epic/epic" ]; } &&
      [ "$(_manifest_canonical_epic "$repos_root" "$epic")" != "$epic" ]; then
      continue
    fi
    # Refused: the ticket may be this epic's, so "none" is not known.
    wz_view "$m" || {
      none=2
      continue
    }
    if jq -es --arg t "$tid" '.[] | (.children // []) | index($t) != null' "$_WZ_PATH" >/dev/null 2>&1; then
      echo "$epic"
      return 0
    fi
  done < <(_manifest_epic_files "$base" | sort)
  if wz_on && ! { [ -r "$base" ] && [ -x "$base" ]; }; then none=2; fi
  return "$none"
}

# get_ticket_manifest_path <TID> — prints the ticket manifest path whether
# or not it exists yet (for writers). Exit 1 if no initiative index entry.
get_ticket_manifest_path() {
  local tid="$1"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || return 3

  local init
  init=$(_manifest_initiative_for_ticket "$tid") || return $?
  [[ "$init" =~ $_MANIFEST_ID_RE ]] || return 3

  echo "$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
}

# get_epic_manifest_path <EPIC> — prints the epic manifest path whether or
# not it exists yet (for writers).
get_epic_manifest_path() {
  local epic="$1"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$epic" =~ $_MANIFEST_ID_RE ]] || return 3

  echo "$repos_root/.ticket-auto/initiatives/$epic/epic/manifest.json"
}

# _mr_field5 — join pipe-delimited fields 5..NF (JSON/messages contain `|`).
_mr_field5() {
  awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'
}

# ticket_pipeline_pr_ref <LOG_FILE>
# Prints "<lineno>\t<pr_num>\t<repo>" for the most recent PR this ticket's
# pipeline log names, or nothing when the log names no PR at all. The latest
# `META|pr-created` (lib/pr-evidence.sh, JSON {pr,url,repo}) wins;
# `PR-REVIEW|checkout-pr|done|<n>` (ticket-pr-review) is the fallback when no
# pr-created line exists — the same precedence run-summary.sh uses for the
# `run` event's `pr`, so this names the PR merge-poll.sh actually polls.
# Reads the WHOLE log, not just the last run's
# window: a resumed run that never re-entered VERIFY/PR-REVIEW still owns the
# PR an earlier run of the same ticket opened. Returns 0; 2 when control was
# refused the log (two-user deployment): which PR it names is not known.
ticket_pipeline_pr_ref() {
  local log_file="$1" log_view
  wz_view "$log_file" || return 2
  log_view="$_WZ_PATH"
  [ -f "$log_file" ] || return 0

  local created_line checkout_line
  # A real record always beats a backfilled one (`"backfill":true`, written
  # by lib/pr-evidence.sh's verified finalize-time backfill, GitHub #525).
  created_line=$(grep -n '|META|pr-created|info|' "$log_view" 2>/dev/null | grep -v '"backfill":true' | tail -1) || created_line=""
  [ -n "$created_line" ] ||
    created_line=$(grep -n '|META|pr-created|info|' "$log_view" 2>/dev/null | tail -1) || created_line=""
  checkout_line=$(grep -n '|PR-REVIEW|checkout-pr|done|' "$log_view" 2>/dev/null | tail -1) || checkout_line=""

  local c_ln="" c_pr="" c_repo="" k_ln="" k_pr="" c_json=""
  if [ -n "$created_line" ]; then
    c_ln="${created_line%%:*}"
    c_json=$(printf '%s\n' "${created_line#*:}" | _mr_field5) || c_json=""
    c_pr=$(printf '%s' "$c_json" | jq -r '(.pr // empty) | tostring' 2>/dev/null | grep -oE '^[0-9]+$') || c_pr=""
    c_repo=$(printf '%s' "$c_json" | jq -r '.repo // empty' 2>/dev/null) || c_repo=""
    [ -n "$c_pr" ] || c_ln=""
  fi
  if [ -n "$checkout_line" ]; then
    k_ln="${checkout_line%%:*}"
    k_pr=$(printf '%s\n' "${checkout_line#*:}" | _mr_field5 | grep -oE '[0-9]+' | head -1) || k_pr=""
    [ -n "$k_pr" ] || k_ln=""
  fi

  if [ -n "$c_ln" ]; then
    # The reference line is the EARLIEST line naming this PR (a pr-created
    # record or a checkout-pr line with the same number), not the latest
    # record: pipeline-finalize.sh backfills pr-created just before the
    # outcome (GitHub #525), after any merge-decision line of the same run,
    # and the merge-record check below only looks after this line.
    local first_ln
    first_ln=$(awk -F'|' -v n="$c_pr" '
      { s=$5; for(i=6;i<=NF;i++) s=s"|"$i }
      $2 == "META" && $3 == "pr-created" && s ~ ("\"pr\":" n "[,}]") { print NR; exit }
      $2 == "PR-REVIEW" && $3 == "checkout-pr" && $4 == "done" {
        if (match(s, /[0-9]+/) && substr(s, RSTART, RLENGTH) == n) { print NR; exit }
      }' "$log_view" 2>/dev/null) || first_ln=""
    [ -n "$first_ln" ] && [ "$first_ln" -lt "$c_ln" ] && c_ln="$first_ln"
    printf '%s\t%s\t%s\n' "$c_ln" "$c_pr" "$c_repo"
  elif [ -n "$k_ln" ]; then
    printf '%s\t%s\t\n' "$k_ln" "$k_pr"
  fi
  return 0
}

# ticket_pipeline_pr_refs <LOG_FILE>
# The pull requests a multi-repo ticket must have merged (GitHub #1075): one
# line "<lineno>\t<pr_num>\t<repo>" per repository the log's `META|pr-created`
# records name, for the latest record of that repository (a later pull request
# of the same repository replaces an earlier one; a real record beats a
# backfilled one). <lineno> is the first line that names the pair.
# Prints nothing when the records name fewer than two repositories: that
# ticket is judged by ticket_pipeline_pr_ref alone, as before.
# A person leaves out a pull request that was recorded by mistake with a line
# after it: `META|manual-merge|info|not-needed <owner/repo>#<n>`. When every
# one is left out, nothing is printed.
# Returns 0; 2 when control was refused the log.
ticket_pipeline_pr_refs() {
  local log_file="$1"
  wz_view "$log_file" || return 2
  [ -f "$log_file" ] || return 0
  grep -nE '^[^|]*\|META\|(pr-created\|info\||manual-merge\|info\|not-needed )' "$_WZ_PATH" 2>/dev/null |
    jq -Rrs '
      [split("\n")[] | capture("^(?<ln>[0-9]+):[^|]*\\|META\\|(?<k>[a-z-]+)\\|info\\|(?<m>.*)$")
        | .ln |= tonumber] as $l
      | [$l[] | select(.k == "manual-merge")
          | .ln as $ln | .m | capture("^not-needed (?<repo>[^ #]+)#(?<pr>[0-9]+)")
          | {ln: $ln, id: ((.repo | ascii_downcase) + "#" + .pr)}] as $out
      | [$l[] | select(.k == "pr-created")
          | .ln as $ln | .m | fromjson? | objects
          | {ln: $ln, pr: ((.pr // "") | tostring), repo: ((.repo // "") | tostring),
             bf: (.backfill == true)}
          | select((.pr | test("^[0-9]+$")) and .repo != "")
          | . + {key: (.repo | ascii_downcase)} | . + {id: (.key + "#" + .pr)}] as $rows
      | if ([$rows[].key] | unique | length) < 2 then empty else
          $rows | map(select(. as $r | any($out[]; .id == $r.id and .ln > $r.ln) | not))
          | group_by(.key)[]
          | ((map(select(.bf | not)) | max_by(.ln)) // max_by(.ln)) as $r
          | [(map(select(.id == $r.id) | .ln) | min), $r.pr, $r.repo] | @tsv
        end' 2>/dev/null || true
  return 0
}

# _mr_want_base <log view> <owner/repo> — the base a merge of this repo's pull
# request must have: repo_branch_for_ticket (lib/env-branches.sh) over the
# last META|branch-context line's base=, source= and env=. An environment repo
# of REPO_ENV_BRANCHES has its own branch, so a merge into its work branch is
# a merge, not merged-other-base. Nothing printed: no base recorded.
_mr_want_base() {
  local log_view="$1" repo="$2" bctx base src env
  bctx=$(grep '|META|branch-context|info|' "$log_view" 2>/dev/null | tail -1 | _mr_field5 |
    tr ';' '\n') || bctx=""
  base=$(sed -n 's/^base=//p' <<<"$bctx" | head -1)
  [ -n "$base" ] || return 0
  src=$(sed -n 's/^source=//p' <<<"$bctx" | head -1)
  env=$(sed -n 's/^env=//p' <<<"$bctx" | head -1)
  if [ -z "$repo" ] || ! declare -f repo_branch_for_ticket >/dev/null 2>&1; then
    printf '%s\n' "$base"
    return 0
  fi
  repo_branch_for_ticket "$repo" --base "$base" --source "$src" --env "$env" ||
    printf '%s\n' "$base"
}

# _mr_multi_merge_state <TID> <workspace> <log view> <refs>
# ticket_pipeline_merge_state for a multi-repo ticket: <refs> is what
# ticket_pipeline_pr_refs printed. Each pull request is judged by the same
# evidence as a single one, with merge events matched by repository and
# number. `merged` only when all are; else the first of closed,
# merged-other-base, open, unknown that one of them is. The log's own
# `merge-decision|done|merged` names no pull request: it counts for the one
# the last `checkout-pr` before it names, and not at all when two
# repositories use that number. A `manual-merge` or `pr-merged` line counts
# only for the pull request it names as <owner/repo>#<n>.
_mr_multi_merge_state() {
  local tid="$1" workspace="$2" log_view="$3" refs="$4"
  local runs_file="$workspace/runs.jsonl" runs_view want_base
  wz_view "$runs_file" || {
    echo "unknown"
    return 1
  }
  runs_view="$_WZ_PATH"

  local ln pr repo seen state base uniq states=" "
  while IFS=$'\t' read -r ln pr repo; do
    seen=""
    want_base=$(_mr_want_base "$log_view" "$repo")
    if [ -f "$runs_file" ]; then
      seen=$(jq -rRs --arg tid "$tid" --arg pr "$pr" --arg repo "$repo" '
        [split("\n")[] | fromjson? | objects
          | select(.kind == "merge" and .tid == $tid and ((.pr // "") | tostring) == $pr
              and ((.repo // "") | tostring | ascii_downcase) == ($repo | ascii_downcase))
          | select(.state == "merged" or .state == "open" or .state == "closed")]
        | (map(select(.state == "merged")) | last) as $m
        | if $m != null then "merged\t\($m.base // "")"
          elif length > 0 then "\(last.state)\t"
          else empty end' "$runs_view" 2>/dev/null) || seen=""
    fi
    state=$(printf '%s\n' "$seen" | cut -f1)
    base=$(printf '%s\n' "$seen" | cut -f2)
    if [ "$state" = merged ] && [ -n "$base" ] && [ -n "$want_base" ] && [ "$base" != "$want_base" ]; then
      state=merged-other-base
    elif [ -z "$state" ]; then
      uniq=$(printf '%s\n' "$refs" | cut -f2 | grep -cx -- "$pr") || uniq=0
      state=unknown
      if awk -F'|' -v from="$ln" -v n="$pr" -v uniq="$uniq" -v want="$repo#$pr" '
        function names(msg, w, i, c) {
          c = split(tolower(msg), w, /[ \t,;()]+/)
          for (i = 1; i <= c; i++) if (w[i] == tolower(want)) return 1
          return 0
        }
        $2 == "PR-REVIEW" && $3 == "checkout-pr" && $4 == "done" { cur = $5; gsub(/[^0-9]/, "", cur) }
        NR <= from { next }
        $2 == "META" && ($3 == "pr-merged" || $3 == "manual-merge") && $5 !~ /^not-needed/ && names($5) { ok = 1 }
        $2 == "PR-REVIEW" && $3 == "merge-decision" && $4 == "done" && $5 ~ /^merged/ && uniq == 1 && cur == n { ok = 1 }
        END { exit !ok }' "$log_view" 2>/dev/null; then
        state=merged
      fi
    fi
    states="$states$state "
  done <<<"$refs"

  for state in closed merged-other-base open unknown; do
    case "$states" in *" $state "*)
      echo "$state"
      return 1
      ;;
    esac
  done
  echo "merged"
  return 0
}

# ticket_pipeline_pr_repo <LOG_FILE> <PR_NUMBER>
# The repository of pull request <PR_NUMBER>, from every `META|pr-created`
# record of the log. Prints one line, "<status>\t<repo>":
#   one        exactly one repository is recorded for this number
#   none       no record names a repository for it, and the records name at
#              most one repository in all (a single-repository ticket: the
#              caller may leave --repo out)
#   ambiguous  the number is recorded in two repositories, or it is recorded
#              in none while the log names more than one. The caller must not
#              act on the pull request: with no --repo, gh would pick
#              whichever repository the process stands in. Also the answer
#              for a log control was refused (two-user deployment).
# Always returns 0.
ticket_pipeline_pr_repo() {
  local log_file="$1" pr="$2" rows="" matched="" n_all=0 n_match=0
  wz_view "$log_file" || {
    printf 'ambiguous\t\n'
    return 0
  }
  if [ -f "$log_file" ]; then
    rows=$(grep '|META|pr-created|info|' "$_WZ_PATH" 2>/dev/null | _mr_field5 |
      jq -Rr 'fromjson? | select(type == "object") | select((.repo // "") != "")
              | [((.pr // "") | tostring), .repo] | @tsv' 2>/dev/null) || rows=""
  fi
  if [ -n "$rows" ]; then
    n_all=$(printf '%s\n' "$rows" | cut -f2 | sort -u | grep -c .) || n_all=0
    matched=$(printf '%s\n' "$rows" | awk -F'\t' -v n="$pr" '$1 == n { print $2 }' | sort -u) || matched=""
    [ -z "$matched" ] || n_match=$(printf '%s\n' "$matched" | grep -c .) || n_match=0
  fi
  if [ "$n_match" -eq 1 ]; then
    printf 'one\t%s\n' "$matched"
  elif [ "$n_match" -gt 1 ] || [ "$n_all" -gt 1 ]; then
    printf 'ambiguous\t\n'
  else
    printf 'none\t\n'
  fi
  return 0
}

# ticket_pipeline_merge_state <TID> [workspace]
# A ticket whose log records pull requests in two or more repositories needs
# every one of them merged (ticket_pipeline_pr_refs, GitHub #1075); below,
# "its PR" is then each of them.
# The single merge-aware terminal check (GitHub #412). Prints one state word
# and returns 0 when TID counts as finished for anything that waits on it
# (blocked-by resolution, epic integration readiness), 1 otherwise:
#
#   not-complete       rc 1  no pipeline log, or its last outcome is not
#                            `completed:*` (held:/stopped:/dead-letter, or no
#                            outcome yet — "blocker with no pipeline log yet
#                            is unsatisfied", ticket-local-manifest spec),
#                            or a new run (`META|run-id`) started after its
#                            last `completed:*` outcome and wrote none yet
#   no-pr              rc 0  completed, and the log names no PR at all (a
#                            no-code ticket) — unchanged from before #412
#   merged             rc 0  completed, and its PR is merged
#   cancelled          rc 1  the ticket's manifest stage is Canceled (retired
#                            through /ticket-cancel, GitHub #770). Checked
#                            first, before any log evidence: a cancelled
#                            blocker never releases a dependent, even when an
#                            earlier run of it completed and merged. A person
#                            decides what its dependents do.
#   open               rc 1  completed, but its PR is still open. A run that
#                            leaves the merge to a human (manual autonomy, an
#                            epic Merge Policy) writes `completed: STEP_6`
#                            exactly like one that merged.
#   closed             rc 1  completed, but its PR was closed unmerged
#   merged-other-base  rc 1  merged, but into a branch other than the `base=`
#                            the ticket's own `META|branch-context` recorded
#   unknown            rc 1  completed with a PR whose merge state cannot be
#                            determined — fail safe: never release on missing
#                            evidence (CLAUDE.md "Tracker read failure policy").
#                            Also a pull request record that names no number
#                            (a torn line) with no readable record after it.
#
# Merge evidence, strongest first:
#   1. `merge` events for this tid + PR number in `{workspace}/runs.jsonl`,
#      written by lib/merge-poll.sh (the one merge-truth implementation) from
#      pipeline-finalize.sh's one-shot post-outcome sweep and from fleetd's
#      periodic sweep — which keeps re-polling an open PR, so a human merge is
#      recorded here with no new pipeline run. A `merged` observation wins
#      outright (a merge cannot be undone); otherwise the latest `open` or
#      `closed` observation decides. `stale`/`unknown`/`unknown-repo` carry no
#      state and fall through. Malformed lines are skipped, never fatal.
#   2. The pipeline log's own record of a merge AFTER the PR reference: a
#      `PR-REVIEW|merge-decision|done|merged` line (ticket-pr-review's direct
#      merge) or a human's `META|manual-merge` / `META|pr-merged` annotation.
#      Consulted only when gh observed nothing decisive — an `open`
#      observation, always taken after the run ended, outranks the log.
#
# Under an epic directive the PR's base IS the epic branch (branch-resolve.sh:
# BASE_BRANCH = the directive's Branch), so `merged` here means merged into
# that branch — exactly what a sibling, or the epic's integration PR, needs.
# The base check compares the merge event's `base` against the log's recorded
# `base=`; either side absent (evidence predating the field) skips the check.
# The default workspace is the anchored per-ticket state dir (lib/log-dir.sh,
# state-root-anchor), else today's ${FLEET_PIPELINE_LOG_DIR:-./logs}.
ticket_pipeline_merge_state() { _mr_merge_state 0 "$@"; }

# _mr_pr_record_unread <log view> — 0 when the last `META|pr-created` line
# that is no JSON object with a whole-number `pr` comes after every readable
# one and every `manual-merge|info|not-needed <owner/repo>#<n>` line. Also 0
# when such lines are there and cannot be judged (jq failed).
_mr_pr_record_unread() {
  local lines verdict log_view="$1"
  lines=$(grep -nE '^[^|]*\|META\|(pr-created\|info\||manual-merge\|info\|not-needed )' "$log_view" 2>/dev/null) || return 1
  [ -n "$lines" ] || return 1
  verdict=$(printf '%s\n' "$lines" | jq -Rrs '
    [split("\n")[] | capture("^(?<ln>[0-9]+):[^|]*\\|META\\|(?<k>[a-z-]+)\\|info\\|(?<m>.*)$")
      | .ln |= tonumber
      | . + {ok: (if .k == "manual-merge" then (.m | test("^not-needed [^ #]+#[0-9]+"))
                  else ((.m | (try fromjson catch null)) as $o
                    | ($o | type) == "object" and (($o.pr // "") | tostring | test("^[0-9]+$")))
                  end)}] as $l
    | ([$l[] | select(.k == "pr-created" and (.ok | not)) | .ln] | max) as $bad
    | ([$l[] | select(.ok) | .ln] | max) as $good
    | if $bad != null and ($good == null or $bad > $good) then "unread" else "read" end' 2>/dev/null) || verdict=""
  [ "$verdict" != "read" ]
}

# ticket_pipeline_pr_merge_state <TID> [workspace]
# The same words by the same evidence, for a caller that asks about the pull
# request while the ticket is still in flight (flow.sh's uat-pass): the last
# outcome is not looked at, so a log with a pull request and no `completed:*`
# outcome answers open, merged, unknown and so on, never not-complete.
# not-complete is then only "no readable log". Two answers are unknown for
# both callers: a `META|pr-created` record that names no number with no
# readable record or not-needed line after it (also beside a merged or an
# open pull request), and a log whose pull request record names no number
# (a torn `META|pr-created` line, or a `PR-REVIEW|checkout-pr|done` line
# with none). Only a log with no pull request line at all is no-pr.
ticket_pipeline_pr_merge_state() { _mr_merge_state 1 "$@"; }

_mr_merge_state() { # any_outcome(0|1) tid [workspace]
  local _any_outcome="$1"
  shift
  local tid="$1"
  local workspace="${2:-}"
  if [ -z "$workspace" ]; then
    if declare -f ticket_log_dir_or >/dev/null 2>&1; then
      workspace=$(ticket_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")
    else
      workspace="${FLEET_PIPELINE_LOG_DIR:-./logs}"
    fi
  fi
  local log_file="$workspace/${tid}-pipeline.log"

  # Cancelled (GitHub #770) — the manifest decides, whatever the log says.
  local _ms_cancelled=0
  ticket_is_cancelled "$tid" || _ms_cancelled=$?
  if [ "$_ms_cancelled" -eq 0 ]; then
    echo "cancelled"
    return 1
  elif [ "$_ms_cancelled" -eq 2 ]; then
    # Refused: it may be cancelled, so it releases nothing.
    echo "unknown"
    return 1
  fi

  # A log that is a symbolic link is not read: it is "not complete", so a
  # planted link never releases a dependent or completes an epic. A regular
  # file is read exactly as before.
  if [ -L "$log_file" ] || [ ! -f "$log_file" ] || ! wz_view "$log_file"; then
    echo "not-complete"
    return 1
  fi
  local log_view="$_WZ_PATH"

  local last_outcome_line last_outcome _mr_complete=0
  last_outcome_line=$(grep -n '|META|outcome|info|' "$log_view" 2>/dev/null | tail -1) || last_outcome_line=""
  last_outcome=$(printf '%s\n' "${last_outcome_line#*:}" | _mr_field5) || last_outcome=""
  case "$last_outcome" in
  "completed:"*)
    # A run that started after that outcome (`META|run-id`, written at every
    # run start) has not finished: the ticket is in work again, so nothing
    # that waits on it goes on until the new run writes its own outcome.
    # Limit: only a `completed:` outcome of that run ends this. A run that
    # ends held or stopped, or is interrupted, leaves the ticket not done
    # for its dependents until a later run completes.
    # Only a new run does this. Fleet's terminal classifier also drops the
    # outcome for a phase line or a gate-stop with no new run; a person's
    # UAT check writes those on a merged ticket, and nothing would end "not
    # complete" for its dependents. The table of both rules:
    # lib/tests/fixtures/terminal-rule/table.tsv.
    if ! tail -n "+$((${last_outcome_line%%:*} + 1))" "$log_view" 2>/dev/null |
      grep -qE '^[^|]*\|META\|run-id\|'; then
      _mr_complete=1
    fi
    ;;
  esac
  if [ "$_mr_complete" != 1 ] && [ "$_any_outcome" != 1 ]; then
    echo "not-complete"
    return 1
  fi

  # A `META|pr-created` record that names no pull request number, with no
  # readable record and no `manual-merge|info|not-needed` line after it, is
  # a pull request that is not known, for a finished ticket too: an earlier
  # line may name a pull request that is still open. A later readable
  # record takes its place, so a torn line never holds a ticket for good.
  if _mr_pr_record_unread "$log_view"; then
    echo "unknown"
    return 1
  fi

  local pr_refs
  pr_refs=$(ticket_pipeline_pr_refs "$log_file") || {
    echo "unknown"
    return 1
  }
  if [ -n "$pr_refs" ]; then
    _mr_multi_merge_state "$tid" "$workspace" "$log_view" "$pr_refs"
    return
  fi

  local pr_ref
  pr_ref=$(ticket_pipeline_pr_ref "$log_file") || {
    echo "unknown"
    return 1
  }
  if [ -z "$pr_ref" ]; then
    # A pull request record that is there and names no number is not "no
    # pull request": it is not known. no-pr is a log with no such line.
    if grep -qE '^[^|]*\|(META\|pr-created\|info|PR-REVIEW\|checkout-pr\|done)\|' "$log_view" 2>/dev/null; then
      echo "unknown"
      return 1
    fi
    echo "no-pr"
    return 0
  fi

  local pr_ln pr_num
  pr_ln=$(printf '%s\n' "$pr_ref" | cut -f1)
  pr_num=$(printf '%s\n' "$pr_ref" | cut -f2)

  # ── 1. merge-poll observations in runs.jsonl ─────────────────────────────
  local runs_file="$workspace/runs.jsonl" gh_line="" gh_state="" gh_base=""
  # Refused: what GitHub said is not known, and the log may not stand in.
  wz_view "$runs_file" || {
    echo "unknown"
    return 1
  }
  if [ -f "$runs_file" ]; then
    gh_line=$(jq -rRs --arg tid "$tid" --arg pr "$pr_num" '
      [split("\n")[] | fromjson? | objects
        | select(.kind == "merge" and .tid == $tid and ((.pr // "") | tostring) == $pr)
        | select(.state == "merged" or .state == "open" or .state == "closed")]
      | (map(select(.state == "merged")) | last) as $m
      | if $m != null then "merged\t\($m.base // "")"
        elif length > 0 then "\(last.state)\t"
        else empty end
    ' "$_WZ_PATH" 2>/dev/null) || gh_line=""
    gh_state=$(printf '%s\n' "$gh_line" | cut -f1)
    gh_base=$(printf '%s\n' "$gh_line" | cut -f2)
  fi

  case "$gh_state" in
  merged)
    local want_base
    want_base=$(_mr_want_base "$log_view" "$(printf '%s\n' "$pr_ref" | cut -f3)")
    if [ -n "$gh_base" ] && [ -n "$want_base" ] && [ "$gh_base" != "$want_base" ]; then
      echo "merged-other-base"
      return 1
    fi
    echo "merged"
    return 0
    ;;
  open | closed)
    echo "$gh_state"
    return 1
    ;;
  esac

  # ── 2. the pipeline's own merge record, after the PR reference ──────────
  # (`manual-merge|info|not-needed ...` leaves a pull request out; it is no
  # merge record, #1075.)
  # Anchored at the line's own fields (`^[^|]*\|`): text inside a message
  # field never counts as a record.
  if grep -qE '^[^|]*\|PR-REVIEW\|merge-decision\|done\|merged|^[^|]*\|META\|(manual-merge|pr-merged)\|' \
    < <(tail -n "+$((pr_ln + 1))" "$log_view" 2>/dev/null |
      grep -vE '^[^|]*\|META\|manual-merge\|[a-z]*\|not-needed'); then
    echo "merged"
    return 0
  fi

  echo "unknown"
  return 1
}

# ticket_pipeline_terminal_done <TID> [workspace]
# True when TID is genuinely finished for anything that waits on it — the
# single shared check behind ticket-auto-pipeline's epic_branch_children_done
# and fleet-controller's blocked-by resolution (fleet-dispatch.sh,
# detect_blocked_by). Never a live tracker fetch. A thin wrapper over
# ticket_pipeline_merge_state above: a `completed:*` outcome alone used to be
# enough, which released dependents while a PR a human still had to merge sat
# open (GitHub #412). A caller that wants to say WHY a blocker is not done
# calls ticket_pipeline_merge_state directly for the state word.
ticket_pipeline_terminal_done() {
  ticket_pipeline_merge_state "$@" >/dev/null
}

# ticket_is_cancelled <TID>
# Exit 0 when the ticket's manifest stage is Canceled — retired through the
# `cancel` trigger (GitHub #770). Exit 1 otherwise, including no manifest, an
# unset REPOS_ROOT or an unreadable manifest: absence of evidence is never
# "cancelled". Exit 2 instead of 1 when the manifest was refused
# (manifest_refused): the answer is then not known. Manifest only, no
# tracker read.
ticket_is_cancelled() {
  local stage="" rc=0
  stage=$(get_ticket_manifest_field "$1" stage 2>/dev/null) || rc=$?
  ! manifest_refused "$rc" || return 2
  [ "$rc" -eq 0 ] || stage=""
  [ "$stage" = "Canceled" ]
}

# ticket_is_ready <TID>
# Pure cache read of the manifest's `ready.status` — never triggers a live
# computation (dor-readiness-gate-foundation). A consumer that must not
# permanently treat a never-scanned ticket as blocked uses
# ensure_ticket_readiness (lib/dor-check.sh) instead.
# Exit 0 ready; 1 not ready (field absent, or any other value, manifest
# exists); 2 no manifest at all (distinct from 1, per ticket-local-manifest
# spec); 3 usage error (invalid ticket ID, REPOS_ROOT unset, or malformed
# manifest JSON) — propagated from get_ticket_manifest_field's own 2/3.
# Every command substitution below is guarded with `|| rc=$?` per the set -e
# bare-assignment trap (gate-check.sh and flow.sh both set errexit).
ticket_is_ready() {
  local tid="$1"
  local ready_json rc=0
  ready_json=$(get_ticket_manifest_field "$tid" ready) || rc=$?
  case "$rc" in
  0) ;;
  1) return 2 ;; # no manifest at all
  *) return 3 ;; # malformed JSON (2) or invalid id/REPOS_ROOT unset (3)
  esac

  [ -n "$ready_json" ] || return 1

  local status
  status=$(echo "$ready_json" | jq -r '.status // empty' 2>/dev/null) || status=""
  [ "$status" = "ready" ]
}

# ticket_is_planned <TID>
# Exit 0 iff the manifest's `initiative` names a real initiative rather
# than the reserved `_adhoc` value ensure_ticket_manifest writes for a
# ticket with no planner-assigned initiative. `ensure_ticket_manifest`
# writes `_adhoc` only to the initiative index, not to the manifest's own
# `initiative` field — that field is left as JSON `null` for an ad-hoc
# ticket, and get_ticket_manifest_field's `tostring` renders JSON null as
# the literal string "null", not empty — so both "null" and "_adhoc" (in
# case a caller ever writes the reserved value directly into the field) are
# treated as not-planned, alongside a genuinely absent/empty field.
# Exit 1 not planned; propagates get_ticket_manifest_field's 1/2/3 for no
# manifest / malformed JSON / usage error.
ticket_is_planned() {
  local tid="$1"
  local init rc=0
  init=$(get_ticket_manifest_field "$tid" initiative) || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  case "$init" in
  "" | "null" | "_adhoc") return 1 ;;
  *) return 0 ;;
  esac
}

# ticket_dispatch_blocked_by_flags <TID>
# Exit 0 iff the manifest's `flags` array contains `needs-info`. Always a
# live read against the manifest's current `flags` — never satisfied from
# the cached `ready` object — so clearing the flag un-gates a ticket
# immediately regardless of readiness-cache staleness. Exit 1 flag absent;
# propagates get_ticket_manifest_field's 1/2/3 for no manifest / malformed
# JSON / usage error.
ticket_dispatch_blocked_by_flags() {
  local tid="$1"
  local flags_json rc=0
  flags_json=$(get_ticket_manifest_field "$tid" flags) || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"

  [ -n "$flags_json" ] || return 1
  echo "$flags_json" | jq -e 'type == "array" and (index("needs-info") != null)' \
    >/dev/null 2>&1
}

# ── Self-test mode ────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "Running self-tests..."
  tmp=$(mktemp -d)
  export REPOS_ROOT="$tmp"

  mkdir -p "$tmp/.ticket-auto/initiatives/_index"
  mkdir -p "$tmp/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner"
  mkdir -p "$tmp/.ticket-auto/initiatives/INIT-1/epic"
  echo "INIT-1" >"$tmp/.ticket-auto/initiatives/_index/TEST-1.initiative"
  echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"stage":"Ready","flags":["needs-info"],"rev":3,"pending_event":{"event":"appraise-complete","data":{}}}' \
    >"$tmp/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
  echo '{"branch":"epic/init-1","uat_policy":"epic","merge_policy":"manual","children":["TEST-1"]}' \
    >"$tmp/.ticket-auto/initiatives/INIT-1/epic/manifest.json"

  [ "$(get_ticket_manifest_field TEST-1 type)" = "bug" ] && echo "✓ ticket field read" || echo "✗ ticket field read"
  [ "$(get_ticket_manifest_field TEST-1 dispatch)" = "false" ] && echo "✓ explicit false preserved" || echo "✗ explicit false lost"
  get_ticket_manifest_field TEST-1 outcome_label >/dev/null
  [ "$?" = "0" ] && echo "✓ absent field is exit 0" || echo "✗ absent field should be exit 0"
  get_ticket_manifest_field NOPE-1 type >/dev/null 2>&1
  [ "$?" = "1" ] && echo "✓ missing manifest is exit 1" || echo "✗ missing manifest should be exit 1"
  [ "$(get_epic_manifest_field INIT-1 branch)" = "epic/init-1" ] && echo "✓ epic field read" || echo "✗ epic field read"

  [ "$(get_ticket_manifest_field TEST-1 flags)" = '["needs-info"]' ] && echo "✓ flags field read" || echo "✗ flags field read"
  [ "$(get_ticket_manifest_field TEST-1 rev)" = "3" ] && echo "✓ rev field read" || echo "✗ rev field read"
  [ "$(get_ticket_manifest_field TEST-1 pending_event)" = '{"event":"appraise-complete","data":{}}' ] && echo "✓ pending_event field read" || echo "✗ pending_event field read"

  echo 'not json' >"$tmp/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
  get_ticket_manifest_field TEST-1 type >/dev/null 2>&1
  [ "$?" = "2" ] && echo "✓ malformed JSON is exit 2" || echo "✗ malformed JSON should be exit 2"

  rm -rf "$tmp"
  echo "Self-tests complete — run test-manifest-read.sh for full coverage."
  exit 0
fi
