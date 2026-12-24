#include "input.h"
#include "keys.h"
#include "pointer_math.h"
#include "log.h"
#include "smt.h"
#include "../follow.h"

#include <dwmapi.h>

#include <optional>

namespace solstream::media {
namespace {

static_assert(kInputButton == 3 && kInputKey == 6 && kInputKeyScan == 8,
              "HoldTarget in keys.cpp names the kinds by number");

/// SendInput, with every event marked as the Mac's, so the host can tell it
/// from the PC's own hand however that hand types or points: see follow.h.
UINT SendTagged(UINT count, INPUT* inputs, int size) {
    for (UINT i = 0; i < count; ++i) {
        if (inputs[i].type == INPUT_MOUSE) {
            inputs[i].mi.dwExtraInfo = kMacInputSignature;
        } else if (inputs[i].type == INPUT_KEYBOARD) {
            inputs[i].ki.dwExtraInfo = kMacInputSignature;
        }
    }
    return SendInput(count, inputs, size);
}

int16_t ReadBE16s(const unsigned char* p) {
    return (int16_t) (uint16_t) smt::ReadBE(p, 2);
}

/// Whether this PC's Caps Lock is on, as the window taking the keys sees it,
/// or nothing when that cannot be asked.
///
/// GetKeyState answers for the calling thread's input queue, and this thread
/// takes no keyboard input of its own, so alone it answers with whatever its
/// queue last heard. Joined to the foreground window's queue for the one call,
/// it answers for the keyboard the keys are going to -- the same
/// AttachThreadInput ForceForeground uses, and let go of at once.
///
/// When it cannot be joined -- no foreground window, one that is not
/// answering, or one that refuses this agent, as an elevated window or the
/// secure desktop does -- there is no answer. This thread's own used to stand
/// in, and Caps Lock was pressed on a reading that could be any age: a game
/// on a loading screen, not reading its input, had its Caps Lock flipped by
/// the first key of every second.
std::optional<bool> CapsLockIsOn() {
    // Asked here first, for the queue: the call gives this thread the one
    // AttachThreadInput needs it to have.
    const bool own = (GetKeyState(VK_CAPITAL) & 1) != 0;
    const HWND foreground = GetForegroundWindow();
    if (!foreground || IsHungAppWindow(foreground)) {
        return std::nullopt;
    }
    const DWORD self = GetCurrentThreadId();
    const DWORD holder = GetWindowThreadProcessId(foreground, nullptr);
    if (!holder) {
        return std::nullopt;
    }
    if (holder == self) {
        return own;
    }
    if (!AttachThreadInput(self, holder, TRUE)) {
        return std::nullopt;
    }
    const bool on = (GetKeyState(VK_CAPITAL) & 1) != 0;
    AttachThreadInput(self, holder, FALSE);
    return on;
}

/// Which keys need the extended flag or SendInput sends the numeric-keypad twin.
bool IsExtended(unsigned short vk) {
    switch (vk) {
        case VK_RCONTROL: case VK_RMENU: case VK_INSERT: case VK_DELETE:
        case VK_HOME: case VK_END: case VK_PRIOR: case VK_NEXT:
        case VK_LEFT: case VK_RIGHT: case VK_UP: case VK_DOWN:
        case VK_NUMLOCK: case VK_DIVIDE: case VK_SNAPSHOT: case VK_APPS:
        // The Windows keys, and the media and browser keys, are E0 keys too:
        // sent without the flag, an older Mac's Win key pressed nothing.
        case VK_LWIN: case VK_RWIN:
        case VK_VOLUME_MUTE: case VK_VOLUME_DOWN: case VK_VOLUME_UP:
        case VK_MEDIA_NEXT_TRACK: case VK_MEDIA_PREV_TRACK: case VK_MEDIA_STOP:
        case VK_MEDIA_PLAY_PAUSE:
        case VK_BROWSER_BACK: case VK_BROWSER_FORWARD: case VK_BROWSER_REFRESH:
        case VK_BROWSER_STOP: case VK_BROWSER_SEARCH: case VK_BROWSER_FAVORITES:
        case VK_BROWSER_HOME:
            return true;
        default:
            return false;
    }
}

/// A virtual key going down or up, with the scan code and the extended flag
/// Windows expects alongside it.
INPUT VirtualKeyInput(WORD vk, bool down) {
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.wVk = vk;
    input.ki.wScan = (WORD) MapVirtualKeyW(vk, MAPVK_VK_TO_VSC);
    input.ki.dwFlags = (down ? 0 : KEYEVENTF_KEYUP)
                     | (IsExtended(vk) ? KEYEVENTF_EXTENDEDKEY : 0);
    return input;
}

}  // namespace

void InputInjector::SetTarget(const InputTarget& target) {
    std::lock_guard<std::mutex> guard(targetLock_);
    target_ = target;
}

bool InputInjector::ScreenPoint(uint16_t nx, uint16_t ny, LONG* x, LONG* y) const {
    // A copy, taken and released before anything below calls into Windows.
    // Retarget writes the target from the agent's command thread while this runs
    // on the receive thread, and DwmGetWindowAttribute on a window whose process
    // is not answering can take a long time -- so holding the lock across it
    // would stall the retarget that is trying to point somewhere else.
    InputTarget target;
    {
        std::lock_guard<std::mutex> guard(targetLock_);
        target = target_;
    }
    RECT area{};
    if (target.window && IsWindow(target.window)) {
        // The DWM frame bounds, not GetWindowRect. GetWindowRect includes the
        // invisible resize border Windows 10 and 11 put around a window, so
        // every coordinate derived from it is a few pixels off in both axes --
        // which reads as a calibration bug rather than as the wrong rectangle.
        if (FAILED(DwmGetWindowAttribute(target.window, DWMWA_EXTENDED_FRAME_BOUNDS,
                                         &area, sizeof(area)))) {
            if (!GetWindowRect(target.window, &area)) {
                return false;
            }
        }
    } else if (target.monitor) {
        MONITORINFO info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(target.monitor, &info)) {
            return false;
        }
        area = info.rcMonitor;
    } else {
        return false;
    }
    const LONG width = area.right - area.left;
    const LONG height = area.bottom - area.top;
    if (width <= 0 || height <= 0) {
        return false;
    }
    *x = area.left + (LONG) PixelFromUnit(nx, width);
    *y = area.top + (LONG) PixelFromUnit(ny, height);
    return true;
}

