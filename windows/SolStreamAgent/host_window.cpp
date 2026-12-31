// host_window.cpp — the one thing the user opens on the Windows PC.
//
// Direct2D and DirectWrite rather than GDI. Not for taste: the two hard
// constraints are per-monitor DPI from 100% to 200%, and live Windows 11 light
// and dark. D2D draws in DIPs, so scaling is a property of the render target
// and never a second layout, and DirectWrite is the only thing here that can
// lay out Segoe UI Variable at a real axis weight. Both ship in Windows, so the
// program is still one self-contained executable with nothing to install —
// which is the whole point of an application somebody sets up on a PC that is
// not theirs.
//
// Buttons are drawn rather than being child controls, because the design
// (Solar, docs/design-system.md) specifies every state of every part as a
// colour role, and a stock button can honour none of them. The token is the exception: it is a real EDIT, because
// selection, the caret and Ctrl+C are the entire reason that field exists and
// hand-rolling text selection to get them back would be absurd.
//
// A screen reader sees none of what is painted, so each piece is also recorded
// as it is drawn (Spoken), and window_accessible.cpp answers from that.

#include "host_window.h"
#include "tray_tip.h"
#include "banner_advice.h"
#include "window_keys.h"
#include "window_accessible.h"
#include "window_fit.h"
#include "crash_report.h"

#include "media/log.h"

#include <windows.h>
#include <windowsx.h>
#include <d2d1.h>
#include <dwrite.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shellscalingapi.h>
// CLSID_AccPropServices and PROPID_ACC_NAME are declared by oleacc.h and
// defined by no import library MSVC ships, so this file defines them, as
// driver_install.cpp does its own.
#include <initguid.h>
#include <oleacc.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "clipboard.h"
#include "display_setup.h"
#include "driver_install.h"
#include "host_theme.h"
#include "installer.h"
#include "ports.h"
#include "tailscale.h"
#include "updater.h"
#include "util.h"
#include "vdd.h"

// Not in every SDK this is built against, and they are only integers.
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_TEXT_COLOR
#define DWMWA_TEXT_COLOR 36
#endif
#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE 38
#endif
#ifndef DWMSBT_NONE
#define DWMSBT_NONE 1
#endif
#ifndef DWMWA_COLOR_DEFAULT
#define DWMWA_COLOR_DEFAULT 0xFFFFFFFF
#endif

namespace solstream {
namespace {

constexpr const wchar_t* kClassName = kHostWindowClass;
/// Setup gets its OWN class, and the reason is not tidiness.
///
/// The installed agent starts by asking whether SolStream is already running,
/// by looking for a window of the host class, and bows out if one is — that is
/// what makes a shortcut press show the window instead of starting a second
/// agent to fight the first for the port. Sharing one class made the setup
/// window answer that question: the agent the install had just started found
/// setup's window, decided SolStream was already running, and exited. So did
/// the one behind the "Open SolStream" button. The install completed perfectly
/// and left nothing running, which is the hardest kind of failure to see —
/// every step reported success.
constexpr wchar_t kSetupClassName[] = L"SolStreamSetupWindow";
constexpr UINT kTimerId = 1;
/// One-shot: the Copy button's "Copied" is over.
constexpr UINT kTimerCopied = 2;
/// What the last Copy of the pairing token did, said on the button for a
/// moment: it said nothing, and a Copy that answers nothing gets pressed
/// again, or the token typed out by hand. On the button rather than in the
/// window's notice, which may be saying something about an update or the
/// virtual display that a clipboard hiccup must not replace.
enum class CopyResult { None, Copied, Failed };
CopyResult g_token_copy_result = CopyResult::None;
constexpr UINT kCopiedShownMs = 1500;
constexpr UINT kCopyFailedShownMs = 3000;

constexpr int kEditId = 200;

/// Posted by the worker thread when a long job finishes. wparam is non-zero on
/// success. Work does not happen on the UI thread: installing waits on a UAC
/// prompt and then on a second process, and a window that stops repainting while
/// it does that is a window Windows offers to close for you.
constexpr UINT WM_SOLSTREAM_JOB_DONE = WM_APP + 1;
/// Posted while a job is still going, carrying a sentence for the working
/// phase to show. lparam owns a std::wstring the UI thread deletes.
constexpr UINT WM_SOLSTREAM_JOB_STEP = WM_APP + 2;
/// The notification-area icon's callback.
constexpr UINT WM_SOLSTREAM_TRAY = WM_APP + 3;
/// Posted by the update scheduler's thread when a check finishes. wparam is
/// non-zero when somebody asked for it; lparam owns an update::CheckResult the
/// UI thread deletes.
constexpr UINT WM_SOLSTREAM_UPDATE = WM_APP + 4;
/// Posted by the thread that waits on a started installer, when it finished
/// and this copy is still running -- so it was not replaced. wparam is its exit
/// code.
constexpr UINT WM_SOLSTREAM_UPDATE_EXITED = WM_APP + 5;
/// The virtual display's answer from a job, ahead of its WM_SOLSTREAM_JOB_DONE;
/// lParam is a std::string* the UI thread takes ownership of.
constexpr UINT WM_SOLSTREAM_JOB_DISPLAY = WM_APP + 6;
/// The status changed: the UI thread rebuilds the title and the tooltip from
/// it, so they are written on one thread only and an older status can never
/// land after a newer update's.
constexpr UINT WM_SOLSTREAM_STATUS = WM_APP + 7;
/// Posted by the accessible object: an AccessAsk in wparam, an AccessId in
/// lparam.
constexpr UINT WM_SOLSTREAM_ACCESS = WM_APP + 8;
constexpr UINT kTrayIconId = 1;
// The tray menu's items: kTrayOpen and the rest, in tray_tip.h.

// ── Shared state ─────────────────────────────────────────────────────────────

std::mutex g_mutex;
HostStatus g_status;
bool g_closed = false;

// ── The notification area ────────────────────────────────────────────────────
//
// SolStream is something that runs, not something you look at. It starts at
// logon with no window at all, lives as an icon beside the clock, and closing
// its window puts it back there rather than ending it -- the way a remote
// desktop host is expected to behave, and the only way to promise that nothing
// on this PC is interrupted by it. Quitting is a deliberate menu choice.

/// Broadcast by Explorer when the taskbar is recreated -- after Explorer
/// restarts, or a DPI change -- at which point every notification icon is gone
/// and has to be added again by its owner.
UINT g_taskbar_created = 0;
/// Sent by a second launch (a shortcut, the Start menu, setup's "Open") to the
/// running copy: "show your window". Registered, so both processes agree on it.
UINT g_show_request = 0;
/// Sent by an install or an uninstall that is about to replace this copy:
/// kQuitHostMessage.
UINT g_quit_request = 0;
/// Read by the status thread as well as the window's: atomic, not a plain bool
/// one thread rewrites while the other reads it.
std::atomic<bool> g_tray_added{false};
/// Set by the tray's Quit, so the WM_CLOSE that follows ends the program
/// instead of hiding the window again.
bool g_quitting = false;
/// Set when an install asked this copy to quit. It goes even with a job
/// running: the install stops it by force a few seconds later regardless,
/// and that is the ending this exists to spare it.
bool g_quit_requested = false;

/// Which face the window is showing, fixed at creation.
WindowMode g_mode = WindowMode::Host;

/// Where setup has got to; see Phase in window_keys.h.
Phase g_phase = Phase::Choosing;
std::wstring g_step;      ///< what the working phase is doing right now
std::wstring g_outcome;   ///< the sentence shown when it finishes, either way
bool g_job_running = false;
/// What main gives back when Windows ends the process; see WM_ENDSESSION.
void (*g_end_session_handler)() = nullptr;
/// See SetShellFlashHandler. The message the shell hook arrives as, once
/// registered.
void (*g_shell_flash_handler)(HWND) = nullptr;
/// See SetLiveClientCount.
int (*g_live_client_count)() = nullptr;
UINT g_shell_hook_message = 0;
/// See SetLinkHandler, and the tag its WM_COPYDATA carries: "SOLL".
int (*g_link_handler)(const std::string&) = nullptr;
constexpr ULONG_PTR kLinkCopyData = 0x534F4C4C;
/// See SetFileHandler, and its tag: "SOLF".
int (*g_file_handler)(const std::wstring&) = nullptr;
constexpr ULONG_PTR kFileCopyData = 0x534F4C46;

/// A one-off message the Host window shows in place of its usual banner — the
/// result of pressing a button, which used to be a MessageBox. A modal system
/// dialog in the middle of a window this carefully drawn is the one thing that
/// gives away that the rest of it was drawn at all.
std::wstring g_notice;
std::wstring g_notice_detail;

/// The virtual display, as setup found it and as the install left it.
///
/// `g_driver_state` is read as the setup window opens: the tick box is
/// offered only when there is no device of the driver's at all, and only on a
/// PC it can be installed on (`g_can_install_driver`). One that is there but
/// switched off or failing is left alone, and setup says which rather than
/// install over it; one that waits for a restart only needs the restart, and
/// setup says that. It is read again when the tick box's set-up fails, for
/// what the summary says is left to do. `g_driver_ours` is the same question
/// for the uninstall window, which only promises to remove a driver SolStream
/// put there. `g_display_result` is the elevated half's answer, "ready
/// <note>", "ready-restart <note>", "ready-hdr <note>" (WithHdrLeftOn) or
/// "failed <why>", empty when it was not
/// asked to do anything -- setup's tick box's, or the host window's Set up's.
DriverState g_driver_state = DriverState::Missing;
bool g_can_install_driver = true;
bool g_driver_ours = false;
/// With g_driver_state Off or Failing: whether the device is SolStream's own,
/// which the host window's Set up turns on or restarts. Read with it.
bool g_stopped_ours = false;
/// With g_driver_state Ready after a failed set-up: whether the host window
/// offers Set up for the display as it was left -- not attached, or attached
/// at a scaling setup did not choose. Read with g_driver_state, not while
/// painting.
bool g_ready_offers_set_up = false;
std::string g_display_result;

/// The host's own test for offering Set up with the driver running, as
/// main.cpp's status thread makes it: not attached, or not at the scaling at a
/// size that can reach it.
bool DisplayOffersSetUp() {
    if (VirtualDisplayDevice().empty()) {
        return true;
    }
    return VirtualDisplayOffScale() != 0;
}

/// Whether the host window's Set up is what a display found in g_driver_state
/// still needs.
void ReadDriverLeft() {
    g_ready_offers_set_up = g_driver_state == DriverState::Ready && DisplayOffersSetUp();
    const DriverState own =
        g_driver_state == DriverState::Off || g_driver_state == DriverState::Failing
            ? OwnDriverState() : DriverState::Missing;
    g_stopped_ours = own == DriverState::Off || own == DriverState::Failing;
}

/// `display`, a set-up's answer, as "ready-hdr" when the display it calls ready
/// still has HDR on: Windows can refuse to turn it off, the window said "ready"
/// over it, and the Mac got a picture gone dark. Looked at a few times, since a
/// change takes Windows a moment. Not for the window's own thread.
std::string WithHdrLeftOn(const std::string& display) {
    if (DisplayEndOf(display) != DisplayEnd::Ready) {
        return display;
    }
    for (int attempt = 0; VirtualDisplayHdrIsOn(); ++attempt) {
        if (attempt == 5) {
            media::Log("[window] HDR is still on on the virtual display");
            return HdrLeftOn(display);
        }
        Sleep(500);
    }
    return display;
}

/// What was ticked when Install was pressed, for the summary afterwards.
InstallOptions g_chosen;
/// Registered: the elevated half's progress, a DriverStep in wParam.
UINT g_progress_message = 0;
/// When the driver install reached the step where Windows may ask about the
/// publisher, or 0. A wait there of more than a few seconds is almost always
/// that question, possibly behind this window, and the screen says so.
ULONGLONG g_installing_since = 0;

/// What to add while the install has sat on that step for a while.
std::wstring PromptHint() {
    if (g_installing_since == 0 || GetTickCount64() - g_installing_since < 12000) {
        return {};
    }
    return L" Still here? Windows may be waiting for an answer in a window behind this "
           L"one: look on the taskbar for Windows Security.";
}
/// main.cpp's, run once a virtual display has been installed into a running
/// host, so it starts capturing it. On the worker thread.
std::function<void()> g_display_ready;
std::function<void()> g_displays_changed;

/// Which job g_job_running is about, so its answer is worded for that job.
enum class HostJob { None, Display, Update };
HostJob g_host_job = HostJob::None;

/// The update the last check found, its checksums' signature verified. UI
/// thread only: checks finish on another thread and report through
/// WM_SOLSTREAM_UPDATE rather than writing here.
bool g_update_found = false;
update::Release g_update;
/// "Check for updates" was chosen and has not been answered yet. Its answer
/// goes in the notice, which says "Checking…" until then.
bool g_update_checking = false;
/// The installer has started and has neither stopped this copy nor finished.
/// Install is not offered meanwhile, so a second press cannot raise a second
/// permission prompt.
bool g_update_installing = false;
/// The installer's end, when it arrived before the job's own answer did.
bool g_update_exit_early = false;
DWORD g_update_exit_code = 0;
/// The version the tray's tooltip announces, empty for none. Behind g_mutex,
/// unlike the rest of the update state: the status thread builds the tooltip.
std::wstring g_update_tip_version;
/// Beside it: that update is downloaded and checked. Behind g_mutex too.
bool g_update_tip_ready = false;
/// The update on offer is downloaded and checked, by a scheduled check's
/// prefetch: the window, the tooltip and the title say "ready to install".
bool g_update_downloaded = false;
/// Set by the update job: it got the installer downloaded and checked, which
/// stays so whether or not it then installed.
std::atomic<bool> g_update_prepared{false};

HWND g_window = nullptr;
HWND g_token_edit = nullptr;

/// COM as the window's thread took it before making the window, for the
/// accessible object and the token's accessible name; given back once the
/// message loop is over, when no call can be under way on it.
HRESULT g_window_com = E_FAIL;

void ReleaseWindowCom() {
    if (SUCCEEDED(g_window_com)) {
        CoUninitialize();
        g_window_com = E_FAIL;
    }
}

/// Whether the token's name went on, so it is taken off in WM_DESTROY.
bool g_token_named = false;

/// The token field's name for a screen reader. The label above it is drawn,
/// not a STATIC, so Windows has nothing to name the EDIT from, and Narrator
/// read it as "edit, read only" and the token. The name is an annotation on
/// the EDIT's own accessible object, which UI Automation's proxy for it reads
/// as well.
void NameTokenEdit() {
    IAccPropServices* services = nullptr;
    if (SUCCEEDED(CoCreateInstance(CLSID_AccPropServices, nullptr, CLSCTX_INPROC_SERVER,
                                   IID_IAccPropServices, (void**) &services))) {
        g_token_named = SUCCEEDED(services->SetHwndPropStr(g_token_edit, (DWORD) OBJID_CLIENT,
                                                           CHILDID_SELF, PROPID_ACC_NAME,
                                                           L"Pairing token"));
        services->Release();
    }
    if (!g_token_named) {
        media::Log("[window] the pairing token field has no accessible name");
    }
}

/// Takes the annotation off before the EDIT goes, as Windows asks.
void UnnameTokenEdit() {
    if (g_token_named) {
        IAccPropServices* services = nullptr;
        if (SUCCEEDED(CoCreateInstance(CLSID_AccPropServices, nullptr, CLSCTX_INPROC_SERVER,
                                       IID_IAccPropServices, (void**) &services))) {
            MSAAPROPID name = PROPID_ACC_NAME;
            services->ClearHwndProps(g_token_edit, (DWORD) OBJID_CLIENT, CHILDID_SELF, &name, 1);
            services->Release();
        }
        g_token_named = false;
    }
}
HFONT g_edit_font = nullptr;
Palette g_palette = DarkPalette();
/// What the window's content is drawn at: the screen's scale, or less where
/// the window would not fit the screen (FittedDpi).
float g_dpi = 96.0f;
/// The screen's own scale, which the title bar and borders keep.
UINT g_screen_dpi = 96;

// ── Direct2D ─────────────────────────────────────────────────────────────────

ID2D1Factory* g_d2d = nullptr;
ID2D1HwndRenderTarget* g_target = nullptr;
ID2D1SolidColorBrush* g_brush = nullptr;
/// The logo at `g_logo_px` pixels; see LogoBitmap. Belongs to `g_target`.
ID2D1Bitmap* g_logo = nullptr;
int g_logo_px = 0;
IDWriteFactory* g_dwrite = nullptr;
/// Round caps and joins for the tick, so its two strokes meet as one mark
/// instead of as two rectangles overlapping at a corner.
ID2D1StrokeStyle* g_round_stroke = nullptr;

// One format per type role in the design, and one more for button captions,
// which are body-sized but carry the 500 stop so a button reads as a button.
IDWriteTextFormat* g_fmt_display = nullptr;
IDWriteTextFormat* g_fmt_title = nullptr;
IDWriteTextFormat* g_fmt_headline = nullptr;
IDWriteTextFormat* g_fmt_body = nullptr;
IDWriteTextFormat* g_fmt_button = nullptr;
IDWriteTextFormat* g_fmt_caption = nullptr;
IDWriteTextFormat* g_fmt_mono = nullptr;

/// Segoe UI Variable and Cascadia Mono ship with Windows 11. On anything older
/// DirectWrite falls back on its own; naming the fallback explicitly keeps the
/// metrics predictable instead of letting it pick.
IDWriteTextFormat* MakeFormat(const wchar_t* family, float size,
                              DWRITE_FONT_WEIGHT weight) {
    IDWriteTextFormat* format = nullptr;
    if (FAILED(g_dwrite->CreateTextFormat(family, nullptr, weight,
                                          DWRITE_FONT_STYLE_NORMAL,
                                          DWRITE_FONT_STRETCH_NORMAL, size,
                                          L"en-us", &format))) {
        return nullptr;
    }
    format->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
    return format;
}

bool CreateDeviceIndependentResources() {
    HRESULT hr = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, &g_d2d);
    if (FAILED(hr)) {
        media::Log("[window] Direct2D would not start (0x%08lX)", hr);
        return false;
    }
    hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
                             reinterpret_cast<IUnknown**>(&g_dwrite));
    if (FAILED(hr)) {
        media::Log("[window] DirectWrite would not start (0x%08lX)", hr);
        return false;
    }
    g_fmt_display = MakeFormat(L"Segoe UI Variable Display", type::kDisplay,
                               DWRITE_FONT_WEIGHT_SEMI_BOLD);
    g_fmt_title = MakeFormat(L"Segoe UI Variable Display", type::kTitle,
                             DWRITE_FONT_WEIGHT_SEMI_BOLD);
    g_fmt_headline = MakeFormat(L"Segoe UI Variable Text", type::kHeadline,
                                DWRITE_FONT_WEIGHT_SEMI_BOLD);
    g_fmt_body = MakeFormat(L"Segoe UI Variable Text", type::kBody,
                            DWRITE_FONT_WEIGHT_NORMAL);
    g_fmt_button = MakeFormat(L"Segoe UI Variable Text", type::kBody,
                              DWRITE_FONT_WEIGHT_MEDIUM);
    g_fmt_caption = MakeFormat(L"Segoe UI Variable Text", type::kCaption,
                               DWRITE_FONT_WEIGHT_MEDIUM);
    g_fmt_mono = MakeFormat(L"Cascadia Mono", type::kMono,
                            DWRITE_FONT_WEIGHT_NORMAL);
    const D2D1_STROKE_STYLE_PROPERTIES round = D2D1::StrokeStyleProperties(
        D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND,
        D2D1_LINE_JOIN_ROUND);
    g_d2d->CreateStrokeStyle(round, nullptr, 0, &g_round_stroke);
    return g_fmt_body != nullptr;
}

void DiscardTarget() {
    if (g_logo) { g_logo->Release(); g_logo = nullptr; }
    if (g_brush) { g_brush->Release(); g_brush = nullptr; }
    if (g_target) { g_target->Release(); g_target = nullptr; }
}

bool EnsureTarget(HWND window) {
    if (g_target) {
        return true;
    }
    RECT client{};
    GetClientRect(window, &client);
    const D2D1_SIZE_U size = D2D1::SizeU(client.right - client.left,
                                         client.bottom - client.top);
    if (size.width == 0 || size.height == 0) {
        return false;
    }
    HRESULT hr = g_d2d->CreateHwndRenderTarget(
        D2D1::RenderTargetProperties(),
        D2D1::HwndRenderTargetProperties(window, size), &g_target);
    if (FAILED(hr)) {
        // SOFTWARE, EXPLICITLY. The default type is documented to fall back on
        // its own, and on a machine with a basic render driver -- a virtual
        // machine, a thin client -- it does not: the call fails and the window
        // is left painting nothing at all, which is white with a real child
        // control sitting in it. That was the whole first impression on exactly
        // the machines that most need one.
        media::Log("[window] hardware Direct2D failed (0x%08lX); trying software", hr);
        hr = g_d2d->CreateHwndRenderTarget(
            D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_SOFTWARE),
            D2D1::HwndRenderTargetProperties(window, size), &g_target);
    }
    if (FAILED(hr)) {
        media::Log("[window] no Direct2D render target at all (0x%08lX); "
                   "the window will not paint", hr);
        return false;
    }
    // Authoring is in DIPs; this is the only place the scale factor exists.
    g_target->SetDpi(g_dpi, g_dpi);
    g_target->CreateSolidColorBrush(D2D1::ColorF(D2D1::ColorF::White), &g_brush);
    return g_brush != nullptr;
}

// ── Drawing primitives ───────────────────────────────────────────────────────

void Fill(const D2D1_RECT_F& rect, float radius, const D2D1_COLOR_F& colour) {
    g_brush->SetColor(colour);
    if (radius <= 0.0f) {
        g_target->FillRectangle(rect, g_brush);
        return;
    }
    g_target->FillRoundedRectangle(D2D1::RoundedRect(rect, radius, radius), g_brush);
}

void Stroke(const D2D1_RECT_F& rect, float radius, const D2D1_COLOR_F& colour,
            float width = 1.0f) {
    g_brush->SetColor(colour);
    // Inset by half the stroke so the line lands inside the box rather than
    // straddling its edge — otherwise adjacent hairlines read as 2px.
    const float half = width / 2.0f;
    const D2D1_RECT_F inner{rect.left + half, rect.top + half,
                            rect.right - half, rect.bottom - half};
    if (radius <= 0.0f) {
        g_target->DrawRectangle(inner, g_brush, width);
        return;
    }
    g_target->DrawRoundedRectangle(D2D1::RoundedRect(inner, radius, radius),
                                   g_brush, width);
}

void Text(const std::wstring& text, IDWriteTextFormat* format,
          const D2D1_RECT_F& rect, const D2D1_COLOR_F& colour,
          DWRITE_TEXT_ALIGNMENT align = DWRITE_TEXT_ALIGNMENT_LEADING) {
    if (!format || text.empty()) {
        return;
    }
    format->SetTextAlignment(align);
    g_brush->SetColor(colour);
    g_target->DrawTextW(text.c_str(), (UINT32) text.size(), format, rect, g_brush,
                        D2D1_DRAW_TEXT_OPTIONS_CLIP);
}

/// `text` on one line in `rect`, ending in "…" where it does not fit: a value
/// that wrapped -- a long DNS name, a Tailscale name -- lost its top and bottom
/// to the row's height, centred as every format here is.
void TextOneLine(const std::wstring& text, IDWriteTextFormat* format,
                 const D2D1_RECT_F& rect, const D2D1_COLOR_F& colour,
                 DWRITE_TEXT_ALIGNMENT align = DWRITE_TEXT_ALIGNMENT_LEADING) {
    if (!format || text.empty() || rect.right <= rect.left) {
        return;
    }
    IDWriteTextLayout* layout = nullptr;
    if (FAILED(g_dwrite->CreateTextLayout(text.c_str(), (UINT32) text.size(), format,
                                          rect.right - rect.left, rect.bottom - rect.top,
                                          &layout))
        || layout == nullptr) {
        Text(text, format, rect, colour, align);
        return;
    }
    layout->SetTextAlignment(align);
    layout->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
    IDWriteInlineObject* ellipsis = nullptr;
    if (SUCCEEDED(g_dwrite->CreateEllipsisTrimmingSign(format, &ellipsis)) && ellipsis) {
        const DWRITE_TRIMMING trimming{DWRITE_TRIMMING_GRANULARITY_CHARACTER, 0, 0};
        layout->SetTrimming(&trimming, ellipsis);
    }
    g_brush->SetColor(colour);
    g_target->DrawTextLayout(D2D1::Point2F(rect.left, rect.top), layout, g_brush,
                             D2D1_DRAW_TEXT_OPTIONS_CLIP);
    if (ellipsis) { ellipsis->Release(); }
    layout->Release();
}

