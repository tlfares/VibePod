import SwiftUI
import UIKit

// MARK: - What the clip shows

/// The remix as it stands, for a video of a moment of it.
struct RemixClipSource: ClipSource, @unchecked Sendable {
    struct Section {
        var start: TimeInterval
        var length: TimeInterval
        var name: String
        var symbol: String
        /// How bright it is, 0 to 1.
        var intensity: Double
        var isDrop: Bool
        var sings: Bool

        var end: TimeInterval { start + length }
    }

    /// Slices of the waves in a second.
    static let slices = 10.0

    var title: String
    var artist: String
    /// "House Remix"
    var style: String
    var cover: UIImage?
    var color: UIColor
    var top: UIColor
    var sections: [Section]
    /// How loud each slice is, 0 to 1.
    var levels: [Float]
    var lines: [ClipLine]
    var duration: TimeInterval
    var bar: TimeInterval
    var take: RemixTake
    var name: String

    /// It starts and ends on its bars.
    var grid: ClipBeats? { ClipBeats(offset: 0, period: bar) }
    var vocalsColor: UIColor { color }
    var musicColor: UIColor { color }

    func section(at time: TimeInterval) -> Int? {
        sections.lastIndex { $0.start <= time + 0.0001 } ?? sections.indices.first
    }

    func loudness(at time: TimeInterval) -> (vocals: Float, music: Float) {
        let i = Int(time * Self.slices)
        guard levels.indices.contains(i) else { return (0, 0) }
        let level = powf(levels[i], 2.2)
        let sings = section(at: time).map { sections[$0].sings } ?? false
        return (sings ? level : 0, level)
    }

    /// The climb to a drop, then as much of it as fits: the drop that fills
    /// the clip best.
    func suggestedStart(length: TimeInterval) -> TimeInterval {
        let lead = ([8, 4, 2, 1].map { Double($0) * bar }.first { $0 <= length * 0.3 }) ?? 0
        var best: (score: Double, start: TimeInterval)?
        for drop in sections where drop.isDrop {
            let start = clamped(drop.start - lead, length: length)
            var score = 0.0
            for section in sections {
                let shared = min(section.end, start + length) - max(section.start, start)
                if shared > 0 { score += shared / length * (section.intensity + (section.sings ? 0.25 : 0)) }
            }
            if score > (best?.score ?? 0) + 0.02 { best = (score, start) }
        }
        return best?.start ?? clamped(duration * 0.3, length: length)
    }

    func mix(from first: Int, count: Int, into samples: UnsafeMutablePointer<Float>) {
        for i in 0..<count {
            let m = first + i
            let inside = m >= 0 && m < take.count
            samples[2 * i] = inside ? take.left[m] : 0
            samples[2 * i + 1] = inside ? take.right[m] : 0
        }
    }

    func renderer(width: CGFloat) -> ClipRenderer { RemixClipRenderer(source: self, width: width) }

    /// The same video with another cover, and its colours.
    func wearing(_ cover: UIImage) -> RemixClipSource {
        var other = self
        other.cover = cover
        if let base = Song.playerUIColors(from: cover).first { (other.color, other.top) = MashupModel.shades(of: base) }
        return other
    }
}

// MARK: - Drawing

/// Draws the clip's frames: the Remix screen without its controls, the
/// cover beating with the kick, the line sung and the sections going by.
final class RemixClipRenderer: ClipRenderer, @unchecked Sendable {
    /// The screen's layout, in points of a 390-wide frame.
    private enum Layout {
        static let style: CGFloat = 62
        static let cover = CGPoint(x: 195, y: 216)
        static let coverSide: CGFloat = 226
        static let shadowPad: CGFloat = 48
        static let title: CGFloat = 364
        static let artist: CGFloat = 391
        static let line = CGRect(x: 28, y: 416, width: 334, height: 74)
        static let sections = CGRect(x: 0, y: 508, width: 390, height: 86)
        static let gap: CGFloat = 4
        static let pointsPerSecond: CGFloat = 40
        static let glow: CGFloat = 420
    }

    private let source: RemixClipSource
    private var cover: UIImage?
    private var glow: UIImage?
    private var labels: [UIImage] = []
    /// Without lyrics, the cover and its titles take some of their room.
    private var lower: CGFloat { source.lines.isEmpty ? 28 : 0 }
    private var coverCenter: CGPoint { CGPoint(x: Layout.cover.x * k, y: (Layout.cover.y + lower) * k) }

    override var lineBox: CGRect { Layout.line }

    init(source: RemixClipSource, width: CGFloat) {
        self.source = source
        super.init(clip: source, width: width)
        backdrop = makeBackdrop()
        cover = makeCover()
        glow = makeGlow()
        labels = source.sections.map(makeLabel)
    }

    // MARK: Moving parts

    /// The light behind the cover: brighter as the remix gets louder, from
    /// one section to the other in a moment.
    private func brightness(at time: TimeInterval) -> Double {
        guard let index = source.section(at: time) else { return 0.35 }
        let now = source.sections[index]
        guard index > 0 else { return now.intensity }
        let before = source.sections[index - 1].intensity
        let progress = min(1, max(0, (time - now.start) / 0.6))
        return before + (now.intensity - before) * progress * progress * (3 - 2 * progress)
    }

