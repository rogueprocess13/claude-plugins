#!/usr/bin/env bash
# vplan-parse.sh — shared Verification-Plan table parser (dor-readiness-gate-
# foundation, task 3.1). Sourceable bash library. Does NOT set -euo pipefail
# at file scope (caller controls error handling) — unlike audit-ac-
# testability.sh/audit-test-data-check.sh's pre-existing unconditional
# `set -eo pipefail` leak (task 4.5 fixes that leak; this is a fresh file
# written without it from the start).
#
# One parser for the `### Per-Criterion Verification` table, shared by
# gate-check.sh Check 2.6 and lib/dor-check.sh — see design.md Decision 5
# ("one Verification-Plan parser, extracted rather than added"). Before this
# file, Check 2.6 held the only implementation (gate-check.sh:445-467);
# adding a second independent parser in dor-check.sh would have guaranteed
# the two disagree about what "a complete row" means, on a channel that
# gates work.
#
# VPLAN_VERIFIABLE started as a verbatim extraction of Check 2.6's
# `grep -ciP '[✓Y]'` over the whole section. Because of `-i` that matched
# any y/Y anywhere in a row ("Agency", "yearly"), so VPLAN_UNVERIFIABLE
# almost never fired (#514). It now reads only the Verifiable column — see
# the verifiable-cell rule below.
#
# VPLAN_ROWS is NEW logic, not an extraction (design.md Decision 5,
# revision 2026-09-27): Check 2.6 has never had a concept of "total
# criterion rows" separate from "how many verifiable rows exist" — a 5-row
# table with 1 checked mark and a 1-row table with 1 checked mark behave
# identically in the pre-existing code. lib/tests/test-vplan-parse.sh
# designs its own row-counting test cases rather than treating this half as
# pinned by pre-existing fixtures.

