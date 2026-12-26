#!/usr/bin/env bash
# pr-review-comment.sh — the ticket-pr-review findings comment, written by
# ticket-pr-review Step 6 and read back by ticket-pr-iterate Step 2c
# (skill-deterministic-extraction 2). One file owns both directions, so the
# format the reader expects is the format the writer produces.
#
# Usage:
#   pr-review-comment.sh render --ticket ID --url URL --rows FILE
#                               [--impact FILE] [--next-steps FILE]
#   pr-review-comment.sh verdict --rows FILE [--adr-block] [--log-file F]
#   pr-review-comment.sh parse [FILE]          (stdin without FILE)
#   pr-review-comment.sh fetch <PR> --repo <owner/repo> [--log-file F]
#
#   pr-review-comment.sh post --repo <owner/repo> --pr <N> --body FILE
#                             --verdict pass|gaps [--log-file F]
#
# post posts FILE as a comment on the pull request, with REST (`gh api`, not
# `gh pr comment`: GraphQL lags on a new pull request), up to 3 tries. When
# every try failed:
#   --verdict gaps   ticket-pr-iterate reads the gaps from this comment, so
#                    the run must not go on: one line
#                    PR-REVIEW|post-findings|fail|comment not posted (3 tries)
#                    and exit 1
#   --verdict pass   the verdict is in the log and nothing reads the comment:
#                    one line META|pr-review-comment|warn|comment not posted
#                    (3 tries); the review stands, and exit 0
# Both say it on stderr too. The line is written only with --log-file.
# A comment that was posted is recorded with --log-file as
#   META|pr-review-comment|info|{"repo":"<owner/repo>","pr":<N>,"id":<id>}
# (<id>: the number GitHub gave the comment). fetch takes the review by that
# number. When the number cannot be read or the line cannot be written, one
# stderr line says so and the exit code stands. Exit 2:
# usage, a FILE that is missing or empty, a <N> that is not a number, a
# repository that is not a plain owner/repo (gh is not called).
#
# fetch reads the pull request's comments once (`gh pr view --json comments`)
# and prints, for parse, the body of every comment that starts with
# "## Ticket alignment review" and is the pipeline's own review:
#   - F records a comment number for this pull request (post's line above,
#     also written by `pr-set.sh comment`): only a comment with a recorded
#     number, whoever its author is. A heading typed by anyone else, the
#     repository's owner and this account included, is not the review.
#   - F records none (a review posted by an older version), or no --log-file:
#     only a comment whose author is the account `gh` is signed in as, or
#     `github-actions[bot]`. Limit: a person who writes with that same
#     account cannot be told from the pipeline here.
# The authorAssociation (OWNER, MEMBER, COLLABORATOR) is not looked at: a
# maintainer's comment that starts with the heading replaced the pipeline's
# gap list before. Every other comment with the heading is left out, counted
# in one stderr line (`left out <n> comment(s) ...`), never printed. Nothing
# kept prints nothing, so parse then exits 1. Exit 0; 1 the `gh` call failed or its
# answer could not be read (nothing printed); 2 usage, a <PR> that is not a
# number or a repository that is not a plain owner/repo (gh is not called).
#
# render inputs (tab-separated, one item per line, blank lines ignored):
#   --rows        N<TAB>requirement<TAB>status[<TAB>severity]
#                 status: ✅ | ⚠️ | ❌
#                 severity (optional, non-✅ rows): blocker | major | minor |
#                 nit, read trimmed and lowercased
#   --impact      flow<TAB>risk                   GitNexus detect_changes rows;
#                                                 omit (or empty) when none
#   --next-steps  one suggested next step per line (gaps only)
#
# Gap or note (review-finding-rule). lib/pr-review-severity.sh applies the
# severity floors and the fix threshold (PR_REVIEW_FIX_SEVERITY: environment,
# then the field of $REPOS_ROOT/CLAUDE.md, then `major`). A non-✅ row at or
# above the threshold is a gap; one below it is a note. render and verdict
# read the rows through the same function, so they cannot disagree.
#
# render writes the table `| # | Requirement | Severity | Status |`. The
# Severity cell is `—` for a ✅ row, the effective severity for a gap and
# `<severity> (note)` for a note. A `**Fix threshold:** <value>` line follows
# the table, then one fixed sentence when there is a note. Verdict line:
#   a gap               "⚠️ Gaps found — see partial/missing rows above"
#   no gap, n notes     "✅ No gaps to fix — <n> note(s) recorded"
#   every row ✅        "✅ All requirements addressed"
# A `|` in a cell is written as `\|` so the table stays well-formed. Prints
# the comment body on stdout. render writes no log line.
#
# verdict prints, one KEY=value per line:
#   VERDICT=pass|gaps          gaps when at least one row is a gap
#   PHASE_VERDICT=PASS|WARN|BLOCK
#                              BLOCK when a gap row is ❌, else WARN when
#                              there is a gap, else PASS; --adr-block forces
#                              BLOCK and leaves VERDICT to the rows
#   MET=<✅ rows>  TOTAL=<rows>  GAPS=<gap rows>  NOTES=<note rows>
#   THRESHOLD=<resolved fix threshold>
# With --log-file it also appends one evidence line,
#   META|pr-review-severity|info|{"rule":2,"threshold":…,"met":…,"total":…,
#     "gaps":…,"notes":…,"rows":[{"n":…,"status":"partial"|"missing",
#     "agent":…,"effective":…}]}
# with one object per non-✅ row and no row text (`agent` is one of the four
# words, `none` or `invalid`; `n` is the row number when it is digits, else
# the row's position). No gate or router reads the line. A line that cannot
# be written is a stderr warning; the verdict and the exit code stand.
#
# parse reads one or more comment bodies and uses the LAST
# "## Ticket alignment review" comment (a re-reviewed PR carries several).
# It never reads the environment or a CLAUDE.md: what the comment says is
# what parse reports. Prints, one record per line:
#   TICKET=<id>
#   URL=<ticket url>
#   ROW<TAB>N<TAB>status<TAB>requirement<TAB>tag<TAB>severity
#                 status as ✅ | ⚠️ | ❌; tag OK (✅) | GAP | NOTE; a row is
#                 a NOTE only when its Severity cell ends in `(note)`;
#                 severity is the word in the cell, else `-`
#   IMPACT<TAB>flow<TAB>risk
#   NEXT_STEP<TAB>text
#   VERDICT=pass|gaps
#   GAPS=<number of GAP rows>
#   NOTES=<number of NOTE rows>
#   THRESHOLD=<the comment's fix threshold, empty when it has none>
# A comment from before the Severity column (`| # | Requirement | Status |`)
# parses with every ⚠️/❌ row as a GAP, severity `-`, NOTES=0 and an empty
# THRESHOLD. parse(render(x)) recovers every field render wrote; the severity
# that comes back is the effective one, not the word the agent wrote.
#
# Exit codes: 0 ok; 1 parse found no review comment or no verdict line;
# 2 usage or bad input (render, verdict: unreadable file, bad status, no
# rows).
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

