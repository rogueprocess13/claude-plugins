#!/usr/bin/env bash
# test-kv-read.sh — kv_read and ticket_env_read (lib/ticket-tmp.sh), the two
# text readers that replace `eval` and `source` in scripts fleetd runs
# (control-trust-audit, slices S4 and S5).
#
# Usage: bash test-kv-read.sh [test_name_filter]
# -u (nounset) intentionally omitted at file scope (repo convention); the
# cases that need it turn it on in a subshell.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FILTER="${1:-}"
PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# shellcheck source=../ticket-tmp.sh
source "$LIB_DIR/ticket-tmp.sh"

WS=$(mktemp -d)
trap 'rm -rf "$WS"' EXIT

# ── kv_read ──────────────────────────────────────────────────────────────────
test_sets_only_listed_names() {
  local A=keep B=keep C=keep KV_READ_SEEN=""
  kv_read A C <<<$'A=1\nB=2\nC=3\nD=4'
  [ "$A" = 1 ] && [ "$B" = keep ] && [ "$C" = 3 ] && [ -z "${D+x}" ] && [ "$KV_READ_SEEN" = " A C" ]
}

test_absent_is_not_empty() {
  local A=before B=before KV_READ_SEEN=""
  kv_read A B <<<$'A='
  [ -z "$A" ] && [ "$B" = before ] && [ "$KV_READ_SEEN" = " A" ]
}

test_value_is_taken_byte_for_byte() {
  local v A="" KV_READ_SEEN=""
  for v in 'a b' "q'uote" 'd"q' '$HOME' '$(id)' '`id`' ';x' 'a*?[b]' $'t\tab' $'c\001x' $'caf\303\251' \
    '-lead' 'k=v=w' ' lead and trail ' 'back\slash\n' '~' '#h' '!b' 'a&b|c' '{a,b}'; do
    A=unset-marker
    kv_read A <<<"A=$v"
    [ "$A" = "$v" ] || {
      echo "  value changed: $(printf '%q' "$v") -> $(printf '%q' "$A")"
      return 1
    }
  done
}

