import AVFoundation
import SwiftUI

/// Echoes, in the Playground: what the library's songs say word for word
/// alike, the longest first, a word less at a time.
struct EchoesView: View {
    let songs: [Song]

    static let symbol = "point.3.filled.connected.trianglepath.dotted"

    @StateObject private var model = EchoesModel()
    @AppStorage("echoesOtherArtists") private var otherArtists = false
    @State private var level: Int?
    /// The hero has scrolled away: the steps follow at the bottom.
    @State private var showsBar = false

    var body: some View {
        content
            .navigationTitle("Echoes")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Toggle(isOn: $otherArtists.animation(.smooth)) {
                            Label("Different Artists Only", systemImage: "person.2")
                        }
                    } label: {
                        Image(systemName: otherArtists ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    }
                    .accessibilityLabel("Filter")
                    .disabled(model.index == nil)
                }
            }
            .onAppear { model.load(songs) }
            .onDisappear { model.preview.stop() }
    }

    @ViewBuilder private var content: some View {
        if let index = model.index, let shelf = otherArtists ? model.others : model.all {
            if shelf.levels.isEmpty {
                ContentUnavailableView {
                    Label("No Echoes", systemImage: Self.symbol)
                } description: {
                    Text(otherArtists
                         ? "No songs by different artists share \(LyricEchoes.shortest) words in a row."
                         : "None of your songs share \(LyricEchoes.shortest) words in a row.")
                }
            } else {
                results(index, shelf: shelf)
            }
        } else if model.tooFew {
            ContentUnavailableView {
                Label("Not Enough Lyrics", systemImage: Self.symbol)
            } description: {
                Text("Echoes needs the lyrics of at least two songs.")
            }
        } else {
            VStack(spacing: 18) {
                Image(systemName: Self.symbol)
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(.tint)
                    .symbolEffect(.pulse, options: .repeating)
                VStack(spacing: 10) {
                    Text(model.progress < 0.85 ? "Reading the lyrics…" : "Looking for echoes…")
                        .font(.headline)
                        .contentTransition(.opacity)
                    ProgressView(value: model.progress)
                        .frame(width: 200)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.smooth, value: model.progress < 0.85)
        }
    }

    // MARK: Results

    private func current(_ shelf: EchoShelf) -> Int {
        guard let level, shelf.levels.contains(level) else { return shelf.levels.last ?? LyricEchoes.shortest }
        return level
    }

    private func results(_ index: EchoIndex, shelf: EchoShelf) -> some View {
        let current = current(shelf)
        let groups = shelf.groups[current] ?? []
        let lower = shelf.levels.last { $0 < current }
        let higher = shelf.levels.first { $0 > current }
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    hero(shelf, current: current, lower: lower, higher: higher)
                        .id("hero")

                    LazyVStack(spacing: 16) {
                        ForEach(groups) { group in
                            EchoCardHost(group: group, index: index, model: model, preview: model.preview)
                        }
                    }
                    .id(current)
                    .transition(.opacity)

                    Text("Versions of a song count once, and so do the lines it repeats.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 250
            } action: { _, scrolled in
                withAnimation(.smooth(duration: 0.3)) { showsBar = scrolled }
            }
            .safeAreaInset(edge: .bottom) {
                if showsBar {
                    bar(current: current, lower: lower, higher: higher) { target in
                        select(target)
                        withAnimation(.smooth) { proxy.scrollTo("hero", anchor: .top) }
                    }
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .sensoryFeedback(.selection, trigger: current)
    }

    private func select(_ target: Int?) {
        guard let target else { return }
        model.preview.stop()
        withAnimation(.smooth) { level = target }
    }

    private func hero(_ shelf: EchoShelf, current: Int, lower: Int?, higher: Int?) -> some View {
        let count = shelf.groups[current]?.count ?? 0
        let songs = shelf.songCounts[current] ?? 0
        return VStack(spacing: 4) {
            HStack(spacing: 18) {
                stepButton("minus", label: "Fewer Words", target: lower)
                Text(current, format: .number)
                    .font(.system(size: 84, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(current)))
                    .frame(minWidth: 130)
                    .accessibilityHidden(true)
                stepButton("plus", label: "More Words", target: higher)
            }
            Text("words in common")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("\(current) words in common"))
            Text(verbatim: String(localized: "\(count) echoes") + " · " + String(localized: "\(songs) songs"))
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .contentTransition(.numericText())
            if shelf.levels.count > 1 {
                EchoesHistogram(counts: shelf.counts, range: (shelf.levels.first ?? current)...(shelf.levels.last ?? current), selected: current) { select($0) }
                    .padding(.top, 18)
                    .padding(.horizontal, 8)
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    private func stepButton(_ symbol: String, label: LocalizedStringKey, target: Int?) -> some View {
        Button { select(target) } label: {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 50, height: 50)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .buttonRepeatBehavior(.enabled)
        .disabled(target == nil)
        .accessibilityLabel(label)
    }

    /// The steps, once the hero is out of sight.
    private func bar(current: Int, lower: Int?, higher: Int?, onSelect: @escaping (Int?) -> Void) -> some View {
        HStack(spacing: 2) {
            Button { onSelect(lower) } label: {
                Image(systemName: "minus")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .disabled(lower == nil)
            .accessibilityLabel("Fewer Words")
            Text("\(current) words in common")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(current)))
                .padding(.horizontal, 6)
            Button { onSelect(higher) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .disabled(higher == nil)
            .accessibilityLabel("More Words")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// How many echoes each length has; touch or slide along it to pick one.
private struct EchoesHistogram: View {
    let counts: [Int: Int]
    let range: ClosedRange<Int>
    let selected: Int
    let onSelect: (Int) -> Void

    var body: some View {
        let levels = Array(range)
        let peak = log(Double((counts.values.max() ?? 1) + 1))
        GeometryReader { geometry in
            let spacing: CGFloat = levels.count > 30 ? 2 : 4
            let width = min(14, max(2, (geometry.size.width - spacing * CGFloat(levels.count - 1)) / CGFloat(levels.count)))
            let inset = (geometry.size.width - (width + spacing) * CGFloat(levels.count) + spacing) / 2
            ZStack(alignment: .topLeading) {
                HStack(alignment: .bottom, spacing: spacing) {
                    ForEach(levels, id: \.self) { level in
                        let count = counts[level] ?? 0
                        Capsule()
                            .fill(level == selected ? AnyShapeStyle(.tint) : count > 0 ? AnyShapeStyle(.secondary.opacity(0.4)) : AnyShapeStyle(.quaternary))
                            .frame(width: width, height: count > 0 ? 6 + 34 * log(Double(count) + 1) / max(peak, 0.001) : 4)
                    }
                }
                .frame(width: geometry.size.width, height: 40, alignment: .bottom)
                Group {
                    Text(range.lowerBound, format: .number)
                        .position(x: inset + width / 2, y: 54)
                    Text(range.upperBound, format: .number)
                        .position(x: geometry.size.width - inset - width / 2, y: 54)
                }
                .font(.caption2.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let slot = Int(((value.location.x - inset) / (width + spacing)).rounded(.down))
                pick(near: range.lowerBound + min(max(0, slot), levels.count - 1))
            })
        }
        .frame(height: 62)
        .animation(.smooth, value: selected)
        .accessibilityHidden(true)
    }

    private func pick(near level: Int) {
        let nearest = counts.keys.filter { counts[$0, default: 0] > 0 }.min { abs($0 - level) < abs($1 - level) }
        if let nearest, nearest != selected { onSelect(nearest) }
    }
}

// MARK: - Card

/// Watches what plays for one card, so a line sung redraws the card that
/// plays it, not every card.
private struct EchoCardHost: View {
    let group: EchoGroup
    let index: EchoIndex
    let model: EchoesModel
    @ObservedObject var preview: EchoPreview

    var body: some View {
        let plays = preview.playing?.group == group.id
        EchoCard(group: group, index: index, model: model, preview: preview,
                 playing: plays ? preview.playing?.member : nil,
                 activeLine: plays ? preview.activeLine : nil,
                 playsAll: preview.chain == group.id)
            .equatable()
    }
}

/// One echo: the words, then the songs that say them.
private struct EchoCard: View, Equatable {
    let group: EchoGroup
    let index: EchoIndex
    let model: EchoesModel
    let preview: EchoPreview
    /// The song of this echo playing, if one is.
    let playing: EchoMember?
    let activeLine: Int?
    let playsAll: Bool

    @State private var open: Set<EchoMember> = []
    @State private var showsAll = false

    private static let folded = 4

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.group.id == rhs.group.id && lhs.playing == rhs.playing
            && lhs.activeLine == rhs.activeLine && lhs.playsAll == rhs.playsAll
            && lhs.model === rhs.model
    }

    private var members: [EchoMember] {
        showsAll ? group.members : Array(group.members.prefix(Self.folded))
    }

    var body: some View {
        let detail = model.detail(for: group, in: index)
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "“\(detail.phrase)”"))
                .font(.title3.weight(.bold))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: detail.caption)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
                .padding(.bottom, 6)

            ForEach(Array(members.enumerated()), id: \.element) { offset, member in
                if offset > 0 { Divider().padding(.leading, 56) }
                row(member, passage: detail.passages[member])
            }

            if group.members.count > Self.folded {
                Button {
                    withAnimation(.smooth) { showsAll.toggle() }
                } label: {
                    showsAll ? Text("Show Less") : Text("Show All \(group.members.count)")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.top, 8)
            }

            if detail.ordered.count >= 2 {
                Button {
                    playsAll ? preview.stop() : preview.play(detail.ordered, chain: group.id)
                } label: {
                    Label(playsAll ? "Stop" : "Play the Echo", systemImage: playsAll ? "stop.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                }
                .buttonStyle(.glass)
                .padding(.top, 12)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .onChange(of: playing) { _, playing in
            // What plays is shown, as it's sung.
            guard let playing, !open.contains(playing) else { return }
            withAnimation(.smooth) {
                _ = open.insert(playing)
                if !members.contains(playing) { showsAll = true }
            }
        }
    }

    private func row(_ member: EchoMember, passage: EchoPreview.Passage?) -> some View {
        let song = model.songs[member.text]
        let text = index.texts[member.text]
        let isOpen = open.contains(member)
        let isPlaying = playing == member
        let start = text.flatMap { $0.lines[$0.line(ofWord: member.word)].start }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(.smooth) {
                        if isOpen { open.remove(member) } else { open.insert(member) }
                    }
                } label: {
                    HStack(spacing: 12) {
                        ArtworkImage(source: song.artworkSource, cornerRadius: 6, points: 44)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(song.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(song.artist.artistDisplay)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        Spacer(minLength: 8)
                        if isPlaying {
                            Image(systemName: "waveform")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tint)
                                .symbolEffect(.variableColor.iterative.reversing, options: .repeating)
                                .transition(.opacity)
                        } else if let start {
                            Text(Duration.seconds(start).formatted(.time(pattern: .minuteSecond)))
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .transition(.opacity)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen ? "Hides the lines" : "Shows the lines")

                if let passage {
                    Button {
                        isPlaying ? preview.stop() : preview.play([passage])
                    } label: {
                        Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(isPlaying ? "Stop" : "Play")
                }
            }
            .padding(.vertical, 8)

            if isOpen, let text {
                EchoExcerpt(text: text, word: member.word, length: group.length, activeLine: isPlaying ? activeLine : nil)
                    .padding(.leading, 56)
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
    }
}

/// The lines around the words, the words in color; while they play, the
/// line sung stands out.
private struct EchoExcerpt: View {
    let text: EchoText
    let word: Int
    let length: Int
    let activeLine: Int?

    var body: some View {
        let first = text.line(ofWord: word)
        let last = text.line(ofWord: word + length - 1)
        let shown = max(0, first - 1)...min(text.lines.count - 1, last + 1)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(shown), id: \.self) { line in
                let inside = (first...last).contains(line)
                Text(attributed(line))
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(inside ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .opacity(activeLine == nil || activeLine == line ? 1 : 0.45)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.smooth, value: activeLine)
    }

    private func attributed(_ index: Int) -> AttributedString {
        let line = text.lines[index]
        var string = AttributedString(line.text)
        let words = word..<(word + length)
        for (offset, range) in EchoWords.ranges(in: line.text).enumerated() where words.contains(line.firstWord + offset) {
            if let found = Range(range, in: string) { string[found].foregroundColor = AppTint.gamesColor }
        }
        return string
    }

    /// The words as written, a slash where a line ends.
    static func phrase(in text: EchoText, from word: Int, length: Int) -> String {
        let last = word + length - 1
        var parts: [String] = []
        for index in text.line(ofWord: word)...text.line(ofWord: last) {
            let line = text.lines[index]
            let ranges = EchoWords.ranges(in: line.text)
            let from = max(word - line.firstWord, 0)
            let to = min(last - line.firstWord, ranges.count - 1)
            guard from <= to else { continue }
            parts.append(String(line.text[ranges[from].lowerBound..<ranges[to].upperBound]))
        }
        return parts.joined(separator: " / ")
    }
}

// MARK: - Model

/// The echoes by length, for one filter.
struct EchoShelf: Sendable {
    let groups: [Int: [EchoGroup]]
    /// The lengths with echoes, shortest first.
    let levels: [Int]
    let counts: [Int: Int]
    let songCounts: [Int: Int]

    init(_ index: EchoIndex, otherArtists: Bool) {
        var groups: [Int: [EchoGroup]] = [:]
        var songCounts: [Int: Int] = [:]
        for (level, list) in index.groups {
            let kept = otherArtists ? list.filter { $0.artistCount >= 2 } : list
            guard !kept.isEmpty else { continue }
            groups[level] = kept
            songCounts[level] = Set(kept.flatMap { $0.members.map(\.text) }).count
        }
        self.groups = groups
        levels = groups.keys.sorted()
        counts = groups.mapValues(\.count)
        self.songCounts = songCounts
    }
}

/// What a card shows of an echo, worked out once.
struct EchoDetail {
    let phrase: String
    let caption: String
    /// The songs that can be heard, in the echo's order.
    let ordered: [EchoPreview.Passage]
    let passages: [EchoMember: EchoPreview.Passage]
}

@MainActor
final class EchoesModel: ObservableObject {
    @Published private(set) var progress: Double = 0
    @Published private(set) var index: EchoIndex?
    @Published private(set) var tooFew = false
    /// Parallel to the index's texts.
    private(set) var songs: [Song] = []
    /// The artist each song counts for, and whether it can be heard here:
    /// parallel to the songs.
    private var artists: [String] = []
    private var playable: [Bool] = []
    /// By echo, as cards first show them.
    private var details: [Int: EchoDetail] = [:]
    private(set) var all: EchoShelf?
    private(set) var others: EchoShelf?
    let preview = EchoPreview()

    private var job: Task<Void, Never>?

    /// Kept while the app runs: the library rarely changes between visits.
    private struct Cache {
        let key: Int
        let index: EchoIndex
        let all: EchoShelf
        let others: EchoShelf
    }
    private static var cache: Cache?

    func load(_ library: [Song]) {
        guard index == nil, job == nil, !tooFew else { return }
        job = Task {
            // A look at every song's files: off the main thread.
            let (songs, found, playable, key) = await Task.detached(priority: .userInitiated) {
                let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                var songs: [Song] = []
                var sources: [LyricEchoes.Source] = []
                var playable: [Bool] = []
                for song in library {
                    guard let stored = song.lrcFilePath, !stored.isEmpty,
                          let url = LibraryService.resolveLyricsURL(stored: stored, documents: documents) else { continue }
                    songs.append(song)
                    sources.append(LyricEchoes.Source(songID: song.id, lyrics: url, title: song.title, artist: LibraryIndex.artistName(for: song)))
                    playable.append(song.isExcerptPlayable)
                }
                return (songs, sources, playable, sources.count >= 2 ? LyricEchoes.fingerprint(sources) : 0)
            }.value
            guard found.count >= 2 else {
                job = nil
                tooFew = true
                return
            }
            self.songs = songs
            self.artists = found.map(\.artist)
            self.playable = playable
            if let cache = Self.cache, cache.key == key {
                show(cache)
                return
            }
            let report: @Sendable (Double) -> Void = { [weak self] value in
                Task { @MainActor in self?.progress = value }
            }
            let (index, all, others) = await Task.detached(priority: .userInitiated) {
                let index = await LyricEchoes.build(found, progress: report)
                return (index, EchoShelf(index, otherArtists: false), EchoShelf(index, otherArtists: true))
            }.value
            let cache = Cache(key: key, index: index, all: all, others: others)
            Self.cache = cache
            withAnimation(.smooth) { show(cache) }
        }
    }

    func detail(for group: EchoGroup, in index: EchoIndex) -> EchoDetail {
        if let detail = details[group.id] { return detail }
        var phrase = ""
        if let first = group.members.first, let text = index.texts[first.text] {
            phrase = EchoExcerpt.phrase(in: text, from: first.word, length: group.length)
        }
        var caption = String(localized: "\(group.members.count) songs")
        if group.artistCount == 1, let first = group.members.first {
            caption += " · " + artists[first.text]
        } else {
            caption += " · " + String(localized: "\(group.artistCount) artists")
        }
        let ordered = group.members.compactMap { passage($0, of: group, in: index) }
        let detail = EchoDetail(phrase: phrase, caption: caption, ordered: ordered,
                                passages: Dictionary(ordered.map { ($0.member, $0) }, uniquingKeysWith: { first, _ in first }))
        details[group.id] = detail
        return detail
    }

    /// The lines with the words, heard from the first one: only with
    /// synced lyrics and a song that can be played.
    private func passage(_ member: EchoMember, of group: EchoGroup, in index: EchoIndex) -> EchoPreview.Passage? {
        guard playable[member.text], let text = index.texts[member.text] else { return nil }
        let firstLine = text.line(ofWord: member.word)
        let lastLine = text.line(ofWord: member.word + group.length - 1)
        guard let start = text.lines[firstLine].start else { return nil }
        let sung = text.lines[lastLine].end ?? ((text.lines[lastLine].start ?? start) + 6)
        let end = min(max(sung, start + 2.5), start + 20)
        let lines = (firstLine...lastLine).compactMap { line in
            text.lines[line].start.map { EchoPreview.LineStart(line: line, time: $0) }
        }
        return EchoPreview.Passage(group: group.id, member: member, song: songs[member.text],
                                   start: max(0, start - 0.25), end: end + 0.15, lines: lines)
    }

    private func show(_ cache: Cache) {
        job = nil
        guard cache.index.texts.lazy.filter({ $0 != nil }).count >= 2 else {
            tooFew = true
            return
        }
        all = cache.all
        others = cache.others
        index = cache.index
    }
}

/// Plays the lines of an echo from the songs themselves, one song after
/// the other; what was playing pauses meanwhile.
@MainActor
final class EchoPreview: ObservableObject {
    struct LineStart: Equatable {
        let line: Int
        let time: TimeInterval
    }

    struct Passage: Equatable {
        let group: Int
        let member: EchoMember
        /// Where it plays from is asked when it plays (a look at the disk).
        let song: Song
        let start: TimeInterval
        let end: TimeInterval
        let lines: [LineStart]
    }

    struct Playing: Equatable {
        let group: Int
        let member: EchoMember
    }

    @Published private(set) var playing: Playing?
    /// The echo played song after song.
    @Published private(set) var chain: Int?
    /// The line sung, in the song playing.
    @Published private(set) var activeLine: Int?

    private var queue: [Passage] = []
    private var current: Passage?
    private var player: AVPlayer?
    private var timer: Timer?
    private var started = false
    private var askedAt = Date()
    private var resumesPlayer = false
    private var sessionActive = false

    func play(_ passages: [Passage], chain: Int? = nil) {
        queue = passages
        self.chain = chain
        sessionActive = false
        advance()
    }

    func stop() {
        queue = []
        stopAudio()
        finish()
    }

    private func advance() {
        stopAudio()
        guard !queue.isEmpty else {
            finish()
            return
        }
        let passage = queue.removeFirst()
        let main = AppModel.shared.playerVM
        if main.isPlaying {
            resumesPlayer = true
            main.togglePlayPause()
        }
        if !sessionActive {
            sessionActive = true
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        let player = AVPlayer(url: passage.song.excerptURL)
        player.volume = 0
        self.player = player
        current = passage
        started = false
        askedAt = Date()
        withAnimation(.smooth) {
            playing = Playing(group: passage.group, member: passage.member)
            activeLine = passage.lines.first?.line
        }
        player.seek(to: CMTime(seconds: passage.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            Task { @MainActor in
                guard done, let self, self.player === player else { return }
                player.play()
            }
        }
        if timer == nil {
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    private func tick() {
        guard let player, let current else { return }
        let time = player.currentTime().seconds
        if !started {
            if player.timeControlStatus == .playing, time >= current.start - 0.5 {
                started = true
            } else {
                // A stream that doesn't come: the next song.
                if player.currentItem?.status == .failed || Date().timeIntervalSince(askedAt) > 10 { advance() }
                return
            }
        }
        // In and out softly, not cut mid-word.
        let fadeIn = (time - current.start) / 0.15
        let fadeOut = (current.end - time) / 0.4
        player.volume = Float(max(0, min(1, min(fadeIn, fadeOut))))
        if let line = current.lines.last(where: { $0.time <= time + 0.1 })?.line, line != activeLine {
            withAnimation(.smooth) { activeLine = line }
        }
        if time >= current.end || player.currentItem?.status == .failed { advance() }
    }

    private func stopAudio() {
        player?.pause()
        player = nil
        current = nil
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        if playing != nil || chain != nil {
            withAnimation(.smooth) {
                playing = nil
                chain = nil
                activeLine = nil
            }
        }
        if resumesPlayer {
            resumesPlayer = false
            AppModel.shared.playerVM.togglePlayPause()
        }
    }
}
