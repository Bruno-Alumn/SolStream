// pass_plan.h — what a session does when a pass of its capture ends.
//
// A pass is one capture and one encoder. It ends because the graphics device,
// the encoder or the display's capture was lost, because the Mac asked for
// another window, because the software encoder has run long enough for hardware
// to be tried again (hardware_return.h), or because the session is over.
//
// A loss is rebuilt after, three times in a minute at the most. Trying hardware
// again is not a loss and must never cost a stream that was running: should it
// fail, the session goes back to the software encoder it came from.
//
// Header-only, with no Windows in it, so the updater's test program can check
// it.

#pragma once

#include "encoder_order.h"

namespace solstream::media {

class PassPlan {
public:
    static constexpr int kRebuilds = 3;
    /// Pictures for this long, and what went before is forgotten.
    static constexpr double kSettledMs = 60000.0;

    enum class Step {
        End,       ///< the session is over
        GiveUp,    ///< it is over because rebuilding has not helped
        Rebuild,   ///< again after a loss, counted: see `Rebuilds`
        BackToSoftware,  ///< again, hardware having failed when it was retried
        Again,     ///< again at once: another target, or to try hardware
    };

    struct PassEnd {
        /// The device, the encoder or the display's capture was lost.
        bool lost = false;
        /// It was the display's capture, which says nothing of the encoder.
        bool display = false;
        /// Another target is wanted.
        bool retarget = false;
        /// Ended by HardwareReturn.
        bool returning = false;
        /// How long it encoded for; negative when it never got that far.
        double encodedMs = -1;
        /// The last encoder that opened was the software one.
        bool software = false;
    };

    Step Next(const PassEnd& end) {
        if (end.encodedMs >= kSettledMs) {
            rebuilds_ = 0;
            onTrial_ = false;
        }
        if (end.software && end.encodedMs >= 0) { softwareHeld_ = true; }
        // A rebuild fails while the driver is still coming back -- no adapter
        // yet, or only the basic display adapter -- and that is the same loss,
        // not a reason to end the session.
        const bool lost = end.lost || (again_ && end.encodedMs < 0);
        again_ = false;
        if (end.retarget) {
            // A driver still coming back is so for the new target too.
            again_ = lost;
            choice_ = avoidHardware_ ? EncoderChoice::SoftwareOnly : EncoderChoice::Any;
            return Step::Again;
        }
        if (end.returning) {
            rebuilds_ = 0;
            again_ = true;
            onTrial_ = true;
            avoidHardware_ = false;
            choice_ = EncoderChoice::Any;
            return Step::Again;
        }
        if (!lost) { return Step::End; }
        // It was the software encoder that opened, and was lost: that says
        // nothing of hardware.
        if (end.software && end.encodedMs >= 0) { onTrial_ = false; }
        if (onTrial_ && !end.display) {
            onTrial_ = false;
            avoidHardware_ = true;
            again_ = true;
            choice_ = EncoderChoice::SoftwareOnly;
            return Step::BackToSoftware;
        }
        if (rebuilds_ >= kRebuilds) {
            // Hardware lost what software was carrying a moment ago, the Mac
            // having asked for another window in between.
            if (softwareHeld_ && !avoidHardware_ && !end.software && !end.display) {
                avoidHardware_ = true;
                again_ = true;
                choice_ = EncoderChoice::SoftwareOnly;
                return Step::BackToSoftware;
            }
            return Step::GiveUp;
        }
        ++rebuilds_;
        again_ = true;
        // Hardware is waited for until the last try: it opens a second or two
        // after a driver reset. Not when the picture that was lost came from
        // the software encoder: this PC's hardware one would not open to begin
        // with, and waiting for it cost two failed rebuilds, over three
        // seconds, each time. It is still tried first. A session software has
        // carried is given it for the last try, or hardware that opens and
        // fails each time would end it.
        const bool last = rebuilds_ >= kRebuilds;
        if (last && softwareHeld_) { avoidHardware_ = true; }
        choice_ = avoidHardware_ ? EncoderChoice::SoftwareOnly
                : !last && !end.software ? EncoderChoice::WaitForHardware
                                                         : EncoderChoice::Any;
        return Step::Rebuild;
    }

    /// Which encoders the next pass may open.
    EncoderChoice Choice() const { return choice_; }
    int Rebuilds() const { return rebuilds_; }

private:
    int rebuilds_ = 0;
    /// This pass follows a loss or a try, so one that never encodes is a loss.
    bool again_ = false;
    /// Hardware was gone back to and has not held for a minute yet.
    bool onTrial_ = false;
    /// The session has run on the software encoder.
    bool softwareHeld_ = false;
    /// It failed then, or for a third time: not until it is gone back to again.
    bool avoidHardware_ = false;
    EncoderChoice choice_ = EncoderChoice::Any;
};

}  // namespace solstream::media
