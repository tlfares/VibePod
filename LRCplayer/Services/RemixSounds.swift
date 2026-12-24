import Accelerate
import Foundation
import os

// MARK: - Basics

/// Random numbers that come out the same every time: a remix heard twice is
/// the same remix.
struct RemixRandom {
    private var state: UInt64

    init(_ seed: Int) { state = UInt64(bitPattern: Int64(seed)) &* 0x9E37_79B9_7F4A_7C15 ^ 0xD1B5_4A32_D192_ED03 }

    mutating func bits() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }

    /// 0 to 1.
    mutating func unit() -> Float { Float(bits() >> 40) / Float(1 << 24) }
    /// -1 to 1.
    mutating func noise() -> Float { unit() * 2 - 1 }
    mutating func below(_ n: Int) -> Int { n > 0 ? Int(bits() >> 33) % n : 0 }
    mutating func pick<T>(_ list: [T]) -> T { list[below(list.count)] }
    mutating func chance(_ p: Float) -> Bool { unit() < p }
}

/// A state-variable filter (trapezoidal): stable while it's swept.
struct RemixFilter {
    private var a: Float = 0
    private var b: Float = 0
    private var g: Float = 0.1
    private var k: Float = 1.4
    private var h: Float = 0.5

    init(_ cutoff: Float = 1_000, q: Float = 0.7) { set(cutoff, q: q) }

    mutating func set(_ cutoff: Float, q: Float = 0.7) {
        g = tanf(.pi * min(max(cutoff, 10), 20_000) / 44_100)
        k = 1 / q
        h = 1 / (1 + g * (g + k))
    }

    @inline(__always) mutating func step(_ x: Float) -> (low: Float, band: Float, high: Float) {
        let v3 = x - b
        let v1 = h * (a + g * v3)
        let v2 = b + g * v1
        a = 2 * v1 - a
        b = 2 * v2 - b
        return (v2, v1, x - k * v1 - v2)
    }

    @inline(__always) mutating func low(_ x: Float) -> Float { step(x).low }
    @inline(__always) mutating func high(_ x: Float) -> Float { step(x).high }
    @inline(__always) mutating func band(_ x: Float) -> Float { step(x).band }
}

/// One period of a wave, clean at every pitch.
enum RemixWaves {
    static let size = 2_048
    /// Ten octaves of saws, fewer overtones each time.
    static let saws: [Float] = {
        var all: [Float] = []
        for octave in 0..<10 {
            let harmonics = max(1, 700 >> octave)
            var wave = [Float](repeating: 0, count: size + 1)
            for h in 1...harmonics {
                // Eased off at the top, no ringing.
                let ease = cosf(.pi / 2 * Float(h) / Float(harmonics + 1))
                let gain = 2 / (.pi * Float(h)) * ease * (h % 2 == 0 ? -1 : 1)
                for i in 0...size { wave[i] += gain * sinf(2 * .pi * Float((h * i) % size) / Float(size)) }
            }
            all += wave
        }
        return all
    }()

    static let sine: [Float] = (0...size).map { sinf(2 * .pi * Float($0) / Float(size)) }

    /// The table for a pitch: 700 overtones fit under 20 kHz at 28 Hz.
    @inline(__always) static func table(_ frequency: Float) -> Int {
        min(9, max(0, Int(log2f(max(frequency, 28.6) / 28.6).rounded(.up)))) * (size + 1)
    }

    @inline(__always) static func read(_ p: UnsafePointer<Float>, _ phase: Float) -> Float {
        let x = phase * Float(size)
        let i = Int(x)
        let f = x - Float(i)
        return p[i] + (p[i + 1] - p[i]) * f
    }
}

/// A stereo sound held in memory.
final class RemixSample: @unchecked Sendable {
    let left: [Float]
    let right: [Float]
    var count: Int { left.count }

    init(_ left: [Float], _ right: [Float]) {
        self.left = left
        self.right = right
    }

    /// Made at its loudest, its end eased to silence.
    convenience init(seconds: Float, peak: Float = 1, _ make: (_ t: Float, _ i: Int) -> (Float, Float)) {
        let n = Int(seconds * 44_100)
        var l = [Float](repeating: 0, count: n), r = l
        for i in 0..<n { (l[i], r[i]) = make(Float(i) / 44_100, i) }
        let top = max(l.map(abs).max() ?? 1, r.map(abs).max() ?? 1, 1e-6)
        let ease = min(n, 600)
        for i in 0..<n {
            let end = i > n - ease ? Float(n - i) / Float(ease) : 1
            let begin = min(1, Float(i + 1) / 14)
            l[i] *= peak / top * end * begin
            r[i] *= peak / top * end * begin
        }
        self.init(l, r)
    }
}

@inline(__always) private func soft(_ x: Float) -> Float { tanhf(x) }

// MARK: - Drums

/// Every drum, made from sines and noise.
enum RemixDrum: Int, CaseIterable, Sendable {
    case kick, punchKick, softKick, hardKick, phonkKick, dustyKick
    case snare, crackSnare, gatedSnare, dustySnare, clap, snap, rim
    case hat, openHat, dustyHat, shaker, ride, crash, reverseCrash
    case tomHigh, tomMiddle, tomLow, conga, congaLow, clave, impact, tick

