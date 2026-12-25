#!/usr/bin/env bash
# assumed-question.sh — the bash check of every `[agent-assumed]` Open
# Questions item (agent-assumed-questions, design D2).
#
# The appraisal agent may tag a judgment call `[agent-assumed]` when its own
# decision keeps the ticket inside its Scope and quotes ticket text that
# supports it. One item, one decision:
#
#   - [agent-assumed] {question} **Decision:** {what the plan does}. **Basis:** "{quote}" ({source}). **AC change:** none
#   - [agent-assumed] {question} **Decision:** {…}. **Basis:** "{quote}" ({source}). **AC change:** AC {n} reads: "{new text}"
#
# The agent never judges its own item: this script does, and an item it
# cannot pass is `demoted`, which counts as an open question.
#
# get_open_needs_human_count (notes-parse.sh) and fleetd's facts.py count
# every `[agent-assumed]` item as open in every mode. Since 0.227.0 (slice
# B) one counter, get_open_question_count <td> <mode>, leaves out the items
# this check finds valid, and only in effective mode `auto` with this
# script exiting 0. The entry gate records each valid item it lets through
# (`list --valid`; META|assumption|info and the `assumption-recorded`
# event), and the merge rule asks `merge-check`.
#
# CLI:
#   assumed-question.sh check <ticket-dir> [--log-file F] [--log-demoted]
#     One line per item, in file order, then three counts:
#       ASSUMED|<key>|valid|<ac n or ->
#       ASSUMED|<key>|demoted|<reason>
#       ASSUMED_TAGGED=<n>  ASSUMED_VALID=<n>  ASSUMED_DEMOTED=<n>
#     TAGGED counts the open items the question counter's own regex tags
#     `[agent-assumed]` (a struck or ticked item is answered and not seen);
#     DEMOTED is always TAGGED - VALID, so an item the parser cannot read is
#     demoted. --log-demoted appends `META|assumption|warn|demoted <key>:
#     <reason>` to F through plog.sh, once per key and reason.
#   assumed-question.sh list --markdown <ticket-dir> [--log-file F] [--pending]
#     The valid assumptions as markdown bullets, for the pull request body.
#     Only keys the outbox records (an `assumption-recorded` event); with
#     --pending also the valid ones not recorded yet (the appraisal comment
#     is posted before the entry gate records anything).
#   assumed-question.sh list --ac <ticket-dir> [--log-file F]
#     `n<TAB>new text<TAB>original text<TAB>key` for each recorded valid
#     item that changes acceptance criterion n (verify and PR review mark
#     the criterion `(changed by assumption <key>; original: "…")`).
#   assumed-question.sh list --valid <ticket-dir> [--log-file F]
#     `key<TAB>ac n or -<TAB>source` for each valid item, recorded or not:
#     what the entry gate records when it lets the ticket through.
#   assumed-question.sh merge-check [--log-file F] [--ticket-dir D] <TID>
#     ASSUMED_AC_CHANGED=<n,…> for the merge rule (see _aq_merge_check);
#     exit 2 when the outbox or notes.md cannot be read.
#
# <key>: the first 12 hex of the sha256 of the item's line, without its line
# end (the line as `question-v1` hashes it, so any edit is a new key).
#
# Demote reasons (the first that applies):
#   shape            a field is missing or malformed, or the item also
#                    carries `[needs-human]`
#   unreadable       the ticket text, the log or the outbox cannot be read
#                    (two-user deployment: wz_view refused), no context.md,
#                    or no log dir (no --log-file and none resolves)
#   source           {source} is not Technical Context, Scope, Acceptance
#                    Criteria, Description or Planner Context, or the quote is
#                    not in a section of that name
#   quote-short      the quote has fewer than 5 words, or is a heading line
#   denied-topic     the Decision or AC-change field names a denied topic
#                    (password, secret, credential, permission, authorise /
#                    authorize and authenticate in any form, migration, drop
#                    table, delete data; whole words, any case). The fields are
#                    read twice: in the quote form and with camelCase split
#                    and every `_`, `-`, `*`, backtick and other punctuation
#                    as a space; a hit in either demotes, so
#                    `user_permissions`, `resetPassword` and `pass**word**`
#                    are all hits. The
#                    question and the quote are the ticket's own words: not
#                    scanned
#   ac-unknown       AC {n} is not a criterion number the ticket has
#   quote-not-found  the quote is nowhere in the ticket text
#   late             the key has no `assumption-recorded` event and the log
#                    already has an IMPLEMENT line (D6: an assumption is made
#                    before the code exists)
#   ac-twice         two or more items that pass every check above change
#                    the same acceptance criterion: no rule says which
#                    wording wins, so each of them is demoted
#   over-cap         after the first ASSUMED_QUESTIONS_MAX valid items
#
# The ticket text: the description part of context.md (from its
# `## Description` line to the next heading setup.sh writes, `## Links &
# Attachments` or `## Comments`; the title, labels and comments are left
# out) and, for a planned ticket, the planner's body.md. A section is the
# text between a heading of that name and the next heading of the same or a
# higher level; a lower heading inside it is a break a quote cannot span.
# Both sides are compared case folded, with white space collapsed, backticks
# and `*`/`_` marks removed and curly quotes made straight.
#
# ASSUMED_QUESTIONS_MAX: the tickets root CLAUDE.md ($REPOS_ROOT/CLAUDE.md,
# else the CLAUDE.md beside the ticket dir), read with claude_md_field only,
# never from the environment. Default 3, whole numbers 0 to 5; any other
# value counts as 3, with one warning. 0 turns the feature off (every item
# is over-cap).
#
# Never edits notes.md. Exit: 0 evaluated, 1 usage, 2 notes.md cannot be
# read (missing, refused, or the reader failed) or python3 is missing.
# A caller treats every non-zero exit as "every item is open".

# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -o pipefail

_AQ_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# shellcheck source=claude-md-field.sh
source "$_AQ_DIR/claude-md-field.sh" 2>/dev/null || true
# shellcheck source=log-dir.sh
source "$_AQ_DIR/log-dir.sh" 2>/dev/null || true

_aq_usage() {
  echo "usage: assumed-question.sh check <ticket-dir> [--log-file F] [--log-demoted]" >&2
  echo "       assumed-question.sh list --markdown|--ac|--valid <ticket-dir> [--log-file F] [--pending]" >&2
  echo "       assumed-question.sh merge-check [--log-file F] [--ticket-dir D] <TID>" >&2
  exit 1
}

# _aq_cap — prints ASSUMED_QUESTIONS_MAX from the tickets root CLAUDE.md.
_aq_cap() {
  local md val=""
  if [ -n "${REPOS_ROOT:-}" ]; then
    md="$REPOS_ROOT/CLAUDE.md"
  else
    md="$(dirname "$AQ_TD")/CLAUDE.md"
  fi
  if declare -f claude_md_field >/dev/null 2>&1; then
    val=$(claude_md_field "$md" ASSUMED_QUESTIONS_MAX 2>/dev/null) || val=""
  fi
  case "$val" in
  '') echo 3 ;;
  [0-5]) echo "$val" ;;
  *)
    echo "assumed-question: ASSUMED_QUESTIONS_MAX='$val' in $md is not a whole number from 0 to 5; using 3" >&2
    echo 3
    ;;
  esac
}

# _aq_tagged NOTES-NAME — the open items the counter's regex tags
# `[agent-assumed]`: get_open_needs_human_count's section, fence and bullet
# rules (notes-parse.sh), with the one tag. Prints the lines, CR dropped.
_aq_tagged() {
  local notes_view="$1"
  awk '
    { sub(/\r$/, "") }
    /^[ ]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^##[ \t]/ && !/^###/ {
      h = tolower($0); sub(/^##[ \t]+/, "", h); sub(/[ \t:]+$/, "", h)
      f = (h ~ /^open questions([^a-z].*)?$/); next
    }
    f && tolower($0) ~ /^[ \t]*([-*+]|[0-9]+[.)])[ \t]+(\[[ \t]\][ \t]+)?(\*\*[^*]*\*\*[ \t]*)?(\*\*)?\[agent-assumed\]/ { print }
  ' "$notes_view"
}

# The item check itself. stdin: the tagged lines. argv: mode, context.md
# name, body.md name (or ""), cap, recorded keys (comma list), implemented
# (0/1), unreadable (0/1), pending (0/1).
# shellcheck disable=SC2016
_AQ_PY='
import hashlib, re, sys

