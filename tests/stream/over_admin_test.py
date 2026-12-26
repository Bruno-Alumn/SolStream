"""Whether a key let go of over a window that runs as administrator comes up.

    python over_admin_test.py --host-exe path\\to\\SolStreamAgent.exe

Windows drops what a program sends to a window of a higher integrity, and says
it was sent: the key stays down. The host should let go of it again once such a
window is no longer in front. Run as administrator, so that this program's own
window is one, with the host and the window it streams started below it. On port
47630, which must be free, with what stream_test.py needs.
"""

import argparse
import contextlib
import ctypes
import pathlib
import socket
import subprocess
import sys
import tempfile
import time
import tkinter
from ctypes import wintypes

from smt1 import CONTROL_PORT, Failed, check
from stream_test import Control, Stream, target_window

user, kernel, security = (ctypes.WinDLL(name, use_last_error=True)
                          for name in ("user32", "kernel32", "advapi32"))
CTRL_SCAN, LEFT_CTRL = 0x1D, 0xA2


class Startup(ctypes.Structure):
    """STARTUPINFOW."""
    _fields_ = [("size", wintypes.DWORD), ("reserved", wintypes.LPWSTR),
                ("desktop", wintypes.LPWSTR), ("title", wintypes.LPWSTR),
                ("numbers", wintypes.DWORD * 8), ("show", wintypes.WORD), ("more", wintypes.WORD),
                ("handles", ctypes.c_void_p * 4)]


class Process(ctypes.Structure):
    """PROCESS_INFORMATION."""
    _fields_ = [("process", wintypes.HANDLE), ("thread", wintypes.HANDLE),
                ("pid", wintypes.DWORD), ("tid", wintypes.DWORD)]


class Label(ctypes.Structure):
    """TOKEN_MANDATORY_LABEL."""
    _fields_ = [("sid", ctypes.c_void_p), ("attributes", wintypes.DWORD)]


def made(result, what):
    if not result:
        raise Failed(f"{what}: error {ctypes.get_last_error()}")


def ordinary_token():
    """This account's token, as a program not run as administrator has it."""
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    security.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.c_void_p]
    security.DuplicateTokenEx.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.c_void_p,
                                          ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    security.ConvertStringSidToSidW.argtypes = [wintypes.LPCWSTR, ctypes.c_void_p]
    security.SetTokenInformation.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p,
                                             wintypes.DWORD]
    own, token, sid = wintypes.HANDLE(), wintypes.HANDLE(), ctypes.c_void_p()
    made(security.OpenProcessToken(kernel.GetCurrentProcess(), 0xF01FF, ctypes.byref(own)),
         "this program's token")
    made(security.DuplicateTokenEx(own, 0xF01FF, None, 2, 1, ctypes.byref(token)), "a copy of it")
    made(security.ConvertStringSidToSidW("S-1-16-8192", ctypes.byref(sid)), "medium integrity")
    label = Label(sid, 0x20)
    made(security.SetTokenInformation(token, 25, ctypes.byref(label), ctypes.sizeof(label) + 12),
         "medium integrity for it")
    return token


def start(token, *command):
    security.CreateProcessWithTokenW.argtypes = [
        wintypes.HANDLE, wintypes.DWORD, wintypes.LPCWSTR, ctypes.c_void_p, wintypes.DWORD,
        ctypes.c_void_p, wintypes.LPCWSTR, ctypes.c_void_p, ctypes.c_void_p]
    startup, process = Startup(), Process()
    startup.size = ctypes.sizeof(startup)
    line = ctypes.create_unicode_buffer(subprocess.list2cmdline(command))
    # CREATE_NO_WINDOW, or a console of its own would be what is in front.
    made(security.CreateProcessWithTokenW(token, 0, None, line, 0x08000000, None, None,
                                          ctypes.byref(startup), ctypes.byref(process)),
         f"starting {command[0]}")
    return process


def ctrl_is_down():
    return bool(user.GetAsyncKeyState(LEFT_CTRL) & 0x8000)


@contextlib.contextmanager
def administrators_window(stream):
    """In front, for as long as this lasts."""
    window = tkinter.Tk()
    try:
        window.title("Runs as administrator")
        window.geometry("300x200+600+90")
        window.attributes("-topmost", True)
        window.update()
        user.GetParent.restype = user.GetForegroundWindow.restype = ctypes.c_void_p
        user.SetForegroundWindow.argtypes = [ctypes.c_void_p]
        handle = user.GetParent(window.winfo_id())
        # Windows gives the front to a program that had input last: F24.
        user.keybd_event(0x87, 0, 0, 0)
        user.keybd_event(0x87, 0, 2, 0)

        def front():
            user.SetForegroundWindow(handle)
            window.focus_force()
            window.update()
            return user.GetForegroundWindow() == handle

        stream.run(front, 10, "the administrator's window never came in front")
        yield window
    finally:
        window.destroy()


