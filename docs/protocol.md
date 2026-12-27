# Protocol

Zazu calls your server. Your server never needs to reach the Mac. Every request carries
`Authorization: Bearer <token>`, and every body is JSON. The server must use https unless it runs on the same Mac.

| Request | When | Your reply |
|---|---|---|
| `POST /events` | something arrived | `{"jobs": [...]}`, or `{}` |
| `GET /jobs` | every 0.5 to 2 seconds | `{"jobs": [...]}` |
| `POST /jobs/{id}/result` | a job finished | anything with status 200 |

You can hold `GET /jobs` open for up to 40 seconds to answer faster.
Events and results are sent again after a 5xx, 401, 403, 408 or 429, or if there is no answer. Results are tried for
about six minutes, and are lost if Zazu restarts. An event can arrive twice, so use its `id` to skip repeats. A message or
reaction older than 10 minutes is dropped, a share older than a day.

## Events

| Type | Fields |
|---|---|
| `message` | `id`, `from`, `text`, `at`, `attachment.kind` (`image`, `audio`, `location`, `file`), `voice` |
| `reaction` | `id`, `from`, `at`, `emoji`, `target` (id of the message), `text` (of that message) |
| `share` | `id`, `from`, `started`, `at`, `source`. Only when `location` is on |

`from` is a phone number like `+15555550101` or an email address.
Reactions use `heart`, `thumbsUp`, `thumbsDown`, `haha`, `exclamation`, `question`, or the emoji itself.
With `voice` on, a voice message has its words in `text`, and `voice` holds `transcribed`, `durationMs` and `why`.

## Jobs

Every job has a unique `id` (up to 128 letters, digits or `-._~`), a `type` and, except `phoneLocation`, a `to`. An id runs once, even after a
restart. Zazu remembers the last 500.

| Type | Fields |
|---|---|
| `send` | `text`, `mediaUrl` (https, or http on this Mac, up to 10 MB: jpeg, png, gif, heic, pdf, vcard) |
| `react` | `target` (message id), `emoji` |
| `typing` | `on` |
| `location` | `waitSeconds`, up to 600, to wait for a first position. Needs SIP-off mode |
| `requestLocation` | `explicit`: true if the person just asked for it |
| `phoneLocation` | `lat` and `lng`, or `clear`: true. Sets the location of your own iPhone |

## Results

`{"ok": true, "final": true, "code": null, ...}`

- `send` adds `guid`, the id of the sent message. `final: false` with code `queued` means Messages has not confirmed it
  yet; a second result follows within about two minutes, unless Zazu restarts first.
- `timeout` and `media_queued` mean the message may still go out, so don't send it again.
- `location` adds `lat`, `lng`, `accuracyM`, `address`, `place`, `at`, `live` and `source`. Any of them can be missing. Without `at`, the position may be old.
- `location` fails with `location_off`, `not_sharing`, `no_fix`, or `dry_run` when `dryRun` is on.
- `requestLocation` fails with `capped` if the last request is still unanswered: one per person every 10 minutes, or every
  minute if `explicit`.
- `not_allowed` means the person is not on the allow list, `bad_recipient` that `to` is not a phone number or email.
- `phoneLocation` fails with `bad_job`, `phone_location_off`, `phone_holder_off` (run `./zazu phone on`) or `phone_unreachable`.
