#!/usr/bin/env bash
# test-managed-deployment.sh — the pipeline's scripts in a managed deployment
# (control-enforcement E3): a person decides in the dashboard, no command and
# no file of a worker records a decision, and every text says where. And
# without one, every touched script answers as it did before: `trace` runs
# them, and its output on the commit before E3 is the fixture.
#
#   test-managed-deployment.sh            run
#   test-managed-deployment.sh --record <ticket-auto-pipeline dir>
#                                         write the fixture from that tree
#
# The deployment file is /etc/fleet-controller/deployment.json and no variable
# moves it, so a run gets a copy of the plugin in which the two lines of
# worker-zone.sh that say where it is, and who owns it, are another path and
# this user. The gate, with fleetd: fleetd/tests/test_enforce_worker_side.py.
set -uo pipefail
HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN="$(cd "$HERE/../.." && pwd)"
FIXTURE="$HERE/fixtures/managed-deployment/unmanaged.txt"
RECORD=""
[ "${1:-}" != "--record" ] || RECORD="${2:?the plugin folder to record from}"

W=$(mktemp -d) || exit 1
W=$(cd -P "${W:?}" && pwd) || exit 1
trap 'human_pty_cleanup; rm -rf "${W:?}"' EXIT
source "$HERE/human-pty.sh"
human_pty_init
human_unset
unset FLEET_CONTROL_FACTS_DIR FLEET_PIPELINE_LOG_DIR FLEET_CONTROL_STATE_DIR
FAILED=0 PASSED=0
ok() { PASSED=$((PASSED + 1)); }
bad() {
  FAILED=$((FAILED + 1))
  echo "FAIL: $1"
}
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: no '$3' in: $2" ;; esac }
hasnt() { case "$2" in *"$3"*) bad "$1: '$3' in: $2" ;; *) ok ;; esac }
is() { [ "$2" = "$3" ] && ok || bad "$1: '$2', not '$3'"; }

# copy_plugin <plugin dir> — $W/p is the copy the runs use.
copy_plugin() {
  mkdir -p "$W/p" "$W/home/.claude/skills"
  cp -r "$1/lib" "$1/skills" "$1/.claude-plugin" "$W/p/"
  sed -i "s#^_WZ_DEPLOYMENT=.*#_WZ_DEPLOYMENT=$W/deployment.json#
s#^_WZ_ROOT_UID=0\$#_WZ_ROOT_UID=$EUID#
s#^_WZ_TOP=.*#_WZ_TOP=$W#" "$W/p/lib/worker-zone.sh"
  ln -s "$W/p/lib" "$W/home/.claude/skills/lib"
  ln -s "$W/p/skills/ticket-flow" "$W/home/.claude/skills/ticket-flow"
  L="$W/p/lib"
}

deployment() { # <json>, or nothing for no file
  rm -f "${W:?}/deployment.json"
  [ -n "${1:-}" ] || return 0
  printf '%s\n' "$1" >"$W/deployment.json"
  chmod 644 "$W/deployment.json" # whatever the umask: others may not write
}
MANAGED="{\"version\": 1, \"two_user\": true, \"managed\": true, \"worker_uid\": $EUID, \"control_uid\": $EUID}"
ONE_USER='{"version": 1, "two_user": false, "managed": false}'

# root_new — a fresh tickets root in $R with one ticket held for a person.
# Always the same path, so that two runs print the same.
R="$W/root"
root_new() {
  rm -rf "${W:?}/root"
  TD="$R/TST-1--thing"
  MF="$R/.ticket-auto/initiatives/_adhoc/tickets/TST-1/planner/manifest.json"
  mkdir -p "$TD/artifacts" "$R/logs" "$R/tmp" "$(dirname "$MF")" \
    "$R/.ticket-auto/initiatives/_index"
  chmod 700 "$R/tmp"
  echo _adhoc >"$R/.ticket-auto/initiatives/_index/TST-1.initiative"
  printf '# T\n\n## Complexity\n\n**Score:** simple\n\n## ⚠️ Regression Risk\n\n| a | b |\n|---|---|\n| x | y |\n' >"$TD/notes.md"
  printf '# Plan\n\n## Completion Checklist\n\n- [ ] do it\n' >"$TD/simple-fix.md"
  printf '# T\n' >"$TD/context.md"
  echo '{"id":"TST-1","stage":"Approve","flags":[],"approved":false,"rev":3}' >"$MF"
  LOG="$R/logs/TST-1-pipeline.log"
  printf '%s\n' '2026-01-01T00:00:00Z|META|schema|info|1' \
    '2026-01-01T00:00:00Z|META|autonomy|info|semi-auto' \
    '2026-01-01T00:00:01Z|APPRAISE|appraise|done|ok' \
    '2026-01-01T00:00:02Z|EXEC|create-artifact|done|simple-fix' \
    '2026-01-01T00:00:03Z|GATE|gate|fail|held: manual mode' >"$LOG"
}

