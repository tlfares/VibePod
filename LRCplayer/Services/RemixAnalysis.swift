import Accelerate
import Foundation

// MARK: - What a remix knows of its song

struct RemixChord: Codable, Hashable, Sendable {
    /// Pitch class, 0 = C.
    var root: Int
    var minor: Bool
    /// How surely it was heard, 0 to 1.
    var sure: Float

    /// Its three pitch classes.
    var tones: [Int] { [root, (root + (minor ? 3 : 4)) % 12, (root + 7) % 12] }
}

/// A sung note, on the song's own beats.
struct RemixNote: Codable, Hashable, Sendable {
    /// In beats from the first bar.
    var beat: Double
    var length: Double
    var midi: Int
}

/// A short, clear sung vowel: played again as an instrument.
struct RemixChop: Codable, Hashable, Sendable {
    var time: TimeInterval
    var length: TimeInterval
    /// With its fraction of a semitone.
    var midi: Double
    var score: Float
}

struct RemixPart: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case intro, verse, chorus, instrumental, bridge, outro }
    var kind: Kind
    var start: Int
    var count: Int
    var end: Int { start + count }
}

/// Everything heard in the song, on its own beats.
struct RemixSong: Codable, Sendable {
    /// Where each beat falls, in seconds. Four to a bar, the first one a
    /// bar's first beat, from before the song starts to past its end.
    var beats: [TimeInterval]
    var bpm: Double
    /// Played to a click: one tempo from end to end.
    var isSteady: Bool
    /// How far its tuning is from A = 440 Hz, in semitones (±0.5).
    var tuning: Double
    var key: Int
    var isMinor: Bool
    /// One per beat.
    var chords: [RemixChord]
    /// Per bar: how much is sung, how loud, how much of a chorus.
    var sing: [Float]
    var energy: [Float]
    var chorus: [Float]
    var parts: [RemixPart]
    var notes: [RemixNote]
    var chops: [RemixChop]
    /// How loud the voice and the music usually are (RMS).
    var voiceLevel: Float
    var musicLevel: Float

    var barCount: Int { max(0, (beats.count - 1) / 4) }
    func time(ofBar bar: Int) -> TimeInterval { beats[min(beats.count - 1, max(0, bar * 4))] }

    /// When a beat falls, between two of them too.
    func time(atBeat beat: Double) -> TimeInterval {
        let i = min(beats.count - 2, max(0, Int(beat)))
        return beats[i] + (beat - Double(i)) * (beats[i + 1] - beats[i])
    }

    func beat(at time: TimeInterval) -> Double {
        var low = 0, high = beats.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if beats[middle] <= time { low = middle } else { high = middle }
        }
        return Double(low) + (time - beats[low]) / max(0.001, beats[low + 1] - beats[low])
    }
}

// MARK: - Analysis

/// Listens to a song once separated: its beats (even when they drift), its
/// tuning, key and chords, its parts, and the tune that's sung. Signal
/// processing only, a second or two for a whole song.
enum RemixAnalyzer {
    static let rate = StageTrack.sampleRate / 4
    static let hop = 64
    static var frameRate: Double { rate / Double(hop) }

    static func analyze(_ track: StageTrack, bpm hint: Double = 0, lines: [(time: TimeInterval, text: String)] = []) -> RemixSong? {
        let sound = Sound(track)
        let length = Double(track.count) / StageTrack.sampleRate
        guard length > 20 else { return nil }

        // Beats: from the music, the voice helping where it's alone.
        let musicFlux = flux(sound.music)
        let voiceFlux = flux(sound.voice)
        let onset = vDSP.add(musicFlux, vDSP.multiply(0.25, voiceFlux))
        let period = tempo(onset, hint: hint)
        guard period > 0 else { return nil }
        let kicks = flux(sound.music, top: 160)
        var (beats, steady) = track_(onset, kicks: kicks, period: period, length: length)
        guard beats.count > 32 else { return nil }

        let tuning = Self.tuning(sound.mix)
        var features = Beats(sound, times: beats, tuning: tuning)

        // The bar's first beat, and beats before the song to complete it.
        let phase = downbeat(features)
        if phase > 0 {
            let step = beats[1] - beats[0]
            let missing = 4 - phase
            beats = (0..<missing).map { beats[0] - Double(missing - $0) * step } + beats
        }
        while (beats.count - 1) % 4 != 0 { beats.append(beats[beats.count - 1] + (beats[beats.count - 1] - beats[beats.count - 2])) }
        features = Beats(sound, times: beats, tuning: tuning)

        // The key that explains both its notes and its chords best.
        var best: (score: Float, key: Int, minor: Bool, chords: [RemixChord])?
        for (key, minor, profile) in Self.keys(features).prefix(5) {
            let (chords, score) = Self.chords(features, key: key, minor: minor)
            let total = score + 0.03 * profile
            if total > best?.score ?? -.infinity { best = (total, key, minor, chords) }
        }
        guard let best else { return nil }
        let (key, minor, chords) = (best.key, best.minor, best.chords)
        let bars = RemixBars(features, times: beats, lines: lines)
        let parts = Self.parts(bars)
        let pitch = Self.pitch(sound.voice)
        let loudest = usual(features.voice, 0.95)
        let voiceLevel = usual(features.voice.filter { $0 > loudest * 0.2 }, 0.6)
        let notes = Self.notes(pitch, beats: beats, tuning: tuning, key: key, minor: minor)
        let chops = Self.chops(pitch, beats: beats, bars: bars)
        return RemixSong(beats: beats, bpm: 60 * Double(beats.count - 1) / (beats[beats.count - 1] - beats[0]), isSteady: steady,
                         tuning: tuning, key: key, isMinor: minor, chords: chords,
                         sing: bars.sing, energy: bars.energy, chorus: bars.chorus, parts: parts,
                         notes: notes, chops: chops, voiceLevel: voiceLevel, musicLevel: usual(features.level, 0.75))
    }

