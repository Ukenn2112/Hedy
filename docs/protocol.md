# Hedy protocol, version 1

Hedy connects an iPhone (the **app**) to a **gateway**: a small service on a
router that owns a phone line. The gateway is a SIP user agent registered to the
router's PBX as one of its phones, so it works with any
device that exposes a cellular line as a SIP extension. The gateway turns that
SIP leg into this protocol; the app never speaks SIP.

```
iPhone app ──(control: TCP or relayed WebSocket)──┐
           ──(media: UDP, direct or TURN)─────────┤ hedy-gateway ──SIP/RTP── PBX ── line
```

All integers are big-endian unless stated otherwise. `b64` is base64url without
padding. Byte strings in this document are written as ASCII in quotes.

## 1. Pairing

The gateway creates one record per paired device:

| field | size | meaning |
|---|---|---|
| `device` | 16 bytes | random device id |
| `psk` | 32 bytes | random pre-shared key, never leaves gateway and app |

It is handed to the app once as a URI (shown as a QR code):

```
hedy://pair?v=1&gw=<b64 gateway id, 16 bytes>&name=<gateway name>
  &device=<b64 device id>&psk=<b64 psk>
  &direct=<host:port>[&direct=<host:port>...]
  [&relay=<https URL of the relay>]
```

* `direct` lists control addresses the app may try (LAN address, an address
  reachable through the user's VPN, a DNS name). Media for a direct path uses the
  same host and the UDP port announced per call.
* The app stores the record in the Keychain (shared with its extensions).
* Revoking a device deletes its record on the gateway; its psk then stops working.

## 2. Control channel

A reliable, ordered byte stream between app and gateway. Two transports carry
exactly the same frames:

* **direct**: TCP to a `direct` address. Each frame is `length(2) | frame`.
* **relay**: a WebSocket through the relay (§6). Each binary WebSocket message
  is one frame, without the length prefix.

### 2.1 Handshake

PSK-authenticated ephemeral X25519, giving mutual authentication and forward
secrecy.

```
ClientHello = "HDY1" | 0x01 | device(16) | eph_c(32) | rand_c(16)        (69 bytes)
ServerHello = "HDY1" | 0x02 | eph_s(32) | rand_s(16) | confirm(16)       (69 bytes)
```

Both sides compute:

```
shared = X25519(own ephemeral private, peer ephemeral public)
th     = SHA-256(ClientHello | eph_s | rand_s)
prk    = HKDF-Extract(salt = psk, ikm = shared)                  (HMAC-SHA-256)
okm    = HKDF-Expand(prk, info = "hedy v1 control" | th, L = 96)
k_c2s  = okm[0..32]   k_s2c = okm[32..64]   k_confirm = okm[64..96]
confirm = HMAC-SHA-256(k_confirm, "server" | th)[0..16]
```

* The gateway looks up `device`; unknown device → close without reply.
* An all-zero `shared` (low-order point) → close.
* The app verifies `confirm` (constant time) before sending anything else.
* The gateway treats the session as authenticated only after the first client
  frame decrypts successfully; until then it sends nothing but ServerHello.
* Handshake must finish within 10 s.

### 2.2 Encrypted frames

```
frame = ChaCha20-Poly1305(key, nonce, plaintext, aad = empty)    (ciphertext | tag(16))
nonce = 0x00000000 | counter(8, little-endian)
```

Each direction has its own key and counter, starting at 0 and incremented per
frame. A frame that fails to decrypt closes the session. Maximum plaintext is
16 000 bytes.

The plaintext is one UTF-8 JSON object with a string member `t` (type). Unknown
types are ignored; unknown members are ignored.

### 2.3 Messages

App → gateway:

| `t` | members | meaning |
|---|---|---|
| `hello` | `app` (version), `os`, `push` (optional: `voip`, `alert` hex tokens, `topic`, `sandbox` bool), `wants` (array: `"calls"`, `"messages"`, `"ai"`; the assistant says `["agent"]`, §9) | first frame; registers push tokens |
| `ping` | `n` | keepalive; gateway answers `pong` with the same `n` |
| `call.dial` | `id` (UUID string chosen by the app), `to` | place a call |
| `call.answer` | `id` | answer an incoming call |
| `call.end` | `id`, `reason` (optional) | hang up / reject |
| `call.dtmf` | `id`, `digits` (`0-9*#`) | send DTMF |
| `call.hold` | `id`, `on` (bool) | hold / resume (optional) |
| `msg.send` | `id` (UUID), `to`, `body` | send an SMS |
| `msg.sync` | `after` (gateway message sequence, 0 = all) | ask for stored messages |
| `msg.ack` | `seq` | the app has stored everything up to `seq` |
| `call.ack` | `id` | the app has reported the incoming call to the system |
| `call.stats` | `id`, `rx`, `lost`, `insound` (of those, in the middle of a sound), `gap` (most in a row), `late`, `skipped`, `stretched`, `shrunk`, `peak` (counts of 20 ms frames) | how the call's audio fared on the app's side, sent once it ended; the gateway logs it |

Gateway → app:

| `t` | members | meaning |
|---|---|---|
| `state` | `gateway` (name), `line` (`registered` bool, `number`, `access` e.g. `"LTE"`), `version`, `agent` (bool: an assistant is connected, §9) | sent after `hello` and whenever it changes |
| `pong` | `n` | |
| `call.incoming` | `id` (UUID chosen by the gateway), `from`, `name` (optional), `media` | a new incoming call |
| `call.progress` | `id`, `state`: `"trying"`, `"ringing"`, `"early"` | outgoing call progress |
| `call.media` | `id`, `media` | media parameters for an outgoing call (sent before or with `ringing`) |
| `call.connected` | `id` | the call is answered (both directions) |
| `call.ended` | `id`, `reason`: `"remote"`, `"local"` (ended by an app), `"busy"`, `"rejected"`, `"unreachable"`, `"failed"`, `"answered-elsewhere"`, `"cancelled"`, `code` (SIP status, optional) | call is over |
| `msg.incoming` | `seq`, `from`, `body`, `time` (unix seconds) | a stored incoming SMS |
| `msg.status` | `id`, `status`: `"sent"`, `"failed"`, `error` (optional) | result of `msg.send` |
| `msg.batch` | `items` (array of `msg.incoming` objects without `t`), `last`, `more` (bool: send `msg.sync` again with `after = last`) | answer to `msg.sync` (at most 100 items) |

The gateway closes a session after 120 s without a frame from the app, so the
app sends `ping` at least every 60 s while connected. The app of this repository
sends one every 10 s, and every 3 s during a call; when two of them in a row get
no answer, it takes the connection for dead and opens a new one.

`media`:

```json
{ "session": 305419896, "key": "<b64 32 bytes>", "port": 7789,
  "codec": "opus", "rate": 16000, "ptime": 20 }
```

`session` is a random 32-bit id; `port` is the gateway's UDP media port for direct
paths (same host as the control address). When the gateway has TURN credentials
it adds `"turn": {"host", "port", "username", "credential"}` (UDP); relay
candidates are described in §5.

A call id is valid until `call.ended` / `call.end`. If the control session drops
during a call, the call continues as long as media flows; the app reconnects and
sends `hello`; the gateway then re-sends `call.incoming`/`call.connected` for
calls that are still active.

## 3. Media

UDP datagrams, one per 20 ms audio frame.

```
packet = type(1) | session(4) | seq(4) | ciphertext | tag(16)
nonce  = direction(4) | 0x00000000 | seq(4)      direction: 0 = app→gateway, 1 = gateway→app
aad    = type | session | seq                     (the first 9 bytes)
key    = media.key                                  ChaCha20-Poly1305
```

Each direction numbers its packets from 1 and never reuses a seq for a key. The
receiver keeps a 64-packet replay window per direction.

| type | plaintext | meaning |
|---|---|---|
| `0x01` audio | `timestamp(4)` (samples at `rate`) `| flags(1) | opus frame` | flags bit 0: DTMF in progress (reserved) |
| `0x02` probe | `id(4) | time(8)` | path probe; answered with `0x03` carrying the same plaintext |
| `0x03` probe reply | as above | |

The gateway sends to the source address of the most recent authenticated packet
from the app (any type). The app therefore chooses the path simply by which
socket it sends on, and can switch at any moment without signalling.

Audio is Opus, mono, 20 ms frames, at the announced `rate` (16 kHz). The app
should use in-band FEC and a target of 24–32 kbit/s.

## 4. Path selection (app)

For each call the app opens all available paths at once:

1. every `direct` host, UDP to `media.port`
2. the relay path (§5), when a relay is configured

It sends a probe on each path every 200 ms until the first reply, then every
second (the active path stays at 200 ms), and computes a smoothed RTT and loss. Audio goes on the best path:
lowest RTT among paths with loss < 5 %; prefer the current path unless another
is better by more than 20 ms for 3 s. When the current path stops answering for
600 ms, switch immediately to the next best.

## 5. Relay media (TURN)

When a relay is configured, both sides hold a TURN allocation (UDP, RFC 8656)
on the relay provider and exchange their relayed addresses over the control
channel:

| `t` | direction | members |
|---|---|---|
| `relay.candidate` | both | `id` (call id), `addr` (`ip:port` of own relayed address, IPv4) |
| `relay.standby` | gateway → app | the same, for the second relayed address of a gateway with two lines |

* The gateway allocates when the call's media starts (dial or incoming INVITE)
  and announces its candidate as soon as the allocation succeeds; it re-sends it
  after a reconnect, and so does the app. The app allocates with the credentials
  from `media.turn`.
* A gateway with more than one internet line holds an allocation over each of two
  lines and sends every media packet over both; the receiver drops the second copy
  by its sequence number (§3). `relay.candidate` always names one that works, and
  `relay.standby` the other one. An app that knows `relay.standby` sends to both
  as well, so a line can die without a gap in the sound. One that does not know
  it gets a new `relay.candidate` when the first line dies.
* Either side may announce a new address at any time during the call (its network
  changed, or its allocation was lost). An address that is not named any more is
  not used any more.
* Each side binds a channel to every relayed address of the peer (ChannelBind
  also installs the permission): `0x4000` for the first, the next number for each
  further one, and the same number again for an address that comes back, because
  the server refuses another pair while the old one lives. It sends media packets unchanged, still
  end-to-end encrypted, as ChannelData. Allocations and bindings are refreshed
  every 4 minutes and released (lifetime 0) when the call ends.
* The relay is one more path for §4: the app probes it like a direct path and
  uses whichever is faster, so at home the direct path wins and outside the
  relay takes over without user action.
* The gateway sends audio to the path the app last sent audio on and answers
  each probe on the path it arrived on; probes only latch while no audio has
  arrived yet. When it has sent nothing on that path for 200 ms (the far end is
  silent, or the call is still ringing out) it sends a probe there, so the app
  does not take the quiet path for a broken one and flap between paths.
* Credentials come from the relay service (§6). The gateway fetches them in the
  background (24 h lifetime, renewed 2 h early), so a call never waits on HTTPS.

## 6. Relay service

An HTTPS + WebSocket service (Cloudflare Worker + Durable Object). It never sees
plaintext: it forwards opaque frames and sends push notifications.

* `GET /v1/gateway/<gw>` (WebSocket): the gateway's permanent connection,
  authenticated with `Authorization: Bearer <gateway token>`. Messages to the
  gateway are `conn(4) | frame`; `conn` identifies one app connection. A
  message with an empty frame means the app connection closed.
* `GET /v1/app/<gw>` (WebSocket): an app connection. The relay assigns a `conn`,
  forwards the app's frames to the gateway and the gateway's frames for that
  `conn` back. Authentication is the control handshake itself; the relay only
  rate-limits.
  A 4-byte message (no frame) closes that app connection, in either direction.
  The gateway sends WebSocket pings every 30 s, and every 3 s while a call or a
  relayed session is up. It reconnects after 45 s (6 s) without traffic, or as
  soon as its line is found dead, over whichever line works (backoff 1 s → 60 s,
  at most 2 s during a call); on reconnect all relayed sessions are gone and the
  apps reconnect.
* `POST /v1/push/<gw>` (from the gateway, bearer token): `{ "token", "topic",
  "type": "voip" | "alert", "sandbox", "payload", "collapse"? }`; the relay signs
  an APNs JWT and sends it. It answers 200 or 502 with `{ "status", "apnsId",
  "reason" }` (the APNs status and reason). Payloads for calls and messages are
  encrypted for the device (§7).
* `POST /v1/turn/<gw>` (from the gateway, bearer token): returns TURN
  credentials (Cloudflare `iceServers`).

The gateway token is trusted on first use per gateway id. A relay may serve
only listed gateways (`RELAY_GATEWAYS`) for `gateway`, `app` and `turn` while
`push` stays open to all, limited per gateway (`PUSH_PER_HOUR`, then 429): this
lets a self-hosted relay without the app's APNs key send pushes through the
app developer's relay (the gateway's `push=`). A relay without APNs credentials
answers `push` with 501.

