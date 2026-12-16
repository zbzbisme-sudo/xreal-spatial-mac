import Cocoa
import Metal
import QuartzCore
import CoreVideo
import simd

private struct SpatialVertex {
    var position: SIMD3<Float>
    var texCoord: SIMD2<Float>
}

private struct SpatialUniforms {
    var mvp: simd_float4x4
    var texelSize: SIMD2<Float>
    var sharpness: Float
    var aspect: Float
}

private let spatialMetalShader = """
#include <metal_stdlib>
using namespace metal;

struct VertexIn {
    float3 position;
    float2 texCoord;
};

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct SpatialUniforms {
    float4x4 mvp;
    float2 texelSize;
    float sharpness;
    float aspect;
};

vertex VertexOut spatial_vertex(uint vid [[vertex_id]],
                                constant VertexIn *vertices [[buffer(0)]],
                                constant SpatialUniforms &u [[buffer(1)]]) {
    VertexOut out;
    out.position = u.mvp * float4(vertices[vid].position, 1.0);
    out.texCoord = vertices[vid].texCoord;
    return out;
}

// Contrast-Adaptive Sharpening (CAS) + subtle rounded spatial bezel
fragment float4 spatial_fragment(VertexOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant SpatialUniforms &u [[buffer(1)]]) {
    float2 uv = in.texCoord;
    float4 c = tex.sample(samp, uv);

    if (u.sharpness > 0.01) {
        float2 d = u.texelSize;
        float3 n = tex.sample(samp, uv + float2( 0.0, -d.y)).rgb;
        float3 s = tex.sample(samp, uv + float2( 0.0,  d.y)).rgb;
        float3 w = tex.sample(samp, uv + float2(-d.x,  0.0)).rgb;
        float3 e = tex.sample(samp, uv + float2( d.x,  0.0)).rgb;

        float3 mn = min(min(min(n, s), min(w, e)), c.rgb);
        float3 mx = max(max(max(n, s), max(w, e)), c.rgb);

        // Adaptive weight protects high-contrast edges from ringing/halos while crisping subpixel text
        float3 amp = clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-4)), 0.0, 1.0);
        float3 weight = -sqrt(amp) * (0.18 * u.sharpness);
        float3 sharpened = (c.rgb + (n + s + w + e) * weight) / (1.0 + 4.0 * weight);
        c.rgb = clamp(sharpened, 0.0, 1.0);
    }

    // Subtle anti-aliased rounded corners in physical screen space
    float2 p = (uv - 0.5) * float2(u.aspect, 1.0);
    float2 halfSize = float2(u.aspect * 0.5, 0.5);
    float radius = 0.014;
    float2 q = abs(p) - (halfSize - radius);
    float dist = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    float alpha = 1.0 - smoothstep(-0.0025, 0.001, dist);

    // Pure black outside alpha = 100% transparent in OLED Birdbath optics
    return float4(c.rgb * alpha, 1.0);
}
"""

private final class SpatialMetalLayerView: NSView {
    let metalLayer = CAMetalLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }
}

/// Asynchronous fallback HUD rendered at low frequency when permission is pending or no video frame is ready yet.
private final class StandbyHUDTexture {
    let width = 1280
    let height = 720
    let texture: MTLTexture
    private let queue = DispatchQueue(label: "com.antigravity.xreal.hud", qos: .utility)
    private var isUpdating = false
    private var lastUpdate: CFAbsoluteTime = 0
    private var pixels: [UInt8]