# run <cmd...> — as a script of the copy would be run in the tickets root.
run() {
  (cd "$R" && env -u LINEAR_API_KEY HOME="$W/home" REPOS_ROOT="$R" \
    CLAUDE_SKILLS_LIB="$L" TICKET_TMP_DIR="$R/tmp" PIPELINE_LOG="$LOG" \
    FLEET_PIPELINE_LOG_DIR="$R/logs" TICKET_FLOW_LOCK_DIR="$R/tmp" "$@")
}
norm() {
  sed -E "s#$W#@W@#g; s/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z/@TS@/g; s/ line [0-9]+:/ line N:/g; s/pid[= ][0-9]+/pid N/g"
}
# state — what a person's decision could have been written to.
state() { (cd "$R" && find . -type f ! -name '*.lock' ! -path './tmp/*' | sort | xargs sha256sum); }

CALLS=(
  "plan" "ticket-dir.sh plan TST-1"
  "plan plain" "ticket-dir.sh plan --plain TST-1"
  "remediation" "remediation-check.sh status TST-1 --ticket-dir #TD"
  "risk record" "regression-risk.sh record TST-1 #TD/notes.md"
  "risk check" "regression-risk.sh check TST-1 #TD/notes.md --log-file LOG"
  "risk check auto" "regression-risk.sh check TST-1 #TD/notes.md --log-file AUTO"
  "risk ack" "regression-ack.sh TST-1"
  "guard" "regression-guard.sh write TST-1 #TD/notes.md ROWS"
  "hold router" "hold-question.sh router TST-1 LOG"
  "hold text" "hold-question.sh text TST-1 complex-ticket LOG"
  "binding" "plan-binding.sh check TST-1 --log-file LOG"
  "implement gate" "gate-check.sh TST-1 LOG LOG.hb --mode implement"
  "prep" "gate-reconcile-prep.sh TST-1"
  "prep file" "gate-reconcile-prep.sh TST-1 --comments-file COMMENTS"
  "finish amend" "gate-reconcile-finish.sh TST-1 amend --body-file COMMENTS"
  "finish hold" "gate-reconcile-finish.sh TST-1 hold --reason unanswered_questions"
  "finish clean" "gate-reconcile-finish.sh TST-1 clean-recorded"
  "flow human" "../skills/ticket-flow/flow.sh TST-1 human-approve --provenance human"
  "flow ledger" "../skills/ticket-flow/flow.sh TST-1 human-approve --provenance ledger"
  "flow ledger iterate" "../skills/ticket-flow/flow.sh TST-1 pr-iterate --provenance ledger"
  "flow policy" "../skills/ticket-flow/flow.sh TST-1 human-approve --provenance policy"
  "flow reject" "../skills/ticket-flow/flow.sh TST-1 human-reject"
)

