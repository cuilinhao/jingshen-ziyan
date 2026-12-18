import Foundation

/// 眼镜区域恢复与透射背景分离：集中管理实时预览与静态拍照的眼镜处理策略。
///
///  - 实时预览：没有 Apple `.glasses` 遮罩，使用人脸框眼镜带（`FaceBand`）放宽人像软边（`SubjectMatte.accessories`）。
///  - 静态拍照：优先使用 Apple `.glasses` 遮罩（双摄时结合深度去漏出背景），并用局部 AI 深度补漏；
///    已确认戴眼镜且对焦在人身上时，辅以双摄原始近深度支持的 `FaceBand` 兜底反光；
///    最后用 `GlassesTransmission` 识别镜片内可信的远背景透射，避免镜片后背景被误拉到焦面。
enum GlassesResolver {
    struct Result {
        /// 合并眼镜像素后的人像遮罩
        var person: FloatMap
        /// 新算进人的眼镜像素（交给 `SegmentEdgeRepair` 当作不可信区，从脸上填深度）
        var accessories: FloatMap?
        /// 拍照镜片内可信的透射背景（修边之后恢复原始远深度，并在生成种子后清除主体保护）
        var transmission: GlassesTransmission?
    }

    /// 实时预览：通过眼镜带放宽人像软边。
    static func resolveLive(person: FloatMap, faceBand: FloatMap?, depth: FloatMap,
                            lens: LensParameters, matte: SubjectMatteParameters, band: Int) -> Result {
        guard let fb = faceBand,
              let added = SubjectMatte.accessories(person, faceBand: fb, depth: depth, lens: lens,
                                                   parameters: matte, band: band) else {
            return Result(person: person, accessories: nil, transmission: nil)
        }
        return Result(person: SubjectMatte.withAccessories(person, adding: added),
                      accessories: added, transmission: nil)
    }

    /// 静态拍照 / 相册编辑：Apple `.glasses` → 局部 AI 深度补漏 → 双摄原始近深度反光兜底 → 透射背景估计。
    static func resolveStill(person: FloatMap, rawDisparity: FloatMap, filledDepth: FloatMap,
                             colors: PlanarImage?, focusPoint: (Float, Float), lens: LensParameters,
                             matte: SubjectMatteParameters, band: Int, faceBand: FloatMap?,
                             glassesMatte: FloatMap?, glassesFollowDepth: Bool,
                             glassesDepth: LocalDepth?) -> Result {
        let added: FloatMap?
        if let gm = glassesMatte {
            var fromMatte = SubjectMatte.glassesAccessories(gm, person: person, width: filledDepth.width,
                                                            height: filledDepth.height, parameters: matte,
                                                            band: band, depth: glassesFollowDepth ? filledDepth : nil,
                                                            lens: lens)
            // 眼镜遮罩没收全的镜片：按眼镜那一块的 AI 深度补上（只加不减）
            if let local = glassesDepth,
               let more = SubjectMatte.glassesByLocalDepth(local, glasses: gm, person: person,
                                                           width: filledDepth.width, height: filledDepth.height,
                                                           parameters: matte) {
                fromMatte = fromMatte.map { SubjectMatte.withAccessories($0, adding: more) } ?? more
            }
            // Apple 和局部 AI 都会漏掉反光（photo-20261112-173241）。不能因此关闭眼镜带：
            // 已确认戴眼镜、对焦在人身上时，只补回双摄原始近深度支持的软人像，避免修边把它填成背景。
            // 远背景、填洞值均不能成为补入证据；原有 Apple / AI 接纳与透射规则继续生效。
            if fromMatte != nil, glassesFollowDepth, let fb = faceBand,
               LiveFrameAnalyzer.focusOnPerson(allPeople: person, focusedByInstance: false, point: focusPoint),
               var more = SubjectMatte.accessories(person, faceBand: fb, depth: filledDepth, lens: lens,
                                                   parameters: matte, band: band) {
                let near = lens.sharpDisparityRange(limit: 2 * matte.sharpLimit)
                // 小光圈的 CoC 范围会放宽到远背景；近深度证据必须另有与光圈无关的上限。
                let maxGap = 0.5 * matte.band * max(lens.relativeScale ?? lens.focusDisparity, 1e-3)
                for i in more.values.indices {
                    let raw = rawDisparity.values[i]
                    if !raw.isFinite || raw <= 0 || raw < near.low || raw > near.high ||
                       abs(raw - lens.focusDisparity) > maxGap { more.values[i] = 0 }
                }
                fromMatte = fromMatte.map { SubjectMatte.withAccessories($0, adding: more) }
            }
            added = fromMatte
        } else if let fb = faceBand {
            added = SubjectMatte.accessories(person, faceBand: fb, depth: filledDepth, lens: lens,
                                             parameters: matte, band: band)
        } else {
            added = nil
        }
        guard let added else { return Result(person: person, accessories: nil, transmission: nil) }
        var transmission: GlassesTransmission?
        if let gm = glassesMatte, let colors,
           LiveFrameAnalyzer.focusOnPerson(allPeople: person, focusedByInstance: false, point: focusPoint) {
            transmission = GlassesTransmission.estimate(accepted: added, glasses: gm, person: person,
                                                        rawDepth: rawDisparity, colors: colors, lens: lens)
        }
        return Result(person: SubjectMatte.withAccessories(person, adding: added),
                      accessories: added, transmission: transmission)
    }

    /// 修边后移除透射区的人像归属并写回原始远深度，防止镜片内不透明细节先被挖断成孤岛。
    static func applyTransmissionPostRepair(_ transmission: GlassesTransmission?,
                                            person: inout FloatMap?, depth: inout FloatMap) {
        guard let t = transmission else { return }
        person = person.map { LiveFrameAnalyzer.removing(t.mask, from: $0) }
        for i in depth.values.indices where t.mask.values[i] > 0 {
            depth.values[i] = t.disparity.values[i]
        }
    }

    /// 清除透射区上的主体种子，并将透射信息挂到 SubjectSeeds 交给渲染端恢复。
    static func applyTransmissionToSeeds(_ transmission: GlassesTransmission?, seeds: inout SubjectSeeds?) {
        guard let t = transmission, var s = seeds else { return }
        s.person = s.person.map { LiveFrameAnalyzer.removing(t.mask, from: $0) }
        s.extra = s.extra.map { LiveFrameAnalyzer.removing(t.mask, from: $0) }
        s.connect = s.connect.map { LiveFrameAnalyzer.removing(t.mask, from: $0) }
        s.transmission = t
        seeds = s
    }
}
