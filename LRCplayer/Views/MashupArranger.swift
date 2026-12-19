import Accelerate
import Foundation

// MARK: - Seams

/// Where the rearranged music jumps: from sample `at` of the mashup on, it
/// plays `shift` samples further into its own song (back, when negative).
struct MashupSeam: Codable, Hashable, Sendable {
    var at: Int
    var shift: Int

    /// The two sides cross-fade mostly before the beat: the beat itself is
    /// already the new one's.
    static let fadeIn = 1_100
    static let fadeOut = 220
}

extension Array where Element == MashupSeam {
    /// The last seam begun at mashup sample `m`, its fade included (-1: none).
    @inline(__always) func index(at m: Int) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) >> 1
            if self[mid].at - MashupSeam.fadeIn <= m { low = mid + 1 } else { high = mid }
        }
        return low - 1
    }

    /// How far into its song the music is moved at mashup sample `m`.
    @inline(__always) func shift(at m: Int) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) >> 1
            if self[mid].at <= m { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? 0 : self[low - 1].shift
    }

    /// The music's own time at `time` of the mashup.
    func musicTime(_ time: TimeInterval) -> TimeInterval {
        guard !isEmpty else { return time }
        let rate = StageTrack.sampleRate
        return time + Double(shift(at: Int((time * rate).rounded()))) / rate
    }
}

// MARK: - Arranger

/// Has the music follow the vocals' song. Both songs' parts are found (where
/// each sings, its choruses, its breaks, where its sections start), then the
/// music repeats or leaves out whole bars, only where it loops back on itself
/// or turns from one section to another, so the voice meets the kind of part
/// it had in its own song: verses on verses, choruses on choruses. In order
/// wherever it can, and as few cuts as it takes.
enum MashupArranger {
    struct Side: @unchecked Sendable {
        let track: StageTrack
        /// Its lines, in its own seconds: the ones sung again are choruses.
        let lines: [(time: TimeInterval, text: String)]
    }

    struct Plan: Sendable {
        var offset: TimeInterval
        var seams: [MashupSeam]
    }

