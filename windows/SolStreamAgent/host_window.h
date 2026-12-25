// host_window.h — the one thing the user opens on the Windows PC.
//
// Everything this program does was previously reachable only from a command
// line: print the token, check which display is
// virtual, find out why a Mac cannot connect. That is a reasonable interface for
// the person who wrote it and no interface at all for anybody else.
//
// The window answers the four questions somebody actually has, in the order they
// have them: is this PC ready, what do I type on the Mac, is the display driver
// there, and — when a Mac is asking to pair — what is the code.

#pragma once

#include <windows.h>

#include <functional>
#include <string>

namespace solstream::update {
struct CheckResult;
}  // namespace solstream::update

namespace solstream {

/// What the window shows. Filled in by the agent and read by the UI thread.
struct HostStatus {
    std::wstring computer_name;
    std::wstring address;          ///< Where the Mac should look, or empty.
    std::wstring pairing_token;
    bool agent_listening = false;
    bool streaming_ready = false;
    bool virtual_display = false;
    std::wstring streaming_detail;
    /// Why streaming cannot work here, when streaming_ready is false: the
    /// banner's second line, under streaming_detail.
    std::wstring streaming_why;
    std::wstring display_detail;
    int connected_clients = 0;
    /// The Virtual Display Driver is here but switched off in Device Manager:
    /// the user's own, which the window points at rather than offering to
    /// install.
    bool driver_off = false;
    /// The Virtual Display Driver is here and switched on, and it didn't start:
    /// the window says a restart may start it and Device Manager says why, and
    /// offers nothing to install over it.
    bool driver_failing = false;
    /// With either of those: the device is the one SolStream made, so the
    /// window offers Set up, which turns it on or restarts it.
    bool driver_ours = false;
    /// The Virtual Display Driver is installed and Windows starts it once this
    /// PC restarts: the window says to restart, and offers nothing else.
    bool driver_restart_pending = false;
    /// SolStream's virtual display is running but not attached to the desktop,
    /// so the main display is what is captured: the window offers Set up,
    /// which attaches it. The host no longer attaches it on its own at start.
    bool display_detached = false;
    /// The scaling SolStream's attached virtual display is at, when it is not
    /// the kDefaultScalePercent setup sets, or 0 when it is or cannot be read:
    /// the window offers Set up, which sets it. Nothing else does -- Windows
    /// attaches a new display at its own recommended scaling, and the host no
    /// longer sets it up at start.
    int display_off_scale = 0;
    /// Streaming cannot start because this Windows is older than the capture
    /// it needs: the banner offers Windows Update.
    bool windows_too_old = false;
    /// This PC's Tailscale address, or empty when it is not on Tailscale.
    std::wstring tailscale_address;
};

/// The running host's window class: how a second launch finds it to bring it
/// forward, and how an install finds it to ask it to quit. Setup's window has a
/// class of its own, and host_window.cpp says why that matters.
constexpr wchar_t kHostWindowClass[] = L"SolStreamHostWindow";

/// Sent by an install or an uninstall to the host it is about to replace or
/// remove: quit, as the tray's Quit does. The host answers kHostQuitting. A
/// host from before this message existed answers 0, and is stopped by force as
/// every host used to be.
constexpr wchar_t kQuitHostMessage[] = L"SolStream.QuitHost";
constexpr unsigned kHostQuitting = 0x51554954u;  // "QUIT"

/// Which face the window shows.
///
/// One window class, three faces, rather than a separate installer executable.
/// Setup is not a different program — it is the same program before it has been
/// put anywhere — and a second binary would be a second place for the theme, the
/// DPI handling and the wording to drift out of step. It is also the design's
/// own arrangement: first run is a state of this window, with a checklist.
enum class WindowMode {
    Host,       ///< Installed and running: status, token, pairing.
    Setup,      ///< Not installed yet: what it will do, and an Install button.
    Uninstall,  ///< Reached from Add/Remove Programs.
};

/// Create and show the window. Returns false if the window could not be made,
/// in which case the caller should carry on headless rather than exit — the
/// agent is useful without a UI, and a machine with no window station (a service
/// in session 0) is exactly where that happens.
/// `start_hidden`: the host goes straight to the notification area with no
/// window, which is how it starts at logon. Ignored for setup and uninstall.
bool ShowHostWindow(WindowMode mode = WindowMode::Host, bool start_hidden = false);

/// Replace what the window displays. Safe to call from any thread.
void UpdateHostStatus(const HostStatus& status);

/// What an update check found, for the window to announce: a banner and a tray
/// item when there is an update, and -- only when somebody asked, through
/// "Check for updates" -- the answer either way. Never a balloon, and never the
/// foreground: an automatic check is something the window mentions, not
/// something that interrupts. Safe to call from any thread.
void UpdateCheckFinished(const update::CheckResult& result, bool asked);

/// What became of the update an earlier copy started installing: `installed`
/// when this copy is `version`, otherwise it did not finish. Said in the
/// window's notice. Call before ShowHostWindow, on the thread that will run it.
void SayInstallOutcome(bool installed, const std::string& version,
                       const std::string& reason = {});

/// What to run once the window's "Set up" has installed a virtual display into
/// this running host: choosing it as the display to capture. Called on a
/// worker thread. Set before ShowHostWindow.
void SetDisplayReadyHandler(std::function<void()> handler);

/// What to run when Windows says the displays changed. Called on the window's
/// thread, so it only leaves a note. Set before ShowHostWindow.
void SetDisplaysChangedHandler(std::function<void()> handler);

/// Pump the window's messages until it is closed. Returns the exit code.
int RunHostWindowLoop();

/// True once the user has closed the window.
bool HostWindowClosed();

/// Bring an already-running SolStream's window forward, if there is one.
///
/// Returns false when nothing is running, which is the caller's cue to be that
/// something. The shortcuts point at the executable with no arguments, so
/// without this a second press would start a second agent to fight the first
/// for the port — and the window the user was asking to see would never appear.
/// What to run when Windows ends this process -- sign-out, shutdown, an
/// installer's Restart Manager -- which it does without the window closing.
void SetEndSessionHandler(void (*handler)());

/// What to run when a window's taskbar button flashes, as the shell hook
/// reports it: Windows tells only windows registered for it, and the host's
/// own is one.
void SetShellFlashHandler(void (*handler)(HWND window));

/// How many Macs have proved the token, now: what an update asks just before
/// it stops this host. The window's own status is a copy a second old.
void SetLiveClientCount(int (*count)());

/// What to run with a link handed over by `--open-url` (links.h): 1 when it
/// went on to a Mac, 0 when no Mac can take it, 2 when one could but too many
/// links came at once. Runs on the window's thread.
void SetLinkHandler(int (*handler)(const std::string& url));

/// From `--open-url`: hand the link to the host already running. Its answer
/// as above, or 0 when there is none -- then it is the caller's to open here.
int SendLinkToRunningHost(const std::string& url);

/// What to run with a file handed over by `--send-to-mac` (send_to_mac.h):
/// 1 when it is on its way to a Mac, 0 when no Mac can take it, 2 when too
/// many already are. Runs on the window's thread.
void SetFileHandler(int (*handler)(const std::wstring& path));

/// From `--send-to-mac`: hand the file to the host already running. Its
/// answer as above, -1 when there is no host, or -2 when it didn't answer
/// within 3 seconds.
int SendFileToRunningHost(const std::wstring& path);

bool FocusExistingHostWindow();

}  // namespace solstream
