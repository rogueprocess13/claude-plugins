#!/usr/bin/env bash
# workspace-claude-md.sh — builds the tickets CLAUDE.md from the wiki's core/
# (workspace-claude-md, slice 3). No model is involved: the same inputs give
# the same bytes.
#
# Inputs: core/workspace.json and core/rules.md in WIKI_ROOT, the template
# workspace-claude-md.tmpl beside this script, and two machine paths:
# REPOS_ROOT (the environment, else the parent of the tickets folder) and
# WIKI_ROOT (the environment, else REPOS_ROOT/wiki). Both must be absolute,
# one line, with no backtick or control character.
#
# Output: <tickets>/CLAUDE.md. The generated part runs from the first line to
# the marker line
#   <!-- workspace-claude-md END inputs=<h> template=<h> text=<h> -->
# inputs: sha256 of the two-line listing "<sha> workspace.json", "<sha>
# rules.md" (sha256sum's form); template: sha256 of the template; text:
# sha256 of every byte above the marker line. Text after the marker (the tail)
# belongs to other tools, is kept as it is and is in no hash. The marker form
# of draft 2 (no template=) is still read. lib/claude-md-field.sh
# (workspace_generated_part) reads the same marker.
#
# Modes (exit 0 done or current, 1 refused or not current, 2 usage or input
# error):
#   check                print the state: current, stale, hand-edited,
#                        approval pending, unmanaged
#   preview              one JSON object for a dashboard (no terminal, writes
#                        nothing outside a private temp folder)
#   --dry-run            the difference only
#   render               a person in a terminal sees the whole text and types
#                        the first 12 hex characters of `inputs`; then the
#                        file and the approval file are written
#   render --unattended  writes only with a valid approval of the current
#                        inputs, never over a file without a marker, never in
#                        an agent context
# --tickets DIR names the tickets folder; else $PWD.
#
# Approval file: $WORKSPACE_APPROVAL_DIR (default
# ~/.claude/state/ticket-auto/workspace-approval)/<project>.json, holding
# {"v":1,"inputs":<h>,"provenance":"human","at":<ts>,"by":<user>}, written
# only by a person's render. Anything else (a bare hash, another provenance,
# a link, an unreadable or malformed file) is no approval. A process that
# writes that file, or opens its own pseudo-terminal, passes: the same limit
# as approve.sh.
#
# Managed deployment (lib/human-terminal.sh managed_here): this script never
# writes; `render` prints where to decide, `--unattended` is refused, the
# approval file is not read and `approved` is null. The state then leaves the
# approval out: current when the bytes are equal, else stale.
#
# Every worker-zone file (.wiki-manifest.json, the two inputs, the tickets
# file, the approval file) is read once through one python3 -I reader: no
# link followed below the named folder, a regular file of at most 1 MiB, no
# wait on a pipe. core/ must not be a link. Runs no git.
#
# The pipeline runs only `preview`, for env-check's WORKSPACE_CLAUDE_MD row.
# ticket-setup names `render` for a person and runs nothing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=claude-md-field.sh
source "$SCRIPT_DIR/claude-md-field.sh"
# shellcheck source=secret-patterns.sh
source "$SCRIPT_DIR/secret-patterns.sh"
# shellcheck source=human-terminal.sh
source "$SCRIPT_DIR/human-terminal.sh"
# shellcheck source=fast-path-threshold.sh
source "$SCRIPT_DIR/fast-path-threshold.sh"
# shellcheck source=pr-review-severity.sh
source "$SCRIPT_DIR/pr-review-severity.sh"

WCM_MARK='<!-- workspace-claude-md END'
# The marker line, anchored; the draft 2 form has no template=. Group 4 is
# the text hash.
WCM_MARK_RE='^<!-- workspace-claude-md END inputs=([0-9a-f]{64})( template=([0-9a-f]{64}))? text=([0-9a-f]{64}) -->$'
WCM_TEMPLATE_NAME=workspace-claude-md.tmpl
# The order fields are written in. The first seven came with the pilot; the
# other seven steer runs and are approved with the rest (owner, Q1).
WCM_FIELDS=(LOCAL_URL UAT_URL BE_TEST_CMD BE_TEST_RUNNER FE_TEST_CMD BE_SERVICES VERIFY_SERVED_PORTS
  DESIGN_ROOT SLACK_CHANNEL RECORD_ALLOWED RECORD_UAT_SYNTHETIC RECORD_BOARD_URL
  PR_REVIEW_FIX_SEVERITY FAST_PATH_CONFIDENCE_THRESHOLD)
# sha256 of every template this plugin shipped. A new template adds a line;
# test-workspace-claude-md.sh fails when the shipped one is not listed.
WCM_SHIPPED_TEMPLATES=(
  8a4b73741a4740fedfcf09434a35c844259b25a869249a5fcf7671f3d31f333e
)