    /// `grid`: the music's beats. The vocals are heard from `offset`,
    /// `speed` seconds of their song per second, their beats on the music's.
    static func plan(vocals: Side, music: Side, grid: MashupGrid, offset: TimeInterval, speed: Double) -> Plan? {
        let period = grid.period
        guard period > 0.25, period < 1.5, speed > 0 else { return nil }
        let rate = StageTrack.sampleRate
        let bar = 4 * period

        // The music, bar by bar from its first downbeat.
        let first = grid.beat(atOrAfter: 0)
        let musicLength = Double(music.track.count) / rate
        let beatCount = Int(((musicLength - first) / period).rounded(.down)) - 1
        guard beatCount >= 64 else { return nil }
        let musicTimes = (0...beatCount).map { first + Double($0) * period }
        let musicBeats = Features(Audio(music.track), times: musicTimes)
        let downbeats = downbeat(musicBeats)
        let firstBar = musicTimes[downbeats.phase]
        var m = Bars(musicBeats, times: musicTimes, from: downbeats.phase, lines: music.lines)
        guard m.count >= 16 else { return nil }
        m.derive()

        // The vocals' song, cut where the music's beats fall on it: from
        // two bars before the music's bar `low`, the first heard whole.
        let vocalsLength = Double(vocals.track.count) / rate
        let low = Int(((offset - firstBar) / bar).rounded(.up))
        let high = Int(((offset + vocalsLength / speed - firstBar) / bar).rounded(.down)) - 1
        guard high - low >= 15 else { return nil }
        let vocalTimes = (0...((high - low + 5) * 4)).map { n in
            (firstBar + Double(low * 4 - 8 + n) * period - offset) * speed
        }
        let vocalBeats = Features(Audio(vocals.track), times: vocalTimes)
        // Its bars' first beats on the music's: a beat or two either way
        // where both songs' bars are clear and they fall elsewhere.
        var beatShifts = [0]
        let theirs = downbeat(vocalBeats)
        if downbeats.margin >= 0.25, theirs.margin >= 0.25 {
            switch theirs.phase {
            case 1: beatShifts = [-1]
            case 2: beatShifts = [-2, 2]
            case 3: beatShifts = [1]
            default: break
            }
        }

        let moves = Self.jumps(m, Self.distances(m))
        var best: (cost: Float, offset: TimeInterval, bars: [Int])?
        for beats in beatShifts {
            // Bar `i` heard over the music's bar `low + i`.
            var v = Bars(vocalBeats, times: vocalTimes, from: 8 - beats, lines: vocals.lines)
            v.derive()
            guard v.count >= 16, let firstSung = v.firstSung, let lastSung = v.lastSung else { continue }
            // The vocals as they are, or a bar or two either way.
            for shift in -2...2 {
                let entry = firstSung + low + shift
                let end = lastSung + low + shift
                guard shift == 0 || entry >= 0, end >= max(0, entry) + 4,
                      let path = Self.path(v, m, jumps: moves, vocalBar: -(low + shift), end: end) else { continue }
                let cost = path.cost + 0.8 * Float(abs(shift))
                if cost < best?.cost ?? .infinity {
                    best = (cost, offset + Double(beats) * period + Double(shift) * bar, path.bars)
                }
            }
        }
        guard let best else { return nil }

        var seams: [MashupSeam] = []
        var previous = 0
        for k in 1..<best.bars.count where best.bars[k] != best.bars[k - 1] + 1 {
            let at = Int(((firstBar + Double(k) * bar) * rate).rounded())
            var shift = Int((Double(best.bars[k] - k) * bar * rate).rounded())
            shift += refine(music.track, at: at, from: previous, to: shift)
            seams.append(MashupSeam(at: at, shift: shift))
            previous = shift
        }
        return Plan(offset: best.offset, seams: seams)
    }

    // MARK: Path

    private struct Jump {
        let to: Int
        let cost: Float
    }

    /// How badly the music's bar `j` fits under the vocals' song's bar `i`.
    private static func mismatch(_ v: Bars, _ i: Int, _ m: Bars, _ j: Int) -> Float {
        guard i >= 0, i < v.count else { return 0 }
        let sung = v.sing[i], sang = m.sing[j]
        // Singing over a part made without a voice clashes most.
        var cost = 1.6 * max(0, sung - sang) + 0.7 * max(0, sang - sung)
        cost += abs(v.energy[i] - m.energy[j])
        cost += 1.2 * abs(v.chorus[i] - m.chorus[j])
        cost += 0.6 * abs(v.boundary[i] - m.boundary[j])
        return cost
    }

    /// The music's bar under each of the mashup's, from bar 0 (the music's
    /// own first) to `end`, the vocals' bar `k + vocalBar` above bar `k`.
    private static func path(_ v: Bars, _ m: Bars, jumps: [[Jump]], vocalBar: Int, end: Int) -> (cost: Float, bars: [Int])? {
        let n = m.count
        let steps = end + 1
        var cost = [Float](repeating: .infinity, count: n)
        var next = cost
        var back = [Int32](repeating: -1, count: steps * n)
        cost[0] = mismatch(v, vocalBar, m, 0)
        for k in 1..<steps {
            for j in 0..<n { next[j] = .infinity }
            for j in 0..<n where cost[j] < .infinity {
                let here = cost[j]
                if j + 1 < n, here < next[j + 1] {
                    next[j + 1] = here
                    back[k * n + j + 1] = Int32(j)
                }
                for jump in jumps[j] where here + jump.cost < next[jump.to] {
                    next[jump.to] = here + jump.cost
                    back[k * n + jump.to] = Int32(j)
                }
            }
            let i = k + vocalBar
            for j in 0..<n where next[j] < .infinity { next[j] += mismatch(v, i, m, j) }
            swap(&cost, &next)
        }
        // The voice done, the music ends about as it did after its own.
        let outro = Float(m.lastSung.map { min(16, max(1, n - 1 - $0)) } ?? 4)
        var best = (j: -1, cost: Float.infinity)
        for j in 0..<n where cost[j] < .infinity {
            let total = cost[j] + 0.5 * abs(Float(n - 1 - j) - outro)
            if total < best.cost { best = (j, total) }
        }
        guard best.j >= 0 else { return nil }
        var bars = [Int](repeating: 0, count: steps)
        var j = best.j
        for k in stride(from: steps - 1, through: 0, by: -1) {
            bars[k] = j
            if k > 0 { j = Int(back[k * n + j]) }
        }
        return (best.cost, bars)
    }

