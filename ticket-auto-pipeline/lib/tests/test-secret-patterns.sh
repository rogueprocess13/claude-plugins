#!/usr/bin/env bash
# test-secret-patterns.sh — lib/secret-patterns.sh: every alternative of
# SECRET_VALUE_PATTERN (grep -P) and SECRET_KEY_PATTERN (grep -iP), matched
# the way lib/wiki-note.sh and lib/workspace-claude-md.sh match them.
#
# One sample per alternative at its shortest length, and near misses that
# must not match (one character short, a wrong prefix, plain prose). Every
# sample is put together from parts when the test runs, so this file holds no
# text that looks like a credential. Fake values only.
# Usage: bash test-secret-patterns.sh
# -u (nounset) intentionally omitted (repo convention, see test-detect-resume.sh).
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

OPTS_BEFORE=$(set +o)
# shellcheck source=../secret-patterns.sh
source "$LIB_DIR/secret-patterns.sh"
OPTS_AFTER=$(set +o)

PASS=0
FAIL=0
_ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
_ko() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}

# _x <n> [char] — <char> (default `a`) <n> times.
_x() {
  local s
  printf -v s '%*s' "$1" ''
  printf '%s' "${s// /${2:-a}}"
}

# _value yes|no <label> <text> — does SECRET_VALUE_PATTERN match <text>?
_value() {
  local want="$1" label="$2" text="$3" got=no
  ! grep -qP -- "$SECRET_VALUE_PATTERN" <<<"$text" || got=yes
  if [ "$got" = "$want" ]; then _ok "value $want: $label"; else _ko "value, want $want: $label"; fi
}

# _key yes|no <name> — does SECRET_KEY_PATTERN match the key name?
_key() {
  local want="$1" name="$2" got=no
  ! grep -qiP -- "$SECRET_KEY_PATTERN" <<<"$name" || got=yes
  if [ "$got" = "$want" ]; then _ok "key $want: $name"; else _ko "key, want $want: $name"; fi
}

echo "=== the file ==="
[ "$OPTS_BEFORE" = "$OPTS_AFTER" ] && _ok "sourcing sets no shell option" || _ko "sourcing changed a shell option"
[ -n "$SECRET_VALUE_PATTERN" ] && [ -n "$SECRET_KEY_PATTERN" ] && _ok "both patterns are set" || _ko "a pattern is empty"
if grep -qP -- "$SECRET_VALUE_PATTERN" <<<"" || grep -qiP -- "$SECRET_KEY_PATTERN" <<<""; then
  _ko "a pattern matches an empty line"
else
  _ok "no pattern matches an empty line"
fi

echo "=== GitHub tokens ==="
GH="gh"
for c in p o u s r; do
  _value yes "${GH}${c}_ and 20 characters" "use ${GH}${c}_$(_x 20) here"
done
_value no "${GH}p_ and 19 characters" "use ${GH}p_$(_x 19) here"
_value no "${GH}x_ and 20 characters" "use ${GH}x_$(_x 20) here"
_value no "the prefix alone, in prose" "a classic token starts with ${GH}p_ and then letters"
PAT="github""_pat_"
_value yes "${PAT} and 20 characters" "${PAT}$(_x 10)_$(_x 9 7)"
_value no "${PAT} and 19 characters" "${PAT}$(_x 19)"

echo "=== Linear keys ==="
LIN="lin""_"
_value yes "${LIN}api_ and 16 characters" "${LIN}api_$(_x 16)"
_value yes "${LIN}oauth_ and 16 characters" "${LIN}oauth_$(_x 16 b)"
_value no "${LIN}api_ and 15 characters" "${LIN}api_$(_x 15)"
_value no "${LIN}key_ and 16 characters" "${LIN}key_$(_x 16)"

echo "=== sk- keys ==="
SK="s""k-"
_value yes "${SK} and 20 characters" "key ${SK}$(_x 20)"
_value yes "${SK} with - and _ inside" "${SK}proj-$(_x 7)_$(_x 7 9)"
_value no "${SK} and 19 characters" "key ${SK}$(_x 19)"
_value no "a placeholder: ${SK}short" "set it to ${SK}short in the example"
_value no "no word start before it" "ta${SK}$(_x 20)"

echo "=== AWS access key ids ==="
for p in AKIA ASIA; do
  _value yes "$p and 16 characters" "id ${p}$(_x 8 Q)$(_x 8 7) end"
