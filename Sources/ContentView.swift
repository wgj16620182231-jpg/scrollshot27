import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers

struct ImportedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("import-\(UUID().uuidString).mov")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return ImportedMovie(url: dest)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var controller: CaptureController
    @State private var showVideoPicker = false
    @State private var showImagePicker = false
    @State private var videoItem: PhotosPickerItem?
    @State private var imageItems: [PhotosPickerItem] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    liveCaptureSection
                    fallbackSection
                    privacyNote
                }
                .padding()
            }
            .navigationTitle("滚动长截图")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink("诊断") { DiagnosticsView() }
                }
            }
        }
        .fullScreenCover(item: $controller.result) { session in
            ResultView(session: session)
        }
        .photosPicker(isPresented: $showVideoPicker, selection: $videoItem, matching: .videos)
        .photosPicker(isPresented: $showImagePicker, selection: $imageItems,
                      maxSelectionCount: 50, matching: .images)
        .onChange(of: videoItem) { _, item in
            guard let item else { return }
            videoItem = nil
            Task {
                if let movie = try? await item.loadTransferable(type: ImportedMovie.self) {
                    controller.importVideo(url: movie.url)
                } else {
                    controller.statusMessage = "读取录屏失败，请换一段试试"
                }
            }
        }
        .onChange(of: imageItems) { _, items in
            guard !items.isEmpty else { return }
            imageItems = []
            Task {
                var datas: [Data] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        datas.append(data)
                    }
                }
                controller.importImages(datas: datas)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("手动滑动，自动拼长图")
                .font(.title2.bold())
            Text("自动识别顶栏和底栏，只保留一份；中间内容无缝拼接。纯本地处理，不联网、不上传。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var liveCaptureSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("实时长截图").font(.headline)
            Text("1. 先打开要截的页面，停在起始位置\n2. 回到这里点开始，在系统弹窗里选「共享整个屏幕」\n3. 切回目标页面，停留 2 秒后慢慢向下滑动\n4. 滑完回到本 App，点「完成并拼接」")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if controller.state == .capturing || controller.state == .waitingPicker
                || controller.state == .finishing {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已捕获关键帧：\(controller.keyframeCount)（共处理 \(controller.framesReceived) 帧）")
                    Text("估计长图高度：\(controller.estimatedHeight) px")
                    if !controller.statusMessage.isEmpty {
                        Text(controller.statusMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

                Button {
                    controller.finishCapture()
                } label: {
                    Text("完成并拼接").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.state != .capturing)

                Button(role: .destructive) {
                    controller.cancelCapture()
                } label: {
                    Text("取消本次捕获").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    controller.startCapture()
                } label: {
                    Label("开始实时长截图", systemImage: "rectangle.stack.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.state != .idle)
                if !controller.statusMessage.isEmpty {
                    Text(controller.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private var fallbackSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("兜底入口").font(.headline)
            Text("如果实时捕获因签名权限不可用，用系统录屏录下滑动过程再导入，或连续截几张有重叠的截图导入拼接。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if controller.state == .importing {
                ProgressView(value: controller.importProgress) {
                    Text(controller.statusMessage).font(.footnote)
                }
            }
            Button {
                showVideoPicker = true
            } label: {
                Label("导入录屏视频拼接", systemImage: "video")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(controller.state != .idle)

            Button {
                showImagePicker = true
            } label: {
                Label("导入多张截图拼接", systemImage: "photo.on.rectangle.angled")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(controller.state != .idle)
        }
        .padding()
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
    }

    private var privacyNote: some View {
        Text("说明：本 App 不联网、无账号、无广告，画面只在本机拼接。签名时请不要修改 Bundle ID（com.wgj.scrollshot），否则屏幕录制权限可能失效。")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}
