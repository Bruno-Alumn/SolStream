// lan_address.h -- the address of this PC's to type on a Mac at home.
//
// The window shows one address. Asked of the routing table alone it was a
// VPN's whenever one that carries everything was on -- WireGuard, OpenVPN, a
// Tailscale exit node -- which no Mac on the home network can reach. The
// network the Mac is on is the one the PC's own card is on.

#pragma once

#include <string>
#include <vector>

namespace solstream {

/// One network adapter, as much of it as the choice takes.
struct LanAdapter {
    std::vector<std::string> addresses;  ///< its IPv4 addresses, as text
    bool up = false;
    bool wired_or_wifi = false;  ///< says it is one; some VPNs' say so too
    bool hardware = false;    ///< Windows says a real card is behind it
    /// Hyper-V's switch over a real card, which then has no address itself.
    bool hyper_v_switch = false;
    bool gateway = false;
    unsigned long metric = 0;  ///< Windows prefers the lower
};

/// The address to show: `routed`, the one Windows leaves the PC by, when that
/// is a real card's with a gateway; else such a card's first; else one of Hyper-V's
/// switches' with a gateway; else `routed`, whatever it is.
std::string PickLanAddress(const std::vector<LanAdapter>& adapters, const std::string& routed);

/// PickLanAddress over this PC's adapters.
std::string LanAddress(const std::string& routed);

}  // namespace solstream