def button_is_down():
    return bool(user.GetAsyncKeyState(1) & 0x8000)


def wait(stream, seconds, shown=None):
    until = time.monotonic() + seconds
    stream.run(lambda: (shown and shown.update()) or time.monotonic() > until, seconds + 5, "")


def in_front(window):
    return user.GetForegroundWindow() == user.GetParent(window.winfo_id())


def pointer_over(window):
    return window.winfo_rootx() + 150, window.winfo_rooty() + 100


def move_to(stream, display, x, y):
    stream.move(round((x - display["x"]) * 65535 / display["w"]),
                round((y - display["y"]) * 65535 / display["h"]))


def test(token):
    control = Control("127.0.0.1", token)
    check(control.authenticate().get("ok"), "pairs")
    displays = control.ask({"cmd": "displays"}, "displays")["displays"]
    display = next((d for d in displays if d.get("primary")), displays[0])
    deadline = time.monotonic() + 20
    while (window := target_window(control)) is None:
        if time.monotonic() > deadline:
            raise Failed("the test window is not in the host's list")
        time.sleep(0.5)
    stream = Stream(control, "127.0.0.1", display["name"], fps=30, bitrate=8000000, audio=0)
    stream.run(lambda: stream.pictures > 0, 40, "no picture arrived")
    control.ask({"cmd": "focus", "id": window["id"]}, "focused")

    def ctrl(down):
        stream.input(8, bytes([0, CTRL_SCAN, down, 2 * down]))
        stream.settle("Ctrl was never acknowledged")

    try:
        ctrl(1)
        stream.run(ctrl_is_down, 5, "Ctrl never went down")
        with administrators_window(stream) as shown:
            ctrl(0)
            wait(stream, 1.5, shown)
            check(ctrl_is_down(), "Windows drops the release there, and Ctrl stays down")
            # Pressed again in vain, as anybody would.
            ctrl(1)
            ctrl(0)
        stream.run(lambda: not ctrl_is_down(), 5, "Ctrl stayed down")
        check(True, "the host lets go of it once that window is gone")
        # Pressed and let go of over it, Ctrl never went down: down afterwards,
        # it is held by a hand at the PC.
        with administrators_window(stream) as shown:
            ctrl(1)
            check(not ctrl_is_down(), "nor does Windows let it go down there")
            ctrl(0)
            wait(stream, 1.5, shown)
        user.keybd_event(0x11, CTRL_SCAN, 0, 0)
        wait(stream, 1.5)
        check(ctrl_is_down(), "one held at the PC itself stays down")
        user.keybd_event(0x11, CTRL_SCAN, 2, 0)
        # Such a window under the pointer, with another in front.
        with administrators_window(stream) as shown:
            inside = pointer_over(shown)
            user.SetForegroundWindow(int(window["id"]))
            wait(stream, 0.5, shown)
            check(not in_front(shown), "the streamed window is in front again")
            move_to(stream, display, 200, 200)
            stream.button(1)
            stream.settle("the button was never acknowledged")
            check(button_is_down(), "the button goes down in the streamed window")
            move_to(stream, display, *inside)
            stream.button(0)
            stream.settle("the button's release was never acknowledged")
            wait(stream, 0.3, shown)
            print(f"  the button is {'down' if button_is_down() else 'up'} after a release over it",
                  flush=True)
        stream.run(lambda: not button_is_down(), 5, "the button stayed down")
        check(True, "and it is up once that window is gone")
    finally:
        user.keybd_event(0x11, CTRL_SCAN, 2, 0)
        user.mouse_event(4, 0, 0, 0, 0)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host-exe", required=True)
    exe = str(pathlib.Path(parser.parse_args().host_exe).resolve())
    here = pathlib.Path(__file__).resolve().parent
    pairing = subprocess.run([exe, "--print-token"], capture_output=True, text=True,
                             check=True).stdout.strip()
    started = []
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        try:
            token = ordinary_token()
            started.append(start(token, exe, "--headless", "--listen-all"))
            started.append(start(token, sys.executable, str(here / "target.py"),
                                 str(pathlib.Path(folder) / "keys.txt")))
            deadline = time.monotonic() + 60
            while True:
                try:
                    socket.create_connection(("127.0.0.1", CONTROL_PORT), timeout=2).close()
                    break
                except OSError as error:
                    if time.monotonic() > deadline:
                        raise Failed("the host is not listening") from error
                    time.sleep(0.5)
            time.sleep(1)
            test(pairing)
        except Failed as error:
            print(f"FAILED: {error}", flush=True)
            log = pathlib.Path.home() / "AppData/Local/SolStream/solstream.log"
            if log.exists():
                print(log.read_text(errors="replace")[-6000:])
            return 1
        finally:
            kernel.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
            for process in started:
                kernel.TerminateProcess(process.process, 1)
            time.sleep(1)
    print("It came up.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
