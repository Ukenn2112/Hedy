# hedy-gateway

The router side of Hedy. It registers to the router's PBX as an ordinary SIP
phone, so any device that exposes a phone line as a SIP extension works, and
speaks the Hedy protocol (`../docs/protocol.md`) to the iPhone app:

* control channel: TCP, PSK-authenticated X25519 handshake, ChaCha20-Poly1305
  frames carrying JSON (calls, SMS, line state)
* media: encrypted UDP, Opus 16 kHz toward the app; RTP toward the PBX, L16 at 16 kHz
  (wideband) if it takes that, else PCMU
* SIP UA: REGISTER (digest), calls both ways, CANCEL/BYE, re-INVITE, OPTIONS,
  RFC 4733 DTMF, MESSAGE in and out
* relay (optional, `relay=`): a persistent WebSocket to the relay carries the
  same control sessions for apps away from home, and push notifications (VoIP
  for calls, alerts for SMS and missed calls, end-to-end encrypted) go through
  the relay to APNs

One binary, ~430 KB stripped on armv7 (libopus linked statically), about 5 MB
RSS with the relay (two threads: event loop, push worker; the relay connect
runs in a short-lived helper thread). Single active call.

## Two lines

A device with more than one internet line (fibre and cellular, two providers, …)
needs no configuration. The gateway takes every interface that has a default
route in any routing table for a line, follows changes of the routes, and tests
each line by itself, by asking the relay's TURN server (every second during a
call, every 20 s otherwise). A line that does not answer three times is not used until
it answers again. No line is “the main one”: the best by measurement is used.

* Call media over the relay goes over two lines at once, so that one can die
  without a gap in the sound.
* The relay connection, pushes and TURN credentials use a line that works, and
  change over by themselves. If the system's DNS does not answer, the gateway
  asks public servers over each line.
* The assistant's computer gets a way to its model through the gateway, for the
  time that its own connection is down (`docs/protocol.md` §9.1).

VPN tunnels are left out, because they run over one of the lines; name them in
`lines=` if you want them. With one line all of this does nothing. The lines and
their state are in the status file (`"lines"`), and changes are in the log.

## Build

Host (macOS with Homebrew `openssl@3 json-c opus`, or Linux with pkg-config):

    make            # build/host/hedy-gateway
    make test       # self test + protocol vectors (tests/vectors.json)

OpenWrt, with the `staging_dir` of an OpenWrt build or SDK for your router
(the toolchain and target directories are found inside it; see the script):

    OPENWRT_STAGING=/path/to/staging_dir scripts/build-openwrt.sh   # build/openwrt/hedy-gateway

`scripts/build-opus.sh` downloads opus 1.5.2 (sha256 checked) and builds a
static fixed-point library with the cross toolchain. The target needs
`libopenssl3` and `libjson-c5`.

## Run

    hedy-gateway run -c /etc/hedy/gateway.conf [-v|-vv]
    hedy-gateway pair -c /etc/hedy/gateway.conf --name "My iPhone"   # prints hedy://pair?... once
    hedy-gateway devices -c /etc/hedy/gateway.conf
    hedy-gateway revoke -c /etc/hedy/gateway.conf DEVICE-ID
    hedy-gateway rename -c /etc/hedy/gateway.conf DEVICE-ID "New name"
    hedy-gateway push-test -c /etc/hedy/gateway.conf DEVICE-ID [--voip]   # one push through the relay
    hedy-gateway check -c FILE [--json]    # validate a config file; exit 1 on errors
    hedy-gateway selftest [--vectors tests/vectors.json]

Pairing, renaming and revoking work while the daemon runs (records are re-read
at each handshake; a renamed record keeps its new name when the daemon later
saves it). `check` reports syntax errors, bad values (ports, host:port, https
URLs, paths) and unknown keys (warning), and prints the automatic direct
address; `--json` gives `{ok, errors, warnings, auto_direct}`. `push-test`
exits 1 when the push fails or the phone has no push token. The pairing URI contains the device's secret: show it once as a QR
code and do not log it. `-vv` logs full control frames, including media keys.

## Configuration

`key=value`, `#` comments; unknown keys are ignored with a warning. Only
`sip_password` is required in practice.