trace() {
  local i name cmd words word args rc out
  for ((i = 0; i < ${#CALLS[@]}; i += 2)); do
    name="${CALLS[i]}" cmd="${CALLS[i + 1]}"
    root_new
    printf '%s\n' '2026-01-01T00:00:00Z|META|autonomy|info|auto' >"$R/auto.log"
    printf 'src/a.ts\tTST-9\tplan\tCONFLICT\tsame file\n' >"$R/rows"
    printf '[{"createdAt":"2026-02-01T00:00:00Z","user":{"name":"P"},"body":"Use the left one."}]\n' >"$R/comments"
    args=()
    read -r -a words <<<"$cmd"
    for word in "${words[@]}"; do
      case "$word" in
      "#TD"*) word="$TD${word#"#TD"}" ;;
      LOG | LOG.hb) word="$LOG${word#LOG}" ;;
      AUTO) word="$R/auto.log" ;;
      ROWS) word="$R/rows" ;;
      COMMENTS) word="$R/comments" ;;
      esac
      args+=("$word")
    done
    out=$(run bash "$L/${args[0]}" "${args[@]:1}" 2>&1 </dev/null)
    rc=$?
    printf '== %s rc=%s\n%s\n-- notes, plan, stage, log\n' "$name" "$rc" "$out"
    cat "$TD/notes.md" "$TD/simple-fix.md"
    jq -cS '[.stage, .approved, .approval_provenance]' "$MF"
    tail -n +6 "$LOG"
  done
  root_new
  echo "== set_ticket_approval ledger"
  run bash -c 'source "$0/manifest-write.sh"; set_ticket_approval TST-1 true ledger; echo "rc=$?"' "$L" 2>&1
  echo "== plan_binding_hold_message"
  run bash -c 'source "$0/plan-binding.sh"; PB_DETAIL=why plan_binding_hold_message TST-1; echo' "$L" 2>&1
}

if [ -n "$RECORD" ]; then
  copy_plugin "$RECORD"
  mkdir -p "$(dirname "$FIXTURE")"
  trace | norm >"$FIXTURE"
  wc -l "$FIXTURE"
  exit 0
fi

# ── Not managed: as before E3 ────────────────────────────────────────────────
copy_plugin "$PLUGIN"
for d in "" "$ONE_USER"; do
  deployment "$d"
  trace | norm >"$W/now.txt"
  if diff -u "$FIXTURE" "$W/now.txt" >"$W/diff.txt"; then ok; else
    bad "unmanaged output changed (deployment: '${d:-none}')"
    head -40 "$W/diff.txt"
  fi
done

# ── Who says that it is managed ──────────────────────────────────────────────
managed() { (source "$L/worker-zone.sh" && wz_managed); }
root_new
# Every form of the text: fleetd/tests/test_assurance.py, with fleetd's rule.
for d in "$MANAGED" '{"two_user": true}' '{"managed": false}' '"managed": false' "${ONE_USER%\}}"; do
  deployment "$d"
  managed && ok || bad "managed: $d"
done
for d in "" "$ONE_USER" "${MANAGED/\"managed\": true/\"managed\": false}"; do
  deployment "$d"
  managed && bad "not managed: $d" || ok
done
# A file that cannot be trusted refuses: writable by others, a link, empty.
deployment "$ONE_USER"
chmod 666 "$W/deployment.json"
managed && ok || bad "a file others can write"
mv "$W/deployment.json" "$W/real.json"
ln -s "$W/real.json" "$W/deployment.json"
managed && ok || bad "a link"
ln -sfn /nowhere "$W/deployment.json"
managed && ok || bad "a dangling link"
deployment ""
: >"$W/deployment.json"
chmod 644 "$W/deployment.json"
managed && ok || bad "an empty file"
deployment "$MANAGED"
sed "s#^_WZ_ROOT_UID=.*#_WZ_ROOT_UID=54321#" "$L/worker-zone.sh" >"$W/other.sh"
(source "$W/other.sh" && wz_managed) && ok || bad "a file of another user"
# Nothing in the environment turns it off.
(export _WZ_DEPLOYMENT=/nowhere _WZ_MODE=plain CONTROL_ENFORCED=0 && source "$L/worker-zone.sh" && wz_managed) && ok || bad "the environment"

