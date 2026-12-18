import Foundation

/// 主体遮罩：让「对焦的那个东西」整个保持清晰，边缘贴着它在画面里的真实轮廓。
///
/// 问题：实时深度只有 320×240，物体边缘和彩色画面对不齐（近处更明显）。拍拳头时，
/// 拳头上沿有一圈像素的深度其实是背景的深度，于是这一圈被当成背景虚化掉，
/// 看起来拳头「缺了一块」、半透明。
///
/// 做法（全部在低分辨率上）：
///  1. 深度在对焦面 ±band（相对距离）以内、并且和对焦点连通的区域，作为主体的「核心」
///  2. 用彩色画面做引导滤波，把核心的边界吸附到颜色边缘上 —— 深度缺掉的那一圈，
///     只要颜色和主体一样、和背景不一样，就会被补回来；深度多出来的一圈（主体深度渗到背景上）
///     会被削掉
///  3. 输出 0...1 的遮罩 α：α 越大，越把这个像素的视差拉向对焦面（完全清晰）；
///     核心之外、颜色却被判成「不是主体」的像素，视差推向附近背景，避免主体外面留一圈清晰的光晕
public struct SubjectMatteParameters: Equatable {
    /// 视为主体的深度范围（相对对焦距离，0.25 = ±25%）
    public var band: Float = 0.25
    /// 引导滤波半径（占长边比例）。决定能修正多宽的边缘错位
    public var radiusFraction: Float = 1.0 / 70
    /// 引导滤波正则项（越小越贴颜色边缘）
    public var epsilon: Float = 4e-4
    /// 只要和对焦点连通的部分（排除画面别处碰巧同样远的东西）
    public var connectToFocus = true
    /// 在对焦点附近找连通种子的范围（占长边比例）
    public var seedSearch: Float = 0.08
    /// 按颜色把主体边缘补回来的最大宽度（占长边比例，0 = 关闭）。双摄视差（尤其 4× 长焦）分辨率低、边缘糊，
    /// 主体的深度边界会往里缩一圈：盒子顶面、侧边这一圈拿到的是背景的深度，被虚化成一层「蒙层」。
    /// 这一圈里的像素，颜色更像旁边的主体、不像更外面的背景时，算回主体
    /// 相对深度（双摄 / AI）时用 colorGrowth；LiDAR 用 absoluteColorGrowth（见下）
    public var colorGrowth: Float = 1.0 / 24
    /// LiDAR（绝对深度）的按颜色补边宽度。LiDAR 的边缘大体是准的，但系统滤波会在物体和远处背景之间抹出几个像素的过渡：
    /// 斜着看到的盒子顶面在深度图里只有十来个像素高，靠后的那一半拿到的是「半路」的深度，被当成背景虚化，
    /// 盒子顶上像蒙了一层。补的范围比双摄窄一些，免得把紧挨着主体、颜色相近的后面的东西拉清晰
    public var absoluteColorGrowth: Float = 1.0 / 40
    /// 物体分割（Vision 前景实例）里对焦的那个物体：深度在 ±band 以内的像素至少占这么多，才把整个物体当主体。
    /// 物体分割有时会把一大片（比如一路延伸到远处的桌面）当成一个物体，深度对不上就不用它
    public var objectDepthAgreement: Float = 0.6
    /// 「本来就清晰」的界线：按镜头算，虚化半径不超过长边的这个比例（0.15%，1440 宽约 2 像素）。
    ///
    /// 清晰还是虚化只由镜头（深度）决定，遮罩不能把镜头会明显虚化的东西拉清晰。所以：
    ///  - 深度核心（和对焦点连通、直接拉到对焦面的那块）只收镜头算出来本来就清晰的像素，用来去掉深度噪声，
    ///    不再用 ±band：±25% 是 1× 时定的，长焦时镜头的清晰范围窄得多，±25% 里连着的墙、桌面、后面的人
    ///    会被整块拉清晰，一出范围又突然变糊（硬过渡）。1× 对焦 2 m 时 ±25% 的后沿正好是 0.15%，所以 1× 基本不变
    ///  - 没有人像实例时，对焦的那个人只留人像遮罩里深度对得上的部分（见 LiveFrameAnalyzer.focusedPerson）
    public var sharpLimit: Float = 0.0015
    /// 按人像遮罩修深度边缘（SegmentEdgeRepair）：分界线两边各多宽的深度不可信（占深度图长边比例，0 = 不修；
    /// 160 宽时 2 个像素）。LiDAR 的系统滤波一样会在人和远处背景之间抹出几个像素的过渡，用同一个宽度
    public var edgeRepair: Float = 1.0 / 80
    /// 对焦的是人时，人像遮罩外面还让颜色补多宽（占深度图长边比例；0 = 遮罩外面一个像素都不让颜色补）。
    ///
    /// 人的边界由分割说了算：遮罩外面的像素，颜色补边（growByColor）和彩色引导滤波都不能把它拉回对焦面，
    /// 只有深度（深度核心）能。以前颜色补边对人也照样补 D（LiDAR 长边的 1/40，双摄 1/24）那么宽，
    /// 而且对后面多远都不设限：黑衣服的人，下巴、脖子和领口围出的空隙里露出后面柜子上的黑白方格，
    /// 黑格和衣服一个颜色，贴着领口的那几排被整片拉清晰（录屏 xiba-wenti、24-xiaba）。
    /// 留 1～2 个像素也不行：真实画面里方格一格只有 1～2 个深度像素，贴着领口的第一排照样被拉清晰。
    /// 遮罩边上的软边不受影响（person 种子本身是软的，α 照样和它取最大）。
    /// 对焦的不是人（物体、Vision 认不出来的盆栽）时不管，照旧按颜色补边。负数 = 关掉这条规则（回到以前的行为）
    public var colorMargin: Float = 0
    /// 眼镜带（FaceBand）里，人像遮罩的软边到多少就算人（SubjectMatte.withAccessories）。
    /// 侧脸时远处那片镜片在 Vision 遮罩的 0.1～0.5 之间（调试录制 rec-20261109-152800）；
    /// 0 = 关掉（眼镜带里也按 0.5）
    public var accessoryThreshold: Float = 0.1
    /// 眼镜带里的软边最多收到离人多远（眼镜带宽的比例，约脸宽的 10%；不小于修边的带子）：镜片伸出脸外不会太远，
    /// 再往外的软边交给深度（SubjectMatte.accessories）
    public var accessoryReach: Float = 0.06
    /// 拍照时 Apple 给的眼镜遮罩（AVSemanticSegmentationMatte .glasses）到多少算眼镜（SubjectMatte.glassesAccessories）。
    /// 拍照调试包 photo-20261110-095906：镜片上 0.45～0.6，镜框四周的毛边和贴着镜片的背景里的东西 ≤ 0.2
    public var glassesThreshold: Float = 0.3
    /// 眼镜那一块的 AI 深度（SubjectMatte.glassesByLocalDepth）里，离「人」多近算和脸一样近：
    /// 0 = 这一块里背景的深度，1 = 这一块里人的深度。五张拍照调试包回放：0.35～0.55 结果一样，
    /// 0.7 时 photo-20261110-170521 远侧的镜片就补不上了（那片镜片比脸稍远一点）。取平的那一段的中间
    public var localDepthNear: Float = 0.45

    public init() {}
}

/// 画面里一块区域上的相对深度（AI 单目深度，越大越近）。只在这一块里和它自己比，不和硬件深度比数值。
/// 拍照时在眼镜那一块单独跑一次深度模型：整张图跑分辨率不够，伸出脸外的镜片认不出来
public struct LocalDepth {
    /// 这一块的深度（任意分辨率，越大越近）
    public var map: FloatMap
    /// 这一块在整张画面里的位置（归一化，左上角原点，和照片同一个方向）
    public var x0: Float, y0: Float, x1: Float, y1: Float

    public init(map: FloatMap, x0: Float, y0: Float, x1: Float, y1: Float) {
        self.map = map
        self.x0 = x0; self.y0 = y0; self.x1 = x1; self.y1 = y1
    }
}

