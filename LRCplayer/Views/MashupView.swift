import Accelerate
import CoreAudio
import AVFoundation
import os
import Synchronization
import SwiftUI
import UIKit

// MARK: - Vocals

/// The vocals as they're heard in the mashup: the song's own, or redone at
/// another tempo or key (rendered ahead, much faster than they play).
final class MashupVocals: @unchecked Sendable {
    let track: StageTrack
    /// Song seconds per second heard.
    let speed: Double
    let semitones: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    /// Samples heard.
    let count: Int
    let isRedone: Bool
    /// Where the redoing reads the song: its separation is wanted there.
    let reading = Atomic<Int>(0)
    private let rendered = Atomic<Int>(0)
    private let job = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(track: StageTrack, speed: Double, semitones: Int) {
        self.track = track
        let redone = abs(speed - 1) > 0.001 || semitones != 0
        self.speed = redone ? speed : 1
        self.semitones = semitones
        isRedone = redone
        if redone {
            count = Int((Double(track.count) / speed).rounded(.up))
            // Made on the main thread: no time spent zeroing them.
            left = StageTrack.zeroed(count)
            right = StageTrack.zeroed(count)
        } else {
            count = track.count
            left = track.vocalsLeft
            right = track.vocalsRight
        }
    }

    deinit {
        cancel()
        if isRedone {
            free(left)
            free(right)
        }
    }

    var isComplete: Bool { isRedone ? rendered.load(ordering: .acquiring) >= count : track.isComplete }

    /// Ready to be heard at `index`; nothing to hear outside the vocals.
    @inline(__always) func isReady(_ index: Int) -> Bool {
        guard index >= 0, index < count else { return true }
        return isRedone ? index < rendered.load(ordering: .acquiring) : track.isReady(sample: index)
    }

    /// Redoes the vocals at their tempo and key, as fast as the separation
    /// gets there.
    func start() {
        guard isRedone else { return }
        job.withLock { job in
            guard job == nil else { return }
            job = Task.detached(priority: .userInitiated) { [weak self] in
                guard let renderer = self.flatMap(Renderer.init) else { return }
                while !Task.isCancelled {
                    guard let step = self?.render(with: renderer) else { return }
                    switch step {
                    case .done: return
                    case .rendered: continue
                    case .waiting: try? await Task.sleep(for: .milliseconds(40))
                    }
                }
            }
        }
    }

    func cancel() {
        job.withLock { $0?.cancel() }
    }

    private enum Step { case rendered, waiting, done }

    private func render(with renderer: Renderer) -> Step {
        let done = rendered.load(ordering: .relaxed)
        guard done < count else { return .done }
        let from = renderer.cursor.value
        reading.store(from, ordering: .relaxed)
        // What the next frames read, with the stretcher's own look-ahead.
        let to = from + Int(Double(Renderer.frames) * speed) + 32_768
        guard Self.isSeparated(track, from), Self.isSeparated(track, to) else { return .waiting }
        renderer.setSpeed(speed)
        guard let status = try? renderer.engine.renderOffline(AVAudioFrameCount(Renderer.frames), to: renderer.buffer),
              status == .success, let channels = renderer.buffer.floatChannelData else { return .done }
        let n = min(Int(renderer.buffer.frameLength), count - done)
        (left + done).update(from: channels[0], count: n)
        (right + done).update(from: channels[1], count: n)
        rendered.store(done + n, ordering: .releasing)
        return .rendered
    }

    private static func isSeparated(_ track: StageTrack, _ sample: Int) -> Bool {
        sample >= track.count || track.isReady(sample: max(0, sample))
    }

    private final class Cursor: @unchecked Sendable {
        var value = 0
    }

    /// Time and pitch done offline: no latency to make up for. The unit
    /// rounds its speed to the nearest 1/512 (up to 17 ms off every 30
    /// seconds): the speed goes from one of these to the next, block after
    /// block, so that what's read never strays from what's asked for.
    private final class Renderer {
        static let frames = 1024
        private static let step = 512.0
        let engine = AVAudioEngine()
        private let pitch = AVAudioUnitTimePitch()
        /// Song samples asked for since the start, less those read.
        private var behind = 0.0

        func setSpeed(_ speed: Double) {
            let wanted = speed * Double(Self.frames) + behind
            let rate = max(1, (wanted / Double(Self.frames) * Self.step).rounded()) / Self.step
            behind = wanted - rate * Double(Self.frames)
            pitch.rate = Float(rate)
        }
        let buffer: AVAudioPCMBuffer
        let cursor = Cursor()

        init?(_ vocals: MashupVocals) {
            let format = AVAudioFormat(standardFormatWithSampleRate: StageTrack.sampleRate, channels: 2)!
            let track = vocals.track
            let cursor = cursor
            let source = AVAudioSourceNode(format: format) { _, _, frameCount, buffers in
                let list = UnsafeMutableAudioBufferListPointer(buffers)
                guard list.count >= 2,
                      let outL = list[0].mData?.assumingMemoryBound(to: Float.self),
                      let outR = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let frames = Int(frameCount)
                let start = cursor.value
                for i in 0..<frames {
                    let c = start + i
                    if c >= 0, c < track.count {
                        outL[i] = track.vocalsLeft[c]
                        outR[i] = track.vocalsRight[c]
                    } else {
                        outL[i] = 0
                        outR[i] = 0
                    }
                }
                cursor.value = start + frames
                return noErr
            }
            pitch.rate = Float(vocals.speed)
            pitch.pitch = Float(vocals.semitones * 100)
            engine.attach(source)
            engine.attach(pitch)
            engine.connect(source, to: pitch, format: format)
            engine.connect(pitch, to: engine.mainMixerNode, format: format)
            do {
                try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: AVAudioFrameCount(Self.frames))
                try engine.start()
            } catch {
                return nil
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(Self.frames)) else { return nil }
            self.buffer = buffer
        }
    }
}

// MARK: - Tempo

/// A song's beats, fitted over the whole song: the analysis' tempo is close,
/// but a mashup needs it exact or the two songs drift apart.
struct MashupGrid: Sendable {
    var bpm: Double
    /// A beat, in seconds.
    var offset: TimeInterval

    var period: TimeInterval { 60 / bpm }

    func beat(atOrAfter time: TimeInterval) -> TimeInterval {
        offset + ((time - offset) / period).rounded(.up) * period
    }

    func beat(atOrBefore time: TimeInterval) -> TimeInterval {
        offset + ((time - offset) / period).rounded(.down) * period
    }

    func nearest(_ time: TimeInterval) -> TimeInterval {
        offset + ((time - offset) / period).rounded() * period
    }

    private static let hop = 256
    private static let bins = 64

    static func fit(_ track: StageTrack, around bpm: Double) -> MashupGrid? {
        guard bpm > 0 else { return nil }
        let frames = track.count / hop
        let rate = StageTrack.sampleRate / Double(hop)
        guard Double(frames) / rate > 20 else { return nil }
        // How much louder each frame gets: where the beats hit.
        var energy = [Float](repeating: 0, count: frames)
        var mono = [Float](repeating: 0, count: hop)
        for i in 0..<frames {
            vDSP_vadd(track.left + i * hop, 1, track.right + i * hop, 1, &mono, 1, vDSP_Length(hop))
            var e: Float = 0
            vDSP_svesq(mono, 1, &e, vDSP_Length(hop))
            energy[i] = log(1 + 1000 * e / Float(hop))
        }
        var onset = [Float](repeating: 0, count: frames)
        for i in 1..<frames { onset[i] = max(0, energy[i] - energy[i - 1]) }
        let radius = Int(rate)
        var prefix = [Float](repeating: 0, count: frames + 1)
        for i in 0..<frames { prefix[i + 1] = prefix[i] + onset[i] }
        var flux = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            let lo = max(0, i - radius), hi = min(frames, i + radius + 1)
            flux[i] = max(0, onset[i] - (prefix[hi] - prefix[lo]) / Float(hi - lo))
        }

        // First on 40 seconds mid-song, then on the whole of it, ever finer.
        let base = rate * 60 / bpm
        let window = min(frames, Int(rate * 40))
        let start = max(0, min(frames - window, Int(Double(frames) * 0.4) - window / 2))
        var best = (period: base, score: Float(-1), phase: 0.0)
        func consider(_ period: Double, _ range: Range<Int>) {
            let (score, phase) = fold(flux, period: period, range: range)
            if score > best.score { best = (period, score, phase) }
        }
        let coarse = 1 / (Double(window) / base) * 0.5
        var period = base * 0.97
        while period <= base * 1.03 {
            consider(period, start..<(start + window))
            period += coarse
        }
        let around = best.period
        best.score = -1
        let fine = 1 / (Double(frames) / base) * 0.25
        for k in -8...8 { consider(around + Double(k) * fine * 2, 0..<frames) }
        let closer = best.period
        for k in -4...4 { consider(closer + Double(k) * fine * 0.5, 0..<frames) }
        // Most songs sit on a whole number of beats per minute.
        let fitted = rate * 60 / best.period
        let whole = fitted.rounded()
        if abs(whole - fitted) < 0.08 {
            let period = rate * 60 / whole
            let (score, phase) = fold(flux, period: period, range: 0..<frames)
            if score >= best.score * 0.97 { best = (period, score, phase) }
        }
        return MashupGrid(bpm: rate * 60 / best.period, offset: best.phase / rate)
    }

    /// Onsets folded over one beat: how much lands on the strongest phase.
    private static func fold(_ flux: [Float], period: Double, range: Range<Int>) -> (Float, Double) {
        var histogram = [Float](repeating: 0, count: bins)
        let scale = Double(bins) / period
        for i in range {
            let position = Double(i) * scale
            let bin = Int(position.truncatingRemainder(dividingBy: Double(bins)))
            histogram[min(bins - 1, bin)] += flux[i]
        }
        var best: Float = -1
        var at = 0
        for b in 0..<bins {
            let score = histogram[b] + 0.5 * (histogram[(b + bins - 1) % bins] + histogram[(b + 1) % bins])
            if score > best {
                best = score
                at = b
            }
        }
        return (best, (Double(at) + 0.5) / scale)
    }
}

// MARK: - Stage

/// Plays one song's music under another's vocals, both from memory. Where
/// either isn't separated yet, it waits.
final class MashupStage: @unchecked Sendable {
    struct Mix {
        var music: StageTrack?
        var vocals: MashupVocals?
        /// Where the vocals' first sample is heard.
        var offset = 0
        var vocalsGain: Float = 1
        var musicGain: Float = 1
        var length = 0
        var generation = 0
        /// Where the music, rearranged, jumps elsewhere in its song.
        var seams: [MashupSeam] = []

        @inline(__always) func music(_ m: Int) -> (Float, Float) {
            guard let music else { return (0, 0) }
            guard !seams.isEmpty else { return instrumental(music, m) }
            let index = seams.index(at: m)
            guard index >= 0 else { return instrumental(music, m) }
            let seam = seams[index]
            let now = instrumental(music, m + seam.shift)
            let into = m - (seam.at - MashupSeam.fadeIn)
            let span = MashupSeam.fadeIn + MashupSeam.fadeOut
            guard into < span else { return now }
            // Across the seam: the bar it leaves fades as the one it goes to comes in.
            let before = instrumental(music, m + (index > 0 ? seams[index - 1].shift : 0))
            let w = 0.5 - 0.5 * cos(Float(into) / Float(span) * .pi)
            return (before.0 + (now.0 - before.0) * w, before.1 + (now.1 - before.1) * w)
        }

        @inline(__always) private func instrumental(_ music: StageTrack, _ m: Int) -> (Float, Float) {
            guard m >= 0, m < music.count else { return (0, 0) }
            return ((music.left[m] - music.vocalsLeft[m]) * musicGain, (music.right[m] - music.vocalsRight[m]) * musicGain)
        }

        /// Both sides of a seam it's cross-fading over, else where it is.
        @inline(__always) private func musicReady(_ music: StageTrack, at m: Int) -> Bool {
            let index = seams.index(at: m)
            let now = index >= 0 ? seams[index].shift : 0
            let before = index > 0 ? seams[index - 1].shift : 0
            func ready(_ p: Int) -> Bool { p < 0 || p >= music.count || music.isReady(sample: p) }
            return ready(m + now) && ready(m + before)
        }

        /// The last sample of the mashup the music plays.
        var musicEnd: Int {
            guard let music else { return 0 }
            return music.count - (seams.last?.shift ?? 0)
        }

        @inline(__always) func vocals(_ m: Int) -> (Float, Float) {
            guard let vocals else { return (0, 0) }
            let v = m - offset
            guard v >= 0, v < vocals.count else { return (0, 0) }
            return (vocals.left[v] * vocalsGain, vocals.right[v] * vocalsGain)
        }

        func isReady(from m: Int, to end: Int) -> Bool {
            if let music, !seams.isEmpty {
                // Rearranged: where each end is taken from in its song.
                if m < musicEnd, !music.isComplete {
                    guard musicReady(music, at: max(0, m)), musicReady(music, at: end) else { return false }
                }
            } else if let music, m < music.count {
                guard music.isReady(sample: max(0, m)), end >= music.count || music.isReady(sample: end) else { return false }
            }
            if let vocals {
                guard vocals.isReady(m - offset), vocals.isReady(end - offset) else { return false }
            }
            return true
        }

