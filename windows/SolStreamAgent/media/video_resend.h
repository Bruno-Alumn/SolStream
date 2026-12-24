// video_resend.h — sending again the parts of a picture the Mac says it lost.
//
// One lost datagram used to spoil its picture and every picture after it until
// a new keyframe, which is the largest picture there is and so the likeliest
// to lose one too. The Mac now names the bytes it is missing, and they are cut
// again from pictures kept for about a second after they were sent.
//
// The request, type 0x42, inside the AEAD like everything else:
//
//   off  w  field
//    0   1  type = 0x42
//    1   1  how many ranges follow, 1 to 32
//    2   2  reserved, zero
//   then for each range:
//    0   4  frameId
//    4   3  the first missing byte
//    7   3  the byte after the last missing one, or 0xFFFFFF for "to the end":
//           a Mac that lost a picture's last datagram does not know its length
//
// What goes out for it is an ordinary video fragment with kFlagResent set,
// sealed afresh under the next packet counter: it is a new packet that says
// something old, never an old packet sent twice.
//
// The pictures are kept as they were coded, not as datagrams, so a kept one
// costs nothing but its memory -- it is moved here rather than copied -- and
// can be cut to whatever the interface takes by the time it is asked for.
//
// Nothing here may let a bad path be made worse, or a Mac gone wrong turn a
// request of 14 bytes into a flood. So a picture is sent again at most about
// once over, all of it together at most a quarter of the stream's own
// bitrate, and what is over either is not sent: the Mac gives up on the
// picture and asks for a keyframe, as it always did.
//
// Header-only, with no Windows in it, so the updater's test program can check
// it: session.cpp builds only with MSVC. Not thread-safe: all of VideoResender
// belongs to the sender thread.

#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <utility>
#include <vector>

#include "video_payload.h"

namespace solstream::media {

/// "To the end of the picture", and the most a three-byte offset can say.
constexpr uint32_t kResendToEnd = 0xFFFFFF;
constexpr size_t kResendHeader = 4;
constexpr size_t kResendRangeBytes = 10;
constexpr size_t kMaxResendRanges = 32;

/// Bytes [start, end) of one picture.
struct ResendRange {
    uint32_t frameId = 0;
    uint32_t start = 0;
    uint32_t end = 0;
};

/// Read a request's plaintext. Returns how many ranges it names, or 0 for one
/// that is not as laid out above, of which nothing is taken.
inline size_t ParseResendRequest(const unsigned char* plaintext, size_t length,
                                 ResendRange (&out)[kMaxResendRanges]) {
    if (length < kResendHeader) { return 0; }
    const size_t count = plaintext[1];
    if (count == 0 || count > kMaxResendRanges
        || length < kResendHeader + count * kResendRangeBytes) {
        return 0;
    }
    const auto read = [](const unsigned char* p, int width) {
        uint32_t value = 0;
        for (int i = 0; i < width; ++i) { value = (value << 8) | p[i]; }
        return value;
    };
    for (size_t i = 0; i < count; ++i) {
        const unsigned char* at = plaintext + kResendHeader + i * kResendRangeBytes;
        out[i] = {read(at, 4), read(at + 4, 3), read(at + 7, 3)};
        if (out[i].start >= out[i].end) { return 0; }
    }
    return count;
}

/// A picture on its way out, or kept after it.
struct SentVideo {
    std::vector<unsigned char> bytes;
    uint32_t frameId = 0;
    uint32_t captureUs = 0;
    bool isIdr = false;
    /// How much of it has gone out. A keyframe can be asked about while its
    /// later part is still waiting for the pacer, and that part is not lost.
    size_t sent = 0;
    /// How much of it has gone out again.
    size_t resent = 0;
    /// When any of it last went out for the first time.
    double sentAtMs = 0.0;
};

class VideoResender {
public:
    /// How long a picture is kept. The Mac gives up on one within a quarter of
    /// a second, or a round trip and a bit where that is longer, so a request
    /// later than this is for something it no longer wants.
    static constexpr double kKeepMs = 1000.0;
    /// And how many bytes of them, the newest always being kept: a second at
    /// 64 Mbit/s, more than any setting the Mac offers.
    static constexpr size_t kKeepBytes = 8u << 20;
    /// Ranges waiting to be sent again. A request holds 32.
    static constexpr size_t kMaxAsked = 128;
    /// A picture of one datagram may be sent again this often; a larger one,
    /// as many bytes as it has.
    static constexpr size_t kSmallPictureTries = 4;

