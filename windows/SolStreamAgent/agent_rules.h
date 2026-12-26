// agent_rules.h — small decisions main.cpp makes, apart from it so they can be
// tested.
//
// Each was a line or two inside a function that talks to Windows -- the mouse
// hook, the accept loop, a launch -- and each was wrong in a way no test could
// have seen from there. Nothing here calls Windows: the facts come in, the
// answer goes out.

#pragma once

#include <windows.h>

#include <cstdint>
#include <string>
#include <vector>

#include "follow.h"

namespace solstream {

/// Whether an event the low-level mouse hook sees is the Mac's own: injected,
/// and carrying the mark every event sent for the Mac carries.
///
/// Only that counts as the Mac driving the pointer. Injected alone does not:
/// the fence's own re-sent click is injected, and so is anything AutoHotkey,
/// Steam Input or a vendor's macro tool sends, and counting those switched the
/// fence off for a second after every click it had just held back.
inline bool IsMacInjected(DWORD hook_flags, ULONG_PTR extra_info) {
    return (hook_flags & LLMHF_INJECTED) != 0 && extra_info == kMacInputSignature;
}

/// The address the host listens on. An installed copy serves a Mac, so it
/// listens on every interface -- unless it was told where to listen, and
/// being told loopback is being told.
inline std::string ListenAddress(bool installed, bool bind_given, const std::string& address) {
    return installed && !bind_given ? std::string("0.0.0.0") : address;
}

/// How many tries, a second apart, a host that finds its port taken gives the
/// one before it to let go: after a crash, when that was this program; started
/// for the tray, as setup starts the copy it has just put in place, when it
/// probably was; and none when a person started it, who is told instead. The
/// tray's is shorter than a second copy, from a press of the shortcut, waits
/// for this one's window (20 s, main.cpp), or that press did nothing.
inline int PortPatience(bool after_crash, bool start_hidden) {
    return after_crash ? 150 : start_hidden ? 15 : 0;
}

/// What a host started with `arguments` is started with again after an
/// installer closed it: the same, into the tray, and with nothing said of a
/// crash that is long over.
inline std::wstring RestartArguments(const std::vector<std::wstring>& arguments) {
    std::wstring line;
    const auto add = [&line](const std::wstring& argument) {
        const bool quoted = argument.find(L' ') != std::wstring::npos;
        line += (line.empty() ? L"" : L" ") + (quoted ? L"\"" + argument + L"\"" : argument);
    };
    bool hidden = false;
    for (size_t i = 0; i < arguments.size(); ++i) {
        if (arguments[i] == L"--after-crash") {
            ++i;   // and the process it names
            continue;
        }
        hidden = hidden || arguments[i] == L"--background";
        add(arguments[i]);
    }
    if (!hidden) {
        add(L"--background");
    }
    return line;
}

/// Whether the host answers a discovery question, given the address it
/// listens on and the local address a reply to the asker would leave from
/// (empty when Windows would not say). Both dotted IPv4.
///
/// A host on every interface answers everyone; one on loopback nobody, since
/// no other machine can reach it; one bound to a single address only those it
/// would answer from that address, the only ones that can then connect.
inline bool AnswersDiscovery(const std::string& bound, const std::string& leaving_from) {
    if (bound == "0.0.0.0") {
        return true;
    }
    if (bound.rfind("127.", 0) == 0) {
        return false;
    }
    // Not known: answered, as it always was.
    return leaving_from.empty() || leaving_from == bound;
}

/// Whether a foreground window that changed during a launch is one the Mac's
/// own click explains rather than the application that was asked for: it is
/// streamed already, and the Mac pressed something since the launch was
/// asked. Times are GetTickCount64's; 0 is no press at all.
inline bool ForegroundIsMacsOwnDoing(bool held, uint64_t mac_press_at, uint64_t asked_at) {
    return held && mac_press_at != 0 && mac_press_at >= asked_at;
}

/// How long the first new window after a launch waits for a better match, one
/// of the very process that was started, before it is the answer.
///
/// Three seconds for a shortcut: it may start a stub that opens the real
/// application, or an application that shows a splash screen first. A Store
/// application is started by Windows, which names no process (`started_pid`
/// zero), so no better match can come: Calculator was held back three seconds
/// with its window open. Half a second there, for a window that is still being
/// put up -- but only one with a caption and an edge to resize it by
/// (`style`, the window's), which an application's own window has and a splash
/// screen does not. Games come from the Store too, and show one.
constexpr uint64_t LaunchSettleMs(bool store_app, DWORD started_pid, LONG_PTR style) {
    constexpr LONG_PTR own = WS_CAPTION | WS_THICKFRAME;
    return store_app && started_pid == 0 && (style & own) == own ? 500 : 3000;
}

/// How long a launch left waiting on an administrator prompt is remembered.
/// One whose ShellExecuteEx never returns at all -- a hung shell extension --
/// must not answer "waiting for approval" for that application for ever.
constexpr uint64_t kWaitingLaunchRememberedMs = 3 * 60 * 1000;

/// Whether a launch is answered at once as still waiting on the PC, rather
/// than started again behind the one already waiting there.
inline bool LaunchStillWaiting(bool one_waiting, bool same_path, bool finished,
                               uint64_t waited_ms) {
    return one_waiting && same_path && !finished && waited_ms < kWaitingLaunchRememberedMs;
}

/// A budget for log lines of one kind that anybody on the network can cause:
/// `burst` of them in any `window_ms`, the rest counted and said with the next
/// one written. The log keeps two megabytes, and a loop of connects once
/// rolled all of it away in seconds.
struct LogBudget {
    uint64_t window_start = 0;
    unsigned written = 0;
    unsigned held_back = 0;

    /// Whether to write a line now. When true, `missed` is how many were held
    /// back since the last one written.
    bool Spend(uint64_t now, unsigned& missed, unsigned burst = 20,
               uint64_t window_ms = 10000) {
        if (written == 0 || now - window_start >= window_ms) {
            window_start = now;
            written = 0;
        }
        if (written >= burst) {
            ++held_back;
            missed = 0;
            return false;
        }
        ++written;
        missed = held_back;
        held_back = 0;
        return true;
    }
};

}  // namespace solstream
