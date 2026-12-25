import CoreImage
import CoreVideo
import Vision

/// 從一格畫面找出要留下的主體。回傳的影像和畫面同尺寸，紅色通道 0～1 代表保留程度。
protocol SubjectSegmenter: AnyObject {
    func matte(for frame: CVPixelBuffer, refreshObjects: Bool) throws -> CIImage
}

/// 用 iOS 內建的兩個模型：
/// 「主體分離」（相簿長按去背那個）負責人＋吉他，「人像分割」負責補頭髮和手指。
final class VisionSegmenter: SubjectSegmenter {
    private let person = VNGeneratePersonSegmentationRequest()
    private let objects = VNGenerateForegroundInstanceMaskRequest()
    private var lastObjects: CVPixelBuffer?

    init(live: Bool) {
        person.qualityLevel = live ? .balanced : .accurate
        person.outputPixelFormat = kCVPixelFormatType_OneComponent8
    }

    func matte(for frame: CVPixelBuffer, refreshObjects: Bool) throws -> CIImage {
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        let handler = VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up)
        let refresh = refreshObjects || lastObjects == nil
        try handler.perform(refresh ? [person, objects] : [person])

        let personBuffer = person.results?.first?.pixelBuffer
        if refresh {
            lastObjects = nil
            if let found = objects.results?.first {
                let keep = Self.instancesToKeep(found, person: personBuffer)
                if !keep.isEmpty {
                    lastObjects = try found.generateScaledMaskForImage(forInstances: keep, from: handler)
                }
            }
        }

        let black = CIImage(color: .black).cropped(to: rect)
        let personImage = personBuffer.map { CIImage.raw($0).stretched(to: rect) }
        guard let object = lastObjects.map({ CIImage.raw($0).stretched(to: rect) }) else {
            return personImage ?? black
        }
        guard let personImage else { return object }
        let reach = object.fastBlur(rect.height * 0.012, in: rect, shrink: 8)
        return Kernels.combine(rect, object, personImage, reach)
    }

    /// 畫面裡可能有好幾個主體（人、吉他、後面的沙發）。留下人，以及貼著人的東西。
    static func instancesToKeep(_ found: VNInstanceMaskObservation, person: CVPixelBuffer?) -> IndexSet {
        let everything = found.allInstances
        guard let person, everything.count > 1 else { return everything }

        let map = found.instanceMask
        CVPixelBufferLockBaseAddress(map, .readOnly)
        CVPixelBufferLockBaseAddress(person, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(map, .readOnly)
            CVPixelBufferUnlockBaseAddress(person, .readOnly)
        }
        guard let mapBase = CVPixelBufferGetBaseAddress(map)?.assumingMemoryBound(to: UInt8.self),
              let personBase = CVPixelBufferGetBaseAddress(person)?.assumingMemoryBound(to: UInt8.self),
              CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent8
        else { return everything }

        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        let pw = CVPixelBufferGetWidth(person), ph = CVPixelBufferGetHeight(person)
        let personRow = CVPixelBufferGetBytesPerRow(person)
        func isPerson(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < w, y < h else { return false }
            return personBase[(y * ph / h) * personRow + x * pw / w] > 100
        }

        let gap = max(2, w / 50)
        var area = [Int: Int](), touching = [Int: Int]()
        var personArea = 0
        for y in stride(from: 0, to: h, by: 2) {
            for x in stride(from: 0, to: w, by: 2) {
                if isPerson(x, y) { personArea += 1 }
                let id = Int(mapBase[y * row + x])
                guard id > 0 else { continue }
                area[id, default: 0] += 1
                if isPerson(x, y) || isPerson(x - gap, y) || isPerson(x + gap, y) || isPerson(x, y - gap) || isPerson(x, y + gap) {
                    touching[id, default: 0] += 1
                }
            }
        }
        guard personArea > 0 else { return everything }
        var keep = IndexSet()
        for id in everything {
            let size = Double(area[id] ?? 0)
            guard size > 0 else { continue }
            if Double(touching[id] ?? 0) / size > 0.12 { keep.insert(id) }
        }
        return keep.isEmpty ? everything : keep
    }
}

/// 讓遮罩在時間上穩定，不閃爍。
final class MatteStabilizer {
    static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])

    private var previousFrame: CVPixelBuffer?
    private var previousMatte: CVPixelBuffer?

    func render(_ matte: CIImage, frame: CVPixelBuffer, into output: CVPixelBuffer) {
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        var result = matte.stretched(to: rect)
        if let previousFrame, let previousMatte {
            let motion = Kernels.motion(rect, CIImage.raw(frame).stretched(to: rect), CIImage.raw(previousFrame).stretched(to: rect))
                .fastBlur(4, in: rect, shrink: 2)
            result = Kernels.temporal(rect, result, CIImage.raw(previousMatte), motion)
        }
        Self.context.render(result, to: output, bounds: rect, colorSpace: nil)
        previousFrame = frame
        previousMatte = output
    }
}
