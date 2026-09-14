import AVFoundation
import Foundation
import ScreenCaptureKit

/// 录屏/录音功能自检结果
enum DiagnosticItem: String, Identifiable, CaseIterable {
    case screen = "录屏"
    case systemAudio = "系统声音"
    case microphone = "麦克风"
    var id: String { rawValue }
}

enum DiagnosticStatus: Equatable {
    case idle
    case running
    case success
    case failure(String)
}

/// 功能自检引擎：短时启动捕获，验证「能否收到数据」，用于判断录屏/录音功能是否正常。
///
/// - 录屏：ScreenCaptureKit 捕获屏幕画面，收到 ≥1 视频帧 → 正常
/// - 系统声音：ScreenCaptureKit 捕获系统音频，收到 ≥1 音频样本 → 正常
/// - 麦克风：AVAudioEngine inputNode tap，收到 ≥1 音频 buffer → 正常
final class DiagnosticsEngine: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    /// 各检测项的实时状态
    private(set) var statuses: [DiagnosticItem: DiagnosticStatus] = [
        .screen: .idle,
        .systemAudio: .idle,
        .microphone: .idle,
    ]

    /// 状态变化回调（主线程）
    var onUpdate: (() -> Void)?

    private var stream: SCStream?
    private var micEngine: AVAudioEngine?
    private let sampleQueue = DispatchQueue(label: "diagnostics.sample")
    private let stateLock = NSLock()

    /// 当前正在检测的目标（供 sample 回调判断）
    private var currentItem: DiagnosticItem = .screen
    private var receivedSample = false
    private var streamFailed: String?

    private let firstSampleTimeout: TimeInterval = 2.0
    private let settleDelay: TimeInterval = 0.3

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if case .running = statuses[.screen] { return true }
        if case .running = statuses[.systemAudio] { return true }
        if case .running = statuses[.microphone] { return true }
        return false
    }

    func status(_ item: DiagnosticItem) -> DiagnosticStatus {
        stateLock.lock(); defer { stateLock.unlock() }
        return statuses[item] ?? .idle
    }

    func reset() {
        setStatus(.screen, .idle)
        setStatus(.systemAudio, .idle)
        setStatus(.microphone, .idle)
        Task { await notifyUpdate() }
    }

    /// 开始自检（异步，完成后自动结束）。
    func startDiagnostics() {
        guard !isRunning else { return }
        Task.detached { [weak self] in
            guard let self else { return }
            await self.runAll()
        }
    }

    func cancel() {
        Task {
            await self.teardown()
            await self.notifyUpdate()
        }
    }

    // MARK: - 执行流程

    private func runAll() async {
        await runScreenCapture()
        await runSystemAudio()
        await runMicrophone()
        await teardown()
        await notifyUpdate()
    }

    private func runScreenCapture() async {
        await startItem(.screen)
        await startStream(capturesSystemAudio: false, capturesVideo: true)
        let ok = await waitForFirstSample(for: .screen)
        await finishItem(.screen, ok: ok)
        await stopStream()
    }

    private func runSystemAudio() async {
        await startItem(.systemAudio)
        await startStream(capturesSystemAudio: true, capturesVideo: false)
        let ok = await waitForFirstSample(for: .systemAudio)
        await finishItem(.systemAudio, ok: ok)
        await stopStream()
    }

    private func runMicrophone() async {
        await startItem(.microphone)

        let engine = AVAudioEngine()
        micEngine = engine
        let micLock = NSLock()
        var receivedMic = false
        do {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { _, _ in
                micLock.lock()
                receivedMic = true
                micLock.unlock()
            }
            try engine.start()
        } catch {
            setStatus(.microphone, .failure("无法启动麦克风：\(error.localizedDescription)"))
            engine.stop()
            micEngine = nil
            await notifyUpdate()
            return
        }

        let ok = await waitUntil(timeout: firstSampleTimeout) {
            micLock.withLock { receivedMic }
        }
        if ok {
            setStatus(.microphone, .success)
        } else {
            setStatus(.microphone, .failure("麦克风无数据（可能未授权或无输入设备）"))
        }
        engine.stop()
        micEngine = nil
        await notifyUpdate()
    }

    // MARK: - ScreenCaptureKit

    private func startItem(_ item: DiagnosticItem) async {
        beginItem(item)
        setStatus(item, .running)
        await notifyUpdate()
    }

    private func beginItem(_ item: DiagnosticItem) {
        stateLock.lock(); defer { stateLock.unlock() }
        currentItem = item
        receivedSample = false
        streamFailed = nil
    }

    private func startStream(capturesSystemAudio: Bool, capturesVideo: Bool) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else {
                setStreamFailed("未找到可捕获的显示器")
                return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = 64
            config.height = 64
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.capturesAudio = capturesSystemAudio
            config.sampleRate = 48_000
            config.channelCount = 2

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            self.stream = stream
            if capturesVideo {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            }
            if capturesSystemAudio {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            }
            try await stream.startCapture()
        } catch {
            setStreamFailed("启动捕获失败：\(error.localizedDescription)")
        }
    }

    private func stopStream() async {
        guard let stream else { return }
        self.stream = nil
        await withCheckedContinuation { cont in
            stream.stopCapture { _ in
                cont.resume()
            }
        }
    }

    private func finishItem(_ item: DiagnosticItem, ok: Bool) async {
        if let failure = streamFailedValue {
            setStatus(item, .failure(failure))
        } else if ok {
            setStatus(item, .success)
        } else {
            setStatus(item, .failure("未收到数据（可能未授权「屏幕录制」权限）"))
        }
        await notifyUpdate()
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        stateLock.lock()
        let item = currentItem
        switch type {
        case .screen:
            if item == .screen && CMSampleBufferGetImageBuffer(sampleBuffer) != nil {
                receivedSample = true
            }
        case .audio:
            if item == .systemAudio && CMSampleBufferGetNumSamples(sampleBuffer) > 0 {
                receivedSample = true
            }
        default:
            break
        }
        stateLock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        setStreamFailed("捕获异常停止：\(error.localizedDescription)")
    }

    // MARK: - 辅助

    /// 轮询条件直到为 true 或超时
    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
        let start = Date()
        while !condition() {
            if Date().timeIntervalSince(start) > timeout { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return true
    }

    private func waitForFirstSample(for item: DiagnosticItem) async -> Bool {
        // 给 stream 启动留一点时间，然后轮询
        try? await Task.sleep(nanoseconds: UInt64(settleDelay * 1_000_000_000))
        _ = await waitUntil(timeout: firstSampleTimeout) { [weak self] in
            guard let self else { return false }
            return self.hasSampleOrFailure
        }
        return receivedSampleFlag
    }

    private var hasSampleOrFailure: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return receivedSample || streamFailed != nil
    }

    private var streamFailedValue: String? {
        stateLock.lock(); defer { stateLock.unlock() }
        return streamFailed
    }

    private var receivedSampleFlag: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return receivedSample
    }

    private func setStatus(_ item: DiagnosticItem, _ status: DiagnosticStatus) {
        stateLock.lock()
        statuses[item] = status
        stateLock.unlock()
    }

    private func setStreamFailed(_ message: String) {
        stateLock.lock()
        streamFailed = message
        stateLock.unlock()
    }

    private func teardown() async {
        await stopStream()
        if let engine = micEngine {
            engine.stop()
            micEngine = nil
        }
    }

    private func notifyUpdate() async {
        await MainActor.run { onUpdate?() }
    }
}
