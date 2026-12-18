#if os(iOS)
import Foundation
import CoreML
import CoreImage
import CoreVideo
import CoreGraphics
import ImageIO
import BokehCore

/// 静态照片发丝精细抠图（MODNet + ViTMatte-Small，双模型均随 App 本地打包，Apache-2.0）。
///
/// 流程（只在拍照 / 相册导入且画面中有人像时在后台队列调用，不影响实时预览）：
///  1. 按照片 EXIF 方向转正（只转不镜像），等比缩放到 640×640 并四周边缘补齐，跑 `MODNetPortraitF16` 得到人像粗遮罩
///     （能覆盖 Vision 漏掉的伸出辫子与飘丝）；
///  2. 把 MODNet 粗遮罩与 Vision 人像遮罩取并集生成三分图（`HairMatte.buildTrimap`）；
///  3. 把转正后的原图（768×768 边缘补齐）与三分图送入 `ViTMatteSmallW8`，得到发丝级高分辨率 alpha 遮罩；
///  4. 裁出有效画面区域，按同一旋转转回传感器像素方向返回。
///
/// 加载策略：仅在后台低优先级队列预编译 `.all`（神经网络引擎，单次推理 ~250ms；`.cpuAndGPU` 走 MPSGraph 推理
/// 超过 10 秒且首启竞争编译资源），首次装机编译期间不阻塞快门（未就绪时当张跳过，下一张即生效），系统缓存后再次启动
/// 仅需 1–2 秒。
final class HairMatteEstimator: @unchecked Sendable {

    static let shared = HairMatteEstimator()

    private static let modnetName = "MODNetPortraitF16"
    private static let vitmatteName = "ViTMatteSmallW8"

    private struct LoadedModels {
        let modnet: MLModel
        let modnetInput: String
        let modnetOutput: String
        let modnetSize: Int
        let modnetPixelFormat: OSType
        let vitmatte: MLModel
        let vitImageInput: String
        let vitTrimapInput: String
        let vitOutput: String
        let vitSize: Int
        let vitPixelFormat: OSType
    }

    private let stateLock = NSLock()
    private let inferLock = NSLock()
    private let aneQueue = DispatchQueue(label: "depthbokeh.hairmatte.ane", qos: .utility)

    private var models: LoadedModels?
    private var prepareStarted = false

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var modnetBuffer: CVPixelBuffer?
    private var vitImageBuffer: CVPixelBuffer?
    private var vitTrimapArray: MLMultiArray?

    private init() {}

    /// 后台预热：启动相机时调用，在低优先级队列预编译神经网络引擎版（重复调用安全，不阻塞拍照）。
    func prepare() {
        stateLock.lock()
        guard !prepareStarted else { stateLock.unlock(); return }
        prepareStarted = true
        stateLock.unlock()

        guard let urls = Self.bundledModelURLs() else {
            print("[HairMatte] 未找到本地模型 \(Self.modnetName) / \(Self.vitmatteName)")
            return
        }
        aneQueue.async { self.loadNeuralEnginePair(urls: urls) }
    }

