import Foundation

/// 对焦主体的提示：对焦点位置 + 主体遮罩参数（见 SubjectMatte）
public struct SubjectHint {
    public var point: (Float, Float)?
    public var parameters: SubjectMatteParameters
    /// 人像分割遮罩（和视差图同一画面，任意分辨率，0…1）。对焦点落在人身上时，整个人保持清晰 ——
    /// 包括伸出脸外、深度根本测不到的眼镜框
    public var personMask: FloatMap?
    /// 已经在深度图分辨率上算好的种子（LiveFrameAnalyzer 算好、CPU / GPU 渲染共用）；nil = 渲染时现算
    public var seeds: SubjectSeeds?
    public init(point: (Float, Float)?, parameters: SubjectMatteParameters = SubjectMatteParameters(),
                personMask: FloatMap? = nil, seeds: SubjectSeeds? = nil) {
        self.point = point
        self.parameters = parameters
        self.personMask = personMask
        self.seeds = seeds
    }
}

extension BokehRenderer {

    /// 双分辨率渲染：模糊在低分辨率上算，清晰部分用全分辨率原图。
    ///
    ///     输出 = 放大(低分辨率虚化结果) + (1 - w) × (全分辨率原图 - 放大(低分辨率原图))
    ///
    /// 第二项是原图的「高频细节」。w 是这个像素被虚化的程度：
    ///  - 在对焦面上（w = 0）：低分辨率虚化结果和低分辨率原图相同，输出就是全分辨率原图，完全清晰
    ///  - 被虚化的地方（w = 1）：只剩放大后的模糊结果（模糊本身没有细节，放大看不出来）
    /// w 同时考虑「自身的模糊半径」和「有没有被前景的虚化盖住」，前景虚化盖到主体上时细节也会被抹掉。
    ///
    /// - Parameters:
    ///   - full: 全分辨率图像（线性光）
    ///   - disparity: 任意分辨率的视差图（会被缩放、对齐到低分辨率图像）
    ///   - lowLongSide: 低分辨率的长边像素数（实时预览建议 360–480）
    ///   - temporal: 实时预览传同一个对象进来，跨帧稳定深度边缘和光斑；拍照编辑传 nil
    ///   - layerCenters: 分层位置（LiveFrameAnalyzer 按深度范围算好，GPU 版用同一组）；nil = 按这张视差图现算
    ///   - stillness: 画面整体静止的程度（LiveFrameAnalyzer 估计）；nil = TemporalState 自己估计
    ///   - depthAge: 深度是几帧之前的（FramePlan）。≥ 1 时按这一帧的画面把上一帧的深度重新对齐
    public func renderDetailPreserving(full: PlanarImage, disparity: FloatMap, lens: LensParameters,
                                       lowLongSide: Int, quality: RenderQuality = .preview,
                                       refinePasses: Int = 1, temporal: TemporalState? = nil,
                                       subject: SubjectHint? = nil, layerCenters: [Float]? = nil,
                                       stillness: Float? = nil, depthAge: Int = 0) -> PlanarImage {
        let scale = Float(lowLongSide) / Float(full.longSide)
        // 主体种子：在深度图分辨率上算（和 GPU 版共用同一套规则）
        var seeds = subject?.seeds
        if let sh = subject, seeds == nil {
            seeds = Self.computeSeeds(full: full, disparity: disparity, lens: lens, hint: sh)
        }
        // 所有人的遮罩：人身上不做焦外高光提亮。和 GPU 版一样，没有对焦视差时不用种子
        let people = lens.focusDisparity > 0 ? seeds?.people : nil
        if scale >= 0.95 {
            let luma = full.perceptualLuma()
            var d = DepthRefiner.refine(disparity: disparity, guide: full, passes: refinePasses, guideLuma: luma)
            if let t = temporal {
                d = t.realignStaleDepth(d, colors: full, guideLuma: luma,
                                        gfRadius: DepthRefiner.radius(disparity: disparity, image: full), depthAge: depthAge)
                d = t.prepare(luma: luma.values, disparity: d, stillness: stillness, freshDepth: depthAge == 0)
            }
            if let sh = subject, let seeds {
                d = SubjectMatte.apply(disparity: d, image: full, focusDisparity: lens.focusDisparity,
                                       parameters: sh.parameters, scale: lens.relativeScale,
                                       seeds: seeds, lens: lens).0
            }
            return render(image: full, disparity: d, lens: lens, quality: quality, temporal: temporal,
                          centers: layerCenters,
                          highlightExclusion: people.map { SubjectMatte.sampleAt($0, width: full.width, height: full.height) })
        }
        stageTimings.removeAll(keepingCapacity: true)
        var mark = DispatchTime.now().uptimeNanoseconds
        func lap(_ name: String) {
            let t = DispatchTime.now().uptimeNanoseconds
            stageTimings.append((name, Double(t - mark) / 1e6))
            mark = t
        }
        let W = full.width, H = full.height
        let low = Self.downsample(full, longSide: lowLongSide)
        let lw = low.width, lh = low.height
        let lowLuma = low.perceptualLuma()
        lap("缩小")
        var dLow = DepthRefiner.refine(disparity: disparity, guide: low, passes: refinePasses, guideLuma: lowLuma)
        lap("深度对齐")
        if let t = temporal {
            dLow = t.realignStaleDepth(dLow, colors: low, guideLuma: lowLuma,
                                       gfRadius: DepthRefiner.radius(disparity: disparity, image: low), depthAge: depthAge)
            dLow = t.prepare(luma: lowLuma.values, disparity: dLow, stillness: stillness, freshDepth: depthAge == 0)
        }
        lap("时间稳定")
        let refined = captureDebugMaps ? dLow : nil
        var matte: FloatMap?
        if let sh = subject, let seeds {
            let res = SubjectMatte.apply(disparity: dLow, image: low, focusDisparity: lens.focusDisparity,
                                         parameters: sh.parameters, scale: lens.relativeScale,
                                         seeds: seeds, lens: lens)
            dLow = res.0; matte = res.1
        }
        lap("主体遮罩")
        // 高光在全分辨率上逐像素判断，再按面积缩小（和像素格子的相位无关，细灯管不会一节一节地闪）
        let highlights = quality.highlightGain > 0 && quality.smoothHighlights
            ? Self.highlightMaps(full, width: lw, height: lh, threshold: quality.highlightThreshold) : nil
        var bokeh = render(image: low, disparity: dLow, lens: lens, quality: quality, temporal: temporal,
                           centers: layerCenters,
                           highlightExclusion: people.map { SubjectMatte.sampleAt($0, width: lw, height: lh) },
                           highlights: highlights)
        lap("虚化")
        stageTimings += renderTimings.map { ("虚化." + $0.0, $0.1) }

        // 低分辨率上的虚化程度 w
        let Ll = low.longSide
        var w = [Float](repeating: 0, count: lw * lh)
        for i in 0..<(lw * lh) {
            let r = abs(lens.signedBlurRadius(disparity: dLow.values[i], imageLongSide: Ll))
            let own = Self.smoothstep(0.25, 0.9, r)
            let diff = max(abs(bokeh.r[i] - low.r[i]), max(abs(bokeh.g[i] - low.g[i]), abs(bokeh.b[i] - low.b[i])))
            let spill = Self.smoothstep(0.015, 0.06, diff)
            w[i] = max(own, spill)
        }
        // 焦外的时间平滑（实时预览）
        temporal?.stabilizeBokeh(&bokeh, defocus: w)
        lap("焦外稳定")
        if captureDebugMaps {
            debugWeights = FloatMap(width: lw, height: lh, values: w)
            debugLowDisparity = dLow
            debugMatte = matte
            debugLow = low
            debugRefinedDisparity = refined
            debugBokeh = bokeh
        }

        // 双线性插值表（像素中心对齐）
        func table(_ n: Int, _ ln: Int) -> (i0: [Int32], i1: [Int32], t: [Float]) {
            var i0 = [Int32](repeating: 0, count: n), i1 = [Int32](repeating: 0, count: n), t = [Float](repeating: 0, count: n)
            let s = Float(ln) / Float(n)
            for k in 0..<n {
                let f = min(max((Float(k) + 0.5) * s - 0.5, 0), Float(ln - 1))
                let a = Int(f)
                i0[k] = Int32(a); i1[k] = Int32(min(a + 1, ln - 1)); t[k] = f - Float(a)
            }
            return (i0, i1, t)
        }
        let tx = table(W, lw), ty = table(H, lh)
        let hair = lens.focusDisparity > 0 ? seeds?.hair : nil
        let fgCov = lastForegroundCoverage

        var out = PlanarImage(width: W, height: H)
        // 一次遍历：插值 7 张低分辨率图并合成（启用高分辨率发丝精修时同步按像素中心双线性采样发丝遮罩与深度）
        let srcs = [w, low.r, low.g, low.b, bokeh.r, bokeh.g, bokeh.b]
        if let hair {
            let hw = hair.alpha.width, hh = hair.alpha.height
            let htx = table(W, hw), hty = table(H, hh)
            let fgArr = fgCov ?? [Float](repeating: 0, count: 1)
            let hasFg = fgCov != nil && fgCov!.count == lw * lh
            srcs[0].withUnsafeBufferPointer { wP in
            srcs[1].withUnsafeBufferPointer { lrP in
            srcs[2].withUnsafeBufferPointer { lgP in
            srcs[3].withUnsafeBufferPointer { lbP in
            srcs[4].withUnsafeBufferPointer { brP in
            srcs[5].withUnsafeBufferPointer { bgP in
            srcs[6].withUnsafeBufferPointer { bbP in
            full.r.withUnsafeBufferPointer { frP in
            full.g.withUnsafeBufferPointer { fgP in
            full.b.withUnsafeBufferPointer { fbP in
            out.r.withUnsafeMutableBufferPointer { orP in
            out.g.withUnsafeMutableBufferPointer { ogP in
            out.b.withUnsafeMutableBufferPointer { obP in
            tx.i0.withUnsafeBufferPointer { x0P in
            tx.i1.withUnsafeBufferPointer { x1P in
            tx.t.withUnsafeBufferPointer { txP in
            hair.alpha.values.withUnsafeBufferPointer { haP in
            hair.depth.values.withUnsafeBufferPointer { hdP in
            htx.i0.withUnsafeBufferPointer { hx0P in
            htx.i1.withUnsafeBufferPointer { hx1P in
            htx.t.withUnsafeBufferPointer { htxP in
            fgArr.withUnsafeBufferPointer { fcP in
                let Wt = wP.baseAddress!, LR = lrP.baseAddress!, LG = lgP.baseAddress!, LB = lbP.baseAddress!
                let BR = brP.baseAddress!, BG = bgP.baseAddress!, BB = bbP.baseAddress!
                let FR = frP.baseAddress!, FG = fgP.baseAddress!, FB = fbP.baseAddress!
                let OR = orP.baseAddress!, OG = ogP.baseAddress!, OB = obP.baseAddress!
                let X0 = x0P.baseAddress!, X1 = x1P.baseAddress!, TX = txP.baseAddress!
                let HA = haP.baseAddress!, HD = hdP.baseAddress!
                let HX0 = hx0P.baseAddress!, HX1 = hx1P.baseAddress!, HTX = htxP.baseAddress!
                let FC = fcP.baseAddress!
                parallelFor(H) { y in
                    let r0 = Int(ty.i0[y]) * lw, r1 = Int(ty.i1[y]) * lw, fy = ty.t[y]
                    let hr0 = Int(hty.i0[y]) * hw, hr1 = Int(hty.i1[y]) * hw, hfy = hty.t[y]
                    @inline(__always) func bil(_ P: UnsafePointer<Float>, _ a: Int, _ b: Int, _ fx: Float) -> Float {
                        let top = P[r0 + a] + (P[r0 + b] - P[r0 + a]) * fx
                        let bot = P[r1 + a] + (P[r1 + b] - P[r1 + a]) * fx
                        return top + (bot - top) * fy
                    }
                    @inline(__always) func hbil(_ P: UnsafePointer<Float>, _ a: Int, _ b: Int, _ fx: Float) -> Float {
                        let top = P[hr0 + a] + (P[hr0 + b] - P[hr0 + a]) * fx
                        let bot = P[hr1 + a] + (P[hr1 + b] - P[hr1 + a]) * fx
                        return top + (bot - top) * hfy
                    }
                    for x in 0..<W {
                        let a = Int(X0[x]), b = Int(X1[x]), fx = TX[x]
                        var wVal = bil(Wt, a, b, fx)
                        let haIdx0 = Int(HX0[x]), haIdx1 = Int(HX1[x]), hfx = HTX[x]
                        let haVal = hbil(HA, haIdx0, haIdx1, hfx)
                        if haVal > 0.03 {
                            let hdVal = hbil(HD, haIdx0, haIdx1, hfx)
                            let fgCover = hasFg ? bil(FC, a, b, fx) : 0
                            wVal = HairMatte.refineCompositeWeight(w: wVal, hairAlpha: haVal, hairDepth: hdVal,
                                                                   fgCover: fgCover, lens: lens, lowLongSide: Ll)
                        }
                        let keep = 1 - wVal
                        let i = y * W + x
                        OR[i] = bil(BR, a, b, fx) + keep * (FR[i] - bil(LR, a, b, fx))
                        OG[i] = bil(BG, a, b, fx) + keep * (FG[i] - bil(LG, a, b, fx))
                        OB[i] = bil(BB, a, b, fx) + keep * (FB[i] - bil(LB, a, b, fx))
                    }
                }
            }}}}}}}}}}}}}}}}}}}}}}
        } else {
            srcs[0].withUnsafeBufferPointer { wP in
            srcs[1].withUnsafeBufferPointer { lrP in
            srcs[2].withUnsafeBufferPointer { lgP in
            srcs[3].withUnsafeBufferPointer { lbP in
            srcs[4].withUnsafeBufferPointer { brP in
            srcs[5].withUnsafeBufferPointer { bgP in
            srcs[6].withUnsafeBufferPointer { bbP in
            full.r.withUnsafeBufferPointer { frP in
            full.g.withUnsafeBufferPointer { fgP in
            full.b.withUnsafeBufferPointer { fbP in
            out.r.withUnsafeMutableBufferPointer { orP in
            out.g.withUnsafeMutableBufferPointer { ogP in
            out.b.withUnsafeMutableBufferPointer { obP in
            tx.i0.withUnsafeBufferPointer { x0P in
            tx.i1.withUnsafeBufferPointer { x1P in
            tx.t.withUnsafeBufferPointer { txP in
                let Wt = wP.baseAddress!, LR = lrP.baseAddress!, LG = lgP.baseAddress!, LB = lbP.baseAddress!
                let BR = brP.baseAddress!, BG = bgP.baseAddress!, BB = bbP.baseAddress!
                let FR = frP.baseAddress!, FG = fgP.baseAddress!, FB = fbP.baseAddress!
                let OR = orP.baseAddress!, OG = ogP.baseAddress!, OB = obP.baseAddress!
                let X0 = x0P.baseAddress!, X1 = x1P.baseAddress!, TX = txP.baseAddress!
                parallelFor(H) { y in
                    let r0 = Int(ty.i0[y]) * lw, r1 = Int(ty.i1[y]) * lw, fy = ty.t[y]
                    @inline(__always) func bil(_ P: UnsafePointer<Float>, _ a: Int, _ b: Int, _ fx: Float) -> Float {
                        let top = P[r0 + a] + (P[r0 + b] - P[r0 + a]) * fx
                        let bot = P[r1 + a] + (P[r1 + b] - P[r1 + a]) * fx
                        return top + (bot - top) * fy
                    }
                    for x in 0..<W {
                        let a = Int(X0[x]), b = Int(X1[x]), fx = TX[x]
                        let keep = 1 - bil(Wt, a, b, fx)
                        let i = y * W + x
                        OR[i] = bil(BR, a, b, fx) + keep * (FR[i] - bil(LR, a, b, fx))
                        OG[i] = bil(BG, a, b, fx) + keep * (FG[i] - bil(LG, a, b, fx))
                        OB[i] = bil(BB, a, b, fx) + keep * (FB[i] - bil(LB, a, b, fx))
                    }
                }
            }}}}}}}}}}}}}}}}
        }
        lap("合成")
        return out
    }

