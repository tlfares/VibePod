import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import simd
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Two colours a cover is drawn with, its shadows in one and its lights in
/// the other (sRGB, 0 to 1).
struct RemixInk: Hashable, Sendable {
    var dark: SIMD3<Float>
    var light: SIMD3<Float>
}

/// Covers a remix can get in the library, drawn from its song's (square,
/// `side` pixels). Core Graphics and Core Image only: no screen needed.
struct RemixCoverArt: @unchecked Sendable {
    let side: Int
    /// The song's cover, cropped to a square.
    let cover: Pixels
    /// Its lights and shadows, brought out of the dark if it needs it.
    let grey: [Float]
    /// 0: a cover with light in it, 1: nearly black.
    let darkness: Float
    let seed: Int
    let title: String
    /// The remix's loudness from start to end, 0 to 1.
    let levels: [Float]

    init?(cover image: CGImage?, seed: Int, title: String, levels: [Float], side: Int) {
        guard let image, let square = MashupCoverArt.plain(image, side: side), let cover = Pixels(square, side: side) else { return nil }
        self.side = side
        self.cover = cover
        self.seed = seed
        self.title = title
        self.levels = levels
        (grey, darkness) = Self.plate(square, side: side)
    }

    // MARK: Lights and shadows

    /// The cover in black and white. A dark one is spread over the whole
    /// range, for its picture to be seen once in two colours: otherwise all
    /// of it falls in the darker one.
    private static func plate(_ image: CGImage, side: Int) -> ([Float], Float) {
        let square = CIImage(cgImage: image)
        guard let noir = pixels(square.applyingFilter("CIPhotoEffectNoir"), side: side) else { return (Array(repeating: 0.5, count: side * side), 0) }
        var grey = noir.values.map { Float($0.y) / 255 }
        let count = Float(side * side)
        let darkness = 1 - smooth(grey.reduce(0) { $0 + linear($1) } / count, 0.05, 0.15)
        guard darkness > 0 else { return (grey, 0) }
        // Its own lights rather than the filter's, which blackens the
        // shadows. Raised that much, a photo shows its grain: smoothed.
        func lights(_ image: CIImage) -> [UInt8] {
            pixels(image, side: side)?.values.map { UInt8(min(255, (Float($0.x) * 0.299 + Float($0.y) * 0.587 + Float($0.z) * 0.114).rounded())) } ?? []
        }
        func counted(_ lights: [UInt8]) -> [Int] {
            var histogram = [Int](repeating: 0, count: 256)
            for light in lights { histogram[Int(light)] += 1 }
            return histogram
        }
        var shades = lights(square)
        guard shades.count == grey.count else { return (grey, 0) }
        var histogram = counted(shades)
        // A few words or a drawing on a plain dark ground: the ground stays
        // dark, there's nothing in it but dust.
        let plain = smooth((0..<240).map { Float(histogram[$0..<($0 + 16)].reduce(0, +)) }.max()! / count, 0.62, 0.85)
        if plain < 0.5 {
            let soft = lights(square.applyingFilter("CINoiseReduction", parameters: ["inputNoiseLevel": 0.03, "inputSharpness": 0.5]))
            if soft.count == shades.count {
                shades = soft
                histogram = counted(shades)
            }
        }
        // Its brightest points become white and its black black, then what's
        // between is raised until there's as much light as in an ordinary
        // cover.
        var top = 255, bottom = 0, above = 0, below = 0
        while top > 40, above < Int(count * 0.004) {
            above += histogram[top]
            top -= 1
        }
        while bottom < top - 30, below < Int(count * (0.01 + 0.94 * plain)) {
            below += histogram[bottom]
            bottom += 1
        }
        let black = Float(max(0, bottom - 1)) / 255, white = Float(top) / 255
        func raised(_ i: Int, _ power: Float) -> Float { powf(min(1, max(0, (Float(i) / 255 - black) / (white - black))), power) }
        var low: Float = 0.42, high: Float = 1.6
        for _ in 0..<12 {
            let middle = (low + high) / 2
            var sum: Float = 0
            for (i, n) in histogram.enumerated() where n > 0 { sum += linear(raised(i, middle)) * Float(n) }
            if sum / count > 0.2 { low = middle } else { high = middle }
        }
        let power = (low + high) / 2
        let table = (0..<256).map { raised($0, power + (max(1, power) - power) * plain) }
        for i in grey.indices { grey[i] += (table[Int(shades[i])] - grey[i]) * darkness }
        return (grey, darkness)
    }

    private static func pixels(_ image: CIImage, side: Int) -> Pixels? { render(image, side: side).flatMap { Pixels($0, side: side) } }

    /// The shadows' colour, deep but seen: on a dark cover most of the
    /// picture is made of it.
    func ink(_ ink: RemixInk) -> RemixInk {
        let value = ink.dark.max()
        let lifted = max(value, 0.34)
        guard darkness > 0, value < lifted else { return ink }
        let raised = value + (lifted - value) * darkness
        return RemixInk(dark: value > 0.01 ? ink.dark * (raised / value) : SIMD3(repeating: raised * 0.6), light: ink.light)
    }

    // MARK: Two tones

    func tones(_ ink: RemixInk) -> Pixels {
        let ink = self.ink(ink)
        let dark = Self.linear(ink.dark), light = Self.linear(ink.light)
        // A little more contrast: past both colours, unless it's dark.
        let contrast = 0.08 * (1 - darkness)
        let table = (0..<256).map { i -> SIMD4<UInt8> in
            let l = Self.linear(Float(i) / 255)
            return Self.bytes(Self.gamma(Self.mix(dark, light, l + (l - 0.5) * contrast)))
        }
        var out = Pixels(side: side)
        for i in out.values.indices { out.values[i] = table[Int(min(1, max(0, grey[i])) * 255)] }
        return out
    }

