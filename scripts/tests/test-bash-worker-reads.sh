#!/usr/bin/env bash
# test-bash-worker-reads.sh — no new read of a worker-written file in a
# control-run bash script (control-recorded-facts, task 8.1; spec "Bash guard
# at three seams", design D13).
#
# Scope: the scripts on scripts/no-eval-source-control.txt (scripts fleetd
# starts, and every script they source or run by name).
#
# Kinds of worker-written file (zone `worker` in
# fleet-controller/fleetd/state_files.tsv):
#   log        the pipeline log, or another per-ticket log a worker writes
#              (agent and Claude logs): `pipeline.log`, or a variable named
#              like `$LOG_FILE`, `$log_file`, `$log`, `$plog`, `$<word>_log`
#              (a name another kind owns, such as `$HB_LOG_FILE` or
#              `$act_log`, is that kind's, not this one's)
#   notes      `notes.md`, or `$notes`, `$notes_file`, `$notes_path`, ...
#   outbox     `outbox.jsonl`, or `$outbox`, `$outbox_file`, ...
#   heartbeat  `heartbeat.log`, `-heartbeat`, or `$HB_LOG_FILE`,
#              `$hb_file`, `$HB_FILE`, `$hb_log_file`, `$hb_log`
#   activity   `activity.log`, or `$act_log`, `$activity_log`, ...
#   runs       `runs.jsonl`, or `$runs_file`, `$runs_jsonl`, `$RUNS_FILE`, ...
#   output     the worker output capture `-gen<N>.json`, `.ndjson`,
#              `.stderr`, or `$<word>capture`, `$stdout_file`, `$stderr_file`
#              (the exit and hook records `-gen<N>-exit.json`,
#              `-gen<N>-hook.json` are not it)
#   manifest   a ticket or epic manifest: `epic/manifest.json`,
#              `planner/manifest.json`, `tickets/.../manifest.json`, or
#              `$manifest_path`, `$manifest_file`, `$epic_manifest`, ...
#   context    `context.md`, or `$ctx`, `$ctx_file`, `$context_file`, ...
#              (not the scratch ctx file below, which has another name)
#   body       the planner's `body.md`, or `$local_body_path`, `$body_path`,
#              `$planner_body`
#   plan       the plan artifact: `simple-fix.md`, `tasks.md`, `proposal.md`,
#              `design.md`, or `$artifact_path`, `$artifact`, `$art`,
#              `$plan_path`, `$plan_file`, `$mode_plan`, ... (a bare `$plan`
#              is text in record-stitch.sh and is not matched)
# Worker-zone files left out, on purpose: `*-trajectory.jsonl` (not read for
# a decision), planner feedback `initiatives/*/feedback/*.json` (a fleet
# script writes it), the scratch files `ticket-auto-*-ctx.txt`,
# `-spawn-meta.txt` (fleetd or a pipeline script writes them) and
# `ticket-auto-*-env.sh` (read only through `ticket_env_read`, which
# test-no-eval-source.sh holds), and the log-dir anchor (one line, read
# through lib/log-dir.sh). A later phase that moves one of them adds a kind.
#
# A line is a read of a kind when, outside a comment and a heredoc body, it
# names the kind and runs a reading command (grep, awk, sed, cat, tail, head,
# cut, wc, jq, sort, uniq, tac, a checksum, cmp, diff, python3), or redirects
# input from the kind (`< "$log"`). An output redirection (`>`, `>>`) is a
# write and is removed first; `basename` and `dirname` of a path read
# nothing. A comment starts at a `#` after a blank or `;` that is not in
# quotes; a `<<` in quotes, after a comment mark or inside `(( ))` starts no
# heredoc. One line counts once per kind.
#
# scripts/bash-worker-reads-baseline.tsv holds the count per file and kind,
# with a class:
#   decides  a decision of control rests on the read; the owner column names
#            the phase that closes it (phase-7: worker files owned by another
#            user; phase-9: the decision moves to a control fact)
#   display  no decision of control rests on it (a message, a report, text
#            handed to an agent); the owner column is `-`
# The baseline only shrinks:
#   - against the tree: a higher count fails and names each read's file and
#     line; a lower count fails until the row is lowered (or removed at zero)
#     in the same change;
#   - against the base ref (BASH_WORKER_READS_BASE, default origin/main): a
#     row that is new, or higher than the base ref's, needs a line
#     `# allow-growth: <reason>` directly above it. With no base ref, or no
#     baseline in it, this half is skipped and says so.
# A read whose decision moved to a control fact leaves the list: lower or
# remove its row.
#
# A read through `wz_open` or `wz_view` (ticket-auto-pipeline/lib/
# worker-zone.sh) names `$_WZ_PATH`, or a copy of it in a variable whose name
# ends in `_view` or `_VIEW`, not the file, and is not counted: in a two-user
# deployment the file was opened by fleetd's hardened reader (two-user-split
# P3b and P3c). So that a `_view` name is never a plain path, three rules hold
# for every control-run script ("views come from the checked reader"):
#   - a `_view` variable is set from `"$_WZ_PATH"` or `"$1"` only;
#   - a function that takes one as `"$1"` is called with one;
#   - a function that uses `$_WZ_PATH` calls wz_view or wz_open itself, or
#     branch-resolve.sh's `_merge_log_readable`, which does.
#
# The three seams that call `wz_guard` (manifest-read.sh, plog.sh, fleet's
# pipeline rows) are counted like any other read: the guard checks the last
# path component only, and bash has no hardened open
# (fleet-controller/docs/control-trust-debt.md, section 11).
#
# Limits. A text scan of one line at a time, not a shell parser: a path held
# in a variable of another name (`"$f"`, `"$1"`), a read inside a function
# the file calls with the path as an argument (the callee is counted, if it
# is on the list), a read in python or awk text of another file, and a read
# whose command and path sit on different lines are not seen. A read through
# a helper (`_last_entry_age_secs "$act_log"`, `get_ticket_manifest_field`)
# is counted once, in the helper, however many callers it has: the counts
# are a floor, not the number of reads. A drift guard, not a security
# control.
#
# Usage: bash test-bash-worker-reads.sh [--counts | --lines | test_name_filter]
#   --counts   print `file<TAB>kind<TAB>count` for the tree as it is
#   --lines    print `file:line: kind: text` for every read found
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${BASH_WORKER_READS_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
BASELINE="${BASH_WORKER_READS_BASELINE:-$ROOT/scripts/bash-worker-reads-baseline.tsv}"
CONTROL="${BASH_WORKER_READS_CONTROL:-$ROOT/scripts/no-eval-source-control.txt}"
BASE_REF="${BASH_WORKER_READS_BASE:-origin/main}"

_control_files() {
  [ -f "$CONTROL" ] || return 0
  local f
  while IFS= read -r f; do
    case "$f" in '' | '#'*) continue ;; esac
    [ -f "$ROOT/$f" ] && printf '%s\n' "$f"
  done <"$CONTROL" | LC_ALL=C sort -u
}

