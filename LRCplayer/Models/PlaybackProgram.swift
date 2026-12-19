import Combine
import Foundation
import SwiftUI

// MARK: - Model

/// A Program: a moment of listening built from steps, like a shortcut.
/// Not a fixed list of songs: each run picks them again from the steps
/// ("4 times this song, then 3 random songs from that album, then…").
struct PlaybackProgram: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var symbol: String
    var palette: CoverPalette
    var steps: [ProgramStep]
    /// Minutes after which playback stops (a sleep timer); `nil`: plays on
    /// to the end of the steps.
    var stopAfter: Int?
    /// The last minute of a stop fades out instead of cutting.
    var fadesOut = true
    /// Whether its tile shows what it plays under its name. `nil`: yes, and
    /// left out of the file: a Program with it on reads the same to the byte
    /// as for older versions, which then never send it back changed.
    var showsSummary: Bool?
    var createdAt = Date()
    var modifiedAt = Date()

    static func blank() -> PlaybackProgram {
        PlaybackProgram(name: "", symbol: "sparkles", palette: .lagoon, steps: [])
    }

    /// What a first Program looks like, for those who have none yet: the
    /// whole library shuffled, ready to be changed. The same everywhere, so
    /// iCloud never doubles it.
    static func shuffleAll() -> PlaybackProgram {
        var step = ProgramStep(kind: .library)
        step.id = UUID(uuidString: "6C1B7A52-3E4D-4F0A-9B8E-2D5C1A7F0E31")!
        step.order = .shuffled
        let date = Date(timeIntervalSince1970: 1_796_083_200)
        return PlaybackProgram(
            id: UUID(uuidString: "0F3E9C2A-58B1-4D7E-A6C4-91B2E5D8F7A0")!,
            name: String(localized: "Shuffle All"),
            symbol: "shuffle",
            palette: .ember,
            steps: [step],
            createdAt: date,
            modifiedAt: date
        )
    }
}

struct ProgramStep: Identifiable, Codable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case song, album, artist, genre, playlist, decade, selection, library

        var id: Self { self }

        var title: String {
            switch self {
            case .song: String(localized: "Play a Song")
            case .album: String(localized: "Play an Album")
            case .artist: String(localized: "Play an Artist")
            case .genre: String(localized: "Play a Genre")
            case .playlist: String(localized: "Play a Playlist")
            case .decade: String(localized: "Play a Decade")
            case .selection: String(localized: "Smart Pick")
            case .library: String(localized: "Play the Library")
            }
        }

        var summary: String {
            switch self {
            case .song: String(localized: "One song, as many times as you like.")
            case .album: String(localized: "All of it, or a few of its songs.")
            case .artist: String(localized: "Songs by one artist.")
            case .genre: String(localized: "Songs of one genre.")
            case .playlist: String(localized: "Songs from a playlist or an Autolist.")
            case .decade: String(localized: "Songs released in one decade.")
            case .selection: String(localized: "Picked from how you listen.")
            case .library: String(localized: "Everything else, to keep going.")
            }
        }

        var symbol: String {
            switch self {
            case .song: "music.note"
            case .album: "square.stack.fill"
            case .artist: "music.microphone"
            case .genre: "guitars.fill"
            case .playlist: "music.note.list"
            case .decade: "calendar"
            case .selection: "wand.and.stars"
            case .library: "books.vertical.fill"
            }
        }

        var color: Color {
            switch self {
            case .song: .pink
            case .album: .red
            case .artist: .purple
            case .genre: .orange
            case .playlist: .blue
            case .decade: .brown
            case .selection: .teal
            case .library: .indigo
            }
        }

        /// A song, an album… must be picked before the step can play.
        var needsSource: Bool { self != .library && self != .selection }
    }

    enum Amount: Codable, Hashable, Sendable {
        case all
        case songs(Int)
        case minutes(Int)
    }

    enum Order: String, Codable, Hashable, Sendable {
        case inOrder, shuffled
    }

    /// Something a step never plays: "all the songs by X, except that album".
    enum Exclusion: Codable, Hashable, Sendable {
        case song(UUID)
        case album(AlbumID)
        case artist(String)
        case genre(String)
    }

    var id = UUID()
    var kind: Kind
    var songID: UUID?
    var album: AlbumID?
    /// The artist's or the genre's name.
    var name: String?
    var playlistID: UUID?
    var decade: Int?
    var selection: AutolistRules.Selection?
    var amount: Amount = .all
    var order: Order = .shuffled
    /// How many times a song plays in a row.
    var repeats = 1
    /// Leaves out the songs the program plays before this step.
    var skipsEarlier = true
    /// What this step leaves out. Optional so Programs saved before it still
    /// decode; never stored empty.
    var exclusions: [Exclusion]?

    var leftOut: [Exclusion] {
        get { exclusions ?? [] }
        set { exclusions = newValue.isEmpty ? nil : newValue }
    }

    init(kind: Kind) {
        self.kind = kind
        switch kind {
        case .song: order = .inOrder
        case .album, .playlist: order = .inOrder
        case .selection: selection = .mostPlayed; amount = .songs(20)
        default: break
        }
    }

    /// Smart picks offered: the sound and workout ones once they can work.
    static var offeredSelections: [AutolistRules.Selection] {
        AutolistRules.Selection.allCases.filter {
            $0.needsSoundAnalysis ? LibrarySoundAnalysis.isUnlocked : $0.needsWorkouts ? WorkoutListening.isEnabled : true
        }
    }
}

