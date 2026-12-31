// input_desktop.h — which desktop has the PC's screen and input: the user's own,
// or the lock screen's.

#pragma once

#include <windows.h>

#include <cwchar>
#include <string>

namespace solstream {

/// The input desktop's name -- "Default" for the user's own, "Winlogon" for
/// UAC, Ctrl+Alt+Del and the lock screen, "Screen-saver" -- or empty when it
/// cannot be opened, which only those secure ones do to us.
inline std::wstring InputDesktopName() {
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
inline bool OnUserDesktop() {
    return _wcsicmp(InputDesktopName().c_str(), L"Default") == 0;
}

}  // namespace solstream
