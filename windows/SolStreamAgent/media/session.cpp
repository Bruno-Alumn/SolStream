#include "session.h"

#include <winsock2.h>
#include <ws2tcpip.h>
#include <mstcpip.h>
#include <iphlpapi.h>

#include "capture.h"
#include "encoder.h"
#include "hardware_return.h"
#include "host_stat.h"
#include "input.h"
#include "silent_client.h"
#include "smt.h"
#include "audio.h"
#include "log.h"
#include "media_foundation.h"
#include "overflow_gate.h"
#include "receive_errors.h"
#include "video_payload.h"
#include "video_resend.h"

// The Windows SDK's mstcpip.h has it; mingw's, which only checks the syntax
// here, does not.
#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif
#ifndef SIO_UDP_NETRESET
#define SIO_UDP_NETRESET _WSAIOW(IOC_VENDOR, 15)
#endif
static_assert(solstream::media::kWsaMessageTooBig == WSAEMSGSIZE);
static_assert(solstream::media::kWsaConnectionReset == WSAECONNRESET);
static_assert(solstream::media::kWsaNetReset == WSAENETRESET);
static_assert(solstream::media::kWsaTimedOut == WSAETIMEDOUT);

#include <mfapi.h>
#include <timeapi.h>
#include <winrt/Windows.Foundation.h>

#include <atomic>
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "iphlpapi.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "strmiids.lib")
#pragma comment(lib, "windowsapp.lib")
#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")


namespace solstream::media {
namespace {

/// A display's device name (\\.\DISPLAY3), which outlives its handle: a
/// driver update or a display reset hands out new HMONITORs, and a recovery
/// pass that reused the old one failed to capture the very display it was
/// recovering. Empty for a handle Windows no longer knows.
std::wstring MonitorDevice(HMONITOR monitor) {
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    return monitor && GetMonitorInfoW(monitor, &info) ? std::wstring(info.szDevice)
                                                     : std::wstring();
}

/// The display with that device name now, or null.
HMONITOR MonitorByDevice(const std::wstring& device) {
    struct Search {
        const std::wstring* wanted;
        HMONITOR found = nullptr;
    } search{&device};
    EnumDisplayMonitors(nullptr, nullptr,
        [](HMONITOR monitor, HDC, LPRECT, LPARAM param) -> BOOL {
            auto* state = reinterpret_cast<Search*>(param);
            MONITORINFOEXW info{};
            info.cbSize = sizeof(info);
            if (GetMonitorInfoW(monitor, &info) && *state->wanted == info.szDevice) {
                state->found = monitor;
                return FALSE;
            }
            return TRUE;
        },
        reinterpret_cast<LPARAM>(&search));
    return search.found;
}

// video_payload.h has no Windows in it, so its numbers are checked here.
static_assert(kMaxVideoPayload == smt::kMaxPlaintext - kVideoHeader);
static_assert(kVideoDatagramOverhead == 28 + smt::kOverhead + kVideoHeader);
// Nor video_resend.h: a full request fits one datagram.
static_assert(kResendHeader + kMaxResendRanges * kResendRangeBytes <= smt::kMaxPlaintext);

/// The MTU of the interface Windows would send to `to` through, or 0 when it
/// cannot be told.
unsigned long InterfaceMtuTowards(const sockaddr_in& to) {
    sockaddr_in destination = to;
    DWORD index = 0;
    if (GetBestInterfaceEx((sockaddr*) &destination, &index) != NO_ERROR) {
        return 0;
    }
    MIB_IPINTERFACE_ROW row;
    InitializeIpInterfaceEntry(&row);
    row.Family = AF_INET;
    row.InterfaceIndex = index;
    if (GetIpInterfaceEntry(&row) != NO_ERROR) {
        return 0;
    }
    return row.NlMtu;
}

constexpr size_t kSendQueueDepth = 24;
/// Silence from the client for this long ends the session. Without it a Mac
/// that goes away leaves an encoder running and a window being captured, with
/// nothing on the host to say so.
constexpr int kSilenceTimeoutMs = 15000;

LARGE_INTEGER g_frequency{};

long long Now() {
    LARGE_INTEGER now{};
    QueryPerformanceCounter(&now);
    return now.QuadPart;
}

double MillisBetween(long long from, long long to) {
    return (double) (to - from) * 1000.0 / (double) g_frequency.QuadPart;
}

/// "the whole pc", or "1 app" and so on, for the five-second line.
std::string AudioFromLabel(int apps) {
    if (apps < 0) { return "from the whole pc"; }
    return "from " + std::to_string(apps) + (apps == 1 ? " app" : " apps");
}

struct Picture {
    std::vector<unsigned char> bytes;
    uint32_t frameId = 0;
    bool isIdr = false;
    long long capturedAt = 0;
};

}  // namespace

struct MediaSession::Impl {
    SOCKET socket = INVALID_SOCKET;
    sockaddr_in peer{};
    bool havePeer = false;
    std::mutex peerLock;

    smt::Direction toClient, fromClient;
    smt::ReplayWindow replay;
    unsigned char sessTag = 0;
    std::mutex sealLock;    ///< video, audio and stats all seal on this direction

    MediaConfig config;
    // Built fresh for every capture pass and destroyed at the end of it.
    //
    // They used to be members that outlived a session, and the second session
    // on the same agent failed with "the hardware encoder would not open": the
    // first pass's D3D11 device was still alive inside the capture, holding the
    // resources the encoder wanted. A clean slate per pass is one line and
    // removes the whole class.
    //
    // Shared rather than unique, and never dereferenced from another thread
    // without taking a copy under `mediaLock` first. The capture thread destroys
    // both at the end of a pass while the sender thread's five-second report,
    // the receive thread's keyframe request and StatsJson on the agent's command
    // thread are all asking them for counters -- and a null check on a pointer
    // another thread is in the middle of clearing proves nothing.
    //
    // A reader's copy keeps the object alive while it is being read. The
    // encoder's resources still go at the end of the pass, because the pass
    // calls Close() itself; the capture's D3D11 device does not, since Capture
    // frees that in its destructor rather than in Stop(), so a reader that is
    // slow to let go of its copy delays it. Every reader here lets go within one
    // snprintf or one log line, and the next pass has to capture a frame before
    // it opens an encoder. That is a different situation from the paragraph
    // above, which is about a device that outlived an entire session.
    mutable std::mutex mediaLock;
    std::shared_ptr<Capture> capture;
    std::shared_ptr<Encoder> encoder;
    AudioCapture audio;
    InputInjector input;

    std::atomic<bool> running{false};
    std::thread captureThread, senderThread, receiveThread, audioThread;
    /// Held for the whole of Stop. The client thread stops the session when its
    /// Mac goes away and the host stops it on the way out, and those can
    /// coincide; two threads joining one std::thread is std::terminate. The
    /// second caller now waits, then finds nothing left to stop.
    std::mutex stopLock;
    /// Stop, with stopLock already held: Start's way in, and Stop's.
    void StopLocked();

    std::mutex queueLock;
    std::condition_variable queueReady;
    std::deque<Picture> queue;
    /// What the Mac has asked for again and the sender has not yet looked at.
    /// Under `queueLock`, so that one condition wakes the sender for either.
    std::vector<ResendRange> resendAsks;
    /// Under `queueLock`, and new for each pass.
    OverflowGate overflowGate;
    /// The frame id the next pass's encoder starts at. The ids run on across a
    /// retarget rather than starting again, because the Mac keeps the ids it
    /// has finished and is not told that a pass ended: see feed_ledger.h. The
    /// capture thread's alone; Start sets it before that thread exists.
    uint32_t nextFrameId = 1;

    long long startedAt = 0;
    /// Written by the receive thread on every datagram that authenticates and
    /// read by the sender thread on every pass of its loop, so it is atomic
    /// rather than a plain long long. The two threads disagreeing by one
    /// datagram about when the client was last heard from costs nothing; a
    /// non-atomic 64-bit value written and read at once is undefined behaviour
    /// whatever the hardware happens to do with it.
    std::atomic<long long> lastHeardAt{0};
    /// When the encoder was last asked for a keyframe, which the client's
    /// requests are limited against. The receive thread reads and writes it,
    /// and a send-queue overflow writes it from an encoder work-queue thread,
    /// so it is atomic for the reason lastHeardAt is.
    std::atomic<long long> lastIdrAt{0};
    /// The most pictures a second the Mac wants while it shows none of them
    /// -- every stream window hidden or minimised -- or 0 for the rate the
    /// session was opened at. Set from the agent's command thread, read by
    /// the capture thread on every pass. See SetFrameRateCap.
    std::atomic<unsigned> rateCap{0};
    /// The last encoder opened is a software one, for the report to the Mac.
    /// Kept between passes, so a retarget does not say otherwise for the
    /// moment there is no encoder. Set by the capture thread, read by the
    /// sender.
    std::atomic<bool> softwareEncoder{false};
    /// How often the client's keys were let go of after a silence; see
    /// silent_client.h.
    std::atomic<uint16_t> lettingsGo{0};
    long long nextSlot = 0;
    double ticksPerByte = 0;
    /// The picture bytes in one video datagram; see video_payload.h. Written
    /// by the receive thread when it learns where the client is, read by the
    /// sender for each picture.
    std::atomic<int> videoPayload{kMaxVideoPayload};