extension ProgramStep.Amount {
    static let songChoices = [1, 2, 3, 4, 5, 8, 10, 15, 20, 30, 50]
    static let minuteChoices = [5, 10, 15, 20, 30, 45, 60, 90, 120]

    var title: String {
        switch self {
        case .all: String(localized: "all the songs")
        case let .songs(count): count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
        case let .minutes(minutes): ProgramFormat.minutes(minutes)
        }
    }
}

enum ProgramFormat {
    static func minutes(_ minutes: Int) -> String {
        guard minutes >= 60 else { return String(localized: "\(minutes) min") }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? String(localized: "\(hours) h") : String(localized: "\(hours) h \(rest)")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        minutes(max(1, Int((seconds / 60).rounded())))
    }

}

// MARK: - Store

struct ProgramEditorRequest: Identifiable {
    let id = UUID()
    var program: PlaybackProgram
    var isNew: Bool
}

/// The Programs, saved apart from the library in their own file.
@MainActor
final class ProgramStore: ObservableObject {
    static let shared = ProgramStore()

    @Published private(set) var programs: [PlaybackProgram] = []
    /// The editor sheet (new, or editing one).
    @Published var editor: ProgramEditorRequest?

    nonisolated private static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("programs.json")
    }()

    private static let seededKey = "programsSeeded"
    /// Their order, as IDs: a setting, so it syncs apart from the Programs
    /// themselves (each its own document), and older versions keep it.
    static let orderKey = "programOrder"

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([PlaybackProgram].self, from: data) {
            programs = saved
        }
        // Once: deleted, it stays deleted.
        if !UserDefaults.standard.bool(forKey: Self.seededKey) {
            UserDefaults.standard.set(true, forKey: Self.seededKey)
            if programs.isEmpty {
                programs = [.shuffleAll()]
                persist()
            }
        }
        followStoredOrder()
    }

    func program(withID id: UUID) -> PlaybackProgram? {
        programs.first { $0.id == id }
    }

    func newProgram() {
        editor = ProgramEditorRequest(program: .blank(), isNew: true)
    }

    func edit(_ program: PlaybackProgram) {
        editor = ProgramEditorRequest(program: program, isNew: false)
    }

    func save(_ program: PlaybackProgram) {
        var program = program
        program.modifiedAt = Date()
        if let index = programs.firstIndex(where: { $0.id == program.id }) {
            programs[index] = program
        } else {
            programs.append(program)
            saveOrder()
        }
        persist()
    }

    func duplicate(_ program: PlaybackProgram) {
        var copy = program
        copy.id = UUID()
        copy.name = String(localized: "\(program.name) Copy")
        copy.createdAt = Date()
        copy.steps = program.steps.map { var step = $0; step.id = UUID(); return step }
        if let index = programs.firstIndex(where: { $0.id == program.id }) {
            programs.insert(copy, at: index + 1)
        } else {
            programs.append(copy)
        }
        saveOrder()
        persist()
    }

    func delete(_ program: PlaybackProgram) {
        let stored = programs.first { $0.id == program.id } ?? program
        let index = programs.firstIndex { $0.id == program.id } ?? programs.count
        let orderIndex = UserDefaults.standard.stringArray(forKey: Self.orderKey)?.firstIndex(of: program.id.uuidString)
        UndoCenter.shared.offer(String(localized: "Program Deleted")) { [weak self] in
            self?.restore(stored, at: index, orderIndex: orderIndex)
        }
        programs.removeAll { $0.id == program.id }
        if ProgramRunner.shared.activeID == program.id { ProgramRunner.shared.end() }
        ProgramRunner.shared.forget(program.id)
        if var ids = UserDefaults.standard.stringArray(forKey: Self.orderKey) {
            ids.removeAll { $0 == program.id.uuidString }
            UserDefaults.standard.set(ids, forKey: Self.orderKey)
        }
        persist()
    }

    /// Undo of a deletion: back where it was, in the saved order too.
    private func restore(_ program: PlaybackProgram, at index: Int, orderIndex: Int?) {
        guard !programs.contains(where: { $0.id == program.id }) else { return }
        withAnimation(.smooth) { programs.insert(program, at: min(max(index, 0), programs.count)) }
        if let orderIndex, var ids = UserDefaults.standard.stringArray(forKey: Self.orderKey) {
            ids.insert(program.id.uuidString, at: min(orderIndex, ids.count))
            UserDefaults.standard.set(ids, forKey: Self.orderKey)
        }
        persist()
    }

    /// Rearranged: these IDs first, in this order.
    func setOrder(_ ids: [UUID]) {
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = Self.sorted(programs) { rank[$0] }
        guard sorted.map(\.id) != programs.map(\.id) else { return }
        programs = sorted
        saveOrder()
        persist()
    }

    /// The order saved here or synced from another device. Programs it
    /// doesn't list (new ones) stay after the others, in their own order.
    func followStoredOrder() {
        guard let ids = UserDefaults.standard.stringArray(forKey: Self.orderKey) else { return }
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = Self.sorted(programs) { rank[$0.uuidString] }
        guard sorted.map(\.id) != programs.map(\.id) else { return }
        withAnimation(.smooth) { programs = sorted }
        persist()
    }

    private static func sorted(_ programs: [PlaybackProgram], rank: (UUID) -> Int?) -> [PlaybackProgram] {
        programs.enumerated().sorted { lhs, rhs in
            let l = rank(lhs.element.id) ?? .max, r = rank(rhs.element.id) ?? .max
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Only when this device's user orders them: one only receiving a
    /// Program mustn't push its own order over the sender's.
    private func saveOrder() {
        UserDefaults.standard.set(programs.map(\.id.uuidString), forKey: Self.orderKey)
    }

    /// iCloud Sync: a Program as another device saved it (its dates kept).
    func applySynced(_ program: PlaybackProgram) {
        if let index = programs.firstIndex(where: { $0.id == program.id }) {
            guard programs[index] != program else { return }
            programs[index] = program
        } else {
            programs.append(program)
            // Its place may have come first, with the order.
            followStoredOrder()
        }
        persist()
    }

    /// iCloud Sync: a Program deleted on another device.
    func removeSynced(id: UUID) {
        guard programs.contains(where: { $0.id == id }) else { return }
        programs.removeAll { $0.id == id }
        if ProgramRunner.shared.activeID == id { ProgramRunner.shared.end() }
        ProgramRunner.shared.forget(id)
        persist()
    }

    private func persist() {
        let snapshot = programs
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: Self.fileURL, options: .atomic)
            }
        }
    }
}

