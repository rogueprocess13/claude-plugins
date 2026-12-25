# fleetd Process Supervision

`fleetd` is a long-lived daemon. Every crash-recovery guarantee it provides —
worker adoption, generation fencing, startup orphan reconciliation — only
takes effect once fleetd's own process comes back up after a crash. Without
external supervision, a fleetd crash silently ends the fleet run with no
automatic recovery of any kind. This document covers how to keep fleetd
running.

## The start script

`fleet-controller/bin/fleetd-start.sh` starts fleetd. Each time it runs it
asks the resolver (`lib/plugin-root.sh`) which folder holds the installed
`fleet-controller` and then runs
`python3 <that folder>/fleetd/__main__.py "$@"`. A plugin update puts the new
version in a new folder, so a start command that names one folder, or a
`PYTHONPATH` that names one, keeps starting the old version. The script does
not.

- **Copy it once to a stable place**, for example
  `sudo install -m 0755 fleet-controller/bin/fleetd-start.sh /usr/local/bin/`.
  An old copy still starts the installed version, so the copy needs no
  update. Do not point a unit or a watchdog at the script inside a versioned
  folder of the plugin cache: Claude Code removes an old version's folder
  some days after an update.
- A copy outside a plugin folder reads `~/.claude/skills/lib/plugin-root.sh`
  (synced at session start) and `~/.claude/plugins/installed_plugins.json`
  of the user it runs as. Run it as the user who installed the plugins.
- From a source checkout the script runs the checkout's own fleetd. A
  development root recorded in `~/.claude/skills/lib/.plugin-root` (a
  `--plugin-dir` session) also wins over the install record, as for every
  other lookup.
- With no install record it runs the tree it is in. With neither it prints
  one line and exits 1.
- Arguments are passed to fleetd (`--state-dir`, `--port`, `--pidfile`,
  `--bind`). The script `exec`s, so the supervisor sees fleetd's own process
  and exit code.
- `python -m fleet-controller.fleetd` still works from a source checkout. It
  cannot work from the plugin cache, where the folder is named by version.
  Not with `FLEET_CONTROL_FACTS` on: a person's `approve.sh` looks for
  `fleetd/__main__.py` in fleetd's command line and does not see a fleetd
  started this way, so fleetd refuses that start
  (`CONTROL_FACTS_START_NOT_SEEN`; `docs/control-recorded-facts.md`,
  "approve.sh and the switch file").

**Hand-written unit or watchdog (one-time step).** Replace the start command
(`python3 -m fleet-controller.fleetd`, with its `PYTHONPATH` line) by the
absolute path of your copy of `fleetd-start.sh`. The process command line is
then `python3 <folder>/fleetd/__main__.py ...`, so a watchdog's
`pgrep -f 'fleet-controller.fleetd'` no longer matches and would start a
second fleetd every minute (each one fails the single-instance lock and
exits). The pattern to use is `fleetd/__main__.py`. A workspace's own
`fleet-start.sh` and `fleet-stop.sh` are not part of the plugin: change their
start command and any `pgrep`/`pkill` pattern the same way. A script that
reads the pidfile must take its first line: line 1 is the PID, line 2 is the
fleet-controller version.

## fleetd behind the installed version

A plugin update does not restart fleetd. A fleetd started from the plugin
cache compares its own version with the install record each cycle
(`FLEETD_VERSION_CHECK`, default `auto`; a fleetd run from a source checkout
never compares). Two differing reads one cycle apart count as "behind".

- **`warn`** (the `auto` choice with no service manager): fleetd keeps
  running. One log line each cycle, one Slack notice per version pair, and a
  `Version:` line on the dashboard, the monitor and the overseer status.
  `GET /health` has `version`, `installed_version` and `version_drift`.
  Restart fleetd by hand.
