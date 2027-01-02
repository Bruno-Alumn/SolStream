"""Run the packaged Mac app against a stand-in for the PC and check its stream.

    python mac_stream_test.py --app path/to/SolStream.app

Starts stand_in_host.py's PC on 127.0.0.1 and the app beside it, with the
arguments main.swift keeps for tests, and checks what the app says on the wire
and shows on the screen: the token's proof and the sealed channel, the app
launched and its window placed, the picture (its own screenshot, the right
colour in the right place), its connection dropped once and taken back by name,
the network gone for four seconds and for nine,
lost pieces of pictures asked for again (and, from
an older PC, a keyframe instead), its pointer sent and repeated until it
is acknowledged, its pings, polls and reports, and that it says goodbye and
quits by itself.

The other half of stream_test.py, which plays the Mac to the real host. What
neither shows is the two real ends together: a real PC's encoder and its
timing, a real network, or a person's own screen.

Needs `cryptography` and `av`, and a logged-in Mac. The app keeps its token and
its settings in folders of the test's, leaves the keychain alone, looks for no
update, plays no sound but on GitHub's runners (see TestRun.swift) and, without
--clipboard, leaves the clipboard alone. It needs the host's ports to itself.
"""

import argparse
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import time
import traceback

import av

from smt1 import Failed, check
from stand_in_host import APP_NAME, AREAS, DESKTOP, VIRTUAL, StandInHost

# From the app's start to its screenshot, after which it quits. The steps before
# it take about forty; each waits for what it needs and not for the clock.
SCREENSHOT_AFTER = 54
POINTER = 0.75          # where --test-input puts it, across the picture and down it


def window_in(path):
    """The app's window, cut out of its screenshot: the screen with nothing else on it."""
    shot = next(av.open(str(path)).decode(video=0)).to_ndarray(format="rgba").astype(int)
    opaque = shot[..., 3] > 127
    rows, columns = opaque.any(axis=1).nonzero()[0], opaque.any(axis=0).nonzero()[0]
    if not len(rows):
        raise Failed("the screenshot is empty")
    return shot[rows[0]:rows[-1] + 1, columns[0]:columns[-1] + 1, :3]


def near(pixels, colour, tolerance):
    return (abs(pixels - colour) <= tolerance).all(axis=-1)


def check_screenshot(path, turn, tolerance):
    """The stream's four areas fill the window under its title bar, each in its place."""
    shot = window_in(path)
    height, width, _ = shot.shape
    wanted = [AREAS[(area + turn) % 4] for area in range(4)]
    found = [near(shot, colour, tolerance) for colour in wanted]
    streamed = found[0] | found[1] | found[2] | found[3]
    # Most of a row, or it is a button in the title bar that has the colour.
    rows = (streamed.mean(axis=1) > 0.5).nonzero()[0]
    columns = (streamed.mean(axis=0) > 0.5).nonzero()[0]
    if not len(rows) or not len(columns):
        raise Failed(f"none of the stream's colours is in the app's {width}x{height} window; its "
                     f"middle is {tuple(shot[height // 2, width // 4])}")
    top, bottom, left, right = rows[0], rows[-1] + 1, columns[0], columns[-1] + 1
    print(f"  a window of {width}x{height}, the picture at {left},{top} to {right},{bottom}",
          flush=True)

    def at(across, down):
        return shot[top + int((bottom - top) * down), left + int((right - left) * across)]

    for name, colour, across, down in [
            ("top left", wanted[0], 0.25, 0.25), ("top right", wanted[1], 0.75, 0.25),
            ("bottom right", wanted[2], 0.75, 0.75), ("bottom left", wanted[3], 0.25, 0.75)]:
        seen = tuple(int(v) for v in at(across, down))
        check(near(at(across, down), colour, tolerance),
              f"the {name} of the picture is {colour}: {seen}")
    check(left <= 2 and right >= width - 2 and bottom >= height - 2 and 20 <= top <= 60,
          "the picture fills the window under its title bar")
    # Where one colour gives way to the next is where the crop and the scale put it.
    row, column = top + (bottom - top) // 4, left + (right - left) // 8
    across, down = found[0][row].sum() / (right - left), found[0][:, column].sum() / (bottom - top)
    check(abs(across - 0.5) < 0.01 and abs(down - 0.5) < 0.01,
          f"its areas meet in the middle: {across:.3f} across, {down:.3f} down")
    strays = int(near(shot[top:bottom, left:right], DESKTOP, tolerance).sum())
    check(strays == 0, f"nothing of the PC's desktop around the window is in it: {strays} pixels")


def check_pointer(host, stream):
    moves = [event["body"] for event in stream.input.values() if event["kind"] == 1]
    window, display = host.desktop.window, host.desktop.display
    wanted = [(window[side] - display[side] + window[length] * POINTER) / display[length]
              for side, length in ("xw", "yh")]
    seen = [int.from_bytes(moves[-1][i:i + 2], "big") / 65535 for i in (0, 2)]
    off = max(abs(a - b) * display[length] for a, b, length in zip(seen, wanted, "wh"))
    check(off <= 2, f"the pointer is where it was put, {off:.1f} pixels out")