    /// 估计静态照片的发丝级人像遮罩（传感器像素方向，0…1）；模型未就绪、推理失败或输出异常时返回 nil（绝不阻塞快门）。
    func estimate(cgImage: CGImage, orientation: CGImagePropertyOrientation,
                  personMask: FloatMap) -> FloatMap? {
        guard personMask.values.contains(where: { $0 > 0.5 }) else { return nil }
        stateLock.lock()
        let active = models
        stateLock.unlock()
        guard let m = active else {
            prepare()
            print("[HairMatte] 神经网络引擎版尚在后台预热，本次跳过发丝抠图")
            return nil
        }

        inferLock.lock()
        defer { inferLock.unlock() }

        let t0 = Date()
        let turns = CameraImageOrientation.quarterTurns(for: orientation)
        let rotation = [CGImagePropertyOrientation.up, .right, .down, .left][turns]
        let source = CIImage(cgImage: cgImage)

        // 1. MODNet 粗遮罩（640×640，等比缩放 + 边缘像素补齐）
        guard let modIn = renderSquareInput(from: source, size: m.modnetSize, pixelFormat: m.modnetPixelFormat,
                                            orientation: rotation, buffer: &modnetBuffer),
              let modRaw = runMODNet(m, pixelBuffer: modIn.buffer) else { return nil }
        let modCrop = Self.crop(modRaw, width: m.modnetSize, height: m.modnetSize, rect: modIn.validPixels)

        // 2. 转正原图到 ViTMatte 输入（768×768），在有效画面尺寸上构建三分图并边缘补齐到 768×768
        guard let vitIn = renderSquareInput(from: source, size: m.vitSize, pixelFormat: m.vitPixelFormat,
                                            orientation: rotation, buffer: &vitImageBuffer) else { return nil }
        let vr = vitIn.validPixels
        let vw = vr.x1 - vr.x0, vh = vr.y1 - vr.y0
        guard vw >= 2, vh >= 2 else { return nil }

        let uprightPerson = CameraImageOrientation.uprightMap(personMask, orientation: rotation)
        let coarseAtVit = modCrop.resized(width: vw, height: vh)
        let personAtVit = uprightPerson.resized(width: vw, height: vh)
        let trimapValid = HairMatte.buildTrimap(coarseMatte: coarseAtVit, personMask: personAtVit)

        guard let trimapArray = fillTrimapArray(trimapValid, validRect: vr, size: m.vitSize) else { return nil }

        // 3. ViTMatte-Small 精细发丝推理
        guard let vitRaw = runViTMatte(m, imageBuffer: vitIn.buffer, trimap: trimapArray) else { return nil }
        let alphaCrop = Self.crop(vitRaw, width: m.vitSize, height: m.vitSize, rect: vr)

        // 输出自检与诊断日志：防止芯片 FP16 异常导致全图泛滥覆盖、锁死景深调节
        let n = max(1, alphaCrop.values.count)
        var gt04 = 0, gt50 = 0
        var aMin: Float = 1, aMax: Float = 0
        for v in alphaCrop.values {
            if v > 0.04 { gt04 += 1 }
            if v > 0.50 { gt50 += 1 }
            if v < aMin { aMin = v }
            if v > aMax { aMax = v }
        }
        let visionFrac = Float(personAtVit.values.reduce(0) { $0 + ($1 > 0.5 ? 1 : 0) }) / Float(n)
        let modFrac = Float(coarseAtVit.values.reduce(0) { $0 + ($1 > 0.5 ? 1 : 0) }) / Float(n)
        let vit04Frac = Float(gt04) / Float(n)
        let vit50Frac = Float(gt50) / Float(n)
        let ms = Date().timeIntervalSince(t0) * 1000
        print(String(format: "[HairMatte] vision=%.1f%% mod=%.1f%% vit(>0.04=%.1f%% >0.5=%.1f%% min=%.2f max=%.2f) %.0fms",
                     visionFrac * 100, modFrac * 100, vit04Frac * 100, vit50Frac * 100, aMin, aMax, ms))
        if aMax < 0.05 || (visionFrac < 0.75 && (vit04Frac > 0.92 || aMin > 0.15)) {
            print("[HairMatte] 输出分布异常（已熔断跳过，避免影响景深调节）")
            return nil
        }

        // 4. 按同一旋转转回传感器像素方向
        return CameraImageOrientation.sensorMap(alphaCrop.values, width: alphaCrop.width,
                                                height: alphaCrop.height, orientation: rotation)
    }

    // MARK: - 模型查找与加载

    private static func bundledModelURLs() -> (modnet: URL, vitmatte: URL)? {
        func find(_ name: String) -> URL? {
            let needle = name.lowercased()
            for bundle in [Bundle.main, Bundle.module] {
                if let url = bundle.url(forResource: name, withExtension: "mlmodelc") { return url }
                let urls = bundle.urls(forResourcesWithExtension: "mlmodelc", subdirectory: nil) ?? []
                if let url = urls.first(where: { $0.lastPathComponent.lowercased().contains(needle) }) { return url }
            }
            return nil
        }
        guard let mod = find(modnetName), let vit = find(vitmatteName) else { return nil }
        return (mod, vit)
    }

