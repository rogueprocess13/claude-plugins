---
name: ticket-env-check
description: Validates all environment variables and CLAUDE.md fields required by the ticket-auto-pipeline. Run after first install, or when pipeline commands fail with auth/configuration errors.
---

# Ticket Environment Check

Validates everything the pipeline needs: API keys, tokens, and project-specific CLAUDE.md fields.

## Usage

```
/ticket-env-check
```

No arguments. Run from the project directory containing `CLAUDE.md`.

## Execution

### Step 1 — Run the check

Write `env-check.sh` output to a temp file (stdout truncates). Uses the installed plugin version, else the synced `~/.claude/skills/lib/` copy. `READINESS_PLAYWRIGHT_LAUNCH=true` adds a real browser-launch probe (`PLAYWRIGHT_LAUNCH` rows).

```bash
OUT=$(mktemp) # private 0600 file, never a fixed /tmp name
ENV_CHECK=""
# Installed, else newest cached, version (#468).
if [ -f ~/.claude/skills/lib/plugin-cache.sh ]; then
  source ~/.claude/skills/lib/plugin-cache.sh
  ENV_CHECK=$(tap_cache_find ticket-auto-pipeline lib/env-check.sh)
fi
if [ -z "$ENV_CHECK" ] && [ -f ~/.claude/skills/lib/env-check.sh ]; then
  ENV_CHECK=~/.claude/skills/lib/env-check.sh
fi
if [ -n "$ENV_CHECK" ]; then
  READINESS_PLAYWRIGHT_LAUNCH=true bash "$ENV_CHECK" --summary-file "$OUT" || true
else
  echo "env-check.sh not found — reinstall the plugin"
fi
[ -s "$OUT" ] && cat "$OUT" || echo "OUTPUT_FILE_MISSING"
rm -f "$OUT"
```

### Step 2 — Display as table

Parse the `---BEGIN_VARS---` / `---END_VARS---` block from the output above.

- First pipe-delimited row is the header — use as column names, do NOT render it as a data row.
- `ROWCOUNT=N` line is metadata — parse N, do NOT render it as a data row.
- Render ALL remaining data rows as a markdown table with columns: **Name**, **Status**, **Value**, **Location**, **Note**.

After rendering, count the data rows you rendered:
- If count equals N: state "Rendered N of N rows." below the table.
- If count does not equal N: immediately re-render the table including ALL rows regardless of status, then re-count.
  - If re-rendered count equals N: state "Rendered N of N rows."
  - If re-rendered count still does not equal N: print the raw file content verbatim and state "WARNING: rendered X of N rows — raw output above."

If `ROWCOUNT=` line is absent from the file, treat this as truncation and print the raw file content verbatim.

### Step 3 — Offer discovery for missing/warn values

Count vars with status `missing` or `warn` from the parsed table. If none, skip this step.

If any exist, tell the user: **"N variable(s) need attention. I can try to discover values for some of them. Attempt discovery?"**

Vars that are **discoverable** (can search for candidate values):

| Status | Var | Discovery method |
|--------|-----|------------------|
| missing | `UAT_URL` | Search sibling CLAUDE.md files under `$REPOS_ROOT` for `UAT_URL` |
| missing/warn | `LOCAL_URL` | Check common dev ports (`ss -tlnp` for :3000, :5173, :8080, :4200) and `package.json` dev/start scripts |
| warn | `SLACK_CHANNEL` | Search sibling CLAUDE.md files under `$REPOS_ROOT` for `SLACK_CHANNEL` |
| warn | `WIKI_ROOT` | Find directories named `wiki` under `$REPOS_ROOT` and search CLAUDE.md files for `WIKI_ROOT` |
| warn | `BE_TEST_CMD` | Check `package.json` test script and `Makefile`/`justfile` test targets |
| missing/warn | `HOOKS_CONFIGURED` | Use `update-config` to add `token-tracker-start.sh` to SubagentStart and `token-tracker.sh` to SubagentStop in **project** `.claude/settings.json` (scoped — only fires in this repo). If status is `warn`, hooks exist at user level — move them to project level. Run: `/update-config "add token-tracker-start.sh to SubagentStart and token-tracker.sh to SubagentStop in project .claude/settings.json"` |

Vars that require **manual setup** (secrets — cannot discover):

| Status | Var | Where to get it |
|--------|-----|-----------------|
| missing | `LINEAR_API_KEY` | Linear → Settings → API → Create personal API key |
| missing | `ANTHROPIC_AUTH_TOKEN` | Your LLM provider's API key page |
| missing | `GITHUB_PERSONAL_ACCESS_TOKEN` | GitHub → Settings → Developer settings → Personal access tokens |
| warn | `TICKET_AUTONOMY` | `auto` (no hold for complexity), `semi-auto` (complex tickets wait for a person) or `manual`, in `settings.local.json` |

**Linear labels.** With `LINEAR_API_KEY` loaded, the check also reports `LINEAR_TEAM` and one `label:<name>` row per label the board driver projects (`needs-info`, `needs-adr`, `rejected`, `reviewed`). The driver never creates a label, so a missing one makes that event's board projection fail. If any `label:` row is `missing`, ask: **"N Linear label(s) missing in team {TEAM}: {names}. Create them?"** On yes, re-run Step 1's block with `--create-labels` added to the `bash "$ENV_CHECK"` call and show the `label:` rows again. That is the only write this skill makes, and only after the user agrees. A `LINEAR_TEAM` `warn` means several teams are visible: the user sets `LINEAR_TEAM_ID` (key, name or id).

If the user agrees to discovery, run the relevant discovery commands for each discoverable var. Present each candidate value and ask the user to confirm before applying. **Do NOT write to files** — the user handles the actual edits.

**DO NOT write any files.** Apart from label creation the user agreed to, this skill is read-only. The user decides what to set and where.