    /// The cover as it is, or in two colours.
    private func base(_ ink: RemixInk?) -> Pixels { ink.map(tones) ?? cover }

    // MARK: Halftone

    /// Printed in dots, two inks: big dots in the shadows, small ones in the
    /// lights.
    func halftone(_ ink: RemixInk) -> CGImage? {
        let paper = Self.mix(ink.light, SIMD3(repeating: 1), 0.12)
        let dark = Self.mix(ink.dark, ink.dark / max(ink.dark.max(), 0.01) * 0.3, 0.5)
        let size = Float(side) / 62
        let turn = 2 * Float.pi / size
        let (c, s) = (cosf(.pi / 4), sinf(.pi / 4))
        let edge = size / 5
        var out = Pixels(side: side)
        for y in 0..<side {
            for x in 0..<side {
                let u = (Float(x) * c + Float(y) * s) * turn, v = (Float(y) * c - Float(x) * s) * turn
                let screen = (cosf(u) + cosf(v)) / 4 + 0.5
                // Printed a little lighter than seen, never flat.
                let light = 0.07 + 0.9 * powf(min(1, max(0, grey[y * side + x])), 0.85)
                let covered = min(1, max(0, (screen - light) * edge + 0.5))
                out.values[y * side + x] = Self.bytes(Self.mix(paper, dark, covered))
            }
        }
        return out.image
    }

    // MARK: Neon

    /// Its outlines in glowing tubes, in the dark.
    func neon(_ ink: RemixInk) -> CGImage? {
        let night = ink.dark / max(ink.dark.max(), 0.01) * 0.11
        guard let plate = Pixels(grey: grey, side: side).image else { return nil }
        let scale = Double(side) / 1000
        let smooth = CIImage(cgImage: plate).clampedToExtent()
            .applyingFilter("CIMedianFilter")
            .applyingGaussianBlur(sigma: 3.2 * scale)
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
        guard let soft = Self.render(smooth, side: side).flatMap({ Pixels($0, side: side) }) else { return nil }
        var edges = [Float](repeating: 0, count: side * side)
        func at(_ x: Int, _ y: Int) -> Float { Float(soft.values[min(side - 1, max(0, y)) * side + min(side - 1, max(0, x))].y) / 255 }
        for y in 0..<side {
            for x in 0..<side {
                let dx = at(x + 2, y) - at(x - 2, y), dy = at(x, y + 2) - at(x, y - 2)
                edges[y * side + x] = (dx * dx + dy * dy).squareRoot()
            }
        }
        let strongest = edges.sorted()[Int(Double(edges.count) * 0.985)]
        for i in edges.indices { edges[i] = Self.smooth(edges[i] / max(strongest, 0.02), 0.22, 0.85) }
        guard let lines = Pixels(grey: edges, side: side).image else { return nil }
        let tube = CIImage(cgImage: lines).clampedToExtent()
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        guard let near = Self.render(tube.applyingGaussianBlur(sigma: 7 * scale).cropped(to: square), side: side).flatMap({ Pixels($0, side: side) }),
              let far = Self.render(tube.applyingGaussianBlur(sigma: 34 * scale).cropped(to: square), side: side).flatMap({ Pixels($0, side: side) }) else { return nil }
        let second = Self.mix(ink.light, ink.dark / max(ink.dark.max(), 0.01), 0.55)
        var out = Pixels(side: side)
        for i in out.values.indices {
            let line = edges[i], glow = Float(near.values[i].y) / 255, haze = Float(far.values[i].y) / 255
            var color = night + second * (haze * 0.95) + ink.light * (glow * 0.75)
            color = Self.mix(color, Self.mix(ink.light, SIMD3(repeating: 1), 0.72), line)
            out.values[i] = Self.bytes(color)
        }
        return out.image
    }

    // MARK: Sunset

