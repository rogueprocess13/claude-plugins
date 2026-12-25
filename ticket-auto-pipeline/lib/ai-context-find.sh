#!/usr/bin/env bash
# ai-context-find.sh — wiki-maintenance Step 2.5a: list the ai-context.md
# files written in the last N days (skill-deterministic-extraction 6a).
#
# Usage:
#   ai-context-find.sh [--root DIR] [--days N]
#
# Prints one absolute `*/tickets/*/ai-context.md` path per line under DIR
# (default ., the tickets root or its parent), newer than N days (default 90).
# Only when --root is given, and DIR is not a `tickets` folder, is not under
# one and holds none, DIR is taken as a tickets root with another name:
# `DIR/<folder>/ai-context.md` is listed, one level deep. With no --root
# nothing outside a `tickets` folder is listed. The cutoff is an absolute ISO-8601 date,
# never GNU find's relative "90 days ago" form: `find` is `bfs` on some hosts
# and bfs rejects relative timestamps outright, which once made this step
# silently return nothing on every run (2026-09-10 retro).
#
# Exit codes: 0 search ran (an empty list means no recent files), 1 the date
# or find itself failed (stderr says which — never read that as "none"),
# 2 usage.

_root="." _days=90 _root_given=0
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || {
    sed -n '5,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
  }
  case "$1" in
  --root) _root="$2" _root_given=1 ;;
  --days) _days="$2" ;;
  *)
    sed -n '5,6p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2
    ;;
  esac
  shift 2
done
[[ "$_days" =~ ^[0-9]+$ ]] || {
  echo "ai-context-find: --days must be a whole number" >&2
  exit 2
}

_cutoff=$(date -u -d "$_days days ago" +%Y-%m-%d 2>/dev/null || date -u -v-"${_days}"d +%Y-%m-%d 2>/dev/null) || _cutoff=""
if [ -z "$_cutoff" ]; then
  echo "ai-context-find: could not compute the cutoff date" >&2
  exit 1
fi
# Absolute root first (GitHub #864): `find` matches -path against the path it
# prints, so from the tickets root itself (`.`) every path was
# `./<ticket-dir>/ai-context.md`, with no `/tickets/` segment to match.
if ! _abs=$(cd "$_root" 2>/dev/null && pwd); then
  echo "ai-context-find: cannot enter --root $_root" >&2
  exit 1
fi
_root=$_abs
_rc=0
find "$_root" -path "*/tickets/*/ai-context.md" -newermt "$_cutoff" || _rc=$?
# A tickets root with another name has no `tickets` segment to match. It is
# searched only when the caller named it with --root, never by a guess from
# the working directory.
if [ "$_root_given" = 1 ]; then
  case "$_root" in
  */tickets | */tickets/*) ;;
  *)
    [ -d "$_root/tickets" ] ||
      find "$_root" -mindepth 2 -maxdepth 2 -name ai-context.md -newermt "$_cutoff" || _rc=$?
    ;;
  esac
fi
if [ "$_rc" -ne 0 ]; then
  echo "ai-context-find: find failed (rc $_rc) — the list above is not complete" >&2
  exit 1
fi
exit 0
