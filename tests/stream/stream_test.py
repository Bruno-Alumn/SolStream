"""Stream from a real SolStream host and check what arrives.

    python stream_test.py --host-exe path\\to\\SolStreamAgent.exe

Runs on a Windows desktop: starts the host, connects as a Mac does, and checks
the token, the encrypted channel, that a paired Mac gets past a connection that
proves nothing and has its own session back at once after a network change, the
picture (decoded, and the right colour in
the right place), the keys and the click that go back, the clipboard, a file
sent over, that the PC is kept awake, that quitting a web app leaves the
browser, that a second stream opens after the first, in packets that fit a Tailscale-sized link, that what is lost on the way
is sent again to a client that asks and to no other, that the picture keeps
coming while every core is busy with something else, and that the host says it
encodes in software and has no sound device, which is so of CI's runner and not
of most PCs. Written from docs/transport-smt1.md and the host's README rather than
from either program's code, so a change that breaks the wire breaks this.

Needs `cryptography` and `av`. It uses the account's own SolStream token and
clipboard, so run it on a machine kept for tests, with no other host running.
"""

import argparse
import base64
import contextlib
import ctypes
import json
import os
import pathlib
import random
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib

import av

from smt1 import (BYE, CONTROL_PORT, FEEDBACK, HOST_STAT, INPUT, PING, PONG, RESEND,
                  RESENT, TO_END, VIDEO, Failed, KeyPair, auth_proof, channel_keys, check,
                  media_keys, takeover_proof)

LOOPBACK_MTU = 4294967295  # what Windows gives it
TARGET_COLOUR = (0xC8, 0x1E, 0x5A)


class Closed(Failed):
    """The host closed the control connection."""


# ── The control channel ──────────────────────────────────────────────────────

class Control:
    def __init__(self, address, token):
        self.token = bytes.fromhex(token)
        self.socket = socket.create_connection((address, CONTROL_PORT), timeout=20)
        self.buffer = b""
        self.to_host = self.from_host = None
        self.covered = []
        self.hello = self.read()

    def close(self):
        self.socket.close()

    def _need(self, enough):
        while not enough():
            data = self.socket.recv(65536)
            if not data:
                raise Closed("the host closed the control connection")
            self.buffer += data

    def read(self):
        if self.from_host is None:
            self._need(lambda: b"\n" in self.buffer)
            line, self.buffer = self.buffer.split(b"\n", 1)
            return json.loads(line)
        self._need(lambda: len(self.buffer) >= 4)
        size = int.from_bytes(self.buffer[:4], "big")
        self._need(lambda: len(self.buffer) >= 4 + size)
        record, self.buffer = self.buffer[4:4 + size], self.buffer[4 + size:]
        counter, plaintext = self.from_host.open(record)
        if counter != self.from_host.counter:
            raise Failed(f"record {counter} arrived where {self.from_host.counter} was due")
        self.from_host.counter += 1
        return json.loads(plaintext)

    def send(self, message):
        data = json.dumps(message).encode()
        if self.to_host is None:
            self.socket.sendall(data + b"\n")
        else:
            record = self.to_host.seal(data)
            self.socket.sendall(len(record).to_bytes(4, "big") + record)

    def ask(self, message, reply):
        """Send a command and return its reply, passing over what the host pushes."""
        self.send(message)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            answer = self.read()
            if answer.get("type") == "occluded":
                self.covered.append(answer["by"])
            if answer.get("type") in (reply, "error"):
                return answer
        raise Failed(f"no {reply} reply to {message.get('cmd')}")

    def take_over(self, client, session=None):
        """Answer the takeover a `busy` line offered; returns what the host says."""
        cnonce = os.urandom(32)
        proof = takeover_proof(self.token, bytes.fromhex(self.hello["challenge"]), cnonce,
                               client, session)
        self.send({"cmd": "takeover", "client": client, "cnonce": cnonce.hex(),
                   "proof": proof.hex(), **({"session": session} if session else {})})
        self.hello = self.read()
        return self.hello

    def authenticate(self, token=None, **who):
        token = self.token if token is None else token
        challenge, cnonce = bytes.fromhex(self.hello["challenge"]), os.urandom(32)
        proof, pair = auth_proof(token, challenge, cnonce), KeyPair()
        answer = self.ask({"cmd": "auth", "proof": proof.hex(), "cnonce": cnonce.hex(),
                           "channelCrypto": 2, "cpub": pair.point.hex(), **who}, "auth")
        if not answer.get("ok"):
            return answer
        hpub = bytes.fromhex(answer["hpub"])
        from_host, to_host, hauth = channel_keys(token, challenge, cnonce, pair.point, hpub,
                                                 pair.agree(hpub))
        check(hauth.hex() == answer["hauth"], "the host proves it holds the token too")
        self.from_host, self.to_host = from_host, to_host
        return answer


# ── The stream ───────────────────────────────────────────────────────────────

class Stream:
    def __init__(self, control, address, display, **options):
        pair, cnonce = KeyPair(), os.urandom(32)
        answer = control.ask({"cmd": "media", "op": "open", "cpub": pair.point.hex(),
                              "cnonce": cnonce.hex(), "display": display,
                              "udpToChannel": 1, **options}, "media")
        print("  media open:", {k: v for k, v in answer.items()
                                if k not in ("hpub", "hnonce", "hauth")}, flush=True)
        check(answer.get("ok") and answer.get("streaming") is True, "the stream opens")
        self.answer = answer
        hpub, hnonce = bytes.fromhex(answer["hpub"]), bytes.fromhex(answer["hnonce"])
        self.from_host, self.to_host, hauth = media_keys(
            control.token, pair.point, hpub, cnonce, hnonce, int(answer["hcount"]),
            pair.agree(hpub))
        check(hauth.hex() == answer["hauth"], "both ends derive the same media keys")
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)
        self.socket.connect((address, answer["hport"]))
        self.socket.settimeout(0.05)
        self.decoder = av.CodecContext.create(answer.get("videoCodec", "h264"), "r")
        self.parts, self.pictures, self.decoded, self.image = {}, 0, 0, None
        self.first_is_key = None
        self.pongs, self.acknowledged, self.sequence, self.largest = 0, 0, 0, 0
        self.said_goodbye = False
        self.conditions, self.lettings_go = 0, 0
        self.mute = False   # as if nothing sent arrived, while all of the host's does
        self.last_ping = 0.0
        self.last_frame = 0
        self.pending = []
        self.counters, self.resent = set(), 0

    def _packet(self, plaintext):
        self.socket.send(self.to_host.seal(plaintext))

    def ask_again(self, ranges):
        """Ask for bytes of video again: (frame, start, end) for each."""
        for some in (ranges[i:i + 32] for i in range(0, len(ranges), 32)):
            self._packet(bytes([RESEND, len(some), 0, 0]) + b"".join(
                frame.to_bytes(4, "big") + start.to_bytes(3, "big") + end.to_bytes(3, "big")
                for frame, start, end in some))

    def _wants_key(self):
        return self.pictures == 0

    def _between(self, now):
        """Whatever else is due, on every pass of `run`."""

    def _video(self, body, counter):
        flags, frame, offset = body[1], int.from_bytes(body[4:8], "big"), \
            int.from_bytes(body[8:11], "big")
        held = self.parts.setdefault(frame, {"parts": {}, "end": None, "flags": flags})
        held["parts"][offset] = body[16:]
        if flags & 0x04:
            held["end"] = offset + len(body) - 16
        if held["end"] is None or sum(map(len, held["parts"].values())) != held["end"]:
            return
        data = b"".join(part for _, part in sorted(held["parts"].items()))
        del self.parts[frame]
        self.pictures += 1
        self.last_frame = max(self.last_frame, frame)
        if self.first_is_key is None:
            self.first_is_key = bool(flags & 0x08)
        for image in self.decoder.decode(av.Packet(data)):
            self.decoded += 1
            self.image = image

    def run(self, until, seconds, what):
        """Receive until `until()` holds; failing with `what` when it never does."""
        deadline = time.monotonic() + seconds
        while not until():
            now = time.monotonic()
            if now > deadline:
                raise Failed(f"{what} (after {seconds} s: {self.pictures} pictures, "
                             f"{self.decoded} decoded, {len(self.parts)} incomplete, "
                             f"{self.pongs} pongs, input acknowledged to {self.acknowledged})")
            if not self.mute and now - self.last_ping > 0.1:
                self.last_ping = now
                self._packet(bytes([PING]) + struct.pack(">Q", int(now * 1e6)))
                want_key = 0x01 if self._wants_key() else 0
                self._packet(bytes([FEEDBACK, want_key, 0, 0])
                             + struct.pack(">IIII", self.last_frame, 0, 0, 0))
                self._repeat_input()
            self._between(now)
            try:
                datagram = self.socket.recv(2048)
            except (TimeoutError, ConnectionResetError):
                continue
            self.largest = max(self.largest, len(datagram))
            counter, body = self.from_host.open(datagram)
            if counter in self.counters:
                raise Failed(f"packet counter {counter} was used twice, and with it a nonce")
            self.counters.add(counter)
            if body[0] == VIDEO:
                self.resent += bool(body[1] & RESENT)
                self._video(body, counter)
            elif body[0] == PONG:
                self.pongs += 1
            elif body[0] == HOST_STAT:
                self.conditions = body[1]
                self.lettings_go = int.from_bytes(body[2:4], "big")
                self.acknowledged = int.from_bytes(body[4:8], "big")
                self.pending = [e for e in self.pending if e[0] > self.acknowledged]
            elif body[0] == BYE:
                self.said_goodbye = True

    # Input: sequence, kind, length, body; repeated until acknowledged.

    def _repeat_input(self):
        if self.pending:
            self._packet(bytes([INPUT, len(self.pending), 0, 0])
                         + b"".join(event for _, event in self.pending))

    def input(self, kind, body):
        self.sequence += 1
        self.pending.append((self.sequence,
                             struct.pack(">IBB", self.sequence, kind, len(body)) + body))

    def move(self, x, y):
        self.input(1, struct.pack(">HH", x, y))

    def button(self, down):
        self.input(3, bytes([1, down]))

    def key(self, scan, modifiers=0, character=""):
        self.input(8, struct.pack(">HBB", scan, 1, modifiers) + character.encode("utf-16-be"))
        self.input(8, struct.pack(">HBB", scan, 0, modifiers))

    def chord(self, scan, letter=""):
        """Ctrl and a key: by its position, or by the letter it is on the Mac."""
        control, modifiers = 0x1D, 0x02 | (0x20 if letter else 0)
        self.input(8, struct.pack(">HBB", control, 1, 0x02))
        self.key(scan, modifiers, letter)
        self.input(8, struct.pack(">HBB", control, 0, 0))

    def settle(self, what):
        self.run(lambda: self.acknowledged >= self.sequence, 10, what)


