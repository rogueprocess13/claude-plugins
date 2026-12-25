#!/usr/bin/env bash
# test-planner-specify-decisions.sh — Tests for planner-specify-decisions.sh
# (planner-specify-waiting-on-human).
#
# Pinned here:
#   1. The decision scan: line-anchored, fence-aware, `## Business Outcomes`
#      only, `### O<n>` ids matching the `specify-answer:O<n>` binding, one
#      decision per subsection, a stable hash8 keyed on the outcome id.
#   2. The tripwire: every non-fenced NEEDS_HUMAN_DECISION line the scan did
#      not take is listed with a reason, and warned about once per proposal.
#   3. The gate's return codes (0 clear, 3 open, 1 cannot scan), that it
#      writes no phase line, and that a `set -euo pipefail` caller survives rc 3.
#   4. Rendering and substitution: answer/defer lines never match the scan,
#      injection text stays literal, and only the target line changes.
#
# Every case is guarded on the function it needs, so on a checkout without
# the lib this file prints FAIL lines and a non-zero summary, never an
# unbound-function abort.
#
# Run: bash ticket-planner/lib/tests/test-planner-specify-decisions.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SD_LIB="${LIB_DIR}/planner-specify-decisions.sh"

WORK=$(mktemp -d)
trap 'chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"

source "${LIB_DIR}/planner-state.sh"
if [ -f "$SD_LIB" ]; then
  source "$SD_LIB"
fi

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

# need <case> <fn>... — fail the case (not the file) when a function is missing.
need() {
  local name="$1" fn
  shift
  for fn in "$@"; do
    if ! declare -f "$fn" >/dev/null; then
      fail "$name" "$fn missing"
      return 1
    fi
  done
  return 0
}

INIT="INIT-1700000000-4242"
N=0

# fresh — a new initiative with an empty state log; sets IDIR and PROP.
fresh() {
  N=$((N + 1))
  INIT="INIT-1700000000-$((4000 + N))"
  planner_state_init "$INIT" "classify client documents" >/dev/null
  IDIR=$(planner_initiative_dir "$INIT")
  PROP="${IDIR}/artifacts/proposal.md"
  LOG="${IDIR}/state.log"
}

# prop — write stdin as the proposal.
prop() { cat >"$PROP"; }

sha8_of() {
  printf '%s' "$1" | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } |
    cut -c1-8
}

scan() { planner_specify_decisions_scan "$INIT"; }
stray() { planner_specify_decisions_stray "$INIT"; }

# ── 2.2 Scan: positive ─────────────────────────────────────────────────────────

echo "=== scan: positive ==="

for sep in "—" "–" "--" "-" ":"; do
  name="scan accepts separator '${sep}'"
  need "$name" planner_specify_decisions_scan || continue
  fresh
  prop <<EOF
# Doc classification

## Business Outcomes

### O1
**Who:** Not specified.
**Outcome:** NEEDS_HUMAN_DECISION ${sep} which role consumes the classified documents?
EOF
  out=$(scan)
  want=$(printf 'O1\t%s\t7\twhich role consumes the classified documents?' \
    "$(sha8_of "$(printf 'O1\nwhich role consumes the classified documents?')")")
  if [ "$out" = "$want" ]; then pass "$name"; else fail "$name" "got [$out] want [$want]"; fi
done

name="scan accepts '### O1 — title' heading"
if need "$name" planner_specify_decisions_scan; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1 — Accountants
**Outcome:** NEEDS_HUMAN_DECISION — which role?
EOF
  out=$(scan)
  if [ "$(printf '%s' "$out" | cut -f1,3,4)" = "$(printf 'O1\t3\twhich role?')" ]; then pass "$name"; else fail "$name" "got [$out]"; fi
fi

name="scan reports two decisions in file order"
if need "$name" planner_specify_decisions_scan; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O3
**Outcome:** NEEDS_HUMAN_DECISION — third?
### O2
**Outcome:** Accountants see ready documents.
### O1
**Outcome:** NEEDS_HUMAN_DECISION — first?
EOF
  ids=$(scan | cut -f1 | tr '\n' ' ')
  if [ "$ids" = "O3 O1 " ]; then pass "$name"; else fail "$name" "got [$ids]"; fi
fi

name="scan hash is stable across runs"
if need "$name" planner_specify_decisions_scan; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION —   which   role?
EOF
  a=$(scan)
  b=$(scan)
  want=$(sha8_of "$(printf 'O1\nwhich role?')")
  if [ "$a" = "$b" ] && [ "$(printf '%s' "$a" | cut -f2)" = "$want" ] &&
    [ "$(printf '%s' "$a" | cut -f4)" = "which role?" ]; then
    pass "$name"
  else fail "$name" "a=[$a] b=[$b] want hash $want"; fi
fi

name="scan gives the same question at O1 and O2 different hashes"
if need "$name" planner_specify_decisions_scan; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION — which role?
### O2
**Outcome:** NEEDS_HUMAN_DECISION — which role?
EOF
  h1=$(scan | sed -n 1p | cut -f2)
  h2=$(scan | sed -n 2p | cut -f2)
  if [ -n "$h1" ] && [ -n "$h2" ] && [ "$h1" != "$h2" ]; then pass "$name"; else fail "$name" "h1=$h1 h2=$h2"; fi
fi

name="scan strips | and backticks from the question"
if need "$name" planner_specify_decisions_scan; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION — which `role` | team?
EOF
  q=$(scan | cut -f4)
  if [ "$q" = "which role team?" ]; then pass "$name"; else fail "$name" "got [$q]"; fi
fi

# ── 2.2 Scan: negative (+ tripwire reason) ─────────────────────────────────────

echo "=== scan: negative and tripwire ==="

