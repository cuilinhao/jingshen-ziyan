import Foundation

/// 静态照片的高分辨率发丝精修数据（MODNet + ViTMatte-Small 输出，按人物内部可靠视差沿发丝连通传播）。
///
/// 挂在 `SubjectSeeds.hair` 上，供 CPU 参考实现（`SubjectMatte.apply` / `DetailPreserving`）与 GPU
/// （`hairRefineKernel` / `compositeKernel`）按完全相同的公式执行：
///  - 实时预览与未启用发丝抠图的照片中该字段为 `nil`，所有新增路径完全跳过（零回归）；
///  - 对焦在人身上时，飘出头部轮廓的细发丝与辫子锁定在对焦面保持清晰，镂空缝隙（`alpha ≈ 0`）照旧虚化；
///  - 对焦在背景上时，飘出头部轮廓的细发丝继承该人物自身的近景视差，随头部一起进入前景虚化层，不再锐利贴在背景上。
public struct HairRefinement {
    /// 高分辨率发丝 / 人像精细遮罩（0…1），已按人物连通性剔除孤立误检并避让眼镜透射区
    public var alpha: FloatMap
    /// 与 `alpha` 同尺寸的发丝归属视差图（> 0 有效），向外额外填充 3 像素边带以保证双线性采样不混入 0
    public var depth: FloatMap

    public init(alpha: FloatMap, depth: FloatMap) {
        self.alpha = alpha
        self.depth = depth
    }
}

public enum HairMatte {
    /// 构建送给 ViTMatte 的三分图（0 = 明确背景，0.5 = 未知过渡带，1 = 明确前景）。
    /// 结合 MODNet 粗遮罩与 Vision 人像遮罩取并集，保证伸出头部的辫子与飘丝都落在未知带/前景内，
    /// 同时把边缘和镂空缝隙留给 ViTMatte 精细区分。
    public static func buildTrimap(coarseMatte: FloatMap, personMask: FloatMap) -> FloatMap {
        let w = coarseMatte.width, h = coarseMatte.height, n = w * h
        guard n > 0 else { return FloatMap(width: w, height: h) }
        let pm = personMask.width == w && personMask.height == h
            ? personMask.values : personMask.resized(width: w, height: h).values
        var union = [Float](repeating: 0, count: n)
        for i in 0..<n { union[i] = max(coarseMatte.values[i], pm[i]) }

        let longSide = max(w, h)
        let erodeR = max(2, Int((Float(longSide) * 0.012).rounded()))
        let dilateR = max(6, Int((Float(longSide) * 0.025).rounded()))

        // 仅以 Vision 人像内部作为确定前景（1.0），MODNet 额外召回的区域（伸出辫子、飘丝，或潜在误检的暗墙/笔记本）
        // 统一放进未知过渡带（0.5）交给 ViTMatte 精细区分，既完整保住细发丝，又避免把大块误检锁死为确定前景。
        let fgRaw = pm.map { $0 > 0.92 ? Float(1) : 0 }
        var fg = erodeBinary(fgRaw, width: w, height: h, radius: erodeR)
        var fgCount = 0
        for v in fg where v > 0.5 { fgCount += 1 }
        if fgCount < 16 {
            fg = erodeBinary(fgRaw, width: w, height: h, radius: max(1, erodeR / 2))
            fgCount = 0
            for v in fg where v > 0.5 { fgCount += 1 }
        }
        if fgCount < 4 {
            fg = union.map { $0 > 0.95 ? Float(1) : 0 }
        }

        let anyFg = union.map { $0 > 0.06 ? Float(1) : 0 }
        let knownOrUnknown = SubjectMatte.dilateBinary(anyFg, width: w, height: h, radius: dilateR)

        var trimap = [Float](repeating: 0.5, count: n)
        for i in 0..<n {
            if fg[i] > 0.5 {
                trimap[i] = 1
            } else if knownOrUnknown[i] <= 0.5 {
                trimap[i] = 0
            }
        }
        return FloatMap(width: w, height: h, values: trimap)
    }

