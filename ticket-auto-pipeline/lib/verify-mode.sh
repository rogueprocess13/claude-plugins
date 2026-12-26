#!/usr/bin/env bash
# verify-mode.sh — the one home of ticket-shape (verification mode) detection
# (skill-deterministic-extraction 4).
#
# One classifier, one authority (decision 3 of skill-deterministic-extraction):
#
#   verify_mode_shape <text>
#     Prints the ticket's shape: browser | api-only | diff-only | build-only |
#     live-backend. First match wins:
#       1. an explicit "Verify mode: <shape>" field (bold or plain, or a
#          "## Verify Mode" section) — it overrides every heuristic;
#       2. browser: a browser signal is left once negated phrases ("No
#          screen", "no login"), code, paths and "open the PR" are dropped.
#          In a ticket that declares it has no screen ("No screen", "no UI",
#          "API only", "docs-only") only action words (click, button,
#          navigate, …) are a browser signal;
#       3. diff-only: "git-only" / "docs-only" / "diff-only", or "no UI"
#          together with "no API" or "no code" — nothing to run, only the
#          diff and the files to read;
#       4. api-only: the ticket says "API only";
#       5. live-backend: an infra/runtime keyword, or an explicit
#          "Test User: N/A" (plain or bold, either colon placement) together
#          with a full-stack environment;
#       6. build-only: a build-tool signal (mvn, gradle, pom.xml);
#       7. api-only: a weaker API signal — "no screen" / "no UI", curl, an
#          HTTP verb and a path, npm test, supertest, "Test User: None",
#          "Navigation Path: n/a";
#       8. browser: everything else (the default).
#     Live-backend is tested before build-only: a ticket can mention mvn or
#     pom.xml in passing while its acceptance criteria are runtime checks.
#
#   verify_mode_classify <text>
#     Prints the ticket-verify path the shape runs: browser | build-only |
#     live-backend. api-only runs the live-backend path (a running backend,
#     HTTP and test-command checks, no page); diff-only runs the build-only
#     path (no environment, file and diff checks). ticket-verify Step 1e runs
#     on it, and gate-check.sh Check 2.6 maps the same shape to a
#     prerequisite profile, so the gate never holds a ticket as one shape
#     while verify runs it as another.
#
#   verify_mode_text <plan-file> <ticket-dir> [description-file]
#     The text verify classifies: the plan, then context.md, then the
#     description, each without a `## Decisions` section. Both callers
#     build their input through it.
#
#   verify_mode_gate_profile <text> <has_nav_path> <has_test_user>
#     gate-check.sh Check 2.6: which prerequisites the plan must carry.
#     Prints browser | build-only | api-only | diff-only.
#       live-backend, api-only -> api-only (expected behaviour + environment
#                       setup)
#       build-only   -> build-only (a build command + a success outcome)
#       diff-only    -> diff-only (expected behaviour only)
#       browser      -> browser when the text has a browser signal, an
#                       explicit "Verify mode: browser", or the plan names a
#                       test user or a nav path; api-only when it has no
#                       signal of any kind (verify still runs a browser
#                       there; the gate does not demand a login and a page a
#                       pure backend change cannot supply).
#
# Change a regex here, never in a caller.
#
#   verify_mode_unit_override <ticket-dir> <env> <mode>
#     GitHub #773. Prints the number of criteria when a ticket whose
#     criteria are ALL `[unit]` would otherwise start the stack:
#     VERIFY_AC_TAGS=true, <env> is exactly `local`, <mode> is browser or
#     live-backend, and <ticket-dir>/context.md has at least one criterion,
#     every one `[unit]`. rc 1 (nothing printed) otherwise. The criteria are
#     read by verify-ac-tags.sh's vat_list (_dor_v2_ac_items): the same
#     reader and body ticket-verify Step 1i uses, so whenever this fires the
#     `[unit]` proof (references/ac-tags.md) is loaded too.
#
# CLI (ticket-verify Step 1e):
#   verify-mode.sh <TICKET-ID> --ticket-dir D [--root R] [--description-file F]
#                  [--env local|uat] [--no-log]
# Plan text: the ticket's simple-fix plan (ticket-dir.sh plan --type
# simple-fix), else D/notes.md; then D/context.md; then the description file.
# Prints VERIFY_MODE=<mode>, then VERIFY_SHAPE=<shape> when the shape is
# api-only or diff-only, and, unless --no-log, writes
# VERIFY|load-context|done|Context loaded, [shape=<shape>, ]mode=<mode>
# through plog.sh. When verify_mode_unit_override fires (only with
# `--env local`) it prints VERIFY_MODE=build-only and
# VERIFY_MODE_OVERRIDE=all-unit (no VERIFY_SHAPE), and logs one
# META|verify-mode-override|info line naming the declared or classified
# shape, then the load-context line with mode=build-only.
# An environment ticket (environment-branches D7: TICKET_ENV set, else the
# ticket manifest's `env` field) prints VERIFY_MODE=build-only and
# VERIFY_MODE_OVERRIDE=environment-ticket whatever the ticket says, and logs
#   META|verify-mode-override|info|environment ticket (env=<b>): mode=build-only, reason=environment-ticket
# then the load-context line with mode=build-only.
# Exit 0, 2 usage.
#
# The no-browser switch (plugin-repo-split D7): VERIFY_NO_BROWSER=true, for a
# host that runs no browser. Unset or any other value: nothing here changes
# anything. It acts on mode `browser` only; build-only and live-backend checks
# run as before.
#   verify_no_browser            rc 0 when the switch is on.
#   verify_browser_need <text> [TID] [ticket-dir]
#     Why the ticket's verify would run a browser: `stated` (its own
#     "Verify mode: browser"), `signal` (browser words in its text) or
#     `unplaced` (no mode stated and nothing places it; such a ticket counts
#     as browser). rc 1, nothing printed: the mode is not browser, the
#     ticket is an environment ticket (always build-only), or, with a
#     ticket dir, every criterion is [unit] and VERIFY_AC_TAGS=true.
#   verify_no_browser_reason     the one sentence for a hold or a refusal
#                                (held equal to fleetd's gate_hold.py).
#   verify_no_browser_note <need> [plan-file-name]
#     The reason and, for `unplaced`, why it counts as browser.
# gate-check.sh holds such a ticket at the entry gate (reason
# `verify-browser-forbidden`); nothing fails. The CLI below only warns
# (META|verify-no-browser|warn) when it meets one at VERIFY.
#   verify-mode.sh browser-check <reproduce|qa> [--from-auto]
#     For the skills that always use a browser. Switch off: exit 0, nothing
#     printed. Switch on: the note on stderr, exit 3; with --from-auto also
#     REPRODUCE|reproduce|done|BLOCKED through plog.sh and
#     REPRODUCE_RESULT=BLOCKED on stdout.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_VERIFY_MODE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Words that count as a browser signal when they stand in prose.
_VM_BROWSER_RE='\b(navigate|click|button|dropdown|screen|browser|playwright|snapshot|login|nav[- ]?bar)\b|\bopen(s|ed|ing)? (the |a |modal|dialog|page)\b'
# The subset that names an action on a page. These still count in a ticket
# that declares "no screen" for some of its criteria.
_VM_BROWSER_ACTION_RE='\b(navigate|click|button|dropdown|playwright|nav[- ]?bar)\b'
# What may follow a declaration ("No screen.", "API only:", "no UI, no API"):
# punctuation, the end of the line, or a joining word. "no UI changes" and
# "reaches the API only through the proxy" are not declarations.
_VM_DECL_END='([[:space:]]*([].,;:)(|"`*]|'"'"'|$)|[[:space:]]+(or|and|nor|is|are|to|at all|involved|exists?|needed|required)\b)'

