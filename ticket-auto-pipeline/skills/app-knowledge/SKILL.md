---
name: app-knowledge
description: Reference knowledge base for the project app's business rules, user roles, UI behaviour, and system conventions, built up during ticket work. Use this as a lookup when browsing the site via Playwright or when reasoning about role-based behaviour. Not an interactive skill — read this file directly when you need context about how the app works. Companion: /nav-hints for click-by-click navigation paths.
---

# App Knowledge

The project's copy is `APP_KNOWLEDGE_FILE` from
`eval "$(bash ~/.claude/skills/lib/app-knowledge-path.sh)"` (never build the path). It may be
missing or empty: never assume it holds role rules. It has one `##` section per feature area
(`### Roles: {roles}` and `### {Topic}` rules, each with `Rule` and `Learned from`), and a
`## Errata` section of newer rules not folded in yet: read those too.

To add a rule: with `APP_KNOWLEDGE_HOME=wiki`, append a `role rule` or `app rule` erratum under
`## Errata` (`### {TICKET-ID} — role rule: {Feature area}` then `Roles`, `Rule`, `Date`; or
`— app rule:` with `Topic`) and edit nothing else; `wiki-maintenance` folds it in. With
`APP_KNOWLEDGE_HOME=tickets`, add it to its feature-area section in the file.
