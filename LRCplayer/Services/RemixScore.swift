import Foundation

// MARK: - Styles

enum RemixStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case house, frenchTouch, festival, drumAndBass, futureBass, phonk, hardstyle, reggaeton, synthwave, lofi, slowed, spedUp

    var id: String { rawValue }

    /// The tempos it's played at, and its own.
    var tempos: ClosedRange<Double> {
        switch self {
        case .house: 116...130
        case .frenchTouch: 110...128
        case .festival: 122...134
        case .drumAndBass: 164...180
        case .futureBass: 134...160
        case .phonk: 122...148
        case .hardstyle: 144...162
        case .reggaeton: 86...108
        case .synthwave: 88...122
        case .lofi: 66...94
        case .slowed, .spedUp: 30...260
        }
    }

    var favourite: Double {
        switch self {
        case .house: 124
        case .frenchTouch: 120
        case .festival: 128
        case .drumAndBass: 174
        case .futureBass: 146
        case .phonk: 134
        case .hardstyle: 152
        case .reggaeton: 97
        case .synthwave: 106
        case .lofi: 80
        case .slowed: 90
        case .spedUp: 140
        }
    }

    /// How much is going on in it, 0 to 1.
    var intensity: Double {
        switch self {
        case .slowed: 0
        case .lofi: 0.1
        case .spedUp: 0.5
        case .synthwave: 0.45
        case .reggaeton: 0.5
        case .house: 0.62
        case .frenchTouch: 0.6
        case .futureBass: 0.7
        case .phonk: 0.75
        case .festival: 0.82
        case .drumAndBass: 0.9
        case .hardstyle: 1
        }
    }

    /// The song itself, whole, slower or faster (its pitch with it): how fast
    /// it's usually played, and can be. The others make new music around it.
    var speed: (usual: Double, range: ClosedRange<Double>)? {
        switch self {
        case .slowed: (0.85, 0.7...1)
        case .spedUp: (1.25, 1...1.5)
        default: nil
        }
    }

    var keepsSong: Bool { speed != nil }

    /// Bars in a phrase: slower ones breathe in fours.
    var phrase: Int { self == .lofi || self == .reggaeton || self == .synthwave ? 4 : 8 }
}

// MARK: - Recipe

/// A stretch of the remix: what it does, and which of the song it plays.
struct RemixBlock: Codable, Hashable, Sendable, Identifiable {
    enum Role: String, Codable, Sendable, CaseIterable {
        case intro, verse, build, drop, hook, breakdown, outro
    }
    var id = UUID()
    var role: Role
    /// The remix's bars.
    var bars: Int
    /// The song's beat it starts from.
    var beat: Int
    /// The song's voice is in it.
    var sings: Bool
}

enum RemixLayer: String, Codable, Sendable, CaseIterable, Identifiable {
    case drums, bass, synths, chops, original
    var id: String { rawValue }
}

/// All there is to a remix, besides the song.
struct RemixRecipe: Codable, Hashable, Sendable {
    var style: RemixStyle
    /// The remix's tempo, and how many of its beats make one of the song's.
    var bpm: Double
    var beats: Double
    var semitones = 0
    var energy = 0.6
    /// How much of the song's own music stays.
    var original = 0.5
    /// How far the voice stands out, 0 to 1: in balance in the middle, which
    /// is also what remixes made before there was a choice have.
    var voice: Double?
    var seed = 1
    var blocks: [RemixBlock]
    var muted: Set<RemixLayer> = []
    /// Its sections were changed by hand: kept from style to style.
    var isArranged = false

    /// Whether both would sound the same, however they were made.
    func sounds(like other: RemixRecipe) -> Bool {
        style == other.style && seed == other.seed && semitones == other.semitones && muted == other.muted
            && abs(bpm - other.bpm) < 0.01 && beats == other.beats
            && abs(energy - other.energy) < 0.005 && abs(original - other.original) < 0.005
            && abs((voice ?? 0.5) - (other.voice ?? 0.5)) < 0.005
            && blocks.count == other.blocks.count
            && zip(blocks, other.blocks).allSatisfy { $0.role == $1.role && $0.bars == $1.bars && $0.beat == $1.beat && $0.sings == $1.sings }
    }

    var barCount: Int { blocks.reduce(0) { $0 + $1.bars } }
    var barLength: TimeInterval { 240 / bpm }
    var duration: TimeInterval { Double(barCount) * barLength + tail }
    /// What's left ringing after the last bar.
    var tail: TimeInterval { style == .slowed ? 4 : 1.5 }
}

// MARK: - Arranger

/// Builds the remix from the song's parts: verses over a lighter groove, a
/// build before each chorus, the chorus as the drop, then a drop of its own.
enum RemixArranger {
    /// The tempo a style would take the song to, and how far it is.
    static func tempo(_ song: RemixSong, _ style: RemixStyle, beats: Double? = nil) -> (bpm: Double, beats: Double, cost: Double) {
        tempo(song.bpm, style, beats: beats)
    }

    /// A slowed down voice drags: the style is played faster than usual
    /// instead, within reason. Lo-fi is meant to be slow.
    static func tempo(_ songTempo: Double, _ style: RemixStyle, beats only: Double? = nil) -> (bpm: Double, beats: Double, cost: Double) {
        if let speed = style.speed { return (songTempo * speed.usual, 1, 0) }
        let usual = style.tempos, slowest = 0.95, fastest = usual.upperBound * 1.15
        var best = (bpm: style.favourite, beats: only ?? 1, cost: Double.infinity)
        for beats in only.map({ [$0] }) ?? [0.5, 1, 2] {
            let own = songTempo * beats
            var bpm = min(max(own, usual.lowerBound), usual.upperBound)
            if style != .lofi { bpm = max(bpm, min(own * slowest, fastest)) }
            let speed = bpm / own
            var cost = 5 * abs(log2(speed)) + 0.8 * abs(log2(bpm / style.favourite)) + (beats == 0.5 ? 0.35 : 0)
            if style != .lofi {
                cost += 20 * max(0, log2(slowest / speed)) + 4 * max(0, log2(speed / 1.25)) + 3 * max(0, log2(bpm / usual.upperBound))
            }
            if cost < best.cost { best = (bpm, beats, cost) }
        }
        return best
    }

    /// The styles that suit the song most, best first.
    static func suggestions(_ song: RemixSong) -> [RemixStyle] {
        // A calm song is most fun turned upside down, but its tempo decides.
        // The ones that keep it whole suit any song: never suggested.
        RemixStyle.allCases.filter { !$0.keepsSong }.sorted { a, b in
            func cost(_ s: RemixStyle) -> Double { tempo(song, s).cost + (s == .lofi ? 0.55 : 0) + 0.25 * (1 - s.intensity) }
            return cost(a) < cost(b)
        }
    }

    static func recipe(_ song: RemixSong, _ style: RemixStyle, seed: Int = 1, energy: Double? = nil, original: Double? = nil) -> RemixRecipe {
        let (bpm, beats, _) = tempo(song, style)
        // Chords it isn't sure of: the song's own music carries more.
        let sure = song.chords.isEmpty ? 0 : song.chords.reduce(0) { $0 + Double($1.sure) } / Double(song.chords.count)
        var recipe = RemixRecipe(style: style, bpm: bpm, beats: beats, energy: energy ?? 0.6,
                                 original: original ?? min(0.75, max(0.3, 0.85 - 0.6 * sure)), seed: seed, blocks: [])
        recipe.blocks = blocks(song, recipe)
        return recipe
    }

    static func blocks(_ song: RemixSong, _ recipe: RemixRecipe) -> [RemixBlock] {
        let style = recipe.style, r = recipe.beats
        if style.keepsSong { return whole(song) }
        let phrase = style.phrase
        let sung = song.parts.filter { $0.kind == .verse || $0.kind == .chorus || $0.kind == .bridge }
        // Nobody sings: its loudest, most repeated parts are the drops.
        let voiceless = sung.isEmpty
        let parts = voiceless ? loudest(song) : sung
        guard let first = parts.first else { return [RemixBlock(role: .drop, bars: phrase, beat: 0, sings: false)] }
        let chorusBeat = (parts.first { $0.kind == .chorus } ?? first).start * 4

        // Parts sung one after the other stay so: whole bars of the remix,
        // counted from where the voice came in.
        struct Piece { var kind: RemixPart.Kind; var bars: Int; var beat: Int; var follows: Bool }
        var pieces: [Piece] = []
        var i = 0
        while i < parts.count {
            var j = i + 1
            while j < parts.count, parts[j].start == parts[j - 1].end { j += 1 }
            let origin = parts[i].start
            var cuts = parts[i..<j].map { Int((Double($0.start - origin) * r).rounded()) }
            cuts.append(max(1, Int((Double(parts[j - 1].end - origin) * r).rounded(.up))))
            for (k, part) in parts[i..<j].enumerated() where cuts[k + 1] > cuts[k] {
                let follows = k > 0
                // A bar or two on their own go with what's before.
                if follows, cuts[k + 1] - cuts[k] < 3, let last = pieces.indices.last {
                    pieces[last].bars += cuts[k + 1] - cuts[k]
                } else {
                    pieces.append(Piece(kind: part.kind, bars: cuts[k + 1] - cuts[k], beat: origin * 4 + Int(Double(cuts[k] * 4) / r), follows: follows))
                }
            }
            i = j
        }

        func ahead(_ beat: Int, _ bars: Int) -> Int { beat + Int(Double(bars * 4) / r) }
        var out: [RemixBlock] = []
        func add(_ role: RemixBlock.Role, _ bars: Int, _ beat: Int, sings: Bool) {
            guard bars > 0 else { return }
            out.append(RemixBlock(role: role, bars: bars, beat: beat, sings: sings && !voiceless))
        }
        let calm = style == .lofi
        let choruses = pieces.count(where: { $0.kind == .chorus })
        var chorus = 0, dropped = 0
        add(.intro, calm ? 4 : phrase, chorusBeat, sings: false)
        for (k, piece) in pieces.enumerated() {
            switch piece.kind {
            case .chorus:
                chorus += 1
                let climb = piece.bars >= 8 && phrase == 8 && style != .phonk ? 8 : 4
                var bars = piece.bars, beat = piece.beat
                if let last = out.last, last.role == .verse || last.role == .breakdown, last.sings || voiceless, piece.follows, last.bars > 4 {
                    // The end of what's before rises to it.
                    let bars = last.bars >= climb + 8 ? climb : 4
                    out[out.count - 1].bars -= bars
                    add(.build, bars, ahead(last.beat, out[out.count - 1].bars), sings: true)
                    dropped = 0
                } else if bars >= 24 || (out.last?.role == .drop && dropped >= 16 && bars >= 12) {
                    // A long one, or one after another: it starts over, bare,
                    // and rises on its own words.
                    let bare = bars >= 24 ? 8 : 4
                    let rise = bars >= 24 && climb == 8 ? 8 : 4
                    add(out.contains { $0.role == .drop } ? .breakdown : .verse, bare, beat, sings: true)
                    add(.build, rise, ahead(beat, bare), sings: true)
                    beat = ahead(beat, bare + rise)
                    bars -= bare + rise
                    dropped = 0
                } else if out.last?.role != .drop {
                    add(.build, 4, beat, sings: false)
                    dropped = 0
                }
                if bars >= 32 {
                    // Room to breathe in the middle.
                    add(.drop, 16, beat, sings: true)
                    add(.breakdown, 4, ahead(beat, 16), sings: true)
                    add(.build, 4, ahead(beat, 20), sings: true)
                    beat = ahead(beat, 24)
                    bars -= 24
                    dropped = 0
                }
                add(.drop, bars, beat, sings: true)
                dropped += bars
                // Its own drop: after the first chorus, the last, and
                // wherever the song itself goes on without a voice.
                let alone = k + 1 >= pieces.count || !pieces[k + 1].follows
                let next = k + 1 < pieces.count ? pieces[k + 1].kind : nil
                if next != .chorus, chorus == 1 || chorus == choruses || alone {
                    add(.hook, chorus == choruses && phrase == 8 && recipe.beats < 2 ? 16 : phrase, chorusBeat, sings: false)
                    dropped = 0
                }
            case .bridge:
                add(.breakdown, piece.bars, piece.beat, sings: true)
            default:
                if let last = out.last, last.role == .verse, last.bars >= 8, !piece.follows { add(.hook, 4, chorusBeat, sings: false) }
                add(.verse, piece.bars, piece.beat, sings: true)
            }
        }
        // The voice's last words over a last drop of its own.
        if !out.contains(where: { $0.role == .hook }) { add(.hook, phrase, chorusBeat, sings: false) }
        add(.outro, calm ? 4 : phrase, chorusBeat, sings: false)

        // Radio length: the longest of the middle goes first, a phrase at a
        // time, its end kept (it leads to what follows).
        func seconds() -> Double { Double(out.reduce(0) { $0 + $1.bars }) * 240 / recipe.bpm }
        let lastDrop = out.lastIndex { $0.role == .drop }.map { out[$0].id }, firstDrop = out.first { $0.role == .drop }?.id
        while seconds() > 225 {
            let middle = out.indices.filter { i in
                let b = out[i]
                return i > 1 && b.bars > 4 && b.role != .hook && b.role != .outro && b.role != .build && b.id != lastDrop && b.id != firstDrop
            }
            func weight(_ i: Int) -> Int { out[i].bars * (out[i].role == .drop ? 2 : 3) + i }
            guard let longest = middle.max(by: { weight($0) < weight($1) }) else { break }
            let cut = out[longest].bars > 12 ? 8 : 4
            out[longest].beat = ahead(out[longest].beat, cut)
            out[longest].bars -= cut
        }
        return out
    }

