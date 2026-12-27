import CoreVideo
import Metal
import MetalKit
import OSLog
import simd
@preconcurrency import WebRTC

/// How to turn a decoded frame's Y′CbCr samples back into sRGB-encoded R′G′B′.
///
/// libwebrtc's `RTCMTLI420Renderer` always uses full-range BT.601 coefficients, while the host captures and the
/// decoder labels frames BT.709, so saturated colours shifted (docs/video-color-pipeline.md). This follows the
/// buffer's own matrix attachment and pixel format instead.
struct YCbCrConversion: Equatable {
    enum Matrix: Equatable { case bt709, bt601 }

    let matrix: Matrix
    let fullRange: Bool

    init(matrix: Matrix, fullRange: Bool) {
        self.matrix = matrix
        self.fullRange = fullRange
    }

    /// Reads a decoded buffer's matrix attachment and range; frames without a matrix are treated as BT.709,
    /// which is what the host sends.
    init(_ buffer: CVPixelBuffer) {
        let attachment = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let bt601 = attachment == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String
            || attachment == kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String
        let format = CVPixelBufferGetPixelFormatType(buffer)
        self.init(matrix: bt601 ? .bt601 : .bt709,
                  fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                      || format == kCVPixelFormatType_420YpCbCr8PlanarFullRange)
    }

    private var weights: (red: Float, blue: Float) {
        switch matrix {
        case .bt709: (0.2126, 0.0722)
        case .bt601: (0.299, 0.114)
        }
    }

    /// Normalized samples (0…1, as a texture reads 8-bit values) to R′G′B′ (0…1, unclamped).
    func rgb(y: Float, cb: Float, cr: Float) -> SIMD3<Float> {
        let uniforms = self.uniforms
        let luma = (y - uniforms.offset.x) * uniforms.scale.x
        let chroma = (SIMD2(cb, cr) - uniforms.offset.y) * uniforms.scale.y
        return uniforms.matrix * SIMD3(luma, chroma.x, chroma.y)
    }

    /// The fragment shader's constants: subtract `offset` (luma, chroma), multiply by `scale`, then by `matrix`.
    struct Uniforms {
        var matrix: simd_float3x3
        var offset: SIMD2<Float>
        var scale: SIMD2<Float>
    }

    var uniforms: Uniforms {
        let (kr, kb) = weights
        let kg = 1 - kr - kb
        // Columns are the contributions of Y′, Cb and Cr.
        let matrix = simd_float3x3(columns: (
            SIMD3(1, 1, 1),
            SIMD3(0, -2 * kb * (1 - kb) / kg, 2 * (1 - kb)),
            SIMD3(2 * (1 - kr), -2 * kr * (1 - kr) / kg, 0)
        ))
        let chromaCentre: Float = 128.0 / 255.0
        return fullRange
            ? Uniforms(matrix: matrix, offset: SIMD2(0, chromaCentre), scale: SIMD2(1, 255.0 / 255.0))
            : Uniforms(matrix: matrix, offset: SIMD2(16.0 / 255.0, chromaCentre),
                       scale: SIMD2(255.0 / 219.0, 255.0 / 224.0))
    }
}

