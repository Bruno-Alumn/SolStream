#include "media_foundation.h"

#include "log.h"

#include <delayimp.h>

#include <atomic>

namespace solstream::media {
namespace {

/// Where every DLL this program loads late comes from: System32, and nowhere
/// else. The linker's own helper asks for one by its bare name, which looks
/// beside the program first, and /DEPENDENTLOADFLAG covers only the imports
/// resolved before wmain. The helper falls back to that search when this
/// returns nothing, so a DLL System32 does not have ends the call here instead,
/// with the exception the helper itself raises for one it cannot find.
FARPROC WINAPI LoadLateFromSystem32(unsigned notify, PDelayLoadInfo info) {
    if (notify != dliNotePreLoadLibrary) {
        return nullptr;
    }
    const HMODULE loaded =
        LoadLibraryExA(info->szDll, nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!loaded) {
        RaiseException(VcppException(ERROR_SEVERITY_ERROR, ERROR_MOD_NOT_FOUND), 0, 0, nullptr);
    }
    return reinterpret_cast<FARPROC>(loaded);
}

}  // namespace

bool MediaFoundationPresent() {
    static std::atomic<bool> present{false};
    if (present.load()) {
        return true;
    }
    // Kept loaded: the calls that follow are into it.
    if (!LoadLibraryExW(L"mfplat.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32)) {
        Log("[media] Windows has no Media Foundation (error %lu)", GetLastError());
        return false;
    }
    present.store(true);
    return true;
}

}  // namespace solstream::media

/// Found by the linker's helper under this name; see LoadLateFromSystem32.
extern "C" const PfnDliHook __pfnDliNotifyHook2 = solstream::media::LoadLateFromSystem32;