mode, ctx_path, body_path, cap, recorded, implemented, unreadable, pending = sys.argv[1:9]
cap = int(cap)
recorded = {k for k in recorded.split(",") if re.fullmatch(r"[0-9a-f]{12}", k)}
implemented = implemented == "1"
unreadable = unreadable == "1"
pending = pending == "1"

SOURCES = {s.lower(): s for s in (
    "Technical Context", "Scope", "Acceptance Criteria", "Description",
    "Planner Context")}
DENY = re.compile(
    r"\b(passwords?|secrets?|credentials?|permissions?|authori[sz]\w*"
    r"|authenticat\w*|migrations?|drop\s+tables?|delete\s+data)\b")
QUOTES = str.maketrans({"\u2018": "\x27", "\u2019": "\x27", "\u201a": "\x27",
                        "\u201b": "\x27", "\u201c": "\"", "\u201d": "\"",
                        "\u201e": "\"", "\u201f": "\""})
HEAD = re.compile(r" {0,3}(#{1,6})[ \t]+(.*?)[ \t#]*$")
FENCE = re.compile(r" {0,3}(```|~~~)")
PREFIX = re.compile(
    r"[ \t]*(?:[-*+]|[0-9]+[.)])[ \t]+(?:\[[ \t]\][ \t]+)?"
    r"(?:\*\*[^*]*\*\*[ \t]*)?(?:\*\*)?\[agent-assumed\](?:\*\*)?", re.I)
ITEM = re.compile(
    r"(?P<q>.*?)\*\*Decision:\*\*[ \t]*(?P<d>.+?)[ \t]*\*\*Basis:\*\*[ \t]*"
    r"\"(?P<quote>.+)\"[ \t]*\((?P<src>[^()]*)\)[ \t]*\.?[ \t]*"
    r"\*\*AC change:\*\*[ \t]*(?P<ac>.+?)[ \t]*\Z", re.S)
# ASCII digits only; the number is kept as str(int(...)), so `01` and `1`
# are one criterion (ac-twice, the record, merge-check and list agree).
AC_NEW = re.compile(r"AC[ \t]*([0-9]+)[ \t]+reads:[ \t]*\"(.+)\"[ \t]*\.?\Z", re.S)
AC_LINE = re.compile(r"\s*([0-9]+\.\s|- \[[ xX]\]\s)")


def norm(text):
    text = text.translate(QUOTES).replace("`", "")
    text = text.replace("*", "").replace("_", "")
    return " ".join(text.casefold().split())


def deny_form(text):
    """A second form the deny list reads, next to the quote form `norm`:
    camelCase split, then every run of punctuation, `_`, `-`, `*` and
    backticks a space, case folded. A hit in either form demotes, so
    `user_permissions` (this form) and `pass**word**` (`norm`) both count."""
    text = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", " ", text.translate(QUOTES))
    return " ".join(re.sub(r"[\W_]+", " ", text).casefold().split())


def read(path):
    with open(path, "rb") as handle:
        return handle.read().decode("utf-8", "replace")


def description_part(text):
    lines, out, on = text.split("\n"), [], False
    for line in lines:
        bare = line.rstrip("\r")
        if not on:
            on = bare.rstrip() == "## Description"
            if on:
                out.append(bare)
            continue
        if bare.rstrip() in ("## Links & Attachments", "## Comments"):
            break
        out.append(bare)
    return out


def headings_and_sections(lines):
    """[(level, name, [body lines])] plus every heading text."""
    marks, fence = [], False
    for i, line in enumerate(lines):
        if FENCE.match(line):
            fence = not fence
            continue
        if fence:
            continue
        m = HEAD.match(line)
        if m:
            marks.append((i, len(m.group(1)), m.group(2)))
    sections = []
    for n, (i, level, name) in enumerate(marks):
        body = []
        later = [(k, lv) for k, lv, _ in marks[n + 1:]]
        end = next((k for k, lv in later if lv <= level), len(lines))
        inner = {k for k, lv in later if k < end}
        for k in range(i + 1, end):
            body.append("\x00" if k in inner else lines[k])
        sections.append((level, name, body))
    return sections, [name for _, _, name in marks]


