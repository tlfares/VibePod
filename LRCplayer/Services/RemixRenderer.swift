import Accelerate
import AVFoundation
import Foundation

// MARK: - The song on the remix's beats

/// The song's voice and music stretched so that every beat of theirs falls
/// on one of the remix's, whatever the drummer did.
final class RemixStems: @unchecked Sendable {
    let count: Int
    let voiceLeft: UnsafeMutablePointer<Float>
    let voiceRight: UnsafeMutablePointer<Float>
    let bedLeft: UnsafeMutablePointer<Float>
    let bedRight: UnsafeMutablePointer<Float>
    let track: StageTrack

    /// What they were made for: the same for any style at that tempo.
    struct Setting: Hashable, Sendable {
        var bpm: Double
        var beats: Double
        var semitones: Int
        /// Higher as it's faster, like a record.
        var turns: Bool
        init(_ recipe: RemixRecipe) { bpm = recipe.bpm; beats = recipe.beats; semitones = recipe.semitones; turns = recipe.style.keepsSong }
    }

    private init(track: StageTrack, count: Int) {
        self.track = track
        self.count = count
        voiceLeft = StageTrack.zeroed(count)
        voiceRight = StageTrack.zeroed(count)
        bedLeft = StageTrack.zeroed(count)
        bedRight = StageTrack.zeroed(count)
    }

    deinit { for buffer in [voiceLeft, voiceRight, bedLeft, bedRight] { free(buffer) } }

    private let measured = OSAllocatedUnfairLock<Float?>(initialState: nil)

    /// How loud its music usually is without its bass: some songs are
    /// nearly all bass.
    var bodyLevel: Float {
        measured.withLock { known in
            if let known { return known }
            var a = RemixFilter(170, q: 0.54), b = RemixFilter(170, q: 1.3)
            let size = 4_410
            var levels: [Float] = [], sum: Float = 0
            for i in 0..<count {
                let x = b.high(a.high((bedLeft[i] + bedRight[i]) * 0.5))
                sum += x * x
                if i % size == size - 1 { levels.append((sum / Float(size)).squareRoot()); sum = 0 }
            }
            let level = RemixAnalyzer.usual(levels, 0.75)
            known = level
            return level
        }
    }

    static func make(_ track: StageTrack, _ song: RemixSong, _ setting: Setting, stopped: @escaping @Sendable () -> Bool = { false }) -> RemixStems? {
        let perBeat = setting.beats * 60 / setting.bpm * StageTrack.sampleRate
        let stems = RemixStems(track: track, count: Int(Double(song.beats.count - 1) * perBeat))
        let failed = OSAllocatedUnfairLock(initialState: false)
        let heads = OSAllocatedUnfairLock(initialState: [(voice: Bool, from: Int, left: [Float], right: [Float])]())
        // Each cut in stretches worked on at once, joined where they overlap.
        let pieces = max(1, min(4, stems.count / (30 * 44_100)))
        DispatchQueue.concurrentPerform(iterations: pieces * 2) { i in
            let piece = i / 2, isVoice = i % 2 == 0
            let from = stems.count / pieces * piece, to = piece == pieces - 1 ? stems.count : stems.count / pieces * (piece + 1)
            guard let head = stems.stretch(song, setting, perBeat, voice: isVoice, from: from, to: to, last: piece == pieces - 1, stopped: stopped) else {
                failed.withLock { $0 = true }
                return
            }
            if from > 0 { heads.withLock { $0.append((isVoice, from, head.0, head.1)) } }
        }
        guard !failed.withLock({ $0 }), !stopped() else { return nil }
        for head in heads.withLock({ $0 }) {
            let l = head.voice ? stems.voiceLeft : stems.bedLeft, r = head.voice ? stems.voiceRight : stems.bedRight
            for i in 0..<min(overlap, stems.count - head.from) {
                l[head.from + i] += head.left[i]
                r[head.from + i] += head.right[i]
            }
        }
        return stems
    }

    private static let overlap = 1_024

