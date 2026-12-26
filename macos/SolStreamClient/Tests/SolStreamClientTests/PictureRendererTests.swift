import CoreVideo
import Metal
import VideoToolbox
import XCTest
import MediaSession
@testable import VideoDecoder

/// The decoder's luma and colour planes drawn as RGB: the same RGB VideoToolbox
/// makes of them, which is what the decoder used to be asked for, on every
/// part of a picture a window can show.
final class PictureRendererTests: XCTestCase {
    private let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    // MARK: - Colour

    /// Smooth and sharp, every colour there is, for what a stream can say of
    /// itself: against the standards' formula, and VideoToolbox's conversion.
    func testItMakesTheRGBVideoToolboxMakes() throws {
        for (format, matrix, red, blue) in [
            (video, kCVImageBufferYCbCrMatrix_ITU_R_709_2, 0.2126, 0.0722),
            (video, kCVImageBufferYCbCrMatrix_ITU_R_601_4, 0.299, 0.114),
            (video, kCVImageBufferYCbCrMatrix_ITU_R_2020, 0.2627, 0.0593),
            (full, kCVImageBufferYCbCrMatrix_ITU_R_709_2, 0.2126, 0.0722),
        ] {
            let picture = try planar(192, 128, format, matrix: matrix) { x, y in
                // Colour that varies slowly, with an edge down the middle.
                let edge = x >= 96 ? 60 : 0
                return (40 + (x + y) % 160, 60 + y / 2 + edge, 190 - y / 2 - edge)
            }
            try check(picture, red: red, blue: blue, "\(format) \(matrix)")
        }
    }

    /// Where a colour starts and ends, as in coloured text: at the pixel where
    /// VideoToolbox has it, across and down, wherever the stream says its
    /// colour was taken.
    func testASharpColourStaysWhereVideoToolboxHasIt() throws {
        for site in [kCVImageBufferChromaLocation_Left, kCVImageBufferChromaLocation_Center,
                     kCVImageBufferChromaLocation_TopLeft, nil] {
            for down in [false, true] {
                let picture = try planar(96, 96, video, site: site) { x, y in
                    (120, 128, (down ? y : x) / 6 % 2 == 0 ? 90 : 170)
                }
                try check(picture, red: 0.2126, blue: 0.0722,
                          "\(site as Any), \(down ? "down" : "across")")
            }
        }
    }

    /// Drawn as the formula has it, and as VideoToolbox does -- where that
    /// blends the colour between its samples. On a virtual Mac, as GitHub's
    /// are, it repeats each one over its four pixels, and only that is let off.
    private func check(_ picture: CVPixelBuffer, red: Double, blue: Double, _ what: String,
                       line: UInt = #line) throws {
        let drawn = try draw(picture)
        let (worst, mean) = difference(drawn, formula(picture, red: red, blue: blue, blended: true))
        XCTAssertLessThanOrEqual(worst, 2, what, line: line)
        XCTAssertLessThan(mean, 0.8, what, line: line)
        let theirs = try videoToolboxRGB(picture)
        if difference(theirs, formula(picture, red: red, blue: blue, blended: false)).worst <= 3 {
            return print("VideoToolbox does not blend colour on this Mac; not compared: \(what)")
        }
        let (apart, meanApart) = difference(drawn, theirs)
        XCTAssertLessThanOrEqual(apart, 3, what, line: line)
        XCTAssertLessThan(meanApart, 0.8, what, line: line)
    }

    /// The shaders not built once are built for the next view, and only once.
    func testWhatFailedToBeMadeIsMadeAgain() {
        var tries = 0
        let thing = UntilMade { () -> Int? in
            tries += 1
            return tries < 3 ? nil : tries
        }
        XCTAssertNil(thing.value)
        XCTAssertNil(thing.value)
        XCTAssertEqual(thing.value, 3)
        XCTAssertEqual(thing.value, 3)
        XCTAssertEqual(tries, 3)
    }