/// How tall this text is when wrapped to `width`, in DIPs.
///
/// Every block on this window used to be given a height picked by eye — the
/// banner's reason got 40 DIP, two lines' worth. The real strings run to four,
/// and because every format here is vertically centred, a four-line block in a
/// two-line box does not simply overflow downwards: it centres, so its first
/// lines are drawn UP THROUGH the sentence above it and its last lines are
/// clipped away. It reads as two paragraphs printed on top of each other, and
/// only for the longest string, which is the one that matters most.
/// `designed` is the height the design gives this block. It is honoured when the
/// text fits inside it, so the window keeps the rhythm it was drawn with, and
/// exceeded only when the alternative is losing words.
///
/// Rounded up to a whole DIP, so everything stacked under it stays on the DIP
/// grid and a hairline at 100% lands on one row of pixels instead of two.
float MeasureHeight(const std::wstring& text, IDWriteTextFormat* format, float width,
                    float designed = 0.0f) {
    if (!format || text.empty() || width <= 0.0f) {
        return designed;
    }
    IDWriteTextLayout* layout = nullptr;
    if (FAILED(g_dwrite->CreateTextLayout(text.c_str(), (UINT32) text.size(), format,
                                          width, 4096.0f, &layout))
        || layout == nullptr) {
        return 0.0f;
    }
    DWRITE_TEXT_METRICS metrics{};
    layout->GetMetrics(&metrics);
    layout->Release();
    const float height = std::ceil(metrics.height);
    return height > designed ? height : designed;
}

/// How wide this text is on one line, in DIPs. Buttons are sized to their
/// caption rather than all being one width, so "OK" is not a slab and "Open
/// SolStream" is not squeezed against its own edges.
float MeasureWidth(const std::wstring& text, IDWriteTextFormat* format) {
    if (!format || text.empty()) {
        return 0.0f;
    }
    IDWriteTextLayout* layout = nullptr;
    if (FAILED(g_dwrite->CreateTextLayout(text.c_str(), (UINT32) text.size(), format,
                                          4096.0f, 4096.0f, &layout))
        || layout == nullptr) {
        return 0.0f;
    }
    DWRITE_TEXT_METRICS metrics{};
    layout->GetMetrics(&metrics);
    layout->Release();
    return std::ceil(metrics.widthIncludingTrailingWhitespace);
}

/// The height of one line of `format`, for putting a dot beside the FIRST line
/// of a block that may wrap rather than beside the middle of the block.
float LineHeight(IDWriteTextFormat* format) {
    return MeasureHeight(L"Ag", format, 4096.0f);
}

/// The focus ring: one geometry everywhere. Two DIPs of the parent's own ground
/// between the control and a two-DIP accent stroke, at a radius concentric with
/// whatever it surrounds. Drawn outside the layout box, so focus never reflows
/// anything — which is why every container owes it kFocusClearance of room.
void FocusRing(const D2D1_RECT_F& control, float control_radius) {
    const float gap = metric::kFocusGap;
    const float stroke = metric::kFocusStroke;
    const D2D1_RECT_F ring{control.left - gap - stroke / 2,
                           control.top - gap - stroke / 2,
                           control.right + gap + stroke / 2,
                           control.bottom + gap + stroke / 2};
    g_brush->SetColor(g_palette.accent);
    const float radius = control_radius + metric::kFocusRadiusBump;
    g_target->DrawRoundedRectangle(D2D1::RoundedRect(ring, radius, radius),
                                   g_brush, stroke);
}

/// The logo, as the application's own icon: resource 1, which holds it at the
/// pixel sizes this window draws it at (38 DIP is 38 to 76 pixels from 100% to
/// 200% scaling), so it is copied rather than scaled and stays as sharp as the
/// text beside it. One bitmap is kept, for the size last asked for, and dropped
/// with the render target it belongs to (`g_logo`).

ID2D1Bitmap* LogoBitmap(int px) {
    if (g_logo && g_logo_px == px) {
        return g_logo;
    }
    if (g_logo) { g_logo->Release(); g_logo = nullptr; }
    HICON icon = (HICON) LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(1),
                                    IMAGE_ICON, px, px, LR_DEFAULTCOLOR);
    if (!icon) {
        return nullptr;
    }
    std::vector<BYTE> pixels((size_t) px * px * 4);
    bool read = false;
    ICONINFO info{};
    if (GetIconInfo(icon, &info)) {
        BITMAPINFO bmi{};
        bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = px;
        bmi.bmiHeader.biHeight = -px;  // top-down, as Direct2D wants the rows
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;
        HDC screen = GetDC(nullptr);
        read = GetDIBits(screen, info.hbmColor, 0, (UINT) px, pixels.data(), &bmi,
                         DIB_RGB_COLORS) == px;
        ReleaseDC(nullptr, screen);
        if (info.hbmColor) { DeleteObject(info.hbmColor); }
        if (info.hbmMask) { DeleteObject(info.hbmMask); }
    }
    DestroyIcon(icon);
    if (!read) {
        return nullptr;
    }
    // The icon's colour is straight alpha; Direct2D draws premultiplied.
    for (size_t i = 0; i < pixels.size(); i += 4) {
        const unsigned a = pixels[i + 3];
        pixels[i] = (BYTE) (pixels[i] * a / 255);
        pixels[i + 1] = (BYTE) (pixels[i + 1] * a / 255);
        pixels[i + 2] = (BYTE) (pixels[i + 2] * a / 255);
    }
    const D2D1_BITMAP_PROPERTIES properties = D2D1::BitmapProperties(
        D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED),
        g_dpi, g_dpi);
    if (FAILED(g_target->CreateBitmap(D2D1::SizeU((UINT32) px, (UINT32) px), pixels.data(),
                                      (UINT32) px * 4, properties, &g_logo))) {
        g_logo = nullptr;
        return nullptr;
    }
    g_logo_px = px;
    return g_logo;
}

void DrawLogo(const D2D1_RECT_F& box) {
    const float side = box.bottom - box.top;
    const int px = (int) std::lround(side * g_dpi / 96.0f);
    if (ID2D1Bitmap* logo = LogoBitmap(px)) {
        g_target->DrawBitmap(logo, box, 1.0f, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
        return;
    }
    // An executable without its icon is a broken build, but the window should
    // still say whose it is: the tile's blue, at the tile's radius.
    Fill(box, side * 0.224f, g_palette.accent);
}

/// A status dot, 8 DIP. Green = live, accent with a halo = needs you, coral =
/// failed, faint = idle. The words beside it still carry the severity; the
/// colour only makes the row findable from across the room.
void DrawMark(float cx, float cy, Mark mark) {
    if (mark == Mark::None) {
        return;
    }
    if (mark == Mark::NeedsYou) {
        g_brush->SetColor(D2D1::ColorF(g_palette.accent.r, g_palette.accent.g,
                                       g_palette.accent.b, 0.22f));
        g_target->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), 7.0f, 7.0f),
                              g_brush);
    }
    const float r = metric::kDot / 2.0f;
    g_brush->SetColor(MarkColor(g_palette, mark));
    g_target->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), r, r), g_brush);
}

// ── Interaction ──────────────────────────────────────────────────────────────

enum class ButtonKind { Primary, Secondary };

struct Button {
    int id = 0;
    std::wstring caption;
    ButtonKind kind = ButtonKind::Secondary;
    bool shield = false;     ///< announces that pressing it raises a UAC prompt
    D2D1_RECT_F rect{};      ///< visual box, in DIPs
    bool visible = false;
};

enum ButtonId {
    kIdCopyToken = 1,
    kIdBannerFix,
    // Setup and uninstall. Kept in the same list and the same tab order as the
    // rest, because they are the same kind of control on the same window.
    kIdInstall,
    kIdCancel,
    kIdOpenApp,
    kIdClose,
    kIdRetry,
    kIdRemove,
    // In the summary setup ends on: where to get the Mac app, and Tailscale.
    kIdGetMacApp,
    kIdGetTailscale,
    // A failed setup or removal: the log it wrote, selected in Explorer.
    kIdShowLog,
    // The tick boxes on the setup screen, in the order they are drawn.
    kIdCheckDesktop = 100,
    kIdCheckStartMenu,
    kIdCheckLogon,
    kIdCheckDisplay,
};

/// Where the Mac app comes from: the same releases the updaters read.
constexpr wchar_t kMacAppUrl[] = L"https://github.com/Bruno-Alumn/SolStream/releases/latest";
/// Shown short enough to stay on one line beside its button; the button opens
/// the releases page itself.
constexpr wchar_t kMacAppShown[] = L"github.com/Bruno-Alumn/SolStream";

/// A tick box. Drawn rather than a real BUTTON control for the same reason the
/// buttons are: the design gives its resting, hover, checked and focused looks
/// as colour roles, and a stock checkbox honours none of them.
struct Check {
    int id = 0;
    const wchar_t* caption = L"";
    const wchar_t* detail = L"";
    bool checked = true;
    bool visible = false;
    D2D1_RECT_F rect{};  ///< the whole row, so the label is clickable too
};

std::vector<Check> g_checks;

Check* FindCheck(int id) {
    for (Check& check : g_checks) {
        if (check.id == id) {
            return &check;
        }
    }
    return nullptr;
}

bool CheckedById(int id) {
    const Check* check = FindCheck(id);
    return check != nullptr && check->checked;
}

std::vector<Button> g_buttons;
int g_hot = 0;       ///< under the pointer
int g_pressed = 0;   ///< mouse is down on it
int g_focus = 0;     ///< keyboard focus
/// Suppress the ring on mouse-driven focus, or every click leaves one behind.
bool g_keyboard_nav = false;

Button* FindButton(int id) {
    for (Button& button : g_buttons) {
        if (button.id == id) {
            return &button;
        }
    }
    return nullptr;
}

/// Hit rects are never shorter than the platform's 32 DIP minimum. Every button
/// is drawn at that height now, so this only matters if one is ever drawn
/// smaller — and then it still is not a target the pointer has to aim for.
bool HitButton(const Button& button, float x, float y) {
    if (!button.visible) {
        return false;
    }
    const float height = button.rect.bottom - button.rect.top;
    const float grow = height < metric::kButtonHit
                           ? (metric::kButtonHit - height) / 2.0f : 0.0f;
    return x >= button.rect.left && x <= button.rect.right
           && y >= button.rect.top - grow && y <= button.rect.bottom + grow;
}

/// The elevation glyph's box. metric::kShieldExtra is the box and the gap
/// between it and the caption.
constexpr float kShieldW = 12.0f;

/// A button's width: its caption plus the design's padding, never narrower
/// than `min_width`, and wider by the glyph when it carries the UAC shield.
float ButtonWidth(const std::wstring& caption, bool shield, float min_width) {
    const float width = MeasureWidth(caption, g_fmt_button)
                      + metric::kButtonPadX * 2.0f
                      + (shield ? metric::kShieldExtra : 0.0f);
    return width > min_width ? width : min_width;
}

void DrawButton(const Button& button) {
    if (!button.visible) {
        return;
    }
    const bool hot = g_hot == button.id;
    const bool down = g_pressed == button.id && hot;
    const bool focused = g_focus == button.id && g_keyboard_nav;
    const float radius = metric::kRadiusButton;

    D2D1_COLOR_F ink{};
    if (button.kind == ButtonKind::Primary) {
        // Filled accent blue, no border. One of these per screen at most: it is
        // the thing the screen is asking you to do.
        Fill(button.rect, radius,
             down ? g_palette.accentPressed
                  : (hot ? g_palette.accentHover : g_palette.accent));
        ink = g_palette.onAccent;
    } else {
        // Raised, with a hairline that lifts to `edge` under the pointer. Down
        // is the hairline's own colour as a fill: one step further from the
        // ground in either theme, which is what a press should look like.
        Fill(button.rect, radius, down ? g_palette.hairline : g_palette.raised);
        Stroke(button.rect, radius,
               hot || down ? g_palette.edge : g_palette.hairline);
        ink = g_palette.text;
        // A contrast theme's hairline IS its text colour, so a pressed caption
        // vanished into its fill. Pressed is the theme's highlight instead,
        // with the highlight's own text on it.
        if (down && g_palette.contrast) {
            Fill(button.rect, radius, g_palette.accent);
            ink = g_palette.onAccent;
        }
    }

    // The caption — and the shield, when there is one — centred as a group,
    // so the glyph does not push the word off the button's middle.
    const float caption_w = MeasureWidth(button.caption, g_fmt_button);
    const float group = caption_w + (button.shield ? metric::kShieldExtra : 0.0f);
    const float mid = (button.rect.left + button.rect.right) / 2.0f;
    float left = mid - group / 2.0f;
    if (button.shield) {
        // The shield says "this elevates" before the UAC prompt steals focus.
        Text(L"⛊", g_fmt_button,
             D2D1::RectF(left - 2.0f, button.rect.top, left + kShieldW + 2.0f,
                         button.rect.bottom),
             ink, DWRITE_TEXT_ALIGNMENT_CENTER);
        left += metric::kShieldExtra;
    }
    Text(button.caption, g_fmt_button,
         D2D1::RectF(left, button.rect.top, left + caption_w + 1.0f,
                     button.rect.bottom),
         ink);

    if (focused) {
        FocusRing(button.rect, radius);
    }
}

bool HitCheck(const Check& check, float x, float y) {
    return check.visible && x >= check.rect.left && x <= check.rect.right
           && y >= check.rect.top && y <= check.rect.bottom;
}

void DrawCheck(const Check& check) {
    if (!check.visible) {
        return;
    }
    constexpr float kBox = 18.0f;
    const bool hot = g_hot == check.id;
    const bool focused = g_focus == check.id && g_keyboard_nav;

    const float row_h = check.rect.bottom - check.rect.top;
    const float top = check.rect.top + (row_h - kBox) / 2.0f;
    const D2D1_RECT_F box{check.rect.left, top, check.rect.left + kBox, top + kBox};

    if (check.checked) {
        Fill(box, metric::kRadiusCheck,
             hot ? g_palette.accentHover : g_palette.accent);
        // The tick, two strokes. A glyph would need a font that has one at this
        // size and would sit a pixel off centre on half the machines that do.
        g_brush->SetColor(g_palette.onAccent);
        const float l = box.left;
        const float t = box.top;
        g_target->DrawLine(D2D1::Point2F(l + 4.5f, t + 9.5f),
                           D2D1::Point2F(l + 7.75f, t + 12.75f), g_brush, 2.0f,
                           g_round_stroke);
        g_target->DrawLine(D2D1::Point2F(l + 7.75f, t + 12.75f),
                           D2D1::Point2F(l + 13.5f, t + 5.75f), g_brush, 2.0f,
                           g_round_stroke);
    } else {
        // An empty box is a control at rest: surface inside, `edge` around it
        // — a hairline would be too faint to read as something to click.
        Fill(box, metric::kRadiusCheck, g_palette.surface);
        Stroke(box, metric::kRadiusCheck,
               hot ? g_palette.textMuted : g_palette.edge);
    }

    const float text_left = check.rect.left + kBox + space::kMd;
    Text(check.caption, g_fmt_body,
         D2D1::RectF(text_left, check.rect.top, check.rect.right, check.rect.bottom),
         g_palette.text);

    if (focused) {
        FocusRing(box, metric::kRadiusCheck);
    }
}

// ── What a screen reader is given ────────────────────────────────────────────

/// Each drawn control's number for a screen reader (window_access.h).
constexpr struct { int control; long id; } kAccessControls[] = {
    {kIdCopyToken, kAccessCopyToken},
    {kIdBannerFix, kAccessBannerButton},
    {kIdInstall, kAccessInstall},
    {kIdCancel, kAccessCancel},
    {kIdOpenApp, kAccessOpenApp},
    {kIdClose, kAccessClose},
    {kIdRetry, kAccessRetry},
    {kIdRemove, kAccessRemove},
    {kIdGetMacApp, kAccessGetMacApp},
    {kIdGetTailscale, kAccessGetTailscale},
    {kIdShowLog, kAccessShowLog},
    {kIdCheckDesktop, kAccessCheckDesktop},
    {kIdCheckStartMenu, kAccessCheckStartMenu},
    {kIdCheckLogon, kAccessCheckLogon},
    {kIdCheckDisplay, kAccessCheckDisplay},
};

long AccessIdOf(int control) {
    for (const auto& pair : kAccessControls) {
        if (pair.control == control) {
            return pair.id;
        }
    }
    return kAccessWindow;
}

int ControlOf(long id) {
    for (const auto& pair : kAccessControls) {
        if (pair.id == id) {
            return pair.control;
        }
    }
    return 0;
}

/// Everything but the buttons and tick boxes, recorded as this painting drew
/// it, so what is read out is what is on the screen.
std::vector<std::pair<long, AccessChild>> g_spoken;
/// The window has just been given the keyboard: said with the next painting.
bool g_focus_came = false;

AccessChild AccessPiece(AccessRole role, std::wstring name, const D2D1_RECT_F& rect) {
    const float scale = g_dpi / 96.0f;
    AccessChild piece;
    piece.role = role;
    piece.name = std::move(name);
    piece.left = std::lround(rect.left * scale);
    piece.top = std::lround(rect.top * scale);
    piece.right = std::lround(rect.right * scale);
    piece.bottom = std::lround(rect.bottom * scale);
    return piece;
}

void Spoken(long id, std::wstring text, const D2D1_RECT_F& rect,
            AccessRole role = AccessRole::Text) {
    if (!text.empty()) {
        g_spoken.emplace_back(id, AccessPiece(role, std::move(text), rect));
    }
}

/// What has just been painted, handed to whoever reads the screen.
void PublishAccess() {
    std::vector<std::pair<long, AccessChild>> drawn = g_spoken;
    for (const Button& button : g_buttons) {
        if (button.visible) {
            drawn.emplace_back(AccessIdOf(button.id),
                               AccessPiece(AccessRole::Button, button.caption, button.rect));
        }
    }
    for (const Check& check : g_checks) {
        if (check.visible) {
            AccessChild box = AccessPiece(AccessRole::CheckBox, check.caption, check.rect);
            box.checked = check.checked;
            drawn.emplace_back(AccessIdOf(check.id), std::move(box));
        }
    }
    const bool came = g_focus_came;
    g_focus_came = false;
    AccessPublish(MakeAccessScreen(std::move(drawn), AccessIdOf(g_focus)), came);
}

// ── What the window is currently saying ──────────────────────────────────────

/// What the banner's button does. Decided by Describe, the same function that
/// decides what the button SAYS, so the two cannot disagree.
enum class BannerAction { None, Dismiss, InstallDriver, InstallUpdate, OpenAdvice };

struct Screen {
    // A short title and the sentence under it, the same shape as setup's. One
    // long headline wrapped and left "this PC." alone on a line of its own; a
    // title short enough never to wrap cannot do that.
    std::wstring headline;
    std::wstring subtitle;
    // The banner is a sentence, a reason, and one button. Empty `what` means no
    // banner at all — most of this window's life.
    std::wstring what;
    std::wstring why;
    std::wstring fix;
    std::wstring code;
    Mark mark = Mark::None;  ///< the dot beside the banner's first line
    bool fix_primary = true; ///< "OK" is not the thing the screen is asking for
    bool shield = false;
    bool connected = false;
    BannerAction action = BannerAction::None;
};

/// The dot beside a notice: working while its job runs, then how it went.
Mark g_notice_mark = Mark::None;
/// The notice is about an update: its progress, or the answer to something
/// asked. Those are said even over the two hard failures below, which every
/// other notice waits behind -- an update may be what fixes the failure, and
/// "Check for updates" chosen from the tray must get an answer in the window it
/// opened.
bool g_notice_about_update = false;
/// The notice is the virtual display's set-up: its progress, which may be
/// waiting on a Windows prompt that is explained only here, or its answer.
/// Said over the hard failures too, for the same reason as an update's: Set up
/// chosen from the tray must get its answer -- a restart to make, or why it
/// failed -- in the window it opened, not hours later once the failure clears.
bool g_notice_about_display = false;

void SetNotice(std::wstring what, std::wstring why, Mark mark, bool about_update,
               bool about_display = false) {
    g_notice = std::move(what);
    g_notice_detail = std::move(why);
    g_notice_mark = mark;
    g_notice_about_update = about_update;
    g_notice_about_display = about_display;
}

/// The button that opens the place the banner's advice names, if it names
/// one. The quiet button and no shield: it opens a window, it changes nothing.
void ShowAdviceButton(Screen& screen, const HostStatus& status) {
    const AdvicePlace place = AdvicePlaceFor(status);
    if (place == AdvicePlace::None) {
        return;
    }
    screen.fix = AdviceCaption(place);
    screen.fix_primary = false;
    screen.shield = false;
    screen.action = BannerAction::OpenAdvice;
}

/// The banner's Set up, or while a Mac is connected, when it can be had. Every
/// Set up can attach, resize or rescale a display, and with a Mac connected
/// that is the layout changing under a running capture, or under a game
/// running full screen.
void OfferSetUp(Screen& screen, bool shield) {
    if (screen.connected) {
        screen.why += L" You can set it up once your Mac has disconnected.";
        return;
    }
    screen.fix = L"Set up";
    screen.shield = shield;
    screen.action = BannerAction::InstallDriver;
}

