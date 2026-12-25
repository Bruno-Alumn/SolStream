#include "lan_address.h"

// winsock2 before windows.h, or the two declare the same structures and
// collide; iphlpapi needs both.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include "util.h"

namespace solstream {

std::string PickLanAddress(const std::vector<LanAdapter>& adapters, const std::string& routed) {
    const LanAdapter* best = nullptr;
    std::string best_address;
    for (const LanAdapter& adapter : adapters) {
        if (!adapter.up || !adapter.wired_or_wifi || !adapter.gateway
            || !(adapter.hardware || adapter.hyper_v_switch)) {
            continue;
        }
        // Of a card with several, the one Windows itself uses.
        std::string address;
        for (const std::string& one : adapter.addresses) {
            if (one == routed) {
                address = one;
                break;
            }
            if (address.empty() && one.rfind("169.254.", 0) != 0) {  // DHCP did not answer
                address = one;
            }
        }
        if (address.empty()) {
            continue;
        }
        const auto better = [&] {
            if (adapter.hardware != best->hardware) {
                return adapter.hardware;
            }
            if ((address == routed) != (best_address == routed)) {
                return address == routed;
            }
            return adapter.metric < best->metric;
        };
        if (!best || better()) {
            best = &adapter;
            best_address = address;
        }
    }
    return best ? best_address : routed;
}

std::string LanAddress(const std::string& routed) {
    ULONG size = 16 * 1024;
    std::vector<unsigned char> buffer;
    ULONG result = ERROR_BUFFER_OVERFLOW;
    // The list can grow between asking its size and reading it; a second try
    // with the size it then asks for is the documented answer.
    for (int attempt = 0; attempt < 3 && result == ERROR_BUFFER_OVERFLOW; ++attempt) {
        buffer.resize(size);
        result = GetAdaptersAddresses(
            AF_INET, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER
                         | GAA_FLAG_INCLUDE_GATEWAYS,
            nullptr, reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buffer.data()), &size);
    }
    if (result != NO_ERROR) {
        return routed;
    }
    std::vector<LanAdapter> adapters;
    for (auto* adapter = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buffer.data()); adapter;
         adapter = adapter->Next) {
        LanAdapter facts;
        facts.up = adapter->OperStatus == IfOperStatusUp;
        facts.wired_or_wifi = adapter->IfType == IF_TYPE_ETHERNET_CSMACD
                           || adapter->IfType == IF_TYPE_IEEE80211;
        facts.gateway = adapter->FirstGatewayAddress != nullptr;
        facts.metric = adapter->Ipv4Metric;
        if (!facts.up || !facts.wired_or_wifi || !facts.gateway) {
            continue;
        }
        MIB_IF_ROW2 row{};
        row.InterfaceLuid = adapter->Luid;
        // The adapters VPNs install say they are Ethernet; none has a card.
        facts.hardware = GetIfEntry2(&row) == NO_ERROR
                      && row.InterfaceAndOperStatusFlags.HardwareInterface;
        facts.hyper_v_switch =
            adapter->Description
            && FoldCase(adapter->Description).find(L"hyper-v virtual ethernet")
                   != std::wstring::npos;
        for (auto* unicast = adapter->FirstUnicastAddress; unicast; unicast = unicast->Next) {
            const sockaddr* address = unicast->Address.lpSockaddr;
            char text[INET_ADDRSTRLEN] = {0};
            if (address && address->sa_family == AF_INET
                && unicast->DadState == IpDadStatePreferred
                && inet_ntop(AF_INET, &reinterpret_cast<const sockaddr_in*>(address)->sin_addr,
                             text, sizeof(text)) != nullptr) {
                facts.addresses.push_back(text);
            }
        }
        adapters.push_back(std::move(facts));
    }
    return PickLanAddress(adapters, routed);
}

}  // namespace solstream
