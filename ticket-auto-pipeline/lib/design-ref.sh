#!/usr/bin/env bash
# design-ref.sh — the `## Design reference` section of a UI ticket and the
# design-compare checklist ticket-verify fills and ticket-pr-review reads
# (GitHub #858).
#
# A UI ticket built from a design (wireframe, mockup, prototype) names it:
#
#   ## Design reference
#
#   **Design:** `screens/checkout.png`, `screens/checkout-390.png`
#
#   | Region | Decision |
#   |---|---|
#   | Stock panel, left of the scan section | match |
#   | Scan section | deviate: one column, the device has no camera |
#   | Promo banner | defer: a plain text notice shows in its place |
#
# Paths are relative to DESIGN_ROOT. The body is tracker text anyone can edit,
# so `init` copies a design file only when DESIGN_ROOT is set, the path is
# relative with no `..` part, it resolves (symlinks followed) to a regular file
# inside DESIGN_ROOT, and its extension is one of DESIGN_REF_EXTS. Anything else
# is reported DESIGN_FILE_REFUSED and never read.
# Each region is `match`, `deviate: <reason>` or `defer: <what shows in its
# place>`. A UI ticket with no design says so: `**Design:** none — <reason>`.
#
# Subcommands (the body is <ticket-dir>/context.md unless --body names a file):
#
#   design-ref.sh parse <ticket-dir> [--body F]
#       DESIGN_REF=present|none|absent|invalid, then DESIGN_FILE=<path> and
#       REGION=<n><TAB><region><TAB><match|deviate|defer><TAB><note> lines,
#       and DESIGN_REF_PROBLEM=<text> when invalid. Exit 0.
#   design-ref.sh wanted <ticket-dir> [--body F]
#       DESIGN_COMPARE=on when the body names design files, else off. Exit 0.
#   design-ref.sh root
#       The resolved DESIGN_ROOT (env, else REPOS_ROOT/CLAUDE.md; a relative
#       value is taken under REPOS_ROOT). Exit 1 with no output when unset.
#   design-ref.sh init <ticket-dir> [--body F]
#       Creates <ticket-dir>/artifacts/design-compare/, copies each design
#       file into it (design-<name>; design-2-<name> for a second file of that
#       name) and writes checklist.tsv with one row per region and an empty
#       result. A row of an existing checklist keeps its result while its
#       number, region and decision are unchanged (resume).
#       Prints DESIGN_COMPARE_DIR=, DESIGN_COPY=<file> per copied file,
#       DESIGN_FILE_MISSING=<path> per file not found under DESIGN_ROOT and
#       DESIGN_FILE_REFUSED=<path> (<reason>) per path that is not allowed
#       (see above). Exit 0; 1 when the body has no design files.
#   design-ref.sh mark <ticket-dir> <n> <present|missing|deviate|defer> [note]
#       Records the result for region <n>. Exit 2 on a bad result or row.
#   design-ref.sh review <ticket-dir> [--from N] [--body F]
#       One pr-review row (N<TAB>requirement<TAB>status) per `match` region:
#       ✅ when verify saw it present, ❌ when verify marked it missing or
#       deviating, ⚠️ when it was never checked (no checklist, no result, or
#       a result recorded for another region text).
#       Prints nothing when the body has no Design reference or no `match`
#       region. Exit 1 when any row is ❌, else 0.
#
# checklist.tsv: `#`-comment header, then n<TAB>region<TAB>decision<TAB>
# result<TAB>note. ticket-verify writes results only through `mark`.
#
# Sourceable (functions only, no shell options) and runnable. awk uses no
# regex intervals (mawk).

_DREF_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DESIGN_REF_EXTS="png jpg jpeg gif webp svg html htm pdf"
declare -f claude_md_setting >/dev/null 2>&1 ||
  source "$_DREF_LIB_DIR/claude-md-field.sh"