    /// The cover as a sun cut in stripes, over a lit grid.
    func sunset(_ ink: RemixInk) -> CGImage? {
        let deep = ink.dark / max(ink.dark.max(), 0.01) * 0.16
        let glow = ink.light
        let middle = Self.mix(Self.vivid(ink.dark, 0.55), glow, 0.35)
        let sun = Pixels(copying: cover) { tones(RemixInk(dark: Self.mix(Self.vivid(ink.dark, 0.5), glow, 0.08), light: Self.mix(glow, SIMD3(1, 1, 0.86), 0.5))) }
        return MashupCoverArt.draw(side: side) { context, s in
            let horizon = s * 0.70
            Self.gradient([deep, Self.mix(deep, middle, 0.45), middle, Self.mix(middle, glow, 0.55)], at: [0, 0.4, 0.82, 1],
                          from: .zero, to: CGPoint(x: 0, y: horizon), in: context)
            var random = RemixRandom(seed + 3)
            for _ in 0..<70 {
                let point = CGPoint(x: s * CGFloat(random.unit()), y: horizon * 0.75 * CGFloat(random.unit()))
                let size = s * CGFloat(0.0012 + 0.0022 * random.unit())
                context.setFillColor(gray: 1, alpha: 0.25 + 0.6 * CGFloat(random.unit()))
                context.fillEllipse(in: CGRect(x: point.x, y: point.y, width: size * 2, height: size * 2))
            }
            // The sun, its glow behind it.
            let radius = s * 0.315
            let center = CGPoint(x: s / 2, y: horizon - radius * 0.80)
            let halo = CGGradient(colorsSpace: nil, colors: [Self.cg(glow, 0.55), Self.cg(glow, 0)] as CFArray, locations: [0, 1])!
            context.drawRadialGradient(halo, startCenter: center, startRadius: radius * 0.8, endCenter: center, endRadius: radius * 1.65, options: [])
            context.saveGState()
            context.clip(to: CGRect(x: 0, y: 0, width: s, height: horizon))
            let bars = CGMutablePath()
            var y = center.y - radius
            let first = center.y + radius * 0.02
            bars.addRect(CGRect(x: 0, y: y, width: s, height: first - y))
            y = first
            var gap = s * 0.007
            while y < center.y + radius {
                y += gap
                let height = max(s * 0.012, s * 0.047 - gap * 0.9)
                bars.addRect(CGRect(x: 0, y: y, width: s, height: height))
                y += height
                gap += s * 0.0035
            }
            context.addPath(bars)
            context.clip()
            let disc = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            context.addEllipse(in: disc)
            context.clip()
            MashupCoverArt.fill(disc, with: sun.image, in: context)
            context.restoreGState()

            // The ground: lines to the horizon, brighter near it.
            let ground = CGRect(x: 0, y: horizon, width: s, height: s - horizon)
            Self.gradient([Self.mix(deep, middle, 0.55), deep * 0.75], at: [0, 1], from: ground.origin, to: CGPoint(x: 0, y: s), in: context)
            context.saveGState()
            context.clip(to: ground)
            let lines = CGMutablePath()
            for i in -16...16 {
                let x = CGFloat(i)
                lines.move(to: CGPoint(x: s / 2 + x * s * 0.034, y: horizon))
                lines.addLine(to: CGPoint(x: s / 2 + x * s * 0.21, y: s))
            }
            for i in 0..<9 {
                let depth = pow(CGFloat(i) / 8.4, 2.1)
                lines.move(to: CGPoint(x: 0, y: horizon + ground.height * depth))
                lines.addLine(to: CGPoint(x: s, y: horizon + ground.height * depth))
            }
            context.setShadow(offset: .zero, blur: s * 0.012, color: Self.cg(glow, 1))
            context.addPath(lines)
            context.setStrokeColor(Self.cg(Self.mix(glow, SIMD3(repeating: 1), 0.15), 0.85))
            context.setLineWidth(s * 0.0026)
            context.strokePath()
            context.restoreGState()
            context.setShadow(offset: .zero, blur: s * 0.03, color: Self.cg(glow, 1))
            context.setFillColor(Self.cg(Self.mix(glow, SIMD3(repeating: 1), 0.5), 1))
            context.fill(CGRect(x: 0, y: horizon - s * 0.002, width: s, height: s * 0.004))
        }
    }

    // MARK: Sound wave

    /// The remix's own sound wave, the cover seen through it.
    func wave(_ ink: RemixInk) -> CGImage? {
        let deep = ink.dark / max(ink.dark.max(), 0.01) * min(0.24, max(0.13, ink.dark.max()))
        let lit = tones(RemixInk(dark: Self.mix(Self.vivid(ink.dark, 0.62), ink.light, 0.22), light: ink.light))
        let count = 25
        let bars = Self.bars(levels, count: count, seed: seed)
        return MashupCoverArt.draw(side: side) { context, s in
            Self.gradient([Self.mix(deep, Self.vivid(ink.dark, 0.5), 0.35), deep, deep * 0.7], at: [0, 0.55, 1], from: .zero, to: CGPoint(x: 0, y: s), in: context)
            let margin = s * 0.085
            let step = (s - margin * 2) / CGFloat(count)
            let width = step * 0.64
            let path = CGMutablePath()
            for (i, level) in bars.enumerated() {
                let height = max(width, s * 0.80 * CGFloat(level))
                let rect = CGRect(x: margin + step * CGFloat(i) + (step - width) / 2, y: (s - height) / 2, width: width, height: height)
                path.addRoundedRect(in: rect, cornerWidth: width / 2, cornerHeight: width / 2)
            }
            context.saveGState()
            context.setShadow(offset: .zero, blur: s * 0.06, color: Self.cg(Self.mix(Self.vivid(ink.dark, 0.7), ink.light, 0.5), 0.75))
            context.addPath(path)
            context.setFillColor(Self.cg(ink.light, 1))
            context.fillPath()
            context.restoreGState()
            context.saveGState()
            context.addPath(path)
            context.clip()
            MashupCoverArt.fill(CGRect(x: 0, y: 0, width: s, height: s), with: lit.image, in: context)
            context.restoreGState()
        }
    }

    // MARK: Lettering

