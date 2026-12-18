#!/usr/bin/env bash
# wiki-check.sh — deterministic freshness + completeness lint for WIKI_ROOT.
#
# Implements the freshness contract from the wiki-cross-repo-knowledge-layer
# change (#335, §5): per-file frontmatter (verified_at, verified_against,
# stale_after, verified), broken `related:` links, backticked
# class names that don't resolve to any known repo (best-effort), and a
# freshness classification (fresh|stale|decayed) derived from commit activity
# since verified_against plus stale_after.
#
# verified_against accepts two shapes (#576), inline or as an indented block:
#   - one repo:  `{repo: x, sha: y}`, or `repo: x` + `sha: y` block lines;
#   - a map, one `<repo>: <sha>` entry per repo, for flows that span repos.
# With several entries, freshness is the worst result across them.
# The explicit `{repo: "", sha: ""}` (the form wiki-bootstrap.sh scaffolds)
# means "no source repo" in any file: it counts as complete, and age against
# stale_after alone decides fresh or decayed (#1025). A missing key is
# incomplete.
#
# stale_after is either a number of days after verified_at, or a date
# (YYYY-MM-DD, quoted or not) after which the file is decayed. Any other value
# is incomplete frontmatter (#1025). Files under decisions/ follow the ADR
# schema that adr-check.sh checks, and a tree or --changed-only scan skips them.
# The optional core/ folder (workspace-claude-md) holds core/workspace.json,
# which is never reported, and core/rules.md, which is checked as a page.
#
# The wiki-side contract this implements was written from the issue's own
# prose spec — the external reference commit
# (credit-network-biz/wiki@38fdc17) was not accessible when this was built.
#
# Zero LLM involvement — pure bash, modeled on prescan-check.sh's freshness
# gate. Fast by design: one `git rev-list --count` per verified_against
# entry (not per line), and the class-name check is capped, short-circuits per identifier,
# skips worktree/scratch/build trees, and runs under a hard wall-clock budget.
#
# Navigation hints (app-knowledge-in-wiki, 4.4): in app/navigation.md every
# `## <Area>` entry outside `## Errata` is a hint, and its `Last verified:
# YYYY-MM-DD` line dates it. A hint older than the hint threshold is reported
# as decayed, a hint with no such date as undated, one
# `WIKI_CHECK_HINT|app/navigation.md|area=<Area>|last_verified=<date|none>|age_days=<n|>|status=decayed|undated`
# line each, after that file's WIKI_CHECK line. The threshold is
# WIKI_CHECK_HINT_STALE_DAYS, else the file's own `stale_after`, else 90: the
# same decayed threshold the file itself has. Either kind counts as an issue
# (exit 1) and in the summary's hints_decayed / hints_undated fields.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# ── Defaults (env-overridable, mirrors prescan-check.sh's convention) ──────────

DECAY_COMMIT_LIMIT="${WIKI_CHECK_DECAY_COMMIT_LIMIT:-10}"
MAX_CLASS_CHECKS="${WIKI_CHECK_MAX_CLASS_CHECKS:-40}"
# Hard wall-clock bound on the best-effort class-name resolution (#416).
# CLASS_BUDGET_SECS is the total budget for the whole run (all files);
# CLASS_GREP_TIMEOUT_SECS caps any single per-name grep. When either is hit
# the remaining names are counted as skipped (never as unknown) and a
# WIKI_CHECK_NOTE line goes to stderr, so stdout's grammar is unchanged.
CLASS_BUDGET_SECS="${WIKI_CHECK_CLASS_BUDGET_SECS:-60}"
CLASS_GREP_TIMEOUT_SECS="${WIKI_CHECK_CLASS_GREP_TIMEOUT_SECS:-10}"