        /// The whole mashup, or samples `from`..<`to` of it faded in and
        /// out over `fadeIn` and `fadeOut` samples, to an AAC file.
        func export(to url: URL, from start: Int = 0, to stop: Int? = nil, fadeIn: Int = 0, fadeOut: Int = 0, progress: (Double) -> Void) throws {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: StageTrack.sampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let chunk = 32_768
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)),
                  let channels = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
            let first = max(0, min(start, length))
            let end = max(first, min(stop ?? length, length))
            var m = first
            var step = 0
            while m < end {
                if Task.isCancelled { throw CancellationError() }
                let n = min(chunk, end - m)
                for i in 0..<n {
                    let (ml, mr) = music(m + i)
                    let (vl, vr) = vocals(m + i)
                    var left = MashupStage.limit(ml + vl)
                    var right = MashupStage.limit(mr + vr)
                    let fromStart = m + i - first
                    let toEnd = end - (m + i)
                    if fromStart < fadeIn || toEnd < fadeOut {
                        // Sine curves: smoother to the ear than straight lines.
                        let a = fromStart < fadeIn ? sin(Float(fromStart) / Float(fadeIn) * .pi / 2) : 1
                        let b = toEnd < fadeOut ? sin(Float(toEnd) / Float(fadeOut) * .pi / 2) : 1
                        left *= a * b
                        right *= a * b
                    }
                    channels[0][i] = left
                    channels[1][i] = right
                }
                buffer.frameLength = AVAudioFrameCount(n)
                try file.write(from: buffer)
                m += n
                step += 1
                if step % 8 == 0 { progress(Double(m - first) / Double(max(1, end - first))) }
            }
        }
    }

    /// Two loud songs add up: past -2 dB, peaks are rounded off.
    @inline(__always) static func limit(_ x: Float) -> Float {
        let a = abs(x)
        guard a > 0.8 else { return x }
        let y = 0.8 + 0.2 * tanh((a - 0.8) / 0.2)
        return x < 0 ? -y : y
    }

    private static let fade = 512

    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var configurationObserver: NSObjectProtocol?
    private let pending = OSAllocatedUnfairLock<Mix?>(initialState: nil)
    // Main thread only.
    private(set) var current = Mix()
    private var generation = 0
    /// Kept until the audio thread is done with them.
    private var retired: [(object: AnyObject, generation: Int)] = []
    private var latency: TimeInterval = 0
    // Audio thread only.
    private var mix = Mix()
    private var previous: Mix?
    private var crossfade = 0
    /// The music rearranged under the playhead: it cross-fades too.
    private var fadesMusic = false
    private var crossfadeLength = 1
    private var fadeIn = 0
    private var cursor = 0

    private let playing = Atomic<Bool>(false)
    private let waiting = Atomic<Bool>(false)
    private let seekTarget = Atomic<Int>(-1)
    private let position = Atomic<Int>(0)
    private let stamp = Atomic<UInt64>(0)
    /// The last mix the audio thread switched to completely.
    private let settled = Atomic<Int>(0)

    deinit {
        stop()
    }

    var isPlaying: Bool { playing.load(ordering: .relaxed) }
    var isWaiting: Bool { waiting.load(ordering: .relaxed) }

    /// What's heard now, between two renders too.
    var time: TimeInterval {
        let rendered = Double(position.load(ordering: .relaxed)) / StageTrack.sampleRate
        guard isPlaying, !isWaiting else { return rendered }
        let elapsed = CACurrentMediaTime() - Double(bitPattern: stamp.load(ordering: .relaxed))
        return max(0, rendered - latency + min(max(elapsed, 0), 0.1))
    }

    func update(_ change: Mix) {
        generation += 1
        var change = change
        change.generation = generation
        let new = change
        // Freed here, never on the audio thread.
        if let old = current.music, old !== new.music { retired.append((old, generation)) }
        if let old = current.vocals, old !== new.vocals { retired.append((old, generation)) }
        current = new
        if engine.isRunning {
            pending.withLock { $0 = new }
        } else {
            // Nothing's rendering: it changes at once.
            pending.withLock { $0 = nil }
            mix = new
            previous = nil
            crossfade = 0
            settled.store(generation, ordering: .releasing)
        }
        prune()
    }

    func prune() {
        let done = settled.load(ordering: .acquiring)
        retired.removeAll { $0.generation <= done }
    }

    func play() {
        if position.load(ordering: .relaxed) >= current.length { seek(to: 0) }
        playing.store(true, ordering: .relaxed)
        if node == nil {
            let format = AVAudioFormat(standardFormatWithSampleRate: StageTrack.sampleRate, channels: 2)!
            let node = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, buffers in
                let list = UnsafeMutableAudioBufferListPointer(buffers)
                guard list.count >= 2,
                      let outL = list[0].mData?.assumingMemoryBound(to: Float.self),
                      let outR = list[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                self.render(Int(frameCount), outL, outR)
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            self.node = node
            // Headphones coming or going stop the engine: it starts again.
            configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                guard let self, self.node != nil, self.isPlaying, !self.engine.isRunning else { return }
                try? self.engine.start()
            }
            engine.prepare()
        }
        let session = AVAudioSession.sharedInstance()
        latency = session.outputLatency + session.ioBufferDuration
        if !engine.isRunning { try? engine.start() }
    }

    /// Stops where it's heard, not where it's rendered ahead.
    func pause() {
        let heard = time
        let wasPlaying = playing.exchange(false, ordering: .relaxed)
        if engine.isRunning { engine.pause() }
        if wasPlaying { seek(to: heard) }
    }

    func seek(to time: TimeInterval) {
        let sample = min(max(0, current.length - 1), max(0, Int(time * StageTrack.sampleRate)))
        seekTarget.store(sample, ordering: .relaxed)
        position.store(sample, ordering: .relaxed)
        stamp.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
    }

    func stop() {
        playing.store(false, ordering: .relaxed)
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop()
        if let node { engine.detach(node) }
        node = nil
    }

    private func render(_ frames: Int, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>) {
        outL.update(repeating: 0, count: frames)
        outR.update(repeating: 0, count: frames)
        if let next = pending.withLockIfAvailable({ value -> Mix? in
            defer { value = nil }
            return value
        }) ?? nil {
            // Vocals moved or redone: the old ones fade into the new.
            let rearranged = next.seams != mix.seams
            if next.vocals !== mix.vocals || next.offset != mix.offset || rearranged {
                previous = mix
                fadesMusic = rearranged
                // A song's music switched gently, vocals in a blink.
                crossfadeLength = rearranged ? 8_192 : Self.fade
                crossfade = crossfadeLength
            }
            mix = next
        }
        let seek = seekTarget.exchange(-1, ordering: .relaxed)
        if seek >= 0 {
            cursor = seek
            fadeIn = Self.fade
            previous = nil
            crossfade = 0
        }
        defer {
            position.store(cursor, ordering: .relaxed)
            stamp.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        }
        guard playing.load(ordering: .relaxed) else { return }
        guard mix.isReady(from: cursor, to: cursor + frames - 1) else {
            waiting.store(true, ordering: .relaxed)
            return
        }
        waiting.store(false, ordering: .relaxed)
        for i in 0..<frames {
            let m = cursor + i
            var (l, r) = mix.music(m)
            var (vl, vr) = mix.vocals(m)
            if crossfade > 0, let previous {
                let w = Float(crossfade) / Float(crossfadeLength)
                let (pl, pr) = previous.vocals(m)
                vl += (pl - vl) * w
                vr += (pr - vr) * w
                if fadesMusic {
                    let (ml, mr) = previous.music(m)
                    l += (ml - l) * w
                    r += (mr - r) * w
                }
                crossfade -= 1
            }
            l += vl
            r += vr
            if fadeIn > 0 {
                let g = 1 - Float(fadeIn) / Float(Self.fade)
                l *= g
                r *= g
                fadeIn -= 1
            }
            outL[i] = Self.limit(l)
            outR[i] = Self.limit(r)
        }
        if crossfade == 0 {
            previous = nil
            settled.store(mix.generation, ordering: .releasing)
        }
        cursor += frames
        if cursor >= mix.length { playing.store(false, ordering: .relaxed) }
    }
}

// MARK: - Songs

/// One song of the mashup: decoded, separated, measured.
@MainActor
@Observable
final class MashupSide {
    nonisolated static let barsPerSecond = 10.0
    nonisolated static let hop = 4410

    let song: Song
    private(set) var track: StageTrack?
    private(set) var job: SeparationJob?
    var failed = false
    var profile: AutoMixProfile?
    var profileLoaded = false
    /// The beats, once fitted.
    private(set) var grid: MashupGrid?
    private(set) var gridLoaded = false
    var lyrics: LRCLyrics?
    /// The original's loudness, before it's separated.
    private(set) var mixBars: [Float] = []
    /// -1 where not separated yet.
    private(set) var vocalBars: [Float] = []
    private(set) var musicBars: [Float] = []
    /// Where the singing starts, in the song's seconds.
    private(set) var onset: TimeInterval?
    private(set) var noVoice = false
    /// How loud the singing is, once enough of it is separated.
    private(set) var voiceLevel: Float?

    @ObservationIgnored var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var vocalRMS: [Float] = []
    @ObservationIgnored private var pendingBars: [Int] = []
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var fitting = false

    init(song: Song) {
        self.song = song
    }

    var duration: TimeInterval { track.map { Double($0.count) / StageTrack.sampleRate } ?? song.duration }

    func attach(_ track: StageTrack, job: SeparationJob?) {
        self.track = track
        self.job = job
        let bars = (track.count + Self.hop - 1) / Self.hop
        vocalBars = [Float](repeating: -1, count: bars)
        musicBars = vocalBars
        vocalRMS = vocalBars
        pendingBars = Array(0..<bars)
        tasks.append(Task {
            let bars = await Task.detached(priority: .userInitiated) { Self.mixBars(track) }.value
            if self.track === track { mixBars = bars }
        })
        refresh()
    }

    func cancel() {
        tasks.forEach { $0.cancel() }
        tasks = []
    }

    /// Fits the beats once both the song and its tempo are known.
    func fitGrid(then done: @escaping () -> Void) {
        guard !gridLoaded, !fitting, let track, profileLoaded else { return }
        guard let bpm = profile?.bpm, bpm > 0 else {
            gridLoaded = true
            done()
            return
        }
        fitting = true
        tasks.append(Task {
            let grid = await Task.detached(priority: .userInitiated) { MashupGrid.fit(track, around: bpm) }.value
            fitting = false
            guard !Task.isCancelled else { return }
            self.grid = grid
            gridLoaded = true
            done()
        })
    }

    /// Measures what's been separated since last time.
    func refresh() {
        guard let track, !refreshing, !pendingBars.isEmpty else { return }
        let ready = pendingBars.filter { i in
            let start = i * Self.hop
            let end = min(track.count, start + Self.hop) - 1
            return track.isReady(sample: start) && track.isReady(sample: end)
        }
        guard !ready.isEmpty else { return }
        refreshing = true
        Task {
            let values = await Task.detached(priority: .userInitiated) { Self.stemBars(track, ready) }.value
            refreshing = false
            guard self.track === track else { return }
            var vocal = vocalBars
            var music = musicBars
            for value in values {
                vocal[value.index] = value.vocals
                music[value.index] = value.music
                vocalRMS[value.index] = value.rms
            }
            vocalBars = vocal
            musicBars = music
            let done = Set(ready)
            pendingBars.removeAll(where: done.contains)
            listenForVoice()
        }
    }

    /// The first moment sung (a few tenths in a row clearly heard), and how
    /// loud the singing is.
    private func listenForVoice() {
        var prefix = 0
        while prefix < vocalRMS.count, vocalRMS[prefix] >= 0 { prefix += 1 }
        if onset == nil, !noVoice {
            var run = 0
            for i in 0..<prefix {
                if vocalRMS[i] > 0.03 {
                    run += 1
                    if run == 3 {
                        onset = max(0, Double(i - 2) / Self.barsPerSecond)
                        break
                    }
                } else {
                    run = 0
                }
            }
            if onset == nil, prefix == vocalRMS.count { noVoice = true }
        }
        if voiceLevel == nil {
            let voiced = vocalRMS.filter { $0 > 0.03 }
            if voiced.count >= 40 || (prefix == vocalRMS.count && !voiced.isEmpty) {
                voiceLevel = (voiced.reduce(0) { $0 + $1 * $1 } / Float(voiced.count)).squareRoot()
            }
        }
    }

    /// No vocals heard as far as the song's been separated, past where a
    /// song usually starts singing.
    var seemsInstrumental: Bool {
        guard onset == nil else { return false }
        if noVoice { return true }
        var prefix = 0
        while prefix < vocalRMS.count, vocalRMS[prefix] >= 0 { prefix += 1 }
        return Double(prefix) / Self.barsPerSecond > 75
    }

    nonisolated static func level(_ rms: Float) -> Float {
        let db = 20 * log10(max(rms, 1e-5))
        return min(1, max(0.05, (db + 46) / 40))
    }

    nonisolated private static func mixBars(_ track: StageTrack) -> [Float] {
        let bars = (track.count + hop - 1) / hop
        return (0..<bars).map { i in
            let start = i * hop
            let n = min(hop, track.count - start)
            var l: Float = 0
            var r: Float = 0
            vDSP_rmsqv(track.left + start, 1, &l, vDSP_Length(n))
            vDSP_rmsqv(track.right + start, 1, &r, vDSP_Length(n))
            return level((l + r) / 2)
        }
    }

    nonisolated private static func stemBars(_ track: StageTrack, _ indices: [Int]) -> [(index: Int, vocals: Float, music: Float, rms: Float)] {
        var scratch = [Float](repeating: 0, count: hop)
        return indices.map { i in
            let start = i * hop
            let n = min(hop, track.count - start)
            var vl: Float = 0
            var vr: Float = 0
            var ml: Float = 0
            var mr: Float = 0
            vDSP_rmsqv(track.vocalsLeft + start, 1, &vl, vDSP_Length(n))
            vDSP_rmsqv(track.vocalsRight + start, 1, &vr, vDSP_Length(n))
            scratch.withUnsafeMutableBufferPointer { buffer in
                let out = buffer.baseAddress!
                vDSP_vsub(track.vocalsLeft + start, 1, track.left + start, 1, out, 1, vDSP_Length(n))
                vDSP_rmsqv(out, 1, &ml, vDSP_Length(n))
                vDSP_vsub(track.vocalsRight + start, 1, track.right + start, 1, out, 1, vDSP_Length(n))
                vDSP_rmsqv(out, 1, &mr, vDSP_Length(n))
            }
            let vocals = (vl + vr) / 2
            return (i, level(vocals), level((ml + mr) / 2), vocals)
        }
    }
}