/// Shows the shared display's decoded frames in an sRGB Metal layer, converting with `YCbCrConversion`.
@MainActor package final class SharedDisplayRenderer: MTKView, RTCVideoRenderer {
    private static let logger = Logger(subsystem: Device.Role.controller.bundleIdentifier, category: "video")
    package var drawingView: MTKView? { self }

    /// The latest decoded frame, handed from WebRTC's decoding thread to drawing on the main thread.
    /// Each frame gets a new generation number.
    private final class FrameSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: (frame: RTCVideoFrame, generation: UInt64)?

        func store(_ frame: RTCVideoFrame) {
            lock.withLock { latest = (frame, (latest?.generation ?? 0) &+ 1) }
        }

        func peek() -> (frame: RTCVideoFrame, generation: UInt64)? {
            lock.withLock { latest }
        }
    }

    /// Decides whether a display refresh draws. A frame counts as drawn only once its draw succeeded, so a
    /// refresh without a drawable, or a failed draw, retries it: after a refinement no newer frame may come.
    package struct RedrawTracker: Equatable {
        private var drawn: (generation: UInt64, size: CGSize)?

        package init() {}

        package func needsDraw(generation: UInt64, size: CGSize) -> Bool {
            drawn.map { $0.generation != generation || $0.size != size } ?? true
        }

        package mutating func didDraw(generation: UInt64, size: CGSize) {
            drawn = (generation, size)
        }

        package static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.drawn?.generation == rhs.drawn?.generation && lhs.drawn?.size == rhs.drawn?.size
        }
    }

    private let slot = FrameSlot()
    private let pipeline: Pipeline?
    private var redraw = RedrawTracker()

    package init(frame: CGRect) {
        let device = MTLCreateSystemDefaultDevice()
        pipeline = device.flatMap { Pipeline(device: $0, pixelFormat: .bgra8Unorm) }
        super.init(frame: frame, device: device)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isPaused = false
        enableSetNeedsDisplay = false
        // The conversion produces sRGB-encoded values; let the system match them to the controller's display.
        (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        if pipeline == nil { Self.logger.error("Metal is unavailable; the shared display cannot be drawn") }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        center.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(updateRefreshRate(_:)),
                               name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(updateRefreshRate(_:)),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
        updateRefreshRate(nil)
    }

    @objc private func updateRefreshRate(_ notification: Notification?) {
        let refreshRate = window?.screen?.maximumFramesPerSecond ?? 60
        preferredFramesPerSecond = refreshRate > 0 ? refreshRate : 60
    }

    package nonisolated func setSize(_ size: CGSize) {}

    package nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
        if let frame, frame.width > 0, frame.height > 0 { slot.store(frame) }
    }

    package override func draw(_ dirtyRect: NSRect) {
        // Draw a new frame, or the last one again after the view was resized or a draw failed.
        let size = drawableSize
        guard let pipeline, let (frame, generation) = slot.peek(), redraw.needsDraw(generation: generation, size: size),
              let drawable = currentDrawable else { return }
        if pipeline.draw(frame, to: drawable.texture, present: drawable) {
            redraw.didDraw(generation: generation, size: size)
        }
    }

    // MARK: - Metal

    package final class Pipeline {
        private let device: MTLDevice
        private let queue: MTLCommandQueue
        private let biPlanar: MTLRenderPipelineState
        private let planar: MTLRenderPipelineState
        private var textureCache: CVMetalTextureCache?

        package init?(device: MTLDevice, pixelFormat: MTLPixelFormat) {
            guard let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
                  let vertex = library.makeFunction(name: "sharedDisplayVertex"),
                  let biPlanarFragment = library.makeFunction(name: "sharedDisplayBiPlanar"),
                  let planarFragment = library.makeFunction(name: "sharedDisplayPlanar") else { return nil }
            func state(_ fragment: MTLFunction) -> MTLRenderPipelineState? {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vertex
                descriptor.fragmentFunction = fragment
                descriptor.colorAttachments[0].pixelFormat = pixelFormat
                return try? device.makeRenderPipelineState(descriptor: descriptor)
            }
            guard let biPlanar = state(biPlanarFragment), let planar = state(planarFragment) else { return nil }
            self.device = device
            self.queue = queue
            self.biPlanar = biPlanar
            self.planar = planar
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        }

        /// Draws one frame to fill `target`. Returns whether it was drawn. `present` is shown when it finishes;
        /// tests pass nil and wait for completion.
        @discardableResult
        package func draw(_ frame: RTCVideoFrame, to target: MTLTexture, present: (any MTLDrawable)?,
                          completed: (@Sendable () -> Void)? = nil) -> Bool {
            // Releases textures of buffers the decoder has recycled.
            if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
            guard let commands = queue.makeCommandBuffer() else { return false }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
            var retained: [Any] = []
            let encoded: Bool
            if let buffer = (frame.buffer as? RTCCVPixelBuffer)?.pixelBuffer,
               CVPixelBufferGetPlaneCount(buffer) == 2,
               let luma = texture(buffer, plane: 0, format: .r8Unorm, retaining: &retained),
               let chroma = texture(buffer, plane: 1, format: .rg8Unorm, retaining: &retained) {
                var uniforms = YCbCrConversion(buffer).uniforms
                encoder.setRenderPipelineState(biPlanar)
                encoder.setFragmentTexture(luma, index: 0)
                encoder.setFragmentTexture(chroma, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<YCbCrConversion.Uniforms>.stride, index: 0)
                encoded = true
            } else if let i420 = Optional(frame.buffer.toI420()), let planes = planarTextures(i420) {
                // Software-decoded frames: WebRTC's I420 buffers are full range, as its own renderer assumes.
                var uniforms = YCbCrConversion(matrix: .bt709, fullRange: true).uniforms
                encoder.setRenderPipelineState(planar)
                for (index, plane) in planes.enumerated() { encoder.setFragmentTexture(plane, index: index) }
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<YCbCrConversion.Uniforms>.stride, index: 0)
                encoded = true
            } else {
                encoded = false
            }
            if encoded { encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4) }
            encoder.endEncoding()
            guard encoded else { return false }
            if let present { commands.present(present) }
            commands.addCompletedHandler { _ in
                withExtendedLifetime(retained) {}
                completed?()
            }
            commands.commit()
            return true
        }

        private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat,
                             retaining retained: inout [Any]) -> MTLTexture? {
            let width = CVPixelBufferGetWidthOfPlane(buffer, plane)
            let height = CVPixelBufferGetHeightOfPlane(buffer, plane)
            if let textureCache, CVPixelBufferGetIOSurface(buffer) != nil {
                var texture: CVMetalTexture?
                if CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, format, width, height,
                                                             plane, &texture) == kCVReturnSuccess,
                   let texture, let metal = CVMetalTextureGetTexture(texture) {
                    retained.append(texture)
                    return metal
                }
            }
            // Buffers without an IOSurface are copied.
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
            return upload(base, width: width, height: height,
                          bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, plane), format: format)
        }

        private func planarTextures(_ buffer: any RTCI420BufferProtocol) -> [MTLTexture]? {
            let width = Int(buffer.width), height = Int(buffer.height)
            let chromaWidth = Int(buffer.chromaWidth), chromaHeight = Int(buffer.chromaHeight)
            guard let y = upload(buffer.dataY, width: width, height: height, bytesPerRow: Int(buffer.strideY)),
                  let u = upload(buffer.dataU, width: chromaWidth, height: chromaHeight,
                                 bytesPerRow: Int(buffer.strideU)),
                  let v = upload(buffer.dataV, width: chromaWidth, height: chromaHeight,
                                 bytesPerRow: Int(buffer.strideV))
            else { return nil }
            return [y, u, v]
        }

        private func upload(_ bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
                            format: MTLPixelFormat = .r8Unorm) -> MTLTexture? {
            guard width > 0, height > 0 else { return nil }
            // A new texture per frame: only frames the hardware decoder did not produce (no IOSurface, or
            // WebRTC's I420) come here, and reusing one could overwrite a texture the GPU is still reading.
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width,
                                                                      height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes,
                            bytesPerRow: bytesPerRow)
            return texture
        }

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Conversion { float3x3 matrix; float2 offset; float2 scale; };
        struct Varyings { float4 position [[position]]; float2 coordinate; };

        vertex Varyings sharedDisplayVertex(uint id [[vertex_id]]) {
            float2 corner = float2(id & 1, id >> 1);
            Varyings out;
            out.position = float4(corner.x * 2 - 1, 1 - corner.y * 2, 0, 1);
            out.coordinate = corner;
            return out;
        }

        static float4 convert(float y, float2 chroma, constant Conversion &conversion) {
            float luma = (y - conversion.offset.x) * conversion.scale.x;
            float2 c = (chroma - conversion.offset.y) * conversion.scale.y;
            return float4(saturate(conversion.matrix * float3(luma, c.x, c.y)), 1);
        }

        fragment float4 sharedDisplayBiPlanar(Varyings in [[stage_in]],
                                              texture2d<float> luma [[texture(0)]],
                                              texture2d<float> chroma [[texture(1)]],
                                              constant Conversion &conversion [[buffer(0)]]) {
            constexpr sampler linear(filter::linear, address::clamp_to_edge);
            return convert(luma.sample(linear, in.coordinate).r, chroma.sample(linear, in.coordinate).rg, conversion);
        }

        fragment float4 sharedDisplayPlanar(Varyings in [[stage_in]],
                                            texture2d<float> y [[texture(0)]],
                                            texture2d<float> u [[texture(1)]],
                                            texture2d<float> v [[texture(2)]],
                                            constant Conversion &conversion [[buffer(0)]]) {
            constexpr sampler linear(filter::linear, address::clamp_to_edge);
            float2 chroma = float2(u.sample(linear, in.coordinate).r, v.sample(linear, in.coordinate).r);
            return convert(y.sample(linear, in.coordinate).r, chroma, conversion);
        }
        """
    }
}