# _verify_mode_norm <text> — a "## Test User", "## Navigation Path" or
# "## Verify Mode" heading gains a "<Heading>: <first body line>" line, so the
# planner's section form reads like the inline field form.
_verify_mode_norm() {
  awk '
    { print }
    pending != "" && $0 !~ /^[[:space:]]*$/ { print pending ": " $0; pending = "" }
    {
      h = tolower($0)
      if (h ~ /^#+[[:space:]]*(test user|navigation path|verify mode|verification mode)[[:space:]]*$/) {
        pending = $0
        sub(/^#+[[:space:]]*/, "", pending)
        sub(/[[:space:]]*$/, "", pending)
        if (tolower(pending) == "verification mode") pending = "Verify mode"
      }
    }
  ' <<<"${1:-}"
}

# _verify_mode_explicit <normalised text> — the ticket's own
# "Verify mode: <shape>" field (bold or plain, either colon placement, or the
# heading form), lower-cased; empty when absent or not a known shape. The
# first one in the text wins (the plan is read before context.md).
_verify_mode_explicit() {
  grep -ioE '\bVerify mode\*{0,2}[[:space:]]*:\*{0,2}[[:space:]]*`?(browser|api-only|build-only|diff-only|live-backend)\b' <<<"${1:-}" |
    head -1 | grep -ioE '(browser|api-only|build-only|diff-only|live-backend)$' | tr '[:upper:]' '[:lower:]' || true
}

# _verify_mode_prose <text> — the text browser words are counted in. Dropped
# first, because none of it says "a person uses a page" (GitHub #761):
#   the scorer's own "**Mode:** browser (verify: browser)" line in notes.md;
#   inline code, paths, file names, call names and branch slugs
#     (`navigate(path)`, /api/users/login, login.js, epic/…-login-and-art);
#   "open the PR" and its kin (a pull request, a file, a port, …);
#   negated browser words ("No screen", "no login", "no UI or login",
#     "without a browser").
_verify_mode_prose() {
  local noun='(screens?|ui|log-?ins?|browsers?|pages?|buttons?|click(s|ing)?|navigat(e|es|ing|ion)|playwright|dropdowns?|nav[- ]?bar|snapshots?)'
  sed -E \
    -e '/^[[:space:]]*\*\*Mode:\*\*/d' \
    -e 's/`[^`]*`/ /g' \
    -e 's#[A-Za-z0-9_.:-]*/[A-Za-z0-9_./:-]*# #g' \
    -e 's/[A-Za-z0-9_]+(-[A-Za-z0-9_]+){2,}/ /g' \
    -e 's/[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+/ /g' \
    -e 's/[A-Za-z_][A-Za-z0-9_]*\(/ (/g' \
    -e 's/\bopen(s|ed|ing)? ((the|a|an|its|their) )?((new|draft) )?(pull requests?|prs?|merge requests?|mrs?|issues?|tickets?|files?|terminals?|shells?|branch(es)?|ports?|sockets?|connections?)\b/ /Ig' \
    -e 's/\b(no|not|without|never)[[:space:]]+((a|an|any|the|user|web|app|application|manual|interactive|graphical|front-?end|ui|browser)[[:space:]]+){0,2}'"$noun"'\b([[:space:]]*(\/|,|\bor\b|\band\b|\bnor\b)[[:space:]]*((a|an|any|the)[[:space:]]+)?'"$noun"'\b)*/ /Ig' \
    <<<"${1:-}"
}

_vm_count() { # [-c] <regex> <text>: matching lines; -c makes it case-sensitive
  local flags=-ciE n
  [ "$1" = "-c" ] && {
    flags=-cE
    shift
  }
  n=$(grep $flags -- "$1" <<<"$2" || true)
  echo "${n:-0}"
}

# _verify_mode_signals <text> — prints
#   "browser build live na full api api_decl diff no_ui"
# counts. browser is counted in _verify_mode_prose's text. When the ticket
# declares that it has no screen (no_ui, api_decl or a diff declaration),
# only the action words count: an API ticket says "login" on every line, and
# a ticket that clicks a button on some criteria is still a browser ticket.
_verify_mode_signals() {
  local _signal_text _prose _b _bu _l _na _fs _api _decl _diff _noui _noapi _weak
  _signal_text=$(_verify_mode_norm "${1:-}")
  _prose=$(_verify_mode_prose "$_signal_text")
  _b=$(_vm_count "$_VM_BROWSER_RE" "$_prose")
  _bu=$(_vm_count '\b(mvn|maven|gradle|pom\.xml|build\.gradle|clean install|clean compile|clean package|mvn test|BUILD SUCCESS)\b' "$_signal_text")
  _l=$(_vm_count '\b(docker compose|eureka|circuit breaker|service.to.service|downstream failure|register(s|ed)? with)\b' "$_signal_text")
  # "**Test User:** N/A" (bold label, colon inside) and "**Test User**: N/A"
  # both count; the stars before "Test User" stay required.
  _na=$(_vm_count '\*\*?Test User\*{0,2}:?\*{0,2}\s*N/A' "$_signal_text")
  _fs=$(_vm_count '\b(docker compose|full stack)\b' "$_signal_text")
  _noui=$(_vm_count '\bno (screen|ui|gui|user interface)s?'"$_VM_DECL_END" "$_signal_text")
  _decl=$(_vm_count '\bAPI[- ]only'"$_VM_DECL_END" "$_signal_text")
  _diff=$(_vm_count '\b(git|docs?|documentation|diff|markdown)[- ]only'"$_VM_DECL_END" "$_signal_text")
  _noapi=$(_vm_count '\bno (API|(source )?code( changes?)?)'"$_VM_DECL_END" "$_signal_text")
  # "no UI" together with "no API" or "no code": nothing to run at all.
  [ "$_noui" -gt 0 ] && [ "$_noapi" -gt 0 ] && _diff=$((_diff + _noapi))
  # Weak API signals: they decide only when no browser signal is left.
  _weak=$(_vm_count '\bcurl\b|\b(npm|yarn|pnpm) (run )?test\b|\bsupertest\b|\b(Test User|Navigation Path)\*{0,2}[[:space:]]*:\*{0,2}[[:space:]]*(n/a|none|not applicable|—)' "$_signal_text")
  _api=$(_vm_count -c '\b(GET|POST|PUT|PATCH|DELETE) `?(https?://[^[:space:]/]+)?/[A-Za-z0-9_{:]' "$_signal_text")
  _api=$((_api + _weak + _noui + _decl))
  if [ "$_noui" -gt 0 ] || [ "$_decl" -gt 0 ] || [ "$_diff" -gt 0 ]; then
    _b=$(_vm_count "$_VM_BROWSER_ACTION_RE" "$_prose")
  fi
  echo "$_b $_bu $_l $_na $_fs $_api $_decl $_diff $_noui"
}

# verify_mode_shape <text> — browser | api-only | diff-only | build-only |
# live-backend. See the header for the order.
verify_mode_shape() {
  case $'\n'"${1:-}" in *$'\n## Decisions'*) set -- "$(_vm_text_without_decisions "${1:-}")" ;; esac
  case $'\n'"${1:-}" in *$'\n## Verification #'*) set -- "$(_vm_text_without_briefs "${1:-}")" ;; esac
  local _explicit _browser_signals _build_signals _live_backend_signals _test_user_na _env_full_stack _api _api_decl _diff
  _explicit=$(_verify_mode_explicit "$(_verify_mode_norm "${1:-}")")
  if [ -n "$_explicit" ]; then
    echo "$_explicit"
    return 0
  fi
  read -r _browser_signals _build_signals _live_backend_signals _test_user_na _env_full_stack _api _api_decl _diff _ <<<"$(_verify_mode_signals "${1:-}")"
  if [ "${_browser_signals:-0}" -gt 0 ]; then
    echo "browser"
  elif [ "${_diff:-0}" -gt 0 ]; then
    echo "diff-only"
  elif [ "${_api_decl:-0}" -gt 0 ]; then
    echo "api-only"
  elif [ "${_live_backend_signals:-0}" -gt 0 ] || { [ "${_test_user_na:-0}" -gt 0 ] && [ "${_env_full_stack:-0}" -gt 0 ]; }; then
    echo "live-backend"
  elif [ "${_build_signals:-0}" -gt 0 ]; then
    echo "build-only"
  elif [ "${_api:-0}" -gt 0 ]; then
    echo "api-only"
  else
    echo "browser"
  fi
}