# Directories never walked by the class-name grep. `.ticket-auto/` holds a
# full worktree checkout per in-flight ticket and `.verify-worktrees/` the
# verify phase's copies; walking them multiplies the search by the number of
# active tickets (#416). The rest are VCS metadata, dependency caches, and
# build outputs that never hold the source of truth for a class name.
CLASS_GREP_EXCLUDE_DIRS=(
  .git .ticket-auto .verify-worktrees .claude node_modules target dist build
  out .next .nuxt .gradle .venv venv __pycache__ .pytest_cache .mypy_cache
  .tox coverage .cache vendor bower_components
)

# Resolves a `timeout` binary once (GNU coreutils `timeout`, or Homebrew's
# `gtimeout` on macOS). Empty when neither exists; the per-grep bound then
# degrades to the between-grep deadline check alone.
_TIMEOUT_BIN=""
if command -v timeout >/dev/null 2>&1; then
  _TIMEOUT_BIN="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
  _TIMEOUT_BIN="gtimeout"
fi

# Absolute epoch second after which no further class-name greps start.
# Set once in main() so the budget spans every file in the run.
_CLASS_DEADLINE=""

usage() {
  cat >&2 <<'EOF'
Usage: wiki-check.sh --wiki-root <path> [options]

Lints every markdown file under WIKI_ROOT (excluding index.md and decisions/)
against the
freshness contract: frontmatter completeness, broken `related:` links,
backticked class names unresolved against any repo under --repos-root, and a
fresh|stale|decayed classification.

Options:
  --wiki-root <path>    Path to the wiki root (required)
  --repos-root <path>   REPOS_ROOT, for resolving verified_against.repo and
                         checking backticked class names. Optional — when
                         omitted, freshness falls back to age-only and the
                         class-name check is skipped entirely.
  --file <path>         Check exactly one file instead of scanning the tree
                         (path relative to --wiki-root, or absolute).
  --changed-only        Only check files with uncommitted changes in
                         WIKI_ROOT's own git repo (git status --porcelain).
                         Falls back to a full scan if WIKI_ROOT isn't a git
                         repo.
  --help, -h            Show this message

Output: one `WIKI_CHECK|...` line per file, then one `WIKI_CHECK_SUMMARY|...`
line. app/navigation.md also gets one `WIKI_CHECK_HINT|...` line per hint
whose `Last verified` is past the hint threshold (WIKI_CHECK_HINT_STALE_DAYS,
else the file's stale_after, else 90 days) or missing. See the field list in each line — this is a flat, greppable format, not
JSON, to match this plugin's other lib scripts.

Exit: 0 no issues found, 1 issues found (incomplete frontmatter, broken
related links, or a decayed file), 2 usage/setup error.

The class-name check is best-effort and bounded: it never walks .ticket-auto/,
.verify-worktrees/, .git, dependency caches, or build outputs, and stops after
WIKI_CHECK_CLASS_BUDGET_SECS (default 60) total, with each grep capped at
WIKI_CHECK_CLASS_GREP_TIMEOUT_SECS (default 10). Names left unchecked are not
counted as unknown; a `WIKI_CHECK_NOTE|<file>|class_check=partial|...` line on
stderr says how many were skipped.
EOF
  exit 2
}

# ── Repo resolution (best-effort, mirrors ticket-prescan's slug derivation) ────

_derive_slug() {
  basename "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g'
}

# Resolves a verified_against.repo value to a repo directory under
# --repos-root. Tries an exact directory name match first, then falls back to
# comparing derived slugs against every repo found under --repos-root
# (maxdepth 3, same as ticket-prescan's own enumeration). Emits the resolved
# path on stdout, or nothing if unresolved.
_resolve_repo_path() {
  local repos_root="$1" repo="$2"
  [ -z "$repos_root" ] || [ -z "$repo" ] && return 0
  [ -d "$repos_root/$repo" ] && {
    echo "$repos_root/$repo"
    return 0
  }
  local want
  want=$(_derive_slug "$repo")
  local dir
  while IFS= read -r -d '' dir; do
    if [ "$(_derive_slug "$dir")" = "$want" ]; then
      echo "$dir"
      return 0
    fi
  done < <(find "$repos_root" -maxdepth 3 \( -name .ticket-auto -o -name .verify-worktrees \) -prune \
    -o -name ".git" -printf '%h\0' 2>/dev/null || true)
  return 0
}

# ── Frontmatter extraction ──────────────────────────────────────────────────────
# Frontmatter is expected between the first two `---` lines. Values are
# single-line, except verified_against, which may also be an indented block
# (see _fm_get_block). No YAML parser dependency — this is an internal
# contract, not user-authored YAML.

_extract_frontmatter() {
  local file="$1"
  awk '
    NR==1 && $0 != "---" { exit }
    NR==1 { in_fm=1; next }
    in_fm && $0 == "---" { exit }
    in_fm { print }
  ' "$file"
}

_fm_get() {
  # _fm_get <frontmatter-text> <key>
  # `|| true` on the whole pipe is load-bearing under `set -eo pipefail`: grep
  # exiting 1 on "key not present" (the normal, expected case for an
  # incomplete-frontmatter file — the thing this script exists to detect)
  # would otherwise abort the caller via the pipefail-computed exit status.
  echo "$1" | grep -m1 "^${2}:" | sed "s/^${2}: *//" | sed 's/^"//; s/"$//' || true
}

_fm_get_block() {
  # _fm_get_block <frontmatter-text> <key>
  # Prints the indented lines under `<key>:` when the key has no inline value
  # (a YAML block mapping), leading whitespace stripped, blank and `#` comment
  # lines skipped. Prints nothing when the key is absent or has an inline value.
  # Fed by a here-string, not a pipe: awk exits early, which under pipefail
  # would make a writer process die of SIGPIPE.
  awk -v k="$2" '
    found && /^[ \t]*(#.*)?$/ { next }
    found && /^[ \t]/ { sub(/^[ \t]+/, ""); print; next }
    found { exit }
    index($0, k ":") == 1 {
      rest = substr($0, length(k) + 2)
      sub(/#.*/, "", rest)
      gsub(/[ \t]/, "", rest)
      if (rest == "") found = 1
    }
  ' <<<"$1"
}

# _va_entries <inline-value> <block-lines>
# Prints one `<repo>\t<sha>` line per verified_against entry. An entry whose
# sha is not 7-40 hex digits is printed with an empty sha, so the caller can
# mark the frontmatter incomplete. Prints nothing when there are no entries.
_va_entries() {
  local inline="$1" block="$2" text repo sha
  text="${inline}"$'\n'"${block}"
  # Shape 1: a single repo given as `repo:` + `sha:` keys (inline or block).
  if grep -qE '(^|[{,[:space:]])repo:' <<<"$text" && grep -qE '(^|[{,[:space:]])sha:' <<<"$text"; then
    repo=$(grep -oE '(^|[{,[:space:]])repo: *"?[A-Za-z0-9_.-]+"?' <<<"$text" | head -1 | sed -E 's/^[{,[:space:]]?repo: *"?//; s/"$//' || true)
    sha=$(grep -oE '(^|[{,[:space:]])sha: *"?[0-9a-fA-F]+"?' <<<"$text" | head -1 | sed -E 's/^[{,[:space:]]?sha: *"?//; s/"$//' || true)
    [ -n "$repo" ] && printf '%s\t%s\n' "$repo" "$sha"
    return 0
  fi
  # Shape 2: a map of `<repo>: <sha>` entries — block lines, or an inline
  # flow map `{a: sha1, b: sha2}`.
  local entries line key val
  if [ -n "$inline" ]; then
    entries=$(sed 's/^[[:space:]]*{//; s/}[[:space:]]*$//' <<<"$inline" | tr ',' '\n')
  else
    entries="$block"
  fi
  while IFS= read -r line; do
    line="${line%%#*}"
    case "$line" in *:*) ;; *) continue ;; esac
    key="${line%%:*}"
    val="${line#*:}"
    key=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^"//; s/"$//' <<<"$key")
    val=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^"//; s/"$//' <<<"$val")
    [ -z "$key" ] && continue
    if [[ "$val" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
      printf '%s\t%s\n' "$key" "$val"
    else
      printf '%s\t\n' "$key"
    fi
  done <<<"$entries"
  return 0
}

# ── Class-name resolution (bounded) ──────────────────────────────────────────
# _class_resolves <name> <repos_root>
# Returns 0 if <name> appears as a whole word in any file under <repos_root>
# (outside CLASS_GREP_EXCLUDE_DIRS), 1 if it does not, 3 if the check was
# skipped because the run's time budget ran out or this grep hit its own
# timeout. `grep -q` (not `-l -m1`) is load-bearing: -q exits on the first
# match in the whole tree, where -l -m1 still opens every file.
_class_resolves() {
  local name="$1" root="$2"
  local now remaining t
  now=$(date +%s)
  t="$CLASS_GREP_TIMEOUT_SECS"
  if [ -n "$_CLASS_DEADLINE" ]; then
    remaining=$((_CLASS_DEADLINE - now))
    [ "$remaining" -le 0 ] && return 3
    [ "$remaining" -lt "$t" ] && t="$remaining"
  fi

  local excl=() d
  for d in "${CLASS_GREP_EXCLUDE_DIRS[@]}"; do excl+=("--exclude-dir=$d"); done

  local rc=0
  if [ -n "$_TIMEOUT_BIN" ]; then
    "$_TIMEOUT_BIN" -k 2 "$t" grep -rqwFs "${excl[@]}" -- "$name" "$root" >/dev/null 2>&1 || rc=$?
  else
    grep -rqwFs "${excl[@]}" -- "$name" "$root" >/dev/null 2>&1 || rc=$?
  fi
  case "$rc" in
  0) return 0 ;;
  124 | 137) return 3 ;; # timeout fired (TERM, or KILL after -k)
  *) return 1 ;;
  esac
}

