import XCTest
@testable import BokehCore

final class HairMatteTests: XCTestCase {

    /// 三分图构建：Vision 头部内部进入明确前景（1.0），MODNet 额外覆盖到的伸出辫子进入未知带（0.5）交给 ViTMatte 精细判定
    /// （避免 MODNet 误检的大块暗墙/物体被强行锁成明确前景），远处背景保持 0。
    func testTrimapBuilderUnionsCoarseAndPerson() {
        let w = 160, h = 120
        var person = FloatMap(width: w, height: h)
        var coarse = FloatMap(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                // Vision 只盖住头部圆 (80, 60, r=24)
                let dx = x - 80, dy = y - 60
                if dx * dx + dy * dy <= 24 * 24 {
                    person[x, y] = 1
                    coarse[x, y] = 1
                }
                // MODNet 额外盖住向左伸出的辫子 (28..56, 52..68)
                if x >= 28 && x <= 56 && y >= 52 && y <= 68 {
                    coarse[x, y] = 0.98
                }
            }
        }
        let tri = HairMatte.buildTrimap(coarseMatte: coarse, personMask: person)
        XCTAssertEqual(tri[80, 60], 1.0, "Vision 头部中心应为明确前景（1.0）")
        XCTAssertEqual(tri[42, 60], 0.5, "MODNet 额外覆盖的辫子应落入未知带（0.5），由 ViTMatte 精细区分")
        XCTAssertEqual(tri[28, 60], 0.5, "辫子外缘应为未知带（0.5）")
        XCTAssertEqual(tri[4, 4], 0.0, "远处背景应为明确背景（0.0）")
    }

    /// 伸出辫子 + 颈部镂空缝隙 + 孤立远景误检：
    /// 对焦在人身上时，辫子末端通过测地线 BFS 继承对焦视差保持清晰，镂空缝隙保持背景深度，孤立误检被剔除。
    func testProtrudingBraidHollowGapAndIsolatedBlobRejection() {
        let w = 240, h = 180
        var depth = FloatMap(width: w, height: h, repeating: 0.25) // 背景 4m
        var person = FloatMap(width: w, height: h)
        var hair = FloatMap(width: w, height: h)

        for y in 0..<h {
            for x in 0..<w {
                // 头部（深度 1.0，Vision 与 hairMatte 均覆盖）
                let hx = x - 140, hy = y - 80
                if hx * hx + hy * hy <= 28 * 28 {
                    depth[x, y] = 1.0
                    person[x, y] = 1.0
                    hair[x, y] = 1.0
                }
                // 向左伸出的长辫子（Vision 漏检，深度仍是背景 0.25！），通过顶部 (110..120, 65..73) 与头相连，
                // 向下垂到 (75..88, 65..130)，中间 (89..112, 74..130) 留出镂空背景缝隙
                let bridge = (x >= 80 && x <= 122 && y >= 64 && y <= 73)
                let braid = (x >= 76 && x <= 88 && y >= 64 && y <= 132)
                if bridge || braid {
                    hair[x, y] = 0.95
                }
                // 远处完全断开的孤立误检块
                if x >= 10 && x <= 24 && y >= 10 && y <= 24 {
                    hair[x, y] = 1.0
                }
            }
        }

        let ref = HairMatte.prepare(matte: hair, depth: depth, allPeople: person,
                                    focusedPerson: person, focusDisparity: 1.0, edgeBand: 3)
        let hr = try! XCTUnwrap(ref)
        XCTAssertGreaterThan(hr.alpha[82, 125], 0.9, "辫子末端应被测地线 BFS 触达")
        XCTAssertEqual(hr.depth[82, 125], 1.0, accuracy: 1e-4, "辫子末端应继承对焦人物视差 1.0")
        XCTAssertEqual(hr.alpha[100, 100], 0.0, "辫子与脖子之间的镂空缝隙 alpha 应保持 0")
        XCTAssertEqual(hr.alpha[16, 16], 0.0, "远处孤立误检块应被剔除")
    }

    /// 对焦在背景门上时（rec_img_0020 场景）：头顶 2px 飘丝应继承头部近景视差（而非门的对焦视差），
    /// 经过引导滤波后仍进入前景虚化，不再在清晰背景门上留下锐利黑线。
    func testFloatingHairStrandBlursWithHeadWhenFocusingOnBackground() {
        let W = 360, H = 270
        let dw = 120, dh = 90
        var img = PlanarImage(width: W, height: H)
        var depth = FloatMap(width: dw, height: dh, repeating: 0.25) // 明亮白门，4m
        var person = FloatMap(width: dw, height: dh)
        var hair = FloatMap(width: W, height: H)

        for y in 0..<H {
            for x in 0..<W {
                let i = y * W + x
                img.r[i] = 0.85; img.g[i] = 0.85; img.b[i] = 0.85 // 亮门背景
                // 头部圆 (180, 165, r=54)，头顶在 y=111
                let hx = x - 180, hy = y - 165
                let inHead = hx * hx + hy * hy <= 54 * 54
                // 头顶上方拱起的一根 2px 细黑飘丝（两端扎在头顶左右，顶点高出头顶 22px 在 y=89）
                let archY = 89.0 + 0.025 * Float((x - 180) * (x - 180))
                let onStrand = x >= 136 && x <= 224 && abs(Float(y) - archY) <= 1.5
                if inHead {
                    img.r[i] = 0.08; img.g[i] = 0.08; img.b[i] = 0.08
                    hair[x, y] = 1.0
                } else if onStrand {
                    img.r[i] = 0.05; img.g[i] = 0.05; img.b[i] = 0.05
                    hair[x, y] = 0.85
                }
            }
        }
        // 低分辨率深度图与 Vision 遮罩只覆盖实心头部，完全漏掉头顶 2px 细黑飘丝
        for y in 0..<dh {
            for x in 0..<dw {
                let hx = x * 3 - 180, hy = y * 3 - 165
                if hx * hx + hy * hy <= 54 * 54 {
                    depth[x, y] = 1.0 // 前景头部 1m
                    person[x, y] = 1.0
                }
            }
        }

        let colors = img.resized(width: dw, height: dh)
        var settings = LiveFrameAnalyzer.Settings()
        settings.layersPerSide = 7
        // 对焦在左上角背景门 (0.15, 0.15)，使用 48mm 2× 人像焦段（与实测 rec_img_0020 一致）
        let planWithoutHair = LiveFrameAnalyzer.stillPlan(
            disparity: depth, relativeDepth: false, colors: colors, fNumber: 1.4,
            focusPoint: (0.15, 0.15), personMask: person, outputLongSide: W, settings: settings,
            focalLength35mm: 48, hairMatte: nil)
        let planWithHair = LiveFrameAnalyzer.stillPlan(
            disparity: depth, relativeDepth: false, colors: colors, fNumber: 1.4,
            focusPoint: (0.15, 0.15), personMask: person, outputLongSide: W, settings: settings,
            focalLength35mm: 48, hairMatte: hair)

        let hairRef = try! XCTUnwrap(planWithHair.seeds?.hair)
        // 拱形发丝顶点 (180, 89) 必须拿到头部前景视差 1.0，而不是门的对焦视差 0.25
        XCTAssertEqual(hairRef.depth[180, 89], 1.0, accuracy: 0.05, "飘丝应继承头部前景视差")

        let renderer = BokehRenderer()
        let outBefore = renderer.renderDetailPreserving(
            full: img, disparity: planWithoutHair.depth, lens: planWithoutHair.lens,
            lowLongSide: planWithoutHair.lowLongSide, quality: .photo, refinePasses: 2,
            subject: planWithoutHair.seeds.map { SubjectHint(point: planWithoutHair.focusPoint, parameters: planWithoutHair.matte, seeds: $0) },
            layerCenters: planWithoutHair.layerCenters)
        let outAfter = renderer.renderDetailPreserving(
            full: img, disparity: planWithHair.depth, lens: planWithHair.lens,
            lowLongSide: planWithHair.lowLongSide, quality: .photo, refinePasses: 2,
            subject: planWithHair.seeds.map { SubjectHint(point: planWithHair.focusPoint, parameters: planWithHair.matte, seeds: $0) },
            layerCenters: planWithHair.layerCenters)

        // 顶点 (180, 89) 原本是 0.05 锐利黑丝，相邻 1px (180, 87) 就是 0.85 白门（断层 0.80）；
        // 修复后黑丝随头部柔和虚化，不再在白门上留出锐利黑线
        let beforeLuma = outBefore.r[89 * W + 180]
        let beforeEdgeStep = abs(outBefore.r[87 * W + 180] - outBefore.r[88 * W + 180])
        let afterLuma = outAfter.r[89 * W + 180]
        let afterEdgeStep = abs(outAfter.r[87 * W + 180] - outAfter.r[88 * W + 180])
        XCTAssertLessThan(beforeLuma, 0.20, "基线应复现锐利黑丝残留问题")
        XCTAssertGreaterThan(beforeEdgeStep, 0.50, "基线发丝边缘应呈锐利阶跃")
        XCTAssertGreaterThan(afterLuma, 0.50, "启用发丝精修后，焦外前景黑丝应显著虚化")
        XCTAssertLessThan(afterEdgeStep, 0.08, "启用发丝精修后，发丝边缘应平滑过渡无锐利黑线")
        // 远处干净门面 (30, 30) 不受影响
        XCTAssertEqual(outAfter.r[30 * W + 30], 0.85, accuracy: 0.02)
    }

    /// 双人不同深度：近景 A 对焦（1.0），远景 B 失焦（0.3）。A 的头发锁定 1.0，B 的头发保持 0.3，互不串扰。
    func testMultiPersonHairDepthIsolation() {
        let w = 200, h = 120
        var depth = FloatMap(width: w, height: h, repeating: 0.15)
        var allPeople = FloatMap(width: w, height: h)
        var focusedA = FloatMap(width: w, height: h)
        var hair = FloatMap(width: w, height: h)

        for y in 0..<h {
            for x in 0..<w {
                // Person A (左侧，近景 1.0)
                if x >= 30 && x <= 70 && y >= 40 && y <= 100 {
                    depth[x, y] = 1.0; allPeople[x, y] = 1.0; focusedA[x, y] = 1.0; hair[x, y] = 1.0
                }
                // Person A 飘丝
                if x >= 45 && x <= 55 && y >= 22 && y < 40 { hair[x, y] = 0.85 }

                // Person B (右侧，远景 0.3)
                if x >= 130 && x <= 170 && y >= 40 && y <= 100 {
                    depth[x, y] = 0.3; allPeople[x, y] = 1.0; hair[x, y] = 1.0
                }
                // Person B 飘丝
                if x >= 145 && x <= 155 && y >= 22 && y < 40 { hair[x, y] = 0.85 }
            }
        }

        let hr = try! XCTUnwrap(HairMatte.prepare(matte: hair, depth: depth, allPeople: allPeople,
                                                  focusedPerson: focusedA, focusDisparity: 1.0, edgeBand: 2))
        XCTAssertEqual(hr.depth[50, 26], 1.0, accuracy: 1e-4, "对焦人物 A 的发丝应保持对焦视差 1.0")
        XCTAssertEqual(hr.depth[150, 26], 0.3, accuracy: 1e-4, "远处人物 B 的发丝应继承其自身远视差 0.3，绝不能拉清晰")
    }

    /// 眼镜透射区优先级高于发丝遮罩；更近的前景遮挡物不被发丝精修覆盖。
    func testGlassesTransmissionAndForegroundOccluderPriority() {
        let w = 80, h = 60
        let depth = FloatMap(width: w, height: h, repeating: 1.0)
        let people = FloatMap(width: w, height: h, repeating: 1.0)
        let hair = FloatMap(width: w, height: h, repeating: 1.0)
        var tMask = FloatMap(width: w, height: h)
        var tDisp = FloatMap(width: w, height: h, repeating: 0.2)
        for y in 20..<30 { for x in 30..<40 { tMask[x, y] = 1.0; tDisp[x, y] = 0.2 } }
        let trans = GlassesTransmission(mask: tMask, disparity: tDisp)

        let hr = try! XCTUnwrap(HairMatte.prepare(matte: hair, depth: depth, allPeople: people,
                                                  focusedPerson: people, focusDisparity: 1.0, edgeBand: 2,
                                                  transmission: trans))
        XCTAssertEqual(hr.alpha[35, 25], 0.0, "眼镜透射区的发丝 alpha 必须清零")

        // 验证更近的前景物体（d = 2.0）不被 HairMatte.apply 覆盖为人物视差 1.0
        var dArr = [Float](repeating: 0.25, count: w * h)
        var mArr: [Float]? = [Float](repeating: 0, count: w * h)
        dArr[10 * w + 10] = 2.0 // 近景遮挡物
        let lens = LensParameters(fNumber: 1.4, focusDisparity: 1.0)
        HairMatte.apply(disparity: &dArr, matte: &mArr, width: w, height: h, hair: hr, lens: lens, normScale: 1.0)
        XCTAssertEqual(dArr[10 * w + 10], 2.0, accuracy: 1e-5, "更近的前景遮挡物不能被发丝深度覆盖")
        XCTAssertEqual(dArr[10 * w + 50], 1.0, accuracy: 1e-5, "背景上的发丝应被拉到 1.0")
    }

    /// 异常泛滥熔断：当人像占比正常而模型输出异常覆盖几乎整张画面时，自动熔断返回 nil，避免锁死景深。
    func testFloodedMatteIsRejected() {
        let w = 100, h = 100
        let depth = FloatMap(width: w, height: h, repeating: 0.25)
        var person = FloatMap(width: w, height: h)
        for y in 30..<70 { for x in 30..<70 { person[x, y] = 1.0 } }
        let flooded = FloatMap(width: w, height: h, repeating: 0.95)
        let ref = HairMatte.prepare(matte: flooded, depth: depth, allPeople: person,
                                    focusedPerson: person, focusDisparity: 1.0, edgeBand: 2)
        XCTAssertNil(ref, "发丝模型异常覆盖全图时必须熔断返回 nil")
    }
}
