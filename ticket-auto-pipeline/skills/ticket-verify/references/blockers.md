# Blocked criteria and env-start failures

Read per the SKILL.md Step 1k condition.

## A scripting ban is not a UI ban (#1005)

- A project rule that bans scripting or calling an endpoint (a script, `curl`, a direct API
  call) does not ban the normal UI navigation that calls it. Click through the UI unless the
  rule names the UI path or says the UI is banned too.
- Unsure whether a rule covers a criterion's UI path? Decide before the run, not at the end.
  Write it in the plan as an open question that names the rule and the criterion. Then stop
  before Step 3 with `VERDICT: BLOCK`, and `UNADDRESSED` naming the rule, the criterion and the
  decision a person must make.
- `BLOCK` means "no code defect, a person must decide". It holds the ticket for a person and
  never sends it back to re-implement. Never return `BLOCK` for a criterion you can reach.

## A service fails on an unresolved placeholder (#1009)

When a service does not start because a `${...}` placeholder is unresolved (`Could not resolve
placeholder ...`), do not blame missing config yet. Check, in this order:

1. The config server. Call its health endpoint (for example `/management/health` or
   `/actuator/health` on its port). Search the service log for `Could not locate
   PropertySource` or `Connection refused` to it. A config server that is down gives the
   service no config at all.
2. Out-of-memory kills: `journalctl -t earlyoom --since -2h` and
   `dmesg | grep -i -E 'out of memory|killed process'`. A killed config server or registry is
   the cause, not the key.
3. Only then the config value itself.

Name the real cause in the failure report and the REMEDIATION_BRIEF (for example "config server
down: killed for memory"), never "missing config" when the server was down.
