"""A stand-in for the PC, for mac_stream_test.py to run the real Mac app against.

It does on 127.0.0.1 what docs/transport-smt1.md, docs/architecture.md and the
host's README say the host does: greets, checks the token's proof, seals the
channel, answers commands about a pretend desktop with one app on it, and
streams a picture of that desktop, with sound. Written from them and from the
host's own headers (input.h, host_stat.h, audio.h), not from the Mac's code, so
a change that breaks the wire breaks the test.

It is stricter than the real host. Whatever a Mac should never do -- a counter
used twice, an event of the wrong length, a packet nobody's keys open -- ends
the test with a sentence saying so.

One thread and one loop: everything happens inside `run`.
"""

import collections
import fractions
import json
import os
import select
import selectors
import socket
import struct
import time

import av
import numpy
from cryptography.exceptions import InvalidTag

from smt1 import (AUDIO, BYE, CONTROL_PORT, FEEDBACK, FRAME_END, FRAME_START, HOST_STAT, IDR,
                  INPUT, MEDIA_PORT, PING, PONG, RESEND, RESENT, TO_END, VIDEO, Failed,
                  KeyPair, auth_proof, channel_keys, media_keys, takeover_proof)

APP_NAME, APP_PATH = "Stand-in Paint", "C:\\Start Menu\\Stand-in Paint.lnk"
APP_WINDOW = 4242
VIRTUAL, REAL = "\\\\.\\DISPLAY5", "\\\\.\\DISPLAY1"

# The app's window is four areas of these, clockwise from the top left, one
# place further round in every new stream: so a picture left over from the last
# stream cannot pass for one of this. The desktop around it is a colour of its
# own, which a crop that is off by a few pixels lets in.
AREAS = [(200, 30, 90), (30, 150, 70), (40, 80, 200), (230, 180, 40)]
DESKTOP = (0, 200, 220)

FRAGMENT = 1432         # the picture's bytes in one datagram, on a 1500-byte link
STAT_EVERY = 0.1        # "ten times a second"
ACK_AFTER_COPIES = 3    # how often an event has to be repeated before it is acknowledged


def rect(x, y, w, h):
    return {"x": x, "y": y, "w": w, "h": h}


class Desktop:
    """The pretend PC: a real monitor, a virtual display and one app."""

    def __init__(self):
        self.size = (1502, 902)    # no Mac's screen, so the app asks for its own
        self.window = rect(1920 + 100, 80, 640, 480)
        self.launched = False

    @property
    def display(self):
        return rect(1920, 0, *self.size)

    def displays(self):
        return {"type": "displays", "displays": [
            {"name": REAL, "adapter": "Stand-in Graphics", **rect(0, 0, 1920, 1080),
             "primary": True, "captured": False},
            {"name": VIRTUAL, "adapter": "Virtual Display Driver", **self.display,
             "primary": False, "captured": True}]}

    def windows(self):
        listed = [{"id": 77, "pid": 700, "title": "Accounts", "class": "Accounts",
                   **rect(300, 200, 800, 600), "exStyle": 0, "captionInset": 31,
                   "naturalW": 800, "naturalH": 600, "occluded": False}]
        if self.launched:
            listed.append({"id": APP_WINDOW, "pid": 4200, "title": "Untitled - " + APP_NAME,
                           "class": "StandIn", **self.window, "exStyle": 0, "captionInset": 31,
                           "naturalW": self.window["w"], "naturalH": self.window["h"],
                           "occluded": False})
        return {"type": "windows", "windows": listed}

    def draw(self, turn, step):
        """The display's pixels: the window's four areas, and something moving."""
        width, height = self.size
        pixels = numpy.empty((height, width, 3), numpy.uint8)
        pixels[:] = DESKTOP
        x, y = self.window["x"] - self.display["x"], self.window["y"]
        w, h = self.window["w"], self.window["h"]
        middle, centre = y + h // 2, x + w // 2
        for area, (rows, columns) in enumerate([
                (slice(y, middle), slice(x, centre)), (slice(y, middle), slice(centre, x + w)),
                (slice(middle, y + h), slice(centre, x + w)),
                (slice(middle, y + h), slice(x, centre))]):
            pixels[rows, columns] = AREAS[(area + turn) % 4]
        # Noise, so that a picture takes several datagrams, going to and fro
        # in the middle and leaving the rest of every edge clear to measure.
        left = x + w // 3 + (step * 4) % max(1, w // 3 - 64)
        block = pixels[middle - 16:middle + 16, left:left + 64]
        block[:] = numpy.random.randint(0, 256, block.shape, numpy.uint8)
        return pixels


