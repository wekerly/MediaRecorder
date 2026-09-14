# MediaRecorder

macOS 录音/录屏工具：录制**系统声音** + **麦克风声音**（可分别开关、可混合），可选录制**屏幕画面**（H.264）。支持录制中**暂停/继续**、实时画面预览与声纹反馈，输出目录可自定义。

- 仅录音：输出 AAC 编码 `.m4a`，结束后自动额外导出一份 `.mp3`（LAME，保留原文件）
- 录屏：输出 H.264 + AAC 编码 `.mp4`
- 内置**功能检测**：一键自检录屏 / 系统声音 / 麦克风是否正常工作

## 技术架构

```
SwiftUI UI ──► RecorderCoordinator（编排）
                 ├── ScreenCaptureKit  SCStream → 系统音频 PCM + 屏幕画面
                 ├── AVAudioEngine     inputNode tap → 麦克风 PCM
                 ├── PauseState        暂停时段丢弃样本、时间轴压缩
                 ├── AudioMixer        手动混音（48kHz/2ch 时间轴对齐）
                 ├── PumpController    后台线程 混音 → 写入（不阻塞 UI）
                 └── AVAssetWriter     H.264/AAC 编码 → .mp4 / .m4a
                                            └─► MP3Encoder（LAME）→ .mp3（仅录音）
```

- 系统音频与屏幕画面：`ScreenCaptureKit`（macOS 13+），无需虚拟声卡
- 麦克风：`AVAudioEngine` 独立通道，便于单独开关与混音
- 混音：自定义 48kHz 时间轴对齐混合器（基于主机时钟秒对齐，削波保护）
- 录屏：硬件 H.264 编码（`AVVideoProfileLevelH264HighAutoLevel`），视频 PTS 以首帧为锚点归零保证单调；音频 48kHz 采样轴从 0 起始，音画天然对齐
- 暂停：`PauseState` 在暂停期间丢弃样本，恢复后时间轴自动压缩暂停段，成片不留空白
- MP3：`AVAssetExportSession` 不支持 MP3（macOS 26 已移除系统 MP3 编码器），改用内置 LAME（`Vendor/lame`），转码在后台线程执行
- 写入：混音与写入跑在独立后台泵线程，writer 阻塞不影响 UI 响应
- 健壮性：启动捕获 10s 超时、停止流程 12s 看门狗、失败自动停流并清理残留文件、音频链路诊断计数

## 构建与运行

需要 macOS 13+ 与 Xcode 或 Command Line Tools。

```bash
./Scripts/build_app.sh          # 编译 release 并打包 dist/MediaRecorder.app
open dist/MediaRecorder.app     # 运行
```

调试运行（无打包，麦克风权限会受限，仅适合纯系统音测试）：

```bash
swift run
```

### 关于 TCC 权限与签名

macOS 的屏幕录制/麦克风权限绑定到「bundle ID + 签名身份」。若用 ad-hoc 签名（`codesign --sign -`），签名身份不稳定，每次重新编译后权限可能失效，需重新授权。

**解决**：生成一个稳定的本地自签名代码证书（带 Code Signing 扩展用途），用它签名，签名身份稳定，权限长期保留：

```bash
./Scripts/gen_cert.sh           # 生成并导入自签名证书（只需一次）
./Scripts/build_app.sh          # 之后自动用该证书签名
```

首次用新证书签名后需重新授权一次屏幕录制/麦克风，之后即可稳定复用。

## 使用

1. 首次启动，在「系统设置 → 隐私与安全性」中为 App 开启 **屏幕录制**（系统音/画面必需）与 **麦克风** 权限；也可直接点录制，App 会按需逐级申请并给出具体引导
2. 顶部切换模式：**录音** / **录屏**；音频来源中系统音固定开启，按需勾选**麦克风**
3. 点击红色按钮开始，录制中可用左侧橙色按钮**暂停/继续**；录音时显示实时声纹，录屏时显示实时画面预览
4. 再次点击红色按钮停止，状态区显示文件名，点「在 Finder 中显示」可定位文件
5. 右上角齿轮进入**设置**：更改存储路径（默认 `~/Movies/MediaRecorder/`，持久化保存），或在「功能检测」中一键自检录屏 / 系统声音 / 麦克风

## 已知限制（当前版本）

- 画面为**全屏捕获**（当前主显示器），尚未支持窗口/区域选择
- 屏幕录制权限被 TCC 强制要求（系统音频捕获也不例外，Apple 限制）
- 纯 `swift run` 运行时因缺少 App bundle 会导致麦克风权限请求异常，请用 `.app` 方式运行

## 目录结构

```
Sources/MediaRecorder/
├── MediaRecorderApp.swift              # 入口
├── Permission/PermissionManager.swift   # 屏幕录制 / 麦克风权限
├── Capture/ScreenCaptureEngine.swift    # ScreenCaptureKit 系统音频 + 画面
├── Capture/MicCaptureEngine.swift       # AVAudioEngine 麦克风
├── Audio/AudioFormatHelper.swift        # 采样率转换 / SampleBuffer 互转
├── Audio/AudioMixer.swift               # 时间轴对齐混音
├── Audio/MP3Encoder.swift               # LAME MP3 编码
├── Recording/AssetWriter.swift          # AVAssetWriter 封装（H.264/AAC）
├── Recording/RecorderCoordinator.swift  # 录制编排
├── Recording/PauseState.swift           # 暂停时段与时间轴压缩
├── Recording/PumpController.swift       # 后台混音 → 写入泵
├── Settings/AppSettings.swift           # 输出目录等设置（UserDefaults）
├── Diagnostics/DiagnosticsEngine.swift  # 录屏 / 系统音 / 麦克风自检
├── Views/ContentView.swift              # 主界面
└── Views/SettingsView.swift             # 设置面板（存储路径 / 功能检测）
```