    /// The song's own parts in their own order, without the silence around.
    private static func whole(_ song: RemixSong) -> [RemixBlock] {
        // Nobody sings: a start, an end, and what's between.
        let voiceless = song.parts.allSatisfy { $0.kind == .intro || $0.kind == .instrumental || $0.kind == .outro }
        var blocks = song.parts.enumerated().map { index, part in
            let role: RemixBlock.Role = switch part.kind {
            case _ where voiceless: song.parts.count < 3 ? .hook : index == 0 ? .intro : index == song.parts.count - 1 ? .outro : .hook
            case .intro: .intro
            case .verse: .verse
            case .chorus: .drop
            case .instrumental: .hook
            case .bridge: .breakdown
            case .outro: .outro
            }
            return RemixBlock(role: role, bars: part.count, beat: part.start * 4, sings: true)
        }
        func isSilent(_ bar: Int) -> Bool { song.energy.indices.contains(bar) && song.energy[bar] <= 0.002 && song.sing[bar] == 0 }
        while let first = blocks.first, isSilent(first.beat / 4), blocks.count > 1 || first.bars > 1 {
            blocks[0].beat += 4
            blocks[0].bars -= 1
            if blocks[0].bars == 0 { blocks.removeFirst() }
        }
        while let last = blocks.last, isSilent(last.beat / 4 + last.bars - 1), blocks.count > 1 || last.bars > 1 {
            blocks[blocks.count - 1].bars -= 1
            if last.bars == 1 { blocks.removeLast() }
        }
        return blocks
    }

    /// Another version's number: other rhythms and bass lines for sure.
    static func seed(after old: Int) -> Int {
        func choices(_ seed: Int) -> [Int] {
            [1, 2].flatMap { role -> [Int] in
                var random = RemixRandom(seed &* 131 &+ role)
                return [random.below(3), random.below(3)]
            }
        }
        let now = choices(old)
        for _ in 0..<60 {
            let new = Int.random(in: 1...99_999), other = choices(new)
            if zip(now, other).count(where: { $0 != $1 }) >= 3, other[0] != now[0] { return new }
        }
        return old + 1
    }

    /// The same song in another style, what was chosen by hand kept.
    static func recipe(_ song: RemixSong, _ style: RemixStyle, like old: RemixRecipe) -> RemixRecipe {
        var new = recipe(song, style, seed: old.seed, energy: old.energy, original: old.original)
        new.semitones = old.semitones
        new.muted = old.muted
        new.voice = old.voice
        // Its own parts mean nothing to a style that keeps the song whole.
        guard old.isArranged, old.style.keepsSong == style.keepsSong else { return new }
        new.isArranged = true
        let stretch = new.beats / old.beats
        new.blocks = old.blocks.map { block in
            var block = block
            block.bars = max(1, Int((Double(block.bars) * stretch).rounded()))
            return block
        }
        return new
    }

    private static func loudest(_ song: RemixSong) -> [RemixPart] {
        var parts = song.parts
        func score(_ p: RemixPart) -> Float { song.energy[p.start..<min(p.end, song.energy.count)].reduce(0, +) / Float(max(1, p.count)) }
        let ranked = parts.map(score).sorted(by: >)
        guard !ranked.isEmpty else { return [] }
        let bar = ranked[ranked.count / 3]
        for i in parts.indices { parts[i].kind = score(parts[i]) >= bar ? .chorus : .verse }
        return parts
    }
}

// MARK: - Score

/// Where each part of the mix stands, from one end of a scene to the other.
struct RemixLevels: Sendable {
    var voice: Float = 1
    var voiceHigh: Float = 110
    var voiceRoom: Float = 0.12
    var voiceEcho: Float = 0
    var bed: Float = 0.5
    var bedHigh: Float = 160
    var bedLow: Float = 16_000
    /// How much the end of its range rings.
    var bedRing: Float = 1.3
    var synth: Float = 1
    var synthLow: Float = 18_000
    var synthRoom: Float = 0.2
    var drums: Float = 1
    var drumsHigh: Float = 20
    var bass: Float = 1
    var duck: Float = 0.6

    func to(_ o: RemixLevels, _ x: Float) -> RemixLevels {
        func line(_ a: Float, _ b: Float) -> Float { a + (b - a) * x }
        func curve(_ a: Float, _ b: Float) -> Float { a * powf(b / a, x) }
        return RemixLevels(voice: line(voice, o.voice), voiceHigh: curve(voiceHigh, o.voiceHigh), voiceRoom: line(voiceRoom, o.voiceRoom), voiceEcho: line(voiceEcho, o.voiceEcho),
                           bed: line(bed, o.bed), bedHigh: curve(bedHigh, o.bedHigh), bedLow: curve(bedLow, o.bedLow), bedRing: line(bedRing, o.bedRing),
                           synth: line(synth, o.synth), synthLow: curve(synthLow, o.synthLow), synthRoom: line(synthRoom, o.synthRoom),
                           drums: line(drums, o.drums), drumsHigh: curve(drumsHigh, o.drumsHigh), bass: line(bass, o.bass), duck: line(duck, o.duck))
    }
}

struct RemixScore: Sendable {
    struct Hit: Sendable { var at: Int; var drum: RemixDrum; var gain: Float; var pan: Float }
    struct Note: Sendable { var at: Int; var length: Int; var voice: RemixVoice; var midi: Float; var velocity: Float; var bright: Float; var leads = false }
    /// A piece of the song: its voice or music on the remix's beats (`from`
    /// in those), or a sung vowel straight from it, at `rate`.
    struct Clip: Sendable {
        enum Source: Sendable { case voice, bed, chop }
        var at: Int
        var count: Int
        var source: Source
        var from: Double
        var rate: Double = 1
        var gain: Float = 1
        var fadeIn = 0
        var fadeOut = 0
        var pan: Float = 0
    }
    /// Noise that climbs, or falls.
    struct Sweep: Sendable { var at: Int; var count: Int; var rises: Bool; var gain: Float }
    struct Scene: Sendable { var at: Int; var count: Int; var start: RemixLevels; var end: RemixLevels }

    var beat: Double
    var length: Int
    var hits: [Hit] = []
    var notes: [Note] = []
    var clips: [Clip] = []
    var sweeps: [Sweep] = []
    var scenes: [Scene] = []
    /// The breath before a drop: only the voice, and what's left ringing.
    var gaps: [Range<Int>] = []
    /// Where everything else makes room.
    var kicks: [Int] = []
    /// How long that lasts, in beats.
    var duckLength: Float = 0.5
    var roomSeconds: Float = 1.8
    /// Beats between echoes.
    var echo: Double = 0.75
    /// Old tape: the top gone, a little unsteady.
    var dust: Float = 0
    var loudness: Float = 1
    /// What brings each style's sounds to the same place in the mix.
    struct Trim: Sendable { var drums: Float = 1, bass: Float = 1, synths: Float = 1, leads: Float = 1 }
    var trim = Trim()
    /// How far the voice stands out, 0 to 1.
    var presence: Float = 0.5
    /// The song's own music is what's played, not what's left behind.
    var leadsSong = false
    /// How much it turns in on itself.
    var phaser: Float = 0
    /// Nothing but the song itself: how it's coloured.
    struct Colour: Sendable { var bass: Float; var top: Float; var air: Float; var room: Float; var damping: Float }
    var colour: Colour?
}

// MARK: - Composer

/// Writes every part, a bar at a time, from the song's chords and tune.
struct RemixComposer {
    let song: RemixSong
    let recipe: RemixRecipe
    private var score: RemixScore
    private var random: RemixRandom
    /// Rises a little for the last chorus.
    private var energy: Float
    private let lastDrop: UUID?
    private let spb: Double
    private let transpose: Float
    private let swing: Double
    /// Chords by half-bars of the remix, and the notes they're played with.
    private var voicings: [Int: [Int]] = [:]
    private let singer: RemixSinger

    static func compose(_ song: RemixSong, _ recipe: RemixRecipe, singer: RemixSinger) -> RemixScore {
        var composer = RemixComposer(song, recipe, singer)
        composer.write()
        return composer.score
    }