/// Whether the separation is needed now (to line the songs up, or where
/// they're heard), read by the separation between two windows.
final class MashupUrgency: Sendable {
    let hurry = Atomic<Bool>(true)
}

/// The playhead and the line sung, for the few views that follow them.
@MainActor
@Observable
final class MashupClock {
    var time: TimeInterval = 0
    var line: String?
    var lineIndex: Int?
}

// MARK: - Model

@MainActor
@Observable
final class MashupModel: ClipPlayer {
    enum Role: Identifiable, Hashable {
        case vocals, music
        var id: Self { self }
        var symbol: String { self == .vocals ? "music.mic" : "music.quarternote.3" }
    }

    static let recentKey = "mashupRecent"
    private static let savedKey = "mashupLast"
    private static let sampleRate = StageTrack.sampleRate

    let songs: [Song]
    let clock = MashupClock()
    private(set) var vocals: MashupSide?
    private(set) var music: MashupSide?
    /// Where the vocals' first moment is heard, in seconds of the mashup.
    private(set) var offset: TimeInterval = 0
    /// Song seconds per second heard, for the vocals.
    private(set) var speed: Double = 1
    private(set) var tempoMatch = true
    private(set) var semitones = 0
    private(set) var balance: Double = 0
    private(set) var duration: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var isWaiting = false
    private(set) var isAdjusting = false
    private(set) var separation: Double?
    private(set) var exportProgress: Double?
    private(set) var canExport = false
    private(set) var swapTurn = 0
    private(set) var diceTurn = 0
    /// Mashups kept to come back to, the last changed first.
    private(set) var drafts: [MashupDraft] = []
    /// The draft on screen: kept up to date as it changes.
    private(set) var draftID: UUID?
    private(set) var draftTurn = 0
    private(set) var alignTurn = 0
    private(set) var vocalsColor = Color.white
    private(set) var musicColor = Color.white
    private(set) var vocalsBackdrop = Color.black
    private(set) var musicBackdrop = Color.black
    /// Where it starts and ends once in the library (nil: its very start
    /// or end), in seconds of the mashup.
    private(set) var trimStart: TimeInterval?
    private(set) var trimEnd: TimeInterval?
    /// Being added to the library: how far along.
    private(set) var libraryProgress: Double?
    private(set) var libraryTurn = 0
    /// A word for a moment under the playhead ("Added to…").
    private(set) var notice: String?
    /// The music rearranged around the vocals' verses and choruses (nil: as it is).
    private(set) var seams: [MashupSeam]?
    /// Its sections being found.
    private(set) var isArranging = false
    private(set) var arrangeTurn = 0

    @ObservationIgnored private let stage = MashupStage()
    @ObservationIgnored private let interruptions = StageInterruptions()
    /// Asked to be rearranged, done once both songs are separated.
    @ObservationIgnored private var wantsArrangement = false
    @ObservationIgnored private var arrangeTask: Task<Void, Never>?
    /// Where the vocals were before, and where the arrangement put them.
    @ObservationIgnored private var beforeArrangement: (offset: TimeInterval, manual: Bool, arranged: TimeInterval)?
    /// The seams heard now (the new ones wait for the vocals at their new tempo).
    @ObservationIgnored private var stageSeams: [MashupSeam] = []
    @ObservationIgnored private let urgency = MashupUrgency()
    @ObservationIgnored private var colorTask: Task<Void, Never>?
    @ObservationIgnored private var source: MashupVocals?
    /// A new tempo or key, swapped in once it's ready where it's playing.
    @ObservationIgnored private var pendingChange: (source: MashupVocals, offset: TimeInterval)?
    @ObservationIgnored private var separationTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var libraryTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    /// The vocals were placed by hand: left where they are.
    @ObservationIgnored private var manual = false
    @ObservationIgnored private var aligned = false
    @ObservationIgnored private var leveled = false
    @ObservationIgnored private var autoLevel: Float = 1
    @ObservationIgnored private var resumesPlayer = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var hasPlayed = false
    @ObservationIgnored private var ticks = 0
    @ObservationIgnored private var slideMark: Int?

    @ObservationIgnored private let byID: [UUID: Song]
    /// The library mashup it was opened from, if any.
    @ObservationIgnored let editing: Song?