    /// The title as big as the cover, each line as wide as it, the picture
    /// inside the letters.
    func lettering(_ ink: RemixInk) -> CGImage? {
        let paper = Self.vivid(ink.dark, min(0.30, max(0.16, ink.dark.max())))
        let lit = tones(RemixInk(dark: Self.mix(Self.vivid(ink.dark, 0.78), ink.light, 0.38), light: Self.mix(ink.light, SIMD3(repeating: 1), 0.25)))
        let lines = Self.lines(of: title).compactMap(Self.outline)
        guard !lines.isEmpty else { return nil }
        return MashupCoverArt.draw(side: side) { context, s in
            context.setFillColor(Self.cg(paper, 1))
            context.fill(CGRect(x: 0, y: 0, width: s, height: s))
            let margin = s * 0.055, gap = s * 0.028
            let width = s - margin * 2
            let room = s - margin * 2 - gap * CGFloat(lines.count - 1)
            // As tall as they'd be at that width, then stretched to fill.
            let natural = lines.map { min(width * $0.box.height / $0.box.width, room * 0.75) }
            let stretch = room / natural.reduce(0, +)
            let all = CGMutablePath()
            var y = margin
            for (line, tall) in zip(lines, natural) {
                let height = tall * stretch
                let move = CGAffineTransform(translationX: -line.box.minX, y: -line.box.minY)
                    .concatenating(CGAffineTransform(scaleX: width / line.box.width, y: -height / line.box.height))
                    .concatenating(CGAffineTransform(translationX: margin, y: y + height))
                all.addPath(line.path, transform: move)
                y += height + gap
            }
            context.addPath(all)
            context.clip()
            MashupCoverArt.fill(CGRect(x: 0, y: 0, width: s, height: s), with: lit.image, in: context)
        }
    }

    // MARK: Cassette