// MARK: - Resolving

/// Turns a Program's steps into songs, picked again at every run.
@MainActor
enum ProgramResolver {
    struct Plan {
        var songs: [Song] = []
        /// Where each step starts in `songs` (its count when it added none).
        var stepStarts: [Int] = []
        /// Steps whose source is unset or gone from the library.
        var missing = Set<UUID>()
        var duration: TimeInterval { songs.reduce(0) { $0 + $1.duration } }
    }

    static func resolve(_ program: PlaybackProgram, library: LibraryViewModel) -> Plan {
        var plan = Plan()
        var used = Set<UUID>()
        var context = Context(library: library)
        for (index, step) in program.steps.enumerated() {
            plan.stepStarts.append(plan.songs.count)
            guard var pool = context.pool(for: step) else {
                plan.missing.insert(step.id)
                continue
            }
            if step.kind == .song {
                plan.songs += Array(repeating: pool, count: max(1, step.repeats)).flatMap { $0 }
                pool.forEach { used.insert($0.id) }
                continue
            }
            if !step.leftOut.isEmpty {
                let excluded = context.songIDs(in: step.leftOut)
                pool.removeAll { excluded.contains($0.id) }
            }
            if step.skipsEarlier, index > 0 { pool.removeAll { used.contains($0.id) } }
            if step.order == .shuffled { pool.shuffle() }
            let picked = take(pool, step.amount)
            plan.songs += picked
            picked.forEach { used.insert($0.id) }
        }
        return plan
    }

    /// Every song a step can pick from, before what it leaves out.
    static func sourceSongs(for step: ProgramStep, library: LibraryViewModel) -> [Song] {
        var context = Context(library: library)
        return context.pool(for: step) ?? []
    }

    private static func take(_ songs: [Song], _ amount: ProgramStep.Amount) -> [Song] {
        switch amount {
        case .all:
            return songs
        case let .songs(count):
            return Array(songs.prefix(max(0, count)))
        case let .minutes(minutes):
            let target = TimeInterval(minutes * 60)
            var total: TimeInterval = 0
            var picked: [Song] = []
            for song in songs where total < target {
                picked.append(song)
                total += song.duration
            }
            return picked
        }
    }

    @MainActor
    private struct Context {
        let library: LibraryViewModel
        private var byID: [UUID: Song]?
        private var history: AutolistEngine.HistoryCounts?

        init(library: LibraryViewModel) {
            self.library = library
        }

