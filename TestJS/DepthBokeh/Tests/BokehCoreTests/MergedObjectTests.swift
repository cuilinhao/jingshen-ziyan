import XCTest
@testable import BokehCore

/// 4× 长焦、没经过系统滤波的深度：Vision 把点中的盒子和它后面的人（袖子、蓝衣服、放在鼠标上的手）编成了一个物体，
/// 人像实例又把大半个画面编成了「一个人」（调试录制 rec-20261111-095838，录屏 shuye / hezihou-ren）。
/// 深度本身是对的：盒子 0.345，手 0.26，袖子 0.23，衣服 0.20，旁边的椅子 0.20。
final class MergedObjectTests: XCTestCase {
    static let w = 80, h = 60
    static let focus: Float = 0.345

    /// 盒子（x 40..<60）+ 左边挨着的袖子和衣服（x 12..<40，深度和旁边的背景一样）+ 隔着袖子的手（深度在 ±25% 里）
    static func scene() -> (object: FloatMap, depth: FloatMap) {
        var d = [Float](repeating: 0.20, count: w * h)        // 背景（椅子）
        var obj = [Float](repeating: 0, count: w * h)
        for y in 15..<45 { for x in 40..<60 { obj[y * w + x] = 1; d[y * w + x] = focus } }
        for y in 25..<50 { for x in 12..<40 { obj[y * w + x] = 1; d[y * w + x] = x < 26 ? 0.20 : 0.23 } }
        for y in 50..<57 { for x in 14..<24 { obj[y * w + x] = 1; d[y * w + x] = 0.265 } }   // 手
        return (FloatMap(width: w, height: h, values: obj), FloatMap(width: w, height: h, values: d))
    }

    /// 自己测到的深度说它在后面：整块去掉，包括深度碰巧落在 ±25% 里、但和盒子不连着的手
    func testMeasuredNeighbourBehindIsDropped() {
        let s = Self.scene()
        let all = [Float](repeating: 1, count: Self.w * Self.h)
        let out = LiveFrameAnalyzer.refineObject(s.object, depth: s.depth, focusDisparity: Self.focus, norm: Self.focus,
                                                 band: 0.25, reach: 2, measured: all, focusPoint: (0.62, 0.5))
        XCTAssertEqual(out[50, 30], 1, "盒子")
        XCTAssertEqual(out[30, 35], 0, "袖子")
        XCTAssertEqual(out[18, 35], 0, "衣服（和旁边背景一样远）")
        XCTAssertEqual(out[18, 53], 0, "手（±25% 以内，但隔着袖子）")
        // 不知道深度是不是自己测到的（系统滤波过的深度）：和以前一样，和背景一样远的那块算渗进来的
        let old = LiveFrameAnalyzer.refineObject(s.object, depth: s.depth, focusDisparity: Self.focus, norm: Self.focus,
                                                 band: 0.25, reach: 2)
        XCTAssertEqual(old[18, 35], 1)
        XCTAssertEqual(old[18, 53], 1)
    }

    /// 那一块的深度是补洞补出来的（没测到）：照旧按「从背景渗进来」处理，盒子顶面这种还是补得回来
    func testFilledTopFaceIsStillKept() {
        let w = Self.w, h = Self.h
        var d = [Float](repeating: 0.05, count: w * h)
        var obj = [Float](repeating: 0, count: w * h)
        var measured = [Float](repeating: 1, count: w * h)
        for y in 20..<50 { for x in 30..<60 { obj[y * w + x] = 1; d[y * w + x] = Self.focus } }
        // 顶面 10 行：没测到，补洞补成了后面的墙
        for y in 10..<20 { for x in 30..<60 { obj[y * w + x] = 1; d[y * w + x] = 0.05; measured[y * w + x] = 0 } }
        let out = LiveFrameAnalyzer.refineObject(FloatMap(width: w, height: h, values: obj),
                                                 depth: FloatMap(width: w, height: h, values: d),
                                                 focusDisparity: Self.focus, norm: Self.focus, band: 0.25, reach: 2,
                                                 measured: measured, focusPoint: (0.55, 0.6))
        XCTAssertEqual(out[45, 14], 1, "顶面")
        XCTAssertEqual(out[45, 35], 1)
    }

    /// 盒子只占物体的一半多一点：以前整个物体的一致率不到 60%，物体不用；现在先去掉后面那块再算
    func testAgreementIgnoresTheOtherThing() {
        let s = Self.scene()
        var matte = SubjectMatteParameters()
        matte.objectDepthAgreement = 0.6
        let before = LiveFrameAnalyzer.acceptedObject(s.object, depth: s.depth, focusDisparity: Self.focus,
                                                      norm: Self.focus, matte: matte, reach: 2)
        XCTAssertNil(before)
        let all = [Float](repeating: 1, count: Self.w * Self.h)
        let after = LiveFrameAnalyzer.acceptedObject(s.object, depth: s.depth, focusDisparity: Self.focus,
                                                     norm: Self.focus, matte: matte, reach: 2, measured: all,
                                                     focusPoint: (0.62, 0.5))
        let m = try? XCTUnwrap(after)
        XCTAssertEqual(m?[50, 30], 1)
        XCTAssertEqual(m?[30, 35], 0)
    }