    /// A cassette, the cover on its label.
    func cassette(_ ink: RemixInk, backdrop: CGImage?) -> CGImage? {
        let shell = Self.vivid(ink.dark, max(0.26, min(0.5, ink.dark.max() * 1.2)))
        let picture = cover.image
        return MashupCoverArt.draw(side: side) { context, s in
            let square = CGRect(x: 0, y: 0, width: s, height: s)
            if let backdrop {
                context.draw(flipped: backdrop, in: square)
            } else {
                Self.gradient([Self.mix(ink.light, SIMD3(repeating: 1), 0.18), Self.mix(ink.light, Self.vivid(ink.dark, 0.6), 0.38)], at: [0, 1], from: .zero, to: CGPoint(x: s, y: s), in: context)
            }
            context.translateBy(x: s / 2, y: s / 2)
            context.rotate(by: -0.14)
            context.translateBy(x: -s / 2, y: -s / 2)
            let body = CGRect(x: s * 0.10, y: s * 0.24, width: s * 0.80, height: s * 0.52)
            func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }
            // The shell.
            context.saveGState()
            context.setShadow(offset: CGSize(width: s * 0.012, height: s * 0.028), blur: s * 0.07, color: CGColor(gray: 0, alpha: 0.5))
            context.addPath(rounded(body, s * 0.032))
            context.setFillColor(Self.cg(shell, 1))
            context.fillPath()
            context.restoreGState()
            context.saveGState()
            context.addPath(rounded(body, s * 0.032))
            context.clip()
            Self.gradient([Self.mix(shell, SIMD3(repeating: 1), 0.16), shell, shell * 0.72], at: [0, 0.35, 1], from: body.origin, to: CGPoint(x: body.minX, y: body.maxY), in: context)
            context.restoreGState()
            context.addPath(rounded(body.insetBy(dx: s * 0.004, dy: s * 0.004), s * 0.029))
            context.setStrokeColor(gray: 1, alpha: 0.2)
            context.setLineWidth(s * 0.003)
            context.strokePath()
            // The label: the cover, a band of paper for the title over it.
            let label = CGRect(x: body.minX + s * 0.045, y: body.minY + s * 0.04, width: body.width - s * 0.09, height: s * 0.335)
            context.saveGState()
            context.addPath(rounded(label, s * 0.018))
            context.clip()
            MashupCoverArt.fill(label, with: picture, in: context)
            let band = CGRect(x: label.minX, y: label.minY, width: label.width, height: s * 0.078)
            context.setFillColor(Self.cg(SIMD3(0.97, 0.95, 0.90), 1))
            context.fill(band)
            context.setFillColor(Self.cg(Self.vivid(ink.dark, 0.6), 1))
            context.fill(CGRect(x: band.minX, y: band.maxY, width: band.width, height: s * 0.008))
            context.restoreGState()
            MashupCoverArt.drawText(MashupCoverArt.text(title, size: s * 0.038, weight: .bold, color: CGColor(gray: 0.12, alpha: 1), truncates: true),
                                    in: CGRect(x: band.minX + s * 0.03, y: band.minY + s * 0.015, width: band.width - s * 0.06, height: s * 0.05), context: context)
            // The window, its two reels.
            let window = CGRect(x: s * 0.5 - s * 0.225, y: label.minY + s * 0.135, width: s * 0.45, height: s * 0.145)
            context.addPath(rounded(window, window.height / 2))
            context.setFillColor(Self.cg(shell * 0.45, 1))
            context.fillPath()
            context.saveGState()
            context.addPath(rounded(window, window.height / 2))
            context.clip()
            let left = CGPoint(x: window.minX + window.height / 2, y: window.midY), right = CGPoint(x: window.maxX - window.height / 2, y: window.midY)
            for (center, wound) in [(left, 0.135), (right, 0.085)] as [(CGPoint, CGFloat)] {
                context.setFillColor(gray: 0.09, alpha: 1)
                context.fillEllipse(in: CGRect(x: center.x - s * wound, y: center.y - s * wound, width: s * wound * 2, height: s * wound * 2))
            }
            context.restoreGState()
            for (center, angle) in [(left, 0.2), (right, 0.7)] as [(CGPoint, CGFloat)] {
                let hub = window.height * 0.36
                context.setFillColor(Self.cg(SIMD3(0.95, 0.94, 0.90), 1))
                context.fillEllipse(in: CGRect(x: center.x - hub, y: center.y - hub, width: hub * 2, height: hub * 2))
                context.setFillColor(gray: 0.1, alpha: 1)
                let hole = hub * 0.62
                context.fillEllipse(in: CGRect(x: center.x - hole, y: center.y - hole, width: hole * 2, height: hole * 2))
                context.setFillColor(Self.cg(SIMD3(0.95, 0.94, 0.90), 1))
                for tooth in 0..<6 {
                    context.saveGState()
                    context.translateBy(x: center.x, y: center.y)
                    context.rotate(by: angle + CGFloat(tooth) * .pi / 3)
                    context.fill(CGRect(x: hole * 0.62, y: -hub * 0.075, width: hole * 0.45, height: hub * 0.15))
                    context.restoreGState()
                }
            }
            // The foot, where the tape comes out.
            let foot = CGMutablePath()
            foot.move(to: CGPoint(x: s * 0.265, y: body.maxY))
            foot.addLine(to: CGPoint(x: s * 0.295, y: body.maxY - s * 0.095))
            foot.addLine(to: CGPoint(x: s * 0.705, y: body.maxY - s * 0.095))
            foot.addLine(to: CGPoint(x: s * 0.735, y: body.maxY))
            foot.closeSubpath()
            context.addPath(foot)
            context.setFillColor(Self.cg(shell * 0.62, 1))
            context.fillPath()
            context.setFillColor(Self.cg(shell * 0.25, 1))
            for x in [0.36, 0.64] as [CGFloat] { context.fillEllipse(in: CGRect(x: s * x - s * 0.013, y: body.maxY - s * 0.052, width: s * 0.026, height: s * 0.026)) }
            for x in [0.445, 0.555] as [CGFloat] { context.fill(CGRect(x: s * x - s * 0.009, y: body.maxY - s * 0.045, width: s * 0.018, height: s * 0.018)) }
            // The screws.
            for corner in [CGPoint(x: body.minX, y: body.minY), CGPoint(x: body.maxX, y: body.minY), CGPoint(x: body.minX, y: body.maxY), CGPoint(x: body.maxX, y: body.maxY)] {
                let x = corner.x + (corner.x < s / 2 ? 1 : -1) * s * 0.022, y = corner.y + (corner.y < s / 2 ? 1 : -1) * s * 0.022
                context.setFillColor(Self.cg(shell * 0.42, 1))
                context.fillEllipse(in: CGRect(x: x - s * 0.0085, y: y - s * 0.0085, width: s * 0.017, height: s * 0.017))
            }
        }
    }

    // MARK: Rings

    /// Cut in rings, each turned its own way.
    func rings(_ ink: RemixInk?) -> CGImage? {
        guard let picture = base(ink).image else { return nil }
        return MashupCoverArt.draw(side: side) { context, s in
            let square = CGRect(x: 0, y: 0, width: s, height: s)
            MashupCoverArt.fill(square, with: picture, in: context)
            var random = RemixRandom(seed + 11)
            let radii: [CGFloat] = [0.455, 0.375, 0.295, 0.215, 0.13]
            var turned: CGFloat = 0
            for radius in radii {
                turned += (random.unit() > 0.5 ? 1 : -1) * CGFloat(0.45 + 0.75 * random.unit())
                let disc = CGRect(x: s / 2 - s * radius, y: s / 2 - s * radius, width: s * radius * 2, height: s * radius * 2)
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: s * 0.006), blur: s * 0.035, color: CGColor(gray: 0, alpha: 0.6))
                context.setFillColor(gray: 0, alpha: 1)
                context.fillEllipse(in: disc)
                context.restoreGState()
                context.saveGState()
                context.addEllipse(in: disc)
                context.clip()
                context.translateBy(x: s / 2, y: s / 2)
                context.rotate(by: turned)
                context.translateBy(x: -s / 2, y: -s / 2)
                MashupCoverArt.fill(square, with: picture, in: context)
                context.restoreGState()
                context.setStrokeColor(gray: 1, alpha: 0.22)
                context.setLineWidth(s * 0.0018)
                context.strokeEllipse(in: disc.insetBy(dx: s * 0.001, dy: s * 0.001))
            }
        }
    }

    // MARK: Fluted glass

    /// Seen through a pane of fluted glass.
    func glass(_ ink: RemixInk?) -> CGImage? {
        let picture = base(ink)
        let ribs: Float = 15
        let width = Float(side) / ribs
        var out = Pixels(side: side)
        for x in 0..<side {
            let rib = (Float(x) / width).rounded(.down)
            let u = (Float(x) - rib * width) / width * 2 - 1
            // A cylinder: it bends more and more toward its edges.
            let bend = u * (0.55 + 1.35 * u * u)
            let from = (rib + 0.5) * width + bend * width * 1.25
            let light = 0.16 * powf(max(0, 1 - abs(u + 0.62) * 3.2), 2) - 0.30 * powf(max(0, u), 5) - 0.16 * powf(max(0, -u), 9)
            for y in 0..<side {
                var color = (picture.sample(from - 3, Float(y)) + picture.sample(from, Float(y)) + picture.sample(from + 3, Float(y))) / 3
                color = light > 0 ? Self.mix(color, SIMD3(repeating: 1), light) : color * (1 + light)
                out.values[y * side + x] = Self.bytes(color)
            }
        }
        return out.image
    }

    // MARK: Kaleidoscope

    func kaleidoscope(_ ink: RemixInk?) -> CGImage? {
        let picture = base(ink)
        let half = Float(side) / 2
        let wedge = Float.pi / 6
        // The part of the cover with the most in it.
        let focus = busiest()
        var out = Pixels(side: side)
        for y in 0..<side {
            for x in 0..<side {
                let dx = Float(x) - half, dy = Float(y) - half
                let r = (dx * dx + dy * dy).squareRoot()
                var a = atan2f(dy, dx) + .pi / 2
                a = abs(a - (a / (2 * wedge)).rounded() * 2 * wedge)
                let sx = focus.x + r * cosf(a + 0.35) * 0.72, sy = focus.y + r * sinf(a + 0.35) * 0.72
                out.values[y * side + x] = Self.bytes(picture.mirrored(sx, sy))
            }
        }
        return out.image
    }

    // MARK: Echo

    /// Itself inside itself, turning.
    func echo(_ ink: RemixInk?) -> CGImage? {
        guard let picture = base(ink).image else { return nil }
        return MashupCoverArt.draw(side: side) { context, s in
            let square = CGRect(x: 0, y: 0, width: s, height: s)
            MashupCoverArt.fill(square, with: picture, in: context)
            for i in 1...7 {
                context.translateBy(x: s / 2, y: s / 2)
                context.rotate(by: 0.105)
                context.scaleBy(x: 0.80, y: 0.80)
                context.translateBy(x: -s / 2, y: -s / 2)
                context.saveGState()
                context.setShadow(offset: .zero, blur: s * 0.05 * pow(0.8, CGFloat(i)), color: CGColor(gray: 0, alpha: 0.7))
                context.setFillColor(gray: 0, alpha: 1)
                context.fill(square)
                context.restoreGState()
                MashupCoverArt.fill(square, with: picture, in: context)
                context.setStrokeColor(gray: 1, alpha: 0.35)
                context.setLineWidth(s * 0.004)
                context.stroke(square.insetBy(dx: s * 0.002, dy: s * 0.002))
            }
        }
    }

    // MARK: Melt

    /// Its colours running down, in drips.
    func melt(_ ink: RemixInk?) -> CGImage? {
        let picture = base(ink)
        var random = RemixRandom(seed + 19)
        var starts = [Float](repeating: 0, count: side)
        let phase = random.unit() * 6
        var x = 0
        while x < side {
            let width = max(3, Int(Float(side) * (0.008 + 0.03 * random.unit())))
            let place = Float(x) / Float(side)
            let start = 0.50 + 0.10 * sinf(place * 5 + phase) + 0.045 * sinf(place * 13 + phase * 2) + 0.05 * random.noise()
            for i in x..<min(side, x + width) { starts[i] = start * Float(side) }
            x += width
        }
        var out = Pixels(side: side)
        for y in 0..<side {
            for x in 0..<side {
                let start = starts[x]
                let below = Float(y) - start
                let color = below <= 0 ? picture.float(x, y) : picture.sample(Float(x), start + below * 0.035)
                out.values[y * side + x] = Self.bytes(below <= 0 ? color : color * (1 - 0.18 * below / Float(side)))
            }
        }
        return out.image
    }

    // MARK: Glitch

    /// Its colours out of place, some bands slipped.
    func glitch(_ ink: RemixInk?) -> CGImage? {
        let picture = base(ink)
        var random = RemixRandom(seed + 23)
        var shifts = [Float](repeating: 0, count: side), splits = [Float](repeating: 0.012, count: side)
        for _ in 0..<13 {
            let top = Int(random.unit() * Float(side)), height = Int(Float(side) * (0.008 + 0.07 * random.unit() * random.unit()))
            let shift = random.noise() * 0.16, split = 0.012 + 0.03 * random.unit()
            for y in top..<min(side, top + height) {
                shifts[y] = shift
                splits[y] = split
            }
        }
        let s = Float(side)
        var out = Pixels(side: side)
        for y in 0..<side {
            let dim: Float = (y * 250 / side) % 2 == 0 ? 1 : 0.86
            for x in 0..<side {
                let from = Float(x) + shifts[y] * s, split = splits[y] * s
                let red = picture.wrapped(from + split, y), green = picture.wrapped(from, y), blue = picture.wrapped(from - split, y)
                out.values[y * side + x] = Self.bytes(SIMD3(red.x, green.y, blue.z) * dim)
            }
        }
        return out.image
    }
}