        mutating func song(_ id: UUID) -> Song? {
            if byID == nil {
                byID = Dictionary(library.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            return byID?[id]
        }

        /// The songs behind what a step leaves out.
        func songIDs(in exclusions: [ProgramStep.Exclusion]) -> Set<UUID> {
            var ids = Set<UUID>()
            for exclusion in exclusions {
                switch exclusion {
                case let .song(id): ids.insert(id)
                case let .album(id): library.album(withID: id)?.songs.forEach { ids.insert($0.id) }
                case let .artist(name): library.artist(named: name)?.songs.forEach { ids.insert($0.id) }
                case let .genre(name): library.genre(named: name)?.songs.forEach { ids.insert($0.id) }
                }
            }
            return ids
        }

        mutating func pool(for step: ProgramStep) -> [Song]? {
            switch step.kind {
            case .song:
                return step.songID.flatMap { song($0) }.map { [$0] }
            case .album:
                return step.album.flatMap { library.album(withID: $0) }?.songs
            case .artist:
                return step.name.flatMap { library.artist(named: $0) }?.songs
            case .genre:
                guard let name = step.name else { return nil }
                return library.genres.first { $0.name == name }?.songs
            case .playlist:
                guard let id = step.playlistID, let playlist = library.playlists.first(where: { $0.id == id }) else { return nil }
                return library.songs(in: playlist)
            case .decade:
                guard let decade = step.decade else { return nil }
                return library.songs.filter { $0.year >= decade && $0.year < decade + 10 }
            case .selection:
                guard let selection = step.selection else { return nil }
                var rules = AutolistRules()
                rules.selection = selection
                rules.limit = nil
                rules.order = .ranked
                if history == nil { history = AutolistEngine.HistoryCounts() }
                let ids = AutolistEngine.songIDs(for: rules, in: library.songs, history: history!)
                return ids.compactMap { song($0) }
            case .library:
                return library.songs
            }
        }
    }
}

/// About how long each Program plays, for its outline: kept until its
/// actions or the library change, as its tile asks on every redraw.
@MainActor
enum ProgramEstimates {
    private struct Entry {
        let steps: [ProgramStep]
        let stopAfter: Int?
        let songCount: Int
        let duration: TimeInterval?
    }

    private static var cache: [UUID: Entry] = [:]

    /// Nil when none of its actions finds songs.
    static func duration(of program: PlaybackProgram, in library: LibraryViewModel) -> TimeInterval? {
        let songCount = library.songs.count
        if let entry = cache[program.id], entry.steps == program.steps, entry.stopAfter == program.stopAfter,
           entry.songCount == songCount {
            return entry.duration
        }
        let plan = ProgramResolver.resolve(program, library: library)
        var duration: TimeInterval? = plan.songs.isEmpty ? nil : plan.duration
        // Its sleep timer stops it first.
        if let total = duration, let minutes = program.stopAfter { duration = min(total, TimeInterval(minutes * 60)) }
        cache[program.id] = Entry(steps: program.steps, stopAfter: program.stopAfter, songCount: songCount, duration: duration)
        return duration
    }
}

// MARK: - Running

/// A Program set aside with its pause button: its songs as they were picked,
/// where it stood, and what its sleep timer had left.
struct PausedProgramRun: Codable, Equatable {
    var programID: UUID
    var songIDs: [UUID]
    var stepStarts: [Int]
    var stepCount: Int
    var index: Int
    var time: TimeInterval
    /// Seconds the sleep timer still had.
    var sleepLeft: TimeInterval?
    var fade: TimeInterval

    var step: Int? { stepStarts.lastIndex { $0 <= index } }
}

/// The Program playing now, its sleep timer, and the Programs on pause.
@MainActor
final class ProgramRunner: ObservableObject {
    static let shared = ProgramRunner()

    @Published private(set) var activeID: UUID?
    /// The step the song playing belongs to.
    @Published private(set) var currentStep: Int?
    @Published private(set) var stepCount = 0
    /// When the sleep timer stops playback.
    @Published private(set) var stopsAt: Date?
    /// Programs on pause, by Program; kept across launches.
    @Published private(set) var paused: [UUID: PausedProgramRun] = [:]

    private var plannedIDs: [UUID] = []
    private var plannedSet = Set<UUID>()
    private var stepStarts: [Int] = []
    private var fade: TimeInterval = 0
    private var sleepTask: Task<Void, Never>?
    private var watch: AnyCancellable?
    private var playWatch: AnyCancellable?