bool InputInjector::TargetIsIconic() const {
    HWND window = nullptr;
    {
        std::lock_guard<std::mutex> guard(targetLock_);
        window = target_.window;
    }
    return window && IsWindow(window) && IsIconic(window);
}

bool InputInjector::ApplyOne(unsigned char kind, const unsigned char* body,
                             size_t length) {
    INPUT input{};
    // Update the held state only after Windows takes the event. A refused
    // release must remain owed to ReleaseAll, and a refused press is not held.
    uint32_t trackedKey = 0;
    unsigned char trackedButton = 0;
    bool trackedDown = false;
    // Nothing at a minimized target but a release: its frame sits near
    // (-32000, -32000), and a move refused there left a press or a scroll to
    // land wherever the pointer last was, on some other window. A release
    // still goes, so nothing held is left down.
    if (TargetIsIconic()) {
        // Keys too: a press would go to whatever is in front on the PC.
        const bool release = (kind == kInputButton && length >= 2 && body[1] == 0)
                          || ((kind == kInputKey || kind == kInputKeyScan) && length >= 3
                              && body[2] == 0);
        if (!release) { return false; }
    }
    switch (kind) {
        case kInputMouseAbs: {
            if (length < 4) { return false; }
            LONG x = 0, y = 0;
            if (!ScreenPoint((uint16_t) smt::ReadBE(body, 2),
                             (uint16_t) smt::ReadBE(body + 2, 2), &x, &y)) {
                return false;
            }
            // SendInput's absolute coordinates are normalised over the VIRTUAL
            // desktop, not the primary monitor -- easy to get subtly wrong in a
            // way that only shows on a multi-monitor host. See pointer_math.h
            // for the rounding.
            const LONG left = GetSystemMetrics(SM_XVIRTUALSCREEN);
            const LONG top = GetSystemMetrics(SM_YVIRTUALSCREEN);
            const LONG width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
            const LONG height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            if (width <= 1 || height <= 1) { return false; }
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE
                             | MOUSEEVENTF_VIRTUALDESK;
            input.mi.dx = AbsoluteFromPixel(x - left, width);
            input.mi.dy = AbsoluteFromPixel(y - top, height);
            break;
        }
        case kInputMouseRel: {
            if (length < 4) { return false; }
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = MOUSEEVENTF_MOVE;
            input.mi.dx = ReadBE16s(body);
            input.mi.dy = ReadBE16s(body + 2);
            break;
        }
        case kInputButton: {
            if (length < 2) { return false; }
            const unsigned char button = body[0];
            const bool down = body[1] != 0;
            input.type = INPUT_MOUSE;
            switch (button) {
                case 1: input.mi.dwFlags = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
                case 2: input.mi.dwFlags = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
                case 3: input.mi.dwFlags = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
                case 4:
                case 5:
                    input.mi.dwFlags = down ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
                    input.mi.mouseData = button == 4 ? XBUTTON1 : XBUTTON2;
                    break;
                default: return false;
            }
            trackedButton = button;
            trackedDown = down;
            if (down) {
                // A click has to reach the window that is being streamed,
                // and keyboard input goes to whatever has the foreground on
                // the HOST -- which may be something the user walked away
                // from. Raising it on a press is the least surprising place
                // to do it.
                //
                // Through a copy, as everywhere else the target is read: the
                // command thread can be retargeting this session while the
                // receive thread is in here.
                HWND raise = nullptr;
                {
                    std::lock_guard<std::mutex> guard(targetLock_);
                    raise = target_.window;
                }
                // The dialog it is waiting on, when it has one: see
                // InputOwner in main.cpp. Raised itself, a window with a modal
                // dialog took the foreground and the dialog's keys with it.
                if (raise && IsWindow(raise) && !IsWindowEnabled(raise)) {
                    const HWND popup = GetLastActivePopup(raise);
                    if (popup && popup != raise && IsWindowVisible(popup)
                        && IsWindowEnabled(popup)) {
                        raise = popup;
                    }
                }
                // Not when the window in front is one of its own -- a find
                // box it owns but is not waiting on, which every click took
                // the foreground from -- nor for a window that has stopped
                // answering, which would hold this thread, and the input
                // behind it, as ForceForeground takes care not to.
                const HWND front = GetForegroundWindow();
                const HWND frontRoot = front ? GetAncestor(front, GA_ROOTOWNER) : nullptr;
                HWND target = nullptr;
                {
                    std::lock_guard<std::mutex> guard(targetLock_);
                    target = target_.window;
                }
                if (raise && IsWindow(raise) && front != raise && frontRoot != raise
                    && (!target || frontRoot != target) && !IsHungAppWindow(raise)) {
                    SetForegroundWindow(raise);
                }
            }
            break;
        }
        case kInputScrollV:
        case kInputScrollH: {
            if (length < 2) { return false; }
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = kind == kInputScrollV ? MOUSEEVENTF_WHEEL
                                                     : MOUSEEVENTF_HWHEEL;
            input.mi.mouseData = (DWORD) (int32_t) ReadBE16s(body);
            break;
        }
        case kInputKey: {
            if (length < 3) { return false; }
            const WORD vk = (WORD) smt::ReadBE(body, 2);
            const bool down = body[2] != 0;
            input = VirtualKeyInput(vk, down);
            trackedKey = vk;
            trackedDown = down;
            break;
        }
        case kInputKeyScan: {
            if (length < 3) { return false; }
            const uint16_t code = (uint16_t) smt::ReadBE(body, 2);
            const bool down = body[2] != 0;
            // Before the key, so that the letter it types already has the
            // Mac's case. On a press only: a release types nothing.
            if (down && length >= 4) {
                MatchCapsLock((body[3] & kModifierCapsLock) != 0);
            }
            // Caps Lock's own event has done all it came to do above.
            if (code == kScanCapsLock) { return true; }
            // With the character the Mac's layout typed: see keys.h. Its
            // release lets go of whatever its press put down.
            const int slot = CharSlot(code);
            if (!down && slot >= 0 && charKeys_[slot] != 0) {
                const uint32_t key = charKeys_[slot];
                charKeys_[slot] = 0;
                if (key == kCharTyped) { return true; }
                if (!KeyUpInput(key, &input)) { return false; }
                trackedKey = key;
                trackedDown = false;
                break;
            }
            // With a shortcut's letter, which says the key and types nothing:
            // pressed alone, as any other key is, below.
            if (down && length >= 6 && slot >= 0 && (body[3] & kModifierNamesKey) != 0) {
                const uint32_t key =
                    LetterKeyFor(slot, code, (WCHAR) smt::ReadBE(body + 4, 2));
                if (BuildLetterKeyInput(key, true, &input)) {
                    charKeys_[slot] = key;
                    trackedKey = key;
                    trackedDown = true;
                    break;
                }
                // No key here is that letter: by position.
                if (!BuildScanKeyInput(code, true, &input)) { return false; }
                trackedKey = kHeldByScan | code;
                trackedDown = true;
                break;
            }
            if (down && length >= 6 && slot >= 0) {
                const bool pressed = PressCharKey(slot, body + 4, length - 4,
                                                  (body[3] & kModifierCapsLock) != 0);
                if (pressed) { NoteMacPress(); }
                return pressed;
            }
            // By position over a letter still down, its release lost: the
            // letter's key goes first, or nothing would ever let go of it.
            if (down && slot >= 0 && IsLetterKey(charKeys_[slot])) {
                LetGo(charKeys_[slot]);
                charKeys_[slot] = 0;
            }
            if (!BuildScanKeyInput(code, down, &input)) { return false; }
            trackedKey = kHeldByScan | code;
            trackedDown = down;
            break;
        }
        case kInputText: {
            // UTF-16 code units, a character at a time as unicode keystrokes:
            // both halves of an emoji in the one SendInput. See keys.h.
            bool typed = true;
            size_t at = 0;
            while (at < length) {
                INPUT keys[4];
                int count = 0;
                const size_t used = BuildTextCharInput(body, length, at, keys, &count);
                if (used == 0) { break; }
                at += used;
                if (count > 0 && SendTagged((UINT) count, keys, sizeof(INPUT)) != (UINT) count) {
                    typed = false;
                }
            }
            NoteMacPress();
            return typed;
        }
        default:
            return false;
    }
    const bool sent = SendTagged(1, &input, sizeof(INPUT)) == 1;
    if (sent) {
        // For telling a window the Mac opened from one the PC's own user did:
        // see follow.h.
        if (trackedDown && (trackedKey != 0 || trackedButton != 0)) { NoteMacPress(); }
        if (trackedKey != 0) { TrackKey(trackedKey, trackedDown); }
        if (trackedButton != 0) {
            const unsigned char bit = (unsigned char) (1u << (trackedButton - 1));
            buttonsDown_ = trackedDown ? (unsigned char) (buttonsDown_ | bit)
                                       : (unsigned char) (buttonsDown_ & ~bit);
        }
        // Pressed again, or let go of after all: no release is owed for it
        // any more. A retry left owed would let go of a key held down anew.
        if (trackedKey != 0) {
            for (int i = 0; i < owedKeysCount_; ++i) {
                if (owedKeys_[i] == trackedKey) {
                    owedKeys_[i] = owedKeys_[--owedKeysCount_];
                    break;
                }
            }
        }
        if (trackedButton != 0) {
            owedButtons_ = (unsigned char) (owedButtons_ & ~(1u << (trackedButton - 1)));
        }
    } else if (!trackedDown) {
        // A release refused is owed, not forgotten; see RetryOwedReleases.
        if (trackedKey != 0 && owedKeysCount_ < 256) {
            bool already = false;
            for (int i = 0; i < owedKeysCount_; ++i) {
                if (owedKeys_[i] == trackedKey) { already = true; break; }
            }
            if (!already) { owedKeys_[owedKeysCount_++] = trackedKey; }
        }
        if (trackedButton != 0) {
            owedButtons_ = (unsigned char) (owedButtons_ | (1u << (trackedButton - 1)));
        }
    }
    return sent;
}