texts = []
if not unreadable and ctx_path:
    try:
        texts.append(description_part(read(ctx_path)))
        if body_path:
            texts.append([l.rstrip("\r") for l in read(body_path).split("\n")])
    except OSError:
        unreadable = True

whole, named, heads, criteria = [], {}, set(), None
for lines in texts:
    whole.append(norm("\n".join(lines)))
    sections, names = headings_and_sections(lines)
    heads.update(norm(n).rstrip(":") for n in names)
    for level, name, body in sections:
        key = norm(name).rstrip(": ").strip()
        named.setdefault(key, []).append(norm("\n".join(body)))
        if key == "acceptance criteria" and criteria is None:
            # The rule of get_ac_count: to the next heading of any level.
            found = []
            for line in body:
                if line == "\x00":
                    break
                if AC_LINE.match(line):
                    found.append(AC_LINE.sub("", line, count=1).strip())
            criteria = found
criteria = criteria or []


def judge(line):
    key = hashlib.sha256(line.encode("utf-8", "replace")).hexdigest()[:12]
    m = PREFIX.match(line)
    rest = line[m.end():] if m else ""
    item = ITEM.fullmatch(rest.translate(QUOTES).strip())
    fields = None
    if m and "[needs-human]" not in rest.lower() and item and all(
            rest.count(label) == 1 for label in
            ("**Decision:**", "**Basis:**", "**AC change:**")):
        question = item.group("q").strip()
        decision = item.group("d").strip().rstrip(".").strip()
        ac_text = item.group("ac").strip()
        if ac_text.rstrip(".").strip().lower() == "none":
            ac, new = "-", ""
        else:
            acm = AC_NEW.fullmatch(ac_text)
            ac, new = ((str(int(acm.group(1))), acm.group(2).strip())
                       if acm else (None, ""))
        if question and decision and ac is not None and (ac == "-" or new):
            fields = (question, decision, item.group("quote").strip(),
                      item.group("src").strip(), ac, new)
    if fields is None:
        return key, "shape", None
    if unreadable:
        return key, "unreadable", fields
    question, decision, quote, src, ac, new = fields
    source = SOURCES.get(" ".join(src.casefold().split()))
    if source is None:
        return key, "source", fields
    q = norm(quote)
    if len(q.split()) < 5 or quote.lstrip().startswith("#") or q in heads:
        return key, "quote-short", fields
    if any(DENY.search(form(text)) for text in (decision, new)
           for form in (norm, deny_form)):
        return key, "denied-topic", fields
    if ac != "-" and not 1 <= int(ac) <= len(criteria):
        return key, "ac-unknown", fields
    if not any(q in text for text in whole):
        return key, "quote-not-found", fields
    if not any(q in body for body in named.get(source.lower(), [])):
        return key, "source", fields
    if key not in recorded and implemented:
        return key, "late", fields
    return key, "", fields


judged = []
for raw in sys.stdin.read().split("\n"):
    if raw == "":
        continue
    judged.append(judge(raw))

if mode == "merge":
    # The merge rule (D7 option A): every acceptance criterion an open item
    # changes, valid or not; an item whose fields cannot be read is `?`.
    for key, reason, fields in judged:
        if fields is None:
            print("?")
        elif fields[4] != "-":
            print(fields[4])
    sys.exit(0)

# Two items that would both be valid and change the same criterion: no
# reading says which wording wins, so every one of them is demoted.
seen = {}
for key, reason, fields in judged:
    if not reason and fields[4] != "-":
        seen[fields[4]] = seen.get(fields[4], 0) + 1
items, valid = [], 0
for key, reason, fields in judged:
    if not reason and fields[4] != "-" and seen[fields[4]] > 1:
        reason = "ac-twice"
    if not reason:
        if valid >= cap:
            reason = "over-cap"
        else:
            valid += 1
    items.append((key, reason, fields))

if mode == "check":
    for key, reason, fields in items:
        if reason:
            print("ASSUMED|%s|demoted|%s" % (key, reason))
        else:
            print("ASSUMED|%s|valid|%s" % (key, fields[4]))
    print("ASSUMED_TAGGED=%d" % len(items))
    print("ASSUMED_VALID=%d" % valid)
    print("ASSUMED_DEMOTED=%d" % (len(items) - valid))
    sys.exit(0)

