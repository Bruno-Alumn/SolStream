// keys.h — how a key the Mac sends by position becomes a keystroke here.
//
// The Mac used to name every key by the Windows virtual key that sits at that
// spot on a US keyboard, and Windows reads a virtual key by its LABEL in this
// PC's own layout. So on a German PC the key marked Z arrived as VK_Y and typed
// 'y', and on a French one A typed 'q' -- even with the same layout on both
// machines. A scan code names the physical key instead, and Windows then does
// exactly what it does for a keyboard plugged into this PC: this PC's layout
// decides the character, and a game reading scan codes sees the key that was
// pressed.
//
// Kept apart from input.cpp, which owns the session's state and calls
// SendInput, so that the decisions can be tested without injecting anything.
// updater_tests.cpp carries their tests, and all this file needs from the media
// path is in smt.h: byte order and the replay window.

#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>

#include "smt.h"

namespace solstream::media {

/// The scan-code half of a key event: a set-1 make code, with 0xE0 in the high
/// byte for an extended key -- 0xE04B is the arrow left of the keypad, 0x004B
/// the keypad's 4.
///
/// Turned into the one INPUT that presses (`down`) or releases that key. False
/// for a code that names no key this can press: a prefix other than none or
/// 0xE0, a zero, or a break code.
///
/// Almost every key goes in as KEYEVENTF_SCANCODE, so this PC's layout decides
/// what it means. A few do not, because there it is the Mac's meaning that is
/// wanted and no position on a PC keyboard is sure to carry it:
///
///   - Control (0x1D, and 0xE01D on the right) goes in as VK_LCONTROL and
///     VK_RCONTROL. The Mac's Command arrives as Control for what Control
///     does, and some layouts put another key at its place: Korean's 101-key
///     Type 1 has Hanja on the right one, so right-Command-C opened the Hanja
///     window instead of copying.
///   - The keypad's digits and point go in by virtual key. A Mac keypad has no
///     Num Lock and always types digits, while the same scan codes on a PC
///     with Num Lock off are Home, End and the arrows.
///   - The keypad's '=' (0x59) and the JIS keypad's comma (0x7E), which a
///     PC keypad does not have, go in as the character. 0x7E is a keypad
///     key only a Brazilian layout makes a character of -- its keypad's '.',
///     which a Mac reports as this same code -- and there it goes in by its
///     scan code; on a Japanese or US one it typed nothing, and is a ','.
///     Which of the two is decided as the key goes down, and its release
///     follows.
///   - The JIS keyboard's Kana (0xF2, LANG1) and Eisu (0xF1, LANG2) go in as
///     VK_IME_ON and VK_IME_OFF, which switch the IME on and off: the keys a
///     Japanese PC keyboard does that with are not on an Apple one.
bool BuildScanKeyInput(uint16_t code, bool down, INPUT* out);

// ── Text ─────────────────────────────────────────────────────────────────────
//
// What the Mac cannot send as a key: an emoji or symbol picked from its
// Character Viewer, dictation, and keystrokes another program typed into the
// stream window, which carry their text rather than a real key. A
// `kInputText` body is UTF-16 code units, big-endian, and each character goes
// in as KEYEVENTF_UNICODE, which Windows turns into VK_PACKET and WM_CHAR
// whatever this PC's layout is.

/// The keystrokes that type the character starting at byte `at` of a text
/// body of `length` bytes: a press and a release for each of its code units,
/// in `out`, with how many in `count`. Returns how many bytes it took, or zero
/// at the end of the body.
///
/// A character outside the Basic Multilingual Plane -- most emoji -- is two
/// code units, a surrogate pair, and both halves come back together, so the
/// caller sends them in one SendInput and nothing typed at the PC can land
/// between them and leave each half alone. A half without its other half, or
/// a stray odd byte, takes its bytes and types nothing (`count` zero): it
/// would only reach the application as garbage.
size_t BuildTextCharInput(const unsigned char* body, size_t length, size_t at,
                          INPUT out[4], int* count);

// ── A key the Mac sent with its character ───────────────────────────────────
//
// By position alone, a Mac set to one layout and a PC set to another disagree
// about what a key types: the Spanish Mac's Ñ key is where a US PC has ';', and
// it typed ';'. So a Mac whose host says "scancodes" 2 or more sends, with a
// key that types a character in Desktop mode, the character its own layout
// made. Here that character is typed by the key that makes it on THIS PC's
// layout -- VK_OEM_PLUS for '=', Shift and 2 for '@' on a US PC -- with Shift,
// Control and Alt set as that key needs them for the moment it goes down and
// put back after, so the key is still a key: an application's shortcut on it
// works, and it is held for as long as the Mac's key is. A character no key
// on this layout types -- the Ñ on a US PC, an é the Mac composed from a dead
// key -- goes in as KEYEVENTF_UNICODE instead, with Control and Alt lifted
// around it so it is a character, not a shortcut.

/// The modifier keys held here, one bit per side, as `BuildCharKeyPress` takes
/// them.
enum : unsigned {
    kHeldLShift = 0x01, kHeldRShift = 0x02,
    kHeldLControl = 0x04, kHeldRControl = 0x08,
    kHeldLAlt = 0x10, kHeldRAlt = 0x20,
};

/// A key nothing on a keyboard sends, pressed and released between Alt going
/// down and coming up, so that Windows does not take the pair for a tap of Alt
/// and open the window's menu.
constexpr WORD kVkMaskKey = 0xE8;

/// The keystrokes that type `units` (one character: one code unit, or a
/// surrogate pair as two) for a key going down, into `out`; returns how many.
///
/// `vkScan` is what VkKeyScanExW said for the character on this PC's layout,
/// -1 for none; `vkScanCode` the scan code of its virtual key there. `held` is
/// the kHeld* bits down now, `capsOn` whether Caps Lock is, and `isAlpha`
/// whether the character is a letter, which Caps Lock turns Shift around for.
/// In `pressedVk` comes the virtual key left down, to be let go of with the
/// Mac's key, or 0 when the character was typed whole as unicode.
int BuildCharKeyPress(const WCHAR* units, int unitCount, SHORT vkScan, WORD vkScanCode,
                      unsigned held, bool capsOn, bool isAlpha, INPUT out[32],
                      WORD* pressedVk);

// ── A shortcut the Mac sent with its letter ─────────────────────────────────
//
// By position alone, a shortcut is whatever letter THIS PC's layout has at the
// key's place: from a French Mac, Command-A is the key marked Q on a US PC, and
// closed the application instead of selecting all. So a Mac whose host says
// "scancodes" 3 or more sends, with a letter pressed under Command or Control
// in Desktop mode, the letter that key is on the Mac: a-z, as one UTF-16 unit
// where a character goes, with kModifierNamesKey set in the modifiers byte.
//
// The letter says which key, and nothing is typed. The key that is that letter
// on the layout of the window in front goes down alone, by virtual key, with
// Shift, Control and Alt left exactly as the Mac's own events have them. Where
// the layout has no such key without Shift -- Cyrillic, Greek -- the key goes
// by position as it always did, which there is the same shortcut: those
// layouts keep Windows' letters at their US places. So it does where the key
// that types the letter is not the letter's to Windows: the 'i' key of a
// Turkish keyboard is VK_OEM_7, and Ctrl+I is the key beside it.
//
// Digits, punctuation and every other key still go by position, as does
// everything in Gaming mode, and everything from an older Mac.

/// The modifiers byte's bit saying that what follows names the key to press,
/// not a character to type. Only on a `kInputKeyScan` press.
constexpr unsigned char kModifierNamesKey = 0x20;

/// A key held down here, as the injector remembers it: a virtual key alone; or
/// a scan code marked with this, for a key pressed by position; or a letter's
/// virtual key with the scan code it went down with above `kHeldLetterShift`,
/// so that its release is of that same key whatever the layout is by then.
constexpr uint32_t kHeldByScan = 0x10000;
constexpr unsigned kHeldLetterShift = 20;
/// Whether a held key is one pressed for its letter.
constexpr bool IsLetterKey(uint32_t key) { return (key >> kHeldLetterShift) != 0; }

/// What pressing a shortcut's letter does: the key to let go of first, or 0,
/// and the key to press, both as above.
struct LetterPress {
    uint32_t letGo = 0;
    uint32_t press = 0;
};

/// The key a shortcut's `letter`, sent with the key at `code`, goes down as.
///
/// `vkScan` is what VkKeyScanExW said for the letter on the layout of the
/// window in front, -1 for none, and `vkScanCode` the scan code of its virtual
/// key there. `holding` is what this same Mac key already has down here, or 0:
/// a repeat, or a press whose release was lost, may now be another key, because
/// the window in front has changed, and then the first is let go of.
LetterPress DecideLetterPress(uint16_t code, WCHAR letter, SHORT vkScan, WORD vkScanCode,
                              uint32_t holding);

/// The one INPUT that presses or releases a key pressed for its letter. False
/// for any other held key.
bool BuildLetterKeyInput(uint32_t key, bool down, INPUT* out);

// ── Caps Lock ────────────────────────────────────────────────────────────────
//
// Caps Lock is a toggle, and the Mac used to keep it in step by sending a
// press whenever its own changed, on top of a guess at what the PC's was. One
// press lost -- sent before the session was running, or to a PC whose Caps Lock
// had been set at the PC -- and the two were inverted for good: every later
// press flipped both. So a scan-code key event carries the Mac's Caps Lock
// STATE in its modifiers byte, and this side presses Caps Lock only when the
// PC's differs, just before a key goes down. A lost event then costs nothing:
// the next key brings the two back together.

/// The modifiers byte's Caps Lock bit, on a `kInputKeyScan` event.
constexpr unsigned char kModifierCapsLock = 0x10;

/// Caps Lock's own scan code. From the Mac it is not a press to pass on but a
/// report that its Caps Lock has changed, carrying the new state like any
/// other key event; it is answered by bringing the PC's into line.
constexpr uint16_t kScanCapsLock = 0x3A;

/// What this side believes the PC's Caps Lock is, and since when.
struct CapsLockBelief {
    bool known = false;
    bool on = false;
    uint64_t atMs = 0;
};

/// How long a belief is trusted over asking Windows again.
///
/// Not for the cost of asking. Windows answers from the input queue of the
/// window taking the keys, which learns of a press only when that window reads
/// it -- so asked just after this side pressed Caps Lock, it can still say the
/// old state, and pressing again on that answer would put the inversion back.
/// A second is far longer than any window that is reading its input takes,
/// and short enough that Caps Lock changed at the PC itself is noticed by the
/// next word typed.
constexpr uint64_t kCapsLockTrustMs = 1000;

/// Whether Windows has to be asked before the belief can be acted on.
bool CapsLockNeedsReading(const CapsLockBelief& belief, uint64_t nowMs);

/// Record the PC's Caps Lock: what Windows said, or what a press from here has
/// just made it.
void CapsLockNoted(CapsLockBelief& belief, bool on, uint64_t nowMs);

/// Whether Caps Lock has to be pressed for the PC's to be `wanted`.
///
/// `read` asks Windows, and is asked only when the belief needs it. It answers
/// nothing when it cannot be asked -- see CapsLockIsOn in input.cpp -- and then
/// nothing is pressed and nothing believed, so the next key asks again. After
/// a press that Windows took, the caller notes `wanted` as what the PC now is.
bool CapsLockPressNeeded(CapsLockBelief& belief,
                         const std::function<std::optional<bool>()>& read,
                         bool wanted, uint64_t nowMs);

/// The press and release that toggle Caps Lock.
///
/// By virtual key rather than by Caps Lock's scan code: on a Japanese layout
/// the key at that place is 英数, which switches the IME and leaves Caps Lock
/// as it was, and every key typed would go on trying to fix it.
void BuildCapsLockToggle(INPUT out[2]);

// ── One key's events in order ────────────────────────────────────────────────
//
// The host applies an event the first time any copy of it arrives, whatever
// came before, so two datagrams that swap places on the way -- a Wi-Fi roam,
// a relay switch -- can put a key's events in the wrong order. The Mac carries
// the last event of each key, a release say, for up to five seconds while the PC
// has not acknowledged it, and stops soon after the next one; a datagram from before that press
// arriving after it let go of the key the hand had gone back to. So each key
// and button keeps the sequence of its newest event applied, and an older one
// for the same key or button is passed over: it has been overtaken.

/// What a key or button event presses or lets go of: its kind in the high
/// half and its key or button in the low, so a key by virtual key and the
/// same key by scan code differ, as they do on the Mac. Zero for an event
/// that holds nothing -- a move, a scroll, text -- or one too short to say.
uint32_t HoldTarget(unsigned char kind, const unsigned char* body, size_t length);

/// How many keys and buttons have their order kept. More than every key a
/// keyboard has, by virtual key and by scan code, and every button.
constexpr int kHoldOrderSlots = 512;

/// The sequence of the newest event applied for each key and button. Bounded:
/// a key not seen for longest makes way when it is full. Cleared each session,
/// with the sequence numbers.
struct HoldOrder {
    uint32_t target[kHoldOrderSlots] = {};
    uint32_t seq[kHoldOrderSlots] = {};
    int count = 0;
};

/// Whether the event with sequence `seq` for `target` is newer than any
/// applied for it, which notes it as the newest; false for one overtaken.
/// True for an event that holds nothing (`target` zero), which is not noted.
bool HoldEventIsNewest(HoldOrder& order, uint32_t target, uint32_t seq);

// ── One datagram's events ────────────────────────────────────────────────────

/// Goes through an input datagram and decides, for each event in it, whether
/// it is applied now, is a repeat, or has been given up on -- and from that
/// what is acknowledged to the Mac. The packet is laid out in input.h; an
/// event is as long as its own length byte says, so a text or a key with its
/// character is found by walking there and in no other way.
///
/// What applying one means is the caller's. Here because this is what decides
/// whether a key-up is ever applied, and input.cpp builds only with MSVC.
///
/// The receive thread's, but for the four counts, which any thread may read.
class InputWalk {
public:
    /// Whether a datagram is one of input, with its header whole.
    static bool IsBatch(const unsigned char* plaintext, size_t length) {
        return length >= 4 && plaintext[0] == smt::kTypeInput;
    }

