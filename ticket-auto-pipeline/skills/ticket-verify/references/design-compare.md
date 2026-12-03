# ticket-verify — design compare

Read only when Step 1j's condition holds: the ticket's `## Design reference` names design files and `VERIFY_MODE=browser`. A ticket with no section, or with `**Design:** none — <reason>`, has no design compare.

The criteria say what the screen must do and show. The design says where things sit. This step checks where things sit, so a page with the right text in the wrong layout does not pass. It compares layout only: which regions are there, their order and placement, what stays fixed. Never compare pixels, colours, fonts or spacing. Wireframes are not drawn to that precision.

Run it after the last criterion of Step 4b and before Step 5. On a `--from-step` resume, run it again from the start. `init` keeps the regions already marked.

## 1. Prepare the folder

```bash
source ~/.claude/skills/lib/ticket-env.sh {TICKET-ID}
bash ~/.claude/skills/lib/design-ref.sh init "{ticket-dir}"
```

It prints `DESIGN_COMPARE_DIR=` (`{ticket-dir}/artifacts/design-compare`), one `DESIGN_COPY=` per design file it copied there, one `DESIGN_FILE_MISSING=` per design file it could not find (paths are relative to the project's `DESIGN_ROOT`), one `DESIGN_FILE_REFUSED=` per path it would not read (outside `DESIGN_ROOT`, or not an image, HTML or PDF file), and `DESIGN_CHECKLIST=`. The checklist has one row per region of the ticket's table, numbered from 1, with its decision: `match`, `deviate` or `defer`.

Never open a refused path yourself. If every design file is missing or refused, mark no region. Write `Design compare: no design file found (<paths>)` under `### Evidence`, and go on to Step 5. PR review then shows the `match` regions as not checked.

## 2. Two screenshots per changed screen

A changed screen is a page the Navigation Path or a criterion reaches that this ticket changes. For each one, reach it by clicking, as in Step 4. Never type a URL. Then:

1. Call `mcp__playwright__browser_resize` with `width` 1280 and `height` 800. Wait for settle (Step 4). Call `mcp__playwright__browser_take_screenshot` with `filename` set to `design-{TICKET-ID}-{screen}-1280.png`. `{screen}` is a short lower-case name for the page, for example `checkout`.
2. Call `mcp__playwright__browser_resize` with `width` 390 and `height` 844. Wait for settle. Take `design-{TICKET-ID}-{screen}-390.png` the same way.
3. Copy both files from the path the tool reports:

```bash
cp "<path reported by browser_take_screenshot>" "{ticket-dir}/artifacts/design-compare/"
```

4. Resize back to `width` 1280 and `height` 800 before the next screen or step.

Take viewport screenshots: do not set `fullPage`, so anything fixed to the bottom of the screen stays visible. Never take a screenshot while a password field is visibly filled in.

## 3. Mark each region

Read each `DESIGN_COPY` file: an image with the Read tool, an HTML wireframe as text. Then look at your screenshots of the same screen. For each checklist row, decide one result:

| Decision in the ticket | Result |
|---|---|
| `match` | `present` when the region is there in the same place as in the design (left or right, above or below, in the same order, fixed or scrolling) at the width the design shows. `missing` when it is not there. `deviate` when it is there but placed differently. |
| `deviate: <reason>` | `deviate` when it differs in the way the reason says. `present` when it was built as in the design after all. |
| `defer: <what shows instead>` | `defer` when the stated replacement shows. `missing` when neither shows. |

When the picture does not settle it, read positions with `mcp__playwright__browser_evaluate` (read-only), for example `getBoundingClientRect()` of the two regions, or their order in the DOM. Record each result with one line saying what you saw and at which width:

```bash
bash ~/.claude/skills/lib/design-ref.sh mark "{ticket-dir}" <n> <present|missing|deviate|defer> "<what you saw, e.g. at 390px Cancel and Continue scroll with the page>"
```

Write results only through `mark`. Never edit `checklist.tsv` by hand.

## 4. Verdict and report

- A `match` region marked `missing` or `deviate` fails verify like a failed criterion. Name it in the failure report and in the REMEDIATION_BRIEF, with its row number, what the design shows, what you saw and both screenshot paths. PR review fails the same region again from the checklist (`design-ref.sh review`), so it is never dropped.
- A `deviate` or `defer` region that shows what the ticket says it does is not a failure. Neither is a region whose design file was missing.
- Under `### Evidence` in the report (Step 6 or 7b), add a **Design compare** block. List the screenshots and design copies in `artifacts/design-compare/`, then a table of every region: number, region, decision, result, and the note you gave `mark`.
