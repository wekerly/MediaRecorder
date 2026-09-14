import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var coordinator: RecorderCoordinator
    @EnvironmentObject private var settings: AppSettings
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 22) {
            // 顶部：标题 + 右上角设置入口
            header

            // 录制模式：录音 / 录屏
            Picker("录制模式", selection: $coordinator.mode) {
                ForEach(RecorderCoordinator.RecordingMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(coordinator.isBusy || coordinator.isRecording)

            // 音频源选项
            audioSourceOptions

            // 录制预览区（录屏显示画面 / 录音显示声纹）
            previewArea

            recordButton
                .padding(.vertical, 6)

            statusArea
        }
        .padding(28)
        .frame(width: 480)
        .sheet(isPresented: $showSettings) {
            SettingsSheet()
        }
    }

    // MARK: - 顶部标题 + 设置入口

    private var header: some View {
        ZStack {
            VStack(spacing: 4) {
                Text("MediaRecorder")
                    .font(.system(size: 22, weight: .bold))
                Text("录制系统声音与麦克风")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16))
                }
                .buttonStyle(.borderless)
                .help("设置：存储路径与功能检测")
            }
        }
    }

    // MARK: - 音频源选项

    private var audioSourceOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("音频来源")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            // 系统音：固定开启，不可编辑
            HStack(spacing: 6) {
                Image(systemName: "checkmark.square.fill")
                    .foregroundStyle(Color.accentColor)
                Text("系统音")
            }
            .font(.callout)
            // 麦克风：可勾选
            Toggle("麦克风", isOn: $coordinator.capturesMic)
                .toggleStyle(.checkbox)
                .disabled(coordinator.isBusy || coordinator.isRecording)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
    }

    // MARK: - 录制预览区

    // MARK: - 录制预览区

    @ViewBuilder
    private var previewArea: some View {
        VStack {
            if coordinator.mode == .screen {
                screenPreview
            } else {
                levelMeter
            }
        }
        .frame(height: 160)
        .frame(maxWidth: .infinity)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
    }

    /// 录屏预览：显示最新捕获的画面，未录制时空白
    @ViewBuilder
    private var screenPreview: some View {
        if let image = coordinator.previewImage {
            Image(decorative: image, scale: 1.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .cornerRadius(6)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "video")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                Text(coordinator.isRecording ? "等待画面…" : "开始录屏后在此预览")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// 录音声纹/音量指示条
    private var levelMeter: some View {
        VStack(spacing: 12) {
            if coordinator.isRecording {
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(0..<32, id: \.self) { i in
                        levelBar(index: i)
                    }
                }
                .frame(height: 80)
                .animation(.linear(duration: 0.08), value: coordinator.liveLevel)
                Text("正在录音 · 声纹")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Spacer()
                Image(systemName: "waveform")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                Text("开始录音后在此显示声纹")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
        }
    }

    /// 单根声纹柱：高度随音量变化（带随机感让波形更自然）
    private func levelBar(index: Int) -> some View {
        let base = min(max(coordinator.liveLevel, 0), 1.0)
        // 用 index 做相位偏移，让柱子高低错落
        let phase = Float((index * 7) % 10) / 10.0
        let variation = (sin(phase * .pi * 2) + 1) / 2
        let height = max(0.06, min(1.0, base * 1.6 + variation * 0.08 * base))
        return RoundedRectangle(cornerRadius: 1.5)
            .fill(Color.accentColor)
            .frame(width: 5)
            .frame(height: CGFloat(height) * 80, alignment: .bottom)
    }

    // MARK: - 录制按钮

    private var recordButton: some View {
        HStack(spacing: 28) {
            // 暂停 / 继续（录制中显示）
            if coordinator.isRecording {
                Button(action: { coordinator.togglePause() }) {
                    ZStack {
                        Circle()
                            .fill(Color.clear)
                            .frame(width: 56, height: 56)
                        Circle()
                            .stroke(Color.orange, lineWidth: 4)
                            .frame(width: 56, height: 56)
                        Image(systemName: coordinator.isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.orange)
                    }
                }
                .buttonStyle(.plain)
                .help(coordinator.isPaused ? "继续录制" : "暂停录制")
            }

            // 开始 / 停止
            Button(action: { coordinator.toggleRecording() }) {
                ZStack {
                    Circle()
                        .fill(coordinator.isRecording ? Color.clear : Color.red)
                        .frame(width: 76, height: 76)
                    Circle()
                        .stroke(coordinator.isRecording ? Color.red : Color.clear, lineWidth: 5)
                        .frame(width: 76, height: 76)
                    if coordinator.isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.red)
                            .frame(width: 30, height: 30)
                    } else {
                        Circle()
                            .fill(.white)
                            .frame(width: 28, height: 28)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isBusy)
            .help(coordinator.isRecording ? "停止录制" : "开始录制")
        }
        .frame(height: 76)
    }

    // MARK: - 状态区

    @ViewBuilder
    private var statusArea: some View {
        if case .requestingPermission = coordinator.state {
            Text("正在请求系统授权，请留意弹出的权限窗口…")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if coordinator.isRecording || (coordinator.isBusy && !coordinator.isRecording) {
            VStack(spacing: 4) {
                Text(timeString(coordinator.elapsed))
                    .font(.system(size: 38, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(coordinator.isRecording ? Color.primary : Color.secondary)
                if coordinator.isPaused {
                    Text("已暂停")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
        } else if let msg = coordinator.permissionMessage {
            Text(msg)
                .font(.callout)
                .foregroundStyle(.orange)
                .multilineTextAlignment(.center)
        } else if case .error(let e) = coordinator.state {
            Text(e)
                .font(.callout)
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
        }

        if let url = coordinator.lastOutputURL, !coordinator.isRecording, coordinator.state.isIdle {
            HStack(spacing: 8) {
                Text(url.lastPathComponent)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .font(.callout)
            }
            .padding(.top, 4)
        }
    }

    // MARK: - 辅助

    private func timeString(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private extension RecorderCoordinator.State {
    var isIdle: Bool {
        if case .idle = self { return true }
        return false
    }
}
