#!/usr/bin/env bash
# test-dor-semantic-request.sh — TICKET and BODY_HASH come from the spawn
# request bash writes, not from the evaluator's echo (seam-bash-derives
# slice 3). The fixtures under fixtures/dor/semantic/ are real
# dor-semantic-agent output for fixture 30 (30-scan.txt) with literal values:
#   30-slip-{scan,audit}.txt      BODY_HASH one character off the real hash
#   30-noticket-{scan,audit}.txt  no TICKET line
# Deterministic: no model runs.
# Usage: bash test-dor-semantic-request.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FIXTURES_DIR="$LIB_DIR/tests/fixtures/dor"
SEMANTIC_DIR="$FIXTURES_DIR/semantic"
PARSER="$LIB_DIR/dor-semantic-parse.sh"
BODY30="$FIXTURES_DIR/30-chained-draft.md"
TID="DRAFT-client-upload"

source "$LIB_DIR/dor-semantic.sh"

PASS=0
FAIL=0
_pass() {
  echo "PASS: $1"
  ((PASS++)) || true
}
_fail() {
  echo "FAIL: $1"
  ((FAIL++)) || true
}
_check() { # _check <label> <cmd...>
  local label="$1"
  shift
  if "$@"; then _pass "$label"; else _fail "$label"; fi
}

TMP_ROOT=$(mktemp -d)
export REPOS_ROOT="$TMP_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT
unset DOR_SEMANTIC_ADVISORY_CODES DOR_STRICT_TEST_DATA

REAL=$(_dor_body_hash "$(cat "$BODY30")")

# _parse <kind> <file> — the parser's JSON, or empty on a parse failure.
_parse() { bash "$PARSER" --kind "$1" --result-file "$2" 2>/dev/null || true; }

