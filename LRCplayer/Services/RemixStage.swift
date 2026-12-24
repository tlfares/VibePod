import Accelerate
import AVFoundation
import Foundation
import os
import QuartzCore
import Synchronization

// MARK: - From one version to another

extension RemixRecipe {
    /// Where a block starts, in bars.
    func start(of index: Int) -> Int { blocks[..<min(index, blocks.count)].reduce(0) { $0 + $1.bars } }

    /// The block playing at a beat of the remix, and how far into it.
    func block(atBeat beat: Double) -> (index: Int, beat: Double)? {
        guard !blocks.isEmpty else { return nil }
        var start = 0.0
        for (i, block) in blocks.enumerated() {
            let length = Double(block.bars * 4)
            if beat < start + length || i == blocks.count - 1 { return (i, max(0, beat - start)) }
            start += length
        }
        return nil
    }

    func time(ofBeat beat: Double) -> TimeInterval { beat * 60 / bpm }
    func beat(at time: TimeInterval) -> Double { time * bpm / 60 }

    /// How it's heard at a beat: the song's beat, where its voice is.
    func songBeat(atBeat beat: Double) -> Double? {
        block(atBeat: beat).map { Double(blocks[$0.index].beat) + $0.beat / beats }
    }

    /// Where the song is as the remix plays: a cue each time it jumps, and
    /// every four bars or so of one whose tempo drifts.
    func cues(_ song: RemixSong) -> [RemixCue] {
        var cues: [RemixCue] = []
        var start = 0.0
        for block in blocks {
            let length = Double(block.bars * 4)
            let step = song.isSteady ? length : min(16, length)
            var into = 0.0
            while into < length {
                let next = min(length, into + step)
                let from = song.time(atBeat: Double(block.beat) + into / beats)
                let to = song.time(atBeat: Double(block.beat) + next / beats)
                let at = time(ofBeat: start + into)
                let rate = (to - from) / time(ofBeat: next - into)
                // Going on from where it was, as fast: the same cue.
                if let last = cues.last, abs(last.time + (at - last.at) * last.rate - from) < 0.03, abs(last.rate - rate) < 0.001 {
                    into = next
                    continue
                }
                cues.append(RemixCue(at: at, time: from, rate: rate))
                into = next
            }
            start += length
        }
        return cues
    }

    /// Where another version of the remix goes on from a beat of this one:
    /// the same section when it's still there, the same words in the same
    /// kind of section otherwise. A bar stays a bar: same place in it.
    func follow(from beat: Double, to other: RemixRecipe) -> Double {
        // Still at the very start: so is the other.
        guard beat >= 1, let here = block(atBeat: beat), !other.blocks.isEmpty else { return 0 }
        let old = blocks[here.index]
        // To or from the song kept whole: where the song is counts first.
        let isInside = style.keepsSong == other.style.keepsSong ? 3.0 : 6
        let stretch = other.beats / beats
        if let same = other.blocks.firstIndex(where: { $0.id == old.id }) {
            let into = other.blocks[same].beat == old.beat ? here.beat * stretch : here.beat
            return Double(other.start(of: same) * 4) + min(into, Double(other.blocks[same].bars * 4) - 0.5)
        }
        let song = Double(old.beat) + here.beat / beats
        let progress = Double(blocks[..<here.index].filter { $0.role == old.role }.count)
        var best: (score: Double, beat: Double)?
        var start = 0.0
        var seen = 0.0
        for block in other.blocks {
            let length = Double(block.bars * 4)
            let into = (song - Double(block.beat)) * other.beats
            let inside = into >= 0 && into < length
            var score = 0.0
            if inside { score += isInside }
            if block.role == old.role { score += 2 - 0.4 * abs(seen - progress); seen += 1 }
            if block.sings == old.sings { score += 1.5 }
            // Around the same time in the remix, all else equal.
            score -= abs(start / Double(max(1, other.barCount * 4)) - beat / Double(max(1, barCount * 4)))
            if score > best?.score ?? -.infinity {
                // Elsewhere: the same beat of the bar, from the section's start.
                best = (score, start + (inside ? into : min(length - 1, (here.beat * stretch).truncatingRemainder(dividingBy: 4))))
            }
            start += length
        }
        return best?.beat ?? 0
    }
}