/// 主体的「种子」：在深度图分辨率（≤ 320×240）上、用 CPU 算好的几张小遮罩。
/// 需要「连通」「找最近」这类逐像素顺序依赖的计算都在这里做（数据量小，CPU 几毫秒），
/// 低分辨率上的逐像素处理（引导滤波、修正视差）由 CPU 参考实现或 GPU（Metal）按同样的规则完成。
public struct SubjectSeeds {
    /// 和对焦点连通的深度核心（膨胀 1 像素）。nil = 不做连通限制（对焦点附近找不到核心）
    public var connect: FloatMap?
    /// 不看深度、直接算进主体的像素：按颜色补回的边、对焦的那个人
    public var extra: FloatMap?
    /// 对焦的那个人的软边遮罩（0…1），引导滤波之后再取最大值
    public var person: FloatMap?
    /// 不做焦外高光提亮的地方（0…1，深度图分辨率）：画面里所有人（不只是对焦的那个人），
    /// 拍照时再加上 HDR 增益图说不是光源的过曝亮区（白色表面，HDRHighlights.nonLightMask）。
    /// 人和白色表面都不会是光源，被顶灯照亮的白衣服、肩膀、白盒子边哪怕过曝了，提亮以后也只会糊成一大片假的过曝光晕。
    /// CPU（DetailPreserving 的 highlightExclusion）和 GPU（boostKernel 的 people 纹理）都只拿它做这一件事
    public var people: FloatMap?
    /// 颜色说了不算的地方（0/1，深度图分辨率）：对焦的人旁边、人像遮罩外面 colorMargin 以外的一圈。
    /// 这里颜色补边不补，彩色引导滤波的 α 不能超过深度核心（只有深度能把它拉回对焦面），见 SubjectMatte.colorBlock。
    /// nil = 不限制（对焦的不是人，或者没有人像遮罩）
    public var colorBlock: FloatMap?
    /// 拍照眼镜中可信的透射背景：与主体保护分开，在最终深度修正后恢复。
    public var transmission: GlassesTransmission?
    /// 静态照片的高分辨率发丝精修数据（MODNet + ViTMatte-Small）：nil = 不启用（实时预览与未启用照片零开销）
    public var hair: HairRefinement?

    public init(connect: FloatMap? = nil, extra: FloatMap? = nil, person: FloatMap? = nil, people: FloatMap? = nil,
                colorBlock: FloatMap? = nil, transmission: GlassesTransmission? = nil, hair: HairRefinement? = nil) {
        self.connect = connect
        self.extra = extra
        self.person = person
        self.people = people
        self.colorBlock = colorBlock
        self.transmission = transmission
        self.hair = hair
    }
}

public enum SubjectMatte {

    /// 在深度图分辨率上算主体的种子。
    /// - Parameters:
    ///   - depth: 已裁切、已补洞的视差图（深度图分辨率）
    ///   - colors: 同一块画面、同样尺寸的彩色图（线性光），按颜色补边用；nil = 不补
    ///   - focusPoint: 对焦点（归一化坐标）
    ///   - scale: 相对距离的分母（LensParameters.relativeScale），nil = 对焦视差
    ///   - personMask: 人像分割（同一块画面，任意分辨率）
    ///   - lens: 这一帧的镜头。给了就按镜头定深度核心（虚化半径 ≤ sharpLimit，见 SubjectMatteParameters.sharpLimit）；
    ///     nil = 旧规则（±band）
    ///   - sharpPeople: 别的人身上按深度本来就清晰的像素（和 depth 一样大，0…1，见 LiveFrameAnalyzer.sharpPeople）：
    ///     和对焦的人一样整片锁在对焦面，细的眼镜框、头发渲染时不会再被深度对齐抹糊
    ///   - focusedPersonMask: 已按实例选中、排除其他人并对齐的单人软遮罩；遮挡后断开的手脚也属于这个人，不再按连通区域删减
    ///   - colorBlock: 颜色说了不算的地方（和 depth 一样大，0/1，见 colorBlock(people:subject:…)）：颜色补边不补这里，
    ///     原样放进 SubjectSeeds.colorBlock 交给渲染（彩色引导滤波的 α 在这里不超过深度核心）
    public static func seeds(depth: FloatMap, colors: PlanarImage?, focusDisparity df: Float,
                             focusPoint: (Float, Float)?, parameters p: SubjectMatteParameters,
                             scale: Float? = nil, personMask: FloatMap? = nil,
                             lens: LensParameters? = nil, sharpPeople: FloatMap? = nil,
                             focusedPersonMask: FloatMap? = nil, colorBlock: FloatMap? = nil) -> SubjectSeeds {
        let w = depth.width, h = depth.height, n = w * h
        var result = SubjectSeeds()
        guard df > 0, n > 0 else { return result }
        let block = colorBlock.map { $0.width == w && $0.height == h ? $0.values : $0.resized(width: w, height: h).values }
        if let block, block.contains(where: { $0 >= 0.5 }) {
            result.colorBlock = FloatMap(width: w, height: h, values: block)
        }
        let d = depth.values
        let norm = max(scale ?? df, 1e-3)
        // 深度核心：±band 以内，并且按镜头算本来就清晰（渲染那边的深度核心 = ±band 以内 且 connect ≥ 0.5，
        // 所以这里的核心必须是 ±band 的子集）
        let bandCore = sharpCore(d, focusDisparity: df, norm: norm, band: p.band, lens: nil, limit: 0)
        var core = lens.map { sharpCore(d, focusDisparity: df, norm: norm, band: p.band, lens: $0, limit: p.sharpLimit) }
            ?? bandCore
        var component = p.connectToFocus ? focusPoint.flatMap {
            connectedComponent(core, width: w, height: h, near: $0, searchFraction: p.seedSearch)
        } : nil
        if component == nil, p.connectToFocus, lens != nil, let fp = focusPoint {
            // 对焦点附近一个本来就清晰的像素都没有（深度噪声大）：退回 ±band
            core = bandCore
            component = connectedComponent(core, width: w, height: h, near: fp, searchFraction: p.seedSearch)
        }
        var connected = core
        if let c = component {
            connected = c
            // 旧规则（±band）膨胀 1 像素：放大到低分辨率后，细化过的深度边缘可能比这里宽一点。
            // 按镜头定核心时不膨胀：长焦时一个深度像素的桌面就差好几档虚化，多拉清晰一圈，过渡就变硬（边缘交给颜色补边）
            let grow = lens != nil && core != bandCore ? 0 : 1
            result.connect = FloatMap(width: w, height: h, values: dilateBinary(c, width: w, height: h, radius: grow))
        } else if lens != nil {
            // 不做连通限制时也要把按镜头定的范围交给渲染
            result.connect = FloatMap(width: w, height: h, values: dilateBinary(core, width: w, height: h, radius: 1))
        }
        var extra = [Float](repeating: 0, count: n)
        var hasExtra = false
        if p.colorGrowth > 0, let colors, colors.width == w, colors.height == h {
            let grown = growByColor(core: connected, disparity: d, focusDisparity: df, norm: norm, band: p.band,
                                    image: colors, width: w, height: h, fraction: p.colorGrowth)
            for i in 0..<n where grown[i] > 0.5 && (block == nil || block![i] < 0.5) { extra[i] = 1; hasExtra = true }
        }
        var person = personMask.flatMap { personRegion($0, width: w, height: h, focusPoint: focusPoint) }
        if let focused = focusedPersonMask {
            let selected = focused.resized(width: w, height: h).values
            var v = person ?? [Float](repeating: 0, count: n)
            for i in 0..<n { v[i] = max(v[i], selected[i]) }
            person = v
        }
        if let also = sharpPeople, also.width == w, also.height == h, also.values.contains(where: { $0 > 0.5 }) {
            var v = person ?? [Float](repeating: 0, count: n)
            for i in 0..<n { v[i] = max(v[i], also.values[i]) }
            person = v
        }
        if let person {
            result.person = FloatMap(width: w, height: h, values: person)
            for i in 0..<n where person[i] > 0.5 { extra[i] = 1; hasExtra = true }
        }
        if hasExtra { result.extra = FloatMap(width: w, height: h, values: extra) }
        return result
    }

    /// 深度核心候选：|相对距离| < band，并且（给了镜头时）虚化半径不超过长边的 limit
    static func sharpCore(_ d: [Float], focusDisparity df: Float, norm: Float, band: Float,
                          lens: LensParameters?, limit: Float) -> [Float] {
        var core = [Float](repeating: 0, count: d.count)
        // ±band 和镜头的清晰范围都是视差区间，取交集后逐像素只比两次大小
        var lo = df - band * norm, hi = df + band * norm
        if let lens {
            let r = lens.sharpDisparityRange(limit: limit)
            lo = max(lo, r.low); hi = min(hi, r.high)
        }
        d.withUnsafeBufferPointer { dp in
        core.withUnsafeMutableBufferPointer { cp in
            for i in 0..<dp.count where dp[i] > lo && dp[i] < hi { cp[i] = 1 }
        }}
        return core
    }

