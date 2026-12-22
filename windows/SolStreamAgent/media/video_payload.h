// video_payload.h — how many bytes of a picture go in one video datagram.
//
// Every picture used to be cut into 1432-byte fragments, which with the
// 16-byte video header, SMT's 24 bytes and the 28 of IPv4 and UDP make a
// 1500-byte packet: right for Ethernet and Wi-Fi. Tailscale's interface has an
// MTU of 1280, as other VPNs on the PC have less than 1500, and there Windows
// split every full datagram into two IP fragments. The tunnel carried about
// twice the packets, the pacer counted one where the path carried two, and a
// datagram was lost when either half was -- each loss a frozen picture until a
// keyframe came.
//
// The fragment is sized to the interface the Mac is reached through instead.
// The Mac reassembles by byte offset and takes a fragment of any length
// (VideoReassembly.swift), so nothing changes for it and nothing is
// negotiated. This sees only the PC's own interface: a smaller MTU further
// along the path -- PPPoE, a VPN on the router -- is not known here, and those
// datagrams are split as before.
//
// Header-only and with no Windows in it, so the test program can check it.

#pragma once

namespace solstream::media {

/// The video header at the front of each fragment's plaintext.
constexpr int kVideoHeader = 16;
/// What one video datagram carries besides the picture's bytes: IPv4 and UDP
/// (28), SMT's header and tag (24), and the video header. session.cpp checks
/// it against smt.h.
constexpr int kVideoDatagramOverhead = 28 + 24 + kVideoHeader;
/// The fragment for a 1500-byte MTU, which is also the most SMT's plaintext
/// has room for.
constexpr int kMaxVideoPayload = 1500 - kVideoDatagramOverhead;   // 1432
/// The fragment for a 576-byte MTU, the least any IPv4 host must accept. An
/// interface that claims less is not believed.
constexpr int kMinVideoPayload = 576 - kVideoDatagramOverhead;    // 508

/// The picture bytes per datagram for an interface MTU of `mtu`, or the
/// 1500-byte fragment when it is 0: not known.
constexpr int VideoPayloadForMtu(unsigned long mtu) {
    if (mtu == 0 || mtu >= 1500) { return kMaxVideoPayload; }
    if (mtu <= 576) { return kMinVideoPayload; }
    return (int) mtu - kVideoDatagramOverhead;
}

}  // namespace solstream::media
