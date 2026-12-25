// installer.h — SolStream installs itself.
//
// There used to be a PowerShell script for this, which meant the answer to "how
// do I install this" was "open PowerShell, mind the execution policy, and pass
// the right -Package path". For an application whose whole premise is that the
// user never has to think about any of it, that was the wrong first impression —
// and a script is also the one artefact that cannot be signed the way an
// executable can.
//
// So the executable does it. There is no separate installer to build, ship or
// keep in step: the same binary that streams is the binary that installs, which
// is the only arrangement where the two cannot drift apart. What ships is that
// binary named SolStreamSetup.exe; run from anywhere other than the install
// directory it shows the setup screen, and what it copies into Program Files is
// itself, named SolStream.exe.

#pragma once

#include <functional>
#include <string>
#include <vector>

namespace solstream {

// The version, set by CMake so the number compiled into the code and the one in
// the executable's resource block come from the same place. The fallback only
// matters to a compile that bypasses CMakeLists.txt; build-cross.sh goes
// through it too.
#ifndef SOLSTREAM_VERSION_STRING
#define SOLSTREAM_VERSION_STRING "1.0.0"
#endif
#define SOLSTREAM_WIDEN2(x) L##x
#define SOLSTREAM_WIDEN(x) SOLSTREAM_WIDEN2(x)

/// The version reported to Add/Remove Programs.
constexpr wchar_t kVersion[] = SOLSTREAM_WIDEN(SOLSTREAM_VERSION_STRING);

/// What the user ticked on the setup screen.
///
/// All three default to on, because all three are what somebody installing a
/// program expects to get and every one of them is trivially reversible. The
/// setup screen still shows them, because a program that puts things on your
/// desktop without saying so is a program you resent.
struct InstallOptions {
    bool desktop_shortcut = true;
    bool start_menu_shortcut = true;
    bool start_at_logon = true;
    /// Also fetch and install the virtual display (driver_install.h). Off unless
    /// asked for: unlike the three above, it downloads something and installs a
    /// driver, so `SolStream.exe --install` typed at a prompt never does it by
    /// surprise. The setup screen ticks it when the PC has no virtual display.
    bool display_driver = false;
    /// These are somebody's whole choice -- the setup screen's ticks -- rather
    /// than the few switches typed, with the rest left as it is.
    bool chosen = false;
};

/// Encode/decode options as command-line switches, because the install runs in a
/// second, elevated process and this is how the choice gets there.
std::wstring OptionArguments(const InstallOptions& options);
InstallOptions OptionsFromArguments(int argc, wchar_t** argv);

/// Is this process running with an administrator token?
bool IsElevated();

/// Re-launch this executable elevated, passing `arguments`, and wait for it.
///
/// Deliberately visible: the UAC prompt is the moment the user agrees to a
/// program writing to Program Files, creating firewall rules and registering a
/// logon task. Suppressing it would mean doing all of that behind their back.
///
/// `may_prompt`: the elevated half may raise a prompt of Windows' own -- the
/// driver install's "install this device software?" -- so it is started shown
/// rather than hidden, and allowed to take the foreground.
///
/// `started` is called once Windows' own permission prompt has been answered
/// Yes and the elevated half is running, before the wait for it: until then
/// the window that asked is waiting for the person, after it for the work.
/// Hold this program's own file open, refusing anyone a rename or a delete,
/// for as long as the process runs. Called first thing: see RelaunchElevated.
void PinOwnExecutable();

bool RelaunchElevated(const std::wstring& arguments, std::string& error,
                      bool may_prompt = false, const std::function<void()>& started = {});

/// Copy this program into Program Files, open the ports it needs, register it to
/// start at logon and make the shortcuts asked for. Returns false and fills
/// `error` with something a person can act on.
bool InstallSelf(const InstallOptions& options, std::string& error);

/// Whether the installed copy starts at logon, so an update can keep that
/// choice. True when it cannot tell.
bool StartsAtLogon();

/// Undo InstallSelf, and take the virtual display back too if SolStream
/// installed it (RemoveInstalledDriver). Settings in %LOCALAPPDATA%\SolStream
/// are deliberately kept: they hold the pairing token and the media session
/// counter, and making every Mac pair again after a reinstall is a worse
/// default than leaving a few kilobytes behind.
///
/// `left` is empty when all of the virtual display SolStream installed went,
/// and otherwise says what stayed on the PC: a display Windows wouldn't
/// remove, or removes only when it restarts, and what that keeps with it.
bool UninstallSelf(std::string& error, std::string& left);

/// Where an install lives.
std::wstring InstallDirectory();

/// The program an install in `directory` runs: SolStream.exe inside it.
std::wstring InstalledExe(const std::wstring& directory);

/// What this install was set up with, so an update keeps it rather than
/// quietly putting back a shortcut somebody removed: the installer applies
/// exactly what it is told, and told nothing it writes every shortcut. The
/// shortcuts are the ones InstallSelf writes, SolStream.lnk on the all-users
/// desktop and in the all-users Start menu; start at logon is read back from
/// the installed task (StartsAtLogon), so with it off the installer registers
/// a task with no trigger and still uses it to start the new copy.
InstallOptions InstalledOptions();

/// Whether SolStream is in Program Files already, whatever copy this is.
/// InstalledOptions only means something when it is: it takes a missing
/// shortcut for one somebody did not want.
bool AlreadyInstalled();

/// `said`, with what it leaves alone as `installed` has it.
InstallOptions KeepingInstalled(const InstallOptions& said, const InstallOptions& installed);

/// True when this executable is already running from the install directory,
/// which is what tells the running program it does not need to offer setup.
bool RunningInstalled();

/// Copy this executable to a temporary directory and run *that* with the same
/// arguments, then return true so the caller can exit.
///
/// A program cannot delete the directory it is running from, so uninstalling
/// from Program Files leaves SolStream.exe behind and reports failure — which is
/// exactly what Add/Remove Programs would invoke. Stepping outside first is the
/// standard answer and the only one that works.
bool RelaunchFromTemp(const std::wstring& arguments, std::string& error);

/// Where the install writes what it did. The one file to ask for when an install
/// fails on a machine nobody was watching.
std::wstring InstallLogPath();

/// One line into that file, for the setup steps outside installer.cpp: the
/// file setup's Failed screen points to, which the host's own log is not when
/// an administrator's password ran the step.
void WriteInstallLog(const std::string& line);

/// Where a line of the host's own log goes: its file beside the pairing token,
/// or the install log.
enum class LogSink { PerUser, Install };

/// The per-user log is found through %LOCALAPPDATA%, and an elevated process
/// takes the environment -- and the folder -- of the user who started it. So
/// the elevated halves of setup (`setup_role`: --install, --uninstall,
/// --install-display-driver, and a setup or uninstall window run as
/// administrator) never open it: a program running as that user could have
/// put a link where the folder was, and the log's create, its delete and its
/// rename at a megabyte would then be an administrator's, wherever the link
/// led. Their lines go to the install log, whose folder is checked. The host
/// keeps its own log, elevated or not: it is the one "Show log" opens.
constexpr LogSink HostLogSink(bool elevated, bool setup_role) {
    return elevated && setup_role ? LogSink::Install : LogSink::PerUser;
}

/// Said once, at startup, by a process HostLogSink sends to the install log;
/// and whether it was. The host's Log() asks before it goes near the per-user
/// file, and a step that writes a line to both logs asks so as to write it once.
void SendHostLogToInstallLog();
bool HostLogGoesToInstallLog();

/// The definition of the task that starts the installed host, as it is handed
/// to Task Scheduler: run as `account`, from `destination`, at that account's
/// logon when `at_logon` and otherwise only when asked to. Exposed for its
/// tests.
std::wstring LogonTaskXml(const std::wstring& account, const std::wstring& destination,
                          bool at_logon);

/// The ways to name, for that task, the account whose SID `sid` spells, best
/// first: DOMAIN\name when Windows can name it, then the SID itself. Empty
/// when `sid` is not a SID. Exposed for its tests.
std::vector<std::wstring> LogonTaskAccounts(const std::wstring& sid);

/// The netsh command that writes one inbound allow rule for `program` on
/// `ports`, from `remote` addresses only when given (netsh's `remoteip`, such
/// as `localsubnet`). Exposed for its tests.
std::wstring FirewallRuleCommand(const std::wstring& name, const std::wstring& program,
                                 const std::wstring& protocol, const std::wstring& ports,
                                 const std::wstring& remote = std::wstring());

/// The PowerShell command an uninstall runs to remove every firewall rule whose
/// program is inside `directory`, whatever the rule is called. Exposed for its
/// tests.
std::wstring FirewallSweepCommand(const std::wstring& directory);

/// Which account the logon task went to, and so why: ChooseLogonTaskAccounts'
/// answer.
enum class TaskAccountFrom {
    Nobody,   ///< none of the three named an account
    Passed,   ///< the one the unelevated half passed: whoever asked for the install
    Session,  ///< whoever is signed in to this session
    Process,  ///< the account this install runs as
};

/// The logon task's account, spelled the ways LogonTaskAccounts gives, from
/// the first of these SIDs that names one: `passed`, the one the unelevated
/// half passed; then `session`, whoever is signed in to this session; then
/// `process`, this process's own. Each is asked for only when those before it
/// named nobody: finding the session's user can wait on a domain controller.
/// `accounts` is empty when none did. Exposed, with the three as parameters,
/// for its tests.
TaskAccountFrom ChooseLogonTaskAccounts(const std::function<std::wstring()>& passed,
                                        const std::function<std::wstring()>& session,
                                        const std::function<std::wstring()>& process,
                                        std::vector<std::wstring>& accounts);

/// Register that task under each of `accounts` in turn, best first, until Task
/// Scheduler takes one: `attempt` registers it under one of them. The index of
/// the one taken, or -1 with `error` holding the first one's failure. Exposed,
/// with `attempt` standing in for Task Scheduler, for its tests.
int RegisterUnderAccounts(
    const std::vector<std::wstring>& accounts,
    const std::function<bool(const std::wstring& account, std::string& failure)>& attempt,
    std::string& error);

/// What became of the task that starts the installed host, at the end of an
/// install.
struct HostTaskResult {
    bool registered = false;
    /// Why not, in Task Scheduler's words, when it was not.
    std::string register_error;
    /// schtasks /run's answer, as RunHidden gives it: 0 when the host started.
    unsigned long started = 0;
};

/// Register the task with `register_task`, then start the host through it with
/// `run_task` -- whether or not the registration went through. Exposed, with
/// both steps as parameters, for its tests.
HostTaskResult RegisterAndRunHostTask(
    const std::function<bool(std::string& error)>& register_task,
    const std::function<unsigned long()>& run_task);

/// The elevated install runs in a second process, so its failure has to travel
/// back somehow. It writes the reason here and the setup screen reads it, rather
/// than showing the user an exit code.
///
/// `display`, when not empty, is the virtual display's own answer, carried
/// beside the install's because the setup screen reports the two separately:
/// "ready <what was done>" or "failed <why>".
void WriteInstallResult(bool ok, const std::string& error,
                        const std::string& display = std::string());
bool ReadInstallResult(std::string& error, std::string* display = nullptr);

/// A fresh name for an install's result file, for an update to pass the
/// installer it starts: see ReadInstallFailure.
std::wstring NewInstallResultToken();

/// What the install that was given `token` said when it failed, read once:
/// true with its reason when it wrote one and failed, false otherwise. For the
/// host an update restarted -- the copy that asked for the install was stopped
/// by it and never heard.
bool ReadInstallFailure(const std::string& token, std::string& reason);

}  // namespace solstream