# ── Every command that records a decision refuses (4.9, T45) ────────────────
SAYS="This deployment records decisions in its dashboard. Open TST-1 there, then Decisions. Nothing was recorded."
refuses() { # <name> <rc> <cmd...>
  local name="$1" want="$2" out rc before
  shift 2
  root_new
  before=$(state)
  out=$(run bash "$@" 2>&1 </dev/null)
  rc=$?
  is "$name: exit, no terminal" "$rc" "$want"
  has "$name: text, no terminal" "$out" "$SAYS"
  out=$(
    export HOME="$W/home" REPOS_ROOT="$R" CLAUDE_SKILLS_LIB="$L" TICKET_TMP_DIR="$R/tmp" \
      FLEET_PIPELINE_LOG_DIR="$R/logs" TICKET_FLOW_LOCK_DIR="$R/tmp"
    cd "$R" && human_pty TST-1 bash "$@" 2>&1
  )
  rc=$?
  is "$name: exit, at a terminal" "$rc" "$want"
  has "$name: text, at a terminal" "$out" "$SAYS"
  hasnt "$name: no prompt" "$out" "anything else aborts"
  is "$name: nothing written" "$(state)" "$before"
}
S="$W/p/skills"
for d in "$MANAGED" ""; do
  if [ -n "$d" ]; then deployment "$d"; else
    deployment "$ONE_USER" # one that cannot be trusted
    chmod 666 "$W/deployment.json"
  fi
  refuses "approve.sh" 4 "$S/ticket-approve/approve.sh" TST-1
  refuses "reject.sh" 4 "$S/ticket-reject/reject.sh" TST-1
  refuses "regression-ack.sh" 4 "$L/regression-ack.sh" TST-1
  refuses "flow.sh human-approve" 15 "$S/ticket-flow/flow.sh" TST-1 human-approve
  refuses "flow.sh human-approve human" 15 "$S/ticket-flow/flow.sh" TST-1 human-approve --provenance human
  refuses "flow.sh human-reject" 15 "$S/ticket-flow/flow.sh" TST-1 human-reject
  refuses "flow.sh pr-iterate human" 15 "$S/ticket-flow/flow.sh" TST-1 pr-iterate --provenance human
done

deployment "$MANAGED"
# fleetd's own label, for the one trigger; the other uses of it are refused.
root_new
run bash "$S/ticket-flow/flow.sh" TST-1 human-approve --provenance ledger >/dev/null 2>&1
is "ledger label" "$(jq -c '[.stage,.approved,.approval_provenance]' "$MF")" '["Ready",true,"ledger"]'
root_new
run bash "$S/ticket-flow/flow.sh" TST-1 pr-iterate --provenance ledger >/dev/null 2>&1 && bad "pr-iterate with ledger" || ok
is "ledger label, pr-iterate" "$(jq -c .stage "$MF")" '"Approve"'

for d in "$MANAGED" ""; do
  deployment "$d"
  root_new
  run bash -c 'source "$0/manifest-write.sh"; set_ticket_approval TST-1 true ledger' "$L" >/dev/null 2>&1
  is "the manifest's label, deployment '$d'" "$?" "$([ -n "$d" ] && echo 0 || echo 3)"
done
deployment "$MANAGED"

# ── The facts file, the copy and the answers: only control's own ─────────────
root_new
X="$R/exchange/TST-1"
mkdir -p "$X/TST-1.plan/change"
printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_ENFORCED=1\n' >"$X/TST-1.facts"
printf '# Approved\n' >"$X/TST-1.plan/simple-fix.md"
echo '{"answers":[],"rejection":null}' >"$X/answers.json"
chmod -R go-w "$X"
facts() { # <env...> — CONTROL_ENFORCED, the copy, the answers
  run env FLEET_CONTROL_FACTS_DIR="$X" "$@" bash -c 'source "$0/control-facts.sh"
    control_facts_load TST-1 2>/dev/null
    echo "${CONTROL_ENFORCED:-no} $(control_plan_copy TST-1 || echo no) $(control_answers_file TST-1 || echo no)"' "$L" | norm
}
P=@W@/root/exchange/TST-1
is "all there" "$(facts)" "1 $P/TST-1.plan $P/answers.json"
is "the mark from the environment" "$(facts CONTROL_ENFORCED=1 FLEET_CONTROL_FACTS_DIR=)" "no no no"
# expect <what is not control's> — the one of the three that is missing then.
expect() {
  case "$1" in
  TST-1.facts) echo "no $P/TST-1.plan $P/answers.json" ;;
  TST-1.plan) echo "1 no $P/answers.json" ;;
  answers.json) echo "1 $P/TST-1.plan no" ;;
  esac
}
for what in TST-1.facts TST-1.plan answers.json; do
  chmod o+w "$X/$what"
  is "$what others can write" "$(facts)" "$(expect "$what")"
  chmod o-w "$X/$what"
  mv "$X/$what" "$X/moved"
  ln -s "$X/moved" "$X/$what"
  is "$what is a link" "$(facts)" "$(expect "$what")"
  rm -f "${X:?}/${what:?}"
  mv "$X/moved" "$X/$what"
