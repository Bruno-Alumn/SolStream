"""Use SolStream's windows as a screen reader does, and check what it finds.

    python access_test.py --exe path\\to\\SolStreamAgent.exe

Runs on a Windows desktop. Opens the setup, uninstall and host windows and,
through UI Automation and through MSAA (IAccessible), checks the text, the
buttons and the tick boxes, ticks one, moves the focus, hears what changes, and
closes each window by pressing its button. Then closes them again while many
threads are asking about them: the program must end by itself, with no error,
and whoever still holds one of its objects must be refused.

It never presses Install or Remove. Run it on a machine kept for tests, with no
other host running: it copies this account's pairing token to the clipboard.
"""

import argparse
import ctypes
import pathlib
import socket
import subprocess
import sys
import threading
import time
from ctypes import wintypes

sys.coinit_flags = 0  # Multithreaded, for events; read as comtypes is imported.

import comtypes
import comtypes.client

comtypes.client.GetModule("UIAutomationCore.dll")
comtypes.client.GetModule("oleacc.dll")
from comtypes.gen import Accessibility, UIAutomationClient as UIA

SETUP, HOST = "SolStreamSetupWindow", "SolStreamHostWindow"
CONTROL_PORT = 47630
OBJID_CLIENT = 0xFFFFFFFC
WM_NULL, WM_KEYDOWN, VK_TAB = 0, 0x100, 9
ROLE_TEXT, ROLE_BUTTON, ROLE_CHECK = 41, 43, 44
STATE_CHECKED, STATE_INVISIBLE = 0x10, 0x8000
HOST_QUITTING = 0x51554954

user32 = ctypes.WinDLL("user32", use_last_error=True)
user32.FindWindowW.restype = wintypes.HWND
user32.SetWinEventHook.restype = wintypes.HANDLE
user32.SetWinEventHook.argtypes = [wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE,
                                   ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
                                   wintypes.DWORD]
user32.UnhookWinEvent.argtypes = [wintypes.HANDLE]
user32.GetForegroundWindow.restype = wintypes.HWND
user32.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
user32.SendMessageTimeoutW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM,
                                       wintypes.LPARAM, wintypes.UINT, wintypes.UINT,
                                       ctypes.POINTER(ctypes.c_size_t)]
AccessibleObjectFromWindow = ctypes.oledll.oleacc.AccessibleObjectFromWindow
AccessibleObjectFromWindow.argtypes = [wintypes.HWND, wintypes.DWORD, ctypes.c_void_p,
                                       ctypes.c_void_p]


class Failed(Exception):
    pass


def check(condition, what):
    if not condition:
        raise Failed(what)
    print(f"  ok: {what}", flush=True)


def wait_for(ask, what, seconds=10):
    """What `ask` answers, once that is something."""
    deadline = time.monotonic() + seconds
    while True:
        answer = ask()
        if answer:
            print(f"  ok: {what}", flush=True)
            return answer
        if time.monotonic() > deadline:
            raise Failed(what)
        time.sleep(0.05)


def answers(hwnd, message=WM_NULL, milliseconds=5000):
    """The window's answer to a message, or None when it gave none in time."""
    result = ctypes.c_size_t()
    if not user32.SendMessageTimeoutW(hwnd, message, 0, 0, 0, milliseconds,
                                      ctypes.byref(result)):
        return None
    return result.value


# ── MSAA ─────────────────────────────────────────────────────────────────────

def accessible(hwnd):
    found = ctypes.POINTER(Accessibility.IAccessible)()
    AccessibleObjectFromWindow(hwnd, OBJID_CLIENT,
                               ctypes.byref(Accessibility.IAccessible._iid_),
                               ctypes.byref(found))
    return found


def children(window):
    """Number, name, role and state of each child on the screen."""
    found = {}
    for number in range(1, window.accChildCount + 1):
        state = window.accState(number)
        if not state & STATE_INVISIBLE:
            found[number] = (window.accName(number), window.accRole(number), state)
    return found


def number_of(window, name, role):
    return next((number for number, child in children(window).items()
                 if child[:2] == (name, role)), None)


# ── UI Automation ────────────────────────────────────────────────────────────

def automation():
    return comtypes.client.CreateObject(UIA.CUIAutomation, interface=UIA.IUIAutomation)


def elements(client, hwnd):
    found = client.ElementFromHandle(hwnd).FindAll(UIA.TreeScope_Descendants,
                                                   client.CreateTrueCondition())
    return [found.GetElement(i) for i in range(found.Length)]


