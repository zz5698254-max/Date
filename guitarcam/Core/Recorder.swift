import AVFoundation

/// 寫檔：HEVC 畫面＋未壓縮 PCM 音訊。所有方法都在相機的 queue 上呼叫。
final class Recorder {
    let id: String
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var audioInput: AVAssetWriterInput?
    private var start: CMTime?
    private var last = CMTime.zero
    /// 編碼器來不及而丟掉的格數／音訊段數，正常應該都是 0
    private(set) var droppedVideo = 0
    private(set) var droppedAudio = 0

    var failed: Bool { writer.status == .failed }

    init(id: String, url: URL, size: CGSize, audio: CMFormatDescription?) throws {
        self.id = id
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // 每 10 秒落地一次，萬一當機，前面錄的還在
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: StageCodec.video,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 22_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = true
        videoInput.mediaTimeScale = MatteIndex.timescale
        writer.add(videoInput)
        if let asbd = audio?.audioStreamBasicDescription {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: min(2, Int(asbd.mChannelsPerFrame)),
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }
        guard writer.startWriting() else { throw StageError.writing(writer.error?.localizedDescription ?? "未知原因") }
    }

    func video(_ sample: CMSampleBuffer) {
        guard writer.status == .writing else { return }
        let time = sample.presentationTimeStamp
        if start == nil {
            writer.startSession(atSourceTime: time)
            start = time
        }
        if videoInput.isReadyForMoreMediaData, videoInput.append(sample) { last = time } else { droppedVideo += 1 }
    }

    func audio(_ sample: CMSampleBuffer) {
        guard writer.status == .writing, let start, let audioInput, sample.presentationTimeStamp >= start else { return }
        if !(audioInput.isReadyForMoreMediaData && audioInput.append(sample)) { droppedAudio += 1 }
    }

    func finish(_ done: @escaping (Result<Double, Error>) -> Void) {
        guard let start, writer.status == .writing else {
            let error = writer.error ?? StageError.missingFrame
            writer.cancelWriting()
            return done(.failure(error))
        }
        let end = last + CMTime(value: 1, timescale: 30)
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.endSession(atSourceTime: end)
        writer.finishWriting { [writer] in
            if writer.status == .completed {
                done(.success((end - start).seconds))
            } else {
                done(.failure(writer.error ?? StageError.missingFrame))
            }
        }
    }
}
