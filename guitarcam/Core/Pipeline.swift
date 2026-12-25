import AVFoundation
import CoreImage

enum StageCodec {
    /// iPhone 一律用 HEVC。雲端測試機沒有 HEVC 編碼器，測試工具會改成 H.264。
    static var video = AVVideoCodecType.hevc
}

/// 去背結果分段存檔。中途離開 App 也只會損失最後一小段，回來接著做。
struct MatteIndex: Codable {
    struct Chunk: Codable {
        var file: String
        var start: Int64
        var end: Int64
    }

    static let timescale: Int32 = 600
    var chunks: [Chunk] = []
    var finished = false

    static func load(_ folder: URL) -> MatteIndex {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("matte.json")),
              let index = try? JSONDecoder().decode(MatteIndex.self, from: data) else { return MatteIndex() }
        return index
    }

    func save(_ folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent("matte.json"), options: .atomic)
    }
}

/// 逐格去背，輸出成灰階影片。
enum MatteAnalyzer {
    static let chunkSeconds = 8.0
    private static let queue = DispatchQueue(label: "matte.analyzer", qos: .userInitiated)

    /// fast 回傳 true 時，吉他輪廓每 3 格才重找一次（人每格都找）。
    static func run(video: URL, folder: URL, segmenter: SubjectSegmenter,
                    fast: @escaping () -> Bool = { false },
                    isCancelled: @escaping () -> Bool = { false },
                    progress: @escaping (Double) -> Void = { _ in }) async throws {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw StageError.noVideo }
        let (size, range) = try await track.load(.naturalSize, .timeRange)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                done.resume(with: Result {
                    try work(asset: asset, track: track, size: size, end: range.end, folder: folder, segmenter: segmenter,
                             fast: fast, isCancelled: isCancelled, progress: progress)
                })
            }
        }
    }

    private static func work(asset: AVAsset, track: AVAssetTrack, size: CGSize, end: CMTime, folder: URL,
                             segmenter: SubjectSegmenter, fast: () -> Bool, isCancelled: () -> Bool,
                             progress: (Double) -> Void) throws {
        var index = MatteIndex.load(folder)
        guard !index.finished else { return progress(1) }
        let scale = MatteIndex.timescale
        let resume = index.chunks.last?.end ?? 0

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(value: resume, timescale: scale), end: end)
        guard reader.startReading() else { throw StageError.reading(reader.error?.localizedDescription ?? "未知原因") }

        let stabilizer = MatteStabilizer()
        var writer: ChunkWriter?
        var count = 0

        func close(at time: Int64) throws {
            guard let current = writer else { return }
            try current.finish(at: time)
            index.chunks.append(.init(file: current.name, start: current.start, end: time))
            try index.save(folder)
            writer = nil
        }

        while true {
            if isCancelled() {
                reader.cancelReading()
                writer?.cancel()
                throw CancellationError()
            }
            let more: Bool = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                let pts = CMTimeConvertScale(sample.presentationTimeStamp, timescale: scale, method: .roundHalfAwayFromZero).value
                guard pts >= resume, let frame = CMSampleBufferGetImageBuffer(sample) else { return true }
                if let current = writer, Double(pts - current.start) >= chunkSeconds * Double(scale) { try close(at: pts) }
                if writer == nil { writer = try ChunkWriter(folder: folder, number: index.chunks.count, start: pts, size: size) }

                let matte = try segmenter.matte(for: frame, refreshObjects: !fast() || count % 3 == 0)
                guard let current = writer else { return true }
                let buffer = try current.newBuffer()
                stabilizer.render(matte, frame: frame, into: buffer)
                try current.append(buffer, at: pts)
                count += 1
                progress(min(Double(pts) / max(CMTimeConvertScale(end, timescale: scale, method: .default).seconds * Double(scale), 1), 0.999))
                return true
            }
            if !more { break }
        }
        if reader.status == .failed {
            writer?.cancel()
            throw StageError.reading(reader.error?.localizedDescription ?? "未知原因")
        }
        try close(at: CMTimeConvertScale(end, timescale: scale, method: .roundHalfAwayFromZero).value)
        guard !index.chunks.isEmpty else { throw StageError.noVideo }
        index.finished = true
        try index.save(folder)
        progress(1)
    }

    private final class ChunkWriter {
        let name: String
        let start: Int64
        private let writer: AVAssetWriter
        private let input: AVAssetWriterInput
        private let adaptor: AVAssetWriterInputPixelBufferAdaptor

        init(folder: URL, number: Int, start: Int64, size: CGSize) throws {
            name = String(format: "matte-%03d.mov", number)
            self.start = start
            let url = folder.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: url)
            writer = try AVAssetWriter(outputURL: url, fileType: .mov)
            input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: StageCodec.video,
                AVVideoWidthKey: Int(size.width),
                AVVideoHeightKey: Int(size.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Int(size.width * size.height * 4),
                    AVVideoAllowFrameReorderingKey: false,
                ] as [String: Any],
            ])
            input.expectsMediaDataInRealTime = false
            input.mediaTimeScale = MatteIndex.timescale
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            writer.add(input)
            guard writer.startWriting() else { throw StageError.writing(writer.error?.localizedDescription ?? "未知原因") }
            writer.startSession(atSourceTime: CMTime(value: start, timescale: MatteIndex.timescale))
        }

        func newBuffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
            guard let buffer else { throw StageError.writing(writer.error?.localizedDescription ?? "記憶體不足") }
            return buffer
        }

        func append(_ buffer: CVPixelBuffer, at time: Int64) throws {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { break }
                usleep(1500)
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: time, timescale: MatteIndex.timescale)) else {
                throw StageError.writing(writer.error?.localizedDescription ?? "未知原因")
            }
        }

        func finish(at time: Int64) throws {
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: time, timescale: MatteIndex.timescale))
            let wait = DispatchSemaphore(value: 0)
            writer.finishWriting { wait.signal() }
            wait.wait()
            guard writer.status == .completed else { throw StageError.writing(writer.error?.localizedDescription ?? "未知原因") }
        }

        func cancel() { writer.cancelWriting() }
    }
}

