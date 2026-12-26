#!/usr/bin/env bash
# public-check.sh — may this folder be published? (openspec change
# plugin-repo-split, design D2 step 3; task 5.2)
#
# Reads a folder that scripts/export-public.sh built and looks for four kinds
# of hit. It changes nothing and needs no network.
#
#   file   a file from a private plugin's folder, an omitted folder, a file
#          that the allow list does not name (a check of paths, not of text:
#          naming fleet-controller/ in text is allowed), or anything that is
#          no regular file: a symbolic link is always a hit, because its
#          target is outside what this check reads
#   name   a word from private-names.txt
#   token  a credential shape (TOKEN_SHAPES below) on a line that
#          allow-lines.tsv does not list
#   link   a relative Markdown link whose target is not in the folder, or a
#          match of private-links.txt
#
# The name, token and link patterns are matched against every path too (file
# names and folder names), not only against what the files hold. A path hit
# has no line number and says "in the path"; under a folder whose own name
# is a hit, the files are not listed again.
#
# Usage: public-check.sh [--report] [--lists DIR] <folder>
#   --report     print every hit; without it only the first hit and the
#                counts are printed
#   --lists DIR  where allow-list.txt, private-names.txt, private-links.txt
#                and allow-lines.tsv are read from (default: this script's
#                folder). Tests pass their own.
#
# Output, one hit per line on stdout: <kind><TAB><path>:<line><TAB><detail>
# (a file hit has no line number). A summary with the count per kind follows
# on stderr. allow-lines.tsv rows that matched nothing are named on stderr:
# they are stale and should be removed, but they are no hit.
#
# Every file is read as text (grep -a under LC_ALL=C), also one that looks
# binary; a file with NUL bytes is read a second time with them removed, so a
# name in a two-byte encoding is found too.
#
# The check never reads "could not look" as "nothing found": when grep fails
# (a bad pattern in a list, a file it cannot read) the pattern and grep's
# message are printed and the check stops with exit 2.
#
# Exit codes: 0 no hit, 1 at least one hit, 2 usage, a list is missing, or a
# scan could not be made.
set -euo pipefail

# The one committed regex for credential shapes (design D2), grep -E, case
# counts. It is wider than the pipeline's own lib/secret-patterns.sh on
# purpose: prefixes with no length rule, so a short or cut token is a hit
# too, and it is kept here, not read from the folder that is being checked.
# Shapes: GitHub (ghp_ gho_ ghu_ ghs_ ghr_, github_pat_), Linear, sk- keys,
# AWS key ids, Google API keys, Slack tokens and webhooks, a JWT, a URL with
# user:password@, and a key block.
# shellcheck disable=SC2016 # a regex, not a shell expression
TOKEN_SHAPES='gh[pousr]_|github_pat_|lin_(api|oauth)_|(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{16,}|AKIA|ASIA[A-Z0-9]{12,}|AIza[0-9A-Za-z_-]{10,}|xox[abposr]-|hooks\.slack\.com/services/|eyJ[A-Za-z0-9_-]{8,}\.eyJ|://[^[:space:]/:@]+:[^[:space:]/@]+@|-----BEGIN|PRIVATE KEY-----|\$2[aby]\$[0-9][0-9]\$'
# A value given to a key that names a secret (password = ..., "token": "...").
# Matched with no regard to case. Most hits are a variable or a made-up value
# in a test; each such line is read once and goes on allow-lines.tsv.
# shellcheck disable=SC2016 # a regex, not a shell expression
TOKEN_KEYED='(password|passwd|secret|token|api[_-]?key)["`]?[[:space:]]*[:=][[:space:]]*["`]?[^[:space:]"`<]{6,}'
# Together the two cover every class of the pipeline's own
# lib/secret-patterns.sh (SECRET_VALUE_PATTERN);
# scripts/tests/test-export-public.sh fails when that pattern gets a class
# that is no hit here.

# Top-level folders that are never public, whatever the allow list says.
PRIVATE_DIRS='fleet-controller ticket-planner grill-me openspec'

usage() {
  echo "usage: public-check.sh [--report] [--lists DIR] <folder>" >&2
  exit 2
}

REPORT=0
LISTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TREE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --report) REPORT=1 ;;
  --lists)
    [ "$#" -ge 2 ] || usage
    LISTS="$2"
    shift
    ;;
  -*) usage ;;
  *)
    [ -z "$TREE" ] || usage
    TREE="$1"
    ;;
  esac
  shift
done
if [ -z "$TREE" ] || [ ! -d "$TREE" ]; then usage; fi
TREE="$(cd "$TREE" && pwd)"

for f in allow-list.txt private-names.txt private-links.txt allow-lines.tsv; do
  [ -f "$LISTS/$f" ] || {
    echo "public-check.sh: missing list: $LISTS/$f" >&2
    exit 2
  }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