    std::atomic<uint64_t> datagramsSent{0}, bytesSent{0};
    std::atomic<uint64_t> picturesSent{0}, picturesDropped{0};
    /// Keyframes sent and their bytes, for the stats line: the size of an IDR
    /// is what decides how long it occupies the link and how likely it is to
    /// lose a fragment on Wi-Fi.
    std::atomic<uint64_t> idrsSent{0}, idrBytes{0};
    /// The sound's sealed datagrams, apart from the total, so the five-second
    /// line can show what a sound quality costs: at Data saver it is a twentieth
    /// of Lossless, and inside a 20 Mbit/s total that is noise.
    std::atomic<uint64_t> audioBytesSent{0};
    HANDLE pacingTimer = nullptr;
    /// The pictures kept to be sent again in part. The sender thread's alone;
    /// Start resets it before that thread exists.
    VideoResender resender;
    /// Datagrams of video sent again and their sealed bytes, which the totals
    /// above include, the ranges the Mac asked for, and those not sent.
    std::atomic<uint64_t> datagramsResent{0}, bytesResent{0};
    std::atomic<uint64_t> resendsAsked{0}, resendsRefused{0};
    /// The furthest behind its slot any video datagram has left since the last
    /// five-second line. The schedule is absolute, so after a wait that ran
    /// over, everything that fell due meanwhile goes out at once: this is how
    /// long a burst the pacer let through. Sender thread only.
    double pacerLateMs = 0.0;
    std::atomic<uint64_t> datagramsReceived{0}, rejected{0};
    std::atomic<uint64_t> idrRequests{0};
    std::atomic<uint32_t> clientLastFrame{0};
    std::atomic<uint32_t> clientDamaged{0};
    /// Pictures the Mac made whole from what was sent again. Zero from a Mac
    /// that does not ask.
    std::atomic<uint32_t> clientRepaired{0};
    // Capture -> last byte on the wire, which is the figure the whole design is
    // budgeted against and the one nothing has measured until now. Kept as a
    // minimum and a running mean rather than a sample list, because the sender
    // thread must not allocate.
    std::atomic<double> lastGlassToWireMs{0.0};
    std::atomic<double> minGlassToWireMs{1e9};
    std::atomic<double> sumGlassToWireMs{0.0};

    std::atomic<bool> retargetWanted{false};
    /// The highest counter yet from the client, which alone may move the
    /// peer; see ReceiveLoop. Receive thread only, reset with `replay`.
    uint64_t highestCounter = 0;
    bool haveHighestCounter = false;
    /// The client ended the session itself, so it is not told goodbye.
    std::atomic<bool> clientSaidBye{false};
    std::mutex configLock;

    // How the capture thread tells Start whether the session really opened.
    //
    // Everything that can go wrong with the PICTURE goes wrong on that thread --
    // the window vanishing between the pick and the capture, WGC refusing the
    // item, no hardware encoder on the machine -- and all of it used to happen
    // after Start had returned true, so it reached the log and nothing else.
    // Start waits for this, with a bound, and the agent answers
    // "streaming: false" with a reason instead of "streaming: true" followed by
    // silence and a black window on the Mac.
    //
    // Only the FIRST pass reports. A later pass exists because the client
    // retargeted, by which time Start returned long ago and a failure ends the
    // session rather than answers a question.
    std::mutex openLock;
    std::condition_variable openReported;
    bool opened = false;
    std::string openError;   ///< empty means the capture and the encoder are up
    /// The video codec every pass of this session encodes with, and whether
    /// Start has stopped waiting for the first pass. Both under `openLock`.
    ///
    /// Chosen in Start, and changed once at most: from HEVC to H.264, when the
    /// first pass's HEVC encoder will not open. Only while Start is still
    /// waiting, because Start puts this in the reply and the Mac sets its
    /// decoder up from that; once the reply is gone, a pass that cannot open
    /// the codec the Mac was told about fails like any other open, rather
    /// than sending a stream the Mac cannot read.
    VideoCodec codec = VideoCodec::H264;
    bool startGaveUp = false;

    void ReportOpened(std::string error);
    void CaptureLoop();
    void RunCapture();
    /// Set by a pass that ended because the graphics device was lost; see
    /// RunCapture. Capture thread only.
    bool deviceLost = false;
    /// The pass ended because the encoder failed, not the device: rebuilt the
    /// same way, and said as what it was. Capture thread only.
    bool encoderFailed = false;
    /// The pass ended because a display's capture closed while the display is
    /// still there under its name: rebuilt the same way, and said as what it
    /// was. Set with `deviceLost`. Capture thread only.
    bool displayClosed = false;
    /// This pass rebuilds after a loss and is not the last try, so an H.264
    /// hardware encoder that is there but will not open is waited for rather
    /// than swapped for the software one: after a driver reset it opens a
    /// second or two later, and the session would keep the software one to its
    /// end. Capture thread only.
    bool waitForHardware = false;
    /// The pass ended to try the hardware encoder again; see HardwareReturn.
    /// Capture thread only.
    bool returningToHardware = false;
    /// When this pass started encoding, or 0 when it never got that far: a
    /// rebuild that fails before then is retried too. Capture thread only.
    long long encodingSince = 0;
    void SenderLoop();
    void ReceiveLoop();
    void SendPicture(Picture picture);
    void SendFragment(const SentVideo& video, size_t offset, size_t chunk,
                      unsigned char flags);
    bool SendOneResend();
    /// The picture bytes for one datagram. Never more than the plaintext
    /// buffer has room for, whatever was stored.
    size_t VideoPayload() const {
        return (size_t) (std::clamp)(videoPayload.load(), kMinVideoPayload, kMaxVideoPayload);
    }
    size_t SendSealed(const unsigned char* plaintext, size_t length);
    /// sendto failures, said at most every ComplaintLimiter::kQuietMs: with the
    /// network gone every datagram fails, thousands a second. Locked because
    /// the video, audio and receive threads all send; taken only on a failure.
    std::mutex sendComplaintsLock;
    ComplaintLimiter sendComplaints;
    void WaitUntil(long long deadline);
    void HandlePlaintext(const unsigned char* plaintext, size_t length);