    init(songs: [Song], editing: Song? = nil) {
        // The stage holds up to 25 minutes.
        self.songs = songs.filter { $0.duration < 1_440 }
        byID = Dictionary(self.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.editing = editing
    }

    // MARK: Lifecycle

    func start() {
        interruptions.watch { [weak self] in self?.pausePlayback() }
        if timer == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = 0.01
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
        guard !started else { return }
        started = true
        drafts = MashupDrafts.load()
        if let origin = editing?.mashup, let first = byID[origin.vocals], let second = byID[origin.music] {
            // Back on the stage as it was added.
            let settings = origin.settings
            tempoMatch = settings.tempoMatch
            semitones = settings.semitones
            balance = settings.balance
            offset = settings.offset
            manual = settings.manual
            aligned = true
            draftID = drafts.first { $0.vocals == first.id && $0.music == second.id && $0.settings.matches(settings) }?.id
            trimStart = settings.trimStart
            trimEnd = settings.trimEnd
            seams = settings.seams
            setSides(vocals: first, music: second)
        } else if let data = UserDefaults.standard.data(forKey: Self.savedKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data),
           let first = byID[saved.vocals], let second = byID[saved.music] {
            tempoMatch = saved.tempoMatch
            semitones = saved.semitones
            balance = saved.balance
            offset = saved.offset
            manual = saved.manual
            aligned = true
            draftID = drafts.first { $0.id == saved.draft && $0.vocals == first.id && $0.music == second.id }?.id
            trimStart = saved.trimStart
            trimEnd = saved.trimEnd
            seams = saved.seams
            setSides(vocals: first, music: second)
        } else if let pair = surprisePair() {
            setSides(vocals: pair.vocals, music: pair.music)
        }
    }

    /// Leaving: everything stops, and the music comes back if it was playing.
    func close() {
        save()
        interruptions.stop()
        stage.stop()
        isPlaying = false
        timer?.invalidate()
        timer = nil
        separationTask?.cancel()
        keepProgress(of: [vocals, music].compactMap(\.self))
        exportTask?.cancel()
        arrangeTask?.cancel()
        source?.cancel()
        pendingChange?.source.cancel()
        vocals?.cancel()
        music?.cancel()
        VocalSeparator.releaseModel()
        if resumesPlayer {
            resumesPlayer = false
            AppModel.shared.playerVM.togglePlayPause()
        }
    }

    // MARK: Songs

    func choose(_ song: Song, as role: Role) {
        let ids = [song.id] + MusicTilesGame.recentIDs(from: UserDefaults.standard.string(forKey: Self.recentKey) ?? "").filter { $0 != song.id }
        UserDefaults.standard.set(ids.prefix(6).map(\.uuidString).joined(separator: "\n"), forKey: Self.recentKey)
        let other = role == .vocals ? music?.song : vocals?.song
        if other?.id == song.id {
            swapRoles()
            return
        }
        guard let partner = other ?? surprisePair()?.music else { return }
        dropArrangement()
        manual = false
        aligned = false
        trimStart = nil
        trimEnd = nil
        draftID = nil
        if role == .vocals { semitones = 0 }
        if role == .vocals {
            setSides(vocals: song, music: partner)
        } else {
            setSides(vocals: partner, music: song)
        }
        save()
    }

    func swapRoles() {
        guard let first = vocals, let second = music else { return }
        dropArrangement()
        manual = false
        aligned = false
        draftID = nil
        semitones = 0
        trimStart = nil
        trimEnd = nil
        swapTurn += 1
        setSides(vocals: second.song, music: first.song)
        save()
    }

    /// Two songs that should go well together: close tempos, already
    /// separated if possible, lyrics to show.
    func surprise() {
        guard let pair = surprisePair() else { return }
        dropArrangement()
        manual = false
        aligned = false
        draftID = nil
        semitones = 0
        tempoMatch = true
        balance = 0
        trimStart = nil
        trimEnd = nil
        diceTurn += 1
        setSides(vocals: pair.vocals, music: pair.music)
        save()
    }

    /// The songs the dice gave lately: left out of the next throws.
    private static let diceKey = "mashupDiceRecent"

    private func surprisePair() -> (vocals: Song, music: Song)? {
        let pool = songs.filter { $0.duration >= 45 && $0.duration <= 900 }
        let all = pool.count >= 2 ? pool : songs
        guard all.count >= 2 else { return nil }
        // Chance first: no song the dice gave lately, nor the ones on screen.
        let memory = max(0, min(24, all.count - 6))
        var recent = Set(MusicTilesGame.recentIDs(from: UserDefaults.standard.string(forKey: Self.diceKey) ?? "").prefix(memory))
        if let id = vocals?.song.id { recent.insert(id) }
        if let id = music?.song.id { recent.insert(id) }
        let fresh = all.filter { !recent.contains($0.id) }
        let candidates = Array((fresh.count >= 2 ? fresh : all).shuffled().prefix(50))
        let tempos = LibrarySoundAnalysis.storedProfiles()
        let separated = Set(candidates.filter { VocalsCache.contains($0.id) }.map(\.id))
        let current = Set([vocals?.song.id, music?.song.id].compactMap { $0 })
        var best: (vocals: Song, music: Song, score: Double)?
        for first in candidates {
            for second in candidates where second.id != first.id {
                if current.count == 2, current.contains(first.id), current.contains(second.id) { continue }
                // Mostly luck; a good match only tips the balance.
                var score = Double.random(in: 0...3)
                if first.lrcFilePath != nil { score += 1 }
                if first.artist != second.artist { score += 0.5 }
                if separated.contains(first.id) { score += 0.25 }
                if separated.contains(second.id) { score += 0.25 }
                if let a = tempos[first.id]?.bpm, a > 0, let b = tempos[second.id]?.bpm, b > 0 {
                    let gap = abs(Self.fold(b / a) - 1)
                    score += gap < 0.05 ? 1.5 : gap < 0.15 ? 0.75 : 0
                }
                if score > best?.score ?? -1 { best = (first, second, score) }
            }
        }
        guard let best else { return nil }
        let kept = [best.vocals.id, best.music.id] + MusicTilesGame.recentIDs(from: UserDefaults.standard.string(forKey: Self.diceKey) ?? "")
            .filter { $0 != best.vocals.id && $0 != best.music.id }
        UserDefaults.standard.set(kept.prefix(24).map(\.uuidString).joined(separator: "\n"), forKey: Self.diceKey)
        return (best.vocals, best.music)
    }

    private func setSides(vocals first: Song, music second: Song) {
        pause()
        hasPlayed = false
        let reuse = [vocals, music].compactMap { $0 }
        let newVocals = reuse.first { $0.song.id == first.id } ?? MashupSide(song: first)
        let newMusic = reuse.first { $0.song.id == second.id } ?? MashupSide(song: second)
        let dropped = reuse.filter { $0 !== newVocals && $0 !== newMusic }
        for side in dropped { side.cancel() }
        keepProgress(of: dropped)
        vocals = newVocals
        music = newMusic
        leveled = false
        autoLevel = 1
        if !aligned { offset = 0 }
        updateColors()
        for side in [newVocals, newMusic] where side.track == nil && side.tasks.isEmpty { load(side) }
        restartSeparation()
        rebuildSource(force: true)
        pushMix()
        stage.seek(to: 0)
        clock.time = 0
        tryAutoAlign()
        keepStems()
    }

    /// What's separated of songs left halfway is kept, once their
    /// separation has stopped: next time it goes on from there.
    private func keepProgress(of sides: [MashupSide]) {
        let jobs = sides.compactMap(\.job).filter { !$0.isDone }
        guard !jobs.isEmpty else { return }
        let task = separationTask
        Task.detached(priority: .utility) {
            await task?.value
            for job in jobs { job.keepProgress() }
        }
    }

    /// The songs of the drafts, of the mashups in the library and of the one
    /// on screen keep their separated sound: back to them, no waiting.
    private func keepStems() {
        KeptStems.update(onScreen: [vocals, music].compactMap { $0?.song.id }, mashups: drafts)
    }

    /// The two songs last on screen.
    static var lastSongs: [UUID] {
        guard let data = UserDefaults.standard.data(forKey: savedKey),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        return [saved.vocals, saved.music]
    }

    private func load(_ side: MashupSide) {
        let song = side.song
        let url = song.isMediaLibraryItem ? song.fileURL : song.playableFileURL
        let id = song.id
        side.tasks.append(Task { [weak self, weak side] in
            let prepared = await Task.detached(priority: .userInitiated) { () -> (StageTrack, SeparationJob?)? in
                guard let track = await StageTrack.load(url), !Task.isCancelled else { return nil }
                if VocalsCache.load(id, into: track) {
                    track.markAllReady()
                    return (track, nil)
                }
                // Left halfway last time: on from there.
                if VocalsCache.loadPart(id, into: track), track.isComplete {
                    VocalsCache.save(track, for: id)
                    return (track, nil)
                }
                return (track, SeparationJob(track: track, id: id))
            }.value
            guard let side, !Task.isCancelled else { return }
            guard let prepared else {
                side.failed = true
                return
            }
            side.attach(prepared.0, job: prepared.1)
            self?.loaded(side)
        })
        side.tasks.append(Task { [weak self, weak side] in
            let profile = await AutoMixAnalyzer.shared.profile(for: song)
            guard let side, !Task.isCancelled else { return }
            side.profile = profile
            side.profileLoaded = true
            self?.analyzed(side)
        })
        if let lyricsURL = AppModel.shared.libraryService.resolvedLyricsURL(for: song) {
            side.tasks.append(Task { [weak side] in
                let lyrics = await Task.detached(priority: .utility) { LRCParser.parse(url: lyricsURL) }.value
                guard let lyrics, lyrics.hasTimedLyrics else { return }
                side?.lyrics = LyricsMarks.forGames(lyrics, songID: id).lyrics
            })
        }
    }

    private func loaded(_ side: MashupSide) {
        guard side === vocals || side === music else { return }
        restartSeparation()
        pushMix()
        prepare(side)
    }

    private func analyzed(_ side: MashupSide) {
        guard side === vocals || side === music else { return }
        prepare(side)
    }

    /// Once both songs' beats are known, the vocals are set to the music's
    /// tempo and lined up.
    private func prepare(_ side: MashupSide) {
        side.fitGrid { [weak self, weak side] in
            guard let self, let side, side === vocals || side === music else { return }
            rebuildSource(force: false)
            pushMix()
            tryAutoAlign()
        }
    }

    /// Both songs separated taking turns, each where it's wanted first.
    private func restartSeparation() {
        let jobs = [vocals?.job, music?.job].compactMap { $0 }.filter { !$0.isDone }
        let previous = separationTask
        previous?.cancel()
        guard !jobs.isEmpty else {
            separationTask = nil
            return
        }
        let urgency = urgency
        separationTask = Task.detached(priority: .userInitiated) { [weak self] in
            // Never two at once on the same song.
            await previous?.value
            guard !Task.isCancelled else { return }
            let finished = await VocalSeparator.separate(jobs, hurry: { urgency.hurry.load(ordering: .relaxed) }) {}
            if !finished, !Task.isCancelled { await self?.separationFailed() }
        }
    }

    private func separationFailed() {
        if vocals?.track?.isComplete == false { vocals?.failed = true }
        if music?.track?.isComplete == false { music?.failed = true }
    }

    // MARK: Vocals

    /// The two tempos, the vocals' folded to the nearest octave of the music's.
    var tempos: (vocals: Double, music: Double)? {
        guard let a = vocals?.grid?.bpm, let b = music?.grid?.bpm else { return nil }
        return (b / Self.fold(b / a), b)
    }

    /// How much faster the vocals play to match the music, if not too far.
    var tempoRatio: Double? {
        guard let tempos else { return nil }
        let ratio = tempos.music / tempos.vocals
        return (0.8...1.25).contains(ratio) ? ratio : nil
    }

    /// A few pairs at the same tempo, vocals with lyrics first: some luck in
    /// it, so the list changes.
    func fittingPairs() -> [(first: Song, second: Song)] {
        let tempos = LibrarySoundAnalysis.storedProfiles()
        let pool = songs.filter { !$0.isMade && $0.duration >= 45 && $0.duration <= 900 && (tempos[$0.id]?.bpm ?? 0) > 0 }
        let voices = pool.filter { $0.lrcFilePath != nil }.shuffled().prefix(40)
        var pairs: [(first: Song, second: Song)] = []
        var used = Set<UUID>()
        for voice in voices where pairs.count < 4 && !used.contains(voice.id) {
            guard let partner = matches(for: voice).first(where: { $0.artist != voice.artist && !used.contains($0.id) }) else { continue }
            pairs.append((voice, partner))
            used.formUnion([voice.id, partner.id])
        }
        return pairs
    }

    /// Both sides at once.
    func choosePair(vocals: Song, music: Song) {
        choose(music, as: .music)
        choose(vocals, as: .vocals)
    }

    /// Songs at the same tempo as a song (or double, or half), closest
    /// first, those with lyrics and from another artist ahead: up to six.
    func matches(for song: Song, limit: Int = 40) -> [Song] {
        let tempos = LibrarySoundAnalysis.storedProfiles()
        guard let bpm = tempos[song.id]?.bpm, bpm > 0 else { return [] }
        let scored: [(Song, Double)] = songs.compactMap { other in
            guard other.id != song.id, !other.isMade, other.duration >= 45, other.duration <= 900,
                  let other_bpm = tempos[other.id]?.bpm, other_bpm > 0 else { return nil }
            let gap = abs(Self.fold(other_bpm / bpm) - 1)
            guard gap < 0.06 else { return nil }
            var score = gap * 10
            if other.artist == song.artist { score += 0.3 }
            if other.lrcFilePath == nil { score += 0.2 }
            return (other, score + Double.random(in: 0...0.25))
        }
        return scored.sorted { $0.1 < $1.1 }.prefix(limit).map(\.0)
    }

    private static func fold(_ ratio: Double) -> Double {
        var ratio = ratio
        while ratio > 1.41 { ratio /= 2 }
        while ratio < 0.71 { ratio *= 2 }
        return ratio
    }

    private var targetSpeed: Double {
        // Rearranged, the songs must not drift apart even slightly.
        guard tempoMatch, let ratio = tempoRatio, abs(ratio - 1) > (seams == nil ? 0.004 : Self.exactTempo) else { return 1 }
        return ratio
    }

    private static let exactTempo = 0.0005

    var isTempoMatched: Bool { tempoMatch && tempoRatio != nil }

    func setTempoMatch(_ on: Bool) {
        // Rearranged for one tempo only.
        if !on { dropArrangement() }
        tempoMatch = on
        rebuildSource(force: false)
        pushMix()
        save()
    }

    func setSemitones(_ value: Int) {
        semitones = min(6, max(-6, value))
        rebuildSource(force: false)
        pushMix()
        save()
    }

    func setBalance(_ value: Double) {
        balance = abs(value) < 0.06 ? 0 : value
        pushMix()
    }

    /// The slider let go.
    func endBalance() {
        save()
    }

    /// The vocals at the tempo and key asked for. While playing, a redone
    /// version takes over once it's ready where it's heard.
    private func rebuildSource(force: Bool) {
        guard let track = vocals?.track, vocals?.gridLoaded == true, music?.gridLoaded == true else {
            source?.cancel()
            source = nil
            pendingChange?.source.cancel()
            pendingChange = nil
            isAdjusting = false
            return
        }
        let newSpeed = targetSpeed
        let wanted = pendingChange?.source ?? source
        if !force, let wanted, wanted.track === track, abs(wanted.speed - newSpeed) < 0.0001, wanted.semitones == semitones { return }
        let new = MashupVocals(track: track, speed: newSpeed, semitones: semitones)
        new.start()
        var newOffset = offset
        if let source, source.track === track, abs(source.speed - newSpeed) > 0.0001 {
            // What's sung under the playhead stays there (or the first line).
            let t = stage.time
            var songTime = (t - offset) * source.speed
            var heard = t
            if songTime < 0 || songTime > Double(track.count) / Self.sampleRate {
                songTime = vocals?.onset ?? 0
                heard = offset + songTime / source.speed
            }
            newOffset = heard - songTime / newSpeed
            if !manual, aligned, seams == nil, let lined = alignedOffset(speed: newSpeed) { newOffset = lined }
        }
        pendingChange?.source.cancel()
        if isPlaying, source?.track === track {
            pendingChange = (new, newOffset)
            isAdjusting = true
        } else {
            pendingChange = nil
            source?.cancel()
            source = new
            speed = new.speed
            offset = newOffset
            isAdjusting = false
        }
    }

    private func pushMix() {
        var mix = MashupStage.Mix()
        mix.music = music?.track
        mix.vocals = source
        mix.offset = Int((offset * Self.sampleRate).rounded())
        mix.vocalsGain = autoLevel * Float(balance > 0 ? 1 - balance : 1)
        mix.musicGain = Float(balance < 0 ? 1 + balance : 1)
        // New seams wait for the vocals at the tempo they were made for.
        if pendingChange == nil { stageSeams = seams ?? [] }
        mix.seams = stageSeams
        mix.length = max(1, max(mix.musicEnd, mix.offset + (source?.count ?? 0)))
        stage.update(mix)
        let length = Double(mix.length) / Self.sampleRate
        if abs(length - duration) > 0.01 { duration = length }
    }

    // MARK: Lining up

    /// The vocals come in where the music's own singer did, on its beat.
    private func alignedOffset(speed: Double) -> TimeInterval? {
        guard let vocals, let music, let start = vocals.onset else { return nil }
        let entry: TimeInterval
        if let onset = music.onset {
            entry = onset
        } else if music.seemsInstrumental {
            entry = music.profile?.attack ?? min(8, music.duration * 0.1)
        } else {
            return nil
        }
        var offset = entry - start / speed
        if let a = vocals.grid, let b = music.grid {
            // The singer's beat on one of the music's.
            let heard = offset + a.nearest(start) / speed
            offset += b.nearest(heard) - heard
        }
        return offset
    }

    private func tryAutoAlign() {
        guard !aligned, !manual, seams == nil, let vocals, let music, vocals.gridLoaded, music.gridLoaded else { return }
        if vocals.noVoice {
            aligned = true
            return
        }
        guard let lined = alignedOffset(speed: speed) else { return }
        aligned = true
        if pendingChange != nil { applyPending() }
        withAnimation(.smooth(duration: 0.7)) { offset = lined }
        pushMix()
    }

    /// Back where the vocals fit best.
    func lineUp() {
        if seams != nil || wantsArrangement {
            dropArrangement()
            rebuildSource(force: false)
        }
        manual = false
        aligned = false
        alignTurn += 1
        tryAutoAlign()
        save()
    }

    // MARK: Arranging

    var isArranged: Bool { seams != nil }

    var canArrange: Bool { canPlay && tempoRatio != nil && vocals?.noVoice != true }

    /// The music follows the vocals' song: its verses under their verses,
    /// its choruses under their choruses, a loop played once more or once
    /// less where the two part. Again: the music as it was.
    func toggleArrangement() {
        if wantsArrangement {
            dropArrangement()
            return
        }
        if seams != nil {
            undoArrangement()
            return
        }
        guard canArrange else {
            if canPlay, tempoRatio == nil { show(String(localized: "These tempos are too far apart.")) }
            return
        }
        if !tempoMatch {
            tempoMatch = true
            rebuildSource(force: false)
            pushMix()
        }
        wantsArrangement = true
        isArranging = true
        startArrangement()
    }

    /// Once both songs are separated, their parts are found.
    private func startArrangement() {
        guard wantsArrangement, arrangeTask == nil, let vocals, let music,
              let vocalTrack = vocals.track, let musicTrack = music.track, vocalTrack.isComplete, musicTrack.isComplete,
              let grid = music.grid, let ratio = tempoRatio else { return }
        let currentSpeed = pendingChange?.source.speed ?? self.speed
        let currentOffset = pendingChange?.offset ?? self.offset
        let newSpeed = abs(ratio - 1) > Self.exactTempo ? ratio : 1
        // At the exact tempo, its singer still comes in where it did.
        let entry = vocals.onset ?? 0
        let start = currentOffset + entry / currentSpeed - entry / newSpeed
        func lines(_ side: MashupSide) -> [(time: TimeInterval, text: String)] {
            guard let lyrics = side.lyrics else { return [] }
            return lyrics.lines.filter { !$0.isInstrumentalGap }.map { (time: $0.time - lyrics.offset, text: $0.text) }
        }
        let first = MashupArranger.Side(track: vocalTrack, lines: lines(vocals))
        let second = MashupArranger.Side(track: musicTrack, lines: lines(music))
        arrangeTask = Task { [weak self] in
            let plan = await Task.detached(priority: .userInitiated) {
                MashupArranger.plan(vocals: first, music: second, grid: grid, offset: start, speed: newSpeed)
            }.value
            guard let self, !Task.isCancelled else { return }
            arrangeTask = nil
            guard wantsArrangement, self.vocals?.track === vocalTrack, self.music?.track === musicTrack else { return }
            finishArrangement(plan)
        }
    }

    private func finishArrangement(_ plan: MashupArranger.Plan?) {
        wantsArrangement = false
        isArranging = false
        guard let plan else {
            show(String(localized: "These songs couldn’t be arranged."))
            return
        }
        let before = (offset: pendingChange?.offset ?? offset, manual: manual)
        seams = plan.seams
        aligned = true
        // The exact tempo, then the vocals where the plan has them.
        rebuildSource(force: false)
        if pendingChange != nil {
            pendingChange?.offset = plan.offset
        } else {
            withAnimation(.smooth(duration: 0.7)) { offset = plan.offset }
        }
        beforeArrangement = (before.offset, before.manual, plan.offset)
        pushMix()
        arrangeTurn += 1
        show(plan.seams.isEmpty ? String(localized: "The parts already line up.") : String(localized: "Music Arranged"))
        save()
    }

    /// The music as it is, the vocals back where they were (moved as much
    /// as they were since).
    private func undoArrangement() {
        let before = beforeArrangement
        let current = pendingChange?.offset ?? offset
        dropArrangement()
        rebuildSource(force: false)
        if let before {
            manual = before.manual
            let restored = before.offset + current - before.arranged
            if pendingChange != nil {
                pendingChange?.offset = restored
            } else {
                withAnimation(.smooth(duration: 0.5)) { offset = restored }
            }
        } else if !manual {
            aligned = false
            tryAutoAlign()
        }
        pushMix()
        save()
    }

    /// Forgets the arrangement (new songs, lined up again).
    private func dropArrangement() {
        arrangeTask?.cancel()
        arrangeTask = nil
        wantsArrangement = false
        isArranging = false
        beforeArrangement = nil
        seams = nil
    }

    /// The music's bars, each 0.1 s, as heard once rearranged.
    static func heard(_ bars: [Float], seams: [MashupSeam], missing: Float) -> [Float] {
        guard let last = seams.last, !bars.isEmpty else { return bars }
        let hop = StageTrack.sampleRate / MashupSide.barsPerSecond
        let count = max(0, bars.count - Int((Double(last.shift) / hop).rounded()))
        return (0..<count).map { i in
            let j = i + Int((Double(seams.shift(at: Int(Double(i) * hop))) / hop).rounded())
            return j >= 0 && j < bars.count ? bars[j] : missing
        }
    }

    /// The vocals a beat earlier or later.
    func nudge(_ beats: Int) {
        let period = music?.grid?.period ?? 0.5
        manual = true
        if pendingChange != nil { applyPending() }
        withAnimation(.smooth(duration: 0.25)) { offset += Double(beats) * period }
        pushMix()
        save()
    }

    /// Drags the vocals along the music. True when they fall on a beat.
    func slide(to value: TimeInterval) -> Bool {
        manual = true
        if pendingChange != nil { applyPending() }
        offset = value
        pushMix()
        let mark = beatMark(for: value)
        defer { slideMark = mark }
        return mark != nil && slideMark != nil && mark != slideMark
    }

    /// Let go close to a beat: it snaps on it.
    func endSlide() {
        slideMark = nil
        if let snapped = snapped(offset), abs(snapped - offset) < 0.09 {
            withAnimation(.smooth(duration: 0.2)) { offset = snapped }
            pushMix()
        }
        save()
    }

    /// The vocals' beat where they come in, against the music's beats.
    private func beatMark(for value: TimeInterval) -> Int? {
        guard let a = vocals?.grid, let b = music?.grid else { return nil }
        let beat = a.nearest(vocals?.onset ?? 0)
        return Int(((value + beat / speed - b.offset) / b.period).rounded())
    }

    private func snapped(_ value: TimeInterval) -> TimeInterval? {
        guard let mark = beatMark(for: value), let a = vocals?.grid, let b = music?.grid else { return nil }
        let beat = a.nearest(vocals?.onset ?? 0)
        return b.offset + Double(mark) * b.period - beat / speed
    }

    private func applyPending() {
        guard let change = pendingChange else { return }
        pendingChange = nil
        source?.cancel()
        source = change.source
        speed = change.source.speed
        offset = change.offset
        isAdjusting = false
        pushMix()
    }

    // MARK: Playback

    var displayTime: TimeInterval { stage.time }

    var canPlay: Bool {
        guard let vocals, let music else { return false }
        return vocals.track != nil && music.track != nil && vocals.gridLoaded && music.gridLoaded && !vocals.failed && !music.failed
    }

    func togglePlay() {
        isPlaying ? pause() : play()
    }

    private func play() {
        guard canPlay else { return }
        if !hasPlayed {
            hasPlayed = true
            // Straight to the fun: a few seconds before the vocals come in.
            if stage.time < 0.5, let start = vocals?.onset {
                seek(to: max(0, offset + start / speed - 6))
            }
        }
        let player = AppModel.shared.playerVM
        if player.isPlaying {
            resumesPlayer = true
            player.togglePlayPause()
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        stage.play()
        isPlaying = true
    }

    private func pause() {
        stage.pause()
        isPlaying = false
        isWaiting = false
        applyPending()
    }

    func seek(to time: TimeInterval) {
        stage.seek(to: min(max(0, time), duration))
        clock.time = stage.time
        updateLine()
        updateFocus()
    }

    // MARK: Ticking

    private func tick() {
        ticks += 1
        let playing = stage.isPlaying
        if playing != isPlaying {
            // The end.
            if !playing { pause() } else { isPlaying = true }
        }
        let waiting = playing && stage.isWaiting
        if waiting != isWaiting { isWaiting = waiting }
        let t = stage.time
        if abs(clock.time - t) > 0.001 { clock.time = t }
        updateLine()
        updateFocus()
        if let change = pendingChange {
            let heard = Int(((t - change.offset) * Self.sampleRate).rounded()) + Int(0.5 * Self.sampleRate)
            if change.source.isComplete || change.source.isReady(heard) { applyPending() }
        }
        guard ticks % 5 == 0 else { return }
        vocals?.refresh()
        music?.refresh()
        tryAutoAlign()
        if wantsArrangement, vocals?.failed == true || music?.failed == true { dropArrangement() }
        startArrangement()
        levelVocals()
        // Full speed until the vocals have found their place and level.
        let settling = !aligned && !manual
        let leveling = !leveled && vocals?.noVoice != true
        urgency.hurry.store(settling || leveling || isWaiting || wantsArrangement, ordering: .relaxed)
        stage.prune()
        let sides = [vocals, music].compactMap { $0 }
        let fractions = sides.map { side -> Double in
            guard let track = side.track else { return 0 }
            return track.isComplete ? 1 : side.job?.fraction ?? 0
        }
        let fraction = sides.count == 2 && fractions.allSatisfy({ $0 >= 1 }) ? nil : fractions.reduce(0, +) / 2
        if fraction.map({ (($0 * 100).rounded()) }) != separation.map({ (($0 * 100).rounded()) }) { separation = fraction }
        let exportable = exportProgress == nil && pendingChange == nil && fraction == nil && source?.isComplete == true
        if exportable != canExport { canExport = exportable }
    }

    private func updateLine() {
        guard let lyrics = vocals?.lyrics else {
            if clock.lineIndex != nil {
                clock.lineIndex = nil
                clock.line = nil
            }
            return
        }
        let songTime = (stage.time - offset) * speed
        let index = songTime >= 0 ? lyrics.currentIndex(at: songTime) : nil
        guard index != clock.lineIndex else { return }
        clock.lineIndex = index
        clock.line = index.flatMap { lyrics.lines[$0].isInstrumentalGap ? nil : lyrics.lines[$0].text }
    }

    /// Each song is separated first where it's heard next.
    private func updateFocus() {
        let t = stage.time
        let m = Int(t * Self.sampleRate)
        music?.job?.focus.store(max(0, m + stageSeams.shift(at: m)), ordering: .relaxed)
        guard let job = vocals?.job else { return }
        let redoing = pendingChange?.source ?? source
        if let redoing, redoing.isRedone, !redoing.isComplete {
            job.focus.store(redoing.reading.load(ordering: .relaxed), ordering: .relaxed)
        } else {
            job.focus.store(max(0, Int((t - offset) * speed * Self.sampleRate)), ordering: .relaxed)
        }
    }

    /// The new singer as loud as the one they replace.
    private func levelVocals() {
        guard !leveled, let vocals, let music, let level = vocals.voiceLevel, level > 0 else { return }
        if let target = music.voiceLevel {
            autoLevel = min(1.8, max(0.6, target / level))
        } else if music.seemsInstrumental {
            autoLevel = 1
        } else {
            return
        }
        leveled = true
        pushMix()
    }

    // MARK: Look

    private func updateColors() {
        let songs = [vocals?.song, music?.song].compactMap { $0 }
        let missing = songs.filter { !Song.hasPlayerArtworkUIColors(for: $0.artworkSource) }
        guard !missing.isEmpty else {
            applyColors()
            return
        }
        // A cover not seen yet: decoded on the side, not while the sheet
        // goes away.
        colorTask?.cancel()
        colorTask = Task { [weak self] in
            for song in missing {
                _ = await ArtworkImageCache.shared.image(for: song.artworkSource, points: 32)
            }
            guard !Task.isCancelled else { return }
            self?.applyColors()
        }
    }

    private func applyColors() {
        if let song = vocals?.song {
            (vocalsColor, vocalsBackdrop) = Self.colors(for: song)
        }
        if let song = music?.song {
            (musicColor, musicBackdrop) = Self.colors(for: song)
        }
    }

    static func colors(for song: Song) -> (Color, Color) {
        let (light, dark) = shades(of: Song.playerArtworkUIColors(for: song.artworkSource).first ?? .systemPurple)
        return (Color(light), Color(dark))
    }

    /// A cover's colour, light enough for waves and dark enough to go behind.
    nonisolated static func shades(of base: UIColor) -> (light: UIColor, dark: UIColor) {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return (
            UIColor(hue: hue, saturation: min(saturation, 0.5), brightness: max(brightness, 0.92), alpha: 1),
            UIColor(hue: hue, saturation: min(max(saturation, 0.35), 0.8), brightness: min(max(brightness, 0.16), 0.3), alpha: 1)
        )
    }

    /// 0…1, peaking on each of the music's beats; exactly 0 once it's too
    /// small to see.
    func beatPulse() -> Double {
        guard isPlaying, !isWaiting, let grid = music?.grid else { return 0 }
        var phase = ((stage.time - grid.offset) / grid.period).truncatingRemainder(dividingBy: 1)
        if phase < 0 { phase += 1 }
        let pulse = exp(-phase * 7)
        return pulse < 0.01 ? 0 : pulse
    }

    var tempoLabel: String {
        guard isTempoMatched, let tempos else { return String(localized: "Same Tempo") }
        let from = Int(tempos.vocals.rounded()), to = Int(tempos.music.rounded())
        return from == to ? "\(to) BPM" : "\(from) → \(to) BPM"
    }

    var keyLabel: String {
        guard semitones != 0 else { return String(localized: "Key") }
        let value = semitones > 0 ? "+\(semitones)" : "−\(-semitones)"
        return String(localized: "Key \(value)")
    }

    var status: String? {
        if let notice { return notice }
        if let exportProgress { return String(localized: "Exporting… \(Int(exportProgress * 100))%") }
        if vocals?.failed == true || music?.failed == true { return String(localized: "This song couldn't be prepared.") }
        if vocals?.track == nil || music?.track == nil || vocals?.gridLoaded != true || music?.gridLoaded != true {
            return String(localized: "Preparing the songs…")
        }
        if vocals?.noVoice == true { return String(localized: "No vocals found in this song.") }
        if let separation { return String(localized: "Separating the songs… \(Int(separation * 100))%") }
        if isAdjusting || (isWaiting && source?.isComplete == false) { return String(localized: "Adjusting the tempo…") }
        if isArranging { return String(localized: "Arranging the music…") }
        return nil
    }

    // MARK: Clip

    /// Plays from `time` (the clip sheet's moment).
    func play(from time: TimeInterval) {
        hasPlayed = true
        seek(to: time)
        if !isPlaying { play() }
    }

    func pausePlayback() {
        if isPlaying { pause() }
    }

    /// The mashup as it stands, for a video of a moment of it.
    func clipSource() -> MashupClipSource? {
        guard canExport, let vocals, let music else { return nil }
        let seams = stageSeams
        func lane(_ side: MashupSide, role: Role, start: TimeInterval, stretch: Double, color: Color) -> MashupClipSource.Lane {
            MashupClipSource.Lane(
                symbol: role.symbol,
                title: side.song.title,
                artist: side.song.artist,
                cover: ArtworkImageCache.shared.imageSync(for: side.song.artworkSource, points: 200),
                bars: role == .vocals ? side.vocalBars : Self.heard(side.musicBars, seams: seams, missing: -1),
                fallback: role == .vocals ? side.mixBars : Self.heard(side.mixBars, seams: seams, missing: 0),
                start: start,
                stretch: stretch,
                beats: side.grid.map { MashupClipSource.Beats(offset: start + $0.offset * stretch, period: $0.period * stretch) },
                color: UIColor(color)
            )
        }
        let offset = offset
        let speed = speed
        let lines: [MashupClipSource.Line] = vocals.lyrics.map { lyrics in
            lyrics.lines.map { line in
                MashupClipSource.Line(start: offset + max(0, line.time - lyrics.offset) / speed, text: line.isInstrumentalGap ? nil : line.text)
            }
        } ?? []
        let name = "\(vocals.song.title) × \(music.song.title)"
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return MashupClipSource(
            vocals: lane(vocals, role: .vocals, start: offset, stretch: 1 / speed, color: vocalsColor),
            music: lane(music, role: .music, start: 0, stretch: 1, color: musicColor),
            top: UIColor(vocalsBackdrop),
            bottom: UIColor(musicBackdrop),
            lines: lines,
            duration: duration,
            mix: stage.current,
            name: name
        )
    }

    // MARK: Sharing

    func export() {
        guard canExport, let vocals, let music else { return }
        let mix = stage.current
        let name = "\(vocals.song.title) × \(music.song.title)"
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        exportProgress = 0
        canExport = false
        exportTask = Task { [weak self] in
            let url = await Task.detached(priority: .userInitiated) { [weak self] () -> URL? in
                let directory = FileManager.default.temporaryDirectory.appending(path: "Mashup", directoryHint: .isDirectory)
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appending(path: String(name.prefix(120)) + ".m4a")
                do {
                    try mix.export(to: url) { fraction in
                        Task { @MainActor in
                            if self?.exportProgress != nil { self?.exportProgress = fraction }
                        }
                    }
                    return url
                } catch {
                    return nil
                }
            }.value
            guard let self else { return }
            exportProgress = nil
            guard let url, !Task.isCancelled else { return }
            Self.share(url)
        }
    }

    static func share(_ url: URL) {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
            var top = window.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.maxX - 40, y: 60, width: 0, height: 0)
        }
        top.present(controller, animated: true)
    }

