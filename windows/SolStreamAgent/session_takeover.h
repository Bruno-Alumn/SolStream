// session_takeover.h — letting a Mac back into the session it left behind.
//
// The host serves one Mac at a time, and it learns that a Mac has gone only
// when the socket says so. A Mac whose network changes under it -- Wi-Fi to
// Ethernet, a new address after waking, a Wi-Fi drop long enough for its
// heartbeat to time out -- leaves a socket behind that no FIN ever closes, and
// the session stays counted until the 30-second idle timeout runs out. The Mac
// reconnects two seconds after it noticed, so it used to be turned away as
// "already streaming to another Mac" by its own dead session.
//
// A Mac that says who it is -- a random id it keeps per install and sends with
// its auth proof -- may now take that session over, once the session has
// missed a heartbeat. A Mac that says nothing, which is every Mac built before
// this, is never let in over anybody and never has its session taken.
//
// The wait is there because the id is the install's, and a second copy of the
// app on the same Mac shares it. But the usual asker is the very connection
// whose own socket died, and it had cancelled that socket before it knocked:
// there is nothing live to protect. So a Mac may name its connection as well,
// by a random value it keeps through every reconnect of that one connection
// and gives to no other, and a knock that names the connection holding the
// session has it at once.
//
// The same request lets a paired Mac past a connection that sits in the one
// place and has proved nothing: another Mac waiting on its token sheet, or
// anything else that opened the port and stayed.
//
// These are the parts of that decision that need no socket, so they can be
// tested.

#pragma once

#include <string>
#include <vector>

