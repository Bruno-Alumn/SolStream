// display_mode.h — the virtual display's refresh rate, which sizes setup
// leaves alone, and which scaling a size allows.
//
// Both used to ask for as much as they could get. The rate was the highest the
// display offered at a size, which on this driver can be 120 Hz or more:
// Windows then composes the virtual display that often, for a stream that the
// Mac asks for at 30 or 60 frames a second. And setup put the display back on a ladder size
// whenever it found it at any other, which undid a size the Mac's `canvas` had
// chosen, only for the next connection to choose it again: a display
// reconfiguration each way, and another at every restart of the host.
//
// Header-only and with nothing to call, so the test program can check it.

#pragma once

#include <vector>

namespace solstream {

/// The rate the virtual display is set to when nothing says otherwise. The Mac
/// asks for 30 or 60 frames a second, and its `canvas` request carries no rate
/// and comes before the stream is opened, so the display cannot be matched to
/// the stream it is about to carry. 60 covers both choices, and staying at one
/// rate means switching between them never reconfigures the display.
constexpr unsigned kDisplayRefreshTarget = 60;

/// The largest canvas on either axis: NVENC's H.264 limit. A larger one starts
/// a session that never delivers a frame.
constexpr unsigned kLargestCanvas = 4096;

/// Whether `candidate` is a better rate than `current` for a stream that wants
/// `target` frames a second: the closest at or above the target, since a
/// display slower than the stream holds every frame back to its own pace, and
/// failing any of those the fastest there is.
inline bool BetterRefresh(unsigned candidate, unsigned current, unsigned target) {
    const bool candidate_enough = candidate >= target;
    const bool current_enough = current >= target;
    if (candidate_enough != current_enough) {
        return candidate_enough;
    }
    return candidate_enough ? candidate < current : candidate > current;
}

/// The rate to use out of those a display offers at one size, by BetterRefresh;
/// 0 when it offers none. 0 and 1 are Windows' "the hardware's default" and
/// say nothing about the rate, so they are passed over.
inline unsigned ChooseRefresh(const std::vector<unsigned>& offered, unsigned target) {
    unsigned chosen = 0;
    for (unsigned rate : offered) {
        if (rate <= 1) {
            continue;
        }
        if (chosen == 0 || BetterRefresh(rate, chosen, target)) {
            chosen = rate;
        }
    }
    return chosen;
}

/// A display's size, in pixels.
struct DisplaySize {
    unsigned width = 0;
    unsigned height = 0;
};

/// The size to put a display at, out of those it offers, for a Mac that wants
/// `want`: the smallest that covers it, so that nothing is enlarged there, and
/// failing any of those the largest there is. None past the encoder's limit,
/// and none narrower or shorter than `floor`: a display made larger under a
/// stream has windows on it, and one put at a size of more pixels but less
/// width would lose the last of them. 0 by 0 when that leaves none.
inline DisplaySize ChooseSize(const std::vector<DisplaySize>& offered, DisplaySize want,
                              DisplaySize floor = {}) {
    const auto area = [](const DisplaySize& size) {
        return static_cast<unsigned long long>(size.width) * size.height;
    };
    DisplaySize covering, largest;
    for (const DisplaySize& size : offered) {
        if (size.width > kLargestCanvas || size.height > kLargestCanvas
            || size.width < floor.width || size.height < floor.height) {
            continue;
        }
        if (area(size) > area(largest)) {
            largest = size;
        }
        if (size.width >= want.width && size.height >= want.height
            && (covering.width == 0 || area(size) < area(covering))) {
            covering = size;
        }
    }
    return covering.width != 0 ? covering : largest;
}

/// Whether setup can leave an attached display at this size. Any size the
/// encoder takes will do: the ladder is what setup attaches at, but the Mac's
/// `canvas` may have chosen another of the modes the driver offers, and
/// putting it back meant the two took turns reconfiguring the display.
inline bool KeepsAttachedSize(unsigned width, unsigned height) {
    return width > 0 && height > 0 && width <= kLargestCanvas && height <= kLargestCanvas;
}

/// Whether Windows lets a display be scaled to the step at `target` in its
/// list of scaling steps, given the range it reports for that display: its
/// recommended step is at `-min_relative`, and it goes no further than
/// `max_relative` steps above that. The range follows the display's size, so a
/// size setup kept can be one too small for the scaling it wants -- Windows
/// stops a 1080p display at about 175% -- and setup then attaches it at its own
/// size instead.
inline bool ReachesScaleStep(int target, int min_relative, int max_relative) {
    return target >= 0 && target <= -min_relative + max_relative;
}

/// The scaling to offer Set up over, or 0 for none: the display's own, when it
/// is read, is not the one wanted, and Windows would go as far as the one
/// wanted at this size. A `canvas` can choose a size that stops short of it --
/// 1920x1080 stops at 175% -- and the only way past that is attaching at
/// another size, which the Mac's next `canvas` undoes. Offered there, Set up
/// was a banner that never went away.
inline int OffScale(int scale, int wanted, bool wanted_in_reach) {
    return scale != 0 && scale != wanted && wanted_in_reach ? scale : 0;
}

}  // namespace solstream
