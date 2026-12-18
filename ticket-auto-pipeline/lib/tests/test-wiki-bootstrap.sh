#!/usr/bin/env bash
# test-wiki-bootstrap.sh — unit tests for lib/wiki-bootstrap.sh
# Usage: bash test-wiki-bootstrap.sh [test_name_filter]
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
BOOTSTRAP="$LIB_DIR/wiki-bootstrap.sh"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  # `|| rc=$?`: a helper inside a test may turn errexit back on, and a
  # failing test must still be counted, not end the run.
  local rc=0
  "$@" || rc=$?
  if [ $rc -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name  (exit $rc)"
    ((FAIL++)) || true
  fi
}

_ws=""
_wiki=""
_setup() {
  _ws=$(mktemp -d)
  _wiki="$_ws/wiki"
}
_teardown() {
  [ -n "$_ws" ] && rm -rf "$_ws"
  _ws=""
}

_OUT=""
_RC=0
_bootstrap() {
  set +e
  _OUT=$(bash "$BOOTSTRAP" --wiki-root "$_wiki" 2>&1)
  _RC=$?
  set -e
}

# ── test: full scaffold on an empty wiki root ───────────────────────────────
test_full_scaffold() {
  _setup
  _bootstrap
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q "^WIKI_BOOTSTRAP_STATUS=ok$" <<<"$_OUT" || ok=0
  grep -q "^WIKI_BOOTSTRAP_CREATED=index.md,decisions/index.md,glossary.md,app/navigation.md,app/knowledge.md,.wiki-manifest.json$" <<<"$_OUT" || ok=0
  [ -f "$_wiki/index.md" ] || ok=0
  [ -f "$_wiki/app/navigation.md" ] || ok=0
  [ -f "$_wiki/app/knowledge.md" ] || ok=0
  [ -f "$_wiki/.wiki-manifest.json" ] || ok=0
  [ -f "$_wiki/decisions/index.md" ] || ok=0
  [ -f "$_wiki/glossary.md" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: scaffolded index.md carries the sections prescan-route.sh parses ──
test_index_schema() {
  _setup
  _bootstrap
  local ok=1
  grep -q "^## File Registry$" "$_wiki/index.md" || ok=0
  grep -q "^## Lookup by Topic$" "$_wiki/index.md" || ok=0
  grep -q "^## Lookup by Service$" "$_wiki/index.md" || ok=0
  # Table shape prescan-route.sh actually parses: | col | col |
  grep -qE '^\| Topic \| File \|$' "$_wiki/index.md" || ok=0
  grep -qE '^\| Service \| File \|$' "$_wiki/index.md" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: scaffolded glossary.md carries the wiki freshness frontmatter ─────
test_glossary_frontmatter() {
  _setup
  _bootstrap
  local ok=1
  head -1 "$_wiki/glossary.md" | grep -qx -- "---" || ok=0
  grep -q "^verified_at:" "$_wiki/glossary.md" || ok=0
  grep -q "^verified_against:" "$_wiki/glossary.md" || ok=0
  grep -q "^stale_after:" "$_wiki/glossary.md" || ok=0
  grep -q "^verified:" "$_wiki/glossary.md" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: no-op when the wiki already fully exists ──────────────────────────
test_noop_existing_wiki() {
  _setup
  _bootstrap
  echo "HAND-WRITTEN CONTENT" >>"$_wiki/index.md"
  local sentinel_sha
  sentinel_sha=$(sha256sum "$_wiki/decisions/index.md" | cut -d' ' -f1)
  _bootstrap
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q "^WIKI_BOOTSTRAP_CREATED=$" <<<"$_OUT" || ok=0
  grep -q "HAND-WRITTEN CONTENT" "$_wiki/index.md" || ok=0
  [ "$(sha256sum "$_wiki/decisions/index.md" | cut -d' ' -f1)" = "$sentinel_sha" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: partial wiki — only missing pieces are scaffolded ─────────────────
test_partial_scaffold() {
  _setup
  _bootstrap
  echo "HAND-WRITTEN INDEX" >"$_wiki/index.md"
  rm -rf "$_wiki/decisions" "$_wiki/glossary.md"
  _bootstrap
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q "^WIKI_BOOTSTRAP_CREATED=decisions/index.md,glossary.md$" <<<"$_OUT" || ok=0
  grep -q "HAND-WRITTEN INDEX" "$_wiki/index.md" || ok=0
  [ -f "$_wiki/decisions/index.md" ] || ok=0
  [ -f "$_wiki/glossary.md" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: no-op (and no crash) when WIKI_ROOT is unset ──────────────────────
test_noop_unset_wiki_root() {
  set +e
  _OUT=$(env -u WIKI_ROOT bash "$BOOTSTRAP" 2>&1)
  _RC=$?
  set -e
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q "^WIKI_BOOTSTRAP_STATUS=skipped$" <<<"$_OUT" || ok=0
  grep -q "^WIKI_BOOTSTRAP_REASON=no-wiki-root$" <<<"$_OUT" || ok=0
  [ "$ok" = "1" ]
}

# ── test: WIKI_ROOT env var is honored when --wiki-root is omitted ──────────
test_wiki_root_env_var() {
  _setup
  set +e
  _OUT=$(WIKI_ROOT="$_wiki" bash "$BOOTSTRAP" 2>&1)
  _RC=$?
  set -e
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ -f "$_wiki/index.md" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: decisions/index.md matches adr-store.sh's own regenerated shape ───
test_decisions_index_matches_adr_store_shape() {
  _setup
  _bootstrap
  local ok=1
  grep -q "^# Decisions Index$" "$_wiki/decisions/index.md" || ok=0
  grep -qE '^\| ADR \| Title \| Status \| Date \| Source \|$' "$_wiki/decisions/index.md" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── term-drift: clean wiki reports nothing ──────────────────────────────────
test_term_drift_clean() {
  _setup
  _bootstrap
  set +e
  _OUT=$(bash "$BOOTSTRAP" term-drift --wiki-root "$_wiki" 2>&1)
  _RC=$?
  set -e
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ -z "$_OUT" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── term-drift: avoided synonym in a flow file is reported ──────────────────
test_term_drift_violation() {
  _setup
  _bootstrap
  python3 - "$_wiki/glossary.md" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("(no entries yet)", "### Commission\n\nThe fee an intermediary earns.\n\nAvoid: fee, take-rate\n")
open(p, "w").write(s)
PY
  mkdir -p "$_wiki/flows"
  cat >"$_wiki/flows/billing.md" <<'EOF'
---
services: []
entities: []
flows: []
keywords: []
related: []
verified_at: "2026-01-01"
verified_against: {repo: "test", sha: "abc"}
stale_after: 90
verified: machine-verified
---
# Billing

We charge a platform fee at settlement using the take-rate table.
EOF
  set +e
  _OUT=$(bash "$BOOTSTRAP" term-drift --wiki-root "$_wiki" 2>&1)
  _RC=$?
  set -e
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q "^TERM_DRIFT|.*flows/billing.md|fee|Commission$" <<<"$_OUT" || ok=0
  grep -q "^TERM_DRIFT|.*flows/billing.md|take-rate|Commission$" <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── term-drift: glossary.md's own Avoid: line is never flagged ──────────────
test_term_drift_ignores_glossary_itself() {
  _setup
  _bootstrap
  python3 - "$_wiki/glossary.md" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace("(no entries yet)", "### Commission\n\nThe fee an intermediary earns.\n\nAvoid: fee\n")
open(p, "w").write(s)
PY
  set +e
  _OUT=$(bash "$BOOTSTRAP" term-drift --wiki-root "$_wiki" 2>&1)
  _RC=$?
  set -e
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ -z "$_OUT" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── app-knowledge-in-wiki: app/ files, index rows, manifest ─────────────────

_sha() { sha256sum "$1" | cut -d' ' -f1; }
# Every file under the wiki with its hash, for "nothing else changed".
_tree_sums() { (cd "$_wiki" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }

# ── test: app files scaffolded with headers and linked from index.md ────────
test_app_files_scaffolded() {
  _setup
  _bootstrap
  local ok=1 f
  grep -q '^# Navigation Hints$' "$_wiki/app/navigation.md" || ok=0
  grep -q '^# App Knowledge$' "$_wiki/app/knowledge.md" || ok=0
  # The header names the entry keys of app-knowledge-upkeep.md (Steps, not
  # the old How to reach) and says wiki-maintenance owns the file.
  grep -qF '`Steps`' "$_wiki/app/navigation.md" || ok=0
  ! grep -qF 'How to reach' "$_wiki/app/navigation.md" || ok=0
  for f in navigation knowledge; do
    grep -qF '`wiki-maintenance` owns this file' "$_wiki/app/$f.md" || ok=0
    ! grep -qi 'never hand-edit' "$_wiki/app/$f.md" || ok=0
    grep -q '^verified_at: ' "$_wiki/app/$f.md" || ok=0
    grep -q '^stale_after: ' "$_wiki/app/$f.md" || ok=0
    # No entry heading: app-knowledge-path.sh reads the scaffold as empty.
    if grep -E '^#{2,3} ' "$_wiki/app/$f.md" | grep -qv '^## Errata$'; then ok=0; fi
    grep -qE "^\| app/$f\.md \| " "$_wiki/index.md" || ok=0
  done
  # The File Registry placeholder row is gone; the other tables keep theirs.
  [ "$(awk '/^## File Registry/{on=1;next} /^## /{on=0} on' "$_wiki/index.md" | grep -c 'no entries yet' || true)" = 0 ] || ok=0
  [ "$(grep -c 'no entries yet' "$_wiki/index.md")" = 2 ] || ok=0
  # The scaffold is clean for wiki-verify (rows match files, manifest ok).
  bash "$LIB_DIR/wiki-verify.sh" --wiki-root "$_wiki" >/dev/null 2>&1 || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: existing app files are left alone, rows not duplicated ────────────
test_app_files_left_alone() {
  _setup
  _bootstrap
  printf '# Mine\n\n## Orders\n- **Path:** /orders\n' >"$_wiki/app/navigation.md"
  printf '# Mine too\n' >"$_wiki/app/knowledge.md"
  local nav_sha know_sha idx_sha
  nav_sha=$(_sha "$_wiki/app/navigation.md")
  know_sha=$(_sha "$_wiki/app/knowledge.md")
  idx_sha=$(_sha "$_wiki/index.md")
  _bootstrap
  local ok=1
  grep -q "^WIKI_BOOTSTRAP_CREATED=$" <<<"$_OUT" || ok=0
  [ "$(_sha "$_wiki/app/navigation.md")" = "$nav_sha" ] || ok=0
  [ "$(_sha "$_wiki/app/knowledge.md")" = "$know_sha" ] || ok=0
  [ "$(_sha "$_wiki/index.md")" = "$idx_sha" ] || ok=0
  [ "$(grep -c '^| app/navigation.md |' "$_wiki/index.md")" = 1 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: an existing wiki that lacks app/ gets the files and the rows ──────
test_app_files_added_to_existing_wiki() {
  _setup
  _bootstrap
  rm -rf "$_wiki/app"
  grep -v '^| app/' "$_wiki/index.md" | sed 's#^|---|---|$#|---|---|\n| flows/a.md | A flow |#' >"$_ws/idx"
  mv "$_ws/idx" "$_wiki/index.md"
  local ok=1
  _bootstrap
  grep -q "^WIKI_BOOTSTRAP_CREATED=app/navigation.md,app/knowledge.md$" <<<"$_OUT" || ok=0
  # Rows go after the last registry row, which stays.
  [ "$(awk '/^## File Registry/{on=1;next} /^## /{on=0} on && /^\| /' "$_wiki/index.md" | cut -d'|' -f2 | tr -d ' ' | paste -sd, -)" = "File,flows/a.md,app/navigation.md,app/knowledge.md" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: rows take the shape of the wiki's own registry table ──────────────
# _existing_index <header> <separator> <row>: an older wiki with that table.
_existing_index() {
  mkdir -p "$_wiki"
  printf '# Wiki\n\n## File Registry\n\n%s\n%s\n%s\n\n## Lookup by Topic\n\n| Topic | File |\n|---|---|\n' \
    "$1" "$2" "$3" >"$_wiki/index.md"
}
test_app_rows_match_table_shape() {
  _setup
  local ok=1 n
  # Five columns, linked paths.
  _existing_index '| File | Lines | Services | Read when… | Skip when… |' '|---|---:|---|---|---|' \
    '| [services.md](services.md) | 9 | all | always | never |'
  _bootstrap
  n=$(wc -l <"$_wiki/app/navigation.md" | tr -d ' ')
  grep -qxF "| [app/navigation.md](app/navigation.md) | $n | — | you need the click path to a page in the app (verify, reproduce) | the ticket has no UI step |" "$_wiki/index.md" || ok=0
  grep -qE '^\| \[app/knowledge\.md\]\(app/knowledge\.md\) \| [0-9]+ \| — \| you need a role.* \| the ticket has no role or UI behaviour \|$' "$_wiki/index.md" || ok=0
  # Three columns, plain paths.
  rm -rf "$_wiki"
  _existing_index '| File | Services | Topics |' '|---|---|---|' '| a.md | all | things |'
  _bootstrap
  grep -qxF "| app/navigation.md | — | Navigation hints: click paths to the app's pages, by feature area |" "$_wiki/index.md" || ok=0
  # No known column: the description goes in the last one.
  rm -rf "$_wiki"
  _existing_index '| File | Owner | Notes |' '|---|---|---|' '| a.md | me | things |'
  _bootstrap
  grep -qxF "| app/knowledge.md | — | App knowledge: business, role and UI rules, by feature area |" "$_wiki/index.md" || ok=0
  # A section with no table yet gets one with a header.
  rm -rf "$_wiki"
  mkdir -p "$_wiki"
  printf '# Wiki\n\n## File Registry\n\n## Lookup by Topic\n' >"$_wiki/index.md"
  _bootstrap
  [ "$(grep '^|' "$_wiki/index.md" | cut -d'|' -f2 | tr -d ' ' | paste -sd, -)" = "File,---,app/navigation.md,app/knowledge.md" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: a linked or backticked row counts as the file's row ───────────────
test_app_rows_not_duplicated_when_linked() {
  _setup
  local ok=1 idx_sha
  _existing_index '| File | Services | Topics |' '|:---|---|---|' \
    '| [Navigation](./app/navigation.md) | ui | hints |
| `app/knowledge.md` | ui | rules |'
  idx_sha=$(_sha "$_wiki/index.md")
  _bootstrap
  [ "$(_sha "$_wiki/index.md")" = "$idx_sha" ] || ok=0
  # Rows bootstrap itself wrote as links are found again too.
  _existing_index '| File | Services | Topics |' '|---|---|---|' '| [a.md](a.md) | all | x |'
  _bootstrap
  idx_sha=$(_sha "$_wiki/index.md")
  _bootstrap
  [ "$(_sha "$_wiki/index.md")" = "$idx_sha" ] || ok=0
  [ "$(grep -c 'app/navigation.md' "$_wiki/index.md")" = 1 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: a fresh scaffold is clean for wiki-check ──────────────────────────
test_scaffold_clean_for_wiki_check() {
  _setup
  _bootstrap
  local ok=1 out
  out=$(bash "$LIB_DIR/wiki-check.sh" --wiki-root "$_wiki") || ok=0
  grep -q '^WIKI_CHECK_SUMMARY|files=3|decayed=0|stale=0|fresh=3|incomplete_frontmatter=0|' <<<"$out" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: an index.md without a File Registry is not edited ─────────────────
test_foreign_index_not_edited() {
  _setup
  mkdir -p "$_wiki"
  printf '# Somebody else\n\nNotes.\n' >"$_wiki/index.md"
  local idx_sha
  idx_sha=$(_sha "$_wiki/index.md")
  _bootstrap
  local ok=1
  [ "$(_sha "$_wiki/index.md")" = "$idx_sha" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: a wiki made before the manifest gets one, nothing else changes ────
test_manifest_for_wiki_with_headings() {
  _setup
  _bootstrap
  rm -f "$_wiki/.wiki-manifest.json"
  local before after
  before=$(_tree_sums)
  _bootstrap
  local ok=1
  grep -q "^WIKI_BOOTSTRAP_CREATED=.wiki-manifest.json$" <<<"$_OUT" || ok=0
  [ -f "$_wiki/.wiki-manifest.json" ] || ok=0
  after=$(_tree_sums | grep -v ' ./.wiki-manifest.json$')
  [ "$before" = "$after" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: someone else's folder is never marked ─────────────────────────────
test_manifest_not_for_foreign_folder() {
  _setup
  mkdir -p "$_wiki"
  printf '# Notes\n\n## Things\n\nA list.\n' >"$_wiki/index.md"
  _bootstrap
  local ok=1
  [ ! -e "$_wiki/.wiki-manifest.json" ] || ok=0
  if grep -q '^WIKI_BOOTSTRAP_CREATED=.*wiki-manifest' <<<"$_OUT"; then ok=0; fi
  # One heading of the two is not enough.
  printf '# Notes\n\n## File Registry\n\n| File | Description |\n|---|---|\n' >"$_wiki/index.md"
  _bootstrap
  [ ! -e "$_wiki/.wiki-manifest.json" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: an existing manifest is left alone by a newer plugin version ──────
test_manifest_existing_left_alone() {
  _setup
  _bootstrap
  printf '{\n  "format": "ticket-auto-wiki",\n  "schema_version": 1,\n  "generator": "ticket-auto-pipeline",\n  "generator_version": "0.0.1"\n}\n' >"$_wiki/.wiki-manifest.json"
  local m_sha
  m_sha=$(_sha "$_wiki/.wiki-manifest.json")
  _bootstrap
  local ok=1
  [ "$(_sha "$_wiki/.wiki-manifest.json")" = "$m_sha" ] || ok=0
  grep -q '^WIKI_BOOTSTRAP_CREATED=$' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: a manifest a person wrote is kept by a later bootstrap ────────────
test_manifest_person_marks_older_wiki() {
  _setup
  mkdir -p "$_wiki"
  printf '# Old wiki\n' >"$_wiki/index.md"
  local ok=1 m_sha
  bash "$LIB_DIR/wiki-manifest.sh" write --wiki-root "$_wiki" | grep -q '^WIKI_MANIFEST_WRITE=written$' || ok=0
  m_sha=$(_sha "$_wiki/.wiki-manifest.json")
  _bootstrap
  [ "$(_sha "$_wiki/.wiki-manifest.json")" = "$m_sha" ] || ok=0
  if grep -q '^WIKI_BOOTSTRAP_CREATED=.*wiki-manifest' <<<"$_OUT"; then ok=0; fi
  _teardown
  [ "$ok" = "1" ]
}

# ── test: no WIKI_ROOT, no manifest anywhere ────────────────────────────────
test_manifest_not_written_without_wiki_root() {
  _setup
  mkdir -p "$_ws/cwd"
  set +e
  _OUT=$(cd "$_ws/cwd" && env -u WIKI_ROOT bash "$BOOTSTRAP" 2>&1)
  set -e
  local ok=1
  [ -z "$(find "$_ws" -name '.wiki-manifest.json')" ] || ok=0
  grep -q '^WIKI_BOOTSTRAP_STATUS=skipped$' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── test: #1025, every scaffolded content file has type and description ────
# and writes its dates unquoted, so a stricter wiki lint can read them.
test_scaffold_type_description() {
  _setup
  _bootstrap
  local ok=1 f
  for f in glossary.md app/navigation.md app/knowledge.md; do
    grep -qE '^type: [a-z-]+$' "$_wiki/$f" || ok=0
    grep -qE '^description: .{10,}$' "$_wiki/$f" || ok=0
    grep -qE '^verified_at: [0-9]{4}-[0-9]{2}-[0-9]{2}$' "$_wiki/$f" || ok=0
  done
  _teardown
  [ "$ok" = "1" ]
}

# ── run ──────────────────────────────────────────────────────────────────────

FILTER="${1:-}"
for t in test_full_scaffold test_index_schema test_glossary_frontmatter \
  test_noop_existing_wiki test_partial_scaffold test_noop_unset_wiki_root \
  test_wiki_root_env_var test_decisions_index_matches_adr_store_shape \
  test_term_drift_clean test_term_drift_violation \
  test_term_drift_ignores_glossary_itself test_app_files_scaffolded \
  test_app_files_left_alone test_app_files_added_to_existing_wiki \
  test_app_rows_match_table_shape test_app_rows_not_duplicated_when_linked \
  test_scaffold_clean_for_wiki_check test_scaffold_type_description \
  test_foreign_index_not_edited test_manifest_for_wiki_with_headings \
  test_manifest_not_for_foreign_folder test_manifest_existing_left_alone \
  test_manifest_person_marks_older_wiki \
  test_manifest_not_written_without_wiki_root; do
  if [ -n "$FILTER" ] && [[ "$t" != *"$FILTER"* ]]; then continue; fi
  _run "$t" "$t"
done

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
