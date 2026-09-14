import AVFoundation

/// 手动音频混音器：系统音 + 麦克风，按 48kHz 时间轴对齐混合
/// 线程安全：push 可从任意线程调用，pull 由录制泵线程调用
final class AudioMixer {
    static let sampleRate: Double = 48_000
    static let channelCount: AVAudioChannelCount = 2
    static let frameSize: AVAudioFrameCount = 1024

    private struct QueuedBuffer {
        let startSample: Int64
        let buffer: AVAudioPCMBuffer // 已统一为 48k/2ch float32 交错
        var endSample: Int64 { startSample + Int64(buffer.frameLength) }
    }

    private var systemQueue: [QueuedBuffer] = []
    private var micQueue: [QueuedBuffer] = []
    private var cursor: Int64?
    /// 共享锚点（秒）：两路音频统一用「首帧到达的绝对时间」作为零点。
    ///
    /// 修复说明：实测 ScreenCaptureKit 系统音频的 PTS 与麦克风的 hostTime
    /// 换算后处于同一时钟域（均为系统开机以来的绝对秒，如 131306.32），
    /// 并非「系统音从 0 开始、麦克风为绝对时钟」两种不同零点。
    /// 若继续使用各自独立锚点，两路样本会被各自归零到不同的时间基准，
    /// 导致 startSample 互相错位（相差 SCK 与麦克风的启动时差），
    /// 游标推进后其中一路（通常是后启动的麦克风）的样本被 cleanup 全部丢弃，
    /// 最终混音输出全零（静音）。改用共享锚点后两路对齐到同一时间轴。
    private var sharedAnchorSeconds: Double?
    private let lock = NSLock()

    /// 诊断统计
    private var pushSystemCount = 0
    private var pushMicCount = 0
    private var pullCount = 0
    private var convertFailCount = 0
    /// 最近一次混音输出的峰值（0...1，供 UI 音量指示），线程安全
    private var recentPeak: Float = 0

    /// 队列最大缓冲数（超过丢最旧，防止长时间卡顿导致内存膨胀）
    private static let maxQueued = 600

    // MARK: - 输入

    /// 麦克风连续样本游标：首帧用 hostTime 定位后，后续帧按「累计样本数」定位，
    /// 避免 AVAudioTime.hostTime（回调时刻而非采样时刻）的调度抖动导致 startSample 错位、
    /// 产生数据空洞（gap）进而引起卡顿/丢音。
    private var micSampleCursor: Int64?

    /// seconds: 基于主机时钟的秒（与 CMTimeGetSeconds/CACurrentMediaTime 同域）
    func pushSystem(buffer: AVAudioPCMBuffer, seconds: Double) {
        enqueueSystem(buffer: buffer, seconds: seconds)
    }

    /// 麦克风推入。首帧用 hostTime 秒定位到共享时间轴，之后按连续样本累加定位。
    /// - Parameters:
    ///   - buffer: 麦克风 PCM buffer
    ///   - hostSeconds: 当前 buffer 的 hostTime 换算秒（仅首帧用于锚定）
    func pushMic(buffer: AVAudioPCMBuffer, hostSeconds: Double) {
        enqueueMic(buffer: buffer, hostSeconds: hostSeconds)
    }

    private func enqueueSystem(buffer: AVAudioPCMBuffer, seconds: Double) {
        lock.lock()
        defer { lock.unlock() }

        // 共享锚点：以最早到达的一路首帧时间为零点
        let anchor = sharedAnchorSeconds ?? seconds
        sharedAnchorSeconds = anchor
        let start = max(0, Int64((seconds - anchor) * Self.sampleRate))
        appendSystem(start: start, buffer: buffer)
    }

    private func enqueueMic(buffer: AVAudioPCMBuffer, hostSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }

        // 首帧：用 hostTime 秒锚定到共享时间轴；后续帧按连续样本累加
        let start: Int64
        if let cursor = micSampleCursor {
            start = cursor
        } else {
            let anchor = sharedAnchorSeconds ?? hostSeconds
            sharedAnchorSeconds = anchor
            let anchored = max(0, Int64((hostSeconds - anchor) * Self.sampleRate))
            start = anchored
        }
        micSampleCursor = start + Int64(buffer.frameLength)
        appendMic(start: start, buffer: buffer)
    }

    private func appendSystem(start: Int64, buffer: AVAudioPCMBuffer) {
        guard let converted = try? AudioFormatHelper.convert(buffer) else {
            convertFailCount += 1
            return
        }
        pushSystemCount += 1

        systemQueue.append(QueuedBuffer(startSample: start, buffer: converted))
        if systemQueue.count > Self.maxQueued {
            systemQueue.removeFirst(systemQueue.count - Self.maxQueued)
        }
    }

    private func appendMic(start: Int64, buffer: AVAudioPCMBuffer) {
        guard let converted = try? AudioFormatHelper.convert(buffer) else {
            convertFailCount += 1
            return
        }
        pushMicCount += 1

        micQueue.append(QueuedBuffer(startSample: start, buffer: converted))
        if micQueue.count > Self.maxQueued {
            micQueue.removeFirst(micQueue.count - Self.maxQueued)
        }
    }

    /// 返回诊断统计字符串（线程安全）
    func diagnosticsString() -> String {
        lock.lock()
        defer { lock.unlock() }
        return "mixer: pushSystem=\(pushSystemCount) pushMic=\(pushMicCount) pull=\(pullCount) convertFail=\(convertFailCount)"
    }

    /// 取最近输出峰值并做衰减（供 UI 音量指示条：峰值回落，避免指示条一直停在最高点）
    func takeRecentPeak() -> Float {
        lock.lock()
        defer { lock.unlock() }
        let p = recentPeak
        recentPeak = max(0, recentPeak - 0.15) // 每次读取后衰减，形成回落效果
        return p
    }

    // MARK: - 输出

    /// 拉取一帧（1024 帧）。返回混合后的 buffer 与其在 48k 时间轴上的起始下标。
    /// 数据不足时返回 nil。
    /// 注意：锁粒度最小化——只在锁内拷贝队列快照和推进游标，混音计算在锁外进行，
    /// 避免长时间持锁阻塞 sampleQueue 上的 push，进而阻塞 SCStream.stopCapture。
    func pullFrame() -> (buffer: AVAudioPCMBuffer, startSample: Int64)? {
        // ---- 锁内：只读队列、计算游标、拷贝所需数据 ----
        var outputStart: Int64 = 0
        var sysSnapshot: [QueuedBuffer] = []
        var micSnapshot: [QueuedBuffer] = []
        lock.lock()
        do {
            // 两路都无数据：返回 nil，不推进时间轴
            if systemQueue.isEmpty && micQueue.isEmpty {
                lock.unlock()
                return nil
            }
            pullCount += 1

            // 游标：首次取两路最早样本的最小值，之后严格单调递增（每次 +frameSize）。
            // 不跳变游标，保证输出 PTS 连续，避免时间轴空洞导致的卡顿。
            var start: Int64
            if let cursor {
                start = cursor
            } else {
                var candidates: [Int64] = []
                if let first = systemQueue.first { candidates.append(first.startSample) }
                if let first = micQueue.first { candidates.append(first.startSample) }
                guard let minStart = candidates.min() else {
                    lock.unlock()
                    return nil
                }
                start = minStart
            }

            let frameCount = Int64(Self.frameSize)
            let outputEnd = start + frameCount

            // 拷贝重叠区间的 buffer 引用（浅拷贝，QueuedBuffer 的 buffer 本身不可变）
            sysSnapshot = systemQueue.filter { $0.startSample < outputEnd && $0.endSample > start }
            micSnapshot = micQueue.filter { $0.startSample < outputEnd && $0.endSample > start }

            // 游标与数据错位处理：
            // - 若队列里最早数据的 startSample 在游标之后（数据尚未到达该区间），
            //   返回 nil 让泵等待，避免输出连续全零帧（静音/空洞）。
            // - 若最早数据已完全过时（endSample <= 游标），说明该数据晚于游标才到达，
            //   直接丢弃这些过时数据，但游标保持严格单调（不回退），避免 PTS 回退导致卡顿。
            if sysSnapshot.isEmpty && micSnapshot.isEmpty {
                var earliestStart: Int64?
                if let f = systemQueue.first { earliestStart = f.startSample }
                if let f = micQueue.first, earliestStart == nil || f.startSample < earliestStart! {
                    earliestStart = f.startSample
                }
                if let earliest = earliestStart {
                    if earliest > start {
                        // 数据在未来：等待，不推进游标、不输出零帧
                        lock.unlock()
                        return nil
                    } else {
                        // 数据已过时：丢弃过时数据，但游标不回退，继续按单调推进输出。
                        // 过时数据（endSample <= start）已无价值，直接清理，让下一次 pull
                        // 从游标当前位置继续。
                        cleanup(&systemQueue, before: start)
                        cleanup(&micQueue, before: start)
                        // 清理后重新过滤，若仍无重叠则本帧输出静音（保持 PTS 连续）
                        sysSnapshot = systemQueue.filter { $0.startSample < outputEnd && $0.endSample > start }
                        micSnapshot = micQueue.filter { $0.startSample < outputEnd && $0.endSample > start }
                    }
                }
            }

            let nextCursor = outputEnd
            cursor = nextCursor
            cleanup(&systemQueue, before: nextCursor)
            cleanup(&micQueue, before: nextCursor)

            outputStart = start
        }
        lock.unlock()

        // ---- 锁外：混音、削波、构建输出 buffer（耗时操作）----
        let frameCount = Int(Self.frameSize)
        let totalSamples = frameCount * Int(Self.channelCount)
        var outSamples = [Float](repeating: 0, count: totalSamples)

        mix(into: &outSamples, from: sysSnapshot, outputStart: outputStart, frameCount: frameCount)
        mix(into: &outSamples, from: micSnapshot, outputStart: outputStart, frameCount: frameCount)

        // 计算当前帧峰值（用于 UI 音量指示）
        var framePeak: Float = 0
        for i in 0..<totalSamples {
            let v = outSamples[i]
            framePeak = max(framePeak, abs(v))
            outSamples[i] = Self.softClip(v)
        }
        lock.lock()
        recentPeak = max(recentPeak, framePeak)
        lock.unlock()

        guard let out = AVAudioPCMBuffer(pcmFormat: AudioFormatHelper.standard, frameCapacity: Self.frameSize) else {
            return nil
        }
        out.frameLength = Self.frameSize
        outSamples.withUnsafeBytes { raw in
            if let dest = out.mutableAudioBufferList.pointee.mBuffers.mData {
                memcpy(dest, raw.baseAddress!, totalSamples * MemoryLayout<Float>.size)
            }
        }

        return (out, outputStart)
    }

    /// 软限幅：用 tanh 平滑压缩到 [-1, 1]，替代硬截断，避免削波破音/杂音。
    /// 在 ±1 附近平滑过渡，且放大中间段（增益系数 1.2）让正常音量更饱满。
    private static func softClip(_ x: Float) -> Float {
        tanhf(x * 1.2)
    }

    private func mix(into outSamples: inout [Float], from queue: [QueuedBuffer], outputStart: Int64, frameCount: Int) {
        let outputEnd = outputStart + Int64(frameCount)
        for q in queue {
            if q.endSample <= outputStart { continue }
            if q.startSample >= outputEnd { break }
            let overlapStart = max(q.startSample, outputStart)
            let overlapEnd = min(q.endSample, outputEnd)
            let srcStart = Int(overlapStart - q.startSample)
            let dstStart = Int(overlapStart - outputStart)
            let count = Int(overlapEnd - overlapStart)
            guard let src = q.buffer.floatChannelData?[0] else { continue }
            for k in 0..<(count * Int(Self.channelCount)) {
                outSamples[dstStart * Int(Self.channelCount) + k] += src[srcStart * Int(Self.channelCount) + k]
            }
        }
    }

    private func cleanup(_ queue: inout [QueuedBuffer], before: Int64) {
        var dropCount = 0
        while dropCount < queue.count, queue[dropCount].endSample <= before {
            dropCount += 1
        }
        if dropCount > 0 {
            queue.removeFirst(dropCount)
        }
    }

    /// 重置（新一次录制前调用）
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        systemQueue.removeAll()
        micQueue.removeAll()
        cursor = nil
        sharedAnchorSeconds = nil
        micSampleCursor = nil
        pushSystemCount = 0
        pushMicCount = 0
        pullCount = 0
        convertFailCount = 0
        recentPeak = 0
    }
}
