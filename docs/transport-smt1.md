# SMT/1 — SolStream Media Transport

The transport that replaces GameStream. Designed clean-room from requirements;
no Sunshine or moonlight-common-c source was consulted, and both were moved off
the project tree before this began.

## Why

SolStream owns both ends. GameStream is NVIDIA's 2013 protocol for talking to a
Shield, and every awkward thing about the current media path is a consequence of
speaking it to a third-party server: a PIN dance and an mTLS certificate factory
to pair two programs that have already authenticated each other, seven RTSP
round trips to start a session both ends already agree on, Reed–Solomon FEC
because the far end cannot be asked to re-encode, and an IDR-per-loss recovery so
expensive it had to be rate-limited to twice a second.

None of that is needed between two programs that ship together.

## What stays

The agent channel — TCP 47630, newline-JSON, token-authenticated. It already does app enumeration, window placement, the clipboard,
launching, display selection and the cursor. **It is not GameStream and it is not
being replaced.** SMT/1 is the media path only, and it is started by one new
command on that channel.

## Wire format

Eight cleartext bytes on every datagram. Everything else, including the packet
type, is inside the AEAD.

```
off  w  field
 0   1  verEpoch   high nibble = version (1); low nibble = key epoch mod 16
 1   1  sessTag    low byte of the derived 32-bit session id
 2   6  counter    48-bit big-endian, per-direction AEAD invocation number
 8   N  ciphertext
8+N 16  tag        AES-256-GCM
```

AAD is those eight bytes verbatim. The tag goes **after** the ciphertext so the
sender builds one buffer and encrypts in place at offset 8, and the receiver
`recvfrom`s into a pooled buffer and decrypts in place — no assembly step on
either side.

`sessTag` is eight bits of a truncated secret. It is never trusted: its only jobs
are demuxing an old and a new session during the moment they coexist, and
rejecting 255/256 of a forged flood with a byte compare instead of a GCM verify.

Fixed overhead 24 bytes; video adds a 16-byte inner header. At a 1500 MTU that is
1432 bytes of coded video in a 1472-byte payload — 97.3%, with no FEC parity.

The host sends smaller video fragments when the interface it reaches the Mac
through has a smaller MTU — 1212 bytes at Tailscale's 1280, never fewer than
508 — so the datagram still leaves as one packet
(`windows/SolStreamAgent/media/video_payload.h`). Nothing is negotiated: the
fragment offset is in bytes, and the Mac takes a fragment of any length. A
smaller MTU further along the path is not seen.

Big-endian throughout, no exceptions. (`InputProtocol.swift:15` documents a
little-endian keycode inside an otherwise big-endian packet and calls the
asymmetry deliberate. It is not carried over.)

## Video codec

The picture is H.264 or HEVC, agreed once per session in `media open` on the
agent channel. Nothing on the wire says which: the inner video header is the
same for both, and the Mac reads every picture as the codec it was told.

- **The Mac offers** `"videoCodecs":"hevc,h264"`: a comma-separated string,
  most wanted first, because the host reads flat fields only. It is sent only
  when the list is not H.264 alone, so a Mac that wants H.264 sends the command
  every host already knew. Automatic (the default setting) offers HEVC only
  where this Mac decodes it in hardware; H.264 is always last.
- **The host answers** `"videoCodec":"hevc"` or `"h264"`: its first choice
  from the list that it has a hardware encoder for, H.264 otherwise (Windows
  has a software H.264 encoder and no HEVC one). Said only when it is
  streaming. If the HEVC encoder will not open on the first pass, the host
  falls back to H.264 *before* it replies; once the reply has gone, later
  passes (a retarget) keep the codec it named or fail.
- **Either end older.** A Mac that sends no `videoCodecs` gets H.264. A reply
  without `videoCodec` is from a host that predates it, and the Mac takes it to
  be H.264.

Keyframes: the `0x08` IDR flag means "decoding can start here" for both
codecs. For HEVC that is any IRAP picture (NAL types 16-21: BLA, IDR_W_RADL,
IDR_N_LP, CRA); with no B-frames a CRA has no leading pictures, so it is as
good as an IDR. The host sets the flag from the encoder's clean-point mark or,
failing that, the picture's first slice; the Mac's reassembler checks the first
slice too. An IDR carries its parameter sets in front: SPS and PPS for H.264,
VPS, SPS and PPS for HEVC.