## 7. Push payloads

Push content is encrypted with a key derived from the device psk, so Apple and
the relay only see ciphertext:

```
k_push = HKDF-Expand(HKDF-Extract(salt = "hedy push", ikm = psk), "hedy v1 push", 32)
box    = nonce(12, random) | ChaCha20-Poly1305(k_push, nonce, json, aad = device)
```

VoIP push (incoming call): `{ "h": "<b64 box>" }` where the JSON is
`{ "t": "call", "id", "from", "name", "time" }`. The app must report the call to
the system immediately (PushKit rule), then connect and answer.

Alert push (SMS): `aps.alert` = `{ "title": <from>, "body": "New message" }`,
`aps.mutable-content = 1`, `aps.sound = "default"`, `aps.thread-id` = hashed
peer, `h` = box of `{ "t": "msg", "seq", "from", "body", "time" }`. The
notification service extension decrypts it and turns it into a communication
notification.

Missed call (an incoming call that rang through a VoIP push and ended without
being answered anywhere, i.e. the caller gave up): an alert push like the SMS
one with body "Missed call", `collapse` = call id, and `h` = box of
`{ "t": "missed", "id", "from", "time" }`.

`thread-id` = hex(HMAC-SHA-256(k_push, peer))[0..16] (16 hex characters), so
notifications group per conversation without exposing the number.

