// 在 Mac 上驗證 App 核心用的小工具，不會包進 App。
//   check photos <輸出> <背景資料夾> 照片...   真照片去背＋合成
//   check video  <輸出> <背景資料夾> 照片      用照片做一段會動的影片，跑完整流程
//   check sync   <輸出>                        確認遮罩和畫面逐格對齊、聲音長度正確
import AVFoundation
import CoreImage
import Foundation
import ImageIO

setvbuf(stdout, nil, _IOLBF, 0)
let context = StageRenderer.context
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func makeBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &b)
    return b!
}

func loadPhoto(_ path: String, maxSide: CGFloat = 1440) -> CIImage {
    let image = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true])!
    let s = maxSide / max(image.extent.width, image.extent.height)
    return image.stretched(to: CGRect(x: 0, y: 0, width: (image.extent.width * s / 2).rounded() * 2, height: (image.extent.height * s / 2).rounded() * 2))
}

func saveJPEG(_ image: CIImage, _ url: URL) {
    try! context.writeJPEGRepresentation(of: image, to: url, colorSpace: sRGB,
                                         options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.88])
}

func waitReady(_ input: AVAssetWriterInput, _ writer: AVAssetWriter) throws {
    var tries = 0
    while !input.isReadyForMoreMediaData {
        guard writer.status == .writing, tries < 20_000 else { throw writer.error ?? StageError.writing("等太久") }
        tries += 1
        usleep(1000)
    }
}

func writeVideo(to url: URL, size: (Int, Int), frames: Int, stereo: Bool, draw: (Int, CVPixelBuffer) -> Void) throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: StageCodec.video, AVVideoWidthKey: size.0, AVVideoHeightKey: size.1,
        AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000] as [String: Any],
    ])
    video.mediaTimeScale = 600
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
    let channels = stereo ? 2 : 1
    let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels,
                              AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                              AVLinearPCMIsNonInterleaved: false]
    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: pcm)
    writer.add(video); writer.add(audio)
    guard writer.startWriting() else { throw writer.error! }
    writer.startSession(atSourceTime: .zero)
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: AVAudioChannelCount(channels), interleaved: true)!
    for i in 0..<frames {
        // 模擬真實相機：時間戳有一點點抖動
        let jitter = Int64([0, 1, -1, 0, 1][i % 5]) * (i == 0 ? 0 : 1)
        let b = makeBuffer(size.0, size.1)
        draw(i, b)
        try waitReady(video, writer)
        guard adaptor.append(b, withPresentationTime: CMTime(value: Int64(i) * 20 + jitter, timescale: 600)) else { throw writer.error! }
        let n = 1600
        var data = [Int16](repeating: 0, count: n * channels)
        for k in 0..<n { for c in 0..<channels {
            data[k * channels + c] = Int16(9000 * sin(Double(i * n + k) / 48_000 * 2 * .pi * (c == 0 ? 220 : 330)))
        } }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count * 2, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: data.count * 2, flags: 0, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block!, offsetIntoDestination: 0, dataLength: data.count * 2)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format.formatDescription,
                                                             sampleCount: n, presentationTimeStamp: CMTime(value: Int64(i * n), timescale: 48_000),
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        try waitReady(audio, writer)
        guard audio.append(sample!) else { throw writer.error! }
    }
    video.markAsFinished(); audio.markAsFinished()
    let wait = DispatchSemaphore(value: 0)
    writer.finishWriting { wait.signal() }
    wait.wait()
    guard writer.status == .completed else { throw writer.error! }
}

func readFrames(_ url: URL, _ visit: (Int, CVPixelBuffer) -> Void) async throws -> Int {
    let asset = AVURLAsset(url: url)
    let track = try await asset.loadTracks(withMediaType: .video)[0]
    let reader = try AVAssetReader(asset: asset)
    let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(out)
    reader.startReading()
    var n = 0
    while let s = out.copyNextSampleBuffer() { if let b = CMSampleBufferGetImageBuffer(s) { visit(n, b); n += 1 } }
    return n
}

func pixel(_ b: CVPixelBuffer, _ x: Int, _ y: Int) -> (Int, Int, Int) {
    CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(b) + x * 4
    return (Int(p[2]), Int(p[1]), Int(p[0]))
}

/// 假的去背：白色就是主體。用來單獨檢查對齊，不受 AI 影響。
final class WhiteSegmenter: SubjectSegmenter {
    var calls = 0
    func matte(for frame: CVPixelBuffer, refreshObjects: Bool) throws -> CIImage { calls += 1; return CIImage.raw(frame) }
}

func check(_ ok: Bool, _ what: String) {
    print(ok ? "  OK    \(what)" : "  FAIL  \(what)")
    if !ok { failures += 1 }
}
var failures = 0