    private static let store: [RemixSample] = {
        let out = OSAllocatedUnfairLock(initialState: [Int: RemixSample]())
        DispatchQueue.concurrentPerform(iterations: allCases.count) { i in
            let made = allCases[i].make()
            out.withLock { $0[i] = made }
        }
        let made = out.withLock { $0 }
        return allCases.map { made[$0.rawValue]! }
    }()

    var sample: RemixSample { Self.store[rawValue] }

    /// Has the rest of the mix make room for it.
    var isKick: Bool { rawValue <= RemixDrum.dustyKick.rawValue }

    private func make() -> RemixSample {
        var random = RemixRandom(rawValue + 7)
        switch self {
        case .kick: return Self.kick(low: 49, high: 210, sweep: 0.030, hold: 0.05, decay: 0.13, click: 0.42, drive: 1.9, seconds: 0.42)
        case .punchKick: return Self.kick(low: 56, high: 260, sweep: 0.020, hold: 0.03, decay: 0.085, click: 0.6, drive: 2.3, seconds: 0.28)
        case .softKick: return Self.kick(low: 47, high: 130, sweep: 0.034, hold: 0.04, decay: 0.12, click: 0.14, drive: 1.3, seconds: 0.4)
        case .hardKick: return Self.kick(low: 50, high: 330, sweep: 0.042, hold: 0.16, decay: 0.07, click: 0.8, drive: 9, seconds: 0.36)
        case .phonkKick: return Self.kick(low: 45, high: 240, sweep: 0.036, hold: 0.09, decay: 0.12, click: 0.6, drive: 4.5, seconds: 0.42)
        case .dustyKick:
            let clean = Self.kick(low: 54, high: 150, sweep: 0.026, hold: 0.03, decay: 0.085, click: 0.25, drive: 1.8, seconds: 0.3)
            var low = RemixFilter(3_200)
            return RemixSample(seconds: 0.3) { _, i in let x = low.low(clean.left[i]); return (x, x) }

        case .snare:
            return Self.snare(tone: 190, toneDecay: 0.075, noiseDecay: 0.11, bright: 5_200, body: 0.75, seconds: 0.4, &random)
        case .crackSnare:
            return Self.snare(tone: 225, toneDecay: 0.055, noiseDecay: 0.085, bright: 6_800, body: 0.95, seconds: 0.3, &random)
        case .gatedSnare:
            // The eighties: a big room, shut at once.
            var a = RemixFilter(700, q: 0.6), b = RemixFilter(700, q: 0.6), c = RemixFilter(7_500), d = RemixFilter(7_500)
            return RemixSample(seconds: 0.34) { t, _ in
                let tone = sinf(2 * .pi * (178 * t - 0.6 * expf(-t / 0.02))) * expf(-t / 0.09)
                let gate = t < 0.2 ? 1 - 0.55 * t / 0.2 : expf(-(t - 0.2) / 0.012) * 0.45
                let l = c.low(a.high(random.noise())), r = d.low(b.high(random.noise()))
                return (soft(1.4 * (0.9 * tone + 0.62 * gate * l)), soft(1.4 * (0.9 * tone + 0.62 * gate * r)))
            }
        case .dustySnare:
            let clean = Self.snare(tone: 205, toneDecay: 0.06, noiseDecay: 0.075, bright: 3_600, body: 0.8, seconds: 0.26, &random)
            var low = RemixFilter(5_200), other = RemixFilter(5_200)
            return RemixSample(seconds: 0.26) { _, i in (low.low(clean.left[i]), other.low(clean.right[i])) }

        case .clap:
            var a = RemixFilter(1_250, q: 1.1), b = RemixFilter(1_350, q: 1.1), c = RemixFilter(620), d = RemixFilter(620)
            return RemixSample(seconds: 0.36) { t, _ in
                var e: Float = 0
                for burst in [Float(0), 0.0105, 0.021] where t >= burst { e += expf(-(t - burst) / 0.0036) }
                if t >= 0.029 { e += 0.85 * expf(-(t - 0.029) / 0.075) }
                let l = random.noise(), r = random.noise(), m = random.noise()
                return (soft(2.2 * e * c.high(a.band(0.7 * m + 0.6 * l))), soft(2.2 * e * d.high(b.band(0.7 * m + 0.6 * r))))
            }
        case .snap:
            var a = RemixFilter(2_300, q: 2.5), b = RemixFilter(2_450, q: 2.5)
            return RemixSample(seconds: 0.18) { t, _ in
                let e = expf(-t / 0.018) + (t > 0.012 ? 0.6 * expf(-(t - 0.012) / 0.03) : 0)
                return (e * a.band(random.noise()), e * b.band(random.noise()))
            }
        case .rim:
            return RemixSample(seconds: 0.09) { t, _ in
                let x = sinf(2 * .pi * 1_720 * t) * expf(-t / 0.007) + 0.7 * sinf(2 * .pi * 815 * t) * expf(-t / 0.011) + 0.25 * random.noise() * expf(-t / 0.002)
                return (x, x)
            }

        case .hat: return Self.hat(decay: 0.022, high: 7_800, seconds: 0.12, &random)
        case .openHat: return Self.hat(decay: 0.13, high: 7_000, seconds: 0.42, &random)
        case .dustyHat:
            let clean = Self.hat(decay: 0.03, high: 5_200, seconds: 0.14, &random)
            var a = RemixFilter(8_000), b = RemixFilter(8_000)
            return RemixSample(seconds: 0.14) { _, i in (a.low(clean.left[i]), b.low(clean.right[i])) }
        case .shaker:
            var a = RemixFilter(6_800, q: 0.9), b = RemixFilter(7_100, q: 0.9)
            return RemixSample(seconds: 0.13) { t, _ in
                let e = t < 0.022 ? powf(t / 0.022, 2) : expf(-(t - 0.022) / 0.026)
                return (e * a.band(random.noise()), e * b.band(random.noise()))
            }
        case .ride:
            var a = RemixFilter(4_800), b = RemixFilter(4_900)
            return RemixSample(seconds: 0.9) { t, _ in
                var x: Float = 0
                for (f, g) in [(Float(3_140), Float(0.5)), (4_270, 0.42), (5_430, 0.36), (6_790, 0.3), (8_310, 0.22)] { x += g * sinf(2 * .pi * f * t + f) }
                let ping = x * (0.4 * expf(-t / 0.05) + 0.22 * expf(-t / 0.35))
                let e = 0.30 * expf(-t / 0.02) + 0.14 * expf(-t / 0.3)
                return (ping + e * a.high(random.noise()), ping * 0.9 + e * b.high(random.noise()))
            }
        case .crash: return Self.crash(&random)
        case .reverseCrash:
            let c = Self.crash(&random)
            return RemixSample(Array(c.left.reversed()), Array(c.right.reversed()))

        case .tomHigh: return Self.tom(168, 0.17)
        case .tomMiddle: return Self.tom(122, 0.2)
        case .tomLow: return Self.tom(86, 0.24)
        case .conga: return Self.skin(330, 0.075)
        case .congaLow: return Self.skin(215, 0.11)
        case .clave:
            return RemixSample(seconds: 0.08) { t, _ in let x = sinf(2 * .pi * 2_480 * t) * expf(-t / 0.012); return (x, x) }
        case .impact:
            var a = RemixFilter(900), b = RemixFilter(900)
            return RemixSample(seconds: 2.4) { t, _ in
                let boom = soft(2 * sinf(2 * .pi * (38 * t - 1.6 * expf(-t / 0.07))) * expf(-t / 0.5))
                let e = expf(-t / 0.4) * 0.7
                return (boom + e * a.low(random.noise()), boom + e * b.low(random.noise()))
            }
        case .tick:
            var a = RemixFilter(3_000)
            return RemixSample(seconds: 0.03) { t, _ in let x = a.high(random.noise()) * expf(-t / 0.003); return (x, x) }
        }
    }