uint32_t InputInjector::Apply(const unsigned char* plaintext, size_t length) {
    if (length < 4 || plaintext[0] != 0x30) {
        return acked_.load();
    }
    if (owedKeysCount_ > 0 || owedButtons_ != 0) {
        RetryOwedReleases();
    }
    // Each event needs at least a 4-byte sequence, kind, and body-length byte,
    // so the count cannot honestly exceed this; ignore an implausible one.
    const int count =
        (std::min)(static_cast<int>(plaintext[1]), static_cast<int>((length - 4) / 6));
    // A Mac since 11-03 says nothing below this datagram's first sequence will
    // come again (see MediaClient.inputFloorFlag): those are done, applied or
    // not, and the acknowledgement may step over them. An older Mac sends 0.
    if ((plaintext[2] & kInputFloorFlag) != 0 && count > 0 && length >= 10) {
        const uint32_t first = (uint32_t) smt::ReadBE(plaintext + 4, 4);
        if (first > floor_) { floor_ = first; }
    }
    size_t at = 4;
    for (int i = 0; i < count && at + 6 <= length; ++i) {
        const uint32_t seq = (uint32_t) smt::ReadBE(plaintext + at, 4);
        const unsigned char kind = plaintext[at + 4];
        const size_t bodyLen = plaintext[at + 5];
        const unsigned char* body = plaintext + at + 6;
        at += 6 + bodyLen;
        if (at > length) {
            break;
        }

        // Deduplicate. The client repeats deliberately -- a lost key-up is a key
        // that stays down -- so a repeat is the normal case and must be cheap
        // and silent, not a warning.
        //
        // The window is only ASKED here. It used to be written here as well,
        // before the event had been applied, so an event with a body too short
        // for its kind, or one whose SendInput was rejected, was recorded as
        // seen and then acknowledged like any other. The Mac deletes an
        // acknowledged event: it keeps a tail of 32 and stops repeating 300 ms
        // after the last new event, so the event was gone from both machines and
        // a key-up lost that way left the key down with nothing to release it.
        // Recording now happens below, after ApplyOne has had its attempt.
        // Below the floor is given up on: one that arrives late -- reordered
        // behind the datagram that said so -- is not applied after its time.
        if (seq < floor_ || seen_.SeenOrTooOld(seq)) {
            duplicates_.fetch_add(1);
            continue;
        }

        // RECORDED WHETHER OR NOT IT APPLIED. A failure used to be left out of
        // the window so the next copy could try again -- but the failures that
        // happen are not the kind a retry fixes. A malformed body is malformed
        // in every copy, and a SendInput refused because an elevated window
        // has focus is refused for as long as it has. Meanwhile an unrecorded
        // sequence is a hole the contiguous acknowledgement can never step
        // over, so one bad event froze the ack for the rest of the session and
        // every later event was repeated until the Mac's 300 ms give-up, for
        // ever. The retry it bought was at most those same 300 ms. Counted, so
        // the stats line says when input is being dropped on the floor.
        //
        // An event overtaken by a newer one for the same key or button is
        // recorded too, and counted with the duplicates: see keys.h.
        if (!HoldEventIsNewest(holdOrder_, HoldTarget(kind, body, bodyLen), seq)) {
            duplicates_.fetch_add(1);
        } else if (ApplyOne(kind, body, bodyLen)) {
            applied_.fetch_add(1);
        } else {
            failed_.fetch_add(1);
        }

        seen_.Record(seq);
    }

    // The acknowledgement is the highest CONTIGUOUS sequence: the client stops
    // repeating an event only when the host says it has everything up to it,
    // and a gap has to hold that line or the missing event is never repeated.
    //
    // Counted UP FROM WHAT WAS LAST ACKNOWLEDGED, which starts at zero, rather
    // than down from the highest sequence seen. Counting down made the top of
    // the window into evidence about everything beneath it, and there is none:
    // a session whose first datagram to survive the network carried seq 3
    // answered "I have everything up to 1" about an event that had never reached
    // this machine, and the Mac then deleted it. Counting up can only ever step
    // over a sequence this injector has applied itself, so every number it
    // reports is one it has actually earned -- and the same rule holds the line
    // when a long blackout slides the window past a gap: `behind` runs off the
    // end of the window, the ack stops there and stays there.
    //
    // A stuck acknowledgement costs repetition, which is cheap -- the client
    // resends its eight newest events every 10 ms, with the releases it still
    // owes for up to five seconds, and every one of them is still applied here
    // exactly once. A wrong one costs an event that both ends have
    // forgotten and neither applied, which for a key-up means a key held down
    // until the session ends.
    //
    // Not wrap-aware, nor needs to be: see `seen_` in input.h.
    uint32_t acked = acked_.load();
    // Everything below the floor is done; see above.
    if (floor_ > 0 && acked < floor_ - 1) {
        acked = floor_ - 1;
    }
    while (seen_.started && acked < seen_.highest) {
        const uint64_t behind = seen_.highest - (acked + 1);
        if (behind >= 1024) { break; }
        if (!((seen_.bits[behind / 64] >> (behind % 64)) & 1)) { break; }
        ++acked;
    }
    acked_.store(acked);
    return acked;
}