done
mv "$X/answers.json" "$X/moved"
mkdir -m 755 "$X/answers.json"
is "a folder for a file" "$(facts)" "$(expect answers.json)"
rmdir "$X/answers.json"
mv "$X/moved" "$X/answers.json"
deployment "${MANAGED/\"control_uid\": $EUID/\"control_uid\": 54321}"
is "files of another user than control" "$(facts)" "no no no"
deployment ""
is "not managed" "$(facts)" "no no no"
deployment "$MANAGED"

in_worker() { run env FLEET_CONTROL_FACTS_DIR="$X" "$@" 2>&1; }
out=$(in_worker bash "$L/ticket-dir.sh" plan TST-1 --log-file "$LOG")
has "the copy is the plan" "$out" "PLAN_PATH=$X/TST-1.plan/simple-fix.md"
has "ticks go to the working file" "$out" "PLAN_WORK=./TST-1--thing/simple-fix.md"
out=$(in_worker bash "$L/gate-check.sh" TST-1 "$LOG" "" --mode implement)
is "the copy says that the work may start" "$out" "IMPLEMENT_AUTH=approved"
printf '\n## Rework Attempt 1\n\n- [ ] 9.9 again\n' >>"$TD/simple-fix.md"
out=$(in_worker bash "$L/remediation-check.sh" status TST-1 --ticket-dir "$TD")
out2=$(run bash "$L/remediation-check.sh" status TST-1 --ticket-dir "$TD" 2>&1)
is "rework is read from the working file" "$out" "$out2"
mv "$X/TST-1.plan/simple-fix.md" "$R/gone.md"
out=$(in_worker bash "$L/ticket-dir.sh" plan TST-1 --log-file "$LOG")
has "a copy that is not whole is no plan" "$out" "is not whole"
hasnt "and not the working file" "$out" "PLAN_PATH="
echo '- [ ] 1.1 x' >"$X/TST-1.plan/change/tasks.md"
out=$(in_worker bash "$L/ticket-dir.sh" plan TST-1)
has "an openspec copy" "$out" "CHANGE_DIR=$X/TST-1.plan/change/"

# ── The regression risk: what was approved, and the way out of each stop ─────
# risk_new — a ticket whose risk is on record and in the approved copy.
risk_new() {
  root_new
  X="$R/exchange/TST-1"
  mkdir -p "$X/TST-1.plan"
  cp "$TD/notes.md" "$TD/simple-fix.md" "$X/TST-1.plan/"
  chmod -R go-w "$X"
  run bash "$L/regression-risk.sh" record TST-1 "$TD/notes.md" >/dev/null 2>&1
}
risk_check() { # sets $out
  out=$(in_worker bash "$L/regression-risk.sh" check TST-1 "$TD/notes.md" --log-file "$LOG")
}
set_manifest() { jq -c "$1" "$MF" >"$R/m" && cat "$R/m" >"$MF"; }
# risk_stop <reason> <break> <repair> <words of the text>: the stop, its text,
# and that what the text names ends it.
risk_stop() {
  risk_new
  eval "$2" # trust-ok: this file's own words
  risk_check && bad "$1: no stop" || ok
  has "$1: reason" "$out" "REGRESSION_RISK_REASON=$1"
  has "$1: the repair" "$out" "$4"
  hasnt "$1: no command" "$out" "regression-ack"
  risk_check && bad "$1: ends by itself" || ok
  eval "$3" # trust-ok: this file's own words
  risk_check && ok || bad "$1: the repair did not end it: $out"
}
risk_new
risk_check && ok || bad "the approved risk: $out"
cat "$TD/context.md" >"$TD/notes.md"
risk_check && ok || bad "the working notes.md does not count: $out"
COPY='$X/TST-1.plan/notes.md'
risk_stop section-removed "cp \"$COPY\" \"\$R/was\"; echo '# T' >\"$COPY\"" "cat \"\$R/was\" >\"$COPY\"" "Put the Regression Risk section back"
risk_stop section-removed "echo '# T' >\"$COPY\"; set_manifest '.regression_acks = [.regression_risks[] | {risk, provenance: \"human\"}]'" \
  "jq -r '.regression_risks[-1].body | \"## Regression Risk\\n\\n\" + .' \"\$MF\" >\"$COPY\"" "under regression_risks"