# The reader: <folder> <relative path> <destination>. Copies the file to the
# destination (created exclusively). Exit 0 read, 3 missing, 4 no folder,
# 1 refused (a link below the folder, not a regular file, over 1 MiB).
# shellcheck disable=SC2016
WCM_READER='
import os, stat, sys
base, rel, dest = sys.argv[1:4]
limit = 1048576
parts = rel.split("/")
try:
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
except OSError:
    sys.exit(4)
try:
    for name in parts[:-1]:
        nfd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=fd)
        os.close(fd)
        fd = nfd
    ffd = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY | os.O_CLOEXEC, dir_fd=fd)
except FileNotFoundError:
    sys.exit(3)
except OSError:
    sys.exit(1)
info = os.fstat(ffd)
if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
    sys.exit(1)
data = b""
try:
    while len(data) <= limit:
        part = os.read(ffd, 65536)
        if not part:
            break
        data += part
except OSError:
    sys.exit(1)
if len(data) > limit:
    sys.exit(1)
out = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
while data:
    data = data[os.write(out, data):]
'

# Shows as marks, for the terminal, every character a person cannot see:
# control characters (but newline and tab), format characters (bidi
# controls, zero-width characters, tag characters U+E0000-E007F), private
# use, surrogates and the line and paragraph separators.
# shellcheck disable=SC2016
WCM_MARKS='
import sys, unicodedata
hidden = {"Cc", "Cf", "Co", "Cs", "Zl", "Zp"}
text = sys.stdin.buffer.read().decode("utf-8", "replace")
out = []
for ch in text:
    o = ord(ch)
    if ch in "\n\t":
        out.append(ch)
    elif o < 0x100 and unicodedata.category(ch) == "Cc":
        out.append("<%02X>" % o)
    elif unicodedata.category(ch) in hidden or 0xE0000 <= o <= 0xE007F or o in (0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800):
        out.append("<U+%04X>" % o)
    else:
        out.append(ch)
sys.stdout.write("".join(out))
'

# The invisible-character check of an input: <file> <json: 1 or 0>. Exit 0
# clean; 1 with the first line number holding a character a person cannot see
# (format, private use, surrogate, line or paragraph separator, tag); for
# JSON also any such character in a decoded key or string (line 0); 3 when
# the file is not UTF-8.
# shellcheck disable=SC2016
WCM_INVISIBLE='
import json, sys, unicodedata
path, is_json = sys.argv[1:3]
hidden = {"Cf", "Co", "Cs", "Zl", "Zp"}
# Letters and symbols that draw as blank: Hangul fillers, Braille blank.
blank = {0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800}
def bad(text):
    return any(unicodedata.category(c) in hidden or 0xE0000 <= ord(c) <= 0xE007F or ord(c) in blank for c in text)
try:
    text = open(path, "rb").read().decode("utf-8")
except UnicodeDecodeError:
    sys.exit(3)
for number, line in enumerate(text.split("\n"), 1):
    if bad(line):
        print(number)
        sys.exit(1)
if is_json == "1":
    def walk(v):
        if isinstance(v, str):
            return bad(v)
        if isinstance(v, dict):
            return any(bad(k) or walk(x) for k, x in v.items())
        if isinstance(v, list):
            return any(walk(x) for x in v)
        return False
    try:
        data = json.loads(text)
    except ValueError:
        sys.exit(0)
    if walk(data):
        print(0)
        sys.exit(1)
'

MODE=""
TMP=""

usage() {
  cat <<'EOF'
Usage: workspace-claude-md.sh <mode> [--tickets DIR]

Modes:
  check                print current, stale, hand-edited, approval pending or unmanaged
  preview              print one JSON object (no terminal needed, writes nothing)
  --dry-run            show the difference only
  render               a person sees the whole text, types the id, then it is written
  render --unattended  write only with a valid approval of the current inputs

DIR defaults to the current folder. REPOS_ROOT defaults to the parent of DIR,
WIKI_ROOT to REPOS_ROOT/wiki.

Exit: 0 done or current, 1 refused or not current, 2 usage or input error
EOF
}

die_usage() {
  echo "workspace-claude-md: $*" >&2
  exit 2
}

# refuse <CODE> <detail> — an input error: exit 2. The detail names a key, a
# file or a line number, never a value.
refuse() {
  local detail
  # A key name comes from a worker-written file: printable ASCII only.
  detail=$(printf '%s' "$2" | LC_ALL=C tr -c ' -~' '?')
  if [ "$MODE" = preview ]; then
    jq -nc --arg code "$1" --arg detail "$detail" '{v: 1, state: "refused", code: $code, detail: $detail}'
  else
    echo "workspace-claude-md: $1: $detail" >&2
  fi
  exit 2
}

# check_invisible <file> <name> <json: 1 or 0> — refuse INVISIBLE_CHAR.
check_invisible() {
  local rc=0 line
  line=$(python3 -I -c "$WCM_INVISIBLE" "$1" "$3" 2>/dev/null) || rc=$?
  case "$rc" in
  0) ;;
  3) refuse INVISIBLE_CHAR "$2 is not UTF-8 text" ;;
  *)
    if [ "${line:-0}" = 0 ]; then
      refuse INVISIBLE_CHAR "$2: a key or value holds a character that cannot be seen"
    fi
    refuse INVISIBLE_CHAR "$2: line $line holds a character that cannot be seen"
    ;;
  esac
}

