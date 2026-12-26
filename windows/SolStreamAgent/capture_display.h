// capture_display.h — when the display SolStream captures has to be chosen
// again, and when the displays have moved under the Mac.
//
// The host picks it as it starts, and again when its own Set up installs the
// virtual display. Displays change at other times too: a driver update or
// Display settings restarts the virtual display, which Windows may then
// number differently, or the virtual display attaches only after a host that
// started without it settled for the primary. The choice went on naming a
// display that was gone, or the real monitor, until the host restarted --
// and with it the canvas sizing and the carrying of stranded dialogs back to
// a monitor quietly stopped working.
//
// Header-only, so the test program can check it.

#pragma once

#include <algorithm>
#include <string>
#include <utility>
#include <vector>

namespace solstream {

/// One display there is now.
struct PresentDisplay {
    std::wstring name;   ///< \\.\DISPLAYn
    /// Driven by SolStream's own virtual display driver. Another product's
    /// virtual display -- a game streamer's, a phone-as-monitor's -- is never
    /// switched to while the host runs.
    bool ours = false;
};

/// Whether `current`, the display chosen for capture, should be chosen again,
/// given the displays `present` now and the virtual display's device name
/// (empty when it is not attached). Only when choosing again would change it,
/// so that asking every few seconds does not choose, and log, every time.
inline bool CaptureDisplayIsStale(const std::wstring& current,
                                  const std::vector<PresentDisplay>& present,
                                  const std::wstring& virtual_device) {
    const auto find = [&present](const std::wstring& name) {
        return std::find_if(present.begin(), present.end(),
                            [&name](const PresentDisplay& display) {
                                return display.name == name;
                            });
    };
    const auto there = [&](const std::wstring& name) { return find(name) != present.end(); };
    if (!virtual_device.empty() && virtual_device != current) {
        const auto virtual_display = find(virtual_device);
        if (virtual_display != present.end() && virtual_display->ours) {
            return true;  // the virtual display is back, or has a new name
        }
    }
    if (current.empty()) {
        return !present.empty();
    }
    return !there(current);
}

/// One display and where it lies on the desktop.
struct DisplayPlace {
    std::wstring name;  ///< \\.\DISPLAYn
    long left = 0, top = 0, right = 0, bottom = 0;

    friend bool operator==(const DisplayPlace& a, const DisplayPlace& b) {
        return a.name == b.name && a.left == b.left && a.top == b.top && a.right == b.right
            && a.bottom == b.bottom;
    }
};

/// Notices the displays moving, changing size, coming or going between one look
/// at them and the next.
///
/// The Mac says where its windows go in desktop coordinates, from the display
/// list it was greeted with. A monitor switched off, or a game changing the
/// primary's resolution, moves every display beside it: the watcher then went
/// on dragging the application to a place that was no longer on the capture
/// display, and the Mac showed the bare desktop and clicked on it.
class LayoutWatch {
public:
    /// Whether `now` differs from the last look. The first look is what later
    /// ones are held against. A look that finds nothing is passed over:
    /// Windows lists no displays for a moment while it lays them out again.
    bool Changed(std::vector<DisplayPlace> now) {
        if (now.empty()) {
            return false;
        }
        // In whatever order Windows lists them.
        std::sort(now.begin(), now.end(), [](const DisplayPlace& a, const DisplayPlace& b) {
            return a.name < b.name;
        });
        const bool changed = !last_.empty() && !(now == last_);
        last_ = std::move(now);
        return changed;
    }

private:
    std::vector<DisplayPlace> last_;
};

/// Notices "Use HDR" being turned on for the virtual display while the host
/// runs, or being on when the display attaches. SolStream streams SDR, and a
/// window's middle tones arrive nearly black from a display left in HDR.
class HdrWatch {
public:
    /// Whether to turn it off now, given that it is `on` at this look. Once for
    /// each time it goes on: where Windows refuses, asking again at every look
    /// would only fill the log.
    bool TurnOff(bool on) {
        const bool news = on && !was_on_;
        was_on_ = on;
        return news;
    }

private:
    bool was_on_ = false;
};

}  // namespace solstream