/// Derive what to show from what the agent last reported. One banner at a time:
/// failures cascade, and four banners describing one broken link is noise.
Screen Describe(const HostStatus& status) {
    Screen screen;
    screen.connected = status.connected_clients > 0;

    // The two hard failures keep the headline and subtitle whatever else is
    // said. Their rows give way only to an update (g_notice_about_update), and
    // to the virtual display's set-up until its answer is dismissed
    // (g_notice_about_display).
    bool failing = true;
    if (status.address.empty()) {
        screen.headline = L"Not reachable yet.";
        screen.subtitle = L"SolStream is ready, but your Mac can't reach this PC.";
        // Only shown with no address at all: no network, rather than one
        // the Mac is not on -- and Tailscale counts as one.
        screen.what = L"This PC has no network address.";
        screen.why = L"Connect it to Wi-Fi or Ethernet, or check the router gave it an "
                     L"address. SolStream notices by itself.";
        screen.code = L"SS-104";
        screen.mark = Mark::Failed;
    } else if (!status.streaming_ready) {
        screen.headline = L"Streaming didn't start.";
        screen.subtitle = L"SolStream couldn't start streaming on this PC.";
        screen.what = status.streaming_detail.empty()
                          ? L"The streaming host stopped."
                          : status.streaming_detail;
        // Said by the agent, which knows which of its reasons this is. This
        // line used to say SolStream restarted a crashed host, which was true
        // of Sunshine and of nothing here since: nothing restarts the host,
        // and the only way to this banner is a PC that cannot capture at all.
        screen.why = status.streaming_why;
        screen.code = L"SS-311";
        screen.mark = Mark::Failed;
    } else {
        failing = false;
        screen.headline = screen.connected ? L"Streaming to your Mac."
                                           : L"Ready for your Mac.";
        // Connected, the token is hidden, so the subtitle says where it went
        // rather than leaving somebody to look for it.
        screen.subtitle = screen.connected
            ? L"The pairing token is hidden while your Mac is connected."
            : L"Open SolStream on your Mac and pick this PC.";
    }

    // What a button just did, said in the window rather than in a system dialog
    // that knows nothing about this program's theme. It outranks the driver
    // advisory below, because it is the answer to the button that advisory
    // offered — showing the question again underneath its own answer would be
    // absurd — but not the two hard failures above, which are still true.
    //
    // Except an update's and the virtual display's set-up's, from the moment
    // they start until their answer is dismissed (g_notice_about_update,
    // g_notice_about_display).
    if (!g_notice.empty() && (!failing || g_notice_about_update || g_notice_about_display)) {
        screen.what = g_notice;
        screen.why = g_notice_detail + (g_job_running ? PromptHint() : std::wstring());
        screen.mark = g_notice_mark;
        screen.code.clear();
        // Nothing to dismiss until it has finished saying it. Dismissing is not
        // the screen's main action, so it is the quiet button.
        const bool busy = g_job_running || g_update_checking || g_update_installing;
        screen.fix = busy ? L"" : L"OK";
        screen.fix_primary = false;
        screen.shield = false;
        screen.action = busy ? BannerAction::None : BannerAction::Dismiss;
        return screen;
    }

    // An update outranks the driver advisory below, which can stand for as
    // long as somebody is happy streaming their main display -- an update
    // behind it would never be seen; the tray's "Set up virtual display" keeps
    // that one reachable. It outranks the hard failures' rows too, since it
    // may be what fixes them. Nothing installs on its own: the button does,
    // and not while a Mac is streaming, because the installer restarts this
    // host and that would end the stream under whoever is using it.
    //
    // Except while a Mac is connected without the virtual display, or with it
    // not attached: Install can't be pressed then anyway, and that is exactly
    // when the advisory is true -- everything on the main display is going to
    // the Mac.
    if (g_update_found
        && !(screen.connected && (!status.virtual_display || status.display_detached))) {
        screen.what = (g_update_downloaded ? L"Update ready to install: " : L"Update available: ")
                    + ToWide(g_update.version);
        screen.mark = Mark::NeedsYou;
        screen.code.clear();
        if (screen.connected) {
            screen.why = L"You can install it once your Mac has disconnected. "
                         L"Installing restarts SolStream on this PC.";
        } else {
            // The logon choice is kept (InstalledOptions reads it back), so
            // the only thing worth warning about is the permission prompt.
            screen.why = L"Windows asks for permission first. Installing restarts "
                         L"SolStream.";
            screen.fix = L"Install";
            screen.shield = true;
            screen.action = BannerAction::InstallUpdate;
        }
        return screen;
    }
    if (failing) {
        ShowAdviceButton(screen, status);
        return screen;
    }

    if (!status.virtual_display && status.driver_restart_pending) {
        // Installed, and Windows starts it at the restart. No button: the
        // restart is the one thing left, and Device Manager has nothing to
        // turn on.
        screen.what = L"Restart this PC to finish setting up the virtual display.";
        screen.why = L"Windows finishes installing it when this PC restarts. Until then "
                     L"SolStream streams your main display.";
        screen.mark = Mark::NeedsYou;
        return screen;
    }

    // Running, and not attached: Windows has it, but not on the desktop, so
    // there is nothing on it to capture. The host leaves it so when it starts
    // -- attaching it is a reconfiguration of the whole desktop -- and Set up
    // is what attaches it.
    //
    // No shield on either: with the driver running, Set up attaches and scales
    // it in this process, which needs the session and not administrator rights.
    if (status.virtual_display && status.display_detached) {
        screen.what = L"Streaming your main display.";
        screen.why = L"SolStream's virtual display is installed, but Windows isn't using it. "
                     L"Set up attaches it, so the picture fits your Mac and nothing dragged "
                     L"over the application goes with it.";
        screen.mark = Mark::NeedsYou;
        OfferSetUp(screen, false);
        return screen;
    }

    // Attached, at a scaling setup did not choose: Windows attaches a new
    // display at its own recommended scaling, and nothing but Set up changes
    // it. Below 200%, text arrives on a Retina Mac smaller than it should be.
    if (status.virtual_display && status.display_off_scale != 0) {
        screen.what = L"The virtual display isn't scaled for your Mac.";
        screen.why = L"It is at " + std::to_wstring(status.display_off_scale)
                   + L"% scaling, so text on your Mac is a different size from your Mac's "
                     L"own. Set up sets it to "
                   + std::to_wstring(kDefaultScalePercent) + L"%, to match a Retina Mac.";
        screen.mark = Mark::NeedsYou;
        OfferSetUp(screen, false);
        return screen;
    }

    // Missing driver is an advisory, not a failure. SolStream captures the main
    // display instead and everything works — which is why this does not take
    // over the headline, and why the row beside it is "needs you" rather than
    // the coral dot that means broken.
    //
    // It is still worth saying, because the two things it costs are exactly the
    // two a person would otherwise discover the hard way: whatever they drag
    // over the streamed application goes down the wire with it, and the canvas
    // is the monitor's size rather than the Mac's, so the picture is scaled.
    if (!status.virtual_display) {
        screen.what = L"Streaming your main display.";
        screen.why = L"That works, but everything on that display goes to your Mac, "
                     L"including anything you drag over the application, and the "
                     L"picture is your monitor's size rather than your Mac's. ";
        screen.mark = Mark::NeedsYou;
        // No button where pressing it can only fail: the driver that is here
        // is switched off or failing, or this is an ARM PC. Turning it on is
        // said only of one that is switched off: a failing one has no switch,
        // and people told to turn it on went looking for one.
        if (status.driver_ours) {
            screen.why += status.driver_off
                ? L"SolStream's virtual display is turned off. Set up turns it on."
                : L"SolStream's virtual display didn't start. Set up restarts it.";
            OfferSetUp(screen, true);
        } else if (status.driver_off) {
            screen.why += L"This PC's Virtual Display Driver is turned off; turn it on in "
                          L"Device Manager (Display adapters) to stream to it.";
            ShowAdviceButton(screen, status);
        } else if (status.driver_failing) {
            screen.why += L"This PC's Virtual Display Driver isn't running. Restarting this "
                          L"PC may start it; if not, Device Manager (Display adapters) says "
                          L"why.";
            ShowAdviceButton(screen, status);
        } else if (!CanInstallDisplayDriver()) {
            screen.why += L"SolStream can't install a virtual display on an ARM PC. "
                        + ToWide(ManualInstallAdvice());
        } else {
            screen.why += L"A virtual display fixes both: SolStream downloads the free "
                          L"Virtual Display Driver, checks it, and sets it up.";
            OfferSetUp(screen, true);
        }
    }
    return screen;
}

// ── Layout and paint ─────────────────────────────────────────────────────────

struct Row {
    const wchar_t* label;
    std::wstring value;
    Mark mark;          ///< None for a fact; a dot only where there is a state
    bool mono = false;  ///< an address: Cascadia Mono, so 1 and l stay apart
    bool dim = false;   ///< the value is a placeholder, not a reading
};

/// The horizontal lockup: mark, gap, wordmark.
///
/// The logo is the app icon, tile and all, so it sits beside the name the way
/// an icon sits beside its label: the 38 DIP tile is a little taller than the
/// 26 DIP wordmark's line, and the gap between them is 7 DIP.
constexpr float kLockupMark = 38.0f;
constexpr float kLockupH = 38.0f;

void DrawLockup(float left, float top, float right) {
    const float mark_top = top + (kLockupH - kLockupMark) / 2.0f;
    DrawLogo(D2D1::RectF(left, mark_top, left + kLockupMark, mark_top + kLockupMark));
    const float gap = 7.0f;
    Text(L"SolStream", g_fmt_display,
         D2D1::RectF(left + kLockupMark + gap, top, right, top + kLockupH),
         g_palette.text);
    // Which SolStream this is, quietly, at the line's end: asked "which
    // version are you on?", the answer was only in an update's notice.
    Text(std::wstring(L"Version ") + kVersion, g_fmt_caption,
         D2D1::RectF(left, top, right, top + kLockupH), g_palette.textMuted,
         DWRITE_TEXT_ALIGNMENT_TRAILING);
    Spoken(kAccessVersion, std::wstring(L"SolStream version ") + kVersion,
           D2D1::RectF(left, top, right, top + kLockupH));
}

void SetEditFont();
void AccentCaret();

/// Draw the content at `dpi` from the next paint on.
void DrawAt(HWND window, float dpi) {
    g_dpi = dpi;
    if (g_target) {
        g_target->SetDpi(g_dpi, g_dpi);
    }
    SetEditFont();
    // The field rebuilds its caret with its font: the accent one again, not
    // the default black.
    if (g_token_edit && GetFocus() == g_token_edit) {
        AccentCaret();
    }
    InvalidateRect(window, nullptr, FALSE);
}

/// Make the window exactly as tall as what was just laid out.
///
/// There is no designed height any more. The design used to fix the window at
/// 460x560 and every block inside it at a height chosen for the string that was
/// in it when it was drawn — which left a third of the host window empty below
/// the token on a healthy PC, and still clipped the sentence that explains what
/// went wrong on an unhealthy one. So the window is sized to its content: the
/// first layout runs before the window is shown, and every later one corrects
/// it if the content changed.
///
/// `shrink` is false where the window should only ever grow — setup, once it
/// is past the choosing phase, where halving the window under the pointer the
/// moment Install is pressed would look like something broke. Only acts on a
/// difference of more than a DIP, so it cannot oscillate with the WM_SIZE it
/// causes: the layout is a function of the content, not of the window.
void FitToContent(HWND window, float content_bottom, bool shrink) {
    if (!g_target) {
        return;
    }
    const float have = g_target->GetSize().height;
    const float content = std::ceil(content_bottom + space::kXl);
    const float wanted = shrink ? content : (std::max)(content, have);
    // The title bar and borders, which stay at the screen's scale.
    RECT frame{};
    AdjustWindowRectExForDpi(&frame, WS_OVERLAPPEDWINDOW & ~WS_THICKFRAME, FALSE, 0,
                             g_screen_dpi);
    MONITORINFO info{sizeof(info)};
    const bool placed =
        GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &info) != 0;
    const int room = placed ? (int) (info.rcWork.bottom - info.rcWork.top)
                                  - (int) (frame.bottom - frame.top)
                            : 0;
    // Smaller, rather than its last lines off the screen.
    const int fitted = FittedDpi((int) g_screen_dpi, wanted, room);
    const bool refit = ShouldRefit((int) g_dpi, fitted) && (shrink || fitted < (int) g_dpi);
    // The width as well: Windows scales a window it moves to another scale from
    // the size it had, which was a narrower one where the window was fitted.
    const bool narrow = std::fabs(g_target->GetSize().width - metric::kWindowW) > 1.0f;
    if (!refit && !narrow && wanted <= have + 1.0f && wanted >= have - 1.0f) {
        return;
    }
    if (refit) {
        media::Log("[window] drawing at %d dpi on a %u dpi screen", fitted, g_screen_dpi);
        DrawAt(window, (float) fitted);
    }
    const int width = frame.right - frame.left
                    + (int) std::lround(metric::kWindowW * g_dpi / 96.0f);
    const int height = frame.bottom - frame.top + (int) std::lround(wanted * g_dpi / 96.0f);
    // Growing downwards only, a window low on a small screen at 150% put the
    // token and its Copy button below the edge, where nobody could reach
    // them: it cannot be resized or scrolled. Moved up as far as it needs,
    // and no further than the top of the work area.
    RECT at{};
    GetWindowRect(window, &at);
    // A new width goes to both sides. Kept by its left edge, a window across two
    // screens changed which one held most of it, and with that its scale and
    // its width, and back again without end.
    // And whole on the screen it is on, which its other edges can change too.
    LONG left = at.left + ((at.right - at.left) - width) / 2;
    LONG top = at.top;
    if (placed && at.right - at.left != width) {
        left = (std::max)(info.rcWork.left, (std::min)(left, info.rcWork.right - width));
        top = (std::max)(info.rcWork.top, top);
    }
    if (placed && top + height > info.rcWork.bottom) {
        top = (std::max)(info.rcWork.top, info.rcWork.bottom - height);
    }
    SetWindowPos(window, nullptr, left, top, width, height, SWP_NOZORDER | SWP_NOACTIVATE);
}

/// The start of a painting: nothing is on the screen until it is drawn.
void HideAllControls() {
    g_spoken.clear();
    for (Button& button : g_buttons) {
        button.visible = false;
    }
    for (Check& check : g_checks) {
        check.visible = false;
    }
}

/// The setup and uninstall faces. Same four phases either way — choose, work,
/// then say what happened — so they are one screen with different words rather
/// than two screens that would drift.
struct SetupCopy {
    std::wstring headline;
    std::wstring lead;
    std::vector<std::wstring> bullets;
    std::wstring go;       ///< the primary button; empty in the working phase
    bool shield = false;
};

SetupCopy CopyForPhase() {
    const bool removing = g_mode == WindowMode::Uninstall;
    SetupCopy copy;
    switch (g_phase) {
        case Phase::Choosing:
            if (removing) {
                copy.headline = L"Remove SolStream from this PC?";
                copy.lead = L"This takes back everything setup put here.";
                copy.bullets = {
                    L"Removes the program and its shortcuts",
                    L"Deletes the firewall rules it added",
                };
                // Only a driver SolStream installed: one somebody put here for
                // themselves is theirs, and stays.
                if (g_driver_ours) {
                    copy.bullets.push_back(L"Removes the virtual display it installed");
                }
                copy.bullets.push_back(L"Keeps your pairing token, so a reinstall won't "
                                       L"make your Mac pair again");
                copy.go = L"Remove";
            } else {
                copy.headline = L"Install SolStream on this PC.";
                copy.lead = L"Afterwards your Mac can open one application from here.";
                // What InstallSelf actually writes: three firewall rules, all
                // naming SolStream.exe -- the agent's TCP port, the media UDP
                // port, and discovery's, from this PC's own network only. Taken
                // from ports.h rather
                // than typed out, so this sentence cannot drift from the rules
                // the way "the five ports" did. No-break spaces after the
                // protocols, so a wrap never strands "UDP" from its numbers.
                copy.bullets = {
                    L"Copies SolStream to Program Files",
                    L"Opens TCP\u00A0" + std::to_wstring(kDefaultPort) + L" and UDP\u00A0"
                        + std::to_wstring(kDefaultMediaPort) + L" for SolStream alone, and UDP\u00A0"
                        + std::to_wstring(kDiscoveryPort) + L" to your own network only",
                    // Said because it is the promise the tray behaviour keeps,
                    // and the thing a person installing a host most worries about.
                    L"Waits beside the clock, so nothing on this PC is interrupted",
                };
                if (g_stopped_ours
                    || (g_driver_state == DriverState::Ready && g_ready_offers_set_up)) {
                    copy.bullets.push_back(L"Leaves the virtual display on this PC as it is: "
                                           L"it isn't set up for your Mac yet, and Set up in "
                                           L"SolStream's window does that");
                } else if (g_driver_state == DriverState::Ready) {
                    copy.bullets.push_back(L"Streams from the virtual display already on "
                                           L"this PC");
                } else if (g_driver_state == DriverState::RestartPending) {
                    copy.bullets.push_back(L"Streams your main display for now: restart this "
                                           L"PC to finish setting up the virtual display");
                } else if (g_driver_state == DriverState::Off) {
                    copy.bullets.push_back(L"Leaves this PC's Virtual Display Driver as it "
                                           L"is: it's turned off, so SolStream streams your "
                                           L"main display until you turn it on");
                } else if (g_driver_state == DriverState::Failing) {
                    copy.bullets.push_back(L"Leaves this PC's Virtual Display Driver as it "
                                           L"is: it isn't running, so SolStream streams your "
                                           L"main display until it does");
                } else if (!g_can_install_driver) {
                    copy.bullets.push_back(L"Streams your main display: SolStream can't "
                                           L"install a virtual display on an ARM PC");
                }
                copy.go = L"Install";
            }
            copy.shield = true;
            break;
        case Phase::Working:
            copy.headline = removing ? L"Removing SolStream…" : L"Installing SolStream…";
            copy.lead = g_step + PromptHint();
            break;
        case Phase::Done:
            copy.headline = removing ? L"SolStream has been removed."
                                     : L"SolStream is installed.";
            // Setup says what it did in a summary of its own, below, rather
            // than in a sentence here.
            copy.lead = removing ? g_outcome : L"";
            break;
        case Phase::Failed:
            copy.headline = removing ? L"Removing SolStream didn't finish."
                                     : L"Setup didn't finish.";
            copy.lead = g_outcome;
            break;
    }
    return copy;
}

/// An indeterminate bar. Deliberately not a percentage: the work happens in a
/// second, elevated process that reports nothing until it exits, and a bar that
/// invents a number is a bar that sits at 90% for the last two seconds every
/// time. This one only claims that something is still happening.
void DrawWorkingBar(float left, float top, float right) {
    constexpr float kHeight = 4.0f;
    constexpr unsigned kPeriod = 1600;
    const D2D1_RECT_F track{left, top, right, top + kHeight};
    Fill(track, kHeight / 2.0f, g_palette.raised);
    // A contrast theme's button face can be its window colour -- High
    // Contrast White's is -- and the track vanished: outlined instead.
    if (g_palette.contrast) {
        Stroke(track, kHeight / 2.0f, g_palette.edge);
    }

    const float width = right - left;
    const float segment = width * 0.32f;
    const float phase = (float) (GetTickCount64() % kPeriod) / (float) kPeriod;
    // Travels from fully off the left to fully off the right, then clips to the
    // track, so it enters and leaves rather than appearing mid-way.
    const float start = left - segment + phase * (width + segment);
    const D2D1_RECT_F bar{start < left ? left : start, top,
                          start + segment > right ? right : start + segment,
                          top + kHeight};
    if (bar.right > bar.left) {
        Fill(bar, kHeight / 2.0f, g_palette.accent);
    }
}

/// A card: `surface`, one hairline, radius 12. Content sits kCardInset inside.
void DrawCard(const D2D1_RECT_F& rect) {
    Fill(rect, metric::kRadiusCard, g_palette.surface);
    Stroke(rect, metric::kRadiusCard, g_palette.hairline);
}

/// Tailscale's state, asked at most every few seconds: the setup screen
/// repaints thirty times a second for its animation, and the adapter list is
/// not something to walk that often.
struct TailscaleState {
    std::wstring address;
    bool installed = false;
};

TailscaleState CurrentTailscale() {
    static TailscaleState state;
    static ULONGLONG checked = 0;
    const ULONGLONG now = GetTickCount64();
    if (checked == 0 || now - checked > 5000) {
        state.address = TailscaleAddress();
        state.installed = !state.address.empty() || TailscaleInstalled();
        checked = now;
    }
    return state;
}

/// One line of the summary setup ends on: a dot or a step number, what is
/// true now, a sentence under it, and perhaps a button that does the next
/// thing about it.
struct SummaryLine {
    Mark mark = Mark::None;
    std::wstring number;   ///< "1", "2"... in place of a dot, for steps to take
    std::wstring title;
    std::wstring detail;
    bool mono_detail = false;  ///< an address or a link: Cascadia Mono
    int button = 0;
    std::wstring button_caption;
    long access = 0;       ///< its number for a screen reader
};

/// A card of summary lines, hairlines between them, from `top`. Returns where
/// the card ends.
float DrawSummaryCard(const std::vector<SummaryLine>& lines, float pad, float top,
                      float right) {
    const float inset = metric::kCardInset;
    const float lead_w = 20.0f;
    const float text_left = pad + inset + lead_w + space::kSm;
    const float title_h = LineHeight(g_fmt_body);

    // Measured first, so the card can be drawn behind them at its real height.
    std::vector<float> text_w, detail_h, button_w;
    float height = inset;
    for (size_t i = 0; i < lines.size(); ++i) {
        const SummaryLine& line = lines[i];
        button_w.push_back(line.button ? ButtonWidth(line.button_caption, false, 72.0f)
                                       : 0.0f);
        text_w.push_back(right - inset - text_left
                         - (line.button ? button_w.back() + space::kMd : 0.0f));
        detail_h.push_back(MeasureHeight(line.detail,
                                         line.mono_detail ? g_fmt_mono : g_fmt_caption,
                                         text_w.back()));
        height += (std::max)(title_h + (line.detail.empty() ? 0.0f : 2.0f + detail_h.back()),
                           line.button ? metric::kButtonH : 0.0f);
        if (i + 1 < lines.size()) {
            height += space::kMd * 2.0f + 1.0f;
        }
    }
    height += inset;
    DrawCard(D2D1::RectF(pad, top, right, top + height));

    float y = top + inset;
    for (size_t i = 0; i < lines.size(); ++i) {
        const SummaryLine& line = lines[i];
        const float block = (std::max)(
            title_h + (line.detail.empty() ? 0.0f : 2.0f + detail_h[i]),
            line.button ? metric::kButtonH : 0.0f);
        const float lead_cx = pad + inset + lead_w / 2.0f;
        if (!line.number.empty()) {
            Text(line.number, g_fmt_headline,
                 D2D1::RectF(pad + inset, y, pad + inset + lead_w, y + title_h),
                 g_palette.accent, DWRITE_TEXT_ALIGNMENT_CENTER);
        } else {
            DrawMark(lead_cx, y + title_h / 2.0f, line.mark);
        }
        Text(line.title, g_fmt_body,
             D2D1::RectF(text_left, y, text_left + text_w[i], y + title_h), g_palette.text);
        if (!line.detail.empty()) {
            Text(line.detail, line.mono_detail ? g_fmt_mono : g_fmt_caption,
                 D2D1::RectF(text_left, y + title_h + 2.0f, text_left + text_w[i],
                             y + title_h + 2.0f + detail_h[i]),
                 g_palette.textSecondary);
        }
        Spoken(line.access,
               (line.number.empty() ? L"" : line.number + L". ") + line.title
                   + (line.detail.empty() ? L"" : L". " + line.detail),
               D2D1::RectF(text_left, y, text_left + text_w[i],
                           y + title_h + (line.detail.empty() ? 0.0f : 2.0f + detail_h[i])));
        if (line.button) {
            if (Button* button = FindButton(line.button)) {
                const float button_top = y + (block - metric::kButtonH) / 2.0f;
                button->rect = D2D1::RectF(right - inset - button_w[i], button_top,
                                           right - inset, button_top + metric::kButtonH);
                button->caption = line.button_caption;
                button->kind = ButtonKind::Secondary;
                button->shield = false;
                button->visible = true;
                DrawButton(*button);
            }
        }
        y += block;
        if (i + 1 < lines.size()) {
            y += space::kMd;
            Fill(D2D1::RectF(text_left, y, right - inset, y + 1.0f), 0.0f, g_palette.hairline);
            y += 1.0f + space::kMd;
        }
    }
    return top + height;
}

