// SolStream Agent — the Windows half of single-application streaming.
//
// This file is the control side: the authenticated agent channel, window and
// application enumeration, placement and locking, discovery and startup. It
// makes a chosen application's window sit at a known, non-overlapping
// rectangle on the capture display and tells the Mac where it is; the Mac crops
// that rectangle out of the single SMT/1 stream and presents it as a native
// window. Capture, encode and transport are in media/, the window in
// host_window.cpp.
//
// The code here is plain Win32 on purpose -- SetWindowPos, EnumWindows,
// GetMonitorInfo, a socket -- because it is developed on a Mac and
// cross-compiled, and that is the kind of Windows code that can be checked
// without a debugger.
//
// Build (macOS cross):  ./build-cross.sh
// Build (Windows):      cmake --build . --target SolStreamAgent

// windows.h defines min/max as macros, which turns any std::max( into std::(
// and produces a baffling "illegal token on right side of ::" from MSVC.
// mingw-w64 does not define them, so this only shows up in the MSVC build.
// Target Windows 10 1703+, where SetProcessDpiAwarenessContext and the
// PER_MONITOR_AWARE_V2 context are declared. The MSVC SDK guards them behind
// this; mingw-w64 declares them unconditionally.
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif

#define NOMINMAX
// Keeps windows.h from dragging in the original winsock.h, which would clash
// with winsock2.h below.
#define WIN32_LEAN_AND_MEAN

#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <windows.h>
#include <tlhelp32.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <objbase.h>
#include <wincrypt.h>
#include <winhttp.h>
#include <bcrypt.h>
#include <shellscalingapi.h>

#include <algorithm>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cwchar>
#include <cstring>
#include <cwctype>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "agent_crypto.h"
#include "app_icons.h"
#include "startup_trouble.h"
#include "capture_display.h"
#include "clipboard.h"
#include "display_mode.h"
#include "display_setup.h"
#include "driver_install.h"
#include "follow.h"
#include "foreground.h"
#include "full_screen.h"
#include "own_size.h"
#include "held_place.h"
#include "keyboard_holder.h"
#include "left_down.h"
#include "mouse_fence.h"
#include "occlusion.h"
#include "agent_rules.h"
#include "lan_address.h"
#include "tailscale.h"
#include "transfer.h"
#include "wake.h"
#include "window_fit.h"
#include "host_window.h"
#include "installer.h"
#include "links.h"
#include "ports.h"
#include "quit_app.h"
#include "send_to_mac.h"
#include "session_takeover.h"
#include "token_store.h"
#include "stranded.h"
#include "window_restore.h"
#include "crash_report.h"
#include "updater.h"
#include "integrity.h"
#include "util.h"
#include "wire_fields.h"

// The media path is MSVC-only: Windows.Graphics.Capture and Media Foundation
// both arrive through C++/WinRT and the Windows SDK, neither of which mingw
// has. The cross-compiled build is a development convenience; what ships is
// built on Windows.
#include "media/log.h"
#ifdef SOLSTREAM_MEDIA
#include "media/audio.h"
#include "media/audio_source.h"
#include "media/capture.h"
#include "media/channel.h"
#include "media/session.h"
#include "media/input.h"
#endif
#include "vdd.h"
#include "app_ids.h"
#include "app_order.h"

namespace {

using solstream::DeriveMediaKeys;
using solstream::EcdhSecret;
using solstream::FieldNumber;
using solstream::FieldString;
using solstream::FoldCase;
using solstream::FromHex;
using solstream::JsonEscape;
using solstream::LocalDataPath;
using solstream::NewEcdhKeyPair;
using solstream::RandomHex;
using solstream::ToHex;
using solstream::ToUtf8;
using solstream::ToWide;

constexpr unsigned short kDefaultPort = solstream::kDefaultPort;

// By default this socket is bound to loopback only and reached through an SSH
// tunnel; anywhere else a token is required. --listen-all is opt-in and warns.
constexpr const char* kLoopback = "127.0.0.1";
// 2 since auth v2: the token is proved rather than sent. A v1 host and a v2
// Mac cannot interoperate, and deliberately so -- see the client's refusal.
constexpr int kProtocolVersion = 2;

/// The display SolStream captures. Chosen at startup to the virtual one when
/// there is one, because a crop taken from a real monitor is a crop out of
/// somebody's actual screen -- and chosen again when the window's "Set up"
/// installs one or the displays change, which is why it is behind a lock: the
/// status, watcher and command threads all read it, and it can now change
/// under them.
std::mutex g_capture_mutex;
std::wstring g_capture_display;

std::wstring CaptureDisplay() {
    std::lock_guard<std::mutex> lock(g_capture_mutex);
    return g_capture_display;
}
/// How many Macs are connected right now, for the window.
std::atomic<int> g_clients_connected{0};
/// How many of those have presented the token, which is a different number and
/// the one the window actually wants.
///
/// A Mac that has connected but not authenticated is a Mac SITTING ON THE TOKEN
/// PROMPT — and the window used to treat it as a live session: it said
/// "Streaming to your Mac", and it hid the pairing token, on the grounds that a
/// visible token beside a live session is an invitation. Both are right about a
/// real session and exactly backwards here. The one thing the user needs at that
/// moment is the token, and connecting is what made it disappear.
std::atomic<int> g_clients_authenticated{0};

// ── Logging ──────────────────────────────────────────────────────────────────

void Log(const char* fmt, ...) {
    char line[2048];
    va_list args;
    va_start(args, fmt);
    const int written = std::vsnprintf(line, sizeof(line), fmt, args);
    va_end(args);
    if (written < 0) {
        return;
    }

    // The elevated halves of setup never open the file below: its folder is
    // the user's to redirect (installer.h, HostLogSink). The install log
    // writes to stderr itself.
    if (solstream::HostLogGoesToInstallLog()) {
        solstream::WriteInstallLog(line);
        return;
    }

    std::fprintf(stderr, "%s\n", line);
    std::fflush(stderr);

    // Opened per line rather than held: this runs for days, and a handle held
    // open for days is a log nobody can delete and a last line nobody can read
    // until the process exits.
    // Beside the token. Log() used to write only to stderr, and an installed
    // agent has no console, so a failure on any machine but a development box
    // said nothing at all.
    static const std::wstring path = LocalDataPath(L"solstream.log");
    if (path.empty()) {
        return;
    }
    // Serialised, and opened shared with other writers including DELETE: several
    // threads log through here, a narrower share mode silently lost the second
    // of two simultaneous lines, and rotation could not rename a file another
    // handle had open. The mutex makes check-size-then-rotate atomic.
    static std::mutex writing;
    std::lock_guard<std::mutex> held(writing);
    constexpr DWORD kShare = FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE;
    HANDLE file = CreateFileW(path.c_str(), FILE_APPEND_DATA, kShare,
                              nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return;
    }
    // Rolled at a megabyte, from the top. A log that grows without bound on a
    // machine nobody looks at is a disk that fills up eventually.
    LARGE_INTEGER size{};
    if (GetFileSizeEx(file, &size) && size.QuadPart > 1024 * 1024) {
        CloseHandle(file);
        DeleteFileW((path + L".1").c_str());
        MoveFileW(path.c_str(), (path + L".1").c_str());
        file = CreateFileW(path.c_str(), FILE_APPEND_DATA, kShare, nullptr,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (file == INVALID_HANDLE_VALUE) {
            return;
        }
    }
    SYSTEMTIME now{};
    GetLocalTime(&now);
    // The process id, because one file can have two writers: the installed
    // agent and a development copy both started at logon once, and their lines
    // interleaved into what read as a single agent that bound its port, failed
    // to bind it, and carried on regardless.
    char stamped[2200];
    const int total = std::snprintf(stamped, sizeof(stamped),
                                    "%04d-%02d-%02d %02d:%02d:%02d  [%lu] %s\r\n",
                                    now.wYear, now.wMonth, now.wDay, now.wHour,
                                    now.wMinute, now.wSecond,
                                    (unsigned long) GetCurrentProcessId(), line);
    if (total > 0) {
        DWORD put = 0;
        WriteFile(file, stamped, (DWORD) total, &put, nullptr);
    }
    CloseHandle(file);
}

// ── Text ─────────────────────────────────────────────────────────────────────

/// An address somebody could actually type on their Mac.
///
/// The window used to show the BIND address, which for an installed host is
/// "0.0.0.0" — true, and useless: it is the answer to "which interfaces am I
/// listening on", printed under a label that asks "where should my Mac look".
///
/// Answered by asking the routing table, not by ranking a list of addresses.
///
/// A Windows PC has more addresses than it has networks. Hyper-V, WSL and
/// Docker each add a virtual switch with its own private range, and on this
/// project's own test machine the highest-ranked address by any sensible
/// heuristic was a 172.x.x.x address on a Hyper-V switch that no Mac
/// anywhere can reach, printed under "Address" as though it were the answer.
///
/// Connecting a UDP socket sends nothing; it only makes Windows choose the
/// interface it would use to reach the outside world, which is the interface a
/// Mac on the same network is on. Then ask the socket which address that was.
std::string RoutedLocalAddress() {
    SOCKET probe = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (probe == INVALID_SOCKET) {
        return {};
    }
    // A public address that is never contacted. 192.0.2.1 is TEST-NET-1,
    // reserved by RFC 5737 for exactly this kind of use, so it cannot collide
    // with anything real even if something did try to send.
    sockaddr_in target{};
    target.sin_family = AF_INET;
    target.sin_port = htons(53);
    inet_pton(AF_INET, "192.0.2.1", &target.sin_addr);

    std::string address;
    if (connect(probe, (sockaddr*) &target, sizeof(target)) == 0) {
        sockaddr_in local{};
        int size = sizeof(local);
        char text[INET_ADDRSTRLEN] = {0};
        if (getsockname(probe, (sockaddr*) &local, &size) == 0
            && inet_ntop(AF_INET, &local.sin_addr, text, sizeof(text)) != nullptr) {
            address = text;
        }
    }
    closesocket(probe);
    return address == "0.0.0.0" ? std::string() : address;
}

/// The address at the other end of a connected socket, for the log: which
/// machine a refused proof or a held socket came from. Asked of the socket
/// while it is open.
std::string PeerOf(SOCKET client) {
    sockaddr_in peer{};
    int size = sizeof(peer);
    char text[INET_ADDRSTRLEN] = {0};
    if (getpeername(client, (sockaddr*) &peer, &size) != 0 || peer.sin_family != AF_INET
        || inet_ntop(AF_INET, &peer.sin_addr, text, sizeof(text)) == nullptr) {
        return "an unknown address";
    }
    return text;
}

/// The address of the client this thread is serving, or was offered a
/// takeover by; set where the thread first has the socket. A thread's own, so
/// the functions further down that refuse a proof need not be handed it.
thread_local std::string t_peer = "an unknown address";

/// A line every connection writes, whoever makes it: twenty in any ten
/// seconds, and the rest counted. Each one used to be written, and a loop of
/// connects from anywhere on the network rolled the whole log away in
/// seconds -- what the accept loop's own failure line was already limited for.
struct LimitedLog {
    const char* about;
    std::mutex lock;
    solstream::LogBudget budget;

    void Write(const char* fmt, va_list args) {
        char line[512];
        if (std::vsnprintf(line, sizeof(line), fmt, args) < 0) {
            return;
        }
        unsigned missed = 0;
        {
            std::lock_guard<std::mutex> guard(lock);
            if (!budget.Spend(GetTickCount64(), missed)) {
                return;
            }
        }
        if (missed != 0) {
            Log("[agent] %u lines about %s were left out before this one", missed, about);
        }
        Log("%s", line);
    }
};

void LogArrival(const char* fmt, ...) {
    static LimitedLog log{"connections arriving", {}, {}};
    va_list args;
    va_start(args, fmt);
    log.Write(fmt, args);
    va_end(args);
}

/// The same for what a client is refused, which one that has proved nothing
/// can bring about as fast as it can send. Counted apart, or it would leave
/// out who arrived.
void LogRefusal(const char* fmt, ...) {
    static LimitedLog log{"refusals", {}, {}};
    va_list args;
    va_start(args, fmt);
    log.Write(fmt, args);
    va_end(args);
}

/// The local address a datagram to `peer` would leave from, or empty when
/// Windows will not say. Sends nothing, as above.
std::string LocalAddressToward(const sockaddr_in& peer) {
    SOCKET probe = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (probe == INVALID_SOCKET) {
        return {};
    }
    std::string address;
    if (connect(probe, (const sockaddr*) &peer, sizeof(peer)) == 0) {
        sockaddr_in local{};
        int size = sizeof(local);
        char text[INET_ADDRSTRLEN] = {0};
        if (getsockname(probe, (sockaddr*) &local, &size) == 0
            && inet_ntop(AF_INET, &local.sin_addr, text, sizeof(text)) != nullptr) {
            address = text;
        }
    }
    closesocket(probe);
    return address == "0.0.0.0" ? std::string() : address;
}

/// The fallback, for a machine with no route off itself at all. Ranked, and
/// 172.16/12 is ranked BELOW the VPN range rather than with the other private
/// blocks: in practice a 172.x address on Windows is a virtual switch far more
/// often than it is somebody's home network.
std::string BestLocalAddress() {
    // The route out is a VPN's while one that carries everything is on, and
    // the Mac at home cannot reach that.
    if (const std::string address = solstream::LanAddress(RoutedLocalAddress());
        !address.empty()) {
        return address;
    }
    char host[256] = {0};
    if (gethostname(host, sizeof(host)) != 0) {
        return {};
    }
    addrinfo hints{};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* found = nullptr;
    if (getaddrinfo(host, nullptr, &hints, &found) != 0) {
        return {};
    }

    std::string best;
    int best_rank = 0;
    for (addrinfo* at = found; at != nullptr; at = at->ai_next) {
        const auto* in = reinterpret_cast<const sockaddr_in*>(at->ai_addr);
        const unsigned long bits = ntohl(in->sin_addr.s_addr);
        const unsigned a = (bits >> 24) & 0xFF;
        const unsigned b = (bits >> 16) & 0xFF;

        int rank = 1;
        if (a == 127) {
            continue;  // loopback is never the answer to "where should my Mac look"
        } else if (a == 169 && b == 254) {
            continue;  // link-local means DHCP did not answer
        } else if (a == 192 && b == 168) {
            rank = 5;
        } else if (a == 10) {
            rank = 4;
        } else if (a == 100 && b >= 64 && b <= 127) {
            rank = 3;  // CGNAT, which in practice means Tailscale
        } else if (a == 172 && b >= 16 && b <= 31) {
            rank = 2;  // usually a Hyper-V, WSL or Docker switch
        }
        if (rank > best_rank) {
            char text[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &in->sin_addr, text, sizeof(text)) != nullptr) {
                best = text;
                best_rank = rank;
            }
        }
    }
    freeaddrinfo(found);
    return best;
}

/// This PC's name in UTF-8, as the greeting, the busy refusal and the discovery
/// answer all give it. Asked of the wide API: the ANSI one answers in the PC's
/// code page, so a PC called JÜRGEN-PC greeted the Mac with a byte its parser
/// would not take, and every connection to it ended on the first line.
std::string ComputerName() {
    wchar_t name[256] = {};
    DWORD size = 256;
    if (!GetComputerNameW(name, &size)) {
        return {};
    }
    return ToUtf8(std::wstring(name, size));
}

/// One log line per sentence. Several of the setup steps report a paragraph of
/// what they did, and a log line with newlines inside it is a log line nothing
/// downstream can count.
std::vector<std::string> SplitLines(const std::string& text) {
    std::vector<std::string> lines;
    size_t start = 0;
    while (start <= text.size()) {
        const size_t end = text.find('\n', start);
        const std::string line = text.substr(start, end == std::string::npos
                                                        ? std::string::npos
                                                        : end - start);
        if (!line.empty()) {
            lines.push_back(line);
        }
        if (end == std::string::npos) {
            break;
        }
        start = end + 1;
    }
    return lines;
}

// ── Displays ─────────────────────────────────────────────────────────────────

struct Display {
    std::string device_name;  // matches the DXGI DeviceName
    std::string adapter;      // e.g. "NVIDIA GeForce RTX 4070 SUPER", "Virtual Display Driver"
    RECT bounds{};
    bool primary = false;
};

/// The GDI adapter driving a display.
///
/// The Mac uses this to tell a virtual display from a physical one. Parking the
/// streamed application on a display of its own is what stops anything the user
/// has open on the real monitor from ever landing inside the crop.
std::string AdapterDescription(const wchar_t* device_name) {
    for (DWORD i = 0;; ++i) {
        DISPLAY_DEVICEW adapter{};
        adapter.cb = sizeof(adapter);
        if (!EnumDisplayDevicesW(nullptr, i, &adapter, 0)) {
            return {};
        }
        if (wcscmp(adapter.DeviceName, device_name) == 0) {
            return ToUtf8(adapter.DeviceString);
        }
    }
}

BOOL CALLBACK MonitorProc(HMONITOR monitor, HDC, LPRECT, LPARAM param) {
    auto* displays = reinterpret_cast<std::vector<Display>*>(param);

    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) {
        return TRUE;
    }

    Display display;
    display.device_name = ToUtf8(info.szDevice);
    display.adapter = AdapterDescription(info.szDevice);
    display.bounds = info.rcMonitor;
    display.primary = (info.dwFlags & MONITORINFOF_PRIMARY) != 0;
    displays->push_back(std::move(display));
    return TRUE;
}

std::vector<Display> EnumerateDisplays() {
    std::vector<Display> displays;
    EnumDisplayMonitors(nullptr, nullptr, MonitorProc, reinterpret_cast<LPARAM>(&displays));
    return displays;
}

/// The capture display as the host window says it: "ready", and its size
/// when Windows will say it -- "ready · 2560×1440".
std::wstring VirtualDisplaySummary(const std::wstring& device) {
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    if (device.empty()
        || !EnumDisplaySettingsW(device.c_str(), ENUM_CURRENT_SETTINGS, &mode)
        || mode.dmPelsWidth == 0 || mode.dmPelsHeight == 0) {
        return L"ready";
    }
    return L"ready \u00B7 " + std::to_wstring(mode.dmPelsWidth) + L"\u00D7"
         + std::to_wstring(mode.dmPelsHeight);
}

/// Pick what is captured: the virtual display when there is one, so a crop
/// can never be a crop out of somebody's real screen. At startup, again once
/// the window has installed one, and again whenever the displays change under
/// the choice (RechooseCaptureDisplayIfStale). A session already streaming
/// keeps the display it opened on; the next one uses this.
void ChooseCaptureDisplay() {
    std::wstring chosen;
    const std::vector<Display> displays = EnumerateDisplays();
    const std::string configured = ToUtf8(solstream::VirtualDisplayDevice());
    for (const Display& display : displays) {
        // Ours only, as below and as RechooseCaptureDisplayIfStale asks.
        if (!configured.empty() && display.device_name == configured
            && solstream::IsSolStreamDisplayDriver(ToWide(display.adapter))) {
            chosen = ToWide(display.device_name);
            Log("[agent] capturing %s [%s]", display.device_name.c_str(),
                display.adapter.c_str());
            break;
        }
    }
    if (chosen.empty()) {
        for (const Display& display : displays) {
            // Ours only. This used to match "virtual" or "idd" anywhere in the
            // adapter name, which is every phone-as-monitor and remote-desktop
            // product's display too — and capturing one of those streams a
            // screen SolStream did not size, from a display it does not
            // control. Better the primary below, which at least says plainly
            // what it is.
            const std::string& adapter = display.adapter;
            if (solstream::IsSolStreamDisplayDriver(ToWide(adapter))) {
                chosen = ToWide(display.device_name);
                Log("[agent] capturing %s [%s]", display.device_name.c_str(), adapter.c_str());
                break;
            }
        }
    }
    if (chosen.empty()) {
        for (const Display& display : displays) {
            if (display.primary) {
                chosen = ToWide(display.device_name);
                Log("[agent] no virtual display; falling back to %s",
                    display.device_name.c_str());
                break;
            }
        }
    }

    std::lock_guard<std::mutex> lock(g_capture_mutex);
    g_capture_display = chosen;
}

/// Choose again when the displays have changed under the choice; see
/// capture_display.h. `displays` is what the watcher's last look found
/// (LookAtDisplays).
void RechooseCaptureDisplayIfStale(const std::vector<Display>& displays) {
    std::vector<solstream::PresentDisplay> present;
    for (const Display& display : displays) {
        solstream::PresentDisplay entry;
        entry.name = ToWide(display.device_name);
        entry.ours = solstream::IsSolStreamDisplayDriver(ToWide(display.adapter));
        present.push_back(entry);
    }
    const std::wstring current = CaptureDisplay();
    if (solstream::CaptureDisplayIsStale(current, present, solstream::VirtualDisplayDevice())) {
        Log("[agent] the displays changed under %s; choosing what to capture again",
            current.empty() ? "no capture display" : ToUtf8(current).c_str());
        ChooseCaptureDisplay();
    }
}

/// Point a display at the mode that best fits a requested canvas.
///
/// The Mac asks the host to render at the Mac's own resolution: a bigger canvas
/// spends encoder time and bitrate on pixels nobody sees, and a smaller one gets
/// upscaled and looks soft.
///
/// This only ever SWITCHES between modes the driver already offers, which is
/// immediate. Adding a mode to a virtual display is the expensive operation — it
/// needs a device restart — so the modes are seeded once at setup instead.
/// Picks the smallest mode that still covers the request, so the Mac's window is
/// never upscaled, and falls back to the largest available if nothing covers it.
/// Then, at that size, the rate ChooseRefresh picks (display_mode.h).
/// `applied` says whether a mode was put on the display, rather than found
/// there already.
/// With `only_look` nothing is: the answer is what would be.
bool SetDisplayMode(const std::wstring& device, int want_w, int want_h, bool only_look,
                    int& out_w, int& out_h, int& out_hz, bool& applied) {
    applied = false;
    // The size first, and the rate apart from it. Ranking on area alone left
    // the winner as whichever rate the driver happened to enumerate first, and
    // the virtual display offers every resolution at several rates, so that
    // was a coin toss between 30 Hz and 120 Hz.
    // What the encoder does not take is passed over (kLargestCanvas): the
    // request is checked against 8192, and the largest offered would otherwise
    // be a size that never streams a frame.
    std::vector<solstream::DisplaySize> sizes;
    for (DWORD i = 0;; ++i) {
        DEVMODEW mode{};
        mode.dmSize = sizeof(mode);
        if (!EnumDisplaySettingsW(device.c_str(), i, &mode)) {
            break;
        }
        if (mode.dmBitsPerPel == 32) {
            sizes.push_back({mode.dmPelsWidth, mode.dmPelsHeight});
        }
    }
    const solstream::DisplaySize chosen = solstream::ChooseSize(
        sizes, {(unsigned) want_w, (unsigned) want_h});
    const DWORD best_w = chosen.width, best_h = chosen.height;
    if (best_w == 0) {
        return false;
    }

    // As few frames a second as the stream needs, rather than as many as the
    // display offers: on the virtual display that can be 120 Hz or more, and
    // Windows then composes it that often for a stream that takes 60. The
    // choice is written with CDS_UPDATEREGISTRY, so it persists. Not under the
    // stream's rate either: a display pinned at 30 Hz is indistinguishable,
    // from the Mac, from a network problem.
    std::vector<unsigned> offered;
    DEVMODEW best{};
    for (DWORD i = 0;; ++i) {
        DEVMODEW mode{};
        mode.dmSize = sizeof(mode);
        if (!EnumDisplaySettingsW(device.c_str(), i, &mode)) {
            break;
        }
        if (mode.dmBitsPerPel == 32 && mode.dmPelsWidth == best_w
            && mode.dmPelsHeight == best_h) {
            offered.push_back(mode.dmDisplayFrequency);
            if (offered.size() == 1) {
                best = mode;
            }
        }
    }
    const unsigned best_hz = solstream::ChooseRefresh(offered, solstream::kDisplayRefreshTarget);
    if (best_hz != 0) {
        best.dmDisplayFrequency = best_hz;
    }

    if (only_look) {
        out_w = (int) best_w;
        out_h = (int) best_h;
        out_hz = (int) best.dmDisplayFrequency;
        return true;
    }
    DEVMODEW current{};
    current.dmSize = sizeof(current);
    if (EnumDisplaySettingsW(device.c_str(), ENUM_CURRENT_SETTINGS, &current)
        && current.dmPelsWidth == best.dmPelsWidth
        && current.dmPelsHeight == best.dmPelsHeight
        // The rate counts as "already there" too, and only the rate chosen: a
        // display left at another by an earlier run -- 30 Hz, or the 120 Hz this
        // used to choose -- is otherwise never corrected, since the resolution
        // matches and nothing would ever be applied again.
        && (best_hz == 0 || current.dmDisplayFrequency == best_hz)) {
        out_w = (int) current.dmPelsWidth;
        out_h = (int) current.dmPelsHeight;
        out_hz = (int) current.dmDisplayFrequency;
        return true;  // already there; do not make the screen flash for nothing
    }

    best.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_BITSPERPEL
                  | (best_hz != 0 ? DM_DISPLAYFREQUENCY : 0);
    const LONG rc = ChangeDisplaySettingsExW(device.c_str(), &best, nullptr,
                                             CDS_UPDATEREGISTRY, nullptr);
    if (rc != DISP_CHANGE_SUCCESSFUL) {
        Log("[agent] mode change to %ux%u failed: %ld",
            best.dmPelsWidth, best.dmPelsHeight, rc);
        return false;
    }
    applied = true;
    out_w = (int) best.dmPelsWidth;
    out_h = (int) best.dmPelsHeight;
    out_hz = (int) best.dmDisplayFrequency;
    Log("[agent] display mode -> %dx%d @ %dHz", out_w, out_h, out_hz);
    return true;
}

// ── Windows ──────────────────────────────────────────────────────────────────

struct WindowInfo {
    HWND handle = nullptr;
    std::string title;
    std::string class_name;
    DWORD pid = 0;
    RECT frame{};   // the visible frame, excluding invisible resize borders
    RECT client{};  // client area in screen coordinates
    /// Something is drawn over this window's client area.
    ///
    /// This matters because the Mac crops a RECTANGLE out of the captured
    /// display: the crop has no idea where window borders are, so anything
    /// covering the tile is streamed as though it were part of the app.
    bool occluded = false;
    std::string occluded_by;
    /// Pixels of non-client caption above the client area.
    ///
    /// The Mac crops the CLIENT area, so a standard caption is already outside
    /// the crop and its minimise/maximise/close buttons never reach the stream.
    /// A window that draws its own caption inside the client area (Explorer,
    /// Chrome, Discord) reports 0 here — and for those the buttons share a strip
    /// with tabs and the address bar, so cropping them off would take real UI
    /// with them.
    int caption_inset = 0;
};

/// Could this window actually draw over what is beneath it?
///
/// WS_EX_TRANSPARENT marks a click-through overlay, and a layered window with
/// zero alpha draws nothing. Both sit above ordinary windows without hiding
/// anything, so treating them as occluders would report a permanent false
/// positive on any machine with a game overlay installed.
bool CanPaintOver(HWND window) {
    const LONG_PTR style = GetWindowLongPtrW(window, GWL_EXSTYLE);

    // Click-through overlay.
    if (style & WS_EX_TRANSPARENT) {
        return false;
    }

    if (style & WS_EX_LAYERED) {
        BYTE alpha = 255;
        DWORD flags = 0;
        COLORREF key = 0;
        if (GetLayeredWindowAttributes(window, &key, &alpha, &flags)) {
            if ((flags & LWA_ALPHA) && alpha < 16) {
                return false;
            }
        } else {
            // The call only succeeds for windows that used
            // SetLayeredWindowAttributes. A failure means per-pixel alpha via
            // UpdateLayeredWindow, which is how game and chat overlays are
            // built -- screen-sized, and almost entirely transparent. Treating
            // those as occluders reports a permanent false positive.
            //
            // It is also how a modern Windows dialog draws its shadow, so this
            // misses a real one: a Windows Security prompt about SolStream sat
            // in the middle of a streamed window and nothing reported it.
            //
            // Tried and reverted: counting a layered window as an occluder when
            // it takes focus and does not span the screen. That is true of a
            // dialog, and also true of a background window this machine happens
            // to run called "AwsBuddyWindow" -- after which EVERY window on the
            // host reported as occluded, permanently. A warning pinned over
            // every stream forever is worse than missing an occasional dialog,
            // and the comment above had already learned this once.
            //
            // A correct test needs to know whether the pixels are actually
            // opaque, which neither the window styles nor the layered-window
            // attributes answer.
            return false;
        }
    }

    // A window that never takes focus and hides from the task bar is
    // decoration, not something a user would say is "covering" their app.
    if ((style & WS_EX_NOACTIVATE) && (style & WS_EX_TOOLWINDOW)) {
        return false;
    }
    return true;
}

bool Intersects(const RECT& a, const RECT& b) {
    return a.left < b.right && b.left < a.right &&
           a.top < b.bottom && b.top < a.bottom;
}

/// Windows 10+ window rectangles include an invisible resize border, so
/// GetWindowRect overstates the visible bounds by several pixels on each side.
/// DWM knows the truth; fall back only if it refuses.
RECT VisibleFrame(HWND window) {
    RECT frame{};
    if (SUCCEEDED(DwmGetWindowAttribute(window, DWMWA_EXTENDED_FRAME_BOUNDS,
                                        &frame, sizeof(frame)))) {
        return frame;
    }
    GetWindowRect(window, &frame);
    return frame;
}

/// Whether a rectangle covers anything at all.
bool HasArea(const RECT& rect) {
    return (rect.right - rect.left) > 0 && (rect.bottom - rect.top) > 0;
}

/// Whether DWM has cloaked this window: it counts as visible, and nothing of
/// it is on screen.
bool IsCloaked(HWND window) {
    int cloaked = 0;
    return SUCCEEDED(DwmGetWindowAttribute(window, DWMWA_CLOAKED, &cloaked, sizeof(cloaked)))
           && cloaked != 0;
}

/// Client area, in screen coordinates.
RECT ClientAreaInScreen(HWND window) {
    RECT client{};
    GetClientRect(window, &client);
    POINT topLeft{client.left, client.top};
    POINT bottomRight{client.right, client.bottom};
    ClientToScreen(window, &topLeft);
    ClientToScreen(window, &bottomRight);
    return RECT{topLeft.x, topLeft.y, bottomRight.x, bottomRight.y};
}

/// IsUserWindow, all but its last test: that the window's visible frame covers
/// anything. Split out so a caller that has measured the frame already need
/// not measure it again.
/// The taskbars and the desktop: windows no application owns, which nothing
/// the Mac does should list, move or lock.
bool IsShellWindow(HWND window) {
    wchar_t cls[64] = {0};
    GetClassNameW(window, cls, 64);
    return wcscmp(cls, L"Shell_TrayWnd") == 0 || wcscmp(cls, L"Shell_SecondaryTrayWnd") == 0
        || wcscmp(cls, L"Progman") == 0 || wcscmp(cls, L"WorkerW") == 0;
}

bool IsUserWindowAsideFromFrame(HWND window) {
    if (!IsWindowVisible(window) || IsIconic(window) || IsShellWindow(window)) {
        return false;
    }

    // Never our own host window. It is visible, titled, unowned and not a tool
    // window, so it passes every test below and a client could ask for its
    // handle, `place` it onto the captured display and `focus` it -- which would
    // put the pairing token, and anything else this program shows a human at the
    // PC, inside the video feed of the client doing the asking, with the clicks
    // to match.
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    if (pid == GetCurrentProcessId()) {
        return false;
    }
    if (GetWindow(window, GW_OWNER) != nullptr) {
        return false;  // tool palettes, dialogs owned by another window
    }

    const LONG_PTR style = GetWindowLongPtrW(window, GWL_EXSTYLE);
    if (style & WS_EX_TOOLWINDOW) {
        return false;
    }

    // UWP keeps invisible "ghost" windows around that pass every check above;
    // DWM marks them cloaked. Without this the window list is full of junk.
    if (IsCloaked(window)) {
        return false;
    }

    // InternalGetWindowText reads the title Windows keeps for the window and
    // never sends it a message. GetWindowTextLength may send one, and this runs
    // on the host window's own thread for every window event, and on the
    // command thread for `windows` and every quarter second of a `launch`: one
    // hung application could stop all three.
    wchar_t title[2] = {};
    return InternalGetWindowText(window, title, 2) != 0;
}

/// Is this a window a user would think of as an application window?
bool IsUserWindow(HWND window) {
    return IsUserWindowAsideFromFrame(window) && HasArea(VisibleFrame(window));
}

/// Accumulates the enumeration, plus every visible window above the current
/// one, so occlusion can be decided in a single top-to-bottom pass.
struct EnumState {
    std::vector<WindowInfo> windows;
    std::vector<std::pair<RECT, std::string>> above;
};

BOOL CALLBACK WindowProc(HWND window, LPARAM param) {
    auto* state = reinterpret_cast<EnumState*>(param);

    // Anything visible can occlude, including the tool windows and owned
    // dialogs that IsUserWindow filters out of the reported list — but only if
    // it actually paints. Screen-wide click-through overlays (the NVIDIA
    // GeForce overlay is the usual one) sit above everything and would
    // otherwise report constant false occlusion.
    const bool visible = IsWindowVisible(window) && !IsIconic(window) && CanPaintOver(window);
    // Whether THIS window ended up in `above`, which the occlusion pass below
    // needs to know and cannot assume — see the note there.
    bool self_in_above = false;
    // Measured at most once: by this block for a window that can occlude, and
    // otherwise below, only for one that passes every other test.
    bool measured = false;
    RECT frame{};
    if (visible && !IsCloaked(window)) {
        frame = VisibleFrame(window);
        measured = true;
        if (HasArea(frame)) {
            wchar_t occluder_title[128] = {};
            GetWindowTextW(window, occluder_title, 128);
            state->above.emplace_back(frame, ToUtf8(occluder_title));
            self_in_above = true;
        }
    }

    if (!IsUserWindowAsideFromFrame(window)) {
        return TRUE;
    }
    if (!measured) {
        frame = VisibleFrame(window);
    }
    if (!HasArea(frame)) {
        return TRUE;
    }
    auto* windows = &state->windows;

    WindowInfo info;
    info.handle = window;
    info.frame = frame;
    info.client = ClientAreaInScreen(window);
    info.caption_inset = (int) std::max(0L, info.client.top - info.frame.top);
    GetWindowThreadProcessId(window, &info.pid);

    // Never by messaging the window; see IsUserWindowAsideFromFrame. Sized by
    // GetWindowTextLength, this sent every listed window a message, and one
    // hung application held the command thread -- and every request behind it
    // -- for as long as it stayed hung. A title past 1023 characters is cut.
    wchar_t title[1024] = {};
    const int copied = InternalGetWindowText(window, title, 1024);
    info.title = ToUtf8(std::wstring(title, static_cast<size_t>(std::max(copied, 0))));

    wchar_t class_name[256] = {};
    GetClassNameW(window, class_name, 256);
    info.class_name = ToUtf8(class_name);

    // Everything already in `above` was enumerated earlier, i.e. is higher in
    // the Z-order. Report whichever covers the most of the tile — the first one
    // found is not necessarily the one a user would blame.
    //
    // The last entry is this window itself ONLY when the block at the top of
    // this function appended it, and that block has a test the reported list
    // does not: CanPaintOver. A window that fails it — any window built on
    // UpdateLayeredWindow, which is a great many of them — is still a user
    // window and still gets here, with nothing of its own in `above`. Skipping
    // the last entry unconditionally therefore skipped a real occluder, and it
    // skipped the nearest one, which is the one most likely to be over the tile.
    const size_t occluders =
        self_in_above ? state->above.size() - 1 : state->above.size();
    long long worst = 0;
    for (size_t i = 0; i < occluders; ++i) {
        const RECT& other = state->above[i].first;
        if (!Intersects(other, info.client)) {
            continue;
        }
        const long long overlap =
            (long long) (std::min(other.right, info.client.right) - std::max(other.left, info.client.left)) *
            (long long) (std::min(other.bottom, info.client.bottom) - std::max(other.top, info.client.top));
        if (overlap > worst) {
            worst = overlap;
            info.occluded = true;
            info.occluded_by = state->above[i].second;
        }
    }

    windows->push_back(std::move(info));
    return TRUE;
}

std::vector<WindowInfo> EnumerateWindows() {
    EnumState state;
    EnumWindows(WindowProc, reinterpret_cast<LPARAM>(&state));
    return std::move(state.windows);
}

/// Resolve a window id from the wire, refusing our own windows.
///
/// Keeping the host window out of `windows` hides the handle but does not
/// protect it: every id here arrives from the client, and a handle that is
/// merely unlisted can still be guessed -- they are small, dense integers. This
/// is the one place `focus`, `place`, `topmost` and `lock` all pass through, so
/// it is the place the rule belongs.
HWND WindowFromId(uint64_t id) {
    // A window handle is 32 bits wide to user32 whatever the pointer size, so
    // a high half would name the same window under a second id -- and the
    // slots that remember a window's original style and place compare the
    // whole id, so the second would record the first's changes as original.
    if (id == 0 || id > 0xFFFFFFFFull) {
        return nullptr;
    }
    auto handle = reinterpret_cast<HWND>(static_cast<uintptr_t>(id));
    if (!IsWindow(handle)) {
        return nullptr;
    }
    DWORD pid = 0;
    GetWindowThreadProcessId(handle, &pid);
    if (pid == GetCurrentProcessId()) {
        Log("[agent] refused a command aimed at SolStream's own window");
        return nullptr;
    }
    // Only an application's own top-level windows, which are all the Mac is
    // ever given: not a control inside one, and not the taskbar or the
    // desktop, which `place` could move and `lock` strip of their frames.
    if (GetAncestor(handle, GA_ROOT) != handle) {
        Log("[agent] refused a command aimed at a child window");
        return nullptr;
    }
    if (IsShellWindow(handle)) {
        Log("[agent] refused a command aimed at the taskbar or the desktop");
        return nullptr;
    }
    return handle;
}

uint64_t IdFromWindow(HWND window) {
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(window));
}

/// The HMONITOR behind a `\\.\DISPLAYn` name.
///
/// The `displays` command names a display the way DXGI and the display settings
/// do, and the capture path wants a monitor handle. A device restart renumbers
/// these, which is a known trap on this machine -- so the lookup is done every
/// time rather than cached.
HMONITOR MonitorFromDeviceName(const std::wstring& device_name) {
    struct Search {
        std::wstring wanted;
        HMONITOR found = nullptr;
    } search;
    search.wanted = device_name;
    EnumDisplayMonitors(nullptr, nullptr,
        [](HMONITOR monitor, HDC, LPRECT, LPARAM param) -> BOOL {
            auto* state = reinterpret_cast<Search*>(param);
            MONITORINFOEXW info{};
            info.cbSize = sizeof(info);
            if (GetMonitorInfoW(monitor, &info)
                && state->wanted == info.szDevice) {
                state->found = monitor;
                return FALSE;
            }
            return TRUE;
        },
        reinterpret_cast<LPARAM>(&search));
    return search.found;
}

/// Whether a window at `held` is on the display that `wanted` is on, by the
/// middle of each: a window can be larger than its display. True when `wanted`
/// is on none, and there is no telling.
bool IsOnTheDisplayOf(const RECT& held, const RECT& wanted) {
    const auto display = [](const RECT& rect) {
        return MonitorFromPoint(POINT{rect.left + (rect.right - rect.left) / 2,
                                      rect.top + (rect.bottom - rect.top) / 2},
                                MONITOR_DEFAULTTONULL);
    };
    const HMONITOR streamed = display(wanted);
    return !streamed || display(held) == streamed;
}

/// ForceForeground's requests, and the one thread that asks for them, so that
/// a hung app holds one thread rather than one per click, and a request it
/// finishes late puts the newest window in front; see foreground.h.
solstream::ForegroundTurns g_foreground_turns;
solstream::LatestJobWorker& g_foreground_worker = *new solstream::LatestJobWorker;

/// Actually give a window the keyboard focus, and say whether it worked.
///
/// SetForegroundWindow on its own is not enough. Windows refuses a foreground
/// change requested by a process that does not already own the foreground, and
/// the refusal is silent — the call returns FALSE and nothing happens. The
/// agent is a background process, so it is refused by default.
///
/// That matters far more than it sounds. The host injects keystrokes with
/// SendInput, which delivers them to whatever window has the foreground on this
/// PC — not to the window we happen to be streaming. So a failed focus does not
/// mean "the window looks inactive": it means every key the user types goes
/// into a DIFFERENT application, invisibly, while the streamed one sits on
/// screen doing nothing. Measured: streaming an already-open terminal and then
/// switching to Character Map left the terminal foreground, and everything
/// typed at Character Map was fed to the terminal's command prompt instead.
///
/// The way out is AttachThreadInput. A thread sharing the foreground window's
/// input queue counts as owning the foreground, so the call is permitted; we
/// attach, ask, and detach again. Deliberately NOT used: the documented
/// alternative is to turn the foreground lock off system-wide with
/// SPI_SETFOREGROUNDLOCKTIMEOUT, which is the user's setting to make, not ours.
///
/// Returns what GetForegroundWindow actually says afterwards, never the result
/// of the request — the whole problem here is a call that claims nothing and
/// fails anyway.
/// The window that takes `window`'s input: the dialog it is waiting on, when it
/// has one open. A window with a modal dialog is disabled, and given the
/// foreground itself it took it with the dialog drawn on top and inactive --
/// "Save As" in front of Notepad, and the file name typed into nothing, while
/// `focus` said it had worked. The dialog is what Alt+Tab would activate.
HWND InputOwner(HWND window) {
    if (IsWindowEnabled(window)) {
        return window;
    }
    const HWND popup = GetLastActivePopup(window);
    if (popup && popup != window && IsWindowVisible(popup) && IsWindowEnabled(popup)) {
        return popup;
    }
    return window;
}

bool ForceForeground(HWND window) {
    // A hung application cannot take the foreground anyway, and every call
    // below would wait on its message loop -- and AttachThreadInput would tie
    // this thread's input to a queue nobody is reading.
    if (IsHungAppWindow(window)) {
        return false;
    }

    // All of it on the foreground worker, with a bound on the wait. The restore
    // and the raise wait on the window's app, which IsHungAppWindow calls hung
    // only after some seconds, and joined to the holder's queue the foreground
    // calls wait on the holder; either one hung would hold this thread and
    // every command behind it. A request made while the worker is still stuck
    // on an earlier one replaces any other waiting. See foreground.h.
    const solstream::ForegroundTurns::Turn turn = g_foreground_turns.Begin(window);
    const uint64_t ticket = g_foreground_worker.Submit([window, turn] {
        // Asked first, briefly: a window whose app has just hung passes
        // IsHungAppWindow for five seconds, and the synchronous calls below
        // would hold the one worker on it, and every later window with it.
        const bool answers = solstream::AnswersWithin(window, solstream::kForegroundProbeMs);
        if (IsIconic(window)) {
            if (answers) {
                ShowWindow(window, SW_RESTORE);
            } else {
                ShowWindowAsync(window, SW_RESTORE);
            }
        }
        // Z-order first, and unconditionally: raising is not subject to the
        // foreground restriction, and it is what capture needs even in the
        // case where focus cannot be won. Synchronous: the foreground attempts
        // below depend on the window already being on top, and an asynchronous
        // raise lost the first of them in a live session -- "could not take
        // the foreground" until a later attempt landed. Asynchronous only for a
        // window that did not answer, which is not joined to below either.
        if (answers) {
            SetWindowPos(window, HWND_TOP, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            BringWindowToTop(window);
        } else {
            SetWindowPos(window, HWND_TOP, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
        }

        // Overtaken while stuck in the raise: the newer request's window goes
        // in front, not this one.
        const HWND wanted = g_foreground_turns.Wanted(turn, window);
        if (wanted && wanted != window && !IsHungAppWindow(wanted)) {
            SetWindowPos(wanted, HWND_TOP, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
        }
        // Against what takes its input: a disabled window already in front,
        // with its dialog inactive on top, is exactly the case to put right.
        if (wanted && GetForegroundWindow() != InputOwner(wanted) && !IsHungAppWindow(wanted)) {
            // A message queue of its own, which AttachThreadInput needs.
            MSG msg;
            PeekMessageW(&msg, nullptr, 0, 0, PM_NOREMOVE);
            const DWORD self_thread = GetCurrentThreadId();
            const HWND holder = GetForegroundWindow();
            const DWORD holder_thread =
                holder ? GetWindowThreadProcessId(holder, nullptr) : 0;
            // Not for a window that did not answer, and not while another
            // thread is joined to a queue -- a worker given up on, perhaps
            // stuck there.
            const bool wanted_answers =
                wanted == window
                    ? answers
                    : solstream::AnswersWithin(wanted, solstream::kForegroundProbeMs);
            const bool joining =
                wanted_answers
                && solstream::JoinsHolderQueue(holder_thread, self_thread,
                                               holder && IsHungAppWindow(holder))
                && g_foreground_turns.BeginJoin();
            const bool attached =
                joining && AttachThreadInput(self_thread, holder_thread, TRUE);
            if (joining && !attached) {
                g_foreground_turns.EndJoin();
            }

            const HWND target = InputOwner(wanted);
            SetForegroundWindow(target);
            // Both, because they answer different questions: which top-level
            // window is active, and which control inside it takes the keys.
            // Focus only when no control of the window has it already: on the
            // window's own thread the call succeeds, and focus on the frame
            // took it away from the text field the app had just put it back on.
            SetActiveWindow(target);
            const HWND focused = GetFocus();
            if (!focused || (focused != target && !IsChild(target, focused))) {
                SetFocus(target);
            }

            // Still refused: a Store app is in front or being asked for. Its
            // frame host refuses to be joined (access denied), and even joined,
            // Windows would not hand one the foreground when the lock timeout
            // is at its maximum, as it was on the dev PC. The process that sent
            // the last input may take the foreground, so send some -- a
            // movement of nothing -- and ask again. Measured there: refused
            // both ways before, granted both ways after.
            if (GetForegroundWindow() != target) {
                INPUT nudge{};
                nudge.type = INPUT_MOUSE;
                nudge.mi.dwFlags = MOUSEEVENTF_MOVE;
                // The Mac's, not the PC user's: see follow.h.
                nudge.mi.dwExtraInfo = solstream::kMacInputSignature;
                SendInput(1, &nudge, sizeof(nudge));
                SetForegroundWindow(target);
            }

            // Overtaken while asking: put the newest request's window back in
            // front, which this thread may still do while it is joined.
            const HWND newest = g_foreground_turns.Wanted(turn, window);
            if (newest && newest != wanted && !IsHungAppWindow(newest)) {
                SetForegroundWindow(InputOwner(newest));
            }

            if (attached) {
                AttachThreadInput(self_thread, holder_thread, FALSE);
                g_foreground_turns.EndJoin();
            }
        }
    });
    if (ticket == 0) {
        Log("[focus] no thread to ask for the foreground on; not asking");
    } else if (!g_foreground_worker.WaitFor(ticket, solstream::kForegroundWaitMs)) {
        Log("[focus] the window in front on the PC did not answer within %lu ms; "
            "not waiting for it", static_cast<unsigned long>(solstream::kForegroundWaitMs));
        // Stuck on an earlier request for a while: that thread is left to it,
        // and a fresh one asks for this window -- a few times, then no more.
        static std::atomic<bool> told_exhausted{false};
        switch (g_foreground_worker.ReplaceIfStuck()) {
        case solstream::StuckWorker::Replace:
            Log("[focus] the thread asking for the foreground has been stuck for over "
                "%llu ms; asking on a fresh one",
                static_cast<unsigned long long>(solstream::kForegroundStuckMs));
            break;
        case solstream::StuckWorker::Exhausted:
            if (!told_exhausted.exchange(true)) {
                Log("[focus] the thread asking for the foreground is stuck, and %d "
                    "fresh ones have been too; not starting another until the host "
                    "restarts", solstream::kForegroundMaxReplacements);
            }
            break;
        case solstream::StuckWorker::Keep:
            break;
        }
    }
    return GetForegroundWindow() == InputOwner(window);
}

// ── Launchable applications ──────────────────────────────────────────────────

struct AppEntry {
    std::string name;
    // The .lnk or .url itself, or shell:AppsFolder\<AppUserModelID> for an
    // application from the Store; ShellExecute resolves either.
    std::wstring path;
    // When a .lnk was last written; zero for the others.
    FILETIME written{};
};

/// Walk a Start Menu tree collecting shortcuts.
///
/// The shortcuts are launched as-is rather than resolved to their targets: that
/// keeps the arguments, working directory and "run as" flags the installer chose.
void ScanShortcuts(const std::wstring& dir, std::vector<AppEntry>& out, int depth) {
    if (depth > 4) {
        return;
    }
    WIN32_FIND_DATAW found{};
    HANDLE handle = FindFirstFileW((dir + L"\\*").c_str(), &found);
    if (handle == INVALID_HANDLE_VALUE) {
        return;
    }
    do {
        const std::wstring name = found.cFileName;
        if (name == L"." || name == L"..") {
            continue;
        }
        const std::wstring full = dir + L"\\" + name;
        if (found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            ScanShortcuts(full, out, depth + 1);
            continue;
        }
        // .url as well as .lnk: Steam and Epic put a .url in the Start Menu for
        // every game, and without them a gaming PC offered none of its games.
        // ShellExecute opens either, and the shell gives either an icon.
        if (name.size() <= 4
            || (_wcsicmp(name.c_str() + name.size() - 4, L".lnk") != 0
                && _wcsicmp(name.c_str() + name.size() - 4, L".url") != 0)) {
            continue;
        }
        const std::wstring stem = name.substr(0, name.size() - 4);
        const std::wstring lowered = FoldCase(stem);
        // A .url to a web page -- an installer's "Visit our website" -- is not
        // an application, and launching it would stream a browser. Games'
        // are steam:// and com.epicgames.launcher:// links.
        if (_wcsicmp(name.c_str() + name.size() - 4, L".url") == 0) {
            wchar_t target[512] = {};
            GetPrivateProfileStringW(L"InternetShortcut", L"URL", L"", target, 512, full.c_str());
            if (!solstream::IsLaunchableUrl(target)) {
                continue;
            }
        }
        // Nobody wants to stream an uninstaller, and clicking one by accident
        // from a list of application names would be genuinely bad.
        if (lowered.find(L"uninstall") != std::wstring::npos) {
            continue;
        }
        out.push_back(AppEntry{ToUtf8(stem), full, found.ftLastWriteTime});
    } while (FindNextFileW(handle, &found));
    FindClose(handle);
}

using solstream::IsAppsFolderPath;
using solstream::IsPackagedAppId;
using solstream::kAppsFolderPrefix;

/// PKEY_AppUserModel_ID, spelled out rather than taken from propkey.h: which
/// property keys come with uuid.lib differs between mingw and the Windows SDK,
/// and one that does not only shows up at link time, on the PC.
constexpr PROPERTYKEY kAppUserModelIdKey = {
    {0x9f4c2855, 0x9f79, 0x4b39, {0xa8, 0xd0, 0xe1, 0xd4, 0x2d, 0xe1, 0xd5, 0xf3}}, 5};

/// The applications from the Store -- Calculator, Xbox, WhatsApp, a Game
/// Pass game -- which have no Start Menu shortcut to find: the shell lists
/// them in its Apps folder, the same list the Start menu's "All apps" shows.
///
/// Bounded twice: the folder holds every desktop application as well, so a
/// PC with a lot installed has a long walk to its packaged ones, and the
/// walk is on the agent's one command thread.
void ScanPackagedApps(std::vector<AppEntry>& out) {
    constexpr size_t kMaxItemsWalked = 2000;
    constexpr size_t kMaxPackagedApps = 400;
    // COM scoped to this call, as in ShellExecuteBounded: the client thread's
    // apartment belongs to the media path's WinRT calls.
    const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    IShellItem* folder = nullptr;
    IEnumShellItems* items = nullptr;
    if (SUCCEEDED(SHGetKnownFolderItem(FOLDERID_AppsFolder, KF_FLAG_DEFAULT, nullptr,
                                       IID_PPV_ARGS(&folder)))
        && SUCCEEDED(folder->BindToHandler(nullptr, BHID_EnumItems, IID_PPV_ARGS(&items)))) {
        size_t walked = 0, kept = 0;
        IShellItem* item = nullptr;
        while (walked < kMaxItemsWalked && kept < kMaxPackagedApps
               && items->Next(1, &item, nullptr) == S_OK && item) {
            ++walked;
            IShellItem2* described = nullptr;
            wchar_t* id = nullptr;
            wchar_t* name = nullptr;
            if (SUCCEEDED(item->QueryInterface(IID_PPV_ARGS(&described)))
                && SUCCEEDED(described->GetString(kAppUserModelIdKey, &id))
                && IsPackagedAppId(id)
                && SUCCEEDED(item->GetDisplayName(SIGDN_NORMALDISPLAY, &name))
                && name && *name
                // As for shortcuts: never an uninstaller by accident.
                && FoldCase(name).find(L"uninstall") == std::wstring::npos) {
                out.push_back(AppEntry{ToUtf8(name), kAppsFolderPrefix + std::wstring(id), {}});
                ++kept;
            }
            CoTaskMemFree(name);
            CoTaskMemFree(id);
            if (described) {
                described->Release();
            }
            item->Release();
            item = nullptr;
        }
    }
    if (items) {
        items->Release();
    }
    if (folder) {
        folder->Release();
    }
    if (SUCCEEDED(com)) {
        CoUninitialize();
    }
}

std::vector<AppEntry> EnumerateApps() {
    std::vector<AppEntry> apps;
    wchar_t buffer[MAX_PATH] = {};
    const wchar_t* roots[] = {L"ProgramData", L"APPDATA"};
    for (const wchar_t* root : roots) {
        if (GetEnvironmentVariableW(root, buffer, MAX_PATH)) {
            ScanShortcuts(std::wstring(buffer) + L"\\Microsoft\\Windows\\Start Menu\\Programs",
                          apps, 0);
        }
    }
    // A Store application of the same name as a shortcut is left out, not
    // left to the de-duplication below, which keeps whichever sorts first:
    // the shortcut is what this list offered before, and what a launcher in
    // the Mac's Dock may already be holding.
    std::set<std::wstring> shortcut_names;
    for (const AppEntry& app : apps) {
        shortcut_names.insert(FoldCase(ToWide(app.name)));
    }
    std::vector<AppEntry> packaged;
    ScanPackagedApps(packaged);
    for (AppEntry& app : packaged) {
        if (!shortcut_names.count(FoldCase(ToWide(app.name)))) {
            apps.push_back(std::move(app));
        }
    }
    solstream::SortAndKeepOneOfEach(apps);
    return apps;
}

/// What an application on the list starts. A shortcut is read, not resolved:
/// resolving looks for a target that has moved, on the network if it was there,
/// and can put a dialog up. Needs COM on this thread.
solstream::StartedProgram StartedBy(const AppEntry& app) {
    if (IsAppsFolderPath(app.path)) {
        return {app.path.substr(wcslen(kAppsFolderPrefix)), false};
    }
    if (app.path.size() <= 4 || _wcsicmp(app.path.c_str() + app.path.size() - 4, L".lnk") != 0) {
        return {};
    }
    // Kept from one walk to the next, each until its shortcut is written
    // again: there are a few hundred, and the list is made every ten seconds
    // while the Mac's picker is up. No lock: see AdvertisedApps.
    struct Read {
        FILETIME written;
        solstream::StartedProgram started;
    };
    static std::map<std::wstring, Read> read;
    const auto known = read.find(app.path);
    if (known != read.end() && CompareFileTime(&known->second.written, &app.written) == 0) {
        return known->second.started;
    }
    solstream::StartedProgram started;
    IShellLinkW* link = nullptr;
    IPersistFile* file = nullptr;
    const bool loaded =
        SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                   IID_IShellLinkW, (void**) &link))
        && SUCCEEDED(link->QueryInterface(IID_IPersistFile, (void**) &file))
        && SUCCEEDED(file->Load(app.path.c_str(), STGM_READ));
    if (loaded) {
        wchar_t raw[1024] = {}, target[1024] = {}, arguments[INFOTIPSIZE] = {};
        if (link->GetPath(raw, 1024, nullptr, SLGP_RAWPATH) == S_OK) {
            const DWORD length = ExpandEnvironmentStringsW(raw, target, 1024);
            if (length > 4 && length <= 1024 && _wcsicmp(target + length - 5, L".exe") == 0) {
                started.program = target;
            }
        }
        started.arguments = FAILED(link->GetArguments(arguments, INFOTIPSIZE)) || *arguments;
    }
    if (file) {
        file->Release();
    }
    if (link) {
        link->Release();
    }
    // Not one that couldn't be opened just now: an installer or a virus scan
    // has it, and the next walk may read it.
    if (loaded) {
        read[app.path] = Read{app.written, started};
    }
    return started;
}

/// The applications on the list by what they start, for telling whose an open
/// window is: OwnedPrograms' keys, and each application's path on the list.
std::map<std::wstring, std::wstring> AppsByProgram(const std::vector<AppEntry>& apps) {
    const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    std::vector<solstream::StartedProgram> started;
    started.reserve(apps.size());
    for (const AppEntry& app : apps) {
        started.push_back(StartedBy(app));
    }
    if (SUCCEEDED(com)) {
        CoUninitialize();
    }
    const std::vector<std::wstring> owned = solstream::OwnedPrograms(started);
    std::map<std::wstring, std::wstring> by_program;
    for (size_t i = 0; i < apps.size(); ++i) {
        if (!owned[i].empty()) {
            by_program[owned[i]] = apps[i].path;
        }
    }
    return by_program;
}

/// Is this one of the applications the agent itself advertised?
///
/// `launch` used to run whatever path arrived on the wire, which made the agent
/// socket a remote code execution primitive: one line of JSON naming
/// `\\attacker\share\payload.exe` ran it as the logged-in user, and `icon` would
/// happily reach the same UNC path and hand over a set of NTLM credentials on
/// the way. Checking against the list the agent just produced costs one
/// directory walk and removes the primitive rather than narrowing it — there is
/// no path a client can name that the user could not have clicked in their own
/// Start Menu.
///
/// Deliberately an exact match against paths this process constructed, not a
/// prefix or extension test. There is no traversal to reason about, no
/// canonicalisation to get subtly wrong, and no argument about what `..` means
/// halfway through a UNC path.
///
/// Cached, because membership is asked once per icon, and the list itself is
/// asked for every time the Mac redraws its picker -- which a window opening or
/// closing anywhere on the PC makes it do. Each walk of two Start Menu trees to
/// depth 4 is disk I/O on the agent's single command thread, with every other
/// command queued behind it. Ten seconds stale is fresh enough for "what is
/// installed".
///
/// No lock: commands are served one at a time, on one thread.
std::vector<AppEntry> g_advertised_apps;
std::set<std::wstring> g_advertised_paths;
std::map<std::wstring, std::wstring> g_apps_by_program;
ULONGLONG g_advertised_at = 0;
constexpr ULONGLONG kAdvertisedTtlMs = 10000;

/// The application list, walked again only when the cached one is stale.
const std::vector<AppEntry>& AdvertisedApps() {
    const ULONGLONG now = GetTickCount64();
    if (g_advertised_at == 0 || now - g_advertised_at > kAdvertisedTtlMs) {
        g_advertised_apps = EnumerateApps();
        g_advertised_paths.clear();
        for (const AppEntry& app : g_advertised_apps) {
            g_advertised_paths.insert(FoldCase(app.path));
        }
        g_apps_by_program = AppsByProgram(g_advertised_apps);
        g_advertised_at = now;
    }
    return g_advertised_apps;
}

bool IsAdvertisedApp(const std::wstring& path) {
    // Asked once per icon -- a picker of a few hundred rows -- and the walk
    // now includes the shell's Apps folder, which is slower than the two
    // Start Menu trees. A path the list already held was advertised, so it
    // is answered from the list as it is; only one not in it walks again, in
    // case it was installed since.
    const std::wstring folded = FoldCase(path);
    if (g_advertised_at != 0 && g_advertised_paths.count(folded) != 0) {
        return true;
    }
    AdvertisedApps();
    return g_advertised_paths.count(folded) != 0;
}

/// The program a process runs, its whole path; empty when Windows will not say.
std::wstring ProgramPath(HANDLE process) {
    wchar_t path[1024] = {};
    DWORD length = 1024;
    return QueryFullProcessImageNameW(process, 0, path, &length) ? path : std::wstring();
}

/// A Store application's process's AppUserModelID; empty for any other.
std::wstring PackagedAppId(HANDLE process) {
    // By name: Windows 8 has it, and the cross build's import library may not.
    using Ask = LONG(WINAPI*)(HANDLE, UINT32*, PWSTR);
    static const Ask ask = reinterpret_cast<Ask>(reinterpret_cast<void*>(
        GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "GetApplicationUserModelId")));
    wchar_t id[256] = {};
    UINT32 length = 256;
    return ask && ask(process, &length, id) == ERROR_SUCCESS ? id : std::wstring();
}

/// The application on the list whose window a process's is, as `apps` names
/// it, or empty when that can't be said for sure. By the program and not by
/// the title: a player's title is the song, an editor's the document, and
/// neither names the application.
///
/// From the list as it was last made, however long ago: `windows` is asked
/// for at every change on the PC, and what is installed changes far less. Not
/// made for this either: the first walk can take longer than the Mac waits for
/// `windows`, and it asks for `apps`, which it waits longer for, right after.
std::wstring AppOfProcess(DWORD pid) {
    if (g_apps_by_program.empty()) {
        return {};
    }
    HANDLE process = pid ? OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) : nullptr;
    if (!process) {
        return {};
    }
    const std::wstring program = ProgramPath(process);
    const std::wstring id = PackagedAppId(process);
    CloseHandle(process);
    if (program.empty() || solstream::IsSharedProgram(program)) {
        return {};
    }
    for (const std::wstring& key : {FoldCase(id), FoldCase(program)}) {
        const auto app = key.empty() ? g_apps_by_program.end() : g_apps_by_program.find(key);
        if (app != g_apps_by_program.end()) {
            return app->second;
        }
    }
    return {};
}

/// Whether a window is a game launcher's own -- Steam's library, its
/// "Launching…" -- and not the game a link to it was opened for.
bool IsLaunchersWindow(DWORD pid) {
    HANDLE process = pid ? OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) : nullptr;
    if (!process) {
        return false;
    }
    const std::wstring program = ProgramPath(process);
    CloseHandle(process);
    return solstream::IsGameLauncher(program);
}

/// Start an application and return the window it opens.
///
/// Matching on the launched process id alone is not enough: plenty of shortcuts
/// run a stub that spawns the real process, so the window that appears belongs to
/// a different pid. So take a snapshot first and watch for a window that was not
/// there before, preferring a pid match while there is still time to wait for one.
/// The user windows open right now, with their owning process: what the launch
/// wait compares against, without the titles, classes and occlusion pass that
/// EnumerateWindows computes for the picker.
struct OpenWindow {
    HWND handle;
    DWORD pid;
};

std::vector<OpenWindow> OpenUserWindows() {
    std::vector<OpenWindow> found;
    EnumWindows([](HWND window, LPARAM param) -> BOOL {
        if (IsUserWindow(window)) {
            DWORD pid = 0;
            GetWindowThreadProcessId(window, &pid);
            reinterpret_cast<std::vector<OpenWindow>*>(param)->push_back({window, pid});
        }
        return TRUE;
    }, reinterpret_cast<LPARAM>(&found));
    return found;
}

/// Why a launch produced no window, when the reason is worth telling the Mac.
enum class LaunchTrouble {
    None,
    /// Still waiting on an administrator prompt on the PC's secure desktop,
    /// which is not streamed and which nobody at the Mac can answer.
    NeedsApproval,
    /// The administrator prompt was answered No.
    Declined,
    /// What it points at is gone: an app uninstalled or moved since the
    /// Start Menu was read, or a shortcut whose target was deleted.
    Missing,
    /// Windows would not start it, for a reason that means nothing started:
    /// no program for a link, access denied, not a program at all.
    Refused,
};

struct HandleCloser {
    void operator()(HANDLE handle) const { CloseHandle(handle); }
};
using ProcessHandle = std::unique_ptr<void, HandleCloser>;

/// ShellExecuteEx, on a thread of its own, given `wait_ms` to return.
///
/// It does not return while Windows asks for an administrator's approval -- a
/// shortcut set to run as administrator, or a program whose manifest needs it,
/// which game launchers often have. That prompt is on the secure desktop, so
/// the Mac neither sees it nor can answer it, and the command thread was held
/// until somebody at the PC did: the Mac gave up after its timeout and dropped
/// the connection, with the prompt still waiting on the PC. Now the command
/// thread answers after `wait_ms`, and the call finishes on its own thread
/// whenever the prompt is answered.
///
/// The launch left waiting is remembered. Asked again for the same
/// application while its prompt is still up, the answer is the same and at
/// once: each further ShellExecuteEx used to hold the channel another ten
/// seconds and put another prompt behind the first, for whoever went to the PC
/// to answer one by one, each starting another copy.
struct BoundedLaunch {
    std::mutex lock;
    std::condition_variable done_cv;
    bool done = false;
    bool abandoned = false;
    BOOL executed = FALSE;
    DWORD error = 0;
    /// What was started; null when Windows handed it to a program running.
    ProcessHandle process;
};
/// The launch last left waiting on a prompt, what it was of, and since when.
/// Locked: a Mac taking a session over is served on a new thread while the
/// old one may still be inside a launch.
std::mutex g_waiting_launch_cs;
std::shared_ptr<BoundedLaunch> g_waiting_launch;  // guarded by g_waiting_launch_cs
std::wstring g_waiting_launch_path;               // guarded by g_waiting_launch_cs
ULONGLONG g_waiting_launch_since = 0;             // guarded by g_waiting_launch_cs

bool ShellExecuteBounded(const std::wstring& path, DWORD wait_ms, ProcessHandle& launched,
                         LaunchTrouble& trouble) {
    using State = BoundedLaunch;
    const std::wstring folded = FoldCase(path);
    {
        std::lock_guard<std::mutex> waiting(g_waiting_launch_cs);
        if (g_waiting_launch) {
            bool finished = false;
            {
                std::lock_guard<std::mutex> its(g_waiting_launch->lock);
                finished = g_waiting_launch->done;
            }
            const ULONGLONG waited = GetTickCount64() - g_waiting_launch_since;
            if (solstream::LaunchStillWaiting(true, g_waiting_launch_path == folded, finished,
                                              waited)) {
                Log("[agent] that launch is still waiting on an administrator prompt on "
                    "the PC; not asking again");
                trouble = LaunchTrouble::NeedsApproval;
                return false;
            }
            if (finished || waited >= solstream::kWaitingLaunchRememberedMs) {
                g_waiting_launch.reset();
            }
        }
    }
    auto state = std::make_shared<State>();
    std::thread([path, state] {
        SHELLEXECUTEINFOW request{};
        request.cbSize = sizeof(request);
        // NOASYNC: this thread ends as soon as the call returns, and Windows
        // says a hand-off to another program -- a steam:// link's -- may be
        // dropped otherwise. The thread is only here to block.
        request.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC;
        request.lpVerb = L"open";
        request.lpFile = path.c_str();
        request.nShow = SW_SHOWNORMAL;
        // ShellExecuteEx may hand a shortcut to a shell extension, which is
        // COM, and Windows documents it as needing COM initialised on the
        // calling thread.
        const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED
                                                    | COINIT_DISABLE_OLE1DDE);
        const BOOL executed = ShellExecuteExW(&request);
        const DWORD error = GetLastError();
        if (SUCCEEDED(com)) {
            CoUninitialize();
        }
        std::lock_guard<std::mutex> guard(state->lock);
        if (state->abandoned) {
            Log("[agent] a launch left waiting on an administrator prompt %s",
                executed ? "was approved" : "did not go ahead");
        }
        state->executed = executed;
        state->error = error;
        state->process.reset(request.hProcess);
        state->done = true;
        state->done_cv.notify_one();
    }).detach();

    std::unique_lock<std::mutex> guard(state->lock);
    if (!state->done_cv.wait_for(guard, std::chrono::milliseconds(wait_ms),
                                 [&state] { return state->done; })) {
        state->abandoned = true;
        guard.unlock();
        {
            std::lock_guard<std::mutex> waiting(g_waiting_launch_cs);
            g_waiting_launch = state;
            g_waiting_launch_path = folded;
            g_waiting_launch_since = GetTickCount64();
        }
        Log("[agent] the launch is waiting on an administrator prompt on the PC");
        trouble = LaunchTrouble::NeedsApproval;
        return false;
    }
    if (!state->executed) {
        Log("[agent] ShellExecuteEx failed: %lu", state->error);
        if (state->error == ERROR_CANCELLED) {
            trouble = LaunchTrouble::Declined;
        } else if (state->error == ERROR_FILE_NOT_FOUND || state->error == ERROR_PATH_NOT_FOUND) {
            trouble = LaunchTrouble::Missing;
        } else if (state->error == ERROR_NO_ASSOCIATION || state->error == ERROR_ACCESS_DENIED
                   || state->error == ERROR_BAD_EXE_FORMAT || state->error == ERROR_DIRECTORY
                   || state->error == ERROR_ELEVATION_REQUIRED
                   || state->error == ERROR_BAD_NETPATH) {
            // Only errors that mean nothing started. A DDE handler, or a Store
            // app's activation, can report a failure while the app comes up
            // anyway, and the Mac then looks for its window as before.
            trouble = LaunchTrouble::Refused;
        }
        return false;
    }
    launched = std::move(state->process);
    return true;
}

bool HeldWindow(HWND window, bool* any);

/// The window an application on the list has open, one that isn't streamed
/// yet if there is one; null when it has none, or that can't be said for sure.
HWND WindowOfApp(const std::wstring& path) {
    const std::wstring asked_for = FoldCase(path);
    HWND held = nullptr;
    for (const OpenWindow& window : OpenUserWindows()) {
        if (FoldCase(AppOfProcess(window.pid)) != asked_for) {
            continue;
        }
        if (!HeldWindow(window.handle, nullptr)) {
            return window.handle;
        }
        if (!held) {
            held = window.handle;
        }
    }
    return held;
}

uint64_t LaunchAndWaitForWindow(const std::wstring& path, DWORD timeout_ms,
                                LaunchTrouble& trouble) {
    std::set<HWND> before;
    for (const OpenWindow& window : OpenUserWindows()) {
        before.insert(window.handle);
    }
    const HWND foreground_before = GetForegroundWindow();
    const ULONGLONG asked_at = GetTickCount64();

    // Ten seconds: an ordinary launch returns from ShellExecuteEx in well under
    // one, and a prompt nobody is there to answer waits for ever.
    //
    // The process is held on to, and not opened again by its id: Windows may
    // refuse that for one running as administrator, whose end then went unseen.
    ProcessHandle launched;
    if (!ShellExecuteBounded(path, std::min<DWORD>(timeout_ms, 10000), launched, trouble)) {
        return 0;
    }
    const DWORD launched_pid = launched ? GetProcessId(launched.get()) : 0;

    // From the request, not from here: the launch above can take seconds, and
    // the Mac allows timeout_ms and a few seconds more for the whole answer.
    const ULONGLONG start = GetTickCount64();
    const ULONGLONG deadline = asked_at + timeout_ms;
    HWND fallback = nullptr;
    ULONGLONG fallback_seen = 0;
    // A game's link goes to its launcher, whose window is not the game's: it
    // was answered with after three seconds, and the game opened with nobody
    // attached to it. Kept for the end of the wait, when it may be asking for
    // something: a sign-in, an update.
    const bool through_launcher =
        path.size() > 4 && _wcsicmp(path.c_str() + path.size() - 4, L".url") == 0;
    HWND launcher = nullptr;
    while (GetTickCount64() < deadline) {
        Sleep(250);
        // The first new window may be a splash screen or an updater's, closed
        // again before it is answered with: its id then named a window that
        // was gone, and the Mac was told nothing had opened while the
        // application's real window stood there. Forgotten once it has gone,
        // for the next new window to take its place. The wait still counts
        // from the first one seen.
        if (fallback && !(IsWindow(fallback) && IsUserWindow(fallback))) {
            fallback = nullptr;
        }
        for (const OpenWindow& window : OpenUserWindows()) {
            if (before.count(window.handle)) {
                continue;
            }
            if (through_launcher && IsLaunchersWindow(window.pid)) {
                launcher = window.handle;
                continue;
            }
            if (launched_pid && window.pid == launched_pid) {
                return IdFromWindow(window.handle);
            }
            if (!fallback) {
                fallback = window.handle;
                if (fallback_seen == 0) {
                    fallback_seen = GetTickCount64();
                }
            }
        }
        // Give the exact match a moment to show up, then take what we have
        // rather than sitting out the whole timeout for a stub launcher.
        if (fallback && GetTickCount64() - fallback_seen
                            > solstream::LaunchSettleMs(IsAppsFolderPath(path), launched_pid,
                                                        GetWindowLongPtrW(fallback, GWL_STYLE))) {
            return IdFromWindow(fallback);
        }

        // No new window may be the correct outcome rather than a failure: an
        // application that is already running usually reuses its window —
        // Explorer opens a tab in the existing one, and single-instance
        // applications just raise theirs. Starting an application does always
        // bring its window forward, so a foreground window that changed is very
        // probably the one the user asked for. Waited on for a few seconds so a
        // genuinely new window still wins if one is on its way.
        if (!fallback && GetTickCount64() - start > 4000) {
            const HWND foreground = GetForegroundWindow();
            DWORD foreground_pid = 0;
            if (foreground) {
                GetWindowThreadProcessId(foreground, &foreground_pid);
            }
            // Unless the Mac's own click explains it. The other stream
            // windows stay usable during a launch, and a click into one
            // brings it to the front on the PC: a slow start was answered
            // with that window, and the application that was asked for
            // opened a moment later with nobody attached to it. Waited on
            // further instead.
            if (through_launcher && IsLaunchersWindow(foreground_pid)) {
                if (foreground != foreground_before && IsUserWindow(foreground)) {
                    launcher = foreground;
                }
            } else if (foreground && foreground != foreground_before && IsUserWindow(foreground)
                && !solstream::ForegroundIsMacsOwnDoing(HeldWindow(foreground, nullptr),
                                                        solstream::g_mac_press_at.load(),
                                                        asked_at)) {
                Log("[agent] no new window; taking the newly focused one instead");
                return IdFromWindow(foreground);
            }
            // Or nothing changed at all, because it was open and in front
            // already: the application last streamed usually still is. The
            // wait then ran to its end and found nothing. Only once what was
            // started has ended, though, having handed over to the copy that
            // runs: one still going may be slow to show a window of its own,
            // as a second Blender is, and it was answered for with the first.
            const bool running =
                launched && WaitForSingleObject(launched.get(), 0) == WAIT_TIMEOUT;
            if (HWND open = running ? nullptr : WindowOfApp(path)) {
                Log("[agent] no new window; taking the one it has open already");
                return IdFromWindow(open);
            }
        }
    }
    for (HWND window : {fallback, launcher, WindowOfApp(path)}) {
        if (window && IsWindow(window) && IsUserWindow(window)) {
            return IdFromWindow(window);
        }
    }
    return 0;
}

// ── Clipboard ────────────────────────────────────────────────────────────────
//
// Text only, and deliberately so. Images and files raise questions this does not
// need to answer yet — how large is too large, what happens to a 2 GB file
// dropped on a link — whereas text is what people actually copy between a Mac and
// a remote application all day.
//
// Carried on the agent channel because it is the one authenticated, encrypted
// channel to this machine; a second port for it would be a second thing to
// secure.

// The transfer and its replies are in clipboard.cpp.

// ── Icons ────────────────────────────────────────────────────────────────────
//
// Sent as raw BGRA plus dimensions rather than PNG. Neither side then needs an
// image codec: the agent stays plain Win32 with no GDI+ lifetime to get wrong,
// and the Mac builds an NSImage straight from the bytes. An icon is a few KB, so
// the size difference does not matter over a LAN.

std::string Base64Encode(const std::vector<unsigned char>& bytes) {
    if (bytes.empty()) {
        return {};
    }
    DWORD needed = 0;
    if (!CryptBinaryToStringA(bytes.data(), (DWORD) bytes.size(),
                              CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF, nullptr, &needed)) {
        return {};
    }
    std::string out(needed, '\0');
    if (!CryptBinaryToStringA(bytes.data(), (DWORD) bytes.size(),
                              CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF, out.data(), &needed)) {
        return {};
    }
    out.resize(strlen(out.c_str()));
    return out;
}

using solstream::kIconSize;
using solstream::kLargeIconSize;
using solstream::ShellImageListIcon;

/// A window's own icon, asked for politely then taken from the class.
HICON WindowIcon(HWND window) {
    // WM_GETICON with a timeout: a hung application must not hang the agent.
    DWORD_PTR result = 0;
    for (WPARAM which : {static_cast<WPARAM>(ICON_BIG), static_cast<WPARAM>(ICON_SMALL2),
                         static_cast<WPARAM>(ICON_SMALL)}) {
        if (SendMessageTimeoutW(window, WM_GETICON, which, 0,
                                SMTO_ABORTIFHUNG | SMTO_BLOCK, 200, &result)
            && result) {
            return reinterpret_cast<HICON>(result);
        }
    }
    if (HICON fromClass = reinterpret_cast<HICON>(GetClassLongPtrW(window, GCLP_HICON))) {
        return fromClass;
    }
    return reinterpret_cast<HICON>(GetClassLongPtrW(window, GCLP_HICONSM));
}

/// The reply for an icon already drawn, `size` pixels square; empty says there
/// is none.
std::string IconReply(const std::string& id, const std::vector<unsigned char>& bgra, int size) {
    if (bgra.empty()) {
        return "{\"type\":\"icon\",\"ok\":false,\"id\":\"" + JsonEscape(id) + "\"}";
    }
    return "{\"type\":\"icon\",\"ok\":true,\"id\":\"" + JsonEscape(id) + "\",\"w\":"
         + std::to_string(size) + ",\"h\":" + std::to_string(size)
         + ",\"bgra\":\"" + Base64Encode(bgra) + "\"}";
}

std::string IconJson(const std::string& id, HICON icon, bool destroy, int size = kIconSize) {
    std::vector<unsigned char> bgra;
    if (icon && !solstream::IconToBgra(icon, size, bgra)) {
        bgra.clear();
    }
    if (destroy && icon) {
        DestroyIcon(icon);
    }
    return IconReply(id, bgra, size);
}

// ── Authentication ───────────────────────────────────────────────────────────
//
// This socket can enumerate and move every window on the machine and launch
// arbitrary applications. Binding a single trusted address limits who can reach
// it, which is worth doing, but reachability is not authentication: anything else
// on that network still gets in. So a client must present a shared token before
// any command is accepted.
//
// The token is generated on first run and kept in the user's own profile,
// encrypted for that account with DPAPI (token_store.h): the host can still
// show it in its window, for the person at the machine to give to their Mac,
// and nothing running as anybody else -- nor a copy of the disk -- can read it.
//
// The token itself never crosses the wire: the client proves it holds it with
// an HMAC over a per-connection challenge, and the same exchange agrees the
// forward-secret keys the channel is encrypted with from then on. The
// cryptography is in agent_crypto.cpp; docs/architecture.md has the whole
// handshake.

std::string g_token;
bool g_require_auth = true;
/// Bumped and persisted on every media session. It is in the key-schedule
/// transcript so that two sessions cannot derive the same keys even on a machine
/// whose RNG is repeating itself after an image restore -- the one failure that
/// would otherwise be silent and total. Persisted beside the token, because an
/// image restore restarts the process too: a counter kept only in memory would
/// start from zero again, with the same RNG stream, and repeat the keys.
unsigned long long g_media_count = 0;

std::string LoadOrCreateToken(bool may_replace) {
    const std::wstring path = LocalDataPath(L"agent.token");
    const size_t slash = path.find_last_of(L'\\');
    return solstream::LoadOrCreateToken(slash == std::wstring::npos ? std::wstring()
                                                                    : path.substr(0, slash),
                                        may_replace);
}

/// The counter as it stood when this machine last opened a media session.
///
/// A missing or unreadable file reads as zero, which is where an agent that has
/// never streamed starts anyway. That is the honest answer rather than a safe
/// one -- if the file cannot be read the counter repeats, exactly as it did
/// before this existed -- but it is not a reason to refuse to stream.
unsigned long long LoadMediaCount() {
    const std::wstring path = LocalDataPath(L"media.count");
    if (path.empty()) {
        return 0;
    }
    std::string text;
    if (!solstream::ReadSmallFile(path, 31, text) || text.empty()) {
        return 0;
    }
    return std::strtoull(text.c_str(), nullptr, 10);
}

/// Written before the keys derived from it are used, not after: a crash between
/// deriving and writing must leave the counter ahead of what was used, never
/// behind it. Ahead costs a skipped number; behind hands the next session the
/// same transcript.
void SaveMediaCount(unsigned long long count) {
    const std::wstring path = LocalDataPath(L"media.count");
    if (path.empty()) {
        return;
    }
    solstream::WriteWholeFile(path, std::to_string(count));
}

// ── Geometry lock ────────────────────────────────────────────────────────────
//
// The Mac crops a FIXED rectangle out of the shared canvas, so a window resized
// on the host stops lining up with it and the stream shows desktop where the
// application used to be. Size has to be driven from the macOS window — the thing
// the user is actually looking at — and only from there.
//
// Two layers, because one is not enough. Removing WS_THICKFRAME and
// WS_MAXIMIZEBOX takes away the resize border and the maximise affordance, which
// closes the ordinary routes. That alone does not hold: an application drawing its
// own caption can still ask to be maximised, plenty do their own WM_NCHITTEST, and
// some resize themselves when their content changes. So a watcher also puts the
// window back whenever it moves or resizes anyway.

constexpr int kMaxLocks = 8;

// ── The push channel ─────────────────────────────────────────────────────────
//
// Two things the host has to volunteer rather than wait to be asked about: the
// cursor changing shape, and a streamed window being closed. Both go to the one
// authenticated client on the same socket the commands arrive on, and both must
// stay silent until that client has proved who it is — the display list is
// withheld for the same reason, and a notice that leaked the host's UI state to
// anyone who can open a socket would quietly undo it.

SOCKET g_push_client = INVALID_SOCKET;
volatile LONG g_push_authorised = 0;
/// The pushes beyond the original set that the signed-in Mac understands:
/// see PushFeaturesFrom. Zero for a Mac that never said.
volatile LONG g_push_features = 0;
/// Serialises writes to the client socket. Three threads send on it — the one
/// serving commands, the cursor watcher and the window watcher — and a line
/// interleaved with another is a line neither end can parse.
CRITICAL_SECTION g_send_cs;
bool SendLine(SOCKET client, const std::string& text);

#ifdef SOLSTREAM_MEDIA
/// The agent channel's own encryption, keyed by what auth v2 already agreed.
/// Guarded by g_send_cs on the way out; the receive side is single-threaded.
solstream::media::Channel g_channel;
/// Derived while answering the auth request, promoted once that answer -- the
/// last message that crosses in the clear -- has actually gone out.
solstream::media::Channel g_pending_channel;
/// WHICH SOCKET THOSE KEYS BELONG TO. The channel is a global and the sockets
/// are not, and that difference cost a paired Mac its session: a SECOND Mac
/// knocking while one was connected was refused with a `busy` line, and
/// SendLine sealed that line with the FIRST Mac's keys before writing it down
/// the second Mac's socket. The record the first Mac was owed never arrived,
/// its counter was one behind from then on, and the next real message failed
/// its tag -- so an unrelated third party could end a working session just by
/// connecting. The second Mac could not read the refusal either, since it was
/// encrypted to keys it had never seen. Binding the keys to their socket makes
/// both impossible: anything addressed elsewhere goes out in the clear, which
/// is what a client that has negotiated nothing is expecting to read.
SOCKET g_channel_socket = INVALID_SOCKET;

/// Forget the channel's keys, and which socket they were for, under the send
/// lock SendLine reads them under.
void ResetChannel() {
    EnterCriticalSection(&g_send_cs);
    g_channel.Reset();
    g_pending_channel.Reset();
    g_channel_socket = INVALID_SOCKET;
    LeaveCriticalSection(&g_send_cs);
}

/// This PC's IPv4 address that the Mac's sealed channel came in on, in
/// network order, or 0 when there is none to say: no channel yet, or one over
/// IPv6, which the media socket does not speak.
uint32_t ChannelLocalIPv4() {
    EnterCriticalSection(&g_send_cs);
    const SOCKET channel = g_channel_socket;
    sockaddr_storage local{};
    int length = sizeof(local);
    const bool named = channel != INVALID_SOCKET
        && getsockname(channel, (sockaddr*) &local, &length) == 0;
    LeaveCriticalSection(&g_send_cs);
    if (!named) {
        return 0;
    }
    uint32_t v4 = 0;
    if (local.ss_family == AF_INET) {
        v4 = ((const sockaddr_in&) local).sin_addr.s_addr;
    }
    if (local.ss_family == AF_INET6) {
        // An IPv4 Mac on a dual-stack socket arrives as ::ffff:a.b.c.d.
        const in6_addr& address = ((const sockaddr_in6&) local).sin6_addr;
        if (IN6_IS_ADDR_V4MAPPED(&address)) {
            std::memcpy(&v4, address.s6_addr + 12, sizeof(v4));
        }
    }
    // Not loopback: a TCP-only forward from the network to an agent on
    // 127.0.0.1 brings the channel in there while the stream arrives on the
    // network's address, and a loopback client is served by every address
    // just as well.
    if ((ntohl(v4) >> 24) == 127) {
        return 0;
    }
    return v4;
}
#endif

/// Which cursor watcher is the current one.
///
/// A shared stop flag was not enough, and is gone. StopCursorWatcher waits two
/// seconds for the thread to leave, and the thread can be inside SendLine for
/// far longer than that -- SO_SNDTIMEO on this socket is thirty seconds, so a client whose
/// receive window has filled up holds it there. When the wait timed out the
/// handle was closed and the thread abandoned, and the NEXT client's
/// StartCursorWatcher then cleared the stop flag out from under it: the
/// abandoned thread carried on for ever, pushing cursor shapes down the new
/// client's socket beside the new watcher's own. Each thread now keeps the
/// generation it was started with and exits when it is no longer the current
/// one, which no later Start can undo.
volatile LONG g_cursor_generation = 0;

/// Send one line to the authenticated client, if there is one, and say
/// whether a send failed -- which means the client has gone; the serving
/// thread notices that on its own recv.
///
/// Silent until that client has proved who it is. The socket is read and
/// written to under the send lock, which the client's departure also takes
/// before clearing it: released between the two, the socket could be closed
/// and its value reissued to the next connection, and the line would land
/// there. A CRITICAL_SECTION is recursive, so SendLine taking it again is fine.
///
/// `generation` is the cursor watcher's own, or 0 for any other push. Checked
/// inside the lock as well: a watcher that waited there past
/// StopCursorWatcher's timeout belongs to nobody.
///
/// `feature`, when given, is a push only some Macs understand (see
/// PushFeaturesFrom): sent only to a Mac that listed it, checked under the
/// same lock as the socket so it is that Mac's list, and false to one that
/// didn't, as to nobody at all.
bool PushLine(const std::string& line, LONG generation = 0, long feature = 0) {
    if (InterlockedCompareExchange(&g_push_authorised, 0, 0) == 0) {
        return feature == 0;
    }
    bool sent = true;
    EnterCriticalSection(&g_send_cs);
    const SOCKET client = g_push_client;
    // Again, under the lock that a new session's socket is published under:
    // read before it, a push queued behind a long send could go to the next
    // client before that one had proved anything, and in the clear.
    if (InterlockedCompareExchange(&g_push_authorised, 0, 0) == 0) {
        sent = feature == 0;
    } else if (feature != 0
               && (InterlockedCompareExchange(&g_push_features, 0, 0) & feature) == 0) {
        sent = false;
    } else if (client != INVALID_SOCKET
               && (generation == 0
                   || InterlockedCompareExchange(&g_cursor_generation, 0, 0) == generation)) {
        sent = SendLine(client, line);
    } else if (feature != 0) {
        sent = false;
    }
    LeaveCriticalSection(&g_send_cs);
    return sent;
}

/// A push only some Macs understand; see PushLine's `feature`.
bool PushFeature(long feature, const std::string& line) {
    return PushLine(line, 0, feature);
}

/// The frame bits a geometry lock takes away, and the only style bits the agent
/// ever writes. Everything else in the style word belongs to the application --
/// WS_MAXIMIZE, WS_DISABLED while it shows a modal dialog, WS_CAPTION when it
/// goes full screen -- and changes under us during a session, so a lock and its
/// release toggle these two against the style as it is NOW. Writing back a
/// whole word saved earlier put a stale WS_MAXIMIZE on a window that had just
/// been restored, and a stale WS_DISABLED on one whose dialog had since closed.
constexpr LONG_PTR kLockedStyleBits = WS_THICKFRAME | WS_MAXIMIZEBOX;

struct WindowLock {
    HWND window = nullptr;
    RECT desired{};           // client area, in virtual-desktop coordinates
    /// A `place` is moving the window: the watcher leaves it alone until it
    /// is done, rather than moving it from a second thread at the same time.
    bool placing = false;
    /// The last `place` was not carried out, the application not answering:
    /// `desired` is where the Mac wants the window, not where it is.
    bool place_owed = false;
    /// Which of kLockedStyleBits the lock removed, and so owes back.
    LONG_PTR removed_style = 0;
    /// Who owned this window when the agent first touched it.
    ///
    /// Windows recycles window handles, so `IsWindow` on a handle whose window
    /// has been destroyed can come back true — pointing at something else
    /// entirely. Without this the watcher would go on enforcing a geometry,
    /// a topmost band and a stripped frame on an unrelated application, and the
    /// Mac would go on showing whatever now occupies those pixels rather than
    /// noticing that the thing it was streaming is gone.
    DWORD pid = 0;
    /// When that process started, so a record of this slot written to disk
    /// names it and no later process given the same pid. 0 when unknown.
    uint64_t process_created = 0;
    // How the window looked before the agent touched it. Everything the agent
    // changes has to be recorded, because the client that changed it may never
    // come back to change it again: a Mac that loses its network leaves the
    // window exactly as it was mid-session.
    WINDOWPLACEMENT saved_placement{};
    bool saved_topmost = false;
    bool geometry_locked = false;  // the watcher holds this one in place
    /// Whether the application has gone full screen; see full_screen.h.
    solstream::FullScreenWatch full_screen;
    /// Whether it changes its size itself; see own_size.h.
    solstream::OwnSizeWatch own_size;
    bool active = false;           // the agent owes this window a restore
    /// Bumped on every claim, so the watcher can tell that the slot it read a
    /// moment ago is still the same tenancy.
    ///
    /// The watcher copies `window` and `desired` under the lock and then lets it
    /// go before doing the slow part -- ShowWindow and SetWindowPos wait on
    /// another process's message pump. A release landing in that gap would
    /// leave it holding coordinates on the capture display for a window that
    /// has just been put back on a real monitor, and it would drag it straight
    /// back to a display nobody can see.
    uint64_t generation = 0;
};

CRITICAL_SECTION g_lock_cs;
WindowLock g_locks[kMaxLocks];
/// Windows let go of in full screen, and the frame bits each loses again as it
/// comes out; see GiveBackFrames. Not written down: a host stopped before then
/// leaves the window without them until its application is started again.
/// Guarded by g_lock_cs.
struct FrameOwed {
    HWND window = nullptr;
    DWORD pid = 0;
    LONG_PTR bits = 0;
};
std::vector<FrameOwed> g_frames_owed;
/// Windows let go of minimised, and the place each was given; see
/// SettleMinimised. Not written down either: a host stopped before then leaves
/// the window the size it comes up. Guarded by g_lock_cs.
struct PlaceOwed {
    HWND window = nullptr;
    DWORD pid = 0;
    WINDOWPLACEMENT placement{};
    /// The scaling of the monitor it belongs on, as it was then.
    UINT dpi = 0;
};
std::vector<PlaceOwed> g_places_owed;
/// Serialises writing down what is owed; see RecordOwedWindows.
CRITICAL_SECTION g_owed_cs;
/// Windows owed a restore outside the active slots: left by a stopped host or
/// a failed cleanup, or still being restored. Written down with the slots so a
/// skipped or failed restore does not lose the debt. Guarded by g_lock_cs.
std::vector<solstream::OwedWindow> g_left_behind;
/// Windows an older cleanup is still touching. Claims wait until that cleanup
/// finishes, so it cannot move a window belonging to a new session. Same lock.
std::vector<uint64_t> g_restoring_windows;
/// The next try at what g_left_behind still owes (GetTickCount64, 0 for none),
/// and how many tries since the debt last grew; see ScheduleOwedRetry. Same lock.
ULONGLONG g_owed_retry_at = 0;
int g_owed_retries = 0;
/// Releases whose windows are still being given back, from the slots' emptying
/// to the last of them, and when the newest began. Same lock.
int g_release_passes = 0;
ULONGLONG g_release_pass_at = 0;
/// A pass over g_left_behind is under way, at startup or on a retry; one at a
/// time. And when it began.
std::atomic<bool> g_owed_pass_running{false};
std::atomic<ULONGLONG> g_owed_pass_at{0};
constexpr int kClaimRestoreInProgress = -2;
uint64_t g_lock_generation = 0;   // guarded by g_lock_cs

/// The active slot holding this window, or -1. Call with `g_lock_cs` held.
int FindSlotLocked(HWND window) {
    for (int i = 0; i < kMaxLocks; ++i) {
        if (g_locks[i].active && g_locks[i].window == window) {
            return i;
        }
    }
    return -1;
}

/// Whether an active slot holds this window; and in `any`, whether any slot
/// is active at all. Takes `g_lock_cs`.
bool HeldWindow(HWND window, bool* any) {
    bool held = false;
    bool active = false;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (!g_locks[i].active) {
            continue;
        }
        active = true;
        if (g_locks[i].window == window) {
            held = true;
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    if (any) {
        *any = active;
    }
    return held;
}

/// Is this window's thread too busy to answer messages?
///
/// SetWindowPos, ShowWindow, SetWindowLongPtr and SetWindowPlacement on a window
/// belonging to another thread wait for that thread to process the request,
/// with no timeout. An application hung inside its message loop therefore hung
/// whichever agent thread touched it: the watcher, the command thread, or the
/// disconnect cleanup -- and a cleanup stuck there never released the client
/// slot, so every later Mac was turned away until the host was restarted. So
/// every cross-process window write below asks first, and the ones whose result
/// nothing measures afterwards are made asynchronous as well.
bool Unresponsive(HWND window) {
    return IsHungAppWindow(window) != FALSE;
}

/// How long a command waits for a window to answer before calls that wait on
/// its thread with no limit of their own; see AnswersWithin.
constexpr UINT kCommandAnswerMs = 2000;
/// The same for the watcher, which looks at every held window every tick.
constexpr UINT kWatcherAnswerMs = 250;

/// Whether `window` answers within `ms`. Asked before ShowWindow and
/// SetWindowPos, which wait on the window's thread for as long as it takes:
/// Windows calls a window hung only after five seconds, and an app that had
/// just stopped answering held `place` there -- and the connection's thread,
/// whose slot then never came free, so every Mac after it was turned away
/// until the host restarted. Long enough for an app busy starting up.
bool AnswersWithin(HWND window, UINT ms) {
    if (IsHungAppWindow(window) != FALSE) {
        return false;
    }
    DWORD_PTR result = 0;
    return SendMessageTimeoutW(window, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, ms, &result) != 0;
}

/// When a process started (GetProcessTimes, in 100 ns units), or 0 when it
/// cannot be opened -- it has gone, or it is protected.
uint64_t ProcessCreationTime(DWORD pid) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) {
        return 0;
    }
    FILETIME created{}, exited{}, kernel{}, user{};
    const bool ok = GetProcessTimes(process, &created, &exited, &kernel, &user) != FALSE;
    CloseHandle(process);
    return ok ? (static_cast<uint64_t>(created.dwHighDateTime) << 32) | created.dwLowDateTime
              : 0;
}

bool PlaceClientArea(HWND window, int x, int y, int width, int height,
                     RECT* out_client = nullptr, long long* out_error = nullptr,
                     UINT answer_ms = kCommandAnswerMs);
void RecordOwedWindows();

/// How wide the window's resize grab area is, in pixels, at its own DPI.
///
/// The Mac keeps the pointer this far inside the crop so a drag can never start
/// a resize on the host. Read per-window rather than assumed: the streamed
/// display runs at a different scaling from the primary one, and the grab area
/// is in physical pixels, so a constant would be right on one monitor and wrong
/// on the other.
int ResizeBorderThickness(HWND window) {
    const UINT dpi = GetDpiForWindow(window);
    if (dpi == 0) {
        return GetSystemMetrics(SM_CXSIZEFRAME) + GetSystemMetrics(SM_CXPADDEDBORDER);
    }
    return GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi)
         + GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

/// Whether the user could resize this window before SolStream touched it.
///
/// Resizable means a sizing border -- as the window had it before the lock
/// took it away. A dialog like Character Map has none: Windows lets
/// SetWindowPos make it any size, so it reports no meaningful minimum, but
/// its controls are laid out once for one size and a smaller window simply
/// cuts them off. The Mac has to hold such a window at the size it is.
bool IsResizable(HWND window) {
    if ((GetWindowLongPtrW(window, GWL_STYLE) & WS_THICKFRAME) != 0) {
        return true;
    }
    EnterCriticalSection(&g_lock_cs);
    const int slot = FindSlotLocked(window);
    const bool removed = slot >= 0 && (g_locks[slot].removed_style & WS_THICKFRAME) != 0;
    LeaveCriticalSection(&g_lock_cs);
    return removed;
}

/// The client-area sizes this window accepts, in pixels, and whether it can be
/// resized at all.
///
/// Asked of the window rather than inferred from what it does. Watching for "we
/// asked for less and got more" sounds equivalent and is not: that is also what
/// every failed placement looks like, and mistaking one for a minimum latches a
/// floor the size of the whole display, which the Mac window then cannot be
/// dragged below.
///
/// WM_GETMINMAXINFO is prefilled the way Windows prefills it, so an application
/// that ignores the message still yields the system defaults rather than zeroes.
/// Sent with a timeout because it crosses into another process, and a hung
/// application must not take the agent with it.
struct ClientLimits {
    POINT minimum{1, 1};
    /// Zero on an axis the application does not limit.
    POINT maximum{0, 0};
    /// Whether the user could resize it before SolStream touched it.
    bool resizable = true;
};

UINT MonitorDpi(HMONITOR monitor);

ClientLimits ClientSizeLimits(HWND window) {
    MINMAXINFO info{};
    info.ptMinTrackSize.x = GetSystemMetrics(SM_CXMINTRACK);
    info.ptMinTrackSize.y = GetSystemMetrics(SM_CYMINTRACK);
    info.ptMaxTrackSize.x = GetSystemMetrics(SM_CXMAXTRACK);
    info.ptMaxTrackSize.y = GetSystemMetrics(SM_CYMAXTRACK);
    DWORD_PTR unused = 0;
    SendMessageTimeoutW(window, WM_GETMINMAXINFO, 0, (LPARAM) &info,
                        SMTO_ABORTIFHUNG | SMTO_BLOCK, 250, &unused);

    // ptMinTrackSize is a whole-window minimum; the crop is the client area, so
    // take the non-client furniture back off.
    //
    // AT THE WINDOW'S OWN DPI. AdjustWindowRectEx reads metrics for the calling
    // thread's DPI context and knows nothing about which display the window is
    // on, so on a host whose primary runs at 100% and whose capture display runs
    // at 200% it measured the frame at the wrong scale. On this project's own dev
    // box the two agree -- the virtual display IS primary -- so it changes
    // nothing there, which is exactly why it was worth changing: the wrong answer
    // was invisible on the one machine it gets tested on.
    //
    // Note what this does NOT explain. Character Map reports a client-area
    // minimum HEIGHT of 1 px here, and that is the honest answer rather than a
    // miscalculation: it declares no minimum of its own, so the prefill stands at
    // SM_CYMINTRACK, which is caption-plus-border and almost exactly the furniture
    // being subtracted. A window whose only constraint is "at least as tall as my
    // own title bar" genuinely has no client-area floor. Do not "fix" that by
    // inventing one -- an earlier attempt at this substituted a floor derived from
    // the same two metrics, which is the same number by a longer route.
    const UINT dpi = GetDpiForWindow(window);
    const DWORD style = (DWORD) GetWindowLongPtrW(window, GWL_STYLE);
    const DWORD exStyle = (DWORD) GetWindowLongPtrW(window, GWL_EXSTYLE);
    RECT furniture{0, 0, 0, 0};
    if (dpi == 0 || !AdjustWindowRectExForDpi(&furniture, style, FALSE, exStyle, dpi)) {
        furniture = RECT{0, 0, 0, 0};
        AdjustWindowRectEx(&furniture, style, FALSE, exStyle);
    }
    ClientLimits limits;
    LONG furnitureW = furniture.right - furniture.left;
    LONG furnitureH = furniture.bottom - furniture.top;
    // What it has, where that can be measured. By its style alone Chrome and
    // Discord, which draw their title bar in the client area, were taken to
    // have Windows' own as well, and said to go a title bar smaller than they
    // do; one with a menu bar, not as small.
    // Not for one that Windows is scaling: its smallest size is in its own
    // pixels, as the frame worked out above is, and what is measured is not.
    RECT whole{}, client{};
    if (dpi != 0 && dpi == MonitorDpi(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST))
        && !IsIconic(window) && !IsZoomed(window) && GetWindowRect(window, &whole)
        && GetClientRect(window, &client)) {
        const SIZE measured = solstream::MeasuredFurniture(whole, client);
        if (measured.cx >= 0) {
            furnitureW = measured.cx;
            furnitureH = measured.cy;
        }
    }
    limits.minimum.x = std::max<LONG>(1, info.ptMinTrackSize.x - furnitureW);
    limits.minimum.y = std::max<LONG>(1, info.ptMinTrackSize.y - furnitureH);
    // A maximum only when the application set one: the prefill is the size of
    // the whole virtual desktop plus borders, which is "no limit", and saying
    // so as a number would cap the Mac window at an arbitrary size.
    if (info.ptMaxTrackSize.x < GetSystemMetrics(SM_CXMAXTRACK)) {
        limits.maximum.x = std::max<LONG>(limits.minimum.x, info.ptMaxTrackSize.x - furnitureW);
    }
    if (info.ptMaxTrackSize.y < GetSystemMetrics(SM_CYMAXTRACK)) {
        limits.maximum.y = std::max<LONG>(limits.minimum.y, info.ptMaxTrackSize.y - furnitureH);
    }

    limits.resizable = IsResizable(window);
    return limits;
}

/// How tall the title bar an application draws inside its own client area is,
/// in pixels; 0 when it draws none, or when that cannot be told.
///
/// A standard title bar sits above the client area, outside the Mac's crop
/// already. Chrome, Discord, Explorer and the like draw theirs inside it, so
/// their minimise, maximise and close reach the stream, and the Mac can leave
/// the strip out of the picture when the person asks it to.
///
/// Asked of the application rather than assumed: WM_NCHITTEST down a few
/// columns from the top of the client area, the way Windows itself finds out
/// where a click would drag the window or press a caption button. The strip is
/// the rows where any column answers as caption or as one of its buttons -- a
/// tab under one column, the empty strip or a button under another -- and it
/// ends at the first row where none does. A row is answered by whichever
/// column the application says is caption, so Discord's (drag in the middle,
/// its own buttons at the right, which are client) and Chrome's (tabs in the
/// middle, Windows-style buttons at the right) both measure.
///
/// Zero rather than a guess when the answer would be wrong to act on: a window
/// that is DPI-virtualised (the point would be scaled before it reached the
/// application), one that answers caption all the way down (a splash, or a
/// window draggable anywhere), one that is hung, and a strip thinner than a
/// border.
int TitleStripHeight(HWND window) {
    const RECT frame = VisibleFrame(window);
    const RECT client = ClientAreaInScreen(window);
    if (client.top - frame.top > 4) {
        return 0;
    }
    if (GetAwarenessFromDpiAwarenessContext(GetWindowDpiAwarenessContext(window))
            != DPI_AWARENESS_PER_MONITOR_AWARE || Unresponsive(window)) {
        return 0;
    }
    const UINT window_dpi = GetDpiForWindow(window);
    const int dpi = window_dpi ? (int) window_dpi : 96;
    const LONG width = client.right - client.left;
    const LONG height = client.bottom - client.top;
    if (width < MulDiv(160, dpi, 96) || height < MulDiv(80, dpi, 96)) {
        return 0;
    }
    // Under the close button, under maximise, and two across the middle.
    const LONG columns[] = {
        client.right - MulDiv(23, dpi, 96), client.right - MulDiv(69, dpi, 96),
        client.left + width / 2, client.left + width / 4,
    };
    const ULONGLONG started = GetTickCount64();
    bool gave_up = false;
    // What the application says a point is. Explorer and Windows Terminal put
    // a child window over their title strip that answers for it, while the
    // window itself says client there, so the child under the point is asked
    // as well; a child that is see-through for hit-testing defers to its parent.
    auto ask = [&](HWND target, LONG x, LONG y, LRESULT& hit) {
        DWORD_PTR answer = HTNOWHERE;
        if (!SendMessageTimeoutW(target, WM_NCHITTEST, 0, MAKELPARAM((short) x, (short) y),
                                 SMTO_ABORTIFHUNG | SMTO_BLOCK, 100, &answer)) {
            gave_up = true;
            return false;
        }
        hit = (LRESULT) answer;
        return true;
    };
    auto child_under = [&](LONG x, LONG y) {
        HWND deepest = window;
        for (int depth = 0; depth < 8; ++depth) {
            POINT point{x, y};
            ScreenToClient(deepest, &point);
            HWND next = ChildWindowFromPointEx(deepest, point,
                CWP_SKIPINVISIBLE | CWP_SKIPDISABLED | CWP_SKIPTRANSPARENT);
            if (!next || next == deepest) {
                break;
            }
            deepest = next;
        }
        return deepest;
    };
    auto row = [&](LONG y, bool& caption) {
        caption = false;
        bool title = false;
        for (const LONG x : columns) {
            if (GetTickCount64() - started > 300) {
                gave_up = true;
                return false;
            }
            LRESULT hit = HTNOWHERE;
            if (!ask(window, x, y, hit)) {
                return false;
            }
            if (hit == HTCLIENT) {
                const HWND child = child_under(x, y);
                LRESULT child_hit = HTNOWHERE;
                if (child != window && !ask(child, x, y, child_hit)) {
                    return false;
                }
                if (child != window && child_hit != HTTRANSPARENT && child_hit != HTNOWHERE) {
                    hit = child_hit;
                }
            }
            switch (hit) {
            case HTCAPTION: case HTSYSMENU: case HTMINBUTTON: case HTMAXBUTTON:
            case HTCLOSE: case HTHELP:
                caption = true;
                title = true;
                break;
            // The resize edge along the top belongs to the strip, but alone it
            // is not one.
            case HTTOP: case HTTOPLEFT: case HTTOPRIGHT:
                title = true;
                break;
            default:
                break;
            }
        }
        return title;
    };

    const int most = std::min<int>(MulDiv(96, dpi, 96), (int) height / 3);
    const int step = std::max(1, MulDiv(2, dpi, 96));
    bool saw_caption = false;
    int last_title = -1;
    int first_plain = -1;
    for (int y = 0; y < most; y += step) {
        bool caption = false;
        if (!row(client.top + y, caption)) {
            first_plain = y;
            break;
        }
        saw_caption = saw_caption || caption;
        last_title = y;
    }
    if (gave_up || !saw_caption || first_plain < 0) {
        return 0;
    }
    // Sampled every `step`; the edge is somewhere after the last title row.
    int strip = first_plain;
    for (int y = last_title + 1; y < first_plain; ++y) {
        bool caption = false;
        if (!row(client.top + y, caption)) {
            strip = y;
            break;
        }
    }
    return (gave_up || strip < MulDiv(8, dpi, 96)) ? 0 : strip;
}

/// TitleStripHeight for the window being placed, measured at most once a
/// second. A drag on the Mac places the window at the round trip's rate, and
/// the strip does not change with the width; a second is soon enough for an
/// application that lays itself out again after moving onto the capture
/// display. Only the command thread places windows.
int CachedTitleStripHeight(HWND window) {
    static HWND measured = nullptr;
    static UINT measured_dpi = 0;
    static ULONGLONG measured_at = 0;
    static int height = 0;
    const UINT dpi = GetDpiForWindow(window);
    const ULONGLONG now = GetTickCount64();
    if (window != measured || dpi != measured_dpi || now - measured_at > 1000) {
        height = TitleStripHeight(window);
        measured = window;
        measured_dpi = dpi;
        measured_at = now;
    }
    return height;
}

/// The file name of the program that owns this window, "Discord.exe", for the
/// Mac to remember per-application choices by; empty when Windows will not say.
std::string ProgramName(HWND window) {
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    HANDLE process = pid ? OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) : nullptr;
    if (!process) {
        return {};
    }
    wchar_t path[MAX_PATH] = {0};
    DWORD length = MAX_PATH;
    const BOOL ok = QueryFullProcessImageNameW(process, 0, path, &length);
    CloseHandle(process);
    if (!ok) {
        return {};
    }
    const wchar_t* name = std::wcsrchr(path, L'\\');
    return ToUtf8(name ? name + 1 : path);
}

/// A window's title for the log, read wide and converted like the one the
/// occlusion push sends the Mac. The ANSI call answers in the PC's code page,
/// and a log holding both encodings garbles one or the other in whatever it is
/// opened with -- while its focus, pointer and occlusion lines are read side by
/// side to explain one fault.
std::string WindowTitleForLog(HWND window) {
    wchar_t title[128] = {};
    GetWindowTextW(window, title, 128);
    return ToUtf8(title);
}

/// A window's class name for the log, read the same way for the same reason.
std::string WindowClassForLog(HWND window) {
    wchar_t cls[96] = {};
    GetClassNameW(window, cls, 96);
    return ToUtf8(cls);
}


/// Has this slot's window gone?
///
/// A destroyed handle can be handed back out to a new window, so the process
/// that owns it has to agree as well. Call with `g_lock_cs` held.
bool SlotWindowGone(const WindowLock& lock) {
    if (!IsWindow(lock.window)) {
        return true;
    }
    if (lock.pid == 0) {
        return false;
    }
    DWORD owner = 0;
    GetWindowThreadProcessId(lock.window, &owner);
    return owner != lock.pid;
}

#ifdef SOLSTREAM_MEDIA
/// The process whose sound belongs to a window.
///
/// Its owner, almost always. A Store app's window is a frame drawn by
/// ApplicationFrameHost, and the app itself -- the process that plays its
/// sound -- owns a child window inside that frame, so that child's owner is
/// the one wanted. Only for that frame: plenty of programs host another
/// process's window inside their own, and the host is the one being streamed.
DWORD SoundOwner(HWND window) {
    DWORD owner = 0;
    GetWindowThreadProcessId(window, &owner);
    wchar_t className[64] = {0};
    GetClassNameW(window, className, 63);
    if (wcscmp(className, L"ApplicationFrameWindow") != 0) {
        return owner;
    }
    struct Search {
        DWORD frame;
        DWORD app;
    } search{owner, 0};
    EnumChildWindows(window, [](HWND child, LPARAM param) -> BOOL {
        auto* found = reinterpret_cast<Search*>(param);
        DWORD pid = 0;
        GetWindowThreadProcessId(child, &pid);
        if (pid != 0 && pid != found->frame) {
            found->app = pid;
            return FALSE;
        }
        return TRUE;
    }, reinterpret_cast<LPARAM>(&search));
    return search.app ? search.app : owner;
}

/// The processes of every window the Mac is managing: whose sound is the
/// stream's, when it asked for the streamed apps' alone. Read on the audio
/// thread; the windows are copied out under the lock and asked about outside it.
std::vector<unsigned long> StreamedProcesses() {
    HWND windows[kMaxLocks] = {};
    int count = 0;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (g_locks[i].active && g_locks[i].window) {
            windows[count++] = g_locks[i].window;
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    std::vector<unsigned long> pids;
    for (int i = 0; i < count; ++i) {
        if (IsWindow(windows[i])) {
            pids.push_back(SoundOwner(windows[i]));
        }
    }
    return pids;
}
#endif

/// Tell the Mac a window it was streaming has been closed.
///
/// Pushed the moment the watcher notices, rather than left for the Mac's
/// once-a-second poll to discover. The poll is still there as a backstop, but a
/// window whose application has quit goes on showing the last frame it ever
/// sent until something says otherwise, and up to a second of a dead
/// application's corpse is a second too many.
void NotifyWindowClosed(uint64_t id) {
    // Unlike the cursor thread, this watcher is never joined before the socket
    // closes, which is why PushLine reads it under the send lock.
    PushLine("{\"type\":\"closed\",\"id\":" + std::to_string(id) + "}");
}

/// Set when a window somewhere on this PC has come, gone or been renamed, with
/// the tick it last happened on. Written by the event hook on the message-loop
/// thread and read by the watcher, hence atomics rather than the lock.
std::atomic<bool> g_window_set_dirty{false};
std::atomic<ULONGLONG> g_window_set_touched{0};
/// Set when a window the picker lists has only been renamed.
///
/// Kept apart from the set changing because titles tick: a browser playing
/// media, a terminal running a build, a clock in a caption. Every rename used to
/// be a `windowsChanged`, and every one of those has the Mac fetch the window
/// list AND the application list -- a full enumeration and a Start Menu walk
/// two and a half times a second, for as long as some title kept moving.
std::atomic<bool> g_window_titles_dirty{false};

/// A window being streamed was renamed, or asked for attention: see
/// NotifyStreamedWindows. Set on the window loop's thread, pushed from the
/// watcher's, so a stalled socket never holds up the host's window.
std::atomic<bool> g_streamed_titles_dirty{false};
std::mutex g_attention_cs;
std::vector<HWND> g_attention_pending;  // guarded by g_attention_cs
/// Top-level windows shown or uncloaked while something is streamed, with
/// when, for the watcher to decide whether they follow it: see
/// FollowNewWindows. Queued by the window-event hook, which must not wait.
std::mutex g_follow_cs;
std::vector<std::pair<HWND, ULONGLONG>> g_follow_shown;  // guarded by g_follow_cs
/// Bumped whenever the Mac being served changes: what the last one was told
/// about is not the next one's.
std::atomic<LONG> g_follow_epoch{0};

/// Note that `window` has been shown, if it is a top-level window and
/// something is streamed. Hook thread.
void QueueShownForFollow(HWND window) {
    if (GetAncestor(window, GA_ROOT) != window) {
        return;
    }
    bool streaming = false;
    if (HeldWindow(window, &streaming) || !streaming) {
        return;
    }
    std::lock_guard<std::mutex> lock(g_follow_cs);
    // Only bounds what piles up between two watcher ticks.
    if (g_follow_shown.size() < 64) {
        g_follow_shown.emplace_back(window, GetTickCount64());
    }
}
/// When a rename last went out. Watcher thread only.
ULONGLONG g_titles_pushed_at = 0;
constexpr ULONGLONG kTitlePushIntervalMs = 5000;
/// Wakes the watcher early, so a change waits on the debounce rather than on
/// the idle cadence.
HANDLE g_watcher_wake = nullptr;
/// The windows the picker lists, as far as the hook has seen. Hook thread only:
/// out-of-context hooks are delivered on the thread that set them.
std::set<HWND> g_listed_windows;

/// Fill g_listed_windows with what is open now, so the first event for a window
/// that was already listed is not mistaken for it arriving.
void SeedListedWindows() {
    EnumWindows([](HWND window, LPARAM) -> BOOL {
        if (IsUserWindow(window)) {
            g_listed_windows.insert(window);
        }
        return TRUE;
    }, 0);
}

/// The picker's list is not a photograph: an application quit on the PC must
/// stop being offerable, and one started there must become pickable, without
/// reconnecting.
///
/// The hook fires for every object on the desktop, so it is filtered to
/// top-level windows and then to MEMBERSHIP of the listed set -- a window
/// becoming or ceasing to be one the picker shows. Hidden helper windows,
/// tooltips and anything invisible change nothing the Mac draws, and used to
/// trigger a refresh all the same. The push itself is debounced on the watcher
/// thread, because opening one application emits a burst of these.
void CALLBACK WindowSetChanged(HWINEVENTHOOK, DWORD event, HWND window,
                               LONG object, LONG child, DWORD, DWORD) {
    if (object != OBJID_WINDOW || child != CHILDID_SELF || !window) {
        return;
    }
    // Before the picker's filter, which turns away the owned windows -- the
    // dialogs -- that are most of what follows a streamed one.
    if (event == EVENT_OBJECT_SHOW || event == EVENT_OBJECT_UNCLOAKED) {
        QueueShownForFollow(window);
    }
    // A streamed window's own title goes to its Mac window at once, not with
    // the picker's five-second nudge.
    if (event == EVENT_OBJECT_NAMECHANGE && HeldWindow(window, nullptr)) {
        g_streamed_titles_dirty.store(true);
        if (g_watcher_wake) {
            SetEvent(g_watcher_wake);
        }
    }
    const bool was = g_listed_windows.count(window) != 0;
    // Asked before the top-level test: a destroyed window has no ancestor left.
    const bool is = event != EVENT_OBJECT_DESTROY
                 && GetAncestor(window, GA_ROOT) == window && IsUserWindow(window);
    if (was == is) {
        if (is && event == EVENT_OBJECT_NAMECHANGE) {
            g_window_titles_dirty.store(true);
        }
        return;
    }
    if (is) {
        g_listed_windows.insert(window);
    } else {
        g_listed_windows.erase(window);
    }
    g_window_set_touched.store(GetTickCount64());
    g_window_set_dirty.store(true);
    if (g_watcher_wake) {
        SetEvent(g_watcher_wake);
    }
}

/// Tell the Mac the window set moved, once the burst has settled -- or that a
/// listed window was renamed, at most every kTitlePushIntervalMs.
void NotifyWindowsChangedIfSettled() {
    const ULONGLONG now = GetTickCount64();
    bool push = false;
    // Long enough to swallow an application's startup burst, short enough that
    // it still feels immediate to someone watching the picker.
    if (g_window_set_dirty.load() && now - g_window_set_touched.load() >= 400) {
        g_window_set_dirty.store(false);
        push = true;
    }
    if (!push && g_window_titles_dirty.load()
        && now - g_titles_pushed_at >= kTitlePushIntervalMs) {
        push = true;
    }
    if (!push) {
        return;
    }
    // One list fetch answers both, so a rename pending alongside goes with it.
    g_window_titles_dirty.store(false);
    g_titles_pushed_at = now;

    // Deliberately just a nudge, with no list attached. The Mac asks for
    // `windows` when it wants them, and it needs `apps` in the same breath to
    // redraw the picker anyway — so sending a list here would either be half
    // the answer or a second copy of one it is about to fetch.
    PushLine("{\"type\":\"windowsChanged\"}");
}

/// The taskbar button of a window being streamed flashed -- a message, a
/// finished download -- so its Mac window asks for attention too. From the
/// host window's shell hook.
void StreamedWindowFlashed(HWND window) {
    // A dialog of the app's may be what flashes; its owner is what streams.
    if (!HeldWindow(window, nullptr)) {
        window = GetAncestor(window, GA_ROOTOWNER);
        if (!window || !HeldWindow(window, nullptr)) {
            return;
        }
    }
    {
        std::lock_guard<std::mutex> lock(g_attention_cs);
        if (g_attention_pending.size() < 8) {
            g_attention_pending.push_back(window);
        }
    }
    if (g_watcher_wake) {
        SetEvent(g_watcher_wake);
    }
}

/// Links clicked on the PC, waiting for the watcher to send. Queued rather
/// than sent from the window's thread, where a Mac slow to read would hold
/// the host's window -- and the click's 3-second wait would give up and open
/// the link in Edge as well.
std::mutex g_links_cs;
std::vector<std::string> g_links_pending;  // guarded by g_links_cs
/// Files offered from Explorer, waiting for the watcher to tell the Mac;
/// guarded by g_links_cs too.
std::vector<uint64_t> g_offers_pending;

/// From the host window: a file handed over by `--send-to-mac`. 1 when a
/// signed-in Mac that takes offers will be told of it, 0 when none can, 2
/// when too many are already on their way, 3 when the file itself was
/// turned down. Checked again here: any program
/// on the PC can send this, though all it can do is offer a file that this
/// account can read to this account's own Mac.
int QueueFileForMac(const std::wstring& path) {
    if (InterlockedCompareExchange(&g_push_authorised, 0, 0) == 0
        || (InterlockedCompareExchange(&g_push_features, 0, 0) & solstream::kPushFileOffer)
               == 0) {
        return 0;
    }
    std::string error;
    bool full = false;
    const uint64_t id = solstream::AddFileOffer(path, error, &full);
    if (id == 0) {
        Log("[files] not offering %s: %s", ToUtf8(path).c_str(), error.c_str());
        return full ? 2 : 3;
    }
    {
        std::lock_guard<std::mutex> lock(g_links_cs);
        g_offers_pending.push_back(id);
    }
    if (g_watcher_wake) {
        SetEvent(g_watcher_wake);
    }
    return 1;
}

/// From the host window: a link handed over by `--open-url`. 1 when a
/// signed-in Mac that understands links will be sent it, 2 when one could but
/// too many came at once -- dropped, as a flood should be; 0 sends the
/// click to Edge. Any program on the PC can send this, so the link is checked
/// again. The same link twice within a quarter second is one click, and at
/// most eight wait, or go in a second: "open all" on a folder of links gets
/// them all, and a program opening link after link gets no further. A Mac
/// since 11-03 keeps its own count of how many it opens.
int QueueLinkForMac(const std::string& url) {
    if (!solstream::IsForwardableLink(url)) {
        return 0;
    }
    if (InterlockedCompareExchange(&g_push_authorised, 0, 0) == 0
        || (InterlockedCompareExchange(&g_push_features, 0, 0) & solstream::kPushOpenUrl) == 0) {
        return 0;
    }
    static std::string last_url;
    static ULONGLONG last = 0;
    static ULONGLONG second = 0;
    static int this_second = 0;
    const ULONGLONG now = GetTickCount64();
    {
        std::lock_guard<std::mutex> lock(g_links_cs);
        if (last != 0 && now - last < 250 && url == last_url) {
            return 1;  // A double click: one link.
        }
        if (now - second >= 1000) {
            second = now;
            this_second = 0;
        }
        if (g_links_pending.size() >= 8 || this_second >= 8) {
            return 2;
        }
        ++this_second;
        last = now;
        last_url = url;
        g_links_pending.push_back(url);
    }
    if (g_watcher_wake) {
        SetEvent(g_watcher_wake);
    }
    return 1;
}

/// Tell the Mac what changed about the windows it streams: a new title, at
/// most once a second, and a flash, at most once every few seconds per
/// window -- an app flashes its button over and over until looked at, and one
/// bounce says as much as twenty. Watcher thread only.
void NotifyStreamedWindows() {
    // By the slot's tenancy, not the window alone: what an earlier stream was
    // told of the same window is not what this one knows.
    static std::map<uint64_t, std::string> pushed_titles;
    static std::map<HWND, ULONGLONG> flashed_at;
    static ULONGLONG titles_at = 0;
    const ULONGLONG now = GetTickCount64();

    std::vector<std::string> links;
    {
        std::lock_guard<std::mutex> lock(g_links_cs);
        links.swap(g_links_pending);
    }
    for (const std::string& url : links) {
        Log("[links] sending a %s link to the Mac", solstream::IsMailLink(url) ? "mail" : "web");
        PushLine("{\"type\":\"openURL\",\"url\":\"" + JsonEscape(url) + "\"}", 0,
                 solstream::kPushOpenUrl);
    }
    std::vector<uint64_t> offers;
    {
        std::lock_guard<std::mutex> lock(g_links_cs);
        offers.swap(g_offers_pending);
    }
    for (const uint64_t id : offers) {
        const std::string line = solstream::FileOfferJson(id);
        if (!line.empty()) {
            Log("[files] offering file %llu to the Mac", (unsigned long long) id);
            // A Mac that went in between never hears of it: its slot is freed.
            if (!PushLine(line, 0, solstream::kPushFileOffer)) {
                solstream::ForgetFileOffer(id);
            }
        }
    }

    std::vector<HWND> flashed;
    {
        std::lock_guard<std::mutex> lock(g_attention_cs);
        flashed.swap(g_attention_pending);
    }
    // A throttle entry outlives its use by a few seconds at most.
    for (auto it = flashed_at.begin(); it != flashed_at.end();) {
        it = now - it->second >= 3000 ? flashed_at.erase(it) : std::next(it);
    }
    for (HWND window : flashed) {
        ULONGLONG& last = flashed_at[window];
        if (last != 0 && now - last < 3000) {
            continue;
        }
        last = now;
        PushFeature(solstream::kPushAttention,
                    "{\"type\":\"attention\",\"id\":" + std::to_string(IdFromWindow(window)) + "}");
    }

    if (!g_streamed_titles_dirty.load()) {
        return;
    }
    if (now - titles_at < 1000) {
        // Still dirty: a later pass picks it up. Not woken for it: the event
        // resets itself, so waking here returned the wait at once, over and
        // over, a whole core for a second after every push. While a window is
        // held the watcher looks every kWatchActiveMs anyway.
        return;
    }
    g_streamed_titles_dirty.store(false);
    titles_at = now;
    HWND windows[kMaxLocks] = {};
    uint64_t tenancies[kMaxLocks] = {};
    int count = 0;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (g_locks[i].active && g_locks[i].window) {
            windows[count] = g_locks[i].window;
            tenancies[count++] = g_locks[i].generation;
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    std::map<uint64_t, std::string> current;
    for (int i = 0; i < count; ++i) {
        // Never by messaging it, as the window list reads titles: a hung app
        // would hold this thread.
        wchar_t title[1024] = {};
        const int copied = InternalGetWindowText(windows[i], title, 1024);
        const std::string text =
            ToUtf8(std::wstring(title, static_cast<size_t>(std::max(copied, 0))));
        auto known = pushed_titles.find(tenancies[i]);
        // An empty title says nothing worth showing; the Mac keeps its own.
        if (text.empty() || (known != pushed_titles.end() && known->second == text)) {
            if (known != pushed_titles.end()) {
                current[tenancies[i]] = known->second;
            }
            continue;
        }
        // Remembered only once it went: unsent, the next rename pushes again.
        if (PushFeature(solstream::kPushTitle,
                        "{\"type\":\"title\",\"id\":" + std::to_string(IdFromWindow(windows[i]))
                     + ",\"title\":\"" + JsonEscape(text) + "\"}")) {
            current[tenancies[i]] = text;
        } else if (known != pushed_titles.end()) {
            current[tenancies[i]] = known->second;
        }
    }
    // Forget windows no longer streamed, so the map never grows.
    pushed_titles.swap(current);
}

/// The full path of a process's image, or empty when Windows will not say.
std::wstring ProcessImagePath(DWORD pid) {
    HANDLE process = pid ? OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) : nullptr;
    if (!process) {
        return {};
    }
    wchar_t path[MAX_PATH] = {};
    DWORD length = MAX_PATH;
    const BOOL ok = QueryFullProcessImageNameW(process, 0, path, &length);
    CloseHandle(process);
    return ok ? std::wstring(path, length) : std::wstring();
}

/// Tell the Mac about the windows a streamed application opens, and when they
/// go again. See follow.h for which windows those are.
///
/// Only told: nothing here moves or places the window. The Mac answers with
/// `place`, `lock` and `topmost` if it wants the window, and those claim a
/// slot, which records where the window was first -- so a window that opened
/// on the PC's own monitor goes back there when the Mac lets go of it. Once it
/// is held, its slot says when it closes; until then, this does.
///
/// Watcher thread only. Nothing here messages a window, so a hung application
/// cannot hold the watcher.
void FollowNewWindows() {
    struct Pending {
        ULONGLONG shown_at = 0;
        bool looked_up = false;
        std::wstring image;
    };
    struct Follower {
        DWORD pid = 0;
        HWND parent = nullptr;
    };
    static std::map<HWND, Pending> pending;
    static std::map<HWND, Follower> followers;
    /// Dialogs in their parent's picture as they opened; see InsideWatch.
    struct Inside {
        DWORD pid = 0;
        HWND parent = nullptr;
        solstream::InsideWatch watch;
    };
    static std::map<HWND, Inside> inside;
    /// The tenancies (WindowLock::generation) whose application has been
    /// looked over for windows that were open already: see below.
    static std::set<uint64_t> swept;
    static LONG epoch = 0;

    std::vector<std::pair<HWND, ULONGLONG>> shown;
    {
        std::lock_guard<std::mutex> lock(g_follow_cs);
        shown.swap(g_follow_shown);
    }
    const LONG now_epoch = g_follow_epoch.load();
    if (now_epoch != epoch) {
        epoch = now_epoch;
        pending.clear();
        followers.clear();
        inside.clear();
        swept.clear();
    }
    HWND held[kMaxLocks] = {};
    uint64_t held_generation[kMaxLocks] = {};
    bool held_in_place[kMaxLocks] = {};
    int held_count = 0;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (g_locks[i].active && g_locks[i].window) {
            held_generation[held_count] = g_locks[i].generation;
            held_in_place[held_count] = g_locks[i].geometry_locked;
            held[held_count++] = g_locks[i].window;
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    // Nothing streamed, or a Mac that would not understand: nobody to tell.
    if (held_count == 0
        || (InterlockedCompareExchange(&g_push_features, 0, 0) & solstream::kPushWindowOpened)
               == 0) {
        pending.clear();
        followers.clear();
        inside.clear();
        swept.clear();
        return;
    }
    auto is_held = [&](HWND window) {
        for (int i = 0; i < held_count; ++i) {
            if (held[i] == window) {
                return true;
            }
        }
        return false;
    };
    // The held window that `window` is, or follows; null for neither.
    auto stream_of = [&](HWND window) -> HWND {
        if (!window) {
            return nullptr;
        }
        if (is_held(window)) {
            return window;
        }
        const auto known = followers.find(window);
        return known != followers.end() ? known->second.parent : nullptr;
    };
    // The held window that `window`'s owner chain reaches, if any.
    auto owner_stream = [&](HWND window) -> HWND {
        HWND owner = GetWindow(window, GW_OWNER);
        for (int depth = 0; owner && depth < 16; ++depth) {
            if (HWND stream = stream_of(owner)) {
                return stream;
            }
            owner = GetWindow(owner, GW_OWNER);
        }
        return nullptr;
    };
    const ULONGLONG now = GetTickCount64();

    // Followers the Mac has not taken on, gone again: said as `closed`, which
    // a Mac that heard of them knows already.
    for (auto it = followers.begin(); it != followers.end();) {
        HWND window = it->first;
        if (is_held(window)) {
            // Its slot tells the Mac when it closes from now on.
            it = followers.erase(it);
            continue;
        }
        DWORD pid = 0;
        const bool alive = IsWindow(window) && GetWindowThreadProcessId(window, &pid)
                        && pid == it->second.pid;
        if (alive && IsWindowVisible(window) && !IsCloaked(window)) {
            ++it;
            continue;
        }
        const uint64_t id = IdFromWindow(window);
        Log("[follow] window %llu, which followed window %llu, has gone",
            (unsigned long long) id, (unsigned long long) IdFromWindow(it->second.parent));
        PushFeature(solstream::kPushWindowOpened,
                    "{\"type\":\"closed\",\"id\":" + std::to_string(id) + "}");
        it = followers.erase(it);
    }

    for (auto it = inside.begin(); it != inside.end();) {
        HWND window = it->first;
        DWORD pid = 0;
        if (!IsWindow(window) || !GetWindowThreadProcessId(window, &pid) || pid != it->second.pid
            || !IsWindowVisible(window) || is_held(window) || !stream_of(it->second.parent)) {
            it = inside.erase(it);
            continue;
        }
        if (IsIconic(window) || IsIconic(it->second.parent)
            || !it->second.watch.Left(VisibleFrame(window), ClientAreaInScreen(it->second.parent))
            || pending.size() >= 32) {
            ++it;
            continue;
        }
        // Judged again below, as if just shown.
        Log("[follow] window %llu is no longer whole in the picture of window %llu",
            (unsigned long long) IdFromWindow(window),
            (unsigned long long) IdFromWindow(it->second.parent));
        Pending again;
        again.shown_at = now;
        pending.emplace(window, again);
        it = inside.erase(it);
    }

    for (const auto& [window, at] : shown) {
        if (pending.size() < 32 && followers.count(window) == 0) {
            Pending first;
            first.shown_at = at;
            pending.emplace(window, first);  // the first sighting stands
        }
    }

    // What was open before the window was held. Everything above comes from a
    // window being shown while something is streamed, and a dialog that was
    // up already -- "Save changes?" on an application the Mac attaches to, or
    // one a launched application opened before the Mac had placed its window
    // -- is never shown again: it stayed on the PC's own monitor, its
    // application ignored every click, and keys typed at the Mac went into it
    // unseen. So once per tenancy, when the Mac has locked the window in
    // place, the windows open now whose owner chain reaches it are looked at
    // as if just shown. Enumerated and asked of Windows only: no window is
    // sent a message.
    {
        HWND fresh[kMaxLocks] = {};
        int fresh_count = 0;
        for (auto it = swept.begin(); it != swept.end();) {
            bool current = false;
            for (int i = 0; i < held_count; ++i) {
                current = current || held_generation[i] == *it;
            }
            it = current ? std::next(it) : swept.erase(it);
        }
        for (int i = 0; i < held_count; ++i) {
            if (held_in_place[i] && swept.insert(held_generation[i]).second) {
                fresh[fresh_count++] = held[i];
            }
        }
        if (fresh_count > 0) {
            std::vector<HWND> open;
            EnumWindows([](HWND window, LPARAM param) -> BOOL {
                reinterpret_cast<std::vector<HWND>*>(param)->push_back(window);
                return TRUE;
            }, reinterpret_cast<LPARAM>(&open));
            for (HWND window : open) {
                if (pending.size() >= 32) {
                    break;
                }
                if (is_held(window) || followers.count(window) != 0
                    || pending.count(window) != 0 || !IsWindowVisible(window)
                    || IsCloaked(window)) {
                    continue;
                }
                HWND reached = nullptr;
                HWND owner = GetWindow(window, GW_OWNER);
                for (int depth = 0; owner && !reached && depth < 16; ++depth) {
                    for (int i = 0; i < fresh_count; ++i) {
                        if (fresh[i] == owner) {
                            reached = owner;
                        }
                    }
                    owner = GetWindow(owner, GW_OWNER);
                }
                if (!reached) {
                    continue;
                }
                Log("[follow] window %llu was open already when window %llu was taken on",
                    (unsigned long long) IdFromWindow(window),
                    (unsigned long long) IdFromWindow(reached));
                Pending first;
                first.shown_at = now;
                pending.emplace(window, first);
            }
        }
    }
    if (pending.empty()) {
        return;
    }

    const uint64_t press_at = solstream::g_mac_press_at.load();
    const HWND pressed = reinterpret_cast<HWND>(solstream::g_mac_press_foreground.load());
    HWND press_stream = stream_of(pressed);
    if (!press_stream && pressed) {
        press_stream = stream_of(GetAncestor(pressed, GA_ROOTOWNER));
    }
    if (!press_stream && pressed) {
        press_stream = owner_stream(pressed);
    }
    const HWND foreground = GetForegroundWindow();

    for (auto it = pending.begin(); it != pending.end();) {
        HWND window = it->first;
        Pending& seen = it->second;
        if (now - seen.shown_at > solstream::kFollowAfterMacInputMs + 500 || !IsWindow(window)) {
            it = pending.erase(it);
            continue;
        }
        DWORD pid = 0;
        GetWindowThreadProcessId(window, &pid);
        if (!seen.looked_up) {
            seen.looked_up = true;
            seen.image = ProcessImagePath(pid);
        }
        wchar_t cls[256] = {};
        GetClassNameW(window, cls, 256);
        const HWND owner_parent = owner_stream(window);

        solstream::FollowFacts facts;
        facts.top_level = GetAncestor(window, GA_ROOT) == window && IsWindowVisible(window)
                       && !IsIconic(window) && !IsCloaked(window)
                       && HasArea(VisibleFrame(window));
        facts.held = is_held(window);
        facts.own_process = pid == GetCurrentProcessId();
        facts.shell = IsShellWindow(window) || solstream::IsShellClass(cls)
                   || solstream::IsShellImage(seen.image);
        facts.tooltip = solstream::IsTooltipClass(cls);
        facts.tool_window = (GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) != 0;
        facts.earshot = solstream::IsEarshotImage(seen.image);
        facts.owner_reaches_held = owner_parent != nullptr;
        facts.foreground = foreground == window;
        facts.press_was_on_held = press_stream != nullptr;
        facts.now = now;
        facts.shown_at = seen.shown_at;
        facts.mac_press_at = press_at;
        // As it is now, at every look: see PcInputRulesOut.
        facts.pc_input_at = solstream::g_pc_input_at.load();
        facts.watching_since = solstream::g_pc_watching_since.load();
        const solstream::FollowReason reason = solstream::DecideFollow(facts);
        if (reason == solstream::FollowReason::None) {
            if (solstream::NeverFollows(facts)) {
                // Said only of a window that would have followed on a quiet PC.
                solstream::FollowFacts quiet = facts;
                quiet.pc_input_at = 0;
                quiet.watching_since = 1;
                quiet.now = std::max<uint64_t>(quiet.now, solstream::kPcIdleForMacOpenMs + 1);
                if (solstream::PcInputRulesOut(facts)
                    && solstream::DecideFollow(quiet) == solstream::FollowReason::OpenedByMac) {
                    Log("[follow] window %llu [%s] was left alone: %s",
                        (unsigned long long) IdFromWindow(window), ToUtf8(cls).c_str(),
                        facts.watching_since == 0
                            ? "the PC's own input is not being heard"
                            : "someone at the PC pressed something in the last 10 s");
                }
                it = pending.erase(it);
            } else {
                ++it;
            }
            continue;
        }
        it = pending.erase(it);
        const bool owned = reason == solstream::FollowReason::Owned;
        const HWND parent = owned ? owner_parent : press_stream;
        // A menu or a tooltip drawn over the window it belongs to is in that
        // window's picture already.
        if (owned && solstream::WhollyInside(VisibleFrame(window), ClientAreaInScreen(parent))) {
            // Looked at again, a menu or a tooltip aside: a dialog can grow
            // past the edge, or the edge come in past it.
            if (inside.size() < 32
                && !solstream::IsPopupWindow(cls, GetWindowLongPtrW(window, GWL_EXSTYLE))) {
                Inside kept;
                kept.pid = pid;
                kept.parent = parent;
                inside[window] = kept;
            }
            continue;
        }
        if (followers.size() >= 32) {
            continue;
        }
        const RECT client = ClientAreaInScreen(window);
        wchar_t title[1024] = {};
        const int copied = InternalGetWindowText(window, title, 1024);
        const std::string text =
            ToUtf8(std::wstring(title, static_cast<size_t>(std::max(copied, 0))));
        const uint64_t id = IdFromWindow(window);
        const std::string line =
            "{\"type\":\"windowOpened\",\"id\":" + std::to_string(id)
            + ",\"parent\":" + std::to_string(IdFromWindow(parent))
            + ",\"pid\":" + std::to_string(pid)
            + ",\"owned\":" + (owned ? "true" : "false")
            + ",\"popup\":"
            + (solstream::IsPopupWindow(cls, GetWindowLongPtrW(window, GWL_EXSTYLE)) ? "true"
                                                                                      : "false")
            + ",\"x\":" + std::to_string(client.left)
            + ",\"y\":" + std::to_string(client.top)
            + ",\"w\":" + std::to_string(client.right - client.left)
            + ",\"h\":" + std::to_string(client.bottom - client.top)
            + ",\"title\":\"" + JsonEscape(text) + "\"}";
        const bool told = PushFeature(solstream::kPushWindowOpened, line);
        Log("[follow] window %llu [%s] \"%s\" follows window %llu (%s)%s",
            (unsigned long long) id, ToUtf8(cls).c_str(), text.c_str(),
            (unsigned long long) IdFromWindow(parent),
            owned ? "owned by it" : "opened by the Mac's input",
            told ? "" : "; the Mac was not told");
        if (told) {
            followers[window] = Follower{pid, parent};
        }
    }
}

/// Windows already carried back to a real monitor. Kept so that someone who
/// deliberately drags one onto the capture display is not fought over it.
/// Watcher thread only.
std::vector<HWND> g_rescued;

/// Where a stranded window should go, if the capture display is one nobody can
/// see. False when SolStream is capturing a real monitor: what is on that is
/// visible to the person sitting at the PC, and rearranging their windows
/// because a dialog opened would be interference, not help.
bool WorkOutCaptureDisplayIsInvisible(const std::vector<Display>& displays, RECT& capture,
                                      RECT& rescue_to) {
    const std::wstring capture_display = CaptureDisplay();
    if (capture_display.empty()) {
        return false;
    }
    const Display* captured = nullptr;
    const Display* primary = nullptr;
    for (const Display& display : displays) {
        if (ToWide(display.device_name) == capture_display) {
            captured = &display;
        }
        if (display.primary) {
            primary = &display;
        }
    }
    if (!captured || !primary || captured == primary) {
        return false;
    }
    if (!solstream::IsSolStreamDisplayDriver(ToWide(captured->adapter))) {
        return false;
    }
    capture = captured->bounds;
    rescue_to = primary->bounds;
    return true;
}

/// What the watcher's last look at the displays found: whether the capture
/// display is one nobody can see, and if so where it is and where what strays
/// onto it goes. Watcher thread only.
struct CaptureVisibility {
    bool invisible = false;
    RECT capture{};
    RECT rescue_to{};
};
CaptureVisibility g_capture_visibility;

/// How often the watcher looks at the displays. They move only when the layout
/// does, and looking enumerates every monitor and asks the display stack for
/// each one's adapter -- which, done on every watcher tick, was most of what an
/// idle host spent its time on.
constexpr ULONGLONG kDisplayLookMs = 3000;

/// Windows has said the displays changed, so the watcher looks on its next
/// tick: until the Mac knows, a stream's windows are held at places that may
/// not be on the capture display any more. Said by the host's window, which a
/// headless host doesn't have; that one looks every `kDisplayLookMs` all the
/// same.
std::atomic<bool> g_displays_said_changed{false};

/// What the displays were at the last look. Watcher thread only.
solstream::LayoutWatch g_layout_watch;
solstream::HdrWatch g_hdr_watch;

/// Look at the displays once, and answer the questions they settle: whether
/// the capture display has to be chosen again, whether the Mac has to be told
/// they changed, and whether the display chosen is one nobody can see. And
/// keep HDR off on the virtual display while a Mac is connected. Watcher
/// thread only, which runs in every host, headless and session 0 included.
void LookAtDisplays() {
    const std::vector<Display> displays = EnumerateDisplays();
    RechooseCaptureDisplayIfStale(displays);
    std::vector<solstream::DisplayPlace> places;
    for (const Display& display : displays) {
        places.push_back({ToWide(display.device_name), display.bounds.left, display.bounds.top,
                          display.bounds.right, display.bounds.bottom});
    }
    if (g_layout_watch.Changed(std::move(places))) {
        // Any change, the Mac's own `canvas` among them: only the Mac knows
        // which display its windows are on and where it thinks that is, so it
        // asks for the list and judges. Not the list itself, which on the wire
        // is the same as a reply to `displays`.
        const bool told = PushFeature(solstream::kPushDisplaysChanged,
                                      "{\"type\":\"displaysChanged\"}");
        Log("[agent] the displays changed%s", told ? "; told the Mac" : "");
    }
    std::string hdr;
    // Only then: with no Mac here it may be in use for something else, and
    // whoever turned HDR on would see it go off again and again.
    std::wstring ours;
    if (g_clients_connected.load() > 0
        && InterlockedCompareExchange(&g_push_authorised, 0, 0) != 0) {
        ours = solstream::VirtualDisplayDevice();
        if (ours != CaptureDisplay()) {
            ours.clear();
        }
    }
    solstream::KeepHdrOff(ours, g_hdr_watch, hdr);
    if (!hdr.empty()) {
        Log("[display] %s", hdr.c_str());
    }
    g_capture_visibility.invisible = WorkOutCaptureDisplayIsInvisible(
        displays, g_capture_visibility.capture, g_capture_visibility.rescue_to);
}

// ── Keeping the PC's own mouse off the capture display ───────────────────────
// See mouse_fence.h. The watcher says what to fence; a thread of its own holds
// the hook, which Windows calls on that thread for every mouse event on the PC,
// so it does nothing else and answers at once.

constexpr UINT kFenceUpdate = WM_APP + 1;  ///< the fence changed; hook or unhook
constexpr UINT kFenceClamp = WM_APP + 2;   ///< wParam: the held-back message, or 0

SRWLOCK g_fence_lock = SRWLOCK_INIT;
RECT g_fence{};           ///< the capture display; empty when nothing is fenced
RECT g_fence_fallback{};  ///< where the pointer goes when its own screen is unknown
DWORD g_fence_thread = 0;

RECT FenceNow(RECT* fallback) {
    AcquireSRWLockShared(&g_fence_lock);
    const RECT fence = g_fence;
    if (fallback) {
        *fallback = g_fence_fallback;
    }
    ReleaseSRWLockShared(&g_fence_lock);
    return fence;
}

/// Hook thread only: where the hand on the PC last had the pointer off the
/// fence, and where its latest event put it -- what the cursor is about to
/// be, which GetCursorPos may not say yet when the clamp runs.
POINT g_fence_last_outside{};
bool g_fence_have_outside = false;
POINT g_fence_latest{};
ULONGLONG g_fence_injected_at = 0;
solstream::FenceState g_fence_state;
/// How long after the Mac's last input the PC's own mouse is left alone.
constexpr ULONGLONG kFenceMacDrivingMs = 1000;

/// For the watcher to say, once per stream: the hook thread does no file I/O,
/// since every mouse event on the PC waits for it.
std::atomic<bool> g_fence_clamped{false};

LRESULT CALLBACK FenceHookProc(int code, WPARAM wparam, LPARAM lparam) {
    if (code == HC_ACTION) {
        const auto* info = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
        const bool injected = (info->flags & LLMHF_INJECTED) != 0;
        const ULONGLONG now = GetTickCount64();
        if (injected) {
            // Only the Mac's own input says the Mac is driving. The click
            // FenceClamp sends again is injected too, and stamped here it
            // opened the fence for a second after every click held back.
            if (solstream::IsMacInjected(info->flags, info->dwExtraInfo)) {
                g_fence_injected_at = now;
            }
            return CallNextHookEx(nullptr, code, wparam, lparam);
        }
        const bool inside = solstream::InFence(FenceNow(nullptr), info->pt);
        g_fence_latest = info->pt;
        if (!inside) {
            g_fence_last_outside = info->pt;
            g_fence_have_outside = true;
        }
        const bool mac_driving =
            g_fence_injected_at != 0 && now - g_fence_injected_at < kFenceMacDrivingMs;
        const solstream::FenceAction action = solstream::DecideFence(
            false, static_cast<UINT>(wparam), info->mouseData, inside, mac_driving,
            g_fence_state);
        if (action.clamp || action.swallow) {
            // After this returns, when the movement has landed; a held-back
            // event is sent again from there, in the order it came.
            PostThreadMessageW(GetCurrentThreadId(), kFenceClamp,
                               action.swallow ? wparam : 0,
                               (action.clamp ? 0x80000000u : 0) | (info->mouseData >> 16));
        }
        if (action.swallow) {
            return 1;
        }
    }
    return CallNextHookEx(nullptr, code, wparam, lparam);
}

/// Put the pointer back on the real screen it came from, and send again what
/// was held back while it was off it.
void FenceClamp(UINT held, bool clamp, DWORD mouse_data) {
    RECT fallback{};
    const RECT fence = FenceNow(&fallback);
    if (clamp && solstream::InFence(fence, g_fence_latest)) {
        RECT area = fallback;
        if (g_fence_have_outside) {
            MONITORINFO info{};
            info.cbSize = sizeof(info);
            const HMONITOR monitor =
                MonitorFromPoint(g_fence_last_outside, MONITOR_DEFAULTTONEAREST);
            if (monitor && GetMonitorInfoW(monitor, &info)
                && !EqualRect(&info.rcMonitor, &fence)) {
                area = info.rcMonitor;
            }
        }
        const POINT to = solstream::ClampInto(area, g_fence_latest);
        SetCursorPos(to.x, to.y);
        g_fence_latest = to;
        g_fence_clamped = true;
    }
    if (held) {
        DWORD data = 0;
        // Only the high word travels in the message; ResendFlags reads it there.
        const DWORD flags = solstream::ResendFlags(held, mouse_data << 16, data);
        if (flags) {
            // Injected, so a window run as administrator does not get it while
            // this host is not, and a game that ignores injected input ignores
            // it -- a click it would have had only by landing on the fence.
            INPUT input{};
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = flags;
            input.mi.mouseData = data;
            SendInput(1, &input, sizeof(input));
        }
    }
}

DWORD WINAPI FenceThreadProc(void*) {
    MSG msg;
    // The queue first, so an update posted from here on is not lost; then the
    // state as it is, for one posted before.
    PeekMessageW(&msg, nullptr, 0, 0, PM_NOREMOVE);
    PostThreadMessageW(GetCurrentThreadId(), kFenceUpdate, 0, 0);
    // Every mouse event on the PC waits for this thread while hooked; a game
    // holding every core must not make it wait longer.
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
    HHOOK hook = nullptr;
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (msg.message == kFenceUpdate) {
            RECT none{};
            const RECT fence = FenceNow(nullptr);
            const bool want = !EqualRect(&fence, &none);
            if (want && !hook) {
                hook = SetWindowsHookExW(WH_MOUSE_LL, FenceHookProc,
                                         GetModuleHandleW(nullptr), 0);
                if (!hook) {
                    Log("[fence] could not watch the PC's own mouse (error %lu); it can "
                        "still wander onto the capture display", GetLastError());
                }
            } else if (!want && hook) {
                UnhookWindowsHookEx(hook);
                hook = nullptr;
                g_fence_have_outside = false;
                g_fence_state = solstream::FenceState{};
            }
        } else if (msg.message == kFenceClamp) {
            const DWORD packed = static_cast<DWORD>(msg.lParam);
            FenceClamp(static_cast<UINT>(msg.wParam), (packed & 0x80000000u) != 0,
                       packed & 0xFFFFu);
        }
    }
    return 0;
}

/// Fence the capture display while a window is streamed from it and nobody
/// can see it; otherwise nothing. Watcher thread, every tick: cheap when
/// nothing changed. Never a real monitor -- what is on one is in plain sight.
void UpdateMouseFence(bool holding) {
    RECT fence{};
    RECT fallback{};
    if (holding && g_capture_visibility.invisible) {
        fence = g_capture_visibility.capture;
        fallback = g_capture_visibility.rescue_to;
    }
    AcquireSRWLockExclusive(&g_fence_lock);
    const bool changed = !EqualRect(&fence, &g_fence) || !EqualRect(&fallback, &g_fence_fallback);
    g_fence = fence;
    g_fence_fallback = fallback;
    ReleaseSRWLockExclusive(&g_fence_lock);
    // Once per stream, from here: the hook thread does no file I/O.
    static bool said = false;
    const bool fenced = fence.right > fence.left;
    if (!fenced) {
        said = false;
        g_fence_clamped = false;
    } else if (!said && g_fence_clamped.exchange(false)) {
        said = true;
        Log("[fence] the PC's own mouse went onto the capture display; kept it on the "
            "real screen");
    }
    if (!changed) {
        return;
    }
    if (!g_fence_thread) {
        HANDLE thread = CreateThread(nullptr, 0, FenceThreadProc, nullptr, 0, &g_fence_thread);
        if (thread) {
            CloseHandle(thread);
        }
        return;  // it reads the fence as it starts
    }
    PostThreadMessageW(g_fence_thread, kFenceUpdate, 0, 0);
}

// ── The PC's own input ───────────────────────────────────────────────────────
//
// For telling a window the PC's user opened from one the Mac did (follow.h).
// Raw Input rather than a low-level hook: every key and mouse event on the PC
// waits for a hook, while Raw Input is only told afterwards. Every press not
// marked as the Mac's (kMacInputSignature) stamps g_pc_input_at -- a touchpad,
// a pen, the on-screen keyboard and Steam Input have no device handle, so
// that cannot be the test. Game controllers are polled through XInput, which
// Raw Input does not see. Only while something is held.

constexpr UINT kPcInputUpdate = WM_APP + 1;  ///< g_pc_input_wanted changed
DWORD g_pc_input_thread = 0;
std::atomic<bool> g_pc_input_wanted{false};

LRESULT CALLBACK PcInputWindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_INPUT) {
        // Mouse and keyboard only are registered, and both fit.
        RAWINPUT raw{};
        UINT size = sizeof(raw);
        if (GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT, &raw, &size,
                            sizeof(RAWINPUTHEADER)) != static_cast<UINT>(-1)
            && solstream::IsPcPress(raw)) {
            solstream::g_pc_input_at.store(GetTickCount64());
        }
    }
    // WM_INPUT too: it frees what Windows kept for the message.
    return DefWindowProcW(window, message, wparam, lparam);
}

/// Start or stop hearing about the PC's mice and keyboards, wherever the
/// focus is.
bool WatchPcInput(HWND window, bool on) {
    RAWINPUTDEVICE devices[2] = {};
    devices[0].usUsagePage = 0x01;  // generic desktop
    devices[0].usUsage = 0x02;      // mouse
    devices[1].usUsagePage = 0x01;
    devices[1].usUsage = 0x06;      // keyboard
    for (RAWINPUTDEVICE& device : devices) {
        device.dwFlags = on ? RIDEV_INPUTSINK : RIDEV_REMOVE;
        device.hwndTarget = on ? window : nullptr;
    }
    return RegisterRawInputDevices(devices, 2, sizeof(RAWINPUTDEVICE)) != FALSE;
}

/// The PC's game controllers, looked at every kPadPollMs while the PC's input
/// is heard. XInput is loaded when first wanted, and a PC without it simply
/// has no controllers here. A slot with nothing in it is the slow call, so it
/// is asked again only every kPadRescanMs.
class PadPoller {
public:
    static constexpr DWORD kPadPollMs = 100;
    static constexpr ULONGLONG kPadRescanMs = 2000;

    /// Look at every controller; true when someone used one.
    bool Poll(ULONGLONG now) {
        if (!Load()) {
            return false;
        }
        if (now >= rescan_at_) {
            rescan_at_ = now + kPadRescanMs;
            for (bool& empty : empty_) {
                empty = false;
            }
        }
        bool used = false;
        for (DWORD i = 0; i < XUSER_MAX_COUNT; ++i) {
            if (empty_[i]) {
                continue;
            }
            XINPUT_STATE state{};
            const DWORD result = get_state_(i, &state);
            if (result == ERROR_DEVICE_NOT_CONNECTED) {
                empty_[i] = true;
            }
            used = solstream::PadUsed(slots_[i], result == ERROR_SUCCESS, state) || used;
        }
        return used;
    }

    /// Forget what the controllers looked like: on watching again, a button
    /// held meanwhile is not news.
    void Forget() {
        for (solstream::PadSlot& slot : slots_) {
            slot = solstream::PadSlot{};
        }
        rescan_at_ = 0;
    }

private:
    using GetState = DWORD(WINAPI*)(DWORD, XINPUT_STATE*);

    bool Load() {
        if (!tried_) {
            tried_ = true;
            HMODULE library = LoadLibraryExW(L"xinput1_4.dll", nullptr,
                                             LOAD_LIBRARY_SEARCH_SYSTEM32);
            if (!library) {
                library = LoadLibraryExW(L"xinput9_1_0.dll", nullptr,
                                         LOAD_LIBRARY_SEARCH_SYSTEM32);
            }
            if (library) {
                get_state_ = reinterpret_cast<GetState>(
                    reinterpret_cast<void*>(GetProcAddress(library, "XInputGetState")));
            }
            if (!get_state_) {
                Log("[follow] XInput is not here; game controllers at the PC are not heard");
            }
        }
        return get_state_ != nullptr;
    }

    bool tried_ = false;
    GetState get_state_ = nullptr;
    solstream::PadSlot slots_[XUSER_MAX_COUNT];
    bool empty_[XUSER_MAX_COUNT] = {};
    ULONGLONG rescan_at_ = 0;
};

DWORD WINAPI PcInputThreadProc(void*) {
    WNDCLASSW window_class{};
    window_class.lpfnWndProc = PcInputWindowProc;
    window_class.hInstance = GetModuleHandleW(nullptr);
    window_class.lpszClassName = L"SolStreamPcInput";
    RegisterClassW(&window_class);
    // Message-only: never listed, shown or captured.
    HWND window = CreateWindowExW(0, window_class.lpszClassName, L"", 0, 0, 0, 0, 0,
                                  HWND_MESSAGE, nullptr, window_class.hInstance, nullptr);
    if (!window) {
        Log("[follow] could not make a window to hear the PC's own input on (error %lu); "
            "windows the Mac's clicks open in other programs are not told to it",
            GetLastError());
    }
    MSG msg;
    // The queue first, so an update posted from here on is not lost; then the
    // wish as it is, for one posted before.
    PeekMessageW(&msg, nullptr, 0, 0, PM_NOREMOVE);
    PostThreadMessageW(GetCurrentThreadId(), kPcInputUpdate, 0, 0);
    bool watching = false;
    PadPoller pads;
    ULONGLONG polled_at = 0;
    for (;;) {
        MsgWaitForMultipleObjects(0, nullptr, FALSE,
                                  watching ? PadPoller::kPadPollMs : INFINITE, QS_ALLINPUT);
        while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                return 0;
            }
            if (!msg.hwnd && msg.message == kPcInputUpdate) {
                const bool want = g_pc_input_wanted.load();
                if (want != watching) {
                    if (window && WatchPcInput(window, want)) {
                        watching = want;
                    } else if (want) {
                        Log("[follow] could not hear the PC's own input (error %lu); windows "
                            "the Mac's clicks open in other programs are not told to it",
                            GetLastError());
                    } else {
                        watching = false;
                    }
                    // From now, and only once it took: until the PC has been
                    // heard for a while, its being quiet says nothing.
                    solstream::g_pc_watching_since.store(watching ? GetTickCount64() : 0);
                    pads.Forget();
                }
                continue;
            }
            DispatchMessageW(&msg);
        }
        const ULONGLONG now = GetTickCount64();
        if (watching && now - polled_at >= PadPoller::kPadPollMs) {
            polled_at = now;
            if (pads.Poll(now)) {
                solstream::g_pc_input_at.store(now);
            }
        }
    }
}


/// Hear the PC's own input while something is held, and not otherwise: a game
/// played at the PC sends a thousand mouse events a second. Watcher thread.
void UpdatePcInputWatch(bool holding) {
    if (g_pc_input_wanted.exchange(holding) == holding && g_pc_input_thread) {
        return;
    }
    if (!g_pc_input_thread) {
        if (!holding) {
            return;
        }
        HANDLE thread =
            CreateThread(nullptr, 0, PcInputThreadProc, nullptr, 0, &g_pc_input_thread);
        if (thread) {
            CloseHandle(thread);
        }
        return;  // it reads the wish as it starts
    }
    PostThreadMessageW(g_pc_input_thread, kPcInputUpdate, 0, 0);
}

struct StrandedSearch {
    std::vector<HWND> found;
    RECT capture{};
    /// The streamed windows, copied out of their slots once per search rather
    /// than with the lock taken for every window on the desktop.
    std::vector<solstream::StreamedWindow> streamed;
};

BOOL CALLBACK StrandedProc(HWND window, LPARAM param) {
    auto* search = reinterpret_cast<StrandedSearch*>(param);
    // Before anything is skipped: EnumWindows goes from the top of the
    // z-order down, and what comes after a streamed window is behind it.
    solstream::NoteMet(window, search->streamed);

    if (!IsWindowVisible(window) || IsIconic(window)) {
        return TRUE;
    }
    // Titled only. A person can act on a window they can name, and this is the
    // line that separates the Windows Security dialog — which they need — from
    // the shell's untitled modal dimmer behind it, which is a full-screen sheet
    // there is no point carrying anywhere.
    wchar_t titled[2] = {};
    if (InternalGetWindowText(window, titled, 2) == 0) {
        return TRUE;
    }
    const LONG_PTR ex_style = GetWindowLongPtrW(window, GWL_EXSTYLE);
    if (ex_style & WS_EX_TRANSPARENT) {
        return TRUE;  // click-through overlay; moving it would break it
    }
    if (IsCloaked(window)) {
        return TRUE;
    }
    // The shell's own furniture exists on every display and belongs to none.
    char cls[64] = {0};
    GetClassNameA(window, cls, sizeof(cls) - 1);
    for (const char* shell : {"Progman", "WorkerW", "Shell_TrayWnd",
                              "Shell_SecondaryTrayWnd", "SHELLDLL_DefView"}) {
        if (std::strcmp(cls, shell) == 0) {
            return TRUE;
        }
    }

    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    if (pid == GetCurrentProcessId()) {
        return TRUE;
    }
    RECT rect{};
    if (!GetWindowRect(window, &rect) || rect.right <= rect.left || rect.bottom <= rect.top) {
        return TRUE;
    }
    // The streamed windows live on this display on purpose, and so do their own
    // menus and dialogs — those reach the user through the video, as part of the
    // application they are looking at. Including the ones another process puts
    // up for it, which say so by their owner; see stranded.h.
    std::vector<solstream::OwnerLink> owners;
    for (HWND owner = GetWindow(window, GW_OWNER); owner && owners.size() < 8;
         owner = GetWindow(owner, GW_OWNER)) {
        solstream::OwnerLink link;
        link.window = owner;
        GetWindowThreadProcessId(owner, &link.pid);
        owners.push_back(link);
    }
    if (solstream::PartOfTheStream(window, pid, owners, rect, (ex_style & WS_EX_TOPMOST) != 0,
                                   search->streamed)) {
        return TRUE;
    }
    // By its middle, so a dialog straddling the edge of two displays is judged
    // by where it mostly is rather than by one stray corner.
    const POINT middle{(rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2};
    if (!PtInRect(&search->capture, middle)) {
        return TRUE;
    }

    if (std::find(g_rescued.begin(), g_rescued.end(), window) != g_rescued.end()) {
        return TRUE;
    }
    search->found.push_back(window);
    return TRUE;
}

/// Whether a window on the capture display is about to be put back by itself.
///
/// A stream that ends lets go of its windows first and gives them back one by
/// one, and until its turn each looks stranded. Carried off here meanwhile, one
/// ended up in the middle of the main monitor and not where it had been, with
/// nothing to put that right.
bool RestoreToCome(HWND window) {
    const uint64_t id = IdFromWindow(window);
    EnterCriticalSection(&g_lock_cs);
    const ULONGLONG now = GetTickCount64();
    const bool to_come = solstream::RestoreToCome(
        g_left_behind, g_restoring_windows, id,
        g_owed_retry_at != 0
            || solstream::PassUnderWay(g_release_passes > 0, g_release_pass_at, now)
            || solstream::PassUnderWay(g_owed_pass_running.load(), g_owed_pass_at.load(), now));
    LeaveCriticalSection(&g_lock_cs);
    return to_come;
}

/// Carry anything that is not ours off the capture display and onto a monitor.
///
/// The capture display has no panel. SolStream created it so that a streamed
/// application could sit somewhere nothing else would ever cover it — and the
/// consequence nobody planned for is that anything Windows puts there is
/// invisible to the person at the PC. A Windows Firewall prompt landed on it and
/// stayed unanswered for days: absent from every monitor, and present in the
/// video only when it happened to overlap the crop. Its system-modal dimmer took
/// every click meanwhile, so the streamed application looked perfectly healthy
/// and completely dead.
///
/// Moving it is not answering it. Whatever the dialog asks stays the user's
/// decision — this only puts the question somewhere they can read it.
void RescueStrandedWindows() {
    if (!g_capture_visibility.invisible) {
        return;
    }
    // Only windows still about. Kept for good, the list filled at 64 and every
    // later stranded window went unrescued; and a handle Windows gave to a
    // new window was skipped as if that window had been rescued already.
    g_rescued.erase(std::remove_if(g_rescued.begin(), g_rescued.end(),
                                   [](HWND rescued) { return !IsWindow(rescued); }),
                    g_rescued.end());
    StrandedSearch search;
    search.capture = g_capture_visibility.capture;
    const RECT rescue_to = g_capture_visibility.rescue_to;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (g_locks[i].active) {
            solstream::StreamedWindow slot;
            slot.window = g_locks[i].window;
            slot.pid = g_locks[i].pid;
            slot.desired = g_locks[i].desired;
            slot.held = g_locks[i].geometry_locked;
            search.streamed.push_back(slot);
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    EnumWindows(StrandedProc, reinterpret_cast<LPARAM>(&search));

    for (HWND window : search.found) {
        // Asked in this order: given back since it was found, it is owed
        // nothing any more, and is where it belongs.
        RECT rect{};
        if (RestoreToCome(window) || !GetWindowRect(window, &rect)
            || !solstream::MiddleInside(rect, search.capture)) {
            continue;
        }
        const LONG width = rect.right - rect.left;
        const LONG height = rect.bottom - rect.top;
        LONG x = rescue_to.left + ((rescue_to.right - rescue_to.left) - width) / 2;
        LONG y = rescue_to.top + ((rescue_to.bottom - rescue_to.top) - height) / 2;
        if (x < rescue_to.left) { x = rescue_to.left; }
        if (y < rescue_to.top) { y = rescue_to.top; }

        // No activation. A modal dialog already holds the input queue, and
        // taking the foreground out from under whatever the user is typing into
        // would be its own bug.
        // Asynchronous: the dialog belongs to another process, nothing below
        // measures where it went, and a hung one must not hang the watcher.
        if (Unresponsive(window)
            || !SetWindowPos(window, nullptr, x, y, 0, 0,
                             SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
                             | SWP_ASYNCWINDOWPOS)) {
            continue;
        }
        if (g_rescued.size() < 64) {
            g_rescued.push_back(window);
        }
        const std::string title = WindowTitleForLog(window);
        Log("[rescue] \"%s\" opened on the capture display, where no monitor shows "
            "it; moved it to the main display", title.empty() ? "(untitled)" : title.c_str());
    }
}

/// One for each slot of g_locks. Watcher thread only.
solstream::OcclusionState g_occlusion[kMaxLocks];

/// Say when a window belonging to something else is sitting on top of the one
/// being streamed.
///
/// The user can see it — it is inside the captured rectangle, so it arrives in
/// the video — but seeing it explains nothing. A Windows Security prompt landing
/// on the streamed window is system-modal: it takes every click aimed anywhere
/// near it, and the application behind carries on looking perfectly normal and
/// completely dead. That failure cost days here, on this machine, before anyone
/// worked out what it was.
///
/// Hit-testing, not enumeration. Two earlier attempts went through the visible
/// window list and both failed: a heuristic about layered windows that take
/// focus misfired on an ordinary application, and a check for the system dimmer
/// by class name never fired at all, because the enumeration does not see the
/// window `WindowFromPoint` returns. So ask the question Windows itself answers
/// when it routes a click, at points inside the streamed window.
///
/// It also gets the hard case right for free: `WindowFromPoint` skips windows
/// that are disabled or `WS_EX_TRANSPARENT`, which is exactly the screen-wide
/// click-through overlay that made the heuristic version unusable.
///
/// Windows of the streamed application itself are not occluders. Its menus, its
/// combo drop-downs, its tooltips and its own dialogs are all separate top-level
/// windows, and every one of them would otherwise be reported as something
/// covering the application — which, to the person who just opened the menu, it
/// plainly is not.
///
/// Nor is anything an occluder of a window that is not on the screen itself:
/// see CanBeCovered.
void ReportOcclusion() {
    for (int i = 0; i < kMaxLocks; ++i) {
        HWND window = nullptr;
        RECT rect{};
        DWORD owner = 0;
        uint64_t generation = 0;
        EnterCriticalSection(&g_lock_cs);
        if (g_locks[i].active) {
            window = g_locks[i].window;
            rect = g_locks[i].desired;
            owner = g_locks[i].pid;
            generation = g_locks[i].generation;
        }
        LeaveCriticalSection(&g_lock_cs);
        if (!window) {
            g_occlusion[i] = solstream::OcclusionState{};
            continue;
        }
        if (g_occlusion[i].generation != generation) {
            g_occlusion[i] = solstream::OcclusionState{};
            g_occlusion[i].generation = generation;
        }

        const LONG width = rect.right - rect.left;
        const LONG height = rect.bottom - rect.top;
        if (width <= 0 || height <= 0) {
            continue;
        }
        // Five points rather than one: a dialog centred on the window covers the
        // middle, and one docked to a corner covers no sample taken only there.
        const POINT samples[5] = {
            {rect.left + width / 2, rect.top + height / 2},
            {rect.left + width / 4, rect.top + height / 4},
            {rect.left + width * 3 / 4, rect.top + height / 4},
            {rect.left + width / 4, rect.top + height * 3 / 4},
            {rect.left + width * 3 / 4, rect.top + height * 3 / 4},
        };

        HWND found = nullptr;
        const bool there = solstream::CanBeCovered(IsWindowVisible(window) != FALSE,
                                                   IsIconic(window) != FALSE);
        for (const POINT& point : samples) {
            if (!there) {
                break;
            }
            HWND hit = WindowFromPoint(point);
            if (!hit) {
                continue;
            }
            HWND root = GetAncestor(hit, GA_ROOT);
            if (root == window) {
                continue;
            }
            DWORD hit_pid = 0;
            GetWindowThreadProcessId(root, &hit_pid);
            if (hit_pid == owner || hit_pid == GetCurrentProcessId()) {
                continue;
            }
            found = root;
            break;
        }

        if (!solstream::NextOcclusion(g_occlusion[i], found)) {
            continue;
        }

        // Read wide and converted, because the title goes to the Mac: the ANSI
        // calls answer in the PC's code page, and a French "Sécurité Windows"
        // or an em dash in a browser tab became a byte the Mac would not parse,
        // which cost the whole session at the very moment this push exists to
        // explain.
        std::string title;
        std::string cls;
        if (found) {
            wchar_t wide_title[128] = {};
            wchar_t wide_class[64] = {};
            GetWindowTextW(found, wide_title, 128);
            GetClassNameW(found, wide_class, 64);
            title = ToUtf8(wide_title);
            cls = ToUtf8(wide_class);
            Log("[occlusion] [%s] \"%s\" is on top of the streamed window",
                cls.empty() ? "?" : cls.c_str(), title.empty() ? "(untitled)" : title.c_str());
        } else {
            Log("[occlusion] %s", there ? "the streamed window is clear again"
                                        : "the streamed window is minimised or hidden, so "
                                          "nothing is on top of it");
        }

        // Empty means "nothing is on top any more", and it has to stay empty
        // when there is no window: naming the absence would leave the Mac
        // showing a warning that never goes away.
        //
        // Otherwise the important case is an untitled one — the shell's modal
        // dimmer has no title at all — so it needs a name, and its class is
        // not it. "Shell_SystemDim is in front" tells a person nothing; "a
        // Windows dialog is in front" tells them why their clicks are going
        // nowhere, which is the whole reason for saying anything.
        std::string by;
        if (found) {
            by = title;
            if (by.empty()) {
                by = (cls.rfind("Shell_System", 0) == 0 || cls == "#32770")
                     ? "a Windows dialog"
                     : "another window";
            }
        }
        PushLine("{\"type\":\"occluded\",\"id\":" + std::to_string(IdFromWindow(window))
                 + ",\"by\":\"" + JsonEscape(by) + "\"}");
    }
}

/// Say so when something on this PC takes the keyboard away from the window
/// being streamed.
///
/// The host injects keystrokes into whatever holds the foreground *here*, not
/// into the window the Mac is showing. So a window that quietly takes the
/// foreground does not merely look wrong — it silently receives everything the
/// user types at their Mac, while the stream carries on looking perfect and
/// completely unresponsive. Nothing in the video says why.
///
/// Only reports changes: the foreground is sampled every watcher tick, and a
/// line per tick would bury the log.
void ReportForegroundThief() {
    HWND foreground = GetForegroundWindow();
    static HWND reported = nullptr;
    if (foreground == reported) {
        return;
    }

    bool streaming = false;
    const bool ours = HeldWindow(foreground, &streaming);
    if (!streaming) {
        return;
    }

    reported = foreground;
    if (ours) {
        Log("[focus] the streamed window has the keyboard");
        return;
    }

    std::string cls;
    std::string title;
    if (foreground) {
        cls = WindowClassForLog(foreground);
        title = WindowTitleForLog(foreground);
    }
    Log("[focus] \"%s\" [%s] took the keyboard from the streamed window;"
        " typing at the Mac is going there instead",
        title.empty() ? "(untitled)" : title.c_str(), cls.empty() ? "?" : cls.c_str());
}

/// The name a person knows a window's app by, for the Mac: "Firefox", from the
/// description in its program file. Not the window's title, which for a
/// browser is the page. A program that says nothing about itself goes by its
/// file name, as does one on a network share, and a window whose process cannot
/// be read by its title. With `another`, "another Firefox window".
std::string AppNameForMac(HWND window, bool another) {
    const std::string cls = WindowClassForLog(window);
    std::string name = solstream::ShellPlace(cls);
    if (!name.empty()) {
        return name;
    }
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    wchar_t path[MAX_PATH] = {};
    if (HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) {
        DWORD length = MAX_PATH;
        if (!QueryFullProcessImageNameW(process, 0, path, &length)) {
            path[0] = 0;
        }
        CloseHandle(process);
    }
    const wchar_t* slash = wcsrchr(path, L'\\');
    std::wstring file = slash ? slash + 1 : path;
    // One process that holds the windows of every Store app: the title is the
    // app's name.
    if (!file.empty() && _wcsicmp(file.c_str(), L"ApplicationFrameHost.exe") != 0) {
        if (_wcsicmp(file.c_str(), L"StartMenuExperienceHost.exe") == 0
            || _wcsicmp(file.c_str(), L"SearchHost.exe") == 0) {
            return "the Start menu";
        }
        // System.FileDescription, spelled out for the reason above
        // kAppUserModelIdKey.
        static constexpr PROPERTYKEY kFileDescription = {
            {0x0CEF7D53, 0xFA64, 0x11D1, {0xA2, 0x03, 0x00, 0x00, 0xF8, 0x1F, 0xED, 0xEE}}, 3};
        const HRESULT com =
            CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
        IShellItem2* item = nullptr;
        if (solstream::IsOnThisPc(path)
            && SUCCEEDED(SHCreateItemFromParsingName(path, nullptr, IID_PPV_ARGS(&item))) && item) {
            wchar_t* described = nullptr;
            if (SUCCEEDED(item->GetString(kFileDescription, &described)) && described) {
                name = ToUtf8(described);
            }
            CoTaskMemFree(described);
            item->Release();
        }
        if (SUCCEEDED(com)) {
            CoUninitialize();
        }
        if (name.empty()) {
            const size_t dot = file.rfind(L'.');
            name = ToUtf8(dot == std::wstring::npos ? file : file.substr(0, dot));
        }
        if (another) {
            name = "another " + name + " window";
        }
    }
    if (name.empty()) {
        name = WindowTitleForLog(window);
    }
    return name.empty() ? "another window" : name;
}

/// Whose `window` is, with the keyboard; see WhereKeyboardGoes.
solstream::KeyboardGoes KeyboardGoesTo(HWND window) {
    bool belongs = HeldWindow(window, nullptr);
    HWND top = window;
    HWND owner = GetWindow(window, GW_OWNER);
    for (int depth = 0; owner && !belongs && depth < 16; ++depth) {
        belongs = HeldWindow(owner, nullptr);
        top = owner;
        owner = GetWindow(owner, GW_OWNER);
    }
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    RECT frame{};
    const bool topmost = (GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0
        && GetWindowRect(window, &frame);
    bool same = false;
    bool in_picture = false;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (pid != 0 && g_locks[i].active && g_locks[i].pid == pid) {
            same = true;
            in_picture = in_picture
                || (topmost && solstream::MiddleInside(frame, g_locks[i].desired));
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    return solstream::WhereKeyboardGoes(
        belongs, !solstream::ShellPlace(WindowClassForLog(window)).empty(), same,
        same && IsUserWindow(top), in_picture);
}

/// Tell the Mac when its typing goes to another app on this PC, and when it no
/// longer does. ReportForegroundThief puts every change in the log; this is
/// for the person typing, so it waits until the change has lasted.
void ReportKeyboardElsewhere() {
    static solstream::KeyboardHolder state;
    bool streaming = false;
    HWND front = GetForegroundWindow();
    HeldWindow(front, &streaming);
    // Nobody has it for a moment while it changes hands, and on the lock
    // screen or a UAC prompt, which `inputBlocked` tells: what was said stands.
    if (streaming && !front) {
        return;
    }
    const auto goes = streaming ? KeyboardGoesTo(front) : solstream::KeyboardGoes::ToStream;
    HWND other = goes == solstream::KeyboardGoes::ToStream ? nullptr : front;
    const LONG session = InterlockedCompareExchange(&g_cursor_generation, 0, 0);
    if (!solstream::NextKeyboardHolder(state, session, other)
        || (InterlockedCompareExchange(&g_push_features, 0, 0)
            & solstream::kPushKeyboardElsewhere) == 0) {
        return;
    }
    const std::string by =
        other ? AppNameForMac(other, goes == solstream::KeyboardGoes::ToSameApp) : std::string();
    if (PushLine("{\"type\":\"keyboardElsewhere\",\"by\":\"" + JsonEscape(by) + "\"}",
                 session, solstream::kPushKeyboardElsewhere)) {
        state.said = other;
    }
}

/// Say which window would receive a click at the pointer.
///
/// Diagnostic. Keystrokes go to whatever holds the FOCUS, but clicks go to
/// whatever is under the POINTER, so an invisible window over the tile breaks
/// the mouse while leaving the keyboard working perfectly. Reported only while
/// something is being streamed, and only when the TOP-LEVEL window under the
/// pointer changes: comparing the control under it logged a line for every
/// button and field the pointer crossed, each one a file open and close, and
/// rotated everything else out of the log within a session.
void ReportPointerTarget() {
    POINT cursor{};
    if (!GetCursorPos(&cursor)) {
        return;
    }
    HWND under = WindowFromPoint(cursor);
    HWND root = under ? GetAncestor(under, GA_ROOT) : nullptr;
    static HWND reported = nullptr;
    if (root == reported) {
        return;
    }

    bool streaming = false;
    const bool ours = HeldWindow(root, &streaming);
    if (!streaming) {
        return;
    }

    reported = root;
    std::string cls;
    std::string title;
    if (root) {
        cls = WindowClassForLog(root);
        title = WindowTitleForLog(root);
    }
    Log("[pointer] at %ld,%ld a click would go to [%s] \"%s\"%s",
        cursor.x, cursor.y, cls.empty() ? "?" : cls.c_str(),
        title.empty() ? "(untitled)" : title.c_str(),
        ours ? "" : "  <-- NOT the streamed window");
}

/// The watcher's two speeds. Fast while a window is held, because that is when
/// a window moving off its tile is a broken picture; slow otherwise, because
/// then its only jobs are carrying stranded dialogs off the capture display and
/// the picker's change notice, and neither is worth waking the CPU eight times a
/// second on an idle PC. A window-set change wakes it early (g_watcher_wake).
constexpr DWORD kWatchActiveMs = 120;
constexpr DWORD kWatchIdleMs = 1000;
/// Stranded-window rescue walks every window on the desktop, so it runs at the
/// idle rate even while the fast loop is running. A little under the idle
/// interval, so tick jitter cannot make it skip every other idle wake.
constexpr ULONGLONG kRescueIntervalMs = 900;

void RetryOwedRestoresIfDue();

/// How long the host leaves a window that has just gone full screen where the
/// app put it, for the Mac to follow and ask for a size.
constexpr ULONGLONG kFullScreenHoldMs = 3000;

/// Whether one of the streamed windows looks like an app in full screen now,
/// however it came to: also one that started out that way, or went before the
/// Mac connected, which WatchFullScreen has nothing to say about. An app drawn
/// without a caption counts while it fills the display, for want of a way to
/// tell. A change of the display's size would throw a game out of it.
bool StreamedAppIsFullScreen() {
    HWND windows[kMaxLocks] = {};
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        windows[i] = g_locks[i].active ? g_locks[i].window : nullptr;
    }
    LeaveCriticalSection(&g_lock_cs);
    for (HWND window : windows) {
        RECT bounds{};
        MONITORINFO monitor{};
        monitor.cbSize = sizeof(monitor);
        if (window && !IsIconic(window) && GetWindowRect(window, &bounds)
            && GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor)
            && solstream::LooksFullScreen(GetWindowLongPtrW(window, GWL_STYLE), bounds,
                                          monitor.rcMonitor)) {
            return true;
        }
    }
    return false;
}

/// Tell the Mac when the window in slot `i` goes full screen or comes out of it.
/// True while the window is to be left where the app put it, for the Mac to
/// follow. Nothing here messages the window, so a hung application cannot hold
/// the watcher.
bool WatchFullScreen(int i, HWND window, uint64_t generation) {
    const LONG_PTR style = GetWindowLongPtrW(window, GWL_STYLE);
    RECT bounds{};
    MONITORINFO monitor{};
    monitor.cbSize = sizeof(monitor);
    if (!GetWindowRect(window, &bounds)
        || !GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor)) {
        return false;
    }
    const ULONGLONG now = GetTickCount64();
    solstream::FullScreenChange change = solstream::FullScreenChange::None;
    bool waiting = false;
    EnterCriticalSection(&g_lock_cs);
    const bool ours = g_locks[i].active && g_locks[i].window == window
                   && g_locks[i].generation == generation;
    if (ours) {
        change = solstream::NextFullScreen(g_locks[i].full_screen, style, bounds,
                                           monitor.rcMonitor, g_locks[i].desired);
        waiting = solstream::WaitingForMac(g_locks[i].full_screen, now);
    }
    LeaveCriticalSection(&g_lock_cs);
    if (change == solstream::FullScreenChange::None) {
        return waiting;
    }
    const bool entered = change == solstream::FullScreenChange::Entered;
    Log("[agent] window %llu %s full screen", (unsigned long long) IdFromWindow(window),
        entered ? "went" : "came out of");
    // Not retried when it does not go: a Mac that cannot follow carries on as
    // before, and the next change says where things stand.
    const bool told = PushFeature(
        solstream::kPushFullScreen,
        "{\"type\":\"fullScreen\",\"id\":" + std::to_string(IdFromWindow(window))
            + ",\"on\":" + (entered ? "true" : "false") + "}");
    if (!entered || !told) {
        // A Mac that never heard is not coming: the window goes back on its tile.
        return false;
    }
    EnterCriticalSection(&g_lock_cs);
    if (g_locks[i].active && g_locks[i].window == window
        && g_locks[i].generation == generation && g_locks[i].full_screen.on) {
        g_locks[i].full_screen.hold_until = now + kFullScreenHoldMs;
    }
    LeaveCriticalSection(&g_lock_cs);
    return true;
}

UINT MonitorDpi(HMONITOR monitor);

/// Take over the size a fixed-size window in slot `i` gave itself, and tell the
/// Mac, whose window follows. True while the window is to be left alone. Only
/// for a Mac that understands: for any other it is put back, as it always was.
/// A resizable one, when it no longer goes as small as it is held.
bool WatchOwnSize(int i, HWND window, uint64_t generation, const RECT& now) {
    if ((InterlockedCompareExchange(&g_push_features, 0, 0) & solstream::kPushResized) == 0) {
        return false;
    }
    const UINT dpi = MonitorDpi(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST));
    solstream::OwnSize change = solstream::OwnSize::None;
    WindowLock& lock = g_locks[i];
    const auto ours = [&] {
        return lock.active && lock.window == window && lock.generation == generation
            && lock.geometry_locked && !lock.placing;
    };
    EnterCriticalSection(&g_lock_cs);
    const bool ask = ours() && solstream::RefusesHeldSize(lock.own_size, now, lock.desired, dpi);
    LeaveCriticalSection(&g_lock_cs);
    // Outside the lock: it waits on the application.
    POINT smallest = ask ? ClientSizeLimits(window).minimum : POINT{0, 0};
    // In real pixels, as the sizes are, should Windows be scaling it.
    const UINT own_dpi = ask ? GetDpiForWindow(window) : 0;
    if (own_dpi != 0 && dpi != 0 && dpi != own_dpi) {
        smallest = {MulDiv(smallest.x, dpi, own_dpi), MulDiv(smallest.y, dpi, own_dpi)};
    }
    EnterCriticalSection(&g_lock_cs);
    if (ours()) {
        change = ask && solstream::NeedsMoreThanHeld(now, lock.desired, smallest)
                     ? solstream::OwnSize::Taken
                 : lock.own_size.fixed
                     ? solstream::NextOwnSize(lock.own_size, now, lock.desired, dpi)
                     : solstream::OwnSize::None;
        if (change == solstream::OwnSize::Taken) {
            // Where the Mac put it, at its new size; moved back there, should
            // it have moved as well, at the next look.
            const SIZE size = solstream::SizeOf(now);
            lock.desired.right = lock.desired.left + size.cx;
            lock.desired.bottom = lock.desired.top + size.cy;
        }
    }
    LeaveCriticalSection(&g_lock_cs);
    if (change == solstream::OwnSize::Taken) {
        const SIZE size = solstream::SizeOf(now);
        Log("[watcher] window %llu made itself %ldx%ld", (unsigned long long) IdFromWindow(window),
            size.cx, size.cy);
        PushFeature(solstream::kPushResized,
                    "{\"type\":\"resized\",\"id\":" + std::to_string(IdFromWindow(window))
                        + ",\"w\":" + std::to_string(size.cx)
                        + ",\"h\":" + std::to_string(size.cy) + "}");
    }
    return change != solstream::OwnSize::None;
}

/// The window the watcher is moving right now, under g_lock_cs; null between
/// moves. Its moves take several calls into another process, and a restore
/// landing between two of them was undone by the next, leaving a window that
/// was owed nothing on the capture display.
HWND g_watcher_acting = nullptr;

/// Wait, briefly, for the watcher to finish with `window`.
void WaitForWatcher(HWND window) {
    for (int waited = 0; waited < 100; ++waited) {
        EnterCriticalSection(&g_lock_cs);
        const bool acting = g_watcher_acting == window;
        LeaveCriticalSection(&g_lock_cs);
        if (!acting) {
            return;
        }
        Sleep(10);
    }
    Log("[restore] the watcher did not let go of window %llu within a second",
        (unsigned long long) IdFromWindow(window));
}

std::string InputBlockedReason(std::string& app);

void GiveBackFrames();
void SettleMinimised();

/// Put a locked window back if anything moved or resized it, and everything
/// else that has to notice the desktop changing. Runs for the life of the host.
DWORD WINAPI WatcherProc(LPVOID) {
    DWORD interval = kWatchIdleMs;
    ULONGLONG rescued_at = 0;
    bool looked = false;
    ULONGLONG looked_at = 0;
    [[maybe_unused]] ULONGLONG released_at = 0;
    for (;;) {
        if (g_watcher_wake) {
            WaitForSingleObject(g_watcher_wake, interval);
        } else {
            Sleep(interval);
        }
        bool holding = false;
        for (int i = 0; i < kMaxLocks; ++i) {
            HWND window = nullptr;
            RECT desired{};
            uint64_t closed = 0;
            uint64_t generation = 0;
            EnterCriticalSection(&g_lock_cs);
            if (g_locks[i].active && SlotWindowGone(g_locks[i])) {
                // Release the slot here rather than through UnlockWindow: there
                // is no window left to give a frame, a placement or a z-order
                // back to, and holding the slot would keep this dead handle in
                // the way of the next application to be streamed.
                closed = IdFromWindow(g_locks[i].window);
                g_locks[i] = WindowLock{};
            } else if (g_locks[i].geometry_locked) {
                window = g_locks[i].window;
                desired = g_locks[i].desired;
                generation = g_locks[i].generation;
            }
            holding = holding || g_locks[i].active;
            LeaveCriticalSection(&g_lock_cs);
            if (closed != 0) {
                RecordOwedWindows();
                Log("[agent] tracked window %llu was closed", (unsigned long long) closed);
                NotifyWindowClosed(closed);
                continue;
            }
            if (!window) {
                continue;
            }
            // A minimised window is the user's business; leave it alone and let it
            // settle back when they restore it.
            if (IsIconic(window) || Unresponsive(window)) {
                continue;
            }
            if (WatchFullScreen(i, window, generation)) {
                // Left where the application put it for now: the Mac is going
                // full screen and will ask for a size of its own.
                continue;
            }
            const bool zoomed = IsZoomed(window) != FALSE;
            const RECT now = ClientAreaInScreen(window);
            solstream::OwnSizeWatch gone;  // should the slot be another's by now
            EnterCriticalSection(&g_lock_cs);
            const bool in_place =
                !zoomed && solstream::InPlace(g_locks[i].generation == generation
                                                  ? g_locks[i].own_size : gone,
                                              now, desired);
            LeaveCriticalSection(&g_lock_cs);
            if (in_place) {
                continue;
            }
            if (!zoomed && WatchOwnSize(i, window, generation, now)) {
                continue;
            }
            // Last look before moving anything. Everything above this line took
            // long enough for a `lock off` to have arrived, restored the window
            // and freed the slot -- and placing it now would undo that restore,
            // dragging a window the user has just got back onto a display that
            // is about to stop existing. Re-checking is cheap; holding the lock
            // across the calls above is not, because they block on another
            // process's message pump.
            //
            // The rectangle is re-read here as well as the tenancy, and for the
            // same reason. A `place` arriving in that gap calls SetLockedGeometry
            // -- it does not touch `generation`, because the tenancy has not
            // changed -- so the copy taken at the top of the loop is now the OLD
            // position, and placing it would drag the window straight back off
            // the tile the Mac has just moved it to. The Mac would then re-issue
            // the same `place`, and the two would fight at 120ms.
            bool still_ours = false;
            EnterCriticalSection(&g_lock_cs);
            still_ours = g_locks[i].active && g_locks[i].geometry_locked
                      && !g_locks[i].placing
                      && g_locks[i].window == window
                      && g_locks[i].generation == generation;
            if (still_ours) {
                desired = g_locks[i].desired;
                // Until the move is done: a release meanwhile waits for it
                // before restoring, rather than being undone by it.
                g_watcher_acting = window;
            }
            LeaveCriticalSection(&g_lock_cs);
            if (!still_ours) {
                continue;
            }
            if (zoomed) {
                // Un-maximised here, under the mark, and placed on the next
                // tick. Posted instead, the restore could land after a
                // release had put the window back, and un-maximise a window
                // that was maximised before the session.
                if (AnswersWithin(window, kWatcherAnswerMs)) {
                    ShowWindow(window, SW_RESTORE);
                }
            } else {
                // Said when it is news -- another window, or another place to
                // put it back to -- and otherwise once a minute: a window
                // pulled back over and over is a fight with the application,
                // and the log was silent about it, but a fight that lasts the
                // whole session must not fill the log either.
                static HWND said_window = nullptr;
                static RECT said_rect{};
                static ULONGLONG said_at = 0;
                const ULONGLONG tick = GetTickCount64();
                const bool news = window != said_window || !EqualRect(&desired, &said_rect);
                if (news || tick - said_at >= 60000) {
                    said_window = window;
                    said_rect = desired;
                    said_at = tick;
                    const std::string title = WindowTitleForLog(window);
                    Log("[watcher] \"%s\" was %ldx%ld at %ld,%ld; putting it back at "
                        "%ldx%ld at %ld,%ld",
                        title.empty() ? "(untitled)" : title.c_str(),
                        now.right - now.left, now.bottom - now.top, now.left, now.top,
                        desired.right - desired.left, desired.bottom - desired.top,
                        desired.left, desired.top);
                }
                PlaceClientArea(window, desired.left, desired.top,
                                desired.right - desired.left, desired.bottom - desired.top,
                                nullptr, nullptr, kWatcherAnswerMs);
            }
            EnterCriticalSection(&g_lock_cs);
            g_watcher_acting = nullptr;
            LeaveCriticalSection(&g_lock_cs);
        }
        // Each of these returns at once when nothing is held.
        ReportForegroundThief();
        ReportKeyboardElsewhere();
        ReportPointerTarget();
        ReportOcclusion();
        UpdateMouseFence(holding);
        UpdatePcInputWatch(holding);
        const ULONGLONG now = GetTickCount64();
#ifdef SOLSTREAM_MEDIA
        if (now - released_at >= 200 && solstream::media::AnyReleaseInDoubt()) {
            released_at = now;
            const auto reaches = [] {
                std::string app;
                return InputBlockedReason(app).empty();
            };
            if (reaches()) {
                solstream::media::LookAtReleasesInDoubt(reaches);
            }
        }
#endif
        const bool said_changed = g_displays_said_changed.exchange(false);
        if (said_changed || now - rescued_at >= kRescueIntervalMs) {
            rescued_at = now;
            if (!looked || said_changed || now - looked_at >= kDisplayLookMs) {
                looked = true;
                looked_at = now;
                LookAtDisplays();
            }
            RescueStrandedWindows();
        }
        RetryOwedRestoresIfDue();
        GiveBackFrames();
        SettleMinimised();
        NotifyWindowsChangedIfSettled();
        NotifyStreamedWindows();
        FollowNewWindows();
        interval = holding || g_window_set_dirty.load() ? kWatchActiveMs : kWatchIdleMs;
#ifdef SOLSTREAM_MEDIA
        if (solstream::media::AnyReleaseInDoubt()) {
            interval = kWatchActiveMs;
        }
#endif
    }
}

/// Started once, at startup, and never stopped: binding the agent's socket is
/// what makes Windows ask whether it may accept connections, and that prompt
/// lands on the capture display long before any Mac connects.
void StartWatcher() {
    g_watcher_wake = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    HANDLE thread = CreateThread(nullptr, 0, WatcherProc, nullptr, 0, nullptr);
    if (thread) {
        CloseHandle(thread);
    }
}

/// Find this window's slot, claiming a free one and recording how the window
/// looked first. Call with `g_lock_cs` held.
///
/// Recording happens here, once, rather than in each caller: `lock` and
/// `topmost` both change a window and both owe it a restore, and a window that
/// was only ever made topmost still has to come back down.
int ClaimSlot(HWND window) {
    if (solstream::RestoreInProgress(g_restoring_windows, IdFromWindow(window))) {
        return kClaimRestoreInProgress;
    }
    const int held = FindSlotLocked(window);
    if (held >= 0) {
        return held;
    }
    for (int i = 0; i < kMaxLocks; ++i) {
        if (g_locks[i].active) {
            continue;
        }
        g_locks[i] = WindowLock{};
        g_locks[i].window = window;
        g_locks[i].active = true;
        g_locks[i].generation = ++g_lock_generation;
        // The Mac has the title its window list gave it, and the app may have
        // changed it since -- "Loading…" as it opened, or anything while the
        // connection was away -- with nobody told: only a held window's
        // renames are. So it is told the title once as the hold begins; one it
        // has already changes nothing there.
        g_streamed_titles_dirty.store(true);
        GetWindowThreadProcessId(window, &g_locks[i].pid);
        g_locks[i].process_created = ProcessCreationTime(g_locks[i].pid);
        g_locks[i].saved_topmost =
            (GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0;
        // WINDOWPLACEMENT rather than GetWindowRect: it carries the restored
        // size *and* whether the window was maximised, so a window that was
        // full screen before the session goes back to full screen after it.
        g_locks[i].saved_placement.length = sizeof(WINDOWPLACEMENT);
        GetWindowPlacement(window, &g_locks[i].saved_placement);
        // Still owed from a host stopped by force: it is on the capture display
        // and stripped of its frame bits now, so how it looks is not how it
        // was. What that host wrote down is, and this slot owes it instead.
        solstream::OwedWindow owed;
        if (solstream::TakeOwed(g_left_behind, IdFromWindow(window), g_locks[i].pid,
                                g_locks[i].process_created, &owed)) {
            g_locks[i].saved_placement = owed.placement;
            g_locks[i].saved_topmost = owed.topmost;
            g_locks[i].removed_style = (LONG_PTR) owed.removed_style & kLockedStyleBits;
        }
        return i;
    }
    return -1;
}

/// When this PC last started, in seconds of the system clock; see BootSecond.
uint64_t ThisBootSecond() {
    FILETIME now{};
    GetSystemTimeAsFileTime(&now);
    return solstream::BootSecond(
        (static_cast<uint64_t>(now.dwHighDateTime) << 32) | now.dwLowDateTime,
        GetTickCount64());
}

/// Where a host writes down the windows it owes a restore.
std::wstring OwedWindowsPath() {
    static const std::wstring path = LocalDataPath(L"owed-windows.txt");
    return path;
}

/// The slot's tenancy also versions its recovery debt, so stale startup work
/// cannot delete a newer session's entry for the same handle.
solstream::OwedWindow OwedForRestore(const WindowLock& saved) {
    solstream::OwedWindow entry;
    entry.window = IdFromWindow(saved.window);
    entry.pid = saved.pid;
    entry.process_created = saved.process_created;
    entry.removed_style = (uint64_t) saved.removed_style;
    entry.topmost = saved.saved_topmost;
    entry.placement = saved.saved_placement;
    entry.revision = saved.generation;
    return entry;
}

/// Write down every window this host owes a restore, as the slots say now.
///
/// For the next host, should this one be killed before it can give them back
/// itself: see window_restore.h. Called after every claim and release, and
/// before the change the claim is for -- a resize border taken away before it
/// is written down is one a kill at that moment loses for good. The snapshot is
/// taken inside the same lock as the write, so two threads writing at once can
/// only ever leave the later state on disk.
void RecordOwedWindows() {
    EnterCriticalSection(&g_owed_cs);
    solstream::OwedRecord owed;
    owed.boot = ThisBootSecond();
    owed.written = GetTickCount64();
    std::vector<solstream::OwedWindow> held;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        // A window whose process could not be identified is not written down:
        // the next host could not tell it from another one with its handle.
        if (!g_locks[i].active || g_locks[i].process_created == 0) {
            continue;
        }
        // The revision it carries is never written down.
        held.push_back(OwedForRestore(g_locks[i]));
    }
    // A closed window is owed nothing. One whose process cannot be identified
    // stays owed in this host's memory, but is not safe to persist for another.
    g_left_behind.erase(
        std::remove_if(g_left_behind.begin(), g_left_behind.end(),
                       [](const solstream::OwedWindow& entry) {
                           return !IsWindow(reinterpret_cast<HWND>(
                               static_cast<uintptr_t>(entry.window)));
                       }),
        g_left_behind.end());
    std::vector<solstream::OwedWindow> persistent;
    for (const solstream::OwedWindow& entry : g_left_behind) {
        if (entry.process_created != 0) {
            persistent.push_back(entry);
        }
    }
    owed.windows = solstream::OwedToWrite(held, persistent);
    LeaveCriticalSection(&g_lock_cs);
    static bool complained = false;
    if (!solstream::SaveOwedWindows(OwedWindowsPath(), owed) && !complained) {
        complained = true;
        Log("[restore] could not write down the windows owed a restore; a host "
            "stopped by force would leave them where they are");
    }
    LeaveCriticalSection(&g_owed_cs);
}

/// Wait, briefly, for an older session's restore of this window to finish; see
/// kRestoreWaitMs. On the command thread, and holding no lock while it sleeps,
/// so the restore it waits for can finish. True when no restore holds it now.
bool WaitForRestoreToFinish(HWND window) {
    const uint64_t id = IdFromWindow(window);
    auto restoring = [id] {
        EnterCriticalSection(&g_lock_cs);
        const bool busy = solstream::RestoreInProgress(g_restoring_windows, id);
        LeaveCriticalSection(&g_lock_cs);
        return busy;
    };
    if (!restoring()) {
        return true;
    }
    const ULONGLONG start = GetTickCount64();
    const bool finished = solstream::WaitWhileBusy(
        restoring, [] { return (uint64_t) GetTickCount64(); },
        [](uint32_t ms) { Sleep(ms); },
        solstream::kRestoreWaitMs, solstream::kRestoreWaitStepMs);
    Log("[restore] window %llu was still being given back; %s after %llu ms",
        (unsigned long long) id, finished ? "done" : "gave up waiting",
        (unsigned long long) (GetTickCount64() - start));
    return finished;
}

/// Take away a window's ability to be resized from the host side.
bool LockWindow(HWND window) {
    if (!AnswersWithin(window, kCommandAnswerMs)) {
        return false;
    }
    EnterCriticalSection(&g_lock_cs);
    const int slot = ClaimSlot(window);
    LeaveCriticalSection(&g_lock_cs);
    if (slot < 0) {
        return false;
    }
    RecordOwedWindows();

    // Un-maximise only now that the placement is recorded, or the restore would
    // believe the window had always been this size. Synchronous, because the
    // client area is measured next.
    const bool was_zoomed = IsZoomed(window) != FALSE;
    if (was_zoomed) {
        ShowWindow(window, SW_RESTORE);
        // Carried back across displays at another scaling, it is still laying
        // itself out when ShowWindow returns; see the same wait in `place`.
        DWORD_PTR ignored = 0;
        SendMessageTimeoutW(window, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 150, &ignored);
    }

    // Against the style as it is now -- after the restore above -- and only the
    // two frame bits. See kLockedStyleBits.
    const LONG_PTR current = GetWindowLongPtrW(window, GWL_STYLE);
    const LONG_PTR removing = current & kLockedStyleBits;

    EnterCriticalSection(&g_lock_cs);
    // The lock was released across the un-maximise above, so re-establish that
    // this slot is still this window's.
    if (!g_locks[slot].active || g_locks[slot].window != window) {
        LeaveCriticalSection(&g_lock_cs);
        return false;
    }
    g_locks[slot].geometry_locked = true;
    // Where the window is -- unless the restore above just moved it, back to
    // its pre-maximise rectangle on another display. Holding THAT is what left
    // Firefox at 16,3 on the real monitor while the Mac streamed an empty
    // virtual display: the watcher kept it there and every later `place` lost
    // to it. A `place` has already said where it belongs; the watcher puts it
    // there on its next pass. See HoldsWherePlaced for when else.
    const RECT& placed = g_locks[slot].desired;
    const bool has_place = placed.right > placed.left && placed.bottom > placed.top;
    if (!solstream::HoldsWherePlaced(has_place, was_zoomed, g_locks[slot].place_owed,
                                     IsIconic(window) != FALSE)) {
        g_locks[slot].desired = ClientAreaInScreen(window);
    }
    g_locks[slot].removed_style |= removing;
    LeaveCriticalSection(&g_lock_cs);
    RecordOwedWindows();

    if (removing != 0) {
        SetWindowLongPtrW(window, GWL_STYLE, current & ~kLockedStyleBits);
        // SWP_FRAMECHANGED makes the window recompute its non-client area;
        // without it the border is gone in style only and still drag-resizes.
        SetWindowPos(window, nullptr, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
                     | SWP_FRAMECHANGED);
    }
    return true;
}

/// Give one window back what the agent took. The outcome says whether its
/// recovery record can be forgotten or needs another attempt later.
solstream::RestoreOutcome RestoreWindow(const WindowLock& saved) {
    HWND window = saved.window;
    if (!window || !IsWindow(window)) {
        return solstream::RestoreOutcome::Gone;
    }
    // IsWindow can come back true for a recycled handle. The pid and process
    // start keep a dead application's state off an unrelated window.
    if (saved.pid != 0) {
        DWORD owner = 0;
        GetWindowThreadProcessId(window, &owner);
        if (owner != saved.pid) {
            return solstream::RestoreOutcome::Gone;
        }
    }
    if (saved.process_created != 0) {
        const uint64_t created = ProcessCreationTime(saved.pid);
        if (created == 0) {
            return solstream::RestoreOutcome::Retry;
        }
        if (created != saved.process_created) {
            return solstream::RestoreOutcome::Gone;
        }
    }
    // A hung application would hang this thread -- which on disconnect is the
    // cleanup that frees the client slot. Leaving its frame and placement as
    // they are is the lesser harm, and said.
    if (Unresponsive(window)) {
        Log("[agent] window %llu is not responding; left as it is rather than "
            "restored", (unsigned long long) IdFromWindow(window));
        return solstream::RestoreOutcome::Retry;
    }

    if (saved.removed_style != 0) {
        const LONG_PTR current = GetWindowLongPtrW(window, GWL_STYLE);
        SetWindowLongPtrW(window, GWL_STYLE, current | saved.removed_style);
        if (solstream::FrameLostAgain(saved.full_screen, current)) {
            EnterCriticalSection(&g_lock_cs);
            if (g_frames_owed.size() < 32) {
                g_frames_owed.push_back({window, saved.pid, saved.removed_style});
            }
            LeaveCriticalSection(&g_lock_cs);
        }
    }
    // Drop back out of the always-on-top band unless the window was already in
    // it: left set, the window floats above everything the user does next with
    // no visible cause. Asynchronous, because nothing measures it.
    //
    // A refusal is said, but does not make the restore owed again: the frame
    // and place below are given back regardless, and a restore tried again
    // later would put the window back where it was before the session, over
    // wherever the user has moved it since.
    const bool z_order_failed =
        SetWindowPos(window, saved.saved_topmost ? HWND_TOPMOST : HWND_NOTOPMOST,
                     0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED
                     | SWP_ASYNCWINDOWPOS) == FALSE;
    const DWORD z_order_error = z_order_failed ? GetLastError() : 0;
    // And put it back where it was. Managed windows are parked on the virtual
    // display, whose origin sits off the side of the real desktop, so a window
    // left at those coordinates is not merely misplaced -- it is invisible, on
    // a monitor that stops existing when the session ends.
    //
    // Asked again when it does not land there: see window_restore.h. The move
    // off the 200% capture display makes a DPI-aware window rescale itself by
    // the ratio of the two scalings AFTER taking the size it is given, so one
    // SetWindowPlacement put File Explorer back at 0.625 of its size on a 125%
    // monitor -- and the next session opened at that size, and shrank it again.
    //
    // And never shown by it: a window its application hid while it was ours --
    // closed to the tray -- is given its place back hidden. See
    // PlacementForRestore.
    if (saved.saved_placement.length == sizeof(WINDOWPLACEMENT)) {
        const bool visible = IsWindowVisible(window) != FALSE;
        const bool minimised = IsIconic(window) != FALSE;
        const WINDOWPLACEMENT placement =
            solstream::PlacementForRestore(saved.saved_placement, visible, minimised);
        // Or it was before the session, and is put back to that straight from
        // the capture display.
        if (minimised || (visible && saved.saved_placement.showCmd == SW_SHOWMINIMIZED)) {
            const UINT dpi = MonitorDpi(MonitorFromRect(&saved.saved_placement.rcNormalPosition,
                                                        MONITOR_DEFAULTTONEAREST));
            EnterCriticalSection(&g_lock_cs);
            if (g_places_owed.size() < 32) {
                g_places_owed.push_back({window, saved.pid, saved.saved_placement, dpi});
            }
            LeaveCriticalSection(&g_lock_cs);
        }
        bool matched = false;
        const int tries = solstream::RestorePlacement(
            placement,
            [window](const WINDOWPLACEMENT& placement) {
                return SetWindowPlacement(window, &placement) != FALSE;
            },
            [window](WINDOWPLACEMENT& placement) {
                return GetWindowPlacement(window, &placement) != FALSE;
            },
            &matched);
        if (tries == solstream::kRestorePlacementFailed) {
            Log("[restore] window %llu could not be put back; still owed its place",
                (unsigned long long) IdFromWindow(window));
            return solstream::RestoreOutcome::Retry;
        }
        const RECT& wanted = saved.saved_placement.rcNormalPosition;
        WINDOWPLACEMENT now{};
        now.length = sizeof(now);
        const bool read_back = GetWindowPlacement(window, &now) != FALSE;
        const RECT& got = now.rcNormalPosition;
        const std::string title = WindowTitleForLog(window);
        if (!read_back) {
            Log("[restore] \"%s\" asked back to %ldx%ld at %ld,%ld; where it settled "
                "could not be read (%d %s)",
                title.empty() ? "(untitled)" : title.c_str(),
                wanted.right - wanted.left, wanted.bottom - wanted.top,
                wanted.left, wanted.top, tries, tries == 1 ? "try" : "tries");
        } else if (matched) {
            Log("[restore] \"%s\" back at %ldx%ld at %ld,%ld (%d %s)%s",
                title.empty() ? "(untitled)" : title.c_str(),
                wanted.right - wanted.left, wanted.bottom - wanted.top,
                wanted.left, wanted.top, tries, tries == 1 ? "try" : "tries",
                visible ? "" : ", left hidden");
        } else {
            Log("[restore] \"%s\" asked back to %ldx%ld at %ld,%ld and settled at "
                "%ldx%ld at %ld,%ld after %d %s%s",
                title.empty() ? "(untitled)" : title.c_str(),
                wanted.right - wanted.left, wanted.bottom - wanted.top,
                wanted.left, wanted.top,
                got.right - got.left, got.bottom - got.top, got.left, got.top,
                tries, tries == 1 ? "try" : "tries", visible ? "" : ", left hidden");
        }
    }
    if (z_order_failed) {
        Log("[restore] window %llu could not be put back in its place in the "
            "window order (%lu); its frame and place are back",
            (unsigned long long) IdFromWindow(window), z_order_error);
    }
    return solstream::RestoreOutcome::Restored;
}

/// Give windows released in full screen their frame bits once more, now they
/// have come out of it; see FrameLostAgain. Watcher thread.
void GiveBackFrames() {
    std::vector<FrameOwed> owed;
    EnterCriticalSection(&g_lock_cs);
    owed.swap(g_frames_owed);
    LeaveCriticalSection(&g_lock_cs);
    if (owed.empty()) {
        return;
    }
    for (size_t i = owed.size(); i-- > 0;) {
        HWND window = owed[i].window;
        DWORD pid = 0;
        if (!IsWindow(window) || !GetWindowThreadProcessId(window, &pid) || pid != owed[i].pid) {
            owed.erase(owed.begin() + i);
            continue;
        }
        const LONG_PTR style = GetWindowLongPtrW(window, GWL_STYLE);
        if (!solstream::HasCaption(style) || !AnswersWithin(window, kWatcherAnswerMs)) {
            continue;
        }
        EnterCriticalSection(&g_lock_cs);
        const int slot = FindSlotLocked(window);
        if (slot >= 0) {
            // Streamed again meanwhile: that tenancy gives them back.
            g_locks[slot].removed_style |= owed[i].bits & ~style;
        }
        LeaveCriticalSection(&g_lock_cs);
        if (slot < 0 && (style & owed[i].bits) != owed[i].bits) {
            SetWindowLongPtrW(window, GWL_STYLE, style | owed[i].bits);
            SetWindowPos(window, nullptr, 0, 0, 0, 0,
                         SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
                             | SWP_FRAMECHANGED | SWP_ASYNCWINDOWPOS);
            Log("[restore] window %llu came out of full screen; its frame is back",
                (unsigned long long) IdFromWindow(window));
        }
        owed.erase(owed.begin() + i);
    }
    EnterCriticalSection(&g_lock_cs);
    g_frames_owed.insert(g_frames_owed.end(), owed.begin(), owed.end());
    LeaveCriticalSection(&g_lock_cs);
}

/// Look once more at a window given its place back minimised, when somebody
/// brings it up. Only then does it move off the capture display's scaling, and
/// one that is DPI-aware rescales itself by the ratio of the two: the shrinking
/// RestorePlacement puts right for a window on show. Watcher thread.
void SettleMinimised() {
    std::vector<PlaceOwed> owed;
    EnterCriticalSection(&g_lock_cs);
    owed.swap(g_places_owed);
    LeaveCriticalSection(&g_lock_cs);
    if (owed.empty()) {
        return;
    }
    for (size_t i = owed.size(); i-- > 0;) {
        HWND window = owed[i].window;
        DWORD pid = 0;
        const bool there = IsWindow(window) && GetWindowThreadProcessId(window, &pid)
                        && pid == owed[i].pid;
        EnterCriticalSection(&g_lock_cs);
        // Streamed again: that tenancy gives it its place back.
        bool held = FindSlotLocked(window) >= 0;
        LeaveCriticalSection(&g_lock_cs);
        if (there && !held) {
            if (IsIconic(window) || !IsWindowVisible(window)
                || !AnswersWithin(window, kWatcherAnswerMs)) {
                continue;
            }
            // Marked as being restored, which a session that wants it waits
            // for, rather than claimed half way through this.
            const uint64_t id = IdFromWindow(window);
            EnterCriticalSection(&g_lock_cs);
            held = FindSlotLocked(window) >= 0;
            const bool busy = solstream::RestoreInProgress(g_restoring_windows, id);
            if (!held && !busy) {
                g_restoring_windows.push_back(id);
            }
            LeaveCriticalSection(&g_lock_cs);
            if (busy) {
                continue;
            }
            if (held) {
                owed.erase(owed.begin() + i);
                continue;
            }
            const HMONITOR monitor = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
            MONITORINFO screen{};
            screen.cbSize = sizeof(screen);
            RECT bounds{};
            // Another scaling than it was given its place for, and the size it
            // has now is the right one. Full screen, it is the application's.
            const bool as_given =
                MonitorDpi(monitor) == owed[i].dpi && GetMonitorInfoW(monitor, &screen)
                && GetWindowRect(window, &bounds)
                && !solstream::LooksFullScreen(GetWindowLongPtrW(window, GWL_STYLE), bounds,
                                               screen.rcMonitor);
            WINDOWPLACEMENT now{};
            now.length = sizeof(now);
            // Put away again meanwhile, it is not to be brought back up, and
            // is looked at again when it next is.
            const bool away = IsIconic(window) || !IsWindowVisible(window);
            // Maximised, its size does not show, and asking would flash it.
            if (!away && as_given && !IsZoomed(window) && GetWindowPlacement(window, &now)
                && solstream::Rescaled(owed[i].placement.rcNormalPosition, now.rcNormalPosition)) {
                WINDOWPLACEMENT placement = owed[i].placement;
                placement.showCmd = SW_SHOWNOACTIVATE;
                solstream::RestorePlacement(
                    placement,
                    [window](const WINDOWPLACEMENT& wanted) {
                        return SetWindowPlacement(window, &wanted) != FALSE;
                    },
                    [window](WINDOWPLACEMENT& got) {
                        return GetWindowPlacement(window, &got) != FALSE;
                    });
                Log("[restore] window %llu was brought up at another size; put right",
                    (unsigned long long) id);
            }
            EnterCriticalSection(&g_lock_cs);
            g_restoring_windows.erase(std::remove(g_restoring_windows.begin(),
                                                  g_restoring_windows.end(), id),
                                      g_restoring_windows.end());
            LeaveCriticalSection(&g_lock_cs);
            if (away) {
                continue;
            }
        }
        owed.erase(owed.begin() + i);
    }
    EnterCriticalSection(&g_lock_cs);
    g_places_owed.insert(g_places_owed.end(), owed.begin(), owed.end());
    LeaveCriticalSection(&g_lock_cs);
}

/// Finish a restore marked by BeginRestore. The queue and its in-progress mark
/// change under the same lock that ClaimSlot uses.
void RestoreMarkedWindow(const WindowLock& saved) {
    const uint64_t id = IdFromWindow(saved.window);
    const solstream::RestoreOutcome outcome = RestoreWindow(saved);
    EnterCriticalSection(&g_lock_cs);
    solstream::FinishRestore(g_left_behind, g_restoring_windows, id,
                             saved.generation, outcome);
    LeaveCriticalSection(&g_lock_cs);
    RecordOwedWindows();
}

/// Whether a window's thread answers a message within half a second.
///
/// IsHungAppWindow only says so after five seconds of silence, so a window
/// that has just stopped answering passes it -- and the calls that follow
/// would wait on it without limit. This asks, and gives up.
bool AnswersPromptly(HWND window) {
    DWORD_PTR result = 0;
    return SendMessageTimeoutW(window, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 500, &result) != 0;
}

/// Release one window's slot, or every slot for a null window. Removing the slot
/// and adding its recovery entry are one critical section: a claim or a
/// persistence snapshot can never see the handoff half done.
///
/// Not marked as being restored here: RestoreReleasedSlots marks each window
/// only as it gets to it. Marked all at once, a window queued behind one whose
/// app has hung stayed marked for as long as that app took to answer, and every
/// session that asked for it meanwhile was told it was still being restored.
/// Unmarked, a session that streams it again takes what it is owed instead.
std::vector<WindowLock> TakeSlotsForRestore(HWND window = nullptr) {
    std::vector<WindowLock> released;
    EnterCriticalSection(&g_lock_cs);
    for (int i = 0; i < kMaxLocks; ++i) {
        if (!g_locks[i].active || (window && g_locks[i].window != window)) {
            continue;
        }
        const uint64_t id = IdFromWindow(g_locks[i].window);
        if (solstream::RestoreInProgress(g_restoring_windows, id)) {
            continue;
        }
        solstream::RememberOwed(g_left_behind, OwedForRestore(g_locks[i]));
        released.push_back(g_locks[i]);
        g_locks[i] = WindowLock{};
    }
    if (!released.empty()) {
        ++g_release_passes;    // until RestoreReleasedSlots, which every caller goes on to
        g_release_pass_at = GetTickCount64();
    }
    LeaveCriticalSection(&g_lock_cs);
    return released;
}

/// After a pass that may have left windows owed: when g_left_behind is not
/// empty, have the watcher start another pass later (RetryOwedRestoresIfDue),
/// a few times and further apart each time; see OwedRetryDelayMs. `fresh` when
/// windows have just been released, which starts the count again.
void ScheduleOwedRetry(bool fresh) {
    EnterCriticalSection(&g_lock_cs);
    if (fresh) {
        g_owed_retries = 0;
    }
    const size_t owed = g_left_behind.size();
    const uint64_t delay = owed == 0 ? 0 : solstream::OwedRetryDelayMs(g_owed_retries);
    g_owed_retry_at = delay == 0 ? 0 : GetTickCount64() + delay;
    if (delay != 0) {
        ++g_owed_retries;
    }
    LeaveCriticalSection(&g_lock_cs);
    if (owed != 0 && delay == 0) {
        Log("[restore] %zu window%s still owed a restore after %d more tries; given "
            "back when streamed again, or by the next host", owed, owed == 1 ? "" : "s",
            solstream::kOwedRetryAttempts);
    }
}

/// Persist the handoff before touching a window. A crash or failed call then
/// leaves its debt in the recovery queue instead of dropping it with the slot.
///
/// One window at a time, each marked just before it is touched. A window that
/// does not answer within half a second is passed over and stays owed: the
/// calls that restore it wait on its app without limit, and IsHungAppWindow
/// takes five seconds to call it hung. The watcher tries it again shortly.
void RestoreReleasedSlots(const std::vector<WindowLock>& released) {
    if (released.empty()) {
        return;
    }
    RecordOwedWindows();
    for (const WindowLock& saved : released) {
        const uint64_t id = IdFromWindow(saved.window);
        // A window that has gone is still worth the call: RestoreWindow finds
        // it gone, and the debt is dropped.
        if (IsWindow(saved.window) && !AnswersPromptly(saved.window)) {
            Log("[restore] window %llu is not answering; left where it is, and still "
                "owed its place", (unsigned long long) id);
            continue;
        }
        // A session may have taken the debt back meanwhile; then it is that
        // session's to give back.
        EnterCriticalSection(&g_lock_cs);
        const bool marked = solstream::BeginRestore(g_left_behind, g_restoring_windows,
                                                    id, saved.generation);
        LeaveCriticalSection(&g_lock_cs);
        if (!marked) {
            continue;
        }
        WaitForWatcher(saved.window);
        RestoreMarkedWindow(saved);
    }
    // The retry first: between the two a window still owed would look like one
    // nobody is coming back for.
    ScheduleOwedRetry(true);
    EnterCriticalSection(&g_lock_cs);
    --g_release_passes;
    LeaveCriticalSection(&g_lock_cs);
}

void UnlockWindow(HWND window) {
    RestoreReleasedSlots(TakeSlotsForRestore(window));
}

/// Give every locked window its resize border back, so a Mac that goes away
/// does not leave applications permanently unresizable.
void UnlockAll() {
    RestoreReleasedSlots(TakeSlotsForRestore());
}

/// Give back what a host killed mid-session owed, one window at a time.
///
/// Its windows are still where it left them: on the capture display, which no
/// monitor shows, without the resize border and maximise box the session took.
/// Left to the next session, the window is claimed as it is -- so the Mac is
/// told it cannot be resized, and the end of that session "restores" it to the
/// capture display.
///
/// A window that is not answering is skipped and stays in g_left_behind, so it
/// is still written down, and a session that streams it again takes what it is
/// owed from there (ClaimSlot). Each window leaves the list only once it has
/// been given back, or is found to be gone or someone else's.
///
/// The same pass gives back what a disconnect here had to pass over, when the
/// watcher tries again (RetryOwedRestoresIfDue). One of those can carry a zero
/// process start, which only memory holds: it was never written down, and the
/// pid and RestoreWindow's own checks are all there is to go on.
void RestoreOwedPass() {
    EnterCriticalSection(&g_lock_cs);
    const std::vector<solstream::OwedWindow> owed = g_left_behind;
    LeaveCriticalSection(&g_lock_cs);
    auto forget = [](const solstream::OwedWindow& expected) {
        EnterCriticalSection(&g_lock_cs);
        solstream::ForgetOwedRevision(g_left_behind, expected.window, expected.revision);
        LeaveCriticalSection(&g_lock_cs);
    };
    for (const solstream::OwedWindow& entry : owed) {
        WindowLock saved;
        saved.window = reinterpret_cast<HWND>(static_cast<uintptr_t>(entry.window));
        saved.pid = entry.pid;
        saved.process_created = entry.process_created;
        saved.generation = entry.revision;
        // Only ever the two bits a lock takes, whatever the file says.
        saved.removed_style = (LONG_PTR) entry.removed_style & kLockedStyleBits;
        saved.saved_topmost = entry.topmost;
        saved.saved_placement = entry.placement;
        // The same window of the same process, and not this one's own window,
        // which a handle reused since could be.
        DWORD owner = 0;
        if (!IsWindow(saved.window)
            || (GetWindowThreadProcessId(saved.window, &owner), owner == GetCurrentProcessId())
            || owner != entry.pid) {
            forget(entry);
            continue;
        }
        if (entry.process_created != 0) {
            const uint64_t created = ProcessCreationTime(owner);
            if (created != 0 && created != entry.process_created) {
                forget(entry);
                continue;
            }
            if (created == 0) {
                Log("[restore] window %llu's process cannot be identified; still owed "
                    "its place", (unsigned long long) entry.window);
                continue;
            }
        }
        if (!AnswersPromptly(saved.window)) {
            Log("[restore] window %llu is not answering; left where it is, and still "
                "owed its place", (unsigned long long) entry.window);
            continue;
        }
        // A session may have taken the debt while Windows answered our checks.
        // If not, mark the restore before releasing the lock; ClaimSlot refuses
        // this window until RestoreMarkedWindow clears that mark.
        EnterCriticalSection(&g_lock_cs);
        const bool marked =
            solstream::BeginRestore(g_left_behind, g_restoring_windows,
                                    entry.window, entry.revision);
        LeaveCriticalSection(&g_lock_cs);
        if (!marked) {
            continue;
        }
        RestoreMarkedWindow(saved);
    }
    RecordOwedWindows();
}

/// One pass, then the next try at whatever it could not give back.
DWORD WINAPI RestoreOwedProc(LPVOID) {
    RestoreOwedPass();
    // The retry first, as in RestoreReleasedSlots.
    ScheduleOwedRetry(false);
    g_owed_pass_running = false;
    return 0;
}

/// On the watcher's tick: start the next pass when one is due and none is
/// under way. On a thread of its own, because each window it asks can take
/// half a second to say it is busy, and the watcher keeps locked windows in
/// place meanwhile. A pass already running schedules the next one itself.
void RetryOwedRestoresIfDue() {
    EnterCriticalSection(&g_lock_cs);
    const bool due = g_owed_retry_at != 0 && GetTickCount64() >= g_owed_retry_at;
    if (due) {
        g_owed_retry_at = 0;
    }
    LeaveCriticalSection(&g_lock_cs);
    if (!due || g_owed_pass_running.exchange(true)) {
        return;
    }
    g_owed_pass_at = GetTickCount64();
    Log("[restore] trying again to give back the windows still owed a restore");
    HANDLE thread = CreateThread(nullptr, 0, RestoreOwedProc, nullptr, 0, nullptr);
    if (!thread) {
        ScheduleOwedRetry(false);
        g_owed_pass_running = false;
        return;
    }
    CloseHandle(thread);
}

/// Read what a host stopped by force owed, and give it back before serving.
///
/// Only a record from this run of Windows, and only for the process that
/// owned each window then: handles and pids both start again with Windows, and
/// either can be given to something else since.
///
/// The giving back crosses into other processes, so it runs on a thread of its
/// own and is waited for only so long. A window that hangs part-way through
/// must not keep the host from coming up while it holds the single-instance
/// name -- that would leave the PC with no host at all, and every later start
/// turned away as a second copy.
void RestoreWindowsLeftBehind() {
    const solstream::OwedRecord record = solstream::LoadOwedWindows(OwedWindowsPath());
    if (record.windows.empty()) {
        return;
    }
    if (!solstream::RecordIsFromThisBoot(record, ThisBootSecond(), GetTickCount64())) {
        Log("[restore] the windows a host owed were written down before this PC "
            "last started; none of them is still there to give back");
        solstream::SaveOwedWindows(OwedWindowsPath(), solstream::OwedRecord{});
        return;
    }
    Log("[restore] the last host stopped owing %zu window%s a restore; giving "
        "%s back now", record.windows.size(), record.windows.size() == 1 ? "" : "s",
        record.windows.size() == 1 ? "it" : "them");
    EnterCriticalSection(&g_lock_cs);
    g_left_behind = record.windows;
    LeaveCriticalSection(&g_lock_cs);
    g_owed_pass_at = GetTickCount64();
    g_owed_pass_running = true;
    HANDLE thread = CreateThread(nullptr, 0, RestoreOwedProc, nullptr, 0, nullptr);
    if (!thread) {
        // Still written down, and taken by a session that streams it, or by
        // the watcher's next try.
        ScheduleOwedRetry(false);
        g_owed_pass_running = false;
        return;
    }
    if (WaitForSingleObject(thread, 5000) == WAIT_TIMEOUT) {
        Log("[restore] giving the windows back is taking more than 5 s; starting "
            "anyway, and it carries on meanwhile");
    }
    CloseHandle(thread);
}

/// Tell the watcher a new size is legitimate, because the Mac asked for it.
void SetLockedGeometry(HWND window, const RECT& client) {
    EnterCriticalSection(&g_lock_cs);
    const int slot = FindSlotLocked(window);
    if (slot >= 0) {
        g_locks[slot].desired = client;
        // The Mac has asked for its size: no more waiting on it.
        g_locks[slot].full_screen.hold_until = 0;
    }
    LeaveCriticalSection(&g_lock_cs);
}

// ── Placement ────────────────────────────────────────────────────────────────

/// Place a window so its CLIENT AREA lands exactly on the requested rectangle.
///
/// The caller cares about the client area, because that is what gets cropped
/// out of the stream — but SetWindowPos positions the whole window including
/// its frame. So measure the current difference between the two and offset by
/// it. Measuring beats computing from AdjustWindowRect, which does not know
/// about DPI scaling, custom frames, or DWM's invisible borders.
/// How many times one placement will correct itself before settling for what it
/// got. Two is enough for the DPI case -- the second attempt measures the frame
/// the window actually ended up with -- and the third is for a window whose own
/// WM_WINDOWPOSCHANGING adjusts what it is given. Past that, whatever is left is
/// the application enforcing something, and asking again just costs another
/// cross-process round trip on the agent's only command thread.
constexpr int kPlaceAttempts = 3;

/// The distance between where the client area landed and where it was asked to
/// be, as one number, so successive attempts can be compared for progress.
long long PlacementError(const RECT& got, int x, int y, int width, int height) {
    return llabs((long long) got.left - x)
         + llabs((long long) got.top - y)
         + llabs((long long) (got.right - got.left) - width)
         + llabs((long long) (got.bottom - got.top) - height);
}

bool PlaceClientArea(HWND window, int x, int y, int width, int height,
                     RECT* out_client, long long* out_error,      // NOLINT: see declaration
                     UINT answer_ms) {
    // Synchronous below, because each attempt measures where the last one
    // landed -- so a hung window is not attempted at all. Reported as a miss of
    // whatever distance it is from the request.
    if (!AnswersWithin(window, answer_ms)) {
        const RECT client = ClientAreaInScreen(window);
        if (out_client) { *out_client = client; }
        if (out_error) { *out_error = PlacementError(client, x, y, width, height); }
        return false;
    }
    if (IsIconic(window)) {
        ShowWindow(window, SW_RESTORE);
    }
    // Sized while maximised, a window stays WS_MAXIMIZE, and the `lock` that
    // follows restores it -- to where it was before the session, on the real
    // monitor, which is then the place held until the Mac asks again. A
    // minimised one restores to maximised, so this comes after.
    if (IsZoomed(window)) {
        ShowWindow(window, SW_RESTORE);
    }

    // ACTIVELY CORRECTED, rather than computed once and hoped for.
    //
    // The arithmetic below measures the gap between the visible frame and the
    // client area BEFORE the move, and applies it to a target the window will
    // occupy AFTER it. Those are the same number only while nothing about the
    // frame changes -- and the move that matters most here changes it: carrying a
    // window from a real monitor at 100% onto the virtual display at 200% doubles
    // every piece of non-client furniture as a consequence of the move itself. So
    // the first attempt lands out by the difference, which on a 200% display is
    // tens of pixels, and NOTHING used to correct it: the reply carried the
    // missed rectangle, the Mac resized its own window to match it, and
    // SetLockedGeometry told the watcher to hold the miss in place for the rest
    // of the session. Both ends agreed, and both were wrong.
    //
    // A second attempt measures the frame the window now really has, so it
    // converges. The loop stops the moment it is exact, and stops early when an
    // attempt makes no progress -- a window enforcing a minimum or a size grid is
    // as close as it is going to get, and hammering it would only be slow.
    bool moved = false;
    RECT client = ClientAreaInScreen(window);
    long long best = PlacementError(client, x, y, width, height);
    for (int attempt = 0; attempt < kPlaceAttempts; ++attempt) {
        const RECT frame_before = VisibleFrame(window);
        const RECT client_before = ClientAreaInScreen(window);

        const int border_left = client_before.left - frame_before.left;
        const int border_top = client_before.top - frame_before.top;
        const int border_width = (frame_before.right - frame_before.left)
                               - (client_before.right - client_before.left);
        const int border_height = (frame_before.bottom - frame_before.top)
                                - (client_before.bottom - client_before.top);

        // GetWindowRect (what SetWindowPos speaks) may differ from the visible
        // frame by the invisible resize border; carry that across too.
        RECT window_rect{};
        GetWindowRect(window, &window_rect);
        const int shadow_left = frame_before.left - window_rect.left;
        const int shadow_top = frame_before.top - window_rect.top;
        const int shadow_width = (window_rect.right - window_rect.left)
                               - (frame_before.right - frame_before.left);
        const int shadow_height = (window_rect.bottom - window_rect.top)
                                - (frame_before.bottom - frame_before.top);

        const int target_x = x - border_left - shadow_left;
        const int target_y = y - border_top - shadow_top;
        const int target_w = width + border_width + shadow_width;
        const int target_h = height + border_height + shadow_height;

        if (!SetWindowPos(window, nullptr, target_x, target_y, target_w, target_h,
                          SWP_NOZORDER | SWP_NOACTIVATE)) {
            break;
        }
        moved = true;
        client = ClientAreaInScreen(window);
        const long long error = PlacementError(client, x, y, width, height);
        if (error == 0) {
            best = 0;
            break;
        }
        // No better than the attempt before it: the window is holding a size of
        // its own, and another go would land in the same place.
        if (attempt > 0 && error >= best) {
            break;
        }
        best = error;
    }
    if (out_client) { *out_client = client; }
    if (out_error) { *out_error = best; }
    return moved;
}

/// Put a window's client area at x,y and leave its size to the application.
///
/// For a window that cannot be resized -- a dialog like Character Map. Its
/// controls are laid out for the size it chooses, and moving it onto the 200%
/// capture display makes it choose again (WM_DPICHANGED). Forcing the size the
/// Mac computed from the old display clipped its right-hand buttons. So it is
/// only moved, by the distance its client origin is from where it should be,
/// and whatever size it settles at is the answer. Twice, because the move that
/// changes its DPI also changes its frame, and with it where the client area
/// sits inside the frame.
bool MoveClientArea(HWND window, int x, int y, RECT* out_client) {
    if (!AnswersWithin(window, kCommandAnswerMs)) {
        if (out_client) { *out_client = ClientAreaInScreen(window); }
        return false;
    }
    if (IsIconic(window)) {
        ShowWindow(window, SW_RESTORE);
    }
    // As in PlaceClientArea: not left maximised for `lock` to restore to the
    // real monitor.
    if (IsZoomed(window)) {
        ShowWindow(window, SW_RESTORE);
    }
    bool moved = false;
    for (int attempt = 0; attempt < 2; ++attempt) {
        const RECT client = ClientAreaInScreen(window);
        const int dx = x - client.left;
        const int dy = y - client.top;
        if (dx == 0 && dy == 0) {
            break;
        }
        RECT frame{};
        GetWindowRect(window, &frame);
        if (!SetWindowPos(window, nullptr, frame.left + dx, frame.top + dy, 0, 0,
                          SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE)) {
            break;
        }
        moved = true;
    }
    const RECT client = ClientAreaInScreen(window);
    if (out_client) { *out_client = client; }
    // Already where it was asked to be is success too: the Mac's settling pass
    // asks again for the place the window is already in, and a "not ok" for
    // that was dropped on the floor along with the size it carried.
    return moved || (client.left == x && client.top == y);
}

// ── JSON output ──────────────────────────────────────────────────────────────

std::string DisplaysJson(const std::vector<Display>& displays) {
    std::string out = "{\"type\":\"displays\",\"displays\":[";
    for (size_t i = 0; i < displays.size(); ++i) {
        const Display& display = displays[i];
        char buffer[1024];
        // Which display is actually being encoded, said here rather than only
        // in `status`. The Mac crops a rectangle out of whatever arrives, so if
        // it places windows on a different display every crop is taken from the
        // wrong pixels — and the result is not an error, it is a picture. Seen
        // for real: a window titled "Character Map", frames arriving, nothing
        // dropped, and a black strip beside an olive rectangle on screen.
        // Sending it with the list means the client has it at the moment it
        // chooses, with no second round trip to race.
        const bool captured = ToWide(display.device_name) == CaptureDisplay();
        std::snprintf(buffer, sizeof(buffer),
                      "%s{\"name\":\"%s\",\"adapter\":\"%s\",\"x\":%ld,\"y\":%ld,"
                      "\"w\":%ld,\"h\":%ld,\"primary\":%s,\"captured\":%s}",
                      i ? "," : "",
                      JsonEscape(display.device_name).c_str(),
                      JsonEscape(display.adapter).c_str(),
                      display.bounds.left, display.bounds.top,
                      display.bounds.right - display.bounds.left,
                      display.bounds.bottom - display.bounds.top,
                      display.primary ? "true" : "false",
                      captured ? "true" : "false");
        out += buffer;
    }
    out += "]}";
    return out;
}

/// The effective DPI of a monitor, or 0 when Windows will not say.
UINT MonitorDpi(HMONITOR monitor) {
    UINT x = 0, y = 0;
    return monitor && SUCCEEDED(GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &x, &y)) ? x : 0;
}

std::string WindowsJson(const std::vector<WindowInfo>& windows) {
    std::string out = "{\"type\":\"windows\",\"windows\":[";
    // Every window grows or shrinks by the ratio of the two scalings when it is
    // moved onto the capture display — DPI-aware ones by WM_DPICHANGED, the
    // rest by DWM's bitmap stretch — so the size the Mac should open at is that
    // ratio times the size it is now. Asked of the MONITOR, not the window: an
    // unaware window answers 96 wherever it is.
    // 0 when there is no capture display.
    const UINT capture_dpi = MonitorDpi(MonitorFromDeviceName(CaptureDisplay()));
    // Asked once a process: many have several windows.
    std::map<DWORD, std::wstring> app_of;
    for (size_t i = 0; i < windows.size(); ++i) {
        const WindowInfo& window = windows[i];
        std::string entry = i ? "," : "";
        entry += "{\"id\":";
        entry += std::to_string(static_cast<uint64_t>(reinterpret_cast<uintptr_t>(window.handle)));
        entry += ",\"pid\":" + std::to_string(window.pid);
        entry += ",\"title\":\"" + JsonEscape(window.title) + "\"";
        entry += ",\"class\":\"" + JsonEscape(window.class_name) + "\"";
        if (!app_of.count(window.pid)) {
            app_of[window.pid] = AppOfProcess(window.pid);
        }
        // The path `apps` gives the application this window is, when that is sure.
        if (!app_of[window.pid].empty()) {
            entry += ",\"app\":\"" + JsonEscape(ToUtf8(app_of[window.pid])) + "\"";
        }
        entry += ",\"x\":" + std::to_string(window.client.left);
        entry += ",\"y\":" + std::to_string(window.client.top);
        entry += ",\"w\":" + std::to_string(window.client.right - window.client.left);
        entry += ",\"h\":" + std::to_string(window.client.bottom - window.client.top);
        entry += ",\"exStyle\":" + std::to_string(
            (unsigned long) GetWindowLongPtrW(window.handle, GWL_EXSTYLE));
        entry += ",\"captionInset\":" + std::to_string(window.caption_inset);
        const UINT window_dpi =
            MonitorDpi(MonitorFromWindow(window.handle, MONITOR_DEFAULTTONEAREST));
        if (capture_dpi > 0 && window_dpi > 0) {
            entry += ",\"naturalW\":" + std::to_string(MulDiv(
                window.client.right - window.client.left, (int) capture_dpi, (int) window_dpi));
            entry += ",\"naturalH\":" + std::to_string(MulDiv(
                window.client.bottom - window.client.top, (int) capture_dpi, (int) window_dpi));
        }
        entry += ",\"occluded\":" + std::string(window.occluded ? "true" : "false");
        if (window.occluded) {
            entry += ",\"occludedBy\":\"" + JsonEscape(window.occluded_by) + "\"";
        }
        entry += "}";
        out += entry;
    }
    out += "]}";
    return out;
}

std::string AppsJson(const std::vector<AppEntry>& apps) {
    std::string out = "{\"type\":\"apps\",\"apps\":[";
    for (size_t i = 0; i < apps.size(); ++i) {
        out += i ? "," : "";
        out += "{\"name\":\"" + JsonEscape(apps[i].name) + "\"";
        out += ",\"path\":\"" + JsonEscape(ToUtf8(apps[i].path)) + "\"}";
    }
    out += "]}";
    return out;
}

/// One window's live state, for the Mac to poll.
///
/// `alive` is the whole point: a window whose caption buttons reach the stream
/// can be closed from inside it, and the Mac has to notice and tear the session
/// down. It is deliberately based on the handle still existing rather than on
/// the window being enumerable — minimising an application must not look like
/// quitting it.
std::string WindowStatusJson(uint64_t id) {
    HWND handle = WindowFromId(id);
    // A tracked window is checked against the process that owned it, so a
    // recycled handle reads as what it is — the original window is gone. Without
    // this the poll and the watcher could disagree: the watcher would report the
    // window closed and drop it, and the next poll would say it was alive again.
    if (handle) {
        EnterCriticalSection(&g_lock_cs);
        const int slot = FindSlotLocked(handle);
        if (slot >= 0 && SlotWindowGone(g_locks[slot])) {
            handle = nullptr;
        }
        LeaveCriticalSection(&g_lock_cs);
    }
    if (!handle) {
        return "{\"type\":\"window\",\"id\":" + std::to_string(id) + ",\"alive\":false}";
    }
    const RECT client = ClientAreaInScreen(handle);
    const RECT frame = VisibleFrame(handle);
    std::string out = "{\"type\":\"window\",\"id\":" + std::to_string(id);
    out += ",\"alive\":true";
    out += ",\"minimized\":" + std::string(IsIconic(handle) ? "true" : "false");
    // Hidden but alive: an app that closes to the notification area.
    out += ",\"visible\":" + std::string(IsWindowVisible(handle) ? "true" : "false");
    out += ",\"x\":" + std::to_string(client.left);
    out += ",\"y\":" + std::to_string(client.top);
    out += ",\"w\":" + std::to_string(client.right - client.left);
    out += ",\"h\":" + std::to_string(client.bottom - client.top);
    out += ",\"captionInset\":" + std::to_string((int) std::max(0L, client.top - frame.top));

    // No occlusion here. This poll used to re-run the whole window enumeration
    // once a second per streamed window to answer it with the rectangle
    // heuristic -- the one ReportOcclusion's hit-test replaced for being wrong
    // about layered dialogs and overlays. The watcher pushes `occluded` when the
    // answer changes, and that is the Mac's source.
    out += "}";
    return out;
}

/// `auth`: check the client's v2 proof and, when it asks, agree the
/// channel's keys.
///
/// - Parameter channel_cnonce: set to the client's nonce when a v2 auth agreed
///   channel keys, which tells the caller to switch framing once its reply has
///   gone out. `maybe_unused` because the only thing that writes it is compiled
///   out without SOLSTREAM_MEDIA, and a warning there is noise rather than news.
/// - Parameter auth_failures: counts refused proofs on this connection, so the
///   caller can stop serving one that is only ever going to guess.
std::string HandleAuth(const std::string& line, bool& authenticated,
                       const std::string& challenge,
                       [[maybe_unused]] std::string& channel_cnonce, int& auth_failures) {
    // v2 first. The token itself never crosses the wire: the client proves
    // it holds one against a challenge this connection just invented.
    std::string proof, cnonce;
    if (FieldString(line, "proof", proof) && FieldString(line, "cnonce", cnonce)) {
        if (solstream::ProofMatches(g_token, challenge, cnonce, proof)) {
            // The channel's own keys, agreed in the same message that
            // proved the token so it costs no extra round trip.
            //
            // And required, in a build that can seal: the proof covers the
            // challenge and the nonce but not the request to seal, so anyone
            // between the Mac and this PC could strip `channelCrypto` from a
            // genuine proof and be handed an authenticated session in the
            // clear -- clipboard, windows, launching -- while the Mac only
            // learned it had been refused. Every Mac since 1.0.0 asks to seal.
            // A substituted `cpub` gains nothing: the keys are derived with
            // the token, which whoever substituted it does not have.
            //
            // Version 2 exactly, not "2 or more" and not "anything
            // non-zero": a client that speaks a version this host does not
            // must stay in the clear rather than have both ends read each
            // other's bytes as the wrong thing.
#ifdef SOLSTREAM_MEDIA
            // Guarded: DeriveChannelKeys and g_pending_channel exist only with
            // SOLSTREAM_MEDIA, and the mingw cross-build compiles without it.
            long long wants = 0;
            std::string cpubHex;
            if (FieldNumber(line, "channelCrypto", wants) && wants == 2
                && FieldString(line, "cpub", cpubHex)) {
                const std::vector<unsigned char> cpub = FromHex(cpubHex);
                std::vector<unsigned char> hpub;
                BCRYPT_KEY_HANDLE pair = nullptr;
                if (cpub.size() == 65 && cpub[0] == 0x04) {
                    pair = NewEcdhKeyPair(hpub);
                }
                if (pair) {
                    const std::vector<unsigned char> secret = EcdhSecret(pair, cpub);
                    // Destroyed here, before the reply is even built. The
                    // private half existing no longer than it must is the
                    // whole of what forward secrecy is.
                    BCryptDestroyKey(pair);
                    std::string hostAuth;
                    if (secret.size() == 32
                        && solstream::media::DeriveChannelKeys(
                               g_pending_channel, g_token, challenge, cnonce,
                               cpub, hpub, secret, hostAuth)) {
                        if (!authenticated) {
                            g_clients_authenticated.fetch_add(1);
                        }
                        authenticated = true;
                        channel_cnonce = cnonce;
                        const std::string hpubHex = ToHex(hpub);
                        return "{\"type\":\"auth\",\"ok\":true"
                               ",\"channelCrypto\":2"
                               ",\"hpub\":\"" + hpubHex + "\""
                               ",\"hauth\":\"" + hostAuth + "\"}";
                    }
                }
                Log("[agent] could not agree channel keys; refusing the session");
                // "reason": the token was right, so a Mac that reads it keeps it.
                return "{\"type\":\"auth\",\"ok\":false,\"reason\":\"seal\","
                       "\"message\":\"the channel's keys could not be agreed; connect "
                       "again\"}";
            }
            Log("[agent] refused a valid proof that did not ask to seal the channel");
            return "{\"type\":\"auth\",\"ok\":false,\"reason\":\"seal\","
                   "\"message\":\"this host only accepts an encrypted channel; update "
                   "SolStream on the Mac\"}";
#else
            // A build with no sealing at all -- the cross-compiled syntax check,
            // never shipped -- has nothing to require.
            if (!authenticated) {
                g_clients_authenticated.fetch_add(1);
            }
            authenticated = true;
            Log("[agent] client authenticated with a v2 proof");
            return "{\"type\":\"auth\",\"ok\":true}";
#endif  // SOLSTREAM_MEDIA
        }
        ++auth_failures;
        LogRefusal("[agent] rejected a bad auth proof from %s (%d on this connection)",
            t_peer.c_str(), auth_failures);
        return "{\"type\":\"auth\",\"ok\":false,\"message\":\"bad token\"}";
    }

    // No v1 fallback. Accepting a cleartext `token` would be a downgrade to
    // an authorised session with no channel keys -- window titles, the
    // application list and the clipboard all in the clear -- since
    // `channelCrypto` is only negotiated in the v2 branch above.
    if (std::string ignored; FieldString(line, "token", ignored)) {
        ++auth_failures;
        LogRefusal("[agent] refused a cleartext token from %s: this host authenticates with a "
            "v2 proof only (%d refusal%s on this connection)",
            t_peer.c_str(), auth_failures, auth_failures == 1 ? "" : "s");
        return "{\"type\":\"auth\",\"ok\":false,\"message\":\"this host needs a "
               "v2 proof, not a token. Update SolStream on the Mac.\"}";
    }
    // Counted, not slept off: a delay here would hold the one client slot
    // shut against the paired Mac, which is the attacker's goal rather than
    // his cost. See kMaxAuthFailures.
    ++auth_failures;
    LogRefusal("[agent] rejected a bad token from %s (%d refusal%s on this connection)",
        t_peer.c_str(), auth_failures, auth_failures == 1 ? "" : "s");
    return "{\"type\":\"auth\",\"ok\":false,\"message\":\"bad token\"}";
}

// ── Media session ────────────────────────────────────────────────────────────
//
// What replaces GameStream's setup entirely: no HTTP pairing, no HTTPS
// /launch, no seven RTSP round trips. Two programs that have already
// authenticated each other agree an ephemeral key and start sending.
std::string HandleMedia(const std::string& line) {
    std::string op;
    FieldString(line, "op", op);
#ifdef SOLSTREAM_MEDIA
    if (op == "stop") {
        solstream::media::MediaSession::Instance().Stop();
        Log("[media] session stopped on request");
        return "{\"type\":\"media\",\"ok\":true,\"op\":\"stop\"}";
    }
    if (op == "stats") {
        return "{\"type\":\"media\",\"ok\":true,\"op\":\"stats\",\"stats\":"
               + solstream::media::MediaSession::Instance().StatsJson() + "}";
    }
    if (op == "retarget") {
        long long id = 0;
        std::string displayName;
        FieldNumber(line, "window", id);
        FieldString(line, "display", displayName);
        HWND window = id ? WindowFromId(static_cast<uint64_t>(id)) : nullptr;
        HMONITOR monitor = displayName.empty() ? nullptr
                                               : MonitorFromDeviceName(ToWide(displayName));
        if (!window && !monitor) {
            return "{\"type\":\"media\",\"ok\":false,\"message\":\"no such target\"}";
        }
        const bool ok =
            solstream::media::MediaSession::Instance().Retarget(window, monitor);
        return std::string("{\"type\":\"media\",\"ok\":")
             + (ok ? "true" : "false") + ",\"op\":\"retarget\"}";
    }
    // {"cmd":"media","op":"rate","fps":N}: at most N pictures a second while
    // the Mac shows none of them, or with 0 the session's own rate again. A
    // reply like any other, so a Mac sends it only to a host whose `open`
    // reply said "rateCap"; an older host says "unknown op".
    if (op == "rate") {
        long long fps = 0;
        FieldNumber(line, "fps", fps);
        if (fps < 0 || fps > 1000) {
            return "{\"type\":\"media\",\"ok\":false,\"message\":\"bad fps\"}";
        }
        const bool ok = solstream::media::MediaSession::Instance().SetFrameRateCap(
            static_cast<unsigned>(fps));
        return std::string("{\"type\":\"media\",\"ok\":")
             + (ok ? "true" : "false") + ",\"op\":\"rate\"}";
    }
#endif
    if (op != "open") {
        return "{\"type\":\"media\",\"ok\":false,\"message\":\"unknown op\"}";
    }
    std::string cpubHex, cnonceHex;
    FieldString(line, "cpub", cpubHex);
    FieldString(line, "cnonce", cnonceHex);
    const std::vector<unsigned char> cpub = FromHex(cpubHex);
    const std::vector<unsigned char> cnonce = FromHex(cnonceHex);
    if (cpub.size() != 65 || cpub[0] != 0x04 || cnonce.size() != 32) {
        return "{\"type\":\"media\",\"ok\":false,\"message\":\"bad key material\"}";
    }

    std::vector<unsigned char> hpub;
    BCRYPT_KEY_HANDLE keyPair = NewEcdhKeyPair(hpub);
    if (!keyPair) {
        return "{\"type\":\"media\",\"ok\":false,\"message\":\"no key pair\"}";
    }
    const std::vector<unsigned char> secret = EcdhSecret(keyPair, cpub);
    BCryptDestroyKey(keyPair);
    if (secret.size() != 32) {
        return "{\"type\":\"media\",\"ok\":false,\"message\":\"agreement failed\"}";
    }

    const std::string hnonceHex = RandomHex(32);
    const std::vector<unsigned char> hnonce = FromHex(hnonceHex);
    const unsigned long long hcount = ++g_media_count;
    SaveMediaCount(hcount);
    const std::vector<unsigned char> okm =
        DeriveMediaKeys(cpub, hpub, cnonce, hnonce, hcount, secret, 0, g_token);
    if (okm.size() != 108) {
        return "{\"type\":\"media\",\"ok\":false,\"message\":\"derivation failed\"}";
    }

    // hostAuth, bytes 80..92. The Mac derives the same 108 bytes and checks
    // this: if it matches, both ends hold the same keys, and that is worth
    // knowing HERE rather than discovering it as every packet failing its
    // tag with nothing to say why.
    const std::string hauth = ToHex(okm.data() + 80, 12);
    const std::string hpubHex = ToHex(hpub);
    // Keys agreed. Now start the media path itself, if the client named
    // something to capture. A client that only wants the keys -- the
    // handshake test does -- gets them and nothing starts, which is what
    // made step 4 measurable before step 6 existed.
    std::string started = "false";
    std::string startError;
    // What the sound will be sent as, said in the reply so the Mac knows
    // without waiting for a packet. Empty -- and so not said -- without sound.
    std::string audioCodecReply, audioSourceReply;
    // The video codec this host chose from the Mac's list, said only when it
    // is streaming. A Mac that predates the choice ignores it; one that does
    // not reads a reply without it -- an older host's -- as H.264.
    std::string videoCodecReply;
    // What this host takes beyond what every host does. For input, a Mac
    // sends keys by position only when this says "scancodes", and by
    // virtual key otherwise -- which every host, this one included, still
    // takes -- so either end can be the older one.
    std::string inputReply;
#ifdef SOLSTREAM_MEDIA
    // 2: a key may come with the character the Mac typed. 3: a shortcut may
    // come with its letter, naming the key to press. See keys.h.
    // "rateCap": `media rate` is taken, for a Mac showing none of the picture.
    inputReply = ",\"scancodes\":3,\"rateCap\":1";
    long long targetId = 0, fps = 60, bitrate = 20000000, audio = 1;
    // Zero means "host decides", which is what an absent field leaves behind.
    long long width = 0, height = 0;
    std::string displayName;
    FieldNumber(line, "window", targetId);
    FieldString(line, "display", displayName);
    FieldNumber(line, "fps", fps);
    FieldNumber(line, "bitrate", bitrate);
    FieldNumber(line, "audio", audio);
    FieldNumber(line, "width", width);
    FieldNumber(line, "height", height);
    // Sound quality and source. Absent from every Mac that predates them,
    // which therefore gets the whole PC's sound as PCM, as it always has.
    std::string audioCodec, audioSource;
    FieldString(line, "audioSource", audioSource);
    long long audioBitrate = 0, audioFrameMs = 0;
    FieldString(line, "audioCodec", audioCodec);
    FieldNumber(line, "audioBitrate", audioBitrate);
    FieldNumber(line, "audioFrameMs", audioFrameMs);
    // "hevc,h264", most wanted first. Absent from every Mac that predates it,
    // which therefore gets H.264, the only codec it can decode.
    std::string videoCodecs;
    FieldString(line, "videoCodecs", videoCodecs);
    // The Mac will ask for the parts of a picture it lost; see
    // media/video_resend.h. Answered only when asked, so an older Mac is told
    // nothing new.
    long long resend = 0;
    FieldNumber(line, "resend", resend);
    if (resend == 1) { inputReply += ",\"resend\":1"; }
    HWND targetWindow =
        targetId ? WindowFromId(static_cast<uint64_t>(targetId)) : nullptr;
    HMONITOR targetMonitor =
        displayName.empty() ? nullptr : MonitorFromDeviceName(ToWide(displayName));
    if (targetWindow || targetMonitor) {
        solstream::media::MediaConfig config;
        config.window = targetWindow;
        config.monitor = targetMonitor;
        config.fps = (UINT) (fps > 0 && fps <= 240 ? fps : 60);
        // An upper bound as well as a lower one. This arrives as a long long
        // and was only ever checked for being too small, so a client asking
        // for five billion bit/s had it wrapped into a UINT -- 705 Mbit/s,
        // a number nobody chose -- and the sender then paced at twice that,
        // which is line rate on any link this runs over. Out of range falls
        // back to the default rather than clamping, because a bitrate that
        // far out is a client bug, not a preference worth honouring.
        config.bitrate =
            (UINT) (bitrate > 1000000 && bitrate <= 500000000 ? bitrate : 20000000);
        // And no more than 8 Mbit -- a megabyte -- per frame on average: a
        // keyframe runs to several times the average, and one of 16 MiB or
        // more cannot be sent at all (see SendPicture). 500 Mbit/s at 1 fps
        // asked for exactly that.
        const UINT perFrameCap = config.fps * 8000000u;
        if (config.bitrate > perFrameCap) {
            Log("[media] %u bit/s at %u fps is more per frame than a picture can "
                "carry; using %u", config.bitrate, config.fps, perFrameCap);
            config.bitrate = perFrameCap;
        }
        // The Mac asks for a canvas so that its crops are pixel-exact
        // against the capture display; when it asks for nothing, the first
        // captured frame decides, exactly as before. Clamped here as well as
        // on the Mac because a number off the wire is a number off the wire:
        // above 4096 the H.264 encoders this runs on open and then never
        // produce a frame, which looks from the Mac like a session that
        // agreed to stream and went silent.
        config.width = (UINT) (width > 0 ? (width > 4096 ? 4096 : width) : 0);
        config.height = (UINT) (height > 0 ? (height > 4096 ? 4096 : height) : 0);
        config.audio = audio != 0;
        config.resend = resend == 1;
        config.videoCodecs = solstream::media::ParseVideoCodecs(videoCodecs);
        // Opus only when named. A bitrate outside what libopus does well with
        // stereo falls back to Standard's, and a packet length other than the
        // three the Mac offers to 10 ms, rather than either being clamped: as
        // with the video's, a number that far out is a client bug.
        if (audioCodec == "opus") {
            config.audioEncoding.codec = solstream::media::AudioEncoding::Codec::Opus;
            config.audioEncoding.bitrate =
                (unsigned) (audioBitrate >= 24000 && audioBitrate <= 510000
                                ? audioBitrate : 128000);
            config.audioEncoding.frameMs =
                (unsigned) (audioFrameMs == 5 || audioFrameMs == 10 || audioFrameMs == 20
                                ? audioFrameMs : 10);
        }
        if (config.audio) {
            audioCodecReply = audioCodec == "opus" ? "opus" : "pcm";
        }
        // The streamed apps' sound only: the processes of every window the
        // Mac is managing, read afresh by the audio thread as they change.
        // Said only when this Windows can do it, so that the Mac hears
        // when it gets the whole PC's sound instead; see audio_source.h.
        if (config.audio) {
            audioSourceReply = solstream::media::AudioSourceReply(
                audioSource == "apps", solstream::media::AppSoundSupported());
            if (audioSourceReply == "apps") {
                config.audioProcesses = [] { return StreamedProcesses(); };
            } else if (audioSource == "apps") {
                Log("[media] only the streamed apps' sound needs Windows build 20348 "
                    "or later; sending the whole PC's");
            }
        }
        config.port = solstream::kDefaultMediaPort;
        // Only for a Mac that sends the stream where its channel went: an
        // older one looks the name up again, and for a name with an address
        // per network card could pick the other one, which a socket bound to
        // this one would refuse.
        long long udp_to_channel = 0;
        FieldNumber(line, "udpToChannel", udp_to_channel);
        config.bindAddress = udp_to_channel == 1 ? ChannelLocalIPv4() : 0;
        // Start does not return until the capture and the encoder have both
        // opened or one of them has failed, so `streaming` below is what
        // happened rather than what was intended. It used to be the latter:
        // capture and encode are set up on the capture thread, this returned
        // as soon as that thread existed, and a WGC or encoder failure
        // arrived seconds later in the host's log only -- the Mac had
        // already closed its picker and sat on "Waiting for video" for ever.
        started = solstream::media::MediaSession::Instance().Start(
                      okm.data(), config, &startError)
                      ? "true" : "false";
        if (started == "true") {
            videoCodecReply = solstream::media::VideoCodecName(
                solstream::media::MediaSession::Instance().Codec());
        }
    } else {
        startError = "no window or display named";
    }
#else
    startError = "this build has no media path";
#endif
    Log("[media] session %llu opened; keys derived; streaming %s%s%s%s%s; sound %s%s%s",
        hcount, started.c_str(), videoCodecReply.empty() ? "" : " ",
        videoCodecReply.c_str(), startError.empty() ? "" : " -- ",
        startError.c_str(), audioCodecReply.empty() ? "off" : audioCodecReply.c_str(),
        audioSourceReply.empty() ? "" : " from ", audioSourceReply.c_str());
    return "{\"type\":\"media\",\"ok\":true,\"ver\":1"
           ",\"hpub\":\"" + hpubHex + "\""
           ",\"hnonce\":\"" + hnonceHex + "\""
           ",\"hcount\":\"" + std::to_string(hcount) + "\""
           ",\"hauth\":\"" + hauth + "\""
           ",\"streaming\":" + started
           + (startError.empty() ? std::string()
                                 : ",\"message\":\"" + JsonEscape(startError) + "\"")
           + (audioCodecReply.empty() ? std::string()
                                      : ",\"audioCodec\":\"" + audioCodecReply + "\"")
           + (audioSourceReply.empty() ? std::string()
                                       : ",\"audioSource\":\"" + audioSourceReply + "\"")
           + (videoCodecReply.empty() ? std::string()
                                      : ",\"videoCodec\":\"" + videoCodecReply + "\"")
           + inputReply
           // This host's version, so a Mac newer than it can say the PC wants
           // updating: a feature both ends must have does nothing, silently,
           // while one end is behind. After authentication, unlike the greeting.
           + ",\"appVersion\":\"" SOLSTREAM_VERSION_STRING "\""
           + ",\"hport\":" + std::to_string(solstream::kDefaultMediaPort) + "}";
}

/// The window a command names by its "id", or null with `refusal` set to the
/// reply: `needs` when there is no id, "no such window" when it names none
/// this host will act on.
HWND WindowArg(const std::string& line, const char* needs, std::string& refusal) {
    long long id = 0;
    if (!FieldNumber(line, "id", id)) {
        refusal = std::string("{\"type\":\"error\",\"message\":\"") + needs + "\"}";
        return nullptr;
    }
    HWND window = WindowFromId(static_cast<uint64_t>(id));
    if (!window) {
        refusal = "{\"type\":\"error\",\"message\":\"no such window\"}";
    }
    return window;
}

/// One command from the client, and the reply to it. See HandleAuth for
/// `channel_cnonce` and `auth_failures`.
std::string HandleCommand(const std::string& line, bool& authenticated,
                          const std::string& challenge,
                          std::string& channel_cnonce, int& auth_failures) {
    std::string command;
    if (!FieldString(line, "cmd", command)) {
        return "{\"type\":\"error\",\"message\":\"missing cmd\"}";
    }

    // Answered before the authentication check, and doing nothing: it exists so
    // a client that is simply idle — sitting in the application picker with no
    // window open — does not look like a client that has vanished. The recv
    // timeout below cannot tell those apart, and dropping the wrong one leaves
    // the Mac holding a socket that is gone, on which every later command fails
    // silently.
    if (command == "ping") {
        return "{\"type\":\"pong\"}";
    }

    // What the host application is doing with itself: its capture display and
    // its media port. For diagnosing a host by hand; the Mac never asks.
    // Before authentication it says only that the agent is listening, which a
    // port scan establishes anyway.
    if (command == "status") {
        std::string out = "{\"type\":\"status\",\"ok\":true";
        out += ",\"agent\":\"listening\"";
        // The rest after the token only: who else is connected, whether a
        // stream is running and which display it captures say something about
        // this PC beyond what a port scan would.
        if (!authenticated) {
            return out + "}";
        }
        out += ",\"clients\":" + std::to_string(g_clients_authenticated.load());
#ifdef SOLSTREAM_MEDIA
        out += ",\"streaming\":"
             + std::string(solstream::media::MediaSession::Instance().Running()
                           ? "true" : "false");
        out += ",\"mediaPort\":" + std::to_string(solstream::kDefaultMediaPort);
#else
        out += ",\"streaming\":false";
#endif
        out += ",\"captureDisplay\":\"" + JsonEscape(ToUtf8(CaptureDisplay())) + "\"";
        out += ",\"virtualDisplay\":"
             + std::string(solstream::HasVirtualDisplayCached() ? "true" : "false");
        out += "}";
        return out;
    }

    if (command == "auth") {
        return HandleAuth(line, authenticated, challenge, channel_cnonce, auth_failures);
    }

    if (g_require_auth && !authenticated) {
        return "{\"type\":\"error\",\"message\":\"unauthenticated\",\"needsAuth\":true}";
    }

    if (command == "media") {
        return HandleMedia(line);
    }

    if (command == "displays") {
        return DisplaysJson(EnumerateDisplays());
    }

    if (command == "windows") {
        return WindowsJson(EnumerateWindows());
    }

    if (command == "apps") {
        // The same cached list `launch` and `icon` check membership against, so
        // the client can only ever name a path it was given.
        return AppsJson(AdvertisedApps());
    }

    if (command == "clipboard") {
        std::string text;
        if (FieldString(line, "text", text)) {
            // Formatting rides beside it when the Mac's copy had some.
            std::string html, rtf, mark;
            FieldString(line, "html", html);
            FieldString(line, "rtf", rtf);
            FieldString(line, "mark", mark);
            return solstream::ClipboardSetJson(text, html, rtf, mark);
        }
        // No text field means "what have you got"; a seq that matches what the
        // Mac already has means it need not ask for the contents.
        long long since = -1;
        FieldNumber(line, "seq", since);
        return solstream::ClipboardAnswerJson(since);
    }

    // Pictures and files in chunks; see transfer.h.
    // A file the PC offered the Mac, a chunk at a time; see send_to_mac.h.
    if (command == "download") {
        long long id = 0, offset = 0, cancel = 0;
        if (!FieldNumber(line, "id", id) || !FieldNumber(line, "offset", offset)) {
            return "{\"type\":\"error\",\"message\":\"download needs id, offset\"}";
        }
        if (FieldNumber(line, "cancel", cancel) && cancel != 0) {
            if (id > 0) {
                solstream::ForgetFileOffer(static_cast<uint64_t>(id));
            }
            return "{\"type\":\"download\",\"ok\":true,\"cancelled\":true}";
        }
        return solstream::DownloadJson(id, offset);
    }

    if (command == "clipboardImage") {
        long long offset = 0, total = 0, seq = -1;
        FieldNumber(line, "offset", offset);
        std::string data;
        if (FieldString(line, "data", data) && FieldNumber(line, "total", total)) {
            std::string mark;
            FieldString(line, "mark", mark);
            return solstream::ClipboardImageSetJson(offset, total, data, mark);
        }
        FieldNumber(line, "seq", seq);
        return solstream::ClipboardImageGetJson(seq, offset);
    }

    if (command == "upload") {
        long long abort = 0;
        if (FieldNumber(line, "abort", abort) && abort != 0) {
            solstream::AbandonUpload();
            return "{\"type\":\"upload\",\"ok\":true,\"aborted\":true}";
        }
        std::string name, data;
        long long offset = 0, total = -1;
        if (!FieldString(line, "name", name) || !FieldString(line, "data", data)
            || !FieldNumber(line, "offset", offset) || !FieldNumber(line, "total", total)) {
            return "{\"type\":\"error\",\"message\":\"upload needs name, offset, total, data\"}";
        }
        return solstream::UploadJson(name, offset, total, data);
    }

    if (command == "clipboardFiles") {
        std::string paths;
        if (!FieldString(line, "paths", paths)) {
            return "{\"type\":\"error\",\"message\":\"clipboardFiles needs paths\"}";
        }
        return solstream::ClipboardFilesJson(paths);
    }

    if (command == "wakeInfo") {
        // What a Mac needs to wake this PC later; see wake.h.
        return solstream::WakeInfoJson();
    }

    if (command == "icon") {
        // Either a window (by id) or a shortcut (by path). Fetched one at a time
        // and on demand, so a picker showing 245 applications does not extract
        // 245 icons before it can draw anything.
        long long id = 0;
        if (FieldNumber(line, "id", id)) {
            HWND window = WindowFromId(static_cast<uint64_t>(id));
            if (!window) {
                return "{\"type\":\"icon\",\"ok\":false,\"id\":\"" + std::to_string(id) + "\"}";
            }
            // A window's own icon is 32 pixels at 100% scaling. Where it is its
            // program's icon, the program has the same picture larger; where it
            // is not, the window's own says what the window is, and is sent.
            const HICON own = WindowIcon(window);
            DWORD pid = 0;
            GetWindowThreadProcessId(window, &pid);
            std::vector<unsigned char> sharp;
            if (solstream::SharpWindowIcon(own, ProcessImagePath(pid), sharp)) {
                return IconReply(std::to_string(id), sharp, kIconSize);
            }
            return IconJson(std::to_string(id), own, false);
        }
        std::string path;
        if (!FieldString(line, "path", path)) {
            return "{\"type\":\"error\",\"message\":\"icon needs id or path\"}";
        }
        const std::wstring wide = ToWide(path);
        if (!IsAdvertisedApp(wide)) {
            return "{\"type\":\"icon\",\"ok\":false,\"id\":\"" + JsonEscape(path) + "\"}";
        }
        // "size" asks for more than the picker's 64: 256 for a launcher in
        // the Mac's Dock. Anything else gets 64, as before it could be asked.
        long long wanted = 0;
        const bool large_wanted = FieldNumber(line, "size", wanted) && wanted >= kLargeIconSize;
        if (IsAppsFolderPath(wide)) {
            // A Store application has no file for ExtractIconEx to read; the
            // shell's image lists are the only way to its icon. 48 pixels
            // for the picker's 64 rather than the 256 drawn down: a Store
            // application's 256 is often its 48 small in the corner, which
            // drawn at 64 would be a speck.
            HICON icon = ShellImageListIcon(wide, large_wanted ? SHIL_JUMBO : SHIL_EXTRALARGE);
            if (!icon) {
                return "{\"type\":\"icon\",\"ok\":false,\"id\":\"" + JsonEscape(path) + "\"}";
            }
            return IconJson(path, icon, true, large_wanted ? kLargeIconSize : kIconSize);
        }
        if (large_wanted) {
            if (HICON jumbo = ShellImageListIcon(wide, SHIL_JUMBO)) {
                return IconJson(path, jumbo, true, kLargeIconSize);
            }
        }
        std::vector<unsigned char> sharp;
        if (solstream::SharpIcon(wide, sharp)) {
            return IconReply(path, sharp, kIconSize);
        }
        // Nothing larger that the shell can vouch for: 32 pixels, stretched.
        HICON large = nullptr;
        // ExtractIconEx resolves a .lnk to its target on its own. A .url is not
        // a file it can read icons from; the shell knows its icon instead.
        if (ExtractIconExW(wide.c_str(), 0, &large, nullptr, 1) == 0 || !large) {
            large = nullptr;
            // COM scoped to the call, as in ShellImageListIcon.
            const HRESULT com =
                CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
            SHFILEINFOW info{};
            if (SHGetFileInfoW(wide.c_str(), 0, &info, sizeof(info), SHGFI_ICON | SHGFI_LARGEICON)) {
                large = info.hIcon;
            }
            if (SUCCEEDED(com)) {
                CoUninitialize();
            }
        }
        if (!large) {
            return "{\"type\":\"icon\",\"ok\":false,\"id\":\"" + JsonEscape(path) + "\"}";
        }
        return IconJson(path, large, true);
    }

    // `canvasLook` changes nothing: a Mac whose window has moved to a larger
    // screen asks what the display would become before it takes the picture
    // down for it. A command of its own, since an older host would read any
    // field it does not know past and change the display.
    if (command == "canvas" || command == "canvasLook") {
        const bool only_look = command == "canvasLook";
        std::string device;
        long long want_w = 0, want_h = 0;
        if (!FieldString(line, "display", device)
            || !FieldNumber(line, "w", want_w) || !FieldNumber(line, "h", want_h)) {
            return "{\"type\":\"error\",\"message\":\"canvas needs display,w,h\"}";
        }
        if (want_w < 640 || want_h < 480 || want_w > 8192 || want_h > 8192) {
            return "{\"type\":\"error\",\"message\":\"canvas size out of range\"}";
        }
        // Only the virtual display this host is capturing. SetDisplayMode writes
        // with CDS_UPDATEREGISTRY, so a name the Mac got wrong — or a host with
        // no virtual display, capturing the primary — would permanently change
        // the resolution of somebody's real monitor. The Mac already only asks
        // for a display it believes is virtual; this is the host not taking its
        // word for it. `ok:false` is what the Mac reads as "the host kept its
        // size", and it carries on at that size.
        const std::wstring wanted = ToWide(device);
        const std::wstring virtual_device = solstream::VirtualDisplayDevice();
        const std::wstring capture_display = CaptureDisplay();
        const bool is_capture = !capture_display.empty()
            && _wcsicmp(wanted.c_str(), capture_display.c_str()) == 0;
        const bool is_virtual =
            (!virtual_device.empty()
             && _wcsicmp(wanted.c_str(), virtual_device.c_str()) == 0)
            || solstream::IsSolStreamDisplayDriver(
                   ToWide(AdapterDescription(wanted.c_str())));
        if (!is_capture || !is_virtual) {
            Log("[agent] canvas refused for %s: not the virtual display being "
                "captured", device.c_str());
            return "{\"type\":\"canvas\",\"ok\":false,\"message\":\"only the "
                   "virtual display being captured can be resized\"}";
        }
        int got_w = 0, got_h = 0;
        int got_hz = 0;
        bool applied = false;
        if (!SetDisplayMode(wanted, (int) want_w, (int) want_h, only_look,
                            got_w, got_h, got_hz, applied)) {
            return "{\"type\":\"canvas\",\"ok\":false,\"message\":\"could not set a display mode\"}";
        }
        if (only_look) {
            return "{\"type\":\"canvasLook\",\"ok\":true,\"w\":" + std::to_string(got_w)
                 + ",\"h\":" + std::to_string(got_h)
                 + ",\"fullScreen\":" + (StreamedAppIsFullScreen() ? "true" : "false") + "}";
        }
        // Windows keeps a display's scaling relative to what it recommends for
        // its size, so a new size can leave a 200% display at 150%, and the
        // window would then offer Set up during and after every stream. Put
        // back after a switch only -- a mode found already there is left as it
        // was -- and only where the new size reaches it.
        if (applied) {
            std::string note;
            // By the capture display's own spelling: the path is found by
            // an exact match, and `wanted` matched it ignoring case.
            solstream::RestoreVirtualDisplayScale(capture_display, note);
            if (!note.empty()) {
                Log("[agent] canvas %dx%d: %s", got_w, got_h, note.c_str());
            }
        }
        char buffer[192];
        // The rate goes back so the Mac can log it. A capture display stuck at
        // 30 Hz otherwise looks exactly like a slow network.
        std::snprintf(buffer, sizeof(buffer),
                      "{\"type\":\"canvas\",\"ok\":true,\"w\":%d,\"h\":%d,\"hz\":%d}",
                      got_w, got_h, got_hz);
        return buffer;
    }

    if (command == "window") {
        long long id = 0;
        if (!FieldNumber(line, "id", id)) {
            return "{\"type\":\"error\",\"message\":\"window needs id\"}";
        }
        return WindowStatusJson(static_cast<uint64_t>(id));
    }

    if (command == "launch") {
        std::string path;
        if (!FieldString(line, "path", path)) {
            return "{\"type\":\"error\",\"message\":\"launch needs path\"}";
        }
        const std::wstring wide = ToWide(path);
        if (!IsAdvertisedApp(wide)) {
            Log("[agent] refused to launch %s: not an advertised application", path.c_str());
            return "{\"type\":\"error\",\"reason\":\"missing\",\"message\":\"not an "
                   "installed application\"}";
        }
        long long timeout = 20000;
        FieldNumber(line, "timeoutMs", timeout);
        timeout = std::min<long long>(std::max<long long>(timeout, 1000), 60000);
        // This blocks until the application shows a window. The agent serves one
        // client at a time, so nothing else is waiting on it, and the alternative
        // — returning immediately and making the Mac poll for an unidentified
        // new window — just moves the same matching problem across the wire.
        LaunchTrouble trouble = LaunchTrouble::None;
        const uint64_t id = LaunchAndWaitForWindow(ToWide(path), (DWORD) timeout, trouble);
        if (trouble == LaunchTrouble::NeedsApproval) {
            return "{\"type\":\"error\",\"reason\":\"approval\",\"message\":\"waiting for an "
                   "answer on the PC's own screen, most likely an administrator prompt\"}";
        }
        if (trouble == LaunchTrouble::Declined) {
            return "{\"type\":\"error\",\"reason\":\"declined\",\"message\":\"the "
                   "administrator prompt was declined on the PC\"}";
        }
        if (trouble == LaunchTrouble::Missing) {
            return "{\"type\":\"error\",\"reason\":\"missing\",\"message\":\"what it "
                   "points at is not on the PC\"}";
        }
        if (trouble == LaunchTrouble::Refused) {
            return "{\"type\":\"error\",\"reason\":\"refused\",\"message\":\"Windows "
                   "would not start it\"}";
        }
        if (id == 0) {
            return "{\"type\":\"error\",\"message\":\"launched, but no window appeared\"}";
        }
        Log("[agent] launched %s -> window %llu", path.c_str(), (unsigned long long) id);
        return WindowStatusJson(id);
    }

    if (command == "place") {
        long long x = 0, y = 0, w = 0, h = 0;
        if (!FieldNumber(line, "x", x) || !FieldNumber(line, "y", y)
            || !FieldNumber(line, "w", w) || !FieldNumber(line, "h", h)) {
            return "{\"type\":\"error\",\"message\":\"place needs id,x,y,w,h\"}";
        }
        // Inside what a virtual desktop can be. Past it the int arithmetic
        // below overflows, and the watcher would hold the window wherever
        // the wrapped numbers put it until the session ends.
        constexpr long long kMaxCoordinate = 32767;
        if (x < -kMaxCoordinate || x > kMaxCoordinate || y < -kMaxCoordinate
            || y > kMaxCoordinate || w < 0 || w > kMaxCoordinate || h < 0 || h > kMaxCoordinate) {
            return "{\"type\":\"placed\",\"ok\":false,\"message\":\"out of range\"}";
        }
        std::string refusal;
        HWND window = WindowArg(line, "place needs id,x,y,w,h", refusal);
        if (!window) {
            return refusal;
        }
        // Moving a window owes it a trip back, as pinning one does; see
        // `topmost`. The Mac asks for both, but a `topmost` refused with every
        // slot taken, or a restore still running, left `place` free to move a
        // window that nothing had recorded -- so it stayed wherever the session
        // put it, on the virtual display, after the session ended.
        WaitForRestoreToFinish(window);
        EnterCriticalSection(&g_lock_cs);
        const int slot = ClaimSlot(window);
        LeaveCriticalSection(&g_lock_cs);
        if (slot == kClaimRestoreInProgress) {
            return "{\"type\":\"placed\",\"ok\":false,\"message\":\"this window is "
                   "still being restored; try again shortly\"}";
        }
        if (slot < 0) {
            Log("[agent] refused place: all %d window slots are taken", kMaxLocks);
            return "{\"type\":\"placed\",\"ok\":false,\"message\":\"too many windows "
                   "are being managed; close one on the Mac first\"}";
        }
        RecordOwedWindows();
        RECT client{};
        long long missed = 0;
        // A window that cannot be resized is moved and keeps its own size; see
        // MoveClientArea. Not a miss: the size it reports is the size it is.
        const bool fixed_size = !IsResizable(window);
        // The target before the move, not after: the watcher drags a locked
        // window back to `desired` every 120 ms, and while the correction loop
        // below ran it was still the OLD rectangle -- each attempt was undone,
        // the loop saw no progress and gave up, and the old place was locked
        // in again. A window that cannot be resized keeps its size.
        EnterCriticalSection(&g_lock_cs);
        const RECT held = g_locks[slot].desired;
        const bool was_held = g_locks[slot].geometry_locked && !g_locks[slot].place_owed
                           && held.right > held.left && held.bottom > held.top;
        LeaveCriticalSection(&g_lock_cs);
        if (!fixed_size) {
            SetLockedGeometry(window, RECT{(LONG) x, (LONG) y, (LONG) (x + w), (LONG) (y + h)});
        }
        // And kept off it until the move is done: two threads moving one window
        // each measure its border from where the other left it.
        EnterCriticalSection(&g_lock_cs);
        g_locks[slot].placing = true;
        g_locks[slot].own_size = {};
        LeaveCriticalSection(&g_lock_cs);
        struct DonePlacing {
            int slot;
            HWND window;
            ~DonePlacing() {
                EnterCriticalSection(&g_lock_cs);
                if (g_locks[slot].window == window) {
                    g_locks[slot].placing = false;
                }
                LeaveCriticalSection(&g_lock_cs);
            }
        } done_placing{slot, window};
        const UINT dpi_before = GetDpiForWindow(window);
        // An application still starting up, or a game loading, that does not
        // answer is not moved. What was asked for stays the target, for the
        // watcher once it answers: put down as where the window happened to be,
        // the lock then held it there, on the PC's own monitor, with the bare
        // virtual display streamed. A window that answers and will not move is
        // another matter, below: holding it to that would be a fight.
        //
        // One held somewhere already stays held there. The Mac is told it was
        // not moved, and goes on showing that part of the display: moved later
        // by the watcher, it was cut off there until the Mac placed it again.
        const bool answers = AnswersWithin(window, kCommandAnswerMs);
        const solstream::UnansweredPlace unanswered = solstream::WhenUnanswered(
            answers, fixed_size, was_held,
            IsOnTheDisplayOf(held, RECT{(LONG) x, (LONG) y, (LONG) (x + w), (LONG) (y + h)}));
        EnterCriticalSection(&g_lock_cs);
        if (g_locks[slot].window == window) {
            g_locks[slot].place_owed = unanswered == solstream::UnansweredPlace::Owed;
            if (unanswered == solstream::UnansweredPlace::Stays) {
                g_locks[slot].desired = held;
            }
        }
        LeaveCriticalSection(&g_lock_cs);
        if (!answers) {
            Log("[place] window %llu is not answering; not moved yet",
                (unsigned long long) IdFromWindow(window));
            return "{\"type\":\"placed\",\"ok\":false,\"message\":\"this window is not "
                   "answering; try again shortly\"}";
        }
        bool ok = fixed_size
            ? MoveClientArea(window, (int) x, (int) y, &client)
            : PlaceClientArea(window, (int) x, (int) y, (int) w, (int) h, &client, &missed);
        // Carried onto a display at another scaling, the application is still
        // handling WM_DPICHANGED -- laying itself out again, and changing its
        // minimum -- when SetWindowPos returns. The reply read both mid-change:
        // the Mac opened on a minimum twice what the window settled at, and
        // corrected it only on its own second look, a second later. One round
        // trip through the window's queue lets that finish first; at most
        // 150 ms, and only on the move that changed the scaling.
        if (ok && GetDpiForWindow(window) != dpi_before) {
            DWORD_PTR ignored = 0;
            SendMessageTimeoutW(window, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 150, &ignored);
            client = ClientAreaInScreen(window);
            if (!fixed_size) {
                missed = PlacementError(client, (int) x, (int) y, (int) w, (int) h);
            }
        }
        // Maximised again by the time the move was done -- a restore from the
        // minimised state that a `focus` started, finishing late, brings back
        // the maximised one -- it fills the display, not the rectangle asked
        // for. Un-maximised and placed once more; a maximised rectangle is
        // never what is held.
        if (ok && !fixed_size && IsZoomed(window)) {
            Log("[place] the window was maximised again; restoring it and placing it once more");
            ok = PlaceClientArea(window, (int) x, (int) y, (int) w, (int) h, &client, &missed);
        }
        // A miss that survived every correction is the application refusing the
        // size, and it is worth a line: it is the difference between "SolStream
        // sized this wrongly" and "this window will not be that shape", and until
        // now nothing anywhere recorded which of the two had happened. Only when
        // it is large enough to see -- an off-by-one on a rounded axis is not news.
        if (missed > 2) {
            const std::string title = WindowTitleForLog(window);
            Log("[place] \"%s\" asked for %lldx%lld at %lld,%lld and settled at "
                "%ldx%ld at %ld,%ld (%lld px out)",
                title.empty() ? "(untitled)" : title.c_str(), w, h, x, y,
                client.right - client.left, client.bottom - client.top,
                client.left, client.top, missed);
        }
        // The Mac asked for this, so it is the new truth — otherwise the watcher
        // would immediately drag the window back to the previous size.
        if (!IsZoomed(window)) {
            SetLockedGeometry(window, client);
        }
        const UINT settled_dpi = MonitorDpi(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST));
        EnterCriticalSection(&g_lock_cs);
        if (g_locks[slot].window == window) {
            g_locks[slot].own_size = {fixed_size, {}, settled_dpi};
        }
        LeaveCriticalSection(&g_lock_cs);
        char buffer[384];
        const ClientLimits limits = ClientSizeLimits(window);
        std::snprintf(buffer, sizeof(buffer),
                      "{\"type\":\"placed\",\"ok\":%s,\"x\":%ld,\"y\":%ld,\"w\":%ld,\"h\":%ld"
                      ",\"minW\":%ld,\"minH\":%ld,\"maxW\":%ld,\"maxH\":%ld"
                      ",\"resizable\":%s,\"border\":%d,\"missed\":%lld}",
                      ok ? "true" : "false",
                      client.left, client.top,
                      client.right - client.left, client.bottom - client.top,
                      limits.minimum.x, limits.minimum.y,
                      limits.maximum.x, limits.maximum.y,
                      limits.resizable ? "true" : "false",
                      // A band to keep the pointer out of only where there is
                      // one: a window that never had a sizing border -- a
                      // borderless game, a dialog -- has none inside its
                      // client area, and the guard only cost it its edges:
                      // an RTS could not pan by touching them.
                      limits.resizable ? ResizeBorderThickness(window) : 0, missed);
        // The title strip the application draws, for the Mac to leave out of
        // the picture when asked, and the program, to remember that by.
        std::string reply(buffer);
        reply.pop_back();
        reply += ",\"titleBar\":" + std::to_string(CachedTitleStripHeight(window));
        reply += ",\"program\":\"" + JsonEscape(ProgramName(window)) + "\"}";
        return reply;
    }

    if (command == "lock") {
        std::string refusal;
        HWND window = WindowArg(line, "lock needs id", refusal);
        if (!window) {
            return refusal;
        }
        long long on = 1;
        FieldNumber(line, "on", on);
        bool ok = true;
        if (on) {
            // A reconnecting Mac asks at once, while its last session's
            // cleanup may still be giving this window back.
            WaitForRestoreToFinish(window);
            ok = LockWindow(window);
        } else {
            UnlockWindow(window);
        }
        char buffer[96];
        std::snprintf(buffer, sizeof(buffer),
                      "{\"type\":\"locked\",\"ok\":%s,\"on\":%s}",
                      ok ? "true" : "false", on ? "true" : "false");
        return buffer;
    }

    if (command == "topmost") {
        std::string refusal;
        HWND window = WindowArg(line, "topmost needs id", refusal);
        if (!window) {
            return refusal;
        }
        long long on = 1;
        FieldNumber(line, "on", on);
        // Pinning a managed window above ordinary ones stops other apps
        // covering the tile. Safe for our own tiles because they never
        // overlap each other.
        //
        // Pinning claims a slot even when the window is not geometry-locked, so
        // that whatever happens to the session — a clean disconnect or a Mac
        // that simply vanishes — the window is known to be owed a trip back
        // down; and it is refused when no slot is free, because a window pinned
        // with nothing recording it stays above everything until its
        // application restarts. The slot is also what makes the watcher report
        // the window closing.
        if (on) {
            WaitForRestoreToFinish(window);
            EnterCriticalSection(&g_lock_cs);
            const int slot = ClaimSlot(window);
            LeaveCriticalSection(&g_lock_cs);
            if (slot == kClaimRestoreInProgress) {
                return "{\"type\":\"error\",\"message\":\"this window is still being "
                       "restored; try again shortly\"}";
            }
            if (slot < 0) {
                Log("[agent] refused topmost: all %d window slots are taken", kMaxLocks);
                return "{\"type\":\"error\",\"message\":\"too many windows are being "
                       "managed; close one on the Mac first\"}";
            }
            RecordOwedWindows();
        }
        // Asynchronous, and refused for a hung window, so an application stuck
        // in its message loop cannot stall the command thread.
        const BOOL ok = !Unresponsive(window)
            && SetWindowPos(window, on ? HWND_TOPMOST : HWND_NOTOPMOST, 0, 0, 0, 0,
                            SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
        char buffer[96];
        std::snprintf(buffer, sizeof(buffer),
                      "{\"type\":\"topmost\",\"ok\":%s,\"on\":%s}",
                      ok ? "true" : "false", on ? "true" : "false");
        return buffer;
    }

    // Quit the streamed application, as its close box would, or with `force`
    // end its process. Only through the window being streamed: the Mac names
    // a window, never a process. See quit_app.h.
    if (command == "quit") {
        std::string refusal;
        HWND window = WindowArg(line, "quit needs id", refusal);
        if (!window) {
            return refusal;
        }
        // A window being streamed, or one the picker lists: the same windows a
        // client can already open and stream, so quitting one gives it nothing
        // new. Never a dialog, a tool window, the shell or SolStream's own window
        // -- IsUserWindow turns all of those away.
        if (!HeldWindow(window, nullptr) && !IsUserWindow(window)) {
            return "{\"type\":\"quit\",\"ok\":false,\"reason\":"
                   "\"That window can't be quit from the Mac.\"}";
        }
        long long force = 0;
        FieldNumber(line, "force", force);
        return solstream::QuitAppJson(window, force != 0);
    }

    if (command == "focus") {
        std::string refusal;
        HWND window = WindowArg(line, "focus needs id", refusal);
        if (!window) {
            return refusal;
        }

        const bool foreground = ForceForeground(window);
        if (!foreground) {
            // Worth a log line of its own: the window still streams, so nothing
            // looks wrong, but the user's keystrokes are going somewhere else.
            const std::string title = WindowTitleForLog(window);
            const HWND holder = GetForegroundWindow();
            const std::string holder_title =
                holder ? WindowTitleForLog(holder) : std::string("nothing");
            Log("[focus] could not take the foreground for \"%s\";"
                " keystrokes will go to \"%s\", which holds it",
                title.c_str(), holder_title.c_str());
        }

        char buffer[128];
        std::snprintf(buffer, sizeof(buffer),
                      "{\"type\":\"focused\",\"ok\":%s,\"foreground\":%s}",
                      foreground ? "true" : "false", foreground ? "true" : "false");
        return buffer;
    }

    return "{\"type\":\"error\",\"message\":\"unknown cmd\"}";
}

// ── Server ───────────────────────────────────────────────────────────────────

// A line torn in half by another thread's send() is a protocol desync the Mac
// cannot recover from -- it has no request ids to resynchronise against, so it
// drops the connection. `g_send_cs` is declared with the push channel, above.
/// Write all of `size` bytes at `data`, or false.
bool SendAll(SOCKET client, const char* data, size_t size) {
    size_t sent = 0;
    while (sent < size) {
        const int n = send(client, data + sent, (int) (size - sent), 0);
        if (n <= 0) {
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

/// Write all of `payload`, or false.
bool SendAll(SOCKET client, const std::string& payload) {
    return SendAll(client, payload.data(), payload.size());
}

/// A line to a socket no session has yet: a knock being answered, or turned
/// away at the door. Never through g_send_cs, which a send to a Mac whose
/// network had gone holds for up to the 30 s send timeout: the knock's own
/// `busy` line waited behind it, and with it the shutdown that would have
/// ended that stuck send.
bool SendKnockLine(SOCKET client, const std::string& text) {
    return SendAll(client, text + '\n');
}

bool SendLine(SOCKET client, const std::string& text) {
    EnterCriticalSection(&g_send_cs);
    // The lock is for the sockets more than one thread writes to: the session's
    // own, which the watchers push on, and the channel's keys. A knock being
    // turned away, or a refusal at the door, has its socket to itself -- and
    // waiting here for a send to a Mac whose network had gone, up to the 30 s
    // send timeout, held the takeover's own `busy` line, and with it the
    // shutdown that would have ended that stuck send: the takeover built for a
    // network change failed in exactly that case.
    bool shared = client == g_push_client;
#ifdef SOLSTREAM_MEDIA
    shared = shared || client == g_channel_socket;
#endif
    if (!shared) {
        LeaveCriticalSection(&g_send_cs);
        return SendAll(client, text + '\n');
    }
    struct Unlock {
        ~Unlock() { LeaveCriticalSection(&g_send_cs); }
    } unlock;

    std::string payload;
#ifdef SOLSTREAM_MEDIA
    if (g_channel.encrypted && client == g_channel_socket) {
        // Sealed and length-prefixed. The newline framing below is not merely
        // unnecessary here, it is unusable: ciphertext contains 0x0A as often
        // as any other byte.
        std::vector<unsigned char> record;
        if (!solstream::media::SealMessage(g_channel, text, record)) {
            Log("[agent] could not seal a %zu-byte message; dropping the client",
                text.size());
            shutdown(client, SD_BOTH);
            return false;
        }
        if (!SendAll(client, (const char*) record.data(), record.size())) {
            // As below: a torn record leaves the channel unusable.
            shutdown(client, SD_BOTH);
            return false;
        }
        return true;
    } else {
        payload = text;
        payload += '\n';
    }
#else
    payload = text;
    payload += '\n';
#endif

    if (!SendAll(client, payload)) {
        // Ended, not carried on: sealing has already moved the channel's
        // counter, so a record that did not all go leaves the Mac a torn one
        // or a counter ahead, and every message after fails its tag -- a
        // session that looks alive and can say nothing. Shut down, the serving
        // thread's next read fails at once and both ends see a plain close.
        shutdown(client, SD_BOTH);
        return false;
    }
    return true;
}


// ── Cursor shape ─────────────────────────────────────────────────────────────
//
// The Mac draws its own pointer over the video, so it has to know what the
// Windows cursor currently *is* — an I-beam over a text field, a resize arrow
// over a split, and so on — or the pointer stays an arrow while it hovers
// things that are plainly not arrows.
//
// Pushed rather than polled. The Mac already polls this socket for window
// status, and the agent serves one command at a time on one thread, so a poll
// fast enough to feel immediate would sit in front of every `place` sent during
// a live resize. This costs one line per actual change instead.
//
// Whether there is a cursor at all is pushed the same way, as the shape
// "hidden". A game reading raw motion hides it -- GLFW games such as Minecraft
// set a null cursor over their window, others call ShowCursor(FALSE) -- and
// shows one again for a menu. The Mac's gaming mode follows that: the mouse is
// taken while it is hidden and given back the moment a shape returns. A Mac
// that predates "hidden" draws its arrow for a name it does not know, which is
// what it drew for a hidden cursor before.
//
// Every push also carries "reportsHidden":1. A shape alone cannot say whether
// the agent behind it would ever send "hidden" -- one that predates it never
// does -- and without that the Mac has to watch a game hide its cursor AND show
// it again before it dares follow, which is a whole round of menus with no
// pointer. Macs that read only "shape" are unaffected by the extra key.

struct NamedCursor {
    const wchar_t* id;
    const char* name;
    HCURSOR handle;
};

/// The standard cursors, resolved once. A custom cursor belonging to some
/// application matches none of them and is reported as "arrow", which is the
/// honest answer: its bitmap means nothing to macOS.
NamedCursor g_cursors[] = {
    {IDC_ARROW, "arrow", nullptr},
    {IDC_IBEAM, "ibeam", nullptr},
    {IDC_WAIT, "wait", nullptr},
    {IDC_CROSS, "crosshair", nullptr},
    {IDC_UPARROW, "uparrow", nullptr},
    {IDC_SIZENWSE, "resizeNWSE", nullptr},
    {IDC_SIZENESW, "resizeNESW", nullptr},
    {IDC_SIZEWE, "resizeWE", nullptr},
    {IDC_SIZENS, "resizeNS", nullptr},
    {IDC_SIZEALL, "move", nullptr},
    {IDC_NO, "no", nullptr},
    {IDC_HAND, "hand", nullptr},
    {IDC_APPSTARTING, "appstarting", nullptr},
    {IDC_HELP, "help", nullptr},
};

HANDLE g_cursor_thread = nullptr;
const char* CursorName(HCURSOR cursor) {
    // Before the table, so a system cursor that failed to load (a null handle)
    // cannot match a cursor that could not be read.
    if (cursor == nullptr) {
        return "arrow";
    }
    for (NamedCursor& known : g_cursors) {
        if (known.handle == nullptr) {
            known.handle = LoadCursorW(nullptr, known.id);
        }
        if (known.handle == cursor) {
            return known.name;
        }
    }
    return "arrow";
}

/// Whether an application has taken the cursor off the screen -- a game reading
/// the mouse itself -- rather than Windows simply not drawing one.
///
/// GLFW and SDL hide it with SetCursor(NULL), which leaves no handle; others
/// call ShowCursor(FALSE), which clears CURSOR_SHOWING. But Windows clears that
/// flag on its own as well: for pen and touch input, which it marks
/// CURSOR_SUPPRESSED, and on a PC with no mouse, whose display count starts
/// below zero and stays there whatever SendInput does. Neither is a game asking
/// for the mouse. Reported as hidden, they would put "hidden" in place of every
/// shape for as long as they last -- no I-beam over a text field even in
/// desktop mode -- and have gaming mode take the mouse over a menu.
bool HiddenByApplication(const CURSORINFO& info) {
    if (info.hCursor == nullptr) {
        return true;
    }
    if ((info.flags & CURSOR_SHOWING) != 0 || (info.flags & CURSOR_SUPPRESSED) != 0) {
        return false;
    }
    return GetSystemMetrics(SM_MOUSEPRESENT) != 0;
}

/// The input desktop's name -- "Default" for the user's own, "Winlogon" for
/// UAC, Ctrl+Alt+Del and the lock screen, "Screen-saver" -- or empty when it
/// cannot be opened, which only those secure ones do to us.
std::wstring InputDesktopName() {
    HDESK input = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
    if (!input) {
        return {};
    }
    wchar_t name[64] = {};
    const BOOL named = GetUserObjectInformationW(input, UOI_NAME, name, sizeof(name), nullptr);
    CloseDesktop(input);
    return named ? name : L"";
}

/// Whether the desktop taking input is the user's own, rather than the lock
/// screen, Ctrl+Alt+Del or a UAC prompt -- which a process in the user's
/// session cannot open, or finds under another name.
bool OnUserDesktop() {
    return _wcsicmp(InputDesktopName().c_str(), L"Default") == 0;
}

/// What InputBlockedReason says when it cannot tell: no window in front for
/// a moment, a process gone. The last answer stands.
constexpr const char* kBlockedUnknown = "?";

/// Why the Mac's input cannot reach the PC now: "secureDesktop" -- a UAC
/// prompt, Ctrl+Alt+Del or the lock screen has it -- "screenSaver", or
/// "elevated", with the app's name in `app`: the window in front runs at a
/// higher integrity than this host, and Windows drops what is sent to it
/// without a word, SendInput saying it worked. Empty when nothing is in the
/// way, kBlockedUnknown when it cannot be told.
std::string InputBlockedReason(std::string& app) {
    app.clear();
    const std::wstring desktop = InputDesktopName();
    if (_wcsicmp(desktop.c_str(), L"Screen-saver") == 0) {
        return "screenSaver";
    }
    if (_wcsicmp(desktop.c_str(), L"Default") != 0) {
        return "secureDesktop";
    }
    // Read until it works: one failed read must not turn the check off for
    // the life of the host.
    static DWORD own = 0;
    if (own == 0) {
        own = solstream::IntegrityOf(GetCurrentProcess());
        if (own == 0 || own == MAXDWORD) {
            own = 0;
            return kBlockedUnknown;
        }
    }
    const HWND front = GetForegroundWindow();
    DWORD pid = 0;
    if (!front || !GetWindowThreadProcessId(front, &pid) || pid == 0) {
        return kBlockedUnknown;
    }
    if (pid == GetCurrentProcessId()) {
        return {};
    }
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) {
        return kBlockedUnknown;
    }
    const DWORD theirs = solstream::IntegrityOf(process);
    std::string reason;
    if (theirs == 0) {
        reason = kBlockedUnknown;
    } else if (theirs > own) {
        wchar_t path[MAX_PATH] = {};
        DWORD length = MAX_PATH;
        if (QueryFullProcessImageNameW(process, 0, path, &length)) {
            const wchar_t* base = wcsrchr(path, L'\\');
            app = ToUtf8(base ? base + 1 : path);
        }
        reason = "elevated";
    }
    CloseHandle(process);
    return reason;
}

DWORD WINAPI CursorWatcherProc(LPVOID parameter) {
    const LONG mine = (LONG) (LONG_PTR) parameter;
    HCURSOR last = nullptr;
    bool last_hidden = false;
    bool logged_once = false;
    // Whether input can reach the PC, said when it changes; see
    // InputBlockedReason. Twice a second: it opens a desktop and a process.
    std::string blocked_said;
    std::string blocked_app_said;
    int blocked_tick = 0;
    while (InterlockedCompareExchange(&g_cursor_generation, 0, 0) == mine) {
        if (InterlockedCompareExchange(&g_push_authorised, 0, 0) == 0) {
            blocked_said.clear();
            blocked_app_said.clear();
            // Not authenticated yet. Forget the last state too, so the first
            // push after authentication carries the current one rather than
            // being skipped as unchanged.
            last = nullptr;
            last_hidden = false;
            Sleep(40);
            continue;
        }
        if (++blocked_tick >= 12) {
            blocked_tick = 0;
            std::string app;
            const std::string reason = InputBlockedReason(app);
            if (reason != kBlockedUnknown
                && (reason != blocked_said || app != blocked_app_said)) {
                // Only to a Mac that understands it, and only from this
                // watcher's own session; to any other this is nothing, and
                // is tried again on the next change.
                if (PushLine("{\"type\":\"inputBlocked\",\"reason\":\"" + reason
                                 + "\",\"app\":\"" + JsonEscape(app) + "\"}",
                             mine, solstream::kPushInputBlocked)) {
                    Log("[input] %s", reason.empty() ? "input reaches the PC again"
                                       : reason == "elevated"
                                           ? ("the window in front runs as administrator ("
                                              + app + ")").c_str()
                                           : ("the input is on another desktop (" + reason
                                              + ")").c_str());
                }
                blocked_said = reason;
                blocked_app_said = app;
            }
        }
        CURSORINFO info{};
        info.cbSize = sizeof(info);
        const bool read = GetCursorInfo(&info) != FALSE;
        // The lock screen, Ctrl+Alt+Del or a UAC prompt has the input: no
        // application is hiding the cursor there, whatever the last one did,
        // and nothing on the Mac can answer them. A game's "hidden" carried
        // over had the Mac keep the mouse over a picture of the lock screen
        // until the PC was unlocked. Asked only when it matters -- a cursor
        // that would be reported hidden, or a read that failed -- since it
        // opens a desktop handle; and asked of the reading now, not the last
        // report, or a lock screen that reads as hidden would alternate.
        const bool would_hide = read && HiddenByApplication(info);
        const bool elsewhere = (!read || would_hide) && !OnUserDesktop();
        if (!read && !elsewhere) {
            // A failed read on the user's own desktop says nothing about the
            // application, so the last state stands and nothing is sent.
            // Either answer could be wrong: "hidden" has the Mac take the
            // mouse for a game that never asked, and a shape gives it back
            // from one that still wants it.
            Sleep(40);
            continue;
        }
        if (elsewhere) {
            info.flags = CURSOR_SHOWING;
            info.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        }
        const bool hidden = !elsewhere && would_hide;
        // No handle while hidden: a game swapping cursors it never shows is no
        // change worth a line.
        HCURSOR current = hidden ? nullptr : info.hCursor;
        if (!logged_once) {
            logged_once = true;
            Log("[cursor] reporting shape changes (currently %s)",
                hidden ? "hidden" : CursorName(current));
        }
        if (current != last || hidden != last_hidden) {
            if (hidden != last_hidden) {
                // One line per hide and show: when the Mac holds on to the
                // mouse in a menu, this says whether the PC ever said so.
                Log("[cursor] %s", hidden ? "hidden" : "shown again");
            }
            last = current;
            last_hidden = hidden;
            std::string line = "{\"type\":\"cursor\",\"shape\":\"";
            line += hidden ? "hidden" : CursorName(current);
            line += "\",\"reportsHidden\":1}";
            // Only while this watcher is still the current one; see PushLine.
            const bool sent = PushLine(line, mine);
            if (!sent) {
                break;
            }
        }
        Sleep(40);
    }
    return 0;
}

/// Open the push channel for this client and start watching the cursor.
///
/// The socket registered here is the one the window watcher reports closures on
/// too, so this has to run for every client, not only the ones interested in the
/// cursor.
void StartCursorWatcher(SOCKET client, bool authorised) {
    // Under the lock the window watcher and the cursor watcher both read it
    // under. Only the clearing in StopCursorWatcher used to be, and a SOCKET is
    // not written atomically -- so the two threads that read this while it was
    // being assigned could see neither the old value nor the new one.
    EnterCriticalSection(&g_send_cs);
    g_push_client = client;
    InterlockedExchange(&g_push_features, 0);
    g_follow_epoch.fetch_add(1);
    InterlockedExchange(&g_push_authorised, authorised ? 1 : 0);
    LeaveCriticalSection(&g_send_cs);
    const LONG generation = InterlockedIncrement(&g_cursor_generation);
    g_cursor_thread = CreateThread(nullptr, 0, CursorWatcherProc,
                                   (LPVOID) (LONG_PTR) generation, 0, nullptr);
}

void StopCursorWatcher() {
    // Retire this generation: the thread leaves at its next look, and one that
    // outlives the wait below can never be the current one again.
    InterlockedIncrement(&g_cursor_generation);
    if (g_cursor_thread) {
        // Bounded by the 40ms poll, so this is a short wait, and it has to
        // happen before the socket closes underneath the thread.
        WaitForSingleObject(g_cursor_thread, 2000);
        CloseHandle(g_cursor_thread);
        g_cursor_thread = nullptr;
    }
    // Under the send lock, so the window watcher — which is not joined here —
    // cannot be holding this socket while it is retired.
    EnterCriticalSection(&g_send_cs);
    g_push_client = INVALID_SOCKET;
    InterlockedExchange(&g_push_authorised, 0);
    InterlockedExchange(&g_push_features, 0);
    g_follow_epoch.fetch_add(1);
    LeaveCriticalSection(&g_send_cs);
    // A link clicked or a file offered for this session is not the next one's:
    // that may be another Mac.
    std::lock_guard<std::mutex> lock(g_links_cs);
    g_links_pending.clear();
    for (const uint64_t id : g_offers_pending) {
        solstream::ForgetFileOffer(id);
    }
    g_offers_pending.clear();
}

/// A session that has proved the token may go this long without saying anything.
///
/// Without a receive timeout at all, a peer that vanishes without a FIN (sleep,
/// VPN drop, cable pull) leaves this blocked in recv forever, and because the
/// accept loop is single-client the agent never serves anyone again.
constexpr DWORD kIdleTimeoutMs = 30000;

/// And this long before it has proved anything.
///
/// A socket that has authenticated nothing is not owed a session's patience: it
/// is holding the one slot, and for as long as it does the paired Mac is turned
/// away. Thirty seconds of that, on repeat, is a denial of service that costs
/// the attacker one connect() and nothing else.
///
/// Not "a few seconds", though, because the legitimate pre-auth state is a
/// person reading the pairing token off the Windows screen and typing it into a
/// sheet on the Mac -- the connection stays open across all of it. What keeps
/// that socket alive is the Mac's ten-second heartbeat, so anything at or below
/// ten seconds here would drop somebody in the middle of typing.
constexpr DWORD kPreAuthTimeoutMs = 15000;

/// And this long in total, however busy it is.
///
/// The timeout above bounds nothing on its own, which is the trap this closes.
/// SO_RCVTIMEO is applied per recv() call, so every byte that arrives starts
/// those fifteen seconds again: anyone who can open this port can hold the
/// agent's only client slot for as long as they like by writing one byte every
/// fourteen seconds, and never authenticating. While they hold it the paired
/// Mac has to ask for the place (see ListenForTakeover), and one that cannot --
/// a Mac still to be paired, or one that finds every listener taken -- is kept
/// out: it reconnects, is turned away, backs off and reconnects, for ever.
///
/// This clock starts when the socket is accepted and nothing resets it.
///
/// Two minutes rather than the fifteen seconds above, because the one thing
/// that legitimately keeps a connection here unproved is a person reading a
/// 32-character pairing token off the PC's screen and typing it into a sheet on
/// the Mac. There is no clipboard between the two machines until they are
/// paired, so that is half a minute of careful typing for most people, and the
/// Mac cannot hold its place across a drop: it re-asks from scratch, on a second
/// sheet over the first, with whatever was typed into the first one buried under
/// it. A budget short enough to inconvenience a squatter is therefore short
/// enough to make pairing impossible, and a squatter who is disconnected simply
/// reconnects — what this is worth is that the hold is now finite and logged,
/// not that it is prevented.
constexpr ULONGLONG kPreAuthDeadlineMs = 120000;
/// The longest line a client may send before it has proved the token.
constexpr size_t kMaxPreAuthLineBytes = 16 * 1024;

/// How many rejected proofs one connection may make before it is dropped.
///
/// Guessing 16 random bytes is not a real attack; what needs bounding is one
/// socket guessing for ever while it holds the only client slot.
///
/// Three, not one, because a person who mistypes a token should be told so and
/// allowed another go on the same connection, and the Mac re-asks in place when
/// a proof comes back refused.
constexpr int kMaxAuthFailures = 3;

// ── The session's holder ─────────────────────────────────────────────────────
//
// Which Mac holds the one session, so that the same Mac coming back from a
// network change can take it over rather than be told it is busy with itself
// (session_takeover.h).
//
// All these fields are guarded by g_holder_mutex. The socket is cleared under
// it BEFORE the serving thread closes the socket, so a takeover that shuts the
// holder down can never reach a handle Winsock has since given to somebody
// else -- it reuses SOCKET values freely.
std::mutex g_holder_mutex;
SOCKET g_holder_socket = INVALID_SOCKET;
/// The id that Mac sent with its auth proof; empty for one that sent none.
std::string g_holder_id;
/// Which of that Mac's connections it is, by the random value the same line
/// named it by; empty for one that named none. Taken only from a line that
/// proved the token, and never written to the log. That proof does not cover
/// it, any more than it does the id: changing it on the way here gets nobody a
/// session, since asking for one takes a proof of its own.
std::string g_holder_session;
/// When it proved the token.
unsigned long long g_holder_since = 0;
/// Set by a takeover, read by the serving thread on its next wakeup.
bool g_holder_retiring = false;
/// When the holder was last heard from: by the serving thread's reads, and by
/// knocks that find more waiting unread than before (session_takeover.h).
solstream::HolderHearing g_holder_hearing;

/// The connection in the one slot while it has proved nothing: a Mac at its
/// token sheet, a stranger, or a paired Mac a round trip from proving itself.
/// Under the same mutex, cleared before its socket is closed for the same
/// reason, and never set together with g_holder_socket.
SOCKET g_occupant_socket = INVALID_SOCKET;
/// When it got the slot.
unsigned long long g_occupant_since = 0;
/// Set by a paired Mac that is taking its place.
bool g_occupant_retiring = false;

/// Record `client` as holding the slot with nothing proved.
void BecomeOccupant(SOCKET client) {
    std::lock_guard<std::mutex> lock(g_holder_mutex);
    g_occupant_socket = client;
    g_occupant_since = GetTickCount64();
    g_occupant_retiring = false;
}

/// Record `client` as the session's holder, the moment it is authenticated.
/// False when a paired Mac has already been given its place.
///
/// This is where a connection proving the token and a Mac asking for its place
/// are put in order, by who has the mutex first. Here first, and the Mac that
/// asked finds a holder and gives way. The other first, and this connection's
/// socket is already shut down, so it could not be served whatever this said.
bool BecomeHolder(SOCKET client, const std::string& id, const std::string& session) {
    std::lock_guard<std::mutex> lock(g_holder_mutex);
    if (g_occupant_socket == client) {
        if (g_occupant_retiring) {
            return false;
        }
        g_occupant_socket = INVALID_SOCKET;
    }
    g_holder_socket = client;
    g_holder_id = id;
    g_holder_session = session;
    g_holder_since = GetTickCount64();
    g_holder_retiring = false;
    g_holder_hearing = solstream::HeardFresh(g_holder_since);
    return true;
}

/// Bytes waiting unread on `socket`, or nothing known.
bool UnreadBytes(SOCKET socket, unsigned long long& unread) {
    u_long waiting = 0;
    if (ioctlsocket(socket, FIONREAD, &waiting) != 0) {
        return false;
    }
    unread = waiting;
    return true;
}

/// The serving thread has read from `client`: see solstream::HearingRead.
void HeardFromHolder(SOCKET client, unsigned long long sent_by) {
    unsigned long long left = 0;
    const bool known = UnreadBytes(client, left);
    std::lock_guard<std::mutex> lock(g_holder_mutex);
    if (g_holder_socket != client) {
        return;
    }
    solstream::HearingRead(g_holder_hearing, sent_by, known ? left : g_holder_hearing.unread);
}

/// Whether a takeover has asked `client` to end, session or none.
bool SessionRetired(SOCKET client) {
    std::lock_guard<std::mutex> lock(g_holder_mutex);
    return (g_holder_socket == client && g_holder_retiring)
        || (g_occupant_socket == client && g_occupant_retiring);
}

enum class ClientWait { Readable, Idle, Retired, Failed };

/// Wait for `client` to send something, for at most `idle_ms` of silence.
///
/// A select() on a short tick rather than one recv() blocking for the whole of
/// the idle timeout, because a session that the same Mac has taken over has to
/// END: its recv() would otherwise sit there for thirty seconds holding the
/// slot the Mac is waiting for. shutdown() from another thread is not promised
/// to wake a blocked recv() on Windows, and closesocket() from another thread
/// would free a handle this thread is still using. Polling a flag is neither.
ClientWait AwaitClient(SOCKET client, DWORD idle_ms) {
    const ULONGLONG since = GetTickCount64();
    for (;;) {
        if (SessionRetired(client)) {
            return ClientWait::Retired;
        }
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(client, &readable);
        timeval tick{0, 250 * 1000};
        const int ready = select(0, &readable, nullptr, nullptr, &tick);
        if (ready == SOCKET_ERROR) {
            return ClientWait::Failed;
        }
        if (ready > 0) {
            return ClientWait::Readable;
        }
        if (GetTickCount64() - since >= idle_ms) {
            return ClientWait::Idle;
        }
    }
}

void ServeClient(SOCKET client) {
    // Raised to kIdleTimeoutMs the moment the client authenticates, below.
    DWORD timeout_ms = g_require_auth ? kPreAuthTimeoutMs : kIdleTimeoutMs;
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, (const char*) &timeout_ms, sizeof(timeout_ms));
    // Before the greeting, so nothing this connection does can shorten what it
    // is measured against.
    const ULONGLONG accepted_at = GetTickCount64();
    const DWORD send_timeout_ms = kIdleTimeoutMs;
    setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, (const char*) &send_timeout_ms,
               sizeof(send_timeout_ms));
    BOOL keepalive = TRUE;
    setsockopt(client, SOL_SOCKET, SO_KEEPALIVE, (const char*) &keepalive, sizeof(keepalive));

#ifdef SOLSTREAM_MEDIA
    // BEFORE the greeting, not after it. Every connection starts in the clear
    // and negotiates again, and a channel left encrypted by the last client
    // would seal THIS client's plaintext hello with keys it has never heard of
    // -- binary where it is reading newline-JSON, on the very first line. This
    // reset used to sit below the send, where it could not prevent that. Winsock
    // also reuses SOCKET values freely, so clearing the binding here is what
    // stops a recycled handle from inheriting the last connection's keys.
    ResetChannel();
#endif

    // Greet with the protocol version and the display list, so the Mac can pick
    // its capture display without a round trip.
    const std::string hostname = ComputerName();

    // The greeting says whether a token is needed, so the Mac can ask for one up
    // front rather than discovering it by having a command refused.
    // Fresh per connection, so a proof recorded off the wire is worth nothing on
    // the next one. Generated even when no auth is required, because the same
    // value seeds the media key schedule later and the handshake should not have
    // two shapes.
    const std::string challenge = RandomHex(32);

    std::string hello = "{\"type\":\"hello\",\"version\":";
    hello += std::to_string(kProtocolVersion);
    hello += ",\"host\":\"" + JsonEscape(hostname) + "\"";
    hello += ",\"needsAuth\":" + std::string(g_require_auth ? "true" : "false");
    hello += ",\"challenge\":\"" + challenge + "\"";
#ifdef SOLSTREAM_MEDIA
    // Advertised rather than assumed. A client that does not understand it goes
    // on speaking newline-JSON, and a host that does not offer it never has a
    // client try: a mismatch here is not a degraded channel, it is a socket
    // where each end is reading the other's bytes as the wrong thing entirely.
    hello += ",\"channelCrypto\":2";
#endif
    hello += "}";
    if (!SendLine(client, hello)) {
        return;
    }
    // The display list is only volunteered to a client that has no authenticating
    // to do; otherwise it would leak the machine's monitor layout to anyone who
    // can open a socket.
    bool authenticated = !g_require_auth;
    // Whatever this function returns through, the count comes back down with
    // it: there are several early returns below and one of them forgotten would
    // leave the window claiming a Mac that had gone.
    struct AuthCount {
        const bool& live;
        ~AuthCount() {
            if (live) {
                g_clients_authenticated.fetch_sub(1);
            }
        }
    } counted{authenticated};
    // And the holder's record goes with it, or the occupant's, under their lock
    // and before the caller closes this socket -- see g_holder_mutex.
    struct Holding {
        SOCKET socket;
        ~Holding() {
            std::lock_guard<std::mutex> lock(g_holder_mutex);
            if (g_holder_socket == socket) {
                g_holder_socket = INVALID_SOCKET;
                g_holder_id.clear();
                g_holder_session.clear();
                g_holder_retiring = false;
            }
            if (g_occupant_socket == socket) {
                g_occupant_socket = INVALID_SOCKET;
                g_occupant_retiring = false;
            }
        }
    } holding{client};
    if (authenticated) {
        // Loopback, which needs no token and is therefore already a session.
        // It names nobody, so nothing can take it over.
        g_clients_authenticated.fetch_add(1);
        // Counted in, then checked, as an authenticated Mac is below.
        if (solstream::update::InstallStarting()) {
            Log("[agent] let go of a loopback session: an update is being installed");
            return;
        }
        // Never an occupant, so never refused.
        BecomeHolder(client, std::string(), std::string());
        if (!SendLine(client, DisplaysJson(EnumerateDisplays()))) {
            return;
        }
    } else {
        BecomeOccupant(client);
    }

    std::string buffer;
    /// How far into `buffer` a newline has already been looked for.
    size_t scanned = 0;
    // Transfers move ~700 KB records; 4 KB per pass was ~170 passes each, every
    // one an ioctlsocket, a select, a mutex and a second ioctlsocket.
    std::vector<char> chunk(64 * 1024);
    // Per connection, deliberately: a fresh socket is a fresh three guesses, and
    // the point is not to make guessing hard — the token is 16 random bytes —
    // but to stop one socket guessing for ever while holding the slot.
    int auth_failures = 0;
    // Set once a line has outgrown the cap, and cleared at the newline that ends
    // it. The rest of an oversized line has not arrived yet — it comes in later
    // recv() chunks — so this cannot be a one-off scan of what is in hand.
    bool discarding = false;
    // When this thread last stopped waiting and went to handle what arrived.
    ULONGLONG busy_since = GetTickCount64();
    for (;;) {
        // Anything already waiting came while the last command ran, which can
        // be a minute for a launch. Said to have been sent no later than that
        // command started, so a Mac whose network went in the middle of it is
        // not counted as heard from the moment the command returns.
        unsigned long long waiting = 0;
        const bool came_while_busy = UnreadBytes(client, waiting) && waiting > 0;
        const ClientWait waited = AwaitClient(client, timeout_ms);
        if (waited == ClientWait::Retired) {
            if (authenticated) {
                Log("[agent] ending this session: the Mac that held it has taken it over");
            }
            return;
        }
        if (waited == ClientWait::Failed) {
            return;
        }
        bool idle = waited == ClientWait::Idle;
        int n = SOCKET_ERROR;
        if (!idle) {
            // The receive timeout set above still stands behind this, for a
            // recv() that blocks although select() said there was something.
            n = recv(client, chunk.data(), static_cast<int>(chunk.size()), 0);
            idle = n == SOCKET_ERROR && WSAGetLastError() == WSAETIMEDOUT;
        }
        if (idle) {
            Log("[agent] client at %s idle for %lus%s, dropping", t_peer.c_str(),
                (unsigned long) (timeout_ms / 1000),
                authenticated ? "" : " without authenticating");
            return;
        }
        if (n <= 0) {
            return;
        }
        const ULONGLONG received_at = GetTickCount64();
        HeardFromHolder(client, came_while_busy ? busy_since : received_at);
        busy_since = received_at;
        // Here, on every wakeup, and before a single byte of what arrived is
        // looked at. Anywhere further down and some framing state ducks it: the
        // oversized-line discard below leaves the loop early, so a client that
        // sends an endless line and no newline would never reach a check placed
        // after it -- which is exactly the shape of the traffic this bounds.
        if (!authenticated && GetTickCount64() - accepted_at >= kPreAuthDeadlineMs) {
            Log("[agent] client at %s held the socket for %llus without authenticating, "
                "dropping", t_peer.c_str(),
                (unsigned long long) (kPreAuthDeadlineMs / 1000));
            return;
        }
        buffer.append(chunk.data(), static_cast<size_t>(n));

        if (discarding) {
            const size_t end = buffer.find('\n');
            if (end == std::string::npos) {
                buffer.clear();
                scanned = 0;
                continue;
            }
            buffer.erase(0, end + 1);
            scanned = 0;
            discarding = false;
        }

        // Two framings, and which one is in force changes exactly once per
        // connection: newline-delimited until the auth reply has gone out,
        // length-prefixed records after it. Reading one as the other produces
        // garbage rather than an error, which is why the switch happens on the
        // send side first and is never negotiated twice.
        for (;;) {
            std::string line;
#ifdef SOLSTREAM_MEDIA
            if (g_channel.encrypted) {
                bool fatal = false;
                if (!solstream::media::OpenMessage(g_channel, buffer, line, fatal)) {
                    if (fatal) {
                        Log("[agent] a record on the encrypted channel did not "
                            "authenticate; dropping the client");
                        return;
                    }
                    break;   // more bytes needed
                }
            } else
#endif
            {
                // From where the last look stopped: searched from the start
                // every time, a long line cost a scan of all of it per 4 KB
                // that arrived -- some 2 GB of scanning for one 4 MB line.
                const size_t newline = buffer.find('\n', scanned);
                if (newline == std::string::npos) {
                    scanned = buffer.size();
                    break;
                }
                line = buffer.substr(0, newline);
                buffer.erase(0, newline + 1);
                scanned = 0;
            }
            if (!line.empty() && line.back() == '\r') {
                line.pop_back();
            }
            if (line.empty()) {
                continue;
            }
            // Not let in once an update has begun: a Mac accepted before it
            // started -- at the token prompt, or part way through reconnecting --
            // proved itself after, and was streaming when the installer stopped
            // this host. Closed without a word, as a new connection is then, so
            // its reconnect finds the new host; not refused, which would have it
            // forget its token.
            if (!authenticated && solstream::update::InstallStarting()) {
                Log("[agent] closed an unauthenticated connection: an update is being "
                    "installed");
                return;
            }
            const bool was_authenticated = authenticated;
            std::string channel_cnonce;
            const std::string reply =
                HandleCommand(line, authenticated, challenge, channel_cnonce, auth_failures);
            // Counted in before this looks, and the updater sets its flag
            // before it counts: so one of the two always sees the other. A Mac
            // that proved itself as an update began is let go here, unanswered,
            // as above; the count comes back down as this returns.
            if (authenticated && !was_authenticated && solstream::update::InstallStarting()) {
                Log("[agent] let go of a Mac that authenticated as an update began");
                return;
            }
            // Recorded before it is answered, so that a paired Mac asking for
            // this place finds either a holder or a connection that has proved
            // nothing, never one that has and is not written down yet. Closed
            // without a word when it was too late: this Mac's token is good, and
            // its reconnect asks as any other does.
            if (authenticated && !was_authenticated) {
                // Who this is, from the line that proved it. A Mac that
                // predates the fields sends none: without an id its session is
                // one nobody can take over, and without a name one that is
                // waited for.
                std::string id;
                if (!FieldString(line, "client", id) || !solstream::IsClientId(id)) {
                    id.clear();
                }
                std::string session;
                if (!FieldString(line, "session", session) || !solstream::IsClientId(session)) {
                    session.clear();
                }
                if (!BecomeHolder(client, id, session)) {
                    Log("[agent] let go of a Mac that authenticated as another was given its "
                        "place");
                    return;
                }
            }
            // The reply and the switch to sealed records under one hold of the
            // send lock: in between, a push -- authorised from the start on
            // loopback -- went out as a plain line after the Mac had begun
            // reading sealed ones. The lock is re-entrant, so SendLine takes
            // it again inside.
            EnterCriticalSection(&g_send_cs);
            if (!SendLine(client, reply)) {
                LeaveCriticalSection(&g_send_cs);
                return;
            }
#ifdef SOLSTREAM_MEDIA
            // AFTER the reply, never before: the client is still reading lines
            // until it has read the one that says the proof was accepted.
            const bool promoted = !channel_cnonce.empty() && !g_channel.encrypted;
            if (promoted) {
                g_channel.Adopt(g_pending_channel);
                g_channel.encrypted = true;
                g_channel_socket = client;
            }
            LeaveCriticalSection(&g_send_cs);
            if (promoted) {
                Log("[agent] the channel is encrypted from here, "
                    "with an ephemeral key");
            }
#else
            LeaveCriticalSection(&g_send_cs);
#endif
            // Authenticating completes the greeting: the display list is part of
            // the hello sequence, withheld until now, and the Mac waits for it
            // before doing anything else.
            if (!was_authenticated && authenticated) {
                // A session may now be quiet for as long as a session may: the
                // Mac polls nothing while it sits in the application picker,
                // and the short pre-auth budget above exists to bound a socket
                // that has proved nothing, not to hurry one that has.
                timeout_ms = kIdleTimeoutMs;
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO,
                           (const char*) &timeout_ms, sizeof(timeout_ms));
                // And what it can be told, before anything is.
                std::string pushes;
                FieldString(line, "pushes", pushes);
                InterlockedExchange(&g_push_features, solstream::PushFeaturesFrom(pushes));
                InterlockedExchange(&g_push_authorised, 1);
                // HDR may have been turned on while no Mac was here.
                g_displays_said_changed = true;
                if (g_watcher_wake) { SetEvent(g_watcher_wake); }
                if (!SendLine(client, DisplaysJson(EnumerateDisplays()))) {
                    return;
                }
            }
            // After the reply, never before it: a client whose last guess was
            // wrong has to be told so, or the Mac shows a token sheet that never
            // says the token was refused and the person retypes the same thing.
            if (!authenticated && auth_failures >= kMaxAuthFailures) {
                LogRefusal("[agent] dropping the client at %s after %d refused proofs",
                    t_peer.c_str(), auth_failures);
                return;
            }
        }

        // A client that never sends a newline must not grow this unbounded —
        // but refuse the line, not the client. Dropping the connection is far
        // more destructive than it sounds: closing the socket runs UnlockAll(),
        // which pulls every streamed window off the virtual display and back
        // onto the real desktop, in the middle of a session the user is still
        // watching. The Mac does reconnect and re-assert every window now, but
        // the media session does not come back with it -- so what this costs is
        // still a live picture of a window that has been moved out from under it.
        // Before the token is proved, a line is an auth request, well under a
        // kilobyte: a peer that has proved nothing gets no 4 MB to make this
        // host hold and scan. A sealed record is bounded by what may be sealed.
        size_t limit = authenticated ? solstream::kMaxLineBytes : kMaxPreAuthLineBytes;
#ifdef SOLSTREAM_MEDIA
        if (g_channel.encrypted) {
            limit = 4 + solstream::media::kMaxChannelMessage + solstream::smt::kOverhead;
        }
#endif
        if (buffer.size() > limit) {
#ifdef SOLSTREAM_MEDIA
            // Newline framing only. Everything above -- clearing the buffer,
            // then resynchronising on the next '\n' -- describes a line, and on
            // the encrypted channel there are no lines: there is a length
            // prefix and a sealed record, and 0x0A occurs in ciphertext as
            // often as any other byte. Run here it threw away half of a record,
            // then treated an arbitrary byte inside the next one as a frame
            // boundary, after which every record failed its tag for a reason
            // nothing could report. A record that cannot be framed cannot be
            // recovered from, so drop the connection instead.
            if (g_channel.encrypted) {
                Log("[agent] a record on the encrypted channel passed %zu bytes "
                    "without framing; dropping the client", limit);
                return;
            }
#endif
            LogRefusal("[agent] request over %zu bytes, skipping it", limit);
            buffer.clear();
            scanned = 0;
            discarding = true;
            // Exactly one line, because the Mac pops one waiting completion per
            // reply. Zero or two desynchronises every later reply on this
            // connection.
            if (!SendLine(client, "{\"type\":\"error\",\"message\":\"request too large\"}")) {
                return;
            }
        }
    }
}

/// Take the one client slot for a connection, if it is free.
///
/// A compare-and-swap rather than a check and an increment, because two
/// threads now admit clients: the accept loop, and a takeover waiting for the
/// session it ended to let go. Whichever gets there first has the slot.
bool ClaimClientSlot() {
    int expected = 0;
    return g_clients_connected.compare_exchange_strong(expected, 1);
}

/// Sessions whose windows are still being put back where they were, after the
/// slot was freed. See ServeAndRetire.
std::atomic<int> g_windows_restoring{0};

/// Serve a client that holds the slot, then put everything back. Runs on a
/// thread of its own; the slot must already have been claimed for it.
void ServeAndRetire(SOCKET client) {
    t_peer = PeerOf(client);
    // Loopback needs no token, so it is authorised from the start.
    StartCursorWatcher(client, !g_require_auth);
    ServeClient(client);
    // Nothing more goes out on it from here. Between the channel's keys going
    // and the watchers letting go of the socket -- up to two seconds -- a push
    // went out in the clear, as plain JSON, to a Mac reading sealed records:
    // and a session ends this way whenever one of its records fails its tag,
    // which anyone on the path can arrange by changing a byte.
    shutdown(client, SD_BOTH);
#ifdef SOLSTREAM_MEDIA
    // Destroy the session keys with the session. The point of the
    // ephemeral half is that it stops existing when the connection
    // does; holding the derived keys until the NEXT client happens
    // to connect keeps a recorded session decryptable for exactly
    // as long as nobody reconnects.
    ResetChannel();
#endif
    // Stopped before the socket closes: the watcher writes to it.
    StopCursorWatcher();
    closesocket(client);
#ifdef SOLSTREAM_MEDIA
    // And stop streaming to a Mac that has gone, rather than leave
    // capture, encode and send running -- and whatever key or button
    // it was holding still down on the host -- until the media
    // path's own silence timeout notices.
    solstream::media::MediaSession::Instance().Stop();
#endif
    // Every managed window is owed its frame, z-order and placement
    // back. The slots are released first and the client slot freed
    // before the windows are touched: restoring crosses into other
    // processes, and if one of those is hung, a cleanup stuck there
    // must not keep every later Mac turned away.
    const std::vector<WindowLock> released = TakeSlotsForRestore();
    // A file the Mac was sending when it went is not left half written --
    // and dropped before the slot is freed, so a Mac that takes the slot next
    // cannot have its own upload dropped by this cleanup.
    solstream::AbandonTransfers();
    // Counted before the slot is freed, so nobody who claims the slot and
    // then reads this count can find it zero while the windows are being
    // moved. That holds only for a reader that claims first: see
    // ListenForTakeover.
    g_windows_restoring.fetch_add(1);
    g_clients_connected.fetch_sub(1);
    RestoreReleasedSlots(released);
    g_windows_restoring.fetch_sub(1);
    LogArrival("[agent] client at %s disconnected", t_peer.c_str());
}

// ── Taking over a session ────────────────────────────────────────────────────

/// Knocks being given the chance to take over, at most this many at once. Each
/// holds a thread for a few seconds at most, and a Mac that cannot take over
/// closes straight away; the cap is for anything that connects and then sits.
constexpr int kMaxTakeoverListeners = 4;
std::atomic<int> g_takeover_listeners{0};
/// How long a knock has to ask, once it has been offered.
constexpr DWORD kTakeoverListenMs = 5000;
/// How long a takeover waits for the session it ended to let go of the slot.
/// The teardown joins the cursor watcher (up to two seconds) and stops the
/// media session; a session stuck in a command takes as long as the command.
/// A connection that has proved nothing has kOccupantGraceMs before that.
/// The Mac waits twelve seconds for an answer, so this has to be well inside.
constexpr DWORD kTakeoverWaitMs = 8000;

/// The refusal a Mac gets while somebody holds the session. `extra` is more
/// fields, each with its leading comma.
std::string BusyLine(const std::string& message, const std::string& extra) {
    std::string busy = "{\"type\":\"busy\",\"message\":\"" + JsonEscape(message) + "\"";
    busy += ",\"virtualDisplay\":"
         + std::string(solstream::HasVirtualDisplayCached() ? "true" : "false");
    busy += extra;
    busy += "}";
    return busy;
}

std::string AnotherMacMessage() {
    return ComputerName() + " is already streaming to another Mac. Disconnect there first.";
}

std::string CrowdedMessage() {
    return ComputerName() + " is busy answering other connections. Go back and connect again in a moment.";
}

std::string SameMacMessage() {
    return ComputerName() + " is still letting go of this Mac's last connection.";
}

/// For a Mac that finds the slot held by a connection that has proved nothing.
/// Nobody is streaming, so nothing here says so.
std::string UnprovedMessage() {
    return ComputerName() + " is waiting for a pairing token on another connection. If SolStream "
        "is open on another Mac, close it there, then connect again.";
}

/// One line from a socket nobody else is reading: within `budget_ms` in all,
/// at most `max_bytes`, and nothing after it. False if the peer closed, went
/// quiet, or sent more -- this side is about to hand the socket to
/// ServeClient, which starts with an empty buffer, so a byte read past the
/// line here would be a byte lost.
///
/// Each wait is for what is left of the budget, not the whole of it again. A
/// receive timeout is per recv(), so a peer that sent one byte just inside
/// the budget used to be given a second budget to send the next, and held a
/// listener for twice as long as it was meant to.
bool ReadOnlyLine(SOCKET socket, DWORD budget_ms, size_t max_bytes, std::string& line) {
    const ULONGLONG started = GetTickCount64();
    std::string buffer;
    char chunk[512];
    for (;;) {
        const ULONGLONG elapsed = GetTickCount64() - started;
        if (elapsed >= budget_ms) {
            return false;
        }
        const ULONGLONG left_ms = budget_ms - elapsed;
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(socket, &readable);
        timeval left{static_cast<long>(left_ms / 1000), static_cast<long>((left_ms % 1000) * 1000)};
        if (select(0, &readable, nullptr, nullptr, &left) <= 0) {
            return false;
        }
        const int n = recv(socket, chunk, sizeof(chunk), 0);
        if (n <= 0) {
            return false;
        }
        buffer.append(chunk, static_cast<size_t>(n));
        const size_t newline = buffer.find('\n');
        if (newline != std::string::npos) {
            if (newline + 1 != buffer.size()) {
                return false;
            }
            line = buffer.substr(0, newline);
            if (!line.empty() && line.back() == '\r') {
                line.pop_back();
            }
            return true;
        }
        if (buffer.size() > max_bytes) {
            return false;
        }
    }
}

/// Offer a knock the chance to show it is the Mac whose session this is, and
/// let it in if so. True when it has been given the slot.
///
/// The offer rides on the same `busy` line every Mac has always been sent,
/// as two fields a Mac that predates them ignores: it reports the refusal and
/// closes, exactly as before. A Mac that understands them answers with a
/// takeover proof over a fresh challenge and the id it gave in its own auth.
///
/// "takeoverSession" beside them says this host knows connections by name too.
/// "takeover" stays 1, the only value a Mac built before that takes for an
/// offer; one built since names its connection in the request and proves both.
///
/// `unproved` is for a slot held by a connection that had proved nothing when
/// the knock came. Every Mac since 1.0.1 answers the offer the same way there,
/// and its proof gets it the slot. The line carries "holder":"self" as well,
/// which to all of those means wait: one that has no token to answer with goes
/// on knocking, as it did when it was closed on arrival, where a `busy` that
/// names nobody is final on a first connection.
///
/// This is for the accident: a second Mac left at its token sheet, or something
/// that opened the port and stayed. It does not stop a deliberate flood.
/// Whoever opens connections faster than the slot comes free can still get to
/// it first, and can keep every listener busy.
bool ListenForTakeover(SOCKET client, bool unproved) {
    const std::string challenge = RandomHex(32);
    if (challenge.empty()) {
        if (!unproved) {
            SendKnockLine(client, BusyLine(AnotherMacMessage(), std::string()));
        }
        return false;
    }
    const ULONGLONG offered_at = GetTickCount64();
    const std::string offer =
        ",\"takeover\":1,\"takeoverSession\":1,\"challenge\":\"" + challenge + "\"";
    if (!SendKnockLine(client, unproved
                                   ? BusyLine(UnprovedMessage(), offer + ",\"holder\":\"self\"")
                                   : BusyLine(AnotherMacMessage(), offer))) {
        return false;
    }
    std::string line;
    if (!ReadOnlyLine(client, kTakeoverListenMs, 4096, line)) {
        return false;
    }
    std::string command, proof, cnonce, id, session;
    if (!FieldString(line, "cmd", command) || command != "takeover") {
        return false;
    }
    FieldString(line, "proof", proof);
    FieldString(line, "cnonce", cnonce);
    FieldString(line, "client", id);
    // A request that names a connection must have it in its proof. There is no
    // falling back from the one to the other: a name the proof does not cover
    // is a request that proved nothing.
    const bool proof_ok =
        FieldString(line, "session", session)
            ? solstream::TakeoverSessionProofMatches(g_token, challenge, cnonce, id, session, proof)
            : solstream::TakeoverProofMatches(g_token, challenge, cnonce, id, proof);

    solstream::TakeoverVerdict verdict;
    unsigned long long silent_ms = 0;
    bool same_connection = false;
    bool present = false;
    {
        std::lock_guard<std::mutex> lock(g_holder_mutex);
        present = g_holder_socket != INVALID_SOCKET;
        // A serving thread inside a long command -- a launch waits up to a
        // minute for its window -- reads nothing until it returns, while a live
        // Mac's pings pile up unread behind it. More waiting than at the last
        // look is that Mac heard from; the same amount is not, so a Mac whose
        // network went in the middle of the command is taken over 15 seconds
        // after the first knock that finds its last bytes waiting, launch or
        // no launch.
        if (present) {
            unsigned long long unread = 0;
            if (!UnreadBytes(g_holder_socket, unread)) {
                unread = g_holder_hearing.unread;
            }
            silent_ms = solstream::HearingSilentMs(g_holder_hearing, unread, GetTickCount64());
            same_connection =
                solstream::SameConnection(session, g_holder_session, offered_at, g_holder_since);
        }
        verdict = solstream::DecideTakeover(proof_ok, id, present, g_holder_id, silent_ms,
                                            same_connection);
        if (verdict == solstream::TakeoverVerdict::Take && present) {
            // Under the lock, so this is still the holder's socket and not a
            // handle reissued since. The flag is what ends its wait for the
            // next request; the shutdown is what fails a command or a push
            // in the middle of writing to a Mac that is not there.
            g_holder_retiring = true;
            shutdown(g_holder_socket, SD_BOTH);
        }
    }
    switch (verdict) {
        case solstream::TakeoverVerdict::Refused:
            Log("[agent] refused a takeover from %s that did not prove the token",
                t_peer.c_str());
            // Nobody may be streaming, and a Mac paired before the token
            // changed must come back until it is asked for the new one: closed
            // without a word, as it was on arrival.
            if (!unproved) {
                SendKnockLine(client, BusyLine(AnotherMacMessage(), std::string()));
            }
            return false;
        case solstream::TakeoverVerdict::Another:
            Log("[agent] refused a takeover from %s: the session belongs to another Mac",
                t_peer.c_str());
            SendKnockLine(client, BusyLine(AnotherMacMessage(), ",\"holder\":\"other\""));
            return false;
        case solstream::TakeoverVerdict::NotYet:
            Log("[agent] the Mac that holds the session reconnected while it was still "
                "live (heard %llus ago); asking it to try again",
                silent_ms / 1000);
            SendKnockLine(client, BusyLine(SameMacMessage(), ",\"holder\":\"self\""));
            return false;
        case solstream::TakeoverVerdict::Take:
            break;
    }
    if (present) {
        Log("[agent] the Mac that held the session is taking it over (silent for %llus%s)",
            silent_ms / 1000, same_connection ? ", the same connection come back" : "");
    } else {
        Log("[agent] a paired Mac at %s has asked for the socket, which nobody has "
            "authenticated on", t_peer.c_str());
    }

    const ULONGLONG deadline = GetTickCount64() + kTakeoverWaitMs;
    for (;;) {
        // Who is in the slot, looked at every time round: it may have been
        // taken by a stranger since the session that held it went, and a
        // connection that proves the token has it, whoever asked first.
        auto place = solstream::PlaceWait::Wait;
        bool ended = false;
        {
            std::lock_guard<std::mutex> lock(g_holder_mutex);
            place = solstream::DecidePlaceWait(
                g_holder_socket != INVALID_SOCKET, g_holder_retiring,
                g_occupant_socket != INVALID_SOCKET, g_occupant_since, GetTickCount64());
            if (place == solstream::PlaceWait::Retire && !g_occupant_retiring) {
                // As for a holder above: under the lock, so the handle is still
                // this connection's.
                g_occupant_retiring = true;
                shutdown(g_occupant_socket, SD_BOTH);
                ended = true;
            }
        }
        if (ended) {
            Log("[agent] ending the connection that held the socket without authenticating");
        }
        if (place == solstream::PlaceWait::Lost) {
            break;
        }
        // An update about to stop this host lets nobody in, as on arrival.
        if (solstream::update::InstallStarting()) {
            return false;
        }
        // And not while the ended session is still putting its windows back.
        // This Mac re-places the same windows the moment it is in, a round
        // trip from now, and a restore landing after that would carry a window
        // off the capture display under a stream that looks perfectly healthy.
        // A Mac arriving the ordinary way comes seconds later and never meets
        // this; one let in here would meet it every time.
        //
        // The slot is claimed first and the count read after, never the other
        // way round. The ended session raises the count before it frees the
        // slot, so a claim that succeeds has already seen it raised. Read
        // first, the count can be zero a moment before that session raises it
        // and frees the slot, and the claim that follows then succeeds in the
        // middle of the restore.
        if (ClaimClientSlot()) {
            if (g_windows_restoring.load() == 0) {
                return true;
            }
            g_clients_connected.fetch_sub(1);
        }
        if (GetTickCount64() >= deadline) {
            break;
        }
        Sleep(25);
    }
    // Still held: by the old session, stuck in a command that has not returned,
    // or by somebody who got into the slot first. Say which as best this side
    // knows; the Mac tries again unless it is another's, and is told then.
    bool held = false;
    bool another = false;
    {
        std::lock_guard<std::mutex> lock(g_holder_mutex);
        held = g_holder_socket != INVALID_SOCKET;
        another = held && g_holder_id != id;
    }
    Log(another ? "[agent] %s did not get the socket: another Mac authenticated first"
                : "[agent] %s did not get the socket: it was not let go of in time",
        t_peer.c_str());
    SendKnockLine(client,
                  another ? BusyLine(AnotherMacMessage(), ",\"holder\":\"other\"")
                          : BusyLine(unproved && !held ? UnprovedMessage() : SameMacMessage(),
                                     ",\"holder\":\"self\""));
    return false;
}

/// ListenForTakeover on a thread of its own, then serve or close.
void OfferTakeover(SOCKET client, bool unproved) {
    t_peer = PeerOf(client);
    const bool admitted = ListenForTakeover(client, unproved);
    g_takeover_listeners.fetch_sub(1);
    if (admitted) {
        ServeAndRetire(client);
    } else {
        closesocket(client);
    }
}

}  // namespace

/// Answer "is anybody there" on the local network.
///
/// One datagram in, one datagram out. It replaces an mDNS record that Sunshine
/// used to advertise on this machine's behalf, which is not something that can
/// be inherited: SolStream would have had to run a responder, and Windows has
/// no in-box way to advertise an arbitrary service.
///
/// What it discloses is the computer's name and the fact that SolStream is
/// installed, to anybody already on the same network segment. A port scan
/// establishes both. It grants nothing: every command still requires the token.
///
/// The reply is barely larger than the question, so this is not usable as a
/// reflection amplifier -- but it only ever answers the exact question string,
/// which keeps it from answering anything else at all.
///
/// `bound` is the address the control socket listens on. The questions are
/// broadcasts, heard on every interface whatever that is, and answering them
/// all listed this PC on Macs that were then refused: a host bound to a VPN
/// address answered the LAN, and one on loopback answered everybody. So a
/// host on loopback does not answer at all, and one bound to a single address
/// answers only an asker it would reach from that address.
void StartDiscoveryResponder(const std::string& bound) {
    if (!solstream::AnswersDiscovery(bound, std::string())) {
        Log("[discover] not answering discovery: listening on %s only", bound.c_str());
        return;
    }
    std::thread([bound] {
        SOCKET listener = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (listener == INVALID_SOCKET) {
            return;
        }
        // Exclusive, as the agent's TCP port is: shared, another program --
        // an old build, anything running here -- could bind the port beside
        // this one and take the questions, and "taken" below never said so.
        BOOL exclusive = TRUE;
        setsockopt(listener, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, (const char*) &exclusive,
                   sizeof(exclusive));
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = INADDR_ANY;
        address.sin_port = htons(solstream::kDiscoveryPort);
        if (bind(listener, (sockaddr*) &address, sizeof(address)) == SOCKET_ERROR) {
            Log("[discover] UDP %u is taken; this PC will not answer discovery",
                solstream::kDiscoveryPort);
            closesocket(listener);
            return;
        }

        const std::string name = ComputerName();
        const std::string reply = "SOLSTREAM-HOST/1 " + name;
        Log("[discover] answering on UDP %u as %s", solstream::kDiscoveryPort,
            name.c_str());

        char buffer[256];
        bool complained = false;
        for (;;) {
            sockaddr_in from{};
            int fromLen = sizeof(from);
            const int n = recvfrom(listener, buffer, sizeof(buffer) - 1, 0,
                                   (sockaddr*) &from, &fromLen);
            if (n <= 0) {
                // This socket has no receive timeout, so recvfrom blocks and a
                // return here is an error rather than an idle moment. Windows
                // reports an ICMP port-unreachable from an earlier reply as
                // WSAECONNRESET on the next call, which returns instantly -- and
                // a bare `continue` then spins this thread at the speed of the
                // system call, for ever, on a discovery responder nobody is
                // watching. Paced, and said once.
                const int error = n < 0 ? WSAGetLastError() : 0;
                if (error != 0) {
                    if (!complained) {
                        complained = true;
                        Log("[discover] recvfrom failed with %d; pacing the loop",
                            error);
                    }
                    Sleep(50);
                }
                continue;
            }
            complained = false;
            buffer[n] = 0;
            if (std::string(buffer, (size_t) n) != "SOLSTREAM-DISCOVER/1") {
                continue;
            }
            if (bound != "0.0.0.0"
                && !solstream::AnswersDiscovery(bound, LocalAddressToward(from))) {
                continue;
            }
            sendto(listener, reply.c_str(), (int) reply.size(), 0,
                   (sockaddr*) &from, fromLen);
        }
    }).detach();
}

/// Give back a console nobody asked for.
///
/// The agent starts from a logon task and from a desktop shortcut, and being a
/// console subsystem program it got a console window each time: a black
/// rectangle sitting on the desktop for as long as SolStream ran, which the
/// picker then offered to the user's Mac as a window it could stream.
///
/// The obvious fix — building as a GUI subsystem program — is wrong, and
/// measurably so: a shell does not wait for a GUI program, so `SolStream.exe
/// --print-token` returns to the prompt before it has printed anything and every
/// script built on it silently reads nothing. That is a worse bug than a stray
/// window, and it is invisible until something depends on it.
///
/// So: keep the console subsystem, and hand the console back only when this
/// process is the only thing attached to it. One attached process means it was
/// created for us and no shell is reading it, so nothing is lost by closing it;
/// two or more means somebody ran this from a prompt and is waiting for output.
void ReleaseUnwantedConsole() {
    DWORD pids[4] = {0};
    if (GetConsoleProcessList(pids, 4) != 1) {
        return;
    }
    // Hidden first: FreeConsole tears the window down, but not before it has
    // been painted at least once.
    if (HWND console = GetConsoleWindow()) {
        ShowWindow(console, SW_HIDE);
    }
    FreeConsole();
    // The standard streams now point at handles that no longer exist. Writing
    // to those is harmless but pointless; NUL makes every later fprintf a
    // no-op instead of an error nobody checks.
#ifdef _MSC_VER
    FILE* stream = nullptr;
    freopen_s(&stream, "NUL", "w", stdout);
    freopen_s(&stream, "NUL", "w", stderr);
#else
    freopen("NUL", "w", stdout);
    freopen("NUL", "w", stderr);
#endif
}

/// The licences of the third-party code inside this executable, which
/// resources.rc embeds. libopus's is the only one. Its BSD licence asks for the
/// notice to go wherever a binary does, and for a program that ships as one
/// file, that means inside it. Nothing to print means a build without the media
/// path, which has no libopus in it either.
int PrintLicenses() {
    HRSRC found = FindResourceW(nullptr, L"OPUS_COPYING", RT_RCDATA);
    HGLOBAL loaded = found ? LoadResource(nullptr, found) : nullptr;
    const void* text = loaded ? LockResource(loaded) : nullptr;
    if (!text) {
        std::fputs("This build of SolStream contains no third-party code.\n", stdout);
        return 0;
    }
    std::fputs("SolStream compresses the PC's sound with libopus (https://opus-codec.org),\n"
               "which is distributed under this licence:\n\n", stdout);
    std::fwrite(text, 1, SizeofResource(nullptr, found), stdout);
    return 0;
}

/// The setup or host window waiting on this elevated process, to be told how
/// the virtual display is getting on. Null when nobody is waiting.
HWND g_progress_window = nullptr;

void ReportDriverStep(solstream::DriverStep step) {
    if (!g_progress_window) {
        return;
    }
    static const UINT message = RegisterWindowMessageW(solstream::kSetupProgressMessage);
    // Downwards across integrity levels, which UIPI allows: this process is
    // elevated and the window is not.
    PostMessageW(g_progress_window, message, (WPARAM) step, 0);
}

/// Normal priority, however this copy was started: for the CPU, for the disk
/// and for memory.
///
/// A logon task registered before it said <Priority> runs its program at Task
/// Scheduler's default of 7, and that is three settings, not one: the below
/// normal priority class, low I/O priority and low memory priority. The class
/// decides who gets the CPU when a game on the PC wants it too, and every
/// application the Mac opens from here inherits it. The other two are what
/// SetPriorityClass leaves alone outside background mode, and they matter in
/// the same contention: the disk serves this process after everybody else,
/// and under a game's memory pressure the pages of capture, the encoder and
/// the audio are the first Windows takes away.
///
/// Each one only ever raised to normal: a host somebody started high on
/// purpose keeps what they gave it. Best effort throughout, and the log says
/// what was found and what became of it.
void RaiseToNormalPriority() {
    HANDLE self = GetCurrentProcess();

    const DWORD priority = GetPriorityClass(self);
    if (priority == BELOW_NORMAL_PRIORITY_CLASS || priority == IDLE_PRIORITY_CLASS) {
        if (SetPriorityClass(self, NORMAL_PRIORITY_CLASS)) {
            Log("[agent] started below normal CPU priority; raised to normal");
        } else {
            Log("[agent] started below normal CPU priority and could not raise it: %lu",
                (unsigned long) GetLastError());
        }
    }

    // The process's, which every thread started from here on takes, and this
    // thread's own, which it took from the process before this ran.
    MEMORY_PRIORITY_INFORMATION memory{};
    if (GetProcessInformation(self, ProcessMemoryPriority, &memory, sizeof(memory))
        && memory.MemoryPriority < MEMORY_PRIORITY_NORMAL) {
        const unsigned long found = memory.MemoryPriority;
        memory.MemoryPriority = MEMORY_PRIORITY_NORMAL;
        if (SetProcessInformation(self, ProcessMemoryPriority, &memory, sizeof(memory))) {
            SetThreadInformation(GetCurrentThread(), ThreadMemoryPriority, &memory,
                                 sizeof(memory));
            Log("[agent] started at memory priority %lu; raised to normal (%d)", found,
                MEMORY_PRIORITY_NORMAL);
        } else {
            Log("[agent] started at memory priority %lu and could not raise it: %lu",
                found, (unsigned long) GetLastError());
        }
    }

    // No Win32 call sets I/O priority outside background mode, so this is
    // ntdll's, asked for by name as audio.cpp asks for RtlGetVersion. Normal
    // and below need no privilege; only High would. The numbers are ntdll's
    // own: ProcessIoPriority, ThreadIoPriority, and IoPriorityNormal.
    using QueryProcessFn = LONG(NTAPI*)(HANDLE, ULONG, PVOID, ULONG, PULONG);
    using SetInformationFn = LONG(NTAPI*)(HANDLE, ULONG, PVOID, ULONG);
    constexpr ULONG kProcessIoPriority = 33;
    constexpr ULONG kThreadIoPriority = 22;
    constexpr ULONG kIoPriorityNormal = 2;
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
    auto query = ntdll ? reinterpret_cast<QueryProcessFn>(reinterpret_cast<void*>(
                             GetProcAddress(ntdll, "NtQueryInformationProcess")))
                       : nullptr;
    auto set_process = ntdll ? reinterpret_cast<SetInformationFn>(reinterpret_cast<void*>(
                                   GetProcAddress(ntdll, "NtSetInformationProcess")))
                             : nullptr;
    auto set_thread = ntdll ? reinterpret_cast<SetInformationFn>(reinterpret_cast<void*>(
                                  GetProcAddress(ntdll, "NtSetInformationThread")))
                            : nullptr;
    ULONG io = kIoPriorityNormal;
    if (query && set_process && query(self, kProcessIoPriority, &io, sizeof(io), nullptr) >= 0
        && io < kIoPriorityNormal) {
        const unsigned long found = io;
        io = kIoPriorityNormal;
        const LONG status = set_process(self, kProcessIoPriority, &io, sizeof(io));
        if (status >= 0) {
            if (set_thread) {
                set_thread(GetCurrentThread(), kThreadIoPriority, &io, sizeof(io));
            }
            Log("[agent] started at I/O priority %lu; raised to normal (%lu)", found,
                (unsigned long) kIoPriorityNormal);
        } else {
            Log("[agent] started at I/O priority %lu and could not raise it: 0x%08lX", found,
                (unsigned long) status);
        }
    }
}

/// The full path of the program listening on TCP `port`, or empty when it
/// can't be told -- the process out of this user's reach. `listening` says
/// whether a listener was found at all; true too when the table itself
/// couldn't be read, as nothing can then be said.
std::wstring PortHolderImage(unsigned port, bool& listening) {
    listening = true;
    ULONG size = 0;
    if (GetExtendedTcpTable(nullptr, &size, FALSE, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0)
        != ERROR_INSUFFICIENT_BUFFER) {
        return {};
    }
    std::vector<unsigned char> buffer(size);
    auto* table = reinterpret_cast<MIB_TCPTABLE_OWNER_PID*>(buffer.data());
    if (GetExtendedTcpTable(table, &size, FALSE, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0)
        != NO_ERROR) {
        return {};
    }
    listening = false;
    for (DWORD i = 0; i < table->dwNumEntries; ++i) {
        const MIB_TCPROW_OWNER_PID& row = table->table[i];
        if (ntohs((u_short) row.dwLocalPort) != port) continue;
        listening = true;
        HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, row.dwOwningPid);
        if (!process) return {};
        wchar_t path[MAX_PATH * 2] = {};
        DWORD length = (DWORD) (sizeof(path) / sizeof(path[0]));
        const BOOL known = QueryFullProcessImageNameW(process, 0, path, &length);
        CloseHandle(process);
        return known ? std::wstring(path, length) : std::wstring();
    }
    return {};
}

/// Whether a box shown now can be seen and answered: not in session 0, nor on
/// a window station with no visible desktop -- a copy started over SSH, or
/// by a task with nobody signed in, where a box would wait for ever.
bool CanAskSomebody() {
    DWORD session = 0;
    if (!ProcessIdToSessionId(GetCurrentProcessId(), &session) || session == 0) {
        return false;
    }
    USEROBJECTFLAGS flags{};
    return GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS, &flags,
                                     sizeof(flags), nullptr)
        && (flags.dwFlags & WSF_VISIBLE) != 0;
}

/// Say, in a message box, that the port is taken and by whom.
void SayPortTaken(unsigned port) {
    bool listening = true;
    const std::wstring image = PortHolderImage(port, listening);
    wchar_t self[MAX_PATH * 2] = {};
    GetModuleFileNameW(nullptr, self, (DWORD) (sizeof(self) / sizeof(self[0])));
    const solstream::PortHolder holder = solstream::ClassifyHolder(image, self, listening);
    Log("[agent] port %u is held by %s", port,
        holder == solstream::PortHolder::SolStream ? "another SolStream"
        : holder == solstream::PortHolder::Other ? "another program"
        : holder == solstream::PortHolder::Nobody ? "no listener (reserved, or closing)"
                                                  : "a program not known");
    const solstream::StartupTrouble trouble = solstream::PortTakenMessage(
        port, holder, image, LocalDataPath(L"solstream.log"));
    MessageBoxW(nullptr, (trouble.headline + L"\n\n" + trouble.detail).c_str(), L"SolStream",
                MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
}

/// How `--install` ended, said and as an exit code: by the process that did it,
/// and by the one that asked Windows for the rights and waited. That one said
/// nothing and succeeded whatever had happened, to whoever had typed it.
static int SayInstalled(bool ok, const std::string& error, bool start_at_logon) {
    if (!ok) {
        std::fprintf(stderr, "%s\n", error.c_str());
        return 1;
    }
    // `error` is then the install's warning: it stands, but it may not be
    // running, or may not start at logon, and this sentence must not say
    // otherwise.
    if (!error.empty()) {
        std::fprintf(stdout, "%s\n", error.c_str());
        return 0;
    }
    std::fputs(start_at_logon
                   ? "SolStream is installed and running. It will start again "
                     "when you log in.\n"
                   : "SolStream is installed and running.\n",
               stdout);
    return 0;
}

/// The same for `--uninstall`; `said` is why it failed, or what of the
/// virtual display stayed.
static int SayUninstalled(bool ok, const std::string& said) {
    if (!ok) {
        std::fprintf(stderr, "%s\n", said.c_str());
        return 1;
    }
    if (!said.empty()) {
        std::fprintf(stdout, "%s\n", said.c_str());
    }
    std::fputs("SolStream has been removed. Your pairing token and "
               "settings are kept in %LOCALAPPDATA%\\SolStream.\n", stdout);
    return 0;
}

int wmain(int argc, wchar_t** argv) {
    // Before anything can ask for administrator rights by this file's path.
    solstream::PinOwnExecutable();
    // A link clicked with SolStream chosen as the browser (links.h). Before
    // anything else, and doing nothing else: this copy lives for one click.
    // "Send to Mac" on a file in Explorer (send_to_mac.h): one copy per file.
    if (argc >= 3 && std::wstring(argv[1]) == L"--send-to-mac") {
        ReleaseUnwantedConsole();
        wchar_t full[MAX_PATH * 4] = {0};
        const DWORD length = GetFullPathNameW(argv[2], MAX_PATH * 4, full, nullptr);
        const std::wstring path = length > 0 && length < MAX_PATH * 4 ? full : argv[2];
        std::string refusal = solstream::FileOfferRefusal(path);
        // Said once for a selection of files when it is the same for each of
        // them (send_to_mac.h): 3 is this file's own reason, never shared.
        int answer = 3;
        if (refusal.empty()) {
            answer = solstream::SendFileToRunningHost(path);
            switch (answer) {
                case 1:
                    return 0;
                case 2:
                    refusal = "SolStream is already sending 16 files. Wait for them to "
                              "arrive on the Mac, then send the rest.";
                    break;
                case 3:
                    // The host turned the file down; why is asked again here,
                    // since the answer carries only a number.
                    refusal = solstream::FileOfferRefusal(path);
                    if (refusal.empty()) {
                        refusal = "SolStream couldn't read that file on the PC. Try again, "
                                  "or copy it somewhere else first.";
                    }
                    break;
                case -1:
                    refusal = "SolStream isn't running on this PC. Start it, connect from "
                              "your Mac, then try again.";
                    break;
                case -2:
                    refusal = "SolStream on this PC isn't answering. Wait a moment, then try "
                              "again.";
                    break;
                default:
                    refusal = "No Mac is connected to send this file to. Open SolStream on "
                              "your Mac, connect to this PC, then try again.";
            }
        }
        if (solstream::SendRefusalIsShared(answer)
            && !solstream::FirstToSay(L"SendToMac." + std::to_wstring(answer))) {
            // The copy that is saying it may have been left open behind
            // other windows since an earlier try: brought forward, so this
            // click is not one that nothing answers.
            if (HWND box = FindWindowW(L"#32770", L"Send to Mac")) {
                SetForegroundWindow(box);
            }
            return 0;
        }
        MessageBoxW(nullptr, ToWide(refusal).c_str(), L"Send to Mac",
                    MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
        return 0;
    }
    if (argc >= 3 && std::wstring(argv[1]) == L"--open-url") {
        // No console for a click. The manifest keeps Windows 11 24H2 and later
        // from making one at all; before that, it is let go at once.
        ReleaseUnwantedConsole();
        const std::string url = solstream::CleanLink(ToUtf8(argv[2]));
        // Not one for the Mac -- too long, or with characters a link can't
        // hold -- still opens: a web link in Edge, here. A mail link like that
        // is said to be one SolStream can't open; anything else, which
        // Windows only sends for the schemes registered, goes nowhere.
        const bool forwardable = solstream::IsForwardableLink(url);
        if (!forwardable && solstream::IsMailLink(url)) {
            MessageBoxW(nullptr,
                        L"SolStream can't open this email link: it is too long, or has "
                        L"characters an email link can't hold.",
                        L"SolStream", MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
            return 0;
        }
        if (!forwardable && !solstream::IsWebLink(url)) {
            return 0;
        }
        if (forwardable) {
            const int answer = solstream::SendLinkToRunningHost(url);
            // On its way, or one of a flood and dropped: either way, not Edge.
            if (answer == 1 || answer == 2) {
                return 0;
            }
        }
        // No Mac to take it. A web link opens here, in Edge, so choosing
        // SolStream never leaves a click going nowhere. A mail link can't:
        // Edge hands mailto back to its handler, which is this -- in any case
        // of the scheme, or it would come back here again.
        if (solstream::IsMailLink(url)) {
            MessageBoxW(nullptr,
                        L"No Mac is connected to open this email link. Connect from "
                        L"SolStream on your Mac, or choose another mail app for "
                        L"email links in Settings \u203A Apps \u203A Default apps.",
                        L"SolStream", MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
            return 0;
        }
        const HINSTANCE opened =
            ShellExecuteW(nullptr, L"open", (L"microsoft-edge:" + ToWide(url)).c_str(),
                          nullptr, nullptr, SW_SHOWNORMAL);
        // 32 or less is a failure: a PC Edge was taken off.
        if (reinterpret_cast<INT_PTR>(opened) <= 32) {
            MessageBoxW(nullptr,
                        L"No Mac is connected to open this link, and Microsoft Edge "
                        L"didn't open it here. Connect from SolStream on your Mac, or "
                        L"choose another web browser in Settings \u203A Apps \u203A "
                        L"Default apps.",
                        L"SolStream", MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
        }
        return 0;
    }
    ReleaseUnwantedConsole();
    // Everything outside main.cpp logs through the agent's file rather than
    // through a second one, and learns where that is here rather than by
    // declaring a function it has no way to reach.
    solstream::media::SetLogger([](const char* line) { Log("%s", line); });
    unsigned short port = kDefaultPort;
    // Loopback by default, where no token is asked for (see g_require_auth);
    // an installed host switches to every interface below, with the token
    // required.
    std::string bind_address = kLoopback;
    // Whether the command line said where to listen, loopback included.
    bool bind_given = false;
    bool print_token = false;
    bool print_licenses = false;
    bool no_auth = false;
    bool install = false;
    bool uninstall = false;
    bool uninstall_now = false;
    bool configure_display = false;
    // --headless keeps the original behaviour: no window, log to stderr. Every
    // verification in this project is done over SSH, where there is no desktop
    // to put a window on.
    bool headless = false;
    bool start_hidden = false;
    bool install_driver = false;
    bool check_updates = false;
    bool download_update = false;
    // Set when this copy was started by the last one's crash (crash_report.h).
    unsigned long after_crash = 0;
    for (int i = 1; i < argc; ++i) {
        const std::wstring arg = argv[i];
        if (arg == L"--verify-update-signature") {
            // Everything after it is its own: two paths and perhaps a key.
            // Answered here, before any of the machine is touched -- CI runs it
            // on a build that is not installed, where carrying on would open the
            // setup window and wait for somebody to close it.
            return solstream::update::VerifySignatureCommand(argc - i - 1, argv + i + 1);
        }
        if (arg == L"--check-updates") {
            check_updates = true;
            // Only as its modifier: on its own the word means nothing here.
            if (i + 1 < argc && std::wstring(argv[i + 1]) == L"--download") {
                download_update = true;
                ++i;
            }
        } else if (arg == L"--port" && i + 1 < argc) {
            port = static_cast<unsigned short>(std::wcstol(argv[i + 1], nullptr, 10));
        } else if (arg == L"--headless") {
            headless = true;
        } else if (arg == L"--install-display-driver") {
            install_driver = true;
        } else if (arg == L"--bind" && i + 1 < argc) {
            // Prefer a single address — a VPN interface such as Tailscale, whose
            // peers are already device-authenticated — over every interface.
            bind_address = ToUtf8(argv[i + 1]);
            bind_given = true;
        } else if (arg == L"--listen-all") {
            bind_address = "0.0.0.0";
            bind_given = true;
        } else if (arg == L"--after-crash" && i + 1 < argc) {
            after_crash = std::wcstoul(argv[++i], nullptr, 10);
        } else if (arg == L"--background") {
            // Straight to the notification area, no window: how the logon
            // task starts it.
            start_hidden = true;
        } else if (arg == L"--print-token") {
            print_token = true;
        } else if (arg == L"--licenses") {
            print_licenses = true;
        } else if (arg == L"--no-auth") {
            no_auth = true;
        } else if (arg == L"--install") {
            install = true;
        } else if (arg == L"--uninstall") {
            uninstall = true;
        } else if (arg == L"--now" || arg == L"--quiet") {
            // Do it rather than ask about it. What Add/Remove Programs invokes
            // as its QuietUninstallString, and what the confirmation window
            // passes to the elevated half of itself.
            uninstall_now = true;
        } else if (arg == L"--configure-display") {
            configure_display = true;
        } else if (arg == L"--progress-window" && i + 1 < argc) {
            // Only a live window in this session: anything else on the switch is
            // ignored, and the worst a wrong one could do is receive a number.
            const HWND window = (HWND) (uintptr_t) std::wcstoull(argv[++i], nullptr, 10);
            DWORD session = 0, own = 0;
            DWORD pid = 0;
            if (window && IsWindow(window) && GetWindowThreadProcessId(window, &pid)
                && ProcessIdToSessionId(pid, &session)
                && ProcessIdToSessionId(GetCurrentProcessId(), &own) && session == own) {
                g_progress_window = window;
            }
        }
    }

    // Before the first line any of them logs: the elevated halves of setup
    // write to the install log, never through this user's %LOCALAPPDATA%. A
    // setup window is the bare program outside Program Files, as below.
    if (solstream::HostLogSink(solstream::IsElevated(),
                               install || uninstall || install_driver
                                   || (argc == 1 && !solstream::RunningInstalled()))
        == solstream::LogSink::Install) {
        solstream::SendHostLogToInstallLog();
    }

    // Every DLL from System32 and nowhere else, for the elevated roles that run
    // from a folder this user's own programs can write to: the install the
    // updater starts from %LOCALAPPDATA%\SolStream\Updates and the one setup
    // starts from Downloads, and the uninstall that steps out to %TEMP%. Windows looks beside the executable first, so a DLL planted there
    // would run inside the elevated process the moment the prompt was approved.
    // CMakeLists.txt's /DEPENDENTLOADFLAG covers the imports resolved before
    // wmain; this covers everything loaded after it, including what system DLLs
    // load by bare name.
    //
    // Not for the host. The installed one runs from Program Files, which only an
    // administrator can write to, and its media path loads hardware encoders
    // whose own dependencies this has never been tried against. Nor, yet, for
    // the unelevated setup window: a DLL planted beside it runs as the user who
    // planted it, which gains nothing, and its Direct2D, DirectWrite, comctl32
    // and driver-install paths have not been tried under this restriction.
    if (install || uninstall || install_driver) {
        SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
    }

    // Asks nothing of the machine, so it answers before anything is set up.
    if (print_licenses) {
        return PrintLicenses();
    }
    // One update check, said on the console: how the updater is tested by hand.
    // Honours SOLSTREAM_PRETEND_VERSION; --download also fetches and verifies
    // the installer, and never runs it.
    if (check_updates) {
        return solstream::update::CheckCommand(download_update);
    }

    // Without this every coordinate we read or write is silently rescaled by
    // Windows' DPI virtualisation, and windows land in the wrong place on any
    // display that is not at 100%.
    //
    // Before any branch below, because setting process DPI awareness only
    // works before the first window exists -- and the setup and uninstall
    // windows are created on those branches.
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

    // Installing is the executable's own job. It used to be a PowerShell script,
    // which made the answer to "how do I install this" involve an execution
    // policy and a -Package path — for a program whose whole premise is that
    // none of this should be the user's problem.
    //
    // --install always DOES the install; it is what the setup window's elevated
    // half runs, and it never shows a window of its own. --uninstall ASKS first,
    // in a window, because it is what Add/Remove Programs invokes; --uninstall
    // --now does it.
    if (uninstall) {
        // Nothing can delete the directory it is running from, so step outside
        // before anything else happens. Both halves below then run from the
        // copy, and Program Files can go. Without this the uninstall leaves
        // SolStream.exe behind and reports failure — from the one entry point
        // every user would actually use.
        if (solstream::RunningInstalled()) {
            std::string error;
            const std::wstring pass = uninstall_now ? L"--uninstall --now"
                                                    : L"--uninstall";
            if (!solstream::RelaunchFromTemp(pass, error)) {
                // stderr is /dev/null in the case this matters -- an uninstall
                // started from Add/Remove Programs has no console at all -- so
                // the reason has to go where somebody can find it.
                solstream::WriteInstallResult(false, error);
                std::fprintf(stderr, "%s\n", error.c_str());
                return 1;
            }
            return 0;
        }
        if (!uninstall_now) {
            if (solstream::ShowHostWindow(solstream::WindowMode::Uninstall)) {
                return solstream::RunHostWindowLoop();
            }
            // No desktop to ask on — over SSH, or in session 0. Carry on and
            // remove it, which is what somebody typing this there meant.
        }
        if (!solstream::IsElevated()) {
            std::string error;
            if (!solstream::RelaunchElevated(L"--uninstall --now", error)) {
                std::fprintf(stderr, "%s\n", error.c_str());
                return 1;
            }
            const bool ok = solstream::ReadInstallResult(error);
            return SayUninstalled(ok, error);
        }
        std::string error;
        std::string left;
        const bool ok = solstream::UninstallSelf(error, left);
        // What of the virtual display stayed goes back as the warning on an
        // uninstall that otherwise went through, for the window to say.
        solstream::WriteInstallResult(ok, ok ? left : error);
        return SayUninstalled(ok, ok ? left : error);
    }

    if (install) {
        // Over a SolStream already here, by hand or by a package manager's
        // upgrade: what is not said stays as it is. Every upgrade used to turn
        // "start when I log in" back on, and put the shortcuts back.
        const solstream::InstallOptions said = solstream::OptionsFromArguments(argc, argv);
        const solstream::InstallOptions options =
            !said.chosen && solstream::AlreadyInstalled()
                ? solstream::KeepingInstalled(said, solstream::InstalledOptions()) : said;
        if (!solstream::IsElevated()) {
            // Ask once, visibly. This is the moment the user agrees to a program
            // writing to Program Files, opening ports and registering a logon
            // task; doing it behind an invisible prompt would be doing it behind
            // their back.
            std::string error;
            if (!solstream::RelaunchElevated(
                    L"--install" + solstream::OptionArguments(options), error,
                    options.display_driver)) {
                std::fprintf(stderr, "%s\n", error.c_str());
                return 1;
            }
            const bool ok = solstream::ReadInstallResult(error);
            return SayInstalled(ok, error, options.start_at_logon);
        }
        // Hold this very file, sharing read access only, until it has been
        // copied: InstallSelf copies it into Program Files by path. Started by
        // the updater, this is the other half of its hold -- the updater keeps
        // the download open across this process starting, and this keeps it
        // open from here to the copy, so nothing can rename it and put other
        // bytes at that path in between. From the setup window it costs nothing.
        HANDLE self = INVALID_HANDLE_VALUE;
        DWORD hold_error = ERROR_FILENAME_EXCED_RANGE;
        {
            wchar_t path[MAX_PATH] = {0};
            const DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
            if (length > 0 && length < MAX_PATH) {
                self = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, nullptr,
                                   OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
                hold_error = GetLastError();
            }
        }
        // Without the hold, the copy below would be by a path nothing protects
        // once InstallSelf has stopped the old host (and with it the updater's
        // hold). So no hold, no install -- before anything has been changed.
        if (self == INVALID_HANDLE_VALUE) {
            solstream::WriteInstallLog("could not hold the installer file: error "
                                       + std::to_string(hold_error));
            const std::string error = "SolStream couldn't hold its own installer file, so "
                                      "nothing was changed. Run setup again from where you "
                                      "downloaded it.";
            solstream::WriteInstallResult(false, error);
            std::fprintf(stderr, "%s\n", error.c_str());
            return 1;
        }
        // The virtual display before SolStream itself: InstallSelf ends by
        // starting the host, and the host chooses what to capture as it
        // starts. Done the other way round, it would pick the main display and
        // keep it until the next logon. A display that cannot be set up is not
        // a failed install -- SolStream streams the main display meanwhile --
        // so it is reported beside the install's answer, not instead of it.
        std::string display;
        if (options.display_driver) {
            bool already = false, restart = false;
            std::string note, driver_error;
            const bool ready = solstream::InstallDisplayDriver(
                ReportDriverStep, g_progress_window, already, restart, note, driver_error);
            ReportDriverStep(solstream::DriverStep::Done);
            display = solstream::DisplayDriverResult(ready, already, restart, note, driver_error);
            for (const std::string& line : SplitLines(ready ? note : driver_error)) {
                Log("[display] %s", line.c_str());
            }
        }
        std::string error;
        const bool ok = solstream::InstallSelf(options, error);
        CloseHandle(self);
        // The window that asked for this is in another process and cannot see a
        // return code, so the reason goes in a file it knows to read.
        solstream::WriteInstallResult(ok, error, display);
        return SayInstalled(ok, error, options.start_at_logon);
    }

    if (install_driver) {
        // What the host window's "Set up" runs, elevated: the same steps as
        // setup's tick box, for a PC that was installed without them.
        if (!solstream::IsElevated()) {
            std::string error;
            if (!solstream::RelaunchElevated(L"--install-display-driver", error, true)) {
                std::fprintf(stderr, "%s\n", error.c_str());
                return 1;
            }
            std::string display;
            solstream::ReadInstallResult(error, &display);
            std::fprintf(stdout, "%s\n", display.c_str());
            return display.rfind("ready", 0) == 0 ? 0 : 1;
        }
        bool already = false, restart = false;
        std::string note, error;
        const bool ready = solstream::InstallDisplayDriver(ReportDriverStep, g_progress_window,
                                                           already, restart, note, error);
        solstream::WriteInstallResult(
            ready, ready ? std::string() : error,
            solstream::DisplayDriverResult(ready, already, restart, note, error));
        for (const std::string& line : SplitLines(ready ? note : error)) {
            Log("[display] %s", line.c_str());
        }
        std::fprintf(ready ? stdout : stderr, "%s\n", (ready ? note : error).c_str());
        return ready ? 0 : 1;
    }

    if (configure_display) {
        std::string error;
        // A driver already here, set up for streaming: out of the box it offers
        // a mode list that matches no Mac, scales wrong, and advertises HDR —
        // which is what made streamed content arrive as a black rectangle with
        // its chrome drawn correctly around it.
        std::string note;
        if (!solstream::ConfigureVirtualDisplay(solstream::kDefaultCanvasWidth,
                                                solstream::kDefaultCanvasHeight,
                                                solstream::kDefaultScalePercent,
                                                note, error)) {
            std::fprintf(stderr, "%s\n%s\n", note.c_str(), error.c_str());
            return 1;
        }
        std::fprintf(stdout, "%s\n", note.c_str());
        return 0;
    }

    // Nothing was asked for, and this copy is not the installed one: somebody
    // has just downloaded the file and run it. That used to start the agent in
    // place and report an error as the entire first impression, with the actual
    // install reachable only by knowing to type --install at a command line.
    if (argc == 1 && !solstream::RunningInstalled()) {
        if (solstream::ShowHostWindow(solstream::WindowMode::Setup)) {
            return solstream::RunHostWindowLoop();
        }
        std::fputs("SolStream is not installed. Run it on the desktop to set it "
                   "up, or pass --install here.\n", stderr);
        return 1;
    }

    // --print-token only asks: a saved token it cannot decrypt -- in a session
    // logged on with a key, over SSH, Windows opens nothing sealed for the
    // account -- is not its to replace. It used to be set aside for a new one,
    // which the running host refused and then adopted at its next start, with
    // every paired Mac turned away.
    g_token = LoadOrCreateToken(!print_token);
    if (print_token) {
        if (g_token.empty()) {
            std::fputs("Could not read or create the agent token. If SolStream is "
                       "running, its window on the PC shows it.\n", stderr);
            return 1;
        }
        std::fprintf(stdout, "%s\n", g_token.c_str());
        return 0;
    }

    // Below here this process intends to BE the agent, and everything that only
    // wanted to ask it something has already answered and gone. Putting the
    // one-instance check any earlier makes `SolStream.exe --print-token` on an
    // installed machine raise the window and exit 0 having printed nothing,
    // which is the kind of regression a script discovers and a person does not.
    //
    // One window, one agent: the shortcuts point at this executable with no
    // arguments, and a second copy would fight the first for the port and lose,
    // so a shortcut press on a machine already running SolStream means "show me
    // the window", which is what every program with a shortcut does.
    //
    // A named mutex, for every copy, rather than looking for a window and only
    // from the installed one. Two hosts once started together at logon — the
    // installed task with --listen-all and a development copy with --bind — and
    // the window check could not have caught that: neither had a window yet.
    // Both went on to configure the virtual display, cycling it under each
    // other, and the loser then died on bind with 10013 and said nothing anyone
    // read. Taken here, before any of that, so the second copy costs nothing.
    // Local\ is this logon session, which is also the scope of the window and
    // the desktop being streamed; another user's session is its own host. The
    // handle is never closed: holding it is the point, and the process exiting
    // is what lets go of it.
    {
        constexpr wchar_t kInstanceName[] = L"Local\\SolStreamAgentHost";
        if (after_crash != 0) {
            // The copy that crashed still holds the name until it is gone.
            Log("[agent] starting again after a crash of process %lu", after_crash);
            if (solstream::WaitForCrashedCopy(after_crash)) {
                Log("[agent] it had stopped answering in its own crash; ended it");
            }
            std::vector<INPUT> ups = solstream::LetGoOfLeftDown(
                [](int vk) { return (GetAsyncKeyState(vk) & 0x8000) != 0; });
            if (!ups.empty()) {
                const UINT sent = SendInput((UINT) ups.size(), ups.data(), sizeof(INPUT));
                Log("[agent] let go of %u of %zu keys and buttons that were held at the crash",
                    sent, ups.size());
            }
        }
        HANDLE instance = CreateMutexW(nullptr, FALSE, kInstanceName);
        const DWORD created = GetLastError();
        // Access denied is also "somebody has it": an elevated copy's mutex
        // carries a DACL an unelevated one cannot open.
        if ((instance && created == ERROR_ALREADY_EXISTS)
            || (!instance && created == ERROR_ACCESS_DENIED)) {
            // Let go first: holding the name while this copy waits below would
            // make a third launch believe in a host that had already gone, and
            // would keep this one from ever seeing the name come free.
            if (instance) {
                CloseHandle(instance);
                instance = nullptr;
            }
            // Started for the tray -- a second logon start -- this copy has
            // nothing to show, and must not bring the running one's window up.
            bool focused = !start_hidden && solstream::FocusExistingHostWindow();
            // The other copy may still be starting. It takes this mutex before
            // anything else and makes its window only once it is listening and
            // the virtual display is set up, which takes seconds -- more when
            // the display has to be cycled. "Open SolStream" at the end of setup
            // lands in exactly that gap, as can a shortcut pressed just after
            // logon: there was no window to bring forward, this copy left, and
            // the first one went on to start in the tray, so the press did
            // nothing anybody could see. So wait for the window, unless this
            // copy was itself started for the tray and has nothing to show.
            //
            // Or it may be on its way out. Quit in the tray destroys the window
            // at once but lets go of this name only when the process ends,
            // after the stream has stopped and the windows it held have been
            // given back. A press in that gap waited the whole time for a
            // window that was never coming and then left as well, and nothing
            // was running. So each pass also asks for the name again: free
            // means the other copy has gone, and this one is the host now.
            if (!focused && !start_hidden) {
                for (int waited = 0; waited < 20000 && !instance; waited += 250) {
                    Sleep(250);
                    focused = solstream::FocusExistingHostWindow();
                    if (focused) {
                        break;
                    }
                    HANDLE retry = CreateMutexW(nullptr, FALSE, kInstanceName);
                    const DWORD retried = GetLastError();
                    if (retry && retried != ERROR_ALREADY_EXISTS) {
                        instance = retry;
                    } else if (retry) {
                        CloseHandle(retry);
                    }
                }
            }
            if (!instance) {
                Log("[agent] another SolStream host is already running in this "
                    "session%s; this copy is exiting",
                    focused ? " (its window was brought forward)" : "");
                return 0;
            }
            Log("[agent] the SolStream host that was running here has exited; "
                "this copy is starting in its place");
        }
        if (!instance) {
            // Not worth refusing to start over. The port is still exclusive, so
            // the worst case is the old one: a second copy that fails to bind.
            Log("[agent] could not create the single-instance mutex: %lu",
                (unsigned long) created);
        }
    }

    // Only the host, once it is the one: a crash says where, and the host
    // comes back -- except a --headless copy, which somebody started by hand
    // and is watching.
    solstream::InstallCrashReport(!headless);
    // And after an installer that closes whatever uses a file it replaces,
    // through Windows' Restart Manager: only a program registered like this
    // is started again, and the logon task runs at logon alone. Crashes are
    // the line above's, and a restart of the PC the logon task's.
    if (!headless) {
        const std::wstring arguments =
            solstream::RestartArguments(std::vector<std::wstring>(argv + 1, argv + argc));
        const HRESULT registered = RegisterApplicationRestart(
            arguments.c_str(), RESTART_NO_CRASH | RESTART_NO_HANG | RESTART_NO_REBOOT);
        if (FAILED(registered)) {
            Log("[agent] Windows will not start SolStream again after an installer closes it "
                "(0x%08lX)", (unsigned long) registered);
        }
    }

    // Normal priority, however this copy was started, and before anything that
    // captures, encodes or starts an application: see RaiseToNormalPriority.
    RaiseToNormalPriority();

    // An installed SolStream exists to serve a Mac, so it listens like one
    // unless told otherwise. Off loopback the token is still required; the
    // window shows it. That is the lock, not the address. Told otherwise is
    // any --bind at all: this used to test for the loopback address, so an
    // installed copy given `--bind 127.0.0.1` listened on every interface.
    bind_address = solstream::ListenAddress(solstream::RunningInstalled(), bind_given,
                                            bind_address);

    // --no-auth used to be honoured anywhere, with a warning. A warning is the
    // wrong instrument: the agent starts from a scheduled task at logon, so the
    // log line lands in a file nobody is reading, on a machine whose owner
    // believes their VPN is the boundary. Refuse instead.
    if (no_auth && bind_address != kLoopback) {
        Log("[agent] --no-auth is only allowed on %s, not on %s.",
            kLoopback, bind_address.c_str());
        Log("[agent] Anything that could open that socket would be able to launch");
        Log("[agent] applications as this user without presenting anything.");
        return 1;
    }

    // Loopback needs no token: reaching it already means running as a user on
    // this machine, which is strictly more access than the agent grants. Keeping
    // that exemption is what lets an SSH port forward work without one.
    g_require_auth = !no_auth && bind_address != kLoopback;
    if (g_require_auth && g_token.empty()) {
        Log("[agent] refusing to listen on %s without a token", bind_address.c_str());
        return 1;
    }

    // Where the media key schedule's replay counter left off last time this
    // machine ran. Read once here rather than per session; the write happens at
    // each bump, in the media handshake.
    g_media_count = LoadMediaCount();

    InitializeCriticalSection(&g_lock_cs);
    InitializeCriticalSection(&g_owed_cs);
    InitializeCriticalSection(&g_send_cs);

    WSADATA wsa{};
    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        Log("[agent] WSAStartup failed");
        return 1;
    }

    SOCKET listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listener == INVALID_SOCKET) {
        Log("[agent] socket() failed: %d", WSAGetLastError());
        return 1;
    }

    // EXCLUSIVE, not REUSEADDR. On Windows SO_REUSEADDR lets a second process
    // bind a port that is already bound — it does not merely permit reusing a
    // port in TIME_WAIT as it does on unix. A second agent, in another user's
    // session, would therefore start successfully, and which of the two a given
    // connection reached would be indeterminate: the Mac could silently end up
    // driving somebody else's desktop.
    BOOL exclusive = TRUE;
    setsockopt(listener, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
               (const char*) &exclusive, sizeof(exclusive));

    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    if (inet_pton(AF_INET, bind_address.c_str(), &address.sin_addr) != 1) {
        Log("[agent] --bind %s is not a valid IPv4 address", bind_address.c_str());
        return 1;
    }
    if (bind_address == "0.0.0.0") {
        Log("[agent] WARNING: listening on ALL interfaces. The token is the only");
        Log("[agent] WARNING: thing between an attacker and launching applications");
        Log("[agent] WARNING: as this user. Prefer --bind with the one address of a");
        Log("[agent] WARNING: trusted network, so the token is a second lock and");
        Log("[agent] WARNING: not the only one.");
    } else if (bind_address != kLoopback) {
        Log("[agent] reachable on %s only, and a token is required",
            bind_address.c_str());
    }

    // Wait for the address to exist rather than giving up on it.
    //
    // The agent starts at logon, and a VPN interface does not. Binding a Tailscale
    // address the moment the desktop appears fails with WSAEADDRNOTAVAIL, because
    // the interface is seconds away from existing — so the agent would exit and
    // the Mac would find nothing there until somebody started it by hand. The same
    // applies to DHCP on a slow network.
    bool bound = false;
    for (int attempt = 0; attempt < 150 && !bound; ++attempt) {
        if (bind(listener, (sockaddr*) &address, sizeof(address)) != SOCKET_ERROR) {
            bound = true;
            break;
        }
        const int error = WSAGetLastError();
        // The last copy's port can take a while to come free -- a connection it
        // had to a Mac lingers -- so keep trying it. After a crash, and as the
        // logon task starts this one: setup stops the copy running and starts
        // the new one at once, which found the port taken, left again, and the
        // PC had no SolStream until the next logon. Less long there, as it may
        // be another user's; and with somebody waiting to be told so, not at all.
        if (attempt < solstream::PortPatience(after_crash != 0, start_hidden)
            && (error == WSAEADDRINUSE || error == WSAEACCES)) {
            if (attempt == 0) {
                Log("[agent] port %u is still held, perhaps by the copy that ran before; waiting",
                    port);
            }
            Sleep(1000);
            continue;
        }
        if (error != WSAEADDRNOTAVAIL) {
            Log("[agent] bind(%u) failed: %d", port, error);
            // 10013 is what SO_EXCLUSIVEADDRUSE answers when the port is taken,
            // not a permissions problem, and a bare number sent the last person
            // to see it looking at the firewall.
            if (error == WSAEADDRINUSE || error == WSAEACCES) {
                Log("[agent] another program holds port %u -- probably another "
                    "SolStream, perhaps in another user's session. Stop it and "
                    "start this one again.", port);
                // Said, unless started at logon with nobody to see it: a
                // click on the shortcut otherwise did nothing visible.
                if (!start_hidden && !headless && CanAskSomebody()) {
                    SayPortTaken(port);
                }
            }
            return 1;
        }
        if (attempt == 0) {
            // ASCII only in log output: the console reads these bytes in the
            // active code page, so anything above 7-bit comes out as mojibake.
            Log("[agent] %s does not exist yet, waiting for the interface",
                bind_address.c_str());
        }
        Sleep(2000);
    }
    if (!bound) {
        Log("[agent] gave up waiting for %s to exist", bind_address.c_str());
        return 1;
    }
    if (listen(listener, 1) == SOCKET_ERROR) {
        Log("[agent] listen failed: %d", WSAGetLastError());
        return 1;
    }

    Log("[agent] SolStream agent v%d listening on %s:%u",
        kProtocolVersion, bind_address.c_str(), port);

    // ── The virtual display ──────────────────────────────────────────────────
    //
    // Checked before the media path starts, because it decides what is captured.
    // A machine without one can still stream — the real monitor is captured
    // instead — but the window cannot be sized past that monitor's resolution,
    // the crop shows anything dragged over it, and the mode cannot be matched to
    // the Mac. So this is reported plainly rather than left for the user to
    // discover as a bad picture.
    {
        const auto virtual_displays = solstream::FindVirtualDisplays();
        if (virtual_displays.empty()) {
            Log("[agent] no virtual display driver is installed.");
            Log("[agent] SolStream will capture a real monitor, which means the");
            Log("[agent] streamed window cannot be larger than it and anything");
            Log("[agent] dragged over the window appears inside the stream.");
            Log("[agent] the window's Set up button installs one, as does");
            Log("[agent] SolStream.exe --install-display-driver.");
        } else {
            for (const auto& display : virtual_displays) {
                Log("[agent] virtual display: %s (%s)",
                    ToUtf8(display.friendly_name).c_str(),
                    display.running           ? "running"
                    : display.restart_pending ? "starts when this PC restarts"
                                              : "present but not started");
            }
        }
    }

    // Say how the virtual display is, and change nothing about it but HDR.
    //
    // This used to set the display up -- attach it, move it, size it, scale
    // it -- at every start, which is every logon and every restart after a
    // crash. Each of those can be a display reconfiguration of the whole
    // desktop, and it fought the size the Mac's `canvas` had chosen. Set up
    // does all that, once. Turning "Use HDR" off stays: it is a per-display
    // toggle any user can set, and leaving it on is what made streamed content
    // arrive as a black rectangle inside correctly drawn window chrome — worst
    // in terminals and browsers, invisible in anything pure black-on-white.
    if (solstream::HasVirtualDisplay()) {
        std::string note;
        solstream::CheckVirtualDisplay(note);
        for (const std::string& line : SplitLines(note)) {
            Log("[display] %s", line.c_str());
        }
    }

    ChooseCaptureDisplay();
    // The window's "Set up" installs a virtual display into a host that is
    // already running, which then has to start capturing it.
    solstream::SetDisplayReadyHandler(ChooseCaptureDisplay);
    solstream::SetDisplaysChangedHandler([] { g_displays_said_changed = true; });

    for (const Display& display : EnumerateDisplays()) {
        Log("[agent]   display %s %ldx%ld at (%ld,%ld)%s",
            display.device_name.c_str(),
            display.bounds.right - display.bounds.left,
            display.bounds.bottom - display.bounds.top,
            display.bounds.left, display.bounds.top,
            display.primary ? " [primary]" : "");
    }

    // From here, not from the first client. Binding the agent's socket is
    // itself what makes Windows ask whether it may accept connections, and that
    // prompt arrives long before any Mac has connected — onto the capture
    // display, which no monitor shows. A watcher that only runs while someone
    // is streaming would never see the one dialog most worth carrying back.
    // Before the watcher, whose rescue would otherwise carry these windows off
    // the capture display at whatever size the move gave them, and before any
    // Mac can connect and claim them as they are.
    RestoreWindowsLeftBehind();
    StartWatcher();
    StartDiscoveryResponder(bind_address);

    // The accept loop moves off the main thread so the window can own it.
    //
    // A Win32 message loop has to run on the thread that created the window, and
    // this loop blocks in accept() indefinitely — so one of the two has to be
    // somewhere else, and it is easier to reason about a server thread than
    // about a UI that only pumps between connections.
    std::thread server([listener]() {
        // Consecutive failures, and when one was last written down. An accept
        // that fails does so immediately, and the errors that persist —
        // WSAENOBUFS, WSAEMFILE when the process is out of handles — failed
        // again on the very next call, so a bare `continue` spun this thread at
        // the speed of the system call and wrote a log line per lap until the
        // megabyte cap rotated away everything worth reading.
        unsigned failures = 0;
        unsigned long long last_complaint = 0;
        unsigned suppressed = 0;
        for (;;) {
            sockaddr_in from{};
            int from_size = sizeof(from);
            SOCKET client = accept(listener, (sockaddr*) &from, &from_size);
            if (client == INVALID_SOCKET) {
                const int error = WSAGetLastError();
                ++failures;
                const unsigned long long now = GetTickCount64();
                if (last_complaint == 0 || now - last_complaint >= 10000) {
                    Log("[agent] accept failed: %d (%u more since the last report)",
                        error, suppressed);
                    last_complaint = now;
                    suppressed = 0;
                } else {
                    ++suppressed;
                }
                // A one-off (a client that reset before it was accepted) costs
                // ten milliseconds; a persistent one settles at a second a lap.
                Sleep(failures >= 7 ? 1000 : 10u << (failures - 1));
                continue;
            }
            failures = 0;
            // Who it is, for every line below and the ones its own thread
            // writes: none of them could be tied to a machine before.
            char from_text[INET_ADDRSTRLEN] = {0};
            const std::string peer =
                from.sin_family == AF_INET
                        && inet_ntop(AF_INET, &from.sin_addr, from_text, sizeof(from_text))
                    ? std::string(from_text) : std::string("an unknown address");

            // One Mac at a time, said out loud rather than by hanging.
            //
            // There is one capture, one encoder and one media socket, so two
            // Macs streaming from one PC is not something this can support
            // however the socket is written. What it CAN do is say so.
            //
            // Saying so requires accept() to keep running, which is why serving
            // moved onto its own thread. The first attempt at this put the
            // check here and left ServeClient inline, which changed nothing:
            // the loop was blocked inside ServeClient for the whole session, so
            // the second connection never reached the check at all — it sat in
            // the kernel's accept backlog exactly as before, with no error and
            // no timeout. The refusal only works if something is still
            // listening to refuse with.
            //
            // The refusal carries the same fields as `status`, so a second Mac
            // can still tell whether the host is healthy — and so can anyone
            // diagnosing it, which is how this was noticed at all.
            //
            // Keyed on clients that have PROVED the token, not on open sockets: a
            // Mac connecting afresh treats `busy` as final, so counting any
            // accepted socket let a port scanner or a single stray connect()
            // lock the paired Mac out.
            // An update waiting on its permission prompt, or already running:
            // the installer is about to stop this host, so a Mac let in now
            // would have its stream cut. Closed without a word, like the
            // unauthenticated case below, so the Mac's reconnect backoff brings
            // it back -- to the new host, once it is up. Not an auth refusal:
            // the Mac forgets its token on one of those.
            if (solstream::update::InstallStarting()) {
                LogArrival("[agent] turned the client at %s away: an update is being "
                           "installed", peer.c_str());
                closesocket(client);
                continue;
            }
            if (g_clients_authenticated.load() > 0) {
                // The session may be this very Mac's, left behind by a network
                // change that no FIN ever reported (session_takeover.h). Such
                // a Mac is offered the chance to say so, on a thread of its
                // own: the answer takes a round trip, and this loop must go on
                // accepting meanwhile.
                if (g_require_auth && !g_token.empty()
                    && g_takeover_listeners.load() < kMaxTakeoverListeners) {
                    g_takeover_listeners.fetch_add(1);
                    LogArrival("[agent] a client at %s knocked while one is connected; "
                               "offering a takeover", peer.c_str());
                    std::thread([client]() { OfferTakeover(client, false); }).detach();
                    continue;
                }
                // Only a knock found every takeover listener taken -- by
                // connections that say nothing, most likely. Not "another
                // Mac", which may be false of a Mac whose own session this
                // is, and gives it nothing to do; and no holder, so one
                // reconnecting tries again.
                const bool crowded = g_require_auth && !g_token.empty();
                LogArrival(crowded ? "[agent] refused a knock from %s: every takeover "
                                     "listener is busy"
                                   : "[agent] refused a second client at %s: one is "
                                     "already connected", peer.c_str());
                SendKnockLine(client, BusyLine(crowded ? CrowdedMessage() : AnotherMacMessage(),
                                               std::string()));
                closesocket(client);
                continue;
            }

            // Somebody holds the socket but has proved nothing: a Mac waiting on
            // the token prompt, or a stranger sitting on the port. There is
            // still exactly one of everything below this line — one push
            // channel, one cursor watcher, one encrypted channel — so this
            // connection cannot be served beside that one either.
            //
            // But this one may be the paired Mac, so it is offered the slot on
            // the proof of its token, as it would be a session of its own:
            // closing it on arrival kept it out, unexplained, for as long as a
            // second Mac sat at its token sheet. See ListenForTakeover for what
            // the offer says, and for what it does not stop.
            //
            // With every listener taken it is closed without a word rather than
            // refused with a plain `busy`, and the difference matters: an
            // unexplained close is what the Mac's reconnect backoff is for, so
            // it comes back in a couple of seconds and goes on coming back.
            // What it comes back to is a slot the pre-auth timeout in
            // ServeClient frees when the connection in it falls quiet, and
            // kPreAuthDeadlineMs frees even when it does not. A plain `busy`
            // would say something untrue — nobody is streaming — to a client
            // that would believe it for good.
            //
            // Claimed rather than checked: a takeover admits clients too, from
            // its own thread, and the two must not both get the slot.
            if (!ClaimClientSlot()) {
                if (g_require_auth && !g_token.empty()
                    && g_takeover_listeners.load() < kMaxTakeoverListeners) {
                    g_takeover_listeners.fetch_add(1);
                    LogArrival("[agent] a client at %s arrived while the socket is held by one "
                               "that has not authenticated yet; offering it the place",
                               peer.c_str());
                    std::thread([client]() { OfferTakeover(client, true); }).detach();
                    continue;
                }
                LogArrival("[agent] closed the client at %s on arrival: the socket is "
                           "held by one that has not authenticated yet", peer.c_str());
                closesocket(client);
                continue;
            }

            LogArrival("[agent] client connected from %s", peer.c_str());
            std::thread([client]() { ServeAndRetire(client); }).detach();
        }
    });
    server.detach();

    if (headless) {
        Log("[agent] headless: no window, Ctrl+C to stop");
        for (;;) {
            Sleep(60000);
        }
    }

    // What became of an update this PC started. When this copy is the version
    // it was installing, somebody pressed Install a moment ago, watched that
    // window close, and is waiting for SolStream to come back -- so the window
    // opens to say it has, though the logon task asked for the tray. Read only
    // by the installed copy, the only one an install replaces, and after the
    // single-instance check, so a second copy that exits cannot use it up.
    if (solstream::RunningInstalled()) {
        const solstream::update::InstallNote note = solstream::update::TakeInstallNote();
        if (note.kind != solstream::update::InstallNote::Kind::None) {
            solstream::SayInstallOutcome(
                note.kind == solstream::update::InstallNote::Kind::Installed, note.version,
                note.reason);
            if (note.recent) {
                start_hidden = false;
            }
        }
    }

    if (!solstream::ShowHostWindow(solstream::WindowMode::Host, start_hidden)) {
        // No window station — a scheduled task in session 0, typically. The
        // agent is still useful there, so carry on rather than exiting: the
        // alternative is a host that silently refuses to start for a reason
        // nobody can see.
        Log("[agent] could not create a window; continuing without one");
        for (;;) {
            Sleep(60000);
        }
    }

    // Keep the window's numbers current while it is up.
    std::thread status([bind_address]() {
        // Neither changes while the host runs: a PC's new name takes effect
        // at its next start, and the token is read once, at this one.
        const std::wstring computer_name = ToWide(ComputerName());
        const std::wstring pairing_token = ToWide(g_token);
        while (!solstream::HostWindowClosed()) {
            solstream::HostStatus status;
            status.computer_name = computer_name;
            // Listening on everything means the bind address says nothing about
            // where to look, so find an address that does. Re-read every tick
            // rather than cached: a laptop that joins a network, or a VPN that
            // comes up, changes the answer while this window is open.
            status.address = bind_address == "0.0.0.0"
                                 ? ToWide(BestLocalAddress())
                                 : ToWide(bind_address);
            status.pairing_token = pairing_token;
            status.tailscale_address = solstream::TailscaleAddress();
            status.agent_listening = true;
            status.connected_clients = g_clients_authenticated.load();

            // Ready to stream, not currently streaming. The two used to be one
            // fact because a Sunshine that was not running was the only way
            // this could fail; now the media path only exists while a Mac is
            // connected, and a host with nobody connected is fine.
#ifdef SOLSTREAM_MEDIA
            status.streaming_ready = solstream::media::Capture::Supported();
            status.streaming_detail =
                solstream::media::MediaSession::Instance().Running()
                    ? L"streaming" : L"ready";
            if (!status.streaming_ready) {
                status.streaming_detail =
                    L"This PC's Windows is too old for SolStream.";
                status.windows_too_old = true;
                // The version that added capturing one window or one display
                // by its handle, which is how media/capture.cpp starts every
                // capture. The calls that came later are tried and survived.
                status.streaming_why =
                    L"SolStream streams with Windows' own window capture, which "
                    L"needs Windows 10 version 1903 or later. Update Windows in "
                    L"Settings \u203A Windows Update, then open SolStream again.";
            }
#else
            status.streaming_ready = false;
            status.streaming_detail = L"This build has no media path.";
            status.streaming_why =
                L"It was built without the capture and encoding SolStream streams with.";
#endif

            status.virtual_display = solstream::HasVirtualDisplayCached();
            // Asked only when there is no display, and at most every ten
            // seconds: a device scan once a second would cost more than the
            // answer is worth.
            static ULONGLONG off_checked = 0;
            static bool off = false;
            static bool failing = false;
            static bool stopped_ours = false;
            static bool restart_pending = false;
            if (status.virtual_display) {
                off = false;
                failing = false;
                stopped_ours = false;
                restart_pending = false;
            } else if (off_checked == 0 || GetTickCount64() - off_checked > 10000) {
                const solstream::DriverState state = solstream::CurrentDriverState();
                off = state == solstream::DriverState::Off;
                failing = state == solstream::DriverState::Failing;
                if (off || failing) {
                    const solstream::DriverState own = solstream::OwnDriverState();
                    stopped_ours = own == solstream::DriverState::Off
                                || own == solstream::DriverState::Failing;
                    if (stopped_ours) {
                        // Not another's beside it.
                        off = own == solstream::DriverState::Off;
                        failing = !off;
                    }
                } else {
                    stopped_ours = false;
                }
                restart_pending = state == solstream::DriverState::RestartPending;
                off_checked = GetTickCount64();
            }
            status.driver_off = off;
            status.driver_failing = failing;
            status.driver_ours = stopped_ours;
            status.driver_restart_pending = restart_pending;
            // Running and not attached, which the host leaves for Set up.
            const std::wstring virtual_device =
                status.virtual_display ? solstream::VirtualDisplayDevice() : std::wstring();
            status.display_detached = status.virtual_display && virtual_device.empty();
            // Its scaling, at most every ten seconds like the driver's state:
            // it changes only when somebody changes it, and reading it is a
            // walk of the display configuration.
            // 0 at a size that cannot reach the scaling Set up chooses: Set up
            // could not do better there, short of a size the Mac would undo.
            static ULONGLONG scale_checked = 0;
            static int off_scale = 0;
            if (virtual_device.empty()) {
                off_scale = 0;
                scale_checked = 0;
            } else if (scale_checked == 0 || GetTickCount64() - scale_checked > 10000) {
                off_scale = solstream::VirtualDisplayOffScale();
                scale_checked = GetTickCount64();
            }
            status.display_off_scale = off_scale;
            // Its size rather than its device name: "\\.\DISPLAY9" says
            // nothing to the person reading the window, and the name stays in
            // the log.
            // Its size only when what is captured is the virtual display:
            // falling back to the main one for a moment, it would have shown
            // the main monitor's size under the virtual display's name.
            status.display_detail = !status.virtual_display ? L"not installed"
                : status.display_detached ? L"not attached"
                : CaptureDisplay() == virtual_device
                ? VirtualDisplaySummary(CaptureDisplay())
                : L"ready";

            solstream::UpdateHostStatus(status);
            Sleep(1000);
        }
    });
    status.detach();

    // Updates: a minute after start, then daily, on their own thread. Only
    // here, with a window -- an update is installed when somebody says so, and
    // headless or in session 0 there is nobody to say it and nowhere to ask.
    // "Streaming" is a Mac that has proved the token, the same count the window
    // shows; a scheduled check waits for it to go.
    //
    // And only for the installed copy. The installer replaces Program Files and
    // stops what runs from there; offered to a copy started from anywhere else
    // -- a development build with --bind -- it would install the update, leave
    // this copy running, and the new host would exit on this one's mutex.
    if (solstream::RunningInstalled()) {
        solstream::update::SchedulerHooks hooks;
        hooks.streaming_clients = [] { return g_clients_authenticated.load(); };
        hooks.finished = [](const solstream::update::CheckResult& result, bool asked) {
            // A scheduled find is downloaded and verified before it is said,
            // on this, the scheduler's own thread: what the notification then
            // offers is an install that goes straight to the prompt. Not
            // while a Mac streams -- the check itself waits for that, but one
            // may have connected since.
            solstream::update::CheckResult said = result;
            if (result.outcome == solstream::update::Outcome::Found && !asked
                && g_clients_authenticated.load() == 0) {
                std::string error;
                said.downloaded = solstream::update::PrefetchUpdate(result.release, error);
            }
            solstream::UpdateCheckFinished(said, asked);
        };
        solstream::update::StartScheduler(hooks);
    }

    // Installed here because an out-of-context hook delivers its callbacks on
    // the thread that set it, through that thread's message loop — and this is
    // the thread with one. Set from the watcher instead, the callbacks would
    // have nowhere to arrive and the picker would go on showing a stale list.
    SeedListedWindows();
    HWINEVENTHOOK window_set_hook = SetWinEventHook(
        EVENT_OBJECT_CREATE, EVENT_OBJECT_HIDE, nullptr, WindowSetChanged, 0, 0,
        WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    HWINEVENTHOOK name_hook = SetWinEventHook(
        EVENT_OBJECT_NAMECHANGE, EVENT_OBJECT_NAMECHANGE, nullptr, WindowSetChanged, 0, 0,
        WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    // The list leaves out minimised and cloaked windows, and neither changes
    // with any event above: a window restored on the PC stayed off the Mac's
    // list, and one minimised stayed on it, until something unrelated moved.
    // A virtual-desktop switch cloaks and uncloaks windows in bulk, and a
    // Store app's frame is shown while still cloaked, so it is listed only
    // when it uncloaks.
    HWINEVENTHOOK minimise_hook = SetWinEventHook(
        EVENT_SYSTEM_MINIMIZESTART, EVENT_SYSTEM_MINIMIZEEND, nullptr, WindowSetChanged, 0, 0,
        WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    HWINEVENTHOOK cloak_hook = SetWinEventHook(
        EVENT_OBJECT_CLOAKED, EVENT_OBJECT_UNCLOAKED, nullptr, WindowSetChanged, 0, 0,
        WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
    if (!window_set_hook) {
        Log("[agent] could not watch for window changes; the Mac's list will "
            "only refresh when it reconnects");
    }

    solstream::SetShellFlashHandler(StreamedWindowFlashed);
    solstream::SetLiveClientCount([] { return g_clients_authenticated.load(); });
    solstream::SetLinkHandler(QueueLinkForMac);
    solstream::SetFileHandler(QueueFileForMac);
    solstream::SetEndSessionHandler([] {
        // As the exit below does, without the ExitProcess: Windows ends the
        // process itself once the window has answered.
#ifdef SOLSTREAM_MEDIA
        solstream::media::MediaSession::Instance().Stop();
#endif
        UnlockAll();
    });
    const int code = solstream::RunHostWindowLoop();
    // On its way out by request from here: a crash in the shutdown below is
    // still said, but must not bring the host back.
    solstream::DisableCrashRestart();
    Log("[agent] the window has closed; stopping (exit code %d)", code);
    if (cloak_hook) { UnhookWinEvent(cloak_hook); }
    if (minimise_hook) { UnhookWinEvent(minimise_hook); }
    if (name_hook) { UnhookWinEvent(name_hook); }
    if (window_set_hook) { UnhookWinEvent(window_set_hook); }
    // Closing the window takes the host down with it. A capture still holding
    // the display after SolStream is gone is one
    // nobody can see to stop.
    //
    // Stopped HERE, once, and then out through ExitProcess rather than a return.
    // Returning from wmain runs static destructors while the detached server
    // and client threads are still alive, and one of those is
    // MediaSession::~MediaSession calling Stop() — which could land while a
    // client thread, seeing its socket go, was inside Stop() too. Two threads
    // joining the same std::thread is std::terminate, which is a crash dialog
    // on the way out of a program the user had just closed. Stop is serialised
    // inside MediaSession as well; ExitProcess means the destructor never gets
    // the chance to be the second caller at all.
#ifdef SOLSTREAM_MEDIA
    solstream::media::MediaSession::Instance().Stop();
#endif
    // And give back every resize border the session took. A client thread
    // does this when its Mac goes away, but ExitProcess ends that thread
    // wherever it is, and a window left unresizable outlives the host.
    UnlockAll();
    ExitProcess((UINT) code);
}
