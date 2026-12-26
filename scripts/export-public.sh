#!/usr/bin/env bash
# export-public.sh — build the public copy of ticket-auto-pipeline (openspec
# change plugin-repo-split, design D1, D2, D13; tasks 5.1 to 5.7).
#
# This repository holds four plugins and is the one place of development. The
# public repository (willard-pro/ticket-auto-pipeline, marketplace
# "willard-pro") receives one commit per pipeline release, made by this
# script. A person runs it, by hand; it is never part of `make test` or CI.
#
# What it does, in order:
#   1. Copies the files that scripts/export-public/allow-list.txt names, as
#      they are in the commit --ref names (default HEAD), into a scratch
#      folder. Only tracked files, so nothing a working tree holds by accident
#      is copied. The plugin keeps its ticket-auto-pipeline/ folder (D13).
#   2. Writes what the public repository needs besides the plugin, from
#      scripts/export-public/templates/: the Apache-2.0 LICENSE, NOTICE, the
#      public README.md, a Makefile and test runner, a CI workflow and the
#      issue templates; and computes the one-plugin marketplace file, the list
#      of the plugin's own test commands (from this repository's Makefile) and
#      CHANGELOG.md (the latest pipeline entries of the root CHANGELOG.md).
#   3. In the copy only: sets "license": "Apache-2.0" and the public
#      "repository" in the plugin's plugin.json, and the public repository as
#      the default of GITHUB_ISSUE_REPO (see ISSUE_REPO_MARK below).
#   4. Runs the public check (scripts/export-public/public-check.sh): file
#      paths, private names, token shapes, links. Any hit stops the export.
#   5. Runs the standalone check (scripts/export-public/standalone-check.sh):
#      the copy alone in an empty Claude home, with no network and no model.
#   6. Writes the copy into <out-dir>. When <out-dir> is a git repository it
#      commits there and tags the commit v<pipeline version>.
#
# It never pushes and never reads or writes a remote. A person pushes.
#
# Usage: export-public.sh [options] <out-dir>
#   --ref REF          the commit to export (default HEAD)
#   --report           run both checks, print every hit and every failed
#                      step, write nothing to <out-dir>, exit 1 unless clean
#   --keep-stage       keep the scratch copy and print its path (to read a
#                      copy that failed a check)
#   --no-standalone    skip step 5 (tests of this script; never for a release)
#   --full-tests       step 5 runs all of the plugin's tests, not the fast
#                      subset. For CI: never on a laptop
#   --source DIR       the repository to export from (default: this one)
#   --lists DIR        the folder of lists and templates (default:
#                      scripts/export-public beside this script)
#
# <out-dir> is a git repository with a clean work tree, an empty folder, or a
# path that does not exist yet. In a git repository every tracked file is
# replaced, so a file the release dropped is dropped there too.
#
# Exit codes: 0 exported (or --report found nothing), 1 a check failed or the
# export was refused, 2 usage, or the public check could not be made.
set -euo pipefail

PUBLIC_REPO="willard-pro/ticket-auto-pipeline"
PUBLIC_MARKETPLACE="willard-pro"
PLUGIN="ticket-auto-pipeline"
NOTES_ENTRIES=20

# The one substitution of the issue repository (task 2.4). In the copy, on
# every line of the plugin that carries this mark, the development
# repository's name becomes the public one. With no such line the step does
# nothing and says so; the public check then still finds the old name.
ISSUE_REPO_MARK='export-public:issue-repo'
PRIVATE_REPO_RE='(willard-pro|rogueprocess13)/claude-plugins'

usage() {
  echo "usage: export-public.sh [--ref REF] [--report] [--keep-stage] [--no-standalone] [--full-tests] [--source DIR] [--lists DIR] <out-dir>" >&2
  exit 2
}
say() { echo "export-public: $*" >&2; }
die() {
  say "$*"
  exit 1
}

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="$(cd "$HERE/.." && pwd)"
LISTS="$HERE/export-public"
REF="HEAD"
REPORT=0
KEEP=0
STANDALONE=1
FULL=0
OUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --ref | --source | --lists)
    [ "$#" -ge 2 ] || usage
    case "$1" in
    --ref) REF="$2" ;;
    --source) SOURCE="$2" ;;
    --lists) LISTS="$2" ;;
    esac
    shift
    ;;
  --report) REPORT=1 ;;
  --keep-stage) KEEP=1 ;;
  --no-standalone) STANDALONE=0 ;;
  --full-tests) FULL=1 ;;
  -*) usage ;;
  *)
    [ -z "$OUT" ] || usage
    OUT="$1"
    ;;
  esac
  shift