# vplan_parse <text>
# Reads the full markdown text of a notes.md/body.md-shaped document (or
# stdin when no argument is given, matching audit-ac-testability.sh's
# convention) and extracts the `### Per-Criterion Verification` table under
# a `## Verification Plan` section.
#
# Sets two globals (uppercase, sourced-function convention — see
# audit-ac-testability.sh/audit-test-data-check.sh):
#   VPLAN_ROWS       — count of table rows in the per-criterion table (see
#                       row-counting rule below). 0 when the table section
#                       exists but has no data rows, or when there is no
#                       table at all — the exit code is what distinguishes
#                       "0 rows in a present table" from "no table".
#   VPLAN_VERIFIABLE — count of data rows whose Verifiable cell is a "yes"
#                       mark (see verifiable-cell rule below).
#
# Row-counting rule: a row is any line in the extracted section that starts
# with `|` (allowing leading whitespace) and is neither the header row
# (matched by its leading `| # |` cell — the documented schema's first
# column is always the row number, so this is precise where a substring
# match on the word "criterion" is not: a real data row's own criterion
# text can legitimately contain that word, e.g. "Vague criterion") nor the
# separator row (a line whose only non-whitespace characters between the
# outer `|`s are `-`, `:`, and `|`). A malformed row — wrong cell count,
# blank cells — still counts as one row: it is evidence a criterion was
# attempted, which is exactly what the advisory code VPLAN_ROW_GAP needs to
# compare against the ticket's AC count.
#
# Verifiable-cell rule (#514): each table (a run of consecutive `|` lines)
# takes its first row as its header. The Verifiable column is the header cell
# whose text, with `*`/`_`/backtick markup stripped and lower-cased, starts
# with "verifiable"; columns may come in any order. Only that cell of each
# data row is read. It counts when, trimmed, markup-stripped and case-folded,
# it is exactly `✓`, `✔` (with or without the emoji variation selector), `✅`,
# `y` or `yes` (no-break spaces trimmed too). Anything else — blank, `✗`, `x`, `n`, `partial`, prose — does
# not count. What the writers emit: ticket-appraise-exec writes `✓`/`✗`;
# ticket-planner's planner_ticketgen_vplan writes `✓` or a blank cell;
# hand-written plans use `Y`/`Yes`. Cells are split on unescaped `|` only:
# `\|` (how the #499 composer escapes a pipe inside a cell) is swapped for a
# sentinel first, as dor-check.sh's _dor_td_items does. A row too short to
# reach the Verifiable column does not count. When Verifiable is the last
# header column and a row has extra cells (an unescaped `|` in an earlier
# cell, e.g. a menu path `Settings | Users`), its last cell is read.
#
# Per-column evidence (seam audit Track 0.3): VPLAN_V_ROLE, VPLAN_V_NAV,
# VPLAN_V_DATA and VPLAN_V_EXPECTED count the verifiable rows whose Role
# scope / Navigation path / Test data / Expected behavior cell (located by
# header name) actually states something — not blank, `-`, `—`, `?`, `tbd`,
# `todo`, `unknown`, `not recorded…`, and (except for Test data, where it
# means "no data needed") not `none`/`n/a`. verify-readiness.sh vouches for a
# prerequisite from the table only when every verifiable row fills it.
#
# No Verifiable column: a table whose header has no Verifiable cell adds 0
# to VPLAN_VERIFIABLE (its rows still count toward VPLAN_ROWS). There is no
# column to read, and guessing from the whole row is exactly the #514 bug.
# This fails in the safe direction: the ticket reads as "nothing marked
# verifiable" (advisory VPLAN_UNVERIFIABLE unless DOR_STRICT_VPLAN; Check
# 2.6 falls back to the plan artifact), never as falsely verifiable.
#
# Fenced code blocks (``` lines) inside the section are skipped for both
# counts: an example table quoted in a fence is not the plan.
#
# Exit 0 — a `## Verification Plan` section and a non-empty
#          `### Per-Criterion Verification` subsection were both found
#          (VPLAN_ROWS may still be 0 if the table has no data rows).
# Exit 1 — no usable table: empty input, no `## Verification Plan` heading,
#          or no `### Per-Criterion Verification` subsection under it.
vplan_parse() {
  # Read stdin only when called with no argument: an empty argument (e.g.
  # gate-check passing a missing notes.md) must not block on or consume stdin.
  local text
  if [ $# -gt 0 ]; then text=$1; else text=$(cat); fi

  VPLAN_ROWS=0
  VPLAN_VERIFIABLE=0
  VPLAN_V_ROLE=0 VPLAN_V_NAV=0 VPLAN_V_DATA=0 VPLAN_V_EXPECTED=0

  # CRLF bodies (pasted from a web editor) would otherwise miss the anchored
  # subsection heading below.
  text=${text//$'\r'/}
  [ -n "$text" ] || return 1
  # A here-string, not `echo | grep -q`: grep -q exits on the first match, and
  # under the caller's pipefail the writer's SIGPIPE (rc 141) then reads as
  # "no Verification Plan" — every time for a large body, now and then for a
  # small one on a loaded host.
  grep -q '## Verification Plan' <<<"$text" 2>/dev/null || return 1

  local vplan_section
  vplan_section=$(echo "$text" | awk '/^### Per-Criterion Verification$/,/^## /' 2>/dev/null || true)
  [ -n "$vplan_section" ] || return 1

  local counts
  counts=$(printf '%s\n' "$vplan_section" | _vplan_scan counts 2>/dev/null) || counts="0 0 0 0 0 0"
  read -r VPLAN_ROWS VPLAN_VERIFIABLE VPLAN_V_ROLE VPLAN_V_NAV VPLAN_V_DATA VPLAN_V_EXPECTED <<<"$counts"
  local _v
  for _v in VPLAN_ROWS VPLAN_VERIFIABLE VPLAN_V_ROLE VPLAN_V_NAV VPLAN_V_DATA VPLAN_V_EXPECTED; do
    [[ "${!_v}" =~ ^[0-9]+$ ]] || printf -v "$_v" '%s' 0
  done

  return 0
}

# vplan_rows <text>
# The rows of the same `### Per-Criterion Verification` table, for a person
# to read (one-approval-action D7; approve.sh shows them before it asks).
# The same awk program as vplan_parse in its rows mode: a line is printed
# here exactly when vplan_parse counts it in VPLAN_ROWS, so the number of
# lines always equals VPLAN_ROWS (lib/tests/test-vplan-parse.sh holds the
# two together on every fixture).
# One line per row, three tab-separated fields:
#   # <TAB> criterion <TAB> yes|no
# `#` is the row's first cell and `criterion` the cell under the header that
# starts with "criterion" (the second cell when no header says so), both
# trimmed, as written; `yes` is the verifiable-cell rule of vplan_parse. A
# tab inside a cell becomes a space; a missing cell is empty.
# Reads stdin when called with no argument, like vplan_parse. Always exit 0:
# empty input, no section or no table prints nothing. The text is an
# agent's: the caller checks it is plain before it shows it.
vplan_rows() {
  local text
  if [ $# -gt 0 ]; then text=$1; else text=$(cat); fi
  text=${text//$'\r'/}
  [ -n "$text" ] || return 0
  grep -q '## Verification Plan' <<<"$text" 2>/dev/null || return 0
  local vplan_section
  vplan_section=$(echo "$text" | awk '/^### Per-Criterion Verification$/,/^## /' 2>/dev/null || true)
  [ -n "$vplan_section" ] || return 0
  printf '%s\n' "$vplan_section" | _vplan_scan rows 2>/dev/null || true
  return 0
}

# _vplan_scan <counts|rows> — the one table parser behind vplan_parse and
# vplan_rows; reads the extracted section on stdin.
# LC_ALL=C: compare the ✓/✔ marks byte-for-byte, and keep tolower ASCII-only.
_vplan_scan() {
  LC_ALL=C awk -v mode="$1" '
    function trim(s) {
      # Spaces, tabs and UTF-8 no-break spaces (\302\240) on either side.
      while (sub(/^([ \t]|\302\240)/, "", s)) {}
      while (sub(/([ \t]|\302\240)$/, "", s)) {}
      return s
    }
    function norm(s) { gsub(/[*_`]/, "", s); return tolower(trim(s)) }
    function cells(line, arr,   n, i) {
      line = trim(line); gsub(/\\\|/, "\001", line)
      sub(/^\|/, "", line); sub(/\|$/, "", line)
      n = split(line, arr, "|")
      for (i = 1; i <= n; i++) gsub(/\001/, "|", arr[i])
      return n
    }
    function yes(v) {
      v = norm(v)
      return v == "y" || v == "yes" || v == "\342\234\223" || v == "\342\234\224" || v == "\342\234\224\357\270\217" || v == "\342\234\205"
    }
    # A cell that states nothing. "none"/"n/a" do state something in the
    # Test data column ("no data needed"), so it passes allow_none=1.
    function filled(v, allow_none) {
      v = norm(v)
      if (v == "" || v == "-" || v == "\342\200\224" || v == "\342\200\223" || v == "?" || v == "tbd" || v == "todo" || v == "unknown" || v ~ /^not recorded/) return 0
      if (!allow_none && (v == "none" || v == "n/a" || v == "na")) return 0
      return 1
    }
    /^[ \t]*```/ { fence = !fence; intable = 0; next }
    fence { next }
    !/^[ \t]*\|/ { intable = 0; next }
    /^[ \t]*\|[-:| \t]+\|?[ \t]*$/ { next }
    {
      n = cells($0, c)
      if (!intable) {
        intable = 1; vcol = 0; hn = n; rcol = 0; ncol = 0; dcol = 0; ecol = 0; ccol = 0
        for (i = 1; i <= n; i++) {
          h = norm(c[i])
          if (!ccol && index(h, "criterion") == 1) ccol = i
          if (!vcol && index(h, "verifiable") == 1) vcol = i
          else if (!rcol && (index(h, "role") == 1 || index(h, "test user") > 0 || h == "user")) rcol = i
          else if (!ncol && (index(h, "navigation") > 0 || index(h, "nav") == 1)) ncol = i
          else if (!dcol && (index(h, "test data") > 0 || index(h, "data") == 1)) dcol = i
          else if (!ecol && index(h, "expected") == 1) ecol = i
        }
      }
      if ($0 ~ /^[ \t]*\|[ \t]*#[ \t]*\|/) next
      rows++
      # An unescaped | in an earlier cell adds cells. When Verifiable is the
      # last header column, the mark is still the last cell of the row.
      vc = vcol
      if (vcol && vcol == hn && n > hn) vc = n
      if (mode == "rows") {
        # Rows mode: the row as a person reads it, one line per counted row.
        cc = ccol ? ccol : 2
        num = (n >= 1) ? trim(c[1]) : ""
        crit = (cc <= n) ? trim(c[cc]) : ""
        gsub(/[\t\r\n]/, " ", num); gsub(/[\t\r\n]/, " ", crit)
        printf "%s\t%s\t%s\n", num, crit, ((vc && vc <= n && yes(c[vc])) ? "yes" : "no")
      }
      if (vc && vc <= n && yes(c[vc])) {
        ver++
        # Seam audit Track 0.3: per-column evidence from the verifiable rows
        # themselves — a self-ticked mark never vouches for an empty cell.
        if (rcol && rcol <= n && filled(c[rcol], 0)) vrole++
        if (ncol && ncol <= n && filled(c[ncol], 0)) vnav++
        if (dcol && dcol <= n && filled(c[dcol], 1)) vdata++
        if (ecol && ecol <= n && filled(c[ecol], 0)) vexp++
      }
    }
    END { if (mode != "rows") printf "%d %d %d %d %d %d\n", rows, ver, vrole, vnav, vdata, vexp }
  '
}

# ── Self-test mode ────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "Running self-tests..."

  full_table='## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Attorney clicks Send | global | /handover/ | none | Handover created | ✓ |
| 2 | Admin views handovers | role: admin | /admin/ | seed data: 3 | Handovers displayed | ✓ |
'
  vplan_parse "$full_table"
  [ "$VPLAN_ROWS" = "2" ] && echo "✓ VPLAN_ROWS counts data rows" || echo "✗ VPLAN_ROWS should be 2, got $VPLAN_ROWS"
  [ "$VPLAN_VERIFIABLE" = "2" ] && echo "✓ VPLAN_VERIFIABLE counts Verifiable-column marks" || echo "✗ VPLAN_VERIFIABLE should be 2, got $VPLAN_VERIFIABLE"

  rc=0
  vplan_parse "no verification plan here" || rc=$?
  [ "$rc" = "1" ] && echo "✓ absent section is exit 1" || echo "✗ absent section should be exit 1 (got $rc)"

  rc=0
  vplan_parse "## Verification Plan
**Date:** today" || rc=$?
  [ "$rc" = "1" ] && echo "✓ heading without per-criterion subsection is exit 1" || echo "✗ should be exit 1 (got $rc)"

  echo "Self-tests complete — run test-vplan-parse.sh for full coverage."
  exit 0
fi