    private static func kick(low: Float, high: Float, sweep: Float, hold: Float, decay: Float, click: Float, drive: Float, seconds: Float) -> RemixSample {
        var random = RemixRandom(3)
        var phase: Float = 0
        var bright = RemixFilter(2_600), rounded = RemixFilter(drive > 4 ? 5_500 : 12_000)
        return RemixSample(seconds: seconds) { t, _ in
            let f = low + (high - low) * expf(-t / sweep) + 1_400 * expf(-t / 0.0022)
            phase += f / 44_100
            let e = t < hold ? 1 : expf(-(t - hold) / decay)
            let body = rounded.low(tanhf(drive * sinf(2 * .pi * phase) * (0.25 + 0.75 * e)) / tanhf(drive)) * e
            let snap = click * bright.high(random.noise()) * expf(-t / 0.0035)
            let x = body + snap
            return (x, x)
        }
    }

    private static func snare(tone: Float, toneDecay: Float, noiseDecay: Float, bright: Float, body: Float, seconds: Float, _ random: inout RemixRandom) -> RemixSample {
        var a = RemixFilter(1_100), b = RemixFilter(1_100), c = RemixFilter(bright, q: 0.8), d = RemixFilter(bright, q: 0.8)
        var generator = random
        return RemixSample(seconds: seconds) { t, _ in
            let sweep = 0.9 * expf(-t / 0.008)
            let x = body * (sinf(2 * .pi * (tone * t - sweep)) * expf(-t / toneDecay) + 0.45 * sinf(2 * .pi * (tone * 1.78 * t - sweep)) * expf(-t / (toneDecay * 0.6)))
            let e = expf(-t / noiseDecay) * 0.7 + 0.5 * expf(-t / 0.012)
            let m = generator.noise(), l = generator.noise(), r = generator.noise()
            let nl = a.high(0.75 * m + 0.55 * l), nr = b.high(0.75 * m + 0.55 * r)
            let bl = c.step(nl), br = d.step(nr)
            return (soft(1.7 * (x + e * (0.6 * nl + 0.9 * bl.band))), soft(1.7 * (x + e * (0.6 * nr + 0.9 * br.band))))
        }
    }