HITS="$WORK/hits.tsv"
RAW="$WORK/raw.tsv"
: >"$HITS"
: >"$RAW"

# Every file of the folder, without its own .git.
(cd "$TREE" && find . -path ./.git -prune -o -type f -print | sed 's|^\./||' | LC_ALL=C sort) >"$WORK/files.txt"

# Anything that is neither a regular file nor a folder: a symbolic link, a
# pipe, a device. None of them is ever exported.
(cd "$TREE" && find . -path ./.git -prune -o ! -type f ! -type d -print | sed 's|^\./||' | LC_ALL=C sort) |
  awk '{ print "file\t" $0 "\tnot a regular file (a symbolic link or a special file is never exported)" }' >>"$HITS"

# Every path, for the scan of names: files, folders (with "/" at the end)
# and the entries that are neither.
(cd "$TREE" && find . -mindepth 1 -path ./.git -prune -o -type d -printf '%p/\n' -o -print | sed 's|^\./||' | LC_ALL=C sort) >"$WORK/paths.txt"

# Files with NUL bytes, copied with the NULs removed, for the second read.
mkdir -p "$WORK/denul"
while IFS= read -r f; do
  [ -s "$TREE/$f" ] || continue
  if ! LC_ALL=C grep -qI -e '' "$TREE/$f"; then
    mkdir -p "$WORK/denul/$(dirname "$f")"
    tr -d '\000' <"$TREE/$f" >"$WORK/denul/$f"
  fi
done <"$WORK/files.txt"

# ── file ─────────────────────────────────────────────────────────────────────
awk -v private="$PRIVATE_DIRS" '
  BEGIN { n = split(private, p, " "); for (i = 1; i <= n; i++) priv[p[i]] = 1 }
  FILENAME == ARGV[1] {
    if ($0 ~ /^[[:space:]]*(#|$)/) next
    kind = $1; path = $0; sub(/^[^[:space:]]+[[:space:]]+/, "", path)
    if (kind == "omit") omit[++no] = path
    else if (kind == "export" || kind == "generated") ok[++nk] = path
    next
  }
  {
    top = $0; sub(/\/.*/, "", top)
    if (top in priv && top != $0) { print "file\t" $0 "\tin a private folder (" top "/)"; next }
    for (i = 1; i <= no; i++) if (covers(omit[i], $0)) { print "file\t" $0 "\tomitted by the allow list (" omit[i] ")"; next }
    for (i = 1; i <= nk; i++) if (covers(ok[i], $0)) next
    print "file\t" $0 "\tnot on the allow list"
  }
  function covers(rule, path) {
    if (rule ~ /\/$/) return index(path, rule) == 1
    return path == rule
  }
' "$LISTS/allow-list.txt" "$WORK/files.txt" >>"$HITS"

# ── name, token, link patterns ───────────────────────────────────────────────
# _grep_or_stop <kind> <pattern> <grep args...>: grep into $WORK/grep.out.
# grep's exit code is read by itself: 0 is a match, 1 is none, anything else
# stops the check.
_grep_or_stop() {
  local kind="$1" pattern="$2" rc=0
  shift 2
  LC_ALL=C grep "$@" -e "$pattern" >"$WORK/grep.out" 2>"$WORK/grep.err" || rc=$?
  if [ "$rc" -gt 1 ]; then
    {
      echo "public-check.sh: the scan could not be made (grep exit $rc), so nothing is known about this pattern:"
      echo "  kind: $kind"
      echo "  pattern: $pattern"
      sed 's/^/  grep: /' "$WORK/grep.err"
    } >&2
    exit 2
  fi
}

# _scan <kind> <detail> <grep option or ""> <pattern>: every matching line of
# every file, as <kind><TAB><path><TAB><line><TAB><detail><TAB><text> in $RAW,
# and every matching path as a hit.
_scan() {
  local kind="$1" detail="$2" pattern="$4" dir
  local -a opts=(-aE)
  [ -z "$3" ] || opts+=("$3")
  for dir in "$TREE" "$WORK/denul"; do
    (cd "$dir" && _grep_or_stop "$kind" "$pattern" "${opts[@]}" -rn --exclude-dir=.git .)
    LC_ALL=C awk -v kind="$kind" -v detail="$detail" '{
      line = $0; sub(/^\.\//, "", line)
      i = index(line, ":"); path = substr(line, 1, i - 1); line = substr(line, i + 1)
      i = index(line, ":"); num = substr(line, 1, i - 1); text = substr(line, i + 1)
      print kind "\t" path "\t" num "\t" detail "\t" text
    }' "$WORK/grep.out" >>"$RAW"
  done
  # Paths. The list is sorted, so a folder comes before what it holds: a
  # path under a folder that is itself a hit is not listed again.
  _grep_or_stop "$kind" "$pattern" "${opts[@]}" "$WORK/paths.txt"
  LC_ALL=C awk -v kind="$kind" -v detail="$detail" '{
    if (top != "" && index($0, top) == 1) next
    top = ($0 ~ /\/$/) ? $0 : ""
    path = $0; sub(/\/$/, "", path)
    print kind "\t" path "\t" detail " (in the path)"
  }' "$WORK/grep.out" >>"$HITS"
}

while IFS= read -r pat || [ -n "$pat" ]; do
  case "$pat" in '' | '#'*) continue ;; esac
  if [ "${pat#cs:}" != "$pat" ]; then
    _scan name "private name: ${pat#cs:}" "" "${pat#cs:}"
  else
    _scan name "private name: $pat" "-i" "$pat"
  fi