    /// Where the music can go instead of its next bar, unheard: a bar after
    /// one that sounds like the bar just played (a loop played once more or
    /// once less), or from one section's end to another's start.
    private static func jumps(_ m: Bars, _ distance: [Float]) -> [[Jump]] {
        let n = m.count
        var apart: [Float] = []
        for x in 0..<n {
            for y in (x + 2)..<max(x + 2, n) { apart.append(distance[x * n + y]) }
        }
        apart.sort()
        let typical = apart.isEmpty ? 0.1 : apart[Int(Double(apart.count) * 0.05)]
        let close = min(0.22, max(0.06, typical * 1.4))
        var all = [[Jump]](repeating: [], count: n)
        for j in 0..<n {
            let next = j + 1
            let turn: Float = next < n ? m.boundary[next] : 1
            var options: [Jump] = []
            var others: [Jump] = []
            for to in 1..<n where to != next {
                let a = distance[j * n + to - 1]
                let b = j >= 1 && to >= 2 ? distance[(j - 1) * n + to - 2] : a
                var seam = 0.7 * a + 0.3 * b
                var fits = seam <= close
                if turn >= 0.55, m.boundary[to] >= 0.55 {
                    seam = min(seam, 0.22 + 0.4 * (1 - min(turn, m.boundary[to])))
                    fits = true
                }
                // Phrases of four bars kept whole where it can.
                let gap = abs(to - next)
                let meter: Float = gap % 4 == 0 ? 0 : gap % 2 == 0 ? 0.7 : 1.6
                let jump = Jump(to: to, cost: 3.5 + 7 * seam + meter)
                if fits { options.append(jump) } else if next >= n { others.append(jump) }
            }
            // Its very end: it has to go somewhere.
            if options.isEmpty { options = Array(others.sorted { $0.cost < $1.cost }.prefix(4)) }
            all[j] = Array(options.sorted { $0.cost < $1.cost }.prefix(24))
        }
        return all
    }

    /// How different two of the music's bars sound, without the voice.
    private static func distances(_ m: Bars) -> [Float] {
        let n = m.count
        var distance = [Float](repeating: 0, count: n * n)
        for x in 0..<n {
            for y in x..<n {
                let d = 0.6 * (1 - dot(m.chroma[x], m.chroma[y])) + 0.3 * timbre(m.shape[x], m.shape[y])
                    + 0.1 * min(1, abs(m.loud[x] - m.loud[y]) / 6)
                distance[x * n + y] = d
                distance[y * n + x] = d
            }
        }
        return distance
    }