# _scan <count|lines> <file...> — paths relative to ROOT.
_scan() {
  local mode="$1"
  shift
  [ "$#" -gt 0 ] || return 0
  (
    cd "$ROOT" || exit 1
    LC_ALL=C awk -v mode="$mode" '
      function hit(kind) {
        if (seen[kind] == FNR) return
        seen[kind] = FNR
        if (mode == "lines") printf "%s:%d: %s: %s\n", FILENAME, FNR, kind, substr(orig, 1, 160)
        else n[FILENAME "\t" kind]++
      }
      function flush(f,   i, k) {
        if (mode != "count" || f == "") return
        for (i = 1; i <= NK; i++) {
          k = f "\t" K[i]
          if (n[k] > 0) printf "%s\t%d\n", k, n[k]
        }
      }
      # inq(s, pos) — 1 when character pos of s is inside a quoted string or
      # after a comment mark; a command substitution inside double quotes is
      # code again. The same function as in test-no-eval-source.sh.
      function inq(s, pos,   i, c, sp, prev) {
        sp = 1; ctx[1] = "n"; dep[1] = 0; prev = " "
        for (i = 1; i < pos; i++) {
          c = substr(s, i, 1)
          if (ctx[sp] == "s") { if (c == "\047") sp--; prev = c; continue }
          if (c == "\\") { i++; prev = "x"; continue }
          if (ctx[sp] == "d") {
            if (c == "\"") sp--
            else if (c == "$" && substr(s, i + 1, 1) == "(") { sp++; ctx[sp] = "n"; dep[sp] = 0; i++ }
            else if (c == "`") { sp++; ctx[sp] = "b" }
            prev = c
            continue
          }
          if (ctx[sp] == "b" && c == "`") { sp--; prev = c; continue }
          if (c == "\"") { sp++; ctx[sp] = "d" }
          else if (c == "\047") { sp++; ctx[sp] = "s" }
          else if (c == "`") { sp++; ctx[sp] = "b" }
          else if (c == "(") dep[sp]++
          else if (c == ")") { if (dep[sp] > 0) dep[sp]--; else if (sp > 1) sp-- }
          else if (c == "#" && (prev == " " || prev == "\t" || prev == ";") && sp == 1) return 1
          prev = c
        }
        return (ctx[sp] == "d" || ctx[sp] == "s")
      }
      # arith(s, pos) — 1 when pos sits inside an unclosed `((` (arithmetic,
      # where `<<` is a shift, not a heredoc).
      function arith(s, pos,   pre, o, c) {
        pre = substr(s, 1, pos - 1)
        o = gsub(/[(][(]/, "", pre)
        pre = substr(s, 1, pos - 1)
        c = gsub(/[)][)]/, "", pre)
        return (o > c)
      }
      # uncomment(s) — s up to its first comment mark that is code: a `#`
      # after a blank or `;`, outside quotes (`$#`, `${#a}` are not marks).
      function uncomment(s,   i, c) {
        for (i = 2; i <= length(s); i++) {
          c = substr(s, i - 1, 1)
          if (substr(s, i, 1) == "#" && (c == " " || c == "\t" || c == ";") && !inq(s, i)) return substr(s, 1, i - 1)
        }
        return s
      }
      BEGIN {
        NK = split("log notes outbox heartbeat activity runs output manifest context body plan", K, " ")
        E = "([^A-Za-z0-9_]|$)"
        RE["log"] = "(pipeline[.]log([\"\047 \t;)]|$)|[$][{]?_?[A-Za-z0-9_]*(LOG_FILE|log_file)" E "|[$][{]?(log|plog|_?[a-z]+_log)" E ")"
        RE["notes"] = "(notes[.]md|[$][{]?_?[A-Za-z0-9_]*(notes|NOTES)(_file|_FILE|_path|_PATH|_md|_MD)?" E ")"
        RE["outbox"] = "(outbox[.]jsonl|[$][{]?_?[A-Za-z0-9_]*(outbox|OUTBOX)(_file|_FILE|_path|_PATH)?" E ")"
        RE["heartbeat"] = "(heartbeat[.]log|-heartbeat|[$][{]?_?[A-Za-z0-9_]*(HB_LOG_FILE|hb_file|HB_FILE|hb_log_file|hb_log)" E ")"
        RE["activity"] = "(activity[.]log|[$][{]?_?[A-Za-z0-9_]*(act_log|activity_log|ACTIVITY_LOG|activity_file|ACTIVITY_FILE)" E ")"
        RE["runs"] = "(runs[.]jsonl|[$][{]?_?[A-Za-z0-9_]*(runs|RUNS)(_file|_FILE|_path|_PATH|_jsonl|_JSONL)" E ")"
        RE["output"] = "(-gen[^ \t\"\047/]*[.](json|ndjson|stderr)|[$][{]?_?[A-Za-z0-9_]*(capture|CAPTURE|stdout_file|STDOUT_FILE|stderr_file|STDERR_FILE)" E ")"
        RE["manifest"] = "((epic|planner|tickets/[^ \t\"\047]*)/manifest[.]json|[$][{]?_?[A-Za-z0-9_]*(manifest_path|manifest_file|MANIFEST_PATH|MANIFEST_FILE|epic_manifest|ticket_manifest|EPIC_MANIFEST|TICKET_MANIFEST)" E ")"
        RE["context"] = "(context[.]md|[$][{]?_?(ctx|CTX|context|CONTEXT)(_file|_FILE|_path|_PATH|_md|_MD)?" E ")"
        RE["body"] = "(body[.]md|[$][{]?_?[A-Za-z0-9_]*(local_body_path|body_path|BODY_PATH|planner_body)" E ")"
        RE["plan"] = "(simple-fix[.]md|tasks[.]md|proposal[.]md|design[.]md|[$][{]?_?[A-Za-z0-9_]*(artifact_path|ARTIFACT_PATH|plan_path|PLAN_PATH|plan_file|PLAN_FILE|mode_plan)" E "|[$][{]?(artifact|art|ARTIFACT)" E ")"
        # Names another kind owns, removed before the log kind is matched (a
        # `$HB_LOG_FILE` or `$act_log` is not the pipeline log).
        OWNED = "[$][{]?_?[A-Za-z0-9_]*(HB_LOG_FILE|hb_log_file|hb_log|act_log|activity_log|ACTIVITY_LOG)" E
        # Exit and hook records sit beside the output capture; they are not it.
        NOTOUT = "-gen[^ \t\"\047/]*-(exit|hook)[.]json"
        RD = "(^|[^A-Za-z0-9_.-])(grep|egrep|fgrep|awk|gawk|sed|cat|tail|head|cut|wc|jq|sort|uniq|tac|md5sum|sha256sum|cksum|cmp|diff|python3)([ \t]|$)"
      }
      FNR == 1 { flush(last); last = FILENAME; hd = ""; split("", seen) }
      hd != "" {
        t = $0
        if (hdstrip) sub(/^\t+/, "", t)
        if (t == hd) hd = ""
        next
      }
      /^[ \t]*#/ { next }
      {
        orig = $0
        line = $0
        # A heredoc body is text: skipped up to its end word. A `<<` inside
        # quotes, after a comment mark or in arithmetic starts none.
        h = line
        gsub(/<<</, "   ", h)
        if (match(h, /<<-?[ \t]*["\047\\]?[A-Za-z_][A-Za-z0-9_]*/) && !inq(line, RSTART) && !arith(line, RSTART)) {
          hd = substr(h, RSTART, RLENGTH)
          hdstrip = (hd ~ /^<<-/)
          sub(/^<<-?[ \t]*["\047\\]?/, "", hd)
        }
        line = uncomment(line)
        # Writes and path arithmetic read nothing.
        gsub(/[0-9&]?>>?[ \t]*("[^"]*"|[^ \t;|&)]+)/, " ", line)
        gsub(/(basename|dirname)[ \t]+("[^"]*"|[^ \t;|&)]+)/, " ", line)
        isread = (line ~ RD)
        for (i = 1; i <= NK; i++) {
          k = K[i]
          t = line
          if (k == "log") gsub(OWNED, " ", t)
          else if (k == "output") gsub(NOTOUT, " ", t)
          if (isread && t ~ RE[k]) hit(k)
          else if (match(t, "<[ \t]*\"?" RE[k])) hit(k)
        }
      }
      END { flush(last) }
    ' "$@"
  )
}

_counts() {
  local files=()
  mapfile -t files < <(_control_files)
  _scan count "${files[@]}"
}

_lines() {
  local files=()
  mapfile -t files < <(_control_files)
  _scan lines "${files[@]}"
}

_rows() { # the baseline's data rows: path, kind, count, class, owner, reason
  [ -f "$BASELINE" ] || return 0
  awk -F'\t' '!/^#/ && NF > 0' "$BASELINE"
}

case "${1:-}" in
--counts)
  _counts
  exit 0
  ;;
--lines)
  _lines
  exit 0
  ;;
esac

FILTER="${1:-}"
PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then return 0; fi
  if "$@"; then
    echo "  PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $name"
    FAIL=$((FAIL + 1))
  fi
}

test_rows_are_well_formed() {
  [ -f "$BASELINE" ] || {
    echo "    no baseline at $BASELINE"
    return 1
  }
  local out
  out=$(awk -F'\t' -v ctl="$CONTROL" '
    BEGIN { while ((getline l < ctl) > 0) if (l !~ /^#/ && l != "") on[l] = 1 }
    /^#/ || NF == 0 { next }
    {
      w = sprintf("    line %d (%s %s): ", NR, $1, $2)
      if (NF != 6) { print w "needs 6 tab-separated columns: path, kind, count, class, owner, reason"; next }
      if ($2 !~ /^(log|notes|outbox|heartbeat|activity|runs|output|manifest|context|body|plan)$/) print w "kind must be log, notes, outbox, heartbeat, activity, runs, output, manifest, context, body or plan"
      if ($3 !~ /^[1-9][0-9]*$/) print w "count must be a whole number above 0 (remove a row at 0)"
      if ($4 == "decides") { if ($5 !~ /^phase-[0-9]+$/) print w "a decides row names its owner phase (phase-N)" }
      else if ($4 == "display") { if ($5 != "-") print w "a display row has owner -" }
      else print w "class must be decides or display"
      if ($6 ~ /^[ \t]*$/) print w "the reason is empty"
      if (!($1 in on)) print w "the file is not on scripts/no-eval-source-control.txt"
      if (($1 "\t" $2) in seen) print w "a second row for the same file and kind"
      seen[$1 "\t" $2] = 1
    }
  ' "$BASELINE")
  [ -z "$out" ] || {
    printf '%s\n' "$out"
    return 1
  }
}

test_counts_match_the_baseline() {
  local out
  out=$(awk -F'\t' '
    FNR == NR { got[$1 "\t" $2] = $3 + 0; next }
    /^#/ || NF < 3 { next }
    { want[$1 "\t" $2] = $3 + 0 }
    END {
      for (k in got) {
        w = (k in want) ? want[k] : 0
        split(k, p, "\t")
        if (got[k] > w) printf "HIGH\t%s\t%s\t%d\t%d\n", p[1], p[2], got[k], w
        else if (got[k] < w) printf "LOW\t%s\t%s\t%d\t%d\n", p[1], p[2], got[k], w
      }
      for (k in want) if (!(k in got)) { split(k, p, "\t"); printf "LOW\t%s\t%s\t0\t%d\n", p[1], p[2], want[k] }
    }
  ' <(_counts) <(_rows) | LC_ALL=C sort)
  [ -z "$out" ] && return 0
  local tag f kind got want
  while IFS=$'\t' read -r tag f kind got want; do
    if [ "$tag" = HIGH ]; then
      echo "    $f: $got read(s) of the $kind file, the baseline allows $want:"
      _scan lines "$f" | awk -v k="$kind" -F': ' '$2 == k { print "      " $0 }'
      echo "      Read the fact from control instead, or add the read to"
      echo "      scripts/bash-worker-reads-baseline.tsv under an '# allow-growth: <reason>' line."
    else
      echo "    $f: $got read(s) of the $kind file, the baseline says $want: lower the row (remove it at 0)."
    fi
  done <<<"$out"
  return 1
}

# _view_faults <file...> — the three rules of the header, one line per fault.
_view_faults() {
  [ "$#" -gt 0 ] || return 0
  (
    cd "$ROOT" || exit 1
    LC_ALL=C awk '
      function leave() {
        if (used && !opened) printf "%s:%d: $_WZ_PATH is used and wz_view or wz_open is not called in the same function\n", file, used
        used = opened = 0
      }
      FNR == 1 { leave(); file = FILENAME; fn = "" }
      /^[ \t]*#/ { next }
      match($0, /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/) {
        leave(); fn = $0; sub(/\(.*/, "", fn)
      }
      /(^|[^A-Za-z0-9_])(wz_(view|open)|_merge_log_readable) / { opened = 1 }
      /\$\{?_WZ_PATH/ && !used { used = FNR }
      {
        s = $0
        while (match(s, /(^|[^A-Za-z0-9_])[A-Za-z0-9_]*(_view|_VIEW)=/)) {
          v = substr(s, RSTART + RLENGTH)
          s = v
          if (v ~ /^"\$1"/) { takes[FILENAME "\t" fn] = 1; continue }
          if (v ~ /^"\$[2-9]"/) continue # bash_view_rules.py, rule 6
          if (v !~ /^"\$_WZ_PATH"/) printf "%s:%d: a _view variable is set from something else than \"$_WZ_PATH\"\n", FILENAME, FNR
        }
        n = split($0, w, /[ \t()]+/)
        for (i = 1; i < n; i++)
          if (w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*$/ && w[i + 1] ~ /^"/ && w[i + 1] !~ /^"\$(_WZ_PATH|[A-Za-z0-9_]*(_view|_VIEW))"/)
            call[++nc] = FILENAME "\t" w[i] "\t" FNR
      }
      /^\}/ && fn != "" { leave(); fn = "" }
      END {
        leave()
        for (i = 1; i <= nc; i++) {
          split(call[i], p, "\t")
          if ((p[1] "\t" p[2]) in takes) printf "%s:%s: %s takes a _view name and gets a plain path\n", p[1], p[3], p[2]
        }
      }
    ' "$@"
  )
}

test_views_come_from_the_checked_reader() {
  local files=() out
  mapfile -t files < <(_control_files)
  out=$(_view_faults "${files[@]}")
  [ -z "$out" ] || {
    printf '%s\n' "$out"
    return 1
  }
}

test_views_are_used_as_descriptors() { # bash_view_rules.py says the rules
  local files=() out f
  while IFS= read -r f; do
    case "$f" in */worker-zone.sh | *.py) ;; *) files+=("$f") ;; esac
  done < <(_control_files)
  out=$(cd "$ROOT" && python3 -I "$SCRIPT_DIR/bash_view_rules.py" "${files[@]}") || {
    printf '%s\n' "${out:-    bash_view_rules.py did not run}"
    return 1
  }
}

test_wrong_uses_of_a_view_are_found() {
  _T=${_T:-$(mktemp -d)}
  rm -rf "$_T/w" && mkdir -p "$_T/w"
  cat >"$_T/w/a.sh" <<'EOF'
reads() { wz_view "$1" && grep -q x "$_WZ_PATH"; }
keeps() {
  local a_view="$1"
  grep -q x "$a_view"
}
good() {
  wz_view "$log" || return 1
  local log_view="$_WZ_PATH"
  keeps "$log_view"
  reads "$log"
  grep -q x "$log_view"
  n=$(reads "$other")
  wz_open lock "$log" && exec 9>>"$_WZ_PATH"
  wz_close
}
gives_a_name() {
  wz_view "$log"
  reads "$_WZ_PATH"
}
loses_it() {
  wz_view "$log"
  if reads "$other"; then :; fi
  grep -q x "$_WZ_PATH"
}
cuts() {
  local log_view="$_WZ_PATH"
  tid="${log_view##*/}"
  echo x >>"$log_view"
  echo "cannot read $log_view"
}
global() {
  wz_view "$log"
  LOG_VIEW="$_WZ_PATH"
}
nested() {
  wz_open read "$a"
  locks
  wz_close
}
locks() {
  wz_open lock "$b"
  wz_close
}
EOF
  local out
  out=$(cd "$_T/w" && python3 -I "$SCRIPT_DIR/bash_view_rules.py" a.sh | sed -E 's/^a.sh:([0-9]+): ([0-9]).*/\1-\2/' | sort -n | tr '\n' ' ')
  [ "$out" = "18-1 23-3 27-2 28-2 29-2 33-5 37-4 " ] || {
    echo "    got: $out"
    return 1
  }
}

test_view_faults_are_found() {
  _T=${_T:-$(mktemp -d)}
  rm -rf "$_T/v" && mkdir -p "$_T/v"
  cat >"$_T/v/a.sh" <<'EOF'
good() {
  local log_view
  wz_view "$log" || return 1
  log_view="$_WZ_PATH"
  takes "$log_view" 3
}
takes() {
  local log_view="$1"
  grep -q x "$log_view"
}
plain_copy() {
  local LOG_VIEW="$log"
}
no_call() {
  grep -q x "$_WZ_PATH"
}
plain_arg() {
  takes "$log"
}
EOF
  local out
  out=$(ROOT="$_T/v" _view_faults a.sh | sed -E 's/^a.sh:([0-9]+):.*/\1/' | sort -n | tr '\n' ' ')
  [ "$out" = "12 15 18 " ] || {
    echo "    got: $out"
    return 1
  }
}

# The baseline against the base ref's: a new row, or a count above the base
# ref's, needs `# allow-growth: <reason>` on the line directly above it.
_base_baseline() {
  if [ -n "${BASH_WORKER_READS_BASE_FILE:-}" ]; then
    cat "$BASH_WORKER_READS_BASE_FILE" 2>/dev/null
    return
  fi
  git -C "$ROOT" rev-parse --verify -q "$BASE_REF^{commit}" >/dev/null 2>&1 || return 1
  git -C "$ROOT" show "$BASE_REF:scripts/bash-worker-reads-baseline.tsv" 2>/dev/null
}

test_baseline_only_shrinks_against_the_base_ref() {
  local base out
  base=$(_base_baseline) || {
    echo "  SKIP: no baseline at the base ref ($BASE_REF); nothing to compare with"
    return 0
  }
  [ -n "$base" ] || {
    echo "  SKIP: the base ref's baseline is empty; nothing to compare with"
    return 0
  }
  out=$(awk -F'\t' '
    FNR == NR { if ($0 !~ /^#/ && NF >= 3) b[$1 "\t" $2] = $3 + 0; next }
    /^#/ { marked = ($0 ~ /^# allow-growth:[ \t]*[^ \t]/); next }
    NF < 3 { marked = 0; next }
    {
      k = $1 "\t" $2; was = (k in b) ? b[k] : 0
      if ($3 + 0 > was && !marked) printf "    %s: kind %s is %d here and %d at the base ref.\n", $1, $2, $3, was
      marked = 0
    }
  ' <(printf '%s\n' "$base") "$BASELINE")
  [ -z "$out" ] || {
    printf '%s\n' "$out"
    echo "    The baseline only shrinks. Remove the new read, or put a line"
    echo "    '# allow-growth: <reason>' directly above the row in"
    echo "    scripts/bash-worker-reads-baseline.tsv, so the raise shows in review."
    return 1
  }
}

# ── Self-checks of the scanner and the ratchet (real tree only) ─────────────
_T=""
_cleanup() { if [ -n "$_T" ]; then rm -rf "$_T"; fi; }
trap _cleanup EXIT

# Two files with a read on the same line number: each is counted (the
# once-per-line mark is per file).
test_scanner_counts_each_file_on_its_own() {
  _T=${_T:-$(mktemp -d)}
  rm -rf "$_T/m" && mkdir -p "$_T/m/scripts"
  printf '%s\n' 'x=1' 'grep a "$log"' >"$_T/m/scripts/a.sh"
  printf '%s\n' 'y=1' 'tail -1 "$log"' >"$_T/m/scripts/b.sh"
  local got want
  got=$(ROOT="$_T/m" _scan count scripts/a.sh scripts/b.sh)
  want=$(printf 'scripts/a.sh\tlog\t1\nscripts/b.sh\tlog\t1')
  [ "$got" = "$want" ] || {
    printf '    got:\n%s\n    want:\n%s\n' "$got" "$want"
    return 1
  }
}

test_scanner_finds_each_kind() {
  _T=${_T:-$(mktemp -d)}
  rm -rf "$_T/s" && mkdir -p "$_T/s/scripts"
  cat >"$_T/s/scripts/a.sh" <<'EOF'
x=$(grep -c '|META|outcome|' "$LOG_FILE")
tail -1 "$log" | cut -d'|' -f2
while read -r l; do :; done <"$notes"
grep -A3 '## Complexity' "$dir/notes.md"
jq -r '.seq' "$outbox"
grep -c 'loop' "$hb_file"
awk 'END { print NR }' "${FLEET_PIPELINE_LOG_DIR}/T-1-pipeline.log"
grep -q '|heartbeat|pipeline-start|' "$HB_LOG_FILE"
awk -F'|' '$1 >= s' "$act_log" | wc -l
jq -e '.kind == "run"' "$runs_file"
tail -c 100 "$sd/${tid}-gen${g}.stderr"
jq -r '.stage' "$manifest_path"
grep -c 'a # b' "$notes"
echo "a <<EOF here"
n=$(( 1 << shift ))
jq -r '.seq' "$outbox_file"
grep -c x "$td/context.md"
sed -n 1p "$ctx"
t=$(cat "$pdir/body.md")
cat "$local_body_path"
cat "$td/simple-fix.md"
grep -c '^- ' <"$change/tasks.md"
grep x "$artifact_path"
EOF
  cat >"$_T/s/scripts/b.sh" <<'EOF'
# grep '|META|' "$LOG_FILE" in a comment
echo "x" >>"$LOG_FILE"
printf '%s\n' "$line" >"$notes"
tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
plog_append "$LOG_FILE" "META|x|info|y"
cat <<MSG
grep -q x "$LOG_FILE"
MSG
[ -f "$LOG_FILE" ] && echo here
x=1 #grep -q x "$LOG_FILE"
ls "$d"; #cat "$notes"
f=$(ls "$sd/${tid}"-gen*-exit.json | tail -1)
printf '%s' "$plan" | sed 1d
jq . "$ctx_count"
EOF
  local got want
  got=$(ROOT="$_T/s" _scan count scripts/a.sh scripts/b.sh)
  want=$(printf 'scripts/a.sh\t%s\n' 'log\t3' 'notes\t3' 'outbox\t2' 'heartbeat\t2' 'activity\t1' 'runs\t1' 'output\t1' 'manifest\t1' 'context\t2' 'body\t2' 'plan\t3')
  want=$(printf '%b' "$want")
  [ "$got" = "$want" ] || {
    printf '    got:\n%s\n    want:\n%s\n' "$got" "$want"
    return 1
  }
}

test_a_new_read_fails_and_names_the_line() {
  _T=${_T:-$(mktemp -d)}
  rm -rf "$_T/n" && mkdir -p "$_T/n/scripts"
  printf '%s\n' 'grep -q x "$LOG_FILE"' 'ok=1' 'tail -1 "$LOG_FILE"' >"$_T/n/scripts/c.sh"
  printf 'scripts/c.sh\n' >"$_T/n/control.txt"
  printf 'scripts/c.sh\tlog\t1\tdecides\tphase-7\tr\n' >"$_T/n/base.tsv"
  local out
  out=$(BASH_WORKER_READS_ROOT="$_T/n" BASH_WORKER_READS_BASELINE="$_T/n/base.tsv" \
    BASH_WORKER_READS_CONTROL="$_T/n/control.txt" bash "${BASH_SOURCE[0]}" 'counts match' 2>&1) && return 1
  command grep -q 'scripts/c.sh: 2 read(s) of the log file, the baseline allows 1' <<<"$out" &&
    command grep -q 'scripts/c.sh:3: log: tail -1' <<<"$out" || {
    printf '%s\n' "$out"
    return 1
  }
  # A lower count fails until the row is lowered.
  printf 'scripts/c.sh\tlog\t3\tdecides\tphase-7\tr\n' >"$_T/n/base.tsv"
  out=$(BASH_WORKER_READS_ROOT="$_T/n" BASH_WORKER_READS_BASELINE="$_T/n/base.tsv" \
    BASH_WORKER_READS_CONTROL="$_T/n/control.txt" bash "${BASH_SOURCE[0]}" 'counts match' 2>&1) && return 1
  command grep -q 'lower the row' <<<"$out" || return 1
  # The right count passes; a malformed row fails.
  printf 'scripts/c.sh\tlog\t2\tdecides\tphase-7\tr\n' >"$_T/n/base.tsv"
  BASH_WORKER_READS_ROOT="$_T/n" BASH_WORKER_READS_BASELINE="$_T/n/base.tsv" \
    BASH_WORKER_READS_CONTROL="$_T/n/control.txt" bash "${BASH_SOURCE[0]}" 'counts match' >/dev/null 2>&1 || return 1
  printf 'scripts/c.sh\tlog\t2\tdecides\t-\tr\n' >"$_T/n/base.tsv"
  BASH_WORKER_READS_ROOT="$_T/n" BASH_WORKER_READS_BASELINE="$_T/n/base.tsv" \
    BASH_WORKER_READS_CONTROL="$_T/n/control.txt" bash "${BASH_SOURCE[0]}" 'well formed' >/dev/null 2>&1 && return 1
  return 0
}

_base_case() { # <base rows> <current baseline text> — runs the one test
  _T=${_T:-$(mktemp -d)}
  rm -rf "$_T/b" && mkdir -p "$_T/b"
  printf '%b' "$1" >"$_T/b/base-ref.tsv"
  printf '%b' "$2" >"$_T/b/base.tsv"
  BASH_WORKER_READS_ROOT="$_T/b" BASH_WORKER_READS_BASELINE="$_T/b/base.tsv" BASH_WORKER_READS_CONTROL=/dev/null \
    BASH_WORKER_READS_BASE_FILE="$_T/b/base-ref.tsv" bash "${BASH_SOURCE[0]}" 'only shrinks' 2>&1
}

test_base_ref_check_needs_allow_growth() {
  local out base='scripts/a.sh\tlog\t2\tdecides\tphase-7\tr\n'
  out=$(_base_case "$base" 'scripts/a.sh\tlog\t3\tdecides\tphase-7\tr\n') && return 1
  command grep -q 'scripts/a.sh: kind log is 3 here and 2 at the base ref' <<<"$out" &&
    command grep -q "allow-growth: <reason>" <<<"$out" || return 1
  out=$(_base_case "$base" 'scripts/a.sh\tlog\t2\tdecides\tphase-7\tr\nscripts/b.sh\tnotes\t1\tdisplay\t-\tr\n') && return 1
  command grep -q 'scripts/b.sh: kind notes is 1 here and 0 at the base ref' <<<"$out" || return 1
  # A mark with no reason, or not directly above the row, does not count.
  _base_case "$base" '# allow-growth:\nscripts/a.sh\tlog\t3\tdecides\tphase-7\tr\n' >/dev/null && return 1
  _base_case "$base" '# allow-growth: moved\n# note\nscripts/a.sh\tlog\t3\tdecides\tphase-7\tr\n' >/dev/null && return 1
  _base_case "$base" '# allow-growth: a new detector\nscripts/a.sh\tlog\t3\tdecides\tphase-7\tr\n' >/dev/null || return 1
  _base_case "$base" 'scripts/a.sh\tlog\t1\tdecides\tphase-7\tr\n' >/dev/null || return 1
  # No base ref at all: a skip that passes.
  out=$(BASH_WORKER_READS_ROOT="$_T/b" BASH_WORKER_READS_BASELINE="$_T/b/base.tsv" BASH_WORKER_READS_CONTROL=/dev/null \
    BASH_WORKER_READS_BASE=no-such-ref bash "${BASH_SOURCE[0]}" 'only shrinks' 2>&1) || return 1
  command grep -q 'SKIP: no baseline at the base ref' <<<"$out"
}

echo "=== bash reads of worker-written files (control-run scripts) ==="
_run "baseline rows are well formed" test_rows_are_well_formed
_run "counts match the baseline" test_counts_match_the_baseline
_run "views come from the checked reader" test_views_come_from_the_checked_reader
_run "views are used as descriptors, not as names" test_views_are_used_as_descriptors
_run "the baseline only shrinks against the base ref" test_baseline_only_shrinks_against_the_base_ref
if [ -z "${BASH_WORKER_READS_ROOT:-}" ]; then
  _run "scanner finds each kind, and not writes, comments, heredocs, a quoted or arithmetic <<" test_scanner_finds_each_kind
  _run "scanner counts each file on its own" test_scanner_counts_each_file_on_its_own
  _run "a new read fails and names the file and line" test_a_new_read_fails_and_names_the_line
  _run "a view that is not one is found" test_view_faults_are_found
  _run "a view used as a name, and one that is lost, are found" test_wrong_uses_of_a_view_are_found
  _run "the base-ref check needs an allow-growth line" test_base_ref_check_needs_allow_growth
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0
exit 1
