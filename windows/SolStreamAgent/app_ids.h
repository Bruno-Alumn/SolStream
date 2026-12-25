// app_ids.h — which Start Menu entries and Store applications the host offers.
//
// Each check decides what ends up in a string ShellExecute opens, so each is
// strict and kept apart from the Win32 calls that find the entries, where it
// can be tested.

#pragma once

#include <string>
#include <vector>

namespace solstream {

/// How an application from the Store is named to ShellExecute: the shell's
/// Apps folder and the application's AppUserModelID.
inline constexpr wchar_t kAppsFolderPrefix[] = L"shell:AppsFolder\\";

/// Whether `path` names a Store application rather than a shortcut file.
bool IsAppsFolderPath(const std::wstring& path);

/// Whether an AppUserModelID is a packaged application's: Package!App, the
/// package family name, a bang, and the application's id within it, in the
/// characters those can have. Desktop applications' ids, and paths to their
/// .exe, are not.
bool IsPackagedAppId(const wchar_t* id);

/// Whether a .url shortcut's target is an application to open rather than a
/// page or file: steam:// and com.epicgames.launcher:// are; http, https,
/// file and nothing at all are not.
bool IsLaunchableUrl(const std::wstring& target);

/// The file name at the end of a path, folded: "spotify.exe".
std::wstring ProgramFile(const std::wstring& path);

/// Whether a program's windows can belong to applications other than the one
/// its shortcut names: a browser also shows installed web apps, and an
/// interpreter or Explorer whatever it was started for. Which application such
/// a window is, only its title says. Takes a path or a file name.
bool IsSharedProgram(const std::wstring& program);

/// Whether a program is Steam, Epic's or another store's launcher, which a
/// game's link goes to and which is not the game.
bool IsGameLauncher(const std::wstring& program);

/// What an application on the list starts: a shortcut's target, or a Store
/// application's AppUserModelID. Empty when there is no telling.
struct StartedProgram {
    std::wstring program;
    /// The shortcut hands it arguments: "Update.exe --processStart", a web app
    /// in its browser, one profile of several.
    bool arguments = false;
};

/// For each of `started`, what to know its windows by, folded: the program's
/// path or the application's id. Empty for one whose windows can't be told
/// from another's -- a shared program, one started with arguments, or one
/// that two entries start.
std::vector<std::wstring> OwnedPrograms(const std::vector<StartedProgram>& started);

}  // namespace solstream