    func testBlackWhiteAndGreysAreNeutral() throws {
        for (format, black, white) in [(video, 16, 235), (full, 0, 255)] {
            for luma in [black, (black + white) / 2, white] {
                let pixels = try draw(try planar(16, 16, format) { _, _ in (luma, 128, 128) })
                let expected = Int((Double(luma - black) / Double(white - black) * 255).rounded())
                for value in [pixels.at(5, 5).r, pixels.at(5, 5).g, pixels.at(5, 5).b] {
                    XCTAssertEqual(Int(value), expected, accuracy: 1)
                }
                XCTAssertEqual(pixels.at(5, 5).a, 255)
            }
        }
    }

    /// Below black and above white, as a sharp edge leaves behind: held there,
    /// not wrapped round.
    func testBeyondBlackAndWhiteIsHeld() throws {
        XCTAssertEqual(try draw(try planar(16, 16, video) { _, _ in (0, 128, 128) }).at(3, 3).g, 0)
        XCTAssertEqual(try draw(try planar(16, 16, video) { _, _ in (255, 128, 128) }).at(3, 3).g, 255)
    }

    /// A picture that says nothing of its colour is taken as what the PC sends.
    func testAPictureThatSaysNothingIsBT709() throws {
        let picture = try planar(16, 16, video, matrix: nil) { _, _ in (63, 102, 240) }    // pure red
        let red = try draw(picture).at(4, 4)
        XCTAssertGreaterThan(red.r, 252)
        XCTAssertLessThan(max(red.g, red.b), 3)
        XCTAssertEqual(YCbCr(of: picture), .bt709)
    }

    /// Through the decoder as it is: what goes in as a colour comes out as it.
    func testAStreamKeepsItsColours() throws {
        let frame = try XCTUnwrap(try encodeBars())
        let decoded = expectation(description: "decoded")
        var picture: CVPixelBuffer?
        let decoder = VideoDecoder(codec: .h264) { picture = $0; decoded.fulfill() }
        decoder.decode(frame, isIDR: true)
        wait(for: [decoded], timeout: 20)
        decoder.shutdown()
        let got = try XCTUnwrap(picture)
        XCTAssertTrue([video, full].contains(CVPixelBufferGetPixelFormatType(got)),
                      "converted by the decoder, in a second picture")
        XCTAssertEqual([CVPixelBufferGetWidth(got), CVPixelBufferGetHeight(got)], [1280, 1080])
        let drawn = try draw(got)
        for (index, colour) in Self.bars.enumerated() {
            let pixel = drawn.at(index * 160 + 80, 540)
            for (value, wanted) in zip([pixel.r, pixel.g, pixel.b], [colour.0, colour.1, colour.2]) {
                XCTAssertEqual(Int(value), wanted, accuracy: 6, "bar \(index)")
            }
        }
    }

    // MARK: - The part a window shows

    /// From any corner, odd ones too, where a pixel's colour is shared with
    /// one outside the part: just as in the whole picture.
    func testAPartIsDrawnAsItIsInTheWhole() throws {
        let picture = try planar(64, 48, video) { x, y in (30 + x * 3, 60 + y * 3, 200 - x * 2) }
        let whole = try draw(picture)
        for (x, y, width, height) in [(0, 0, 20, 10), (1, 0, 21, 11), (7, 13, 9, 5), (43, 27, 21, 21)] {
            let part = try draw(picture, x: x, y: y, width: width, height: height)
            // But for a last column or row whose colour is half from beside it.
            let columns = (x + width) % 2 == 0 && x + width < 64 ? width - 1 : width
            let rows = (y + height) % 2 == 0 && y + height < 48 ? height - 1 : height
            for row in 0..<rows {
                for column in 0..<columns where part.at(column, row) != whole.at(x + column, y + row) {
                    return XCTFail("\(column),\(row) of the part at \(x),\(y)")
                }
            }
        }
    }

    /// A target a little larger repeats the part's last row and column: what
    /// comes next in the picture is another window.
    func testBeyondThePartItsEdgeIsRepeated() throws {
        for format in [video, kCVPixelFormatType_32BGRA] {
            let picture = format == video
                ? try planar(64, 48, video) { x, y in (30 + x * 3, 60 + y * 3, 200 - x * 2) }
                : try gradient(64, 48)
            let part = try draw(picture, x: 5, y: 7, width: 21, height: 11)
            let larger = try draw(picture, x: 5, y: 7, width: 21, height: 11, beyond: 2)
            for y in 0..<13 {
                for x in 0..<23 where larger.at(x, y) != part.at(min(x, 20), min(y, 10)) {
                    return XCTFail("\(x),\(y)")
                }
            }
        }
    }