/// What setup did, and what is left to do on the Mac -- the end of setup, in
/// place of the one sentence it used to end on, which said nothing about the
/// display and left the Mac half to be guessed.
float DrawSetupSummary(float pad, float top, float right) {
    std::vector<SummaryLine> done;

    SummaryLine host;
    if (g_outcome.empty()) {
        host.mark = Mark::Live;
        host.title = L"SolStream is running";
        host.detail = g_chosen.start_at_logon
            ? L"It starts when you log in and waits beside the clock."
            : L"Open it from the Start menu whenever you want to stream.";
    } else {
        // InstallSelf's warning: installed, but something is missing.
        host.mark = Mark::NeedsYou;
        host.title = L"SolStream is installed";
        host.detail = g_outcome;
    }
    host.access = kAccessDoneHost;
    done.push_back(host);

    SummaryLine display;
    const std::string& result = g_display_result;
    if (result.rfind("ready", 0) == 0) {
        // Said by the elevated half in so many words, not guessed from what
        // its notes happen to contain. Restart-needed is not called ready:
        // until the restart the display may not have started at all.
        const DisplayEnd end = DisplayEndOf(result);
        const bool restart = end == DisplayEnd::Restart;
        const bool hdr = end == DisplayEnd::HdrOn;
        display.mark = restart || hdr ? Mark::NeedsYou : Mark::Live;
        display.title = restart ? L"Restart this PC to finish"
                      : hdr     ? L"Turn HDR off on the virtual display"
                                : L"Virtual display ready";
        display.detail = hdr ? std::wstring(kHdrLeftOnText) : restart
            ? L"Windows finishes installing the virtual display when this PC restarts. "
              L"If SolStream still streams your main display after that, choose Set up."
            : L"Your Mac gets a screen of its own on this PC, so nothing on your monitor "
              L"is streamed.";
    } else if (result.rfind("failed", 0) == 0) {
        display.mark = Mark::NeedsYou;
        display.title = L"Virtual display not set up";
        display.detail = ToWide(result.size() > 7 ? result.substr(7) : std::string());
        // What is left to do depends on what the failure left, read as it
        // finished: Set up is promised only where the window offers it, on a
        // PC with no device of the driver's at all.
        switch (g_driver_state) {
            case DriverState::Missing:
                display.detail += L" Until then SolStream streams your main display, and its "
                                  L"window offers Set up again.";
                break;
            case DriverState::RestartPending:
                display.detail += L" Restart this PC to finish setting up the virtual "
                                  L"display. Until then SolStream streams your main display.";
                break;
            case DriverState::Off:
                if (g_stopped_ours) {
                    display.detail += L" Until it runs, SolStream streams your main display.";
                    break;
                }
                display.detail += L" The virtual display is installed but turned off, so "
                                  L"SolStream streams your main display. Turn it on in "
                                  L"Device Manager (Display adapters) to stream to it.";
                break;
            case DriverState::Failing:
                if (g_stopped_ours) {
                    display.detail += L" Until it runs, SolStream streams your main display.";
                    break;
                }
                display.detail += L" The virtual display is installed but didn't start, so "
                                  L"SolStream streams your main display. Restarting this PC "
                                  L"may start it; if not, Device Manager (Display adapters) "
                                  L"says why.";
                break;
            case DriverState::Ready:
                // It runs. The window offers Set up again only while it is not
                // attached or not at the scaling, and the host no longer sets
                // it up when it starts, so otherwise the command line is what
                // is left.
                display.detail += g_ready_offers_set_up
                    ? L" Choose Set up in SolStream's window to try again."
                    : L" To try again, run SolStream.exe --configure-display from a "
                      L"command prompt run as administrator.";
                break;
        }
    } else if (g_stopped_ours) {
        display.mark = Mark::NeedsYou;
        display.title = L"Virtual display not running";
        display.detail = L"Until it is, SolStream streams your main display. Choose Set up in "
                         L"SolStream's window to start it.";
    } else if (g_driver_state == DriverState::Ready && g_ready_offers_set_up) {
        // Called ready, it read as done, while SolStream's own window said it
        // was streaming the main display and offered Set up.
        display.mark = Mark::NeedsYou;
        display.title = L"Virtual display not set up yet";
        display.detail = L"There is one on this PC. Choose Set up in SolStream's window to "
                         L"use it at the right size for your Mac.";
    } else if (g_driver_state == DriverState::Ready) {
        display.mark = Mark::Live;
        display.title = L"Virtual display ready";
        display.detail = L"Using the one already on this PC.";
    } else if (g_driver_state == DriverState::RestartPending) {
        display.mark = Mark::NeedsYou;
        display.title = L"Restart this PC to finish";
        display.detail = L"Restart this PC to finish setting up the virtual display. Until "
                         L"then SolStream streams your main display.";
    } else if (g_driver_state == DriverState::Off) {
        display.mark = Mark::NeedsYou;
        display.title = L"Virtual display turned off";
        display.detail = L"It's this PC's own Virtual Display Driver, so SolStream left it "
                         L"alone. Turn it on in Device Manager (Display adapters) to stream "
                         L"to it.";
    } else if (g_driver_state == DriverState::Failing) {
        display.mark = Mark::NeedsYou;
        display.title = L"Virtual display not running";
        display.detail = L"It's this PC's own Virtual Display Driver, so SolStream left it "
                         L"alone. Restarting this PC may start it; if not, Device Manager "
                         L"(Display adapters) says why.";
    } else if (!g_can_install_driver) {
        display.mark = Mark::NeedsYou;
        display.title = L"Streaming your main display";
        display.detail = L"SolStream can't install a virtual display on an ARM PC. "
                       + ToWide(ManualInstallAdvice());
    } else {
        display.mark = Mark::NeedsYou;
        display.title = L"Streaming your main display";
        display.detail = L"You can set up a virtual display any time from SolStream's "
                         L"window.";
    }
    display.access = kAccessDoneDisplay;
    done.push_back(display);

    // Away from home. Read now rather than when setup opened: somebody may
    // have installed Tailscale while this was running.
    SummaryLine away;
    const TailscaleState tailscale_state = CurrentTailscale();
    const std::wstring& tailscale = tailscale_state.address;
    if (!tailscale.empty()) {
        away.mark = Mark::Live;
        away.title = L"Tailscale is on";
        away.detail = L"Your Mac can reach this PC away from home at " + tailscale + L".";
    } else {
        away.mark = Mark::Idle;
        away.title = L"Away from home?";
        away.detail = tailscale_state.installed
            ? L"Turn Tailscale on here and on your Mac, signed in to the same account."
            : L"Install Tailscale here and on your Mac, signed in to the same account. "
              L"It's free. Then type this PC's Tailscale address on the Mac; it is shown here.";
        if (!tailscale_state.installed) {
            away.button = kIdGetTailscale;
            away.button_caption = L"Get Tailscale";
        }
    }
    away.access = kAccessDoneAway;
    done.push_back(away);

    float y = DrawSummaryCard(done, pad, top, right);

    y += space::kXl;
    const float label_h = LineHeight(g_fmt_body);
    Text(L"Next, on your Mac", g_fmt_body, D2D1::RectF(pad, y, right, y + label_h),
         g_palette.textMuted);
    Spoken(kAccessNext, L"Next, on your Mac", D2D1::RectF(pad, y, right, y + label_h));
    y += label_h + space::kSm;

    wchar_t name[MAX_COMPUTERNAME_LENGTH + 1] = {0};
    DWORD name_size = MAX_COMPUTERNAME_LENGTH + 1;
    GetComputerNameW(name, &name_size);
    std::vector<SummaryLine> steps(3);
    steps[0].number = L"1";
    steps[0].title = L"Get SolStream for Mac";
    steps[0].detail = kMacAppShown;
    steps[0].mono_detail = true;
    steps[0].button = kIdGetMacApp;
    steps[0].button_caption = L"Get it";
    steps[1].number = L"2";
    steps[1].title = std::wstring(L"Open it and pick ") + (name[0] ? name : L"this PC");
    steps[1].detail = L"It finds this PC on your network by itself.";
    steps[2].number = L"3";
    steps[2].title = L"Type the pairing token, once";
    steps[2].detail = L"Open SolStream here to see it.";
    steps[0].access = kAccessStepGet;
    steps[1].access = kAccessStepOpen;
    steps[2].access = kAccessStepToken;
    return DrawSummaryCard(steps, pad, y, right);
}

void LayoutAndPaintSetup(HWND window) {
    if (!EnsureTarget(window)) {
        return;
    }
    const SetupCopy copy = CopyForPhase();
    const D2D1_SIZE_F size = g_target->GetSize();
    const float pad = space::kXl;
    const float right = size.width - pad;
    const float width = right - pad;
    const float inset = metric::kCardInset;

    g_target->BeginDraw();
    g_target->Clear(g_palette.ground);
    HideAllControls();

    float y = pad;
    DrawLockup(pad, y, right);
    y += kLockupH + space::kXl;

    // The title, then the sentence under it. A failure's reason is the longest
    // string this window ever holds, so both are measured rather than allotted
    // a height that fits the happy path.
    const float title_h = MeasureHeight(copy.headline, g_fmt_title, width);
    Text(copy.headline, g_fmt_title, D2D1::RectF(pad, y, right, y + title_h),
         g_palette.text);
    Spoken(kAccessHeadline, copy.headline, D2D1::RectF(pad, y, right, y + title_h));
    y += title_h;
    if (!copy.lead.empty()) {
        y += space::kSm;
        const float lead_h = MeasureHeight(copy.lead, g_fmt_body, width);
        Text(copy.lead, g_fmt_body, D2D1::RectF(pad, y, right, y + lead_h),
             g_palette.textSecondary);
        Spoken(kAccessDetail, copy.lead, D2D1::RectF(pad, y, right, y + lead_h));
        y += lead_h;
    }
    if (g_phase == Phase::Working) {
        y += space::kLgr;
        DrawWorkingBar(pad, y, right);
        Spoken(kAccessProgress, L"Working", D2D1::RectF(pad, y, right, y + 4.0f),
               AccessRole::Progress);
        y += 4.0f;
    }
    if (g_phase == Phase::Failed) {
        // The log is the one thing worth asking for when this goes wrong on a
        // machine nobody was watching, so its path is on screen and not in a
        // support article.
        y += space::kMd;
        const std::wstring log = L"Log: " + InstallLogPath();
        const float log_h = MeasureHeight(log, g_fmt_caption, width);
        Text(log, g_fmt_caption, D2D1::RectF(pad, y, right, y + log_h),
             g_palette.textMuted);
        Spoken(kAccessLog, log, D2D1::RectF(pad, y, right, y + log_h));
        y += log_h;
    }

    if (g_phase == Phase::Done && g_mode == WindowMode::Setup) {
        y += space::kLgr;
        y = DrawSetupSummary(pad, y, right);
    }

    // The card, in the choosing phase only. It says what is about to happen,
    // which is the whole of the consent the UAC prompt is about to ask for in
    // the abstract.
    if (!copy.bullets.empty()) {
        y += space::kLgr;
        // Per bullet, not one height for all of them. "Keeps your pairing
        // token, so a reinstall won't make your Mac pair again" wraps to two
        // lines and ran straight out of the bottom of the card.
        const float dot_w = 6.0f;
        const float bullet_left = pad + inset + dot_w + space::kMd;
        const float bullet_w = right - inset - bullet_left;
        std::vector<float> bullet_h;
        float bullets_h = 0.0f;
        for (const std::wstring& bullet : copy.bullets) {
            bullet_h.push_back(MeasureHeight(bullet, g_fmt_body, bullet_w));
            bullets_h += bullet_h.back();
        }
        bullets_h += space::kSm * (float) (copy.bullets.size() - 1);
        const float card_h = inset + bullets_h + inset;
        DrawCard(D2D1::RectF(pad, y, right, y + card_h));

        const float line = LineHeight(g_fmt_body);
        float inner = y + inset;
        for (size_t i = 0; i < copy.bullets.size(); ++i) {
            // The dot sits on the first line rather than in the middle of the
            // block, so a two-line bullet does not put its dot beside the gap.
            // Neutral, not a status: nothing here has happened yet.
            g_brush->SetColor(g_palette.textMuted);
            g_target->FillEllipse(
                D2D1::Ellipse(D2D1::Point2F(pad + inset + dot_w / 2.0f,
                                            inner + line / 2.0f),
                              dot_w / 2.0f, dot_w / 2.0f),
                g_brush);
            Text(copy.bullets[i], g_fmt_body,
                 D2D1::RectF(bullet_left, inner, right - inset, inner + bullet_h[i]),
                 g_palette.text);
            if (kAccessBullet + (long) i <= kAccessBulletLast) {
                Spoken(kAccessBullet + (long) i, copy.bullets[i],
                       D2D1::RectF(bullet_left, inner, right - inset, inner + bullet_h[i]));
            }
            inner += bullet_h[i] + space::kSm;
        }
        y += card_h;
    }

    // The tick boxes, only while there is still a choice to make and only when
    // installing — there is nothing optional about removing something.
    if (g_phase == Phase::Choosing && g_mode == WindowMode::Setup) {
        y += space::kXl;
        const float label_h = LineHeight(g_fmt_body);
        Text(L"Also", g_fmt_body, D2D1::RectF(pad, y, right, y + label_h),
             g_palette.textMuted);
        Spoken(kAccessAlso, L"Also", D2D1::RectF(pad, y, right, y + label_h));
        y += label_h;
        // The box sits on the content edge, in line with everything above it.
        // Its focus ring reaches kFocusClearance outside that, into the 24 DIP
        // window inset, which is room enough.
        for (Check& check : g_checks) {
            check.visible = true;
            check.rect = D2D1::RectF(pad, y, right, y + metric::kRowH);
            DrawCheck(check);
            y += metric::kRowH;
        }
        y += space::kSm;
        const std::wstring where = L"Installs to " + InstallDirectory();
        const float where_h = MeasureHeight(where, g_fmt_caption, width);
        Text(where, g_fmt_caption, D2D1::RectF(pad, y, right, y + where_h),
             g_palette.textMuted);
        Spoken(kAccessWhere, where, D2D1::RectF(pad, y, right, y + where_h));
        y += where_h;
        // What ticking the display box agrees to, said before the prompts
        // that follow it: a download, from whom, checked how, and the second
        // Windows prompt that will appear -- so neither comes as a surprise.
        if (FindCheck(kIdCheckDisplay) != nullptr) {
            y += space::kSm;
            const std::wstring about =
                std::wstring(L"The virtual display is the free Virtual Display Driver ")
                + ToWide(kDriverVersion) + L" from " + kDriverProject
                + L". SolStream checks the download before installing it, and Windows "
                  L"asks you to trust its publisher, SignPath Foundation. It gives "
                  L"your Mac a screen of its own, so nothing on your monitor is "
                  L"streamed.";
            const float about_h = MeasureHeight(about, g_fmt_caption, width);
            Text(about, g_fmt_caption, D2D1::RectF(pad, y, right, y + about_h),
                 g_palette.textMuted);
            Spoken(kAccessAboutDisplay, about, D2D1::RectF(pad, y, right, y + about_h));
            y += about_h;
        }
    }

    // The buttons sit on the bottom edge, right-aligned, where a Windows setup
    // program's buttons are — primary first, so Tab reaches it first.
    struct Spec { int id; std::wstring caption; ButtonKind kind; bool shield; };
    std::vector<Spec> specs;
    switch (g_phase) {
        case Phase::Choosing:
            specs.push_back({g_mode == WindowMode::Uninstall ? kIdRemove : kIdInstall,
                             copy.go, ButtonKind::Primary, copy.shield});
            specs.push_back({kIdCancel, L"Cancel", ButtonKind::Secondary, false});
            break;
        case Phase::Working:
            break;  // nothing to press, and a greyed button is still a target
        case Phase::Done:
            if (g_mode == WindowMode::Setup) {
                specs.push_back({kIdOpenApp, L"Open SolStream", ButtonKind::Primary,
                                 false});
            }
            specs.push_back({kIdClose, L"Close", ButtonKind::Secondary, false});
            break;
        case Phase::Failed:
            specs.push_back({kIdRetry, L"Try again", ButtonKind::Primary, copy.shield});
            // The path is on screen too, but drawn text: it cannot be clicked,
            // selected or copied, and it is a long one to type.
            specs.push_back({kIdShowLog, L"Show log", ButtonKind::Secondary, false});
            specs.push_back({kIdClose, L"Close", ButtonKind::Secondary, false});
            break;
    }
    // Room for the buttons as well, or a long failure message runs underneath
    // them. With no buttons (the working phase) the content simply ends.
    const float content_bottom =
        specs.empty() ? y : y + space::kXl + metric::kButtonH;

    const float button_top = size.height - pad - metric::kButtonH;
    std::vector<float> widths;
    float total = 0.0f;
    for (const Spec& spec : specs) {
        widths.push_back(ButtonWidth(spec.caption, spec.shield, metric::kButtonMinW));
        total += widths.back();
    }
    if (!specs.empty()) {
        total += space::kSm * (float) (specs.size() - 1);
    }
    float button_left = right - total;
    for (size_t i = 0; i < specs.size(); ++i) {
        Button* button = FindButton(specs[i].id);
        if (!button) {
            continue;
        }
        button->rect = D2D1::RectF(button_left, button_top, button_left + widths[i],
                                   button_top + metric::kButtonH);
        button->caption = specs[i].caption;
        button->kind = specs[i].kind;
        button->shield = specs[i].shield;
        button->visible = true;
        DrawButton(*button);
        button_left += widths[i] + space::kSm;
    }

    const HRESULT hr = g_target->EndDraw();
    if (FAILED(hr)) {
        static bool said = false;
        if (!said) {
            said = true;
            media::Log("[window] EndDraw failed (0x%08lX) on the setup screen", hr);
        }
    }
    if (hr == D2DERR_RECREATE_TARGET) {
        DiscardTarget();
        return;
    }
    // Exact while there is still a choice on screen; after that only ever
    // taller, so pressing Install does not collapse the window under the
    // pointer. The working phase's slack sits above the (absent) buttons.
    FitToContent(window, content_bottom, g_phase == Phase::Choosing);
}