    init(device: MTLDevice) {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        self.texture = device.makeTexture(descriptor: desc)!
        self.pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    func updateIfNeeded(statusText: String, modeLabel: String, fps: Double, imuHz: Double, euler: SIMD3<Float>) {
        let now = CFAbsoluteTimeGetCurrent()
        guard !isUpdating, now - lastUpdate >= 0.15 else { return }
        lastUpdate = now
        isUpdating = true

        queue.async { [weak self] in
            guard let self = self else { return }
            self.drawHUD(statusText: statusText, modeLabel: modeLabel, fps: fps, imuHz: imuHz, euler: euler)
            self.isUpdating = false
        }
    }

    private func drawHUD(statusText: String, modeLabel: String, fps: Double, imuHz: Double, euler: SIMD3<Float>) {
        let W = CGFloat(width)
        let H = CGFloat(height)
        let bpr = width * 4
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        pixels.withUnsafeMutableBytes { rawPtr in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: info) else { return }

            ctx.setFillColor(CGColor(red: 0.03, green: 0.06, blue: 0.12, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

            let rect = CGRect(x: 20, y: 20, width: W - 40, height: H - 40)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 28, cornerHeight: 28, transform: nil))
            ctx.setStrokeColor(CGColor(red: 0.25, green: 0.85, blue: 1.0, alpha: 0.8))
            ctx.setLineWidth(3)
            ctx.strokePath()

            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx

            let cyan = NSColor(calibratedRed: 0.35, green: 0.90, blue: 1.0, alpha: 1.0)
            let white = NSColor.white
            let gray = NSColor(calibratedWhite: 0.72, alpha: 1.0)

            Self.draw("XREAL 空间巨幕 2.0", at: CGPoint(x: 64, y: H - 96), size: 34, weight: .bold, color: cyan)
            Self.draw("模式: \(modeLabel)   |   渲染: \(Int(fps.rounded())) FPS   |   IMU: \(Int(imuHz.rounded())) Hz",
                      at: CGPoint(x: 64, y: H - 142), size: 20, weight: .medium, color: white)
            Self.draw(statusText, at: CGPoint(x: 64, y: H - 190), size: 22, weight: .semibold, color: .systemYellow)

            let pose = String(format: "实时姿态  Yaw: %+.1f°   Pitch: %+.1f°   Roll: %+.1f°", euler.y, euler.x, euler.z)
            Self.draw(pose, at: CGPoint(x: 64, y: H - 260), size: 22, weight: .regular, color: gray, mono: true)

            Self.draw("全局快捷键（在任意应用内均有效）：", at: CGPoint(x: 64, y: 230), size: 20, weight: .semibold, color: cyan)
            Self.draw("⌥⌘R  回正画面          ⌥⌘1  主屏空间巨幕        ⌥⌘2  16:9 虚拟扩展屏", at: CGPoint(x: 64, y: 185), size: 19, weight: .regular, color: white)
            Self.draw("⌥⌘3  21:9 超宽带鱼屏   ⌥⌘F  切换锚定/跟随/侧窗   ⌥⌘+ / ⌥⌘-  缩放尺寸", at: CGPoint(x: 64, y: 145), size: 19, weight: .regular, color: white)
            Self.draw("提示：也可直接按一下眼镜镜腿上的物理按键快速回正画面！", at: CGPoint(x: 64, y: 85), size: 18, weight: .medium, color: gray)

            NSGraphicsContext.restoreGraphicsState()

            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
        }
    }

    private static func draw(_ text: String, at pt: CGPoint, size: CGFloat, weight: NSFont.Weight, color: NSColor, mono: Bool = false) {
        let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
        (text as NSString).draw(at: pt, withAttributes: [.font: font, .foregroundColor: color])
    }
}

/// 120Hz Pure Metal Spatial Renderer with Apple Silicon memoryless 4x MSAA, 16x Anisotropy, and CAS Text Sharpening.
final class SpatialRenderer: NSObject {
    private let tracker: HeadTracker
    private let capturer: ContentCapturer

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private var textureCache: CVMetalTextureCache!
    private let standbyHUD: StandbyHUDTexture

    private var arWindow: NSWindow?
    private var metalView: SpatialMetalLayerView?
    private var cvDisplayLink: CVDisplayLink?
    private var renderLock = os_unfair_lock()
    private var cachedDrawableSize: CGSize = CGSize(width: 1920, height: 1080)
    private var msaaTexture: MTLTexture?
    private let msaaSampleCount = 4

    // Mesh state
    private var vertexBuffer: MTLBuffer?
    private var indexBuffer: MTLBuffer?
    private var indexCount: Int = 0
    private var builtMeshKey: String = ""