// MARK: - One version of the remix

/// A remix as it's written, played into memory a stretch at a time, the
/// one being heard first.
final class RemixTake: @unchecked Sendable {
    let song: RemixSong
    let recipe: RemixRecipe
    let stems: RemixStems
    let score: RemixScore
    let count: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    /// The sample wanted next: made first.
    let focus = Atomic<Int>(0)

    private let size: Int
    let pieces: Int
    private let ready: UnsafeMutablePointer<UInt8>
    private let readyCount = Atomic<Int>(0)
    private let taken: OSAllocatedUnfairLock<[Bool]>
    private let stopped = Atomic<Bool>(false)
    /// Another version is on its way: only what's heard until then.
    let isLeaving = Atomic<Bool>(false)

    init(song: RemixSong, recipe: RemixRecipe, stems: RemixStems, singer: RemixSinger) {
        self.song = song
        self.recipe = recipe
        self.stems = stems
        score = RemixComposer.compose(song, recipe, singer: singer)
        count = max(1, score.length)
        left = StageTrack.zeroed(count)
        right = StageTrack.zeroed(count)
        size = max(44_100, Int(score.beat * 16))
        pieces = (count + size - 1) / size
        ready = .allocate(capacity: pieces)
        ready.initialize(repeating: 0, count: pieces)
        taken = OSAllocatedUnfairLock(initialState: [Bool](repeating: false, count: pieces))
    }

    deinit {
        free(left)
        free(right)
        ready.deallocate()
    }

    var isComplete: Bool { readyCount.load(ordering: .acquiring) >= pieces }
    var fraction: Double { Double(readyCount.load(ordering: .relaxed)) / Double(pieces) }

    /// Read on the audio thread.
    @inline(__always) func isReady(from: Int, to: Int) -> Bool {
        _ = readyCount.load(ordering: .acquiring)
        var piece = min(pieces - 1, max(0, from / size))
        let last = min(pieces - 1, max(0, to / size))
        while piece <= last {
            if ready[piece] == 0 { return false }
            piece += 1
        }
        return true
    }

    private static let queue = DispatchQueue(label: "RemixTake.render", qos: .userInitiated, attributes: .concurrent)

    /// Starts playing it into memory; `stop()` gives up on it.
    func start() {
        let workers = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        for _ in 0..<workers {
            Self.queue.async { [weak self] in
                while let self, let piece = self.next() { self.render(piece) }
            }
        }
    }

    func stop() { stopped.store(true, ordering: .relaxed) }

    /// From where it's heard to the end, then what's before.
    private func next() -> Int? {
        guard !stopped.load(ordering: .relaxed) else { return nil }
        let wanted = min(pieces - 1, max(0, focus.load(ordering: .relaxed) / size))
        if isLeaving.load(ordering: .relaxed), isReady(from: wanted * size, to: min(count - 1, (wanted + 2) * size)) { return nil }
        return taken.withLock { taken in
            guard let piece = taken[wanted...].firstIndex(of: false) ?? taken[..<wanted].lastIndex(of: false) else { return nil }
            taken[piece] = true
            return piece
        }
    }

    private func render(_ piece: Int) {
        let from = piece * size, to = min(count, from + size)
        autoreleasepool {
            RemixMixer.render(score, stems, voiceLevel: song.voiceLevel, musicLevel: song.musicLevel, from: from, to: to, intoLeft: left + from, right: right + from)
        }
        ready[piece] = 1
        readyCount.add(1, ordering: .releasing)
    }