    private static func hat(decay: Float, high: Float, seconds: Float, _ random: inout RemixRandom) -> RemixSample {
        var a = RemixFilter(high, q: 0.8), b = RemixFilter(high, q: 0.8), c = RemixFilter(high * 0.9), d = RemixFilter(high * 0.9)
        let tones: [Float] = [317.3, 465.1, 569.7, 808.2, 835.0, 1_236.4].map { $0 * 1.62 }
        var generator = random
        return RemixSample(seconds: seconds) { t, _ in
            var metal: Float = 0
            for f in tones { metal += (f * t).truncatingRemainder(dividingBy: 1) < 0.5 ? 1 : -1 }
            let e = expf(-t / decay) * min(1, t / 0.0006)
            let l = 0.12 * metal + 0.75 * generator.noise(), r = 0.12 * metal + 0.75 * generator.noise()
            return (e * c.high(a.high(l)), e * d.high(b.high(r)))
        }
    }

    private static func crash(_ random: inout RemixRandom) -> RemixSample {
        var a = RemixFilter(3_400), b = RemixFilter(3_300), c = RemixFilter(12_000), d = RemixFilter(12_000)
        var generator = random
        let tones = (0..<14).map { _ in 2_600 + 7_000 * generator.unit() }
        return RemixSample(seconds: 2.2) { t, _ in
            var metal: Float = 0
            for (i, f) in tones.enumerated() { metal += sinf(2 * .pi * f * t + Float(i)) }
            let e = 0.75 * expf(-t / 0.55) + 0.4 * expf(-t / 0.06)
            c.set(5_000 + 9_000 * expf(-t / 0.5)); d.set(5_000 + 9_000 * expf(-t / 0.5))
            return (e * c.low(a.high(generator.noise()) + 0.035 * metal), e * d.low(b.high(generator.noise()) + 0.035 * metal))
        }
    }

    private static func tom(_ f: Float, _ decay: Float) -> RemixSample {
        var random = RemixRandom(Int(f))
        var low = RemixFilter(1_800)
        return RemixSample(seconds: decay * 3) { t, _ in
            let x = soft(1.7 * sinf(2 * .pi * (f * t - f * 0.028 * expf(-t / 0.045))) * expf(-t / decay)) + 0.22 * low.low(random.noise()) * expf(-t / 0.025)
            return (x, x)
        }
    }

    private static func skin(_ f: Float, _ decay: Float) -> RemixSample {
        var random = RemixRandom(Int(f))
        var band = RemixFilter(1_900, q: 1)
        return RemixSample(seconds: decay * 4) { t, _ in
            let x = sinf(2 * .pi * (f * t - 0.35 * expf(-t / 0.01))) * expf(-t / decay) + 0.3 * sinf(2 * .pi * f * 1.52 * t) * expf(-t / (decay * 0.4)) + 0.5 * band.band(random.noise()) * expf(-t / 0.006)
            return (x, x)
        }
    }
}

// MARK: - Instruments

/// The voices the score is played with.
enum RemixVoice: Int, Sendable {
    // Low.
    case subBass, pluckBass, driveBass, reese, long808, pulseBass, roundBass, donk
    // Chords.
    case supersaw, wobble, piano, organ, electricPiano, pad, warmPad
    // Tunes.
    case pluck, lead, screech, bell, marimba, cowbell, whistle

    var isBass: Bool { rawValue <= RemixVoice.donk.rawValue }
}

/// What it takes to sound one of the saw-based ones.
private struct RemixPatch {
    var saws = 1
    /// Semitones from the centre to the outermost.
    var detune: Float = 0
    /// How far apart they're spread.
    var width: Float = 0
    var square: Float = 0
    /// A sine an octave below (or at pitch when it's low already).
    var sub: Float = 0
    var subOctave: Float = 0.5
    var cutoff: Float = 2_000
    /// How far up the cutoff starts, in octaves, and how fast it falls.
    var sweep: Float = 0
    var fall: Float = 0.2
    var q: Float = 0.75
    var attack: Float = 0.003
    var decay: Float = 10
    var sustain: Float = 1
    var release: Float = 0.05
    var drive: Float = 0
    /// The filter opening and closing: beats per turn, octaves.
    var wobble: Float = 0
    var depth: Float = 0
    var gain: Float = 1
}

/// Where voices play: a stretch of the remix, `origin` its first sample.
struct RemixCanvas {
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    let origin: Int
    let count: Int
}