_PRC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PR_REVIEW_ROWS_ERR_PREFIX="pr-review-comment"
# shellcheck source=pr-review-severity.sh
source "$_PRC_LIB_DIR/pr-review-severity.sh"

_prc_usage() {
  echo "Usage: pr-review-comment.sh render --ticket ID --url URL --rows FILE [--impact FILE] [--next-steps FILE]" >&2
  echo "       pr-review-comment.sh verdict --rows FILE [--adr-block] [--log-file F]" >&2
  echo "       pr-review-comment.sh parse [FILE]" >&2
  echo "       pr-review-comment.sh fetch <PR> --repo <owner/repo> [--log-file F]" >&2
  echo "       pr-review-comment.sh post --repo <owner/repo> --pr <N> --body FILE --verdict pass|gaps [--log-file F]" >&2
  exit 2
}

# _prc_cell <text> — one table cell: newlines to spaces, `|` escaped.
_prc_cell() {
  local s="${1//$'\r'/}"
  s="${s//$'\n'/ }"
  printf '%s' "${s//|/\\|}"
}

# _prc_rows <rows-file> — resolve the fix threshold once, then classify the
# rows (pr_review_severity_rows). Sets _PRC_ROWS (one classified line per
# row), _PRC_MET, _PRC_TOTAL, _PRC_GAPS, _PRC_NOTES and _PRC_MISSING_GAP
# (true when a gap row is ❌). Exits 2 on bad input.
_prc_rows() {
  local pos n st tag eff agent req
  pr_review_severity_resolve
  _PRC_ROWS=$(pr_review_severity_rows "$1" "$PR_REVIEW_FIX_THRESHOLD") || exit 2
  _PRC_MET=0
  _PRC_TOTAL=0
  _PRC_GAPS=0
  _PRC_NOTES=0
  _PRC_MISSING_GAP=false
  while IFS=$'\t' read -r pos n st tag eff agent req; do
    _PRC_TOTAL=$((_PRC_TOTAL + 1))
    case "$tag" in
    OK) _PRC_MET=$((_PRC_MET + 1)) ;;
    GAP)
      _PRC_GAPS=$((_PRC_GAPS + 1))
      if [ "$st" = "❌" ]; then _PRC_MISSING_GAP=true; fi
      ;;
    NOTE) _PRC_NOTES=$((_PRC_NOTES + 1)) ;;
    esac
  done <<<"$_PRC_ROWS"
}