# _verify_mode_of_shape <shape> — the ticket-verify path a shape runs.
_verify_mode_of_shape() {
  case "${1:-}" in
  api-only | live-backend) echo "live-backend" ;;
  diff-only | build-only) echo "build-only" ;;
  *) echo "browser" ;;
  esac
}

verify_mode_classify() {
  _verify_mode_of_shape "$(verify_mode_shape "${1:-}")"
}

verify_mode_text() {
  local plan="${1:-}" td="${2:-}" desc_file="${3:-}" description="" text
  if [ -n "$desc_file" ]; then
    description=$(_vm_file_without_decisions "$desc_file") || return 1
  fi
  text=$(
    _vm_file_without_decisions "$plan" || exit 1
    _vm_file_without_decisions "$td/context.md"
  ) || return 1
  printf '%s\n%s' "$text" "$description"
}

# ── `## Decisions` sections (planner-decisions-report D7) ─────────────────
# A planned body may carry a `## Decisions` section recording how decisions
# were settled. A bullet there ("Test User: None", "no UI", "API only")
# must never move the shape, so every text this file classifies, and the
# files verify-readiness.sh scores, drop it through _body_without_section
# (planned-ticket-body-check.sh). Text without the heading is unchanged,
# byte for byte.

# _vm_load_section_strip — 0 once _body_without_section is defined, sourcing
# planned-ticket-body-check.sh when no caller has; the caller's SCRIPT_DIR
# is kept.
_vm_load_section_strip() {
  declare -f _body_without_section >/dev/null 2>&1 && return 0
  [ -f "$_VERIFY_MODE_DIR/planned-ticket-body-check.sh" ] || return 1
  local _vm_sd_set="${SCRIPT_DIR+x}" _vm_sd="${SCRIPT_DIR:-}"
  # shellcheck source=/dev/null
  source "$_VERIFY_MODE_DIR/planned-ticket-body-check.sh" "" >/dev/null 2>&1 || true
  if [ -n "$_vm_sd_set" ]; then SCRIPT_DIR="$_vm_sd"; else unset SCRIPT_DIR; fi
  declare -f _body_without_section >/dev/null 2>&1
}