    /// 人像实例对不上人像遮罩的不用：盖住大半个画面的、大半落在人像遮罩外面的
    func testImplausibleInstancesAreDropped() {
        let w = Self.w, h = Self.h
        var people = FloatMap(width: w, height: h)
        for y in 40..<55 { for x in 5..<20 { people[x, y] = 0.8 } }                 // 人像遮罩：只有一只手
        var huge = FloatMap(width: w, height: h, repeating: 1)                       // 「1 号」：除了盒子以外的整个画面
        for y in 15..<45 { for x in 40..<60 { huge[x, y] = 0 } }
        var hand = FloatMap(width: w, height: h)
        for y in 41..<54 { for x in 6..<19 { hand[x, y] = 1 } }
        var elsewhere = FloatMap(width: w, height: h)                                // 不大，但不在人像遮罩里
        for y in 5..<15 { for x in 60..<75 { elsewhere[x, y] = 1 } }
        let kept = LiveFrameAnalyzer.plausibleInstances([(1, huge), (2, hand), (3, elsewhere)], people: people)
        XCTAssertEqual(kept.map { $0.label }, [2])
        // 没有人像遮罩：只查面积
        XCTAssertEqual(LiveFrameAnalyzer.plausibleInstances([(1, huge), (2, hand), (3, elsewhere)], people: nil)
            .map { $0.label }, [2, 3])
    }

    /// 4× 长焦未滤波拍照（raw disparity 有 ≥ 5% 无效洞）：stillPlan 应传 measuredMask，
    /// 把并进盒子物体里的实测远景邻居（袖子/衣服/手）剥掉，而没有洞的滤波深度保持原逻辑
    func testStillPlanUnfilteredDisparityDropsMergedNeighbour() throws {
        let s = Self.scene()
        let w = Self.w, h = Self.h
        // 顶部留 ~10% NaN 洞，模拟 4× 未滤波双摄原始视差图（盒子/袖子/衣服/手区域均有实测深度）
        var raw = s.depth.values
        for y in 0..<6 { for x in 0..<w { raw[y * w + x] = .nan } }
        let rawMap = FloatMap(width: w, height: h, values: raw)
        let img = PlanarImage(width: w, height: h)
        var settings = LiveFrameAnalyzer.Settings()
        settings.matte.objectDepthAgreement = 0.6

        let planUnfiltered = LiveFrameAnalyzer.stillPlan(
            disparity: rawMap, relativeDepth: true, colors: img, fNumber: 2.8,
            focusPoint: (0.62, 0.5), personMask: nil, outputLongSide: 480,
            settings: settings, objectLabels: s.object, focalLength35mm: 100)
        let personSeed = try XCTUnwrap(planUnfiltered.seeds?.person)
        XCTAssertGreaterThan(personSeed[50, 30], 0.5, "对焦盒子应被物体遮罩保住")
        XCTAssertEqual(personSeed[30, 35], 0, "实测在后面的袖子应被剥离")
        XCTAssertEqual(personSeed[18, 53], 0, "隔着袖子的手应被剥离")

        // 无洞（系统滤波深度）：不启用 measuredMask，物体整体一致率不足 60% 被拒（保持原行为）
        let planFiltered = LiveFrameAnalyzer.stillPlan(
            disparity: s.depth, relativeDepth: true, colors: img, fNumber: 2.8,
            focusPoint: (0.62, 0.5), personMask: nil, outputLongSide: 480,
            settings: settings, objectLabels: s.object, focalLength35mm: 100)
        XCTAssertNil(planFiltered.seeds?.person)
    }

    /// 单目 AI 深度不随变焦倍率放缩焦距（保持 nil / 1× 标定），硬件深度按 1× = 24mm 换算
    func testEffectiveFocalLengthForMonocularDepth() {
        XCTAssertNil(LensParameters.effectiveFocalLength35mm(zoom: 0.5, isMonocular: true))
        XCTAssertNil(LensParameters.effectiveFocalLength35mm(zoom: 2.0, isMonocular: true))
        XCTAssertEqual(LensParameters.effectiveFocalLength35mm(zoom: 1.0, isMonocular: false), 24)
        XCTAssertEqual(LensParameters.effectiveFocalLength35mm(zoom: 4.0, isMonocular: false), 96)
    }

