#!/usr/bin/env bash
# corpus-rehash.sh — recompute the hashes a corpus scrub invalidates
# (seam-bash-derives slice 5). Rewriting a draft body (an initiative id in a
# sibling slug, a tracker id) changes its hash, so every recorded copy of that
# hash is recomputed here with the pipeline's own functions, never patched by
# hand:
#
#   BODY_HASH: lines of *-result*.txt next to a body.md
#       → ticket-auto-pipeline's _dor_body_hash "$(cat body.md)", the value
#         dor_semantic_prompt records for the body the agent read
#   body_hash of *.request.json next to a body.md → the same value
#   blockers[].body_hash of a *.request.json (planner-draft-blocker-context)
#       → _dor_body_hash of that blocker's body. Its `rel` path is relative to
#         the root the request was built with (the draft-readiness root, or an
#         initiative's tickets/ dir), so it is looked up under the nearest
#         ancestor of the request's dir, inside <dir>, that holds it (an
#         absolute `rel` is never followed). `path`
#         (absolute at spawn time) is left as it is. An entry with an empty
#         `rel` or `body_hash` (a missing blocker) is left alone; one whose
#         body is not found keeps its hash and is counted as kept.
#   blockers.sig / semantic-blockers.sig beside a rehashed scan request
#       → rewritten from the request's blockers (sorted `<id>\t<body_hash>`),
#         as the planner writes it; only an existing sig is rewritten.
#   A request with no `blockers` field is handled exactly as before.
#   revise.r<N>.sha next to revise.r<N>.md
#       → sha256sum of the revise file, as planner_draft_revise_finish writes it
#
# A result file with no body.md beside it keeps its hash and is counted as
# "kept" in the summary: there is nothing to recompute it from.
#
# Usage: scripts/corpus-rehash.sh <dir>
# Exit: 0 done; 1 a hash could not be computed or written; 2 usage.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ "$#" -eq 1 ] && [ -d "$1" ] || {
  echo "usage: corpus-rehash.sh <dir>" >&2
  exit 2
}
DIR="$1"

# shellcheck source=/dev/null
source "$ROOT/ticket-auto-pipeline/lib/dor-check.sh" || exit 1
declare -F _dor_body_hash >/dev/null || {
  echo "corpus-rehash: _dor_body_hash not found in dor-check.sh" >&2
  exit 1
}

n_body=0
n_kept=0
n_req=0
n_sha=0
n_blk=0
n_blk_kept=0
n_sig=0

# _blocker_body <request> <rel> — the blocker body file for <rel>: the nearest
# ancestor of the request's dir, up to <dir>, holding <rel>. rc 1 when none,
# and for an absolute <rel>, which would point outside <dir>.
DIR_ABS=$(cd "$DIR" && pwd -P)
_blocker_body() {
  local a rel="$2"
  case "$rel" in /*) return 1 ;; esac
  a=$(cd "$(dirname "$1")" && pwd -P) || return 1
  while :; do
    if [ -f "$a/$rel" ]; then
      printf '%s' "$a/$rel"
      return 0
    fi
    [ "$a" = "$DIR_ABS" ] && return 1
    case "$a" in "$DIR_ABS"/*) ;; *) return 1 ;; esac
    a=$(dirname "$a")
  done
}

# _rehash_blockers <request> — recompute blockers[].body_hash in place.
_rehash_blockers() {
  local f="$1" n i rel old b h hs="[]" changed=0
  n=$(jq '.blockers | length' "$f") || return 1
  for ((i = 0; i < n; i++)); do
    rel=$(jq -r ".blockers[$i].rel // \"\" | tostring" "$f") || return 1
    old=$(jq -r ".blockers[$i].body_hash // \"\" | tostring" "$f") || return 1
    h=""
    if [ -n "$rel" ] && [ -n "$old" ]; then
      if b=$(_blocker_body "$f" "$rel"); then
        h=$(_dor_body_hash "$(cat "$b")")
        [ -n "$h" ] || return 1
        n_blk=$((n_blk + 1))
        changed=1
      else
        n_blk_kept=$((n_blk_kept + 1))
      fi
    fi
    hs=$(jq -c --arg h "$h" '. + [$h]' <<<"$hs") || return 1
  done
  [ "$changed" -eq 1 ] || return 0
  jq --argjson hs "$hs" \
    '.blockers = [.blockers | to_entries[] | .value + (if $hs[.key] != "" then {body_hash: $hs[.key]} else {} end)]' \
    "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}

# _rehash_sig <request> — rewrite the planner's sig sidecar beside a scan
# request from its (rehashed) blockers, when that sidecar exists.
_rehash_sig() {
  local f="$1" d sig name
  d=$(dirname "$f")
  case "$(basename "$f")" in
  scan-result.request.json) name="blockers.sig" ;;
  semantic-scan-result.request.json) name="semantic-blockers.sig" ;;
  *) return 0 ;;
  esac
  [ -f "$d/$name" ] || return 0
  sig=$(jq -r '.blockers[] | "\(.id)\t\(.body_hash // "")"' "$f" | LC_ALL=C sort) || return 1
  printf '%s' "${sig:+${sig}$'\n'}" >"$d/$name.tmp" && mv -f "$d/$name.tmp" "$d/$name" || return 1
  n_sig=$((n_sig + 1))
}

while IFS= read -r -d '' f; do
  d=$(dirname "$f")
  if [ ! -f "$d/body.md" ]; then
    grep -q '^[[:space:]]*BODY_HASH[[:space:]]*:' "$f" && n_kept=$((n_kept + 1))
    continue
  fi
  grep -q '^[[:space:]]*BODY_HASH[[:space:]]*:' "$f" || continue
  h=$(_dor_body_hash "$(cat "$d/body.md")")
  [ -n "$h" ] || exit 1
  sed -E -i "s/^([[:space:]]*BODY_HASH[[:space:]]*:[[:space:]]*)sha256:[0-9a-fA-F]*/\1${h}/" "$f" || exit 1
  n_body=$((n_body + 1))
done < <(find "$DIR" -type f -name '*-result*.txt' -print0 | sort -z)

while IFS= read -r -d '' f; do
  d=$(dirname "$f")
  if [ -f "$d/body.md" ]; then
    h=$(_dor_body_hash "$(cat "$d/body.md")")
    [ -n "$h" ] || exit 1
    if jq -es '.[] | type == "object" and has("body_hash")' "$f" >/dev/null 2>&1; then
      jq --arg h "$h" '.body_hash = $h' "$f" >"$f.tmp" && mv "$f.tmp" "$f" || exit 1
      n_req=$((n_req + 1))
    fi
  fi
  if jq -es '.[] | type == "object" and (.blockers | type) == "array"' "$f" >/dev/null 2>&1; then
    _rehash_blockers "$f" || exit 1
    _rehash_sig "$f" || exit 1
  fi
done < <(find "$DIR" -type f -name '*.request.json' -print0 | sort -z)

while IFS= read -r -d '' f; do
  md="${f%.sha}.md"
  [ -f "$md" ] || continue
  sha256sum <"$md" | cut -d' ' -f1 >"$f" || exit 1
  n_sha=$((n_sha + 1))
done < <(find "$DIR" -type f -name 'revise.r*.sha' -print0 | sort -z)

echo "corpus-rehash: BODY_HASH ${n_body} recomputed, ${n_kept} kept (no body.md); request ${n_req}; blocker ${n_blk} recomputed, ${n_blk_kept} kept (body not found); sig ${n_sig}; revise sha ${n_sha}"