# _date_epoch <YYYY-MM-DD>: epoch seconds at 00:00 UTC, or nothing. GNU and
# BusyBox date both take `-d YYYY-MM-DD`; `-jf` is the BSD form.
_date_epoch() {
  date -u -d "$1" +%s 2>/dev/null || date -u -jf "%Y-%m-%d" "$1" +%s 2>/dev/null || true
}

# _date_real <YYYY-MM-DD>: rc 0 when the date exists. It must read back
# unchanged: BusyBox date rolls 2026-02-30 over to March, GNU refuses it.
_date_real() {
  local back
  back=$(date -u -d "$1" +%Y-%m-%d 2>/dev/null || date -u -jf "%Y-%m-%d" "$1" +%Y-%m-%d 2>/dev/null || true)
  [ "$back" = "$1" ]
}

# ── Navigation hints (app/navigation.md) ─────────────────────────────────────
# _hint_dates <file>: one `<area>\t<date or empty>` line per `## <Area>` entry,
# skipping frontmatter, fenced code and the `## Errata` section.
_hint_dates() {
  awk '
    function flush() { if (area != "") printf "%s\t%s\n", area, date; area = ""; date = "" }
    NR == 1 && $0 == "---" { fm = 1; next }
    fm { if ($0 == "---") fm = 0; next }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^## / {
      flush()
      h = substr($0, 4); sub(/[ \t]+$/, "", h)
      if (h == "Errata") { errata = 1; next }
      errata = 0; area = h; next
    }
    /^# / { flush(); errata = 0; next }
    errata || area == "" { next }
    date == "" && /Last verified/ {
      if (match($0, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/)) date = substr($0, RSTART, RLENGTH)
    }
    END { flush() }
  ' "$1"
}