for key, reason, fields in items:
    if mode == "valid":
        if not reason:
            print("%s\t%s\t%s" % (key, fields[4], SOURCES[" ".join(
                fields[3].casefold().split())]))
        continue
    if reason or not (key in recorded or pending):
        continue
    question, decision, quote, source, ac, new = fields
    original = criteria[int(ac) - 1] if ac != "-" else ""
    if mode == "ac":
        if ac != "-":
            print("%s\t%s\t%s\t%s" % (ac, new.replace("\t", " "),
                                      original.replace("\t", " "), key))
        continue
    print("- %s **Decision:** %s. Basis: \"%s\" (%s). (assumption `%s`)"
          % (question, decision, quote, source, key))
    if ac != "-":
        print("  - AC %s changed by assumption `%s`. Original: \"%s\" Now: \"%s\""
              % (ac, key, original, new))
'

# _aq_merge_ticket_dir — the ticket's folder for merge-check. Every name
# `<TID>--*` (any case) that is a folder or a link, one or two levels under
# the current folder and REPOS_ROOT (one list; the same path found from both
# roots counts once; links are never entered; a configured root that is
# missing, not a folder or not searchable is refused). None: prints
# nothing, rc 0.
# Exactly one real folder named `<TID>--[a-z0-9-]+`: prints it, rc 0.
# Anything else (more than one name, a link, another slug, a root find
# cannot read): rc 1, and the merge rule blocks (never "no folder").
_aq_merge_ticket_dir() {
  local root croot entry found=() seen=$'\n' tid_lc base_lc
  for root in . "${REPOS_ROOT:-}"; do
    # Only an empty (unconfigured) root is skipped; a configured one that
    # is missing, not a folder or not searchable is refused, never "none".
    [ -n "$root" ] || continue
    [ -d "$root" ] && [ -x "$root" ] || return 1
    croot=$(cd "$root" 2>/dev/null && pwd -P) || return 1
    while IFS= read -r -d '' entry; do
      # A find that failed (a folder it cannot read): refused.
      [ "$entry" != FIND_FAILED ] || return 1
      case "$seen" in *$'\n'"$entry"$'\n'*) continue ;; esac
      seen+="$entry"$'\n'
      found+=("$entry")
    done < <(find "$croot" -mindepth 1 -maxdepth 2 \( -type d -o -type l \) \
      -iname "${AQ_MTID}--*" -print0 2>/dev/null || printf 'FIND_FAILED\0')
  done
  [ "${#found[@]}" -gt 0 ] || return 0
  [ "${#found[@]}" -eq 1 ] || return 1
  entry="${found[0]}"
  [ ! -L "$entry" ] && [ -d "$entry" ] || return 1
  base_lc="${entry##*/}"
  # ASCII letters, digits, `-` and `_` only, before any case folding.
  [[ "$base_lc" =~ ^[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-]+$ ]] || return 1
  tid_lc="${AQ_MTID,,}" base_lc="${base_lc,,}"
  [[ "$base_lc" == "$tid_lc"--* ]] || return 1
  [[ "${base_lc#"$tid_lc"--}" =~ ^[abcdefghijklmnopqrstuvwxyz0123456789-]+$ ]] || return 1
  printf '%s\n' "$entry"
}