    static func usual(_ v: [Float], _ p: Double) -> Float {
        let s = v.sorted()
        return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))]
    }

    // MARK: Sound

    /// The song at 11 kHz, mono.
    struct Sound {
        let mix: [Float]
        let voice: [Float]
        let music: [Float]

        init(_ track: StageTrack) {
            let taps = Self.filter
            let n = max(0, (track.count - taps.count) / 4 + 1)
            mix = Self.reduce(track.left, track.right, n, taps)
            voice = Self.reduce(track.vocalsLeft, track.vocalsRight, n, taps)
            music = vDSP.subtract(mix, voice)
        }

        private static func reduce(_ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>, _ n: Int, _ taps: [Float]) -> [Float] {
            var x = [Float](repeating: 0, count: n), y = x
            vDSP_desamp(a, 4, taps, &x, vDSP_Length(n), vDSP_Length(taps.count))
            vDSP_desamp(b, 4, taps, &y, vDSP_Length(n), vDSP_Length(taps.count))
            return vDSP.multiply(0.5, vDSP.add(x, y))
        }

        private static let filter: [Float] = {
            let count = 32, cutoff = 4_800 / StageTrack.sampleRate
            let taps = (0..<count).map { i -> Float in
                let x = Double(i) - Double(count - 1) / 2
                let p = Double(i) / Double(count - 1)
                return Float(sin(2 * .pi * cutoff * x) / (.pi * x) * (0.42 - 0.5 * cos(2 * .pi * p) + 0.08 * cos(4 * .pi * p)))
            }
            let sum = taps.reduce(0, +)
            return taps.map { $0 / sum }
        }()
    }

    /// Magnitude spectra, one frame at a time.
    final class Spectra {
        let size: Int
        private let fft: vDSP.FFT<DSPSplitComplex>
        private let window: [Float]
        private var frame: [Float]
        private var real: [Float]
        private var imaginary: [Float]
        private(set) var magnitude: [Float]

        /// `length` samples windowed, padded with zeros up to `size`.
        init(size: Int, length: Int? = nil) {
            self.size = size
            fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(size)).rounded()), radix: .radix2, ofType: DSPSplitComplex.self)!
            let n = length ?? size
            window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
            frame = [Float](repeating: 0, count: size)
            real = [Float](repeating: 0, count: size / 2)
            imaginary = real
            magnitude = real
        }

        func analyze(_ x: [Float], from start: Int) {
            for i in 0..<window.count {
                let k = start + i
                frame[i] = k >= 0 && k < x.count ? x[k] * window[i] : 0
            }
            let half = size / 2
            real.withUnsafeMutableBufferPointer { r in
                imaginary.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: im.baseAddress!)
                    frame.withUnsafeBufferPointer {
                        $0.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half)) }
                    }
                    fft.forward(input: split, output: &split)
                    im[0] = 0
                    vDSP_zvabs(&split, 1, &magnitude, 1, vDSP_Length(half))
                }
            }
            var scale = 1 / Float(window.count)
            vDSP_vsmul(magnitude, 1, &scale, &magnitude, 1, vDSP_Length(half))
            magnitude[0] = 0
        }
    }

    /// How much comes in at each frame, over 20 bands: hits and plucks.
    static func flux(_ x: [Float], top: Double = 5_000) -> [Float] {
        let spectra = Spectra(size: 512)
        let frames = x.count / hop
        // Band edges, 40 Hz to 5 kHz.
        let edges = (0...20).map { Int((40 * pow(top / 40, Double($0) / 20) / rate * 512).rounded()) }
        var before = [Float](repeating: 0, count: 20), earlier = before
        var out = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            // The window's start leads: a hit shows as soon as it's in.
            spectra.analyze(x, from: f * hop - 384)
            var sum: Float = 0
            for b in 0..<20 {
                let lo = max(1, edges[b]), hi = max(lo + 1, edges[b + 1])
                var e: Float = 0
                for k in lo..<hi { e += spectra.magnitude[k] }
                let level = log(1 + 2_000 * e / Float(hi - lo))
                sum += max(0, level - max(before[b], earlier[b]))
                earlier[b] = before[b]
                before[b] = level
            }
            out[f] = sum
        }
        // Against what's around: quiet passages have their beats too.
        let mean = smooth(out, Int(frameRate * 1.5))
        for f in 0..<frames { out[f] = max(0, out[f] - mean[f]) / (mean[f] + 0.35) }
        return out
    }

    static func smooth(_ x: [Float], _ radius: Int) -> [Float] {
        guard radius > 0, !x.isEmpty else { return x }
        var sums = [Float](repeating: 0, count: x.count + 1)
        for i in 0..<x.count { sums[i + 1] = sums[i] + x[i] }
        return x.indices.map { i in
            let a = max(0, i - radius), b = min(x.count, i + radius + 1)
            return (sums[b] - sums[a]) / Float(b - a)
        }
    }

    // MARK: Beats

    /// Frames per beat: where the hits line up with themselves, one, two
    /// and four beats later.
    static func tempo(_ onset: [Float], hint: Double) -> Double {
        let x = smooth(onset, 1)
        let n = x.count
        let longest = Int(frameRate * 60 / 55)
        guard n > longest * 6 else { return 0 }
        var ac = [Float](repeating: 0, count: longest * 4 + 4)
        x.withUnsafeBufferPointer { p in
            for lag in 1..<ac.count {
                var s: Float = 0
                vDSP_dotpr(p.baseAddress!, 1, p.baseAddress! + lag, 1, &s, vDSP_Length(n - lag))
                ac[lag] = s / Float(n - lag)
            }
        }
        let floor = ac[Int(frameRate * 0.2)...].reduce(0, +) / Float(ac.count - Int(frameRate * 0.2))
        func at(_ lag: Double) -> Float {
            let i = Int(lag), f = Float(lag - Double(i))
            guard i >= 1, i + 1 < ac.count else { return floor }
            return ac[i] * (1 - f) + ac[i + 1] * f
        }
        var best = (lag: 0.0, score: -Float.infinity)
        var lag = frameRate * 60 / 185
        while lag <= Double(longest) {
            let bpm = 60 * frameRate / lag
            var score = (at(lag) - floor) + 0.6 * (at(2 * lag) - floor) + 0.5 * (at(4 * lag) - floor)
            // Between beats: less than on them.
            score -= 0.25 * max(0, at(1.5 * lag) - floor)
            score *= Float(exp(-pow(log2(bpm / 108), 2) / 0.9))
            if hint > 0 {
                let off = abs(log2(bpm / hint))
                if off < 0.04 { score *= 1.12 }
            }
            if score > best.score { best = (lag, score) }
            lag *= 1.002
        }
        return best.score > 0 ? best.lag : 0
    }

    /// Follows the beats through the song (Ellis): each on a hit, about a
    /// period after the last. One tempo from end to end if that's how it
    /// was made.
    static func track_(_ onset: [Float], kicks: [Float], period: Double, length: TimeInterval) -> ([TimeInterval], Bool) {
        let fitted = grid(onset, period: period)
        let raw = follow(onset, period: fitted.period, tightness: 90)
        guard raw.count > 16 else { return ([], false) }
        // Played to a click? Then the beats followed line up from end to
        // end (some half a beat off, where the off-beats are louder).
        var p = fitted.period, phase = fitted.phase
        var strays: [Double] = []
        for _ in 0..<4 {
            let half = p / 2
            let near = raw.map { beat -> (k: Double, off: Double) in
                let k = ((beat - phase) / half).rounded()
                return (k, beat - phase - k * half)
            }
            strays = near.map { abs($0.off) }.sorted()
            let kept = near.filter { abs($0.off) < p * 0.08 }
            guard kept.count > 16 else { break }
            // The line through those.
            let n = Double(kept.count)
            let mk = kept.reduce(0) { $0 + $1.k } / n, mo = kept.reduce(0) { $0 + $1.off } / n
            var top = 0.0, bottom = 0.0
            for x in kept { top += (x.k - mk) * (x.off - mo); bottom += (x.k - mk) * (x.k - mk) }
            let slope = bottom > 0 ? top / bottom : 0
            p += 2 * slope
            phase += mo - slope * mk
        }
        let typical = strays[strays.count / 2] / frameRate
        // A player drifts for bars at a time; a click never does.
        var windows: [Double] = []
        for start in stride(from: 0, to: raw.count - 11, by: 12) {
            let off = raw[start..<(start + 12)].map { beat -> Double in
                let k = ((beat - phase) / (p / 2)).rounded()
                return beat - phase - k * p / 2
            }.sorted()
            windows.append(abs(off[6]) / frameRate)
        }
        windows.sort()
        let drift = windows.isEmpty ? 1 : windows[windows.count * 6 / 10]
        if typical < 0.016, drift < 0.011 {
            // Of the two halves of the beat, the one the kick lands on.
            func hits(_ x: [Float], _ at: Double) -> Float {
                var sum: Float = 0, t = at
                while Int(t) + 2 < x.count { let i = Int(t.rounded()); if i >= 2 { sum += x[(i - 2)...(i + 2)].max() ?? 0 }; t += p }
                return sum
            }
            let on = hits(onset, phase) + 1.5 * hits(kicks, phase)
            let off = hits(onset, phase + p / 2) + 1.5 * hits(kicks, phase + p / 2)
            if off > on * 1.08 { phase += p / 2 }
            var beats: [TimeInterval] = []
            let step = p / frameRate
            var t = phase / frameRate
            t -= (t / step).rounded(.down) * step
            while t < length + step { beats.append(t); t += step }
            return (beats, true)
        }
        // Following its player: evened out a little, never off the hits.
        var times = raw.map { $0 / frameRate }
        times = evened(times, stiffness: 6)
        let first = times[1] - times[0]
        while times[0] - first > -0.02 { times.insert(times[0] - first, at: 0) }
        let last = times[times.count - 1] - times[times.count - 2]
        while times[times.count - 1] < length { times.append(times[times.count - 1] + last) }
        return (times, false)
    }

    /// The one tempo and phase that fit the whole song best.
    static func grid(_ onset: [Float], period: Double) -> (period: Double, phase: Double, score: Float) {
        let bins = 64
        func fold(_ p: Double, _ range: Range<Int>) -> (Float, Double) {
            var h = [Float](repeating: 0, count: bins)
            let scale = Double(bins) / p
            for i in range {
                let bin = Int((Double(i) * scale).truncatingRemainder(dividingBy: Double(bins)))
                h[min(bins - 1, bin)] += onset[i]
            }
            var best: Float = -1, at = 0
            for b in 0..<bins {
                let s = h[b] + 0.6 * (h[(b + 1) % bins] + h[(b + bins - 1) % bins])
                if s > best { best = s; at = b }
            }
            return (best / Float(range.count), (Double(at) + 0.5) / scale)
        }
        let n = onset.count
        let window = min(n, Int(frameRate * 40))
        let start = max(0, (n - window) / 2)
        var best = (period: period, phase: 0.0, score: Float(-1))
        var p = period * 0.97
        let coarse = period * period / Double(window) * 0.4
        while p <= period * 1.03 {
            let (s, _) = fold(p, start..<(start + window))
            if s > best.score { best = (p, 0, s) }
            p += coarse
        }
        for (reach, count) in [(1.6, 24), (0.2, 8), (0.03, 8)] {
            let around = best.period
            best.score = -1
            for k in -count...count {
                let p = around + Double(k) / Double(count) * reach * period * period / Double(window)
                let (s, phase) = fold(p, 0..<n)
                if s > best.score { best = (p, phase, s) }
            }
        }
        // Most are made at a whole number of beats a minute.
        let bpm = 60 * frameRate / best.period
        if abs(bpm - bpm.rounded()) < 0.07 {
            let p = 60 * frameRate / bpm.rounded()
            let (s, phase) = fold(p, 0..<n)
            if s > best.score * 0.96 { best = (p, phase, s) }
        }
        return best
    }

    static func follow(_ onset: [Float], period: Double, tightness: Float) -> [Double] {
        let n = onset.count
        // Hits a frame or two apart are the same one.
        var x = smooth(onset, 2)
        let deviation = max(1e-6, (x.reduce(0) { $0 + $1 * $1 } / Float(n)).squareRoot())
        for i in 0..<n { x[i] /= deviation }
        var score = x
        var back = [Int](repeating: -1, count: n)
        let near = Int(period * 0.6), far = Int(period * 1.6)
        let costs = (near...far).map { lag -> Float in
            let r = Float(log(Double(lag) / period))
            return -tightness * r * r
        }
        for t in 0..<n {
            var best = -Float.infinity, from = -1
            for lag in near...far {
                let b = t - lag
                guard b >= 0 else { break }
                let s = score[b] + costs[lag - near]
                if s > best { best = s; from = b }
            }
            if from >= 0, best > 0 { score[t] = x[t] + best; back[t] = from }
        }
        var t = max(0, n - Int(period * 1.2))
        for i in t..<n where score[i] > score[t] { t = i }
        var beats: [Double] = []
        while t >= 0 {
            // To a fraction of a frame.
            var at = Double(t)
            if t > 0, t < n - 1 {
                let a = x[t - 1], b = x[t], c = x[t + 1]
                let d = a - 2 * b + c
                if d < 0 { at += Double(max(-0.5, min(0.5, 0.5 * (a - c) / d))) }
            }
            beats.append(at)
            t = back[t]
        }
        return beats.reversed()
    }

    /// Whittaker smoothing on the beats' second differences.
    static func evened(_ x: [Double], stiffness: Double) -> [Double] {
        let n = x.count
        guard n > 4 else { return x }
        var y = x
        // A few sweeps are plenty: they start almost even.
        for _ in 0..<60 {
            for i in 0..<n {
                var weight = 1.0, sum = x[i]
                for (a, b, c) in [(i - 2, i - 1, i), (i - 1, i, i + 1), (i, i + 1, i + 2)] where a >= 0 && c < n {
                    // d = y[a] - 2 y[b] + y[c]
                    if i == b {
                        weight += 4 * stiffness
                        sum += 2 * stiffness * (y[a] + y[c])
                    } else if i == a {
                        weight += stiffness
                        sum += stiffness * (2 * y[b] - y[c])
                    } else {
                        weight += stiffness
                        sum += stiffness * (2 * y[b] - y[a])
                    }
                }
                y[i] = sum / weight
            }
        }
        return y
    }

    // MARK: Notes and chords

    /// How far the song is from A = 440, from where its partials sit.
    static func tuning(_ x: [Float]) -> Double {
        let spectra = Spectra(size: 8_192, length: 4_096)
        var c = 0.0, s = 0.0
        let step = max(4_096, x.count / 400)
        var start = 0
        while start + 4_096 < x.count {
            spectra.analyze(x, from: start)
            let m = spectra.magnitude
            var top: Float = 0
            for k in 150..<1_500 { top = max(top, m[k]) }
            for k in 150..<1_500 where m[k] > top * 0.1 && m[k] > m[k - 1] && m[k] >= m[k + 1] {
                let a = log(m[k - 1] + 1e-12), b = log(m[k] + 1e-12), d = log(m[k + 1] + 1e-12)
                let at = Double(k) + Double(0.5 * (a - d) / (a - 2 * b + d))
                let midi = 69 + 12 * log2(at * rate / 8_192 / 440)
                let angle = 2 * .pi * (midi - midi.rounded())
                let w = Double(m[k]).squareRoot()
                c += w * cos(angle)
                s += w * sin(angle)
            }
            start += step
        }
        return atan2(s, c) / (2 * .pi)
    }

    /// What each beat sounds like.
    struct Beats {
        let count: Int
        /// 12 per beat, unit length: the music's notes, and with the voice.
        var chroma: [Float]
        var mixChroma: [Float]
        /// 12 per beat: the lowest notes.
        var bass: [Float]
        /// 12 bands, log.
        var shape: [Float]
        var level: [Float]
        /// The low end right on the beat (kick drums).
        var low: [Float]
        /// The voice, each quarter of a beat.
        var voice: [Float]

        init(_ sound: Sound, times: [TimeInterval], tuning: Double) {
            let n = max(0, times.count - 1)
            count = n
            chroma = [Float](repeating: 0, count: n * 12)
            mixChroma = chroma
            bass = chroma
            shape = chroma
            level = [Float](repeating: 0, count: n)
            low = level
            voice = [Float](repeating: 0, count: n * 4)
            let size = 8_192
            // Each pitch's weight over the bins: narrow bells on the notes.
            var classes = [Int](repeating: -1, count: size / 2)
            var weights = [Float](repeating: 0, count: size / 2)
            for k in 1..<(size / 2) {
                let f = Double(k) * rate / Double(size)
                guard f > 100, f < 2_600 else { continue }
                let midi = 69 + 12 * log2(f / 440) - tuning
                let off = midi - midi.rounded()
                classes[k] = ((Int(midi.rounded()) % 12) + 12) % 12
                weights[k] = Float(exp(-off * off / 0.045) * exp(-pow(log2(f / 500), 2) / 3.2))
            }
            let bands = (0..<(size / 2)).map { k -> Int in
                let f = Double(k) * rate / Double(size)
                guard f >= 60, f < 5_000 else { return -1 }
                return min(11, Int(12 * log(f / 60) / log(5_000 / 60)))
            }
            let large = Spectra(size: size, length: 4_096)
            let deep = Spectra(size: size)
            let small = Spectra(size: 1_024)
            for i in 0..<n {
                let a = Int(times[i] * rate), b = Int(times[i + 1] * rate)
                let middle = (a + b) / 2
                large.analyze(sound.music, from: middle - 2_048)
                Self.fold(large.magnitude, classes, weights, &chroma, i * 12)
                var mean: Float = 0
                for k in 1..<(size / 2) where bands[k] >= 0 { shape[i * 12 + bands[k]] += large.magnitude[k] * large.magnitude[k] }
                for p in 0..<12 { shape[i * 12 + p] = log10(1e-12 + shape[i * 12 + p]); mean += shape[i * 12 + p] / 12 }
                for p in 0..<12 { shape[i * 12 + p] -= mean }
                large.analyze(sound.mix, from: middle - 2_048)
                Self.fold(large.magnitude, classes, weights, &mixChroma, i * 12)
                // The bass: each low note with its first overtones.
                deep.analyze(sound.music, from: middle - size / 2)
                for note in 28...52 {
                    let f = 440 * pow(2, (Double(note) + tuning - 69) / 12)
                    var s: Float = 0
                    for (h, w) in [(1.0, Float(1)), (2, 0.6), (3, 0.35), (4, 0.2)] {
                        let k = Int((f * h / rate * Double(size)).rounded())
                        s += w * max(deep.magnitude[k], max(deep.magnitude[k - 1], deep.magnitude[k + 1]) * 0.8)
                    }
                    bass[i * 12 + note % 12] = max(bass[i * 12 + note % 12], s)
                }
                let top = bass[(i * 12)..<(i * 12 + 12)].max() ?? 0
                if top > 0 { for p in 0..<12 { bass[i * 12 + p] = pow(bass[i * 12 + p] / top, 2) } }
                small.analyze(sound.music, from: a - 64)
                var e: Float = 0
                for k in 4...14 { e += small.magnitude[k] * small.magnitude[k] }
                low[i] = log(1e-10 + e)
                level[i] = Self.rms(sound.music, a, b)
                for q in 0..<4 { voice[i * 4 + q] = Self.rms(sound.voice, a + (b - a) * q / 4, a + (b - a) * (q + 1) / 4) }
            }
        }

        private static func fold(_ m: [Float], _ classes: [Int], _ weights: [Float], _ out: inout [Float], _ base: Int) {
            for k in 1..<m.count where classes[k] >= 0 { out[base + classes[k]] += m[k] * weights[k] }
            var norm: Float = 0
            for p in 0..<12 { out[base + p] = out[base + p].squareRoot(); norm += out[base + p] * out[base + p] }
            norm = norm.squareRoot()
            if norm > 0 { for p in 0..<12 { out[base + p] /= norm } }
        }

        static func rms(_ x: [Float], _ a: Int, _ b: Int) -> Float {
            let from = max(0, a), to = min(x.count, b)
            guard to > from else { return 0 }
            var r: Float = 0
            x.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + from, 1, &r, vDSP_Length(to - from)) }
            return r
        }
    }

    /// Which of the first four beats starts the bars: chords and the bass
    /// change there, the kick lands there and two beats on.
    static func downbeat(_ f: Beats) -> Int {
        let n = f.count
        guard n >= 16 else { return 0 }
        var change = [Float](repeating: 0, count: n), bass = change
        for i in 1..<n {
            var same: Float = 0, deep: Float = 0, a: Float = 0, b: Float = 0
            for p in 0..<12 {
                same += f.chroma[i * 12 + p] * f.chroma[(i - 1) * 12 + p]
                deep += f.bass[i * 12 + p] * f.bass[(i - 1) * 12 + p]
                a += f.bass[i * 12 + p] * f.bass[i * 12 + p]
                b += f.bass[(i - 1) * 12 + p] * f.bass[(i - 1) * 12 + p]
            }
            change[i] = 1 - same
            bass[i] = a * b > 0 ? 1 - deep / (a * b).squareRoot() : 0
        }
        let harmony = zscores(change), root = zscores(bass), kick = zscores(f.low)
        var best = (phase: 0, score: -Float.infinity)
        for phase in 0..<4 {
            var s: Float = 0, count: Float = 0
            for i in stride(from: phase, to: n, by: 4) {
                s += harmony[i] + 0.7 * root[i] + 0.3 * (kick[i] + (i + 2 < n ? kick[i + 2] : 0))
                count += 1
            }
            if s / count > best.score { best = (phase, s / count) }
        }
        return best.phase
    }

    static func zscores(_ v: [Float]) -> [Float] {
        guard !v.isEmpty else { return v }
        let mean = v.reduce(0, +) / Float(v.count)
        let d = (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(v.count)).squareRoot()
        return v.map { d > 0 ? ($0 - mean) / d : 0 }
    }

    /// Every key, the likeliest first, with how well it fits the notes heard.
    static func keys(_ f: Beats) -> [(key: Int, minor: Bool, score: Float)] {
        var total = [Float](repeating: 0, count: 12)
        for i in 0..<f.count { for p in 0..<12 { total[p] += f.mixChroma[i * 12 + p] + 0.35 * f.bass[i * 12 + p] } }
        let major: [Float] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minor: [Float] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        let x = zscores(total)
        var all: [(key: Int, minor: Bool, score: Float)] = []
        for (isMinor, profile) in [(false, zscores(major)), (true, zscores(minor))] {
            for k in 0..<12 {
                var s: Float = 0
                for p in 0..<12 { s += x[(p + k) % 12] * profile[p] }
                all.append((k, isMinor, s / 12))
            }
        }
        return all.sorted { $0.score > $1.score }
    }

    /// The seven notes of a key.
    static func scale(_ key: Int, _ minor: Bool) -> [Int] {
        (minor ? [0, 2, 3, 5, 7, 8, 10] : [0, 2, 4, 5, 7, 9, 11]).map { ($0 + key) % 12 }
    }

    /// Each beat's chord: the triad heard, its root in the bass, chords of
    /// the key likelier, changing on the bar's first and third beats rather
    /// than in between.
    static func chords(_ f: Beats, key: Int, minor: Bool) -> ([RemixChord], Float) {
        let n = f.count
        guard n > 0 else { return ([], 0) }
        let scale = Set(Self.scale(key, minor))
        var templates: [[Float]] = [], sevenths: [[Float]] = [], prior: [Float] = []
        for m in 0..<2 {
            for root in 0..<12 {
                var t = [Float](repeating: 0, count: 12)
                t[root] = 1
                t[(root + (m == 1 ? 3 : 4)) % 12] = 0.9
                t[(root + 7) % 12] = 0.95
                let norm = t.reduce(0) { $0 + $1 * $1 }.squareRoot()
                templates.append(t.map { $0 / norm })
                // With the seventh its key gives it.
                let seventh = (root + (scale.contains((root + 11) % 12) && m == 0 ? 11 : 10)) % 12
                t[seventh] = 0.7
                let more = t.reduce(0) { $0 + $1 * $1 }.squareRoot()
                sevenths.append(t.map { $0 / more })
                let inside = [root, (root + (m == 1 ? 3 : 4)) % 12, (root + 7) % 12].count(where: scale.contains)
                // The minor key's major fifth, common enough.
                let dominant = minor && m == 0 && root == (key + 7) % 12
                prior.append(inside == 3 ? 0.10 : dominant ? 0.05 : inside == 2 ? -0.02 : -0.10)
            }
        }
        var emission = [Float](repeating: 0, count: n * 24)
        for i in 0..<n {
            for c in 0..<24 {
                var s: Float = 0, seventh: Float = 0
                for p in 0..<12 {
                    s += f.chroma[i * 12 + p] * templates[c][p]
                    seventh += f.chroma[i * 12 + p] * sevenths[c][p]
                }
                emission[i * 24 + c] = max(s, seventh - 0.03) + 0.26 * f.bass[i * 12 + c % 12] + prior[c]
            }
        }
        var score = Array(emission[0..<24])
        var back = [Int](repeating: 0, count: n * 24)
        for i in 1..<n {
            let cost: Float = i % 4 == 0 ? 0.10 : i % 2 == 0 ? 0.24 : 0.55
            let top = score.indices.max { score[$0] < score[$1] }!
            var next = score
            for c in 0..<24 {
                let stay = score[c], move = score[top] - cost
                back[i * 24 + c] = stay >= move ? c : top
                next[c] = max(stay, move) + emission[i * 24 + c]
            }
            score = next
        }
        var c = score.indices.max { score[$0] < score[$1] }!
        let total = score[c] / Float(n)
        var path = [Int](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) { path[i] = c; c = back[i * 24 + c] }
        // Sure when it beats the others it shares the least with.
        var out = path.enumerated().map { i, c -> RemixChord in
            let mine = emission[i * 24 + c]
            var other = -Float.infinity
            for d in 0..<24 where d != c { other = max(other, emission[i * 24 + d]) }
            return RemixChord(root: c % 12, minor: c >= 12, sure: min(1, max(0, 0.5 + 4 * (mine - other))))
        }
        // The same over a whole chord.
        var i = 0
        while i < n {
            var j = i
            while j < n, path[j] == path[i] { j += 1 }
            let mean = out[i..<j].reduce(0) { $0 + $1.sure } / Float(j - i)
            for k in i..<j { out[k].sure = mean }
            i = j
        }
        return (out, total)
    }

    // MARK: Parts

    /// Cut where the voice comes and goes, then where the song turns, in
    /// fours and eights where it can.
    static func parts(_ b: RemixBars) -> [RemixPart] {
        let n = b.count
        guard n >= 8 else { return [RemixPart(kind: .verse, start: 0, count: n)] }
        func mean(_ v: [Float], _ s: Range<Int>) -> Float { s.isEmpty ? 0 : v[s].reduce(0, +) / Float(s.count) }
        // Sung or not: three bars without a voice are a break.
        var sung = b.sing.map { $0 >= 0.35 }
        func flip(_ value: Bool, shorterThan limit: Int) {
            var i = 0
            while i < n {
                var j = i
                while j < n, sung[j] == sung[i] { j += 1 }
                if sung[i] == value, j - i < limit, i > 0 || value, j < n || value { for k in i..<j { sung[k].toggle() } }
                i = j
            }
        }
        flip(false, shorterThan: 3)
        flip(true, shorterThan: 2)
        var regions: [Range<Int>] = []
        var i = 0
        while i < n {
            var j = i
            while j < n, sung[j] == sung[i] { j += 1 }
            regions.append(i..<j)
            i = j
        }
        func usual(_ length: Int) -> Float {
            switch length {
            case 8: 0
            case 16: 0.15
            case 4: 0.35
            case 12: 0.4
            case 2, 6, 10, 14: 0.8
            default: length % 2 == 0 ? 0.95 : 1.2
            }
        }
        var spans: [Range<Int>] = []
        for region in regions {
            let m = region.count
            var cost = [Float](repeating: .infinity, count: m + 1), from = [Int](repeating: 0, count: m + 1)
            cost[0] = 0
            for end in 1...m {
                for length in 1...16 where end - length >= 0 {
                    let start = end - length
                    let turn: Float = end == m ? 0 : 1.2 * (1 - b.boundary[region.lowerBound + end])
                    var inside: Float = 0
                    if length > 1 { for x in (start + 1)..<end { inside += max(0, b.boundary[region.lowerBound + x] - 0.5) } }
                    let c = cost[start] + (length == 1 ? 1.6 : usual(length)) + turn + 0.8 * inside + 0.2
                    if c < cost[end] { cost[end] = c; from[end] = start }
                }
            }
            var cuts = [m]
            while let last = cuts.last, last > 0 { cuts.append(from[last]) }
            cuts.reverse()
            for (a, z) in zip(cuts, cuts.dropFirst()) { spans.append((region.lowerBound + a)..<(region.lowerBound + z)) }
        }
        // What each one is: about a third of what's sung, the most repeated
        // and loudest, are its choruses.
        let voiced = spans.filter { sung[$0.lowerBound] }
        let ranked = voiced.map { (score: mean(b.chorus, $0), bars: $0.count) }.sorted { $0.score > $1.score }
        let total = ranked.reduce(0) { $0 + $1.bars }
        var bar: Float = 1, seen = 0
        for part in ranked where seen == 0 || Double(seen + part.bars / 2) <= Double(total) * 0.42 { bar = part.score; seen += part.bars }
        var parts = spans.map { s -> RemixPart in
            let kind: RemixPart.Kind = !sung[s.lowerBound] ? .instrumental : mean(b.chorus, s) >= bar ? .chorus : .verse
            return RemixPart(kind: kind, start: s.lowerBound, count: s.count)
        }
        for i in parts.indices where parts[i].kind == .instrumental {
            if parts[..<i].allSatisfy({ $0.kind == .instrumental || $0.kind == .intro }) { parts[i].kind = .intro }
            if parts[(i + 1)...].allSatisfy({ $0.kind == .instrumental }) { parts[i].kind = .outro }
        }
        // Late and quieter, with a chorus still to come: the bridge.
        if let last = parts.lastIndex(where: { $0.kind == .chorus }) {
            let sungEnergy = voiced.map { mean(b.energy, $0) }.sorted()
            let middle = sungEnergy.isEmpty ? 0 : sungEnergy[sungEnergy.count / 2]
            for i in 0..<last where parts[i].kind == .verse && parts[..<i].count(where: { $0.kind == .chorus }) >= 2 {
                if mean(b.energy, parts[i].start..<parts[i].end) < middle { parts[i].kind = .bridge }
            }
        }
        return parts
    }

    // MARK: The tune

    struct Pitch {
        static let hop = 110 // 10 ms
        /// MIDI, 0 where nothing is sung.
        var midi: [Double]
        var clear: [Float]
        var level: [Float]
    }

    /// The note sung every 10 ms (autocorrelation, the voice alone).
    static func pitch(_ x: [Float]) -> Pitch {
        let size = 1_024, shortest = Int(rate / 900), longest = Int(rate / 75)
        let frames = max(0, (x.count - size - longest) / Pitch.hop)
        var midi = [Double](repeating: 0, count: frames)
        var clear = [Float](repeating: 0, count: frames), level = clear
        var r = [Float](repeating: 0, count: longest + 2)
        x.withUnsafeBufferPointer { p in
            let base = p.baseAddress!
            for f in 0..<frames {
                let s = base + f * Pitch.hop
                var e0: Float = 0
                vDSP_svesq(s, 1, &e0, vDSP_Length(size))
                level[f] = (e0 / Float(size)).squareRoot()
                guard level[f] > 0.004 else { continue }
                var e = e0
                // Normalized: 1 when it repeats exactly.
                for lag in 1...(longest + 1) {
                    e += s[size + lag - 1] * s[size + lag - 1] - s[lag - 1] * s[lag - 1]
                    guard lag >= shortest - 1 else { continue }
                    var c: Float = 0
                    vDSP_dotpr(s, 1, s + lag, 1, &c, vDSP_Length(size))
                    r[lag] = c / max(1e-9, (e0 * max(e, 1e-9)).squareRoot())
                }
                var top: Float = 0
                for lag in shortest...longest where r[lag] > r[lag - 1] && r[lag] >= r[lag + 1] { top = max(top, r[lag]) }
                guard top > 0.6 else { continue }
                // The first peak nearly as high as the highest: not an octave down.
                for lag in shortest...longest where r[lag] > r[lag - 1] && r[lag] >= r[lag + 1] && r[lag] > top * 0.9 {
                    let a = r[lag - 1], b = r[lag], c = r[lag + 1]
                    let at = Double(lag) + Double(0.5 * (a - c) / (a - 2 * b + c))
                    midi[f] = 69 + 12 * log2(rate / at / 440)
                    clear[f] = b
                    break
                }
            }
        }
        return Pitch(midi: midi, clear: clear, level: level)
    }

    /// Runs of frames on one note.
    private static func runs(_ p: Pitch, shortest: Int) -> [(from: Int, to: Int, midi: Double)] {
        let loud = usual(p.level.filter { $0 > 0.004 }, 0.8) * 0.18
        var out: [(Int, Int, Double)] = []
        var i = 0
        let n = p.midi.count
        while i < n {
            guard p.midi[i] > 0, p.level[i] > loud, p.clear[i] > 0.75 else { i += 1; continue }
            var j = i + 1, sum = p.midi[i], count = 1.0, gap = 0
            while j < n {
                if p.midi[j] > 0, abs(p.midi[j] - sum / count) < 0.75, p.level[j] > loud {
                    sum += p.midi[j]; count += 1; gap = 0
                } else {
                    gap += 1
                    if gap > 2 { break }
                }
                j += 1
            }
            let end = j - gap
            if end - i >= shortest { out.append((i, end, sum / count)) }
            i = max(i + 1, end)
        }
        return out
    }

    /// The tune on the song's beats, in its key.
    static func notes(_ p: Pitch, beats: [TimeInterval], tuning: Double, key: Int, minor: Bool) -> [RemixNote] {
        let scale = Set(Self.scale(key, minor))
        func beat(_ t: TimeInterval) -> Double {
            var lo = 0, hi = beats.count - 2
            while lo < hi { let m = (lo + hi + 1) / 2; if beats[m] <= t { lo = m } else { hi = m - 1 } }
            return Double(lo) + (t - beats[lo]) / (beats[lo + 1] - beats[lo])
        }
        let center = Double(512) / rate
        return runs(p, shortest: 7).map { run in
            let a = beat(Double(run.from * Pitch.hop) / rate + center * 0.5)
            let b = beat(Double(run.to * Pitch.hop) / rate + center)
            let exact = run.midi - tuning
            var midi = Int(exact.rounded())
            if !scale.contains(((midi % 12) + 12) % 12) {
                // The nearest note of the key.
                midi += exact > Double(midi) ? 1 : -1
                if !scale.contains(((midi % 12) + 12) % 12) { midi += exact > Double(midi) ? 1 : -1 }
            }
            return RemixNote(beat: a, length: max(0.1, b - a), midi: midi)
        }
    }

    /// The best sung vowels: held on one note, loud and clear.
    static func chops(_ p: Pitch, beats: [TimeInterval], bars: RemixBars) -> [RemixChop] {
        let loudest = usual(p.level.filter { $0 > 0.004 }, 0.95)
        guard loudest > 0 else { return [] }
        var all = runs(p, shortest: 16).map { run -> RemixChop in
            var wobble = 0.0, clear: Float = 0, level: Float = 0
            for i in run.from..<run.to where p.midi[i] > 0 { wobble += abs(p.midi[i] - run.midi) }
            for i in run.from..<run.to { clear += p.clear[i]; level += p.level[i] }
            let n = Double(run.to - run.from)
            let time = Double(run.from * Pitch.hop) / rate
            let bar = max(0, (beats.firstIndex { $0 > time } ?? 1) - 1) / 4
            var score = Float(min(1, n / 40)) + clear / Float(n) + 0.8 * min(1, level / Float(n) / loudest) - Float(1.6 * wobble / n)
            if bar < bars.count { score += 0.35 * bars.chorus[bar] }
            return RemixChop(time: time, length: n * Double(Pitch.hop) / rate, midi: run.midi, score: score)
        }
        all.sort { $0.score > $1.score }
        return Array(all.prefix(24))
    }
}