class LossyStream(Stream):
    """A client on a bad link that asks for what it lost, and decodes in order.

    One video datagram in ten never reaches it, and one in five of those sent
    again; always some of the first keyframe, and one whole picture.
    """

    def __init__(self, *where, **options):
        super().__init__(*where, resend=1, **options)
        self.socket.settimeout(0.005)
        self.dice = random.Random(1)
        self.due = None              # the next frame to decode
        self.newest, self.newest_at = 0, 0.0
        self.whole = {}              # complete, and waiting for an earlier one
        self.keys, self.lost = 0, {}
        self.asked, self.asked_at = set(), 0.0

    def _wants_key(self):
        return False    # the host sends one to whoever first speaks to it

    def _video(self, body, counter):
        flags, frame, offset = body[1], int.from_bytes(body[4:8], "big"), \
            int.from_bytes(body[8:11], "big")
        if self.due is None:
            if not flags & 0x08:
                return
            self.due = self.first = frame
        if flags & RESENT:
            if not any(f == frame and start <= offset and offset + len(body) - 16 <= end
                       for f, start, end in self.asked):
                raise Failed(f"bytes {offset} on of picture {frame} came again unasked")
            if (frame, offset) in self.lost:
                before, was = self.lost[frame, offset]
                if counter <= before:
                    raise Failed(f"sent again under counter {counter}, after {before}")
                if (body[1] & ~RESENT, body[2:]) != (was[1], was[2:]):
                    raise Failed(f"bytes {offset} on of picture {frame} changed when sent again")
        self.newest, self.newest_at = max(self.newest, frame), time.monotonic()
        if flags & RESENT:
            lose = self.dice.random() < 0.2
        else:
            lose = (self.dice.random() < 0.1 or frame == self.first + 5
                    or frame == self.first and (offset == 0 or bool(flags & 0x04)))
        if lose:
            if not flags & RESENT:
                self.lost[frame, offset] = (counter, body)
            return
        if frame < self.due or frame in self.whole:
            return
        held = self.parts.setdefault(frame, {"parts": {}, "end": None, "key": False})
        held["parts"][offset] = body[16:]
        held["key"] |= bool(flags & 0x08)
        if flags & 0x04:
            held["end"] = offset + len(body) - 16
        if self._missing(frame):
            return
        self.whole[frame] = self.parts.pop(frame)
        while self.due in self.whole:
            ready = self.whole.pop(self.due)
            self.keys += ready["key"]
            self.last_frame = self.due
            self.due += 1
            self.pictures += 1
            data = b"".join(part for _, part in sorted(ready["parts"].items()))
            for image in self.decoder.decode(av.Packet(data)):
                self.decoded += 1
                self.image = image

    def _missing(self, frame):
        """The bytes of a picture that are not here: (frame, start, end) for each gap."""
        held, gaps, at = self.parts.get(frame, {"parts": {}, "end": None}), [], 0
        for offset, part in sorted(held["parts"].items()):
            if offset > at:
                gaps.append((frame, at, offset))
            at = max(at, offset + len(part))
        if held["end"] is None:
            gaps.append((frame, at, TO_END))
        return gaps

    def _between(self, now):
        # The last picture may still be on its way; the ones before it are not.
        if self.due is None or now - self.asked_at < 0.03:
            return
        self.asked_at = now
        last = self.newest + (now - self.newest_at > 0.01)
        gaps = [gap for frame in range(self.due, last) if frame not in self.whole
                for gap in self._missing(frame)]
        self.asked.update(gaps)
        self.ask_again(gaps)


# ── The test ─────────────────────────────────────────────────────────────────

def target_window(control):
    for window in control.ask({"cmd": "windows"}, "windows")["windows"]:
        if window["title"].startswith("SolStreamTest"):
            return window
    return None


def pixel(image, x, y):
    # BT.709 by name: the decoder assumes BT.601 otherwise, and reds shift.
    rgb = image.to_ndarray(format="rgb24", src_colorspace="ITU709", dst_colorspace="ITU709")
    return tuple(int(v) for v in rgb[y][x])


