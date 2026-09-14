import AVFoundation
import CoreMedia

/// 音频格式工具：统一采样率/声道、CMSampleBuffer 与 AVAudioPCMBuffer 互转
enum AudioFormatHelper {
    /// 内部统一处理格式：48kHz 立体声 Float32 交错
    ///
    /// 注意：必须用交错格式（interleaved: true）。
    /// `standardFormatWithSampleRate:channels:` 返回的是「非交错」格式，
    /// 而混音器(mix)/输出拷贝(pullFrame)均按交错 [L,R,L,R,...] 布局读写数据，
    /// 若此处是非交错格式，会导致声道数据错乱、右声道丢失、最终声音录不上。
    static let standard: AVAudioFormat = {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: true
        )!
    }()

    /// 重采样/重排为统一格式
    static func convert(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat = standard) throws -> AVAudioPCMBuffer {
        let src = buffer.format
        if src.sampleRate == target.sampleRate,
           src.channelCount == target.channelCount,
           src.isInterleaved == target.isInterleaved {
            // 格式一致也必须深拷贝：AVAudioEngine 的 tap buffer / 系统样本 buffer
            // 都可能被来源复用或释放，队列只允许持有独立副本
            return try deepCopy(buffer, to: target)
        }
        guard let converter = AVAudioConverter(from: src, to: target) else {
            throw NSError(domain: "AudioFormatHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建音频转换器"])
        }

        // 同采样率（仅声道/交错/位深转换，无重采样）：
        // 用 convert(to:from:)，它能完整转换任意帧数，不丢帧。
        if src.sampleRate == target.sampleRate {
            let capacity = AVAudioFrameCount(buffer.frameLength) + 4096
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                throw NSError(domain: "AudioFormatHelper", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法分配输出缓冲区"])
            }
            try converter.convert(to: out, from: buffer)
            return out
        }

        // 不同采样率（重采样）：convert(to:from:) 不支持重采样，退回 withInputFrom 方式。
        // 注意 withInputFrom 单次最多 4096 帧，需循环直到输入耗尽。
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / src.sampleRate) + 4096
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw NSError(domain: "AudioFormatHelper", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法分配输出缓冲区"])
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error else {
            throw error ?? NSError(domain: "AudioFormatHelper", code: 3, userInfo: [NSLocalizedDescriptionKey: "音频转换失败"])
        }
        return out
    }

    /// 深拷贝：格式一致时也必须复制数据（来源 buffer 可能被复用或释放）
    private static func deepCopy(_ buffer: AVAudioPCMBuffer, to target: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: buffer.frameCapacity) else {
            throw NSError(domain: "AudioFormatHelper", code: 4, userInfo: [NSLocalizedDescriptionKey: "无法分配输出缓冲区"])
        }
        out.frameLength = buffer.frameLength
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return out }
        let bytesPerFrame = Int(target.streamDescription.pointee.mBytesPerFrame)
        guard let srcData = buffer.audioBufferList.pointee.mBuffers.mData,
              let dstData = out.mutableAudioBufferList.pointee.mBuffers.mData else {
            throw NSError(domain: "AudioFormatHelper", code: 5, userInfo: [NSLocalizedDescriptionKey: "音频数据不可用"])
        }
        memcpy(dstData, srcData, frameLength * bytesPerFrame)
        return out
    }

    // MARK: - CMSampleBuffer <-> AVAudioPCMBuffer

    /// 把 CMSampleBuffer（LPCM）转为 AVAudioPCMBuffer（保留原始格式）
    static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return nil }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        // 先查询所需的 AudioBufferList 大小，再分配正确大小的内存。
        // 注意：不能手动按 channels 数构造 ABL——交错格式（如 ScreenCaptureKit 系统音频）
        // 是单个 buffer 承载全部声道，mNumberBuffers 应为 1；手动设成 channels 会导致
        // CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer 返回
        // kCMSampleBufferError（-12737），从而系统音频提取失败、录音无声。
        var neededSize = 0
        var probeBlockBuffer: CMBlockBuffer?
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &probeBlockBuffer
        )
        guard probeStatus == noErr, neededSize > 0 else { return nil }

        // 分配正确大小的 AudioBufferList
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        let listPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: listPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }
        let abl = UnsafeMutableAudioBufferListPointer(listPtr)

        guard let format = AVAudioFormat(streamDescription: asbdPtr) else { return nil }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(frameCount)

        let dstList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for i in 0..<min(abl.count, dstList.count) {
            if let srcData = abl[i].mData, let dstData = dstList[i].mData {
                let copyLen = Int(min(abl[i].mDataByteSize, dstList[i].mDataByteSize))
                memcpy(dstData, srcData, copyLen)
            }
        }
        return pcm
    }

    /// 把 AVAudioPCMBuffer（统一格式）转成可写入 AVAssetWriter 的 CMSampleBuffer
    static func makeSampleBuffer(from pcmBuffer: AVAudioPCMBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
        let format = pcmBuffer.format
        var asbd = format.streamDescription.pointee
        var formatDescription: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        guard let fd = formatDescription else { return nil }

        // 深拷贝 PCM 数据到独立内存，避免 AVAudioPCMBuffer 释放后 CMSampleBuffer 悬垂。
        // 注意：不能用 kCFAllocatorMalloc 接管 AVAudioPCMBuffer 内部内存（非 malloc 分配，free 会崩溃）；
        // 也不能依赖 CMBlockBufferCreateEmpty(capacity:0)+ReplaceDataBytes（目标长度超出会失败）。
        // 正确做法：malloc 拷贝后交给 kCFAllocatorMalloc 释放。
        let mBuffer = pcmBuffer.audioBufferList.pointee.mBuffers
        let dataSize = Int(mBuffer.mDataByteSize)
        guard dataSize > 0, let src = mBuffer.mData else { return nil }
        guard let data = malloc(dataSize) else { return nil }
        memcpy(data, src, dataSize)

        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: data,
            blockLength: dataSize,
            blockAllocator: kCFAllocatorMalloc,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataSize,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let bb = blockBuffer else {
            free(data)
            return nil
        }

        var sampleBuffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fd,
            sampleCount: Int(pcmBuffer.frameLength),
            presentationTimeStamp: presentationTime,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        return sampleBuffer
    }
}
