# shellcheck shell=bash
# trace-env.sh: sourced through BASH_ENV by every bash process of a
# coverage-map run (scripts/deep-review/coverage-map.sh). It sends the shell's
# own trace (file and line of each command) to the pipe named by COVMAP_TRACE,
# on a descriptor of its own, so a test's stdout and stderr stay as they are.
# With COVMAP_TRACE unset, or the pipe gone, it does nothing.
if [ -n "${COVMAP_TRACE:-}" ] && [ -p "$COVMAP_TRACE" ] && [ -z "${BASH_XTRACEFD:-}" ]; then
  if { exec {BASH_XTRACEFD}>>"$COVMAP_TRACE"; } 2>/dev/null; then
    PS4='+|${BASH_SOURCE:-}|${LINENO:-}| '
    set -x
  fi
fi