    // Spatial & optical parameters
    var trackingMode: TrackingMode = .anchor
    var isCurved: Bool = true
    var screenDistance: Float = 2.5
    var screenScale: Float = 1.05
    var textSharpness: Float = 0.55 // Contrast-adaptive text sharpening (0.0 .. 1.0)
    var fovVerticalDegrees: Float = 23.5
    var statusMessage: String = "准备就绪"
    var modeLabel: String = "主屏空间巨幕"

    private var pivotOrientation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var hasInitialRecenter = false
    private var wasOffHeadPose = false
    private var putOnSteadyFrames = 0
    private var checked120HzSyncFallback = false
    private var renderThreadPromoted = false
    private var renderStartTime: CFAbsoluteTime = 0

    // Telemetry
    private(set) var currentFPS: Double = 0
    private(set) var targetDisplayHz: Int = 0
    private var fpsCount = 0
    private var fpsWindowStart = CFAbsoluteTimeGetCurrent()

    init(tracker: HeadTracker, capturer: ContentCapturer) {
        self.tracker = tracker
        self.capturer = capturer

        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            fatalError("Metal GPU unavailable")
        }
        self.device = dev
        self.commandQueue = queue
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        self.standbyHUD = StandbyHUDTexture(device: dev)

        let lib = try! dev.makeLibrary(source: spatialMetalShader, options: nil)
        let pDesc = MTLRenderPipelineDescriptor()
        pDesc.vertexFunction = lib.makeFunction(name: "spatial_vertex")
        pDesc.fragmentFunction = lib.makeFunction(name: "spatial_fragment")
        pDesc.rasterSampleCount = msaaSampleCount
        pDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pipelineState = try! dev.makeRenderPipelineState(descriptor: pDesc)

        let sDesc = MTLSamplerDescriptor()
        sDesc.minFilter = .linear
        sDesc.magFilter = .linear
        sDesc.mipFilter = .notMipmapped
        sDesc.maxAnisotropy = 16
        sDesc.sAddressMode = .clampToEdge
        sDesc.tAddressMode = .clampToEdge
        self.samplerState = dev.makeSamplerState(descriptor: sDesc)!

