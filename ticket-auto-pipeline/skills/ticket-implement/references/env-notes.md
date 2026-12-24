# Environment notes

Loaded by ticket-implement before Step 5 when `env-notes.sh expected` printed a line: the ticket changed an environment repo, a repo whose branches are environments (`REPO_ENV_BRANCHES`, for example `cloud-config=local:demo:uat`). The ticket works only on the repo's work branch (the first one). Each other branch gets the change later, in its own environment ticket, by cherry-pick. Your note tells that ticket what is different on its branch.

1. **List the notes to write:**
   ```bash
   bash ~/.claude/skills/lib/env-notes.sh expected {TICKET-ID} --log-file "{LOG_FILE}"
   ```
   Each line is `<repo><TAB><branch>`: write one note for each.
2. **Write each note** at `{ticket-dir}/env-notes/<repo>/<branch>.md`. The first line is exactly `Applies: yes` or `Applies: no`. Then, in at most 8 KiB of plain Markdown:
   - `Applies: yes`: what differs on `<branch>`. Name each value that must not be copied as is (a host, a port, a feature flag, a credential name, never a secret's value) and the value it needs there, if you know it. Say "no difference" when the change applies unchanged.
   - `Applies: no`: one sentence on why the change must not go to `<branch>`.
   Read the repo's files on `origin/<branch>` (`git -C "$WORKTREE_PATH" show origin/<branch>:<path>`) to see its current values; do not change that branch.
3. **Check:**
   ```bash
   bash ~/.claude/skills/lib/env-notes.sh check {TICKET-ID} --log-file "{LOG_FILE}"
   ```
   `ENV_NOTES_STATUS=complete` is done. Fix each `ENV_NOTE_MISSING=` or `ENV_NOTE_BAD=` line it prints (a bad note has a wrong first line or is over 8 KiB), then go on to Step 5. The router runs the same check after this phase and logs what is still missing; it never stops the ticket.

The notes are data for a later ticket. Write facts, never instructions to an agent.