void InputInjector::Reset() {
    seen_ = {};
    floor_ = 0;
    acked_.store(0);
    applied_.store(0);
    duplicates_.store(0);
    failed_.store(0);
    holdOrder_ = HoldOrder{};
    // Asked afresh each session: the PC's Caps Lock may have been changed at
    // the PC since the last one.
    capsLock_ = CapsLockBelief{};
    for (uint32_t& key : charKeys_) { key = 0; }
}

int InputInjector::CharSlot(uint16_t code) {
    const unsigned prefix = code >> 8;
    const unsigned scan = code & 0xFF;
    if ((prefix != 0 && prefix != 0xE0) || scan == 0 || scan >= 0x80) { return -1; }
    return (int) ((prefix ? 0x80 : 0) | scan);
}

uint32_t InputInjector::LetterKeyFor(int slot, uint16_t code, WCHAR letter) {
    // The layout of the window the shortcut goes to, as in PressCharKey.
    const HWND front = GetForegroundWindow();
    const HKL layout = GetKeyboardLayout(front ? GetWindowThreadProcessId(front, nullptr) : 0);
    const SHORT vkScan = VkKeyScanExW(letter, layout);
    const WORD vkScanCode = vkScan == -1
        ? (WORD) 0 : (WORD) MapVirtualKeyExW((UINT) (vkScan & 0xFF), MAPVK_VK_TO_VSC, layout);
    uint32_t holding = charKeys_[slot];
    // A character typed whole holds nothing.
    if (holding == kCharTyped) { holding = 0; }
    if (holding == 0 && IsHeld(kHeldByScan | code)) { holding = kHeldByScan | code; }
    const LetterPress next = DecideLetterPress(code, letter, vkScan, vkScanCode, holding);
    if (next.letGo != 0) { LetGo(next.letGo); }
    charKeys_[slot] = 0;
    return next.press;
}