def save_png(image, path):
    """The picture as a file, for whoever looks into a failure."""
    rows = image.to_ndarray(format="rgb24", src_colorspace="ITU709", dst_colorspace="ITU709")

    def chunk(kind, body):
        return (struct.pack(">I", len(body)) + kind + body
                + struct.pack(">I", zlib.crc32(kind + body)))

    # Each row after a zero, for "not filtered".
    pixels = b"".join(b"\0" + row.tobytes() for row in rows)
    path.write_bytes(b"\x89PNG\r\n\x1a\n"
                     + chunk(b"IHDR", struct.pack(">IIBBBBB", image.width, image.height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def close_to(colour, wanted, tolerance=12):
    return all(abs(a - b) <= tolerance for a, b in zip(colour, wanted))


def loopback_mtu(size):
    """Set the loopback interface's MTU; False without administrator rights."""
    return subprocess.run(["netsh", "interface", "ipv4", "set", "subinterface",
                           "Loopback Pseudo-Interface 1", f"mtu={size}", "store=active"],
                          capture_output=True).returncode == 0


def awake_requests():
    """`powercfg /requests`, which needs administrator rights."""
    done = subprocess.run(["powercfg", "/requests"], capture_output=True, text=True)
    return done.stdout if done.returncode == 0 else None


def place_held(address, token):
    """The one place held by a connection that proves nothing, and a paired Mac.

    Returns the Mac's connection and the two names it gave.
    """
    print("The place held by a connection that proves nothing", flush=True)
    mac, mine = os.urandom(16).hex(), os.urandom(16).hex()

    def knock(key=token):
        control = Control(address, key)
        offer = control.hello
        if offer.get("type") != "busy" or offer.get("takeover") != 1:
            raise Failed(f"no takeover was offered: {offer}")
        return control

    idle = Control(address, token)
    check(idle.hello.get("needsAuth") is True, "a connection is greeted, and says nothing more")
    wrong = knock(os.urandom(16).hex())
    try:
        raise Failed(f"a wrong token was answered: {wrong.take_over(mac)}")
    except (Closed, ConnectionError):
        print("  ok: without the token, asking for its place gets nothing", flush=True)
    check(idle.ask({"cmd": "ping"}, "pong").get("type") == "pong", "and leaves it where it is")

    asked = time.monotonic()
    paired = knock()
    check("streaming" not in paired.hello["message"] and paired.hello.get("holder") == "self",
          f"a Mac is told what is in the way: {paired.hello['message']}")
    # With the first proof, as a released Mac asks.
    said = paired.take_over(mac)
    check(said.get("type") == "hello", f"and has the place once it proves the token: {said.get('type')}")
    print(f"  after {time.monotonic() - asked:.1f} s", flush=True)
    check(paired.authenticate(client=mac, session=mine).get("ok") is True, "and is let in")
    idle.close()
    paired.close()

    # The other way about: the connection in the place proves the token while
    # another Mac is being offered it. A place still being cleared is asked for.
    first = Control(address, token)
    if first.hello.get("type") == "busy":
        said = first.take_over(mac, mine)
        if said.get("type") != "hello":
            raise Failed(f"the place never came free: {said}")
    second = knock()
    check(first.authenticate(client=mac, session=mine).get("ok") is True,
          "one that proves the token meanwhile is let in")
    said = second.take_over(os.urandom(16).hex())
    check(said.get("type") == "busy" and said.get("holder") == "other",
          "and keeps the place from the Mac that asked for it")
    second.close()
    check(first.ask({"cmd": "ping"}, "pong").get("type") == "pong", "its session goes on")
    return first, mac, mine


def network_change(address, token, old, mac, mine):
    """A Mac's session, left behind by a socket nobody closed, and taken back.

    Every knock comes while the old session is live and heard from, so a host
    that waited for it to go quiet would let none of them in.
    """
    print("Coming back after a network change", flush=True)
    second_copy = os.urandom(16).hex()
    # Past a tick of the clock the host tells the two sockets' order by.
    time.sleep(0.1)

    def knock(what, wanted, *asking, key=token):
        control = Control(address, key)
        offer = control.hello
        if offer.get("type") != "busy" or offer.get("takeover") != 1 \
                or offer.get("takeoverSession") != 1:
            raise Failed(f"no takeover was offered: {offer}")
        said = control.take_over(*asking)
        check(wanted(said), f"{what}: {said.get('type')}, holder {said.get('holder')}")
        return control

    waits = lambda said: said.get("type") == "busy" and said.get("holder") == "self"
    knock("a second copy of the app on that Mac is told to wait", waits, mac, second_copy).close()
    knock("so is one that does not name its connection", waits, mac).close()
    knock("another Mac is told it is another's",
          lambda said: said.get("type") == "busy" and said.get("holder") == "other",
          os.urandom(16).hex(), mine).close()
    knock("without the token, the right names get nothing",
          lambda said: said.get("type") == "busy" and "holder" not in said,
          mac, mine, key=os.urandom(16).hex()).close()
    check(old.ask({"cmd": "ping"}, "pong").get("type") == "pong", "the session goes on meanwhile")

    asked = time.monotonic()
    control = knock("the connection that held it has it back at once",
                    lambda said: said.get("type") == "hello", mac, mine)
    print(f"  after {time.monotonic() - asked:.1f} s", flush=True)
    old.close()
    check(control.authenticate(client=mac, session=mine).get("ok") is True, "and is let in")
    return control


def picker_icons(control, window):
    """The icons a picker full of rows asks for: their shape, and what they cost.

    Every other command waits behind them, on the host's one command thread."""
    print("Icons", flush=True)
    apps = control.ask({"cmd": "apps"}, "apps")["apps"][:40]
    took, given = [], 0
    for ask in [{"id": window["id"]}] + [{"path": app["path"]} for app in apps]:
        began = time.monotonic()
        icon = control.ask({"cmd": "icon", **ask}, "icon")
        took.append(time.monotonic() - began)
        if not icon.get("ok"):
            continue
        given += 1
        size = len(base64.b64decode(icon["bgra"]))
        if (icon["w"], icon["h"], size) != (64, 64, 64 * 64 * 4):
            raise Failed(f"an icon of {icon['w']}x{icon['h']} in {size} bytes for {ask}")
    print(f"  {given} of {len(took)} icons, {sum(took) * 1000 / len(took):.0f} ms each, "
          f"{max(took) * 1000:.0f} ms at most", flush=True)
    check(given > len(took) // 2, "the picker's icons come, 64 pixels square")
    check(sum(took) < 10, "and soon enough")


def busy_pc(control, address, display, target):
    """The picture keeps coming while every core has more than it can do.

    This client and the window being streamed are put ahead of that work, so
    that it is the host's own share of the PC that is measured.
    """
    print("A busy PC", flush=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.OpenProcess.restype = kernel.GetCurrentProcess.restype = ctypes.c_void_p
    kernel.SetPriorityClass.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    kernel.CloseHandle.argtypes = [ctypes.c_void_p]
    normal, high = 0x20, 0x80
    window = kernel.OpenProcess(0x0200, False, target.pid)
    busy, seconds = [], 6
    try:
        check(kernel.SetPriorityClass(window, high)
              and kernel.SetPriorityClass(kernel.GetCurrentProcess(), high),
              "the test itself is ahead of the work")
        stream = Stream(control, address, display["name"], fps=30, bitrate=8000000, audio=0)
        stream.run(lambda: stream.decoded >= 30, 40, "30 pictures never arrived")
        for _ in range(2 * os.cpu_count()):
            busy.append(subprocess.Popen([sys.executable, "-c", "while True: pass"],
                                         creationflags=normal))
        settled = time.monotonic() + 2
        stream.run(lambda: time.monotonic() > settled, 30, "the stream stopped")
        seen, end = stream.pictures, time.monotonic() + seconds
        stream.run(lambda: time.monotonic() > end, 30, "the stream stopped")
        rate = (stream.pictures - seen) / seconds
        # 30 here with the host's picture threads ahead of the work, 1 to 9
        # with them level with it.
        check(rate >= 20, f"with {len(busy)} busy processes on {os.cpu_count()} cores the "
                          f"picture keeps up: {rate:.1f} of 30 fps")
    finally:
        for process in busy:
            process.kill()
        kernel.SetPriorityClass(window, normal)
        kernel.SetPriorityClass(kernel.GetCurrentProcess(), normal)
        kernel.CloseHandle(window)
        control.ask({"cmd": "media", "op": "stop"}, "media")


def minimised(control, window):
    """A streamed window minimised on the PC is covered by nothing."""
    print("Minimised", flush=True)
    show, this = ctypes.windll.user32.ShowWindow, {"id": window["id"]}
    check(control.ask({"cmd": "lock", "on": 1, **this}, "locked").get("ok"),
          "the host takes charge of the window")

    def watched(seconds):
        """What the window's replies say of it over that long, the last of them."""
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            status = control.ask({"cmd": "window", **this}, "window")
            time.sleep(0.1)
        return status

    try:
        watched(2)
        print("  covered by, before:", control.covered, flush=True)
        control.covered.clear()
        show(window["id"], 6)  # SW_MINIMIZE
        check(watched(3).get("minimized") is True, "its status says it is minimised")
        check(not any(control.covered), f"and nothing is said to be in front: {control.covered}")
        show(window["id"], 9)  # SW_RESTORE
        check(watched(2).get("minimized") is False, "and that it is back")
    finally:
        control.ask({"cmd": "lock", "on": 0, **this}, "locked")

    # Minimised between being placed and being held, it has no place of its own
    # to be held at but one off every display.
    try:
        placed = control.ask({"cmd": "place", "x": 90, "y": 110, "w": 640, "h": 480, **this}, "placed")
        wanted = tuple(placed[side] for side in "xywh")
        show(window["id"], 6)
        check(control.ask({"cmd": "lock", "on": 1, **this}, "locked").get("ok"),
              "minimised by the time it is held")
        watched(1)
        show(window["id"], 9)
        watched(2)
        now = target_window(control)
        check(now and tuple(now[side] for side in "xywh") == wanted,
              f"it comes back to where it was placed, {wanted}: {now}")
    finally:
        control.ask({"cmd": "lock", "on": 0, **this}, "locked")


# The C# compiler every Windows has.
CSC = pathlib.Path(os.environ.get("SystemRoot", ""), "Microsoft.NET/Framework64/v4.0.30319/csc.exe")

# One window at most, as a music player or a chat has it, and its title what it
# shows: started again, it brings that window forward and ends.
PLAYER = """
using System; using System.Runtime.InteropServices; using System.Threading; using System.Windows.Forms;
class Player : Form {
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string type, string title);
    [STAThread] static void Main() {
        bool first;
        using (new Mutex(true, "SolStreamTestPlayer", out first)) {
            if (!first) { SetForegroundWindow(FindWindow(null, "One More Song")); return; }
            Application.Run(new Player { Text = "One More Song", Width = 500, Height = 300 });
        }
    }
}
"""

# A window for each time it is started, the second one slow to come.
STUDIO = """
using System; using System.Threading; using System.Windows.Forms;
class Studio : Form {
    [STAThread] static void Main() {
        bool first;
        using (new Mutex(true, "SolStreamTestStudio", out first)) {
            if (!first) { Thread.Sleep(7000); }
            Application.Run(new Studio { Text = "A Scene", Width = 500, Height = 300 });
        }
    }
}
"""


def open_again(control):
    """An app whose title doesn't name it is known by its program, and opened again."""
    print("An app open already", flush=True)
    if not CSC.exists():
        print("  skipped: nothing here to build one with", flush=True)
        return

    @contextlib.contextmanager
    def installed(name, code, folder):
        """The program, with a shortcut in the Start Menu, and a way to open it."""
        link = pathlib.Path(os.environ["APPDATA"], "Microsoft/Windows/Start Menu/Programs",
                            f"SolStream Test {name}.lnk")
        source = pathlib.Path(folder, name + ".cs")
        program = pathlib.Path(folder, f"SolStreamTest{name}.exe")
        source.write_text(code)
        subprocess.run([str(CSC), "/nologo", "/target:winexe", f"/out:{program}",
                        "/r:System.Windows.Forms.dll", str(source)], check=True)
        subprocess.run(["powershell", "-NoProfile", "-Command",
                        "$l = (New-Object -ComObject WScript.Shell).CreateShortcut($env:LINK); "
                        "$l.TargetPath = $env:PROGRAM; $l.Save()"], check=True,
                       env={**os.environ, "LINK": str(link), "PROGRAM": str(program)})
        try:
            def launch():
                began = time.monotonic()
                window = control.ask({"cmd": "launch", "path": str(link)}, "window")
                return window, time.monotonic() - began

            yield link, launch
        finally:
            subprocess.run(["taskkill", "/F", "/IM", program.name], capture_output=True, check=False)
            link.unlink(missing_ok=True)

    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        # Both there before either is opened: the host reads what is installed
        # at most every ten seconds.
        with installed("Player", PLAYER, folder) as (link, launch), \
                installed("Studio", STUDIO, folder) as (_, launch_studio):
            first, took = launch()
            check(first.get("alive"), f"it opens ({took:.1f} s): {first}")
            listed = {w["id"]: w for w in control.ask({"cmd": "windows"}, "windows")["windows"]}
            window = listed.get(first["id"], {})
            check(window.get("title") == "One More Song" and window.get("app") == str(link),
                  f"its window is known for its own: {window}")
            again, took = launch()
            check(again.get("id") == first["id"] and took < 10,
                  f"opened again, in front already, it is that window ({took:.1f} s)")
            first, took = launch_studio()
            check(first.get("alive"), f"one with a window for each start opens ({took:.1f} s)")
            again, took = launch_studio()
            check(again.get("alive") and again.get("id") != first["id"],
                  f"opened again, it is the new window, slow as that is ({took:.1f} s)")


def web_app(control):
    """Quitting a web app closes it, and not the browser that runs it.

    With Edge, which every Windows has: a web app and an ordinary window, as
    two shortcuts would open them, in a profile of this test's own.
    """
    print("Quitting a web app", flush=True)
    edge = pathlib.Path(os.environ.get("ProgramFiles(x86)", ""),
                        "Microsoft/Edge/Application/msedge.exe")
    if not edge.exists():
        print("  skipped: no Edge here", flush=True)
        return
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        def page(name):
            path = pathlib.Path(folder, name + ".html")
            path.write_text(f"<title>{name}</title>{name}")
            return path.as_uri()

        common = [str(edge), f"--user-data-dir={pathlib.Path(folder, 'profile')}",
                  "--no-first-run", "--no-default-browser-check", "--disable-sync"]

        def listed(name):
            return next((w for w in control.ask({"cmd": "windows"}, "windows")["windows"]
                         if name in w["title"]), None)

        def until(ready, what):
            deadline = time.monotonic() + 40
            while not ready():
                if time.monotonic() > deadline:
                    raise Failed(what)
                time.sleep(0.5)

        def process(window):
            pid = ctypes.c_ulong()
            ctypes.windll.user32.GetWindowThreadProcessId(ctypes.c_void_p(window["id"]),
                                                          ctypes.byref(pid))
            return pid.value

        browser = subprocess.Popen(common + [page("SolStreamTabs")])
        try:
            until(lambda: listed("SolStreamTabs"), "Edge's window never appeared")
            subprocess.Popen(common + ["--app=" + page("SolStreamWebApp")])
            until(lambda: listed("SolStreamWebApp"), "the web app's window never appeared")
            tabs, app = listed("SolStreamTabs"), listed("SolStreamWebApp")
            check(process(tabs) == process(app) != 0, "Edge runs both in one process")
            check("app" not in tabs and "app" not in app, "and neither is said to be Edge's own")
            answer = control.ask({"cmd": "quit", "id": app["id"]}, "quit")
            check(answer.get("ok") and answer.get("windows") == 1, f"one window is closed: {answer}")
            until(lambda: not listed("SolStreamWebApp"), "the web app never closed")
            time.sleep(1)
            check(listed("SolStreamTabs") is not None, "and the browser is still there")
        finally:
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(browser.pid)],
                           capture_output=True, check=False)


def copy_here(text, kind=13, holding=lambda: None):
    """Put text on the clipboard as a program on the PC does, or with none, empty it.

    `kind` is the format it is put there as: CF_UNICODETEXT, or the name of one.
    Bytes go there as they are. `holding` is done with the clipboard open."""
    user, kernel = ctypes.WinDLL("user32"), ctypes.WinDLL("kernel32")
    kernel.GlobalAlloc.restype = kernel.GlobalLock.restype = ctypes.c_void_p
    kernel.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
    kernel.GlobalLock.argtypes = kernel.GlobalUnlock.argtypes = [ctypes.c_void_p]
    user.OpenClipboard.argtypes = [ctypes.c_void_p]
    user.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
    user.SetClipboardData.restype = ctypes.c_void_p
    if isinstance(kind, str):
        kind = user.RegisterClipboardFormatW(kind)
    data = text if isinstance(text, bytes) else (text or "").encode("utf-16-le") + b"\0\0"
    memory = kernel.GlobalAlloc(2, len(data))  # GMEM_MOVEABLE
    ctypes.memmove(kernel.GlobalLock(memory), data, len(data))
    kernel.GlobalUnlock(memory)
    for _ in range(50):
        if user.OpenClipboard(None):
            break
        time.sleep(0.02)
    else:
        raise AssertionError("another program holds the clipboard")
    holding()
    user.EmptyClipboard()
    copied = text is None or user.SetClipboardData(kind, memory)
    user.CloseClipboard()
    assert copied, "Windows did not take the copy"


class Copier:
    """Another program that copies, and is closed or hangs; see copier.py."""

    def __enter__(self):
        self.program = subprocess.Popen([sys.executable, str(pathlib.Path(__file__).with_name("copier.py"))],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        return self

    def tell(self, step):
        print(step, file=self.program.stdin, flush=True)
        assert self.program.stdout.readline().strip() == "ok", f"the copying program failed at {step!r}"

    def __exit__(self, *_):
        self.program.kill()
        self.program.wait()


def settled(control):
    """What is on the clipboard, once its number has stopped moving."""
    look = lambda: control.ask({"cmd": "clipboard"}, "clipboard")
    now = look()
    for _ in range(20):
        time.sleep(0.1)
        before, now = now, look()
        if now["seq"] == before["seq"]:
            break
    return now


def closed_or_hung(control):
    """The program that copied something is closed, or does not answer."""
    def look(since=None):
        ask = {"cmd": "clipboard"} if since is None else {"cmd": "clipboard", "seq": since}
        return control.ask(ask, "clipboard")

    words = f"copied by a program {time.time()}"
    with Copier() as program:
        program.tell(f"promise {words}")
        first = settled(control)
        check(first.get("text") == words and "left" not in first, "what a program copies is a copy")
        program.tell("close")
        gone = look(first["seq"])
        check(gone["seq"] != first["seq"] and gone.get("text") == words,
              "closing it moves the clipboard's number and nothing else")
        check(gone.get("left") is True, "and the Mac is told that this is no copy")
        check(look(first["seq"]).get("left") is True, "as often as it asks")
    with Copier() as program:
        program.tell(f"copy {words}")
        again = look(gone["seq"])
        check(again.get("text") == words and "left" not in again, "the same words copied again are one")
        program.tell(f"promise {words} and more")
        program.tell("close")
        check("left" not in look(again["seq"]), "and so are others, whose program was closed at once")

    with Copier() as program:
        before = settled(control)
        program.tell("promise never seen")
        program.tell("hang")
        started = time.monotonic()
        answer = look(before["seq"])
        took = time.monotonic() - started
        check(took < 3, f"a program that hangs with its copy does not hold the Mac up ({took:.1f} s)")
        check(answer.get("ok") is False, "which is told to ask again")
        program.tell("copy after all")
        check(settled(control).get("text") == "after all", "and gets what is copied once it answers")

    # Known to the Mac, and new to the host, as after it was started again.
    with Copier() as program:
        program.tell("promise not looked at")
        number = ctypes.windll.user32.GetClipboardSequenceNumber()
        check(look(number).get("unchanged") is True, "what the Mac has is not sent again")
        program.tell("close")
        check(look(number).get("left") is True, "and is known for it once its program is closed")
    with Copier() as program:
        program.tell("promise not looked at either")
        number = ctypes.windll.user32.GetClipboardSequenceNumber()

        def copy_during(command):
            """Copy on the PC while the host is given something to do with the clipboard."""
            def meanwhile():
                control.send({"cmd": "clipboard", **command})
                time.sleep(0.05)
            copy_here(words, holding=meanwhile)
            answer = control.read()
            while answer.get("type") != "clipboard":
                answer = control.read()
            # Held longer than the host waits, on a slow machine: once more, with
            # the number it gave for what is there.
            if answer.get("unchanged"):
                return look(answer["seq"])
            return answer if answer.get("ok") else control.ask({"cmd": "clipboard", **command}, "clipboard")

        # copy_here fails where the host takes the clipboard from it.
        check(copy_during({"seq": number}).get("text") == words,
              "what is copied while the host waits to look is given")
        # More than once, for a host that comes to it too late to meet the copy.
        for copy in ("from the Mac", "and again", "and a third time"):
            check(copy_during({"text": copy}).get("ok") is True,
                  "and the Mac's own copy waits for one being made")
            check(settled(control).get("text") == copy, "and is there after it")


class DevMode(ctypes.Structure):
    _fields_ = [("device", ctypes.c_wchar * 32), ("versions", ctypes.c_ushort * 2),
                ("size", ctypes.c_ushort), ("extra", ctypes.c_ushort), ("fields", ctypes.c_ulong),
                ("position", ctypes.c_long * 2), ("orientation", ctypes.c_ulong * 2),
                ("printer", ctypes.c_short * 5), ("form", ctypes.c_wchar * 32),
                ("log_pixels", ctypes.c_ushort), ("bits", ctypes.c_ulong),
                ("width", ctypes.c_ulong), ("height", ctypes.c_ulong),
                ("flags", ctypes.c_ulong), ("frequency", ctypes.c_ulong),
                ("rest", ctypes.c_ulong * 8)]


def another_size():
    """Give the primary display another size; what it is now, or None."""
    user32 = ctypes.windll.user32
    mode = DevMode()
    mode.size = ctypes.sizeof(DevMode)
    now = (user32.GetSystemMetrics(0), user32.GetSystemMetrics(1))
    index = 0
    while user32.EnumDisplaySettingsW(None, index, ctypes.byref(mode)):
        index += 1
        if (mode.width, mode.height) != now and mode.width >= 800 and mode.bits == 32 \
                and user32.ChangeDisplaySettingsW(ctypes.byref(mode), 0) == 0:
            return mode.width, mode.height
    return None


# A dialog that can't be resized, and shows its details after a while.
DIALOG = """
using System; using System.Drawing; using System.Windows.Forms;
class Dialog : Form {
    [STAThread] static void Main() {
        var dialog = new Dialog { Text = "Details", FormBorderStyle = FormBorderStyle.FixedSingle,
                                  MaximizeBox = false, ClientSize = new Size(400, 200) };
        var timer = new Timer { Interval = 6000 };
        timer.Tick += (s, e) => { timer.Stop(); dialog.ClientSize = new Size(400, 500); };
        dialog.Shown += (s, e) => timer.Start();
        Application.Run(dialog);
    }
}
"""


def own_size(address, token):
    """A fixed-size window that changes its size: a Mac is told, an older one's is put back."""
    print("A window that changes its own size", flush=True)
    if not CSC.exists():
        print("  skipped: nothing here to build one with", flush=True)
        return
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        source, program = pathlib.Path(folder, "dialog.cs"), pathlib.Path(folder, "Dialog.exe")
        source.write_text(DIALOG)
        subprocess.run([str(CSC), "/nologo", "/target:winexe", f"/out:{program}",
                        "/r:System.Windows.Forms.dll", "/r:System.Drawing.dll", str(source)],
                       check=True)
        for pushes in ("title resized", "title"):
            listed = "resized" in pushes
            control = Control(address, token)
            check(control.authenticate(pushes=pushes).get("ok"), f"pairs, listing {pushes!r}")
            process = subprocess.Popen([str(program)])
            try:
                deadline, window = time.monotonic() + 5, None
                while window is None and time.monotonic() < deadline:
                    window = next((w for w in control.ask({"cmd": "windows"}, "windows")["windows"]
                                   if w["title"] == "Details"), None)
                    time.sleep(0.2)
                check(window, "it is listed")
                place = {"cmd": "place", "id": window["id"], "x": 30, "y": 40, "w": 640, "h": 480}
                placed = control.ask(place, "placed")
                size = (placed["w"], placed["h"])
                check(placed.get("resizable") is False and size == (window["w"], window["h"]),
                      f"placed, it keeps its size: {size}")
                control.ask({"cmd": "lock", "on": 1, "id": window["id"]}, "locked")
                told, deadline = [], time.monotonic() + 9
                control.socket.settimeout(0.5)
                while time.monotonic() < deadline:
                    try:
                        told.append(control.read())
                    except TimeoutError:
                        pass
                control.socket.settimeout(20)
                told = [(p["w"], p["h"]) for p in told if p.get("type") == "resized"]
                now = next(w for w in control.ask({"cmd": "windows"}, "windows")["windows"]
                           if w["id"] == window["id"])
                at = (now["x"], now["y"], now["w"], now["h"])
                if listed:
                    check(len(told) == 1 and told[0][0] == size[0] and told[0][1] > size[1] * 2,
                          f"the Mac is told its new size, once: {told}")
                    check(at == (30, 40, *told[0]), f"it keeps it, where it was put: {at}")
                    placed = control.ask({**place, "w": told[0][0], "h": told[0][1]}, "placed")
                    check((placed["w"], placed["h"]) == told[0], "and placed again it still does")
                else:
                    check(told == [] and at == (30, 40, *size), f"put back, and nothing said: {at}")
            finally:
                process.kill()
                control.close()
            time.sleep(1)


# An app that does not answer from three seconds on, for six, and again three
# seconds after: a game loading.
LOADING = """
using System; using System.Drawing; using System.Threading; using System.Windows.Forms;
class Loading : Form {
    [STAThread] static void Main() {
        var game = new Loading { Text = "A Game", ClientSize = new Size(500, 300) };
        var timer = new System.Windows.Forms.Timer { Interval = 3000 };
        int times = 0;
        timer.Tick += (s, e) => { timer.Stop(); Thread.Sleep(6000); if (++times < 2) timer.Start(); };
        game.Shown += (s, e) => timer.Start();
        Application.Run(game);
    }
}
"""


def slow_to_answer(address, token):
    """A window that does not answer as it is placed goes there once it does."""
    print("A window that does not answer", flush=True)
    if not CSC.exists():
        print("  skipped: nothing here to build one with", flush=True)
        return
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        source, program = pathlib.Path(folder, "loading.cs"), pathlib.Path(folder, "Loading.exe")
        source.write_text(LOADING)
        subprocess.run([str(CSC), "/nologo", "/target:winexe", f"/out:{program}",
                        "/r:System.Windows.Forms.dll", "/r:System.Drawing.dll", str(source)],
                       check=True)
        control = Control(address, token)
        check(control.authenticate().get("ok"), "pairs")
        process = subprocess.Popen([str(program)])

        def game():
            return next((w for w in control.ask({"cmd": "windows"}, "windows")["windows"]
                         if w["title"] == "A Game"), None)

        try:
            deadline, window = time.monotonic() + 10, None
            while window is None and time.monotonic() < deadline:
                window = game()
                time.sleep(0.2)
            check(window, "it is listed")
            time.sleep(3.5)
            place = {"cmd": "place", "id": window["id"], "x": 60, "y": 70, "w": 640, "h": 400}
            placed = control.ask(place, "placed")
            check(placed.get("ok") is False and "try again" in placed.get("message", ""),
                  f"while it does not answer, that is said: {placed}")
            # Until it answers, and not placed again: held, it goes there.
            deadline, locked = time.monotonic() + 15, {}
            while not locked.get("ok") and time.monotonic() < deadline:
                locked = control.ask({"cmd": "lock", "on": 1, "id": window["id"]}, "locked")
            check(locked.get("ok"), f"held once it answers: {locked}")
            deadline, at = time.monotonic() + 5, None
            while at != (60, 70, 640, 400) and time.monotonic() < deadline:
                time.sleep(0.2)
                now = game()
                at = (now["x"], now["y"], now["w"], now["h"])
            check(at == (60, 70, 640, 400), f"and it is where it was asked to be: {at}")
            # Held there, and moved as it stops answering again. The Mac is
            # told no, and goes on showing the place it has it at.
            deadline, placed = time.monotonic() + 8, {"ok": True}
            moves = 0
            while placed.get("ok") and time.monotonic() < deadline:
                was = (60 + moves % 2 * 100, 70, 640, 400)
                moves += 1
                x = 60 + moves % 2 * 100
                placed = control.ask({**place, "x": x}, "placed")
                time.sleep(0.2)
            check(placed.get("ok") is False, f"it stops answering again: {placed}")
            time.sleep(7)
            now = game()
            at = (now["x"], now["y"], now["w"], now["h"])
            check(at == was, f"and it stays where the Mac was last told it is, {was}: {at}")
        finally:
            process.kill()
            control.close()
        time.sleep(1)


TITLED = """
import tkinter
root = tkinter.Tk()
root.title("Loading")
root.geometry("300x200+200+200")
root.mainloop()
"""


def titles(address, token):
    """What a window is called now is told as the stream of it begins.

    Not a rename while it is held: that is heard through the host's window
    loop, and the host here has none.
    """
    print("A window renamed before it is streamed", flush=True)
    process = subprocess.Popen([sys.executable, "-c", TITLED])
    control = Control(address, token)
    try:
        check(control.authenticate(pushes="title").get("ok"), "pairs")
        deadline, window = time.monotonic() + 15, None
        while window is None and time.monotonic() < deadline:
            window = next((w for w in control.ask({"cmd": "windows"}, "windows")["windows"]
                           if w["title"] == "Loading"), None)
            time.sleep(0.2)
        check(window, "it is listed")

        def rename(title):
            check(ctypes.windll.user32.SetWindowTextW(ctypes.c_void_p(window["id"]), title),
                  f"it becomes {title!r}")

        said = []

        def read():
            push = control.read()
            if push.get("type") == "title" and push["id"] == window["id"]:
                said.append(push["title"])
            return push

        def hold(on):
            control.send({"cmd": "lock", "on": on, "id": window["id"]})
            while read().get("type") != "locked":    # a title may come before it
                pass

        def told(title):
            deadline = time.monotonic() + 6
            control.socket.settimeout(0.5)
            while not said and time.monotonic() < deadline:
                try:
                    read()
                except TimeoutError:
                    pass
            control.socket.settimeout(20)
            check(said == [title], f"the Mac is told {title!r}, once: {said}")
            said.clear()

        rename("Report")    # after the list was read, and before it is held
        hold(1)
        told("Report")
        hold(0)
        hold(1)             # told again: what the last stream knew is not this one's
        told("Report")
        hold(0)
        rename("*Report")   # while nothing is held
        hold(1)
        told("*Report")
        hold(0)
    finally:
        process.kill()
        control.close()
    time.sleep(1)


def displays_change(address, token):
    """A Mac is told when the PC's displays change, if it said it understands."""
    print("The displays change", flush=True)
    for pushes in ("title", "title displaysChanged"):
        listed = "displaysChanged" in pushes
        control = Control(address, token)
        check(control.authenticate(pushes=pushes).get("ok"), f"pairs, listing {pushes!r}")
        time.sleep(4)  # A look at them as they are.
        size = another_size()
        try:
            if size is None:
                print("  skipped: this display has one size", flush=True)
                return
            told, deadline = 0, time.monotonic() + 8
            control.socket.settimeout(0.5)
            while time.monotonic() < deadline:
                try:
                    told += control.read().get("type") == "displaysChanged"
                except TimeoutError:
                    pass
            control.socket.settimeout(20)
            check(told == listed, f"told {told} times")
            displays = control.ask({"cmd": "displays"}, "displays")["displays"]
            check(any((d["w"], d["h"]) == size for d in displays),
                  f"and the list it asks for has the new size: {size}")
        finally:
            ctypes.windll.user32.ChangeDisplaySettingsW(None, 0)
            control.close()
        time.sleep(4)


def held_through_silence(stream, log):
    """W held while only the Mac's packets are lost.

    The host keeps it for six seconds, then lets go, and says so once it hears
    the Mac again; after a gap of between five and six, on hearing it.
    """
    w, e = 0x57, 0x45

    def released():
        # tkinter's 2 is a key pressed and 3 one let go of.
        events = [line.split()[0] for line in log.read_text(encoding="utf-8").splitlines()
                  if line.split()[1:2] == [str(w)]]
        return bool(events) and events[-1] == "3"

    def silence(seconds):
        stream.mute = True
        until = time.monotonic() + seconds
        stream.run(lambda: time.monotonic() >= until, seconds + 5, "")

    for gap, held_until in ((8, 5), (5.4, 5.2)):
        before = stream.lettings_go
        stream.input(8, struct.pack(">HBB", 0x11, 1, 0))
        if gap > 7:
            # And the key where R is, held for the E it is on the Mac.
            stream.input(8, struct.pack(">HBB", 0x13, 1, 0) + "e".encode("utf-16-be"))
        stream.settle("W was never acknowledged")
        time.sleep(0.2)
        silence(held_until)
        check(not released(), f"W is still held after {held_until} s of silence")
        silence(gap - held_until)
        if gap > 7:
            check(released(), "and let go of by itself later")
        check(stream.lettings_go == before, "which it does not say before it hears the Mac")
        if gap > 7:
            # Ctrl was held since before the silence, and is not said again.
            stream.key(0x2E, modifiers=0x02)
            seen = len(log.read_text(encoding="utf-8").splitlines())
        stream.mute = False
        stream.run(lambda: stream.lettings_go == before + 1, 3,
                   "the host never said that it let go")
        stream.run(lambda: released(), 3, "W stayed down")
        check(True, f"heard again after {gap} s, it lets go and says so")
        if gap > 7:
            def shortcut():
                return [tuple(line.split()[:2]) for line in
                        log.read_text(encoding="utf-8").splitlines()[seen:]
                        if line.split()[1:2] in (["17"], ["67"])]
            stream.run(lambda: len(shortcut()) >= 4, 3, f"Ctrl-C never came whole: {shortcut()}")
            check(shortcut() == [("2", "17"), ("2", "67"), ("3", "17"), ("3", "67")],
                  "a shortcut pressed in the silence is one")
            # That key again, for a Mac that cannot say what it types by now:
            # R, and its release is not of the E there was.
            for down in (1, 0):
                stream.input(8, struct.pack(">HBB", 0x13, down, 0))
            stream.settle("R was never acknowledged")

            def pressed_again():
                return [tuple(line.split()[:2]) for line in
                        log.read_text(encoding="utf-8").splitlines()[seen:]
                        if line.split()[1:2] in ([str(e)], ["82"])]
            stream.run(lambda: len(pressed_again()) >= 2, 3, f"R never came whole: {pressed_again()}")
            check(pressed_again() == [("2", "82"), ("3", "82")],
                  "a key let go of in the silence is another one after it")
    # Known to be up: a release of its own changes nothing.
    stream.input(8, struct.pack(">HBB", 0x11, 0, 0))
    stream.settle("W's release was never acknowledged")


def test(host_exe, address, token, artifacts, target):
    print("Pairing", flush=True)
    stranger = Control(address, token)
    check(stranger.hello.get("needsAuth") is True, "the host asks for the token")
    refused = stranger.ask({"cmd": "windows"}, "windows")
    check(refused.get("type") == "error", "it lists no windows without it")
    wrong = stranger.authenticate(os.urandom(16))
    check(wrong.get("ok") is False, "it refuses a wrong token")
    # Nobody without the token rolls the log away: it keeps two megabytes.
    for _ in range(200):
        # Its end only once it is refused: whole at once, it is a line like any.
        stranger.socket.sendall(b"x" * 20000)
        answer = stranger.read()
        stranger.socket.sendall(b"\n")
        if answer.get("type") != "error":
            raise Failed(f"a line too long is answered with {answer}")
    stranger.close()
    said = (artifacts / "host.txt").read_text(errors="replace").count("skipping it")
    check(0 < said <= 60, f"200 lines too long are {said} in the log")
    time.sleep(1)

    control = network_change(address, token, *place_held(address, token))
    displays = control.ask({"cmd": "displays"}, "displays")["displays"]
    print("  displays:", displays, flush=True)
    display = next((d for d in displays if d.get("primary")), displays[0])
    deadline = time.monotonic() + 20
    while (window := target_window(control)) is None:
        if time.monotonic() > deadline:
            raise Failed("the test window is not in the host's list")
        time.sleep(0.5)
    print("  window:", window, flush=True)
    picker_icons(control, window)

    print("Picture", flush=True)
    stream = Stream(control, address, display["name"], fps=30, bitrate=8000000,
                    audio=0, videoCodecs="hevc,h264")
    try:
        stream.run(lambda: stream.decoded >= 60, 40, "60 pictures never arrived")
        check(stream.first_is_key, "the first picture is one decoding can start from")
        check(stream.largest <= 1472, "no datagram is larger than an Ethernet packet holds")
        image = stream.image
        x = (window["x"] - display["x"] + 50) * image.width // display["w"]
        y = (window["y"] - display["y"] + 50) * image.height // display["h"]
        save_png(image, artifacts / "stream.png")
        seen = pixel(image, x, y)
        check(close_to(seen, TARGET_COLOUR), f"the window is in the picture: {seen} at {x},{y}")
        check(stream.pongs > 0, "the host answers pings")
        check(stream.conditions == 0x02,
              f"it says it encodes in software, and nothing of sound not asked for: "
              f"{stream.conditions:#04x}")

        requests = awake_requests()
        if requests is None:
            print("  skipped: powercfg needs administrator rights", flush=True)
        else:
            check("SolStream" in requests, "the PC is kept awake while it streams")

        print("Input", flush=True)
        control.ask({"cmd": "focus", "id": window["id"]}, "focused")
        stream.move((window["x"] - display["x"] + 50) * 65535 // display["w"],
                    (window["y"] - display["y"] + 50) * 65535 // display["h"])
        stream.button(1)
        stream.button(0)
        stream.settle("the click was never acknowledged")
        check(stream.answer.get("scancodes", 0) >= 3, "the host takes a shortcut's letter")
        typed = []

        def expect(what, name):
            typed.append(name)
            wanted, title = "SolStreamTest " + " ".join(typed), ""
            stream.settle(f"{what}: never acknowledged")
            deadline = time.monotonic() + 5
            while title != wanted and time.monotonic() < deadline:
                found = target_window(control)
                title = found["title"] if found else ""
                stream.run(lambda: True, 1, "")
                time.sleep(0.05)
            check(title == wanted, f"{what}: {title!r}")

        # Scan codes: A 1E, Q 10, C 2E, F8 42, F9 43, F11 57.
        stream.key(0x1E, character="a")
        expect("a letter", "a")
        stream.key(0x10, character="z")
        expect("a character another key makes here", "z")
        stream.chord(0x2E)
        expect("Ctrl+C by position", "ctrl+c")
        stream.chord(0x10, "a")
        expect("a French Mac's Command-A on a US PC", "ctrl+a")
        stream.key(0x43)
        expect("the PC goes over to a French keyboard", "F9")
        stream.chord(0x1E)
        expect("by position, a US Mac's Command-A is Ctrl+Q there", "ctrl+q")
        stream.chord(0x1E, "a")
        expect("with its letter it is Ctrl+A", "ctrl+a")
        stream.key(0x57)
        expect("the PC goes over to a Russian keyboard", "F11")
        stream.chord(0x2E)
        expect("Ctrl+C by position there", "ctrl+c")
        stream.chord(0x2E, "c")
        expect("Command-C where the layout has no C", "ctrl+c")
        stream.key(0x42)
        expect("and back", "F8")

        print("Held keys, and nothing heard from the Mac", flush=True)
        held_through_silence(stream, artifacts / "keys.txt")

        print("Clipboard and files", flush=True)
        text = f"héllo {time.time()}"
        check(control.ask({"cmd": "clipboard", "text": text}, "clipboard").get("ok"),
              "the clipboard takes text")
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(back.get("text") == text, "and gives the same text back")
        # Whose copy it is: this one's until anything here copies, the same
        # words or not.
        mark = "0123456789abcdef" * 2
        check(back.get("mark") == "", "a copy sent without a mark has none")
        control.ask({"cmd": "clipboard", "text": text, "html": f"<b>{text}</b>", "mark": mark}, "clipboard")
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(back.get("mark") == mark and text in back.get("html", ""),
              "a marked copy gives its mark back beside its formatting")
        copy_here(text)
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(back.get("text") == text and back.get("mark") == "",
              "the same words copied on the PC are not the Mac's")
        closed_or_hung(control)
        data = os.urandom(5000)
        sent = control.ask({"cmd": "upload", "name": "SolStream cafe\u0301 \u1112\u1161\u11ab.bin", "offset": 0,
                            "total": len(data), "data": base64.b64encode(data).decode()},
                           "upload")
        path = pathlib.Path(sent.get("path", ""))
        check(sent.get("done") and path.read_bytes() == data, "a file arrives whole")
        composed = path.stem.startswith("SolStream caf\u00e9 \ud55c")
        path.unlink()
        check(composed, f"under its name as Windows writes it: {path.name!a}")

        def chunk(kind, body):
            return (struct.pack(">I", len(body)) + kind + body
                    + struct.pack(">I", zlib.crc32(kind + body)))

        # 64 by 64, of colours that do not compress.
        png = (b"\x89PNG\r\n\x1a\n"
               + chunk(b"IHDR", struct.pack(">IIBBBBB", 64, 64, 8, 2, 0, 0, 0))
               + chunk(b"IDAT", zlib.compress(b"".join(b"\0" + os.urandom(64 * 3) for _ in range(64))))
               + chunk(b"IEND", b""))
        half = len(png) // 2

        def send_picture(meanwhile=None, **more):
            for offset, part in ((0, png[:half]), (half, png[half:])):
                if offset and callable(meanwhile):
                    meanwhile()
                elif offset and meanwhile:
                    control.ask({"cmd": "clipboard", "text": meanwhile}, "clipboard")
                answer = control.ask({"cmd": "clipboardImage", "offset": offset, "total": len(png),
                                      "data": base64.b64encode(part).decode(), **more}, "clipboardImage")
            return answer

        def bitmap(red):
            return (struct.pack("<IiiHHIIiiII", 40, 64, 64, 1, 32, 0, 0, 0, 0, 0, 0)
                    + bytes((10, 20, red, 0)) * 64 * 64)

        newer = f"copied while the picture came {time.time()}"
        answer = send_picture(meanwhile=newer)
        check(answer.get("done"), "a picture arrives after something newer was copied")
        check(answer.get("seq") == 0, "and the Mac is told it is not there")
        back = control.ask({"cmd": "clipboard", "seq": 0}, "clipboard")
        check(back.get("text") == newer, "which stays, and is given to the Mac")
        for looked_at in (True, False):
            with Copier() as program:
                program.tell("promise copied before the picture")
                if looked_at:
                    settled(control)
                answer = send_picture(meanwhile=lambda: program.tell("close"))
            back = control.ask({"cmd": "clipboard"}, "clipboard")
            check(answer.get("seq") and back.get("image") and not back.get("text"),
                  "a program closed meanwhile has copied nothing newer")
        with Copier() as program:
            program.tell("picture 40")
            settled(control)
            answer = send_picture(meanwhile=lambda: copy_here(bitmap(41), 8))
            check(answer.get("seq") == 0, "another picture copied meanwhile is newer")
        answer = send_picture()
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(answer.get("done") and not back.get("text"),
              "with nothing newer the picture is on the clipboard")
        check(back.get("image") and back.get("mark") == "", "without a mark, having been sent none")
        send_picture(mark=mark)
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(back.get("image") and back.get("mark") == mark, "and with one when it was sent one")
        # The Mac knows a picture it has seen by its length and first chunk.
        def picture():
            seq = control.ask({"cmd": "clipboard"}, "clipboard")["seq"]
            for _ in range(10):  # Until its number settles, or another program lets go of it.
                got = control.ask({"cmd": "clipboardImage", "seq": seq, "offset": 0}, "clipboardImage")
                if got.get("ok"):
                    return seq, (got["total"], got["data"])
                time.sleep(0.2)
                seq = control.ask({"cmd": "clipboard"}, "clipboard")["seq"]
            raise Failed(f"the picture is not given: {got}")

        seen = []
        for copy in (send_picture, send_picture, lambda: copy_here(bitmap(30), 8),
                     lambda: copy_here(bitmap(30), 8), lambda: copy_here(bitmap(31), 8)):
            copy()
            seen.append(picture())
        numbers, marks = zip(*seen)
        check(len(set(numbers)) == 5 and marks[0] == marks[1] and marks[2] == marks[3],
              "the same picture under another number is given the same, byte for byte")
        check(len(set(marks)) == 3, "and another is not")
        copy_here("as files are", kind="SolStream Test")
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(back.get("text") == "" and not back.get("image") and back.get("empty") is False,
              "something copied on the PC that does not cross is not nothing")
        copy_here(None)
        back = control.ask({"cmd": "clipboard"}, "clipboard")
        check(back.get("text") == "" and back.get("empty") is True, "and a clipboard that is emptied is")

        print("Asking for video again without having said so", flush=True)
        check("resend" not in stream.answer, "a Mac that does not ask for it is not offered it")
        for _ in range(20):
            stream.ask_again([(frame, 0, TO_END)
                              for frame in range(max(1, stream.last_frame - 5), stream.last_frame + 1)])
            time.sleep(0.02)
        seen = stream.pictures
        stream.run(lambda: stream.pictures > seen + 10, 10, "the stream stopped")
        stats = control.ask({"cmd": "media", "op": "stats"}, "media")["stats"]
        check(stream.resent == 0 and stats["resent"] == 0 and stats["resendsAsked"] == 0,
              "it is sent nothing twice, whatever it asks")
    finally:
        control.ask({"cmd": "media", "op": "stop"}, "media")

    print("Loss", flush=True)
    lossy = LossyStream(control, address, display["name"], fps=30, bitrate=8000000, audio=0)
    try:
        check(lossy.answer.get("resend") == 1, "the host says it sends lost video again")
        lossy.run(lambda: lossy.pictures >= 150, 60, "lost video never came again")
        stats = control.ask({"cmd": "media", "op": "stats"}, "media")["stats"]
        print(f"  {len(lossy.lost)} datagrams lost, {lossy.resent} sent again;",
              {k: stats[k] for k in ("resendsAsked", "resent", "resentBytes", "resendsRefused",
                                     "idrRequests")}, flush=True)
        # In order, each once, from the first keyframe: `due` counts them.
        check(lossy.due == lossy.first + lossy.pictures, "every picture is whole, and in order")
        check(lossy.keys == 1 and stats["idrRequests"] == 0,
              f"from one keyframe, and none asked for: {lossy.keys}")
        check(len(lossy.lost) >= 10 and lossy.resent >= 10, "though a good deal was lost")
        check(lossy.decoded >= lossy.pictures - 5, f"they decode: {lossy.decoded}")
        seen = pixel(lossy.image, (window["x"] - display["x"] + 50) * lossy.image.width // display["w"],
                     (window["y"] - display["y"] + 50) * lossy.image.height // display["h"])
        check(close_to(seen, TARGET_COLOUR), f"and show what they should: {seen}")
    finally:
        control.ask({"cmd": "media", "op": "stop"}, "media")

    busy_pc(control, address, display, target)

    print("Again", flush=True)
    requests = awake_requests()
    if requests is not None:
        check("SolStream" not in requests, "the PC may sleep again once it stops")
    small = loopback_mtu(1280)
    try:
        second = Stream(control, address, display["name"], fps=60, audio=1)
        second.run(lambda: second.decoded >= 10, 40, "a second stream gave no picture")
    finally:
        loopback_mtu(LOOPBACK_MTU)
    if small:
        check(second.largest == 1280 - 28,
              f"a 1280-byte link gets packets that fill it and fit: {second.largest + 28}")
    else:
        print("  skipped: the MTU needs administrator rights", flush=True)
    check(second.answer.get("videoCodec") == "h264", "a Mac that names no codec gets H.264")
    second.run(lambda: second.pongs > 5, 10, "no pongs")
    # The runner has no sound device; said once it has lasted five seconds.
    second.run(lambda: second.conditions == 0x03, 15, "no word of the missing sound device")
    check(True, "asked for sound, it says the PC has nothing to play it on")
    print("  stats:", control.ask({"cmd": "media", "op": "stats"}, "media").get("stats"))
    control.ask({"cmd": "media", "op": "stop"}, "media")
    minimised(control, window)
    web_app(control)
    open_again(control)
    control.close()
    time.sleep(1)
    own_size(address, token)
    slow_to_answer(address, token)
    titles(address, token)
    displays_change(address, token)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host-exe", required=True)
    parser.add_argument("--artifacts", default=".", type=pathlib.Path)
    options = parser.parse_args()
    options.artifacts.mkdir(parents=True, exist_ok=True)

    token = subprocess.run([options.host_exe, "--print-token"], capture_output=True,
                           text=True, check=True).stdout.strip()
    here = pathlib.Path(__file__).resolve().parent
    # Port 47630 on every address, so the token is asked for as it is of a Mac.
    host = subprocess.Popen([options.host_exe, "--headless", "--listen-all"],
                            stdout=open(options.artifacts / "host.txt", "wb"),
                            stderr=subprocess.STDOUT)
    target = subprocess.Popen([sys.executable, str(here / "target.py"),
                               str(options.artifacts / "keys.txt")])
    failure = None
    try:
        deadline = time.monotonic() + 60
        while True:
            try:
                socket.create_connection(("127.0.0.1", CONTROL_PORT), timeout=2).close()
                break
            except OSError:
                if host.poll() is not None or time.monotonic() > deadline:
                    raise Failed(f"the host is not listening (exit code {host.poll()})")
                time.sleep(0.5)
        time.sleep(1)
        test(options.host_exe, "127.0.0.1", token, options.artifacts, target)
        check(host.poll() is None, "the host is still running")
        # How bursty the pacer was on this machine: how far behind its slot a
        # datagram left at worst, in each five seconds.
        for line in (options.artifacts / "host.txt").read_text(errors="replace").splitlines():
            if "pacer late" in line:
                print("  pacer:", line.split("glass->wire")[1].split(" | audio")[0].strip())
    except Failed as error:
        failure = str(error)
    finally:
        target.kill()
        host.kill()
        host.wait()
    if failure:
        print(f"FAILED: {failure}", flush=True)
        print((options.artifacts / "keys.txt").read_text(errors="replace")[-3000:])
        print((options.artifacts / "host.txt").read_text(errors="replace")[-12000:])
        return 1
    print("Everything arrived.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