# _design_ref_section <body> — the `## Design reference` section, fenced
# blocks blanked. A heading inside a fence is not a boundary.
_design_ref_section() {
  printf '%s\n' "$1" | tr -d '\r' | awk '
    /^[[:space:]]*(```|~~~)/ { fence = !fence; if (on) print ""; next }
    fence { if (on) print ""; next }
    /^## / {
      h = tolower($0); sub(/^## +/, "", h); sub(/[[:space:]]+$/, "", h)
      on = (h == "design reference"); next
    }
    on { print }
  '
}

# design_ref_has_section <body> — rc 0 when the heading is present.
design_ref_has_section() {
  printf '%s\n' "$1" | tr -d '\r' | awk '
    /^[[:space:]]*(```|~~~)/ { fence = !fence; next }
    !fence && /^## / {
      h = tolower($0); sub(/^## +/, "", h); sub(/[[:space:]]+$/, "", h)
      if (h == "design reference") { found = 1; exit }
    }
    END { exit !found }
  '
}

_dref_trim() { sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

# design_ref_parse <body> — sets DESIGN_REF (present|none|absent|invalid),
# DESIGN_REF_FILES (newline list), DESIGN_REF_REGIONS (n<TAB>region<TAB>
# decision<TAB>note lines) and DESIGN_REF_PROBLEM.
design_ref_parse() {
  local body="$1" sec line val rest n=0 region dec note kind bad=""
  DESIGN_REF="absent" DESIGN_REF_FILES="" DESIGN_REF_REGIONS="" DESIGN_REF_PROBLEM=""
  design_ref_has_section "$body" || return 0
  sec=$(_design_ref_section "$body")

  line=$(grep -m1 -iE '^[[:space:]]*\*\*design:?\*\*:?' <<<"$sec" || true)
  val=$(sed -E 's/^[[:space:]]*\*\*[Dd][Ee][Ss][Ii][Gg][Nn]:?\*\*:?//' <<<"$line" | _dref_trim)
  if [ -z "$line" ] || [ -z "$val" ]; then
    DESIGN_REF="invalid"
    DESIGN_REF_PROBLEM="no **Design:** line naming the design file(s), or none — <reason>"
    return 0
  fi
  if grep -qiE '^`?none`?([^a-z]|$)' <<<"$val"; then
    rest=$(sed -E 's/^`?[Nn][Oo][Nn][Ee]`?//; s/^[[:space:]]*[-—–:,]*[[:space:]]*//' <<<"$val")
    if [ -z "$rest" ]; then
      DESIGN_REF="invalid"
      DESIGN_REF_PROBLEM="**Design:** none gives no reason"
    else
      DESIGN_REF="none"
    fi
    return 0
  fi
  if grep -q '`' <<<"$val"; then
    DESIGN_REF_FILES=$(grep -o '`[^`]*`' <<<"$val" | tr -d '`' | _dref_trim | grep . || true)
  else
    DESIGN_REF_FILES=$(tr ',' '\n' <<<"$val" | _dref_trim | grep . || true)
  fi
  if [ -z "$DESIGN_REF_FILES" ]; then
    DESIGN_REF="invalid"
    DESIGN_REF_PROBLEM="**Design:** names no file"
    return 0
  fi

  while IFS= read -r line; do
    case "$line" in *'|'*) ;; *) continue ;; esac
    line=$(sed -E 's/^[[:space:]]*\|//; s/\|[[:space:]]*$//' <<<"$line")
    region=$(cut -d'|' -f1 <<<"$line" | _dref_trim)
    dec=$(cut -d'|' -f2- <<<"$line" | tr '|' ' ' | _dref_trim)
    case "$region" in '' | *---* | :-*) continue ;; esac
    [ "$(tr '[:upper:]' '[:lower:]' <<<"$region")" = "region" ] && continue
    kind=$(sed -E 's/[[:space:]:].*//' <<<"$dec" | tr '[:upper:]' '[:lower:]')
    note=""
    case "$kind" in
    match) ;;
    deviate | defer)
      note=$(sed -E 's/^[A-Za-z]+[[:space:]]*:?[[:space:]]*//' <<<"$dec")
      [ -n "$note" ] || bad="${bad:+$bad; }'$region': $kind needs a reason after the colon"
      ;;
    *)
      bad="${bad:+$bad; }'$region': '$dec' is not match, deviate: <reason> or defer: <what shows instead>"
      continue
      ;;
    esac
    n=$((n + 1))
    DESIGN_REF_REGIONS+="${n}"$'\t'"${region//$'\t'/ }"$'\t'"${kind}"$'\t'"${note//$'\t'/ }"$'\n'
  done <<<"$sec"

  if grep -q '{[^}]*}' <<<"$DESIGN_REF_FILES"$'\n'"$DESIGN_REF_REGIONS"; then
    bad="${bad:+$bad; }template placeholders ({...}) are still in the section"
  fi
  if [ "$n" -eq 0 ] && [ -z "$bad" ]; then
    bad="no Region | Decision rows"
  fi
  if [ -n "$bad" ]; then
    DESIGN_REF="invalid"
    DESIGN_REF_PROBLEM="$bad"
    return 0
  fi
  DESIGN_REF="present"
}

