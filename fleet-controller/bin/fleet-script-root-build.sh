#!/usr/bin/env bash
# fleet-script-root-build.sh — build the folder FLEET_SCRIPT_ROOT names.
#
#   fleet-script-root-build.sh [--from <ticket-auto-pipeline folder>] <target>
#
# A person runs it, once per pipeline update. Nothing runs it automatically:
# fleetd never builds or repairs the folder, it only checks it at start.
#
# NOT A PROTECTION. fleetd and its workers are one Linux user, so a worker can
# write the folder this script builds as easily as any other. The folder puts
# the pipeline files control reads in one place, which a later phase can give
# to another owner. Nothing here signs, hashes or pins a file.
#
# What the target holds afterwards (pipeline files only):
#   - the layout the pipeline's own SessionStart hook writes to
#     ~/.claude/skills (lib/, ticket-flow/, ticket-detect-resume/, the
#     operator script folders): the hook itself (hooks/lib-sync.sh) is run
#     with HOME set to a folder inside the target, so there is no second copy
#     list here;
#   - lib/board-drivers/ (the hook does not copy it; the drain and the pusher
#     run the drivers from there);
#   - agents/*.md and mcp/playwright.json (fleetd read them from the installed
#     plugin; with the setting set it reads them from here).
#   - ticket-retro/templates/auto-retro-finding.md (the post-mortem's issue
#     template; the hook does not copy it);
#   - pipeline-version: one line, the version of the source, written last,
#     after the copy was found whole. fleetd refuses a root without it or
#     with a version below the ticket-auto-pipeline line of
#     fleet-controller's requires.tsv, so a build that stopped half way
#     leaves a folder fleetd does not accept.
#
# Source: --from, else the folder lib/plugin-root.sh names for
# ticket-auto-pipeline (a checkout's sibling, else the install record's
# newest entry). Never the home copy. A source whose version is below the
# ticket-auto-pipeline line of fleet-controller's requires.tsv is refused:
# its scripts would be copied whole and still read the home folder. So is a
# version that is not three numbers, and every source when requires.tsv
# names no minimum. Each of these is refused before anything is written.
#
# Rules:
#   - It writes inside <target> and nowhere else.
#   - <target> must be an absolute path whose parent exists; it must not exist
#     yet, or be an empty folder. An existing root is never changed in place
#     (a fleetd that runs on it would read half of each version): build a new
#     folder and point the setting at it, or stop fleetd, remove the old
#     folder and build again.
#   - Refused: a target that is, or is inside, ~/.claude (the synced skills
#     folder and the plugin cache), REPOS_ROOT, FLEET_WORKER_EXCHANGE_DIR,
#     FLEET_PIPELINE_LOG_DIR, the pipeline's scratch folder, the source folder
#     or fleet-controller's own folder (compared by path, so a zone folder
#     that does not exist yet still counts); a target reached through a
#     symbolic link; and a target written with "..", "." or "//" in it. Only
#     the zones this shell's environment names can be told: fleetd prints its
#     own warning at start for the rest (owner, mode, temporary folders).
#   - The sync hook is fail-open (a file it cannot copy is skipped). So after
#     the copy every lib/*.sh and lib/*.md and every skills/ticket-flow/*.sh
#     and *.json of the source must be in the target with the same bytes,
#     and so must each file this script copies itself; one that is not is
#     exit 1 with its name.
#   - Last step: the check fleetd makes at start (fleetd/script_root.py). A
#     file control reads that is missing is exit 1.
#
# Exit 0 built, 1 refused or failed, 2 usage.
set -u

_usage() {
  echo "usage: fleet-script-root-build.sh [--from <ticket-auto-pipeline folder>] <target>" >&2
  exit 2
}

_die() {
  echo "fleet-script-root-build: $*" >&2
  exit 1
}

_from="" _target=""
while [ $# -gt 0 ]; do
  case "$1" in
  --from)
    [ $# -ge 2 ] || _usage
    _from="$2"
    shift 2
    ;;
  -h | --help) _usage ;;
  -*) _usage ;;
  *)
    [ -z "$_target" ] || _usage
    _target="$1"
    shift
    ;;
  esac
done
[ -n "$_target" ] || _usage

_own="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd -P)" || _own=""
if [ -z "$_own" ] || [ ! -f "$_own/fleetd/script_root.py" ]; then
  _die "fleetd/script_root.py not found beside this script"
fi
command -v python3 >/dev/null 2>&1 || _die "python3 not found"