// MARK: - Pixels

extension RemixCoverArt {
    /// A square picture's pixels, from the top left.
    struct Pixels {
        let side: Int
        var values: [SIMD4<UInt8>]

        init(side: Int) {
            self.side = side
            values = Array(repeating: SIMD4(0, 0, 0, 255), count: side * side)
        }

        init(copying other: Pixels, _ make: () -> Pixels) { self = make() }

        init(grey: [Float], side: Int) {
            self.side = side
            values = grey.map { let v = UInt8(min(1, max(0, $0)) * 255); return SIMD4(v, v, v, 255) }
        }

        init?(_ image: CGImage, side: Int) {
            self.init(side: side)
            let drawn = values.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            if !drawn { return nil }
        }

        var image: CGImage? {
            var copy = values
            return copy.withUnsafeMutableBytes { bytes in
                CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            }
        }

        @inline(__always) func float(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let p = values[y * side + x]
            return SIMD3(Float(p.x), Float(p.y), Float(p.z)) / 255
        }

        /// Between pixels; the edge goes on past it.
        @inline(__always) func sample(_ x: Float, _ y: Float) -> SIMD3<Float> {
            let top = Float(side - 1)
            let x = min(top, max(0, x)), y = min(top, max(0, y))
            let x0 = Int(x), y0 = Int(y), x1 = min(side - 1, x0 + 1), y1 = min(side - 1, y0 + 1)
            let fx = x - Float(x0), fy = y - Float(y0)
            return (float(x0, y0) * (1 - fx) + float(x1, y0) * fx) * (1 - fy) + (float(x0, y1) * (1 - fx) + float(x1, y1) * fx) * fy
        }