// MARK: - Bars

/// The song bar by bar: what's sung, how loud, what comes back.
struct RemixBars {
    let count: Int
    var sing: [Float] = []
    var energy: [Float] = []
    var chorus: [Float] = []
    var boundary: [Float] = []

    init(_ f: RemixAnalyzer.Beats, times: [TimeInterval], lines: [(time: TimeInterval, text: String)]) {
        let n = f.count / 4
        count = n
        guard n > 0 else { return }
        let threshold = max(0.006, RemixAnalyzer.usual(f.voice, 0.9) * 0.22)
        var notes: [[Float]] = [], shape: [[Float]] = [], loud: [Float] = []
        for b in 0..<n {
            var chroma = [Float](repeating: 0, count: 48), bands = [Float](repeating: 0, count: 12)
            var level: Float = 0, sung = 0
            for q in 0..<4 {
                let i = b * 4 + q
                for p in 0..<12 {
                    chroma[q * 12 + p] = f.mixChroma[i * 12 + p]
                    bands[p] += f.shape[i * 12 + p] / 4
                }
                var voice: Float = 0
                for k in 0..<4 {
                    voice += f.voice[i * 4 + k] * f.voice[i * 4 + k] / 4
                    if f.voice[i * 4 + k] > threshold { sung += 1 }
                }
                level += (f.level[i] * f.level[i] + voice) / 4
            }
            let norm = max(1e-6, chroma.reduce(0) { $0 + $1 * $1 }.squareRoot())
            notes.append(chroma.map { $0 / norm })
            shape.append(bands)
            loud.append(10 * log10(max(1e-9, level)))
            sing.append(Float(sung) / 16)
        }
        for p in 0..<12 {
            let column = RemixAnalyzer.zscores(shape.map { $0[p] })
            for b in 0..<n { shape[b][p] = column[b] }
        }
        let levels = RemixAnalyzer.smooth(loud, 1)
        let sorted = levels.sorted()
        let quiet = sorted[n / 10], range = max(6, sorted[n * 9 / 10] - quiet)
        energy = levels.map { min(1, max(0, ($0 - quiet) / range)) }
        chorus = energy
        boundary = [Float](repeating: 0, count: n)
        guard n >= 8 else { return }

        var alike = [Float](repeating: 0, count: n * n)
        for x in 0..<n {
            for y in x..<n {
                let a = shape[x], b = shape[y]
                let norms = (vDSP.dot(a, a) * vDSP.dot(b, b)).squareRoot()
                let timbre = norms > 0 ? 0.5 * (1 - vDSP.dot(a, b) / norms) : 0.5
                let s = 1 - (0.65 * (1 - vDSP.dot(notes[x], notes[y])) + 0.35 * timbre)
                alike[x * n + y] = s
                alike[y * n + x] = s
            }
        }
        // Heard again elsewhere, four bars in a row.
        var runs = [Float](repeating: 0, count: n * n)
        for x in 0..<(n - 3) { for y in 0..<(n - 3) { runs[x * n + y] = (0..<4).reduce(0) { $0 + alike[(x + $1) * n + y + $1] } / 4 } }
        var repeats = [Float](repeating: 0, count: n)
        for x in 0..<n {
            var match = [Float](repeating: 0, count: n)
            for y in 0..<n where abs(x - y) >= 4 {
                for t in -3...0 where x + t >= 0 && y + t >= 0 && x + t < n - 3 && y + t < n - 3 { match[y] = max(match[y], runs[(x + t) * n + y + t]) }
            }
            for _ in 0..<3 {
                guard let top = match.indices.max(by: { match[$0] < match[$1] }), match[top] > 0 else { break }
                repeats[x] += match[top] / 3
                for z in max(0, top - 3)...min(n - 1, top + 3) { match[z] = 0 }
            }
        }
        let repeated = Self.ranks(repeats)
        let words = Self.words(lines, times: times, count: n)
        chorus = Self.ranks(RemixAnalyzer.smooth((0..<n).map { b in
            if let words { return 0.5 * words[b] + 0.25 * repeated[b] + 0.25 * energy[b] }
            return 0.5 * repeated[b] + 0.5 * energy[b]
        }, 1))
        var novelty = [Float](repeating: 0, count: n)
        for x in 2...(n - 2) {
            let w = min(4, x, n - x)
            var within: Float = 0, across: Float = 0
            for p in 0..<w {
                for q in 0..<w {
                    within += alike[(x - 1 - p) * n + x - 1 - q] + alike[(x + p) * n + x + q]
                    across += alike[(x - 1 - p) * n + x + q]
                }
            }
            novelty[x] = max(0, within / Float(2 * w * w) - across / Float(w * w)) + 0.12 * abs(energy[x] - energy[x - 1])
        }
        let peaks = novelty.sorted(by: >).prefix(4)
        let clear = max(0.02, peaks.reduce(0, +) / Float(peaks.count))
        boundary = novelty.map { min(1, $0 / clear) }
        for b in 2..<n where (sing[b] >= 0.4 && max(sing[b - 1], sing[b - 2]) < 0.15) || (b + 1 < n && sing[b - 1] >= 0.4 && max(sing[b], sing[b + 1]) < 0.12) {
            boundary[b] = max(boundary[b], 0.8)
        }
    }