    override func backdropStep(at time: TimeInterval) -> Int { Int((brightness(at: time) * 64).rounded()) }

    override func light(at time: TimeInterval) -> Placement? {
        guard let glow else { return nil }
        let step = Double(backdropStep(at: time)) / 64
        return Placement(id: -1, image: glow, center: CGPoint(x: Layout.cover.x * k, y: glow.size.height / 2), size: glow.size, alpha: CGFloat(step))
    }

    override func pictures(at time: TimeInterval) -> [Placement] {
        guard let cover else { return [] }
        return [Placement(id: 0, image: cover, center: coverCenter,
                          size: cover.size, scale: 1 + 0.045 * CGFloat(source.take.pulse(at: time)))]
    }

    /// The sections and their waves going by under the playhead.
    override func drawMoving(at time: TimeInterval, in context: CGContext) {
        let lane = CGRect(x: Layout.sections.minX * k, y: Layout.sections.minY * k, width: Layout.sections.width * k, height: Layout.sections.height * k)
        let pps = Double(Layout.pointsPerSecond * k)
        let center = Double(lane.midX)
        func x(_ t: TimeInterval) -> CGFloat { CGFloat(center + (t - time) * pps) }
        let current = source.section(at: time)
        for (i, section) in source.sections.enumerated() {
            let block = CGRect(x: x(section.start) + Layout.gap / 2 * k, y: lane.minY, width: CGFloat(section.length * pps) - Layout.gap * k, height: lane.height)
            guard block.maxX > lane.minX, block.minX < lane.maxX, block.width > 0 else { continue }
            // Lit as the playhead enters it, back as it leaves.
            let lit: Double
            if i == current { lit = min(1, max(0, (time - section.start) / 0.2)) }
            else if time > section.end { lit = max(0, 1 - (time - section.end) / 0.35) }
            else { lit = 0 }
            let radius = min(14 * k, block.width / 2.5)
            let shape = CGPath(roundedRect: block, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.addPath(shape)
            context.setFillColor(source.color.withAlphaComponent(CGFloat(0.08 + 0.12 * lit + 0.20 * section.intensity)).cgColor)
            context.fillPath()
            context.saveGState()
            context.addPath(shape)
            context.clip()
            drawWaves(section, lit: lit, block: block, x: x, center: CGFloat(center), lane: lane, in: context)
            // Its name stays in sight while it goes by.
            let label = labels[i]
            let inset = 11 * k
            let left = min(max(block.minX, lane.minX + 5 * k) + inset, block.maxX - inset - label.size.width)
            if left >= block.minX + inset - 0.5 {
                label.draw(at: CGPoint(x: left, y: block.minY + 8 * k), blendMode: .normal, alpha: CGFloat(0.65 + 0.3 * lit))
            }
            context.restoreGState()
        }
        let playhead = CGRect(x: CGFloat(center) - 1.25 * k, y: lane.minY - 6 * k, width: 2.5 * k, height: lane.height + 12 * k)
        context.saveGState()
        context.setShadow(offset: .zero, blur: 4 * k, color: UIColor.black.withAlphaComponent(0.35).cgColor)
        context.setFillColor(UIColor.white.cgColor)
        context.addPath(CGPath(roundedRect: playhead, cornerWidth: 1.25 * k, cornerHeight: 1.25 * k, transform: nil))
        context.fillPath()
        context.restoreGState()
    }

    private func drawWaves(_ section: RemixClipSource.Section, lit: Double, block: CGRect, x: (TimeInterval) -> CGFloat, center: CGFloat, lane: CGRect, in context: CGContext) {
        let top = 27 * k, room = block.height - top - 8 * k
        let width = 2.4 * k
        let first = max(0, Int((section.start * RemixClipSource.slices).rounded(.up)))
        let last = min(source.levels.count, Int((section.end * RemixClipSource.slices).rounded(.down)))
        guard first < last else { return }
        let played = CGMutablePath(), ahead = CGMutablePath()
        for i in first..<last {
            let middle = x((Double(i) + 0.5) / RemixClipSource.slices)
            guard middle > lane.minX - width, middle < lane.maxX + width else { continue }
            let height = max(width, CGFloat(powf(source.levels[i], 2.2)) * room)
            let bar = CGRect(x: middle - width / 2, y: block.minY + top + (room - height) / 2, width: width, height: height)
            (middle < center ? played : ahead).addRoundedRect(in: bar, cornerWidth: width / 2, cornerHeight: width / 2)
        }
        context.addPath(played)
        context.setFillColor(source.color.cgColor)
        context.fillPath()
        context.addPath(ahead)
        context.setFillColor(source.color.withAlphaComponent(0.5).cgColor)
        context.fillPath()
    }

    // MARK: Still parts (drawn once)

    private func makeBackdrop() -> UIImage {
        imageRenderer(size, opaque: true).image { context in
            let cg = context.cgContext
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            let colors = [source.top.withAlphaComponent(0.95).cgColor, source.top.withAlphaComponent(0.43).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
        }
    }

    /// Over the light, under everything that moves.
    override func drawTitles(in context: CGContext) {
        text(source.style, size: 15, weight: .semibold, alpha: 0.7, center: Layout.style, smallest: 12)
        text(source.title, size: 24, weight: .bold, alpha: 1, center: Layout.title + lower, smallest: 17)
        text(source.artist, size: 16, weight: .regular, alpha: 0.6, center: Layout.artist + lower, smallest: 14)
    }

    /// One line in the middle, a little smaller if it needs it.
    private func text(_ string: String, size points: CGFloat, weight: UIFont.Weight, alpha: CGFloat, center: CGFloat, smallest: CGFloat) {
        let width = 334 * k
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        var points = points
        func attributed() -> NSAttributedString {
            NSAttributedString(string: string, attributes: [
                .font: UIFont.systemFont(ofSize: points * k, weight: weight),
                .foregroundColor: UIColor.white.withAlphaComponent(alpha),
                .paragraphStyle: paragraph
            ])
        }
        while attributed().size().width > width, points > smallest { points -= 1 }
        let line = attributed()
        let height = ceil(line.size().height)
        line.draw(with: CGRect(x: (size.width - width) / 2, y: center * k - height / 2, width: width, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }

    private func makeCover() -> UIImage {
        let side = Layout.coverSide * k
        let pad = Layout.shadowPad * k
        return imageRenderer(CGSize(width: side + 2 * pad, height: side + 2 * pad)).image { context in
            let cg = context.cgContext
            let rect = CGRect(x: pad, y: pad, width: side, height: side)
            let shape = UIBezierPath(roundedRect: rect, cornerRadius: side * 0.06)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 10 * k), blur: 24 * k, color: UIColor.black.withAlphaComponent(0.4).cgColor)
            UIColor.black.setFill()
            shape.fill()
            cg.restoreGState()
            cg.saveGState()
            cg.interpolationQuality = .high
            shape.addClip()
            drawArtwork(source.cover, in: rect)
            cg.restoreGState()
        }
    }

    private func makeGlow() -> UIImage {
        let radius = Layout.glow * k
        let height = min(size.height, coverCenter.y + radius)
        return imageRenderer(CGSize(width: size.width, height: height)).image { context in
            let colors = [source.color.withAlphaComponent(0.42).cgColor, source.color.withAlphaComponent(0).cgColor] as CFArray
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) else { return }
            context.cgContext.drawRadialGradient(gradient, startCenter: coverCenter, startRadius: 0, endCenter: coverCenter, endRadius: radius, options: [])
        }
    }

    private func makeLabel(_ section: RemixClipSource.Section) -> UIImage {
        let font = UIFont.systemFont(ofSize: 11.5 * k, weight: .semibold)
        let name = NSAttributedString(string: section.name, attributes: [.font: font, .foregroundColor: UIColor.white])
        let symbol = UIImage(systemName: section.symbol, withConfiguration: UIImage.SymbolConfiguration(font: font))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        let lead = symbol.map { $0.size.width + 5 * k } ?? 0
        let height = ceil(max(font.lineHeight, symbol?.size.height ?? 0))
        return imageRenderer(CGSize(width: ceil(lead + name.size().width), height: height)).image { _ in
            if let symbol { symbol.draw(at: CGPoint(x: 0, y: (height - symbol.size.height) / 2)) }
            name.draw(at: CGPoint(x: lead, y: (height - font.lineHeight) / 2))
        }
    }
}

// MARK: - From the screen

extension RemixModel: ClipPlayer {
    /// The remix as it stands, for a video of a moment of it.
    func clipSource() -> RemixClipSource? {
        guard let part = clipParts() else { return nil }
        let (song, take, lyrics) = part
        let recipe = take.recipe
        let duration = Double(take.count) / StageTrack.sampleRate
        var start = 0.0
        let sections = recipe.blocks.map { block in
            let length = Double(block.bars) * recipe.barLength
            defer { start += length }
            return RemixClipSource.Section(start: start, length: length, name: block.name(in: recipe.style), symbol: block.symbol(in: recipe.style), intensity: block.role.intensity,
                                           isDrop: block.role == .drop || block.role == .hook, sings: block.sings)
        }
        let sung = lyrics.map { RemixLibrary.lines($0, timings: [:], recipe: recipe, analysis: take.song) } ?? []
        return RemixClipSource(
            title: song.title.titleDisplay,
            artist: song.artist.artistDisplay,
            style: recipe.style.title,
            cover: ArtworkImageCache.shared.imageSync(for: song.artworkSource, points: 230),
            color: UIColor(color),
            top: UIColor(backdrop),
            sections: sections,
            levels: take.overview(max(1, Int(duration * RemixClipSource.slices))).map { $0 ?? 0 },
            lines: sung.map { ClipLine(start: $0.time, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.text) },
            duration: duration,
            bar: recipe.barLength,
            take: take,
            name: name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        )
    }
}
