import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// ScreenCaptureKit 封装：捕获系统音频 + 可选屏幕画面
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "screen.capture.sample")

    /// 系统音频 PCM buffer 回调（线程：sampleQueue）
    var onAudioSample: ((CMSampleBuffer) -> Void)?

    /// 视频帧回调（线程：sampleQueue）
    var onVideoSample: ((CMSampleBuffer) -> Void)?

    /// 流异常停止回调
    var onError: ((Error) -> Void)?

    var isRunning: Bool { stream != nil }

    /// 当前捕获的显示器尺寸（start 成功后有效）
    private(set) var capturedSize: CGSize = .zero

    /// 启动捕获。
    /// - capturesSystemAudio: 是否输出系统音频
    /// - capturesVideo: 是否输出屏幕画面
    func start(capturesSystemAudio: Bool, capturesVideo: Bool, frameRate: Int = 30) async throws {
        guard stream == nil else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(
                domain: "ScreenCaptureEngine",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未找到可捕获的显示器"]
            )
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = SCStreamConfiguration()
        config.width = Int(display.width)
        config.height = Int(display.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        config.showsCursor = true
        config.capturesAudio = capturesSystemAudio
        config.sampleRate = 48_000
        config.channelCount = 2
        config.queueDepth = 6
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        // 尽早持有：若 startCapture 挂起/失败，外部也能通过 stop() 清理，避免泄漏
        self.stream = stream
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            if capturesVideo {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            }
            try await stream.startCapture()
            // 等待期间外部可能已调用 stop()（超时清理），此时不要重新接管
            if self.stream === stream {
                capturedSize = CGSize(width: display.width, height: display.height)
            }
        } catch {
            self.stream = nil
            try? await stream.stopCapture() // 尽力停止，避免资源泄漏
            throw error
        }
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        await withCheckedContinuation { cont in
            let lock = NSLock()
            var resumed = false
            stream.stopCapture { _ in
                lock.lock()
                if !resumed {
                    resumed = true
                    cont.resume()
                }
                lock.unlock()
            }
            // 保险：3 秒后若 completion handler 仍未触发，强制 resume，避免永久挂起
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                lock.lock()
                if !resumed {
                    resumed = true
                    cont.resume()
                }
                lock.unlock()
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio:
            onAudioSample?(sampleBuffer)
        case .screen:
            onVideoSample?(sampleBuffer)
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
