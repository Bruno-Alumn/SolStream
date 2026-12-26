"""Whether the host is there again after it was brought down.

    python comes_back_test.py --host-exe path\\to\\SolStreamAgent.exe

A host that crashed and hangs in writing its dump is ended by the copy it
started, which takes its place. And one that an installer closes through
Windows' Restart Manager, to replace a file it uses, goes, and is started again
afterwards. On port 47630, which must be free; takes a minute and a half.
"""

import argparse
import ctypes
import pathlib
import subprocess
import sys
import time

from smt1 import CONTROL_PORT, Failed, check

kernel, manager = ctypes.WinDLL("kernel32", use_last_error=True), ctypes.WinDLL("rstrtmgr")
kernel.OpenProcess.restype = ctypes.c_void_p
for call in (kernel.GetProcessTimes, kernel.CloseHandle, kernel.TerminateProcess):
    call.argtypes = [ctypes.c_void_p] + [ctypes.c_void_p] * (4 if call is kernel.GetProcessTimes else 0)
kernel.TerminateProcess.argtypes = [ctypes.c_void_p, ctypes.c_uint]


class Unique(ctypes.Structure):
    _fields_ = [("pid", ctypes.c_uint), ("started", ctypes.c_uint * 2)]


class Info(ctypes.Structure):
    """RM_PROCESS_INFO."""
    _fields_ = [("process", Unique), ("name", ctypes.c_wchar * 256), ("service", ctypes.c_wchar * 64),
                ("kind", ctypes.c_int), ("status", ctypes.c_uint), ("session", ctypes.c_uint),
                ("restartable", ctypes.c_int)]


def listener():
    """The process that has the host's port, or None."""
    lines = subprocess.run(["netstat", "-ano", "-p", "TCP"], capture_output=True, text=True,
                           check=True).stdout.splitlines()
    for line in lines:
        words = line.split()
        if len(words) == 5 and words[1].endswith(f":{CONTROL_PORT}") and words[2].endswith(":0"):
            return int(words[4])
    return None


def until(holds, seconds, what):
    deadline = time.monotonic() + seconds
    while not (answer := holds()):
        if time.monotonic() > deadline:
            raise Failed(f"not so after {seconds} s: {what}")
        time.sleep(0.5)
    check(True, what)
    return answer


def closed_by_an_installer(pid):
    """Shut it down as an installer does, and start it again."""
    handle = kernel.OpenProcess(0x1000, False, pid)
    times = [(ctypes.c_uint * 2)() for _ in range(4)]
    check(handle and kernel.GetProcessTimes(handle, *times), "its start is known")
    kernel.CloseHandle(handle)
    session, key = ctypes.c_uint(), ctypes.create_unicode_buffer(64)
    check(manager.RmStartSession(ctypes.byref(session), 0, key) == 0, "a Restart Manager session")
    try:
        one = Unique(pid, times[0])
        check(manager.RmRegisterResources(session, 0, None, 1, ctypes.byref(one), 0, None) == 0,
              "the host is what is in the way")
        needed, count, why, info = ctypes.c_uint(), ctypes.c_uint(1), ctypes.c_uint(), Info()
        result = manager.RmGetList(session, ctypes.byref(needed), ctypes.byref(count),
                                   ctypes.byref(info), ctypes.byref(why))
        print(f"  listed: {result}, kind {info.kind}, restartable {info.restartable}", flush=True)
        check(info.restartable, "Windows would start it again")
        # Not by force, which would hide a host that stays.
        result = manager.RmShutdown(session, 0, None)
        check(result == 0, f"it goes when it is asked to: {result}")
        until(lambda: listener() is None, 10, "and is gone")
        result = manager.RmRestart(session, 0, None)
        check(result == 0, f"and is started again: {result}")
    finally:
        manager.RmEndSession(session)
    return until(lambda: (now := listener()) != pid and now, 60, "and listens")


def end(pid):
    handle = kernel.OpenProcess(1, False, pid)
    if handle:
        kernel.TerminateProcess(handle, 1)
        kernel.CloseHandle(handle)


def test(exe):
    check(listener() is None, "nothing has the port yet")
    crashed = subprocess.Popen([exe, "--background", "--listen-all"])
    try:
        until(lambda: listener() == crashed.pid, 60, "the host listens")
        # As it is with its dump hanging: no thread of it runs, and it has the
        # name and the port.
        check(ctypes.windll.ntdll.NtSuspendProcess(int(crashed._handle)) == 0, "and hangs in its crash")
        next_one = subprocess.Popen([exe, "--background", "--listen-all",
                                     "--after-crash", str(crashed.pid)])
        started = time.monotonic()
        until(lambda: listener() == next_one.pid, 60, "the copy after it takes its place")
        check(crashed.poll() is not None, "the one that hung is gone")
        # Windows starts nothing again that has not run for a minute.
        time.sleep(max(0, started + 65 - time.monotonic()))
        check(next_one.poll() is None, "it is still running a minute later")
        closed_by_an_installer(next_one.pid)
        check(next_one.wait(5) is not None, "by another process")
    finally:
        if crashed.poll() is None:
            crashed.kill()
        for _ in range(3):
            if pid := listener():
                end(pid)
                time.sleep(1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host-exe", required=True)
    exe = str(pathlib.Path(parser.parse_args().host_exe).resolve())
    try:
        test(exe)
    except Failed as error:
        print(f"FAILED: {error}", flush=True)
        log = pathlib.Path.home() / "AppData/Local/SolStream/solstream.log"
        if log.exists():
            print(log.read_text(errors="replace")[-6000:])
        return 1
    print("It came back.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
