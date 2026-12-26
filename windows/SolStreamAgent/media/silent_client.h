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

namespace solstream::media {

/// How long a silent Mac's keys and buttons stay down. A Mac sends feedback
/// twenty times a second, so it is gone long before this. But one that hears
/// nothing either gives this host up after 5 s and opens a new session, which
/// presses what the hand still holds: at 3 s, a gap in the Wi-Fi of between
/// the two stopped a game walking with W still held.
constexpr double kHeldThroughSilenceMs = 6000.0;

/// A silence after which input may have been given up on the Mac: no longer
/// than MediaClient.owedNanos.
constexpr double kInputLostAfterMs = 5000.0;

class SilentClient {
public:
    /// The socket was found empty, `ms` after the client was last heard.
    /// True once in a silence: let go of what it holds.
    bool Quiet(double ms) {
        if (ms > kInputLostAfterMs) { inputLost_ = true; }
        if (letGo_ || ms <= kHeldThroughSilenceMs) { return false; }
        letGo_ = true;
        return true;
    }

    /// The client was heard. True when that ends a silence too long for its
    /// input: let go of what it holds, and have it say again what that is.
    bool Heard() {
        const bool lost = inputLost_;
        inputLost_ = letGo_ = false;
        return lost;
    }

private:
    bool inputLost_ = false;
    bool letGo_ = false;
};

}  // namespace solstream::media
