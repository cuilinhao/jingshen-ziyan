#if os(iOS)
import Combine
import Metal
import QuartzCore
import UIKit
import BokehCore
import BokehMetal

/// 拍完照之后的「后期调景深」：和 iPhone 相册里改 ƒ 值、换对焦点一样。
/// 原图和深度图都在，每次参数变化就重新渲染：在 GPU 上（和实时预览同一套 Metal 着色器），
/// GPU 不可用时退回 CPU 参考实现。
///
/// 分级渲染策略（交互流畅 + 成片全分辨率一致）：
///  - 拖动光圈刻度 / 点选对焦点时先按 `interactiveLongSide`（默认 1440）快速出图，降低交互延迟与显存峰值；
///  - 停止操作 `fullResUpgradeDelay`（默认 0.25s）后自动无缝升级到原图全分辨率（3024）；
///  - 点击保存时调用 `renderFullResolution`，确保导出成片 100% 为全分辨率结果。
public final class PhotoBokehEditor: ObservableObject, @unchecked Sendable {
    @Published public private(set) var image: UIImage?
    @Published public private(set) var isRendering = false
    @Published public private(set) var isFullResolution = false
    @Published public private(set) var renderMilliseconds: Double = 0
    /// 对焦距离（米）；相对深度的照片为 0
    @Published public private(set) var focusDistanceMeters: Float = 0
    /// 不虚化的原图（光圈拨到「关闭」时显示、保存它）；第一次 `prepareOriginal()` 以后才有
    @Published public private(set) var originalImage: UIImage?

    public let photo: CapturedDepthPhoto
    /// 只在 `lensModel = .thinLens` 时使用
    public var virtualFocalLength: Float = 52
    /// 对焦面前后的全清晰区（相对对焦距离）
    public var focusTolerance: Float = 0.06
    /// 虚化模型（默认按系统相机标定）
    public var lensModel: LensParameters.Model = .system
    /// 对焦的主体整个保持清晰
    public var keepSubjectSharp = true
    /// 模糊部分在几分之一的分辨率上计算
    public var blurDownscale = 3
    /// 交互拖动 / 点按时的快速预览长边（像素）；原图不超过它时直接全分辨率渲染
    public var interactiveLongSide = 1440
    /// 交互停止多久后自动升级到原图全分辨率（秒）
    public var fullResUpgradeDelay: TimeInterval = 0.25

    /// 所有编辑器共用一个 GPU 渲染器（着色器只编译一次），只在这个队列上用
    private static let queue = DispatchQueue(label: "depthbokeh.editor", qos: .userInitiated)
    private static var gpu: MetalBokehRenderer?
    private static var gpuUnavailable = false

    private struct RenderRequest {
        var fNumber: Float
        var focus: CGPoint
        var useLock: Bool
        var fullResolution: Bool
    }

    private struct RenderTarget {
        var sourceTexture: MTLTexture
        var outputTexture: MTLTexture
        var readback: MTLBuffer
        var width: Int
        var height: Int
    }

    private let lock = NSLock()
    private var pending: RenderRequest?
    private var latestParams: (fNumber: Float, focus: CGPoint, useLock: Bool)?
    private var lastFullRes: (fNumber: Float, focus: CGPoint, useLock: Bool, image: UIImage)?
    private var fullResCompletions: [(UIImage?) -> Void] = []
    private var fullResTimer: DispatchWorkItem?
    /// 拍照时锁定了对焦：在编辑器里重新点对焦点之前，用锁定的对焦距离（lock 保护）
    private var useLockedFocus = true
    private var busy = false

    // 以下只在 queue 上访问
    private var cpuRenderer: BokehRenderer?
    private var interactiveImage: PlanarImage?
    private var interactiveTarget: RenderTarget?
    private var fullTarget: RenderTarget?
    private var colors: PlanarImage?

    public init(photo: CapturedDepthPhoto) {
        self.photo = photo
        request(fNumber: photo.fNumber, focus: photo.focusPoint)
    }

    /// 在后台把原图转成 UIImage（照片分辨率要几十毫秒），只做一次
    public func prepareOriginal(completion: ((UIImage?) -> Void)? = nil) {
        if let existing = originalImage {
            completion?(existing)
            return
        }
        let photo = self.photo
        Self.queue.async {
            let ui = ImageBridge.uiImage(from: photo.image, orientation: photo.orientation)
            DispatchQueue.main.async {
                if self.originalImage == nil { self.originalImage = ui }
                completion?(self.originalImage ?? ui)
            }
        }
    }

    deinit {
        lock.lock()
        fullResTimer?.cancel()
        fullResTimer = nil
        lock.unlock()
        // 照片分辨率的中间结果有一两百 MB：编辑器关了就还回去（着色器留着，下次打开不用再编译）
        Self.queue.async { Self.gpu?.purgeIntermediates() }
    }

