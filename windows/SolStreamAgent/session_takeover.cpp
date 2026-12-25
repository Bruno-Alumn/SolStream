// session_takeover.cpp — see session_takeover.h.

#include "session_takeover.h"

#include "util.h"

namespace solstream {

bool IsClientId(const std::string& id) {
    if (id.size() != 32) {
        return false;
    }
    for (const char c : id) {
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) {
            return false;
        }
    }
    return true;
}

long PushFeaturesFrom(const std::string& names) {
    long features = 0;
    size_t at = 0;
    while (at < names.size()) {
        const size_t end = names.find_first_of(" ,", at);
        const std::string name =
            names.substr(at, end == std::string::npos ? std::string::npos : end - at);
        if (name == "title") {
            features |= kPushTitle;
        } else if (name == "attention") {
            features |= kPushAttention;
        } else if (name == "openURL") {
            features |= kPushOpenUrl;
        } else if (name == "fileOffer") {
            features |= kPushFileOffer;
        } else if (name == "fullScreen") {
            features |= kPushFullScreen;
        } else if (name == "inputBlocked") {
            features |= kPushInputBlocked;
        } else if (name == "windowOpened") {
            features |= kPushWindowOpened;
        } else if (name == "displaysChanged") {
            features |= kPushDisplaysChanged;
        } else if (name == "keyboardElsewhere") {
            features |= kPushKeyboardElsewhere;
        } else if (name == "resized") {
            features |= kPushResized;
        }
        if (end == std::string::npos) {
            break;
        }
        at = end + 1;
    }
    return features;
}

std::vector<unsigned char> TakeoverProofMessage(const std::vector<unsigned char>& challenge,
                                                const std::vector<unsigned char>& cnonce,
                                                const std::string& client_id) {
    static const char kLabel[] = "SolStream agent takeover v1";
    std::vector<unsigned char> message(kLabel, kLabel + sizeof(kLabel) - 1);
    message.insert(message.end(), challenge.begin(), challenge.end());
    message.insert(message.end(), cnonce.begin(), cnonce.end());
    message.insert(message.end(), client_id.begin(), client_id.end());
    return message;
}

std::vector<unsigned char> TakeoverSessionProofMessage(
    const std::vector<unsigned char>& challenge, const std::vector<unsigned char>& cnonce,
    const std::string& client_id, const std::string& session) {
    static const char kLabel[] = "SolStream agent takeover v2";
    std::vector<unsigned char> message(kLabel, kLabel + sizeof(kLabel) - 1);
    message.insert(message.end(), challenge.begin(), challenge.end());
    message.insert(message.end(), cnonce.begin(), cnonce.end());
    // Both of one fixed length, so no two pairs run together the same way.
    message.insert(message.end(), client_id.begin(), client_id.end());
    message.insert(message.end(), session.begin(), session.end());
    return message;
}

std::vector<unsigned char> TakeoverHmac(const std::vector<unsigned char>& key,
                                        const std::vector<unsigned char>& data) {
    return HmacSha256(key, data);
}

bool TakeoverProofMatches(const std::string& token_hex, const std::string& challenge_hex,
                          const std::string& cnonce_hex, const std::string& client_id,
                          const std::string& proof_hex) {
    const std::vector<unsigned char> key = FromHex(token_hex);
    const std::vector<unsigned char> challenge = FromHex(challenge_hex);
    const std::vector<unsigned char> cnonce = FromHex(cnonce_hex);
    const std::vector<unsigned char> proof = FromHex(proof_hex);
    if (key.empty() || challenge.size() != 32 || cnonce.size() != 32 || proof.size() != 32
        || !IsClientId(client_id)) {
        return false;
    }
    return ProofMatchesHmac(key, TakeoverProofMessage(challenge, cnonce, client_id), proof);
}