    /// Fills `from` to `to`, fading out over the next one's start; its own
    /// start, fading in, is handed back for whoever adds the two.
    private func stretch(_ song: RemixSong, _ setting: Setting, _ perBeat: Double, voice: Bool, from: Int, to: Int, last: Bool, stopped: () -> Bool) -> ([Float], [Float])? {
        var headL = [Float](repeating: 0, count: Self.overlap), headR = headL
        let track = track
        let outL = voice ? voiceLeft : bedLeft, outR = voice ? voiceRight : bedRight
        let end = min(count, to + (last ? 0 : Self.overlap))
        func source(_ sample: Double) -> Double {
            let beat = sample / perBeat
            let i = min(song.beats.count - 2, max(0, Int(beat)))
            return (song.beats[i] + (beat - Double(i)) * (song.beats[i + 1] - song.beats[i])) * StageTrack.sampleRate
        }
        @Sendable func read(_ c: Int, _ l: inout Float, _ r: inout Float) {
            guard c >= 0, c < track.count else { l = 0; r = 0; return }
            l = track.vocalsLeft[c]
            r = track.vocalsRight[c]
            if !voice { l = track.left[c] - l; r = track.right[c] - r }
        }
        func write(_ i: Int, _ l: Float, _ r: Float) {
            // The first samples were written by the one before.
            if from > 0, i < from + Self.overlap {
                let a = Float(i - from) / Float(Self.overlap)
                headL[i - from] = l * a
                headR[i - from] = r * a
            } else {
                let a = i >= to ? 1 - Float(i - to) / Float(Self.overlap) : 1
                outL[i] = l * a
                outR[i] = r * a
            }
        }
        let whole = (source(Double(count)) - source(0)) / Double(count)
        // The same tempo and key: as it is.
        if song.isSteady, abs(whole - 1) < 0.0005, setting.semitones == 0 {
            let first = Int(source(0).rounded())
            var l: Float = 0, r: Float = 0
            for i in from..<end { read(first + i, &l, &r); write(i, l, r) }
            return (headL, headR)
        }
        // Like a record at another speed: read between its samples.
        if setting.turns, song.isSteady, setting.semitones == 0 {
            let start = source(0), reader = RemixReader(speed: whole)
            for i in from..<end {
                if i % 65_536 == 0, stopped() { return nil }
                let (l, r) = reader.read(start + Double(i) * whole, left: voice ? track.vocalsLeft : track.left, right: voice ? track.vocalsRight : track.right,
                                         less: voice ? nil : (track.vocalsLeft, track.vocalsRight), count: track.count)
                write(i, l, r)
            }
            return (headL, headR)
        }

        final class Cursor: @unchecked Sendable { var value = 0 }
        let cursor = Cursor()
        let lead = from == 0 ? 0 : 16_384
        let start = from - lead
        cursor.value = Int(source(Double(start)).rounded())
        let format = AVAudioFormat(standardFormatWithSampleRate: StageTrack.sampleRate, channels: 2)!
        let node = AVAudioSourceNode(format: format) { _, _, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            guard list.count >= 2, let a = list[0].mData?.assumingMemoryBound(to: Float.self), let b = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frames), at = cursor.value
            for i in 0..<n { read(at + i, &a[i], &b[i]) }
            cursor.value = at + n
            return noErr
        }
        let block = 1_024
        let engine = AVAudioEngine()
        let pitch = AVAudioUnitTimePitch()
        pitch.pitch = Float(setting.semitones * 100) + (setting.turns ? 1_200 * Float(log2(whole)) : 0)
        pitch.rate = Float(song.isSteady ? whole : (source(Double(start + block)) - source(Double(start))) / Double(block))
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: AVAudioFrameCount(block))
            try engine.start()
        } catch { return nil }
        defer { engine.stop() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(block)) else { return nil }
        var at = start
        var reading = Double(cursor.value)
        while at < end {
            if stopped() { return nil }
            // The stretcher rounds its speed to 1/512, tens of milliseconds
            // off by the end of a song: rounded here instead, each block
            // making up for the ones before.
            let speed = ((source(Double(at + block)) - reading) / Double(block) * 512).rounded() / 512
            pitch.rate = Float(speed)
            reading += speed * Double(block)
            guard (try? engine.renderOffline(AVAudioFrameCount(block), to: buffer)) == .success, let channels = buffer.floatChannelData else { return nil }
            for i in 0..<Int(buffer.frameLength) where at + i >= from && at + i < end { write(at + i, channels[0][i], channels[1][i]) }
            at += Int(buffer.frameLength)
        }
        return (headL, headR)
    }

}

/// Reads a sound between its samples, as if it turned faster or slower,
/// without any of what that would fold back into it.
struct RemixReader {
    private static let half = 16, steps = 512
    /// For each step from one sample to the next, what 32 of them weigh.
    private let table: [SIMD16<Float>]

    init(speed: Double) {
        // Faster, its top would go past what can be heard: cut before.
        let cut = min(1, 1 / speed) * 0.96
        func bessel(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0
            for k in 1..<30 { term *= (x / 2 / Double(k)) * (x / 2 / Double(k)); sum += term }
            return sum
        }
        let beta = 8.5, whole = bessel(beta), half = Self.half
        var table = [SIMD16<Float>](repeating: .zero, count: (Self.steps + 1) * 2)
        for s in 0...Self.steps {
            let f = Double(s) / Double(Self.steps)
            var weights = (0..<(half * 2)).map { k -> Double in
                let x = Double(k - half + 1) - f
                let edge = x / Double(half)
                guard abs(edge) < 1 else { return 0 }
                let wave = x == 0 ? cut : sin(.pi * x * cut) / (.pi * x)
                return wave * bessel(beta * (1 - edge * edge).squareRoot()) / whole
            }
            let sum = weights.reduce(0, +)
            weights = weights.map { $0 / sum }
            for k in 0..<16 { table[s * 2][k] = Float(weights[k]); table[s * 2 + 1][k] = Float(weights[k + 16]) }
        }
        self.table = table
    }