    private init(_ song: RemixSong, _ recipe: RemixRecipe, _ singer: RemixSinger) {
        self.song = song
        self.recipe = recipe
        self.singer = singer
        spb = 60 / recipe.bpm * 44_100
        random = RemixRandom(recipe.seed &* 7_919 &+ recipe.style.rawValue.utf8.reduce(0) { $0 * 31 + Int($1) })
        energy = Float(recipe.energy)
        lastDrop = recipe.blocks.last { $0.role == .drop }?.id
        transpose = Float(song.tuning) + Float(recipe.semitones)
        swing = switch recipe.style {
        case .lofi: 0.24
        case .house: 0.06
        case .frenchTouch: 0.07
        case .reggaeton: 0.05
        case .phonk: 0.04
        default: 0
        }
        score = RemixScore(beat: spb, length: Int(Double(recipe.barCount * 4) * spb + recipe.tail * 44_100))
        score.presence = Float(min(1, max(0, recipe.voice ?? 0.5)))
    }

    // MARK: Tools

    private func sample(_ beat: Double) -> Int { Int((beat * spb).rounded()) }

    private mutating func hit(_ drum: RemixDrum, _ bar: Int, _ step: Double, _ gain: Float, pan: Float = 0) {
        guard !recipe.muted.contains(.drums) else { return }
        var at = Double(bar * 4) + step / 4
        // The second and fourth sixteenths wait a little.
        if swing > 0, Int(step) % 2 == 1 { at += swing / 4 }
        let position = sample(at)
        if drum.isKick { score.kicks.append(position) }
        score.hits.append(.init(at: position, drum: drum, gain: gain * (drum.isKick ? 1 : 0.94 + 0.12 * random.unit()), pan: pan))
    }

    private mutating func note(_ voice: RemixVoice, _ beat: Double, _ length: Double, _ midi: Int, _ velocity: Float, bright: Float? = nil, leads: Bool = false) {
        guard !recipe.muted.contains(voice.isBass ? .bass : .synths) else { return }
        score.notes.append(.init(at: sample(beat), length: max(200, sample(length)), voice: voice, midi: Float(midi) + transpose, velocity: velocity, bright: bright ?? 0.25 + 0.6 * energy, leads: leads))
    }

    /// The song's beat under one of the remix's.
    private func source(_ block: RemixBlock, _ beat: Double) -> Double { Double(block.beat) + beat / recipe.beats }

    /// Bars of the song played round and round where nobody sings.
    private func loop(_ block: RemixBlock) -> Int? {
        guard recipe.style == .frenchTouch, !block.sings else { return nil }
        var choice = RemixRandom(recipe.seed &* 59 &+ 3)
        return min(block.bars, recipe.beats < 1 ? 4 : [2, 4, 2][choice.below(3)])
    }

    /// The chord most heard over a half-bar.
    private func chord(_ block: RemixBlock, _ half: Int) -> RemixChord {
        let half = loop(block).map { half % ($0 * 2) } ?? half
        guard !song.chords.isEmpty else { return RemixChord(root: song.key, minor: song.isMinor, sure: 0) }
        let from = source(block, Double(half * 2)), to = source(block, Double(half * 2 + 2))
        var weights: [RemixChord: Float] = [:]
        for b in Int(from)..<max(Int(from) + 1, Int(to.rounded(.up))) {
            var c = song.chords[min(song.chords.count - 1, max(0, b))]
            let sure = c.sure
            c.sure = 0
            weights[c, default: 0] += 0.3 + sure
        }
        var best = weights.max { ($0.value, $0.key.root) < ($1.value, $1.key.root) }!
        best.key.sure = min(1, best.value * Float(recipe.beats) / 2)
        return best.key
    }

    private var scale: [Int] { RemixAnalyzer.scale(song.key, song.isMinor) }

    private func bass(_ chord: RemixChord, from lowest: Int = 29) -> Int {
        lowest + ((chord.root - lowest) % 12 + 12) % 12
    }

    /// The chord's notes near `center`, close to the ones before.
    private func voicing(_ chord: RemixChord, center: Int, sevenths: Bool, ninths: Bool = false) -> [Int] {
        var tones = [chord.root, (chord.root + 7) % 12]
        // Not sure whether it's major or minor: left open.
        if chord.sure > 0.28 { tones.append(chord.tones[1]) }
        if sevenths, chord.sure > 0.28 {
            let seventh = chord.minor ? (chord.root + 10) % 12 : (chord.root + 11) % 12
            if scale.contains(seventh) { tones.append(seventh) } else if scale.contains((chord.root + 10) % 12) { tones.append((chord.root + 10) % 12) }
        }
        if ninths, scale.contains((chord.root + 2) % 12) { tones.append((chord.root + 2) % 12) }
        return tones.map { center - 6 + (($0 - center + 6) % 12 + 12) % 12 }.sorted()
    }

    // MARK: Writing

    private mutating func write() {
        if recipe.style.keepsSong { return whole() }
        var bar = 0
        let blocks = recipe.blocks
        for (i, block) in blocks.enumerated() {
            energy = min(1, Float(recipe.energy) + (block.id == lastDrop && i > 0 ? 0.15 : 0))
            let before = i > 0 ? blocks[i - 1] : nil, after = i + 1 < blocks.count ? blocks[i + 1] : nil
            scene(block, at: bar, after: after)
            groove(block, at: bar, before: before, after: after)
            transition(block, at: bar, before: before, after: after)
            if block.role == .hook { tune(block, at: bar) }
            bar += block.bars
        }
        voices()
        beds()
        score.kicks.sort()
        score.hits.sort { $0.at < $1.at }
        score.notes.sort { $0.at < $1.at }
        score.clips.sort { $0.at < $1.at }
        switch recipe.style {
        case .house: score.duckLength = 0.62; score.roomSeconds = 1.5
        case .frenchTouch: score.duckLength = 0.74; score.roomSeconds = 1.4; score.phaser = 0.5; score.leadsSong = true
        case .festival: score.duckLength = 0.72; score.roomSeconds = 2.2
        case .drumAndBass: score.duckLength = 0.5; score.roomSeconds = 1.8
        case .futureBass: score.duckLength = 0.7; score.roomSeconds = 2
        case .phonk: score.duckLength = 0.45; score.roomSeconds = 1.3
        case .hardstyle: score.duckLength = 0.8; score.roomSeconds = 2
        case .reggaeton: score.duckLength = 0.4; score.roomSeconds = 1.4
        case .synthwave: score.duckLength = 0.5; score.roomSeconds = 2.4
        case .lofi: score.duckLength = 0.4; score.roomSeconds = 1.3; score.dust = 1; score.loudness = 0.72
        case .slowed, .spedUp: break
        }
        if recipe.style == .drumAndBass || recipe.style == .futureBass { score.echo = 1 }
        func db(_ drums: Float, _ bass: Float, _ synths: Float, _ leads: Float) -> RemixScore.Trim {
            func gain(_ x: Float) -> Float { powf(10, x / 20) }
            return .init(drums: gain(drums), bass: gain(bass), synths: gain(synths), leads: gain(leads))
        }
        score.trim = switch recipe.style {
        case .house: db(-1.5, -5.7, -2, -2)
        case .frenchTouch: db(-1.5, -5.7, -2, -2)
        case .festival: db(-2, 0, 4, 2)
        case .drumAndBass: db(-0.5, -5.5, 3, 1)
        case .futureBass: db(-1, -6, 0, 0)
        case .phonk: db(-2.7, -5.5, 8, 6.5)
        case .hardstyle: db(-3.5, -1, 6, 3)
        case .reggaeton: db(-2, -6, 2, 1)
        case .synthwave: db(-2, -2.4, 4.5, 2)
        case .lofi: db(0, -4.7, 0, 0)
        case .slowed, .spedUp: .init()
        }
    }

    /// The song as it is, a little darker and far away, or bright and close.
    private mutating func whole() {
        let room = Float(recipe.energy)
        if recipe.style == .slowed {
            score.roomSeconds = 3.2 + 1.6 * room
            score.colour = .init(bass: 0.35, top: 0.32, air: 0, room: 0.9 * room, damping: 0.42)
        } else {
            score.roomSeconds = 1.6
            score.colour = .init(bass: 0.18, top: 0, air: 0.16, room: 0.28 * room, damping: 0.25)
        }
        var bar = 0
        // The piece of each being played, and where it's got to in the song.
        var open: [Bool: (clip: Int, end: Double)] = [:]
        for block in recipe.blocks {
            let at = sample(Double(bar * 4)), count = sample(Double((bar + block.bars) * 4)) - at
            let from = straight(Double(block.beat))
            for isVoice in [false, true] {
                guard isVoice ? block.sings : !recipe.muted.contains(.original) else { continue }
                if let last = open[isVoice], abs(last.end - from) < 4, abs(score.clips[last.clip].at + score.clips[last.clip].count - 600 - at) < 4 {
                    score.clips[last.clip].count += count
                    open[isVoice] = (last.clip, from + Double(count))
                } else {
                    let early = min(300, at)
                    score.clips.append(.init(at: at - early, count: count + early + 600, source: isVoice ? .voice : .bed, from: from - Double(early), fadeIn: 600, fadeOut: 600))
                    open[isVoice] = (score.clips.count - 1, from + Double(count))
                }
            }
            // Only seen: nothing makes room for them.
            let beats = switch block.role { case .drop: [0, 1, 2, 3]; case .verse, .hook: [0, 2]; default: [0] }
            for b in 0..<block.bars { for beat in beats { score.kicks.append(sample(Double((bar + b) * 4 + beat))) } }
            bar += block.bars
        }
        // Its last note rings as long as it did.
        for i in score.clips.indices where score.clips[i].at + score.clips[i].count >= sample(Double(bar * 4)) {
            let more = score.length - score.clips[i].at - score.clips[i].count
            guard more > 0, let last = recipe.blocks.last, last.beat / 4 + last.bars >= song.barCount - 1 else { continue }
            score.clips[i].count += more
            score.clips[i].fadeOut = more
        }
        score.clips.sort { $0.at < $1.at }
    }

