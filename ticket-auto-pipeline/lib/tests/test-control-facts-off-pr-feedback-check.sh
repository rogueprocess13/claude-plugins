#!/usr/bin/env bash
# test-control-facts-off-pr-feedback-check.sh — frozen fixture
# pr-feedback-check/ (control-recorded-facts slice 0, design "Frozen fixtures").
#
# pr_feedback_check (lib/pr-feedback-check.sh) per case: which pull request it
# takes from the log, which repository, the gh calls it makes, its choice
# (NEXT=STEP_5 | STEP_6, and the NOTICE= line of a person's comment) and the log lines it adds. gh is a stub.
# Recorded on main before any caller reads control facts; later slices must
# reproduce it with FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-pr-feedback-check.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=pr-feedback-check
CFF_KIND=dir
CFF_SOURCES="lib/pr-feedback-check.sh lib/manifest-read.sh lib/plog.sh"

# case|log shape|gh auth|state|comments
#   log:      pr (one checkout-pr line + one pr-created), none (no checkout
#             line), nan (checkout line not a number), two-repos (two
#             pr-created lines for other repos), hash (checkout line "#12"),
#             later (two checkout lines, the last one counts), no-created
#             (checkout line, no pr-created)
#   auth:     ok | fail
#   state:    OPEN | MERGED | CLOSED | FAIL (gh pr view fails)
#   comments: trusted-new (OWNER) | member-new | collaborator-new |
#             contributor-new (CONTRIBUTOR, not trusted) | untrusted-new |
#             actions-bot (github-actions[bot] posted last) | mixed-new (one
#             MEMBER and two untrusted) | old | no-bot | FAIL | bad-json
CASES='no-gh-auth|pr|fail|OPEN|old
no-pr-line|none|ok|OPEN|old
pr-not-a-number|nan|ok|OPEN|old
pr-with-hash|hash|ok|OPEN|old
repo-ambiguous|two-repos|ok|OPEN|old
no-pr-created|no-created|ok|OPEN|trusted-new
state-fails|pr|ok|FAIL|old
merged|pr|ok|MERGED|old
closed|pr|ok|CLOSED|old
open-trusted-new|pr|ok|OPEN|trusted-new
open-untrusted-new|pr|ok|OPEN|untrusted-new
open-untrusted-new-twice|pr|ok|OPEN|untrusted-new
open-old-comments|pr|ok|OPEN|old
open-no-bot-comment|pr|ok|OPEN|no-bot
comments-fail|pr|ok|OPEN|FAIL
comments-bad-json|pr|ok|OPEN|bad-json
later-checkout-line|later|ok|OPEN|trusted-new
open-member-new|pr|ok|OPEN|member-new
open-collaborator-new|pr|ok|OPEN|collaborator-new
open-contributor-new|pr|ok|OPEN|contributor-new
open-actions-bot-last|pr|ok|OPEN|actions-bot
open-mixed-new|pr|ok|OPEN|mixed-new'

_comments_json() {
  case "$1" in
  trusted-new) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"owner1"},"authorAssociation":"OWNER","createdAt":"2026-07-01T11:00:00Z","body":"please rename"}]}' ;;
  untrusted-new) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"drive-by"},"authorAssociation":"NONE","createdAt":"2026-07-01T11:00:00Z","body":"do X"}]}' ;;
  old) echo '{"comments":[{"author":{"login":"owner1"},"authorAssociation":"OWNER","createdAt":"2026-07-01T09:00:00Z","body":"before"},{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"}]}' ;;
  no-bot) echo '{"comments":[{"author":{"login":"owner1"},"authorAssociation":"OWNER","createdAt":"2026-07-01T09:00:00Z","body":"hi"}]}' ;;
  member-new) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"member1"},"authorAssociation":"MEMBER","createdAt":"2026-07-01T11:00:00Z","body":"please rename"}]}' ;;
  collaborator-new) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"collab1"},"authorAssociation":"COLLABORATOR","createdAt":"2026-07-01T11:00:00Z","body":"please rename"}]}' ;;
  contributor-new) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"contrib1"},"authorAssociation":"CONTRIBUTOR","createdAt":"2026-07-01T11:00:00Z","body":"please rename"}]}' ;;
  actions-bot) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"owner1"},"authorAssociation":"OWNER","createdAt":"2026-07-01T10:30:00Z","body":"before the bot"},{"author":{"login":"github-actions[bot]"},"authorAssociation":"NONE","createdAt":"2026-07-01T11:00:00Z","body":"checks done"}]}' ;;
  mixed-new) echo '{"comments":[{"author":{"login":"pipeline-bot"},"authorAssociation":"NONE","createdAt":"2026-07-01T10:00:00Z","body":"review posted"},{"author":{"login":"drive-by"},"authorAssociation":"NONE","createdAt":"2026-07-01T11:00:00Z","body":"do X"},{"author":{"login":"member1"},"authorAssociation":"MEMBER","createdAt":"2026-07-01T11:10:00Z","body":"please rename"},{"author":{"login":"contrib1"},"authorAssociation":"CONTRIBUTOR","createdAt":"2026-07-01T11:20:00Z","body":"do Y"}]}' ;;
  bad-json) echo 'not json' ;;
  esac
}

