// own_size.h — telling when a fixed-size window changes its size by itself.
//
// The watcher holds a streamed window to the size the Mac asked for. A window
// without a sizing border was never asked for one: it keeps the size its
// application gave it. When the application gives it another -- "Show
// details", the next page of a wizard, a sign-in window that becomes the main
// one -- putting the old size back cut the new controls off, for good. Such a
// change is taken over instead, and the Mac told, whose window follows it.
//
// A window that can be resized is held as before: there the Mac's window is
// what says how big it is, and applications are forever putting back a size
// they remember. Unless it no longer goes that small: an application near its
// smallest size that opens a side panel grows, and refuses the old size for as
// long as it is asked, with the Mac showing a part of it. See RefusesHeldSize.
//
// Header-only and with nothing to call, so the test program can check it.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

namespace solstream {

enum class OwnSize {
    /// Not its own doing, or no change: the watcher does what it always does.
    None,
    /// Changed since the last look, and perhaps not done: one that grows in
    /// steps is left alone until two looks see the same size.
    Changing,
    /// Changed, and this is the size to hold it to from now on.
    Taken,
};

/// What the watcher knows about one streamed window's own size.
struct OwnSizeWatch {
    /// No sizing border when the Mac last placed it. As it was then: the
    /// change that matters most, to the main window, often brings one along.
    bool fixed = false;
    /// The size last seen that is not the one held; zero for none.
    SIZE seen{};
    /// The scaling of the monitor it was on when placed; 0 when not known.
    unsigned dpi = 0;
    /// For a window that can be resized: looks in a row at `seen`, bigger than
    /// it is held to, although it was put back after each.
    int refusals = 0;
};

inline SIZE SizeOf(const RECT& rect) {
    return {rect.right - rect.left, rect.bottom - rect.top};
}

/// Whether the window, now `now`, has a size of its own that is not `held`.
/// Off by a pixel or two is rounding between scalings, and is put back. So is
/// a window that got onto a monitor at another scaling, `dpi`: Windows gave it
/// that size, half or twice its own, and held to it back where it belongs it
/// would show a corner of itself for good.
inline OwnSize NextOwnSize(OwnSizeWatch& watch, const RECT& now, const RECT& held,
                           unsigned dpi) {
    const SIZE size = SizeOf(now), was = SizeOf(held);
    const LONG wider = size.cx > was.cx ? size.cx - was.cx : was.cx - size.cx;
    const LONG taller = size.cy > was.cy ? size.cy - was.cy : was.cy - size.cy;
    if (!watch.fixed || dpi != watch.dpi || size.cx <= 0 || size.cy <= 0 || (wider <= 2 && taller <= 2)) {
        watch.seen = {};
        return OwnSize::None;
    }
    if (size.cx != watch.seen.cx || size.cy != watch.seen.cy) {
        watch.seen = size;
        return OwnSize::Changing;
    }
    watch.seen = {};
    return OwnSize::Taken;
}

/// How often a window that can be resized has to have come back at one size
/// before it is asked how small it goes, and how often again after that. The
/// asking waits on the application.
constexpr int kRefusalsBeforeAsking = 3;
constexpr int kRefusalsBetweenAsking = 40;

/// Whether a window is just where it is `held`. One that was put back and
/// stayed refuses nothing, so what was counted against it is forgotten.
inline bool InPlace(OwnSizeWatch& watch, const RECT& now, const RECT& held) {
    if (now.left != held.left || now.top != held.top || now.right != held.right
        || now.bottom != held.bottom) {
        return false;
    }
    watch.refusals = 0;
    return true;
}

/// Whether to ask a window that can be resized for its smallest size now: it
/// keeps coming back at one size, bigger than the one it is `held` to.
inline bool RefusesHeldSize(OwnSizeWatch& watch, const RECT& now, const RECT& held,
                            unsigned dpi) {
    const SIZE size = SizeOf(now), was = SizeOf(held);
    if (watch.fixed || dpi != watch.dpi || was.cx <= 0 || was.cy <= 0
        || (size.cx <= was.cx + 2 && size.cy <= was.cy + 2)) {
        watch.refusals = 0;
        return false;
    }
    if (size.cx != watch.seen.cx || size.cy != watch.seen.cy) {
        watch.seen = size;
        watch.refusals = 1;
        return false;
    }
    ++watch.refusals;
    return watch.refusals % kRefusalsBetweenAsking == kRefusalsBeforeAsking;
}

/// Whether the `smallest` size it gives is why: bigger than it is held to, on
/// a side it came back bigger on. Not an application putting back a size it
/// remembers, which it does without needing it.
inline bool NeedsMoreThanHeld(const RECT& now, const RECT& held, POINT smallest) {
    const SIZE size = SizeOf(now), was = SizeOf(held);
    return (size.cx > was.cx + 2 && smallest.x > was.cx + 2)
        || (size.cy > was.cy + 2 && smallest.y > was.cy + 2);
}

}  // namespace solstream
