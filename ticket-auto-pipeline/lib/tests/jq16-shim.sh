#!/usr/bin/env bash
# jq16-shim.sh — sourced by tests: jq16_shim_install <dir> writes a `jq` into
# <dir> that behaves like the installed jq, except that `jq -e` on input that
# holds no value exits 0 (jq 1.6, Debian 12) and not 4 (jq 1.7). The caller
# puts <dir> first on PATH. With the shim the empty-input cases fail on any jq
# version when a check is written as `jq -e` without a guard.
#
# With -n or -s jq always has one input, so the two versions agree and the
# shim changes nothing.

jq16_shim_install() {
  local dir="$1" real
  real=$(command -v jq) || return 1
  mkdir -p "$dir"
  {
    printf '#!/usr/bin/env bash\nREAL=%q\n' "$real"
    cat <<'SHIM'
e=false one=false filter=false
files=()
args=("$@")
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  case "$a" in
  --arg | --argjson | --slurpfile | --rawfile) i=$((i + 2)) ;;
  --indent | -L) i=$((i + 1)) ;;
  --exit-status) e=true ;;
  --null-input | --slurp) one=true ;;
  --args | --jsonargs) break ;;
  --*) ;;
  -?*)
    [[ "$a" == *e* ]] && e=true
    [[ "$a" == *[ns]* ]] && one=true
    ;;
  *) if $filter; then files+=("$a"); else filter=true; fi ;;
  esac
  i=$((i + 1))
done
if ! $e || $one; then exec "$REAL" "$@"; fi
if [ "${#files[@]}" -gt 0 ]; then
  "$REAL" "$@"
  rc=$?
  [ "$rc" -eq 4 ] && ! grep -q '[^[:space:]]' -- "${files[@]}" && exit 0
  exit "$rc"
fi
in=$(mktemp) || exit 2
trap 'rm -f "$in"' EXIT
cat >"$in"
"$REAL" "$@" <"$in"
rc=$?
[ "$rc" -eq 4 ] && ! grep -q '[^[:space:]]' "$in" && exit 0
exit "$rc"
SHIM
  } >"$dir/jq"
  chmod +x "$dir/jq"
}
