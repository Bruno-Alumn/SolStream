// hardware_return.h — going back to the hardware encoder from the software one.
//
// After a driver reset the hardware encoder can be gone for longer than a
// rebuild waits for it, or the Mac opens a new session meanwhile, which waits
// for nothing. Either way the software encoder took over and was kept for the
// rest of the session: more of the PC's processor, and a worse picture for the
// same bitrate, long after the hardware one was back.
//
// So where hardware has worked before in this run of the host, it is tried
// again after a while. Each try is a short break in the picture, so there are
// few of them, further and further apart, and no more until hardware has held
// for a minute: it may be in use by another program, or gone for good.
//
// Header-only, with no Windows in it, so the updater's test program can check
// it.

#pragma once

#include <mutex>

namespace solstream::media {

class HardwareReturn {
public:
    /// How long the software encoder runs before each try.
    static constexpr double kAfterMs[] = {10000.0, 60000.0, 300000.0};
    static constexpr int kTries = 3;
    /// Encoding for this long, hardware has worked; for this long, it holds.
    static constexpr double kWorkedMs = 10000.0;
    static constexpr double kHeldMs = 60000.0;

    /// Look at a pass that has been encoding for `encodingMs`, in `software` or
    /// not. True when it is to end now and hardware be tried again.
    bool Look(bool software, double encodingMs) {
        std::lock_guard<std::mutex> guard(lock_);
        if (!software) {
            worked_ = worked_ || encodingMs >= kWorkedMs;
            if (encodingMs >= kHeldMs) { tries_ = 0; }
            return false;
        }
        if (!worked_ || tries_ >= kTries || encodingMs < kAfterMs[tries_]) { return false; }
        ++tries_;
        return true;
    }

private:
    /// Shared by the sessions of a run, which can overlap for a moment.
    std::mutex lock_;
    bool worked_ = false;
    int tries_ = 0;
};

}  // namespace solstream::media