    static func ranks(_ v: [Float]) -> [Float] {
        guard v.count > 1 else { return v.map { _ in 0.5 } }
        var out = v
        for (rank, i) in v.indices.sorted(by: { v[$0] < v[$1] }).enumerated() { out[i] = Float(rank) / Float(v.count - 1) }
        return out
    }

    /// Each bar's share of lines sung more than once.
    private static func words(_ lines: [(time: TimeInterval, text: String)], times: [TimeInterval], count: Int) -> [Float]? {
        let keys = lines.map { $0.text.lowercased().filter { $0.isLetter || $0.isNumber } }
        var counts: [String: Int] = [:]
        for key in keys where key.count >= 4 { counts[key, default: 0] += 1 }
        guard counts.values.reduce(0, +) >= 8, counts.values.contains(where: { $0 >= 2 }) else { return nil }
        var out = [Float](repeating: 0, count: count)
        for (i, line) in lines.enumerated() {
            let sung = counts[keys[i]] ?? 0
            guard sung >= 2 else { continue }
            let end = min(i + 1 < lines.count ? lines[i + 1].time : line.time + 4, line.time + 8)
            for b in 0..<count {
                let a = times[b * 4], z = times[b * 4 + 4]
                let shared = min(z, end) - max(a, line.time)
                if shared > 0 { out[b] += (sung >= 3 ? 1 : 0.6) * Float(shared / (z - a)) }
            }
        }
        return out.map { min(1, $0) }
    }
}