    @inline(__always) func read(_ x: Double, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
                                less: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)?, count: Int) -> (Float, Float) {
        let k = Int(x.rounded(.down)), f = (x - Double(k)) * Double(Self.steps)
        let first = k - Self.half + 1
        guard first >= 0, first + 32 <= count else { return (0, 0) }
        let s = Int(f), t = Float(f - Double(s))
        let a = table[s * 2] + (table[s * 2 + 2] - table[s * 2]) * t, b = table[s * 2 + 1] + (table[s * 2 + 3] - table[s * 2 + 1]) * t
        @inline(__always) func sum(_ p: UnsafeMutablePointer<Float>) -> Float {
            let raw = UnsafeRawPointer(p + first)
            return (raw.loadUnaligned(as: SIMD16<Float>.self) * a).sum() + (raw.loadUnaligned(fromByteOffset: 64, as: SIMD16<Float>.self) * b).sum()
        }
        guard let less else { return (sum(left), sum(right)) }
        return (sum(left) - sum(less.0), sum(right) - sum(less.1))
    }
}

/// The singer, heard on the remix's beats: where they're quiet, and how
/// loud they are where they aren't.
struct RemixSinger: Sendable {
    private let levels: [Float]
    private let beats: [TimeInterval]
    private let usual: Float
    private static let hop = 1_024

    init(_ track: StageTrack, _ song: RemixSong) {
        beats = song.beats
        usual = song.voiceLevel
        var out = [Float](repeating: 0, count: track.count / Self.hop)
        for i in out.indices {
            var a: Float = 0, b: Float = 0
            vDSP_rmsqv(track.vocalsLeft + i * Self.hop, 1, &a, vDSP_Length(Self.hop))
            vDSP_rmsqv(track.vocalsRight + i * Self.hop, 1, &b, vDSP_Length(Self.hop))
            out[i] = max(a, b)
        }
        levels = out
    }

    private func index(_ beat: Double) -> Int {
        let i = min(beats.count - 2, max(0, Int(beat)))
        return Int((beats[i] + (beat - Double(i)) * (beats[i + 1] - beats[i])) * StageTrack.sampleRate) / Self.hop
    }

    /// Between words at this beat of the song.
    func isQuiet(_ beat: Double) -> Bool {
        let k = index(beat)
        return k < 0 || k >= levels.count || levels[k] < max(usual * 0.10, 0.004)
    }

    /// What brings the singing between two beats to where it's heard well.
    func ride(from: Double, to: Double) -> Float {
        let a = max(0, index(from)), b = min(levels.count, index(to))
        guard b > a else { return 1 }
        let sung = levels[a..<b].filter { $0 > usual * 0.2 }.sorted()
        guard sung.count > 8 else { return 1 }
        return min(1.9, max(0.75, powf(usual / sung[sung.count * 6 / 10], 0.85)))
    }
}

// MARK: - Mixing

/// Plays the score into a stretch of the remix. Each stretch stands alone
/// (it starts a little early, for what's still ringing), so they're made
/// several at a time, the one being heard first.
enum RemixMixer {
    /// More than the kick's and the limiter's own time ahead.
    private static let lookahead = 400

    /// How loud each part is on its own, for checks.
    struct Buses { var drums: [Float] = [], bass: [Float] = [], synths: [Float] = [], voice: [Float] = [], bed: [Float] = [], rooms: [Float] = [] }