    // MARK: Library

    /// What goes in the library: from where it starts to where it ends.
    var trimmed: ClosedRange<TimeInterval> {
        let end = min(trimEnd ?? duration, duration)
        let start = min(max(0, trimStart ?? 0), max(0, end - 1))
        return start...max(start, end)
    }

    /// A start or an end was chosen for it.
    var isTrimmed: Bool { trimStart != nil || trimEnd != nil }

    func setTrim(_ range: ClosedRange<TimeInterval>) {
        let start: TimeInterval? = range.lowerBound < 0.05 ? nil : range.lowerBound
        let end: TimeInterval? = range.upperBound > duration - 0.05 ? nil : range.upperBound
        guard start != trimStart || end != trimEnd else { return }
        trimStart = start
        trimEnd = end
        save()
    }

    /// This mashup (same vocals, same music) already in the library: the
    /// one reopened, else the last one added.
    func inLibrary() -> Song? {
        guard let vocals, let music else { return nil }
        let same = AppModel.shared.libraryService.songs.filter {
            $0.mashup?.vocals == vocals.song.id && $0.mashup?.music == music.song.id
        }
        return same.first { $0.id == editing?.id } ?? same.max { $0.addedAt < $1.addedAt }
    }

    /// Renders `range` of the mashup as a song of the library, its lyrics
    /// with it, and puts it in the Mashups playlist; or in place of `old`,
    /// which keeps its playlists, plays and tags.
    func addToLibrary(title: String, artwork: Data, range: ClosedRange<TimeInterval>, replacing old: Song? = nil) async -> Song? {
        guard canExport, libraryProgress == nil, let vocals, let music else { return nil }
        setTrim(range)
        pausePlayback()
        let library = AppModel.shared.libraryService
        let mix = stage.current
        let rate = Self.sampleRate
        let start = range.lowerBound
        let end = range.upperBound
        let length = end - start
        let id = old?.id ?? UUID()
        let folder = library.musicDirectory.appendingPathComponent("Mashups", isDirectory: true)
        // An update is rendered aside, then put over the old file.
        let url = folder.appendingPathComponent(old == nil ? "\(id.uuidString).m4a" : ".\(UUID().uuidString).m4a")
        // A cut start comes in quickly; a cut end fades out.
        let fadeIn = start > 0.05 ? Int(min(0.25, length / 4) * rate) : 0
        let fadeOut = end < duration - 0.05 ? Int(min(1.5, length / 3) * rate) : 0
        let first = Int((start * rate).rounded())
        let last = Int((end * rate).rounded())
        libraryProgress = 0
        let rendered = await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                try mix.export(to: url, from: first, to: last, fadeIn: fadeIn, fadeOut: fadeOut) { fraction in
                    Task { @MainActor in
                        if self?.libraryProgress != nil { self?.libraryProgress = fraction }
                    }
                }
                return true
            } catch {
                try? FileManager.default.removeItem(at: url)
                return false
            }
        }.value
        libraryProgress = nil
        guard rendered else { return nil }
        if let old {
            return replace(old, with: url, title: title, artwork: artwork, range: range, length: length)
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let artists = [vocals.song.artist, music.song.artist]
        var song = Song(
            id: id,
            title: title,
            artist: artists[0] == artists[1] ? artists[0] : artists.joined(separator: " × "),
            album: "Mashups",
            genre: "Mashup",
            duration: length,
            fileURL: url,
            artworkData: artwork,
            year: Calendar.current.component(.year, from: .now),
            fileSize: size,
            format: "AAC",
            source: .appFile
        )
        song.mashup = MashupOrigin(vocals: vocals.song.id, music: music.song.id, settings: settings, speed: speed)
        song.lrcFilePath = MashupLibrary.writeLyrics(for: song, from: vocals.song, offset: offset, speed: speed, range: range, library: library)
        library.addSong(song)
        libraryTurn += 1
        if let playlist = library.labPlaylist(.mashups) {
            library.addSongToPlaylist(songId: song.id, playlistId: playlist.id)
            show(String(localized: "Added to “\(playlist.name)”"))
        } else {
            show(String(localized: "Added to Library"))
        }
        return song
    }

    /// `old` with the mashup as it is now: same song, same place in the
    /// playlists, its file rewritten (moved over the old one, so a queue
    /// holding it plays the new one), its measures to be taken again.
    private func replace(_ old: Song, with rendered: URL, title: String, artwork: Data, range: ClosedRange<TimeInterval>, length: TimeInterval) -> Song? {
        guard let vocals, let music else { return nil }
        let library = AppModel.shared.libraryService
        guard var song = MashupLibrary.replaceFile(of: old, with: rendered) else { return nil }
        let artists = [vocals.song.artist, music.song.artist]
        song.title = title
        song.artist = artists[0] == artists[1] ? artists[0] : artists.joined(separator: " × ")
        song.duration = length
        song.mashup = MashupOrigin(vocals: vocals.song.id, music: music.song.id, settings: settings, speed: speed)
        song.lrcFilePath = MashupLibrary.writeLyrics(for: song, from: vocals.song, offset: offset, speed: speed, range: range, library: library)
        library.updateSong(song)
        MashupLibrary.forgetMeasures(of: song, artwork: artwork)
        libraryTurn += 1
        show(String(localized: "Mashup Updated"))
        return song
    }

    /// A word under the playhead for a moment.
    private func show(_ text: String) {
        noticeTask?.cancel()
        notice = text
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: Drafts

    var isDraft: Bool { draftID != nil }

    /// Keeps the mashup on screen, or lets it go if it's kept already.
    func toggleDraft() {
        if let draftID {
            drafts.removeAll { $0.id == draftID }
            self.draftID = nil
        } else {
            guard let vocals, let music else { return }
            var draft = MashupDraft(vocals: vocals.song, music: music.song)
            draft.settings = settings
            drafts.insert(draft, at: 0)
            draftID = draft.id
            draftTurn += 1
        }
        MashupDrafts.store(drafts)
        save()
        keepStems()
    }

    /// The draft's songs are still in the library.
    func canOpen(_ draft: MashupDraft) -> Bool {
        byID[draft.vocals] != nil && byID[draft.music] != nil
    }

    func song(_ id: UUID) -> Song? { byID[id] }

    func open(_ draft: MashupDraft) {
        guard let first = byID[draft.vocals], let second = byID[draft.music] else { return }
        let settings = draft.settings
        tempoMatch = settings.tempoMatch
        semitones = settings.semitones
        balance = settings.balance
        offset = settings.offset
        manual = settings.manual
        aligned = true
        draftID = draft.id
        trimStart = settings.trimStart
        trimEnd = settings.trimEnd
        dropArrangement()
        seams = settings.seams
        setSides(vocals: first, music: second)
        // Same songs at another tempo: where it was kept, not where it played.
        offset = settings.offset
        pushMix()
        save()
    }

    func deleteDraft(_ id: UUID) {
        drafts.removeAll { $0.id == id }
        if draftID == id { draftID = nil }
        MashupDrafts.store(drafts)
        save()
        keepStems()
    }

    // MARK: Memory

    private var settings: MashupDraft.Settings {
        MashupDraft.Settings(offset: pendingChange?.offset ?? offset, manual: manual, tempoMatch: tempoMatch,
                             semitones: semitones, balance: balance, trimStart: trimStart, trimEnd: trimEnd, seams: seams)
    }

    private struct Saved: Codable {
        var vocals: UUID
        var music: UUID
        var offset: TimeInterval
        var manual: Bool
        var tempoMatch: Bool
        var semitones: Int
        var balance: Double
        var draft: UUID?
        var trimStart: TimeInterval?
        var trimEnd: TimeInterval?
        var seams: [MashupSeam]?
    }

    private func save() {
        guard let vocals, let music else { return }
        let settings = settings
        let saved = Saved(vocals: vocals.song.id, music: music.song.id, offset: settings.offset, manual: settings.manual,
                          tempoMatch: settings.tempoMatch, semitones: settings.semitones, balance: settings.balance, draft: draftID,
                          trimStart: settings.trimStart, trimEnd: settings.trimEnd, seams: settings.seams)
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.savedKey) }
        // The draft on screen follows its changes.
        guard let draftID, let index = drafts.firstIndex(where: { $0.id == draftID }) else { return }
        var draft = drafts[index]
        guard draft.vocals == vocals.song.id, draft.music == music.song.id else {
            self.draftID = nil
            return
        }
        guard !draft.settings.matches(settings) else { return }
        draft.settings = settings
        draft.changed = .now
        drafts.remove(at: index)
        drafts.insert(draft, at: 0)
        MashupDrafts.store(drafts)
    }
}