def find(client, hwnd, kind, name):
    for element in elements(client, hwnd):
        if element.CurrentControlType == kind and element.CurrentName == name:
            return element
    return None


def pattern(element, number, interface):
    return element.GetCurrentPattern(number).QueryInterface(interface)


def toggle(element):
    return pattern(element, UIA.UIA_TogglePatternId, UIA.IUIAutomationTogglePattern)


def press(element):
    pattern(element, UIA.UIA_InvokePatternId, UIA.IUIAutomationInvokePattern).Invoke()


class Listener(comtypes.COMObject):
    """The names of what events were about, in the order they came."""

    _com_interfaces_ = [UIA.IUIAutomationFocusChangedEventHandler,
                        UIA.IUIAutomationEventHandler]

    def __init__(self):
        super().__init__()
        self.focused, self.announced = [], []

    def HandleFocusChangedEvent(self, sender):
        self.focused.append(sender.CurrentName)

    def HandleAutomationEvent(self, sender, event):
        self.announced.append(sender.CurrentName)


class WinEvents:
    """The WinEvents one window raises, which is what NVDA goes by: each as
    its number and the child's."""

    FOCUS, STATE, NAME, LIVE = 0x8005, 0x800A, 0x800C, 0x8019

    def __init__(self, hwnd):
        self.seen = []
        self.ready = threading.Event()
        self.thread = threading.Thread(target=self._listen, args=(hwnd,), daemon=True)
        self.thread.start()
        self.ready.wait(5)

    def _listen(self, hwnd):
        @ctypes.WINFUNCTYPE(None, wintypes.HANDLE, wintypes.DWORD, wintypes.HWND, wintypes.LONG,
                            wintypes.LONG, wintypes.DWORD, wintypes.DWORD)
        def heard(hook, event, window, item, child, thread, when):
            if window == hwnd and item == ctypes.c_long(OBJID_CLIENT).value:
                self.seen.append((event, child))

        process = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(process))
        self.native = threading.get_native_id()
        hook = user32.SetWinEventHook(0x8000, 0x80FF, None, ctypes.cast(heard, ctypes.c_void_p),
                                      process, 0, 0)
        self.ready.set()
        message = wintypes.MSG()
        while user32.GetMessageW(ctypes.byref(message), None, 0, 0) > 0:
            user32.DispatchMessageW(ctypes.byref(message))
        user32.UnhookWinEvent(hook)

    def stop(self):
        user32.PostThreadMessageW(self.native, 0x12, 0, 0)
        self.thread.join(5)


# ── The program ──────────────────────────────────────────────────────────────

