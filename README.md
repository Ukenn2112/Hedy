# Hedy

English | [简体中文](README.zh-CN.md)

Hedy makes and receives calls and SMS on a SIM that lives in a gateway at home
(an LTE/5G router with a PBX), from an iPhone, like the
built-in Phone and Messages apps: system call UI, incoming calls while the app
is closed, message notifications with reply.

**Try it:** join the beta on [TestFlight](https://testflight.apple.com/join/uY7RxqTc).
It needs a gateway at home; see [Setup](#setup).

```mermaid
flowchart LR
    app["iPhone<br/>Hedy"]
    gw["hedy-gateway"]
    pbx["PBX"]
    sim["SIM"]
    apns["APNs"]

    subgraph cf["Cloudflare"]
        relay["hedy-relay (Worker)<br/>WebSocket relay, push, TURN credentials"]
        turn["TURN"]
    end

    app <-->|"at home / VPN<br/>control: TCP, media: UDP"| gw
    app <-.->|"control: WebSocket"| relay
    relay <-.->|"WebSocket"| gw
    app <-.->|"media"| turn
    turn <-.->|"media"| gw
    gw <-->|"SIP / RTP"| pbx
    pbx --- sim
    relay -->|"push"| apns
    apns -->|"VoIP / alert"| app
```

Solid lines: at home or over a VPN. Dotted lines: anywhere else.

| Directory | What |
|---|---|
| `docs/privacy.md` | The privacy policy of the app and the developer's push and relay service |
| `docs/protocol.md` | The protocol: pairing, encrypted control channel, media, path selection, TURN, relay, push |
| `gateway/` | `hedy-gateway` (C): SIP user agent toward the PBX, Opus ⇄ PCMU media bridge, control server, push and TURN client. Builds for the host and for OpenWrt |
| `ios/` | The iPhone app (SwiftUI, LiveCommunicationKit, PushKit), its notification service extension, and `HedyKit` (shared protocol code plus the `hedy-cli` Mac test tool) |
| `worker/` | `hedy-relay` (Cloudflare Worker + Durable Object) |
| `agent/` | `hedy-agent` (Python): an optional assistant that places calls for you with a realtime voice model, from the app or a terminal |

Nothing here is specific to one router: any PBX that accepts a SIP account works.

## Paths

* **At home** the app talks to the gateway directly (control on TCP, media on UDP).
* **Over a VPN** (WireGuard etc.) it is the same as home if the gateway's
  address is reachable; listing it in `direct=` makes the app try it.
* **Anywhere else** control runs over the relay WebSocket and media over
  Cloudflare TURN. Both ends hold an allocation, so neither needs a public address.

The app tries every path and keeps the one with the lowest round-trip time,
switching when one fails.

## Setup

* **Gateway and relay:** `docs/self-hosting.md`. Use them with the published
  app (TestFlight now, the App Store later); its developer runs the push service.
* **The app under your own Apple developer team:** `docs/self-hosting.md`,
  "Building the app yourself". You then run your own push service on your relay.

The published app's own deployment, for its developer:

1. Relay: `cd worker && npm ci && npx wrangler deploy --domain hedy.meikenn.com`
   (the published app's relay and push service; `--domain` on every deploy keeps
   the custom domain, `workers_dev` keeps the old address for earlier pairings).
   Secrets:
   * `APNS_KEY` (the .p8 contents), `APNS_KEY_ID`, `APNS_TEAM_ID` for push;
   * `TURN_KEY_ID`, `TURN_KEY_TOKEN` (a Cloudflare Realtime TURN key) for media
     away from home.
2. Gateway: build (`gateway/README.md`), create a SIP account for it on the
   PBX, write `/etc/hedy/gateway.conf`, and start the service.
3. iPhone: `cd ios && xcodegen generate`, then build and run. Pair with
   `hedy-gateway pair --name "iPhone"`. Scan the QR code with the Camera app, or
   paste the link in Hedy.

## License

Hedy is licensed under the [Apache License 2.0](LICENSE). If you publish a
modified build, please give it another name and icon, so that people can tell
it apart from the original Hedy.