    static func render(_ score: RemixScore, _ stems: RemixStems, voiceLevel: Float, musicLevel: Float, from: Int, to: Int,
                       intoLeft outL: UnsafeMutablePointer<Float>, right outR: UnsafeMutablePointer<Float>, buses: ((Buses) -> Void)? = nil) {
        if let colour = score.colour {
            whole(score, stems, colour, level: (voiceLevel * voiceLevel * 0.6 + musicLevel * musicLevel).squareRoot(), from: from, to: to, intoLeft: outL, right: outR, buses: buses)
            return
        }
        let early = min(from, Int(score.beat * 8))
        // And a little late: the end gets ready for what comes just after.
        let end = min(score.length, to + lookahead)
        let origin = from - early, n = end - origin
        guard to > from else { return }
        final class Bus {
            let l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>
            init(_ n: Int) { l = StageTrack.zeroed(n); r = StageTrack.zeroed(n) }
            deinit { free(l); free(r) }
        }
        let drums = Bus(n), effects = Bus(n), bass = Bus(n), synths = Bus(n), leads = Bus(n), voice = Bus(n), chops = Bus(n), bed = Bus(n), room = Bus(n), echo = Bus(n)

        // Drums.
        for hit in score.hits {
            let sample = hit.drum.sample
            if hit.at >= end { break }
            guard hit.at + sample.count > origin else { continue }
            let bus: Bus, send: Float
            switch hit.drum {
            case .crash, .reverseCrash, .impact: bus = effects; send = 0.10
            case .snare, .crackSnare, .clap, .snap: bus = drums; send = 0.09
            case .gatedSnare: bus = drums; send = 0.16
            case .tomHigh, .tomMiddle, .tomLow, .rim, .conga, .congaLow, .clave: bus = drums; send = 0.12
            default: bus = drums; send = 0
            }
            let gl = hit.gain * min(1, 1 - hit.pan), gr = hit.gain * min(1, 1 + hit.pan)
            let first = max(0, origin - hit.at), last = min(sample.count, end - hit.at)
            guard last > first else { continue }
            let offset = hit.at - origin
            sample.left.withUnsafeBufferPointer { a in
                sample.right.withUnsafeBufferPointer { b in
                    for i in first..<last {
                        let l = a[i] * gl, r = b[i] * gr
                        bus.l[offset + i] += l
                        bus.r[offset + i] += r
                        if send > 0 { room.l[offset + i] += l * send; room.r[offset + i] += r * send }
                    }
                }
            }
        }
        // Instruments.
        let beat = Int(score.beat)
        for note in score.notes {
            if note.at >= end { break }
            guard note.at + note.length + RemixInstruments.tail(note.voice) + 22_000 > origin else { continue }
            let bus = note.voice.isBass ? bass : note.leads ? leads : synths
            RemixInstruments.play(note.voice, midi: note.midi, start: note.at, length: note.length, velocity: note.velocity, bright: note.bright, beat: beat,
                                  on: RemixCanvas(left: bus.l, right: bus.r, origin: origin, count: n))
        }
        // The song.
        for clip in score.clips {
            if clip.at >= end { break }
            guard clip.at + clip.count > origin else { continue }
            let first = max(0, origin - clip.at), last = min(clip.count, end - clip.at)
            let gl = clip.gain * min(1, 1 - clip.pan), gr = clip.gain * min(1, 1 + clip.pan)
            let offset = clip.at - origin
            @inline(__always) func fade(_ i: Int) -> Float {
                var e: Float = 1
                if i < clip.fadeIn { e = Float(i) / Float(clip.fadeIn) }
                if i >= clip.count - clip.fadeOut { e *= Float(clip.count - i) / Float(clip.fadeOut) }
                return e
            }
            switch clip.source {
            case .chop:
                let track = stems.track
                for i in first..<last {
                    let x = clip.from + Double(i) * clip.rate
                    let k = Int(x), f = Float(x - Double(k))
                    guard k >= 0, k + 1 < track.count else { continue }
                    let e = fade(i)
                    chops.l[offset + i] += e * gl * (track.vocalsLeft[k] + f * (track.vocalsLeft[k + 1] - track.vocalsLeft[k]))
                    chops.r[offset + i] += e * gr * (track.vocalsRight[k] + f * (track.vocalsRight[k + 1] - track.vocalsRight[k]))
                }
            case .voice, .bed:
                let bus = clip.source == .voice ? voice : bed
                let a = clip.source == .voice ? stems.voiceLeft : stems.bedLeft, b = clip.source == .voice ? stems.voiceRight : stems.bedRight
                let start = Int(clip.from.rounded())
                for i in first..<last {
                    let k = start + i
                    guard k >= 0, k < stems.count else { continue }
                    let e = fade(i)
                    bus.l[offset + i] += e * gl * a[k]
                    bus.r[offset + i] += e * gr * b[k]
                }
            }
        }
        // Noise that climbs or falls.
        for sweep in score.sweeps where sweep.at < end && sweep.at + sweep.count > origin {
            var random = RemixRandom(sweep.at)
            var a = RemixFilter(500, q: 1.1), b = a
            for i in 0..<min(sweep.count, end - sweep.at) {
                let x = Float(i) / Float(sweep.count)
                let l = random.noise(), r = random.noise()
                if i % 64 == 0 {
                    let c = sweep.rises ? 350 * powf(26, x) : 7_000 * powf(0.05, x)
                    a.set(c, q: 1.1); b.set(c * 1.04, q: 1.1)
                }
                let yl = a.band(l), yr = b.band(r)
                let k = sweep.at + i - origin
                guard k >= 0 else { continue }
                let e = sweep.gain * (sweep.rises ? x * x : (1 - x) * (1 - x))
                effects.l[k] += yl * e
                effects.r[k] += yr * e
                room.l[k] += yl * e * 0.2
                room.r[k] += yr * e * 0.2
            }
        }

        // Room for the kick.
        var ducks = [Float](repeating: 0, count: n)
        let recover = Float(score.duckLength) * Float(score.beat)
        for (i, kick) in score.kicks.enumerated() {
            // One just after the end already pushes what's before it down.
            if kick - 130 >= end { break }
            let next = i + 1 < score.kicks.count ? score.kicks[i + 1] : Int.max
            let last = min(kick + Int(recover), next, end)
            guard last > origin else { continue }
            // Down just ahead of it.
            for k in max(origin, kick - 130)..<max(origin, min(kick, end)) { ducks[k - origin] = max(ducks[k - origin], Float(k - kick + 130) / 130) }
            for k in max(origin, kick)..<max(max(origin, kick), last) {
                let x = Float(k - kick) / recover
                ducks[k - origin] = 1 - x * x * (3 - 2 * x)
            }
        }
        var gaps = [Float](repeating: 1, count: n)
        for gap in score.gaps where gap.lowerBound < end && gap.upperBound > origin {
            for k in max(origin, gap.lowerBound)..<min(end, gap.upperBound) {
                gaps[k - origin] = max(0, 1 - Float(k - gap.lowerBound) / 700, 1 - Float(gap.upperBound - k) / 100)
            }
        }

        if score.phaser > 0 { phase(bed.l, bed.r, n, origin: origin, period: score.beat * 16, depth: score.phaser) }

        // Through each part's filters and levels, to the mix.
        let mixL = StageTrack.zeroed(n), mixR = StageTrack.zeroed(n)
        defer { free(mixL); free(mixR) }
        // Side by side in memory: two for each side, or one.
        let filters = UnsafeMutablePointer<RemixFilter>.allocate(capacity: 30)
        filters.initialize(repeating: RemixFilter(), count: 30)
        defer { filters.deallocate() }
        let voiceHigh = filters, bedHigh = filters + 4, bedLow = filters + 8, synthLow = filters + 12, drumsHigh = filters + 16, bassHigh = filters + 18, air = filters + 20, mud = filters + 22
        for c in 0..<2 { bassHigh[c].set(32, q: 0.7); air[c].set(7_500, q: 0.6); mud[c].set(320, q: 0.9) }
        // Where words are understood: the voice listened to there, and the
        // chords, tunes and song's own music, which step back from it.
        let words = filters + 24, wordsWidth: Float = 0.36
        for c in 0..<6 { words[c].set(1_050, q: wordsWidth) }
        let presence = score.presence
        func along(_ low: Float, _ middle: Float, _ high: Float) -> Float { presence < 0.5 ? low + (middle - low) * presence * 2 : middle + (high - middle) * (presence * 2 - 1) }
        let voiceTrim = powf(10, along(-10, 1.8, 6) / 20)
        // How far over them it stays, and how far back they go for it.
        let lead = powf(10, along(-6, 7, 13) / 20), furthest = powf(10, along(0, -11, -17) / 20)
        var said: Float = 0, sung: Float = 0, played: Float = 0, aside: Float = 1, phrase: Float = 0.1
        let voiceGain = 0.17 / max(voiceLevel, 0.01), bedGain = score.leadsSong ? min(0.125 / max(stems.bodyLevel, 0.004), 0.9 / max(musicLevel, 0.01)) : 0.20 / max(musicLevel, 0.01)
        let trim = score.trim
        var sceneIndex = max(0, (score.scenes.lastIndex { $0.at <= origin }) ?? 0)
        func target(_ k: Int) -> RemixLevels {
            guard !score.scenes.isEmpty else { return RemixLevels() }
            while sceneIndex + 1 < score.scenes.count, score.scenes[sceneIndex + 1].at <= k { sceneIndex += 1 }
            let s = score.scenes[sceneIndex]
            return s.start.to(s.end, min(1, max(0, Float(k - s.at) / Float(s.count))))
        }
        var level = target(origin)
        var envelope: Float = 0, hold: Float = 0
        var probe = Buses()
        if buses != nil { probe = Buses(drums: .init(repeating: 0, count: n), bass: .init(repeating: 0, count: n), synths: .init(repeating: 0, count: n), voice: .init(repeating: 0, count: n), bed: .init(repeating: 0, count: n), rooms: .init(repeating: 0, count: n)) }
        var i = 0
        while i < n {
            let stop = min(n, i + 64)
            level = level.to(target(origin + i), 0.3)
            for c in 0..<2 {
                voiceHigh[c].set(level.voiceHigh, q: 0.54); voiceHigh[c + 2].set(level.voiceHigh, q: 1.3)
                bedHigh[c].set(level.bedHigh, q: 0.54); bedHigh[c + 2].set(level.bedHigh, q: 1.3)
                bedLow[c].set(level.bedLow, q: 0.54); bedLow[c + 2].set(level.bedLow, q: level.bedRing)
                synthLow[c].set(level.synthLow, q: 0.54); synthLow[c + 2].set(level.synthLow, q: 1.3)
                drumsHigh[c].set(level.drumsHigh, q: 0.7)
            }
            while i < stop {
                let duck = 1 - level.duck * ducks[i], gap = gaps[i]
                // Drums.
                let dl = drumsHigh[0].high(drums.l[i]) * level.drums * trim.drums * gap, dr = drumsHigh[1].high(drums.r[i]) * level.drums * trim.drums * gap
                // Bass, then chords and tunes.
                let bl = bassHigh[0].high(bass.l[i]) * level.bass * trim.bass * duck * gap, br = bassHigh[1].high(bass.r[i]) * level.bass * trim.bass * duck * gap
                var sl = (synths.l[i] * trim.synths + leads.l[i] * trim.leads) * level.synth, sr = (synths.r[i] * trim.synths + leads.r[i] * trim.leads) * level.synth
                sl = synthLow[2].low(synthLow[0].low(sl)) * gap
                sr = synthLow[3].low(synthLow[1].low(sr)) * gap
                // The voice: evened out, a little brighter, its bleed held down.
                var vl = voiceHigh[2].high(voiceHigh[0].high(voice.l[i])) * voiceGain, vr = voiceHigh[3].high(voiceHigh[1].high(voice.r[i])) * voiceGain
                let peak = max(abs(vl), abs(vr))
                envelope += (peak - envelope) * (peak > envelope ? 0.008 : 0.00022)
                hold += (peak - hold) * (peak > hold ? 0.02 : 0.00008)
                var g: Float = 1
                if envelope > 0.20 { g = powf(envelope / 0.20, -0.62) }
                if hold < 0.018 { g *= max(0, (hold - 0.004) / 0.014) }
                // Words said softly come forward, a phrase at a time.
                if hold > 0.03 { phrase += (envelope - phrase) * (envelope > phrase ? 0.0006 : 0.00003) }
                g *= min(1.8, max(1, powf(0.15 / max(phrase, 0.02), 0.55)))
                g *= 1.62 * level.voice * voiceTrim
                vl *= g; vr *= g
                vl += 0.30 * air[0].high(vl) - 0.22 * mud[0].band(vl)
                vr += 0.30 * air[1].high(vr) - 0.22 * mud[1].band(vr)
                let cl = chops.l[i] * voiceGain * 0.9, cr = chops.r[i] * voiceGain * 0.9
                // The song's own music.
                var ol = bedLow[2].low(bedLow[0].low(bedHigh[2].high(bedHigh[0].high(bed.l[i])))) * bedGain * level.bed * duck * gap
                var or = bedLow[3].low(bedLow[1].low(bedHigh[3].high(bedHigh[1].high(bed.r[i])))) * bedGain * level.bed * duck * gap
                // Room for the words, only while there are some.
                let word = words[0].band(vl + vr) / wordsWidth * 0.5
                let tl = words[2].band(sl * duck) / wordsWidth, tr = words[3].band(sr * duck) / wordsWidth
                let ml = words[4].band(ol) / wordsWidth, mr = words[5].band(or) / wordsWidth
                let tune = (tl + ml + tr + mr) * 0.5
                said += (word * word - said) * 0.0015
                sung += (said - sung) * (said > sung ? 0.01 : 0.0002)
                played += (tune * tune - played) * 0.0008
                let heard = min(1, max(0, (sung.squareRoot() - 0.010) / 0.025))
                let wanted = 1 - heard * (1 - min(1, max(furthest, (sung / max(played, 1e-9)).squareRoot() / lead)))
                aside += (wanted - aside) * (wanted < aside ? 0.003 : 0.00015)
                let back = 1 - aside
                if duck > 0.02 { sl -= back * tl / duck; sr -= back * tr / duck }
                ol -= back * ml; or -= back * mr
                let voiceDuck = 1 - 0.12 * level.duck * ducks[i]
                room.l[i] += sl * level.synthRoom * 0.55 + vl * level.voiceRoom + cl * 0.26
                room.r[i] += sr * level.synthRoom * 0.55 + vr * level.voiceRoom + cr * 0.26
                echo.l[i] = vl * level.voiceEcho + cl * 0.30 + leads.l[i] * trim.leads * 0.20 * gap
                echo.r[i] = vr * level.voiceEcho + cr * 0.30 + leads.r[i] * trim.leads * 0.20 * gap
                mixL[i] = dl + bl + sl * duck + vl * voiceDuck + cl * voiceDuck + ol + effects.l[i]
                mixR[i] = dr + br + sr * duck + vr * voiceDuck + cr * voiceDuck + or + effects.r[i]
                if buses != nil { probe.drums[i] = dl; probe.bass[i] = bl; probe.synths[i] = sl * duck; probe.voice[i] = vl + cl; probe.bed[i] = ol }
                i += 1
            }
        }
        // Echoes from side to side, into the room as well.
        let delay = max(1, Int(score.echo * score.beat))
        do {
            var a = [Float](repeating: 0, count: delay), b = a
            var at = 0
            var dl = RemixFilter(3_600), dr = dl, hl = RemixFilter(420), hr = hl
            for i in 0..<n {
                let l = a[at], r = b[at]
                let mono = (echo.l[i] + echo.r[i]) * 0.5
                a[at] = hl.high(dl.low(mono * 1.2 + r * 0.42))
                b[at] = hr.high(dr.low(l * 0.9))
                at = at + 1 == delay ? 0 : at + 1
                let duck = 1 - 0.6 * level.duck * ducks[i]
                mixL[i] += l * duck; mixR[i] += r * duck
                room.l[i] += l * 0.15; room.r[i] += r * 0.15
            }
        }
        do {
            var hl = RemixFilter(260), hr = hl
            for i in 0..<n { room.l[i] = hl.high(room.l[i]); room.r[i] = hr.high(room.r[i]) }
            let wet = Bus(n)
            RemixReverb.process(seconds: score.roomSeconds, room.l, room.r, wet.l, wet.r, n)
            for i in 0..<n {
                let duck = 1 - 0.75 * level.duck * ducks[i]
                mixL[i] += wet.l[i] * duck * 1.9
                mixR[i] += wet.r[i] * duck * 1.9
                if buses != nil { probe.rooms[i] = wet.l[i] * duck * 1.9 }
            }
        }
        if score.dust > 0 { dust(mixL, mixR, n, origin: origin) }
        master(mixL, mixR, n, loudness: score.loudness * powf(10, along(0, 0, -2.6) / 20))
        (outL).update(from: mixL + early, count: to - from)
        (outR).update(from: mixR + early, count: to - from)
        if let buses {
            func cut(_ v: [Float]) -> [Float] { Array(v[early..<(early + to - from)]) }
            buses(Buses(drums: cut(probe.drums), bass: cut(probe.bass), synths: cut(probe.synths), voice: cut(probe.voice), bed: cut(probe.bed), rooms: cut(probe.rooms)))
        }
    }