    private mutating func scene(_ block: RemixBlock, at bar: Int, after: RemixBlock?) {
        let o = recipe.muted.contains(.original) ? 0 : Float(recipe.original)
        var a = RemixLevels(), b: RemixLevels
        let calm = recipe.style == .lofi
        switch block.role {
        case .intro:
            a.bed = 0.45 + 0.75 * o; a.bedLow = calm ? 3_000 : 420; a.bedHigh = 90; a.synth = 0.75; a.synthLow = calm ? 6_000 : 700; a.bass = 0.8; a.duck = 0.45
            b = a; b.bedLow = calm ? 6_000 : 7_000; b.bedHigh = 150; b.synthLow = calm ? 9_000 : 9_000
        case .verse:
            a.bed = 0.38 + 0.85 * o; a.bedHigh = 150; a.synth = 0.72; a.synthLow = 5_000 + 6_000 * energy; a.bass = 0.85; a.duck = 0.45; a.voiceRoom = 0.12; a.drums = 0.86
            b = a; b.synthLow = 9_000 + 7_000 * energy
        case .build:
            a.bed = 0.4 + 0.8 * o; a.bedHigh = 160; a.synth = 0.8; a.synthLow = 2_200; a.synthRoom = 0.22; a.bass = 0.5; a.duck = 0.4; a.voiceRoom = 0.16; a.drums = 0.8
            b = a; b.bedHigh = 850; b.synthLow = 14_000; b.synth = 1; b.synthRoom = 0.45; b.bass = 0; b.voiceRoom = 0.34; b.voiceEcho = 0.22; b.voiceHigh = 260; b.drums = 0.9; b.drumsHigh = 240
        case .drop:
            a.bed = 0.30 + 0.9 * o; a.bedHigh = 190; a.synth = 0.84; a.duck = 0.62; a.voiceRoom = 0.13; a.voiceEcho = 0.05; a.voice = 1.06
            b = a
        case .hook:
            a.bed = 0.28 + 0.8 * o; a.bedHigh = 200; a.duck = 0.72; a.synthRoom = 0.24; a.voiceEcho = 0.3
            b = a
        case .breakdown:
            a.bed = 0.55 + 0.7 * o; a.bedHigh = 90; a.bedLow = 9_000; a.synth = 0.8; a.synthLow = 3_500; a.synthRoom = 0.4; a.bass = 0.55; a.duck = 0.25; a.voiceRoom = 0.26; a.voiceEcho = 0.1; a.drums = 0.7
            b = a; b.synthLow = 8_000
        case .outro:
            a.bed = 0.35 + 0.7 * o; a.bedHigh = 200; a.synth = 0.8; a.synthLow = 9_000; a.duck = 0.55
            b = a; b.bedLow = 500; b.synthLow = 600; b.bed = 0.25 + 0.4 * o; b.synth = 0.5
        }
        if recipe.style == .frenchTouch {
            // The song's own music is what's played: a filter opening on it,
            // and the kick pushing it down.
            switch block.role {
            case .intro: a.bed = 0.8 + 0.6 * o; b.bed = a.bed; a.bedHigh = 60; b.bedHigh = 110; a.bedLow = 330; b.bedLow = 5_200; a.bedRing = 2.6; b.bedRing = 1.9; a.duck = 0.6; b.duck = 0.66
            case .verse: a.bed = 0.62 + 0.75 * o; b.bed = a.bed; a.bedLow = 2_400; b.bedLow = 7_000; a.bedRing = 1.8; b.bedRing = 1.5; a.duck = 0.55; b.duck = 0.6
            case .build: a.bed = 0.95 + 0.75 * o; b.bed = a.bed; a.bedLow = 900; b.bedLow = 9_000; b.bedHigh = 420; a.bedRing = 2.5; b.bedRing = 1.9
            case .drop: a.bed = 0.62 + 0.85 * o; b.bed = a.bed; a.bedHigh = 170; b.bedHigh = 170; a.duck = 0.76; b.duck = 0.76
            case .hook: a.bed = 0.86 + 0.75 * o; b.bed = a.bed; a.bedHigh = 150; b.bedHigh = 150; a.bedLow = 3_200; b.bedLow = 17_000; a.bedRing = 2.1; a.duck = 0.82; b.duck = 0.82
            case .breakdown: a.bed = 0.72 + 0.7 * o; b.bed = a.bed; a.bedLow = 1_500; b.bedLow = 6_000; a.bedRing = 2; b.bedRing = 1.7
            case .outro: a.bed = 0.8 + 0.6 * o; b.bed = a.bed; a.bedLow = 9_000; b.bedLow = 330; a.bedRing = 1.8; b.bedRing = 2.6; a.duck = 0.66; b.duck = 0.6
            }
            if o == 0 { a.bed = 0; b.bed = 0 }
        }
        if calm {
            a.duck *= 0.45; b.duck *= 0.45
            a.bedHigh = min(a.bedHigh, 170); b.bedHigh = min(b.bedHigh, 170)
        }
        if recipe.style == .hardstyle, block.role == .drop || block.role == .hook { a.duck = 0.8; b.duck = 0.8 }
        if block.sings {
            let ride = singer.ride(from: Double(block.beat), to: source(block, Double(block.bars * 4)))
            a.voice *= ride; b.voice *= ride
            // The climb goes on behind the words, not over them.
            if block.role == .build { a.synth *= 0.68; b.synth *= 0.68 }
        }
        score.scenes.append(.init(at: sample(Double(bar * 4)), count: sample(Double(block.bars * 4)), start: a, end: b))
    }

    // MARK: Drums, bass and chords

    private mutating func groove(_ block: RemixBlock, at first: Int, before: RemixBlock?, after: RemixBlock?) {
        // The same choices all along a role: a song, not a medley.
        var choice = RemixRandom(recipe.seed &* 131 &+ (block.role == .drop || block.role == .hook ? 1 : 2))
        let a = choice.below(3), c = choice.below(3)
        for b in 0..<block.bars {
            let bar = first + b
            let ending = b == block.bars - 1
            let turn = b % 4 == 3
            let half = [chord(block, b * 2), chord(block, b * 2 + 1)]
            let beat = Double(bar * 4)
            // How far into it, for what comes in bit by bit.
            let late = block.bars >= 8 ? b >= block.bars / 2 : b >= 2
            switch recipe.style {
            case .house: house(block, bar, b, beat, half, late, turn, ending, a, c)
            case .frenchTouch: frenchTouch(block, bar, b, beat, half, late, turn, ending, a, c)
            case .festival: festival(block, bar, b, beat, half, late, turn, ending, a, c)
            case .drumAndBass: drumAndBass(block, bar, b, beat, half, late, turn, ending, a, c)
            case .futureBass: futureBass(block, bar, b, beat, half, late, turn, ending, a, c)
            case .phonk: phonk(block, bar, b, beat, half, late, turn, ending, a, c)
            case .hardstyle: hardstyle(block, bar, b, beat, half, late, turn, ending, a, c)
            case .reggaeton: reggaeton(block, bar, b, beat, half, late, turn, ending, a, c)
            case .synthwave: synthwave(block, bar, b, beat, half, late, turn, ending, a, c)
            case .lofi: lofi(block, bar, b, beat, half, late, turn, ending, a, c)
            case .slowed, .spedUp: break
            }
        }
        if block.role == .build, recipe.style != .lofi { rise(block, at: first) }
    }

    /// Kick on every beat, the last one left out before something new.
    private mutating func fourOnTheFloor(_ kick: RemixDrum, _ bar: Int, _ gain: Float, gap: Bool = false) {
        for s in stride(from: 0, to: gap ? 12 : 16, by: 4) { hit(kick, bar, Double(s), gain) }
    }

    /// Chords held a half-bar, or the bar when it doesn't change.
    private mutating func hold(_ voice: RemixVoice, _ beat: Double, _ half: [RemixChord], center: Int, _ velocity: Float, sevenths: Bool = false, ninths: Bool = false, bright: Float? = nil) {
        let same = half[0].root == half[1].root && half[0].minor == half[1].minor
        for h in 0..<(same ? 1 : 2) {
            for m in voicing(half[h], center: center, sevenths: sevenths, ninths: ninths) { note(voice, beat + Double(h * 2), same ? 3.95 : 1.95, m, velocity, bright: bright) }
        }
    }

    /// Chords struck on these steps.
    private mutating func stab(_ voice: RemixVoice, _ beat: Double, _ half: [RemixChord], steps: [Int], length: Double, center: Int, _ velocity: Float, sevenths: Bool = false, bright: Float? = nil) {
        for (i, s) in steps.enumerated() {
            // The one it's heading to, just ahead of it.
            let chord = s >= 8 ? half[1] : half[0]
            var at = beat + Double(s) / 4
            if swing > 0, s % 2 == 1 { at += swing / 4 }
            let v = velocity * (i == 0 ? 1 : 0.86 + 0.12 * random.unit())
            for m in voicing(chord, center: center, sevenths: sevenths) { note(voice, at, length, m, v, bright: bright) }
        }
    }

    private mutating func line(_ voice: RemixVoice, _ beat: Double, _ half: [RemixChord], steps: [(Int, Double, Int)], _ velocity: Float, from lowest: Int = 29, bright: Float? = nil) {
        for (s, length, up) in steps {
            var at = beat + Double(s) / 4
            if swing > 0, s % 2 == 1 { at += swing / 4 }
            note(voice, at, length / 4, bass(s >= 8 ? half[1] : half[0], from: lowest) + up, velocity, bright: bright)
        }
    }

    /// The chord's notes one after the other.
    private mutating func arpeggio(_ voice: RemixVoice, _ beat: Double, _ half: [RemixChord], every: Int, center: Int, _ velocity: Float, shape: Int, length: Double = 0.9, bright: Float? = nil) {
        for s in stride(from: 0, to: 16, by: every) {
            let notes = voicing(half[s / 8], center: center, sevenths: false)
            let all = notes + notes.map { $0 + 12 }
            let k = s / every
            let index: Int = switch shape {
            case 0: k % all.count
            case 1: [0, 2, 1, 3, 2, 4, 3, 5][k % 8] % all.count
            default: abs((k % (2 * all.count - 2)) - (all.count - 1))
            }
            note(voice, beat + Double(s) / 4, Double(every) / 4 * length, all[index], velocity * (k % 4 == 0 ? 1 : 0.78), bright: bright)
        }
    }

    private mutating func sixteenths(_ drum: RemixDrum, _ bar: Int, _ gain: Float, every: Int = 1, skip: Set<Int> = [], pan: Float = 0) {
        for s in stride(from: 0, to: 16, by: every) where !skip.contains(s) {
            let accent: Float = s % 4 == 2 ? 1 : s % 2 == 0 ? 0.72 : 0.46
            hit(drum, bar, Double(s), gain * accent, pan: pan)
        }
    }

