# Spawner protocol, version 1

In a two-user image a root-owned process, the **spawner**, starts every worker as the worker user. fleetd runs as the control user and cannot start, signal or wait for a worker itself. It asks the spawner over a Unix stream socket. This page is the contract between the two: `fleetd/spawner_client.py` and `fleetd/spawner_backend.py` are the client, and the Dexter image ships the server. The cases in `fleetd/tests/fixtures/spawner/` are part of the contract.

Structure, not a security boundary, until the split is on and the self-check passes on the built image.

The words MUST, MUST NOT and MAY are requirements on the server, unless the client is named.

## Contents

- [Transport and framing](#transport-and-framing)
- [Versions](#versions)
- [Peers](#peers)
- [Order of checks](#order-of-checks)
- [Handles and their life](#handles-and-their-life)
- [The sweep](#the-sweep)
- [Requests](#requests)
- [Environment](#environment)
- [Captures](#captures)
- [Error codes](#error-codes)
- [Client rules](#client-rules)
- [Fixtures](#fixtures)

## Transport and framing

- The socket is a Unix stream socket. Its path is `spawner_socket` in `/etc/fleet-controller/deployment.json`.
- One connection carries exactly one request and one reply. The client sends one line, the server sends one line and closes. `shell` is the one reply that carries a descriptor.
- A line is one JSON object in UTF-8, ended by one `\n`. It is at most **65536 bytes with the `\n`**, in both directions.
- The server reads up to the first `\n` and ignores every byte after it.
- 65536 bytes with no `\n` among them: `TOO_LONG`. A connection that ends before the `\n`, or that sends no whole line within 5 seconds: the server closes it with no reply.
- Not UTF-8, not JSON, not an object, or an object with a key twice (at any depth): `BAD_JSON`.
- The client never passes a descriptor. The server MUST close any it receives (`SCM_RIGHTS`) and answer `BAD_FIELD` with `detail` `descriptor`.
- The server serves connections at the same time. A slow `job` or `probe` MUST NOT delay `signal`, `alive` or `wait`.

Every request has `v` (integer) and `request` (string). Every reply has `v` and `ok`:

```json
{"v": 1, "ok": true}
{"v": 1, "ok": false, "error": "NO_SUCH_HANDLE"}
```

An error reply MAY have `detail`: at most 200 characters, a field name, an environment name or an errno name. It never holds the value of an environment variable, an argument or a secret.

Integers are JSON numbers with no fraction. `true` and `false` are never accepted as integers. A string with a lone surrogate (`\ud800`) is `BAD_FIELD`.

## Versions

This page is version 1. A request whose `v` is missing, is not an integer or is not supported is answered with the server's own version and the list it supports:

```json
{"v": 1, "ok": false, "error": "VERSION_UNSUPPORTED", "versions": [1]}
```

Requests are strict: a field this page does not name is `UNKNOWN_FIELD`. Replies are open: a client ignores reply fields it does not know, so a server MAY add one without a new version. A new request field, a changed type or a changed meaning needs a new version.

## Peers

The server reads `SO_PEERCRED` of every connection.

| Peer | May send |
|---|---|
| control uid | every request |
| uid 0 | `shell`, `mode`, and `selftest` in a test build |
| any other uid | nothing: `PEER_REFUSED` at once, before the request is read |

A refusal is logged with the uid and the pid.

## Order of checks

The first failing check decides the code:

1. Peer uid is control or 0, else `PEER_REFUSED`.
2. Framing: `TOO_LONG`, `BAD_JSON`.
3. `v`: `VERSION_UNSUPPORTED`.
4. `request`: missing, not a string, or not a request of this build: `UNKNOWN_REQUEST`.
5. The peer may send this request, else `PEER_REFUSED`.
6. Fields: first every key is known (`UNKNOWN_FIELD`), then every required key is there (`MISSING_FIELD`), then types, lengths and patterns (`BAD_FIELD`). `detail` is the field's name.
7. The request's own checks, in the order its section gives.

## Handles and their life

A **handle** is a string the server makes for each `start` and `shell`: 1 to 64 characters of `A-Z a-z 0-9 _ -`, never used twice in the life of the server, not derivable from a pid.

A handle has one of two states, `running` and `exited`, and then it is released and gone.

- **`running`** lasts from the start until all of this is done: the leader has exited, [the sweep](#the-sweep) has ended, what the output pipes still hold is read, and the capture files are closed. So when a client sees `exited`, the captures are complete. After the sweep the server reads each pipe until it is empty or at its end and then closes it: it never waits for an end of file, because another process may hold the write end.
- **`exited`** lasts until a `wait` with `release` true. Only a [`shell`](#shell) may be released by the server itself. The exit is kept for as long as that takes, also across a restart of fleetd.
- **The server MUST NOT reap the leader before the handle is released.** It learns of the exit with `waitid(..., WEXITED | WNOWAIT)` and leaves the process as a zombie. So the pid and the session id of an unreleased handle can never belong to another process, and one pid never stands for two unreleased handles.
- At most 64 handles of all kinds may be unreleased, else `LIMIT_REACHED`. A start in progress takes one of the 64 places.
- A handle is **live** while its leader has not exited. A `job`, a `selftest` and a `probe` have no handle that a client can name, but while their leader runs they are live handles for the sweep.

## The sweep

The sweep ends what a worker leaves behind. The server runs it after every leader exit (a job's, a selftest's and a probe's included) and after every `KILL`.

It ends, with `KILL`, every process of the worker uid, unless one of these is true:

- its session is the session of a live handle, or
- its parent chain reaches the leader of a live handle.

A worker's tools run commands in sessions of their own, so the session alone does not say whose a process is. The parent chain does, because **every leader is a child subreaper** (`PR_SET_CHILD_SUBREAPER`, set before `exec` and kept across it): a detached child of a live leader stays below that leader, and what an ended leader leaves falls to PID 1 and is swept.

- **A zombie is never something to end.** A process that has ended and waits to be reaped has nothing left to stop, and no signal removes it. The server skips it, above all the leader of every unreleased handle, which the server itself keeps as a zombie: a sweep that counted it would never end, and no handle would reach `exited`.
- **State `Z` alone does not make a zombie.** A process whose first thread has ended while others still run reads `Z` too, and its code goes on. Only state `Z` with a thread count of at most 1 (field 20 of `/proc/<pid>/stat`) is a zombie (a process that is being reaped can read 0). With more threads the process is judged and ended like any other, and a leader in that state has not exited. The server takes the uid from the `Uid:` line of `/proc/<pid>/status`, never from who owns something in `/proc`: for a process in that state, and for one that is not dumpable, root owns the files in `/proc/<pid>`, not necessarily the folder.
- The sweep is done only after one whole pass that found nothing to end and in which every process of the worker uid was judged while none of them could fork (for example because the server stopped them all with `SIGSTOP` for the look and then continued the ones that stay). A process that was listed but gone when it was judged counts as not judged. Otherwise a process that keeps forking and exiting escapes the sweep.
- A parent chain that cannot be read to its end (a process on it exited meanwhile) is read again in the next pass. It is never a reason to end the process.
- A start in progress is never swept, at any point between the fork and the child's own session and uid.
- **It may not finish** (a fork bomb). One pass is bounded: it ends each process it found at most once. Between two passes the server serves other requests. The handle stays `running` until the sweep is done, however long that takes, and so does every other handle whose leader has exited.

## Requests

### `start`

Starts one process as the worker user.

| Field | Type | |
|---|---|---|
| `ref` | string, `^[A-Za-z0-9_-]{1,64}$` | required. The client's own id of this start |
| `kind` | `"worker"` or `"service"` | required |
| `argv` | array of 1 to 256 strings with no NUL; the first is an absolute path | required |
| `env` | object of at most 1024 names (`^[A-Za-z_][A-Za-z0-9_]*$`) to strings with no NUL | required |
| `cwd` | string, absolute path | required |
| `ticket` | string, `^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$` | required for `worker` |
| `generation` | integer, 0 to 999999999 | required for `worker` |
| `phase` | string, `^[A-Za-z0-9_-]{0,32}$` | optional, default `""` |
| `session_id` | string, `^[A-Za-z0-9_-]{0,64}$` | optional, default `""` |
| `capture` | object with exactly `stdout` and `stderr`, both [capture names](#captures) | required for `worker`. Without it a service's output is dropped |

Checks, in order:

1. The server has begun to stop: `STOPPING`.
2. `ref` is the `ref` of an unreleased handle or of a start in progress: this request is a **repeat** and starts nothing (below).
3. All 64 places are taken: `LIMIT_REACHED`.
4. Executable and arguments are on the server's allow-list for the kind, else `EXECUTABLE_REFUSED`.
5. Every environment name is allowed, else `ENV_REFUSED` with the name in `detail` ([Environment](#environment)).
6. `cwd` opens as a folder below the workspace with `openat2(RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS)`, else `CWD_REFUSED`.
7. Each capture name is one for its stream, the two names differ, and no running handle and no start in progress has either name, else `CAPTURE_NAME_REFUSED`.

**Reservation.** The checks and the reservation of the `ref`, both capture names and one of the 64 places are one atomic step: two requests never both pass on the same `ref`, the same name or the last place. The server does nothing slow before the reservation is made. A start that fails releases all of it.

**Repeat.** A repeat makes `start` safe to send again after a lost reply:

- Every field must have the value of the first request (an absent optional field counts as its default), else `BAD_FIELD` with `detail` `ref`.
- The first start has a handle: its reply is sent again, also when the handle is `exited`.
- The first start is in progress: the repeat waits for it and gets the same reply, success or failure.
- The first start failed or its handle was released: the `ref` is free, and the request is a new start.

A start in progress is not in `held`.

Then the child:

- `setsid`, and child subreaper ([The sweep](#the-sweep))
- `setgroups`, `setgid`, `setuid` to the worker
- the permitted, effective, inheritable and ambient capability sets empty
- `no_new_privs` set
- the bounding set holds at most the server's own start capabilities (`SETUID`, `SETGID`, `KILL`), which `no_new_privs` makes useless
- signal mask empty and every signal disposition the default
- no inherited descriptor above 2, standard input from `/dev/null`
- umask 002, `fchdir` to the descriptor of step 6, the environment, `exec`

A child that cannot do one of these MUST NOT `exec`. A failure in the child up to and including `exec` is `START_FAILED` with the errno name in `detail`; no handle is left.

```json
{"v": 1, "ok": true, "handle": "h-5f2a", "pid": 4711, "start_ticks": 998877}
```

`pid` is the leader, the process group and the session id. `start_ticks` is field 22 of `/proc/<pid>/stat`.

### `signal`

| Field | Type | |
|---|---|---|
| `handle` | string | required |
| `signal` | `"INT"`, `"TERM"` or `"KILL"` | required |

One request delivers the signal **exactly once** to each process of the leader's process group, the leader included: one `killpg`, and nothing to the leader besides. The leader leads its session, so it cannot leave that group, and it is not reaped, so the group's id cannot belong to anyone else. After `KILL` the server sweeps. The reply has `sent`: true when the leader had not exited, false for a handle whose leader has exited (that is not an error; nothing is sent). `NO_SUCH_HANDLE` for a handle that is not there.

There is no request that signals by pid.

### `alive`

Exactly one of `handle` (string) and `session` (integer, 2 or more), else `BAD_FIELD`. The reply has `alive` (boolean).

- By handle: true while the state is `running`. `NO_SUCH_HANDLE` when the handle is not there.
- By session: true when any process that is not a zombie has that session id, whether or not a handle is there for it. Never `NO_SUCH_HANDLE`.

### `wait`

Never blocks.

| Field | Type | |
|---|---|---|
| `handle` | string | required |
| `release` | boolean | optional, default false |

```json
{"v": 1, "ok": true, "state": "running"}
{"v": 1, "ok": true, "state": "exited", "exit_type": "exit", "exit_code": 0,
 "truncated": {"stdout": false, "stderr": false}}
```

`exit_type` is `exit` with the exit status (0 to 255), or `signal` with the signal's number, a positive integer. `truncated` says for each stream whether output was dropped. With `release` true on an `exited` handle the server reaps the process and forgets the handle after it has written the reply. With `release` true on a `running` handle nothing is released. A handle that is not there is `NO_SUCH_HANDLE`.

### `held`

No fields. Every unreleased handle, oldest first:

```json
{"v": 1, "ok": true, "handles": [
  {"handle": "h-5f2a", "ref": "a1b2", "kind": "worker", "ticket": "T-1",
   "generation": 3, "phase": "IMPLEMENT", "session_id": "11111111-aaaa",
   "pid": 4711, "start_ticks": 998877, "started_at": "2026-01-01T00:00:00Z",
   "state": "running", "exit_type": null, "exit_code": null,
   "capture": {"stdout": "T-1-implement-gen3.ndjson",
               "stderr": "T-1-implement-gen3.stderr"},
   "truncated": {"stdout": false, "stderr": false}}
]}
```

`kind` is `worker`, `service` or `shell`. For a kind with no ticket, `ticket` is `""` and `generation` is 0; `ref` is `""` for a shell. `capture` is null when the handle has none. `exit_type` and `exit_code` are null while `running`.

### `probe`

No fields. Runs the probe as the worker user and answers with what it measured:

```json
{"v": 1, "ok": true, "result": "fail",
 "items": {"2": "ok", "3": "fail", "4": "ok", "5": "ok", "7": "ok",
           "9": "ok", "10": "ok", "11": "ok", "12": "ok", "13": "ok"},
 "failed": [{"item": "3", "path": "/proc/1/environ", "errno": ""}],
 "failed_total": 1}
```

`items` has exactly the ten items 2, 3, 4, 5, 7, 9, 10, 11, 12 and 13, each `ok` or `fail`. `result` is `ok` only when every item is. `failed` has at most 100 rows, each `path` at most 200 characters, `errno` an errno name or `""`; `failed_total` counts them all. A row never holds a value that was read. A probe that does not start, does not end within 60 seconds or whose output the server cannot read is `PROBE_FAILED`.

### `job`

Runs one program from the allow-list (kind `job`) as the worker, to its end, and answers with its output.

| Field | Type | |
|---|---|---|
| `argv`, `env`, `cwd` | as for `start` | required |
| `timeout_ms` | integer, 1 to 600000 | required |

Checks 1 and 3 to 6 of `start`, where check 3 counts jobs: at most 32 jobs (a `selftest` counts as one) have a place, and one more is `LIMIT_REACHED`. These places are not among the 64 of the handles. A job's place is free again after its sweep.

A job has no handle, but it is a live one for [the sweep](#the-sweep) while it runs. At the limit the server sends `KILL` to its process group. The reply is sent after the sweep.

**A client that goes away does not end its job.** The job runs on to its own end or its time limit, the server drops the result, and the place is freed after the sweep as always. The server MUST NOT signal a job because its connection closed: a git write would be cut in half.

```json
{"v": 1, "ok": true, "exit_type": "exit", "exit_code": 0, "timed_out": false,
 "stdout": "aGVsbG8K", "stderr": "", "stdout_truncated": false,
 "stderr_truncated": false}
```

`stdout` is the base64 of the first 32768 bytes, `stderr` of the first 8192. The rest is read and dropped. A job that timed out has `timed_out` true, `exit_type` `signal` and `exit_code` 9.

### `shell`

| Field | Type | |
|---|---|---|
| `rows`, `cols` | integer, 1 to 1000 | required |

The server opens a new pseudo terminal, starts a login shell as the worker with it as controlling terminal, and sends the reply of `start` (`handle`, `pid`, `start_ticks`) with the terminal's master as the only descriptor, in one `SCM_RIGHTS` message with the first byte of the line. It keeps no copy of the master. Checks 1 and 3 of `start`. The client ends the shell with `signal` and takes the exit with `wait`.

The connection closes with the reply, as for every request. So that abandoned shells do not use up the 64 places, the server releases a shell's handle by itself:

- when the shell has exited and the reply to its request could not be delivered (the send failed or took only part of the line), at once;
- when the shell has been `exited` for 10 minutes and no `wait` released it;
- when uid 0 asked for the shell, as soon as it has exited: uid 0 may not send `signal` or `wait`.

None of these ends or releases a shell that still runs. A shell whose reply was not delivered gets the hangup of its terminal, because the server closes the master either way. Until the server releases the handle, `wait` answers as for any handle, and `NO_SUCH_HANDLE` after it. The server never releases the handle of a `start` by itself.

### `mode`

No fields. The server judges the deployment file by the rules of `fleetd/assurance.py` and answers:

```json
{"v": 1, "ok": true, "two_user": 1, "managed": 0}
```

Both are the integers 0 or 1. A bad file is `two_user` 1, `managed` 0.

### `capture-remove`

`name` (string, required): a [capture name](#captures), else `CAPTURE_NAME_REFUSED`. A name a running handle writes is `CAPTURE_IN_USE`. The reply has `removed`: false when there was no such file.

### `selftest`

Only in a **test build**: an image that holds the marker file `/opt/dexter-root/test-build`, owned by root and written when the image was built. Nothing else makes a test build: no environment variable, no request and no key of the deployment file. Without the marker the reply is the one for a request that does not exist, `UNKNOWN_REQUEST`. The fields, limits and reply of `job`, but any absolute path may be run. It lets a smoke test act as the worker.

## Environment

The server passes a name only when it is on its own list (`env-allow.txt`). These are refused whatever that list says:

- names the server sets itself: `PATH`, `HOME`, `TMPDIR`
- names that load or run something: every name that starts with `LD_` or `PYTHON`, and `BASH_ENV`, `ENV`
- control's credentials: `LINEAR_API_KEY`, `GITHUB_PERSONAL_ACCESS_TOKEN`, `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN`, and every name that matches `*SLACK*`, `*SMTP*`, `*DASHBOARD*TOKEN*`, `*DASHBOARD*SECRET*` or `FLEETD_*TOKEN*` (compared in upper case)

A refused name refuses the whole request (`ENV_REFUSED`); it is never dropped in silence. The worker's own values of the credential names come from the server's secrets file and are added after the request's.

`FLEET_WORKER_PID` and `FLEET_WORKER_START_TICKS` are the one exception: a copy in a request is dropped, and the server sets both after the fork to the pid and start ticks of the reply (not for `job` and `selftest`).

## Captures

A capture name is `^[A-Za-z0-9][A-Za-z0-9_-]{0,127}-gen[0-9]{1,9}\.(json|ndjson|stderr)$`: ticket, phase, generation and stream, as `fleetd/state_files.tsv` lists them. `stdout` takes `.json` or `.ndjson`, `stderr` takes `.stderr`; a name given for the other stream is `CAPTURE_NAME_REFUSED`.

Every pattern on this page matches the whole string. A name that ends in a newline does not match.

- The file is in the capture folder, `capture_dir` in the deployment file. Only the server writes there.
- The server makes both pipes and holds the read ends. It appends to a file that is there and never cuts the front, so an offset into the file stays good.
- When the file reaches the server's limit, or a write or the open fails, the server drops the output, records `truncated` for that stream, and **goes on reading the pipe**. A worker never blocks on its output and a start never fails because of it.
- The pipes do not depend on any client. A restart of fleetd does not touch them.

## Error codes

| Code | Meaning |
|---|---|
| `PEER_REFUSED` | this uid may not send this |
| `TOO_LONG` | no end of line in 65536 bytes |
| `BAD_JSON` | not one JSON object |
| `VERSION_UNSUPPORTED` | `v` is missing or not supported; `versions` lists what is |
| `UNKNOWN_REQUEST` | no such request in this build |
| `UNKNOWN_FIELD`, `MISSING_FIELD`, `BAD_FIELD` | `detail` names the field; `ref` also when a repeat differs from the first request |
| `STOPPING` | the server is ending; nothing is started any more |
| `LIMIT_REACHED` | 64 handles unreleased or being started, or 32 jobs running |
| `EXECUTABLE_REFUSED` | executable or arguments are not on the list |
| `ENV_REFUSED` | `detail` names the variable |
| `CWD_REFUSED` | not a folder below the workspace, or a link on the way |
| `CAPTURE_NAME_REFUSED`, `CAPTURE_IN_USE` | see [Captures](#captures) |
| `START_FAILED` | `detail` is the errno name |
| `NO_SUCH_HANDLE` | never there, or released |
| `PROBE_FAILED` | the probe gave no answer |
| `INTERNAL` | anything else |

A client treats a code it does not know as a refusal.

## Client rules

How `fleetd/spawner_backend.py` uses the protocol:

- **Server check.** The client checks that the peer of its connection is uid 0 before it sends anything.
- **Lost reply.** When the connection of a `start` ended with no whole reply, the client sends the same request once more. If that fails too, or the first one timed out, the start counts as failed. Until it is settled the ticket gets no other worker. To settle it the client reads `held`, and sends the exact request again with the same `ref` (at once, then after 30, 60, 120 and every 300 seconds) until the reply is definite: a handle, or a refusal that the server gives only after it looked the `ref` up (`LIMIT_REACHED`, `EXECUTABLE_REFUSED`, `ENV_REFUSED`, `CWD_REFUSED`, `CAPTURE_NAME_REFUSED`, `START_FAILED`, a field error other than `ref`). `STOPPING` is not definite. A worker found this way is ended. The client never gives up on a timer. The server must expect repeats whose connection the client has closed.
- **Unknown handles.** The request is lost when fleetd restarts, so fleetd reads `held` again every 60 seconds and takes over, or ends, a worker it does not know.
- **One timeout per pass.** After a call with no answer the client asks nothing more until its next cycle (30 seconds by default). The repeat of a slow start is sent only when the server has just answered `held`; it waits at most 5 seconds and does not stop the pass.
- **Unknown is alive.** When the spawner cannot be asked, every handle and every session counts as alive.
- **Ending a worker.** The client sends `KILL` in every pass until `wait` says `exited`, and releases the handle only then.
- **Exits are taken twice.** The client reads an exit with `wait`, records it, and releases it on its next pass. A fleetd that stops in between finds the exit again in `held`; the exit record tells it what was recorded already.
- **Environment.** The client removes the names the server never accepts before it sends, and every name that is no identifier (bash exports a function as `BASH_FUNC_<name>%%`), so a worker gets no exported shell function. A refusal then means the two lists differ, which is a fault to see, not to hide.

## Fixtures

`fleetd/tests/fixtures/spawner/setup.json` describes the world the cases need; `cases.json` holds the cases; `fleetd/tests/_spawner_replay.py` (stdlib only) runs them against any server. This plugin runs them against its fake spawner, the Dexter image against the real one.

`setup.json`: `executables` (file name to shell script text, made executable in one folder, `@BIN@`), `allow` (rows of kind, executable and the exact argument list allowed), `env_allow` (the names on the server's list), `folders`, `files` and `links` to make below one scratch folder `@ROOT@`, and `workspace`, the folder the server takes as its workspace (`@WORKSPACE@`). The worker must be able to write in `@WORKSPACE@/tickets`. The runner never takes a descriptor, so the terminal of a `shell` is closed as soon as its reply is read.

A case has `id`, `covers` and `steps`. A step has one of these:

| Key | Meaning |
|---|---|
| `send` | an object to send; or `send_raw`, the exact text of the bytes to send, `repeat` times |
| `expect` | the reply. It must have the same keys, no more and no fewer. `"closed"` means the connection ends with no reply |
| `peer` | `control` (default), `root` or `worker` |
| `until` | true: the step is done again, for at most 15 seconds, until it matches |
| `drop` | a number: the request is sent on that many connections, each closed at once with no reply read. Has no `expect` |
| `together` | a number: the request is sent on that many connections before any reply is read. Every reply must match, and what the first one binds must be the same in the others |
| `capture` | `{"name", "text"}`: the capture file holds exactly this text. May have `until` |

In `send`, a string that starts with `$` stands for a value bound before. In `expect`: `@int`, `@bool`, `@str` match a type; `@bind:NAME` matches anything and binds it; `$NAME` matches the bound value. `@detail` as a key's value matches any string and also a missing key.
