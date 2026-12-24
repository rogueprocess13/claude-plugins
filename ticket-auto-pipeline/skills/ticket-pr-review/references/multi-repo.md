# Review a ticket with pull requests in several repositories

The ticket's requirements cover all its repositories, so one review reads every diff and gives one
verdict. `pr-set.sh list` printed one line per pull request: repository, number, state, base, head,
worktree, and `primary` on one of them. Follow the skill with these changes.

- **Step 3:** log `find-pr start` and the `pr-reviewed info begin` line as written (they start the review run), then do not search. `{owner}/{repo}`, `{number}`, `{baseRefName}`, `{headRefName}` and `{repo-slug}` are those of the `primary` line. Log `checkout-pr` once, with the primary's number only.
- **Step 4:** read every diff with `bash ~/.claude/skills/lib/pr-set.sh diff {TICKET_ID} --log-file "{LOG_FILE}" --record`. Leave out `--pr` and `--worktree`, and `--reviewed-commit` at Step 6b. It records the commits you review; no other commit is merged. A non-zero exit means a diff is missing: stop and report its message.
- **Step 4.5:** run it once per repository, with that line's worktree, base and head.
- **Step 5:** a requirement is ✅ when the diffs together address it. Start the requirement text of every ⚠️ or ❌ row with `[owner/repo]`, the repository where the change is needed. Put the same prefix, and nothing else, on such a row from `design-ref.sh`. Before Step 5.6 run `bash ~/.claude/skills/lib/pr-set.sh check-rows {TICKET_ID} --log-file "{LOG_FILE}" --rows "{ticket-dir}/pr-review-rows.tsv"` and fix the rows it names. Exit 3: a gap needs a change in a repository that is already merged. Run Step 5.6 with `--adr-block`, so a person decides, and report its message.
- **Step 5.5:** the question is about all the diffs together.
- **Step 6:** render as written, but post with `bash ~/.claude/skills/lib/pr-set.sh comment {TICKET_ID} --log-file "{LOG_FILE}" --body "{ticket-dir}/pr-review-comment.md"` in place of `gh api`. Start each suggested next step with its `[owner/repo]` too.
- **Steps 6a and 6b:** as written, with the primary's values. The Step 6b script checks every pull request of the set and then merges all of them, or none when a check fails. Exit 4: some are merged and some are not; its message names them, and the next run merges the rest. Never merge one yourself.
- **Step 7:** list every pull request and its state.
