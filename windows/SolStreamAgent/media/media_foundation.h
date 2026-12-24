// media_foundation.h — whether this Windows has Media Foundation at all.
//
// The N and KN editions, sold in Europe and Korea, come without it until the
// Media Feature Pack is added. mfplat.dll was an import resolved before main,
// so on those the program never started: Windows put up a box about a missing
// DLL, and setup, the tray and pairing, none of which need it, were never seen.
// It is loaded late now (/DELAYLOAD in CMakeLists.txt), and only a stream
// needs it.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <string>

namespace solstream::media {

/// Whether Media Foundation can be called. Every path to it asks first: a call
/// to a DLL loaded late that is not there ends the program. Asked again until
/// the answer is yes, and then remembered.
bool MediaFoundationPresent();

/// Why a stream could not start, for Media Foundation's own reasons: `present`
/// is MediaFoundationPresent, `started` what MFStartup said. Empty when it
/// started.
///
/// The Mac reads this for the pack's name (startTroubleText), and an older Mac
/// for words it already knows, so none of those -- "encoder", "is taken" --
/// belong in it.
inline std::string MediaFoundationTrouble(bool present, HRESULT started) {
    // Not implemented is what the function says where it is only a stub.
    if (!present || started == E_NOTIMPL) {
        return "this Windows has no Media Foundation; add the Media Feature Pack under "
               "Optional features in Windows' Settings and restart the PC";
    }
    return FAILED(started) ? "Media Foundation would not start" : std::string();
}

}  // namespace solstream::media
