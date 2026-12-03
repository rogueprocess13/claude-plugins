#!/usr/bin/env bash
# check-eval-stamp.sh — the model-free gate over reviewer eval stamps
# (reviewer-eval-harness; `make check-evals`). It asks one question per eval
# group: is the prompt material in this working tree what the last real-model
# run (`make eval`) tested? No model call, no network, no base ref: the answer
# is the same on a PR, on main and locally.
#
# Usage: check-eval-stamp.sh [--root DIR]
#
# Per group (<plugin>/evals/<group>/ with a group.yaml), the first code that
# applies:
#   CASE-SHAPE     a group or case file is missing: labels.tsv, parse.sh,
#                  owns.txt, `agent:`; per case prompt.md, spawn-prompt.tmpl,
#                  RESULT= in case.env, expected/<RESULT>, a tool_used grader on
#                  the Agent tool (liveness), one suite tag, a labels.tsv row
#                  (a recall case: no expected/ needed, its row is in
#                  recall-labels.tsv, its directory is named recall-*);
#                  or the group has no clean control (a regression case
#                  labelled `none`) or no sensitivity case
#   OWNS-DEAD      a path in owns.txt does not exist
#   UNSTAMPED      no stamp.tsv
#   STAMP-DIGEST   the stamp is malformed (a hand edit, conflict markers) or
#                  its digest does not recompute
#   STALE          the case set changed, or an owned file is not the accepted one
#   EVAL-DEBT      more than 2 accepts, or more than 5 accepted changed lines,
#                  since the last real run
#   ACCEPT-REASON  an accept has no reason, or a file was accepted with no accept row
# Across groups:
#   UNOWNED        an */agents/*.md file is in no group's owns.txt and has no
#                  line with a reason in scripts/eval-unowned.tsv; or a line
#                  there names a file that is gone or is owned
# Warning only: MODEL-DRIFT, the stamp's model is not ${EVAL_MODEL:-default}.
#
# The output ends with `OWNED x/N`, the `ACCEPTED:` list and one command that
# refreshes every group that needs a run. See scripts/eval-stamp-lib.sh for
# what a stamp covers. Exit 0 clean, 1 on any failure, 2 usage.
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
while [ "$#" -gt 0 ]; do
  case "$1" in
  --root)
    [ "$#" -ge 2 ] || {
      echo "check-eval-stamp: --root needs a value" >&2
      exit 2
    }
    ROOT="$2"
    shift 2
    ;;
  *)
    echo "check-eval-stamp: unknown argument: $1" >&2
    exit 2
    ;;
  esac
done
[ -d "$ROOT" ] || {
  echo "check-eval-stamp: root not found: $ROOT" >&2
  exit 2
}
ROOT="$(cd "$ROOT" && pwd)"
# shellcheck source=scripts/eval-stamp-lib.sh
source "$SELF_DIR/eval-stamp-lib.sh"
WANT_MODEL="${EVAL_MODEL:-$EVAL_DEFAULT_MODEL}"

FAILS=0
GROUPS_N=0
REFRESH=()
ACCEPTED=()
declare -A OWNED=()

fail() { # fail <code> <where> <message>
  echo "FAIL ${1} ${2}: ${3}"
  FAILS=$((FAILS + 1))
}

