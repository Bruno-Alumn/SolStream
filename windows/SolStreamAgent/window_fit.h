// window_fit.h -- a window sized to its content, on a screen too small for it.
//
// Apart from host_window.cpp, which builds only for Windows' own window, so
// that updater_tests.cpp can check it.

#pragma once

#include <windows.h>

#include <algorithm>
#include <cmath>

namespace solstream {

/// The scale to draw a window's content at: the screen's own `dpi`, or as much
/// less as it takes for `wanted` DIPs to fit in `room` pixels. The window can
/// be neither resized nor scrolled, and setup's buttons are its last line: at
/// 175% on a 1080p laptop they were behind the taskbar.
///
/// Not under 72, where it could no longer be read; whole, as Windows' own are.
inline int FittedDpi(int dpi, float wanted, int room) {
    // A hundredth of a pixel is rounding: a window that just fits asks this
    // again of its own height, and must not shrink a step at every paint.
    const float space = (float) room + 0.01f;
    if (wanted <= 0.0f || room <= 0 || wanted * (float) dpi / 96.0f <= space) {
        return dpi;
    }
    const int fitted = (int) std::floor(space * 96.0f / wanted);
    return (std::min)(dpi, (std::max)(fitted, 72));
}

/// Whether to go from drawing at `now` to `fitted`. Smaller always, or
/// something is out of reach. Larger only by a step worth seeing: text can wrap
/// differently at another scale, and the window would go back and forth between
/// two sizes, each asking for the other.
inline bool ShouldRefit(int now, int fitted) {
    return fitted < now || fitted >= now + 8;
}

/// How much bigger a window is than its client area, or -1 by -1 where the two
/// cannot be of the same window: one has no client area, or was resized between
/// being asked for the one and the other.
inline SIZE MeasuredFurniture(const RECT& window, const RECT& client) {
    const LONG width = client.right - client.left, height = client.bottom - client.top;
    const SIZE frame{window.right - window.left - width, window.bottom - window.top - height};
    if (width <= 0 || height <= 0 || frame.cx < 0 || frame.cy < 0) { return SIZE{-1, -1}; }
    return frame;
}

/// A screen's work area, and where a window goes on it, in pixels.
struct FitArea {
    int left, top, right, bottom;
};
struct FitPlace {
    int left, top;
};

/// Where a window at `left`, `top` and `had` wide goes as it becomes `width`
/// by `height`; `work` is its screen's, or null where that is not known.
///
/// A new width goes to both sides. Kept by its left edge, a window across two
/// screens changed which one held most of it, and with that its scale and its
/// width, and back again without end. Moved up from the bottom edge alone it
/// could do the same, so a window that is moved at all ends whole on its
/// screen. One that only grows a line stays where the person put it.
inline FitPlace PlaceFitted(int left, int top, int had, int width, int height,
                            const FitArea* work) {
    FitPlace place{left + (had - width) / 2, top};
    if (!work || (had == width && top + height <= work->bottom)) {
        return place;
    }
    place.left = (std::max)(work->left, (std::min)(place.left, work->right - width));
    place.top = (std::max)(work->top, (std::min)(place.top, work->bottom - height));
    return place;
}

}  // namespace solstream
