#!/usr/bin/env bash
# test-control-facts-off-pr-merge-gate.sh — frozen fixture pr-merge-gate/
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# lib/pr-merge-gate.sh, run as its own process, per case: its choice
# (MERGE_RESULT / MERGE_REASON and exit code), the PR comment it posts, the
# log lines it writes and every gh call it makes (a merge call only where it
# merges). Cases cover the skip modes, the merge rule's inputs (environment
# AUTONOMY, the log's mode lines and outcome labels, notes.md class, an epic
# Merge Policy), the checks states, a conflict marker and a failed merge
# call. gh is a stub; the worktree is a local git repository. Recorded on
# main before any caller reads control facts; later slices must reproduce it
# with FLEET_CONTROL_FACTS and FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-pr-merge-gate.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=pr-merge-gate
CFF_KIND=dir
CFF_SOURCES="lib/pr-merge-gate.sh lib/branch-resolve.sh lib/autonomy.sh lib/conflict-marker-scan.sh lib/manifest-read.sh"

TID=PMG-7
# case|skip|AUTONOMY env ("-" unset)|log modes (comma list, "-" none)|outcome labels ("-" none)|class ("-" no notes)|epic merge policy|checks|tree|merge call
#   checks: pass | none (no checks reported) | failing | pending | cmd-fail | bad-json
#   tree:   clean | conflict
#   merge:  ok | fail
CASES='skip-skipped|skipped|-|-|-|-|-|pass|clean|ok
skip-gate-blocked|gate-blocked|-|-|-|-|-|pass|clean|ok
env-manual|-|manual|-|-|simple|-|pass|clean|ok
env-auto-simple|-|auto|auto|Smooth|simple|-|pass|clean|ok
env-semi-simple|-|semi-auto|semi-auto|Smooth|simple|-|pass|clean|ok
env-auto-complex-smooth|-|auto|auto|Smooth|complex|-|pass|clean|ok
env-auto-complex-rough|-|auto|auto|Rough|complex|-|pass|clean|ok
env-auto-complex-smooth-rough|-|auto|auto|Smooth,Rough|complex|-|pass|clean|ok
env-auto-complex-no-label|-|auto|auto|-|complex|-|pass|clean|ok
env-auto-log-manual|-|auto|auto,manual|Smooth|complex|-|pass|clean|ok
env-auto-log-semi|-|auto|semi-auto|Smooth|complex|-|pass|clean|ok
env-auto-no-log-mode|-|auto|-|Smooth|complex|-|pass|clean|ok
env-semi-complex|-|semi-auto|semi-auto|Smooth|complex|-|pass|clean|ok
env-auto-unknown-class|-|auto|auto|Smooth|-|-|pass|clean|ok
env-unset-epic-manual|-|-|auto|Smooth|simple|manual|pass|clean|ok
env-unset-simple|-|-|auto|Smooth|simple|-|pass|clean|ok
env-unset-complex|-|-|auto|Smooth|complex|-|pass|clean|ok
checks-none|-|auto|auto|Smooth|simple|-|none|clean|ok
checks-failing|-|auto|auto|Smooth|simple|-|failing|clean|ok
checks-pending|-|auto|auto|Smooth|simple|-|pending|clean|ok
checks-cmd-fail|-|auto|auto|Smooth|simple|-|cmd-fail|clean|ok
checks-bad-json|-|auto|auto|Smooth|simple|-|bad-json|clean|ok
conflict-marker|-|auto|auto|Smooth|simple|-|pass|conflict|ok
merge-call-fails|-|auto|auto|Smooth|simple|-|pass|clean|fail'

_worktree() {
  local wt="$1" tree="$2"
  mkdir -p "$wt"
  (
    cd "$wt" || exit 1
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    # Fixed dates: the head commit is part of the recording (0.226.0).
    export GIT_AUTHOR_DATE=2026-07-01T09:00:00Z GIT_COMMITTER_DATE=2026-07-01T09:00:00Z
    git init -q -b main .
    git config user.email t@example.test && git config user.name t
    mkdir -p src && echo base >src/a.txt
    git add . && git commit -qm base
    git update-ref refs/remotes/origin/main HEAD
    git switch -qc feat
    if [ "$tree" = conflict ]; then
      printf '<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> b\n' >src/a.txt
    else
      printf 'Title\n=======\n' >src/a.txt
    fi
    git commit -qam change
    git update-ref refs/remotes/origin/feat HEAD
  ) >/dev/null 2>&1
}

_cff_record() {
  local out="$1" ws="$CFF_WORK/w" name skip envm modes labels class epic checks tree merge
  mkdir -p "$ws/bin"
  cat >"$ws/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$ws/gh.calls"
case "\$1 \$2" in
"pr checks")
  case "\$(cat "$ws/checks")" in
  pass) echo '[{"name":"build","state":"SUCCESS","bucket":"pass"},{"name":"lint","state":"SKIPPED","bucket":"skipping"}]'; exit 0 ;;
  none) echo 'no checks reported on the '"'"'feat'"'"' branch'; exit 1 ;;
  failing) echo '[{"name":"build","state":"FAILURE","bucket":"fail"}]'; exit 1 ;;
  pending) echo '[{"name":"build","state":"IN_PROGRESS","bucket":"pending"}]'; exit 0 ;;
  cmd-fail) echo 'error connecting to api.github.com'; exit 1 ;;
  bad-json) echo 'not json'; exit 0 ;;
  esac ;;
