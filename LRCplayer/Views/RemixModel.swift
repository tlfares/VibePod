import Accelerate
import AVFoundation
import SwiftUI
import Synchronization

// MARK: - What it's made from

/// A song once it's separated and listened to: all a remix needs of it.
final class RemixMaterial: @unchecked Sendable {
    let track: StageTrack
    let analysis: RemixSong
    let singer: RemixSinger

    private init(track: StageTrack, analysis: RemixSong) {
        self.track = track
        self.analysis = analysis
        singer = RemixSinger(track, analysis)
    }

    /// Nil when no beat can be followed in it.
    static func make(_ id: UUID, track: StageTrack, lines: [(time: TimeInterval, text: String)]) -> RemixMaterial? {
        if let known = RemixAnalysisStore.load(id, count: track.count) { return RemixMaterial(track: track, analysis: known) }
        guard let analysis = RemixAnalyzer.analyze(track, lines: lines) else { return nil }
        RemixAnalysisStore.save(analysis, id: id, count: track.count)
        return RemixMaterial(track: track, analysis: analysis)
    }
}

/// What was heard in each song, kept: a remix's sections are on these beats.
enum RemixAnalysisStore {
    private struct Stored: Codable {
        var version: Int
        var count: Int
        var song: RemixSong
    }

    private static let version = 1
    private static let directory = URL.applicationSupportDirectory.appending(path: "Remix/Songs", directoryHint: .isDirectory)

    /// `count`: the song's samples, to be sure it's still the same file.
    static func load(_ id: UUID, count: Int? = nil) -> RemixSong? {
        guard let data = try? Data(contentsOf: directory.appending(path: "\(id.uuidString).json")),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.version == version, count == nil || stored.count == count, stored.song.beats.count > 8 else { return nil }
        return stored.song
    }

    static func save(_ song: RemixSong, id: UUID, count: Int) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Stored(version: version, count: count, song: song))
            .write(to: directory.appending(path: "\(id.uuidString).json"), options: .atomic)
    }
}

/// The songs whose separated sound is kept: those of the Mashup's and the
/// Remix's drafts, of what they made for the library, and the last ones
/// each had on screen.
@MainActor
enum KeptStems {
    static func update(onScreen: [UUID], mashups: [MashupDraft]? = nil, remixes: [RemixDraft]? = nil) {
        var ids = Set(onScreen)
        for draft in mashups ?? MashupDrafts.load() { ids.formUnion([draft.vocals, draft.music]) }
        for draft in remixes ?? RemixDrafts.load() { ids.insert(draft.song) }
        ids.formUnion(MashupModel.lastSongs)
        if let last = RemixModel.lastSong { ids.insert(last) }
        let library = AppModel.shared.libraryService
        for song in library.songs {
            if let origin = song.mashup { ids.formUnion([origin.vocals, origin.music]) }
            if let origin = song.remix { ids.insert(origin.song) }
        }
        VocalsCache.keep(ids.filter { library.song(withID: $0) != nil })
    }
}

// MARK: - Drafts

/// A remix kept to come back to: which song and how it's made.
struct RemixDraft: Codable, Identifiable, Hashable {
    var id = UUID()
    var song: UUID
    /// Shown even once the song has left the library.
    var title: String
    var artist: String
    var recipe: RemixRecipe
    var changed = Date.now
}

@MainActor
enum RemixDrafts {
    private static var fileURL: URL { URL.applicationSupportDirectory.appending(path: "Remix/Drafts.json") }
    private static let writeQueue = DispatchQueue(label: "RemixDrafts.write", qos: .utility)

    static func load() -> [RemixDraft] {
        guard let data = try? Data(contentsOf: fileURL),
              let drafts = try? JSONDecoder().decode([RemixDraft].self, from: data) else { return [] }
        return drafts.sorted { $0.changed > $1.changed }
    }