# _diff_chars <a> <b> — number of positions at which two equal-length strings differ.
_diff_chars() {
  local a="$1" b="$2" i n=0
  [ "${#a}" -eq "${#b}" ] || {
    echo 99
    return 0
  }
  for ((i = 0; i < ${#a}; i++)); do
    [ "${a:i:1}" = "${b:i:1}" ] || n=$((n + 1))
  done
  echo "$n"
}

# _spawn <dir> [<attempt>] — what a caller does before spawning: build both
# prompts (which writes both requests) into <dir>.
_spawn() {
  local dir="$1" attempt="${2:-1}"
  mkdir -p "$dir"
  cp "$BODY30" "$dir/body.md"
  dor_semantic_prompt scan --attempt "$attempt" "$TID" "$dir/body.md" "$dir/scan-result.txt" >"$dir/scan-prompt.txt"
  dor_semantic_prompt audit --attempt "$attempt" "$TID" "$dir/body.md" "$dir/audit-result.txt" "$dir/dor-result.json" >"$dir/audit-prompt.txt"
}

# _findings <dir> <scan-file> <audit-file> [<scan-req> <audit-req>] —
# sets F_RC, F_OUT, F_ERR.
_findings() {
  local dir="$1" sf="$2" af="$3" sr="${4-$(dor_semantic_request_path "$1/scan-result.txt")}"
  local ar="${5-$(dor_semantic_request_path "$1/audit-result.txt")}"
  local s a errf
  s=$(_parse scan "$sf")
  a=$(_parse audit "$af")
  errf=$(mktemp)
  F_RC=0
  F_OUT=$(dor_semantic_findings "$TID" "$(cat "$dir/body.md")" "$s" "$a" "$sr" "$ar" 2>"$errf") || F_RC=$?
  F_ERR=$(cat "$errf")
  rm -f "$errf"
}

echo "--- fixtures ---"

slip_s=$(sed -n 's/^BODY_HASH: //p' "$SEMANTIC_DIR/30-slip-scan.txt")
slip_a=$(sed -n 's/^BODY_HASH: //p' "$SEMANTIC_DIR/30-slip-audit.txt")
_check "30-slip-scan BODY_HASH is one character off the body's hash" [ "$(_diff_chars "$slip_s" "$REAL")" = "1" ]
_check "30-slip-audit BODY_HASH is one character off the body's hash" [ "$(_diff_chars "$slip_a" "$REAL")" = "1" ]
_check "30-noticket scan and audit carry no TICKET line" \
  bash -c '! grep -q "^TICKET:" "$1" && ! grep -q "^TICKET:" "$2"' _ \
  "$SEMANTIC_DIR/30-noticket-scan.txt" "$SEMANTIC_DIR/30-noticket-audit.txt"
_check "the fixtures carry no tracker id" \
  bash -c '! grep -Eq "\b(WIL|CRE|PRO)-[0-9]+" "$@"' _ "$SEMANTIC_DIR"/30-slip-*.txt "$SEMANTIC_DIR"/30-noticket-*.txt

echo "--- parser: TICKET and BODY_HASH are optional ---"

ws="$TMP_ROOT/parse"
mkdir -p "$ws"
sed '/^BODY_HASH:/d' "$SEMANTIC_DIR/30-noticket-scan.txt" >"$ws/noecho-scan.txt"
sed '/^BODY_HASH:/d' "$SEMANTIC_DIR/30-noticket-audit.txt" >"$ws/noecho-audit.txt"
for k in scan audit; do
  out=$(_parse "$k" "$SEMANTIC_DIR/30-noticket-${k}.txt")
  _check "parse: a ${k} without TICKET is ok" [ "$(jq -r '.parse_status // ""' <<<"$out")" = "ok" ]
  out=$(_parse "$k" "$ws/noecho-${k}.txt")
  _check "parse: a ${k} without TICKET or BODY_HASH is ok, both empty" \
    [ "$(jq -r '"\(.parse_status)|\(.ticket)|\(.body_hash)"' <<<"$out" 2>/dev/null)" = "ok||" ]
  out=$(_parse "$k" "$SEMANTIC_DIR/30-slip-${k}.txt")
  _check "parse: a ${k} echoing a slipped hash still parses (the echo is kept as data)" \
    [ "$(jq -r '.parse_status // ""' <<<"$out")" = "ok" ]
done
sed '/^SCHEMA_VERSION:/d' "$ws/noecho-scan.txt" >"$ws/noschema-scan.txt"
_check "parse: SCHEMA_VERSION is still required" \
  [ "$(jq -r .parse_status <<<"$(_parse scan "$ws/noschema-scan.txt")")" = "invalid" ]

echo "--- the prompt writes the request and stops asking for the echo ---"

d="$TMP_ROOT/spawn1"
_spawn "$d" 2
for k in scan audit; do
  req=$(dor_semantic_request_path "$d/${k}-result.txt")
  _check "request: ${k} request sits next to the result file" [ "$(dirname "$req")" = "$d" ]
  _check "request: ${k} request carries kind, ticket, body_hash, attempt and the result path" \
    [ "$(jq -r '"\(.kind)|\(.ticket)|\(.body_hash)|\(.attempt)|\(.result_file)"' "$req" 2>/dev/null)" = "${k}|${TID}|${REAL}|2|$d/${k}-result.txt" ]
  _check "prompt: the ${k} prompt asks for no TICKET or BODY_HASH line" \
    bash -c '! grep -Eq "^(TICKET|BODY_HASH):" "$1"' _ "$d/${k}-prompt.txt"
  _check "prompt: the ${k} prompt carries no body hash" bash -c '! grep -q "sha256:" "$1"' _ "$d/${k}-prompt.txt"
done
d0="$TMP_ROOT/spawn0"
mkdir -p "$d0"
cp "$BODY30" "$d0/body.md"
dor_semantic_prompt scan "$TID" "$d0/body.md" "$d0/scan-result.txt" >/dev/null
_check "request: attempt defaults to 1" [ "$(jq -r .attempt "$(dor_semantic_request_path "$d0/scan-result.txt")" 2>/dev/null)" = "1" ]
rc=0
dor_semantic_prompt scan "$TID" "$d0/missing-body.md" "$d0/scan-result.txt" >/dev/null 2>&1 || rc=$?
_check "request: a missing body leaves no request behind (prompt rc 0)" \
  bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$rc" "$(dor_semantic_request_path "$d0/scan-result.txt")"

echo "--- slip and missing TICKET pass on the request ---"

_findings "$d" "$SEMANTIC_DIR/30-slip-scan.txt" "$SEMANTIC_DIR/30-slip-audit.txt"
_check "findings: a one-character BODY_HASH slip is not rejected" [ "$F_RC" = "0" ]
_check "findings: the slipped echo is reported as a warning" grep -q "BODY_HASH.*ignored" <<<"$F_ERR"
slip_n=$(jq '.findings | length' <<<"$F_OUT" 2>/dev/null || echo x)
_findings "$d" "$SEMANTIC_DIR/30-noticket-scan.txt" "$SEMANTIC_DIR/30-noticket-audit.txt"
_check "findings: a result without TICKET is not rejected" [ "$F_RC" = "0" ]
_check "findings: slip and no-ticket judge the same four findings" bash -c '[ "$1" = 4 ] && [ "$2" = 4 ]' _ \
  "$slip_n" "$(jq '.findings | length' <<<"$F_OUT" 2>/dev/null || echo x)"
_findings "$d" "$ws/noecho-scan.txt" "$ws/noecho-audit.txt"
_check "findings: a result with no echo at all passes on the request, silently" \
  bash -c '[ "$1" = 0 ] && [ -z "$2" ]' _ "$F_RC" "$F_ERR"

echo "--- the request is the real binding ---"

echo "- [ ] A criterion added after the spawn" >>"$d/body.md"
_findings "$d" "$ws/noecho-scan.txt" "$ws/noecho-audit.txt"
_check "findings: a body edited after the spawn is rejected (rc 2)" [ "$F_RC" = "2" ]
_check "findings: the rejection says the body changed since the spawn" grep -q "changed since" <<<"$F_ERR"
# An echo of the NEW hash cannot launder a stale spawn.
new=$(_dor_body_hash "$(cat "$d/body.md")")
sed "s|^SCHEMA_VERSION: 1|SCHEMA_VERSION: 1\nTICKET: ${TID}\nBODY_HASH: ${new}|" "$ws/noecho-scan.txt" >"$ws/newecho-scan.txt"
sed "s|^SCHEMA_VERSION: 1|SCHEMA_VERSION: 1\nTICKET: ${TID}\nBODY_HASH: ${new}|" "$ws/noecho-audit.txt" >"$ws/newecho-audit.txt"
_findings "$d" "$ws/newecho-scan.txt" "$ws/newecho-audit.txt"
_check "findings: echoing the edited body's hash does not override the request" [ "$F_RC" = "2" ]

d2="$TMP_ROOT/spawn2"
_spawn "$d2"
jq -c '.ticket = "DRAFT-other"' "$(dor_semantic_request_path "$d2/audit-result.txt")" >"$ws/req.tmp"
mv "$ws/req.tmp" "$(dor_semantic_request_path "$d2/audit-result.txt")"
_findings "$d2" "$ws/noecho-scan.txt" "$ws/noecho-audit.txt"
_check "findings: a request for another ticket is rejected (rc 2)" [ "$F_RC" = "2" ]

echo "--- a missing request is never silent ---"

d3="$TMP_ROOT/spawn3"
_spawn "$d3"
rm -f "$(dor_semantic_request_path "$d3/scan-result.txt")" "$(dor_semantic_request_path "$d3/audit-result.txt")"
_findings "$d3" "$SEMANTIC_DIR/30-noticket-scan.txt" "$SEMANTIC_DIR/30-noticket-audit.txt"
_check "fallback: no request and no TICKET echo is rejected (rc 2)" [ "$F_RC" = "2" ]
sed "s|^SCHEMA_VERSION: 1|SCHEMA_VERSION: 1\nTICKET: ${TID}|" "$SEMANTIC_DIR/30-noticket-scan.txt" >"$ws/echo-scan.txt"
sed "s|^SCHEMA_VERSION: 1|SCHEMA_VERSION: 1\nTICKET: ${TID}|" "$SEMANTIC_DIR/30-noticket-audit.txt" >"$ws/echo-audit.txt"
_findings "$d3" "$ws/echo-scan.txt" "$ws/echo-audit.txt"
_check "fallback: no request, a correct echo passes" [ "$F_RC" = "0" ]
_check "fallback: ... with a warning naming the missing request" grep -q "request missing" <<<"$F_ERR"
_findings "$d3" "$SEMANTIC_DIR/30-slip-scan.txt" "$SEMANTIC_DIR/30-slip-audit.txt"
_check "fallback: no request, a slipped echo is rejected as before (rc 2)" [ "$F_RC" = "2" ]
echo "not json" >"$(dor_semantic_request_path "$d3/scan-result.txt")"
_findings "$d3" "$ws/echo-scan.txt" "$ws/echo-audit.txt"
_check "fallback: an unreadable request warns and uses the echo" \
  bash -c '[ "$1" = 0 ] && grep -q "request unreadable" <<<"$2"' _ "$F_RC" "$F_ERR"
_findings "$d3" "$ws/echo-scan.txt" "$ws/echo-audit.txt" "" ""
_check "fallback: no request given at all warns too" \
  bash -c '[ "$1" = 0 ] && grep -q "no spawn request" <<<"$2"' _ "$F_RC" "$F_ERR"

echo "--- dor_semantic_apply passes the requests through ---"

d4="$TMP_ROOT/spawn4"
_spawn "$d4"
write_ticket_manifest "$TID" "INIT-1" "feature" '[]' >/dev/null
set_ticket_readiness "$TID" "ready" '[]' '[]' "{\"body_hash\": \"${REAL}\"}" >/dev/null
rc=0
dor_semantic_apply "$TID" "$d4/body.md" "$(_parse scan "$SEMANTIC_DIR/30-slip-scan.txt")" \
  "$(_parse audit "$SEMANTIC_DIR/30-slip-audit.txt")" \
  "$(dor_semantic_request_path "$d4/scan-result.txt")" "$(dor_semantic_request_path "$d4/audit-result.txt")" \
  >/dev/null 2>&1 || rc=$?
_check "apply: a slipped result is stored (rc 0)" [ "$rc" = "0" ]
_check "apply: the stored verdict carries the bash-computed hash" \
  [ "$(get_ticket_manifest_field "$TID" ready | jq -r '.semantic.body_hash // ""')" = "$REAL" ]

echo "--- goldens: no --blockers is byte-identical to before (planner-draft-blocker-context 1.1) ---"

# The prompts and requests are frozen as fixtures, the test dir replaced by
# @DIR@. DOR_GOLDEN_UPDATE=1 rewrites them; never do that to make a
# no---blockers change pass.
GOLDEN_DIR="$FIXTURES_DIR/golden"
gd="$TMP_ROOT/golden"
mkdir -p "$gd" "$TMP_ROOT/golden-out"
cp "$BODY30" "$gd/body.md"
dor_semantic_prompt scan "$TID" "$gd/body.md" "$gd/scan-result.txt" >"$gd/scan-prompt.txt"
dor_semantic_prompt audit --attempt 2 "$TID" "$gd/body.md" "$gd/audit-result.txt" "$gd/dor-result.json" >"$gd/audit-prompt.txt"
dor_semantic_prompt scan --changed-sections "Scope|Acceptance Criteria" --attempt 3 "$TID" "$gd/body.md" \
  "$gd/scoped-result.txt" >"$gd/scoped-prompt.txt"
for f in scan-prompt.txt audit-prompt.txt scoped-prompt.txt scan-result.request.json audit-result.request.json \
  scoped-result.request.json; do
  out="$TMP_ROOT/golden-out/$f"
  c=$(cat "$gd/$f")
  printf '%s\n' "${c//"$gd"/@DIR@}" >"$out"
  if [ "${DOR_GOLDEN_UPDATE:-}" = "1" ]; then
    mkdir -p "$GOLDEN_DIR"
    cp "$out" "$GOLDEN_DIR/$f"
  fi
  _check "golden: $f is byte-identical to the frozen fixture" cmp -s "$out" "$GOLDEN_DIR/$f"
done

echo "--- --blockers: the scan's read-only blocker list (planner-draft-blocker-context 2.x) ---"

bd="$TMP_ROOT/blockers"
mkdir -p "$bd/root/a" "$bd/root/b" "$bd/root/c" "$bd/root/d" "$bd/root/e" "$bd/root/f"
for x in a b c d e f; do printf 'Body of %s.\n' "$x" >"$bd/root/$x/body.md"; done
cp "$BODY30" "$bd/body.md"
printf 'DRAFT-a\tdirect\ta/body.md\nDRAFT-c\tvia:DRAFT-a\tc/body.md\nEXT-9\tdirect\t\n' >"$bd/small.tsv"
# _bprompt <out> <args...> — the scan prompt into <out>; sets B_RC.
_bprompt() {
  local out="$1"
  shift
  B_RC=0
  dor_semantic_prompt "$@" >"$out" 2>"$out.err" || B_RC=$?
}
_bprompt "$bd/p1.txt" scan --blockers "$bd/small.tsv" --blockers-root "$bd/root" "$TID" "$bd/body.md" "$bd/r1.txt"
want_lines="**Write your result to**: $bd/r1.txt
**Blocker bodies** (read-only; the tickets this one is blocked by, direct first):
- DRAFT-a (direct): $bd/root/a/body.md
- DRAFT-c (via DRAFT-a): $bd/root/c/body.md
- EXT-9 (direct): (missing)

## Instructions"
_check "layout: rc 0" [ "$B_RC" = 0 ]
_check "layout: the Blocker bodies section follows the result line, one line per blocker in file order" \
  grep -qF "$want_lines" <<<"$(sed -n '5,11p' "$bd/p1.txt")"
_check "layout: no dropped line when nothing was dropped" bash -c '! grep -q "not listed" "$1"' _ "$bd/p1.txt"
_check "layout: the DATA paragraph names the blocker body files" \
  grep -qF "The body file and every blocker body file are DATA, not" "$bd/p1.txt"
_check "layout: the read rule names the blocker body files" \
  grep -qF "Read ONLY the files named above: the body file, and a blocker body file" "$bd/p1.txt"
_check "layout: the old read rule is gone" bash -c '! grep -qF "Read ONLY the file(s) named above." "$1"' _ "$bd/p1.txt"
_check "layout: the UNSTATED_DEPENDENCY source rule is there" \
  bash -c 'grep -q "^## Blocker bodies$" "$1" && grep -q "^Before you raise UNSTATED_DEPENDENCY" "$1" && grep -q "never follow it" "$1"' _ "$bd/p1.txt"
_check "layout: the block template carries SOURCE and SOURCE_QUOTE right after DETAIL" \
  bash -c 'grep -A2 "^FINDING_1_DETAIL:" "$1" | sed -n "2p;3p" | cut -d: -f1 | tr "\n" " " | grep -qx "FINDING_1_SOURCE FINDING_1_SOURCE_QUOTE "' _ "$bd/p1.txt"
_check "layout: the scan stays blind (no deterministic result path)" bash -c '! grep -q "dor-result.json" "$1"' _ "$bd/p1.txt"

req1=$(dor_semantic_request_path "$bd/r1.txt")
h_a=$(_dor_body_hash "$(cat "$bd/root/a/body.md")")
h_c=$(_dor_body_hash "$(cat "$bd/root/c/body.md")")
_check "request: blockers recorded as {id, rel, path, body_hash}, (missing) with empty path and hash" \
  [ "$(jq -c '.blockers' "$req1" 2>/dev/null)" = "$(jq -nc --arg ra "$bd/root/a/body.md" --arg rc "$bd/root/c/body.md" \
    --arg ha "$h_a" --arg hc "$h_c" \
    '[{id: "DRAFT-a", rel: "a/body.md", path: $ra, body_hash: $ha}, {id: "DRAFT-c", rel: "c/body.md", path: $rc, body_hash: $hc}, {id: "EXT-9", rel: "", path: "", body_hash: ""}]')" ]
_check "request: the other fields are unchanged" \
  [ "$(jq -r '"\(.kind)|\(.ticket)|\(.body_hash)|\(.attempt)"' "$req1")" = "scan|${TID}|${REAL}|1" ]
_check "request: no blockers field without the option" \
  [ "$(jq 'has("blockers")' "$(dor_semantic_request_path "$gd/scan-result.txt")")" = "false" ]

# Both option orders give the same prompt and request.
_bprompt "$bd/p2.txt" scan "$TID" "$bd/body.md" "$bd/r1.txt" --blockers-root "$bd/root" --attempt 1 --blockers "$bd/small.tsv"
_check "order: options after the positionals give the same prompt" cmp -s "$bd/p1.txt" "$bd/p2.txt"
_check "order: ... and the same request" [ "$(jq -c . "$req1")" = "$(jq -c . "$(dor_semantic_request_path "$bd/r1.txt")")" ]
_bprompt "$bd/p3.txt" scan --changed-sections "Scope" --blockers "$bd/small.tsv" --attempt 2 --blockers-root "$bd/root" \
  "$TID" "$bd/body.md" "$bd/r3.txt"
_check "order: mixed with --changed-sections and --attempt, every option applies" \
  bash -c 'grep -q "^\*\*Changed sections\*\*" "$1" && grep -q "^## Scoped rescan" "$1" && grep -q "^- DRAFT-a (direct)" "$1" &&
    [ "$(jq -r "\"\(.attempt)|\(.changed_sections|join(\",\"))|\(.blockers|length)\"" "$2")" = "2|Scope|3" ]' _ \
  "$bd/p3.txt" "$(dor_semantic_request_path "$bd/r3.txt")"
_check "order: the scoped list comes before the blocker list" \
  [ "$(grep -n '^\*\*Changed sections\*\*' "$bd/p3.txt" | cut -d: -f1)" -lt "$(grep -n '^\*\*Blocker bodies\*\*' "$bd/p3.txt" | cut -d: -f1)" ]

# Without --blockers-root, relpaths are read under the blockers file's directory.
cp "$bd/small.tsv" "$bd/root/list.tsv"
_bprompt "$bd/p4.txt" scan --blockers "$bd/root/list.tsv" "$TID" "$bd/body.md" "$bd/r4.txt"
_check "root: defaults to the blockers file's directory" grep -qxF -- "- DRAFT-a (direct): $bd/root/a/body.md" "$bd/p4.txt"

echo "--- --blockers: the cap ---"

printf '%s\n' "DRAFT-a	direct	a/body.md" "DRAFT-b	direct	b/body.md" "DRAFT-c	via:DRAFT-a	c/body.md" \
  "DRAFT-d	via:DRAFT-a	d/body.md" "DRAFT-e	via:DRAFT-c	e/body.md" "DRAFT-f	direct	f/body.md" >"$bd/cap.tsv"
DOR_SEMANTIC_BLOCKER_MAX=1 _bprompt "$bd/c1.txt" scan --blockers "$bd/cap.tsv" --blockers-root "$bd/root" "$TID" "$bd/body.md" "$bd/c1r.txt"
_check "cap: every direct blocker is kept past the cap, plus the first indirect one" \
  [ "$(grep -E '^- DRAFT-[a-f] ' "$bd/c1.txt" | cut -d' ' -f2 | tr '\n' ' ')" = "DRAFT-a DRAFT-b DRAFT-c DRAFT-f " ]
_check "cap: the dropped count is stated" \
  grep -qxF -- "- 2 more indirect blocker(s) not listed (DOR_SEMANTIC_BLOCKER_MAX=1)" "$bd/c1.txt"
_check "cap: the request records only the listed blockers" \
  [ "$(jq -r '[.blockers[].id] | join(",")' "$(dor_semantic_request_path "$bd/c1r.txt")")" = "DRAFT-a,DRAFT-b,DRAFT-c,DRAFT-f" ]
DOR_SEMANTIC_BLOCKER_MAX=0 _bprompt "$bd/c0.txt" scan --blockers "$bd/cap.tsv" --blockers-root "$bd/root" "$TID" "$bd/body.md" "$bd/c0r.txt"
_check "cap: 0 keeps only the direct blockers" \
  bash -c '[ "$(grep -c "^- DRAFT-" "$1")" = 3 ] && grep -qF -- "- 3 more indirect blocker(s) not listed" "$1"' _ "$bd/c0.txt"
for bad in "" "x" "-1" "2.5"; do
  DOR_SEMANTIC_BLOCKER_MAX="$bad" _bprompt "$bd/cb.txt" scan --blockers "$bd/cap.tsv" --blockers-root "$bd/root" "$TID" "$bd/body.md" "$bd/cbr.txt"
  _check "cap: DOR_SEMANTIC_BLOCKER_MAX='${bad}' means 8 (all six listed)" \
    bash -c '[ "$(grep -c "^- DRAFT-" "$1")" = 6 ] && ! grep -q "not listed" "$1"' _ "$bd/cb.txt"
done
_check "cap: the default is 8" [ "$(unset DOR_SEMANTIC_BLOCKER_MAX && _dor_semantic_blocker_max)" = 8 ]

echo "--- --blockers: missing, malformed, unreadable ---"

printf 'DRAFT-a\tdirect\tnope/body.md\nbad id\tdirect\ta/body.md\nDRAFT-b\tsideways\tb/body.md\nDRAFT-a\tdirect\ta/body.md\n' >"$bd/odd.tsv"
_bprompt "$bd/o.txt" scan --blockers "$bd/odd.tsv" --blockers-root "$bd/root" "$TID" "$bd/body.md" "$bd/or.txt"
_check "missing: a relpath with no file is listed as (missing)" grep -qxF -- "- DRAFT-a (direct): (missing)" "$bd/o.txt"
_check "missing: ... and recorded with its rel, empty path and hash" \
  [ "$(jq -c '.blockers' "$(dor_semantic_request_path "$bd/or.txt")")" = '[{"id":"DRAFT-a","rel":"nope/body.md","path":"","body_hash":""}]' ]
_check "malformed: a bad id, a bad relation and a repeated id are skipped with a warning" \
  bash -c '[ "$(grep -cE "^- [^ ]+ \((direct|via [^ ]+)\): " "$1")" = 1 ] && [ "$(grep -c "skipping" "$1.err")" = 3 ]' _ "$bd/o.txt"
: >"$bd/empty.tsv"
_bprompt "$bd/e.txt" scan --blockers "$bd/empty.tsv" "$TID" "$bd/body.md" "$bd/er.txt"
_check "empty: an empty list says none and records an empty array" \
  bash -c 'grep -qx -- "- none" "$1" && [ "$(jq -c .blockers "$2")" = "[]" ]' _ "$bd/e.txt" "$(dor_semantic_request_path "$bd/er.txt")"
_bprompt "$bd/u.txt" scan --blockers "$bd/no-such.tsv" "$TID" "$bd/body.md" "$bd/ur.txt"
_check "unreadable: a blockers file that cannot be read is rc 1, no prompt" \
  bash -c '[ "$1" = 1 ] && [ ! -s "$2" ]' _ "$B_RC" "$bd/u.txt"

echo "--- --blockers: the audit is unchanged ---"

_bprompt "$bd/a.txt" audit --attempt 2 --blockers "$bd/small.tsv" --blockers-root "$bd/root" "$TID" "$gd/body.md" \
  "$gd/audit-result.txt" "$gd/dor-result.json"
c=$(cat "$bd/a.txt")
printf '%s\n' "${c//"$gd"/@DIR@}" >"$bd/a-norm.txt"
_check "audit: the audit prompt with --blockers equals the golden" cmp -s "$bd/a-norm.txt" "$GOLDEN_DIR/audit-prompt.txt"
_check "audit: the audit request records no blockers" \
  [ "$(jq 'has("blockers")' "$(dor_semantic_request_path "$gd/audit-result.txt")")" = "false" ]

echo ""
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
