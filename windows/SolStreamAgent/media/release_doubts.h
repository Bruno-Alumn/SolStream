// release_doubts.h -- keys and buttons let go of, that may still be down.
//
// With a window that runs as administrator in front, Windows drops what this
// host sends and says it was sent: SendInput gives 1, and the key stays down.
// Ctrl+Shift+Esc opened Task Manager as administrator, and the Ctrl and Shift
// let go of over it stayed held at the PC, every click after it a Ctrl-click,
// until somebody pressed them again. Nor can the host see it there and then:
// GetAsyncKeyState says up for every key while such a window is in front.
//
// A lock screen or a Windows prompt refuses the release outright. The Mac's next
// input tries it again, but the session may have been the last for days.
//
// So what was let go of with either in front is looked at once input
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

#include "../integrity.h"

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
    /// How often a key is let go of again without it being sure that this
    /// arrived. Down after that, it is a hand at the PC's own keyboard that
    /// holds it.
    static constexpr int kTries = 2;

    /// Before `count` inputs are sent; whether there is a key or a button
    /// among them, and Sent has to be told. What they press is held for a
    /// reason, from before Windows has it, or a look in between would let go
    /// of it.
    bool Sending(const INPUT* inputs, UINT count) {
        std::lock_guard<std::mutex> guard(lock_);
        bool any = false;
        bool up = false;
        for (UINT i = 0; i < count; ++i) {
            if (Key* key = Find(inputs[i], &up)) {
                any = true;
                key->was_pressed_again = key->pressed_again;
            }
        }
        for (UINT i = 0; i < count; ++i) {
            Key* key = Find(inputs[i], &up);
            if (key && !up) { key->pressed_again = true; }
        }
        return any;
    }

    /// The first `sent` of them were sent, or so Windows says, with a window
    /// in front that this reached so `before` that, and `after`.
    ///
    /// A press dropped there leaves the key as it was, which may be down from
    /// before: only one that arrived settles a doubt.
    void Sent(const INPUT* inputs, UINT count, UINT sent, Reach before, Reach after) {
        std::lock_guard<std::mutex> guard(lock_);
        const bool arrived = before == Reach::kYes && after == Reach::kYes;
        const bool dropped = before == Reach::kNo && after == Reach::kNo;
        for (UINT i = 0; i < count; ++i) {
            bool up = false;
            bool first_up = false;
            Key* key = Find(inputs[i], &up);
            // Once for a key: how it ends, and how it began.
            if (!key || !IsLastOfItsKey(inputs, count, i, &first_up)) { continue; }
            const bool refused = i >= sent;
            if (first_up && !up) {
                // Lifted for a character that does not take it, and put back:
                // still held, or still in doubt.
                key->pressed_again = key->was_pressed_again;
            } else if (!refused && arrived) {
                *key = Key{};
                key->went_down = !up;
            } else if (up && !first_up) {
                // As the Shift of a character typed whole. The key stays what
                // it was: the Mac may be holding it.
                key->pressed_again = key->was_pressed_again;
                // Taken up to its release and no further, it is down.
                if (FirstOfItsKey(inputs, i) < sent && !dropped && !key->went_down) {
                    Doubt(*key, inputs[i]);
                }
            } else if (up) {
                key->pressed_again = false;
                // Refused as well: InputInjector owes it, but to the next input
                // of a Mac, and with the Mac gone Ctrl stayed down at the PC.
                if (key->went_down) { Doubt(*key, inputs[i]); }
            } else if (refused) {
                key->pressed_again = key->was_pressed_again;
            } else if (!dropped) {
                *key = Key{};
                key->went_down = true;
            }
        }
    }

    bool Any() const {
        std::lock_guard<std::mutex> guard(lock_);
        return std::any_of(keys_.begin(), keys_.end(), [](const Key& key) { return key.Due(); });
    }

    /// With input reaching the PC: let go of what is down after all, by
    /// `send`, going by `is_down`, asked by virtual key. How many that was.
    ///
    /// Settled at once when input still `reaches` it afterwards: a hand at the
    /// PC may press the key next. Otherwise what was asked and sent may be
    /// worth nothing, as a window can come in front just before, which has
    /// every key look up.
    template <typename IsDown, typename Send, typename Reaches>
    int Look(IsDown is_down, Send send, Reaches reaches) {
        std::lock_guard<std::mutex> guard(lock_);
        int sent = 0;
        for (size_t i = 0; i < keys_.size(); ++i) {
            Key& key = keys_[i];
            if (key.Due() && is_down((int) i)) {
                send(key.up);
                ++key.tries;
                ++sent;
            }
        }
        const bool sure = reaches();
        for (Key& key : keys_) {
            if (key.Due() && (sure || key.tries >= kTries)) { key = Key{}; }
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
        /// The same before what is being sent now.
        bool was_pressed_again = false;
        int tries = 0;
        INPUT up{};

        bool Due() const { return in_doubt && !pressed_again; }
    };

    /// The key or button of an input, if it is one.
    Key* Find(const INPUT& input, bool* up) {
        const int key = VirtualKeyOf(input, up);
        return key > 0 && key < (int) keys_.size() ? &keys_[(size_t) key] : nullptr;
    }

    static void Doubt(Key& key, const INPUT& up) {
        key.went_down = key.in_doubt = true;
        key.up = up;
    }

    /// Whether an input is the last of its key among those sent as one, and
    /// whether the first of them lets go of it.
    static bool IsLastOfItsKey(const INPUT* inputs, UINT count, UINT index, bool* first_up) {
        bool up = false;
        const int key = VirtualKeyOf(inputs[index], &up);
        for (UINT i = index + 1; i < count; ++i) {
            if (VirtualKeyOf(inputs[i], &up) == key) { return false; }
        }
        for (UINT i = 0; i <= index; ++i) {
            if (VirtualKeyOf(inputs[i], first_up) == key) { break; }
        }
        return true;
    }

    /// Where the key of an input first comes among them.
    static UINT FirstOfItsKey(const INPUT* inputs, UINT index) {
        bool up = false;
        const int key = VirtualKeyOf(inputs[index], &up);
        for (UINT i = 0; i < index; ++i) {
            if (VirtualKeyOf(inputs[i], &up) == key) { return i; }
        }
        return index;
    }

    mutable std::mutex lock_;
    std::array<Key, 256> keys_{};  // by virtual key
};

}  // namespace solstream::media
