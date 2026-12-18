#if os(iOS)
import CoreVideo
import Foundation
import ImageIO
import BokehCore

/// 0.5× 超广角等无深度硬件镜头的异步 AI 单目深度执行器。
///
/// 在独立串行队列（`depthbokeh.monodepth`）上执行 Core ML 推理，避免在 `dataQueue` 上同步阻塞约 30ms
/// 导致实时预览掉帧：上一次推理未结束时新帧直接跳过（不堆积延迟），中间帧由 GPU 的 `StaleDepth`
/// 按画面变化把最近一次深度搬运到当前帧。
final class AsyncMonocularDepthRunner: @unchecked Sendable {
    struct Snapshot {
        let map: FloatMap
        let range: DepthRange
        let revision: Int
    }

    private let queue = DispatchQueue(label: "depthbokeh.monodepth", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var generation = 0
    private var latestMap: FloatMap?
    private var latestRange: DepthRange?
    private var revision = 0

    /// 最近一次已完成的 AI 深度结果与归一化标尺
    var latest: Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let map = latestMap, let range = latestRange else { return nil }
        return Snapshot(map: map, range: range, revision: revision)
    }

    /// 换相机 / 切线路 / 重置历史时调用：丢弃在途旧线路的推理结果
    func reset() {
        lock.lock()
        generation &+= 1
        latestMap = nil
        latestRange = nil
        revision &+= 1
        lock.unlock()
    }

    /// 非阻塞提交当前相机帧；上一帧尚未算完时直接跳过
    func submit(pixelBuffer: CVPixelBuffer, estimator: MonocularDepthEstimator,
                orientation: CGImagePropertyOrientation, locked: Bool, lockedRange: DepthRange?) {
        lock.lock()
        if busy {
            lock.unlock()
            return
        }
        busy = true
        let gen = generation
        let previous = latestRange
        let fixed = locked ? (lockedRange ?? latestRange) : nil
        lock.unlock()

        queue.async {
            let result = estimator.estimate(pixelBuffer, previous: previous, orientation: orientation,
                                            fixedRange: fixed)
            self.lock.lock()
            if gen == self.generation, let result {
                self.latestMap = result.map
                self.latestRange = result.range
                self.revision &+= 1
            }
            self.busy = false
            self.lock.unlock()
        }
    }
}
#endif
