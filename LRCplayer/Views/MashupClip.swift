import AVFoundation
import CoreImage
import PhotosUI
import SwiftUI
import UIKit

// MARK: - What a clip is made from

/// The beats, or the bars, a clip starts on.
struct ClipBeats {
    var offset: TimeInterval
    var period: TimeInterval
}

struct ClipLine {
    /// When it's heard, in the clip's source.
    var start: TimeInterval
    /// nil: an instrumental break.
    var text: String?
}

/// What plays while a moment is chosen: the Mashup screen's, or Remix's.
@MainActor
protocol ClipPlayer: AnyObject {
    var isPlaying: Bool { get }
    var displayTime: TimeInterval { get }
    func play(from time: TimeInterval)
    func pausePlayback()
}

/// A mashup or a remix as it stands, for a video of a moment of it.
protocol ClipSource: Sendable {
    var name: String { get }
    var duration: TimeInterval { get }
    var lines: [ClipLine] { get }
    /// What a clip starts on.
    var grid: ClipBeats? { get }
    var vocalsColor: UIColor { get }
    var musicColor: UIColor { get }
    func loudness(at time: TimeInterval) -> (vocals: Float, music: Float)
    /// The best moment.
    func suggestedStart(length: TimeInterval) -> TimeInterval
    /// Its sound from sample `first`, left and right by turns.
    func mix(from first: Int, count: Int, into samples: UnsafeMutablePointer<Float>)
    func renderer(width: CGFloat) -> ClipRenderer
}

extension ClipSource {
    /// The line sung at `time`.
    func lineIndex(at time: TimeInterval) -> Int? {
        var low = 0
        var high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }

    /// The beat nearest `time`.
    func beat(near time: TimeInterval) -> TimeInterval {
        guard let grid, grid.period > 0.2 else { return (time * 10).rounded() / 10 }
        return grid.offset + ((time - grid.offset) / grid.period).rounded() * grid.period
    }

    func beat(atOrBefore time: TimeInterval) -> TimeInterval {
        guard let grid, grid.period > 0.2 else { return time }
        return grid.offset + ((time - grid.offset) / grid.period).rounded(.down) * grid.period
    }

    /// Where a clip can start so that it holds `length`.
    func clamped(_ start: TimeInterval, length: TimeInterval) -> TimeInterval {
        min(max(0, start), max(0, duration - length))
    }
}

/// The mashup as it stands, for a video of a moment of it.
struct MashupClipSource: ClipSource, @unchecked Sendable {
    typealias Beats = ClipBeats
    typealias Line = ClipLine

    struct Lane {
        var symbol: String
        var title: String
        var artist: String
        var cover: UIImage?
        /// The stem's loudness, bar by bar (-1 where not separated).
        var bars: [Float]
        /// The original's, where the stem isn't known.
        var fallback: [Float]
        /// Where bar 0 is heard, and the seconds heard per second of the song.
        var start: TimeInterval
        var stretch: Double
        var beats: Beats?
        var color: UIColor
    }

    var vocals: Lane
    var music: Lane
    var top: UIColor
    var bottom: UIColor
    var lines: [Line]
    var duration: TimeInterval
    var mix: MashupStage.Mix
    var name: String

    var grid: ClipBeats? { music.beats }
    var vocalsColor: UIColor { vocals.color }
    var musicColor: UIColor { music.color }

    func loudness(at time: TimeInterval) -> (vocals: Float, music: Float) {
        (level(vocals, at: time), level(music, at: time))
    }

    func mix(from first: Int, count: Int, into samples: UnsafeMutablePointer<Float>) {
        for i in 0..<count {
            let (ml, mr) = mix.music(first + i)
            let (vl, vr) = mix.vocals(first + i)
            samples[2 * i] = MashupStage.limit(ml + vl)
            samples[2 * i + 1] = MashupStage.limit(mr + vr)
        }
    }

    func renderer(width: CGFloat) -> ClipRenderer { MashupClipRenderer(source: self, width: width) }

    /// 0…1, peaking on each of the music's beats, like the covers on screen.
    /// Counted in whole frames, so the first frame after every beat is the
    /// peak: at 30 fps no beat lands between two frames and looks weaker.
    func pulse(at time: TimeInterval, frame: TimeInterval = 1.0 / Double(MashupClipRenderer.fps)) -> Double {
        guard let beats = music.beats, beats.period > 0 else { return 0 }
        var since = (time - beats.offset).truncatingRemainder(dividingBy: beats.period)
        if since < 0 { since += beats.period }
        since = (since / frame).rounded(.down) * frame
        return exp(-since / beats.period * 7)
    }

    func level(_ lane: Lane, at time: TimeInterval) -> Float {
        let perBar = lane.stretch / MashupSide.barsPerSecond
        let i = Int(((time - lane.start) / perBar).rounded(.down))
        guard i >= 0 else { return 0 }
        if i < lane.bars.count, lane.bars[i] >= 0 { return lane.bars[i] }
        return i < lane.fallback.count ? lane.fallback[i] * 0.8 : 0
    }

    /// The best moment: where the singing and the music are both at their
    /// fullest, from the start of the line sung there, on a beat.
    func suggestedStart(length: TimeInterval) -> TimeInterval {
        let rate = 10.0
        let count = Int(duration * rate)
        let window = max(1, Int(length * rate))
        guard count > window else { return 0 }
        func reference(_ lane: Lane) -> Float {
            let values = lane.bars.filter { $0 > 0 }.sorted()
            guard !values.isEmpty else { return 1 }
            return max(values[Int(Double(values.count - 1) * 0.9)], 0.01)
        }
        let vocalsReference = reference(vocals)
        let musicReference = reference(music)
        var score = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / rate
            score[i] = min(level(vocals, at: t) / vocalsReference, level(music, at: t) / musicReference, 1)
        }
        var sum = score[0..<window].reduce(0, +)
        var best = (index: 0, sum: sum)
        for i in 1...(count - window) {
            sum += score[i + window - 1] - score[i - 1]
            if sum > best.sum { best = (i, sum) }
        }
        var start = Double(best.index) / rate
        if let line = lines.first(where: { $0.text != nil && $0.start >= start - 1 && $0.start <= start + 4 }) {
            start = line.start - 0.3
        }
        return clamped(beat(atOrBefore: start), length: length)
    }
}

// MARK: - Drawing

/// Draws a clip's frames: a still background, pictures placed over it, the
/// line sung, then what's drawn again each time.
class ClipRenderer: @unchecked Sendable {
    /// The video's width in pixels (9:16).
    static let width: CGFloat = 1080
    static let fps: Int32 = 30