risk_stop hand-edit "echo '**Status:** ACKNOWLEDGED' >>\"$COPY\"" "sed -i '/Status:/d' \"$COPY\"" 'Delete the line "**Status:** ACKNOWLEDGED"'
risk_stop provenance "set_manifest '.regression_acks = [.regression_risks[] | {risk, provenance: \"policy\"}]'" "set_manifest 'del(.regression_acks)'" "Delete the entries of regression_acks"
if [ "$EUID" -ne 0 ]; then
  risk_stop record-failed "set_manifest 'del(.regression_risks)'; chmod 444 \"\$MF\"; chmod 555 \"\$(dirname \"\$MF\")\"" \
    "chmod 755 \"\$(dirname \"\$MF\")\"; chmod 644 \"\$MF\"" "Make the ticket's manifest file writable again"
fi
risk_stop unacknowledged "mv \"\$X/TST-1.plan\" \"\$R/gone\"" "mv \"\$R/gone\" \"\$X/TST-1.plan\"" "fleetd gives its worker the approved plan"

# An earlier version of the risk passes only when control says that the person
# saw it, or that the approval was the pipeline's own (5.10).
risk_new
earlier=$(printf '%s' '| gone | all |' | sha256sum | cut -d' ' -f1)
set_manifest ".regression_risks = [{risk: \"$earlier\", plain: true, body: \"| gone | all |\"}] + .regression_risks"
risk_check && bad "an earlier version nobody saw: no stop" || ok
for said in "by=person" "by=person ${earlier:0:12}"; do
  printf '%s\n' $said >"$X/TST-1.plan/approved-risks"
  risk_check && bad "an earlier version not on the list ($said): no stop" || ok
done
for said in "by=person $earlier" "by=policy"; do
  printf '%s\n' $said >"$X/TST-1.plan/approved-risks"
  risk_check && ok || bad "an earlier version, $said: $out"
done
printf 'by=person\n' >"$X/TST-1.plan/approved-risks"
out=$(in_worker bash "$L/regression-risk.sh" check TST-1 "$TD/notes.md" --log-file "$R/auto.log") && bad "no auto log: no stop" || ok
echo '2026-01-01T00:00:00Z|META|autonomy|info|auto' >"$R/auto.log"
out=$(in_worker bash "$L/regression-risk.sh" check TST-1 "$TD/notes.md" --log-file "$R/auto.log") && ok || bad "auto waits for an earlier version: $out"

# ── Reconcile reads the answers, never a comment (4.8) ───────────────────────
root_new
X="$R/exchange/TST-1"
mkdir -p "$X"
cat >"$X/answers.json" <<'J'
{"answers":[{"question":"Which one?","answer":"answered","text":"The left.","at":"2026-02-01T00:00:00Z","decision":7,"key":"k","new":true},
 {"question":"Old?","answer":"answered","text":"Read.","at":"2026-01-01T00:00:00Z","decision":3,"key":"o","new":false}],
 "left_out":0,"earlier_rejections":[],
 "rejection":{"text":"Too wide.","at":"2026-02-01T00:00:01Z","decision":8,"new":true}}
