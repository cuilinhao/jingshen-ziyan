#if os(iOS)
@preconcurrency import AVFoundation
import QuartzCore
import UIKit

/// `DepthCameraController` 变焦协调与前后摄像头切换扩展（主线程调度）。
extension DepthCameraController {

    /// 前后切换复用变焦的会话重建和首帧等待，避免拍照或连续点击与重建竞争。
    public func switchCamera() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard canSwitchCameras, !isCapturing, !isSwitchingCamera,
              !isZoomSettling, !zoomOperationInFlight else { return }
        let previousFront = isFrontCamera
        let previousZoom = zoomFactor
        if !previousFront { lastBackZoom = previousZoom }
        let targetFront = !previousFront
        let targetZoom = targetFront ? 1 : ZoomScale(range: backZoomRange).clamped(lastBackZoom)
        settleWork?.cancel()
        pendingZoom = nil
        pendingSettle = false
        zoomRevision &+= 1
        let revision = zoomRevision
        zoomOperationInFlight = true
        isSwitchingCamera = true
        isZoomSettling = true
        isTooClose = false
        depthSourceLabel = ""
        glideToken &+= 1
        isZoomGliding = false
        showZoom(targetZoom, glide: false)
        beginTrace(targetFront ? "前置" : "后置")
        sessionQueue.async {
            let applied = self.configureSession(displayZoom: targetZoom, front: targetFront, revision: revision)
            let restored = applied == nil
                ? self.configureSession(displayZoom: previousZoom, front: previousFront, revision: revision) : nil
            DispatchQueue.main.async {
                self.zoomOperationInFlight = false
                if let plan = applied ?? restored {
                    self.isFrontCamera = plan.device.position == .front
                    self.activeStreamZoom = plan.streamZoom
                    self.activeDisplayZoom = applied != nil ? targetZoom : previousZoom
                    self.zoomRange = self.isFrontCamera ? 1...1 : self.backZoomRange
                    self.showZoom(self.activeDisplayZoom, glide: false)
                    self.updateZoomStops()
                    self.finishZoomIfReady()
                } else {
                    self.activeStreamZoom = nil
                    self.isSwitchingCamera = false
                    self.showZoom(previousZoom, glide: false)
                }
                if applied == nil { self.showStatusMessage("暂时无法切换摄像头") }
            }
        }
    }

    /// 手指拖动刻度时连续调用。只要当前相机的画面裁得出来（往大拖），相机就不动、深度一直有；
    /// 只有要比当前相机更广（往小拖超过 5%）才马上换相机。松手后由 `commitZoom` 换到最合适的相机
    public func setZoomFactor(_ factor: CGFloat) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isCapturing, !isSwitchingCamera, factor.isFinite else { return }
        let target = ZoomScale(range: zoomRange).clamped(factor)
        guard abs(target - zoomFactor) > 0.00001 else { return }
        // 跳变（点数字）平滑过去；拖动的步子小，直接跟手
        showZoom(target, glide: abs(log(target / previewZoom)) > 0.15)
        isZoomSettling = true
        settleWork?.cancel()
        if zoomOperationInFlight {
            pendingZoom = target   // 正在换的相机换好后再处理
        } else if !canCrop(to: target) {
            requestRoute(for: target, settle: false)
        }
    }

    /// 手指离开刻度盘（或点了数字）：`delay` 秒内没有新操作，就换到这个倍率最合适的相机 ——
    /// 它下面最近的深度倍率点，剩下的靠裁切。点数字（正在平滑变焦）时马上换，让相机在变焦动画期间启动
    public func commitZoom(after delay: TimeInterval? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isCapturing, !isSwitchingCamera else { return }
        let delay = delay ?? (isGliding ? 0 : 0.3)
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isCapturing, !self.isSwitchingCamera else { return }
            self.requestRoute(for: self.zoomFactor, settle: true)
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    var isGliding: Bool {
        paramLock.lock(); defer { paramLock.unlock() }
        return CACurrentMediaTime() - glideStart < Self.glideDuration
    }

    /// 设置刻度盘倍率；glide = 从现在显示的倍率平滑过去
    func showZoom(_ zoom: CGFloat, glide: Bool) {
        let now = CACurrentMediaTime()
        paramLock.lock()
        glideFrom = glide ? glideValueLocked(at: now) : zoom
        glideStart = glide ? now : 0
        glideTo = zoom
        paramLock.unlock()
        zoomFactor = zoom
        if glide { markGliding() } else { display?.requestRedraw() }
    }

    func markGliding() {
        glideToken &+= 1
        let token = glideToken
        isZoomGliding = true
        display?.animate(until: CACurrentMediaTime() + Self.glideDuration + 0.05)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.glideDuration + 0.05) {
            if self.glideToken == token { self.isZoomGliding = false }
        }
    }

    /// 拖动时最多把当前相机的画面裁到几倍。等于刻度的最大倍率（17 Pro Max 4.17×，16 Pro 5×），
    /// 所以从 1×（LiDAR）往大拖，松手前不会换相机
    private static let maxDragCrop: CGFloat = LensCatalog.maxDialZoom

    /// 拖动时也可以比当前相机广 5%（画面停在相机的视场）：在 2× 这种数字下面一点徘徊时，
    /// 不会先换到 1× 的相机、松手吸附到 2× 又换回来
    func canCrop(to zoom: CGFloat) -> Bool {
        guard let stream = activeStreamZoom else { return false }
        return zoom >= stream * 0.95 && zoom / stream <= Self.maxDragCrop
    }

    func requestRoute(for zoom: CGFloat, settle: Bool) {
        pendingZoom = zoom
        pendingSettle = pendingSettle || settle
        applyPendingZoom()
    }

    func applyPendingZoom() {
        guard !zoomOperationInFlight, let target = pendingZoom else { return }
        zoomRevision &+= 1
        let revision = zoomRevision
        pendingZoom = nil
        pendingSettle = false
        zoomOperationInFlight = true
        let previousZoom = activeDisplayZoom
        let front = isFrontCamera
        beginTrace(Self.zoomText(target) + "×")
        sessionQueue.async {
            let applied = self.configureSession(displayZoom: target, front: front, revision: revision)
            let restored = applied == nil
                ? self.configureSession(displayZoom: previousZoom, front: front, revision: revision) : nil
            DispatchQueue.main.async {
                self.zoomOperationInFlight = false
                if let plan = applied ?? restored { self.activeStreamZoom = plan.streamZoom }
                if applied != nil {
                    self.activeDisplayZoom = target
                } else {
                    self.showStatusMessage("这个倍率现在无法使用")
                    if self.pendingZoom == nil { self.showZoom(previousZoom, glide: false) }
                }
                // 期间又来了新目标：要换相机（松手了，或裁不出来）就继续，否则直接从新画面裁
                if let next = self.pendingZoom, !self.pendingSettle, self.canCrop(to: next) {
                    self.pendingZoom = nil
                }
                if self.pendingZoom != nil {
                    self.applyPendingZoom()
                } else {
                    self.finishZoomIfReady()
                }
            }
        }
    }

    func finishZoomIfReady() {
        if !zoomOperationInFlight, pendingZoom == nil, latestFrameRevision == zoomRevision {
            isZoomSettling = false
            isSwitchingCamera = false
        }
    }

    func updateZoomStops() {
        if isFrontCamera {
            zoomStops = [ZoomStop(factor: 1, focalLength: 24)]
            return
        }
        var factors = lenses.filter { zoomRange.contains($0.nativeZoom) }.map(\.nativeZoom)
        if zoomRange.contains(2), !factors.contains(where: { abs($0 - 2) < 0.0001 }) {
            factors.append(2)   // 48mm：主摄原生 2× 裁切
        }
        zoomStops = factors.sorted().map { ZoomStop(factor: $0, focalLength: ZoomScale.focalLength(for: $0)) }
    }
}
#endif