        /// Past an edge, it comes back the other way.
        @inline(__always) func mirrored(_ x: Float, _ y: Float) -> SIMD3<Float> {
            func fold(_ v: Float) -> Float {
                let top = Float(side - 1), turn = v.truncatingRemainder(dividingBy: top * 2)
                let positive = turn < 0 ? turn + top * 2 : turn
                return positive > top ? top * 2 - positive : positive
            }
            return sample(fold(x), fold(y))
        }

        @inline(__always) func wrapped(_ x: Float, _ y: Int) -> SIMD3<Float> {
            let i = Int(x) % side
            return float(i < 0 ? i + side : i, y)
        }
    }

    /// The middle of the part with the most detail.
    private func busiest() -> SIMD2<Float> {
        let n = 5, k = side / n
        var best = (value: Float(-1), x: 2, y: 2)
        for cy in 0..<n {
            for cx in 0..<n {
                var sum: Float = 0, squares: Float = 0, count: Float = 0
                for y in stride(from: cy * k, to: (cy + 1) * k, by: 6) {
                    for x in stride(from: cx * k, to: (cx + 1) * k, by: 6) {
                        let v = grey[y * side + x]
                        sum += v
                        squares += v * v
                        count += 1
                    }
                }
                let mean = sum / count
                let value = (squares / count - mean * mean) * (cx == 2 && cy == 2 ? 1.2 : 1)
                if value > best.value { best = (value, cx, cy) }
            }
        }
        return SIMD2((Float(best.x) + 0.5) * Float(k), (Float(best.y) + 0.5) * Float(k))
    }

    // MARK: Colours

    /// The cover's own two: its main colour for the shadows, the next one
    /// for the lights. nil: it has none.
    func ownInk() -> RemixInk? {
        var weights = [Float](repeating: 0, count: 36), total: Float = 0, count: Float = 0
        for i in stride(from: 0, to: cover.values.count, by: 37) {
            let p = cover.values[i], c = SIMD3(Float(p.x), Float(p.y), Float(p.z)) / 255
            let (hue, saturation, value) = Self.hsv(c)
            let weight = saturation * saturation * value
            weights[min(35, Int(hue * 36))] += weight
            total += weight
            count += 1
        }
        guard total / count > 0.012 else { return nil }
        let soft = (0..<36).map { weights[($0 + 35) % 36] * 0.5 + weights[$0] + weights[($0 + 1) % 36] * 0.5 }
        let first = soft.indices.max { soft[$0] < soft[$1] }!
        func apart(_ i: Int) -> Int { min(abs(i - first), 36 - abs(i - first)) }
        let second = soft.indices.filter { apart($0) >= 4 }.max { soft[$0] < soft[$1] }!
        let main = (Float(first) + 0.5) / 36
        let other = soft[second] > soft[first] * 0.12 ? (Float(second) + 0.5) / 36 : main + 0.06
        return RemixInk(dark: Self.rgb(main, 0.86, 0.32), light: Self.rgb(other, 0.48, 1))
    }

    private static func hsv(_ c: SIMD3<Float>) -> (Float, Float, Float) {
        let top = c.max(), delta = top - c.min()
        guard delta > 0.001 else { return (0, 0, top) }
        var hue = top == c.x ? (c.y - c.z) / delta : top == c.y ? (c.z - c.x) / delta + 2 : (c.x - c.y) / delta + 4
        hue /= 6
        return (hue < 0 ? hue + 1 : hue, delta / top, top)
    }

    private static func rgb(_ hue: Float, _ saturation: Float, _ value: Float) -> SIMD3<Float> {
        func one(_ n: Float) -> Float {
            let k = (n + hue * 6).truncatingRemainder(dividingBy: 6)
            return value - value * saturation * max(0, min(k, 4 - k, 1))
        }
        return SIMD3(one(5), one(3), one(1))
    }

    /// For a song without a cover: the style's colours.
    static func blank(_ ink: RemixInk, side: Int) -> CGImage? {
        MashupCoverArt.draw(side: side) { context, s in
            gradient([ink.light, mix(ink.light, vivid(ink.dark, 0.6), 0.6), ink.dark], at: [0, 0.5, 1], from: .zero, to: CGPoint(x: s, y: s), in: context)
        }
    }