# stop <message> — a refusal that is not an input error: exit 1.
stop() {
  echo "workspace-claude-md: $*" >&2
  exit 1
}

sha() { sha256sum | cut -d' ' -f1; }

marks() { python3 -I -c "$WCM_MARKS"; }

# read_in <folder> <relative path> <destination> — rc of WCM_READER.
read_in() {
  local rc=0
  python3 -I -c "$WCM_READER" "$1" "$2" "$3" 2>/dev/null || rc=$?
  return "$rc"
}

# path_ok <value> — absolute, one line, no backtick, no control character.
path_ok() {
  case "$1" in /*) ;; *) return 1 ;; esac
  [[ "$1" != *'`'* && "$1" != *[[:cntrl:]]* ]]
}

# ── Inputs ──────────────────────────────────────────────────────────────────

# Sets UNMANAGED=1 when the wiki has no core/workspace.json.
locate_inputs() {
  UNMANAGED=0
  if [ -L "$WIKI/core" ]; then
    refuse INPUT_UNREADABLE "core/ is a link"
  fi
  if [ ! -e "$WIKI/core/workspace.json" ] && [ ! -L "$WIKI/core/workspace.json" ]; then
    UNMANAGED=1
  fi
}

read_inputs() {
  local rc=0 f
  read_in "$WIKI" .wiki-manifest.json "$TMP/manifest.json" || rc=$?
  case "$rc" in
  0) ;;
  3 | 4) refuse NOT_A_WIKI "no .wiki-manifest.json in WIKI_ROOT" ;;
  *) refuse INPUT_UNREADABLE ".wiki-manifest.json" ;;
  esac
  jq -e '.format == "ticket-auto-wiki" and .schema_version == 1' "$TMP/manifest.json" >/dev/null 2>&1 ||
    refuse NOT_A_WIKI "the wiki manifest is not ticket-auto-wiki version 1"
  mkdir "$TMP/in"
  for f in workspace.json rules.md; do
    rc=0
    read_in "$WIKI" "core/$f" "$TMP/in/$f" || rc=$?
    case "$rc" in
    0) ;;
    3 | 4) refuse INPUT_MISSING "core/$f" ;;
    *) refuse INPUT_UNREADABLE "core/$f" ;;
    esac
  done
  rc=0
  read_in "$SCRIPT_DIR" "$WCM_TEMPLATE_NAME" "$TMP/in/template" || rc=$?
  [ "$rc" = 0 ] || refuse INPUT_UNREADABLE "$WCM_TEMPLATE_NAME beside the script"
  WS_SHA=$(sha <"$TMP/in/workspace.json")
  RULES_SHA=$(sha <"$TMP/in/rules.md")
  INPUTS=$(printf '%s  workspace.json\n%s  rules.md\n' "$WS_SHA" "$RULES_SHA" | sha)
  TEMPLATE_SHA=$(sha <"$TMP/in/template")
  TEMPLATE_KNOWN=false
  local h
  for h in "${WCM_SHIPPED_TEMPLATES[@]}"; do
    [ "$h" != "$TEMPLATE_SHA" ] || TEMPLATE_KNOWN=true
  done
}

# field_ok <key> <value> — the value schema of a key (design 3.9).
field_ok() {
  local key="$1" v="$2"
  case "$key" in
  RECORD_ALLOWED)
    [[ "$v" =~ ^(local|uat)(,(local|uat))?$ ]] || return 1
    [ "$v" != local,local ] && [ "$v" != uat,uat ]
    ;;
  RECORD_UAT_SYNTHETIC) [ "$v" = true ] || [ "$v" = false ] ;;
  RECORD_BOARD_URL) [[ "$v" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$ ]] ;;
  LOCAL_URL | UAT_URL) [[ "$v" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$ ]] ;;
  VERIFY_SERVED_PORTS)
    local item items=()
    IFS=', ' read -ra items <<<"$v"
    [ "${#items[@]}" -gt 0 ] || return 1
    for item in "${items[@]}"; do
      [ -n "$item" ] || continue
      [[ "$item" =~ ^[0-9]{1,5}$ || "$item" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$ ]] || return 1
    done
    [[ "$v" =~ [^,[:space:]] ]]
    ;;
  BE_SERVICES) [[ "$v" =~ ^[A-Za-z0-9._/-]+([,\ ]+[A-Za-z0-9._/-]+)*$ ]] ;;
  BE_TEST_RUNNER | BE_TEST_CMD | FE_TEST_CMD)
    local LC_ALL=C
    [[ "$v" =~ ^[\ -~]+$ ]]
    ;;
  DESIGN_ROOT) [[ ! "$v" =~ (^|/)\.\.(/|$) && ! "$v" =~ ^[-~] ]] ;;
  SLACK_CHANNEL) [[ "$v" =~ ^#?[a-z0-9][a-z0-9._-]{0,79}$ || "$v" =~ ^[CG][A-Z0-9]{8,}$ ]] ;;
  PR_REVIEW_FIX_SEVERITY) pr_review_severity_valid "$v" ;;
  FAST_PATH_CONFIDENCE_THRESHOLD) fast_path_threshold_valid "$v" ;;
  *) return 0 ;;
  esac
}

check_json() {
  local f="$TMP/in/workspace.json" key value bad allowed
  jq -e 'type == "object"' "$f" >/dev/null 2>&1 || refuse VALUE_INVALID "core/workspace.json is not a JSON object"

  # Secrets first, so that the message says what is wrong. Names only.
  while IFS= read -r key; do
    if grep -qiP "$SECRET_KEY_PATTERN" <<<"${key##*.}"; then
      refuse SECRET_LIKE "core/workspace.json: key '$key' looks like a secret"
    fi
  done < <(jq -r 'paths | map(tostring) | join(".")' "$f")
  while IFS=$'\t' read -r key value; do
    if grep -qP "$SECRET_VALUE_PATTERN" <<<"$value"; then
      refuse SECRET_LIKE "core/workspace.json: the value of '$key' looks like a secret"
    fi
  done < <(jq -r 'paths(scalars) as $p
    | "\($p | map(tostring) | join("."))\t\(getpath($p) | tostring | gsub("[\\r\\n\\t]"; " "))"' "$f")

  [ "$(jq -r '.schema_version' "$f")" = 1 ] || refuse VALUE_INVALID "core/workspace.json: schema_version must be 1"
  jq -e '(.fields | type == "object") and (.repos | type == "array")
    and all(.repos[]; type == "object")' "$f" >/dev/null 2>&1 ||
    refuse VALUE_INVALID "core/workspace.json: fields must be an object and repos a list of objects"
  bad=$(jq -r '(keys - ["schema_version","project","description","issue_prefix","fields","repos"])
    + ([.repos[] | keys[]] | unique - ["path","port","layer","base_branch","purpose"]) | join(" ")' "$f")
  [ -z "$bad" ] || refuse KEY_NOT_ALLOWED "core/workspace.json: unknown key: $bad"
  allowed=" ${WCM_FIELDS[*]} "
  while IFS= read -r key; do
    [[ "$allowed" == *" $key "* ]] || refuse KEY_NOT_ALLOWED "core/workspace.json: field '$key' is not allowed"
  done < <(jq -r '.fields | keys[]' "$f")
  jq -e '
    def text: type == "string" and length > 0 and (explode | all(. >= 32 and . != 127));
    (.project | text) and (.description | text)
    and (.issue_prefix | text and test("^[A-Z][A-Z0-9]*$"))
    and ([.fields[] | text and (test("`") | not)] | all)
    and (.repos | length > 0)
    and ([.repos[] | (.path | text and test("^[A-Za-z0-9._/-]+$") and (test("(^|/)\\.\\.(/|$)|^/") | not))
      and (.base_branch | text and test("^[A-Za-z0-9._/-]+$"))
      and (.layer | text) and (.purpose | text)
      and ((.port // 1) | type == "number")] | all)
  ' "$f" >/dev/null 2>&1 || refuse VALUE_INVALID "core/workspace.json: a value is missing, empty or not plain text"
  bad=$(jq -r '[.repos[].path] | group_by(.) | map(select(length > 1)[0]) | join(" ")' "$f")
  [ -z "$bad" ] || refuse VALUE_INVALID "core/workspace.json: repo listed twice: $bad"
  while IFS=$'\t' read -r key value; do
    field_ok "$key" "$value" || refuse VALUE_INVALID "core/workspace.json: the value of field '$key' is not accepted"
  done < <(jq -r '.fields | to_entries[] | "\(.key)\t\(.value)"' "$f")
  # The pipeline records against UAT only with synthetic data (validate-env.sh).
  if jq -e '(.fields.RECORD_ALLOWED // "" | test("uat")) and .fields.RECORD_UAT_SYNTHETIC != "true"' "$f" >/dev/null 2>&1; then
    refuse VALUE_INVALID "core/workspace.json: field 'RECORD_ALLOWED' names uat but field 'RECORD_UAT_SYNTHETIC' is not true"
  fi
  if jq -e '[.. | strings | select(contains("workspace-claude-md END"))] | length > 0' "$f" >/dev/null 2>&1; then
    refuse MARKER_IN_INPUT "core/workspace.json contains the generator's own marker"
  fi
}

check_text_input() { # <file> <name>
  local line
  line=$(grep -anP "$SECRET_VALUE_PATTERN" "$1" | head -1 | cut -d: -f1 || true)
  [ -z "$line" ] || refuse SECRET_LIKE "$2: line $line looks like it holds a secret"
  line=$(grep -anP '^`?[A-Z][A-Z0-9_]+`?\s*[=:]' "$1" | head -1 | cut -d: -f1 || true)
  [ -z "$line" ] || refuse SETTING_IN_TEXT "$2: line $line looks like a setting; settings belong in core/workspace.json"
  line=$(grep -anF 'workspace-claude-md END' "$1" | head -1 | cut -d: -f1 || true)
  [ -z "$line" ] || refuse MARKER_IN_INPUT "$2: line $line holds the generator's own marker"
}

# ── Build ───────────────────────────────────────────────────────────────────

strip_frontmatter() {
  awk 'NR == 1 && $0 == "---" { fm = 1; next }
       fm && $0 == "---"      { fm = 0; lead = 1; next }
       fm                     { next }
       lead && $0 == ""       { next }
                              { lead = 0; print }' "$1"
}

build() {
  local f="$TMP/in/workspace.json" key value line out="$TMP/text" declared order
  local project description prefix

  order=$(printf '%s\n' "${WCM_FIELDS[@]}" | jq -R . | jq -sc .)
  {
    printf 'REPOS_ROOT = %s\nWIKI_ROOT = %s\n' "$REPOS" "$WIKI"
    jq -r '"ISSUE_PREFIX = \(.issue_prefix)"' "$f"
    jq -r --argjson order "$order" '.fields as $f | $order[] | select(. as $k | $f | has($k)) | "\(.) = \($f[.])"' "$f"
  } >"$TMP/fields"
  {
    printf '| Directory | Port | Layer | Base branch | Purpose |\n|---|---|---|---|---|\n'
    jq -r 'def cell: gsub("\\|"; "\\|");
      .repos[] | "| `\(.path)/` | \(.port // "-") | \(.layer | cell) | `\(.base_branch)` | \(.purpose | cell) |"' "$f"
  } >"$TMP/repos"
  strip_frontmatter "$TMP/in/rules.md" >"$TMP/rules"
  project=$(jq -r .project "$f")
  description=$(jq -r .description "$f")
  prefix=$(jq -r .issue_prefix "$f")

  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    '{{FIELDS}}') cat "$TMP/fields" ;;
    '{{REPOS}}') cat "$TMP/repos" ;;
    '{{RULES}}') cat "$TMP/rules" ;;
    *)
      line=${line//'{{PROJECT}}'/"$project"}
      line=${line//'{{DESCRIPTION}}'/"$description"}
      line=${line//'{{ISSUE_PREFIX}}'/"$prefix"}
      printf '%s\n' "$line"
      ;;
    esac
  done <"$TMP/in/template" >"$out"
  if grep -aq '{{[A-Z_]*}}' "$out"; then refuse VALUE_INVALID "the template has an unknown placeholder"; fi
  if grep -aqF "$WCM_MARK" "$out"; then refuse MARKER_IN_INPUT "the built text holds the generator's own marker"; fi

  # Read every setting back with the grammar the plugin scripts use.
  while IFS= read -r line; do
    key=${line%% = *}
    value=${line#* = }
    declared=$(grep -acP '^`?'"$key"'`?\s*[=:]' "$out" || true)
    if [ "$declared" != 1 ] || [ "$(claude_md_field "$out" "$key" || true)" != "$value" ]; then
      refuse READBACK_FAILED "setting $key does not read back with its expected value"
    fi
  done <"$TMP/fields"
}

# ── The current file ────────────────────────────────────────────────────────

# Sets FILE to missing, unmarked, edited or intact,
# and writes the text that will follow the marker to $TMP/tail and the names
# of carried blocks to $TMP/carried.
inspect() {
  local n line rc=0
  : >"$TMP/tail"
  : >"$TMP/carried"
  read_in "$TICKETS" CLAUDE.md "$TMP/old" || rc=$?
  case "$rc" in
  0) ;;
  3)
    FILE=missing
    return
    ;;
  *) refuse TARGET_UNREADABLE "the tickets CLAUDE.md is a link, not a regular file, or over 1 MiB" ;;
  esac
  n=$(grep -acF "$WCM_MARK" "$TMP/old" || true)
  if [ "$n" = 0 ]; then
    FILE=unmarked
    # Blocks "<!-- name START -->" ... "<!-- name END -->" belong to other tools.
    awk -v names="$TMP/carried" '
      !name && match($0, /^<!-- .+ START -->$/) { name = substr($0, 6, length($0) - 15); buf = "" }
      name { buf = buf $0 "\n"; if ($0 == "<!-- " name " END -->") { printf "\n%s", buf; print name > names; name = "" } }' \
      "$TMP/old" >"$TMP/tail"
    return
  fi
  if [ "$n" != 1 ]; then
    FILE=edited
    return
  fi
  n=$(grep -anF "$WCM_MARK" "$TMP/old" | cut -d: -f1)
  line=$(sed -n "${n}p" "$TMP/old")
  head -n "$((n - 1))" "$TMP/old" >"$TMP/old-text"
  tail -n "+$((n + 1))" "$TMP/old" >"$TMP/tail"
  FILE=edited
  # Either form; a draft 2 marker (no template=) then differs from the new
  # bytes, so it is stale at most.
  if [[ "$line" =~ $WCM_MARK_RE ]] &&
    [ "${BASH_REMATCH[4]}" = "$(sha <"$TMP/old-text")" ]; then
    FILE=intact
  fi
}

compose() {
  GEN_SHA=$(sha <"$TMP/text")
  {
    cat "$TMP/text"
    printf '%s inputs=%s template=%s text=%s -->\n' "$WCM_MARK" "$INPUTS" "$TEMPLATE_SHA" "$GEN_SHA"
    cat "$TMP/tail"
  } >"$TMP/new"
  FILE_SHA=$(sha <"$TMP/new")
  TAIL_SHA=$(sha <"$TMP/tail")
  grep -aoP '^`?\K[A-Z][A-Z0-9_]+(?=`?\s*[=:])' "$TMP/tail" | LC_ALL=C sort -u >"$TMP/tail-settings" || true
}

same() { [ "$FILE" != missing ] && cmp -s "$TMP/old" "$TMP/new"; }

# Sets APPROVAL_FILE (valid, absent, invalid, not-read) and APPROVED (true,
# false, null).
read_approval() {
  local name rc=0
  if [ "$MANAGED" = 1 ]; then
    APPROVAL_FILE=not-read
    APPROVED=null
    return
  fi
  name=$(jq -r '.project | gsub("[^A-Za-z0-9._-]"; "_")' "$TMP/in/workspace.json").json
  APPROVAL_NAME="$name"
  APPROVAL_FILE=absent
  APPROVED=false
  read_in "$APPROVAL_DIR" "$name" "$TMP/approval" || rc=$?
  case "$rc" in
  0) ;;
  3 | 4) return ;;
  *)
    APPROVAL_FILE=invalid
    return
    ;;
  esac
  if jq -e 'type == "object" and .v == 1 and (.inputs | type == "string" and test("^[0-9a-f]{64}$"))
      and .provenance == "human" and (.at | type == "string" and length > 0)' "$TMP/approval" >/dev/null 2>&1; then
    APPROVAL_FILE=valid
    [ "$(jq -r .inputs "$TMP/approval")" != "$INPUTS" ] || APPROVED=true
  else
    APPROVAL_FILE=invalid
  fi
}

# STATE: current, stale, hand-edited, approval-pending.
decide_state() {
  case "$FILE" in
  missing) STATE=stale ;;
  unmarked | edited) STATE=hand-edited ;;
  intact)
    if [ "$APPROVED" = false ]; then
      STATE=approval-pending
    elif same; then
      STATE=current
    else
      STATE=stale
    fi
    ;;
  esac
}

state_rc() { [ "$STATE" = current ] || [ "$STATE" = unmanaged ]; }

show_diff() {
  local old=/dev/null
  [ "$FILE" = missing ] || old="$TMP/old"
  diff -u --label "CLAUDE.md (now)" --label "CLAUDE.md (new)" "$old" "$TMP/new" || true
}

# ── Writes (standalone only) ────────────────────────────────────────────────

write_target() {
  local rc=0 tmp
  # The file must still be the one that was compared.
  read_in "$TICKETS" CLAUDE.md "$TMP/now" || rc=$?
  if [ "$FILE" = missing ]; then
    [ "$rc" = 3 ] || stop "CLAUDE.md appeared while rendering; nothing was written. Run again."
  else
    if [ "$rc" != 0 ] || ! cmp -s "$TMP/now" "$TMP/old"; then
      stop "CLAUDE.md changed while rendering; nothing was written. Run again."
    fi
  fi
  tmp=$(mktemp "$TICKETS/.CLAUDE.md.XXXXXX")
  if ! { cat "$TMP/new" >"$tmp" && chmod 644 "$tmp" && mv -f -T "$tmp" "$TICKETS/CLAUDE.md"; }; then
    rm -f "$tmp"
    stop "could not write $TICKETS/CLAUDE.md"
  fi
}

write_approval() {
  local tmp
  (umask 077 && mkdir -p "$APPROVAL_DIR")
  tmp=$(mktemp "$APPROVAL_DIR/.approval.XXXXXX")
  if ! { jq -n --arg h "$INPUTS" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg by "$(id -un 2>/dev/null || echo unknown)" \
    '{v: 1, inputs: $h, provenance: "human", at: $at, by: $by}' >"$tmp" &&
    mv -f -T "$tmp" "$APPROVAL_DIR/$APPROVAL_NAME"; }; then
    rm -f "$tmp"
    stop "the file was written but the approval could not be recorded in $APPROVAL_DIR"
  fi
}

# ── Modes ───────────────────────────────────────────────────────────────────

mode_check() {
  echo "${STATE/approval-pending/approval pending}"
  state_rc
}

mode_preview() {
  local carried settings first=false diff_file="$TMP/diff"
  [ "$FILE" != unmarked ] || first=true
  carried=$(jq -R . <"$TMP/carried" | jq -sc .)
  settings=$(jq -R . <"$TMP/tail-settings" | jq -sc .)
  show_diff >"$diff_file"
  jq -n --arg state "$STATE" --arg inputs "$INPUTS" --arg template "$TEMPLATE_SHA" \
    --argjson known "$TEMPLATE_KNOWN" --arg gen "$GEN_SHA" --arg file "$FILE_SHA" \
    --arg tail "$TAIL_SHA" --argjson settings "$settings" --argjson approved "$APPROVED" \
    --arg approval_file "$APPROVAL_FILE" --argjson first "$first" --argjson carried "$carried" \
    --arg ws "$WS_SHA" --arg rules "$RULES_SHA" \
    --rawfile text "$TMP/new" --rawfile diff "$diff_file" \
    '{v: 1, state: $state, inputs: $inputs, template: $template, template_known: $known,
      gen_sha256: $gen, file_sha256: $file, tail_sha256: $tail, tail_settings: $settings,
      approved: $approved, approval_file: $approval_file, first_switch: $first,
      carried_blocks: $carried, input_sha256: {"workspace.json": $ws, "rules.md": $rules},
      text: $text, diff: $diff}'
  state_rc
}

refuse_if_edited() {
  [ "$FILE" = edited ] || return 0
  show_diff | marks
  echo "workspace-claude-md: the generated part was edited by hand. Nothing was written." >&2
  echo "Move the change to core/ in the wiki, restore or delete CLAUDE.md, and render again." >&2
  exit 1
}

mode_unattended() {
  refuse_if_edited
  if [ "$TEMPLATE_KNOWN" != true ]; then
    echo "unknown template: $WCM_TEMPLATE_NAME is not one this plugin shipped. CLAUDE.md was not changed; a person can render in a terminal."
    exit 1
  fi
  if [ "$APPROVED" != true ]; then
    echo "approval pending: core/ in the wiki differs from what a person approved. CLAUDE.md was not changed."
    exit 1
  fi
  if [ "$FILE" = unmarked ]; then
    echo "approval pending: replacing a hand-written CLAUDE.md needs a person. Run render in a terminal."
    exit 1
  fi
  if same; then
    echo "current"
    return
  fi
  write_target
  echo "written: $TICKETS/CLAUDE.md"
}

# Everything a person sees before the question: the whole text, through one
# fixed pager (less, with its input preprocessor and shell escapes off) when
# it is longer than the screen, never the person's PAGER; then a fixed summary
# written straight to the terminal, which no pager can hide.
show_person() {
  local show="$TMP/show" rows="" lines settings less_bin env_bin
  settings=$(tr '\n' ' ' <"$TMP/tail-settings")
  {
    echo "== The new generated part of $TICKETS/CLAUDE.md =="
    cat "$TMP/text"
    echo
    echo "== Difference against the current file =="
    show_diff
    echo
    if [ "$FILE" = unmarked ]; then
      echo "== Blocks carried over from the hand-written file: $(tr '\n' ' ' <"$TMP/carried") =="
    else
      echo "== Text after the marker, kept as it is =="
    fi
    cat "$TMP/tail"
    echo
    echo "Settings in the text after the marker, not part of this approval: ${settings:-none}"
  } | marks >"$show"
  lines=$(wc -l <"$show")
  {
    rows=$(stty size <&7 2>/dev/null || true)
    rows=${rows%% *}
    # Fixed paths: PATH is not searched for the pager.
    for less_bin in /usr/bin/less /bin/less ""; do [ ! -x "$less_bin" ] || break; done
    for env_bin in /usr/bin/env /bin/env ""; do [ ! -x "$env_bin" ] || break; done
    if [[ "$rows" =~ ^[0-9]+$ ]] && [ "$rows" -gt 0 ] && [ "$lines" -ge "$rows" ] &&
      [ -n "$less_bin" ] && [ -n "$env_bin" ]; then
      "$env_bin" LESSSECURE=1 LESSOPEN= LESSCLOSE= LESSKEYIN= LESSKEY= LESS= \
        "$less_bin" -R -X <"$show" >&7 2>&7 || cat "$show" >&7
    else
      cat "$show" >&7
    fi
    summary | marks >&7
  } 7<>/dev/tty
}

# The fixed summary above the question.
summary() {
  local added removed
  added=$(show_diff | grep -ac '^+[^+]' || true)
  removed=$(show_diff | grep -ac '^-[^-]' || true)
  echo
  echo "== Summary =="
  echo "Lines: generated part $(wc -l <"$TMP/text"), rules.md $(wc -l <"$TMP/in/rules.md"), text after the marker $(wc -l <"$TMP/tail")"
  echo "Changed lines: +$added -$removed"
  echo "Fields: $(cut -d' ' -f1 "$TMP/fields" | tr '\n' ' ')"
  echo "Settings in the text after the marker, not part of this approval: $(tr '\n' ' ' <"$TMP/tail-settings")"
  echo "inputs=$INPUTS"
  echo "template=$TEMPLATE_SHA (shipped: $TEMPLATE_KNOWN)"
}

mode_render() {
  local id="${INPUTS:0:12}" rc=0 prompt=()
  refuse_if_edited
  if same && [ "$APPROVED" = true ]; then
    echo "current"
    return
  fi
  show_person
  if same; then
    prompt+=("CLAUDE.md does not change, but core/ in the wiki is not approved yet.")
  fi
  if grep -aq '^RECORD_BOARD_URL = ' "$TMP/fields"; then
    prompt+=("This approval sends recordings to the board at RECORD_BOARD_URL above")
  fi
  if grep -aqE '^RECORD_ALLOWED = .*uat' "$TMP/fields"; then
    prompt+=("This approval enables recording against UAT")
  fi
  human_terminal_confirm "$id" "${prompt[@]}" || rc=$?
  if [ "$rc" != 0 ]; then
    echo "declined: nothing was written"
    exit 1
  fi
  same || write_target
  write_approval
  echo "written: $TICKETS/CLAUDE.md"
}

main() {
  local unattended=0 tickets=""
  while [ $# -gt 0 ]; do
    case "$1" in
    render | check | preview)
      [ -z "$MODE" ] || die_usage "more than one mode"
      MODE=$1
      ;;
    --dry-run)
      [ -z "$MODE" ] || die_usage "more than one mode"
      MODE=dry-run
      ;;
    --unattended) unattended=1 ;;
    --tickets)
      [ $# -ge 2 ] || die_usage "--tickets needs a folder"
      tickets=$2
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die_usage "unknown argument (see --help)" ;;
    esac
    shift
  done
  [ -n "$MODE" ] || {
    usage >&2
    exit 2
  }
  [ "$unattended" = 0 ] || [ "$MODE" = render ] || die_usage "--unattended goes with render"
  command -v jq >/dev/null 2>&1 || die_usage "jq is not installed"
  command -v python3 >/dev/null 2>&1 || die_usage "python3 is not installed"

  MANAGED=0
  ! managed_here 2>/dev/null || MANAGED=1
  # Who may render (design 3.7), before anything is read.
  if [ "$MODE" = render ]; then
    if [ "$unattended" = 1 ]; then
      ! human_terminal_agent_context ||
        stop "refusing to render unattended in an agent or fleetd-worker context. Nothing was written."
      [ "$MANAGED" = 0 ] ||
        stop "this deployment is managed: fleetd writes the tickets CLAUDE.md after a decision in the dashboard. Nothing was written."
    else
      managed_refuse "the workspace CLAUDE.md" || exit 1
      human_terminal_require workspace-claude-md "approve a workspace render" || exit 1
    fi
  fi

  [ -n "$tickets" ] || tickets=$PWD
  path_ok "$tickets" || tickets="$PWD/$tickets"
  TICKETS=$(cd -- "$tickets" 2>/dev/null && pwd) || refuse PATH_INVALID "the tickets folder is not a folder"
  path_ok "$TICKETS" || refuse PATH_INVALID "the tickets folder path"
  REPOS="${REPOS_ROOT:-${TICKETS%/*}}"
  [ -n "$REPOS" ] || REPOS=/
  path_ok "$REPOS" || refuse PATH_INVALID "REPOS_ROOT must be absolute, one line, with no backtick or control character"
  [ "$REPOS" = / ] || REPOS="${REPOS%/}"
  [ -d "$REPOS" ] || refuse PATH_INVALID "REPOS_ROOT is not a folder"
  WIKI="${WIKI_ROOT:-$REPOS/wiki}"
  path_ok "$WIKI" || refuse PATH_INVALID "WIKI_ROOT must be absolute, one line, with no backtick or control character"
  [ "$WIKI" = / ] || WIKI="${WIKI%/}"
  APPROVAL_DIR="${WORKSPACE_APPROVAL_DIR:-$HOME/.claude/state/ticket-auto/workspace-approval}"
  path_ok "$APPROVAL_DIR" || refuse PATH_INVALID "WORKSPACE_APPROVAL_DIR must be absolute"

  locate_inputs
  if [ "$UNMANAGED" = 1 ]; then
    case "$MODE" in
    check) echo unmanaged ;;
    preview) jq -nc '{v: 1, state: "unmanaged"}' ;;
    dry-run) echo "unmanaged: no core/workspace.json in WIKI_ROOT" ;;
    render)
      echo "workspace-claude-md: unmanaged: no core/workspace.json in WIKI_ROOT; nothing to render." >&2
      exit 2
      ;;
    esac
    exit 0
  fi

  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  read_inputs
  check_invisible "$TMP/in/workspace.json" core/workspace.json 1
  check_invisible "$TMP/in/rules.md" core/rules.md 0
  check_invisible "$TMP/in/template" "$WCM_TEMPLATE_NAME" 0
  check_json
  check_text_input "$TMP/in/rules.md" core/rules.md
  check_text_input "$TMP/in/template" "$WCM_TEMPLATE_NAME"
  build
  inspect
  compose
  read_approval
  decide_state

  case "$MODE" in
  check) mode_check ;;
  preview) mode_preview ;;
  dry-run) show_diff | marks ;;
  render) if [ "$unattended" = 1 ]; then mode_unattended; else mode_render; fi ;;
  esac
}

main "$@"