    /// 根据高分辨率发丝遮罩、修边后的深度图及人物归属，生成 `HairRefinement`。
    ///
    /// 传播策略（8 连通测地线 BFS + 短距离飞丝跳跃）：
    ///  1. 种子只取自 Vision 确认的人物内部（向内腐蚀 `edgeBand` 避开深度渗边，且排除眼镜透射区）：
    ///     - 对焦人物（`focusedPerson`）的内部种子直接赋 `focusDisparity`，使整头头发与辫子随主体清晰；
    ///     - 非对焦人物（或对焦在背景时所有人）的内部种子赋修边后的真实视差 `depth[i]`，使发丝随所属人物一起虚化；
    ///  2. 沿 `alpha > 0.04` 做 8 连通测地线传播：可顺着任意长度的辫子/卷发/飘丝传到发梢，遇到镂空缝隙（`alpha == 0`）自动绕开；
    ///  3. 对高光打断的 1–2px 孤立飞丝段允许最多 ~1.7% 长边的短距跳跃再沿发丝补齐；
    ///  4. 未触达的远处孤立误检像素 `alpha` 清零；最后对 `depth` 向外补 3 像素边带避免双线性采样混入 0。
    public static func prepare(matte: FloatMap, depth: FloatMap, allPeople: FloatMap, focusedPerson: FloatMap?,
                               focusDisparity: Float, edgeBand: Int,
                               transmission: GlassesTransmission? = nil) -> HairRefinement? {
        guard matte.width > 1, matte.height > 1, depth.width > 1, depth.height > 1, focusDisparity > 0 else {
            return nil
        }
        // 控制最高工作分辨率不超过 1024 长边（与 3024px 照片的 lowLongSide = 1008 匹配）
        let workMatte: FloatMap
        if max(matte.width, matte.height) > 1024 {
            let s = 1024.0 / Float(max(matte.width, matte.height))
            workMatte = matte.resized(width: max(2, Int((Float(matte.width) * s).rounded())),
                                      height: max(2, Int((Float(matte.height) * s).rounded())))
        } else {
            workMatte = matte
        }
        let w = workMatte.width, h = workMatte.height, n = w * h
        var alpha = workMatte.values
        for i in 0..<n { alpha[i] = min(max(alpha[i], 0), 1) }

        // 优先保护眼镜透射区：透射背景绝不能被发丝遮罩覆盖
        var transMask: [Float]?
        if let t = transmission {
            let tm = SubjectMatte.sampleAt(t.mask, width: w, height: h)
            transMask = tm
            for i in 0..<n where tm[i] > 0.05 {
                alpha[i] *= 1 - smoothstep(0.1, 0.5, tm[i])
            }
        }

        let depthUp = SubjectMatte.sampleAt(depth, width: w, height: h)
        let peopleUp = SubjectMatte.sampleAt(allPeople, width: w, height: h)
        let focusedUp = focusedPerson.map { SubjectMatte.sampleAt($0, width: w, height: h) }

        // 异常熔断：若发丝模型输出泛滥（例如硬件 FP16 异常把整张背景都判成高 alpha），拒绝接管深度，避免锁死景深调节
        var personCount = 0
        var matteHighCount = 0
        for i in 0..<n {
            if peopleUp[i] > 0.5 { personCount += 1 }
            if alpha[i] > 0.04 { matteHighCount += 1 }
        }
        if personCount * 4 < n * 3 && matteHighCount * 100 > n * 92 {
            return nil
        }

        // 把深度图上的 edgeBand 换算到发丝遮罩分辨率，向内腐蚀出深度可靠的人物内部
        let scaleBand = Float(max(w, h)) / Float(max(1, max(depth.width, depth.height)))
        let erodeR = max(1, Int((Float(max(1, edgeBand)) * scaleBand).rounded()))
        let peopleBin = peopleUp.map { $0 > 0.5 ? Float(1) : 0 }
        let interior = erodeBinary(peopleBin, width: w, height: h, radius: erodeR)

        var ownerDepth = [Float](repeating: 0, count: n)
        var state = [UInt8](repeating: 0, count: n) // 0 = unvisited, 1 = reached hair/person
        var queue = [Int32](repeating: 0, count: n)
        var head = 0, tail = 0

        func enqueueSeed(_ i: Int, _ d: Float) {
            guard state[i] == 0, d.isFinite, d > 0 else { return }
            state[i] = 1
            ownerDepth[i] = d
            queue[tail] = Int32(i)
            tail += 1
        }

        for i in 0..<n {
            if let tm = transMask, tm[i] > 0.05 { continue }
            guard alpha[i] > 0.5 else { continue }
            if let fp = focusedUp, fp[i] > 0.85 {
                enqueueSeed(i, focusDisparity)
            } else if interior[i] > 0.5 {
                enqueueSeed(i, depthUp[i])
            }
        }
        // 极小人物（腐蚀后没有剩余像素）退回高置信度人像区域
        if tail == 0 {
            for i in 0..<n {
                if let tm = transMask, tm[i] > 0.05 { continue }
                guard alpha[i] > 0.5 else { continue }
                if let fp = focusedUp, fp[i] > 0.5 {
                    enqueueSeed(i, focusDisparity)
                } else if peopleUp[i] > 0.85 {
                    enqueueSeed(i, depthUp[i])
                }
            }
        }
        guard tail > 0 else { return nil }

        // 阶段 1：沿 alpha > 0.04 做 8 连通测地线 BFS
        let strandThresh: Float = 0.04
        runGeodesicBFS(alpha: alpha, threshold: strandThresh, width: w, height: h,
                       state: &state, ownerDepth: &ownerDepth, queue: &queue, head: &head, tail: &tail)

        // 阶段 2：短距离欧氏跳跃（最大 ~1.7% 长边），接回被强高光打断 1–2px 的孤立飘丝段
        let hopR = max(4, max(w, h) / 60)
        var hopDist = [Int16](repeating: -1, count: n)
        var hopDepth = [Float](repeating: 0, count: n)
        var hopQueue: [Int32] = []
        hopQueue.reserveCapacity(min(n, tail / 2 + 64))
        // 只从阶段 1 边界像素出发，避免遍历整个实心躯干
        for idx in 0..<tail {
            let i = Int(queue[idx]), x = i % w, y = i / w
            var isBorder = false
            if x > 0 && state[i - 1] == 0 { isBorder = true }
            else if x + 1 < w && state[i + 1] == 0 { isBorder = true }
            else if y > 0 && state[i - w] == 0 { isBorder = true }
            else if y + 1 < h && state[i + w] == 0 { isBorder = true }
            if isBorder {
                hopDist[i] = 0
                hopDepth[i] = ownerDepth[i]
                hopQueue.append(Int32(i))
            }
        }
        var hHead = 0
        var newlyReached: [Int32] = []
        let dx4 = [-1, 1, 0, 0], dy4 = [0, 0, -1, 1]
        while hHead < hopQueue.count {
            let i = Int(hopQueue[hHead]); hHead += 1
            let dist = hopDist[i]
            if dist >= hopR { continue }
            let x = i % w, y = i / w
            let dVal = hopDepth[i]
            for k in 0..<4 {
                let nx = x + dx4[k], ny = y + dy4[k]
                if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                let q = ny * w + nx
                if state[q] != 0 || hopDist[q] >= 0 { continue }
                if let tm = transMask, tm[q] > 0.05 { continue }
                hopDist[q] = dist + 1
                hopDepth[q] = dVal
                if alpha[q] > strandThresh {
                    state[q] = 1
                    ownerDepth[q] = dVal
                    newlyReached.append(Int32(q))
                } else {
                    hopQueue.append(Int32(q))
                }
            }
        }
        if !newlyReached.isEmpty {
            // 把接回来的孤立飞丝段再沿 alpha > 0.04 完整连通填满
            var gHead = 0, gTail = 0
            for idx in newlyReached {
                queue[gTail] = idx
                gTail += 1
            }
            runGeodesicBFS(alpha: alpha, threshold: strandThresh, width: w, height: h,
                           state: &state, ownerDepth: &ownerDepth, queue: &queue, head: &gHead, tail: &gTail)
        }

        // 未触达的孤立误检区域清零 alpha
        var cleanAlpha = [Float](repeating: 0, count: n)
        var anyAlpha = false
        for i in 0..<n where state[i] != 0 && alpha[i] > strandThresh {
            cleanAlpha[i] = alpha[i]
            anyAlpha = true
        }
        guard anyAlpha else { return nil }

        // 阶段 3：把有效 ownerDepth 向外多扩 3 圈到 alpha == 0 像素上，防止双线性采样在发丝边缘混入 0
        var paddedDepth = ownerDepth
        var padFrontier: [Int32] = []
        padFrontier.reserveCapacity(hopQueue.count + newlyReached.count + 64)
        for i in 0..<n where state[i] != 0 {
            let x = i % w, y = i / w
            if (x > 0 && state[i - 1] == 0) || (x + 1 < w && state[i + 1] == 0)
                || (y > 0 && state[i - w] == 0) || (y + 1 < h && state[i + w] == 0) {
                padFrontier.append(Int32(i))
            }
        }
        var nextFrontier: [Int32] = []
        for _ in 0..<3 {
            nextFrontier.removeAll(keepingCapacity: true)
            for idx in padFrontier {
                let i = Int(idx), x = i % w, y = i / w
                let dVal = paddedDepth[i]
                for dy in -1...1 {
                    let ny = y + dy
                    if ny < 0 || ny >= h { continue }
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = x + dx
                        if nx < 0 || nx >= w { continue }
                        let q = ny * w + nx
                        if paddedDepth[q] <= 0 {
                            paddedDepth[q] = dVal
                            nextFrontier.append(Int32(q))
                        }
                    }
                }
            }
            if nextFrontier.isEmpty { break }
            swap(&padFrontier, &nextFrontier)
        }