esac
case "\$*" in
*"/merge -X PUT"*) [ "\$(cat "$ws/merge")" = ok ]; exit \$? ;;
# merge-at-reviewed-commit (0.226.0): the head commit and base read before
# the merge. No case has a META|pr-reviewed record, so each merges at this
# live head with the one-release warn line.
*"--json headRefOid,baseRefName"*) printf '{"headRefOid":"%s","baseRefName":"main"}\n' "\$(cat "$ws/oid")"; exit 0 ;;
esac
exit 0
EOF
  chmod +x "$ws/bin/gh"
  local i=0
  while IFS='|' read -r name skip envm modes labels class epic checks tree merge; do
    i=$((i + 1))
    local d="$ws/c$i" log
    mkdir -p "$d/root"
    log="$d/$TID-pipeline.log"
    _worktree "$d/wt" "$tree"
    git -C "$d/wt" rev-parse refs/remotes/origin/feat >"$ws/oid" 2>/dev/null || : >"$ws/oid"
    printf '%s' "$checks" >"$ws/checks"
    printf '%s' "$merge" >"$ws/merge"
    : >"$ws/gh.calls"
    {
      echo "2026-07-01T09:00:00Z|META|schema|info|1"
      local m l
      if [ "$modes" != - ]; then
        for m in ${modes//,/ }; do echo "2026-07-01T09:00:01Z|META|autonomy|info|$m"; done
      fi
      if [ "$labels" != - ]; then
        for l in ${labels//,/ }; do echo "2026-07-01T09:10:00Z|META|outcome-label|info|$l"; done
      fi
      # A review run that pipeline 0.225.0 made, with no reviewed-commit
      # record (merge-at-reviewed-commit D1 option A: such a log merges at
      # the live head with the warn line, as these cases were recorded).
      echo '2026-07-01T09:00:00Z|META|version|info|{"ticket_auto":"0.225.0"}'
      echo '2026-07-01T09:20:00Z|PR-REVIEW|find-pr|start|Finding PR'
    } >"$log"
    local n
    n=$(wc -l <"$log")
    if [ "$class" != - ]; then
      mkdir -p "$d/root/$TID--fix"
      printf '## Complexity\n**Score:** %s\n' "$class" >"$d/root/$TID--fix/notes.md"
    fi
    (
      export REPOS_ROOT="$d/root"
      source "$CFF_LIB_DIR/manifest-write.sh"
      if [ "$epic" != - ]; then
        write_epic_manifest PMG-100 epic/m per-ticket "$epic" "[\"$TID\"]" >/dev/null
      fi
      ensure_ticket_manifest "$TID" >/dev/null 2>&1
    )
    local args=(--log-file "$log")
    if [ "$skip" != - ]; then
      args+=(--skip "$skip")
    else
      args+=(--repo acme/app --pr 12 --base main --head feat --worktree "$d/wt")
    fi
    local rc=0 envargs=()
    [ "$envm" = - ] || envargs=(AUTONOMY="$envm")
    (cd "$d/root" && env -u AUTONOMY -u MERGE_POLICY -u COMPLEXITY -u TICKET_DIR -u UAT_POLICY \
      -u LOG_FILE -u TAP_LOG -u HB_LOG_FILE \
      HOME="$d" PATH="$ws/bin:$PATH" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
      REPOS_ROOT="$d/root" "${envargs[@]}" \
      bash "$CFF_LIB_DIR/pr-merge-gate.sh" "${args[@]}" "$TID" >"$d/stdout" 2>"$d/stderr") || rc=$?
    {
      printf '# pr-merge-gate.sh with FLEET_CONTROL_FACTS unset. Recorded by\n'
      printf '# test-control-facts-off-pr-merge-gate.sh --record; never edited by hand.\n'
      printf '# case: %s  skip: %s  AUTONOMY: %s  log modes: %s  outcome labels: %s  class: %s  epic merge policy: %s  checks: %s  tree: %s  merge call: %s\n' \
        "$name" "$skip" "$envm" "$modes" "$labels" "$class" "$epic" "$checks" "$tree" "$merge"
      printf '## exit\n%s\n' "$rc"
      cff_dump_file stdout "$d/stdout" "$d"
      cff_dump_file stderr "$d/stderr" "$d"
      printf '## log added\n'
      tail -n +"$((n + 1))" "$log" | cff_norm "$d"
      printf '## gh calls\n'
      cff_norm "$d" <"$ws/gh.calls"
    } >"$out/$name.txt"
  done <<<"$CASES"
}

cff_main "$@"