# design_ref_root [repos_root] — the resolved DESIGN_ROOT, or rc 1.
# repos_root defaults to $REPOS_ROOT. The environment first, then a generated
# tickets file, then <repos_root>/CLAUDE.md (claude_md_setting). A relative
# value is taken under repos_root, the real REPOS_ROOT a run uses.
design_ref_root() {
  local v="${DESIGN_ROOT:-}" rr="${1:-${REPOS_ROOT:-}}"
  if [ -z "$v" ] && [ -n "$rr" ]; then
    v=$(claude_md_setting DESIGN_ROOT "$rr" 2>/dev/null) || v=""
  fi
  [ -n "$v" ] || return 1
  case "$v" in
  /*) ;;
  *) [ -n "$rr" ] && v="$rr/$v" ;;
  esac
  printf '%s\n' "${v%/}"
}

# _dref_body <ticket-dir> <body-file> — the body text, or rc 1.
_dref_body() {
  local ctx="${2:-$1/context.md}"
  [ -r "$ctx" ] || return 1
  cat "$ctx"
}

_dref_args() { # sets DREF_DIR DREF_BODY DREF_FROM DREF_REST from "$@"
  DREF_DIR="" DREF_BODY="" DREF_FROM=1 DREF_REST=()
  while [ $# -gt 0 ]; do
    case "$1" in
    --body)
      DREF_BODY="${2:-}"
      shift 2
      ;;
    --from)
      DREF_FROM="${2:-1}"
      shift 2
      ;;
    *)
      if [ -z "$DREF_DIR" ]; then DREF_DIR="$1"; else DREF_REST+=("$1"); fi
      shift
      ;;
    esac
  done
  case "$DREF_FROM" in '' | *[!0-9]*) DREF_FROM=1 ;; esac
}

_dref_checklist() { printf '%s/artifacts/design-compare/checklist.tsv' "$1"; }

# _dref_split <tab-separated line> — sets _DR_1 to _DR_5. An empty field
# stays empty (a `read` with a tab IFS would join the fields around it).
_dref_split() {
  local rest="$1" i
  for i in 1 2 3 4; do
    printf -v "_DR_$i" '%s' "${rest%%$'\t'*}"
    case "$rest" in *$'\t'*) rest="${rest#*$'\t'}" ;; *) rest="" ;; esac
  done
  _DR_5="$rest"
}

# _dref_row <checklist> <n> <region> [decision] — the checklist line of row
# <n> when it has a result and is for that region (and decision), else nothing.
_dref_row() {
  local line
  [ -f "$1" ] || return 0
  while IFS= read -r line; do
    case "$line" in '#'*) continue ;; esac
    _dref_split "$line"
    [ "$_DR_1" = "$2" ] || continue
    if [ "$_DR_2" = "$3" ] && [ -n "$_DR_4" ] && { [ $# -lt 4 ] || [ "$_DR_3" = "$4" ]; }; then
      printf '%s\n' "$line"
    fi
    return 0
  done <"$1"
  return 0
}

# _dref_refuse <path> <resolved-root> — why the path may not be read, or
# nothing when it may (it must still resolve inside the root).
_dref_refuse() {
  local f="$1" root="$2" ext
  [ -n "$root" ] || {
    echo "DESIGN_ROOT is not set or not a directory"
    return 0
  }
  case "$f" in
  /* | ~*) echo "absolute path" && return 0 ;;
  ..* | */..* | *'/../'* | *'/..') echo "'..' in the path" && return 0 ;;
  esac
  case "/$f/" in */../*)
    echo "'..' in the path"
    return 0
    ;;
  esac
  ext=$(tr '[:upper:]' '[:lower:]' <<<"${f##*.}")
  case " $DESIGN_REF_EXTS " in *" $ext "*) ;; *)
    echo "not a design file (allowed: $DESIGN_REF_EXTS)"
    return 0
    ;;
  esac
  return 0
}

design_ref_init() {
  local dir="$1" body="$2" root out f src base k why cl line old
  local -A used=()
  design_ref_parse "$body"
  [ "$DESIGN_REF" = "present" ] || return 1
  out="$dir/artifacts/design-compare"
  mkdir -p "$out" || return 1
  echo "DESIGN_COMPARE_DIR=$out"
  root=$(design_ref_root) || root=""
  [ -z "$root" ] || root=$(realpath -e -- "$root" 2>/dev/null) || root=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    why=$(_dref_refuse "$f" "$root")
    if [ -n "$why" ]; then
      echo "DESIGN_FILE_REFUSED=$f ($why)"
      continue
    fi
    src=$(realpath -e -- "$root/$f" 2>/dev/null) || src=""
    if [ -z "$src" ]; then
      echo "DESIGN_FILE_MISSING=$f"
      continue
    fi
    case "$src" in
    "$root"/*) ;;
    *)
      echo "DESIGN_FILE_REFUSED=$f (resolves outside DESIGN_ROOT)"
      continue
      ;;
    esac
    # Two files with one base name get two copies: the second is
    # design-2-<name>. The same file listed twice is one copy.
    base="design-$(basename "$f")" k=1
    while [ -n "${used[$base]:-}" ] && [ "${used[$base]}" != "$src" ]; do
      k=$((k + 1))
      base="design-$k-$(basename "$f")"
    done
    used[$base]="$src"
    if [ -f "$src" ] && cp -- "$src" "$out/$base" 2>/dev/null; then
      echo "DESIGN_COPY=$out/$base"
    else
      echo "DESIGN_FILE_MISSING=$f"
    fi
  done <<<"$DESIGN_REF_FILES"
  # One row per region of the body as it is now. A row of an existing
  # checklist keeps its result and note only when its number, region and
  # decision are the same, so a result never moves to another region.
  cl=$(_dref_checklist "$dir")
  {
    printf '# n\tregion\tdecision\tresult\tnote\n'
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      _dref_split "$line"
      old=$(_dref_row "$cl" "$_DR_1" "$_DR_2" "$_DR_3")
      if [ -n "$old" ]; then
        printf '%s\n' "$old"
      else
        printf '%s\t%s\t%s\t\t%s\n' "$_DR_1" "$_DR_2" "$_DR_3" "$_DR_4"
      fi
    done <<<"$DESIGN_REF_REGIONS"
  } >"$cl.tmp.$$" && mv "$cl.tmp.$$" "$cl"
  echo "DESIGN_CHECKLIST=$cl"
  return 0
}

design_ref_mark() {
  local dir="$1" n="$2" result="$3" note="${4:-}" cl tmp
  cl=$(_dref_checklist "$dir")
  case "$result" in present | missing | deviate | defer) ;; *)
    echo "design-ref: result '$result' is not present, missing, deviate or defer" >&2
    return 2
    ;;
  esac
  case "$n" in '' | *[!0-9]*)
    echo "design-ref: region number '$n' is not a number" >&2
    return 2
    ;;
  esac
  [ -f "$cl" ] || {
    echo "design-ref: no checklist at $cl — run init first" >&2
    return 2
  }
  awk -F'\t' -v n="$n" '!/^#/ && $1 == n { f = 1 } END { exit !f }' "$cl" || {
    echo "design-ref: no region $n in $cl" >&2
    return 2
  }
  note=$(tr '\t\n' '  ' <<<"$note")
  tmp="$cl.tmp.$$"
  awk -F'\t' -v OFS='\t' -v n="$n" -v r="$result" -v note="$note" '
    !/^#/ && $1 == n { $4 = r; if (note != "") $5 = note }
    { print }
  ' "$cl" >"$tmp" && mv "$tmp" "$cl"
}

design_ref_review() {
  local dir="$1" body="$2" from="$3" cl n region kind result fail=0 st req row
  design_ref_parse "$body"
  [ "$DESIGN_REF" = "present" ] || return 0
  cl=$(_dref_checklist "$dir")
  while IFS=$'\t' read -r n region kind _; do
    [ "$kind" = "match" ] || continue
    result=""
    row=$(_dref_row "$cl" "$n" "$region")
    [ -z "$row" ] || {
      _dref_split "$row"
      result="$_DR_4"
    }
    case "$result" in
    present) st="✅" req="Design: '$region' matches the design" ;;
    missing | deviate)
      st="❌" req="Design: '$region' should match the design, but verify marked it $result"
      fail=1
      ;;
    *)
      st="⚠️"
      if [ -f "$cl" ]; then
        req="Design: '$region' was not checked against the design (no verify result)"
      else
        req="Design: '$region' was not checked against the design (no design-compare checklist)"
      fi
      ;;
    esac
    printf '%s\t%s\t%s\n' "$from" "$req" "$st"
    from=$((from + 1))
  done <<<"$DESIGN_REF_REGIONS"
  return "$fail"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  cmd="${1:-}"
  shift || true
  case "$cmd" in
  parse | wanted | init | review)
    _dref_args "$@"
    [ -n "$DREF_DIR" ] || {
      echo "Usage: design-ref.sh $cmd <ticket-dir> [--body F]" >&2
      exit 2
    }
    body=$(_dref_body "$DREF_DIR" "$DREF_BODY") || {
      echo "design-ref: no readable body (${DREF_BODY:-$DREF_DIR/context.md})" >&2
      exit 2
    }
    case "$cmd" in
    parse)
      design_ref_parse "$body"
      echo "DESIGN_REF=$DESIGN_REF"
      while IFS= read -r f; do [ -n "$f" ] && echo "DESIGN_FILE=$f"; done <<<"$DESIGN_REF_FILES"
      while IFS= read -r r; do [ -n "$r" ] && echo "REGION=$r"; done <<<"$DESIGN_REF_REGIONS"
      [ -z "$DESIGN_REF_PROBLEM" ] || echo "DESIGN_REF_PROBLEM=$DESIGN_REF_PROBLEM"
      ;;
    wanted)
      design_ref_parse "$body"
      if [ "$DESIGN_REF" = "present" ]; then echo "DESIGN_COMPARE=on"; else echo "DESIGN_COMPARE=off"; fi
      ;;
    init) design_ref_init "$DREF_DIR" "$body" ;;
    review) design_ref_review "$DREF_DIR" "$body" "$DREF_FROM" ;;
    esac
    ;;
  mark) design_ref_mark "$@" ;;
  root) design_ref_root ;;
  *)
    echo "Usage: design-ref.sh parse|wanted|init|review <ticket-dir> [--body F] [--from N] | mark <ticket-dir> <n> <result> [note] | root" >&2
    exit 2
    ;;
  esac
fi
