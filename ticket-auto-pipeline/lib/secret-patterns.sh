#!/usr/bin/env bash
# secret-patterns.sh — the patterns that say "this looks like a secret", for
# text a person or a worker wrote into the wiki (workspace-claude-md).
#
#   SECRET_KEY_PATTERN    a key name that names a secret (grep -iP)
#   SECRET_VALUE_PATTERN  a value or a line that holds one (grep -P)
#
# Users: lib/workspace-claude-md.sh (the inputs of the tickets CLAUDE.md) and,
# later, lib/wiki-note.sh. Load it by path (`source "$SCRIPT_DIR/..."`), never
# by eval.
#
# A list, not a proof: a secret in a form these miss gets through. Variable
# definitions only; sets no shell option.

# shellcheck disable=SC2034
SECRET_KEY_PATTERN='PASS(WORD|WD)?|SECRET|TOKEN|CREDENTIAL|API_?KEY|PRIVATE_?KEY|ACCESS_?KEY'
# shellcheck disable=SC2034
SECRET_VALUE_PATTERN='gh[pousr]_[A-Za-z0-9]{20,}|github_pat_\w{20,}|lin_(api|oauth)_\w{16,}|\bsk-[A-Za-z0-9_-]{20,}|\b(AKIA|ASIA)[A-Z0-9]{16}\b|AIza[\w-]{30,}|xox[abposr]-[\w-]{10,}|hooks\.slack\.com/services/|\beyJ[\w-]{10,}\.eyJ|PRIVATE KEY-----|\$2[aby]\$\d\d\$|://[^\s/:@]+:[^\s/@]+@|(?i:password|passwd|secret|token|api[_-]?key)["`]?\s*[:=]\s*["`]?[^\s"`<]{6,}'