    private mutating func house(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        let stabs = [[0, 3, 6, 10, 13], [0, 3, 6, 9, 12], [2, 5, 8, 11, 14]][a]
        let basses: [[(Int, Double, Int)]] = [
            [(2, 1.6, 0), (6, 1.6, 0), (10, 1.6, 0), (14, 1.6, 12)],
            [(2, 0.9, 0), (3, 0.8, 0), (6, 1.4, 12), (10, 0.9, 0), (11, 0.8, 0), (14, 1.4, 7)],
            [(0, 1.8, 0), (3, 1.4, 0), (6, 1.8, 12), (9, 0.9, 0), (11, 1.4, 0), (14, 1.6, 0)]
        ]
        switch block.role {
        case .intro, .outro:
            let full = block.role == .intro ? late : !late
            fourOnTheFloor(.kick, bar, 0.82, gap: ending && block.role == .intro)
            sixteenths(.hat, bar, 0.12, every: full ? 1 : 2)
            if full { hit(.clap, bar, 4, 0.34); hit(.clap, bar, 12, 0.34); line(.pluckBass, beat, half, steps: basses[0], 0.6) }
        case .verse:
            fourOnTheFloor(.kick, bar, 0.86, gap: ending)
            hit(.clap, bar, 4, 0.3); hit(.clap, bar, 12, 0.32)
            sixteenths(.hat, bar, 0.12, every: late ? 1 : 2)
            line(.pluckBass, beat, half, steps: basses[0], 0.72, bright: 0.3)
            if late { stab(.organ, beat, half, steps: [3, 6, 11, 14], length: 0.3, center: 62, 0.34, sevenths: true); hit(.openHat, bar, 10, 0.12) }
            hold(.warmPad, beat, half, center: 60, 0.34)
        case .drop, .hook:
            fourOnTheFloor(.kick, bar, 0.95, gap: ending)
            for s in [4.0, 12] { hit(.clap, bar, s, 0.46); hit(.snare, bar, s, 0.16) }
            for s in [2.0, 6, 10, 14] { hit(.openHat, bar, s, 0.21, pan: 0.12) }
            sixteenths(.shaker, bar, 0.15 + 0.08 * energy, pan: -0.25)
            if energy > 0.45 { sixteenths(.hat, bar, 0.11, pan: 0.2) }
            if energy > 0.6 { for s in [3.0, 8, 11] { hit(.conga, bar, s, 0.13, pan: 0.4) }; hit(.congaLow, bar, 14, 0.15, pan: 0.3) }
            if turn { for s in [13.0, 14, 15] { hit(.snare, bar, s, 0.12 + 0.05 * Float(s - 13)) } }
            line(.pluckBass, beat, half, steps: basses[c], 0.95)
            if energy > 0.75 { line(.driveBass, beat, half, steps: basses[c], 0.4, from: 41) }
            stab(.piano, beat, half, steps: stabs, length: 0.42, center: 64, block.role == .hook ? 0.72 : 0.56, sevenths: true)
            stab(.supersaw, beat, half, steps: stabs, length: 0.36, center: 66, (block.role == .hook ? 0.34 : 0.22) * (0.6 + energy), sevenths: false)
        case .build:
            if b < block.bars / 2 { fourOnTheFloor(.kick, bar, 0.8) }
            hold(.pad, beat, half, center: 62, 0.5)
            stab(.piano, beat, half, steps: stabs, length: 0.4, center: 64, 0.4, sevenths: true)
        case .breakdown:
            hold(.warmPad, beat, half, center: 60, 0.55, sevenths: true)
            stab(.piano, beat, half, steps: [0, 6, 8, 14], length: 0.9, center: 62, 0.38, sevenths: true, bright: 0.25)
            if late { sixteenths(.shaker, bar, 0.1, pan: -0.2) }
        }
    }

    private mutating func frenchTouch(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        // A disco bass, jumping up its octave.
        let basses: [[(Int, Double, Int)]] = [
            [(0, 1.7, 0), (2, 0.8, 12), (3, 0.8, 0), (6, 1.6, 12), (8, 1.7, 0), (10, 0.8, 12), (11, 0.8, 0), (14, 1.6, 12)],
            [(0, 2.6, 0), (3, 0.9, 0), (4, 0.9, 12), (6, 1.7, 7), (8, 2.6, 0), (11, 0.9, 0), (12, 0.9, 12), (14, 0.9, 7), (15, 0.9, 12)],
            [(0, 1.2, 0), (2, 1.2, 0), (4, 1.2, 12), (6, 1.2, 0), (8, 1.2, 0), (10, 1.2, 0), (12, 1.2, 12), (14, 1.2, 0)]
        ]
        let keys = [[2, 6, 10, 14], [3, 6, 11, 14], [0, 3, 6, 11]][a]
        func claps(_ composer: inout RemixComposer, _ gain: Float) { for s in [4.0, 12] { composer.hit(.clap, bar, s, gain) } }
        func offbeats(_ composer: inout RemixComposer, _ gain: Float) { for s in [2.0, 6, 10, 14] { composer.hit(.openHat, bar, s, gain, pan: 0.1) } }
        switch block.role {
        case .intro, .outro:
            let full = block.role == .intro ? late : !late
            fourOnTheFloor(.kick, bar, 0.86, gap: ending && block.role == .intro)
            if full { claps(&self, 0.32); offbeats(&self, 0.12); sixteenths(.shaker, bar, 0.1, pan: -0.25) }
        case .verse:
            fourOnTheFloor(.kick, bar, 0.88, gap: ending)
            claps(&self, 0.3)
            sixteenths(.hat, bar, 0.12, every: late ? 1 : 2)
            if late { offbeats(&self, 0.12) }
            line(.pluckBass, beat, half, steps: basses[c], 0.7, bright: 0.3)
        case .drop, .hook:
            fourOnTheFloor(.kick, bar, 0.96, gap: ending)
            claps(&self, 0.46)
            for s in [4.0, 12] { hit(.snare, bar, s, 0.14) }
            offbeats(&self, 0.22)
            sixteenths(.shaker, bar, 0.14 + 0.08 * energy, pan: -0.25)
            if energy > 0.5 { sixteenths(.hat, bar, 0.09, pan: 0.2) }
            if energy > 0.65 { for s in [3.0, 6, 11] { hit(.conga, bar, s, 0.13, pan: 0.4) }; hit(.congaLow, bar, 14, 0.14, pan: 0.3) }
            if turn { for s in [13.0, 14, 15] { hit(.snare, bar, s, 0.11 + 0.05 * Float(s - 13)) } }
            line(.pluckBass, beat, half, steps: basses[c], 0.95, bright: 0.35 + 0.4 * energy)
            if energy > 0.45 { stab(.electricPiano, beat, half, steps: keys, length: 0.34, center: 64, 0.4, sevenths: true) }
            if block.role == .hook { stab(.supersaw, beat, half, steps: keys, length: 0.3, center: 66, 0.2 * (0.6 + energy)) }
        case .build:
            if b < block.bars / 2 { fourOnTheFloor(.kick, bar, 0.82); claps(&self, 0.24) }
            stab(.electricPiano, beat, half, steps: keys, length: 0.34, center: 64, 0.3, sevenths: true)
        case .breakdown:
            hold(.electricPiano, beat, half, center: 62, 0.4, sevenths: true)
            if late { sixteenths(.shaker, bar, 0.1, pan: -0.2); for s in [4.0, 12] { hit(.snap, bar, s, 0.2) } }
        }
    }

    private mutating func festival(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        let rhythm = [[0, 3, 6, 8, 11, 14], [0, 3, 6, 10, 12], [0, 2, 3, 6, 8, 10, 11, 14]][a]
        switch block.role {
        case .intro, .outro:
            let full = block.role == .intro ? late : !late
            fourOnTheFloor(.kick, bar, 0.82, gap: ending && block.role == .intro)
            sixteenths(.hat, bar, 0.11, every: 2)
            if full { hit(.clap, bar, 4, 0.34); hit(.clap, bar, 12, 0.34); for s in [2.0, 6, 10, 14] { hit(.openHat, bar, s, 0.13) } }
            arpeggio(.pluck, beat, half, every: 1, center: 64, 0.32, shape: 1)
        case .verse:
            if late || b % 8 >= 4 { fourOnTheFloor(.softKick, bar, 0.86, gap: ending) } else { hit(.softKick, bar, 0, 0.85); hit(.softKick, bar, 8, 0.75) }
            hit(.snap, bar, 4, 0.4); hit(.snap, bar, 12, 0.42)
            if late { sixteenths(.hat, bar, 0.1, every: 2) }
            arpeggio(.pluck, beat, half, every: 2, center: 62, 0.34, shape: c)
            hold(.warmPad, beat, half, center: 60, 0.42)
            line(.roundBass, beat, half, steps: [(0, 6, 0), (8, 6, 0)], 0.6)
        case .drop, .hook:
            fourOnTheFloor(.kick, bar, 0.97, gap: ending)
            for s in [4.0, 12] { hit(.clap, bar, s, 0.5); hit(.snare, bar, s, 0.24) }
            for s in [2.0, 6, 10, 14] { hit(.openHat, bar, s, 0.21) }
            if energy > 0.5 { sixteenths(.hat, bar, 0.1); for s in stride(from: 0.0, to: 16, by: 4) { hit(.ride, bar, s + 2, 0.1, pan: 0.3) } }
            if turn { for s in [10.0, 12, 13, 14, 15] { hit(.snare, bar, s, 0.18) } }
            stab(.supersaw, beat, half, steps: rhythm, length: 0.44, center: 64, block.role == .hook ? 0.92 : 0.66, bright: 0.45 + 0.5 * energy)
            stab(.supersaw, beat, half, steps: rhythm, length: 0.44, center: 76, (block.role == .hook ? 0.5 : 0.28), bright: 0.6 + 0.4 * energy)
            let offbeats = [2, 3, 6, 7, 10, 11, 14, 15].map { ($0, 0.85, 0) }
            line(.driveBass, beat, half, steps: offbeats, 0.8, bright: 0.2 + 0.6 * energy)
        case .build:
            if b < block.bars / 2 { fourOnTheFloor(.kick, bar, 0.82) }
            hold(.supersaw, beat, half, center: 62, 0.5, bright: 0.3)
            arpeggio(.pluck, beat, half, every: 1, center: 66, 0.3, shape: 0)
        case .breakdown:
            hold(.pad, beat, half, center: 60, 0.6, ninths: true)
            stab(.piano, beat, half, steps: [0, 8], length: 1.8, center: 60, 0.45, bright: 0.2)
            if late { arpeggio(.pluck, beat, half, every: 2, center: 66, 0.24, shape: c) }
        }
    }