void LayoutAndPaint(HWND window) {
    if (!EnsureTarget(window)) {
        // Once. A paint that fails fails sixty times a second, and a log that
        // says so sixty times a second is a log nobody reads.
        static bool said = false;
        if (!said) {
            said = true;
            media::Log("[window] no render target, so nothing is painted");
        }
        return;
    }
    {
        static bool said = false;
        if (!said) {
            said = true;
            const D2D1_SIZE_F reported = g_target->GetSize();
            RECT client{};
            GetClientRect(window, &client);
            media::Log("[window] painting: target %.0fx%.0f DIPs, client %ldx%ld px, "
                       "dpi %.0f", reported.width, reported.height,
                       client.right - client.left, client.bottom - client.top, g_dpi);
        }
    }

    HostStatus status;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        status = g_status;
    }
    const Screen screen = Describe(status);

    const D2D1_SIZE_F size = g_target->GetSize();
    const float pad = space::kXl;
    const float right = size.width - pad;
    const float width = right - pad;
    const float inset = metric::kCardInset;

    g_target->BeginDraw();
    g_target->Clear(g_palette.ground);
    HideAllControls();

    float y = pad;

    // The lockup: the mark, then the wordmark in Segoe UI Variable Display at
    // the design's semibold.
    DrawLockup(pad, y, right);
    y += kLockupH + space::kXl;

    // The title answers "is this PC ready" before anything else is read; the
    // subtitle says what to do about it.
    const float title_h = MeasureHeight(screen.headline, g_fmt_title, width);
    Text(screen.headline, g_fmt_title, D2D1::RectF(pad, y, right, y + title_h),
         g_palette.text);
    Spoken(kAccessHeadline, screen.headline, D2D1::RectF(pad, y, right, y + title_h));
    y += title_h;
    if (!screen.subtitle.empty()) {
        y += space::kSm;
        const float sub_h = MeasureHeight(screen.subtitle, g_fmt_body, width);
        Text(screen.subtitle, g_fmt_body, D2D1::RectF(pad, y, right, y + sub_h),
             g_palette.textSecondary);
        Spoken(kAccessDetail, screen.subtitle, D2D1::RectF(pad, y, right, y + sub_h));
        y += sub_h;
    }
    y += space::kLgr;

    // The banner sits under the title and above the rows, because the rows
    // are its evidence. One sentence, one reason, one button that does the
    // thing — never "Learn more".
    Button* fix = FindButton(kIdBannerFix);
    if (fix) {
        fix->visible = false;
    }
    if (!screen.what.empty()) {
        // Height first, then the card, then its contents. D2D has no z-order —
        // the order of the calls is the z-order — so anything drawn before the
        // fill is simply painted over.
        const bool dot = screen.mark != Mark::None;
        const float text_left = pad + inset + (dot ? metric::kDot + space::kMd : 0.0f);
        const float text_w = right - inset - text_left;
        // The support code sits at the end of the headline's first line, so
        // the headline stops short of it rather than running underneath.
        const float code_room = screen.code.empty()
            ? 0.0f : MeasureWidth(screen.code, g_fmt_caption) + space::kMd;
        // Never narrower than half the line: a window squeezed that far wraps
        // the headline rather than giving it no width at all.
        const float what_w = (std::max)(text_w - code_room, text_w / 2.0f);
        const float what_h = MeasureHeight(screen.what, g_fmt_headline, what_w);
        const float why_h = MeasureHeight(screen.why, g_fmt_body, text_w);
        const bool has_fix = fix && !screen.fix.empty();
        const float top = y;
        const float height = inset + what_h
                             + (why_h > 0.0f ? space::kXs + why_h : 0.0f)
                             + (has_fix ? space::kLg + metric::kButtonH : 0.0f)
                             + inset;
        DrawCard(D2D1::RectF(pad, top, right, top + height));

        float inner = top + inset;
        DrawMark(pad + inset + metric::kDot / 2.0f,
                 inner + LineHeight(g_fmt_headline) / 2.0f, screen.mark);
        Text(screen.what, g_fmt_headline,
             D2D1::RectF(text_left, inner, text_left + what_w, inner + what_h),
             g_palette.text);
        Spoken(kAccessBanner,
               screen.code.empty() ? screen.what : screen.what + L" " + screen.code,
               D2D1::RectF(text_left, inner, right - inset, inner + what_h));
        inner += what_h;
        if (why_h > 0.0f) {
            inner += space::kXs;
            Text(screen.why, g_fmt_body,
                 D2D1::RectF(text_left, inner, right - inset, inner + why_h),
                 g_palette.textSecondary);
            Spoken(kAccessBannerDetail, screen.why,
                   D2D1::RectF(text_left, inner, right - inset, inner + why_h));
            inner += why_h;
        }

        if (has_fix) {
            inner += space::kLg;
            const float button_w = ButtonWidth(screen.fix, screen.shield, 0.0f);
            fix->rect = D2D1::RectF(text_left, inner, text_left + button_w,
                                    inner + metric::kButtonH);
            fix->caption = screen.fix;
            fix->shield = screen.shield;
            fix->kind = screen.fix_primary ? ButtonKind::Primary
                                           : ButtonKind::Secondary;
            fix->visible = true;
            DrawButton(*fix);
        }
        if (!screen.code.empty()) {
            // For support, not for the user: small, quiet, always there —
            // trailing on the first line, out of the sentence's way.
            Text(screen.code, g_fmt_caption,
                 D2D1::RectF(right - inset - code_room, top + inset, right - inset,
                             top + inset + LineHeight(g_fmt_headline)),
                 g_palette.textMuted, DWRITE_TEXT_ALIGNMENT_TRAILING);
        }
        y = top + height + space::kLg;
    }

    // Four rows, in the order they fail, in one card. Separated by hairlines
    // rather than boxed: a status list is a table, and its rules do not fade —
    // a fading rule inside a table reads as damage.
    //
    // The first two are facts — a name and an address — and have no dot: a
    // green dot beside a computer's name claims a state the name does not
    // have, and four green dots in a column is a pattern nobody reads. The
    // dot sits beside the VALUE, on the trailing side, so the labels stay one
    // clean column whether a row has a state or not.
    std::vector<Row> rows;
    rows.push_back({L"This PC",
                    status.computer_name.empty() ? L"—" : status.computer_name,
                    Mark::None, false, status.computer_name.empty()});
    rows.push_back({L"Address",
                    status.address.empty() ? L"not reachable" : status.address,
                    Mark::None, !status.address.empty(), status.address.empty()});
    // The address that works away from home, when there is one and it is not
    // already the one above. Only then: a row saying "not set up" would be
    // a fifth line nagging about something optional.
    if (!status.tailscale_address.empty() && status.tailscale_address != status.address) {
        rows.push_back({L"Tailscale", status.tailscale_address, Mark::None, true, false});
    }
    if (screen.connected) {
        rows.push_back({L"Serving",
                        std::to_wstring(status.connected_clients) + L" of 1 · Mac only",
                        Mark::Live});
    } else {
        // "ready", not "running": with no Mac connected nothing is being
        // streamed, and a green "running" read as though something were.
        rows.push_back({L"Streaming",
                        status.streaming_ready ? L"ready" : L"not available",
                        status.streaming_ready ? Mark::Live : Mark::Failed});
    }
    // Named for what it is doing rather than for what is missing. "Virtual
    // display: not installed" reads as a broken component; "Display: your main
    // display" reads as a choice, which is what it is — and its dot is the
    // accent that means "works, but there is something to do", not coral.
    rows.push_back(status.virtual_display && status.display_detached
        ? Row{L"Virtual display", L"not attached", Mark::NeedsYou}
        : status.virtual_display && status.display_off_scale != 0
        ? Row{L"Virtual display",
              (status.display_detail.empty() ? L"—" : status.display_detail) + L" · "
                  + std::to_wstring(status.display_off_scale) + L"%",
              Mark::NeedsYou}
        : status.virtual_display
        ? Row{L"Virtual display",
              status.display_detail.empty() ? L"—" : status.display_detail,
              Mark::Live}
        : Row{L"Display", L"your main display", Mark::NeedsYou});

    const float list_top = y;
    const float list_h = space::kXs * 2.0f + metric::kRowH * (float) rows.size();
    DrawCard(D2D1::RectF(pad, list_top, right, list_top + list_h));
    float ry = list_top + space::kXs;
    const float label_left = pad + inset;
    const float value_left = label_left + 120.0f;
    const float value_right = right - inset;
    for (size_t i = 0; i < rows.size(); ++i) {
        const Row& row = rows[i];
        if (i > 0) {
            Fill(D2D1::RectF(pad + inset, ry, right - inset, ry + 1.0f), 0.0f,
                 g_palette.hairline);
        }
        Text(row.label, g_fmt_body,
             D2D1::RectF(label_left, ry, value_left, ry + metric::kRowH),
             g_palette.textMuted);
        IDWriteTextFormat* format = row.mono ? g_fmt_mono : g_fmt_body;
        // Room for the dot beside a value that fills the column.
        const float mark_room = row.mark != Mark::None ? metric::kDot + space::kSm : 0.0f;
        TextOneLine(row.value, format,
                    D2D1::RectF(value_left + mark_room, ry, value_right, ry + metric::kRowH),
                    row.dim || row.mark == Mark::Failed ? g_palette.textSecondary
                                                        : g_palette.text,
                    DWRITE_TEXT_ALIGNMENT_TRAILING);
        if (row.mark != Mark::None) {
            // Beside the value as drawn: never wider than its column, or the
            // dot landed on the label.
            const float value_w = (std::min)(MeasureWidth(row.value, format),
                                             value_right - value_left - mark_room);
            DrawMark(value_right - value_w - space::kSm - metric::kDot / 2.0f,
                     ry + metric::kRowH / 2.0f, row.mark);
        }
        if (kAccessRow + (long) i <= kAccessRowLast) {
            // The whole value, though the row may end it in "…".
            Spoken(kAccessRow + (long) i, std::wstring(row.label) + L": " + row.value,
                   D2D1::RectF(label_left, ry, value_right, ry + metric::kRowH));
        }
        ry += metric::kRowH;
    }
    y = list_top + list_h;

    // The token answers "what do I type on my Mac", and sits under the rows
    // because it is read far more often than any button is pressed. It hides
    // itself while a Mac is connected: a visible pairing token beside a live
    // session is an invitation.
    Button* copy = FindButton(kIdCopyToken);
    if (screen.connected || status.pairing_token.empty()) {
        if (g_token_edit) { ShowWindow(g_token_edit, SW_HIDE); }
        if (copy) { copy->visible = false; }
    } else {
        y += space::kXl;
        const float label_h = LineHeight(g_fmt_body);
        Text(L"Pairing token", g_fmt_body, D2D1::RectF(pad, y, right, y + label_h),
             g_palette.textSecondary);
        Text(L"Your Mac asks for it once", g_fmt_body,
             D2D1::RectF(pad, y, right, y + label_h), g_palette.textMuted,
             DWRITE_TEXT_ALIGNMENT_TRAILING);
        Spoken(kAccessTokenLabel, L"Pairing token. Your Mac asks for it once.",
               D2D1::RectF(pad, y, right, y + label_h));
        y += label_h + space::kSm;

        // Copy is a secondary button beside the field, not a full-width
        // action. Reserve its width plus a gutter, or the field runs underneath
        // it — and a child EDIT always paints above Direct2D content, so the
        // overlap is total.
        // As wide as its wider caption, so "Copied" does not move the field.
        const float copy_w = (std::max)({ButtonWidth(L"Copy", false, 64.0f),
                                         ButtonWidth(L"Copied", false, 64.0f),
                                         ButtonWidth(L"Couldn't copy", false, 64.0f)});
        const float field_right = right - copy_w - space::kSm;
        const D2D1_RECT_F field{pad, y, field_right, y + metric::kFieldH};
        const bool field_focus = GetFocus() == g_token_edit;
        Fill(field, metric::kRadiusField, g_palette.surface);
        // Focused, the hairline itself becomes the 2 DIP accent ring — the
        // field's own border, not a second ring outside it.
        if (field_focus) {
            Stroke(field, metric::kRadiusField, g_palette.accent, metric::kFocusStroke);
        } else {
            Stroke(field, metric::kRadiusField, g_palette.hairline);
        }
        Spoken(kAccessToken, L"Pairing token", field, AccessRole::Field);

        // The EDIT sits inside the drawn rect, so the border is ours and never
        // the system's, and its one line of text is centred in the field.
        if (g_token_edit) {
            const float scale = g_dpi / 96.0f;
            constexpr float kTextH = 16.0f;
            const int x = (int) std::lround((field.left + metric::kFieldPadX) * scale);
            const int y_px = (int) std::lround(
                (field.top + (metric::kFieldH - kTextH) / 2.0f) * scale);
            const int w = (int) std::lround(
                (field.right - field.left - metric::kFieldPadX * 2) * scale);
            const int h = (int) std::lround(kTextH * scale);
            // Only when it has actually moved. This runs on every paint, and a
            // SetWindowPos that changes nothing still repaints the control and
            // still carries SWP_SHOWWINDOW -- so the field was being redrawn
            // once a second for the whole life of the window, at a position it
            // was already in.
            RECT now{};
            GetWindowRect(g_token_edit, &now);
            MapWindowPoints(HWND_DESKTOP, GetParent(g_token_edit), (POINT*) &now, 2);
            const bool moved = now.left != x || now.top != y_px
                            || now.right - now.left != w || now.bottom - now.top != h;
            if (moved) {
                SetWindowPos(g_token_edit, nullptr, x, y_px, w, h, SWP_NOZORDER);
            }
            if (!IsWindowVisible(g_token_edit)) {
                ShowWindow(g_token_edit, SW_SHOW);
            }
        }

        if (copy) {
            const float mid = y + metric::kFieldH / 2.0f;
            copy->rect = D2D1::RectF(right - copy_w, mid - metric::kButtonH / 2.0f,
                                     right, mid + metric::kButtonH / 2.0f);
            copy->caption = g_token_copy_result == CopyResult::Copied ? L"Copied"
                          : g_token_copy_result == CopyResult::Failed ? L"Couldn't copy"
                          : L"Copy";
            copy->kind = ButtonKind::Secondary;
            copy->visible = true;
            DrawButton(*copy);
        }
        y += metric::kFieldH;
    }
    const float content_bottom = y;

    // PRESENT IT. Without this the whole frame is drawn into a batch that is
    // never submitted, so the window shows nothing at all -- white, with only
    // its real child controls visible, and not one Direct2D call failing to say
    // so. It was lost when the pairing-PIN card was removed: the cut ran from
    // the card through to the comment below, and this sat between them.
    const HRESULT hr = g_target->EndDraw();
    if (FAILED(hr)) {
        static bool said = false;
        if (!said) {
            said = true;
            media::Log("[window] EndDraw failed (0x%08lX)", hr);
        }
    }
    if (hr == D2DERR_RECREATE_TARGET) {
        DiscardTarget();
        return;
    }

    // After EndDraw, never during it: resizing invalidates the render target
    // this function is holding. Both ways on this window: the banner coming
    // and going is the only thing that changes its height, and a window that
    // kept the banner's height after it went is the dead space this replaced.
    FitToContent(window, content_bottom, true);
}

// ── Theme ────────────────────────────────────────────────────────────────────

bool SystemPrefersDark() {
    HKEY key = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER,
                      L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                      0, KEY_READ, &key) != ERROR_SUCCESS) {
        return true;
    }
    DWORD value = 1;
    DWORD size = sizeof(value);
    DWORD type = 0;
    const bool ok = RegQueryValueExW(key, L"AppsUseLightTheme", nullptr, &type,
                                     (LPBYTE) &value, &size) == ERROR_SUCCESS;
    RegCloseKey(key);
    return ok ? value == 0 : true;
}

COLORREF ToColorRef(const D2D1_COLOR_F& colour) {
    return RGB((int) std::lround(colour.r * 255.0f), (int) std::lround(colour.g * 255.0f),
               (int) std::lround(colour.b * 255.0f));
}

/// Follow the system immediately on WM_SETTINGCHANGE — never a restart, and
/// never an in-app theme switch, which would be a second source of truth for
/// something Windows already decides.
///
/// The frame is painted to match: the title bar and the one-pixel border are
/// `ground`, the same colour as every pixel of the client area, so the window
/// is one surface from edge to edge. Without this the title bar and border
/// took the system's own dark grey and the content looked like a panel set
/// into somebody else's frame. Windows 10 ignores the caption and border
/// colours and keeps the immersive dark frame, which is the nearest it has.
void AccentCaret();

/// Whether a Windows contrast theme is on.
bool HighContrast() {
    HIGHCONTRASTW contrast{sizeof(contrast)};
    return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0)
        && (contrast.dwFlags & HCF_HIGHCONTRASTON) != 0;
}

void ApplyTheme(HWND window) {
    const bool contrast = HighContrast();
    if (contrast) {
        SystemColors colors;
        colors.window = GetSysColor(COLOR_WINDOW);
        colors.window_text = GetSysColor(COLOR_WINDOWTEXT);
        colors.button_face = GetSysColor(COLOR_BTNFACE);
        colors.gray_text = GetSysColor(COLOR_GRAYTEXT);
        colors.highlight = GetSysColor(COLOR_HIGHLIGHT);
        colors.highlight_text = GetSysColor(COLOR_HIGHLIGHTTEXT);
        colors.hot_light = GetSysColor(COLOR_HOTLIGHT);
        g_palette = ContrastPalette(colors);
    } else {
        g_palette = SystemPrefersDark() ? DarkPalette() : LightPalette();
    }
    const bool dark = g_palette.dark;
    const BOOL immersive = dark ? TRUE : FALSE;
    DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE, &immersive,
                          sizeof(immersive));
    // Under a contrast theme the frame is the system's to draw, in the
    // theme's own colours: DWMWA_COLOR_DEFAULT hands each back.
    const COLORREF caption = contrast ? DWMWA_COLOR_DEFAULT : ToColorRef(g_palette.ground);
    const COLORREF border = contrast ? DWMWA_COLOR_DEFAULT : ToColorRef(g_palette.ground);
    const COLORREF title = contrast ? DWMWA_COLOR_DEFAULT : ToColorRef(g_palette.text);
    DwmSetWindowAttribute(window, DWMWA_CAPTION_COLOR, &caption, sizeof(caption));
    DwmSetWindowAttribute(window, DWMWA_BORDER_COLOR, &border, sizeof(border));
    DwmSetWindowAttribute(window, DWMWA_TEXT_COLOR, &title, sizeof(title));
    InvalidateRect(window, nullptr, FALSE);
    if (g_token_edit) {
        InvalidateRect(g_token_edit, nullptr, TRUE);
        // In the new theme's accent, if the field has the caret now.
        if (GetFocus() == g_token_edit) {
            AccentCaret();
        }
    }
}

/// The token field's caret, in the accent and kCaretW wide.
///
/// The EDIT makes its own 1px black-on-XOR caret in WM_SETFOCUS and then only
/// moves, shows and hides it; EN_SETFOCUS arrives after that, so replacing the
/// caret here leaves every other part of the control's behaviour alone — no
/// subclassing, nothing between the EDIT and its own messages. A caret is
/// XORed onto what is under it, so the bitmap is the accent XOR the field's
/// ground, which comes out as the accent on that ground. The bitmap must
/// outlive the caret, so the previous one is freed only when the next is made
/// (the EDIT has destroyed the old caret on the way out by then).
///
/// The selection highlight stays the system's: an EDIT has no message for its
/// colours, and painting it ourselves would mean owning the selection drawing
/// this control exists to provide.
HBITMAP g_caret_bitmap = nullptr;

void AccentCaret() {
    if (!g_token_edit) {
        return;
    }
    HDC dc = GetDC(g_token_edit);
    HFONT old = (HFONT) SelectObject(dc, g_edit_font);
    TEXTMETRICW metrics{};
    GetTextMetricsW(dc, &metrics);
    SelectObject(dc, old);
    const int width = (int) std::lround(metric::kCaretW * g_dpi / 96.0f);
    const int height = metrics.tmHeight > 0 ? metrics.tmHeight : 16;
    HBITMAP bitmap = CreateCompatibleBitmap(dc, width, height);
    if (bitmap) {
        HDC mem = CreateCompatibleDC(dc);
        HGDIOBJ previous = SelectObject(mem, bitmap);
        const COLORREF accent = ToColorRef(g_palette.accent);
        const COLORREF ground = ToColorRef(g_palette.surface);
        HBRUSH brush = CreateSolidBrush(accent ^ ground);
        RECT all{0, 0, width, height};
        FillRect(mem, &all, brush);
        DeleteObject(brush);
        SelectObject(mem, previous);
        DeleteDC(mem);
    }
    ReleaseDC(g_token_edit, dc);
    if (!bitmap) {
        return;
    }
    POINT where{};
    GetCaretPos(&where);
    if (CreateCaret(g_token_edit, bitmap, width, height)) {
        SetCaretPos(where.x, where.y);
        ShowCaret(g_token_edit);
        if (g_caret_bitmap) {
            DeleteObject(g_caret_bitmap);
        }
        g_caret_bitmap = bitmap;
    } else {
        DeleteObject(bitmap);
    }
}

/// Cascadia Mono at the design's mono size, in this window's DPI. Recreated
/// when the window moves to a monitor with a different scale, or the token
/// would stay at the old monitor's pixel size inside a field that scaled.
void SetEditFont() {
    if (!g_token_edit) {
        return;
    }
    HFONT font = CreateFontW(
        -(int) std::lround(type::kMono * g_dpi / 96.0f), 0, 0, 0, FW_NORMAL, FALSE,
        FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
        CLEARTYPE_QUALITY, FIXED_PITCH | FF_MODERN, L"Cascadia Mono");
    SendMessageW(g_token_edit, WM_SETFONT, (WPARAM) font, TRUE);
    if (g_edit_font) {
        DeleteObject(g_edit_font);
    }
    g_edit_font = font;
}

// ── Window ───────────────────────────────────────────────────────────────────

/// Only ever the pairing token, which is as good as a password to this PC. So
/// it is marked as a password manager marks one: the host's own sync leaves it
/// here rather than carrying it to the Mac, its clipboard history and the
/// user's other Apple devices, and Windows keeps it out of clipboard history
/// and the cloud clipboard.
///
/// Opened with a few tries, as the clipboard's own code does: whoever has it
/// open now -- a clipboard manager reading the last copy -- lets go within
/// milliseconds, and a Copy that did nothing on the first refusal said nothing
/// either.
bool CopyToClipboard(const std::wstring& text) {
    if (text.empty()) {
        return false;
    }
    bool open = false;
    for (int attempt = 0; attempt < 10 && !(open = OpenClipboard(g_window) != FALSE); ++attempt) {
        Sleep(20);
    }
    if (!open) {
        return false;
    }
    EmptyClipboard();
    bool copied = false;
    const size_t bytes = (text.size() + 1) * sizeof(wchar_t);
    if (HGLOBAL handle = GlobalAlloc(GMEM_MOVEABLE, bytes)) {
        if (void* target = GlobalLock(handle)) {
            memcpy(target, text.c_str(), bytes);
            GlobalUnlock(handle);
            if (SetClipboardData(CF_UNICODETEXT, handle)) {
                MarkClipboardPrivate();
                copied = true;
            } else {
                GlobalFree(handle);
            }
        } else {
            GlobalFree(handle);
        }
    }
    CloseClipboard();
    return copied;
}

/// Copy the pairing token, and say how it went on the Copy button. Returns
/// whether it went.
bool CopyTokenAndSay(const std::wstring& token) {
    const bool copied = CopyToClipboard(token);
    g_token_copy_result = copied ? CopyResult::Copied : CopyResult::Failed;
    // The button goes back to "Copy" when this fires, not at whichever
    // second's repaint comes after.
    SetTimer(g_window, kTimerCopied, copied ? kCopiedShownMs : kCopyFailedShownMs, nullptr);
    InvalidateRect(g_window, nullptr, FALSE);
    return copied;
}

/// The token field's own copy -- Ctrl+C, or Copy on its right-click menu --
/// goes through CopyToClipboard too: the EDIT's put the token on the clipboard
/// unmarked, into clipboard history and the user's other PCs, though the field
/// exists for exactly that keystroke. Nothing can be cut, pasted or deleted.
/// Tab and Escape leave the field as they leave the window.
WNDPROC g_token_edit_proc = nullptr;
void MoveFocus(HWND window, int direction);

LRESULT CALLBACK TokenEditProc(HWND edit, UINT message, WPARAM wparam, LPARAM lparam) {
    switch (message) {
        case WM_COPY: {
            DWORD from = 0, to = 0;
            SendMessageW(edit, EM_GETSEL, (WPARAM) &from, (LPARAM) &to);
            const int length = GetWindowTextLengthW(edit);
            std::wstring text(static_cast<size_t>(length) + 1, L'\0');
            text.resize(static_cast<size_t>(GetWindowTextW(edit, text.data(), length + 1)));
            if (to > from && to <= text.size()) {
                CopyToClipboard(text.substr(from, to - from));
            }
            return 0;
        }
        case WM_CUT:
        case WM_PASTE:
        case WM_CLEAR:
            return 0;
        case WM_KEYDOWN:
            if (wparam == VK_TAB) {
                MoveFocus(GetParent(edit), (GetKeyState(VK_SHIFT) & 0x8000) ? -1 : 1);
                return 0;
            }
            if (wparam == VK_ESCAPE) {
                // As the window's own Escape: only when it goes to the tray.
                if (g_tray_added) {
                    PostMessageW(GetParent(edit), WM_CLOSE, 0, 0);
                }
                return 0;
            }
            break;
        case WM_CHAR:
            // The EDIT beeps at a Tab or Escape it was never going to take.
            if (wparam == L'\t' || wparam == 0x1B) {
                return 0;
            }
            break;
    }
    return CallWindowProcW(g_token_edit_proc, edit, message, wparam, lparam);
}

// ── Long jobs ────────────────────────────────────────────────────────────────
//
// Installing waits on a UAC prompt and then on a second process; setting a
// display up cycles a device and sleeps through it. Neither can run on the UI
// thread — a window that stops answering messages for six seconds is one Windows
// offers to close for you, greyed out and titled "not responding", at exactly
// the moment the user is deciding whether this program is trustworthy.
//
// The worker never touches the state the painter reads. It says what it is doing
// by posting a string, which the UI thread takes ownership of and deletes; that
// is the whole synchronisation, and there is nothing to lock.

/// Post `payload` to the job's window, which takes ownership; when the window
/// has gone -- closed mid-job, as an installer closes it during an update --
/// the post fails and the payload is freed here instead of left behind.
template <typename Payload>
void PostOwned(HWND window, UINT message, WPARAM wparam, Payload* payload) {
    if (!PostMessageW(window, message, wparam, (LPARAM) payload)) {
        delete payload;
    }
}

void PostStep(HWND window, const std::wstring& text) {
    PostOwned(window, WM_SOLSTREAM_JOB_STEP, 0, new std::wstring(text));
}

void PostDone(HWND window, bool ok, const std::wstring& text) {
    PostOwned(window, WM_SOLSTREAM_JOB_DONE, ok ? 1 : 0, new std::wstring(text));
}

void StartInstallJob(HWND window) {
    if (g_job_running) {
        return;
    }
    // Read the ticks here, on the UI thread that owns them, and hand the worker
    // a copy. Reaching back into the controls from the other thread would be a
    // race for no reason.
    InstallOptions options;
    options.desktop_shortcut = CheckedById(kIdCheckDesktop);
    options.start_menu_shortcut = CheckedById(kIdCheckStartMenu);
    options.start_at_logon = CheckedById(kIdCheckLogon);
    // Only offered when the PC has no virtual display; CheckedById answers
    // false for a box that was never put on the screen.
    options.display_driver = FindCheck(kIdCheckDisplay) != nullptr
                          && CheckedById(kIdCheckDisplay);
    g_chosen = options;
    g_display_result.clear();

    g_job_running = true;
    g_phase = Phase::Working;
    g_step = L"Waiting for you to allow this in the Windows prompt…";
    InvalidateRect(window, nullptr, FALSE);

    std::thread([window, options] {
        std::string error;
        std::string display;
        bool ok = false;
        if (IsElevated()) {
            // Already elevated -- setup run as administrator -- so the work
            // happens here, in the order the elevated half does it.
            if (options.display_driver) {
                display = InstallDisplayDriverResult(
                    [window](DriverStep step) {
                        PostMessageW(window, g_progress_message, (WPARAM) step, 0);
                    },
                    window);
                PostMessageW(window, g_progress_message, (WPARAM) DriverStep::Done, 0);
            }
            ok = InstallSelf(options, error);
        } else {
            // The elevated half is this same executable running its install
            // path. It cannot report back through a return value, so it leaves
            // its reason in a file, and posts its progress to this window.
            const std::wstring progress = L" --progress-window "
                + std::to_wstring((unsigned long long) (uintptr_t) window);
            // The prompt answered, the sentence stops saying it is waiting
            // for that: an install with no display to set up posts no step
            // of its own until it has finished. Not the headline's own
            // "Installing SolStream…", which stands right above this.
            const std::wstring first = options.display_driver
                ? L"Getting the virtual display ready…"
                : L"Copying SolStream into Program Files…";
            if (RelaunchElevated(L"--install" + OptionArguments(options) + progress, error,
                                 options.display_driver,
                                 [window, first] { PostStep(window, first); })) {
                ok = ReadInstallResult(error, &display);
            }
        }
        if (!display.empty()) {
            PostOwned(window, WM_SOLSTREAM_JOB_DISPLAY, 0,
                      new std::string(WithHdrLeftOn(display)));
        }
        // On success `error` is InstallSelf's warning, or empty; the summary
        // says the rest.
        PostDone(window, ok, ToWide(error));
    }).detach();
}

void StartUninstallJob(HWND window) {
    if (g_job_running) {
        return;
    }
    g_job_running = true;
    g_phase = Phase::Working;
    g_step = L"Waiting for you to allow this in the Windows prompt…";
    InvalidateRect(window, nullptr, FALSE);

    std::thread([window] {
        std::string error;
        // What of the virtual display stayed on the PC. The window promised
        // to remove it, so when it didn't, that is what the end says.
        std::string left;
        bool ok = false;
        if (IsElevated()) {
            ok = UninstallSelf(error, left);
        } else if (RelaunchElevated(L"--uninstall --now", error, false, [window] {
                       // Not the headline's "Removing SolStream…" a second time.
                       PostStep(window, L"Stopping SolStream and taking its files off "
                                        L"this PC…");
                   })) {
            // Carried as the warning on an uninstall that went through.
            ok = ReadInstallResult(error);
            if (ok) {
                left = error;
            }
        }
        PostDone(window, ok,
                 !ok            ? ToWide(error)
                 : left.empty() ? L"Your pairing token and settings are still here, so "
                                  L"installing SolStream again won't make your Mac pair "
                                  L"twice."
                                : ToWide(left));
    }).detach();
}

bool StreamingNow();