    /// Serial: the last change always lands last.
    static func store(_ drafts: [RemixDraft]) {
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

// MARK: - Model

@MainActor
@Observable
final class RemixModel {
    static let recentKey = "remixRecent"
    private static let savedKey = "remixLast"
    /// Shorter isn't a song; longer doesn't fit in memory twice.
    static let lengths: ClosedRange<TimeInterval> = 45...600

    let songs: [Song]
    let clock = MashupClock()
    private(set) var song: Song? {
        didSet { if song?.id != oldValue?.id { look = nil } }
    }
    /// The cover chosen for this remix, in its video or for the library.
    var look: RemixCoverLook?
    /// The remix as it's asked for; `shown` is the one on its way to be
    /// heard, a moment later.
    private(set) var recipe: RemixRecipe?
    private(set) var shown: RemixRecipe?
    private(set) var analysis: RemixSong?
    private(set) var suggested: RemixStyle?
    /// How it was before each change, and what was undone since.
    private(set) var past: [RemixRecipe] = []
    private(set) var future: [RemixRecipe] = []
    /// The remix as the app makes it by itself.
    private(set) var automatic: RemixRecipe?
    /// Chosen before the song is ready.
    private(set) var wantedStyle: RemixStyle?
    private(set) var isPlaying = false
    private(set) var isWaiting = false
    /// Play was touched before it was ready: it starts by itself.
    private(set) var wantsPlay = false
    private(set) var isRendering = false
    private(set) var separation: Double?
    private(set) var failed = false
    private(set) var exportProgress: Double?
    private(set) var libraryProgress: Double?
    private(set) var canExport = false
    /// How loud each half-second is; nil where it's not made yet.
    private(set) var overview: [Float?] = []
    /// The section playing.
    private(set) var section: Int?
    private(set) var color = Color.white
    private(set) var backdrop = Color.black
    private(set) var notice: String?
    private(set) var drafts: [RemixDraft] = []
    private(set) var draftID: UUID?
    private(set) var diceTurn = 0
    private(set) var draftTurn = 0
    private(set) var styleTurn = 0
    private(set) var editTurn = 0
    private(set) var readyTurn = 0
    private(set) var libraryTurn = 0

    @ObservationIgnored private let stage = RemixStage()
    @ObservationIgnored private var material: RemixMaterial?
    @ObservationIgnored private var stems: (setting: RemixStems.Setting, stems: RemixStems)?
    @ObservationIgnored private var take: RemixTake?
    @ObservationIgnored private var lyrics: LRCLyrics?
    @ObservationIgnored private var job: SeparationJob?
    @ObservationIgnored private var separationTask: Task<Bool, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var renderStop: Stop?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var colorTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var measuring = false
    @ObservationIgnored private var measured = false
    @ObservationIgnored private var hasPlayed = false
    @ObservationIgnored private var resumesPlayer = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var ticks = 0
    /// The remix as the last change left it.
    @ObservationIgnored private var settled: RemixRecipe?
    @ObservationIgnored private var lastChange: (kind: Change, at: Date)?
    /// The slider being moved, its change not made yet.
    @ObservationIgnored private var sliding: Change?
    @ObservationIgnored private var slideTask: Task<Void, Never>?
    @ObservationIgnored private let byID: [UUID: Song]
    /// The library remix it was opened from, if any.
    @ObservationIgnored let editing: Song?

    /// Gives up on what's being made, from any thread.
    private final class Stop: Sendable {
        private let flag = Atomic<Bool>(false)
        var isStopped: Bool { flag.load(ordering: .relaxed) }
        func stop() { flag.store(true, ordering: .relaxed) }
    }

    init(songs: [Song], editing: Song? = nil) {
        self.songs = songs.filter { Self.lengths.contains($0.duration) && !$0.isMade }
        byID = Dictionary(self.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.editing = editing
    }

    @ObservationIgnored private let interruptions = StageInterruptions()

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
        drafts = RemixDrafts.load()
        if let origin = editing?.remix, let song = byID[origin.song] {
            open(song, recipe: origin.recipe, draft: drafts.first { $0.song == song.id && $0.recipe == origin.recipe }?.id)
        } else if let saved = Self.saved, let song = byID[saved.song] {
            open(song, recipe: saved.recipe, draft: drafts.first { $0.id == saved.draft && $0.song == song.id }?.id)
        } else if let current = AppModel.shared.playerVM.currentSong, let song = byID[current.id] {
            open(song)
        } else if let song = songs.filter({ VocalsCache.contains($0.id) }).randomElement() ?? songs.filter({ $0.lrcFilePath != nil }).randomElement() ?? songs.randomElement() {
            open(song)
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
        letGo()
        exportTask?.cancel()
        VocalSeparator.releaseModel()
        if resumesPlayer {
            resumesPlayer = false
            AppModel.shared.playerVM.togglePlayPause()
        }
    }

    /// Nothing left at work on the song on screen; what's separated of it
    /// is kept for next time.
    private func letGo() {
        loadTask?.cancel()
        renderTask?.cancel()
        renderStop?.stop()
        separationTask?.cancel()
        guard let job, !job.isDone else { return }
        let task = separationTask
        Task.detached(priority: .utility) {
            _ = await task?.value
            job.keepProgress()
        }
    }

    // MARK: The song

    func choose(_ song: Song) {
        let ids = [song.id] + MusicTilesGame.recentIDs(from: UserDefaults.standard.string(forKey: Self.recentKey) ?? "").filter { $0 != song.id }
        UserDefaults.standard.set(ids.prefix(6).map(\.uuidString).joined(separator: "\n"), forKey: Self.recentKey)
        guard song.id != self.song?.id else { return }
        wantedStyle = nil
        open(song)
    }

    /// Songs already separated: no wait.
    func readySongs() -> [Song] {
        songs.filter { $0.id != song?.id && VocalsCache.contains($0.id) }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func open(_ song: Song, recipe: RemixRecipe? = nil, draft: UUID? = nil) {
        letGo()
        let before = separationTask
        stage.clear()
        isPlaying = false
        isWaiting = false
        material = nil
        stems = nil
        take = nil
        job = nil
        lyrics = nil
        self.song = song
        self.recipe = recipe
        shown = recipe
        analysis = nil
        suggested = nil
        automatic = nil
        forgetChanges()
        separation = nil
        failed = false
        isRendering = false
        canExport = false
        hasPlayed = false
        overview = []
        section = nil
        draftID = draft
        clock.time = 0
        clock.line = nil
        clock.lineIndex = nil
        updateColors()
        load(song, after: before)
        save()
        KeptStems.update(onScreen: [song.id], remixes: drafts)
    }

    private func load(_ song: Song, after before: Task<Bool, Never>?) {
        let url = song.isMediaLibraryItem ? song.fileURL : song.playableFileURL
        let id = song.id
        let lyricsURL = AppModel.shared.libraryService.resolvedLyricsURL(for: song)
        loadTask = Task { [weak self] in
            let words = await Task.detached(priority: .userInitiated) { () -> LRCLyrics? in
                guard let lyricsURL, let lyrics = LRCParser.parse(url: lyricsURL), lyrics.hasTimedLyrics else { return nil }
                return lyrics
            }.value
            let prepared = await Task.detached(priority: .userInitiated) { () -> (track: StageTrack, job: SeparationJob?)? in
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
            guard let self, !Task.isCancelled else { return }
            lyrics = words.map { LyricsMarks.forGames($0, songID: id).lyrics }
            guard let prepared else {
                giveUp()
                return
            }
            if let job = prepared.job {
                self.job = job
                separation = job.fraction
                // Never two at once.
                _ = await before?.value
                guard !Task.isCancelled else { return }
                let task = Task.detached(priority: .userInitiated) { await VocalSeparator.separate([job]) {} }
                separationTask = task
                let done = await task.value
                guard !Task.isCancelled else { return }
                self.job = nil
                separation = nil
                guard done else {
                    giveUp()
                    return
                }
            }
            let track = prepared.track
            // On the song's own time: the file's lyrics can be shifted.
            let lines = words.map { lyrics in lyrics.lines.filter { !$0.isInstrumentalGap }.map { (time: max(0, $0.time - lyrics.offset), text: $0.text) } } ?? []
            let material = await Task.detached(priority: .userInitiated) { RemixMaterial.make(id, track: track, lines: lines) }.value
            guard !Task.isCancelled else { return }
            guard let material else {
                giveUp()
                return
            }
            ready(material)
        }
    }

    private func giveUp() {
        failed = true
        wantsPlay = false
        separation = nil
    }

    private func ready(_ material: RemixMaterial) {
        self.material = material
        let song = material.analysis
        analysis = song
        let best = RemixArranger.suggestions(song).first ?? .house
        suggested = best
        automatic = RemixArranger.recipe(song, best)
        if let recipe, !recipe.blocks.isEmpty, recipe.blocks.allSatisfy({ $0.beat < song.beats.count }) {
            if let wantedStyle, wantedStyle != recipe.style { self.recipe = RemixArranger.recipe(song, wantedStyle, like: recipe) }
        } else {
            recipe = RemixArranger.recipe(song, wantedStyle ?? best)
        }
        wantedStyle = nil
        readyTurn += 1
        forgetChanges()
        render()
    }

    // MARK: Making it

    /// Writes the remix as it's asked for now; what's heard goes on until
    /// it's ready there.
    private func render(after delay: Duration = .zero) {
        save()
        guard let material, let recipe else { return }
        renderTask?.cancel()
        renderStop?.stop()
        let stop = Stop()
        renderStop = stop
        isRendering = true
        canExport = false
        let known = stems
        renderTask = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            let setting = RemixStems.Setting(recipe)
            let made = await Task.detached(priority: .userInitiated) { () -> RemixTake? in
                let stems = known?.setting == setting ? known?.stems : RemixStems.make(material.track, material.analysis, setting) { stop.isStopped }
                guard let stems, !stop.isStopped else { return nil }
                return RemixTake(song: material.analysis, recipe: recipe, stems: stems, singer: material.singer)
            }.value
            guard let self, !Task.isCancelled else { return }
            guard let made else {
                isRendering = false
                return
            }
            stems = (setting, made.stems)
            take = made
            withAnimation(.smooth(duration: 0.4)) { self.shown = recipe }
            stage.go(to: made)
            made.start()
            measured = false
            measure()
            updateSection()
        }
    }

    /// The waves of what's made so far.
    private func measure() {
        guard let take, !measuring, !measured else { return }
        measuring = true
        let complete = take.isComplete
        let bins = max(1, Int((Double(take.count) / StageTrack.sampleRate * Self.barsPerSecond).rounded(.up)))
        Task { [weak self] in
            let values = await Task.detached(priority: .userInitiated) { take.overview(bins) }.value
            guard let self else { return }
            measuring = false
            guard self.take === take else { return }
            overview = values
            measured = complete
        }
    }

    static let barsPerSecond = 2.0

    // MARK: Going back

    /// Touched again and again, these are one change.
    private enum Change { case voice, energy, original, tempo, key, other }

    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    /// It isn't as the app made it any more.
    var canReset: Bool {
        guard let automatic, let recipe else { return false }
        return !recipe.sounds(like: automatic)
    }

    private func forgetChanges() {
        past = []
        future = []
        settled = recipe
        lastChange = nil
        sliding = nil
        slideTask?.cancel()
    }

    /// The remix was changed: kept to come back to, and made.
    private func changed(_ kind: Change = .other, after delay: Duration = .zero) {
        remember(kind)
        render(after: delay)
    }

    /// Keeps how it was before what changed since last time. Also called
    /// before each change: a slider can still be on its way when another
    /// button is touched, and it's a change of its own.
    private func remember(_ kind: Change = .other) {
        let kind = sliding ?? kind
        sliding = nil
        slideTask?.cancel()
        if let settled, let recipe, !recipe.sounds(like: settled) {
            let goesOn = kind != .other && lastChange?.kind == kind && Date.now.timeIntervalSince(lastChange?.at ?? .distantPast) < 1.5
            if !goesOn || past.isEmpty {
                past.append(settled)
                if past.count > 100 { past.removeFirst() }
            }
            future = []
            lastChange = (kind, .now)
        }
        settled = recipe
    }

    func undo() {
        remember()
        guard let recipe, let before = past.popLast() else { return }
        future.append(recipe)
        goBack(to: before)
    }

    func redo() {
        remember()
        guard let recipe, let next = future.popLast() else { return }
        past.append(recipe)
        goBack(to: next)
    }

    private func goBack(to other: RemixRecipe) {
        withAnimation(.smooth(duration: 0.35)) { recipe = other }
        settled = other
        lastChange = nil
        editTurn += 1
        render()
    }

    /// Everything as the app had it at first; its style can stay. A change
    /// like any other: it can be undone.
    func reset(keepingStyle: Bool = false) {
        guard let analysis, let automatic, let recipe else { return }
        let new = keepingStyle && recipe.style != automatic.style ? RemixArranger.recipe(analysis, recipe.style) : automatic
        guard !new.sounds(like: recipe) else { return }
        remember()
        withAnimation(.smooth(duration: 0.35)) { self.recipe = new }
        editTurn += 1
        changed()
    }

    // MARK: Changing it

    var style: RemixStyle? { recipe?.style ?? wantedStyle }

    func setStyle(_ style: RemixStyle) {
        guard style != self.style || recipe == nil else { return }
        remember()
        styleTurn += 1
        guard let analysis, let recipe else {
            wantedStyle = style
            // Asked for again in another style, before it was ready.
            if let recipe, recipe.style != style { self.recipe = nil; shown = nil }
            return
        }
        self.recipe = RemixArranger.recipe(analysis, style, like: recipe)
        changed()
    }

    /// The same song and style, other rhythms and bass lines.
    func shuffle() {
        guard var recipe else { return }
        remember()
        diceTurn += 1
        recipe.seed = RemixArranger.seed(after: recipe.seed)
        self.recipe = recipe
        changed()
    }

    func setEnergy(_ value: Double) {
        recipe?.energy = value
        slid(.energy)
    }

    func setOriginal(_ value: Double) {
        recipe?.original = value
        slid(.original)
    }

    func setVoice(_ value: Double) {
        recipe?.voice = value
        slid(.voice)
    }

    /// Made once the slider rests: iOS doesn't always tell when it's let go
    /// (never, with a menu on it).
    private func slid(_ kind: Change) {
        sliding = kind
        slideTask?.cancel()
        slideTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.endSlider()
        }
    }

    /// The slider let go.
    func endSlider() {
        guard sliding != nil else { return }
        changed()
    }

    /// The song itself is played, whole, not a new one around its voice.
    var keepsSong: Bool { style?.keepsSong == true }

    /// How fast the song itself goes, from the slowest to the fastest its
    /// style allows, 0 to 1.
    var speed: Double? {
        guard let analysis, let recipe, let range = recipe.style.speed?.range else { return nil }
        return min(1, max(0, (recipe.bpm / analysis.bpm - range.lowerBound) / (range.upperBound - range.lowerBound)))
    }

    func setSpeed(_ value: Double) {
        guard let analysis, let range = recipe?.style.speed?.range else { return }
        recipe?.bpm = analysis.bpm * (range.lowerBound + value * (range.upperBound - range.lowerBound))
        slid(.tempo)
    }

    var tempos: ClosedRange<Double> {
        guard let analysis, let range = recipe?.style.speed?.range else { return 60...210 }
        return analysis.bpm * range.lowerBound...analysis.bpm * range.upperBound
    }

    func setTempo(_ bpm: Double) {
        remember()
        recipe?.bpm = min(tempos.upperBound, max(tempos.lowerBound, bpm.rounded()))
        changed(.tempo, after: .milliseconds(450))
    }

    func setSemitones(_ value: Int) {
        remember()
        recipe?.semitones = min(6, max(-6, value))
        changed(.key, after: .milliseconds(450))
    }

    func toggle(_ layer: RemixLayer) {
        guard var recipe else { return }
        remember()
        if recipe.muted.contains(layer) { recipe.muted.remove(layer) } else { recipe.muted.insert(layer) }
        self.recipe = recipe
        changed(after: .milliseconds(150))
    }

    /// Tempo, key and layers as the style would have them.
    func resetMix() {
        guard let analysis, var recipe else { return }
        remember()
        recipe.bpm = RemixArranger.tempo(analysis, recipe.style, beats: recipe.beats).bpm
        recipe.semitones = 0
        recipe.muted = []
        self.recipe = recipe
        changed()
    }

    var isMixChanged: Bool {
        guard let analysis, let recipe else { return false }
        return !recipe.muted.isEmpty || recipe.semitones != 0 || abs(recipe.bpm - RemixArranger.tempo(analysis, recipe.style, beats: recipe.beats).bpm) > 0.01
    }

    // MARK: Its sections

    private func edit(_ id: UUID, _ change: (inout [RemixBlock], Int) -> Void) {
        guard var recipe, let index = recipe.blocks.firstIndex(where: { $0.id == id }) else { return }
        change(&recipe.blocks, index)
        guard !recipe.blocks.isEmpty, recipe != self.recipe else { return }
        remember()
        recipe.isArranged = true
        self.recipe = recipe
        editTurn += 1
        changed()
    }

    func setRole(_ role: RemixBlock.Role, of id: UUID) {
        edit(id) { blocks, i in
            blocks[i].role = role == .drop && !blocks[i].sings ? .hook : role
        }
    }

    func toggleVoice(of id: UUID) {
        let keepsSong = keepsSong
        edit(id) { blocks, i in
            blocks[i].sings.toggle()
            if keepsSong { return }
            // A drop without its voice plays the tune itself.
            if blocks[i].role == .drop, !blocks[i].sings { blocks[i].role = .hook } else if blocks[i].role == .hook, blocks[i].sings { blocks[i].role = .drop }
        }
    }

    func resize(_ id: UUID, by bars: Int) {
        edit(id) { blocks, i in blocks[i].bars = min(64, max(2, blocks[i].bars + bars)) }
    }

    func duplicate(_ id: UUID) {
        edit(id) { blocks, i in
            var copy = blocks[i]
            copy.id = UUID()
            blocks.insert(copy, at: i + 1)
        }
    }

    func remove(_ id: UUID) {
        edit(id) { blocks, i in if blocks.count > 1 { blocks.remove(at: i) } }
    }

    /// The sections as the app would have them.
    func resetSections() {
        guard let analysis, var recipe else { return }
        remember()
        recipe.isArranged = false
        recipe.blocks = RemixArranger.blocks(analysis, recipe)
        self.recipe = recipe
        editTurn += 1
        changed()
    }

    var isLongEnough: Bool { (recipe?.barCount ?? 0) < 400 }

    // MARK: Playback

    var duration: TimeInterval { shown?.duration ?? 0 }
    var displayTime: TimeInterval { stage.time }
    var canPlay: Bool { take != nil && !failed }

    func togglePlay() {
        guard canPlay else {
            if !failed { wantsPlay.toggle() }
            return
        }
        isPlaying ? pause() : play()
    }

    private func play() {
        guard canPlay else { return }
        wantsPlay = false
        if !hasPlayed {
            hasPlayed = true
            // Straight to the fun: a few bars before the first drop.
            if stage.time < 0.5, let shown, let drop = shown.blocks.firstIndex(where: { $0.role == .drop || $0.role == .hook }) {
                seek(to: max(0, Double(shown.start(of: drop) - 8)) * shown.barLength)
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
    }

    func pausePlayback() {
        if isPlaying { pause() }
    }

    /// Plays from `time` (the clip sheet's moment).
    func play(from time: TimeInterval) {
        hasPlayed = true
        seek(to: time)
        if !isPlaying { play() }
    }

    /// What a video of it is made from, once it's all there.
    func clipParts() -> (song: Song, take: RemixTake, lyrics: LRCLyrics?)? {
        guard canExport, let song, let take else { return nil }
        return (song, take, lyrics)
    }

    func seek(to time: TimeInterval) {
        stage.seek(to: min(max(0, time), max(0, duration - 0.1)))
        clock.time = stage.time
        updateSection()
        updateLine()
    }

    /// To the section's start, or the one before when it has just begun.
    func skip(_ direction: Int) {
        guard let shown, let here = shown.block(atBeat: shown.beat(at: stage.time)) else { return }
        editTurn += 1
        var index = here.index + direction
        if direction < 0, shown.time(ofBeat: here.beat) > 2 { index = here.index }
        guard index < shown.blocks.count else { return }
        seek(to: Double(shown.start(of: max(0, index))) * shown.barLength)
    }

    /// 0…1, peaking on each kick.
    func pulse() -> Double {
        guard isPlaying, !isWaiting, let take = stage.latest else { return 0 }
        return take.pulse(at: stage.time)
    }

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
        updateSection()
        updateLine()
        if wantsPlay, let take, canPlay, take.isReady(from: 0, to: min(take.count - 1, 44_100)) { play() }
        guard ticks % 5 == 0 else { return }
        stage.tend()
        measure()
        if let job {
            let fraction = job.fraction
            if (fraction * 100).rounded() != ((separation ?? -1) * 100).rounded() { separation = fraction }
        }
        if isRendering, let take, let recipe, take.recipe == recipe, !stage.isChanging { isRendering = false }
        let exportable = exportProgress == nil && libraryProgress == nil && !isRendering && take?.isComplete == true
        if exportable != canExport { canExport = exportable }
    }

    private func updateSection() {
        let index = shown.flatMap { recipe in recipe.block(atBeat: recipe.beat(at: stage.time))?.index }
        if index != section { section = index }
    }

    /// The line sung there, once the remix plays that part of the song.
    private func updateLine() {
        var index: Int?
        if let lyrics, let shown, let analysis, stage.latest?.recipe == shown {
            let beat = shown.beat(at: stage.time)
            if let here = shown.block(atBeat: beat), shown.blocks[here.index].sings, let sung = shown.songBeat(atBeat: beat) {
                index = lyrics.currentIndex(at: analysis.time(atBeat: sung))
            }
        }
        guard index != clock.lineIndex else { return }
        clock.lineIndex = index
        clock.line = index.flatMap { i in lyrics.flatMap { $0.lines[i].isInstrumentalGap ? nil : $0.lines[i].text } }
    }

    // MARK: Look

    private func updateColors() {
        guard let song else { return }
        guard !Song.hasPlayerArtworkUIColors(for: song.artworkSource) else {
            (color, backdrop) = MashupModel.colors(for: song)
            return
        }
        colorTask?.cancel()
        colorTask = Task { [weak self] in
            _ = await ArtworkImageCache.shared.image(for: song.artworkSource, points: 32)
            guard let self, !Task.isCancelled, self.song?.id == song.id else { return }
            (color, backdrop) = MashupModel.colors(for: song)
        }
    }

    var status: String? {
        if let notice { return notice }
        if let exportProgress { return String(localized: "Exporting… \(Int(exportProgress * 100))%") }
        if failed { return String(localized: "This song couldn't be prepared.") }
        if let separation { return String(localized: "Separating the vocals… \(Int(separation * 100))%") }
        if song != nil, analysis == nil { return String(localized: "Listening to the song…") }
        if isRendering || isWaiting { return String(localized: "Remixing…") }
        if let shown, let section, shown.blocks.indices.contains(section) { return shown.blocks[section].name(in: shown.style) }
        return nil
    }

    private func show(_ text: String) {
        noticeTask?.cancel()
        notice = text
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: Sharing

    /// "Papaoutai (House Remix)"
    var name: String {
        guard let song, let style else { return "Remix" }
        return "\(song.title) (\(style.title))"
    }

    /// Its own title if it was given one; else the style it has now.
    func title(updating existing: Song?) -> String {
        guard let existing, let song, let before = existing.remix?.recipe.style,
              existing.title != "\(song.title) (\(before.title))" else { return name }
        return existing.title
    }

    func export() {
        guard canExport, let take else { return }
        let name = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        exportProgress = 0
        canExport = false
        exportTask = Task { [weak self] in
            let url = await Task.detached(priority: .userInitiated) { [weak self] () -> URL? in
                let directory = FileManager.default.temporaryDirectory.appending(path: "Remix", directoryHint: .isDirectory)
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appending(path: String(name.prefix(120)) + ".m4a")
                do {
                    try take.export(to: url) { fraction in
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
            MashupModel.share(url)
        }
    }

    // MARK: Library

    /// This song's remix in this style already in the library: the one
    /// reopened, else the last one added.
    func inLibrary() -> Song? {
        guard let song, let recipe else { return nil }
        let same = AppModel.shared.libraryService.songs.filter { $0.remix?.song == song.id }
        return same.first { $0.id == editing?.id } ?? same.filter { $0.remix?.recipe.style == recipe.style }.max { $0.addedAt < $1.addedAt }
    }

    /// The remix as a song of the library, its lyrics with it, in the
    /// Remixes playlist; or in place of `old`, which keeps its playlists,
    /// plays and tags.
    /// How loud it is in `bins` parts, from start to end.
    func overview(_ bins: Int) -> [Float] { take?.overview(bins).map { $0 ?? 0 } ?? [] }

    func addToLibrary(title: String, artwork: Data, replacing old: Song? = nil) async -> Song? {
        guard canExport, libraryProgress == nil, let song, let take, let analysis else { return nil }
        pausePlayback()
        let library = AppModel.shared.libraryService
        let id = old?.id ?? UUID()
        let folder = library.musicDirectory.appendingPathComponent("Remixes", isDirectory: true)
        // An update is rendered aside, then put over the old file.
        let url = folder.appendingPathComponent(old == nil ? "\(id.uuidString).m4a" : ".\(UUID().uuidString).m4a")
        libraryProgress = 0
        let rendered = await Task.detached(priority: .userInitiated) { [weak self] () -> Bool in
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                try take.export(to: url) { fraction in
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
        let origin = RemixOrigin(song: song.id, recipe: take.recipe, cues: take.recipe.cues(analysis))
        let length = Double(take.count) / StageTrack.sampleRate
        if let old {
            guard var updated = MashupLibrary.replaceFile(of: old, with: url) else { return nil }
            updated.title = title
            updated.artist = song.artist
            updated.duration = length
            updated.remix = origin
            updated.lrcFilePath = RemixLibrary.writeLyrics(for: updated, from: song, recipe: take.recipe, analysis: analysis, library: library)
            library.updateSong(updated)
            MashupLibrary.forgetMeasures(of: updated, artwork: artwork)
            libraryTurn += 1
            show(String(localized: "Remix Updated"))
            return updated
        }
        var remix = Song(
            id: id,
            title: title,
            artist: song.artist,
            album: "Remixes",
            genre: "Remix",
            duration: length,
            fileURL: url,
            artworkData: artwork,
            year: Calendar.current.component(.year, from: .now),
            fileSize: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0,
            format: "AAC",
            source: .appFile
        )
        remix.remix = origin
        remix.lrcFilePath = RemixLibrary.writeLyrics(for: remix, from: song, recipe: take.recipe, analysis: analysis, library: library)
        library.addSong(remix)
        libraryTurn += 1
        if let playlist = library.labPlaylist(.remixes) {
            library.addSongToPlaylist(songId: remix.id, playlistId: playlist.id)
            show(String(localized: "Added to “\(playlist.name)”"))
        } else {
            show(String(localized: "Added to Library"))
        }
        KeptStems.update(onScreen: [song.id], remixes: drafts)
        return remix
    }

    // MARK: Drafts

    var isDraft: Bool { draftID != nil }

    func toggleDraft() {
        if let draftID {
            drafts.removeAll { $0.id == draftID }
            self.draftID = nil
        } else {
            guard let song, let recipe else { return }
            let draft = RemixDraft(song: song.id, title: song.title, artist: song.artist, recipe: recipe)
            drafts.insert(draft, at: 0)
            draftID = draft.id
            draftTurn += 1
        }
        RemixDrafts.store(drafts)
        save()
        if let song { KeptStems.update(onScreen: [song.id], remixes: drafts) }
    }

    func canOpen(_ draft: RemixDraft) -> Bool { byID[draft.song] != nil }
    func song(_ id: UUID) -> Song? { byID[id] }

    func open(_ draft: RemixDraft) {
        guard let song = byID[draft.song] else { return }
        wantedStyle = nil
        if song.id == self.song?.id, material != nil {
            // The song is there already: only the remix changes.
            recipe = draft.recipe
            draftID = draft.id
            forgetChanges()
            render()
        } else {
            open(song, recipe: draft.recipe, draft: draft.id)
        }
    }

    func deleteDraft(_ id: UUID) {
        drafts.removeAll { $0.id == id }
        if draftID == id { draftID = nil }
        RemixDrafts.store(drafts)
        save()
        if let song { KeptStems.update(onScreen: [song.id], remixes: drafts) }
    }

    // MARK: Memory

    private struct Saved: Codable {
        var song: UUID
        var recipe: RemixRecipe?
        var draft: UUID?
    }

    private static var saved: Saved? {
        UserDefaults.standard.data(forKey: savedKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    static var lastSong: UUID? { saved?.song }

    private func save() {
        guard let song else { return }
        if let data = try? JSONEncoder().encode(Saved(song: song.id, recipe: recipe, draft: draftID)) {
            UserDefaults.standard.set(data, forKey: Self.savedKey)
        }
        // The draft on screen follows its changes.
        guard let draftID, let recipe, let index = drafts.firstIndex(where: { $0.id == draftID }), drafts[index].recipe != recipe else { return }
        var draft = drafts.remove(at: index)
        draft.recipe = recipe
        draft.changed = .now
        drafts.insert(draft, at: 0)
        RemixDrafts.store(drafts)
    }
}

/// A call comes in, or the headphones go: what plays in the Lab stops, as the
/// player does.
@MainActor
final class StageInterruptions {
    private var observers: [NSObjectProtocol] = []

    func watch(_ pause: @escaping @MainActor () -> Void) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { notification in
                let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { pause() }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { notification in
                let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
                MainActor.assumeIsolated { pause() }
            },
        ]
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }
}