# _aq_merge_check — `merge-check`: every acceptance criterion an assumption
# changed, for the merge rule (D7 option A). Prints one line,
# ASSUMED_AC_CHANGED=<criterion numbers, comma separated; `?` for one that
# cannot be read>, empty when none. Two sources, both read:
#   - the ticket's outbox: the `ac` of every `assumption-recorded` event
#     (an item edited after it was recorded still counts);
#   - notes.md: every open `[agent-assumed]` item that changes a criterion,
#     valid or not, recorded or not; an item whose fields cannot be read is
#     `?`.
# Exit 2 when either cannot be read: an outbox that exists and is refused
# or is no file jq reads, a notes.md that is there and cannot be read (a
# ticket folder with no notes.md at all holds no item, unless the log has
# an APPRAISE done line or the outbox a record), a ticket folder that is
# ambiguous, refused or cannot be listed and entered, or python3 missing. No outbox (no log dir either) and no ticket folder:
# nothing to read, nothing changed.
_aq_merge_check() {
  local outbox="" acs="" line td="" tagged="" out ld outbox_view notes_view log_view
  local recorded=0 mlog=""
  [[ "$AQ_MTID" =~ ^[A-Za-z0-9][-A-Za-z0-9_]*$ ]] || _aq_usage
  if [ -n "$AQ_LOG" ]; then
    outbox="$(dirname "$AQ_LOG")/${AQ_MTID}-outbox.jsonl"
  elif declare -f ticket_log_dir >/dev/null 2>&1 && ld=$(ticket_log_dir 2>/dev/null) && [ -n "$ld" ]; then
    outbox="$ld/${AQ_MTID}-outbox.jsonl"
  fi
  if [ -n "$outbox" ] && { [ -e "$outbox" ] || [ -L "$outbox" ]; }; then
    if ! wz_view "$outbox" || ! outbox_view="$_WZ_PATH" || [ ! -f "$outbox_view" ] ||
      ! out=$(jq -rR 'fromjson? | select(type == "object" and .event == "assumption-recorded")
          | (.data.ac // null) | if type == "string" or type == "number" then tostring else "?" end' "$outbox_view" 2>/dev/null); then
      echo "assumed-question: cannot read $outbox" >&2
      return 2
    fi
    [ -z "$out" ] || recorded=1
    while IFS= read -r line; do
      [ -n "$line" ] && [ "$line" != "-" ] || continue
      # ASCII digits only, without leading zeros (the check's own form).
      if [[ "$line" =~ ^[0123456789]+$ ]]; then
        line="${line#"${line%%[!0]*}"}"
        line="${line:-0}"
      else
        line="?"
      fi
      acs="${acs:+$acs,}$line"
    done <<<"$out"
  fi
  td="$AQ_MTD"
  if [ -z "$td" ] && ! td=$(_aq_merge_ticket_dir); then
    echo "assumed-question: the ticket folder of $AQ_MTID is ambiguous or refused" >&2
    return 2
  fi
  # The folder must be one this process can list and enter, so that a
  # missing notes.md is proven missing.
  if [ -n "$td" ] && ! { [ -d "$td" ] && [ -r "$td" ] && [ -x "$td" ]; }; then
    echo "assumed-question: cannot search the ticket folder $td" >&2
    return 2
  fi
  # No ticket folder, or no notes.md at all (not even a link of that name),
  # holds no item, unless the ticket was appraised (an APPRAISE done line in
  # the log, or an assumption-recorded event): then notes.md should be
  # there, and its absence is not proof of no item.
  if [ -z "$td" ] || { [ ! -e "$td/notes.md" ] && [ ! -L "$td/notes.md" ]; }; then
    if [ "$recorded" = 1 ]; then
      echo "assumed-question: the notes of $AQ_MTID are missing after assumptions were recorded" >&2
      return 2
    fi
    mlog="$AQ_LOG"
    [ -n "$mlog" ] || { [ -z "$ld" ] || mlog="$ld/${AQ_MTID}-pipeline.log"; }
    if [ -n "$mlog" ] && { [ -e "$mlog" ] || [ -L "$mlog" ]; }; then
      if ! wz_view "$mlog" || ! log_view="$_WZ_PATH" || [ ! -r "$log_view" ]; then
        echo "assumed-question: cannot read $mlog" >&2
        return 2
      fi
      if grep -qE '^[^|]*\|APPRAISE\|[^|]*\|done\|' "$log_view" 2>/dev/null; then
        echo "assumed-question: the notes of $AQ_MTID are missing after the ticket was appraised" >&2
        return 2
      fi
    fi
  fi
  if [ -n "$td" ] && { [ -e "$td/notes.md" ] || [ -L "$td/notes.md" ]; }; then
    if [ ! -f "$td/notes.md" ] || ! wz_view "$td/notes.md" || ! notes_view="$_WZ_PATH" ||
      ! tagged=$(_aq_tagged "$notes_view"); then
      echo "assumed-question: cannot read $td/notes.md" >&2
      return 2
    fi
    if [ -n "$tagged" ]; then
      command -v python3 >/dev/null 2>&1 || {
        echo "assumed-question: python3 is missing" >&2
        return 2
      }
      out=$(printf '%s\n' "$tagged" | python3 -I -c "$_AQ_PY" merge "" "" 0 "" 0 1 0) || {
        echo "assumed-question: the check failed" >&2
        return 2
      }
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        acs="${acs:+$acs,}$line"
      done <<<"$out"
    fi
  fi
  # A fixed order whatever the locale: numbers ascending, then `?`.
  local nums="" unknown=""
  while IFS= read -r line; do
    if [ "$line" = "?" ]; then
      unknown="?"
    elif [ -n "$line" ]; then
      nums="${nums}${line}"$'\n'
    fi
  done <<<"${acs//,/$'\n'}"
  acs=$(printf '%s' "$nums" | LC_ALL=C sort -n -u | paste -sd, -) || acs=""
  [ -z "$unknown" ] || acs="${acs:+$acs,}?"
  echo "ASSUMED_AC_CHANGED=$acs"
  return 0
}

[ "$#" -ge 1 ] || _aq_usage
AQ_CMD="$1"
shift
AQ_MODE=check
case "$AQ_CMD" in
check) ;;
list)
  case "${1:-}" in
  --markdown) AQ_MODE=markdown ;;
  --ac) AQ_MODE=ac ;;
  --valid) AQ_MODE=valid ;;
  *) _aq_usage ;;
  esac
  shift
  ;;