        return HairRefinement(alpha: FloatMap(width: w, height: h, values: cleanAlpha),
                              depth: FloatMap(width: w, height: h, values: paddedDepth))
    }

    /// 低分辨率（引导滤波 + SubjectMatte 之后、GlassesTransmission 与分层虚化之前）注入发丝归属视差。
    /// 公式与 GPU `hairRefineKernel` 完全一致。
    public static func apply(disparity: inout [Float], matte: inout [Float]?, width w: Int, height h: Int,
                             hair: HairRefinement, lens: LensParameters, normScale: Float) {
        let n = w * h
        guard n > 0, disparity.count == n else { return }
        let ha = SubjectMatte.sampleAt(hair.alpha, width: w, height: h)
        let hd = SubjectMatte.sampleAt(hair.depth, width: w, height: h)
        let L = max(w, h)
        let occluderMargin: Float = 0.08 * max(normScale, 1e-3)
        for i in 0..<n {
            let a = ha[i], dHair = hd[i]
            guard a > 0.04, dHair > 0 else { continue }
            let d = disparity[i]
            // 不覆盖挡在人物前面的更近前景物体（如前景花朵、手）
            if d > dHair + occluderMargin { continue }
            let hr = abs(lens.signedBlurRadius(disparity: dHair, imageLongSide: L))
            // 非对称阈值：焦内发丝用 0.12–0.42 保留 1–2px 细飘丝的同时抑制镂空缝隙里的微弱背景残留；
            // 焦外发丝用 0.04–0.16 让最细的发梢也彻底并入前景虚化，不在清晰背景上留锐利毛刺。
            let blend = hr < 0.25 ? smoothstep(0.12, 0.42, a) : smoothstep(0.04, 0.16, a)
            if blend <= 0 { continue }
            disparity[i] = d + blend * (dHair - d)
            if matte != nil {
                if hr < 0.25 {
                    matte![i] = max(matte![i], blend)
                } else {
                    matte![i] *= 1 - blend
                }
            }
        }
    }

    /// 全分辨率合成阶段按发丝遮罩微调虚化权重 `w`（与 GPU `compositeKernel` 公式完全一致）。
    ///  - 焦外发丝（`hairBlur > 0.5`）：在 3024px 全分辨率上抑制 1/3 分辨率双线性插值回渗的锐利黑丝残留；
    ///  - 焦内发丝（`hairBlur <= 0.5`）：在未被更近前景虚化遮挡（`fgCover` 低）时保留 1–2px 细发丝与发梢清晰度。
    @inline(__always)
    public static func refineCompositeWeight(w: Float, hairAlpha ha: Float, hairDepth hd: Float,
                                             fgCover: Float, lens: LensParameters, lowLongSide: Int) -> Float {
        guard ha > 0.03, hd > 0 else { return w }
        let hr = abs(lens.signedBlurRadius(disparity: hd, imageLongSide: lowLongSide))
        let hairBlur = smoothstep(0.25, 0.9, hr)
        if hairBlur > 0.5 {
            return max(w, smoothstep(0.03, 0.14, ha) * hairBlur)
        } else {
            let sharpHair = smoothstep(0.12, 0.45, ha) * (1 - hairBlur) * (1 - smoothstep(0.05, 0.35, fgCover))
            return min(w, 1 - sharpHair)
        }
    }

    // MARK: - 内部工具

    private static func runGeodesicBFS(alpha: [Float], threshold: Float, width w: Int, height h: Int,
                                       state: inout [UInt8], ownerDepth: inout [Float],
                                       queue: inout [Int32], head: inout Int, tail: inout Int) {
        while head < tail {
            let i = Int(queue[head]); head += 1
            let x = i % w, y = i / w
            let dVal = ownerDepth[i]
            let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
            let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
            for ny in y0...y1 {
                let row = ny * w
                for nx in x0...x1 {
                    let q = row + nx
                    if state[q] == 0 && alpha[q] > threshold {
                        state[q] = 1
                        ownerDepth[q] = dVal
                        queue[tail] = Int32(q)
                        tail += 1
                    }
                }
            }
        }
    }

    private static func erodeBinary(_ bin: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        guard r > 0 else { return bin }
        let inv = bin.map { $0 > 0.5 ? Float(0) : 1 }
        return SubjectMatte.dilateBinary(inv, width: w, height: h, radius: r).map { $0 > 0.5 ? 0 : 1 }
    }

    @inline(__always)
    private static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