    /// 低分辨率上：按种子定出主体核心，彩色引导滤波得到遮罩 α，修正视差。
    /// 规则（GPU 版一模一样）：
    ///   深度核心 = |相对距离| < band 且（没有连通限制 或 connect ≥ 0.5）
    ///   核心 = 深度核心 或 extra ≥ 0.5
    ///   α = smoothstep(0.25, 0.75, 彩色引导滤波(核心))；colorBlock ≥ 0.5 的地方不超过深度核心；
    ///   再和 smoothstep(0.3, 0.7, person) 取最大
    ///   视差 = d + α(d_f − d)；深度核心里但 α 低的（深度渗出来的），推向附近更远的视差
    /// - Returns: (修正后的视差, 遮罩 α)
    public static func apply(disparity: FloatMap, image: PlanarImage, focusDisparity df: Float,
                             parameters p: SubjectMatteParameters, scale: Float? = nil,
                             seeds: SubjectSeeds, lens: LensParameters? = nil) -> (FloatMap, FloatMap) {
        let w = disparity.width, h = disparity.height, n = w * h
        precondition(image.width == w && image.height == h)
        guard df > 0 else { return (disparity, FloatMap(width: w, height: h)) }
        let d = disparity.values
        let norm = max(scale ?? df, 1e-3)
        let connect = seeds.connect.map { sampleAt($0, width: w, height: h) }
        let extra = seeds.extra.map { sampleAt($0, width: w, height: h) }
        let person = seeds.person.map { sampleAt($0, width: w, height: h) }
        let block = seeds.colorBlock.map { sampleAt($0, width: w, height: h) }

        var depthCore = [Float](repeating: 0, count: n)
        var core = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let inBand = abs((d[i] - df) / norm) < p.band
            let dc: Float = inBand && (connect == nil || connect![i] >= 0.5) ? 1 : 0
            depthCore[i] = dc
            core[i] = dc > 0 || (extra != nil && extra![i] >= 0.5) ? 1 : 0
        }

        // 彩色引导滤波（三个通道分别做引导，取平均，比只用亮度更能区分肤色和粉色屏幕这类亮度接近的颜色）
        let r = radius(width: w, height: h, parameters: p)
        var alpha = colorGuidedAverage(image: image, input: core, width: w, height: h, radius: r, epsilon: p.epsilon)
        for i in 0..<n { alpha[i] = smoothstep(0.25, 0.75, alpha[i]) }
        // 人像遮罩外面那一圈，颜色说了不算：引导滤波会顺着颜色把核心带出去（和黑衣服同色的黑格），这里只认深度核心
        if let block {
            for i in 0..<n where block[i] >= 0.5 { alpha[i] = min(alpha[i], depthCore[i]) }
        }
        if let person {
            for i in 0..<n { alpha[i] = max(alpha[i], smoothstep(0.3, 0.7, person[i])) }
        }

