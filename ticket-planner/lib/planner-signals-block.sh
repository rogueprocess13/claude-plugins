#!/usr/bin/env bash
# planner-signals-block.sh — the one reader of a spec's Signals block text.
#
# A spec carries its Signals as the first fenced block under its `## Signals`
# heading. A fenced JSON example elsewhere in the spec (a request body in the
# Description, a payload in Technical Context) is never the Signals. Every
# reader of the block goes through this file, so they agree on which block it
# is: the citation linter's TargetSymbols check, the uniform-Signals family,
# the spec validator and the branch recommender. planner_ticketgen_signals
# (planner-ticket-body.sh) reads the same block by the same rule;
# tests/test-planner-signals-block.sh holds the two equal.
#
#   planner_signals_block <spec_file> [line]
#     Prints the text between the fence lines of the first fenced block
#     (``` or ~~~ at column 0, any info string) inside the `## Signals`
#     section, CR dropped. The section runs from a `## Signals` heading
#     (case-insensitive, outside a fence) to the next `## ` heading outside a
#     fence. With `line`, prints the line number of the block's opening fence
#     instead. Prints nothing when the spec has no such block.
#     rc 0, or 1 when the file cannot be read.
#
# Sources nothing. Sourceable library — no set -euo pipefail.

planner_signals_block() {
  local spec_file="$1" mode="${2:-text}"
  [ -r "$spec_file" ] || return 1
  LC_ALL=C awk -v mode="$mode" '
    { sub(/\r$/, "") }
    /^(```|~~~)/ {
      fence = !fence
      if (insec) {
        if (inblock) exit
        inblock = 1
        if (mode == "line") { print NR; exit }
      }
      next
    }
    !fence && /^## / {
      h = tolower($0); sub(/^## +/, "", h); sub(/[ \t]+$/, "", h)
      insec = (h == "signals")
      next
    }
    insec && inblock { print }
  ' "$spec_file"
}
