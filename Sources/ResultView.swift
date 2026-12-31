import SwiftUI
import Photos

struct ResultView: View {
    let session: SessionResult
    @Environment(\.dismiss) private var dismiss

    @State private var plan: StitchPlan
    @State private var topBand: Double
    @State private var bottomBand: Double
    @State private var preview: UIImage?
    @State private var isRendering = false
    @State private var message = ""
    @State private var shareURL: URL?
    @State private var showShare = false
    @State private var refreshTask: Task<Void, Never>?

    init(session: SessionResult) {
        self.session = session
        _plan = State(initialValue: session.plan)
        _topBand = State(initialValue: Double(session.plan.topBand))
        _bottomBand = State(initialValue: Double(session.plan.bottomBand))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("\(session.sourceLabel) · \(plan.width) × \(plan.height) px · \(session.frameURLs.count) 个关键帧")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if !plan.warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("接缝提醒", systemImage: "exclamationmark.triangle.fill")
                                .font(.subheadline.bold())
                                .foregroundStyle(.orange)
                            ForEach(plan.warnings, id: \.self) { warning in
                                Text("• \(warning)").font(.footnote)
                            }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    }

                    previewSection
                    trimSection

                    if isRendering {
                        ProgressView("正在生成全分辨率长图…")
                    }
                    if !message.isEmpty {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        Button {
                            saveToPhotos()
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isRendering)

                        Button {
                            share()
                        } label: {
                            Label("分享", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isRendering)
                    }
                }
                .padding()
            }
            .navigationTitle("长截图结果")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showShare) {
                if let shareURL {
                    ShareSheet(items: [shareURL])
                }
            }
            .task { await refreshPreview() }
        }
    }

    private var previewSection: some View {
        Group {
            if let preview {
                ScrollView([.vertical, .horizontal]) {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: 520)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView("正在生成预览…")
                    .frame(maxWidth: .infinity, minHeight: 200)
            }
        }
    }

    private var trimSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("顶/底栏微调").font(.headline)
            Text("自动识别：顶栏 \(session.plan.topBand) px，底栏 \(session.plan.bottomBand) px。如果顶栏或底栏在长图里重复出现，把对应数值调大；如果内容被切掉，调小。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                Text("顶栏").frame(width: 44, alignment: .leading)
                Slider(value: $topBand, in: 0...Double(session.frameHeight) * 0.35, step: 1)
                Text("\(Int(topBand)) px").frame(width: 76, alignment: .trailing)
                    .font(.footnote.monospacedDigit())
            }
            HStack {
                Text("底栏").frame(width: 44, alignment: .leading)
                Slider(value: $bottomBand, in: 0...Double(session.frameHeight) * 0.35, step: 1)
                Text("\(Int(bottomBand)) px").frame(width: 76, alignment: .trailing)
                    .font(.footnote.monospacedDigit())
            }
            Button("恢复自动识别") {
                topBand = Double(session.plan.topBand)
                bottomBand = Double(session.plan.bottomBand)
                scheduleRefresh()
            }
            .font(.footnote)
        }
        .onChange(of: topBand) { _, _ in scheduleRefresh() }
        .onChange(of: bottomBand) { _, _ in scheduleRefresh() }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await refreshPreview()
        }
    }

    private func refreshPreview() async {
        let top = Int(topBand)
        let bottom = Int(bottomBand)
        let session = self.session
        let (newPlan, image) = await Task.detached(priority: .userInitiated) {
            let plan = (top == session.plan.topBand && bottom == session.plan.bottomBand)
                ? session.plan
                : StitchEngine.makePlan(profiles: session.profiles,
                                        frameWidth: session.frameWidth,
                                        frameHeight: session.frameHeight,
                                        manualTop: top, manualBottom: bottom,
                                        refinedOffsetsPx: session.refinedOffsetsPx)
            let image = LongImageRenderer.renderPreview(session: session, plan: plan)
            return (plan, image)
        }.value
        plan = newPlan
        preview = image
    }

    private func renderFullImage() async -> URL? {
        isRendering = true
        defer { isRendering = false }
        let session = self.session
        let plan = self.plan
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("滚动长截图-\(Int(Date().timeIntervalSince1970)).png")
        let ok = await Task.detached(priority: .userInitiated) {
            LongImageRenderer.renderToFile(session: session, plan: plan, outputURL: url)
        }.value
        return ok ? url : nil
    }

    private func saveToPhotos() {
        Task {
            guard let url = await renderFullImage() else {
                message = "生成长图失败，可能是图片太长内存不足，请缩短滚动范围重试"
                return
            }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                message = "没有相册写入权限，请在系统设置里允许后重试，或用分享保存"
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    let request = PHAssetCreationRequest.forAsset()
                    request.addResource(with: .photo, fileURL: url, options: options)
                }
                message = "已保存到相册（\(plan.width) × \(plan.height) px）"
            } catch {
                message = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    private func share() {
        Task {
            guard let url = await renderFullImage() else {
                message = "生成长图失败，可能是图片太长内存不足，请缩短滚动范围重试"
                return
            }
            shareURL = url
            showShare = true
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