    /// Microseconds from the session's start to `at`, a QPC reading.
    long long MicrosSinceStart(long long at) const {
        return (at - startedAt) * 1000000 / g_frequency.QuadPart;
    }
    /// Copies of the two pointers, taken under `mediaLock`. Whoever reads
    /// counters from them holds the copies, and the capture thread can end the
    /// pass in the meantime without destroying what is being read.
    void CopyMedia(std::shared_ptr<Capture>& capturePtr,
                   std::shared_ptr<Encoder>& encoderPtr) const {
        std::lock_guard<std::mutex> guard(mediaLock);
        capturePtr = capture;
        encoderPtr = encoder;
    }
    /// Ask this pass's encoder for a keyframe, through a copy of the pointer:
    /// the pass may be the one the capture thread is closing. With
    /// `countAgainstLimit`, the request is first counted against the client's
    /// request limit -- and only when there is an encoder to ask.
    void AskEncoderForIdr(bool countAgainstLimit) {
        std::shared_ptr<Encoder> encoderPtr;
        {
            std::lock_guard<std::mutex> guard(mediaLock);
            encoderPtr = encoder;
        }
        if (!encoderPtr) { return; }
        if (countAgainstLimit) { lastIdrAt.store(Now()); }
        encoderPtr->RequestIdr();
    }
    /// Destroy both BCrypt key handles, if they exist.
    void DropKeys() {
        if (toClient.key) { BCryptDestroyKey(toClient.key); toClient.key = nullptr; }
        if (fromClient.key) { BCryptDestroyKey(fromClient.key); fromClient.key = nullptr; }
    }
};

// ── Sealing and sending ──────────────────────────────────────────────────────

/// Returns the datagram's size, or 0 when nothing was sent.
size_t MediaSession::Impl::SendSealed(const unsigned char* plaintext, size_t length) {
    unsigned char datagram[smt::kMaxPlaintext + smt::kOverhead];
    size_t total = 0;
    sockaddr_in to{};
    {
        std::lock_guard<std::mutex> guard(peerLock);
        if (!havePeer) { return 0; }
        to = peer;
    }
    {
        std::lock_guard<std::mutex> guard(sealLock);
        total = smt::Seal(toClient, sessTag, plaintext, length, datagram, sizeof(datagram));
    }
    if (total == 0) { return 0; }
    const int sent = sendto(socket, (const char*) datagram, (int) total, 0,
                            (sockaddr*) &to, sizeof(to));
    if (sent == SOCKET_ERROR) {
        const int error = WSAGetLastError();
        uint64_t unsaid = 0;
        std::lock_guard<std::mutex> guard(sendComplaintsLock);
        if (sendComplaints.Allow(GetTickCount64(), unsaid)) {
            Log("[media] sendto failed with %d (%llu more since the last report)",
                error, (unsigned long long) unsaid);
        }
        return 0;
    }
    datagramsSent.fetch_add(1);
    bytesSent.fetch_add(total);
    return total;
}

/// What this run of the host knows of the hardware encoder, across sessions.
HardwareReturn g_hardwareReturn;

/// Wait until `deadline` (QPC ticks) on `timer`, a high-resolution waitable
/// timer, or on 1 ms sleeps where there is none (Windows before 1803).
void WaitOnTimer(HANDLE timer, long long deadline) {
    for (;;) {
        const long long now = Now();
        if (now >= deadline) { return; }
        const long long remainingUs =
            (deadline - now) * 1000000 / g_frequency.QuadPart;
        if (remainingUs < 200) { return; }
        if (timer) {
            LARGE_INTEGER due{};
            due.QuadPart = -(remainingUs * 10);   // relative, in 100 ns units
            if (SetWaitableTimerEx(timer, &due, 0, nullptr, nullptr, nullptr, 0)) {
                WaitForSingleObject(timer, 50);
                continue;
            }
        }
        Sleep(1);
    }
}

void MediaSession::Impl::WaitUntil(long long deadline) {
    // Slept on a high-resolution waitable timer, never spun. The pacing slot is
    // about 300 us per datagram, so the old last-two-milliseconds spin ran for
    // the whole time a frame was being sent -- roughly half of wall time on a
    // core of the host. The timer can wake a little late; the schedule is
    // absolute (nextSlot advances by each datagram's cost, not from "now"), so
    // a late wake sends the next one or two at once and the average rate is
    // unchanged. Anything under 200 us is sent now rather than slept for.
    WaitOnTimer(pacingTimer, deadline);
}

/// Bytes [offset, offset + chunk) of a picture as one datagram, in its slot.
///
/// The same whether they go out for the first time or again: SendSealed takes
/// the next packet counter either way, so no nonce is ever used twice and the
/// Mac's replay window has nothing to forgive.
void MediaSession::Impl::SendFragment(const SentVideo& video, size_t offset, size_t chunk,
                                      unsigned char flags) {
    unsigned char plaintext[smt::kMaxPlaintext];
    plaintext[0] = smt::kTypeVideo;
    if (offset == 0) { flags |= smt::kFlagFrameStart; }
    if (offset + chunk >= video.bytes.size()) { flags |= smt::kFlagFrameEnd; }
    if (video.isIdr) { flags |= smt::kFlagIdr; }
    plaintext[1] = flags;
    plaintext[2] = 0xF0;                 // ltr: unmarked, previous reference
    plaintext[3] = 0;                    // sliceId
    smt::PutBE(plaintext + 4, video.frameId, 4);
    smt::PutBE(plaintext + 8, offset, 3);
    plaintext[11] = 0;                   // parameter-set generation
    smt::PutBE(plaintext + 12, video.captureUs, 4);
    memcpy(plaintext + kVideoHeader, video.bytes.data() + offset, chunk);

    WaitUntil(nextSlot);
    pacerLateMs = (std::max)(pacerLateMs, MillisBetween(nextSlot, Now()));
    const size_t sent = SendSealed(plaintext, kVideoHeader + chunk);
    if (flags & smt::kFlagResent) {
        datagramsResent.fetch_add(1);
        bytesResent.fetch_add(sent);
    }
    // The wire cost of this datagram INCLUDING the IPv4 and UDP headers the
    // path also has to carry.
    nextSlot += (long long)
        ((double) (kVideoHeader + chunk + smt::kOverhead + 28) * ticksPerByte);
}

/// Send one datagram of what the Mac asked for again, in the next slot. False
/// when it is owed nothing.
bool MediaSession::Impl::SendOneResend() {
    if (!resender.On()) { return false; }
    {
        std::lock_guard<std::mutex> guard(queueLock);
        for (const ResendRange& range : resendAsks) { resender.Ask(range); }
        resendAsks.clear();
    }
    VideoResender::Piece piece;
    const bool owed = resender.Next(VideoPayload(), MillisBetween(startedAt, Now()), piece);
    resendsRefused.store(resender.Refused());
    if (owed) { SendFragment(*piece.video, piece.offset, piece.length, smt::kFlagResent); }
    return owed;
}

void MediaSession::Impl::SendPicture(Picture picture) {
    const size_t size = picture.bytes.size();
    if (size == 0) { return; }
    // A fragment says where it sits in three bytes, so a picture of 16 MiB or
    // more cannot be described: sent, its offsets wrapped, the Mac rejected
    // it as damaged and asked for a keyframe -- no smaller -- for ever. Not
    // sent, and said; main.cpp keeps the bitrate per frame well under it.
    if (size > 0xFFFFFF) {
        picturesDropped.fetch_add(1);
        Log("[media] a %zu-byte picture is too large to send; dropped", size);
        return;
    }

    SentVideo video;
    video.bytes = std::move(picture.bytes);
    video.frameId = picture.frameId;
    video.captureUs = (uint32_t) MicrosSinceStart(picture.capturedAt);
    video.isIdr = picture.isIdr;
    // Kept from before its first datagram goes: a large keyframe is asked
    // about while the rest of it is still leaving.
    SentVideo& sending = resender.On()
        ? resender.Keep(std::move(video), MillisBetween(startedAt, Now())) : video;

    // METER TO A RATE, WITH NO FRAME-PERIOD CAP.
    //
    // spike/smt-video measured this: spreading a frame across its own period
    // loses 3.4% of every keyframe, always the keyframe and never a P-frame,
    // because a 240 KB IDR given 16.7 ms bursts at six times the average rate
    // whatever the schedule claims. A frame may not start before it exists; it
    // may finish after its period.
    const long long now = Now();
    if (nextSlot < now) { nextSlot = now; }

    // One size for the whole picture.
    const size_t payload = VideoPayload();
    for (size_t offset = 0; offset < size; offset += payload) {
        const size_t chunk = size - offset < payload ? size - offset : payload;
        // A keyframe at a low rate takes most of a second to pace out, and a
        // session ending meanwhile waited for all of it -- Stop's join with it.
        if (!running.load()) { return; }
        // What the Mac is missing first, since it can show nothing newer until
        // it has it -- but one datagram for one, so that whatever it asks for,
        // a new picture still gets half the slots.
        SendOneResend();
        SendFragment(sending, offset, chunk, 0);
        sending.sent = offset + chunk;
        sending.sentAtMs = MillisBetween(startedAt, Now());
    }
    picturesSent.fetch_add(1);
    if (picture.isIdr) {
        idrsSent.fetch_add(1);
        idrBytes.fetch_add(size);
    }

    // A picture whose capture time is zero is one the encoder emitted for a
    // frame id nothing recorded. Counting it would put the whole time since
    // boot into the mean, which is exactly what the first run reported:
    // "glass->wire mean 511786.4 ms".
    if (picture.capturedAt == 0) { return; }
    const double elapsed = MillisBetween(picture.capturedAt, Now());
    lastGlassToWireMs.store(elapsed);
    if (elapsed < minGlassToWireMs.load()) { minGlassToWireMs.store(elapsed); }
    sumGlassToWireMs.store(sumGlassToWireMs.load() + elapsed);
}

// ── Threads ──────────────────────────────────────────────────────────────────

void MediaSession::Impl::ReportOpened(std::string error) {
    {
        std::lock_guard<std::mutex> guard(openLock);
        if (opened) { return; }
        opened = true;
        openError = std::move(error);
    }
    openReported.notify_all();
}

void MediaSession::Impl::CaptureLoop() {
    try {
        winrt::init_apartment(winrt::apartment_type::multi_threaded);
    } catch (winrt::hresult_error const&) {
        // Already initialised in another mode, which is survivable: the frame
        // pool is created free-threaded and needs no apartment of its own.
    }
    // One pass per target. Re-pointing the capture at another window is a new
    // capture item, a new size and a new parameter set -- which is a new
    // encoder -- so it is done by going round again rather than by pretending
    // an encoder can change its mind.
    // A lost graphics device is recovered the way a retarget is: a fresh pass
    // builds a new capture and a new encoder on a new device. A few times, a
    // second apart -- a driver that keeps failing ends the session instead of
    // spinning on it.
    int recoveries = 0;
    bool recovering = false;
    // What the last rebuild was for, kept across a pass that failed to open --
    // which resets the flags -- so the give-up line names it.
    bool lastCauseEncoder = false;
    bool lastCauseDisplay = false;
    while (running.load()) {
        // Until the last try: see `waitForHardware`. Not when the picture that
        // was lost came from the software encoder: this PC's hardware one would
        // not open to begin with, and waiting for it cost two failed rebuilds,
        // over three seconds, each time. It is still tried first.
        waitForHardware = recovering && recoveries < 3 && !softwareEncoder.load();
        retargetWanted.store(false);
        deviceLost = false;
        encoderFailed = false;
        displayClosed = false;
        returningToHardware = false;
        encodingSince = 0;
        RunCapture();
        // A minute of pictures since the last rebuild starts the count again,
        // so three resets far apart in a long session are three recoveries.
        if (encodingSince != 0 && MillisBetween(encodingSince, Now()) >= 60000.0) {
            recoveries = 0;
        }
        // A rebuild fails while the driver is still coming back -- no adapter
        // yet, or only the basic display adapter -- and that is the same loss,
        // not a reason to end the session.
        const bool rebuildFailed = recovering && encodingSince == 0;
        recovering = false;
        // This pass's cause first, so the line below names the last one.
        if (deviceLost || encoderFailed) {
            lastCauseEncoder = encoderFailed;
            lastCauseDisplay = displayClosed;
        }
        if ((deviceLost || rebuildFailed) && running.load() && !retargetWanted.load()
            && recoveries >= 3) {
            // Said, not left as the session simply ending.
            Log("[media] giving up after 3 rebuilds in a minute (the last: %s); "
                "ending the session",
                lastCauseEncoder ? "the encoder failing"
                    : lastCauseDisplay ? "the display's capture closing"
                                       : "the graphics device being lost");
        }
        if ((deviceLost || rebuildFailed) && running.load() && !retargetWanted.load()
            && recoveries < 3) {
            recovering = true;
            ++recoveries;
            Log(encoderFailed || (rebuildFailed && lastCauseEncoder)
                    ? "[media] rebuilding the encoder after it failed (%d of 3)"
                    : displayClosed || (rebuildFailed && lastCauseDisplay)
                        ? "[media] reopening the capture after the display's closed "
                          "(%d of 3)"
                        : "[media] reopening the capture after losing the graphics "
                          "device (%d of 3)",
                recoveries);
            Sleep(1000);
            continue;
        }
        if (returningToHardware && running.load() && !retargetWanted.load()) {
            // Not a loss, so not counted as one; but a pass that then does not
            // open is one to rebuild after.
            recovering = true;
            continue;
        }
        if (!retargetWanted.load()) {
            break;
        }
    }
    running.store(false);
    // Whatever happened, Start is not left waiting for its bounded timeout. The
    // only way to reach here without a pass having reported is Stop arriving
    // while the first one was still opening.
    ReportOpened("the session was stopped before the capture opened");
}

void MediaSession::Impl::RunCapture() {
    // One copy of the target, taken once, used for the whole pass. Retarget
    // rewrites `config` from the agent's command thread, and this thread was
    // reading its fields one at a time without the lock that Retarget takes --
    // a data race in the language's terms, and in practice a pass that could
    // open a capture on the old window and then size the encoder for the new
    // one. A pass cannot change its source halfway through in any case: the
    // capture item, the encode size and the frame period are all settled when it
    // opens, and a retarget is served by ending the pass and going round again.
    MediaConfig active;
    {
        std::lock_guard<std::mutex> guard(configLock);
        active = config;
    }
    // The display by its name, now: see MonitorDevice.
    if (!active.window && !active.monitorDevice.empty()) {
        if (HMONITOR now = MonitorByDevice(active.monitorDevice)) {
            if (now != active.monitor) {
                Log("[media] %ls has a new handle; capturing it by that",
                    active.monitorDevice.c_str());
                // And input with it: clicks were placed on the old handle,
                // which Windows no longer knows, and silently dropped.
                {
                    std::lock_guard<std::mutex> guard(configLock);
                    if (!config.window && config.monitorDevice == active.monitorDevice) {
                        config.monitor = now;
                    }
                }
                InputTarget target;
                target.monitor = now;
                input.SetTarget(target);
            }
            active.monitor = now;
        }
    }
    {
        std::lock_guard<std::mutex> guard(mediaLock);
        capture = std::make_shared<Capture>();
        encoder = std::make_shared<Encoder>();
        encoder->StartFrameIdsAt(nextFrameId);
    }
    struct Teardown {
        Impl* self;
        ~Teardown() {
            // Take the two pointers away under the lock, then close them with
            // the lock released. Closing under it would deadlock: Encoder::Close
            // waits for a picture callback that is already running, and that
            // callback wants `mediaLock` to ask for a keyframe.
            std::shared_ptr<Encoder> encoderPtr;
            std::shared_ptr<Capture> capturePtr;
            {
                std::lock_guard<std::mutex> guard(self->mediaLock);
                encoderPtr = std::move(self->encoder);
                capturePtr = std::move(self->capture);
            }
            if (encoderPtr) {
                encoderPtr->Close();
                // Closed, so nothing more is fed and the id is final.
                self->nextFrameId = encoderPtr->NextFrameId();
            }
            if (capturePtr) { capturePtr->Stop(); }
        }
    } teardown{this};

    if (active.window) {
        if (!capture->StartWindow(active.window)) {
            Log("[media] capture of window %p failed", (void*) active.window);
            ReportOpened("the window could not be captured");
            return;
        }
    } else if (!capture->StartMonitor(active.monitor)) {
        Log("[media] capture of monitor %p failed", (void*) active.monitor);
        ReportOpened("the display could not be captured");
        return;
    }

    // The first frame decides the encode size, because a window's size is not
    // known until something has been captured from it.
    Frame frame{};
    // Not past a retarget asked for meanwhile: the next pass is the one wanted.
    // And not past the source closing: a window shut just after it was picked
    // cost the full five seconds before the error came back.
    for (int tries = 0; tries < 100 && running.load() && !retargetWanted.load()
                        && capture->Running(); ++tries) {
        if (capture->Acquire(frame, 0, 50) && frame.width > 0) { break; }
    }
    if (retargetWanted.load()) {
        return;
    }
    if (!frame.width || !running.load()) {
        Log("[media] nothing was ever captured");
        ReportOpened("nothing was ever captured from that source");
        return;
    }

    const UINT encodeWidth = active.width ? active.width : frame.width;
    const UINT encodeHeight = active.height ? active.height : frame.height;
    VideoCodec passCodec;
    {
        std::lock_guard<std::mutex> guard(openLock);
        passCodec = codec;
    }
    bool encoding = encoder->Open(capture->Device(), encodeWidth, encodeHeight,
                                  active.fps, active.bitrate, passCodec,
                                  !waitForHardware);
    if (!encoding && passCodec == VideoCodec::Hevc) {
        // The registry said there was a hardware HEVC encoder and it would
        // not open at this size or rate. H.264 instead, if the Mac has not yet
        // been told which it is getting; see `codec`.
        bool fallBack = false;
        {
            std::lock_guard<std::mutex> guard(openLock);
            if (!opened && !startGaveUp) {
                codec = VideoCodec::H264;
                fallBack = true;
            }
        }
        if (fallBack) {
            Log("[media] the HEVC encoder would not open at %ux%u; using H.264",
                encodeWidth, encodeHeight);
            passCodec = VideoCodec::H264;
            encoding = encoder->Open(capture->Device(), encodeWidth, encodeHeight,
                                     active.fps, active.bitrate, passCodec,
                                     !waitForHardware);
        }
    }
    if (!encoding) {
        // Not "hardware": for H.264 every hardware encoder and the software
        // one were tried -- except on a rebuild, which waits for hardware.
        Log("[media] no %s encoder would open at %ux%u",
            VideoCodecName(passCodec), encodeWidth, encodeHeight);
        ReportOpened(std::string("no ") + VideoCodecName(passCodec)
                     + " encoder would open at "
                     + std::to_string(encodeWidth) + "x"
                     + std::to_string(encodeHeight));
        return;
    }
    softwareEncoder.store(encoder->Software());
    Log("[media] capturing %ux%u, encoding %s %ux%u at %u fps, %u kbit/s",
        frame.width, frame.height, VideoCodecName(passCodec), encoder->Width(),
        encoder->Height(), active.fps, active.bitrate / 1000);
    // The source and the encoder are up, which is the point Start has been
    // waiting for. Everything above this line can fail, and until this call
    // existed all of it failed into the log and nowhere else: Start had already
    // returned true and the agent had already told the Mac it was streaming.
    ReportOpened(std::string());

    {
        std::lock_guard<std::mutex> guard(queueLock);
        overflowGate = OverflowGate();
    }
    encoder->OnPicture([this](const CodedPicture& coded) {
        Picture picture;
        picture.bytes.assign(coded.data, coded.data + coded.length);
        picture.frameId = coded.frameId;
        picture.isIdr = coded.isIdr;
        picture.capturedAt = coded.capturedAt;
        // A full queue means the sender cannot keep up: the backlog is thrown
        // away, and so is every P-frame until the keyframe asked for comes
        // out. See overflow_gate.h.
        OverflowGate::Decision decision;
        {
            std::lock_guard<std::mutex> guard(queueLock);
            decision = overflowGate.Picture(picture.isIdr,
                                            queue.size() >= kSendQueueDepth,
                                            MillisBetween(startedAt, Now()));
            if (decision.clear) {
                queue.clear();
                picturesDropped.fetch_add(1);
            }
            if (decision.send) { queue.push_back(std::move(picture)); }
        }
        if (decision.send) { queueReady.notify_one(); }
        // Outside the queue lock so that the two are never held at once: this
        // runs on an encoder work-queue thread, and the pass it belongs to is
        // one the capture thread can be tearing down at the same moment --
        // `encoder` is exactly what it clears.
        //
        // Counted against the client's request limit, as the first-contact
        // keyframe is. The client has no reason to ask while the P-frames are
        // dropped, but one that does anyway, over a loss of its own just
        // before, is then not sent a second keyframe within the limit.
        if (decision.askIdr) { AskEncoderForIdr(true); }
    });

    uint64_t lastSerial = 0;
    // The heartbeat that makes a still window streamable. WGC delivers nothing
    // while nothing changes, so without this the last frame's damage is never
    // repaired and a client joining a static screen waits forever.
    const int idleMs = 1000 / (int) (active.fps ? active.fps : 60);
    // Pictures no closer together than the rate asked for. Windows hands over
    // a frame at the display's own refresh -- 60 Hz under a 30 fps stream, 144
    // under a 60 -- and every one was encoded: the encoder, told the rate,
    // spends bitrate/fps on each, so the stream ran at two or more times the
    // bitrate asked for, the sender fell behind, and its queue was thrown
    // away with a keyframe over and over whenever anything moved.
    const UINT sessionFps = active.fps ? active.fps : 60;
    long long frameTicks = g_frequency.QuadPart / (long long) sessionFps;
    // The cap this pass's slots are worked out from; see `rateCap`.
    unsigned passCap = 0;
    const long long slackTicks = g_frequency.QuadPart / 1000;   // 1 ms
    // Its own high-resolution timer, as the sender has: a plain Sleep is held
    // to the system tick -- 15.6 ms for a process whose window is hidden in
    // the tray, which this host's usually is -- and a 16.7 ms slot became 31.
    HANDLE frameTimer = CreateWaitableTimerExW(nullptr, nullptr,
                                               CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                               TIMER_ALL_ACCESS);
    struct CloseTimer {
        HANDLE handle;
        ~CloseTimer() { if (handle) { CloseHandle(handle); } }
    } closeTimer{frameTimer};
    // When the next picture is due: an absolute schedule, advanced by a slot
    // each time, so a wake a little late is not added to every slot after.
    long long nextDue = Now();
    long long lastEncodedAt = Now();
    // capture->Running() as well, because Acquire never says the source has
    // gone: once a frame exists it hands back the retained one for ever. A
    // window that closed mid-session was re-encoded from its last frame every
    // 250 ms for as long as the session lasted. Capture now notices the item
    // closing, and the pass -- and with no retarget pending, the session --
    // ends.
    encodingSince = Now();
    // Whether pictures are coming out at all. Submit only says the frame was
    // converted: an encoder that stops asking for input, or whose output
    // calls all fail, took every frame and gave nothing, and the Mac froze
    // until its own watchdog restarted everything. And the device, looked at
    // every second whatever Submit says: some drivers go on converting on a
    // device that has been removed.
    uint64_t picturesSeen = encoder->Pictures();
    long long picturesMovedAt = Now();
    long long deviceCheckedAt = Now();
    // Frames the encoder took since a picture last came out: no picture is
    // only a stall once something went in. An encoder starved of textures on a
    // still screen -- every Submit refused until its leases are given up --
    // took nothing, and was rebuilt for it, three times, ending the session.
    int fedSincePicture = 0;
    while (running.load() && !retargetWanted.load() && capture->Running()) {
        if (MillisBetween(deviceCheckedAt, Now()) >= 1000.0) {
            deviceCheckedAt = Now();
            ID3D11Device* device = capture->Device();
            const HRESULT removed = device ? device->GetDeviceRemovedReason() : S_OK;
            if (FAILED(removed)) {
                Log("[media] the graphics device was lost (0x%08lx)", (unsigned long) removed);
                deviceLost = true;
                break;
            }
            // The software encoder sets this inside a Submit that still says
            // true: looked at here, it is said for what it is, at once.
            if (encoder->Failed()) {
                deviceLost = true;
                encoderFailed = true;
                break;
            }
            if (g_hardwareReturn.Look(encoder->Software(), MillisBetween(encodingSince, Now()))) {
                Log("[media] trying the hardware encoder again");
                returningToHardware = true;
                break;
            }
            const uint64_t pictures = encoder->Pictures();
            if (pictures != picturesSeen) {
                picturesSeen = pictures;
                picturesMovedAt = Now();
                fedSincePicture = 0;
            } else if (MillisBetween(picturesMovedAt, Now()) >= 3000.0 && fedSincePicture >= 8) {
                // Frames go in at least every 250 ms, so three seconds of none
                // coming out is an encoder that has stopped.
                Log("[media] the encoder has produced nothing for 3 s; rebuilding it");
                deviceLost = true;
                encoderFailed = true;
                break;
            }
        }
        // Slower while the Mac shows nothing, and at once back up: the slot
        // starts again from now either way, or the first picture after the
        // cap is lifted waited out the rest of a fifth of a second. The
        // encoder is not told -- it keeps its rate, and spends bitrate/fps on
        // each of the fewer pictures, which is the saving -- and the one
        // after the cap is lifted is a keyframe, so the picture is back at
        // full quality at once rather than over the pictures that follow.
        const unsigned cap = rateCap.load();
        if (cap != passCap) {
            const bool lifted = passCap != 0 && cap == 0;
            passCap = cap;
            frameTicks = g_frequency.QuadPart
                       / (long long) (cap && cap < sessionFps ? cap : sessionFps);
            nextDue = Now();
            if (lifted) { encoder->RequestIdr(); }
        }
        Frame current{};
        if (!capture->Acquire(current, lastSerial, idleMs)) {
            if (!capture->Running()) { break; }
            continue;
        }
        // A keyframe the client is waiting for counts as stale too. The request
        // only sets a flag the next Submit consumes, and on a still window the
        // next Submit was the 250 ms refresh -- a quarter of a second of frozen
        // picture on the Mac for every lost datagram, on exactly the content
        // that changes least. The retained frame is re-encoded now instead.
        const bool stale = MillisBetween(lastEncodedAt, Now()) > 250.0
                        || encoder->IdrPending();
        if (!current.isNew && !stale) {
            continue;
        }
        // Early: wait for this picture's slot, then take the newest frame
        // there is -- this one, or a later one. Not dropped: the last change
        // before the screen goes still is still the picture that goes out. A
        // keyframe being waited for goes now.
        if (current.isNew && !encoder->IdrPending() && Now() < nextDue - slackTicks) {
            // Under a cap, in steps of the session's own slot: a capped slot
            // is up to a fifth of a second, this wait looks at nothing else,
            // and a cap lifted during it was only seen -- and the keyframe
            // only asked for -- when the old slot ran out. Going round reads
            // the cap again at the top.
            long long until = nextDue;
            if (passCap != 0) {
                until = (std::min)(nextDue,
                                   Now() + g_frequency.QuadPart / (long long) sessionFps);
            }
            WaitOnTimer(frameTimer, until);
            continue;
        }
        lastSerial = current.serial;
        lastEncodedAt = Now();
        // Never more than a slot behind, so a long still spell does not leave
        // a run of pictures owed at once when things move again.
        nextDue = (std::max)(nextDue + frameTicks, lastEncodedAt - frameTicks);
        const bool fed = encoder->Submit(current.texture, current.width, current.height,
                                         current.isNew ? current.capturedAt : Now(), false);
        if (fed) {
            ++fedSincePicture;
        }
        if (!fed) {
            // A driver reset, update or crash removes the device without the
            // capture ever saying its source closed: frames stop, Submit fails
            // on every retained one, and the Mac showed the last picture for
            // the rest of the session with only a climbing "dropped" count to
            // say why. The device says so itself; the pass ends and is rebuilt.
            ID3D11Device* device = capture->Device();
            const HRESULT removed = device ? device->GetDeviceRemovedReason() : S_OK;
            if (FAILED(removed)) {
                Log("[media] the graphics device was lost (0x%08lx)",
                    (unsigned long) removed);
                deviceLost = true;
                break;
            }
            // The encoder itself gave up. Rebuilt as a lost device is: until
            // now it was fed for the rest of the session with nothing coming
            // out, and only the Mac's own watchdog, restarting everything,
            // ended the frozen picture.
            if (encoder->Failed()) {
                deviceLost = true;
                encoderFailed = true;
                break;
            }
        }
    }
    if (running.load() && !retargetWanted.load() && !deviceLost && !returningToHardware
        && !capture->Running()) {
        // The capture's item closing is not always the source going. A driver
        // restart closes it before the once-a-second look at the device above
        // comes round, and a display that Windows makes again -- a mode
        // change, a monitor switched off and on -- closes it with the display
        // still there under a new handle. Both ended the session, with the
        // rebuild that exists for exactly this one pass away.
        ID3D11Device* device = capture->Device();
        const HRESULT removed = device ? device->GetDeviceRemovedReason() : S_OK;
        if (FAILED(removed)) {
            Log("[media] the graphics device was lost (0x%08lx)", (unsigned long) removed);
            deviceLost = true;
            return;
        }
        if (!active.window && !active.monitorDevice.empty()) {
            // Looked for by its name for two seconds: the new handle can come
            // after the old one's capture has closed. The next pass takes it
            // up and points input at it; see the top of this function.
            for (int tries = 0; tries < 20 && running.load() && !retargetWanted.load();
                 ++tries) {
                if (MonitorByDevice(active.monitorDevice)) {
                    Log("[media] the capture of %ls closed and the display is still "
                        "there; capturing it again", active.monitorDevice.c_str());
                    deviceLost = true;
                    displayClosed = true;
                    return;
                }
                Sleep(100);
            }
            if (!running.load() || retargetWanted.load()) { return; }
        }
        Log("[media] the captured source has closed; ending the session");
    }
}

void MediaSession::Impl::SenderLoop() {
    timeBeginPeriod(1);
    // The PC and its display stay awake for as long as the session runs, as
    // the Mac's does (StayAwake.swift). Input from the Mac resets Windows'
    // idle timers, so this only matters to a stream that is watched and not
    // touched -- a build log, a film in an app that asks for nothing itself:
    // at the display timeout Windows stopped composing, so no new frame came
    // and the Mac showed the last one with nothing to say why, and at the
    // sleep timeout the stream was lost with the PC. The request belongs to
    // this thread, which lives exactly as long as a session and takes it back
    // below; Windows drops it with the thread in any case.
    SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
    // High resolution, or it rounds to the 1 ms tick and pacing degrades to
    // bursts. Windows 10 1803 and later; on anything older this is null and
    // WaitUntil falls back to Sleep(1).
    pacingTimer = CreateWaitableTimerExW(nullptr, nullptr,
                                         CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                         TIMER_ALL_ACCESS);
    long long lastStat = 0;
    long long lastReport = Now();
    uint64_t lastReportPictures = 0, lastReportBytes = 0, lastReportAudioBytes = 0;
    // What the sound is sent as, for the report: "opus 128k/10ms" or "pcm".
    char audioLabel[32];
    if (config.audioEncoding.codec == AudioEncoding::Codec::Opus) {
        snprintf(audioLabel, sizeof(audioLabel), "opus %uk/%ums",
                 config.audioEncoding.bitrate / 1000, config.audioEncoding.frameMs);
    } else {
        snprintf(audioLabel, sizeof(audioLabel), "pcm");
    }
    while (running.load()) {
        Picture picture;
        bool have = false;
        {
            std::unique_lock<std::mutex> guard(queueLock);
            queueReady.wait_for(guard, std::chrono::milliseconds(20),
                                [&] {
                                    return !queue.empty() || !resendAsks.empty()
                                        || !running.load();
                                });
            if (!queue.empty()) {
                picture = std::move(queue.front());
                queue.pop_front();
                have = true;
            }
        }
        if (have) {
            SendPicture(std::move(picture));
        } else if (resender.On()) {
            // No picture to send, so all the Mac is owed, until there is one.
            if (nextSlot < Now()) { nextSlot = Now(); }
            while (running.load() && SendOneResend()) {
                std::lock_guard<std::mutex> guard(queueLock);
                if (!queue.empty()) { break; }
            }
        }

        // The host's own report, ten times a second: what input it has applied,
        // and its clock. Both are what the client needs to stop repeating
        // events and to turn its echo into a round trip. And what is wrong
        // here that the Mac cannot see; see host_stat.h.
        const long long now = Now();
        if (MillisBetween(lastStat, now) > 100.0) {
            lastStat = now;
            unsigned char stat[kHostStatBytes];
            PackHostStat(stat, audio.NoDevice(), softwareEncoder.load(),
                         lettingsGo.load(), input.Acknowledged(), (uint64_t) MicrosSinceStart(now));
            SendSealed(stat, sizeof(stat));
        }

        // Once every five seconds, what the path is actually doing. Written to
        // the same log as everything else because the alternative -- asking for
        // it over the agent channel -- means a session that went wrong at 3am
        // left no evidence at all.
        if (MillisBetween(lastReport, now) > 5000.0) {
            const uint64_t pictures = picturesSent.load();
            const double elapsed = MillisBetween(lastReport, now) / 1000.0;
            // Copies of the two pointers, taken under the lock and held for as
            // long as the counters are being read out of them. The capture
            // thread ends a pass every time the client retargets, and five
            // seconds is long enough that it lands in the middle of a report
            // sooner or later. The lock is not held across the Log itself --
            // that writes to a file, and the capture thread would be waiting.
            std::shared_ptr<Capture> capturePtr;
            std::shared_ptr<Encoder> encoderPtr;
            CopyMedia(capturePtr, encoderPtr);
            Log("[media] %s %.1f fps, %.1f Mbit/s | capture %llu, encoder %llu/%llu"
                " (dropped %llu, extra samples %llu) | glass->wire last %.1f min %.1f"
                " mean %.1f ms, pacer late %.1f | client frame %u, damaged %u, repaired %u,"
                " idr asks %llu | resend %s, asked %llu, sent %llu (%llu KB), refused %llu"
                " | audio %s %s, %llu sent, %llu silent, %.0f kbit/s | input %llu applied, %llu dup,"
                " %llu failed, ack %u | rx %llu, rejected %llu | idr %llu, mean %llu KB",
                // The codec first: it is what the line's bitrate and keyframe
                // sizes are to be read against.
                encoderPtr ? VideoCodecName(encoderPtr->Codec()) : "-",
                elapsed > 0 ? (double) (pictures - lastReportPictures) / elapsed : 0.0,
                elapsed > 0
                    ? (double) (bytesSent.load() - lastReportBytes) * 8.0 / elapsed / 1e6
                    : 0.0,
                (unsigned long long) (capturePtr ? capturePtr->Delivered() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->Pictures() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->Submitted() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->Dropped() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->ExtraSamples() : 0),
                lastGlassToWireMs.load(),
                minGlassToWireMs.load() > 1e8 ? 0.0 : minGlassToWireMs.load(),
                pictures ? sumGlassToWireMs.load() / (double) pictures : 0.0,
                pacerLateMs,
                clientLastFrame.load(), clientDamaged.load(), clientRepaired.load(),
                (unsigned long long) idrRequests.load(),
                // Whether this Mac asks for what it lost, and what became of
                // it: ranges asked, datagrams sent again, ranges not sent.
                resender.On() ? "on" : "off",
                (unsigned long long) resendsAsked.load(),
                (unsigned long long) datagramsResent.load(),
                (unsigned long long) bytesResent.load() / 1024,
                (unsigned long long) resendsRefused.load(),
                audioLabel,
                // Where it came from: the whole PC, or how many streamed apps.
                AudioFromLabel(audio.AppSources()).c_str(),
                (unsigned long long) audio.Packets(),
                (unsigned long long) audio.Silent(),
                // Sealed datagrams, so headers and tag included: what the
                // sound costs the link, less IP and UDP.
                elapsed > 0
                    ? (double) (audioBytesSent.load() - lastReportAudioBytes) * 8.0 / elapsed / 1e3
                    : 0.0,
                // Whether input ARRIVED, which nothing here said before. When
                // clicks stop landing there are only two possibilities -- the
                // Mac is not sending them, or the host is not applying them --
                // and without these three numbers the log is equally consistent
                // with both. It cost an afternoon to find that out.
                (unsigned long long) input.Applied(),
                (unsigned long long) input.Duplicates(),
                (unsigned long long) input.Failed(),
                input.Acknowledged(),
                (unsigned long long) datagramsReceived.load(),
                (unsigned long long) rejected.load(),
                (unsigned long long) idrsSent.load(),
                (unsigned long long) (idrsSent.load()
                                          ? idrBytes.load() / idrsSent.load() / 1024
                                          : 0));
            lastReport = now;
            pacerLateMs = 0.0;
            lastReportPictures = pictures;
            lastReportBytes = bytesSent.load();
            lastReportAudioBytes = audioBytesSent.load();
        }

        // Measured from the session's own start until the client has said
        // anything at all. The `heardAt != 0` guard used to skip the check
        // entirely in that state, so a Mac that agreed a session and then never
        // sent a datagram -- it died, its network went, its UDP was filtered --
        // left the capture, the encoder, the sender and the receive threads
        // running with a bound socket for the life of the agent. The one client
        // slot stayed taken with it. The silence is the same silence whether or
        // not a first packet ever arrived.
        const long long heardAt = lastHeardAt.load();
        const long long since = heardAt != 0 ? heardAt : startedAt;
        if (MillisBetween(since, now) > kSilenceTimeoutMs) {
            Log("[media] %s for %d ms; ending the session",
                heardAt != 0 ? "the client has been silent"
                             : "the client never sent a packet",
                kSilenceTimeoutMs);
            running.store(false);
            break;
        }
    }
    if (pacingTimer) {
        CloseHandle(pacingTimer);
        pacingTimer = nullptr;
    }
    SetThreadExecutionState(ES_CONTINUOUS);
    timeEndPeriod(1);
}

void MediaSession::Impl::HandlePlaintext(const unsigned char* plaintext, size_t length) {
    if (length < 1) { return; }
    switch (plaintext[0]) {
        case smt::kTypePing: {
            unsigned char pong[17] = {};
            pong[0] = smt::kTypePong;
            if (length >= 9) { memcpy(pong + 1, plaintext + 1, 8); }
            smt::PutBE(pong + 9, (uint64_t) MicrosSinceStart(Now()), 8);
            SendSealed(pong, sizeof(pong));
            break;
        }
        case smt::kTypeInput:
            input.Apply(plaintext, length);
            break;
        case smt::kTypeFeedback: {
            if (length < 20) { break; }
            clientLastFrame.store((uint32_t) smt::ReadBE(plaintext + 4, 4));
            clientDamaged.store((uint32_t) smt::ReadBE(plaintext + 12, 4));
            // Zero from a Mac that predates it, which sent the word empty.
            if (length >= 24) {
                clientRepaired.store((uint32_t) smt::ReadBE(plaintext + 20, 4));
            }
            if (plaintext[1] & 0x01) {
                // Rate-limited, because a client that lost a fragment of an IDR
                // asks for another IDR, which is bigger, which loses more.
                const long long now = Now();
                if (MillisBetween(lastIdrAt.load(), now) > 200.0) {
                    lastIdrAt.store(now);
                    idrRequests.fetch_add(1);
                    AskEncoderForIdr(false);
                }
            }
            break;
        }
        case smt::kTypeResend: {
            // Only from a Mac that said it would ask, as it opened the stream.
            if (!config.resend) { break; }
            ResendRange ranges[kMaxResendRanges];
            const size_t count = ParseResendRequest(plaintext, length, ranges);
            if (count == 0) { break; }
            resendsAsked.fetch_add(count);
            {
                std::lock_guard<std::mutex> guard(queueLock);
                // Bounded, for a sender held up while a Mac goes on asking.
                if (resendAsks.size() + count > VideoResender::kMaxAsked) { break; }
                resendAsks.insert(resendAsks.end(), ranges, ranges + count);
            }
            queueReady.notify_one();
            break;
        }
        case smt::kTypeBye:
            Log("[media] the client said goodbye");
            clientSaidBye.store(true);
            running.store(false);
            break;
        default:
            break;
    }
}

void MediaSession::Impl::ReceiveLoop() {
    unsigned char buffer[2048];
    ComplaintLimiter complaints;
    SilentClient silence;
    for (;;) {
        if (!running.load()) { break; }
        sockaddr_in from{};
        int fromLen = sizeof(from);
        const int n = recvfrom(socket, (char*) buffer, sizeof(buffer), 0,
                               (sockaddr*) &from, &fromLen);
        if (n <= 0) {
            // A Mac that crashed, slept or lost its network mid-press left the
            // key down -- a game walking, a drag going on -- for the fifteen
            // seconds until the session timed out. What a Mac that has gone
            // held is let go, and the session waits on for it; see
            // silent_client.h for how long that is. Only
            // here, where the receive has just come back empty: checked before
            // reading, a stall of this thread's own was taken for the Mac's
            // silence with its packets waiting in the socket.
            const long long heard = lastHeardAt.load();
            if (heard != 0 && silence.Quiet(MillisBetween(heard, Now()))
                && input.Holding()) {
                Log("[media] nothing from the client for %.0f s; letting go of what it held",
                    kHeldThroughSilenceMs / 1000.0);
                input.ReleaseAll();
            }
            // The expected case is the 200 ms receive timeout, which is what lets
            // this loop notice `running` going false. Everything else has to be
            // told apart from it: an error that does NOT block returns here
            // immediately, and a bare `continue` then spins this thread at the
            // speed of the system call: one core at 100% for the fifteen
            // seconds until the silence timeout fires, on a machine whose owner
            // is not watching. But a failure about ONE datagram -- too big, or
            // an ICMP report about something sent -- is passed over at once,
            // since sleeping on each let a stream of oversized datagrams hold
            // up the Mac's input; see receive_errors.h.
            const int error = n < 0 ? WSAGetLastError() : 0;
            switch (ClassifyReceiveFailure(error)) {
                case ReceiveFailure::None:
                case ReceiveFailure::Reset:
                    break;
                case ReceiveFailure::Oversized:
                    rejected.fetch_add(1);
                    break;
                case ReceiveFailure::Persistent: {
                    uint64_t unsaid = 0;
                    if (complaints.Allow(GetTickCount64(), unsaid)) {
                        Log("[media] recvfrom failed with %d (%llu more since the last "
                            "report); pacing the receive loop",
                            error, (unsigned long long) unsaid);
                    }
                    Sleep(5);
                    break;
                }
            }
            continue;
        }
        datagramsReceived.fetch_add(1);
        unsigned char* plaintext = nullptr;
        size_t plaintextLen = 0;
        uint64_t counter = 0;
        if (!smt::Open(fromClient, replay, buffer, (size_t) n, &plaintext,
                       &plaintextLen, &counter, sessTag)) {
            rejected.fetch_add(1);
            continue;
        }
        // Only the newest packet yet may move the stream to a new address.
        // An older one -- a copy sent first from somewhere else by anyone who
        // can see the Mac's traffic, or a straggler from the address a NAT
        // has just left -- authenticated too, and moved ~40 Mbit/s of video
        // to wherever it came from, the Mac's own copy then refused as a
        // replay. QUIC moves the same way.
        const bool newest = !haveHighestCounter || counter > highestCounter;
        if (newest) {
            highestCounter = counter;
            haveHighestCounter = true;
        }
        // The peer is learned from a packet that AUTHENTICATED, never from one
        // that merely arrived. A host that starts sending video to whatever
        // address spoke to it first is a reflector.
        bool firstContact = false;
        bool peerChanged = false;
        {
            std::lock_guard<std::mutex> guard(peerLock);
            if (!havePeer || (newest && (from.sin_addr.s_addr != peer.sin_addr.s_addr
                                         || from.sin_port != peer.sin_port))) {
                firstContact = !havePeer;
                peerChanged = true;
                peer = from;
                havePeer = true;
                char who[64] = {};
                inet_ntop(AF_INET, &from.sin_addr, who, sizeof(who));
                Log("[media] client at %s:%u", who, ntohs(from.sin_port));
            }
        }
        if (peerChanged) {
            // Video fragments that fit the interface this client is reached
            // through, looked up here because this is where the address is
            // learned, and again whenever it moves; see video_payload.h.
            const unsigned long mtu = InterfaceMtuTowards(from);
            const int payload = VideoPayloadForMtu(mtu);
            if (videoPayload.exchange(payload) != payload) {
                Log("[media] the interface to the client has an MTU of %lu; "
                    "video in %d-byte fragments", mtu, payload);
            }
        }
        if (firstContact) {
            // The session's first keyframe has already been encoded by now, and
            // sent nowhere: the capture thread starts encoding the moment the
            // pass opens, and the client only learns the port, and speaks,
            // after Start has answered. Keyframes come only on request, so
            // every session began with P-frames the client could not decode,
            // until it asked -- and on a still window the next picture was the
            // 250 ms refresh. One is asked for here instead, and the request
            // limit is started from it, so a client that asks as it opens is
            // not sent a second one.
            lastIdrAt.store(Now());
            AskEncoderForIdr(false);
        }
        const long long now = Now();
        const long long before = lastHeardAt.exchange(now);
        // Before what this packet carries, which is newer.
        if (silence.Heard(before != 0 ? MillisBetween(before, now) : 0)) {
            Log("[media] heard from the client again after a silence too long for its "
                "input; asking what it still holds");
            input.ReleaseAfterSilence();
            lettingsGo.fetch_add(1);
        }
        HandlePlaintext(plaintext, plaintextLen);
    }
    // Let go of whatever the client was holding, here and now. A session ends
    // on its own -- the silence timeout, a BYE, the captured window closing --
    // well before anything calls Stop(), which waits for the agent channel to
    // drop or for the next session to start. Until then a key or button the
    // Mac had down stayed down on the host. This is the thread that applies
    // input, so releasing here cannot race an Apply; Stop() releases again
    // after joining it, which retries only a release Windows refused here.
    input.ReleaseAll();
    // Said either way, as the protocol has it: a session this end stopped --
    // silence, the captured window closing, the host asked to stop -- left
    // the Mac on a frozen picture until its own silence timeout, five
    // seconds later. Sent before the socket closes; once is enough, since a
    // Mac that misses it still times out as before.
    bool told = false;
    {
        std::lock_guard<std::mutex> guard(peerLock);
        told = havePeer;
    }
    if (told && !clientSaidBye.load()) {
        const unsigned char bye[1] = {smt::kTypeBye};
        SendSealed(bye, sizeof(bye));
        Log("[media] told the client the session has ended");
    }
}

// ── Lifetime ─────────────────────────────────────────────────────────────────

MediaSession::MediaSession() : impl_(std::make_unique<Impl>()) {
    QueryPerformanceFrequency(&g_frequency);
}

MediaSession::~MediaSession() { Stop(); }

MediaSession& MediaSession::Instance() {
    static MediaSession session;
    return session;
}

bool MediaSession::Start(const unsigned char* okm, const MediaConfig& config,
                         std::string* error) {
    Impl& s = *impl_;
    // The whole of a start under the lock a stop takes: a Stop landing between
    // the socket opening and the threads starting -- the PC shutting down,
    // the session ending -- closed the socket and dropped the keys, then this
    // started four threads on a dead socket, which a later Start assigned
    // over while they could still be joined: std::terminate.
    std::unique_lock<std::mutex> serialised(s.stopLock);
    s.StopLocked();

    if (!Capture::Supported()) {
        if (error) { *error = "Windows.Graphics.Capture is not available"; }
        return false;
    }
    if (!config.window && !config.monitor) {
        if (error) { *error = "no window and no display to capture"; }
        return false;
    }

    static bool mfStarted = false;
    if (!mfStarted) {
        const bool present = MediaFoundationPresent();
        const std::string trouble = MediaFoundationTrouble(
            present, present ? MFStartup(MF_VERSION, MFSTARTUP_LITE) : S_OK);
        if (!trouble.empty()) {
            if (error) { *error = trouble; }
            return false;
        }
        mfStarted = true;
    }

    s.config = config;
    s.config.monitorDevice = MonitorDevice(config.monitor);
    s.toClient.key = smt::MakeKey(okm);
    s.fromClient.key = smt::MakeKey(okm + 32);
    memcpy(s.toClient.fixed, okm + 64, 6);
    memcpy(s.fromClient.fixed, okm + 70, 6);
    s.toClient.counter = 0;
    s.fromClient.counter = 0;
    s.replay = smt::ReplayWindow{};
    s.highestCounter = 0;
    s.haveHighestCounter = false;
    s.clientSaidBye.store(false);
    s.sessTag = okm[79];   // low byte of the 32-bit session id at 76..80
    // Two BCrypt key handles now exist, and every failure path from here down
    // has to destroy them itself. Stop() cannot do it: its guard turns Stop into
    // a no-op when nothing is running, no socket is open and no thread is left
    // to join, which is exactly the state a failure below leaves behind. The next Start
    // overwrites both handles with fresh ones, so whatever leaked can never be
    // reached again -- a port that is taken, retried a few times, quietly costs
    // a key handle per attempt.
    if (!s.toClient.key || !s.fromClient.key) {
        s.DropKeys();   // one of the two may have imported
        if (error) { *error = "the media keys would not import"; }
        return false;
    }

    s.socket = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s.socket == INVALID_SOCKET) {
        s.DropKeys();
        if (error) { *error = "no UDP socket"; }
        return false;
    }
    int sndbuf = 1 << 21;
    setsockopt(s.socket, SOL_SOCKET, SO_SNDBUF, (const char*) &sndbuf, sizeof(sndbuf));
    int rcvbuf = 1 << 20;
    setsockopt(s.socket, SOL_SOCKET, SO_RCVBUF, (const char*) &rcvbuf, sizeof(rcvbuf));
    DWORD timeout = 200;
    setsockopt(s.socket, SOL_SOCKET, SO_RCVTIMEO, (const char*) &timeout, sizeof(timeout));
    // Not told about ICMP port-unreachables. Windows turns each into a failed
    // recvfrom, and they say only that something this socket sent went
    // nowhere -- which the silence timeout says better.
    BOOL reportResets = FALSE;
    DWORD returned = 0;
    WSAIoctl(s.socket, SIO_UDP_CONNRESET, &reportResets, sizeof(reportResets), nullptr, 0,
             &returned, nullptr, nullptr);
    // And ICMP "time exceeded", which anyone can send and which Windows also
    // reports through recvfrom: each one cost the receive loop a pause.
    WSAIoctl(s.socket, SIO_UDP_NETRESET, &reportResets, sizeof(reportResets), nullptr, 0,
             &returned, nullptr, nullptr);
    // Exclusive, as the agent's TCP port is and for the same reason: without it
    // Windows lets another process that asks for SO_REUSEADDR bind this port on
    // top of this one, and which of the two then receives the Mac's input
    // datagrams is up to the stack. Set before bind, which is the only time it
    // counts.
    BOOL exclusive = TRUE;
    setsockopt(s.socket, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char*) &exclusive,
               sizeof(exclusive));

    sockaddr_in address{};
    address.sin_family = AF_INET;
    // The address the Mac reached the agent on, when it is known. Bound to
    // every address, Windows chose each reply's source by its routing table,
    // and on a PC with Ethernet and Wi-Fi on the same network it could answer
    // from the one the Mac had not sent to -- which the Mac's connected socket
    // drops without a word: a black window, while every counter here looked
    // healthy.
    address.sin_addr.s_addr = config.bindAddress ? config.bindAddress : INADDR_ANY;
    address.sin_port = htons(config.port);
    bool bound = bind(s.socket, (sockaddr*) &address, sizeof(address)) != SOCKET_ERROR;
    if (!bound && config.bindAddress) {
        // That address went between the Mac connecting and asking -- a DHCP
        // renewal, a network card switched off. Every address, as before,
        // rather than no stream.
        Log("[media] could not use the address the Mac came in on (%d); "
            "listening on every address", WSAGetLastError());
        address.sin_addr.s_addr = INADDR_ANY;
        bound = bind(s.socket, (sockaddr*) &address, sizeof(address)) != SOCKET_ERROR;
    }
    if (!bound) {
        closesocket(s.socket);
        s.socket = INVALID_SOCKET;
        s.DropKeys();
        if (error) { *error = "UDP port " + std::to_string(config.port) + " is taken"; }
        return false;
    }

    InputTarget target;
    target.window = config.window;
    target.monitor = config.monitor;
    // Before the target, and unconditionally: the injector outlives the session
    // it belongs to, and its dedupe window is only meaningful within one.
    s.input.Reset();
    s.input.SetTarget(target);

    s.startedAt = Now();
    s.lastHeardAt.store(0);
    s.lastIdrAt.store(0);
    // A new session runs at its own rate: the Mac asks again if it still
    // shows nothing.
    s.rateCap.store(0);
    s.nextSlot = s.startedAt;
    // The 1500-byte fragment until the client's address is known.
    s.videoPayload.store(kMaxVideoPayload);
    // Pace at twice the encoder's target. Metering at exactly the bitrate makes
    // every IDR late by construction, and metering at line rate is what loses
    // their fragments.
    const double pacingBits = (double) config.bitrate * 2.0;
    s.ticksPerByte = (double) g_frequency.QuadPart / (pacingBits / 8.0);

    s.datagramsSent = 0; s.bytesSent = 0;
    s.picturesSent = 0; s.picturesDropped = 0;
    s.idrsSent = 0; s.idrBytes = 0;
    s.audioBytesSent = 0;
    s.datagramsReceived = 0; s.rejected = 0; s.idrRequests = 0;
    // The five-second line's latency and the Mac's reports as well: the mean
    // is this session's sum over this session's pictures, and the last
    // session's best and its client's frame count are not this one's.
    s.lastGlassToWireMs = 0.0; s.minGlassToWireMs = 1e9; s.sumGlassToWireMs = 0.0;
    s.clientLastFrame = 0; s.clientDamaged = 0; s.clientRepaired = 0;
    s.datagramsResent = 0; s.bytesResent = 0;
    s.resendsAsked = 0; s.resendsRefused = 0;
    s.pacerLateMs = 0.0;
    s.resender.Reset(config.resend, config.bitrate);
    s.softwareEncoder = false;
    s.lettingsGo = 0;
    s.nextFrameId = 1;

    // The Mac's first choice this PC has a hardware encoder for, settled
    // before any pass runs so every pass agrees with the reply. Asking the
    // registry costs a few milliseconds; trying to open an encoder that is
    // not there would cost a pass.
    const bool hardwareHevc = Encoder::HardwareSupports(VideoCodec::Hevc);
    const VideoCodec chosen = ChooseVideoCodec(config.videoCodecs, hardwareHevc);
    bool offeredHevc = false;
    for (VideoCodec offered : config.videoCodecs) {
        offeredHevc = offeredHevc || offered == VideoCodec::Hevc;
    }
    if (offeredHevc && !hardwareHevc) {
        Log("[media] the Mac offered HEVC; this PC has no hardware HEVC encoder");
    }
    {
        std::lock_guard<std::mutex> guard(s.openLock);
        s.opened = false;
        s.openError.clear();
        s.codec = chosen;
        s.startGaveUp = false;
    }

    s.running.store(true);
    // Ahead of the ordinary threads of whatever else the PC is running. Level
    // with them, each waited its turn behind a game or a build on every core,
    // and the picture stood still while the application ran on: with one busy
    // process a core, 30 fps became 8, and with three, 1 to 2; ahead of them
    // it stays 30. Measured with the software encoder, which runs on the
    // capture thread, as busy_pc in tests/stream/stream_test.py does; a
    // hardware one is fed on a Media Foundation thread this does not raise. The multimedia scheduler, which the
    // sound's thread uses, was tried and helped little: 13 and 2 fps.
    const auto ahead = [](auto loop) {
        return std::thread([loop] {
            if (!SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST)) {
                Log("[media] a picture thread stays at normal priority (%lu)",
                    (unsigned long) GetLastError());
            }
            loop();
        });
    };
    s.receiveThread = ahead([&s] { s.ReceiveLoop(); });
    s.senderThread = ahead([&s] { s.SenderLoop(); });
    s.captureThread = ahead([&s] { s.CaptureLoop(); });
    if (config.audio) {
        s.audioThread = std::thread([&s] {
            s.audio.Run(s.config.audioEncoding, s.config.audioProcesses,
                        [&s](const unsigned char* data, size_t length, uint32_t seq,
                             uint32_t timestampUs, uint32_t rate, uint16_t channels,
                             unsigned char format) {
                unsigned char packet[smt::kMaxPlaintext];
                if (length + 16 > sizeof(packet)) { return; }
                packet[0] = smt::kTypeAudio;
                packet[1] = 0;
                packet[2] = (unsigned char) channels;
                packet[3] = format;   // 1 S16 little-endian interleaved, 2 Opus
                smt::PutBE(packet + 4, seq, 4);
                smt::PutBE(packet + 8, timestampUs, 4);
                smt::PutBE(packet + 12, rate, 4);
                memcpy(packet + 16, data, length);
                s.audioBytesSent.fetch_add(s.SendSealed(packet, 16 + length));
            }, [&s] { return s.running.load(); });
        });
    }

    // Started: let go before the wait below, which can take eight seconds and
    // must not hold up a Stop -- the PC shutting down has five.
    serialised.unlock();

    // Wait for the capture thread to say whether the source and the encoder
    // actually opened. Without this the answer on the agent channel was decided
    // before anything had been tried: a window that had just closed, a WGC item
    // that would not start, a machine with no hardware encoder -- all of them
    // returned "streaming: true" and then sent not one datagram, and the Mac sat
    // on a black window with nothing to explain it.
    //
    // Bounded, because the wait is on the agent's command thread and the thing
    // being waited for talks to a graphics driver. The bound has to clear the
    // slowest honest path, which is RunCapture's wait for a first frame: 100
    // tries of 50 ms is five seconds before it gives up, and the encoder opens
    // after that. Eight seconds leaves room for both and is still well inside
    // the agent's own 30-second idle timeout, so a wedged driver costs a slow
    // answer rather than a dropped channel.
    constexpr int kOpenWaitMs = 8000;
    std::string failure;
    bool answered = false;
    {
        std::unique_lock<std::mutex> guard(s.openLock);
        answered = s.openReported.wait_for(guard, std::chrono::milliseconds(kOpenWaitMs),
                                           [&s] { return s.opened; });
        if (answered) { failure = s.openError; }
        // From here the codec is what the reply will say, so the first pass
        // may no longer change it.
        s.startGaveUp = true;
    }
    if (answered && !failure.empty()) {
        // Tear the whole session down rather than leave a socket bound and four
        // threads running for a session that will never carry a picture. The
        // capture thread has already returned from its pass, so this joins
        // immediately.
        Stop();
        if (error) { *error = failure; }
        return false;
    }
    if (!answered) {
        // Deliberately not a failure. Nothing has gone wrong that anyone can
        // point at; the capture is simply still opening, and it may well open a
        // moment from now. Tearing down a session that is about to work would be
        // the worse mistake, so the session runs and the Mac is told why the
        // answer is not a confident one.
        Log("[media] the capture had not opened after %d ms; letting it carry on",
            kOpenWaitMs);
        if (error) {
            *error = "the capture had not opened after "
                     + std::to_string(kOpenWaitMs / 1000) + " s";
        }
    }

    Log("[media] session started on UDP %u", config.port);
    return true;
}