# neg <name> <expected stray "line<TAB>reason" lines, or ""> — proposal on stdin.
neg() {
  local name="$1" want_stray="$2" out st
  need "$name" planner_specify_decisions_scan planner_specify_decisions_stray || return 0
  fresh
  prop
  out=$(scan)
  st=$(stray)
  if [ -n "$out" ]; then
    fail "$name" "scan reported [$out]"
  elif [ "$st" != "$want_stray" ]; then
    fail "$name" "stray [$st] want [$want_stray]"
  else
    pass "$name"
  fi
}

neg "backtick fence is not a marker" "" <<'EOF'
## Business Outcomes
### O1
```
**Outcome:** NEEDS_HUMAN_DECISION — fenced?
```
EOF

neg "tilde fence is not a marker" "" <<'EOF'
## Business Outcomes
### O1
~~~markdown
**Outcome:** NEEDS_HUMAN_DECISION — fenced?
~~~
EOF

neg "blockquote is not a marker" "$(printf '3\tvariant')" <<'EOF'
## Business Outcomes
### O1
> **Outcome:** NEEDS_HUMAN_DECISION — quoted?
EOF

neg "list item is not a marker" "$(printf '3\tvariant')" <<'EOF'
## Business Outcomes
### O1
- **Outcome:** NEEDS_HUMAN_DECISION — listed?
EOF

neg "inline code span is not a marker" "$(printf '3\tvariant')" <<'EOF'
## Business Outcomes
### O1
`**Outcome:** NEEDS_HUMAN_DECISION — inline?`
EOF

neg "prose mention is not a marker" "$(printf '3\tprose')" <<'EOF'
## Business Outcomes
### O1
**Outcome:** resolve NEEDS_HUMAN_DECISION markers
EOF

neg "**Outcome**: variant is not a marker" "$(printf '3\tvariant')" <<'EOF'
## Business Outcomes
### O1
**Outcome**: NEEDS_HUMAN_DECISION — variant?
EOF

neg "marker without separator is not a marker" "$(printf '3\tvariant')" <<'EOF'
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION which role?
EOF

neg "marker under ## Risk Register is outside" "$(printf '5\toutside')" <<'EOF'
## Business Outcomes
### O1
**Outcome:** Accountants see ready documents.
## Risk Register
**Outcome:** NEEDS_HUMAN_DECISION — misplaced?
EOF

neg "marker under another ## section is outside" "$(printf '3\toutside')" <<'EOF'
## Overview
### O1
**Outcome:** NEEDS_HUMAN_DECISION — misplaced?
## Business Outcomes
EOF

neg "marker before any ### O<n> is a heading problem" "$(printf '2\theading')" <<'EOF'
## Business Outcomes
**Outcome:** NEEDS_HUMAN_DECISION — no subsection?
EOF

for bad in "O0" "O01" "O1000" "Outcome 1" "O1:"; do
  neg "marker under '### ${bad}' is not asked" "$(printf '3\theading')" <<EOF
## Business Outcomes
### ${bad}
**Outcome:** NEEDS_HUMAN_DECISION — bad id?
EOF
done

name="second marker in one subsection is a duplicate"
if need "$name" planner_specify_decisions_scan planner_specify_decisions_stray; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION — first?
**Outcome:** NEEDS_HUMAN_DECISION — second?
EOF
  out=$(scan | cut -f1,3,4)
  st=$(stray)
  if [ "$out" = "$(printf 'O1\t3\tfirst?')" ] && [ "$st" = "$(printf '4\tduplicate')" ]; then
    pass "$name"
  else fail "$name" "scan [$out] stray [$st]"; fi
fi

name="duplicate ### O1 heading is a duplicate"
if need "$name" planner_specify_decisions_scan planner_specify_decisions_stray; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION — first?
### O1
**Outcome:** NEEDS_HUMAN_DECISION — again?
EOF
  out=$(scan | cut -f1,3)
  st=$(stray)
  if [ "$out" = "$(printf 'O1\t3')" ] && [ "$st" = "$(printf '5\tduplicate')" ]; then
    pass "$name"
  else fail "$name" "scan [$out] stray [$st]"; fi
fi

name="section ends at a level-1 heading"
if need "$name" planner_specify_decisions_scan planner_specify_decisions_stray; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** Fine.
# Appendix
### O2
**Outcome:** NEEDS_HUMAN_DECISION — appendix?
EOF
  out=$(scan)
  st=$(stray)
  if [ -z "$out" ] && [ "$st" = "$(printf '6\toutside')" ]; then pass "$name"; else fail "$name" "scan [$out] stray [$st]"; fi
fi

name="CRLF proposal still scans"
if need "$name" planner_specify_decisions_scan; then
  fresh
  printf '## Business Outcomes\r\n### O1\r\n**Outcome:** NEEDS_HUMAN_DECISION — crlf?\r\n' >"$PROP"
  out=$(scan | cut -f1,4)
  if [ "$out" = "$(printf 'O1\tcrlf?')" ]; then pass "$name"; else fail "$name" "got [$out]"; fi
fi

# ── 2.2 Placeholder ────────────────────────────────────────────────────────────

echo "=== placeholder ==="

for tail in "" " —" " :  "; do
  name="bare marker '${tail}' gets the placeholder question"
  need "$name" planner_specify_decisions_scan planner_specify_gate || continue
  fresh
  printf '## Business Outcomes\n### O2\n**Outcome:** NEEDS_HUMAN_DECISION%s\n' "$tail" >"$PROP"
  before=$(wc -l <"$LOG")
  q=$(scan | cut -f4)
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  after=$(wc -l <"$LOG")
  if [ "$q" = "(no question was written — state the business outcome for O2)" ] &&
    [ "$rc" -eq 3 ] && [ "$before" = "$after" ] && ! grep -q '|fail|' "$LOG"; then
    pass "$name"
  else fail "$name" "q=[$q] rc=$rc lines $before->$after"; fi
done

# ── 2.2 Tripwire: the gate warns once per proposal ─────────────────────────────

echo "=== tripwire ==="

