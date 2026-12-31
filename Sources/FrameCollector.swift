import Foundation
import Darwin
import CoreGraphics
import ImageIO
import UIKit
import UniformTypeIdentifiers

struct SessionResult: Identifiable {
    let directory: URL
    let frameURLs: [URL]
    let profiles: [FrameProfile]
    let frameWidth: Int
    let frameHeight: Int
    let plan: StitchPlan
    let sourceLabel: String
    var id: String { directory.path }
}

/// 关键帧收集器。非线程安全：调用方保证只在一个串行队列/任务里使用。
/// 实时捕获在采样队列里用，导入在后台任务里用。
final class FrameCollector {
    let directory: URL
    private(set) var frameURLs: [URL] = []
    private(set) var profiles: [FrameProfile] = []
    private(set) var frameWidth = 0
    private(set) var frameHeight = 0
    private(set) var totalFrames = 0
    private(set) var skippedFrames = 0
    /// 估计长图高度（全分辨率像素）
    private(set) var estimatedHeight = 0

    private var cumulativeOffsetPx = 0
    private var lastCandidate: (image: CGImage, profile: FrameProfile)?
    private var lastCandidateIsKeyframe = false

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scrollshot-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var keyframeCount: Int { frameURLs.count }

    /// 喂一帧。forceKeyframe 用于导入截图（每张都是关键帧）。
    /// 返回 false 表示帧尺寸不一致被跳过（如旋转）。
    @discardableResult
    func ingest(image: CGImage, forceKeyframe: Bool = false, lossless: Bool = false) -> Bool {
        if frameWidth == 0 {
            frameWidth = image.width
            frameHeight = image.height
        } else if image.width != frameWidth || image.height != frameHeight {
            skippedFrames += 1
            return false
        }
        guard let profile = StitchEngine.makeProfile(from: image) else {
            skippedFrames += 1
            return false
        }
        totalFrames += 1
        if forceKeyframe || profiles.isEmpty {
            saveKeyframe(image: image, profile: profile, lossless: lossless)
            lastCandidate = (image, profile)
            lastCandidateIsKeyframe = true
            updateEstimated(currentOffsetPx: 0)
            return true
        }
        let profileH = profile.height
        let provTop = Int(Double(profileH) * StitchEngine.provTopFrac)
        let provBottom = Int(Double(profileH) * StitchEngine.provBottomFrac)
        let provMid = profileH - provTop - provBottom
        guard let last = profiles.last else { return false }
        let est = StitchEngine.estimateOffset(from: last, to: profile,
                                              top: provTop, bottom: provBottom)
        let scaleY = Double(frameHeight) / Double(profileH)
        let offsetPx = Int((Double(est.offset) * scaleY).rounded())
        if Double(est.offset) >= StitchEngine.keyframeMinFrac * Double(provMid) {
            cumulativeOffsetPx += max(0, offsetPx)
            saveKeyframe(image: image, profile: profile, lossless: lossless)
            lastCandidateIsKeyframe = true
            updateEstimated(currentOffsetPx: 0)
        } else {
            lastCandidateIsKeyframe = false
            updateEstimated(currentOffsetPx: max(0, offsetPx))
        }
        lastCandidate = (image, profile)
        return true
    }

    private func updateEstimated(currentOffsetPx: Int) {
        estimatedHeight = frameHeight + cumulativeOffsetPx + currentOffsetPx
    }