enum RemixInstruments {
    /// Plays a note from `start` for `length` samples (its release after),
    /// whatever part of it falls on the canvas.
    static func play(_ voice: RemixVoice, midi: Float, start: Int, length: Int, velocity: Float, bright: Float, beat: Int, on canvas: RemixCanvas) {
        let frequency = 440 * powf(2, (midi - 69) / 12)
        switch voice {
        case .piano: struck(frequency, start, length, velocity, bright, canvas)
        case .electricPiano: tine(frequency, start, length, velocity, canvas)
        case .organ: organ(frequency, start, length, velocity, bright, canvas)
        case .bell: fm(frequency, ratio: 3.5, index: 2.6 + 1.5 * bright, fall: 0.18, decay: 0.55, start, length, velocity * 0.5, canvas)
        case .marimba: fm(frequency, ratio: 3.93, index: 1.5 + bright, fall: 0.022, decay: 0.17, start, length, velocity * 0.85, canvas)
        case .donk: fm(frequency, ratio: 1, index: 3.4 + 2 * bright, fall: 0.055, decay: 0.24, start, length, velocity * 0.9, canvas)
        case .cowbell: cowbell(frequency, start, length, velocity, canvas)
        case .long808: deep(frequency, start, length, velocity, drive: 2.2 + 2.5 * bright, canvas)
        case .subBass: deep(frequency, start, length, velocity, drive: 1.1, glide: 0, canvas)
        case .roundBass: deep(frequency, start, length, velocity, drive: 1.7, glide: 0.4, canvas)
        case .whistle: whistle(frequency, start, length, velocity, beat, canvas)
        default: saws(patch(voice, bright), frequency, start, length, velocity, beat, canvas)
        }
    }

    /// Samples it goes on for once let go.
    static func tail(_ voice: RemixVoice) -> Int {
        switch voice {
        case .piano, .electricPiano, .bell: 22_000
        case .pad, .warmPad: 26_000
        case .supersaw, .wobble, .lead, .screech, .whistle: 9_000
        default: 5_500
        }
    }

    private static func patch(_ voice: RemixVoice, _ bright: Float) -> RemixPatch {
        var p = RemixPatch()
        switch voice {
        case .pluckBass:
            p.saws = 1; p.square = 0.5; p.sub = 0.95; p.subOctave = 1; p.cutoff = 260 + 380 * bright; p.sweep = 2.4; p.fall = 0.085
            p.q = 1.1; p.decay = 0.35; p.sustain = 0.55; p.release = 0.025; p.drive = 1.6; p.gain = 0.62
        case .driveBass:
            p.saws = 3; p.detune = 0.10; p.width = 0.25; p.sub = 0.9; p.subOctave = 1; p.cutoff = 480 + 1_000 * bright; p.sweep = 1.8; p.fall = 0.12
            p.q = 0.9; p.release = 0.025; p.drive = 2.6; p.gain = 0.5
        case .reese:
            p.saws = 3; p.detune = 0.22; p.width = 0.45; p.square = 0.15; p.sub = 1.15; p.subOctave = 1; p.cutoff = 380 + 900 * bright; p.q = 0.9
            p.attack = 0.006; p.release = 0.04; p.drive = 2.2; p.wobble = 2; p.depth = 0.7; p.gain = 0.5
        case .pulseBass:
            p.saws = 2; p.detune = 0.07; p.width = 0.15; p.square = 0.35; p.sub = 0.7; p.subOctave = 1; p.cutoff = 420 + 700 * bright; p.sweep = 1.6; p.fall = 0.1
            p.q = 1.2; p.decay = 0.22; p.sustain = 0.35; p.release = 0.02; p.drive = 1.4; p.gain = 0.62
        case .supersaw:
            p.saws = 7; p.detune = 0.24; p.width = 0.95; p.cutoff = 2_400 + 7_500 * bright; p.sweep = 1; p.fall = 0.3; p.q = 0.6
            p.attack = 0.004; p.release = 0.11; p.gain = 0.30
        case .wobble:
            p.saws = 7; p.detune = 0.22; p.width = 0.95; p.cutoff = 1_300 + 4_500 * bright; p.q = 0.75
            p.attack = 0.008; p.release = 0.1; p.wobble = 0.5; p.depth = 1.9; p.gain = 0.32
        case .pad:
            p.saws = 5; p.detune = 0.16; p.width = 1; p.cutoff = 1_100 + 2_600 * bright; p.q = 0.6; p.attack = 0.22; p.release = 0.5; p.gain = 0.24
        case .warmPad:
            p.saws = 3; p.detune = 0.11; p.width = 0.9; p.square = 0.3; p.cutoff = 620 + 1_100 * bright; p.q = 0.6; p.attack = 0.18; p.release = 0.5; p.gain = 0.30
        case .pluck:
            p.saws = 3; p.detune = 0.10; p.width = 0.6; p.square = 0.35; p.cutoff = 900 + 2_600 * bright; p.sweep = 2.2; p.fall = 0.07; p.q = 1
            p.decay = 0.16; p.sustain = 0.08; p.release = 0.08; p.gain = 0.42
        case .lead:
            p.saws = 5; p.detune = 0.15; p.width = 0.6; p.square = 0.4; p.cutoff = 3_000 + 6_000 * bright; p.sweep = 0.8; p.fall = 0.2; p.q = 0.8
            p.attack = 0.006; p.release = 0.09; p.gain = 0.34
        case .screech:
            p.saws = 7; p.detune = 0.30; p.width = 0.75; p.square = 0.35; p.cutoff = 4_500 + 6_000 * bright; p.sweep = 0.6; p.fall = 0.1; p.q = 0.9
            p.attack = 0.003; p.release = 0.07; p.drive = 2; p.gain = 0.28
        default: break
        }
        return p
    }