    /// How loud each of `bins` slices is, 0 to 1; nil where it isn't made yet.
    func overview(_ bins: Int) -> [Float?] {
        (0..<bins).map { bin in
            let from = Int(Double(count) * Double(bin) / Double(bins)), to = min(count, Int(Double(count) * Double(bin + 1) / Double(bins)))
            guard to > from, isReady(from: from, to: to - 1) else { return nil }
            var l: Float = 0, r: Float = 0
            vDSP_rmsqv(left + from, 1, &l, vDSP_Length(to - from))
            vDSP_rmsqv(right + from, 1, &r, vDSP_Length(to - from))
            let db = 20 * log10f(max((l + r) / 2, 1e-5))
            return min(1, max(0.06, (db + 34) / 27))
        }
    }

    /// The whole remix to an AAC file (once complete).
    func export(to url: URL, progress: (Double) -> Void) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: StageTrack.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 256_000
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk)),
              let channels = buffer.floatChannelData else { throw CocoaError(.fileWriteUnknown) }
        let fade = Int(0.9 * StageTrack.sampleRate)
        var m = 0
        while m < count {
            if Task.isCancelled { throw CancellationError() }
            let n = min(chunk, count - m)
            for i in 0..<n {
                // What's still ringing at the very end goes gently.
                let toEnd = count - (m + i)
                let g = toEnd < fade ? sinf(Float(toEnd) / Float(fade) * .pi / 2) : 1
                channels[0][i] = left[m + i] * g
                channels[1][i] = right[m + i] * g
            }
            buffer.frameLength = AVAudioFrameCount(n)
            try file.write(from: buffer)
            m += n
            progress(Double(m) / Double(count))
        }
    }

    /// 0…1, peaking on each kick; exactly 0 once it's too small to see.
    func pulse(at time: TimeInterval) -> Double {
        let sample = Int(time * StageTrack.sampleRate)
        var low = 0, high = score.kicks.count
        while low < high {
            let middle = (low + high) / 2
            if score.kicks[middle] <= sample { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return 0 }
        let since = Double(sample - score.kicks[low - 1]) / StageTrack.sampleRate
        let pulse = exp(-since * 9)
        return pulse < 0.01 ? 0 : pulse
    }
}

// MARK: - Stage

/// Plays the remix. A new version takes over from the one heard as soon as
/// it's ready there, without a gap.
final class RemixStage: @unchecked Sendable {
    /// The version to go on with, and where: sample `from` of the one heard
    /// is `to` of it, running `rate` times as fast.
    private struct Change {
        var take: RemixTake
        var from: Int
        var to: Int
        var rate: Double
        var generation: Int

        @inline(__always) func position(_ cursor: Int) -> Int {
            min(take.count - 1, max(0, to + Int(Double(cursor - from) * rate)))
        }
    }

    private static let fade = 1_024
    /// Ready that far ahead before it takes over.
    private static let lead = 22_050

    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var configurationObserver: NSObjectProtocol?
    private let pending = OSAllocatedUnfairLock<Change?>(initialState: nil)
    // Main thread only.
    private(set) var take: RemixTake?
    private var change: Change?
    private var generation = 0
    /// Kept until the audio thread is done with them.
    private var retired: [(take: RemixTake, generation: Int)] = []
    private var latency: TimeInterval = 0
    // Audio thread only.
    private var playingTake: RemixTake?
    private var cursor = 0
    private var previous: RemixTake?
    private var previousCursor = 0
    private var crossfade = 0
    private var fadeIn = 0

    private let playing = Atomic<Bool>(false)
    private let waiting = Atomic<Bool>(false)
    private let seekTarget = Atomic<Int>(-1)
    private let position = Atomic<Int>(0)
    private let stamp = Atomic<UInt64>(0)
    /// The last change the audio thread went over to.
    private let settled = Atomic<Int>(0)

    deinit { stop() }

    var isPlaying: Bool { playing.load(ordering: .relaxed) }
    var isWaiting: Bool { waiting.load(ordering: .relaxed) }
    /// A new version is on its way.
    var isChanging: Bool { change != nil }
    /// The version asked for last, heard yet or not.
    var latest: RemixTake? { change?.take ?? take }

