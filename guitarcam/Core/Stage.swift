import AVFoundation
import CoreImage

/// 要換成什麼背景。
enum Backdrop: Codable, Hashable {
    case original            // 完全不動
    case room                // 自己的房間，但虛化壓暗
    case builtin(String)     // App 內建
    case custom(String)      // 從相簿選的
}

/// 一支影片的外觀設定。
struct StageLook: Codable, Hashable {
    var backdrop: Backdrop = .builtin("window_light")
    /// 背景虛化 0～1
    var blur: Double = 0.30
    /// 融合：環境光染色、邊緣透光、影子 0～1
    var blend: Double = 0.60
}

/// 依輸出尺寸裁好、模糊好、算好平均色的背景。
final class PreparedBackdrop {
    let look: StageLook
    let plate: CIImage?
    let glow: CIImage?
    let light: CIVector

    /// image 是 nil 代表用自己的房間（每一格現算）。
    init(look: StageLook, image: CIImage?, size: CGSize) {
        self.look = look
        guard let image else {
            plate = nil
            glow = nil
            light = CIVector(x: 0.97, y: 0.97, z: 0.97)
            return
        }
        let rect = CGRect(origin: .zero, size: size)
        let filled = image.aspectFilled(rect)
        let sharp = look.blur < 0.01 ? filled : filled.blur(look.blur * 0.020 * size.height, in: rect)
        let plate = Self.bake(sharp, size: size)
        self.plate = plate
        glow = Self.bake(plate.fastBlur(size.height * 0.05, in: rect, shrink: 8), size: size)
        light = Self.light(from: plate, rect: rect, blend: look.blend)
    }

    private static func bake(_ image: CIImage, size: CGSize) -> CIImage {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_64RGBAHalf,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                             kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        guard let buffer else { return image }
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        StageRenderer.context.render(image, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: space)
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: space])
    }

    /// 背景的平均色決定主體要被染多少、壓暗多少。
    private static func light(from plate: CIImage, rect: CGRect, blend: Double) -> CIVector {
        let average = plate.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: rect)])
        var px = [Float](repeating: 0, count: 4)
        StageRenderer.context.render(average, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                     format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
        let rgb = px[0..<3].map { max(Double($0), 0.0005) }
        let luma = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2]
        let gain = min(max(0.74 + 0.85 * luma.squareRoot(), 0.76), 1.04)
        let tinted = rgb.map { channel -> Double in
            let hue = min(max(channel / luma, 0.45), 1.7)
            return (1 + (hue - 1) * 0.30 * blend) * (1 + (gain - 1) * blend)
        }
        return CIVector(x: tinted[0], y: tinted[1], z: tinted[2])
    }
}

enum StageRenderer {
    static let context = CIContext(options: [.cacheIntermediates: false])
    static let videoColorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    static func compose(frame: CIImage, matte: CIImage, backdrop: PreparedBackdrop, seed: Double) -> CIImage {
        let rect = frame.extent
        let unit = Double(min(rect.width, rect.height)) / 1080

        let plate: CIImage, glow: CIImage
        if let p = backdrop.plate, let g = backdrop.glow {
            plate = p
            glow = g
        } else {
            (plate, glow) = room(frame: frame, matte: matte, look: backdrop.look, unit: unit)
        }

        let core = Kernels.core(rect, matte.blur(2.2 * unit, in: rect))
        let inner = Kernels.premultiply(rect, frame, core).blur(5 * unit, in: rect)
        let soft = matte.fastBlur(16 * unit, in: rect)
        let shadow = matte
            .transformed(by: CGAffineTransform(translationX: 14 * unit, y: -18 * unit))
            .fastBlur(42 * unit, in: rect, shrink: 8)
        return Kernels.stage(rect, frame, matte, core, inner, soft, shadow, plate, glow, backdrop.light,
                             backdrop.look.blend, seed)
    }

    /// 自己的房間虛化：先把人挖掉再模糊，人的邊緣才不會有一圈光暈。
    private static func room(frame: CIImage, matte: CIImage, look: StageLook, unit: Double) -> (CIImage, CIImage) {
        let rect = frame.extent
        let wide = matte.fastBlur(10 * unit, in: rect)
        let hole = Kernels.premultiplyInverse(rect, frame, wide)
        let dim = 0.80 - 0.35 * look.blend
        func fill(_ radius: Double) -> CIImage {
            // 挖掉的洞用更大範圍的模糊補起來
            let near = hole.fastBlur(radius, in: rect, shrink: 4)
            let far = Kernels.unpremultiply(rect, hole.fastBlur(260 * unit, in: rect, shrink: 16))
            return near.composited(over: far)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: dim, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: dim, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: dim, w: 0),
                ])
        }
        return (fill((8 + 52 * look.blur) * unit), fill(110 * unit))
    }
}

// MARK: - 接到 AVFoundation，播放預覽和匯出共用同一套合成

final class StageInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    let videoTrack: CMPersistentTrackID
    let matteTrack: CMPersistentTrackID
    let backdrop: PreparedBackdrop

    init(timeRange: CMTimeRange, videoTrack: CMPersistentTrackID, matteTrack: CMPersistentTrackID, backdrop: PreparedBackdrop) {
        self.timeRange = timeRange
        self.videoTrack = videoTrack
        self.matteTrack = matteTrack
        self.backdrop = backdrop
        requiredSourceTrackIDs = [NSNumber(value: videoTrack), NSNumber(value: matteTrack)]
    }
}

final class StageCompositor: NSObject, AVVideoCompositing {
    let sourcePixelBufferAttributes: [String: Any]? = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard let instruction = request.videoCompositionInstruction as? StageInstruction,
                  let video = request.sourceFrame(byTrackID: instruction.videoTrack),
                  let output = request.renderContext.newPixelBuffer()
            else {
                request.finish(with: StageError.missingFrame)
                return
            }
            let frame = CIImage(cvPixelBuffer: video)
            var image = frame
            if let matte = request.sourceFrame(byTrackID: instruction.matteTrack) {
                let seed = (request.compositionTime.seconds * 997).truncatingRemainder(dividingBy: 251).rounded()
                image = StageRenderer.compose(frame: frame, matte: CIImage.raw(matte).stretched(to: frame.extent),
                                              backdrop: instruction.backdrop, seed: seed)
            }
            StageRenderer.context.render(image, to: output, bounds: frame.extent, colorSpace: StageRenderer.videoColorSpace)
            request.finish(withComposedVideoFrame: output)
        }
    }
}

enum StageError: LocalizedError {
    case missingFrame
    case noVideo
    case reading(String)
    case writing(String)

    var errorDescription: String? {
        switch self {
        case .missingFrame: return "讀不到這一格畫面"
        case .noVideo: return "這支影片裡沒有畫面"
        case .reading(let why): return "讀取影片失敗：\(why)"
        case .writing(let why): return "寫入影片失敗：\(why)"
        }
    }
}