# _vm_file_without_decisions <file> — the file (cat), or, when it has a
# `## Decisions` heading line, its text without that section. rc 1, nothing
# printed: the file was refused (two-user deployment). What it says is then
# not known, and no caller may classify without it: an empty text reads as
# the loosest mode.
_vm_file_without_decisions() {
  local t file_view
  wz_view "$1" || return 1
  file_view="$_WZ_PATH"
  if grep -q '^## Decisions' "$file_view" 2>/dev/null && _vm_load_section_strip; then
    t=$(cat "$file_view" 2>/dev/null) || t=""
    _body_without_section "$t" "Decisions"
    echo
  else
    cat "$file_view" 2>/dev/null || true
  fi
}

# _vm_text_without_decisions <text> — the text without a `## Decisions`
# section; printed unchanged when it has no such heading line.
_vm_text_without_decisions() {
  case $'\n'"${1:-}" in
  *$'\n## Decisions'*)
    if _vm_load_section_strip; then
      _body_without_section "${1:-}" "Decisions"
      return 0
    fi
    ;;
  esac
  printf '%s' "${1:-}"
}

# _vm_text_without_briefs <text> — the text without the failure briefs that
# ticket-verify Step 7c5 appends to the plan (remediation-append.sh). The
# brief is verify's own text ("Snapshot excerpt", "Test user"), never the
# ticket's, so it must not move the shape of the next attempt. A block
# starts at a `## Verification #<N>` heading and reaches to the next such
# heading or the end of the text.
#   With a `<!-- /REMEDIATION_BRIEF -->` line in it: everything from the
#     heading through that line is dropped, whatever headings are inside.
#   With none: it is dropped up to its first other `## ` heading; that
#     heading and what follows are read.
#   With neither, at the end of the text: kept as it is. Nothing says where
#     it ends, and the text after the plan (context.md, the description)
#     must be read.
_vm_text_without_briefs() {
  case $'\n'"${1:-}" in
  *$'\n## Verification #'*) ;;
  *)
    printf '%s' "${1:-}"
    return 0
    ;;
  esac
  # held: the open block; rest: its part from the first other heading on.
  local line held="" rest="" in=0 out=""
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == '## Verification #'[0-9]* ]]; then
      out+="$rest"
      in=1 held="$line"$'\n' rest=""
    elif [ "$in" = 0 ]; then
      out+="$line"$'\n'
    elif [ "$line" = '<!-- /REMEDIATION_BRIEF -->' ]; then
      in=0 held="" rest=""
    else
      held+="$line"$'\n'
      if [ -n "$rest" ] || [[ "$line" == '## '* ]]; then rest+="$line"$'\n'; fi
    fi
  done <<<"${1:-}"
  printf '%s%s' "$out" "${rest:-$held}"
}

