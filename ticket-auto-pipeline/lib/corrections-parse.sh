#!/usr/bin/env bash
# corrections-parse.sh — deterministic CORRECTIONS block parser for notes.md.
# Provides atomic append (write) and structured parse (read) for the
# <!-- CORRECTIONS --> … <!-- /CORRECTIONS --> block format.
# -u intentionally omitted: Claude Code shell snapshots inject ZSH_VERSION
# references that trigger false-positive "unbound variable" errors.
set -eo pipefail

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_open() { _WZ_PATH="$2" && _wz_absent "$2" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_close() { _WZ_PATH=""; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# ── append_correction ──────────────────────────────────────────────────────────
# Atomically appends a single CORRECTIONS block to notes.md.
# Usage: append_correction <notes-path> <fact> <source> <corrected>
#
# Exit codes: 0 appended, 1 write/rename failed, 2 invalid args
append_correction() {
  local notes="$1" fact="$2" source="$3" corrected="$4"

  if [ -z "$notes" ] || [ -z "$fact" ] || [ -z "$source" ] || [ -z "$corrected" ]; then
    echo "append_correction: all four arguments required" >&2
    return 2
  fi

  case "$source" in
  appraise | exec | prescan | wiki | inspector | postmortem) ;;
  *)
    echo "append_correction: source must be one of: appraise, exec, prescan, wiki, inspector, postmortem" >&2
    return 2
    ;;
  esac

  local notes_tmp="${notes}.tmp.$$"
  local lockfile="${notes}.lock"

  # Critical section: flock prevents concurrent append_correction calls
  # from reading the same notes.md state and silently overwriting each
  # other's writes. Mirrors flow.sh's existing flock pattern.
  wz_open lock "$lockfile" || true
  exec 9>"$_WZ_PATH"
  wz_close
  flock 9 || {
    echo "append_correction: failed to acquire lock on $notes" >&2
    return 1
  }

  # Control never replaces a worker's notes.md: it adds the block to it.
  if wz_on; then
    wz_append "$notes" "<!-- CORRECTIONS -->
- fact: $fact
- source: $source
- corrected: $corrected
<!-- /CORRECTIONS -->" || {
      echo "append_correction: could not add to $notes" >&2
      return 1
    }
    return 0
  fi

  if [ -f "$notes" ]; then
    wz_view "$notes" || true # one user from here on: the path itself
    cat "$_WZ_PATH" >"$notes_tmp" 2>/dev/null || {
      echo "append_correction: failed to read $notes" >&2
      rm -f "$notes_tmp"
      return 1
    }
  else
    : >"$notes_tmp" 2>/dev/null || {
      echo "append_correction: failed to create temp file" >&2
      return 1
    }
  fi

  cat >>"$notes_tmp" <<EOF
<!-- CORRECTIONS -->
- fact: $fact
- source: $source
- corrected: $corrected
<!-- /CORRECTIONS -->
EOF

  mv "$notes_tmp" "$notes" 2>/dev/null || {
    echo "append_correction: atomic rename failed for $notes" >&2
    rm -f "$notes_tmp"
    return 1
  }

  return 0
}

# ── get_corrections ────────────────────────────────────────────────────────────
# Parses all CORRECTIONS blocks from notes.md and emits numbered shell variables.
# Usage: get_corrections <notes-path>
#
# Emits KEY=value lines suitable for 'eval' or 'source'.
# Values are printf '%q' quoted for shell safety.
#
# Torn-block tolerance: if <!-- CORRECTIONS --> is found but <!-- /CORRECTIONS -->
# is not encountered before EOF, the unclosed block is silently ignored.
#
# Last-match-wins: if two entries share the same fact text (case-sensitive),
# the later one replaces the earlier one.
#
# Exit codes: 0 (may be count 0), 1 = file unreadable, 2 = parse error (degraded)
get_corrections() {
  local notes="$1"

  if [ ! -f "$notes" ]; then
    echo "get_corrections: file not found: $notes" >&2
    printf 'CORRECTION_COUNT=%d\n' 0
    return 1
  fi

  if [ ! -r "$notes" ] || ! wz_view "$notes"; then
    echo "get_corrections: file unreadable: $notes" >&2
    printf 'CORRECTION_COUNT=%d\n' 0
    return 1
  fi

  local -a _CORR_FACT=() _CORR_SOURCE=() _CORR_CORRECTED=()
  _corrections_load "$notes"
  _corrections_print_vars
  return 0
}

