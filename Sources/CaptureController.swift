import Foundation
import UIKit
import CoreImage
import CoreMedia
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

enum CaptureState: Equatable {
    case idle
    case waitingPicker
    case capturing
    case finishing
    case importing
}

/// 实时捕获控制器 + 导入调度。界面状态都在主线程，帧处理在采样串行队列。
@MainActor
final class CaptureController: ObservableObject {
    @Published var state: CaptureState = .idle
    @Published var statusMessage = ""
    @Published var framesReceived = 0
    @Published var keyframeCount = 0
    @Published var estimatedHeight = 0
    @Published var lastErrorText = ""
    @Published var result: SessionResult?
    @Published var importProgress: Double = 0

    /// 采样队列：collector 等帧状态只在这里访问（nonisolated(unsafe) 靠队列串行保证安全）
    nonisolated let sampleQueue = DispatchQueue(label: "com.wgj.scrollshot.frames", qos: .userInitiated)
    nonisolated(unsafe) var collector: FrameCollector?
    nonisolated(unsafe) var appInBackground = false
    nonisolated(unsafe) var acceptFramesAfter = Date.distantPast
    nonisolated(unsafe) var streamStartedAt = Date.distantPast
    nonisolated(unsafe) var lastProcessTime = Date.distantPast
    /// 主线程写、采样队列读的捕获开关
    nonisolated(unsafe) var capturingFlag = false
    nonisolated(unsafe) let ciContext = CIContext(options: [.cacheIntermediates: false])

    #if canImport(ScreenCaptureKit)
    private var stream: SCStream?
    private lazy var delegate = CaptureDelegate(controller: self)
    #endif

