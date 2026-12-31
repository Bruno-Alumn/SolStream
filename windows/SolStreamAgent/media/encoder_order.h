// encoder_order.h — which of a PC's encoders are tried, and in what order.
//
// Only the first one Windows listed used to be, and nothing tied it to the
// graphics card the capture is on. On a PC with two -- a laptop's integrated
// and discrete, a desktop with both in use -- the first can be the other
// card's, which cannot read the capture's textures; and one that would not
// open ended the stream with a second encoder in the same PC never asked.
//
// Windows' own order is kept wherever there is nothing to choose by, so a PC
// whose first encoder is on the capture's card gets that one, as before.
//
// Header-only, with no Windows in it, so the updater's test program can check
// it without a Media Foundation encoder.

#pragma once

#include <algorithm>
#include <cstddef>
#include <string>
#include <vector>

namespace solstream::media {

/// Which of a PC's encoders may be opened.
enum class EncoderChoice {
    Any,
    /// Software is left out while there is hardware to try: for a rebuild after
    /// a driver reset, where hardware that will not open is usually hardware
    /// that is not back yet.
    WaitForHardware,
    /// Hardware opened and failed when it was gone back to; see PassPlan.
    SoftwareOnly,
};

struct EncoderCandidate {
    bool hardware = false;
    /// Windows listed it when asked for the encoders of the capture's adapter.
    bool listedForAdapter = false;
    /// Its maker's PCI vendor id, 0 when it does not say. See EncoderVendor.
    unsigned vendor = 0;
};

/// The PCI vendor id in an encoder's vendor attribute, "VEN_10DE"; 0 for
/// anything else, Qualcomm's "VEN_QCOM" among it.
inline unsigned EncoderVendor(const std::wstring& attribute) {
    if (attribute.size() != 8 || attribute.compare(0, 4, L"VEN_") != 0) {
        return 0;
    }
    unsigned vendor = 0;
    for (size_t i = 4; i < attribute.size(); ++i) {
        const wchar_t c = attribute[i];
        unsigned digit = 0;
        if (c >= L'0' && c <= L'9') {
            digit = (unsigned) (c - L'0');
        } else if (c >= L'A' && c <= L'F') {
            digit = (unsigned) (c - L'A') + 10;
        } else if (c >= L'a' && c <= L'f') {
            digit = (unsigned) (c - L'a') + 10;
        } else {
            return 0;
        }
        vendor = vendor * 16 + digit;
    }
    return vendor;
}

/// The indices of `candidates` in the order to try them: the hardware ones on
/// the capture's adapter, the other hardware ones, then software -- each in the
/// order given. `adapterVendor` is the vendor id of the capture's adapter, 0
/// when unknown.
///
/// `choice` can leave some of them out; see EncoderChoice.
inline std::vector<size_t> EncoderOrder(const std::vector<EncoderCandidate>& candidates,
                                        unsigned adapterVendor,
                                        EncoderChoice choice = EncoderChoice::Any) {
    bool anyHardware = false, anyListed = false;
    for (const EncoderCandidate& c : candidates) {
        anyHardware = anyHardware || c.hardware;
        anyListed = anyListed || (c.hardware && c.listedForAdapter);
    }
    const auto rank = [&](size_t i) {
        const EncoderCandidate& c = candidates[i];
        if (!c.hardware) { return 2; }
        // Another maker's is not on this adapter, whatever was listed. The
        // maker alone decides only when nothing was: two cards of one maker
        // share it.
        const bool known = c.vendor != 0 && adapterVendor != 0;
        if (known && c.vendor != adapterVendor) { return 1; }
        return (c.listedForAdapter || (!anyListed && known)) ? 0 : 1;
    };
    std::vector<size_t> order;
    for (size_t i = 0; i < candidates.size(); ++i) {
        const bool wanted = candidates[i].hardware
            ? choice != EncoderChoice::SoftwareOnly
            : choice != EncoderChoice::WaitForHardware || !anyHardware;
        if (wanted) { order.push_back(i); }
    }
    std::stable_sort(order.begin(), order.end(),
                     [&](size_t a, size_t b) { return rank(a) < rank(b); });
    return order;
}

}  // namespace solstream::media
