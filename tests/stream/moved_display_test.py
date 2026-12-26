"""Move SolStream's virtual display about the PC's desktop during a stream.

    python moved_display_test.py --host-exe path\\to\\SolStreamAgent.exe

What Windows does by itself when a monitor beside it is turned off, or comes
back. The Mac should be told, find the same display elsewhere in the list, and
place its window there; the picture and the pointer should go on as before, all
in one stream. Then the display is made larger, as for a window that the Mac has
moved to a larger screen. Needs the display driver set up, and what stream_test.py needs;
display_test.ps1 runs it.
"""

import argparse
import ctypes
import ctypes.wintypes
import pathlib
import socket
import subprocess
import sys
import tempfile
import time

from smt1 import CONTROL_PORT, Failed, check
from stream_test import (CSC, TARGET_COLOUR, Control, DevMode, Stream, close_to, pixel, save_png,
                         target_window)

DM_POSITION, CDS_UPDATEREGISTRY, CDS_NORESET = 0x20, 0x1, 0x10000000
AT = (100, 80)      # Where the window is put, from the display's corner.
SIZE = (640, 480)


def put_display(name, x, y):
    user32 = ctypes.windll.user32
    mode = DevMode()
    mode.size = ctypes.sizeof(DevMode)
    check(user32.EnumDisplaySettingsW(name, -1, ctypes.byref(mode)), "the display's mode is read")
    mode.position[0], mode.position[1] = x, y
    mode.fields = DM_POSITION
    done = user32.ChangeDisplaySettingsExW(name, ctypes.byref(mode), None,
                                           CDS_UPDATEREGISTRY | CDS_NORESET, None)
    done = done or user32.ChangeDisplaySettingsExW(None, None, None, 0, None)
    check(done == 0, f"Windows puts it at {x},{y}")


def told(control, stream, seconds=12):
    """Keep the stream going until the PC says its displays changed."""
    control.socket.settimeout(0.02)
    deadline = time.monotonic() + seconds
    try:
        while time.monotonic() < deadline:
            stream.run(lambda seen=stream.pictures: stream.pictures > seen, 15, "the picture stopped")
            try:
                if control.read().get("type") == "displaysChanged":
                    return True
            except TimeoutError:
                pass
        return False
    finally:
        control.socket.settimeout(20)


def virtual(control):
    displays = control.ask({"cmd": "displays"}, "displays")["displays"]
    print("  displays:", displays, flush=True)
    return next((d for d in displays if d.get("captured")
                 and "virtual" in d.get("adapter", "").lower()), None)


