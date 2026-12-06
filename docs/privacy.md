# Hedy privacy policy

Effective 6 December 2026. This policy covers the Hedy iPhone app ("Hedy
Phone" on TestFlight and the App Store) and the push and relay service its
developer runs at `hedy.meikenn.com`.

## In short

Hedy collects no personal data. It has no accounts, analytics, advertising or
tracking. Your calls, messages, contacts and recordings stay on your iPhone and
on the gateway you run at home; the developer cannot read them.

## What stays on your devices

* **Calls and messages** go between the app and your own gateway (`hedy-gateway`
  on your router), which places them on your line through your PBX. Received
  messages are kept on the gateway and on your iPhone.
* **Contacts**, if you allow access, are read on your iPhone only to show names
  in Recents and Messages. They are never sent anywhere.
* **Call recordings**, if you turn them on, are stored only on your iPhone.
* **Pairing keys** are kept in the iPhone's Keychain and on your gateway.
* **The microphone** is used only during calls, **the camera** only to scan a
  gateway's pairing code, and **the local network** only to reach your gateway.

## What passes through the developer's service

When your gateway uses `https://hedy.meikenn.com` for push notifications (and,
if you choose it, as the relay away from home):

* **Push:** the gateway sends your iPhone's Apple push token and an end-to-end
  encrypted payload. The service forwards them to Apple Push Notification
  service (APNs) and does not keep the token. It cannot decrypt the payload,
  so it never sees who called or what a message says.
* **Relay:** the control channel between the app and your gateway is
  end-to-end encrypted with keys only those two hold; the relay forwards it
  without being able to read it.
* **Stored by the service:** your gateway's random id, a hash of its access
  token, a counter of pushes per hour (to limit abuse) and connection counters.
  Nothing that identifies you.
* **Logs:** the service runs on Cloudflare Workers, which records request
  metadata such as IP addresses and times. These logs are used only to keep the
  service working and are not combined with any other data.

Away from home, call audio may pass through Cloudflare's TURN relay. It is
encrypted between the app and your gateway.

If you run your own relay and push service (see `self-hosting.md`), none of
this passes through the developer's service.

## Third parties

* **Apple** delivers push notifications (APNs) and, on TestFlight, receives the
  crash reports and feedback you choose to send. Apple's privacy policy applies.
* **Cloudflare** hosts the relay and TURN service. Cloudflare's privacy policy
  applies.

Hedy shares no data with anyone else and sells no data.

## Children

Hedy is not directed at children and collects no data from anyone.

## Changes and contact

Changes to this policy are published in this file; its history is on GitHub.
Questions: open an issue at <https://github.com/Ukenn2112/Hedy/issues>.
