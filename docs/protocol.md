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
| `hello` | `app` (version), `os`, `push` (optional: `voip`, `alert` hex tokens, `topic`, `sandbox` bool), `wants` (array: `"calls"`, `"messages"`) | first frame; registers push tokens |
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
| `call.stats` | `id`, `rx`, `lost`, `late`, `stretched`, `shrunk`, `peak` (counts of 20 ms frames) | how the call's audio fared on the app's side, sent once it ended; the gateway logs it |

Gateway → app:

| `t` | members | meaning |
|---|---|---|
| `state` | `gateway` (name), `line` (`registered` bool, `number`, `access` e.g. `"LTE"`), `version` | sent after `hello` and whenever it changes |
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
app sends `ping` at least every 60 s while connected.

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

* The gateway allocates when the call's media starts (dial or incoming INVITE)
  and announces its candidate as soon as the allocation succeeds; it re-sends it
  after a reconnect. The app allocates with the credentials from `media.turn`.
* Each side binds channel `0x4000` to the peer's relayed address (ChannelBind
  also installs the permission) and sends media packets unchanged, still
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
  The gateway sends WebSocket pings every 30 s and reconnects (backoff 1 s →
  60 s) after 75 s without traffic; on reconnect all relayed sessions are gone
  and the apps reconnect.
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
* Media toward the PBX: RTP PCMU (8 kHz) or L16/G.722 when offered; DTMF as
  RFC 4733 `telephone-event`.
* MESSAGE in: store, then `msg.incoming` (or alert push). MESSAGE out:
  `msg.send` → MESSAGE to `sip:<to>@<pbx>`; the PBX's final answer gives
  `msg.status`. A PBX that learns of a failure only later may send a MESSAGE
  whose body starts "SMS not sent:"; it marks the most recent send failed.