# _check_hints <file> <rel> <stale_after>: prints WIKI_CHECK_HINT lines;
# returns 1 when any hint is decayed or undated.
_check_hints() {
  local file="$1" rel="$2" limit="${WIKI_CHECK_HINT_STALE_DAYS:-}"
  [[ "$limit" =~ ^[0-9]+$ ]] || limit="$3"
  [[ "$limit" =~ ^[0-9]+$ ]] || limit=90
  local now area d ep age flagged=0
  now=$(date -u +%s)
  while IFS=$'\t' read -r area d; do
    [ -n "$area" ] || continue
    area="${area//|//}"
    if [ -z "$d" ]; then
      echo "WIKI_CHECK_HINT|${rel}|area=${area}|last_verified=none|age_days=|status=undated"
      flagged=1
      continue
    fi
    ep=$(_date_epoch "$d")
    if [ -z "$ep" ]; then
      echo "WIKI_CHECK_HINT|${rel}|area=${area}|last_verified=none|age_days=|status=undated"
      flagged=1
      continue
    fi
    age=$(((now - ep) / 86400))
    if [ "$age" -gt "$limit" ]; then
      echo "WIKI_CHECK_HINT|${rel}|area=${area}|last_verified=${d}|age_days=${age}|status=decayed"
      flagged=1
    fi
  done < <(_hint_dates "$file")
  [ "$flagged" -eq 0 ]
}

