// clipboard_lock.h -- Windows' clipboard, held open.

#pragma once

#include <windows.h>

namespace solstream {

/// The clipboard, opened with retries: another program may hold it a moment,
/// and OpenClipboard fails rather than waiting.
///
/// With a window of its own. Opened with none, Windows hands it over although
/// another program has it open, when that one has no window either: what that
/// program was copying was then refused, and lost. The window goes with the
/// lock, and what was copied under it stays, owned by nobody.
class ClipboardLock {
public:
    ClipboardLock()
        : window_(CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, nullptr, nullptr)) {
        for (int attempt = 0; attempt < 10 && !held_; ++attempt) {
            held_ = OpenClipboard(window_) != FALSE;
            if (!held_) {
                Sleep(20);
            }
        }
    }
    ~ClipboardLock() {
        if (held_) {
            CloseClipboard();
        }
        if (window_) {
            DestroyWindow(window_);
        }
    }
    bool held() const { return held_; }

    ClipboardLock(const ClipboardLock&) = delete;
    ClipboardLock& operator=(const ClipboardLock&) = delete;

private:
    HWND window_;
    bool held_ = false;
};

}  // namespace solstream
