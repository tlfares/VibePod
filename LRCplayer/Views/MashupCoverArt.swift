import CoreGraphics
import CoreImage
import CoreText
import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Covers a mashup can get in the library, drawn from both songs' covers
/// (square, `side` pixels). Core Graphics only: no screen needed.
enum MashupCoverArt {
    struct Covers: @unchecked Sendable {
        var vocals: CGImage?
        var music: CGImage?
    }

    // MARK: Halves

    /// The vocals' cover on the left, the music's on the right: the middle
    /// of each, where what it shows usually is.
    static func halves(_ covers: Covers, side: Int) -> CGImage? {
        draw(side: side) { context, s in
            fill(CGRect(x: 0, y: 0, width: s / 2, height: s), with: covers.vocals, in: context)
            fill(CGRect(x: s / 2, y: 0, width: s / 2, height: s), with: covers.music, in: context)
            seam(from: CGPoint(x: s / 2, y: -2), to: CGPoint(x: s / 2, y: s + 2), side: s, in: context)
        }
    }

    // MARK: Mosaic

    /// Four tiles, each cover twice, corner to corner.
    static func mosaic(_ covers: Covers, side: Int) -> CGImage? {
        draw(side: side) { context, s in
            let half = s / 2
            fill(CGRect(x: 0, y: 0, width: half, height: half), with: covers.vocals, in: context)
            fill(CGRect(x: half, y: 0, width: half, height: half), with: covers.music, in: context)
            fill(CGRect(x: 0, y: half, width: half, height: half), with: covers.music, in: context)
            fill(CGRect(x: half, y: half, width: half, height: half), with: covers.vocals, in: context)
        }
    }

    // MARK: Vinyl

    /// The vocals' cover as the sleeve, the record coming out of it with the
    /// music's cover on its label.
    static func vinyl(_ covers: Covers, side: Int, backdrop: CGImage?) -> CGImage? {
        draw(side: side) { context, s in
            if let backdrop {
                context.draw(flipped: backdrop, in: CGRect(x: 0, y: 0, width: s, height: s))
            }
            // A little darker: the record is black.
            context.setFillColor(gray: 0, alpha: 0.28)
            context.fill(CGRect(x: 0, y: 0, width: s, height: s))

            let sleeveSide = s * 0.54
            let radius = sleeveSide * 0.485
            let labelRadius = radius * 0.34
            let gap = labelRadius + s * 0.012
            let left = (s - (sleeveSide + gap + radius)) / 2
            let sleeve = CGRect(x: left, y: (s - sleeveSide) / 2, width: sleeveSide, height: sleeveSide)
            let center = CGPoint(x: sleeve.maxX + gap, y: s / 2)

            record(center: center, radius: radius, labelRadius: labelRadius, label: covers.music, side: s, in: context)

            // The sleeve, a little thick, its shadow on the record.
            let shape = CGPath(roundedRect: sleeve, cornerWidth: s * 0.004, cornerHeight: s * 0.004, transform: nil)
            context.saveGState()
            context.setShadow(offset: CGSize(width: s * 0.006, height: s * 0.014), blur: s * 0.05,
                              color: CGColor(gray: 0, alpha: 0.6))
            context.addPath(shape)
            context.setFillColor(gray: 0.08, alpha: 1)
            context.fillPath()
            context.restoreGState()
            context.saveGState()
            context.addPath(shape)
            context.clip()
            fill(sleeve, with: covers.vocals, in: context)
            // Light on the board's edge.
            let edge = CGGradient(colorsSpace: nil, colors: [CGColor(gray: 1, alpha: 0.16), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 1])!
            context.drawLinearGradient(edge, start: CGPoint(x: sleeve.minX, y: 0), end: CGPoint(x: sleeve.minX + s * 0.025, y: 0), options: [])
            context.restoreGState()
            context.addPath(shape)
            context.setStrokeColor(gray: 1, alpha: 0.1)
            context.setLineWidth(s * 0.0015)
            context.strokePath()
        }
    }