    let clip: any ClipSource
    let size: CGSize
    /// Pixels in a point of a 390-wide frame.
    let k: CGFloat
    /// The background, for a preview to put the moving parts on.
    final var backdrop: UIImage?
    private var lineImages: [Int: UIImage] = [:]

    /// `width`: the output's in pixels (the video's, or a preview's).
    init(clip: any ClipSource, width: CGFloat) {
        self.clip = clip
        k = width / 390
        size = CGSize(width: width.rounded(), height: (width * 16 / 9).rounded())
    }

    /// A still picture placed in the frame (in its pixels): centered there,
    /// turned, scaled and faded.
    struct Placement {
        var id: Int
        var image: UIImage
        var center: CGPoint
        var size: CGSize
        var rotation: CGFloat = 0
        var scale: CGFloat = 1
        var alpha: CGFloat = 1
    }

    // MARK: Each kind of clip's own

    /// Where the line sung goes, in points of a 390-wide frame.
    var lineBox: CGRect { .zero }
    /// The background's look at `time`: drawn again only when it changes.
    func backdropStep(at time: TimeInterval) -> Int { 0 }
    /// A light over the background, part of it.
    func light(at time: TimeInterval) -> Placement? { nil }
    /// Titles over the background and its light, still.
    func drawTitles(in context: CGContext) {}
    /// The covers at `time`.
    func pictures(at time: TimeInterval) -> [Placement] { [] }
    /// The waves and the playhead at `time` (in a top-left context).
    func drawMoving(at time: TimeInterval, in context: CGContext) {}

    // MARK: A frame

    /// The frame at `time` (the source's seconds), in a top-left context.
    /// `backdrop`: false when the background is already there.
    final func draw(at time: TimeInterval, in context: CGContext, backdrop drawsBackdrop: Bool = true) {
        if drawsBackdrop { drawBackdrop(at: time, in: context) }
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        for placement in pictures(at: time) {
            context.saveGState()
            context.interpolationQuality = .high
            draw(placement, in: context)
            context.restoreGState()
        }
        for placement in lines(at: time) { draw(placement, in: context) }
        drawMoving(at: time, in: context)
    }

    /// Only what's still (in a top-left context).
    final func drawBackdrop(at time: TimeInterval, in context: CGContext) {
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        backdrop?.draw(in: CGRect(origin: .zero, size: size))
        if let light = light(at: time) { draw(light, in: context) }
        drawTitles(in: context)
    }

    /// The titles alone, for a preview: they go over its light.
    final private(set) lazy var titlesImage: UIImage = imageRenderer(size).image { drawTitles(in: $0.cgContext) }

    /// Like the screen's: the new line rises in as the old one leaves.
    final func lines(at time: TimeInterval) -> [Placement] {
        guard let index = clip.lineIndex(at: time) else { return [] }
        let progress = min(1, max(0, (time - clip.lines[index].start) / 0.35))
        let eased = CGFloat(1 - pow(1 - progress, 3))
        let box = CGRect(x: lineBox.minX * k, y: lineBox.minY * k, width: lineBox.width * k, height: lineBox.height * k)
        var placements: [Placement] = []
        if progress < 1, index > 0, eased < 0.995, let previous = lineImage(index - 1) {
            placements.append(Placement(id: index - 1, image: previous, center: CGPoint(x: box.midX, y: box.midY - 12 * eased * k),
                                        size: box.size, alpha: 1 - eased))
        }
        if eased > 0.005, let current = lineImage(index) {
            placements.append(Placement(id: index, image: current, center: CGPoint(x: box.midX, y: box.midY + 12 * (1 - eased) * k),
                                        size: box.size, scale: 0.96 + 0.04 * eased, alpha: eased))
        }
        // Only the lines around are kept.
        if lineImages.count > 3 {
            lineImages = lineImages.filter { $0.key == index || $0.key == index - 1 }
        }
        return placements
    }

    final func draw(_ placement: Placement, in context: CGContext) {
        context.saveGState()
        context.translateBy(x: placement.center.x, y: placement.center.y)
        if placement.rotation != 0 { context.rotate(by: placement.rotation) }
        context.scaleBy(x: placement.scale, y: placement.scale)
        let rect = CGRect(x: -placement.size.width / 2, y: -placement.size.height / 2, width: placement.size.width, height: placement.size.height)
        placement.image.draw(in: rect, blendMode: .normal, alpha: placement.alpha)
        context.restoreGState()
    }

    private func lineImage(_ index: Int) -> UIImage? {
        if let image = lineImages[index] { return image }
        guard index >= 0, index < clip.lines.count, let text = clip.lines[index].text else { return nil }
        let box = CGSize(width: lineBox.width * k, height: lineBox.height * k)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        // Up to two lines, a little smaller if it needs it (like the screen's).
        var points: CGFloat = 20
        var font = UIFont.systemFont(ofSize: points * k, weight: .bold)
        func attributed() -> NSAttributedString {
            NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.white, .paragraphStyle: paragraph])
        }
        var height = attributed().boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil).height
        while height > font.lineHeight * 2.2, points > 15 {
            points -= 1
            font = UIFont.systemFont(ofSize: points * k, weight: .bold)
            height = attributed().boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin], context: nil).height
        }
        let shown = min(ceil(height), ceil(font.lineHeight * 2) + 1)
        let string = attributed()
        let image = imageRenderer(box).image { _ in
            string.draw(with: CGRect(x: 0, y: (box.height - shown) / 2, width: box.width, height: shown), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }
        lineImages[index] = image
        return image
    }

    /// The cover filling `rect`, or the placeholder.
    final func drawArtwork(_ cover: UIImage?, in rect: CGRect) {
        guard let cover, cover.size.width > 0, cover.size.height > 0 else {
            UIColor(white: 0.16, alpha: 1).setFill()
            UIRectFill(rect)
            if let note = UIImage(systemName: "music.note", withConfiguration: UIImage.SymbolConfiguration(pointSize: rect.width * 0.36, weight: .medium))?
                .withTintColor(UIColor.white.withAlphaComponent(0.45), renderingMode: .alwaysOriginal) {
                note.draw(at: CGPoint(x: rect.midX - note.size.width / 2, y: rect.midY - note.size.height / 2))
            }
            return
        }
        let scale = max(rect.width / cover.size.width, rect.height / cover.size.height)
        let drawn = CGSize(width: cover.size.width * scale, height: cover.size.height * scale)
        cover.draw(in: CGRect(x: rect.midX - drawn.width / 2, y: rect.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
    }

    final func imageRenderer(_ size: CGSize, opaque: Bool = false) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format)
    }
}