namespace solstream {

/// How long the session must have been silent before its own Mac may take it
/// over, when the Mac cannot show that it is the same connection coming back.
///
/// The Mac pings every ten seconds, with a second's leeway, so a session
/// silent for this long has missed a heartbeat. Anything shorter could end the
/// live connection of a second copy of the app on the same Mac, and the two
/// would then take the session from each other for ever.
constexpr unsigned long long kTakeoverSilenceMs = 15000;

/// Whether `id` has the shape a Mac's client id has: 32 lowercase hex digits.
/// Anything else is treated as no id at all.
bool IsClientId(const std::string& id);

/// Pushes a Mac says it understands, as bits. A Mac reads a push it doesn't
/// know as the reply to whatever request it has waiting -- there are no
/// request ids -- and every reply after it then goes to the request before
/// its own, for the life of the connection. So a push newer than the oldest
/// Mac still about goes only to a Mac that listed it when it proved the
/// token.
constexpr long kPushTitle = 1;
constexpr long kPushAttention = 2;
constexpr long kPushOpenUrl = 4;
constexpr long kPushFileOffer = 8;
constexpr long kPushFullScreen = 16;
/// {"type":"inputBlocked","reason":"secureDesktop"|"elevated"|"","app":…}:
/// the Mac's input cannot reach the PC now, and why -- or "" once it can.
constexpr long kPushInputBlocked = 32;
/// {"type":"windowOpened","id":…,"parent":…,"pid":…,"owned":…,"x","y","w","h",
/// "title"}: a window the streamed application opened, which follows the held
/// window `parent` (see follow.h) -- and `closed` with its id once it goes,
/// while the Mac has not taken it on with `place`, `lock` or `topmost`.
constexpr long kPushWindowOpened = 64;
/// {"type":"displaysChanged"}: a display moved, changed size, came or went.
/// The Mac asks for `displays` and sees whether its own is where it was.
constexpr long kPushDisplaysChanged = 128;
/// {"type":"keyboardElsewhere","by":…}: a window that is not the streamed
/// app's has the keyboard on the PC, so what is typed at the Mac goes there --
/// or "" once it does not. See keyboard_holder.h.
constexpr long kPushKeyboardElsewhere = 256;
/// {"type":"resized","id":…,"w":…,"h":…}: a streamed window that can't be
/// resized changed its size itself, to that client area. See own_size.h.
constexpr long kPushResized = 512;

/// The bits for the auth line's "pushes": names separated by spaces or
/// commas; unknown names are ignored. Nothing for a Mac that sent none.
long PushFeaturesFrom(const std::string& names);

/// What a takeover proof is the HMAC of, keyed with the pairing token:
///
///     "SolStream agent takeover v1" || challenge || cnonce || client id
///
/// A label of its own, so a takeover proof can never stand in for an auth
/// proof or the other way round; and the id inside it, so a proof made for one
/// id cannot be replayed with another.
std::vector<unsigned char> TakeoverProofMessage(const std::vector<unsigned char>& challenge,
                                                const std::vector<unsigned char>& cnonce,
                                                const std::string& client_id);

/// The same for a Mac that names its connection too:
///
///     "SolStream agent takeover v2" || challenge || cnonce || client id
///                                   || session
///
/// A label of its own again, so neither proof can be passed off as the other:
/// a session added to a v1 request, or taken out of a v2 one, on the way here
/// leaves a proof that matches nothing.
std::vector<unsigned char> TakeoverSessionProofMessage(
    const std::vector<unsigned char>& challenge, const std::vector<unsigned char>& cnonce,
    const std::string& client_id, const std::string& session);

/// HmacSha256 (util.h) under the name the tests know it by.
std::vector<unsigned char> TakeoverHmac(const std::vector<unsigned char>& key,
                                        const std::vector<unsigned char>& data);

/// Whether `proof_hex` is the takeover proof for these values under the token,
/// compared in constant time. False for anything malformed: a challenge or
/// nonce that is not 32 bytes, a proof that is not 32, an id of the wrong shape
/// or an empty token.
bool TakeoverProofMatches(const std::string& token_hex, const std::string& challenge_hex,
                          const std::string& cnonce_hex, const std::string& client_id,
                          const std::string& proof_hex);

/// The same for the proof that names the connection. False as well for a
/// session of the wrong shape, which is that of a client id.
bool TakeoverSessionProofMatches(const std::string& token_hex, const std::string& challenge_hex,
                                 const std::string& cnonce_hex, const std::string& client_id,
                                 const std::string& session, const std::string& proof_hex);

/// Whether a knock comes from the connection that holds the session, so that
/// the holder's socket is one the Mac has already given up.
///
/// - Parameter session: what the takeover request named, empty if nothing.
/// - Parameter holder_session: what the holder's auth line named, empty if
///   nothing. Two that named nothing are not the same connection.
/// - Parameter offered_at: when the knock was offered the takeover.
/// - Parameter holder_since: when the holder proved the token.
///
/// The times are for a request that was a long while on its way. A Mac opens
/// one socket after another, never two at once, so a holder that proved the
/// token after this knock was offered anything is the newer of the two, and
/// it is the knock that was given up. That one waits like any other.
bool SameConnection(const std::string& session, const std::string& holder_session,
                    unsigned long long offered_at, unsigned long long holder_since);

/// What is known about when the session's Mac was last heard from.
///
/// Two things say so. The serving thread reads what the Mac sends, but not
/// while it is inside a command -- a launch waits up to a minute for its
/// window -- and the Mac's pings pile up unread on the socket meanwhile. So a
/// knock looks at how much is waiting unread as well, and a count that has
/// grown since the last look is the Mac heard from just now. A count that
/// has not grown says nothing: those bytes may have sat there since long
/// before the Mac's network went.
struct HolderHearing {
    /// When the serving thread last read something the Mac sent while the
    /// thread was waiting for it, by GetTickCount64.
    unsigned long long heard_at = 0;
    /// How much was waiting unread when last looked at, and when that last
    /// grew.
    unsigned long long unread = 0;
    unsigned long long unread_grew_at = 0;
};

/// A fresh hearing for a session that has just been authenticated at `now`.
HolderHearing HeardFresh(unsigned long long now);

/// The serving thread has read from the socket, and `left` bytes are still
/// waiting behind what it read.
///
/// `sent_by` is the latest the bytes it read can be said to have been sent:
/// now, for bytes that arrived while it was waiting, and the moment it went
/// into the last command for bytes that were already waiting when it came
/// out. Bytes that piled up during a long command are old by the time they
/// are read, and stamping them with the time of reading would restart the
/// silence of a Mac whose network went in the middle of that command.
void HearingRead(HolderHearing& hearing, unsigned long long sent_by, unsigned long long left);

/// How long the session has been silent, as a knock sees it at `now` with
/// `unread` bytes waiting on the session's socket. Records the look.
unsigned long long HearingSilentMs(HolderHearing& hearing, unsigned long long unread,
                                   unsigned long long now);

/// What to do with a Mac asking to take over the session.
enum class TakeoverVerdict {
    /// It is the Mac that holds the session, and the session has gone quiet or
    /// is this very connection's own; or there is no longer a session to hold.
    /// End it and let this one in.
    Take,
    /// It is the same Mac, but its session was heard from within
    /// kTakeoverSilenceMs. Tell it so; it tries again shortly.
    NotYet,
    /// Somebody else holds the session -- a Mac with another id, or one that
    /// gave none. Refused, and said to be refused for good.
    Another,
    /// The request proved nothing. Answered like any knock on a busy host,
    /// saying nothing about who holds the session.
    Refused,
};

/// The decision, from what the request proved and what is known about the
/// session it wants.
/// - Parameter holder_present: whether an authenticated session still exists.
/// - Parameter holder_id: the id that session's Mac gave, empty if none.
/// - Parameter holder_silent_ms: how long since that session last sent anything.
/// - Parameter same_connection: what SameConnection says. It spares the wait
///   and nothing else: the proof and the id are asked for all the same.
TakeoverVerdict DecideTakeover(bool proof_ok, const std::string& client_id,
                               bool holder_present, const std::string& holder_id,
                               unsigned long long holder_silent_ms,
                               bool same_connection = false);

/// How long a connection may hold the place, having proved nothing, before a
/// Mac that has proved the token may have it.
///
/// A paired Mac answers the greeting with its proof by itself, a round trip
/// after it is let in. This is room for that, so that two paired Macs arriving
/// together do not put each other out; what is still silent after it is waiting
/// for a person, or for nothing.
constexpr unsigned long long kOccupantGraceMs = 2000;

/// What a Mac that has been granted the place does while it waits for it.
enum class PlaceWait {
    /// Whoever is in it is leaving, or has only just arrived.
    Wait,
    /// It is held by a connection that has proved nothing in its time: end it.
    Retire,
    /// Somebody proved the token meanwhile. The session is theirs.
    Lost,
};

/// The decision, asked again on every look at the place: who is in it changes
/// while the Mac waits.
/// - Parameter holder_present: whether an authenticated session exists.
/// - Parameter holder_retiring: whether a takeover has already ended it.
/// - Parameter occupant_present: whether an unauthenticated connection has the
///   place. Never with a holder: there is one place.
/// - Parameter occupant_since: when that connection got it.
PlaceWait DecidePlaceWait(bool holder_present, bool holder_retiring, bool occupant_present,
                          unsigned long long occupant_since, unsigned long long now);

}  // namespace solstream