    private static func saws(_ p: RemixPatch, _ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, _ beat: Int, _ canvas: RemixCanvas) {
        let release = Int(p.release * 44_100 * 4)
        let from = max(start, canvas.origin), to = min(start + length + release, canvas.origin + canvas.count)
        guard to > from else { return }
        var random = RemixRandom(start &* 31 &+ Int(frequency * 8))
        // Each saw's pitch, side and starting point.
        let n = p.saws
        let store = UnsafeMutablePointer<Float>.allocate(capacity: 4 * n)
        defer { store.deallocate() }
        let phase = store, step = store + n, gl = store + 2 * n, gr = store + 3 * n
        for v in 0..<n {
            let at = n > 1 ? Float(v) / Float(n - 1) * 2 - 1 : 0
            let f = frequency * powf(2, at * abs(at).squareRoot() * p.detune / 12)
            step[v] = f / 44_100
            let begin = n > 1 ? random.unit() : 0
            phase[v] = (begin + step[v] * Float(from - start)).truncatingRemainder(dividingBy: 1)
            let pan = n > 1 ? (v % 2 == 0 ? 1 : -1) * abs(at) * p.width : 0
            let level = n > 1 ? (abs(at) < 0.01 ? 1 : 0.72) / Float(n).squareRoot() * 1.25 : 1
            gl[v] = level * (pan > 0 ? 1 - pan * 0.75 : 1)
            gr[v] = level * (pan < 0 ? 1 + pan * 0.75 : 1)
        }
        let table = RemixWaves.table(frequency)
        var subPhase = (frequency * p.subOctave / 44_100 * Float(from - start)).truncatingRemainder(dividingBy: 1)
        let subStep = frequency * p.subOctave / 44_100
        var fl = RemixFilter(p.cutoff, q: p.q), fr = fl
        let gain = p.gain * velocity
        let turn = p.wobble > 0 ? 2 * Float.pi / (p.wobble * Float(beat)) : 0
        let nyquist = min(18_000, max(p.cutoff, frequency * 1.2))
        let releaseRate = 1 / (p.release * 44_100)
        RemixWaves.saws.withUnsafeBufferPointer { saws in
            RemixWaves.sine.withUnsafeBufferPointer { sine in
                let wave = saws.baseAddress! + table
                let round = sine.baseAddress!
                var i = from
                while i < to {
                    let end = min(to, i + 32)
                    let t = Float(i - start) / 44_100
                    var c = p.cutoff * powf(2, p.sweep * expf(-t / p.fall) * (0.6 + 0.4 * velocity))
                    if turn > 0 { c *= powf(2, p.depth * (0.5 - 0.5 * cosf(turn * Float(i % (Int(p.wobble * Float(beat)) * 64)))) - p.depth * 0.5) }
                    c = min(18_000, max(c, 60))
                    fl.set(min(c, max(nyquist, c)), q: p.q)
                    fr.set(min(c, max(nyquist, c)), q: p.q)
                    // Loudness over the note, straight between two points.
                    func level(_ k: Int) -> Float {
                        let u = Float(k - start) / 44_100
                        var e = u < p.attack ? u / p.attack : p.sustain + (1 - p.sustain) * expf(-(u - p.attack) / p.decay)
                        if k > start + length { e *= expf(-Float(k - start - length) * releaseRate) }
                        return e * gain
                    }
                    var e = level(i)
                    let slope = (level(end) - e) / Float(end - i)
                    while i < end {
                        var l: Float = 0, r: Float = 0
                        for v in 0..<n {
                            var x = RemixWaves.read(wave, phase[v])
                            if p.square > 0 {
                                let other = phase[v] + 0.5
                                x -= p.square * RemixWaves.read(wave, other >= 1 ? other - 1 : other)
                            }
                            l += x * gl[v]
                            r += x * gr[v]
                            phase[v] += step[v]
                            if phase[v] >= 1 { phase[v] -= 1 }
                        }
                        l = fl.low(l)
                        r = fr.low(r)
                        if p.drive > 0 { l = tanhf(l * p.drive) * 0.8; r = tanhf(r * p.drive) * 0.8 }
                        if p.sub > 0 {
                            let s = p.sub * RemixWaves.read(round, subPhase)
                            subPhase += subStep
                            if subPhase >= 1 { subPhase -= 1 }
                            l += s
                            r += s
                        }
                        canvas.left[i - canvas.origin] += l * e
                        canvas.right[i - canvas.origin] += r * e
                        e += slope
                        i += 1
                    }
                }
            }
        }
    }

