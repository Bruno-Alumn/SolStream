// occlusion.h — when to tell the Mac that something covers a streamed window.
//
// The host asks Windows what a click inside the streamed window would land on,
// and names it when that is somebody else's. Here is what makes the answer
// worth sending: that the window is there to be covered, and that the answer
// has held.
//
// Header-only and with nothing to call, so the test program can check it.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <cstdint>

namespace solstream {

/// Whether a window is on the screen, for anything to be on top of. Minimised
/// or hidden it is not, and whatever a click finds in its place is only what
/// was behind it: the desktop, most often, which went to the Mac as "Program
/// Manager" being in front. The Mac hears of either from its status poll.
inline bool CanBeCovered(bool visible, bool minimised) {
    return visible && !minimised;
}

/// What the agent last told the Mac was covering each streamed window, and how
/// long the current answer has held. Watcher thread only.
struct OcclusionState {
    HWND reported = nullptr;   // what the Mac has been told about
    HWND candidate = nullptr;  // what the last sample saw
    int stable_ticks = 0;
    /// The tenancy this is about. A slot handed to another window between two
    /// ticks -- Switch App -- kept what the last one had been told, and the new
    /// one, covered by the same dialog on the same tile, was never said to be.
    uint64_t generation = 0;
};

/// Take one tick's answer, null for nothing on top. True when it is news the
/// Mac should have, once for each change; `reported` is then what to say.
///
/// Held for a few ticks before it is believed. The watcher runs every 120ms and
/// a window being dragged across the screen is not worth a message in each
/// direction.
inline bool NextOcclusion(OcclusionState& state, HWND found) {
    if (found == state.candidate) {
        if (state.stable_ticks < 100) {
            ++state.stable_ticks;
        }
    } else {
        state.candidate = found;
        state.stable_ticks = 0;
    }
    if (state.stable_ticks < 4 || found == state.reported) {
        return false;
    }
    state.reported = found;
    return true;
}

}  // namespace solstream