# shape_problems <group-dir> — one line per CASE-SHAPE problem.
shape_problems() {
  local gdir="$1" f cy cdir key tags n s res lf is_recall has_control=0 has_sens=0 cases=0
  for f in labels.tsv parse.sh owns.txt; do
    [ -f "$gdir/$f" ] || echo "the group has no $f"
  done
  [ -n "$(sed -n 's/^agent:[[:space:]]*//p' "$gdir/group.yaml")" ] || echo "group.yaml has no agent:"
  while IFS= read -r cy; do
    cases=$((cases + 1))
    cdir="$(dirname "$cy")"
    key="$(basename "$cdir")"
    for f in prompt.md spawn-prompt.tmpl; do
      [ -f "$cdir/$f" ] || echo "$key has no $f"
    done
    res=$(sed -n 's/^RESULT=//p' "$cdir/case.env" 2>/dev/null | head -1)
    tags=$(sed -n 's/^tags:[[:space:]]*//p' "$cy" | head -1)
    is_recall=0
    ! grep -qE '(^|[][ ,])recall([][ ,]|$)' <<<"$tags" || is_recall=1
    case "$key" in
    recall-*) [ "$is_recall" -eq 1 ] || echo "$key is named recall-* but is not tagged recall" ;;
    *) [ "$is_recall" -eq 0 ] || echo "$key is tagged recall, so its directory must be named recall-*" ;;
    esac
    if [ -z "$res" ]; then
      echo "$key has no RESULT= in case.env"
    elif [ ! -f "$cdir/expected/$res" ] && [ "$is_recall" -eq 0 ]; then
      echo "$key has no reference output expected/$res"
    fi
    if ! grep -lE '^type:[[:space:]]*tool_used' "$cdir"/graders/*.md 2>/dev/null | xargs -r grep -lE '^tool:[[:space:]]*Agent' 2>/dev/null | grep -q .; then
      echo "$key has no liveness grader (tool_used on the Agent tool)"
    fi
    n=0
    for s in regression sensitivity recall; do
      if grep -qE "(^|[][ ,])${s}([][ ,]|\$)" <<<"$tags"; then
        n=$((n + 1))
        [ "$s" != sensitivity ] || has_sens=1
        if [ "$s" = regression ] && awk -F'\t' -v c="$key" '$1 == c && $2 == "none" { f = 1 } END { exit !f }' "$gdir/labels.tsv" 2>/dev/null; then
          has_control=1
        fi
      fi
    done
    [ "$n" -eq 1 ] || echo "$key needs exactly one suite tag (regression, sensitivity or recall)"
    lf="$gdir/labels.tsv"
    [ "$is_recall" -eq 0 ] || lf="$gdir/recall-labels.tsv"
    awk -F'\t' -v c="$key" '$1 == c { f = 1 } END { exit !f }' "$lf" 2>/dev/null || echo "$key has no $(basename "$lf") row"
  done < <(find "$gdir" -mindepth 2 -maxdepth 2 -name case.yaml | LC_ALL=C sort)
  [ "$cases" -gt 0 ] || echo "the group has no case"
  [ "$has_control" -eq 1 ] || echo "the group has no clean control (a regression case labelled none)"
  [ "$has_sens" -eq 1 ] || echo "the group has no sensitivity case"
}

check_group() {
  local gdir="$1" plugin gname id stamp p why rows n
  plugin="${gdir#"$ROOT"/}"
  plugin="${plugin%%/*}"
  gname="$(basename "$gdir")"
  id="$plugin/$gname"
  stamp="$gdir/stamp.tsv"
  GROUPS_N=$((GROUPS_N + 1))
  while IFS= read -r p; do
    case "$p" in */spawn-prompt.tmpl) ;; *) OWNED[$p]=1 ;; esac
  done < <(eval_owned_paths "$ROOT" "$plugin" "$gdir")

  rows=$(shape_problems "$gdir")
  if [ -n "$rows" ]; then
    while IFS= read -r why; do fail CASE-SHAPE "$id" "$why"; done <<<"$rows"
    return 0
  fi
  rows=""
  while IFS= read -r p; do
    [ -f "$ROOT/$p" ] || rows="${rows}${p}"$'\n'
  done < <(eval_owned_paths "$ROOT" "$plugin" "$gdir")
  if [ -n "$rows" ]; then
    while IFS= read -r p; do
      [ -z "$p" ] || fail OWNS-DEAD "$id" "owns.txt names ${p}, which does not exist"
    done <<<"$rows"
    return 0
  fi
  if [ ! -f "$stamp" ]; then
    fail UNSTAMPED "$id" "no stamp.tsv — the group has never passed a real run"
    REFRESH+=("make eval GROUP=$id SUITE=sensitivity" "make eval GROUP=$id")
    return 0
  fi
  if ! why=$(eval_stamp_wellformed "$stamp"); then
    fail STAMP-DIGEST "$id" "stamp.tsv is malformed: ${why}. A stamp is never edited or merged by hand"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi
  if [ "$(awk -F'\t' '$1 == "digest" { print $2 }' "$stamp")" != "$(eval_stamp_digest "$stamp")" ]; then
    fail STAMP-DIGEST "$id" "the digest does not match the rows. A stamp is never edited or merged by hand"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi

  rows=""
  [ "$(awk -F'\t' '$1 == "cases" { print $2 }' "$stamp")" = "$(eval_cases_hash "$ROOT" "$gdir")" ] ||
    rows="the case set changed since the last real run"$'\n'
  while IFS= read -r p; do
    why=$(eval_stamp_file_field "$stamp" "$p" accepted)
    if [ -z "$why" ]; then
      rows="${rows}${p} is owned but not in the stamp"$'\n'
    elif [ "$why" != "$(eval_blob "$ROOT/$p")" ]; then
      rows="${rows}${p} changed since it was evaluated"$'\n'
    fi
  done < <(eval_owned_paths "$ROOT" "$plugin" "$gdir")
  while IFS= read -r p; do
    eval_owned_paths "$ROOT" "$plugin" "$gdir" | grep -qxF -e "$p" || rows="${rows}${p} is in the stamp but no longer owned"$'\n'
  done < <(awk -F'\t' '$1 == "file" { print $2 }' "$stamp")
  if [ -n "$rows" ]; then
    while IFS= read -r why; do
      [ -z "$why" ] || fail STALE "$id" "$why"
    done <<<"$rows"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi

  n=$(grep -c $'^accept\t' "$stamp" || true)
  if [ "$n" -gt "$EVAL_ACCEPT_MAX" ]; then
    fail EVAL-DEBT "$id" "${n} accepts since the last real run (at most ${EVAL_ACCEPT_MAX})"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi
  p=$(awk -F'\t' '$1 == "accept" { l = substr($3, 7) } END { print l + 0 }' "$stamp")
  if [ "$p" -gt "$EVAL_ACCEPT_MAX_LINES" ]; then
    fail EVAL-DEBT "$id" "${p} changed lines accepted since the last real run (at most ${EVAL_ACCEPT_MAX_LINES})"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi
  if awk -F'\t' '$1 == "accept" && $4 ~ /^[[:space:]]*$/ { f = 1 } END { exit !f }' "$stamp"; then
    fail ACCEPT-REASON "$id" "an accept has no reason"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi
  if [ "$n" -eq 0 ] && awk -F'\t' '$1 == "file" && substr($3, 11) != substr($4, 10) { f = 1 } END { exit !f }' "$stamp"; then
    fail ACCEPT-REASON "$id" "a file's accepted version is not the evaluated one, and no accept is recorded"
    REFRESH+=("make eval GROUP=$id")
    return 0
  fi
  while IFS=$'\t' read -r _ when lines why; do
    ACCEPTED+=("$id  $when  ${lines#lines=} line(s)  $why")
  done < <(grep $'^accept\t' "$stamp" || true)
  p=$(eval_stamp_meta "$stamp" model)
  [ "$p" = "$WANT_MODEL" ] || echo "WARN MODEL-DRIFT ${id}: stamped with ${p}, evals now run ${WANT_MODEL}"
  echo "ok   ${id} ($(eval_stamp_meta "$stamp" date), ${p}, $(eval_stamp_meta "$stamp" cases) case(s))"
}