class Channel:
    """One control connection, from the greeting on."""

    def __init__(self, connection):
        self.socket, self.buffer = connection, b""
        self.challenge = os.urandom(32)
        self.waiting_for = "auth"    # or "takeover", or None once authenticated
        self.to_mac = self.from_mac = None
        self.heard = time.monotonic()
        self.commands = collections.Counter()

    def send(self, message):
        data = json.dumps(message).encode()
        if self.to_mac:
            record = self.to_mac.seal(data)
            data = len(record).to_bytes(4, "big") + record
        else:
            data += b"\n"
        try:
            self.socket.sendall(data)
        except ConnectionError:
            pass    # the app has quit; reading the socket says so next

    def messages(self):
        """What has arrived whole, one at a time: the framing may change between."""
        while True:
            if self.from_mac is None:
                if b"\n" not in self.buffer:
                    return
                line, self.buffer = self.buffer.split(b"\n", 1)
            else:
                size = int.from_bytes(self.buffer[:4], "big")
                if len(self.buffer) >= 4 and size > 4 << 20:
                    raise Failed(f"the app stopped sealing the channel: {self.buffer[:60]!r}")
                if len(self.buffer) < 4 or len(self.buffer) < 4 + size:
                    return
                record, self.buffer = self.buffer[4:4 + size], self.buffer[4 + size:]
                try:
                    counter, line = self.from_mac.open(record)
                except InvalidTag:
                    raise Failed("a record on the control channel does not open with its keys")
                if counter != self.from_mac.counter:
                    raise Failed(f"record {counter} came where {self.from_mac.counter} was due")
                self.from_mac.counter += 1
            yield json.loads(line)


class Stream:
    """One media session: what is sent, and what the app has said of it."""

    def __init__(self, turn, to_mac, from_mac, asked):
        self.turn, self.to_mac, self.from_mac, self.asked = turn, to_mac, from_mac, asked
        self.started = time.monotonic()
        self.address = None
        self.counters = set()
        self.encoder = None
        self.frame = 0
        self.next_frame = self.next_sound = self.next_stat = self.started
        self.cap = 0
        self.want_key = True
        self.last_key = 0.0
        self.lose_next = None            # "middle", "end" or "whole", once
        self.lost = None                 # the picture that lost it
        # What a PC from before 2.2.0 does not do: send lost video again.
        self.resends = False
        self.kept = collections.OrderedDict()    # by picture: its bytes, and if it is an IDR
        self.asked_for = []              # each range asked for: picture, start, end
        self.repaired = 0                # pictures the app says it made whole
        self.shown = self.damaged = 0    # the app's last whole picture, its damaged ones
        self.pings = self.feedbacks = self.key_requests = 0
        self.asked_again = False         # a keyframe, since one was lost
        self.last_ping = self.last_heard = None
        self.longest_silence = self.longest_ping_gap = 0.0
        self.input = {}                  # by sequence: kind, body, when, copies, late copies
        self.floor = 1
        self.acknowledged = 0
        self.acknowledged_at = {}
        self.sound = None
        self.sounds = 0
        self.said_goodbye = False

    def micros(self):
        return int((time.monotonic() - self.started) * 1e6)