    /// The song itself: its own mix, its room and its colour, no more.
    private static func whole(_ score: RemixScore, _ stems: RemixStems, _ colour: RemixScore.Colour, level: Float, from: Int, to: Int,
                              intoLeft outL: UnsafeMutablePointer<Float>, right outR: UnsafeMutablePointer<Float>, buses: ((Buses) -> Void)?) {
        // Early enough for all that's still ringing.
        let early = min(from, Int(score.roomSeconds * 1.3 * 44_100))
        let end = min(score.length, to + lookahead)
        let origin = from - early, n = end - origin
        guard to > from else { return }
        let all = (0..<6).map { _ in StageTrack.zeroed(n) }
        defer { all.forEach { free($0) } }
        let l = all[0], r = all[1], inL = all[2], inR = all[3], wetL = all[4], wetR = all[5]
        let presence = score.presence
        // In the middle, as it was mixed; then one or the other steps back.
        let voice = powf(10, (presence < 0.5 ? (presence * 2 - 1) * 14 : (presence * 2 - 1) * 5) / 20)
        let music = powf(10, (presence < 0.5 ? 0 : (1 - presence * 2) * 5) / 20)
        // Brought to about the same place, whatever the song.
        let gain = min(2, max(0.6, 0.29 / max(level, 0.01)))
        var probe = Buses()
        if buses != nil { probe = Buses(drums: .init(repeating: 0, count: n), bass: .init(repeating: 0, count: n), synths: .init(repeating: 0, count: n), voice: .init(repeating: 0, count: n), bed: .init(repeating: 0, count: n), rooms: .init(repeating: 0, count: n)) }
        for clip in score.clips {
            if clip.at >= end { break }
            guard clip.at + clip.count > origin else { continue }
            let isVoice = clip.source == .voice
            let a = isVoice ? stems.voiceLeft : stems.bedLeft, b = isVoice ? stems.voiceRight : stems.bedRight
            let start = Int(clip.from.rounded()), g = gain * (isVoice ? voice : music)
            for i in max(0, origin - clip.at)..<min(clip.count, end - clip.at) {
                let k = start + i
                guard k >= 0, k < stems.count else { continue }
                var e = g
                if i < clip.fadeIn { e *= Float(i) / Float(clip.fadeIn) }
                if i >= clip.count - clip.fadeOut { e *= Float(clip.count - i) / Float(clip.fadeOut) }
                l[clip.at + i - origin] += a[k] * e
                r[clip.at + i - origin] += b[k] * e
                if buses != nil { if isVoice { probe.voice[clip.at + i - origin] += a[k] * e } else { probe.bed[clip.at + i - origin] += a[k] * e } }
            }
        }
        var low = (RemixFilter(105, q: 0.6), RemixFilter(105, q: 0.6)), top = (RemixFilter(6_500, q: 0.55), RemixFilter(6_500, q: 0.55)), air = (RemixFilter(9_500, q: 0.6), RemixFilter(9_500, q: 0.6))
        var from200 = (RemixFilter(230), RemixFilter(230)), to6000 = (RemixFilter(5_800, q: 0.6), RemixFilter(5_800, q: 0.6))
        for i in 0..<n {
            var x = l[i], y = r[i]
            inL[i] = to6000.0.low(from200.0.high(x)); inR[i] = to6000.1.low(from200.1.high(y))
            x += colour.bass * low.0.low(x) - colour.top * top.0.high(x) + colour.air * air.0.high(x)
            y += colour.bass * low.1.low(y) - colour.top * top.1.high(y) + colour.air * air.1.high(y)
            l[i] = x; r[i] = y
        }
        if colour.room > 0.001 {
            RemixReverb.process(seconds: score.roomSeconds, damping: colour.damping, inL, inR, wetL, wetR, n)
            // Further away as its room grows.
            let dry = 1 - 0.22 * colour.room, wet = colour.room * 0.5
            for i in 0..<n {
                l[i] = l[i] * dry + wetL[i] * wet
                r[i] = r[i] * dry + wetR[i] * wet
                if buses != nil { probe.rooms[i] = wetL[i] * wet }
            }
        }
        master(l, r, n, loudness: score.loudness)
        outL.update(from: l + early, count: to - from)
        outR.update(from: r + early, count: to - from)
        if let buses {
            func cut(_ v: [Float]) -> [Float] { Array(v[early..<(early + to - from)]) }
            buses(Buses(drums: cut(probe.drums), bass: cut(probe.bass), synths: cut(probe.synths), voice: cut(probe.voice), bed: cut(probe.bed), rooms: cut(probe.rooms)))
        }
    }

