// release_doubts.h -- keys and buttons let go of, that may still be down.
//
// With a window that runs as administrator in front, Windows drops what this
// host sends and says it was sent: SendInput gives 1, and the key stays down.
// Ctrl+Shift+Esc opened Task Manager as administrator, and the Ctrl and Shift
// let go of over it stayed held at the PC, every click after it a Ctrl-click,
// until somebody pressed them again. Nor can the host see it there and then:
// GetAsyncKeyState says up for every key while such a window is in front.
//
// So what was let go of just before such a window was seen in front is looked
// at once input reaches the PC again, and let go of again if it is down after
// all. With no such window, a key that is down is held by a hand at the PC.
//
// Apart from input.cpp, which builds only with MSVC, so that updater_tests.cpp
// can check it. Used from the threads that send input and from the watcher.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <algorithm>
#include <mutex>
#include <vector>

namespace solstream::media {

/// The virtual key GetAsyncKeyState knows an input's key or button by, and
/// whether the input lets go of it. 0 for anything else: a character typed
/// whole, movement, the wheel.
inline int VirtualKeyOf(const INPUT& input, bool* up) {
    if (input.type == INPUT_KEYBOARD) {
        *up = (input.ki.dwFlags & KEYEVENTF_KEYUP) != 0;
        if (input.ki.dwFlags & KEYEVENTF_UNICODE) { return 0; }
        if (!(input.ki.dwFlags & KEYEVENTF_SCANCODE)) { return input.ki.wVk; }
        const UINT prefix = input.ki.dwFlags & KEYEVENTF_EXTENDEDKEY ? 0xE000u : 0u;
        // The _EX kind tells left from right.
        return (int) MapVirtualKeyW(prefix | (input.ki.wScan & 0xFFu), MAPVK_VSC_TO_VK_EX);
    }
    if (input.type != INPUT_MOUSE) { return 0; }
    const bool second = input.mi.mouseData == XBUTTON2;
    const struct { DWORD down, up; int key; } buttons[] = {
        {MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, VK_LBUTTON},
        {MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, VK_RBUTTON},
        {MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, VK_MBUTTON},
        {MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP, second ? VK_XBUTTON2 : VK_XBUTTON1},
    };
    for (const auto& button : buttons) {
        if (input.mi.dwFlags & (button.down | button.up)) {
            *up = (input.mi.dwFlags & button.up) != 0;
            return button.key;
        }
    }
    return 0;
}

class ReleaseDoubts {
public:
    /// How often in a row a key has to be found up to be believed: a window
    /// that comes in front just before the look has every key look up.
    static constexpr int kSeenUp = 2;
    /// How often one that is found down is let go of. Down after that, it is
    /// a hand at the PC's own keyboard that holds it.
    static constexpr int kTries = 3;

    /// Before `count` inputs are sent. What they press is held for a reason,
    /// from before Windows has it, or a look in between would let go of it.
    void Sending(const INPUT* inputs, UINT count) {
        std::lock_guard<std::mutex> guard(lock_);
        for (UINT i = 0; i < count; ++i) {
            bool up = false;
            const int key = VirtualKeyOf(inputs[i], &up);
            if (key != 0 && !up) { Forget(key); }
        }
    }

    /// The first `count` of them were sent, or so Windows says. One pressed
    /// again further on, as in a chord sent whole, is held.
    void Sent(const INPUT* inputs, UINT count) {
        std::lock_guard<std::mutex> guard(lock_);
        for (UINT i = 0; i < count; ++i) {
            bool up = false;
            const int key = VirtualKeyOf(inputs[i], &up);
            if (key == 0) { continue; }
            Forget(key);
            if (up) { doubts_.push_back({key, inputs[i], false, 0, 0}); }
        }
    }

    bool Any() const {
        std::lock_guard<std::mutex> guard(lock_);
        return !doubts_.empty();
    }

    /// A window that input does not reach is in front: what was let go of
    /// lately may have been dropped.
    void OutOfReach() {
        std::lock_guard<std::mutex> guard(lock_);
        for (Doubt& doubt : doubts_) {
            doubt.dropped = true;
            doubt.seen_up = 0;
        }
    }

    /// With input reaching the PC: let go of what is down after all, by
    /// `send`, going by `is_down`, asked by virtual key. How many that was.
    template <typename IsDown, typename Send>
    int Look(IsDown is_down, Send send) {
        std::lock_guard<std::mutex> guard(lock_);
        int sent = 0;
        for (Doubt& doubt : doubts_) {
            if (!is_down(doubt.key)) {
                ++doubt.seen_up;
                continue;
            }
            doubt.seen_up = 0;
            if (++doubt.tries <= kTries && doubt.dropped) {
                send(doubt.up);
                ++sent;
            }
        }
        doubts_.erase(std::remove_if(doubts_.begin(), doubts_.end(),
                                     [](const Doubt& doubt) {
                                         return doubt.seen_up >= kSeenUp || doubt.tries > kTries
                                                || (doubt.tries > 0 && !doubt.dropped);
                                     }),
                      doubts_.end());
        return sent;
    }

private:
    struct Doubt {
        int key;
        INPUT up;
        bool dropped;   // it may have been: see OutOfReach
        int seen_up;
        int tries;
    };

    void Forget(int key) {
        doubts_.erase(std::remove_if(doubts_.begin(), doubts_.end(),
                                     [key](const Doubt& doubt) { return doubt.key == key; }),
                      doubts_.end());
    }

    mutable std::mutex lock_;
    std::vector<Doubt> doubts_;   // one a key at most
};

}  // namespace solstream::media