/// A mashup kept to come back to: which songs and how they're put
/// together, never their sound (it's separated again if needed).
struct MashupDraft: Codable, Identifiable, Hashable {
    struct Settings: Codable, Hashable {
        var offset: TimeInterval = 0
        var manual = false
        var tempoMatch = true
        var semitones = 0
        var balance: Double = 0
        /// Where it starts and ends in the library (nil: its very start
        /// or end).
        var trimStart: TimeInterval?
        var trimEnd: TimeInterval?
        /// The music rearranged to follow the vocals (nil: as it is).
        var seams: [MashupSeam]?

        func matches(_ other: Settings) -> Bool {
            abs(offset - other.offset) < 0.0005 && manual == other.manual && tempoMatch == other.tempoMatch
                && semitones == other.semitones && abs(balance - other.balance) < 0.0005
                && trimStart == other.trimStart && trimEnd == other.trimEnd && seams == other.seams
        }
    }

    var id = UUID()
    var vocals: UUID
    var music: UUID
    /// Shown even once a song has left the library.
    var vocalsTitle: String
    var vocalsArtist: String
    var musicTitle: String
    var musicArtist: String
    var settings = Settings()
    var changed = Date.now

    init(vocals: Song, music: Song) {
        self.vocals = vocals.id
        self.music = music.id
        vocalsTitle = vocals.title
        vocalsArtist = vocals.artist
        musicTitle = music.title
        musicArtist = music.artist
    }
}

/// The drafts, a small file on this device.
@MainActor
enum MashupDrafts {
    private static var fileURL: URL {
        URL.applicationSupportDirectory.appending(path: "Mashup/Drafts.json")
    }

    private static let writeQueue = DispatchQueue(label: "MashupDrafts.write", qos: .utility)

    static func load() -> [MashupDraft] {
        guard let data = try? Data(contentsOf: fileURL),
              let drafts = try? JSONDecoder().decode([MashupDraft].self, from: data) else { return [] }
        return drafts.sorted { $0.changed > $1.changed }
    }

    /// Serial: the last change always lands last.
    static func store(_ drafts: [MashupDraft]) {
        let url = fileURL
        writeQueue.async {
            if drafts.isEmpty {
                try? FileManager.default.removeItem(at: url)
                return
            }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(drafts).write(to: url, options: .atomic)
        }
    }
}

// MARK: - Views

/// The vocals of one song over the music of another.
struct MashupView: View {
    @State private var model: MashupModel
    let onClose: () -> Void
    @State private var picking: PickRequest?
    /// Its end brings the suggestions in place of the offer to analyse.
    @ObservedObject private var soundAnalysis = LibrarySoundAnalysis.shared

    /// Each opening its own: the Mac ignores a sheet asked again for the
    /// value it just closed.
    private struct PickRequest: Identifiable {
        let role: MashupModel.Role
        let id = UUID()
    }

    private func pick(_ role: MashupModel.Role) { picking = PickRequest(role: role) }
    @State private var showsDrafts = false
    @State private var showsClip = false
    @State private var showsSave = false
    @State private var tips = MashupTips.group()
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// Under a sheet that hides it all: nothing to animate.
    private var isCovered: Bool {
        sizeClass == .compact && (picking != nil || showsClip || showsSave)
    }