done <"$LISTS/private-names.txt"

_scan token "token shape" "" "$TOKEN_SHAPES"
_scan token "token shape: a value given to a secret's key" "-i" "$TOKEN_KEYED"

while IFS= read -r pat || [ -n "$pat" ]; do
  case "$pat" in '' | '#'*) continue ;; esac
  _scan link "not readable in public: $pat" "" "$pat"
done <"$LISTS/private-links.txt"

# Reviewed lines (allow-lines.tsv: <kind><TAB><path><TAB><line text>) are
# taken out. The text is compared without the white space at its two ends, so
# a re-indent needs no new review; any other change to the line does.
awk -F'\t' -v stale="$WORK/stale.txt" '
  function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
  FILENAME == ARGV[1] {
    if ($0 ~ /^[[:space:]]*(#|$)/) next
    text = $0; sub(/^[^\t]*\t[^\t]*\t/, "", text)
    key = $1 "\t" $2 "\t" trim(text); allow[key] = 1; row[key] = FNR
    next
  }
  {
    text = $0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t[^\t]*\t/, "", text)
    key = $1 "\t" $2 "\t" trim(text)
    if (key in allow) { used[key] = 1; next }
    # A line that two token patterns match is one hit.
    if ($1 == "token" && seen[$2, $3]++) next
    print $1 "\t" $2 ":" $3 "\t" $4
  }
  END { for (k in allow) if (!(k in used)) print row[k] >stale }
' "$LISTS/allow-lines.tsv" "$RAW" >>"$HITS"

# ── link: relative Markdown links ────────────────────────────────────────────
# A link inside a fenced block is an example and is not read. A target with a
# placeholder (<…>, {…}, $…) or with a scheme (https:, mailto:) is no file.
python3 - "$TREE" "$WORK/files.txt" >>"$HITS" <<'PY'
import os, re, sys

tree, listing = sys.argv[1], sys.argv[2]
link = re.compile(r'\]\(([^()\s]+)(?:\s+"[^"]*")?\)')
fence = re.compile(r'^\s*(```|~~~)')
with open(listing, encoding='utf-8') as fh:
    files = [l.rstrip('\n') for l in fh]
for rel in files:
    if not rel.endswith('.md'):
        continue
    try:
        with open(os.path.join(tree, rel), encoding='utf-8', errors='replace') as fh:
            lines = fh.readlines()
    except OSError:
        continue
    fenced = False
    for num, text in enumerate(lines, 1):
        if fence.match(text):
            fenced = not fenced
            continue
        if fenced:
            continue
        for target in link.findall(text):
            target = target.split('#', 1)[0]
            if not target or re.match(r'^[A-Za-z][A-Za-z0-9+.-]*:', target):
                continue
            if re.search(r'[<>{}$*|]', target):
                continue
            if target.startswith('/'):
                print(f'link\t{rel}:{num}\tabsolute path: {target}')
                continue
            dest = os.path.normpath(os.path.join(os.path.dirname(rel), target))
            if dest.startswith('..') or not os.path.exists(os.path.join(tree, dest)):
                print(f'link\t{rel}:{num}\tno such file in the export: {target}')
PY

# ── result ───────────────────────────────────────────────────────────────────
if [ -s "$WORK/stale.txt" ]; then
  echo "public-check.sh: allow-lines.tsv rows that match nothing (remove them): $(LC_ALL=C sort -n "$WORK/stale.txt" | tr '\n' ' ')" >&2
fi

TOTAL=$(wc -l <"$HITS")
if [ "$TOTAL" -eq 0 ]; then
  echo "public-check.sh: no hit in $(wc -l <"$WORK/files.txt") files" >&2
  exit 0
fi

if [ "$REPORT" -eq 1 ]; then
  cat "$HITS"
else
  head -n 1 "$HITS"
fi
{
  echo "public-check.sh: $TOTAL hit(s):$(awk -F'\t' '{ n[$1]++ } END { for (k in n) printf " %s=%d", k, n[k] }' "$HITS" | tr ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')"
  [ "$REPORT" -eq 1 ] || echo "public-check.sh: stopped at the first hit; --report prints all of them"
} >&2
exit 1