## The host's report

Ten times a second the host sends type `0x41`, sixteen bytes inside the AEAD:

```
off  w  field
 0   1  type = 0x41
 1   1  conditions, below
 2   2  times all the Mac held was let go of after a silence
 4   4  highest input sequence applied with none missing
 8   8  microseconds since the session started
```

The conditions are what the PC knows is wrong and the Mac cannot see. The Mac
says each once per stream, as a note at the foot of the window:

| Bit | Set when |
| --- | --- |
| `0x01` | the Mac asked for sound and the PC has had no usable sound output device for five seconds: for the whole PC's sound, no default one that opens; for the streamed apps' alone, no default one. Cleared as soon as there is one, so a switch from one device to another never shows |
| `0x02` | the picture is encoded by Windows' software H.264 encoder |

Nothing is negotiated. A host that predates the conditions sends zero there; a
Mac that predates them reads only the acknowledgement; and a Mac ignores the
bits it does not know.

The count goes up when the PC hears from the Mac again after 4.8 seconds or
more without a packet. The Mac has given input up by then, or is about to, and
the PC lets go of every key and button at that point if it has not already
(after six seconds). The Mac answers by pressing again the modifiers and keys
the hand still holds, but no key pressed in the last 4.7 seconds: its press is
still being carried, and would come twice. Until the Mac has said a modifier
anew, the PC presses it around a key whose event says it is held, so a shortcut
carried through the silence is still one. A button is not pressed again: a drag that was cut short would start anew on
whatever is under the pointer. A host that predates the count sends zero, and
an older Mac does not read it. The layout is in
`windows/SolStreamAgent/media/host_stat.h` and
`macos/SolStreamClient/Sources/MediaSession/HostStat.swift`.

## Lost video, sent again

A lost datagram spoils its picture and every picture after it until a keyframe,
which is the largest picture there is and so the likeliest to lose one too. The
first version left it at that until somebody had measured a loss rate. On
2026-12-24, over a direct Tailscale path with a 30 ms round trip, 13 to 15 % of
pictures were damaged and the Mac asked for a keyframe about twice a second.
That is what 1 % of datagrams lost comes to when a picture is fourteen of them.

So the Mac names the bytes it is missing, and the host sends those again. There
is no parity and nothing is sent twice unasked: at 1 % one round trip for one
datagram in a hundred is cheaper than either.

**Agreed in `media open`.** The Mac says `"resend":1`; a host that does it
answers `"resend":1`, and only to a Mac that asked. Without the answer the Mac
asks for nothing and a damaged picture costs a keyframe; without the request the
host keeps nothing, passes over type `0x42` and never sends anything twice.
Either end being older is therefore exactly what it was.

**The request** is a packet of its own, Mac to host, sealed under the Mac's next
counter like every other. Not more bytes on the feedback packet: that one is a
report on a 50 ms clock, and this goes the moment a gap is known.

```
off  w  field
 0   1  type = 0x42
 1   1  how many ranges follow, 1 to 32
 2   2  reserved, zero
 then for each range:
 0   4  frameId
 4   3  the first missing byte
 7   3  the byte after the last missing one, or 0xFFFFFF: to the end
```

"To the end" is for a picture whose last datagram is among the lost, which is
the one that says how long it is. A request that is cut short, names no range or
too many, or has a range that ends before it starts, is passed over whole. Both
programs read the same bytes in `tests/resend-vector`.

**The answer** is ordinary video, type `0x10`, with flag `0x10` set: sent before,
and asked for again. It is a new packet that says something old. It takes the
next counter and is sealed afresh, so no nonce is used twice and the replay
window is what it was. The Mac needs the flag for two things only: to count what
was repaired, and to tell it from a slow picture still arriving.

### When the Mac asks

