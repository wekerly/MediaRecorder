import AVFoundation
import CoreImage
import Foundation

/// 录制编排：Capture（系统音/麦克风）→ Mixer → Writer
@MainActor
final class RecorderCoordinator: ObservableObject {
    enum RecordingMode: String, CaseIterable, Identifiable {
        case audio = "录音"
        case screen = "录屏"
        var id: String { rawValue }
    }

    enum State {
        case idle
        case requestingPermission
        case recording
        case stopping
        case error(String)
    }

    @Published var state: State = .idle
    @Published var mode: RecordingMode = .audio
    /// 是否捕获系统声音（录音/录屏均默认开启）
    @Published var capturesSystemAudio = true
    /// 是否额外捕获麦克风（默认关闭）
    @Published var capturesMic = false
    /// 实时音量（0...1），用于录音声纹/音量指示条
    @Published var liveLevel: Float = 0
    /// 录屏预览帧（最新一帧画面，节流更新）
    @Published var previewImage: CGImage?
    @Published var elapsed: TimeInterval = 0
    @Published var isPaused = false
    @Published var lastOutputURL: URL?
    @Published var permissionMessage: String?

    private let screenEngine = ScreenCaptureEngine()
    private let micEngine = MicCaptureEngine()
    private let mixer = AudioMixer()
    private let pauseState = PauseState()
    /// 音频链路诊断（线程安全计数）
    private let audioDiag = AudioDiagnostics()
    let settings: AppSettings

    private var writer: AssetWriter?
    private var timer: Timer?
    /// 计时基准：记录上次累加时刻，用于按真实时间差累加（替代固定 0.1s 步长）
    private var lastTick: Date?
    private var pumpTask: Task<Void, Never>?
    /// 泵控制器：后台线程混音 → 写入，独立于主线程（writer 阻塞也不卡 UI）
    private lazy var pumpController = PumpController(mixer: mixer)
    /// 视频帧时间锚点（主机时钟秒，仅 sampleQueue 线程访问）
    private var videoAnchorSeconds: Double?
    /// 预览画面节流时间戳（避免每帧都刷新 UI）
    private var lastPreviewUpdate = Date.distantPast

