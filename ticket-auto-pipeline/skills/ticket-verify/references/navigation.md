# ticket-verify — navigation target and hints

Read only when the Step 1.7b condition holds: `VERIFY_MODE=browser`. It holds where the navigation target comes from (Steps 1.7b and 2a), how to reach a page the route map knows but no hint covers (Step 4), and every write to the navigation file (Steps 3b, 4 and 4a). The paths are the ones Step 1a printed: `APP_NAV_FILE`, `APP_KNOWLEDGE_FILE` and `APP_KNOWLEDGE_HOME`. Never build them yourself.

## Contents

- Navigation target
- Required authority
- Route but no hint
- Recording what navigation taught

## Navigation target

Take the first source that matches, and write it in the plan as `source: explicit`, `source: nav-hints` or `source: route-map`:

1. **explicit** — a path in notes.md `## Verification Readiness`, context.md, the ticket description or notes.md. It names the URL pattern only: the navigation itself is still done by clicks (Step 4), never by `page.goto()`.
2. **nav-hints** — an entry in the navigation file whose area matches the ticket's feature area (same words, case ignored). An erratum under its `## Errata` counts too and is newer than the entry above it: a `new hint` gives the steps for an area with no entry; a `failed hint` replaces the entry's steps with its `Working steps`, and with `none found` the entry is not used. Follow the hint's steps; use its `Path` only to confirm where you landed.
3. **route-map** — a row in a prescan route map. List them:
   ```bash
   ls "$REPOS_ROOT"/.ticket-auto/*/docs/ui-routes.md 2>/dev/null
   ```
   Each file has one table, `| Path | Component | Authorities | Source |`. Match the ticket's feature area, the screen it names and the component names in notes.md against the `Path` segments and the `Component` column. Record the matched `Path`, `Component` and `Authorities`. A path with a parameter (`:id`) needs an existing record: note which one.

No match in all three: there is no target, and Step 1.7b's warning applies (three-attempt budget). No route map file is never an error: skip source 3. Never guess a screen from a word in the ticket: the plugin knows no project's screens, routes or roles.

## Required authority

When the matched route's `Authorities` is not `-`, the user needs any one of them. Before the browser opens, compare them with the test user from Step 1.7a: the `roles` of that user's `test-users.json` entry, else the role the ticket names. If the user holds none of them, or their roles are unknown, write it in the plan:

```
**Required authority:** {Authorities} — test user {user} holds {roles, or "unknown roles"}: not held
```

and log `bash ~/.claude/skills/lib/plog.sh VERIFY pre-flight warning "Test user may lack {Authorities} for {Path}"`. It is a report, not a stop: continue, and let the criteria decide. When the user holds one, write `**Required authority:** {Authorities} — held`. With no route-map target, write `none known`.

## Route but no hint

When the source is `route-map`, start the first Step 4 attempt from the nearest parent route: drop segments from the end of the matched `Path` until one matches an area with a hint, and follow that hint; with none, start from the nav bar item whose label matches the first segment. From there, click links, tabs, menu items or row action icons toward the target. You have arrived when the URL matches the route's `Path` pattern and the page shows the route's component content. Each try counts against the three-attempt budget. On arrival, record the clicks as a new hint.

## Recording what navigation taught

Steps 3b, 4 and 4a record one of three things, with this ticket's id and today's date (`YYYY-MM-DD`):

- **new hint** — you reached a page that had no hint (the login form, as area `Login`, included), by any source.
- **verified** — you followed a hint and its page showed.
- **failed hint** — you followed a hint and it did not reach its page. Give the working path and steps when a later attempt reached the page, else `none found`.

**Wiki mode (`APP_KNOWLEDGE_HOME=wiki`).** Append one erratum per record at the end of `{APP_NAV_FILE}`, under `## Errata` (add that heading at the end first if it is missing: `grep -q '^## Errata' "{APP_NAV_FILE}" || printf '\n## Errata\n' >>"{APP_NAV_FILE}"`). Use exactly these forms, with an em dash in the heading; `wiki-maintenance` folds them in and leaves any other shape unfolded:

```markdown
### {TICKET-ID} — new hint: {Area}
- **Path:** `{URL pattern}`
- **Steps:**
  1. {click, starting from the nav bar}
- **Date:** {YYYY-MM-DD}

### {TICKET-ID} — verified: {Area}
- **Date:** {YYYY-MM-DD}

### {TICKET-ID} — failed hint: {Area}
- **Seen:** {where the hint's steps led instead, one line}
- **Working path:** `{URL pattern}`
- **Working steps:**
  1. {click}
- **Date:** {YYYY-MM-DD}
```

Leave out `Working path` when the page's URL pattern is the hint's. With nothing found, write `- **Working steps:** none found`. Never edit anything above `## Errata`, and never `git add` or commit the wiki: `wiki-maintenance` does that.

**Tickets mode (`APP_KNOWLEDGE_HOME=tickets`).** Edit `{APP_NAV_FILE}` itself (create it with the header in the nav-hints skill's § Hints file format when missing):

- new hint: append one entry.
  ```markdown
  ## {Area}
  - **Path:** `{URL pattern}`
  - **Steps:**
    1. {click, starting from the nav bar}
  - **Last verified:** {YYYY-MM-DD}
  - **Learned from:** {TICKET-ID}
  ```
- verified: set that entry's `Last verified` to today (add the line when missing).
- failed hint: rewrite the entry's `Steps` (and `Path`) with the working ones, set `Last verified` and add the ticket id to `Learned from`; with none found, delete the entry.

Then tell the user: `"Recorded navigation for '{Area}' ({new hint|verified|failed hint}) in {APP_NAV_FILE}."`