| | |
| --- | --- |
| A gap inside a picture | noticed when a later byte arrives; asked for once three packets sent after it have come, counted by packet counter as QUIC counts them, or after 5 ms with the socket empty. One merely overtaken is not asked for |
| The end of a picture | noticed when any later picture arrives, or after 10 ms of nothing, about twice the pacer's longest slot |
| A whole picture | noticed by the jump in the picture numbers, up to eight in a row. More is a link that went away, and a keyframe is smaller than all that was missed |
| Asked again | after the round trip and a quarter of it, at least 10 ms more: 40 ms at 30. A run coming back in order puts it off |
| Given up | after four of those or 200 ms, whichever is less, but never before one answer could have come: 160 ms at 30. Then a keyframe is asked for, as before |

The round trip is the measured one, and 100 ms before the first pong. The old
rule, 25 ms of quiet, is less than one round trip on many links; it still holds
for a picture that is not being repaired. Time is judged only with nothing
waiting in the socket, or this side's own delay would pass for the host's.

Pictures behind the one being repaired wait for it and go to the decoder in
order. With nothing missing nothing waits. A keyframe waits for nothing. And
nothing is asked for before the first keyframe has begun to arrive, or between
giving a picture up and the next one: it could not be decoded.

### What the host allows

- It keeps what it has sent for a second, and at most 8 MiB of it, or one
  picture where that is larger. The pictures are moved there, not copied, and cut
  again when asked for. A part that has not yet gone out once is not lost.
- A picture goes again at most once over, or four datagrams for a small one.
- All of it together takes at most a quarter of the stream's bitrate, and at
  most half a second of that at once. The pacer runs at twice the bitrate, so
  this is an eighth of it.
- It goes through the same pacer, one datagram in turn with one of a new
  picture. The Mac can show nothing newer until it has it, and the new picture
  still gets half the slots.

Over a limit nothing is sent, the Mac gives up, and there is the keyframe,
itself held to one in 200 ms. So a request of 14 bytes cannot make a flood, not
from a Mac gone wrong and not on a link that loses what is sent *because* too
much is.

### What it does, in simulation

`VideoLossSimulationTests` runs a minute of the stream above, with the Mac's real
code and a model of the host's sender: requests are lost as well, and one
datagram in a hundred is overtaken and one repeated.

| Datagrams lost | Pictures damaged | Keyframe requests | Sent again |
| --- | --- | --- | --- |
| 1 % | 15.8 % → 0 | 415 → 1 | 1.4 % |
| 1 %, four at a time | 4.4 % → 0 | 114 → 1 | 1.4 % |
| 5 % | 50.6 % → 0 | 778 → 1 | 5.5 % |
| 15 % | 83.9 % → 7.0 % | 1152 → 50 | 15 % |

The one request left is the one every stream opens with. At 15 % the picture
still stands still for 24 s of the 60: that link wants a lower bitrate or parity,
not more asking.

### Whether the host makes the loss itself

Looked at for this, and not settled. Nothing here was changed for it.

- The pacer meters to twice the bitrate *asked for*, whatever the stream uses.
  Automatic asks for 12 Mbit/s over Tailscale, so every picture leaves at 24, a
  datagram each 0.43 ms, in a stream that averages 5. A path that cannot take 24
  for the 50 ms of a keyframe loses some of it however even the spacing is.
- The spacing is not quite even. The schedule is absolute, so what fell due
  while the timer overslept goes out at once. On CI's runner a datagram left at
  most 1.1 to 1.5 ms behind its slot, three or four together at that rate. But
  nothing bounds it: a sender held up for 20 ms in the middle of a keyframe would
  let go of 47 together. `pacer late` in the log says whether that happens.
- The socket's 2 MB send buffer is not where it is lost: it is never near full at
  these rates. What the tunnel's own queue does cannot be seen from here.

The cheap way to tell is the same stream at Data saver, which is paced at 16
Mbit/s: loss that falls with the setting is the host's rate, and loss that stays
is the path's.

### What the logs say

The host's five-second line has `damaged` and `repaired`, the pictures the Mac
lost for good and made whole (the second in the last four bytes of the feedback,
which were always zero); `resend`, on or off; how many ranges were `asked` for,
datagrams `sent` again and ranges `refused` over a limit; and `pacer late`, how
far behind its slot a datagram left at worst. The Mac's line at the end of a
session has damaged, repaired of asked for again, and keyframe requests, and
how often its decoder fell a tenth of a second behind and caught up. Pictures
that wait for the decoder are dropped for a keyframe only once the oldest has
waited half a second, or the decoder has been behind for a whole one.

