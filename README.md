# 滚动长截图（ScrollShot）

iOS 27 签名版长截图工具：手动滑动，自动识别固定顶栏/底栏，自动拼接成长图。
纯本地处理，不联网、不上传、无账号、无广告。

- 显示名：滚动长截图
- Bundle ID：`com.wgj.scrollshot`（签名时不要改，否则屏幕录制权限可能失效）
- 版本：1.1.0，最低 iOS 27.0，仅 iPhone 竖屏

## 功能

1. **实时长截图**：用 iOS 27 ScreenCaptureKit 共享整个屏幕，切到目标 App 手动
   向下滑动，App 在后台收帧、选关键帧、识别固定顶/底栏并拼接；接缝可能
   缺失处会在结果页明确标出。
2. **兜底导入**：导入一段系统录屏抽帧拼接，或导入多张有重叠的截图拼接
   （防签名把 `com.apple.developer.screen-recording` 权限签掉时实时捕获不可用）。
3. **结果页**：预览、顶/底栏像素级微调、保存到相册、分享；超长图分条
   渲染（mmap 画布），高度上限约 60000px。
4. **诊断页**：iOS 版本、Bundle ID、共享选择器可用性、描述文件中屏幕录制
   权限、上次错误码中文解释、帧数与识别的顶/底栏高度，可截图回传。

## 拼接算法

帧降采样为宽 180px 灰度剖面（裁掉滚动条边缘），行 MAD 匹配估计垂直偏移
（带置信度），固定带行不参与偏移估计；多帧行对比识别固定顶/底栏。
合成测试见 `tests/test_stitch.py`（与 Swift 同逻辑），结果见 `tests/RESULTS.txt`。

## 编译

XcodeGen 生成工程，Codemagic 云编译未签名 IPA（ad-hoc codesign 嵌入
entitlements）。产物 `ScrollShot-unsigned-v1.1.0.ipa`，用自己的证书签名安装。

注意：ScreenCaptureKit 只在 iOS 27 真机 SDK 中，模拟器构建会走兜底入口。
真机行为（尤其是证书能否保留 screen-recording 权限）需实机验证。
