import CoreVideo
import Metal
import simd
import SolStreamLogging

/// Draws a decoded picture, or a part of it, into a texture of that part's
/// size, give or take a pixel: the decoder's own planes read where they are, and turned to RGB on
/// the way.
///
/// The decoder used to be asked for BGRA. VideoToolbox then converts every
/// picture itself, once it is decoded, into a second one of 2.7 times the
/// size, and the view copied that into a drawable. The conversion is done
/// here instead, in place of the copy, by the same rules: `YCbCr`, and each
/// colour sample taken to be at the top left of the four pixels sharing it.
/// That is where VideoToolbox has it whatever the stream says.
///
/// One for the whole app, which is what it costs to build: the shaders are
/// compiled when the first view is made. SwiftPM leaves a .metal file alone,
/// so their source is here.
final class PictureRenderer {
    let device: MTLDevice
    private let planar: MTLRenderPipelineState
    private let packed: MTLRenderPipelineState

    static var shared: PictureRenderer? { built.value }

    /// Tried again by the next view when it fails: kept, one bad moment of the
    /// compiler's while the list was up ended the app at the first stream.
    private static let built = UntilMade { () -> PictureRenderer? in
        guard let device = MTLCreateSystemDefaultDevice() else {
            Log.error("[video] this Mac has no Metal device")
            return nil
        }
        // Twice: the compiler is a process of its own, and may be interrupted.
        for _ in 0..<2 {
            do {
                return try PictureRenderer(device: device)
            } catch {
                Log.error("[video] could not build the picture shaders: \(error)")
            }
        }
        return nil
    }

    init(device: MTLDevice) throws {
        self.device = device
        let library = try device.makeLibrary(source: Self.source, options: nil)
        func pipeline(_ fragment: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "wholeTarget")
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = Self.targetFormat
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        planar = try pipeline("fromPlanes")
        packed = try pipeline("fromPacked")
    }

    /// What is drawn into. Not an sRGB format: the values the PC sent are
    /// passed on as they are, and the layer says what they mean.
    static let targetFormat = MTLPixelFormat.bgra8Unorm

    /// The textures of a picture, which must be kept until it has been drawn:
    /// the cache may give their memory to the next picture once they go.
    struct Planes {
        fileprivate let textures: [MTLTexture]
        fileprivate let kept: [CVMetalTexture]
        fileprivate let colour: YCbCr?
    }