done
_value no "AKIA and 15 characters" "id AKIA$(_x 15 Q) end"
_value no "AKIA and 17 characters" "id AKIA$(_x 17 Q) end"
_value no "AKIA in lower case" "id akia$(_x 16 q) end"
_value no "AKIA inside a longer word" "id XAKIA$(_x 16 Q) end"
_value no "the prefix alone, in prose" "an access key id starts with AKIA"

echo "=== Google API keys ==="
GA="AI""za"
_value yes "${GA} and 30 characters" "${GA}$(_x 15)-$(_x 14 _)"
_value no "${GA} and 29 characters" "${GA}$(_x 29)"

echo "=== Slack ==="
XO="xo""x"
for c in a b p o s r; do
  _value yes "${XO}${c}- and 10 characters" "${XO}${c}-$(_x 5 1)-$(_x 4)"
done
_value no "${XO}b- and 9 characters" "${XO}b-$(_x 9)"
_value no "${XO}z- and 10 characters" "${XO}z-$(_x 10)"
HOOK="hooks.slack"".com/services"
_value yes "a webhook URL" "post to https://${HOOK}/T0/B0/x"
_value no "another page of that host" "see https://hooks.slack"".com/docs/x"
_value no "the dots are dots" "hooks-slack-com/services/"

echo "=== JWT ==="
JW="ey""J"
_value yes "two ${JW} parts" "${JW}$(_x 10).${JW}$(_x 4)"
_value no "a first part of 9 characters" "${JW}$(_x 9).${JW}$(_x 4)"
_value no "a second part that is not ${JW}" "${JW}$(_x 10).$(_x 8)"
_value no "no word start before it" "k${JW}$(_x 10).${JW}$(_x 4)"

echo "=== private key block, bcrypt hash ==="
PK="PRIVATE"" KEY"
_value yes "a key block's first line" "-----BEGIN RSA ${PK}-----"
_value yes "a key block's last line" "-----END ${PK}-----"
_value no "the words alone" "keep the ${PK} out of the wiki"
for v in a b y; do
  _value yes "bcrypt \$2${v}\$" "hash \$2${v}\$10\$$(_x 22)"
done
_value no "bcrypt with another letter" "hash \$2x\$10\$$(_x 22)"
_value no "bcrypt with a one-digit cost" "hash \$2a\$5\$$(_x 22)"
_value no "a price" "it costs \$2 or \$20"

echo "=== a login inside a URL ==="
_value yes "user and password before the host" "https://bob"":pw12@uat.example.test/x"
_value yes "another scheme" "postgres://app"":pw12@db:5432/app"
_value no "a user only" "https://bob@uat.example.test/x"
_value no "a port and a path with @" "https://uat.example.test:8443/a@b"
_value no "a plain URL" "https://uat.example.test/login?next=/a:b"
_value no "a mail address" "write to bob@example.test: soon"

echo "=== a key with a value ==="
for k in password PASSWORD passwd secret Token api_key api-key APIKEY; do
  _value yes "$k: and 6 characters" "$k: $(_x 6 z)"
done
_value yes "= with no blanks" "token=$(_x 6 z)"
_value yes "a quoted name and value" "\"password\": \"$(_x 8 z)\""
_value yes "inside a longer name" "DB_PASSWORD = $(_x 8 z)"
_value no "a value of 5 characters" "password: $(_x 5 z)"
_value no "a placeholder in angle brackets" "password: <password-here>"
_value no "an empty quoted value" "token = \"\""
_value no "prose with no : or =" "the token is kept in the vault"
_value no "another key" "username: $(_x 8 z)"

echo "=== plain text ==="
_value no "a sentence" "Run the tests, then open a pull request against develop."
_value no "a setting line" "UAT_URL = https://uat.example.test"
_value no "a commit id" "fixed in 0fe08991c2d4a6b8e0f1a2b3c4d5e6f708192a3b"
_value no "a path" "ticket-auto-pipeline/lib/secret-patterns.sh:18"

echo "=== key names ==="
for k in PASSWORD password PASS PASSWD DB_SECRET SLACK_TOKEN CREDENTIALS API_KEY APIKEY PRIVATE_KEY PRIVATEKEY ACCESS_KEY accesskey; do
  _key yes "$k"
done
for k in UAT_URL REPOS_ROOT LOCAL_URL SLACK_CHANNEL KEYBOARD PRIVATE WIKI_ROOT BE_TEST_CMD; do
  _key no "$k"
done

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