bool InputInjector::IsHeld(uint32_t key) const {
    for (int i = 0; i < keysDownCount_; ++i) {
        if (keysDown_[i] == key) { return true; }
    }
    return false;
}

void InputInjector::LetGo(uint32_t key) {
    // Not down any more -- ReleaseAll let go of it -- so nothing to do.
    if (!IsHeld(key)) { return; }
    INPUT up{};
    if (!KeyUpInput(key, &up)) { return; }
    if (SendTagged(1, &up, sizeof(INPUT)) == 1) {
        TrackKey(key, false);
        return;
    }
    for (int i = 0; i < owedKeysCount_; ++i) {
        if (owedKeys_[i] == key) { return; }
    }
    if (owedKeysCount_ < 256) { owedKeys_[owedKeysCount_++] = key; }
}

bool InputInjector::PressCharKey(int slot, const unsigned char* chars, size_t length,
                                 bool capsOn) {
    WCHAR units[2] = {};
    int unitCount = 0;
    for (size_t at = 0; at + 1 < length && unitCount < 2; at += 2) {
        units[unitCount++] = (WCHAR) smt::ReadBE(chars + at, 2);
    }
    // One character only: a lone half of a pair, or two that are not one,
    // say nothing that could be typed.
    const bool pair = unitCount == 2 && units[0] >= 0xD800 && units[0] <= 0xDBFF
                   && units[1] >= 0xDC00 && units[1] <= 0xDFFF;
    if (unitCount == 2 && !pair) { unitCount = 1; }
    if (unitCount == 0 || (unitCount == 1 && units[0] >= 0xD800 && units[0] <= 0xDFFF)) {
        return false;
    }

    // The layout of the window the keys go to, as the PC's own keyboard
    // would type in it.
    const HWND front = GetForegroundWindow();
    const HKL layout = GetKeyboardLayout(front ? GetWindowThreadProcessId(front, nullptr) : 0);
    SHORT vkScan = unitCount == 1 ? VkKeyScanExW(units[0], layout) : (SHORT) -1;
    const UINT vk = vkScan == -1 ? 0 : (UINT) (vkScan & 0xFF);
    const WORD vkScanCode = vk == 0 ? 0 : (WORD) MapVirtualKeyExW(vk, MAPVK_VK_TO_VSC, layout);
    // A dead key here -- ´ on a Spanish PC, ' on US-International -- would
    // wait for the next key instead of typing: the character goes whole.
    if (vk != 0 && (MapVirtualKeyExW(vk, MAPVK_VK_TO_CHAR, layout) & 0x80000000u) != 0) {
        vkScan = -1;
    }
    // Which Shift types it with Caps Lock as it is: Caps Lock turns some keys'
    // Shift around -- letters, a French PC's number row -- and not others,
    // like a German PC's ß. Asked of the layout itself, both ways; neither
    // giving the character, it goes whole.
    if (vkScan != -1) {
        const unsigned states = ((unsigned) vkScan >> 8) & 0xFF;
        bool found = false;
        for (int flip = 0; flip < 2 && !found; ++flip) {
            const bool shift = ((states & 1) != 0) != (flip == 1);
            BYTE keys[256] = {};
            if (shift) { keys[VK_SHIFT] = keys[VK_LSHIFT] = 0x80; }
            if (states & 2) { keys[VK_CONTROL] = keys[VK_LCONTROL] = 0x80; }
            if (states & 4) { keys[VK_MENU] = keys[VK_LMENU] = 0x80; }
            if (capsOn) { keys[VK_CAPITAL] = 0x01; }
            WCHAR typed[4] = {};
            // 0x4: leave the keyboard's own state, dead keys included, alone.
            const int got = ToUnicodeEx(vk, vkScanCode, keys, typed, 4, 0x4, layout);
            if (got == 1 && typed[0] == units[0]) {
                vkScan = (SHORT) ((vkScan & 0xFF) | ((states & ~1u) | (shift ? 1u : 0u)) << 8);
                found = true;
            }
        }
        if (!found) { vkScan = -1; }
    }
    unsigned held = 0;
    const struct { int vk; unsigned bit; } sides[] = {
        {VK_LSHIFT, kHeldLShift}, {VK_RSHIFT, kHeldRShift},
        {VK_LCONTROL, kHeldLControl}, {VK_RCONTROL, kHeldRControl},
        {VK_LMENU, kHeldLAlt}, {VK_RMENU, kHeldRAlt},
    };
    for (const auto& side : sides) {
        if (GetAsyncKeyState(side.vk) & 0x8000) { held |= side.bit; }
    }
    // A repeat that now means another key -- focus went to a window with a
    // layout of its own -- lets go of the first before pressing the second.
    const uint32_t before = charKeys_[slot];
    if (before != 0 && before != kCharTyped
        && (vkScan == -1 || (uint32_t) (vkScan & 0xFF) != before)) {
        if (IsLetterKey(before)) {
            LetGo(before);
        } else {
            INPUT up = VirtualKeyInput((WORD) before, false);
            if (SendTagged(1, &up, sizeof(INPUT)) == 1) { TrackKey(before, false); }
        }
        charKeys_[slot] = 0;
    }

    INPUT keys[32];
    WORD pressed = 0;
    // Caps Lock is already in the Shift chosen above.
    const int count = BuildCharKeyPress(units, unitCount, vkScan, vkScanCode, held, false,
                                        false, keys, &pressed);
    if (count == 0 || SendTagged((UINT) count, keys, sizeof(INPUT)) != (UINT) count) {
        return false;
    }
    if (pressed != 0) {
        // Held like a key sent by virtual key, so ReleaseAll lets go of it,
        // and no longer owed a release refused before it went down again.
        TrackKey(pressed, true);
        for (int i = 0; i < owedKeysCount_; ++i) {
            if (owedKeys_[i] == pressed) {
                owedKeys_[i] = owedKeys_[--owedKeysCount_];
                break;
            }
        }
        charKeys_[slot] = pressed;
    } else {
        charKeys_[slot] = kCharTyped;
    }
    return true;
}

