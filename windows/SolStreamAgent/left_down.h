// left_down.h -- what a host that crashed left held down on the PC.
//
// The Mac's keys and buttons are let go of when a session ends, by the
// injector that pressed them. A crash ends the process with none of that run,
// and Windows keeps a key that was sent down for as long as nothing sends it
// up: Shift, Ctrl or a mouse button held on the Mac at that moment stayed held
// at the PC's own keyboard, until somebody there pressed and let go of the
// same one.
//
// The copy started after the crash does not know what was held, but Windows
// does. Only what changes the meaning of everything typed or clicked next: a
// letter left down does nothing by itself.
//
// Apart from main.cpp so that updater_tests.cpp can check it.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <vector>

#include "follow.h"

namespace solstream {

/// The events that let go of each modifier and mouse button `is_down` says is
/// held; it is asked by virtual key.
template <typename IsDown>
std::vector<INPUT> LetGoOfLeftDown(IsDown is_down) {
    std::vector<INPUT> ups;
    const auto key = [&](WORD vk, WORD scan, bool extended) {
        if (!is_down((int) vk)) { return; }
        INPUT up{};
        up.type = INPUT_KEYBOARD;
        up.ki.wVk = vk;
        up.ki.wScan = scan;
        up.ki.dwFlags = KEYEVENTF_KEYUP | (extended ? KEYEVENTF_EXTENDEDKEY : 0);
        up.ki.dwExtraInfo = kMacInputSignature;
        ups.push_back(up);
    };
    const auto button = [&](int vk, DWORD flag, DWORD data) {
        if (!is_down(vk)) { return; }
        INPUT up{};
        up.type = INPUT_MOUSE;
        up.mi.dwFlags = flag;
        up.mi.mouseData = data;
        up.mi.dwExtraInfo = kMacInputSignature;
        ups.push_back(up);
    };
    key(VK_LSHIFT, 0x2A, false);
    key(VK_RSHIFT, 0x36, false);
    key(VK_LCONTROL, 0x1D, false);
    key(VK_RCONTROL, 0x1D, true);
    key(VK_LMENU, 0x38, false);
    key(VK_RMENU, 0x38, true);
    key(VK_LWIN, 0x5B, true);
    key(VK_RWIN, 0x5C, true);
    button(VK_LBUTTON, MOUSEEVENTF_LEFTUP, 0);
    button(VK_RBUTTON, MOUSEEVENTF_RIGHTUP, 0);
    button(VK_MBUTTON, MOUSEEVENTF_MIDDLEUP, 0);
    button(VK_XBUTTON1, MOUSEEVENTF_XUP, XBUTTON1);
    button(VK_XBUTTON2, MOUSEEVENTF_XUP, XBUTTON2);
    return ups;
}

}  // namespace solstream
