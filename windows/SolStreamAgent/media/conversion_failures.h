// conversion_failures.h -- when pictures that will not convert are the
// encoder's failure.
//
// Apart from encoder.cpp, which builds only with MSVC, so that
// updater_tests.cpp can check it.

#pragma once

namespace solstream::media {

/// How many frames in a row the video processor may fail to convert before
/// that is the encoder's failure. Each was only dropped, and none reached the
/// encoder, so nothing was waited for either: the picture stood still for as
/// long as the session lasted.
constexpr int kUnconvertedFrames = 20;

/// The run of them. For one thread.
class ConversionFailures {
public:
    /// A frame that was converted, or an encoder started afresh.
    void Worked() { inARow_ = 0; }

    /// One that was not. True once in a run: the encoder is to be rebuilt.
    bool Failed() { return ++inARow_ == kUnconvertedFrames; }

private:
    int inARow_ = 0;
};

}  // namespace solstream::media
