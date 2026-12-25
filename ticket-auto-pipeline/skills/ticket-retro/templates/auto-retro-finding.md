<!--
  Handover text of an issue that pipeline-postmortem.sh files (labels:
  auto-retro, severity:Pn). The script puts it under "Handover Package" of the
  agent-handoff body. The target may be a public repository: add no placeholder
  for a ticket, a run, a log path or a log line.
-->
- Signature: `{SIGNATURE}`
- Signal: `{SIGNAL_TYPE}` in phase `{PHASE}`
- Exit path: `{EXIT_PATH}`
- Gate-stop code: `{GATE_STOP_CODE}`
- Classification: `{CLASSIFICATION}`

Start at the code that writes this signal in phase `{PHASE}`. The run that showed it is not named here: this file holds no ticket, run or log data.

*Filed by [ticket-auto-pipeline post-mortem](https://github.com/willard-pro/claude-plugins/blob/main/ticket-auto-pipeline/lib/pipeline-postmortem.sh)*