    /// Which of the first four beats starts the bars: chords change there,
    /// and the kick drum lands on it (and two beats later). `margin`: how
    /// much it stands out from the next best.
    private static func downbeat(_ f: Features) -> (phase: Int, margin: Float) {
        let n = f.count
        guard n >= 16 else { return (0, 0) }
        var change = [Float](repeating: 0, count: n)
        for i in 1..<n {
            var same: Float = 0
            for p in 0..<12 { same += f.chroma[i * 12 + p] * f.chroma[(i - 1) * 12 + p] }
            change[i] = 1 - same
        }
        let harmony = zscores(change)
        let kick = zscores(f.low)
        var scores = [Float](repeating: 0, count: 4)
        for phase in 0..<4 {
            var score: Float = 0
            var count = 0
            var i = phase
            while i < n {
                score += harmony[i] + 0.3 * (kick[i] + (i + 2 < n ? kick[i + 2] : 0))
                count += 1
                i += 4
            }
            scores[phase] = count > 0 ? score / Float(count) : -.infinity
        }
        let ranked = scores.indices.sorted { scores[$0] > scores[$1] }
        return (ranked[0], scores[ranked[0]] - scores[ranked[1]])
    }

    /// A few milliseconds either way, where the beats on both sides of a
    /// seam meet best (a song's tempo isn't always perfectly steady).
    private static func refine(_ track: StageTrack, at: Int, from before: Int, to after: Int) -> Int {
        let hop = 32
        let span = 40
        let length = 512
        func onsets(_ center: Int, extra: Int) -> [Float] {
            let start = center - length * hop / 2 - (extra + 1) * hop
            let count = length + 2 * extra + 1
            var energy = [Float](repeating: 0, count: count)
            for h in 0..<count {
                var sum: Float = 0
                for s in 0..<hop {
                    let p = start + h * hop + s
                    guard p >= 0, p < track.count else { continue }
                    let x = track.left[p] + track.right[p] - track.vocalsLeft[p] - track.vocalsRight[p]
                    sum += x * x
                }
                energy[h] = log(1e-7 + sum)
            }
            return (1..<count).map { max(0, energy[$0] - energy[$0 - 1]) }
        }
        let a = onsets(at + before, extra: 0)
        let b = onsets(at + after, extra: span)
        func similarity(_ lag: Int) -> Float {
            var ab: Float = 0, aa: Float = 0, bb: Float = 0
            let meanA = a.reduce(0, +) / Float(length)
            var meanB: Float = 0
            for h in 0..<length { meanB += b[h + span + lag] }
            meanB /= Float(length)
            for h in 0..<length {
                let x = a[h] - meanA, y = b[h + span + lag] - meanB
                ab += x * y
                aa += x * x
                bb += y * y
            }
            return aa > 0 && bb > 0 ? ab / (aa * bb).squareRoot() : 0
        }
        let still = similarity(0)
        var best = (lag: 0, score: still)
        for lag in -span...span where lag != 0 {
            let score = similarity(lag)
            if score > best.score { best = (lag, score) }
        }
        guard best.score > 0.3, best.score > still + 0.05 else { return 0 }
        return best.lag * hop
    }

    // MARK: Math

    fileprivate static func dot(_ a: [Float], _ b: [Float]) -> Float {
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(min(a.count, b.count)))
        return result
    }

    fileprivate static func normalized(_ v: [Float]) -> [Float] {
        let norm = dot(v, v).squareRoot()
        return norm > 0 ? v.map { $0 / norm } : v
    }

    /// 0 (alike) to 1, between two spectra's shapes.
    fileprivate static func timbre(_ a: [Float], _ b: [Float]) -> Float {
        let norms = (dot(a, a) * dot(b, b)).squareRoot()
        guard norms > 0 else { return 0.5 }
        return 0.5 * (1 - dot(a, b) / norms)
    }

    fileprivate static func zscores(_ v: [Float]) -> [Float] {
        guard !v.isEmpty else { return v }
        let mean = v.reduce(0, +) / Float(v.count)
        let deviation = (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(v.count)).squareRoot()
        return v.map { deviation > 0 ? ($0 - mean) / deviation : 0 }
    }

    /// Each value's place among the others, 0 to 1.
    fileprivate static func ranks(_ v: [Float]) -> [Float] {
        guard v.count > 1 else { return v.map { _ in 0.5 } }
        var out = [Float](repeating: 0, count: v.count)
        for (rank, index) in v.indices.sorted(by: { v[$0] < v[$1] }).enumerated() {
            out[index] = Float(rank) / Float(v.count - 1)
        }
        return out
    }

    fileprivate static func smoothed(_ v: [Float]) -> [Float] {
        v.indices.map { i in
            let lo = max(0, i - 1), hi = min(v.count - 1, i + 1)
            return v[lo...hi].reduce(0, +) / Float(hi - lo + 1)
        }
    }
}