void MediaSession::Stop() {
    Impl& s = *impl_;
    std::lock_guard<std::mutex> serialised(s.stopLock);
    s.StopLocked();
}

void MediaSession::Impl::StopLocked() {
    Impl& s = *this;
    // Not only "running": a session whose threads were started and that then
    // ended on its own -- the silence timeout -- is not running, and its
    // threads still have to be joined before the next Start assigns new ones.
    const bool threads = s.captureThread.joinable() || s.senderThread.joinable()
                      || s.audioThread.joinable() || s.receiveThread.joinable();
    if (!s.running.exchange(false) && s.socket == INVALID_SOCKET && !threads) {
        return;
    }
    s.queueReady.notify_all();
    s.audio.Stop();
    if (s.captureThread.joinable()) { s.captureThread.join(); }
    if (s.senderThread.joinable()) { s.senderThread.join(); }
    if (s.audioThread.joinable()) { s.audioThread.join(); }
    if (s.receiveThread.joinable()) { s.receiveThread.join(); }
    // Whatever the client was holding down when it disappeared, let go of.
    s.input.ReleaseAll();
    if (s.socket != INVALID_SOCKET) {
        closesocket(s.socket);
        s.socket = INVALID_SOCKET;
    }
    s.DropKeys();
    {
        std::lock_guard<std::mutex> guard(s.queueLock);
        s.queue.clear();
        s.resendAsks.clear();
    }
    s.resender.Reset(false, 0);
    {
        std::lock_guard<std::mutex> guard(s.peerLock);
        s.havePeer = false;
    }
}

