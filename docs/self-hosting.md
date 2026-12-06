# Self-hosting

Hedy has three parts. Anyone can run the first two; the third is shared,
unless you build the app yourself (section 3).

| Part | Who runs it | Why |
|---|---|---|
| Gateway (`hedy-gateway`) | you, next to your PBX | it holds your line |
| Relay (Cloudflare Worker) | you, on your Cloudflare account | control channel and TURN media away from home |
| Push service | the developer of the Hedy app you install: `https://hedy.meikenn.com` for the published app (TestFlight, later the App Store); you, if you build the app yourself | Apple accepts pushes for an app only from its developer |

A self-hosted relay has no APNs key for the published app, so the gateway sends
its pushes to the push service instead (`push=`). The push service sees only the
APNs device token and the end-to-end encrypted payload (protocol §7); it never
sees your messages, numbers or calls. If you build the app yourself under your
own Apple developer team, put your own APNs key on your relay and leave `push=`
unset (section 3).

Without any push (no `relay=`/`push=`) Hedy still works while it is open, but
incoming calls and messages do not reach it when it is closed.

## 1. Relay on your Cloudflare account

The free Workers plan is enough (Durable Objects with SQLite storage). TURN is
Cloudflare Realtime: 1,000 GB a month free, then billed per GB.

    cd worker
    npm ci
    npx wrangler deploy                              # prints https://hedy-relay.<you>.workers.dev
    npx wrangler secret put TURN_KEY_ID              # optional, for audio away from home:
    npx wrangler secret put TURN_KEY_TOKEN           #   a key from `cf realtime turn keys create`
                                                     #   (or the dashboard: Realtime → TURN)

Optionally limit the relay to your own gateway once you know its id (the `gw=`
value of a pairing link): `npx wrangler secret put RELAY_GATEWAYS`.

## 2. Gateway

Build and install it as in `gateway/README.md`, then in `/etc/hedy/gateway.conf`:

    relay=https://hedy-relay.<you>.workers.dev
    push=https://hedy.meikenn.com                  # the push service of the published Hedy app

Restart it and pair the phone (`hedy-gateway pair --name iPhone`). The pairing
link carries your relay's address to the app; nothing in the app needs to be
configured.

Check the log (`logread -e hedy` on OpenWrt) for `relay: connected` and
`turn: relay credentials ready`; `hedy-gateway push-test -c CONFIG DEVICE-ID`
sends a test notification through the push service.

## Limits on the shared push service

* Each gateway is identified by its id (`state_dir/gateway.id`) and the bearer
  token it first used (`state_dir/relay.token`, trust on first use). Keep both:
  with the id but a new token, the relay and the push service refuse the
  gateway. If the token is lost, delete `gateway.id` as well and pair the phones
  again.
* Each gateway may send `PUSH_PER_HOUR` pushes an hour (300 by default).
* Pushes only go to the app's bundle id (`APNS_TOPICS`).

## 3. Building the app yourself

With an Apple developer account you can build and sign Hedy under your own
team and bundle id. Apple then accepts pushes for it only from you, so your
relay is also your push service.

1. Signing: copy `ios/Local.example.xcconfig` to `ios/Local.xcconfig` (ignored
   by git) and set `HEDY_BUNDLE_ID` and `HEDY_TEAM`. It switches to automatic
   signing; for manual signing set the `HEDY_*` profile and identity names
   listed in `ios/Signing.xcconfig`. Then `cd ios && xcodegen generate`.
   The bundle id is used everywhere from there: the app, its notification
   service extension (`<bundle id>.NotificationService`), the shared Keychain
   group and the push topic the app gives the gateway.
2. Capabilities: the app needs those in `ios/project.yml` (Push
   Notifications, Communication Notifications, the calling-app entitlement and
   Keychain Sharing for the extension). Automatic signing adds them to your App
   IDs; otherwise enable them in the developer portal.
3. Push on your relay: create an APNs key (Certificates, Identifiers & Profiles
   → Keys) and give it to the relay, and let it push to your bundle id:

       # worker/wrangler.jsonc: "APNS_TOPICS": "<your bundle id>"
       npx wrangler secret put APNS_KEY                 # the .p8 file's contents
       npx wrangler secret put APNS_KEY_ID
       npx wrangler secret put APNS_TEAM_ID
       npx wrangler deploy

4. Gateway: set `relay=` to your relay and leave `push=` out (in LuCI: push
   service Custom, with your relay's URL). Pushes then go through your relay.
   Debug builds get pushes from the APNs sandbox, Release builds (TestFlight,
   App Store) from production; the app tells the gateway which.
