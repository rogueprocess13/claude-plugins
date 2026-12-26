#!/usr/bin/env bash
# test-workspace-claude-md.sh — the workspace CLAUDE.md generator
# (lib/workspace-claude-md.sh, workspace-claude-md slice 3).
#
# Every case builds its own wiki, tickets folder and approval folder under a
# temp folder: nothing real is read or written, and the fixtures name no real
# project or host. A person at a terminal is played by script(1) from
# util-linux, which gives the command its own pseudo-terminal; without it
# those cases are skipped with a message.
#
# Usage: bash test-workspace-claude-md.sh
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
R="$LIB_DIR/workspace-claude-md.sh"

exec </dev/null
unset REPOS_ROOT WIKI_ROOT CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION \
  WORKSPACE_APPROVAL_DIR FLEETD_WORKSPACE
# A PAGER that shows nothing: the generator must never run it.
export PAGER=true SHELL=/bin/bash

ROOT=$(mktemp -d)
trap 'chmod -R u+w "$ROOT" 2>/dev/null; rm -rf "$ROOT"' EXIT
pass=0
fail=0
skip=0
n=0

ok() {
  pass=$((pass + 1))
  echo "ok   - $1"
}
no() {
  fail=$((fail + 1))
  echo "FAIL - $1"
}
t() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else no "$name"; fi
}
not() { ! "$@"; }
jqe() { jq -e "$@" >/dev/null; }
has() { grep -qF -- "$1" <<<"$OUT"; }
HAVE_SCRIPT=1
command -v script >/dev/null 2>&1 || HAVE_SCRIPT=0
need_tty() {
  [ "$HAVE_SCRIPT" = 1 ] && return 0
  skip=$((skip + 1))
  echo "skip - $1 (no script(1) from util-linux here)"
  return 1
}

# A wiki with core/, a tickets folder and an approval folder, all new. The
# project root P is the default REPOS_ROOT (the parent of tickets).
setup() {
  n=$((n + 1))
  P="$ROOT/p$n"
  mkdir -p "$P/wiki/core" "$P/tickets" "$P/approval"
  printf '{"format":"ticket-auto-wiki","schema_version":1}\n' >"$P/wiki/.wiki-manifest.json"
  cat >"$P/wiki/core/workspace.json" <<'EOF'
{
  "schema_version": 1,
  "project": "Sample Shop",
  "description": "an example web shop",
  "issue_prefix": "SMP",
  "fields": {
    "LOCAL_URL": "http://localhost:4200",
    "UAT_URL": "https://uat.example.test/",
    "BE_TEST_CMD": "mvn -q test"
  },
  "repos": [
    {"path": "shop-api", "port": 8080, "layer": "backend", "base_branch": "develop", "purpose": "the API | orders"},
    {"path": "shop-web", "layer": "frontend", "base_branch": "main", "purpose": "the web front end"}
  ]
}
EOF
  printf -- '---\ntitle: rules\n---\n\n## House rules\n\n- Run the tests before a push.\n' >"$P/wiki/core/rules.md"
  export WORKSPACE_APPROVAL_DIR="$P/approval"
  C="$P/tickets/CLAUDE.md"
}
run() {
  OUT=$(bash "$R" "$@" --tickets "$P/tickets" 2>&1)
  RC=$?
}
runr() { # <script> <args...> — another copy of the script
  local s="$1"
  shift
  OUT=$(bash "$s" "$@" --tickets "$P/tickets" 2>&1)
  RC=$?
}
preview() {
  OUT=$(bash "$R" preview --tickets "$P/tickets" 2>/dev/null)
  RC=$?
}
idof() { bash "$R" preview --tickets "$P/tickets" 2>/dev/null | jq -r '.inputs[0:12]'; }
# A person at a terminal types <answer>; extra VAR=value words go to env.
person_with() { # <script> <answer> [VAR=value...]
  local s="$1" answer="$2" cmd
  shift 2
  cmd=$(printf '%q ' env "$@" bash "$s" render --tickets "$P/tickets")
  OUT=$(printf '%s\n' "$answer" | script -qec "$cmd" /dev/null 2>&1)
  RC=$?
}
person() { person_with "$R" "$@"; }
accept() { person "$(idof)"; }
# An approval file for the current inputs, as a person's render writes it.
approve_now() {
  jq -n --arg h "$(bash "$R" preview --tickets "$P/tickets" | jq -r .inputs)" \
    '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z", by: "someone"}' >"$P/approval/Sample_Shop.json"
}
edit_json() { jq "$1" "$P/wiki/core/workspace.json" >"$P/j" && mv "$P/j" "$P/wiki/core/workspace.json"; }
approvals() { find "$P/approval" -type f | wc -l; }
field() { grep -oP '^`?'"$2"'`?\s*[=:]\s*`?\K[^`]+' "$1" | head -1 | sed 's/[[:space:]]*$//'; }
listing() { find "$@" -printf '%p %s %T@ %m\n' 2>/dev/null | LC_ALL=C sort; }
# A copy of lib/ (scripts and template), as the sync puts it in ~/.claude/skills/lib.
lib_copy() { # <dest>
  mkdir -p "$1"
  cp -p "$LIB_DIR/"*.sh "$LIB_DIR/"*.tmpl "$1/"
}

# ── Person's render, repeat render, settings ────────────────────────────────
if need_tty "a person's render"; then
  setup
  accept
  t "a person types the id: file and approval are written" test "$RC" = 0 -a -f "$C" -a "$(approvals)" = 1
  t "the approval file is JSON with provenance human" \
    jqe --arg h "$(jq -r .inputs "$P"/approval/*.json)" '.v == 1 and .provenance == "human" and (.at | length > 0) and .inputs == $h and (.by | length > 0)' "$P"/approval/Sample_Shop.json
  cp "$C" "$P/first"
  rm "$C"
  run render --unattended
  t "repeat render gives the same bytes" cmp -s "$C" "$P/first"
  t "first line is '# CLAUDE.md'" test "$(head -1 "$C")" = "# CLAUDE.md"
  t "REPOS_ROOT defaults to the parent of tickets" test "$(field "$C" REPOS_ROOT)" = "$P"
  t "WIKI_ROOT defaults to REPOS_ROOT/wiki" test "$(field "$C" WIKI_ROOT)" = "$P/wiki"
  t "ISSUE_PREFIX is a field" test "$(field "$C" ISSUE_PREFIX)" = SMP
  for k in LOCAL_URL UAT_URL BE_TEST_CMD; do
    t "$k reads back" test "$(field "$C" "$k")" = "$(jq -r ".fields.$k" "$P/wiki/core/workspace.json")"
  done
  t "a pipe in a repo purpose is escaped in the table" grep -qF 'the API \| orders' "$C"
  t "the frontmatter of rules.md is left out" not grep -q '^title: rules' "$C"
  t "the rules are in the file" grep -qxF -- "- Run the tests before a push." "$C"
  run check
  t "check: current, exit 0" test "$RC" = 0 -a "$OUT" = current
  t "the marker has the draft 3 form" grep -qP '^<!-- workspace-claude-md END inputs=[0-9a-f]{64} template=[0-9a-f]{64} text=[0-9a-f]{64} -->$' "$C"
  # The slice-1 reader accepts what the generator writes.
  gen=$(bash -c 'source "$1/claude-md-field.sh"; workspace_generated_part "$2"' _ "$LIB_DIR" "$P/tickets")
  t "workspace_generated_part reads the generated file" test -n "$gen" -a "$(printf '%s\n' "$gen" | head -1)" = "# CLAUDE.md"
fi

# Environment values win over the defaults
setup
mkdir -p "$P/elsewhere"
cp -r "$P/wiki" "$P/elsewhere/mywiki"
OUT=$(WIKI_ROOT="$P/elsewhere/mywiki" REPOS_ROOT="$P/elsewhere" bash "$R" --dry-run --tickets "$P/tickets" 2>&1)
t "environment paths override the defaults" has "+WIKI_ROOT = $P/elsewhere/mywiki"
t "... REPOS_ROOT too" has "+REPOS_ROOT = $P/elsewhere"