def shown(control, stream, display, window, artifacts, name):
    """Place the window on `display`, and look for it and point at it there."""
    x, y = display["x"] + AT[0], display["y"] + AT[1]
    placed = control.ask({"cmd": "place", "id": window["id"], "x": x, "y": y,
                          "w": SIZE[0], "h": SIZE[1]}, "placed")
    check((placed["x"], placed["y"]) == (x, y), f"the window is placed at {x},{y}")
    control.ask({"cmd": "lock", "on": 1, "id": window["id"]}, "locked")
    # A picture from now on, not the last one from before.
    stream.image, seen = None, []

    def there():
        if stream.image is None:
            return False
        image = stream.image
        seen[:] = pixel(image, (AT[0] + 50) * image.width // display["w"],
                        (AT[1] + 50) * image.height // display["h"])
        return close_to(seen, TARGET_COLOUR)

    try:
        stream.run(there, 15, "the window is not in the picture")
    except Failed as failed:
        if stream.image is not None:
            save_png(stream.image, artifacts / f"{name}.png")
        raise Failed(f"{failed}; what is there: {seen}") from None
    check(True, "and is in the picture where it was")
    stream.move((AT[0] + 50) * 65535 // display["w"], (AT[1] + 50) * 65535 // display["h"])
    stream.settle("the pointer's move was never acknowledged")
    at = ctypes.wintypes.POINT()
    ctypes.windll.user32.GetCursorPos(ctypes.byref(at))
    check(abs(at.x - x - 50) <= 2 and abs(at.y - y - 50) <= 2,
          f"the pointer lands on it: {at.x},{at.y}")


def size(answer):
    return answer.get("w"), answer.get("h")


def enlarged(control, address, window, artifacts):
    """A window moved to a larger screen: asked first what the display would
    become, and then, with the stream closed, made that and streamed again."""
    name = virtual(control)["name"]
    small = control.ask({"cmd": "canvas", "display": name, "w": 1600, "h": 900}, "canvas")
    check(small.get("ok"), f"the display is made small: {size(small)}")
    display = virtual(control)
    check(size(display) == size(small), "and the list says so")
    stream = Stream(control, address, name, fps=30, bitrate=8000000, audio=0)
    try:
        stream.run(lambda: stream.decoded >= 5, 40, "no picture")
        shown(control, stream, display, window, artifacts, "small")
        look = control.ask({"cmd": "canvasLook", "display": name, "w": 2560, "h": 1440}, "canvasLook")
        check(look.get("ok") and look["w"] > small["w"] and look["h"] > small["h"],
              f"it could be larger: {size(look)}")
        check(look.get("fullScreen") is False, "and no app is in full screen on it")
        check(size(virtual(control)) == size(small), "asking changes nothing")
        stream.run(lambda seen=stream.decoded: stream.decoded >= seen + 10, 15, "the picture stopped")
        check(not stream.said_goodbye, "nor ends the stream")
    finally:
        control.ask({"cmd": "media", "op": "stop"}, "media")
    large = control.ask({"cmd": "canvas", "display": name, "w": 2560, "h": 1440}, "canvas")
    check(large.get("ok") and size(large) == size(look), f"it becomes what was said: {size(large)}")
    display = virtual(control)
    check(display and display["name"] == name and size(display) == size(large),
          "the same display is in the list at its new size")
    stream = Stream(control, address, name, fps=30, bitrate=8000000, audio=0,
                    width=large["w"], height=large["h"])
    try:
        stream.run(lambda: stream.decoded >= 5, 40, "no picture at the new size")
        check((stream.image.width, stream.image.height) == size(large), "the picture has the new size")
        shown(control, stream, display, window, artifacts, "large")
    finally:
        control.ask({"cmd": "media", "op": "stop"}, "media")


# An app that stops answering for as long as the file it is given is there.
HANGS = """
using System; using System.Drawing; using System.IO; using System.Threading; using System.Windows.Forms;
class Hangs : Form {
    [STAThread] static void Main(string[] args) {
        var game = new Hangs { Text = "A Game", ClientSize = new Size(500, 300) };
        var timer = new System.Windows.Forms.Timer { Interval = 50 };
        timer.Tick += (s, e) => { while (File.Exists(args[0])) Thread.Sleep(50); };
        game.Shown += (s, e) => timer.Start();
        Application.Run(game);
    }
}
"""


def left_behind(control, first, below, artifacts):
    """The display moves away from under a window that is held on it and does not
    answer: it follows once it does. Asked for elsewhere on the same display, it
    stays where the Mac was last told it is."""
    source, program, hang = (artifacts / name for name in ("hangs.cs", "Hangs.exe", "hang"))
    source.write_text(HANGS)
    subprocess.run([str(CSC), "/nologo", "/target:winexe", f"/out:{program}",
                    "/r:System.Windows.Forms.dll", "/r:System.Drawing.dll", str(source)], check=True)
    process = subprocess.Popen([str(program), str(hang)])

    def game():
        return next((w for w in control.ask({"cmd": "windows"}, "windows")["windows"]
                     if w["title"] == "A Game"), None)

    def where():
        window = game()
        return window and tuple(window[side] for side in "xywh")

    def until(holds, seconds, what):
        deadline = time.monotonic() + seconds
        while not holds() and time.monotonic() < deadline:
            time.sleep(0.2)
        check(holds(), what)

    def place(x, y):
        return control.ask({"cmd": "place", "id": window["id"], "x": x, "y": y,
                            "w": SIZE[0], "h": SIZE[1]}, "placed")

    try:
        until(game, 15, "a window that can stop answering is listed")
        window = game()
        x, y = first["x"] + AT[0], first["y"] + AT[1]
        placed = place(x, y)
        check(placed.get("ok"), f"it is placed on the display: {placed}")
        check(control.ask({"cmd": "lock", "on": 1, "id": window["id"]}, "locked").get("ok"), "and held")
        hang.touch()
        time.sleep(1)
        check(place(x + 40, y).get("ok") is False, "not answering, it is not moved")
        hang.unlink()
        time.sleep(3)
        check(where() == (x, y, *SIZE), f"and stays where it was: {where()}")

        hang.touch()
        time.sleep(1)
        put_display(first["name"], 0, below)
        until(lambda: (virtual(control)["x"], virtual(control)["y"]) == (0, below), 12,
              "the display is moved from under it")
        x, y = AT[0], below + AT[1]
        check(place(x, y).get("ok") is False, "not answering, it is not moved")
        hang.unlink()
        until(lambda: where() == (x, y, *SIZE), 10, "and goes to where the display is, once it answers")
        time.sleep(2)
        check(where() == (x, y, *SIZE), f"and stays there: {where()}")
    finally:
        process.kill()
        put_display(first["name"], first["x"], first["y"])
    until(lambda: (virtual(control)["x"], virtual(control)["y"]) == (first["x"], first["y"]), 12,
          "the display is back")


class ColourInfo(ctypes.Structure):
    """DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO, and in its first five members the
    header of every such question."""
    _fields_ = [("type", ctypes.c_int), ("size", ctypes.c_uint), ("adapter", ctypes.c_uint * 2),
                ("id", ctypes.c_uint), ("flags", ctypes.c_uint), ("encoding", ctypes.c_uint),
                ("bits", ctypes.c_uint)]


def colour_target(name):
    """The adapter and target of the display called `name`, as Windows' display
    configuration has them."""
    user32 = ctypes.windll.user32
    paths, modes = ctypes.c_uint(), ctypes.c_uint()
    user32.GetDisplayConfigBufferSizes(2, ctypes.byref(paths), ctypes.byref(modes))
    path, mode = (ctypes.c_uint * 18 * paths.value)(), (ctypes.c_byte * 64 * modes.value)()
    check(user32.QueryDisplayConfig(2, ctypes.byref(paths), path, ctypes.byref(modes), mode, None) == 0,
          "the display configuration is read")
    for one in path[:paths.value]:
        source = (ctypes.c_uint * 21)(1, 84, one[0], one[1], one[2])
        if (user32.DisplayConfigGetDeviceInfo(source) == 0
                and bytes(source)[20:].decode("utf-16-le").split("\0")[0] == name):
            return (ctypes.c_uint * 2)(one[5], one[6]), one[7]
    raise Failed(f"{name} is not in the display configuration")


def high_colour(name):
    """HDR turned on for the display while the host runs is turned off again."""
    user32 = ctypes.windll.user32
    adapter, target = colour_target(name)

    def info():
        colour = ColourInfo(9, ctypes.sizeof(ColourInfo), adapter, target)
        result = user32.DisplayConfigGetDeviceInfo(ctypes.byref(colour))
        return colour.flags if result == 0 else None

    print("  advanced colour:", info(), flush=True)
    if not (info() or 0) & 1:
        print("  skipped: Windows offers no HDR on it here", flush=True)
        return
    for time_round in ("once", "and again"):
        state = (ctypes.c_uint * 6)(10, 24, adapter[0], adapter[1], target, 1)
        check(user32.DisplayConfigSetDeviceInfo(state) == 0, f"HDR is turned on, {time_round}")
        check(info() & 2, "Windows says it is on")
        deadline = time.monotonic() + 12
        while info() & 2 and time.monotonic() < deadline:
            time.sleep(0.3)
        check(not info() & 2, "and the host turns it off")
        time.sleep(4)


def test(address, token, artifacts):
    control = Control(address, token)
    check(control.authenticate(pushes="title displaysChanged").get("ok"), "pairs")
    display = virtual(control)
    check(display, "SolStream's display is the one captured")
    time.sleep(4)  # The host's look at the displays as they are.
    deadline = time.monotonic() + 20
    while (window := target_window(control)) is None:
        check(time.monotonic() < deadline, "the test window is listed")
        time.sleep(0.5)

    stream = Stream(control, address, display["name"], fps=30, bitrate=8000000, audio=0)
    first = display
    try:
        stream.run(lambda: stream.decoded >= 5, 40, "no picture")
        shown(control, stream, display, window, artifacts, "before")
        below = max(d["y"] + d["h"] for d in control.ask({"cmd": "displays"}, "displays")["displays"]
                    if d["name"] != first["name"])
        for x, y, name in ((0, below, "moved"), (first["x"], first["y"], "back")):
            put_display(first["name"], x, y)
            check(told(control, stream), "the Mac is told")
            display = virtual(control)
            check(display and display["name"] == first["name"]
                  and (display["w"], display["h"]) == (first["w"], first["h"])
                  and (display["x"], display["y"]) == (x, y),
                  "the list has the same display, where it is now")
            shown(control, stream, display, window, artifacts, name)
            check(not stream.said_goodbye, "in the same stream")
    finally:
        control.ask({"cmd": "media", "op": "stop"}, "media")
    print("Moved from under a window that does not answer", flush=True)
    # Off every display for that long, as a Mac never leaves it, a window held
    # there loses what it has drawn.
    control.ask({"cmd": "lock", "on": 0, "id": window["id"]}, "locked")
    left_behind(control, first, below, artifacts)
    print("HDR", flush=True)
    high_colour(first["name"])
    print("Made larger", flush=True)
    enlarged(control, address, window, artifacts)
    control.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host-exe", required=True)
    options = parser.parse_args()
    # Per monitor: the pointer is asked for in the display's own pixels.
    ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
    artifacts = pathlib.Path(tempfile.mkdtemp())
    token = subprocess.run([options.host_exe, "--print-token"], capture_output=True,
                           text=True, check=True).stdout.strip()
    host = subprocess.Popen([options.host_exe, "--headless", "--listen-all"],
                            stdout=open(artifacts / "host.txt", "wb"), stderr=subprocess.STDOUT)
    target = subprocess.Popen([sys.executable,
                               str(pathlib.Path(__file__).resolve().parent / "target.py"),
                               str(artifacts / "keys.txt")])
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
        test("127.0.0.1", token, artifacts)
        check(host.poll() is None, "the host is still running")
    except Failed as error:
        failure = str(error)
    finally:
        target.kill()
        host.kill()
        host.wait()
    if failure:
        print(f"FAILED: {failure}", flush=True)
        print((artifacts / "host.txt").read_text(errors="replace")[-12000:])
        return 1
    print("The stream went along.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
