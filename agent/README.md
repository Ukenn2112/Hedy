# hedy-agent

Tells a phone what to say. You describe a call in your own words; an AI assistant researches it,
asks you for what is missing, calls the number, and talks to whoever answers. You read along with
live translation and can step in at any time.

It is an ordinary SIP phone, so it works with the same PBX as the Hedy app. Audio goes to OpenAI's
GPT-Live model.

## Set up

Python 3.12+ and [uv](https://docs.astral.sh/uv/). Put this in `~/.config/hedy-agent/env` and
`chmod 600` it:

```
OPENAI_API_KEY=...
SIP_SERVER=192.168.1.2
SIP_USER=701
SIP_PASSWORD=...
```

Give the assistant its own SIP account, not the one your phone uses. The other settings are in
`hedy_agent/config.py`.

```
uv sync
uv run hedy-agent check                       # test the SIP account
uv run hedy-agent voices                      # makes and lists the voices, with a sample of each
uv run hedy-agent voices misaki               # choose one
uv run hedy-agent me "对外叫我田中，电话 090-… 可以留给店家，对虾过敏"   # tell it about yourself
uv run hedy-agent rehearse "订 12 月 26 日晚上 7 点 4 个人的位子"   # a simulated callee, no phone involved
uv run hedy-agent call "..."                  # the real thing; asks before it dials
```

`plan` only writes the brief, `--brief FILE` reuses one, `--record` keeps a stereo recording.

## From the Hedy app

The app shows calls and takes your input; the work is done by `hedy-agent serve`, on a computer that is
always on. Pair it with the gateway like a phone, once:

```
hedy-gateway pair -c /etc/hedy/gateway.conf --name Assistant      # on the gateway
HEDY_PAIR=hedy://pair?…                                           # its output, in ~/.config/hedy-agent/env
```

The address contains a key, so treat it like a password. On a Mac, `packaging/hedy-agent.plist` keeps the
service running. Set `RECORD=1` to keep a recording of every call, and run only one `serve` per SIP account.

If this computer's internet connection dies during a call, the model is reached through the gateway instead,
provided the gateway has another line (nothing to configure).

The gateway only passes messages on and keeps none of them. Calls, transcripts and what is remembered about
you stay on the computer that runs `serve`. If it is offline, the app says so.

## What it knows about you

`hedy-agent me` shows it; tell it more, or correct it, in your own words. It uses what it knows to
plan a call and asks only for what is missing. When an answer will be useful again, or you mention
something new during a call, it offers to remember that. Nothing is kept without your yes.

Each item is one of two kinds:

- **Free**: allergies, preferences, a callback number. A callee who asks is told.
- **Asks you each time**: address, birthday, health, memberships. The models see only that the item
  exists. Its content is added after you agree to it for this call, before it or in the middle of it.

Passwords, codes, payment cards and national ID numbers are not stored. The step that searches the
web does not get your profile, only your request. For “call that place again” it also looks at the
results of your last eight calls. All of this stays in `~/.local/share/hedy-agent`.

## During a call

| Type | Effect |
|---|---|
| `/1` `/2` `/3` | answers with that suggestion |
| any text | answers the assistant's open question, or adds something for it to work in |
| `/say text` | said to the callee now, translated |
| `/keys 12#` | presses keys |
| `/bye` | says goodbye, then hangs up |
| `/hang` | hangs up at once |

When the callee asks something the assistant does not know, it says it will check and asks you.
Without an answer in 90 seconds it tells them you will call back.

## How it works

| File | |
|---|---|
| `text.py` | researches and plans the call, translates, sums up, works out what to remember |
| `profile.py` | what it knows about you, and who may see it |
| `voices.py` | the voices: two of GPT-Live's own for Japanese, four made from a description |
| `sip.py`, `audio.py` | the SIP phone, RTP (L16 at 16 kHz, or PCMU if the PBX has no more), key tones, jitter buffer, resampling |
| `live.py` | one GPT-Live session, linear audio at 16 kHz both ways; G.711 on the detour over a mobile line |
| `call.py` | connects the two, passes on your input, replaces a lost session mid-call |
| `rules.py` | when to nudge the model and when to hang up |
| `turn.py` | whose turn it is: holds back what the model says while the callee still has the floor |
| `pace.py` | when it is heard: between the callee's words, never over them |
| `sim.py` | a second model that plays the callee |
| `desk.py` | keeps the calls and does what the app asks (`docs/protocol.md` §9) |
| `gateway.py` | the encrypted connection to hedy-gateway |

The voice model does not end calls reliably and may be interrupted before it says that it is an AI.
So `rules.py` decides, from how loud each side is and from GPT-Live's Decisions triggers, which score
the transcript as it is spoken: is this a person, a menu or a machine, has the assistant introduced
itself as an AI, was that the final goodbye, does the callee still want something. This works in any language.

Not everything that the callee says needs a reply. The same triggers also tell, within half a second, whether they are
still explaining, think aloud or have asked to wait. Until they are through, `turn.py` does not play what the model
begins to say, short yeses apart, and drops it if they go on.

What is to be said goes through `pace.py` last. It waits until the callee has been quiet for a moment, leaves a beat after each
piece for their yes, gives way if both begin at once, and stops when they take the floor; the model is told what they did not hear.
Sound without words, such as a radio or typing, does not count as somebody speaking.

Once the owner has been on the line, or has not come, the session takes almost anything for another wish to speak with them, because the first one
is still in its context. From then on a wish makes the phone ring only if a second look at no more than the words since then agrees (about 0.3 s).

## Limits

- It always says that it is an AI, and is told never to claim otherwise.
- Emergency, premium-rate and service-code numbers (`*`, `#`) are refused.
- It never answers calls: incoming ones are declined for this device only, so your other phones keep
  ringing. Text messages the PBX forwards are dropped unread.
- One call at a time, 15 minutes at most (`MAX_MINUTES`). Numbers such as 0570 play their menu and keep the
  queue before the call is answered: up to 20 more minutes there, which the phone company does not charge.
- From the app, the first call that does not get through (lines busy) makes it ask whether to go on. After a yes
  it calls again at once until it gets through, it is pointless, or you stop it; at most three more calls within
  three minutes of the first, as Japanese rules ask. It stays on the line if a recording lets it wait.
- You can take a call over, and the callee can ask for you: it then rings your phone (`OWNER_PHONE`, the PBX
  extension `hedy`) and puts you through. Hand the call back in the app, or hang up to end it.
- What a phone menu said and which keys worked is kept per number in `menus.json`, so that the next call presses
  them without hearing the recording out.
- After each real call placed from the app it looks back on how it talked, and learns from that (`lessons.json`). What
  you say about a call holds from the next one on. What it notices by itself has to show in two calls to a number before
  it is used there, and with two callees before it is used everywhere. It learns only how to talk, never what it may
  tell or agree to, and nothing from what a callee tells it to do. The app lists the lessons, and you can delete them.
  A recording is only measured on your computer for this: how long each side spoke, and when both did at once.
- Closing the terminal, or stopping the service, hangs up. A crash or power cut cannot: set `rtp_timeout=60` on this account's
  endpoint in Asterisk, so that the PBX ends a call whose audio has stopped.
- Call logs, and recordings if you ask for them, stay in `~/.local/share/hedy-agent`, readable only
  by you. The audio and transcript are processed by OpenAI. Rules on recording calls differ by country.
- The callee hears a pause of roughly one and a half seconds before each reply.

## Tests

`uv run pytest` needs no network, key or phone.
