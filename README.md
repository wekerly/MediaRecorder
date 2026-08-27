# MediaRecorder

macOS 录音/录屏工具：录制**系统声音** + **麦克风声音**（可分别开关、可混合），可选录制**屏幕画面**（H.264）。

- 仅录音：输出 AAC 编码 `.m4a`
- 录屏：输出 H.264 + AAC 编码 `.mp4`

## 技术架构

```
SwiftUI UI ──► RecorderCoordinator（编排）
                 ├── ScreenCaptureKit  SCStream → 系统音频 PCM + 屏幕画面
                 ├── AVAudioEngine     inputNode tap → 麦克风 PCM
                 ├── AudioMixer        手动混音（48kHz/2ch 时间轴对齐）
                 └── AVAssetWriter     H.264/AAC 编码 → .mp4 / .m4a
```

- 系统音频与屏幕画面：`ScreenCaptureKit`（macOS 13+），无需虚拟声卡
- 麦克风：`AVAudioEngine` 独立通道，便于单独开关与混音
- 混音：自定义 48kHz 时间轴对齐混合器（基于主机时钟秒对齐，削波保护）
- 录屏：硬件 H.264 编码（`AVVideoProfileLevelH264HighAutoLevel`），视频 PTS 以首帧为锚点归零保证单调；音频 48kHz 采样轴从 0 起始，音画天然对齐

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

1. 首次启动，在「系统设置 → 隐私与安全性」中为 App 开启 **屏幕录制**（系统音/画面必需）与 **麦克风** 权限（点界面上的「去授权」按钮会直接弹出系统授权框）
2. 选择录制范围（系统音 / 麦克风 / 两者），需要画面时打开「录制屏幕画面」
3. 点击红色录制按钮开始，再次点击停止
4. 文件保存在 `~/Movies/MediaRecorder/`

## 已知限制（当前版本）

- 画面为**全屏捕获**（当前主显示器），尚未支持窗口/区域选择
- 屏幕录制权限被 TCC 强制要求（系统音频捕获也不例外，Apple 限制）
- 纯 `swift run` 运行时因缺少 App bundle 会导致麦克风权限请求异常，请用 `.app` 方式运行

## 目录结构

```
Sources/MediaRecorder/
├── MediaRecorderApp.swift          # 入口
├── Permission/PermissionManager.swift
├── Capture/ScreenCaptureEngine.swift   # ScreenCaptureKit 系统音频 + 画面
├── Capture/MicCaptureEngine.swift      # AVAudioEngine 麦克风
├── Audio/AudioFormatHelper.swift       # 采样率转换 / SampleBuffer 互转
├── Audio/AudioMixer.swift              # 时间轴对齐混音
├── Recording/AssetWriter.swift         # AVAssetWriter 封装（H.264/AAC）
├── Recording/RecorderCoordinator.swift # 录制编排
└── Views/ContentView.swift             # SwiftUI 界面
```
# MediaRecorder
# MediaRecorder