prc_render() {
  local ticket="" url="" rows="" impact="" steps=""
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || _prc_usage
    case "$1" in
    --ticket) ticket="$2" ;;
    --url) url="$2" ;;
    --rows) rows="$2" ;;
    --impact) impact="$2" ;;
    --next-steps) steps="$2" ;;
    *) _prc_usage ;;
    esac
    shift 2
  done
  [ -n "$ticket" ] && [ -n "$url" ] && [ -n "$rows" ] || _prc_usage
  local f
  for f in "$rows" "$impact" "$steps"; do
    [ -z "$f" ] || [ -r "$f" ] || {
      echo "pr-review-comment: cannot read $f" >&2
      exit 2
    }
  done

  _prc_rows "$rows"
  local table="" pos n st tag eff agent req sev
  while IFS=$'\t' read -r pos n st tag eff agent req; do
    case "$tag" in
    GAP) sev="$eff" ;;
    NOTE) sev="$eff (note)" ;;
    *) sev="—" ;;
    esac
    table+="| $(_prc_cell "$n") | $(_prc_cell "$req") | $sev | $st |"$'\n'
  done <<<"$_PRC_ROWS"

  printf '## Ticket alignment review — %s\n\n**Ticket:** %s\n\n' "$ticket" "$url"
  printf '### Requirements coverage\n\n| # | Requirement | Severity | Status |\n|---|---|---|---|\n%s\n' "$table"
  printf '**Fix threshold:** %s\n\n' "$PR_REVIEW_FIX_THRESHOLD"
  if [ "$_PRC_NOTES" -gt 0 ]; then
    printf 'Rows marked `(note)` are recorded in the ticket notes and are not fixed in this ticket.\n\n'
  fi

  if [ -n "$impact" ] && grep -q '[^[:space:]]' "$impact"; then
    local flow risk high=false itable=""
    while IFS=$'\t' read -r flow risk || [ -n "$flow" ]; do
      [ -n "${flow//[[:space:]]/}" ] || continue
      risk="${risk//[[:space:]]/}"
      case "${risk^^}" in HIGH | CRITICAL) high=true ;; esac
      itable+="| $(_prc_cell "$flow") | $(_prc_cell "$risk") |"$'\n'
    done <"$impact"
    printf '### Structural impact (GitNexus)\n\n| Affected Flow | Risk |\n|---------------|------|\n%s\n' "$itable"
    if [ "$high" = true ]; then
      printf '⚠️  High structural impact detected — review the affected execution flows above carefully.\n\n'
    fi
  fi

  if [ "$_PRC_GAPS" -eq 0 ]; then
    if [ "$_PRC_NOTES" -eq 0 ]; then
      printf '**Verdict:** ✅ All requirements addressed\n'
    elif [ "$_PRC_NOTES" -eq 1 ]; then
      printf '**Verdict:** ✅ No gaps to fix — 1 note recorded\n'
    else
      printf '**Verdict:** ✅ No gaps to fix — %s notes recorded\n' "$_PRC_NOTES"
    fi
  else
    printf '**Verdict:** ⚠️ Gaps found — see partial/missing rows above\n'
    if [ -n "$steps" ] && grep -q '[^[:space:]]' "$steps"; then
      printf '\n### Suggested next steps\n'
      local line
      while IFS= read -r line || [ -n "$line" ]; do
        line="${line//$'\r'/}"
        line="${line#- }"
        [ -n "${line//[[:space:]]/}" ] || continue
        printf -- '- %s\n' "$line"
      done <"$steps"
    fi
  fi
}