    private static func record(center: CGPoint, radius: CGFloat, labelRadius: CGFloat, label: CGImage?, side s: CGFloat, in context: CGContext) {
        let disc = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: s * 0.012), blur: s * 0.045, color: CGColor(gray: 0, alpha: 0.55))
        context.setFillColor(gray: 0.04, alpha: 1)
        context.fillEllipse(in: disc)
        context.restoreGState()

        context.saveGState()
        context.addEllipse(in: disc)
        context.clip()
        // Vinyl: a little lighter toward the middle.
        let body = CGGradient(colorsSpace: nil, colors: [CGColor(gray: 0.11, alpha: 1), CGColor(gray: 0.045, alpha: 1)] as CFArray, locations: [0, 1])!
        context.drawRadialGradient(body, startCenter: center, startRadius: labelRadius, endCenter: center, endRadius: radius, options: [])
        // The grooves, and the gaps between the tracks.
        var r = labelRadius * 1.12
        var index = 0
        let step = s * 0.0032
        let gaps: [CGFloat] = [0.52, 0.68, 0.83]
        while r < radius * 0.965 {
            let inGap = gaps.contains { abs(r / radius - $0) < 0.012 }
            context.setStrokeColor(gray: 1, alpha: inGap ? 0 : (index % 2 == 0 ? 0.05 : 0.025))
            context.setLineWidth(s * 0.0011)
            context.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            r += step
            index += 1
        }
        // Light caught by the grooves, on two opposite sides: thin wedges,
        // brighter toward two angles.
        let wedges = 240
        for i in 0..<wedges {
            let from = CGFloat(i) / CGFloat(wedges) * 2 * .pi
            let to = CGFloat(i + 1) / CGFloat(wedges) * 2 * .pi
            let middle = (from + to) / 2 + .pi / 5
            let light = 0.12 * pow(max(0, cos(middle)), 14) + 0.08 * pow(max(0, -cos(middle)), 14)
            guard light > 0.003 else { continue }
            context.move(to: center)
            context.addArc(center: center, radius: radius, startAngle: from, endAngle: to + 0.002, clockwise: false)
            context.closePath()
            context.setFillColor(gray: 1, alpha: light)
            context.fillPath()
        }
        context.restoreGState()

        // The rim.
        context.setStrokeColor(gray: 1, alpha: 0.12)
        context.setLineWidth(s * 0.002)
        context.strokeEllipse(in: disc.insetBy(dx: s * 0.001, dy: s * 0.001))

        // The label, and the hole.
        let labelRect = CGRect(x: center.x - labelRadius, y: center.y - labelRadius, width: labelRadius * 2, height: labelRadius * 2)
        context.saveGState()
        context.addEllipse(in: labelRect)
        context.clip()
        fill(labelRect, with: label, in: context)
        context.restoreGState()
        context.setStrokeColor(gray: 0, alpha: 0.35)
        context.setLineWidth(s * 0.003)
        context.strokeEllipse(in: labelRect)
        let hole = labelRadius * 0.075
        context.setFillColor(gray: 0.03, alpha: 1)
        context.fillEllipse(in: CGRect(x: center.x - hole, y: center.y - hole, width: hole * 2, height: hole * 2))
    }

    // MARK: Title

    /// Both covers melted into one field of their colors, for the title to
    /// go on: each cover's colors region by region, the vocals' from the top
    /// left, the music's toward the bottom right; lifted out of the dark, so
    /// a cover's shadows don't come out as a black patch.
    static func backdrop(_ covers: Covers, side: Int) -> CGImage? {
        let n = 5
        let first = cells(of: covers.vocals, n: n)
        let second = cells(of: covers.music, n: n)
        var grid = [UInt8](repeating: 255, count: n * n * 4)
        for y in 0..<n {
            for x in 0..<n {
                let t = Double(x + y) / Double(2 * (n - 1))
                let w = min(1, max(0, (t - 0.35) / 0.3))
                let music = w * w * (3 - 2 * w)
                let a = first[y * n + x], b = second[y * n + x]
                let mixed = (a.0 + (b.0 - a.0) * music, a.1 + (b.1 - a.1) * music, a.2 + (b.2 - a.2) * music)
                let color = lifted(mixed)
                let i = (y * n + x) * 4
                grid[i] = UInt8((color.0 * 255).rounded())
                grid[i + 1] = UInt8((color.1 * 255).rounded())
                grid[i + 2] = UInt8((color.2 * 255).rounded())
            }
        }
        guard let tiny = grid.withUnsafeMutableBytes({ bytes -> CGImage? in
            CGContext(data: bytes.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }) else { return nil }
        let s = CGFloat(side)
        let square = CGRect(x: 0, y: 0, width: s, height: s)
        var image = CIImage(cgImage: tiny)
            .samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: s / CGFloat(n), y: s / CGFloat(n)))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(s) * 0.07)
            .cropped(to: square)
        let context = CIContext(options: [.cacheIntermediates: false])
        // Pale covers: darker, for white words to be read on it.
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: square)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let luminance = (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
        if luminance > 0.42 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: log2(0.42 / luminance) * 1.6])
        }
        return context.createCGImage(image, from: square)
    }

    /// A cover's average colors, `n` by `n` regions from the top left.
    private static func cells(of image: CGImage?, n: Int) -> [(Double, Double, Double)] {
        let k = 8
        let w = n * k
        guard let image else { return Array(repeating: (0.2, 0.2, 0.22), count: n * n) }
        var pixels = [UInt8](repeating: 0, count: w * w * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: w, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            // Cropped to fill, like the covers drawn.
            let scale = max(CGFloat(w) / CGFloat(image.width), CGFloat(w) / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.draw(image, in: CGRect(x: (CGFloat(w) - size.width) / 2, y: (CGFloat(w) - size.height) / 2, width: size.width, height: size.height))
            return true
        }
        guard drawn else { return Array(repeating: (0.2, 0.2, 0.22), count: n * n) }
        // The bitmap's first row is the top.
        var cells: [(Double, Double, Double)] = []
        for cy in 0..<n {
            for cx in 0..<n {
                var r = 0.0, g = 0.0, b = 0.0
                for y in cy * k..<(cy + 1) * k {
                    for x in cx * k..<(cx + 1) * k {
                        let i = (y * w + x) * 4
                        r += Double(pixels[i])
                        g += Double(pixels[i + 1])
                        b += Double(pixels[i + 2])
                    }
                }
                let count = Double(k * k) * 255
                cells.append((r / count, g / count, b / count))
            }
        }
        return cells
    }

    /// Out of the dark and a little richer: a black region becomes its own
    /// color, deep, never black.
    private static func lifted(_ color: (Double, Double, Double)) -> (Double, Double, Double) {
        let (r, g, b) = color
        let maximum = max(r, g, b), minimum = min(r, g, b)
        let delta = maximum - minimum
        var hue = 0.0
        if delta > 0.0001 {
            if maximum == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maximum == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        let saturation = maximum > 0 ? delta / maximum : 0
        let value = 0.3 + 0.62 * maximum
        let richer = min(1, saturation * 1.3)
        // Back to RGB.
        let c = value * richer
        let h = hue * 6
        let x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1))
        let m = value - c
        let (r1, g1, b1): (Double, Double, Double) = switch Int(h) % 6 {
        case 0: (c, x, 0)
        case 1: (x, c, 0)
        case 2: (0, c, x)
        case 3: (0, x, c)
        case 4: (x, 0, c)
        default: (c, 0, x)
        }
        return (r1 + m, g1 + m, b1 + m)
    }

    /// The title big at the bottom, the artists under it, "MASHUP" above.
    static func title(backdrop: CGImage?, label: String, title: String, artists: String, side: Int) -> CGImage? {
        draw(side: side) { context, s in
            let square = CGRect(x: 0, y: 0, width: s, height: s)
            if let backdrop { context.draw(flipped: backdrop, in: square) }
            // Darker where the words are.
            let shade = CGGradient(colorsSpace: nil, colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.42)] as CFArray, locations: [0, 1])!
            context.drawLinearGradient(shade, start: CGPoint(x: 0, y: s * 0.35), end: CGPoint(x: 0, y: s), options: [])
            let top = CGGradient(colorsSpace: nil, colors: [CGColor(gray: 0, alpha: 0.2), CGColor(gray: 0, alpha: 0)] as CFArray, locations: [0, 1])!
            context.drawLinearGradient(top, start: .zero, end: CGPoint(x: 0, y: s * 0.22), options: [])
            context.setShadow(offset: .zero, blur: s * 0.02, color: CGColor(gray: 0, alpha: 0.22))

            let margin = s * 0.075
            let width = s - margin * 2
            // The label: small capitals, spaced out.
            let labelSize = s * 0.042
            let labelText = text(label.uppercased(), size: labelSize, weight: .semibold, alpha: 0.88, kern: labelSize * 0.14)
            drawText(labelText, in: CGRect(x: margin, y: margin, width: width, height: labelSize * 1.4), context: context)

            // The artists, one line, at the bottom.
            let artistsSize = s * 0.038
            let artistsText = text(artists, size: artistsSize, weight: .semibold, alpha: 0.72, truncates: true)
            let artistsHeight = artistsSize * 1.3
            let artistsTop = s - margin - artistsHeight
            drawText(artistsText, in: CGRect(x: margin, y: artistsTop, width: width, height: artistsHeight), context: context)

            // The title: as big as fits in three lines, no word cut; each
            // song on its own line.
            var title = title
            if let cross = title.range(of: " × ") { title.replaceSubrange(cross, with: "\n× ") }
            let titleBottom = artistsTop - s * 0.012
            var size = s * 0.13
            var titleText = text(title, size: size, weight: .bold, lineHeight: 0.95)
            var height = measure(titleText, width: width)
            while size > s * 0.06, height > size * 0.95 * 3.3 || widestWord(title, size: size) > width {
                size *= 0.94
                titleText = text(title, size: size, weight: .bold, lineHeight: 0.95)
                height = measure(titleText, width: width)
            }
            let shown = min(height, size * 0.95 * 3.3)
            drawText(titleText, in: CGRect(x: margin, y: titleBottom - shown, width: width, height: shown), context: context)
        }
    }

    // MARK: A remix's

    /// The cover as it is.
    static func plain(_ cover: CGImage?, side: Int) -> CGImage? {
        guard let cover else { return nil }
        return draw(side: side) { context, s in fill(CGRect(x: 0, y: 0, width: s, height: s), with: cover, in: context) }
    }

    /// The cover cut in strips, some of them slipped sideways.
    static func slices(_ cover: CGImage?, seed: Int, side: Int) -> CGImage? {
        guard let cover else { return nil }
        return draw(side: side) { context, s in
            var random = RemixRandom(seed + 7)
            var y: CGFloat = 0
            var previous: CGFloat = 0
            while y < s {
                let height = min(s - y, s * CGFloat(0.045 + 0.10 * random.unit()))
                var shift = CGFloat(random.unit() * 2 - 1) * s * 0.17
                // Never two strips that look like one.
                if abs(shift - previous) < s * 0.05 { shift = previous > 0 ? previous - s * 0.12 : previous + s * 0.12 }
                previous = shift
                context.saveGState()
                context.clip(to: CGRect(x: 0, y: y, width: s, height: height))
                // What leaves on one side comes back on the other.
                for turn in [-1, 0, 1] as [CGFloat] {
                    fill(CGRect(x: shift + turn * s, y: 0, width: s, height: s), with: cover, in: context)
                }
                context.restoreGState()
                y += height
            }
        }
    }

    // MARK: Text

    enum Weight {
        case semibold, bold
    }

    private static func font(size: CGFloat, weight: Weight) -> CTFont {
        #if canImport(UIKit)
        UIFont.systemFont(ofSize: size, weight: weight == .bold ? .bold : .semibold) as CTFont
        #else
        NSFont.systemFont(ofSize: size, weight: weight == .bold ? .bold : .semibold) as CTFont
        #endif
    }

    static func text(_ string: String, size: CGFloat, weight: Weight, alpha: CGFloat = 1, color: CGColor? = nil, kern: CGFloat = 0,
                             lineHeight: CGFloat = 1, truncates: Bool = false) -> NSAttributedString {
        var settings: [CTParagraphStyleSetting] = []
        var multiple = lineHeight
        var breaking: CTLineBreakMode = truncates ? .byTruncatingTail : .byWordWrapping
        withUnsafeBytes(of: &multiple) { settings.append(CTParagraphStyleSetting(spec: .lineHeightMultiple, valueSize: MemoryLayout<CGFloat>.size, value: $0.baseAddress!)) }
        withUnsafeBytes(of: &breaking) { settings.append(CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size, value: $0.baseAddress!)) }
        let paragraph = CTParagraphStyleCreate(settings, settings.count)
        return NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font(size: size, weight: weight),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color ?? CGColor(gray: 1, alpha: alpha),
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph
        ])
    }

    private static func measure(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        let setter = CTFramesetterCreateWithAttributedString(text)
        return ceil(CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: 0, length: 0), nil,
                                                                CGSize(width: width, height: .greatestFiniteMagnitude), nil).height)
    }

    private static func widestWord(_ string: String, size: CGFloat) -> CGFloat {
        string.split(whereSeparator: \.isWhitespace).map { word in
            CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text(String(word), size: size, weight: .bold)), nil, nil, nil)
        }.max() ?? 0
    }

    /// `rect` from the top left, like the rest.
    static func drawText(_ text: NSAttributedString, in rect: CGRect, context: CGContext) {
        let setter = CTFramesetterCreateWithAttributedString(text)
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: CGRect(origin: .zero, size: rect.size), transform: nil), nil)
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    // MARK: Drawing

    /// A square bitmap, counted from the top left.
    static func draw(side: Int, _ body: (CGContext, CGFloat) -> Void) -> CGImage? {
        guard side > 0, let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let s = CGFloat(side)
        context.translateBy(x: 0, y: s)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: s, height: s))
        body(context, s)
        return context.makeImage()
    }

    /// A cover filling `rect` (cropped to it), or a dark square.
    static func fill(_ rect: CGRect, with image: CGImage?, in context: CGContext) {
        guard let image, image.width > 0, image.height > 0 else {
            context.setFillColor(gray: 0.16, alpha: 1)
            context.fill(rect)
            return
        }
        let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        let drawn = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.saveGState()
        context.clip(to: rect)
        context.draw(flipped: image, in: CGRect(x: rect.midX - drawn.width / 2, y: rect.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
        context.restoreGState()
    }

    /// The line where two covers meet, lit like an edge.
    private static func seam(from start: CGPoint, to end: CGPoint, side s: CGFloat, in context: CGContext) {
        context.saveGState()
        context.setShadow(offset: .zero, blur: s * 0.02, color: CGColor(gray: 0, alpha: 0.45))
        context.setStrokeColor(gray: 1, alpha: 0.9)
        context.setLineWidth(s * 0.006)
        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()
        context.restoreGState()
    }
}

#if canImport(UIKit)
extension MashupCoverArt {
    /// A cover's pixels, the right way up.
    static func bitmap(_ image: UIImage?) -> CGImage? {
        guard let image else { return nil }
        if image.imageOrientation == .up, let pixels = image.cgImage { return pixels }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(at: .zero)
        }.cgImage
    }
}
#endif

extension CGContext {
    /// An image the right way up in a context counted from the top left.
    func draw(flipped image: CGImage, in rect: CGRect) {
        saveGState()
        translateBy(x: rect.minX, y: rect.maxY)
        scaleBy(x: 1, y: -1)
        draw(image, in: CGRect(origin: .zero, size: rect.size))
        restoreGState()
    }
}