test_nothing_runs() {
  local A="" KV_READ_SEEN="" m="$WS/marker"
  rm -f "$m"
  kv_read A <<EOF
A=\$(touch $m)
touch $m
A=\`touch $m\`
; touch $m
A=x; touch $m
EOF
  [ ! -e "$m" ] && [ "$A" = "x; touch $m" ]
}

test_no_glob_no_word_split() {
  local A="" KV_READ_SEEN=""
  (
    cd "$WS" && : >f1 && : >f2
    kv_read A <<<'A=f*  two   spaces'
    [ "$A" = 'f*  two   spaces' ]
  )
}

test_last_line_wins() {
  local A="" KV_READ_SEEN=""
  kv_read A <<<$'A=1\nA=2'
  [ "$A" = 2 ] && [ "$KV_READ_SEEN" = " A" ]
}

test_returns_zero_under_set_e_and_set_u() {
  (
    set -euo pipefail
    A=""
    kv_read A </dev/null
    kv_read A <<<""
    kv_read A <<<"no equals sign"
    kv_read <<<"A=1"
    kv_read A <<<"A=ok"
    [ "$A" = ok ]
  )
}

test_no_trailing_newline_is_read() {
  local A="" KV_READ_SEEN=""
  kv_read A < <(printf 'A=last')
  [ "$A" = last ]
}

test_sets_a_callers_local_not_a_global() {
  _inner() {
    local A=""
    kv_read A <<<"A=local-value"
    [ "$A" = local-value ]
  }
  unset A
  _inner && [ -z "${A+x}" ]
}

test_bad_and_reserved_names_are_never_set() {
  local KV_READ_SEEN="" _kv_line=mine
  kv_read 'PATH x' '1A' 'A-B' _kv_line KV_READ_SEEN <<<$'PATH x=1\n1A=2\nA-B=3\n_kv_line=4\nKV_READ_SEEN=5'
  [ -z "$KV_READ_SEEN" ] && [ "$_kv_line" = mine ]
}

test_export_flag() {
  (
    unset A B
    kv_read -x A <<<$'A=exported\nB=no'
    [ "$(bash -c 'echo "${A-unset}/${B-unset}"')" = "exported/unset" ]
  ) && (
    unset A
    kv_read A <<<"A=plain"
    [ "$(bash -c 'echo "${A-unset}"')" = unset ]
  )
}

test_reader_variables_do_not_leak() {
  (
    kv_read A <<<"A=1"
    [ -z "${_kv_line+x}" ] && [ -z "${_kv_name+x}" ] && [ -z "${_kv_want+x}" ] && [ -z "${_kv_export+x}" ]
  )
}

# ── ticket_env_read ──────────────────────────────────────────────────────────
_envf() { printf '%s\n' "$@" >"$WS/env.sh"; }

test_env_reads_only_export_lines_for_listed_names() {
  (
    unset A B C D
    _envf '#!/usr/bin/env bash' '# comment A="no"' 'export A="one"' 'export B="two"' 'D=bare' 'export C="three"   '
    ticket_env_read "$WS/env.sh" A C
    [ "$A" = one ] && [ -z "${B+x}" ] && [ "$C" = three ] && [ -z "${D+x}" ] && [ "$TICKET_ENV_SEEN" = " A C" ]
  )
}

test_env_exports() {
  (
    unset A
    _envf 'export A="for the child"'
    ticket_env_read "$WS/env.sh" A
    [ "$(bash -c 'echo "$A"')" = "for the child" ]
  )
}

test_env_empty_overrides_and_absent_stays() {
  (
    export A=process B=process
    _envf 'export A=""'
    ticket_env_read "$WS/env.sh" A B
    [ -z "$A" ] && [ -n "${A+x}" ] && [ "$B" = process ] && [ "$TICKET_ENV_SEEN" = " A" ]
  )
}

test_env_nothing_runs() {
  (
    unset A B
    m="$WS/marker2"
    rm -f "$m"
    _envf "touch $m" "export A=\"\$(touch $m)\"" "export B=\"\`touch $m\`\"" "A=1; touch $m" "\$(touch $m)"
    rc=0
    ticket_env_read "$WS/env.sh" A B || rc=$?
    # rc 2: the bare `A=1; ...` line assigns a listed name in a shape not read.
    [ ! -e "$m" ] && [ "$A" = "\$(touch $m)" ] && [ "$B" = "\`touch $m\`" ] && [ "$rc" = 2 ]
  )
}

# What spawn-helper.sh writes reads back as the same value `source` gives.
test_env_matches_source_for_the_writers_escaping() {
  (
    # shellcheck source=../spawn-helper.sh
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1 || exit 1
    set +e
    trap - ERR
    for v in 'plain' 'a b' "q'uote" 'd"q' '$HOME' '$(id)' '`id`' 'back\slash' 'two\\slashes' 'end\' '\$already' \
      '\"' 'a\nb' ';x' 'a*?[b]' '' $'t\tab' $'c\001x' $'caf\303\251' '-lead' 'k=v' ' sp ' '#h' '!b' '&|<>'; do
      _spawn_env_line A "$v" >"$WS/env.sh"
      want=$(
        unset A
        # shellcheck source=/dev/null
        source "$WS/env.sh"
        printf '%s.' "$A"
      )
      unset A
      ticket_env_read "$WS/env.sh" A || exit 1
      [ "$A." = "$want" ] && [ "$A" = "$v" ] || {
        echo "  $(printf '%q' "$v"): read $(printf '%q' "$A"), source gives $(printf '%q' "${want%.}")"
        exit 1
      }
    done
  )
}

test_env_misshaped_listed_name_is_rc_2() {
  (
    unset A B
    for line in 'A=bare' 'A="no export"' "export A='single'" 'export A=unquoted' '  export A="indented"' 'export A="runs over'; do
      _envf 'export B="ok"' "$line"
      rc=0
      ticket_env_read "$WS/env.sh" A B || rc=$?
      [ "$rc" = 2 ] && [ -z "${A+x}" ] && [ "$B" = ok ] || {
        echo "  line [$line]: rc=$rc A=${A-unset} B=${B-unset}"
        exit 1
      }
    done
    # The same shapes for a name that is not listed are ignored.
    _envf 'export B="ok"' 'C=bare'
    ticket_env_read "$WS/env.sh" A B
  )
}

test_env_missing_or_not_regular_is_rc_1() {
  (
    rc=0
    ticket_env_read "$WS/none.sh" A || rc=$?
    [ "$rc" = 1 ] || exit 1
    rc=0
    ticket_env_read "$WS" A || rc=$?
    [ "$rc" = 1 ] || exit 1
    rc=0
    ticket_env_read "" A || rc=$?
    [ "$rc" = 1 ]
  )
}

test_env_last_line_wins_and_set_e_u_safe() {
  (
    set -euo pipefail
    _envf 'export A="1"' 'export A="2"'
    ticket_env_read "$WS/env.sh" A
    [ "$A" = 2 ]
    ticket_env_read "$WS/env.sh"
    : >"$WS/env.sh"
    ticket_env_read "$WS/env.sh" A
  )
}

# One case table for this reader and fleetd's phase_dispatch._parse_env_file
# (fleetd/tests/test_env_file_cases.py reads the same file).
test_env_shared_case_table() {
  local table="$SCRIPT_DIR/fixtures/env-file-cases.tsv" n=0 ok=1 name line want got
  [ -f "$table" ] || return 1
  while IFS=$'\t' read -r name line want; do
    case "$name" in "" | "#"*) continue ;; esac
    n=$((n + 1))
    printf '%b\n' "$line" >"$WS/env.sh"
    got=$(
      unset V
      ticket_env_read "$WS/env.sh" V >/dev/null 2>&1 || true
      if [ -n "${V+x}" ]; then printf 'set:%s' "$V"; else printf 'absent'; fi
    )
    [ "$got" = "$(printf '%b' "$want")" ] || {
      echo "  $name: want [$(printf '%b' "$want")], got [$got]"
      ok=0
    }
  done <"$table"
  [ "$n" -ge 15 ] && [ "$ok" = 1 ]
}

_run "kv_read sets only the listed names" test_sets_only_listed_names
_run "kv_read: absent is not empty" test_absent_is_not_empty
_run "kv_read takes the value byte for byte" test_value_is_taken_byte_for_byte
_run "kv_read runs nothing" test_nothing_runs
_run "kv_read does not glob or split" test_no_glob_no_word_split
_run "kv_read: the last line wins" test_last_line_wins
_run "kv_read returns 0 under set -e and set -u" test_returns_zero_under_set_e_and_set_u
_run "kv_read reads a last line with no newline" test_no_trailing_newline_is_read
_run "kv_read sets the caller's local" test_sets_a_callers_local_not_a_global
_run "kv_read never sets a bad or reserved name" test_bad_and_reserved_names_are_never_set
_run "kv_read -x exports" test_export_flag
_run "kv_read leaks no variable of its own" test_reader_variables_do_not_leak
_run "ticket_env_read reads only export lines of listed names" test_env_reads_only_export_lines_for_listed_names
_run "ticket_env_read exports" test_env_exports
_run "ticket_env_read: empty overrides, absent stays" test_env_empty_overrides_and_absent_stays
_run "ticket_env_read runs nothing" test_env_nothing_runs
_run "ticket_env_read gives what source gives for the writer's lines" test_env_matches_source_for_the_writers_escaping
_run "ticket_env_read: a mis-shaped line for a listed name is rc 2" test_env_misshaped_listed_name_is_rc_2
_run "ticket_env_read: missing or not a regular file is rc 1" test_env_missing_or_not_regular_is_rc_1
_run "ticket_env_read: last line wins, safe under set -e -u" test_env_last_line_wins_and_set_e_u_safe
_run "ticket_env_read: shared case table" test_env_shared_case_table

echo ""
echo "kv-read: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