name="gate warns once about a marker outside the section"
if need "$name" planner_specify_gate; then
  fresh
  prop <<'EOF'
## Business Outcomes
### O1
**Outcome:** Fine.
## Risk Register
**Outcome:** NEEDS_HUMAN_DECISION — misplaced?
EOF
  rc1=0
  planner_specify_gate "$INIT" || rc1=$?
  rc2=0
  planner_specify_gate "$INIT" || rc2=$?
  n=$(grep -c '|META|specify-gate|warn|' "$LOG" || true)
  line=$(grep '|META|specify-gate|warn|' "$LOG" | head -1 | cut -d'|' -f5)
  sha=$(sha256sum "$PROP" 2>/dev/null | cut -c1-8 || shasum -a 256 "$PROP" | cut -c1-8)
  if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$n" -eq 1 ] &&
    [ "$line" = "1 NEEDS_HUMAN_DECISION line(s) not asked: L5 outside [proposal ${sha}]" ]; then
    pass "$name"
  else fail "$name" "rc=$rc1/$rc2 warn lines=$n line=[$line]"; fi
fi

name="gate warns again after the proposal changes"
if need "$name" planner_specify_gate; then
  printf '%s\n' "**Outcome:** NEEDS_HUMAN_DECISION — also misplaced?" >>"$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  n=$(grep -c '|META|specify-gate|warn|' "$LOG" || true)
  if [ "$rc" -eq 0 ] && [ "$n" -eq 2 ] && grep -q 'L5 outside, L6 outside' "$LOG"; then pass "$name"; else fail "$name" "rc=$rc warn lines=$n"; fi
fi

name="fenced token never trips the tripwire"
if need "$name" planner_specify_gate; then
  fresh
  prop <<'EOF'
## Notes
```
**Outcome:** NEEDS_HUMAN_DECISION — example
```
EOF
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ] && ! grep -q 'specify-gate' "$LOG"; then pass "$name"; else fail "$name" "rc=$rc"; fi
fi

# ── 2.3 Gate ───────────────────────────────────────────────────────────────────

echo "=== gate ==="

OPEN_PROP='# Doc classification

## Business Outcomes

### O1
**Who:** Not specified.
**Need:** Not specified.
**Outcome:** NEEDS_HUMAN_DECISION — which role consumes the classified documents?
**Measure:** Not specified.
'

name="gate rc 0 with no proposal.md"
if need "$name" planner_specify_gate; then
  fresh
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ]; then pass "$name"; else fail "$name" "rc=$rc"; fi
fi

name="gate rc 0 with no markers"
if need "$name" planner_specify_gate; then
  fresh
  printf '## Business Outcomes\n### O1\n**Outcome:** Accountants see ready documents.\n' >"$PROP"
  before=$(cat "$LOG")
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$before" = "$(cat "$LOG")" ]; then pass "$name"; else fail "$name" "rc=$rc or log changed"; fi
fi

name="gate rc 3 with one open decision, and the halt report lists it"
if need "$name" planner_specify_gate planner_specify_halt_report; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  report=$(planner_specify_halt_report "$INIT" "$IDIR")
  if [ "$rc" -eq 3 ] &&
    grep -qF "Specify is waiting on 1 business decision(s)" <<<"$report" &&
    grep -qF "  O1  which role consumes the classified documents?" <<<"$report" &&
    grep -qF "bash lib/planner-stop-describe.sh ${INIT}, then /ticket-planner resume ${INIT} --answers <file>" <<<"$report" &&
    grep -qF "Proposal:   ${IDIR}/artifacts/proposal.md" <<<"$report"; then
    pass "$name"
  else fail "$name" "rc=$rc report=[$report]"; fi
fi

name="gate writes no phase line"
if need "$name" planner_specify_gate; then
  # Same initiative as above: a Specify start/done on record, then gate twice.
  planner_state_write "$INIT" Specify synthesize start "x"
  planner_state_write "$INIT" Specify synthesize "done" "x"
  before=$(grep -c '|Specify|\||Review|' "$LOG" || true)
  planner_specify_gate "$INIT" || true
  planner_specify_gate "$INIT" || true
  after=$(grep -c '|Specify|\||Review|' "$LOG" || true)
  pos=$(planner_position_derive "$INIT")
  if [ "$before" = "$after" ] && [ "$pos" = "Review" ]; then pass "$name"; else fail "$name" "$before -> $after, pos=$pos"; fi
fi

name="gate rc 0 after a hand edit"
if need "$name" planner_specify_gate; then
  sed -i 's/^\*\*Outcome:\*\* NEEDS_HUMAN_DECISION.*/**Outcome:** Accountants can see which documents are ready/' "$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ]; then pass "$name"; else fail "$name" "rc=$rc"; fi
fi

name="gate rc 0 after an answered line"
if need "$name" planner_specify_gate planner_specify_render_answer planner_specify_substitute; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  line=$(planner_specify_render_answer "Tax accountants preparing returns" 2 client)
  planner_specify_substitute "$PROP" "${PROP}.tmp" 8 "$line" && mv "${PROP}.tmp" "$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ]; then pass "$name"; else fail "$name" "rc=$rc"; fi
fi

name="gate rc 0 after a deferred line"
if need "$name" planner_specify_gate planner_specify_render_defer planner_specify_substitute; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  line=$(planner_specify_render_defer "which role consumes the classified documents?")
  planner_specify_substitute "$PROP" "${PROP}.tmp" 8 "$line" && mv "${PROP}.tmp" "$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ] && grep -qxF "**Outcome:** Deferred decision: which role consumes the classified documents?" "$PROP"; then
    pass "$name"
  else fail "$name" "rc=$rc"; fi
fi

name="gate rc 1 with an unreadable proposal"
if need "$name" planner_specify_gate; then
  if [ "$(id -u)" = "0" ]; then
    pass "$name (skipped: root can read anything)"
  else
    fresh
    printf '%s' "$OPEN_PROP" >"$PROP"
    chmod 000 "$PROP"
    rc=0
    planner_specify_gate "$INIT" 2>/dev/null || rc=$?
    chmod 644 "$PROP"
    if [ "$rc" -eq 1 ]; then pass "$name"; else fail "$name" "rc=$rc"; fi
  fi
