// send_to_mac.h — files sent from the PC to the Mac.
//
// "Send to Mac" in Explorer's right-click menu starts `SolStream.exe
// --send-to-mac <file>`, which hands the path to the running host. The host
// offers the file to the signed-in Mac -- only to one that says it
// understands offers -- and the Mac fetches it, a chunk at a time, into its
// Downloads\SolStream. Only a file offered that way can be fetched, by the
// number its offer was given: the Mac never names a path on the PC.

#pragma once

#include <cstdint>
#include <string>

namespace solstream {

/// Why `path` can't be sent, in words for the person who asked, or empty
/// when it can: it has to be a file, not a folder, of at most
/// kMaxUploadBytes, that this account can open while whatever else has it
/// open does. Asked by the click before the host is, and by the host
/// again when it makes the offer.
std::string FileOfferRefusal(const std::wstring& path, unsigned long long* size = nullptr);

/// Offer `path` (a file, not a folder, at most kMaxUploadBytes) to the Mac.
/// Its offer number, or 0 with `error` saying why not -- to the person who
/// asked -- and `full` set when the reason is that 16 are already open.
/// Offers expire after half an hour.
uint64_t AddFileOffer(const std::wstring& path, std::string& error, bool* full = nullptr);

/// The push that tells the Mac about offer `id`: its name and size.
std::string FileOfferJson(uint64_t id);

/// The reply to `{"cmd":"download","id":N,"offset":O}`: up to
/// kTransferChunkBytes of the offered file from O, or `ok:false` with a
/// `message` for the person who sent it. Refused once the file is not the one
/// offered as it was then -- another file, a new size, saved since -- and the
/// offer withdrawn with it, as it is when the file is gone. The last
/// chunk frees the offer's slot, and can be asked for again until the offer
/// expires, should its answer be lost. Each chunk served gives its offer and every later
/// one another half hour, so neither a slow transfer of a large file nor the
/// files queued behind it run out of time.
std::string DownloadJson(long long id, long long offset);

/// Close offer `id`: the Mac gave up on it (`"cancel":1`), or it was never
/// told of it. Its slot is free again at once.
void ForgetFileOffer(uint64_t id);

/// For the tests: the milliseconds offers are timed by; null for the system's.
void SetOfferClock(unsigned long long (*clock)());

/// Whether a click that the running host answered with `answer` (see
/// SendFileToRunningHost) and that could not send is refused for a reason
/// every file of the same selection shares: no host, no Mac, no room for
/// more offers. Explorer starts one copy of this program per selected file,
/// and each would otherwise say the same thing in a box of its own. Not 3,
/// the host turning down this file in particular.
constexpr bool SendRefusalIsShared(int answer) {
    return answer != 1 && answer != 3;
}

/// True for the first copy in this logon session to ask about `what`, and
/// for as long as that copy runs false for every other: the one that says it
/// while the rest stay quiet. True too when Windows cannot say, so that a
/// refusal is never said by nobody.
bool FirstToSay(const std::wstring& what);

/// The "Send to Mac" item on every file's right-click menu, machine-wide, as
/// the install is. Logged, never fatal.
void RegisterSendToMac(const std::wstring& exe);
void RemoveSendToMac();

}  // namespace solstream