    /// The planes of `picture` as textures over its own memory. Nil for a
    /// format the decoder is never asked for.
    func planes(of picture: CVPixelBuffer, cache: CVMetalTextureCache) -> Planes? {
        let layout: [MTLPixelFormat]
        let colour: YCbCr?
        switch CVPixelBufferGetPixelFormatType(picture) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            layout = [.r8Unorm, .rg8Unorm]
            colour = YCbCr(of: picture)
        case kCVPixelFormatType_32BGRA:
            layout = [.bgra8Unorm]
            colour = nil
        default:
            return nil
        }
        var textures: [MTLTexture] = [], kept: [CVMetalTexture] = []
        for (plane, format) in layout.enumerated() {
            let planar = CVPixelBufferIsPlanar(picture)
            let width = planar ? CVPixelBufferGetWidthOfPlane(picture, plane) : CVPixelBufferGetWidth(picture)
            let height = planar ? CVPixelBufferGetHeightOfPlane(picture, plane) : CVPixelBufferGetHeight(picture)
            var made: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, picture, nil, format, width, height, plane, &made)
                    == kCVReturnSuccess,
                  let made, let texture = CVMetalTextureGetTexture(made) else { return nil }
            textures.append(texture)
            kept.append(made)
        }
        return Planes(textures: textures, kept: kept, colour: colour)
    }

    /// Draw `part` of the picture, in whole pixels, over all of `target`, pixel
    /// for pixel from the top left. What a larger target has beyond the part
    /// repeats its last row and column -- not the picture's next ones, which
    /// are somebody else's window. False when nothing could be drawn.
    func draw(_ planes: Planes, part: CGRect, into target: MTLTexture,
              with buffer: MTLCommandBuffer) -> Bool {
        guard part.minX >= 0, part.minY >= 0, part.width >= 1, part.height >= 1 else { return false }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare    // all of it is drawn over
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.setRenderPipelineState(planes.colour == nil ? packed : planar)
        for (index, texture) in planes.textures.enumerated() {
            encoder.setFragmentTexture(texture, index: index)
        }
        var uniforms = Uniforms(colour: planes.colour ?? .bt709, part: part)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.addCompletedHandler { _ in withExtendedLifetime(planes) {} }
        return true
    }

    /// As `Uniforms` in the shader below.
    private struct Uniforms {
        let toRGB: simd_float3x3
        let zero: SIMD3<Float>
        let first: SIMD2<UInt32>
        let last: SIMD2<UInt32>

        init(colour: YCbCr, part: CGRect) {
            toRGB = colour.toRGB
            zero = colour.zero
            first = SIMD2(UInt32(part.minX), UInt32(part.minY))
            last = SIMD2(UInt32(part.maxX) - 1, UInt32(part.maxY) - 1)
        }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float3x3 toRGB;
        float3 zero;
        uint2 first;
        uint2 last;
    };

    // One triangle that covers the target.
    vertex float4 wholeTarget(uint id [[vertex_id]]) {
        return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
    }

    fragment float4 fromPlanes(float4 at [[position]],
                               texture2d<float> luma [[texture(0)]],
                               texture2d<float> chroma [[texture(1)]],
                               constant Uniforms &u [[buffer(0)]]) {
        constexpr sampler between(coord::pixel, address::clamp_to_edge, filter::linear);
        uint2 pixel = min(uint2(at.xy) + u.first, u.last);
        float y = luma.read(pixel).r;
        // Nor the colour of what is beside the part, in its last pixels.
        float2 c = chroma.sample(between, min(float2(pixel) / 2, float2(u.last / 2)) + 0.5).rg;
        return float4(saturate(u.toRGB * (float3(y, c) - u.zero)), 1);
    }

    fragment float4 fromPacked(float4 at [[position]],
                               texture2d<float> picture [[texture(0)]],
                               constant Uniforms &u [[buffer(0)]]) {
        return float4(picture.read(min(uint2(at.xy) + u.first, u.last)).rgb, 1);
    }
    """
}

/// How a picture's luma and colour differences make its RGB, as the picture
/// itself says: the decoder writes on each one what the stream said, or what
/// it takes a stream of that size to mean when it said nothing.
struct YCbCr: Equatable {
    let toRGB: simd_float3x3
    /// Black, and no colour, as the texture reads them.
    let zero: SIMD3<Float>

    /// - Parameters:
    ///   - red: how much of luma is red, `Kr`, and `blue` blue, `Kb`.
    ///   - fullRange: 0 to 255, rather than 16 to 235 for luma and 16 to 240
    ///     for the differences.
    init(red: Double, blue: Double, fullRange: Bool) {
        let green = 1 - red - blue
        let luma = fullRange ? 1 : 255.0 / 219, chroma = fullRange ? 1 : 255.0 / 224
        let cr = 2 * (1 - red) * chroma, cb = 2 * (1 - blue) * chroma
        toRGB = simd_float3x3(
            SIMD3(repeating: Float(luma)),
            SIMD3(0, Float(-cb * blue / green), Float(cb)),
            SIMD3(Float(cr), Float(-cr * red / green), 0))
        zero = SIMD3(fullRange ? 0 : 16.0 / 255, 128.0 / 255, 128.0 / 255)
    }

    /// What the PC sends: see `Encoder::Impl` on the host.
    static let bt709 = YCbCr(red: 0.2126, blue: 0.0722, fullRange: false)

    init(of picture: CVPixelBuffer) {
        func says(_ key: CFString) -> CFString? {
            guard let value = CVBufferCopyAttachment(picture, key, nil),
                  CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
            return (value as! CFString)
        }
        let weights: (Double, Double)
        switch says(kCVImageBufferYCbCrMatrixKey) {
        case kCVImageBufferYCbCrMatrix_ITU_R_601_4: weights = (0.299, 0.114)
        case kCVImageBufferYCbCrMatrix_SMPTE_240M_1995: weights = (0.212, 0.087)
        case kCVImageBufferYCbCrMatrix_ITU_R_2020: weights = (0.2627, 0.0593)
        default: weights = (0.2126, 0.0722)
        }
        self.init(red: weights.0, blue: weights.1,
                  fullRange: CVPixelBufferGetPixelFormatType(picture)
                      == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    }
}

/// Something made once and kept, on whichever thread first asks for it, with
/// the others waiting -- as a `static let` is, but for one that can fail: it
/// is made anew until it works.
final class UntilMade<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var made: Value?
    private let make: () -> Value?

    init(_ make: @escaping () -> Value?) { self.make = make }

    var value: Value? {
        lock.withLock {
            if made == nil { made = make() }
            return made
        }
    }
}