    /// A sine that says where the bass is, warmed up.
    private static func deep(_ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, drive: Float, glide: Float = 1, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + length + 2_600, canvas.origin + canvas.count)
        guard to > from else { return }
        let gain = 0.72 * velocity / tanhf(drive)
        for i in from..<to {
            let t = Float(i - start) / 44_100
            // The pitch falls onto the note.
            let phase = frequency * t - glide * 0.9 * expf(-t / 0.02)
            let e = min(1, t / 0.004) * expf(-t / 1.6) * (i > start + length ? expf(-Float(i - start - length) / 600) : 1)
            let x = tanhf(drive * (sinf(2 * .pi * phase.truncatingRemainder(dividingBy: 1)) * e)) * gain
            canvas.left[i - canvas.origin] += x
            canvas.right[i - canvas.origin] += x
        }
    }

    /// A bright studio piano: partials a little sharp, the high ones gone first.
    private static func struck(_ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, _ bright: Float, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + length + 14_000, canvas.origin + canvas.count)
        guard to > from else { return }
        var random = RemixRandom(start &+ Int(frequency))
        let pan = min(0.6, max(-0.6, log2f(frequency / 330) * 0.4))
        for h in 1...14 {
            let n = Float(h)
            let f = frequency * n * (1 + 0.0004 * n * n).squareRoot()
            guard f < 15_000 else { break }
            let gain = velocity * 0.30 / powf(n, 1.25 - 0.45 * bright) * (h % 7 == 0 ? 0.3 : 1)
            let decay = 1.5 / (1 + 0.32 * n) * powf(330 / max(frequency, 60), 0.35)
            // Two strings, a hair apart.
            for string in 0..<2 {
                let w = 2 * Float.pi * f * (string == 0 ? 1 : 1.0009) / 44_100
                let begin = random.unit() * 6.283
                let phase = begin + (w * Float(from - start)).truncatingRemainder(dividingBy: 2 * .pi)
                var c = cosf(phase), s = sinf(phase)
                let cw = cosf(w), sw = sinf(w)
                let fall = expf(-1 / (decay * 44_100)), damp = expf(-1 / (0.07 * 44_100))
                var e = gain * expf(-Float(from - start) / (decay * 44_100))
                if from > start + length { e *= expf(-Float(from - start - length) / (0.07 * 44_100)) }
                let side = pan + (string == 0 ? -0.25 : 0.25)
                let gl = 1 - max(0, side) * 0.7, gr = 1 + min(0, side) * 0.7
                for i in from..<to {
                    let attack = min(1, Float(i - start) / 60)
                    let x = s * e * attack
                    canvas.left[i - canvas.origin] += x * gl
                    canvas.right[i - canvas.origin] += x * gr
                    let c1 = c * cw - s * sw
                    s = c * sw + s * cw
                    c = c1
                    e *= fall
                    if i > start + length { e *= damp }
                }
            }
        }
    }

    /// An electric piano: a soft tone and the tine that starts it.
    private static func tine(_ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + length + 16_000, canvas.origin + canvas.count)
        guard to > from else { return }
        let index = 0.9 + 1.3 * velocity
        for i in from..<to {
            let t = Float(i - start) / 44_100
            let a = (frequency * t).truncatingRemainder(dividingBy: 1) * 2 * .pi
            let tine = sinf((frequency * 14 * t).truncatingRemainder(dividingBy: 1) * 2 * .pi) * expf(-t / 0.045) * 0.16 * velocity
            let body = sinf(a + index * expf(-t / 0.5) * sinf(a)) * expf(-t / 1.5)
            let e = min(1, t / 0.002) * (i > start + length ? expf(-Float(i - start - length) / 4_500) : 1)
            let x = (body + tine) * e * velocity * 0.34
            // It swings from side to side.
            let sway = 0.28 * sinf(2 * .pi * 1.4 * Float(i % 4_410_000) / 44_100)
            canvas.left[i - canvas.origin] += x * (1 + sway)
            canvas.right[i - canvas.origin] += x * (1 - sway)
        }
    }

    private static func organ(_ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, _ bright: Float, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + length + 2_400, canvas.origin + canvas.count)
        guard to > from else { return }
        let bars: [(Float, Float, Float)] = [(0.5, 0.35, 0.5), (1, 0.8, 0.5), (2, 0.55, 0.35), (3, 0.42, 0.10), (4, 0.25 + 0.2 * bright, 0.12), (6, 0.12 + 0.2 * bright, 0.05), (8, 0.18 * bright, 0.04)]
        for i in from..<to {
            let t = Float(i - start) / 44_100
            var x: Float = 0
            for (ratio, gain, fall) in bars where frequency * ratio < 14_000 {
                x += gain * (0.35 + 0.65 * expf(-t / fall)) * sinf((frequency * ratio * t).truncatingRemainder(dividingBy: 1) * 2 * .pi)
            }
            let e = min(1, t / 0.002) * (i > start + length ? expf(-Float(i - start - length) / 500) : 1)
            x = tanhf(x * 0.9) * e * velocity * 0.36
            canvas.left[i - canvas.origin] += x
            canvas.right[i - canvas.origin] += x
        }
    }

    private static func fm(_ frequency: Float, ratio: Float, index: Float, fall: Float, decay: Float, _ start: Int, _ length: Int, _ velocity: Float, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + max(length, Int(decay * 44_100)) + 9_000, canvas.origin + canvas.count)
        guard to > from else { return }
        let let_go = start + max(length, Int(decay * 30_000))
        for i in from..<to {
            let t = Float(i - start) / 44_100
            let a = (frequency * t).truncatingRemainder(dividingBy: 1) * 2 * .pi
            let m = (frequency * ratio * t).truncatingRemainder(dividingBy: 1) * 2 * .pi
            let e = min(1, t / 0.0015) * expf(-t / decay) * (i > let_go ? expf(-Float(i - let_go) / 1_800) : 1)
            let x = sinf(a + index * expf(-t / fall) * sinf(m)) * e * velocity * 0.55
            canvas.left[i - canvas.origin] += x
            canvas.right[i - canvas.origin] += x
        }
    }

    /// The drum machine's cowbell, tuned.
    private static func cowbell(_ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + 16_000, canvas.origin + canvas.count)
        guard to > from else { return }
        var band = RemixFilter(frequency * 2.2, q: 1), low = RemixFilter(7_500)
        let first = RemixWaves.table(frequency), second = RemixWaves.table(frequency * 1.504)
        RemixWaves.saws.withUnsafeBufferPointer { saws in
            func square(_ table: Int, _ phase: Float) -> Float {
                let p = phase.truncatingRemainder(dividingBy: 1), q = p + 0.5
                return RemixWaves.read(saws.baseAddress! + table, p) - RemixWaves.read(saws.baseAddress! + table, q >= 1 ? q - 1 : q)
            }
            for i in from..<to {
                let t = Float(i - start) / 44_100
                let e = 0.7 * expf(-t / 0.018) + 0.45 * expf(-t / 0.085)
                let x = square(first, frequency * t) + 0.75 * square(second, frequency * 1.504 * t)
                let s = band.step(x)
                let y = tanhf(low.low(s.band * 1.1 + x * 0.22) * e * 2.2) * velocity * 0.36
                canvas.left[i - canvas.origin] += y
                canvas.right[i - canvas.origin] += y
            }
        }
    }

    private static func whistle(_ frequency: Float, _ start: Int, _ length: Int, _ velocity: Float, _ beat: Int, _ canvas: RemixCanvas) {
        let from = max(start, canvas.origin), to = min(start + length + 5_000, canvas.origin + canvas.count)
        guard to > from else { return }
        for i in from..<to {
            let t = Float(i - start) / 44_100
            let sway = 0.045 * min(1, t / 0.25) * sinf(2 * .pi * 5.6 * t)
            let a = (frequency * t).truncatingRemainder(dividingBy: 1) * 2 * .pi + sway * frequency / 60
            let e = min(1, t / 0.012) * (i > start + length ? expf(-Float(i - start - length) / 1_500) : 1)
            let x = (sinf(a) + 0.22 * sinf(2 * a) + 0.08 * sinf(3 * a)) * e * velocity * 0.32
            canvas.left[i - canvas.origin] += x
            canvas.right[i - canvas.origin] += x
        }
    }
}

