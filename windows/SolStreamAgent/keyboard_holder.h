// keyboard_holder.h — when to tell the Mac that its typing goes elsewhere.
//
// The host puts keystrokes into whatever window has the keyboard on the PC. A
// window that takes it from the streamed one gets everything typed at the Mac,
// while the picture goes on looking right. The host knew, and only its log
// said so.
//
// Header-only and with nothing to call, so the test program can check it.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <string>

namespace solstream {

/// What the Mac has been told, and how long the current answer has held.
/// Watcher thread only.
struct KeyboardHolder {
    HWND said = nullptr;       // what this Mac was told; null for "nobody else"
    HWND candidate = nullptr;  // what the last look saw
    int stable_ticks = 0;
    /// The connection it was said on: another Mac, or the same one back, has
    /// been told nothing.
    LONG session = 0;
};

/// Take one tick's answer: the window that has the keyboard and is not the
/// streamed app's, or null. True while the Mac should be told `candidate`;
/// the caller sets `said` once it has been, so that one not sent is tried
/// again.
///
/// A window that takes it has to keep it for about a second (the watcher looks
/// every 120 ms): opening an app, Alt+Tab and the Start menu all pass it
/// through other windows. Given back is said at once.
inline bool NextKeyboardHolder(KeyboardHolder& state, LONG session, HWND other) {
    if (state.session != session) {
        state = KeyboardHolder{};
        state.session = session;
    }
    if (other == state.candidate) {
        if (state.stable_ticks < 100) {
            ++state.stable_ticks;
        }
    } else {
        state.candidate = other;
        state.stable_ticks = 0;
    }
    return other != state.said && (other == nullptr || state.stable_ticks >= 8);
}

/// Whose window has the keyboard.
enum class KeyboardGoes {
    ToStream,       // the streamed window, or something that belongs to it
    ToSameApp,      // another window of the streamed app's own
    ToAnotherApp,
};

/// A window of the streamed app's process that Windows would list as one of its
/// own -- a second browser window, not a menu -- is not the one the Mac shows,
/// and gets the typing all the same. Nor is a dialog without an owner, which
/// opens under the streamed window, as that is kept on top -- unless the dialog
/// is on top too, and so in the Mac's picture to be typed into. The desktop and
/// the taskbar are Explorer's, and typing there is lost whichever Explorer
/// window is streamed.
///
/// @param belongs      it is a streamed window, or is owned by one
/// @param shell        it is one of Windows' own places
/// @param same_process its process is a streamed window's
/// @param stands_alone it, or what owns it, is an application window
/// @param in_picture   it is always on top, in the middle of a streamed window
inline KeyboardGoes WhereKeyboardGoes(bool belongs, bool shell, bool same_process,
                                      bool stands_alone, bool in_picture) {
    if (belongs) {
        return KeyboardGoes::ToStream;
    }
    if (shell || !same_process) {
        return KeyboardGoes::ToAnotherApp;
    }
    return stands_alone && !in_picture ? KeyboardGoes::ToSameApp : KeyboardGoes::ToStream;
}

/// Windows' own places that hold the keyboard, in words: their windows have no
/// title, or one nobody has seen. Empty for any other.
inline std::string ShellPlace(const std::string& cls) {
    if (cls == "Progman" || cls == "WorkerW") {
        return "the desktop";
    }
    if (cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd") {
        return "the taskbar";
    }
    if (cls.rfind("Shell_System", 0) == 0) {
        return "a Windows dialog";
    }
    return {};
}

}  // namespace solstream