    private func loadNeuralEnginePair(urls: (modnet: URL, vitmatte: URL)) {
        let t0 = Date()
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let mod = try? MLModel(contentsOf: urls.modnet, configuration: config),
              let vit = try? MLModel(contentsOf: urls.vitmatte, configuration: config),
              let built = Self.inspect(modnet: mod, vitmatte: vit) else {
            print("[HairMatte] 神经网络引擎版加载失败")
            stateLock.lock()
            prepareStarted = false
            stateLock.unlock()
            return
        }
        print(String(format: "[HairMatte] 神经网络引擎版加载完成（MODNet %d / ViTMatte %d），用时 %.1f 秒",
                     built.modnetSize, built.vitSize, Date().timeIntervalSince(t0)))
        stateLock.lock()
        models = built
        stateLock.unlock()
    }

    private static func inspect(modnet: MLModel, vitmatte: MLModel) -> LoadedModels? {
        let md = modnet.modelDescription
        guard let modIn = md.inputDescriptionsByName.values.first(where: { $0.type == .image }),
              let modC = modIn.imageConstraint,
              let modOut = md.outputDescriptionsByName.values.first else { return nil }

        let vd = vitmatte.modelDescription
        guard let vitImgIn = vd.inputDescriptionsByName.values.first(where: { $0.type == .image }),
              let vitC = vitImgIn.imageConstraint,
              let vitTriIn = vd.inputDescriptionsByName.values.first(where: { $0.type == .multiArray }),
              let vitOut = vd.outputDescriptionsByName.values.first else { return nil }

        return LoadedModels(modnet: modnet, modnetInput: modIn.name, modnetOutput: modOut.name,
                            modnetSize: max(modC.pixelsWide, modC.pixelsHigh),
                            modnetPixelFormat: modC.pixelFormatType,
                            vitmatte: vitmatte, vitImageInput: vitImgIn.name, vitTrimapInput: vitTriIn.name,
                            vitOutput: vitOut.name, vitSize: max(vitC.pixelsWide, vitC.pixelsHigh),
                            vitPixelFormat: vitC.pixelFormatType)
    }

    // MARK: - 预处理与推理

    private struct PixelRect {
        let x0: Int, y0: Int, x1: Int, y1: Int
    }