    /// Call `apply(kind, body, bodyLength)` for each event not seen before, in
    /// the order they lie in the datagram; it says whether the event was
    /// applied. Returns the acknowledgement; see InputInjector::Apply.
    template <typename ApplyEvent>
    uint32_t Apply(const unsigned char* plaintext, size_t length, ApplyEvent&& apply) {
        if (!IsBatch(plaintext, length)) {
            return acked_.load();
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
            // Recording now happens below, after `apply` has had its attempt.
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
            // recorded too, and counted with the duplicates: see HoldOrder.
            if (!HoldEventIsNewest(holdOrder_, HoldTarget(kind, body, bodyLen), seq)) {
                duplicates_.fetch_add(1);
            } else if (apply(kind, body, bodyLen)) {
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
        // Not wrap-aware, nor needs to be: see `seen_`.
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

    /// Forget everything; see InputInjector::Reset.
    void Reset() {
        seen_ = {};
        floor_ = 0;
        acked_.store(0);
        applied_.store(0);
        duplicates_.store(0);
        failed_.store(0);
        holdOrder_ = HoldOrder{};
    }

    uint32_t Acknowledged() const { return acked_.load(); }
    uint64_t Applied() const { return applied_.load(); }
    uint64_t Duplicates() const { return duplicates_.load(); }
    uint64_t Failed() const { return failed_.load(); }

private:
    std::atomic<uint32_t> acked_{0};
    std::atomic<uint64_t> applied_{0};
    std::atomic<uint64_t> duplicates_{0};
    std::atomic<uint64_t> failed_{0};

    /// A 1024-slot window of sequence numbers already applied: the replay
    /// window a layer below, for the same reason -- repeats must be free, and
    /// an event must never be applied twice. Only the receive thread touches
    /// it; Reset runs with that thread joined.
    ///
    /// The 32-bit sequence is compared as a plain number here, in the
    /// acknowledgement and in HoldOrder, with no wrap handling, and that is a
    /// bound rather than an oversight: the Mac spends one sequence per event and
    /// starts again at 1 every session, so wrapping takes 2^32 events in one
    /// unbroken session -- 49 days of a thousand events a second, and the Mac
    /// sends far fewer. Past it, input would stop until the next session.
    smt::ReplayWindow seen_;
    /// The lowest sequence the Mac may still send: see Apply. Receive thread.
    uint32_t floor_ = 0;
    static constexpr unsigned char kInputFloorFlag = 0x01;
    /// Each key's and button's newest event applied, so an older one that
    /// arrives after it is passed over. Cleared with the above.
    HoldOrder holdOrder_;
};

}  // namespace solstream::media
