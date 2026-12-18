#if os(iOS)
@preconcurrency import AVFoundation
import CoreMedia
import ImageIO
import QuartzCore
import UIKit

/// `DepthCameraController` 会话与硬件设备配置扩展（`sessionQueue` + 线路历史重置与切镜头计时）。
extension DepthCameraController {

    // MARK: - 镜头对焦控制（sessionQueue）

    func lockDeviceFocus(_ locked: Bool, point: CGPoint) {
        if !locked {
            // 关掉：点过对焦就在那儿再对一次，没点过回到连续自动对焦
            if point == CGPoint(x: 0.5, y: 0.5) { focusDeviceAtCenter() } else { focusDevice(at: point) }
            return
        }
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        Self.setFaceDrivenFocus(false, on: d)
        // 点按对焦用的是单次自动对焦（对完就停），这里只需要把连续自动对焦停下来
        if d.focusMode == .continuousAutoFocus && d.isFocusModeSupported(.locked) { d.focusMode = .locked }
        d.unlockForConfiguration()
    }

    /// sessionQueue：让真实镜头也对到这里，否则「清晰区域」本身可能是光学失焦的
    func focusDevice(at p: CGPoint) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        // iOS 15.4 起相机会优先对人脸，连续对焦时会一直把镜头拉回脸上：点按时关掉
        Self.setFaceDrivenFocus(false, on: d)
        if d.isFocusPointOfInterestSupported && d.isFocusModeSupported(.autoFocus) {
            d.focusPointOfInterest = p
            d.focusMode = .autoFocus
        }
        if d.isExposurePointOfInterestSupported && d.isExposureModeSupported(.autoExpose) {
            d.exposurePointOfInterest = p
            d.exposureMode = .autoExpose
        }
        d.unlockForConfiguration()
    }

    /// sessionQueue：回到连续自动对焦（画面中心）
    func focusDeviceAtCenter() {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        let center = CGPoint(x: 0.5, y: 0.5)
        Self.setFaceDrivenFocus(true, on: d)
        if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = center }
        if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = center }
        if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
        d.unlockForConfiguration()
    }

    /// 人脸优先对焦 / 测光（iOS 15.4 起默认打开）。调用时设备必须已经 lockForConfiguration
    static func setFaceDrivenFocus(_ enabled: Bool, on device: AVCaptureDevice) {
        if device.isFocusModeSupported(.autoFocus) || device.isFocusModeSupported(.continuousAutoFocus) {
            device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = enabled
            if !enabled { device.isFaceDrivenAutoFocusEnabled = false }
        }
        if device.isExposureModeSupported(.autoExpose) || device.isExposureModeSupported(.continuousAutoExposure) {
            device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = enabled
            if !enabled { device.isFaceDrivenAutoExposureEnabled = false }
        }
    }

    // MARK: - 会话配置（sessionQueue）

    func configureIfNeededAndRun() {
        if !isConfigured {
            isConfigured = true
            let lenses = LensCatalog.availableLenses()
            let range = LensCatalog.zoomRange(for: lenses)
            print("[Lens] " + LensCatalog.summary().replacingOccurrences(of: "\n", with: "\n[Lens] "))
            let initialZoom = ZoomScale(range: range).clamped(1)
            let canSwitch = !lenses.isEmpty && !LensCatalog.frontPlans().isEmpty
            DispatchQueue.main.async {
                self.lenses = lenses
                self.backZoomRange = range
                self.zoomRange = range
                self.canSwitchCameras = canSwitch
                self.showZoom(initialZoom, glide: false)
                self.activeDisplayZoom = initialZoom
                self.updateZoomStops()
            }
            let plan = configureSession(displayZoom: initialZoom)
            DispatchQueue.main.async { self.activeStreamZoom = plan?.streamZoom }
            if plan == nil { setStatus("没有可用的后置摄像头") }
        }
        if !session.isRunning { session.startRunning() }
    }

    /// 按 LensCatalog 给的顺序逐个尝试，打开这个倍率最合适的相机。返回打开的那条线路，都失败返回 nil
    @discardableResult
    func configureSession(displayZoom: CGFloat, front: Bool = false, revision: Int = 0) -> CameraPlan? {
        traceMark { if $0.configStart == 0 { $0.configStart = CACurrentMediaTime() } }
        let plans = front ? LensCatalog.frontPlans() : LensCatalog.settledPlans(displayZoom: displayZoom)
        for plan in plans where apply(plan, revision: revision) {
            return plan
        }
        return nil
    }

    /// 这条线路用不用系统的深度滤波（AVCaptureDepthDataOutput.isFilteringEnabled，拍照的 isDepthDataFiltered 跟着它）。
    /// 长焦双摄（4× 起）不用，交给我们自己按颜色引导补洞；其他线路（LiDAR、主摄段双摄、前置）保持开启。
    static func usesSystemDepthFilter(_ plan: CameraPlan) -> Bool {
        !LensCatalog.streamsTelephotoStereo(plan)
    }

    /// 打开一条线路。大多数倍率变化不换设备也不换格式，只改倍率；否则整个会话重建
    func apply(_ plan: CameraPlan, revision: Int) -> Bool {
        let device = plan.device

        if let previous = activePlan, previous.device.uniqueID == device.uniqueID,
           previous.format?.format == plan.format?.format,
           previous.format?.depthFormat == plan.format?.depthFormat {
            // 同一个相机、同一个倍率（松手后继续裁当前画面）：保留深度历史，只等下一帧让快门恢复
            if let zoom = plan.zoom, abs(device.videoZoomFactor - zoom) <= 0.0001 {
                activePlan = plan
                cancelTrace()
                dataQueue.sync {
                    self.streamZoom = plan.streamZoom
                    self.frameZoomRevision = revision
                    self.notifyZoomFrame = true
                }
                return true
            }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.cancelVideoZoomRamp()
                if let zoom = plan.zoom {
                    guard zoom >= device.minAvailableVideoZoomFactor,
                          zoom <= device.maxAvailableVideoZoomFactor else { return false }
                    device.videoZoomFactor = zoom
                }
            } catch { return false }
            if let zoom = plan.zoom, abs(device.videoZoomFactor - zoom) > 0.0001 { return false }
            activePlan = plan
            // 同一个双摄从主摄段换到长焦段（或反过来）：深度滤波跟着线路换
            let filtering = Self.usesSystemDepthFilter(plan)
            if filtering != depthFiltering, session.outputs.contains(depthOutput) {
                depthFiltering = filtering
                depthOutput.isFilteringEnabled = filtering
            }
            let timestamp = CMClockGetTime(session.synchronizationClock ?? CMClockGetHostTimeClock())
            let focus = dataQueue.sync { () -> CGPoint? in
                let p = self.resetForRoute(revision: revision, newStreamZoom: plan.streamZoom, minimumTimestamp: timestamp)
                self.streamZoom = plan.streamZoom
                return p
            }
            if let focus { focusDevice(at: focus) }
            traceMark { $0.committed = CACurrentMediaTime() }
            return true
        }

        // 1) 拆掉旧的
        let sameDevice = self.device?.uniqueID == device.uniqueID && !session.inputs.isEmpty
        session.beginConfiguration()
        synchronizer?.setDelegate(nil, queue: nil)
        synchronizer = nil
        activePlan = nil
        photoOutput.isDepthDataDeliveryEnabled = false
        videoOutput.setSampleBufferDelegate(nil, queue: nil)
        for input in session.inputs { session.removeInput(input) }
        let oneTransaction = rebuildInOneTransaction
        for output in session.outputs where !(oneTransaction && output === photoOutput) { session.removeOutput(output) }
        if sameDevice || !oneTransaction {
            session.commitConfiguration()
            session.beginConfiguration()
        }
        traceMark { $0.rebuilt = true; $0.torndown = CACurrentMediaTime() }

        // 2) 建新的
        videoOutput = AVCaptureVideoDataOutput()
        depthOutput = AVCaptureDepthDataOutput()
        // 全程 sRGB：预览、渲染和照片的颜色一致（ImageBridge 按 sRGB 解码）
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if session.canSetSessionPreset(.inputPriority) {
            session.sessionPreset = .inputPriority
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        self.device = device
        observePressure(on: device)

        let pick = plan.format
        do {
            try device.lockForConfiguration()
            if let pick {
                device.activeFormat = pick.format
                if pick.format.supportedColorSpaces.contains(.sRGB) {
                    device.activeColorSpace = .sRGB
                }
                let zoom = plan.zoom ?? 1
                guard zoom >= device.minAvailableVideoZoomFactor,
                      zoom <= device.maxAvailableVideoZoomFactor else {
                    device.unlockForConfiguration()
                    session.commitConfiguration()
                    return false
                }
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = zoom
                if device.isVirtualDevice, device.primaryConstituentDeviceSwitchingBehavior != .unsupported {
                    device.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
                }
                if let depthFormat = pick.depthFormat {
                    device.activeDepthDataFormat = depthFormat
                }
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            }
            Self.setFaceDrivenFocus(true, on: device)
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            device.unlockForConfiguration()
        } catch {
            session.commitConfiguration()
            return false
        }

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(videoOutput) else {
            session.commitConfiguration()
            return false
        }
        session.addOutput(videoOutput)

        var useDepth = false
        if let depthFormat = pick?.depthFormat, session.canAddOutput(depthOutput) {
            session.addOutput(depthOutput)
            depthFiltering = Self.usesSystemDepthFilter(plan)
            depthOutput.isFilteringEnabled = depthFiltering
            depthOutput.alwaysDiscardsLateDepthData = false
            depthOutput.connection(with: .depthData)?.isEnabled = true
            if device.activeDepthDataFormat != depthFormat, (try? device.lockForConfiguration()) != nil {
                device.activeDepthDataFormat = depthFormat
                device.unlockForConfiguration()
            }
            useDepth = device.activeDepthDataFormat != nil
            if useDepth { capDepthFrameRate(device) }
        }

        var photoReady = session.outputs.contains(photoOutput)
        if !photoReady, session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoReady = true
        }
        // 取景界面固定按竖屏排布，查询传感器相对竖屏的角度，不能冻结某一刻的重力方向。
        let portraitAngle: CGFloat
        if #available(iOS 27.0, *) {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            portraitAngle = coordinator.videoRotationAngleRelative(toDeviceOrientation: .portrait)
        } else if let connection = videoOutput.connection(with: .video), connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
            portraitAngle = connection.videoRotationAngle
        } else {
            session.commitConfiguration()
            return false
        }
        let rotation = (Int((portraitAngle / 90).rounded()) * 90 + 360) % 360
        // 所有输出都保持传感器方向、不镜像、不防抖：画面和深度图逐像素对得上
        for output in [videoOutput, depthOutput] as [AVCaptureOutput] {
            for connection in output.connections {
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
                if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
            }
        }
        if photoReady {
            photoOutput.maxPhotoQualityPrioritization = .quality
            if let dims = LensCatalog.photoDimensions(for: device.activeFormat) {
                photoOutput.maxPhotoDimensions = dims
            }
            photoOutput.isDepthDataDeliveryEnabled = useDepth && photoOutput.isDepthDataDeliverySupported
            let depthOn = photoOutput.isDepthDataDeliveryEnabled
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = depthOn && photoOutput.isPortraitEffectsMatteDeliverySupported
            let semantic = depthOn ? photoOutput.availableSemanticSegmentationMatteTypes : []
            photoOutput.enabledSemanticSegmentationMatteTypes = savePhotoDebug ? semantic : semantic.filter { $0 == .glasses }
        }

        if useDepth {
            let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOutput, depthOutput])
            sync.setDelegate(self, queue: dataQueue)
            synchronizer = sync
        } else {
            videoOutput.setSampleBufferDelegate(self, queue: dataQueue)
        }

        let depthOn = useDepth
        let newVideoOutput = videoOutput
        let newSynchronizer = synchronizer
        let orientation: CGImagePropertyOrientation
        switch rotation {
        case 0: orientation = .up
        case 180: orientation = .down
        case 270: orientation = .left
        default: orientation = .right
        }
        captureRotationAngle = CGFloat(rotation)
        let focus = dataQueue.sync { () -> CGPoint? in
            let front = device.position == .front
            if self.frameMirrored != front {
                self.paramLock.lock()
                self._focusPoint = CGPoint(x: 0.5, y: 0.5)
                self.paramLock.unlock()
                self.lastPublishedZoom = self.previewZoom
                self.tooCloseState = false
                self.lastRenderInputs = nil
                self.sceneMoving = true
                self.personMaskStale = nil
                self.objectMaskStale = nil
            }
            self.frameMirrored = front
            self.frameRotation = rotation
            self.frameOrientation = orientation
            self.acceptedVideoOutput = newVideoOutput
            self.acceptedSynchronizer = newSynchronizer
            self.depthEnabled = depthOn
            self.depthExpected = depthOn
            self.hardwareSource = depthOn ? plan.source : .monocular
            let p = self.resetForRoute(revision: revision, newStreamZoom: plan.streamZoom)
            self.streamZoom = plan.streamZoom
            return p
        }

        session.commitConfiguration()
        guard pick == nil || device.activeFormat == pick?.format else { return false }
        if useDepth, let zoom = plan.zoom {
            let ranges = LensCatalog.depthZoomRanges(for: device.activeFormat)
            guard (!device.isVirtualDevice && ranges.isEmpty)
                || ZoomScale.supportsDepth(at: zoom, ranges: ranges) else { return false }
        }
        if let zoom = plan.zoom, abs(device.videoZoomFactor - zoom) > 0.0001 {
            guard zoom >= device.minAvailableVideoZoomFactor,
                  zoom <= device.maxAvailableVideoZoomFactor,
                  (try? device.lockForConfiguration()) != nil else { return false }
            device.videoZoomFactor = zoom
            device.unlockForConfiguration()
            guard abs(device.videoZoomFactor - zoom) <= 0.0001 else { return false }
            let timestamp = CMClockGetTime(session.synchronizationClock ?? CMClockGetHostTimeClock())
            dataQueue.sync { self.minimumFrameTimestamp = timestamp }
        }
        activePlan = plan
        DispatchQueue.main.async { self.previewOrientation = ImageBridge.uiOrientation(orientation) }
        if useDepth { capDepthFrameRate(device) }
        if let focus { focusDevice(at: focus) }
        if !depthOn { DepthModelStore.shared.prepare() }
        traceMark { $0.committed = CACurrentMediaTime() }
        return true
    }

    /// sessionQueue：跟踪相机的系统压力（机身发热、电量）
    func observePressure(on device: AVCaptureDevice) {
        pressureObservation = device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] d, _ in
            let level: Int
            switch d.systemPressureState.level {
            case .serious: level = 1
            case .critical, .shutdown: level = 2
            default: level = 0
            }
            guard let self else { return }
            self.paramLock.lock()
            self._pressureLevel = level
            self.paramLock.unlock()
        }
    }

    /// 深度帧率明确设成 30 fps（限制在深度格式支持的范围内）
    func capDepthFrameRate(_ device: AVCaptureDevice) {
        guard let depthFormat = device.activeDepthDataFormat,
              let range = depthFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }),
              range.maxFrameRate > 0 else { return }
        let target = CMTimeMinimum(
            CMTimeMaximum(CMTime(value: 1, timescale: 30), range.minFrameDuration), range.maxFrameDuration)
        guard CMTimeCompare(device.activeDepthDataMinFrameDuration, target) != 0,
              (try? device.lockForConfiguration()) != nil else { return }
        device.activeDepthDataMinFrameDuration = target
        device.unlockForConfiguration()
    }

    // MARK: - 线路状态重置与切镜头计时

    /// dataQueue：换了相机或相机倍率，清掉跟旧画面绑定的所有状态
    func resetForRoute(revision: Int, newStreamZoom: CGFloat, minimumTimestamp: CMTime = .invalid) -> CGPoint? {
        resetDepthHistory()
        lastFrameUsedHardwareDepth = nil
        cachedDepth = nil
        cachedDepthTime = .invalid
        cachedDepthAge = 0
        freshDepthTimes.removeAll()
        droppedDepthTimes.removeAll()
        frameZoomRevision = revision
        minimumFrameTimestamp = minimumTimestamp
        notifyZoomFrame = true
        routeReady = false
        routeFrames = 0
        depthFadePending = false
        routeTracing = true
        reportedSource = .starting

        let ratio = newStreamZoom / max(streamZoom, 0.01)
        paramLock.lock()
        let old = _focusPoint
        var p = CGPoint(x: 0.5 + (old.x - 0.5) * ratio, y: 0.5 + (old.y - 0.5) * ratio)
        let isCenter = abs(old.x - 0.5) < 0.001 && abs(old.y - 0.5) < 0.001
        let inside = p.x > 0.03 && p.x < 0.97 && p.y > 0.03 && p.y < 0.97
        if !inside { p = CGPoint(x: 0.5, y: 0.5) }
        _focusPoint = p
        focusResetPending = false
        paramLock.unlock()
        return inside && !isCenter ? p : nil
    }

    /// dataQueue：深度、对焦、时间平滑的历史都和具体的相机画面绑定
    func resetDepthHistory() {
        analyzer.resetHistory()
        temporal.reset()
        stillSince = nil
        lastMonoMap = nil
        monoRange = nil
        lastConsumedMonoRevision = -1
        cachedMonoAge = 0
        monoRunner.reset()
        segmenter.reset()
    }

    /// 主线程：开始给一次换相机计时
    func beginTrace(_ label: String) {
        traceLock.lock()
        trace = SwitchTrace(label: label, requested: CACurrentMediaTime())
        traceLock.unlock()
    }

    func cancelTrace() {
        traceLock.lock()
        trace = nil
        traceLock.unlock()
    }

    /// 任意线程：记下这次换相机的某个时间点（没在计时就什么都不做）
    func traceMark(_ update: (inout SwitchTrace) -> Void) {
        traceLock.lock()
        if trace != nil { update(&trace!) }
        traceLock.unlock()
    }

    /// dataQueue：新相机的画面带着深度显示出来了（或者等深度超时），打印这次换相机各阶段的耗时（毫秒）
    func finishTrace(now: CFTimeInterval) {
        traceLock.lock()
        let finished = trace
        trace = nil
        traceLock.unlock()
        guard let t = finished, t.firstVideo > 0 else { return }
        func ms(_ from: CFTimeInterval, _ to: CFTimeInterval) -> String {
            from > 0 && to >= from ? String(Int(((to - from) * 1000).rounded())) : "–"
        }
        let depthWait = t.firstDepth > 0 ? ms(t.firstVideo, max(t.firstDepth, t.firstVideo)) : "没到"
        let short = "换 \(t.label)：画面停 \(ms(t.requested, t.firstShown)) · 完成 \(ms(t.requested, now)) ms ｜ "
            + "配置 \(ms(t.requested, t.committed)) · 出帧 \(ms(t.committed, t.firstVideo)) · 等深度 \(depthWait)"
        var detail = "排队 \(ms(t.requested, t.configStart))"
        if t.rebuilt {
            detail += " · 拆旧 \(ms(t.configStart, t.torndown)) · 建新+commit \(ms(t.torndown, t.committed))"
        } else {
            detail += " · 只改倍率 \(ms(t.configStart, t.committed))"
        }
        print("[DepthBokeh] \(short)（\(detail)）")
        guard showSwitchTiming else { return }
        DispatchQueue.main.async { self.showStatusMessage(short) }
    }
}
#endif
