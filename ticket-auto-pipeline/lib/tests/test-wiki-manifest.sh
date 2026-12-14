#!/usr/bin/env bash
# test-wiki-manifest.sh — unit tests for lib/wiki-manifest.sh and the layout
# list in docs/wiki-manifest.md (app-knowledge-in-wiki, tasks 1.4, 1.7, 1.9).
# Usage: bash test-wiki-manifest.sh
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
WM="$LIB_DIR/wiki-manifest.sh"
BOOTSTRAP="$LIB_DIR/wiki-bootstrap.sh"
DOC="$PLUGIN_DIR/docs/wiki-manifest.md"

unset WIKI_ROOT FLEET_WORKER_PID FLEET_GENERATION PLUGIN_ROOT_SELF

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_check() { # <name> <cmd...>
  local name="$1"
  shift
  if "$@"; then _ok "$name"; else _ko "$name"; fi
}

WS=$(mktemp -d)
WS=$(cd "$WS" && pwd -P)
trap 'rm -rf "$WS"' EXIT

VERSION=$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PLUGIN_DIR/.claude-plugin/plugin.json" | head -1)

# _read <wiki-root>: sets STATUS FORMAT SCHEMA GENVER from an eval of the
# output (eval-safe is part of the contract).
_read() {
  local out
  out=$(bash "$WM" read --wiki-root "$1")
  RC=$?
  WIKI_MANIFEST_STATUS="" WIKI_FORMAT="" WIKI_SCHEMA_VERSION="" WIKI_GENERATOR_VERSION=""
  eval "$out"
  STATUS="$WIKI_MANIFEST_STATUS" FORMAT="$WIKI_FORMAT" SCHEMA="$WIKI_SCHEMA_VERSION" GENVER="$WIKI_GENERATOR_VERSION"
}
_put() { # <dir> <content>
  mkdir -p "$1"
  printf '%s' "$2" >"$1/.wiki-manifest.json"
}

echo "=== write ==="
W1="$WS/one wiki"
W2="$WS/two"
mkdir -p "$W1" "$W2"
out=$(bash "$WM" write --wiki-root "$W1")
_check "write: reports written" grep -qx 'WIKI_MANIFEST_WRITE=written' <<<"$out"
expected=$(printf '{\n  "format": "ticket-auto-wiki",\n  "schema_version": 1,\n  "generator": "ticket-auto-pipeline",\n  "generator_version": "%s"\n}' "$VERSION")
_check "write: exact four keys, version from plugin.json ($VERSION)" [ "$(cat "$W1/.wiki-manifest.json")" = "$expected" ]
_check "write: ends with a newline" [ "$(tail -c1 "$W1/.wiki-manifest.json" | od -An -c | tr -d ' ')" = '\n' ]
WIKI_ROOT="$W2" bash "$WM" write >/dev/null
_check "write: same version, two wikis, byte-identical" cmp -s "$W1/.wiki-manifest.json" "$W2/.wiki-manifest.json"
before=$(sha256sum "$W1/.wiki-manifest.json")
printf '{\n  "format": "ticket-auto-wiki",\n  "schema_version": 1,\n  "generator": "ticket-auto-pipeline",\n  "generator_version": "0.0.1"\n}\n' >"$W2/.wiki-manifest.json"
out=$(bash "$WM" write --wiki-root "$W2")
_check "write: existing manifest reports exists" grep -qx 'WIKI_MANIFEST_WRITE=exists' <<<"$out"
_check "write: existing older manifest is not rewritten" grep -q '"generator_version": "0.0.1"' "$W2/.wiki-manifest.json"
bash "$WM" write --wiki-root "$W1" >/dev/null
_check "write: rerun leaves the bytes alone" [ "$(sha256sum "$W1/.wiki-manifest.json")" = "$before" ]
rc=0
out=$(bash "$WM" write --wiki-root "$WS/nope") || rc=$?
_check "write: no such folder fails with rc 1" [ "$rc" = 1 ]
_check "write: no such folder names the reason" grep -qx 'WIKI_MANIFEST_WRITE_REASON=no-wiki-root' <<<"$out"
rc=0
out=$(cd "$WS" && bash "$WM" write) || rc=$?
_check "write: no WIKI_ROOT at all fails, writes nothing" [ "$rc" = 1 ] && [ -z "$(find "$WS" -maxdepth 1 -name .wiki-manifest.json)" ]
# A copy with no plugin.json anywhere it can find (the synced lib with no
# install record): no version, so no manifest rather than a broken one.
mkdir -p "$WS/home" "$WS/copy"
cp "$LIB_DIR/wiki-manifest.sh" "$LIB_DIR/plugin-root.sh" "$WS/copy/"
mkdir -p "$WS/W3"
rc=0
out=$(HOME="$WS/home" bash "$WS/copy/wiki-manifest.sh" write --wiki-root "$WS/W3") || rc=$?
_check "write: no readable plugin version fails, no file" [ "$rc" = 1 ] && [ ! -e "$WS/W3/.wiki-manifest.json" ]
_check "write: no version names the reason" grep -qx 'WIKI_MANIFEST_WRITE_REASON=no-version' <<<"$out"

echo "=== read ==="
_read "$W1"
_check "read ok: status" [ "$STATUS" = ok ]
_check "read ok: format and version" [ "$FORMAT" = ticket-auto-wiki ] && [ "$SCHEMA" = 1 ] && [ "$GENVER" = "$VERSION" ]
_check "read: exit 0" [ "$RC" = 0 ]
_read "$WS/missing-wiki"
_check "read missing: status, empty values" [ "$STATUS" = missing ] && [ -z "$FORMAT" ] && [ -z "$SCHEMA" ]
mkdir -p "$WS/named-wiki"
printf '# Index\n\n## File Registry\n\n## Lookup by Topic\n' >"$WS/named-wiki/index.md"
_read "$WS/named-wiki"
_check "read: a folder that looks like a wiki but has no manifest is missing" [ "$STATUS" = missing ]
out=$(cd "$WS" && bash "$WM" read)
_check "read: no WIKI_ROOT is missing, exit 0" grep -qx 'WIKI_MANIFEST_STATUS=missing' <<<"$out"