/// 原始影片＋去背影片＋原音，組成一份可以播放也可以匯出的素材。
struct StageAssembly {
    let composition: AVMutableComposition
    let size: CGSize
    let duration: CMTime
    let videoTrack: CMPersistentTrackID
    let matteTrack: CMPersistentTrackID

    static func load(video: URL, folder: URL) async throws -> StageAssembly {
        let asset = AVURLAsset(url: video)
        guard let source = try await asset.loadTracks(withMediaType: .video).first else { throw StageError.noVideo }
        let (size, range) = try await source.load(.naturalSize, .timeRange)
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 1),
              let matte = composition.addMutableTrack(withMediaType: .video, preferredTrackID: 2)
        else { throw StageError.noVideo }
        try video.insertTimeRange(range, of: source, at: range.start)

        for audio in try await asset.loadTracks(withMediaType: .audio) {
            let audioRange = try await audio.load(.timeRange).intersection(range)
            let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try track?.insertTimeRange(audioRange, of: audio, at: audioRange.start)
        }

        for chunk in MatteIndex.load(folder).chunks {
            let piece = AVURLAsset(url: folder.appendingPathComponent(chunk.file))
            guard let track = try await piece.loadTracks(withMediaType: .video).first else { continue }
            let available = try await track.load(.timeRange)
            let wanted = CMTimeRange(start: .zero, duration: CMTime(value: chunk.end - chunk.start, timescale: MatteIndex.timescale))
            try matte.insertTimeRange(wanted.intersection(available), of: track,
                                      at: CMTime(value: chunk.start, timescale: MatteIndex.timescale))
        }
        return StageAssembly(composition: composition, size: size, duration: range.end, videoTrack: 1, matteTrack: 2)
    }

    func videoComposition(_ backdrop: PreparedBackdrop) -> AVVideoComposition {
        let result = AVMutableVideoComposition()
        result.customVideoCompositorClass = StageCompositor.self
        result.renderSize = size
        result.frameDuration = CMTime(value: 1, timescale: 30)
        result.sourceTrackIDForFrameTiming = videoTrack
        result.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        result.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        result.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        result.instructions = [StageInstruction(timeRange: CMTimeRange(start: .zero, duration: composition.duration),
                                                videoTrack: videoTrack, matteTrack: matteTrack, backdrop: backdrop)]
        return result
    }
}

