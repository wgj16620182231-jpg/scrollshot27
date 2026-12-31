import Foundation
import AVFoundation
import CoreGraphics
import CoreImage
import ImageIO

/// 兜底入口：导入系统录屏或多张截图，走与实时捕获相同的拼接管线。
enum ImportPipeline {

    enum ImportError: LocalizedError {
        case noVideoTrack
        case noFrames
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "这个文件里没有视频轨道"
            case .noFrames: return "没能从录屏里抽到可用画面（请确认是竖屏录屏）"
            }
        }
    }

    static func importVideo(url: URL,
                            progress: @escaping @Sendable (Double) -> Void) async throws -> SessionResult {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw ImportError.noVideoTrack }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let rotated = abs(transform.b) == 1 || abs(transform.c) == 1
        let displaySize = rotated
            ? CGSize(width: naturalSize.height, height: naturalSize.width)
            : naturalSize
        guard displaySize.height >= displaySize.width else { throw ImportError.noFrames }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)

        let seconds = max(0.1, CMTimeGetSeconds(duration))
        // 约每 0.12 秒抽一帧，最多 900 帧
        let interval = max(0.12, seconds / 900)
        var times: [CMTime] = []
        var t = 0.0
        while t <= seconds {
            times.append(CMTime(seconds: t, preferredTimescale: 600))
            t += interval
        }
        let collector = FrameCollector()
        var done = 0
        for await result in generator.images(for: times) {
            done += 1
            progress(Double(done) / Double(times.count))
            if case .success(requestedTime: _, image: let image, actualTime: _) = result {
                collector.ingest(image: image)
            }
        }
        guard let session = collector.finalize(sourceLabel: "导入录屏") else {
            collector.discard()
            throw ImportError.noFrames
        }
        return session
    }

    static func importImages(datas: [Data]) async -> SessionResult? {
        await Task.detached(priority: .userInitiated) {
            let collector = FrameCollector()
            for data in datas {
                guard let image = normalizedCGImage(data: data) else { continue }
                collector.ingest(image: image, forceKeyframe: true, lossless: true)
            }
            let session = collector.finalize(sourceLabel: "导入截图")
            if session == nil { collector.discard() }
            return session
        }.value
    }

    /// 按 EXIF 方向把图片转正后返回 CGImage。
    static func normalizedCGImage(data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var orientation: Int32 = 1
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let value = props[kCGImagePropertyOrientation] as? NSNumber {
            orientation = value.int32Value
        }
        guard orientation != 1 else { return cgImage }
        let ciImage = CIImage(cgImage: cgImage)
            .oriented(forExifOrientation: orientation)
        let context = CIContext(options: [.cacheIntermediates: false])
        return context.createCGImage(ciImage, from: ciImage.extent) ?? cgImage
    }
}