    nonisolated private static let pausedURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("paused-programs.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: Self.pausedURL),
           let saved = try? JSONDecoder().decode([PausedProgramRun].self, from: data) {
            paused = Dictionary(saved.map { ($0.programID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        watchForPlay()
    }

    /// False when the steps found no song.
    @discardableResult
    func run(_ program: PlaybackProgram, library: LibraryViewModel, player: PlayerViewModel) -> Bool {
        let plan = ProgramResolver.resolve(program, library: library)
        guard !plan.songs.isEmpty else { return false }
        end()
        forget(program.id)
        take(program.id, songIDs: plan.songs.map(\.id), stepStarts: plan.stepStarts, stepCount: program.steps.count)
        player.play(plan.songs, shuffled: false)
        updateStep()
        if let minutes = program.stopAfter, minutes > 0 {
            let seconds = TimeInterval(minutes * 60)
            startSleepTimer(seconds, fade: program.fadesOut ? min(60, seconds / 4) : 0)
        }
        startWatching()
        return true
    }

    /// Stops the music and sets the Program aside, where it stands, to be
    /// taken up later, even after other songs.
    func pause() {
        guard let id = activeID else { return }
        let service = MusicPlayerService.shared
        service.pause()
        let isOwnSong = service.currentSong.map { plannedSet.contains($0.id) } ?? false
        let run = PausedProgramRun(programID: id, songIDs: plannedIDs, stepStarts: stepStarts, stepCount: stepCount,
                                   index: planIndex() ?? 0, time: isOwnSong ? service.currentTime : 0,
                                   sleepLeft: stopsAt.map { max(0, $0.timeIntervalSinceNow) }, fade: fade)
        end()
        paused[id] = run
        persistPaused()
    }

    /// Plays a paused Program again from where it stopped. False when none of
    /// its songs is left in the library.
    @discardableResult
    func resume(_ programID: UUID, library: LibraryViewModel) -> Bool {
        guard let run = paused[programID] else { return false }
        end()
        forget(programID)
        let service = MusicPlayerService.shared
        var songIDs = run.songIDs
        var stepStarts = run.stepStarts
        if service.queue.map(\.id) == run.songIDs, service.currentIndex == run.index {
            // Still loaded where it stopped.
            service.play()
        } else {
            // Songs deleted since are skipped; the steps move up with them.
            let byID = Dictionary(library.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var songs: [Song] = []
            var newIndex: [Int] = []
            for id in run.songIDs {
                newIndex.append(songs.count)
                if let song = byID[id] { songs.append(song) }
            }
            guard !songs.isEmpty, run.songIDs.indices.contains(run.index) else { return false }
            let index = min(newIndex[run.index], songs.count - 1)
            let time = songs[index].id == run.songIDs[run.index] ? run.time : 0
            songIDs = songs.map(\.id)
            stepStarts = run.stepStarts.map { $0 < newIndex.count ? newIndex[$0] : songs.count }
            service.playInOrder(songs, at: index, startingAt: time)
        }
        take(programID, songIDs: songIDs, stepStarts: stepStarts, stepCount: run.stepCount)
        updateStep()
        if let left = run.sleepLeft { startSleepTimer(left, fade: min(run.fade, left)) }
        startWatching()
        return true
    }

    /// Drops a paused Program's progress.
    func forget(_ programID: UUID) {
        guard paused[programID] != nil else { return }
        paused[programID] = nil
        persistPaused()
    }

    func end() {
        sleepTask?.cancel()
        sleepTask = nil
        watch = nil
        activeID = nil
        currentStep = nil
        stopsAt = nil
        fade = 0
        plannedIDs = []
        plannedSet = []
    }

    private func take(_ programID: UUID, songIDs: [UUID], stepStarts: [Int], stepCount: Int) {
        plannedIDs = songIDs
        plannedSet = Set(songIDs)
        self.stepStarts = stepStarts
        self.stepCount = stepCount
        activeID = programID
    }

    private func startSleepTimer(_ seconds: TimeInterval, fade: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        self.fade = fade
        stopsAt = end
        sleepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow - fade)))
            guard !Task.isCancelled else { return }
            let service = MusicPlayerService.shared
            if fade > 0 {
                await service.fadeOutAndPause(over: fade)
            } else {
                service.pause()
            }
            guard !Task.isCancelled else { return }
            self?.end()
        }
    }

    /// Another album or playlist started: the Program is over.
    private func startWatching() {
        let service = MusicPlayerService.shared
        watch = service.$currentIndex.combineLatest(service.$queue.map { $0.map(\.id) })
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.followPlayback() }
    }

    /// Play pressed elsewhere (mini player, Lock Screen) on a paused
    /// Program's songs still loaded: the Program goes on.
    private func watchForPlay() {
        playWatch = MusicPlayerService.shared.$isPlaying
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.takeBackPlayback() }
    }

    private func takeBackPlayback() {
        guard activeID == nil, !paused.isEmpty else { return }
        let ids = MusicPlayerService.shared.queue.map(\.id)
        guard let run = paused.values.first(where: { $0.songIDs == ids }) else { return }
        forget(run.programID)
        take(run.programID, songIDs: run.songIDs, stepStarts: run.stepStarts, stepCount: run.stepCount)
        updateStep()
        if let left = run.sleepLeft { startSleepTimer(left, fade: min(run.fade, left)) }
        startWatching()
    }

    private func persistPaused() {
        let snapshot = Array(paused.values)
        Task.detached(priority: .utility) {
            if snapshot.isEmpty {
                try? FileManager.default.removeItem(at: Self.pausedURL)
            } else if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: Self.pausedURL, options: .atomic)
            }
        }
    }

    private func followPlayback() {
        let service = MusicPlayerService.shared
        guard let song = service.currentSong, plannedSet.contains(song.id) else {
            if service.currentSong != nil { end() }
            return
        }
        updateStep()
    }

    /// Where the song playing stands in the Program.
    private func planIndex() -> Int? {
        let service = MusicPlayerService.shared
        if service.queue.map(\.id) == plannedIDs { return service.currentIndex }
        return service.currentSong.flatMap { song in plannedIDs.firstIndex(of: song.id) }
    }

    private func updateStep() {
        guard let index = planIndex() else { return }
        let step = stepStarts.lastIndex { $0 <= index }
        if step != currentStep { currentStep = step }
    }
}

// MARK: - Mistral

/// Builds a Program from a description, streamed: each step shows up as
/// soon as Mistral has written it.
enum ProgramGenerator {
    struct Header {
        var name: String?
        var symbol: String?
        var palette: CoverPalette?
        var stopAfter: Int??
        var fadesOut: Bool?
    }

