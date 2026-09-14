import AVFoundation
import Foundation

/// 录制泵：从混音器拉取音频帧并写入写入器。
/// 独立于主线程运行（Task.detached），即使 writer 写入阻塞也不会卡住 UI。
final class PumpController: @unchecked Sendable {
    private let mixer: AudioMixer
    private let stateLock = NSLock()
    private var writer: AssetWriter?
    private var isFinishing = false

    init(mixer: AudioMixer) {
        self.mixer = mixer
    }

    /// 设置/清除写入器引用（主线程调用）
    func setWriter(_ writer: AssetWriter?) {
        stateLock.lock()
        self.writer = writer
        stateLock.unlock()
    }

    /// 设置排空模式（主线程调用）
    func setIsFinishing(_ flag: Bool) {
        stateLock.lock()
        isFinishing = flag
        stateLock.unlock()
    }

    private var finishing: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isFinishing
    }

    /// 泵主循环：混音 → 写入。isFinishing 时逐帧排空后退出。
    ///
    /// 注意：排空阶段必须忽略取消。停止录制时 stopRecording() 会先 setIsFinishing(true)
    /// 再 cancel() 泵任务，若 while 条件依赖 !Task.isCancelled，cancel 会立即打断排空，
    /// 导致 mixer 中最后一批音频帧丢失、停止不完整。因此这里改为：
    /// - finishing：持续排空直到 pullFrame 返回 nil 才 break（即使已被取消）
    /// - 非 finishing 被取消：立即退出（用于重启录制时清理旧泵）
    func run() async {
        // 帧时长（纳秒）：控制游标推进速率贴近实时时钟，避免忙循环抢跑
        let frameDurationNs = UInt64(Double(AudioMixer.frameSize) / Double(AudioMixer.sampleRate) * 1_000_000_000)

        while true {
            if let frame = mixer.pullFrame() {
                writeFrame(frame)
                if finishing {
                    continue
                }
                // 按实时节奏节流：每帧约 21.3ms
                try? await Task.sleep(nanoseconds: frameDurationNs)
            } else if finishing {
                break
            } else {
                if Task.isCancelled {
                    break
                }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    private func writeFrame(_ frame: (buffer: AVAudioPCMBuffer, startSample: Int64)) {
        let pts = CMTime(value: frame.startSample, timescale: CMTimeScale(AudioMixer.sampleRate))
        guard let sb = AudioFormatHelper.makeSampleBuffer(from: frame.buffer, presentationTime: pts) else {
            print("[Pump] makeSampleBuffer 失败, frameLength=\(frame.buffer.frameLength)")
            return
        }
        stateLock.lock()
        let w = writer
        stateLock.unlock()
        w?.append(audio: sb)
    }
}