    /// A white window beside a red one takes none of its red, at any edge its
    /// own pixels end on.
    func testAPartTakesNoColourFromBesideIt() throws {
        let picture = try planar(64, 48, video) { x, y in
            x < 20 && y < 20 ? (235, 128, 128) : (63, 102, 240)
        }
        let part = try draw(picture, x: 0, y: 0, width: 20, height: 20, beyond: 2)
        for at in [(19, 0), (0, 19), (21, 21)] {
            XCTAssertEqual(part.at(at.0, at.1), Pixel(b: 255, g: 255, r: 255, a: 255), "\(at)")
        }
    }

    /// An odd size leaves the last column and row with colour of their own.
    func testAnOddSizeIsDrawnToItsEdges() throws {
        let picture = try planar(33, 17, video) { _, _ in (63, 102, 240) }
        let last = try draw(picture).at(32, 16)
        XCTAssertGreaterThan(last.r, 252)
        XCTAssertLessThan(max(last.g, last.b), 3)
    }

    // MARK: - Formats and memory

    func testAPackedPictureIsPassedOnAsItIs() throws {
        XCTAssertEqual(try draw(try gradient(8, 8)).at(3, 5), Pixel(b: 9, g: 15, r: 200, a: 255))
    }

    func testAFormatNobodyAsksForIsNotDrawn() throws {
        let renderer = try XCTUnwrap(PictureRenderer.shared)
        let picture = try buffer(16, 16, kCVPixelFormatType_422YpCbCr8)
        XCTAssertNil(renderer.planes(of: picture, cache: try cache(renderer)))
    }