    private var heard: Int {
        let rendered = position.load(ordering: .relaxed)
        guard isPlaying, !isWaiting else { return rendered }
        let elapsed = CACurrentMediaTime() - Double(bitPattern: stamp.load(ordering: .relaxed))
        return max(0, rendered + Int((min(max(elapsed, 0), 0.1) - latency) * StageTrack.sampleRate))
    }

    /// What's heard now, in seconds of the latest version.
    var time: TimeInterval {
        settle()
        let sample = change?.position(heard) ?? heard
        return Double(sample) / StageTrack.sampleRate
    }

    /// Goes on with another version, from where the one heard is.
    func go(to new: RemixTake) {
        settle()
        guard let take else {
            self.take = new
            apply(new, at: min(position.load(ordering: .relaxed), new.count - 1))
            return
        }
        let here = position.load(ordering: .relaxed)
        // From the version on its way if there's one: a seek went to it.
        let via = self.change
        if let via, via.take !== new { via.take.stop() }
        let old = via?.take.recipe ?? take.recipe, next = new.recipe
        let beat = old.follow(from: old.beat(at: Double(via?.position(here) ?? here) / StageTrack.sampleRate), to: next)
        generation += 1
        let change = Change(take: new, from: here, to: Int(next.time(ofBeat: beat) * StageTrack.sampleRate),
                            rate: (via?.rate ?? 1) * (next.beats / next.bpm) / (old.beats / old.bpm), generation: generation)
        new.focus.store(change.position(here), ordering: .relaxed)
        take.isLeaving.store(true, ordering: .relaxed)
        if engine.isRunning {
            self.change = change
            pending.withLock { $0 = change }
        } else {
            // Nothing's heard: it changes at once.
            retired.append((take, generation))
            pending.withLock { $0 = nil }
            self.change = nil
            self.take = new
            apply(new, at: change.position(here))
            settled.store(generation, ordering: .releasing)
        }
        prune()
    }

    /// Another song: nothing left of the one before.
    func clear() {
        pause()
        engine.stop()
        pending.withLock { $0 = nil }
        change?.take.stop()
        change = nil
        take?.stop()
        take = nil
        playingTake = nil
        previous = nil
        crossfade = 0
        retired = []
        position.store(0, ordering: .relaxed)
        cursor = 0
        seekTarget.store(-1, ordering: .relaxed)
        waiting.store(false, ordering: .relaxed)
    }

    /// The engine isn't running: straight to the audio thread's state.
    private func apply(_ take: RemixTake, at sample: Int) {
        playingTake = take
        previous = nil
        crossfade = 0
        cursor = sample
        position.store(sample, ordering: .relaxed)
        take.focus.store(sample, ordering: .relaxed)
    }

    /// Notices that the audio thread went over to the new version.
    private func settle() {
        guard let change, settled.load(ordering: .acquiring) >= change.generation else { return }
        if let take {
            take.stop()
            retired.append((take, change.generation + 1))
        }
        take = change.take
        self.change = nil
    }

    /// Called now and then: what's wanted next, and what can go.
    func tend() {
        settle()
        let here = position.load(ordering: .relaxed)
        take?.focus.store(here, ordering: .relaxed)
        if let change { change.take.focus.store(change.position(here) + Self.lead / 2, ordering: .relaxed) }
        prune()
    }

    private func prune() {
        guard !retired.isEmpty else { return }
        // The one before still fades out for a moment after the switch.
        if !engine.isRunning || !fading.load(ordering: .acquiring) {
            let done = settled.load(ordering: .acquiring)
            retired.removeAll { $0.generation <= done + 1 && $0.take !== take && $0.take !== change?.take }
        }
    }

    private let fading = Atomic<Bool>(false)

    func play() {
        guard let take = latest else { return }
        if change == nil, position.load(ordering: .relaxed) >= take.count - 1 { seek(to: 0) }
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
        #if canImport(UIKit)
        let session = AVAudioSession.sharedInstance()
        latency = session.outputLatency + session.ioBufferDuration
        #endif
        if !engine.isRunning { try? engine.start() }
    }