/// Install the display driver and then actually set it up.
///
/// The second half is the part that was missing. Installing the driver on its
/// own leaves a display with the wrong mode list, the wrong scaling and HDR
/// turned on — and that last one is why streamed content used to arrive as a
/// black rectangle with its window chrome drawn correctly around it.
void StartDisplayJob(HWND window) {
    // Not while a Mac is connected, for OfferSetUp's reason. The banner and
    // the tray don't offer it then; this is a Mac that connected since.
    if (g_job_running || StreamingNow()) {
        return;
    }
    // A driver that is already running needs only attaching and scaling, and
    // those need this session rather than administrator rights: no prompt, so
    // a standard account can do it, and the scaling is written for whoever is
    // signed in rather than for the administrator who answered a prompt. The
    // prompt comes after, and only when the driver's settings file still needs
    // writing.
    bool running = false;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        running = g_status.virtual_display;
    }
    g_job_running = true;
    g_host_job = HostJob::Display;
    g_display_result.clear();
    SetNotice(L"Setting the virtual display up…",
              running ? L"Windows may rearrange your windows for a moment."
                      : L"Waiting for you to allow this in the Windows prompt.",
              Mark::NeedsYou, false, true);
    InvalidateRect(window, nullptr, FALSE);

    std::thread([window, running] {
        // Set up in place when the driver runs; otherwise, or when that fails,
        // the same elevated steps as setup's tick box: download, check,
        // install, create the device, set it up.
        std::string error;
        std::string display;
        // Whether the run here got as far as a display, when the rest still
        // needs the rights. Refusing the prompt is still a failure -- the
        // driver's settings are as they were -- but the display it attached
        // is there to capture.
        bool in_place = false;
        // Whether Windows' permission prompt was passed, when it was needed.
        bool asked = true;
        if (running && !IsElevated()) {
            std::string note;
            bool settings_refused = false;
            // A Mac that connects while this runs keeps the size it has.
            const bool configured = ConfigureVirtualDisplay(
                kDefaultCanvasWidth, kDefaultCanvasHeight, kDefaultScalePercent, note,
                error, [] { return !StreamingNow(); }, &settings_refused);
            if (configured && !settings_refused) {
                display = DisplayDriverResult(true, false, false, note, error);
                media::Log("[window] set the display up here: %s", note.c_str());
            } else {
                // What is left needs the rights after all: the driver's
                // settings file wanted writing -- a mode list without the
                // ladder, or HDR on in the driver -- or the driver offers no
                // size SolStream streams, which only writing that file fixes.
                // So the prompt, as for a missing one.
                if (configured) {
                    in_place = true;
                    media::Log("[window] setting the display up here could not write "
                               "the driver's settings: %s", note.c_str());
                } else {
                    media::Log("[window] setting the display up here failed: %s",
                               error.c_str());
                }
                error.clear();
            }
        }
        if (display.empty() && IsElevated()) {
            display = InstallDisplayDriverResult(
                [window](DriverStep step) {
                    PostMessageW(window, g_progress_message, (WPARAM) step, 0);
                },
                window);
        } else if (display.empty()) {
            const std::wstring progress = L"--install-display-driver --progress-window "
                + std::to_wstring((unsigned long long) (uintptr_t) window);
            if (RelaunchElevated(progress, error, true)) {
                ReadInstallResult(error, &display);
            } else {
                asked = false;
                display = "failed " + error;
            }
        }
        const bool ok = display.rfind("ready", 0) == 0;
        // Not once the host is quitting -- an installer asked it to, mid-job:
        // there is nothing left to capture for. Hidden in the tray is not
        // closed, and still chooses.
        if ((ok || in_place) && g_display_ready && !HostWindowClosed()) {
            // This host chose what to capture as it started, when there was
            // no virtual display to choose.
            g_display_ready();
        }
        if (display.empty()) {
            display = "failed " + (error.empty() ? std::string("The setup did not run.") : error);
        }
        display = WithHdrLeftOn(display);
        const DisplayEnd end = DisplayEndOf(display);
        // Ahead of the answer, from the same thread, so it has arrived by the
        // time the answer's headline is chosen from it.
        PostOwned(window, WM_SOLSTREAM_JOB_DISPLAY, 0, new std::string(display));
        PostDone(window, ok,
                 ok ? (end == DisplayEnd::HdrOn ? std::wstring(kHdrLeftOnText)
                       : end == DisplayEnd::Restart
                               ? L"Windows finishes installing it when this PC restarts. "
                                 L"If SolStream still streams your main display after "
                                 L"that, choose Set up."
                               : L"Your Mac gets a screen of its own from the next time it "
                                 L"connects.")
                    : ToWide(SetUpFailureText(display.substr(7), asked)));
    }).detach();
}

// The notification area's, below.
NOTIFYICONDATAW TrayData(HWND window);

// ── Updates ──────────────────────────────────────────────────────────────────
//
// Found by update::StartScheduler's checks (main.cpp starts it), announced
// here, installed only from here: the banner's Install button or the tray's
// "Install update". See docs/updates.md.

bool StreamingNow() {
    // The count as it is, when the host has said how to read it: the status
    // is copied once a second, and a Mac that proved the token inside that
    // second was cut off by the update that read the older copy.
    if (g_live_client_count) {
        return g_live_client_count() > 0;
    }
    std::lock_guard<std::mutex> lock(g_mutex);
    return g_status.connected_clients > 0;
}

/// Download, verify, and start the installer. It asks for elevation, stops
/// this host and starts the new one, so success is the last thing this copy
/// reports.
void StartUpdateJob(HWND window) {
    if (g_job_running || g_update_checking || g_update_installing || !g_update_found
        || StreamingNow()) {
        return;
    }
    const update::Release release = g_update;
    const InstallOptions options = InstalledOptions();
    g_job_running = true;
    g_host_job = HostJob::Update;
    SetNotice(L"Installing SolStream " + ToWide(release.version) + L"…",
              L"Getting the update ready.", Mark::NeedsYou, true);
    InvalidateRect(window, nullptr, FALSE);

    g_update_prepared = false;
    std::thread([window, release, options] {
        std::string error;
        bool prepared = false;
        const bool ok = update::InstallUpdate(
            release, window, options,
            [window](const std::wstring& text) { PostStep(window, text); },
            // Asked again at the last moment: a Mac can connect while a large
            // download runs, and starting the installer then ends its stream.
            [] { return !StreamingNow(); },
            [window](DWORD exit_code) {
                PostMessageW(window, WM_SOLSTREAM_UPDATE_EXITED, exit_code, 0);
            },
            error, &prepared);
        g_update_prepared = prepared;
        // The new copy opens its window to say it is back (main.cpp reads the
        // note InstallUpdate left), so this one closing is not the last word.
        PostDone(window, ok,
                 ok ? L"This window closes while SolStream restarts, and opens again "
                      L"once it's back. Your Mac can connect again then."
                    : ToWide(error));
    }).detach();
}

/// "Check for updates": ask now, and say the answer in the window whatever it
/// is. Automatic checks only ever speak up when they find something.
void StartUpdateCheck(HWND window) {
    if (g_job_running || g_update_checking || g_update_installing) {
        return;
    }
    if (update::CheckNow()) {
        g_update_checking = true;
        SetNotice(L"Checking for updates…",
                  L"Asking GitHub for the newest version of SolStream.", Mark::NeedsYou, true);
    } else {
        // main.cpp starts the checks only for the installed copy, which is the
        // one an update replaces. Not a failure: there is nothing to fix.
        SetNotice(L"This copy of SolStream doesn't update itself.",
                  L"Only the copy installed in Program Files checks for updates.", Mark::None,
                  true);
    }
    InvalidateRect(window, nullptr, FALSE);
}

/// A check's answer, on the UI thread. Takes ownership of `result`.
/// The tooltip and the host window's title, rebuilt from the status and update
/// state as they are now. The status thread rewrites them too, but only when
/// the status changes.
void RefreshTrayTip(HWND window) {
    std::wstring tip;
    std::wstring title;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        tip = TrayTip(g_status, g_update_tip_version, g_update_tip_ready);
        title = HostWindowTitle(g_status, g_update_tip_version, g_update_tip_ready);
    }
    // The host window only; Setup and Uninstall keep their own names. Only
    // when it changed: Narrator says a window's new name.
    if (g_mode == WindowMode::Host) {
        wchar_t current[128] = {0};
        GetWindowTextW(window, current, 128);
        if (title != current) {
            SetWindowTextW(window, title.c_str());
        }
    }
    if (!g_tray_added) {
        return;
    }
    NOTIFYICONDATAW data = TrayData(window);
    data.uFlags = NIF_TIP | NIF_SHOWTIP;
    wcsncpy_s(data.szTip, tip.c_str(), _TRUNCATE);
    Shell_NotifyIconW(NIM_MODIFY, &data);
}

/// The update on offer, for the tooltip, which the status thread reads too.
/// None while it is being installed: it is not on offer then.
void PublishUpdateForTip(HWND window) {
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_update_tip_version = g_update_found && !g_update_installing
                                   ? ToWide(g_update.version)
                                   : std::wstring();
        g_update_tip_ready = g_update_downloaded;
    }
    RefreshTrayTip(window);
}

/// The version the last update notification was about, kept beside the log:
/// each version is announced once, not once a day until it is installed.
std::wstring NotifiedUpdateFile() {
    return LocalDataPath(L"update-notified.txt");
}

bool AlreadyNotified(const std::string& version) {
    const std::wstring path = NotifiedUpdateFile();
    HANDLE file = path.empty() ? INVALID_HANDLE_VALUE
                               : CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr,
                                             OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return false;
    }
    char text[32] = {};
    DWORD read = 0;
    ReadFile(file, text, sizeof(text) - 1, &read, nullptr);
    CloseHandle(file);
    return version == std::string(text, read);
}

void RememberNotified(const std::string& version) {
    const std::wstring path = NotifiedUpdateFile();
    HANDLE file = path.empty() ? INVALID_HANDLE_VALUE
                               : CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr,
                                             CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return;
    }
    DWORD written = 0;
    WriteFile(file, version.data(), (DWORD) version.size(), &written, nullptr);
    CloseHandle(file);
}

/// Whether this copy has put an update notification up: the only one the tray
/// ever shows, so a click on a notification is a click on it.
bool g_update_balloon_said = false;

/// Say a scheduled find once, as a Windows notification: the host lives in the
/// tray, and the tooltip was the only place it was said -- found at a quarter
/// past, and not seen until somebody went looking. Never while a Mac streams,
/// and never twice for one version.
void NotifyUpdate(HWND window, const update::CheckResult& result) {
    if (!g_tray_added || StreamingNow() || AlreadyNotified(result.release.version)) {
        return;
    }
    NOTIFYICONDATAW data = TrayData(window);
    data.uFlags = NIF_INFO;
    data.dwInfoFlags = NIIF_USER;
    const std::wstring title = UpdateNoticeTitle(ToWide(result.release.version), result.downloaded);
    const std::wstring text = UpdateNoticeText(result.downloaded);
    wcsncpy_s(data.szInfoTitle, title.c_str(), _TRUNCATE);
    wcsncpy_s(data.szInfo, text.c_str(), _TRUNCATE);
    if (Shell_NotifyIconW(NIM_MODIFY, &data)) {
        g_update_balloon_said = true;
        RememberNotified(result.release.version);
        media::Log("[update] said %s is %s, in a notification", result.release.version.c_str(),
                   result.downloaded ? "ready to install" : "available");
    }
}

void ApplyUpdateCheck(HWND window, std::unique_ptr<update::CheckResult> result, bool asked) {
    // While an update is being installed, a check's answer must not swap the
    // release out from under it.
    const bool installing =
        (g_job_running && g_host_job == HostJob::Update) || g_update_installing;
    if (!installing) {
        if (result->outcome == update::Outcome::Found) {
            // An asked check does not download; one that finds the version a
            // scheduled check already downloaded leaves it ready.
            g_update_downloaded = update::StaysDownloaded(
                asked, g_update_found && g_update_downloaded, g_update, *result);
            g_update_found = true;
            g_update = result->release;
            if (!asked) {
                NotifyUpdate(window, *result);
            }
        } else if (result->outcome != update::Outcome::Failed) {
            // Withdrawn, or this copy has caught up. A failed check says
            // nothing either way, so it changes nothing.
            g_update_found = false;
            g_update_downloaded = false;
        }
        PublishUpdateForTip(window);
    }
    if (asked && g_update_checking) {
        g_update_checking = false;
        switch (result->outcome) {
            case update::Outcome::Found:
                // The update banner is the answer, so the notice gets out of
                // its way.
                SetNotice(L"", L"", Mark::None, false);
                break;
            case update::Outcome::UpToDate:
            case update::Outcome::NothingVisible:
                SetNotice(L"SolStream is up to date.",
                          L"This is version " + ToWide(result->current)
                              + L", and there's no newer one to install.",
                          Mark::Live, true);
                break;
            case update::Outcome::Failed:
                SetNotice(L"SolStream couldn't check for updates.", ToWide(result->error),
                          Mark::Failed, true);
                break;
        }
    }
    InvalidateRect(window, nullptr, FALSE);
}

/// The installer finished and this copy is still running, so it was not
/// replaced. Its own log says why; the update stays on offer.
void ApplyInstallerExited(HWND window, DWORD exit_code) {
    g_update_installing = false;
    PublishUpdateForTip(window);
    if (exit_code == 0) {
        // It says it installed, yet did not stop this copy: only possible if
        // this copy is not the one in Program Files, which main.cpp does not
        // offer updates to. Said as it is rather than guessed at.
        SetNotice(L"SolStream " + ToWide(g_update.version) + L" is installed.",
                  L"This copy is still running. Quit SolStream from the notification area "
                  L"and open it again to use the new one.",
                  Mark::NeedsYou, true);
    } else {
        const std::string reason = update::TakeLastInstallFailure();
        SetNotice(L"SolStream couldn't install the update.",
                  (reason.empty() ? std::wstring(L"The installer stopped before replacing this "
                                                 L"copy.")
                                  : ToWide(reason))
                      + L" To try again, choose Install update from SolStream's icon by the "
                        L"clock; what happened is in " + InstallLogPath() + L".",
                  Mark::Failed, true);
    }
    InvalidateRect(window, nullptr, FALSE);
}

/// Whether `id` is a button or checkbox drawn on the current screen.
/// The button a KeyPress names.
int KeyPressButton(KeyPress press) {
    switch (press) {
        case KeyPress::CopyToken: return kIdCopyToken;
        case KeyPress::Install: return kIdInstall;
        case KeyPress::Cancel: return kIdCancel;
        case KeyPress::OpenApp: return kIdOpenApp;
        case KeyPress::Close: return kIdClose;
        case KeyPress::Retry: return kIdRetry;
        case KeyPress::None: break;
    }
    return 0;
}

bool IsShownControl(int id) {
    const Button* button = FindButton(id);
    if (button != nullptr) {
        return button->visible;
    }
    const Check* check = FindCheck(id);
    return check != nullptr && check->visible;
}

/// When the banner's button last changed what it does, by dismissing a
/// notice. A second press that close behind -- a double click on OK -- is the
/// first one's, not a request for the job the button now offers.
ULONGLONG g_banner_changed_at = 0;

/// `path` selected in its folder in Explorer, or the folder opened when the
/// file is not there. Through the shell's own call, which opens in the
/// signed-in user's Explorer whatever this window runs as; the folder itself
/// rather than whatever Explorer falls back to for a path it cannot find.
///
/// With `also`, every one of those that is there is selected beside it, in
/// the same folder: a log that rotated has its older half next to it.
void ShowFileInExplorer(HWND window, const std::wstring& path,
                        const std::vector<std::wstring>& also = {}) {
    HRESULT hr = E_FAIL;
    if (GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES) {
        std::vector<PIDLIST_ABSOLUTE> items;
        for (const std::wstring& file : also) {
            if (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES) continue;
            if (PIDLIST_ABSOLUTE item = ILCreateFromPathW(file.c_str())) items.push_back(item);
        }
        if (PIDLIST_ABSOLUTE item = ILCreateFromPathW(path.c_str())) {
            if (items.empty()) {
                hr = SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
            } else {
                // The folder's, and each file's own last part within it.
                items.insert(items.begin(), item);
                const size_t slash = path.find_last_of(L"\\/");
                PIDLIST_ABSOLUTE folder = slash == std::wstring::npos
                    ? nullptr : ILCreateFromPathW(path.substr(0, slash).c_str());
                if (folder) {
                    std::vector<PCUITEMID_CHILD> children;
                    for (PIDLIST_ABSOLUTE each : items) children.push_back(ILFindLastID(each));
                    hr = SHOpenFolderAndSelectItems(folder, (UINT) children.size(),
                                                    children.data(), 0);
                    ILFree(folder);
                }
                items.erase(items.begin());
            }
            ILFree(item);
        }
        for (PIDLIST_ABSOLUTE each : items) ILFree(each);
    }
    if (FAILED(hr)) {
        const size_t slash = path.find_last_of(L"\\/");
        const std::wstring folder = slash == std::wstring::npos ? path : path.substr(0, slash);
        if ((INT_PTR) ShellExecuteW(window, L"open", folder.c_str(), nullptr, nullptr,
                                    SW_SHOWNORMAL) <= 32) {
            media::Log("[window] couldn't show a log (0x%08lX)", hr);
        }
    }
}

void Activate(HWND window, int id) {
    switch (id) {
        case kIdCopyToken: {
            // Read under the lock, copied outside it: the copy may wait on a
            // clipboard another program holds, and the status thread takes
            // this lock too.
            std::wstring token;
            {
                std::lock_guard<std::mutex> lock(g_mutex);
                token = g_status.pairing_token;
            }
            CopyTokenAndSay(token);
            break;
        }
        case kIdBannerFix: {
            // Whatever the banner is offering, asked of the same function that
            // drew it. It doubles as the notice's "OK": while something is
            // being said, the button dismisses it rather than starting a job.
            HostStatus status;
            {
                std::lock_guard<std::mutex> lock(g_mutex);
                status = g_status;
            }
            const BannerAction action = Describe(status).action;
            if (action != BannerAction::Dismiss
                && GetTickCount64() - g_banner_changed_at < 600) {
                break;
            }
            switch (action) {
                case BannerAction::Dismiss:
                    SetNotice(L"", L"", Mark::None, false);
                    g_banner_changed_at = GetTickCount64();
                    InvalidateRect(window, nullptr, FALSE);
                    break;
                case BannerAction::InstallDriver:
                    StartDisplayJob(window);
                    break;
                case BannerAction::InstallUpdate:
                    StartUpdateJob(window);
                    break;
                case BannerAction::OpenAdvice: {
                    const AdvicePlace place = AdvicePlaceFor(status);
                    const INT_PTR opened = (INT_PTR) ShellExecuteW(
                        window, L"open", AdviceTarget(place), nullptr, nullptr, SW_SHOWNORMAL);
                    if (opened <= 32) {
                        media::Log("[window] couldn't open %ls (%lld)", AdviceTarget(place),
                                   (long long) opened);
                    }
                    break;
                }
                case BannerAction::None:
                    break;
            }
            break;
        }

        case kIdInstall:
            StartInstallJob(window);
            break;

        // Again what failed: a removal's Try again removes. It ran the
        // install, on a PC somebody was taking SolStream off.
        case kIdRetry:
            if (g_mode == WindowMode::Uninstall) {
                StartUninstallJob(window);
            } else {
                StartInstallJob(window);
            }
            break;

        case kIdRemove:
            StartUninstallJob(window);
            break;

        case kIdOpenApp: {
            // The install already started the agent through its logon task, so
            // this normally finds a running window and brings it forward; the
            // installed executable's single-instance check does that for us.
            const std::wstring exe = InstalledExe(InstallDirectory());
            ShellExecuteW(nullptr, L"open", exe.c_str(), nullptr, nullptr,
                          SW_SHOWNORMAL);
            PostMessageW(window, WM_CLOSE, 0, 0);
            break;
        }

        case kIdGetMacApp:
            ShellExecuteW(nullptr, L"open", kMacAppUrl, nullptr, nullptr, SW_SHOWNORMAL);
            break;

        case kIdGetTailscale:
            ShellExecuteW(nullptr, L"open", kTailscaleDownloadUrl, nullptr, nullptr,
                          SW_SHOWNORMAL);
            break;

        case kIdCancel:
        case kIdClose:
            PostMessageW(window, WM_CLOSE, 0, 0);
            break;

        case kIdShowLog: {
            // Selected in its folder rather than opened: it is the file to
            // send along with a question, and Explorer shows where it is.
            // Through the shell's own call, which opens in the signed-in
            // user's Explorer whatever this window runs as; and the folder
            // itself when there is no log in it, rather than whatever folder
            // Explorer falls back to for a path it cannot find.
            ShowFileInExplorer(window, InstallLogPath());
            break;
        }

        default:
            if (Check* check = FindCheck(id)) {
                check->checked = !check->checked;
                InvalidateRect(window, nullptr, FALSE);
            }
            break;
    }
}

/// Tab order over the drawn buttons. Hand-rolled because the buttons are, but
/// deliberately the same contract Windows would give: Tab moves, Space and
/// Enter activate, and the ring only appears for keyboard travel.
void MoveFocus(HWND window, int direction) {
    // Reading order, taken from where the controls actually ARE.
    //
    // This used to walk the vectors in the order controls were pushed into
    // them, which is a fact about the code and not about the window. On the
    // uninstall screen that put Cancel before Remove — so the first Tab landed
    // on Cancel, and anyone driving this from the keyboard pressed Space
    // expecting to remove SolStream and closed the window instead. It only
    // worked anywhere else by coincidence.
    struct Stop { int id; float top; float left; };
    std::vector<Stop> stops;
    for (const Check& check : g_checks) {
        if (check.visible) {
            stops.push_back({check.id, check.rect.top, check.rect.left});
        }
    }
    for (const Button& button : g_buttons) {
        if (button.visible) {
            stops.push_back({button.id, button.rect.top, button.rect.left});
        }
    }
    std::sort(stops.begin(), stops.end(), [](const Stop& a, const Stop& b) {
        // A row's worth of tolerance, so two buttons side by side are ordered
        // left to right even when their tops differ by a rounding error.
        if (a.top + 4.0f < b.top) { return true; }
        if (b.top + 4.0f < a.top) { return false; }
        return a.left < b.left;
    });
    std::vector<int> order;
    order.reserve(stops.size());
    for (const Stop& stop : stops) {
        order.push_back(stop.id);
    }
    if (order.empty()) {
        return;
    }
    // Where the focus is NOW, and whether it is anywhere at all. The second
    // half matters: a control can vanish under the focus when the screen
    // changes phase -- press Remove, the job fails, and the Remove button is
    // replaced by Try again and Close. Treating a stale id as "index 0" and
    // advancing from it silently skipped the first button, so the next Tab
    // landed on Close and closing was one keystroke from where retrying should
    // have been.
    size_t index = 0;
    bool focused = false;
    for (size_t i = 0; i < order.size(); ++i) {
        if (order[i] == g_focus) {
            index = i;
            focused = true;
            break;
        }
    }
    if (!focused) {
        index = direction > 0 ? 0 : order.size() - 1;
    } else {
        index = (index + order.size() + (direction > 0 ? 1 : -1)) % order.size();
    }
    g_focus = order[index];
    g_keyboard_nav = true;
    SetFocus(window);
    InvalidateRect(window, nullptr, FALSE);
}

float ToDip(int pixels) { return pixels * 96.0f / g_dpi; }

NOTIFYICONDATAW TrayData(HWND window) {
    NOTIFYICONDATAW data{};
    data.cbSize = sizeof(data);
    data.hWnd = window;
    data.uID = kTrayIconId;
    return data;
}

/// The notification area's icon size: the main display's, at its scale now.
/// GetSystemMetrics alone is fixed at the scale this per-monitor-aware process
/// started with, so a later change of scale never showed in it.
int TrayIconSize(int metric) {
    UINT x = 0, y = 0;
    const HMONITOR primary = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
    if (primary && SUCCEEDED(GetDpiForMonitor(primary, MDT_EFFECTIVE_DPI, &x, &y)) && x != 0) {
        return GetSystemMetricsForDpi(metric, x);
    }
    return GetSystemMetrics(metric);
}

/// The small artboard at the notification area's size now, and whether that
/// was a new load. The one it replaces is given back by the caller, once the
/// notification area has the new one.
struct TrayIconLoad {
    HICON icon = nullptr;
    HICON replaced = nullptr;
};

