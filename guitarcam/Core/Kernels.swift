import CoreImage

/// 自訂的 Core Image 濾鏡。原始碼在執行時編譯，不需要改 Xcode 的編譯參數。
enum Kernels {
    static let combine = color("gc_combine")
    static let motion = color("gc_motion")
    static let temporal = color("gc_temporal")
    static let core = color("gc_core")
    static let premultiply = color("gc_premultiply")
    static let premultiplyInverse = color("gc_premultiply_inverse")
    static let unpremultiply = color("gc_unpremultiply")
    static let stage = color("gc_stage")

    private static let all: [CIKernel] = {
        do {
            return try CIKernel.kernels(withMetalString: source)
        } catch {
            fatalError("影像濾鏡編譯失敗：\(error)")
        }
    }()

    private static func color(_ name: String) -> CIColorKernel {
        guard let kernel = all.first(where: { $0.name == name }) as? CIColorKernel else {
            fatalError("找不到影像濾鏡 \(name)")
        }
        return kernel
    }

    private static let source = """
    #include <metal_stdlib>
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    static inline float gc_luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    // 主體（人＋吉他）遮罩為主，人像遮罩補它漏掉的地方；離主體太遠的人像誤判不採用。
    [[stitchable]] float4 gc_combine(coreimage::sample_t object, coreimage::sample_t person, coreimage::sample_t reach) {
        float a = max(object.r, person.r * smoothstep(0.05, 0.40, reach.r));
        return float4(a, a, a, 1.0);
    }

    [[stitchable]] float4 gc_motion(coreimage::sample_t current, coreimage::sample_t previous) {
        float3 d = abs(current.rgb - previous.rgb);
        float m = max(d.r, max(d.g, d.b));
        return float4(m, m, m, 1.0);
    }

    // 沒在動的地方慢慢變（琴頭不會忽隱忽現），有在動的地方立刻跟上（刷弦的手不會拖影）。
    [[stitchable]] float4 gc_temporal(coreimage::sample_t current, coreimage::sample_t previous, coreimage::sample_t motion) {
        float moving = smoothstep(0.03, 0.11, motion.r);
        float follow = current.r >= previous.r ? 0.60 : 0.22;
        float a = mix(previous.r, current.r, max(moving, follow));
        return float4(a, a, a, 1.0);
    }

    // 確定在主體內側的範圍：遮罩稍微模糊後還接近全白的地方
    [[stitchable]] float4 gc_core(coreimage::sample_t softened) {
        float c = smoothstep(0.86, 0.995, softened.r);
        return float4(c, c, c, 1.0);
    }

    [[stitchable]] float4 gc_premultiply(coreimage::sample_t frame, coreimage::sample_t core) {
        return float4(frame.rgb * core.r, core.r);
    }

    [[stitchable]] float4 gc_premultiply_inverse(coreimage::sample_t frame, coreimage::sample_t matte) {
        float c = 1.0 - smoothstep(0.01, 0.20, matte.r);
        return float4(frame.rgb * c, c);
    }

    [[stitchable]] float4 gc_unpremultiply(coreimage::sample_t s) {
        return float4(s.rgb / max(s.a, 0.002), 1.0);
    }

    // 合成。inner：主體內側顏色往外延伸，用來蓋掉邊緣殘留的原本房間顏色。
    [[stitchable]] float4 gc_stage(coreimage::sample_t frame, coreimage::sample_t matte, coreimage::sample_t core, coreimage::sample_t inner,
                                   coreimage::sample_t soft, coreimage::sample_t shadow,
                                   coreimage::sample_t plate, coreimage::sample_t glow,
                                   float3 light, float blend, float seed, coreimage::destination dest) {
        // 往內收一點點，並且只有確定在主體內側的像素才用原色；邊緣改用內側延伸出來的顏色
        float a = smoothstep(0.30, 0.96, matte.r);
        float3 clean = inner.a > 0.02 ? inner.rgb / inner.a : frame.rgb;
        float3 subject = mix(clean, frame.rgb, max(core.r, 1.0 - smoothstep(0.02, 0.10, inner.a)));
        subject *= light;

        float band = a * saturate(1.0 - soft.r) * 1.8 * blend;
        subject += glow.rgb * band * (1.0 - saturate(subject));

        float3 back = plate.rgb * (1.0 - 0.50 * blend * shadow.r);
        float3 c = mix(back, subject, a);

        float2 p = floor(dest.coord());
        float n = fract(sin(dot(p + seed, float2(12.9898, 78.233))) * 43758.5453) - 0.5;
        c += n * 0.030 * sqrt(max(gc_luma(c), 0.0) + 0.0004);
        return float4(max(c, 0.0), 1.0);
    }
    """
}

extension CIColorKernel {
    func callAsFunction(_ extent: CGRect, _ arguments: Any...) -> CIImage {
        apply(extent: extent, arguments: arguments) ?? CIImage.empty()
    }
}

extension CIImage {
    /// 不做色彩轉換的讀法，遮罩專用。
    static func raw(_ buffer: CVPixelBuffer) -> CIImage {
        CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    }

    func stretched(to rect: CGRect) -> CIImage {
        let sx = rect.width / extent.width, sy = rect.height / extent.height
        return transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            .cropped(to: rect)
    }

    func aspectFilled(_ rect: CGRect) -> CIImage {
        let s = max(rect.width / extent.width, rect.height / extent.height)
        let w = extent.width * s, h = extent.height * s
        return transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .transformed(by: CGAffineTransform(translationX: rect.midX - w / 2, y: rect.midY - h / 2))
            .cropped(to: rect)
    }

    /// 大範圍模糊先縮小再算，省電又快，結果看不出差別。
    func fastBlur(_ radius: Double, in rect: CGRect, shrink: CGFloat = 4) -> CIImage {
        let small = CGRect(x: 0, y: 0, width: (rect.width / shrink).rounded(), height: (rect.height / shrink).rounded())
        return stretched(to: small)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: radius / Double(shrink))
            .cropped(to: small)
            .stretched(to: rect)
    }

    func blur(_ radius: Double, in rect: CGRect) -> CIImage {
        clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: rect)
    }
}