fi

name="a set -euo pipefail caller survives rc 3"
if need "$name" planner_specify_gate; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  out=$(INIT="$INIT" SD_LIB="$SD_LIB" bash -c '
    set -euo pipefail
    source "$SD_LIB"
    _sd_rc=0; planner_specify_gate "$INIT" || _sd_rc=$?
    case "$_sd_rc" in
    0) echo "clear" ;;
    3) echo "halt rc=$_sd_rc" ;;
    *) echo "error rc=$_sd_rc" ;;
    esac
    echo "still alive"
  ' 2>&1) || true
  if [ "$out" = "$(printf 'halt rc=3\nstill alive')" ]; then pass "$name"; else fail "$name" "got [$out]"; fi
fi

name="sourcing the lib does not set errexit or nounset in the caller"
if [ -f "$SD_LIB" ]; then
  flags=$(SD_LIB="$SD_LIB" bash -c 'source "$SD_LIB"; echo "$-"')
  case "$flags" in
  *e* | *u*) fail "$name" "flags=$flags" ;;
  *) pass "$name" ;;
  esac
else
  fail "$name" "lib missing"
fi

# ── 2.5 Rendering and substitution ─────────────────────────────────────────────

echo "=== rendering and substitution ==="

name="answer line has the exact format"
if need "$name" planner_specify_render_answer; then
  got=$(planner_specify_render_answer "Tax accountants preparing returns" 2 client)
  if [ "$got" = '**Outcome:** Human decision (verbatim, round 2, client): "Tax accountants preparing returns"' ]; then
    pass "$name"
  else fail "$name" "got [$got]"; fi
fi

name="double quotes become single quotes"
if need "$name" planner_specify_render_answer; then
  got=$(planner_specify_render_answer 'the "senior" accountant' 1 operator)
  if [ "$got" = "**Outcome:** Human decision (verbatim, round 1, operator): \"the 'senior' accountant\"" ]; then
    pass "$name"
  else fail "$name" "got [$got]"; fi
fi

name="comments, tilde runs and the marker token are neutralised"
if need "$name" planner_specify_render_answer; then
  got=$(planner_specify_render_answer 'a <!-- hidden --> b ~~~~ c <!-- open d --> e NEEDS_HUMAN_DECISION f NEEDS_HUMAN<!-- x -->_DECISION' 1 client)
  case "$got" in
  *'<!--'* | *'-->'* | *'~~~'* | *NEEDS_HUMAN_DECISION*) fail "$name" "got [$got]" ;;
  *NEEDS-HUMAN-DECISION*) pass "$name" ;;
  *) fail "$name" "token not rewritten: [$got]" ;;
  esac
fi

name="defer line has the exact format"
if need "$name" planner_specify_render_defer; then
  got=$(planner_specify_render_defer "which role?")
  if [ "$got" = "**Outcome:** Deferred decision: which role?" ]; then pass "$name"; else fail "$name" "got [$got]"; fi
fi

name="render rejects a bad round or role"
if need "$name" planner_specify_render_answer; then
  r1=0
  planner_specify_render_answer "x" 0 client >/dev/null 2>&1 || r1=$?
  r2=0
  planner_specify_render_answer "x" 1 admin >/dev/null 2>&1 || r2=$?
  if [ "$r1" -ne 0 ] && [ "$r2" -ne 0 ]; then pass "$name"; else fail "$name" "r1=$r1 r2=$r2"; fi
fi

INJ='$(touch '"$WORK"'/pwned) `id` <!-- x --> NEEDS_HUMAN_DECISION — again'

name="injection text stays literal through render and substitute"
if need "$name" planner_specify_render_answer planner_specify_substitute planner_specify_decisions_scan planner_specify_decisions_stray; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  line=$(planner_specify_render_answer "$INJ" 1 client)
  planner_specify_substitute "$PROP" "${PROP}.tmp" 8 "$line" && mv "${PROP}.tmp" "$PROP"
  got=$(sed -n 8p "$PROP")
  if [ ! -e "$WORK/pwned" ] &&
    [ "$got" = "**Outcome:** Human decision (verbatim, round 1, client): \"\$(touch ${WORK}/pwned) \`id\` NEEDS-HUMAN-DECISION — again\"" ] &&
    [ -z "$(scan)" ] && [ -z "$(stray)" ]; then
    pass "$name"
  else fail "$name" "got [$got] pwned=$([ -e "$WORK/pwned" ] && echo yes || echo no)"; fi
fi

name="rendered and deferred lines never match the scan or the tripwire"
if need "$name" planner_specify_render_answer planner_specify_render_defer planner_specify_substitute planner_specify_decisions_scan planner_specify_decisions_stray; then
  fresh
  printf '## Business Outcomes\n### O1\n**Outcome:** NEEDS_HUMAN_DECISION — a?\n### O2\n**Outcome:** NEEDS_HUMAN_DECISION — NEEDS_HUMAN_DECISION b?\n' >"$PROP"
  a=$(planner_specify_render_answer "NEEDS_HUMAN_DECISION — yes" 1 client)
  d=$(planner_specify_render_defer "$(scan | sed -n 2p | cut -f4)")
  planner_specify_substitute "$PROP" "${PROP}.tmp" 3 "$a" && mv "${PROP}.tmp" "$PROP"
  planner_specify_substitute "$PROP" "${PROP}.tmp" 5 "$d" && mv "${PROP}.tmp" "$PROP"
  if [ -z "$(scan)" ] && [ -z "$(stray)" ]; then pass "$name"; else fail "$name" "scan [$(scan)] stray [$(stray)]"; fi
fi