func runSync(_ out: URL) async throws {
    let raw = out.appendingPathComponent("raw.mov"), final = out.appendingPathComponent("final.mp4")
    let w = 640, h = 360, frames = 270, bar = 40
    func x(_ i: Int) -> Int { 20 + (i * 12) % 560 }
    try writeVideo(to: raw, size: (w, h), frames: frames, stereo: true) { i, b in
        let r = CGRect(x: 0, y: 0, width: w, height: h)
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: CGRect(x: x(i), y: 0, width: bar, height: h))
        context.render(white.composited(over: CIImage(color: .black).cropped(to: r)), to: b, bounds: r, colorSpace: sRGB)
    }
    let seg = WhiteSegmenter()
    // 中途取消再接續，模擬使用者切出 App
    do {
        try await MatteAnalyzer.run(video: raw, folder: out, segmenter: seg, isCancelled: { seg.calls >= 260 })
        check(false, "取消應該會丟出錯誤")
    } catch is CancellationError {}
    check(MatteIndex.load(out).chunks.count == 1 && !MatteIndex.load(out).finished, "取消後保留已完成的分段")
    let before = seg.calls
    try await MatteAnalyzer.run(video: raw, folder: out, segmenter: seg)
    check(seg.calls - before < 80, "接續時沒有從頭來（重做 \(seg.calls - before) 格）")
    check(MatteIndex.load(out).finished, "去背完成")

    let assembly = try await StageAssembly.load(video: raw, folder: out)
    var look = StageLook(); look.blend = 0; look.blur = 0
    let blue = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: CGRect(x: 0, y: 0, width: 100, height: 100))
    try await StageExporter.export(assembly, backdrop: PreparedBackdrop(look: look, image: blue, size: assembly.size), to: final)
    var bad: [Int] = []
    let n = try await readFrames(final) { i, b in
        let inside = pixel(b, min(x(i) + bar / 2, w - 1), h / 2)
        let left = pixel(b, max(x(i) - 9, 0), h / 2), right = pixel(b, min(x(i) + bar + 9, w - 1), h / 2)
        let isBlue = { (p: (Int, Int, Int)) in p.2 > 150 && p.0 < 90 }
        if inside.0 < 180 || !isBlue(left) || !isBlue(right) { bad.append(i) }
    }
    check(n == frames, "輸出格數 \(n)/\(frames)")
    check(bad.isEmpty, "遮罩逐格對齊，錯位的格：\(bad.prefix(10))")
    let result = AVURLAsset(url: final)
    let audio = try await result.loadTracks(withMediaType: .audio)
    let length = try await audio[0].load(.timeRange).duration.seconds, video = try await result.load(.duration).seconds
    check(abs(length - 9) < 0.06 && abs(video - 9) < 0.06, String(format: "聲音 %.3f 秒、影片 %.3f 秒", length, video))
    let channels = try await audio[0].load(.formatDescriptions)[0].audioStreamBasicDescription!.mChannelsPerFrame
    check(channels == 2, "立體聲保留")
}

func backdropImage(_ folder: String, _ name: String) -> CIImage {
    CIImage(contentsOf: URL(fileURLWithPath: folder + "/" + name + ".jpg"))!
}

func runPhotos(_ out: URL, _ backs: String, _ photos: [String]) throws {
    let names = ["window_light", "velvet_green", "night_bokeh"]
    for (k, path) in photos.enumerated() {
        let photo = loadPhoto(path), size = photo.extent.size
        let b = makeBuffer(Int(size.width), Int(size.height))
        context.render(photo, to: b, bounds: photo.extent, colorSpace: StageRenderer.videoColorSpace)
        CVBufferSetAttachment(b, kCVImageBufferCGColorSpaceKey, StageRenderer.videoColorSpace, .shouldPropagate)
        let t = Date()
        let segmenter = VisionSegmenter(live: false)
        let matteBuffer = makeBuffer(Int(size.width), Int(size.height))
        MatteStabilizer().render(try segmenter.matte(for: b, refreshObjects: true), frame: b, into: matteBuffer)
        print("照片 \(k)：\(Int(Date().timeIntervalSince(t) * 1000)) ms")
        let matte = CIImage.raw(matteBuffer), stem = "photo\(k)"
        saveJPEG(photo, out.appendingPathComponent("\(stem)-0.jpg"))
        saveJPEG(CIImage(cvPixelBuffer: matteBuffer), out.appendingPathComponent("\(stem)-1matte.jpg"))
        var looks: [(String, PreparedBackdrop)] = [names[k % 3], names[(k + 1) % 3]].map {
            ($0, PreparedBackdrop(look: StageLook(backdrop: .builtin($0)), image: backdropImage(backs, $0), size: size))
        }
        looks.append(("room", PreparedBackdrop(look: StageLook(backdrop: .room), image: nil, size: size)))
        for (i, item) in looks.enumerated() {
            let image = StageRenderer.compose(frame: CIImage(cvPixelBuffer: b), matte: matte, backdrop: item.1, seed: 1)
            saveJPEG(image, out.appendingPathComponent("\(stem)-\(i + 2)\(item.0).jpg"))
        }
    }
    // 邊緣放大看：原尺寸裁一塊
    var zooms: [URL] = []
    for (name, x, y) in [("photo2-2night_bokeh", 0.62, 0.62), ("photo2-3window_light", 0.24, 0.62), ("photo0-2window_light", 0.42, 0.62), ("photo1-2velvet_green", 0.62, 0.55)] {
        guard let image = CIImage(contentsOf: out.appendingPathComponent(name + ".jpg")) else { continue }
        let r = CGRect(x: image.extent.width * x, y: image.extent.height * y, width: 420, height: 420).intersection(image.extent).integral
        let url = out.appendingPathComponent("zoom-\(name).jpg")
        saveJPEG(image.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY)), url)
        zooms.append(url)
    }
    saveSheet(zooms, columns: 4, cell: CGSize(width: 420, height: 420), to: out.appendingPathComponent("zoom.jpg"))
    let files = try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("photo") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    saveSheet(files, columns: 5, cell: CGSize(width: 330, height: 330), to: out.appendingPathComponent("sheet.jpg"))
}