bool MediaSession::Running() const { return impl_->running.load(); }

VideoCodec MediaSession::Codec() const {
    std::lock_guard<std::mutex> guard(impl_->openLock);
    return impl_->codec;
}

bool MediaSession::Retarget(HWND window, HMONITOR monitor) {
    Impl& s = *impl_;
    if (!s.running.load() || (!window && !monitor)) {
        return false;
    }
    {
        std::lock_guard<std::mutex> guard(s.configLock);
        s.config.window = window;
        s.config.monitor = monitor;
        s.config.monitorDevice = MonitorDevice(monitor);
        // The CANVAS SURVIVES A RETARGET. These two used to be zeroed here, with
        // a note saying the new source decides the size -- and the new source is
        // exactly the thing that must not. The Mac asks for a canvas because
        // every crop it draws is expressed in it, and its decoder is set up for
        // it; the first retarget silently dropped that and re-opened the encoder
        // at whatever the new window happened to be, so the picture came back at
        // the wrong size and every crop was taken from the wrong pixels. A
        // retarget changes WHAT is captured, never how large the encoded frame
        // is. A client that wants a different canvas opens a new session.
    }
    InputTarget target;
    target.window = window;
    target.monitor = monitor;
    s.input.SetTarget(target);
    // The socket, the keys and the counter all survive: this is a new picture
    // on the same session, not a new session. The counter especially -- the
    // client's replay window indexes on it, and restarting it would look
    // exactly like an attack.
    s.retargetWanted.store(true);
    return true;
}

