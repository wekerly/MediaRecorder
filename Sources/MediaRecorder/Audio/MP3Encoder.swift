import AVFoundation
import Foundation
import CLame

/// 基于 LAME 的 MP3 编码器封装。
/// 流程：AVAssetReader 读取源音频(.m4a)的 LPCM → LAME 编码 → 写入 .mp3。
/// LAME 静态库由 Package.swift 通过 modulemap(CLame) 链接。
final class MP3Encoder {
    enum EncoderError: LocalizedError {
        case cannotOpenSource
        case cannotCreateTrackOutput
        case cannotStartReading
        case cannotCreateLame
        case cannotInitParams
        case cannotOpenOutput

        var errorDescription: String? {
            switch self {
            case .cannotOpenSource: return "无法读取源音频文件"
            case .cannotCreateTrackOutput: return "无法创建音频轨道输出"
            case .cannotStartReading: return "无法启动音频读取"
            case .cannotCreateLame: return "无法初始化 LAME 编码器"
            case .cannotInitParams: return "无法初始化 LAME 参数"
            case .cannotOpenOutput: return "无法创建 MP3 输出文件"
            }
        }
    }

    /// 把源音频转码为 MP3（128kbps CBR 立体声）。
    /// 在后台线程调用（本方法为同步阻塞，负责完整转码）。
    static func encode(sourceURL: URL, outputURL: URL) throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let reader = try? AVAssetReader(asset: asset) else {
            throw EncoderError.cannotOpenSource
        }

        // 音频轨道输出：强制解码为 Float32 交错 48k 立体声（与 LAME 输入一致）
        guard let track = asset.tracks(withMediaType: .audio).first else {
            throw EncoderError.cannotCreateTrackOutput
        }
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw EncoderError.cannotCreateTrackOutput
        }
        reader.add(trackOutput)

        guard reader.startReading() else {
            throw EncoderError.cannotStartReading
        }

        // 初始化 LAME
        guard let lame = lame_init() else {
            throw EncoderError.cannotCreateLame
        }
        defer { lame_close(lame) }

        lame_set_in_samplerate(lame, 48_000)
        lame_set_num_channels(lame, 2)
        lame_set_brate(lame, 128)
        lame_set_quality(lame, 3) // 0=最好, 9=最差, 3 是速度/质量均衡
        lame_set_mode(lame, STEREO) // 立体声（MPEG_mode 枚举 case 在 Swift 里是全局常量）

        guard lame_init_params(lame) >= 0 else {
            throw EncoderError.cannotInitParams
        }

        // 打开输出文件
        guard let outFile = fopen(outputURL.path, "wb") else {
            throw EncoderError.cannotOpenOutput
        }
        defer { fclose(outFile) }

        // MP3 输出缓冲：1.25 * 帧长 + 7200（LAME 推荐）
        let mp3BufSize = Int32(1.25 * 1152 + 7200)
        let mp3Buf = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(mp3BufSize))
        defer { mp3Buf.deallocate() }

        // LAME 的 CBR 编码循环期望 nsamples 是 1152 的整数倍（或最后一次不足 1152），
        // 否则 CBR_iteration_loop 内部断言 part2_3_length <= targ_bits 失败导致 abort。
        // 我们自己维护一个 1152 帧的缓冲：累积跨 buffer 的 PCM，按 1152 整批喂给 LAME。
        let framesPerChunk = 1152
        // 一次最多缓冲 16 帧（足够覆盖 AVAssetReader 单次返回的样本数）
        var pendingFloats = [Float]()
        pendingFloats.reserveCapacity(framesPerChunk * 2 * 16)

        // 逐帧读取 PCM → 累积到 pendingFloats → 按 1152 帧整批编码
        while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var dataPointer: UnsafeMutablePointer<CChar>?
            var dataLength = 0
            CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &dataLength,
                dataPointerOut: &dataPointer
            )
            guard let dataPointer, dataLength > 0 else { continue }

            // dataPointer 指向交错 Float32 [L,R,L,R,...]
            let totalFloatCount = dataLength / MemoryLayout<Float>.size
            let ptr = dataPointer.withMemoryRebound(to: Float.self, capacity: totalFloatCount) { $0 }
            // 拷贝到 Swift Array（CMBlockBuffer 的内存可能在下次循环就被释放）
            pendingFloats.append(contentsOf: UnsafeBufferPointer(start: ptr, count: totalFloatCount))

            // 当累积够 1 个 1152 帧块（=2304 个 float）时编码一次
            while pendingFloats.count >= framesPerChunk * 2 {
                let chunk = Array(pendingFloats.prefix(framesPerChunk * 2))
                let bytesWritten = chunk.withUnsafeBufferPointer { chunkPtr -> Int32 in
                    lame_encode_buffer_interleaved_ieee_float(
                        lame,
                        chunkPtr.baseAddress,
                        Int32(framesPerChunk),
                        mp3Buf,
                        mp3BufSize
                    )
                }
                if bytesWritten > 0 {
                    fwrite(mp3Buf, 1, Int(bytesWritten), outFile)
                }
                // 移除已编码的样本
                pendingFloats.removeFirst(framesPerChunk * 2)
            }
        }

        // 处理剩余不足 1152 帧的尾部（如果正好是 0 帧则不调用 flush）
        let leftoverFrames = pendingFloats.count / 2
        if leftoverFrames > 0 {
            let bytesWritten = pendingFloats.withUnsafeBufferPointer { bufPtr -> Int32 in
                lame_encode_buffer_interleaved_ieee_float(
                    lame,
                    bufPtr.baseAddress,
                    Int32(leftoverFrames),
                    mp3Buf,
                    mp3BufSize
                )
            }
            if bytesWritten > 0 {
                fwrite(mp3Buf, 1, Int(bytesWritten), outFile)
            }
        }

        // 冲刷 LAME 内部缓冲（写入剩余帧，包括 0 填充的最后一帧）
        let flushed = lame_encode_flush(lame, mp3Buf, mp3BufSize)
        if flushed > 0 {
            fwrite(mp3Buf, 1, Int(flushed), outFile)
        }

        // 写入 ID3 标签（VBR 时必需，CBR 也建议）
        // LAME_MAXMP3BUFFER = 16384 + 128*1024 = 147456（宏，Swift 不可见，硬编码）
        var id3v2 = [UInt8](repeating: 0, count: 147456)
        let id3Size = id3v2.withUnsafeMutableBufferPointer { bufPtr in
            lame_get_id3v2_tag(lame, bufPtr.baseAddress, bufPtr.count)
        }
        if id3Size > 0 {
            id3v2.withUnsafeBufferPointer { bufPtr in
                fwrite(bufPtr.baseAddress, 1, Int(id3Size), outFile)
            }
        }
    }
}