    init() {
        // 只认真正切到后台（didEnterBackground）。v1.0 用 willResignActive，
        // 系统共享弹窗弹出时它也会触发，误判为已切到目标 App，
        // 弹窗画面被当第一帧拼进长图顶部。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sampleQueue.async {
                self.appInBackground = true
                // 切到目标 App 后等 1.8 秒再收帧：等共享弹窗消失、
                // 切换动画结束，长图顶部直接是目标页面内容
                self.acceptFramesAfter = max(
                    Date().addingTimeInterval(1.8),
                    self.streamStartedAt.addingTimeInterval(1.0))
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sampleQueue.async {
                // 切回本 App 立即停收，切换动画和本 App 界面不进长图
                self.appInBackground = false
                self.collector?.noteForeground()
            }
        }
        if let saved = UserDefaults.standard.string(forKey: "lastCaptureError") {
            lastErrorText = saved
        }
    }

    var pickerAvailable: Bool {
        #if canImport(ScreenCaptureKit)
        return SCContentSharingPicker.shared.isAvailable
        #else
        return false
        #endif
    }

    // MARK: - 实时捕获

    func startCapture() {
        #if canImport(ScreenCaptureKit)
        guard state == .idle else { return }
        guard pickerAvailable else {
            recordError(code: nil, message: "系统屏幕共享不可用（SCContentSharingPicker 不可用），请改用导入录屏或截图拼接")
            return
        }
        sampleQueue.sync {
            collector?.discard()
            collector = FrameCollector()
            lastProcessTime = .distantPast
            appInBackground = false
            acceptFramesAfter = .distantFuture
            streamStartedAt = .distantPast
        }
        framesReceived = 0
        keyframeCount = 0
        estimatedHeight = 0
        state = .waitingPicker
        statusMessage = "请在系统弹窗里选择「共享整个屏幕」"
        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.showsMicrophoneControl = false
        config.showsCameraControl = false
        picker.defaultConfiguration = config
        picker.add(delegate)
        picker.isActive = true
        picker.present()
        #else
        recordError(code: nil, message: "当前构建环境没有 ScreenCaptureKit（模拟器），请改用导入录屏或截图拼接")
        #endif
    }

    #if canImport(ScreenCaptureKit)
    func pickerDidUpdate(filter: SCContentFilter) {
        guard state == .waitingPicker else { return }  // 捕获中改选内容直接忽略
        let config = SCStreamConfiguration()
        config.capturesAudio = false
        let newStream = SCStream(filter: filter, configuration: config, delegate: delegate)
        do {
            try newStream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: sampleQueue)
        } catch {
            handleCaptureError(error)
            cleanupPicker()
            state = .idle
            return
        }
        stream = newStream
        Task {
            do {
                try await newStream.startCapture()
                capturingFlag = true
                sampleQueue.async { self.streamStartedAt = Date() }
                state = .capturing
                statusMessage = "捕获中：切到要截的页面，先停留 2 秒（等弹窗和切换动画过去）再慢慢向下滑动；滑完回到本 App 点「完成并拼接」"
            } catch {
                handleCaptureError(error)
                cleanupPicker()
                stream = nil
                state = .idle
            }
        }
    }

    func pickerDidCancel() {
        guard state == .waitingPicker else { return }
        cleanupPicker()
        state = .idle
        statusMessage = "已取消共享"
        sampleQueue.async { self.collector?.discard(); self.collector = nil }
    }

    func pickerStartFailed(error: Error) {
        handleCaptureError(error)
        cleanupPicker()
        state = .idle
    }

    func streamDidStop(error: Error) {
        if state == .finishing { return }  // 自己点完成触发的停止，忽略
        let nsError = error as NSError
        // 用户/系统停止共享：已有画面就正常出图，不算失败
        if (nsError.code == -3817 || nsError.code == -3821), state == .capturing {
            statusMessage = "共享已停止，正在拼接…"
            finishCapture()
            return
        }
        handleCaptureError(error)
        cleanupPicker()
        stream = nil
        capturingFlag = false
        if state == .capturing {
            // 中途出错但已有关键帧时仍尝试出图
            finishCapture()
        } else {
            state = .idle
        }
    }

    private func cleanupPicker() {
        let picker = SCContentSharingPicker.shared
        picker.remove(delegate)
        picker.isActive = false
    }
    #endif

    /// 在采样队列处理一帧（节流到约 6fps；只在真正切到后台、
    /// 且过 1.8 秒宽限期后收帧，弹窗/切换动画帧一律丢弃）
    nonisolated func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        // 本方法只在 sampleQueue 上被调用，帧状态都 confined 在该队列
        do {
            guard capturingFlag, appInBackground, Date() >= acceptFramesAfter else { return }
            let now = Date()
            guard now.timeIntervalSince(lastProcessTime) >= 1.0 / 6.0 else { return }
            lastProcessTime = now
            guard sampleBuffer.isValid,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            guard h >= w else { return }  // 只处理竖屏画面
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent),
                  let collector else { return }
            collector.ingest(image: cgImage)
            let frames = collector.totalFrames
            let keys = collector.keyframeCount
            let est = collector.estimatedHeight
            Task { @MainActor in
                self.framesReceived = frames
                self.keyframeCount = keys
                self.estimatedHeight = est
            }
        }
    }

    func finishCapture() {
        guard state == .capturing || state == .waitingPicker else { return }
        state = .finishing
        capturingFlag = false
        statusMessage = "正在拼接…"
        Task {
            #if canImport(ScreenCaptureKit)
            if let stream {
                try? await stream.stopCapture()
                self.stream = nil
            }
            cleanupPicker()
            #endif
            let session: SessionResult? = await withCheckedContinuation { cont in
                sampleQueue.async {
                    let result = self.collector?.finalize(sourceLabel: "实时长截图")
                    cont.resume(returning: result)
                }
            }
            state = .idle
            if let session {
                result = session
                statusMessage = ""
            } else {
                statusMessage = "没有捕获到画面：确认共享后要切到目标页面滑动，再回来点完成"
            }
        }
    }

    func cancelCapture() {
        capturingFlag = false
        Task {
            #if canImport(ScreenCaptureKit)
            if let stream {
                try? await stream.stopCapture()
                self.stream = nil
            }
            cleanupPicker()
            #endif
            sampleQueue.async {
                self.collector?.discard()
                self.collector = nil
            }
            state = .idle
            statusMessage = "已取消本次捕获"
        }
    }

    // MARK: - 导入兜底

    func importVideo(url: URL) {
        guard state == .idle else { return }
        state = .importing
        importProgress = 0
        statusMessage = "正在抽帧拼接录屏…"
        Task {
            do {
                let session = try await ImportPipeline.importVideo(url: url) { [weak self] p in
                    Task { @MainActor in self?.importProgress = p }
                }
                state = .idle
                statusMessage = ""
                result = session
            } catch {
                state = .idle
                statusMessage = "录屏导入失败：\(error.localizedDescription)"
            }
        }
    }

    func importImages(datas: [Data]) {
        guard state == .idle, !datas.isEmpty else { return }
        state = .importing
        statusMessage = "正在拼接 \(datas.count) 张截图…"
        Task {
            let session = await ImportPipeline.importImages(datas: datas)
            state = .idle
            if let session {
                statusMessage = ""
                result = session
            } else {
                statusMessage = "截图拼接失败：请确认选的是同一页面、尺寸一致且有重叠的截图"
            }
        }
    }

    // MARK: - 错误说明

    func recordError(code: Int?, message: String) {
        let text = code.map { "错误码 \($0)：\(message)" } ?? message
        lastErrorText = text
        statusMessage = message
        UserDefaults.standard.set(text, forKey: "lastCaptureError")
    }

    func handleCaptureError(_ error: Error) {
        let nsError = error as NSError
        recordError(code: nsError.code, message: Self.explain(code: nsError.code, fallback: nsError.localizedDescription))
    }

    static func explain(code: Int, fallback: String) -> String {
        switch code {
        case -3801: return "用户拒绝了屏幕共享"
        case -3802: return "捕获启动失败"
        case -3803: return "缺少屏幕录制权限（missingEntitlements）：签名时 com.apple.developer.screen-recording 权限可能被去掉，请改用导入录屏/截图拼接，或换证书重签"
        case -3817: return "用户停止了共享"
        case -3821: return "系统停止了共享"
        case -3824: return "缺少后台模式（missingBackgroundMode）：切到其他 App 后捕获被系统终止"
        default: return fallback
        }
    }
}

#if canImport(ScreenCaptureKit)
/// ScreenCaptureKit 的回调对象。picker/stream 回调转到主线程，
/// 帧回调在采样队列上直接处理。
final class CaptureDelegate: NSObject, SCContentSharingPickerObserver, SCStreamOutput, SCStreamDelegate {
    weak var controller: CaptureController?

    init(controller: CaptureController) {
        self.controller = controller
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker,
                              didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in controller?.pickerDidUpdate(filter: filter) }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in controller?.pickerDidCancel() }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in controller?.pickerStartFailed(error: error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen else { return }
        controller?.processSampleBuffer(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in controller?.streamDidStop(error: error) }
    }
}
#endif