done
[ -n "$OUT" ] || usage
[ -d "$SOURCE" ] || die "no such folder: $SOURCE"
SOURCE="$(realpath "$SOURCE")"
TEMPLATES="$LISTS/templates"
for f in "$LISTS/allow-list.txt" "$TEMPLATES/LICENSE" "$TEMPLATES/NOTICE" "$TEMPLATES/README.md"; do
  [ -f "$f" ] || die "missing: $f"
done
for tool in git jq make python3 tar; do
  command -v "$tool" >/dev/null || die "$tool is needed"
done

sgit() { git -C "$SOURCE" "$@"; }
sgit rev-parse -q --verify "$REF^{commit}" >/dev/null || die "not a commit in $SOURCE: $REF"
COMMIT="$(sgit rev-parse "$REF^{commit}")"
VERSION="$(sgit show "$COMMIT:$PLUGIN/.claude-plugin/plugin.json" | jq -r '.version // empty')"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "no version in $PLUGIN/.claude-plugin/plugin.json at $REF"
TAG="v$VERSION"

# ── <out-dir>, checked before any work ───────────────────────────────────────
OUT_GIT=0
if [ "$REPORT" -eq 0 ]; then
  if [ -e "$OUT" ] && [ ! -d "$OUT" ]; then die "not a folder: $OUT"; fi
  OUT="$(realpath -m "$OUT")"
  case "$OUT/" in "$SOURCE/"*) die "<out-dir> is inside the repository that is exported: $OUT" ;; esac
  if [ -d "$OUT" ]; then
    if [ -e "$OUT/.git" ]; then
      OUT_GIT=1
      [ "$(git -C "$OUT" rev-parse --show-toplevel 2>/dev/null)" = "$OUT" ] || die "not the top of a git repository: $OUT"
      [ -z "$(git -C "$OUT" status --porcelain)" ] || die "the work tree of $OUT is not clean"
      if git -C "$OUT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
        die "$OUT already has the tag $TAG: this version is exported"
      fi
    elif [ -n "$(ls -A "$OUT")" ]; then
      die "$OUT is not empty and is not a git repository"
    fi
  fi
fi

STAGE_PARENT="${EXPORT_TMPDIR:-${TMPDIR:-/tmp}}"
mkdir -p "$STAGE_PARENT"
STAGE="$(mktemp -d "$STAGE_PARENT/export-public.XXXXXX")"
WORK="$(mktemp -d "$STAGE_PARENT/export-public-work.XXXXXX")"
cleanup() {
  rm -rf "$WORK"
  if [ "$KEEP" -eq 1 ]; then say "the copy is kept in $STAGE"; else rm -rf "$STAGE"; fi
}
trap cleanup EXIT