    /// - Parameter focus: 原图归一化坐标
    public func request(fNumber: Float, focus: CGPoint) {
        let needsInteractive = interactiveLongSide > 0 && photo.image.longSide > interactiveLongSide
        lock.lock()
        if focus != photo.focusPoint { useLockedFocus = false }
        let useLock = useLockedFocus
        latestParams = (fNumber, focus, useLock)
        fullResTimer?.cancel()
        fullResTimer = nil
        pending = RenderRequest(fNumber: fNumber, focus: focus, useLock: useLock, fullResolution: !needsInteractive)
        let shouldStart = !busy
        if shouldStart { busy = true }
        if needsInteractive {
            let delay = max(0.05, fullResUpgradeDelay)
            let work = DispatchWorkItem { [weak self] in
                self?.enqueueFullResolutionUpgrade(fNumber: fNumber, focus: focus, useLock: useLock)
            }
            fullResTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        lock.unlock()
        if shouldStart {
            DispatchQueue.main.async { self.isRendering = true }
            Self.queue.async { self.drain() }
        }
    }

    /// 确保当前参数已完成全分辨率渲染并返回结果（用于保存到相册）
    public func renderFullResolution(completion: @escaping (UIImage?) -> Void) {
        lock.lock()
        guard let params = latestParams else {
            lock.unlock()
            DispatchQueue.main.async { completion(self.image) }
            return
        }
        if let cached = lastFullRes,
           cached.fNumber == params.fNumber, cached.focus == params.focus, cached.useLock == params.useLock {
            lock.unlock()
            DispatchQueue.main.async { completion(cached.image) }
            return
        }
        fullResTimer?.cancel()
        fullResTimer = nil
        fullResCompletions.append(completion)
        pending = RenderRequest(fNumber: params.fNumber, focus: params.focus, useLock: params.useLock,
                                fullResolution: true)
        let shouldStart = !busy
        if shouldStart { busy = true }
        lock.unlock()
        if shouldStart {
            DispatchQueue.main.async { self.isRendering = true }
            Self.queue.async { self.drain() }
        }
    }

    private func enqueueFullResolutionUpgrade(fNumber: Float, focus: CGPoint, useLock: Bool) {
        lock.lock()
        guard let latest = latestParams,
              latest.fNumber == fNumber, latest.focus == focus, latest.useLock == useLock else {
            lock.unlock()
            return
        }
        if let cached = lastFullRes,
           cached.fNumber == fNumber, cached.focus == focus, cached.useLock == useLock {
            lock.unlock()
            return
        }
        // 如果队列里已经有更新的交互请求，等新的请求自己触发升级
        if pending != nil {
            lock.unlock()
            return
        }
        pending = RenderRequest(fNumber: fNumber, focus: focus, useLock: useLock, fullResolution: true)
        let shouldStart = !busy
        if shouldStart { busy = true }
        lock.unlock()
        if shouldStart {
            DispatchQueue.main.async { self.isRendering = true }
            Self.queue.async { self.drain() }
        }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let p = pending else {
                busy = false
                lock.unlock()
                DispatchQueue.main.async { self.isRendering = false }
                return
            }
            pending = nil
            lock.unlock()

            let t0 = CACurrentMediaTime()
            let res = render(fNumber: p.fNumber, focus: p.focus,
                             lockedFocus: p.useLock ? photo.lockedFocusDisparity : nil,
                             fullResolution: p.fullResolution)
            let ui = res.image, focusD = res.focusDisparity
            let ms = (CACurrentMediaTime() - t0) * 1000
            let tier = p.fullResolution ? "全分辨率" : "交互预览"
            print(String(format: "[Photo] 编辑器渲染（%@）ƒ%.1f 对焦(%.2f,%.2f) d=%.3f 层=%d hair=%d %.0fms",
                         tier, p.fNumber, Double(p.focus.x), Double(p.focus.y), focusD, res.layers,
                         res.hasHair ? 1 : 0, ms))

            var callbacks: [(UIImage?) -> Void] = []
            var matchesLatest = true
            lock.lock()
            if let latest = latestParams {
                matchesLatest = latest.fNumber == p.fNumber && latest.focus == p.focus && latest.useLock == p.useLock
            }
            if p.fullResolution {
                if let ui { lastFullRes = (p.fNumber, p.focus, p.useLock, ui) }
                if matchesLatest && pending == nil {
                    callbacks = fullResCompletions
                    fullResCompletions.removeAll()
                }
            }
            lock.unlock()

            DispatchQueue.main.async {
                if let ui, matchesLatest {
                    self.image = ui
                    self.isFullResolution = p.fullResolution
                }
                self.renderMilliseconds = ms
                // 相对深度换算不出米，显示 0（界面上显示「相对深度」）
                self.focusDistanceMeters = self.photo.isRelativeDepth ? 0 : 1 / max(focusD, 1e-3)
                for cb in callbacks { cb(ui) }
            }
        }
    }

    /// queue：交互预览图像（长边 <= interactiveLongSide），惰性缩放一次并复用
    private func renderImage(fullResolution: Bool) -> PlanarImage {
        let full = photo.image
        guard !fullResolution, interactiveLongSide > 0, full.longSide > interactiveLongSide else { return full }
        if let cached = interactiveImage { return cached }
        let s = Double(interactiveLongSide) / Double(full.longSide)
        let w = max(1, Int((Double(full.width) * s).rounded()))
        let h = max(1, Int((Double(full.height) * s).rounded()))
        let resized = full.resized(width: w, height: h)
        interactiveImage = resized
        return resized
    }