    /// Notches sweeping up and down, slowly.
    private static func phase(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, origin: Int, period: Double, depth: Float) {
        for (side, x) in [l, r].enumerated() {
            var held = SIMD4<Float>.zero, c: Float = 0
            for i in 0..<n {
                if i % 32 == 0 {
                    let turn = Double(origin + i) / period * 2 * .pi + (side == 0 ? 0 : 0.5)
                    let t = tanf(.pi * 320 * powf(9, 0.5 + 0.5 * Float(sin(turn))) / 44_100)
                    c = (t - 1) / (t + 1)
                }
                var y = x[i]
                for s in 0..<4 {
                    let out = c * y + held[s]
                    held[s] = y - c * out
                    y = out
                }
                x[i] = (x[i] + depth * y) / (1 + depth * 0.5)
            }
        }
    }

    /// Off an old tape: unsteady, dull, crackling.
    private static func dust(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, origin: Int) {
        let size = 1_024
        var a = [Float](repeating: 0, count: size), b = a
        var fl = RemixFilter(9_500, q: 0.6), fr = fl
        var crackle: [Int: Float] = [:]
        for block in (origin / 11_025)...((origin + n) / 11_025) {
            var random = RemixRandom(block &* 17 &+ 3)
            for _ in 0..<(1 + random.below(3)) { crackle[block * 11_025 + random.below(11_025)] = random.noise() * (random.chance(0.12) ? 0.05 : 0.016) }
        }
        var hiss = RemixRandom(origin + 5)
        var pop: Float = 0
        for i in 0..<n {
            let t = Double(origin + i) / 44_100
            a[i % size] = l[i]; b[i % size] = r[i]
            let wow = 260 + 105 * sin(2 * .pi * 0.55 * t) + 11 * sin(2 * .pi * 5.3 * t)
            let x = Double(i) - wow
            if x >= 1 {
                let k = Int(x), f = Float(x - Double(k))
                l[i] = a[k % size] * (1 - f) + a[(k + 1) % size] * f
                r[i] = b[k % size] * (1 - f) + b[(k + 1) % size] * f
            }
            if let c = crackle[origin + i] { pop = c }
            let noise = pop + hiss.noise() * 0.0022
            pop *= 0.72
            l[i] = fl.low(l[i]) + noise
            r[i] = fr.low(r[i]) + noise
        }
    }