# ── Per-file check ───────────────────────────────────────────────────────────

_check_file() {
  local file="$1" wiki_root="$2" repos_root="$3"
  local rel="${file#"$wiki_root"/}"

  local lines
  lines=$(wc -l <"$file" | tr -d ' ')

  local fm
  fm=$(_extract_frontmatter "$file")

  local verified_at verified_against stale_after verified
  verified_at=$(_fm_get "$fm" "verified_at")
  verified_against=$(_fm_get "$fm" "verified_against")
  stale_after=$(_fm_get "$fm" "stale_after")
  verified=$(_fm_get "$fm" "verified")

  # verified_against: zero or more `<repo>\t<sha>` entries (see _va_entries).
  local va_block va_entries va_valid="false"
  va_block=""
  [ -z "$verified_against" ] && va_block=$(_fm_get_block "$fm" "verified_against")
  va_entries=$(_va_entries "$verified_against" "$va_block")
  if [ -n "$va_entries" ] && ! grep -qP '\t$' <<<"$va_entries"; then
    va_valid="true"
  fi
  local no_source="false"
  if [[ "$verified_against" =~ ^\{\ *repo:\ *\"\"\ *,\ *sha:\ *\"\"\ *\}\ *$ ]]; then
    va_valid="true"
    no_source="true"
  fi

  # stale_after: days (stale_days) or a date (stale_date); else invalid.
  local stale_days="" stale_date=""
  if [[ "$stale_after" =~ ^[0-9]+$ ]]; then
    stale_days=$((10#$stale_after))
  elif [[ "$stale_after" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && _date_real "$stale_after"; then
    stale_date="$stale_after"
  fi

  # ── Frontmatter completeness ──
  local missing=()
  if [ -z "$verified_at" ]; then missing+=("verified_at"); fi
  if [ "$va_valid" != "true" ]; then missing+=("verified_against"); fi
  if [ -z "$stale_days" ] && [ -z "$stale_date" ]; then missing+=("stale_after"); fi
  case "$verified" in
  unverified | machine-verified | human-reviewed) ;;
  *) missing+=("verified") ;;
  esac

  local fm_status="complete"
  if [ "${#missing[@]}" -gt 0 ]; then
    fm_status="incomplete:$(
      IFS=,
      echo "${missing[*]}"
    )"
  fi

  # ── related: link check ──
  local related_raw related_broken=() related_count=0
  related_raw=$(_fm_get "$fm" "related")
  if [ -n "$related_raw" ]; then
    while IFS= read -r rel_path; do
      [ -z "$rel_path" ] && continue
      related_count=$((related_count + 1))
      [ -f "$wiki_root/$rel_path" ] || related_broken+=("$rel_path")
    done < <(echo "$related_raw" | grep -oE '"[^"]+"' | sed 's/^"//; s/"$//')
  fi
  local broken_field="0"
  if [ "${#related_broken[@]}" -gt 0 ]; then
    broken_field="${#related_broken[@]}:$(
      IFS=,
      echo "${related_broken[*]}"
    )"
  fi

  # ── Backticked class names unresolved against any repo (best-effort) ──
  # Backtick spans are captured broadly (any non-backtick content) since real
  # wiki content backticks whole expressions — `BomFeignClient.charge(reserve=true, usage)`,
  # not bare class names — and narrowing the capture regex would just make
  # the check silently see nothing on exactly the content it exists to check.
  # Filtering to plausible class-name candidates happens after capture:
  # every dot-separated segment that looks CamelCase is a candidate (covers
  # both `Class.method()` and `pkg.sub.Class` shapes), meaningless args/method
  # names are dropped by the CamelCase test itself.
  local unknown_field="0" unknown_classes=() checked=0 skipped=0
  if [ -n "$repos_root" ] && [ -d "$repos_root" ]; then
    local seen=","
    while IFS= read -r span; do
      [ -z "$span" ] && continue
      span="${span%%(*}" # drop call args
      # read -a, not an unquoted `for in $span`: a `*` segment must stay
      # text, not expand to file names in the current directory (#1025).
      local segment segments=()
      IFS=. read -r -a segments <<<"$span" || true
      for segment in "${segments[@]}"; do
        [ "$checked" -ge "$MAX_CLASS_CHECKS" ] && break 2
        case "$segment" in
        [A-Z][A-Za-z0-9][A-Za-z0-9]*) ;;
        *) continue ;;
        esac
        case "$seen" in
        *",$segment,"*) continue ;;
        esac
        seen="${seen}${segment},"
        checked=$((checked + 1))
        local grc=0
        _class_resolves "$segment" "$repos_root" || grc=$?
        case "$grc" in
        0) ;;
        3) skipped=$((skipped + 1)) ;;
        *) unknown_classes+=("$segment") ;;
        esac
      done
    done < <(grep -oE '`[^`]+`' "$file" 2>/dev/null | sed 's/^`//; s/`$//')
  fi
  if [ "$skipped" -gt 0 ]; then
    echo "WIKI_CHECK_NOTE|${rel}|class_check=partial|skipped=${skipped}|reason=time_budget (WIKI_CHECK_CLASS_BUDGET_SECS=${CLASS_BUDGET_SECS}, WIKI_CHECK_CLASS_GREP_TIMEOUT_SECS=${CLASS_GREP_TIMEOUT_SECS}); skipped names are not counted as unknown" >&2
  fi
  if [ "${#unknown_classes[@]}" -gt 0 ]; then
    unknown_field="${#unknown_classes[@]}:$(
      IFS=,
      echo "${unknown_classes[*]}"
    )"
  fi

  # ── Freshness ──
  # One git call (rev-list --count) per verified_against entry — not one per
  # line/commit. Across entries the worst result wins: any entry at or past
  # the churn limit decays the file; otherwise any unresolvable entry leaves
  # commits_since unknown (stale at best); otherwise the highest count counts.
  local freshness="decayed" commits_since="" age_days=""
  if [ -n "$verified_at" ] && [ "$va_valid" = "true" ] && [ -n "$stale_days$stale_date" ]; then
    local now_epoch va_epoch
    now_epoch=$(date -u +%s)
    va_epoch=$(_date_epoch "$verified_at")
    if [ -n "$va_epoch" ]; then
      age_days=$(((now_epoch - va_epoch) / 86400))
    fi
    local va_repo va_sha repo_path n max_commits=0 unresolved="false"
    while IFS=$'\t' read -r va_repo va_sha; do
      [ "$no_source" = "true" ] && break
      n=""
      repo_path=$(_resolve_repo_path "$repos_root" "$va_repo")
      if [ -n "$repo_path" ] && [ -d "$repo_path/.git" ]; then
        n=$(git -C "$repo_path" rev-list --count "${va_sha}..HEAD" 2>/dev/null || echo "")
      fi
      if [[ "$n" =~ ^[0-9]+$ ]]; then
        [ "$n" -gt "$max_commits" ] && max_commits="$n"
      else
        unresolved="true"
      fi
    done <<<"$va_entries"
    # No source repo and no readable date: nothing to judge by, stays decayed.
    [ "$no_source" = "true" ] && [ -z "$age_days" ] && unresolved="true"
    if [ "$max_commits" -ge "$DECAY_COMMIT_LIMIT" ] || [ "$unresolved" = "false" ]; then
      commits_since="$max_commits"
    fi
    # Hard expiry: past stale_after regardless of how quiet the repo's been.
    # ISO dates compare as strings.
    if { [ -n "$stale_days" ] && [ -n "$age_days" ] && [ "$age_days" -gt "$stale_days" ]; } ||
      { [ -n "$stale_date" ] && [[ "$(date -u +%Y-%m-%d)" > "$stale_date" ]]; }; then
      freshness="decayed"
    # Heavy churn since verification: treat as decayed even inside the age budget.
    elif [ -n "$commits_since" ] && [ "$commits_since" -ge "$DECAY_COMMIT_LIMIT" ] 2>/dev/null; then
      freshness="decayed"
    # Some commits landed since verification, but under the churn threshold —
    # plausibly still accurate, but not confirmed.
    elif [ "$commits_since" = "0" ]; then
      freshness="fresh"
    elif [ -n "$age_days" ]; then
      # commits_since is either >0 (churn, below the decay threshold) or
      # unresolvable (repo not found under --repos-root) — either way, this
      # file's accuracy since verified_at can't be confirmed as unchanged, so
      # it doesn't get to claim "fresh". age_days being known is what makes
      # this branch reachable at all; without it freshness stays "decayed"
      # (the conservative default set above).
      freshness="stale"
    fi
  fi

  echo "WIKI_CHECK|${rel}|lines=${lines}|frontmatter=${fm_status}|broken_related=${broken_field}|unknown_classes=${unknown_field}|freshness=${freshness}"

  local hints_ok=0
  if [ "$rel" = "app/navigation.md" ]; then
    _check_hints "$file" "$rel" "$stale_after" || hints_ok=1
  fi

  # Return non-zero (caller tallies) if anything is flagged.
  if [ "$fm_status" != "complete" ] || [ "$broken_field" != "0" ] || [ "$freshness" = "decayed" ] || [ "$hints_ok" -ne 0 ]; then
    return 1
  fi
  return 0
}

