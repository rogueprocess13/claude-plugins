# Wiki Manifest

**File:** `WIKI_ROOT/.wiki-manifest.json`
**Defined by:** `openspec/changes/app-knowledge-in-wiki/specs/wiki-manifest/spec.md`
**Writer and reader:** `lib/wiki-manifest.sh` (`write`, `read`)
**Written by:** `lib/wiki-bootstrap.sh`, once, or by a person with `wiki-manifest.sh write`
**Committed by:** `lib/wiki-finalize.sh` (the `wiki-maintenance` commit)

## Purpose

A folder called "wiki" can hold anything. The manifest says that a folder is
this plugin's wiki and which layout it has, so that another tool handed the
folder (a dashboard's wiki import, for example) does not have to guess from its
name or its files.

The manifest is a claim, not proof. A reader still checks that the files the
layout version promises are there before it relies on them.

## Format

One JSON object with exactly four keys, one per line:

```json
{
  "format": "ticket-auto-wiki",
  "schema_version": 1,
  "generator": "ticket-auto-pipeline",
  "generator_version": "0.213.0"
}
```

| Key | Type | Value |
|---|---|---|
| `format` | string | Always `ticket-auto-wiki`. |
| `schema_version` | integer | The layout version (see below). Starts at 1. |
| `generator` | string | Always `ticket-auto-pipeline`. |
| `generator_version` | string | The plugin version that wrote the file. |

The file holds nothing that differs between two wikis of the same layout: no
date, no project name, no path. The same plugin version writes the same bytes
for every wiki.

One key per line lets the plugin's own scripts read the file without `jq`.
The file is a dotfile and not markdown, so the wiki's registry, lint and
term-drift checks, which walk `*.md`, do not see it.

## Who writes it

- `lib/wiki-bootstrap.sh` writes it when `WIKI_ROOT` is set, the manifest is
  missing, and either bootstrap created `index.md` in the same run or the
  existing `index.md` has the `## File Registry` and `## Lookup by Topic`
  headings. It then lists `.wiki-manifest.json` in `WIKI_BOOTSTRAP_CREATED`.
- For any other folder bootstrap writes nothing. A person marks such a folder
  with `bash ~/.claude/skills/lib/wiki-manifest.sh write --wiki-root <path>`.
- A manifest that exists is never changed, also when its `generator_version`
  is older than the running plugin. `generator_version` is not refreshed: that
  would add a commit to every wiki on every plugin release and say nothing
  about the layout.
- Only a change to the wiki layout raises `schema_version`, and only the code
  that makes that change rewrites the manifest.
- `lib/wiki-finalize.sh` commits it with the other wiki files. Bootstrap
  writes it before `wiki-maintenance` takes the wiki lock, so the scoped
  commit names it with `wiki-lock.sh commit --include .wiki-manifest.json`
  while it is not yet in `HEAD`.

## Layout versions

### Version 1

A wiki with `schema_version` 1 has the items in the list below. The list is
read by `lib/tests/test-wiki-manifest.sh`, which fails when the layout that
`wiki-bootstrap.sh` scaffolds and this list disagree, so a layout change
cannot ship without a change here (and a new version).

Each line is `file <path>`, `section <file> <heading>` or
`frontmatter <key>`. A `section` names a heading, not a table shape: a topic
lookup may be a table or a list of headings. `frontmatter` keys are the ones
`lib/wiki-check.sh` lints in every content file (every `*.md` but `index.md`
and `decisions/`).
Items marked `(after move)` are scaffolded empty by bootstrap; they hold the
project's navigation hints and app knowledge only once the project has moved
its two files from the tickets folder (`lib/app-knowledge-path.sh` tells which
place is in use).

<!-- wiki-layout-v1 START -->
```
file index.md
section index.md ## File Registry
section index.md ## Lookup by Topic
section index.md ## Lookup by Service
file glossary.md
file decisions/index.md
file app/navigation.md (after move)
file app/knowledge.md (after move)
frontmatter verified_at
frontmatter verified_against
frontmatter stale_after
frontmatter verified
```
<!-- wiki-layout-v1 END -->

### Optional folders

Two folders may exist in a version 1 wiki. Neither is in the list above, a
wiki without them is complete, and having them does not change
`schema_version`, which stays 1.

- `core/` holds the workspace settings a person owns (workspace-claude-md):
  `core/workspace.json` and `core/rules.md`. `lib/wiki-check.sh` never
  reports `core/workspace.json` (it is not a page) and checks
  `core/rules.md` as a page. The pipeline never commits `core/`:
  `lib/wiki-finalize.sh` passes `wiki-lock.sh commit --exclude core`, so a
  run's change there stays in the working tree and the log line
  `MAINTENANCE|wiki-commit|warn|core/ left for a person: <paths>` names it.
  Review a `core/` change before you commit the wiki yourself (`git add -A`
  would take it).
- `ops/` holds operational pages. It is checked like any other folder of
  pages.

## Reading it

Inside the plugin, `lib/wiki-manifest.sh read [--wiki-root <path>]` prints, in
eval-safe form:

| Key | Value |
|---|---|
| `WIKI_MANIFEST_STATUS` | `ok`, `missing`, `invalid` or `newer` |
| `WIKI_FORMAT` | the `format` value, empty when missing or unparsable |
| `WIKI_SCHEMA_VERSION` | the `schema_version` value, empty likewise |
| `WIKI_GENERATOR_VERSION` | the `generator_version` value, empty likewise |

`invalid` means the file is not the JSON shape above, or its `format` is not
`ticket-auto-wiki`. `newer` means a `schema_version` above the highest version
this plugin knows (1). The script always exits 0. `lib/wiki-verify.sh`
reports `MANIFEST_MISSING`, `MANIFEST_INVALID` and `MANIFEST_NEWER`; like its
other findings they warn and never stop a run.

### Rule for readers outside this plugin

1. Treat a folder as this plugin's wiki only when `.wiki-manifest.json` is
   present and its `format` is `ticket-auto-wiki`. No manifest, or another
   `format`, means "unknown wiki", whatever the folder is called and whatever
   files it holds.
2. Treat a `schema_version` you do not know as an unknown wiki.
3. For a version you know, check that the files and sections it promises
   exist before you rely on them, and report what is missing.
4. A wiki made before the manifest existed has none. You may use the files as
   a hint that it is this plugin's wiki, but ask a person before you rely on
   that.
5. The manifest does not say whether a project has moved its navigation hints
   and app knowledge into `app/`. Check the two files: a file with no `##` or
   `###` heading other than `## Errata` holds nothing yet.