    @inline(__always) static func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
    @inline(__always) static func linear(_ v: Float) -> Float { v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4) }
    static func linear(_ c: SIMD3<Float>) -> SIMD3<Float> { SIMD3(linear(c.x), linear(c.y), linear(c.z)) }
    static func gamma(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func one(_ v: Float) -> Float { v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055 }
        return SIMD3(one(c.x), one(c.y), one(c.z))
    }
    @inline(__always) static func bytes(_ c: SIMD3<Float>) -> SIMD4<UInt8> {
        let v = simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1)) * 255 + 0.5
        return SIMD4(UInt8(v.x), UInt8(v.y), UInt8(v.z), 255)
    }
    static func smooth(_ v: Float, _ low: Float, _ high: Float) -> Float {
        let t = min(1, max(0, (v - low) / (high - low)))
        return t * t * (3 - 2 * t)
    }
    /// The same colour at another brightness.
    static func vivid(_ c: SIMD3<Float>, _ value: Float) -> SIMD3<Float> { c / max(c.max(), 0.01) * value }
    static func cg(_ c: SIMD3<Float>, _ alpha: CGFloat) -> CGColor {
        CGColor(srgbRed: CGFloat(min(1, c.x)), green: CGFloat(min(1, c.y)), blue: CGFloat(min(1, c.z)), alpha: alpha)
    }

    private static func gradient(_ colors: [SIMD3<Float>], at places: [CGFloat], from: CGPoint, to: CGPoint, in context: CGContext) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map { cg($0, 1) } as CFArray, locations: places) else { return }
        context.drawLinearGradient(gradient, start: from, end: to, options: [])
    }

    private static func render(_ image: CIImage, side: Int) -> CGImage? {
        CIContext(options: [.cacheIntermediates: false])
            .createCGImage(image, from: CGRect(x: 0, y: 0, width: side, height: side), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    // MARK: Sound and words

    /// How loud a file is in a hundred places, from start to end.
    static func levels(of url: URL) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 200_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 6_000) else { return [] }
        return (0..<100).map { i in
            file.framePosition = file.length * AVAudioFramePosition(i) / 100
            guard (try? file.read(into: buffer, frameCount: 6_000)) != nil, buffer.frameLength > 0, let samples = buffer.floatChannelData?[0] else { return 0 }
            var sum: Float = 0
            for j in 0..<Int(buffer.frameLength) { sum += samples[j] * samples[j] }
            let db = 10 * log10f(max(sum / Float(buffer.frameLength), 1e-10))
            return min(1, max(0.06, (db + 34) / 27))
        }
    }

    /// `count` bars: the loudest moment of each part, spread out so quiet
    /// and loud ones differ.
    private static func bars(_ levels: [Float], count: Int, seed: Int) -> [Float] {
        var random = RemixRandom(seed + 5)
        guard levels.count >= count, let loudest = levels.max(), loudest > 0 else {
            return (0..<count).map { i in
                let place = Float(i) / Float(count - 1)
                return (0.25 + 0.75 * sinf(place * .pi)) * (0.35 + 0.65 * random.unit())
            }
        }
        var bars = (0..<count).map { i -> Float in
            let part = levels[(i * levels.count / count)..<max(i * levels.count / count + 1, (i + 1) * levels.count / count)]
            return part.reduce(0, +) / Float(part.count) / loudest
        }
        let low = bars.min() ?? 0, high = max(bars.max() ?? 1, low + 0.01)
        for i in bars.indices { bars[i] = 0.12 + 0.88 * powf((bars[i] - low) / (high - low), 1.2) * (0.72 + 0.28 * random.unit()) }
        return bars
    }

    /// The title in lines of about the same length, five at most.
    static func lines(of title: String) -> [String] {
        // What's in brackets isn't the title's heart.
        var short = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        if short.trimmingCharacters(in: .whitespaces).isEmpty { short = title }
        var words: [String] = []
        for word in short.uppercased().split(whereSeparator: \.isWhitespace) {
            // "WHAT THE F", never "F THEY'RE": a letter alone stays with what's
            // before it, unless it's a word.
            if word.count == 1, !words.isEmpty, !"AIÀYO&".contains(word) { words[words.count - 1] += " \(word)" } else { words.append(String(word)) }
        }
        guard words.count > 1 else { return words }
        let total = words.reduce(0) { $0 + $1.count + 1 }
        let wanted = min(5, max(2, Int((Double(total) / 1.6).squareRoot().rounded())), words.count)
        // The split whose longest line is the shortest.
        var best: (cost: Int, lines: [String]) = (.max, [])
        func split(_ from: Int, _ left: Int, _ lines: [String]) {
            if left == 1 {
                let all = lines + [words[from...].joined(separator: " ")]
                let lengths = all.map(\.count)
                let cost = lengths.max()! * 10 - lengths.min()!
                if cost < best.cost { best = (cost, all) }
                return
            }
            guard words.count - from >= left else { return }
            for end in (from + 1)...(words.count - left + 1) {
                split(end, left - 1, lines + [words[from..<end].joined(separator: " ")])
            }
        }
        if words.count <= 14 { split(0, wanted, []) } else { best.lines = [words.prefix(3).joined(separator: " "), words.dropFirst(3).prefix(3).joined(separator: " "), words.dropFirst(6).prefix(3).joined(separator: " ")] }
        return best.lines
    }

    /// A line's letters as one shape.
    private static func outline(_ string: String) -> (path: CGPath, box: CGRect)? {
        #if canImport(UIKit)
        let font = UIFont.systemFont(ofSize: 200, weight: .black) as CTFont
        #else
        let font = NSFont.systemFont(ofSize: 200, weight: .black) as CTFont
        #endif
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTKernAttributeName as String): -4
        ]))
        let path = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: count), places = [CGPoint](repeating: .zero, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &places)
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let used = attributes[kCTFontAttributeName as String] as! CTFont
            for (glyph, place) in zip(glyphs, places) {
                guard let shape = CTFontCreatePathForGlyph(used, glyph, nil) else { continue }
                path.addPath(shape, transform: CGAffineTransform(translationX: place.x, y: place.y))
            }
        }
        let box = path.boundingBoxOfPath
        return path.isEmpty || box.width < 1 || box.height < 1 ? nil : (path, box)
    }
}