    /// Glued, loud, and never past full scale.
    private static func master(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int, loudness: Float) {
        let gain: Float = 0.94 * loudness, ceiling: Float = 0.92
        let ahead = 192
        var hl = RemixFilter(26), hr = hl
        // How much each sample is over, the most of the next few.
        var need = [Float](repeating: 1, count: n + ahead)
        for i in 0..<n {
            // Peaks rounded before they're held down.
            func shape(_ x: Float) -> Float { let a = abs(x); return a < 0.7 ? x : (x < 0 ? -1 : 1) * (0.7 + 0.9 * tanhf((a - 0.7) / 0.9)) }
            l[i] = shape(hl.high(l[i]) * gain)
            r[i] = shape(hr.high(r[i]) * gain)
            let peak = max(abs(l[i]), abs(r[i]))
            need[i] = peak > ceiling ? ceiling / peak : 1
        }
        var least = [Float](repeating: 1, count: n)
        // Lowest over the window ahead: a queue of candidates.
        var queue = [Int](), head = 0
        for i in 0..<(n + ahead) {
            while queue.count > head, need[queue[queue.count - 1]] >= need[i] { queue.removeLast() }
            queue.append(i)
            let k = i - ahead
            guard k >= 0, k < n else { continue }
            while queue[head] < k { head += 1 }
            least[k] = need[queue[head]]
        }
        var g: Float = 1
        for i in 0..<n {
            // There in time, slowly back.
            g += (least[i] - g) * (least[i] < g ? 0.035 : 0.00035)
            l[i] = max(-0.985, min(0.985, l[i] * g))
            r[i] = max(-0.985, min(0.985, r[i] * g))
        }
    }
}