# ── 1. copy what the allow list names ────────────────────────────────────────
sgit ls-tree -r --name-only "$COMMIT" >"$WORK/tracked.txt"
awk -v plugin="$PLUGIN/" -v unlisted="$WORK/unlisted.txt" '
  FILENAME == ARGV[1] {
    if ($0 ~ /^[[:space:]]*(#|$)/) next
    kind = $1; path = $0; sub(/^[^[:space:]]+[[:space:]]+/, "", path)
    if (kind == "export") ex[++ne] = path
    else if (kind == "omit") om[++no] = path
    else if (kind != "generated") { print "bad line " FNR ": " $0 >unlisted; bad = 1 }
    next
  }
  {
    for (i = 1; i <= no; i++) if (covers(om[i], $0)) next
    for (i = 1; i <= ne; i++) if (covers(ex[i], $0)) { print; next }
    if (index($0, plugin) == 1) print $0 >unlisted
  }
  function covers(rule, path) {
    if (rule ~ /\/$/) return index(path, rule) == 1
    return path == rule
  }
' "$LISTS/allow-list.txt" "$WORK/tracked.txt" >"$WORK/copy.txt"
if [ -s "$WORK/unlisted.txt" ]; then
  say "under $PLUGIN/ but on no export or omit line of $LISTS/allow-list.txt:"
  sed 's/^/  /' "$WORK/unlisted.txt" >&2
  die "add an export or an omit line for each, then run again"
fi
[ -s "$WORK/copy.txt" ] || die "the allow list selects no file at $REF"
mapfile -t COPY <"$WORK/copy.txt"
sgit archive --format=tar "$COMMIT" -- "${COPY[@]}" | tar -x -C "$STAGE"
[ -f "$STAGE/$PLUGIN/.claude-plugin/plugin.json" ] || die "the copy has no $PLUGIN/.claude-plugin/plugin.json"

# ── 2. what the public repository needs besides the plugin ───────────────────
generated() { grep -qxF "generated $1" "$LISTS/allow-list.txt" || die "$1 is written by the export but is no generated line of allow-list.txt"; }
put() { # <template path> <path in the copy>
  generated "$2"
  [ -f "$TEMPLATES/$1" ] || die "missing template: $TEMPLATES/$1"
  mkdir -p "$(dirname "$STAGE/$2")"
  sed "s/@VERSION@/$VERSION/g" "$TEMPLATES/$1" >"$STAGE/$2"
}
put LICENSE LICENSE
put NOTICE NOTICE
put README.md README.md
put Makefile Makefile
put scripts/run-tests.sh scripts/run-tests.sh
put github/workflows/test.yml .github/workflows/test.yml
put github/ISSUE_TEMPLATE/agent-handoff-issue.yml .github/ISSUE_TEMPLATE/agent-handoff-issue.yml
put github/ISSUE_TEMPLATE/config.yml .github/ISSUE_TEMPLATE/config.yml
chmod +x "$STAGE/scripts/run-tests.sh"

# The marketplace file: one plugin, its version and description as released.
generated .claude-plugin/marketplace.json
mkdir -p "$STAGE/.claude-plugin"
OWNER="$(jq -r '.author.name // "willard-pro"' "$STAGE/$PLUGIN/.claude-plugin/plugin.json")"
jq -n --arg name "$PUBLIC_MARKETPLACE" --arg owner "$OWNER" --arg plugin "$PLUGIN" \
  --slurpfile p "$STAGE/$PLUGIN/.claude-plugin/plugin.json" '{
    name: $name,
    owner: {name: $owner},
    metadata: {description: "ticket-auto-pipeline: an autonomous ticket pipeline for Claude Code"},
    plugins: [{name: $plugin, version: $p[0].version, source: ("./" + $plugin), description: $p[0].description}]
  }' >"$STAGE/.claude-plugin/marketplace.json"

# The plugin's own test commands, from this repository's Makefile as it is at
# REF: the commands `make test` runs whose test file is in the copy and which
# name no folder that is not exported. The root is written as ${ROOT}.
generated scripts/test-commands.txt
{
  echo "# The plugin's test commands, one per line, run from the repository root"
  echo "# by scripts/run-tests.sh. Written when the release was made."
} >"$STAGE/scripts/test-commands.txt"
if sgit show "$COMMIT:Makefile" >"$WORK/Makefile" 2>/dev/null &&
  TARGETS="$(make -s --no-print-directory -C "$SOURCE" -f "$WORK/Makefile" print-test-targets 2>/dev/null)" &&
  [ -n "$TARGETS" ]; then
  # shellcheck disable=SC2086 # TARGETS is a list of make targets
  make -s -n --no-print-directory -C "$SOURCE" -f "$WORK/Makefile" $TARGETS 2>/dev/null |
    awk '{ if (sub(/\\$/, "")) { buf = buf $0; next } print buf $0; buf = "" }' |
    grep -E '(^|[[:space:]])(bash|python3 -m pytest)[[:space:]]' |
    grep -vE '^[[:space:]]*(echo|#)' |
    awk -v root="$SOURCE" -v plugin="$PLUGIN/" -v stage="$STAGE" '{
      cmd = $0
      while ((i = index(cmd, root)) > 0) cmd = substr(cmd, 1, i - 1) "${ROOT}" substr(cmd, i + length(root))
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", cmd)
      file = ""
      n = split(cmd, w, /[[:space:]]+/)
      for (i = 1; i <= n; i++) if (index(w[i], plugin) == 1) { file = w[i]; break }
      if (file == "" || (getline line < (stage "/" file)) < 0) next
      close(stage "/" file)
      if (cmd ~ /(^|[[:space:]"=])(\$\{ROOT\}\/)?(fleet-controller|ticket-planner|grill-me|scripts|openspec)\//) next
      print cmd
    }' >>"$STAGE/scripts/test-commands.txt" || true
fi
TEST_N=$(grep -cvE '^(#|$)' "$STAGE/scripts/test-commands.txt" || true)
[ "$TEST_N" -gt 0 ] || say "warning: no test command of the plugin was found in the Makefile at $REF"

# Release notes (task 5.7): the latest pipeline entries of the root
# CHANGELOG.md, each cut to its heading and first paragraph. The root file
# mixes all four plugins and is never copied. An entry whose heading starts
# with a version number is the pipeline's; an entry named for another plugin
# is left out. The notes pass the public check like every other file.
generated CHANGELOG.md
{
  echo "# Release notes"
  echo
  echo "The latest $NOTES_ENTRIES releases of ticket-auto-pipeline, newest first. Each entry is the"
  echo "first paragraph of its release note."
  echo
  if sgit show "$COMMIT:CHANGELOG.md" >"$WORK/CHANGELOG.md" 2>/dev/null; then
    awk -v max="$NOTES_ENTRIES" '
      /^## / {
        on = 0
        if ($0 ~ /^## [0-9]+\.[0-9]+\.[0-9]+/) {
          if (++n > max) exit
          on = 1; state = 0
          print; print ""
        }
        next
      }
      !on { next }
      /^[[:space:]]*$/ {
        if (state == 1) { print ""; if (heading) state = 0; else on = 0 }
        next
      }
      { if (state == 0) { state = 1; heading = ($0 ~ /^#/) } print }
    ' "$WORK/CHANGELOG.md"
  fi
  echo "Older releases are not published here."
} >"$STAGE/CHANGELOG.md"

# ── 3. changes made in the copy only ─────────────────────────────────────────
PJ="$STAGE/$PLUGIN/.claude-plugin/plugin.json"
jq --arg repo "https://github.com/$PUBLIC_REPO" '.license = "Apache-2.0" | .repository = $repo' "$PJ" >"$WORK/plugin.json"
cat "$WORK/plugin.json" >"$PJ"

MARKED=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  MARKED=$((MARKED + 1))
  sed -E -i "/$ISSUE_REPO_MARK/ s#$PRIVATE_REPO_RE#$PUBLIC_REPO#g" "$f"
done < <(LC_ALL=C grep -rlaF -e "$ISSUE_REPO_MARK" "$STAGE/$PLUGIN" || true)
if [ "$MARKED" -eq 0 ]; then
  say "warning: no line of $PLUGIN/ carries '$ISSUE_REPO_MARK': the default of GITHUB_ISSUE_REPO was not changed (task 2.4)"
fi

# ── 4. the public check ──────────────────────────────────────────────────────
FAILED=0
CHECK_ARGS=(--lists "$LISTS")
[ "$REPORT" -eq 0 ] || CHECK_ARGS+=(--report)
say "public check of $PLUGIN $VERSION ($(sgit rev-parse --short "$COMMIT"))"
CHECK_RC=0
bash "$LISTS/public-check.sh" "${CHECK_ARGS[@]}" "$STAGE" || CHECK_RC=$?
case "$CHECK_RC" in
0) ;;
1) FAILED=1 ;;
*)
  # The check could not look. That is never "nothing found".
  say "the public check could not be made (exit $CHECK_RC): nothing was written to $OUT"
  exit 2
  ;;
esac
if [ "$FAILED" -eq 1 ] && [ "$REPORT" -eq 0 ]; then
  die "the public check failed: nothing was written to $OUT"
fi

# ── 5. the standalone check ──────────────────────────────────────────────────
if [ "$STANDALONE" -eq 1 ]; then
  SA_ARGS=()
  [ "$FULL" -eq 0 ] || SA_ARGS+=(--tests full)
  say "standalone check"
  if ! bash "$LISTS/standalone-check.sh" "${SA_ARGS[@]}" "$STAGE"; then
    FAILED=1
    [ "$REPORT" -eq 1 ] || die "the standalone check failed: nothing was written to $OUT"
  fi
else
  say "warning: the standalone check was skipped (--no-standalone)"
fi

if [ "$REPORT" -eq 1 ]; then
  if [ "$FAILED" -eq 1 ]; then die "report: not ready to publish"; fi
  say "report: no hit and no failed step"
  exit 0
fi

# ── 6. write <out-dir> ───────────────────────────────────────────────────────
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
if [ "$OUT_GIT" -eq 1 ]; then
  # Every file but the repository's own .git goes, so the result is the copy
  # and nothing else.
  find "$OUT" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
fi
cp -a "$STAGE/." "$OUT/"

if [ "$OUT_GIT" -eq 1 ]; then
  ogit() { git -C "$OUT" -c core.hooksPath=/dev/null "$@"; }
  ogit add -A
  if ogit diff --cached --quiet; then
    say "$OUT already holds this copy: nothing to commit"
    exit 0
  fi
  ogit commit -q -m "$PLUGIN $VERSION"
  ogit tag "$TAG"
  say "committed $PLUGIN $VERSION in $OUT and tagged it $TAG. Nothing was pushed."
else
  say "wrote $PLUGIN $VERSION to $OUT (not a git repository: no commit, no tag)"
fi