        // 修正视差
        //    α 高：拉到对焦面（主体整体清晰，包括深度缺掉的边）
        //    深度核心内但 α 低（颜色说不是主体，是深度渗出来的）：换成附近较远的视差，按背景虚化
        let farNearby = minFilter(d, width: w, height: h, radius: r)
        var out = d
        for i in 0..<n {
            let a = alpha[i]
            var v = d[i] + a * (df - d[i])
            let leak = max(0, depthCore[i] - a)
            if leak > 0 && farNearby[i] < df - p.band * norm {
                v += leak * (farNearby[i] - v)
            }
            out[i] = v
        }
        if let hair = seeds.hair, let lens {
            var optAlpha: [Float]? = alpha
            HairMatte.apply(disparity: &out, matte: &optAlpha, width: w, height: h,
                            hair: hair, lens: lens, normScale: norm)
            if let updated = optAlpha { alpha = updated }
        }
        if let transmission = seeds.transmission {
            let t = transmission.sampled(width: w, height: h)
            for i in 0..<n where t.mask[i] > 0 && t.disparity[i] > 0 {
                out[i] += t.mask[i] * (t.disparity[i] - out[i])
                alpha[i] *= 1 - t.mask[i]
            }
        }
        return (FloatMap(width: w, height: h, values: out), FloatMap(width: w, height: h, values: alpha))
    }

    /// 兼容旧接口：在给定分辨率上同时算种子和遮罩（照片编辑、测试用）
    public static func apply(disparity: FloatMap, image: PlanarImage, focusDisparity df: Float,
                             focusPoint: (Float, Float)?, parameters p: SubjectMatteParameters,
                             scale: Float? = nil, personMask: FloatMap? = nil) -> (FloatMap, FloatMap) {
        let s = seeds(depth: disparity, colors: image, focusDisparity: df, focusPoint: focusPoint,
                      parameters: p, scale: scale, personMask: personMask)
        return apply(disparity: disparity, image: image, focusDisparity: df, parameters: p, scale: scale, seeds: s)
    }

    /// 引导滤波 / 最小值滤波的半径（低分辨率像素）
    public static func radius(width w: Int, height h: Int, parameters p: SubjectMatteParameters) -> Int {
        max(2, Int(Float(max(w, h)) * p.radiusFraction))
    }

    /// 把种子遮罩按像素中心双线性采样到 w×h（和 GPU 的线性采样一致）
    static func sampleAt(_ m: FloatMap, width w: Int, height h: Int) -> [Float] {
        if m.width == w && m.height == h { return m.values }
        var out = [Float](repeating: 0, count: w * h)
        let sx = Float(m.width) / Float(w), sy = Float(m.height) / Float(h)
        for y in 0..<h {
            let fy = (Float(y) + 0.5) * sy
            for x in 0..<w { out[y * w + x] = m.sampleBilinear(x: (Float(x) + 0.5) * sx, y: fy) }
        }
        return out
    }

    /// 三个颜色通道分别做引导滤波（引导图是 sqrt(线性光)，近似感知亮度），结果取平均。
    /// 和逐通道调用 DepthRefiner.guidedFilter 结果相同，只是共用输入的均值、逐行并行
    static func colorGuidedAverage(image: PlanarImage, input p: [Float], width w: Int, height h: Int,
                                   radius r: Int, epsilon eps: Float) -> [Float] {
        let n = w * h
        let meanP = BoxFilter.mean(p, width: w, height: h, radius: r)
        var alpha = [Float](repeating: 0, count: n)
        var I = [Float](repeating: 0, count: n), Ip = I, II = I
        for ch in 0..<3 {
            let src = ch == 0 ? image.r : (ch == 1 ? image.g : image.b)
            src.withUnsafeBufferPointer { sp in
            p.withUnsafeBufferPointer { pp in
            I.withUnsafeMutableBufferPointer { ip in
            Ip.withUnsafeMutableBufferPointer { ipp in
            II.withUnsafeMutableBufferPointer { iip in
                let S = sp.baseAddress!, P = pp.baseAddress!, G = ip.baseAddress!, GP = ipp.baseAddress!, GG = iip.baseAddress!
                parallelFor(h) { y in
                    for i in (y * w)..<(y * w + w) {
                        let g = sqrtf(max(0, S[i]))
                        G[i] = g; GP[i] = g * P[i]; GG[i] = g * g
                    }
                }
            }}}}}
            let meanI = BoxFilter.mean(I, width: w, height: h, radius: r)
            let meanIp = BoxFilter.mean(Ip, width: w, height: h, radius: r)
            let meanII = BoxFilter.mean(II, width: w, height: h, radius: r)
            var a = [Float](repeating: 0, count: n), b = a
            a.withUnsafeMutableBufferPointer { ap in
            b.withUnsafeMutableBufferPointer { bp in
                let A = ap.baseAddress!, B = bp.baseAddress!
                parallelFor(h) { y in
                    for i in (y * w)..<(y * w + w) {
                        let cov = meanIp[i] - meanI[i] * meanP[i]
                        let varI = meanII[i] - meanI[i] * meanI[i]
                        A[i] = cov / (varI + eps)
                        B[i] = meanP[i] - A[i] * meanI[i]
                    }
                }
            }}
            let meanA = BoxFilter.mean(a, width: w, height: h, radius: r)
            let meanB = BoxFilter.mean(b, width: w, height: h, radius: r)
            alpha.withUnsafeMutableBufferPointer { op in
            I.withUnsafeBufferPointer { ip in
                let O = op.baseAddress!, G = ip.baseAddress!
                parallelFor(h) { y in
                    for i in (y * w)..<(y * w + w) { O[i] += (meanA[i] * G[i] + meanB[i]) / 3 }
                }
            }}
        }
        return alpha
    }

    /// 主体边缘按颜色补回（在给定分辨率上，通常是深度图分辨率）：对主体（core）外面 D 以内、不比对焦面更近的像素，
    /// 分别找附近颜色最接近的「主体像素」和「D 以外的背景像素」，明显更像主体的算回主体。
    /// 背景样本只取 D 以外的，因为 D 以内的深度本身就不可信（正是要修的那一圈）
    static func growByColor(core: [Float], disparity d: [Float], focusDisparity df: Float, norm: Float, band: Float,
                            image: PlanarImage, width w: Int, height h: Int, fraction: Float) -> [Float] {
        let hw = w, hh = h, hn = hw * hh
        var out = [Float](repeating: 0, count: w * h)
        guard hw >= 16, hh >= 12 else { return out }
        // 主体、颜色（sqrt 线性光 ≈ 感知）、相对距离
        var c = [Float](repeating: 0, count: hn)
        var cr = [Float](repeating: 0, count: hn), cg = cr, cb = cr
        var rel = [Float](repeating: 0, count: hn)
        // 每帧都跑（LiDAR 也开了）：用指针、按行并行，省掉数组越界检查
        core.withUnsafeBufferPointer { kP in d.withUnsafeBufferPointer { dP in
        image.r.withUnsafeBufferPointer { rP in image.g.withUnsafeBufferPointer { gP in image.b.withUnsafeBufferPointer { bP in
        c.withUnsafeMutableBufferPointer { cP in rel.withUnsafeMutableBufferPointer { relP in
        cr.withUnsafeMutableBufferPointer { crP in cg.withUnsafeMutableBufferPointer { cgP in cb.withUnsafeMutableBufferPointer { cbP in
            let K = kP.baseAddress!, Dd = dP.baseAddress!, R = rP.baseAddress!, Gi = gP.baseAddress!, B = bP.baseAddress!
            let C = cP.baseAddress!, Rl = relP.baseAddress!, CR = crP.baseAddress!, CG = cgP.baseAddress!, CB = cbP.baseAddress!
            parallelFor(hh) { y in
                for j in (y * hw)..<(y * hw + hw) {
                    C[j] = K[j] > 0.5 ? 1 : 0
                    CR[j] = sqrtf(max(0, R[j])); CG[j] = sqrtf(max(0, Gi[j])); CB[j] = sqrtf(max(0, B[j]))
                    Rl[j] = Dd[j].isFinite ? (Dd[j] - df) / norm : -1
                }
            }
        }}}}}}}}}}
        let D = max(3, Int(Float(max(hw, hh)) * fraction))
        // 离主体 D 以内（方形窗口近似）
        let near = dilateBinary(c, width: hw, height: hh, radius: D)
        guard c.contains(1) else { return out }
        // 每 cs×cs 一格（约长边的 1/60），分别记主体像素和背景样本（D 以外）的平均颜色
        let cs = max(2, max(hw, hh) / 60), gw = (hw + cs - 1) / cs, gh = (hh + cs - 1) / cs, gn = gw * gh
        var fC = [Float](repeating: 0, count: gn * 3), fN = [Float](repeating: 0, count: gn)
        var bC = [Float](repeating: 0, count: gn * 3), bN = [Float](repeating: 0, count: gn)
        // 每一行格子由一个线程累加（同一格里加的顺序和逐行扫描一样）
        fC.withUnsafeMutableBufferPointer { fCP in fN.withUnsafeMutableBufferPointer { fNP in
        bC.withUnsafeMutableBufferPointer { bCP in bN.withUnsafeMutableBufferPointer { bNP in
        c.withUnsafeBufferPointer { cP in near.withUnsafeBufferPointer { nP in
        cr.withUnsafeBufferPointer { crP in cg.withUnsafeBufferPointer { cgP in cb.withUnsafeBufferPointer { cbP in
            let FC = fCP.baseAddress!, FN = fNP.baseAddress!, BC = bCP.baseAddress!, BN = bNP.baseAddress!
            let C = cP.baseAddress!, N = nP.baseAddress!, CR = crP.baseAddress!, CG = cgP.baseAddress!, CB = cbP.baseAddress!
            parallelFor(gh) { gy in
                for y in (gy * cs)..<min(hh, gy * cs + cs) {
                    for x in 0..<hw {
                        let j = y * hw + x, g = gy * gw + x / cs
                        if C[j] > 0 {
                            FC[3 * g] += CR[j]; FC[3 * g + 1] += CG[j]; FC[3 * g + 2] += CB[j]; FN[g] += 1
                        } else if N[j] == 0 {
                            BC[3 * g] += CR[j]; BC[3 * g + 1] += CG[j]; BC[3 * g + 2] += CB[j]; BN[g] += 1
                        }
                    }
                }
            }
        }}}}}}}}}
        for g in 0..<gn {
            if fN[g] > 0 { let k = 1 / fN[g]; fC[3 * g] *= k; fC[3 * g + 1] *= k; fC[3 * g + 2] *= k }
            if bN[g] > 0 { let k = 1 / bN[g]; bC[3 * g] *= k; bC[3 * g + 1] *= k; bC[3 * g + 2] *= k }
        }
        let Rc = max(1, (2 * D + cs - 1) / cs)
        var grown = [Float](repeating: 0, count: hn)
        grown.withUnsafeMutableBufferPointer { gp in
            let G = gp.baseAddress!
            parallelFor(hh) { y in
                for x in 0..<hw {
                    let j = y * hw + x
                    guard near[j] > 0, c[j] == 0, rel[j] < band else { continue }
                    let pr = cr[j], pg = cg[j], pb = cb[j]
                    var dF = Float.infinity, dB = Float.infinity
                    let gx = x / cs, gy = y / cs
                    for yy in max(0, gy - Rc)...min(gh - 1, gy + Rc) {
                        for xx in max(0, gx - Rc)...min(gw - 1, gx + Rc) {
                            let g = yy * gw + xx
                            if fN[g] >= 2 {
                                let er = fC[3 * g] - pr, eg = fC[3 * g + 1] - pg, eb = fC[3 * g + 2] - pb
                                dF = min(dF, er * er + eg * eg + eb * eb)
                            }
                            if bN[g] >= 2 {
                                let er = bC[3 * g] - pr, eg = bC[3 * g + 1] - pg, eb = bC[3 * g + 2] - pb
                                dB = min(dB, er * er + eg * eg + eb * eb)
                            }
                        }
                    }
                    // 附近没有背景样本（主体占满）或没有主体样本：不判断。明显更像主体（距离不到背景的 1/4）才算回去
                    guard dF.isFinite, dB.isFinite else { continue }
                    if dF * 4 + 0.0004 < dB { G[j] = 1 }
                }
            }
        }
        // 只要和主体连着的（一块一块孤立长出来的多半是背景里碰巧同色的东西）
        var seedMask = grown
        for j in 0..<hn where c[j] > 0 { seedMask[j] = 1 }
        let connected = keepConnectedAll(seedMask, from: c, width: hw, height: hh)
        for j in 0..<hn where grown[j] > 0 && connected[j] > 0 { out[j] = 1 }
        return out
    }

    /// 物体分割的标签图（0 = 背景，1…N = 各个物体，任意分辨率）里对焦点所在的那个物体：同样大小的 0/1 遮罩。
    /// 对焦点落在背景上时，在附近（长边的 2%）找最近的物体；找不到返回 nil
    public static func instanceAt(_ labels: FloatMap, point: (Float, Float)) -> FloatMap? {
        guard let label = instanceLabel(labels, point: point) else { return nil }
        return FloatMap(width: labels.width, height: labels.height,
                        values: labels.values.map { Int($0.rounded()) == label ? 1 : 0 })
    }

    /// 标签图里对焦点所在的那个编号（规则同 instanceAt：点在背景上时在附近找最近的）；找不到返回 nil
    public static func instanceLabel(_ labels: FloatMap, point: (Float, Float)) -> Int? {
        let w = labels.width, h = labels.height
        guard w > 0, h > 0 else { return nil }
        let cx = min(w - 1, max(0, Int(point.0 * Float(w)))), cy = min(h - 1, max(0, Int(point.1 * Float(h))))
        var label = Int(labels[cx, cy].rounded())
        if label <= 0 {
            let r = max(1, max(w, h) / 50)
            var best = Int.max
            for y in max(0, cy - r)...min(h - 1, cy + r) {
                for x in max(0, cx - r)...min(w - 1, cx + r) {
                    let l = Int(labels[x, y].rounded())
                    let d2 = (x - cx) * (x - cx) + (y - cy) * (y - cy)
                    if l > 0 && d2 < best { best = d2; label = l }
                }
            }
        }
        return label > 0 ? label : nil
    }

    /// 物体遮罩（和深度图一样大）的深度是不是和对焦面对得上：遮罩里 |相对距离| < band 的像素占多少
    public static func depthAgreement(_ mask: [Float], depth: [Float], focusDisparity df: Float, norm: Float,
                                      band: Float) -> Float {
        var n = 0, inBand = 0
        for i in 0..<min(mask.count, depth.count) where mask[i] > 0.5 {
            n += 1
            if depth[i].isFinite && abs((depth[i] - df) / norm) < band { inBand += 1 }
        }
        return n >= 12 ? Float(inBand) / Float(n) : 0
    }

    /// 从所有种子（seeds > 0 的像素）出发，在 mask > 0 的区域里 4 连通扩散
    static func keepConnectedAll(_ mask: [Float], from seeds: [Float], width w: Int, height h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        var stack: [Int] = []
        for i in 0..<(w * h) where seeds[i] > 0 && mask[i] > 0 { out[i] = 1; stack.append(i) }
        while let i = stack.popLast() {
            let x = i % w, y = i / w
            if x > 0, mask[i - 1] > 0, out[i - 1] == 0 { out[i - 1] = 1; stack.append(i - 1) }
            if x < w - 1, mask[i + 1] > 0, out[i + 1] == 0 { out[i + 1] = 1; stack.append(i + 1) }
            if y > 0, mask[i - w] > 0, out[i - w] == 0 { out[i - w] = 1; stack.append(i - w) }
            if y < h - 1, mask[i + w] > 0, out[i + w] == 0 { out[i + w] = 1; stack.append(i + w) }
        }
        return out
    }

    /// 方形窗口最大值（可分离）
    /// 0/1 图的方形窗口膨胀（窗口里有 > 0 的像素就是 1），和 maxFilter 对 0/1 图的结果一样。
    /// 按行、按列各数一遍窗口里有几个（滑动计数），每个像素的开销和半径无关
    static func dilateBinary(_ src: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        let n = w * h
        guard n > 0 else { return [] }
        var tmp = [Int32](repeating: 0, count: n)
        var out = [Float](repeating: 0, count: n)
        src.withUnsafeBufferPointer { sp in
        tmp.withUnsafeMutableBufferPointer { tp in
            let S = sp.baseAddress!, T = tp.baseAddress!
            parallelFor(h) { y in
                let row = S + y * w, dst = T + y * w
                var acc: Int32 = 0
                for x in 0...min(r, w - 1) where row[x] > 0 { acc += 1 }
                for x in 0..<w {
                    dst[x] = acc > 0 ? 1 : 0
                    let add = x + r + 1, sub = x - r
                    if add < w && row[add] > 0 { acc += 1 }
                    if sub >= 0 && row[sub] > 0 { acc -= 1 }
                }
            }
        }}
        tmp.withUnsafeBufferPointer { tp in
        out.withUnsafeMutableBufferPointer { op in
            let T = tp.baseAddress!, O = op.baseAddress!
            // 按列分块，每块维护一行「列计数」逐行往下滑（按行连续访问内存）
            let bands = max(1, min(8, w / 32))
            DispatchQueue.concurrentPerform(iterations: bands) { band in
                let x0 = band * w / bands, x1 = (band + 1) * w / bands
                let bw = x1 - x0
                guard bw > 0 else { return }
                var col = [Int32](repeating: 0, count: bw)
                col.withUnsafeMutableBufferPointer { cp in
                    let C = cp.baseAddress!
                    for y in 0...min(r, h - 1) {
                        let row = T + y * w + x0
                        for x in 0..<bw { C[x] += row[x] }
                    }
                    for y in 0..<h {
                        let dst = O + y * w + x0
                        for x in 0..<bw { dst[x] = C[x] > 0 ? 1 : 0 }
                        let add = y + r + 1, sub = y - r
                        if add < h { let row = T + add * w + x0; for x in 0..<bw { C[x] += row[x] } }
                        if sub >= 0 { let row = T + sub * w + x0; for x in 0..<bw { C[x] -= row[x] } }
                    }
                }
            }
        }}
        return out
    }

    static func maxFilter(_ src: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        let neg = src.map { -$0 }
        return minFilter(neg, width: w, height: h, radius: r).map { -$0 }
    }

    /// 人像遮罩里加上眼镜带新算进人的像素（accessories 的结果，任意分辨率）：两者取大，返回 person 的大小
    public static func withAccessories(_ person: FloatMap, adding added: FloatMap) -> FloatMap {
        let a = added.width == person.width && added.height == person.height
            ? added.values : added.resized(width: person.width, height: person.height).values
        var v = person.values
        for i in 0..<v.count { v[i] = max(v[i], a[i]) }
        return FloatMap(width: person.width, height: person.height, values: v)
    }

    /// 眼镜带（FaceBand）里新算进人的像素：伸出脸外的镜片、镜框（深度图分辨率，0/1）；没有返回 nil。
    ///
    /// 侧脸时远处那片镜片 LiDAR 测不到（透明），Vision 也只给了软边（0.1～0.5），深度和分割都说它是背景
    /// （调试录制 rec-20261109-152800）。可软边不只裹着眼镜：贴着头、颜色深的背景也会被裹进去
    /// （rec-20261109-160836：人身后约 2 m 的相机肩带，双摄在上面测得很准）。所以还是先看深度：
    ///  1. 候选：眼镜带里、遮罩值在 accessoryThreshold 和 0.5 之间（软边）；
    ///  2. 只收离人（遮罩 > 0.5）cap 以内的：镜片伸出脸外不会太远。cap = max(修边的带子 band，眼镜带宽 × accessoryReach)；
    ///     再往外的软边照旧交给深度（修边时归背景那边）；
    ///  3. cap 外面的软边里有成块的（腐蚀 1 像素还在、不少于 6 个像素）、深度明显在后面的（虚化 > 2 × sharpLimit）：
    ///     是贴着头的背景里的东西，不是眼镜。它伸进 cap 以内的那一截一起不收：从它出发、顺着软边里深度也在后面的像素
    ///     连过去的（离它 cap + 1 以内）。镜片外面那圈软边很窄（腐蚀 1 像素就没了），不会被当成这种东西。
    ///     分不开的情况：LiDAR 下镜片也测成后面的背景，而这东西在软边里一路连到镜片上（直接挨着），镜片也跟着不收，
    ///     按深度虚化。先深度：宁可镜框软一点，也不把后面的东西拉清晰
    /// - Parameters:
    ///   - person: 人像遮罩（软边，任意分辨率）
    ///   - faceBand: 眼镜带（任意分辨率，> 0.5 算）
    ///   - depth: 这一帧的视差（补过洞、还没修边，深度图分辨率）
    ///   - band: 修边的带子宽度（深度图像素，SegmentEdgeRepair 用的同一个）
    public static func accessories(_ person: FloatMap, faceBand: FloatMap, depth: FloatMap, lens: LensParameters,
                                   parameters p: SubjectMatteParameters, band: Int) -> FloatMap? {
        let w = depth.width, h = depth.height, n = w * h
        guard p.accessoryThreshold > 0, p.accessoryThreshold < 0.5, n > 0 else { return nil }
        let m = person.width == w && person.height == h ? person.values : person.resized(width: w, height: h).values
        let fb = faceBand.width == w && faceBand.height == h ? faceBand.values : faceBand.resized(width: w, height: h).values
        var inside = [Float](repeating: 0, count: n), soft = [Bool](repeating: false, count: n)
        var bx0 = w, bx1 = -1
        for i in 0..<n {
            if m[i] > 0.5 { inside[i] = 1 }
            if fb[i] > 0.5 {
                bx0 = min(bx0, i % w); bx1 = max(bx1, i % w)
                if m[i] > p.accessoryThreshold && m[i] <= 0.5 { soft[i] = true }
            }
        }
        guard soft.contains(true) else { return nil }
        let cap = max(1, band, Int((Float(bx1 - bx0 + 1) * p.accessoryReach).rounded()))
        let nearPerson = SubjectMatte.dilateBinary(inside, width: w, height: h, radius: cap)
        let behindBelow = lens.sharpDisparityRange(limit: 2 * p.sharpLimit).low
        var behind = [Bool](repeating: false, count: n)
        for i in 0..<n where depth.values[i].isFinite && depth.values[i] < behindBelow { behind[i] = true }
        // 3. cap 外面、深度在后面的软边，只留成块的（开运算：腐蚀 1 像素再膨胀回来）
        var farBehind = [Float](repeating: 0, count: n)
        for i in 0..<n where soft[i] && nearPerson[i] == 0 && behind[i] { farBehind[i] = 1 }
        var dropZone: [Float]?
        if farBehind.contains(1) {
            let notFar = farBehind.map { 1 - $0 }
            let eroded = SubjectMatte.dilateBinary(notFar, width: w, height: h, radius: 1).map { 1 - $0 }
            var thick = SubjectMatte.dilateBinary(eroded, width: w, height: h, radius: 1)
            for i in 0..<n { thick[i] *= farBehind[i] }
            // 不少于 6 个像素的块
            var label = [Int32](repeating: 0, count: n), next: Int32 = 0
            var objects = [Float](repeating: 0, count: n)
            for start in 0..<n where thick[start] > 0 && label[start] == 0 {
                next += 1
                var members = [start]
                label[start] = next
                var k = 0
                while k < members.count {
                    let i = members[k]; k += 1
                    let x = i % w, y = i / w
                    for (q, ok) in [(i - 1, x > 0), (i + 1, x < w - 1), (i - w, y > 0), (i + w, y < h - 1)]
                    where ok && thick[q] > 0 && label[q] == 0 {
                        label[q] = next
                        members.append(q)
                    }
                }
                if members.count >= 6 { for i in members { objects[i] = 1 } }
            }
            if objects.contains(1) {
                // 它伸进 cap 以内的那一截：从它出发，顺着「软边里、深度在后面」的像素连过去（离它 cap + 1 以内）
                let reach = SubjectMatte.dilateBinary(objects, width: w, height: h, radius: cap + 1)
                var zone = objects
                var stack: [Int] = []
                for i in 0..<n where objects[i] > 0 { stack.append(i) }
                while let i = stack.popLast() {
                    let x = i % w, y = i / w
                    for (q, ok) in [(i - 1, x > 0), (i + 1, x < w - 1), (i - w, y > 0), (i + w, y < h - 1)]
                    where ok && zone[q] == 0 && reach[q] > 0 && soft[q] && behind[q] {
                        zone[q] = 1
                        stack.append(q)
                    }
                }
                dropZone = zone
            }
        }
        var out = [Float](repeating: 0, count: n)
        var any = false
        for i in 0..<n where soft[i] && nearPerson[i] > 0 {
            if let z = dropZone, z[i] > 0 { continue }
            out[i] = 1
            any = true
        }
        return any ? FloatMap(width: w, height: h, values: out) : nil
    }

    /// 拍照时 Apple 的眼镜遮罩里的眼镜：伸出脸外的镜片、镜框（w×h，0/1，交给 withAccessories 和修边）；没有返回 nil。
    ///
    /// 有它就不用眼镜带（accessories）去猜：眼镜带只知道「眼睛那一条、离脸不远的软边」，软边里分不出是镜片还是
    /// 贴着镜片的背景里的东西。双摄测得出镜片时，整截都在离脸不远处的肩带被拉清晰（调试录制 rec-20261109-182630）；
    /// LiDAR 把镜片测成后面的墙时，肩带顺着软边连到镜片上，镜片跟着被虚化。眼镜遮罩是 Apple 拍照时专门认眼镜的，
    /// 镜片、镜框在里面，肩带不在里面。
    /// 只有眼镜是例外（深度测不准透明的镜片，这里信眼镜遮罩），别的照旧先看深度：不在眼镜遮罩里的软边交给深度和修边。
    ///  - 到 glassesThreshold 才算眼镜（去掉毛边）；
    ///  - 只要戴在人身上的：连通块要碰到离人（遮罩 > 0.5）band 以内（画面里别人的眼镜随那个人一起交给实例和深度）
    ///  - 给了 depth（深度测得出镜框：双摄）还要先看深度。眼镜遮罩自己也会漏到贴着镜框的背景上
    ///    （拍照调试包 photo-20261110-103706，2× 双摄：镜框铰链外面那块背景上遮罩值 0.25～0.9，比镜片上的还高，
    ///    阈值分不开；视差 0.02～0.13，脸 1.05）。遮罩里深度明显在后面（虚化 > 2 × sharpLimit）的像素，
    ///    顺着同样在后面的像素能连到离眼镜 band 以外的：是背景，不收。镜片中间测远了的洞被近处的镜框围着，
    ///    连不出去，照收。LiDAR 穿过镜片测到后面的墙，伸出脸外的镜片整片都连着背景，分不出来：不给 depth，只信遮罩
    /// - Parameters:
    ///   - glasses: Apple 的眼镜遮罩（任意分辨率，和照片对齐、裁好）
    ///   - person: 人像遮罩（软边，任意分辨率）
    ///   - band: 修边的带子宽度（w×h 上的像素）
    ///   - depth: 这一帧的视差（补过洞、还没修边）；nil = 不看深度
    ///   - lens: 镜头（算「深度明显在后面」的线），和 depth 一起给
    public static func glassesAccessories(_ glasses: FloatMap, person: FloatMap, width w: Int, height h: Int,
                                          parameters p: SubjectMatteParameters, band: Int,
                                          depth: FloatMap? = nil, lens: LensParameters? = nil) -> FloatMap? {
        let n = w * h
        guard p.glassesThreshold > 0, n > 0 else { return nil }
        let g = glasses.width == w && glasses.height == h ? glasses.values : glasses.resized(width: w, height: h).values
        let m = person.width == w && person.height == h ? person.values : person.resized(width: w, height: h).values
        var isGlasses = [Bool](repeating: false, count: n)
        var inside = [Float](repeating: 0, count: n)
        for i in 0..<n {
            if g[i] >= p.glassesThreshold { isGlasses[i] = true }
            if m[i] > 0.5 { inside[i] = 1 }
        }
        guard isGlasses.contains(true) else { return nil }
        let near = dilateBinary(inside, width: w, height: h, radius: max(1, band))
        var out = [Float](repeating: 0, count: n)
        var seen = [Bool](repeating: false, count: n)
        var any = false
        for start in 0..<n where isGlasses[start] && !seen[start] {
            var members = [start]
            seen[start] = true
            var k = 0, worn = false
            while k < members.count {
                let i = members[k]; k += 1
                if near[i] > 0 { worn = true }
                let x = i % w, y = i / w
                for (q, ok) in [(i - 1, x > 0), (i + 1, x < w - 1), (i - w, y > 0), (i + w, y < h - 1)]
                where ok && isGlasses[q] && !seen[q] {
                    seen[q] = true
                    members.append(q)
                }
            }
            if worn {
                for i in members { out[i] = 1 }
                any = true
            }
        }
        guard any else { return nil }
        // 先看深度（深度来源是双摄时才给 depth）：眼镜遮罩里深度在后面的像素，只有「深度看得出它和人之间隔着近处的镜框」
        // 才当成漏进遮罩的背景去掉。
        //  - 挨着人的不动：镜片本身也可能测成后面的背景（透明，侧得厉害时双摄也测不出，成片 IMG_2354），
        //    它是从脸边上伸出去的。遮罩里连成一片、深度在后面、又挨着人（遮罩 > 0.5、深度不在后面、不是眼镜的地方）的，
        //    照旧信眼镜遮罩；
        //  - 不挨着人的：顺着「深度在后面」的像素能连到离眼镜 band 以外的，是背景，不收；
        //    连不出去的（被近处的镜框围住的洞）照收
        if let depth, let lens {
            let d = depth.width == w && depth.height == h ? depth.values : depth.resized(width: w, height: h).values
            let behindBelow = lens.sharpDisparityRange(limit: 2 * p.sharpLimit).low
            var behind = [Bool](repeating: false, count: n)
            for i in 0..<n where d[i].isFinite && d[i] < behindBelow { behind[i] = true }
            // 人身上（不算眼镜）、深度不在后面的地方，外扩 1 个像素：挨着它的就是从脸边上伸出去的
            var body = [Float](repeating: 0, count: n)
            for i in 0..<n where inside[i] > 0 && !behind[i] && !isGlasses[i] { body[i] = 1 }
            let nearBody = dilateBinary(body, width: w, height: h, radius: 1)
            var protected = [Bool](repeating: false, count: n)
            var grouped = [Bool](repeating: false, count: n)
            for start in 0..<n where out[start] > 0 && behind[start] && !grouped[start] {
                var members = [start]
                grouped[start] = true
                var k = 0, touches = false
                while k < members.count {
                    let i = members[k]; k += 1
                    if nearBody[i] > 0 { touches = true }
                    let x = i % w, y = i / w
                    for (q, ok) in [(i - 1, x > 0), (i + 1, x < w - 1), (i - w, y > 0), (i + w, y < h - 1)]
                    where ok && out[q] > 0 && behind[q] && !grouped[q] {
                        grouped[q] = true
                        members.append(q)
                    }
                }
                if touches { for i in members { protected[i] = true } }
            }
            let nearGlasses = dilateBinary(out, width: w, height: h, radius: max(1, band))
            var visited = [Bool](repeating: false, count: n)
            for start in 0..<n where out[start] > 0 && behind[start] && !protected[start] && !visited[start] {
                var members = [start]
                visited[start] = true
                var k = 0, open = false
                while k < members.count {
                    let i = members[k]; k += 1
                    if nearGlasses[i] == 0 { open = true }
                    let x = i % w, y = i / w
                    for (q, ok) in [(i - 1, x > 0), (i + 1, x < w - 1), (i - w, y > 0), (i + w, y < h - 1)]
                    where ok && behind[q] && !visited[q] {
                        visited[q] = true
                        members.append(q)
                    }
                }
                if open { for i in members where !protected[i] { out[i] = 0 } }
            }
            guard out.contains(1) else { return nil }
        }
        return FloatMap(width: w, height: h, values: out)
    }

    /// 拍照时在哪一块上单独跑 AI 深度（glassesByLocalDepth 用）：眼镜周围一块，转正以后是 3:4（深度模型的输入比例）。
    /// 返回归一化的框（左上角原点，和照片同一个方向）；画面里没有眼镜返回 nil。
    ///  - 中心：伸出人像遮罩外面的那部分眼镜（要补的就是它；正侧脸时镜腿很长，按整副眼镜取中心镜片会偏到框外）；
    ///    没有伸出去的就按整副眼镜；
    ///  - 大小：转正以后的高取画面长边的 32%（镜片在模型输入里有几十个像素宽），眼镜伸出去的部分特别大时跟着放大
    /// - Parameters:
    ///   - glasses: Apple 的眼镜遮罩（和照片对齐、裁好）
    ///   - person: 人像遮罩
    ///   - imageWidth / imageHeight: 照片的像素大小（和遮罩同一个方向）
    ///   - quarterTurned: 照片转正要转 90°（竖着拿手机拍的：传感器方向是横的）
    public static func glassesDepthRegion(glasses: FloatMap, person: FloatMap, imageWidth: Int, imageHeight: Int,
                                          quarterTurned: Bool, parameters p: SubjectMatteParameters = .init())
        -> (x0: Float, y0: Float, x1: Float, y1: Float)? {
        let gw = glasses.width, gh = glasses.height
        guard gw > 0, gh > 0, imageWidth > 0, imageHeight > 0, p.glassesThreshold > 0 else { return nil }
        let m = person.width == gw && person.height == gh ? person.values : person.resized(width: gw, height: gh).values
        var strong = 0, outside = 0
        for i in 0..<(gw * gh) where glasses.values[i] >= p.glassesThreshold {
            strong += 1
            if m[i] <= 0.5 { outside += 1 }
        }
        guard strong > 0 else { return nil }
        let useOutside = outside >= max(16, strong / 50)
        var sx = 0.0, sy = 0.0, count = 0.0
        var bx0 = gw, bx1 = -1, by0 = gh, by1 = -1
        for y in 0..<gh {
            for x in 0..<gw {
                let i = y * gw + x
                guard glasses.values[i] >= p.glassesThreshold, !useOutside || m[i] <= 0.5 else { continue }
                sx += Double(x) + 0.5; sy += Double(y) + 0.5; count += 1
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
            }
        }
        let W = Float(imageWidth), H = Float(imageHeight)
        let cx = Float(sx / count) / Float(gw) * W, cy = Float(sy / count) / Float(gh) * H
        let extent = max(Float(bx1 - bx0 + 1) / Float(gw) * W, Float(by1 - by0 + 1) / Float(gh) * H)
        let long = max(W, H)
        let uprightHeight = min(max(0.32 * long, 1.6 * extent), min(W, H) / 0.75, long)
        let cw = min(quarterTurned ? uprightHeight : 0.75 * uprightHeight, W)
        let ch = min(quarterTurned ? 0.75 * uprightHeight : uprightHeight, H)
        let x0 = min(max(cx - cw / 2, 0), W - cw), y0 = min(max(cy - ch / 2, 0), H - ch)
        return (x0 / W, y0 / H, (x0 + cw) / W, (y0 + ch) / H)
    }

    /// 眼镜遮罩没收全的镜片（w×h，0/1）；没有返回 nil。只加不减：和 glassesAccessories 的结果取并集用。
    ///
    /// Apple 的眼镜遮罩在镜片上的值不稳：远侧伸出脸外的那片镜片上低到 0.06（拍照调试包 photo-20261110-170521，1× LiDAR，
    /// 镜片大半被虚化），正侧脸的镜片中间也有一块低于 glassesThreshold（photo-20261110-133043，镜片中间糊了一块）。
    /// 把阈值降下去，镜框四周的毛边和贴着镜片的背景会一起进来。
    /// AI 单目深度把眼镜看成脸的一部分：在眼镜那一块单独跑一次，镜片是完整的一片、和脸一样近，背景是远的。所以：
    ///  1. 这一块里，人身上（遮罩 > 0.95）和背景（遮罩 < 0.02）的 AI 深度各取中位数，中间按比例算「离人多近」；
    ///     人不比背景近（模型没分出来）就不用它；
    ///  2. 候选：离人够近（> localDepthNear）、人像归属不够可靠（< 0.95）、离眼镜不远的地方；
    ///     0.5～0.95 的镜片也可能拿到错误远深度，需要整片加入 untrusted 修复，不能因为已经算人而跳过。
    ///  3. 人的轮廓外面一圈也会被 AI 深度算近（它的边缘比人像遮罩软）：开运算去掉这种细边，只留成块的；
    ///  4. 只要挨着眼镜（眼镜遮罩 ≥ glassesThreshold）的块：是镜片没收全的那部分。
    /// - Parameters:
    ///   - local: 眼镜那一块的 AI 深度
    ///   - glasses: Apple 的眼镜遮罩（任意分辨率，和照片对齐、裁好）
    ///   - person: 人像遮罩（软边，任意分辨率）
    public static func glassesByLocalDepth(_ local: LocalDepth, glasses: FloatMap, person: FloatMap,
                                           width w: Int, height h: Int,
                                           parameters p: SubjectMatteParameters) -> FloatMap? {
        let n = w * h
        guard n > 0, p.localDepthNear > 0, p.glassesThreshold > 0,
              local.x1 > local.x0, local.y1 > local.y0, local.map.width > 1, local.map.height > 1 else { return nil }
        let g = glasses.width == w && glasses.height == h ? glasses.values : glasses.resized(width: w, height: h).values
        let m = person.width == w && person.height == h ? person.values : person.resized(width: w, height: h).values
        // 这一块在 w×h 上占的像素（像素中心落在里面的）
        let bx0 = max(0, Int((local.x0 * Float(w)).rounded(.up))), bx1 = min(w, Int((local.x1 * Float(w)).rounded(.down)))
        let by0 = max(0, Int((local.y0 * Float(h)).rounded(.up))), by1 = min(h, Int((local.y1 * Float(h)).rounded(.down)))
        guard bx1 - bx0 >= 8, by1 - by0 >= 8 else { return nil }
        var a = [Float](repeating: .nan, count: n)
        let sx = Float(local.map.width) / ((local.x1 - local.x0) * Float(w))
        let sy = Float(local.map.height) / ((local.y1 - local.y0) * Float(h))
        for y in by0..<by1 {
            let fy = (Float(y) + 0.5 - local.y0 * Float(h)) * sy
            for x in bx0..<bx1 {
                a[y * w + x] = local.map.sampleBilinear(x: (Float(x) + 0.5 - local.x0 * Float(w)) * sx, y: fy)
            }
        }
        // 1. 人和背景各自的深度：离人像遮罩的边远一点的地方才取（边上两边都不准）
        var solid = [Float](repeating: 0, count: n), clear = [Float](repeating: 0, count: n)
        var isGlasses = [Float](repeating: 0, count: n)
        var gx0 = w, gx1 = -1, gy0 = h, gy1 = -1
        for i in 0..<n {
            if g[i] >= p.glassesThreshold {
                isGlasses[i] = 1
                gx0 = min(gx0, i % w); gx1 = max(gx1, i % w); gy0 = min(gy0, i / w); gy1 = max(gy1, i / w)
            }
            guard a[i].isFinite else { continue }
            if m[i] > 0.95 { solid[i] = 1 } else if m[i] < 0.02 && g[i] < 0.02 { clear[i] = 1 }
        }
        guard gx1 >= gx0 else { return nil }
        let margin = max(2, max(w, h) / 200)
        let notSolid = solid.map { 1 - $0 }, notClear = clear.map { 1 - $0 }
        let solidCore = dilateBinary(notSolid, width: w, height: h, radius: margin)
        let clearCore = dilateBinary(notClear, width: w, height: h, radius: margin)
        var onPerson: [Float] = [], onBackground: [Float] = []
        for i in 0..<n where a[i].isFinite {
            if solidCore[i] == 0 { onPerson.append(a[i]) } else if clearCore[i] == 0 { onBackground.append(a[i]) }
        }
        guard onPerson.count >= 32, onBackground.count >= 32 else { return nil }
        onPerson.sort(); onBackground.sort()
        let dPerson = onPerson[onPerson.count / 2], dBackground = onBackground[onBackground.count / 2]
        var lo = Float.infinity, hi = -Float.infinity
        for v in a where v.isFinite { lo = min(lo, v); hi = max(hi, v) }
        // 人要明显比背景近，否则这块深度没分出人来
        guard dPerson - dBackground > 0.15 * max(hi - lo, 1e-6) else { return nil }
        let nearAbove = dBackground + p.localDepthNear * (dPerson - dBackground)
        // 2. 候选：只看眼镜周围（眼镜的外接框往外放它自己长边的一半）
        let reach = max(4, max(gx1 - gx0, gy1 - gy0) / 2)
        let rx0 = max(bx0, gx0 - reach), rx1 = min(bx1 - 1, gx1 + reach)
        let ry0 = max(by0, gy0 - reach), ry1 = min(by1 - 1, gy1 + reach)
        guard rx1 >= rx0, ry1 >= ry0 else { return nil }
        var candidate = [Float](repeating: 0, count: n)
        var any = false
        for y in ry0...ry1 {
            for x in rx0...rx1 {
                let i = y * w + x
                if a[i] > nearAbove && m[i] < 0.95 { candidate[i] = 1; any = true }
            }
        }
        guard any else { return nil }
        // 3. 开运算：去掉人轮廓外面那圈细边
        let r = max(1, max(w, h) / 400)
        let eroded = dilateBinary(candidate.map { 1 - $0 }, width: w, height: h, radius: r).map { 1 - $0 }
        var opened = dilateBinary(eroded, width: w, height: h, radius: r)
        for i in 0..<n { opened[i] *= candidate[i] }
        // 4. 只留挨着眼镜的块
        let nearGlasses = dilateBinary(isGlasses, width: w, height: h, radius: 1)
        var out = [Float](repeating: 0, count: n)
        var seen = [Bool](repeating: false, count: n)
        any = false
        for start in 0..<n where opened[start] > 0 && !seen[start] {
            var members = [start]
            seen[start] = true
            var k = 0, touches = false
            while k < members.count {
                let i = members[k]; k += 1
                if nearGlasses[i] > 0 { touches = true }
                let x = i % w, y = i / w
                for (q, ok) in [(i - 1, x > 0), (i + 1, x < w - 1), (i - w, y > 0), (i + w, y < h - 1)]
                where ok && opened[q] > 0 && !seen[q] {
                    seen[q] = true
                    members.append(q)
                }
            }
            if touches {
                for i in members { out[i] = 1 }
                any = true
            }
        }
        return any ? FloatMap(width: w, height: h, values: out) : nil
    }

    /// 颜色说了不算的地方（w×h，0/1）：对焦的人（subject）旁边、人像遮罩（people，所有人）外面 colorMargin 以外的一圈。
    /// 一圈多宽：颜色能把主体带出去多远就多宽，即颜色补边的 D 加上彩色引导滤波的半径（都按深度图像素算）。
    /// 更远的地方颜色本来就够不着，不用管。
    ///  - keep：这些地方不限制（遮罩画面变了、不再可信的地方）。1 = 不限制
    /// 一个都没有返回 nil
    public static func colorBlock(people: FloatMap, subject: FloatMap, width w: Int, height h: Int,
                                  parameters p: SubjectMatteParameters, keep: [Float]? = nil) -> FloatMap? {
        let n = w * h
        guard n > 0 else { return nil }
        let long = Float(max(w, h))
        let pm = people.width == w && people.height == h ? people.values : people.resized(width: w, height: h).values
        let sm = subject.width == w && subject.height == h ? subject.values : subject.resized(width: w, height: h).values
        let isPerson = pm.map { $0 > 0.5 ? Float(1) : 0 }
        let isSubject = sm.map { $0 > 0.5 ? Float(1) : 0 }
        guard isSubject.contains(1) else { return nil }
        let margin = max(0, Int((long * p.colorMargin).rounded()))
        let reach = max(3, Int(long * p.colorGrowth)) + Int((long * p.radiusFraction).rounded(.up)) + 2
        let allowed = margin > 0 ? dilateBinary(isPerson, width: w, height: h, radius: margin) : isPerson
        let near = dilateBinary(isSubject, width: w, height: h, radius: reach)
        var out = [Float](repeating: 0, count: n)
        var any = false
        for i in 0..<n where near[i] > 0 && allowed[i] == 0 && (keep == nil || keep![i] < 0.5) {
            out[i] = 1
            any = true
        }
        return any ? FloatMap(width: w, height: h, values: out) : nil
    }

    /// 人像遮罩里和对焦点连着的那个人（缩放到 w×h）。对焦点不在人身上（附近没有遮罩值 > 0.5 的像素）返回 nil
    static func personRegion(_ mask: FloatMap, width w: Int, height h: Int, focusPoint: (Float, Float)?) -> [Float]? {
        guard let fp = focusPoint else { return nil }
        let m = mask.resized(width: w, height: h).values
        // 对焦点本身要在人身上（允许偏一点：点在眼镜、头发边上）
        let cx = min(w - 1, max(0, Int(fp.0 * Float(w)))), cy = min(h - 1, max(0, Int(fp.1 * Float(h))))
        let r = max(1, max(w, h) / 100)
        var onPerson = false
        for y in max(0, cy - r)...min(h - 1, cy + r) {
            for x in max(0, cx - r)...min(w - 1, cx + r) where m[y * w + x] > 0.5 { onPerson = true }
        }
        guard onPerson else { return nil }
        var binary = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) where m[i] > 0.5 { binary[i] = 1 }
        let connected = keepConnected(binary, width: w, height: h, near: fp, searchFraction: 0.02)
        // 只保留这个人（连通区域附近）的软边遮罩
        let near = BoxFilter.mean(connected, width: w, height: h, radius: max(1, max(w, h) / 120))
        var out = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) where near[i] > 0 { out[i] = m[i] }
        return out
    }

    /// 只保留和对焦点连通的核心区域（4 连通）。对焦点本身不在核心里时，在附近找最近的核心像素当种子；
    /// 找不到就不做连通限制
    static func keepConnected(_ core: [Float], width w: Int, height h: Int,
                              near fp: (Float, Float), searchFraction: Float) -> [Float] {
        connectedComponent(core, width: w, height: h, near: fp, searchFraction: searchFraction) ?? core
    }

    /// 和对焦点连通的那块（4 连通）；对焦点附近找不到核心像素时返回 nil
    static func connectedComponent(_ core: [Float], width w: Int, height h: Int,
                                   near fp: (Float, Float), searchFraction: Float) -> [Float]? {
        let cx = min(w - 1, max(0, Int(fp.0 * Float(w)))), cy = min(h - 1, max(0, Int(fp.1 * Float(h))))
        let R = max(1, Int(Float(max(w, h)) * searchFraction))
        var seed = -1
        var best = Int.max
        for y in max(0, cy - R)...min(h - 1, cy + R) {
            for x in max(0, cx - R)...min(w - 1, cx + R) where core[y * w + x] > 0 {
                let dd = (x - cx) * (x - cx) + (y - cy) * (y - cy)
                if dd < best { best = dd; seed = y * w + x }
            }
        }
        guard seed >= 0 else { return nil }
        var out = [Float](repeating: 0, count: w * h)
        var stack = [seed]
        out[seed] = 1
        while let i = stack.popLast() {
            let x = i % w, y = i / w
            if x > 0, core[i - 1] > 0, out[i - 1] == 0 { out[i - 1] = 1; stack.append(i - 1) }
            if x < w - 1, core[i + 1] > 0, out[i + 1] == 0 { out[i + 1] = 1; stack.append(i + 1) }
            if y > 0, core[i - w] > 0, out[i - w] == 0 { out[i - w] = 1; stack.append(i - w) }
            if y < h - 1, core[i + w] > 0, out[i + w] == 0 { out[i + w] = 1; stack.append(i + w) }
        }
        return out
    }

    /// 方形窗口最小值（可分离），用来找「附近最远的视差」
    static func minFilter(_ src: [Float], width w: Int, height h: Int, radius r: Int) -> [Float] {
        var tmp = [Float](repeating: 0, count: w * h)
        var out = [Float](repeating: 0, count: w * h)
        src.withUnsafeBufferPointer { sp in
        tmp.withUnsafeMutableBufferPointer { tp in
            let S = sp.baseAddress!, T = tp.baseAddress!
            parallelFor(h) { y in
                let row = y * w
                for x in 0..<w {
                    var m = Float.infinity
                    for xx in max(0, x - r)...min(w - 1, x + r) { m = min(m, S[row + xx]) }
                    T[row + x] = m
                }
            }
        }}
        tmp.withUnsafeBufferPointer { tp in
        out.withUnsafeMutableBufferPointer { op in
            let T = tp.baseAddress!, O = op.baseAddress!
            // 按行处理（内层沿 x 连续访问内存）
            parallelFor(h) { y in
                let dst = O + y * w
                for x in 0..<w { dst[x] = Float.infinity }
                for yy in max(0, y - r)...min(h - 1, y + r) {
                    let src = T + yy * w
                    for x in 0..<w { dst[x] = min(dst[x], src[x]) }
                }
            }
        }}
        return out
    }

    @inline(__always) static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }
}