def app_log():
    """Where the app logs when SOLSTREAM_TOKEN_DIR says it is a test's; see Logger.swift."""
    temporary = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True,
                               text=True, check=True).stdout.strip()
    return pathlib.Path(temporary) / "SolStreamTests" / "SolStream.log"


def test(host, app, screenshot, tolerance):
    began = time.monotonic()
    alive = lambda: app.poll() is None
    step = lambda name: print(f"{name} ({time.monotonic() - began:.0f} s)", flush=True)

    step("Connecting")
    host.run(lambda: host.channels, 30, "the app proving it holds the token", alive)
    first = host.channels[0]
    check(host.token.hex().encode() not in host.clear_text.lower(),
          "it proves the token and never sends it")
    check(not host.refused, "with the first proof it sends")
    host.run(lambda: first.commands["media"], 30, "a request for a stream", alive)
    check(first.from_mac.counter > 1, "the channel is sealed from then on, every record in turn")
    check(first.commands["launch"] == 1 and host.desktop.launched, f"{APP_NAME} is launched")

    step("The first stream")
    stream = host.streams[0]
    print("  asked for:", stream.asked, flush=True)
    check(stream.asked.get("display") == VIRTUAL and stream.asked.get("udpToChannel") == 1,
          "the virtual display is asked for, at the address the channel reached")
    check(first.commands["canvas"] == 1
          and (stream.asked.get("width"), stream.asked.get("height")) == host.desktop.size,
          f"to fit this Mac's screen, and streamed at the size it took: {host.desktop.size}")
    check("h264" in stream.asked.get("videoCodecs", "h264"), "H.264 is among the codecs offered")
    host.run(lambda: stream.shown >= 30, 15, "thirty whole pictures reported", alive)
    check(stream.key_requests, "a keyframe is asked for to start with, and pictures arrive")
    host.run(lambda: first.commands["place"] and first.commands["lock"]
             and first.commands["topmost"], 10, "the window placed, locked and kept in front", alive)
    host.run(lambda: first.commands["ping"] and first.commands["window"], 15,
             "the channel's ping and the window's status poll", alive)
    check(True, "the window is placed and held, its status polled, the channel kept alive")

    step("Lost pieces, from a PC that sends them again")
    check(stream.resends, "the app says it will ask for them")
    behind = lambda: app_log().read_text(errors="replace").count("frames behind")
    for lose in ("middle", "end", "whole"):
        name = "a whole picture" if lose == "whole" else f"the {lose} of a picture"
        # A shared machine's decoder can stand still for half a second, and
        # the app then rightly asks for a keyframe, lost pieces or not: that
        # says nothing of the loss, which is tried again. So is one asked for
        # only once or twice before the keyframe: over this short a way the app
        # asks some four times before it gives up, 40 ms on, unless it stood
        # still.
        for attempt in range(5):
            slow = behind()
            damaged, repaired, stream.lost, stream.asked_again = \
                stream.damaged, stream.repaired, None, False
            stream.lose_next = lose
            host.run(lambda: stream.lost and stream.shown > stream.lost + 5, 10,
                     f"pictures after the loss of one's {lose}", alive)
            requests = [one for one in stream.asked_for if one[0] == stream.lost]
            if not stream.asked_again or (behind() == slow and len(requests) > 2):
                break
            print("  this Mac stood still or fell behind meanwhile; again", flush=True)
            rest = time.monotonic() + 3
            host.run(lambda: time.monotonic() > rest, 5, "a rest", alive)
        asked = [(start, end) for picture, start, end in stream.asked_for
                 if picture == stream.lost]
        check(asked, f"{name} lost is asked for: {asked}")
        check(stream.repaired > repaired and stream.damaged == damaged
              and not stream.asked_again, "and mended, with no keyframe asked for")
    host.resends = False    # the stream it comes back to is an older PC's

    step("The connection dropped")
    dropped = time.monotonic()
    host.drop_connection()
    host.run(lambda: host.takeovers, 15, "its session asked for back", alive)
    check(all(host.takeovers[0].values()), "it names the same client and session, and proves both")
    host.run(lambda: len(host.streams) > 1 and host.stream and host.stream.shown >= 30, 20,
             "pictures again", alive)
    second, stream = host.channels[1], host.stream
    print(f"  after {time.monotonic() - dropped:.1f} s", flush=True)
    host.run(lambda: second.commands["place"] and second.commands["lock"]
             and second.commands["topmost"], 10, "the window placed and held again", alive)
    check(second.commands["launch"] == 0, "the stream is back, the app not launched twice")

    step("The network gone for four seconds")
    host.go_away(4)
    back, shown = time.monotonic(), stream.shown
    host.run(lambda: stream.shown >= shown + 10, 2, "pictures again", alive)
    print(f"  after {time.monotonic() - back:.1f} s", flush=True)
    check(host.stream is stream and host.channel is second,
          "the same stream goes on, over the same connection")

    step("The network gone for nine seconds")
    host.go_away(9)
    back = time.monotonic()
    host.run(lambda: host.stream not in (None, stream) and host.stream.shown >= 10, 5,
             "pictures again", alive)
    print(f"  after {time.monotonic() - back:.1f} s", flush=True)
    stream = host.stream
    check(len(host.channels) == 3 and len(host.streams) == 3,
          "one new connection, already waiting, and one new stream")
    host.run(lambda: host.channel.commands["place"] and host.channel.commands["lock"], 10,
             "the window placed and held again", alive)

    step("A lost piece, from a PC that does not send it again")
    check(not stream.resends and not stream.asked_for, "nothing is asked for that was not offered")
    damaged = stream.damaged
    stream.lose_next = "middle"
    host.run(lambda: stream.asked_again, 10, "a keyframe asked for after the loss", alive)
    host.run(lambda: stream.shown > stream.lost + 10, 10, "pictures after the loss", alive)
    check(stream.damaged > damaged, "it is reported, a keyframe asked for, and pictures go on")

    step("Input")
    host.run(lambda: any(e["kind"] == 1 for e in stream.input.values()), SCREENSHOT_AFTER,
             "the test's pointer", alive)
    host.run(lambda: stream.acknowledged >= max(stream.input), 2,
             "every event repeated until it is acknowledged", alive)
    check_pointer(host, stream)

    step("Quitting")
    host.run(lambda: not alive(), 20, "the app quitting by itself")
    late = {n: event["late"] for n, event in stream.input.items() if event["late"]}
    check(len(host.streams) == 3, f"no stream was started twice: {len(host.streams)}")
    check(not late, f"nothing acknowledged was sent again: {late}")
    check(app.returncode == 0, f"it quits by itself, with code {app.returncode}")
    try:
        host.run(lambda: stream.said_goodbye, 2, "a goodbye")
    except Failed:
        raise Failed("the app quit without telling the PC the stream is over")
    check(True, "and says goodbye")
    # Three seconds of nothing is a Mac the host takes to have gone.
    check(stream.longest_silence < 3 and stream.longest_ping_gap < 5,
          f"it was never quiet for long: {stream.longest_silence:.2f} s at most, "
          f"{stream.longest_ping_gap:.2f} s between pings")
    check(not host.unknown, f"it asked nothing the README does not list: {host.unknown}")

    step("The screenshot")
    check(screenshot.exists(), "it is there")
    check_screenshot(screenshot, stream.turn, tolerance)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True, type=pathlib.Path)
    parser.add_argument("--artifacts", default="mac-stream-test", type=pathlib.Path)
    parser.add_argument("--clipboard", action="store_true",
                        help="share this Mac's clipboard with the stand-in, as the app does")
    parser.add_argument("--tolerance", type=int, default=24,
                        help="how far off a colour may be; 48 on a wide-gamut screen")
    options = parser.parse_args()
    artifacts = options.artifacts.resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    contents = options.app.resolve() / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    screenshot = artifacts / "screenshot.png"
    screenshot.unlink(missing_ok=True)    # an earlier run's cannot pass for this one's

    token = os.urandom(16)
    host = StandInHost(token, info["CFBundleShortVersionString"])
    tokens = tempfile.TemporaryDirectory()
    log = app_log()
    logged_before = log.stat().st_size if log.exists() else 0
    app = subprocess.Popen(
        [str(contents / "MacOS" / info["CFBundleExecutable"]),
         "--host", "127.0.0.1", "--agent-token", token.hex(), "--launch", APP_NAME,
         "--fps", "30", "--bitrate", "4000", "--test-input",
         "--screenshot-after", str(SCREENSHOT_AFTER), "--screenshot-path", str(screenshot),
         # As a property list: "NO" is a string, which is no answer to the app.
         "-SolStream.syncsClipboard", "<true/>" if options.clipboard else "<false/>",
         # No last PC, as the UI tests start it: read before its own settings.
         "-SolStream.lastHost", "", "-SolStream.recentHosts", "()", "-SolStream.lastApp", ""],
        env=dict(os.environ, SOLSTREAM_TOKEN_DIR=tokens.name),
        stdout=open(artifacts / "output.txt", "wb"), stderr=subprocess.STDOUT)
    began, failure = time.monotonic(), None
    try:
        test(host, app, screenshot, options.tolerance)
    except Failed as error:
        failure = str(error)
    except Exception as error:    # a line of what the app sent that makes no sense
        traceback.print_exc()
        failure = f"{type(error).__name__}: {error}"
    finally:
        if app.poll() is None:
            app.kill()
            app.wait()
        tokens.cleanup()
    said = log.read_bytes()[logged_before:].decode(errors="replace") if log.exists() else ""
    (artifacts / "app-log.txt").write_text(said)
    if not failure:
        try:
            check(said.count("the host sends Opus") == 3, "its log has the sound of all three streams")
        except Failed as error:
            failure = str(error)
    print(f"  {time.monotonic() - began:.0f} s; {host.summary()}", flush=True)
    if failure:
        print(f"FAILED: {failure}", flush=True)
        for kept in ("output.txt", "app-log.txt"):
            print(f"── {kept}")
            print((artifacts / kept).read_text(errors="replace")[-12000:])
        return 1
    print("The Mac app streamed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
