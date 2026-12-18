#if os(iOS)
@preconcurrency import AVFoundation
import CoreVideo
import Metal
import QuartzCore
import UIKit
import BokehCore
import BokehMetal

/// `DepthCameraController` 实时帧处理与预览渲染管线扩展（`dataQueue` + AVFoundation 视频/深度同步回调）。
extension DepthCameraController {

    private struct CameraTexture {
        let texture: MTLTexture
        let ref: CVMetalTexture
    }

    /// 机身发热程度（系统压力 / 发热状态）：0 = 正常，1 = serious，2 = critical
    func powerLevel() -> Int {
        paramLock.lock()
        let pressure = _pressureLevel
        paramLock.unlock()
        let thermal: Int
        switch ProcessInfo.processInfo.thermalState {
        case .serious: thermal = 1
        case .critical: thermal = 2
        default: thermal = 0
        }
        return max(pressure, thermal)
    }

    /// 相机帧直接当纹理用（不拷贝）。`.bgra8Unorm_srgb`：GPU 读出来已经是线性光
    private func cameraTexture(_ pixelBuffer: CVPixelBuffer) -> CameraTexture? {
        guard let cache = textureCache else { return nil }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        var cv: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil,
                                                        .bgra8Unorm_srgb, w, h, 0, &cv) == kCVReturnSuccess,
              let cv, let texture = CVMetalTextureGetTexture(cv) else { return nil }
        return CameraTexture(texture: texture, ref: cv)
    }

    /// 输出纹理（4 张轮流用：GPU 上最多 2 帧，屏幕上显示的那张不会被正在算的帧覆盖）。
    /// fresh = 换相机后的第一帧：整组换新的，旧的那张留在屏幕上淡出
    private func nextOutput(width: Int, height: Int, fresh: Bool) -> MTLTexture? {
        guard let gpu else { return nil }
        if fresh || outputs.first.map({ $0.width != width || $0.height != height }) == true {
            outputs = []
            outputIndex = 0
        }
        if outputs.count < 4 {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                             mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let t = gpu.device.makeTexture(descriptor: d) else { return nil }
            outputs.append(t)
            outputIndex = outputs.count - 1
            return t
        }
        outputIndex = (outputIndex + 1) % outputs.count
        return outputs[outputIndex]
    }

    func processFrame(_ sampleBuffer: CMSampleBuffer, depthData: AVDepthData?) {
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard !previewPaused,
              !minimumFrameTimestamp.isValid || CMTimeCompare(timestamp, minimumFrameTimestamp) >= 0,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // 着色器还在编译
        guard let gpu, let display else { return }
        // GPU 上最多 2 帧：再来就丢掉这一帧（延迟不累积，也不白算）
        guard framesInFlight < 2 else { return }
        let t0 = CACurrentMediaTime()
        // 同一帧的 AI 归一化和对焦分析必须看到同一个锁焦状态。
        let locked = focusLocked
        if lastFrameStart > 0 {
            let dt = t0 - lastFrameStart
            if dt > 0.005 && dt < 0.2 { frameInterval += (dt - frameInterval) * 0.2 }
        }
        lastFrameStart = t0

        // 省电：画面静止一会儿以后隔帧处理
        let power = powerLevel()
        frameCounter &+= 1
        if throttleWhenStill, routeReady, let still = stillSince, t0 - still > Self.stillThrottleDelay,
           frameCounter % 2 != 0 { return }

        // 1. 硬件深度。有的帧没有新深度（晚到被丢、深度帧率比视频低）：只在同一条线路里短暂沿用上一张，
        //    渲染时按画面的变化把上一帧的深度搬过来（depthAge）
        var hardware: FloatMap?
        var relative = false
        var depthAge = 0
        if let depthData {
            hardware = ImageBridge.disparityMap(from: depthData)
            relative = depthData.depthDataAccuracy == .relative
            cachedDepth = hardware
            cachedDepthRelative = relative
            cachedDepthTime = timestamp
            cachedDepthAge = 0
            freshDepthTimes.append(t0)
        } else if depthEnabled, let cached = cachedDepth, cachedDepthTime.isValid {
            let maxAge = depthExpected ? 0.5 : 0.1
            let age = CMTimeGetSeconds(CMTimeSubtract(timestamp, cachedDepthTime))
            if age.isFinite && age >= 0 && age <= maxAge {
                hardware = cached
                relative = cachedDepthRelative
                cachedDepthAge += 1
                depthAge = cachedDepthAge
            }
        }
        let hardwareFrame = hardware != nil
        if let previous = lastFrameUsedHardwareDepth, previous != hardwareFrame { resetDepthHistory() }
        lastFrameUsedHardwareDepth = hardwareFrame

        // 2. 这颗镜头没有深度硬件（0.5× 超广角）：AI 单目深度在独立队列上异步推理（不阻塞 dataQueue），
        //    推理未完成时沿用最近一次深度并递增 depthAge，由 GPU 的 StaleDepth 跟随画面运动搬运深度
        var disparity = hardware
        if disparity == nil, !depthExpected, let estimator = DepthModelStore.shared.estimator {
            monoRunner.submit(pixelBuffer: pixelBuffer, estimator: estimator, orientation: frameOrientation,
                              locked: locked, lockedRange: monoRange)
            if let snap = monoRunner.latest {
                let isFresh = snap.revision != lastConsumedMonoRevision
                lastConsumedMonoRevision = snap.revision
                lastMonoMap = snap.map
                monoRange = snap.range
                cachedMonoAge = isFresh ? 0 : (cachedMonoAge + 1)
                disparity = snap.map
                relative = true
                depthAge = cachedMonoAge
            }
        }
        let source: DepthSource = hardwareFrame ? hardwareSource : (disparity != nil ? .monocular : .unavailable)

        // 3. 换相机后：新相机出了 routeSettleFrames 帧才替换屏幕上保留的最后一帧
        let now = CACurrentMediaTime()
        if routeTracing, disparity != nil { traceMark { if $0.firstDepth == 0 { $0.firstDepth = now } } }
        var firstRouteFrame = false
        if !routeReady {
            routeFrames += 1
            if routeFrames == 1 {
                routeStart = now
                traceMark { $0.firstVideo = now }
            }
            let timedOut = now - routeStart > Self.routeDepthTimeout
            routeReady = (routeFrames >= Self.routeSettleFrames && (disparity != nil || previewBeforeDepth)) || timedOut
            guard routeReady else { return }
            firstRouteFrame = true
            depthFadePending = disparity == nil && !timedOut
        }
        var fadeToDepth = false
        if depthFadePending {
            if disparity != nil {
                depthFadePending = false
                fadeToDepth = true
            } else if now - routeStart > Self.routeDepthTimeout {
                depthFadePending = false
            }
        }
        if routeTracing {
            if firstRouteFrame { traceMark { $0.firstShown = now } }
            if !depthFadePending {
                routeTracing = false
                finishTrace(now: now)
            }
        }
        let crossfade = firstRouteFrame || fadeToDepth

        // 4. 数码变焦：从相机画面中间裁到刻度盘的倍率
        var zoomNow = previewZoom
        if firstRouteFrame, lastPublishedZoom > zoomNow * 1.01 {
            paramLock.lock()
            glideFrom = lastPublishedZoom
            glideStart = now
            zoomNow = glideValueLocked(at: now)
            paramLock.unlock()
            DispatchQueue.main.async { self.markGliding() }
        }
        let ahead = glideZoom(at: now + min(frameInterval + 0.012, 0.12))
        if ahead < zoomNow { zoomNow = ahead }
        let crop = max(1, zoomNow / max(streamZoom, 0.01))
        let frameZoom = streamZoom * crop
        lastFrameCrop = crop

        // 5. 输出尺寸固定，裁出来的那块缩放进去：拖刻度盘时尺寸不变，GPU 中间结果和跨帧历史不重建
        let W = CVPixelBufferGetWidth(pixelBuffer), H = CVPixelBufferGetHeight(pixelBuffer)
        let longSide = previewLongSide
        let scale = min(1, Double(longSide) / Double(max(W, H)))
        let outW = max(1, Int((Double(W) * scale).rounded())), outH = max(1, Int((Double(H) * scale).rounded()))
        let cw = Double(W) / Double(crop), ch = Double(H) / Double(crop)
        let region = MetalBokehRenderer.SourceRegion(x: Float((Double(W) - cw) / 2), y: Float((Double(H) - ch) / 2),
                                                     width: Float(cw), height: Float(ch))
        guard let camera = cameraTexture(pixelBuffer),
              let output = nextOutput(width: outW, height: outH, fresh: crossfade),
              let cb = gpu.commandQueue.makeCommandBuffer() else { return }
        cb.label = "预览帧"

        let text: String
        if let fullDisparity = disparity {
            paramLock.lock()
            let p = _focusPoint
            let tapped = focusResetPending
            focusResetPending = false
            paramLock.unlock()

            let segmentationOn = keepSubjectSharp && useSegmentation
            if segmentationOn {
                if tapped || crossfade { segmenter.focusChanged() }
                segmenter.update(with: pixelBuffer, now: t0, moving: sceneMoving, personChanged: personMaskStale,
                                 objectChanged: objectMaskStale, focusPoint: (Float(p.x), Float(p.y)),
                                 orientation: frameOrientation)
            }

            var settings = analyzer.settings
            settings.blurDownscale = blurDownscale
            settings.focusTolerance = focusTolerance
            settings.lensModel = lensModel
            settings.virtualFocalLength = virtualFocalLength
            settings.keepSubjectSharp = keepSubjectSharp
            settings.minSubjectDistance = minSubjectDistance
            settings.layersPerSide = RenderQuality.preview.layersPerSide
            analyzer.settings = settings
            let dw = max(1, Int((Double(fullDisparity.width) / Double(crop)).rounded()))
            let dh = max(1, Int((Double(fullDisparity.height) / Double(crop)).rounded()))
            let colors = ImageBridge.planarImage(from: pixelBuffer, width: dw, height: dh, crop: crop)
            let fNumber = self.fNumber
            let masks = segmentationOn ? segmenter.latest : nil
            let effectiveFL = LensParameters.effectiveFocalLength35mm(zoom: Float(frameZoom),
                                                                      isMonocular: source == .monocular)
            let plan = analyzer.analyze(LiveFrameAnalyzer.Frame(
                disparity: fullDisparity, relativeDepth: relative, crop: Float(crop), fNumber: fNumber,
                focusPoint: (Float(p.x), Float(p.y)), focusTapped: tapped, time: t0, colors: colors,
                personMask: masks?.person, outputLongSide: max(outW, outH),
                personMaskColors: masks?.personColors, depthAge: depthAge,
                objectLabels: masks?.objects, objectColors: masks?.objectColors,
                objectRevision: masks?.objectRevision ?? 0, personInstances: masks?.personInstances,
                personInstanceColors: masks?.personInstanceColors,
                personInstanceRevision: masks?.personInstanceRevision ?? 0,
                // 画面的等效焦距（1× = 24mm，同 ZoomScale.focalLength）；单目 AI 深度保持 nil（1× 标定）
                focalLength35mm: effectiveFL, focusLocked: locked, faceBand: masks?.faceBand))
            lastFocusDisparity = plan.focusDisparity
            lastFocusWasLocked = locked
            if let rec = recorder {
                var info: [String: Any] = [
                    "pts": CMTimeGetSeconds(timestamp), "W": W, "H": H, "crop": Double(crop),
                    "streamZoom": Double(streamZoom), "frameZoom": Double(frameZoom),
                    "rel": relative, "fx": Double(p.x), "fy": Double(p.y), "tap": tapped, "f": Double(fNumber),
                    "lock": locked, "seg": segmentationOn, "source": source.label, "outW": outW, "outH": outH,
                    "rotation": frameRotation, "focusDisparity": Double(plan.focusDisparity),
                    "focusRecentered": plan.focusRecentered, "tooClose": plan.tooClose,
                    "cameraShift": Double(plan.cameraShift), "changed": Double(plan.changedFraction),
                    "depthW": fullDisparity.width, "depthH": fullDisparity.height,
                ]
                if let effectiveFL { info["fl"] = Double(effectiveFL) }
                info["focusDistance"] = plan.focusDistance.map { Double($0) }
                rec.addFrame(pixelBuffer: pixelBuffer, rawDepth: depthData,
                             pipelineDepth: depthAge == 0 ? fullDisparity : nil, depthAge: depthAge,
                             masks: masks, info: info)
            }
            sceneMoving = plan.cameraShift >= 0.5 || plan.cameraMoving || plan.changedFraction >= 0.005
            personMaskStale = plan.personMaskStale
            objectMaskStale = plan.objectMaskStale
            gpu.encode(plan: plan, quality: .preview, refinePasses: 1, source: camera.texture, region: region,
                       output: output, encodeSRGB: true, temporal: temporal, commandBuffer: cb)

            if plan.focusRecentered {
                paramLock.lock()
                if !focusResetPending && _focusPoint == p { _focusPoint = CGPoint(x: 0.5, y: 0.5) }
                paramLock.unlock()
                sessionQueue.async { self.focusDeviceAtCenter() }
            }
            if plan.tooClose != tooCloseState {
                tooCloseState = plan.tooClose
                let v = plan.tooClose
                DispatchQueue.main.async { self.isTooClose = v }
            }
            let inputsChanged = lastRenderInputs.map { $0.fNumber != fNumber || abs($0.zoom - zoomNow) > 0.0005 } ?? true
            lastRenderInputs = (fNumber, zoomNow)
            let still = plan.cameraShift < 0.5 && !plan.cameraMoving && plan.changedFraction < 0.005
                && !tapped && !inputsChanged && !crossfade
            if !still {
                stillSince = nil
            } else if stillSince == nil {
                stillSince = t0
            }
            let focusText = plan.focusDistance.map { String(format: "对焦 %.2f m", $0) } ?? source.label
            text = statusLine(frameZoom: frameZoom, width: outW, height: outH, power: power, start: t0) + focusText
        } else {
            // 没有深度（AI 模型还没准备好）：直接显示原图
            gpu.encodeCopy(source: camera.texture, region: region, output: output, encodeSRGB: true, commandBuffer: cb)
            stillSince = nil
            text = noDepthText()
        }

        framesInFlight += 1
        let holdPrevious = crossfade
        let rotation = frameRotation
        let mirrored = frameMirrored
        cb.addCompletedHandler { [weak self] buffer in
            withExtendedLifetime(camera) {}   // 相机帧要等 GPU 读完才能还给相机
            let ms = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            display.show(output, zoom: frameZoom, holdPrevious: holdPrevious, rotation: rotation, mirrored: mirrored)
            guard let self else { return }
            self.dataQueue.async {
                self.framesInFlight -= 1
                if ms > 0 && ms < 1000 {
                    self.gpuTimes.append(ms)
                    if self.gpuTimes.count > 20 { self.gpuTimes.removeFirst() }
                }
            }
        }
        cb.commit()
        publish(zoom: frameZoom, crop: crop, source: depthFadePending ? .starting : source, text: text,
                settled: !depthFadePending)
    }

    /// 状态行：倍率、分辨率、每帧 CPU / GPU 耗时、实际帧率
    private func statusLine(frameZoom: CGFloat, width: Int, height: Int, power: Int, start: CFTimeInterval) -> String {
        let now = CACurrentMediaTime()
        frameTimes.append((now - start) * 1000)
        if frameTimes.count > 20 { frameTimes.removeFirst() }
        shownTimes.append(now)
        shownTimes.removeAll { now - $0 > 1 }
        let cpu = frameTimes.reduce(0, +) / Double(frameTimes.count)
        let gpuMs = gpuTimes.isEmpty ? 0 : gpuTimes.reduce(0, +) / Double(gpuTimes.count)
        var text = String(format: "%@× · %d×%d · CPU %.0f / GPU %.1f ms · %d fps · ",
                          Self.zoomText(frameZoom), width, height, cpu, gpuMs, shownTimes.count)
        if depthEnabled {
            freshDepthTimes.removeAll { now - $0 > 1 }
            droppedDepthTimes.removeAll { now - $0 > 1 }
            text += "深度 \(freshDepthTimes.count)/s"
            if !droppedDepthTimes.isEmpty { text += "（丢 \(droppedDepthTimes.count)）" }
            text += " · "
        }
        if keepSubjectSharp && !useSegmentation {
            text += "分割关 · "
        } else if keepSubjectSharp {
            let load = segmenter.recentLoad(now: now)
            text += String(format: "分割 %d/s", load.count)
            if load.count > 0 { text += String(format: " %.0f ms", load.ms) }
            text += " · "
        }
        if power > 0 { text += power >= 2 ? "机身很热 · " : "机身发热 · " }
        return text
    }

    private func noDepthText() -> String {
        switch DepthModelStore.shared.status {
        case .downloading(let p): return String(format: "正在下载 AI 深度模型 %.0f%%…", p * 100)
        case .compiling: return "AI 深度模型准备中…"
        case .failed(let message): return message
        default: return depthEnabled ? "等待深度数据…" : "没有深度数据"
        }
    }

    static func zoomText(_ z: CGFloat) -> String {
        let r = (z * 10).rounded() / 10
        return abs(r - r.rounded()) < 0.01 ? String(format: "%.0f", r) : String(format: "%.1f", r)
    }

    /// dataQueue → 主线程：这一帧的状态（画面本身由 GPU 算完后直接交给 PreviewDisplay）
    private func publish(zoom: CGFloat, crop: CGFloat, source: DepthSource, text: String, settled: Bool = true) {
        lastPublishedZoom = zoom
        let sourceChanged = reportedSource != source
        reportedSource = source
        let notify = notifyZoomFrame && settled
        if notify { notifyZoomFrame = false }
        let revision = frameZoomRevision
        DispatchQueue.main.async {
            if !self.hasPreviewFrame { self.hasPreviewFrame = true }
            self.displayedCrop = crop
            if sourceChanged, self.zoomRevision == revision { self.depthSourceLabel = source.label }
            if CACurrentMediaTime() >= self.statusHoldUntil { self.statusText = text }
            if notify {
                self.latestFrameRevision = revision
                self.finishZoomIfReady()
            }
        }
    }
}

// MARK: - 视频 + 深度同步回调

extension DepthCameraController: AVCaptureDataOutputSynchronizerDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    public func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                       didOutput collection: AVCaptureSynchronizedDataCollection) {
        guard synchronizer === acceptedSynchronizer,
              let video = synchronizer.dataOutputs.first(where: { $0 is AVCaptureVideoDataOutput }),
              let syncedVideo = collection.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
              !syncedVideo.sampleBufferWasDropped else { return }
        var depthData: AVDepthData?
        if let depth = synchronizer.dataOutputs.first(where: { $0 is AVCaptureDepthDataOutput }),
           let syncedDepth = collection.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData {
            if syncedDepth.depthDataWasDropped {
                droppedDepthTimes.append(CACurrentMediaTime())
            } else {
                depthData = syncedDepth.depthData
            }
        }
        processFrame(syncedVideo.sampleBuffer, depthData: depthData)
    }

    /// 没有深度硬件的线路（0.5× 超广角）：只有视频
    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard output === acceptedVideoOutput, acceptedSynchronizer == nil else { return }
        processFrame(sampleBuffer, depthData: nil)
    }
}
#endif