// MARK: - Sound

/// A song a quarter as fine (11 kHz, mono): plenty for its notes and sound.
private struct Audio {
    static let factor = 4
    static let rate = StageTrack.sampleRate / Double(factor)

    let mix: [Float]
    let voice: [Float]
    /// The mix without the voice.
    let music: [Float]

    init(_ track: StageTrack) {
        let taps = Self.filter
        let n = max(0, (track.count - taps.count) / Self.factor + 1)
        mix = Self.downsample(track.left, track.right, n, taps)
        voice = Self.downsample(track.vocalsLeft, track.vocalsRight, n, taps)
        var music = mix
        vDSP.subtract(mix, voice, result: &music)
        self.music = music
    }

    private static func downsample(_ a: UnsafeMutablePointer<Float>, _ b: UnsafeMutablePointer<Float>, _ n: Int, _ taps: [Float]) -> [Float] {
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        var other = out
        vDSP_desamp(a, vDSP_Stride(factor), taps, &out, vDSP_Length(n), vDSP_Length(taps.count))
        vDSP_desamp(b, vDSP_Stride(factor), taps, &other, vDSP_Length(n), vDSP_Length(taps.count))
        out.withUnsafeMutableBufferPointer { left in
            other.withUnsafeBufferPointer { right in
                var half: Float = 0.5
                vDSP_vasm(left.baseAddress!, 1, right.baseAddress!, 1, &half, left.baseAddress!, 1, vDSP_Length(n))
            }
        }
        return out
    }

    /// Low-pass under the new Nyquist.
    private static let filter: [Float] = {
        let count = 32
        let cutoff = 4_800 / StageTrack.sampleRate
        let taps = (0..<count).map { i -> Float in
            let x = Double(i) - Double(count - 1) / 2
            let sinc = sin(2 * .pi * cutoff * x) / (.pi * x)
            let phase = Double(i) / Double(count - 1)
            let window = 0.42 - 0.5 * cos(2 * .pi * phase) + 0.08 * cos(4 * .pi * phase)
            return Float(sinc * window)
        }
        let sum = taps.reduce(0, +)
        return taps.map { $0 / sum }
    }()

    static func rms(_ signal: [Float], _ a: Int, _ b: Int) -> Float {
        let from = max(0, a), to = min(signal.count, b)
        guard to > from else { return 0 }
        var result: Float = 0
        signal.withUnsafeBufferPointer { vDSP_rmsqv($0.baseAddress! + from, 1, &result, vDSP_Length(to - from)) }
        return result
    }
}

/// A frame's power spectrum.
private final class Spectrum {
    let size: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let window: [Float]
    private let real: UnsafeMutablePointer<Float>
    private let imaginary: UnsafeMutablePointer<Float>
    private var frame: [Float]
    private(set) var power: [Float]

