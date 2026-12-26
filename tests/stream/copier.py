"""A program on the PC that copies something, and stays or goes as it is told.

A window of its own owns the clipboard, as with any app; `copy_here` in
stream_test.py copies as one that owns nothing does. Each line on its standard
input is a step, answered with "ok" once it is done:

    copy TEXT    copy TEXT
    promise      copy text that is only made when something asks for it
    hang         stop answering until the next line
    close        give the window up and end
"""
import ctypes
import ctypes.wintypes as w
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


def copy(window, text):
    memory = None
    if text is not None:
        data = text.encode("utf-16-le") + b"\0\0"
        memory = kernel.GlobalAlloc(2, len(data))  # GMEM_MOVEABLE
        ctypes.memmove(kernel.GlobalLock(memory), data, len(data))
        kernel.GlobalUnlock(memory)
    while not user.OpenClipboard(window):
        kernel.Sleep(20)
    user.EmptyClipboard()
    user.SetClipboardData(13, memory)  # CF_UNICODETEXT
    user.CloseClipboard()


def main():
    window = user.CreateWindowExW(0, "STATIC", "", 0, 0, 0, 1, 1, None, None, None, None)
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
        if step == "copy":
            copy(window, text)
        elif step == "promise":
            copy(window, None)
        elif step == "close":
            user.DestroyWindow(window)
        print("ok", flush=True)
        if step == "close":
            return


main()
