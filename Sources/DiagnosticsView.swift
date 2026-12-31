import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @EnvironmentObject var controller: CaptureController
    @State private var copied = false

    private var rows: [(String, String)] {
        var list: [(String, String)] = [
            ("App 版本", "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))"),
            ("Bundle ID", Bundle.main.bundleIdentifier ?? "未知"),
            ("iOS 版本", UIDevice.current.systemVersion),
            ("设备型号", UIDevice.current.model),
            ("ScreenCaptureKit 共享选择器", controller.pickerAvailable ? "可用" : "不可用"),
            ("描述文件中的屏幕录制权限", Self.provisionScreenRecordingStatus()),
            ("上次捕获错误", controller.lastErrorText.isEmpty ? "无" : controller.lastErrorText),
            ("本次已处理帧数", "\(controller.framesReceived)"),
            ("本次关键帧数", "\(controller.keyframeCount)"),
            ("估计长图高度", "\(controller.estimatedHeight) px"),
        ]
        if let session = controller.result {
            list.append(("最近一次结果", "\(session.sourceLabel)，\(session.plan.width) × \(session.plan.height) px"))
            list.append(("识别顶栏 / 底栏", "\(session.plan.topBand) px / \(session.plan.bottomBand) px"))
            list.append(("接缝警告数", "\(session.plan.warnings.count)"))
        }
        return list
    }

    var body: some View {
        List {
            Section {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.0).font(.footnote).foregroundStyle(.secondary)
                        Text(row.1).font(.subheadline)
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                Text("如果实时捕获用不了，请把这一页截图发回来。重点看「描述文件中的屏幕录制权限」和「上次捕获错误」：如果是权限缺失（-3803），说明签名时权限被去掉，先用导入录屏/截图拼接。")
            }
            Section {
                Button(copied ? "已复制" : "复制诊断信息") {
                    UIPasteboard.general.string = rows.map { "\($0.0)：\($0.1)" }.joined(separator: "\n")
                    copied = true
                }
            }
        }
        .navigationTitle("诊断")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// 解析 embedded.mobileprovision（CMS 签名的 plist），看 Entitlements 里
    /// 是否带 com.apple.developer.screen-recording。
    static func provisionScreenRecordingStatus() -> String {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return "无描述文件 / 未知（未签名或签名工具未嵌入）"
        }
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else {
            return "描述文件无法解析 / 未知"
        }
        let plistData = data[start.lowerBound..<end.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else {
            return "描述文件无 Entitlements / 未知"
        }
        if let value = entitlements["com.apple.developer.screen-recording"] as? Bool {
            return value ? "有（true）" : "有但为 false"
        }
        return "没有（签名时未带上，实时捕获可能报 -3803）"
    }
}
