import Foundation
import CoreGraphics

/// 一帧的灰度剖面：原图降采样到宽 180px 后裁掉左右边缘（滚动条所在区域）。
/// pixels 按行存储，行 0 为画面顶部。
struct FrameProfile {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

struct OffsetEstimate {
    /// 剖面行数，正数 = 向下滚动
    let offset: Int
    /// 最优匹配的平均绝对差（灰度级），越小越可信
    let score: Double
    /// 0...1，最优与次优的差距
    let confidence: Double
}

struct StitchSegment {
    let frameIndex: Int
    let sourceY: Int   // 全分辨率像素
    let height: Int
    let destY: Int
    /// 接缝羽化高度（全分辨率像素）：绘制时在本段上方用 alpha 渐变
    /// 把本帧 sourceY 上方 feather 行叠到上一段上，消除硬分割线。
    var feather: Int = 0
}

struct StitchPlan {
    let topBand: Int       // 全分辨率像素
    let bottomBand: Int
    let width: Int
    let height: Int
    let segments: [StitchSegment]
    let warnings: [String]
    let offsets: [Int]     // 相邻关键帧偏移（剖面行）
    let truncated: Bool
}

/// 拼接算法。常量与 tests/test_stitch.py 中的合成测试保持一致。
enum StitchEngine {
    static let profileWidth = 180
    static let cropX0Frac = 0.02
    static let cropX1Frac = 0.96
    static let colStep = 2
    // 固定栏判定（v1.1 放宽）：液态玻璃顶/底栏是半透明的，滚动内容透过
    // 模糊层会让固定行也产生十几级灰度变化，v1.0 的 6.0/0.85 太严，
    // 导致输入框+标签栏双层底栏只认出一小截、底栏在长图里重复。
    static let fixedRowDiff = 12.0
    static let fixedRowFraction = 0.65
    /// 行内“基本不变”列占比达标也算固定行（玻璃栏背景/图标不动，
    /// 只有透出的内容在变）；单列变化 <= 该值视为不变。
    static let fixedColDiff = 20
    static let fixedColFraction = 0.85
    /// 固定行还必须有结构（行内灰度离散度达标）：聊天界面大片纯白
    /// 内容行在两帧间也“不变”，不加这条底栏会一路涨进内容区。
    static let fixedRowStructure = 5.0
    /// 边界松弛扩展阈值：栏内均匀玻璃区（无结构）靠它并入固定带，
    /// 否则输入框上沿/导航栏下沿那截均匀区会在长图里重复。
    static let looseRowDiff = 28.0
    static let bandCapFrac = 0.34
    /// 允许的非固定间隙：输入框层与标签栏层之间有内容透出的缝，
    /// 间隙太小扫描会在两层之间提前停下。
    static let bandGapFrac = 0.08
    static let provTopFrac = 0.18
    static let provBottomFrac = 0.22
    static let keyframeMinFrac = 0.24
    static let tailMinFrac = 0.08
    static let seamScoreWarn = 14.0
    static let seamConfWarn = 0.18
    static let seamOverlapWarnFrac = 0.92
    /// 连续性先验权重：重复纹理（大图块/气泡）会产生多个相近的匹配
    /// 偏移，惩罚与上一步步长差太远的候选，避免接缝跳到错误周期。
    static let continuityPenalty = 3.0
    /// 接缝羽化高度（全分辨率像素）
    static let seamFeatherPx = 28
    static let maxOutputHeight = 60_000

    // MARK: - 剖面生成