bool TakeoverSessionProofMatches(const std::string& token_hex, const std::string& challenge_hex,
                                 const std::string& cnonce_hex, const std::string& client_id,
                                 const std::string& session, const std::string& proof_hex) {
    const std::vector<unsigned char> key = FromHex(token_hex);
    const std::vector<unsigned char> challenge = FromHex(challenge_hex);
    const std::vector<unsigned char> cnonce = FromHex(cnonce_hex);
    const std::vector<unsigned char> proof = FromHex(proof_hex);
    if (key.empty() || challenge.size() != 32 || cnonce.size() != 32 || proof.size() != 32
        || !IsClientId(client_id) || !IsClientId(session)) {
        return false;
    }
    return ProofMatchesHmac(
        key, TakeoverSessionProofMessage(challenge, cnonce, client_id, session), proof);
}

bool SameConnection(const std::string& session, const std::string& holder_session,
                    unsigned long long offered_at, unsigned long long holder_since) {
    // Strictly before: in the same tick there is no saying which came first.
    return IsClientId(session) && session == holder_session && holder_since < offered_at;
}

TakeoverVerdict DecideTakeover(bool proof_ok, const std::string& client_id,
                               bool holder_present, const std::string& holder_id,
                               unsigned long long holder_silent_ms, bool same_connection) {
    // Before anything about the holder is consulted: a knock that cannot prove
    // the token learns nothing from the answer, not even whose session it is.
    if (!proof_ok) {
        return TakeoverVerdict::Refused;
    }
    if (!IsClientId(client_id)) {
        return TakeoverVerdict::Another;
    }
    // The session ended while the request was on its way. The slot is free, or
    // about to be, and a Mac that has proved the token may have it -- which is
    // what it would have been told had it knocked a moment later.
    if (!holder_present) {
        return TakeoverVerdict::Take;
    }
    // A Mac that gave no id is never somebody else's to end: every Mac built
    // before this one is such a Mac, and its session must stay as safe as it
    // always was.
    if (holder_id.empty() || holder_id != client_id) {
        return TakeoverVerdict::Another;
    }
    // Heard from lately, but only by this same connection's last socket, which
    // it gave up before it knocked: nothing live is ended.
    if (holder_silent_ms < kTakeoverSilenceMs && !same_connection) {
        return TakeoverVerdict::NotYet;
    }
    return TakeoverVerdict::Take;
}

HolderHearing HeardFresh(unsigned long long now) {
    HolderHearing hearing;
    hearing.heard_at = now;
    return hearing;
}

void HearingRead(HolderHearing& hearing, unsigned long long sent_by, unsigned long long left) {
    if (sent_by > hearing.heard_at) {
        hearing.heard_at = sent_by;
    }
    // What is left is the baseline the next knock measures growth from. Left
    // at the count before the read, a command that piled up the same number of
    // bytes again would look as if nothing had arrived.
    hearing.unread = left;
}

unsigned long long HearingSilentMs(HolderHearing& hearing, unsigned long long unread,
                                   unsigned long long now) {
    // Growth since the last look, or since the last read. A first look that
    // finds anything waiting counts too: those bytes came after the last read,
    // at a moment this side cannot know, and taking it as now puts the
    // takeover at most kTakeoverSilenceMs after this knock -- where taking it
    // as long ago would end a live Mac's session in the middle of a launch.
    if (unread > hearing.unread) {
        hearing.unread_grew_at = now;
    }
    hearing.unread = unread;
    const unsigned long long last =
        hearing.heard_at > hearing.unread_grew_at ? hearing.heard_at : hearing.unread_grew_at;
    // Never subtracted the other way round: a wrapped difference would be an
    // enormous silence, which is exactly the answer that ends a session.
    return now > last ? now - last : 0;
}

PlaceWait DecidePlaceWait(bool holder_present, bool holder_retiring, bool occupant_present,
                          unsigned long long occupant_since, unsigned long long now) {
    if (holder_present) {
        return holder_retiring ? PlaceWait::Wait : PlaceWait::Lost;
    }
    // Compared this way round, as in HearingSilentMs: a wrapped difference
    // would end a connection that has only just arrived.
    if (occupant_present && now > occupant_since && now - occupant_since >= kOccupantGraceMs) {
        return PlaceWait::Retire;
    }
    return PlaceWait::Wait;
}

}  // namespace solstream