    private mutating func drumAndBass(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        func breakbeat(_ composer: inout RemixComposer, _ gain: Float, ghosts: Bool) {
            let kicks: [Double] = b % 2 == 1 && a != 0 ? (a == 1 ? [0, 10, 11] : [2, 10]) : [0, 10]
            for s in kicks where !(ending && s > 9) { composer.hit(.punchKick, bar, s, 0.95 * gain) }
            composer.hit(.crackSnare, bar, 4, 0.62 * gain)
            composer.hit(.crackSnare, bar, 12, 0.62 * gain)
            if ghosts { for s in [7.0, 9, 15] { composer.hit(.snare, bar, s, 0.10 * gain) } }
        }
        let bassline: [[(Int, Double, Int)]] = [
            [(0, 7, 0), (8, 2.6, 0), (11, 4.4, 0)],
            [(0, 2.6, 0), (3, 2.6, 0), (6, 3.6, 12), (10, 5, 0)],
            [(0, 9, 0), (10, 2.6, 12), (13, 2.6, 7)]
        ]
        switch block.role {
        case .intro, .outro:
            let full = block.role == .intro ? late : !late
            sixteenths(.hat, bar, 0.12, every: 2)
            if full { breakbeat(&self, 0.72, ghosts: false) }
            hold(.pad, beat, half, center: 60, 0.55, ninths: true)
        case .verse:
            // Half the speed: the voice has room, then the break comes in.
            if late { breakbeat(&self, 0.8, ghosts: energy > 0.4) } else { hit(.punchKick, bar, 0, 0.8); hit(.crackSnare, bar, 8, 0.5); hit(.punchKick, bar, 11, 0.5) }
            sixteenths(.hat, bar, 0.12, every: 2)
            hold(.warmPad, beat, half, center: 60, 0.5)
            line(.subBass, beat, half, steps: [(0, 7.5, 0), (8, 7.5, 0)], 0.75)
            if late { arpeggio(.pluck, beat, half, every: 2, center: 66, 0.26, shape: c) }
        case .drop, .hook:
            breakbeat(&self, 1, ghosts: true)
            sixteenths(.hat, bar, 0.17, every: 2)
            if energy > 0.35 { sixteenths(.shaker, bar, 0.14, pan: 0.25) }
            if energy > 0.6 { for s in stride(from: 0.0, to: 16, by: 2) { hit(.ride, bar, s, 0.10, pan: -0.25) } }
            if turn { for s in [13.0, 14, 15] { hit(.crackSnare, bar, s, 0.2 + 0.08 * Float(s - 13)) } }
            line(.reese, beat, half, steps: bassline[c], 0.95, bright: 0.15 + 0.7 * energy)
            hold(.pad, beat, half, center: 64, block.role == .hook ? 0.62 : 0.5, ninths: true)
            if block.role == .drop, energy > 0.5 { arpeggio(.pluck, beat, half, every: 2, center: 70, 0.22, shape: c) }
        case .build:
            if b < block.bars / 2 { breakbeat(&self, 0.7, ghosts: false) }
            hold(.pad, beat, half, center: 62, 0.7, ninths: true)
            arpeggio(.pluck, beat, half, every: 2, center: 68, 0.3, shape: 0)
        case .breakdown:
            hold(.pad, beat, half, center: 60, 0.7, ninths: true)
            stab(.piano, beat, half, steps: [0, 8], length: 1.9, center: 62, 0.4, bright: 0.2)
            if late { sixteenths(.hat, bar, 0.08, every: 4) }
        }
    }

    private mutating func futureBass(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        let kicks: [Double] = [[0, 6, 10], [0, 3, 10], [0, 7, 10, 14]][a]
        func rolls(_ composer: inout RemixComposer, _ gain: Float) {
            composer.sixteenths(.hat, bar, gain, every: 2)
            // A roll here and there.
            if b % 2 == 1 { for k in 0..<6 { composer.hit(.hat, bar, 12 + Double(k) * 2 / 3, gain * (0.45 + 0.09 * Float(k)), pan: 0.2) } }
            if b % 4 == 2 { for k in 0..<4 { composer.hit(.hat, bar, 6 + Double(k) / 2, gain * 0.6, pan: -0.2) } }
        }
        switch block.role {
        case .intro, .outro:
            if block.role == .intro ? late : !late { hit(.kick, bar, 0, 0.7); hit(.snap, bar, 8, 0.42); sixteenths(.hat, bar, 0.1, every: 2) }
            hold(.electricPiano, beat, half, center: 62, 0.6, sevenths: true)
        case .verse:
            for s in kicks.prefix(2) { hit(.softKick, bar, s, 0.85) }
            hit(.snap, bar, 8, 0.5)
            if late { rolls(&self, 0.11) } else { sixteenths(.hat, bar, 0.1, every: 4) }
            line(.long808, beat, half, steps: [(0, 5.5, 0), (10, 5, 0)], 0.62, bright: 0.1)
            hold(.electricPiano, beat, half, center: 62, 0.55, sevenths: true)
            if late { arpeggio(.pluck, beat, half, every: 2, center: 68, 0.22, shape: c) }
        case .drop, .hook:
            for s in kicks where !(ending && s > 9) { hit(.kick, bar, s, 0.95) }
            hit(.snare, bar, 8, 0.58); hit(.clap, bar, 8, 0.42)
            rolls(&self, 0.15)
            if energy > 0.55 { for s in [2.0, 6, 14] { hit(.openHat, bar, s, 0.1, pan: 0.2) } }
            if turn { for s in [13.0, 14, 14.67, 15.33] { hit(.snare, bar, s, 0.22) } }
            let push = [[(0, 5.6), (6, 3.6), (10, 5.6)], [(0, 2.8), (3, 6.6), (10, 5.6)], [(0, 6.6), (7, 2.8), (10, 5.6)]][a]
            for (s, length) in push {
                for m in voicing(half[s / 8], center: 64, sevenths: true, ninths: true) {
                    note(.wobble, beat + Double(s) / 4, length / 4, m, block.role == .hook ? 0.95 : 0.7, bright: 0.3 + 0.6 * energy)
                    if m < 66 { note(.wobble, beat + Double(s) / 4, length / 4, m + 12, block.role == .hook ? 0.5 : 0.3, bright: 0.5 + 0.5 * energy) }
                }
            }
            line(.long808, beat, half, steps: push.map { ($0.0, $0.1, 0) }, 0.86, bright: 0.2 + 0.4 * energy)
        case .build:
            if b < block.bars / 2 { hit(.kick, bar, 0, 0.75); hit(.snap, bar, 8, 0.5) }
            hold(.supersaw, beat, half, center: 62, 0.42, sevenths: true, bright: 0.25)
            arpeggio(.pluck, beat, half, every: 2, center: 68, 0.3, shape: 0)
        case .breakdown:
            hold(.electricPiano, beat, half, center: 60, 0.66, sevenths: true, ninths: true)
            hold(.warmPad, beat, half, center: 60, 0.45)
            if late { hit(.snap, bar, 8, 0.36) }
        }
    }

    private mutating func phonk(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        // The cowbell's riff: the chord's notes, the same turn every bar or two.
        let riffs: [[(Int, Int)]] = [
            [(0, 0), (3, 2), (6, 1), (8, 0), (10, 3), (11, 2), (14, 1)],
            [(0, 3), (2, 3), (3, 2), (6, 0), (8, 3), (11, 2), (12, 1), (14, 0)],
            [(0, 0), (2, 0), (4, 1), (7, 3), (8, 2), (10, 0), (12, 1), (15, 3)]
        ]
        func cowbells(_ composer: inout RemixComposer, _ gain: Float) {
            for (s, degree) in riffs[(a + (turn ? 1 : 0)) % 3] {
                let v = composer.voicing(half[s / 8], center: 67, sevenths: false)
                let all = v + [v[0] + 12]
                composer.note(.cowbell, beat + Double(s) / 4, 0.25, all[min(degree, all.count - 1)], gain * (s % 4 == 0 ? 1 : 0.82))
            }
        }
        let low: [[(Int, Double, Int)]] = [
            [(0, 5, 0), (6, 1.6, 0), (8, 5, 0), (14, 1.8, 12)],
            [(0, 2.6, 0), (3, 2.6, 0), (6, 1.8, 12), (8, 5, 0), (14, 1.8, 0)],
            [(0, 6, 0), (7, 2.6, 0), (10, 5, 0)]
        ]
        switch block.role {
        case .intro, .outro:
            cowbells(&self, 0.6)
            if block.role == .intro ? late : !late { fourOnTheFloor(.phonkKick, bar, 0.7, gap: ending && block.role == .intro); sixteenths(.hat, bar, 0.12, every: 2) }
        case .verse:
            hit(.phonkKick, bar, 0, 0.82); hit(.phonkKick, bar, 6, 0.6); hit(.phonkKick, bar, 10, 0.75)
            hit(.clap, bar, 4, 0.34); hit(.clap, bar, 12, 0.36)
            sixteenths(.hat, bar, 0.13, every: late ? 1 : 2)
            line(.long808, beat, half, steps: low[c], 0.6, bright: 0.25)
            if late { cowbells(&self, 0.36) }
        case .drop, .hook:
            fourOnTheFloor(.phonkKick, bar, 0.92, gap: ending)
            if energy > 0.5 { hit(.phonkKick, bar, 14, 0.5) }
            for s in [4.0, 12] { hit(.clap, bar, s, 0.46); hit(.snare, bar, s, 0.26) }
            sixteenths(.hat, bar, 0.17); for s in [2.0, 6, 10, 14] { hit(.openHat, bar, s, 0.17, pan: 0.2) }
            line(.long808, beat, half, steps: low[c], 0.9, bright: 0.5 + 0.5 * energy)
            cowbells(&self, block.role == .hook ? 0.95 : 0.55)
            if energy > 0.6 { hold(.driveBass, beat, half, center: 50, 0.16) }
        case .build:
            if b < block.bars / 2 { fourOnTheFloor(.phonkKick, bar, 0.75) }
            cowbells(&self, 0.55)
            hold(.pad, beat, half, center: 60, 0.42)
        case .breakdown:
            hold(.warmPad, beat, half, center: 57, 0.6)
            cowbells(&self, late ? 0.34 : 0.2)
        }
    }

    private mutating func hardstyle(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        // The kick's tail is the bass: the chord's root between the beats.
        func tails(_ composer: inout RemixComposer, _ gain: Float, bright: Float) {
            for s in 0..<4 where !(ending && s == 3) {
                let root = composer.bass(half[s / 2], from: 29)
                composer.note(.driveBass, beat + Double(s) + 0.34, 0.6, root, gain, bright: bright)
            }
        }
        switch block.role {
        case .intro, .outro:
            fourOnTheFloor(.hardKick, bar, 0.75, gap: ending && block.role == .intro)
            tails(&self, 0.55, bright: 0.15)
            if block.role == .intro ? late : !late { for s in [2.0, 6, 10, 14] { hit(.openHat, bar, s, 0.16) }; hit(.clap, bar, 4, 0.3); hit(.clap, bar, 12, 0.3) }
        case .verse:
            if late { fourOnTheFloor(.hardKick, bar, 0.7, gap: ending); tails(&self, 0.5, bright: 0.1) } else { hit(.softKick, bar, 0, 0.8); hit(.softKick, bar, 8, 0.7) }
            hit(.clap, bar, 4, 0.3); hit(.clap, bar, 12, 0.3)
            sixteenths(.hat, bar, 0.1, every: 2)
            hold(.pad, beat, half, center: 60, 0.5)
            arpeggio(.pluck, beat, half, every: 2, center: 66, 0.28, shape: c)
        case .drop, .hook:
            fourOnTheFloor(.hardKick, bar, 0.95, gap: ending)
            tails(&self, 0.85, bright: 0.35 + 0.5 * energy)
            for s in [4.0, 12] { hit(.clap, bar, s, 0.42); hit(.snare, bar, s, 0.18) }
            for s in [2.0, 6, 10, 14] { hit(.openHat, bar, s, 0.24) }
            if energy > 0.5 { sixteenths(.ride, bar, 0.09, every: 4) }
            if turn { for s in [13.0, 14, 15] { hit(.hardKick, bar, s, 0.5) } }
            stab(.supersaw, beat, half, steps: [0, 3, 6, 8, 11, 14], length: 0.4, center: 66, block.role == .hook ? 0.8 : 0.52, bright: 0.6 + 0.4 * energy)
        case .build:
            hold(.supersaw, beat, half, center: 62, 0.52, bright: 0.35)
            if b < block.bars / 2 { hit(.hardKick, bar, 0, 0.6); hit(.hardKick, bar, 8, 0.6) }
        case .breakdown:
            hold(.pad, beat, half, center: 60, 0.66, ninths: true)
            stab(.piano, beat, half, steps: [0, 6, 8, 14], length: 0.9, center: 64, 0.46, bright: 0.35)
        }
    }

