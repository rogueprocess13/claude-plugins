#!/usr/bin/env bash
# plain-mode-cases.sh — the case generator behind test-plain-mode-diff.sh
# (control-trust-audit, slice S4). Not a test.
#
# Usage: bash plain-mode-cases.sh <lib dir> <old|plain>
#
# For each producer whose output a control-run script used to `eval`, and for
# each generated value, it prints the names the consumer reads, one line each:
#
#   <producer>|<case>|<NAME>|<value as hex>
#
#   old    the old consumer: `eval` of the producer's default output.
#   plain  the new consumer: kv_read (or a line reader) over the plain output.
#
# The two outputs must be equal, and equal to fixtures/plain-mode/old.txt,
# which was recorded with `old` from the lib directory of the commit before
# the plain modes existed. Paths are relative to a fresh work directory, so
# the output does not depend on where it runs.
#
# Producers: rpa (ticket-dir.sh resolve_plan_artifact), rcc
# (return-completeness-check.sh), blast (notes-parse.sh
# get_blast_radius_override), corr (corrections-parse.sh
# get_corrections_by_source), collect (collect_corrections_by_source output).
#
# The `eval` calls below are the old consumers under test, over values this
# file generates itself.

set -u
PM_LIB="${1:?lib dir}"
PM_MODE="${2:?old|plain}"
case "$PM_MODE" in old | plain) ;; *)
  echo "mode must be old or plain" >&2
  exit 2
  ;;
esac

_hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
_row() { printf '%s|%s|%s|%s\n' "$1" "$2" "$3" "$(_hex "$4")"; }

# Generated values. No newline (plain mode refuses it; the test asserts that
# apart) and no NUL (bash cannot hold one).
PM_VALUES=(
  'plain'
  'a b'
  "q'uote"
  'd"q'
  '$HOME'
  '$(id)'
  '`id`'
  ';x; echo y'
  'a*?[b]'
  ''
  $'t\tab'
  $'c\001x\033y'
  $'caf\303\251 \342\202\254'
  '-lead'
  'k=v=w'
  ' lead and trail '
  'back\slash\n'
  '~user'
  '#hash'
  '!bang'
  'a&b|c'
  '{a,b}'
  '<r>&2'
  $'\303\251'
)

PM_WORK=$(mktemp -d "${TMPDIR:-/tmp}/plain-mode-XXXXXX") || exit 1
trap 'rm -rf "$PM_WORK"' EXIT
cd "$PM_WORK" || exit 1

