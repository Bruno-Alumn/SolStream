# SolStream Agent

The Windows half of single-application streaming. It places a chosen
application window at a known rectangle on a chosen display and reports where
it is, so the Mac can crop that rectangle out of the single video stream and
present it as a native window. The same program captures that display, encodes
it and sends it (`media/`), shows the host window and tray icon, and installs
and updates itself.

The control side is plain Win32 — `SetWindowPos`, `EnumWindows`,
`GetMonitorInfo`, a socket. That is deliberate: it is developed on a Mac, so
that part has to be the kind of code that can be written correctly without a
debugger. The media path beside it is not: capture is Windows.Graphics.Capture
through C++/WinRT on Direct3D 11, encoding is Media Foundation, the sound is
WASAPI and libopus, the host window is Direct2D, and the logon task and the
shortcuts are COM. mingw has none of that, so only MSVC builds the real thing.

## Building

On Windows (what you actually run):

```
cmake -S . -B build -DBUILD_TESTING=OFF
cmake --build build --target SolStreamAgent --config Release
```

That leaves `build\bin\release\SolStreamAgent.exe`. On macOS/Linux, to catch
compile and link errors early:

```
brew install mingw-w64 cmake
./build-cross.sh
```

The cross build links statically and imports only OS DLLs, so the resulting
`SolStreamAgent.exe` is self-contained on Windows 10+. It has no media path, so
it can listen and place windows but cannot stream.

## Running

```
SolStreamAgent.exe --headless
```

One program, two names. A build is `SolStreamAgent.exe`; setup copies it to
`%ProgramFiles%\SolStream\SolStream.exe`, and the logon task starts that copy as
`SolStream.exe --listen-all --background`, straight to the tray. Give a copy
you run yourself at least one argument: an uninstalled copy started with none
opens the setup window instead of an agent. `--headless` means no window and the
log on the console. `--port` moves the control socket from 47630, but the Mac
always dials 47630, so that is for tunnels and tests.