_vm_found() { case "${1:-0}" in "" | 0) return 1 ;; *) return 0 ;; esac }

verify_mode_gate_profile() {
  case $'\n'"${1:-}" in *$'\n## Decisions'*) set -- "$(_vm_text_without_decisions "${1:-}")" "${@:2}" ;; esac
  case $'\n'"${1:-}" in *$'\n## Verification #'*) set -- "$(_vm_text_without_briefs "${1:-}")" "${@:2}" ;; esac
  local text="${1:-}" has_nav="${2:-0}" has_user="${3:-0}" shape browser
  shape=$(verify_mode_shape "$text")
  case "$shape" in
  live-backend | api-only) echo "api-only" ;;
  build-only) echo "build-only" ;;
  diff-only) echo "diff-only" ;;
  *)
    read -r browser _ <<<"$(_verify_mode_signals "$text")"
    if _vm_found "$browser" || [ -n "$(_verify_mode_explicit "$(_verify_mode_norm "$text")")" ]; then
      echo "browser"
    elif _vm_found "$has_nav" || _vm_found "$has_user"; then
      echo "browser"
    else
      echo "api-only"
    fi
    ;;
  esac
}

verify_mode_unit_override() {
  local td="${1:-}" env="${2:-}" mode="${3:-}" list total unit ctx_view
  [ "${VERIFY_AC_TAGS:-false}" = "true" ] || return 1
  [ "$env" = "local" ] || return 1
  case "$mode" in browser | live-backend) ;; *) return 1 ;; esac
  wz_view "$td/context.md" && [ -f "$td/context.md" ] && [ -r "$td/context.md" ] || return 1
  ctx_view="$_WZ_PATH"
  if ! declare -f vat_list >/dev/null 2>&1; then
    # shellcheck source=verify-ac-tags.sh
    source "$_VERIFY_MODE_DIR/verify-ac-tags.sh" || return 1
  fi
  list=$(vat_list "$(cat "$ctx_view")")
  total=$(grep -c . <<<"$list" || true)
  unit=$(awk -F'\t' '$2 == "unit"' <<<"$list" | grep -c . || true)
  [ "${total:-0}" -gt 0 ] && [ "${unit:-0}" = "$total" ] || return 1
  echo "$total"
}