merge-check) AQ_MODE=merge ;;
*) _aq_usage ;;
esac

AQ_TD="" AQ_LOG="" AQ_LOG_SET=0 AQ_LOG_DEMOTED=0 AQ_PENDING=0 AQ_MTID="" AQ_MTD=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --ticket-dir)
    [ "$AQ_MODE" = merge ] && [ "$#" -ge 2 ] || _aq_usage
    AQ_MTD="${2%/}"
    shift 2
    ;;
  --log-file)
    [ "$#" -ge 2 ] || _aq_usage
    AQ_LOG="$2" AQ_LOG_SET=1
    shift 2
    ;;
  --log-demoted)
    [ "$AQ_MODE" = check ] || _aq_usage
    AQ_LOG_DEMOTED=1
    shift
    ;;
  --pending)
    [ "$AQ_MODE" = markdown ] || _aq_usage
    AQ_PENDING=1
    shift
    ;;
  -*) _aq_usage ;;
  *)
    if [ "$AQ_MODE" = merge ]; then
      [ -z "$AQ_MTID" ] || _aq_usage
      AQ_MTID="$1"
    else
      [ -z "$AQ_TD" ] || _aq_usage
      AQ_TD="${1%/}"
    fi
    shift
    ;;
  esac
done
[ "$AQ_LOG_DEMOTED" -eq 0 ] || [ -n "$AQ_LOG" ] || _aq_usage

if [ "$AQ_MODE" = merge ]; then
  _aq_merge_check
  exit $?
fi
[ -n "$AQ_TD" ] || _aq_usage

AQ_TID="${AQ_TD##*/}"
AQ_TID="${AQ_TID%%--*}"

# notes.md: no reading, no check.
AQ_NOTES="$AQ_TD/notes.md"
if [ ! -f "$AQ_NOTES" ] || ! wz_view "$AQ_NOTES" || ! AQ_NOTES_VIEW="$_WZ_PATH"; then
  echo "assumed-question: cannot read $AQ_NOTES" >&2
  exit 2
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "assumed-question: python3 is missing" >&2
  exit 2
fi
if ! AQ_TAGGED=$(_aq_tagged "$AQ_NOTES_VIEW"); then
  echo "assumed-question: cannot read $AQ_NOTES" >&2
  exit 2
fi

AQ_UNREADABLE=0

# The ticket text.
AQ_CTX="$AQ_TD/context.md"
unset AQ_CTX_VIEW AQ_BODY_VIEW
if [ ! -f "$AQ_CTX" ] || ! wz_view "$AQ_CTX" || ! AQ_CTX_VIEW="$_WZ_PATH"; then
  AQ_UNREADABLE=1