It **listens**, so Windows Firewall will prompt once on first run and you must
allow it on the private/Tailscale network. (An earlier design dialled out to
avoid this; listening turned out simpler and needs no knowledge of the Mac's
address.) An installed host does not prompt: the installer has written its
rules by then (see Installing). Run from a build it needs no admin rights, no
driver and no service. What it leaves behind is a few small files in
`%LOCALAPPDATA%\SolStream` (the token, a log, a counter, the last update announced, a crash dump if it crashed, and an installed copy's update download) and, if the PC has a
virtual display, that display set up the way it streams.

## It must run in the interactive session

Verified on real hardware, and it is not optional. A process launched over SSH
runs in **session 0**, where `EnumDisplayMonitors` reports a phantom
`WinDisc` 1024x768 display and `EnumWindows` returns **nothing** — session 0
has no access to the logged-on user's desktop. The same agent launched into the
console session (7 on this machine) correctly reports `\\.\DISPLAY1`
2560x1440 and the real window list.

So in production the agent is a **logon-triggered scheduled task**, not a
service. For development, `dev-remote.sh` builds over SSH but launches through
an interactive scheduled task:

```
schtasks /create /tn SolStreamAgentDev /tr "...\run_agent.bat" /sc ONLOGON /it /f
schtasks /run /tn SolStreamAgentDev
```

Sockets are not session-isolated, so once it is running in the user's session it
can still be driven over loopback from an SSH session.

Remove the dev task with `schtasks /delete /tn SolStreamAgentDev /f`.

## Protocol

Newline-delimited JSON over TCP, one request per line, one reply per line, until
the connection proves the token; from then on every message in both directions
is a sealed record (see Pairing). On connect the agent sends a `hello`
unprompted:

```
{"type":"hello","version":2,"host":"pc-one.example","needsAuth":true,"challenge":"…","channelCrypto":2}
```

The `displays` message follows at once only where no token is needed. Otherwise
it follows the reply that accepts the token, so the monitor layout is not
volunteered to anyone who can open the socket. Until then the agent answers
`ping`, `status` and `auth` and nothing else; any other command gets
`{"type":"error","message":"unauthenticated","needsAuth":true}`.

Only one client is served at a time, which is all the Mac needs. Once that
client has proved the token, a second connection is REFUSED with a `busy` line
naming the host, rather than left in the accept backlog to look like a
connection that is merely slow. One that arrives while the first is still
sitting on the token prompt is offered its place, for the proof of the token;
see *One Mac at a time*. One that arrives while an update is being installed is
closed without a word: a plain `busy` would be untrue, because nobody is
streaming, and the Mac takes a close to mean "try again shortly".

## Where it listens

Three ports, from `ports.h`. The Mac's copy of the table is
`macos/SolStreamClient/Sources/AgentChannel/StreamPorts.swift`, and the two have
to agree.

```
TCP 47630    this protocol
UDP 47631    SMT/1: the video, the sound, and the input coming back
UDP 47629    discovery: a Mac asks, the host answers with its computer name
```

Discovery is one datagram each way. It discloses the computer's name and nothing
else, to whoever is on the same network segment, and grants nothing: every
command still needs the token.

A build run by hand binds the control socket to loopback by default, so out of
the box the Mac cannot reach it at all. The installed copy does not: the logon
task starts it with `--listen-all`, and a copy running from Program Files binds
every interface unless it is given `--bind`, because an installed host that only
answered on loopback would be one no Mac could reach. Anywhere else, a token is
required as well (see below) — but the bound address is still worth choosing
carefully, so that the token is a second lock rather than the only one.

```
--bind 100.64.0.5     one address; prefer a VPN interface
--listen-all          every interface; a plain LAN is an open door
```

Binding a Tailscale (or similar) address is the sensible middle: those peers are
already device-authenticated at the network layer, so the socket is reachable from
your own machines and from nowhere else.

An address that does not exist yet, such as a VPN interface at logon, is waited
for, up to five minutes, rather than given up on.

## Token

Reachability is not authentication, so a host that listens beyond loopback makes
every client prove it holds a shared token before **any** command is accepted —
`ping`, `status` and the proof itself aside, and including the display list,
which would otherwise leak the machine's monitor layout to anyone who can open a
socket. The token is generated on first run and kept in the user's own profile at
`%LOCALAPPDATA%\SolStream\agent.token.dpapi`, encrypted with DPAPI for that
account: the host shows it, and nothing running as anybody else, nor a copy of
the disk, can read it. A plain `agent.token` from an older host is moved in and
deleted.

```
SolStream.exe --print-token
```

Paste it into the prompt SolStream shows the first time it connects, or pass it
once with `--agent-token <token>`. Either way it is remembered per host.

`SolStream.exe --licenses` prints the licence of the one third-party
component compiled in: libopus, which encodes the sound. See
`third_party/opus/SOLSTREAM.md`.

Where the host is bound to loopback alone no token is asked for, because
reaching it already means running as a user on this machine — strictly more
access than the agent grants. That exemption is what lets an SSH port forward
work without a token. An installed host listens beyond loopback, so it asks
everyone, local or not.

`--no-auth` waives the token, and is **refused on any address but loopback** —
the agent exits rather than starting. It used to be allowed anywhere with a
warning, which was the wrong instrument: the agent starts from a scheduled task
at logon, so the warning went to a log nobody reads on a machine whose owner
believed the VPN was the boundary.

Comparison is constant-time, and a wrong proof is counted rather than slept on: a
delay would hold the one client slot shut against the paired Mac, which is the
attacker's goal rather than his cost. The third refused proof on a connection
drops it, and the next connection starts again at three. A connection that has
proved nothing is dropped after 15 seconds of silence, and after two minutes
however busy it keeps the line. One that has proved the token is dropped after 30
seconds of silence, which the Mac's ten-second `ping` never allows. The proof is
the only way in: the cleartext `{"cmd":"auth","token":…}` of the first version is
refused with a message to update SolStream on the Mac, not accepted, because
accepting it would be a downgrade to a session with no encryption.

What this is **not**: protection against someone who has the token. Anyone who
can read it can pair with this PC, and anyone using this Windows account can:
the host shows it — deliberately, since the point is for the person at the
machine to read it and give it to their Mac. DPAPI keeps the file from other
accounts and from a copy of the disk, not from that person. The host window
hides it while a Mac is connected. What it does protect
against is someone who can only read the traffic: the token is never sent, and
everything after the proof is encrypted (see Pairing).

## Commands

| request | reply |
|---|---|
| `{"cmd":"ping"}` | `{"type":"pong"}` (before authentication) |
| `{"cmd":"status"}` | `{"type":"status","ok":true,"agent":"listening"}` before authentication; after it, also `"clients","streaming","mediaPort","captureDisplay","virtualDisplay"` |
| `{"cmd":"auth","proof":"…","cnonce":"…","channelCrypto":2,"cpub":"…"}` | `{"type":"auth","ok":true,"channelCrypto":2,"hpub","hauth"}`, `{"type":"auth","ok":false,"message":"bad token"}`, or `{"type":"auth","ok":false,"reason":"seal","message":…}` for a right token without the channel sealed, which this host refuses |
| `{"cmd":"displays"}` | `{"type":"displays","displays":[{"name","adapter","x","y","w","h","primary","captured"}]}` |
| `{"cmd":"windows"}` | `{"type":"windows","windows":[{"id","pid","title","class","x","y","w","h","exStyle","captionInset","naturalW","naturalH","occluded","occludedBy"}]}` |
| `{"cmd":"apps"}` | `{"type":"apps","apps":[{"name","path"}]}` |
| `{"cmd":"icon","id":N}` or `{"cmd":"icon","path":"…"}`, optionally `"size":256` with a path | `{"type":"icon","ok":true,"id","w","h","bgra"}`, base64, 64x64, or 256x256 when asked and the shell has one. Drawn from the shell's 256- or 48-pixel artwork where it has any; a window is sent its program's only when that is the picture the window itself shows |
| `{"cmd":"clipboard"}` or `{"cmd":"clipboard","seq":N}` | `{"type":"clipboard","ok":true,"seq","truncated","text"}`, with `"html"` and `"rtf"` beside the text when the copy has formatting that travels (each up to 64 KB, RTF only when it is all ASCII, and neither when the text was cut or is itself past 64 KB), with `"image":true` when there is no text but a picture, `"empty":false` when there is no text but something else, as files, and `"empty":true` when there is nothing, `"private":true` for what a password manager marked, or `"unchanged":true` when `seq` is still current; and `"mark"`, what the Mac that put this copy there sent with it, empty for a copy made on the PC; and `"left":true` when it is the copy that was there at `seq` under another number, which moved only as the program that made it put it there for good and was closed |
| `{"cmd":"clipboard","text":"…"}`, optionally with `"html"`, `"rtf"` and `"mark"` | `{"type":"clipboard","ok":true,"seq"}`; formatting past the same limits is dropped and the text still goes |
| `{"cmd":"clipboardImage","seq":S,"offset":O}` | `{"type":"clipboardImage","ok":true,"seq","total","offset","data"}`: 512 KB of the clipboard's picture as PNG, base64; `ok:false` once the clipboard has moved on from `S` |
| `{"cmd":"clipboardImage","offset":O,"total":T,"data":"…"}`, optionally with `"mark"` | `{"type":"clipboardImage","ok":true,"received"}`, then on the last chunk `"done":true,"seq"`: a PNG put on the clipboard as PNG and CF_DIB |
| `{"cmd":"upload","name":"…","offset":O,"total":T,"data":"…"}` | `{"type":"upload","ok":true,"received"}`, then on the last chunk `"done":true,"path"`: a file written to `Downloads\SolStream` under a cleaned name. A refusal -- too big, no room, a name too long or with no copy left, no folder to write to -- is `ok:false` with `reason` (and `message`) in words the Mac shows; any other failure carries `message` alone. `{"cmd":"upload","abort":1}` deletes one left unfinished |
| `{"cmd":"clipboardFiles","paths":"a\nb"}` | `{"type":"clipboardFiles","ok":true,"seq"}`: received files on the clipboard to paste; only files directly in `Downloads\SolStream` |
| `{"cmd":"wakeInfo"}` | `{"type":"wakeInfo","ok":true,"adapters":[{"mac","broadcast"}]}`: wired and Wi-Fi adapters that are up with a gateway, for Wake-on-LAN |
| `{"cmd":"media","op":"open","cpub":"…","cnonce":"…","display":"\\\\.\\DISPLAY5"}` | `{"type":"media","ok":true,"ver":1,"hpub","hnonce","hcount","hauth","streaming","hport"}` |
| `{"cmd":"media","op":"stats"}` | `{"type":"media","ok":true,"op":"stats","stats":{…}}` |
| `{"cmd":"media","op":"stop"}` | `{"type":"media","ok":true,"op":"stop"}` |
| `{"cmd":"media","op":"retarget","display":"…"}` or `"window":N` | `{"type":"media","ok":bool,"op":"retarget"}` |
| `{"cmd":"media","op":"rate","fps":N}` | `{"type":"media","ok":bool,"op":"rate"}`: at most `N` pictures a second while the Mac shows none of them, or with 0 the session's own rate again. Only for a host whose `open` reply said `rateCap`; an older one answers `unknown op` |
| `{"cmd":"canvas","display":"\\\\.\\DISPLAY7","w":..,"h":..}` | `{"type":"canvas","ok":bool,"w","h","hz"}` |
| `{"cmd":"canvasLook","display":"\\\\.\\DISPLAY7","w":..,"h":..}` | `{"type":"canvasLook","ok":true,"w","h","fullScreen":bool}` |
| `{"cmd":"launch","path":"…","timeoutMs":N}` | `{"type":"window","id":N,"alive":true,…}`, or `{"type":"error","message":…}`, carrying a `reason` when it is one of `"approval"` (an administrator prompt is waiting on the PC), `"declined"` (it was answered No), `"missing"` (the app is not listed, or its file or shortcut target is gone) or `"refused"` (Windows would not start it) |
| `{"cmd":"window","id":N}` | `{"type":"window","id":N,"alive":bool,"minimized":bool,"visible":bool,"x","y","w","h","captionInset"}`; `visible` is false for a window that is hidden but alive, as when an app closes to the notification area |
| `{"cmd":"place","id":N,"x":..,"y":..,"w":..,"h":..}` | `{"type":"placed","ok":bool,"x","y","w","h","minW","minH","maxW","maxH","resizable","border","missed","titleBar","program"}` |
| `{"cmd":"focus","id":N}` | `{"type":"focused","ok":bool,"foreground":bool}` |
| `{"cmd":"lock","id":N,"on":1}` | `{"type":"locked","ok":bool,"on":bool}` |
| `{"cmd":"topmost","id":N,"on":1}` | `{"type":"topmost","ok":bool,"on":bool}` |
| `{"cmd":"quit","id":N,"force":0}` | `{"type":"quit","ok":true,"windows":N}` once the app's windows have been asked to close, `{"type":"quit","ok":true,"forced":true}` with `"force":1`, or `{"type":"quit","ok":false,"reason":"…"}` in words the Mac shows; the window must be one being streamed or one the `windows` list offers |
| `{"cmd":"download","id":N,"offset":O}` | `{"type":"download","ok":true,"id","total","offset","data"}`: 512 KB of a file offered with Send to Mac, base64; the last chunk withdraws the offer. `{"cmd":"download","id":N,"offset":0,"cancel":1}` lets go of it early (`"cancelled":true`); a failure is `ok:false` with `message` |

`auth` may also carry `client` and `session`, which name the Mac and its
connection for a takeover, and `pushes`, the names of the pushes the Mac
understands beyond the first ones.

`takeover` is not in the table: it is not a command on this connection but the
answer to a `busy` line that offers one, sent before any `hello`. See *One Mac
at a time*, below, and `docs/architecture.md` for the line and its proof.

`lock` and `topmost` take `"on":1` or `"on":0`, and read an absent `on` as 1.
Nothing reads a field called `topmost`, so `{"cmd":"topmost","id":N,"topmost":false}`
pins the window instead of releasing it.

`media open` names what to capture with `display` (the capture display, which is
how the Mac asks) or `window`, and may carry `fps` (60 unless told otherwise),
`bitrate` (bits per second, 20 million unless told otherwise), `width` and
`height` (the canvas, each held to 4096), `audio` (`1` or `0`) and `audioSource`
(`"apps"` for the streamed apps' sound alone, which needs Windows build 20348 or
later; anything else, and older Windows, sends the whole PC's). The reply's
`audioSource` says what will be sent: below build 20348 a request for `"apps"`
is answered `"system"`, and the Mac says so beside its sound. For compressed sound it takes `audioCodec` (`"opus"`),
`audioBitrate` and `audioFrameMs`. `videoCodecs` lists the video codecs the Mac
can decode, most wanted first (`"hevc,h264"`); without it the host sends H.264,
and the reply's `videoCodec` names the one chosen. `"udpToChannel":1` says the
Mac sends the stream to the address its channel reached, so the host binds the
UDP socket there. `"resend":1` says the Mac will ask for the parts of a picture
it lost: the host then keeps what it has sent for a second, answers
`"resend":1`, and takes the request (`media/video_resend.h`). Without it nothing
is kept, nothing is sent twice and the reply does not mention it. With neither a display nor a window it still
agrees the keys, but `streaming` is false and `message` says why. The reply says whether capture and encoding really opened
(`streaming`, with a `message` when they did not), names the UDP port in `hport`,
and, when there is sound, says how it will be sent (`audioCodec`, `audioSource`).
It also carries `"scancodes":3`, `"rateCap":1` (`media rate` is taken) and
`appVersion`, this host's version.

`scancodes` says how the host takes keys, each level adding to the one before.
Without it a Mac sends Windows virtual keys. At 1 a key goes by position, as a
set-1 scan code. At 2 a press may carry the character the Mac's layout typed,
which the host types instead. At 3 a letter pressed with ⌘ or ⌃ in Desktop mode
may carry that letter (`a` to `z`, as one UTF-16 unit after the four bytes, with
`0x20` set in the modifiers byte), and the host presses the key that is that
letter on the layout of the window in front. It leaves Shift, Ctrl and Alt
alone, and goes by position when the layout has no such key. A shortcut on a
digit or punctuation goes by position, as does every key in Gaming mode. A Mac
sends nothing above the level the host said. See `keys.h`.

Once the token is proved the agent also pushes lines nobody asked for.
`{"type":"windowsChanged"}` says the set of windows the picker lists has changed,
and the Mac asks for `windows` again, reusing the `apps` list it has. `{"type":"closed","id":N}` says
a window the Mac is managing is gone. `{"type":"occluded","id":N,"by":"…"}` says
something now covers one, and `by` is empty once it is clear, or once the window
is itself minimised or hidden: `window` says which.
`{"type":"cursor","shape":"arrow","reportsHidden":1}` carries the pointer's shape,
or `"hidden"` while an application has taken the cursor off the screen.

Those four go to every Mac. Every push added since goes only to a Mac that
names it in the auth line's `"pushes"`, a space-separated list, because a Mac
reads a push it does not know as the reply to whatever request it is waiting
on, and every reply after it then goes to the wrong request. A Mac on 1.0.4
names none of them and receives none. The ones there are:

| `pushes` name | Push |
|:--|:--|
| `title` | `{"type":"title","id":N,"title":"…"}`: what a streamed window is called, once as it is first held and again when it is renamed, at most once a second |
| `attention` | `{"type":"attention","id":N}`: its taskbar button flashed, at most once every few seconds for each window |
| `openURL` | `{"type":"openURL","url":"…"}`: a web or mail link clicked on the PC, with SolStream as its browser there |
| `fileOffer` | `{"type":"fileOffer","id":N,"name":"…","size":S}`: a file sent with Send to Mac, fetched with `download` |
| `fullScreen` | `{"type":"fullScreen","id":N,"on":bool}`: the app went full screen on the PC, or came out of it |
| `inputBlocked` | `{"type":"inputBlocked","reason":"…","app":"…"}`: the Mac's input can't reach the PC. `reason` is `secureDesktop` (a UAC prompt, Ctrl+Alt+Del or the lock screen), `screenSaver`, or `elevated`, with `app` naming the program in front that runs as administrator. An empty `reason` means input works again. Sent on change, checked about twice a second |
| `windowOpened` | `{"type":"windowOpened","id":N,"parent":P,"pid":…,"owned":bool,"popup":bool,"x","y","w","h","title":"…"}`: the streamed window `P` has another window with it. `owned` is true when `P` owns it, and false when it came to the front just after the Mac's click or key went into `P`. `popup` is true for a menu, a tooltip or a tool window, which the Mac never takes the keyboard for. `x,y,w,h` is its client area, as in `windows`. The host leaves it where it is. When it goes before the Mac has taken it with `place`, `lock` or `topmost`, the host sends `closed` with its id. See `follow.h` for which windows count |
| `displaysChanged` | `{"type":"displaysChanged"}`: a display on the PC moved, changed size, came or went. The Mac asks for `displays` and compares, since `place` is in desktop coordinates. Looked for every three seconds |
| `keyboardElsewhere` | `{"type":"keyboardElsewhere","by":"…"}`: a window that isn't the streamed app's has had the keyboard on the PC for about a second, so typing at the Mac goes there. `by` names its app, or says "another … window" for a window of the streamed app that isn't streamed, and is empty once a streamed window has the keyboard again |
| `resized` | `{"type":"resized","id":N,"w":…,"h":…}`: a streamed window that can't be resized changed its size itself -- "Show details", a sign-in window that became the main one -- to that client area, in pixels. The Mac's window follows, and asks for it with `place`. A Mac that doesn't list it has the window put back at its old size |

`displays[].name` is the `DXGI_OUTPUT_DESC.DeviceName` form (`\\.\DISPLAY1`) —
the same string the media session names, so the capture display
can be selected without the user copying anything by hand. `adapter` is the GDI
adapter description, which is how the Mac tells a virtual display from a real one.

Window `x/y/w/h` describe the **client area** in virtual-desktop coordinates,
not the window frame. That is what gets cropped out of the stream, and it is
what `place` positions: the agent measures the current frame-to-client offset
and compensates, rather than computing it from `AdjustWindowRect`, which does
not account for DPI scaling, custom frames, or DWM's invisible resize borders.

`captionInset` is how many pixels of non-client title bar sit above the client
area. Because the crop *is* the client area, a window reporting 31 there has its
minimise/maximise/close buttons excluded for free. A window reporting 0 draws its
own caption inside the client area — Explorer, Chrome and Discord all do — and
there the buttons share a strip with tabs and the address bar, so cropping them
off would take real UI with them. The Mac leaves those alone and polls `window`
instead, so that closing the application from inside the stream ends the session.
What the application draws there is measured separately: `place` replies with
`titleBar`, the height in pixels of the strip an application draws inside its own
client area (0 for none, or when that cannot be told), and `program`, the
executable that owns the window. With those the Mac can leave the strip out of
the picture when the person chooses, and remembers the choice per program.

`launch` **blocks** until the application shows a window, which can be many
seconds for a cold start. It watches for a window that was not open before,
preferring one belonging to the process it started; if none appears it falls back
to a newly-focused window, because an application that was already running
usually reuses its existing window instead of opening another.
It refuses a path that `apps` did not list, and `timeoutMs` is held between one
and sixty seconds (twenty if absent).

`canvas` points a display at the mode that best fits what the Mac asks for — the
smallest offered mode covering both axes, so a window is never upscaled, falling
back to the largest if nothing covers it, and at that size the lowest refresh
rate of at least 60 Hz (the highest offered when none reaches 60;
`display_mode.h`). The request carries no frame rate and comes before the
stream opens, and the Mac asks for 30 or 60 frames a second, so 60 Hz covers
both without the display being changed between them. It only ever *switches* between modes the driver already offers, which is
immediate. Adding a mode is the expensive operation (a device restart), so the
modes are seeded once, ahead of time, by `display_setup.cpp`: setup runs it, and
so does `SolStream.exe --configure-display`. The older, manual route to the same
thing is `windows/VirtualDisplay/setup-virtual-display.ps1`.

Windows keeps a display's scaling relative to what it recommends for its size,
so a new mode can leave a 200% display at 150%. After `canvas` has switched
the mode -- not when it found it already there -- it puts the scaling back to
200% when Windows allows that at the new size. A size that stops short of it
(1920×1080 stops at about 175%) is left at what it has, and the host window
does not offer Set up over it.

`canvasLook` takes what `canvas` takes, changes nothing, and says what size the
display would become. The Mac asks it when a window has moved to a larger
screen, before it takes the picture down for the change. `fullScreen` says that
a streamed app fills the display by itself, as a game does, and the Mac then
leaves the display alone. It is refused as `canvas` is, with the same answer,
and a host from before it answers `unknown cmd`; the Mac then changes nothing.

The Mac only asks this of a **virtual** display. A physical monitor is somebody's
actual screen and its mode is not ours to change, and the host does not take the
Mac's word for it: it changes only the virtual display it is capturing, and
answers `ok:false` for any other name.

## Pairing

The Mac has to prove it holds this PC's pairing token before the agent answers
anything but `ping` and `status`. The token is sixteen random bytes, shown on the
host application's own window under "Pairing token", and typed into the Mac once.

It never crosses the wire. The host sends a challenge in its `hello`; the Mac
answers `HMAC-SHA256(token, "SolStream agent auth v2" || challenge || cnonce)`,
and the same token is mixed into the input key material of every media session.

The same message that proves the token agrees the keys for the rest of the
connection. The Mac adds an ephemeral P-256 public point (`cpub`) to its proof,
and the host answers with its own (`hpub`) and a `hauth` the Mac checks, which is
the only thing that makes the host prove itself to the Mac. From the next
message on, each message in either direction is one AES-256-GCM record: a
four-byte big-endian length, then an 8-byte SMT/1 header, the ciphertext and a
16-byte tag (`media/channel.h`). The keys come from the ECDH secret and the token
together, so they are forward secret and still authenticated: the host destroys
its ephemeral private key before it builds the reply, and someone who learns the
token later can decrypt nothing they recorded earlier. An installed host
requires the sealed channel: a right proof that does not ask for it
(`channelCrypto` 2 and `cpub`) is answered `ok:false` with `"reason":"seal"`,
not served in the clear. Only the cross-compiled build with no media path,
which is never shipped, accepts one. The Mac asks whenever the host offers it
in its `hello`, and refuses to carry on if the connection would end up in the
clear.

There used to be a whole section here about approving a Sunshine PIN on the
user's behalf: its web UI behind a self-signed certificate, credentials the user
had to create first, DPAPI storage for the password, and a POST to a local
`/api/pin` that skipped its CSRF check because the request carried no Origin.
All of it existed to spare a non-technical user a browser. There is no PIN now.

## Toolchain differences that bite

The cross build uses mingw-w64, your build uses MSVC, and they do not agree.
mingw is the more permissive of the two, so **the Windows build is the source
of truth** — a clean `./build-cross.sh` does not prove MSVC will be happy.
Known divergences, all handled in the source:

- `windows.h` defines `min`/`max` as macros unless `NOMINMAX` is set, which
  turns `std::max(` into `std::(` and makes MSVC emit "illegal token on right
  side of `::`". mingw does not define them at all.
- mingw pulls in `<cstdarg>`/`<cstdlib>` transitively; MSVC does not.
- `SetProcessDpiAwarenessContext` is guarded behind an API level in the MSVC
  SDK, hence the explicit `_WIN32_WINNT 0x0A00`.
- `_wtoi` is a Microsoft extension. Standard `std::wcstol` is used instead.

## Notes for future work

- The process is per-monitor DPI aware (v2). Without that every coordinate
  would be silently rescaled by Windows on any display not at 100%.
- Cloaked windows are filtered out; UWP leaves invisible ghost windows that
  otherwise fill the list.
- Window lifecycle is watched with `SetWinEventHook` (created, shown, hidden,
  destroyed, renamed) and pushed to the Mac as a debounced `windowsChanged`
  nudge, so the picker's list is live rather than a snapshot taken on connect.
  The hook is installed on the message-loop thread, because an out-of-context
  hook delivers its callbacks through the loop of the thread that set it.

## Installing

`scripts/package-windows.ps1` builds the one file that ships,
`SolStreamSetup-X.Y.Z.exe`, which is `SolStreamAgent.exe` under another name.
Run from anywhere but `%ProgramFiles%\SolStream` it shows the setup window, whose
**Install** button (or `--install` on the command line) copies it into place as
`%ProgramFiles%\SolStream\SolStream.exe`. Installation is a step rather than a
copy for one reason:

Windows will not let a program accept connections it has never been asked
about. Normally it asks — the first time a program listens, a dialog appears and
the answer becomes a firewall rule. SolStream starts from a logon task, where
nobody is placed to answer it (on this project the dialog once landed on the
virtual display, which no monitor shows), so Windows decides for itself: it
writes a **Block** rule, and the host silently accepts nothing.

That block cannot be undone by adding permission afterwards. An explicit Block
beats an Allow, so a later "allow this program" rule changes nothing. Measured,
back when SolStream ran Sunshine beside it: with the binaries blocked this way,
ports 47595–47630 were refused from the Mac while 22, 47984 and 47989 stayed
open, and neither a program-scoped nor a port-scoped Allow rule reopened them.

So the installer creates its rules **before** anything listens, three of them,
each naming the program and its ports (TCP 47630, UDP 47631, and UDP 47629 from
the local subnet only) on every profile. Uninstalling removes every rule that points into the install folder,
Windows' own included, rather than leaving a Block to out-rank the next install's
Allow.

## Why a logon task rather than a Windows service

Every other program of this kind installs itself as a service, so the obvious
question is why this does not. The answer is session 0.

A service runs in session 0, which has a phantom 1024x768 display, no window
station and no user desktop. From there this program can see none of the things
it exists to see: `EnumWindows` returns nothing of the user's, the display list
is a fiction, and it has nowhere to put its own window. A service could only
launch the real work into the interactive session and supervise it, which is a
second program and a supervision protocol to maintain for no gain.

Against that, what a service buys is: the host keeps running when nobody is
logged in. But nothing SolStream does is useful then. There is no desktop to
capture, no application windows to place, and the virtual display's contents
would be a logon screen. Streaming a PC that nobody is logged into is not a
feature that was lost.

So: a logon task, running interactively as the logged-on user. It starts when
they log in, which is exactly when there is something to stream.

## The virtual display

SolStream streams a virtual display rather than a real monitor. That is not a
preference:

* a window can be any size, instead of being capped by the monitor's resolution;
* the display's mode can be matched to the Mac exactly, so every pixel is 1:1
  rather than resampled;
* nothing can be dragged over the streamed window by somebody at the PC, because
  nobody is looking at that display.

Without one, SolStream captures a real screen and all three stop being true.

No driver is bundled with this repository. Setup offers to install one, ticked
by default, when the PC has none: the
[Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)
(MIT, user-mode UMDF, signed by SignPath Foundation). It downloads one pinned
release (`kDriverVersion`, in `driver_install.h`), keeps it only if its SHA-256
matches `kPackageSha256` in `driver_install.cpp`, installs it, and creates the
`Root\MttVDD` device `pnputil` never made. The host
window's **Set up** button and `SolStream.exe --install-display-driver` run the
same steps. Uninstalling removes only what that install added.
`installer/README.md` has the whole sequence, and how ownership is recorded.

A driver installed by hand works just as well: start SolStream and it picks
that display, and the media session names it when a Mac connects.

## One Mac at a time

The agent serves one client and refuses the next with a `busy` line naming the
host, rather than leaving it in the accept backlog. There is one capture, one
encoder and one media socket, so two Macs streaming from one PC is not
supportable however the socket is written. What it can do is say so in 8ms
instead of appearing to connect forever.

The refusal is `{"type":"busy","message":"…","virtualDisplay":bool}`: the message
names the host, and `virtualDisplay` says whether it has one, so a second Mac (or
a person diagnosing one) can still tell which PC answered and whether it is set
up. Only a client that has proved the token counts as streaming.

When a token is set, any knock while a session is held is offered a takeover
-- it may be that Mac's own session, left by a network change no FIN reported,
and only its proof can say -- on a thread of its own, at most four at a time. Lines to such a socket never wait on the lock the
live session's sends hold, which a send to a Mac whose network had gone can
keep for up to 30 s. The Mac that holds the session has it back at once when it
is the same connection asking, and otherwise once the session has been silent
for 15 s; `docs/architecture.md` has the two proofs. A knock past the four is
told the PC is busy answering other connections, with no `holder`, so a Mac that
is reconnecting tries again and one connecting fresh says to go back and connect
again.

While the one place is held by a connection that has proved nothing -- a second
Mac at its token sheet, or anything that opened the port and stayed -- a
newcomer gets the same offer, in words that do not say anybody is streaming. One
that proves the token has the place, two seconds after the other got it at the
soonest, unless the other proves the token first. With all four listeners taken
the newcomer is closed without a word instead and tries again. This settles the
accident of a second, unpaired Mac. It does not stop somebody who sets out to
keep the port busy: connections opened faster than the place comes free can
still win it.
