#include "app_ids.h"

#include <cwchar>
#include <map>
#include <set>

#include "util.h"

namespace solstream {

bool IsAppsFolderPath(const std::wstring& path) {
    const size_t prefix = wcslen(kAppsFolderPrefix);
    return path.size() > prefix && _wcsnicmp(path.c_str(), kAppsFolderPrefix, prefix) == 0;
}

bool IsPackagedAppId(const wchar_t* id) {
    if (!id) {
        return false;
    }
    size_t length = 0, bangs = 0, bang_at = 0;
    for (const wchar_t* c = id; *c; ++c, ++length) {
        if (*c == L'!') {
            ++bangs;
            bang_at = length;
        } else if (!((*c >= L'a' && *c <= L'z') || (*c >= L'A' && *c <= L'Z')
                     || (*c >= L'0' && *c <= L'9') || *c == L'.' || *c == L'-'
                     || *c == L'_')) {
            return false;
        }
    }
    return length <= 256 && bangs == 1 && bang_at > 0 && bang_at + 1 < length;
}

bool IsLaunchableUrl(const std::wstring& target) {
    const std::wstring scheme = FoldCase(target);
    return !scheme.empty() && scheme.rfind(L"http:", 0) != 0
        && scheme.rfind(L"https:", 0) != 0 && scheme.rfind(L"file:", 0) != 0;
}

std::wstring ProgramFile(const std::wstring& path) {
    const size_t slash = path.find_last_of(L"\\/");
    return FoldCase(slash == std::wstring::npos ? path : path.substr(slash + 1));
}

bool IsSharedProgram(const std::wstring& program) {
    static const std::set<std::wstring> shared = {
        L"chrome.exe", L"chrome_proxy.exe", L"msedge.exe", L"msedge_proxy.exe",
        L"firefox.exe", L"brave.exe", L"chrome_pwa_launcher.exe", L"opera.exe",
        L"vivaldi.exe", L"arc.exe", L"chromium.exe", L"iexplore.exe",
        L"comet.exe", L"browser.exe", L"thorium.exe", L"whale.exe",
        L"explorer.exe", L"applicationframehost.exe", L"cmd.exe", L"conhost.exe",
        L"openconsole.exe", L"windowsterminal.exe", L"wt.exe", L"powershell.exe",
        L"pwsh.exe", L"wscript.exe", L"cscript.exe", L"mshta.exe", L"rundll32.exe",
        L"dllhost.exe", L"mmc.exe", L"control.exe", L"msiexec.exe", L"java.exe",
        L"javaw.exe", L"python.exe", L"pythonw.exe", L"electron.exe", L"node.exe",
        L"bash.exe", L"wsl.exe", L"wslg.exe", L"msrdc.exe", L"mstsc.exe",
    };
    return shared.count(ProgramFile(program)) != 0;
}

bool IsGameLauncher(const std::wstring& program) {
    static const std::set<std::wstring> launchers = {
        L"steam.exe", L"steamwebhelper.exe", L"epicgameslauncher.exe", L"epicwebhelper.exe",
        L"ubisoftconnect.exe", L"upc.exe", L"uplaywebcore.exe", L"galaxyclient.exe",
        L"eadesktop.exe", L"ealauncher.exe", L"origin.exe", L"battle.net.exe",
    };
    return launchers.count(ProgramFile(program)) != 0;
}

/// A program's folder, or empty for one without: a Store application's id.
static std::wstring FolderOf(const std::wstring& program) {
    const size_t slash = program.find_last_of(L"\\/");
    return slash == std::wstring::npos ? std::wstring() : program.substr(0, slash);
}

std::vector<std::wstring> OwnedPrograms(const std::vector<StartedProgram>& started) {
    std::map<std::wstring, int> starts;
    // A browser on Chromium starts its web apps through a "chrome_proxy.exe"
    // beside it, and shows them itself: whatever its name, it is one of those.
    std::set<std::wstring> browsers;
    const std::wstring proxy = L"_proxy.exe";
    for (const StartedProgram& app : started) {
        const std::wstring key = FoldCase(app.program);
        if (key.empty()) {
            continue;
        }
        ++starts[key];
        if (key.size() > proxy.size()
            && key.compare(key.size() - proxy.size(), proxy.size(), proxy) == 0) {
            browsers.insert(FolderOf(key));
        }
    }
    std::vector<std::wstring> owned;
    owned.reserve(started.size());
    for (const StartedProgram& app : started) {
        const std::wstring key = FoldCase(app.program);
        owned.push_back(key.empty() || app.arguments || starts[key] != 1 || IsSharedProgram(key)
                                || browsers.count(FolderOf(key)) != 0
                            ? std::wstring() : key);
    }
    return owned;
}

}  // namespace solstream
