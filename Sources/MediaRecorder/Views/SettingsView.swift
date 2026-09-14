import AppKit
import SwiftUI

/// 设置弹窗：分两个 Tab —— 存储路径 / 功能检测
struct SettingsSheet: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    private enum Tab: String, CaseIterable, Identifiable {
        case path = "存储路径"
        case diagnostics = "功能检测"
        var id: String { rawValue }
    }

    @State private var selectedTab: Tab = .path

    var body: some View {
        VStack(spacing: 0) {
            // 顶部标题 + 关闭
            HStack {
                Text("设置")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 12)

            // Tab 切换
            Picker("", selection: $selectedTab) {
                ForEach(Tab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 24)
            .padding(.bottom, 16)

            // 内容
            Group {
                switch selectedTab {
                case .path:
                    PathSettingsView()
                case .diagnostics:
                    DiagnosticsSettingsView()
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        .frame(width: 520)
    }
}

// MARK: - 存储路径

private struct PathSettingsView: View {
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("录制文件存储路径")
                .font(.callout.weight(.medium))
            HStack(spacing: 8) {
                Text(settings.outputDirectoryURL.path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("更改…") { chooseDirectory() }
                Button("重置默认") { settings.resetToDefault() }
            }
            Text("录音为 .m4a，录屏为 .mp4")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "选择录制文件的存储目录"
        panel.prompt = "选择"

        if !settings.outputDirectoryURL.path.isEmpty {
            let url = settings.outputDirectoryURL
            if FileManager.default.fileExists(atPath: url.path) {
                panel.directoryURL = url
            }
        }

        if panel.runModal() == .OK, let url = panel.url {
            settings.outputDirectoryURL = url
        }
    }
}

// MARK: - 功能检测

private struct DiagnosticsSettingsView: View {
    @StateObject private var diagnostics = DiagnosticsEngine()
    @State private var diagnosticsTick = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("功能检测")
                    .font(.callout.weight(.medium))
                Spacer()
                if diagnostics.isRunning {
                    ProgressView()
                        .controlSize(.small)
                    Text("检测中…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button("开始检测") {
                        diagnostics.reset()
                        diagnostics.startDiagnostics()
                    }
                    Button("重置") { diagnostics.reset() }
                        .buttonStyle(.borderless)
                }
            }

            ForEach(DiagnosticItem.allCases) { item in
                diagnosticRow(item)
            }

            Text("检测会短时启动录制；「系统声音」检测时请播放一段声音，「麦克风」检测时请对着麦克风说话")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
        )
        .onAppear {
            diagnostics.onUpdate = { diagnosticsTick += 1 }
        }
        .id(diagnosticsTick)
    }

    @ViewBuilder
    private func diagnosticRow(_ item: DiagnosticItem) -> some View {
        let status = diagnostics.status(item)
        HStack(spacing: 10) {
            Image(systemName: statusIcon(status))
                .font(.title3)
                .foregroundStyle(statusColor(status))
            Text(item.rawValue)
                .font(.callout)
            Spacer()
            statusText(status)
                .font(.callout)
        }
    }

    private func statusIcon(_ status: DiagnosticStatus) -> String {
        switch status {
        case .idle: return "circle.dashed"
        case .running: return "arrow.triangle.2.circlepath"
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.octagon.fill"
        }
    }

    private func statusColor(_ status: DiagnosticStatus) -> Color {
        switch status {
        case .idle: return .secondary
        case .running: return .orange
        case .success: return .green
        case .failure: return .red
        }
    }

    @ViewBuilder
    private func statusText(_ status: DiagnosticStatus) -> some View {
        switch status {
        case .idle:
            Text("未检测")
                .foregroundStyle(.secondary)
        case .running:
            Text("检测中")
                .foregroundStyle(.orange)
        case .success:
            Text("正常")
                .foregroundStyle(.green)
        case .failure(let msg):
            Text(msg)
                .foregroundStyle(.red)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        }
    }
}