    /// LivePreviewPipeline.Frame 正确透传 personInstanceColors 与 personInstanceRevision，
    /// 使旧一帧的人像实例标签随画面整体平移对齐到当前帧（避免漏掉贴着对焦者的旁人边缘）
    func testLivePreviewPipelineForwardsPersonInstanceColors() {
        let w = 80, h = 60
        let makeImg = { (dx: Int) -> PlanarImage in
            var r = [Float](repeating: 0.15, count: w * h)
            var g = [Float](repeating: 0.15, count: w * h)
            var b = [Float](repeating: 0.15, count: w * h)
            for y in 10..<50 {
                for x in 0..<w {
                    let sx = x - dx
                    if sx >= 18 && sx < 36 { r[y * w + x] = 0.85; g[y * w + x] = 0.25 }
                    if sx >= 36 && sx < 52 { b[y * w + x] = 0.85; g[y * w + x] = 0.70 }
                }
            }
            return PlanarImage(width: w, height: h, r: r, g: g, b: b)
        }
        let prevImg = makeImg(0)
        let curImg = makeImg(-2) // 画面整体左移 2 像素（在 shiftRadius = 3 范围内）
        var d = [Float](repeating: 0.1, count: w * h)
        var person = [Float](repeating: 0, count: w * h)
        var inst = [Float](repeating: 0, count: w * h)
        for y in 10..<50 {
            // 当前帧：1 号 [16, 34)（对焦），2 号 [34, 50)（紧挨着但在后面）
            for x in 16..<34 { d[y * w + x] = 0.60; person[y * w + x] = 1 }
            for x in 34..<50 { d[y * w + x] = 0.25; person[y * w + x] = 1 }
            // 上一帧人像实例：1 号 [18, 36)，2 号 [36, 52)
            for x in 18..<36 { inst[y * w + x] = 1 }
            for x in 36..<52 { inst[y * w + x] = 2 }
        }
        let dMap = FloatMap(width: w, height: h, values: d)
        let pMap = FloatMap(width: w, height: h, values: person)
        let iMap = FloatMap(width: w, height: h, values: inst)

        // 不传 personInstanceColors：2 号停在 [36, 52)，x = 35 漏在 1 号里
        let withoutColors = LivePreviewPipeline()
        _ = withoutColors.process(LivePreviewPipeline.Frame(
            image: curImg, disparity: dMap, relativeDepth: false, crop: 1, fNumber: 1.4,
            focusPoint: (0.30, 0.5), focusTapped: true, time: 0, personMask: pMap, personMaskColors: curImg,
            personInstances: iMap, focalLength35mm: 24))
        XCTAssertGreaterThan(withoutColors.lastPlan?.seeds?.person?[35, 30] ?? 0, 0.5)

        // 传入 personInstanceColors + revision：2 号左移 2 像素到 [34, 50)，x = 35 被正确剔除
        let withColors = LivePreviewPipeline()
        _ = withColors.process(LivePreviewPipeline.Frame(
            image: curImg, disparity: dMap, relativeDepth: false, crop: 1, fNumber: 1.4,
            focusPoint: (0.30, 0.5), focusTapped: true, time: 0, personMask: pMap, personMaskColors: curImg,
            personInstances: iMap, personInstanceColors: prevImg, personInstanceRevision: 1, focalLength35mm: 24))
        XCTAssertEqual(withColors.lastPlan?.seeds?.person?[35, 30] ?? 1, 0, accuracy: 0.05)
    }

    /// 主体归属与收小光圈解耦：把光圈收到 ƒ8 / ƒ16 时，人像遮罩里的远景空隙与身后旁人的归属判定仍与 ƒ2.8 一致
    func testIdentityLensKeepsSubjectMembershipStableAtSmallAperture() {
        let w = 80, h = 60
        var d = [Float](repeating: 0.20, count: w * h)
        var person = [Float](repeating: 0, count: w * h)
        // 人物主体（对焦面 0.80），中间包着一块下巴/叉腰空隙（背景深度 0.20，大小 10×10）
        for y in 8..<52 {
            for x in 15..<65 {
                person[y * w + x] = 1
                d[y * w + x] = 0.80
            }
        }
        for y in 25..<35 {
            for x in 35..<45 {
                d[y * w + x] = 0.20
            }
        }
        let img = PlanarImage(width: w, height: h)
        let dMap = FloatMap(width: w, height: h, values: d)
        let pMap = FloatMap(width: w, height: h, values: person)
        let planF28 = LiveFrameAnalyzer.stillPlan(
            disparity: dMap, relativeDepth: false, colors: img, fNumber: 2.8,
            focusPoint: (0.30, 0.5), personMask: pMap, outputLongSide: 480,
            settings: LiveFrameAnalyzer.Settings(), focalLength35mm: 24)
        let planF16 = LiveFrameAnalyzer.stillPlan(
            disparity: dMap, relativeDepth: false, colors: img, fNumber: 16.0,
            focusPoint: (0.30, 0.5), personMask: pMap, outputLongSide: 480,
            settings: LiveFrameAnalyzer.Settings(), focalLength35mm: 24)
        XCTAssertEqual(planF28.seeds?.person?[40, 30] ?? 1, 0, accuracy: 1e-4, "ƒ2.8 应挖掉空隙")
        XCTAssertEqual(planF16.seeds?.person?[40, 30] ?? 1, 0, accuracy: 1e-4, "ƒ16 不应因光圈收小把背景空隙重新吃进主体")
    }
}