bool MediaSession::SetFrameRateCap(unsigned fps) {
    Impl& s = *impl_;
    if (!s.running.load()) {
        return false;
    }
    // Never below kMinFrameRateCap; and the Mac's watchdog, which calls a
    // second with no picture a stall, is well clear of it.
    if (fps && fps < kMinFrameRateCap) { fps = kMinFrameRateCap; }
    const unsigned before = s.rateCap.exchange(fps);
    if (before != fps) {
        if (fps) {
            Log("[media] nothing is shown on the Mac; at most %u fps until it is", fps);
        } else {
            Log("[media] the Mac shows the picture again; back to the session's rate");
        }
    }
    return true;
}

std::string MediaSession::StatsJson() const {
    const Impl& s = *impl_;
    char buffer[1280];
    // This runs on the agent's command thread, so the same rule applies as in
    // the sender's report: copy the two pointers under the lock and ask the
    // copies, or the capture thread can destroy an encoder between the null
    // check and the call.
    std::shared_ptr<Capture> capturePtr;
    std::shared_ptr<Encoder> encoderPtr;
    s.CopyMedia(capturePtr, encoderPtr);
    snprintf(buffer, sizeof(buffer),
                "{\"running\":%s,\"pictures\":%llu,\"dropped\":%llu"
                ",\"datagrams\":%llu,\"bytes\":%llu"
                ",\"received\":%llu,\"rejected\":%llu"
                ",\"idrRequests\":%llu,\"clientFrame\":%u,\"clientDamaged\":%u"
                ",\"clientRepaired\":%u,\"resendsAsked\":%llu,\"resent\":%llu"
                ",\"resentBytes\":%llu,\"resendsRefused\":%llu"
                ",\"encoderSubmitted\":%llu,\"encoderPictures\":%llu"
                ",\"encoderDropped\":%llu,\"encoderExtraSamples\":%llu"
                ",\"captureDelivered\":%llu,\"glassToWireMs\":%.2f"
                ",\"audioPackets\":%llu,\"audioBytes\":%llu,\"audioCodec\":\"%s\""
                ",\"audioApps\":%d,\"videoCodec\":\"%s\"}",
                s.running.load() ? "true" : "false",
                (unsigned long long) s.picturesSent.load(),
                (unsigned long long) s.picturesDropped.load(),
                (unsigned long long) s.datagramsSent.load(),
                (unsigned long long) s.bytesSent.load(),
                (unsigned long long) s.datagramsReceived.load(),
                (unsigned long long) s.rejected.load(),
                (unsigned long long) s.idrRequests.load(),
                s.clientLastFrame.load(), s.clientDamaged.load(), s.clientRepaired.load(),
                (unsigned long long) s.resendsAsked.load(),
                (unsigned long long) s.datagramsResent.load(),
                (unsigned long long) s.bytesResent.load(),
                (unsigned long long) s.resendsRefused.load(),
                (unsigned long long) (encoderPtr ? encoderPtr->Submitted() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->Pictures() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->Dropped() : 0),
                (unsigned long long) (encoderPtr ? encoderPtr->ExtraSamples() : 0),
                (unsigned long long) (capturePtr ? capturePtr->Delivered() : 0),
                s.lastGlassToWireMs.load(),
                (unsigned long long) s.audio.Packets(),
                (unsigned long long) s.audioBytesSent.load(),
                s.config.audioEncoding.codec == AudioEncoding::Codec::Opus ? "opus" : "pcm",
                s.audio.AppSources(),
                encoderPtr ? VideoCodecName(encoderPtr->Codec()) : "");
    return buffer;
}

}  // namespace solstream::media