/// Draws the clip's frames: the Mashup screen without its controls, the
/// covers beating, the line sung and both songs' waves going by.
final class MashupClipRenderer: ClipRenderer, @unchecked Sendable {
    let source: MashupClipSource
    private var vocalsCover: UIImage?
    private var musicCover: UIImage?

    override var lineBox: CGRect { Layout.line }

    /// The screen's layout, in points of a 390-wide frame.
    private enum Layout {
        static let width: CGFloat = 390
        static let title: CGFloat = 58
        static let covers = CGPoint(x: 195, y: 196)
        static let coverSide: CGFloat = 150
        static let shadowPad: CGFloat = 44
        static let line = CGRect(x: 28, y: 300, width: 334, height: 70)
        static let lanesX: CGFloat = 16
        static let lanesWidth: CGFloat = 358
        static let vocalsChip: CGFloat = 392
        static let timeline: CGFloat = 448
        static let musicChip: CGFloat = 574
        static let laneHeight: CGFloat = 54
        static let gap: CGFloat = 10
        static let pointsPerSecond: CGFloat = 32
    }

    /// `width`: the output's in pixels (the video's, or a preview's).
    /// `backdrop`: false when only the covers are wanted.
    init(source: MashupClipSource, width: CGFloat, backdrop makesBackdrop: Bool = true) {
        self.source = source
        super.init(clip: source, width: width)
        let context = CIContext(options: [.cacheIntermediates: false])
        backdrop = makesBackdrop ? makeBackdrop() : nil
        vocalsCover = makeCover(source.vocals, context: context)
        musicCover = makeCover(source.music, context: context)
    }

    // MARK: Moving parts

    /// The covers at `time`: the music behind, the vocals in front.
    override func pictures(at time: TimeInterval) -> [Placement] {
        covers(pulse: source.pulse(at: time))
    }

    private func covers(pulse: Double) -> [Placement] {
        let side = Layout.coverSide
        return [false, true].compactMap { front in
            guard let image = front ? vocalsCover : musicCover else { return nil }
            let center = CGPoint(
                x: (Layout.covers.x + (front ? -0.34 : 0.36) * side) * k,
                y: (Layout.covers.y + (front ? 0.05 : -0.05) * side) * k
            )
            return Placement(id: front ? 1 : 0, image: image, center: center, size: image.size,
                             rotation: (front ? -4 : 5) * .pi / 180, scale: (front ? 1 : 0.84) * (1 + 0.03 * pulse))
        }
    }

    /// The waves and the playhead at `time` (in a top-left context).
    override func drawMoving(at time: TimeInterval, in context: CGContext) {
        drawLane(source.vocals, top: Layout.timeline, time: time, in: context)
        drawLane(source.music, top: Layout.timeline + Layout.laneHeight + Layout.gap, time: time, in: context)
        let x = (Layout.lanesX + Layout.lanesWidth / 2) * k
        let playhead = CGRect(x: x - k, y: (Layout.timeline - 4) * k, width: 2 * k, height: (Layout.laneHeight * 2 + Layout.gap + 8) * k)
        context.setFillColor(UIColor.white.cgColor)
        context.addPath(CGPath(roundedRect: playhead, cornerWidth: k, cornerHeight: k, transform: nil))
        context.fillPath()
    }

    /// A song's lane, as the screen's timeline draws it.
    private func drawLane(_ lane: MashupClipSource.Lane, top: CGFloat, time: TimeInterval, in context: CGContext) {
        let rect = CGRect(x: Layout.lanesX * k, y: top * k, width: Layout.lanesWidth * k, height: Layout.laneHeight * k)
        let pps = Double(Layout.pointsPerSecond * k)
        let center = Double(rect.midX)
        let span = Double(rect.width) / 2 / pps + 0.3
        let perBar = lane.stretch / MashupSide.barsPerSecond
        let count = max(lane.bars.count, lane.fallback.count)
        let first = max(0, Int(((time - span - lane.start) / perBar).rounded(.down)))
        let last = min(count - 1, Int(((time + span - lane.start) / perBar).rounded(.up)))
        let width = max(1.2, min(2.2, perBar * Double(Layout.pointsPerSecond) * 0.62)) * Double(k)
        let height = Double(rect.height) - 14 * Double(k)
        let played = CGMutablePath()
        let ahead = CGMutablePath()
        if first <= last {
            for i in first...last {
                let x = center + (lane.start + Double(i) * perBar - time) * pps
                let stem = i < lane.bars.count ? lane.bars[i] : -1
                let level = stem >= 0 ? stem : (i < lane.fallback.count ? lane.fallback[i] * 0.8 : 0.05)
                let h = max(2 * Double(k), Double(level) * height)
                let bar = CGRect(x: x - width / 2, y: Double(rect.midY) - h / 2, width: width, height: h)
                let radius = min(width, h) / 2
                (x < center ? played : ahead).addRoundedRect(in: bar, cornerWidth: radius, cornerHeight: radius)
            }
        }
        context.saveGState()
        context.clip(to: rect)
        context.addPath(played)
        context.setFillColor(lane.color.cgColor)
        context.fillPath()
        context.addPath(ahead)
        context.setFillColor(lane.color.withAlphaComponent(0.5).cgColor)
        context.fillPath()
        // The beats, where the song is.
        let end = lane.start + Double(count) * perBar
        let from = max(time - span, lane.start)
        let to = min(time + span, end)
        if let beats = lane.beats, beats.period > 0.2, from < to {
            let ticks = CGMutablePath()
            let k0 = Int(((from - beats.offset) / beats.period).rounded(.up))
            let k1 = Int(((to - beats.offset) / beats.period).rounded(.down))
            if k0 <= k1 {
                for j in k0...k1 {
                    let x = CGFloat(center + (beats.offset + Double(j) * beats.period - time) * pps)
                    ticks.addRect(CGRect(x: x - 0.5 * k, y: rect.minY + 3 * k, width: k, height: 5 * k))
                    ticks.addRect(CGRect(x: x - 0.5 * k, y: rect.maxY - 8 * k, width: k, height: 5 * k))
                }
            }
            context.addPath(ticks)
            context.setFillColor(UIColor.white.withAlphaComponent(0.3).cgColor)
            context.fillPath()
        }
        context.restoreGState()
    }

    // MARK: Library covers

