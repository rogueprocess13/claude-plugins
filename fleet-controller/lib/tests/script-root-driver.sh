#!/usr/bin/env bash
# script-root-driver.sh <fleet lib dir> <site> — runs one lookup of the real
# fleet-controller code (see script-root-fixture.sh). Not a test. Started by
# fsr_run in a cleared environment; the stubs it reaches write the pick file.
# No shell options: the fleet libs are sourceable libraries.

_FSD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script-root-fixture.sh
source "$_FSD_DIR/script-root-fixture.sh"

_fsd_lib="$1"
fsr_site_spec "$2" || exit 2

if [ "$FSR_KIND" = top ]; then
  # shellcheck source=/dev/null
  source "$_fsd_lib/$FSR_FILE"
  exit 0
fi

# A lookup inside a function: load its file, then forget what the load read
# and defined, so the lookup itself is what the pick file shows.
# shellcheck source=/dev/null
source "$_fsd_lib/$FSR_FILE" >/dev/null 2>&1
: >"$FSR_PICK"
for _fsd_fn in $(fsr_stub_functions); do
  unset -f "$_fsd_fn" 2>/dev/null
done
FSR_LOG="$FSR_PICK.log"
: >"$FSR_LOG"

if [ "$FSR_KIND" = call ]; then
  eval "$FSR_CALL"
  exit 0
fi

_fsd_text=$(fsr_slice "$_fsd_lib/$FSR_FILE") || {
  echo "script-root-driver: no slice for $2 in $FSR_FILE" >&2
  exit 3
}
eval "_fsd_slice() {
$_fsd_text
$FSR_POST
}"
_fsd_slice
exit 0