name="substitute changes only the target line"
if need "$name" planner_specify_render_answer planner_specify_substitute; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  cp "$PROP" "${WORK}/orig.md"
  line=$(planner_specify_render_answer "Tax accountants" 1 client)
  planner_specify_substitute "$PROP" "${WORK}/new.md" 8 "$line"
  if [ "$(sed 8d "${WORK}/orig.md")" = "$(sed 8d "${WORK}/new.md")" ] &&
    [ "$(sed -n 8p "${WORK}/new.md")" = "$line" ] &&
    [ "$(wc -l <"${WORK}/orig.md")" = "$(wc -l <"${WORK}/new.md")" ] &&
    cmp -s "$PROP" "${WORK}/orig.md"; then
    pass "$name"
  else fail "$name" "diff: $(diff "${WORK}/orig.md" "${WORK}/new.md" | head -5)"; fi
fi

name="substitute refuses a line that is not a marker"
if need "$name" planner_specify_substitute; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  rc=0
  planner_specify_substitute "$PROP" "${WORK}/x.md" 6 "**Outcome:** x" 2>/dev/null || rc=$?
  rc2=0
  planner_specify_substitute "$PROP" "${WORK}/y.md" 99 "**Outcome:** x" 2>/dev/null || rc2=$?
  if [ "$rc" -eq 2 ] && [ "$rc2" -eq 2 ]; then pass "$name"; else fail "$name" "rc=$rc rc2=$rc2"; fi
fi

# ── 3.1 Parameters (planner-specify-parameters) ───────────────────────────────

echo "=== parameters ==="

PARAM_HDR='| Name | Key | Kind | Default | Value | Source |
|------|-----|------|---------|-------|--------|'

# contract — mark the current initiative as a contract initiative.
contract() { printf '%s|META|contract|start|specify-parameters-v1\n' "2026-01-01T00:00:00Z" >>"$LOG"; }

name="gate rc 3 on a parameter-only open row (contract)"
if need "$name" planner_specify_gate planner_params_scan; then
  fresh
  contract
  prop <<EOF
## Business Outcomes
### O1
**Outcome:** Accountants export invoices.

## Parameters