# _prc_severity_log <log-file> — append the META|pr-review-severity line for
# the rows _prc_rows classified. Evidence only: every failure is a stderr
# warning and return 0.
_prc_severity_log() {
  local log="$1" json="" pos n st tag eff agent req num status lines=""
  if ! command -v jq >/dev/null 2>&1; then
    echo "pr-review-comment: jq not found — META|pr-review-severity not written" >&2
    return 0
  fi
  while IFS=$'\t' read -r pos n st tag eff agent req; do
    [ "$tag" != "OK" ] || continue
    num="$pos"
    if [[ "$n" =~ ^[0-9]{1,9}$ ]]; then num="$n"; fi
    status="partial"
    if [ "$st" = "❌" ]; then status="missing"; fi
    lines+="$num"$'\t'"$status"$'\t'"$agent"$'\t'"$eff"$'\n'
  done <<<"$_PRC_ROWS"
  json=$(printf '%s' "$lines" | jq -Rnc \
    --arg threshold "$PR_REVIEW_FIX_THRESHOLD" \
    --argjson met "$_PRC_MET" --argjson total "$_PRC_TOTAL" \
    --argjson gaps "$_PRC_GAPS" --argjson notes "$_PRC_NOTES" \
    '[inputs | select(length > 0) | split("\t")
      | {n: (.[0] | tonumber), status: .[1], agent: .[2], effective: .[3]}] as $rows
     | {rule: 2, threshold: $threshold, met: $met, total: $total,
        gaps: $gaps, notes: $notes, rows: $rows}') || json=""
  if [ -z "$json" ]; then
    echo "pr-review-comment: could not build the META|pr-review-severity line — not written" >&2
    return 0
  fi
  bash "$_PRC_LIB_DIR/plog.sh" --log-file "$log" META pr-review-severity info "$json" ||
    echo "pr-review-comment: META|pr-review-severity not written to $log" >&2
  return 0
}

prc_verdict() {
  local rows="" adr=false log=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --rows)
      [ $# -ge 2 ] || _prc_usage
      rows="$2"
      shift 2
      ;;
    --log-file)
      [ $# -ge 2 ] || _prc_usage
      log="$2"
      shift 2
      ;;
    --adr-block)
      adr=true
      shift
      ;;
    *) _prc_usage ;;
    esac
  done
  [ -n "$rows" ] || _prc_usage

  _prc_rows "$rows"
  local verdict="pass" phase="PASS"
  if [ "$_PRC_GAPS" -gt 0 ]; then
    verdict="gaps"
    phase="WARN"
  fi
  if [ "$_PRC_MISSING_GAP" = true ] || [ "$adr" = true ]; then
    phase="BLOCK"
  fi
  printf 'VERDICT=%s\nPHASE_VERDICT=%s\nMET=%s\nTOTAL=%s\nGAPS=%s\nNOTES=%s\nTHRESHOLD=%s\n' \
    "$verdict" "$phase" "$_PRC_MET" "$_PRC_TOTAL" "$_PRC_GAPS" "$_PRC_NOTES" "$PR_REVIEW_FIX_THRESHOLD"
  # An unsubstituted "{LOG_FILE}" placeholder is no log file.
  case "$log" in "" | "{"*"}") return 0 ;; esac
  _prc_severity_log "$log"
}