    private func saveKeyframe(image: CGImage, profile: FrameProfile, lossless: Bool) {
        let ext = lossless ? "png" : "jpg"
        let url = directory.appendingPathComponent(
            String(format: "frame_%04d.%@", frameURLs.count, ext))
        let type: UTType = lossless ? .png : .jpeg
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) {
            let options: [CFString: Any] = lossless
                ? [:]
                : [kCGImageDestinationLossyCompressionQuality: 0.92]
            CGImageDestinationAddImage(dest, image, options as CFDictionary)
            if CGImageDestinationFinalize(dest) {
                frameURLs.append(url)
                profiles.append(profile)
                return
            }
        }
        // 写盘失败时仍保留剖面会造成帧数不一致，直接放弃这一帧
        skippedFrames += 1
    }

    /// 收尾：把尾部未达关键帧阈值的一段滚动也补上，然后生成拼接计划。
    func finalize(sourceLabel: String) -> SessionResult? {
        if !lastCandidateIsKeyframe, let candidate = lastCandidate, let last = profiles.last {
            let profileH = candidate.profile.height
            let provTop = Int(Double(profileH) * StitchEngine.provTopFrac)
            let provBottom = Int(Double(profileH) * StitchEngine.provBottomFrac)
            let provMid = profileH - provTop - provBottom
            let est = StitchEngine.estimateOffset(from: last, to: candidate.profile,
                                                  top: provTop, bottom: provBottom)
            if Double(est.offset) >= StitchEngine.tailMinFrac * Double(provMid) {
                saveKeyframe(image: candidate.image, profile: candidate.profile, lossless: false)
            }
        }
        guard !frameURLs.isEmpty, frameURLs.count == profiles.count else { return nil }
        let plan = StitchEngine.makePlan(profiles: profiles,
                                         frameWidth: frameWidth, frameHeight: frameHeight)
        return SessionResult(directory: directory, frameURLs: frameURLs, profiles: profiles,
                             frameWidth: frameWidth, frameHeight: frameHeight,
                             plan: plan, sourceLabel: sourceLabel)
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// 长图渲染：预览与导出走同一条分段绘制管线，只是缩放不同。
/// 超大图用 mmap 文件做画布，避免整图进内存。
enum LongImageRenderer {

    static func renderPreview(session: SessionResult, plan: StitchPlan,
                              targetWidth: Int = 420) -> UIImage? {
        guard plan.width > 0, plan.height > 0 else { return nil }
        let scale = min(1.0, Double(targetWidth) / Double(plan.width))
        let outW = max(1, Int((Double(plan.width) * scale).rounded()))
        let outH = max(1, Int((Double(plan.height) * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        drawSegments(session: session, plan: plan, into: ctx, scale: scale, outHeight: outH)
        guard let cg = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 渲染全分辨率 PNG 到文件。成功返回 true。
    static func renderToFile(session: SessionResult, plan: StitchPlan, outputURL: URL) -> Bool {
        guard plan.width > 0, plan.height > 0 else { return false }
        let pixelCount = plan.width * plan.height
        let cgImage: CGImage?
        if pixelCount <= 40_000_000 {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: plan.width, height: plan.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            drawSegments(session: session, plan: plan, into: ctx, scale: 1, outHeight: plan.height)
            cgImage = ctx.makeImage()
        } else {
            cgImage = renderMapped(session: session, plan: plan)
        }
        guard let image = cgImage,
              let dest = CGImageDestinationCreateWithURL(outputURL as CFURL,
                                                         UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }

    private static func drawSegments(session: SessionResult, plan: StitchPlan,
                                     into ctx: CGContext, scale: Double, outHeight: Int) {
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: Double(plan.width) * scale, height: Double(outHeight)))
        ctx.interpolationQuality = scale < 1 ? .medium : .none
        for segment in plan.segments {
            autoreleasepool {
                guard segment.frameIndex < session.frameURLs.count,
                      let source = CGImageSourceCreateWithURL(
                        session.frameURLs[segment.frameIndex] as CFURL, nil),
                      let frame = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      let strip = frame.cropping(to: CGRect(x: 0, y: segment.sourceY,
                                                            width: plan.width,
                                                            height: segment.height))
                else { return }
                // Quartz 坐标原点在左下，destY 是从顶部量的
                let destRect = CGRect(x: 0,
                                      y: Double(outHeight) - Double(segment.destY + segment.height) * scale,
                                      width: Double(plan.width) * scale,
                                      height: Double(segment.height) * scale)
                ctx.draw(strip, in: destRect)
            }
        }
    }

    /// mmap 画布：像素数据落盘，绘制和 PNG 编码都按行流过，不整图驻留内存。
    private static func renderMapped(session: SessionResult, plan: StitchPlan) -> CGImage? {
        let width = plan.width
        let height = plan.height
        let bytesPerRow = ((width * 4) + 63) / 64 * 64
        let totalBytes = bytesPerRow * height
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("scrollshot-canvas-\(UUID().uuidString).bin")
        let fd = open(tmpURL.path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        guard ftruncate(fd, off_t(totalBytes)) == 0,
              let ptr = mmap(nil, totalBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              ptr != MAP_FAILED
        else {
            close(fd)
            return nil
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: ptr, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            munmap(ptr, totalBytes)
            close(fd)
            return nil
        }
        drawSegments(session: session, plan: plan, into: ctx, scale: 1, outHeight: height)
        // 用 data provider 引用 mmap 区域生成 CGImage，释放时 munmap
        final class Box {
            let ptr: UnsafeMutableRawPointer
            let size: Int
            let fd: Int32
            init(ptr: UnsafeMutableRawPointer, size: Int, fd: Int32) {
                self.ptr = ptr; self.size = size; self.fd = fd
            }
        }
        let box = Box(ptr: ptr, size: totalBytes, fd: fd)
        let releaseCallback: CGDataProviderReleaseDataCallback = { info, _, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeRetainedValue()
            munmap(box.ptr, box.size)
            close(box.fd)
        }
        let opaque = Unmanaged.passRetained(box).toOpaque()
        guard let provider = CGDataProvider(dataInfo: opaque,
                                            data: ptr, size: totalBytes,
                                            releaseData: releaseCallback)
        else {
            _ = Unmanaged<Box>.fromOpaque(opaque).takeRetainedValue()
            munmap(ptr, totalBytes)
            close(fd)
            return nil
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}