${PARAM_HDR}
| Invoice rounding | \`billing.total_rounding\` | rounding | half-up | NEEDS_HUMAN_DECISION — round each line, or only the invoice total? | — |
EOF
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 3 ] && ! grep -q 'specify-gate' "$LOG"; then pass "$name"; else fail "$name" "rc=$rc log=[$(grep specify-gate "$LOG")]"; fi
fi

name="halt report lists outcome and parameter lines (Review, mixed)"
if need "$name" planner_specify_gate planner_specify_halt_report planner_params_scan; then
  fresh
  contract
  prop <<EOF
## Business Outcomes
### O1
**Outcome:** NEEDS_HUMAN_DECISION — which role signs off?

## Parameters

${PARAM_HDR}
| Invoice rounding | \`billing.total_rounding\` | rounding | half-up | NEEDS_HUMAN_DECISION — round each line, or only the invoice total? | — |
| Idle timeout | \`auth.idle\` | duration | 30 minutes | 30 minutes | default |
EOF
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  report=$(planner_specify_halt_report "$INIT" "$IDIR")
  want="Specify is waiting on 1 business decision(s) and 1 parameter value(s) — the plan could not source them.

  O1  which role signs off?
  billing.total_rounding  round each line, or only the invoice total?

Answer:     bash lib/planner-stop-describe.sh ${INIT}, then /ticket-planner resume ${INIT} --answers <file>
            (or edit the Outcome line in proposal.md by hand, then /ticket-planner resume ${INIT})
Proposal:   ${IDIR}/artifacts/proposal.md"
  if [ "$rc" -eq 3 ] && [ "$report" = "$want" ]; then pass "$name"; else fail "$name" "rc=$rc report=[$report]"; fi
fi

name="halt report at Crosscheck names the second stop"
if need "$name" planner_specify_halt_report planner_params_scan; then
  report=$(planner_specify_halt_report "$INIT" "$IDIR" Crosscheck)
  first=$(head -1 <<<"$report")
  if [ "$first" = "Consensus left 2 decision(s) open — this is a second stop, after Consensus and before Crosscheck." ] &&
    [ "$(tail -n +2 <<<"$report")" = "$(planner_specify_halt_report "$INIT" "$IDIR" | tail -n +2)" ]; then
    pass "$name"
  else fail "$name" "report=[$report]"; fi
fi

name="outcome-only halt is unchanged for a contract initiative"
if need "$name" planner_specify_halt_report; then
  fresh
  printf '%s' "$OPEN_PROP" >"$PROP"
  legacy=$(planner_specify_halt_report "$INIT" "$IDIR")
  contract
  now=$(planner_specify_halt_report "$INIT" "$IDIR")
  if [ "$legacy" = "$now" ] && grep -qx "Specify is waiting on 1 business decision(s) — the proposal could not source them." <<<"$now"; then
    pass "$name"
  else fail "$name" "[$legacy] vs [$now]"; fi
fi

name="legacy initiative ignores a hand-written table"
if need "$name" planner_specify_gate planner_specify_decisions_stray; then
  fresh
  prop <<EOF
## Business Outcomes
### O1
**Outcome:** Fine.

## Parameters

${PARAM_HDR}
| Invoice rounding | \`billing.total_rounding\` | rounding | half-up | NEEDS_HUMAN_DECISION — per line? | — |
EOF
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  st=$(stray)
  if [ "$rc" -eq 0 ] && [ "$st" = "$(printf '9\toutside')" ]; then
    pass "$name"
  else fail "$name" "rc=$rc stray=[$st]"; fi
fi

name="tripwire skips valid parameter rows and lists an invalid one as param, once per sha8"
if need "$name" planner_specify_gate planner_specify_decisions_stray planner_params_scan; then
  fresh
  contract
  prop <<EOF
## Business Outcomes
### O1
**Outcome:** Fine.

## Parameters

${PARAM_HDR}
| Invoice rounding | \`billing.total_rounding\` | rounding | half-up | NEEDS_HUMAN_DECISION — per line? | — |
| Bad kind | \`misc.other\` | other | x | NEEDS_HUMAN_DECISION — never asked | — |

## Risks
**Outcome:** NEEDS_HUMAN_DECISION — stray
EOF
  st=$(stray)
  rc1=0
  planner_specify_gate "$INIT" || rc1=$?
  rc2=0
  planner_specify_gate "$INIT" || rc2=$?
  n=$(grep -c '|META|specify-gate|warn|' "$LOG" || true)
  line=$(grep '|META|specify-gate|warn|' "$LOG" | head -1 | cut -d'|' -f5)
  sha=$(sha256sum "$PROP" | cut -c1-8)
  if [ "$st" = "$(printf '10\tparam\n13\toutside')" ] && [ "$rc1" -eq 3 ] && [ "$rc2" -eq 3 ] && [ "$n" -eq 1 ] &&
    [ "$line" = "2 NEEDS_HUMAN_DECISION line(s) not asked: L10 param, L13 outside [proposal ${sha}]" ]; then
    pass "$name"
  else fail "$name" "stray=[$st] rc=$rc1/$rc2 n=$n line=[$line] sha=$sha"; fi
fi

name="gate under set -euo pipefail survives rc 3 from a parameter row"
if need "$name" planner_specify_gate planner_params_scan; then
  # shellcheck disable=SC2016  # inner script, expanded by the child shell
  out=$(REPOS_ROOT="$REPOS_ROOT" _SD_LIB="$SD_LIB" _LIB_DIR="$LIB_DIR" _INIT="$INIT" bash -c '
    set -euo pipefail
    source "${_LIB_DIR}/planner-state.sh"
    source "${_SD_LIB}"
    rc=0; planner_specify_gate "$_INIT" || rc=$?
    echo "rc=$rc"' 2>&1) || true
  if [ "$out" = "rc=3" ]; then pass "$name"; else fail "$name" "[$out]"; fi
fi

# ── A decorated marker under an outcome with no marker the scan takes ─────────
#
# The agent wrote that outcome O<n> needs a person's decision, in a form the
# scan refuses (list item, quote, code span, `**Outcome**:`, no separator).
# The gate stops and names the line; it takes no question text from it.

echo "=== unasked outcome markers ==="

unasked() { planner_specify_decisions_unasked "$INIT"; }

for form in '- **Outcome:** NEEDS_HUMAN_DECISION — listed?' \
  '> **Outcome:** NEEDS_HUMAN_DECISION — quoted?' \
  '`**Outcome:** NEEDS_HUMAN_DECISION — inline?`' \
  '**Outcome**: NEEDS_HUMAN_DECISION — colon outside?' \
  '**Outcome:** NEEDS_HUMAN_DECISION which role?'; do
  name="gate rc 3 for an unasked marker: ${form:0:24}"
  need "$name" planner_specify_gate planner_specify_decisions_unasked planner_specify_halt_report || continue
  fresh
  printf '## Business Outcomes\n### O1\n**Outcome:** Fine.\n### O2\n**Who:** Not specified.\n%s\n' "$form" >"$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  un=$(unasked)
  report=$(planner_specify_halt_report "$INIT" "$IDIR")
  if [ "$rc" -eq 3 ] && [ "$un" = "$(printf 'O2\t6')" ] && [ -z "$(scan)" ] &&
    grep -qF "  O2  proposal.md line 6" <<<"$report" &&
    grep -qF '**Outcome:** NEEDS_HUMAN_DECISION — <question>' <<<"$report" &&
    ! grep -qE 'listed\?|quoted\?|inline\?|colon outside\?|which role\?' <<<"$report" &&
    ! grep -qF "waiting on 0 business decision(s)" <<<"$report" &&
    grep -q '|META|specify-gate|warn|1 NEEDS_HUMAN_DECISION line(s) not asked: L6 variant ' "$LOG" &&
    ! grep -q '|fail|' "$LOG"; then
    pass "$name"
  else fail "$name" "rc=$rc unasked=[$un] report=[$report]"; fi
done

name="an unasked marker next to the exact marker of the same outcome adds no stop of its own"
if need "$name" planner_specify_gate planner_specify_decisions_unasked planner_specify_halt_report; then
  fresh
  printf '## Business Outcomes\n### O1\n**Outcome:** NEEDS_HUMAN_DECISION — which role?\n' >"$PROP"
  plain=$(planner_specify_halt_report "$INIT" "$IDIR")
  plain_init="$INIT"
  for order in before after; do
    fresh
    if [ "$order" = before ]; then
      printf '## Business Outcomes\n### O1\n- **Outcome:** NEEDS_HUMAN_DECISION — listed?\n**Outcome:** NEEDS_HUMAN_DECISION — which role?\n' >"$PROP"
    else
      printf '## Business Outcomes\n### O1\n**Outcome:** NEEDS_HUMAN_DECISION — which role?\n- **Outcome:** NEEDS_HUMAN_DECISION — listed?\n' >"$PROP"
    fi
    rc=0
    planner_specify_gate "$INIT" || rc=$?
    report=$(planner_specify_halt_report "$INIT" "$IDIR")
    want="${plain//${plain_init}/${INIT}}"
    if [ "$rc" -eq 3 ] && [ -z "$(unasked)" ] && [ "$report" = "$want" ]; then
      pass "$name (${order})"
    else fail "$name (${order})" "rc=$rc unasked=[$(unasked)] report=[$report]"; fi
  done
fi

name="a decorated marker outside an O<n> subsection, and a prose mention, still only warn"
if need "$name" planner_specify_gate planner_specify_decisions_unasked; then
  fresh
  {
    echo '## Business Outcomes'
    echo '- **Outcome:** NEEDS_HUMAN_DECISION — before any subsection'
    echo '### Notes'
    echo '- **Outcome:** NEEDS_HUMAN_DECISION — not an outcome id'
    echo '### O1'
    echo '**Outcome:** resolve NEEDS_HUMAN_DECISION markers'
    echo '## Risks'
    echo '- **Outcome:** NEEDS_HUMAN_DECISION — outside the section'
  } >"$PROP"
  rc=0
  planner_specify_gate "$INIT" || rc=$?
  if [ "$rc" -eq 0 ] && [ -z "$(unasked)" ] && grep -q '|META|specify-gate|warn|4 NEEDS_HUMAN_DECISION line(s) not asked' "$LOG"; then
    pass "$name"
  else fail "$name" "rc=$rc unasked=[$(unasked)] $(grep specify-gate "$LOG" || true)"; fi
fi

name="an unasked marker under an answered outcome still stops, and a hand edit releases it"
if need "$name" planner_specify_gate planner_specify_decisions_unasked; then
  fresh
  printf '## Business Outcomes\n### O1\n**Outcome:** Human decision (verbatim, round 1, operator): "accountants"\n* **Outcome:** NEEDS_HUMAN_DECISION — still open?\n' >"$PROP"
  rc1=0
  planner_specify_gate "$INIT" || rc1=$?
  un=$(unasked)
  printf '## Business Outcomes\n### O1\n**Outcome:** Human decision (verbatim, round 1, operator): "accountants"\n' >"$PROP"
  rc2=0
  planner_specify_gate "$INIT" || rc2=$?
  if [ "$rc1" -eq 3 ] && [ "$un" = "$(printf 'O1\t4')" ] && [ "$rc2" -eq 0 ] && [ -z "$(unasked)" ]; then
    pass "$name"
  else fail "$name" "rc=$rc1/$rc2 unasked=[$un]"; fi
fi

name="the stray list keeps its two columns"
if need "$name" planner_specify_decisions_stray; then
  fresh
  printf '## Business Outcomes\n### O1\n- **Outcome:** NEEDS_HUMAN_DECISION — listed?\n' >"$PROP"
  if [ "$(stray)" = "$(printf '3\tvariant')" ]; then pass "$name"; else fail "$name" "[$(stray)]"; fi
fi

# ── Open Gaps overlap (planner-open-gap-overlap slice C3b, tasks 3.6-3.9) ─────
#
# The gate's own META|open-gap|warn tripwire, the halt report's headline
# variant and "more rows" line, and byte-identity without the marker
# (fixtures/open-gap-overlap/unmarked.golden, captured with the libs of the
# base commit 3147f5d0 by og_unmarked_outputs).

echo "=== open gap overlap ==="

GAP_FIX="${SCRIPT_DIR}/fixtures/open-gap-overlap"
source "${GAP_FIX}/og-fixture.sh"
OG_INTENT="${WORK}/og-intent.md"
OG_OTHER="${WORK}/og-other.md"
OG_READY=1
og_seal "$OG_INTENT" || OG_READY=0
# shellcheck disable=SC2016 # jq program
og_seal "$OG_OTHER" '(.dimensions[] | select(.id == "edge_cases") | .gap) |= . + " Tag order on an article is not stated."' ||
  OG_READY=0

# og_fresh [unmarked] — recall proposal at Review, every anchor verifying,
# sealed intent attached; marked unless "unmarked".
og_fresh() {
  fresh
  for p in Appraisal Discovery Architecture Specify; do
    planner_state_write "$INIT" "$p" run start fixture >/dev/null
    planner_state_write "$INIT" "$p" run done fixture >/dev/null
  done
  og_proposal "$INIT"
  og_arch "$INIT"
  og_attach "$INIT" "$OG_INTENT"
  if [ "${1:-}" = unmarked ]; then
    planner_state_write "$INIT" META contract start specify-parameters-v1 >/dev/null
  else
    og_mark "$INIT"
  fi
}
# og_warn [code] — the META|open-gap|warn lines (of one code), message only.
og_warn() { grep "^[^|]*|META|open-gap|warn|${1:-}" "$LOG" | cut -d'|' -f5- || true; }
gate_rc() {
  local rc=0
  planner_specify_gate "$INIT" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}
psha() { _planner_specify_sha256 <"$PROP" | cut -c1-8; }

if [ "$OG_READY" != 1 ]; then
  fail "open gap overlap" "the fixture intents could not be sealed"
elif need "open gap overlap" planner_specify_gate planner_specify_halt_report _planner_open_gap_tripwire \
  _planner_params_gap_plan; then
  name="asked at the Specify stop: gate rc 3, no warn line, the headline names the plan's own notes"
  og_fresh
  rc=$(gate_rc)
  rep=$(planner_specify_halt_report "$INIT" /S)
  if [ "$rc" = 3 ] && [ -z "$(og_warn)" ] && ! grep -q '|META|specify-gate|' "$LOG" &&
    [ "$(head -1 <<<"$rep")" = "Specify is waiting on 0 business decision(s) and 2 parameter value(s) — the plan could not source them, or sourced them only from its own notes where the sealed intent left them open." ] &&
    grep -qF '  slug-empty-title  Specify assumed "rejected with the blank-title error" from the architecture notes, but the sealed intent left this open (edge_cases: "a title that slugifies to an empty string") — is that right?' <<<"$rep" &&
    ! grep -q 'more parameter row' <<<"$rep"; then
    pass "$name"
  else fail "$name" "rc=$rc warn=$(og_warn) rep=$rep"; fi

  name="halt report at Crosscheck keeps the second-stop headline"
  check_rep=$(planner_specify_halt_report "$INIT" /S Crosscheck)
  if [ "$(head -1 <<<"$check_rep")" = "Consensus left 2 decision(s) open — this is a second stop, after Consensus and before Crosscheck." ]; then
    pass "$name"
  else fail "$name" "$check_rep"; fi

  name="marked, but only a non-overlap row open: the existing headline, byte for byte"
  og_fresh
  # The password row by default (open, today's question); the two overlap rows
  # re-anchored outside the rule (discovery:), so no open row is the rule's.
  sed -i 's/architecture:"bcrypt with a cost of 10"/default/' "$PROP"
  sed -i 's/architecture:"A value that is not/discovery:"A value that is not/; s/architecture:"Title that slugifies/discovery:"Title that slugifies/' "$PROP"
  cat "${IDIR}/artifacts/architecture.md" >>"${IDIR}/artifacts/discovery.md"
  rep=$(planner_specify_halt_report "$INIT" /S)
  rep=$(head -1 <<<"$rep")
  if [ "$rep" = "Specify is waiting on 0 business decision(s) and 1 parameter value(s) — the plan could not source them." ]; then
    pass "$name"
  else fail "$name" "$rep"; fi

  name="edited copy: all three rows open, one INTENT_UNVERIFIED edited line, none on the second call, no stray marker"
  og_fresh
  echo "x" >>"${IDIR}/artifacts/intent.md"
  rc=$(gate_rc)
  rc2=$(gate_rc)
  if [ "$rc/$rc2" = "3/3" ] && [ "$(og_warn)" = "INTENT_UNVERIFIED edited [proposal $(psha)]" ] &&
    ! grep -q '|META|specify-gate|' "$LOG" &&
    [ "$(planner_params_scan "$INIT" | cut -f1 | paste -sd, -)" = "list-invalid-paging,slug-empty-title,auth.bcrypt_cost" ]; then
    pass "$name"
  else fail "$name" "rc=$rc/$rc2 warn=[$(og_warn)]"; fi

  name="a changed proposal writes the warn line again, once"
  printf '\nA closing note.\n' >>"$PROP"
  gate_rc >/dev/null
  gate_rc >/dev/null
  if [ "$(og_warn INTENT_UNVERIFIED | wc -l)" = 2 ] && grep -qxF "INTENT_UNVERIFIED edited [proposal $(psha)]" <<<"$(og_warn)"; then
    pass "$name"
  else fail "$name" "$(og_warn)"; fi

  name="edited copy: the halt report uses the overlap headline and the fallback question"
  rep=$(planner_specify_halt_report "$INIT" /S)
  if [[ "$(head -1 <<<"$rep")" == *"sourced them only from its own notes where the sealed intent left them open." ]] &&
    grep -qF '  auth.bcrypt_cost  Specify assumed "10" from the architecture notes, but the sealed intent could not be read, so it is asked — is that right?' <<<"$rep"; then
    pass "$name"
  else fail "$name" "$rep"; fi

  name="grill-me not installed: no row changes, one OPEN_GAP_SKIPPED unresolved line per proposal sha8"
  og_fresh
  o=$(
    _resolve_grill_seal() { :; }
    r1=$(gate_rc)
    r2=$(gate_rc)
    echo "$r1/$r2/$(planner_params_scan "$INIT" | wc -l)"
  )
  if [ "$o" = "0/0/0" ] && [ "$(og_warn)" = "OPEN_GAP_SKIPPED unresolved [proposal $(psha)]" ]; then
    pass "$name"
  else fail "$name" "o=$o warn=[$(og_warn)]"; fi

  name="no intent at all (raw idea): no row changes, no warn line"
  fresh
  og_proposal "$INIT"
  og_arch "$INIT"
  og_mark "$INIT"
  rc=$(gate_rc)
  if [ "$rc" = 0 ] && [ -z "$(og_warn)" ]; then pass "$name"; else fail "$name" "rc=$rc warn=$(og_warn)"; fi

  name="re-sealed intent, seven rows: five open, one INTENT_UNVERIFIED mismatch and one OPEN_GAP_CAP line, held rows in the halt report"
  fresh
  og_mark "$INIT"
  : >"${IDIR}/artifacts/architecture.md"
  {
    printf '# Proposal\n\n## Parameters\n\n| Name | Key | Kind | Default | Value | Source |\n|------|-----|------|---------|-------|--------|\n'
    for k in 1 2 3 4 5 6 7; do
      printf '| Policy number %s | `pol.k%s` | policy | as written | as written | architecture:"the stated choice for policy %s" |\n' "$k" "$k" "$k"
      printf 'the stated choice for policy %s\n' "$k" >>"${IDIR}/artifacts/architecture.md"
    done
  } >"$PROP"
  og_attach "$INIT" "$OG_INTENT"
  cp "$OG_OTHER" "${IDIR}/artifacts/intent.md"
  rc=$(gate_rc)
  gate_rc >/dev/null
  rep=$(planner_specify_halt_report "$INIT" /S)
  if [ "$rc" = 3 ] && [ "$(planner_params_scan "$INIT" | wc -l)" = 5 ] &&
    [ "$(og_warn)" = "INTENT_UNVERIFIED mismatch [proposal $(psha)]
OPEN_GAP_CAP 2 not asked: pol.k6,pol.k7 [proposal $(psha)]" ] &&
    grep -qxF '2 more parameter row(s) overlap an Open Gap and were not asked: pol.k6, pol.k7' <<<"$rep"; then
    pass "$name"
  else fail "$name" "rc=$rc warn=[$(og_warn)] rep=$rep"; fi

  name="unmarked fixture: scan, gate writes, halt report and describer JSON equal the base commit's"
  INIT="INIT-1700000000-0777"
  export REPOS_ROOT="${WORK}/repos-og-golden"
  mkdir -p "$REPOS_ROOT"
  og_unmarked_build "$INIT" "$OG_INTENT"
  got=$(og_unmarked_outputs "$INIT" "${LIB_DIR}/planner-stop-describe.sh")
  if [ "$got" = "$(cat "${GAP_FIX}/unmarked.golden")" ]; then pass "$name"; else
    fail "$name" "$(diff <(echo "$got") "${GAP_FIX}/unmarked.golden" | head -10)"
  fi
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