    init(size: Int) {
        self.size = size
        log2n = vDSP_Length(log2(Double(size)).rounded())
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        real = .allocate(capacity: size / 2)
        imaginary = .allocate(capacity: size / 2)
        frame = [Float](repeating: 0, count: size)
        power = [Float](repeating: 0, count: size / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        real.deallocate()
        imaginary.deallocate()
    }

    /// `signal` from `start` (silence outside it).
    func analyze(_ signal: [Float], from start: Int) {
        for i in 0..<size {
            let k = start + i
            frame[i] = k >= 0 && k < signal.count ? signal[k] * window[i] : 0
        }
        let half = size / 2
        frame.withUnsafeBufferPointer { samples in
            samples.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { pairs in
                var split = DSPSplitComplex(realp: real, imagp: imaginary)
                vDSP_ctoz(pairs, 2, &split, 1, vDSP_Length(half))
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                power.withUnsafeMutableBufferPointer { out in
                    vDSP_zvmags(&split, 1, out.baseAddress!, 1, vDSP_Length(half))
                }
            }
        }
        // The first bin holds both ends of the spectrum.
        power[0] = 0
    }
}

/// What each beat sounds like.
private struct Features {
    let count: Int
    /// 12 per beat, unit length: the notes of the music alone, then with the voice.
    var chroma: [Float]
    var mixChroma: [Float]
    /// The spectrum's shape, 12 bands (log, their mean taken out).
    var shape: [Float]
    /// The music alone, dB.
    var loud: [Float]
    /// Its low end right at the beat (kick drums), log.
    var low: [Float]
    /// The voice's level each quarter of the beat.
    var voice: [Float]

    /// Pitch class of each of 4096 points' bins (-1 outside 55 Hz…4.2 kHz).
    private static let pitches: [Int] = (0..<2048).map { k in
        let f = Double(k) * Audio.rate / 4_096
        guard f >= 55, f <= 4_200 else { return -1 }
        let midi = Int((69 + 12 * log2(f / 440)).rounded())
        return ((midi % 12) + 12) % 12
    }

    /// Band of each bin, 12 from 60 Hz to 5 kHz.
    private static let bands: [Int] = (0..<2048).map { k in
        let f = Double(k) * Audio.rate / 4_096
        guard f >= 60, f < 5_000 else { return -1 }
        return min(11, Int(12 * log(f / 60) / log(5_000 / 60)))
    }

    /// `times`: where each beat starts, and where the last one ends.
    init(_ audio: Audio, times: [TimeInterval]) {
        let n = max(0, times.count - 1)
        count = n
        chroma = [Float](repeating: 0, count: n * 12)
        mixChroma = chroma
        shape = chroma
        loud = [Float](repeating: -120, count: n)
        low = [Float](repeating: 0, count: n)
        voice = [Float](repeating: 0, count: n * 4)
        let large = Spectrum(size: 4_096)
        let small = Spectrum(size: 1_024)
        for i in 0..<n {
            let start = times[i] * Audio.rate
            let end = times[i + 1] * Audio.rate
            let center = Int(((start + end) / 2).rounded())
            large.analyze(audio.music, from: center - 2_048)
            Self.fold(large.power, into: &chroma, at: i * 12)
            Self.shape(large.power, into: &shape, at: i * 12)
            large.analyze(audio.mix, from: center - 2_048)
            Self.fold(large.power, into: &mixChroma, at: i * 12)
            small.analyze(audio.music, from: Int(start) - 64)
            var energy: Float = 0
            for k in 4...14 { energy += small.power[k] }
            low[i] = log(1e-9 + energy)
            let a = Int(start), b = Int(end)
            loud[i] = 20 * log10(max(1e-6, Audio.rms(audio.music, a, b)))
            for q in 0..<4 {
                voice[i * 4 + q] = Audio.rms(audio.voice, a + (b - a) * q / 4, a + (b - a) * (q + 1) / 4)
            }
        }
    }

    private static func fold(_ power: [Float], into out: inout [Float], at base: Int) {
        for k in 1..<pitches.count where pitches[k] >= 0 { out[base + pitches[k]] += power[k].squareRoot() }
        var norm: Float = 0
        for p in 0..<12 {
            let x = out[base + p].squareRoot()
            out[base + p] = x
            norm += x * x
        }
        norm = norm.squareRoot()
        if norm > 0 { for p in 0..<12 { out[base + p] /= norm } }
    }