class StandInHost:
    def __init__(self, token, version):
        self.token, self.version = token, version
        self.desktop = Desktop()
        self.selector = selectors.DefaultSelector()
        self.listener = socket.create_server(("127.0.0.1", CONTROL_PORT))
        self.media = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.media.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
        self.media.bind(("127.0.0.1", MEDIA_PORT))
        self.media.setblocking(False)
        self.selector.register(self.listener, selectors.EVENT_READ)
        self.selector.register(self.media, selectors.EVENT_READ)
        self.channel = None
        self.channels = []          # every one that proved the token
        self.refused = []           # proofs that were wrong
        self.holder = None          # who the auth line said they are: (client, session)
        self.left_behind = False    # the holder's socket has died, and its session stands
        self.takeovers = []
        self.stream = None
        self.streams = []
        self.unknown = []
        self.resends = True         # whether the next stream's lost pieces are sent again
        self.clear_text = b""       # everything that came before the seal

    # ── The loop ─────────────────────────────────────────────────────────────

    def run(self, until, seconds, what, alive=lambda: True):
        """Serve until `until()` holds; failing with `what` when it never does."""
        deadline = time.monotonic() + seconds
        while not until():
            if not alive():
                raise Failed(f"the app was gone before this: {what}. {self.summary()}")
            if time.monotonic() > deadline:
                raise Failed(f"never seen in {seconds} s: {what}. {self.summary()}")
            for key, _ in self.selector.select(self._send_what_is_due()):
                if key.fileobj is self.listener:
                    self._greet(self.listener.accept()[0])
                elif key.fileobj is self.media:
                    self._receive_datagrams()
                else:
                    self._receive_channel()

    def summary(self):
        said = [f"{len(self.channels)} connections authenticated, {len(self.refused)} refused"]
        if self.channel:
            said.append(f"commands on this one: {dict(self.channel.commands)}")
        for stream in self.streams:
            said.append(
                f"stream {stream.turn + 1}: {stream.frame} pictures sent, the app's last whole "
                f"one is {stream.shown}, {stream.damaged} damaged, {stream.key_requests} keyframes "
                f"asked for, {len(stream.asked_for)} lost pieces asked for and {stream.repaired} "
                f"pictures repaired, {stream.pings} pings, {stream.feedbacks} reports, "
                f"{len(stream.input)} input events, acknowledged to {stream.acknowledged}")
        return "; ".join(said) + "."

    def drop_connection(self):
        """What a network change does: the socket dies, and the session stands."""
        self._close_channel()
        self.left_behind, self.stream = True, None

    def go_away(self, seconds):
        """What a network that is gone for a while does: nothing gets through.

        A datagram sent meanwhile is lost. What went over TCP is not, and is
        read when the network is back, as TCP would have sent it again.
        """
        time.sleep(seconds)
        while True:
            try:
                self.media.recvfrom(4096)
            except (BlockingIOError, ConnectionError):
                break
        if self.stream:
            self.stream.last_heard = self.stream.last_ping = None
        # The old connection first: to its end, if the app has given it up,
        # before the one it opened in its place.
        while self.channel and select.select([self.channel.socket], [], [], 0)[0]:
            self._receive_channel()

    def _close_channel(self):
        if self.channel:
            self.selector.unregister(self.channel.socket)
            self.channel.socket.close()
        self.channel = None

    # ── The control channel ──────────────────────────────────────────────────

    def _greet(self, connection):
        if self.channel:
            raise Failed("the app opened a second connection while its first was up")
        connection.settimeout(5)
        self.channel = Channel(connection)
        self.selector.register(connection, selectors.EVENT_READ)
        if self.left_behind:
            self.channel.waiting_for = "takeover"
            self.channel.send({"type": "busy", "message": "stand-in is already streaming to "
                               "another Mac. Disconnect there first.", "virtualDisplay": True,
                               "takeover": 1, "takeoverSession": 1,
                               "challenge": self.channel.challenge.hex()})
        else:
            self._hello()

    def _hello(self):
        self.channel.challenge = os.urandom(32)
        self.channel.waiting_for = "auth"
        self.channel.send({"type": "hello", "version": 2, "host": "stand-in", "needsAuth": True,
                           "challenge": self.channel.challenge.hex(), "channelCrypto": 2})

    def _receive_channel(self):
        channel = self.channel
        try:
            data = channel.socket.recv(1 << 16)
        except ConnectionError:
            data = b""
        if not data:
            self._close_channel()
            # The PC ends the stream with the connection it was opened on.
            self.stream, self.holder = None, None
            return
        if channel.from_mac is None:
            self.clear_text += data
        channel.buffer += data
        channel.heard = time.monotonic()
        for message in channel.messages():
            self._answer(channel, message)

    def _answer(self, channel, message):
        command = message.get("cmd")
        if command == "ping":
            channel.commands[command] += 1
            channel.send({"type": "pong"})
        elif channel.waiting_for == "takeover":
            self._takeover(channel, message)
        elif channel.waiting_for == "auth":
            if command != "auth":
                raise Failed(f"the app sent {command!r} before it had proved the token")
            self._authenticate(channel, message)
        else:
            channel.commands[command] += 1
            answer = getattr(self, "_on_" + str(command), None)
            if answer is None:
                self.unknown.append(command)
                channel.send({"type": "error", "message": "unknown cmd"})
            else:
                channel.send(answer(message))

    def _takeover(self, channel, message):
        if message.get("cmd") != "takeover":
            raise Failed(f"offered its session back, the app said {message.get('cmd')!r}")
        client, session = message.get("client"), message.get("session")
        proof = takeover_proof(self.token, channel.challenge, bytes.fromhex(message["cnonce"]),
                               client, session)
        self.takeovers.append({"proved": proof.hex() == message.get("proof"),
                               "same client": client == self.holder[0],
                               "same session": session is not None and session == self.holder[1]})
        if not all(self.takeovers[-1].values()):
            raise Failed(f"the app did not show the session is its own: {self.takeovers[-1]}")
        self.left_behind = False
        self._hello()

    def _authenticate(self, channel, message):
        cnonce = bytes.fromhex(message.get("cnonce", ""))
        if auth_proof(self.token, channel.challenge, cnonce).hex() != message.get("proof"):
            self.refused.append(message)
            channel.send({"type": "auth", "ok": False, "message": "bad token"})
            return
        if message.get("channelCrypto") != 2 or "cpub" not in message:
            raise Failed("the app proved the token without asking to seal the channel")
        cpub, pair = bytes.fromhex(message["cpub"]), KeyPair()
        to_mac, from_mac, hauth = channel_keys(self.token, channel.challenge, cnonce, cpub,
                                               pair.point, pair.agree(cpub))
        # In the clear, and the last thing that is.
        channel.send({"type": "auth", "ok": True, "channelCrypto": 2, "hpub": pair.point.hex(),
                      "hauth": hauth.hex()})
        if channel.buffer:
            raise Failed(f"the app did not wait for the reply to its proof: {channel.buffer!r}")
        channel.to_mac, channel.from_mac, channel.waiting_for = to_mac, from_mac, None
        self.holder = message.get("client"), message.get("session")
        self.channels.append(channel)
        channel.send(self.desktop.displays())

    # Each command the README lists that a stream needs, by its name.

    def _on_displays(self, message):
        return self.desktop.displays()

    def _on_windows(self, message):
        return self.desktop.windows()

    def _on_apps(self, message):
        return {"type": "apps", "apps": [
            {"name": "Accounts", "path": "C:\\Start Menu\\Accounts.lnk"},
            {"name": APP_NAME, "path": APP_PATH}]}

    def _on_icon(self, message):
        return {"type": "icon", "ok": False, "id": str(message.get("id", message.get("path")))}

    def _on_wakeInfo(self, message):
        return {"type": "wakeInfo", "ok": True, "adapters": []}

    def _on_clipboard(self, message):
        if "text" in message:
            return {"type": "clipboard", "ok": True, "seq": 2}
        if message.get("seq") == 1:
            return {"type": "clipboard", "ok": True, "seq": 1, "unchanged": True}
        return {"type": "clipboard", "ok": True, "seq": 1, "truncated": False, "text": ""}

    def _on_canvas(self, message):
        """One mode is all this display has, so that is what it goes to."""
        if message.get("display") != VIRTUAL:
            raise Failed(f"the app asked to resize {message.get('display')}, a real monitor")
        self.desktop.size = (1280, 800)
        return {"type": "canvas", "ok": True, "w": 1280, "h": 800, "hz": 60}

    def _on_canvasLook(self, message):
        """The one mode it has, which it is at already."""
        if message.get("display") != VIRTUAL:
            raise Failed(f"the app asked to resize {message.get('display')}, a real monitor")
        return {"type": "canvasLook", "ok": True, "w": 1280, "h": 800, "fullScreen": False}

    def _on_launch(self, message):
        if message.get("path") != APP_PATH:
            return {"type": "error", "reason": "missing", "message": "not an app `apps` listed"}
        self.desktop.launched = True
        return self._on_window({"id": APP_WINDOW})

    def _on_window(self, message):
        if message.get("id") != APP_WINDOW:
            return {"type": "window", "id": message.get("id"), "alive": False}
        return {"type": "window", "id": APP_WINDOW, "alive": True, "minimized": False,
                "visible": True, **self.desktop.window, "captionInset": 31}

    def _on_place(self, message):
        display = self.desktop.display
        wanted = rect(*(message[side] for side in "xywh"))
        inside = (wanted["x"] >= display["x"] and wanted["y"] >= display["y"]
                  and wanted["w"] > 0 and wanted["h"] > 0
                  and wanted["x"] + wanted["w"] <= display["x"] + display["w"]
                  and wanted["y"] + wanted["h"] <= display["y"] + display["h"])
        if message.get("id") != APP_WINDOW or not inside:
            raise Failed(f"the app placed a window off its display {display}: {message}")
        self.desktop.window = wanted
        return {"type": "placed", "ok": True, **wanted, "minW": 200, "minH": 150, "maxW": 0,
                "maxH": 0, "resizable": True, "border": 8, "missed": 0, "titleBar": 0,
                "program": "StandIn.exe"}

    def _on_lock(self, message):
        return {"type": "locked", "ok": True, "on": message.get("on", 1) != 0}

    def _on_topmost(self, message):
        return {"type": "topmost", "ok": True, "on": message.get("on", 1) != 0}

    def _on_focus(self, message):
        return {"type": "focused", "ok": True, "foreground": True}

    def _on_media(self, message):
        op = message.get("op")
        if op == "open":
            return self._open_media(message)
        if op == "stop":
            self.stream = None
            return {"type": "media", "ok": True, "op": "stop"}
        if op == "rate" and self.stream:
            print(f"  the app asks for {message.get('fps')} pictures a second", flush=True)
            self.stream.cap = message.get("fps")
            return {"type": "media", "ok": True, "op": "rate"}
        return {"type": "media", "ok": False, "message": "unknown op"}

    def _open_media(self, message):
        cpub, cnonce = bytes.fromhex(message["cpub"]), bytes.fromhex(message["cnonce"])
        pair, hnonce, hcount = KeyPair(), os.urandom(32), len(self.streams) + 41
        to_mac, from_mac, hauth = media_keys(self.token, cpub, pair.point, cnonce, hnonce,
                                             hcount, pair.agree(cpub))
        asked = {k: v for k, v in message.items() if k not in ("cmd", "op", "cpub", "cnonce")}
        self.stream = Stream(len(self.streams), to_mac, from_mac, asked)
        self.streams.append(self.stream)
        reply = {"type": "media", "ok": True, "ver": 1, "hpub": pair.point.hex(),
                 "hnonce": hnonce.hex(), "hcount": str(hcount), "hauth": hauth.hex(),
                 "streaming": True, "videoCodec": "h264", "scancodes": 3, "rateCap": 1,
                 "appVersion": self.version, "hport": MEDIA_PORT}
        if self.resends and asked.get("resend"):
            self.stream.resends = True
            reply["resend"] = 1
        if asked.get("audio", 1):
            opus = asked.get("audioCodec") == "opus"
            self.stream.sound = opus_tone(asked) if opus else pcm_tone()
            reply.update(audioCodec="opus" if opus else "pcm",
                         audioSource=asked.get("audioSource", "system"))
        return reply

    # ── The media path ───────────────────────────────────────────────────────

    def _send(self, plaintext):
        self._send_sealed(self.stream.to_mac.seal(plaintext))

    def _send_sealed(self, datagram):
        try:
            self.media.sendto(datagram, self.stream.address)
        except (BlockingIOError, ConnectionRefusedError):
            pass    # UDP: lost, as it may be on the way

    def _send_what_is_due(self):
        """Send what the clock says, and return how long until the next of it."""
        stream = self.stream
        if stream is None or stream.address is None:
            return 0.05
        now = time.monotonic()
        if now >= stream.next_sound and stream.sound:
            self._send_sound(stream)
        if now >= stream.next_stat:
            self._send_stat(stream)
        if now >= stream.next_frame:
            rate = min(stream.asked.get("fps", 60), 30, stream.cap or 30)
            # On from now and not from when it was due: a runner that stalled
            # is not made to catch up.
            stream.next_frame = max(stream.next_frame + 1 / rate, now)
            self._send_picture(stream)
        due = [stream.next_frame, stream.next_stat] + ([stream.next_sound] if stream.sound else [])
        return max(0.0, min(due) - time.monotonic())

    def _send_stat(self, stream):
        stream.next_stat = time.monotonic() + STAT_EVERY
        self._send(struct.pack(">BBHIQ", HOST_STAT, 0, 0, stream.acknowledged, stream.micros()))

    def _send_sound(self, stream):
        packets, kind, seconds = stream.sound
        stream.next_sound = max(stream.next_sound + seconds, time.monotonic() - 0.1)
        stream.sounds += 1
        self._send(struct.pack(">BBBBIII", AUDIO, 0, 2, kind, stream.sounds,
                               stream.micros() & 0xFFFFFFFF, 48000)
                   + packets[stream.sounds % len(packets)])

    def _send_picture(self, stream):
        if stream.encoder is None:
            stream.encoder = h264_encoder(*self.desktop.size, stream.asked.get("bitrate"))
        pixels = self.desktop.draw(stream.turn, stream.frame)
        # BT.709 by name, which is what the host says of its picture.
        picture = av.VideoFrame.from_ndarray(pixels, format="rgb24").reformat(
            format="yuv420p", src_colorspace="ITU709", dst_colorspace="ITU709")
        picture.pts = stream.frame
        # At most every 200 ms, as the host holds them.
        if stream.want_key and time.monotonic() - stream.last_key > 0.2:
            picture.pict_type = av.video.frame.PictureType.I
            stream.want_key, stream.last_key = False, time.monotonic()
        for packet in stream.encoder.encode(picture):
            stream.frame += 1
            self._send_pieces(stream, bytes(packet), bool(packet.is_keyframe))

    def _pieces(self, stream, picture, data, key, start, end, again=0):
        """Bytes start to end of a picture, as the plaintext of its datagrams."""
        for offset in range(start, end, FRAGMENT):
            piece = data[offset:min(offset + FRAGMENT, end)]
            flags = (again | (FRAME_START if offset == 0 else 0) | (IDR if key else 0)
                     | (FRAME_END if offset + len(piece) == len(data) else 0))
            yield (struct.pack(">BBBBII", VIDEO, flags, 0xF0, 0, picture, offset << 8)
                   + struct.pack(">I", stream.micros() & 0xFFFFFFFF) + piece)

    def _send_pieces(self, stream, data, key):
        # Sealed in order and then lost or put out of it, as on the way: the
        # Mac counts what overtook a piece by the packets' counters.
        pieces = [stream.to_mac.seal(piece)
                  for piece in self._pieces(stream, stream.frame, data, key, 0, len(data))]
        if stream.resends:
            stream.kept[stream.frame] = data, key
            while len(stream.kept) > 30:    # a second of them
                stream.kept.popitem(last=False)
        if stream.lose_next and not key and len(pieces) > 2:
            lose, stream.lose_next, stream.lost = stream.lose_next, None, stream.frame
            if lose == "whole":
                pieces.clear()
            else:
                del pieces[-1 if lose == "end" else len(pieces) // 2]
        elif stream.frame % 10 == 0:
            # UDP keeps no order, and the Mac puts a picture together by offset.
            pieces.reverse()
        for piece in pieces:
            self._send_sealed(piece)

    def _resend(self, stream, body):
        if not stream.resends:
            raise Failed("the app asked for lost video, which this PC never offered to send")
        count = body[1]
        if not 1 <= count <= 32 or len(body) != 4 + 10 * count or body[2:4] != b"\0\0":
            raise Failed(f"a request for lost video is not laid out as documented: {body.hex()}")
        for at in range(4, len(body), 10):
            picture, start, end = (int.from_bytes(body[at + a:at + b], "big")
                                   for a, b in ((0, 4), (4, 7), (7, 10)))
            if start >= end:
                raise Failed(f"a range of lost video ends before it starts: {start} to {end}")
            stream.asked_for.append((picture, start, end))
            if picture in stream.kept:
                data, key = stream.kept[picture]
                if end != TO_END and end > len(data):
                    raise Failed(f"{end} is past the end of picture {picture}, {len(data)} long")
                for piece in self._pieces(stream, picture, data, key, start,
                                          min(end, len(data)), RESENT):
                    self._send(piece)

    def _receive_datagrams(self):
        while True:
            try:
                datagram, address = self.media.recvfrom(4096)
            except (BlockingIOError, ConnectionError):
                return
            self._receive_datagram(datagram, address)

    def _receive_datagram(self, datagram, address):
        for stream in reversed(self.streams):
            try:
                counter, body = stream.from_mac.open(datagram)
                break
            except InvalidTag:
                continue
        else:
            raise Failed(f"a datagram of {len(datagram)} bytes opens with no stream's keys")
        if counter in stream.counters:
            raise Failed(f"the app sealed two datagrams with counter {counter}")
        stream.counters.add(counter)
        if body[0] == BYE:
            stream.said_goodbye = True
        if stream is not self.stream:
            return    # still on its way when its stream ended
        now = time.monotonic()
        if stream.last_heard is not None:
            stream.longest_silence = max(stream.longest_silence, now - stream.last_heard)
        stream.last_heard, stream.address = now, address
        if body[0] == PING:
            if stream.last_ping is not None:
                stream.longest_ping_gap = max(stream.longest_ping_gap, now - stream.last_ping)
            stream.last_ping = now
            stream.pings += 1
            self._send(bytes([PONG]) + body[1:9].ljust(8, b"\0")
                       + stream.micros().to_bytes(8, "big"))
        elif body[0] == FEEDBACK:
            self._feedback(stream, body)
        elif body[0] == RESEND:
            self._resend(stream, body)
        elif body[0] == INPUT:
            self._input(stream, body, now)
        elif body[0] != BYE:
            raise Failed(f"the app sent a packet of type {body[0]:#04x}, which is no type of its")

    def _feedback(self, stream, body):
        if len(body) < 24:
            raise Failed(f"a report of {len(body)} bytes; the host reads twenty-four")
        stream.feedbacks += 1
        stream.shown, stream.damaged, stream.repaired = struct.unpack_from(">I4xI4xI", body, 4)
        if body[1] & 0x01:
            stream.key_requests += 1
            stream.want_key = True
            stream.asked_again |= stream.lost is not None

    def _input(self, stream, body, now):
        at, sequences = 4, []
        for _ in range(body[1]):
            if at + 6 > len(body) or at + 6 + body[at + 5] > len(body):
                raise Failed(f"an input event runs past its datagram: {body.hex()}")
            sequence, kind, length = struct.unpack_from(">IBB", body, at)
            sequences.append(sequence)
            event = stream.input.setdefault(sequence, {
                "kind": kind, "body": body[at + 6:at + 6 + length], "copies": 0, "late": 0})
            if (event["kind"], event["body"]) != (kind, body[at + 6:at + 6 + length]):
                raise Failed(f"input event {sequence} changed between copies")
            event["copies"] += 1
            # A tenth of a second for the acknowledgement to get there.
            if now > stream.acknowledged_at.get(sequence, now) + 0.1:
                event["late"] += 1
            at += 6 + length
        if at != len(body) or sequences != sorted(set(sequences)):
            raise Failed(f"an input datagram is not laid out as input.h has it: {body.hex()}")
        if body[2] & 0x01 and sequences:
            stream.floor = max(stream.floor, sequences[0])
        # Acknowledged only once it has been repeated, as when the first copies
        # are lost: a Mac that sent each event once would never be answered.
        ack = max(stream.acknowledged, stream.floor - 1)
        while stream.input.get(ack + 1, {"copies": 0})["copies"] >= ACK_AFTER_COPIES:
            ack += 1
            stream.acknowledged_at[ack] = now
        if ack != stream.acknowledged:
            stream.acknowledged = ack
            self._send_stat(stream)


# ── What is streamed ─────────────────────────────────────────────────────────

def h264_encoder(width, height, bitrate):
    encoder = av.CodecContext.create("libx264", "w")
    encoder.width, encoder.height, encoder.pix_fmt = width, height, "yuv420p"
    encoder.framerate, encoder.time_base = 30, fractions.Fraction(1, 30)
    encoder.bit_rate = min(bitrate or 4000000, 4000000)
    encoder.gop_size = 1 << 20    # a keyframe when the Mac asks, and no other
    encoder.color_primaries = encoder.color_trc = encoder.colorspace = 1    # BT.709
    encoder.color_range = 1                                                 # 16 to 235
    encoder.thread_count = 1
    # No B-frames, and the parameter sets in front of every keyframe.
    encoder.options = {"preset": "ultrafast", "tune": "zerolatency", "forced-idr": "1",
                       "x264-params": "repeat-headers=1:annexb=1:scenecut=0"}
    return encoder


def tone(seconds):
    """A quiet 480 Hz: whole waves in a second, so it repeats without a click."""
    wave = numpy.sin(numpy.arange(int(48000 * seconds)) * 2 * numpy.pi * 480 / 48000)
    return numpy.repeat((wave * 2000).astype("<i2"), 2)


def pcm_tone():
    samples = tone(1).tobytes()
    return [samples[i:i + 960] for i in range(0, len(samples), 960)], 1, 0.005


def opus_tone(asked):
    milliseconds = asked.get("audioFrameMs", 10)
    encoder = av.CodecContext.create("libopus", "w")
    encoder.sample_rate, encoder.layout, encoder.format = 48000, "stereo", "s16"
    encoder.bit_rate = asked.get("audioBitrate", 128000)
    encoder.options = {"application": "lowdelay", "frame_duration": str(milliseconds)}
    samples, step, packets = tone(1).reshape(1, -1), 48 * milliseconds * 2, []
    for start in range(0, samples.shape[1], step):
        frame = av.AudioFrame.from_ndarray(samples[:, start:start + step], "s16", "stereo")
        frame.sample_rate, frame.pts = 48000, start // 2
        packets += [bytes(packet) for packet in encoder.encode(frame)]
    return packets, 2, milliseconds / 1000