while IFS= read -r gy; do
  check_group "$(dirname "$gy")"
done < <(find "$ROOT" -mindepth 4 -maxdepth 4 -path '*/evals/*/group.yaml' ! -path '*/evals/results/*' ! -path '*/node_modules/*' | LC_ALL=C sort)

# ── every agent is owned or listed as unowned ───────────────────────────────
UNOWNED_FILE="$ROOT/scripts/eval-unowned.tsv"
declare -A LISTED=()
if [ -f "$UNOWNED_FILE" ]; then
  while IFS=$'\t' read -r p why; do
    case "$p" in "" | \#*) continue ;; esac
    LISTED[$p]="${why:-}"
    if [ ! -f "$ROOT/$p" ]; then
      fail UNOWNED "$p" "listed in scripts/eval-unowned.tsv but the file is gone: remove the line"
    elif [ -n "${OWNED[$p]:-}" ]; then
      fail UNOWNED "$p" "listed in scripts/eval-unowned.tsv but an eval group owns it: remove the line"
    elif [[ "${why:-}" =~ ^[[:space:]]*$ ]]; then
      fail UNOWNED "$p" "its line in scripts/eval-unowned.tsv has no reason"
    fi
  done <"$UNOWNED_FILE"
fi
AGENTS=0
AGENTS_OWNED=0
while IFS= read -r f; do
  p="${f#"$ROOT"/}"
  AGENTS=$((AGENTS + 1))
  if [ -n "${OWNED[$p]:-}" ]; then
    AGENTS_OWNED=$((AGENTS_OWNED + 1))
  elif [ -z "${LISTED[$p]+x}" ]; then
    fail UNOWNED "$p" "no eval group owns this agent. Add it to a group's owns.txt, or to scripts/eval-unowned.tsv with a reason"
  fi
done < <(find "$ROOT" -mindepth 3 -maxdepth 3 -path '*/agents/*.md' ! -path '*/node_modules/*' | LC_ALL=C sort)

echo "OWNED ${AGENTS_OWNED}/${AGENTS} agents, ${GROUPS_N} eval group(s)"
if [ "${#ACCEPTED[@]}" -gt 0 ]; then
  echo "ACCEPTED: (edits accepted without a real run)"
  printf '  %s\n' "${ACCEPTED[@]}"
fi
if [ "${#REFRESH[@]}" -gt 0 ]; then
  cmd=$(printf '%s && ' "${REFRESH[@]}")
  echo "Refresh (real model, on your own Claude login, local only): ${cmd% && }"
fi
if [ "$FAILS" -gt 0 ]; then
  echo "check-eval-stamp: FAIL — ${FAILS} problem(s)"
  exit 1
fi
echo "check-eval-stamp: OK"
