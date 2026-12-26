import XCTest
import AppKit
import CryptoKit
import VideoToolbox
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// The stream closed as its first picture is decoded.
final class ClosedAtTheFirstPictureTests: XCTestCase {
    private var store: TemporaryPairings?
    override func setUpWithError() throws { store = try TemporaryPairings() }
    override func tearDown() { store = nil }

    /// One H.264 keyframe, as Annex B.
    private func keyframe() throws -> Data {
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

    /// The picture is decoded, and says so to the main thread, while that is
    /// busy with the click on Disconnect.
    func testTheDisplayIsLetSleep() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        let agent = AgentConnection(host: "::1", port: 9)
        let keys = MediaKeys(hostToClient: SymmetricKey(size: .bits256),
                             clientToHost: SymmetricKey(size: .bits256),
                             fixedHostToClient: Data(count: 6), fixedClientToHost: Data(count: 6),
                             sessionId: 1, hostAuth: Data(), clientAuth: Data())
        let session = StreamSession(host: "127.0.0.1", config: StreamConfig(audio: false),
                                    session: .init(keys: keys, port: 9, streaming: true, message: nil))
        app.agent = agent
        app.appWindows = [AppWindow.unshown(agent: agent)]
        app.session = session
        app.wire(session, host: "127.0.0.1", agent: agent)
        session.start()
        let stayAwake = app.stayAwake
        defer { stayAwake.release() }
        stayAwake.hold()

        session.enqueueVideo(try keyframe(), isIdr: true)
        let end = Date().addingTimeInterval(10)
        while session.framesDecoded == 0, Date() < end { usleep(500) }
        XCTAssertEqual(session.framesDecoded, 1)
        app.leaveHost()
        XCTAssertFalse(stayAwake.isHeld, "let go of as the stream closed")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(stayAwake.isHeld, "the display is kept on with no stream")
        XCTAssertNil(app.session)
        XCTAssertTrue(app.appWindows.isEmpty)
    }
}
