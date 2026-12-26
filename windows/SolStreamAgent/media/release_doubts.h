// release_doubts.h -- keys and buttons let go of, that may still be down.
//
// With a window that runs as administrator in front, Windows drops what this
// host sends and says it was sent: SendInput gives 1, and the key stays down.
// Ctrl+Shift+Esc opened Task Manager as administrator, and the Ctrl and Shift
// let go of over it stayed held at the PC, every click after it a Ctrl-click,
// until somebody pressed them again. Nor can the host see it there and then:
// GetAsyncKeyState says up for every key while such a window is in front.
//
// So what was let go of with such a window in front is looked at once input
// reaches the PC again, and let go of again if it is down after all. Nothing
// else is: a key that is down then is held by a hand at the PC. Nor is one whose
// every press was over such a window too, which never went down.
//
// Apart from input.cpp, which builds only with MSVC, so that updater_tests.cpp
// can check it. Used from the threads that send input and from the watcher.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <algorithm>
#include <array>
#include <mutex>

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
    /// How often one that is found down is let go of: once more, as such a
    /// window can come in front again just before. Down after that, it is a
    /// hand at the PC's own keyboard that holds it.
    static constexpr int kTries = 2;

    /// Before `count` inputs are sent; whether there is a key or a button
    /// among them, and Sent has to be told. What they press is held for a
    /// reason, from before Windows has it, or a look in between would let go
    /// of it.
    bool Sending(const INPUT* inputs, UINT count) {
        std::lock_guard<std::mutex> guard(lock_);
        bool any = false;
        for (UINT i = 0; i < count; ++i) {
            bool up = false;
            Key* key = Find(inputs[i], &up);
            any = any || key;
            if (key && !up) { key->pressed_again = true; }
        }
        return any;
    }

    /// The first `sent` of them were sent, or so Windows says, with a window
    /// in front that is out of reach `before` that, and `after`.
    ///
    /// A press dropped there leaves the key as it was, which may be down from
    /// before: only one that arrived settles a doubt.
    void Sent(const INPUT* inputs, UINT count, UINT sent, bool before, bool after) {
        std::lock_guard<std::mutex> guard(lock_);
        bool up = false;
        // Refused, as on the lock screen, and so not held after all.
        for (UINT i = sent; i < count; ++i) {
            Key* key = Find(inputs[i], &up);
            if (key && !up) { key->pressed_again = false; }
        }
        for (UINT i = 0; i < sent; ++i) {
            Key* key = Find(inputs[i], &up);
            if (!key) { continue; }
            if (!up) {
                if (before && after) {
                    key->pressed_again = true;
                } else {
                    *key = Key{};
                    key->went_down = true;
                }
            } else if (!before && !after) {
                *key = Key{};
            } else if (key->went_down) {
                *key = Key{};
                key->went_down = key->in_doubt = true;
                key->up = inputs[i];
            }
        }
    }

    bool Any() const {
        std::lock_guard<std::mutex> guard(lock_);
        return std::any_of(keys_.begin(), keys_.end(), [](const Key& key) { return key.Due(); });
    }

    /// With input reaching the PC: let go of what is down after all, by
    /// `send`, going by `is_down`, asked by virtual key. How many that was.
    template <typename IsDown, typename Send>
    int Look(IsDown is_down, Send send) {
        std::lock_guard<std::mutex> guard(lock_);
        int sent = 0;
        for (size_t i = 0; i < keys_.size(); ++i) {
            Key& key = keys_[i];
            if (!key.Due()) { continue; }
            if (!is_down((int) i)) {
                if (++key.seen_up >= kSeenUp) { key = Key{}; }
                continue;
            }
            key.seen_up = 0;
            if (++key.tries > kTries) {
                key = Key{};
                continue;
            }
            send(key.up);
            ++sent;
        }
        return sent;
    }

private:
    struct Key {
        /// A press of it arrived, and no release since is sure to have.
        bool went_down = false;
        /// Its last release may have been dropped.
        bool in_doubt = false;
        /// Pressed since, which was dropped or is on its way: left alone until
        /// it is let go of.
        bool pressed_again = false;
        int seen_up = 0;
        int tries = 0;
        INPUT up{};

        bool Due() const { return in_doubt && !pressed_again; }
    };

    /// The key or button of an input, if it is one.
    Key* Find(const INPUT& input, bool* up) {
        const int key = VirtualKeyOf(input, up);
        return key > 0 && key < (int) keys_.size() ? &keys_[(size_t) key] : nullptr;
    }

    mutable std::mutex lock_;
    std::array<Key, 256> keys_{};  // by virtual key
};

}  // namespace solstream::media