# ── Main ───────────────────────────────────────────────────────────────────────

main() {
  local wiki_root="" repos_root="" single_file="" changed_only="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --wiki-root)
      wiki_root="${2:-}"
      shift 2
      ;;
    --repos-root)
      repos_root="${2:-}"
      shift 2
      ;;
    --file)
      single_file="${2:-}"
      shift 2
      ;;
    --changed-only)
      changed_only="true"
      shift
      ;;
    --help | -h) usage ;;
    *)
      echo "Unknown flag: $1" >&2
      usage
      ;;
    esac
  done

  [ -z "$wiki_root" ] && {
    echo "ERROR: --wiki-root is required" >&2
    usage
  }
  [ -d "$wiki_root" ] || {
    echo "ERROR: --wiki-root not found: $wiki_root" >&2
    exit 2
  }
  wiki_root="$(cd "$wiki_root" && pwd)"

  case "$CLASS_BUDGET_SECS" in '' | *[!0-9]*) CLASS_BUDGET_SECS=60 ;; esac
  case "$CLASS_GREP_TIMEOUT_SECS" in '' | *[!0-9]* | 0) CLASS_GREP_TIMEOUT_SECS=10 ;; esac
  _CLASS_DEADLINE=$(($(date +%s) + CLASS_BUDGET_SECS))

  local files=()

  if [ -n "$single_file" ]; then
    local f="$single_file"
    [ -f "$f" ] || f="$wiki_root/$single_file"
    [ -f "$f" ] || {
      echo "ERROR: file not found: $single_file" >&2
      exit 2
    }
    files=("$f")
  elif [ "$changed_only" = "true" ] && [ -d "$wiki_root/.git" ]; then
    while IFS= read -r f; do
      [ -z "$f" ] && continue
      case "$f" in
      *index.md | decisions/*) continue ;;
      esac
      [ -f "$wiki_root/$f" ] && files+=("$wiki_root/$f")
    done < <(git -C "$wiki_root" status --porcelain 2>/dev/null | awk '{print $NF}' | grep '\.md$' || true)
    # No changes found is not an error — nothing to lint this run.
  else
    while IFS= read -r -d '' f; do
      files+=("$f")
    done < <(find "$wiki_root" -name "*.md" ! -name "index.md" ! -path "$wiki_root/decisions/*" -print0 2>/dev/null | sort -z)
  fi

  local total=0 decayed=0 stale=0 fresh=0 incomplete=0 broken=0 unknown_total=0
  local hints_decayed=0 hints_undated=0 hn
  local any_issue=0

  local _wiki_root_phys
  _wiki_root_phys=$(cd -P "$wiki_root" && pwd -P)
  for f in "${files[@]}"; do
    # core/workspace.json is the workspace settings file a person writes
    # (workspace-claude-md), not a page: never reported, even when named by
    # --file. core/rules.md is checked as a page like any other.
    case "$(cd -P "$(dirname "$f")" 2>/dev/null && pwd -P)/$(basename "$f")" in
    "$_wiki_root_phys/core/workspace.json") continue ;;
    esac
    total=$((total + 1))
    local out rc=0
    out=$(_check_file "$f" "$wiki_root" "$repos_root") || rc=$?
    echo "$out"
    [ "$rc" -ne 0 ] && any_issue=1

    hn=$(grep -c '^WIKI_CHECK_HINT|.*|status=decayed$' <<<"$out" || true)
    hints_decayed=$((hints_decayed + ${hn:-0}))
    hn=$(grep -c '^WIKI_CHECK_HINT|.*|status=undated$' <<<"$out" || true)
    hints_undated=$((hints_undated + ${hn:-0}))

    case "$out" in
    *"freshness=decayed"*) decayed=$((decayed + 1)) ;;
    *"freshness=stale"*) stale=$((stale + 1)) ;;
    *"freshness=fresh"*) fresh=$((fresh + 1)) ;;
    esac
    case "$out" in
    *"frontmatter=incomplete"*) incomplete=$((incomplete + 1)) ;;
    esac
    if [[ "$out" != *"broken_related=0|"* ]]; then
      broken=$((broken + 1))
    fi
    local uc
    uc=$(echo "$out" | grep -oE 'unknown_classes=[0-9]+' | head -1 | cut -d= -f2 || true)
    unknown_total=$((unknown_total + ${uc:-0}))
  done

  echo "WIKI_CHECK_SUMMARY|files=${total}|decayed=${decayed}|stale=${stale}|fresh=${fresh}|incomplete_frontmatter=${incomplete}|broken_links=${broken}|unknown_classes_total=${unknown_total}|hints_decayed=${hints_decayed}|hints_undated=${hints_undated}"

  [ "$any_issue" -eq 0 ]
}

# ── Dispatch ───────────────────────────────────────────────────────────────────

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