## The nonce, which is the part that must not be wrong

```
N(d, e, i) = F(d, e) || BE48(i)
```

`F(d,e)` is a secret six-byte fixed field per direction and epoch, **never
transmitted**. `i` is the 48-bit counter, carried verbatim in header bytes 2..7.
This is the NIST SP 800-38D §8.2.1 deterministic construction: fixed field plus
invocation field.

The counter is carried at **full width** rather than truncated and reconstructed.
Five bytes per packet — about 0.5% of a 20 Mbps stream — buys the removal of an
entire class of reconstruction bug from the one place in the system where a bug
is silent and catastrophic. AES-GCM's nonce is 96 bits, which is far too short to
choose at random; nothing here is chosen at random.

ChaCha20-Poly1305 was considered and rejected: BCrypt does not have it, so it
means shipping a constant-time stream cipher on Windows to run software crypto on
a machine with AES-NI. The only thing it buys is a nonce wide enough to randomise,
which is the property this construction is designed not to need.

## Where the stream goes, and how it ends

The host learns the Mac's address from the first packet that authenticates,
and moves the stream to a new one only for a packet whose counter is higher
than every earlier one: a NAT rebinding follows, while an older copy sent from
elsewhere first, or a straggler from the address just left, does not. Every
Mac packet type shares the one counter, so its order is the order of sending.

BYE goes either way. The Mac sends one when it closes the stream; the host
sends one when it ends a session itself -- silence, or `Stop` -- so the Mac
stops at once rather than after its own five-second silence timeout.

## Six critical defects, found by attacking the design, and their fixes

Three independent adversarial passes — a cryptographer, a performance engineer
and someone walking the ugly paths — found 7 critical and 15 major defects. The
cryptography survived intact; every critical failure was in the layers above it.
All six fixes below are folded into the design above and cost no protocol change.

**1. Recovery assumes a frame that will never come.** Every recovery tier ends in
"encode the next frame". WGC is change-driven: `spike/wgc-capture/RESULTS.md`
measured 241 frames for 240 paints and concluded a still window costs nothing.
So when a static window's last frame is damaged, there is no next frame, the
repair never happens, and the corruption persists until the user moves something
— seconds to minutes.
→ **Keep the last captured texture alive and re-submit it to the encoder on
demand.** One retained texture, one force-encode entry point.

**2. A lost final key-up is a permanently stuck, auto-repeating key.** The
redundancy window repeats recent events on *subsequent* datagrams, and when the
user stops typing there are none. The gap detector needs a later packet to notice
the hole. `InputCapture.swift:328` already names this failure in a comment.
→ **Retransmit the highest event on a 10 ms timer until `inputAck` covers it**,
giving up after ~300 ms. Two lenses found this independently.

**3. Repair frames are never repaired.** The host ignores a recovery request
naming a frame it has already answered — but if the repair itself is lost, the
client keeps naming the same frame and is ignored forever.
→ **Suppress on confirmation, not on request.**

**4. The counter resets on rekey, and everything above it assumes monotonic.**
The loss detector, the NACK space and the retransmit ring all index on the
counter; a ten-minute rekey sends it to zero and all three break at once, twice
per session, in both directions.
→ **Never reset it.** 2^48 at 2500 pps is 3,570 years. This also deletes the CAS
and the guard band — the fix makes it simpler, not safer-but-uglier.

**5. Keyframe storm on Wi-Fi.** The frame-closure timer fires 25 ms after a
frame's *first* fragment; an IDR on a 20 Mbps path takes 80–160 ms to arrive, so
it is declared damaged before it lands, requesting another.
→ **Close 25 ms after the LAST fragment** (an idle timeout, the standard
reassembly rule), and drop the `min(framePeriod, …)` cap in the pacer.

**6. The v1 auth fallback is a token-disclosure oracle.** Keeping the legacy
`{"cmd":"auth","token":…}` path means anyone who answers on 47630 first gets the
token in cleartext — and the token is the root of all media key material.
→ **The Mac must never send the token.** If `hello` carries no challenge, report
an old agent and drop, exactly as it already does for a `needsAuth:false`
mismatch.

## v1 is smaller than the above