# ── The no-browser switch ─────────────────────────────────────────────────
verify_no_browser() { [ "${VERIFY_NO_BROWSER:-false}" = "true" ]; }

verify_browser_need() {
  case $'\n'"${1:-}" in *$'\n## Decisions'*) set -- "$(_vm_text_without_decisions "${1:-}")" "${@:2}" ;; esac
  case $'\n'"${1:-}" in *$'\n## Verification #'*) set -- "$(_vm_text_without_briefs "${1:-}")" "${@:2}" ;; esac
  local text="${1:-}" tid="${2:-}" td="${3:-}" explicit browser
  [ "$(verify_mode_classify "$text")" = "browser" ] || return 1
  [ -z "$(_verify_mode_ticket_env "$tid")" ] || return 1
  # The pipeline's own VERIFY runs with --env local, where a ticket whose
  # criteria are all [unit] is build-only (verify_mode_unit_override).
  if [ -n "$td" ] && verify_mode_unit_override "$td" local browser >/dev/null; then
    return 1
  fi
  explicit=$(_verify_mode_explicit "$(_verify_mode_norm "$text")")
  if [ -n "$explicit" ]; then
    echo "stated"
    return 0
  fi
  read -r browser _ <<<"$(_verify_mode_signals "$text")"
  if _vm_found "$browser"; then echo "signal"; else echo "unplaced"; fi
}

