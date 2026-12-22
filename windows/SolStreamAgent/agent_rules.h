// agent_rules.h — small decisions main.cpp makes, apart from it so they can be
// tested.
//
// Each was a line or two inside a function that talks to Windows -- the mouse
// hook, the accept loop, a launch -- and each was wrong in a way no test could
// have seen from there. Nothing here calls Windows: the facts come in, the
// answer goes out.

#pragma once

#include <windows.h>

#include <cstdint>
#include <string>

#include "follow.h"

namespace solstream {

/// Whether an event the low-level mouse hook sees is the Mac's own: injected,
/// and carrying the mark every event sent for the Mac carries.
///
/// Only that counts as the Mac driving the pointer. Injected alone does not:
/// the fence's own re-sent click is injected, and so is anything AutoHotkey,
/// Steam Input or a vendor's macro tool sends, and counting those switched the
/// fence off for a second after every click it had just held back.
inline bool IsMacInjected(DWORD hook_flags, ULONG_PTR extra_info) {
    return (hook_flags & LLMHF_INJECTED) != 0 && extra_info == kMacInputSignature;
}

/// The address the host listens on. An installed copy serves a Mac, so it
/// listens on every interface -- unless it was told where to listen, and
/// being told loopback is being told.
inline std::string ListenAddress(bool installed, bool bind_given, const std::string& address) {
    return installed && !bind_given ? std::string("0.0.0.0") : address;
}

}  // namespace solstream