    init(settings: AppSettings) {
        self.settings = settings
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    var isBusy: Bool {
        if case .requestingPermission = state { return true }
        if case .stopping = state { return true }
        return false
    }

    // MARK: - 控制

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    // MARK: - 暂停 / 继续

    func togglePause() {
        guard isRecording else { return }
        if pauseState.isPaused {
            pauseState.resume()
        } else {
            pauseState.pause()
        }
        isPaused = pauseState.isPaused
    }

    func startRecording() {
        guard !isBusy, !isRecording else { return }
        permissionMessage = nil
        state = .requestingPermission

        Task { @MainActor in
            do {
                // 1. 屏幕录制权限（录屏，或录音时捕获系统声音时必需）
                //    CGRequestScreenCaptureAccess 是同步阻塞 API，放后台线程执行，
                //    避免等待系统弹窗响应时主线程（UI）卡死
                let needScreen = (mode == .screen) || capturesSystemAudio
                if needScreen {
                    let granted = await Task.detached {
                        PermissionManager.shared.requestScreenRecording()
                    }.value
                    if !granted, PermissionManager.shared.screenRecordingStatus != .granted {
                        permissionMessage = "请先在「系统设置 → 隐私与安全性 → 屏幕录制」中勾选本 App，然后重新点击录制。"
                        state = .idle
                        return
                    }
                }

                // 2. 麦克风权限（带 6 秒超时，避免系统弹窗不出现时永久挂起）
                if capturesMic {
                    let granted = try await withTimeout(6) {
                        await PermissionManager.shared.requestMicAccess()
                    }
                    guard granted else {
                        permissionMessage = "未获得麦克风权限，请在「系统设置 → 隐私与安全性 → 麦克风」中开启。"
                        state = .idle
                        return
                    }
                }

                try await startEngine()
            } catch TimeoutError.timedOut {
                permissionMessage = "等待系统授权响应超时，请检查是否弹出授权窗口；若未弹出，请在「系统设置 → 隐私与安全性」中手动开启本 App 权限后重试。"
                state = .idle
            } catch {
                state = .error(error.localizedDescription)
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        pumpController.setIsFinishing(true)
        state = .stopping

        Task { @MainActor in
            // 兜底：任何一步挂起超过 12 秒，强制结束（停计时器、恢复 UI）
            let watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard let self else { return }
                if case .stopping = self.state {
                    print("[stopRecording] watchdog: 强制结束")
                    self.handleFinish(.success(()))
                }
            }

            // 1. 先停止捕获，阻止新数据进入 mixer（stop 内部有 3 秒保险）
            await screenEngine.stop()
            micEngine.stop()

            // 2. 排空：pump 处理完 mixer 剩余数据后退出（此时无新 push，必定能排空）
            pumpTask?.cancel()
            if let pump = pumpTask {
                await pump.value
            }
            pumpTask = nil

            // 3. 结束写入
            let theWriter = writer
            writer = nil
            theWriter?.finish { [weak self] result in
                Task { @MainActor in
                    watchdog.cancel()
                    self?.handleFinish(result)
                }
            }
        }
    }

    // MARK: - 内部

    private func startEngine() async throws {
        // 输出路径（使用用户配置）
        let fm = FileManager.default
        let dir = settings.outputDirectoryURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let needSystem = capturesSystemAudio
        let needMic = capturesMic
        let needVideo = (mode == .screen)
        videoAnchorSeconds = nil
        pauseState.reset()
        isPaused = false
        liveLevel = 0
        // 混音器须在回调挂载前重置，防止 startCapture 期间早期样本落到旧时间轴
        mixer.reset()

        // 回调 → 混音器（须在 startCapture 之前挂上，避免丢样本）
        screenEngine.onAudioSample = { [weak self] sampleBuffer in
            guard let self else { return }
            let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            // 暂停期间丢弃样本，恢复后时间轴自动压缩暂停段
            guard let adjusted = self.pauseState.adjusted(seconds) else { return }
            guard let pcm = AudioFormatHelper.makePCMBuffer(from: sampleBuffer) else {
                self.audioDiag.recordMakePCMFailure()
                return
            }
            self.audioDiag.recordSystemPush()
            self.mixer.pushSystem(buffer: pcm, seconds: adjusted)
        }

        // 视频帧 → writer（PTS 以首帧为锚点归零，保证单调递增）
        screenEngine.onVideoSample = { [weak self] sampleBuffer in
            guard let self, let writer = self.writer else { return }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let ptsSeconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            guard let adjusted = self.pauseState.adjusted(ptsSeconds) else { return }
            if self.videoAnchorSeconds == nil {
                self.videoAnchorSeconds = adjusted
            }
            guard let anchor = self.videoAnchorSeconds else { return }
            let relative = adjusted - anchor
            guard relative >= 0 else { return }
            let time = CMTime(seconds: relative, preferredTimescale: 600)
            writer.append(video: pixelBuffer, at: time)
            self.updatePreview(pixelBuffer)
        }

        // 麦克风回调 → 混音器
        micEngine.onAudio = { [weak self] buffer, time in
            guard let self else { return }
            let seconds: Double
            if time.hostTime != 0 {
                var info = mach_timebase_info_data_t()
                mach_timebase_info(&info)
                seconds = Double(time.hostTime) * Double(info.numer) / Double(info.denom) / 1_000_000_000
            } else {
                seconds = CACurrentMediaTime()
            }
            guard let adjusted = self.pauseState.adjusted(seconds) else { return }
            self.audioDiag.recordMicPush()
            self.mixer.pushMic(buffer: buffer, hostSeconds: adjusted)
        }

        // 提前生成输出 URL（供失败时清理残留文件）
        let date = DateFormatter()
        date.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = date.string(from: Date())
        let prefix = needVideo ? "录屏" : "录音"
        let ext = needVideo ? "mp4" : "m4a"
        let url = dir.appendingPathComponent("\(prefix)-\(stamp).\(ext)")

        do {
            // 启动捕获（先启动以获取屏幕尺寸；带 10 秒超时，防止 startCapture 挂起）
            if needSystem || needVideo {
                do {
                    try await withTimeout(10) {
                        try await self.screenEngine.start(capturesSystemAudio: needSystem, capturesVideo: needVideo)
                    }
                } catch TimeoutError.timedOut {
                    throw NSError(
                        domain: "RecorderCoordinator",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "启动屏幕捕获超时，请检查「系统设置 → 隐私与安全性 → 屏幕录制」中本 App 是否已勾选，然后重试。"]
                    )
                }
            }

            // 创建写入器：录屏 → mp4 + 视频轨道；仅录音 → m4a
            let videoSize: CGSize? = needVideo ? screenEngine.capturedSize : nil
            let writer = try AssetWriter(outputURL: url, videoSize: videoSize)
            self.writer = writer
            lastOutputURL = url

            if needMic {
                try micEngine.start()
            }
        } catch {
            // 启动失败：无条件停止屏幕捕获（stop 对 nil stream 安全，覆盖超时/部分启动场景），
            // 避免 stream 泄漏导致后续录制无法重新启动
            await screenEngine.stop()
            micEngine.stop()
            self.writer = nil
            lastOutputURL = nil
            // 删除启动失败时可能留下的空/损坏文件
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }

        // 泵：后台线程混音 → 写入（独立于主线程；即使 writer 写入阻塞也不会卡住 UI）
        // 先确保上一次的泵已完全退出，避免两个泵并发写同一 writer
        pumpTask?.cancel()
        if let oldPump = pumpTask {
            await oldPump.value
        }
        pumpTask = nil
        pumpController.setWriter(writer)
        pumpController.setIsFinishing(false)
        pumpTask = Task.detached(priority: .userInitiated) { [pumpController] in
            await pumpController.run()
        }

        // 计时：按真实时间差累加（Timer 触发间隔不精确，固定 0.1 步长会越走越慢）
        elapsed = 0
        timer?.invalidate()
        timer = nil
        lastTick = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                let delta = now.timeIntervalSince(self.lastTick ?? now)
                self.lastTick = now
                // 仅在录制中且未暂停时累加；delta 钳制到 [0, 1] 防止异常跳变
                if self.isRecording && !self.isPaused {
                    self.elapsed += min(max(delta, 0), 1.0)
                }
                // 更新实时音量（声纹/音量指示条）
                self.liveLevel = self.mixer.takeRecentPeak()
            }
        }
        state = .recording
    }

    /// 更新录屏预览画面（节流，约 10fps，避免每帧刷新 UI 造成卡顿）
    private func updatePreview(_ pixelBuffer: CVPixelBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastPreviewUpdate) >= 0.1 else { return }
        lastPreviewUpdate = now

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext()
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        Task { @MainActor in
            self.previewImage = cgImage
        }
    }

    private func handleFinish(_ result: Result<Void, Error>) {
        // 幂等：看门狗强制结束后再收到 writer 回调时直接忽略
        guard case .stopping = state else { return }
        timer?.invalidate()
        timer = nil
        lastTick = nil
        switch result {
        case .success:
            state = .idle
            // 录音模式：额外导出 MP3 副本（保留原 .m4a）
            if mode == .audio, let url = lastOutputURL {
                Task { [weak self] in
                    await self?.exportToMP3(from: url)
                }
            }
        case .failure(let error):
            state = .error(error.localizedDescription)
        }
        let line = "[RecorderCoordinator] 结束录制, 系统音推送=\(audioDiag.systemPushes) makePCM失败=\(audioDiag.makePCMFailures) 麦克风推送=\(audioDiag.micPushes), \(mixer.diagnosticsString())"
        print(line)
        audioDiag.reset()
        elapsed = 0
        liveLevel = 0
        previewImage = nil
        lastPreviewUpdate = .distantPast
        pumpController.setWriter(nil)
        isPaused = false
        pauseState.reset()
    }

    /// 把录音产生的 .m4a 转码为 .mp3（保留原文件），成功后更新 lastOutputURL 指向 .mp3。
    /// 使用 LAME 编码器（AVAssetExportSession 不支持 MP3，macOS 26 已移除系统 MP3 编码器）。
    /// 标 nonisolated：不参与 @MainActor 类的元数据推断。
    /// 方法内通过 MainActor.run 回主线程更新 @Published 属性。
    private nonisolated func exportToMP3(from m4aURL: URL) async {
        let mp3URL = m4aURL.deletingPathExtension().appendingPathExtension("mp3")
        // 已存在同名 mp3 则跳过（幂等）
        if FileManager.default.fileExists(atPath: mp3URL.path) {
            await MainActor.run { self.lastOutputURL = mp3URL }
            return
        }

        // 转码是同步阻塞操作，放到后台线程执行，避免卡主线程
        do {
            try await Task.detached(priority: .utility) {
                try MP3Encoder.encode(sourceURL: m4aURL, outputURL: mp3URL)
            }.value
            print("[exportToMP3] 转码成功: \(mp3URL.lastPathComponent)")
            await MainActor.run { self.lastOutputURL = mp3URL }
        } catch {
            print("[exportToMP3] 转码失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 超时工具

    private enum TimeoutError: Error {
        case timedOut
    }

    /// 带超时的异步操作：seconds 秒内未完成则抛 TimeoutError。
    /// 注意：不能使用 TaskGroup —— 组返回前会隐式等待所有子任务结束，
    /// 而系统 API（如权限弹窗）挂起时不可取消，会导致超时失效。这里改用
    /// continuation 直接强制 resume，底层任务即使挂起也会被放弃。
    private func withTimeout<T>(_ seconds: TimeInterval, _ operation: @escaping () async throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            let lock = NSLock()
            var resumed = false
            let task = Task {
                do {
                    let value = try await operation()
                    lock.withLock {
                        if !resumed {
                            resumed = true
                            cont.resume(returning: value)
                        }
                    }
                } catch {
                    lock.withLock {
                        if !resumed {
                            resumed = true
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                task.cancel()
                lock.withLock {
                    if !resumed {
                        resumed = true
                        cont.resume(throwing: TimeoutError.timedOut)
                    }
                }
            }
        }
    }
}

/// 音频链路诊断计数（线程安全）
private final class AudioDiagnostics {
    private let lock = NSLock()
    private var _systemPushes = 0
    private var _makePCMFailures = 0
    private var _micPushes = 0

    var systemPushes: Int {
        lock.lock(); defer { lock.unlock() }
        return _systemPushes
    }
    var makePCMFailures: Int {
        lock.lock(); defer { lock.unlock() }
        return _makePCMFailures
    }
    var micPushes: Int {
        lock.lock(); defer { lock.unlock() }
        return _micPushes
    }

    func recordSystemPush() {
        lock.lock(); defer { lock.unlock() }
        _systemPushes += 1
    }
    func recordMakePCMFailure() {
        lock.lock(); defer { lock.unlock() }
        _makePCMFailures += 1
    }
    func recordMicPush() {
        lock.lock(); defer { lock.unlock() }
        _micPushes += 1
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        _systemPushes = 0
        _makePCMFailures = 0
        _micPushes = 0
    }
}