    private mutating func reggaeton(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        func dembow(_ composer: inout RemixComposer, _ gain: Float) {
            composer.fourOnTheFloor(.softKick, bar, 0.95 * gain, gap: ending)
            for s in [3.0, 6, 11, 14] { composer.hit(s == 3 || s == 11 ? .snare : .crackSnare, bar, s, (s == 6 || s == 14 ? 0.42 : 0.3) * gain) }
        }
        let low: [[(Int, Double, Int)]] = [
            [(0, 2.6, 0), (3, 2.6, 0), (6, 1.8, 7), (8, 2.6, 0), (11, 2.6, 0), (14, 1.8, 12)],
            [(0, 5, 0), (6, 1.8, 0), (8, 5, 0), (14, 1.8, 7)],
            [(0, 2.6, 0), (3, 4, 12), (8, 2.6, 0), (11, 4, 0)]
        ]
        let plucks = [[0, 3, 6, 10, 12], [2, 3, 6, 10, 11, 14], [0, 3, 6, 8, 11, 14]][a]
        switch block.role {
        case .intro, .outro:
            stab(.marimba, beat, half, steps: plucks, length: 0.3, center: 66, 0.6)
            if block.role == .intro ? late : !late { dembow(&self, 0.8); sixteenths(.shaker, bar, 0.13) }
        case .verse:
            dembow(&self, 0.86)
            sixteenths(.shaker, bar, 0.12, pan: -0.25)
            line(.roundBass, beat, half, steps: low[1], 0.74)
            if late { stab(.marimba, beat, half, steps: plucks, length: 0.3, center: 66, 0.42) }
        case .drop, .hook:
            dembow(&self, 1)
            sixteenths(.shaker, bar, 0.17, pan: -0.25); sixteenths(.hat, bar, 0.1, every: 2, pan: 0.25)
            for s in [2.0, 7, 10] { hit(.conga, bar, s, 0.18, pan: 0.4) }
            hit(.congaLow, bar, 15, 0.2, pan: 0.3); hit(.clave, bar, 12, 0.07, pan: -0.4)
            if turn { for s in [12.0, 13, 14, 15] { hit(.tomHigh, bar, s, 0.2 + 0.04 * Float(s - 12)) } }
            line(.roundBass, beat, half, steps: low[c], 0.95)
            stab(.pluck, beat, half, steps: plucks, length: 0.3, center: 64, block.role == .hook ? 0.6 : 0.46)
            stab(.marimba, beat, half, steps: plucks, length: 0.3, center: 74, block.role == .hook ? 0.5 : 0.36)
            if energy > 0.5 { hold(.pad, beat, half, center: 62, 0.3) }
        case .build:
            if b < block.bars / 2 { dembow(&self, 0.8) }
            hold(.pad, beat, half, center: 62, 0.5)
            stab(.pluck, beat, half, steps: plucks, length: 0.3, center: 66, 0.42)
        case .breakdown:
            hold(.warmPad, beat, half, center: 60, 0.55, sevenths: true)
            stab(.marimba, beat, half, steps: plucks, length: 0.4, center: 64, 0.34)
            if late { sixteenths(.shaker, bar, 0.09) }
        }
    }

    private mutating func synthwave(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        let eighths = (0..<8).map { ($0 * 2, 1.7, a == 1 && $0 % 2 == 1 ? 12 : 0) }
        let sixteen = (0..<16).map { ($0, 0.85, c == 2 && $0 % 4 == 2 ? 12 : 0) }
        switch block.role {
        case .intro, .outro:
            line(.pulseBass, beat, half, steps: eighths, 0.7)
            if block.role == .intro ? late : !late { hit(.kick, bar, 0, 0.75); hit(.kick, bar, 8, 0.75); hit(.gatedSnare, bar, 4, 0.36); hit(.gatedSnare, bar, 12, 0.36) }
            hold(.warmPad, beat, half, center: 60, 0.5)
        case .verse:
            hit(.kick, bar, 0, 0.85); hit(.kick, bar, 8, 0.85); if b % 2 == 1 { hit(.kick, bar, 10, 0.6) }
            hit(.gatedSnare, bar, 4, 0.38); hit(.gatedSnare, bar, 12, 0.38)
            sixteenths(.hat, bar, 0.13, every: 2)
            line(.pulseBass, beat, half, steps: eighths, 0.78)
            hold(.warmPad, beat, half, center: 60, 0.46)
            if late { arpeggio(.pluck, beat, half, every: 2, center: 68, 0.26, shape: c) }
        case .drop, .hook:
            fourOnTheFloor(.kick, bar, 0.92, gap: ending)
            hit(.gatedSnare, bar, 4, 0.56); hit(.gatedSnare, bar, 12, 0.56)
            sixteenths(.hat, bar, 0.15, every: energy > 0.4 ? 1 : 2)
            for s in [2.0, 10] { hit(.openHat, bar, s, 0.12) }
            if turn { for (i, d) in [RemixDrum.tomHigh, .tomHigh, .tomMiddle, .tomLow].enumerated() { hit(d, bar, 12 + Double(i), 0.42, pan: 0.45 - 0.3 * Float(i)) } }
            line(.pulseBass, beat, half, steps: energy > 0.5 ? sixteen : eighths, 0.92)
            hold(.pad, beat, half, center: 62, block.role == .hook ? 0.6 : 0.5)
            hold(.supersaw, beat, half, center: 64, 0.24, bright: 0.4)
            arpeggio(.pluck, beat, half, every: 1, center: 70, block.role == .hook ? 0.24 : 0.2, shape: 1)
        case .build:
            line(.pulseBass, beat, half, steps: eighths, 0.7)
            if b < block.bars / 2 { hit(.kick, bar, 0, 0.8); hit(.kick, bar, 8, 0.8) }
            hold(.pad, beat, half, center: 62, 0.6)
        case .breakdown:
            hold(.pad, beat, half, center: 60, 0.66, ninths: true)
            arpeggio(.bell, beat, half, every: 2, center: 72, 0.26, shape: c)
        }
    }

    private mutating func lofi(_ block: RemixBlock, _ bar: Int, _ b: Int, _ beat: Double, _ half: [RemixChord], _ late: Bool, _ turn: Bool, _ ending: Bool, _ a: Int, _ c: Int) {
        let kicks: [Double] = [[0, 10], [0, 7, 10], [0, 3, 10]][b % 2 == 0 ? 0 : a]
        let drums: Float = switch block.role { case .intro, .breakdown: 0; case .verse, .build: 0.86; case .outro: late ? 0 : 0.8; default: 1 }
        if drums > 0 {
            for s in kicks where !(ending && s > 9) { hit(.dustyKick, bar, s, 0.86 * drums) }
            hit(.dustySnare, bar, 4, 0.42 * drums); hit(.dustySnare, bar, 12, 0.44 * drums)
            for s in 0..<8 { hit(.dustyHat, bar, Double(s * 2) + (s % 2 == 1 ? 0.5 * swing * 4 / 2 : 0), (s % 2 == 0 ? 0.17 : 0.11) * drums, pan: 0.15) }
            if turn { hit(.dustySnare, bar, 15, 0.14); hit(.dustyHat, bar, 15, 0.1) }
        } else if late {
            for s in [4.0, 12] { hit(.rim, bar, s, 0.12) }
        }
        // Keys rolled a little, never quite together.
        let same = half[0].root == half[1].root && half[0].minor == half[1].minor
        let rhythm: [(Double, Double)] = same ? [[(0, 3.6)], [(0, 1.4), (1.5, 2.3)], [(0, 2.4), (2.5, 1.4)]][(a + b) % 3] : [(0, 1.9), (2, 1.9)]
        for (at, length) in rhythm {
            for (i, m) in voicing(half[at >= 2 ? 1 : 0], center: 62, sevenths: true, ninths: block.role != .verse).enumerated() {
                note(.electricPiano, beat + at + Double(i) * 0.022, length, m, 0.62 + 0.1 * random.unit())
            }
        }
        if block.role != .intro, block.role != .breakdown {
            line(.roundBass, beat, half, steps: [[(0, 5, 0), (7, 1.4, 0), (8, 5, 0)], [(0, 6, 0), (10, 4, 0)], [(0, 3, 0), (6, 1.6, 0), (8, 3.4, 0), (14, 1.6, 7)]][c], 0.74)
        }
        if block.role == .drop || block.role == .hook { hold(.warmPad, beat, half, center: 60, 0.3) }
    }

    // MARK: Between parts

    /// The snare closing in on the drop, noise climbing, then a breath.
    private mutating func rise(_ block: RemixBlock, at first: Int) {
        let bars = block.bars
        let snare: RemixDrum = recipe.style == .drumAndBass ? .crackSnare : recipe.style == .synthwave ? .gatedSnare : .snare
        for b in 0..<bars {
            let left = bars - b
            let every: Double = left > 4 ? 8 : left > 2 ? 4 : left == 2 ? 2 : 1
            let stop: Double = left == 1 ? 12 : 16
            for s in stride(from: left > 4 ? 4.0 : 0, to: stop, by: every) {
                let x = Float((Double(b) + s / 16) / Double(bars))
                hit(snare, first + b, s, 0.10 + 0.34 * x * x)
                if left <= 2 { hit(.clap, first + b, s, 0.05 + 0.16 * x) }
            }
        }
        score.sweeps.append(.init(at: sample(Double(first * 4)), count: sample(Double(bars * 4) - 0.95), rises: true, gain: 0.16 + 0.12 * energy))
        let end = Double((first + bars) * 4)
        score.gaps.append(sample(end - (recipe.style == .synthwave || recipe.style == .reggaeton ? 0.5 : 1))..<sample(end))
    }

    private mutating func transition(_ block: RemixBlock, at bar: Int, before: RemixBlock?, after: RemixBlock?) {
        guard !recipe.muted.contains(.drums), let before else { return }
        let at = sample(Double(bar * 4))
        let calm = recipe.style == .lofi
        let hits = block.role == .drop || block.role == .hook
        let was = before.role == .drop || before.role == .hook
        func lead(_ composer: inout RemixComposer, _ gain: Float) {
            let sample = RemixDrum.reverseCrash.sample
            composer.score.hits.append(.init(at: at - sample.count, drum: .reverseCrash, gain: gain, pan: 0))
        }
        if calm { return }
        if hits, !was {
            score.hits.append(.init(at: at, drum: .crash, gain: 0.4, pan: 0))
            score.hits.append(.init(at: at, drum: .impact, gain: 0.34 + 0.16 * energy, pan: 0))
            lead(&self, 0.34)
        } else if hits {
            score.hits.append(.init(at: at, drum: .crash, gain: 0.32, pan: 0.1))
            lead(&self, 0.2)
        } else if was {
            // Coming down.
            score.hits.append(.init(at: at, drum: .impact, gain: 0.3, pan: 0))
            score.hits.append(.init(at: at, drum: .crash, gain: 0.2, pan: 0))
            score.sweeps.append(.init(at: at, count: sample(4), rises: false, gain: 0.13))
        } else if block.role == .verse || block.role == .outro {
            score.hits.append(.init(at: at, drum: .crash, gain: 0.2, pan: 0))
            lead(&self, 0.14)
        }
    }

