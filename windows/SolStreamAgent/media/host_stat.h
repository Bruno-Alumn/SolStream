// host_stat.h — the host's own report to the Mac, ten times a second.
//
//   off  w  field
//    0   1  type = 0x41
//    1   1  conditions, the kHost* bits below
//    2   2  how often this session has let go of all the Mac held, big-endian
//    4   4  the highest input sequence applied with none missing, big-endian
//    8   8  microseconds since the session started, big-endian
//
// The conditions are what the PC knows and the Mac cannot see: that a stream
// is silent because the PC has nothing to play sound on, or slow because the
// encoder is running on the processor. They used to reach the log and nowhere
// else. Every host before them sent zero there, and every Mac before them
// reads bytes 4 to 7 alone, so neither end has to ask what the other knows.
//
// The count goes up when the Mac is heard again after a silence too long for
// its input (silent_client.h). It presses again what the hand still holds. A
// count and not an event, as a report can be lost.
//
// Header-only, with nothing of the media path in it, so the updater's test
// program can check the layout: session.cpp builds only with MSVC.

#pragma once

#include <cstddef>
#include <cstdint>

#include "smt.h"

namespace solstream::media {

enum : unsigned char {
    /// The Mac asked for sound and this PC has had no output device to
    /// capture it from for kNoDeviceMs. See audio_reopen.h.
    kHostNoSoundDevice = 0x01,
    /// The picture is encoded by Windows' software H.264 encoder.
    kHostSoftwareEncoder = 0x02,
};

constexpr size_t kHostStatBytes = 16;

inline void PackHostStat(unsigned char (&out)[kHostStatBytes], bool noSoundDevice,
                         bool softwareEncoder, uint16_t lettingsGo,
                         uint32_t inputAck, uint64_t clockUs) {
    out[0] = smt::kTypeHostStat;
    out[1] = (unsigned char) ((noSoundDevice ? kHostNoSoundDevice : 0)
                              | (softwareEncoder ? kHostSoftwareEncoder : 0));
    smt::PutBE(out + 2, lettingsGo, 2);
    smt::PutBE(out + 4, inputAck, 4);
    smt::PutBE(out + 8, clockUs, 8);
}

}  // namespace solstream::media