# _corrections_load <notes-path> [<source>] — the one parser. Fills the
# caller's arrays _CORR_FACT, _CORR_SOURCE and _CORR_CORRECTED (the caller
# declares them `local -a`), one entry per correction, in file order. With
# <source>, only entries of that source (case-insensitive). A correction is
# data from notes.md: it is kept in arrays and never run as shell text.
_corrections_load() {
  local notes="$1" filter="${2:-}"
  local in_marker=0 block_text="" line fact source corrected i found
  _CORR_FACT=() _CORR_SOURCE=() _CORR_CORRECTED=()
  wz_view "$notes" || return 0 # both callers asked before

  while IFS= read -r line; do
    case "$line" in
    '<!-- CORRECTIONS -->')
      in_marker=1
      block_text=""
      ;;
    '<!-- /CORRECTIONS -->')
      if [ "$in_marker" -eq 1 ] && [ -n "$block_text" ]; then
        fact=""
        source=""
        corrected=""
        fact=$(echo "$block_text" | sed -n 's/^- fact: //p' | head -1)
        source=$(echo "$block_text" | sed -n 's/^- source: //p' | head -1)
        corrected=$(echo "$block_text" | sed -n 's/^- corrected: //p' | head -1)

        if [ -n "$fact" ] && [ -n "$source" ] && [ -n "$corrected" ]; then
          # Last-match-wins: linear scan for duplicate fact
          found=-1
          for ((i = 0; i < ${#_CORR_FACT[@]}; i++)); do
            if [ "${_CORR_FACT[$i]}" = "$fact" ]; then
              found=$i
              break
            fi
          done
          [ "$found" -ge 0 ] || found=${#_CORR_FACT[@]}
          _CORR_FACT[found]="$fact"
          _CORR_SOURCE[found]="$source"
          _CORR_CORRECTED[found]="$corrected"
        fi
      fi
      in_marker=0
      block_text=""
      ;;
    *)
      if [ "$in_marker" -eq 1 ]; then
        block_text="${block_text}${line}
"
      fi
      ;;
    esac
  done <"$_WZ_PATH"

  # Torn block at EOF (in_marker=1, no close): silently ignored

  [ -n "$filter" ] || return 0
  local want
  local -a kf=() ks=() kc=()
  want=$(echo "$filter" | tr '[:upper:]' '[:lower:]')
  for ((i = 0; i < ${#_CORR_FACT[@]}; i++)); do
    if [ "$(echo "${_CORR_SOURCE[$i]}" | tr '[:upper:]' '[:lower:]')" = "$want" ]; then
      kf+=("${_CORR_FACT[$i]}")
      ks+=("${_CORR_SOURCE[$i]}")
      kc+=("${_CORR_CORRECTED[$i]}")
    fi
  done
  _CORR_FACT=("${kf[@]}")
  _CORR_SOURCE=("${ks[@]}")
  _CORR_CORRECTED=("${kc[@]}")
  return 0
}

# _corrections_print_vars — the arrays as the numbered KEY=value lines.
_corrections_print_vars() {
  local j
  printf 'CORRECTION_COUNT=%d\n' "${#_CORR_FACT[@]}"
  for ((j = 0; j < ${#_CORR_FACT[@]}; j++)); do
    printf 'CORRECTION_%d_FACT=%q\n' "$j" "${_CORR_FACT[$j]}"
    printf 'CORRECTION_%d_SOURCE=%q\n' "$j" "${_CORR_SOURCE[$j]}"
    printf 'CORRECTION_%d_CORRECTED=%q\n' "$j" "${_CORR_CORRECTED[$j]}"
  done
}

# ── get_corrections_by_source ─────────────────────────────────────────────────
# Same as get_corrections but filters to a single source (case-insensitive).
# Usage: get_corrections_by_source <notes-path> <source>
# A notes file that cannot be read prints CORRECTION_COUNT=0, as before.
get_corrections_by_source() {
  local notes="$1" filter_source="$2"

  if [ -z "$filter_source" ]; then
    echo "get_corrections_by_source: source filter required" >&2
    printf 'CORRECTION_COUNT=%d\n' 0
    return 2
  fi

  local -a _CORR_FACT=() _CORR_SOURCE=() _CORR_CORRECTED=()
  if [ -f "$notes" ] && [ -r "$notes" ]; then
    _corrections_load "$notes" "$filter_source"
  fi
  _corrections_print_vars
}

# ── get_corrections_records ───────────────────────────────────────────────────
# The same corrections as records, for a caller that reads them as text
# (control-trust-audit). Usage: get_corrections_records <notes-path> [<source>]
# Prints the count on the first line, then three lines per correction: fact,
# source, corrected, each as it is (no quoting). A field is one line of
# notes.md, so it never holds a newline. Read it with `IFS= read -r`.
# Exit codes: 0 (may be count 0), 1 = file not found or unreadable (prints 0).
get_corrections_records() {
  local notes="$1" filter_source="${2:-}" j
  local -a _CORR_FACT=() _CORR_SOURCE=() _CORR_CORRECTED=()
  if [ ! -f "$notes" ] || [ ! -r "$notes" ]; then
    echo 0
    return 1
  fi
  _corrections_load "$notes" "$filter_source"
  printf '%d\n' "${#_CORR_FACT[@]}"
  for ((j = 0; j < ${#_CORR_FACT[@]}; j++)); do
    printf '%s\n%s\n%s\n' "${_CORR_FACT[$j]}" "${_CORR_SOURCE[$j]}" "${_CORR_CORRECTED[$j]}"
  done
  return 0
}

# ── collect_corrections_by_source ─────────────────────────────────────────────
# Collects one source's corrections across ticket workspaces (ticket-prescan
# Step 4.0, skill-deterministic-extraction 6a): every `*--*` directory under
# <root> (depth <= 3, inside a `tickets/` path, first <max> found) whose
# notes.md has entries for <source>. Prints one `  - <fact>: <corrected>`
# line per entry and nothing when there are none. Always returns 0.
# Usage: collect_corrections_by_source <source> [root=.] [max=20]
collect_corrections_by_source() {
  local src="$1" root="${2:-.}" max="${3:-20}" dir out n i f s c
  [ -n "$src" ] || return 0
  while IFS= read -r dir; do
    [ -f "$dir/notes.md" ] || continue
    out=$(
      set +eo pipefail
      get_corrections_records "$dir/notes.md" "$src" 2>/dev/null | {
        IFS= read -r n || n=0
        [[ "$n" =~ ^[0-9]+$ ]] || n=0
        for ((i = 0; i < n; i++)); do
          IFS= read -r f && IFS= read -r s && IFS= read -r c || break
          printf '  - %s: %s\n' "$f" "$c"
        done
      }
    ) || true
    [ -z "$out" ] || printf '%s\n' "$out"
  done < <(find "$root" -maxdepth 3 -type d -name "*--*" -path "*/tickets/*" 2>/dev/null | head -"$max")
  return 0
}

# ── Main dispatch ──────────────────────────────────────────────────────────────

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  CMD="${1:-}"
  shift || true

  case "$CMD" in
  append)
    append_correction "$@"
    ;;
  get)
    get_corrections "$@"
    ;;
  get-by-source)
    get_corrections_by_source "$@"
    ;;
  records)
    get_corrections_records "$@"
    ;;
  collect)
    collect_corrections_by_source "$@"
    ;;
  --help | -h | "")
    cat >&2 <<'EOF'
Usage: corrections-parse.sh <command> [args...]

Commands:
  append <notes-path> <fact> <source> <corrected>
  get <notes-path>
  get-by-source <notes-path> <source>
  records <notes-path> [<source>]
  collect <source> [root] [max]
EOF
    exit 1
    ;;
  *)
    echo "Unknown command: $CMD" >&2
    exit 1
    ;;
  esac
fi