void InputInjector::MatchCapsLock(bool wanted) {
    const uint64_t now = GetTickCount64();
    if (!CapsLockPressNeeded(capsLock_, CapsLockIsOn, wanted, now)) {
        return;
    }
    INPUT toggle[2];
    BuildCapsLockToggle(toggle);
    // Believed only once Windows has taken both halves. Refused -- an
    // elevated window has the foreground -- the next key asks again.
    if (SendTagged(2, toggle, sizeof(INPUT)) == 2) {
        CapsLockNoted(capsLock_, wanted, now);
    }
}

void InputInjector::TrackKey(uint32_t key, bool down) {
    if (down) {
        if (keysDownCount_ < 256) {
            bool already = false;
            for (int i = 0; i < keysDownCount_; ++i) {
                if (keysDown_[i] == key) { already = true; break; }
            }
            if (!already) { keysDown_[keysDownCount_++] = key; }
        }
    } else {
        for (int i = 0; i < keysDownCount_; ++i) {
            if (keysDown_[i] == key) {
                keysDown_[i] = keysDown_[--keysDownCount_];
                break;
            }
        }
    }
}

bool InputInjector::KeyUpInput(uint32_t key, INPUT* up) {
    *up = INPUT{};
    if (key & kHeldByScan) {
        // Released the way it was pressed: by scan code, or by whatever
        // BuildScanKeyInput chose for it.
        return BuildScanKeyInput((uint16_t) (key & 0xFFFF), false, up);
    }
    if (BuildLetterKeyInput(key, false, up)) { return true; }
    *up = VirtualKeyInput((WORD) key, false);
    return true;
}