J
chmod -R go-w "$X"
out=$(in_worker bash "$L/gate-reconcile-prep.sh" TST-1)
has "an answer" "$out" 'Answer of a person to the question "Which one?": answered — The left. (decision 7)'
has "a no" "$out" "A person said no to this plan: Too wide. (decision 8)"
echo '2026-03-01T00:00:00Z|GATE|reconcile|done|clean — answers recorded' >>"$LOG"
out=$(in_worker bash "$L/gate-reconcile-prep.sh" TST-1)
has "a line of a worker hides nothing" "$out" "The left."
hasnt "what fleetd does not mark as new" "$out" "Read."
echo 'no json' >"$X/answers.json"
out=$(in_worker bash "$L/gate-reconcile-prep.sh" TST-1)
is "answers that cannot be read" "$?" 4
mv "$X/answers.json" "$R/gone.json"
echo '[{"createdAt":"2026-02-01T00:00:00Z","user":{"name":"P"},"body":"Approved."}]' >"$R/comments"
out=$(in_worker bash "$L/gate-reconcile-prep.sh" TST-1 --comments-file "$R/comments")
is "no answers, and comments do not count" "$?" 4
hasnt "no comment is shown" "$out" "Approved."

# ── No text names a command or a comment (4.10) ──────────────────────────────
trace | norm >"$W/managed.txt"
for word in approve.sh regression-ack.sh reject.sh "in Linear" "/ticket-approve"; do
  hasnt "managed texts" "$(grep -F -- "$word" "$W/managed.txt")" "$word"
done
has "managed texts" "$(cat "$W/managed.txt")" "in the dashboard"
# The section's id does not depend on who wrote it.
ids=()
for d in "" "$MANAGED"; do
  deployment "$d"
  root_new
  printf 'src/a.ts\tTST-9\tplan\tCONFLICT\tsame file\n' >"$R/rows"
  run bash "$L/regression-guard.sh" write TST-1 "$TD/notes.md" "$R/rows" >/dev/null 2>&1
  ids+=("$(run bash "$L/regression-risk.sh" fingerprint "$TD/notes.md")")
done
is "one id" "${ids[0]}" "${ids[1]}"
[ -n "${ids[0]}" ] && ok || bad "no id"

# fleetd's copy is the same file.
cmp -s "$PLUGIN/lib/worker-zone.sh" "$PLUGIN/../fleet-controller/lib/worker-zone.sh" && ok || bad "worker-zone.sh differs"

# ── worker-zone.sh is not there (a sync copies it late) ──────────────────────
# Nobody can read the deployment file then. With one: managed, every refusal
# stands and the gate lets nothing through. Without one: as before.
grep -rlF /etc/fleet-controller/deployment.json "$W/p" --include=*.sh | grep -v /tests/ |
  xargs sed -i "s#/etc/fleet-controller/deployment.json#$W/deployment.json#g"
mv "$L/worker-zone.sh" "$W/worker-zone.kept"
deployment ""
trace | norm >"$W/now.txt"
if diff -u "$FIXTURE" "$W/now.txt" >"$W/diff.txt"; then ok; else
  bad "no worker-zone.sh, no deployment file: another output"
  head -40 "$W/diff.txt"
fi
for d in "$MANAGED" "$ONE_USER"; do # the second cannot be told from the first
  deployment "$d"
  refuses "no worker-zone.sh: approve.sh" 4 "$S/ticket-approve/approve.sh" TST-1
  refuses "no worker-zone.sh: reject.sh" 4 "$S/ticket-reject/reject.sh" TST-1
  refuses "no worker-zone.sh: regression-ack.sh" 4 "$L/regression-ack.sh" TST-1
  refuses "no worker-zone.sh: flow.sh" 15 "$S/ticket-flow/flow.sh" TST-1 human-approve
  for mode in entry reapprove implement; do
    root_new
    jq -c '.stage = "Ready" | .approved = true | .approval_provenance = "human"' "$MF" >"$R/m" && mv "$R/m" "$MF"
    X="$R/exchange/TST-1"
    mkdir -p "$X/TST-1.plan"
    cp "$TD/simple-fix.md" "$X/TST-1.plan/"
    printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_ENFORCED=1\n' >"$X/TST-1.facts"
    chmod -R go-w "$X"
    out=$(in_worker bash "$L/gate-check.sh" TST-1 "$LOG" "" --mode "$mode" </dev/null)
    is "no worker-zone.sh: gate $mode" "$(($? > 0))" 1
    hasnt "no worker-zone.sh: gate $mode" "$out" "IMPLEMENT_AUTH=approved"
  done
done
mv "$W/worker-zone.kept" "$L/worker-zone.sh"

echo "test-managed-deployment: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