# Same sentence as fleetd's gate_hold.GATE_HOLD_REASON_TEXT and
# hold-question.sh (held equal by fleetd/tests/test_gate_hold.py and
# lib/tests/test-verify-no-browser.sh).
verify_no_browser_reason() {
  echo "This ticket is checked in a browser, and this host forbids the browser (VERIFY_NO_BROWSER=true). Run the ticket on a host with a browser, or state another verify mode: put the line Verify mode: api-only (or build-only, diff-only, live-backend) at the top of the ticket's plan (simple-fix.md, or notes.md for an openspec ticket). A ticket that states no mode and that nothing places counts as browser."
}

verify_no_browser_note() {
  local need="${1:-}" plan="${2:-}" out
  out=$(verify_no_browser_reason)
  [ "$need" != "unplaced" ] || out="$out This ticket states no mode and nothing in its text places it."
  [ -z "$plan" ] || out="$out The plan of this ticket is ${plan}; the first Verify mode line wins."
  printf '%s\n' "$out"
}

# _verify_mode_browser_check <reproduce|qa> [--from-auto] — see the header.
_verify_mode_browser_check() {
  local who="${1:-}" from_auto="${2:-}" note
  case "$who" in reproduce | qa) ;; *)
    echo "usage: verify-mode.sh browser-check <reproduce|qa> [--from-auto]" >&2
    return 2
    ;;
  esac
  verify_no_browser || return 0
  note="ticket-${who} uses a browser, and this host forbids the browser (VERIFY_NO_BROWSER=true). Run it on a host with a browser."
  echo "$note" >&2
  if [ "$who" = "reproduce" ] && [ "$from_auto" = "--from-auto" ]; then
    bash "$_VERIFY_MODE_DIR/plog.sh" REPRODUCE reproduce done "BLOCKED: $note" || true
    echo "REPRODUCE_RESULT=BLOCKED"
  fi
  return 3
}

_verify_mode_usage() {
  echo "usage: verify-mode.sh <TICKET-ID> --ticket-dir D [--root R] [--description-file F] [--env local|uat] [--no-log]" >&2
}

# _verify_mode_ticket_env <TID> — the ticket's environment branch
# (environment-branches): TICKET_ENV from the env file, else the ticket
# manifest's `env` field (lib/env-tickets.sh writes it). Empty for every
# other ticket.
_verify_mode_ticket_env() {
  local env="${TICKET_ENV:-}"
  if [ -z "$env" ] && [ -n "${1:-}" ] && [ -f "$_VERIFY_MODE_DIR/manifest-read.sh" ]; then
    env=$(source "$_VERIFY_MODE_DIR/manifest-read.sh" >/dev/null 2>&1 &&
      get_ticket_manifest_field "$1" env 2>/dev/null) || env=""
    [ "$env" != null ] || env=""
  fi
  printf '%s\n' "$env"
}

