# The decision interface (version 1)

How a person's decision gets into fleetd: the routes by which a dashboard
shows what waits for a person and sends back what the person decided. This
page and [`decision-interface-examples.json`](decision-interface-examples.json)
are the whole contract for the program that draws the page.

Only a managed deployment has these routes (the deployment file says
`managed: true`). In every other one each of these paths answers 404, like
any path fleetd does not know. `GET /health` has the field `managed: true`
in a managed deployment and no such field elsewhere: ask that first.

## Contents

- [Order of calls](#order-of-calls)
- [Connection and login](#connection-and-login)
- [The list](#the-list)
- [One request](#one-request)
- [What the person sees is what is bound](#what-the-person-sees-is-what-is-bound)
- [The three kinds](#the-three-kinds)
- [Deciding](#deciding)
- [Withdraw](#withdraw)
- [Resume](#resume)
- [Codes](#codes)
- [Never in doubt](#never-in-doubt)
- [The example file and later versions](#the-example-file-and-later-versions)
- [Limits of this version](#limits-of-this-version)

## Order of calls

1. `GET /health`: `managed` is true.
2. `GET /decisions`: the list. Ask again every few seconds while the page is
   open. It is cheap; every call reads the ledger.
3. `GET /decisions/<request>` when the person opens a row. Check the parts
   (below) and show them.
4. `POST /decisions/<request>` when the person clicks, with the `content_id`,
   the `snapshot_sha256` and, for a directive, the `change` of the answer in
   step 3. Not of a newer one: they say what the person saw.
5. Read `recorded` in the answer. It is true, false or null, in every answer
   to a POST of this interface.

## Connection and login

| Rule | Otherwise |
|---|---|
| The Unix socket of `FLEETD_LISTEN=unix:<path>`. The caller runs as fleetd's own Linux user: fleetd checks the peer of each connection | on TCP `SOCKET_ONLY`; another user gets 403 and a body with `error` and no `code` |
| Header `X-Fleetd-Token` on **every** route here, the reading ones too. The token is in `fleetd-<instance>-http.token` in fleetd's control directory, mode 0600 | `TOKEN_INVALID`, `TOKEN_UNAVAILABLE` |
| No `Origin` header. Do not pass a browser's request through; make a new one | `CROSS_ORIGIN` |
| A POST has `Content-Type: application/json`, a `Content-Length` and one JSON object of at most 64 KiB, in UTF-8, with no name twice | `CONTENT_TYPE`, `BODY_INVALID`, `BODY_TOO_LARGE` |
| Every POST that decides has `auth`: `session` (the login of the page) or `bearer` (a token of an operator's own program) | `NOT_AUTHORISED` |

The page answers for `auth`. It sends `session` or `bearer` only for a login
that may decide, and nothing for a customer's login: such a click ends in the
page. If it does come here, with `customer`, with another value or with none,
fleetd refuses it. `auth` is stored with the decision.

Who decided and by which way is not for the body to say. fleetd records the
operator `dashboard` of the team `local` and the channel `dashboard`, because
there is one login for everybody. The fields `channel` and `operator` in a
body are ignored. Any other name fleetd does not know is refused
(`BODY_INVALID`, with the name in `field`), so that nothing a person wrote is
lost under a wrong name.

## The list

`GET /decisions`

| Field | |
|---|---|
| `version` | 1 |
| `ready` | `ok`: fleetd takes decisions now. When false, `code` says why (`SELF_CHECK_FAILED`, `LEDGER_NOT_USABLE`, `RECORDER_MISSING`, `DEPLOYMENT_NOT_TRUSTED`, `CONTROL_HOLDS_UNREADABLE`, and `NOT_READY` when fleetd could not tell) and each POST that decides gets `NOT_READY`. Show that at the top and switch the buttons off |
| `requests` | what waits for a person, or **null: not known now**. Never show null as "nothing waits" |
| `held` | every held ticket, or null for "not known" |
| `waiting` | tickets whose worker cannot start now |
| `blocked` | queued tickets that wait for other tickets |
| `dropped` | tickets that do not run any more and need a person |

A row of `requests`: `request` (32 hex characters, its id), `ticket`,
`type`, `reason`, `created`, `expires` (UTC time, or null for "does not
expire"), `content_id`, and `size`, the bytes of what the person will read
(null for a directive). For `directive-change` the `ticket` is the epic.

A row of `held`: `ticket`, `kind`, `reason`, `hold` (the hold's id or empty)
and `epic` (filled when the ticket is held because of an epic, else empty).

| `kind` | What ends it |
|---|---|
| `decision` | a decision here. The request may not be there yet: it is made in fleetd's next cycle |
| `gate` | a check of the plan's content did not pass. fleetd asks again every five minutes |
| `human` | an old hold of a worker, ended as its notice says |
| `control` | control's own short hold, or a changed Branch Directive (`epic` is filled; decide its `directive-change` request) |

Rows of `waiting` have `tid`, `code`, `detail`, `since`, `next_try`; rows of
`blocked` have `tid` and `blockers` (each with `tid` and `code`); rows of
`dropped` have `tid`, `code`, `since`. They are the lists `spawn_held`,
`blocked` and `dropped` of `GET /health`, as of fleetd's last cycle. Their
codes are in `control-recorded-facts.md`, "Enforcement". An unknown code is
shown as it is.

## One request

`GET /decisions/<request>` gives the row of the list and:

| Field | Kinds | |
|---|---|---|
| `state` | all | `open`, `decided`, `expired` or `superseded` (a newer request took its place). Only `open` has buttons |
| `options` | all | the answers, in order. Each has `value` (send exactly this), `by` (`fleetd`, or `worker` when a worker wrote the word) and `text_needed` (the person must write a text too) |
| `decided` | all, only when there is a decision | `decision` (its number in the ledger), `answer`, `at`, `channel`, `client_ref` |
| `snapshot_sha256` | all | the sha256 of the whole stored text. Null for a directive |
| `parts` | plan, question | the stored text in parts, see below |
| `snapshot_exact` | plan, question | the page can make the whole stored text again from the parts |
| `mode`, `class` | plan | `auto`, `semi-auto`, `manual`; `simple`, `complex`; empty when not known |
| `other_plan` | plan | the name of a second plan in the ticket that is **not** used, else empty |
| `rejected_before` | plan, directive | a person said no to this plan, or to this very change of a directive, and it is asked again. Say so; for a directive see below |
| `risks` | plan | earlier wordings of the regression risk, or null: they could not be read |
| `risk_aside` | plan | the ticket says something about its risk outside the approved plan. Say that the plan does not have it |
| `question` | question | the question on one line. The whole of it is in `parts` |
| `answered_before` | question | the answer a person gave to the same question before, `?` when it cannot be shown, or null |
| `directive` | directive | the change, or null: it is gone |

**Text of a worker.** `by: "worker"` marks it. Also from a worker: each
part's `name`, `question`, `other_plan`, the old and new values of a
directive, and a `value` whose `by` is `worker`. Show such text as the words
of a worker, as plain text: no HTML, no Markdown that loads or links
anything. It can say that it is approved, or that it comes from fleetd. fleetd
sends characters that cannot be seen as they are: show every character of the
Unicode classes `Cc`, `Cf`, `Zl`, `Zp` and `Default_Ignorable_Code_Point`, and
`U+2800`, as a visible sign (line break and tab excepted), or a person reads
another text than the worker will. A fixed list of ranges is not enough: the
variation selectors from `U+E0100` to `U+E01EF`, for example, can carry any
bytes.

## What the person sees is what is bound

The text comes from fleetd's own stored copy, which fleetd hashes again for
each answer. It never comes from the file in the workspace.

A part has `name`, `by`, `size`, `sha256`, `text`, `exact` and `hidden`; or
`name` and `missing` (true), for a part that the content does not have.
`size` and `sha256` are of the true bytes.

- `exact: true`: `text` is the true text. Encode it in UTF-8, and compare its
  length with `size` and its sha256 with `sha256`.
- `exact: false` and `hidden` above 0: the text holds something that looks
  like a secret. It was replaced by `<redacted>`, `hidden` times. **Say so at
  the part.** The person decides about the true text and does not see all of
  it. The page cannot compare such a part; fleetd did.
- `exact: false` and `hidden` 0: the bytes are no valid UTF-8. A wrong
  character is shown as a replacement sign. Say so too.

When `snapshot_exact` is true the page can also prove that nothing was left
out. Put the parts together in their order; the sha256 of the result is
`snapshot_sha256`:

```
=== <name> bytes=<size> sha256=<sha256> ===\n<text>      a part
=== <name>: missing ===\n                                a missing part
```

and add one `\n` after a text that does not end with one (an empty text too:
it gives a lone `\n`). When a check fails, show no buttons and reload.

`risks` are parts without a name. One with `missing` was recorded and
its text was not kept. They are not in the stored text, so `snapshot_sha256`
does not cover them; check each by its own `sha256`. Show all of them: an
approval is good for the wordings that were in the request and for no other.

What is bound: `content_id` is the hash of what was asked about (files,
sections, the question and its options), `snapshot_sha256` the hash of the
stored text. Send both back as they came. fleetd compares them with the
request, makes the content id of a plan again from the files of this moment,
and refuses when one differs.

## The three kinds

`type`: **`plan-approval`**. Options `approve` and `reject`. `reject` needs a
text, which the worker gets. `reason` is one of:

| `reason` | |
|---|---|
| `approval-missing` | nobody approved a plan in this run |
| `approval-stale` | the plan is not the one that was approved |
| `approval-rejected` | the last answer was no, and this is the plan after it |
| `approval-unclear` | the last decision does not say which plan it was about |

After `approve` the ticket goes on to the implement step, after `reject` to
the step that works the text into the plan, and then the person is asked
again.

**`open-question-answer`**, `reason` `question-open`. The options are the
words a worker offered (`by: worker`), if any, and always `answered` as the
last one, which needs a text: the answer in the person's own words. With an
offered word a text may be added. Draw one button per offered word, and a
text field with one button for `answered`. A ticket asks one question at a
time.

**`directive-change`**, `reason` `directive-changed`. The Branch Directive of
an epic was made looser, and its tickets are held. Options `confirm` and
`reject`. `directive` has:

| Field | |
|---|---|
| `epic` | |
| `change` | the id of this exact change. Send it back |
| `old_present`, `new_present` | whether there was a directive before, and is one now |
| `fields` | each with `name` (`branch`, `merge_policy`, `uat_policy`), `old`, `new` (empty: not set) and `looser`: this value is why the tickets are held |
| `held` | the tickets that wait for this decision, or null: not known now |

- `confirm`: the new values hold, and the tickets go on.
- `reject`: the "no" is recorded. The tickets stay held, until somebody puts
  the old values back in the tracker, or `confirm` is given after all: fleetd
  then asks again at once. That new request has `rejected_before: true`. Show
  it as: "You said no to this change. Its tickets stay held until the old
  values are back in the tracker, or until you confirm after all."
- `directive` null, or `CHANGE_MOVED`: the epic has another change now, or
  none. Go back to the list.

## Deciding

`POST /decisions/<request>`

| Field | |
|---|---|
| `answer` | a `value` of `options` |
| `auth` | `session` or `bearer` |
| `content_id`, `snapshot_sha256` | as they came (`snapshot_sha256` null for a directive) |
| `change` | for a directive: as it came |
| `text` | the person's words, at most 4000 characters, no control characters but line break and tab. Needed where `text_needed` is true |
| `client_ref` | 1 to 128 characters of `A-Z a-z 0-9 . _ : -`, new for each click: the page makes one per click and never sends one again for another click. It is compared within the ticket's current run only. Recommended |

A decision that is in the ledger answers 200 with `recorded: true` and
`code`, `request`, `decision`, `answer`, `at`, `channel`, `client_ref`, and:

- `duplicate`: the same decision was there already, and this is it. The
  fields are those of the first one.
- `state`: `counts`; or, for a click that was recorded before, `revoked` (a
  revoke names it) or `superseded` (a newer request took the place of its
  request). Then `duplicate` is false: it was recorded, and it does not count
  now. Show that and reload.
- `durable`: false means that it is written but the disk did not confirm it
  (`code` is then `LEDGER_WRITTEN_UNSYNCED`). It counts; only a power cut in
  this moment can lose it.

fleetd begins to act on it within about a second.

Every other answer has `code`, `message` (the sentence for a person, as in
the table) and `recorded`. Some have more: `field` with `BODY_INVALID`, `why`
with `NOT_READY`, and `decided` with `REQUEST_USED` (the decision that
counts).

## Withdraw

`POST /decisions` with `ticket`, `answer` (only `reject`), `text` (needed),
`auth` and `client_ref` (**needed**: there is no request by which a second
click could be known; it is compared within the ticket's current run, so the
same reference in a later run records a new "no"). A "no" to a plan that nobody is asked about: one that
was approved, or that of a ticket in mode `auto`. The answer is that of a
decision, with the request it made. When a new run of the ticket began
between the click and the write, nothing is recorded (`CLIENT_STALE`): the
"no" was for the run before. Reload the page.

No new step starts on the plan after it. The running worker is not stopped;
for that there is Stop. The ticket goes back to the step that works the text
into the plan, and then a person is asked, in mode `auto` too. When the
ticket has an open `plan-approval` request, use `reject` there.

## Resume

`POST /resume` with `epic_id` only takes away the stop of one initiative. The
answer has `epic`, `resumed` (false: it was not stopped) and `tickets`: those
the stop had held, or null when its file could not be read. It starts
nothing. What waits in the queue goes on; another ticket of the list is
started by a person, one by one. It is no decision: a success has no
`recorded`, a refusal has `recorded: false`. After the stop is gone fleetd
writes one note in the ledger (topic `epic-resumed`: the epic, `by:
dashboard`, the tickets the stop held; its time is the record's). A note that
cannot be written is logged and does not bring the stop back. Sending it twice
does no harm.

## Codes

Show the sentence, not the code. `message` in the answer is the same sentence.

| Code | Status | Sentence |
|---|---|---|
| `TOKEN_INVALID` | 401 | This program may not decide here: its token is missing or wrong. |
| `TOKEN_UNAVAILABLE` | 503 | fleetd has no token yet. Try again in a moment. |
| `CROSS_ORIGIN` | 403 | A web page of another site may not decide here. |
| `SOCKET_ONLY` | 403 | Decisions are taken on the Unix socket only (FLEETD_LISTEN). |
| `CONTENT_TYPE` | 415 | The body must be application/json. |
| `BODY_TOO_LARGE` | 413 | This is too long to be sent. |
| `BODY_INVALID` | 400 | The page sent something that fleetd does not understand. Reload the page. |
| `TEXT_NEEDED` | 400 | Write a text too. It is what the worker goes by. |
| `TEXT_INVALID` | 400 | The text must have at most 4000 characters and no control characters. |
| `NOT_AUTHORISED` | 403 | This login may not decide. |
| `NOT_READY` | 503 | fleetd takes no decision now, because a check of its own state does not pass. Nothing was recorded. Try again later. |
| `REQUEST_UNKNOWN` | 404 | There is no such request any more. Go back to the list. |
| `REQUEST_SUPERSEDED` | 409 | A newer request took the place of this one. Open the newer one. |
| `REQUEST_USED` | 409 | This request was decided already, with another answer or another text. That one counts, and yours was not recorded. |
| `REQUEST_EXPIRED` | 409 | The time for this request is over. A new one comes within five minutes. |
| `ANSWER_INVALID` | 400 | This is not one of the answers of this request. |
| `CLIENT_STALE` | 409 | The page does not show what this request is about. Reload the page. |
| `CONTENT_UNREADABLE` | 409 | What this request is about cannot be read now, so nothing can be decided on it. "Cancel" ends the ticket without it. |
| `CONTENT_CHANGED` | 409 | The plan changed. A new request comes within five minutes. |
| `CHANGE_MOVED` | 409 | The Branch Directive changed again, or it was put back. Go back to the list. |
| `TICKET_UNKNOWN` | 409 | This ticket was not started here, so there is no approval to withdraw. |
| `PLAN_UNREADABLE` | 409 | The plan of this ticket cannot be read, so no "no" to it can be recorded. "Cancel" ends the ticket without it. |
| `STORE_UNAVAILABLE` | 503 | fleetd cannot read its list of held tickets now. Nothing was recorded. Try again. |
| `LEDGER_BUSY` | 503 | fleetd is busy writing. Nothing was recorded. Try again in a moment. |
| `LEDGER_UNAVAILABLE` | 503 | The record of decisions cannot be used now. Nothing was recorded. The operator of this installation must look at it. |
| `LEDGER_WRITE_FAILED` | 503 | The decision could not be written (a full disk, for example). Nothing was recorded. |
| `LEDGER_OUTCOME_UNKNOWN` | 503 | It is not known whether the decision was written. Send the same again: it counts once. |
| `LOCK_BUSY` | 503 | The initiative is being changed at this moment. Nothing was done. Try again. |
| `STOP_NOT_REMOVED` | 503 | The stop could not be taken away. The initiative is still stopped. |
| `INTERNAL` | 500 | fleetd met an error. Send the same again: it counts once. |

404 with a body that is no JSON means that there is no such route:
the deployment is not managed, or fleetd is older than 0.139.0.

## Never in doubt

| `recorded` | The page |
|---|---|
| true | done, also with `duplicate` |
| false | nothing was recorded. Show the sentence and keep the person's text in the field |
| null | not known. Send **the same** POST again (same answer, text and `client_ref`). It counts once |
| no answer (connection lost, time over, fleetd restarted) | like null |

After null or no answer the first click can be in the ledger. The same POST
settles it with any answer **but a 503, 401 or 403**: one of those says only
that this second call recorded nothing. Go on asking, and tell the person "not
known yet" so long, not its sentence. For a request the list helps too:
`GET /decisions/<request>` has `decided` as soon as a decision is there.

- **A second click**, also from another browser: with the same answer and the
  same text it is the same decision (`duplicate: true`). With another answer
  or text it is `REQUEST_USED`, and `decided` says what counts. The first one
  is never changed. A decision that is there is found before every other
  check, also when fleetd is not ready or a newer request came since.
- **An old page**: the plan, the question, the directive or the request is
  another one now. That is refused (`CONTENT_CHANGED`, `CLIENT_STALE`,
  `REQUEST_SUPERSEDED`, `REQUEST_EXPIRED`, `CHANGE_MOVED`), never taken for
  the new one.
- **fleetd is killed** before the record: nothing is there, and the same POST
  records it. After the record: the same POST finds it. fleetd reads the
  decision from the ledger when it starts and goes on from it.
- **A request expires** 3 days after it was made (a directive: 30 days). A new
  one comes by itself.
- **The ledger is slow or its disk is full**: `LEDGER_BUSY`,
  `LEDGER_UNAVAILABLE` and `LEDGER_WRITE_FAILED` mean not recorded. One call
  takes at most about 5 seconds, all its tries together; after that it ends
  with `LEDGER_BUSY` (nothing was written) or `LEDGER_OUTCOME_UNKNOWN` (a
  write was begun: send the same again). fleetd's server has one thread, so
  `GET /health` waits behind a call for at most that long. Give the call 10
  seconds.

## The example file and later versions

`decision-interface-examples.json` has `version` and `examples`: one real
call of each kind with its answer (`name`, `request` with `method`, `path`
and `body`, `status`, `answer`). Ids and times are replaced by fixed ones;
texts and their hashes are real, so a page can test its comparison with them.
fleetd's test `test_decision_contract.py` makes every call again and compares
the answers with the file. The program that draws the page keeps a copy and
tests with it.

Within version 1 a field, a code, a `reason` or a kind of request may be
added, and nothing is taken away or gets another meaning. So: ignore a field
you do not know, show an unknown code by its `message`, and show an unknown
`type` as a row without buttons. Any other change gets a new `version`.

## Limits of this version

- One operator for everybody. The ledger says that the dashboard decided,
  with which kind of login, and not which person.
- The page is trusted for the login. Who has fleetd's token and its Linux
  user can decide.
- The sha256 and the size of a part with something hidden go out, and so does
  `snapshot_sha256`, whose text holds each part's header. Somebody who knows
  everything but a weak secret can guess it against either. Only the holder of
  the token on the socket sees them. A keyed binding (an HMAC with a control
  key) in place of the bare hash is for a later version.
- `redact` finds what looks like a secret. Another one is shown.
- Earlier wordings of a risk come from the ticket's manifest, which a worker
  can write. One that a worker never recorded, or took out, is not in `risks`.
- A Withdraw in the moment a hold begins can miss that hold. The "no" counts
  all the same, and the person is asked once more.