- **`exit`** (the `auto` choice when `INVOCATION_ID` is set, which systemd
  does): fleetd starts no new worker from the queue and exits with code
  **75** at a cycle boundary with no spawn in flight. Its supervisor starts
  it again through the start script, on the installed version.
  - Under a service manager fleetd first waits until no worker is running:
    systemd stops a unit's remaining processes when its main process exits
    (`KillMode=control-group`, the default), so a running worker would be
    stopped, not adopted.
  - With `FLEETD_VERSION_CHECK=exit` and no service manager (a cron
    watchdog) running workers are left alone and the next fleetd adopts
    them.
- **Loop guard.** Before it exits fleetd writes the version pair to
  `<state_dir>/fleetd-version-exit.json`. A fleetd that starts and finds
  itself behind by the same pair warns and stays up; the start command still
  names the old version. The file is removed when the versions agree.
- `FLEETD_VERSION_CHECK=off` disables the check.

## Primary path: systemd

A systemd unit ships at `fleet-controller/systemd/fleetd.service`. Its
`ExecStart` is `/usr/local/bin/fleetd-start.sh`; copy the start script there
first (see above), or change the path. In a system unit `%h` is root's home,
so write an absolute path; in a user unit `%h/.local/bin/fleetd-start.sh`
works.

### System unit (root)

```bash
sudo install -m 0755 fleet-controller/bin/fleetd-start.sh /usr/local/bin/
sudo cp fleet-controller/systemd/fleetd.service /etc/systemd/system/
# Edit the unit: WorkingDirectory, FLEET_STATE_DIR, User, Group.
sudo systemctl daemon-reload
sudo systemctl enable --now fleetd
sudo systemctl status fleetd
```

### User unit (no root)

```bash
mkdir -p ~/.config/systemd/user
cp fleet-controller/systemd/fleetd.service ~/.config/systemd/user/
install -D -m 0755 fleet-controller/bin/fleetd-start.sh ~/.local/bin/fleetd-start.sh
# Edit the unit: remove User=/Group= (user units cannot set them), set
# ExecStart=%h/.local/bin/fleetd-start.sh and WorkingDirectory/FLEET_STATE_DIR
# to your paths.
systemctl --user daemon-reload
systemctl --user enable --now fleetd
systemctl --user status fleetd
```

### Unit behavior

- `Type=simple` — fleetd stays in the foreground; systemd tracks it directly.
- `Restart=always` — restarts fleetd after every exit of its process, clean
  or not (a crash, an OOM kill, fleetd's own exit 75). Only a stop asked for
  through systemd (`systemctl stop fleetd`) stays stopped.
- `RestartSec=5` — bounded restart delay.
- `StartLimitIntervalSec=600` / `StartLimitBurst=10` — a persistently
  crashing fleetd stops looping after 10 starts in 10 minutes and waits for
  operator intervention instead of restarting forever.
- The unit sets `FLEET_STATE_DIR` explicitly: fleetd's durable state (spawn
  queue, run registry, fence markers) lives under the workspace, never `/tmp`.
- **State-dir contract**: `FLEET_STATE_DIR` must be the directory that
  DIRECTLY CONTAINS the per-ticket pipeline logs (`{tid}-pipeline.log`).
  Workers write their logs to `$PWD/logs`, and `WorkingDirectory` is the
  workspace root — so the state dir is the workspace's `logs/` directory.
  Detection and startup reconciliation glob
  `{FLEET_STATE_DIR}/*-pipeline.log`; pointing the state dir anywhere that
  holds no pipeline logs makes both silent no-ops.

### Race safety with the single-instance lock

fleetd enforces single-instance semantics with an `fcntl.flock` on its
pidfile. If systemd's restart races an instance that is still shutting down
(still holding the lock), the new instance fails the lock and exits — it
never runs as a second concurrent supervisor against the same workspace.
The kernel releases the lock when the prior process exits, so the *next*
restart attempt proceeds normally. This is existing fleetd behavior —
systemd's restart mechanism composes with it without modification.

## Fallback path: cron watchdog (hosts without systemd)

