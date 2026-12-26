"""A program on the PC that copies something, and stays or goes as it is told.

A window of its own owns the clipboard, as with any app; `copy_here` in
stream_test.py copies as one that owns nothing does. Each line on its standard
input is a step, answered with "ok" once it is done:

    copy TEXT    copy TEXT
    promise TEXT copy TEXT, made only once something asks for it or the window
                 closes, as all is that goes through OLE
    picture N    copy a picture, all of one colour, a different one for each N
    hang         stop answering until the next line
    close        give the window up and end
"""
import ctypes
import ctypes.wintypes as w
import struct
import sys
import threading

user, kernel = ctypes.WinDLL("user32"), ctypes.WinDLL("kernel32")
user.CreateWindowExW.argtypes = [w.DWORD, w.LPCWSTR, w.LPCWSTR, w.DWORD, *[ctypes.c_int] * 4,
                                 w.HWND, w.HMENU, w.HINSTANCE, w.LPVOID]
user.CreateWindowExW.restype = w.HWND
user.OpenClipboard.argtypes = user.DestroyWindow.argtypes = [w.HWND]
user.SetClipboardData.argtypes = [w.UINT, w.HANDLE]
user.SetClipboardData.restype = w.HANDLE
kernel.GlobalAlloc.argtypes = [w.UINT, ctypes.c_size_t]
kernel.GlobalAlloc.restype = w.HGLOBAL
kernel.GlobalLock.argtypes = kernel.GlobalUnlock.argtypes = [w.HGLOBAL]
kernel.GlobalLock.restype = ctypes.c_void_p


CF_DIB, CF_UNICODETEXT = 8, 13
WM_RENDERFORMAT, WM_RENDERALLFORMATS = 0x305, 0x306
Procedure = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, w.HWND, w.UINT, w.WPARAM, w.LPARAM)
user.DefWindowProcW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
user.DefWindowProcW.restype = ctypes.c_ssize_t
promised = None


class WindowClass(ctypes.Structure):
    _fields_ = [("style", w.UINT), ("procedure", Procedure), ("extra", ctypes.c_int * 2),
                ("instance", w.HINSTANCE), ("icon", w.HANDLE), ("cursor", w.HANDLE),
                ("brush", w.HANDLE), ("menu", w.LPCWSTR), ("name", w.LPCWSTR)]


def put(text):
    put_as(CF_UNICODETEXT, text.encode("utf-16-le") + b"\0\0")


def put_as(kind, data):
    memory = kernel.GlobalAlloc(2, len(data))  # GMEM_MOVEABLE
    ctypes.memmove(kernel.GlobalLock(memory), data, len(data))
    kernel.GlobalUnlock(memory)
    user.SetClipboardData(kind, memory)


def open_clipboard(window):
    while not user.OpenClipboard(window):
        kernel.Sleep(20)


@Procedure
def procedure(window, message, wide, long):
    if message == WM_RENDERFORMAT:
        put(promised)
        return 0
    if message == WM_RENDERALLFORMATS and promised is not None:
        open_clipboard(window)
        put(promised)
        user.CloseClipboard()
        return 0
    return user.DefWindowProcW(window, message, wide, long)


def copy(window, text, at_once):
    global promised
    promised = None if at_once else text
    open_clipboard(window)
    user.EmptyClipboard()
    if at_once:
        put(text)
    else:
        user.SetClipboardData(CF_UNICODETEXT, None)
    user.CloseClipboard()


def copy_picture(window, colour):
    global promised
    promised = None
    open_clipboard(window)
    user.EmptyClipboard()
    put_as(CF_DIB, struct.pack("<IiiHHIIiiII", 40, 64, 64, 1, 32, 0, 0, 0, 0, 0, 0)
           + bytes((10, 20, colour, 0)) * 64 * 64)
    user.CloseClipboard()


def main():
    kind = WindowClass(procedure=procedure, name="SolStreamCopier")
    user.RegisterClassW(ctypes.byref(kind))
    window = user.CreateWindowExW(0, "SolStreamCopier", "", 0, 0, 0, 1, 1, None, None, None, None)
    lines, more = [], threading.Event()

    def listen():
        for line in sys.stdin:
            lines.append(line.rstrip("\n"))
            more.set()
        lines.append("close")
        more.set()

    threading.Thread(target=listen, daemon=True).start()
    message, hung = w.MSG(), False
    while True:
        if hung:
            more.wait()
        while user.PeekMessageW(ctypes.byref(message), None, 0, 0, 1):
            user.DispatchMessageW(ctypes.byref(message))
        if not lines:
            kernel.Sleep(10)
            continue
        step, _, text = lines.pop(0).partition(" ")
        more.clear()
        hung = step == "hang"
        if step in ("copy", "promise"):
            copy(window, text, at_once=step == "copy")
        elif step == "picture":
            copy_picture(window, int(text))
        elif step == "close":
            user.DestroyWindow(window)
        print("ok", flush=True)
        if step == "close":
            return


main()