    /// Drawn and let go of, a picture's memory goes back to the decoder: kept,
    /// each would be tens of megabytes.
    func testPicturesAreLetGoOfOnceDrawn() throws {
        let renderer = try XCTUnwrap(PictureRenderer.shared)
        let cache = try cache(renderer)
        let queue = try XCTUnwrap(renderer.device.makeCommandQueue())
        let target = try target(renderer, 64, 64)
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: video, kCVPixelBufferWidthKey: 64,
            kCVPixelBufferHeightKey: 64, kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ] as CFDictionary, &pool)
        var surfaces = Set<IOSurfaceID>()
        for _ in 0..<60 {
            try autoreleasepool {
                var made: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(pool), &made)
                let picture = try XCTUnwrap(made)
                surfaces.insert(IOSurfaceGetID(try XCTUnwrap(
                    CVPixelBufferGetIOSurface(picture)?.takeUnretainedValue())))
                let planes = try XCTUnwrap(renderer.planes(of: picture, cache: cache))
                let commands = try XCTUnwrap(queue.makeCommandBuffer())
                XCTAssertTrue(renderer.draw(planes, part: CGRect(x: 0, y: 0, width: 64, height: 64),
                                            into: target, with: commands))
                commands.commit()
                commands.waitUntilCompleted()
            }
            CVMetalTextureCacheFlush(cache, 0)
        }
        XCTAssertLessThan(surfaces.count, 10)
    }

    // MARK: - Helpers

    private struct Pixel: Equatable { var b, g, r, a: UInt8 }
    private struct Pixels {
        let width: Int, height: Int, all: [Pixel]
        func at(_ x: Int, _ y: Int) -> Pixel { all[y * width + x] }
    }

    private static let bars = [(235, 235, 235), (255, 0, 0), (0, 255, 0), (0, 0, 255),
                               (255, 200, 0), (0, 128, 255), (128, 0, 128), (20, 20, 20)]

    private func difference(_ a: Pixels, _ b: Pixels) -> (worst: Int, mean: Double) {
        var worst = 0, sum = 0
        for (one, other) in zip(a.all, b.all) {
            for (x, y) in [(one.r, other.r), (one.g, other.g), (one.b, other.b)] {
                worst = max(worst, abs(Int(x) - Int(y)))
                sum += abs(Int(x) - Int(y))
            }
        }
        return (worst, Double(sum) / Double(a.all.count * 3))
    }

    private func buffer(_ width: Int, _ height: Int, _ format: OSType) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, format, [
            kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &made)
        return try XCTUnwrap(made)
    }

    /// A packed picture, each pixel its own.
    private func gradient(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        let picture = try buffer(width, height, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(picture, [])
        defer { CVPixelBufferUnlockBaseAddress(picture, []) }
        let base = CVPixelBufferGetBaseAddress(picture)!, stride = CVPixelBufferGetBytesPerRow(picture)
        for y in 0..<height {
            let row = (base + y * stride).bindMemory(to: Pixel.self, capacity: width)
            for x in 0..<width { row[x] = Pixel(b: UInt8(x * 3), g: UInt8(y * 3), r: 200, a: 7) }
        }
        return picture
    }

    /// A picture of the given Y, Cb and Cr; the colour of the top left of each
    /// four pixels is taken for them all.
    private func planar(_ width: Int, _ height: Int, _ format: OSType,
                        matrix: CFString? = kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                        site: CFString? = kCVImageBufferChromaLocation_Left,
                        _ colour: (Int, Int) -> (Int, Int, Int)) throws -> CVPixelBuffer {
        let picture = try buffer(width, height, format)
        CVPixelBufferLockBaseAddress(picture, [])
        let luma = CVPixelBufferGetBaseAddressOfPlane(picture, 0)!.assumingMemoryBound(to: UInt8.self)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(picture, 1)!.assumingMemoryBound(to: UInt8.self)
        let strides = (CVPixelBufferGetBytesPerRowOfPlane(picture, 0),
                       CVPixelBufferGetBytesPerRowOfPlane(picture, 1))
        for y in 0..<height {
            for x in 0..<width {
                let (l, cb, cr) = colour(x, y)
                luma[y * strides.0 + x] = UInt8(l)
                if x % 2 == 0, y % 2 == 0 {
                    chroma[y / 2 * strides.1 + x] = UInt8(cb)
                    chroma[y / 2 * strides.1 + x + 1] = UInt8(cr)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(picture, [])
        if let matrix {
            CVBufferSetAttachment(picture, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        }
        if let site {
            CVBufferSetAttachment(picture, kCVImageBufferChromaLocationTopFieldKey, site,
                                  .shouldPropagate)
        }
        return picture
    }

    private func cache(_ renderer: PictureRenderer) throws -> CVMetalTextureCache {
        var made: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, renderer.device, nil, &made)
        return try XCTUnwrap(made)
    }

    private func target(_ renderer: PictureRenderer, _ width: Int, _ height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: PictureRenderer.targetFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        return try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
    }

    private func draw(_ picture: CVPixelBuffer, x: Int = 0, y: Int = 0, width: Int? = nil,
                      height: Int? = nil, beyond: Int = 0) throws -> Pixels {
        let renderer = try XCTUnwrap(PictureRenderer.shared)
        let part = CGRect(x: x, y: y, width: width ?? CVPixelBufferGetWidth(picture),
                          height: height ?? CVPixelBufferGetHeight(picture))
        let width = Int(part.width) + beyond, height = Int(part.height) + beyond
        let target = try target(renderer, width, height)
        let planes = try XCTUnwrap(renderer.planes(of: picture, cache: try cache(renderer)))
        let commands = try XCTUnwrap(renderer.device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertTrue(renderer.draw(planes, part: part, into: target, with: commands))
        let row = width * 4
        let read = try XCTUnwrap(renderer.device.makeBuffer(length: row * height,
                                                            options: .storageModeShared))
        let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: read, destinationOffset: 0, destinationBytesPerRow: row,
                  destinationBytesPerImage: row * height)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        XCTAssertNil(commands.error)
        let pixels = read.contents().bindMemory(to: Pixel.self, capacity: width * height)
        return Pixels(width: width, height: height,
                      all: Array(UnsafeBufferPointer(start: pixels, count: width * height)))
    }

    /// The standards' conversion of `picture`, in full precision: each colour
    /// sample at the top left of its four pixels, and `blended` between them
    /// or repeated.
    private func formula(_ picture: CVPixelBuffer, red: Double, blue: Double,
                         blended: Bool) -> Pixels {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        let (width, height) = (CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture))
        let luma = CVPixelBufferGetBaseAddressOfPlane(picture, 0)!.assumingMemoryBound(to: UInt8.self)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(picture, 1)!.assumingMemoryBound(to: UInt8.self)
        let strides = (CVPixelBufferGetBytesPerRowOfPlane(picture, 0),
                       CVPixelBufferGetBytesPerRowOfPlane(picture, 1))
        let isFull = CVPixelBufferGetPixelFormatType(picture) == full
        /// The samples either side of a pixel, the same one twice at the end.
        func around(_ at: Int, _ size: Int) -> (Int, Int) {
            (at / 2, blended ? min((at + 1) / 2, (size + 1) / 2 - 1) : at / 2)
        }
        func byte(_ value: Double) -> UInt8 { UInt8(max(0, min(255, (value * 255).rounded()))) }
        var all: [Pixel] = []
        for y in 0..<height {
            let (above, below) = around(y, height)
            for x in 0..<width {
                let (left, right) = around(x, width)
                func colour(_ which: Int) -> Double {
                    var sum = 0.0
                    for row in [above, below] {
                        for column in [left, right] {
                            sum += Double(chroma[row * strides.1 + column * 2 + which])
                        }
                    }
                    return (sum / 4 - 128) / (isFull ? 255 : 224)
                }
                let l = (Double(luma[y * strides.0 + x]) - (isFull ? 0 : 16)) / (isFull ? 255 : 219)
                let r = l + 2 * (1 - red) * colour(1), b = l + 2 * (1 - blue) * colour(0)
                let g = (l - red * r - blue * b) / (1 - red - blue)
                all.append(Pixel(b: byte(b), g: byte(g), r: byte(r), a: 255))
            }
        }
        return Pixels(width: width, height: height, all: all)
    }

    private func videoToolboxRGB(_ picture: CVPixelBuffer) throws -> Pixels {
        let (width, height) = (CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture))
        let rgb = try buffer(width, height, kCVPixelFormatType_32BGRA)
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        XCTAssertEqual(VTPixelTransferSessionTransferImage(try XCTUnwrap(session), from: picture,
                                                           to: rgb), noErr)
        CVPixelBufferLockBaseAddress(rgb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(rgb, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(rgb)!, stride = CVPixelBufferGetBytesPerRow(rgb)
        var all: [Pixel] = []
        for y in 0..<height {
            all += UnsafeBufferPointer(start: (base + y * stride).bindMemory(to: Pixel.self,
                                                                             capacity: width), count: width)
        }
        return Pixels(width: width, height: height, all: all)
    }

    /// One keyframe of the bars, 1280 by 1080, in the form the PC sends. 1080
    /// is not a whole number of blocks, so the stream has rows to leave out.
    private func encodeBars() throws -> Data? {
        let picture = try buffer(1280, 1080, kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(picture, [])
        let base = CVPixelBufferGetBaseAddress(picture)!, stride = CVPixelBufferGetBytesPerRow(picture)
        for y in 0..<1080 {
            let row = (base + y * stride).bindMemory(to: Pixel.self, capacity: 1280)
            for x in 0..<1280 {
                let colour = Self.bars[x / 160]
                row[x] = Pixel(b: UInt8(colour.2), g: UInt8(colour.1), r: UInt8(colour.0), a: 255)
            }
        }
        CVPixelBufferUnlockBaseAddress(picture, [])
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: 1280, height: 1080, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let session = made else {
            throw XCTSkip("no H.264 encoder on this Mac (\(status))")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix,
                             value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        var frame: Data?
        VTCompressionSessionEncodeFrame(session, imageBuffer: picture, presentationTimeStamp: .zero,
                                        duration: .invalid, frameProperties: nil,
                                        infoFlagsOut: nil) { _, _, sample in
            guard let sample, let format = CMSampleBufferGetFormatDescription(sample),
                  let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var out = Data()
            for index in 0..<2 {
                var set: UnsafePointer<UInt8>?, size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &set,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                out += [0, 0, 0, 1]
                if let set { out.append(set, count: size) }
            }
            var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes)
            var at = 0
            while at + 4 <= bytes.count {
                let length = bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
                out += [0, 0, 0, 1] + bytes[(at + 4)..<(at + 4 + length)]
                at += 4 + length
            }
            frame = out
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return frame
    }
}