A minimal cron watchdog achieves the same automatic-restart guarantee on
hosts without systemd. It checks whether a fleetd process is alive and
starts one if not:

```bash
# /etc/cron.d/fleetd-watchdog — every minute
* * * * * root pgrep -f 'fleetd/__main__.py' >/dev/null || /usr/local/bin/start-fleetd.sh >> /var/log/fleetd-watchdog.log 2>&1
```

`start-fleetd.sh`:

```bash
#!/usr/bin/env bash
# Start fleetd in the background, detached from the terminal.
cd /path/to/tickets-workspace || exit 1
# State-dir contract: must be the directory that directly contains the
# per-ticket pipeline logs (workers write to $PWD/logs).
export FLEET_STATE_DIR=/path/to/tickets-workspace/logs
# fleetd-start.sh is the plugin's start script, copied once (see above). It
# must run as the user who installed the plugins: it reads that user's
# ~/.claude/plugins. Add FLEETD_VERSION_CHECK=exit to let fleetd exit for
# this watchdog to start the installed version after an update.
nohup /usr/local/bin/fleetd-start.sh >> /var/log/fleetd.log 2>&1 &
```

Notes on the cron fallback:

- `pgrep -f` matches the fleetd command line, which is
  `python3 <folder>/fleetd/__main__.py` when fleetd is started through the
  start script. A pattern of `fleet-controller.fleetd` matches only a fleetd
  started with `python -m`. It does not verify the lock,
  which is fine — if a stale process lingers, the fresh fleetd fails its own
  single-instance lock and exits, exactly as with systemd.
- The watchdog itself is stateless cron, not a custom daemon: a watchdog
  daemon would need its own supervision, which does not converge.
- Startup is bounded to a one-minute granularity — acceptable for a
  recovery mechanism whose next steps (orphan reconciliation, detection)
  run on 30-second cycles anyway.

## Verifying supervision

1. Start fleetd under the chosen supervisor.
2. `kill -9 $(pgrep -f 'fleetd/__main__.py')`.
3. Confirm the supervisor restarts it (systemd: `systemctl status fleetd`
   shows a restart; cron: wait up to a minute).
4. Confirm the health endpoint responds again:
   `bash ~/.claude/skills/lib/fleetd-http.sh GET /health` (on TCP this is
   `curl -s http://127.0.0.1:21001/health`; with `FLEETD_LISTEN=unix:<path>`
   the helper uses the socket).
5. Confirm exactly one instance holds the lock (the health payload shows
   one supervisor; a second concurrent instance is impossible by design).

## How fleetd starts and stops its own children

This page is about what keeps fleetd running. For the processes fleetd starts:

- **One module.** `fleetd/spawn_backend.py` starts, signals, checks and reaps every worker and both sidecars (the telemetry exporter and the observer).
- **Two-user deployment.** Workers are started and signalled by a root-owned spawner that outlives fleetd, so a fleetd restart does not touch them (`docs/spawner-protocol.md`). The rules below are for the local backend and for the sidecars.
- **Group or session.** A worker leads its own process group in fleetd's session. With `FLEET_WORKER_NEW_SESSION=true` it leads its own session and has no controlling terminal. Under a service manager fleetd has no terminal, so the setting changes nothing there. A watchdog that matches fleetd with `pgrep -f 'fleetd/__main__.py'` is not affected either way.
- **Checked signal.** fleetd signals a worker's group only when the process's start time is the one it recorded. Process id 1 and fleetd's own group are never signalled.
- **Environment.** `FLEET_WORKER_ENV_MODE` (default `inherit`) and `FLEET_WORKER_ENV_ALLOW` are read from fleetd's environment, so they belong in the service's environment file, and a change needs a fleetd restart. The unit or watchdog needs no other change.

None of this is a security boundary: fleetd and its workers run as one Linux user. See `fleet-controller/CLAUDE.md`, "Worker environment".
