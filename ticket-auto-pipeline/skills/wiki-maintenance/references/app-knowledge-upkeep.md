# wiki-maintenance — Step 2b: fold app-knowledge errata

Read by Step 2b for an erratum under `## Errata` in `{WIKI_ROOT}/app/navigation.md` (navigation
hints) or `{WIKI_ROOT}/app/knowledge.md` (app knowledge). These two files have their own entry
formats and fold rules, given here; the gap-fix patterns of the flow files do not apply to them. A project
with no `WIKI_ROOT` keeps the files in the tickets folder, where writers append to them directly
and this skill does not run.

## Contents

- Erratum heading
- Erratum forms: new hint, verified, failed hint, role rule, app rule
- navigation.md format
- Folding hint errata
- knowledge.md format
- Folding rule errata
- After folding

## Erratum heading

Every erratum is one `###` heading under the file's `## Errata` section, followed by `- **Key:**`
lines. `## Errata` is the last section of the file. The heading has exactly this form:

```
### {TICKET-ID} — {kind}: {name}
```

- `{TICKET-ID}` is the ticket that learned the fact (for example `ABC-47`).
- The separator is a space, an em dash (U+2014) and a space.
- `{kind}` is one of `new hint`, `verified`, `failed hint` (in `navigation.md`) or `role rule`,
  `app rule` (in `knowledge.md`).
- `{name}` is the hint's area (navigation.md) or the rule's feature area (knowledge.md).
- Dates are `YYYY-MM-DD`.

An erratum whose kind is not one of these five, or that lacks a required key, is unclear: mark it
`<!-- UNCLEAR: {why} -->` and leave it (SKILL.md Notes).

## Erratum forms

**New hint** (navigation.md). A page was reached that had no hint. All keys required.

```markdown
### {TICKET-ID} — new hint: {Area}
- **Path:** `{URL pattern, e.g. /invoice/{id}}`
- **Steps:**
  1. {click, starting from the nav bar}
  2. {click}
- **Date:** {YYYY-MM-DD}
```

**Verified** (navigation.md). A hint's steps reached its page. All keys required.

```markdown
### {TICKET-ID} — verified: {Area}
- **Date:** {YYYY-MM-DD}
```

**Failed hint** (navigation.md). A hint's steps did not reach its page. `Seen`, `Working steps`
and `Date` are required; `Working path` only when the page's URL pattern differs from the hint's.
With no working path found, `Working steps` is the literal `none found`.

```markdown
### {TICKET-ID} — failed hint: {Area}
- **Seen:** {where the hint's steps led instead, one line}
- **Working path:** `{URL pattern}`
- **Working steps:**
  1. {click}
  2. {click}
- **Date:** {YYYY-MM-DD}
```

**Role rule** (knowledge.md). What a set of roles may and may not do in one feature area. All keys
required. `Roles` lists the authority names as the app spells them (for example `ROLE_ADMIN`),
comma separated.

```markdown
### {TICKET-ID} — role rule: {Feature area}
- **Roles:** {ROLE_A}, {ROLE_B}
- **Rule:** {one or two sentences}
- **Date:** {YYYY-MM-DD}
```

**App rule** (knowledge.md). A business rule, a state, a UI behaviour or a quirk of one feature
area that is not about roles. All keys required. `Topic` is a short title for the rule.

```markdown
### {TICKET-ID} — app rule: {Feature area}
- **Topic:** {short title}
- **Rule:** {one or two sentences}
- **Date:** {YYYY-MM-DD}
```

## navigation.md format

Text before the first `##` heading (title, the note that this skill owns the file) is kept as it
is. Then one entry per page, then `## Errata`:

```markdown
## {Area}
- **Path:** `{URL pattern}`
- **Steps:**
  1. {click, starting from the nav bar; never a direct URL load}
  2. {click}
- **Last verified:** {YYYY-MM-DD}
- **Learned from:** {TICKET-ID}, {TICKET-ID}
```

- Every `##` heading other than `## Errata` is a hint. Area names are unique.
- `Last verified` is the one date this skill writes into the wiki: it is how `lib/wiki-check.sh`
  finds a hint nobody has checked for a while. The Step 1 style rule's "no dates" does not apply
  to it.
- `Learned from` lists each ticket id once, in the order they were added.
- An entry in the older tickets-folder form (`How to reach` and `Date`) is read as `Steps` and,
  for want of a check, has no `Last verified`. Rewrite it in this form when you touch it, without
  inventing a `Last verified` date.

## Folding hint errata

Match a hint by area: same name after trimming, case ignored. Apply the errata in `Date` order,
oldest first; on the same date, in file order.

- **New hint.** No hint with that area: add a `## {Area}` entry just above `## Errata`, with the
  erratum's Path and Steps, `Last verified` = its Date and `Learned from` = its ticket. A hint with
  that area exists: replace its Steps (and Path, when the erratum's differs), set `Last verified`
  to the later of the two dates, add the ticket to `Learned from`.
- **Verified.** Set the hint's `Last verified` to the later of its date and the erratum's. Do not
  add the ticket to `Learned from`: checking a hint is not learning it. No hint with that area:
  delete the erratum, nothing to refresh.
- **Failed hint.** With working steps: replace the hint's Steps (and Path, when a `Working path`
  is given), set `Last verified` to the erratum's Date and add the ticket to `Learned from`. With
  `none found`: remove the hint entry. No hint with that area: with working steps, fold it as a
  new hint; with `none found`, delete the erratum.
- **Same page twice.** After the errata are folded, look over the whole file: two hints whose
  `Path` is the same (backticks and surrounding spaces ignored) are one page. Keep one entry: the
  area name and Steps of the one with the later `Last verified` (on a tie, the one higher in the
  file), the later `Last verified`, and the ticket ids of both under `Learned from`.

## knowledge.md format

Text before the first `##` heading is kept as it is. A `## Environments` section, when present,
is the environment table and not a feature area. Every other `##` heading other than `## Errata`
is one feature area:

```markdown
## {Feature area}

### Roles: {ROLE_A}, {ROLE_B}
- **Rule:** {what these roles may and may not do here}
- **Learned from:** {TICKET-ID}, {TICKET-ID}

### {Topic}
- **Rule:** {a business rule, state, UI behaviour or quirk}
- **Learned from:** {TICKET-ID}
```

- A role rule's heading is `Roles:` and the role names sorted (`LC_ALL=C` order) and comma
  separated, so one role set has one heading.
- Rules carry no dates and no struck-through or "superseded" text. Git keeps the history.

## Folding rule errata

Match the feature area by name, after trimming, case ignored. No section for it: add
`## {Feature area}` just above `## Errata` (after `## Environments` when that is last).

- **Role rule.** Sort the erratum's roles. A `### Roles: …` rule with the same role set exists:
  replace its Rule text with the erratum's and add the ticket to `Learned from` (both ids stay).
  None: add `### Roles: {sorted roles}` with the Rule and the ticket. When the new rule says the
  opposite of a rule for another role set in the same area that shares a role, rewrite that rule
  so the two agree with the newer one, and add the ticket to it too.
- **App rule.** A `### {Topic}` rule with the same topic (case ignored) exists: replace its Rule
  text and add the ticket. None: add it.
- Never keep the replaced text, crossed out or otherwise.

## After folding

- Delete each erratum you folded (SKILL.md Step 2c). Remove `## Errata` when it is empty.
- When the file has frontmatter, set `verified_at` to today; leave its other keys.
- Change nothing in either file outside the entries the errata touched, except the same-page
  merge above.
- Count hint and rule errata with the other errata in the Step 5 report.