# ── rpa: resolve_plan_artifact ───────────────────────────────────────────────
_rpa_case() { # <case id> <args...>
  local id="$1" out rc=0 PLAN_MODE="" PLAN_PATH="" CHANGE_DIR="" KV_READ_SEEN=""
  shift
  if [ "$PM_MODE" = old ]; then
    out=$(resolve_plan_artifact "$@" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || eval "$out"
  else
    out=$(resolve_plan_artifact --plain "$@" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || kv_read PLAN_MODE PLAN_PATH CHANGE_DIR <<<"$out"
  fi
  _row rpa "$id" rc "$rc"
  _row rpa "$id" PLAN_MODE "$PLAN_MODE"
  _row rpa "$id" PLAN_PATH "$PLAN_PATH"
  _row rpa "$id" CHANGE_DIR "$CHANGE_DIR"
}

_rpa_all() (
  # shellcheck source=/dev/null
  source "$PM_LIB/ticket-dir.sh" || exit 1
  # shellcheck source=/dev/null
  [ "$PM_MODE" = old ] || source "$PM_LIB/ticket-tmp.sh" || exit 1
  local i v root
  for i in "${!PM_VALUES[@]}"; do
    v="${PM_VALUES[$i]}"
    case "$v" in "" | */*) continue ;; esac
    mkdir -p "rpa-$i" && cd "rpa-$i" || exit 1
    root="./$v"
    # simple-fix in the ticket dir
    mkdir -p "$root/sf/TST-1--slug" && : >"$root/sf/TST-1--slug/simple-fix.md"
    _rpa_case "$i-simple" TST-1 --root "$root/sf"
    # openspec change dir
    mkdir -p "$root/os/openspec/changes/tst-1-thing" && : >"$root/os/openspec/changes/tst-1-thing/tasks.md"
    _rpa_case "$i-openspec" TST-1 --root "$root/os"
    # the log names the plan
    mkdir -p "$root/lg/plans/x" && : >"$root/lg/plans/x/tasks.md"
    printf '2026-01-01T00:00:00Z|META|artifact|info|plan:%s\n' "$root/lg/plans/x/tasks.md" >log.txt
    _rpa_case "$i-logged" TST-1 --root "$root/lg" --log-file log.txt
    # nothing there
    mkdir -p "$root/none"
    _rpa_case "$i-none" TST-1 --root "$root/none"
    cd "$PM_WORK" || exit 1
  done
)

# ── rcc: return-completeness-check.sh ────────────────────────────────────────
_RCC_NAMES="RETURN_COMPLETENESS_STATUS UNCHECKED_COUNT TOTAL_COUNT TASKS_FILE UNCHECKED_ITEMS REASON ARTIFACT_TYPE HUMAN_UNCHECKED_COUNT HUMAN_UNCHECKED_ITEMS"

_rcc_case() ( # <case id> <args...>
  id="$1"
  shift
  rc=0
  for n in $_RCC_NAMES; do printf -v "$n" '%s' ""; done
  unset LOG_FILE TAP_LOG HB_LOG_FILE
  if [ "$PM_MODE" = old ]; then
    out=$(bash "$PM_LIB/return-completeness-check.sh" TST-1 "$@" 2>/dev/null) || rc=$?
    eval "$out"
  else
    # shellcheck source=/dev/null
    source "$PM_LIB/ticket-tmp.sh" || exit 1
    out=$(bash "$PM_LIB/return-completeness-check.sh" TST-1 --plain "$@" 2>/dev/null) || rc=$?
    # shellcheck disable=SC2086
    kv_read $_RCC_NAMES <<<"$out"
  fi
  _row rcc "$id" rc "$rc"
  for n in $_RCC_NAMES; do _row rcc "$id" "$n" "${!n}"; done
)

_rcc_all() {
  local i v d
  for i in "${!PM_VALUES[@]}"; do
    v="${PM_VALUES[$i]}"
    case "$v" in */*) continue ;; esac
    d="rcc-$i/x$v"
    mkdir -p "$d" || continue
    printf -- '- [x] done one\n- [ ] %s\n- [ ] [human] %s\n' "$v" "$v" >"$d/tasks.md"
    _rcc_case "$i-open" --tasks-file "$d/tasks.md"
    printf -- '- [x] %s\n' "$v" >"$d/tasks.md"
    _rcc_case "$i-done" --tasks-file "$d/tasks.md"
    printf '# Fix\n\n## Completion Checklist\n- [ ] %s\n- [x] other\n\n## Next\n- [ ] not counted\n' "$v" >"$d/simple-fix.md"
    _rcc_case "$i-simple" --simple-fix-file "$d/simple-fix.md"
    printf '# Fix\n' >"$d/simple-fix.md"
    _rcc_case "$i-nosection" --simple-fix-file "$d/simple-fix.md"
  done
  mkdir -p rcc-none
  _rcc_case none --repos-root "./rcc-none"
}

# ── blast: get_blast_radius_override ─────────────────────────────────────────
_blast_case() ( # <case id> <ticket dir>
  id="$1" td="$2" rc=0
  BLAST_OVERRIDE="" BLAST_REASON="" BLAST_ADDITIVE_SKIP="" BLAST_VALUE_ONLY_SKIP=""
  if [ "$PM_MODE" = old ]; then
    out=$(bash -c 'source "$1/notes-parse.sh"; get_blast_radius_override "$2"' _ "$PM_LIB" "$td" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || eval "$out"
  else
    # shellcheck source=/dev/null
    source "$PM_LIB/ticket-tmp.sh" || exit 1
    out=$(bash -c 'source "$1/notes-parse.sh"; get_blast_radius_override --plain "$2"' _ "$PM_LIB" "$td" 2>/dev/null) || rc=$?
    [ "$rc" -ne 0 ] || kv_read BLAST_OVERRIDE BLAST_REASON BLAST_ADDITIVE_SKIP BLAST_VALUE_ONLY_SKIP <<<"$out"
  fi
  _row blast "$id" rc "$rc"
  _row blast "$id" BLAST_OVERRIDE "$BLAST_OVERRIDE"
  _row blast "$id" BLAST_REASON "$BLAST_REASON"
  _row blast "$id" BLAST_ADDITIVE_SKIP "$BLAST_ADDITIVE_SKIP"
  _row blast "$id" BLAST_VALUE_ONLY_SKIP "$BLAST_VALUE_ONLY_SKIP"
)

_blast_all() {
  local i v d hdr
  hdr='| Target | Risk | d=1 (WILL BREAK) | d=2 (LIKELY AFFECTED) | Affected Flows | Edit |'
  for i in "${!PM_VALUES[@]}"; do
    v="${PM_VALUES[$i]}"
    # A table cell cannot hold the column separator.
    case "$v" in *"|"*) continue ;; esac
    d="blast-$i"
    mkdir -p "$d"
    {
      printf '# Notes\n\n## Blast Radius\n\n%s\n|---|---|---|---|---|---|\n' "$hdr"
      printf '| %s | HIGH | 5 callers | 1 | %s flow, other %s | modifying |\n' "$v" "$v" "$v"
      printf '| add%s | LOW | 7 callers | 0 | none | additive |\n' "$v"
      printf '| val%s | LOW | 9 callers | 0 | none | value-only |\n' "$v"
      printf '\n## Next\n'
    } >"$d/notes.md"
    _blast_case "$i" "$d"
  done
  mkdir -p blast-nosection && printf '# Notes\n' >blast-nosection/notes.md
  _blast_case nosection blast-nosection
  mkdir -p blast-missing
  _blast_case missing blast-missing
}

# ── corr: get_corrections_by_source, and collect ─────────────────────────────
_corr_case() ( # <case id> <notes> <source>
  id="$1" notes="$2" src="$3"
  # shellcheck source=/dev/null
  source "$PM_LIB/corrections-parse.sh" || exit 1
  set +eo pipefail
  count=0
  facts=() sources=() corrs=()
  if [ "$PM_MODE" = old ]; then
    CORRECTION_COUNT=0
    eval "$(get_corrections_by_source "$notes" "$src" 2>/dev/null)"
    count="${CORRECTION_COUNT:-0}"
    for ((k = 0; k < count; k++)); do
      f="CORRECTION_${k}_FACT" s="CORRECTION_${k}_SOURCE" c="CORRECTION_${k}_CORRECTED"
      facts+=("${!f}") sources+=("${!s}") corrs+=("${!c}")
    done
  else
    {
      IFS= read -r count || count=0
      for ((k = 0; k < count; k++)); do
        IFS= read -r f && IFS= read -r s && IFS= read -r c || break
        facts+=("$f") sources+=("$s") corrs+=("$c")
      done
    } < <(get_corrections_records "$notes" "$src" 2>/dev/null)
  fi
  _row corr "$id" count "$count"
  for ((k = 0; k < ${#facts[@]}; k++)); do
    _row corr "$id" "fact$k" "${facts[$k]}"
    _row corr "$id" "source$k" "${sources[$k]}"
    _row corr "$id" "corrected$k" "${corrs[$k]}"
  done
)

_corr_all() {
  local i v d
  mkdir -p corr/tickets
  for i in "${!PM_VALUES[@]}"; do
    v="${PM_VALUES[$i]}"
    d="corr/tickets/TST-$i--slug"
    mkdir -p "$d"
    {
      printf '# Notes\n\n<!-- CORRECTIONS -->\n- fact: f %s\n- source: Prescan\n- corrected: c %s\n<!-- /CORRECTIONS -->\n' "$v" "$v"
      printf '\n<!-- CORRECTIONS -->\n- fact: other %s\n- source: wiki\n- corrected: %s\n<!-- /CORRECTIONS -->\n' "$v" "$v"
      printf '\n<!-- CORRECTIONS -->\n- fact: f %s\n- source: prescan\n- corrected: later wins %s\n<!-- /CORRECTIONS -->\n' "$v" "$v"
      printf '\n<!-- CORRECTIONS -->\n- fact: torn %s\n' "$v"
    } >"$d/notes.md"
    _corr_case "$i-prescan" "$d/notes.md" prescan
    _corr_case "$i-wiki" "$d/notes.md" WIKI
    _corr_case "$i-nosuch" "$d/notes.md" nosuch
  done
  _corr_case missing corr/tickets/none/notes.md prescan
  # collect prints text; one mode only, so old and plain must print the same.
  local out
  out=$(
    # shellcheck source=/dev/null
    source "$PM_LIB/corrections-parse.sh" || exit 1
    collect_corrections_by_source prescan corr 50 | LC_ALL=C sort
  )
  _row collect all text "$out"
}

_rpa_all
_rcc_all
_blast_all
_corr_all