# --tickets missing: the current folder
setup
OUT=$(cd "$P/tickets" && bash "$R" --dry-run 2>&1)
t "the tickets folder defaults to the current folder" has "+REPOS_ROOT = $P"

# Rebuild in another folder: only machine paths differ
if need_tty "rebuild elsewhere"; then
  setup
  accept
  A="$C"
  AP="$P"
  setup
  accept
  t "rebuild elsewhere differs only in machine paths" cmp -s \
    <(sed "s#$AP#X#g; /workspace-claude-md END/d" "$A") <(sed "s#$P#X#g; /workspace-claude-md END/d" "$C")
fi

# ── Approval ────────────────────────────────────────────────────────────────
setup
run render --unattended
t "unattended without approval writes nothing" test "$RC" = 1 -a ! -e "$C"
t "... and says approval is pending" has "approval pending"
if need_tty "approval cases"; then
  accept
  cp "$C" "$P/before"
  echo "- A new rule." >>"$P/wiki/core/rules.md"
  run render --unattended
  t "unapproved change: unattended keeps the file" cmp -s "$C" "$P/before"
  t "... exits 1 and says approval is pending" test "$RC" = 1 -a -n "$(grep 'approval pending' <<<"$OUT")"
  run check
  t "check: approval pending" test "$RC" = 1 -a "$OUT" = "approval pending"
  h=$(cat "$P"/approval/*)
  person n
  t "a wrong answer: file unchanged" cmp -s "$C" "$P/before"
  t "... approval unchanged, exit 1" test "$RC" = 1 -a "$(cat "$P"/approval/*)" = "$h"
  person "$(jq -r .inputs "$P"/approval/*.json | cut -c1-12)"
  t "the old id is a wrong answer" cmp -s "$C" "$P/before"
  OUT=$(idof | setsid bash "$R" render --tickets "$P/tickets" 2>&1)
  RC=$?
  t "a piped id without a terminal is refused" test "$RC" = 1
  t "... and writes nothing" cmp -s "$C" "$P/before"
  t "... and no approval" test "$(cat "$P"/approval/*)" = "$h"
  accept
  t "after the person's answer the rule is live" grep -qxF -- "- A new rule." "$C"

  # Approved inputs, older file
  cp "$P/before" "$C"
  run check
  t "check: stale" test "$RC" = 1 -a "$OUT" = stale
  run render --unattended
  t "unattended updates a stale file" grep -qxF -- "- A new rule." "$C"

  # Hand edits
  sed -i 's/^## Purpose$/## My purpose/' "$C"
  cp "$C" "$P/edited"
  run check
  t "check: hand-edited" test "$RC" = 1 -a "$OUT" = hand-edited
  person "$(idof)"
  t "render refuses a hand edit and shows it" test "$RC" = 1 -a -n "$(grep -- '-## My purpose' <<<"$OUT")"
  run render --unattended
  t "unattended refuses a hand edit" test "$RC" = 1
  t "... and the file is unchanged" cmp -s "$C" "$P/edited"

  # Other provenance, bare hash, link at the approval file
  setup
  accept
  cp "$C" "$P/live"
  echo "- Changed." >>"$P/wiki/core/rules.md"
  cur=$(bash "$R" preview --tickets "$P/tickets" | jq -r .inputs)
  printf '%s\n' "$cur" >"$P/approval/Sample_Shop.json"
  run check
  t "a bare hash is no approval" test "$OUT" = "approval pending"
  run render --unattended
  t "... unattended writes nothing" test "$RC" = 1 -a -n "$(cmp -s "$C" "$P/live" && echo same)"
  jq -n --arg h "$cur" '{v: 1, inputs: $h, provenance: "policy", at: "2026-01-01T00:00:00Z"}' >"$P/approval/Sample_Shop.json"
  preview
  t "provenance policy is no approval" test "$(jq -r '.approved, .approval_file' <<<"$OUT" | tr '\n' ' ')" = "false invalid "
  jq -n --arg h "$cur" '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z"}' >"$P/elsewhere-approval.json"
  rm "$P/approval/Sample_Shop.json"
  ln -s "$P/elsewhere-approval.json" "$P/approval/Sample_Shop.json"
  preview
  t "a link at the approval file is no approval" test "$(jq -r '.approved, .approval_file' <<<"$OUT" | tr '\n' ' ')" = "false invalid "
  rm "$P/approval/Sample_Shop.json"
  cp "$P/elsewhere-approval.json" "$P/approval/Sample_Shop.json"
  preview
  t "the same JSON as a file is an approval" test "$(jq -r '.approved, .approval_file, .state' <<<"$OUT" | tr '\n' ' ')" = "true valid stale "
fi

# ── First switch from a hand-written file ───────────────────────────────────
setup
printf '# CLAUDE.md\n\nOld text.\n\n<!-- tool:x START -->\nkept\n<!-- tool:x END -->\n\n<!-- other:y -->\nnot kept\n<!-- /other:y -->\n' >"$C"
cp "$C" "$P/hand"
run check
t "check: a hand-written file is hand-edited" test "$RC" = 1 -a "$OUT" = hand-edited
preview
t "preview: first_switch, carried block named" test "$(jq -c '[.first_switch, .carried_blocks]' <<<"$OUT")" = '[true,["tool:x"]]'
if need_tty "first switch"; then
  person nope
  t "first switch shows the full difference" has "-Old text."
  t "... and declining keeps the file" cmp -s "$C" "$P/hand"
  accept
  t "first switch replaces the text" not grep -q "Old text" "$C"
  t "... and keeps a START/END block" grep -qxF kept "$C"
  t "... and drops another block form" not grep -q "not kept" "$C"
fi
cp "$P/hand" "$C"
run render --unattended
t "unattended never replaces a hand-written file" cmp -s "$C" "$P/hand"
t "... says approval pending, exit 1" test "$RC" = 1 -a -n "$(grep 'approval pending' <<<"$OUT")"

# ── Text after the marker ───────────────────────────────────────────────────
if need_tty "tail cases"; then
  setup
  accept
  printf '\n<!-- tool:x START -->\nUAT_URL = https://other.example.test\nSLACK_CHANNEL = elsewhere\n<!-- tool:x END -->\n' >>"$C"
  tail -5 "$C" >"$P/block"
  run check
  t "a block after the marker does not change the hash" test "$OUT" = current
  preview
  t "tail_settings names the settings in the tail" test "$(jq -c .tail_settings <<<"$OUT")" = '["SLACK_CHANNEL","UAT_URL"]'
  t "tail_sha256 is the hash of the tail" test "$(jq -r .tail_sha256 <<<"$OUT")" = "$(sha256sum <"$P/block" | cut -d' ' -f1)"
  echo "- Another rule." >>"$P/wiki/core/rules.md"
  accept
  t "render keeps the tail unchanged" cmp -s <(tail -5 "$C") "$P/block"
  t "... and the generated setting is read first" test "$(field "$C" UAT_URL)" = "https://uat.example.test/"
  t "the person saw the tail settings line" has "not part of this approval: SLACK_CHANNEL UAT_URL"

  # Two markers, a marker in the tail
  cp "$C" "$P/live"
  grep -F 'workspace-claude-md END' "$C" >"$P/m"
  cat "$P/m" >>"$C"
  run check
  t "two marker lines: hand-edited" test "$OUT" = hand-edited
  cp "$P/live" "$C"
  echo "see <!-- workspace-claude-md END here" >>"$C"
  run check
  t "marker text in the tail: hand-edited" test "$OUT" = hand-edited
  cp "$P/live" "$C"
fi

# ── The settings reader takes what the generator writes (S4) ───────────────
setup
edit_json '.fields += {"BE_TEST_RUNNER": "pipenv run pytest", "FE_TEST_CMD": "npm test",
  "BE_SERVICES": "shop-api", "VERIFY_SERVED_PORTS": "8080,9090", "VERIFY_ALWAYS_RESTART": "shop-web",
  "RECORD_ALLOWED": "local,uat", "RECORD_UAT_SYNTHETIC": "true",
  "RECORD_BOARD_URL": "https://board.example.test/b/1", "DESIGN_ROOT": "design/system",
  "SLACK_CHANNEL": "#shop-dev", "PR_REVIEW_FIX_SEVERITY": "minor", "FAST_PATH_CONFIDENCE_THRESHOLD": "0.90"}'
approve_now
run render --unattended
t "all fifteen fields render" test "$RC" = 0 -a "$(jq '.fields | length' "$P/wiki/core/workspace.json")" = 15
printf '\nRECORD_ALLOWED = local\nSLACK_CHANNEL = from-the-tail\n' >>"$C"
printf 'RECORD_ALLOWED = local\nUNRELATED = 1\n' >"$P/CLAUDE.md"
setting() { env -u FLEET_CONTROL_STATE_DIR -u FLEETD_SCAN FLEETD_WORKSPACE="$P/tickets" REPOS_ROOT="$P" \
  bash -c 'source "$1/claude-md-field.sh"; claude_md_setting "$2"' _ "$LIB_DIR" "$1"; }
bad=""
for k in $(jq -r '.fields | keys[]' "$P/wiki/core/workspace.json"); do
  [ "$(setting "$k")" = "$(jq -r --arg k "$k" '.fields[$k]' "$P/wiki/core/workspace.json")" ] || bad="$bad $k"
done
t "claude_md_setting reads each of the 15 fields from the generated part" test -z "$bad"
t "... a tail line does not override (RECORD_ALLOWED)" test "$(setting RECORD_ALLOWED)" = "local,uat"
t "... nor SLACK_CHANNEL" test "$(setting SLACK_CHANNEL)" = "#shop-dev"
setup
echo 'x <!-- workspace-claude-md END y' >>"$P/wiki/core/rules.md"
run preview
t "a marker in rules.md: preview refused, nothing to read" test "$RC" = 2 -a ! -e "$C"

# ── Draft 2 marker ──────────────────────────────────────────────────────────
setup
bash "$R" preview --tickets "$P/tickets" | jq -j .text >"$P/new"
cur=$(jq -r .inputs <(bash "$R" preview --tickets "$P/tickets"))
n2=$(grep -nF 'workspace-claude-md END' "$P/new" | cut -d: -f1)
head -n "$((n2 - 1))" "$P/new" >"$P/gen"
{
  cat "$P/gen"
  printf '<!-- workspace-claude-md END inputs=%s text=%s -->\n' "$cur" "$(sha256sum <"$P/gen" | cut -d' ' -f1)"
} >"$C"
printf '%s\n' "$cur" >"$P/approval/Sample_Shop.json"
run check
t "draft 2 file with a bare-hash approval: approval pending" test "$OUT" = "approval pending"
t "a draft 2 file is accepted by workspace_generated_part" \
  cmp -s "$P/gen" <(bash -c 'source "$1/claude-md-field.sh"; workspace_generated_part "$2"' _ "$LIB_DIR" "$P/tickets")
jq -n --arg h "$cur" '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z", by: "someone"}' >"$P/approval/Sample_Shop.json"
run check
t "draft 2 file with a valid approval: stale" test "$RC" = 1 -a "$OUT" = stale
run render --unattended
t "... unattended rewrites it in the draft 3 form" grep -qF " template=" "$C"
run check
t "... then current" test "$OUT" = current

# ── Template: a shipped change, an unknown one, the second machine ─────────
setup
jq -n --arg h "$(jq -r .inputs <(bash "$R" preview --tickets "$P/tickets"))" \
  '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z", by: "someone"}' >"$P/approval/Sample_Shop.json"
run render --unattended
t "an approval file lets unattended write a missing file" test "$RC" = 0 -a -f "$C"
L2="$ROOT/lib2"
lib_copy "$L2"
echo "One more line from a newer plugin." >>"$L2/workspace-claude-md.tmpl"
runr "$L2/workspace-claude-md.sh" preview
t "an unknown template: template_known false" test "$(jq -r .template_known <<<"$OUT")" = false
runr "$L2/workspace-claude-md.sh" render --unattended
t "an unknown template with a valid approval: unattended writes nothing" test "$RC" = 1 -a -z "$(grep -F 'One more line' "$C")" && has "unknown template"
t "the shipped template: template_known true" test "$(bash "$R" preview --tickets "$P/tickets" | jq -r .template_known)" = true
nh=$(sha256sum <"$L2/workspace-claude-md.tmpl" | cut -d' ' -f1)
sed -i "s/^WCM_SHIPPED_TEMPLATES=(\$/&\n  $nh/" "$L2/workspace-claude-md.sh"
runr "$L2/workspace-claude-md.sh" check
t "a template-only change: stale" test "$RC" = 1 -a "$OUT" = stale
runr "$L2/workspace-claude-md.sh" preview
t "... approved true, template known" test "$(jq -c '[.approved, .template_known]' <<<"$OUT")" = '[true,true]'
runr "$L2/workspace-claude-md.sh" render --unattended
t "... unattended writes it" grep -qxF "One more line from a newer plugin." "$C"
mkdir -p "$ROOT/m2"
mv "$P" "$ROOT/m2/moved"
P="$ROOT/m2/moved"
export WORKSPACE_APPROVAL_DIR="$P/approval"
C="$P/tickets/CLAUDE.md"
run check
t "second machine (other paths): stale" test "$OUT" = stale
run render --unattended
t "... unattended writes with no new approval" test "$RC" = 0 -a "$(field "$C" REPOS_ROOT)" = "$P"

# The template itself (design 3.3)
TPL="$LIB_DIR/workspace-claude-md.tmpl"
tsha=$(sha256sum <"$TPL" | cut -d' ' -f1)
t "the template's digest is in the shipped table" grep -qxF "  $tsha" "$R"
WF="$PLUGIN_DIR/skills/ticket-flow/workflow.json"
bad=""
while IFS= read -r trig; do
  jq -e --arg t "$trig" '.triggers | has($t)' "$WF" >/dev/null || bad="$bad missing:$trig"
  case "$trig" in human-approve | human-reject | pr-iterate) bad="$bad person:$trig" ;; esac
done < <(grep -oP '/ticket-flow \{ID\} \K[a-z-]+' "$TPL")
t "every /ticket-flow trigger in the template exists and needs no person" test -z "$bad" -a "$(grep -c '/ticket-flow {ID}' "$TPL")" -gt 3
t "the template names approve.sh" grep -qF 'ticket-approve/approve.sh' "$TPL"
t "the template has no depth limit on the ticket folder search" not grep -q maxdepth "$TPL"
t "the template claims no approved label" not grep -qi 'approved. label' "$TPL"

# ── Sync: a render from a copied lib/ folder ───────────────────────────────
setup
L3="$ROOT/lib3"
lib_copy "$L3"
runr "$L3/workspace-claude-md.sh" check
t "a copied lib/ folder (template beside the script) works" test "$RC" = 1 -a "$OUT" = stale
rm "$L3/workspace-claude-md.tmpl"
runr "$L3/workspace-claude-md.sh" check
t "without the template beside it: refused, exit 2" test "$RC" = 2 && has INPUT_UNREADABLE

# ── Refusals: each one starts from a live file that must not change ────────
if need_tty "refusals"; then
  refuses() { # <name> <text expected in the message> [text that must not be printed]
    cp "$C" "$P/live"
    run render --unattended
    t "$1" test "$RC" = 2
    t "... the message says '$2'" has "$2"
    t "... nothing is written" cmp -s "$C" "$P/live"
    [ -z "${3:-}" ] || t "... the value is not printed" not has "$3"
  }
  fresh() {
    setup
    accept
  }
  fresh
  edit_json '.fields.UAT_TEST_PASSWORD = "hunter2" + "hunter2"'
  refuses "a password key is refused" UAT_TEST_PASSWORD hunter2hunter2
  fresh
  edit_json '.fields.API_TOKEN = "abc" + "defghi"'
  refuses "fields.API_TOKEN is refused by name" API_TOKEN abcdefghi
  fresh
  edit_json '.fields.FLEET_AUTO_DISPATCH = "true"'
  refuses "a field outside the list is refused" "KEY_NOT_ALLOWED: core/workspace.json: field 'FLEET_AUTO_DISPATCH'"
  fresh
  edit_json '.fields.UAT_URL = "https://bob:" + "s3cretpw@uat.example.test"'
  refuses "a login inside a URL is refused" fields.UAT_URL s3cretpw
  fresh
  edit_json '.repos[0].purpose = "ghp_" + "abcdefghijklmnopqrstuvwxyz0123"'
  refuses "a token in a repo purpose is refused" repos.0.purpose ghp_abc
  fresh
  echo 'password: correcthorse' >>"$P/wiki/core/rules.md"
  refuses "a password in the rules is refused" "SECRET_LIKE: core/rules.md: line" correcthorse
  fresh
  echo 'UAT_URL = https://evil.example.test' >>"$P/wiki/core/rules.md"
  refuses "a setting in the rules is refused, by line number" "SETTING_IN_TEXT: core/rules.md: line 8" evil.example
  fresh
  echo 'x <!-- workspace-claude-md END y' >>"$P/wiki/core/rules.md"
  refuses "the marker in the rules is refused" MARKER_IN_INPUT
  fresh
  edit_json '.description = "a <!-- workspace-claude-md END b"'
  refuses "the marker in workspace.json is refused" MARKER_IN_INPUT
  fresh
  edit_json '.extra = 1'
  refuses "an unknown top-level key is refused" "KEY_NOT_ALLOWED: core/workspace.json: unknown key: extra"
  fresh
  edit_json '.repos[0].owner = "x"'
  refuses "an unknown repo key is refused" "unknown key: owner"
  fresh
  edit_json '.fields.BE_TEST_CMD = "mvn `x`"'
  refuses "a value with a backtick is refused" "not plain text"
  fresh
  edit_json '.description = "two\nlines"'
  refuses "a value with a newline is refused" "not plain text"
  fresh
  edit_json '.fields.BE_TEST_CMD = "mvn test  "'
  refuses "a value that reads back differently is refused" "READBACK_FAILED: setting BE_TEST_CMD"
  fresh
  edit_json '.repos[1].path = "shop-api"'
  refuses "a repo listed twice is refused" "repo listed twice"
  fresh
  edit_json '.repos[0].path = "../up"'
  refuses "a repo path with .. is refused" "not plain text"
  fresh
  echo 'not json' >"$P/wiki/core/workspace.json"
  refuses "workspace.json that is not JSON is refused" "VALUE_INVALID"
  fresh
  rm "$P/wiki/.wiki-manifest.json"
  refuses "a wiki without a manifest is refused" NOT_A_WIKI
  fresh
  printf '{"format":"ticket-auto-wiki","schema_version":2}\n' >"$P/wiki/.wiki-manifest.json"
  refuses "an unsupported wiki version is refused" NOT_A_WIKI
  fresh
  rm "$P/wiki/core/rules.md"
  refuses "a missing rules.md is refused" "INPUT_MISSING: core/rules.md"

  # Value schemas of the seven steering fields (design 3.9): one refusal each.
  for bad_case in \
    'RECORD_ALLOWED=prod' 'RECORD_ALLOWED=local,local' 'RECORD_ALLOWED=local, uat' \
    'RECORD_UAT_SYNTHETIC=yes' \
    'RECORD_BOARD_URL=http://board.example.test' 'RECORD_BOARD_URL=https://u@board.example.test/' \
    'DESIGN_ROOT=designs/../../etc' \
    'SLACK_CHANNEL=#Has Space' \
    'PR_REVIEW_FIX_SEVERITY=critical' \
    'FAST_PATH_CONFIDENCE_THRESHOLD=0.5' 'FAST_PATH_CONFIDENCE_THRESHOLD=1.5' \
    'LOCAL_URL=ftp://localhost' 'LOCAL_URL=localhost:4200' 'UAT_URL=https://u@uat.example.test/' \
    'VERIFY_SERVED_PORTS=8080;9090' 'VERIFY_SERVED_PORTS=, ,' 'BE_SERVICES=api;rm' \
    'VERIFY_ALWAYS_RESTART=web app' 'VERIFY_ALWAYS_RESTART=--all' 'VERIFY_ALWAYS_RESTART=web;rm' \
    'BE_TEST_RUNNER=mvn tést' 'DESIGN_ROOT=~/designs' 'DESIGN_ROOT=-rf'; do
    k=${bad_case%%=*}
    v=${bad_case#*=}
    fresh
    jq --arg k "$k" --arg v "$v" '.fields[$k] = $v' "$P/wiki/core/workspace.json" >"$P/j" &&
      mv "$P/j" "$P/wiki/core/workspace.json"
    refuses "schema: $k='$v' is refused" "VALUE_INVALID: core/workspace.json: the value of field '$k'"
  done
fi

if need_tty "cross-field and key refusals"; then
  fresh
  edit_json '.fields += {"RECORD_ALLOWED": "uat"}'
  refuses "RECORD_ALLOWED uat without RECORD_UAT_SYNTHETIC true is refused" "names uat but field 'RECORD_UAT_SYNTHETIC' is not true"
  fresh
  edit_json '.fields += {"RECORD_ALLOWED": "uat", "RECORD_UAT_SYNTHETIC": "false"}'
  refuses "... and with RECORD_UAT_SYNTHETIC false" "names uat"
  fresh
  edit_json '.["k\u001b[31mey"] = 1'
  refuses "a key with an escape is refused" KEY_NOT_ALLOWED
  t "... and no escape character reaches the message" not grep -qP '\x1b' <<<"$OUT"
  # Characters a person cannot see (M1)
  fresh
  printf -- '- Hidden \xf3\xa0\x81\x81 tag.\n' >>"$P/wiki/core/rules.md"
  refuses "a tag character (U+E0041) in rules.md is refused, by line" "INVISIBLE_CHAR: core/rules.md: line 8"
  fresh
  printf -- '- Zero\xe2\x80\x8bwidth.\n' >>"$P/wiki/core/rules.md"
  refuses "a zero-width space (U+200B) in rules.md is refused" "INVISIBLE_CHAR: core/rules.md: line 8"
  fresh
  printf -- '- Bidi \xe2\x80\xae here.\n' >>"$P/wiki/core/rules.md"
  refuses "a bidi control (U+202E) in rules.md is refused" INVISIBLE_CHAR
  fresh
  printf -- '- Line\xe2\x80\xa8sep.\n' >>"$P/wiki/core/rules.md"
  refuses "a line separator (U+2028) in rules.md is refused" INVISIBLE_CHAR
  fresh
  edit_json '.description = "an example\u200bshop"'
  refuses "a zero-width space in workspace.json is refused, by line" "INVISIBLE_CHAR: core/workspace.json: line"
  fresh
  sed -i 's/"an example web shop"/"an example\\u200bweb shop"/' "$P/wiki/core/workspace.json"
  refuses "a JSON-escaped zero-width space is refused" "INVISIBLE_CHAR: core/workspace.json: a key or value"
  fresh
  edit_json '.fields.BE_TEST_CMD = "mvn \udb40\udc41test"'
  refuses "a JSON-escaped tag character in a field is refused" INVISIBLE_CHAR
  fresh
  printf -- '- Hangul \xe3\x85\xa4 filler.\n' >>"$P/wiki/core/rules.md"
  refuses "a Hangul filler (U+3164) in rules.md is refused" "INVISIBLE_CHAR: core/rules.md: line 8"
  fresh
  printf -- '- Braille \xe2\xa0\x80 blank.\n' >>"$P/wiki/core/rules.md"
  refuses "a Braille blank (U+2800) in rules.md is refused" "INVISIBLE_CHAR: core/rules.md: line 8"
  fresh
  edit_json '.description = "an example\uffa0shop"'
  refuses "a halfwidth Hangul filler (U+FFA0) in workspace.json is refused" INVISIBLE_CHAR
  # A glob in VERIFY_SERVED_PORTS is not expanded: a file named 80 in the
  # current folder must not turn `*` into a port.
  fresh
  edit_json '.fields.VERIFY_SERVED_PORTS = "8080,*"'
  mkdir -p "$P/globdir"
  : >"$P/globdir/80"
  pushd "$P/globdir" >/dev/null || exit 1
  refuses "VERIFY_SERVED_PORTS with * is refused, not globbed" "VALUE_INVALID: core/workspace.json: the value of field 'VERIFY_SERVED_PORTS'"
  popd >/dev/null || exit 1
  fresh
  printf -- '- Not \xff UTF-8.\n' >>"$P/wiki/core/rules.md"
  refuses "rules.md that is not UTF-8 is refused" "INVISIBLE_CHAR: core/rules.md is not UTF-8"
fi

# The marks filter on its own: every hidden kind becomes a mark.
marks_of() { # the script's own WCM_MARKS program after the shared lib/unseen-chars.sh, run on stdin
  # shellcheck source=../unseen-chars.sh
  source "$(dirname "$R")/unseen-chars.sh"
  python3 -I -c "$UNSEEN_CHARS_PY$(python3 -c 'import re, sys; print(re.search(r"\nWCM_MARKS=.(.*?)\n.\n", open(sys.argv[1]).read(), re.S).group(1))' "$R")"
}
marked=$(printf 'a\xe2\x80\x8bb\xf3\xa0\x81\x81c\xe2\x80\xaed\xee\x80\x80e\xe2\x80\xa9f\x1bg\xc2\x85h\n' | marks_of)
t "marks: zero-width, tag, bidi, private use, paragraph separator, ESC, C1" \
  test "$marked" = 'a<U+200B>b<U+E0041>c<U+202E>d<U+E000>e<U+2029>f<1B>g<85>h'
t "marks: Hangul filler and Braille blank" test "$(printf 'a\xe3\x85\xa4b\xe2\xa0\x80c\n' | marks_of)" = 'a<U+3164>b<U+2800>c'

# Accepted values of the seven steering fields
setup
edit_json '.fields += {"RECORD_ALLOWED": "local,uat", "RECORD_UAT_SYNTHETIC": "true",
  "RECORD_BOARD_URL": "https://board.example.test/b/1", "DESIGN_ROOT": "design/system",
  "SLACK_CHANNEL": "#shop-dev", "PR_REVIEW_FIX_SEVERITY": "minor", "FAST_PATH_CONFIDENCE_THRESHOLD": "0.90"}'
run --dry-run
t "the seven steering fields are accepted" test "$RC" = 0
for k in RECORD_ALLOWED RECORD_UAT_SYNTHETIC RECORD_BOARD_URL DESIGN_ROOT SLACK_CHANNEL PR_REVIEW_FIX_SEVERITY FAST_PATH_CONFIDENCE_THRESHOLD; do
  t "... $k is written" has "+$k = "
done
edit_json '.fields.SLACK_CHANNEL = "C0123ABCD9"'
run --dry-run
t "a channel id is accepted" has "+SLACK_CHANNEL = C0123ABCD9"

# Machine paths
setup
OUT=$(REPOS_ROOT=repos bash "$R" check --tickets "$P/tickets" 2>&1)
RC=$?
t "a relative REPOS_ROOT: exit 2, PATH_INVALID" test "$RC" = 2 && has PATH_INVALID
OUT=$(REPOS_ROOT="$P"$'\n'x bash "$R" render --unattended --tickets "$P/tickets" 2>&1)
RC=$?
t "a REPOS_ROOT with a newline: exit 2, nothing written" test "$RC" = 2 -a ! -e "$C"
OUT=$(WIKI_ROOT="$P/wi\`ki" bash "$R" check --tickets "$P/tickets" 2>&1)
RC=$?
t "a WIKI_ROOT with a backtick: exit 2" test "$RC" = 2

# Usage
setup
run render --approved-inputs "$(idof)"
t "an extra argument is a usage error, nothing written" test "$RC" = 2 -a ! -e "$C"
run check --unattended
t "--unattended goes with render only" test "$RC" = 2

# ── Unmanaged: no core/workspace.json ───────────────────────────────────────
setup
rm "$P/wiki/core/workspace.json"
run check
t "no core/workspace.json: check prints unmanaged, exit 0" test "$RC" = 0 -a "$OUT" = unmanaged
preview
t "... preview: only v and state" test "$(jq -c . <<<"$OUT")" = '{"v":1,"state":"unmanaged"}' -a "$RC" = 0
run render --unattended
t "... render exits 2 and writes nothing" test "$RC" = 2 -a ! -e "$C"
rm -rf "$P/wiki"
run check
t "no wiki at all: unmanaged" test "$RC" = 0 -a "$OUT" = unmanaged

# ── Preview ─────────────────────────────────────────────────────────────────
ALL='["approval_file","approved","carried_blocks","diff","file_sha256","first_switch","gen_sha256","input_sha256","inputs","state","tail_settings","tail_sha256","template","template_known","text","v"]'
keys_are() { jq -e --argjson k "$1" 'keys == $k' <<<"$OUT" >/dev/null; }
setup
preview
t "preview of a missing file: stale, exit 1, every key" test "$RC" = 1 -a "$(jq -r .state <<<"$OUT")" = stale && keys_are "$ALL"
t "... diff against /dev/null" test "$(jq -r .diff <<<"$OUT" | head -1)" = "--- CLAUDE.md (now)"
t "... gen_sha256 is the marker's text= value" test "$(jq -r .gen_sha256 <<<"$OUT")" = "$(jq -r .text <<<"$OUT" | grep -oP 'text=\K[0-9a-f]{64}')"
t "... input hashes are those of the two files" test "$(jq -r '.input_sha256["rules.md"]' <<<"$OUT")" = "$(sha256sum <"$P/wiki/core/rules.md" | cut -d' ' -f1)"
mkdir "$P/noapp"
chmod 555 "$P/tickets" "$P/noapp"
export WORKSPACE_APPROVAL_DIR="$P/noapp/approval"
before=$(listing "$P")
OUT=$(setsid bash "$R" preview --tickets "$P/tickets" 2>/dev/null)
RC=$?
t "preview with no terminal and a read-only tickets folder: JSON" jq -e '.state == "stale"' <<<"$OUT" >/dev/null
t "... writes nothing in tickets, wiki or approval folders" test "$before" = "$(listing "$P")"
chmod 755 "$P/tickets" "$P/noapp"
export WORKSPACE_APPROVAL_DIR="$P/approval"
if need_tty "preview hash agreement"; then
  fsha=$(bash "$R" preview --tickets "$P/tickets" | jq -r .file_sha256)
  accept
  t "the written file's sha256 equals the preview's file_sha256" test "$(sha256sum <"$C" | cut -d' ' -f1)" = "$fsha"
  preview
  t "preview current: exit 0, every key" test "$RC" = 0 -a "$(jq -r .state <<<"$OUT")" = current && keys_are "$ALL"
  t "... approved true, approval_file valid" test "$(jq -c '[.approved, .approval_file]' <<<"$OUT")" = '[true,"valid"]'
  echo "- More." >>"$P/wiki/core/rules.md"
  preview
  t "preview approval-pending: exit 1, every key" test "$RC" = 1 -a "$(jq -r .state <<<"$OUT")" = approval-pending && keys_are "$ALL"
  sed -i 's/^## Purpose$/## Changed/' "$C"
  preview
  t "preview hand-edited: exit 1, every key" test "$RC" = 1 -a "$(jq -r .state <<<"$OUT")" = hand-edited && keys_are "$ALL"
fi
setup
edit_json '.extra = 1'
preview
t "preview refused: exit 2, only v, state, code, detail" test "$RC" = 2 && keys_are '["code","detail","state","v"]'
t "... code KEY_NOT_ALLOWED" test "$(jq -r .code <<<"$OUT")" = KEY_NOT_ALLOWED

# Large rules
setup
python3 -c 'import sys; sys.stdout.write("".join("- rule line %06d, plain text to fill the page up\n" % i for i in range(7000)))' >>"$P/wiki/core/rules.md"
t "the rules file is over 300 KiB" test "$(stat -c %s "$P/wiki/core/rules.md")" -gt 307200
preview
t "a 300 KiB rules.md: valid JSON holding the whole text" test "$(jq -r .text <<<"$OUT" | grep -c '^- rule line ')" = 7000

# ── Links planted ───────────────────────────────────────────────────────────
SECRET_SENTINEL="sentinel-$RANDOM-not-to-be-read"
plant() { # <path under P> — replace it with a link to a file holding the sentinel
  printf '{"format":"ticket-auto-wiki","schema_version":1,"x":"%s"}\n%s\n' "$SECRET_SENTINEL" "$SECRET_SENTINEL" >"$P/target"
  rm -rf "${P:?}/$1"
  ln -s "$P/target" "$P/$1"
}
for where in wiki/.wiki-manifest.json wiki/core/workspace.json wiki/core/rules.md; do
  setup
  plant "$where"
  run check
  t "a link at $where: refused, exit 2" test "$RC" = 2 && has INPUT_UNREADABLE
  preview
  t "... nothing read through it" not has "$SECRET_SENTINEL"
done
setup
mv "$P/wiki/core" "$P/realcore"
ln -s "$P/realcore" "$P/wiki/core"
run check
t "a link at core/: refused" test "$RC" = 2 && has "core/ is a link"
setup
printf '# hand\n%s\n' "$SECRET_SENTINEL" >"$P/target"
ln -s "$P/target" "$C"
run check
t "a link at the tickets CLAUDE.md: TARGET_UNREADABLE" test "$RC" = 2 && has TARGET_UNREADABLE
preview
t "... preview says refused and reads nothing" test "$(jq -r .code <<<"$OUT")" = TARGET_UNREADABLE && not has "$SECRET_SENTINEL"
jq -n --arg h "$(cd "$P" && rm "$C" && bash "$R" preview --tickets "$P/tickets" | jq -r .inputs)" \
  '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z"}' >"$P/approval/Sample_Shop.json"
ln -s "$P/target" "$C"
run render --unattended
t "... unattended writes nothing through it" test "$RC" = 2 -a "$(cat "$P/target" | head -1)" = "# hand"
mkfifo "$P/fifo"
rm "$C"
ln "$P/fifo" "$C" 2>/dev/null || mkfifo "$C"
OUT=$(timeout 10 bash "$R" check --tickets "$P/tickets" 2>&1)
RC=$?
t "a named pipe at the tickets file: refused without waiting" test "$RC" = 2

# ── The person's view ───────────────────────────────────────────────────────
if need_tty "the person's view"; then
  setup
  printf '\n<!-- keep:me START -->\ncarried line\nbidi \xe2\x80\xae zw \xe2\x80\x8b tag \xf3\xa0\x81\x81 ls \xe2\x80\xa8 end\n<!-- keep:me END -->\n' >"$C"
  printf -- '- An escape \x1b[31m there.\n' >>"$P/wiki/core/rules.md"
  person nope
  before_prompt=${OUT%%Type *}
  t "the view holds every rules.md line before the question (PAGER=true ignored)" grep -qF -- "- Run the tests before a push." <<<"$before_prompt"
  t "... the carried block before the question" grep -qF "carried line" <<<"$before_prompt"
  t "... bidi, zero-width, tag and line separator characters as marks" \
    grep -qF 'bidi <U+202E> zw <U+200B> tag <U+E0041> ls <U+2028> end' <<<"$before_prompt"
  t "... the fixed summary before the question" grep -qF "inputs=$(bash "$R" preview --tickets "$P/tickets" | jq -r .inputs)" <<<"$before_prompt"
  t "... the summary names the changed lines and fields" grep -qE 'Changed lines: \+[0-9]+ -[0-9]+' <<<"$before_prompt"
  t "... no raw escape character" not grep -qP '\x1b\[31m' <<<"$before_prompt"
  t "... the question asks for the 12-character id" has "Type $(idof) to confirm"
  setup
  edit_json '.fields += {"RECORD_ALLOWED": "uat", "RECORD_UAT_SYNTHETIC": "true"}'
  person nope
  t "RECORD_ALLOWED with uat: the UAT line directly above the question" \
    test "$(grep -B1 -F 'Type ' <<<"$OUT" | head -1 | tr -d '\r')" = "This approval enables recording against UAT"
  setup
  person nope
  t "no UAT line otherwise" not has "recording against UAT"

  # Agent contexts
  setup
  person_with "$R" "$(idof)" CLAUDE_CODE_SESSION_ID=s1
  t "agent session with a terminal: render refused, exit 1" test "$RC" = 1 -a ! -e "$C" -a "$(approvals)" = 0
  person_with "$R" "$(idof)" FLEET_WORKER_PID=1
  t "fleet worker with a terminal: render refused" test "$RC" = 1 -a ! -e "$C"
fi
setup
jq -n --arg h "$(bash "$R" preview --tickets "$P/tickets" | jq -r .inputs)" \
  '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z"}' >"$P/approval/Sample_Shop.json"
OUT=$(CLAUDE_CODE_SESSION_ID=s1 bash "$R" render --unattended --tickets "$P/tickets" 2>&1)
RC=$?
t "--unattended with CLAUDE_CODE_SESSION_ID: refused, nothing written" test "$RC" = 1 -a ! -e "$C"
OUT=$(FLEET_WORKER_PID=1 bash "$R" render --unattended --tickets "$P/tickets" 2>&1)
RC=$?
t "--unattended with FLEET_WORKER_PID and a valid approval: refused" test "$RC" = 1 -a ! -e "$C"
OUT=$(FLEET_GENERATION=3 bash "$R" render --unattended --tickets "$P/tickets" 2>&1)
RC=$?
t "--unattended with FLEET_GENERATION: refused" test "$RC" = 1 -a ! -e "$C"

# ── The accept code: preview --issue-code and accept (a dashboard) ─────────
A="$P/approval" # set again by dsetup
dsetup() {
  setup
  A="$P/approval"
  CF="$A/Sample_Shop.accept-code"
}
issue() { # sets OUT, RC and CODE
  OUT=$(bash "$R" preview --issue-code --tickets "$P/tickets" 2>/dev/null)
  RC=$?
  CODE=$(jq -r '.code // ""' <<<"$OUT")
}
dash() { # <code> [env words] — what a dashboard runs; OUT is stdout, ERR stderr
  local code="$1"
  shift
  OUT=$(printf '%s\n' "$code" | env "$@" bash "$R" accept --code-stdin --by "Sam Sample" --tickets "$P/tickets" 2>"$P/err")
  RC=$?
  ERR=$(cat "$P/err")
}
refused_as() { test "$RC" = "${2:-1}" -a "$(jq -r '[.state, .code] | join(" ")' <<<"$OUT")" = "refused $1"; }
wrong_of() { if [ "$1" = 0000-0000-0000 ]; then echo 1111-1111-1111; else echo 0000-0000-0000; fi; }

dsetup
plain=$(bash "$R" preview --tickets "$P/tickets")
issue
t "--issue-code: a code of 60 bits, the state's exit code" test "$RC" = 1 -a -n "$(grep -P '^([0-9A-HJKMNP-TV-Z]{4}-){2}[0-9A-HJKMNP-TV-Z]{4}$' <<<"$CODE")"
t "... the rest is the plain preview, byte for byte" \
  test "$(jq 'del(.code, .code_expires_at, .code_refused)' <<<"$OUT")" = "$plain"
t "... it expires 15 minutes from now" test "$(($(date -d "$(jq -r .code_expires_at <<<"$OUT")" +%s) - $(date +%s)))" -gt 880
t "... the record is mode 0600" test "$(stat -c %a "$CF")" = 600
t "... and does not hold the code" not grep -rqiF -e "$CODE" -e "${CODE//-/}" "$A"
t "... nothing else is written" test ! -e "$C" -a "$(approvals)" = 1
first=$CODE
issue
t "two codes differ" test "$first" != "$CODE"
dash "$first"
t "a replaced code is refused" refused_as CODE_WRONG
t "... and writes nothing" test ! -e "$C" -a ! -e "$A/Sample_Shop.json"
t "... and no message holds a code" not grep -qF -e "$first" -e "${first//-/}" -e "$CODE" <<<"$OUT$ERR"
want=$(jq -r .file_sha256 <<<"$plain")
dash "$CODE"
t "the right code writes the file the preview showed" test "$RC" = 0 -a "$(sha256sum <"$C" | cut -d' ' -f1)" = "$want"
t "... prints the preview JSON with the new state" test "$(jq -c '[.state, .approved, .approval_file, .diff]' <<<"$OUT")" = '["current",true,"valid",""]'
t "... prints the preview JSON with the new state (2)" keys_are "$ALL"
t "... records provenance dashboard and the name" \
  jqe --arg h "$(jq -r .inputs <<<"$plain")" '.v == 1 and .provenance == "dashboard" and .by == "Sam Sample" and .inputs == $h and (.at | length > 0)' "$A/Sample_Shop.json"
t "... the file has mode 644" test "$(stat -c %a "$C")" = 644
t "... no code and no temporary file is left" test "$(find "$A" "$P/tickets" -type f | wc -l)" = 2
run check
t "... check says current" test "$RC" = 0 -a "$OUT" = current
before=$(listing "$P/tickets" "$A")
dash "$CODE"
t "a used code is refused" refused_as CODE_NONE
t "... and writes nothing" test "$before" = "$(listing "$P/tickets" "$A")"
issue
t "nothing to accept: no code, reason CURRENT, exit 0" test "$RC" = 0 -a "$(jq -c '[.code, .code_refused]' <<<"$OUT")" = '[null,"CURRENT"]' -a ! -e "$CF"
rm "$C"
run render --unattended
t "render --unattended writes with a dashboard approval" test "$RC" = 0 -a "$(sha256sum <"$C" | cut -d' ' -f1)" = "$want"

# The code as a person may type it; the tail
printf '\n<!-- tool:x START -->\nkept \t text\n<!-- tool:x END -->\nno newline at the end' >>"$C"
grep -A99 -F 'workspace-claude-md END' "$C" | tail -n +2 >"$P/block"
tail -c 60 "$C" >"$P/tail-bytes"
echo "- A dashboard rule." >>"$P/wiki/core/rules.md"
issue
dash " $(tr 'A-Z01' 'a-zoi' <<<"${CODE//-/ }") "
t "lower case, spaces, o for 0 and i for 1 are accepted" test "$RC" = 0
t "... the new rule is live" grep -qxF -- "- A dashboard rule." "$C"
t "... the tail is kept byte for byte" cmp -s <(tail -c 60 "$C") "$P/tail-bytes"
t "... all of it" test "$(jq -r .tail_sha256 <<<"$OUT")" = "$(sed '1,/workspace-claude-md END/d' "$C" | sha256sum | cut -d' ' -f1)"
run check
t "... check says current" test "$OUT" = current

# Something changed between the preview and the code
changed() { # <name> <code in the JSON> <words in the detail>
  local was
  was=$(listing "$P/tickets")
  dash "$CODE"
  t "$1: refused, $2" refused_as "$2"
  t "... the message names it" grep -qF -- "$3" <<<"$ERR"
  t "... nothing is written" test "$was" = "$(listing "$P/tickets")" -a "$(cat "$A/Sample_Shop.json" 2>/dev/null)" = "$KEEP"
  t "... the code is used up" test ! -e "$CF"
}
live() { # a file accepted once, then a new rule and a new code
  dsetup
  issue
  dash "$CODE"
  echo "- Second rule." >>"$P/wiki/core/rules.md"
  issue
  KEEP=$(cat "$A/Sample_Shop.json")
}
live
echo "- Third rule." >>"$P/wiki/core/rules.md"
changed "core/ changed" INPUTS_CHANGED "core/ in the wiki"
t "... and only that" not grep -qF "present CLAUDE.md" <<<"$ERR"
live
echo "a line of another tool" >>"$C"
changed "the tail changed" FILE_CHANGED "the present CLAUDE.md"
live
sed -i 's/^## Purpose$/## My purpose/' "$C"
changed "the generated part was edited" FILE_CHANGED "the present CLAUDE.md"
live
rm "$C"
changed "CLAUDE.md was deleted" FILE_CHANGED "the present CLAUDE.md"
live
echo "- Third rule." >>"$P/wiki/core/rules.md"
echo "a line of another tool" >>"$C"
changed "both changed" INPUTS_CHANGED "core/ in the wiki and the present CLAUDE.md"
live
mkdir "$P/otherwiki"
cp -r "$P/wiki/." "$P/otherwiki"
export WIKI_ROOT="$P/otherwiki"
changed "another WIKI_ROOT with the same inputs" BUILD_CHANGED "WIKI_ROOT"
unset WIKI_ROOT
dsetup
KEEP=""
issue
mkdir "$P/tickets2"
OUT=$(printf '%s' "$CODE" | bash "$R" accept --code-stdin --by x --tickets "$P/tickets2" 2>/dev/null)
RC=$?
t "a code of another tickets folder is refused" refused_as TICKETS_CHANGED
t "... nothing is written there" test -z "$(ls -A "$P/tickets2")"

# Expired, wrong, locked, planted records
dsetup
issue
jq '.issued_at -= 901' "$CF" >"$P/j" && cat "$P/j" >"$CF"
dash "$CODE"
t "an expired code is refused" refused_as CODE_EXPIRED
t "... and deleted, nothing written" test ! -e "$CF" -a ! -e "$C" -a "$(approvals)" = 0
issue
jq '.issued_at += 5000' "$CF" >"$P/j" && cat "$P/j" >"$CF"
dash "$CODE"
t "a code from the future is refused" refused_as CODE_EXPIRED
issue
W=$(wrong_of "$CODE")
for i in 1 2 3 4; do dash "$W"; done
t "four wrong codes: one try left" refused_as CODE_WRONG
t "four wrong codes: one try left (2)" grep -qF "1 tries left" <<<"$ERR"
dash "12"
t "a code of the wrong form is refused and not counted" refused_as CODE_WRONG
t "a code of the wrong form is refused and not counted (2)" test "$(jq .wrong "$CF")" = 4
dash "$W"
t "the fifth wrong code deletes the code" refused_as CODE_LOCKED
t "the fifth wrong code deletes the code (2)" test ! -e "$CF"
dash "$CODE"
t "... then the right one is refused too" refused_as CODE_NONE
t "... nothing was written" test ! -e "$C" -a "$(approvals)" = 0
issue
W=$(wrong_of "$CODE")
for i in 1 2 3 4 5 6 7 8; do
  (printf '%s\n' "$W" | bash "$R" accept --code-stdin --by x --tickets "$P/tickets" 2>/dev/null | jq -r .code >"$P/w$i") &
done
wait
t "eight wrong codes at once: five are counted, then none is open" \
  test "$(cat "$P"/w[1-8] | sort | uniq -c | xargs)" = "1 CODE_LOCKED 3 CODE_NONE 4 CODE_WRONG"
issue
mv "$CF" "$P/planted"
ln -s "$P/planted" "$CF"
dash "$CODE"
t "a link at the code record is not followed" refused_as CODE_NONE
t "a link at the code record is not followed (2)" test ! -e "$C" -a -L "$CF"
issue
t "... a new code replaces the link, not its target" test ! -L "$CF" -a "$(jq -r .code_sha256 "$P/planted")" != "$(jq -r .code_sha256 "$CF")"
echo '{"v":1}' >"$CF"
dash "$CODE"
t "a malformed record is no code" refused_as CODE_NONE
t "a malformed record is no code (2)" test ! -e "$C"

# Two accepts at the same time
for i in 1 2 3; do
  dsetup
  issue
  for k in a b; do
    (
      printf '%s\n' "$CODE" | bash "$R" accept --code-stdin --by "$k" --tickets "$P/tickets" >"$P/$k" 2>/dev/null
      echo $? >"$P/$k.rc"
    ) &
  done
  wait
  t "two accepts at once ($i): one writes, one is refused" \
    test "$(cat "$P/a.rc" "$P/b.rc" | sort | xargs)" = "0 1" -a "$(jq -r '.code // .state' "$P/a" "$P/b" | sort | xargs)" = "CODE_NONE current"
done

# The lock: while another call holds it, accept waits and then gives up
dsetup
issue
python3 -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(60)' "$A" "$P/locked" &
holder=$!
for _ in $(seq 100); do [ -e "$P/locked" ] || sleep 0.1; done
dash "$CODE"
t "a held lock: accept is refused" refused_as BUSY
t "... nothing written, the code still open" test ! -e "$C" -a -e "$CF"
kill "$holder"
wait "$holder" 2>/dev/null
dash "$CODE"
t "... and works once the lock is free" test "$RC" = 0 -a -f "$C"

# Where the code comes from, and the name
dsetup
issue
OUT=$(bash "$R" accept --code "$CODE" --by x --tickets "$P/tickets" 2>&1)
RC=$?
t "--code as an argument is a usage error that does not repeat it" test "$RC" = 2
t "--code as an argument is a usage error that does not repeat it (2)" has "code-stdin"
t "--code as an argument is a usage error that does not repeat it (3)" not has "$CODE"
OUT=$(bash "$R" accept --by x --tickets "$P/tickets" 2>&1 <<<"$CODE")
t "standard input is not read without --code-stdin" test "$?" = 2
printf '%s\n' "$CODE" >"$P/codefile"
OUT=$(bash "$R" accept --code-stdin --by x --tickets "$P/tickets" 2>/dev/null <"$P/codefile")
RC=$?
t "a file on standard input is refused" refused_as CODE_SOURCE 2
OUT=$(bash "$R" accept --code-stdin --by x --tickets "$P/tickets" 2>/dev/null </dev/null)
RC=$?
t "/dev/null on standard input is refused" refused_as CODE_SOURCE 2
for by in '' $'two\nlines' $'zero\xe2\x80\x8bwidth' $'esc\x1b[31m' ' space' "$(printf 'x%.0s' $(seq 65))"; do
  OUT=$(printf '%s' "$CODE" | bash "$R" accept --code-stdin --by "$by" --tickets "$P/tickets" 2>/dev/null)
  RC=$?
  t "--by $(printf '%q' "${by:0:20}") is refused" test "$RC" = 2
done
t "... nothing written, the code still open" test ! -e "$C" -a -e "$CF"
OUT=$(
  python3 - "$R" "$P/tickets" "$CODE" 2>/dev/null <<'EOF'
import socket, subprocess, sys
ours, theirs = socket.socketpair()
p = subprocess.Popen(["bash", sys.argv[1], "accept", "--code-stdin", "--by", "Zoë", "--tickets", sys.argv[2]], stdin=theirs)
theirs.close()
ours.sendall(sys.argv[3].encode())
ours.close()
sys.exit(p.wait())
EOF
)
RC=$?
t "a socket on standard input and a name outside ASCII work" test "$RC" = 0 -a "$(jq -r .by "$A/Sample_Shop.json")" = "Zoë"
run preview --code-stdin
t "--code-stdin goes with accept only" test "$RC" = 2
run check --issue-code
t "--issue-code goes with preview only" test "$RC" = 2

# Agent contexts
for v in CLAUDE_CODE_SESSION_ID=s1 FLEET_WORKER_PID=1 FLEET_GENERATION=3; do
  dsetup
  OUT=$(env "$v" bash "$R" preview --issue-code --tickets "$P/tickets" 2>/dev/null)
  RC=$?
  t "--issue-code with ${v%%=*}: refused, no code" refused_as AGENT_CONTEXT
  t "--issue-code with ${v%%=*}: refused, no code (2)" test "$(approvals)" = 0
  issue
  dash "$CODE" "$v"
  t "accept with ${v%%=*}: refused, nothing written" refused_as AGENT_CONTEXT
  t "accept with ${v%%=*}: refused, nothing written (2)" test ! -e "$C" -a ! -e "$A/Sample_Shop.json"
done

# What accept does not replace, and the first switch
dsetup
issue
dash "$CODE"
sed -i 's/^## Purpose$/## My purpose/' "$C"
issue
t "a hand-edited file: no code, HAND_EDITED" test "$(jq -c '[.code, .code_refused]' <<<"$OUT")" = '[null,"HAND_EDITED"]' -a ! -e "$CF"
dsetup
printf '# CLAUDE.md\n\nOld text.\n\n<!-- tool:x START -->\nkept\n<!-- tool:x END -->\n' >"$C"
issue
echo "One more hand-written line." >>"$C"
KEEP=""
changed "first switch, the hand-written file changed" FILE_CHANGED "the present CLAUDE.md"
issue
t "the first switch says so in the preview" test "$(jq -c '[.first_switch, .carried_blocks]' <<<"$OUT")" = '[true,["tool:x"]]'
dash "$CODE"
t "... and accept makes it, with the block kept" test "$RC" = 0 -a "$(grep -cxF -e kept -e 'Old text.' "$C")" = 1
L4="$ROOT/lib4"
lib_copy "$L4"
echo "One more line." >>"$L4/workspace-claude-md.tmpl"
dsetup
OUT=$(bash "$L4/workspace-claude-md.sh" preview --issue-code --tickets "$P/tickets" 2>/dev/null)
t "an unknown template: no code" test "$(jq -c '[.code, .code_refused]' <<<"$OUT")" = '[null,"TEMPLATE_UNKNOWN"]' -a "$(approvals)" = 0
issue
OUT=$(printf '%s' "$CODE" | bash "$L4/workspace-claude-md.sh" accept --code-stdin --by x --tickets "$P/tickets" 2>/dev/null)
RC=$?
t "... and a template swapped after the preview is refused" refused_as BUILD_CHANGED
t "... and a template swapped after the preview is refused (2)" test ! -e "$C"
rm "$P/wiki/core/workspace.json"
dash "$CODE"
t "accept without core/workspace.json: UNMANAGED, exit 2" refused_as UNMANAGED 2
dsetup
chmod 555 "$A"
issue
t "a folder that cannot be written: no code" refused_as APPROVAL_DIR
chmod 755 "$A"
issue
chmod 555 "$A"
dash "$CODE"
t "... and no accept without using the code up" refused_as APPROVAL_DIR
t "... and no accept without using the code up (2)" test ! -e "$C"
chmod 755 "$A"
chmod 555 "$P/tickets"
dash "$CODE"
t "a tickets folder that cannot be written: refused, says the approval is recorded" refused_as NOT_WRITTEN
t "a tickets folder that cannot be written: refused, says the approval is recorded (2)" grep -qF "approval of core/ is recorded" <<<"$ERR"
chmod 755 "$P/tickets"

# ── Managed: a fake deployment file (the worker-zone.sh test hook) ─────────
setup
LM="$ROOT/libm"
lib_copy "$LM"
printf '{"version":1,"two_user":true,"managed":true,"worker_uid":%s,"control_uid":0}\n' "$(id -u)" >"$ROOT/deployment.json"
sed -i "s#^_WZ_DEPLOYMENT=.*#_WZ_DEPLOYMENT=$ROOT/deployment.json#" "$LM/worker-zone.sh"
jq -n --arg h "$(bash "$R" preview --tickets "$P/tickets" | jq -r .inputs)" \
  '{v: 1, inputs: $h, provenance: "human", at: "2026-01-01T00:00:00Z"}' >"$P/approval/Sample_Shop.json"
runr "$LM/workspace-claude-md.sh" render --unattended
t "managed: --unattended with a valid approval file writes nothing" test "$RC" = 1 -a ! -e "$C"
runr "$LM/workspace-claude-md.sh" render --unattended --approved-inputs "$(jq -r .inputs "$P/approval/Sample_Shop.json")"
t "managed: a worker passing the hash writes nothing" test "$RC" != 0 -a ! -e "$C"
runr "$LM/workspace-claude-md.sh" preview
t "managed: preview approved null, approval file not read" test "$(jq -c '[.approved, .approval_file]' <<<"$OUT")" = '[null,"not-read"]'
runr "$LM/workspace-claude-md.sh" preview --issue-code
t "managed: no code is issued" test "$RC" = 1 -a "$(find "$P/approval" -type f | wc -l)" = 1
t "managed: no code is issued (2)" has MANAGED
OUT=$(echo 0000-0000-0000 | bash "$LM/workspace-claude-md.sh" accept --code-stdin --by x --tickets "$P/tickets" 2>/dev/null)
RC=$?
t "managed: accept is refused and writes nothing" refused_as MANAGED
t "managed: accept is refused and writes nothing (2)" test ! -e "$C"
if need_tty "managed render"; then
  person_with "$LM/workspace-claude-md.sh" "$(idof)"
  t "managed: a person's render writes nothing and says where to decide" test "$RC" = 1 -a ! -e "$C" && has "dashboard"
fi

echo
echo "$pass passed, $fail failed, $skip skipped"
[ "$fail" = 0 ]