TrayIconLoad TrayIcon() {
    static HICON tray_icon = nullptr;
    static int tray_icon_size = 0;
    const int size = TrayIconSize(SM_CXSMICON);
    TrayIconLoad load{tray_icon, nullptr};
    if (tray_icon == nullptr || tray_icon_size != size) {
        if (HICON fresh = (HICON) LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(1),
                                             IMAGE_ICON, size, TrayIconSize(SM_CYSMICON), 0)) {
            load.replaced = tray_icon;
            load.icon = fresh;
            tray_icon = fresh;
            tray_icon_size = size;
        }
    }
    return load;
}

/// The icon again at the notification area's size, when that has changed --
/// a new scale on the main display. Only the icon: whether there is one in
/// the tray is not this to decide, and a busy Explorer refusing the change
/// leaves the old icon showing, not the host thinking it has none.
void RefreshTrayIcon(HWND window) {
    if (!g_tray_added) {
        return;
    }
    const TrayIconLoad load = TrayIcon();
    if (load.replaced == nullptr) {
        return;
    }
    NOTIFYICONDATAW data = TrayData(window);
    data.uFlags = NIF_ICON;
    data.hIcon = load.icon;
    Shell_NotifyIconW(NIM_MODIFY, &data);
    // Explorer keeps a copy of what it was given, so the old handle is ours.
    DestroyIcon(load.replaced);
}

void AddTrayIcon(HWND window) {
    NOTIFYICONDATAW data = TrayData(window);
    data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    data.uCallbackMessage = WM_SOLSTREAM_TRAY;
    // The small artboard, loaded at the notification area's own size: the
    // 16px mark is a hand-drawn redraw, not a scale, and asking for exactly
    // that size picks it rather than shrinking the 256. Not LoadIconMetric,
    // which lives only in Common Controls 6 -- a version this executable does
    // not opt into, so importing it stopped the program loading at all.
    // Kept, and loaded again only at a new size: the icon is added again each
    // time Explorer restarts, and a handle per re-add was never given back.
    const TrayIconLoad load = TrayIcon();
    data.hIcon = load.icon;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        wcsncpy_s(data.szTip, TrayTip(g_status, g_update_tip_version, g_update_tip_ready).c_str(),
                  _TRUNCATE);
    }
    g_tray_added = Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
    // Already there -- the taskbar can announce itself again without having
    // lost its icons -- or briefly too busy: updated in place, rather than
    // left marked absent, which turned the window's x into Quit and stopped
    // the tooltip for the rest of the session.
    if (!g_tray_added) {
        g_tray_added = Shell_NotifyIconW(NIM_MODIFY, &data) != FALSE;
    }
    // Explorer copied the new one; the one it replaces is ours to give back.
    if (load.replaced) {
        DestroyIcon(load.replaced);
    }
    if (g_tray_added) {
        data.uVersion = NOTIFYICON_VERSION_4;
        Shell_NotifyIconW(NIM_SETVERSION, &data);
    }
}

void RemoveTrayIcon(HWND window) {
    if (g_tray_added) {
        NOTIFYICONDATAW data = TrayData(window);
        Shell_NotifyIconW(NIM_DELETE, &data);
        g_tray_added = false;
    }
}

/// Bring the window back from the tray, in front. Called on the UI thread, in
/// response to a click on the icon or a second launch -- both of which hand
/// this process the right to take the foreground.
void ShowFromTray(HWND window) {
    // Back on a display that is still there. Hidden, a window is not moved
    // when its display goes -- the virtual one it was dragged onto during a
    // stream, removed since -- and it came back nowhere anybody could see.
    // By its placement, which is its restored position even while minimized:
    // the minimized rectangle is a caption at -32000, and moving that left
    // the restore position on the display that had gone.
    WINDOWPLACEMENT placement{sizeof(placement)};
    // rcNormalPosition is in workspace coordinates: offset by the primary
    // monitor's work area from the screen's. Turned into screen coordinates
    // to ask which monitor it is on, and back to place it.
    RECT primary{};
    SystemParametersInfoW(SPI_GETWORKAREA, 0, &primary, 0);
    if (GetWindowPlacement(window, &placement)) {
        RECT on_screen = placement.rcNormalPosition;
        OffsetRect(&on_screen, primary.left, primary.top);
        // Nor on the virtual display, which no one at this PC can see: Windows
        // puts windows there when a monitor is switched off, and Win+Shift+Arrow
        // does. Unless it is the main one -- then there is no other to go to.
        HMONITOR there = MonitorFromRect(&on_screen, MONITOR_DEFAULTTONULL);
        HMONITOR to = MonitorFromRect(&on_screen, MONITOR_DEFAULTTONEAREST);
        MONITORINFOEXW on{};
        on.cbSize = sizeof(on);
        if (there && GetMonitorInfoW(there, &on) && !(on.dwFlags & MONITORINFOF_PRIMARY)
            && VirtualDisplayDevice() == on.szDevice) {
            there = nullptr;
            to = MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY);
        }
        MONITORINFO info{sizeof(info)};
        if (!there && GetMonitorInfoW(to, &info)) {
            const LONG width = on_screen.right - on_screen.left;
            const LONG height = on_screen.bottom - on_screen.top;
            // Centred as the size it will be there, at that screen's scale.
            UINT x = 0, y = 0;
            const UINT from = GetDpiForWindow(window);
            LONG shown_width = width, shown_height = height;
            if (from != 0 && SUCCEEDED(GetDpiForMonitor(to, MDT_EFFECTIVE_DPI, &x, &y))
                && x != 0) {
                shown_width = MulDiv((int) width, (int) x, (int) from);
                shown_height = MulDiv((int) height, (int) x, (int) from);
            }
            const RECT& work = info.rcWork;
            const LONG left = work.left + (std::max)(0L, (work.right - work.left - shown_width) / 2);
            const LONG top = work.top + (std::max)(0L, (work.bottom - work.top - shown_height) / 2);
            placement.rcNormalPosition = {left - primary.left, top - primary.top,
                                          left - primary.left + width, top - primary.top + height};
            placement.showCmd = IsIconic(window) ? SW_SHOWMINIMIZED : SW_HIDE;
            SetWindowPlacement(window, &placement);
        }
    }
    ShowWindow(window, IsIconic(window) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(window);
}

/// When the pointer's right button last touched the icon: its click is what
/// the menu request that follows it is, and a request with none is the
/// keyboard's.
ULONGLONG g_tray_pointer_at = 0;

void ShowTrayMenu(HWND window, bool from_pointer) {
    HMENU menu = CreatePopupMenu();
    if (!menu) {
        return;
    }
    TrayMenuState state;
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        state.connected = g_status.connected_clients > 0;
        state.no_token = g_status.pairing_token.empty();
        // The download is for a missing driver only, so only that needs a PC
        // SolStream can install it on: one already running is set up in place,
        // ARM or not.
        state.offer_display = (!g_status.virtual_display && !g_status.driver_off
                               && !g_status.driver_failing && !g_status.driver_restart_pending
                               && CanInstallDisplayDriver())
                           || (!g_status.virtual_display && g_status.driver_ours)
                           || (g_status.virtual_display
                               && (g_status.display_detached || g_status.display_off_scale != 0));
    }
    state.busy = g_job_running || g_update_checking || g_update_installing;
    state.job_running = g_job_running;
    state.streaming = StreamingNow();
    state.update_version = g_update_found ? ToWide(g_update.version) : std::wstring();
    for (const TrayItem& item : TrayMenuItems(state)) {
        if (item.id == 0) {
            AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        } else {
            AppendMenuW(menu, MF_STRING | (item.greyed ? MF_GRAYED : 0), item.id,
                        item.caption.c_str());
        }
    }
    SetMenuDefaultItem(menu, kTrayOpen, FALSE);
    POINT at{};
    GetCursorPos(&at);
    // At the pointer when the pointer is what asked. Asked for from the
    // keyboard -- Win+B, then the Menu key or Shift+F10 -- the pointer can be
    // anywhere, another monitor included, so the menu opens at the icon that
    // has the focus instead. Only when both say so: no click came first, and
    // the pointer is not on the icon.
    NOTIFYICONIDENTIFIER icon{};
    icon.cbSize = sizeof(icon);
    icon.hWnd = window;
    icon.uID = kTrayIconId;
    RECT where{};
    if (!from_pointer && SUCCEEDED(Shell_NotifyIconGetRect(&icon, &where))
        && !PtInRect(&where, at)) {
        at.x = (where.left + where.right) / 2;
        at.y = (where.top + where.bottom) / 2;
    }
    // Without taking the foreground first the menu never dismisses when the
    // user clicks elsewhere: the documented quirk of TrackPopupMenu from a
    // notification icon.
    SetForegroundWindow(window);
    const UINT chosen = (UINT) TrackPopupMenuEx(
        menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON
                  | (GetSystemMetrics(SM_MENUDROPALIGNMENT) ? TPM_RIGHTALIGN : TPM_LEFTALIGN),
        at.x, at.y, window, nullptr);
    // What Windows documents for a tray menu: without it the next right-click
    // can open a menu that closes again at once.
    PostMessageW(window, WM_NULL, 0, 0);
    DestroyMenu(menu);
    switch (chosen) {
        case kTrayOpen:
            ShowFromTray(window);
            break;
        case kTrayCopyToken: {
            // Read under the lock, copied outside it: the copy may wait on a
            // clipboard another program holds, and the status thread takes
            // this lock too.
            std::wstring token;
            {
                std::lock_guard<std::mutex> lock(g_mutex);
                token = g_status.pairing_token;
            }
            // Copied from the tray, the window is usually hidden: a failure
            // brings it up, its button saying so, rather than going unseen.
            if (!CopyTokenAndSay(token)) {
                ShowFromTray(window);
            }
            break;
        }
        // Both open the window: it is where the progress and the answer are
        // said. Somebody just chose this from the menu, so the window coming
        // forward is the answer to their click, not an interruption.
        case kTrayInstallUpdate:
            ShowFromTray(window);
            StartUpdateJob(window);
            break;
        case kTrayCheckUpdates:
            ShowFromTray(window);
            StartUpdateCheck(window);
            break;
        case kTrayShowLog:
            // SolStream's own log, the file to send with a question; the
            // window had a way to setup's log only, and this one none.
            // With the older half beside it once it has rotated (main.cpp's
            // Log() moves it aside at 1 MB): what went wrong may be in that.
            ShowFileInExplorer(window, LocalDataPath(L"solstream.log"),
                               {LocalDataPath(L"solstream.log.1")});
            break;
        case kTraySetUpDisplay:
            ShowFromTray(window);
            StartDisplayJob(window);
            break;
        case kTrayQuit:
            // Said in the log: a host that is not there afterwards should be
            // told apart from one that crashed or was ended.
            media::Log("[window] Quit chosen from the tray");
            g_quitting = true;
            PostMessageW(window, WM_CLOSE, 0, 0);
            break;
        default:
            break;
    }
}

LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_COPYDATA) {
        const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
        if (data && data->dwData == kLinkCopyData && data->lpData && data->cbData <= 16384
            && g_link_handler) {
            const std::string url(static_cast<const char*>(data->lpData), data->cbData);
            return g_link_handler(url);
        }
        if (data && data->dwData == kFileCopyData && data->lpData && data->cbData <= 65536
            && data->cbData % sizeof(wchar_t) == 0 && g_file_handler) {
            const std::wstring path(static_cast<const wchar_t*>(data->lpData),
                                    data->cbData / sizeof(wchar_t));
            return g_file_handler(path);
        }
        return 0;
    }
    if (g_shell_hook_message != 0 && message == g_shell_hook_message) {
        // HSHELL_FLASH: a taskbar button is flashing for attention.
        if ((wparam & 0x7FFF) == HSHELL_REDRAW && (wparam & HSHELL_HIGHBIT) != 0
            && g_shell_flash_handler) {
            g_shell_flash_handler(reinterpret_cast<HWND>(lparam));
        }
        return 0;
    }
    if (g_taskbar_created != 0 && message == g_taskbar_created) {
        if (g_mode == WindowMode::Host) {
            g_tray_added = false;
            AddTrayIcon(window);
        }
        return 0;
    }
    if (g_show_request != 0 && message == g_show_request) {
        ShowFromTray(window);
        return 0;
    }
    if (g_quit_request != 0 && message == g_quit_request && g_mode == WindowMode::Host) {
        // An install or an uninstall about to replace this copy, asking it to
        // go the way the tray's Quit does. Stopped by force instead, as it
        // always used to be, it never got to WM_DESTROY: its icon stayed by
        // the clock, dead, beside the new copy's, and a window being streamed
        // kept the style and the placement the stream gave it. Answered at
        // once and done from the queue, so the install is not left waiting
        // inside this call while the session winds down.
        media::Log("[window] setup asked this copy to quit");
        g_quitting = true;
        g_quit_requested = true;
        PostMessageW(window, WM_CLOSE, 0, 0);
        return (LRESULT) kHostQuitting;
    }
    if (g_progress_message != 0 && message == g_progress_message && g_job_running) {
        // The virtual display's progress, from the elevated half. Each step is
        // a wait the person would otherwise sit through wondering, and the
        // second one is a Windows prompt they need to know is coming.
        std::wstring text;
        switch ((DriverStep) wparam) {
            case DriverStep::Downloading:
                text = L"Downloading the Virtual Display Driver…";
                break;
            case DriverStep::Installing:
                text = L"Installing the virtual display. If Windows asks whether to "
                       L"install software from SignPath Foundation, choose Install.";
                break;
            case DriverStep::Starting:
                // Windows has had its say by now, so no prompt is mentioned,
                // and the hint below is not added to a wait that has none.
                text = L"Starting the virtual display…";
                break;
            case DriverStep::Configuring:
                text = L"Setting the virtual display up for your Mac. The screen may "
                       L"blink.";
                break;
            case DriverStep::Done:
                text = L"Copying SolStream into Program Files…";
                break;
            default:
                return 0;
        }
        g_installing_since = (DriverStep) wparam == DriverStep::Installing ? GetTickCount64()
                                                                            : 0;
        g_step = text;
        if (g_mode == WindowMode::Host) {
            g_notice_detail = text;
        }
        InvalidateRect(window, nullptr, FALSE);
        return 0;
    }
    switch (message) {
        case WM_CREATE: {
            g_screen_dpi = GetDpiForWindow(window);
            g_dpi = (float) g_screen_dpi;
            g_buttons.clear();
            g_buttons.push_back({kIdBannerFix, L"", ButtonKind::Primary, false, {}, false});
            g_buttons.push_back({kIdCopyToken, L"Copy", ButtonKind::Secondary, false, {}, false});
            for (int id : {kIdInstall, kIdCancel, kIdOpenApp, kIdClose, kIdRetry,
                           kIdRemove, kIdGetTailscale, kIdGetMacApp, kIdShowLog}) {
                g_buttons.push_back({id, L"", ButtonKind::Secondary, false, {}, false});
            }

            g_checks.clear();
            if (g_mode == WindowMode::Setup) {
                // First, and ticked, when the PC has no virtual display: it is
                // what makes the picture fit the Mac, and the one thing setup
                // can do that a person would otherwise have to go and find.
                // Not offered at all when one is here already.
                g_driver_state = CurrentDriverState();
                g_can_install_driver = CanInstallDisplayDriver();
                ReadDriverLeft();
                if (g_driver_state == DriverState::Missing && g_can_install_driver) {
                    g_checks.push_back({kIdCheckDisplay,
                                        L"Set up a virtual display (recommended)",
                                        L"", true, false, {}});
                }
                // As they are, over a SolStream already here: this is how it
                // is updated by hand, and ticked again they brought back what
                // had been turned off. Otherwise all on. Every one of them is what somebody installing a program
                // expects to get and every one is a tick away from being undone —
                // but they are shown, because a program that puts things on your
                // desktop without mentioning it is a program you resent.
                const InstallOptions ticked =
                    AlreadyInstalled() ? InstalledOptions() : InstallOptions{};
                g_checks.push_back({kIdCheckDesktop, L"Put a shortcut on the desktop",
                                    L"", ticked.desktop_shortcut, false, {}});
                g_checks.push_back({kIdCheckStartMenu, L"Add it to the Start menu",
                                    L"", ticked.start_menu_shortcut, false, {}});
                g_checks.push_back({kIdCheckLogon, L"Start SolStream when I log in",
                                    L"", ticked.start_at_logon, false, {}});
            }
            if (g_mode == WindowMode::Uninstall) {
                g_driver_ours = InstalledDriverHere();
            }

            if (g_mode == WindowMode::Host) {
                // Read-only, not disabled: disabled text cannot be selected, and
                // selecting the token is the entire point of the field.
                g_token_edit = CreateWindowExW(
                    0, L"EDIT", L"",
                    WS_CHILD | ES_AUTOHSCROLL | ES_READONLY,
                    0, 0, 10, 10, window, (HMENU) (INT_PTR) kEditId, nullptr, nullptr);
                // Cascadia Mono, sized in the same DIPs as everything else. A token
                // in the proportional UI font is a token whose characters cannot be
                // told apart when somebody reads it aloud.
                SetEditFont();
                g_token_edit_proc = (WNDPROC) SetWindowLongPtrW(
                    g_token_edit, GWLP_WNDPROC, (LONG_PTR) TokenEditProc);
                NameTokenEdit();
                AddTrayIcon(window);
            }
            AccessAttach(window, g_token_edit, WM_SOLSTREAM_ACCESS);

            // No Mica. Solar's ground is a flat colour by design — the darkest
            // thing on screen, so the streamed application stays the brightest
            // — and Mica tints the title bar with the wallpaper, which is
            // exactly the frame-around-a-panel look the caption colour in
            // ApplyTheme exists to remove. Said explicitly rather than left to
            // the default, which a future Windows may change.
            const int backdrop = DWMSBT_NONE;
            DwmSetWindowAttribute(window, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop,
                                  sizeof(backdrop));
            ApplyTheme(window);
            // Setup redraws for its own animation; the host window only redraws
            // to age its status, and thirty times a second to do that would be a
            // program that shows up in Task Manager for no reason.
            SetTimer(window, kTimerId, g_mode == WindowMode::Host ? 1000 : 33, nullptr);
            return 0;
        }

        case WM_SOLSTREAM_JOB_STEP: {
            std::wstring* text = (std::wstring*) lparam;
            // Setup shows it as the working phase's sentence; the host window
            // has no phases, so it goes under the notice the button raised.
            g_step = *text;
            if (g_mode == WindowMode::Host) {
                g_notice_detail = *text;
            }
            delete text;
            InvalidateRect(window, nullptr, FALSE);
            return 0;
        }

        case WM_SOLSTREAM_JOB_DONE: {
            std::wstring* text = (std::wstring*) lparam;
            const bool ok = wparam != 0;
            g_job_running = false;
            g_installing_since = 0;
            if (g_mode == WindowMode::Host) {
                // The host window has no phases: the answer replaces the
                // question in the same banner the button was in.
                if (g_host_job == HostJob::Update) {
                    // Started: the installer stops this copy next, unless it
                    // fails first -- WM_SOLSTREAM_UPDATE_EXITED. The update
                    // stays found until then, so a failure can offer it again.
                    SetNotice(ok ? L"Installing SolStream " + ToWide(g_update.version) + L"…"
                                 : L"SolStream couldn't install the update.",
                              *text, ok ? Mark::NeedsYou : Mark::Failed, true);
                    g_update_installing = ok;
                    // Stopped short -- the permission prompt closed, a Mac
                    // connected -- with the installer kept: ready to install.
                    if (g_update_prepared) {
                        g_update_downloaded = true;
                    }
                    PublishUpdateForTip(window);
                    if (ok && g_update_exit_early) {
                        // The installer's end overtook this message.
                        g_update_exit_early = false;
                        ApplyInstallerExited(window, g_update_exit_code);
                    }
                } else if (ok && DisplayEndOf(g_display_result) == DisplayEnd::HdrOn) {
                    SetNotice(L"Turn HDR off on the virtual display.", *text,
                              Mark::NeedsYou, false, true);
                } else if (ok && DisplayEndOf(g_display_result) == DisplayEnd::Restart) {
                    // Not called ready: until the restart the display may
                    // not have started at all.
                    SetNotice(L"Restart this PC to finish setting up the virtual display.",
                              *text, Mark::NeedsYou, false, true);
                } else {
                    SetNotice(ok ? L"The virtual display is ready."
                                 : L"SolStream couldn't set the virtual display up.",
                              *text, ok ? Mark::Live : Mark::Failed, false, true);
                }
                g_host_job = HostJob::None;
            } else {
                g_phase = ok ? Phase::Done : Phase::Failed;
                g_outcome = *text;
                // As the failure left it, so the summary offers only what the
                // host window will: a device that was made and didn't start is
                // not one Set up is offered for.
                if (g_display_result.rfind("failed", 0) == 0) {
                    g_driver_state = CurrentDriverState();
                    ReadDriverLeft();
                }
            }
            delete text;
            InvalidateRect(window, nullptr, FALSE);
            return 0;
        }

        case WM_SOLSTREAM_JOB_DISPLAY: {
            std::string* text = (std::string*) lparam;
            g_display_result = *text;
            delete text;
            return 0;
        }

        case WM_SOLSTREAM_STATUS:
            RefreshTrayTip(window);
            return 0;

        case WM_GETOBJECT:
            // Only the low half: a 32-bit client's number arrives unsigned.
            if ((LONG) (DWORD) lparam == OBJID_CLIENT) {
                if (const LRESULT reply = AccessObject(wparam)) {
                    return reply;
                }
            }
            break;

        case WM_SOLSTREAM_ACCESS: {
            // A screen reader's press or focus: the key's own guards, a
            // control still on show in a window somebody can see, and then
            // the key's own way.
            const int id = ControlOf((long) lparam);
            if (!IsWindowVisible(window) || (id == 0 && lparam != kAccessWindow)
                || (id != 0 && !IsShownControl(id))) {
                return 0;
            }
            if ((AccessAsk) wparam == AccessAsk::Focus) {
                if (id != 0) {
                    g_focus = id;
                    g_keyboard_nav = true;
                }
                SetFocus(window);
                InvalidateRect(window, nullptr, FALSE);
            } else if ((AccessAsk) wparam == AccessAsk::Press && id != 0) {
                Activate(window, id);
            }
            return 0;
        }

        case WM_SETFOCUS:
            g_focus_came = true;
            InvalidateRect(window, nullptr, FALSE);
            break;

        case WM_SOLSTREAM_UPDATE:
            ApplyUpdateCheck(window,
                             std::unique_ptr<update::CheckResult>(
                                 reinterpret_cast<update::CheckResult*>(lparam)),
                             wparam != 0);
            return 0;

        case WM_SOLSTREAM_UPDATE_EXITED:
            // Posted from a different thread than the job's own answer, so it
            // can arrive first: kept until that answer has said "Installing".
            if (g_job_running && g_host_job == HostJob::Update) {
                g_update_exit_early = true;
                g_update_exit_code = (DWORD) wparam;
                return 0;
            }
            ApplyInstallerExited(window, (DWORD) wparam);
            return 0;

        case WM_MOUSEMOVE: {
            const float x = ToDip(GET_X_LPARAM(lparam));
            const float y = ToDip(GET_Y_LPARAM(lparam));
            int hot = 0;
            for (const Button& button : g_buttons) {
                if (HitButton(button, x, y)) {
                    hot = button.id;
                    break;
                }
            }
            if (hot == 0) {
                for (const Check& check : g_checks) {
                    if (HitCheck(check, x, y)) {
                        hot = check.id;
                        break;
                    }
                }
            }
            if (hot != g_hot) {
                g_hot = hot;
                InvalidateRect(window, nullptr, FALSE);
                TRACKMOUSEEVENT track{sizeof(track), TME_LEAVE, window, 0};
                TrackMouseEvent(&track);
            }
            return 0;
        }

        case WM_MOUSELEAVE:
            g_hot = 0;
            InvalidateRect(window, nullptr, FALSE);
            return 0;

        case WM_LBUTTONDOWN: {
            const float x = ToDip(GET_X_LPARAM(lparam));
            const float y = ToDip(GET_Y_LPARAM(lparam));
            g_pressed = 0;
            for (const Button& button : g_buttons) {
                if (HitButton(button, x, y)) {
                    g_pressed = button.id;
                    g_focus = button.id;
                    g_keyboard_nav = false;  // a click must not leave a ring
                    break;
                }
            }
            if (g_pressed == 0) {
                for (const Check& check : g_checks) {
                    if (HitCheck(check, x, y)) {
                        g_pressed = check.id;
                        g_focus = check.id;
                        g_keyboard_nav = false;
                        break;
                    }
                }
            }
            SetFocus(window);
            SetCapture(window);
            InvalidateRect(window, nullptr, FALSE);
            return 0;
        }

        case WM_LBUTTONUP: {
            const int pressed = g_pressed;
            g_pressed = 0;
            ReleaseCapture();
            const float x = ToDip(GET_X_LPARAM(lparam));
            const float y = ToDip(GET_Y_LPARAM(lparam));
            if (pressed != 0) {
                if (const Button* button = FindButton(pressed)) {
                    if (HitButton(*button, x, y)) {
                        Activate(window, pressed);
                    }
                } else if (const Check* check = FindCheck(pressed)) {
                    if (HitCheck(*check, x, y)) {
                        Activate(window, pressed);
                    }
                }
            }
            InvalidateRect(window, nullptr, FALSE);
            return 0;
        }

        case WM_KEYDOWN: {
            // Escape puts the host window away, as the close box does -- only
            // when there is a tray icon to put it in. Without one, closing
            // ends the host and any stream with it, and one stray key -- one
            // the Mac sent, with this window in front on the streamed desktop
            // -- must not do that.
            if (wparam == VK_ESCAPE && g_mode == WindowMode::Host) {
                if (g_tray_added) {
                    PostMessageW(window, WM_CLOSE, 0, 0);
                }
                return 0;
            }
            if (wparam == VK_TAB) {
                MoveFocus(window, (GetKeyState(VK_SHIFT) & 0x8000) ? -1 : 1);
                return 0;
            }
            // Only a control still on show, and only a fresh press: the focus
            // outlives a control the next screen hid -- Enter on Done ran the
            // install again -- and a held key's repeats would go on to press
            // whatever took its place.
            //
            // Enter presses the focused control only when the keyboard put the
            // focus there, where its ring shows it: a click leaves the focus on
            // what was clicked, unmarked, and Enter after it pressed that rather
            // than the button drawn as the screen's own.
            const bool focused = g_focus != 0 && IsShownControl(g_focus);
            if ((wparam == VK_SPACE || (wparam == VK_RETURN && g_keyboard_nav)) && focused
                && (lparam & (1 << 30)) == 0) {
                Activate(window, g_focus);
                return 0;
            }
            // Otherwise Enter, Escape and Ctrl+C press the button window_keys.h
            // names -- one on show, and on a fresh press only. Ctrl+C without
            // Alt: AltGr is Ctrl+Alt, and AltGr+C types a letter on some
            // layouts, which must not put the token on the clipboard.
            {
                const bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                const bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
                Key key;
                bool known = true;
                if (wparam == VK_RETURN && !ctrl && !alt) {
                    key = Key::Enter;
                } else if (wparam == VK_ESCAPE) {
                    key = Key::Escape;
                } else if (wparam == 'C' && ctrl && !alt) {
                    key = Key::CtrlC;
                } else {
                    known = false;
                    key = Key::Enter;
                }
                const int id = known ? KeyPressButton(KeyTarget(g_mode, g_phase, key)) : 0;
                if (id != 0 && (lparam & (1 << 30)) == 0 && IsShownControl(id)) {
                    Activate(window, id);
                    return 0;
                }
            }
            break;
        }

        case WM_GETDLGCODE:
            // Tab and Enter belong to this window, not to a dialog manager.
            return DLGC_WANTALLKEYS;

        // WM_CTLCOLORSTATIC as well, and it is the one that matters: a READ-ONLY
        // edit is coloured through the STATIC message, not the EDIT one. Handling
        // only WM_CTLCOLOREDIT leaves the field stock white on a near-black
        // window — which is exactly what it did.
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLOREDIT: {
            // The field's ground and ink come from the drawn surface around it,
            // so the EDIT never looks like a system control that wandered in.
            auto dc = (HDC) wparam;
            const COLORREF bg = ToColorRef(g_palette.surface);
            const COLORREF fg = ToColorRef(g_palette.text);
            static HBRUSH brush = nullptr;
            if (brush) { DeleteObject(brush); }
            brush = CreateSolidBrush(bg);
            SetBkColor(dc, bg);
            SetTextColor(dc, fg);
            return (LRESULT) brush;
        }

        case WM_COMMAND:
            // The field's border is drawn by this window and becomes the accent
            // ring while the EDIT has focus, so it has to be told the moment
            // focus arrives or leaves — not on the next once-a-second tick.
            if (LOWORD(wparam) == kEditId
                && (HIWORD(wparam) == EN_SETFOCUS || HIWORD(wparam) == EN_KILLFOCUS)) {
                if (HIWORD(wparam) == EN_SETFOCUS) {
                    AccentCaret();
                }
                InvalidateRect(window, nullptr, FALSE);
                return 0;
            }
            break;

        case WM_SETTINGCHANGE:
            // A contrast theme turned on or off is said as SPI_SETHIGHCONTRAST.
            if ((lparam && wcscmp((const wchar_t*) lparam, L"ImmersiveColorSet") == 0)
                || wparam == SPI_SETHIGHCONTRAST) {
                ApplyTheme(window);
            }
            if (g_mode == WindowMode::Host) {
                RefreshTrayIcon(window);
            }
            return 0;

        case WM_SYSCOLORCHANGE:
            // One contrast theme for another: the same switch, other colours.
            if (HighContrast()) {
                ApplyTheme(window);
            }
            return 0;

        case WM_DISPLAYCHANGE:
            // A display's scale changed, or the main display did: the tray
            // icon at the size the notification area now draws.
            if (g_mode == WindowMode::Host) {
                RefreshTrayIcon(window);
            }
            if (g_displays_changed) {
                g_displays_changed();
            }
            break;

        case WM_DPICHANGED: {
            // Fitted to the new screen by the next paint, if it has to be.
            g_screen_dpi = HIWORD(wparam);
            DrawAt(window, (float) g_screen_dpi);
            const RECT* suggested = (const RECT*) lparam;
            SetWindowPos(window, nullptr, suggested->left, suggested->top,
                         suggested->right - suggested->left,
                         suggested->bottom - suggested->top,
                         SWP_NOZORDER | SWP_NOACTIVATE);
            InvalidateRect(window, nullptr, FALSE);
            return 0;
        }

        case WM_SIZE:
            if (g_target) {
                g_target->Resize(D2D1::SizeU(LOWORD(lparam), HIWORD(lparam)));
            }
            return 0;

        case WM_TIMER:
            if (wparam == kTimerCopied) {
                KillTimer(window, kTimerCopied);
                g_token_copy_result = CopyResult::None;
            } else if (g_mode != WindowMode::Host && g_phase != Phase::Working) {
                // Only the working bar moves. The rest is as good once a
                // second, for a Tailscale installed since: thirty times, setup
                // left open on its last screen kept a processor busy.
                static ULONGLONG painted = 0;
                const ULONGLONG now = GetTickCount64();
                if (now - painted < 1000) {
                    return 0;
                }
                painted = now;
            }
            InvalidateRect(window, nullptr, FALSE);
            return 0;

        case WM_ERASEBKGND:
            return 1;  // the render target covers the whole client area

        case WM_PAINT: {
            PAINTSTRUCT paint{};
            BeginPaint(window, &paint);
            if (g_mode == WindowMode::Host) {
                LayoutAndPaint(window);
            } else {
                LayoutAndPaintSetup(window);
            }
            EndPaint(window, &paint);
            PublishAccess();
            return 0;
        }

        case WM_SOLSTREAM_TRAY:
            // NOTIFYICON_VERSION_4: the event is in the low word of lparam.
            switch (LOWORD(lparam)) {
                case NIN_SELECT:
                case NIN_KEYSELECT:
                    ShowFromTray(window);
                    break;
                case NIN_BALLOONUSERCLICK:
                    // "Click here to install it": the window, with the update
                    // banner, and the install under way behind the prompt --
                    // also from the notification centre, long after the
                    // pop-up went, as long as the update is still on offer.
                    // StartUpdateJob refuses while a Mac streams or anything
                    // else is under way.
                    if (g_update_balloon_said && g_update_found) {
                        ShowFromTray(window);
                        StartUpdateJob(window);
                    }
                    break;
                case WM_RBUTTONDOWN:
                case WM_RBUTTONUP:
                    g_tray_pointer_at = GetTickCount64();
                    break;
                case WM_CONTEXTMENU:
                    ShowTrayMenu(window, g_tray_pointer_at != 0
                                             && GetTickCount64() - g_tray_pointer_at < 2000);
                    break;
                default:
                    break;
            }
            return 0;

        case WM_CLOSE:
            // The host goes back to the tray: closing the window is putting it
            // away, not turning SolStream off, and a Mac that was about to
            // connect should still find it. Quit in the tray menu is the way
            // to end it.
            if (g_mode == WindowMode::Host && !g_quitting && g_tray_added) {
                ShowWindow(window, SW_HIDE);
                return 0;
            }
            // Not in the middle of writing to Program Files. The work happens in
            // another process and would carry on regardless, so closing here
            // would not stop it — it would only take away the one thing that
            // could tell the user how it went. Nor is the refusal remembered:
            // left set, it would turn the next close with the window's × --
            // which only ever hides it -- into quitting.
            if (g_job_running && !g_quit_requested) {
                g_quitting = false;
                return 0;
            }
            // Closing ends the session deliberately. A host that goes on
            // streaming after its window is gone is one nobody can find again
            // to turn off.
            {
                std::lock_guard<std::mutex> lock(g_mutex);
                g_closed = true;
            }
            DestroyWindow(window);
            return 0;

        case WM_ENDSESSION:
            // Signing out, restarting or shutting down: Windows ends this
            // process once this returns, without WM_DESTROY. The log is the
            // only place that can say so -- otherwise a host that vanished
            // at sign-out looks like one that crashed.
            if (wparam) {
                // Said first: the giving back below can take a while, and
                // Windows may end the process before it is done.
                const char* why = (lparam & ENDSESSION_CLOSEAPP) ? "an installer closed it"
                                : (lparam & ENDSESSION_LOGOFF)   ? "sign-out"
                                                                 : "restart or shut down";
                media::Log("[window] Windows is ending this program (%s)", why);
                // Ending by request: a crash on the way out is not restarted.
                DisableCrashRestart();
            }
            if (wparam && g_end_session_handler) {
                // Give back what the session holds -- the windows it locked,
                // the capture -- before Windows ends the process. Quit does
                // this on its way out; ending the session never gets there.
                g_end_session_handler();
            }
            if (wparam && (lparam & ENDSESSION_CLOSEAPP) && g_mode == WindowMode::Host
                && !g_job_running) {
                // An installer waits for this process to be gone, and Windows
                // does not end it as it does at sign-out. Left running, the
                // host had given everything up and was in the installer's way
                // all the same. Started again afterwards: see
                // RegisterApplicationRestart in main.cpp.
                g_quitting = true;
                {
                    std::lock_guard<std::mutex> lock(g_mutex);
                    g_closed = true;
                }
                DestroyWindow(window);
            }
            return 0;

        case WM_DESTROY:
            if (g_shell_hook_message != 0) {
                DeregisterShellHookWindow(window);
                g_shell_hook_message = 0;
            }
            RemoveTrayIcon(window);
            // Children are still alive in the parent's WM_DESTROY.
            AccessRetire();
            UnnameTokenEdit();
            DiscardTarget();
            PostQuitMessage(0);
            return 0;

        default:
            break;
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

}  // namespace