    /// 照片转正（只转不镜像）→ 等比缩放居中 → 四周用边缘像素补齐到 size×size（与 MonocularDepthEstimator.makeStillInput 一致）
    private func renderSquareInput(from source: CIImage, size: Int, pixelFormat: OSType,
                                   orientation: CGImagePropertyOrientation,
                                   buffer slot: inout CVPixelBuffer?) -> (buffer: CVPixelBuffer, validPixels: PixelRect)? {
        if slot == nil || CVPixelBufferGetWidth(slot!) != size || CVPixelBufferGetHeight(slot!) != size {
            var buf: CVPixelBuffer?
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
            CVPixelBufferCreate(kCFAllocatorDefault, size, size, pixelFormat, attrs as CFDictionary, &buf)
            slot = buf
        }
        guard let buffer = slot else { return nil }
        var image = source.oriented(orientation)
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        guard image.extent.width > 0, image.extent.height > 0 else { return nil }

        let S = CGFloat(size)
        let scale = min(S / image.extent.width, S / image.extent.height)
        let sw = image.extent.width * scale
        let sh = image.extent.height * scale
        let ox = (S - sw) / 2
        let oy = (S - sh) / 2
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: ox, y: oy))
            .clampedToExtent()
            .cropped(to: CGRect(x: 0, y: 0, width: S, height: S))
        ciContext.render(image, to: buffer)

        // 画面上下左右居中，Core Image 左下角原点与顶左原点下有效区对称一致；向内收整避免带进补边像素
        let x0 = max(0, Int((ox - 0.01).rounded(.up)))
        let y0 = max(0, Int((oy - 0.01).rounded(.up)))
        let x1 = min(size, Int((ox + sw + 0.01).rounded(.down)))
        let y1 = min(size, Int((oy + sh + 0.01).rounded(.down)))
        guard x1 - x0 >= 2, y1 - y0 >= 2 else { return nil }
        return (buffer, PixelRect(x0: x0, y0: y0, x1: x1, y1: y1))
    }

    private func fillTrimapArray(_ valid: FloatMap, validRect vr: PixelRect, size: Int) -> MLMultiArray? {
        if vitTrimapArray == nil || vitTrimapArray!.shape.last?.intValue != size {
            vitTrimapArray = try? MLMultiArray(shape: [1, 1, NSNumber(value: size), NSNumber(value: size)],
                                               dataType: .float16)
        }
        guard let arr = vitTrimapArray else { return nil }
        let vw = valid.width, vh = valid.height
        let strides = arr.strides.map { $0.intValue }
        let rowStride = strides[strides.count - 2]
        let colStride = strides[strides.count - 1]
        valid.values.withUnsafeBufferPointer { src in
            arr.withUnsafeMutableBufferPointer(ofType: Float16.self) { dst, _ in
                for y in 0..<size {
                    let sy = min(max(y - vr.y0, 0), vh - 1)
                    let sRow = sy * vw
                    let dRow = y * rowStride
                    for x in 0..<size {
                        let sx = min(max(x - vr.x0, 0), vw - 1)
                        dst[dRow + x * colStride] = Float16(src[sRow + sx])
                    }
                }
            }
        }
        return arr
    }

    private func runMODNet(_ m: LoadedModels, pixelBuffer: CVPixelBuffer) -> [Float]? {
        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [m.modnetInput: MLFeatureValue(pixelBuffer: pixelBuffer)])
            let out = try m.modnet.prediction(from: input)
            guard let arr = out.featureValue(for: m.modnetOutput)?.multiArrayValue else { return nil }
            return Self.readMultiArray(arr, expectedWidth: m.modnetSize, expectedHeight: m.modnetSize)
        } catch {
            print("[HairMatte] MODNet 推理失败：\(error)")
            return nil
        }
    }

    private func runViTMatte(_ m: LoadedModels, imageBuffer: CVPixelBuffer, trimap: MLMultiArray) -> [Float]? {
        do {
            let input = try MLDictionaryFeatureProvider(dictionary: [
                m.vitImageInput: MLFeatureValue(pixelBuffer: imageBuffer),
                m.vitTrimapInput: MLFeatureValue(multiArray: trimap),
            ])
            let out = try m.vitmatte.prediction(from: input)
            guard let arr = out.featureValue(for: m.vitOutput)?.multiArrayValue else { return nil }
            return Self.readMultiArray(arr, expectedWidth: m.vitSize, expectedHeight: m.vitSize)
        } catch {
            print("[HairMatte] ViTMatte 推理失败：\(error)")
            return nil
        }
    }

    private static func readMultiArray(_ arr: MLMultiArray, expectedWidth: Int, expectedHeight: Int) -> [Float]? {
        let shape = arr.shape.map { $0.intValue }
        let strides = arr.strides.map { $0.intValue }
        guard shape.count >= 2 else { return nil }
        let h = shape[shape.count - 2], w = shape[shape.count - 1]
        guard w == expectedWidth, h == expectedHeight else { return nil }
        let rowStride = strides[strides.count - 2], colStride = strides[strides.count - 1]
        var values = [Float](repeating: 0, count: w * h)
        switch arr.dataType {
        case .float16:
            arr.withUnsafeBufferPointer(ofType: Float16.self) { ptr in
                for y in 0..<h {
                    let sRow = y * rowStride, dRow = y * w
                    for x in 0..<w {
                        let v = Float(ptr[sRow + x * colStride])
                        values[dRow + x] = v.isFinite ? min(max(v, 0), 1) : 0
                    }
                }
            }
        case .float32:
            arr.withUnsafeBufferPointer(ofType: Float.self) { ptr in
                for y in 0..<h {
                    let sRow = y * rowStride, dRow = y * w
                    for x in 0..<w {
                        let v = ptr[sRow + x * colStride]
                        values[dRow + x] = v.isFinite ? min(max(v, 0), 1) : 0
                    }
                }
            }
        default:
            return nil
        }
        return values
    }

    private static func crop(_ values: [Float], width w: Int, height h: Int, rect r: PixelRect) -> FloatMap {
        let cw = r.x1 - r.x0, ch = r.y1 - r.y0
        if r.x0 == 0 && r.y0 == 0 && cw == w && ch == h {
            return FloatMap(width: w, height: h, values: values)
        }
        var out = [Float](repeating: 0, count: cw * ch)
        for y in 0..<ch {
            let srcStart = (r.y0 + y) * w + r.x0
            let dstStart = y * cw
            for x in 0..<cw { out[dstStart + x] = values[srcStart + x] }
        }
        return FloatMap(width: cw, height: ch, values: out)
    }
}
#endif