    /// The covers as on screen, still, on the same background: the
    /// mashup's cover in the library (`side` pixels square).
    static func duoArtwork(_ source: MashupClipSource, side: CGFloat) -> UIImage {
        // Each cover about half the square, the pair centered in it.
        let cover = side * 0.5
        let renderer = MashupClipRenderer(source: source, width: Layout.width * cover / Layout.coverSide, backdrop: false)
        let k = renderer.k
        let anchor = CGPoint(x: Layout.covers.x * k, y: Layout.covers.y * k)
        let shift = CGPoint(x: side / 2 + 0.03 * cover - anchor.x, y: side / 2 - 0.04 * cover - anchor.y)
        return renderer.imageRenderer(CGSize(width: side, height: side), opaque: true).image { context in
            let cg = context.cgContext
            UIColor.black.setFill()
            cg.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let colors = [source.top.withAlphaComponent(0.95).cgColor, source.bottom.withAlphaComponent(0.95).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])
            }
            cg.translateBy(x: shift.x, y: shift.y)
            cg.interpolationQuality = .high
            for placement in renderer.covers(pulse: 0) { renderer.draw(placement, in: cg) }
        }
    }

    /// The two covers cut along the diagonal: the vocals' above, the
    /// music's below.
    static func blendArtwork(vocals: UIImage?, music: UIImage?, side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: square.size, format: format).image { context in
            let cg = context.cgContext
            cg.interpolationQuality = .high
            fill(square, with: vocals)
            cg.saveGState()
            let lower = UIBezierPath()
            lower.move(to: CGPoint(x: side, y: 0))
            lower.addLine(to: CGPoint(x: side, y: side))
            lower.addLine(to: CGPoint(x: 0, y: side))
            lower.close()
            lower.addClip()
            fill(square, with: music)
            cg.restoreGState()
            // The seam, lit like an edge.
            let seam = UIBezierPath()
            seam.move(to: CGPoint(x: side + 2, y: -2))
            seam.addLine(to: CGPoint(x: -2, y: side + 2))
            seam.lineWidth = side * 0.006
            cg.saveGState()
            cg.setShadow(offset: .zero, blur: side * 0.02, color: UIColor.black.withAlphaComponent(0.45).cgColor)
            UIColor.white.withAlphaComponent(0.9).setStroke()
            seam.stroke()
            cg.restoreGState()
        }
    }

    /// A cover filling `rect` (cropped to it), or a dark square with a note.
    private static func fill(_ rect: CGRect, with image: UIImage?) {
        guard let image, image.size.width > 0, image.size.height > 0 else {
            UIColor(white: 0.16, alpha: 1).setFill()
            UIRectFill(rect)
            if let note = UIImage(systemName: "music.note", withConfiguration: UIImage.SymbolConfiguration(pointSize: rect.width * 0.2, weight: .medium))?
                .withTintColor(UIColor.white.withAlphaComponent(0.45), renderingMode: .alwaysOriginal) {
                note.draw(at: CGPoint(x: rect.midX - note.size.width / 2, y: rect.midY - note.size.height / 2))
            }
            return
        }
        let scale = max(rect.width / image.size.width, rect.height / image.size.height)
        let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        image.draw(in: CGRect(x: rect.midX - drawn.width / 2, y: rect.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
    }

    // MARK: Still parts (drawn once)

    private func makeBackdrop() -> UIImage {
        imageRenderer(size, opaque: true).image { context in
            let cg = context.cgContext
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            let colors = [source.top.withAlphaComponent(0.95).cgColor, source.bottom.withAlphaComponent(0.95).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let title = NSAttributedString(string: String(localized: "Mashup"), attributes: [
                .font: UIFont.systemFont(ofSize: 15 * k, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.7)
            ])
            let titleSize = title.size()
            title.draw(at: CGPoint(x: (size.width - titleSize.width) / 2, y: Layout.title * k - titleSize.height / 2))
            drawChip(source.vocals, top: Layout.vocalsChip, in: cg)
            drawChip(source.music, top: Layout.musicChip, in: cg)
            for top in [Layout.timeline, Layout.timeline + Layout.laneHeight + Layout.gap] {
                let rect = CGRect(x: Layout.lanesX * k, y: top * k, width: Layout.lanesWidth * k, height: Layout.laneHeight * k)
                UIColor.white.withAlphaComponent(0.07).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: 14 * k).fill()
            }
        }
    }

    /// The song's chip: its cover, title, and role with the artist.
    private func drawChip(_ lane: MashupClipSource.Lane, top: CGFloat, in context: CGContext) {
        let titleFont = UIFont.systemFont(ofSize: 15 * k, weight: .semibold)
        let captionFont = UIFont.systemFont(ofSize: 12 * k)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSAttributedString(string: lane.title, attributes: [.font: titleFont, .foregroundColor: UIColor.white, .paragraphStyle: paragraph])
        let artist = NSAttributedString(string: lane.artist, attributes: [.font: captionFont, .foregroundColor: UIColor.white.withAlphaComponent(0.6), .paragraphStyle: paragraph])
        let symbol = UIImage(systemName: lane.symbol, withConfiguration: UIImage.SymbolConfiguration(font: captionFont))?
            .withTintColor(UIColor.white.withAlphaComponent(0.6), renderingMode: .alwaysOriginal)
        let symbolWidth = symbol.map { $0.size.width + 4 * k } ?? 0
        let textWidth = min(220 * k, max(ceil(title.size().width), symbolWidth + ceil(artist.size().width)))
        let height = 48 * k
        let chip = CGRect(x: Layout.lanesX * k, y: top * k, width: 53 * k + textWidth + 14 * k, height: height)
        let capsule = UIBezierPath(roundedRect: chip, cornerRadius: height / 2)
        UIColor.white.withAlphaComponent(0.1).setFill()
        capsule.fill()
        UIColor.white.withAlphaComponent(0.16).setStroke()
        capsule.lineWidth = 0.75 * k
        capsule.stroke()
        let art = CGRect(x: chip.minX + 5 * k, y: chip.minY + 5 * k, width: 38 * k, height: 38 * k)
        context.saveGState()
        UIBezierPath(roundedRect: art, cornerRadius: 7 * k).addClip()
        drawArtwork(lane.cover, in: art)
        context.restoreGState()
        let x = art.maxX + 10 * k
        let titleHeight = ceil(titleFont.lineHeight)
        let captionHeight = ceil(captionFont.lineHeight)
        let textTop = chip.midY - (titleHeight + k + captionHeight) / 2
        title.draw(with: CGRect(x: x, y: textTop, width: textWidth, height: titleHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        var captionX = x
        let captionTop = textTop + titleHeight + k
        if let symbol {
            symbol.draw(at: CGPoint(x: captionX, y: captionTop + (captionHeight - symbol.size.height) / 2))
            captionX += symbolWidth
        }
        artist.draw(with: CGRect(x: captionX, y: captionTop, width: max(0, x + textWidth - captionX), height: captionHeight), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }

    /// A cover as the screen shows it: rounded, its role's badge, its shadow.
    private func makeCover(_ lane: MashupClipSource.Lane, context ciContext: CIContext) -> UIImage {
        let side = Layout.coverSide * k
        let pad = Layout.shadowPad * k
        return imageRenderer(CGSize(width: side + 2 * pad, height: side + 2 * pad)).image { context in
            let cg = context.cgContext
            let rect = CGRect(x: pad, y: pad, width: side, height: side)
            let shape = UIBezierPath(roundedRect: rect, cornerRadius: side * 0.08)
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 0, height: 8 * k), blur: 18 * k, color: UIColor.black.withAlphaComponent(0.35).cgColor)
            UIColor.black.setFill()
            shape.fill()
            cg.restoreGState()
            cg.saveGState()
            shape.addClip()
            drawArtwork(lane.cover, in: rect)
            cg.restoreGState()
            // The badge: frosted glass over the cover.
            let diameter = side * 0.24
            let inset = side * 0.05
            let badge = CGRect(x: rect.maxX - inset - diameter, y: rect.maxY - inset - diameter, width: diameter, height: diameter)
            let circle = UIBezierPath(ovalIn: badge)
            cg.saveGState()
            circle.addClip()
            if let frosted = frosted(lane.cover, under: badge, coverRect: rect, context: ciContext) {
                frosted.draw(in: badge)
            } else {
                UIColor(white: 0.3, alpha: 1).setFill()
                cg.fill(badge)
            }
            UIColor.white.withAlphaComponent(0.14).setFill()
            cg.fill(badge)
            cg.restoreGState()
            let rim = UIBezierPath(ovalIn: badge.insetBy(dx: 0.4 * k, dy: 0.4 * k))
            rim.lineWidth = 0.8 * k
            UIColor.white.withAlphaComponent(0.35).setStroke()
            rim.stroke()
            if let symbol = UIImage(systemName: lane.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: side * 0.11, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                symbol.draw(at: CGPoint(x: badge.midX - symbol.size.width / 2, y: badge.midY - symbol.size.height / 2))
            }
        }
    }

    private func frosted(_ cover: UIImage?, under badge: CGRect, coverRect: CGRect, context: CIContext) -> UIImage? {
        guard cover != nil else { return nil }
        let piece = imageRenderer(badge.size, opaque: true).image { _ in
            drawArtwork(cover, in: coverRect.offsetBy(dx: -badge.minX, dy: -badge.minY))
        }
        guard let input = CIImage(image: piece) else { return nil }
        let blurred = input.clampedToExtent().applyingGaussianBlur(sigma: 5 * Double(k)).cropped(to: input.extent)
        guard let image = context.createCGImage(blurred, from: input.extent) else { return nil }
        return UIImage(cgImage: image)
    }

}

// MARK: - Export

enum ClipExporter {
    struct Failure: LocalizedError {
        var errorDescription: String? { String(localized: "The video couldn't be made.") }
    }

    /// The clip from `start` to `end` (its source's seconds) with its sound,
    /// in one pass: the frames and the mix go straight into the file.
    static func writeVideo(renderer: ClipRenderer, start: TimeInterval, end: TimeInterval, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let source = renderer.clip
        let size = renderer.size
        let fps = ClipRenderer.fps
        let duration = end - start
        let frames = Int(duration * Double(fps))
        guard frames > 0 else { throw Failure() }

        let directory = FileManager.default.temporaryDirectory.appending(path: "MashupClip", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appending(path: String(source.name.prefix(120)) + ".mp4")
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 2_500_000,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps) * 4
            ]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height)
        ])
        writer.add(input)

        // The sound: the mix itself, faded in and out.
        let rate = StageTrack.sampleRate
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var formatOut: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &formatOut)
        guard let audioFormat = formatOut else { throw Failure() }
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ], sourceFormatHint: audioFormat)
        audioInput.expectsMediaDataInRealTime = false
        writer.add(audioInput)

        guard writer.startWriting() else { throw Failure() }
        writer.startSession(atSourceTime: .zero)

        let first = Int((start * rate).rounded())
        let total = Int((duration * rate).rounded())
        let fadeIn = Int(0.25 * rate)
        let fadeOut = Int(min(0.8, duration / 4) * rate)
        var written = 0
        func nextAudio() -> CMSampleBuffer? {
            let n = min(4096, total - written)
            guard n > 0 else { return nil }
            let bytes = n * 8
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == kCMBlockBufferNoErr,
                  let block else { return nil }
            var data: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &data) == kCMBlockBufferNoErr,
                  let data else { return nil }
            let from = written
            data.withMemoryRebound(to: Float.self, capacity: n * 2) { samples in
                source.mix(from: first + from, count: n, into: samples)
                for i in 0..<n {
                    let j = from + i
                    var gain: Float = 1
                    if j < fadeIn { gain = Float(j) / Float(fadeIn) }
                    if total - j < fadeOut { gain = min(gain, Float(total - j) / Float(fadeOut)) }
                    samples[2 * i] *= gain
                    samples[2 * i + 1] *= gain
                }
            }
            var buffer: CMSampleBuffer?
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: audioFormat, sampleCount: n, presentationTimeStamp: CMTime(value: CMTimeValue(from), timescale: CMTimeScale(rate)), packetDescriptions: nil, sampleBufferOut: &buffer) == noErr else { return nil }
            written += n
            return buffer
        }
        var audioDone = false
        /// The sound up to `time` (a little ahead), so both tracks move together.
        func feedAudio(upTo time: Double) {
            while !audioDone, audioInput.isReadyForMoreMediaData, Double(written) / rate <= time {
                guard let buffer = nextAudio() else {
                    audioDone = true
                    audioInput.markAsFinished()
                    return
                }
                audioInput.append(buffer)
            }
        }

        // The background drawn once (and when it changes); each frame starts
        // as a copy of it.
        guard let pool = adaptor.pixelBufferPool else { throw Failure() }
        func makeBuffer() throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw Failure() }
            return buffer
        }
        /// A top-left context on the buffer.
        func context(for buffer: CVPixelBuffer) -> CGContext? {
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer),
                width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )
            context?.translateBy(x: 0, y: size.height)
            context?.scaleBy(x: 1, y: -1)
            return context
        }
        let backdrop = try makeBuffer()
        CVPixelBufferLockBaseAddress(backdrop, [])
        defer { CVPixelBufferUnlockBaseAddress(backdrop, []) }
        var step = renderer.backdropStep(at: start)
        if let context = context(for: backdrop) { renderer.drawBackdrop(at: start, in: context) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(backdrop)
        let height = CVPixelBufferGetHeight(backdrop)

        for frame in 0..<frames {
            let time = Double(frame) / Double(fps)
            while !input.isReadyForMoreMediaData {
                feedAudio(upTo: time + 1)
                try await Task.sleep(for: .milliseconds(2))
            }
            try Task.checkCancellation()
            let stepNow = renderer.backdropStep(at: start + time)
            if stepNow != step {
                step = stepNow
                if let context = context(for: backdrop) { renderer.drawBackdrop(at: start + time, in: context) }
            }
            let buffer = try makeBuffer()
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer), let bare = CVPixelBufferGetBaseAddress(backdrop),
               CVPixelBufferGetBytesPerRow(buffer) == bytesPerRow, CVPixelBufferGetHeight(buffer) == height {
                memcpy(base, bare, bytesPerRow * height)
                if let context = context(for: buffer) { renderer.draw(at: start + time, in: context, backdrop: false) }
            } else if let context = context(for: buffer) {
                renderer.draw(at: start + time, in: context)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
            feedAudio(upTo: time + 0.5)
            if frame % 10 == 0 { progress(Double(frame) / Double(frames) * 0.97) }
        }
        input.markAsFinished()
        while !audioDone {
            feedAudio(upTo: .infinity)
            if !audioDone { try await Task.sleep(for: .milliseconds(2)) }
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw Failure()
        }
        progress(1)
        return output
    }
}