    // MARK: The tune

    /// The hook: the chorus's own tune, or one of its own, played by a
    /// synth and by the singer's voice cut up.
    private mutating func tune(_ block: RemixBlock, at first: Int) {
        var choice = RemixRandom(recipe.seed &* 977 &+ 5)
        let loop = self.loop(block) ?? min(4, block.bars)
        let own = sungTune(block, bars: loop)
        let melody = own ?? motif(block, bars: loop, &choice)
        let voice: RemixVoice
        let gain: Float
        switch recipe.style {
        case .house: voice = choice.pick([.pluck, .lead, .organ]); gain = 0.62
        case .frenchTouch: voice = choice.pick([.organ, .pluck, .lead]); gain = 0.44
        case .festival: voice = .lead; gain = 0.66
        case .drumAndBass: voice = choice.pick([.lead, .whistle, .pluck]); gain = 0.6
        case .futureBass: voice = choice.pick([.pluck, .bell, .lead]); gain = 0.5
        case .phonk: voice = .cowbell; gain = 0.8
        case .hardstyle: voice = .screech; gain = 0.9
        case .reggaeton: voice = choice.pick([.marimba, .whistle, .pluck]); gain = 0.66
        case .synthwave: voice = .lead; gain = 0.56
        case .lofi: voice = choice.pick([.bell, .whistle]); gain = 0.34
        case .slowed, .spedUp: return
        }
        // Cut-up vowels: the few best, whichever is nearest each note.
        let chops = Array(song.chops.prefix(3))
        let sings = !chops.isEmpty && !recipe.muted.contains(.chops)
        for round in stride(from: 0, to: block.bars, by: loop) {
            for n in melody {
                let at = Double((first + round) * 4) + n.beat
                guard n.beat < Double((block.bars - round) * 4) - 0.1 else { continue }
                // The last time round leaves a hole at the end.
                note(voice, at, n.length * 0.92, n.midi, gain, leads: true)
                if round >= loop || block.bars <= loop, voice != .cowbell, energy > 0.55 { note(voice, at, n.length * 0.92, n.midi + 12, gain * 0.32, leads: true) }
                guard sings else { continue }
                let target = Double(n.midi - 12) + Double(transpose)
                let chop = chops.min { abs($0.midi - target) < abs($1.midi - target) }!
                var up = target - chop.midi
                while up > 7 { up -= 12 }
                while up < -7 { up += 12 }
                let rate = pow(2, up / 12)
                let start = sample(at)
                let length = min(Int(chop.length * 44_100 / rate), sample(min(n.length, 1)))
                score.clips.append(.init(at: start, count: max(1_200, length), source: .chop, from: max(0, chop.time - 0.012) * 44_100, rate: rate,
                                         gain: 0.85, fadeIn: 180, fadeOut: 900, pan: n.midi % 2 == 0 ? 0.18 : -0.18))
            }
        }
    }

    private struct Sung { var beat: Double; var length: Double; var midi: Int }

    /// What's sung there, on the sixteenths, brought to where a lead plays.
    private func sungTune(_ block: RemixBlock, bars: Int) -> [Sung]? {
        let from = Double(block.beat), to = source(block, Double(bars * 4))
        var out: [Sung] = []
        for n in song.notes where n.beat >= from - 0.1 && n.beat < to - 0.1 && n.length * recipe.beats >= 0.2 {
            let at = (((n.beat - from) * recipe.beats) * 4).rounded() / 4
            let length = max(0.25, (n.length * recipe.beats * 4).rounded() / 4)
            guard at >= 0 else { continue }
            if let last = out.last {
                if at <= last.beat { continue }
                // The same note held on, or cut short by the next.
                if n.midi == last.midi, at - last.beat - last.length < 0.13, last.length < 1 { out[out.count - 1].length = at + length - last.beat; continue }
                if last.beat + last.length > at { out[out.count - 1].length = at - last.beat }
            }
            out.append(Sung(beat: at, length: length, midi: n.midi))
        }
        // A tune, not a few stray notes or someone talking.
        let filled = out.reduce(0) { $0 + $1.length } / Double(bars * 4)
        let kinds = Set(out.map { $0.midi % 12 })
        guard out.count >= bars * 2, filled > 0.32, kinds.count >= 3, kinds.count <= 7 else { return nil }
        let middle = out.map(\.midi).sorted()[out.count / 2]
        let shift = Int((Double(74 - middle) / 12).rounded()) * 12
        // Jumps no one would hum: an octave misheard.
        return out.map { n in
            var m = n.midi + shift
            while m - (middle + shift) > 9 { m -= 12 }
            while (middle + shift) - m > 9 { m += 12 }
            // Misheard, or bent: onto the key, the chord's side first.
            if !scale.contains(m % 12) {
                let tones = chord(block, Int(n.beat / 2)).tones
                m += tones.contains((m + 1) % 12) ? 1 : tones.contains((m + 11) % 12) ? -1 : scale.contains((m + 11) % 12) ? -1 : 1
            }
            return Sung(beat: n.beat, length: n.length, midi: m)
        }
    }

    /// A tune of its own: a rhythm that repeats, on the chords' notes.
    private func motif(_ block: RemixBlock, bars: Int, _ choice: inout RemixRandom) -> [Sung] {
        let rhythms: [[(Int, Int)]] = [
            [(0, 3), (3, 3), (6, 2), (8, 3), (11, 3), (14, 2)],
            [(0, 2), (3, 1), (4, 2), (7, 3), (10, 2), (12, 4)],
            [(0, 3), (3, 3), (6, 4), (12, 2), (14, 2)],
            [(2, 2), (4, 2), (7, 1), (8, 3), (11, 3), (14, 2)],
            [(0, 1), (2, 1), (3, 3), (6, 2), (8, 1), (10, 1), (11, 5)]
        ]
        let shapes = [[2, 1, 0, 1, 2, 1, 0], [0, 1, 2, 3, 2, 1, 0], [3, 2, 1, 2, 0, 1, 2], [0, 2, 1, 3, 1, 2, 0]]
        let rhythm = choice.pick(rhythms), shape = choice.pick(shapes), answer = choice.pick(shapes)
        var out: [Sung] = []
        for b in 0..<bars {
            for (i, (step, length)) in rhythm.enumerated() {
                let c = chord(block, b * 2 + step / 8)
                let v = voicing(c, center: 73, sevenths: false)
                let all = v + [v[0] + 12]
                var m = all[(b % 4 == 3 ? answer : shape)[i % 7] % all.count]
                // A step of the scale now and then, off the beat.
                if step % 4 != 0, choice.chance(0.3) {
                    let up = (1...3).first { scale.contains((m + $0) % 12) } ?? 0
                    m += up
                }
                out.append(Sung(beat: Double(b * 4) + Double(step) / 4, length: Double(length) / 4, midi: m))
            }
        }
        return out
    }

    // MARK: The song itself

    /// Between words, at a sample of the song set on the remix's beats.
    private func quiet(_ sample: Int) -> Bool { singer.isQuiet(Double(sample) / (recipe.beats * spb)) }

    /// Beats of the remix to samples of the song set on them.
    private func straight(_ beat: Double) -> Double { beat * recipe.beats * spb }

    private mutating func voices() {
        var bar = 0
        var last: (end: Double, clip: Int)?
        let room = Int(spb * 4)
        for (i, block) in recipe.blocks.enumerated() {
            defer { bar += block.bars }
            guard block.sings else { continue }
            let at = sample(Double(bar * 4)), count = sample(Double(block.bars * 4))
            let from = straight(Double(block.beat))
            // The words go on from the block before: one breath.
            if let last, abs(last.end - from) < 40, score.clips[last.clip].at + score.clips[last.clip].count >= at - 40, i > 0, recipe.blocks[i - 1].sings {
                score.clips[last.clip].count = at + count - score.clips[last.clip].at
                score.clips[last.clip].fadeOut = 0
                self.close(last.clip, room: room, next: i)
                let end = from + Double(count)
                self.keep(&bar, end: end, clip: last.clip, &last_)
            } else {
                // Its first words may start before the bar.
                var early = 0
                if !quiet(Int(from)) || !quiet(Int(from) - 1_500) {
                    while early < room, from - Double(early) > 0, !(quiet(Int(from) - early) && quiet(Int(from) - early - 2_000)) { early += 400 }
                    if early >= room { early = 900 }
                }
                early = min(early, at)
                if let last, early > 0 {
                    // Cut whatever was still being sung there.
                    let previous = score.clips[last.clip]
                    if previous.at + previous.count > at - early {
                        score.clips[last.clip].count = max(2_000, at - early - previous.at)
                        score.clips[last.clip].fadeOut = 1_500
                    }
                }
                score.clips.append(.init(at: at - early, count: count + early, source: .voice, from: from - Double(early), fadeIn: 500, fadeOut: 0))
                close(score.clips.count - 1, room: room, next: i)
                last_ = (from + Double(count), score.clips.count - 1)
            }
            last = last_
        }
    }

    private var last_: (end: Double, clip: Int)?
    private func keep(_ bar: inout Int, end: Double, clip: Int, _ last: inout (end: Double, clip: Int)?) { last = (end, clip) }

    /// Lets the last word finish, a bar at most.
    private mutating func close(_ index: Int, room: Int, next i: Int) {
        let clip = score.clips[index]
        let end = Int(clip.from) + clip.count
        var late = 0
        while late < room, !(quiet(end + late) && quiet(end + late + 2_000)) { late += 400 }
        if late >= room { late = room / 4 }
        if i + 1 < recipe.blocks.count, recipe.blocks[i + 1].sings { late = min(late, room / 4) }
        score.clips[index].count += late
        score.clips[index].fadeOut = min(3_000, max(600, late))
    }

    /// The song's own music under each block, cross-faded where it jumps.
    private mutating func beds() {
        guard !recipe.muted.contains(.original) else { return }
        var bar = 0
        for block in recipe.blocks {
            let at = sample(Double(bar * 4)), count = sample(Double(block.bars * 4))
            // Longer than the part it's from: round again every eight bars.
            let span = block.sings ? block.bars : loop(block) ?? min(block.bars, 8)
            var done = 0
            while done < block.bars {
                let bars = min(span, block.bars - done)
                let from = straight(Double(block.beat))
                let start = at + sample(Double(done * 4))
                score.clips.append(.init(at: max(0, start - 300), count: min(sample(Double(bars * 4)), at + count - start) + 600, source: .bed, from: from - Double(min(300, start)), fadeIn: 600, fadeOut: 600))
                done += bars
            }
            bar += block.bars
        }
    }
}