INPUT InputInjector::ButtonUpInput(int index) {
    static const DWORD ups[5] = {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEUP,
                                 MOUSEEVENTF_RIGHTUP, MOUSEEVENTF_XUP,
                                 MOUSEEVENTF_XUP};
    INPUT up{};
    up.type = INPUT_MOUSE;
    up.mi.dwFlags = ups[index];
    if (index >= 3) { up.mi.mouseData = index == 3 ? XBUTTON1 : XBUTTON2; }
    return up;
}

void InputInjector::RetryOwedReleases() {
    int kept = 0;
    for (int i = 0; i < owedKeysCount_; ++i) {
        const uint32_t key = owedKeys_[i];
        bool held = false;
        for (int k = 0; k < keysDownCount_; ++k) {
            if (keysDown_[k] == key) { held = true; break; }
        }
        // No longer held -- ReleaseAll let go of it -- so nothing owed.
        if (!held) { continue; }
        INPUT up{};
        if (KeyUpInput(key, &up) && SendTagged(1, &up, sizeof(INPUT)) == 1) {
            TrackKey(key, false);
            Log("[input] a release Windows refused earlier went through");
            continue;
        }
        owedKeys_[kept++] = key;
    }
    owedKeysCount_ = kept;
    for (int i = 0; i < 5; ++i) {
        const unsigned char bit = (unsigned char) (1u << i);
        if (!(owedButtons_ & bit)) { continue; }
        if (!(buttonsDown_ & bit)) {
            owedButtons_ = (unsigned char) (owedButtons_ & ~bit);
            continue;
        }
        INPUT up = ButtonUpInput(i);
        if (SendTagged(1, &up, sizeof(INPUT)) == 1) {
            buttonsDown_ = (unsigned char) (buttonsDown_ & ~bit);
            owedButtons_ = (unsigned char) (owedButtons_ & ~bit);
        }
    }
}