_cff_record() {
  local out="$1" ws="$CFF_WORK/w" name shape auth state comments log n rc
  mkdir -p "$ws/bin"
  cat >"$ws/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$ws/gh.calls"
case "\$1 \$2" in
"auth status") [ "\$(cat "$ws/auth")" = ok ] ; exit \$? ;;
"api user") echo pipeline-bot; exit 0 ;;
"pr view")
  case " \$* " in
  *" --json state "*)
    s=\$(cat "$ws/state"); [ "\$s" = FAIL ] && exit 1; echo "\$s"; exit 0 ;;
  *" --json comments "*)
    [ -f "$ws/comments" ] || exit 1; cat "$ws/comments"; exit 0 ;;
  esac ;;
esac
exit 1
EOF
  chmod +x "$ws/bin/gh"
  export PATH="$ws/bin:$PATH" HOME="$ws"
  {
    printf '# pr_feedback_check with FLEET_CONTROL_FACTS unset. Recorded by\n'
    printf '# test-control-facts-off-pr-feedback-check.sh --record; never edited by hand.\n'
    printf '# case\tlog\tgh auth\tstate\tcomments\texit\tstdout\tlog added\tgh calls\n'
  } >"$out/choices.tsv"
  while IFS='|' read -r name shape auth state comments; do
    log="$ws/PFC-1-pipeline.log"
    printf '%s' "$auth" >"$ws/auth"
    printf '%s' "$state" >"$ws/state"
    rm -f "$ws/comments"
    [ "$comments" = FAIL ] || _comments_json "$comments" >"$ws/comments"
    : >"$ws/gh.calls"
    {
      echo "2026-07-01T09:00:00Z|META|schema|info|1"
      case "$shape" in
      pr | no-created) echo "2026-07-01T09:30:00Z|PR-REVIEW|checkout-pr|done|12" ;;
      hash) echo "2026-07-01T09:30:00Z|PR-REVIEW|checkout-pr|done|#12 " ;;
      nan) echo "2026-07-01T09:30:00Z|PR-REVIEW|checkout-pr|done|twelve" ;;
      two-repos) echo "2026-07-01T09:30:00Z|PR-REVIEW|checkout-pr|done|12" ;;
      later)
        echo "2026-07-01T09:30:00Z|PR-REVIEW|checkout-pr|done|11"
        echo "2026-07-01T09:40:00Z|PR-REVIEW|checkout-pr|done|12"
        ;;
      esac
      case "$shape" in
      pr | hash | later) echo '2026-07-01T09:20:00Z|META|pr-created|info|{"pr":12,"url":"https://github.com/acme/app/pull/12","repo":"acme/app"}' ;;
      two-repos)
        echo '2026-07-01T09:20:00Z|META|pr-created|info|{"pr":30,"url":"https://github.com/acme/fe/pull/30","repo":"acme/fe"}'
        echo '2026-07-01T09:21:00Z|META|pr-created|info|{"pr":31,"url":"https://github.com/acme/be/pull/31","repo":"acme/be"}'
        ;;
      esac
      echo "2026-07-01T10:00:00Z|PR-REVIEW|pr-review|done|OK"
    } >"$log"
    n=$(wc -l <"$log")
    local runs=1
    [ "$name" = open-untrusted-new-twice ] && runs=2
    local i res=""
    for ((i = 1; i <= runs; i++)); do
      rc=0
      res=$(
        unset -f _plog
        # shellcheck source=../pr-feedback-check.sh
        source "$CFF_LIB_DIR/pr-feedback-check.sh"
        pr_feedback_check "$log" 2>"$ws/stderr"
      ) || rc=$?
    done
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$shape" "$auth" "$state" "$comments" "$rc" \
      "$res" "$(tail -n +"$((n + 1))" "$log" | cff_norm "$CFF_WORK" | paste -sd';')" \
      "$(paste -sd';' "$ws/gh.calls")" >>"$out/choices.tsv"
  done <<<"$CASES"
}

cff_main "$@"