    /// queue
    private func render(fNumber: Float, focus: CGPoint, lockedFocus: Float?,
                        fullResolution: Bool) -> (image: UIImage?, focusDisparity: Float, layers: Int, hasHair: Bool) {
        let img = renderImage(fullResolution: fullResolution)
        var settings = LiveFrameAnalyzer.Settings()
        settings.blurDownscale = blurDownscale
        settings.focusTolerance = focusTolerance
        settings.lensModel = lensModel
        settings.virtualFocalLength = virtualFocalLength
        settings.keepSubjectSharp = keepSubjectSharp
        settings.layersPerSide = RenderQuality.photo.layersPerSide
        // 按颜色补主体边缘用的小图（和深度图一样大），每张照片算一次
        let d = photo.disparity
        if colors == nil { colors = photo.image.resized(width: d.width, height: d.height) }
        // 对焦、相对深度的分母、分层、主体种子：和实时预览同一套规则
        let plan = LiveFrameAnalyzer.stillPlan(disparity: d, relativeDepth: photo.isRelativeDepth, colors: colors,
                                               fNumber: fNumber, focusPoint: (Float(focus.x), Float(focus.y)),
                                               personMask: photo.personMask, outputLongSide: img.longSide,
                                               settings: settings, objectLabels: photo.objectLabels,
                                               personInstances: photo.personInstances,
                                               focalLength35mm: photo.focalLength35mm,
                                               lockedFocusDisparity: lockedFocus,
                                               highlightExclusion: photo.highlightExclusion,
                                               faceBand: photo.faceBand, glassesMatte: photo.glassesMatte,
                                               glassesFollowDepth: photo.glassesFollowDepth,
                                               glassesDepth: photo.glassesDepth,
                                               hairMatte: photo.hairMatte)
        let layers = plan.layerCenters.count
        let hasHair = plan.seeds?.hair != nil
        if let ui = renderOnGPU(plan, image: img, fullResolution: fullResolution) {
            return (ui, plan.focusDisparity, layers, hasHair)
        }
        return (renderOnCPU(plan, image: img), plan.focusDisparity, layers, hasHair)
    }

    private func target(for image: PlanarImage, fullResolution: Bool, gpu: MetalBokehRenderer) -> RenderTarget? {
        let cached = fullResolution ? fullTarget : interactiveTarget
        if let t = cached, t.width == image.width, t.height == image.height { return t }
        let w = image.width, h = image.height
        guard let source = gpu.makeTexture(from: image, pixelFormat: .rgba16Float) ?? gpu.makeTexture(from: image) else {
            return nil
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h,
                                                            mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let output = gpu.device.makeTexture(descriptor: desc),
              let readback = gpu.device.makeBuffer(length: w * h * 4, options: .storageModeShared) else { return nil }
        let built = RenderTarget(sourceTexture: source, outputTexture: output, readback: readback, width: w, height: h)
        if fullResolution { fullTarget = built } else { interactiveTarget = built }
        return built
    }

    private func renderOnGPU(_ plan: FramePlan, image img: PlanarImage, fullResolution: Bool) -> UIImage? {
        if Self.gpu == nil && !Self.gpuUnavailable {
            Self.gpu = try? MetalBokehRenderer()
            Self.gpuUnavailable = Self.gpu == nil
        }
        guard let gpu = Self.gpu,
              let target = target(for: img, fullResolution: fullResolution, gpu: gpu),
              let cb = gpu.commandQueue.makeCommandBuffer() else { return nil }
        let w = target.width, h = target.height
        cb.label = fullResolution ? "照片编辑(全分辨率)" : "照片编辑(交互预览)"
        gpu.encode(plan: plan, quality: .photo, refinePasses: 2, source: target.sourceTexture,
                   output: target.outputTexture, encodeSRGB: true, temporal: nil, commandBuffer: cb)
        guard let blit = cb.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: target.outputTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: target.readback, destinationOffset: 0,
                  destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }
        // BGRA（小端 32 位 XRGB）→ CGImage
        let data = Data(bytes: target.readback.contents(), count: w * h * 4)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                                        | CGImageAlphaInfo.noneSkipFirst.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: photo.orientation)
    }

    /// GPU 不可用时的 CPU 参考实现（慢：整张照片要一两秒）
    private func renderOnCPU(_ plan: FramePlan, image img: PlanarImage) -> UIImage? {
        let renderer = cpuRenderer ?? BokehRenderer()
        cpuRenderer = renderer
        let hint = plan.seeds.map { SubjectHint(point: plan.focusPoint, parameters: plan.matte, seeds: $0) }
        let out = renderer.renderDetailPreserving(full: img, disparity: plan.depth, lens: plan.lens,
                                                  lowLongSide: plan.lowLongSide, quality: .photo, refinePasses: 2,
                                                  subject: hint, layerCenters: plan.layerCenters)
        return ImageBridge.uiImage(from: out, orientation: photo.orientation)
    }
}
#endif
