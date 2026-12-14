---
name: nav-hints
description: Navigation hint lookup for browser-based ticket work. Returns exact click-by-click paths to reach feature areas without direct URL navigation (which breaks Angular session state). Use when ticket-verify or ticket-reproduce needs to navigate the app, or when the user asks "how do I get to X in the app".
---

# Nav Hints

The argument is an area name (e.g. `orders`). Return the click path to reach it. **Never use `page.goto()` for in-app navigation**: the app loses session state on a full reload.

## Arguments

| Usage | Purpose |
|-------|---------|
| `/nav-hints <area>` | Return the click path for `<area>`. Fuzzy matches if exact not found. |
| `/nav-hints add` | Record a new hint (asks for area, path, steps, ticket). |
| `/nav-hints list` (or none) | Print all known areas. |

## Step 1 — Load the hints file

From the tickets folder (the path comes from the script, never from you):

```bash
eval "$(bash ~/.claude/skills/lib/app-knowledge-path.sh)"
echo "APP_NAV_FILE=$APP_NAV_FILE HOME=$APP_KNOWLEDGE_HOME REASON=$APP_KNOWLEDGE_REASON"
cat "$APP_NAV_FILE" 2>/dev/null
```

`REASON=not-moved`: warn that the hints are still in the tickets folder although `WIKI_ROOT` is set. Every `##` other than `## Errata` is a hint. A `new hint` or `failed hint` erratum under `## Errata` is one too, newer than its area's entry (`Working steps` replace the steps; `none found`: the hint is dead).

## Step 2 — Match the area

If `<area>` provided:
- Exact match on the area (case-insensitive), entry or erratum → return that hint.
- Partial/fuzzy match → list candidate areas, ask user to pick.
- No match → report "No hint for '{area}'. Known areas: {list}. Use `/nav-hints add` after successful navigation to record it."

If `add`: ask for the area, its URL pattern (e.g. `/orders/{id}`), the clicks from the nav bar and the ticket id. Then:
- `HOME=wiki`: append a `new hint` erratum at the end of the file under `## Errata` (add the heading if missing), in ticket-verify's navigation reference form: `### {TICKET-ID} — new hint: {Area}` (em dash), then `Path`, `Steps`, `Date`. Edit nothing else, commit nothing: `wiki-maintenance` folds it in.
- `HOME=tickets`: append one entry in the format below.

If `list`: print every known area and its path.

## Step 3 — Return the path

Print the hint's area, `Path`, numbered `Steps` and `Learned from` (an erratum: its ticket id). Callers click these steps verbatim.

## Hints file format

In wiki mode `wiki-maintenance` owns the file: skills only append errata. In tickets mode a new file starts with this header, one `##` entry per hint:

```markdown
# Navigation Hints — {PROJECT_NAME}

Learned during ticket verification and reproduction. Add one with `/nav-hints add`.

## {Area Name}
- **Path:** `{URL pattern}`
- **Steps:**
  1. {click, e.g. "Orders" in the nav bar}
- **Last verified:** {YYYY-MM-DD}
- **Learned from:** {TICKET-ID}
```