`b64` here is base64url without padding, like everywhere else in this document.

The gateway pushes only to devices without a live control session: VoIP pushes
at INVITE time to every such device that has a VoIP token, alerts for SMS to
every such device with an alert token. When the relay reports APNs 410 or
`BadDeviceToken`/`Unregistered`/`DeviceTokenNotForTopic`, the gateway clears
that token until the next `hello` provides one. The relay bearer token is 32
random bytes (base64url) kept in `state_dir/relay.token`; the relay trusts the
first token it sees for a gateway id.

## 8. Gateway SIP leg

* REGISTER to the configured PBX with digest authentication; refresh at half the
  granted expiry.
* Incoming INVITE: answer `100`, notify the app (control channel if connected,
  push otherwise), send `180 Ringing` once the app reported the call
  (`call.ack`) or immediately if no app is reachable within 10 s, `200 OK` on
  `call.answer`, `486`/`603` on rejection. Only one active call is supported.
* Outgoing: INVITE `sip:<to>@<pbx>`; map 18x to `call.progress`, 200 to
  `call.connected`, failures to `call.ended`.
* Media toward the PBX: RTP `L16/16000` (preferred) or `PCMU/8000`, whichever the
  PBX takes, 20 ms; DTMF as RFC 4733 `telephone-event/8000`. The app need not know:
  its Opus stream is announced at 16 kHz in both cases, and the frames may change
  their bandwidth at any time.