    /// Stops where it's heard, not where it's rendered ahead.
    func pause() {
        settle()
        let here = heard
        let wasPlaying = playing.exchange(false, ordering: .relaxed)
        if engine.isRunning { engine.pause() }
        waiting.store(false, ordering: .relaxed)
        if let change {
            // Straight to the version on its way.
            pending.withLock { $0 = nil }
            if let take { take.stop() }
            take = change.take
            self.change = nil
            settled.store(change.generation, ordering: .releasing)
            apply(change.take, at: change.position(here))
        } else if wasPlaying {
            seekTarget.store(here, ordering: .relaxed)
            position.store(here, ordering: .relaxed)
            take?.focus.store(here, ordering: .relaxed)
        }
        prune()
    }

    /// In seconds of the latest version.
    func seek(to time: TimeInterval) {
        settle()
        guard let target = latest else { return }
        let sample = min(target.count - 1, max(0, Int(time * StageTrack.sampleRate)))
        if var change {
            // Heard there as soon as it's ready.
            change.to = sample
            change.from = position.load(ordering: .relaxed)
            generation += 1
            change.generation = generation
            let moved = change
            self.change = moved
            pending.withLock { $0 = moved }
            moved.take.focus.store(sample, ordering: .relaxed)
            return
        }
        seekTarget.store(sample, ordering: .relaxed)
        position.store(sample, ordering: .relaxed)
        stamp.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        target.focus.store(sample, ordering: .relaxed)
    }

    func stop() {
        playing.store(false, ordering: .relaxed)
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.stop()
        if let node { engine.detach(node) }
        node = nil
        take?.stop()
        change?.take.stop()
    }

    private func render(_ frames: Int, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>) {
        outL.update(repeating: 0, count: frames)
        outR.update(repeating: 0, count: frames)
        let seek = seekTarget.exchange(-1, ordering: .relaxed)
        if seek >= 0 {
            cursor = seek
            fadeIn = Self.fade
            previous = nil
            crossfade = 0
        }
        let here = cursor
        // The new version, once it's ready where this one is.
        let next = pending.withLockIfAvailable { value -> Change? in
            guard let change = value else { return nil }
            let at = change.position(here)
            guard change.take.isReady(from: at, to: min(change.take.count - 1, at + Self.lead)) else { return nil }
            value = nil
            return change
        }
        if let next = next ?? nil {
            previous = playingTake
            previousCursor = cursor
            crossfade = Self.fade
            fading.store(true, ordering: .releasing)
            playingTake = next.take
            cursor = next.position(here)
            position.store(cursor, ordering: .relaxed)
            settled.store(next.generation, ordering: .releasing)
        }
        defer {
            position.store(cursor, ordering: .relaxed)
            stamp.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        }
        guard playing.load(ordering: .relaxed), let take = playingTake else { return }
        guard take.isReady(from: cursor, to: min(take.count - 1, cursor + frames - 1)) else {
            waiting.store(true, ordering: .relaxed)
            fadeIn = Self.fade
            return
        }
        waiting.store(false, ordering: .relaxed)
        for i in 0..<frames {
            let m = cursor + i
            guard m < take.count else { break }
            var l = take.left[m], r = take.right[m]
            if crossfade > 0, let previous {
                // As loud all along: two versions of the same moment.
                let w = Float(crossfade) / Float(Self.fade)
                let p = previousCursor + i
                if p < previous.count {
                    l = l * (1 - w) + previous.left[p] * w
                    r = r * (1 - w) + previous.right[p] * w
                } else {
                    l *= 1 - w
                    r *= 1 - w
                }
                crossfade -= 1
            }
            if fadeIn > 0 {
                let g = 1 - Float(fadeIn) / Float(Self.fade)
                l *= g
                r *= g
                fadeIn -= 1
            }
            outL[i] = l
            outR[i] = r
        }
        previousCursor += frames
        if crossfade == 0, previous != nil {
            previous = nil
            fading.store(false, ordering: .releasing)
        }
        cursor += frames
        if cursor >= take.count {
            cursor = take.count - 1
            playing.store(false, ordering: .relaxed)
        }
    }
}
