import CoreGraphics
import Foundation

/// Recognizes the circular four-bar Voice start icon at composer sizes in either
/// theme. The inner waveform is the discriminator; a play triangle won't match.
enum VoiceStartMatcher {
    private struct Match {
        let center: CGPoint
        let score: Double
    }

    static func find(in image: CGImage, composerOnly: Bool = true) -> CGPoint? {
        let width = image.width
        let height = image.height
        guard (38...4096).contains(width), (38...4096).contains(height) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let rendered = pixels.withUnsafeMutableBytes { storage -> Bool in
            guard let context = CGContext(data: storage.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        var matches: [Match] = []
        // Screenshots are normalized to window points. Scan the lower composer
        // area only; the full-image path is used for reference-image checks.
        let scales = composerOnly ? [0.9, 1.0, 1.12, 1.25] : [1.0, 2.0]
        for scale in scales {
            let margin = Int(ceil(17 * scale))
            let top = max(margin, composerOnly ? Int(Double(height) * 0.48) : margin)
            let left = max(margin, composerOnly ? Int(Double(width) * 0.27) : margin)
            guard top < height - margin, left < width - margin else { continue }
            for y in top..<(height - margin) {
                for x in left..<(width - margin) {
                    if let score = score(pixels, width: width, x: x, y: y, scale: scale) {
                        matches.append(Match(center: CGPoint(x: x, y: y), score: score))
                    }
                }
            }
        }
        guard let best = matches.max(by: { $0.score < $1.score }),
              !matches.contains(where: { hypot($0.center.x - best.center.x, $0.center.y - best.center.y) > 18 })
        else { return nil }
        return best.center
    }

    private static func score(_ pixels: [UInt8], width: Int, x: Int, y: Int, scale: Double) -> Double? {
        func sample(_ dx: Double, _ dy: Double) -> Double {
            Double(pixels[(y + Int((dy * scale).rounded())) * width + x + Int((dx * scale).rounded())])
        }
        let background = sample(0, -9)
        let direction: Double = background >= 128 ? 1 : -1
        func contrast(_ dx: Double, _ dy: Double) -> Double { (background - sample(dx, dy)) * direction }
        // Four vertical strokes; the two inner strokes are taller than the outer pair.
        guard contrast(-5, 0) > 85, contrast(-2, 0) > 100, contrast(1.5, 0) > 85,
              contrast(5, 0) > 85, contrast(0, -2) < 70 else { return nil }
        let ink: [(Double, Double)] = [(-5, 1), (-2, -5), (-2, 4), (1.5, -3), (1.5, 3), (5, -1)]
        let gaps: [(Double, Double)] = [(-5, -4), (5, 4), (-2, 8), (1.5, -6), (-8, 0), (8, 0)]
        let inkScore = ink.reduce(0.0) { $0 + contrast($1.0, $1.1) } / Double(ink.count)
        let gapScore = gaps.reduce(0.0) { $0 + abs(contrast($1.0, $1.1)) } / Double(gaps.count)
        guard inkScore > 105, gapScore < 48 else { return nil }
        let inner: [(Double, Double)] = [(-11, 0), (11, 0), (0, -11), (0, 11)]
        let outer: [(Double, Double)] = [(-16, 0), (16, 0), (0, -16), (0, 16)]
        guard inner.allSatisfy({ abs(contrast($0.0, $0.1)) < 52 }),
              outer.filter({ contrast($0.0, $0.1) > 105 }).count >= 3 else { return nil }
        return inkScore - gapScore
    }
}