    private static func shape(_ power: [Float], into out: inout [Float], at base: Int) {
        for k in 1..<bands.count where bands[k] >= 0 { out[base + bands[k]] += power[k] }
        var mean: Float = 0
        for b in 0..<12 {
            out[base + b] = log10(1e-10 + out[base + b])
            mean += out[base + b]
        }
        mean /= 12
        for b in 0..<12 { out[base + b] -= mean }
    }
}

/// A song's bars, and the part each one plays in it.
private struct Bars {
    let count: Int
    /// 48 each (four beats' notes), unit length.
    var chroma: [[Float]] = []
    var mixChroma: [[Float]] = []
    /// 12 each, each band against its usual level.
    var shape: [[Float]] = []
    var loud: [Float] = []
    /// How much of the bar is sung, 0 to 1.
    var sing: [Float] = []
    /// How much of it is lines sung more than once (nil: no lyrics to tell).
    var lyric: [Float]?
    /// 0 to 1 against the rest of the song.
    var energy: [Float] = []
    var chorus: [Float] = []
    /// How much a new section starts with it, 0 to 1.
    var boundary: [Float] = []
    var firstSung: Int?
    var lastSung: Int?

    init(_ f: Features, times: [TimeInterval], from start: Int, lines: [(time: TimeInterval, text: String)]) {
        count = max(0, (f.count - start) / 4)
        // Sung: a quarter of its usual level, or more.
        let levels = f.voice.sorted()
        let usual = levels.isEmpty ? 0 : levels[min(levels.count - 1, Int(Double(levels.count) * 0.9))]
        let threshold = max(0.008, usual * 0.25)
        for b in 0..<count {
            var notes = [Float](repeating: 0, count: 48)
            var mixNotes = notes
            var spectrum = [Float](repeating: 0, count: 12)
            var level: Float = 0
            var sung = 0
            for q in 0..<4 {
                let i = start + 4 * b + q
                for p in 0..<12 {
                    notes[q * 12 + p] = f.chroma[i * 12 + p]
                    mixNotes[q * 12 + p] = f.mixChroma[i * 12 + p]
                    spectrum[p] += f.shape[i * 12 + p] / 4
                }
                level += f.loud[i] / 4
                for k in 0..<4 where f.voice[i * 4 + k] > threshold { sung += 1 }
            }
            chroma.append(MashupArranger.normalized(notes))
            mixChroma.append(MashupArranger.normalized(mixNotes))
            shape.append(spectrum)
            loud.append(level)
            sing.append(Float(sung) / 16)
        }
        if count > 1 {
            for p in 0..<12 {
                let column = MashupArranger.zscores(shape.map { $0[p] })
                for b in 0..<count { shape[b][p] = column[b] }
            }
        }
        lyric = Self.repeated(lines, times: times, from: start, count: count)
        firstSung = sing.firstIndex { $0 >= 0.25 }
        lastSung = sing.lastIndex { $0 >= 0.25 }
    }

    /// Each bar's share of lines sung again (three times or more: surely a chorus).
    private static func repeated(_ lines: [(time: TimeInterval, text: String)], times: [TimeInterval], from start: Int, count: Int) -> [Float]? {
        let keys = lines.map { $0.text.lowercased().filter { $0.isLetter || $0.isNumber } }
        var counts: [String: Int] = [:]
        for key in keys where key.count >= 4 { counts[key, default: 0] += 1 }
        guard counts.values.reduce(0, +) >= 8, counts.values.contains(where: { $0 >= 2 }) else { return nil }
        var out = [Float](repeating: 0, count: count)
        for (index, line) in lines.enumerated() {
            let sung = counts[keys[index]] ?? 0
            guard sung >= 2 else { continue }
            let weight: Float = sung >= 3 ? 1 : 0.6
            let next = index + 1 < lines.count ? lines[index + 1].time : line.time + 4
            let end = min(next, line.time + 8)
            for b in 0..<count {
                let a = times[start + 4 * b], z = times[start + 4 * b + 4]
                let overlap = min(z, end) - max(a, line.time)
                if overlap > 0 { out[b] += weight * Float(overlap / (z - a)) }
            }
        }
        return out.map { min(1, $0) }
    }