// MARK: - Sheet

/// Choose a moment of the mashup or the remix and share it as a video: the
/// screen without its controls, the moment playing while it's chosen.
struct ClipSheet: View {
    let model: any ClipPlayer
    /// Set for a remix: its video can have another cover.
    var remix: RemixModel?
    let makeSource: () -> (any ClipSource)?

    @Environment(\.dismiss) private var dismiss
    @AppStorage("mashupClipLength") private var length: Double = 30
    @State private var source: (any ClipSource)?
    @State private var overview: [ClipRange.Column] = []
    @State private var preview: ClipRenderer?
    @State private var start: TimeInterval = 0
    @State private var isDragging = false
    @State private var pausedByUser = false
    @State private var wasPlaying = false
    @State private var exporting: Double?
    @State private var exportTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var covers = RemixCovers()
    @State private var coverStyle: RemixCoverStyle? = .original
    @State private var photoItem: PhotosPickerItem?
    @State private var choosesCover = false
    /// The remix with its song's own cover.
    @State private var original: RemixClipSource?
    @State private var wearTask: Task<Void, Never>?
    @State private var wornStyle: RemixCoverStyle? = .original
    @State private var previewTurn = 0

    private static let lengths: [Double] = [15, 30, 60]
    private static let previewWidth: CGFloat = 250

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                previewCard
                    .frame(maxHeight: .infinity)
                if let source {
                    // One in the other's place: the preview doesn't move.
                    ZStack {
                        moment(source)
                            .modifier(SwappedOut(isOut: choosesCover))
                        if original != nil {
                            RemixCoverChoices(covers: covers, selection: $coverStyle, photoItem: $photoItem, first: .original)
                                .modifier(SwappedOut(isOut: !choosesCover))
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 12)
            .safeAreaInset(edge: .bottom) { shareButton }
            .navigationTitle("Video Clip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
                if original != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button(choosesCover ? LocalizedStringKey("Done") : LocalizedStringKey("Cover")) {
                            withAnimation(.smooth(duration: 0.35)) { choosesCover.toggle() }
                        }
                        .disabled(exporting != nil)
                    }
                }
            }
        }
        .tint(.white)
        .environment(\.colorScheme, .dark)
        // Opaque, as a full-height sheet: the screen's colors don't
        // tint it through the glass.
        .presentationBackground(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
        .presentationDetents([.large])
        .onAppear(perform: prepare)
        .onDisappear {
            exportTask?.cancel()
            wearTask?.cancel()
            if !wasPlaying { model.pausePlayback() }
        }
        .onChange(of: length) { _, _ in
            guard let source else { return }
            start = source.clamped(start, length: clipLength)
            restart()
        }
        .task {
            // The moment again and again while it's chosen.
            while true {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                // Closed as it woke up: what onDisappear stopped stays so.
                if Task.isCancelled { return }
                guard source != nil, !isDragging, !pausedByUser else { continue }
                let time = model.displayTime
                if !model.isPlaying || time >= start + clipLength || time < start - 0.3 {
                    model.play(from: start)
                }
            }
        }
        // Only drawn once they're wanted.
        .task(id: choosesCover || coverStyle != .original) {
            guard choosesCover || coverStyle != .original, let remix, let song = remix.song, let style = remix.style else { return }
            let levels = remix.overview(200)
            await covers.load(song, style: style, showing: coverStyle) { levels }
        }
        .onChange(of: covers.image(coverStyle)) { wear() }
        .onChange(of: coverStyle) {
            wear()
            remember()
        }
        .onChange(of: covers.colors) { remember() }
        .onChange(of: covers.custom) { remember() }
        .sensoryFeedback(.selection, trigger: start)
        .alert("Couldn't Share", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func moment(_ source: any ClipSource) -> some View {
        VStack(spacing: 18) {
            ClipRange(source: source, columns: overview, model: model, start: $start, length: clipLength, isDragging: $isDragging) {
                restart()
            }
            Picker("Length", selection: Binding(get: { clipLength }, set: { length = $0 })) {
                ForEach(lengths(for: source), id: \.self) { value in
                    Text(Duration.seconds(value.rounded()).formatted(.units(allowed: [.seconds], width: .abbreviated)))
                        .tag(value)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var clipLength: TimeInterval {
        guard let source else { return length }
        let options = lengths(for: source)
        return options.last { $0 <= length + 0.01 } ?? options[0]
    }

    /// The lengths that fit, and the whole of it when it's shorter than some.
    private func lengths(for source: any ClipSource) -> [Double] {
        var options = Self.lengths.filter { $0 < source.duration - 1 }
        if options.count < Self.lengths.count { options.append(source.duration) }
        return options
    }

    // MARK: Preview

    private var previewCard: some View {
        ZStack {
            if let preview {
                // With another cover it fades in over the last one.
                ClipPreview(renderer: preview, model: model, frozenAt: isDragging ? start : nil)
                    .id(previewTurn)
                    .zIndex(Double(previewTurn))
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.linear(duration: 0.05).delay(0.35))))
            } else {
                Color.black
            }
        }
        .aspectRatio(9 / 16, contentMode: .fit)
        .frame(maxWidth: Self.previewWidth)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            Image(systemName: "play.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .glassEffect(.regular, in: Circle())
                .opacity(pausedByUser ? 1 : 0)
                .scaleEffect(pausedByUser ? 1 : 0.8)
                .animation(.smooth(duration: 0.25), value: pausedByUser)
        }
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
        .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onTapGesture {
            pausedByUser.toggle()
            if pausedByUser {
                model.pausePlayback()
            } else {
                restart()
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Preview")
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(pausedByUser ? Text("Paused") : Text("Playing"))
    }

    private func prepare() {
        guard source == nil, let source = makeSource() else { return }
        wasPlaying = model.isPlaying
        self.source = source
        overview = ClipRange.overview(source)
        preview = source.renderer(width: Self.previewPixels)
        if remix != nil { original = source as? RemixClipSource }
        if original != nil, let look = remix?.look {
            covers.recall(look)
            coverStyle = look.style
        }
        let length = clipLength
        // Where it's being listened to, from the line sung there; otherwise
        // the best moment.
        let now = model.displayTime
        if now > 1 {
            var from = now - 1
            if let index = source.lineIndex(at: now), source.lines[index].text != nil, now - source.lines[index].start < 8 {
                from = source.lines[index].start - 0.3
            }
            start = source.clamped(source.beat(atOrBefore: from), length: length)
        } else {
            start = source.suggestedStart(length: length)
        }
        model.play(from: start)
    }

    private func restart() {
        pausedByUser = false
        model.play(from: start)
    }

    private static var previewPixels: CGFloat { previewWidth * min(UIScreen.main.scale, 2) }

    // MARK: Cover

    /// The preview with the cover chosen, once it's drawn.
    private func wear() {
        guard let original, let style = coverStyle else { return }
        let image = style == .original ? nil : covers.image(style)
        guard style == .original || image != nil else { return }
        let width = Self.previewPixels
        wearTask?.cancel()
        wearTask = Task {
            let (made, renderer) = await Task.detached(priority: .userInitiated) {
                let source = image.map(original.wearing) ?? original
                return (source, source.renderer(width: width))
            }.value
            guard !Task.isCancelled else { return }
            source = made
            // A colour being looked for: it just follows.
            if style == wornStyle, covers.colors == .custom {
                preview = renderer
            } else {
                withAnimation(.smooth(duration: 0.35)) {
                    preview = renderer
                    previewTurn += 1
                }
            }
            wornStyle = style
        }
    }

    /// The library starts with the same one. A photo isn't kept.
    private func remember() {
        guard original != nil, let coverStyle, coverStyle != .photo else { return }
        remix?.look = RemixCoverLook(style: coverStyle, colors: covers.colors, custom: covers.custom)
    }

    // MARK: Share

    private var shareButton: some View {
        Button(action: share) {
            ZStack {
                // As tall either way: nothing above moves.
                Label("Share", systemImage: "square.and.arrow.up")
                    .hidden()
                if exporting != nil {
                    HStack(spacing: 10) {
                        ProgressView(value: exporting ?? 0)
                            .progressViewStyle(.circular)
                            .tint(.black)
                        Text("Making the Video…")
                    }
                    .transition(.blurReplace)
                } else {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .transition(.blurReplace)
                }
            }
            .font(.headline)
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.glassProminent)
        .tint(.white)
        .disabled(exporting != nil || source == nil)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .animation(.smooth, value: exporting != nil)
    }

    private func share() {
        guard let source else { return }
        let from = start
        let to = start + clipLength
        exporting = 0
        exportTask = Task {
            var source = source
            // In the last colours chosen, even if they aren't drawn yet.
            if let original, let coverStyle, coverStyle != .original, let cover = await covers.final(coverStyle) { source = original.wearing(cover) }
            let renderer = source.renderer(width: ClipRenderer.width)
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try await ClipExporter.writeVideo(renderer: renderer, start: from, end: to) { value in
                        Task { @MainActor in
                            if exporting != nil { exporting = value }
                        }
                    }
                }.value
                exporting = nil
                present(url)
            } catch is CancellationError {
                exporting = nil
            } catch {
                exporting = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private func present(_ url: URL) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
            var top = window.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 60, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
    }
}

/// Out of the way of what takes its place, its room kept.
private struct SwappedOut: ViewModifier {
    let isOut: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isOut ? 0 : 1)
            .blur(radius: isOut ? 10 : 0)
            .scaleEffect(isOut ? 0.97 : 1)
            .allowsHitTesting(!isOut)
            .accessibilityHidden(isOut)
    }
}

/// The clip as it'll look, playing: its still background, the covers and
/// the line placed over it, only the waves drawn again (as often as the
/// video's frames).
private struct ClipPreview: View {
    let renderer: ClipRenderer
    let model: any ClipPlayer
    /// While the window's dragged: the frame at its start, still.
    let frozenAt: TimeInterval?

    var body: some View {
        GeometryReader { proxy in
            let f = proxy.size.width / max(renderer.size.width, 1)
            ZStack(alignment: .topLeading) {
                if let backdrop = renderer.backdrop {
                    Image(uiImage: backdrop)
                        .resizable()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
                TimelineView(.animation(minimumInterval: 1.0 / Double(MashupClipRenderer.fps), paused: !model.isPlaying || frozenAt != nil)) { _ in
                    let time = frozenAt ?? model.displayTime
                    ZStack(alignment: .topLeading) {
                        if let light = renderer.light(at: time) {
                            piece(light, f: f)
                            Image(uiImage: renderer.titlesImage)
                                .resizable()
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                        ForEach(renderer.pictures(at: time), id: \.id) { piece($0, f: f) }
                        ForEach(renderer.lines(at: time), id: \.id) { piece($0, f: f) }
                        Canvas { context, _ in
                            context.withCGContext { cg in
                                cg.scaleBy(x: f, y: f)
                                UIGraphicsPushContext(cg)
                                renderer.drawMoving(at: time, in: cg)
                                UIGraphicsPopContext()
                            }
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
                }
            }
        }
    }

    private func piece(_ placement: ClipRenderer.Placement, f: CGFloat) -> some View {
        Image(uiImage: placement.image)
            .resizable()
            .frame(width: placement.size.width * f, height: placement.size.height * f)
            .scaleEffect(placement.scale)
            .rotationEffect(.radians(placement.rotation))
            .opacity(placement.alpha)
            .position(x: placement.center.x * f, y: placement.center.y * f)
    }
}

/// The whole of it at a glance, the clip's window on it: drag it along
/// (it snaps to its beats), or touch elsewhere to bring it there.
struct ClipRange: View {
    struct Column {
        var vocals: Float
        var music: Float
    }

    let source: any ClipSource
    /// From `overview(_:)`, made once.
    let columns: [Column]
    let model: any ClipPlayer
    @Binding var start: TimeInterval
    let length: TimeInterval
    @Binding var isDragging: Bool
    let onCommit: () -> Void

    @State private var grabbed: TimeInterval?

    private static let columnCount = 90

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { proxy in
                let width = proxy.size.width
                Canvas { context, size in
                    draw(in: &context, size: size)
                }
                .overlay(alignment: .topLeading) {
                    if !isDragging {
                        playhead(width: width, height: proxy.size.height)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in drag(value, width: width) }
                        .onEnded { _ in
                            grabbed = nil
                            isDragging = false
                            onCommit()
                        }
                )
            }
            .frame(height: 60)
            Text(verbatim: "\(Self.format(start)) – \(Self.format(start + length))")
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.6))
        }
        .accessibilityElement()
        .accessibilityLabel("Clip Start")
        .accessibilityValue(Text(verbatim: "\(Self.format(start)) – \(Self.format(start + length))"))
        .accessibilityAdjustableAction { direction in
            let period = source.grid.map { $0.period > 0.2 ? $0.period : 1 } ?? 1
            let step = max(period, 1) * (direction == .increment ? 1 : -1)
            start = source.clamped(source.beat(near: start + step), length: length)
            onCommit()
        }
    }

    /// Where the moment playing is, going through the window.
    private func playhead(width: CGFloat, height: CGFloat) -> some View {
        let duration = source.duration
        let start = start
        let end = start + length
        // Slow: 60 a second is more than it needs.
        return TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !model.isPlaying)) { _ in
            let time = model.displayTime
            let shown = duration > 0 && time >= start - 0.05 && time <= end + 0.05
            let x0 = CGFloat(start / max(duration, 0.001)) * width
            let x1 = CGFloat(end / max(duration, 0.001)) * width
            // Inside the window's frame.
            let x = min(max(CGFloat(time / max(duration, 0.001)) * width, x0 + 4.5), max(x0 + 4.5, x1 - 4.5))
            Capsule()
                .fill(.white)
                .frame(width: 2, height: max(0, height - 14))
                .shadow(color: .black.opacity(0.3), radius: 2)
                .position(x: x, y: height / 2)
                .opacity(shown ? 1 : 0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drag(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0, source.duration > 0 else { return }
        let perPoint = source.duration / Double(width)
        if grabbed == nil {
            isDragging = true
            let x0 = start / perPoint
            let x1 = (start + length) / perPoint
            let touched = Double(value.startLocation.x)
            grabbed = touched >= x0 - 8 && touched <= x1 + 8 ? start : touched * perPoint - length / 2
        }
        let raw = (grabbed ?? start) + Double(value.translation.width) * perPoint
        let snapped = source.clamped(source.beat(near: source.clamped(raw, length: length)), length: length)
        if abs(snapped - start) > 0.001 { start = snapped }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        guard !columns.isEmpty, source.duration > 0 else { return }
        let step = size.width / CGFloat(columns.count)
        let barWidth = max(1.5, step * 0.55)
        let x0 = CGFloat(start / source.duration) * size.width
        let x1 = CGFloat((start + length) / source.duration) * size.width
        let room = size.height - 16
        var musicIn = Path(), musicOut = Path(), vocalsIn = Path(), vocalsOut = Path()
        for (i, column) in columns.enumerated() {
            let x = (CGFloat(i) + 0.5) * step
            let inside = x >= x0 && x <= x1
            let musicHeight = max(3, CGFloat(column.music) * room)
            let music = Path(roundedRect: CGRect(x: x - barWidth / 2, y: size.height / 2 - musicHeight / 2, width: barWidth, height: musicHeight), cornerRadius: barWidth / 2)
            if inside { musicIn.addPath(music) } else { musicOut.addPath(music) }
            guard column.vocals > 0.02 else { continue }
            let vocalsHeight = max(2, CGFloat(column.vocals) * room * 0.8)
            let thin = barWidth * 0.6
            let vocals = Path(roundedRect: CGRect(x: x - thin / 2, y: size.height / 2 - vocalsHeight / 2, width: thin, height: vocalsHeight), cornerRadius: thin / 2)
            if inside { vocalsIn.addPath(vocals) } else { vocalsOut.addPath(vocals) }
        }
        let musicColor = Color(uiColor: source.musicColor)
        let vocalsColor = Color(uiColor: source.vocalsColor)
        context.fill(musicOut, with: .color(musicColor.opacity(0.18)))
        context.fill(vocalsOut, with: .color(vocalsColor.opacity(0.3)))
        context.fill(musicIn, with: .color(musicColor.opacity(0.5)))
        context.fill(vocalsIn, with: .color(vocalsColor))
        let window = CGRect(x: x0, y: 0, width: max(x1 - x0, 6), height: size.height).insetBy(dx: 1.25, dy: 1.25)
        let frame = Path(roundedRect: window, cornerRadius: 10, style: .continuous)
        context.fill(frame, with: .color(.white.opacity(0.06)))
        context.stroke(frame, with: .color(.white), lineWidth: 2.5)
    }

    /// Each column's loudest singing and music.
    static func overview(_ source: any ClipSource) -> [Column] {
        guard source.duration > 0 else { return [] }
        let per = source.duration / Double(columnCount)
        let samples = 8
        return (0..<columnCount).map { column in
            var vocals: Float = 0
            var music: Float = 0
            for s in 0..<samples {
                let t = (Double(column) + (Double(s) + 0.5) / Double(samples)) * per
                let level = source.loudness(at: t)
                vocals = max(vocals, level.vocals)
                music = max(music, level.music)
            }
            return Column(vocals: min(1, vocals), music: min(1, music))
        }
    }

    private static func format(_ time: TimeInterval) -> String {
        Duration.seconds(max(0, time)).formatted(.time(pattern: .minuteSecond))
    }
}
