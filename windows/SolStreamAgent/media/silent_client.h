// silent_client.h — what the PC does with held keys when the Mac goes quiet.
//
// Two different things are wrong with a silence, and each has its time.
//
// A Mac that is gone -- crashed, asleep, off the network -- leaves what it held
// down on the PC, so that is let go of while the silence lasts.
//
// And a Mac that is back may have given input up unsaid. It carries the last
// word on each key for MediaClient.owedNanos, 5 s, and then drops it: W let go
// of as the silence began was held here for good once the Mac was heard again
// before the keys were let go of. Nor does it know that they were let go of,
// when only the way here was cut and it heard this PC all along. So after such
// a silence nothing is held, and the Mac is told so in the host's report
// (host_stat.h); it presses again what the hand still holds.
//
// Header-only, with nothing of the media path in it, so the updater's test
// program can check it: session.cpp builds only with MSVC.

#pragma once

#include <cstdint>

namespace solstream::media {

/// How long a silent Mac's keys and buttons stay down. A Mac sends feedback
/// twenty times a second, so it is gone long before this. But one that hears
/// nothing either gives this host up after 5 s and opens a new session, which
/// presses what the hand still holds: at 3 s, a gap in the Wi-Fi of between
/// the two stopped a game walking with W still held.
constexpr double kHeldThroughSilenceMs = 6000.0;

/// A silence after which input may have been given up on the Mac: a little
/// shorter than MediaClient.owedNanos, for the last packet of it on its way.
constexpr double kInputLostAfterMs = 4800.0;

class SilentClient {
public:
    /// The socket was found empty, `ms` after the client was last heard.
    /// True once in a silence: let go of what it holds.
    bool Quiet(double ms) {
        if (letGo_ || ms <= kHeldThroughSilenceMs) { return false; }
        letGo_ = true;
        return true;
    }

    /// The client was heard, `ms` after the last time. True when that was too
    /// long for its input: let go of what it holds, and have it say again
    /// what that is. By the gap itself, not by what `Quiet` last saw of it:
    /// the socket is found empty five times a second, and a gap ending
    /// between two of those looked up to a fifth of a second shorter.
    bool Heard(double ms) {
        letGo_ = false;
        return ms > kInputLostAfterMs;
    }

private:
    bool letGo_ = false;
};

/// The modifiers a key needs that were let go of with the rest.
///
/// A shortcut pressed in the silence comes with the first packet after it,
/// and the Mac presses Ctrl again only once it has been told: C came alone,
/// and was typed over what it was to copy. Every key says the modifiers it is
/// pressed with, so until the Mac has said each anew, a key is given those
/// that are missing for as long as it takes to press it.
class LostModifiers {
public:
    static constexpr unsigned char kShift = 0x01, kControl = 0x02, kAlt = 0x04;

    void LetGo() { lost_ = kShift | kControl | kAlt; }
    void Reset() { lost_ = 0; }

    /// Which to press around this key event. `key` is a set-1 scan code as
    /// kInputKeyScan has it, or with `scan` false a virtual key.
    unsigned char Needed(uint16_t key, bool scan, bool down, unsigned char modifiers) {
        const unsigned char is = Modifier(key, scan);
        if (is != 0) {
            // The Mac's word on this one, from here on.
            lost_ = (unsigned char) (lost_ & ~is);
            return 0;
        }
        return down ? (unsigned char) (modifiers & lost_) : (unsigned char) 0;
    }

private:
    static unsigned char Modifier(uint16_t key, bool scan) {
        if (scan) {
            switch (key) {
                case 0x2A: case 0x36: return kShift;
                case 0x1D: case 0xE01D: return kControl;
                case 0x38: case 0xE038: return kAlt;
                default: return 0;
            }
        }
        switch (key) {
            case 0x10: case 0xA0: case 0xA1: return kShift;
            case 0x11: case 0xA2: case 0xA3: return kControl;
            case 0x12: case 0xA4: case 0xA5: return kAlt;
            default: return 0;
        }
    }

    unsigned char lost_ = 0;
};

}  // namespace solstream::media