class Program:
    def __init__(self, exe, window_class, *arguments):
        self.process = subprocess.Popen([exe, *arguments], stdout=subprocess.DEVNULL,
                                        stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 30
        while True:
            self.hwnd = user32.FindWindowW(window_class, None)
            if self.hwnd and user32.IsWindowVisible(self.hwnd):
                break
            if self.process.poll() is not None or time.monotonic() > deadline:
                self.process.kill()
                raise Failed(f"no {window_class} (exit code {self.process.poll()})")
            time.sleep(0.05)
        self.window = accessible(self.hwnd)

    def ends(self):
        try:
            code = self.process.wait(timeout=15)
        except subprocess.TimeoutExpired:
            raise Failed("the program is still running after its window was closed") from None
        check(code == 0, f"it ends by itself, with no error: {code:#x}")

    def refused(self):
        """The object from before is still held here; it must say no."""
        try:
            self.window.accName(0)
        except comtypes.COMError as error:
            check(True, f"what is still held is refused: {error.hresult & 0xFFFFFFFF:#x}")
        else:
            raise Failed("an object of a window that has gone still answers")


def show(client, hwnd):
    for element in elements(client, hwnd):
        print(f"    {element.CurrentLocalizedControlType}: {element.CurrentName!r}", flush=True)


def inside(element, hwnd):
    frame = wintypes.RECT()
    user32.GetWindowRect(hwnd, ctypes.byref(frame))
    at = element.CurrentBoundingRectangle
    return (frame.left <= at.left < at.right <= frame.right
            and frame.top <= at.top < at.bottom <= frame.bottom)


def test_setup(client, exe):
    print("Setup", flush=True)
    program = Program(exe, SETUP)
    hwnd, window = program.hwnd, program.window
    try:
        headline = wait_for(lambda: find(client, hwnd, UIA.UIA_TextControlTypeId,
                                         "Install SolStream on this PC."), "the headline is text")
        show(client, hwnd)
        check(headline.GetCurrentPropertyValue(UIA.UIA_LiveSettingPropertyId) == 1,
              "and says it is announced when it changes")
        found = elements(client, hwnd)
        boxes = [e for e in found if e.CurrentControlType == UIA.UIA_CheckBoxControlTypeId]
        names = [e.CurrentName for e in boxes]
        for name in ("Put a shortcut on the desktop", "Add it to the Start menu",
                     "Start SolStream when I log in"):
            check(name in names, f"tick box: {name}")
        check(all(toggle(box).CurrentToggleState == 1 for box in boxes), "all are ticked")
        buttons = {e.CurrentName: e for e in found
                   if e.CurrentControlType == UIA.UIA_ButtonControlTypeId}
        check("Install" in buttons and "Cancel" in buttons, "buttons: Install and Cancel")
        check("Try again" not in [e.CurrentName for e in found],
              "and none that is not on the screen")
        check(all(inside(e, hwnd) for e in [headline, *boxes, buttons["Install"],
                                            buttons["Cancel"]]),
              "each is where it is drawn")

        numbers = children(window)
        box = names[0]
        number = number_of(window, box, ROLE_CHECK)
        toggle(boxes[0]).Toggle()
        wait_for(lambda: toggle(boxes[0]).CurrentToggleState == 0, f"unticked: {box}")
        check(not window.accState(number) & STATE_CHECKED, "MSAA says so too")
        window.accDoDefaultAction(number)
        wait_for(lambda: window.accState(number) & STATE_CHECKED, "and ticked again by MSAA")
        check({n: c[:2] for n, c in children(window).items()}
              == {n: c[:2] for n, c in numbers.items()}, "every child kept its number")

        listener, events = Listener(), WinEvents(hwnd)
        client.AddFocusChangedEventHandler(None, listener)
        try:
            boxes[0].SetFocus()
            wait_for(lambda: boxes[0].CurrentHasKeyboardFocus, "a client can move the focus")
            for name in names[1:3]:
                user32.PostMessageW(hwnd, WM_KEYDOWN, VK_TAB, 0)
                wait_for(lambda: name in listener.focused, f"Tab, and the focus is on: {name}")
                check((events.FOCUS, number_of(window, name, ROLE_CHECK)) in events.seen
                      and window.accFocus == number_of(window, name, ROLE_CHECK),
                      "MSAA hears it too")
            toggle(boxes[2]).Toggle()
            wait_for(lambda: (events.STATE, window.accFocus) in events.seen,
                     "unticking a box is an event")
            buttons["Cancel"].SetFocus()
            wait_for(lambda: "Cancel" in listener.focused, "and the focus on Cancel")
        finally:
            client.RemoveFocusChangedEventHandler(listener)
            events.stop()

        press(buttons["Cancel"])
        program.ends()
        program.refused()
    finally:
        program.process.kill()


def test_uninstall(client, exe):
    print("Uninstall", flush=True)
    program = Program(exe, SETUP, "--uninstall")
    try:
        wait_for(lambda: find(client, program.hwnd, UIA.UIA_TextControlTypeId,
                              "Remove SolStream from this PC?"), "the headline is text")
        check(find(client, program.hwnd, UIA.UIA_ButtonControlTypeId, "Remove"),
              "button: Remove")
        cancel = number_of(program.window, "Cancel", ROLE_BUTTON)
        check(cancel and program.window.accDefaultAction(cancel) == "Press",
              "button: Cancel, which can be pressed")
        program.window.accDoDefaultAction(cancel)
        program.ends()
    finally:
        program.process.kill()


def test_host(client, exe):
    print("Host", flush=True)
    program = Program(exe, HOST, "--bind", "127.0.0.1")
    hwnd, window = program.hwnd, program.window
    ready, streaming = "Ready for your Mac.", "Streaming to your Mac."
    try:
        wait_for(lambda: number_of(window, ready, ROLE_TEXT), "the headline is text")
        show(client, hwnd)
        found = elements(client, hwnd)
        names = [e.CurrentName for e in found]
        check("Address: 127.0.0.1" in names, "the rows are text")
        fields = [e for e in found if e.CurrentControlType == UIA.UIA_EditControlTypeId]
        check([e.CurrentName for e in fields] == ["Pairing token"],
              "the token's field is there once, by name")
        copy = number_of(window, "Copy", ROLE_BUTTON)
        press(find(client, hwnd, UIA.UIA_ButtonControlTypeId, "Copy"))
        wait_for(lambda: window.accName(copy) == "Copied", "Copy, pressed, says Copied")

        # A connection over loopback is a Mac's session: the headline changes,
        # and the token and its button go.
        listener = Listener()
        client.AddAutomationEventHandler(UIA.UIA_LiveRegionChangedEventId,
                                         client.ElementFromHandle(hwnd), UIA.TreeScope_Subtree,
                                         None, listener)
        try:
            headline = number_of(window, ready, ROLE_TEXT)
            mac = socket.create_connection(("127.0.0.1", CONTROL_PORT), timeout=5)
            wait_for(lambda: window.accName(headline) == streaming,
                     "a Mac connects, and the same child says so")
            wait_for(lambda: streaming in listener.announced, "and it is announced")
            check(window.accState(copy) & STATE_INVISIBLE, "Copy has gone from the screen")
            mac.close()
            wait_for(lambda: window.accName(headline) == ready, "the Mac leaves")
            wait_for(lambda: (window.accName(copy) or "").startswith("Cop"),
                     "Copy is back, at the number it had")
        finally:
            client.RemoveAllEventHandlers()

        stress(program, quit_host)
        program.refused()
    finally:
        program.process.kill()


# ── Under load ───────────────────────────────────────────────────────────────

def quit_host(program):
    message = user32.RegisterWindowMessageW("SolStream.QuitHost")
    check(answers(program.hwnd, message) == HOST_QUITTING, "asked to quit, it will")


def press_cancel(program):
    program.window.accDoDefaultAction(number_of(program.window, "Cancel", ROLE_BUTTON))


def stress(program, close, seconds=2.0):
    """Close the window while threads are asking about it, some with objects
    they had from the start and some always with new ones."""
    hwnd = program.hwnd
    stop = threading.Event()
    counts, slowest, wrong = {"answered": 0, "refused": 0}, [0.0], []
    lock = threading.Lock()

    def asker(ask):
        comtypes.CoInitializeEx(0)
        try:
            prepared = ask(None)
            while not stop.is_set():
                try:
                    ask(prepared)
                    outcome = "answered"
                except (comtypes.COMError, OSError, ValueError):
                    outcome = "refused"
                with lock:
                    counts[outcome] += 1
        except Exception as error:  # noqa: BLE001: said by the main thread
            wrong.append(repr(error))
        finally:
            comtypes.CoUninitialize()

    def held(window):
        if window is None:
            return accessible(hwnd)
        children(window)
        window.accFocus
        window.accHitTest(200, 200)
        window.accLocation(1)

    def fresh(prepared):
        if prepared:
            children(accessible(hwnd))
        return True

    def tree(client):
        if client is None:
            return automation()
        for element in elements(client, hwnd):
            element.CurrentName, element.CurrentBoundingRectangle

    def prompt(prepared):
        if prepared:
            began = time.monotonic()
            answers(hwnd)
            slowest[0] = max(slowest[0], time.monotonic() - began)
            time.sleep(0.01)
        return True

    threads = [threading.Thread(target=asker, args=(ask,), daemon=True)
               for ask in (held, held, held, fresh, fresh, tree, tree, tree, prompt)]
    for thread in threads:
        thread.start()
    time.sleep(seconds / 2)
    close(program)
    program.ends()
    time.sleep(seconds / 4)  # Asked for a while longer, of a window that has gone.
    stop.set()
    for thread in threads:
        thread.join(15)
    check(not any(thread.is_alive() for thread in threads), "nobody asking was left waiting")
    check(not wrong, f"nor anything else went wrong: {wrong}")
    check(counts["answered"] > 0 and counts["refused"] > 0, f"questions: {counts}")
    check(slowest[0] < 1, f"the window answered within {slowest[0] * 1000:.0f} ms throughout")


def test_closing(exe, rounds):
    for each in range(rounds):
        print(f"Closing setup while it is read, {each + 1} of {rounds}", flush=True)
        program = Program(exe, SETUP)
        try:
            wait_for(lambda: number_of(program.window, "Cancel", ROLE_BUTTON), "it is up")
            stress(program, press_cancel, 1.0)
        finally:
            program.process.kill()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--exe", required=True, type=pathlib.Path)
    parser.add_argument("--rounds", type=int, default=4)
    options = parser.parse_args()
    exe = str(options.exe.resolve())
    began = time.monotonic()
    try:
        client = automation()
        test_setup(client, exe)
        test_uninstall(client, exe)
        test_host(client, exe)
        test_closing(exe, options.rounds)
    except Failed as error:
        print(f"FAILED: {error}", flush=True)
        return 1
    print(f"All of it can be read and used ({time.monotonic() - began:.0f} s).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