        super.init()
    }

    var isPresenting: Bool {
        arWindow != nil
    }

    func attachToARScreen(_ screen: NSScreen) {
        let frame = screen.frame
        let scale = screen.backingScaleFactor
        let drawableSize = CGSize(width: frame.width * scale, height: frame.height * scale)
        let arID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? CGMainDisplayID()
        targetDisplayHz = screen.maximumFramesPerSecond

        if let existingWin = arWindow, let view = metalView {
            existingWin.setFrame(frame, display: true)
            view.frame = CGRect(origin: .zero, size: frame.size)
            os_unfair_lock_lock(&renderLock)
            view.metalLayer.contentsScale = scale
            view.metalLayer.drawableSize = drawableSize
            cachedDrawableSize = drawableSize
            ensureMSAATexture(size: drawableSize)
            os_unfair_lock_unlock(&renderLock)
            rebindCVDisplayLink(displayID: arID)
            existingWin.orderFrontRegardless()
            return
        }

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.setFrame(frame, display: true)
        win.level = .screenSaver
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        let view = SpatialMetalLayerView(frame: CGRect(origin: .zero, size: frame.size))
        let layer = view.metalLayer
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.contentsScale = scale
        layer.drawableSize = drawableSize
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3 // Triple-buffering prevents WindowServer contention stalls during rapid motion

        os_unfair_lock_lock(&renderLock)
        cachedDrawableSize = drawableSize
        ensureMSAATexture(size: drawableSize)
        self.metalView = view
        os_unfair_lock_unlock(&renderLock)

        win.contentView = view
        win.orderFrontRegardless()

        self.arWindow = win
        self.hasInitialRecenter = false
        self.wasOffHeadPose = false
        self.putOnSteadyFrames = 0
        self.checked120HzSyncFallback = false
        self.renderThreadPromoted = false
        self.renderStartTime = CFAbsoluteTimeGetCurrent()

        rebindCVDisplayLink(displayID: arID)
    }

    func detachFromARScreen() {
        stopCVDisplayLink()
        os_unfair_lock_lock(&renderLock)
        metalView = nil
        msaaTexture = nil
        os_unfair_lock_unlock(&renderLock)
        arWindow?.orderOut(nil)
        arWindow = nil
        currentFPS = 0
        targetDisplayHz = 0
    }

    func recenterNow() {
        let snap = tracker.snapshot()
        os_unfair_lock_lock(&renderLock)
        pivotOrientation = HeadTracker.uprightOrientationFacing(snap.rawOrientation)
        hasInitialRecenter = true
        os_unfair_lock_unlock(&renderLock)
    }

    private func stopCVDisplayLink() {
        if let dl = cvDisplayLink {
            CVDisplayLinkStop(dl)
            cvDisplayLink = nil
        }
    }

    private func rebindCVDisplayLink(displayID: CGDirectDisplayID) {
        stopCVDisplayLink()
        var dl: CVDisplayLink?
        guard CVDisplayLinkCreateWithCGDisplay(displayID, &dl) == kCVReturnSuccess,
              let link = dl else { return }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, { _, _, inOutputTime, _, _, userInfo -> CVReturn in
            guard let userInfo = userInfo else { return kCVReturnSuccess }
            let outputHostTime = inOutputTime.pointee.hostTime
            autoreleasepool {
                let renderer = Unmanaged<SpatialRenderer>.fromOpaque(userInfo).takeUnretainedValue()
                renderer.renderFrameOnVSyncThread(outputHostTime: outputHostTime)
            }
            return kCVReturnSuccess
        }, selfPtr)

        let period = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(link)
        if period.timeValue > 0 {
            targetDisplayHz = Int((Double(period.timeScale) / Double(period.timeValue)).rounded())
        }
        cvDisplayLink = link
        CVDisplayLinkStart(link)
    }

    private func ensureMSAATexture(size: CGSize) {
        let w = max(1, Int(size.width))
        let h = max(1, Int(size.height))
        if let tex = msaaTexture, tex.width == w, tex.height == h { return }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.textureType = .type2DMultisample
        desc.sampleCount = msaaSampleCount
        desc.usage = .renderTarget
        if #available(macOS 11.0, *) {
            desc.storageMode = .memoryless // Zero external memory bandwidth on Apple M-series GPU!
        } else {
            desc.storageMode = .private
        }
        msaaTexture = device.makeTexture(descriptor: desc)
    }

    private func ensureMesh(aspect: Float, effectiveScale: Float, curved: Bool) {
        let roundedAspect = (aspect * 100).rounded() / 100
        let key = "\(roundedAspect)-\(effectiveScale)-\(curved)"
        guard key != builtMeshKey else { return }
        builtMeshKey = key

        let baseHeight: Float = 1.06 * effectiveScale
        let baseWidth: Float = baseHeight * aspect
        let curveRadius: Float = (aspect > 2.0) ? 2.65 : 3.1 // Tighter ergonomic wrap for 21:9 ultrawide!
        let segments = curved ? 64 : 1

        var verts: [SpatialVertex] = []
        var indices: [UInt16] = []
        verts.reserveCapacity((segments + 1) * 2)
        indices.reserveCapacity(segments * 6)

        let halfH = baseHeight * 0.5
        let totalAngle = baseWidth / curveRadius

        for i in 0...segments {
            let u = Float(i) / Float(segments)
            let x: Float
            let z: Float
            if curved {
                let theta = (u - 0.5) * totalAngle
                x = sin(theta) * curveRadius
                z = curveRadius - cos(theta) * curveRadius
            } else {
                x = (u - 0.5) * baseWidth
                z = 0
            }
            verts.append(SpatialVertex(position: SIMD3<Float>(x, -halfH, z), texCoord: SIMD2<Float>(u, 1.0)))
            verts.append(SpatialVertex(position: SIMD3<Float>(x,  halfH, z), texCoord: SIMD2<Float>(u, 0.0)))
        }

        for i in 0..<segments {
            let b = UInt16(i * 2)
            indices.append(b); indices.append(b + 2); indices.append(b + 1)
            indices.append(b + 1); indices.append(b + 2); indices.append(b + 3)
        }

        vertexBuffer = device.makeBuffer(bytes: verts, length: MemoryLayout<SpatialVertex>.stride * verts.count, options: .storageModeShared)
        indexBuffer = device.makeBuffer(bytes: indices, length: MemoryLayout<UInt16>.stride * indices.count, options: .storageModeShared)
        indexCount = indices.count
    }

    // MARK: - Dedicated 120Hz Hardware VSync Render Thread (with Software Late Latching)

    private func renderFrameOnVSyncThread(outputHostTime: UInt64) {
        if !renderThreadPromoted {
            renderThreadPromoted = true
            RealtimeThreadHelper.promoteCurrentThread(periodMs: 8.33, computationMs: 1.5, constraintMs: 4.0)
        }

        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        guard let view = metalView else { return }
        let layer = view.metalLayer
        let drawSize = cachedDrawableSize

        // Auto-Adaptive 120Hz Unlock: if hardware VSync is >=90Hz but WindowServer throttles displaySyncEnabled to 60Hz,
        // disable layer displaySync so 120Hz CVDisplayLink paces frames directly at full 120 FPS!
        if !checked120HzSyncFallback && targetDisplayHz >= 90 && (CFAbsoluteTimeGetCurrent() - renderStartTime) > 1.8 {
            checked120HzSyncFallback = true
            if currentFPS > 10.0 && currentFPS < 72.0 {
                layer.displaySyncEnabled = false
            }
        }

        // 1. Acquire drawable FIRST (Software Late Latching: do NOT sample IMU until drawable is ready!)
        guard let drawable = layer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer() else { return }

        // 2. Immediately sample freshest 1000Hz IMU pose predicted to exact hardware OLED scanout timestamp!
        let snap = tracker.snapshotLateLatched(targetScanoutHostTime: outputHostTime, panelDelaySeconds: 0.007)
        if !hasInitialRecenter && !snap.isCalibrating && snap.sampleRateHz > 10 {
            hasInitialRecenter = true
            pivotOrientation = HeadTracker.uprightOrientationFacing(snap.rawOrientation)
        }

        // Smart Put-On Auto-Recenter: if glasses were upside-down/folded on desk and then placed upright on head
        let absRoll = abs(snap.eulerDeg.z)
        let absPitch = abs(snap.eulerDeg.x)
        if absRoll > 75.0 || absPitch > 65.0 {
            wasOffHeadPose = true
            putOnSteadyFrames = 0
        } else if wasOffHeadPose && absRoll < 28.0 && absPitch < 35.0 {
            putOnSteadyFrames += 1
            if putOnSteadyFrames >= 50 {
                wasOffHeadPose = false
                putOnSteadyFrames = 0
                pivotOrientation = HeadTracker.uprightOrientationFacing(snap.rawOrientation)
            }
        }

        // 3. Resolve texture & aspect ratio
        var retainedCVTex: CVMetalTexture?
        var activeTexture: MTLTexture = standbyHUD.texture
        var contentAspect: Float = 16.0 / 9.0

        if let frame = capturer.currentFrame() {
            let pb = frame.pixelBuffer
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            var cvTex: CVMetalTexture?
            if CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, textureCache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex
            ) == kCVReturnSuccess, let cvTex = cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
                retainedCVTex = cvTex
                activeTexture = mtlTex
                contentAspect = frame.aspect
            }
        } else {
            standbyHUD.updateIfNeeded(
                statusText: statusMessage,
                modeLabel: modeLabel,
                fps: currentFPS,
                imuHz: snap.sampleRateHz,
                euler: snap.eulerDeg
            )
        }

        // 4. Compute model & view transforms according to tracking mode
        let camQuat = snap.predictedOrientation
        let viewMat: simd_float4x4
        let modelMat: simd_float4x4
        let effectiveScale: Float
        let useCurved: Bool

        switch trackingMode {
        case .anchor:
            viewMat = simd_float4x4(simd_inverse(camQuat))
            modelMat = simd_float4x4(pivotOrientation) * Self.translation(0, 0, -screenDistance)
            effectiveScale = screenScale
            useCurved = isCurved

        case .smoothFollow:
            let target = HeadTracker.uprightOrientationFacing(snap.rawOrientation)
            let dotVal = abs(simd_dot(pivotOrientation.vector, target.vector))
            let angleDeg = acos(min(1.0, max(-1.0, dotVal))) * 2.0 * (180.0 / .pi)
            if angleDeg > 3.5 {
                let factor = min(0.14, max(0.015, (angleDeg - 3.5) * 0.004))
                pivotOrientation = simd_slerp(pivotOrientation, target, factor)
            }
            viewMat = simd_float4x4(simd_inverse(camQuat))
            modelMat = simd_float4x4(pivotOrientation) * Self.translation(0, 0, -screenDistance)
            effectiveScale = screenScale
            useCurved = isCurved

        case .sideview:
            let target = camQuat
            pivotOrientation = simd_slerp(pivotOrientation, target, 0.18)
            viewMat = simd_float4x4(simd_inverse(camQuat))
            modelMat = simd_float4x4(pivotOrientation) * Self.translation(0.36, 0.19, -2.2)
            effectiveScale = 0.46
            useCurved = false
        }

        ensureMesh(aspect: contentAspect, effectiveScale: effectiveScale, curved: useCurved)
        ensureMSAATexture(size: drawSize)

        guard let vBuf = vertexBuffer,
              let iBuf = indexBuffer,
              let msaaTex = msaaTexture else { return }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = msaaTex
        rpd.colorAttachments[0].resolveTexture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .multisampleResolve
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

        let viewportAspect = Float(drawSize.width / max(1.0, drawSize.height))
        let projMat = Self.perspective(fovYDeg: fovVerticalDegrees, aspect: viewportAspect, nearZ: 0.1, farZ: 50.0)
        var uniforms = SpatialUniforms(
            mvp: projMat * viewMat * modelMat,
            texelSize: SIMD2<Float>(1.0 / Float(activeTexture.width), 1.0 / Float(activeTexture.height)),
            sharpness: textSharpness,
            aspect: contentAspect
        )

        enc.setRenderPipelineState(pipelineState)
        enc.setVertexBuffer(vBuf, offset: 0, index: 0)
        enc.setVertexBytes(&uniforms, length: MemoryLayout<SpatialUniforms>.stride, index: 1)
        enc.setFragmentTexture(activeTexture, index: 0)
        enc.setFragmentSamplerState(samplerState, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<SpatialUniforms>.stride, index: 1)
        enc.drawIndexedPrimitives(
            type: .triangle,
            indexCount: indexCount,
            indexType: .uint16,
            indexBuffer: iBuf,
            indexBufferOffset: 0
        )
        enc.endEncoding()

        if let texRef = retainedCVTex {
            cmdBuf.addCompletedHandler { _ in _ = texRef }
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()

        fpsCount += 1
        let now = CFAbsoluteTimeGetCurrent()
        if now - fpsWindowStart >= 0.5 {
            currentFPS = Double(fpsCount) / (now - fpsWindowStart)
            fpsCount = 0
            fpsWindowStart = now
        }
    }

    private static func perspective(fovYDeg: Float, aspect: Float, nearZ: Float, farZ: Float) -> simd_float4x4 {
        let fovRad = fovYDeg * (.pi / 180.0)
        let ys = 1.0 / tan(fovRad * 0.5)
        let xs = ys / aspect
        let zs = farZ / (nearZ - farZ)
        return simd_float4x4(columns: (
            SIMD4<Float>(xs, 0, 0, 0),
            SIMD4<Float>(0, ys, 0, 0),
            SIMD4<Float>(0, 0, zs, -1),
            SIMD4<Float>(0, 0, zs * nearZ, 0)
        ))
    }

    private static func translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(x, y, z, 1)
        return m
    }
}
