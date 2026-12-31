import XCTest
import VideoToolbox

/// A real picture for a test to send.
enum H264Keyframe {
    /// One H.264 keyframe, as Annex B.
    static func make() throws -> Data {
        var made: VTCompressionSession?
        VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720,
                                   codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                   imageBufferAttributes: nil, compressedDataAllocator: nil,
                                   outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        let session = try XCTUnwrap(made)
        defer { VTCompressionSessionInvalidate(session) }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        var sample: CMSampleBuffer?
        VTCompressionSessionEncodeFrame(session, imageBuffer: try XCTUnwrap(buffer),
                                        presentationTimeStamp: .zero, duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { _, _, s in sample = s }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let coded = try XCTUnwrap(sample)
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(coded))
        let code = Data([0, 0, 0, 1])
        var out = Data()
        for index in 0..<2 {
            var set: UnsafePointer<UInt8>?, size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &set,
                parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            out += code + Data(bytes: try XCTUnwrap(set), count: size)
        }
        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(coded))
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes)
        var at = 0
        while at + 4 <= bytes.count {
            let size = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
            out += code + Data(bytes[at + 4..<at + 4 + size])
            at += 4 + size
        }
        return out
    }
}
