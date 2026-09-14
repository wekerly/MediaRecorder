import AVFoundation

/// AVAssetWriter 封装：AAC 音频 + 可选 H.264 视频，输出 .mp4（含视频）或 .m4a（仅音频）
/// 线程安全：append 可从后台线程（泵/样本队列）调用，finish 从主线程调用。
final class AssetWriter: @unchecked Sendable {
    enum WriterError: LocalizedError {
        case cannotCreateWriter
        case cannotAddInput
        case cannotStart

        var errorDescription: String? {
            switch self {
            case .cannotCreateWriter: return "无法创建写入器"
            case .cannotAddInput: return "无法添加媒体输入"
            case .cannotStart: return "写入器启动失败"
            }
        }
    }

    private let writer: AVAssetWriter
    private let audioInput: AVAssetWriterInput
    private let videoInput: AVAssetWriterInput?
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let finishLock = NSLock()
    private var isFinishing = false
    /// 诊断统计（线程安全）
    private let statLock = NSLock()
    private var audioAppendCount = 0
    private var audioRejectedCount = 0

    /// 创建写入器。videoSize 不为 nil 时启用 H.264 视频轨道（输出 .mp4）。
    init(outputURL: URL, videoSize: CGSize? = nil) throws {
        let fileType: AVFileType = videoSize == nil ? .m4a : .mp4
        do {
            writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
        } catch {
            throw WriterError.cannotCreateWriter
        }

        // 音频轨道（AAC 48k 双声道）
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
        // sourceFormatHint：明确告知 AVAssetWriter 输入是 LPCM Float32 48k 2ch 交错。
        // 否则 AAC encoder 无法确定输入格式，可能导致编码失败或无声。
        var asbd = AudioFormatHelper.standard.streamDescription.pointee
        var audioHint: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &audioHint
        )
        audioInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: audioSettings,
            sourceFormatHint: audioHint
        )
        audioInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(audioInput) else { throw WriterError.cannotAddInput }
        writer.add(audioInput)

        // 视频轨道（H.264，尺寸取偶数避免编码器报错）
        if let videoSize {
            let width = max(2, Int(videoSize.width) & ~1)
            let height = max(2, Int(videoSize.height) & ~1)
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 8_000_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoExpectedSourceFrameRateKey: 30,
                ],
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                ]
            )
            guard writer.canAdd(input) else { throw WriterError.cannotAddInput }
            writer.add(input)
            videoInput = input
            pixelBufferAdaptor = adaptor
        } else {
            videoInput = nil
            pixelBufferAdaptor = nil
        }

        guard writer.startWriting() else { throw WriterError.cannotStart }
        writer.startSession(atSourceTime: .zero)
    }

    // MARK: - 追加数据

    /// 追加音频样本（48k 时间轴相对 PTS）。可从未知线程调用（泵在后台线程）。
    func append(audio sampleBuffer: CMSampleBuffer) {
        guard audioInput.isReadyForMoreMediaData else {
            statLock.lock(); audioRejectedCount += 1; statLock.unlock()
            return
        }
        finishLock.lock()
        let finishing = isFinishing
        finishLock.unlock()
        guard !finishing else { return }
        let accepted = audioInput.append(sampleBuffer)
        statLock.lock()
        audioAppendCount += 1
        if !accepted { audioRejectedCount += 1 }
        statLock.unlock()
    }

    /// 追加视频帧（相对 PTS）。从未知线程调用（样本队列）。
    func append(video pixelBuffer: CVPixelBuffer, at time: CMTime) {
        guard let adaptor = pixelBufferAdaptor, let videoInput, videoInput.isReadyForMoreMediaData else { return }
        finishLock.lock()
        let finishing = isFinishing
        finishLock.unlock()
        guard !finishing else { return }
        adaptor.append(pixelBuffer, withPresentationTime: time)
    }

    // MARK: - 结束

    func finish(completion: @escaping (Result<Void, Error>) -> Void) {
        finishLock.lock()
        guard !isFinishing else {
            finishLock.unlock()
            return
        }
        isFinishing = true
        finishLock.unlock()
        statLock.lock()
        let appended = audioAppendCount
        let rejected = audioRejectedCount
        statLock.unlock()
        print("[AssetWriter] finish: 音频append=\(appended) 拒绝=\(rejected)")
        audioInput.markAsFinished()
        videoInput?.markAsFinished()
        writer.finishWriting { [weak self] in
            guard let self else { return }
            if self.writer.status == .completed {
                completion(.success(()))
            } else if let error = self.writer.error {
                completion(.failure(error))
            } else {
                completion(.failure(NSError(domain: "AssetWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "写入失败"])))
            }
        }
    }
}
