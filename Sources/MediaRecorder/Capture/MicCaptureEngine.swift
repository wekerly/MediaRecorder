import AVFoundation

/// 麦克风捕获：通过 AVAudioEngine inputNode 的 tap 获取 PCM buffer
final class MicCaptureEngine {
    private let engine = AVAudioEngine()
    private var tapInstalled = false

    /// 麦克风音频回调（线程：engine 内部 IO 线程）
    var onAudio: ((AVAudioPCMBuffer, AVAudioTime) -> Void)?

    var isRunning: Bool { engine.isRunning }

    func start() throws {
        guard !engine.isRunning else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, time in
            self?.onAudio?(buffer, time)
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // 启动失败：卸载已安装的 tap，避免下次 start 重复 installTap 崩溃
            input.removeTap(onBus: 0)
            tapInstalled = false
            throw error
        }
    }

    func stop() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
    }
}