prc_parse() {
  local src="${1:--}"
  if [ "$src" != "-" ] && [ ! -r "$src" ]; then
    echo "pr-review-comment: cannot read $src" >&2
    exit 2
  fi
  local out rc=0
  out=$(cat -- "$src" | tr -d '\r' | awk '
    # Keep only the last review comment.
    /^## Ticket alignment review — / { n = 0; seen = 1 }
    seen { buf[++n] = $0 }
    END {
      if (!seen) exit 1
      section = ""; gaps = 0; notes = 0; verdict = ""
      hassev = 0; threshold = ""; thrseen = 0
      for (i = 1; i <= n; i++) {
        line = buf[i]
        if (i == 1) { t = line; sub(/^## Ticket alignment review — /, "", t); print "TICKET=" t; continue }
        if (line ~ /^\*\*Ticket:\*\* /) { u = line; sub(/^\*\*Ticket:\*\* /, "", u); print "URL=" u; continue }
        if (line ~ /^### Requirements coverage/) { section = "req"; continue }
        if (line ~ /^### Structural impact/) { section = "impact"; continue }
        if (line ~ /^### Suggested next steps/) { section = "steps"; continue }
        if (line ~ /^\*\*Verdict:\*\* ✅/) { verdict = "pass"; section = ""; continue }
        if (line ~ /^\*\*Verdict:\*\* ⚠/) { verdict = "gaps"; section = ""; continue }
        if (line ~ /^## /) break
        if (section == "steps" && line ~ /^- /) { s = line; sub(/^- /, "", s); print "NEXT_STEP\t" s; continue }
        if (section == "req" && !thrseen && line ~ /^\*\*Fix threshold:\*\* /) {
          threshold = line; sub(/^\*\*Fix threshold:\*\* /, "", threshold)
          gsub(/^ +| +$/, "", threshold); thrseen = 1; continue
        }
        if (line !~ /^\|/ || line ~ /^\|[-| ]*\|$/) continue
        if (line ~ /^\| Affected Flow \|/) continue
        # Split on unescaped pipes; \| inside a cell is restored.
        l = line; gsub(/\\\|/, "\001", l)
        k = split(l, c, "|")
        for (j = 1; j <= k; j++) { gsub(/^ +| +$/, "", c[j]); gsub("\001", "|", c[j]) }
        if (line ~ /^\| # \|/) {
          # The header row says whether this table has a Severity column.
          if (section == "req") hassev = (k >= 6 && c[k - 2] == "Severity")
          continue
        }
        if (section == "req" && k >= 5 + hassev) {
          st = c[k - 1]
          if (st ~ /^⚠/) st = "⚠️"
          last = k - 2 - hassev
          req = c[3]; for (j = 4; j <= last; j++) req = req "|" c[j]
          tag = "GAP"; sev = "-"
          if (hassev) {
            cell = c[k - 2]
            if (cell ~ / *\(note\)$/) { tag = "NOTE"; sub(/ *\(note\)$/, "", cell) }
            if (cell == "blocker" || cell == "major" || cell == "minor" || cell == "nit") sev = cell
          }
          if (st == "✅") { tag = "OK"; sev = "-" }
          if (tag == "GAP") gaps++
          if (tag == "NOTE") notes++
          print "ROW\t" c[2] "\t" st "\t" req "\t" tag "\t" sev
        } else if (section == "impact" && k >= 4) {
          print "IMPACT\t" c[2] "\t" c[3]
        }
      }
      if (verdict == "") exit 1
      print "VERDICT=" verdict
      print "GAPS=" gaps
      print "NOTES=" notes
      print "THRESHOLD=" threshold
    }') || rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  if [ "$rc" -ne 0 ]; then
    echo "pr-review-comment: no '## Ticket alignment review' comment with a Verdict line" >&2
    exit 1
  fi
}

prc_fetch() {
  local pr="" repo="" bot="" comments="" out="" skipped="" log="" ids="[]" why
  while [ $# -gt 0 ]; do
    case "$1" in
    --repo)
      [ $# -ge 2 ] || _prc_usage
      repo="$2"
      shift 2
      ;;
    --log-file)
      [ $# -ge 2 ] || _prc_usage
      log="$2"
      shift 2
      ;;
    -*) _prc_usage ;;
    *)
      [ -z "$pr" ] || _prc_usage
      pr="$1"
      shift
      ;;
    esac
  done
  [[ "$pr" =~ ^[0-9]+$ ]] || _prc_usage
  [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || _prc_usage

  # An unsubstituted "{LOG_FILE}" placeholder is no log file.
  case "$log" in "{"*"}") log="" ;; esac

  # The comment numbers post recorded for this pull request. A log that is
  # not there or cannot be read records none.
  if [ -n "$log" ] && [ -f "$log" ] && [ -r "$log" ]; then
    ids=$(grep -E '^[^|]*\|META\|pr-review-comment\|info\|' "$log" 2>/dev/null | cut -d'|' -f5- |
      jq -Rnc --arg repo "$repo" --arg pr "$pr" '
        [inputs | fromjson? | objects
          | select(((.repo // "") | tostring | ascii_downcase) == ($repo | ascii_downcase)
              and ((.pr // "") | tostring) == $pr)
          | (.id // "") | tostring | select(test("^[0-9]+$"))] | unique' 2>/dev/null) || ids="[]"
    [ -n "$ids" ] || ids="[]"
  fi

  # Login, heading and numbers reach jq as --arg values. The own login is
  # asked for only when no number is recorded.
  if [ "$ids" = "[]" ]; then
    bot=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh api user --jq '.login' 2>/dev/null) || bot=""
  fi
  if ! comments=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr view "$pr" --repo "$repo" --json comments 2>/dev/null); then
    echo "pr-review-comment: could not read the comments of $repo#$pr" >&2
    exit 1
  fi
  if ! out=$(printf '%s' "$comments" | jq -r --arg bot "$bot" --argjson ids "$ids" --arg head "## Ticket alignment review" '
      def cid: ((.url // "") | tostring | (capture("#issuecomment-(?<i>[0-9]+)$") | .i)) // "";
      def own:
        (($bot != "") and ((.author.login // "") == $bot))
        or ((.author.login // "") == "github-actions[bot]");
      def kept:
        if ($ids | length) > 0 then (cid as $c | $c != "" and any($ids[]; . == $c))
        else own end;
      [.comments[]? | select((.body // "") | startswith($head))] as $reviews
      | "SKIPPED=\($reviews | map(select(kept | not)) | length)",
        ($reviews[] | select(kept) | .body)' 2>/dev/null); then
    echo "pr-review-comment: the comments of $repo#$pr could not be read as JSON" >&2
    exit 1
  fi
  skipped="${out%%$'\n'*}"
  skipped="${skipped#SKIPPED=}"
  if [[ "$skipped" =~ ^[0-9]+$ ]] && [ "$skipped" -gt 0 ]; then
    if [ "$ids" = "[]" ]; then
      why="whose author is not this account or github-actions[bot]"
    else
      why="that the log does not record as the review posted by the pipeline"
    fi
    echo "pr-review-comment: left out $skipped comment(s) with the review heading $why" >&2
  fi
  case "$out" in
  *$'\n'*) printf '%s\n' "${out#*$'\n'}" ;;
  esac
}

prc_post() {
  local repo="" pr="" body="" verdict="" log="" try resp id
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || _prc_usage
    case "$1" in
    --repo) repo="$2" ;;
    --pr) pr="$2" ;;
    --body) body="$2" ;;
    --verdict) verdict="$2" ;;
    --log-file) log="$2" ;;
    *) _prc_usage ;;
    esac
    shift 2
  done
  [[ "$pr" =~ ^[0-9]+$ ]] || _prc_usage
  [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || _prc_usage
  case "$verdict" in pass | gaps) ;; *) _prc_usage ;; esac
  if [ ! -s "$body" ] || [ ! -r "$body" ]; then
    echo "pr-review-comment: no comment body in ${body:-(no file named)}" >&2
    exit 2
  fi
  # An unsubstituted "{LOG_FILE}" placeholder is no log file.
  case "$log" in "{"*"}") log="" ;; esac

  for try in 1 2 3; do
    if resp=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh api "repos/$repo/issues/$pr/comments" -F body=@"$body"); then
      [ -n "$log" ] || return 0
      # The number of the comment: fetch takes the review by it.
      id=$(printf '%s' "$resp" | jq -r '(.id // empty) | tostring' 2>/dev/null | grep -E '^[0-9]+$' | head -1) || id=""
      if [ -z "$id" ]; then
        echo "pr-review-comment: the comment was posted to $repo#$pr, but its number could not be read; it is not recorded in the log" >&2
      elif ! bash "$_PRC_LIB_DIR/plog.sh" --log-file "$log" META pr-review-comment info \
        "$(jq -nc --arg repo "$repo" --arg pr "$pr" --argjson id "$id" '{repo: $repo, pr: ($pr | tonumber), id: $id}')"; then
        echo "pr-review-comment: the comment was posted to $repo#$pr, but its number $id was not recorded in the log" >&2
      fi
      return 0
    fi
    [ "$try" -eq 3 ] || sleep $((try * 2))
  done
  if [ "$verdict" = "gaps" ]; then
    echo "pr-review-comment: the review comment was not posted to $repo#$pr after 3 tries; ticket-pr-iterate reads the gaps from it, so the review stops here" >&2
    [ -z "$log" ] || bash "$_PRC_LIB_DIR/plog.sh" --log-file "$log" PR-REVIEW post-findings fail "comment not posted (3 tries)" || true
    exit 1
  fi
  echo "pr-review-comment: the review comment was not posted to $repo#$pr after 3 tries; the review passed and its verdict is in the log, so the run goes on" >&2
  [ -z "$log" ] || bash "$_PRC_LIB_DIR/plog.sh" --log-file "$log" META pr-review-comment warn "comment not posted (3 tries); the review stands" || true
  return 0
}

case "${1:-}" in
post)
  shift
  prc_post "$@"
  ;;
fetch)
  shift
  prc_fetch "$@"
  ;;
render)
  shift
  prc_render "$@"
  ;;
verdict)
  shift
  prc_verdict "$@"
  ;;
parse)
  shift
  [ $# -le 1 ] || _prc_usage
  prc_parse "$@"
  ;;
*) _prc_usage ;;
esac