_verify_mode_main() {
  local tid="" td="" root="" desc_file="" env="" log=1
  while [ $# -gt 0 ]; do
    case "$1" in
    --ticket-dir)
      [ $# -ge 2 ] || {
        _verify_mode_usage
        return 2
      }
      td="$2"
      shift 2
      ;;
    --root)
      [ $# -ge 2 ] || {
        _verify_mode_usage
        return 2
      }
      root="$2"
      shift 2
      ;;
    --description-file)
      [ $# -ge 2 ] || {
        _verify_mode_usage
        return 2
      }
      desc_file="$2"
      shift 2
      ;;
    --env)
      [ $# -ge 2 ] || {
        _verify_mode_usage
        return 2
      }
      env="$2"
      shift 2
      ;;
    --no-log)
      log=0
      shift
      ;;
    -*)
      _verify_mode_usage
      return 2
      ;;
    *)
      [ -z "$tid" ] || {
        _verify_mode_usage
        return 2
      }
      tid="$1"
      shift
      ;;
    esac
  done
  [ -n "$tid" ] && [ -n "$td" ] || {
    _verify_mode_usage
    return 2
  }

  local _plan_file _text mode shape n_unit how env_b
  # environment-branches D7: an environment ticket is checked by build and
  # review, whatever its Verify mode field says; only the local environment
  # runs here, so env-start.sh never starts (build-only skips Step 1.6).
  env_b=$(_verify_mode_ticket_env "$tid")
  if [ -n "$env_b" ]; then
    echo "VERIFY_MODE=build-only"
    echo "VERIFY_MODE_OVERRIDE=environment-ticket"
    if [ "$log" = 1 ]; then
      bash "$_VERIFY_MODE_DIR/plog.sh" META verify-mode-override info \
        "environment ticket (env=${env_b}): mode=build-only, reason=environment-ticket"
      bash "$_VERIFY_MODE_DIR/plog.sh" VERIFY load-context done "Context loaded, mode=build-only"
    fi
    return 0
  fi
  _plan_file=$(bash "$_VERIFY_MODE_DIR/ticket-dir.sh" plan "$tid" --root "$root" --type simple-fix 2>/dev/null | sed -n 's/^PLAN_PATH=//p')
  [ -z "$_plan_file" ] && _plan_file="$td/notes.md"
  _text=$(verify_mode_text "$_plan_file" "$td" "$desc_file") || {
    echo "verify-mode: the plan, context.md or the description could not be read" >&2
    return 2
  }
  shape=$(verify_mode_shape "$_text")
  mode=$(_verify_mode_of_shape "$shape")
  # GitHub #773: every criterion is proved by a test run verify starts
  # itself, so there is no stack to start and nobody to log in.
  if n_unit=$(verify_mode_unit_override "$td" "$env" "$mode"); then
    how=classified
    [ -n "$(_verify_mode_explicit "$(_verify_mode_norm "$_text")")" ] && how=declared
    echo "VERIFY_MODE=build-only"
    echo "VERIFY_MODE_OVERRIDE=all-unit"
    if [ "$log" = 1 ]; then
      bash "$_VERIFY_MODE_DIR/plog.sh" META verify-mode-override info \
        "${how} shape=${shape} (mode=${mode}) overridden to mode=build-only: all ${n_unit} criteria are [unit], VERIFY_AC_TAGS=true, env=local"
      bash "$_VERIFY_MODE_DIR/plog.sh" VERIFY load-context done "Context loaded, mode=build-only"
    fi
    return 0
  fi
  echo "VERIFY_MODE=$mode"
  # The shape is printed and logged only when it says more than the mode
  # (api-only, diff-only). It goes before mode= in the log line: a
  # --from-step resume reads everything after "mode=" as the mode.
  if [ "$shape" != "$mode" ]; then
    echo "VERIFY_SHAPE=$shape"
    shape="shape=${shape}, "
  else
    shape=""
  fi
  if [ "$log" = 1 ]; then
    bash "$_VERIFY_MODE_DIR/plog.sh" VERIFY load-context done "Context loaded, ${shape}mode=${mode}"
    # The entry gate holds such a ticket; one that reaches VERIFY passed the
    # gate before the switch was on, or its text changed since.
    if [ "$mode" = "browser" ] && verify_no_browser; then
      bash "$_VERIFY_MODE_DIR/plog.sh" META verify-no-browser warn \
        "mode=browser at VERIFY with VERIFY_NO_BROWSER=true: the entry gate did not hold this ticket" || true
    fi
  fi
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "${1:-}" = "browser-check" ]; then
    shift
    _verify_mode_browser_check "$@"
    exit $?
  fi
  _verify_mode_main "$@"
  exit $?
fi