# ── The target ───────────────────────────────────────────────────────────────
case "$_target" in
/*) ;;
*) _die "the target must be an absolute path" ;;
esac
[ "$_target" != "/" ] || _die "the target must not be /"
# One trailing slash is allowed and dropped; any other empty part is not.
_target="${_target%/}"
[ -n "$_target" ] || _die "the target must not be /"
case "$_target/" in
*//* | */./* | */../*)
  _die "the target must be a plain absolute path: no \"..\", no \".\" and no empty part (\"//\"; one trailing \"/\" is allowed)"
  ;;
esac
_parent="$(dirname "$_target")"
[ -d "$_parent" ] || _die "the target's parent folder does not exist"
_phys="$(cd -P -- "$_parent" 2>/dev/null && pwd -P)" || _die "the target's parent folder cannot be entered"
_phys="${_phys%/}/$(basename "$_target")"
if [ -L "$_target" ] || [ "$_phys" != "$_target" ]; then
  _die "the target is reached through a symbolic link (fleetd refuses such a root); name the real path"
fi
if [ -e "$_target" ]; then
  [ -d "$_target" ] || _die "the target exists and is not a folder"
  [ -z "$(ls -A "$_target" 2>/dev/null)" ] || _die "the target exists and is not empty; a root is never changed in place: build a new folder, or stop fleetd and remove the old one first"
fi

# ── The source ───────────────────────────────────────────────────────────────
if [ -z "$_from" ]; then
  [ -f "$_own/lib/plugin-root.sh" ] || _die "lib/plugin-root.sh not found; name the pipeline folder with --from"
  _from="$(bash "$_own/lib/plugin-root.sh" ticket-auto-pipeline 2>/dev/null)" || _from=""
  [ -n "$_from" ] || _die "no ticket-auto-pipeline folder found (no checkout beside this plugin, no install record); name it with --from"
fi
_src="$(cd -P -- "$_from" 2>/dev/null && pwd -P)" || _die "the source folder cannot be entered"
grep -q '"name"[[:space:]]*:[[:space:]]*"ticket-auto-pipeline"' "$_src/.claude-plugin/plugin.json" 2>/dev/null ||
  _die "the source folder is not a ticket-auto-pipeline plugin folder (no .claude-plugin/plugin.json with that name)"
[ -f "$_src/hooks/lib-sync.sh" ] || _die "the source folder has no hooks/lib-sync.sh"
_version="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_src/.claude-plugin/plugin.json" | head -1)"
[ -n "$_version" ] || _die "the source folder's plugin.json names no version"
# The minimum is read in one place: fleetd/script_root.py, from requires.tsv.
# It answers with the reason when the source cannot be used: no minimum can
# be read, the version is not three numbers, or it is below the minimum.
_why="$(python3 -B "$_own/fleetd/script_root.py" source-version "$_version" 2>/dev/null)" ||
  _die "${_why:-the version of the source could not be checked}. Nothing was written"

# ── Places a worker writes, or that must not be built into ───────────────────
# _zone <what> <folder>: refuse a target that is the folder or inside it.
# Compared by path: a zone folder that does not exist yet (a new HOME with no
# .claude) still counts. Its deepest existing parent is made physical and the
# rest is added as written.
_zone() {
  local what="$1" dir="$2" real rest=""
  [ -n "$dir" ] || return 0
  case "$dir" in /*) ;; *) return 0 ;; esac
  while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
  while [ ! -d "$dir" ] && [ "$dir" != "/" ]; do
    rest="/$(basename "$dir")$rest"
    dir="$(dirname "$dir")"
  done
  real="$(cd -P -- "$dir" 2>/dev/null && pwd -P)" || return 0
  real="${real%/}$rest"
  case "$_phys/" in
  "${real%/}"/*) _die "the target is inside $what; build the root in a folder workers do not write" ;;
  esac
  return 0
}
_zone "the home .claude folder (the synced skills folder and the plugin cache)" "${HOME:+$HOME/.claude}"
_zone "REPOS_ROOT" "${REPOS_ROOT:-}"
_zone "the worker exchange directory (FLEET_WORKER_EXCHANGE_DIR)" "${FLEET_WORKER_EXCHANGE_DIR:-}"
_zone "the pipeline log directory (FLEET_PIPELINE_LOG_DIR)" "${FLEET_PIPELINE_LOG_DIR:-}"
_zone "the pipeline's scratch folder" "${TICKET_TMP_DIR:-/tmp/ticket-auto-$(id -u)}"
_zone "the source folder" "$_src"
_zone "fleet-controller's own folder" "$_own"

# ── Build ────────────────────────────────────────────────────────────────────
mkdir -p "$_target" || _die "cannot create the target"
_stage="$_target/.build-home"
mkdir "$_stage" || _die "cannot create a folder inside the target"

# The pipeline's own hook, with HOME inside the target: it writes
# $HOME/.claude/skills and reads nothing else of that HOME (no install record
# is there, so its version guard does not apply).
HOME="$_stage" CLAUDE_PLUGIN_ROOT="$_src" TICKET_LIB_SYNC_FORCE=1 \
  bash "$_src/hooks/lib-sync.sh" >/dev/null 2>&1 </dev/null
[ -d "$_stage/.claude/skills/lib" ] || _die "the pipeline's sync hook copied nothing into the target"
for _entry in "$_stage/.claude/skills"/*; do
  [ -e "$_entry" ] || continue
  mv "$_entry" "$_target/" || _die "cannot move $(basename "$_entry") into place"
done
rm -rf "$_stage"
# The hook's stamp lists every file it meant to copy (each source file that
# exists, copied or not). It is this script's list of what the sync must have
# written; the stamp itself names the home folder's state and is removed.
_stamp="$_target/lib/.sync-ticket-auto-pipeline.json"
[ -f "$_stamp" ] || _die "the pipeline's sync hook wrote no stamp, so the copy cannot be checked"
_synced="$(python3 -B "$_own/fleetd/script_root.py" stamp-files "$_stamp")" || _synced=""
[ -n "$_synced" ] || _die "the pipeline's sync hook wrote a stamp that lists no file, so the copy cannot be checked"
rm -f "$_target/lib/.plugin-root" "$_target"/lib/.sync-*.json

mkdir -p "$_target/lib/board-drivers" "$_target/agents" "$_target/mcp" "$_target/ticket-retro/templates" ||
  _die "cannot create a folder inside the target"
cp -Rp "$_src/lib/board-drivers/." "$_target/lib/board-drivers/" || _die "cannot copy lib/board-drivers"
cp -p "$_src/agents/"*.md "$_target/agents/" || _die "cannot copy agents/*.md"
cp -p "$_src/mcp/playwright.json" "$_target/mcp/" || _die "cannot copy mcp/playwright.json"
cp -p "$_src/skills/ticket-retro/templates/auto-retro-finding.md" "$_target/ticket-retro/templates/" ||
  _die "cannot copy the post-mortem's issue template"
chmod -R go-w "$_target" || _die "cannot remove the group and other write bits"

# ── Every file is there, with the source's bytes ─────────────────────────────
# The hook skips a file it cannot copy and still exits 0. First: every file
# its stamp lists is in the target (the hook's own list, no second one here).
# Then, for the folders whose source place is known here (lib, ticket-flow
# and what this script copied itself), the bytes are the source's.
while IFS= read -r _f; do
  [ -n "$_f" ] || continue
  if [ ! -f "$_target/$_f" ] || [ -L "$_target/$_f" ]; then
    _die "the copy is not whole: the sync hook did not copy $_f (is the source file readable?)"
  fi
done <<<"$_synced"
# _same <source file> <path inside the target>
_same() {
  [ -f "$1" ] || return 0
  if [ ! -f "$_target/$2" ] || [ -L "$_target/$2" ]; then
    _die "the copy is not whole: $2 is in the source and not in the target (is the source file readable?)"
  fi
  cmp -s "$1" "$_target/$2" || _die "the copy is not whole: $2 differs from the source"
}
for _f in "$_src"/lib/*.sh "$_src"/lib/*.md; do
  _same "$_f" "lib/$(basename "$_f")"
done
for _f in "$_src"/skills/ticket-flow/*.sh "$_src"/skills/ticket-flow/*.json; do
  _same "$_f" "ticket-flow/$(basename "$_f")"
done
for _f in "$_src"/lib/board-drivers/*.sh; do
  _same "$_f" "lib/board-drivers/$(basename "$_f")"
done
for _f in "$_src"/agents/*.md; do
  _same "$_f" "agents/$(basename "$_f")"
done
_same "$_src/mcp/playwright.json" "mcp/playwright.json"
_same "$_src/skills/ticket-retro/templates/auto-retro-finding.md" "ticket-retro/templates/auto-retro-finding.md"

# ── The seal ─────────────────────────────────────────────────────────────────
# pipeline-version is written last, after the copy was found whole: fleetd
# refuses a root without it, so a build that stopped above leaves a folder
# fleetd does not accept.
printf '%s\n' "$_version" >"$_target/pipeline-version" || _die "cannot write pipeline-version"
chmod go-w "$_target/pipeline-version" || _die "cannot remove the group and other write bits"

# ── The check fleetd makes at start ──────────────────────────────────────────
_missing="$(python3 -B "$_own/fleetd/script_root.py" check "$_target")"
_rc=$?
if [ "$_rc" -ne 0 ]; then
  echo "fleet-script-root-build: the folder was built from ticket-auto-pipeline ${_version:-?} but lacks files control reads:" >&2
  printf '%s\n' "$_missing" | while IFS= read -r _line; do echo "  $_line" >&2; done
  exit 1
fi

echo "Built a script root from ticket-auto-pipeline ${_version:-?}: $_target"
echo "Set FLEET_SCRIPT_ROOT to that path in fleetd's environment and restart fleetd."
echo "Build it again after each pipeline update: nothing compares it with the installed pipeline."
echo "Not a protection: fleetd and its workers are one Linux user."
exit 0
