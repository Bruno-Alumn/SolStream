// integrity.h -- whether this host's input reaches the window in front.
//
// Windows drops what a program sends to a window of a higher integrity, one
// that runs as administrator, and says it was sent.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <vector>

namespace solstream {

/// A process's mandatory integrity level (SECURITY_MANDATORY_*_RID); 0 when
/// it cannot be read, and MAXDWORD when the token is refused us -- another
/// user's elevated app, or SYSTEM's: either way above this host.
inline DWORD IntegrityOf(HANDLE process) {
    HANDLE token = nullptr;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token)) {
        return GetLastError() == ERROR_ACCESS_DENIED ? MAXDWORD : 0;
    }
    DWORD level = 0;
    DWORD size = 0;
    GetTokenInformation(token, TokenIntegrityLevel, nullptr, 0, &size);
    std::vector<unsigned char> buffer(size);
    if (size > 0 && GetTokenInformation(token, TokenIntegrityLevel, buffer.data(), size, &size)) {
        const auto* label = reinterpret_cast<const TOKEN_MANDATORY_LABEL*>(buffer.data());
        const DWORD count = *GetSidSubAuthorityCount(label->Label.Sid);
        level = count > 0 ? *GetSidSubAuthority(label->Label.Sid, count - 1) : 0;
    }
    CloseHandle(token);
    return level;
}

/// Whether what this host sends reaches a window.
enum class Reach {
    kYes,
    kUnknown,  ///< its program refuses to be asked: SYSTEM's, or one run as another user
    kNo,
};

/// Whether it reaches the window in front. Asked around every key and button
/// sent, so the answer for a window is kept while it is in front.
inline Reach ReachOfFront() {
    thread_local HWND window = nullptr;
    thread_local DWORD process = 0;
    thread_local Reach reach = Reach::kYes;
    const HWND front = GetForegroundWindow();
    DWORD pid = 0;
    if (!front || !GetWindowThreadProcessId(front, &pid) || pid == 0) {
        return Reach::kYes;
    }
    if (front == window && pid == process) {
        return reach;
    }
    window = nullptr;
    const DWORD own = IntegrityOf(GetCurrentProcess());
    const HANDLE handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    const bool refused = !handle && GetLastError() == ERROR_ACCESS_DENIED;
    const DWORD theirs = handle ? IntegrityOf(handle) : 0;
    if (handle) {
        CloseHandle(handle);
    }
    if (own == 0 || own == MAXDWORD || (theirs == 0 && !refused)) {
        return Reach::kYes;
    }
    window = front;
    process = pid;
    reach = refused ? Reach::kUnknown : theirs > own ? Reach::kNo : Reach::kYes;
    return reach;
}

}  // namespace solstream