    init(songs: [Song], editing: Song? = nil, onClose: @escaping () -> Void) {
        _model = State(initialValue: MashupModel(songs: songs, editing: editing))
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width > proxy.size.height, proxy.size.height < 640 {
                // Side by side: the songs on the left, the mix on the right.
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    HStack(spacing: 24) {
                        VStack(spacing: 0) {
                            let cover = min(130, proxy.size.height - 290)
                            Spacer(minLength: 0)
                            if cover >= 70 {
                                MashupCovers(model: model, side: cover, isCovered: isCovered) { pick($0) }
                            }
                            MashupLyricLine(clock: model.clock)
                                .frame(height: 52)
                            Spacer(minLength: 0)
                            transport
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: 420)
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            lanes
                            MashupProgress(model: model)
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                            options
                                .padding(.top, 10)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: 520)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                }
            } else {
                let cover = min(150, proxy.size.height - 640)
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                    Spacer(minLength: 4)
                    if cover >= 76 {
                        MashupCovers(model: model, side: cover, isCovered: isCovered) { pick($0) }
                            .padding(.bottom, 4)
                    }
                    MashupLyricLine(clock: model.clock)
                        .frame(height: 56)
                        .padding(.horizontal, 28)
                    Spacer(minLength: 4)
                    lanes
                        .padding(.horizontal, 16)
                    MashupProgress(model: model)
                        .padding(.horizontal, 28)
                        .padding(.top, 14)
                    transport
                        .padding(.top, 12)
                    options
                        .padding(.top, 16)
                        .padding(.horizontal, 20)
                    balance
                        .padding(.top, 12)
                        .padding(.horizontal, 28)
                    Spacer(minLength: 14)
                }
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        .background {
            MashupBackground(model: model)
                .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .tipImageStyle(.white)
        .sheet(item: $picking) { request in
            let role = request.role
            let partner = role == .vocals ? model.music?.song : model.vocals?.song
            let analysing = soundAnalysis.isRunning
            let matches = analysing ? [] : partner.map { model.matches(for: $0) } ?? []
            let pairs = analysing ? [] : model.fittingPairs()
            MusicTilesPickerView(
                songs: model.songs,
                title: role == .vocals ? String(localized: "Vocals") : String(localized: "Music"),
                showsDifficulty: false,
                recentKey: MashupModel.recentKey,
                matches: matches,
                matchesTitle: partner.map { String(localized: "Same Tempo as “\($0.title)”") } ?? "",
                pairs: pairs,
                onPair: { vocals, music in
                    picking = nil
                    model.choosePair(vocals: vocals, music: music)
                },
                offersAnalysis: analysing || matches.isEmpty && pairs.isEmpty || soundAnalysis.pending(in: model.songs).count > model.songs.count / 2,
                onCancel: { picking = nil }
            ) { song, _ in
                picking = nil
                model.choose(song, as: role)
            }
            .presentationBackground(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
            .environment(\.colorScheme, .dark)
        }
        .sheet(isPresented: $showsClip) {
            ClipSheet(model: model) { model.clipSource() }
        }
        .sheet(isPresented: $showsSave) {
            MashupSaveSheet(model: model)
        }
        .sheet(isPresented: $showsDrafts) {
            MashupDraftsSheet(model: model) { draft in
                showsDrafts = false
                model.open(draft)
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.close() }
        .onChange(of: model.canPlay, initial: true) { _, ready in MashupTips.isReady = ready }
        .onChange(of: model.canArrange, initial: true) { _, can in MashupTips.canArrange = can }
        .sensoryFeedback(.impact(weight: .medium), trigger: model.swapTurn)
        .sensoryFeedback(.impact(weight: .light), trigger: model.diceTurn)
        .sensoryFeedback(.success, trigger: model.alignTurn)
        .sensoryFeedback(.success, trigger: model.libraryTurn)
        .sensoryFeedback(trigger: model.draftID) { old, new in
            new != nil && old == nil ? .impact(weight: .medium) : .impact(weight: .light)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(true), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Button { showsDrafts = true } label: {
                Image(systemName: "rectangle.stack")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .symbolEffect(.bounce, value: model.draftTurn)
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(true), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Drafts")
            .explained("Your mashups kept for later, with their settings.", in: Circle()) {
                Button("Show Drafts", systemImage: "rectangle.stack") { showsDrafts = true }
            }
            Spacer()
            Text("Mashup")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            Spacer()
            Button {
                MashupTips.Drafts().invalidate(reason: .actionPerformed)
                model.toggleDraft()
            } label: {
                Image(systemName: model.isDraft ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(true), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(model.vocals == nil || model.music == nil)
            .accessibilityLabel(model.isDraft ? Text("Remove from Drafts") : Text("Keep in Drafts"))
            .explained("Keeps these two songs and their settings, to find them again in Drafts.", in: Circle()) {
                Button(model.isDraft ? LocalizedStringKey("Remove from Drafts") : LocalizedStringKey("Keep in Drafts"), systemImage: model.isDraft ? "bookmark.slash" : "bookmark") {
                    MashupTips.Drafts().invalidate(reason: .actionPerformed)
                    model.toggleDraft()
                }
                .disabled(model.vocals == nil || model.music == nil)
            }
            .popoverTip(tips.currentTip as? MashupTips.Drafts, arrowEdge: .top)
            Menu {
                Button("Add to Library…", systemImage: "plus") { showsSave = true }
                Divider()
                Button("Video Clip…", systemImage: "play.rectangle") { showsClip = true }
                Button("Full Audio", systemImage: "waveform") { model.export() }
            } label: {
                Group {
                    if model.exportProgress != nil {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .offset(y: -1)
                    }
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(true), in: Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .tint(.white)
            .disabled(!model.canExport)
            .opacity(model.canExport || model.exportProgress != nil ? 1 : 0.4)
            .accessibilityLabel("Share")
        }
    }

    /// Each song's lane, its chip above or below.
    private var lanes: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                chip(.vocals)
                Spacer(minLength: 8)
                swapButton
            }
            MashupTimeline(model: model, isCovered: isCovered)
            HStack(spacing: 10) {
                chip(.music)
                Spacer(minLength: 8)
                arrangeButton
            }
        }
    }

    private func chip(_ role: MashupModel.Role) -> some View {
        let side = role == .vocals ? model.vocals : model.music
        return Button { pick(role) } label: {
            HStack(spacing: 10) {
                ArtworkImage(source: side?.song.artworkSource, cornerRadius: 7, points: 38)
                    .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 1) {
                    Text(side?.song.title ?? "")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    HStack(spacing: 4) {
                        Image(systemName: role.symbol)
                        Text(side?.song.artist ?? "")
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                }
                .lineLimit(1)
                .frame(maxWidth: 220, alignment: .leading)
            }
            .padding(5)
            .padding(.trailing, 9)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .id(side?.song.id)
        .transition(.blurReplace)
        .animation(.smooth(duration: 0.35), value: side?.song.id)
        .accessibilityLabel(role == .vocals ? Text("Vocals") : Text("Music"))
        .accessibilityValue(Text(side.map { "\($0.song.title), \($0.song.artist)" } ?? ""))
        .accessibilityHint("Changes the song")
        .explained(role == .vocals ? LocalizedStringKey("The song whose voice you hear.") : LocalizedStringKey("The song whose music you hear."), in: Capsule()) {
            Button("Choose Another Song", systemImage: "music.note.list") { pick(role) }
        }
    }

    private var swapButton: some View {
        Button { model.swapRoles() } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .rotationEffect(.degrees(Double(model.swapTurn) * 180))
                .animation(.spring(duration: 0.5, bounce: 0.25), value: model.swapTurn)
                .frame(width: 40, height: 40)
                .glassEffect(.regular.interactive(), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Swap Vocals and Music")
        .explained("The vocals’ song becomes the music, and the music’s the vocals.", in: Circle()) {
            Button("Swap Vocals and Music", systemImage: "arrow.up.arrow.down") { model.swapRoles() }
        }
    }

    /// The music rearranged to follow the vocals' song, or as it is.
    private var arrangeButton: some View {
        let on = model.isArranged
        let usable = model.canArrange || model.isArranging || on
        return Button(action: toggleArrangement) {
            ZStack {
                if model.isArranging {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .transition(.blurReplace)
                } else {
                    Image(systemName: on ? "rectangle.split.3x1.fill" : "rectangle.split.3x1")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.bounce, value: model.arrangeTurn)
                        .transition(.blurReplace)
                }
            }
            .frame(width: 40, height: 40)
            .glassEffect(on ? .regular.tint(model.musicColor.opacity(0.4)).interactive() : .regular.interactive(), in: Circle())
            .animation(.smooth(duration: 0.3), value: on)
            .animation(.smooth(duration: 0.3), value: model.isArranging)
        }
        .buttonStyle(.plain)
        .disabled(!usable)
        .opacity(usable ? 1 : 0.45)
        .sensoryFeedback(.success, trigger: model.arrangeTurn)
        .accessibilityLabel("Arrange the Music")
        .accessibilityValue(model.isArranging ? Text("Arranging") : on ? Text("On") : Text("Off"))
        .accessibilityHint("Repeats or skips parts of the music so it follows the vocals’ verses and choruses")
        .explained("Repeats or skips parts of the music so its verses and choruses fall under the vocals’. The vocals stay as they are.", in: Circle()) {
            Toggle(isOn: Binding(get: { on || model.isArranging }, set: { _ in toggleArrangement() })) {
                Label("Arrange the Music", systemImage: "rectangle.split.3x1")
                if !usable { Text(unavailable) }
            }
            .disabled(!usable)
        }
        .popoverTip(tips.currentTip as? MashupTips.Arrange, arrowEdge: .top)
    }

    /// Why the tempo or the arrangement can't be had.
    private var unavailable: LocalizedStringKey {
        if !model.canPlay { return "Available once both songs are ready." }
        if model.vocals?.noVoice == true { return "No vocals found in this song." }
        return "These tempos are too far apart."
    }

    private func toggleArrangement() {
        MashupTips.Arrange().invalidate(reason: .actionPerformed)
        model.toggleArrangement()
    }

    private var transport: some View {
        HStack(spacing: 18) {
            round("dice.fill", label: "Surprise Me", bounce: model.diceTurn) { model.surprise() }
                .explained("Picks two songs that should go well together.", in: Circle()) {
                    Button("Surprise Me", systemImage: "dice") { model.surprise() }
                }
            round("chevron.left", label: "Vocals One Beat Earlier") { nudge(-1) }
                .explained("Moves the vocals along the music, one beat or one bar at a time.", in: Circle()) { nudges }
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 72, height: 72)
                    .glassEffect(.regular.interactive(true), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canPlay)
            .opacity(model.canPlay ? 1 : 0.4)
            .accessibilityLabel(model.isPlaying ? Text("Pause") : Text("Play"))
            round("chevron.right", label: "Vocals One Beat Later") { nudge(1) }
                .explained("Moves the vocals along the music, one beat or one bar at a time.", in: Circle()) { nudges }
                .popoverTip(tips.currentTip as? MashupTips.Nudge, arrowEdge: .bottom)
            round("wand.and.stars", label: "Line Up", bounce: model.alignTurn, action: lineUp)
                .explained("Puts the vocals back where they fit the music best, their first words on the beat.", in: Circle()) {
                    Button("Line Up the Vocals", systemImage: "wand.and.stars", action: lineUp)
                }
                .popoverTip(tips.currentTip as? MashupTips.LineUp, arrowEdge: .bottom)
        }
    }

    @ViewBuilder private var nudges: some View {
        Button("One Beat Earlier", systemImage: "chevron.left") { nudge(-1) }
        Button("One Beat Later", systemImage: "chevron.right") { nudge(1) }
        Button("One Bar Earlier", systemImage: "chevron.left.2") { nudge(-4) }
        Button("One Bar Later", systemImage: "chevron.right.2") { nudge(4) }
    }

    private func nudge(_ beats: Int) {
        MashupTips.Nudge().invalidate(reason: .actionPerformed)
        model.nudge(beats)
    }

    private func lineUp() {
        MashupTips.LineUp().invalidate(reason: .actionPerformed)
        model.lineUp()
    }

    private func round(_ symbol: String, label: LocalizedStringKey, bounce: Int = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .symbolEffect(.bounce, value: bounce)
                .frame(width: 46, height: 46)
                .glassEffect(.regular.interactive(true), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var options: some View {
        HStack(spacing: 10) {
            Button { setTempoMatch(!model.tempoMatch) } label: {
                HStack(spacing: 7) {
                    Image(systemName: "metronome.fill")
                    Text(model.tempoLabel)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 16)
                .frame(height: 42)
                .glassEffect(model.isTempoMatched ? .regular.tint(model.vocalsColor.opacity(0.4)).interactive() : .regular.interactive(), in: .capsule)
                .animation(.smooth(duration: 0.3), value: model.isTempoMatched)
            }
            .buttonStyle(.plain)
            .disabled(model.tempoRatio == nil)
            .opacity(model.tempoRatio == nil ? 0.45 : 1)
            .accessibilityValue(model.isTempoMatched ? Text("On") : Text("Off"))
            .explained("Plays the vocals at the music’s tempo. Off, each song keeps its own.", in: Capsule()) {
                Toggle(isOn: Binding(get: { model.isTempoMatched }, set: { setTempoMatch($0) })) {
                    Label("Same Tempo", systemImage: "metronome")
                    if model.tempoRatio == nil { Text(unavailable) }
                }
                .disabled(model.tempoRatio == nil)
            }

            HStack(spacing: 0) {
                Button { setSemitones(model.semitones - 1) } label: {
                    Image(systemName: "minus")
                        .frame(width: 40, height: 42)
                        .contentShape(Rectangle())
                }
                .disabled(model.semitones <= -6)
                .accessibilityLabel("Lower")
                Text(model.keyLabel)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(model.semitones)))
                    .animation(.smooth(duration: 0.25), value: model.semitones)
                    .frame(minWidth: 46)
                Button { setSemitones(model.semitones + 1) } label: {
                    Image(systemName: "plus")
                        .frame(width: 40, height: 42)
                        .contentShape(Rectangle())
                }
                .disabled(model.semitones >= 6)
                .accessibilityLabel("Higher")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
            .explained("Raises or lowers the vocals a semitone at a time, to fit the music.", in: Capsule()) {
                Button("Higher", systemImage: "plus") { setSemitones(model.semitones + 1) }
                    .disabled(model.semitones >= 6)
                Button("Lower", systemImage: "minus") { setSemitones(model.semitones - 1) }
                    .disabled(model.semitones <= -6)
                Button("Original Key", systemImage: "arrow.uturn.backward") { setSemitones(0) }
                    .disabled(model.semitones == 0)
            }
        }
        .popoverTip(tips.currentTip as? MashupTips.TempoAndKey, arrowEdge: .bottom)
    }

    private func setTempoMatch(_ on: Bool) {
        MashupTips.TempoAndKey().invalidate(reason: .actionPerformed)
        model.setTempoMatch(on)
    }

    private func setSemitones(_ value: Int) {
        MashupTips.TempoAndKey().invalidate(reason: .actionPerformed)
        model.setSemitones(value)
    }

    private var balance: some View {
        HStack(spacing: 12) {
            Image(systemName: "music.mic")
            Slider(value: Binding(get: { model.balance }, set: { model.setBalance($0) }), in: -1...1) { editing in
                if !editing { model.endBalance() }
            }
                .tint(.white.opacity(0.85))
                .accessibilityLabel("Vocals and Music Balance")
            Image(systemName: "music.quarternote.3")
        }
        .font(.subheadline)
        .foregroundStyle(.white.opacity(0.6))
    }
}

/// The mashups kept for later.
private struct MashupDraftsSheet: View {
    let model: MashupModel
    let onOpen: (MashupDraft) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.drafts) { draft in
                    row(draft)
                        .swipeActions {
                            Button(role: .destructive) { model.deleteDraft(draft.id) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                        .contextMenu {
                            Button("Delete", destructiveImage: "trash") { model.deleteDraft(draft.id) }
                        }
                }
            }
            .overlay {
                if model.drafts.isEmpty {
                    ContentUnavailableView {
                        Label("No Drafts", systemImage: "bookmark")
                    } description: {
                        Text("Tap \(Image(systemName: "bookmark")) to keep a mashup and come back to it later.")
                    }
                }
            }
            .animation(.smooth(duration: 0.3), value: model.drafts.map(\.id))
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .tint(.white)
        .presentationDetents([.medium, .large])
    }

    private func row(_ draft: MashupDraft) -> some View {
        let available = model.canOpen(draft)
        let isOpen = model.draftID == draft.id
        return Button { isOpen ? dismiss() : onOpen(draft) } label: {
            HStack(spacing: 12) {
                ZStack(alignment: .topLeading) {
                    cover(draft.music)
                        .offset(x: 16, y: -5)
                    cover(draft.vocals)
                        .shadow(color: .black.opacity(0.4), radius: 4, x: 2)
                        .offset(y: 5)
                }
                .frame(width: 56, height: 50, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    line(draft.vocalsTitle, artist: draft.vocalsArtist, role: .vocals)
                    line(draft.musicTitle, artist: draft.musicArtist, role: .music)
                }
                Spacer(minLength: 8)
                if !available {
                    Text("Unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if isOpen {
                    Image(systemName: "waveform")
                        .font(.subheadline.weight(.semibold))
                        .symbolEffect(.variableColor.iterative, isActive: model.isPlaying)
                        .accessibilityHidden(true)
                } else {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(draft.changed, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // Both songs already separated: it opens without waiting.
                        if VocalsCache.contains(draft.vocals), VocalsCache.contains(draft.music) {
                            Label("Ready", systemImage: "bolt.fill")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .foregroundStyle(.primary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .opacity(available ? 1 : 0.45)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    private func cover(_ id: UUID) -> some View {
        ArtworkImage(source: model.song(id)?.artworkSource, cornerRadius: 5, points: 40)
            .frame(width: 40, height: 40)
            .background(Color(white: 0.16), in: .rect(cornerRadius: 5))
    }

    private func line(_ title: String, artist: String, role: MashupModel.Role) -> some View {
        HStack(spacing: 6) {
            Image(systemName: role.symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(title)
                .foregroundStyle(.primary)
                + Text(verbatim: " · \(artist)")
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .lineLimit(1)
    }
}

/// Both covers, the singer's in front; they beat with the music.
private struct MashupCovers: View {
    let model: MashupModel
    let side: CGFloat
    let isCovered: Bool
    let onPick: (MashupModel.Role) -> Void

    var body: some View {
        // Between beats the covers don't change at all, so nothing's drawn
        // again; on a beat only their scale moves.
        TimelineView(.animation(paused: !model.isPlaying || isCovered)) { _ in
            let pulse = model.beatPulse()
            ZStack {
                if let music = model.music { cover(music.song, role: .music, pulse: pulse) }
                if let vocals = model.vocals { cover(vocals.song, role: .vocals, pulse: pulse) }
            }
        }
        .frame(width: side * 1.75, height: side * 1.14)
        .animation(.spring(duration: 0.55, bounce: 0.22), value: model.swapTurn)
    }

    private func cover(_ song: Song, role: MashupModel.Role, pulse: Double) -> some View {
        let front = role == .vocals
        return MashupCoverCard(song: song, symbol: role.symbol, side: side)
            .equatable()
            .scaleEffect((front ? 1 : 0.84) * (1 + 0.03 * pulse))
            .rotationEffect(.degrees(front ? -4 : 5))
            .offset(x: front ? -side * 0.34 : side * 0.36, y: front ? side * 0.05 : -side * 0.05)
            .zIndex(front ? 1 : 0)
            .id(song.id)
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
            .onTapGesture { onPick(role) }
            .accessibilityElement()
            .accessibilityLabel(front ? Text("Vocals") : Text("Music"))
            .accessibilityValue(Text("\(song.title.titleDisplay), \(song.artist.artistDisplay)"))
            .accessibilityAddTraits(.isButton)
    }
}

/// A cover with its role's badge and its shadow: built once, then only
/// moved and scaled.
private struct MashupCoverCard: View, Equatable {
    let song: Song
    let symbol: String
    let side: CGFloat

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.song.id == b.song.id && a.symbol == b.symbol && a.side == b.side
    }

    var body: some View {
        ArtworkImage(source: song.artworkSource, cornerRadius: side * 0.08, points: side)
            .frame(width: side, height: side)
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: side * 0.24, height: side * 0.24)
                    .glassEffect(.regular, in: Circle())
                    .padding(side * 0.05)
            }
            .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
    }
}

/// The line the vocals are singing.
struct MashupLyricLine: View {
    let clock: MashupClock

    var body: some View {
        ZStack {
            if let line = clock.line {
                Text(line)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .id(clock.lineIndex)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 12)).combined(with: .scale(scale: 0.96)),
                        removal: .opacity.combined(with: .offset(y: -12))
                    ))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.smooth(duration: 0.35), value: clock.lineIndex)
    }
}

/// Where the mashup is, to seek through it.
struct MashupProgress: View {
    let model: MashupModel

    var body: some View {
        VStack(spacing: 6) {
            LiquidGlassSeekSlider(value: model.clock.time, duration: max(model.duration, 1)) { model.seek(to: $0) }
                .frame(height: 24)
            HStack {
                Text(Self.clock(model.clock.time))
                Spacer()
                Text(model.status ?? "")
                    .lineLimit(1)
                    .contentTransition(.numericText())
                Spacer()
                Text("-" + Self.clock(model.duration - model.clock.time))
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.55))
            .animation(.smooth, value: model.status)
        }
        .disabled(!model.canPlay)
    }

    static func clock(_ time: TimeInterval) -> String {
        let seconds = max(0, Int(time))
        return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }
}

/// Each cover's color, one above the other.
private struct MashupBackground: View {
    let model: MashupModel

    var body: some View {
        ZStack {
            Color.black
            LinearGradient(colors: [model.vocalsBackdrop, model.musicBackdrop], startPoint: .top, endPoint: .bottom)
                .opacity(0.95)
        }
        .animation(.smooth(duration: 0.8), value: model.vocals?.song.id)
        .animation(.smooth(duration: 0.8), value: model.music?.song.id)
    }
}

/// The vocals over the music, the playhead in the middle. Drag the vocals to
/// move them along the music; drag the music to go through it.
private struct MashupTimeline: View {
    let model: MashupModel
    let isCovered: Bool
    @State private var lane: MashupModel.Role?
    @State private var slideStart: TimeInterval = 0
    @State private var scrubStart: TimeInterval = 0
    @State private var scrubTime: TimeInterval?
    @State private var beatTick = 0

    static let pointsPerSecond: CGFloat = 32
    static let laneHeight: CGFloat = 54
    static let gap: CGFloat = 10
    /// The waves are drawn this many seconds at a time, wider than the
    /// screen, and slid along in between.
    static let window: TimeInterval = 2
    static let margin: CGFloat = CGFloat(window) * pointsPerSecond + 8

    struct Beats: Equatable {
        var offset: TimeInterval
        var period: TimeInterval
    }

    struct Lane: Equatable {
        var stem: [Float]
        var mix: [Float]
        var color: Color
        /// Where bar `i` is heard, and the beats heard.
        var start: TimeInterval
        var stretch: Double
        var beats: Beats?
        /// Where the music, rearranged, jumps.
        var cuts: [TimeInterval] = []
    }

    var body: some View {
        // Read here so changes redraw, even paused.
        let vocals = model.vocals.map { side in
            Lane(stem: side.vocalBars, mix: side.mixBars, color: model.vocalsColor, start: model.offset, stretch: 1 / model.speed,
                 beats: side.grid.map { Beats(offset: model.offset + $0.offset / model.speed, period: $0.period / model.speed) })
        }
        let seams = model.seams ?? []
        let music = model.music.map { side in
            Lane(stem: MashupModel.heard(side.musicBars, seams: seams, missing: -1),
                 mix: MashupModel.heard(side.mixBars, seams: seams, missing: 0),
                 color: model.musicColor, start: 0, stretch: 1,
                 beats: side.grid.map { Beats(offset: $0.offset, period: $0.period) },
                 cuts: seams.map { Double($0.at) / StageTrack.sampleRate })
        }
        let scrub = scrubTime
        let paused = !model.isPlaying || model.isWaiting || isCovered
        // Paused, it's drawn again when the time changes (a seek); playing,
        // the timeline does it.
        let _ = paused ? model.clock.time : 0
        ZStack {
            Canvas { context, size in
                let top = CGRect(x: 0, y: 0, width: size.width, height: Self.laneHeight)
                let bottom = CGRect(x: 0, y: Self.laneHeight + Self.gap, width: size.width, height: Self.laneHeight)
                for rect in [top, bottom] {
                    context.fill(Path(roundedRect: rect, cornerRadius: 14, style: .continuous), with: .color(.white.opacity(0.07)))
                }
            }
            GeometryReader { geometry in
                let width = geometry.size.width
                // Each frame only slides the waves: they're drawn again
                // every two seconds, or when they change.
                TimelineView(.animation(paused: paused)) { _ in
                    let time = scrub ?? model.displayTime
                    let anchor = (time / Self.window).rounded(.down) * Self.window
                    let shift = CGFloat(time - anchor) * Self.pointsPerSecond
                    VStack(spacing: Self.gap) {
                        Self.row(vocals, anchor: anchor, shift: shift, width: width)
                        Self.row(music, anchor: anchor, shift: shift, width: width)
                    }
                }
            }
            Canvas { context, size in
                let x = size.width / 2
                var playhead = Path()
                playhead.addRoundedRect(in: CGRect(x: x - 1, y: -4, width: 2, height: size.height + 8), cornerSize: CGSize(width: 1, height: 1))
                context.fill(playhead, with: .color(.white))
            }
        }
        .frame(height: Self.laneHeight * 2 + Self.gap)
        .contentShape(Rectangle())
        .gesture(drag)
        .sensoryFeedback(.selection, trigger: beatTick)
        .sensoryFeedback(.impact(weight: .light), trigger: lane != nil)
        .accessibilityElement()
        .accessibilityLabel("Vocals Position")
        .accessibilityValue(Text(Duration.seconds(model.offset).formatted(.units(allowed: [.seconds], width: .wide, fractionalPart: .show(length: 1)))))
        .accessibilityAdjustableAction { direction in
            model.nudge(direction == .increment ? 1 : -1)
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if lane == nil {
                    lane = value.startLocation.y < Self.laneHeight + Self.gap / 2 ? .vocals : .music
                    slideStart = model.offset
                    scrubStart = model.displayTime
                }
                let moved = TimeInterval(value.translation.width / Self.pointsPerSecond)
                if lane == .vocals {
                    if model.slide(to: slideStart + moved) { beatTick += 1 }
                } else {
                    scrubTime = min(max(0, scrubStart - moved), model.duration)
                }
            }
            .onEnded { _ in
                if lane == .vocals {
                    model.endSlide()
                } else if let scrubTime {
                    model.seek(to: scrubTime)
                }
                scrubTime = nil
                lane = nil
            }
    }

    /// A lane's waves: heard (left of the playhead) in its color, still to
    /// come in half of it, each half cut from the same drawing.
    @ViewBuilder
    private static func row(_ lane: Lane?, anchor: TimeInterval, shift: CGFloat, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            if let lane, width > 0 {
                ForEach([true, false], id: \.self) { heard in
                    MashupWaves(lane: lane, anchor: anchor, heard: heard)
                        .equatable()
                        .frame(width: width + 2 * margin, height: laneHeight)
                        .offset(x: -margin - shift - (heard ? 0 : width / 2))
                        .frame(width: width / 2, height: laneHeight, alignment: .leading)
                        .clipped()
                }
            }
        }
        .frame(width: max(width, 0), height: laneHeight, alignment: .leading)
    }

    fileprivate static func draw(_ lane: Lane, in rect: CGRect, time: TimeInterval, heard: Bool, context: inout GraphicsContext) {
        let pps = Double(pointsPerSecond)
        let center = Double(rect.midX)
        let span = Double(rect.width) / 2 / pps + 0.3
        let perBar = lane.stretch / MashupSide.barsPerSecond
        let first = max(0, Int(((time - span - lane.start) / perBar).rounded(.down)))
        let last = min(max(lane.mix.count, lane.stem.count) - 1, Int(((time + span - lane.start) / perBar).rounded(.up)))
        let width = max(1.2, min(2.2, perBar * pps * 0.62))
        let height = Double(rect.height) - 14
        var separated = Path()
        var unseparated = Path()
        if first <= last {
            for i in first...last {
                let x = center + (lane.start + Double(i) * perBar - time) * pps
                let stem = i < lane.stem.count ? lane.stem[i] : -1
                let level = stem >= 0 ? stem : (i < lane.mix.count ? lane.mix[i] * 0.8 : 0.05)
                let h = max(2, Double(level) * height)
                let bar = CGRect(x: x - width / 2, y: Double(rect.midY) - h / 2, width: width, height: h)
                let path = Path(roundedRect: bar, cornerRadius: width / 2)
                if stem < 0 {
                    unseparated.addPath(path)
                } else {
                    separated.addPath(path)
                }
            }
        }
        context.fill(unseparated, with: .color(.white.opacity(0.14)))
        context.fill(separated, with: .color(heard ? lane.color : lane.color.opacity(0.5)))
        // The beats, where the song is.
        let end = lane.start + Double(max(lane.mix.count, lane.stem.count)) * perBar
        let from = max(time - span, lane.start), to = min(time + span, end)
        if let beats = lane.beats, beats.period > 0.2, from < to {
            var ticks = Path()
            let k0 = Int(((from - beats.offset) / beats.period).rounded(.up))
            let k1 = Int(((to - beats.offset) / beats.period).rounded(.down))
            if k0 <= k1 {
                for k in k0...k1 {
                    let x = center + (beats.offset + Double(k) * beats.period - time) * pps
                    ticks.addRect(CGRect(x: x - 0.5, y: Double(rect.minY) + 3, width: 1, height: 5))
                    ticks.addRect(CGRect(x: x - 0.5, y: Double(rect.maxY) - 8, width: 1, height: 5))
                }
            }
            context.fill(ticks, with: .color(.white.opacity(0.3)))
        }
        // The seams of the rearranged music, faint.
        var cuts = Path()
        for cut in lane.cuts where abs(cut - time) < span {
            let x = center + (cut - time) * pps
            cuts.addRoundedRect(in: CGRect(x: x - 0.5, y: Double(rect.minY) + 4, width: 1, height: Double(rect.height) - 8),
                                cornerSize: CGSize(width: 0.5, height: 0.5))
        }
        if !cuts.isEmpty { context.fill(cuts, with: .color(.white.opacity(heard ? 0.55 : 0.35))) }
    }
}

/// A lane's waves around `anchor`, wider than the screen on each side by the
/// timeline's margin: drawn once, then slid.
private struct MashupWaves: View, Equatable {
    let lane: MashupTimeline.Lane
    let anchor: TimeInterval
    let heard: Bool

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.lane == b.lane && a.anchor == b.anchor && a.heard == b.heard
    }

    var body: some View {
        Canvas { context, size in
            MashupTimeline.draw(lane, in: CGRect(origin: .zero, size: size), time: anchor, heard: heard, context: &context)
        }
    }
}