    /// A piece of a kept picture to send now. `video` is good until the next
    /// call to Keep or Reset.
    struct Piece {
        const SentVideo* video = nullptr;
        size_t offset = 0;
        size_t length = 0;
    };

    /// A new session: nothing kept, nothing asked. `on` is whether the Mac
    /// said it would ask; without it nothing is kept or sent again.
    void Reset(bool on, unsigned bitsPerSecond) {
        kept_.clear();
        asked_.clear();
        keptBytes_ = 0;
        on_ = on;
        refused_ = 0;
        // A quarter of the encoder's target, and never more than half a second
        // of it at once. The pacer runs at twice the target, so new pictures
        // keep at least seven eighths of it.
        bytesPerMs_ = (double) bitsPerSecond / 4.0 / 8000.0;
        allowanceCap_ = bytesPerMs_ * 500.0;
        allowance_ = allowanceCap_;
        refilledAtMs_ = 0.0;
    }

    bool On() const { return on_; }

    /// Keep a picture that is about to be sent, and let go of the oldest. The
    /// reference is good until the next call to Keep or Reset.
    SentVideo& Keep(SentVideo video, double nowMs) {
        video.sentAtMs = nowMs;
        keptBytes_ += video.bytes.size();
        kept_.push_back(std::move(video));
        while (kept_.size() > 1
               && (keptBytes_ > kKeepBytes || nowMs - kept_.front().sentAtMs > kKeepMs)) {
            keptBytes_ -= kept_.front().bytes.size();
            kept_.pop_front();
        }
        return kept_.back();
    }

    /// The Mac is missing this. Nothing it is already owed is owed twice.
    void Ask(const ResendRange& range) {
        if (!on_ || range.start >= range.end) { return; }
        for (const ResendRange& owed : asked_) {
            if (owed.frameId == range.frameId && owed.start <= range.start
                && range.end <= owed.end) {
                return;
            }
        }
        if (asked_.size() >= kMaxAsked) {
            ++refused_;
            return;
        }
        asked_.push_back(range);
    }

    /// The next piece to send again, of at most `payload` bytes, or false when
    /// there is none. The caller sends what it is given.
    bool Next(size_t payload, double nowMs, Piece& piece) {
        while (!asked_.empty()) {
            ResendRange& range = asked_.front();
            SentVideo* video = Find(range.frameId);
            if (!video || nowMs - video->sentAtMs > kKeepMs) {
                ++refused_;
                asked_.pop_front();
                continue;
            }
            const size_t end = (std::min)((size_t) range.end, video->sent);
            if (range.start >= end) {   // the rest has not gone out even once
                asked_.pop_front();
                continue;
            }
            const size_t length = (std::min)(payload, end - range.start);
            if (video->resent + length
                    > (std::max)(video->bytes.size(), kSmallPictureTries * payload)
                || !Spend(length + (size_t) kVideoDatagramOverhead, nowMs)) {
                ++refused_;
                asked_.pop_front();
                continue;
            }
            piece = {video, range.start, length};
            video->resent += length;
            range.start += (uint32_t) length;
            if (range.start >= end) { asked_.pop_front(); }
            return true;
        }
        return false;
    }

    /// Ranges not sent again, or not to their end: over a limit, or for a
    /// picture no longer kept.
    uint64_t Refused() const { return refused_; }
    size_t KeptBytes() const { return keptBytes_; }
    size_t KeptPictures() const { return kept_.size(); }

private:
    SentVideo* Find(uint32_t frameId) {
        // From the newest: what is asked for is nearly always recent.
        for (auto video = kept_.rbegin(); video != kept_.rend(); ++video) {
            if (video->frameId == frameId) { return &*video; }
        }
        return nullptr;
    }

    bool Spend(size_t bytes, double nowMs) {
        if (nowMs > refilledAtMs_) {
            allowance_ = (std::min)(allowanceCap_,
                                    allowance_ + (nowMs - refilledAtMs_) * bytesPerMs_);
            refilledAtMs_ = nowMs;
        }
        if (allowance_ < (double) bytes) { return false; }
        allowance_ -= (double) bytes;
        return true;
    }

    std::deque<SentVideo> kept_;
    std::deque<ResendRange> asked_;
    size_t keptBytes_ = 0;
    bool on_ = false;
    uint64_t refused_ = 0;
    double bytesPerMs_ = 0.0;
    double allowanceCap_ = 0.0;
    double allowance_ = 0.0;
    double refilledAtMs_ = 0.0;
};

}  // namespace solstream::media