_put "$WS/newer" '{
  "format": "ticket-auto-wiki",
  "schema_version": 2,
  "generator": "ticket-auto-pipeline",
  "generator_version": "9.0.0"
}
'
_read "$WS/newer"
_check "read newer: status and version" [ "$STATUS" = newer ] && [ "$SCHEMA" = 2 ]
_put "$WS/huge" '{"format": "ticket-auto-wiki", "schema_version": 99999999999999999999999, "generator": "g", "generator_version": "1"}'
_read "$WS/huge"
_check "read newer: a huge version does not overflow" [ "$STATUS" = newer ]
_put "$WS/compact" '{"format":"ticket-auto-wiki","schema_version":1,"generator":"ticket-auto-pipeline","generator_version":"1.2.3"}'
_read "$WS/compact"
_check "read: the same object on one line is ok" [ "$STATUS" = ok ] && [ "$GENVER" = 1.2.3 ]

_invalid() { # <name> <content>
  rm -rf "$WS/inv"
  _put "$WS/inv" "$2"
  _read "$WS/inv"
  _check "read invalid: $1" [ "$STATUS" = invalid ]
}
_invalid "another tool's format" '{
  "format": "obsidian-vault",
  "schema_version": 1,
  "generator": "x",
  "generator_version": "1"
}
'
_read "$WS/inv"
_check "read invalid: another format is still reported" [ "$FORMAT" = obsidian-vault ]
_invalid "not JSON" 'format: ticket-auto-wiki
'
_invalid "empty file" ''
_invalid "an extra key" '{
  "format": "ticket-auto-wiki",
  "schema_version": 1,
  "generator": "ticket-auto-pipeline",
  "generator_version": "1",
  "project": "acme"
}
'
_invalid "a missing key" '{
  "format": "ticket-auto-wiki",
  "schema_version": 1,
  "generator": "ticket-auto-pipeline"
}
'
_invalid "a duplicate key" '{
  "format": "ticket-auto-wiki",
  "format": "ticket-auto-wiki",
  "schema_version": 1,
  "generator": "ticket-auto-pipeline"
}
'
_invalid "schema_version as a string" '{
  "format": "ticket-auto-wiki",
  "schema_version": "1",
  "generator": "ticket-auto-pipeline",
  "generator_version": "1"
}
'
_invalid "schema_version 0" '{
  "format": "ticket-auto-wiki",
  "schema_version": 0,
  "generator": "ticket-auto-pipeline",
  "generator_version": "1"
}
'
_invalid "a trailing comma" '{
  "format": "ticket-auto-wiki",
  "schema_version": 1,
  "generator": "ticket-auto-pipeline",
  "generator_version": "1",
}
'
rm -rf "$WS/dirm"
mkdir -p "$WS/dirm/.wiki-manifest.json"
_read "$WS/dirm"
_check "read invalid: a folder in the manifest's place" [ "$STATUS" = invalid ]
_put "$WS/quote" '{"format": "ticket-auto-wiki", "schema_version": 1, "generator": "a$(touch '"$WS"'/pwned)", "generator_version": "1"}'
_read "$WS/quote"
_check "read: values are data, never run" [ ! -e "$WS/pwned" ]

echo "=== layout version 1 against docs/wiki-manifest.md ==="
LW="$WS/layout"
boot=$(bash "$BOOTSTRAP" --wiki-root "$LW")
list=$(awk '/<!-- wiki-layout-v1 START -->/{on=1;next} /<!-- wiki-layout-v1 END -->/{on=0} on && !/^```/' "$DOC")
_check "doc: the layout list is there" [ -n "$list" ]
missing=""
while IFS= read -r line; do
  [ -n "$line" ] || continue
  line="${line% (after move)}"
  kind="${line%% *}"
  rest="${line#* }"
  case "$kind" in
  file) [ -f "$LW/$rest" ] || missing="$missing [file $rest]" ;;
  section)
    f="${rest%% *}"
    h="${rest#* }"
    grep -qxF "$h" "$LW/$f" 2>/dev/null || missing="$missing [section $f $h]"
    ;;
  frontmatter)
    for f in glossary.md app/navigation.md app/knowledge.md; do
      grep -q "^${rest}:" "$LW/$f" || missing="$missing [frontmatter $rest in $f]"
    done
    ;;
  *) missing="$missing [unknown line: $line]" ;;
  esac
done <<<"$list"
if [ -z "$missing" ]; then _ok "doc: every v1 item is in the scaffold"; else _ko "doc: scaffold lacks:$missing"; fi
created=$(sed -n 's/^WIKI_BOOTSTRAP_CREATED=//p' <<<"$boot")
extra=""
IFS=',' read -r -a created_list <<<"$created"
for f in "${created_list[@]}"; do
  [ "$f" = .wiki-manifest.json ] && continue
  grep -qE "^file ${f//./\\.}( |$)" <<<"$list" || extra="$extra $f"
done
if [ -z "$extra" ]; then _ok "doc: every scaffolded file is in the v1 list"; else _ko "doc: v1 list lacks:$extra"; fi
_check "doc: scaffold carries a manifest at the known version" grep -q '"schema_version": 1,' "$LW/.wiki-manifest.json"
_check "doc: known version in the script is 1" grep -qx 'WIKI_MANIFEST_KNOWN_SCHEMA=1' "$WM"

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