fi
if [ "$AQ_UNREADABLE" -eq 0 ] && [ -n "${REPOS_ROOT:-}" ] &&
  [[ "$AQ_TID" =~ ^[A-Za-z0-9][-A-Za-z0-9]*$ ]]; then
  if ! declare -f resolve_planner_dir >/dev/null 2>&1; then
    # shellcheck source=planner-artifacts.sh
    source "$_AQ_DIR/planner-artifacts.sh" >/dev/null 2>&1 || true
  fi
  if declare -f resolve_planner_dir >/dev/null 2>&1; then
    _aq_rc=0
    _aq_pdir=$(resolve_planner_dir "$AQ_TID" 2>/dev/null) || _aq_rc=$?
    if [ "$_aq_rc" -eq 0 ] && [ -f "$_aq_pdir/body.md" ]; then
      { wz_view "$_aq_pdir/body.md" && AQ_BODY_VIEW="$_WZ_PATH"; } || AQ_UNREADABLE=1
    elif [ "$_aq_rc" -ne 0 ] && [ -n "$_aq_pdir" ] && wz_on; then
      # A planner folder behind a link (two-user deployment): not read.
      AQ_UNREADABLE=1
    fi
  fi
fi

# The log and the outbox.
if [ "$AQ_LOG_SET" -eq 0 ]; then
  if declare -f ticket_log_dir >/dev/null 2>&1 && _aq_ld=$(ticket_log_dir 2>/dev/null) &&
    [ -n "$_aq_ld" ]; then
    AQ_LOG="$_aq_ld/${AQ_TID}-pipeline.log"
  fi
fi
AQ_RECORDED="" AQ_IMPLEMENTED=0
if [ -z "$AQ_LOG" ]; then
  AQ_UNREADABLE=1
else
  if [ -e "$AQ_LOG" ] || [ -L "$AQ_LOG" ]; then
    if wz_view "$AQ_LOG" && AQ_LOG_VIEW="$_WZ_PATH"; then
      if awk -F'|' '$2 == "IMPLEMENT" { found = 1; exit } END { exit !found }' "$AQ_LOG_VIEW" 2>/dev/null; then
        AQ_IMPLEMENTED=1
      elif [ ! -r "$AQ_LOG_VIEW" ]; then
        AQ_UNREADABLE=1
      fi
    else
      AQ_UNREADABLE=1
    fi
  fi
  AQ_OUTBOX="$(dirname "$AQ_LOG")/${AQ_TID}-outbox.jsonl"
  if [ -e "$AQ_OUTBOX" ] || [ -L "$AQ_OUTBOX" ]; then
    if wz_view "$AQ_OUTBOX" && AQ_OUTBOX_VIEW="$_WZ_PATH" &&
      AQ_RECORDED=$(jq -rR 'fromjson? | select(.event == "assumption-recorded") | .data.key // empty | strings' "$AQ_OUTBOX_VIEW" 2>/dev/null); then
      AQ_RECORDED=$(printf '%s\n' "$AQ_RECORDED" | tr '\n' ',')
    else
      AQ_UNREADABLE=1
      AQ_RECORDED=""
    fi
  fi
fi

AQ_CAP=$(_aq_cap)

if ! AQ_OUT=$(printf '%s\n' "$AQ_TAGGED" | python3 -I -c "$_AQ_PY" "$AQ_MODE" \
  "$AQ_CTX_VIEW" "$AQ_BODY_VIEW" "$AQ_CAP" "$AQ_RECORDED" "$AQ_IMPLEMENTED" \
  "$AQ_UNREADABLE" "$AQ_PENDING"); then
  echo "assumed-question: the check failed" >&2
  exit 2
fi
[ -z "$AQ_OUT" ] || printf '%s\n' "$AQ_OUT"

if [ "$AQ_LOG_DEMOTED" -eq 1 ]; then
  while IFS='|' read -r _aq_tag _aq_key _aq_state _aq_reason; do
    [ "$_aq_tag" = ASSUMED ] && [ "$_aq_state" = demoted ] || continue
    _aq_msg="demoted ${_aq_key}: ${_aq_reason}"
    if [ -f "$AQ_LOG" ] && wz_view "$AQ_LOG" && AQ_LOG_VIEW="$_WZ_PATH" &&
      grep -qF "|META|assumption|warn|${_aq_msg}" "$AQ_LOG_VIEW" 2>/dev/null; then
      continue
    fi
    bash "$_AQ_DIR/plog.sh" --log-file "$AQ_LOG" META assumption warn "$_aq_msg" || true
  done <<<"$AQ_OUT"
fi
exit 0