The design agent tasked with arguing against complexity died mid-response, so
nobody in the panel was defending simplicity. Supplying that judgement: the full
design has four recovery tiers, a chain ratchet, path validation, NACK plus
retransmit, and a pacer. **v1 ships none of the recovery layers.**

v1 is: the eight-byte header, AES-256-GCM, the counter nonce, ECDH+HKDF over the
agent channel, video fragmentation and reassembly, and a feedback packet carrying
`lastGoodFrame`. That is enough to put a picture on the Mac and **measure it**.
Every recovery tier is an optimisation against a loss rate nobody has measured on
this path yet, and the whole point of tiering is to be able to add them one at a
time against numbers.

The number came on 2026-12-24, and the first tier with it: see *Lost video, sent
again*. The others are still not built.

## Build order

Each step is measurable before the next exists.

1. **Cross-language crypto vectors, no sockets.** A Windows test and a Swift test
   that print identical hex for HKDF, the transcript, the nonce and one sealed
   packet of each type.
2. **Agent auth v2, alone and shippable.** Challenge–response so the token stops
   crossing the wire. Independently valuable; ship it whatever happens next.
3. **Transport core, ping/pong only.** Socket, header, AEAD, counter, replay
   window, MTU ladder. No media. *The first real RTT numbers this project has.*
4. **The `media` command and session handshake.** Still no media.
5. **Video from a pre-encoded file**, not a live encoder, so the transport is
   measured without the encoder as a variable. Feeds the existing `VideoDecoder`.
6. **WGC encoder into the transport, slice-early.** Measures capture-to-wire,
   which `RESULTS.md` says is still unmeasured.
7. **Audio and input.**
8. **Feedback, then recovery tiers, in order, each against measured loss.**
9. **Delete the GameStream code — only after 1–8 measure well.**

## Open questions

- **Does the encoder expose LTR at all?** This gates the whole recovery scheme
  and nothing in the tree configures an encoder, so there is no evidence either
  way. Answer it before building tier 2.
- **`BCRYPT_KDF_RAW_SECRET` returns the ECDH x-coordinate little-endian** and
  CryptoKit does not. Getting this wrong means the two ends derive different keys
  and everything fails silently. Step 1 exists to catch exactly this.
- ~~**The agent channel stays plaintext.**~~ Closed 2026-07-29. It is sealed with
  the same packet layer under its own keys, four-byte length framing, and an
  ephemeral P-256 point in the proof and the reply makes it forward secret.

  The switch from newline-JSON to sealed records happens exactly once per
  connection, on the auth reply, and **all three ways of getting that wrong read
  as a crypto failure while being nothing of the kind.** Each cost a live session
  the day it was written, so they are worth stating plainly:

  1. *Nothing may be sent between the proof and its reply.* The host begins
     reading sealed records the instant it has written the reply, so a command
     sent in that gap arrives in the clear at a host that has switched, fails its
     tag and drops the connection — correctly. A first connection never notices;
     a reconnect does, because re-applying window placement fires the moment the
     socket is ready. The Mac holds every request but a ping until the
     connection is authenticated and, with a host that offers it, sealed.
  2. *The keys belong to a socket, not to the process.* Refusing a second Mac
     with `busy` used to seal that line with the connected Mac's keys and send it
     down someone else's socket, skipping a counter the paired Mac never
     received. Anyone who could open a socket to 47630 could end a session.
  3. *A channel must not outlive its connection.* Clearing it when the first
     message is handled cannot work: the framing check is consulted before that
     message is parsed, so a stale channel intercepts the very line that would
     have cleared it.

  The receiver requires the next counter exactly — TCP already delivers in order
  and once — so any record sealed and not delivered is fatal by design. That is
  what made (2) visible rather than silent, and it should stay.
- **The token is a bearer secret.** On the PC it is encrypted with DPAPI for
  the host's account (`agent.token.dpapi`, see `token_store.h`); on the Mac it
  is a 0600 file in Application Support, not the Keychain, which an ad-hoc
  signed app can't use without prompting.
- **IPv4 only**, inherited deliberately from the existing sockets.
- **Every quantitative claim in the full design is arithmetic, not measurement.**
  The ring sizes, thresholds and periods are reasoned from configured defaults.
  Treat them as starting values.