| key | default | meaning |
|---|---|---|
| `name` | `Hedy gateway` | name shown in the app |
| `state_dir` | `/etc/hedy` | `gateway.id`, `devices/` (one 0600 file per paired device), `messages.jsonl` |
| `sip_server` | `127.0.0.1:5060` | PBX address; SIP requests from any other host are ignored |
| `sip_user` / `sip_password` | `hedy` / – | the PBX account of the gateway |
| `sip_port` | `5070` | local SIP port |
| `rtp_port` | `7790` | local RTP port toward the PBX |
| `control_listen` | `[::]:7788` | control channel listener (dual stack) |
| `media_port` | `7789` | UDP media port for the app; `address:port` also binds the address (else the `control_listen` address) |
| `direct` | – | control addresses (`host:port`) put into pairing URIs, in order, followed by the automatic one (the `control_listen` address if it names one, else the address toward the PBX, else the `br-lan` address; with the control port); repeat for several (VPN, DNS name), up to 8. An empty `direct=` line leaves the automatic address out |
| `relay` | – | relay service URL (`https://…`): WebSocket control channel, push and TURN credentials; also put into pairing URIs. The bearer token is generated into `state_dir/relay.token` |
| `push` | the `relay` | push service URL, when the relay cannot push to the app (a self-hosted relay; see `docs/self-hosting.md`), or `off`: no pushes (no calls or messages while the app is closed). The relay token authenticates there too |
| `lines` | automatic | the internet lines to use, as interface names or own IPv4 addresses, separated by spaces or commas. Only needed to leave a line out or to add a tunnel; see “Two lines” |
| `line_state` | – | optional `key=value` file with `registered`, `number`, `access` (written by your router's own scripts) |
| `status_file` | `/tmp/hedy-gateway.json` | runtime status for UIs (LuCI); empty disables |
| `verbose` | `0` | `1` like `-v`, `2` like `-vv` (logs keys) |

Example (`/etc/hedy/gateway.conf`, mode 0600):

    name=Home
    sip_server=192.168.1.1:5060
    sip_user=hedy
    sip_password=...           # a SIP account added on the PBX for the gateway
    direct=192.168.1.1:7788

Hedy needs nothing from the PBX beyond an ordinary SIP account: incoming calls
ring it together with the other phones, incoming SMS arrive as SIP MESSAGE and
outgoing MESSAGEs become SMS. A PBX that learns of a failed SMS send later can
report it as a MESSAGE "SMS not sent: …"; the gateway maps it to `msg.status
failed` for the most recent send.

### Installing on OpenWrt

`openwrt/hedy-gateway.init` is a procd init script (`/usr/sbin/hedy-gateway`,
respawn, logs to `logread -e hedy`).

Install it as opkg packages, so that firmware updates which carry only the
configuration and opkg packages over to the new system keep it:

    scripts/build-openwrt.sh && PO2LMO=/path/to/po2lmo scripts/build-ipk.sh     # build/ipk/*.ipk
    scp -O build/ipk/*.ipk root@router:/tmp/
    ssh root@router 'opkg install /tmp/hedy-gateway_*.ipk /tmp/luci-app-hedy_*.ipk'

`hedy-gateway` depends on `libopenssl3`, `libjson-c5` and `ca-bundle` (the
relay and push service are HTTPS); its install script keeps `/etc/hedy` at
mode 0700 and lists it in `/etc/sysupgrade.conf`. `build-ipk.sh` needs `po2lmo`
for the page's translations (`PO2LMO`, see below). A manual install instead:

    scp build/openwrt/hedy-gateway root@router:/usr/sbin/
    scp openwrt/hedy-gateway.init root@router:/etc/init.d/hedy-gateway
    ssh root@router 'mkdir -p -m 700 /etc/hedy && vi /etc/hedy/gateway.conf &&
        chmod 600 /etc/hedy/gateway.conf && echo /etc/hedy/ >> /etc/sysupgrade.conf &&
        /etc/init.d/hedy-gateway enable && /etc/init.d/hedy-gateway start'

Keep `state_dir` on flash (`/etc/hedy/state`): it holds the gateway id, the
paired devices and the relay token. Listing `/etc/hedy/` in
`/etc/sysupgrade.conf` keeps it across firmware upgrades.

With `relay=` set the gateway also fetches TURN credentials from the relay
(protocol §5) so calls have audio when the phone is away from home.

### LuCI page (Services → Hedy)

`openwrt/luci-app-hedy` adds a page to the router's web interface (OpenWrt
23.05 or later, ucode rpcd plugins), so nothing needs SSH once the binary and
init script are installed:

* status: service, PBX registration, relay, TURN, line, call
* paired phones: online state, Rename, Test notification, Revoke
* pairing with a QR code to scan in Hedy; the link is shown once and dropped
  from the page when the dialog closes
* settings for every key above except `state_dir` and `status_file`, which
  are kept as they are: gateway name; PBX server, account, password (shown
  masked with a reveal button, like the PBX's own pages), domain; push
  service (Hedy, custom URL or off); relay (off or URL); extra direct
  addresses; advanced ports, listener, line state file and logging
* service: start, stop, restart, start at boot, and the last 100 log lines

Saving writes a candidate file next to the config (0600), runs `check` on it,
and only then renames it over `/etc/hedy/gateway.conf` and restarts the
service. Comments, unknown keys and the order of the other lines are kept.
Without a config the page opens with defaults (`state_dir=/etc/hedy/state`,
the Hedy push service); "Save & start" creates the file, adds `/etc/hedy/` to
`/etc/sysupgrade.conf`, enables and starts the service.

The page drives the CLI above (`pair`, `devices`, `rename`, `revoke`,
`push-test`, `check`) and reads the status file the daemon writes; the paths
are `/usr/sbin/hedy-gateway`, `/etc/hedy/gateway.conf` and
`/etc/init.d/hedy-gateway`, as installed above.

Manual install:

    cd openwrt/luci-app-hedy/root
    COPYFILE_DISABLE=1 tar -cf - etc usr www | ssh root@router 'tar -xf - -C / &&
        sh /etc/uci-defaults/luci-hedy && rm /etc/uci-defaults/luci-hedy &&
        /etc/init.d/rpcd reload'

`reload` loads the new rpcd plugin and ACL and keeps LuCI sessions (`restart`
works too but logs everyone out). `luci-hedy` clears LuCI's caches (the
package runs it on install).
Translations (zh-Hans, ja) are in `po/`; compile them with `po2lmo` from a LuCI
checkout (`modules/luci-base/src`, `make po2lmo`) and copy them to the router:

    po2lmo po/zh_Hans/hedy.po hedy.zh-cn.lmo
    po2lmo po/ja/hedy.po hedy.ja.lmo
    scp -O hedy.zh-cn.lmo hedy.ja.lmo root@router:/usr/lib/lua/luci/i18n/

In a LuCI feed or the SDK, the directory builds as the package
`luci-app-hedy` (plus `luci-i18n-hedy-*`) with its `Makefile`.

## Media details

* Toward the PBX the gateway offers `L16/16000` (payload type 118, 20 ms, 640 bytes)
  and `PCMU/8000`; the PBX's answer decides, and the call keeps that codec for as long as
  the PBX offers it. With Asterisk, `allow=slin16,ulaw` on the endpoint gives wideband
  calls. `telephone-event/8000` goes with either codec.
* App → PBX: Opus is decoded directly at the rate of the PBX's codec into a 40 ms
  jitter buffer keyed by the frame timestamp; a lost frame is recovered from the next
  packet's in-band FEC, otherwise concealed (PLC, up to 10 frames). Paced every 20 ms to
  the PBX. A backlog of more than 8 frames is dropped to stay in real time.
* PBX → App: each 20 ms frame is encoded with Opus at the rate it came with (the Opus
  bit stream does not depend on the input rate; the app decodes at 16 kHz): L16 with
  24 kbit/s, PCMU with 20 kbit/s and FEC; 12 and 10 kbit/s while the way over TURN is congested.
  The app does not use FEC, and at 16 kHz it would take a fifth of the bits, or all sound above
  6 kHz. No DTX: a packet goes out every 20 ms all the same, and half of it is headers.
* RTP and the media toward the app and its relay are marked DSCP EF (`IP_TOS` 0xb8), so Wi-Fi and
  routers that know priorities send them first. Keys last 100 ms, with L16 160 ms, for Asterisk
  counts their duration at the rate of the audio.
* The end of a call is logged with the codec and the media statistics.
* Media replies go to the source of the latest authenticated packet from the app.

## Tests

    make test
    python tests/test_vectors.py          # vectors checked with the `cryptography` package
    python tests/test_local.py            # fake PBX: register, SMS both ways, calls both ways, DTMF, cancel, reconnect, restart
    python tests/test_wideband.py         # L16 and PCMU: choice of the codec, sound from 4 to 7 kHz, aliases, levels, delay
    python tests/test_turn.py [HEDY-CLI] [--l16]  # a fake TURN server: each line dies during a call, both die, the app's address changes; with the app's own code if given hedy-cli
    python tests/test_device.py URI_FILE 600 [--message EXT]    # real PBX: an echo extension (default 600)
    python tests/test_relay.py URI_FILE [--relay URL] [--fake-push]   # control session through the relay

The Python tests need `cryptography`, `websockets` and a `libopus` shared library.

## Not yet

* hold (`call.hold` is accepted and ignored)
* outgoing messages are not stored; only received ones are synced