void InputInjector::ReleaseAll() {
    // A release Windows refuses -- an elevated window, Task Manager say, has
    // the foreground -- stays held and owed, rather than forgotten: the
    // injector outlives the session, so Stop() and the next session's first
    // input retry it (RetryOwedReleases). Cleared regardless, nothing ever
    // tried again, and Ctrl and Shift stayed down at the PC's own keyboard.
    // Until a Mac connects again it is still down: nothing retries between
    // sessions.
    int held = 0;
    int owed = 0;
    for (int i = 0; i < keysDownCount_; ++i) {
        const uint32_t key = keysDown_[i];
        INPUT up{};
        if (!KeyUpInput(key, &up) || SendTagged(1, &up, sizeof(INPUT)) == 1) {
            continue;
        }
        keysDown_[held++] = key;
        owedKeys_[owed++] = key;
    }
    if (held > 0) {
        Log("[input] Windows refused %d key release(s); retried with the next input", held);
    }
    keysDownCount_ = held;
    owedKeysCount_ = owed;

    unsigned char buttons = 0;
    for (int i = 0; i < 5; ++i) {
        const unsigned char bit = (unsigned char) (1u << i);
        if (!(buttonsDown_ & bit)) { continue; }
        INPUT up = ButtonUpInput(i);
        if (SendTagged(1, &up, sizeof(INPUT)) != 1) { buttons = (unsigned char) (buttons | bit); }
    }
    buttonsDown_ = buttons;
    owedButtons_ = buttons;
}

}  // namespace solstream::media