    static func makeProfile(from image: CGImage) -> FrameProfile? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let profileH = max(1, Int((Double(profileWidth) * Double(h) / Double(w)).rounded()))
        let bytesPerRow = profileWidth * 4
        let rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: bytesPerRow * profileH)
        defer { rgba.deallocate() }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: rgba, width: profileWidth, height: profileH,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: profileWidth, height: profileH))
        let x0 = Int(Double(profileWidth) * cropX0Frac)
        let x1 = Int(Double(profileWidth) * cropX1Frac)
        let cropW = max(1, x1 - x0)
        var gray = [UInt8](repeating: 0, count: cropW * profileH)
        for y in 0..<profileH {
            let srcRow = y * bytesPerRow
            let dstRow = y * cropW
            for x in 0..<cropW {
                let i = srcRow + (x0 + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                gray[dstRow + x] = UInt8((r * 299 + g * 587 + b * 114) / 1000)
            }
        }
        return FrameProfile(width: cropW, height: profileH, pixels: gray)
    }

    // MARK: - 偏移估计

    /// 估计 b 相对 a 的垂直滚动量。top/bottom 为要排除的固定带（剖面行），
    /// 固定带不参与匹配，否则会把偏移拉向 0。
    /// expectedOffset 为上一步步长（连续性先验），重复纹理时优先选
    /// 与上一步接近的候选；nil 表示无先验。
    static func estimateOffset(from a: FrameProfile, to b: FrameProfile,
                               top: Int, bottom: Int,
                               expectedOffset: Int? = nil) -> OffsetEstimate {
        let h = min(a.height, b.height)
        let midTop = max(0, top)
        let midBot = min(h, h - bottom)
        let midH = midBot - midTop
        guard midH > 40, a.width == b.width else {
            return OffsetEstimate(offset: 0, score: 999, confidence: 0)
        }
        let maxShift = Int(Double(midH) * 0.97)
        let minShift = -Int(Double(midH) * 0.5)
        var bestD = 0
        var bestScore = Double.greatestFiniteMagnitude  // 含先验惩罚的排序分
        var bestRawScore = Double.greatestFiniteMagnitude
        var scores: [Int: Double] = [:]
        scores.reserveCapacity(maxShift - minShift + 1)
        let width = a.width
        a.pixels.withUnsafeBufferPointer { pa in
            b.pixels.withUnsafeBufferPointer { pb in
                guard let baseA = pa.baseAddress, let baseB = pb.baseAddress else { return }
                for d in minShift...maxShift {
                    let rows = midH - abs(d)
                    if rows < 20 { continue }
                    let aStartRow = d >= 0 ? midTop + d : midTop
                    let bStartRow = d >= 0 ? midTop : midTop - d
                    var sum = 0
                    var count = 0
                    var r = 0
                    while r < rows {
                        let aRow = (aStartRow + r) * width
                        let bRow = (bStartRow + r) * width
                        var x = 0
                        while x < width {
                            sum += abs(Int(baseA[aRow + x]) - Int(baseB[bRow + x]))
                            x += colStep
                        }
                        count += (width + colStep - 1) / colStep
                        r += 1
                    }
                    let rawScore = Double(sum) / Double(max(1, count))
                    var score = rawScore
                    if let expectedOffset {
                        let dev = min(1.0, Double(abs(d - expectedOffset)) / Double(midH))
                        score += continuityPenalty * dev
                    }
                    scores[d] = score
                    if score < bestScore {
                        bestScore = score
                        bestRawScore = rawScore
                        bestD = d
                    }
                }
            }
        }
        var second = bestScore + 1
        for (d, s) in scores where abs(d - bestD) > 2 {
            if s < second { second = s }
        }
        let conf = max(0, min(1, (second - bestScore) / (second + 1)))
        return OffsetEstimate(offset: bestD, score: bestRawScore, confidence: conf)
    }

    // MARK: - 固定顶/底栏识别

    /// 多帧行对比：滚动时不动的行即固定带。返回 (top, bottom) 剖面行。
    static func detectBands(profiles: [FrameProfile], offsets: [Int]) -> (top: Int, bottom: Int) {
        guard let first = profiles.first, profiles.count > 1 else { return (0, 0) }
        let h = first.height
        var pairs: [(FrameProfile, FrameProfile)] = []
        for i in 0..<min(offsets.count, profiles.count - 1) where abs(offsets[i]) >= 8 {
            pairs.append((profiles[i], profiles[i + 1]))
        }
        guard !pairs.isEmpty else { return (0, 0) }
        var fixed = [Bool](repeating: false, count: h)
        var loose = [Bool](repeating: false, count: h)
        for y in 0..<h {
            var ok = 0
            var okLoose = 0
            for (a, b) in pairs {
                if rowIsFixed(a, b, y: y) { ok += 1 }
                if rowMeanDiff(a, b, y: y) <= looseRowDiff { okLoose += 1 }
            }
            fixed[y] = Double(ok) >= fixedRowFraction * Double(pairs.count)
            loose[y] = Double(okLoose) >= fixedRowFraction * Double(pairs.count)
        }
        let cap = Int(Double(h) * bandCapFrac)
        let gapAllow = max(3, Int(Double(h) * bandGapFrac))
        var top = 0
        var gap = 0
        var y = 0
        while y < cap {
            if fixed[y] {
                top = y + 1
                gap = 0
            } else {
                gap += 1
                if gap > gapAllow { break }
            }
            y += 1
        }
        // 边界松弛扩展：把栏下沿的均匀玻璃区并进来
        while top < cap, loose[top] { top += 1 }
        var bottom = 0
        gap = 0
        y = h - 1
        while y >= h - cap {
            if fixed[y] {
                bottom = h - y
                gap = 0
            } else {
                gap += 1
                if gap > gapAllow { break }
            }
            y -= 1
        }
        // 边界松弛扩展：把栏上沿的均匀玻璃区并进来
        while bottom < cap, loose[h - 1 - bottom] { bottom += 1 }
        return (top, bottom)
    }

    private static func rowMeanDiff(_ a: FrameProfile, _ b: FrameProfile, y: Int) -> Double {
        let width = min(a.width, b.width)
        var sum = 0
        var count = 0
        var x = 0
        let aRow = y * a.width
        let bRow = y * b.width
        while x < width {
            sum += abs(Int(a.pixels[aRow + x]) - Int(b.pixels[bRow + x]))
            count += 1
            x += colStep
        }
        return Double(sum) / Double(max(1, count))
    }

    /// 一行在两帧间是否算固定：有结构（非纯色行），且平均变化小
    /// 或绝大多数列基本不变（半透明玻璃栏：背景和图标不动，
    /// 只有透出的滚动内容在变）。
    private static func rowIsFixed(_ a: FrameProfile, _ b: FrameProfile, y: Int) -> Bool {
        let width = min(a.width, b.width)
        var sum = 0
        var unchanged = 0
        var count = 0
        var x = 0
        let aRow = y * a.width
        let bRow = y * b.width
        while x < width {
            let diff = abs(Int(a.pixels[aRow + x]) - Int(b.pixels[bRow + x]))
            sum += diff
            if diff <= fixedColDiff { unchanged += 1 }
            count += 1
            x += colStep
        }
        guard count > 0 else { return false }
        let stationary = Double(sum) / Double(count) <= fixedRowDiff
            || Double(unchanged) / Double(count) >= fixedColFraction
        guard stationary else { return false }
        // 结构检查：纯白/纯色内容行不算固定栏
        var total = 0
        x = 0
        while x < width {
            total += Int(a.pixels[aRow + x])
            x += colStep
        }
        let mean = Double(total) / Double(count)
        var deviation = 0.0
        x = 0
        while x < width {
            deviation += abs(Double(a.pixels[aRow + x]) - mean)
            x += colStep
        }
        return deviation / Double(count) > fixedRowStructure
    }

    // MARK: - 拼接计划

    /// manualTop/manualBottom 为全分辨率像素；nil 表示自动识别。
    /// refinedOffsetsPx 为全分辨率复核后的相邻偏移（像素），有则用它
    /// 累计位置——剖面行量化到全分辨率约 7px 一格，只用剖面偏移
    /// 接缝必然错几像素、出现明显分割线。
    static func makePlan(profiles: [FrameProfile], frameWidth: Int, frameHeight: Int,
                         manualTop: Int? = nil, manualBottom: Int? = nil,
                         refinedOffsetsPx: [Int]? = nil) -> StitchPlan {
        guard let first = profiles.first else {
            return StitchPlan(topBand: 0, bottomBand: 0, width: frameWidth, height: 0,
                              segments: [], warnings: ["没有可用画面"], offsets: [], truncated: false)
        }
        let profileH = first.height
        let scaleY = Double(frameHeight) / Double(profileH)
        if profiles.count == 1 {
            return StitchPlan(topBand: 0, bottomBand: 0, width: frameWidth, height: frameHeight,
                              segments: [StitchSegment(frameIndex: 0, sourceY: 0,
                                                       height: frameHeight, destY: 0)],
                              warnings: ["只捕获到一屏，没有滚动内容"], offsets: [], truncated: false)
        }
        let provTop = Int(Double(profileH) * provTopFrac)
        let provBottom = Int(Double(profileH) * provBottomFrac)
        var provOffsets: [Int] = []
        for i in 0..<profiles.count - 1 {
            let est = estimateOffset(from: profiles[i], to: profiles[i + 1],
                                     top: provTop, bottom: provBottom,
                                     expectedOffset: provOffsets.last)
            provOffsets.append(est.offset)
        }
        let topP: Int
        let bottomP: Int
        if let manualTop, let manualBottom {
            topP = Int((Double(manualTop) / scaleY).rounded())
            bottomP = Int((Double(manualBottom) / scaleY).rounded())
        } else {
            let bands = detectBands(profiles: profiles, offsets: provOffsets)
            topP = bands.top
            bottomP = bands.bottom
        }
        let midHP = max(1, profileH - topP - bottomP)
        var offsets: [Int] = []
        var warnings: [String] = []
        for i in 0..<profiles.count - 1 {
            let est = estimateOffset(from: profiles[i], to: profiles[i + 1],
                                     top: topP, bottom: bottomP,
                                     expectedOffset: offsets.last)
            offsets.append(est.offset)
            if est.score > seamScoreWarn || est.confidence < seamConfWarn
                || Double(est.offset) > seamOverlapWarnFrac * Double(midHP) {
                warnings.append("第 \(i + 1) 处接缝可能缺失或错位（滑得太快或画面变化太大），请检查该处内容是否连贯")
            }
        }
        let topPx = Int((Double(topP) * scaleY).rounded())
        let bottomPx = Int((Double(bottomP) * scaleY).rounded())
        let midHPx = max(1, frameHeight - topPx - bottomPx)
        var segments: [StitchSegment] = [
            StitchSegment(frameIndex: 0, sourceY: 0, height: topPx + midHPx, destY: 0)
        ]
        var coveredEnd = midHPx
        var pos = 0
        var dst = topPx + midHPx
        var truncated = false
        for (i, d) in offsets.enumerated() {
            if let refinedOffsetsPx, i < refinedOffsetsPx.count {
                pos += refinedOffsetsPx[i]
            } else {
                pos += Int((Double(d) * scaleY).rounded())
            }
            let stripStart = max(coveredEnd, pos)
            let stripEnd = pos + midHPx
            if stripEnd > stripStart {
                var segH = stripEnd - stripStart
                if dst + segH + bottomPx > maxOutputHeight {
                    segH = max(0, maxOutputHeight - bottomPx - dst)
                    truncated = true
                }
                if segH > 0 {
                    segments.append(StitchSegment(frameIndex: i + 1,
                                                  sourceY: topPx + (stripStart - pos),
                                                  height: segH, destY: dst,
                                                  feather: seamFeatherPx))
                    dst += segH
                    coveredEnd = stripStart + segH
                }
                if truncated { break }
            }
        }
        if bottomPx > 0 {
            segments.append(StitchSegment(frameIndex: profiles.count - 1,
                                          sourceY: frameHeight - bottomPx,
                                          height: bottomPx, destY: dst))
            dst += bottomPx
        }
        if truncated {
            warnings.append("长图超过 \(maxOutputHeight) 像素上限，已截断后面的内容")
        }
        return StitchPlan(topBand: topPx, bottomBand: bottomPx, width: frameWidth,
                          height: dst, segments: segments, warnings: warnings,
                          offsets: offsets, truncated: truncated)
    }

    // MARK: - 全分辨率偏移复核

    /// 把关键帧原图转成全分辨率灰度（行 0 为顶部）。
    static func makeGrayFullRes(from image: CGImage) -> (width: Int, height: Int, pixels: [UInt8])? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let bytesPerRow = w * 4
        let rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: bytesPerRow * h)
        defer { rgba.deallocate() }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: rgba, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var gray = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let srcRow = y * bytesPerRow
            let dstRow = y * w
            for x in 0..<w {
                let i = srcRow + x * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                gray[dstRow + x] = UInt8((r * 299 + g * 587 + b * 114) / 1000)
            }
        }
        return (w, h, gray)
    }

    /// 在剖面粗偏移附近 ±searchRadius 像素内，用全分辨率灰度逐像素
    /// 搜索最优偏移，把接缝误差从约 7px 压到 1px 内。
    /// topPx/bottomPx 为固定带（全分辨率），不参与匹配。
    static func refineOffsetPx(grayA: (width: Int, height: Int, pixels: [UInt8]),
                               grayB: (width: Int, height: Int, pixels: [UInt8]),
                               coarsePx: Int, searchRadius: Int,
                               topPx: Int, bottomPx: Int) -> Int {
        let w = min(grayA.width, grayB.width)
        let h = min(grayA.height, grayB.height)
        let midTop = max(0, topPx)
        let midBot = min(h, h - bottomPx)
        guard midBot - midTop > 80, w > 40 else { return coarsePx }
        let x0 = Int(Double(w) * cropX0Frac)
        let x1 = Int(Double(w) * cropX1Frac)
        var bestD = coarsePx
        var bestScore = Double.greatestFiniteMagnitude
        for d in (coarsePx - searchRadius)...(coarsePx + searchRadius) {
            let rows = (midBot - midTop) - abs(d)
            if rows < 60 { continue }
            let aStartRow = d >= 0 ? midTop + d : midTop
            let bStartRow = d >= 0 ? midTop : midTop - d
            var sum = 0
            var count = 0
            var r = 0
            while r < rows {
                let aRow = (aStartRow + r) * grayA.width
                let bRow = (bStartRow + r) * grayB.width
                var x = x0
                while x < x1 {
                    sum += abs(Int(grayA.pixels[aRow + x]) - Int(grayB.pixels[bRow + x]))
                    x += 3
                }
                count += (x1 - x0 + 2) / 3
                r += 3
            }
            guard count > 0 else { continue }
            var score = Double(sum) / Double(count)
            // 平局时偏向粗偏移，避免在纯色区漂移
            score += 0.01 * Double(abs(d - coarsePx))
            if score < bestScore {
                bestScore = score
                bestD = d
            }
        }
        return bestD
    }
}