/// 把一堆圖拼成一張，方便在 log 裡看。
func saveSheet(_ files: [URL], columns: Int, cell: CGSize, to url: URL) {
    let rows = (files.count + columns - 1) / columns
    let full = CGRect(x: 0, y: 0, width: cell.width * CGFloat(columns), height: cell.height * CGFloat(rows))
    var sheet = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.1)).cropped(to: full)
    for (i, file) in files.enumerated() {
        guard let image = CIImage(contentsOf: file) else { continue }
        let s = min((cell.width - 6) / image.extent.width, (cell.height - 6) / image.extent.height)
        let at = CGRect(x: CGFloat(i % columns) * cell.width + 3, y: full.height - CGFloat(i / columns + 1) * cell.height + 3,
                        width: image.extent.width * s, height: image.extent.height * s)
        sheet = image.stretched(to: at).composited(over: sheet)
    }
    try! context.writeJPEGRepresentation(of: sheet.cropped(to: full), to: url, colorSpace: sRGB,
                                         options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.72])
}

func runVideo(_ out: URL, _ backs: String, _ path: String) async throws {
    let raw = out.appendingPathComponent("raw.mov"), final = out.appendingPathComponent("final.mp4")
    let size = CGSize(width: 1080, height: 1920), rect = CGRect(origin: .zero, size: size)
    let photo = loadPhoto(path, maxSide: 2100).aspectFilled(CGRect(x: 0, y: 0, width: 1160, height: 2062))
    let frames = 24
    try writeVideo(to: raw, size: (1080, 1920), frames: frames, stereo: true) { i, b in
        let t = Double(i) / 30
        let moved = photo.transformed(by: CGAffineTransform(translationX: -40 + 18 * sin(t * 4), y: -60 + 10 * sin(t * 6)))
        context.render(moved.cropped(to: rect), to: b, bounds: rect, colorSpace: StageRenderer.videoColorSpace)
    }
    var t = Date()
    try await MatteAnalyzer.run(video: raw, folder: out, segmenter: VisionSegmenter(live: false))
    print(String(format: "去背每格 %.0f ms", Date().timeIntervalSince(t) * 1000 / Double(frames)))
    let assembly = try await StageAssembly.load(video: raw, folder: out)
    t = Date()
    let look = StageLook(backdrop: .builtin("window_light"))
    try await StageExporter.export(assembly, backdrop: PreparedBackdrop(look: look, image: backdropImage(backs, "window_light"), size: size), to: final)
    print(String(format: "合成每格 %.0f ms", Date().timeIntervalSince(t) * 1000 / Double(frames)))
    let n = try await readFrames(final) { i, b in
        if i == 2 || i == 20 { saveJPEG(CIImage(cvPixelBuffer: b), out.appendingPathComponent("video-\(i).jpg")) }
    }
    check(n == frames, "真照片影片輸出格數 \(n)/\(frames)")
}

let args = Array(CommandLine.arguments.dropFirst())
let out = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
if args[0] != "photos" {
    let probe = out.appendingPathComponent("probe.mov")
    do { try writeVideo(to: probe, size: (640, 360), frames: 12, stereo: false) { _, _ in } } catch {
        print("沒有 HEVC 編碼器（\(error.localizedDescription)），改用 H.264")
        StageCodec.video = .h264
    }
    try? FileManager.default.removeItem(at: probe)
}
switch args[0] {
case "photos": try runPhotos(out, args[2], Array(args[3...]))
case "video": try await runVideo(out, args[2], args[3])
default: try await runSync(out)
}
print(failures == 0 ? "全部通過" : "\(failures) 項失敗")
exit(failures == 0 ? 0 : 1)