bool ShowHostWindow(WindowMode mode, bool start_hidden) {
    g_mode = mode;
    g_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
    g_show_request = RegisterWindowMessageW(L"SolStream.ShowHostWindow");
    // Not added to the message filter, unlike the progress message below: the
    // installer that sends it is elevated, which UIPI lets through, and nothing
    // less privileged than this process has any business ending it.
    g_quit_request = RegisterWindowMessageW(kQuitHostMessage);
    // Not added to the message filter: the elevated half that sends it is
    // more privileged, and UIPI always lets a message go downwards. Adding it
    // only let processes LESS privileged than this one write the notice.
    g_progress_message = RegisterWindowMessageW(kSetupProgressMessage);
    if (!CreateDeviceIndependentResources()) {
        return false;
    }

    const wchar_t* class_name =
        mode == WindowMode::Host ? kClassName : kSetupClassName;
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = WindowProc;
    wc.hInstance = GetModuleHandleW(nullptr);
    wc.lpszClassName = class_name;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    // The title bar and Alt-Tab take the CLASS's icon, not the executable's.
    // Leaving these null does not fall back to the .ico in the binary — it falls
    // back to Windows' generic application icon, so the taskbar showed
    // SolStream's mark while the title bar two inches above it showed a green
    // square. Resource 1 is the icon group; see resources.rc.in.
    wc.hIcon = (HICON) LoadImageW(wc.hInstance, MAKEINTRESOURCEW(1), IMAGE_ICON,
                                  GetSystemMetrics(SM_CXICON),
                                  GetSystemMetrics(SM_CYICON), 0);
    wc.hIconSm = (HICON) LoadImageW(wc.hInstance, MAKEINTRESOURCEW(1), IMAGE_ICON,
                                    GetSystemMetrics(SM_CXSMICON),
                                    GetSystemMetrics(SM_CYSMICON), 0);
    if (!RegisterClassExW(&wc)) {
        return false;
    }

    const UINT dpi = GetDpiForSystem();
    const int width = MulDiv((int) metric::kWindowW, dpi, 96);
    // A first guess only: the layout pass below measures the real height
    // before anything is on screen.
    const int height = MulDiv((int) metric::kWindowH, dpi, 96);
    RECT wanted{0, 0, width, height};
    AdjustWindowRectExForDpi(&wanted, WS_OVERLAPPEDWINDOW & ~WS_THICKFRAME, FALSE,
                             0, dpi);
    const wchar_t* title = mode == WindowMode::Host      ? L"SolStream"
                         : mode == WindowMode::Uninstall ? L"Remove SolStream"
                                                         : L"SolStream Setup";
    g_window_com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    g_window = CreateWindowExW(
        0, class_name, title,
        // Not resizable: every part of this is a fixed-height card, and a
        // window draggable to a shape none of its content fits is worse than
        // one that cannot be dragged at all.
        //
        // WS_CLIPCHILDREN, or the token field flickers once a second forever.
        // Everything here is drawn with Direct2D except that one real EDIT, and
        // without this the D2D paint covers the whole client area — including
        // the rectangle the EDIT occupies — and the EDIT then repaints itself on
        // top. Two paints of the same pixels on every timer tick is exactly what
        // flicker is. Clipping the child out of the parent's paint means the
        // token is drawn once, by the control that owns it.
        (WS_OVERLAPPEDWINDOW & ~WS_THICKFRAME & ~WS_MAXIMIZEBOX) | WS_CLIPCHILDREN,
        CW_USEDEFAULT, CW_USEDEFAULT,
        wanted.right - wanted.left, wanted.bottom - wanted.top,
        nullptr, nullptr, wc.hInstance, nullptr);
    if (!g_window) {
        ReleaseWindowCom();
        return false;
    }
    // Let through from programs with fewer rights. A host started as
    // administrator -- setup run that way, then "Open SolStream" -- otherwise
    // never hears that Explorer restarted, and loses its tray icon, nor a
    // second launch asking it to come forward.
    ChangeWindowMessageFilterEx(g_window, g_taskbar_created, MSGFLT_ALLOW, nullptr);
    ChangeWindowMessageFilterEx(g_window, g_show_request, MSGFLT_ALLOW, nullptr);
    // Told of taskbar flashes, for a streamed app's Mac window to bounce in
    // the Dock. Only the host's window: setup has nothing streaming.
    if (mode == WindowMode::Host) {
        g_shell_hook_message = RegisterWindowMessageW(L"SHELLHOOK");
        if (g_shell_hook_message != 0 && !RegisterShellHookWindow(g_window)) {
            g_shell_hook_message = 0;
        }
    }
    // Lay out once while the window is still hidden, so it is shown already at
    // the height of what it says rather than at a guess that then snaps. The
    // creating thread's DPI may not be the monitor's; WM_CREATE read the real
    // one, and this pass measures with it.
    if (mode == WindowMode::Host) {
        LayoutAndPaint(g_window);
    } else {
        LayoutAndPaintSetup(g_window);
    }
    if (mode != WindowMode::Host) {
        // Centred and in front. Setup is the only thing this process is doing,
        // and a setup window that opens behind the browser the download came
        // from is one the user concludes did nothing.
        RECT frame{};
        GetWindowRect(g_window, &frame);
        // Beside the taskbar, not under it: a tall one reached behind.
        RECT work{0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)};
        SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
        SetWindowPos(g_window, nullptr,
                     work.left + (work.right - work.left - (frame.right - frame.left)) / 2,
                     work.top + (std::max)(0L, (work.bottom - work.top
                                                - (frame.bottom - frame.top)) / 2), 0, 0,
                     SWP_NOSIZE | SWP_NOZORDER);
    }
    // At logon the host starts in the tray and shows nothing: a program that
    // opens a window on every login is a program that interrupts every login.
    // Only if the tray icon could not be added -- no Explorer, a stripped-down
    // shell -- is the window shown anyway, or there would be no way to reach it.
    if (mode == WindowMode::Host && start_hidden && g_tray_added) {
        return true;
    }
    ShowWindow(g_window, SW_SHOW);
    UpdateWindow(g_window);
    if (mode != WindowMode::Host) {
        SetForegroundWindow(g_window);
    }
    return true;
}

static bool SameStatus(const HostStatus& a, const HostStatus& b) {
    return a.computer_name == b.computer_name && a.address == b.address
        && a.pairing_token == b.pairing_token && a.agent_listening == b.agent_listening
        && a.streaming_ready == b.streaming_ready && a.virtual_display == b.virtual_display
        && a.streaming_detail == b.streaming_detail && a.streaming_why == b.streaming_why
        && a.display_detail == b.display_detail
        && a.connected_clients == b.connected_clients
        && a.tailscale_address == b.tailscale_address && a.driver_off == b.driver_off
        && a.driver_failing == b.driver_failing && a.driver_ours == b.driver_ours
        && a.driver_restart_pending == b.driver_restart_pending
        && a.display_detached == b.display_detached
        && a.display_off_scale == b.display_off_scale
        && a.windows_too_old == b.windows_too_old;
}

void UpdateHostStatus(const HostStatus& status) {
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        // The agent reports once a second and almost nothing changes between
        // reports, so an unchanged one costs nothing: no tray update through
        // Explorer and no repaint.
        static bool first = true;
        if (!first && SameStatus(g_status, status)) {
            return;
        }
        first = false;
        g_status = status;
    }
    if (g_window) {
        // The title and the tooltip, on the UI thread: see WM_SOLSTREAM_STATUS.
        PostMessageW(g_window, WM_SOLSTREAM_STATUS, 0, 0);
        // Only when it has actually changed, which is almost never. SetWindowText
        // on an EDIT clears the selection and puts the caret back at nought, so
        // writing the same token over the top of itself on every status update
        // means the field cannot be selected at all: the highlight vanishes the
        // instant anything on the host changes. Selecting the token is the whole
        // reason it is a real control rather than drawn text.
        if (g_token_edit) {
            wchar_t current[128] = {0};
            GetWindowTextW(g_token_edit, current, 128);
            if (status.pairing_token != current) {
                SetWindowTextW(g_token_edit, status.pairing_token.c_str());
            }
        }
        InvalidateRect(g_window, nullptr, FALSE);
    }
}

void UpdateCheckFinished(const update::CheckResult& result, bool asked) {
    // To the UI thread, which owns everything an announcement touches. The
    // copy belongs to the message; if it cannot be posted, it is freed here.
    if (!g_window) {
        return;
    }
    auto* copy = new update::CheckResult(result);
    if (!PostMessageW(g_window, WM_SOLSTREAM_UPDATE, asked ? 1 : 0, (LPARAM) copy)) {
        delete copy;
    }
}

void SetDisplayReadyHandler(std::function<void()> handler) {
    g_display_ready = std::move(handler);
}

void SetDisplaysChangedHandler(std::function<void()> handler) {
    g_displays_changed = std::move(handler);
}

void SayInstallOutcome(bool installed, const std::string& version, const std::string& reason) {
    if (installed) {
        SetNotice(L"Updated to SolStream " + ToWide(version) + L".",
                  L"Your Mac can connect again.", Mark::Live, true);
    } else {
        // The installer's own reason, when it gave one: the copy that started
        // it was stopped by it, and only this one is left to say why.
        SetNotice(L"The update to SolStream " + ToWide(version) + L" didn't finish.",
                  reason.empty()
                      ? L"This PC is still running SolStream " + std::wstring(kVersion)
                            + L". SolStream offers the update again when it next checks; what "
                              L"happened is in " + InstallLogPath() + L"."
                      : ToWide(reason) + L" SolStream offers the update again when it next "
                                         L"checks; what happened is in " + InstallLogPath()
                            + L".",
                  Mark::Failed, true);
    }
}

int RunHostWindowLoop() {
    MSG message{};
    while (GetMessageW(&message, nullptr, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    ReleaseWindowCom();
    return (int) message.wParam;
}

bool HostWindowClosed() {
    std::lock_guard<std::mutex> lock(g_mutex);
    return g_closed;
}

void SetShellFlashHandler(void (*handler)(HWND window)) {
    g_shell_flash_handler = handler;
}

void SetLiveClientCount(int (*count)()) {
    g_live_client_count = count;
}

void SetEndSessionHandler(void (*handler)()) {
    g_end_session_handler = handler;
}

void SetLinkHandler(int (*handler)(const std::string& url)) {
    g_link_handler = handler;
}

int SendLinkToRunningHost(const std::string& url) {
    HWND host = FindWindowW(kClassName, nullptr);
    if (!host) {
        return 0;
    }
    COPYDATASTRUCT data{};
    data.dwData = kLinkCopyData;
    data.cbData = static_cast<DWORD>(url.size());
    data.lpData = const_cast<char*>(url.data());
    DWORD_PTR answer = 0;
    // Bounded: a host that has stopped answering must not hold the click.
    if (!SendMessageTimeoutW(host, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&data),
                             SMTO_ABORTIFHUNG | SMTO_BLOCK, 3000, &answer)) {
        return 0;
    }
    return answer == 1 || answer == 2 ? static_cast<int>(answer) : 0;
}

void SetFileHandler(int (*handler)(const std::wstring& path)) {
    g_file_handler = handler;
}

int SendFileToRunningHost(const std::wstring& path) {
    HWND host = FindWindowW(kClassName, nullptr);
    if (!host) {
        return -1;
    }
    COPYDATASTRUCT data{};
    data.dwData = kFileCopyData;
    data.cbData = static_cast<DWORD>(path.size() * sizeof(wchar_t));
    data.lpData = const_cast<wchar_t*>(path.data());
    DWORD_PTR answer = 0;
    if (!SendMessageTimeoutW(host, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&data),
                             SMTO_ABORTIFHUNG | SMTO_BLOCK, 3000, &answer)) {
        return -2;
    }
    return static_cast<int>(answer);
}

bool FocusExistingHostWindow() {
    HWND existing = FindWindowW(kClassName, nullptr);
    if (!existing || existing == g_window) {
        return false;
    }
    // The window may be hidden in the tray, which ShowWindow from another
    // process can un-hide but not bring forward. So ask the owner to show
    // itself, and hand it the foreground right this process holds -- a
    // shortcut press does hold it, the shell gives it over for exactly this.
    DWORD owner = 0;
    GetWindowThreadProcessId(existing, &owner);
    if (owner) {
        AllowSetForegroundWindow(owner);
    }
    return PostMessageW(existing, RegisterWindowMessageW(L"SolStream.ShowHostWindow"), 0, 0)
        != FALSE;
}

}  // namespace solstream