    /// 在深度图分辨率上算主体种子（颜色从原图缩小得到）
    static func computeSeeds(full: PlanarImage, disparity: FloatMap, lens: LensParameters, hint: SubjectHint) -> SubjectSeeds {
        let filled = DepthRefiner.fillInvalid(disparity)
        let colors = full.resized(width: filled.width, height: filled.height)
        var seeds = SubjectMatte.seeds(depth: filled, colors: colors, focusDisparity: lens.focusDisparity,
                                       focusPoint: hint.point, parameters: hint.parameters, scale: lens.relativeScale,
                                       personMask: hint.personMask, lens: lens)
        seeds.people = hint.personMask?.resized(width: filled.width, height: filled.height)
        return seeds
    }

    /// 缩小到指定长边：整数倍时用盒式平均（快），否则用通用缩放
    static func downsample(_ img: PlanarImage, longSide: Int) -> PlanarImage {
        let k = img.longSide / max(1, longSide)
        if k >= 2 && img.longSide % longSide == 0 && img.width % k == 0 && img.height % k == 0 {
            let lw = img.width / k, lh = img.height / k
            var out = PlanarImage(width: lw, height: lh)
            let inv = 1 / Float(k * k)
            let W = img.width
            func box(_ src: [Float]) -> [Float] {
                var dst = [Float](repeating: 0, count: lw * lh)
                src.withUnsafeBufferPointer { sp in
                dst.withUnsafeMutableBufferPointer { dp in
                    let S = sp.baseAddress!, D = dp.baseAddress!
                    parallelFor(lh) { y in
                        for x in 0..<lw {
                            var s: Float = 0
                            for yy in 0..<k {
                                let row = (y * k + yy) * W + x * k
                                for xx in 0..<k { s += S[row + xx] }
                            }
                            D[y * lw + x] = s * inv
                        }
                    }
                }}
                return dst
            }
            out.r = box(img.r); out.g = box(img.g); out.b = box(img.b)
            return out
        }
        let s = Float(longSide) / Float(img.longSide)
        return img.resized(width: max(1, Int((Float(img.width) * s).rounded())),
                           height: max(1, Int((Float(img.height) * s).rounded())))
    }
}