    /// How loud, how repeated, and where sections start.
    mutating func derive() {
        let n = count
        guard n >= 8 else { return }
        // 0 to 1 over its usual range, at least 6 dB: a song as loud all
        // along stays about level.
        let levels = MashupArranger.smoothed(loud)
        let sorted = levels.sorted()
        let quiet = sorted[n / 10], loudest = sorted[n * 9 / 10]
        let range = max(6, loudest - quiet)
        energy = levels.map { min(1, max(0, ($0 - quiet) / range)) }
        // How alike two bars are: their notes with the voice, and their sound.
        var similar = [Float](repeating: 0, count: n * n)
        for x in 0..<n {
            for y in x..<n {
                let s = 1 - (0.65 * (1 - MashupArranger.dot(mixChroma[x], mixChroma[y])) + 0.35 * MashupArranger.timbre(shape[x], shape[y]))
                similar[x * n + y] = s
                similar[y * n + x] = s
            }
        }
        // Four bars in a row alike, from (x, y).
        var runs = [Float](repeating: 0, count: n * n)
        for x in 0..<(n - 3) {
            for y in 0..<(n - 3) {
                var total: Float = 0
                for t in 0..<4 { total += similar[(x + t) * n + y + t] }
                runs[x * n + y] = total / 4
            }
        }
        // Heard again elsewhere: the three best places, apart.
        var repetition = [Float](repeating: 0, count: n)
        for x in 0..<n {
            var match = [Float](repeating: 0, count: n)
            for y in 0..<n where abs(x - y) >= 4 {
                var best: Float = 0
                for t in -3...0 {
                    let a = x + t, b = y + t
                    if a >= 0, b >= 0, a < n - 3, b < n - 3 { best = max(best, runs[a * n + b]) }
                }
                match[y] = best
            }
            var total: Float = 0
            for _ in 0..<3 {
                guard let top = match.indices.max(by: { match[$0] < match[$1] }), match[top] > 0 else { break }
                total += match[top]
                for z in max(0, top - 3)...min(n - 1, top + 3) { match[z] = 0 }
            }
            repetition[x] = total / 3
        }
        let repeats = MashupArranger.ranks(repetition)
        chorus = MashupArranger.ranks(MashupArranger.smoothed((0..<n).map { b in
            if let lyric { return 0.5 * lyric[b] + 0.3 * repeats[b] + 0.2 * energy[b] }
            return 0.6 * repeats[b] + 0.4 * energy[b]
        }))
        // Sections: alike within, different across (not right at its ends,
        // too little to compare).
        var novelty = [Float](repeating: 0, count: n)
        for x in 2...(n - 2) {
            let w = min(4, x, n - x)
            var within: Float = 0, across: Float = 0
            for p in 0..<w {
                for q in 0..<w {
                    within += similar[(x - 1 - p) * n + x - 1 - q] + similar[(x + p) * n + x + q]
                    across += similar[(x - 1 - p) * n + x + q]
                }
            }
            let cells = Float(w * w)
            novelty[x] = max(0, within / (2 * cells) - across / cells)
        }
        // Against its clearest few, so one doesn't dwarf the others.
        let peaks = novelty.sorted(by: >).prefix(3)
        let clear = max(0.02, peaks.reduce(0, +) / Float(max(1, peaks.count)))
        boundary = novelty.map { min(1, $0 / clear) }
        // The voice coming in starts a section too.
        for b in 2..<n where sing[b] >= 0.4 && max(sing[b - 1], sing[b - 2]) < 0.15 {
            boundary[b] = max(boundary[b], 0.8)
        }
    }
}