    enum Event {
        case header(Header)
        case step(ProgramStep)
    }

    enum GeneratorError: LocalizedError {
        case unavailable, nothing

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "Turn on AI Features and add a \(AIProvider.current.name) API key in Settings › Tools.")
            case .nothing: String(localized: "\(AIProvider.current.name) couldn't build a program from that. Try describing it differently.")
            }
        }
    }

    static let symbols = [
        "shuffle", "repeat", "infinity", "play.fill", "forward.fill", "waveform",
        "music.note", "music.quarternote.3", "headphones", "beats.headphones", "hifispeaker.fill", "radio.fill",
        "guitars.fill", "pianokeys", "music.mic", "metronome.fill", "music.note.house.fill", "speaker.wave.3.fill",
        "figure.run", "figure.strengthtraining.traditional", "dumbbell.fill", "figure.outdoor.cycle", "figure.yoga", "figure.walk",
        "figure.dance", "figure.hiking", "figure.pool.swim", "figure.skiing.downhill", "figure.boxing", "figure.basketball",
        "figure.soccer", "bicycle", "trophy.fill", "flag.checkered", "crown.fill", "theatermasks.fill",
        "moon.zzz.fill", "moon.stars.fill", "bed.double.fill", "sunrise.fill", "sun.max.fill", "sun.horizon.fill",
        "cloud.sun.fill", "cloud.rain.fill", "wind", "snowflake", "leaf.fill", "tree.fill",
        "car.fill", "tram.fill", "airplane", "sailboat.fill", "tent.fill", "globe.europe.africa.fill",
        "house.fill", "briefcase.fill", "book.fill", "graduationcap.fill", "brain.head.profile", "laptopcomputer",
        "lightbulb.fill", "pencil", "paintbrush.fill", "paintpalette.fill", "camera.fill", "film.fill",
        "cup.and.saucer.fill", "mug.fill", "fork.knife", "wineglass.fill", "birthday.cake.fill", "party.popper.fill",
        "gift.fill", "balloon.2.fill", "gamecontroller.fill", "dice.fill", "puzzlepiece.fill", "shower.fill",
        "heart.fill", "flame.fill", "bolt.fill", "drop.fill", "sparkles", "star.fill",
        "beach.umbrella.fill", "mountain.2.fill", "pawprint.fill", "alarm.fill", "hourglass", "map.fill"
    ]

    @MainActor
    static func stream(_ description: String, library: LibraryViewModel) throws -> AsyncThrowingStream<Event, Error> {
        guard AIFeatures.isAvailable, let key = AIFeatures.apiKey else { throw GeneratorError.unavailable }
        let system = systemPrompt(library: library)
        let catalog = Catalog(library: library)
        return AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    var sent = 0
                    try await chat(system: system, user: description, key: key) { object in
                        for event in catalog.events(from: object) {
                            if case .step = event { sent += 1 }
                            continuation.yield(event)
                        }
                    }
                    if sent == 0 { throw GeneratorError.nothing }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Prompt

    @MainActor
    private static func systemPrompt(library: LibraryViewModel) -> String {
        let artists = library.artists.sorted { $0.songs.count > $1.songs.count }.prefix(250)
            .map { "\($0.name) (\($0.songs.count))" }.joined(separator: "; ")
        let genres = library.genres.sorted { $0.songs.count > $1.songs.count }.prefix(60)
            .map { "\($0.name) (\($0.songs.count))" }.joined(separator: "; ")
        let albums = library.albums.filter { !$0.isSingle }.sorted { $0.songs.count > $1.songs.count }.prefix(250)
            .map { "\($0.title) — \($0.artist)" }.joined(separator: "; ")
        let playlists = library.playlists.prefix(80).map(\.name).joined(separator: "; ")
        let decades = Set(library.songs.map { $0.year / 10 * 10 }.filter { $0 > 1900 }).sorted().map(String.init).joined(separator: ", ")
        let selections = ProgramStep.offeredSelections.map { "\($0.rawValue) (\($0.title))" }.joined(separator: ", ")
        let palettes = CoverPalette.allCases.map(\.rawValue).joined(separator: ", ")
        let language = AssistantService.prefersFrench ? "French" : "English"
        return """
        You build "programs" for a music player: a sequence of playback steps for a moment (a workout, falling asleep, a commute…), \
        from the user's own library. Only use what exists in the library below.

        Reply with JSON Lines only: one compact JSON object per line, no array around them, no Markdown, no prose.
        Line 1, the program: {"name": short name in \(language), "symbol": one of [\(symbols.joined(separator: ", "))], \
        "palette": one of [\(palettes)], "stop_after_minutes": minutes before playback stops (for sleep) or null, "fade_out": true|false}
        Then one line per step, in playing order:
        {"kind": "song"|"album"|"artist"|"genre"|"playlist"|"decade"|"selection"|"library", \
        "title": song or album title (song, album), "artist": its artist (song, album), "name": artist, genre or playlist name, \
        "decade": first year of the decade (decade), "selection": one of the smart picks (selection), \
        "amount": "all" | {"songs": n} | {"minutes": n}, "order": "in_order"|"shuffled", \
        "repeats": times a song plays in a row (song only), "skip_earlier": leave out songs already played earlier in the program, \
        "except": what the step leaves out, a list of {"kind": "song"|"album"|"artist"|"genre", "title", "artist", "name"} (not for song steps)}
        "library" plays from the whole library: use it last to keep music going. A step is usually 2 to 8 lines total.
        Smart picks: \(selections).

        LIBRARY
        Artists (songs): \(artists)
        Genres (songs): \(genres)
        Albums: \(albums)
        Playlists: \(playlists.isEmpty ? "none" : playlists)
        Decades: \(decades)
        """
    }

    // MARK: Transport

    /// Streams the reply, handing each JSON object over as soon as it closes
    /// (one per line, pretty-printed, in an array or a code block alike).
    @MainActor
    private static func chat(system: String, user: String, key: String, onObject: @MainActor ([String: Any]) -> Void) async throws {
        var lastError: Error = MistralError.modelUnavailable
        for model in MistralModelMemory.usable(AIProvider.current.strongModels) {
            var body: [String: Any] = [
                "model": model,
                "temperature": 0.4,
                "stream": true,
                "messages": [
                    ["role": "system", "content": system],
                    ["role": "user", "content": user]
                ]
            ]
            body.merge(AIProvider.extras(for: model)) { $1 }
            var request = URLRequest(url: MistralClient.chatURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 90
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)

            await MistralPacer.shared.waitTurn()
            try Task.checkCancellation()
            let bytes: URLSession.AsyncBytes
            let response: URLResponse
            do {
                (bytes, response) = try await URLSession.shared.bytes(for: request)
            } catch {
                throw MistralError.network(error.localizedDescription)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200..<300: break
            case 401: throw MistralError.invalidKey
            case 402: throw MistralError.noSubscription
            case 403:
                MistralModelMemory.skip(model)
                lastError = MistralError.modelUnavailable
                continue
            case 429:
                lastError = MistralError.rateLimited
                continue
            default:
                lastError = MistralError.server(String(localized: "error \(status)"))
                continue
            }

            var scanner = JSONObjectScanner()
            for try await event in bytes.lines {
                guard event.hasPrefix("data:") else { continue }
                let payload = event.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                guard let data = payload.data(using: .utf8),
                      let chunk = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choice = (chunk["choices"] as? [[String: Any]])?.first,
                      let delta = choice["delta"] as? [String: Any],
                      let content = delta["content"] as? String else { continue }
                for text in scanner.feed(content) {
                    if let data = text.data(using: .utf8),
                       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        onObject(object)
                    }
                }
            }
            return
        }
        throw lastError
    }

    /// Picks the top-level JSON objects out of streamed text, whatever is
    /// around them.
    private struct JSONObjectScanner {
        private var current = ""
        private var depth = 0
        private var inString = false
        private var escaped = false

        mutating func feed(_ text: String) -> [String] {
            var objects: [String] = []
            for character in text {
                if depth == 0 {
                    if character == "{" {
                        depth = 1
                        current = "{"
                        inString = false
                        escaped = false
                    }
                    continue
                }
                current.append(character)
                if inString {
                    if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                    continue
                }
                switch character {
                case "\"": inString = true
                case "{", "[": depth += 1
                case "}", "]":
                    depth -= 1
                    if depth == 0 {
                        objects.append(current)
                        current = ""
                    }
                default: break
                }
            }
            return objects
        }
    }

    // MARK: Matching

    /// The library, to match Mistral's names against (accents and case aside).
    @MainActor
    private struct Catalog {
        let library: LibraryViewModel

        /// One object, or a whole program in one (`"steps": [...]`).
        func events(from object: [String: Any]) -> [Event] {
            guard let steps = (object["steps"] ?? object["actions"]) as? [[String: Any]] else {
                return event(from: object).map { [$0] } ?? []
            }
            var events: [Event] = []
            if let header = event(from: object.filter { $0.key != "steps" && $0.key != "actions" }) { events.append(header) }
            for step in steps {
                if let event = event(from: step), case .step = event { events.append(event) }
            }
            return events
        }

        private static let kindAliases: [String: ProgramStep.Kind] = [
            "track": .song, "title": .song, "smart": .selection, "smart_pick": .selection, "autolist": .playlist,
            "rest": .library, "all": .library, "shuffle_library": .library, "year": .decade, "era": .decade
        ]

        func event(from object: [String: Any]) -> Event? {
            if let kindName = (object["kind"] ?? object["type"]) as? String {
                let key = kindName.lowercased()
                guard let kind = ProgramStep.Kind(rawValue: key) ?? Self.kindAliases[key] else { return nil }
                return step(kind, object).map(Event.step)
            }
            guard object["name"] != nil || object["symbol"] != nil else { return nil }
            var header = Header()
            header.name = (object["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let symbol = object["symbol"] as? String, symbols.contains(symbol) { header.symbol = symbol }
            header.palette = (object["palette"] as? String).flatMap(CoverPalette.init(rawValue:))
            if object.keys.contains("stop_after_minutes") {
                let minutes = (object["stop_after_minutes"] as? NSNumber)?.intValue
                header.stopAfter = .some(minutes.flatMap { $0 > 0 ? min($0, 600) : nil })
            }
            header.fadesOut = object["fade_out"] as? Bool
            return .header(header)
        }

        private func step(_ kind: ProgramStep.Kind, _ object: [String: Any]) -> ProgramStep? {
            var step = ProgramStep(kind: kind)
            let title = object["title"] as? String
            let artist = object["artist"] as? String
            let name = object["name"] as? String
            switch kind {
            case .song:
                guard let song = matchSong(title: title, artist: artist) else { return nil }
                step.songID = song.id
            case .album:
                guard let album = matchAlbum(title: title ?? name, artist: artist) else { return nil }
                step.album = album.id
            case .artist:
                guard let found = best(library.artists.map(\.name), name ?? artist) else { return nil }
                step.name = found
            case .genre:
                guard let found = best(library.genres.map(\.name), name) else { return nil }
                step.name = found
            case .playlist:
                guard let found = best(library.playlists.map(\.name), name),
                      let playlist = library.playlists.first(where: { $0.name == found }) else { return nil }
                step.playlistID = playlist.id
            case .decade:
                guard let decade = (object["decade"] as? NSNumber)?.intValue else { return nil }
                step.decade = decade / 10 * 10
            case .selection:
                guard let raw = (object["selection"] ?? object["name"] ?? object["title"]) as? String,
                      let selection = AutolistRules.Selection(rawValue: raw)
                        ?? AutolistRules.Selection.allCases.first(where: { "\($0)" == raw || fold($0.title) == fold(raw) }),
                      ProgramStep.offeredSelections.contains(selection) else { return nil }
                step.selection = selection
            case .library:
                break
            }
            if let count = (object["amount"] as? NSNumber)?.intValue, count > 0 {
                step.amount = .songs(min(count, 500))
            } else if let amount = object["amount"] as? String, amount == "all" {
                step.amount = .all
            } else if let amount = object["amount"] as? [String: Any] {
                if let songs = (amount["songs"] as? NSNumber)?.intValue, songs > 0 {
                    step.amount = .songs(min(songs, 500))
                } else if let minutes = (amount["minutes"] as? NSNumber)?.intValue, minutes > 0 {
                    step.amount = .minutes(min(minutes, 600))
                }
            }
            if let order = object["order"] as? String {
                step.order = order == "in_order" ? .inOrder : .shuffled
            }
            if kind == .song, let repeats = (object["repeats"] as? NSNumber)?.intValue {
                step.repeats = min(max(repeats, 1), 20)
            }
            if let skip = object["skip_earlier"] as? Bool { step.skipsEarlier = skip }
            if kind != .song, let except = (object["except"] ?? object["exclude"]) as? [[String: Any]] {
                step.leftOut = except.compactMap(exclusion)
            }
            return step
        }

        private func exclusion(_ object: [String: Any]) -> ProgramStep.Exclusion? {
            let title = object["title"] as? String
            let artist = object["artist"] as? String
            let name = object["name"] as? String
            switch ((object["kind"] ?? object["type"]) as? String)?.lowercased() {
            case "song", "track": return matchSong(title: title ?? name, artist: artist).map { .song($0.id) }
            case "album": return matchAlbum(title: title ?? name, artist: artist).map { .album($0.id) }
            case "artist": return best(library.artists.map(\.name), name ?? artist).map { .artist($0) }
            case "genre": return best(library.genres.map(\.name), name).map { .genre($0) }
            default: return nil
            }
        }

        private func matchSong(title: String?, artist: String?) -> Song? {
            guard let title = title.map(fold), !title.isEmpty else { return nil }
            let artist = artist.map(fold)
            let candidates = library.songs.filter { fold($0.title) == title }
            if let artist, let match = candidates.first(where: { fold($0.artist).contains(artist) || artist.contains(fold($0.artist)) }) {
                return match
            }
            if let match = candidates.first { return match }
            return library.songs.first { song in fold(song.title).hasPrefix(title) && (artist.map { fold(song.artist) == $0 } ?? true) }
        }

        private func matchAlbum(title: String?, artist: String?) -> Album? {
            guard let title = title.map(fold), !title.isEmpty else { return nil }
            let candidates = library.albums.filter { fold($0.title) == title }
            if let artist = artist.map(fold), let match = candidates.first(where: { fold($0.artist) == artist }) {
                return match
            }
            return candidates.first ?? library.albums.first { fold($0.title).hasPrefix(title) }
        }

        private func best(_ names: [String], _ wanted: String?) -> String? {
            guard let wanted = wanted.map(fold), !wanted.isEmpty else { return nil }
            return names.first { fold($0) == wanted } ?? names.first { fold($0).contains(wanted) || wanted.contains(fold($0)) }
        }

        /// Accents and case aside, and without the "(12)" song counts of the
        /// catalog Mistral may copy along.
        private func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .replacingOccurrences(of: #"\s*\(\d+\)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
