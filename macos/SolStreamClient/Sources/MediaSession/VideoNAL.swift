// VideoNAL.swift — the two video codecs, and reading their NAL unit headers.
//
// H.264 is what every host has always sent. HEVC is offered in `media open` as
// `"videoCodecs":"hevc,h264"` and the host answers with the one it chose in
// `"videoCodec"`; a host that answers nothing predates the choice and sends
// H.264. See docs/transport-smt1.md. The host reads its own pictures with the
// same rules, in windows/SolStreamAgent/media/video_codec.h.

import Foundation

public enum VideoCodec: String, Sendable, CaseIterable {
    case h264, hevc

    /// For the log and the settings: "H.264", "HEVC".
    public var title: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }
}

/// NAL unit types, for whichever codec a stream is in.
///
/// An H.264 NAL header is one byte, the type in its low five bits. An HEVC one
/// is two, the type in bits 1-6 of the first. The same byte means different
/// things in each -- H.264's SPS, 0x67, read as HEVC is type 51 -- so a stream
/// is only ever read as the codec the host said it was sending.
public enum VideoNAL {
    /// What one NAL unit is for, as far as decoding needs to know.
    public enum Role: Equatable, Sendable {
        /// H.264's SPS and PPS; HEVC's VPS, SPS and PPS.
        case parameterSet
        /// A slice of a picture decoding can start from: H.264's IDR, HEVC's
        /// IRAP pictures.
        case keyframeSlice
        /// Any other slice.
        case slice
        /// SEI, delimiters, filler: nothing the decoder needs.
        case other
    }

    /// The bytes a header takes, and so the least a NAL unit can be.
    public static func headerLength(_ codec: VideoCodec) -> Int {
        codec == .hevc ? 2 : 1
    }

    /// The type in the header that starts with `first`.
    public static func type(_ codec: VideoCodec, first: UInt8) -> Int {
        codec == .hevc ? Int((first >> 1) & 0x3F) : Int(first & 0x1F)
    }

    public static func role(_ codec: VideoCodec, type: Int) -> Role {
        switch codec {
        case .h264:
            switch type {
            case 7, 8: return .parameterSet
            case 5: return .keyframeSlice
            case 1...4: return .slice
            default: return .other
            }
        case .hevc:
            switch type {
            case 32, 33, 34: return .parameterSet
            // BLA_W_LP, BLA_W_RADL, BLA_N_LP, IDR_W_RADL, IDR_N_LP, CRA_NUT.
            // Nothing after any of them refers to a picture before it -- the
            // host sends no B-frames, so a CRA has no leading pictures to
            // skip -- which makes each one an IDR as far as the hold and the
            // reassembly are concerned.
            case 16...21: return .keyframeSlice
            case 0...31: return .slice
            default: return .other
            }
        }
    }

    /// Whether this Annex B picture is one decoding can start from, decided
    /// by its first slice: every slice of a picture is the same kind, so a
    /// P-frame is read only as far as its own first slice header.
    public static func isKeyframe(_ codec: VideoCodec, annexB: Data) -> Bool {
        for unit in splitAnnexB(annexB) where unit.count >= headerLength(codec) {
            switch role(codec, type: type(codec, first: annexB[unit.lowerBound])) {
            case .keyframeSlice: return true
            case .slice: return false
            case .parameterSet, .other: continue
            }
        }
        return false
    }

    /// Split an Annex-B byte stream into NAL units, dropping the start codes.
    /// The ranges are indices into `data` itself, so nothing is copied.
    ///
    /// A start code is 00 00 01, or 00 00 00 01 when the byte before it is a
    /// zero that no earlier start code has used. Found by looking for the 01
    /// with `memchr` and checking the bytes before it: this runs over every
    /// picture, and asking each byte in turn whether a start code began there
    /// cost ten times as much.
    public static func splitAnnexB(_ data: Data) -> [Range<Int>] {
        let base = data.startIndex
        return data.withUnsafeBytes { bytes -> [Range<Int>] in
            var units: [Range<Int>] = []
            let count = bytes.count
            guard count > 4, let start = bytes.baseAddress else { return units }

            /// The first start code that begins at or after `from`: where it
            /// begins, and where the unit after it does.
            func nextStartCode(from: Int) -> (begin: Int, end: Int)? {
                var search = from + 2
                while search < count {
                    guard let hit = memchr(start + search, 1, count - search) else { return nil }
                    let one = start.distance(to: UnsafeRawPointer(hit))
                    if bytes[one - 1] == 0 && bytes[one - 2] == 0 {
                        let four = one - 3 >= from && bytes[one - 3] == 0
                        return (four ? one - 3 : one - 2, one + 1)
                    }
                    search = one + 1
                }
                return nil
            }

            guard var code = nextStartCode(from: 0) else { return units }
            while true {
                let nalStart = code.end
                guard let next = nextStartCode(from: nalStart) else {
                    if count > nalStart { units.append((base + nalStart)..<(base + count)) }
                    return units
                }
                if next.begin > nalStart {
                    units.append((base + nalStart)..<(base + next.begin))
                }
                code = next
            }
        }
    }
}