// MARK: - Space

/// A room: eight delays feeding each other, darker each time round.
enum RemixReverb {
    private static let lengths = [1_423, 1_777, 2_131, 2_473, 2_887, 3_251, 3_671, 4_129]
    private static let diffusions = [241, 389, 557, 719]

    /// Adds the room's answer to `inL`/`inR` onto `outL`/`outR`.
    static func process(seconds: Float, damping: Float = 0.35, _ inL: UnsafePointer<Float>, _ inR: UnsafePointer<Float>, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, _ count: Int) {
        // All the delays in one place, each with where it starts and ends.
        let all = diffusions + lengths
        let store = StageTrack.zeroed(all.reduce(0, +))
        defer { free(store) }
        var starts = [Int](), end = 0
        for length in all { starts.append(end); end += length }
        let ends = zip(starts, all).map { $0 + $1 }
        let gains = lengths.map { powf(10, -3 * Float($0) / 44_100 / seconds) }
        var spots = starts, dark = [Float](repeating: 0, count: 8), x = dark
        let fresh = 1 - damping
        starts.withUnsafeBufferPointer { starts in ends.withUnsafeBufferPointer { ends in gains.withUnsafeBufferPointer { gains in
            spots.withUnsafeMutableBufferPointer { spots in dark.withUnsafeMutableBufferPointer { dark in x.withUnsafeMutableBufferPointer { x in
                for i in 0..<count {
                    var a = inL[i], b = inR[i]
                    for d in 0..<4 {
                        let p = spots[d]
                        let held = store[p]
                        let out = held - 0.6 * (d & 1 == 0 ? a : b)
                        store[p] = (d & 1 == 0 ? a : b) + 0.6 * out
                        spots[d] = p + 1 == ends[d] ? starts[d] : p + 1
                        if d & 1 == 0 { a = out } else { b = out }
                    }
                    var sum: Float = 0
                    for k in 0..<8 {
                        dark[k] += fresh * (store[spots[k + 4]] * gains[k] - dark[k])
                        x[k] = dark[k]
                        sum += x[k]
                    }
                    outL[i] += (x[0] - x[2] + x[4] - x[6]) * 0.5
                    outR[i] += (x[1] - x[3] + x[5] - x[7]) * 0.5
                    sum *= 0.25
                    for k in 0..<8 {
                        let p = spots[k + 4]
                        store[p] = (k & 1 == 0 ? a : b) * 0.5 + x[k] - sum
                        spots[k + 4] = p + 1 == ends[k + 4] ? starts[k + 4] : p + 1
                    }
                }
            } } }
        } } }
    }
}