* MESSAGE in: store, then `msg.incoming` (or alert push). MESSAGE out:
  `msg.send` → MESSAGE to `sip:<to>@<pbx>`; the PBX's final answer gives
  `msg.status`. A PBX that learns of a failure only later may send a MESSAGE
  whose body starts "SMS not sent:"; it marks the most recent send failed.

## 9. The assistant (`ai.*`)

An optional program (`agent/`) that places calls for the owner. It is paired
like a phone and says `hello` with `wants: ["agent"]`. It keeps all the state;
the app shows it and sends what the owner wants.

### 9.1 Routing by the gateway

* `state.agent` tells every app whether an assistant is connected; `state` is
  sent again when that changes. An app without the member set to true hides the
  feature.
* There is one assistant. When a second one connects, the gateway closes the
  session of the first.
* A message whose `t` starts with `ai.` from an app goes unchanged to the
  assistant, with `device` (the sending device's id, hex) added. Without an
  assistant the gateway answers `ai.offline`.
* An `ai.` message from the assistant goes to the app named in its `device`
  member (removed on the way), else to every session that wants `"ai"`.
* `ai.push` (from the assistant only): `id`, `title`, `body`, `kind`
  (`"question"` or `"result"`), `question` (optional number). For a result without a summary
  `body` is the `reason` of §9.3, or `"unconfirmed"` if the line may still be
  open, for the app to put into words. The gateway sends
  an alert push to every device that has an alert token, connected or not (a
  suspended app can keep a connection that looks alive), and an app that already
  shows the call does not show the alert: `aps.alert` =
  `{ "title": "Hedy", "body": "Your assistant needs an answer" }` or `"… has
  finished a call"`, `aps.category` = `"AI_QUESTION"` or `"AI_RESULT"`,
  `collapse` = `id`, and `h` = box of `{ "t": "ai", "id", "title", "body",
  "kind", "question", "time" }`.

* `hello` of the assistant may contain `"forward": "<host>:<port>"`, the public
  server of its model. The gateway answers `{"t": "forward", "port": <n>}`: a TCP
  port on the gateway's address that leads to that server over whichever line of
  the gateway works. Only the computer of the assistant's session may connect to
  it, and private addresses are refused. The gateway sees nothing but the TLS
  stream, whose certificate the assistant checks as usual. The assistant uses it
  when its own internet connection does not reach the model.

A message longer than 12 000 bytes is sent in parts, in order:
`{"t": "ai.part", "id": <string>, "n": <0…of-1>, "of": <count>, "data": <b64>}`;
the concatenated data is the UTF-8 JSON of the message.

### 9.2 App → assistant

`job` is a UUID string in lower case, chosen by the app. Texts are at most 4000 characters.

Any of these messages may carry

* `ref` (string): the assistant answers `ai.ok` with it once it has taken the
  message up, or `ai.error` with it. A send that succeeds proves nothing: the
  bytes may wait in a connection that is dead.
* `before` (unix time): do nothing and answer `ai.error` if it arrives later.
  For what must not happen after the owner has given up on it. A real `ai.dial`
  without it is refused; the app also sets it for `ai.say` and `ai.keys`.

| `t` | members | meaning |
|---|---|---|
| `ai.sync` | | send `ai.me`, `ai.jobs` and, for the job that is being prepared or called, `ai.job` and `ai.lines`; sent after every `state` with `agent: true` |
| `ai.new` | `job`, `request` | prepare a call for this purpose |
| `ai.answer` | `job`, `answers` (array of `q`, `a`), `note` (optional) | answers to the brief's `owner_questions`, and anything to change; the brief is worked out again |
| `ai.number` | `job`, `number` | the owner sets the number to call |
| `ai.dial` | `job`, `number`, `allow` (array of `label`, `value`), `before`, `rehearse` (bool) | place the call. `number` is what the owner saw and confirmed; if it is not the job's number, or a call is up, the answer is `ai.error`. `allow`: the items of `consent` that may be told in this call, as the owner saw them; if one has changed since, the answer is `ai.error`. `rehearse`: talk to a simulated callee, no phone involved. Also possible in `"done"`, see below |
| `ai.open` | `job` | send `ai.job` and `ai.lines` of this job |
| `ai.delete` | `job` | cancel the preparation, or delete the record of a finished call |
| `ai.reply` | `job`, `question` (number), `text` | answer a question asked during the call, or between two calls |
| `ai.takeover` | `job`, `before` | put the owner on the line in place of the assistant, see below |
| `ai.back` | `job` | the assistant goes on; while the owner's phone still rings: they do not come |
| `ai.steer` | `job`, `text` | something for the assistant to work in |
| `ai.say` | `job`, `text` | have this said now, translated |
| `ai.keys` | `job`, `digits` | press keys |
| `ai.bye` / `ai.hangup` | `job` | say goodbye and end / end at once |
| `ai.learn` | `text` | the owner tells something about themselves; answered with `ai.changes` |
| `ai.keep` | `id`, `yes` (bool) | keep or discard the proposed changes |
| `ai.set` | any of `name`, `callback`, `language`, `voice`, `item` (`label`, `value`, `ask_first`), `forget` (label) | change the profile directly; answered with `ai.me` |
| `ai.sample` | `voice` | send the sample of this voice |
| `ai.feedback` | `job`, `text` | what the owner thinks of how the assistant spoke in this finished call; it learns from it. Answered with `ai.me`, and with `ai.job` once the review has changed |
| `ai.unlearn` | `id` | forget this lesson for good; answered with `ai.me` |

### 9.3 Assistant → app

| `t` | members | meaning |
|---|---|---|
| `ai.me` | `name`, `callback`, `language`, `voice`, `items` (array of `label`, `value`, `ask_first`), `voices` (array of `key`, `about`, `gender`: `"f"`/`"m"`), `phone` (bool: the phone line works), `lessons` (array of `id`, `text`, `used` (bool), `by`: `"owner"`/`"calls"`, `callee` (missing if it holds for every call)) | the profile, and what the assistant has learned from its calls. A lesson that is not `used` yet has been seen in one call only. An assistant that sends no `lessons` does not learn: hide it all, and `ai.feedback` too |
| `ai.jobs` | `items` (array of `job`, `at` (unix), `phase`, `callee`, `number`, `request`, `status`, `summary`, `rehearsal`, `reason` (why the call ended, or empty)), newest first | the newest 50 calls, and every other one in `"planning"`, `"calling"` or `"summing"`: such a job that is missing no longer exists |
| `ai.job` | see below | one call, whole; sent on every change except new lines |
| `ai.lines` | `job`, `items` (array of `id` (number, ascending), `side`: `"callee"`/`"assistant"`/`"owner"`, `text`, `translation` (may be missing until it is ready), `at`: seconds since the answer) | new lines, or lines with their translation added; replace by `id` |
| `ai.partial` | `job`, `side`, `text` | what is being said right now; ends when a line of that side arrives |
| `ai.changes` | `id`, `items` (array of `label`, `old`, `new`, `ask_first`), `forget` (array of labels), `refused` (array: kinds of things that are never stored) | proposed changes to the profile; the owner confirms with `ai.keep`. May also come by itself, after an answer worth remembering. Open ones are sent again after `ai.sync`. With neither `items` nor `forget` there is nothing to confirm |
| `ai.sample` | `voice`, `data` (b64, AAC in MP4), or `error` | |
| `ai.offline` | | from the gateway: no assistant is connected |
| `ai.ok` | `ref` | the message with this `ref` has been taken up. What came of it (`ai.job`, `ai.me`, …) is sent before it, except for the results of `ai.new`, `ai.answer`, `ai.learn`, `ai.feedback` and `ai.sample`, which take longer |
| `ai.error` | `job` (optional), `ref` (if it answers a message that had one), `message` | for the owner to read, in English |

`ai.job`:

| member | meaning |
|---|---|
| `job`, `at`, `request`, `rehearsal` | |
| `phase` | `"planning"` → `"ready"` → `"calling"` → `"summing"` → `"done"`; or `"failed"` with `error` (preparation failed; `ai.answer` tries again) |
| `brief` | from `"ready"` on: `callee`, `number`, `number_source` (`"owner"`, `"earlier call"` or a URL), `language`, `objective`, `ask`, `facts`, `limits`, `background`, `opening`, `owner_questions` (`question`, `why`, `suggestions`, `required`, `lasting`), `likely_questions` (`question`, `answer`) |
| `consent` | array of `label`, `value`: items kept back that this call will probably need; the owner allows each or not |
| `warning` | about the number, e.g. that it is charged per minute |
| `line` | in `"calling"`: `"starting"`, `"dialing"`, `"ringing"`, `"connected"` (somebody, or a recording before the answer, can be heard), `"reconnecting"`, `"ended"`, `"waiting"` (no call is up; it will be placed again) |
| `tries` | in `"calling"`: the number of this call; it goes up each time the assistant calls again |
| `next`, `why` | while `line` is `"waiting"`: when it calls again (unix; missing until that is decided), and what stood in the way |
| `review` | in `"done"`, some time after the outcome: how the assistant did in this call, for the owner to read: `good`, `bad` (arrays of short texts), `seconds` (length of the talk), `share` (0–100: how much of the talking was the assistant's), `after` (seconds that it went on after everything was agreed; may be missing) |
| `again` | `true` in `"done"` if the call can be placed again, see below |
| `who` | who is on the line: `"person"`, `"menu"`, `"voicemail"`, `"hold"`, `"announcement"` |
| `since` | unix time from which somebody, or a recording, could be heard in the present call |
| `question` | the open question: `id` (ascending, also over several calls of one job), `question`, `suggestions`, `locked` (label of the item it is about, or empty), `until` (unix). If `locked` is set, only a plain yes ("可以", "はい", "yes", …) or the item's content itself releases it; any other reply goes to the assistant as a remark without it |
| `handover` | `state` (`"ringing"`: the owner's phone; `"talking"`: they are on the line; `"returning"`: they are not heard any more and the assistant is about to go on), `from`, `by` (`"owner"`, `"callee"`, or missing), `cue` (what the owner could say next: up to three of `say`, `read`, `means`; the last two may be empty) |
| `listen`, `listening` | `listen`: what to call (`call.dial`) to hear the call; missing while that is not possible. `listening`: the owner is connected that way |
| `notes` | what the owner sent during the call: array of `kind` (`"answer"`, `"steer"`, `"say"`, `"keys"`, `"bye"`), `text`, `at`, `by` (`"owner"`, or `"assistant"` for keys it pressed itself) |
| `result` | from `"summing"` on: `reason` (`"remote"`, `"finished"`, `"owner"`, `"no-answer"`, `"busy"`, `"closed"`, `"time-limit"`, `"voicemail"`, `"cancelled"`, `"interrupted"`, `"model-lost"`, `"failed: …"`, …), `seconds`, `unconfirmed` (bool: the PBX did not confirm the hang-up, so the line may still be open) |
| `outcome` | in `"done"`, if anything was said: `status` (`"done"`, `"partly"`, `"callback"`, `"voicemail"`, `"failed"`), `summary`, `answers`, `agreed`, `follow_ups` |

If a call does not get through (all lines busy, a queue that ends, a line that
fails), the assistant decides whether and when to place it again, and goes on
until somebody is reached, it is pointless (closed, wrong number), or the owner
ends it. The job stays in `"calling"`. Each call starts with no lines and no
`since`. While it waits, `ai.hangup` and `ai.bye` end it, `ai.steer` is kept for
the next call, and `ai.say` and `ai.keys` are refused. The first time in a series
it asks the owner, as a `question` with two `suggestions`, whether to go on until
it gets through; a busy line is then called again at once. At most three more
calls are placed within three minutes of the first (Japanese rules for terminals).

`handover` is there while the owner is put through to the callee, because they
asked for it (`ai.takeover`) or the callee did (`by`). The assistant then calls the
owner's phone through the PBX, which reaches the app as a `call.incoming` from
`from`. An app may take that call without another tap only if `ai.takeover` was
sent from the same device just before. In `"talking"` the assistant is not heard;
the lines of the owner have the side `"owner"`. If the owner ends that call, the
call with the callee ends too, except after `ai.back`.

While `listen` is there, an app may place an ordinary call to it (`call.dial`). The
assistant answers at once, and that call carries both sides of the conversation,
through all calls of a series, with silence in between. Nobody hears the owner
until `ai.takeover`: then the assistant falls silent and they are on the line from
the next audio frame on, without a `"ringing"` before it. After `ai.back` they go on
listening. If the callee asks for the owner while they listen, `handover` is
`"ringing"`, by `"callee"`, but no phone rings: `ai.takeover` accepts. Ending that
call only ends the listening, except in `"talking"`. If that call ends while they
are asked for, their phone rings after all. `"ringing"` by `"callee"` also comes
when the assistant itself has dropped out of a call that the owner listens to:
they have 40 s to take over before it ends. The gateway has one call at a time,
so nobody can reach the owner's app while it listens, and only the device that
listens can take over with `ai.takeover`: it puts the listener on the line,
whichever device sent it.

A `"done"` job can be used again if nobody was talked to: it was a rehearsal, or
has no lines (`"no-answer"`, `"busy"`, …), or only recordings were heard, or if
the outcome's `status` is not `"done"` (`again`). Then `ai.dial`, `ai.number` and
`ai.answer` work as in `"ready"`; the lines, notes, result and outcome of before
are dropped. Whenever a job leaves `"done"`, or its `since` changes, the app
drops its lines too.

A call goes on when the app disconnects. Only `ai.dial` starts one, or a series of
calls to the one number that the owner confirmed; no push reply can.