/// 匯出成 HEVC 影片＋AAC 320k。
enum StageExporter {
    static func export(_ assembly: StageAssembly, backdrop: PreparedBackdrop?, to url: URL,
                       isCancelled: @escaping () -> Bool = { false },
                       progress: @escaping (Double) -> Void = { _ in }) async throws {
        try? FileManager.default.removeItem(at: url)
        let composition = assembly.composition
        let reader = try AVAssetReader(asset: composition)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let pixelFormat: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ]
        let tracks = composition.tracks(withMediaType: .video)
        let videoOut: AVAssetReaderOutput
        if let backdrop {
            let out = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: pixelFormat)
            out.videoComposition = assembly.videoComposition(backdrop)
            videoOut = out
        } else {
            guard let track = tracks.first(where: { $0.trackID == assembly.videoTrack }) else { throw StageError.noVideo }
            videoOut = AVAssetReaderTrackOutput(track: track, outputSettings: pixelFormat)
        }
        videoOut.alwaysCopiesSampleData = false
        reader.add(videoOut)

        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: StageCodec.video,
            AVVideoWidthKey: Int(assembly.size.width),
            AVVideoHeightKey: Int(assembly.size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(assembly.size.width * assembly.size.height * 8),
            ] as [String: Any],
        ])
        videoIn.expectsMediaDataInRealTime = false
        videoIn.mediaTimeScale = 600
        writer.add(videoIn)

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput, String)] = [(videoOut, videoIn, "export.video")]
        let audioTracks = composition.tracks(withMediaType: .audio)
        if let first = audioTracks.first {
            var channels = 1
            if let format = try await first.load(.formatDescriptions).first {
                channels = min(2, max(1, Int(format.audioStreamBasicDescription?.mChannelsPerFrame ?? 1)))
            }
            let out = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            out.alwaysCopiesSampleData = false
            reader.add(out)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 2 ? 320_000 : 160_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            pairs.append((out, input, "export.audio"))
        }

        guard reader.startReading() else { throw StageError.reading(reader.error?.localizedDescription ?? "未知原因") }
        guard writer.startWriting() else { throw StageError.writing(writer.error?.localizedDescription ?? "未知原因") }
        writer.startSession(atSourceTime: .zero)

        let total = max(assembly.duration.seconds, 0.01)
        await withTaskGroup(of: Void.self) { group in
            for (output, input, label) in pairs {
                group.addTask {
                    await pump(output, input, label: label, isCancelled: isCancelled) { time in
                        if input.mediaType == .video { progress(min(time.seconds / total, 0.999)) }
                    }
                }
            }
        }

        if isCancelled() {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw CancellationError()
        }
        guard reader.status != .failed else {
            writer.cancelWriting()
            throw StageError.reading(reader.error?.localizedDescription ?? "未知原因")
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw StageError.writing(writer.error?.localizedDescription ?? "未知原因") }
        progress(1)
    }

    private static func pump(_ output: AVAssetReaderOutput, _ input: AVAssetWriterInput, label: String,
                             isCancelled: @escaping () -> Bool, tick: @escaping (CMTime) -> Void) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var ended = false
            input.requestMediaDataWhenReady(on: DispatchQueue(label: label)) {
                guard !ended else { return }
                while input.isReadyForMoreMediaData {
                    let ok: Bool = autoreleasepool {
                        guard !isCancelled(), let sample = output.copyNextSampleBuffer() else { return false }
                        guard input.append(sample) else { return false }
                        tick(sample.presentationTimeStamp)
                        return true
                    }
                    if !ok {
                        ended = true
                        input.markAsFinished()
                        done.resume()
                        return
                    }
                }
            }
        }
    }
}
